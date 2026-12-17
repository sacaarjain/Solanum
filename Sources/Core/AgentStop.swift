import Foundation

// Stopping Claude Code for good: Esc stops what it's doing, but with messages in its queue (or a notice of its own) it goes
// straight on with those, so one Esc isn't always the end of it. Esc is pressed until it's stayed stopped a moment, and
// never while it's stopped: a second Esc then opens its rewind menu. Foundation only: Windows reads it too.

enum AgentStop {
    enum Step: Equatable { case press, wait, stopped, gaveUp }

    static let presses = 5
    /// How long it has to show that it's stopped, after an Esc, and how long it has to stay so.
    static let settle: TimeInterval = 0.7, quiet: TimeInterval = 0.9

    /// What to do now, looked at every tenth of a second or so. `working`: it's at work, or asking something (Esc turns that
    /// down); `sincePress`: since the last Esc.
    static func step(working: Bool, pressed: Int, sincePress: TimeInterval) -> Step {
        if pressed == 0 { return working ? .press : .stopped }
        if !working { return sincePress >= quiet ? .stopped : .wait }
        if sincePress < settle { return .wait }
        return pressed < presses ? .press : sincePress >= settle * 2 ? .gaveUp : .wait
    }
}

/// A side question (/btw): Claude Code answers it in a panel over its box, apart from the conversation, and what's typed goes
/// to the panel while it's up. Read off the screen; the answers in full, from the transcript once it has them.
struct ChatSide: Equatable {
    struct Exchange: Equatable {
        /// nil: scrolled off the top of the panel.
        var question: String?
        var answer = ""
        /// It's still answering.
        var asking = false
        /// `answer` is all of it, as Markdown (else what the panel shows of it, its lines as they're broken there).
        var whole = false
    }
    var exchanges: [Exchange] = []
    /// Lines of it above and below what the panel shows.
    var above = 0
    var below = 0
    /// The rest of it's being read (ChatSidePanel).
    var loading = false

    /// The panel's last line of keys ("│   esc to go back · ctrl+x c/f/s to copy/fork/send · …", as much of it as fits): a
    /// quick look for whether it's up.
    static func isFoot(_ row: String) -> Bool {
        guard row.contains("esc to ") else { return false }
        let t = row.drop { $0 == " " || $0 == "\u{a0}" }
        guard t.first == "│" else { return false }
        let keys = t.dropFirst().drop { $0 == " " || $0 == "\u{a0}" }
        return keys.hasPrefix("esc to go back") || keys.hasPrefix("esc to stop")
    }

    /// Whether it's up on this screen: what's pasted then goes in it, as another side question.
    static func isUp(_ rows: [String]) -> Bool { rows.contains(where: isFoot) && read(rows) != nil }

    /// What the panel shows: its lines, how many more are above and below them, and how wide it is.
    struct Shown: Equatable {
        var lines: [String] = []
        var above = 0
        var below = 0
        var width = 0
    }

    static func read(_ rows: [String]) -> ChatSide? {
        shown(rows).map { ChatSide(exchanges: exchanges($0.lines, width: $0.width), above: $0.above, below: $0.below) }
    }

    static func shown(_ rows: [String]) -> Shown? {
        guard let foot = rows.lastIndex(where: isFoot), let top = rows[..<foot].lastIndex(where: { trim($0).hasPrefix("╭") }), foot - top > 2 else { return nil }
        let inside = rows[(top + 1)..<foot].map { r -> String in
            var t = Substring(r.replacingOccurrences(of: "\u{a0}", with: " ")).drop { $0 == " " }
            guard t.hasPrefix("│") else { return "" }
            t = t.dropFirst()
            if t.hasPrefix(" ") { t = t.dropFirst() }
            while let c = t.last, c == " " || c == "│" { t.removeLast() }
            return String(t)
        }
        // Its own box is the last line, under a rule; what's over that is the questions and answers.
        guard let rule = inside.lastIndex(where: { $0.count > 10 && $0.allSatisfy { $0 == "─" } }) else { return nil }
        var out = Shown(width: trim(rows[top]).count)
        for l in inside[..<rule] { if let more = scrolled(trim(l)) { (out.above, out.below) = more } else { out.lines.append(l) } }
        return out
    }

