import AppKit

// Each worker's thread through a Lead's chat, in the worker's own color (ChatWorkers.swift says whose each part is): its
// name wherever it comes up, a chip where a block opens by naming it, its cards, and a line down the chat's left edge
// beside what's about it. Worked out once for each text and kept, so drawing again costs what it did without it; with no
// workers, none of this runs.

extension NSAttributedString.Key {
    /// Bold or inline code, where a name that's an everyday word is meant as one (WorkerNames.Piece.strong).
    static let chatStrong = NSAttributedString.Key("solanum.chatStrong")
    /// A worker's name drawn as its chip: the chip's color.
    static let workerChip = NSAttributedString.Key("solanum.workerChip")
    /// That chip's worker has left the project.
    static let workerGone = NSAttributedString.Key("solanum.workerGone")
    /// All that stands for "fix-login: " where a block opens with its chip: the worker's name.
    static let workerTag = NSAttributedString.Key("solanum.workerTag")
    /// A worker's name in its color: a click on it shows only what's about that worker.
    static let workerName = NSAttributedString.Key("solanum.workerName")
}

/// The workers' names and colors a chat's drawn with.
struct ChatThreadLook {
    var names = WorkerNames([])
    /// Each worker's color, and that color as text.
    var colors: [String: (color: NSColor, text: NSColor)] = [:]
    /// Those no longer in the project: their chips are faded.
    var gone: [String: WorkerGone] = [:]

    init() {}

    init(_ r: ChatWorkerReader.Result, _ th: Theme) {
        names = r.names
        gone = r.gone
        colors = r.colors.mapValues { i in
            let c = WorkerTint.color(i)
            return (c, WorkerTint.text(c, th))
        }
    }

    /// `a` with `names` in their workers' colors, where `mentions` found them in its `pieces`.
    func color(_ mentions: [WorkerNames.Mention], in a: NSMutableAttributedString, pieces: [(piece: WorkerNames.Piece, at: Int)]) {
        for m in mentions {
            guard let c = colors[m.name]?.text, pieces.indices.contains(m.piece) else { continue }
            let p = pieces[m.piece], n = NSRange(m.range, in: p.piece.text)
            let r = NSRange(location: p.at + n.location, length: n.length)
            mark(r, c, in: a)
            if r.length > 0, NSMaxRange(r) <= a.length { a.addAttribute(.workerName, value: m.name, range: r) }
        }
    }

    private func mark(_ r: NSRange, _ c: NSColor, in a: NSMutableAttributedString) {
        guard r.length > 0, NSMaxRange(r) <= a.length else { return }
        let f = a.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont ?? .systemFont(ofSize: 14)
        a.addAttributes([.foregroundColor: c, .font: Self.semibold(f)], range: r)
    }

    static func semibold(_ f: NSFont) -> NSFont {
        f.isFixedPitch ? .monospacedSystemFont(ofSize: f.pointSize, weight: .semibold) : .systemFont(ofSize: f.pointSize, weight: .semibold)
    }

    /// `a` with every worker it names colored, and the colon after one (a quote's "fix-login:") when `colons`; itself when
    /// it names none.
    func colored(_ a: NSAttributedString, colons: Bool = false) -> NSAttributedString {
        let pieces = Self.pieces(a), found = names.mentions(in: pieces.map(\.piece))
        guard !found.isEmpty else { return a }
        let out = NSMutableAttributedString(attributedString: a)
        color(found, in: out, pieces: pieces)
        if colons {
            for m in found where m.range.upperBound < pieces[m.piece].piece.text.endIndex && pieces[m.piece].piece.text[m.range.upperBound] == ":" {
                guard let c = colors[m.name]?.text else { continue }
                let p = pieces[m.piece]
                mark(NSRange(location: p.at + NSMaxRange(NSRange(m.range, in: p.piece.text)), length: 1), c, in: out)
            }
        }
        return out
    }

    /// Drawn text's runs, for finding names in them, and where each starts.
    static func pieces(_ a: NSAttributedString) -> [(piece: WorkerNames.Piece, at: Int)] {
        var out: [(WorkerNames.Piece, Int)] = []
        let s = a.string as NSString
        a.enumerateAttributes(in: NSRange(location: 0, length: a.length)) { attrs, r, _ in
            out.append((WorkerNames.Piece(text: s.substring(with: r), strong: attrs[.chatStrong] != nil), r.location))
        }
        return out
    }
}

