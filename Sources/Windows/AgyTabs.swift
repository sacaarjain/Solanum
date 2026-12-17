import Foundation

/// Which conversation the Antigravity (agy) in a tab is on: what a process has open isn't Windows' to say, so it goes by the
/// window title it sets, with the conversation's title in it, else its folder's latest (Core's AgyFiles.pick).
enum AgyTabs {
    static let files = AgyFiles(home: (ProcessInfo.processInfo.environment["USERPROFILE"] ?? NSHomeDirectory()) + "\\.gemini\\antigravity-cli")
    private static var known: [UInt32: (id: String?, at: Date, title: String?)] = [:]

    static func conversation(of pane: TerminalPane) -> String? {
        let shell = pane.shellProcessID
        guard pane.sshArguments == nil, shell != 0 else { return nil }
        let title = pane.terminal.title
        if let k = known[shell], k.title == title, Date().timeIntervalSince(k.at) < 2 { return k.id }
        let id = files.pick(open: nil, title: title, folder: pane.terminal.cwd ?? "")
        known[shell] = (id, Date(), title)
        return id
    }
}
