import Foundation
import WinSDK

// The projects engine on Windows (the Mac's Projects.swift and AgentTabs.swift): the named pipe Claude Code's
// `Solanum.exe --mcp solanum` relays its tool calls over, and each tool (start_workers, merge_worker, open_tab, …).
// ProjectModel.swift has what it keeps; ProjectsWorkers.swift the Lead's and workers' tools, AgentTabsWindows.swift
// the tab tools, ProjectsRelay.swift the MCP process's side, ProjectsSession.swift what a restart keeps.
//
// The relay finds the app through SOLANUM_SOCKET (the pipe's name, in every tab's shell) or by walking up its parent
// processes to the app, whose pipe is \\.\pipe\solanum-<its pid>; SOLANUM_PANE_ID, or the shell among those parents,
// says which tab is calling. Each call is a line of JSON each way (Core's ProjectTools.request and reply). What's about
// the app's tabs runs on the window's thread; git's work on the pipe's.

enum Projects {
    // MARK: The pipe

    /// This app's pipe, once it's listening (empty before, and if it couldn't).
    private(set) static var pipeName = ""
    /// The thread with the windows' message loop, where what touches tabs runs.
    private static var windowThread: DWORD = 0

    static func pipeName(for pid: DWORD) -> String { #"\\.\pipe\solanum-"# + "\(pid)" }

    /// Starts listening for the MCP process's calls (at launch, before the first tab, whose shell is told the pipe's name).
    static func startServer() {
        guard pipeName.isEmpty else { return }
        windowThread = GetCurrentThreadId()
        let name = pipeName(for: GetCurrentProcessId())
        // The first instance is made with FILE_FLAG_FIRST_PIPE_INSTANCE, so no other process has taken the name.
        guard let first = makePipe(name, first: true) else { return Diagnostics.log("projects: couldn't make the pipe \(name) (\(GetLastError()))") }
        pipeName = name
        startThread { listen(name, on: first) }
    }

    private static func makePipe(_ name: String, first: Bool) -> HANDLE? {
        // Duplex, bytes, waiting; only this PC (PIPE_REJECT_REMOTE_CLIENTS).
        let open = DWORD(PIPE_ACCESS_DUPLEX) | (first ? DWORD(0x0008_0000) : 0)
        let pipe = wide(name).withUnsafeBufferPointer {
            CreateNamedPipeW($0.baseAddress, open, DWORD(0x0000_0008), DWORD(PIPE_UNLIMITED_INSTANCES), 65536, 65536, 0, nil)
        }
        guard let pipe, pipe != INVALID_HANDLE_VALUE else { return nil }
        return pipe
    }

    /// Waits for a client on `pipe`, makes the next instance for the one after, and answers this one.
    private static func listen(_ name: String, on pipe: HANDLE) {
        let connected = ConnectNamedPipe(pipe, nil) || GetLastError() == DWORD(ERROR_PIPE_CONNECTED)
        if let next = makePipe(name, first: false) { startThread { listen(name, on: next) } }
        guard connected else { CloseHandle(pipe); return }
        serve(pipe)
    }

    /// One call: a line in, a line out.
    private static func serve(_ pipe: HANDLE) {
        defer {
            FlushFileBuffers(pipe)
            DisconnectNamedPipe(pipe)
            CloseHandle(pipe)
        }
        guard let data = readLine(pipe) else { return }
        let reply: Data
        if let line = data.split(separator: 10).first, let req = ProjectTools.Request(Data(line)) {
            // A long call (wait_for) looks at its pipe to see its caller's still there.
            answering(on: pipe)
            reply = handle(req)
            answering(on: nil)
        } else {
            reply = ProjectTools.reply("Solanum couldn't read that call.", error: true)
        }
        writeAll(reply, to: pipe)
    }

    /// Reads from a pipe until a line has come (or it closes); nil if nothing came.
    static func readLine(_ pipe: HANDLE, limit: Int = 8_000_000) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while !data.contains(10), data.count < limit {
            var read: DWORD = 0
            let ok = buffer.withUnsafeMutableBytes { ReadFile(pipe, $0.baseAddress, DWORD($0.count), &read, nil) }
            // ERROR_MORE_DATA is only for message pipes; a byte pipe just has more to read.
            guard ok || GetLastError() == DWORD(ERROR_MORE_DATA), read > 0 else { break }
            data.append(contentsOf: buffer[0..<Int(read)])
        }
        return data.isEmpty ? nil : data
    }

