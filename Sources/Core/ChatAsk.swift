import Foundation

// What Claude Code shows in its prompt's place, read for the chat. Either Claude asks something (a permission prompt,
// its AskUserQuestion menu, another menu it brings up itself), which the chat draws as a card at the end of the
// conversation; or it's a menu the user opened from the box (a "/" command's: /model, /mcp, /config…), which the chat
// draws over the box, where the typing that opened it is.
// Foundation only: Windows reads it too.

enum ChatAsk {
    struct Option: Equatable {
        /// What picks it: its number, or for a menu without numbers "nav:<from>:<to>" (see ChatLog.question).
        let key: String
        let label: String
        /// What's written under it (an AskUserQuestion option's description).
        var detail = ""
        var selected = false
    }

    struct Question: Equatable {
        enum Kind: Equatable {
            /// A permission prompt: allow or deny something Claude wants to do.
            case permission
            /// AskUserQuestion: Claude's own question, each option with what it means.
            case choice
            /// Another menu Claude Code put up by itself, or nothing to read (options empty).
            case other
        }
        var kind: Kind
        /// For a permission: what Claude wants to do ("run a command", "edit AuthStore.swift"); nil when its prompt
        /// doesn't say (then `title` is its question).
        var action: String?
        /// The question in its own words ("Which auth method should the app use?"); empty when there's none to show.
        var title: String
        /// The command or file, for a code box.
        var code: [String] = []
        /// What it said besides (a command's description).
        var context = ""
        /// AskUserQuestion's header chip ("Auth method").
        var header = ""
        var options: [Option]
        /// The lines above the options as on screen, for a question read no other way.
        var text: [String] = []

        /// Whether words typed in the box can be the answer ("Type something.", "No, and tell Claude what to do…").
        var takesWords: Bool {
            options.contains { o in
                let l = o.label.lowercased()
                return l.hasPrefix("type something") || l == "other" || l.contains("tell claude what to do") || l.contains("tell codex what to do")
            }
        }
    }

    enum Shown: Equatable {
        /// Claude asks: a card in the conversation.
        case question(Question)
        /// A menu the user opened: over the box.
        case menu(ChatLog.ScreenMenu)
    }

    /// What Claude Code shows in place of its prompt, from its screen's rows. `waiting`: Claude Code reads as waiting
    /// on the user (a menu with its keys under it). `fromCommand`: the user just sent a "/" command from the chat.
    /// nil when it's showing neither (its prompt is there, or it's at work).
    static func read(_ rows: [String], waiting: Bool, fromCommand: Bool) -> Shown? {
        let menu = ChatLog.screenMenu(rows)
        guard waiting || menu != nil else { return nil }
        guard let q = question(rows) else { return menu.map { .menu($0) } }
        // Claude's own prompts show as theirs whatever was sent before; anything else after a "/" command is its menu.
        if q.question.kind != .other { return .question(q.question) }
        let command = fromCommand || typedCommand(rows, above: q.start)
        if command, let menu { return .menu(menu) }
        if !command, q.question.title.isEmpty, let menu, !waiting { return .menu(menu) }
        return .question(q.question)
    }

