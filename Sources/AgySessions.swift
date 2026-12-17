import Foundation

/// Which conversation the Antigravity (agy) in a pane is on: the one whose database it has open
/// (~/.gemini/antigravity-cli/conversations/<id>.db), else as Core's AgyFiles.pick has it (its title, its folder's latest).
enum AgySessions {
    static let files = AgyFiles(home: NSHomeDirectory() + "/.gemini/antigravity-cli")
    private static var known: [pid_t: (id: String?, at: Date, title: String?)] = [:]

    static func id(of pane: TerminalView) -> String? {
        guard pane.remote == nil, let pid = pane.pty?.foregroundPID else { return nil }
        let title = pane.terminal.title
        if let k = known[pid], k.title == title, Date().timeIntervalSince(k.at) < 2 { return k.id }
        let open = CodexSessions.openFiles(group: pid).compactMap { p -> String? in
            guard p.contains("/antigravity-cli/conversations/"), p.hasSuffix(".db") else { return nil }
            return String(p.split(separator: "/").last!.dropLast(3))
        }
        let id = files.pick(open: open, title: title, folder: PTYProcess.directory(of: pid) ?? pane.currentDirectory ?? "")
        for (p, _) in known where kill(p, 0) != 0 { known[p] = nil }
        known[pid] = (id, Date(), title)
        return id
    }
}
