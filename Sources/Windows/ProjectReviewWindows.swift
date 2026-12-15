import Foundation
import WinSDK

// The review of a project's workers, in its Lead's files-changed panel (PromptChangesPanel.swift draws it), as on the
// Mac (ProjectReview.swift there). On a Lead's tab the files-changed pill (and the edge strip's files bar, which stands
// for it) speaks for the workers' work not yet merged: how many files, and the lines added and removed, across them.
// Its panel lists that work worker by worker, ready ones first: each with its chip in its state's color, its branch,
// +N −M, "Ready to review" or "Working", Approve & merge, and Send N comments once there are some; then its files, each
// unfolding into its diff. A click on a diff's line (Shift-click for the lines between) leaves a comment for that
// worker; they go to it as one message (tell_worker), and Approve & merge is merge_worker, both as the Lead would call
// them. What's kept (the diffs read, the comments waiting, what just happened) is Core's ReviewState.
//
// It opens from the pill or the edge strip's files bar on a Lead, and the palette's "Projects: Review" (from a worker's
// tab, on that worker). With no workers, or nothing unmerged, the Lead's pill is its own latest prompt's changes, as any
// tab's is.

enum ProjectReview {
    /// Each Lead's review, by its pane.
    private static var reviews: [String: LeadReview] = [:]

    static func review(for lead: TerminalPane) -> LeadReview {
        watch()
        if let r = reviews[lead.paneID] { return r }
        let r = LeadReview(leadPane: lead.paneID)
        reviews[lead.paneID] = r
        return r
    }

    /// The pane is a project's Lead.
    static func isLead(_ pane: TerminalPane) -> Bool { ProjectBook.led(by: pane) != nil }

    /// The Lead's panel is open on its workers' work.
    static func isOpen(_ lead: TerminalPane) -> Bool {
        guard let panel = lead.host?.promptPanel else { return false }
        return panel.pane === lead && panel.expanded && panel.reviewing
    }

    /// Opens the Lead's files-changed panel on its workers' work, its tab brought to the front: unfolded on `worker`, else
    /// on the first ready worker, else the first listed. With nothing to review, a beep and a word saying so. Whether it
    /// opened.
    @discardableResult
    static func open(_ lead: TerminalPane, worker: String? = nil) -> Bool {
        guard isLead(lead), let window = lead.host else { _ = MessageBeep(UINT(bitPattern: -1)); return false }
        let r = review(for: lead)
        guard AppSettings.shared.filesChangedPill, !r.listed.isEmpty else {
            _ = MessageBeep(UINT(bitPattern: -1))
            let said = r.workers.isEmpty ? "No workers to review" : "No worker has changes to review yet"
            TerminalWindow.postNotice(NoticeRules.Card(title: "Review", mark: .needsInput, lines: [said]), about: lead, lifetime: 4)
            return false
        }
        if let i = window.panes.firstIndex(where: { $0 === lead }) { window.selectTab(i) }
        window.promptPanel.openReview(on: lead, worker: worker)
        return true
    }

    /// The palette's "Projects: Review": from a Lead, folds its panel if it's open on the workers' work, else opens it;
    /// from a worker's tab, its Lead's panel unfolded on that worker.
    static func toggle(in window: TerminalWindow) {
        guard !window.panes.isEmpty, let p = ProjectBook.project(of: window.activePane), let lead = p.lead else { _ = MessageBeep(UINT(bitPattern: -1)); return }
        let pane = window.activePane
        if lead === pane, isOpen(lead) { return window.promptPanel.collapse() }
        open(lead, worker: ProjectBook.worker(pane)?.worker.name)
    }

    static func paletteItems(for window: TerminalWindow) -> [PaletteItem] {
        guard !window.panes.isEmpty, ProjectBook.project(of: window.activePane) != nil else { return [] }
        return [PaletteItem(title: "Projects: Review", category: "the workers' changes: comment on them, merge them") { [weak window] in
            if let window { toggle(in: window) }
        }]
    }

    /// Follows the projects (from the first panel made): each Lead's review keeps up with its workers.
    static func watch() {
        guard !watching else { return }
        watching = true
        ProjectBook.onChange.append { projectsChanged() }
    }
    private static var watching = false

    private static func projectsChanged() {
        // A project that ended takes its review with it.
        let leads = ProjectBook.projects.compactMap(\.lead)
        let ids = Set(leads.map(\.paneID))
        for k in reviews.keys where !ids.contains(k) { reviews[k] = nil }
        for lead in leads {
            guard let r = reviews[lead.paneID] else { continue }
            r.refresh()
            r.onChange?()
        }
    }
}

// MARK: A Lead's review

/// A Lead's review: its workers found in their tabs, their diffs read and the tools called for it; what's kept is Core's
/// ReviewState, as on the Mac.
final class LeadReview {
    let leadPane: String
    let state = ReviewState()
    /// Comments waiting to be sent, by worker (kept while the panel's folded).
    var comments: [String: [ReviewComment]] {
        get { state.comments }
        set { state.comments = newValue }
    }
    var watching: Bool {
        get { state.watching }
        set { state.watching = newValue }
    }
    /// Something changed: the pill and panel redraw.
    var onChange: (() -> Void)? {
        get { state.onChange }
        set { state.onChange = newValue }
    }

    init(leadPane: String) { self.leadPane = leadPane }

    var pane: TerminalPane? { Projects.pane(leadPane) }

    /// One of the Lead's workers, as the panel lists it.
    struct Worker {
        let pane: TerminalPane
        let info: WorkerInfo
        var name: String { info.name }
        /// Done, with work to review (as the rail says it).
        let ready: Bool
        /// Its chip's color: a ready worker's green, else its state's.
        let color: UInt32
        let files: Int
        let added: Int
        let removed: Int
    }

