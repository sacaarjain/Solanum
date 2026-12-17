import Foundation

// The chat's text rules, drawing-free (Windows' chat view lays its text out with these; see Sources/Windows/Chat*.swift):
// words and where lines wrap, tables' column widths, and where a bottom-aligned conversation sits as it scrolls.
// Foundation only: Windows reads it too.

enum ChatText {
    /// A run of text: `start` to `end` in characters, the newline after it (if any) not counted.
    struct Line: Equatable {
        var start: Int
        var end: Int
    }

    /// The words of a line of text, each with the spaces after it (so they're drawn one after another as they are).
    static func words(_ s: String) -> [String] {
        var out: [String] = [], current = ""
        var inSpace = false
        for ch in s {
            if ch == " " { inSpace = true } else if inSpace {
                out.append(current)
                current = ""
                inSpace = false
            }
            current.append(ch)
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// Where `text` breaks into lines `width` wide: at each newline, and between words where the next won't fit (the
    /// spaces after a word may hang past the edge). A word wider than the line on its own is broken between characters.
    /// Each line is a range of characters; an empty text is one empty line. `first`: how much of the first line's taken by
    /// something before its words.
    static func wrap(_ text: String, width: Float, first: Float = 0, measure: (String) -> Float) -> [Line] {
        var lines: [Line] = []
        var at = 0, taken = first
        for paragraph in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let chars = Array(paragraph)
            var lineStart = at, x = taken, i = 0
            for word in words(String(paragraph)) {
                let n = word.count
                let trimmed = word.hasSuffix(" ") ? String(word.reversed().drop { $0 == " " }.reversed()) : word
                let w = measure(trimmed)
                if x > taken, x + w > width {
                    lines.append(Line(start: lineStart, end: at + i))
                    lineStart = at + i
                    x = 0
                    taken = 0
                }
                if x == taken, w > width - taken, trimmed.count > 1 {
                    // Too wide for a line of its own: as many characters as fit on each.
                    var piece = "", pieceStart = i
                    for (k, ch) in trimmed.enumerated() {
                        if !piece.isEmpty, measure(piece + String(ch)) > width - taken {
                            lines.append(Line(start: at + pieceStart, end: at + i + k))
                            piece = ""
                            pieceStart = i + k
                            taken = 0
                        }
                        piece.append(ch)
                    }
                    lineStart = at + pieceStart
                    x = taken + measure(piece) + (n > trimmed.count ? measure(String(chars[(i + trimmed.count)..<(i + n)])) : 0)
                } else {
                    x += n > trimmed.count ? measure(word) : w
                }
                i += n
            }
            lines.append(Line(start: lineStart, end: at + chars.count))
            at += chars.count + 1
            taken = 0
        }
        return lines
    }

    /// Which of `lines` a character offset is on (the caret at a line's end is on that line, not the next).
    static func line(of offset: Int, in lines: [Line]) -> Int {
        for (k, l) in lines.enumerated() where offset <= l.end { if offset >= l.start { return k } }
        return max(lines.count - 1, 0)
    }

    /// A table's columns in `room`: each as wide as its widest cell (`natural`), and never narrower than its widest
    /// piece that can't be broken (`floors`). Too wide together, those that fit a fair share keep their width (settled
    /// narrowest first, as each that fits leaves the others more), and the rest share what's left by how wide they'd be,
    /// down to that piece; their text wraps, as GitHub's does.
    static func columnWidths(natural: [Float], floors: [Float], room: Float) -> [Float] {
        var widths = zip(natural, floors).map { max($0, $1) }
        guard widths.reduce(0, +) > room else { return widths }
        let count = widths.count
        var fixed = Set<Int>(), left = room
        while true {
            let open = (0..<count).filter { !fixed.contains($0) }
            guard !open.isEmpty, let i = open.min(by: { widths[$0] < widths[$1] }), widths[i] <= left / Float(open.count) else { break }
            fixed.insert(i)
            left -= widths[i]
        }
        while true {
            let open = (0..<count).filter { !fixed.contains($0) }, wanted = open.reduce(Float(0)) { $0 + widths[$1] }
            guard !open.isEmpty else { break }
            let share = { (i: Int) in (left * widths[i] / max(wanted, 1)).rounded(.down) }
            if let pinned = open.first(where: { share($0) < floors[$0] }) {
                widths[pinned] = floors[pinned]
                fixed.insert(pinned)
                left -= floors[pinned]
                continue
            }
            for i in open { widths[i] = share(i) }
            break
        }
        return widths
    }

    /// Where a conversation `content` tall starts, in a view `view` tall, scrolled `fromBottom` up from its end: short,
    /// it sits at the bottom by the box; long, its end is at the bottom less what's scrolled. 0 is the view's top.
    static func top(content: Float, view: Float, fromBottom: Float) -> Float {
        guard content > view else { return view - content }
        return view - content + min(max(fromBottom, 0), content - view)
    }

    /// How far up from the end it can go.
    static func maxScroll(content: Float, view: Float) -> Float { max(0, content - view) }

    /// Where a list `count` long scrolled from `top`, showing `rows`, should start so `selected` is in view.
    static func reveal(_ selected: Int, top: Int, rows: Int, count: Int) -> Int {
        var t = top
        if selected < t { t = selected } else if selected >= t + rows { t = selected - rows + 1 }
        return max(0, min(t, max(0, count - rows)))
    }

    /// The plan card's reason for a worker: its own `why`, else its task's first sentence.
    static func why(_ w: ChatPlan.Worker) -> String {
        if !w.why.isEmpty { return w.why }
        let t = w.task.split(separator: "\n").first.map(String.init) ?? ""
        return t.range(of: ". ").map { String(t[..<$0.lowerBound]) } ?? t
    }

    /// Where a planned worker works, as its chip on the plan card says it: its own worktree and the branch it will be
    /// on ("own worktree · solanum/fix-login"), a folder that's there
    /// already ("in app-auth"), or the Lead's folder ("Lead's folder · Sources/Export/**").
    static func planChip(_ w: ChatPlan.Worker, in p: ChatPlan) -> (own: Bool, text: String) {
        if !w.folder.isEmpty { return (true, "in " + (w.folder.split(separator: "/").last.map(String.init) ?? w.folder)) }
        if p.ownWorktree(w) { return (true, "own worktree · solanum/" + w.name) }
        return (false, "Lead's folder" + (w.files.isEmpty ? "" : " · " + w.files.joined(separator: ", ")))
    }

    /// The plan card's line under its title: "2 workers, 1 kept here · with a handoff of 3 lines".
    static func planSubtitle(_ p: ChatPlan) -> String {
        let n = p.workers.count
        return "\(n) worker\(n == 1 ? "" : "s")" + (p.keep.isEmpty ? "" : ", 1 kept here")
            + (p.handoff.isEmpty ? "" : " · with a handoff of \(p.handoff.split(separator: "\n").count) lines")
    }

    /// The box's hint, for what's going on, as the Mac's: a worker's pane, Claude busy, a plan to answer. `about`: a worker's
    /// pill is in the box.
    static func placeholder(worker: String?, menu: Bool, page: Bool = false, busy: Bool, waiting: Bool, awaitingPlan: Bool, about: Bool = false, codex: Bool = false, name: String = "Claude") -> String {
        if page { return "Keys go to Claude Code's page above. Esc closes it" }
        if let w = worker { return "Message \(w) directly (usually you'd ask the Lead)…" }
        if menu { return "↑ ↓ to move, Return to pick, Esc to close Claude Code's menu" }
        if busy, codex { return "Add to what Codex is doing…" }
        if busy { return waiting ? "Press ↑ to edit queued messages" : "Queue a message for when \(name) stops…" }
        if awaitingPlan { return "Or reply: \"go\", \"keep it all here\"…" }
        return about ? ChatFocus.placeholder : codex ? "Message Codex…" : "Message \(name)…"
    }

    // MARK: Turns: each of your messages and what came after it, until your next

    /// Your messages' ids, oldest first.
    static func turnIDs(_ items: [ChatItem]) -> [String] {
        items.compactMap { if case .user = $0.kind { return $0.id } else { return nil } }
    }

    /// Your message's text.
    static func prompt(_ id: String, in items: [ChatItem]) -> String? {
        items.first { $0.id == id }.flatMap { if case .user(let t) = $0.kind { return t } else { return nil } }
    }

    /// What Claude said after your message, before your next.
    static func response(after id: String, in items: [ChatItem]) -> String {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return "" }
        var out: [String] = []
        for item in items[(i + 1)...] {
            if case .user = item.kind { break }
            if case .assistant(let t) = item.kind { out.append(t) }
        }
        return out.joined(separator: "\n\n")
    }

