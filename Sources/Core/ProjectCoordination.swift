import Foundation

// The coordination engine's logic that doesn't depend on the system: workers' changes compared for collisions, wait_for's
// watch, the project's settings and jobs in words, and the git facts of a member's context. Each system finds its tabs
// and runs its shell (`sh`, given here as a closure: Git for Windows' sh on Windows) and calls these. Foundation only:
// Windows reads it too.

/// A shell script run in a folder: whether it exited 0, and what it printed.
typealias ProjectShell = (_ script: String, _ folder: String, _ timeout: TimeInterval) -> (ok: Bool, out: String)

extension ProjectCollisions {
    /// Exits 0 while the folder's repository is partway through a merge, rebase, cherry-pick or revert.
    static let busyScript = "g=$(git rev-parse --git-dir 2>/dev/null) || exit 1; for f in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply; do [ -e \"$g/$f\" ] && exit 0; done; exit 1"

    /// A worker's own work: from where its branch meets the nearest of the repository's own branches (its start, unless
    /// it was reset or rebased onto another, like main), so a worker moved onto another base isn't taken to have changed
    /// everything between the two. Prints that base, \037, its diff, \036, its untracked files.
    static func workerScript(base: String) -> String {
        "b=\(shellQuote(base)); best=$(git merge-base HEAD \"$b\" 2>/dev/null || echo \"$b\"); n=$(git rev-list --count \"$best\"..HEAD 2>/dev/null || echo 999999); "
            + "for r in $(git for-each-ref --format='%(refname:short)' refs/heads | grep -v '^solanum/'); do m=$(git merge-base HEAD \"$r\" 2>/dev/null) || continue; "
            + "c=$(git rev-list --count \"$m\"..HEAD 2>/dev/null) || continue; if [ \"$c\" -lt \"$n\" ]; then n=$c; best=$m; fi; done; "
            + "printf '%s\\037' \"$best\"; git diff -U0 --no-color --no-ext-diff \"$best\" 2>/dev/null; printf '\\036'; git ls-files --others --exclude-standard"
    }

    /// The Lead's uncommitted changes, from its checkout's top: its diff, \036, its untracked files.
    static let leadScript = "cd \"$(git rev-parse --show-toplevel 2>/dev/null || pwd)\" && git diff -U0 --no-color --no-ext-diff HEAD 2>/dev/null; printf '\\036'; git ls-files --others --exclude-standard 2>/dev/null"

