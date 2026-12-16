import Foundation
import WinSDK

/// The window test's "review:" steps (WindowSelfTest runs them after the agent pages'): a Lead's review of its workers'
/// work, as on the Mac. A repository with a worker's branch in a worktree of its own (one commit: a line changed, one
/// added, a new file), its Lead and worker in real tabs (stand-in agents, both done), put in a project by hand. The
/// Lead's files-changed pill counts the worker's work; clicking it opens the review on the worker, its files listed;
/// a file unfolds into its diff; a click on a line and a Shift-click on the next start a comment on both ("+2" and "three": lines 2–3), typed through
/// the window's keys and kept with Enter; Send goes to the worker (waiting for messages) through tell_worker; Approve &
/// merge merges its branch through merge_worker, the worker's tab and worktree gone, the pill with it.
func reviewWindowTest(window: TerminalWindow, pane main: TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("review: " + name, action, done)) }
    func snapshot(_ name: String) -> Bool {
        window.redrawNowForTest()
        return snapshots.map { window.saveSnapshot(to: $0 + "\\" + name) } ?? true
    }
    func select(_ p: TerminalPane?) { if let p, let i = window.panes.firstIndex(where: { $0 === p }) { window.selectTab(i) } }
    let panel = window.promptPanel
    let root = WindowsPath.join(NSTemporaryDirectory(), "solanum-review-\(GetCurrentProcessId())")
    let repo = WindowsPath.join(root, "repo"), worktree = WindowsPath.join(repo, ".claude\\worktrees\\rev-w1")
    let branch = "solanum/rev-w1"
    var base = "", made = false, lead: TerminalPane?, worker: TerminalPane?, project: ProjectInfo?, before = 0
    var waited: String?
    var said = ""
    /// What's changed in what's checked, printed once each time it does.
    func tell(_ s: String) -> Bool {
        if s != said { said = s; print("    " + s) }
        return true
    }

    step("a repository with a worker's branch, and tabs for its Lead and worker", {
        before = window.panes.count
        try? FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        startThread {
            let set = Projects.sh("git init -q && git config user.email test@example.com && git config user.name Test"
                                  + " && printf 'one\\ntwo\\nthree\\nfour\\nfive\\nsix\\n' > notes.txt && git add . && git commit -qm base && git rev-parse HEAD", in: repo)
            // Where Solanum makes a worker's: it removes no other (ProjectReports.discardScript).
            let wt = Projects.sh("git worktree add -q -b \(branch) .claude/worktrees/rev-w1", in: repo)
            let work = Projects.sh("printf 'one\\n2\\nthree\\nfour\\nfive\\nsix\\nseven\\n' > notes.txt && printf 'fresh\\n' > new.txt && git add . && git commit -qm work", in: worktree)
            TerminalWindow.onAnyWindowThread {
                base = set.out.trimmingCharacters(in: .whitespacesAndNewlines)
                made = set.ok && wt.ok && work.ok
                if !made { print("    git: \(set.err) \(wt.err) \(work.err)") }
                lead = window.openProjectTab(cwd: repo, at: nil, column: 0, group: nil, select: true)
                worker = window.openProjectTab(cwd: worktree, at: nil, column: 0, group: nil, select: false)
            }
        }
    }, done: { made && lead?.atPrompt == true && worker?.atPrompt == true && lead?.terminal.cwd != nil })

    step("a Lead with a worker ready: its pill counts the worker's work", {
        guard let lead, let worker else { return }
        let g = TabGroup(color: .purple)
        g.name = "Review"
        lead.group = g
        worker.group = g
        lead.customTitle = "Lead"
        worker.customTitle = "rev-w1"
        lead.agentForTest = AgentInfo(kind: .claude, status: .done)
        worker.agentForTest = AgentInfo(kind: .claude, status: .done)
        let p = ProjectInfo(lead: lead, name: "Review", folder: repo, group: g, ownsGroup: true)
        let w = WorkerInfo(name: "rev-w1", task: "Number the second line", worktree: ProjectTools.Worktree(branch: branch, folder: worktree, base: base), pane: worker)
        // What refreshLive would read from its worktree, kept as it is for the test.
        Projects.devFrozenLive = true
        w.live = WorkerInfo.Live(added: 3, removed: 1, commits: 1, uncommitted: 0, activity: nil, files: 2)
        p.workers = [w]
        project = p
        select(lead)
        ProjectBook.add(p)
    }, done: {
        window.redrawNowForTest()
        let c = panel.pillCounts
        return tell("pill work=\(panel.pillIsWork) \(c.files)f +\(c.added) −\(c.removed) hits=\(panel.testHits)")
            && panel.pillIsWork && c == (2, 3, 1) && panel.testHits.contains("pill") && snapshot("review-pill.png")
    })

    step("the pill opens the review on the worker, its files listed under it", {
        if let r = panel.testRect("pill") { window.click(r) }
    }, done: {
        window.redrawNowForTest()
        let hits = panel.testHits
        return tell("expanded=\(panel.expanded) reviewing=\(panel.reviewing) \(panel.testReview)")
            && panel.expanded && panel.reviewing && !panel.isAnimating && hits.contains("merge.rev-w1")
            && hits.contains("file.rev-w1:notes.txt") && hits.contains("file.rev-w1:new.txt") && snapshot("review-listed.png")
    })

    step("a file unfolds into its diff", {
        if let r = panel.testRect("file.rev-w1:notes.txt") { window.click(r) }
    }, done: {
        window.redrawNowForTest()
        // Its lines: one, two, 2, three … seven, all but the hunk's header.
        return tell("open=\(panel.testOpen) rows=\(panel.testRows.count)")
            && panel.testOpen.contains("rev-w1:notes.txt") && !panel.isAnimating && panel.testRows.count >= 8 && snapshot("review-hunk.png")
    })

    step("a click on a line starts a comment on it", {
        // "+2" (the diff's fourth row, after its header, "one" and the removed "two").
        if panel.testRows.count > 2 { window.click(panel.testRows[2]) }
    }, done: {
        window.redrawNowForTest()
        return tell("composing=\(panel.testComposing ?? "-")") && panel.testComposing == "rev-w1:notes.txt 3...3 " && panel.takesCharacters
    })

    step("and a Shift-click on the next takes it in", {
        panel.testShift = true
        if panel.testRows.count > 3 { window.click(panel.testRows[3]) }
        panel.testShift = nil
    }, done: {
        window.redrawNowForTest()
        return tell("composing=\(panel.testComposing ?? "-")") && panel.testComposing == "rev-w1:notes.txt 3...4 "
    })

    step("what's typed goes into the comment, not the terminal", {
        window.typeIntoWindow("Spell it out: two")
    }, done: {
        window.redrawNowForTest()
        return tell("composing=\(panel.testComposing ?? "-")") && panel.testComposing == "rev-w1:notes.txt 3...4 Spell it out: two"
            && snapshot("review-typing.png")
    })

    step("Enter keeps it, under its lines, with Send 1 comment", {
        _ = window.keyDown(Win.VK_RETURN, shift: false, ctrl: false, alt: false)
    }, done: {
        window.redrawNowForTest()
        let kept = panel.review?.comments["rev-w1"] ?? []
        return tell("comments=\(kept.map { ReviewComments.location($0) + " " + $0.text }) hits=\(panel.testHits.filter { $0.hasPrefix("send.") || $0.hasPrefix("c.") })")
            && panel.testComposing == nil && kept.count == 1 && kept.first.map(ReviewComments.location) == "notes.txt:2-3" && kept.first?.text == "Spell it out: two"
            && panel.testHits.contains("send.rev-w1") && panel.testHits.contains("c.edit.rev-w1.0") && snapshot("review-comment.png")
    })

    step("the worker waits for messages", {
        guard let worker else { return }
        Projects.call("wait_for", ["messages": true, "timeout_seconds": 120], for: worker) { text, _ in waited = text }
    }, done: { worker.map { Projects.waiters[$0.paneID] != nil } == true })

    step("Send gives it the comment as one message (tell_worker)", {
        if let r = panel.testRect("send.rev-w1") { window.click(r) }
    }, done: {
        window.redrawNowForTest()
        let note = panel.review?.note("rev-w1")
        return tell("note=\(note ?? "-") waited=\(waited?.prefix(160) ?? "-")") && note == "Sent 1 comment"
            && waited?.contains("Review comments on your diff (1 comment)") == true && waited?.contains("notes.txt:2-3") == true
            && waited?.contains("Spell it out: two") == true && panel.review?.comments["rev-w1"] == nil && snapshot("review-sent.png")
    })

    var merging = false
    step("Approve & merge merges its branch (merge_worker): its tab and worktree go, and the pill with them", {
        guard let r = panel.testRect("merge.rev-w1") else { return }
        window.click(r)
        merging = panel.review?.note("rev-w1") == "Merging…"
        _ = snapshot("review-merging.png")
    }, done: {
        window.redrawNowForTest()
        let merged = FileManager.default.fileExists(atPath: WindowsPath.join(repo, "new.txt"))
        let gone = worker.map { w in !window.panes.contains { $0 === w } } ?? false
        return tell("merging=\(merging) merged=\(merged) worker tab gone=\(gone) workers=\(project?.workers.map(\.name) ?? []) expanded=\(panel.expanded) work=\(panel.pillIsWork)")
            && merging && merged && gone && project?.workers.isEmpty == true && !panel.expanded && !panel.pillIsWork
            && !FileManager.default.fileExists(atPath: worktree) && snapshot("review-merged.png")
    })

    step("the project ends, its tabs closed", {
        Projects.devFrozenLive = false
        if let project { ProjectBook.remove(project) }
        for t in [worker, lead] { if let t, let i = window.panes.firstIndex(where: { $0 === t }) { window.closeTab(i) } }
        select(main)
    }, done: {
        guard window.panes.count == before, window.activePane === main else { return false }
        try? FileManager.default.removeItem(atPath: root)
        return true
    })
    return steps
}
