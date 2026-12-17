import Foundation
import WinSDK

// The Projects engine's coordination on Windows (the Mac's ProjectsEngine.swift and ProjectContext.swift): checks run
// when a worker reports (ProjectChecks), its tokens counted and the project's budget kept (ProjectUsage), workers'
// changes compared for collisions (ProjectCollisions), the notes board and messages between workers, wait_for and the
// jobs it runs (ProjectWaits), warm starts (WarmStart) and members' context (ContextDigest). Core's ProjectCoordination
// has the logic both systems share; this finds the tabs and runs the shell.
//
// Commands (wait_for's, and the checks) run in Git for Windows' bash as a login shell: Claude Code's Bash tool runs its
// commands there, so what a worker writes runs as it expects, with what the user's ~/.bash_profile puts on the PATH
// (gh, say) found as it would be in Git Bash.

extension Projects {
    // MARK: For the UI

    /// How a worker's checks went the last time they ran (nil: the project has none, or none have run on it).
    static func checkState(of w: WorkerInfo) -> ProjectChecks.State? { w.check }

    /// A worker's tokens so far, counted from its transcript every few seconds (nil before it has one).
    static func usage(of w: WorkerInfo) -> ProjectUsage.Tokens? { w.usage.offset > 0 ? w.usage.sum : nil }

    /// A project's workers' tokens in all, those gone from it included.
    static func usage(of p: ProjectInfo) -> ProjectUsage.Tokens { liveWorkers(p).reduce(p.pastUsage) { $0 + $1.usage.sum } }

    /// Files two workers (or one and the Lead's uncommitted changes) have both changed, as last compared.
    static func collisions(in p: ProjectInfo) -> [ProjectCollisions.Collision] { p.collisions }

    /// The project's notes board, oldest first.
    static func notes(of p: ProjectInfo) -> [ProjectNotes.Note] { p.notes }

    /// A project's workers whose tabs are still open.
    static func liveWorkers(_ p: ProjectInfo) -> [WorkerInfo] { p.workers.filter { $0.pane != nil } }

    /// `sh` as Core's shared code takes it.
    static let shell: ProjectShell = { script, folder, timeout in
        let r = sh(script, in: folder, timeout: timeout)
        return (r.ok, r.out)
    }

    // MARK: Sessions

    /// Test runs: where Claude Code's sessions are, the Lead's session and workers' (by name), since their stand-ins run
    /// no Claude Code.
    static var devClaudeHome: String?
    static var devLeadSession: String?
    static var devSessions: [String: String] = [:]

    /// Where Claude Code keeps its sessions.
    static var claudeHome: String { devClaudeHome ?? home }

    /// The Lead's Claude Code session (a test run can name one).
    static func leadSession(_ pane: TerminalPane) -> String? { session(of: pane) ?? devLeadSession }