    /// What `workerScript` or `leadScript` printed: the files changed and their hunks, and (a worker's) its base.
    static func parseChanges(_ output: String, worker: Bool) -> (files: [String: [Hunk]], base: String?) {
        var out = output
        var base: String?
        if worker, let cut = out.firstIndex(of: "\u{1F}") {
            let b = out[..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
            if b.count >= 7, b.allSatisfy(\.isHexDigit) { base = b }
            out = String(out[out.index(after: cut)...])
        }
        let parts = out.components(separatedBy: "\u{1E}")
        let new = parts.count > 1 ? ProjectChecks.lines(parts[1]).filter { !$0.isEmpty } : []
        return (hunks(parts[0], new: new), base)
    }

    /// Each worker's changed files and lines (against the commit it started from), and the Lead's uncommitted ones,
    /// compared (off the main thread).
    /// Nil while the Lead's folder is partway through a merge, rebase, cherry-pick or revert: what git has put in its working
    /// tree then isn't the Lead's own work, and would read as every merged file colliding.
    /// Also each worker's base as it is now (where its branch meets the nearest of the repository's own branches), for the
    /// worker to take when it's moved (reset or rebased onto another branch), so its diff, line counts and report do too.
    static func compare(workers: [(name: String, folder: String, base: String)], lead: String?, sh: ProjectShell) -> (collisions: [Collision]?, bases: [String: String]) {
        var bases: [String: String] = [:]
        if let lead, sh(busyScript, lead, 5).ok { return (nil, bases) }
        var all: [(who: String, files: [String: [Hunk]])] = []
        for w in workers where FileManager.default.fileExists(atPath: w.folder) {
            let r = parseChanges(sh(workerScript(base: w.base), w.folder, 20).out, worker: true)
            if let b = r.base { bases[w.name] = b }
            if !r.files.isEmpty { all.append((w.name, r.files)) }
        }
        guard all.count + (lead == nil ? 0 : 1) >= 2 else { return ([], bases) }
        if let lead {
            let files = parseChanges(sh(leadScript, lead, 20).out, worker: false).files
            if !files.isEmpty { all.append((self.lead, files)) }
        }
        // A file that's the same on both sides (one took the other's commit, say) merges without a word from git: left out.
        let folders = Dictionary(workers.map { ($0.name, $0.folder) }, uniquingKeysWith: { a, _ in a })
        var leadTop: String??
        func blob(_ who: String, _ file: String) -> String? {
            let dir: String?
            if who == self.lead {
                if leadTop == nil { leadTop = .some(lead.map { sh("git rev-parse --show-toplevel", $0, 5).out.trimmingCharacters(in: .whitespacesAndNewlines) }) }
                dir = leadTop ?? nil
            } else {
                dir = folders[who]
            }
            guard let dir, !dir.isEmpty else { return nil }
            let r = sh("git hash-object -- \(shellQuote(file)) 2>/dev/null", dir, 5)
            let h = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            return r.ok && !h.isEmpty ? h : nil
        }
        let found = find(all).filter { c in
            guard let a = blob(c.a, c.file), let b = blob(c.b, c.file) else { return true }
            return a != b
        }
        return (found, bases)
    }

    /// The collisions found, sorted into those to keep for the UI and what the Lead's to be told of them now: each pair
    /// and file once (`told` remembers), and a pair overlapping in too many files to be their own work in one line.
    /// `here`: the workers still in the project (one merged or closed while this was being read is gone), and `lead`.
    static func sift(_ found: [Collision], here: Set<String>, told: inout Set<String>) -> (kept: [Collision], messages: [String]) {
        var kept = found.filter { here.contains($0.a) && here.contains($0.b) }
        var messages: [String] = []
        // A pair overlapping in that many files isn't two workers' work meeting (one's branch moved, or the Lead's checkout
        // is mid-way through something): one line about it, not a warning for each file.
        let pairs = Dictionary(grouping: kept) { "\($0.a)\u{0}\($0.b)" }
        for (key, list) in pairs.sorted(by: { $0.key < $1.key }) where list.count > 40 {
            kept.removeAll { "\($0.a)\u{0}\($0.b)" == key }
            guard told.insert("bulk:" + key).inserted, let c = list.first else { continue }
            let who = c.b == lead ? "\(c.a) and your checkout" : "\(c.a) and \(c.b)"
            messages.append("[Solanum] \(who) seem to overlap in \(list.count) files, too many to be their own work meeting (a branch reset or rebased onto another, or a checkout partway through a merge); left out of the collision warnings.")
        }
        for c in kept where told.insert(c.key).inserted {
            // Told it overlaps, there's no need to say again that they're apart.
            if c.lines == nil, told.contains(Collision(a: c.a, b: c.b, file: c.file, lines: 1...1).key) { continue }
            messages.append(message(c))
        }
        return (kept, messages)
    }
}

extension ProjectUsage {
    /// What the budget calls for now that the workers have used `used`: the Lead warned (its message), or those
    /// working stopped; nil when it's no further along than `level` (which it then is).
    enum Step: Equatable {
        case warn(String)
        case stop
    }

