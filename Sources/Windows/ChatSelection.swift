import CCanvas
import Foundation

// Selecting text in the conversation, and its turns, as on the Mac (ChatTurns.swift there). A drag across the
// conversation selects its words (a double-click one of them), Ctrl+C copies them. A turn is one of your messages and
// what came after it, until your next: a click on your message picks its turn, outlined with "Prompt 2 of 3";
// Ctrl+↑ and Ctrl+↓ go from turn to turn (while the box is one line); Ctrl+J lists them to jump to; Ctrl+Shift+C copies
// the prompt, Ctrl+Alt+C what Claude said; Ctrl+Shift+E folds the turn behind "⋯ 3 messages hidden", and the
// palette's Collapse All and Expand All do every one. The rules that don't draw are Core's ChatText.

/// A piece of the conversation as placed by the last frame: an item (or the notes around them), its ops, and where it
/// sits from the conversation's top.
struct ChatPlaced {
    let id: String
    let ops: [ChatOp]
    let y: Float
    let h: Float
    /// One of your messages (a click on its bubble picks its turn).
    var user = false
    /// Whose each stretch of it is, from its top (the line at the chat's left edge).
    var threads: [ChatThread] = []
    /// Where each block of the Lead's words that shows is.
    var parts: [ChatPart] = []
    /// Only some of it shows (the chat's on one worker).
    var partial = false
    /// Coming in: how much lower than its place it's drawn, and how faded.
    var shift: Float = 0
    var opacity: Float = 1
    /// The one worker all of it is about, if it is.
    var worker: String? {
        guard let first = threads.first?.worker, threads.allSatisfy({ $0.worker == first }) else { return nil }
        return first
    }
    /// Whose the block at `y` from its top is.
    func worker(at y: Float) -> String? { threads.first { y < $0.maxY }?.worker }
    /// Where your message's bubble is, from the piece's top left.
    var bubble: UIRect? {
        for op in ops { if case let .bubble(r, _, _, _, _, _, _, _) = op { return r } }
        return nil
    }
}

/// A place in the conversation's text: a piece, one of its text ops, and how many characters into it.
struct ChatSpot: Equatable {
    var piece: String
    var op: Int
    var char: Int
}

extension ChatController {
    /// A run of selectable text: a text op's words, or a line of terminal-font text, where it's drawn (from the
    /// conversation's top).
    private struct Run {
        let op: Int
        let text: String
        let x: Float, y: Float, h: Float
        let pixels: Float
        let flags: Int32
        let mono: Bool
        /// Copied after it: a name's chip leaves out the colon it was written with.
        var after = ""
    }

    private func runs(_ p: ChatPlaced, _ paint: ChatPaint) -> [Run] {
        p.ops.enumerated().compactMap { i, op in
            switch op {
            case let .text(t, r, px, f, _, _): return Run(op: i, text: t, x: r.x, y: p.y + r.y, h: r.height, pixels: px, flags: f, mono: false)
            case let .mono(t, x, y, _, _, _): return Run(op: i, text: t, x: x, y: p.y + y, h: paint.cellHeight, pixels: 0, flags: 0, mono: true)
            case let .chip(name, _, r, tag, _):
                let t = paint.chipText(r, tag: tag)
                return Run(op: i, text: name, x: t.rect.x, y: p.y + r.y, h: r.height, pixels: t.pixels, flags: 1, mono: false, after: tag ? ": " : "")
            default: return nil
            }
        }
    }

    private func width(_ r: Run, _ n: Int, _ paint: ChatPaint) -> Float {
        r.mono ? Float(n) * paint.cellWidth : paint.width(String(r.text.prefix(n)), pixels: r.pixels, flags: r.flags)
    }

    private func order(_ s: ChatSpot) -> (Int, Int, Int) {
        (placedPieces.firstIndex { $0.id == s.piece } ?? -1, s.op, s.char)
    }

    /// The selection, first spot first; nil when nothing's selected.
    private var selectionRange: (lo: ChatSpot, hi: ChatSpot)? {
        guard let a = selAnchor, let h = selHead, a != h else { return nil }
        return order(a) <= order(h) ? (a, h) : (h, a)
    }

