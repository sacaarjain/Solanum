import Foundation

/// Lays out a piece of the chat as ops (see ChatPaint.swift): text wrapped at words, markdown as GitHub shows it (with
/// tables whose cells wrap), code, badges, buttons and cards. Coordinates are relative to where the piece starts.
final class ChatBuilder {
    let p: ChatPaint
    private(set) var ops: [ChatOp] = []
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

    /// Markdown in `width` from (x, y), as GitHub shows it: returns its height.
    func markdown(_ source: String, x: Float, y: Float, width: Float, color: UInt32? = nil, alpha: Float = 1, pixels: Float? = nil) -> Float {
        let px = pixels ?? ChatLook.body * s, ink = color ?? fg
        var at = y, first = true
        for block in MarkdownDoc.parse(source) {
            if !first { at += 8 * s }
            first = false
            switch block {
            case .heading(let level, let spans):
                let sizes: [Float] = [20, 17, 15.5, 14.5, 14, 14]
                at += (level <= 2 ? 4 : 2) * s
                at = flow(spans, x0: x, width: width, y: at, pixels: sizes[min(max(level, 1), 6) - 1] * s, bold: true, color: ink, alpha: alpha)
            case .paragraph(let spans):
                at = flow(spans, x0: x, width: width, y: at, pixels: px, color: ink, alpha: alpha)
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
                at = flow(spans, x0: textX, width: width - (textX - x), y: at, pixels: px, color: ink, alpha: alpha * (checked == true ? 0.6 : 1))
                at -= 4 * s  // a list's items sit closer than paragraphs
            case .quote(let spans):
                let top = at
                at = flow(spans, x0: x + 14 * s, width: width - 14 * s, y: at, pixels: px, color: ink, alpha: alpha * 0.7)
                fill(UIRect(x: x, y: top, width: 3 * s, height: at - top), ink, 0.25, radius: 1.5 * s)
            case .code(_, let lines):
                let inner = 12 * s
                let mark = self.mark
                let h = mono(lines.joined(separator: "\n"), x: x + inner, y: at + inner, width: width - inner * 2, color: ink, alpha: alpha)
                let box = UIRect(x: x, y: at, width: width, height: h + inner * 2)
                insert([.fill(box, color: TerminalPalette.isDark ? 0x000000 : fg, alpha: TerminalPalette.isDark ? 0.25 : 0.05, radius: 8 * s, hover: nil, hoverAlpha: 0)], at: mark)
                at = box.maxY
            case .table(let header, let rows):
                at = table(header: header, rows: rows, x: x, y: at, width: width, pixels: px, color: ink, alpha: alpha)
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

    /// Styled text from `x0` in `width`, wrapping at spaces, from `y`. Returns where it ends.
    func flow(_ spans: [MarkdownDoc.Span], x0: Float, width: Float, y: Float, pixels: Float, bold: Bool = false, color: UInt32, alpha: Float = 1) -> Float {
        let lh = lineHeight(pixels), cw = p.cellWidth
        var x = x0, line = y
        for span in spans {
            let f = Self.flags(span.style, bold: bold)
            var ink = color
            if case .link = span.style { ink = TerminalPalette.accent }
            let isCode = span.style == .code
            // Code breaks where it must, never at its spaces; text at its words, newlines kept.
            let pieces: [String] = isCode ? [span.text] : span.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().flatMap { i, l in
                (i > 0 ? ["\n"] : []) + ChatText.words(String(l))
            }
            for piece in pieces {
                if piece == "\n" { x = x0; line += lh; continue }
                let trimmed = isCode ? piece : String(piece.reversed().drop { $0 == " " }.reversed())
                let w = isCode ? Float(piece.count) * cw + 8 * s : p.width(piece, pixels: pixels, flags: f)
                let tw = isCode ? w : p.width(trimmed, pixels: pixels, flags: f)
                if x > x0, x + tw > x0 + width {
                    x = x0
                    line += lh
                }
                if isCode {
                    let ch = p.cellHeight
                    fill(UIRect(x: x, y: line + (lh - ch) / 2 - 1 * s, width: min(w, x0 + width - x), height: ch + 2 * s), fg, 0.10, radius: 4 * s)
                    let fit = max(Int((x0 + width - x - 8 * s) / max(cw, 1)), 1)
                    ops.append(.mono(String(piece.prefix(fit)), x: x + 4 * s, y: line + (lh - ch) / 2, color: color, alpha: alpha, bold: false))
                } else {
                    ops.append(.text(piece, UIRect(x: x, y: line, width: min(w + 2, x0 + width - x + 2), height: lh), pixels: pixels, flags: f, color: ink, alpha: alpha))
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
    private func table(header: [[MarkdownDoc.Span]], rows: [[[MarkdownDoc.Span]]], x: Float, y: Float, width: Float, pixels: Float, color: UInt32, alpha: Float) -> Float {
        let count = max(header.count, rows.map(\.count).max() ?? 0)
        guard count > 0 else { return y }
        let pad = 10 * s, padY = 5 * s, cw = p.cellWidth
        func extent(_ spans: [MarkdownDoc.Span], bold: Bool) -> (whole: Float, piece: Float) {
            var whole: Float = 0, piece: Float = 0
            for span in spans {
                if span.style == .code {
                    let w = Float(span.text.count) * cw + 8 * s
                    whole += w
                    piece = max(piece, w)
                    continue
                }
                let f = Self.flags(span.style, bold: bold)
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
        return at
    }
}
