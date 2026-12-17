import Foundation

/// Lays out a piece of the chat as ops (see ChatPaint.swift): text wrapped at words, markdown as GitHub shows it (with
/// tables whose cells wrap), code, badges, buttons and cards. Coordinates are relative to where the piece starts.
final class ChatBuilder {
    let p: ChatPaint
    private(set) var ops: [ChatOp] = []
    /// Whose each stretch of it is, from its top (none: nobody's).
    private(set) var threads: [ChatThread] = []
    /// Where each block of the Lead's words that shows is (markdown's `leads`).
    private(set) var parts: [ChatPart] = []
    var s: Float { p.s }
    var fg: UInt32 { ChatLook.fg }

    init(_ p: ChatPaint) { self.p = p }

    func add(_ op: ChatOp) { ops.append(op) }
    var mark: Int { ops.count }
    /// Ops put in before those laid out since `mark` (a card behind its contents, once its height is known).
    func insert(_ list: [ChatOp], at mark: Int) { ops.insert(contentsOf: list, at: mark) }
    /// Ops laid out since `mark` replaced (moved into a bubble, say).
    func replace(from mark: Int, with list: [ChatOp]) {
        ops.removeSubrange(min(mark, ops.count)...)
        ops.append(contentsOf: list)
    }

    /// `worker`'s from `y` to `maxY`, going on from the stretch before when that's its too.
    func thread(_ worker: String?, from y: Float, to maxY: Float) {
        if let last = threads.last, last.worker == worker { threads[threads.count - 1].maxY = maxY } else { threads.append(ChatThread(worker: worker, y: y, maxY: maxY)) }
    }

    func lineHeight(_ pixels: Float) -> Float { (pixels * ChatLook.lineHeight).rounded() }

    /// One line of text, cut to `width`. Returns how wide it's drawn.
    @discardableResult
    func text(_ t: String, x: Float, y: Float, width: Float, pixels: Float, flags: Int32 = 0, color: UInt32? = nil, alpha: Float = 1) -> Float {
        let w = min(p.width(t, pixels: pixels, flags: flags), max(width, 0))
        guard w > 0 else { return 0 }
        ops.append(.text(t, UIRect(x: x, y: y, width: max(width, 0) < w + 2 ? max(width, 0) : w + 2, height: lineHeight(pixels)),
                         pixels: pixels, flags: flags, color: color ?? fg, alpha: alpha))
        return w
    }

    /// Plain text wrapped at words (newlines kept) in `width`. Returns its height.
    func wrapped(_ t: String, x: Float, y: Float, width: Float, pixels: Float, flags: Int32 = 0, color: UInt32? = nil, alpha: Float = 1) -> Float {
        let lh = lineHeight(pixels), chars = Array(t)
        let lines = ChatText.wrap(t, width: width, measure: { p.width($0, pixels: pixels, flags: flags) })
        for (k, l) in lines.enumerated() where l.end > l.start {
            text(String(chars[l.start..<l.end]), x: x, y: y + Float(k) * lh, width: width + 4, pixels: pixels, flags: flags, color: color, alpha: alpha)
        }
        return Float(lines.count) * lh
    }

    /// Terminal-font text wrapped by characters to `width`. Returns its height.
    func mono(_ t: String, x: Float, y: Float, width: Float, color: UInt32? = nil, alpha: Float = 1, bold: Bool = false, maxLines: Int = .max) -> Float {
        let cells = max(Int(width / max(p.cellWidth, 1)), 1), lh = p.cellHeight + 2 * s
        var row = 0
        for line in t.replacingOccurrences(of: "\t", with: "    ").split(separator: "\n", omittingEmptySubsequences: false) {
            var rest = Substring(line)
            repeat {
                guard row < maxLines else { return Float(row) * lh }
                let piece = rest.prefix(cells)
                rest = rest.dropFirst(piece.count)
                if !piece.isEmpty { ops.append(.mono(String(piece), x: x, y: y + Float(row) * lh, color: color ?? fg, alpha: alpha, bold: bold)) }
                row += 1
            } while !rest.isEmpty
        }
        return Float(row) * lh
    }

    func fill(_ r: UIRect, _ color: UInt32, _ alpha: Float, radius: Float = 0, hover: String? = nil, hoverAlpha: Float = 0) {
        ops.append(.fill(r, color: color, alpha: alpha, radius: radius, hover: hover, hoverAlpha: hoverAlpha))
    }

