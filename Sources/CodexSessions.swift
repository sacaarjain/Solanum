import Foundation

// Which conversation a Codex running here is on, and where it's kept (Core/CodexScreen.swift decides, from what's found
// here). A Codex on its own holds its conversation's lock open, so its open files say; one that talks to Codex's shared
// server (how it starts by default) holds nothing, and its window's title, with the conversation's name, says instead.

enum CodexSessions {
    // Two panes often share a directory. Only replace the default --last
    // command, and never put unvalidated session data into a shell command.
    static func resuming(_ command: String, session: String) -> String {
        guard command == AgentKind.codex.defaultContinueCommand,
              let id = UUID(uuidString: session), id.uuidString.lowercased() == session.lowercased() else { return command }
        return "codex resume " + id.uuidString.lowercased()
    }

    private struct Known {
        var id: String?
        var title: String?
        var checked = Date.distantPast
        var home = ""
        var began = Date.distantPast
        var resumed: String?
        /// Its title has had a conversation's name in it.
        var named = false
    }
    private static var known: [pid_t: Known] = [:]

    /// The conversation of the Codex in `pane`, if it's on one that's kept (one nothing's been said in isn't), and the
    /// files it's among.
    static func conversation(of pane: TerminalView) -> (id: String, files: CodexFiles)? {
        guard let id = id(of: pane), let pid = pane.pty?.foregroundPID, let k = known[pid] else { return nil }
        return (id, CodexFiles.at(k.home))
    }

    private static func id(of pane: TerminalView) -> String? {
        guard pane.remote == nil, let pid = pane.pty?.foregroundPID else { return nil }
        var k = known[pid] ?? begin(pid)
        let title = pane.terminal.title
        // Its title without what turns in it, so it's looked into when the name changes, and every few seconds.
        let name = CodexScreen.name(inTitle: title)
        if name == k.title, Date().timeIntervalSince(k.checked) < (k.id == nil ? 1 : 5) { return k.id }
        k.title = name
        k.checked = Date()
        if name != nil { k.named = true }
        let files = CodexFiles.at(k.home)
        for (p, _) in known where kill(p, 0) != 0 { known[p] = nil }
        let seen = CodexScreen.Seen(title: title, held: held(by: pid), current: k.id, named: k.named, resumed: k.resumed, began: k.began,
                                    cwd: PTYProcess.directory(of: pid) ?? pane.currentDirectory ?? "", taken: Set(known.filter { $0.key != pid }.compactMap(\.value.id)))
        let id = CodexScreen.pick(seen, threads: name == nil || seen.held.count == 1 ? [] : files.named(), recent: files.recent, folder: files.folder, forked: files.forked)
        k.id = id.flatMap { files.path($0) == nil ? nil : $0 }
        known[pid] = k
        return k.id
    }

    private static func begin(_ pid: pid_t) -> Known {
        var k = Known()
        k.home = PTYProcess.environment("CODEX_HOME", of: pid) ?? NSHomeDirectory() + "/.codex"
        var info = proc_bsdinfo()
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 {
            k.began = Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
        }
        // "codex resume <id>": the one it opens on.
        let args = PTYProcess.arguments(of: pid)
        if let i = args.firstIndex(of: "resume") { k.resumed = args[(i + 1)...].first { CodexFiles.began($0) != nil } }
        return k
    }

    /// The conversations whose locks the Codex in front has open: itself, or one a wrapper started (npm's runs it under node).
    private static func held(by group: pid_t) -> [String] {
        openFiles(group: group).compactMap { path in
            guard path.contains("/thread-writer-locks/"), path.hasSuffix(".lock") else { return nil }
            let id = String(path.split(separator: "/").last!.dropLast(5))
            return CodexFiles.began(id) != nil ? id : nil
        }
    }

    /// The files the processes of a foreground group have open (an agent, or a wrapper's and the agent it runs).
    static func openFiles(group: pid_t) -> [String] {
        var pids = [pid_t](repeating: 0, count: 64)
        let n = proc_listpgrppids(group, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return ([group] + pids.prefix(max(0, min(Int(n), pids.count))).filter { $0 > 0 && $0 != group }).flatMap(files(of:))
    }

    private static func files(of pid: pid_t) -> [String] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride + 8)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.stride))
        guard got > 0 else { return [] }
        var found: [String] = []
        for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout<vnode_fdinfowithpath>.size)) > 0 else { continue }
            found.append(withUnsafeBytes(of: &info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) })
        }
        return found
    }
}