    var hasConversationSelection: Bool { selectionRange != nil }

    /// The text at a point of the window, or the nearest to it.
    func spot(atX x: Float, y: Float) -> ChatSpot? {
        guard let paint = paintForInput else { return nil }
        let cx = x - contentOrigin.x, cy = y - contentOrigin.y
        let withText = placedPieces.filter { !runs($0, paint).isEmpty }
        guard let piece = withText.first(where: { cy >= $0.y && cy < $0.y + $0.h }) ?? withText.last(where: { $0.y <= cy }) ?? withText.first else { return nil }
        let rs = runs(piece, paint)
        guard let first = rs.first, let last = rs.last else { return nil }
        func at(_ r: Run) -> ChatSpot {
            var best = 0, bestD = Float.greatestFiniteMagnitude
            for n in 0...r.text.count {
                let d = abs(r.x + width(r, n, paint) - cx)
                if d < bestD { best = n; bestD = d } else { break }
            }
            return ChatSpot(piece: piece.id, op: r.op, char: best)
        }
        let line = rs.filter { cy >= $0.y && cy < $0.y + $0.h }
        if let l0 = line.min(by: { $0.x < $1.x }), let l1 = line.max(by: { $0.x < $1.x }) {
            if let r = line.first(where: { cx >= $0.x && cx < $0.x + width($0, $0.text.count, paint) }) { return at(r) }
            return cx < l0.x ? ChatSpot(piece: piece.id, op: l0.op, char: 0) : ChatSpot(piece: piece.id, op: l1.op, char: l1.text.count)
        }
        if cy < first.y { return ChatSpot(piece: piece.id, op: first.op, char: 0) }
        let above = rs.filter { $0.y <= cy }.max { $0.y < $1.y } ?? last
        return ChatSpot(piece: piece.id, op: above.op, char: above.text.count)
    }

    /// Whether a point of the window is on the conversation's words.
    func isOverConversationText(x: Float, y: Float) -> Bool {
        guard let paint = paintForInput, conversationRect.contains(x, y) else { return false }
        let m = 2 * scale, cx = x - contentOrigin.x, cy = y - contentOrigin.y
        return placedPieces.contains { p in
            cy >= p.y - m && cy < p.y + p.h + m && runs(p, paint).contains {
                cy >= $0.y - m && cy < $0.y + $0.h + m && cx >= $0.x - m && cx < $0.x + width($0, $0.text.count, paint) + m
            }
        }
    }

    /// The characters of a run that the selection covers, if any.
    private func covered(_ r: Run, in pieceID: String, _ sel: (lo: ChatSpot, hi: ChatSpot)) -> Range<Int>? {
        guard let pi = placedPieces.firstIndex(where: { $0.id == pieceID }) else { return nil }
        let lo = order(sel.lo), hi = order(sel.hi)
        guard (pi, r.op) >= (lo.0, lo.1), (pi, r.op) <= (hi.0, hi.1) else { return nil }
        let start = (pi, r.op) == (lo.0, lo.1) ? lo.2 : 0
        let end = (pi, r.op) == (hi.0, hi.1) ? hi.2 : r.text.count
        return start < end ? start..<end : nil
    }

    /// The selection's highlight over a piece drawn at (dx, dy).
    func drawSelection(in p: ChatPlaced, paint: ChatPaint, dx: Float, dy: Float) {
        guard let sel = selectionRange else { return }
        for r in runs(p, paint) {
            guard let c = covered(r, in: p.id, sel) else { continue }
            let x0 = width(r, c.lowerBound, paint), x1 = width(r, c.upperBound, paint)
            paint.fill(UIRect(x: dx + r.x + x0, y: dy + r.y - p.y, width: max(x1 - x0, 2), height: r.h), TerminalPalette.accent, 0.35)
        }
    }

    /// What's selected in the conversation, as text: its lines as drawn, a blank line between messages.
    var selectedConversationText: String? {
        guard let sel = selectionRange else { return nil }
        return said(in: placedPieces) { covered($0, in: $1.id, sel) }
    }