    static func writeAll(_ data: Data, to pipe: HANDLE) {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                var written: DWORD = 0
                guard WriteFile(pipe, raw.baseAddress! + off, DWORD(min(raw.count - off, 65536)), &written, nil), written > 0 else { break }
                off += Int(written)
            }
        }
    }

    // MARK: Calls

    /// A call, on the pipe's thread: what's about the app's tabs is done on the window's thread, and git's work here.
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
        case "settle_questions": return settleQuestions(req)
        case "check_claim": return checkClaim(req)
        case "claim_files": return claimFiles(req)
        case "debug_pane": return debugPane(req)
        case "join_project": return joinProject(req)
        case "leave_project": return leaveProject(req)
        case "adopt_worker": return adoptWorker(req)
        case "tell_lead": return tellLead(req)
        case "open_tab": return openTab(req)
        case "run_in_tab": return runInTab(req)
        case "read_tab": return readTab(req)
        case "rename_tab": return renameTab(req)
        case "close_tab": return closePage(req) ?? closeTab(req)
        case "wait_for": return waitFor(req)
        case "post_note": return postNote(req)
        case "read_notes": return readNotes(req)
        case "project_settings": return projectSettings(req)
        case "read_context": return readContext(req)
        case "open_file": return openFile(req)
        case "highlight_tab": return highlightTab(req)
        // Web pages an agent opens and drives (AgentPagesWindows.swift).
        case "open_page": return openPage(req)
        case "page_screenshot": return pageScreenshot(req)
        case "page_read": return pageRead(req)
        case "page_console": return pageConsole(req)
        case "page_eval": return pageEval(req)
        case "page_act": return pageAct(req)
        case "page_network": return pageNetwork(req)
        case "page_perf": return pagePerf(req)
        case "list_agents": return onMain { caller(req) == nil ? notInSolanum : ProjectTools.reply(listAgents()) }
        default: return ProjectTools.reply("Solanum has no tool named \(req.tool).", error: true)
        }
    }

    static let notInSolanumText = "Solanum couldn't tell which of its tabs this Claude Code session is in. These tools work in Claude Code started in a Solanum tab (not in tmux or over ssh)."
    static var notInSolanum: Data { ProjectTools.reply(notInSolanumText, error: true) }

    /// Runs `f` on the window's thread and waits for it (straight away when already there).
    static func onMain<T>(_ f: @escaping () -> T) -> T {
        if windowThread == 0 || GetCurrentThreadId() == windowThread || TerminalWindow.allWindows.isEmpty { return f() }
        var result: T?
        let done = DispatchSemaphore(value: 0)
        TerminalWindow.onAnyWindowThread {
            result = f()
            done.signal()
        }
        // A window closing as it was asked could leave this waiting forever: after a minute it's run here instead
        // (nothing's left to step on by then).
        if done.wait(timeout: .now() + 60) == .timedOut, result == nil { return f() }
        return result!
    }

    /// Runs `work` on the window's thread after `seconds`.
    static func later(_ seconds: TimeInterval, _ work: @escaping () -> Void) {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { TerminalWindow.onAnyWindowThread(work) }
    }

    static var allPanes: [TerminalPane] { TerminalWindow.allWindows.flatMap(\.allPanes) }

    static func pane(_ id: String) -> TerminalPane? { allPanes.first { $0.paneID == id } }

    /// The pane the call comes from: the one its environment named, or the one whose shell started Claude Code.
    static func caller(_ req: ProjectTools.Request) -> TerminalPane? {
        let panes = allPanes
        if let id = req.pane, let p = panes.first(where: { $0.paneID == id }) { return p }
        for pid in req.ancestors {
            if let p = panes.first(where: { $0.shellProcessID == DWORD(bitPattern: pid) && $0.shellProcessID != 0 }) { return p }
        }
        return nil
    }

    /// The tabs in `g`, in `pane`'s window.
    static func tabs(in g: TabGroup, of pane: TerminalPane) -> [TerminalPane] {
        pane.host?.panes.filter { $0.group === g } ?? []
    }

    /// Runs a shell script (Git for Windows' sh) in `dir` and waits for it (off the window's thread).
    static func sh(_ script: String, in dir: String, timeout: TimeInterval = 60) -> (ok: Bool, out: String, err: String) {
        let done = DispatchSemaphore(value: 0)
        var result = (ok: false, out: "", err: "")
        GitPlace(dir: dir, remote: nil).run(script, timeout: timeout, errors: false) { status, out, err in
            result = (status == 0, String(decoding: out, as: UTF8.self), err)
            done.signal()
        }
        done.wait()
        return result
    }

    static var home: String { ProcessInfo.processInfo.environment["USERPROFILE"] ?? "" }
    static func abbreviate(_ path: String) -> String { ProjectPaths.abbreviate(path, home: home) }
    /// A path git printed (C:/a/b) as Windows writes it.
    static func windowsPath(_ path: String) -> String { path.replacingOccurrences(of: "/", with: "\\") }

    /// The per-user temp folder.
    static var tempFolder: String {
        ProcessInfo.processInfo.environment["TEMP"] ?? ProcessInfo.processInfo.environment["TMP"] ?? NSTemporaryDirectory()
    }

    /// This program, as Claude Code is to run it.
    static var executable: String {
        var exe = [UInt16](repeating: 0, count: 1024)
        let n = GetModuleFileNameW(nil, &exe, DWORD(exe.count))
        return String(decoding: exe.prefix(Int(n)), as: UTF16.self)
    }

    /// The folder a pane's shell is in, on this PC (nil over ssh).
    static func folder(of pane: TerminalPane) -> String? { pane.sshArguments == nil ? pane.terminal.cwd : nil }

    /// A pane's title as the tab strip shows it.
    static func title(_ pane: TerminalPane) -> String { pane.tabTitle }

    /// Claude Code is running in the pane (as far as Solanum can tell).
    static func runsClaude(_ pane: TerminalPane) -> Bool { pane.agent?.kind == .claude && pane.agent?.status != .failed }

    /// A coding agent is running in the pane.
    static func runsAgent(_ pane: TerminalPane) -> Bool { pane.agent != nil && pane.agent?.status != .failed }

    /// The Claude Code session running in a pane, if one is (on the window's thread).
    static func session(of pane: TerminalPane) -> String? {
        guard pane.sshArguments == nil, runsClaude(pane) else { return nil }
        return ClaudeImages.session(under: pane.shellProcessID)
    }

    /// Something about the projects changed: the Agents side, tab strips and pills redraw.
    static func changed() {
        ProjectBook.changed()
        for w in TerminalWindow.allWindows { w.projectsChanged() }
    }

    // MARK: The window's tick

    private static var lastTick = Date.distantPast
    private static var deliverAt: Date?
    private static var liveAt = Date.distantPast
    private static var watchedAt = Date.distantPast

    /// Ten times a second or so, from each window's timer (the first to come in a tenth of a second does the work):
    /// agents that stopped, reports and notices due, tabs agents opened watched, workers' live facts.
    static func tick() {
        let now = Date()
        guard now.timeIntervalSince(lastTick) >= 0.1 else { return }
        lastTick = now
        checkStopped(now)
        if let at = deliverAt, now >= at {
            projectsWaiting().forEach(deliver)
            deliverAt = projectsWaiting().isEmpty ? nil : now.addingTimeInterval(4)
        }
        if now.timeIntervalSince(watchedAt) >= 1 {
            watchedAt = now
            for o in ProjectBook.openers { if let t = o.tab { watchOpened(t, o) } }
            if let at = notesAt, now >= at { deliverTabNotes(); notesAt = tabNotes.isEmpty ? nil : now.addingTimeInterval(3) }
        }
        if now.timeIntervalSince(liveAt) >= 5, !ProjectBook.projects.isEmpty {
            liveAt = now
            refreshLive()
        }
        engineTickIfDue(now)
    }

    // MARK: Agents stopping

    /// Each agent working: since when; each that's stopped and is to be looked at again: when, and how long it worked.
    private static var workingSince: [String: Date] = [:]
    private static var stopChecks: [String: (due: Date, worked: TimeInterval)] = [:]

    /// From TerminalPane, when what its agent is doing changes. It counts as stopped only after a few seconds without
    /// working again, so pauses between an agent's steps aren't each a turn ending.
    static func agentChanged(_ pane: TerminalPane, from old: AgentInfo?) {
        // A coding agent started in a tab a project's Lead opened: it's one of its workers from now on.
        if old == nil, pane.agent != nil, ProjectBook.opener(of: pane) != nil, ProjectBook.worker(pane) == nil { agentStarted(inOpened: pane) }
        let id = pane.paneID
        if pane.agent?.status == .working {
            if workingSince[id] == nil { workingSince[id] = Date() }
            stopChecks[id] = nil
            return
        }
        // Stopped after working; or asking something however it came to (a question can come straight from idle, its
        // working too quick to be seen).
        let asking = pane.agent?.status == .waiting && old?.status != .waiting
        guard old?.status == .working || asking else { return }
        let since = workingSince.removeValue(forKey: id) ?? Date()
        stopChecks[id] = (Date().addingTimeInterval(2.5), Date().timeIntervalSince(since))
    }

    private static func checkStopped(_ now: Date) {
        for (id, check) in stopChecks where now >= check.due {
            stopChecks[id] = nil
            guard let p = pane(id), let a = p.agent, a.status == .done || a.status == .waiting else { continue }
            agentStopped(p, status: a.status, worked: check.worked)
        }
    }

    // MARK: Reports

    /// An agent stopped (a few seconds after it last worked): a Lead that finished its turn may take the reports waiting
    /// for it; a worker that did gets one made.
    static func agentStopped(_ pane: TerminalPane, status: AgentStatus, worked: TimeInterval) {
        // When it finished its turn: notices about tabs it opened wait for that.
        if status == .done { turnEnded[pane.paneID] = Date() }
        if let p = ProjectBook.led(by: pane) {
            if status == .done { p.leadStoppedAt = Date() }
            deliverSoon()
        } else if let found = ProjectBook.worker(pane), status == .done {
            found.worker.askedAbout = nil
            // Stopped by the Lead, which knows: no report of that.
            if let s = found.worker.stoppedByLead {
                found.worker.stoppedByLead = nil
                if Date().timeIntervalSince(s) < 20 { return }
            }
            report(found.worker, pane: pane, project: found.project, worked: worked)
        } else if let found = ProjectBook.worker(pane), status == .waiting {
            let (p, w) = (found.project, found.worker)
            // Stopped on a question: the Lead's told what it asks, to answer (answer_worker) or take to the user.
            let t = pane.terminal
            let q = ChatLog.agentQuestion((0..<t.rows).map { t.screen[$0].text() }, kind: pane.agent?.kind)
            let text: [String]
            if let q { text = q.text } else {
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
    static func lastLines(of pane: TerminalPane, count: Int = 14) -> String? {
        let t = pane.terminal
        let rows = (0..<min(t.rows, t.cursorY + 1)).map { t.screen[$0].text().trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.allSatisfy { "─│╭╮╰╯┃━ ".contains($0) } }
        let text = rows.suffix(count).joined(separator: "\n")
        return text.isEmpty ? nil : "(the end of its screen)\n" + text
    }

    /// Makes a worker's report (git and its transcript read off the window's thread) and queues it for the Lead.
    static func report(_ w: WorkerInfo, pane: TerminalPane, project p: ProjectInfo, worked: TimeInterval, then: ((String) -> Void)? = nil) {
        let leadFolder = p.lead.flatMap(folder(of:))
        if let id = session(of: pane) { w.session = id }
        let session = w.session
        let sharedFolder = folder(of: pane)
        // An agent other than Claude Code keeps no transcript Solanum reads: its summary is the end of its screen.
        let screenSummary = pane.agent.map { $0.kind != .claude } == true ? lastLines(of: pane) : nil
        // The project's checks, run in its folder before the report goes (ProjectChecks), and its tokens so far.
        let checks = w.worktree == nil ? nil : p.checks.isEmpty ? nil : (command: p.checks, project: p.name, env: environment(of: w, in: p), queue: p.checkQueue)
        let counter = w.usage
        startThread {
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
            if screenSummary == nil, let id = session, let path = PromptChangesTracker.transcript(id), let data = ClaudeTranscript.tail(of: path, bytes: 16 << 20) {
                let last = ClaudeTranscript.lastExchange(data)
                // A turn that only answered one of Solanum's own notices with words, doing nothing: no report (the Lead
                // had the last one; this would repeat it).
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
            TerminalWindow.onAnyWindowThread {
                if f.branch != nil { w.lastMerge = f.merge }
                // A worker of the user's own (not reporting to the Lead) keeps its result in its tab.
                if w.reports { p.pending.append(text) }
                then?(text)
                deliverSoon()
                changed()
            }
        }
    }

    /// Tries to paste the reports in a few seconds (others finishing about now go with them), and every few seconds
    /// after while any are waiting.
    static func deliverSoon() {
        if deliverAt == nil { deliverAt = Date().addingTimeInterval(4) }
    }

    static func projectsWaiting() -> [ProjectInfo] { ProjectBook.projects.filter { !$0.pending.isEmpty && $0.lead != nil } }

    /// Pastes a project's waiting reports into its Lead and sends them, if it's ready for them.
    static func deliver(_ p: ProjectInfo) {
        guard !p.pending.isEmpty, let lead = p.lead, lead.host != nil else { return }
        lead.refreshAgent()
        // A turn too short to be seen working (a quick "noted" to the last batch) never reports its end, and everything
        // after it waited for the Lead's next long turn. So after a paste: nothing typed since, and Claude Code idle and
        // quiet for a few seconds count as that turn over. The same for a Lead restored after a restart, idle from the
        // start, so never seen to stop: nothing typed since.
        if p.leadStoppedAt == nil, case let d = p.deliveredAt ?? .distantPast, lead.lastKeyAt <= d, lead.lastOutputAt > d.addingTimeInterval(0.4),
           lead.agent?.status == .done, Date().timeIntervalSince(lead.lastOutputAt) >= 4 {
            p.leadStoppedAt = lead.lastOutputAt
        }
        let ok = runsAgent(lead) && ProjectReports.canDeliver(
            leadDone: lead.agent?.status == .done, bracketed: lead.terminal.bracketedPaste || lead.agent != nil,
            quietFor: Date().timeIntervalSince(lead.lastOutputAt), lastKey: lead.lastKeyAt, stoppedAt: p.leadStoppedAt, aside: lead.sidePanelUp)
        guard ok else { return }
        let text = ProjectReports.message(p.pending)
        p.pending = []
        // It's working on them now: the next batch waits for this turn to end.
        p.leadStoppedAt = nil
        p.deliveredAt = Date()
        lead.sendPaste(text)
        later(0.4) { [weak lead] in lead?.sendKeys("\r") }
    }

    // MARK: The chat's cards

    /// A call to one of the tools, made for `pane` (from its chat's buttons rather than its Claude Code), off the
    /// window's thread; `done` gets its answer on the window's thread.
    static func call(_ tool: String, _ args: [String: Any], for pane: TerminalPane, done: @escaping (String, Bool) -> Void) {
        // Not one of Claude's tools: the Agents side's New Project Here, for a plain tab.
        if tool == "new_project_here" {
            guard let window = pane.host, ProjectBook.project(of: pane) == nil else { return done("This tab is already in a project.", true) }
            // The New project sheet asks first; its Start project makes the tab a project.
            newProjectHere(window, pane: pane)
            return done("", false)
        }
        guard let req = ProjectTools.Request(ProjectTools.request(tool: tool, args: args, pane: pane.paneID, ancestors: []).dropLast()) else {
            return done("Solanum couldn't do that.", true)
        }
        startThread {
            let reply = ProjectTools.parseReply(handle(req)) ?? ("Solanum couldn't do that.", true)
            TerminalWindow.onAnyWindowThread { done(reply.text, reply.error) }
        }
    }

    /// Tells the Lead (Claude Code in `pane`) what the user did with a card: with the next reports, pasted in as soon
    /// as it can take them.
    static func tell(_ pane: TerminalPane, _ text: String) {
        guard let p = ProjectBook.project(of: pane) else { return }
        p.pending.append(text)
        deliverSoon()
    }

    // MARK: Lifecycle

    /// Makes `lead` a project's Lead (once): in its own group if it has one, else in a new purple group named for its folder.
    @discardableResult
    static func promote(_ lead: TerminalPane, folder: String, name chosen: String? = nil) -> ProjectInfo {
        var colors: [String: Int] = [:]
        if let p = ProjectBook.led(by: lead) {
            // One left with no workers whose Lead has since gone to another group, or out of them: begun again where it is.
            guard p.workers.isEmpty, p.group == nil || p.group !== lead.group else { return p }
            colors = p.colors
            ProjectBook.remove(p)
        }
        if let p = ProjectBook.project(for: lead.group) { return p }
        let last = ProjectPaths.normalize(folder).split(separator: "/").last.map(String.init) ?? ""
        // The name the New project sheet was given, else the folder's.
        let picked = chosen.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        let name = picked ?? (last.isEmpty || last.hasSuffix(":") ? "Project" : last)
        if let g = lead.group {
            let p = ProjectInfo(lead: lead, name: picked ?? (g.name.isEmpty ? name : g.name), folder: folder, group: g, ownsGroup: false)
            p.colors = colors
            ProjectBook.add(p)
            return p
        }
        let used = Set(TabGroupOps.groups(in: lead.host?.panes ?? []).map(\.color))
        let g = TabGroup(color: used.contains(.purple) ? TabGroupOps.nextColor(in: lead.host?.panes ?? []) : .purple)
        g.name = name
        lead.group = g
        let p = ProjectInfo(lead: lead, name: name, folder: folder, group: g, ownsGroup: true)
        p.colors = colors
        ProjectBook.add(p)
        lead.host?.projectsChanged()
        return p
    }

    /// The project ends: a group made for it goes (its tabs stay, ungrouped), and the Lead is a plain tab again.
    static func dissolve(_ p: ProjectInfo, except closing: TerminalPane? = nil) {
        if p.ownsGroup, let g = p.group, let lead = p.lead ?? closing {
            for t in tabs(in: g, of: lead) where t !== closing { t.group = nil }
        }
        ProjectBook.remove(p)
        changed()
    }

    /// A tab is going (its shell ended): a worker's leaves its project, and a Lead's ends it.
    static func paneClosed(_ pane: TerminalPane) {
        openedTabEnded(pane)
        ProjectBook.removeOpener(of: pane)
        ProjectBook.plans[pane.paneID] = nil
        workingSince[pane.paneID] = nil
        stopChecks[pane.paneID] = nil
        waiters[pane.paneID] = nil
        if let found = ProjectBook.worker(pane) {
            // Its last one too: the Lead stays one.
            workerGone(found.worker, from: found.project)
            found.project.letGo[pane.paneID] = found.worker.name
            found.project.workers.removeAll { $0 === found.worker }
        } else if let p = ProjectBook.led(by: pane) {
            // Its workers stay as tabs of their own.
            p.lead = nil
            ProjectBook.remove(p)
        }
        changed()
    }

    /// A tab came to the front: a project's Lead, back after a restart, has its workers carry on with it (each resuming
    /// its agent) in the background, rather than each waiting to be shown.
    static func shown(_ pane: TerminalPane) {
        guard let p = ProjectBook.led(by: pane) else { return }
        for w in p.workers {
            guard let t = w.pane, let command = t.resumeOnShow else { continue }
            t.resumeOnShow = nil
            t.pendingCommand = command
        }
    }

    // MARK: What the Agents side shows

    private static var liveRunning = false
    /// Dev aid: live facts set by hand stay.
    static var devFrozenLive = false

    /// Workers' live facts (lines changed, commits, what they're doing), read off the window's thread.
    static func refreshLive() {
        let workers = ProjectBook.projects.flatMap { p in p.workers.map { (p, $0) } }
        guard !liveRunning, !devFrozenLive, !workers.isEmpty else { return }
        liveRunning = true
        let jobs = workers.map { (_, w) -> (WorkerInfo, String?, String?) in
            if let pane = w.pane, let id = session(of: pane) { w.session = id }
            return (w, w.session, w.worktree == nil ? w.pane.flatMap(folder(of:)) : nil)
        }
        startThread {
            var found: [(WorkerInfo, WorkerInfo.Live)] = []
            for (info, session, shared) in jobs {
                var live = WorkerInfo.Live()
                if let wt = info.worktree, FileManager.default.fileExists(atPath: wt.folder) {
                    var f = ProjectReports.Facts(name: info.name)
                    ProjectReports.parseFacts(sh(ProjectReports.factsScript(base: wt.base), in: wt.folder, timeout: 10).out, into: &f)
                    let n = ProjectReports.lineCounts(f.shortstat)
                    (live.added, live.removed, live.commits, live.uncommitted, live.files) = (n.added, n.removed, f.commits, f.uncommitted, n.files)
                } else if let dir = shared, !info.claims.isEmpty {
                    let paths = info.claims.map { "'" + (":(glob)" + $0).replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
                    let n = ProjectReports.lineCounts(sh("git diff --shortstat HEAD -- \(paths) 2>/dev/null", in: dir, timeout: 10).out)
                    (live.added, live.removed, live.files) = (n.added, n.removed, n.files)
                }
                if let id = session, let path = PromptChangesTracker.transcript(id), let data = ClaudeTranscript.tail(of: path, bytes: 1 << 20) {
                    live.activity = ClaudeTranscript.activity(data).lastTool
                }
                found.append((info, live))
            }
            TerminalWindow.onAnyWindowThread {
                liveRunning = false
                var any = false
                for (info, live) in found where info.live != live {
                    info.live = live
                    any = true
                }
                if any { changed() }
            }
        }
    }
}