    static func step(used: Int, budget: Int, level: inout Level, workers: [(name: String, tokens: Int)]) -> Step? {
        guard budget > 0 else { return nil }
        let now = self.level(used: used, budget: budget)
        guard now > level else { return nil }
        level = now
        if now == .warned {
            let top = workers.sorted { $0.tokens > $1.tokens }.prefix(4).map { (name: $0.name, tokens: $0.tokens) }
            return .warn(warning(used: used, budget: budget, top: Array(top)))
        }
        return .stop
    }
}

extension ProjectChecks {
    /// Why merge_worker won't merge a worker's branch as its checks stand (with what to do, unless forced), and whether
    /// they're to be run again now (they ran on another commit, or not at all).
    static func refusal(_ gate: Gate, name: String, head: String, state: State?, command: String, force: Bool) -> (why: String, recheck: Bool) {
        var why: String
        switch gate {
        case .running: why = "\(name)'s checks are still running"
        case .failed: why = "\(name)'s checks failed on \(head)" + (state.map { "\n" + reportLine($0, command: command) } ?? "")
        case .stale(let c): why = "\(name)'s branch has moved since its checks ran (on \(c); it's at \(head))"
        case .notRun: why = "\(name)'s checks haven't run on it"
        }
        let recheck: Bool
        switch gate { case .stale, .notRun: recheck = true; default: recheck = false }
        if force { return (" (Forced: " + (why.split(separator: "\n").first.map(String.init) ?? why) + ".)", recheck) }
        switch gate {
        case .failed: why += "\nAsk it to fix them (tell_worker), or merge anyway with force: true."
        default: why += ". They're running now: wait_for worker \"\(name)\" returns when they're done, then merge; or merge now with force: true."
        }
        return (why + " Nothing was merged.", recheck)
    }
}

/// The project's settings (checks and budget), as start_workers, propose_plan and project_settings take them and as
/// they're told.
enum ProjectSettings {
    /// The keys a plan's settings go by (propose_plan keeps them for start_workers).
    static let keys = ["warm", "checks", "budget_tokens"]

    /// What `args` set: the checks command (trimmed; "" turns them off) and the budget (0: none).
    static func parse(_ args: [String: Any]) -> (checks: String?, budget: Int?) {
        let checks = (args["checks"] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let budget = ProjectWaits.number(args["budget_tokens"]).map { max(0, Int($0)) }
        return (checks, budget)
    }

    /// project_settings' answer.
    static func text(project: String, checks: String, budget: Int, used: Int, spent: Bool) -> String {
        var lines = ["Project \"\(project)\":"]
        lines.append(checks.isEmpty ? "- Checks: none (checks sets a command run in each worker's folder when it reports)." : "- Checks: \(checks), run in each worker's folder when it reports.")
        if budget > 0 {
            let pct = Int((Double(used) / Double(budget) * 100).rounded())
            lines.append("- Budget: \(ProjectReports.tokens(budget)) tokens; the workers have used \(ProjectReports.tokens(used)) (\(pct)%)" + (spent ? ", so it's spent: new workers won't start until it's raised." : "."))
        } else {
            lines.append("- Budget: none; the workers have used \(ProjectReports.tokens(used)) tokens.")
        }
        return lines.joined(separator: "\n")
    }

    /// The same in one line, for project_status ("" when there are neither checks nor a budget).
    static func brief(project: String, checks: String, budget: Int, used: Int, spent: Bool) -> String {
        guard !checks.isEmpty || budget > 0 else { return "" }
        return text(project: project, checks: checks, budget: budget, used: used, spent: spent).split(separator: "\n").dropFirst().map { String($0.dropFirst(2)) }.joined(separator: " ")
    }

    /// Why start_workers starts none: the budget's spent, and this call doesn't raise it far enough.
    static func spentRefusal(used: Int, budget: Int, args: [String: Any]) -> String? {
        let raised = ProjectWaits.number(args["budget_tokens"]).map { ProjectUsage.level(used: used, budget: Int($0)) != .spent } ?? false
        if raised { return nil }
        return "The project's token budget is spent (\(ProjectReports.tokens(used)) of \(ProjectReports.tokens(budget))), so no more workers start. Raise it with budget_tokens (here or in project_settings) if the user agrees. Nothing was started."
    }
}

extension ProjectWaits {
    /// How a command or GitHub run wait_for runs is named.
    static func jobName(_ ask: Ask) -> String {
        ask.command.map { "`\($0.count > 80 ? String($0.prefix(80)) + "…" : $0)`" } ?? "GitHub Actions run \(ask.githubRun ?? "latest")"
    }

