import AppKit

// The Projects engine's newer parts on the Mac (Projects.swift has the rest): checks run when a worker reports
// (ProjectChecks), its tokens counted and the project's budget kept (ProjectUsage), workers' changes compared for
// collisions (ProjectCollisions), the notes board and messages between workers, wait_for and the jobs it runs
// (ProjectWaits), and warm starts (WarmStart). The UI reads them through checkState(of:), usage(of:), collisions(in:)
// and notes(of:).

extension Projects {
    // MARK: For the UI

    /// How a worker's checks went the last time they ran (nil: the project has none, or none have run on it).
    static func checkState(of w: WorkerInfo) -> ProjectChecks.State? { w.check }

    /// A worker's tokens so far, counted from its transcript every few seconds (nil before it has one).
    static func usage(of w: WorkerInfo) -> ProjectUsage.Tokens? { w.usage.offset > 0 ? w.usage.sum : nil }

    /// A project's workers' tokens in all, those gone from it included.
    static func usage(of p: ProjectInfo) -> ProjectUsage.Tokens {
        projectWorkers(p).reduce(p.pastUsage) { $0 + $1.info.usage.sum }
    }

    /// Files two workers (or one and the Lead's uncommitted changes) have both changed, as last compared.
    static func collisions(in p: ProjectInfo) -> [ProjectCollisions.Collision] { p.collisions }

    /// The project's notes board, oldest first.
    static func notes(of p: ProjectInfo) -> [ProjectNotes.Note] { p.notes }

    /// A project's worker tabs, with their panes.
    static func projectWorkers(_ p: ProjectInfo) -> [(info: WorkerInfo, tab: TabSession)] {
        guard let lead = p.lead, let column = lead.owner as? TabColumn, let g = lead.group, g.project === p else { return [] }
        return column.tabs(in: g).compactMap { t in t.worker.map { ($0, t) } }
    }