    func stroke(_ r: UIRect, _ color: UInt32, _ alpha: Float, radius: Float) { ops.append(.stroke(r, color: color, alpha: alpha, radius: radius)) }

    func dot(_ color: UInt32, x: Float, midY: Float) {
        fill(UIRect(x: x, y: midY - 3.5 * s, width: 7 * s, height: 7 * s), color, 1, radius: 3.5 * s)
    }

    func icon(_ glyph: UInt16, _ r: UIRect, pixels: Float, color: UInt32? = nil, alpha: Float = 1) {
        ops.append(.icon(glyph, r, pixels: pixels, color: color ?? fg, alpha: alpha))
    }

    func hit(_ id: String, _ r: UIRect) { ops.append(.hit(id, r)) }

    /// A button; returns its width.
    @discardableResult
    func button(_ title: String, id: String, x: Float, y: Float, height: Float, style: ChatButtonStyle, rightAligned: Bool = false) -> Float {
        let w = p.width(title, pixels: 12.5 * s, flags: 1).rounded(.up) + 28 * s
        let r = UIRect(x: rightAligned ? x - w : x, y: y, width: w, height: height)
        ops.append(.button(title, id: id, r, style: style))
        hit(id, r)
        return w
    }

    /// Words that do something ("Show all 40 lines").
    func link(_ title: String, id: String, x: Float, y: Float, pixels: Float) {
        let w = p.width(title, pixels: pixels) + 4
        let r = UIRect(x: x, y: y, width: w, height: lineHeight(pixels))
        ops.append(.link(title, id: id, r, pixels: pixels))
        hit(id, r)
    }

    /// A small label in a color (a branch, "own worktree", "kept here"), with a glyph before it; returns its width.
    @discardableResult
    /// `mono`: its words in the monospaced font, as the Mac draws its badges.
    func badge(_ t: String, glyph: UInt16? = nil, color: UInt32?, x: Float, y: Float, maxWidth: Float = 400, mono: Bool = true) -> Float {
        let px = 11.5 * s, pad = (glyph == nil ? 14 : 30) * s, flags: Int32 = mono ? 4 : 1
        let tw = min(p.width(t, pixels: px, flags: flags), max(maxWidth - pad, 0))
        let r = UIRect(x: x, y: y, width: tw + pad, height: 20 * s)
        let c = color ?? fg
        fill(r, c, color == nil ? 0.08 : TerminalPalette.isDark ? 0.15 : 0.12, radius: 5 * s)
        // On a dark theme its words a little lighter than its mark; on a light one, both darker (the Mac's).
        let mark = color == nil ? fg : TerminalPalette.isDark ? c : TerminalPalette.mix(0x000000, c, 0.4)
        let ink = color == nil ? fg : TerminalPalette.isDark ? TerminalPalette.mix(0xFFFFFF, c, 0.4) : TerminalPalette.mix(0x000000, c, 0.4)
        var tx = r.x + 7 * s
        if let glyph {
            icon(glyph, UIRect(x: tx, y: r.y, width: 12 * s, height: r.height), pixels: 10 * s, color: mark)
            tx += 16 * s
        }
        ops.append(.text(t, UIRect(x: tx, y: r.y, width: tw + 1, height: r.height), pixels: px, flags: flags, color: ink, alpha: color == nil ? 0.85 : 1))
        return r.width
    }

    /// "Solanum", filled in the accent, heading its cards; returns its width.
    @discardableResult
    func solanumBadge(x: Float, y: Float) -> Float {
        let px = 11.5 * s, w = p.width("Solanum", pixels: px, flags: 1) + 18 * s
        let r = UIRect(x: x, y: y, width: w, height: 20 * s)
        fill(r, TerminalPalette.accent, 1, radius: 10 * s)
        let ink: UInt32 = TerminalPalette.chatLuminance(TerminalPalette.accent) > 0.55 ? 0x000000 : 0xFFFFFF
        ops.append(.text("Solanum", UIRect(x: r.x + 9 * s, y: r.y, width: w, height: r.height), pixels: px, flags: 1, color: ink, alpha: 1))
        return w
    }