/// One text (a message, a card's words) and whose each of its blocks is, as MarkdownLite draws them in order: worked out
/// the first time it's gone through, and kept with its names colored.
final class ChatThreadText {
    struct Block {
        var worker: String?
        /// Every worker it's about, for showing only one's (ChatFocus).
        var about: [String] = []
        /// The block's text with names colored, and the chip it opens with.
        var text: NSAttributedString?
        /// It opens with a chip.
        var tagged = false
        var table: MarkdownLite.StyledTable?
    }

    let source: String
    let turn: String?
    /// A message of the Lead's: its blocks get lines, and those that open by naming a worker its chip.
    let isMessage: Bool
    private let look: ChatThreadLook
    private var walk: WorkerBlocks
    private var blocks: [Block] = []
    private(set) var at = 0
    /// How many blocks the last drawing showed, and left out as about others.
    var shown = 0, left = 0

    init(_ source: String, turn: String?, isMessage: Bool, look: ChatThreadLook) {
        self.source = source
        self.turn = turn
        self.isMessage = isMessage
        self.look = look
        walk = WorkerBlocks(names: look.names, turn: turn)
    }

    /// From its first block again.
    func start() {
        at = 0
        shown = 0
        left = 0
    }

    func next(_ kind: WorkerBlocks.Kind, _ a: NSAttributedString? = nil) -> Block {
        take {
            guard let a else { let b = walk.next(kind, []); return Block(worker: b.worker, about: b.about) }
            let pieces = ChatThreadLook.pieces(a), b = walk.next(kind, pieces.map(\.piece))
            guard !b.mentions.isEmpty else { return Block(worker: b.worker, about: b.about, text: a) }
            let out = NSMutableAttributedString(attributedString: a)
            look.color(b.mentions, in: out, pieces: pieces)
            var tagged = false
            if isMessage, kind != .other, let t = b.tag, let c = look.colors[t.name] {
                let p = pieces[t.piece], rest = p.at + NSRange(p.piece.text.startIndex..<t.rest, in: p.piece.text).length
                let chip = Self.chip(t.name, c, gone: look.gone[t.name] != nil, like: out.attribute(.paragraphStyle, at: 0, effectiveRange: nil))
                out.replaceCharacters(in: NSRange(location: 0, length: rest), with: chip)
                tagged = true
            }
            return Block(worker: b.worker, about: b.about, text: out, tagged: tagged)
        }
    }

    /// A table: its names as any block's.
    func next(table rows: [[String]]) -> Block {
        take {
            // (Looked for in what's drawn, without its markup: that's where they're colored.)
            let cells = MarkdownLite.cells(rows)
            let found = walk.next(.other, zip(cells.flatMap { $0 }, rows.flatMap { $0 }).map { WorkerNames.Piece(text: $0.string, strong: $1.contains("`") || $1.contains("**")) },
                                  rows: cells.enumerated().flatMap { i, r in Array(repeating: i, count: r.count) })
            guard !found.mentions.isEmpty else { return Block(worker: found.worker, about: found.about) }
            var n = 0
            let styled = cells.map { row in
                row.map { cell -> NSAttributedString in
                    defer { n += 1 }
                    let mine = found.mentions.filter { $0.piece == n }
                    guard !mine.isEmpty else { return cell }
                    let out = NSMutableAttributedString(attributedString: cell)
                    look.color(mine.map { var m = $0; m.piece = 0; return m }, in: out, pieces: [(WorkerNames.Piece(text: cell.string), 0)])
                    return out
                }
            }
            return Block(worker: found.worker, about: found.about, table: MarkdownLite.StyledTable(styled))
        }
    }

    func rule() {
        _ = take { _ = walk.next(.rule); return Block() }
    }

    private func take(_ make: () -> Block) -> Block {
        defer { at += 1 }
        if blocks.indices.contains(at) { return blocks[at] }
        let b = make()
        blocks.append(b)
        return b
    }

    // MARK: The chip in text

    static let chipFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    /// Left of the square, the square, and right of it; past the name; and to the text after.
    private static let pad: CGFloat = 7, square: CGFloat = 8, gap: CGFloat = 6
    static let chipEnd: CGFloat = 9
    private static let after: CGFloat = 7