    /// A finished job, for Claude.
    static func jobResult(id: String, what: String, exit: Int32?, seconds: TimeInterval, output: String, log: String) -> String {
        let tail = ProjectChecks.tail(output, lines: 30)
        let status = exit == 0 ? "succeeded (exit 0)" : "failed (exit \(exit ?? -1))"
        return "\(what) \(status) after \(ProjectChecks.short(seconds)) (\(id)).\n" + (tail.isEmpty ? "(It printed nothing.)" : "Its last lines:\n" + tail) + "\n(All of its output: \(log))"
    }

    /// The most jobs left running at once.
    static let maxJobs = 12
    static let tooManyJobs = "12 of wait_for's jobs are still running; wait on those (job) before starting more."

    /// What a wait watches, each looked at by the system that runs it: the call given up, reports waiting, the worker
    /// gone, the job ended (its result), messages come. Each nil when it isn't watched.
    struct Watch {
        var gone: () -> Bool = { false }
        var reports: (() -> String?)?
        var workerGone: (() -> String?)?
        var job: (() -> String?)?
        var messages: (() -> [String])?
        /// The path watched, as asked and as found.
        var path: (asked: String, full: String)?
        /// The folder a branch is watched in.
        var folder = ""
        var sh: ProjectShell = { _, _, _ in (false, "") }
        var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    }

    /// Where a branch is (its commit), or "none".
    static func branchScript(_ b: String) -> String { "git rev-parse -q --verify \(shellQuote(b + "^{commit}")) || echo none" }