    static func allProjects() -> [ProjectInfo] {
        var seen = Set<ObjectIdentifier>()
        return ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs).compactMap { $0.group?.project }
            .filter { $0.lead != nil && seen.insert(ObjectIdentifier($0)).inserted }
    }

    // MARK: Checks

    /// Runs the project's checks in a worker's folder (on the project's checks queue, so one worker's at a time; this
    /// thread waits), keeping its output in a log. Its state as they end.
    /// `command`, `project` (its name), `env` and `queue` are the project's, read on the main thread.
    static func runChecks(_ w: WorkerInfo, command: String, project: String, env: [String: String], queue: DispatchQueue) -> ProjectChecks.State? {
        guard !command.isEmpty, let wt = w.worktree, FileManager.default.fileExists(atPath: wt.folder) else { return nil }
        let folder = w.cwd.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? wt.folder
        DispatchQueue.main.async { w.check = .queued; changed() }
        return queue.sync {
            let head = sh("git rev-parse --short HEAD", in: wt.folder, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
            let dir = (tempFolder as NSString).appendingPathComponent("solanum-checks")
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let stamp = Int(Date().timeIntervalSince1970)
            let log = (dir as NSString).appendingPathComponent("\(ProjectTools.cleanName(project) ?? "project")-\(w.name)-\(stamp).log")
            let start = Date()
            DispatchQueue.main.async { w.check = .running(since: start); changed() }
            // Its output goes to the log; its exit status is what's printed.
            let script = "( " + ProjectChecks.script(command, name: w.name, index: w.index, env: env) + " ) > " + shellQuote(log) + " 2>&1; echo $?"
            let r = sh(script, in: folder, timeout: ProjectChecks.timeout + 60)
            let took = Date().timeIntervalSince(start)
            let output = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
            let status = Int32(r.out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
            let state: ProjectChecks.State = status == 0 ? .passed(seconds: took, commit: head, log: log)
                : .failed(seconds: took, commit: head, exit: status, tail: ProjectChecks.tail(output), log: log)
            DispatchQueue.main.async { w.check = state; changed() }
            return state
        }
    }

    /// Runs a worker's checks again in the background (its branch moved since they ran), without a report.
    static func recheck(_ w: WorkerInfo, project p: ProjectInfo) {
        w.check = .queued
        let (command, name, env, queue) = (p.checks, p.name, p.env, p.checkQueue)
        Thread.detachNewThread {
            guard let state = runChecks(w, command: command, project: name, env: env, queue: queue) else { return }
            // The Lead hears how they went (and a wait_for on the worker returns).
            DispatchQueue.main.async {
                p.pending.append("[Solanum] \"\(w.name)\": " + ProjectChecks.reportLine(state, command: command))
                deliverSoon()
            }
        }
    }

    private static func changed() { NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil) }

    // MARK: The engine's pass

    private static var engineTimer: Timer?
    private static var engineBusy = false
    private static var engineTicks = 0

    /// Every 10 seconds while any project has workers: tokens counted (and the budget kept), notes handed out, forks'
    /// copied transcripts tidied, and every third time workers' changes compared.
    static func startEngine() {
        guard engineTimer == nil else { return }
        engineTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { t in
            let projects = allProjects().filter { !projectWorkers($0).isEmpty }
            if projects.isEmpty, waiters.isEmpty {
                t.invalidate()
                engineTimer = nil
                return
            }
            engineTick(projects)
        }
        DispatchQueue.main.async { engineTick(allProjects()) }
    }

    static func engineTick(_ projects: [ProjectInfo]) {
        deliverNotes()
        tidyForks()
        guard !engineBusy else { return }
        engineBusy = true
        engineTicks += 1
        let compare = engineTicks % 3 == 1
        // What to read, gathered here; read off the main thread.
        let counting: [(WorkerInfo, String?, ProjectUsage.Counter)] = projects.flatMap(projectWorkers).map { w in
            if let id = session(of: w.tab.focusedPane) ?? devSession(w.info.name) { w.info.session = id }
            return (w.info, w.info.session, w.info.usage)
        }
        let scans: [(ProjectInfo, [(String, String, String)], String?)] = compare ? projects.map { p in
            let workers = projectWorkers(p).compactMap { w in w.info.worktree.map { (w.info.name, $0.folder, $0.base) } }
            return (p, workers, allPanes.first { $0.paneID == p.leadPane }?.currentDirectory)
        } : []
        DispatchQueue.global(qos: .utility).async {
            let counted = counting.map { (info, session, counter) -> (WorkerInfo, ProjectUsage.Counter) in
                (info, session.map { count(counter, transcript: $0) } ?? counter)
            }
            let found = scans.map { ($0.0, compareChanges(workers: $0.1, lead: $0.2)) }
            DispatchQueue.main.async {
                engineBusy = false
                for (info, c) in counted where c.offset != info.usage.offset { info.usage = c }
                for p in projects { keepBudget(p) }
                for (p, result) in found {
                    // A worker moved onto another base (reset or rebased): its worktree's base follows, so its diff, line
                    // counts, files bar and report measure its own work, not everything between the two bases.
                    for w in projectWorkers(p) {
                        guard let wt = w.info.worktree, let b = result.bases[w.info.name], !wt.base.hasPrefix(b), !b.hasPrefix(wt.base) else { continue }
                        w.info.worktree = ProjectTools.Worktree(branch: wt.branch, folder: wt.folder, base: b)
                    }
                    if let collisions = result.collisions { noteCollisions(collisions, in: p) }
                }
                if !counted.isEmpty || !found.isEmpty { changed() }
            }
        }
    }

    /// A counter brought up to date with what's been added to a session's transcript (off the main thread).
    static func count(_ counter: ProjectUsage.Counter, transcript id: String) -> ProjectUsage.Counter {
        guard let path = transcriptPath(id), let h = FileHandle(forReadingAtPath: path) else { return counter }
        defer { try? h.close() }
        var c = counter
        let size = (try? h.seekToEnd()) ?? 0
        if size < c.offset { c.reset() }
        guard size > c.offset else { return c }
        try? h.seek(toOffset: c.offset)
        // A long transcript is read in parts.
        while let chunk = try? h.read(upToCount: 8 << 20), !chunk.isEmpty { c.feed(chunk) }
        return c
    }

    // MARK: The budget

    /// Tells the Lead when the workers pass 80% of the project's budget, and at 100% tells those working to commit and
    /// stop, interrupting any still working a little later.
    static func keepBudget(_ p: ProjectInfo) {
        guard p.budgetTokens > 0 else { return }
        let workers = projectWorkers(p)
        let used = usage(of: p).total
        let level = ProjectUsage.level(used: used, budget: p.budgetTokens)
        guard level > p.budgetLevel else { return }
        p.budgetLevel = level
        if level == .warned {
            let top = workers.map { ($0.info.name, $0.info.usage.sum.total) }.sorted { $0.1 > $1.1 }.prefix(4).map { (name: $0.0, tokens: $0.1) }
            p.pending.append(ProjectUsage.warning(used: used, budget: p.budgetTokens, top: Array(top)))
            deliverSoon()
            return
        }
        var stopping: [String] = []
        for w in workers {
            let pane = w.tab.focusedPane
            pane.updateAgent()
            guard !pane.exited, pane.pty?.hasForegroundJob == true, pane.agent?.status == .working, pane.terminal.bracketedPaste else { continue }
            stopping.append(w.info.name)
            pane.sendPaste(ProjectUsage.stopMessage)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak pane] in pane?.send("\r") }
            DispatchQueue.main.asyncAfter(deadline: .now() + ProjectUsage.graceSeconds) { [weak pane] in
                guard let pane, !pane.exited else { return }
                pane.updateAgent()
                // Esc stops Claude Code's turn.
                if pane.agent?.status == .working { pane.send("\u{1b}") }
            }
        }
        p.pending.append(ProjectUsage.spentNote(used: used, budget: p.budgetTokens, stopping: stopping))
        deliverSoon()
    }

    // MARK: Collisions

    /// Each worker's changed files and lines (against the commit it started from), and the Lead's uncommitted ones, compared
    /// (off the main thread).
    /// Nil while the Lead's folder is partway through a merge, rebase, cherry-pick or revert: what git has put in its working
    /// tree then isn't the Lead's own work, and would read as every merged file colliding.
    /// Also each worker's base as it is now (where its branch meets the nearest of the repository's own branches), for the
    /// worker to take when it's moved (reset or rebased onto another branch), so its diff, line counts and report do too.
    static func compareChanges(workers: [(name: String, folder: String, base: String)], lead: String?) -> (collisions: [ProjectCollisions.Collision]?, bases: [String: String]) {
        var bases: [String: String] = [:]
        if let lead {
            let busy = "g=$(git rev-parse --git-dir 2>/dev/null) || exit 1; for f in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply; do [ -e \"$g/$f\" ] && exit 0; done; exit 1"
            if sh(busy, in: lead, timeout: 5).ok { return (nil, bases) }
        }
        func changes(_ script: String, in dir: String, worker: String? = nil) -> [String: [ProjectCollisions.Hunk]] {
            var out = sh(script, in: dir, timeout: 20).out
            if let worker, let cut = out.firstIndex(of: "\u{1F}") {
                let b = out[..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
                if b.count >= 7, b.allSatisfy(\.isHexDigit) { bases[worker] = b }
                out = String(out[out.index(after: cut)...])
            }
            let parts = out.components(separatedBy: "\u{1E}")
            let new = parts.count > 1 ? parts[1].split(separator: "\n").map(String.init) : []
            return ProjectCollisions.hunks(parts[0], new: new)
        }
        var all: [(who: String, files: [String: [ProjectCollisions.Hunk]])] = []
        for w in workers where FileManager.default.fileExists(atPath: w.folder) {
            // Its own work: from where its branch meets the nearest of the repository's own branches (its start, unless it
            // was reset or rebased onto another, like main), so a worker moved onto another base isn't taken to have
            // changed everything between the two.
            let base = "b=\(shellQuote(w.base)); best=$(git merge-base HEAD \"$b\" 2>/dev/null || echo \"$b\"); n=$(git rev-list --count \"$best\"..HEAD 2>/dev/null || echo 999999); "
                + "for r in $(git for-each-ref --format='%(refname:short)' refs/heads | grep -v '^solanum/'); do m=$(git merge-base HEAD \"$r\" 2>/dev/null) || continue; "
                + "c=$(git rev-list --count \"$m\"..HEAD 2>/dev/null) || continue; if [ \"$c\" -lt \"$n\" ]; then n=$c; best=$m; fi; done; "
            let script = base + "printf '%s\\037' \"$best\"; git diff -U0 --no-color --no-ext-diff \"$best\" 2>/dev/null; printf '\\036'; git ls-files --others --exclude-standard"
            let files = changes(script, in: w.folder, worker: w.name)
            if !files.isEmpty { all.append((w.name, files)) }
        }
        guard all.count + (lead == nil ? 0 : 1) >= 2 else { return ([], bases) }
        if let lead {
            let script = "cd \"$(git rev-parse --show-toplevel 2>/dev/null || pwd)\" && git diff -U0 --no-color --no-ext-diff HEAD 2>/dev/null; printf '\\036'; git ls-files --others --exclude-standard 2>/dev/null"
            let files = changes(script, in: lead)
            if !files.isEmpty { all.append((ProjectCollisions.lead, files)) }
        }
        // A file that's the same on both sides (one took the other's commit, say) merges without a word from git: left out.
        let folders = Dictionary(workers.map { ($0.name, $0.folder) }, uniquingKeysWith: { a, _ in a })
        func blob(_ who: String, _ file: String) -> String? {
            guard let dir = who == ProjectCollisions.lead ? lead.map({ sh("git rev-parse --show-toplevel", in: $0, timeout: 5).out.trimmingCharacters(in: .whitespacesAndNewlines) }) : folders[who],
                  !dir.isEmpty else { return nil }
            let r = sh("git hash-object -- \(shellQuote(file)) 2>/dev/null", in: dir, timeout: 5)
            let h = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            return r.ok && !h.isEmpty ? h : nil
        }
        let found = ProjectCollisions.find(all).filter { c in
            guard let a = blob(c.a, c.file), let b = blob(c.b, c.file) else { return true }
            return a != b
        }
        return (found, bases)
    }

    /// The collisions found, kept for the UI; each pair and file the Lead hasn't been told of, told.
    static func noteCollisions(_ found: [ProjectCollisions.Collision], in p: ProjectInfo) {
        // Only workers still in the project (one merged or closed while this was being read is gone).
        let here = Set(projectWorkers(p).map(\.info.name) + [ProjectCollisions.lead])
        var found = found.filter { here.contains($0.a) && here.contains($0.b) }
        var told = false
        // A pair overlapping in that many files isn't two workers' work meeting (one's branch moved, or the Lead's checkout
        // is mid-way through something): one line about it, not a warning for each file.
        let pairs = Dictionary(grouping: found) { "\($0.a)\u{0}\($0.b)" }
        for (key, list) in pairs where list.count > 40 {
            found.removeAll { "\($0.a)\u{0}\($0.b)" == key }
            guard p.collisionsTold.insert("bulk:" + key).inserted, let c = list.first else { continue }
            let who = c.b == ProjectCollisions.lead ? "\(c.a) and your checkout" : "\(c.a) and \(c.b)"
            p.pending.append("[Solanum] \(who) seem to overlap in \(list.count) files, too many to be their own work meeting (a branch reset or rebased onto another, or a checkout partway through a merge); left out of the collision warnings.")
            told = true
        }
        p.collisions = found
        for c in found where p.collisionsTold.insert(c.key).inserted {
            // Told it overlaps, there's no need to say again that they're apart.
            if c.lines == nil, p.collisionsTold.contains(ProjectCollisions.Collision(a: c.a, b: c.b, file: c.file, lines: 1...1).key) { continue }
            p.pending.append(ProjectCollisions.message(c))
            told = true
        }
        if told { deliverSoon() }
    }

    // MARK: Notes and messages

    /// Panes in a wait_for that takes messages (messages: true), and what's come for each.
    static var waiters: [String: [String]] = [:]

    /// Gives `text` to a worker: into its wait_for if it's waiting for messages, else typed into its Claude Code. Why
    /// not, when it can't take it now.
    static func send(_ text: String, to pane: TerminalView) -> String? {
        if waiters[pane.paneID] != nil {
            waiters[pane.paneID, default: []].append(text)
            return nil
        }
        pane.updateAgent()
        guard !pane.exited, pane.pty?.hasForegroundJob == true, let a = pane.agent else { return "Claude Code isn't running in its tab any more." }
        if a.status == .waiting { return "It's waiting on a question in its tab (a permission or a choice), which a message would answer." }
        guard pane.terminal.bracketedPaste else { return "Its Claude Code isn't ready for a message yet." }
        pane.sendPaste(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak pane] in pane?.send("\r") }
        return nil
    }

    /// Notes not seen yet go to workers that are working (Claude Code takes them in as it goes) or waiting for messages;
    /// the rest keep theirs for their next message.
    static func deliverNotes() {
        for w in allWorkers() where !w.info.unreadNotes.isEmpty {
            let pane = w.pane
            pane.updateAgent()
            guard waiters[pane.paneID] != nil || pane.agent?.status == .working else { continue }
            if send(ProjectNotes.message(w.info.unreadNotes), to: pane) == nil { w.info.unreadNotes = [] }
        }
    }

    /// Notes a worker hasn't seen, put before a message for it (and so seen).
    static func withNotes(_ message: String, for w: WorkerInfo) -> String {
        guard !w.unreadNotes.isEmpty else { return message }
        let notes = ProjectNotes.message(w.unreadNotes)
        w.unreadNotes = []
        return notes + "\n\n" + message
    }

    /// post_note: a fact for the whole project, from the Lead or a worker.
    static func postNote(_ req: ProjectTools.Request) -> Data {
        let text = (req.args["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ProjectTools.reply("Say what the note is (text).", error: true) }
        guard text.count <= ProjectNotes.maxLength else { return ProjectTools.reply("Notes are for short facts (at most \(ProjectNotes.maxLength) characters); tell_worker or tell_lead for more.", error: true) }
        return onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let tab = pane.tab, let p = tab.group?.project, tab.worker != nil || pane.paneID == p.leadPane else {
                return ProjectTools.reply("You're not in a project, so there's no notes board.", error: true)
            }
            let from = tab.worker?.name ?? "the Lead"
            let note = ProjectNotes.Note(from: from, text: text, at: Date())
            p.notes.append(note)
            if p.notes.count > ProjectNotes.maxNotes { p.notes.removeFirst(p.notes.count - ProjectNotes.maxNotes) }
            let others = projectWorkers(p).filter { $0.info !== tab.worker }
            for w in others { w.info.unreadNotes.append(note) }
            if tab.worker != nil {
                p.pending.append("[Solanum] Note from \"\(from)\" on the project's board: \(text)")
                deliverSoon()
            }
            deliverNotes()
            startEngine()
            let who = others.isEmpty ? "no other workers yet" : others.map(\.info.name).joined(separator: ", ")
            return ProjectTools.reply("Posted. It goes to \(who)\(tab.worker != nil ? " and the Lead" : ""): those working get it as they go, the rest with their next message.")
        }
    }

    /// read_notes: the board.
    static func readNotes(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let tab = pane.tab, let p = tab.group?.project else { return ProjectTools.reply("You're not in a project, so there's no notes board.", error: true) }
            tab.worker?.unreadNotes = []
            return ProjectTools.reply(ProjectNotes.board(p.notes, now: Date()))
        }
    }

    // MARK: Settings

    /// project_settings: the checks command and the budget, set or shown.
    static func projectSettings(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let p = pane.tab?.group?.project, p.leadPane == pane.paneID else {
                return ProjectTools.reply("Only a project's Lead has its settings, and this tab isn't one (a tab becomes a Lead when it starts workers).", error: true)
            }
            applySettings(req.args, to: p)
            return ProjectTools.reply(settingsText(p))
        }
    }

    /// start_workers', propose_plan's or project_settings' checks and budget_tokens, kept in the project.
    static func applySettings(_ args: [String: Any], to p: ProjectInfo) {
        if let c = args["checks"] as? String { p.checks = c.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let b = ProjectWaits.number(args["budget_tokens"]).map({ Int($0) }) {
            p.budgetTokens = max(0, b)
            // Raised or lowered, it's told (and kept) again from where it stands now.
            p.budgetLevel = .under
            keepBudget(p)
            startEngine()
        }
    }

    static func settingsText(_ p: ProjectInfo) -> String {
        var lines = ["Project \"\(p.name)\":"]
        lines.append(p.checks.isEmpty ? "- Checks: none (checks sets a command run in each worker's folder when it reports)." : "- Checks: \(p.checks), run in each worker's folder when it reports.")
        let used = usage(of: p)
        if p.budgetTokens > 0 {
            let pct = Int((Double(used.total) / Double(p.budgetTokens) * 100).rounded())
            lines.append("- Budget: \(ProjectReports.tokens(p.budgetTokens)) tokens; the workers have used \(ProjectReports.tokens(used.total)) (\(pct)%)" + (p.budgetLevel == .spent ? ", so it's spent: new workers won't start until it's raised." : "."))
        } else {
            lines.append("- Budget: none; the workers have used \(ProjectReports.tokens(used.total)) tokens.")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Warm start

    /// Where Claude Code's sessions are (a headless test run can point it elsewhere).
    static var claudeHome: String {
        Headless.active ? ProcessInfo.processInfo.environment["SOLANUM_DEV_CLAUDE_HOME"] ?? NSHomeDirectory() : NSHomeDirectory()
    }

    /// A worker's session named by a headless test run (SOLANUM_DEV_WORKER_SESSIONS="alpha=<id>,beta=<id>"), whose
    /// transcript is under `claudeHome`: fake workers run no Claude Code.
    static func devSession(_ name: String) -> String? {
        guard Headless.active, let spec = ProcessInfo.processInfo.environment["SOLANUM_DEV_WORKER_SESSIONS"] else { return nil }
        return spec.split(separator: ",").map { $0.split(separator: "=", maxSplits: 1).map(String.init) }.first { $0.count == 2 && $0[0] == name }?[1]
    }

    /// The Lead's Claude Code session (a headless test run can name one).
    static func leadSession(_ pane: TerminalView) -> String? {
        session(of: pane) ?? (Headless.active ? ProcessInfo.processInfo.environment["SOLANUM_DEV_LEAD_SESSION"] : nil)
    }

    /// A session's transcript, under `claudeHome`.
    static func transcriptPath(_ id: String) -> String? {
        guard ClaudeSessions.isID(id) else { return nil }
        let projects = claudeHome + "/.claude/projects"
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: projects)) ?? []).lazy.map { "\(projects)/\($0)/\(id).jsonl" }.first { fm.fileExists(atPath: $0) }
    }

    /// The context the Lead's conversation has now (from its transcript's end), off the main thread.
    static func context(of session: String) -> Int? {
        guard let path = transcriptPath(session), let data = ClaudeTranscript.tail(of: path, bytes: 4 << 20) else { return nil }
        return ClaudeTranscript.usage(data)?.context
    }

    /// Puts the Lead's transcript where Claude Code looks for it when started in `cwd` (it keys sessions by folder), so
    /// `--resume` finds it there. The copies made, to remove once the fork runs; nil when it couldn't be.
    static func placeForFork(_ session: String, cwd: String) -> [String]? {
        guard let from = transcriptPath(session) else { return nil }
        let fm = FileManager.default
        let home = claudeHome
        let resolved = (cwd as NSString).resolvingSymlinksInPath
        var made: [String] = []
        var data: Data?
        for dir in Set([cwd, resolved]).map({ ProjectWorktrees.claudeProjectFolder(for: $0, home: home) }) {
            let to = dir + "/" + session + ".jsonl"
            if to == from || fm.fileExists(atPath: to) { continue }
            if data == nil { data = fm.contents(atPath: from).map(WarmStart.completeLines) }
            guard let d = data, !d.isEmpty else { return nil }
            do {
                try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
                try d.write(to: URL(fileURLWithPath: to), options: .atomic)
                made.append(to)
            } catch {
                Diagnostics.log("projects: couldn't place the Lead's transcript for a fork at \(to): \(error)")
                return nil
            }
        }
        return made
    }

    /// The Lead's transcript copied for a fork, removed once the worker's own session is running (or its tab's gone).
    static func tidyForks() {
        for w in allWorkers() where !w.info.forkCopies.isEmpty {
            let mine = session(of: w.pane)
            if w.pane.exited || (mine != nil && mine != w.info.forkedFrom) { removeForkCopies(w.info) }
        }
    }

    static func removeForkCopies(_ w: WorkerInfo) {
        for f in w.forkCopies { try? FileManager.default.removeItem(atPath: f) }
        w.forkCopies = []
    }

    // MARK: wait_for

    /// A command wait_for runs (or a GitHub run it watches), which keeps running past the call's timeout as a job.
    final class Job {
        let id: String
        let what: String
        let log: String
        let started = Date()
        let process = Process()
        var exit: Int32?
        var ended: Date?

        init(id: String, what: String, log: String) {
            self.id = id
            self.what = what
            self.log = log
        }
    }

    private static let jobLock = NSLock()
    private static var jobs: [String: Job] = [:]
    private static var jobCount = 0

    static func job(_ id: String) -> Job? {
        jobLock.lock(); defer { jobLock.unlock() }
        return jobs[id]
    }

    /// Starts `script` in `folder` as a job, its output kept in a log.
    static func startJob(_ script: String, what: String, in folder: String, env extra: [String: String]) -> Result<Job, ProjectTools.ProjectError> {
        jobLock.lock()
        let running = jobs.values.filter { $0.exit == nil }.count
        jobCount += 1
        let id = "job-\(jobCount)"
        jobLock.unlock()
        guard running < 12 else { return .failure(.init("12 of wait_for's jobs are still running; wait on those (job) before starting more.")) }
        let dir = (tempFolder as NSString).appendingPathComponent("solanum-jobs")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let log = (dir as NSString).appendingPathComponent("\(id)-\(getpid()).log")
        FileManager.default.createFile(atPath: log, contents: nil)
        guard let out = FileHandle(forWritingAtPath: log) else { return .failure(.init("Couldn't keep the command's output (\(log)).")) }
        let job = Job(id: id, what: what, log: log)
        let p = job.process
        // In the user's login shell, as a Solanum tab runs things, so commands are found where they were installed
        // (gh in a Homebrew of its own, ~/homebrew/bin, wasn't on the app's PATH).
        let shell = ShellIntegration.userShell()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = [(shell as NSString).lastPathComponent == "zsh" ? "-lic" : "-lc", script]
        p.currentDirectoryURL = URL(fileURLWithPath: folder)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        env["GIT_TERMINAL_PROMPT"] = "0"
        for (k, v) in extra { env[k] = v }
        p.environment = env
        p.standardOutput = out
        p.standardError = out
        p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { proc in
            jobLock.lock()
            job.exit = proc.terminationStatus
            job.ended = Date()
            jobLock.unlock()
            try? out.close()
        }
        do { try p.run() } catch { return .failure(.init("Couldn't run it: \(error.localizedDescription)")) }
        jobLock.lock(); jobs[id] = job; jobLock.unlock()
        return .success(job)
    }

    /// A finished job, for Claude.
    static func jobResult(_ j: Job) -> String {
        let output = (try? String(contentsOfFile: j.log, encoding: .utf8)) ?? ""
        let took = ProjectChecks.short((j.ended ?? Date()).timeIntervalSince(j.started))
        let tail = ProjectChecks.tail(output, lines: 30)
        let status = j.exit == 0 ? "succeeded (exit 0)" : "failed (exit \(j.exit ?? -1))"
        return "\(j.what) \(status) after \(took) (\(j.id)).\n" + (tail.isEmpty ? "(It printed nothing.)" : "Its last lines:\n" + tail) + "\n(All of its output: \(j.log))"
    }

    /// Whether the MCP process that made the call on this thread has gone (Claude Code ended, or gave up on the call).
    static func callerGone() -> Bool {
        guard let fd = Thread.current.threadDictionary["solanum.client"] as? Int32 else { return false }
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, 0) > 0 else { return false }
        if p.revents & Int16(POLLHUP | POLLERR) != 0 { return true }
        var b: UInt8 = 0
        return recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT) == 0
    }

    /// wait_for: blocks this call's thread (not the app's) until what it names happens, or the timeout.
    static func waitFor(_ req: ProjectTools.Request) -> Data {
        var ask: ProjectWaits.Ask
        switch ProjectWaits.parse(req.args) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let a): ask = a }
        typealias Who = (pane: String, folder: String, project: ProjectInfo?, lead: Bool, worker: WorkerInfo?)
        let who: Result<Who, ProjectTools.ProjectError> = onMain {
            guard let pane = caller(req) else { return .failure(.init(notInSolanumText)) }
            let p = pane.tab?.group?.project
            let lead = p?.leadPane == pane.paneID
            if let w = ask.worker {
                guard let p, lead else { return .failure(.init("Only a project's Lead waits for its workers (worker); you can wait for a command, a GitHub run, a path, a branch or messages.")) }
                if w != "any", !projectWorkers(p).contains(where: { $0.info.name == w }) {
                    let names = projectWorkers(p).map(\.info.name)
                    return .failure(.init("There's no worker named \"\(w)\" in this project" + (names.isEmpty ? "." : "; its workers: " + names.joined(separator: ", ") + ".")))
                }
                if w == "any", projectWorkers(p).isEmpty, p.pending.isEmpty { return .failure(.init("This project has no workers to wait for.")) }
            }
            if ask.messages, pane.tab?.worker == nil, !lead { return .failure(.init("messages is for a project's workers.")) }
            return .success((pane.paneID, pane.currentDirectory ?? NSHomeDirectory(), p, lead, pane.tab?.worker))
        }
        let me: Who
        switch who { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let w): me = w }
        // A Lead waiting for messages is waiting for its workers.
        if ask.messages, me.lead {
            ask.messages = false
            if ask.worker == nil { ask.worker = "any" }
        }

        // What's already there comes back at once.
        func takeReports() -> String? {
            guard let w = ask.worker, let p = me.project else { return nil }
            return onMain {
                let mine = p.pending.filter { w == "any" || ProjectWaits.about($0, worker: w) }
                guard !mine.isEmpty else { return nil }
                p.pending.removeAll { t in mine.contains(t) }
                return ProjectReports.message(mine)
            }
        }
        if let r = takeReports() { return ProjectTools.reply(r) }

        // A command or a GitHub run: a job (or one already running).
        var job: Job?
        if let id = ask.job {
            guard let j = self.job(id) else { return ProjectTools.reply("There's no job \"\(id)\" (jobs are wait_for's commands that outlived a call).", error: true) }
            job = j
        } else if ask.command != nil || ask.githubRun != nil {
            var env: [String: String] = [:]
            if let w = me.worker, let p = me.project { env = WorkerLaunch.environment(name: w.name, index: w.index, env: p.env) }
            let script = ask.command ?? ProjectWaits.githubScript(ask.githubRun ?? "latest")
            let what = ask.command.map { "`\($0.count > 80 ? String($0.prefix(80)) + "…" : $0)`" } ?? "GitHub Actions run \(ask.githubRun ?? "latest")"
            switch startJob(script, what: what, in: me.folder, env: env) {
            case .failure(let e): return ProjectTools.reply(e.message, error: true)
            case .success(let j): job = j
            }
        }

        let path = ask.path.map { $0.hasPrefix("/") ? $0 : (me.folder as NSString).appendingPathComponent($0) }
        var pathWas = path.map { ProjectWaits.signature($0) }
        let branchScript = ask.branch.map { "git rev-parse -q --verify \(shellQuote($0 + "^{commit}")) || echo none" }
        var branchWas = branchScript.map { sh($0, in: me.folder, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines) }
        if branchWas == "none", let b = ask.branch, !sh("git rev-parse --git-dir", in: me.folder, timeout: 10).ok {
            return ProjectTools.reply("Your folder isn't in a git repository, so there's no branch \(b) to watch.", error: true)
        }
        if ask.messages { onMain { waiters[me.pane] = waiters[me.pane] ?? [] } }
        defer { if ask.messages { onMain { waiters[me.pane] = nil } } }
        if ask.messages || ask.worker != nil { onMain { startEngine() } }

        let start = Date()
        let deadline = start.addingTimeInterval(ask.timeout)
        var tick = 0
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 1)
            tick += 1
            if callerGone() { return ProjectTools.reply("(The call was given up.)", error: true) }
            if let r = takeReports() { return ProjectTools.reply(r) }
            if let w = ask.worker, w != "any", let p = me.project {
                let gone: String? = onMain {
                    guard let t = projectWorkers(p).first(where: { $0.info.name == w })?.tab else { return "\(w) isn't in the project any more (merged, discarded or its tab closed)." }
                    return t.focusedPane.exited ? "\(w)'s tab's shell has ended." : nil
                }
                if let g = gone { return ProjectTools.reply(g) }
            }
            if let j = job, j.exit != nil { return ProjectTools.reply(jobResult(j)) }
            if ask.messages {
                let got: [String] = onMain {
                    let m = waiters[me.pane] ?? []
                    if !m.isEmpty { waiters[me.pane] = [] }
                    return m
                }
                if !got.isEmpty { return ProjectTools.reply(got.joined(separator: "\n\n")) }
            }
            if let p = path, tick % 2 == 0, let was = pathWas {
                let now = ProjectWaits.signature(p)
                if now != was { return ProjectTools.reply("\(ask.path ?? p) \(ProjectWaits.change(from: was, to: now)).") }
                pathWas = now
            }
            if let s = branchScript, let b = ask.branch, tick % 5 == 0, let was = branchWas {
                let now = sh(s, in: me.folder, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
                if now != was {
                    if now == "none" { return ProjectTools.reply("Branch \(b) is gone (it was at \(was.prefix(10))).") }
                    let log = sh("git log --oneline -5 \(was == "none" ? "" : shellQuote(was) + "..")\(shellQuote(now))", in: me.folder, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
                    return ProjectTools.reply("Branch \(b) " + (was == "none" ? "appeared, at \(now.prefix(10))" : "moved from \(was.prefix(10)) to \(now.prefix(10))") + (log.isEmpty ? "." : ":\n" + log))
                }
                branchWas = now
            }
        }
        return ProjectTools.reply(ProjectWaits.stillWaiting(ask, after: Date().timeIntervalSince(start), job: job?.id))
    }
}