    /// The name with room around it for its chip, which is drawn behind it (ChatCanvas.drawTag): text like the rest, so it's
    /// laid out, selected and found with it.
    static func chip(_ name: String, _ c: (color: NSColor, text: NSColor), gone: Bool, like para: Any?) -> NSAttributedString {
        let space = PageCanvas.textWidth("\u{00A0}", chipFont)
        var base: [NSAttributedString.Key: Any] = [.font: chipFont, .foregroundColor: gone ? WorkerTint.faded(c.text) : c.text, .workerTag: name,
                                                   .paragraphStyle: para ?? NSParagraphStyle.default]
        if gone { base[.workerGone] = true }
        let out = NSMutableAttributedString(string: "\u{00A0}", attributes: base.merging([.workerChip: c.color, .kern: pad + square + gap - space]) { $1 })
        out.append(NSAttributedString(string: name, attributes: base.merging([.workerChip: c.color]) { $1 }))
        out.append(NSAttributedString(string: " ", attributes: base.merging([.kern: chipEnd + after - space]) { $1 }))
        return out
    }

    /// `range` of drawn text as it's copied or quoted: a chip as "fix-login: ".
    static func plain(_ a: NSAttributedString, _ range: NSRange) -> String {
        let s = a.string as NSString
        var tag = NSRange()
        guard a.length > 0, let name = a.attribute(.workerTag, at: 0, longestEffectiveRange: &tag, in: NSRange(location: 0, length: a.length)) as? String else { return s.substring(with: range) }
        let cut = NSIntersectionRange(range, tag)
        guard cut.length > 0 else { return s.substring(with: range) }
        let rest = s.substring(with: NSRange(location: NSMaxRange(cut), length: NSMaxRange(range) - NSMaxRange(cut)))
        return (cut.length >= tag.length - 1 && !rest.isEmpty ? name + ": " : s.substring(with: cut).trimmingCharacters(in: .whitespaces)) + rest
    }
}

extension ChatCanvas {
    /// A stretch of the chat that's about one worker, or (nil) nobody's or several's, which breaks the line.
    struct ThreadBar {
        var worker: String?
        var top: CGFloat, end: CGFloat
    }

    /// `text` as its blocks are drawn (`key`: its place in the chat); nil with no workers.
    func threadText(_ key: String, _ text: String, turn: String?, isMessage: Bool) -> ChatThreadText? {
        guard !look.names.isEmpty else { return nil }
        if let t = threadTexts[key], t.source == text, t.turn == turn {
            t.start()
            return t
        }
        let t = ChatThreadText(text, turn: turn, isMessage: isMessage, look: look)
        threadTexts[key] = t
        return t
    }

    /// Adds a stretch drawn from `top` to `end`: one line with the one before when they're the same worker's.
    func threadBar(_ worker: String?, _ top: CGFloat, _ end: CGFloat) {
        guard !measuring, !look.names.isEmpty else { return }
        if let l = bars.last, l.worker == worker, l.end <= top + 1, bars.count > barsFrom { bars[bars.count - 1].end = end } else { bars.append(ThreadBar(worker: worker, top: top, end: end)) }
    }

    /// The lines, unbroken from block to block and message to message of the same worker's.
    func drawThreadLines(x: CGFloat) {
        guard !measuring, !bars.isEmpty else { return }
        var i = 0
        while i < bars.count {
            let b = bars[i]
            var end = b.end
            i += 1
            guard let w = b.worker, let c = look.colors[w]?.color else { continue }
            while i < bars.count, bars[i].worker == w { end = bars[i].end; i += 1 }
            fill(NSRect(x: x - 6, y: b.top, width: WorkerTint.lineWidth, height: end - b.top), c, radius: WorkerTint.lineWidth / 2)
        }
    }

    // MARK: Chips

    /// A worker's chip heading its card; its width.
    @discardableResult
    func workerChip(_ name: String, x: CGFloat, y: CGFloat, maxWidth: CGFloat) -> CGFloat {
        let w = nameChip(name, look.colors[name] ?? (th.dimText, th.foreground), gone: look.gone[name] != nil, small: false, x: x, y: y, maxWidth: maxWidth)
        nameHit(name, NSRect(x: x, y: y, width: w, height: 23))
        return w
    }

