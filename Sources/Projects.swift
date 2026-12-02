import AppKit

// Projects (ProjectTools.swift has what's shared): Claude Code in a tab calls Solanum's MCP tools, and the tab becomes a
// project's Lead the moment it starts its first worker: it's put in a tab group named for its folder (or its own group,
// if it was in one), and each worker is a tab in that group running Claude Code on its brief, started in the background
// without taking focus. When the last worker's tab closes, a group made for the project goes, and the Lead is a plain tab
// again.
//
// The MCP process (`Solanum --mcp solanum`, run by Claude Code) is ProjectRelay: it passes each call to this app over a
// Unix socket in the user's temp folder named for the app's process, found through the session's environment
// (SOLANUM_SOCKET, SOLANUM_PANE_ID, set in every tab's shell) or, if Claude Code didn't pass that on, by walking up
// its parent processes to the app, which also tells the app which tab is calling.

/// A project: its Lead, and the group its tabs are in.
final class ProjectInfo {
    weak var lead: TabSession?
    let name: String
    /// The group was made for the project (the Lead wasn't in one), so it goes when the project does.
    let ownsGroup: Bool

    init(lead: TabSession, name: String, ownsGroup: Bool) {
        self.lead = lead
        self.name = name
        self.ownsGroup = ownsGroup
    }
}

/// A worker tab: its name, its task, and when it started.
final class WorkerInfo {
    let name: String
    let task: String
    let started = Date()

    init(name: String, task: String) {
        self.name = name
        self.task = task
    }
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
                DispatchQueue.global(qos: .userInitiated).async { serve(client) }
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
            reply = DispatchQueue.main.sync { handle(req) }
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

    static func handle(_ req: ProjectTools.Request) -> Data {
        guard let pane = caller(req) else {
            return ProjectTools.reply("Solanum couldn't tell which of its tabs this Claude Code session is in. These tools work in Claude Code started in a Solanum tab (not in tmux or over ssh).", error: true)
        }
        switch req.tool {
        case "start_workers": return startWorkers(from: pane, req.args["workers"] as? [[String: Any]] ?? [])
        case "project_status": return ProjectTools.reply(status(of: pane))
        case "list_agents": return ProjectTools.reply(listAgents())
        default: return ProjectTools.reply("Solanum has no tool named \(req.tool).", error: true)
        }
    }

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

    // MARK: Starting workers

    static func startWorkers(from pane: TerminalView, _ asked: [[String: Any]]) -> Data {
        guard let lead = pane.tab, let column = lead.owner as? TabColumn else {
            return ProjectTools.reply("This tab can't start workers.", error: true)
        }
        if lead.worker != nil {
            return ProjectTools.reply("You're a worker: only the project's Lead starts workers. Finish your task and summarize it instead.", error: true)
        }
        let folder = pane.currentDirectory ?? NSHomeDirectory()
        let existing = lead.group.map { g in column.tabs(in: g).compactMap { $0.worker?.name } } ?? []
        let running = lead.group.map { g in column.tabs(in: g).filter { $0.worker != nil }.count } ?? 0
        let workers: [(name: String, task: String)]
        switch ProjectTools.validate(asked, existing: existing, room: ProjectTools.maxWorkers - running) {
        case .failure(let e): return ProjectTools.reply(e.message, error: true)
        case .success(let w): workers = w
        }
        let wasProject = lead.group?.project != nil
        let project = promote(lead, in: column, folder: folder)
        guard let g = lead.group else { return ProjectTools.reply("Couldn't make the project.", error: true) }
        for w in workers {
            let end = (column.tabs.lastIndex { $0.group === g } ?? column.tabs.count - 1) + 1
            let tab = column.insertTab(cwd: folder, at: end, group: g, select: false)
            tab.customTitle = w.name
            tab.worker = WorkerInfo(name: w.name, task: w.task)
            // Headless test runs can start something other than Claude Code (no sessions, no tokens).
            let agent = Headless.active ? ProcessInfo.processInfo.environment["SOLANUM_DEV_WORKER_COMMAND"] ?? "claude" : "claude"
            tab.focusedPane.pendingCommand = agent + " " + shellQuote(ProjectTools.brief(name: w.name, task: w.task, project: project.name))
            column.startInBackground(tab)
        }
        column.refreshTabBar()
        AgentsRunning.shared.setNeedsRefresh()
        let names = workers.map(\.name).joined(separator: ", ")
        var text = "Started \(workers.count) worker\(workers.count == 1 ? "" : "s"): \(names), each in a tab beside yours, in \(FilePaths.abbreviate(folder, home: NSHomeDirectory())). "
        text += wasProject ? "They joined the project \"\(project.name)\"." : "This tab is now the Lead of the project \"\(project.name)\"."
        text += " Carry on with your own part; check on them with project_status."
        return ProjectTools.reply(text)
    }