    /// How many items follow your message before your next (what folding it hides).
    static func followers(of id: String, in items: [ChatItem]) -> Int {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return 0 }
        return items[(i + 1)...].prefix { if case .user = $0.kind { return false } else { return true } }.count
    }

    /// Ctrl+↑ (-1) and Ctrl+↓ (1) from the turn picked: the one before or after it; from none, ↑ picks the latest and ↓
    /// nothing; past the latest, none (back at the end).
    static func step(_ ids: [String], from picked: String?, by d: Int) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let p = picked, let i = ids.firstIndex(of: p) else { return d < 0 ? ids.last : nil }
        let j = i + d
        return j >= ids.count ? nil : ids[max(0, j)]
    }

    /// "⋯ 3 messages hidden", under a folded turn's message.
    static func foldedLabel(_ n: Int) -> String { "⋯ \(n) message\(n == 1 ? "" : "s") hidden" }

    /// The conversation as text: each message, the tool calls in a line (Copy Conversation).
    static func transcript(_ items: [ChatItem]) -> String {
        items.map { item -> String in
            switch item.kind {
            case .user(let t): return "❯ " + t
            case .assistant(let t): return t
            case .tools(let calls): return "(" + ChatLog.groupSummary(calls) + ")"
            case .brief(let t): return "Brief: " + t
            case .solanum(let t): return t
            case .notice(let t): return "— " + t + " —"
            case .output(let t): return "⎿ " + t
            case .plan(let p): return "Plan: " + p.workers.map { "\($0.name): \($0.task)" }.joined(separator: "\n") + (p.keep.isEmpty ? "" : "\nKept here: " + p.keep)
            case .started(let names): return "Started " + names.joined(separator: ", ")
            }
        }.joined(separator: "\n\n")
    }
}