    /// The chip behind the name a block opens with, laid out with its text at `r`.
    func drawTag(_ a: NSAttributedString, _ l: NSLayoutManager, in r: NSRect) {
        var named = NSRange()
        guard let c = a.attribute(.workerChip, at: 0, longestEffectiveRange: &named, in: NSRange(location: 0, length: a.length)) as? NSColor else { return }
        let last = l.glyphIndexForCharacter(at: NSMaxRange(named))
        let line = l.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil), from = l.location(forGlyphAt: 0), to = l.location(forGlyphAt: last)
        let mid = r.minY + line.minY + from.y - ChatThreadText.chipFont.capHeight / 2
        chipShape(NSRect(x: r.minX + line.minX + from.x, y: mid - 10, width: to.x - from.x + ChatThreadText.chipEnd, height: 20), c, gone: a.attribute(.workerGone, at: 0, effectiveRange: nil) != nil, pad: 7)
    }

    /// A tool call's line with the workers it was on in their colors; nil when it's on none.
    func named(_ label: String, _ workers: [String], font: NSFont, color: NSColor) -> NSAttributedString? {
        guard !workers.isEmpty, !look.names.isEmpty else { return nil }
        let key = label + "\u{1}" + workers.joined(separator: "\u{1}") + "\u{1}\(color.alphaComponent)"
        if let a = namedLabels[key] { return a }
        let a = NSMutableAttributedString(string: label, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: Self.para()])
        let piece = WorkerNames.Piece(text: label, strong: true)
        look.color(WorkerNames(workers).mentions(in: [piece]), in: a, pieces: [(piece, 0)])
        if namedLabels.count > 2000 { namedLabels = [:] }
        namedLabels[key] = a
        return a
    }

    /// One line of it, cut off with … to fit.
    func label(_ a: NSAttributedString, x: CGFloat, y: CGFloat, width: CGFloat) {
        let r = NSRect(x: x, y: y, width: max(0, width), height: 18)
        if visible(r) { a.draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]) }
        // Its names take a click of their own, as far as they show.
        guard !measuring else { return }
        a.enumerateAttribute(.workerName, in: NSRange(location: 0, length: a.length)) { name, at, _ in
            guard let name = name as? String else { return }
            let from = a.attributedSubstring(from: NSRange(location: 0, length: at.location)).size().width
            guard from < r.width else { return }
            nameHit(name, NSRect(x: r.minX + from, y: r.minY, width: min(a.attributedSubstring(from: at).size().width, r.width - from), height: r.height))
        }
    }
}

extension PageCanvas {
    /// A worker's name on its color, with its square: heading a card, or (`small`) in a row of "Needs you". Its width.
    @discardableResult
    func nameChip(_ name: String, _ c: (color: NSColor, text: NSColor), gone: Bool, small: Bool, x: CGFloat, y: CGFloat, maxWidth: CGFloat) -> CGFloat {
        let f = small ? NSFont.systemFont(ofSize: 12, weight: .semibold) : NSFont.systemFont(ofSize: 13, weight: .semibold)
        let pad: CGFloat = small ? 7 : 8, end: CGFloat = small ? 9 : 10
        let tw = min(PageCanvas.textWidth(name, f), maxWidth - pad - 14 - end)
        let r = NSRect(x: x, y: y, width: tw + pad + 14 + end, height: small ? 20 : 23)
        chipShape(r, c.color, gone: gone, pad: pad)
        text(name, f, gone ? WorkerTint.faded(c.text) : c.text, x: r.minX + pad + 14, y: r.minY + (small ? 2.5 : 3), width: tw + 1)
        return r.width
    }

    /// `gone`: its worker's left the project, so it's gray, and its square only an outline.
    func chipShape(_ r: NSRect, _ c: NSColor, gone: Bool, pad: CGFloat) {
        let square = NSRect(x: r.minX + pad, y: r.midY - 4, width: 8, height: 8)
        guard !gone else {
            fill(r, Config.shared.theme.foreground.withAlphaComponent(0.07), radius: r.height / 2)
            return stroke(square, WorkerTint.faded(c), radius: 2.5, width: 1.5)
        }
        fill(r, c.withAlphaComponent(0.26), radius: r.height / 2)
        fill(square, c, radius: 2.5)
    }
}
