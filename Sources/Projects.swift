import AppKit

// Projects (ProjectTools.swift has what's shared): Claude Code in a tab calls Solanum's MCP tools, and the tab becomes a
// project's Lead the moment it starts its first worker: it's put in a tab group named for its folder (or its own group,
// if it was in one), and each worker is a tab in that group running Claude Code on its brief, started in the background
// without taking focus. With its last worker's tab closed the Lead is still one, ready for the next: the project ends
// when its Lead's tab closes, or with Stop Project.
//
// The MCP process (`Solanum --mcp solanum`, run by Claude Code) is ProjectRelay: it passes each call to this app over a
// Unix socket in the user's temp folder named for the app's process, found through the session's environment
// (SOLANUM_SOCKET, SOLANUM_PANE_ID, set in every tab's shell) or, if Claude Code didn't pass that on, by walking up
// its parent processes to the app, which also tells the app which tab is calling.

/// A project: its Lead, the group its tabs are in, and workers' reports waiting to be pasted into the Lead.
final class ProjectInfo {
    weak var lead: TabSession?
    /// The Lead's pane (its tab may be split).
    /// (Changed when a tab takes over a group whose Lead is gone: Make Lead of This Group, adopt_worker.)
    var leadPane: String
    /// As the New project sheet named it (the folder's name by default).
    var name: String
    /// The Lead's folder when the project began: workers' claims are relative to it.
    let folder: String
    /// The group was made for the project (the Lead wasn't in one), so it goes when the project does.
    let ownsGroup: Bool
    var pending: [String] = []
    /// When the Lead last finished a turn.
    var leadStoppedAt: Date?
    /// When reports were last pasted into the Lead (see `deliver`).
    var deliveredAt: Date?
    var leadSession: String?
    /// What the Lead last handed its workers (start_workers' handoff), and their setup and environment.
    var handoff = ""
    var setup = ""
    var env: [String: String] = [:]
    /// The command run in a worker's folder when it reports (ProjectChecks; empty: none), one worker's at a time.
    var checks = ""
    let checkQueue = DispatchQueue(label: "solanum.project-checks")
    /// The most tokens its workers may use (ProjectUsage; 0: no limit), and how far they've got, as last told.
    var budgetTokens = 0
    var budgetLevel = ProjectUsage.Level.under
    /// Tokens of its workers that have gone (merged, discarded, closed), still counted.
    var pastUsage = ProjectUsage.Tokens()
    /// Its notes board (post_note).
    var notes: [ProjectNotes.Note] = []
    /// Workers the Lead discarded, by their panes' ids: it can still close their tabs, and those they opened (close_tab).
    var letGo: [String: String] = [:]
    /// Files two of its workers (or one and the Lead) have both changed, as last compared, and those the Lead's been told of.
    var collisions: [ProjectCollisions.Collision] = []
    var collisionsTold: Set<String> = []
    /// Each worker's own color by its name (WorkerColors), gone ones too: a name used again keeps its color.
    private(set) var colors: [String: Int] = [:]

    /// Gives `name` its color, when it starts or joins. `live`: the workers in the project now.
    func giveColor(_ name: String, live: Set<String>) {
        colors[name] = WorkerColors.pick(name, given: colors, live: live)
    }

    /// The colors a saved session had; its workers without one (an older session) get theirs in order.
    func restoreColors(_ saved: [String: Int]?, workers: [String]) {
        colors = saved ?? [:]
        for (i, n) in workers.enumerated() { giveColor(n, live: Set(workers[..<i])) }
    }

    init(lead: TabSession?, leadPane: String, name: String, folder: String, ownsGroup: Bool) {
        self.lead = lead
        self.leadPane = leadPane
        self.name = name
        self.folder = folder
        self.ownsGroup = ownsGroup
    }
}

/// A worker tab: its name, its task, when it started, and its worktree, if it has one of its own.
final class WorkerInfo {
    let name: String
    let task: String
    var worktree: ProjectTools.Worktree?
    let started = Date()
    /// Its Claude Code session, once seen (kept after Claude Code ends, for its transcript).
    var session: String?
    /// The question it's stopped on that the Lead was last told of (so it's told once).
    var askedAbout: [String]?
    /// When the Lead stopped it (tell_worker's interrupt, with no message).
    var stoppedByLead: Date?
    /// Its place in the project (1, 2…), which sets its ports (ProjectTools.port).
    var index = 0
    /// Sharing the Lead's folder: the files it may change, relative to the project's folder (empty: no claims).
    var claims: [String] = []
    /// What the rail shows of it, read every few seconds (see `refreshLive`): lines changed since it started, its
    /// commits and uncommitted files, and its latest tool call.
    var live = Live()
    /// Its branch against the Lead's checkout, as its last report found.
    var lastMerge: ProjectReports.MergeCheck?
    /// Its reports and questions go to the Lead (the New worker sheet's "Reports to the Lead"); off, it's the user's: they
    /// show in its own tab only, and the Lead isn't told when it finishes or asks.
    var reports = true
    /// It was a session of its own that joined the project (join_project): merging or discarding it lets it go,
    /// leaving its tab, folder and branch, which the project didn't make.
    var joined = false
    /// The Lead started it in a folder that was there already (start_workers' folder): that and its branch stay when it goes.
    var keepsFolder = false
    /// The folder it started in (in its worktree, where the Lead's folder is in the Lead's checkout): checks run there.
    var cwd: String?
    /// How the project's checks went on it, last time they ran (ProjectChecks).
    var check: ProjectChecks.State?
    /// Its session's tokens, counted as its transcript grows (ProjectUsage).
    var usage = ProjectUsage.Counter()
    /// Notes posted on the project's board since it last had a message (post_note).
    var unreadNotes: [ProjectNotes.Note] = []
    /// Started as a fork of this session of the Lead's (WarmStart), and the copies of the Lead's transcript made for
    /// it, removed once it runs.
    var forkedFrom: String?
    var forkCopies: [String] = []

    struct Live: Equatable {
        var added = 0
        var removed = 0
        var commits = 0
        var uncommitted = 0
        var activity: String?
        /// The files its lines changed are in (the edge strip's bar on the Lead counts them).
        var files = 0
    }

    init(name: String, task: String, worktree: ProjectTools.Worktree? = nil) {
        self.name = name
        self.task = task
        self.worktree = worktree
    }
}

extension Notification.Name {
    /// A project started or ended, or its workers' facts changed: the rails redraw.
    static let solanumProjectsChanged = Notification.Name("SolanumProjectsChanged")
}

enum Projects {
    // MARK: The socket