    /// A worker's name as a chip in its color: on a card's header, or (`tag`, a little smaller) opening a block of the
    /// Lead's. From (x, y); returns its width.
    @discardableResult
    func chip(_ name: String, _ look: ChatWorkerLook, x: Float, y: Float, tag: Bool = false, maxWidth: Float = .greatestFiniteMagnitude) -> Float {
        let rgb = look.rgb(name) ?? ChatLook.dim, w = min(p.chipWidth(name, tag: tag), maxWidth)
        let r = UIRect(x: x, y: y, width: w, height: ChatPaint.chipHeight(tag: tag) * s)
        ops.append(.chip(name, rgb, r, tag: tag, gone: look.gone[name] != nil))
        nameHit(name, look, r)
        return w
    }

    /// Terminal-font text on one line from (x, y), the names of `workers` in it in their colors.
    func mono(_ t: String, naming workers: [String], _ look: ChatWorkerLook, x: Float, y: Float, alpha: Float) {
        guard !workers.isEmpty else { return add(.mono(t, x: x, y: y, color: fg, alpha: alpha, bold: false)) }
        let found = WorkerNames(workers).mentions(in: [.init(text: t, strong: true)])
        var cx = x, at = t.startIndex
        func put(_ part: Substring, _ name: String?) {
            guard !part.isEmpty else { return }
            add(.mono(String(part), x: cx, y: y, color: name.map(look.ink) ?? fg, alpha: name == nil ? alpha : 1, bold: name != nil))
            if let name { nameHit(name, look, UIRect(x: cx, y: y, width: Float(part.count) * p.cellWidth, height: p.cellHeight)) }
            cx += Float(part.count) * p.cellWidth
        }
        for m in found {
            put(t[at..<m.range.lowerBound], nil)
            put(t[m.range], m.name)
            at = m.range.upperBound
        }
        put(t[at...], nil)
    }

    /// A worker's card: tinted with its color.
    func workerCard(_ r: UIRect, _ rgb: UInt32) -> [ChatOp] {
        [.fill(r, color: rgb, alpha: TerminalPalette.isDark ? 0.11 : 0.08, radius: 12 * s, hover: nil, hoverAlpha: 0),
         .stroke(r, color: rgb, alpha: 0.5, radius: 12 * s)]
    }

    /// A card that isn't tinted: a dark well (a light one on a light theme), with a faint edge.
    func plainCard(_ r: UIRect) -> [ChatOp] {
        [.fill(r, color: TerminalPalette.isDark ? 0x000000 : fg, alpha: TerminalPalette.isDark ? 0.24 : 0.035, radius: 12 * s, hover: nil, hoverAlpha: 0),
         .stroke(r, color: fg, alpha: 0.11, radius: 12 * s)]
    }

    func tintedCard(_ r: UIRect, _ tint: UInt32) -> [ChatOp] {
        [.fill(r, color: tint, alpha: TerminalPalette.isDark ? 0.09 : 0.06, radius: 12 * s, hover: nil, hoverAlpha: 0),
         .stroke(r, color: tint, alpha: 0.4, radius: 12 * s)]
    }

    // MARK: Markdown

    /// Markdown in `width` from (x, y), as GitHub shows it: returns its height. With `workers`, their names in it are in
    /// their colors; `leads`, the Lead's own words: a block that opens by naming its worker has the name as a chip, and
    /// whose each block is goes in `threads`.
    func markdown(_ source: String, x: Float, y: Float, width: Float, color: UInt32? = nil, alpha: Float = 1, pixels: Float? = nil,
                  workers: ChatWorkerLook? = nil, leads: Bool = false) -> Float {
        markdown(ChatBlocks(source, workers), x: x, y: y, width: width, color: color, alpha: alpha, pixels: pixels, workers: workers, leads: leads)
    }

