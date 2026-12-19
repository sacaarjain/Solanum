import Foundation
import WinSDK

// The MCP process's side on Windows (the Mac's ProjectRelay, runClaimHook and ClaudeMCP): `Solanum.exe --mcp solanum`,
// run by Claude Code, passes each tool call to the app running this session over its named pipe; `--claim-check` is
// the hook a sharing worker's Claude Code runs before each edit; and registering the server with Claude Code.

extension MCPServer {
    /// Runs the server named on the command line until stdin closes; the process's exit status.
    static func run(_ name: String) -> Int32 {
        switch name {
        case ProjectTools.serverName: return serve(ProjectRelay())
        default:
            FileHandle.standardError.write("Solanum: no MCP server named \(name). Known: \(ProjectTools.serverName)\n".data(using: .utf8)!)
            return 2
        }
    }
}

/// Each tool call goes to the app that's running this session, over its pipe.
final class ProjectRelay: MCPTools {
    var mcpServerInfo: [String: Any] { ["name": "solanum", "title": "Solanum projects", "version": "1.0.0"] }
    var mcpInstructions: String { ProjectTools.instructions }
    var mcpDefinitions: [[String: Any]] { ProjectTools.definitions }
    /// wait_for can take minutes: answered on a thread of its own, so the session's other calls go on meanwhile.
    var mcpLongTools: Set<String> { ["wait_for"] }

    func call(_ name: String, _ args: [String: Any]) throws -> Any {
        let env = ProcessInfo.processInfo.environment
        let ancestors = Self.ancestors()
        let request = ProjectTools.request(tool: name, args: args, pane: env["SOLANUM_PANE_ID"], ancestors: ancestors.map { Int32(bitPattern: $0) })
        guard let pipe = Self.connect(env: env, ancestors: ancestors) else {
            throw ProjectTools.ProjectError("Solanum isn't running this session. These tools work in Claude Code started in a Solanum tab.")
        }
        defer { CloseHandle(pipe) }
        Projects.writeAll(request, to: pipe)
        guard let data = Projects.readLine(pipe), let reply = ProjectTools.parseReply(data) else {
            throw ProjectTools.ProjectError("Solanum didn't answer. Is it still running?")
        }
        if reply.error { throw ProjectTools.ProjectError(reply.text) }
        return reply.text
    }

    /// The processes above this one, nearest first: Claude Code, the shell in the tab, …, the app.
    static func ancestors() -> [DWORD] {
        let all = ProcessTree.all()
        var parent: [DWORD: DWORD] = [:]
        for p in all { parent[p.pid] = p.parent }
        var out: [DWORD] = []
        var pid = parent[GetCurrentProcessId()] ?? 0
        while pid != 0, out.count < 32, !out.contains(pid) {
            out.append(pid)
            pid = parent[pid] ?? 0
        }
        return out
    }

    /// The app's pipe: the one the session's environment names, else the first ancestor's that has one.
    static func connect(env: [String: String], ancestors: [DWORD]) -> HANDLE? {
        var names: [String] = []
        if let s = env["SOLANUM_SOCKET"], !s.isEmpty { names.append(s) }
        names += ancestors.map(Projects.pipeName(for:))
        for name in names {
            let w = wide(name)
            for _ in 0..<20 {
                let h = w.withUnsafeBufferPointer {
                    CreateFileW($0.baseAddress, DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE), 0, nil, DWORD(OPEN_EXISTING), 0, nil)
                }
                if let h, h != INVALID_HANDLE_VALUE { return h }
                // Every instance busy answering someone: wait for the next.
                guard GetLastError() == DWORD(ERROR_PIPE_BUSY) else { break }
                _ = w.withUnsafeBufferPointer { WaitNamedPipeW($0.baseAddress, 500) }
            }
        }
        return nil
    }
}

extension Projects {
    /// `Solanum.exe --claim-check`: the hook, run by Claude Code before an edit in a sharing worker, with the tool call
    /// on stdin. Asks the app; exit 2 with the reason on stderr refuses the edit (Claude Code tells Claude why).
    /// Anything going wrong lets the edit through: the hook must never stop work on its own account.
    /// `Solanum.exe --open-questions`: the hook, run by Claude Code each time you send it a message, as the Mac's: what's
    /// still open in the chat's "Needs you", for Claude; nothing outside Solanum, or with nothing open.
    static func runQuestionsHook() -> Int32 {
        // (Not a project's worker: its questions are its Lead's to take.)
        guard ProcessInfo.processInfo.environment["SOLANUM_PANE_ID"] != nil, (ProcessInfo.processInfo.environment["SOLANUM_WORKER"] ?? "").isEmpty,
              let given = QuestionsHook.input(FileHandle.standardInput.readDataToEndOfFile()),
              let data = ClaudeTranscript.tail(of: given.transcript, bytes: 16 << 20), let folder = AppSettings.folder else { return 0 }
        let closed = ChatQuestions.Closed.read(in: folder)
        let file = given.transcript.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? ""
        let session = file.hasSuffix(".jsonl") ? String(file.dropLast(6)) : file
        guard let note = QuestionsHook.note(transcript: data, prompt: given.prompt, since: closed.since, dismissed: Set(closed.chats[session] ?? [])) else { return 0 }
        print(QuestionsHook.output(note))
        return 0
    }