    private static func facts(_ l: WorkerInfo.Live) -> ReviewState.Facts {
        ReviewState.Facts(added: l.added, removed: l.removed, commits: l.commits, uncommitted: l.uncommitted, files: l.files)
    }

    /// A worker's state as the rail says it, with what makes it ready (its work, a shared one's changes).
    private static func said(_ w: WorkerInfo, _ pane: TerminalPane) -> (ready: Bool, color: UInt32) {
        var f = AgentRailStatus.Worker(exited: pane.host == nil, starting: pane.pendingCommand != nil || pane.shellProcessID == 0, status: pane.agentShown?.status,
                                       activity: w.live.activity, hold: pane.hold, commits: w.live.commits, uncommitted: w.live.uncommitted, lastMerge: w.lastMerge)
        f.shared = w.worktree == nil
        f.changed = w.live.added + w.live.removed
        let ready = AgentRailStatus.ready(f)
        let color: UInt32
        switch AgentRailStatus.worker(f).1 {
        case .dim: color = TerminalPalette.mix(TerminalPalette.foreground, TerminalPalette.background, 0.45)
        case .status(let s): color = s.rgb
        case .hold(let h): color = h.rgb
        }
        return (ready, ready ? AgentStatus.done.rgb : color)
    }

    /// The project's workers that have tabs, in their tabs' order, across the windows.
    var workers: [Worker] {
        guard let lead = pane, let p = ProjectBook.led(by: lead) else { return [] }
        let tabs = Projects.allPanes
        func place(_ t: TerminalPane) -> Int { tabs.firstIndex { $0 === t } ?? .max }
        let ordered = p.workers.compactMap { w in w.pane.map { (w, $0) } }.sorted { place($0.1) < place($1.1) }
        return ordered.map { w, t in
            let s = Self.said(w, t)
            // Its diff once read (and still current), else what the rail counts.
            let c = state.counts(w.name, Self.facts(w.live))
            return Worker(pane: t, info: w, ready: s.ready, color: s.color, files: c.files, added: c.added, removed: c.removed)
        }
    }

    /// The workers listed: ready ones first, then working ones; none that hasn't changed anything.
    var listed: [Worker] { Self.listed(workers) }

    private static func listed(_ all: [Worker]) -> [Worker] {
        ReviewComments.listed(all, ready: \.ready, changed: { ReviewState.changed(($0.files, $0.added, $0.removed)) })
    }

    /// What the pill and the edge strip's bar count: the listed workers' files and lines, added up; nil with none.
    var tally: (files: Int, added: Int, removed: Int)? { ReviewState.tally(listed.map { ($0.files, $0.added, $0.removed) }) }

    func files(_ name: String) -> [DiffFile]? { state.files(name) }
    func isReading(_ name: String) -> Bool { state.isReading(name) }
    func note(_ name: String) -> String? { state.note(name) }

    /// The workers changed: what's kept for one gone is let go, and while the panel's open, each listed worker's diff is
    /// read again if it may have changed.
    func refresh() {
        let all = workers
        state.keep(only: Set(all.map(\.name)))
        for w in Self.listed(all) where state.wantsRead(w.name, Self.facts(w.info.live)) { loadDiff(w.name) }
    }

    /// Reads a worker's whole diff (its worktree since its base, or what it changed in the Lead's folder), off the
    /// window's thread.
    func loadDiff(_ name: String) {
        guard let w = workers.first(where: { $0.name == name })?.info, !state.isReading(name) else { return }
        let (script, dir): (String, String?) = w.worktree.map { (ReviewComments.diffScript(base: $0.base), $0.folder) }
            ?? (ReviewComments.sharedDiffScript(claims: w.claims), pane.flatMap(Projects.folder(of:)))
        guard let dir, state.beginReading(name) else { return }
        let facts = Self.facts(w.live)
        startThread { [weak self] in
            let files = ReviewComments.files(Projects.sh(script, in: dir, timeout: 30).out)
            TerminalWindow.onAnyWindowThread { self?.state.read(name, facts: facts, files: files) }
        }
    }

    /// Where a worker's file is on disk.
    func absolute(_ name: String, _ path: String) -> String? {
        guard let w = workers.first(where: { $0.name == name })?.info else { return nil }
        let base = w.worktree?.folder ?? pane.flatMap(Projects.folder(of:))
        return base.map { WindowsPath.join($0, Projects.windowsPath(path)) }
    }

    /// Approve & merge: merges a worker (merge_worker, as the Lead would, with its checks), telling the Lead how it went.
    func merge(_ name: String) {
        guard let pane else { return }
        state.merging(name)
        Projects.call("merge_worker", ["name": name], for: pane) { [weak self] text, failed in
            guard let self else { return }
            Projects.tell(pane, self.state.merged(name, text: text, failed: failed))
            self.refresh()
            self.onChange?()
        }
    }

    /// Sends the comments waiting for `name` as one message (tell_worker, as the Lead would), and tells the Lead.
    func sendComments(_ name: String) {
        guard let pane, let s = state.sending(name) else { return }
        Projects.call("tell_worker", ["name": name, "message": s.message], for: pane) { [weak self] text, failed in
            guard let self, let told = self.state.sent(name, count: s.count, text: text, failed: failed) else { return }
            Projects.tell(pane, told)
        }
    }

    var devState: String {
        "listed=\(listed.map { "\($0.name)(\($0.ready ? "ready" : "working") \($0.files)f +\($0.added) −\($0.removed))" }) "
            + "tally=\(tally.map { "\($0.files)f +\($0.added) −\($0.removed)" } ?? "-") " + state.devState
    }
}