    /// The same, from text already read.
    func markdown(_ read: ChatBlocks, x: Float, y: Float, width: Float, color: UInt32? = nil, alpha: Float = 1, pixels: Float? = nil,
                  workers: ChatWorkerLook? = nil, leads: Bool = false) -> Float {
        let px = pixels ?? ChatLook.body * s, ink = color ?? fg, turn = workers?.turn, look = read.whose.isEmpty ? nil : workers
        var at = y, first = true, past: Float = 0
        for (n, block) in read.blocks.enumerated() where read.shows.isEmpty || read.shows[n] {
            if !first { at += 8 * s }
            first = false
            let own = look == nil ? nil : read.whose[n]
            // A point of a list that opens with its worker's chip has room around it, and its line goes a little past it.
            let around = past
            past = 0
            if leads, own?.tag != nil, case .listItem = block {
                at += 6 * s
                past = 3 * s
            } else if around > 0 {
                at += 6 * s
            }
            let top = at
            // Its spans as they're drawn, after the name that opens it (drawn as a chip at `from`, which they go on from).
            func words(_ spans: [MarkdownDoc.Span], from: Float, size: Float? = nil) -> (spans: [ChatSpan], after: Float) {
                guard let own, let look else { return (spans.map { ChatSpan(text: $0.text, style: $0.style) }, 0) }
                let tag = leads ? own.tag : nil, runs = Self.named(spans, own.mentions, tag: tag, look)
                guard let tag else { return (runs, 0) }
                let line = lineHeight(size ?? px), high = ChatPaint.chipHeight(tag: true) * s
                return (runs, chip(tag.name, look, x: from, y: at + (line - high) / 2, tag: true) + 7 * s)
            }
            var close: Float = 0
            defer {
                if leads {
                    parts.append(ChatPart(n: n, y: top, maxY: max(at, top)))
                    if own != nil { thread(own?.worker, from: top - past, to: max(at, top) + past) }
                    else if turn != nil { thread(block == .rule ? nil : turn, from: top, to: max(at, top)) }
                }
                at -= close
            }
            switch block {
            case .heading(let level, let spans):
                let sizes: [Float] = [20, 17, 15.5, 14.5, 14, 14]
                at += (level <= 2 ? 4 : 2) * s
                let size = sizes[min(max(level, 1), 6) - 1] * s, w = words(spans, from: x, size: size)
                at = flow(w.spans, x0: x, width: width, y: at, pixels: size, bold: true, color: ink, alpha: alpha, after: w.after)
            case .paragraph(let spans):
                let w = words(spans, from: x)
                at = flow(w.spans, x0: x, width: width, y: at, pixels: px, color: ink, alpha: alpha, after: w.after)
            case .listItem(let depth, let marker, let checked, let spans):
                let indent = x + Float(depth) * 20 * s, textX = indent + 20 * s, lh = lineHeight(px)
                if let checked {
                    let box = UIRect(x: indent + 2 * s, y: at + (lh - 12 * s) / 2, width: 12 * s, height: 12 * s)
                    stroke(box, ink, 0.5, radius: 3 * s)
                    if checked { icon(0xE73E, box, pixels: 9 * s, color: ink) }
                } else {
                    let w = p.width(marker, pixels: px)
                    text(marker, x: textX - 6 * s - w, y: at, width: w + 2, pixels: px, color: ink, alpha: alpha * 0.75)
                }
                let w = words(spans, from: textX)
                at = flow(w.spans, x0: textX, width: width - (textX - x), y: at, pixels: px, color: ink, alpha: alpha * (checked == true ? 0.6 : 1), after: w.after)
                close = 4 * s  // a list's items sit closer than paragraphs
            case .quote(let spans):
                // All its lines together: one bar beside it, and what's in it (a list, code, paragraphs) drawn as it'd be
                // anywhere. Often a draft to send on, so it has a Copy button.
                let top = at, quote = read.quotes[n]
                if let inside = quote?.inside.first {
                    at += markdown(inside, x: x + 14 * s, y: at, width: width - 14 * s, color: color, alpha: alpha * 0.88, pixels: pixels)
                } else {
                    let w = words(spans, from: x + 14 * s)
                    at = flow(w.spans, x0: x + 14 * s, width: width - 14 * s, y: at, pixels: px, color: ink, alpha: alpha * 0.88, after: w.after)
                }
                fill(UIRect(x: x, y: top, width: 3 * s, height: at - top), ink, 0.25, radius: 1.5 * s)
                if let lines = quote?.lines {
                    add(.copyable(ChatCopyable(kind: .quote, text: MarkdownDoc.plainText(lines), markdown: lines.joined(separator: "\n")), UIRect(x: x, y: top, width: width, height: at - top)))
                }
            case .code(_, let lines):
                let inner = 12 * s
                let mark = self.mark
                let h = mono(lines.joined(separator: "\n"), x: x + inner, y: at + inner, width: width - inner * 2, color: ink, alpha: alpha)
                let box = UIRect(x: x, y: at, width: width, height: h + inner * 2)
                insert([.fill(box, color: TerminalPalette.isDark ? 0x000000 : fg, alpha: TerminalPalette.isDark ? 0.25 : 0.05, radius: 8 * s, hover: nil, hoverAlpha: 0)], at: mark)
                add(.copyable(ChatCopyable(kind: .code, text: lines.joined(separator: "\n")), box))
                at = box.maxY
            case .table(let header, let rows):
                // Its names are found in all its cells in a row, each ended by a space of its own (WorkerBlocks.next).
                var piece = 0
                func cell(_ spans: [MarkdownDoc.Span]) -> [ChatSpan] {
                    defer { piece += spans.count + 1 }
                    guard let own, let look, !own.mentions.isEmpty else { return spans.map { ChatSpan(text: $0.text, style: $0.style) } }
                    return Self.named(spans, own.mentions, from: piece, look)
                }
                let head = header.map(cell), body = rows.map { $0.map(cell) }, drawn = table(header: head, rows: body, x: x, y: at, width: width, pixels: px, color: ink, alpha: alpha)
                let md = ([header, header.map { _ in [MarkdownDoc.Span(text: "---", style: .plain)] }] + rows).map { "| " + $0.map { MarkdownDoc.source($0).replacingOccurrences(of: "|", with: "\\|") }.joined(separator: " | ") + " |" }
                add(.copyable(ChatCopyable(kind: .table, text: md.joined(separator: "\n")), UIRect(x: x, y: at, width: drawn.width, height: drawn.maxY - at)))
                at = drawn.maxY
            case .rule:
                fill(UIRect(x: x, y: at + 6 * s, width: width, height: max(1, s.rounded())), ink, 0.14)
                at += 14 * s
            }
        }
        return at - y
    }

