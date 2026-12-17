import Foundation
import WinSDK

/// Which conversation the Codex in a tab is on, and the files it's among (the Mac's CodexSessions). What a process has open
/// isn't Windows' to say, so it goes by the window title Codex sets, with the conversation's name in it, and when it was
/// started (Core's CodexScreen.pick).
enum CodexTabs {
    private struct Known {
        var pid: DWORD = 0
        var id: String?
        var title: String?
        var checked = Date.distantPast
        var began = Date.distantPast
        /// Its title has had a conversation's name in it.
        var named = false
    }
    /// By the tab's shell.
    private static var known: [DWORD: Known] = [:]

    /// %CODEX_HOME%, else %USERPROFILE%\.codex.
    static let files: CodexFiles = {
        let env = ProcessInfo.processInfo.environment
        return .at(env["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? (env["USERPROFILE"] ?? NSHomeDirectory()) + "\\.codex")
    }()

    /// nil on one with nothing said in it, which isn't kept.
    static func conversation(of pane: TerminalPane) -> (id: String, files: CodexFiles)? {
        let shell = pane.shellProcessID
        guard pane.sshArguments == nil, shell != 0 else { return nil }
        var k = known[shell] ?? Known()
        // Its title without what turns in it, so it's looked into when the name changes, and every few seconds.
        let title = pane.terminal.title, name = CodexScreen.name(inTitle: title)
        if name == k.title, Date().timeIntervalSince(k.checked) < (k.id == nil ? 1 : 5) { return k.id.map { ($0, files) } }
        guard let pid = ProcessTree.descendants(of: shell).first(where: { AgentKind.detect(name: $0.name, path: "", args: []) == .codex })?.pid else { return nil }
        if pid != k.pid {
            k = Known(pid: pid)
            k.began = AgentTasks.startTime(of: pid) ?? Date()
        }
        k.title = name
        k.checked = Date()
        if name != nil { k.named = true }
        let running = Set(ProcessTree.all().map(\.pid))
        known = known.filter { running.contains($0.key) && running.contains($0.value.pid) }
        // (However each writes the folder: either slash, any case, or as a device's path.)
        func key(_ folder: String) -> String { FilePlaces.key(folder.hasPrefix("\\\\?\\") ? String(folder.dropFirst(4)) : folder) }
        let seen = CodexScreen.Seen(title: title, current: k.id, named: k.named, began: k.began, cwd: key(pane.terminal.cwd ?? ""),
                                    taken: Set(known.filter { $0.key != shell }.compactMap(\.value.id)))
        k.id = CodexScreen.pick(seen, threads: files.named(), recent: files.recent, folder: { files.folder($0).map(key) }, forked: files.forked)
        known[shell] = k
        return k.id.map { ($0, files) }
    }
}
