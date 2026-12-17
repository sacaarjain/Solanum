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

    static func read(_ rows: [String]) -> ChatSide? {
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
        var side = ChatSide(), now: Exchange?, inAnswer = false
        func close() {
            guard var e = now else { return }
            e.answer = e.answer.trimmingCharacters(in: .newlines)
            side.exchanges.append(e)
            now = nil
        }
        for l in inside[..<rule] {
            let t = trim(l)
            if let more = scrolled(t) { (side.above, side.below) = more; continue }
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
                now?.answer += "\n" + (l.hasPrefix("  ") ? String(l.dropFirst(2)) : l)
            } else if !t.isEmpty {
                let so = now?.question ?? ""
                now?.question = so + " " + t  // A long question, on its next line.
            }
        }
        close()
        return side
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