    /// The per-user temp folder (not $TMPDIR, which a process can be started with something else in).
    static var tempFolder: String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let n = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
        return n > 0 ? String(cString: buf) : NSTemporaryDirectory()
    }

    static func socketPath(for pid: pid_t) -> String {
        (tempFolder.hasSuffix("/") ? tempFolder : tempFolder + "/") + "solanum-\(pid).sock"
    }

    private static var listening: Int32 = -1
    private(set) static var socketPath = ""

    /// Starts listening for the MCP process's calls (at launch).
    static func startServer() {
        guard listening < 0 else { return }
        let path = socketPath(for: getpid())
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var addr = unixAddress(path) else { return }
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            return Diagnostics.log("projects: couldn't listen at \(path) (errno \(errno))")
        }
        chmod(path, 0o600)
        listening = fd
        socketPath = path
        Thread.detachNewThread {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    return
                }
                // A thread of its own: a call may wait a long while (wait_for).
                Thread.detachNewThread { serve(client) }
            }
        }
    }

    static func stopServer() {
        guard listening >= 0 else { return }
        close(listening)
        listening = -1
        unlink(socketPath)
    }

    static func unixAddress(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        return addr
    }

    /// One call: a line in, a line out.
    private static func serve(_ client: Int32) {
        defer { close(client) }
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while !data.contains(10), data.count < 4_000_000 {
            let n = read(client, &buf, buf.count)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
        }
        let reply: Data
        if let line = data.split(separator: 10).first, let req = ProjectTools.Request(Data(line)) {
            Thread.current.threadDictionary["solanum.client"] = client
            reply = handle(req)
        } else {
            reply = ProjectTools.reply("Solanum couldn't read that call.", error: true)
        }
        reply.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(client, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { break }
                off += n
            }
        }
    }

    // MARK: Calls

    /// A call, on the socket's thread: what's about the app's tabs is done on the main thread, and git's work here.
    static func handle(_ req: ProjectTools.Request) -> Data {
        switch req.tool {
        case "start_workers": return startWorkers(req)
        case "propose_plan": return proposePlan(req)
        case "project_status": return projectStatus(req)
        case "worker_diff": return workerDiff(req)
        case "merge_worker": return mergeWorker(req)
        case "discard_worker": return discardWorker(req)
        case "tell_worker": return tellWorker(req)
        case "answer_worker": return answerWorker(req)
        case "check_claim": return checkClaim(req)
        case "claim_files": return claimFiles(req)
        case "debug_pane": return debugPane(req)
        case "join_project": return joinProject(req)
        case "leave_project": return leaveProject(req)
        case "adopt_worker": return adoptWorker(req)
        case "tell_lead": return tellLead(req)
        case "open_tab": return openTab(req)
        case "open_file": return openFile(req)
        case "open_page": return openPage(req)
        case "page_screenshot": return pageScreenshot(req)
        case "page_read": return pageRead(req)
        case "page_console": return pageConsole(req)
        case "page_eval": return pageEval(req)
        case "page_act": return pageAct(req)
        case "page_network": return pageNetwork(req)
        case "page_perf": return pagePerf(req)
        case "run_in_tab": return runInTab(req)
        case "read_tab": return readTab(req)
        case "rename_tab": return renameTab(req)
        case "highlight_tab": return highlightTab(req)
        case ChatQuestions.tool: return settleQuestions(req)
        case "close_tab": return closeTab(req)
        case "wait_for": return waitFor(req)
        case "post_note": return postNote(req)
        case "read_notes": return readNotes(req)
        case "project_settings": return projectSettings(req)
        case "read_context": return readContext(req)
        case "list_agents": return onMain { caller(req) == nil ? notInSolanum : ProjectTools.reply(listAgents()) }
        default: return ProjectTools.reply("Solanum has no tool named \(req.tool).", error: true)
        }
    }

    static let notInSolanumText = "Solanum couldn't tell which of its tabs this Claude Code session is in. These tools work in Claude Code started in a Solanum tab (not in tmux or over ssh)."
    static var notInSolanum: Data { ProjectTools.reply(notInSolanumText, error: true) }

    static func onMain<T>(_ f: () -> T) -> T { Thread.isMainThread ? f() : DispatchQueue.main.sync(execute: f) }

    static var allPanes: [TerminalView] {
        ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs).flatMap(\.panes)
    }

    /// The pane the call comes from: the one its environment named, or the one whose shell started Claude Code.
    static func caller(_ req: ProjectTools.Request) -> TerminalView? {
        let panes = allPanes
        if let id = req.pane, let p = panes.first(where: { $0.paneID == id }) { return p }
        for pid in req.ancestors {
            if let p = panes.first(where: { $0.pty?.pid == pid }) { return p }
        }
        return nil
    }

    /// Runs a shell script in `dir` and waits for it (off the main thread).
    static func sh(_ script: String, in dir: String, timeout: TimeInterval = 60) -> (ok: Bool, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        env["GIT_TERMINAL_PROMPT"] = "0"
        // Looking at a worktree doesn't rewrite its index, which lives in the Lead's .git: each look woke the sidebar's
        // watch there, for a git status of its own.
        env["GIT_OPTIONAL_LOCKS"] = "0"
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (false, "", "\(error)") }
        var outData = Data(), errData = Data()
        let reading = DispatchGroup()
        for (pipe, isOut) in [(out, true), (err, false)] {
            reading.enter()
            DispatchQueue.global().async {
                let d = pipe.fileHandleForReading.readDataToEndOfFile()
                if isOut { outData = d } else { errData = d }
                reading.leave()
            }
        }
        // Weak, so a finished command's pipes don't stay open until the time it was allowed is up.
        let timer = DispatchWorkItem { [weak p] in if let p, p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        // Past the limit, whatever still holds the pipes open is given up on (as in GitRunner): waited for, one command
        // stopped every worker's facts, token counts and collision checks for good.
        guard reading.wait(timeout: .now() + timeout + 2) == .success else {
            if p.isRunning { p.terminate() }
            return (false, "", "Timed out.")
        }
        p.waitUntilExit()
        timer.cancel()
        return (p.terminationStatus == 0, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
    }

    // MARK: Starting workers

    /// A worker made ready: its worktree, the folder it starts in, and what was brought over from the Lead's checkout.
    struct Prepared {
        let worktree: ProjectTools.Worktree
        let cwd: String
        let brought: [String]
        let memory: Bool
        /// It's a folder that was there already (ProjectFolders), not a worktree made for it.
        var kept = false
    }

    static func startWorkers(_ req: ProjectTools.Request) -> Data {
        // Who's asking, and for what (the app's tabs, on the main thread).
        let asked = req.args["workers"] as? [[String: Any]] ?? []
        // Their permission mode: auto unless the Lead asked for another (the user wanting one).
        let mode = (req.args["mode"] as? String).flatMap { ProjectTools.workerModes.contains($0) ? $0 : nil } ?? "auto"
        typealias Ask = (pane: String, folder: String, workers: [(name: String, task: String)], root: String, claims: [String: [String]],
                         session: String?, settings: [String: Any], folders: [(name: String, folder: String)])
        // Whose context each worker starts with (context_from), by its name: found with the app's tabs.
        var sources: [String: ContextSource] = [:]
        let checked: Result<Ask, ProjectTools.ProjectError> = onMain {
            guard let pane = caller(req) else { return .failure(.init(notInSolanumText)) }
            guard let lead = pane.tab, let column = lead.owner as? TabColumn else { return .failure(.init("This tab can't start workers.")) }
            if lead.worker != nil {
                return .failure(.init("You're a worker: only the project's Lead starts workers. Finish your task and summarize it instead."))
            }
            // The plan's warm, checks and budget (propose_plan), unless this call says otherwise.
            var settings = planSettings[pane.paneID] ?? [:]
            for k in ProjectSettings.keys { if let v = req.args[k] { settings[k] = v } }
            if let p = lead.group?.project, p.budgetLevel == .spent,
               let why = ProjectSettings.spentRefusal(used: usage(of: p).total, budget: p.budgetTokens, args: settings) { return .failure(.init(why)) }
            let existing = lead.group.map { g in column.tabs(in: g).compactMap { $0.worker?.name } } ?? []
            let running = lead.group.map { g in column.tabs(in: g).filter { $0.worker != nil }.count } ?? 0
            let folder = pane.currentDirectory ?? NSHomeDirectory()
            var claims: [String: [String]] = [:]
            if let g = lead.group { for t in column.tabs(in: g) { if let w = t.worker, !w.claims.isEmpty { claims[w.name] = w.claims } } }
            let folders = (lead.group.map { column.tabs(in: $0) } ?? []).compactMap { t in t.worker.flatMap { w in w.worktree.map { (name: w.name, folder: $0.folder) } } }
            let session = leadSession(pane)
            for w in asked {
                guard let from = (w["context_from"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !from.isEmpty,
                      let name = (w["name"] as? String).flatMap(ProjectTools.cleanName) else { continue }
                if let d = w["context_depth"] as? String, !ContextDigest.depths.contains(d) {
                    return .failure(.init("\(name)'s context_depth is summary or full. Nothing was started."))
                }
                switch contextSource(from, lead: pane) {
                case .success(let src): sources[name] = src
                case .failure(let e): return .failure(.init("\(name)'s context_from: " + e.message + " Nothing was started."))
                }
            }
            return ProjectTools.validate(asked, existing: existing, room: ProjectTools.maxWorkers - running).map {
                (pane.paneID, folder, $0, lead.group?.project?.folder ?? folder, claims, session, settings, folders)
            }
        }
        let ask: Ask
        switch checked {
        case .failure(let e): return ProjectTools.reply(e.message, error: true)
        case .success(let a): ask = a
        }

        // Their worktrees (git, here): each worker's own say (its worktree), else the plan's (worktrees).
        let planOwn = req.args["worktrees"] as? Bool ?? true
        var ownSay: [String: Bool] = [:]
        for w in asked { if let n = (w["name"] as? String).flatMap(ProjectTools.cleanName), let o = w["worktree"] as? Bool { ownSay[n] = o } }
        var notes: [String] = []
        var prepared: [String: Prepared] = [:]
        var failed: [String] = []
        var checkout: ProjectWorktrees.Checkout?
        // Those given a folder that's there already: looked at before anything's made, so a wrong one starts nothing.
        var given: [String: String] = [:]
        for w in asked {
            guard let n = (w["name"] as? String).flatMap(ProjectTools.cleanName),
                  let raw = (w["folder"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
            let expanded = (raw as NSString).expandingTildeInPath
            given[n] = ((expanded.hasPrefix("/") ? expanded : (ask.folder as NSString).appendingPathComponent(expanded)) as NSString).standardizingPath
        }
        if !given.isEmpty {
            let head = sh("git rev-parse -q --verify HEAD", in: ask.folder).out.trimmingCharacters(in: .whitespacesAndNewlines)
            let script = ProjectFolders.script(lead: head)
            let leads = ProjectFolders.parse(sh(script, in: ask.folder).out)
            var taken = ask.folders
            for w in ask.workers {
                guard let folder = given[w.name] else { continue }
                var dir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: folder, isDirectory: &dir), dir.boolValue else {
                    return ProjectTools.reply("\(w.name)'s folder, \(folder), doesn't exist. Nothing was started.", error: true)
                }
                let place = ProjectFolders.parse(sh(script, in: folder).out)
                if let why = ProjectFolders.problem(w.name, folder: folder, place: place, lead: leads, taken: taken) {
                    return ProjectTools.reply(why + " Nothing was started.", error: true)
                }
                guard let place else { continue }
                taken.append((w.name, place.top))
                prepared[w.name] = Prepared(worktree: .init(branch: place.branch, folder: place.top, base: place.base), cwd: folder, brought: [], memory: false, kept: true)
                if place.changes > 0 { notes.append("\(w.name)'s folder has \(place.changes) file\(place.changes == 1 ? "" : "s") with uncommitted changes already; it's told to leave them.") }
            }
        }
        if ask.workers.contains(where: { given[$0.name] == nil && (ownSay[$0.name] ?? planOwn) }) {
            let r = sh(ProjectWorktrees.checkoutScript, in: ask.folder)
            checkout = r.ok ? ProjectWorktrees.parseCheckout(r.out) : nil
            if checkout == nil {
                notes.append("This folder isn't in a git repository, so the workers share it: each must keep to its own files.")
            } else if checkout?.head.isEmpty == true {
                notes.append("This repository has no commits yet, so the workers share your folder: each must keep to its own files.")
                checkout = nil
            }
        }
        /// It works in the Lead's folder: no repository to make it a worktree in, or it (or the plan) said so.
        func shares(_ name: String) -> Bool { given[name] == nil && (checkout == nil || !(ownSay[name] ?? planOwn)) }

        // Sharing the folder: the files each such worker asked for, relative to the project's folder, clashing with no
        // one's (before any worktree is made, so a clash starts nothing).
        var claimed: [String: [String]] = [:]
        if ask.workers.contains(where: { shares($0.name) }) {
            let prefix = ask.folder == ask.root ? "" : ask.folder.hasPrefix(ask.root + "/") ? String(ask.folder.dropFirst(ask.root.count + 1)) + "/" : nil
            for w in asked {
                guard let name = (w["name"] as? String).flatMap(ProjectTools.cleanName), shares(name) else { continue }
                let files = ProjectTools.files(w)
                guard !files.isEmpty else { continue }
                guard let prefix else {
                    return ProjectTools.reply("Workers' files are relative to the project's folder, \(ask.root), and you're outside it now: start them from there.", error: true)
                }
                claimed[name] = files.map { prefix + $0 }
            }
            let clashes = ProjectClaims.clashes(ask.workers.compactMap { w in claimed[w.name].map { (w.name, $0) } }, existing: ask.claims)
            if !clashes.isEmpty {
                return ProjectTools.reply("Workers sharing a folder need files of their own, and these overlap: " + clashes.joined(separator: "; ") + ". Nothing was started.", error: true)
            }
        }

        if let c = checkout {
            var carry = ProjectWorktrees.carryOver(in: c.top)
            let included = ProjectWorktrees.parseIncluded(sh(ProjectWorktrees.includeScript, in: c.top).out)
            carry.folders += included.folders.filter { !carry.folders.contains($0) }
            carry.files += included.files.filter { !carry.files.contains($0) }
            for w in ask.workers where !shares(w.name) && given[w.name] == nil {
                let r = sh(ProjectWorktrees.addScript(top: c.top, name: w.name), in: c.top)
                guard r.ok, let added = ProjectWorktrees.parseAdded(r.out) else {
                    let why = r.err.split(separator: "\n").first.map(String.init) ?? "git failed"
                    failed.append("\(w.name) didn't start: its worktree couldn't be made (\(why)).")
                    continue
                }
                let brought = bringOver(carry, from: c.top, to: added.folder)
                let inside = c.prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                var cwd = inside.isEmpty ? added.folder : added.folder + "/" + inside
                if !FileManager.default.fileExists(atPath: cwd) { cwd = added.folder }
                let memory = ProjectWorktrees.shareMemory(lead: ask.folder, worker: cwd, home: NSHomeDirectory())
                prepared[w.name] = Prepared(worktree: .init(branch: added.branch, folder: added.folder, base: c.head), cwd: cwd, brought: brought, memory: memory)
            }
            if c.changes > 0, prepared.values.contains(where: { !$0.kept }) {
                notes.append("Your checkout has \(c.changes) file\(c.changes == 1 ? "" : "s") with uncommitted changes; they aren't in the workers' worktrees.")
            }
        }

        // Warm or cold (WarmStart): a fork of the Lead's conversation, its transcript put where each worker's Claude Code
        // will look for it.
        var warm: [String: [String]] = [:]
        var warmNotes: [String] = []
        // Started with another member's context (context_from): the session each forks (a worker's, or the Lead's), and
        // whose that is when it isn't the Lead's; or the member's digest, for its brief.
        var forkOf: [String: String] = [:]
        var forkName: [String: String] = [:]
        var borrowed: [String: (from: String, text: String)] = [:]
        let leadContext = ask.session.flatMap(context(of:))
        for w in ask.workers where shares(w.name) || prepared[w.name] != nil {
            let raw = asked.first { ($0["name"] as? String).flatMap(ProjectTools.cleanName) == w.name } ?? [:]
            if let src = sources[w.name] {
                let label = src.member.isLead ? "your" : "\(src.member.name)'s"
                if raw["context_depth"] as? String == "full" {
                    if let id = src.session, let copies = placeForFork(id, cwd: prepared[w.name]?.cwd ?? ask.folder) {
                        warm[w.name] = copies
                        forkOf[w.name] = id
                        if !src.member.isLead { forkName[w.name] = src.member.name }
                        if let c = context(of: id) {
                            warmNotes.append("\(w.name) is a fork of \(label) conversation, which reads ~\(ProjectReports.tokens(c)) tokens of context every turn.")
                        }
                        continue
                    }
                    warmNotes.append("\(w.name) got a digest of \(label) context instead of a fork: " + (src.session == nil ? "its Claude Code session couldn't be found." : "its transcript couldn't be found or copied."))
                }
                borrowed[w.name] = (src.member.isLead ? "you" : src.member.name, contextText(src, depth: "summary"))
                continue
            }
            let choice = WarmStart.decide(asked: raw["warm"] as? Bool ?? ask.settings["warm"] as? Bool, session: ask.session, context: leadContext)
            if let n = choice.note, !warmNotes.contains(n) { warmNotes.append(n) }
            guard choice.warm, let id = ask.session else { continue }
            if let copies = placeForFork(id, cwd: prepared[w.name]?.cwd ?? ask.folder) {
                warm[w.name] = copies
                forkOf[w.name] = id
            } else {
                warmNotes.append("\(w.name) started cold: your conversation's transcript couldn't be found or copied for it to fork.")
            }
        }

        // Their tabs (main thread again).
        return onMain {
            guard let pane = allPanes.first(where: { $0.paneID == ask.pane }), let lead = pane.tab, let column = lead.owner as? TabColumn else {
                warm.values.joined().forEach { try? FileManager.default.removeItem(atPath: $0) }
                return ProjectTools.reply("Your tab closed before the workers could start.", error: true)
            }
            let starting = ask.workers.filter { shares($0.name) || prepared[$0.name] != nil }
            let hadWorkers = lead.group.map { g in column.tabs(in: g).contains { $0.worker != nil } } ?? false
            guard !starting.isEmpty else { return ProjectTools.reply((failed + notes).joined(separator: "\n"), error: true) }
            let wasProject = lead.group?.project != nil
            let project = promote(lead, pane: pane.paneID, in: column, folder: ask.folder)
            // The Lead's handoff, kept for workers it adds later without one.
            if let h = (req.args["handoff"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty { project.handoff = h }
            if let s = (req.args["setup"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { project.setup = s }
            if let e = req.args["env"] as? [String: Any] { project.env = e.compactMapValues { $0 as? String ?? ($0 as? NSNumber)?.stringValue } }
            applySettings(ask.settings, to: project)
            planSettings[pane.paneID] = nil
            // Where this conversation is, for workers to search for what their brief leaves out.
            let leadTranscript = session(of: pane).flatMap(ClaudeSessions.transcript)
            // Each worker's place in the project, for its ports: the lowest not taken.
            var taken = Set((lead.group.map { column.tabs(in: $0) } ?? []).compactMap { $0.worker?.index })
            guard let g = lead.group else { return ProjectTools.reply("Couldn't make the project.", error: true) }
            var lines: [String] = []
            for w in starting {
                let ready = prepared[w.name]
                let end = (column.tabs.lastIndex { $0.group === g } ?? column.tabs.count - 1) + 1
                let tab = column.insertTab(cwd: ready?.cwd ?? ask.folder, at: end, group: g, select: false)
                tab.customTitle = w.name
                project.giveColor(w.name, live: Set(column.tabs(in: g).compactMap { $0.worker?.name }))
                tab.worker = WorkerInfo(name: w.name, task: w.task, worktree: ready?.worktree)
                tab.worker?.claims = claimed[w.name] ?? []
                tab.worker?.cwd = ready?.cwd ?? ask.folder
                tab.worker?.keepsFolder = ready?.kept ?? false
                if (asked.first { ($0["name"] as? String).flatMap(ProjectTools.cleanName) == w.name }?["reports"] as? Bool) == false { tab.worker?.reports = false }
                let fork = warm[w.name] != nil ? forkOf[w.name] : nil
                if let id = fork {
                    tab.worker?.forkedFrom = id
                    tab.worker?.forkCopies = warm[w.name] ?? []
                }
                let index = (1...ProjectTools.maxWorkers + 4).first { !taken.contains($0) } ?? 1
                taken.insert(index)
                tab.worker?.index = index
                // Headless test runs can start something other than Claude Code (no sessions, no tokens).
                var agent = Headless.active ? ProcessInfo.processInfo.environment["SOLANUM_DEV_WORKER_COMMAND"] ?? "claude" : "claude"
                // Auto mode, so nobody has to come back and approve it (another only when asked for, as start_workers' mode).
                // Warm: a fork of the Lead's session, its brief the first message.
                if let id = fork { agent = WarmStart.command(agent, session: id) }
                if agent.hasPrefix("claude") { agent += " --permission-mode " + mode }
                // Sharing the folder, its edits are checked against the workers' claims first (ProjectClaims); in a folder that
                // was there already, against the Lead's checkout and the others' folders (ProjectFolders).
                if agent.hasPrefix("claude"), ready == nil || ready?.kept == true, let hook = claimHookSettings() { agent += " --settings " + shellQuote(hook) }
                // What the Lead knows of its part, and the code it points to, read from the Lead's folder as it is now.
                let raw = asked.first { ($0["name"] as? String).flatMap(ProjectTools.cleanName) == w.name } ?? [:]
                let excerpts = ProjectTools.excerpts(raw["read_first"] as? [[String: Any]] ?? []) { path in
                    let full = path.hasPrefix("/") ? path : (ask.folder as NSString).appendingPathComponent(path)
                    return (try? String(contentsOfFile: full, encoding: .utf8)) ?? (try? String(contentsOfFile: full, encoding: .isoLatin1))
                }
                let brief = ProjectTools.brief(name: w.name, task: w.task, project: project.name, worktree: ready?.worktree, files: claimed[w.name] ?? [], handoff: project.handoff,
                                                index: index, setup: project.setup, context: raw["context"] as? String ?? "", excerpts: excerpts, leadTranscript: leadTranscript,
                                                forked: fork != nil, forkedFrom: forkName[w.name], contextByUser: raw["context_by"] as? String == "user",
                                                borrowed: borrowed[w.name]?.text ?? "",
                                                place: ready.flatMap { r in r.kept ? ProjectFolders.brief(branch: r.worktree.branch, folder: r.cwd, lead: ask.folder) : nil })
                tab.focusedPane.pendingCommand = ProjectTools.launch(agent + " " + briefArgument(brief, project: project.name, worker: w.name), name: w.name, index: index, env: project.env, setup: project.setup)
                column.startInBackground(tab)
                if let r = ready {
                    var line = "- \(w.name): branch \(r.worktree.branch), in \(FilePaths.abbreviate(r.cwd, home: NSHomeDirectory()))"
                    var extras: [String] = []
                    if fork != nil { extras.append("warm: a fork of \(forkName[w.name].map { "\($0)'s" } ?? "your") conversation") }
                    if let b = borrowed[w.name] { extras.append("with a digest of \(b.from == "you" ? "your" : b.from + "'s") context") }
                    if r.kept { extras.append("a checkout that was there already: it and its branch stay when the worker goes") }
                    if !r.brought.isEmpty { extras.append("brought over " + r.brought.joined(separator: ", ")) }
                    if r.memory { extras.append("your Claude Code memory shared") }
                    if !extras.isEmpty { line += " (" + extras.joined(separator: "; ") + ")" }
                    lines.append(line)
                } else if checkout != nil || !given.isEmpty {
                    let files = claimed[w.name] ?? []
                    lines.append("- \(w.name): in your folder, " + (files.isEmpty ? "with no files of its own" : "on " + files.joined(separator: ", ")))
                }
            }
            column.refreshTabBar()
            AgentsRunning.shared.setNeedsRefresh()
            startLive()
            NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil)
            // The window's sidebar shows the project, when it's open (the rail: the agents, docked).
            if !wasProject, let wc = column.owner, wc.rootView.sidebarVisible {
                wc.rootView.sidebar.mode = .agents
            }
            let names = starting.map(\.name).joined(separator: ", ")
            let one = starting.count == 1
            var text: String
            if !given.isEmpty {
                text = "Started \(ProjectTools.plural(starting.count, "worker")):\n" + lines.joined(separator: "\n")
            } else if let c = checkout, starting.contains(where: { prepared[$0.name] == nil }) {
                text = "Started \(ProjectTools.plural(starting.count, "worker")): those with worktrees of their own made from your commit \(c.head), the rest in your folder on their own files:\n" + lines.joined(separator: "\n")
            } else if let c = checkout {
                text = "Started \(ProjectTools.plural(starting.count, "worker")) in \(one ? "a worktree of its own" : "worktrees of their own"), made from your commit \(c.head):\n" + lines.joined(separator: "\n")
            } else {
                text = "Started \(ProjectTools.plural(starting.count, "worker")): \(names), \(one ? "in a tab" : "each in a tab") beside yours, in \(FilePaths.abbreviate(ask.folder, home: NSHomeDirectory()))."
                let forks = starting.filter { warm[$0.name] != nil && forkName[$0.name] == nil }.map(\.name)
                if !forks.isEmpty { text += " Warm (forks of your conversation): " + forks.joined(separator: ", ") + "." }
                for w in starting {
                    if let f = forkName[w.name] { text += " \(w.name) is a fork of \(f)'s conversation." }
                    if let b = borrowed[w.name] { text += " \(w.name) starts with a digest of \(b.from == "you" ? "your" : b.from + "'s") context." }
                }
            }
            for n in failed + notes + warmNotes { text += "\n" + n }
            let they = one ? "It" : "They"
            text += "\n" + (!wasProject ? "This tab is now the Lead of the project \"\(project.name)\"."
                            : hadWorkers ? "\(they) joined your project \"\(project.name)\"." : "\(they) \(one ? "is" : "are") the first worker\(one ? "" : "s") of your project \"\(project.name)\".")
            if !project.checks.isEmpty { text += " Checks (\(project.checks)) run in each worker's folder when it reports; its report says how they went." }
            if project.budgetTokens > 0 { text += " The workers' budget: \(ProjectReports.tokens(project.budgetTokens)) tokens." }
            text += " Carry on with your own part; their reports come to you (wait_for waits for one)."
            if project.handoff.isEmpty, warm.count + borrowed.count < starting.count { text += " (No handoff given: a worker started cold begins from its task alone, and explores what it needs.)" }
            if checkout != nil || !given.isEmpty { text += " When one is done, look at its branch and merge it." }
            text += "\n" + ProjectTools.namedMessages
            return ProjectTools.reply(text)
        }
    }

    /// A worker's brief as its command's argument: kept in a file (in the user's temp folder) and read into the
    /// argument by the shell, so a long one (the Lead's context, code it points to) isn't typed into the tab.
    static func briefArgument(_ brief: String, project: String, worker: String) -> String {
        let dir = (tempFolder as NSString).appendingPathComponent("solanum-briefs")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = (dir as NSString).appendingPathComponent("\(ProjectTools.cleanName(project) ?? "project")-\(worker).md")
        guard (try? brief.write(toFile: file, atomically: true, encoding: .utf8)) != nil else { return shellQuote(brief) }
        return "\"$(cat " + shellQuote(file) + ")\""
    }

    /// Diagnostics (not one of Claude's tools; asked over the socket by hand): the calling pane's blocks, Claude Code
    /// turns and input box as Solanum reads them, and its last lines' first cell (character, background) and length.
    static func debugPane(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let t = pane.terminal
            var out: [String] = []
            out.append("lastAbs=\(t.lastAbs) cursorAbs=\(t.cursorAbs) cols=\(t.cols) rows=\(t.rows) alt=\(t.usingAlt)")
            for b in t.blocks.suffix(3) {
                let turns = t.agentTurns(in: b)
                out.append("block \(b.command.prefix(40)) state=\(b.state) agent=\(b.isAgentSession) prompt=\(b.promptLine) out=\(b.outputLine.map(String.init) ?? "-") end=\(b.endLine.map(String.init) ?? "-") restored=\(b.restored) box=\(t.agentInputBoxTop(b).map(String.init) ?? "-") turns=\(turns.suffix(3).map { "\($0.promptLine)-\($0.promptEnd)..\($0.end)" })")
            }
            for a in max(t.firstAbs, t.lastAbs - 16)...t.lastAbs {
                guard let l = t.line(abs: a), let c = l.cells.first else { out.append("\(a): -"); continue }
                let ch = String(Character(Unicode.Scalar(c.ch) ?? " "))
                let run = l.cells.prefix { $0.ch == 0x2500 }.count
                out.append("\(a): \(ch) bg=\(c.bg) len=\(l.trimmedLength) rule=\(run) \(l.text().prefix(50))")
            }
            return ProjectTools.reply(out.joined(separator: "\n"))
        }
    }

    // MARK: Joining, leaving, telling the Lead

    /// join_project: a Claude Code session in another tab becomes a worker in a project: its tab moves into the
    /// project's group (beside its last tab), and the Lead's told what it's doing. Its folder and branch stay.
    static func joinProject(_ req: ProjectTools.Request) -> Data {
        let summary = (req.args["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return ProjectTools.reply("Say what you're working on and what you've found (summary): it's the Lead's context for you.", error: true) }
        // Who's joining, which project, and where each works (main thread).
        typealias Ask = (pane: TerminalView, tab: TabSession, project: ProjectInfo, here: String, leadFolder: String)
        let checked: Result<Ask, ProjectTools.ProjectError> = onMain {
            guard let pane = caller(req) else { return .failure(.init(notInSolanumText)) }
            guard let tab = pane.tab, tab.owner is TabColumn else { return .failure(.init("This tab can't join a project.")) }
            if let w = tab.worker { return .failure(.init("You're already \"\(w.name)\", a worker in \"\(tab.group?.project?.name ?? "a project")\".")) }
            if let p = tab.group?.project, p.leadPane == pane.paneID { return .failure(.init("You're the Lead of \"\(p.name)\"; a Lead can't join another project.")) }
            let want = (req.args["lead"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // A tab named for the Lead that runs Claude Code but isn't a project yet (one this session just opened for
            // it, say) becomes a project's Lead now, as New Project Here makes one.
            if !want.isEmpty, let column = tab.owner as? TabColumn, let wc = column.owner,
               let lead = newLead(named: want, for: pane, in: wc), let leadColumn = lead.owner as? TabColumn {
                let leadPane = lead.focusedPane
                // It's no longer a tab this session opened to run things in: it's the Lead.
                lead.opener = nil
                makeProject(lead, pane: leadPane, column: leadColumn, folder: leadPane.currentDirectory ?? pane.currentDirectory ?? NSHomeDirectory())
            }
            var seen = Set<ObjectIdentifier>()
            let projects = ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs).compactMap { $0.group?.project }
                .filter { $0.lead != nil && seen.insert(ObjectIdentifier($0)).inserted }
            guard !projects.isEmpty else { return .failure(.init("There's no project in Solanum to join: a project starts when a Claude Code session starts its first worker, or from New Project Here. Or open a tab running Claude Code to be the Lead (open_tab) and join it by its name (lead).")) }
            let picked: ProjectInfo?
            if want.isEmpty {
                picked = projects.count == 1 ? projects[0] : nil
            } else {
                picked = projects.first { $0.name.lowercased() == want }
                    ?? projects.first { p in p.lead.map { ($0.customTitle ?? $0.title).lowercased().contains(want) } ?? false }
                    ?? projects.first { $0.name.lowercased().contains(want) }
            }
            guard let p = picked else {
                let names = projects.map { p in "\"\(p.name)\" (Lead: \(p.lead.map { $0.customTitle ?? $0.title } ?? "?"))" }.joined(separator: ", ")
                return .failure(.init((want.isEmpty ? "There's more than one project; say which (lead): " : "No project matches \"\(want)\"; there's ") + names + "."))
            }
            guard let leadTab = p.lead, let leadColumn = leadTab.owner as? TabColumn, let column = tab.owner as? TabColumn,
                  leadColumn.owner === column.owner else {
                return .failure(.init("\"\(p.name)\"'s Lead is in another window. Move this tab into its window (drag it there), then join."))
            }
            let leadFolder = allPanes.first { $0.paneID == p.leadPane }?.currentDirectory ?? p.folder
            return .success((pane, tab, p, pane.currentDirectory ?? NSHomeDirectory(), leadFolder))
        }
        let ask: Ask
        switch checked {
        case .failure(let e): return ProjectTools.reply(e.message, error: true)
        case .success(let a): ask = a
        }
        // A checkout of its own on another branch (its own worktree, or another clone): the Lead can see and merge it.
        var worktree: ProjectTools.Worktree?
        let mine = sh("git rev-parse --show-toplevel && git rev-parse --abbrev-ref HEAD", in: ask.here, timeout: 10)
        let leads = sh("git rev-parse --show-toplevel && git rev-parse HEAD", in: ask.leadFolder, timeout: 10)
        let m = mine.out.split(separator: "\n").map(String.init), l = leads.out.split(separator: "\n").map(String.init)
        if mine.ok, leads.ok, m.count == 2, l.count == 2, m[0] != l[0], m[1] != "HEAD" {
            let base = sh("git merge-base HEAD \(shellQuote(l[1])) 2>/dev/null", in: ask.here, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
            if !base.isEmpty { worktree = ProjectTools.Worktree(branch: m[1], folder: m[0], base: base) }
        }
        return onMain {
            let p = ask.project, tab = ask.tab
            guard let leadTab = p.lead, let leadColumn = leadTab.owner as? TabColumn, let g = leadTab.group, let column = tab.owner as? TabColumn else {
                return ProjectTools.reply("The project ended before you could join it.", error: true)
            }
            let others = leadColumn.tabs(in: g).compactMap { $0.worker?.name }
            var name = (req.args["name"] as? String).flatMap(ProjectTools.cleanName) ?? ProjectTools.cleanName(tab.customTitle ?? tab.title) ?? "worker"
            if others.contains(name) { name = (2...99).map { "\(name)-\($0)" }.first { !others.contains($0) } ?? name }
            // Into the project's group, after its last tab.
            if column !== leadColumn {
                column.detach(tab)
                leadColumn.adopt(tab, keepGroup: true, at: (leadColumn.tabs.lastIndex { $0.group === g } ?? leadColumn.tabs.count - 1) + 1)
            } else if let from = column.tabs.firstIndex(of: tab), let last = column.tabs.lastIndex(where: { $0.group === g }) {
                column.moveTab(from: from, to: from < last ? last : last + 1)
            }
            tab.group = g
            // The tabs it opened (a dev server, a test run) come along, right after it, in the project's group.
            let paneIDs = Set(tab.panes.map(\.paneID))
            var after = tab
            for opened in column.tabs.filter({ $0.opener.map { paneIDs.contains($0.pane) } ?? false }) where opened.group?.project == nil {
                if column !== leadColumn {
                    column.detach(opened)
                    leadColumn.adopt(opened, keepGroup: true, at: (leadColumn.tabs.firstIndex(of: after) ?? leadColumn.tabs.count - 1) + 1)
                } else if let from = leadColumn.tabs.firstIndex(of: opened), let to = leadColumn.tabs.firstIndex(of: after) {
                    leadColumn.moveTab(from: from, to: from < to ? to : to + 1)
                }
                opened.group = g
                after = opened
            }
            let info = WorkerInfo(name: name, task: summary, worktree: worktree)
            info.joined = true
            let taken = Set(leadColumn.tabs(in: g).compactMap { $0.worker?.index })
            info.index = (1...ProjectTools.maxWorkers + 4).first { !taken.contains($0) } ?? 1
            info.session = session(of: ask.pane)
            p.giveColor(name, live: Set(leadColumn.tabs(in: g).compactMap { $0.worker?.name }))
            tab.worker = info
            leadColumn.refreshTabBar()
            AgentsRunning.shared.setNeedsRefresh()
            startLive()
            NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil)
            let place = worktree.map { "on its own branch \($0.branch), in \(FilePaths.abbreviate($0.folder, home: NSHomeDirectory())) (worker_diff and merge_worker work on it)" }
                ?? "in \(FilePaths.abbreviate(ask.here, home: NSHomeDirectory()))" + (ask.here == ask.leadFolder ? ", your folder" : "")
            p.pending.append("[Solanum] \"\(name)\" joined your project as a worker, \(place). What it says it's doing:\n\(summary)\n(It keeps its own conversation. tell_worker messages it; its report comes each time it finishes a turn. Merging or discarding it lets it go, leaving its tab, folder and branch; discard_worker with close: true also ends its session and closes its tab.)")
            deliverSoon()
            return ProjectTools.reply("You're now \"\(name)\", a worker in the project \"\(p.name)\"; the Lead (\(leadTab.customTitle ?? leadTab.title)) has been told what you're doing. Each time you finish a turn, Solanum sends it a report with your last message as the summary, so end turns with a short one: what you changed, how you checked it, what's left. Messages from it start with \"[From the Lead]\". tell_lead sends it something sooner; leave_project leaves.")
        }
    }

    /// The tab `want` names (its open_tab id, or its name) in `pane`'s window that could be made a Lead for it: running
    /// Claude Code, not `pane`'s own, not a worker or in a project already. Tabs `pane` opened first.
    private static func newLead(named want: String, for pane: TerminalView, in wc: TerminalWindowController) -> TabSession? {
        let tabs = wc.allTabs.filter { t in
            t !== pane.tab && t.worker == nil && t.group?.project == nil
                && t.panes.contains { $0.agent?.kind == .claude || $0.terminal.currentBlock?.isAgentSession == true }
        }
        let mine = tabs.filter { $0.opener?.pane == pane.paneID }
        for list in [mine, tabs] {
            if let t = list.first(where: { $0.opener?.id.lowercased() == want || ($0.customTitle ?? $0.title).lowercased() == want }) { return t }
        }
        for list in [mine, tabs] {
            if let t = list.first(where: { ($0.customTitle ?? $0.title).lowercased().contains(want) }) { return t }
        }
        return nil
    }

    /// leave_project: a worker that joined goes back to being a tab of its own; the Lead's told.
    static func leaveProject(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let tab = pane.tab, let w = tab.worker, let column = tab.owner as? TabColumn, let g = tab.group, let p = g.project else {
                return ProjectTools.reply("You're not a worker in a project.", error: true)
            }
            guard w.joined else { return ProjectTools.reply("The Lead started you for a task: finish it (or say in your summary why you can't), and the Lead lets you go.", error: true) }
            release(tab, from: g, in: column)
            p.pending.append("[Solanum] \"\(w.name)\" left your project; its tab is a tab of its own again.")
            deliverSoon()
            return ProjectTools.reply("You've left \"\(p.name)\"; the Lead's been told.")
        }
    }

    /// A worker that joined, let go: out of the group, a plain tab again.
    static func release(_ tab: TabSession, from g: TabGroup, in column: TabColumn) {
        tab.worker = nil
        tab.group = nil
        if let i = column.tabs.firstIndex(of: tab), let end = column.tabs.lastIndex(where: { $0.group === g }), i < end { column.moveTab(from: i, to: end) }
        tab.group = nil
        column.refreshTabBar()
        AgentsRunning.shared.setNeedsRefresh()
        NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil)
    }

    /// tell_lead: a worker's message, put in the Lead's Claude Code once it's free (as reports are).
    static func tellLead(_ req: ProjectTools.Request) -> Data {
        let message = (req.args["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return ProjectTools.reply("Say what to tell the Lead.", error: true) }
        return onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let tab = pane.tab, let w = tab.worker, let p = tab.group?.project else {
                return ProjectTools.reply("You're not a worker in a project, so there's no Lead to tell.", error: true)
            }
            p.pending.append("[Solanum] From \"\(w.name)\": \(message)")
            deliverSoon()
            return ProjectTools.reply("Sent: the Lead gets it once it's free (it may be in the middle of something). Carry on unless you can't without its answer.")
        }
    }

    /// Brings what git doesn't carry from the Lead's checkout into a new worktree: folders cloned (on APFS, no space
    /// taken until either side changes a file), files copied; none that the worktree already has. What came.
    static func bringOver(_ carry: ProjectWorktrees.CarryOver, from top: String, to worktree: String) -> [String] {
        let fm = FileManager.default
        var brought: [String] = []
        for rel in carry.folders + carry.files {
            let src = top + "/" + rel, dst = worktree + "/" + rel
            guard fm.fileExists(atPath: src), (try? fm.attributesOfItem(atPath: dst)) == nil else { continue }
            try? fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if clonefile(src, dst, UInt32(CLONE_NOFOLLOW)) == 0 {
                brought.append(rel)
            } else if carry.files.contains(rel), (try? fm.copyItem(atPath: src, toPath: dst)) != nil {
                brought.append(rel)
            } else {
                Diagnostics.log("projects: couldn't clone \(src) (errno \(errno))")
            }
        }
        return brought
    }

    // MARK: What the rail shows

    private static var liveTimer: Timer?
    private static var liveRunning = false
    private static var liveTicks = 0
    private static var seenObserver: NSObjectProtocol?
    private static var anyWindowSeen: Bool {
        ((NSApp.delegate as? AppDelegate)?.windows ?? []).contains { $0.window?.occlusionState.contains(.visible) == true }
    }

    /// Keeps workers' live facts fresh while any project runs: every 5 seconds, off the main thread.
    static func startLive() {
        startEngine()
        guard liveTimer == nil else { return }
        liveTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { t in
            let workers = allWorkers()
            if workers.isEmpty {
                t.invalidate()
                liveTimer = nil
                return
            }
            // Only the views show these (a report reads its own), so seldom while every window is covered, minimized or
            // on another Space, and at once when one is seen again.
            liveTicks += 1
            if anyWindowSeen || liveTicks % 6 == 0 { refreshLive(workers) }
        }
        if seenObserver == nil {
            seenObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { n in
                guard liveTimer != nil, (n.object as? NSWindow)?.windowController is TerminalWindowController, anyWindowSeen else { return }
                refreshLive(allWorkers())
            }
        }
        DispatchQueue.main.async { refreshLive(allWorkers()) }
    }

    /// Every worker tab in Solanum, with its pane.
    static func allWorkers() -> [(info: WorkerInfo, pane: TerminalView)] {
        ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs).compactMap { t in t.worker.map { ($0, t.focusedPane) } }
    }

    /// Dev aid (DevTools worker-pretend): live facts set by hand stay.
    static var devFrozenLive = false

    static func refreshLive(_ workers: [(info: WorkerInfo, pane: TerminalView)]) {
        guard !liveRunning, !devFrozenLive, !workers.isEmpty else { return }
        liveRunning = true
        let jobs = workers.map { w -> (WorkerInfo, String?, String?) in
            if let id = session(of: w.pane) { w.info.session = id }
            return (w.info, w.info.session, w.info.worktree == nil ? w.pane.currentDirectory : nil)
        }
        DispatchQueue.global(qos: .utility).async {
            var found: [(WorkerInfo, WorkerInfo.Live)] = []
            for (info, session, shared) in jobs {
                var live = WorkerInfo.Live()
                if let wt = info.worktree, FileManager.default.fileExists(atPath: wt.folder) {
                    var f = ProjectReports.Facts(name: info.name)
                    let out = sh(ProjectReports.factsScript(base: wt.base), in: wt.folder, timeout: 10).out
                    // Nothing at all: it ran out of time. What's shown stays.
                    if out.isEmpty { continue }
                    ProjectReports.parseFacts(out, into: &f)
                    let n = ProjectReports.lineCounts(f.shortstat)
                    (live.added, live.removed, live.commits, live.uncommitted, live.files) = (n.added, n.removed, f.commits, f.uncommitted, n.files)
                } else if let dir = shared, !info.claims.isEmpty {
                    // Sharing the folder: what's changed in its own files.
                    let paths = info.claims.map { shellQuote(":(glob)" + $0) }.joined(separator: " ")
                    let n = ProjectReports.lineCounts(sh("git diff --shortstat HEAD -- \(paths) 2>/dev/null", in: dir, timeout: 10).out)
                    (live.added, live.removed, live.files) = (n.added, n.removed, n.files)
                }
                if let id = session, let path = ClaudeSessions.transcript(id), let data = ClaudeTranscript.tail(of: path, bytes: 1 << 20) {
                    live.activity = ClaudeTranscript.activity(data).lastTool
                }
                found.append((info, live))
            }
            DispatchQueue.main.async {
                liveRunning = false
                var changed = false
                for (info, live) in found where info.live != live {
                    info.live = live
                    changed = true
                }
                if changed { NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil) }
            }
        }
    }

    // MARK: Reports

    /// An agent stopped (from TerminalView, a few seconds after it last worked): a Lead that finished its turn may take
    /// the reports waiting for it; a worker that did gets one made.
    static func agentStopped(_ pane: TerminalView, status: AgentStatus, worked: TimeInterval) {
        // When it finished its turn: notices about tabs it opened wait for that.
        if status == .done { turnEnded[pane.paneID] = Date() }
        guard let tab = pane.tab, let p = tab.group?.project else { return }
        if pane.paneID == p.leadPane {
            if status == .done { p.leadStoppedAt = Date() }
            deliverSoon()
        } else if let w = tab.worker, status == .done {
            w.askedAbout = nil
            // Stopped by the Lead, which knows: no report of that.
            if let s = w.stoppedByLead {
                w.stoppedByLead = nil
                if Date().timeIntervalSince(s) < 20 { return }
            }
            report(w, pane: pane, project: p, worked: worked)
        } else if let w = tab.worker, status == .waiting {
            // Stopped on a question: the Lead's told what it asks, to answer (answer_worker) or take to the user.
            let rows = (0..<pane.terminal.rows).map { pane.terminal.screen[$0].text() }
            let q = ChatLog.agentQuestion(rows, kind: pane.agent?.kind)
            let text: [String]
            if let q { text = q.text } else {
                let t = pane.terminal
                text = (max(0, t.cursorY - 8)...min(t.rows - 1, t.cursorY + 2)).map { t.screen[$0].text().trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty && !$0.allSatisfy { "─│╭╮╰╯ ".contains($0) } }.suffix(6).map { $0 }
            }
            let asked = text + (q?.options.map(\.label) ?? [])
            guard asked != w.askedAbout, w.reports else { return }
            w.askedAbout = asked
            p.pending.append(ProjectReports.question(worker: w.name, text: text, options: q?.options.map { ($0.key, $0.label) } ?? []))
            deliverSoon()
        }
    }

    /// The last lines with something on them on `pane`'s screen above its cursor (box drawing left out), for an agent's
    /// report when there's no transcript to read.
    static func lastLines(of pane: TerminalView, count: Int = 14) -> String? {
        let t = pane.terminal
        let rows = (0..<min(t.rows, t.cursorY + 1)).map { t.screen[$0].text().trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.allSatisfy { "─│╭╮╰╯┃━ ".contains($0) } }
        let text = rows.suffix(count).joined(separator: "\n")
        return text.isEmpty ? nil : "(the end of its screen)\n" + text
    }

    /// Makes a worker's report (git and its transcript read off the main thread) and queues it for the Lead.
    static func report(_ w: WorkerInfo, pane: TerminalView, project p: ProjectInfo, worked: TimeInterval, then: ((String) -> Void)? = nil) {
        let leadFolder = allPanes.first { $0.paneID == p.leadPane }?.currentDirectory
        if let id = session(of: pane) { w.session = id }
        let session = w.session
        let sharedFolder = pane.currentDirectory
        // An agent other than Claude Code keeps no transcript Solanum reads: its summary is the end of its screen.
        let screenSummary = pane.agent.map { $0.kind != .claude } == true ? lastLines(of: pane) : nil
        // The project's checks, run in its folder before the report goes (ProjectChecks), and its tokens so far.
        let checks = w.worktree == nil ? nil : p.checks.isEmpty ? nil : (command: p.checks, project: p.name, env: p.env, queue: p.checkQueue)
        let counter = w.usage
        // A thread of its own: checks can take minutes, waiting their turn behind another worker's.
        Thread.detachNewThread {
            var f = ProjectReports.Facts(name: w.name, worked: worked)
            if let wt = w.worktree {
                f.branch = wt.branch
                ProjectReports.parseFacts(sh(ProjectReports.factsScript(base: wt.base), in: wt.folder, timeout: 15).out, into: &f)
                if let lf = leadFolder {
                    let m = ProjectReports.parseMergeCheck(sh(ProjectReports.mergeCheckScript(branch: wt.branch), in: lf, timeout: 20).out)
                    (f.into, f.merge) = (m.into.isEmpty ? nil : m.into, m.merge)
                }
            } else if let dir = sharedFolder {
                f.shared = true
                f.shortstat = sh("git diff --shortstat HEAD 2>/dev/null", in: dir, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let s = screenSummary { f.summary = s }
            if screenSummary == nil, let id = session, let path = ClaudeSessions.transcript(id), let data = ClaudeTranscript.tail(of: path, bytes: 16 << 20) {
                let last = ClaudeTranscript.lastExchange(data)
                // A turn that only answered one of Solanum's own notices ("[Solanum] tab-2 finished…") with words, doing
                // nothing: no report (the Lead had the last one; this would repeat it).
                if then == nil, last.prompt?.hasPrefix("[Solanum]") == true, !ClaudeTranscript.lastTurnActed(data) { return }
                if let u = ClaudeTranscript.usage(data) { (f.outputTokens, f.context) = (u.output, u.context) }
                f.rampUp = ClaudeTranscript.rampUp(data)
                f.summary = last.reply
            }
            if let id = session {
                let c = count(counter, transcript: id)
                if c.offset > 0 { f.tokens = c.sum }
            }
            if let c = checks, let state = runChecks(w, command: c.command, project: c.project, env: c.env, queue: c.queue) {
                f.checks = ProjectChecks.reportLine(state, command: c.command)
            }
            let text = ProjectReports.text(f)
            DispatchQueue.main.async {
                if f.branch != nil { w.lastMerge = f.merge }
                if w.reports { p.pending.append(text) }
                then?(text)
                deliverSoon()
            }
        }
    }

    private static var deliveryTimer: Timer?

    /// Tries to paste the reports in a few seconds (others finishing about now go with them), and every few seconds
    /// after while any are waiting.
    static func deliverSoon() {
        guard deliveryTimer == nil else { return }
        deliveryTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { t in
            let projects = projectsWaiting()
            projects.forEach(deliver)
            if projectsWaiting().isEmpty {
                t.invalidate()
                deliveryTimer = nil
            }
        }
    }

    static func projectsWaiting() -> [ProjectInfo] {
        var seen = Set<ObjectIdentifier>()
        return ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs).compactMap { $0.group?.project }
            .filter { !$0.pending.isEmpty && seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// Pastes a project's waiting reports into its Lead and sends them, if it's ready for them.
    static func deliver(_ p: ProjectInfo) {
        guard !p.pending.isEmpty, let lead = allPanes.first(where: { $0.paneID == p.leadPane }), !lead.exited else { return }
        lead.updateAgent()
        // A turn too short to be seen working (a quick "noted" to the last batch: its spinner gone before the
        // once-a-second look) never reports its end, and everything after it waited for the Lead's next long turn. So
        // after a paste: nothing typed since, the Enter taken, and Claude Code idle and quiet for a few seconds (it
        // animates the whole time it's working) count as that turn over.
        // The same for a Lead restored after a restart, idle from the start, so never seen to stop: nothing typed since.
        if p.leadStoppedAt == nil, case let d = p.deliveredAt ?? .distantPast, lead.lastKeyAt <= d, lead.lastOutputAt > d.addingTimeInterval(0.4),
           lead.agent?.status == .done, Date().timeIntervalSince(lead.lastOutputAt) >= 4 {
            p.leadStoppedAt = lead.lastOutputAt
        }
        let ok = lead.pty?.hasForegroundJob == true && ProjectReports.canDeliver(
            leadDone: lead.agent?.status == .done, bracketed: lead.terminal.bracketedPaste,
            quietFor: Date().timeIntervalSince(lead.lastOutputAt), lastKey: lead.lastKeyAt, stoppedAt: p.leadStoppedAt, aside: lead.sidePanelUp)
        guard ok else { return }
        let text = ProjectReports.message(p.pending)
        p.pending = []
        // It's working on them now: the next batch waits for this turn to end.
        p.leadStoppedAt = nil
        p.deliveredAt = Date()
        lead.sendPaste(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak lead] in lead?.send("\r") }
    }

    // MARK: The chat's cards

    /// propose_plan: checked as start_workers would check it; the chat shows it as a card.
    static func proposePlan(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let tab = pane.tab, let column = tab.owner as? TabColumn else { return ProjectTools.reply("This tab can't start workers.", error: true) }
            if tab.worker != nil { return ProjectTools.reply("You're a worker: only the project's Lead starts workers.", error: true) }
            let existing = tab.group.map { g in column.tabs(in: g).compactMap { $0.worker?.name } } ?? []
            let running = tab.group.map { g in column.tabs(in: g).filter { $0.worker != nil }.count } ?? 0
            if case .failure(let e) = ProjectTools.validate(req.args["workers"] as? [[String: Any]] ?? [], existing: existing, room: ProjectTools.maxWorkers - running) {
                return ProjectTools.reply(e.message, error: true)
            }
            // Its warm, checks and budget go with the workers when they start (the card's Start passes the workers only).
            var settings: [String: Any] = [:]
            for k in ProjectSettings.keys { if let v = req.args[k] { settings[k] = v } }
            planSettings[pane.paneID] = settings.isEmpty ? nil : settings
            let chat = pane.chatShown ? "as a card in the chat with Start, Keep it all here and Edit buttons" : "in their terminal (in Solanum's chat view it's a card with buttons)"
            return ProjectTools.reply("The plan is in front of the user, \(chat). Stop here and wait for their answer. If they start it from the card, Solanum starts the workers and tells you in a \"[Solanum]\" message; if they answer in words, act on that.")
        }
    }

    /// The last plan's warm, checks and budget_tokens, by the Lead's pane, for start_workers.
    static var planSettings: [String: [String: Any]] = [:]

    /// A call to one of the tools, made for `pane` (from its chat's buttons rather than its Claude Code), off the main
    /// thread; `done` gets its answer on the main thread.
    static func call(_ tool: String, _ args: [String: Any], for pane: TerminalView, done: @escaping (String, Bool) -> Void) {
        guard let req = ProjectTools.Request(ProjectTools.request(tool: tool, args: args, pane: pane.paneID, ancestors: []).dropLast()) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let reply = ProjectTools.parseReply(handle(req)) ?? ("Solanum couldn't do that.", true)
            DispatchQueue.main.async { done(reply.text, reply.error) }
        }
    }

    /// Tells the Lead (Claude Code in `pane`) what the user did with a card: typed in now if it can take it, else
    /// with the next reports.
    static func tell(_ pane: TerminalView, _ text: String) {
        if pane.chat?.send(text) == true { return }
        if let p = pane.tab?.group?.project {
            p.pending.append(text)
            deliverSoon()
        }
    }

    /// The workers still in `pane`'s project (a Lead's), by name.
    static func workerNames(of pane: TerminalView) -> Set<String> {
        guard let tab = pane.tab, let column = tab.owner as? TabColumn, let g = tab.group, g.project != nil else { return [] }
        return Set(column.tabs(in: g).compactMap { $0.worker?.name })
    }

    static func worker(named name: String, of pane: TerminalView) -> WorkerInfo? {
        guard let tab = pane.tab, let column = tab.owner as? TabColumn, let g = tab.group else { return nil }
        return column.tabs(in: g).compactMap(\.worker).first { $0.name == name }
    }

    // MARK: Claims

    /// The settings file sharing workers' Claude Code starts with: the hook that checks each edit against the claims.
    static func claimHookSettings() -> String? {
        guard let exe = Bundle.main.executablePath else { return nil }
        let path = (tempFolder.hasSuffix("/") ? tempFolder : tempFolder + "/") + "solanum-claims-hook.json"
        do { try ProjectClaims.hookSettings(executable: exe).write(toFile: path, atomically: true, encoding: .utf8) } catch { return nil }
        return path
    }

    /// `path` (absolute, or relative to `cwd`) relative to `root`, symlinks resolved; nil when it's outside.
    static func relative(_ path: String, cwd: String?, root: String) -> String? {
        let abs = resolved(path, cwd: cwd ?? root)
        let r = (root as NSString).resolvingSymlinksInPath
        if abs == r { return "" }
        return abs.hasPrefix(r + "/") ? String(abs.dropFirst(r.count + 1)) : nil
    }

    /// `path` (absolute, or relative to `cwd`), symlinks in its folder resolved.
    private static func resolved(_ path: String, cwd: String?) -> String {
        var abs = path.hasPrefix("/") ? path : ((cwd ?? "/") as NSString).appendingPathComponent(path)
        abs = (abs as NSString).standardizingPath
        // The file may not exist yet (a Write): its folder's resolved instead.
        let dir = ((abs as NSString).deletingLastPathComponent as NSString).resolvingSymlinksInPath
        return (dir as NSString).appendingPathComponent((abs as NSString).lastPathComponent)
    }

    /// The checkout `folder` is in: the nearest folder up from it with a .git (a worktree's is a file); `folder` in none.
    private static func checkoutTop(of folder: String) -> String {
        var dir = folder
        while dir != "/", !dir.isEmpty {
            if FileManager.default.fileExists(atPath: dir + "/.git") { return dir }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return folder
    }

    /// From the hook in a worker's Claude Code, before an edit: allowed, or why not (as an error). For one sharing the
    /// Lead's folder, or in a folder that was there already; anyone else (not a worker, or one with a worktree made for it)
    /// is allowed.
    static func checkClaim(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req), let tab = pane.tab, let w = tab.worker, w.worktree == nil || w.keepsFolder,
                  let column = tab.owner as? TabColumn, let g = tab.group, let p = g.project,
                  let file = req.args["file"] as? String else { return ProjectTools.reply("allow") }
            if let wt = w.worktree {
                func root(_ f: String) -> String { (f as NSString).resolvingSymlinksInPath }
                let others = column.tabs(in: g).compactMap { t in t.worker.flatMap { o in o === w ? nil : o.worktree.map { (name: o.name, folder: root($0.folder)) } } }
                switch ProjectFolders.decide(path: resolved(file, cwd: req.args["cwd"] as? String ?? wt.folder), own: root(wt.folder),
                                             lead: root(checkoutTop(of: p.folder)), others: others) {
                case .allow: return ProjectTools.reply("allow")
                case .deny(let why): return ProjectTools.reply(why, error: true)
                }
            }
            var claims: [String: [String]] = [:]
            for t in column.tabs(in: g) { if let o = t.worker, !o.claims.isEmpty { claims[o.name] = o.claims } }
            let rel = relative(file, cwd: req.args["cwd"] as? String, root: p.folder)
            switch ProjectClaims.decide(path: rel, worker: w.name, claims: claims) {
            case .allow: return ProjectTools.reply("allow")
            case .deny(let why): return ProjectTools.reply(why, error: true)
            }
        }
    }

    /// claim_files, from a sharing worker: more files of its own, if no other worker has them.
    static func claimFiles(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let tab = pane.tab, let w = tab.worker, let column = tab.owner as? TabColumn, let g = tab.group, let p = g.project else {
                return ProjectTools.reply("Only a worker can claim files.", error: true)
            }
            if let wt = w.worktree {
                return ProjectTools.reply("You work in a worktree of your own (\(wt.folder)), so every file there is yours already.")
            }
            // Relative to where the worker is, as it sees them; kept relative to the project's folder.
            let here = pane.currentDirectory ?? p.folder
            let wanted = (req.args["files"] as? [String] ?? []).compactMap { f -> String? in
                let n = ProjectClaims.normalize(f)
                guard !n.isEmpty else { return nil }
                if ProjectClaims.isGlob(n) {
                    let base = relative(here, cwd: nil, root: p.folder) ?? ""
                    return base.isEmpty ? n : base + "/" + n
                }
                return relative(f, cwd: here, root: p.folder)
            }
            guard !wanted.isEmpty else { return ProjectTools.reply("Name files inside the project's folder, \(p.folder).", error: true) }
            var others: [String: [String]] = [:]
            for t in column.tabs(in: g) { if let o = t.worker, o !== w, !o.claims.isEmpty { others[o.name] = o.claims } }
            let clashes = ProjectClaims.clashes([(w.name, wanted)], existing: others)
            if !clashes.isEmpty { return ProjectTools.reply("Not claimed: " + clashes.joined(separator: "; ") + ". Leave those and say in your summary what they need.", error: true) }
            w.claims += wanted.filter { !w.claims.contains($0) }
            return ProjectTools.reply("Yours now: " + w.claims.joined(separator: ", ") + ".")
        }
    }

    /// `Solanum --claim-check`: the hook, run by Claude Code before an edit in a sharing worker, with the tool call on
    /// stdin. Asks the app; exit 2 with the reason on stderr refuses the edit (Claude Code tells Claude why). Anything
    /// going wrong lets the edit through: the hook must never stop work on its own account.
    static func runClaimHook() -> Int32 {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let call = ProjectClaims.hookInput(input) else { return 0 }
        let env = ProcessInfo.processInfo.environment
        let ancestors = ProjectRelay.ancestors()
        let paths = (env["SOLANUM_SOCKET"].map { [$0] } ?? []) + ancestors.map(socketPath(for:))
        guard let path = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) else { return 0 }
        var args: [String: Any] = ["file": call.file]
        if let cwd = call.cwd { args["cwd"] = cwd }
        let request = ProjectTools.request(tool: "check_claim", args: args, pane: env["SOLANUM_PANE_ID"], ancestors: ancestors)
        guard let data = ProjectRelay.send(request, to: path), let reply = ProjectTools.parseReply(data), reply.error else { return 0 }
        FileHandle.standardError.write(Data((reply.text + "\n").utf8))
        return 2
    }

    /// `Solanum --open-questions`: the hook, run by Claude Code each time you send it a message, with the transcript's path
    /// and the message on stdin. Prints what's still open in the chat's "Needs you", for Claude; nothing outside Solanum, or
    /// with nothing open. It never stops the message: anything going wrong, it says nothing.
    static func runQuestionsHook() -> Int32 {
        // (Not a project's worker: its questions are its Lead's to take.)
        guard ProcessInfo.processInfo.environment["SOLANUM_PANE_ID"] != nil, (ProcessInfo.processInfo.environment["SOLANUM_WORKER"] ?? "").isEmpty,
              let given = QuestionsHook.input(FileHandle.standardInput.readDataToEndOfFile()),
              let data = ClaudeTranscript.tail(of: given.transcript, bytes: 16 << 20) else { return 0 }
        let closed = ChatQuestions.Closed.read(in: Config.shared.dir)
        let session = ((given.transcript as NSString).lastPathComponent as NSString).deletingPathExtension
        guard let note = QuestionsHook.note(transcript: data, prompt: given.prompt, since: closed.since, dismissed: Set(closed.chats[session] ?? [])) else { return 0 }
        print(QuestionsHook.output(note))
        return 0
    }

    /// The settings a Lead's Claude Code starts with: the hook telling it what's open in "Needs you" (questionsHookFile).
    static func questionsHookSettings() -> String? {
        questionsHookFile().map { " --settings " + shellQuote($0) }
    }

    /// The settings file with the hook, for a Lead's --settings and (QuestionsHook.settingsVariable) `claude` typed in a
    /// tab: while Settings › Claude Code › "Remind Claude of open questions" is on, and the user's own Claude Code settings
    /// don't have it already (an earlier Solanum put it there). Written once a launch, in Solanum's temporary folder.
    static func questionsHookFile() -> String? {
        guard Config.shared.remindOpenQuestions, !ClaudeSettings.hasQuestionsHook else { return nil }
        if let written = questionsHookWritten, FileManager.default.fileExists(atPath: written) { return written }
        guard let exe = Bundle.main.executablePath else { return nil }
        // A snapshot run's (a test's) its own, never the file the user's tabs read.
        let name = Headless.active ? "solanum-questions-hook-\(getpid()).json" : "solanum-questions-hook.json"
        let path = (tempFolder.hasSuffix("/") ? tempFolder : tempFolder + "/") + name
        let settings: [String: Any] = ["hooks": ["UserPromptSubmit": [QuestionsHook.entry(QuestionsHook.command(executable: exe))]]]
        guard let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted]), (try? data.write(to: URL(fileURLWithPath: path))) != nil else { return nil }
        questionsHookWritten = path
        return path
    }
    private static var questionsHookWritten: String?

    // MARK: The Lead's tools for its workers

    /// The caller's project and its worker named in the call (on the main thread).
    struct Found {
        let project: ProjectInfo
        let column: TabColumn
        let tab: TabSession
        let worker: WorkerInfo
        let leadFolder: String?
    }

    static func findWorker(_ req: ProjectTools.Request) -> Result<Found, ProjectTools.ProjectError> {
        onMain {
            guard let pane = caller(req) else { return .failure(.init(notInSolanumText)) }
            guard let tab = pane.tab, let column = tab.owner as? TabColumn, let g = tab.group, let p = g.project, pane.paneID == p.leadPane else {
                return .failure(.init("Only a project's Lead can do that, and this tab isn't one."))
            }
            let name = (req.args["name"] as? String).flatMap(ProjectTools.cleanName) ?? ""
            let workers = column.tabs(in: g).filter { $0.worker != nil }
            guard let w = workers.first(where: { $0.worker?.name == name }), let info = w.worker else {
                let names = workers.compactMap { $0.worker?.name }
                return .failure(.init("There's no worker named \"\(name)\" in this project" + (names.isEmpty ? "." : "; its workers: " + names.joined(separator: ", ") + ".")))
            }
            return .success(Found(project: p, column: column, tab: w, worker: info, leadFolder: pane.currentDirectory))
        }
    }

    static func workerDiff(_ req: ProjectTools.Request) -> Data {
        let found: Found
        switch findWorker(req) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let f): found = f }
        let statOnly = req.args["stat_only"] as? Bool ?? false
        guard let wt = found.worker.worktree else {
            let claims = found.worker.claims
            guard !claims.isEmpty else {
                guard let dir = found.leadFolder else { return ProjectTools.reply("Couldn't tell where it works.", error: true) }
                let r = sh(statOnly ? "git diff --stat HEAD" : "git diff HEAD | head -c 120000", in: dir, timeout: 20)
                return ProjectTools.reply("\(found.worker.name) works in your folder with no files of its own, so this is everything uncommitted there, yours too:\n" + (r.out.isEmpty ? "(nothing)" : r.out))
            }
            // Its own files only (its claims, relative to the project's folder), against your last commit.
            let r = sh(ProjectReports.sharedDiffScript(claims: claims, statOnly: statOnly), in: found.project.folder, timeout: 20)
            let body = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            var text = "\(found.worker.name) works in your folder; its files (\(claims.joined(separator: ", "))) against your last commit:\n" + (body.isEmpty ? "(no changes)" : body)
            if r.out.utf8.count >= 120000 { text += "\n[cut at 120 KB: ask for stat_only]" }
            return ProjectTools.reply(text)
        }
        let r = sh(ProjectReports.diffScript(base: wt.base, statOnly: statOnly), in: wt.folder, timeout: 20)
        let body = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = "\(found.worker.name), branch \(wt.branch), since \(wt.base):\n" + (body.isEmpty ? "(no changes)" : body)
        if r.out.utf8.count >= 120000 { text += "\n[cut at 120 KB: ask for stat_only, or read the files in \(wt.folder)]" }
        return ProjectTools.reply(text)
    }

    static func mergeWorker(_ req: ProjectTools.Request) -> Data {
        let found: Found
        switch findWorker(req) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let f): found = f }
        let name = found.worker.name
        guard let wt = found.worker.worktree else {
            return ProjectTools.reply("\(name) works in your folder, so its changes are already in your checkout: there's no branch to merge.", error: true)
        }
        guard let lead = found.leadFolder else { return ProjectTools.reply("Couldn't tell where your checkout is.", error: true) }
        let working: Bool = onMain {
            let p = found.tab.focusedPane
            p.updateAgent()
            return p.pty?.hasForegroundJob == true && p.agent?.status == .working
        }
        if working { return ProjectTools.reply("\(name) is still working. Wait for its report.", error: true) }
        var f = ProjectReports.Facts(name: name)
        let facts = sh(ProjectReports.factsScript(base: wt.base), in: wt.folder, timeout: 45)
        guard facts.ok else {
            return ProjectTools.reply("Couldn't read \(name)'s branch in \(wt.folder): git failed or took too long (the Mac may be busy). Nothing was merged; try again.", error: true)
        }
        ProjectReports.parseFacts(facts.out, into: &f)
        // In a folder that was there before it, some may be the user's, which it was told to leave: said, not refused.
        if f.uncommitted > 0, !found.worker.keepsFolder {
            return ProjectTools.reply("\(name) has \(ProjectTools.plural(f.uncommitted, "file")) with uncommitted changes in \(wt.folder). Ask it to commit them (tell_worker), or commit them there yourself, then merge.", error: true)
        }
        if f.commits == 0 { return ProjectTools.reply("\(name)'s branch \(wt.branch) has no commits to merge.", error: true) }
        // Its checks (ProjectChecks), on the commit it's at now.
        let force = req.args["force"] as? Bool ?? false
        var forced = ""
        let (checksCommand, checkState) = onMain { (found.project.checks, found.worker.check) }
        if !checksCommand.isEmpty {
            let head = sh("git rev-parse --short HEAD", in: wt.folder, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
            if let gate = ProjectChecks.gate(checkState, head: head) {
                let r = ProjectChecks.refusal(gate, name: name, head: head, state: checkState, command: checksCommand, force: force)
                if r.recheck { onMain { recheck(found.worker, project: found.project) } }
                if !force { return ProjectTools.reply(r.why, error: true) }
                forced = r.why
            }
        }
        // What's merged is the branch, without what's uncommitted there.
        if f.uncommitted > 0 { f.shortstat = sh("git diff --shortstat \(shellQuote(wt.base)) \(shellQuote(wt.branch))", in: wt.folder, timeout: 15).out.trimmingCharacters(in: .whitespacesAndNewlines) }
        let check = ProjectReports.parseMergeCheck(sh(ProjectReports.mergeCheckScript(branch: wt.branch), in: lead, timeout: 20).out)
        if case .uncommitted(let files) = check.merge {
            return ProjectTools.reply("\(wt.branch) changes files you have uncommitted changes in: \(files.joined(separator: ", ")). git won't merge over them: commit them (or set them aside with git stash) first, then merge again. Nothing was changed.", error: true)
        }
        if case .conflicts(let files) = check.merge {
            return ProjectTools.reply("\(wt.branch) would conflict with your checkout in: \(files.joined(separator: ", ")). Merge it yourself (git merge \(wt.branch)) and resolve them; then discard_worker \(name) to clean up.", error: true)
        }
        let merged = sh(ProjectReports.mergeScript(branch: wt.branch), in: lead, timeout: 60)
        guard merged.ok else {
            let why = ProjectReports.gitError(merged.err)
            return ProjectTools.reply("Couldn't merge \(wt.branch) (nothing was changed): \(why.isEmpty ? "git failed" : why)", error: true)
        }
        var text = "Merged \(wt.branch) (\(ProjectTools.plural(f.commits, "commit")); \(f.shortstat)) into your checkout\(check.into.isEmpty ? "" : ", on \(check.into)"), now at \(merged.out.trimmingCharacters(in: .whitespacesAndNewlines))." + forced
        if f.uncommitted > 0 { text += " \(ProjectTools.plural(f.uncommitted, "file")) with uncommitted changes in \(wt.folder) \(f.uncommitted == 1 ? "isn't" : "aren't") in it: see whether any of that is \(name)'s work (git status there)." }
        if found.worker.joined {
            text += " \(name) joined on its own, so it keeps its tab, folder and branch" + ((req.args["keep"] as? Bool ?? false) ? "; it's still in the project." : "; it's no longer in the project.")
            if !(req.args["keep"] as? Bool ?? false) { onMain { if let g = found.tab.group { release(found.tab, from: g, in: found.column) } } }
        } else if req.args["keep"] as? Bool ?? false {
            text += " \(name) keeps its tab and worktree; its branch now matches what you merged, so give it more with tell_worker."
        } else {
            text += " " + cleanUp(found, branch: wt.branch, lead: lead, merged: true)
        }
        return ProjectTools.reply(text)
    }

    static func discardWorker(_ req: ProjectTools.Request) -> Data {
        let found: Found
        switch findWorker(req) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let f): found = f }
        // What it opened stays open: the Lead's told, and can close those.
        let left: String = onMain { ProjectTabs.leftOpen(found.tab.panes.flatMap { opened(by: $0) }.map(closeName)) }
        if found.worker.joined {
            // It came on its own: let go, its tab, folder and branch left as they are.
            let close = req.args["close"] as? Bool ?? false
            return onMain {
                guard let g = found.tab.group else { return ProjectTools.reply("\(found.worker.name) isn't in the project any more.") }
                for pane in found.tab.panes { found.project.letGo[pane.paneID] = found.worker.name }
                release(found.tab, from: g, in: found.column)
                if close {
                    found.tab.terminateAll()
                    found.column.tabDidClose(found.tab)
                    AgentsRunning.shared.setNeedsRefresh()
                    return ProjectTools.reply("Closed \(found.worker.name)'s tab and ended its session. It joined on its own, so its folder and branch stay as they are." + left)
                }
                return ProjectTools.reply("Let \(found.worker.name) go: it joined on its own, so its tab, folder and branch stay as they are (nothing was thrown away). To end its session and close its tab too, close_tab \(found.worker.name)." + left)
            }
        }
        guard let wt = found.worker.worktree, let lead = found.leadFolder else {
            let name = found.worker.name, claims = found.worker.claims
            guard !claims.isEmpty else {
                closeWorker(found)
                return ProjectTools.reply("Closed \(name)'s tab. It worked in your folder with no files of its own, so whatever it changed there stays." + left)
            }
            // Its changes are mixed in with the Lead's: kept or put back only as asked.
            let changed = sh(ProjectReports.sharedChangedScript(claims: claims), in: found.project.folder, timeout: 20).out.split(separator: "\n").map(String.init)
            guard !changed.isEmpty else {
                closeWorker(found)
                return ProjectTools.reply("Closed \(name)'s tab. It worked in your folder and had changed none of its files." + left)
            }
            let list = changed.prefix(20).joined(separator: ", ") + (changed.count > 20 ? " and \(changed.count - 20) more" : "")
            guard let revert = req.args["revert"] as? Bool else {
                return ProjectTools.reply("\(name) works in your folder and has changed \(ProjectTools.plural(changed.count, "file")) of its own: \(list). Say what to do with them: discard_worker again with revert: true puts them back as your last commit has them (its new files removed), or revert: false keeps its changes there. Nothing was done yet.", error: true)
            }
            closeWorker(found)
            guard revert else { return ProjectTools.reply("Closed \(name)'s tab. Its changes stay in your folder: \(list)." + left) }
            let differ = sh(ProjectReports.revertScript(claims: claims), in: found.project.folder, timeout: 30).out.split(separator: "\n").map(String.init)
            return ProjectTools.reply("Closed \(name)'s tab and put its files back as your last commit has them: \(list)." + (differ.isEmpty ? "" : " These still differ: " + differ.joined(separator: ", ") + ".") + left)
        }
        return ProjectTools.reply(cleanUp(found, branch: wt.branch, lead: lead, merged: false) + left)
    }

    /// Closes a worker's tab and removes its worktree and branch; what was done, for the Lead.
    static func cleanUp(_ found: Found, branch: String, lead: String, merged: Bool) -> String {
        closeWorker(found)
        if found.worker.keepsFolder, let wt = found.worker.worktree {
            return "Closed \(found.worker.name)'s tab. Its folder, \(wt.folder), and its branch, \(wt.branch), were there before it, so they stay as they are\(merged ? "" : ", its changes too")."
        }
        let r = sh(ProjectReports.discardScript(branch: branch), in: lead, timeout: 60)
        let last = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard r.ok else {
            return "Closed \(found.worker.name)'s tab, but its worktree couldn't be removed: \(r.err.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        if merged { return "Closed \(found.worker.name)'s tab and removed its worktree and branch." }
        return "Closed \(found.worker.name)'s tab and removed its worktree and branch \(branch)" + (last.isEmpty ? "." : " (it was at \(last); git branch \(branch) \(last) brings it back).")
    }

    static func closeWorker(_ found: Found) {
        onMain {
            found.tab.terminateAll()
            found.column.tabDidClose(found.tab)
            AgentsRunning.shared.setNeedsRefresh()
        }
    }

    /// answer_worker: what a worker's asking on its screen, answered: its option picked (its number pressed, or the arrow
    /// keys to it and Return), or the Lead's own words typed where the question takes them.
    static func answerWorker(_ req: ProjectTools.Request) -> Data {
        let found: Found
        switch findWorker(req) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let f): found = f }
        let answer = (req.args["answer"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else { return ProjectTools.reply("Say the answer: an option's number or words, or your own.", error: true) }
        return onMain {
            let p = found.tab.focusedPane
            p.updateAgent()
            let name = found.worker.name
            guard !p.exited, p.pty?.hasForegroundJob == true, p.agent != nil else {
                return ProjectTools.reply("Claude Code isn't running in \(name)'s tab any more.", error: true)
            }
            guard p.agent?.status == .waiting, let q = ChatLog.agentQuestion((0..<p.terminal.rows).map { p.terminal.screen[$0].text() }, kind: p.agent?.kind) else {
                return ProjectTools.reply("\(name) isn't asking anything on its screen now (it may have been answered already). tell_worker sends it a message.", error: true)
            }
            let options = q.options.map { ($0.key, $0.label) }
            guard let picked = ProjectTools.pick(answer, from: options) else {
                let list = q.options.enumerated().map { "\($0.offset + 1). \($0.element.label)" }.joined(separator: "; ")
                return ProjectTools.reply("\"\(answer)\" matches none of \(name)'s options, and none takes your own words: \(list).", error: true)
            }
            let key = q.options[picked.index].key
            press(key, in: p)
            if let words = picked.typeIn {
                // The option that takes your own words opens a line for them: they go in once it's up.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak p] in
                    guard let p else { return }
                    if p.terminal.bracketedPaste { p.sendPaste(words) } else { p.send(words) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak p] in p?.send("\r") }
                }
            }
            found.worker.askedAbout = nil
            let what = picked.typeIn.map { "\"\(q.options[picked.index].label)\", with your words: \($0)" } ?? "\"\(q.options[picked.index].label)\""
            return ProjectTools.reply("Answered \(name)'s question: \(what). It carries on; its report comes when it finishes its turn.")
        }
    }

    /// An option of a question on `pane`'s screen pressed: its number, or the arrow keys to it ("nav:from:to") and Return.
    private static func press(_ key: String, in pane: TerminalView) {
        let parts = key.split(separator: ":")
        guard parts.count == 3, parts[0] == "nav", let from = Int(parts[1]), let to = Int(parts[2]) else { return pane.send(key) }
        pane.send(String(repeating: to > from ? "\u{1b}[B" : "\u{1b}[A", count: abs(to - from)))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak pane] in pane?.send("\r") }
    }

    static func tellWorker(_ req: ProjectTools.Request) -> Data {
        let message = (req.args["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // A worker telling another in its project (the Lead gets a copy).
        let fromWorker: Data? = onMain {
            guard let pane = caller(req), let tab = pane.tab, let me = tab.worker, let column = tab.owner as? TabColumn, let g = tab.group, let p = g.project else { return nil }
            guard !message.isEmpty else { return ProjectTools.reply("Say what to tell it.", error: true) }
            let name = (req.args["name"] as? String).flatMap(ProjectTools.cleanName) ?? ""
            let others = column.tabs(in: g).filter { $0.worker != nil && $0 !== tab }
            guard let t = others.first(where: { $0.worker?.name == name }), let w = t.worker else {
                if name == me.name { return ProjectTools.reply("That's you.", error: true) }
                let names = others.compactMap { $0.worker?.name }
                return ProjectTools.reply("There's no other worker named \"\(name)\" in this project" + (names.isEmpty ? "." : "; the others: " + names.joined(separator: ", ") + ".") + " tell_lead reaches the Lead.", error: true)
            }
            let target = t.focusedPane
            let waiting = waiters[target.paneID] != nil
            if let why = send(withNotes("[From \(me.name), another worker in the project] " + message, for: w), to: target) {
                return ProjectTools.reply("Couldn't tell \(name): \(why)", error: true)
            }
            p.pending.append("[Solanum] \"\(me.name)\" told \"\(name)\": \(message)")
            deliverSoon()
            target.updateAgent()
            return ProjectTools.reply("Sent to \(name)" + (waiting ? ", which was waiting for messages and has it now" : target.agent?.status == .working ? "; it reads it when it can" : "") + ". The Lead gets a copy.")
        }
        if let fromWorker { return fromWorker }
        let found: Found
        switch findWorker(req) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let f): found = f }
        let interrupt = req.args["interrupt"] as? Bool ?? false
        guard !message.isEmpty || interrupt else { return ProjectTools.reply("Say what to tell it.", error: true) }
        // Stopped first, when asked: Esc until it's stayed stopped (AgentStop), then the message.
        var stopped = false
        if interrupt {
            switch stop(found.worker, found.tab.focusedPane, silently: message.isEmpty) {
            case .failure(let e): return ProjectTools.reply(e.message, error: true)
            case .success(let was): stopped = was
            }
            if message.isEmpty {
                return ProjectTools.reply(stopped ? "Interrupted \(found.worker.name): it's stopped and waits for you (tell_worker). Anything it runs in the background goes on."
                                          : "\(found.worker.name) wasn't working; it waits for you.")
            }
        }
        return onMain {
            let p = found.tab.focusedPane
            let name = found.worker.name
            // Waiting for messages (wait_for): it gets it there.
            if waiters[p.paneID] != nil {
                waiters[p.paneID, default: []].append(withNotes("[From the Lead] " + message, for: found.worker))
                return ProjectTools.reply("Sent to \(name), which was waiting for messages (wait_for) and has it now.")
            }
            p.updateAgent()
            guard !p.exited, p.pty?.hasForegroundJob == true, let a = p.agent else {
                return ProjectTools.reply("Claude Code isn't running in \(name)'s tab any more.", error: true)
            }
            if a.status == .waiting {
                return ProjectTools.reply("\(name) is waiting on a question in its tab (a permission or a choice): answer it with answer_worker; a message now would be taken as the answer.", error: true)
            }
            guard p.terminal.bracketedPaste else { return ProjectTools.reply("\(name)'s Claude Code isn't ready for a message yet.", error: true) }
            p.sendPaste(withNotes("[From the Lead] " + message, for: found.worker))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak p] in p?.send("\r") }
            return ProjectTools.reply(stopped ? "Interrupted \(name), and gave it your message." : a.status == .working ? "Sent; \(name) is working and will read it when it can." : "Sent to \(name).")
        }
    }

    /// Stops what a worker's doing, keeping all it has: Esc, pressed again while it goes on with what was in its queue. Off
    /// the main thread. Whether it was working; `silently`: no report of the turn it's cut short (the Lead did it).
    private static func stop(_ w: WorkerInfo, _ pane: TerminalView, silently: Bool) -> Result<Bool, ProjectTools.ProjectError> {
        var pressed = 0, at = Date.distantPast
        while true {
            let step: AgentStop.Step? = onMain {
                pane.updateAgent()
                guard !pane.exited, pane.pty?.hasForegroundJob == true, let a = pane.agent else { return nil }
                let s = AgentStop.step(working: a.status == .working || a.status == .waiting, pressed: pressed, sincePress: Date().timeIntervalSince(at))
                if s == .press {
                    if pressed == 0, silently { w.stoppedByLead = Date() }
                    pane.send("\u{1b}")
                }
                return s
            }
            switch step {
            case nil: return .failure(.init("Claude Code isn't running in \(w.name)'s tab any more."))
            case .stopped?: return .success(pressed > 0)
            case .gaveUp?: return .failure(.init("\(w.name) is still working after \(pressed) tries to stop it; nothing was sent. Look at its tab (read_tab), or ask the user to."))
            case .press?:
                pressed += 1
                at = Date()
            case .wait?: break
            }
            usleep(100_000)
        }
    }

    /// Makes `lead` a project's Lead (once): in its own group if it has one, else in a new purple group named for its folder.
    @discardableResult
    static func promote(_ lead: TabSession, pane: String, in column: TabColumn, folder: String) -> ProjectInfo {
        if let p = lead.group?.project { return p }
        let name = (folder as NSString).lastPathComponent.isEmpty ? "Project" : (folder as NSString).lastPathComponent
        if let g = lead.group {
            let p = ProjectInfo(lead: lead, leadPane: pane, name: g.name.isEmpty ? name : g.name, folder: folder, ownsGroup: false)
            g.project = p
            return p
        }
        let used = Set(column.groups.map(\.color))
        let g = used.contains(.purple) ? column.makeGroup() : TabGroup(color: .purple)
        g.name = name
        let p = ProjectInfo(lead: lead, leadPane: pane, name: name, folder: folder, ownsGroup: true)
        g.project = p
        lead.group = g
        column.refreshTabBar()
        return p
    }

    /// A project's tab closed. With its last worker gone the Lead stays one; without its Lead, and no workers left, the
    /// project ends (its group too, if made for it).
    static func workerClosed(_ tab: TabSession, in column: TabColumn) {
        defer { DispatchQueue.main.async { NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil) } }
        guard let g = tab.group, let p = g.project else { return }
        if let w = tab.worker {
            // Its tokens still count against the project's budget.
            p.pastUsage = p.pastUsage + w.usage.sum
            w.usage = ProjectUsage.Counter()
            removeForkCopies(w)
            for x in tab.panes { p.letGo[x.paneID] = w.name }
            // Its collisions went with it, and any word of them not yet delivered.
            p.collisions.removeAll { $0.a == w.name || $0.b == w.name }
            p.pending.removeAll { ProjectCollisions.isAbout($0, worker: w.name) }
        }
        // The Lead may be in the other column: a picture or page it opened, shown in split view, keeps its group there.
        if let lead = p.lead, lead !== tab, (lead.owner as? TabColumn)?.tabs.contains(lead) == true { return }
        guard !column.tabs(in: g).contains(where: { $0 !== tab && $0.worker != nil }) else { return }
        dissolve(g, in: column, except: tab)
    }

    // MARK: Status

    /// What a pane's agent is doing, in words for Claude.
    static func state(_ p: TerminalView) -> String {
        if p.exited { return "its tab's shell has ended" }
        if p.pendingCommand != nil || !p.hasStarted { return "starting" }
        p.updateAgent()
        guard let a = p.agent, p.pty?.hasForegroundJob == true else { return "not running: Claude Code ended in its tab" }
        switch a.status {
        case .working: return "working"
        case .waiting: return "waiting for an answer in its tab (a permission or a question)"
        case .done: return "done: finished its turn"
        case .failed: return "stopped with an error"
        }
    }

    /// project_status: who's in the caller's project and how each is doing, with each worktree's commits (read here).
    static func projectStatus(_ req: ProjectTools.Request) -> Data {
        typealias Row = (name: String, state: String, started: Date, worktree: ProjectTools.Worktree?, session: String?, usage: ProjectUsage.Tokens?, check: ProjectChecks.State?)
        typealias Extra = (usage: ProjectUsage.Tokens, settings: String, collisions: [ProjectCollisions.Collision], notes: Int)
        let gathered: Result<(header: String, rows: [Row], lead: String?, extra: Extra?), ProjectTools.ProjectError> = onMain {
            guard let pane = caller(req) else { return .failure(.init(notInSolanumText)) }
            guard let tab = pane.tab, let column = tab.owner as? TabColumn, let g = tab.group, let p = g.project else {
                return .success(("This tab isn't in a project yet: it becomes one when you start workers (start_workers).", [], nil, nil))
            }
            var header = "Project \"\(p.name)\"" + (tab === p.lead ? " (you're its Lead)" : tab.worker.map { " (you're its worker \"\($0.name)\")" } ?? "") + ":"
            // Reports not pasted in yet come with it, and so aren't pasted later.
            if tab === p.lead, !p.pending.isEmpty {
                header = ProjectReports.message(p.pending) + "\n\n" + header
                p.pending = []
            }
            if let lead = allPanes.first(where: { $0.paneID == p.leadPane }), let id = session(of: lead) { p.leadSession = id }
            let rows: [Row] = column.tabs(in: g).compactMap { w in
                guard let info = w.worker else { return nil }
                if let id = session(of: w.focusedPane) { info.session = id }
                return (info.claims.isEmpty ? info.name : "\(info.name) (files: \(info.claims.joined(separator: ", ")))", state(w.focusedPane), info.started, info.worktree, info.session,
                        usage(of: info), info.check)
            }
            let settings = ProjectSettings.brief(project: p.name, checks: p.checks, budget: p.budgetTokens, used: usage(of: p).total, spent: p.budgetLevel == .spent)
            return .success((header, rows, p.leadSession, (usage(of: p), settings, p.collisions, p.notes.count)))
        }
        switch gathered {
        case .failure(let e): return ProjectTools.reply(e.message, error: true)
        case .success(let s):
            var lines = [s.header]
            if s.rows.isEmpty, s.header.hasPrefix("Project") { lines.append("No workers running.") }
            let now = Date()
            var written = 0, read = 0
            for r in s.rows {
                let mins = Int(now.timeIntervalSince(r.started) / 60)
                var line = "- \(r.name): \(r.state), started \(mins == 0 ? "under a minute" : "\(mins) min") ago"
                let t = transcript(r.session)
                // Tokens from the running count (all of the transcript), else from its end.
                let counted = r.usage.map { (output: $0.output, input: $0.read, context: t.usage?.context ?? 0) } ?? t.usage
                let progress = ProjectReports.progressLine(t.activity, usage: counted, now: now)
                if !progress.isEmpty { line += "; " + progress }
                if let c = r.check { line += "; " + ProjectChecks.brief(c) }
                written += counted?.output ?? 0
                read += counted?.input ?? 0
                if let wt = r.worktree {
                    line += "; branch \(wt.branch) in \(FilePaths.abbreviate(wt.folder, home: NSHomeDirectory()))"
                    if !FileManager.default.fileExists(atPath: wt.folder) {
                        line += ", whose folder is gone"
                    } else if let p = ProjectWorktrees.parseProgress(sh(ProjectWorktrees.progressScript(base: wt.base), in: wt.folder, timeout: 10).out) {
                        line += ": " + ProjectWorktrees.describeProgress(commits: p.commits, uncommitted: p.uncommitted, committedFiles: p.committedFiles)
                    }
                }
                lines.append(line)
            }
            if let x = s.extra {
                // Workers gone from the project still count.
                let past = x.usage.total - (written + read)
                if past > 0, x.usage.total > 0 { written = x.usage.output; read = x.usage.read }
                if !x.settings.isEmpty { lines.append(x.settings) }
                for c in x.collisions { lines.append("Both changed: " + ProjectCollisions.message(c).replacingOccurrences(of: "[Solanum] ", with: "")) }
                if x.notes > 0 { lines.append("The notes board has \(ProjectTools.plural(x.notes, "note")) (read_notes).") }
            }
            if !s.rows.isEmpty || (s.extra?.usage.total ?? 0) > 0 {
                let lead = transcript(s.lead).usage
                var total = "Tokens so far: workers \(ProjectReports.tokens(written)) written, \(ProjectReports.tokens(read)) read"
                if let lead {
                    total += "; the Lead \(ProjectReports.tokens(lead.output)) written, \(ProjectReports.tokens(lead.input)) read"
                    total += "; together \(ProjectReports.tokens(written + lead.output)) written, \(ProjectReports.tokens(read + lead.input)) read"
                }
                lines.append(total + ".")
            }
            return ProjectTools.reply(lines.joined(separator: "\n"))
        }
    }

    /// The Claude Code session running in a pane, if one is.
    static func session(of pane: TerminalView) -> String? {
        guard pane.remote == nil, pane.pty?.foregroundAgent == .claude else { return nil }
        return pane.pty?.foregroundPID.flatMap(ClaudeSessions.id(group:))
    }

    /// A session's activity and tokens, from its transcript (off the main thread).
    static func transcript(_ id: String?) -> (activity: ClaudeTranscript.Activity?, usage: (output: Int, input: Int, context: Int)?) {
        guard let id, let path = ClaudeSessions.transcript(id), let data = ClaudeTranscript.tail(of: path, bytes: 64 << 20) else { return (nil, nil) }
        return (ClaudeTranscript.activity(data), ClaudeTranscript.usage(data))
    }

    static func listAgents() -> String {
        var lines: [String] = []
        for tab in ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs) {
            for p in tab.panes {
                p.updateAgent()
                guard let a = p.agent, p.pty?.hasForegroundJob == true else { continue }
                let title = String((tab.customTitle ?? tab.title).drop { !$0.isLetter && !$0.isNumber })
                var role = ""
                if let proj = tab.group?.project { role = tab === proj.lead ? ", Lead of \"\(proj.name)\"" : tab.worker != nil ? ", worker in \"\(proj.name)\"" : "" }
                let dir = p.currentDirectory.map { FilePaths.abbreviate($0, home: NSHomeDirectory()) } ?? "?"
                lines.append("- \(title) (\(a.kind.name)\(role)): \(state(p)), in \(dir)")
            }
        }
        return lines.isEmpty ? "No agents are running in Solanum." : lines.joined(separator: "\n")
    }

    // MARK: Starting a project

    /// New Project Here: the tab becomes a project at once (its chip and the rail show it), with Claude Code in it as the
    /// Lead, told so. Claude Code already running there is used: as it is, when it has Solanum's tools; else restarted in
    /// place with --resume and its session's id (it keeps the conversation; --continue could pick up another tab's in
    /// the same folder), since a session only loads the tools it had when it started.
    /// A tab at a shell prompt starts Claude Code; only a tab busy with something else gets a new tab beside it.
    /// Solanum's MCP server is registered with Claude Code first, if it isn't.
    /// The New project sheet comes first (folder, name, a first message, the workers' settings); `setup` is what it chose.
    static func newProjectHere(_ controller: TerminalWindowController?, tab picked: TabSession? = nil, setup: ProjectSetup? = nil) {
        guard let controller, let tab = picked ?? controller.focused.activeTab, let column = tab.owner as? TabColumn else { return NSSound.beep() }
        let pane = tab.focusedPane
        guard pane.remote == nil else {
            ThemedAlertView.show("Projects", "Projects run Claude Code on this Mac; this tab is on an ssh host.", in: controller.window)
            return
        }
        if tab.group?.project != nil || tab.worker != nil { return NSSound.beep() }
        guard let setup else {
            return ProjectSheets.newProject(for: tab, in: controller.window) { [weak controller] s in newProjectHere(controller, tab: tab, setup: s) }
        }
        // The Lead's introduction, then the user's choices for its workers, then their first message, as each can go in.
        let introduce = { (lead: TerminalView, after: TimeInterval) in
            ProjectSetup.chosen[lead.paneID] = setup
            tellWhenReady(lead, ProjectTools.leadIntro + "\n\n" + setup.note, after: after)
            if !setup.firstMessage.isEmpty { tellWhenReady(lead, setup.firstMessage, after: after + 6) }
        }
        let go = {
            pane.updateAgent()
            let here = pane.currentDirectory ?? NSHomeDirectory()
            let folder = setup.folder
            let elsewhere = (folder as NSString).standardizingPath != (here as NSString).standardizingPath
            if !elsewhere, pane.pty?.foregroundAgent == .claude, pane.pty?.hasForegroundJob == true {
                makeProject(tab, pane: pane, column: column, folder: folder, name: setup.name)
                if pane.pty?.foregroundPID.map(sessionHasTools) == true {
                    introduce(pane, 0)
                } else {
                    // Restarted where it is, keeping its conversation, so it loads the tools.
                    restartForTools(pane, session: session(of: pane)) { introduce($0, $1) }
                }
            } else if !elsewhere, pane.hasStarted, !pane.exited, !pane.terminal.usingAlt, !pane.hasRunningJob {
                makeProject(tab, pane: pane, column: column, folder: folder, name: setup.name)
                pane.send("\u{15}claude\r")
                introduce(pane, 1)
            } else {
                // Busy with something else, or in another folder: Claude Code in a tab of its own beside it.
                let t = column.addTab(cwd: folder)
                t.focusedPane.pendingCommand = "claude" + (questionsHookSettings() ?? "")
                makeProject(t, pane: t.focusedPane, column: column, folder: folder, name: setup.name)
                introduce(t.focusedPane, 1)
            }
            pane.window?.makeFirstResponder(pane)
        }
        ClaudeMCP.status(ProjectTools.serverName) { status in
            if status == .registered { return go() }
            ClaudeMCP.register(ProjectTools.serverName) { outcome in
                switch outcome {
                case .ok, .skipped: go()
                case .failed(let why):
                    ThemedAlertView.show("Couldn't start a project", "Solanum's MCP server couldn't be registered with Claude Code: \(why)", in: controller.window)
                }
            }
        }
    }

    /// Restarts Claude Code in `pane` on the same conversation, to load Solanum's tools: once it's between turns (not
    /// mid-turn, nor stopped on a question, which /exit would answer), with whatever is typed in its box cleared first.
    static func restartForTools(_ pane: TerminalView, session: String?, introduce: ((TerminalView, TimeInterval) -> Void)? = nil) {
        let deadline = Date().addingTimeInterval(30 * 60)
        let restart = Timer(timeInterval: 1, repeats: true) { [weak pane] t in
            guard let pane, !pane.exited, Date() < deadline, pane.pty?.hasForegroundJob == true else { return t.invalidate() }
            pane.updateAgent()
            guard pane.agent?.status == .done || pane.agent?.status == .failed, Date().timeIntervalSince(pane.lastOutputAt) >= 1.5 else { return }
            t.invalidate()
            // Ctrl-U clears a line of the box at a time (and then joins it to the one above).
            pane.send(String(repeating: "\u{15}", count: 24))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak pane] in pane?.send("/exit") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak pane] in pane?.send("\r") }
            pane.pendingCommand = (session.flatMap { ClaudeSessions.isID($0) ? "claude --resume " + $0 : nil } ?? "claude --continue") + (questionsHookSettings() ?? "")
            pane.pendingCommandRuns = true
            if let introduce { introduce(pane, 2) } else { tellWhenReady(pane, ProjectTools.leadIntro, after: 2) }
        }
        RunLoop.main.add(restart, forMode: .common)
        restart.fire()
    }

    /// The tab made a project's Lead now, before it has workers: its chip, and the rail turned to it.
    /// "This tab is now a project · Undo" shows for a few seconds; Undo turns it back.
    /// `undoable`: the "This tab is now a project" card with Undo (not when a tab's linked from the tab menu or
    /// adopt_worker, which tell of it their own way).
    static func makeProject(_ tab: TabSession, pane: TerminalView, column: TabColumn, folder: String, name: String? = nil, undoable: Bool = true) {
        let p = promote(tab, pane: pane.paneID, in: column, folder: folder)
        if let name, !name.isEmpty, name != p.name {
            p.name = name
            if p.ownsGroup { tab.group?.name = name }
        }
        if undoable, let g = tab.group {
            ProjectSheets.promoted(g, in: column) { [weak column, weak g] in
                guard let column, let g, g.project === p else { return }
                dissolve(g, in: column)
            }
        }
        // Idle at its prompt already: messages for it (a worker joining, a question) can go in now, not only after
        // its first turn.
        pane.updateAgent()
        if pane.agent?.status == .done, p.leadStoppedAt == nil { p.leadStoppedAt = Date() }
        column.refreshTabBar()
        AgentsRunning.shared.setNeedsRefresh()
        NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil)
        if let wc = column.owner, wc.rootView.sidebarVisible { wc.rootView.sidebar.mode = .agents }
    }

    /// Whether the Claude Code session `pid` loaded Solanum's MCP server (a `Solanum --mcp solanum` among the processes
    /// it started).
    static func sessionHasTools(_ pid: pid_t) -> Bool {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var children: [pid_t: [pid_t]] = [:]
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        for p in pids.prefix(Int(max(count, 0))) where p > 0 {
            var info = proc_bsdinfo()
            guard proc_pidinfo(p, PROC_PIDTBSDINFO, 0, &info, size) == size else { continue }
            children[pid_t(info.pbi_ppid), default: []].append(p)
        }
        var stack = children[pid] ?? []
        var looked = 0
        while let c = stack.popLast(), looked < 200 {
            looked += 1
            let args = PTYProcess.arguments(of: c)
            if let i = args.firstIndex(of: "--mcp"), i + 1 < args.count, args[i + 1] == ProjectTools.serverName { return true }
            stack += children[c] ?? []
        }
        return false
    }

    /// Types `text` into Claude Code in `pane` and sends it, once it's running there and ready for input (waiting
    /// `after` seconds first, for one that's starting).
    static func tellWhenReady(_ pane: TerminalView, _ text: String, after: TimeInterval = 0) {
        let deadline = Date().addingTimeInterval(after + 60)
        DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak pane] in
            Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak pane] t in
                guard let pane, !pane.exited, Date() < deadline else { return t.invalidate() }
                pane.updateAgent()
                guard pane.pty?.foregroundAgent == .claude, pane.pty?.hasForegroundJob == true, AgentChats.readyForPaste(
                    bracketed: pane.terminal.bracketedPaste, status: pane.agent?.status, quietFor: Date().timeIntervalSince(pane.lastOutputAt)) else { return }
                t.invalidate()
                pane.sendPaste(text)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak pane] in pane?.send("\r") }
            }
        }
    }

    /// Stop Project: the workers' tabs closed (asking first if they're busy), and then the project ends;
    /// one without workers ends now.
    static func endProject(_ g: TabGroup, in column: TabColumn) {
        let workers = column.tabs(in: g).filter { $0.worker != nil }
        guard workers.isEmpty else { return stopWorkers(workers, in: column) { dissolve(g, in: column) } }
        dissolve(g, in: column)
    }

    /// Stops workers (Stop Project, the rail's Stop Worker). Those whose work isn't merged into the Lead's checkout
    /// (commits it doesn't have, or uncommitted changes) are named first, with what to do with it: keep it on its
    /// branch (the worktree stays, and the Lead is told where), or throw it away. The rest just close, their worktrees
    /// and branches removed (nothing's lost).
    /// `then` is run once they've stopped (not if it's called off).
    static func stopWorkers(_ tabs: [TabSession], in column: TabColumn, then: (() -> Void)? = nil) {
        let lead = tabs.first?.group?.project.flatMap { p in allPanes.first { $0.paneID == p.leadPane } }
        let leadFolder = lead?.currentDirectory
        let workers = tabs.compactMap { t in t.worker.map { (tab: t, info: $0) } }
        DispatchQueue.global(qos: .userInitiated).async {
            // What each has that the Lead's checkout doesn't.
            var unmerged: [(tab: TabSession, info: WorkerInfo, what: String)] = []
            var clean: [(tab: TabSession, info: WorkerInfo)] = []
            for w in workers {
                guard let wt = w.info.worktree, FileManager.default.fileExists(atPath: wt.folder) else { clean.append((w.tab, w.info)); continue }
                var f = ProjectReports.Facts(name: w.info.name)
                ProjectReports.parseFacts(sh(ProjectReports.factsScript(base: wt.base), in: wt.folder, timeout: 10).out, into: &f)
                let merged = f.commits == 0 || leadFolder.map { sh("git merge-base --is-ancestor \(shellQuote(wt.branch)) HEAD", in: $0, timeout: 10).ok } == true
                var parts: [String] = []
                if f.commits > 0, !merged {
                    let n = ProjectReports.lineCounts(f.shortstat)
                    parts.append("\(f.commits) unmerged commit\(f.commits == 1 ? "" : "s") (+\(n.added) −\(n.removed))")
                }
                if f.uncommitted > 0 { parts.append("\(f.uncommitted) uncommitted file\(f.uncommitted == 1 ? "" : "s")") }
                if parts.isEmpty { clean.append((w.tab, w.info)) } else { unmerged.append((w.tab, w.info, parts.joined(separator: " and "))) }
            }
            DispatchQueue.main.async {
                func close(_ t: TabSession) {
                    t.terminateAll()
                    column.tabDidClose(t)
                }
                func removeWorktree(_ info: WorkerInfo) {
                    // Not one it came with, or was started in: the project didn't make that.
                    guard let wt = info.worktree, !info.joined, !info.keepsFolder, let lf = leadFolder else { return }
                    DispatchQueue.global(qos: .utility).async { _ = sh(ProjectReports.discardScript(branch: wt.branch), in: lf, timeout: 60) }
                }
                func finish(keep: Bool) {
                    for w in clean { close(w.tab); removeWorktree(w.info) }
                    for w in unmerged { close(w.tab); if !keep { removeWorktree(w.info) } }
                    AgentsRunning.shared.setNeedsRefresh()
                    let names = workers.map(\.info.name).joined(separator: ", ")
                    var note = "[Solanum] The user stopped \(names)."
                    if !unmerged.isEmpty {
                        note += keep
                            ? " Their unmerged work was kept: " + unmerged.compactMap { w in w.info.worktree.map { "\(w.info.name) on branch \($0.branch), in \($0.folder)" } }.joined(separator: "; ") + ". Merge it with git merge, or delete the branch, when the user says."
                            : " Their unmerged work was thrown away."
                    }
                    if let lead, !lead.exited, lead.pty?.foregroundAgent == .claude { tell(lead, note) }
                    then?()
                }
                guard !unmerged.isEmpty else {
                    // Nothing to lose: asked only if something's still running there, as closing any tab is.
                    if workers.contains(where: { $0.tab.hasRunningJobs }), Config.shared.confirmQuit, let w = column.owner?.window, !Headless.active {
                        let a = NSAlert()
                        a.messageText = workers.count == 1 ? "Stop \(workers[0].info.name)?" : "Stop \(workers.count) workers?"
                        a.informativeText = "Their Claude Code sessions will end. Nothing of theirs is unmerged."
                        a.addButton(withTitle: "Stop")
                        a.addButton(withTitle: "Cancel")
                        a.beginSheetModal(for: w) { if $0 == .alertFirstButtonReturn { finish(keep: false) } }
                    } else {
                        finish(keep: false)
                    }
                    return
                }
                guard let w = column.owner?.window, !Headless.active else { return finish(keep: true) }
                let a = NSAlert()
                a.messageText = unmerged.count == 1 ? "\(unmerged[0].info.name) has work that isn't merged" : "\(unmerged.count) workers have work that isn't merged"
                a.informativeText = unmerged.map { "• \($0.info.name): \($0.what)" }.joined(separator: "\n")
                    + "\n\nKeep it on its branch (merge it later, or ask the Lead to), or throw it away?"
                a.addButton(withTitle: "Keep Their Work")
                a.addButton(withTitle: "Discard It")
                a.addButton(withTitle: "Cancel")
                a.buttons[1].hasDestructiveAction = true
                a.beginSheetModal(for: w) { resp in
                    switch resp {
                    case .alertFirstButtonReturn: finish(keep: true)
                    case .alertSecondButtonReturn: finish(keep: false)
                    default: break
                    }
                }
            }
        }
    }

    static func dissolve(_ g: TabGroup, in column: TabColumn, except closing: TabSession? = nil) {
        guard let p = g.project else { return }
        g.project = nil
        if p.ownsGroup { column.tabs(in: g).filter { $0 !== closing }.forEach { $0.group = nil } }
        column.refreshTabBar()
        AgentsRunning.shared.setNeedsRefresh()
        DispatchQueue.main.async { NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil) }
    }

    // MARK: Connecting Claude Code

    /// Registers the MCP server with Claude Code for every project (`claude mcp add --scope user solanum …`).
    static func connectClaude(in window: NSWindow?) {
        ClaudeMCP.register(ProjectTools.serverName) { outcome in
            let text: String
            switch outcome {
            case .ok: text = "Claude Code can now start workers: in a Claude Code session started in a Solanum tab (start a new one), ask for work to be split, or say \"in parallel\"."
            case .skipped: text = "Skipped (headless run)."
            case .failed(let why): text = "Couldn't register the Solanum MCP server with Claude Code: \(why)"
            }
            var ok = false
            if case .ok = outcome { ok = true }
            ThemedAlertView.show(ok ? "Projects are on" : "Projects", text, in: window)
        }
    }
}

