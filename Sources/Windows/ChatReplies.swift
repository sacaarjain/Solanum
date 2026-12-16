import CCanvas
import Foundation

// Replying to a part of the chat, as on the Mac (ChatReply.swift there; Core's ChatQuotes has the text of it): text picked
// in the conversation, or a whole message, goes in the box as a quote to type under. The box's text stays plain ("> fix-login:
// OK to delete it?"); its quoted lines are drawn as quotes, with a bar in the worker's color, and so are those in your sent
// messages.

/// The quotes in the box's text, worked out when it changes: which lines they are, whose, and the names in them. Places are
/// in characters.
struct ChatBoxQuotes {
    var text = ""
    var look = -1
    var dark = true
    /// Each quoted line, without its newline.
    var lines: [Range<Int>] = []
    /// Names in them (with the colon after), in their colors.
    var names: [(range: Range<Int>, ink: UInt32)] = []
    /// Quoted lines one after another are one quote, with one bar.
    var bars: [(range: Range<Int>, rgb: UInt32)] = []

    func line(at i: Int) -> Range<Int>? { lines.first { $0.lowerBound <= i && i <= $0.upperBound } }
}

extension ChatController {
    /// A quote's bar: its worker's color, gray for anyone else's.
    func quoteBar(_ worker: String?) -> UInt32 {
        worker.flatMap { workers.colors[$0] }.map(WorkerColors.rgb) ?? TerminalPalette.mix(ChatLook.fg, TerminalPalette.background, 0.4)
    }

    // MARK: In the conversation

    /// Quotes `text` at the end of what's in the box, with the caret under it.
    func reply(_ text: String, worker: String?) {
        input.set(ChatQuotes.adding(text, worker: worker, to: input.text))
        historyIndex = nil
        clearConversationSelection()
        updateSuggestions()
        if let p = paintForInput { keepCaretInView(boxLines(p, width: max(boxRect.width - 28 * scale, 20))) }
        invalidate()
    }

    func replyToSelection() {
        guard let t = selectedConversationText else { return }
        reply(t, worker: selectedConversationWorker)
    }

    /// The Lead's message under the pointer, which shows Reply at its top right.
    func replyHover(x: Float, y: Float) {
        let now = replyable(x: x, y: y)
        if now != hoveredReply { hoveredReply = now; invalidate() }
    }

    private func replyable(x: Float, y: Float) -> String? {
        guard conversationRect.contains(x, y) else { return nil }
        // On the button itself, the message it's for (it reaches over the one before).
        if let was = hoveredReply, replyButtonRect?.contains(x, y) == true { return was }
        let cy = y - contentOrigin.y
        guard let p = placedPieces.first(where: { cy >= $0.y && cy < $0.y + $0.h }), case .assistant? = items.first(where: { $0.id == p.id })?.kind else { return nil }
        return p.id
    }

    /// What a message or a card about a worker at a point of the window says, to reply to, and whose it is.
    func replySpot(x: Float, y: Float) -> (text: String, worker: String?)? {
        let cy = y - contentOrigin.y
        guard conversationRect.contains(x, y), let p = placedPieces.first(where: { cy >= $0.y && cy < $0.y + $0.h }),
              let item = items.first(where: { $0.id == p.id }) else { return nil }
        switch item.kind {
        case .assistant(let t): return (t, p.worker)
        case .solanum(let t) where t.hasPrefix("[Solanum]"):
            let body = t.dropFirst("[Solanum]".count).trimmingCharacters(in: .whitespacesAndNewlines)
            if let n = ChatWorkers.note(body) { return (n.text, n.name) }
            let reports = ChatCards.report(body).workers, name = p.worker(at: cy - p.y)
            guard let wk = reports.first(where: { $0.name == name }) ?? (reports.count == 1 ? reports.first : nil), !wk.summary.isEmpty else { return nil }
            return (wk.summary, wk.name)
        default: return nil
        }
    }

    private func replyWidth(_ paint: ChatPaint) -> Float { (paint.width("Reply", pixels: 12.5 * paint.s, flags: 1) + 38 * paint.s).rounded() }