    /// The questions and answers in the panel's lines, those it broke to fit its `width` made whole again.
    static func exchanges(_ lines: [String], width: Int = 0) -> [Exchange] {
        var out: [Exchange] = [], now: Exchange?, inAnswer = false, before = ""
        // Broken there: its first word wouldn't have fitted on the line before (borders and their room are about 8).
        func goesOn(_ l: String, _ t: String) -> Bool {
            guard width > 30, !before.isEmpty, !t.isEmpty, let word = t.split(separator: " ").first, before.count + 1 + word.count > width - 8 else { return false }
            if ["- ", "• ", "* ", "#", "```", "| ", "│"].contains(where: t.hasPrefix) { return false }
            return !(word.last == "." && word.dropLast().allSatisfy(\.isNumber))
        }
        func close() {
            guard var e = now else { return }
            e.answer = e.answer.trimmingCharacters(in: .newlines)
            out.append(e)
            now = nil
        }
        for l in lines {
            let t = trim(l)
            defer { before = t.isEmpty ? "" : l }
            if l.hasPrefix("❯ ") {
                close()
                now = Exchange(question: String(l.dropFirst(2)))
                inAnswer = false
            } else if l.hasPrefix("⏺") || l.hasPrefix("●") {
                if now == nil { now = Exchange() }
                now?.answer = trim(String(l.dropFirst()))
                inAnswer = true
            } else if t.hasSuffix("Answering…"), t.count < 16 {
                now?.asking = true
            } else if inAnswer || now == nil {
                if now == nil { if t.isEmpty { continue }; now = Exchange(); inAnswer = true }
                if now?.answer.isEmpty == false, goesOn(l, t) { now?.answer += " " + t } else { now?.answer += "\n" + (l.hasPrefix("  ") ? String(l.dropFirst(2)) : l) }
            } else if !t.isEmpty {
                let so = now?.question ?? ""
                now?.question = so + " " + t  // A long question, on its next line.
            }
        }
        close()
        return out
    }

    /// With the answers the transcript has in full in place of what's on screen.
    func filled(from kept: [(question: String, answer: String)]) -> ChatSide {
        func plain(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }
        var out = self
        // Scrolled, the panel holds only some of them: all of one thread's show when its last is this one's.
        if above + below > 0, let last = exchanges.last(where: { $0.question != nil })?.question, let i = kept.lastIndex(where: { plain($0.question) == plain(last) }),
           !exchanges.contains(where: \.asking) {
            out.exchanges = kept[...i].map { Exchange(question: $0.question, answer: $0.answer, whole: true) }
            (out.above, out.below) = (0, 0)
            return out
        }
        for i in out.exchanges.indices where !out.exchanges[i].asking {
            guard let q = out.exchanges[i].question, let k = kept.last(where: { plain($0.question) == plain(q) }) else { continue }
            out.exchanges[i].answer = k.answer
            out.exchanges[i].whole = true
        }
        return out
    }

    private static func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces) }

    /// "↑ 14 · ↓ 47 more", "↓ 48 more", "↑ 56 more".
    private static func scrolled(_ t: String) -> (Int, Int)? {
        guard t.hasSuffix(" more"), t.hasPrefix("↑ ") || t.hasPrefix("↓ ") else { return nil }
        func n(_ mark: Character) -> Int { t.firstIndex(of: mark).map { Int(t[t.index(after: $0)...].drop { $0 == " " }.prefix { $0.isNumber }) ?? 0 } ?? 0 }
        return (n("↑"), n("↓"))
    }
}

/// All of a side question's panel, put together from what it shows as it's scrolled: it says how many lines are above and
/// below, so each one's place is known. (The transcript has the answers only once Claude's turn ends.)
struct ChatSidePanel {
    enum Scroll: Equatable { case up, down }

    private var lines: [String?] = []
    private var width = 0
    private var last = ChatSide.Shown()

    /// What it shows now.
    mutating func add(_ s: ChatSide.Shown) {
        let total = s.above + s.lines.count + s.below
        // Wrapped anew, or another panel: nothing read so far is where it was.
        if s.width != width || total < lines.count || differs(s) { lines = [] }
        width = s.width
        if total != lines.count {
            // Longer: an answer came, or another question. What's before the last one read stays as it was.
            if let q = lines.lastIndex(where: { $0?.hasPrefix("❯ ") == true }) { lines.removeSubrange(q...) } else { lines = [] }
            lines += Array(repeating: nil, count: max(0, total - lines.count))
        }
        for (i, l) in s.lines.enumerated() { lines[s.above + i] = l }
        last = s
    }

    /// Whether what's there isn't what was read at the same places (but for a line or two: one turns while it answers).
    private func differs(_ s: ChatSide.Shown) -> Bool {
        guard s.above + s.lines.count + s.below == lines.count else { return false }
        let known = s.lines.indices.filter { lines[s.above + $0] != nil }
        return known.filter { lines[s.above + $0] != s.lines[$0] }.count > max(2, known.count / 2)
    }

    /// Which way to scroll it for what hasn't been read: nil with all of it read, or while it's still answering.
    var next: Scroll? {
        guard lines.contains(where: { $0 == nil }), !ChatSide.exchanges(last.lines).contains(where: \.asking) else { return nil }
        return lines[..<min(last.above, lines.count)].contains { $0 == nil } ? .up : .down
    }

    /// The questions and answers: all of them once they've been read, else what it shows.
    var side: ChatSide {
        let all = lines.compactMap { $0 }
        if all.count == lines.count { return ChatSide(exchanges: ChatSide.exchanges(all, width: width)) }
        return ChatSide(exchanges: ChatSide.exchanges(last.lines, width: width), above: last.above, below: last.below)
    }
}