    /// Makes `lead` a project's Lead (once): in its own group if it has one, else in a new purple group named for its folder.
    @discardableResult
    static func promote(_ lead: TabSession, in column: TabColumn, folder: String) -> ProjectInfo {
        if let p = lead.group?.project { return p }
        let name = (folder as NSString).lastPathComponent.isEmpty ? "Project" : (folder as NSString).lastPathComponent
        if let g = lead.group {
            let p = ProjectInfo(lead: lead, name: g.name.isEmpty ? name : g.name, ownsGroup: false)
            g.project = p
            return p
        }
        let used = Set(column.groups.map(\.color))
        let g = used.contains(.purple) ? column.makeGroup() : TabGroup(color: .purple)
        g.name = name
        let p = ProjectInfo(lead: lead, name: name, ownsGroup: true)
        g.project = p
        lead.group = g
        column.refreshTabBar()
        return p
    }

    /// A worker's tab closed: when it was the project's last, the project ends (its group too, if made for it).
    static func workerClosed(_ tab: TabSession, in column: TabColumn) {
        guard tab.worker != nil, let g = tab.group, let p = g.project else { return }
        guard !column.tabs(in: g).contains(where: { $0 !== tab && $0.worker != nil }) else { return }
        g.project = nil
        if p.ownsGroup {
            column.tabs(in: g).filter { $0 !== tab }.forEach { $0.group = nil }
        }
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

    static func status(of pane: TerminalView) -> String {
        guard let tab = pane.tab, let column = tab.owner as? TabColumn else { return "No project." }
        guard let g = tab.group, let p = g.project else {
            return "This tab isn't in a project yet: it becomes one when you start workers (start_workers)."
        }
        let workers = column.tabs(in: g).filter { $0.worker != nil }
        var lines = ["Project \"\(p.name)\"" + (tab === p.lead ? " (you're its Lead)" : tab.worker.map { " (you're its worker \"\($0.name)\")" } ?? "") + ":"]
        if workers.isEmpty { lines.append("No workers running.") }
        for w in workers {
            guard let info = w.worker else { continue }
            let mins = Int(Date().timeIntervalSince(info.started) / 60)
            lines.append("- \(info.name): \(state(w.focusedPane)), started \(mins == 0 ? "under a minute" : "\(mins) min") ago")
        }
        return lines.joined(separator: "\n")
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

    /// New Project Here: Claude Code in the focused tab (or, when that's busy, a new tab in its folder), with Solanum's
    /// MCP server registered first if it isn't, so the session can start workers.
    static func newProjectHere(_ controller: TerminalWindowController?, tab picked: TabSession? = nil) {
        guard let controller, let tab = picked ?? controller.focused.activeTab, let column = tab.owner as? TabColumn else { return NSSound.beep() }
        let pane = tab.focusedPane
        guard pane.remote == nil else {
            ThemedAlertView.show("Projects", "Projects run Claude Code on this Mac; this tab is on an ssh host.", in: controller.window)
            return
        }
        let start = {
            if pane.hasStarted, !pane.exited, !pane.terminal.usingAlt, !pane.hasRunningJob {
                pane.send("\u{15}claude\r")
                pane.window?.makeFirstResponder(pane)
            } else {
                column.addTab(cwd: pane.currentDirectory).focusedPane.pendingCommand = "claude"
            }
        }
        ClaudeMCP.status(ProjectTools.serverName) { status in
            if status == .registered { return start() }
            ClaudeMCP.register(ProjectTools.serverName) { outcome in
                switch outcome {
                case .ok, .skipped: start()
                case .failed(let why):
                    ThemedAlertView.show("Couldn't start a project", "Solanum's MCP server couldn't be registered with Claude Code: \(why)", in: controller.window)
                }
            }
        }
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
        guard let data = Self.send(request, to: path), let reply = ProjectTools.parseReply(data) else {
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

    static func send(_ request: Data, to path: String) -> Data? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var addr = Projects.unixAddress(path) else { return nil }
        defer { close(fd) }
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0 else { return nil }
        var tv = timeval(tv_sec: 60, tv_usec: 0)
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