    /// The Reply buttons, over the conversation: on the message under the pointer, and by the end of what's picked.
    func drawReplies(_ paint: ChatPaint, x0: Float, top: Float, width w: Float, in view: UIRect) {
        let s = paint.s
        replyButtonRect = nil
        if let id = hoveredReply, let p = placedPieces.first(where: { $0.id == id }) {
            let bw = replyWidth(paint), high = (22 * s).rounded(), py = top + p.y
            // Mostly in the gap above it; in view while the message's top isn't.
            let y = max(py - 17 * s, view.y + 4 * s)
            if y < py + p.h, y + high <= view.maxY {
                let r = UIRect(x: (x0 + w - bw).rounded(), y: y.rounded(), width: bw, height: high)
                replyButtonRect = r
                replyButton("reply.message", r, paint)
            }
        }
        if !selectingConversation, let end = selectionEnd(paint) {
            let bw = replyWidth(paint), high = (24 * s).rounded()
            let ex = x0 + end.maxX, ey = top + end.y
            guard ey + end.height > view.y, ey < view.maxY else { return }
            let x = min(max(view.x + 8 * s, ex - bw + 10 * s), view.maxX - bw - 8 * s)
            // Above the line, or under it at the very top.
            let y = ey - 29 * s < view.y ? ey + end.height + 5 * s : ey - 29 * s
            replyButton("reply.selection", UIRect(x: x.rounded(), y: y.rounded(), width: bw, height: high), paint)
        }
    }

    private func replyButton(_ id: String, _ r: UIRect, _ paint: ChatPaint) {
        let s = paint.s, fg = ChatLook.fg
        paint.fill(r, TerminalPalette.mix(fg, TerminalPalette.background, hover == id ? 0.24 : 0.15), 1, radius: 8 * s)
        paint.stroke(r, fg, 0.2, radius: 8 * s)
        paint.icon(0xE97A, UIRect(x: r.x + 9 * s, y: r.y, width: 14 * s, height: r.height), pixels: 11 * s, color: fg)
        paint.label("Reply", UIRect(x: r.x + 27 * s, y: r.y, width: r.width - 29 * s, height: r.height), pixels: 12.5 * s, flags: 1, color: fg)
        hits.append((id, r))
    }

    // MARK: In the box

    /// The quotes in the box's text, kept until it or the workers' colors change.
    var quotesInBox: ChatBoxQuotes {
        let t = input.text, dark = TerminalPalette.isDark
        if boxQuotes.text == t, boxQuotes.look == workersLook, boxQuotes.dark == dark { return boxQuotes }
        var q = ChatBoxQuotes(text: t, look: workersLook, dark: dark)
        let lines = ChatQuotes.quotedLines(t)
        if !lines.isEmpty {
            // Whose each quote is, as for a sent message; one with nothing in it isn't among those.
            var owners = ChatQuotes.parts(t, names: workers.names).filter(\.quoted).map(\.worker)[...]
            var groups: [[Range<String.Index>]] = []
            for l in lines {
                if let last = groups.last?.last, t.index(after: last.upperBound) == l.lowerBound { groups[groups.count - 1].append(l) } else { groups.append([l]) }
            }
            func place(_ i: String.Index) -> Int { t.distance(from: t.startIndex, to: i) }
            for g in groups {
                for l in g {
                    let at = place(l.lowerBound), words = String(t[l].dropFirst(2))
                    q.lines.append(at..<place(l.upperBound))
                    for m in workers.names.mentions(in: [.init(text: words)]) {
                        guard let c = workers.colors[m.name] else { continue }
                        let from = at + 2 + words.distance(from: words.startIndex, to: m.range.lowerBound)
                        let colon = m.range.upperBound < words.endIndex && words[m.range.upperBound] == ":"
                        q.names.append((from..<(from + m.name.count + (colon ? 1 : 0)), WorkerTint.text(WorkerColors.rgb(c))))
                    }
                }
                let empty = g.allSatisfy { t[$0].dropFirst().allSatisfy(\.isWhitespace) }
                let whose = empty ? nil : owners.popFirst() ?? nil
                q.bars.append((place(g[0].lowerBound)..<place(g[g.count - 1].upperBound), quoteBar(whose)))
            }
        }
        boxQuotes = q
        return q
    }

    /// How far in a quote's lines after its first start, under its first word.
    func quoteIndent(_ paint: ChatPaint) -> Float { paint.width("> ", pixels: ChatLook.body * paint.s) }