    /// The question on screen, read for its card, and the row its options start on.
    static func question(_ rows: [String]) -> (question: Question, start: Int)? {
        guard let base = ChatLog.question(rows) else { return nil }
        let clean = rows.map(cleaned)
        var options = base.options.map { Option(key: $0.key, label: $0.label, selected: $0.selected) }
        // Where each option is, and what's written under it, further in than its number.
        var rowsOf: [Int] = []
        if options.first.map({ !$0.key.hasPrefix("nav:") }) == true {
            var at = clean.count - 1
            for o in options.reversed() {
                guard let r = (0...max(0, at)).reversed().first(where: { optionNumber(clean[$0]) == o.key }) else { break }
                rowsOf.insert(r, at: 0)
                at = r - 1
            }
        } else {
            var at = clean.count - 1
            for o in options.reversed() {
                guard let r = (0...max(0, at)).reversed().first(where: { clean[$0].hasSuffix(o.label) }) else { break }
                rowsOf.insert(r, at: 0)
                at = r - 1
            }
        }
        let start: Int
        if rowsOf.count == options.count {
            start = rowsOf[0]
            if !options[0].key.hasPrefix("nav:") {
                let boxless = rows.map(unboxed)
                for (n, r) in rowsOf.enumerated() {
                    let col = boxless[r].firstIndex(where: { $0.isNumber }).map { boxless[r].distance(from: boxless[r].startIndex, to: $0) } ?? 0
                    let end = n + 1 < rowsOf.count ? rowsOf[n + 1] : min(clean.count, r + 4)
                    var detail: [String] = []
                    for d in (r + 1)..<max(r + 1, end) {
                        let line = boxless[d]
                        guard let first = line.firstIndex(where: { $0 != " " }) else { break }
                        let t = clean[d]
                        guard line.distance(from: line.startIndex, to: first) > col, !t.allSatisfy({ "─╌-".contains($0) }) else { break }
                        detail.append(t)
                    }
                    options[n].detail = detail.joined(separator: " ")
                }
            }
        } else {
            start = clean.lastIndex(where: { !$0.isEmpty }) ?? 0
        }

        // What's above the options, from the line across at its top (or 40 rows up).
        let top = max(0, (rows[..<start].lastIndex(where: isRule) ?? (start - 41)) + 1)
        let above = Array(clean[top..<start])
        let asked = above.last { $0.hasSuffix("?") }
        let labels = options.map { $0.label.lowercased() }
        var q = Question(kind: .other, title: asked ?? "", options: options, text: base.text)

        if let h = above.firstIndex(where: { ChatCards.actions[$0] != nil }), let verb = ChatCards.actions[above[h]] {
            // A permission prompt: its header ("Bash command", "Edit file"), then what it's on.
            q.kind = .permission
            let body = above[(h + 1)...].filter { !$0.isEmpty && $0 != asked && !$0.allSatisfy({ "─╌-".contains($0) }) }
            switch above[h] {
            case "Edit file", "Create file", "Write file", "Read file", "Notebook edit":
                let path = body.first(where: isPath) ?? asked.flatMap(fileInQuestion)
                let name = path.map { String($0.split(separator: "/").last ?? Substring($0)) }
                q.action = name.map { (verb.split(separator: " ").first.map(String.init) ?? verb) + " " + $0 } ?? verb
                q.code = path.map { [$0] } ?? []
            default:
                q.action = verb
                q.code = body.first.map { [$0] } ?? []
                q.context = body.dropFirst().joined(separator: " · ")
            }
            return (q, start)
        }
        if above.contains(where: { $0.contains("☐") || $0.contains("☒") || $0.contains("✔ Submit") })
            || labels.contains(where: { $0.hasPrefix("type something") || $0.hasPrefix("chat about this") }) {
            // AskUserQuestion: its header chip, the question, options each with what it means.
            q.kind = .choice
            if let chip = above.first(where: { $0.contains("☐") || $0.contains("☒") }) {
                let after = chip.drop { $0 != "☐" && $0 != "☒" }.dropFirst().drop { $0 == " " }
                q.header = String(after.prefix { $0 != "✔" && $0 != "☐" && $0 != "☒" && $0 != "→" }).trimmingCharacters(in: .whitespaces)
                if let r = q.header.range(of: "  ") { q.header = String(q.header[..<r.lowerBound]) }
            }
            if q.title.isEmpty {
                q.title = above.last { !$0.isEmpty && !$0.contains("☐") && !$0.contains("☒") && !$0.contains("✔ Submit") } ?? ""
            }
            return (q, start)
        }
        if labels.first?.hasPrefix("yes") == true, labels.contains(where: { $0.hasPrefix("no") }) {
            // Yes or no to something Claude wants to do, without a header saying what ("Allow Claude to fetch x?").
            q.kind = .permission
        }
        return (q, start)
    }

    /// The menu follows a "/" command typed in Claude Code: the last thing typed above it ("❯ /model").
    static func typedCommand(_ rows: [String], above start: Int) -> Bool {
        let top = rows[..<min(start, rows.count)].lastIndex(where: isRule) ?? start
        guard let typed = rows[..<min(top, rows.count)].lastIndex(where: { r in
            let t = r.replacingOccurrences(of: "\u{a0}", with: " ")
            return (t.hasPrefix("❯ ") || t.hasPrefix("> ")) && optionNumber(cleaned(t)) == nil
        }) else { return false }
        let t = rows[typed].replacingOccurrences(of: "\u{a0}", with: " ")
        return t.dropFirst(2).hasPrefix("/")
    }

    // MARK: Pieces

    private static let numbered = try? NSRegularExpression(pattern: #"^([❯›●▶>]\s*)?(\d+)[.)]\s+\S"#)

    /// An option's number ("2" for "❯ 2. Yes"), or nil for another line.
    private static func optionNumber(_ line: String) -> String? {
        guard let m = numbered?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)), let r = Range(m.range(at: 2), in: line) else { return nil }
        return String(line[r])
    }

    private static func unboxed(_ row: String) -> String {
        var s = row.replacingOccurrences(of: "\u{a0}", with: " ")
        for ch in ["│", "╭", "╮", "╰", "╯", "┃"] { s = s.replacingOccurrences(of: ch, with: " ") }
        return s
    }

    private static func cleaned(_ row: String) -> String {
        var s = unboxed(row)
        s = s.replacingOccurrences(of: "─", with: " ")
        return s.trimmingCharacters(in: .whitespaces)
    }

    private static func isRule(_ row: String) -> Bool {
        let t = row.trimmingCharacters(in: .whitespaces)
        return t.count > 10 && t.allSatisfy { $0 == "─" }
    }

    /// A file's path on a line of its own: no spaces, with a folder or an extension.
    private static func isPath(_ s: String) -> Bool {
        !s.contains(" ") && (s.contains("/") || s.contains(".")) && !s.hasSuffix("?")
    }

    /// "Do you want to make this edit to AuthStore.swift?" → "AuthStore.swift".
    private static func fileInQuestion(_ q: String) -> String? {
        guard let last = q.dropLast().split(separator: " ").last else { return nil }
        let s = String(last)
        return isPath(s) ? s : nil
    }
}