    /// What a reply to one of the Lead's messages quotes: all of it, or with some of it left out, what shows.
    func saidInReply(_ p: ChatPlaced) -> String? {
        guard case .assistant(let t)? = items.first(where: { $0.id == p.id })?.kind else { return nil }
        // (Not Claude's mark.)
        return p.partial ? said(in: [p]) { r, _ in r.op == 0 ? nil : 0..<r.text.count } ?? t : t
    }

    private func said(in pieces: [ChatPlaced], _ part: (Run, ChatPlaced) -> Range<Int>?) -> String? {
        guard let paint = paintForInput else { return nil }
        var out = "", lastPiece: String?, lastY: Float?, lastEnd: Float?
        for p in pieces {
            for r in runs(p, paint) {
                guard let c = part(r, p) else { continue }
                if let lp = lastPiece, lp != p.id { out = out.trimmingTrailingSpaces + "\n\n" }
                else if let ly = lastY, r.y > ly + r.h / 2 { out = out.trimmingTrailingSpaces + "\n" }
                // Apart on one line (a list's number and its text, a table's cells), so apart in words.
                else if let end = lastEnd, r.x > end + 2 * paint.s, out.last != " " { out += " " }
                let whole = c.upperBound == r.text.count
                out += String(Array(r.text)[c]) + (whole ? r.after : "")
                lastPiece = p.id
                lastY = r.y
                lastEnd = r.x + width(r, c.upperBound, paint)
            }
        }
        let t = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Whose what's selected is: the one worker all the blocks it's in are about.
    var selectedConversationWorker: String? {
        guard let sel = selectionRange, let paint = paintForInput else { return nil }
        var whose = Set<String?>()
        for p in placedPieces {
            for r in runs(p, paint) where covered(r, in: p.id, sel) != nil { whose.insert(p.worker(at: r.y - p.y + r.h / 2)) }
        }
        return whose.count == 1 ? whose.first ?? nil : nil
    }

    /// Where the last of what's selected was drawn, from the conversation's top left.
    func selectionEnd(_ paint: ChatPaint) -> UIRect? {
        guard let sel = selectionRange, let last = placedPieces.lastIndex(where: { $0.id == sel.hi.piece }) else { return nil }
        for p in placedPieces[...last].reversed() {
            for r in runs(p, paint).reversed() where p.id != sel.hi.piece || r.op <= sel.hi.op {
                guard let c = covered(r, in: p.id, sel) else { continue }
                let x0 = width(r, max(c.upperBound - 1, 0), paint), x1 = width(r, c.upperBound, paint)
                return UIRect(x: r.x + x0, y: r.y, width: x1 - x0, height: r.h)
            }
        }
        return nil
    }

    func clearConversationSelection() {
        selAnchor = nil
        selHead = nil
    }

    // MARK: The mouse in the conversation

    /// A press in the conversation (not on a button): the start of a selection; a double-click takes the word.
    func pressConversation(x: Float, y: Float, clicks: Int) {
        guard let s = spot(atX: x, y: y) else { return clearConversationSelection() }
        if clicks == 2, let p = placedPieces.first(where: { $0.id == s.piece }), let paint = paintForInput,
           let r = runs(p, paint).first(where: { $0.op == s.op }) {
            let word = r.text.reversed().drop { $0 == " " }.count
            selAnchor = ChatSpot(piece: s.piece, op: s.op, char: 0)
            selHead = ChatSpot(piece: s.piece, op: s.op, char: word)
            return
        }
        selAnchor = s
        selHead = s
        selectingConversation = true
    }

    func dragConversation(x: Float, y: Float) {
        guard selectingConversation, let s = spot(atX: x, y: y) else { return }
        selHead = s
    }

    /// Let go: a click that didn't drag picks the turn of the message it's on (again, none), or none elsewhere.
    func releaseConversation(x: Float, y: Float) {
        guard selectingConversation else { return }
        selectingConversation = false
        guard selAnchor == selHead else { return }
        clearConversationSelection()
        let cx = x - contentOrigin.x, cy = y - contentOrigin.y
        let on = placedPieces.first { p in
            guard p.user, let r = p.bubble else { return false }
            return cx >= r.x && cx < r.maxX && cy >= p.y + r.y && cy < p.y + r.maxY
        }
        selectedTurn = on.map { $0.id == selectedTurn ? nil : $0.id } ?? nil
    }

    // MARK: Turns

    var turnIDs: [String] { ChatText.turnIDs(items) }

    /// What Ctrl+Shift+C, Ctrl+Alt+C and Ctrl+Shift+E act on: the turn picked, else the latest.
    var targetTurn: String? { selectedTurn ?? turnIDs.last }

    /// Ctrl+↑ (-1) and Ctrl+↓ (1).
    func stepTurn(_ d: Int) {
        if let next = ChatText.step(focus == nil ? turnIDs : turnIDs.filter(shows), from: selectedTurn, by: d) { return reveal(next) }
        if d > 0, selectedTurn != nil {
            selectedTurn = nil
            scroll(by: -scrollTarget)
        }
        invalidate()
    }

    /// Picks a turn and scrolls to it (its message near the top), showing earlier messages if it's among them.
    func reveal(_ id: String, unfold: Bool = true) {
        if unfold { collapsedTurns.remove(id) }
        selectedTurn = id
        bring(id)
        pendingReveal = id
        invalidate()
    }

    /// Ctrl+Shift+E: what came after the turn's message hidden behind a chip, or back.
    func toggleFold() {
        guard let id = targetTurn else { return }
        if collapsedTurns.contains(id) { collapsedTurns.remove(id) } else if ChatText.followers(of: id, in: items) > 0 { collapsedTurns.insert(id) }
        reveal(id, unfold: false)
    }

    func foldAll(_ fold: Bool) {
        collapsedTurns = fold ? Set(turnIDs.filter { ChatText.followers(of: $0, in: items) > 0 }) : []
        invalidate()
    }

    @discardableResult
    func copyPrompt() -> Bool {
        guard let id = targetTurn, let t = ChatText.prompt(id, in: items) else { return false }
        pane?.setClipboard(t)
        return true
    }

    @discardableResult
    func copyResponse() -> Bool {
        guard let id = targetTurn else { return false }
        let t = ChatText.response(after: id, in: items)
        guard !t.isEmpty else { return false }
        pane?.setClipboard(t)
        return true
    }

    /// Ctrl+J's list: your messages, newest first, each with how much came back.
    var promptList: [(id: String, title: String, detail: String)] {
        let ids = turnIDs
        return ids.enumerated().reversed().compactMap { n, id in
            guard let t = ChatText.prompt(id, in: items) else { return nil }
            let first = t.split(whereSeparator: \.isNewline).first.map(String.init) ?? t
            let said = ChatText.response(after: id, in: items)
            return (id, first, "Prompt \(n + 1) · " + (said.isEmpty ? "no reply yet" : "\(said.split(separator: "\n").count) lines"))
        }
    }

    /// The turn picked: outlined in the accent, lit faintly, its place among them at its top left.
    func drawTurnSelection(_ paint: ChatPaint, x0: Float, top: Float, width w: Float) {
        guard let id = selectedTurn, let f = turnFrames.first(where: { $0.id == id }) else { return }
        let s = paint.s, ids = turnIDs
        let r = UIRect(x: x0 - 8 * s, y: top + f.y - 8 * s, width: w + 16 * s, height: f.h + 16 * s)
        paint.fill(r, TerminalPalette.accent, TerminalPalette.isDark ? 0.07 : 0.05, radius: 12 * s)
        paint.stroke(r, TerminalPalette.accent, 0.85, radius: 12 * s, thickness: 1.5 * s)
        if let n = ids.firstIndex(of: id) {
            paint.label("Prompt \(n + 1) of \(ids.count)", UIRect(x: r.x + 12 * s, y: r.y + 6 * s, width: 160 * s, height: 18 * s),
                        pixels: 11.5 * s, flags: 1, color: TerminalPalette.accent)
        }
    }
}

private extension String {
    var trimmingTrailingSpaces: String { String(reversed().drop { $0 == " " }.reversed()) }
}
