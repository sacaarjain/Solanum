import AppKit

/// The user's own Claude Code settings (~/.claude/settings.json), where Solanum can put its hook reminding Claude of what's
/// open in "Needs you" (QuestionsHook), so every Claude Code started in Solanum gets it, not only those it starts itself.
/// Only that hook is added or taken out; the rest of the file stays as it is.
enum ClaudeSettings {
    static var file: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json") }

    private static func read() -> [String: Any]? {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        if data.allSatisfy({ $0 == 32 || $0 == 10 || $0 == 13 || $0 == 9 }) { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Whether they have it (read when asked: the user may take it out by hand).
    static var hasQuestionsHook: Bool { Headless.active ? false : read().map(QuestionsHook.isIn) ?? false }

    /// Puts the hook in, or takes it out. The problem when it can't be done (the file isn't JSON Solanum can read, or
    /// can't be written), else nil.
    static func setQuestionsHook(_ on: Bool) -> String? {
        guard !Headless.active else { return nil }
        guard let settings = read() else { return "Solanum couldn't read \(file.path) (it isn't plain JSON), so it left it alone." }
        let exe = Bundle.main.executablePath ?? "/Applications/Solanum.app/Contents/MacOS/Solanum"
        let next = QuestionsHook.setting(settings, on: on, command: QuestionsHook.command(executable: exe))
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: next, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
            return nil
        } catch {
            return "Solanum couldn't write \(file.path): \(error.localizedDescription)"
        }
    }
}