    static func runClaimHook() -> Int32 {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let call = ProjectClaims.hookInput(input) else { return 0 }
        let env = ProcessInfo.processInfo.environment
        let ancestors = ProjectRelay.ancestors()
        guard let pipe = ProjectRelay.connect(env: env, ancestors: ancestors) else { return 0 }
        defer { CloseHandle(pipe) }
        var args: [String: Any] = ["file": call.file]
        if let cwd = call.cwd { args["cwd"] = cwd }
        Projects.writeAll(ProjectTools.request(tool: "check_claim", args: args, pane: env["SOLANUM_PANE_ID"], ancestors: ancestors.map { Int32(bitPattern: $0) }), to: pipe)
        guard let data = Projects.readLine(pipe), let reply = ProjectTools.parseReply(data), reply.error else { return 0 }
        FileHandle.standardError.write(Data((reply.text + "\n").utf8))
        return 2
    }
}

// MARK: Claude Code's MCP servers

enum ClaudeMCP {
    enum Outcome {
        case ok
        case failed(String)
        /// Test runs don't touch Claude Code's settings.
        case skipped
    }

    enum Status: Equatable {
        case registered
        /// Under that name, but running something else (another Solanum, or a build somewhere else).
        case other(String)
        case missing
        case unknown
    }

    static func command(for server: String) -> String {
        "claude mcp add --scope user \(server) -- \"\(Projects.executable)\" --mcp \(server)"
    }

    /// Whether %USERPROFILE%\.claude.json lists the server for every project (user scope), running this Solanum.
    static func status(_ server: String, done: @escaping (Status) -> Void) {
        let file = WindowsPath.join(Projects.home, ".claude.json"), exe = Projects.executable
        startThread {
            var s = Status.unknown
            if let data = FileManager.default.contents(atPath: file), let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let entry = (j["mcpServers"] as? [String: Any])?[server] as? [String: Any] {
                    let cmd = entry["command"] as? String ?? ""
                    s = ProjectPaths.same(cmd, exe) ? .registered : .other(cmd)
                } else {
                    s = .missing
                }
            }
            TerminalWindow.onAnyWindowThread { done(s) }
        }
    }

    static func register(_ server: String, done: @escaping (Outcome) -> Void) {
        run(["call claude mcp remove --scope user \(server) >nul 2>&1", "call " + command(for: server)], done: done)
    }

    /// In a batch file run by Command Prompt, as a tab would run it, so `claude` is found however it was installed
    /// (claude.exe, or npm's claude.cmd, hence `call`).
    private static func run(_ lines: [String], done: @escaping (Outcome) -> Void) {
        if CommandLine.arguments.contains("--window-test") {
            FileHandle.standardError.write("test run: \(lines.joined(separator: " & "))\n".data(using: .utf8)!)
            return done(.skipped)
        }
        let cmd = ProcessInfo.processInfo.environment["ComSpec"] ?? #"C:\Windows\System32\cmd.exe"#
        let script = WindowsPath.join(Projects.tempFolder, "solanum-claude-mcp.cmd")
        let body = ["@echo off", "where claude >nul 2>&1 || (echo Claude Code ^(the claude command^) isn't installed. 1>&2 & exit /b 127)"] + lines + ["exit /b %errorlevel%"]
        startThread {
            var outcome = Outcome.failed("Couldn't start Command Prompt.")
            let lock = NSLock(), exited = DispatchSemaphore(value: 0)
            var err = Data(), status: Int32 = -1
            if (try? (body.joined(separator: "\r\n") + "\r\n").write(toFile: script, atomically: true, encoding: .utf8)) != nil,
               let p = HiddenProcess(executable: cmd, arguments: ["/d", "/c", script], extraEnvironment: [:]) {
                p.onError = { d in lock.lock(); err.append(d); lock.unlock() }
                p.onExit = { status = $0; exited.signal() }
                if exited.wait(timeout: .now() + 60) == .timedOut {
                    p.terminate()
                    outcome = .failed("claude took too long.")
                } else {
                    lock.lock()
                    let text = String(decoding: err, as: UTF8.self)
                    lock.unlock()
                    let last = text.split(whereSeparator: \.isNewline).last.map(String.init) ?? "claude exited with \(status)."
                    outcome = status == 0 ? .ok : .failed(last)
                }
            }
            TerminalWindow.onAnyWindowThread { done(outcome) }
        }
    }
}