    /// Waits (on the calling thread, a second at a time) until one of what `w` watches happens, or the timeout: its answer,
    /// and whether that's an error. `job`: the job it started or waits on, for the answer at the timeout.
    static func watch(_ ask: Ask, _ w: Watch, job: String?) -> (text: String, error: Bool) {
        var pathWas = w.path.map { signature($0.full) }
        let branchScript = ask.branch.map(branchScript)
        var branchWas = branchScript.map { w.sh($0, w.folder, 10).out.trimmingCharacters(in: .whitespacesAndNewlines) }
        if branchWas == "none", let b = ask.branch, !w.sh("git rev-parse --git-dir", w.folder, 10).ok {
            return ("Your folder isn't in a git repository, so there's no branch \(b) to watch.", true)
        }
        let start = Date()
        let deadline = start.addingTimeInterval(ask.timeout)
        var tick = 0
        while Date() < deadline {
            w.sleep(1)
            tick += 1
            if w.gone() { return ("(The call was given up.)", true) }
            if let r = w.reports?() { return (r, false) }
            if let g = w.workerGone?() { return (g, false) }
            if let j = w.job?() { return (j, false) }
            if let got = w.messages?(), !got.isEmpty { return (got.joined(separator: "\n\n"), false) }
            if let p = w.path, tick % 2 == 0, let was = pathWas {
                let now = signature(p.full)
                if now != was { return ("\(p.asked) \(change(from: was, to: now)).", false) }
                pathWas = now
            }
            if let s = branchScript, let b = ask.branch, tick % 5 == 0, let was = branchWas {
                let now = w.sh(s, w.folder, 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
                if now != was {
                    if now == "none" { return ("Branch \(b) is gone (it was at \(was.prefix(10))).", false) }
                    let log = w.sh("git log --oneline -5 \(was == "none" ? "" : shellQuote(was) + "..")\(shellQuote(now))", w.folder, 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
                    return ("Branch \(b) " + (was == "none" ? "appeared, at \(now.prefix(10))" : "moved from \(was.prefix(10)) to \(now.prefix(10))") + (log.isEmpty ? "." : ":\n" + log), false)
                }
                branchWas = now
            }
        }
        return (stillWaiting(ask, after: Date().timeIntervalSince(start), job: job), false)
    }
}

extension ProjectNotes {
    /// Why post_note won't post `text` (nil: it will).
    static func refusal(_ text: String) -> String? {
        if text.isEmpty { return "Say what the note is (text)." }
        if text.count > maxLength { return "Notes are for short facts (at most \(maxLength) characters); tell_worker or tell_lead for more." }
        return nil
    }

    /// What the Lead's told of a worker's note.
    static func leadCopy(from: String, text: String) -> String { "[Solanum] Note from \"\(from)\" on the project's board: \(text)" }

    /// post_note's answer: who gets it.
    static func posted(to others: [String], lead: Bool) -> String {
        let who = others.isEmpty ? "no other workers yet" : others.joined(separator: ", ")
        return "Posted. It goes to \(who)\(lead ? " and the Lead" : ""): those working get it as they go, the rest with their next message."
    }

    /// `notes` with `note` added, the oldest dropped past `maxNotes`.
    static func adding(_ note: Note, to notes: [Note]) -> [Note] {
        let all = notes + [note]
        return all.count > maxNotes ? Array(all.suffix(maxNotes)) : all
    }

    /// Notes a member hasn't seen, put before a message for it.
    static func withNotes(_ message: String, unread: [Note]) -> String {
        unread.isEmpty ? message : self.message(unread) + "\n\n" + message
    }
}

extension ContextDigest {
    /// The git facts of a member's context: its commits and changed files (a worker's since `base`, the Lead's latest and
    /// uncommitted), and the Lead's branch. Run in `folder`.
    static func gitFacts(_ m: inout Member, folder: String, base: String?, sh: ProjectShell) {
        guard FileManager.default.fileExists(atPath: folder) else { return }
        let script: String
        if let base {
            let b = shellQuote(base)
            script = "git log --oneline -n 10 \(b)..HEAD 2>/dev/null; printf '\\036'; git diff --name-only \(b) 2>/dev/null | head -n 40; git ls-files --others --exclude-standard | head -n 20"
        } else {
            script = "git log --oneline -n 6 2>/dev/null; printf '\\036'; git status --porcelain 2>/dev/null | cut -c4- | head -n 40"
        }
        let parts = sh(script, folder, 15).out.components(separatedBy: "\u{1E}")
        func lines(_ i: Int) -> [String] {
            parts.indices.contains(i) ? ProjectChecks.lines(parts[i]).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } : []
        }
        m.commits = lines(0)
        var seen = Set<String>()
        m.changed = lines(1).filter { seen.insert($0).inserted }
        if m.isLead, m.branch == nil {
            let b = sh("git rev-parse --abbrev-ref HEAD", folder, 5).out.trimmingCharacters(in: .whitespacesAndNewlines)
            if !b.isEmpty { m.branch = b }
        }
    }

    /// A member's context at `depth` (summary or recent), labelled as another session's: its transcript (at
    /// `transcript`, when there is one) read, and its branch's facts asked of git in `gitFolder`. Off the main thread.
    static func text(_ member: Member, transcript: String?, gitFolder: String?, base: String?, depth: String, sh: ProjectShell) -> String {
        var m = member
        if let dir = gitFolder { gitFacts(&m, folder: dir, base: base, sh: sh) }
        var session = Session()
        if let path = transcript {
            let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
            let limit = 8 << 20
            if let data = ClaudeTranscript.tail(of: path, bytes: limit) {
                // A worker's first prompt is its brief, when the transcript's read from its start.
                session = read(data, worker: !m.isLead && size <= limit, folder: m.folder)
            }
        }
        let body = depth == "recent" ? recent(session, of: m) : summary(session, of: m)
        return labelled(body, of: m, depth: depth)
    }

    /// read_context's refusals: no name, or a depth it doesn't know.
    static func readRefusal(name: String, depth: String) -> String? {
        if name.isEmpty { return "Say whose context (name): \"lead\", or a worker's name." }
        if !readDepths.contains(depth) { return "depth is summary or recent." }
        return nil
    }

    /// There's no member of that name (`workers`: the project's).
    static func noMember(_ name: String, workers: [String]) -> String {
        "There's no member named \"\(name)\" in this project: \"lead\" for the Lead" + (workers.isEmpty ? " (it has no workers yet)." : ", or a worker: " + workers.joined(separator: ", ") + ".")
    }
}