    /// A session's transcript, under `claudeHome`.
    static func transcriptPath(_ id: String) -> String? {
        guard !id.isEmpty, id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        let projects = WindowsPath.join(WindowsPath.join(claudeHome, ".claude"), "projects")
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: projects)) ?? []).lazy
            .map { WindowsPath.join(WindowsPath.join(projects, $0), id + ".jsonl") }
            .first { fm.fileExists(atPath: $0) }
    }

    /// The context a conversation has now (from its transcript's end), off the window's thread.
    static func context(of session: String) -> Int? {
        guard let path = transcriptPath(session), let data = ClaudeTranscript.tail(of: path, bytes: 4 << 20) else { return nil }
        return ClaudeTranscript.usage(data)?.context
    }

    /// A counter brought up to date with what's been added to a session's transcript (off the window's thread).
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

    // MARK: Warm start

    /// Puts a session's transcript where Claude Code looks for it when started in `cwd` (it keys sessions by folder), so
    /// `--resume` finds it there. The copies made, to remove once the fork runs; nil when it couldn't be.
    static func placeForFork(_ session: String, cwd: String) -> [String]? {
        guard let from = transcriptPath(session) else { return nil }
        let fm = FileManager.default
        let dir = ProjectWorktrees.claudeProjectFolder(for: ProjectPaths.normalize(cwd), home: ProjectPaths.normalize(claudeHome))
        let to = dir + "/" + session + ".jsonl"
        if ProjectPaths.same(to, from) || fm.fileExists(atPath: to) { return [] }
        guard let data = fm.contents(atPath: from).map(WarmStart.completeLines), !data.isEmpty else { return nil }
        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: to), options: .atomic)
            return [to]
        } catch {
            Diagnostics.log("projects: couldn't place a transcript for a fork at \(to): \(error)")
            return nil
        }
    }

    /// Transcripts copied for forks, removed once the worker's own session is running (or its tab's gone).
    static func tidyForks() {
        for p in ProjectBook.projects {
            for w in p.workers where !w.forkCopies.isEmpty {
                let mine = w.pane.flatMap(session(of:))
                if w.pane?.host == nil || (mine != nil && mine != w.forkedFrom) { removeForkCopies(w) }
            }
        }
    }

    static func removeForkCopies(_ w: WorkerInfo) {
        for f in w.forkCopies { try? FileManager.default.removeItem(atPath: f) }
        w.forkCopies = []
    }

    // MARK: Context

    /// A member as found on the window's thread, with what's needed to read its context off it.
    struct ContextSource {
        var member: ContextDigest.Member
        var session: String?
        /// Where git runs for its commits and files, and the commit it started from (a worker in a worktree).
        var gitFolder: String?
        var base: String?
    }

    /// The member of `lead`'s project named `name` ("lead", or a worker's name), on the window's thread. `lead` is the
    /// Lead's pane (its project may not be made yet, before its first workers).
    static func contextSource(_ name: String, lead: TerminalPane) -> Result<ContextSource, ProjectTools.ProjectError> {
        let p = ProjectBook.led(by: lead)
        if ContextDigest.isLead(name) {
            let dir = folder(of: lead) ?? p?.folder
            let m = ContextDigest.Member(name: "the Lead", isLead: true, handoff: p?.handoff, folder: dir)
            return .success(ContextSource(member: m, session: leadSession(lead), gitFolder: dir))
        }
        let workers = p.map(liveWorkers) ?? []
        guard let clean = ProjectTools.cleanName(name), let w = workers.first(where: { $0.name == clean }) else {
            return .failure(.init(ContextDigest.noMember(name, workers: workers.map(\.name))))
        }
        let m = ContextDigest.Member(name: w.name, isLead: false, task: w.task, branch: w.worktree?.branch, folder: w.worktree?.folder ?? w.cwd)
        let id = w.pane.flatMap { Projects.session(of: $0) } ?? w.session ?? devSessions[w.name]
        return .success(ContextSource(member: m, session: id, gitFolder: w.worktree?.folder, base: w.worktree?.base))
    }

    /// Its context at `depth`, labelled as another session's. Off the window's thread.
    static func contextText(_ src: ContextSource, depth: String) -> String {
        ContextDigest.text(src.member, transcript: src.session.flatMap(transcriptPath), gitFolder: src.gitFolder, base: src.base, depth: depth, sh: shell)
    }

    /// read_context: another member's context, for the Lead or a worker of the same project.
    static func readContext(_ req: ProjectTools.Request) -> Data {
        let name = (req.args["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let depth = (req.args["depth"] as? String)?.lowercased() ?? "summary"
        if let why = ContextDigest.readRefusal(name: name, depth: depth) { return ProjectTools.reply(why, error: true) }
        let found: Result<ContextSource, ProjectTools.ProjectError> = onMain {
            guard let pane = caller(req) else { return .failure(.init(notInSolanumText)) }
            let mine = ProjectBook.worker(pane)
            guard let p = ProjectBook.led(by: pane) ?? mine?.project, let lead = p.lead else {
                return .failure(.init("You're not in a project, so there's no one's context to read."))
            }
            if let me = mine?.worker.name, ProjectTools.cleanName(name) == me { return .failure(.init("That's you: read_context reads another member's context.")) }
            if mine == nil, ContextDigest.isLead(name) { return .failure(.init("That's you: read_context reads another member's context.")) }
            return contextSource(name, lead: lead)
        }
        switch found {
        case .failure(let e): return ProjectTools.reply(e.message, error: true)
        case .success(let src): return ProjectTools.reply(contextText(src, depth: depth))
        }
    }

    // MARK: Commands in bash

    /// Runs `script` in Git for Windows' bash, as a login shell, in `folder`, with `env` added; what it prints (and says on
    /// standard error) is appended to `log`. `onExit` gets its exit status. Nil when bash couldn't start.
    static func runLogged(_ script: String, in folder: String, env: [String: String], log: String, onExit: @escaping (Int32) -> Void) -> HiddenProcess? {
        guard let bash = GitShell.sh else { return nil }
        if !FileManager.default.fileExists(atPath: log) { FileManager.default.createFile(atPath: log, contents: nil) }
        guard let out = FileHandle(forWritingAtPath: log) else { return nil }
        _ = try? out.seekToEnd()
        // CHERE_INVOKING keeps a login shell where it's started (Git Bash's profile would go home), and the cd makes sure.
        var e = env
        e["CHERE_INVOKING"] = "1"
        e["GIT_TERMINAL_PROMPT"] = "0"
        let full = "cd \(shellQuote(GitPlace.shPath(folder))) || exit 128\n" + script
        guard let p = HiddenProcess(executable: bash, arguments: ["-lc", full], extraEnvironment: e) else {
            try? out.close()
            return nil
        }
        let lock = NSLock()
        var open = true
        let write: (Data) -> Void = { d in lock.lock(); if open { out.write(d) }; lock.unlock() }
        p.onOutput = write
        p.onError = write
        p.onExit = { code in
            lock.lock()
            open = false
            try? out.close()
            lock.unlock()
            onExit(code)
        }
        return p
    }

    // MARK: Checks

    /// Runs the project's checks in a worker's folder (on the project's checks queue, so one worker's at a time; this
    /// thread waits), keeping its output in a log. Its state as they end. `env` is the worker's environment.
    static func runChecks(_ w: WorkerInfo, command: String, project: String, env: [String: String], queue: DispatchQueue) -> ProjectChecks.State? {
        guard !command.isEmpty, let wt = w.worktree, FileManager.default.fileExists(atPath: wt.folder) else { return nil }
        let folder = w.cwd.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? wt.folder
        TerminalWindow.onAnyWindowThread { w.check = .queued; changed() }
        return queue.sync {
            let head = sh("git rev-parse --short HEAD", in: wt.folder, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
            let dir = WindowsPath.join(tempFolder, "solanum-checks")
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let log = WindowsPath.join(dir, "\(ProjectTools.cleanName(project) ?? "project")-\(w.name)-\(Int(Date().timeIntervalSince1970)).log")
            let start = Date()
            TerminalWindow.onAnyWindowThread { w.check = .running(since: start); changed() }
            let done = DispatchSemaphore(value: 0)
            var status: Int32 = -1
            if let p = runLogged("( " + command + " )", in: folder, env: env, log: log, onExit: { status = $0; done.signal() }) {
                // Too long: stopped (it and everything it started: they're in the process's job), counted as failed.
                if done.wait(timeout: .now() + ProjectChecks.timeout) == .timedOut {
                    p.terminate()
                    _ = done.wait(timeout: .now() + 5)
                    status = 124
                }
            } else {
                try? "Git for Windows' bash couldn't be started to run the checks.\n".write(toFile: log, atomically: true, encoding: .utf8)
                status = 127
            }
            let took = Date().timeIntervalSince(start)
            let output = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
            let state: ProjectChecks.State = status == 0 ? .passed(seconds: took, commit: head, log: log)
                : .failed(seconds: took, commit: head, exit: status, tail: ProjectChecks.tail(output), log: log)
            TerminalWindow.onAnyWindowThread { w.check = state; changed() }
            return state
        }
    }

    /// A worker's environment, as its Claude Code has it.
    static func environment(of w: WorkerInfo, in p: ProjectInfo) -> [String: String] {
        WorkerLaunch.environment(name: w.name, index: w.index, env: p.env)
    }

    /// Runs a worker's checks again in the background (its branch moved since they ran), without a report.
    static func recheck(_ w: WorkerInfo, project p: ProjectInfo) {
        w.check = .queued
        let (command, name, env, queue) = (p.checks, p.name, environment(of: w, in: p), p.checkQueue)
        startThread {
            guard let state = runChecks(w, command: command, project: name, env: env, queue: queue) else { return }
            // The Lead hears how they went (and a wait_for on the worker returns).
            TerminalWindow.onAnyWindowThread {
                p.pending.append("[Solanum] \"\(w.name)\": " + ProjectChecks.reportLine(state, command: command))
                deliverSoon()
            }
        }
    }

    // MARK: The engine's pass

    private static var engineBusy = false
    private static var engineTicks = 0
    private static var engineAt = Date.distantPast

    /// From the window's tick: every 10 seconds while any project has workers (or a worker waits for messages), tokens
    /// counted (and the budget kept), notes handed out, forks' copied transcripts tidied, and every third time workers'
    /// changes compared.
    static func engineTickIfDue(_ now: Date) {
        guard now.timeIntervalSince(engineAt) >= 10 else { return }
        guard ProjectBook.projects.contains(where: { !$0.workers.isEmpty }) || !waiters.isEmpty else { return }
        engineAt = now
        engineTick()
    }

    /// The engine's next pass comes at the window's next tick.
    static func startEngine() { engineAt = .distantPast }

    static func engineTick() {
        deliverNotes()
        tidyForks()
        guard !engineBusy else { return }
        let projects = ProjectBook.projects.filter { $0.lead != nil && !liveWorkers($0).isEmpty }
        guard !projects.isEmpty else { return }
        engineBusy = true
        engineTicks += 1
        let compare = engineTicks % 3 == 1
        // What to read, gathered here; read off the window's thread.
        let counting: [(WorkerInfo, String?, ProjectUsage.Counter)] = projects.flatMap(liveWorkers).map { w in
            if let id = w.pane.flatMap(session(of:)) ?? devSessions[w.name] { w.session = id }
            return (w, w.session, w.usage)
        }
        let scans: [(ProjectInfo, [(String, String, String)], String?)] = compare ? projects.map { p in
            (p, liveWorkers(p).compactMap { w in w.worktree.map { (w.name, $0.folder, $0.base) } }, p.lead.flatMap(folder(of:)))
        } : []
        startThread {
            let counted = counting.map { (info, session, counter) -> (WorkerInfo, ProjectUsage.Counter) in
                (info, session.map { count(counter, transcript: $0) } ?? counter)
            }
            let found = scans.map { ($0.0, ProjectCollisions.compare(workers: $0.1, lead: $0.2, sh: shell)) }
            TerminalWindow.onAnyWindowThread {
                engineBusy = false
                for (info, c) in counted where c.offset != info.usage.offset { info.usage = c }
                for p in projects { keepBudget(p) }
                for (p, result) in found {
                    // A worker moved onto another base (reset or rebased): its worktree's base follows, so its diff, line
                    // counts and report measure its own work, not everything between the two bases.
                    for w in liveWorkers(p) {
                        guard let wt = w.worktree, let b = result.bases[w.name], !wt.base.hasPrefix(b), !b.hasPrefix(wt.base) else { continue }
                        w.worktree = ProjectTools.Worktree(branch: wt.branch, folder: wt.folder, base: b)
                    }
                    if let collisions = result.collisions { noteCollisions(collisions, in: p) }
                }
                if !counted.isEmpty || !found.isEmpty { changed() }
            }
        }
    }

    // MARK: The budget

    /// Tells the Lead when the workers pass 80% of the project's budget, and at 100% tells those working to commit and
    /// stop, interrupting any still working a little later.
    static func keepBudget(_ p: ProjectInfo) {
        let workers = liveWorkers(p)
        guard let step = ProjectUsage.step(used: usage(of: p).total, budget: p.budgetTokens, level: &p.budgetLevel,
                                           workers: workers.map { (name: $0.name, tokens: $0.usage.sum.total) }) else { return }
        if case .warn(let warning) = step {
            p.pending.append(warning)
            deliverSoon()
            return
        }
        var stopping: [String] = []
        for w in workers {
            guard let pane = w.pane else { continue }
            pane.refreshAgent()
            guard pane.host != nil, runsAgent(pane), pane.agent?.status == .working else { continue }
            stopping.append(w.name)
            pane.sendPaste(ProjectUsage.stopMessage)
            later(0.4) { [weak pane] in pane?.sendKeys("\r") }
            later(ProjectUsage.graceSeconds) { [weak pane] in
                guard let pane, pane.host != nil else { return }
                pane.refreshAgent()
                // Esc stops Claude Code's turn.
                if pane.agent?.status == .working { pane.sendKeys("\u{1b}") }
            }
        }
        p.pending.append(ProjectUsage.spentNote(used: usage(of: p).total, budget: p.budgetTokens, stopping: stopping))
        deliverSoon()
    }

    // MARK: Collisions

    /// The collisions found, kept for the UI; each pair and file the Lead hasn't been told of, told.
    static func noteCollisions(_ found: [ProjectCollisions.Collision], in p: ProjectInfo) {
        let here = Set(liveWorkers(p).map(\.name) + [ProjectCollisions.lead])
        let sifted = ProjectCollisions.sift(found, here: here, told: &p.collisionsTold)
        p.collisions = sifted.kept
        ProjectCollisions.dropSettled(&p.pending, kept: sifted.kept, told: &p.collisionsTold)
        p.pending += sifted.messages
        if !sifted.messages.isEmpty { deliverSoon() }
    }

    /// A worker leaves its project (its tab closed): its tokens still count, its fork's copies go, and its collisions
    /// with it, and any word of them not yet delivered.
    static func workerGone(_ w: WorkerInfo, from p: ProjectInfo) {
        p.pastUsage = p.pastUsage + w.usage.sum
        w.usage = ProjectUsage.Counter()
        removeForkCopies(w)
        p.collisions.removeAll { $0.a == w.name || $0.b == w.name }
        p.pending.removeAll { ProjectCollisions.isAbout($0, worker: w.name) }
    }

    // MARK: Notes and messages

    /// Panes in a wait_for that takes messages (messages: true), and what's come for each (on the window's thread).
    static var waiters: [String: [String]] = [:]

    /// Gives `text` to a worker: into its wait_for if it's waiting for messages, else typed into its Claude Code. Why
    /// not, when it can't take it now.
    static func send(_ text: String, to pane: TerminalPane) -> String? {
        if waiters[pane.paneID] != nil {
            waiters[pane.paneID, default: []].append(text)
            return nil
        }
        pane.refreshAgent()
        guard pane.host != nil, runsAgent(pane), let a = pane.agent else { return "Claude Code isn't running in its tab any more." }
        if a.status == .waiting { return "It's waiting on a question in its tab (a permission or a choice), which a message would answer." }
        pane.sendPaste(text)
        later(0.4) { [weak pane] in pane?.sendKeys("\r") }
        return nil
    }

    /// Notes not seen yet go to workers that are working (Claude Code takes them in as it goes) or waiting for messages;
    /// the rest keep theirs for their next message.
    static func deliverNotes() {
        for p in ProjectBook.projects {
            for w in liveWorkers(p) where !w.unreadNotes.isEmpty {
                guard let pane = w.pane else { continue }
                pane.refreshAgent()
                guard waiters[pane.paneID] != nil || pane.agent?.status == .working else { continue }
                if send(ProjectNotes.message(w.unreadNotes), to: pane) == nil { w.unreadNotes = [] }
            }
        }
    }

    /// Notes a worker hasn't seen, put before a message for it (and so seen).
    static func withNotes(_ message: String, for w: WorkerInfo) -> String {
        let text = ProjectNotes.withNotes(message, unread: w.unreadNotes)
        w.unreadNotes = []
        return text
    }

    /// post_note: a fact for the whole project, from the Lead or a worker.
    static func postNote(_ req: ProjectTools.Request) -> Data {
        let text = (req.args["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let why = ProjectNotes.refusal(text) { return ProjectTools.reply(why, error: true) }
        return onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let mine = ProjectBook.worker(pane)
            guard let p = ProjectBook.led(by: pane) ?? mine?.project else {
                return ProjectTools.reply("You're not in a project, so there's no notes board.", error: true)
            }
            let from = mine?.worker.name ?? "the Lead"
            let note = ProjectNotes.Note(from: from, text: text, at: Date())
            p.notes = ProjectNotes.adding(note, to: p.notes)
            let others = liveWorkers(p).filter { $0 !== mine?.worker }
            for w in others { w.unreadNotes.append(note) }
            if mine != nil {
                p.pending.append(ProjectNotes.leadCopy(from: from, text: text))
                deliverSoon()
            }
            deliverNotes()
            startEngine()
            changed()
            return ProjectTools.reply(ProjectNotes.posted(to: others.map(\.name), lead: mine != nil))
        }
    }

    /// read_notes: the board.
    static func readNotes(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let mine = ProjectBook.worker(pane)
            guard let p = ProjectBook.led(by: pane) ?? mine?.project else {
                return ProjectTools.reply("You're not in a project, so there's no notes board.", error: true)
            }
            mine?.worker.unreadNotes = []
            return ProjectTools.reply(ProjectNotes.board(p.notes, now: Date()))
        }
    }

    // MARK: Settings

    /// project_settings: the checks command and the budget, set or shown.
    static func projectSettings(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let p = ProjectBook.led(by: pane) else {
                return ProjectTools.reply("Only a project's Lead has its settings, and this tab isn't one (a tab becomes a Lead when it starts workers).", error: true)
            }
            applySettings(req.args, to: p)
            return ProjectTools.reply(settingsText(p))
        }
    }

    /// start_workers', propose_plan's or project_settings' checks and budget_tokens, kept in the project.
    static func applySettings(_ args: [String: Any], to p: ProjectInfo) {
        let set = ProjectSettings.parse(args)
        if let c = set.checks { p.checks = c }
        if let b = set.budget {
            p.budgetTokens = b
            // Raised or lowered, it's told (and kept) again from where it stands now.
            p.budgetLevel = .under
            keepBudget(p)
            startEngine()
        }
    }

    static func settingsText(_ p: ProjectInfo) -> String {
        ProjectSettings.text(project: p.name, checks: p.checks, budget: p.budgetTokens, used: usage(of: p).total, spent: p.budgetLevel == .spent)
    }

    /// The last plan's warm, checks and budget_tokens, by the Lead's pane, for start_workers.
    static var planSettings: [String: [String: Any]] = [:]

    // MARK: wait_for

    /// A command wait_for runs (or a GitHub run it watches), which keeps running past the call's timeout as a job.
    final class Job {
        let id: String
        let what: String
        let log: String
        let started = Date()
        var process: HiddenProcess?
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

    /// Its exit status, once it's ended.
    static func jobExit(_ j: Job) -> Int32? {
        jobLock.lock(); defer { jobLock.unlock() }
        return j.exit
    }

    /// Starts `script` in `folder` as a job, its output kept in a log.
    static func startJob(_ script: String, what: String, in folder: String, env: [String: String]) -> Result<Job, ProjectTools.ProjectError> {
        jobLock.lock()
        let running = jobs.values.filter { $0.exit == nil }.count
        jobCount += 1
        let id = "job-\(jobCount)"
        jobLock.unlock()
        guard running < ProjectWaits.maxJobs else { return .failure(.init(ProjectWaits.tooManyJobs)) }
        guard GitShell.sh != nil else { return .failure(.init("wait_for runs commands in Git for Windows' bash, and it isn't installed (its sh.exe wasn't found).")) }
        let dir = WindowsPath.join(tempFolder, "solanum-jobs")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let log = WindowsPath.join(dir, "\(id)-\(GetCurrentProcessId()).log")
        FileManager.default.createFile(atPath: log, contents: nil)
        let job = Job(id: id, what: what, log: log)
        let p = runLogged(script, in: folder, env: env, log: log) { code in
            jobLock.lock()
            job.exit = code
            job.ended = Date()
            job.process = nil
            jobLock.unlock()
        }
        guard let p else { return .failure(.init("Couldn't run it: Git for Windows' bash didn't start.")) }
        jobLock.lock()
        if job.exit == nil { job.process = p }
        jobs[id] = job
        jobLock.unlock()
        return .success(job)
    }

    /// A finished job, for Claude.
    static func jobResult(_ j: Job) -> String {
        jobLock.lock()
        let (exit, ended) = (j.exit, j.ended)
        jobLock.unlock()
        let output = (try? String(contentsOfFile: j.log, encoding: .utf8)) ?? ""
        return ProjectWaits.jobResult(id: j.id, what: j.what, exit: exit, seconds: (ended ?? Date()).timeIntervalSince(j.started), output: output, log: j.log)
    }

    /// The pipe each call being answered came on, by the thread answering it: whether its caller's still there.
    private static let callsLock = NSLock()
    private static var calls: [DWORD: UInt] = [:]

    /// From the pipe's thread, around a call: the pipe it came on.
    static func answering(on pipe: HANDLE?) {
        callsLock.lock(); defer { callsLock.unlock() }
        calls[GetCurrentThreadId()] = pipe.map { UInt(bitPattern: $0) }
    }

    /// Whether the MCP process that made the call on this thread has gone (Claude Code ended, or gave up on the call).
    static func callerGone() -> Bool {
        callsLock.lock()
        let bits = calls[GetCurrentThreadId()]
        callsLock.unlock()
        guard let bits, let pipe = HANDLE(bitPattern: bits) else { return false }
        var avail: DWORD = 0
        if PeekNamedPipe(pipe, nil, 0, nil, &avail, nil) { return false }
        let e = GetLastError()
        return e == DWORD(ERROR_BROKEN_PIPE) || e == DWORD(ERROR_PIPE_NOT_CONNECTED) || e == DWORD(ERROR_NO_DATA)
    }

    /// wait_for: blocks this call's thread (not the window's) until what it names happens, or the timeout.
    static func waitFor(_ req: ProjectTools.Request) -> Data {
        var ask: ProjectWaits.Ask
        switch ProjectWaits.parse(req.args) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let a): ask = a }
        typealias Who = (pane: String, folder: String, project: ProjectInfo?, lead: Bool, worker: WorkerInfo?)
        let who: Result<Who, ProjectTools.ProjectError> = onMain {
            guard let pane = caller(req) else { return .failure(.init(notInSolanumText)) }
            let led = ProjectBook.led(by: pane)
            let mine = ProjectBook.worker(pane)
            let p = led ?? mine?.project
            if let w = ask.worker {
                guard let p, led != nil else { return .failure(.init("Only a project's Lead waits for its workers (worker); you can wait for a command, a GitHub run, a path, a branch or messages.")) }
                let names = liveWorkers(p).map(\.name)
                if w != "any", !names.contains(w) {
                    return .failure(.init("There's no worker named \"\(w)\" in this project" + (names.isEmpty ? "." : "; its workers: " + names.joined(separator: ", ") + ".")))
                }
                if w == "any", names.isEmpty, p.pending.isEmpty { return .failure(.init("This project has no workers to wait for.")) }
            }
            if ask.messages, mine == nil, led == nil { return .failure(.init("messages is for a project's workers.")) }
            return .success((pane.paneID, folder(of: pane) ?? home, p, led != nil, mine?.worker))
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
            let env = onMain { () -> [String: String] in
                guard let w = me.worker, let p = me.project else { return [:] }
                return environment(of: w, in: p)
            }
            let script = ask.command ?? ProjectWaits.githubScript(ask.githubRun ?? "latest")
            switch startJob(script, what: ProjectWaits.jobName(ask), in: me.folder, env: env) {
            case .failure(let e): return ProjectTools.reply(e.message, error: true)
            case .success(let j): job = j
            }
        }

        if ask.messages { onMain { waiters[me.pane] = waiters[me.pane] ?? [] } }
        defer { if ask.messages { onMain { waiters[me.pane] = nil } } }
        if ask.messages || ask.worker != nil { onMain { startEngine() } }

        var watch = ProjectWaits.Watch()
        watch.gone = callerGone
        watch.folder = me.folder
        watch.sh = shell
        watch.path = ask.path.map { ($0, ProjectPaths.resolve($0, in: me.folder)) }
        if ask.worker != nil { watch.reports = takeReports }
        if let w = ask.worker, w != "any", let p = me.project {
            watch.workerGone = {
                onMain {
                    guard let t = liveWorkers(p).first(where: { $0.name == w })?.pane else { return "\(w) isn't in the project any more (merged, discarded or its tab closed)." }
                    return t.host == nil ? "\(w)'s tab's shell has ended." : nil
                }
            }
        }
        if let j = job { watch.job = { jobExit(j) != nil ? jobResult(j) : nil } }
        if ask.messages {
            watch.messages = {
                onMain {
                    let m = waiters[me.pane] ?? []
                    if !m.isEmpty { waiters[me.pane] = [] }
                    return m
                }
            }
        }
        let r = ProjectWaits.watch(ask, watch, job: job?.id)
        return ProjectTools.reply(r.text, error: r.error)
    }
}
