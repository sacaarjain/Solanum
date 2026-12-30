import Foundation

// What Codex shows on its screen and in its window's title, read for the chat, and which of its conversations a running
// Codex is on. Foundation only: Windows reads it too.

enum CodexScreen {
    /// What its box says with nothing typed in it.
    static let placeholder = "Ask Codex to do anything"

    // Codex uses the same keys for several distinct transcript controls.
    enum TranscriptMode: Equatable {
        case latest, copying, browsing

        static func read(_ footer: String) -> Self? {
            let hint = footer.trimmingCharacters(in: .whitespaces).lowercased()
            guard !hint.hasPrefix("›") else { return nil }
            if hint.contains("esc clear") && hint.contains("copy") || hint.hasPrefix("selecting text") { return .copying }
            if hint.contains("esc latest") || hint.contains("back to bottom · esc") { return .latest }
            if hint.hasPrefix("browsing transcript") || hint.contains("↵ rewind") { return .browsing }
            return nil
        }
    }

    static func transcriptMode(_ rows: [String]) -> TranscriptMode? {
        rows.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }).flatMap(TranscriptMode.read)
    }

    // Ctrl-U only clears what precedes the cursor. Ctrl-K also clears
    // the suffix, with a separate keystroke for each line break.
    static func clearDraft(_ text: String) -> String {
        let count = text.split(separator: "\n", omittingEmptySubsequences: false).count * 2
        return String(repeating: "\u{0b}", count: count) + String(repeating: "\u{15}", count: count)
    }

    static func hasAttachment(_ text: String) -> Bool {
        text.contains("[Image #") || text.contains("[Pasted Content ") || text.contains("[Pasted text #")
    }

    static func pageOpen(_ rows: [String]) -> Bool {
        guard let foot = rows.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?.lowercased(),
              !foot.trimmingCharacters(in: .whitespaces).hasPrefix("›") else { return false }
        return foot.contains("esc close") || foot.contains("esc to close")
    }

    // The default status line begins with a model and effort, then the folder.
    static func modelLabel(_ rows: [String]) -> String? {
        for row in rows {
            let value = row.trimmingCharacters(in: .whitespaces)
            guard value.lowercased().hasPrefix("gpt-"), let end = value.range(of: " · ") else { continue }
            let name = String(value[..<end.lowerBound])
            if name.count <= 60 { return name }
        }
        return nil
    }

    static func page(_ rows: [String]) -> ChatAsk.Question? {
        guard pageOpen(rows) else { return nil }
        var card = ChatAsk.Question(kind: .other, title: "Codex has a page open", context: "Press Esc to close it or switch to Terminal to use it.", options: [])
        if let header = rows.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(">_ Session status") }) {
            card.title = "Session status"
            card.text = rows.dropFirst(header + 1).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.lowercased().contains("esc close") }
        }
        return card
    }

    /// What's typed in its box: from its "›" down to the cursor's row. nil when it's empty.
    static func promptBox(_ rows: [String], cursorRow: Int) -> String? {
        guard hasPrompt(rows, cursorRow: cursorRow),
              let start = (max(0, cursorRow - 40)...cursorRow).reversed().first(where: { rows[$0].hasPrefix("›") }) else { return nil }
        var lines = rows[start...cursorRow].map { $0.hasPrefix("›") || $0.hasPrefix("  ") ? String($0.dropFirst(2)) : $0 }
        while let l = lines.last, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        let text = lines.map { l in String(l.reversed().drop { $0 == " " }.reversed()) }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text == placeholder ? nil : text
    }

    /// Its box is on screen, to type in: a menu or a page of its own isn't in its place.
    static func hasPrompt(_ rows: [String], cursorRow: Int) -> Bool {
        guard rows.indices.contains(cursorRow), !pageOpen(rows) else { return false }
        if let mode = transcriptMode(rows), mode != .latest { return false }
        return rows[max(0, cursorRow - 40)...cursorRow].contains { $0.hasPrefix("›") } && !asks(rows)
    }

    /// A menu of its own is up, with its keys under it ("Press enter to confirm or esc to cancel", "enter select · esc back").
    static func asks(_ rows: [String]) -> Bool {
        menuFooter(in: rows.indices) { rows[$0] } != nil
    }

    // A narrow terminal can wrap the key hints over two rows. Match whole keys
    // so text like "center description" doesn't turn a draft into a menu.
    static func menuFooter(in range: Range<Int>, text: (Int) -> String) -> Int? {
        func keys(_ hint: String) -> [Substring] {
            hint.hasPrefix("›") ? [] : hint.lowercased().split { !$0.isLetter && !$0.isNumber }
        }
        for end in range.reversed() {
            let hint = text(end).trimmingCharacters(in: .whitespaces)
            if hint.isEmpty { continue }
            guard TranscriptMode.read(hint) == nil else { return nil }
            let last = keys(hint)
            guard last.contains("esc") else { return nil }
            if last.contains("enter") { return end }
            guard end > range.lowerBound, keys(text(end - 1).trimmingCharacters(in: .whitespaces)).contains("enter") else { return nil }
            return end - 1
        }
        return nil
    }

    /// Its busy line ("• Working (3s • esc to interrupt) · 1 background terminal running · /ps to view"), tidied: "Working 3s".
    static func busy(_ rows: [String]) -> String? {
        rows.last { $0.hasPrefix("• ") && $0.contains("esc to interrupt)") }.map(ChatCards.busy)
    }

    // A delayed Return belongs to the composer or the exact menu we navigated.
    static func blocksSubmission(_ rows: [String]) -> Bool {
        pageOpen(rows) || menuFooter(in: rows.indices, text: { rows[$0] }) != nil
    }

    static func canConfirm(_ original: ChatAsk.Question, at index: Int, rows: [String]) -> Bool {
        guard var live = question(rows), live.options.firstIndex(where: { $0.selected }) == index,
              live.options.count == original.options.count else { return false }
        // Moving the highlight changes nav keys and selected flags only.
        for i in live.options.indices {
            let option = live.options[i]
            guard option.key.hasPrefix("nav:"), option.label == original.options[i].label,
                  option.detail == original.options[i].detail else { return false }
        }
        live.options = original.options
        return live == original
    }

    // Only these Codex menus can be backed out of to send a draft.
    // An approval or an ordinary multiple-choice question must stay open.
    enum ModelStep: Int {
        case model = 1, effort, advanced
    }

    static func modelStep(_ rows: [String], question: ChatAsk.Question?) -> ModelStep? {
        guard let q = question, q.kind == .choice, !q.options.isEmpty,
              let footer = menuFooter(in: rows.indices, text: { rows[$0] }),
              rows[footer...].joined(separator: " ").lowercased().contains("back"),
              let selected = rows[..<footer].lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("› ") }) else { return nil }
        for row in rows[..<selected].reversed() {
            let title = row.trimmingCharacters(in: .whitespaces)
            if title.hasPrefix("›") || title.hasPrefix("•") || title.hasSuffix("?") { break }
            if title == "Select Model and Effort" { return .model }
            if title.hasPrefix("Select Reasoning Level for ") { return .effort }
            if title == "Advanced Reasoning" { return .advanced }
        }
        return nil
    }

    // MARK: Its questions

    /// What it asks before doing something, its sentence and what it wants to do.
    private static let actions = [("run the following command", "run a command"), ("make the following edits", "edit files"), ("grant these permissions", "use more permissions"),
                                  ("network access", "use the network"), ("allow the", "use a tool")]

    /// The question on its screen, for a card: what it wants to do and the command, or a question of its own with its options.
    static func question(_ rows: [String]) -> ChatAsk.Question? {
        guard let footer = menuFooter(in: rows.indices, text: { rows[$0] }),
              let read = ChatAsk.question(Array(rows[..<footer])),
              read.question.options.contains(where: { $0.selected }) else { return nil }
        var q = read.question
        // What's above the options, up to a gap of two rows (the conversation, or Codex's banner, is over that).
        var lines: [String] = [], blank = 0
        for r in rows[..<read.start].reversed() {
            let t = r.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { blank += 1; continue }
            if !lines.isEmpty, blank > 1 || r.first != " " { break }
            if !lines.isEmpty, blank == 1 { lines.insert("", at: 0) }
            lines.insert(t, at: 0)
            blank = 0
        }
        let yesOrNo = q.options.first?.label.lowercased().hasPrefix("yes") == true
        // (The numbers' keys are said after them: "Yes, proceed (y)".)
        q.options = q.options.map { o in
            var o = o, label = o.label
            // One too long for its row goes on under it: an answer's all its own words, with nothing explained.
            if yesOrNo, !o.detail.isEmpty { label += " " + o.detail; o.detail = "" }
            if let r = label.range(of: #"\s*\((?:[a-z]|esc|enter)\)$"#, options: .regularExpression) { label.removeSubrange(r) }
            // An option and what it means are in columns of their own.
            let cols = label.components(separatedBy: "  ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let detail = (cols.dropFirst() + [o.detail].filter { !$0.isEmpty }).joined(separator: " ")
            return ChatAsk.Option(key: o.key, label: cols.first ?? label, detail: detail, selected: o.selected)
        }
        let title = lines.first { $0.hasSuffix("?") } ?? ""
        q.title = title
        q.text = lines.filter { !$0.isEmpty }
        let command = lines.firstIndex { $0.hasPrefix("$ ") }
        guard command != nil || actions.contains(where: { title.lowercased().contains($0.0) }) && q.options.first?.label.lowercased().hasPrefix("yes") == true else {
            q.kind = .choice
            if title.isEmpty {
                // A menu of its own: what it's of, and what it says of that.
                q.title = q.text.first ?? ""
                q.context = q.text.dropFirst().joined(separator: " ")
            }
            return q
        }
        q.kind = .permission
        q.action = actions.first { title.lowercased().contains($0.0) }?.1 ?? "run a command"
        if let c = command {
            // A long command goes on over the rows under it.
            let whole = lines[c...].prefix { !$0.isEmpty }
            q.code = [whole.joined(separator: " ").dropFirst(2).trimmingCharacters(in: .whitespaces)]
        }
        q.context = lines.first { $0.hasPrefix("Reason: ") }.map { String($0.dropFirst(8)) } ?? ""
        return q
    }

    // MARK: Which conversation it's on

    /// A conversation's name in its window's title: "⠙ Fix the login | Shop" → "Fix the login"; nil before it has one
    /// (the title is the folder's name then).
    static func name(inTitle title: String?) -> String? {
        guard var t = title else { return nil }
        if t.hasPrefix("["), let r = t.range(of: "Action Required | ") { t = String(t[r.upperBound...]) }
        t = AgentKind.withoutStatusGlyph(t)
        guard let bar = t.range(of: " | ", options: .backwards) else { return nil }
        let name = t[..<bar.lowerBound].trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    struct Thread: Equatable {
        let id: String
        var name = ""
    }

    /// The conversations by name, latest first, as Codex keeps them (session_index.jsonl: a line each time one's named).
    static func threads(index: Data) -> [Thread] {
        var recent: [Thread] = [], seen = Set<String>()
        for raw in index.split(separator: 10).reversed() {
            guard let r = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any], let id = r["id"] as? String else { continue }
            if seen.insert(id).inserted { recent.append(Thread(id: id, name: r["thread_name"] as? String ?? "")) }
        }
        return recent
    }

    /// What's known of a running Codex, to tell which conversation it's on.
    struct Seen {
        var title: String?
        /// The conversations it has open itself (none when Codex's shared server does), which can be more than the one it
        /// shows: the one it was on before /new, its own agents'.
        var held: [String] = []
        /// The one it was last on, and whether its title has had a conversation's name in it.
        var current: String?
        var named = false
        /// The one it was started on ("codex resume <id>"), when it was started, and where it runs.
        var resumed: String?
        var began = Date.distantPast
        var cwd = ""
        /// Those other Codexes here are on.
        var taken = Set<String>()
    }

    /// The conversation a Codex is on; nil on a new one, with nothing said in it. The one it holds, when that's one; else by
    /// its title's name: the one it was on, unless that's been forked (a fork has its name), or the latest of the name in its
    /// folder. A title with no names in it (it's the user's to set) leaves the latest begun there since it was started.
    static func pick(_ c: Seen, threads: [Thread], recent: () -> [String], folder: (String) -> String?, forked: (String) -> String?) -> String? {
        if c.held.count == 1 { return c.held[0] }
        let name = name(inTitle: c.title)
        if let name {
            let cut = name.hasSuffix("…") || name.hasSuffix("...")
            let stem = cut ? String(name.dropLast(name.hasSuffix("…") ? 1 : 3)) : name
            var pool = threads.filter { cut ? $0.name.hasPrefix(stem) : $0.name == name }.map(\.id).filter { folder($0) != nil }
            if c.held.isEmpty {
                if !c.cwd.isEmpty { pool = pool.filter { folder($0) == c.cwd } }
            } else {
                pool = pool.filter(c.held.contains)
            }
            let free = pool.filter { !c.taken.contains($0) }
            if let now = c.current, pool.contains(now) { return free.first { forked($0) == now } ?? now }
            // A title can be shared by several sessions. An explicit
            // resume takes precedence over the index's most recent match.
            if let resumed = c.resumed, c.current == nil, pool.contains(resumed) { return resumed }
            if let id = free.first { return id }
            // Just named, and not in Codex's list yet.
            if let now = c.current, c.held.contains(now) { return now }
        }
        if !c.held.isEmpty { return c.held.max() }
        if name == nil, c.named { return nil }
        if let r = c.resumed, folder(r) != nil { return r }
        return recent().first { id in CodexFiles.began(id).map { $0 >= c.began.addingTimeInterval(-2) } == true && !c.taken.contains(id) && folder(id) == c.cwd }
    }
}
