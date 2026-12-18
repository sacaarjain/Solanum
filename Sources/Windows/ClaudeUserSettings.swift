import Foundation

/// The user's own Claude Code settings (%USERPROFILE%\.claude\settings.json), where Solanum can put its hook reminding Claude
/// of what's open in "Needs you" (Core's QuestionsHook), as the Mac's ClaudeSettings. Only that hook is added or taken out.
enum ClaudeSettings {
    static var file: URL {
        URL(fileURLWithPath: (ProcessInfo.processInfo.environment["USERPROFILE"] ?? NSHomeDirectory()) + "\\.claude\\settings.json")
    }
    /// For tests: not the user's.
    nonisolated(unsafe) static var testing = false

    private static func read() -> [String: Any]? {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        if data.allSatisfy({ $0 == 32 || $0 == 10 || $0 == 13 || $0 == 9 }) { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static var hasQuestionsHook: Bool { !testing && (read().map(QuestionsHook.isIn) ?? false) }

    /// Puts the hook in, or takes it out; the problem when it can't be done, else nil.
    @discardableResult
    static func setQuestionsHook(_ on: Bool) -> String? {
        guard !testing else { return nil }
        guard let settings = read() else { return "Solanum couldn't read \\(file.path) (it isn't plain JSON), so it left it alone." }
        let next = QuestionsHook.setting(settings, on: on, command: QuestionsHook.command(executable: Projects.executable))
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: next, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
            return nil
        } catch {
            return "Solanum couldn't write \\(file.path): \\(error.localizedDescription)"
        }
    }
}
