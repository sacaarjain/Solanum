import Foundation

// The questions Claude leaves with you, until they're settled: "Needs you", over a chat's box. Everything about them is in
// the conversation's own transcript, read anew each time, so there's no list of them to fall out of step with it: what was
// asked (ChatWorkers.questions), what you said since, and what Claude checked off (the settle_questions tool, a call like
// any other there). Only those you closed by hand are kept apart, by conversation (Closed). Foundation only: Windows reads
// it too.

enum ChatQuestions {
    static let tool = "settle_questions"

    /// Whether a transcript's record says this Claude knows of the tool: what its servers told it as it began (or as they
    /// connected), the tool itself when that comes later, or a call of it.
    static func told(_ r: [String: Any]) -> Bool {
        switch r["type"] as? String {
        case "attachment":
            guard let a = r["attachment"] as? [String: Any] else { return false }
            switch a["type"] as? String {
            case "mcp_instructions_delta": return (a["addedBlocks"] as? [String])?.contains { $0.contains(tool) } == true
            case "deferred_tools_delta": return (a["addedNames"] as? [String])?.contains { $0.hasSuffix("__" + tool) } == true
            default: return false
            }
        case "assistant":
            return ((r["message"] as? [String: Any])?["content"] as? [[String: Any]])?.contains { ($0["name"] as? String)?.hasSuffix("__" + tool) == true } == true
        default: return false
        }
    }

    /// The question a short message answers in the question's own words ("blinking line in text box", to "was it the mouse
    /// pointer, or the blinking line in the text box?"): nearly all it says is in that one, and in no other as much.
    private static func inItsWords(_ message: String, _ open: [ChatWorkers.Ask]) -> String? {
        guard !message.contains("?"), message.split(whereSeparator: \.isWhitespace).count <= 12 else { return nil }
        let said = ChatWorkers.contentWords(message)
        guard said.count >= 2 else { return nil }
        let best = open.map { ($0.id, Double(said.intersection(ChatWorkers.contentWords($0.text)).count) / Double(said.count)) }.filter { $0.1 >= 0.8 }.sorted { $0.1 > $1.1 }
        return best.count > 1 && best[0].1 == best[1].1 ? nil : best.first?.0
    }

    /// Which of `asks` a message of yours settles by itself; the rest wait for Claude to say. A few words of yes or no are
    /// to the one question just asked; with several, only "all" or "both" says which. So does one in the question's own words. (One quoting a question, or sent to
    /// one worker, is ChatWorkers.waiting's.)
    static func answered(by message: String, _ asks: [ChatWorkers.Ask]) -> Set<String> {
        // A plan is answered in words as with its buttons.
        let plans = Set(asks.filter { $0.kind == .plan }.map(\.id)), open = asks.filter { $0.kind == .question }
        guard let last = open.last else { return plans }
        let words = message.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") }.map { $0.replacingOccurrences(of: "’", with: "'") }
        guard let first = words.first, yesNo.contains(first) || ["go ahead", "do it", "do that", "please do", "just do", "sounds good", "go for"].contains(words.prefix(2).joined(separator: " ")) else {
            return inItsWords(message, open).map { plans.union([$0]) } ?? plans
        }
        let short = words.count <= 12
        if short, words.contains(where: { ["all", "both", "everything"].contains($0) }) { return plans.union(open.map(\.id)) }
        let latest = open.filter { $0.item == last.item }
        guard latest.count == 1, short || ChatWorkers.contentWords(message).intersection(ChatWorkers.contentWords(last.text)).count >= 2 else { return plans }
        return plans.union([last.id])
    }

    private static let yesNo: Set<String> = ["yes", "yeah", "yep", "yup", "ya", "y", "sure", "ok", "okay", "no", "nope", "nah", "n", "not", "don't", "absolutely", "definitely", "correct", "right"]

    /// What a settle_questions call checks off: a few words of each question, or nil for all of them.
    static func settles(_ input: [String: Any]) -> [String]? {
        if input["all"] as? Bool == true { return nil }
        if let one = input["questions"] as? String { return [one] }
        return (input["questions"] as? [Any] ?? []).compactMap { $0 as? String }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Which of `asks` those words are of (nil: all of them), and the words that are of none.
    static func matching(_ said: [String]?, _ asks: [ChatWorkers.Ask]) -> (ids: Set<String>, unknown: [String]) {
        let open = asks.filter { $0.kind == .question }
        guard let said else { return (Set(open.map(\.id)), []) }
        var ids = Set<String>(), unknown: [String] = []
        for s in said {
            if let a = open.last(where: { ChatQuotes.quotes(s, $0.text) || ChatQuotes.quotes($0.text, s) }) { ids.insert(a.id); continue }
            // In other words: the one most of them are in.
            let words = ChatWorkers.contentWords(s)
            let best = open.map { a in (a.id, words.isEmpty ? 0 : Double(words.intersection(ChatWorkers.contentWords(a.text)).count) / Double(words.count)) }.max { $0.1 < $1.1 }
            if let best, best.1 >= 0.5 { ids.insert(best.0) } else { unknown.append(s) }
        }
        return (ids, unknown)
    }

    /// The tool's answer: what's off the list, what wasn't found on it, and what's left. `asks` nil: this chat isn't read
    /// here now (it's in its terminal), so it's only taken note of.
    static func reply(_ said: [String]?, _ asks: [ChatWorkers.Ask]?) -> String {
        guard let asks else { return "Noted." }
        let (ids, unknown) = matching(said, asks)
        func list(_ l: [ChatWorkers.Ask]) -> String { l.map { "- " + $0.text.split(whereSeparator: \.isNewline).joined(separator: " ") }.joined(separator: "\n") }
        let open = asks.filter { $0.kind == .question }, left = open.filter { !ids.contains($0.id) }
        var out = ids.isEmpty ? "Nothing checked off." : "Checked off \(ids.count == 1 ? "1 question" : "\(ids.count) questions")."
        if !unknown.isEmpty { out += " None of the open ones is: " + unknown.map { "\"\($0)\"" }.joined(separator: ", ") + "." }
        out += left.isEmpty ? " None are open now." : "\nStill open for the user:\n" + list(left)
        return out
    }

    // MARK: Kept

    /// The questions closed by hand, by conversation, and since when questions stay until they're settled: before that (a
    /// conversation from before Solanum did this) your next message was the end of them. A small file of the config folder's.
    struct Closed: Codable, Equatable {
        /// As the transcripts write it: 2026-12-17T03:43:22.000Z.
        var since: String
        var chats: [String: [String]] = [:]
        /// The conversations in `chats`, the latest last: the oldest go first.
        var order: [String] = []
        static let most = 300

        static func file(in config: URL) -> URL { config.appendingPathComponent("chat-questions.json") }

        static func read(in config: URL, now: Date = Date()) -> Closed {
            if let d = try? Data(contentsOf: file(in: config)), let c = try? JSONDecoder().decode(Closed.self, from: d) { return c }
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let c = Closed(since: f.string(from: now))
            c.write(in: config)
            return c
        }

        func write(in config: URL) {
            try? FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
            try? JSONEncoder().encode(self).write(to: Self.file(in: config), options: .atomic)
        }

        mutating func set(_ ids: Set<String>, for chat: String) {
            order.removeAll { $0 == chat }
            if ids.isEmpty { chats[chat] = nil; return }
            chats[chat] = ids.sorted()
            order.append(chat)
            while order.count > Self.most { chats[order.removeFirst()] = nil }
        }
    }
}