    private static func flags(_ style: MarkdownDoc.Span.Style, bold: Bool) -> Int32 {
        var f: Int32 = bold ? 1 : 0
        switch style {
        case .bold: f |= 1
        case .italic: f |= 2
        case .boldItalic: f |= 3
        default: break
        }
        return f
    }

    /// Spans with the workers' names in them as runs of their own, in their colors; `from`: the first one's place among
    /// the block's pieces (a table's cell). What's before `tag`'s rest is left out: it's drawn as a chip.
    private static func named(_ spans: [MarkdownDoc.Span], _ mentions: [WorkerNames.Mention], from first: Int = 0, tag: WorkerNames.Tag? = nil,
                              _ look: ChatWorkerLook) -> [ChatSpan] {
        var out: [ChatSpan] = []
        for (i, span) in spans.enumerated() {
            let piece = first + i, t = span.text
            if let tag, piece < tag.piece { continue }
            let start = tag.map { $0.piece == piece ? $0.rest : t.startIndex } ?? t.startIndex
            guard start < t.endIndex else { continue }
            let own = mentions.filter { $0.piece == piece && $0.range.lowerBound >= start }
            if own.isEmpty {
                out.append(ChatSpan(text: String(t[start...]), style: span.style))
                continue
            }
            if span.style == .code {
                var code = ChatSpan(text: String(t[start...]), style: .code)
                code.inks = own.map { m in
                    let from = t.distance(from: start, to: m.range.lowerBound)
                    return (from..<(from + m.name.count), look.ink(m.name), m.name == look.focus ? nil : m.name)
                }
                out.append(code)
                continue
            }
            var at = start
            for m in own {
                if at < m.range.lowerBound { out.append(ChatSpan(text: String(t[at..<m.range.lowerBound]), style: span.style, joins: at > start)) }
                out.append(ChatSpan(text: m.name, style: span.style, ink: look.ink(m.name), name: m.name == look.focus ? nil : m.name, joins: m.range.lowerBound > start))
                at = m.range.upperBound
            }
            if at < t.endIndex { out.append(ChatSpan(text: String(t[at...]), style: span.style, joins: true)) }
        }
        return out
    }