/// The MCP process's side: each tool call goes to the app that's running this session, over its socket.
final class ProjectRelay: MCPTools {
    var mcpServerInfo: [String: Any] { ["name": "solanum", "title": "Solanum projects", "version": "1.0.0"] }
    var mcpInstructions: String { ProjectTools.instructions }
    var mcpDefinitions: [[String: Any]] { ProjectTools.definitions }
    var mcpLongTools: Set<String> { ["wait_for"] }

    func call(_ name: String, _ args: [String: Any]) throws -> Any {
        let env = ProcessInfo.processInfo.environment
        let ancestors = Self.ancestors()
        var paths: [String] = []
        if let s = env["SOLANUM_SOCKET"] { paths.append(s) }
        paths += ancestors.map(Projects.socketPath(for:))
        guard let path = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            throw ProjectTools.ProjectError("Solanum isn't running this session. These tools work in Claude Code started in a Solanum tab.")
        }
        let request = ProjectTools.request(tool: name, args: args, pane: env["SOLANUM_PANE_ID"], ancestors: ancestors)
        // wait_for takes as long as it waits (and a little more).
        let wait = name == "wait_for" ? min(ProjectWaits.maxTimeout, ProjectWaits.number(args["timeout_seconds"]) ?? ProjectWaits.defaultTimeout) + 60 : 60
        guard let data = Self.send(request, to: path, timeout: Int(wait)), let reply = ProjectTools.parseReply(data) else {
            throw ProjectTools.ProjectError("Solanum didn't answer. Is it still running?")
        }
        if reply.error { throw ProjectTools.ProjectError(reply.text) }
        return reply.text
    }

    /// The processes above this one, nearest first: Claude Code, the shell in the tab, …, the app.
    static func ancestors() -> [pid_t] {
        var out: [pid_t] = []
        var pid = getppid()
        while pid > 1, out.count < 32 {
            out.append(pid)
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.size
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { break }
            pid = info.kp_eproc.e_ppid
        }
        return out
    }

    static func send(_ request: Data, to path: String, timeout: Int = 60) -> Data? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var addr = Projects.unixAddress(path) else { return nil }
        defer { close(fd) }
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0 else { return nil }
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let sent = request.withUnsafeBytes { raw in write(fd, raw.baseAddress!, raw.count) }
        guard sent == request.count else { return nil }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while !data.contains(10) {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
        }
        return data.isEmpty ? nil : data
    }
}
