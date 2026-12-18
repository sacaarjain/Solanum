import Foundation

// "Needs you" reminded to Claude: a Claude Code hook (UserPromptSubmit) run each time you send it a message, which puts what's
// still open in the bar beside your message, for Claude only, so it checks off (settle_questions) those the message answers
// or decides, even in passing. It's worked out from the conversation's own transcript, as the bar is (ChatWorkers), so it
// needs no word with the app. Sessions Solanum starts (a project's Lead) get it in their --settings; one started some other
// way, once the user's put it in their Claude Code settings (Settings › Claude Code). Foundation only: Windows has it too.

enum QuestionsHook {
    /// The switch the hook command is run with.
    static let flag = "--open-questions"

    /// What's still open in a conversation's bar, from the end of its transcript, less what `prompt` settles by itself; and
    /// the note for Claude about them. nil when nothing is.
    static func note(transcript: Data, prompt: String, since: String, dismissed: Set<String>) -> String? {
        let log = ChatLog(questionsSince: since)
        log.feed(transcript)
        let read = ChatWorkerReader().read(log.items, given: [:], busy: false, dismissed: dismissed, stay: log.questionsFrom ?? .max)
        var open = read.asks.filter { $0.kind == .question }
        let settled = ChatQuestions.answered(by: prompt, open)
        open.removeAll { settled.contains($0.id) }
        guard !open.isEmpty else { return nil }
        let list = open.map { a in "- " + (a.worker.map { $0 + ": " } ?? "") + a.text.split(whereSeparator: \.isNewline).joined(separator: " ") }
        return "[Solanum] Still open in the user's \"Needs you\" bar:\n" + list.joined(separator: "\n")
            + "\nIf the user's message answers or decides any of these, outright or in passing, call \(ChatQuestions.tool) first thing with a few words of each. Leave the rest."
    }

    /// What the hook prints for Claude Code.
    static func output(_ note: String) -> String {
        let j: [String: Any] = ["hookSpecificOutput": ["hookEventName": "UserPromptSubmit", "additionalContext": note]]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: j)) ?? Data(), as: UTF8.self)
    }

    /// What Claude Code gives the hook on stdin: the transcript's path and the message sent.
    static func input(_ data: Data) -> (transcript: String, prompt: String)? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let path = j["transcript_path"] as? String, !path.isEmpty else { return nil }
        return (path, j["prompt"] as? String ?? "")
    }

    // MARK: In Claude Code's settings

    /// The command Claude Code runs for it (quoted as the claims hook's is: Claude Code runs hooks through a POSIX shell, on
    /// Windows too).
    static func command(executable: String) -> String { "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "' " + flag }

    /// The hook as settings have it, run as `command`.
    static func entry(_ command: String) -> [String: Any] { ["hooks": [["type": "command", "command": command, "timeout": 10]]] }

    /// Whether settings have it (any command with the flag, wherever Solanum is now).
    static func isIn(_ settings: [String: Any]) -> Bool {
        ((settings["hooks"] as? [String: Any])?["UserPromptSubmit"] as? [[String: Any]] ?? []).contains(where: isOurs)
    }

    private static func isOurs(_ group: [String: Any]) -> Bool {
        (group["hooks"] as? [[String: Any]] ?? []).contains { ($0["command"] as? String)?.contains(flag) == true }
    }

    /// Settings with it (one of it, run as `command`), or without it: everything else in them as it was.
    static func setting(_ settings: [String: Any], on: Bool, command: String) -> [String: Any] {
        var s = settings
        var hooks = s["hooks"] as? [String: Any] ?? [:]
        var groups = (hooks["UserPromptSubmit"] as? [[String: Any]] ?? []).filter { !isOurs($0) }
        if on { groups.append(entry(command)) }
        hooks["UserPromptSubmit"] = groups.isEmpty ? nil : groups
        s["hooks"] = hooks.isEmpty ? nil : hooks
        return s
    }

    static func selfTest(_ check: (String, Bool, String) -> Void) {
        let say = { (id: String, t: String) in #"{"type":"assistant","uuid":"\#(id)","message":{"content":[{"type":"text","text":"\#(t)"}]}}"# }
        let told = #"{"type":"attachment","uuid":"m","attachment":{"type":"mcp_instructions_delta","addedBlocks":["… call settle_questions first thing …"]}}"#
        let chat = Data(([told, say("a", "Done. Should I start phase 2 of the check?"), #"{"type":"user","uuid":"u","message":{"content":"thanks"}}"#,
                          say("b", "Noted. Is it OK to close both tabs?")].joined(separator: "\n") + "\n").utf8)
        let n = note(transcript: chat, prompt: "let's also do phase 2", since: "", dismissed: [])
        check("questions hook: what's open, for Claude", n?.contains("- Should I start phase 2 of the check?") == true && n?.contains("- Is it OK to close both tabs?") == true
              && n?.contains("call settle_questions") == true, n ?? "nil")
        check("questions hook: nothing open, nothing said", note(transcript: chat, prompt: "yes to both", since: "", dismissed: []) == nil
              && note(transcript: Data((say("c", "All done.") + "\n").utf8), prompt: "ok", since: "", dismissed: []) == nil, "")
        let out = (try? JSONSerialization.jsonObject(with: Data(output("x").utf8))) as? [String: Any]
        check("questions hook: its output", (out?["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String == "x", "")
        let mine: [String: Any] = ["model": "opus", "hooks": ["UserPromptSubmit": [["hooks": [["type": "command", "command": "other"]]]], "Stop": [["hooks": []]]]]
        let on = setting(mine, on: true, command: "'/A/Solanum' --open-questions"), again = setting(on, on: true, command: "'/B/Solanum' --open-questions")
        let off = setting(again, on: false, command: "")
        check("questions hook: put in Claude Code's settings and taken out, the rest kept", isIn(on) && !isIn(mine) && !isIn(off) && on["model"] as? String == "opus"
              && ((again["hooks"] as? [String: Any])?["UserPromptSubmit"] as? [[String: Any]])?.count == 2
              && (off as NSDictionary).isEqual(to: mine) && setting(["a": 1], on: false, command: "").keys.sorted() == ["a"], "\(off)")
    }
}