    /// Text with the workers' names in it in their colors; `colons`, each with the colon after it ("fix-login:" heads a quote).
    func named(_ spans: [MarkdownDoc.Span], _ look: ChatWorkerLook, colons: Bool) -> [ChatSpan] {
        var out = Self.named(spans, look.names.mentions(in: WorkerBlocks.pieces(spans)), look)
        for i in out.indices.dropLast() where colons && out[i].ink != nil && out[i + 1].text.hasPrefix(":") {
            out[i].text += ":"
            out[i + 1].text.removeFirst()
        }
        return out
    }

    /// How wide spans are with nothing wrapped: the widest of their lines.
    func width(_ spans: [ChatSpan], pixels: Float) -> Float {
        var widest: Float = 0, line: Float = 0
        for span in spans {
            if span.style == .code { line += Float(span.text.count) * p.cellWidth + 8 * s; continue }
            let f = Self.flags(span.style, bold: span.ink != nil)
            for (i, l) in span.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if i > 0 { widest = max(widest, line); line = 0 }
                // (As its words are placed: a word at a time.)
                for word in ChatText.words(String(l)) { line += p.width(word, pixels: pixels, flags: f) }
            }
        }
        return max(widest, line).rounded(.up)
    }

    func flow(_ spans: [MarkdownDoc.Span], x0: Float, width: Float, y: Float, pixels: Float, bold: Bool = false, color: UInt32, alpha: Float = 1) -> Float {
        flow(spans.map { ChatSpan(text: $0.text, style: $0.style) }, x0: x0, width: width, y: y, pixels: pixels, bold: bold, color: color, alpha: alpha)
    }

    /// Styled text from `x0` in `width`, wrapping at spaces, from `y`; its first line from `after` further in (past a chip).
    /// Returns where it ends.
    func flow(_ spans: [ChatSpan], x0: Float, width: Float, y: Float, pixels: Float, bold: Bool = false, color: UInt32, alpha: Float = 1, after: Float = 0) -> Float {
        let lh = lineHeight(pixels), cw = p.cellWidth
        var x = x0 + after, line = y
        /// How wide what's stuck to the end of span `i` is, with no space between (the comma after a name).
        func stuck(to i: Int) -> Float {
            var w: Float = 0, k = i + 1
            while k < spans.count, spans[k].joins, spans[k - 1].text.last != " " {
                let t = spans[k].text, word = t.prefix { $0 != " " && $0 != "\n" }
                w += p.width(String(word), pixels: pixels, flags: Self.flags(spans[k].style, bold: bold || spans[k].ink != nil))
                if word.count < t.count { break }
                k += 1
            }
            return w
        }
        for (i, span) in spans.enumerated() {
            let f = Self.flags(span.style, bold: bold || span.ink != nil)
            var ink = color
            if case .link = span.style { ink = TerminalPalette.accent }
            if let own = span.ink { ink = own }
            let holds = i + 1 < spans.count && spans[i + 1].joins ? stuck(to: i) : 0
            let isCode = span.style == .code
            // Code breaks where it must, never at its spaces; text at its words, newlines kept.
            let pieces: [String] = isCode ? [span.text] : span.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().flatMap { i, l in
                (i > 0 ? ["\n"] : []) + ChatText.words(String(l))
            }
            for (n, piece) in pieces.enumerated() {
                if piece == "\n" { x = x0; line += lh; continue }
                let trimmed = isCode ? piece : String(piece.reversed().drop { $0 == " " }.reversed())
                let w = isCode ? Float(piece.count) * cw + 8 * s : p.width(piece, pixels: pixels, flags: f)
                let tw = isCode ? w : p.width(trimmed, pixels: pixels, flags: f)
                let need = n == pieces.count - 1 && tw + holds <= width ? tw + holds : tw
                if x > x0, x + need > x0 + width {
                    x = x0
                    line += lh
                }
                if isCode {
                    let ch = p.cellHeight
                    fill(UIRect(x: x, y: line + (lh - ch) / 2 - 1 * s, width: min(w, x0 + width - x), height: ch + 2 * s), fg, 0.10, radius: 4 * s)
                    let fit = max(Int((x0 + width - x - 8 * s) / max(cw, 1)), 1)
                    let shown = Array(piece.prefix(fit)), ty = line + (lh - ch) / 2
                    var at = 0
                    func put(_ to: Int, _ own: UInt32?) {
                        guard to > at else { return }
                        ops.append(.mono(String(shown[at..<to]), x: x + 4 * s + Float(at) * cw, y: ty, color: own ?? color, alpha: own == nil ? alpha : 1, bold: own != nil))
                        at = to
                    }
                    for m in span.inks {
                        if let name = m.name, m.range.upperBound <= shown.count {
                            hit(ChatController.nameID + name, UIRect(x: x + 4 * s + Float(m.range.lowerBound) * cw, y: ty, width: Float(m.range.count) * cw, height: ch))
                        }
                        put(min(m.range.lowerBound, shown.count), nil)
                        put(min(m.range.upperBound, shown.count), m.ink)
                    }
                    put(shown.count, nil)
                } else {
                    ops.append(.text(piece, UIRect(x: x, y: line, width: min(w + 2, x0 + width - x + 2), height: lh), pixels: pixels, flags: f, color: ink, alpha: alpha))
                    if let name = span.name { hit(ChatController.nameID + name, UIRect(x: x, y: line, width: tw, height: lh)) }
                    if span.style == .strike { fill(UIRect(x: x, y: line + lh / 2, width: tw, height: max(1, s.rounded())), ink, alpha) }
                    if case .link = span.style { fill(UIRect(x: x, y: line + lh - 4 * s, width: tw, height: max(1, s.rounded())), ink, 0.35) }
                }
                x += w
            }
        }
        return line + lh
    }

    /// A table as GitHub shows it: each column as wide as its cells, sharing the room when they don't fit, their text
    /// wrapping (ChatText.columnWidths); the header row bold and shaded.
    private func table(header: [[ChatSpan]], rows: [[[ChatSpan]]], x: Float, y: Float, width: Float, pixels: Float, color: UInt32, alpha: Float) -> (maxY: Float, width: Float) {
        let count = max(header.count, rows.map(\.count).max() ?? 0)
        guard count > 0 else { return (y, 0) }
        let pad = 10 * s, padY = 5 * s, cw = p.cellWidth
        func extent(_ spans: [ChatSpan], bold: Bool) -> (whole: Float, piece: Float) {
            var whole: Float = 0, piece: Float = 0
            for span in spans {
                if span.style == .code {
                    let w = Float(span.text.count) * cw + 8 * s
                    whole += w
                    piece = max(piece, w)
                    continue
                }
                let f = Self.flags(span.style, bold: bold || span.ink != nil)
                whole += p.width(span.text, pixels: pixels, flags: f)
                for word in span.text.split(separator: " ") { piece = max(piece, p.width(String(word), pixels: pixels, flags: f)) }
            }
            return (whole.rounded(.up), piece.rounded(.up))
        }
        var natural = [Float](repeating: 30 * s, count: count), floors = [Float](repeating: 30 * s, count: count)
        let all = [header] + rows
        for (r, row) in all.enumerated() {
            for (i, cell) in row.enumerated() where i < count {
                let e = extent(cell, bold: r == 0)
                natural[i] = max(natural[i], e.whole + pad * 2)
                floors[i] = max(floors[i], min(e.piece + pad * 2, width / Float(count)))
            }
        }
        let widths = ChatText.columnWidths(natural: natural, floors: floors, room: width)
        let total = widths.reduce(0, +), line = max(1, s.rounded())
        var at = y
        for (r, row) in all.enumerated() {
            let mark = self.mark
            var bottom = at + lineHeight(pixels) + padY * 2, cx = x
            for i in 0..<count {
                let spans = i < row.count ? row[i] : []
                let end = flow(spans, x0: cx + pad, width: max(widths[i] - pad * 2, 1), y: at + padY, pixels: pixels, bold: r == 0, color: color, alpha: alpha)
                bottom = max(bottom, end + padY)
                cx += widths[i]
            }
            if r == 0 { insert([.fill(UIRect(x: x, y: at, width: total, height: bottom - at), color: fg, alpha: 0.05, radius: 0, hover: nil, hoverAlpha: 0)], at: mark) }
            // A line under each row, as the Mac's chat draws them.
            fill(UIRect(x: x, y: bottom - line, width: total, height: line), fg, r == 0 ? 0.2 : 0.1)
            at = bottom
        }
        return (at, min(total, width))
    }
}

/// A block of the Lead's words as laid out, by its place in the message: where it is from the piece's top.
struct ChatPart {
    var n: Int
    var y: Float
    var maxY: Float
}