    /// The box's lines with quotes in it: a quote's own a little narrower, for their indent.
    func quotedBoxLines(_ paint: ChatPaint, width: Float, _ q: ChatBoxQuotes) -> [ChatText.Line] {
        let px = ChatLook.body * paint.s, narrow = width - quoteIndent(paint) - 4 * paint.s
        var out: [ChatText.Line] = [], at = 0
        for paragraph in input.text.split(separator: "\n", omittingEmptySubsequences: false) {
            let room = q.line(at: at) == nil ? width : narrow
            out += ChatText.wrap(String(paragraph), width: room, measure: { paint.width($0, pixels: px) }).map { ChatText.Line(start: $0.start + at, end: $0.end + at) }
            at += paragraph.count + 1
        }
        return out
    }

    /// Where a character of one of the box's lines is, from its left: its names are semibold, and a quote's lines after its
    /// first start under its first word.
    func boxX(_ paint: ChatPaint, _ chars: [Character], _ line: ChatText.Line, _ to: Int, _ q: ChatBoxQuotes) -> Float {
        let px = ChatLook.body * paint.s, end = max(line.start, min(to, line.end))
        guard let quoted = q.line(at: line.start) else { return paint.width(String(chars[line.start..<end]), pixels: px) }
        var x = line.start > quoted.lowerBound ? quoteIndent(paint) : 0, at = line.start
        for n in q.names where n.range.upperBound > line.start && n.range.lowerBound < end {
            let from = max(n.range.lowerBound, at), upTo = min(n.range.upperBound, end)
            x += paint.width(String(chars[at..<from]), pixels: px) + paint.width(String(chars[from..<upTo]), pixels: px, flags: 1)
            at = upTo
        }
        return x + paint.width(String(chars[at..<end]), pixels: px)
    }

    /// One of the box's quoted lines: dim, its ">" left out (the bar's there) and names in their colors.
    func drawQuotedLine(_ paint: ChatPaint, _ chars: [Character], _ line: ChatText.Line, _ quoted: Range<Int>, _ q: ChatBoxQuotes, x tx: Float, y: Float, height: Float, width: Float) {
        let px = ChatLook.body * paint.s
        var at = max(line.start, min(quoted.lowerBound + 2, line.end))
        func put(_ to: Int, _ ink: UInt32?) {
            guard to > at else { return }
            let x = boxX(paint, chars, line, at, q)
            paint.label(String(chars[at..<to]), UIRect(x: tx + x, y: y, width: max(width + 6 * paint.s - x, 0), height: height), pixels: px,
                        flags: ink == nil ? 0 : 1, color: ink ?? ChatLook.dim)
            at = to
        }
        for n in q.names where n.range.upperBound > at && n.range.lowerBound < line.end {
            put(n.range.lowerBound, nil)
            put(min(n.range.upperBound, line.end), n.ink)
        }
        put(line.end, nil)
    }

    // MARK: Quotes in your messages

    /// The text of a message of yours that quotes something, laid out from the top left: each quote dim after its bar, its
    /// names in color, and your words under it. Returns its size; nil when it quotes nothing.
    func quotedText(_ t: String, b: ChatBuilder, room: Float, shade: Float) -> (width: Float, height: Float)? {
        guard t.hasPrefix(">") || t.contains("\n>") else { return nil }
        let parts = ChatQuotes.parts(t, names: workers.names)
        guard parts.contains(where: \.quoted) else { return nil }
        let s = b.s, px = ChatLook.body * s, inset = 13 * s
        let look = ChatWorkerLook(names: workers.names, colors: workers.colors)
        let spans = parts.map { p in
            p.quoted ? b.named(MarkdownDoc.inline(p.text), look, colons: true) : MarkdownDoc.inline(p.text).map { ChatSpan(text: $0.text, style: $0.style) }
        }
        var widest: Float = 0
        for (p, words) in zip(parts, spans) { widest = max(widest, b.width(words, pixels: px) + (p.quoted ? inset : 0)) }
        let w = min(room, widest + 2)
        var y: Float = 0
        for (i, p) in parts.enumerated() {
            let from = p.quoted ? inset : 0
            if i > 0 { y += (p.quoted ? 10 : 4) * s }
            let end = b.flow(spans[i], x0: from, width: w - from, y: y, pixels: px, color: p.quoted ? ChatLook.dim : ChatLook.fg, alpha: shade)
            if p.quoted { b.fill(UIRect(x: 0, y: y + 1 * s, width: 3 * s, height: end - y - 2 * s), quoteBar(p.worker), shade, radius: 1.5 * s) }
            y = end
        }
        return (w, y)
    }
}
