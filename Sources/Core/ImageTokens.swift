import Foundation

/// Images pasted into Claude Code, as its screen shows them: "[Image #N]" where one's typed in the prompt, and
/// "⎿  [Image #8] [Image #9]" under a sent prompt, listing what went with it. The terminal-side logic for drawing the
/// images there (see ImageChips on the Mac and on Windows): which text is an image, which lines are attachment lists,
/// and how thumbnails share the space they get. Plain data, so both apps use the same rules.
enum ImageTokens {
    struct Token: Equatable {
        /// Column of the "[".
        let start: Int
        /// Columns, "[" to "]".
        let length: Int
        let number: Int
    }

    static let fileExtensions = ["png", "jpg", "jpeg", "gif", "webp"]

    /// Claude Code's file for image `n` in a session's images folder (`dir` ending in a separator), and when it was
    /// written. A resumed session keeps its folder but numbers its images from 1 again, so "1.png" from before can sit
    /// beside the new "1.jpg", or be written over: the newest is the one meant.
    static func newestFile(_ n: Int, in dir: String) -> (path: String, modified: Date)? {
        let fm = FileManager.default
        return fileExtensions.compactMap { ext -> (String, Date)? in
            let path = dir + "\(n).\(ext)"
            guard let date = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return nil }
            return (path, date)
        }.max { $0.1 < $1.1 }
    }

    /// Blank in Claude Code's output, which lays out with no-break spaces.
    static func isSpace(_ ch: UInt32) -> Bool { ch == 0 || ch == 0x20 || ch == 0xA0 }

    /// "[Image #N]" runs on a line.
    static func tokens(_ line: Line) -> [Token] {
        let c = line.cells
        let word = Array("Image #".unicodeScalars.map(\.value))
        var out: [Token] = []
        var i = 0
        while i < c.count {
            guard c[i].ch == 0x5B, i + 1 + word.count < c.count else { i += 1; continue }
            var ok = true
            // Claude Code skips over cells that are already blank, so its "space" can be an empty cell.
            for (k, w) in word.enumerated() where w == 0x20 ? !isSpace(c[i + 1 + k].ch) : c[i + 1 + k].ch != w {
                ok = false
                break
            }
            var j = i + 1 + word.count
            var n = 0
            while ok, j < c.count, c[j].ch >= 0x30, c[j].ch <= 0x39, n < 100_000 { n = n * 10 + Int(c[j].ch - 0x30); j += 1 }
            if ok, j > i + 1 + word.count, j < c.count, c[j].ch == 0x5D {
                out.append(Token(start: i, length: j - i + 1, number: n))
                i = j + 1
            } else {
                i += 1
            }
        }
        return out
    }

    /// A sent prompt's attachments, "⎿  [Image #8] [Image #9]", as Claude Code lists them under it. Nil for any other
    /// line: an image mentioned in the middle of text stays text.
    static func attachments(_ line: Line) -> [Token]? {
        let c = line.cells
        guard let mark = c.firstIndex(where: { !isSpace($0.ch) }), c[mark].ch == 0x23BF else { return nil }
        let found = tokens(line)
        guard !found.isEmpty else { return nil }
        var covered = Set<Int>()
        for t in found { covered.formUnion(t.start..<(t.start + t.length)) }
        for x in (mark + 1)..<max(mark + 1, line.trimmedLength) where !covered.contains(x) && !isSpace(c[x].ch) { return nil }
        return found
    }

    /// Whether a line is empty: room for a thumbnail taller than one row.
    static func isBlank(_ line: Line) -> Bool { !line.cells.contains { !isSpace($0.ch) || $0.bg != 0 } }

    struct Rect: Equatable {
        var x: Double, y: Double, width: Double, height: Double
        var maxX: Double { x + width }
        var maxY: Double { y + height }
    }

    // MARK: Room for bigger thumbnails

    /// How tall a strip of thumbnails grows: about three times what fits in the blank rows it's given (at least eight
    /// rows' worth), but no taller than its tallest image or 45% of the terminal. Never less than it's given.
    static func grownHeight(available: Double, cell: Double, tallest: Double, view: Double) -> Double {
        let want = max(available * 3, thumbnailHeight(cell: cell))
        return max(available, min(want, tallest, view * 0.45))
    }

    /// How tall a picture's thumbnail is, in the terminal's strips and the chat's alike: eight rows of the terminal's
    /// text (less a little), and no taller than the tallest picture, so a small one isn't blown up.
    static func thumbnailHeight(cell: Double, tallest: Double = .infinity) -> Double {
        max(min(cell * 8 - 6, tallest), min(cell * 2, cell * 8 - 6))
    }

    /// A thumbnail's width at height `h`, keeping its picture's shape, within limits (no narrower than 3:4, no wider
    /// than 5:2); a picture with no size is taken as 3:2.
    static func thumbnailWidth(_ width: Double, _ height: Double, at h: Double) -> Double {
        guard width > 0, height > 0 else { return (h * 1.5).rounded() }
        return (h * min(max(width / height, 0.75), 2.5)).rounded()
    }

    /// Thumbnails in one row, `gap` apart from `start`: each one's left edge and width, and the row's whole width.
    static func row(_ sizes: [(width: Double, height: Double)], height h: Double, gap: Double, start: Double = 0) -> (xs: [(x: Double, width: Double)], width: Double) {
        var x = start
        var out: [(x: Double, width: Double)] = []
        for s in sizes {
            let w = thumbnailWidth(s.width, s.height, at: h)
            out.append((x, w))
            x += w + gap
        }
        return (out, out.isEmpty ? 0 : x - gap - start)
    }

    /// A row `content` wide shown in `visible`: how far it can scroll, and `offset` kept within that.
    static func clampScroll(_ offset: Double, content: Double, visible: Double) -> Double {
        max(0, min(offset, content - visible))
    }

    /// A strip that grows: the text above `top` (its first row's top, as the terminal lays rows out) is drawn `by` higher.
    struct Lift: Equatable {
        var top: Double
        var by: Double
    }

    /// The parts of the terminal to draw, top to bottom of the screen read from the bottom up: each `from` (inclusive)
    /// to `to` (exclusive) in the terminal's own layout, drawn `shift` higher. The first part is below every lift and
    /// doesn't move; each lift moves everything above it by its own amount and the ones below's.
    static func segments(_ lifts: [Lift]) -> [(from: Double, to: Double, shift: Double)] {
        let sorted = lifts.filter { $0.by > 0 }.sorted { $0.top > $1.top }
        var out: [(Double, Double, Double)] = []
        var upper = Double.infinity, shift = 0.0
        for l in sorted {
            out.append((l.top, upper, shift))
            upper = l.top
            shift += l.by
        }
        out.append((-Double.infinity, upper, shift))
        return out
    }

    /// How far up a strip's own space moves (by the lifts below it), its top then grown upward by its own `by`.
    static func stripShift(top: Double, _ lifts: [Lift]) -> Double {
        lifts.filter { $0.by > 0 && $0.top > top }.reduce(0) { $0 + $1.by }
    }

    /// Where a point drawn at `y` is in the terminal's own layout (for clicks and selection), or nil in a strip's added
    /// room, where there's no text.
    static func unlift(_ y: Double, _ lifts: [Lift]) -> Double? {
        for s in segments(lifts) where y + s.shift >= s.from && y + s.shift < s.to { return y + s.shift }
        return nil
    }

    /// Thumbnails in rows across `area`, for images of these pixel sizes: all one height, as tall as fits (wrapping onto
    /// more rows when there are many) but no taller than the largest image, each keeping its shape within limits. At the
    /// top of the area, or the bottom. Each rectangle is for the image at the same index.
    static func wrap(_ sizes: [(width: Double, height: Double)], in area: Rect, bottom: Bool, minHeight: Double, gap: Double = 6) -> [Rect] {
        guard !sizes.isEmpty, area.width > 20 else { return [] }
        let shapes = sizes.map { s -> (aspect: Double, natural: Double) in
            guard s.width > 0, s.height > 0 else { return (1.5, area.height) }
            return (min(max(s.width / s.height, 0.75), 2.5), s.height)
        }
        let tallest = shapes.map { max($0.natural, minHeight) }.max() ?? area.height
        func lines(_ h: Double) -> [[(Int, Double, Double)]] {
            var out: [[(Int, Double, Double)]] = [[]]
            var x = 0.0
            let ih = min(h, tallest)
            for (i, shape) in shapes.enumerated() {
                let w = (ih * shape.aspect).rounded()
                if x > 0, x + w > area.width { out.append([]); x = 0 }
                out[out.count - 1].append((i, w, ih))
                x += w + gap
            }
            return out
        }
        var h = area.height
        var rows = lines(h)
        while h > minHeight, Double(rows.count) * h + Double(rows.count - 1) * gap > area.height {
            h = max(minHeight, h - 2)
            rows = lines(h)
        }
        let total = rows.reduce(0.0) { $0 + ($1.map(\.2).max() ?? 0) } + Double(rows.count - 1) * gap
        var y = bottom ? area.maxY - total : area.y
        var out = [Rect](repeating: Rect(x: 0, y: 0, width: 0, height: 0), count: sizes.count)
        for row in rows {
            var x = area.x
            let rowH = row.map(\.2).max() ?? 0
            for (i, w, ih) in row {
                out[i] = Rect(x: x, y: bottom ? y + rowH - ih : y, width: w, height: ih)
                x += w + gap
            }
            y += rowH + gap
        }
        return out
    }
}

extension Terminal {
    func imageNumbers(in rows: ClosedRange<Int>) -> Set<Int> {
        var numbers = Set<Int>()
        for a in rows {
            guard let row = line(abs: a) else { continue }
            for token in ImageTokens.tokens(row) { numbers.insert(token.number) }
        }
        return numbers
    }
}
