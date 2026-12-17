import Foundation

// What Codex shows on its screen and in its window's title, read for the chat, and which of its conversations a running
// Codex is on. Foundation only: Windows reads it too.

enum CodexScreen {
    /// What its box says with nothing typed in it.
    static let placeholder = "Ask Codex to do anything"

    /// What's typed in its box: from its "›" down to the cursor's row. nil when it's empty.
    static func promptBox(_ rows: [String], cursorRow: Int) -> String? {
        guard rows.indices.contains(cursorRow),
              let start = (max(0, cursorRow - 40)...cursorRow).reversed().first(where: { rows[$0].hasPrefix("›") }) else { return nil }
        var lines = rows[start...cursorRow].map { $0.hasPrefix("›") || $0.hasPrefix("  ") ? String($0.dropFirst(2)) : $0 }
        while let l = lines.last, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        let text = lines.map { l in String(l.reversed().drop { $0 == " " }.reversed()) }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text == placeholder ? nil : text
    }

    /// Its box is on screen, to type in: a menu or a page of its own isn't in its place.
    static func hasPrompt(_ rows: [String], cursorRow: Int) -> Bool {
        guard rows.indices.contains(cursorRow) else { return false }
        return rows[max(0, cursorRow - 40)...cursorRow].contains { $0.hasPrefix("›") } && !asks(rows)
    }

    /// A menu of its own is up, with its keys under it ("Press enter to confirm or esc to cancel", "enter select · esc back").
    static func asks(_ rows: [String]) -> Bool {
        guard let foot = rows.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?.lowercased() else { return false }
        return foot.contains("enter") && foot.contains("esc")
    }

    /// Its busy line ("• Working (3s • esc to interrupt) · 1 background terminal running · /ps to view"), tidied: "Working 3s".
    static func busy(_ rows: [String]) -> String? {
        rows.last { $0.hasPrefix("• ") && $0.contains("esc to interrupt)") }.map(ChatCards.busy)
    }

    // MARK: Its questions

    /// What it asks before doing something, its sentence and what it wants to do.
    private static let actions = [("run the following command", "run a command"), ("make the following edits", "edit files"), ("grant these permissions", "use more permissions"),
                                  ("network access", "use the network"), ("allow the", "use a tool")]

    /// The question on its screen, for a card: what it wants to do and the command, or a question of its own with its options.
    static func question(_ rows: [String]) -> ChatAsk.Question? {
        guard asks(rows), let read = ChatAsk.question(rows) else { return nil }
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
        var order: [String] = [], names: [String: String] = [:]
        for raw in index.split(separator: 10) {
            guard let r = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any], let id = r["id"] as? String else { continue }
            order.removeAll { $0 == id }
            order.append(id)
            names[id] = r["thread_name"] as? String ?? ""
        }
        return order.reversed().map { Thread(id: $0, name: names[$0] ?? "") }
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
                let here = pool.filter { folder($0) == c.cwd }
                if !here.isEmpty { pool = here }
            } else {
                pool = pool.filter(c.held.contains)
            }
            let free = pool.filter { !c.taken.contains($0) }
            if let now = c.current, pool.contains(now) { return free.first { forked($0) == now } ?? now }
            if let id = free.first ?? pool.first { return id }
            // Just named, and not in Codex's list yet.
            if let now = c.current, c.held.contains(now) { return now }
        }
        if !c.held.isEmpty { return c.held.max() }
        if name == nil, c.named { return nil }
        if let r = c.resumed, folder(r) != nil { return r }
        return recent().first { id in CodexFiles.began(id).map { $0 >= c.began.addingTimeInterval(-2) } == true && !c.taken.contains(id) && folder(id) == c.cwd }
    }
}
