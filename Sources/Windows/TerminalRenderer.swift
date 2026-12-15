import CCanvas
import Foundation

/// The terminal's and the chrome's colors, from the current theme. All 0xRRGGBB.
enum TerminalPalette {
    static var current = ThemeColors(ThemeSpecs.solanumDefault)
    static var boldIsBright = false

    /// A theme change easing in, from the colors showing when it began.
    private static var fading: (from: ThemeColors, to: ThemeColors, start: Date)?
    static let fadeDuration = 0.3

    /// Starts easing to `colors` over `fadeDuration`. False when they're showing already (nothing to do); asking again
    /// for the same ones while they're on their way changes nothing (each window asks).
    static func fade(to colors: ThemeColors) -> Bool {
        if let f = fading, f.to == colors { return true }
        guard current != colors else { fading = nil; return false }
        fading = (current, colors, Date())
        return true
    }

    /// One frame of a theme change: `current` moves along, gently at both ends. True while it's still on its way.
    static func stepFade() -> Bool {
        guard let f = fading else { return false }
        let t = min(Float(Date().timeIntervalSince(f.start) / fadeDuration), 1)
        current = t >= 1 ? f.to : ThemeColors.blend(f.from, f.to, t * t * (3 - 2 * t))
        if t >= 1 { fading = nil }
        return fading != nil
    }

    static var background: UInt32 { current.background }
    static var backgroundBottom: UInt32 { current.backgroundBottom }
    static var foreground: UInt32 { current.foreground }
    static var cursor: UInt32 { current.cursor }
    static var selection: UInt32 { current.selection }
    static var accent: UInt32 { current.accent }
    static var chrome: UInt32 { current.chrome }
    static var surface: UInt32 { current.surface }
    static var isDark: Bool { current.isDark }
    static var ansi: [UInt32] { current.ansi }

    static func indexed(_ i: Int) -> UInt32 {
        if i < 16 { return ansi[i] }
        if i < 232 {
            let n = i - 16
            let levels: [UInt32] = [0, 95, 135, 175, 215, 255]
            return levels[n / 36] << 16 | levels[(n / 6) % 6] << 8 | levels[n % 6]
        }
        let g = UInt32(8 + (i - 232) * 10)
        return g << 16 | g << 8 | g
    }

    /// A cell's packed color (`TermColor`), or `fallback` for the default.
    @inline(__always) static func resolve(_ packed: UInt32, default fallback: UInt32) -> UInt32 {
        switch packed >> 24 {
        case 1: return indexed(Int(packed & 0xFF))
        case 2: return packed & 0xFF_FFFF
        default: return fallback
        }
    }

    /// What a tab's pages (a file, Git, Markdown) are drawn on: a well in their card, a shade darker than it (a touch of
    /// the text color on a light theme, where darker's too faint), as the Mac's file panel.
    static var page: UInt32 { isDark ? mix(0x000000, background, 0.22) : mix(foreground, background, 0.05) }

    /// `amount` of `a`, the rest `b`.
    static func mix(_ a: UInt32, _ b: UInt32, _ amount: Float) -> UInt32 {
        func channel(_ shift: UInt32) -> UInt32 {
            let x = Float((a >> shift) & 0xFF), y = Float((b >> shift) & 0xFF)
            return UInt32(x * amount + y * (1 - amount)) << shift
        }
        return channel(16) | channel(8) | channel(0)
    }

    static func tuple(_ rgb: UInt32) -> (UInt8, UInt8, UInt8) {
        (UInt8((rgb >> 16) & 0xFF), UInt8((rgb >> 8) & 0xFF), UInt8(rgb & 0xFF))
    }

    // MARK: Keeping text readable

    /// Settings › Keep text readable on light themes (minimum-contrast), as on the Mac: on a light theme, text too faint
    /// over what's behind it (programs mostly pick their colors for dark backgrounds) is darkened just enough to read.
    static var minimumContrast = true
    private static var contrastCache: [UInt64: UInt32] = [:]

    /// `fg` over `bg`, as it's to be drawn: darkened (or lightened) just enough, its hue kept, when that's asked for and
    /// the theme is light. Text the same color as its background stays that way (that's how programs hide it); dim text
    /// asks less of the color.
    @inline(__always) static func readable(_ fg: UInt32, over bg: UInt32, dim: Bool) -> UInt32 {
        guard minimumContrast, fg != bg, !isDark else { return fg }
        let key = UInt64(fg) << 32 | UInt64(bg) << 1 | (dim ? 1 : 0)
        if let hit = contrastCache[key] { return hit }
        let out = adjusted(fg, over: bg, minimum: dim ? 3 : 4.5)
        if contrastCache.count > 4096 { contrastCache.removeAll() }
        contrastCache[key] = out
        return out
    }

    /// WCAG relative luminance.
    private static func luminance(_ c: (r: Float, g: Float, b: Float)) -> Float {
        func lin(_ v: Float) -> Float { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
    }

    private static func components(_ rgb: UInt32) -> (r: Float, g: Float, b: Float) {
        (Float((rgb >> 16) & 0xFF) / 255, Float((rgb >> 8) & 0xFF) / 255, Float(rgb & 0xFF) / 255)
    }

    /// The Mac's: toward black on a light background (white on a dark one), the least mix that reaches `minimum`.
    static func adjusted(_ fg: UInt32, over bg: UInt32, minimum: Float) -> UInt32 {
        let f = components(fg), b = components(bg), lb = luminance(b)
        let to: Float = lb > 0.18 ? 0 : 1
        func color(_ t: Float) -> (r: Float, g: Float, b: Float) { (f.r + (to - f.r) * t, f.g + (to - f.g) * t, f.b + (to - f.b) * t) }
        func ratio(_ c: (r: Float, g: Float, b: Float)) -> Float {
            let l = luminance(c)
            return (max(l, lb) + 0.05) / (min(l, lb) + 0.05)
        }
        guard ratio(f) < minimum else { return fg }
        var lo: Float = 0, hi: Float = 1
        for _ in 0..<12 {
            let t = (lo + hi) / 2
            if ratio(color(t)) < minimum { lo = t } else { hi = t }
        }
        let c = color(hi)
        func byte(_ v: Float) -> UInt32 { UInt32(max(0, min(255, (v * 255).rounded()))) }
        return byte(c.r) << 16 | byte(c.g) << 8 | byte(c.b)
    }
}

/// Owns a canvas: a window's, or a bitmap for snapshots.
final class Canvas {
    let raw: OpaquePointer
    private(set) var metrics: SolMetrics
    /// Empty space around the terminal, in pixels: 6 at 100% display scaling.
    var padding: Float = 6
    /// An icon pack's SVGs, images and fonts made on this canvas, by their file (see FileIcons); -1 for one that can't be.
    var iconCache: [String: Int32] = [:]
    /// The part of the canvas the terminal has, before padding: all of it unless a window's chrome takes some.
    var terminalArea: UIRect?
    var contentX: Float { (terminalArea?.x ?? 0) + padding }
    var contentY: Float { (terminalArea?.y ?? 0) + padding }

    private init(raw: OpaquePointer) {
        self.raw = raw
        metrics = sol_canvas_metrics(raw)
    }

    convenience init?(window: UnsafeMutableRawPointer, fontPixels: Float) {
        var hr: Int32 = 0
        guard let raw = sol_canvas_create_window(window, fontPixels, &hr) else {
            Canvas.lastError = hr
            return nil
        }
        self.init(raw: raw)
    }

    convenience init?(width: Int, height: Int, fontPixels: Float) {
        var hr: Int32 = 0
        guard let raw = sol_canvas_create_bitmap(Int32(width), Int32(height), fontPixels, &hr) else {
            Canvas.lastError = hr
            return nil
        }
        self.init(raw: raw)
    }

    deinit { sol_canvas_destroy(raw) }

    /// The HRESULT of the last failed creation.
    static var lastError: Int32 = 0

    func setFontPixels(_ pixels: Float) {
        if sol_canvas_set_font_pixels(raw, pixels) >= 0 { metrics = sol_canvas_metrics(raw) }
    }

    func setFont(family: String, pixels: Float, lineHeight: Float) {
        if sol_canvas_set_font(raw, Array(family.utf16) + [0], pixels, lineHeight) >= 0 { metrics = sol_canvas_metrics(raw) }
    }

    // MARK: Pictures

    /// Pictures from files loaded to draw here (the chat's, those in Claude Code's screen, themes'), by what each was
    /// loaded as (-1 for one that can't be), with its size in memory and the last whole frame it was drawn in.
    private var pictures: [String: (image: Int32, bytes: Int, frame: Int)] = [:]
    private var pictureBytes = 0, frame = 0
    /// Past this, those not on screen are let go, the longest unseen first: loaded again if they come back. (The graphics
    /// device holds as much again.)
    private static let pictureLimit = 24 * 1_048_576

    /// A whole frame begins: what was drawn neither in it nor in the one before isn't on screen.
    func frameBegins() { frame += 1 }

    /// The picture kept as `key`, loaded by `load` (which gives its number, below 0 for none) the first time.
    func picture(_ key: String, load: () -> Int32) -> Int32? {
        if let known = pictures[key] {
            pictures[key]!.frame = frame
            return known.image >= 0 ? known.image : nil
        }
        let image = load()
        var w: Int32 = 0, h: Int32 = 0
        if image >= 0 { sol_canvas_image_size(raw, image, &w, &h) }
        let bytes = Int(w) * Int(h) * 4
        pictures[key] = (image, bytes, frame)
        pictureBytes += bytes
        while pictureBytes > Self.pictureLimit,
              let oldest = pictures.filter({ $0.value.bytes > 0 && $0.value.frame < frame - 1 }).min(by: { $0.value.frame < $1.value.frame }) {
            dropPicture(oldest.key)
        }
        return image >= 0 ? image : nil
    }

    /// Lets a picture go now.
    func dropPicture(_ key: String) {
        guard let p = pictures.removeValue(forKey: key) else { return }
        pictureBytes -= p.bytes
        if p.image >= 0 { sol_canvas_free_image(raw, p.image) }
    }

    private var loadedArt: [String: Int32] = [:]
    /// Theme icon pictures' frames and delays, by file and version (see ThemeIcons.swift).
    var loadedFrames: [String: (images: [Int32], delays: [Int32])] = [:]

    /// Draws a piece of Solanum's art (`ArtData`) into a rectangle, from the rendering made for this display scale.
    /// `tint`: every pixel in that color, keeping its shape (a grey symbol drawn in the theme's text color).
    func drawArt(_ name: String, _ r: UIRect, scale: Float, alpha: Float = 1, tint: UInt32? = nil) {
        let art = "\(name)@\(min(max(Int(scale.rounded(.up)), 1), 4))"
        let key = art + (tint.map { ":\($0)" } ?? "")
        var image = loadedArt[key]
        if image == nil {
            guard let encoded = ArtData.images[art], let png = Data(base64Encoded: encoded) else { return }
            if let tint {
                var pixels: UnsafeMutablePointer<UInt8>?
                var w: Int32 = 0, h: Int32 = 0
                let decoded = png.withUnsafeBytes { sol_canvas_decode_png(raw, $0.bindMemory(to: UInt8.self).baseAddress, Int32(png.count), &pixels, &w, &h) }
                guard decoded == 0, let pixels else { return }
                image = sol_canvas_load_rgba(raw, pixels, w, h, tint)
                sol_canvas_free(pixels)
            } else {
                image = png.withUnsafeBytes { sol_canvas_load_image(raw, $0.bindMemory(to: UInt8.self).baseAddress, Int32($0.count)) }
            }
            loadedArt[key] = image
        }
        sol_canvas_draw_image(raw, image ?? -1, r.x, r.y, r.width, r.height, alpha)
    }

    /// Where a picture's drawn part is inside its square, as fractions (0 to 1): its margins aren't even, so centering
    /// the square doesn't center what shows.
    private static var artInk: [String: (x0: Float, y0: Float, x1: Float, y1: Float)] = [:]

    private func inkBounds(_ name: String, size: Int = 4) -> (x0: Float, y0: Float, x1: Float, y1: Float) {
        // The size that's drawn: each is drawn on its own, so its margins round their own way.
        let art = "\(name)@\(size)"
        if let known = Self.artInk[art] { return known }
        var bounds: (x0: Float, y0: Float, x1: Float, y1: Float) = (0, 0, 1, 1)
        if let encoded = ArtData.images[art], let png = Data(base64Encoded: encoded) {
            var pixels: UnsafeMutablePointer<UInt8>?
            var w: Int32 = 0, h: Int32 = 0
            let decoded = png.withUnsafeBytes { sol_canvas_decode_png(raw, $0.bindMemory(to: UInt8.self).baseAddress, Int32(png.count), &pixels, &w, &h) }
            if decoded == 0, let pixels {
                var minX = Int(w), minY = Int(h), maxX = -1, maxY = -1
                for y in 0..<Int(h) { for x in 0..<Int(w) where pixels[(y * Int(w) + x) * 4 + 3] > 40 {
                    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                } }
                if maxX >= minX, maxY >= minY {
                    bounds = (Float(minX) / Float(w), Float(minY) / Float(h), Float(maxX + 1) / Float(w), Float(maxY + 1) / Float(h))
                }
                sol_canvas_free(pixels)
            }
        }
        Self.artInk[art] = bounds
        return bounds
    }

    /// A picture in a button, as a glyph would be: scaled so what shows is `inkHeight` tall, and that (not the picture's
    /// square, whose margins differ) centered in `box`, on whole pixels so it stays sharp.
    func drawArtCentered(_ name: String, in box: UIRect, inkHeight: Float, scale: Float, alpha: Float = 1, tint: UInt32? = nil) {
        let fine = inkBounds(name)
        let side = (inkHeight / max(fine.y1 - fine.y0, 0.01)).rounded()
        // Placed by the margins of the size that's drawn (as `drawArt` picks it), not the finest's.
        let picked = max(scale, side / 16), size = min(max(Int(picked.rounded(.up)), 1), 4), ink = inkBounds(name, size: size)
        let inkMidX = (ink.x0 + ink.x1) / 2 * side, inkMidY = (ink.y0 + ink.y1) / 2 * side
        let x = (box.x + box.width / 2 - inkMidX).rounded(), y = (box.y + box.height / 2 - inkMidY).rounded()
        drawArt(name, UIRect(x: x, y: y, width: side, height: side), scale: picked, alpha: alpha, tint: tint)
    }

    /// A theme's planet (see Core/PlanetArt.swift), as its icon, filling the square `r`: rendered once for each size, at
    /// the exact pixel size, so it stays sharp.
    func drawPlanet(_ planet: PlanetArt.Planet, _ r: UIRect, alpha: Float = 1) {
        let side = Int(min(r.width, r.height).rounded())
        guard side >= 8, side <= 1200 else { return }
        let key = "planet:\(planet.rawValue)@\(side)"
        var image = loadedArt[key]
        if image == nil {
            let pixels = PlanetArt.pixels(planet, size: side, icon: true)
            image = pixels.withUnsafeBufferPointer { sol_canvas_load_rgba(raw, $0.baseAddress, Int32(side), Int32(side), 0xFFFF_FFFF) }
            loadedArt[key] = image
        }
        let x = (r.x + (r.width - Float(side)) / 2).rounded(), y = (r.y + (r.height - Float(side)) / 2).rounded()
        sol_canvas_draw_image(raw, image ?? -1, x, y, Float(side), Float(side), alpha)
    }

    func savePNG(to path: String) -> Bool {
        let wide = Array(path.utf16) + [0]
        return sol_canvas_save_png(raw, wide) >= 0
    }
}

/// A selection in absolute lines, so it stays on the same text as the terminal scrolls.
struct TerminalSelection: Equatable {
    var anchor: (line: Int, col: Int)
    var head: (line: Int, col: Int)

    static func == (a: TerminalSelection, b: TerminalSelection) -> Bool {
        a.anchor == b.anchor && a.head == b.head
    }

    var ordered: (start: (line: Int, col: Int), end: (line: Int, col: Int)) {
        if anchor.line < head.line || (anchor.line == head.line && anchor.col <= head.col) { return (anchor, head) }
        return (head, anchor)
    }

    var isEmpty: Bool { anchor == head }

    /// `ordered`, with an end at the very start of a row moved back to the end of the row above.
    func trimmed(cols: Int) -> (start: (line: Int, col: Int), end: (line: Int, col: Int)) {
        let (start, end) = ordered
        if end.col == 0 && end.line > start.line { return (start: start, end: (line: end.line - 1, col: cols)) }
        return (start: start, end: end)
    }

    @inline(__always) func contains(line: Int, col: Int) -> Bool {
        let (s, e) = ordered
        if line < s.line || line > e.line { return false }
        if line == s.line && col < s.col { return false }
        if line == e.line && col >= e.col { return false }
        return true
    }

    func text(in terminal: Terminal) -> String {
        let (s, e) = ordered
        var out = ""
        for a in s.line...e.line {
            guard let l = terminal.line(abs: a) else { continue }
            let from = a == s.line ? s.col : 0
            if a == e.line && e.col == 0 { break }
            let to = a == e.line ? e.col - 1 : terminal.cols - 1
            out += l.text(from: from, to: to, trim: !l.wrapped)
            if !l.wrapped && a != e.line { out += "\r\n" }
        }
        return out
    }
}

/// Draws a terminal. One function for the window and for snapshots, so a snapshot shows what the window would.
struct TerminalRenderer {
    /// Text left undrawn, by line: "[Image #N]" where its image is drawn instead.
    var hiddenText: [Int: [Range<Int>]] = [:]
    /// Lines (absolute) whose background of this color (packed) isn't painted: a prompt sent to Claude Code, which gets
    /// a box in the theme's colors instead (see PromptBands).
    var plainBackgrounds: [Int: UInt32] = [:]
    let canvas: Canvas
    let terminal: Terminal
    var scrollOffset = 0
    var selection: TerminalSelection?
    /// Find's matches by line (see TerminalFindBar): shaded yellow, the current one orange with black text, as on the Mac.
    var findMatches: [Int: [(start: Int, end: Int, current: Bool)]] = [:]
    /// The line on each row, when output is collapsed (see TerminalPane's collapsed output); else rows run on from the top.
    var lineAtRow: ((Int) -> Int?)?
    /// The cursor's row then, nil when it isn't showing.
    var cursorRow: Int?
    /// How far it can scroll up, for the scroll position; the scrollback's length unless output is collapsed.
    var scrollRange: Int?
    var focused = true
    /// Off for the dark half of a blink.
    var cursorShown = true
    /// The DECSCUSR shape to use when the program hasn't asked for one: 2 block, 4 underline, 6 bar.
    var cursorStyle = 6

    /// Grid size for a client area of this many pixels.
    static func grid(width: Int, height: Int, canvas: Canvas) -> (cols: Int, rows: Int) {
        let w = max((canvas.terminalArea?.width ?? Float(width)) - canvas.padding * 2, 0)
        let h = max((canvas.terminalArea?.height ?? Float(height)) - canvas.padding * 2, 0)
        return (max(Int(w / canvas.metrics.cellWidth), 2), max(Int(h / canvas.metrics.cellHeight), 1))
    }

    /// Returns a negative HRESULT if the frame couldn't be drawn.
    @discardableResult
    func draw() -> Int32 {
        let begun = sol_canvas_begin(canvas.raw, TerminalPalette.background)
        guard begun >= 0 else { return begun }
        drawContents()
        return sol_canvas_end(canvas.raw)
    }

    /// The terminal, within a frame someone else has begun.
    func drawContents() {
        let top = terminal.screenTopAbs - scrollOffset
        for row in 0..<terminal.rows {
            guard let a = lineAtRow.map({ $0(row) }) ?? top + row else { continue }
            if let line = terminal.line(abs: a) { draw(line, abs: a, row: row) }
        }
        drawCursor(top: top)
    }

    /// Some rows of the screen on their own, from `x`, `y` down: a command's page, shown in the chat.
    func drawRows(_ rows: Range<Int>, x: Float, y: Float) {
        let was = canvas.terminalArea
        canvas.terminalArea = UIRect(x: x - canvas.padding, y: y - canvas.padding, width: Float(terminal.cols) * canvas.metrics.cellWidth, height: Float(rows.count) * canvas.metrics.cellHeight)
        defer { canvas.terminalArea = was }
        for (i, row) in rows.enumerated() {
            if let line = terminal.line(abs: terminal.screenTopAbs + row) { draw(line, abs: terminal.screenTopAbs + row, row: i) }
        }
    }

    private func colors(_ cell: Cell, selected: Bool) -> (fg: UInt32, bg: UInt32) {
        var fgPacked = cell.fg
        // Bold in one of the first eight colors takes its bright one, as older terminals did, when asked for.
        if TerminalPalette.boldIsBright, cell.flags.contains(.bold), fgPacked >> 24 == 1, fgPacked & 0xFF < 8 { fgPacked += 8 }
        var fg = TerminalPalette.resolve(fgPacked, default: TerminalPalette.foreground)
        var bg = TerminalPalette.resolve(cell.bg, default: TerminalPalette.background)
        if cell.flags.contains(.inverse) != terminal.reverseVideo { swap(&fg, &bg) }
        if selected { bg = TerminalPalette.selection }
        if cell.flags.contains(.invisible) { fg = bg }
        else if cell.flags.contains(.dim) { fg = TerminalPalette.readable(TerminalPalette.mix(fg, bg, 0.6), over: bg, dim: true) }
        else { fg = TerminalPalette.readable(fg, over: bg, dim: false) }
        return (fg, bg)
    }

    /// Each cell's colors with the selection and find's matches on it; the selection wins, as on the Mac. Worked out once
    /// for the line, a cell like the one before it (most are) taking that one's: they're the most of what a frame costs.
    private func looks(_ line: Line, abs: Int) -> [(fg: UInt32, bg: UInt32)] {
        let plain = plainBackgrounds[abs], matches = findMatches[abs], cols = terminal.cols
        var out: [(fg: UInt32, bg: UInt32)] = []
        out.reserveCapacity(cols)
        var last: Cell?, lastSelected = false, shown: (fg: UInt32, bg: UInt32) = (0, 0)
        for col in 0..<cols {
            let selected = selection?.contains(line: abs, col: col) ?? false
            var cell = line.cell(col)
            if let plain, cell.bg == plain { cell.bg = 0 }
            if let l = last, l.fg == cell.fg, l.bg == cell.bg, l.flags == cell.flags, lastSelected == selected {} else {
                shown = colors(cell, selected: selected)
                last = cell
                lastSelected = selected
            }
            var c = shown
            if !selected, let m = matches?.first(where: { col >= $0.start && col <= $0.end }) {
                if m.current { c = (0x000000, 0xFF9F1C) } else { c.bg = TerminalPalette.mix(TerminalPalette.ansi[3], c.bg, 0.35) }
            }
            out.append(c)
        }
        return out
    }

    private func style(_ flags: CellFlags) -> Int32 {
        (flags.contains(.bold) ? Int32(SOL_STYLE_BOLD) : 0) | (flags.contains(.italic) ? Int32(SOL_STYLE_ITALIC) : 0)
    }

    private func draw(_ line: Line, abs: Int, row: Int) {
        let m = canvas.metrics
        let y = canvas.contentY + Float(row) * m.cellHeight
        let cols = terminal.cols, looks = self.looks(line, abs: abs)

        // Backgrounds first, in runs, so that a glyph overhanging its cell isn't cut off by its neighbor's.
        var col = 0
        while col < cols {
            let start = col
            let bg = looks[col].bg
            col += 1
            while col < cols, looks[col].bg == bg { col += 1 }
            if bg != TerminalPalette.background {
                sol_canvas_fill_rect(canvas.raw, canvas.contentX + Float(start) * m.cellWidth, y,
                                     Float(col - start) * m.cellWidth, m.cellHeight, bg, 1)
            }
        }

        var scalars: [UInt32] = []
        var widths: [UInt8] = []
        var runStart = 0, runColor: UInt32 = 0, runStyle: Int32 = 0
        func flush() {
            guard !scalars.isEmpty else { return }
            sol_canvas_draw_cells(canvas.raw, canvas.contentX + Float(runStart) * m.cellWidth, y, scalars, widths,
                                  Int32(scalars.count), runColor, runStyle)
            scalars.removeAll(keepingCapacity: true)
            widths.removeAll(keepingCapacity: true)
        }
        col = 0
        while col < cols {
            let cell = line.cell(col)
            defer { col += 1 }
            if cell.width == 0 { continue }
            let fg = looks[col].fg
            let cellStyle = style(cell.flags)
            drawDecorations(cell, col: col, y: y, color: fg)
            let extras = line.extras?[col]
            // "[Image #N]" under its thumbnail (see ImageChips) isn't drawn.
            if let covered = hiddenText[abs], covered.contains(where: { $0.contains(col) }) {
                flush()
                continue
            }
            if cell.ch == 0 || cell.ch == 32 || cell.flags.contains(.invisible) {
                flush()
                continue
            }
            if let extras, let base = Unicode.Scalar(cell.ch) {
                flush()
                let text = Array((String(Character(base)) + extras).utf16)
                sol_canvas_draw_text(canvas.raw, canvas.contentX + Float(col) * m.cellWidth, y, Int32(cell.width), text,
                                     Int32(text.count), fg, cellStyle)
                continue
            }
            if !scalars.isEmpty, fg != runColor || cellStyle != runStyle { flush() }
            if scalars.isEmpty {
                runStart = col
                runColor = fg
                runStyle = cellStyle
            }
            scalars.append(cell.ch)
            widths.append(max(cell.width, 1))
        }
        flush()
    }

    private func drawDecorations(_ cell: Cell, col: Int, y: Float, color: UInt32) {
        guard !cell.flags.isDisjoint(with: [.underline, .doubleUnderline, .curlyUnderline, .strike]) else { return }
        let m = canvas.metrics
        let x = canvas.contentX + Float(col) * m.cellWidth
        let width = m.cellWidth * Float(max(cell.width, 1))
        if !cell.flags.isDisjoint(with: CellFlags.anyUnderline) {
            sol_canvas_fill_rect(canvas.raw, x, y + m.underlineY, width, m.lineThickness, color, 1)
        }
        if cell.flags.contains(.doubleUnderline) {
            sol_canvas_fill_rect(canvas.raw, x, y + m.underlineY + m.lineThickness * 2, width, m.lineThickness, color, 1)
        }
        if cell.flags.contains(.strike) {
            sol_canvas_fill_rect(canvas.raw, x, y + m.strikeY, width, m.lineThickness, color, 1)
        }
    }

    private func drawCursor(top: Int) {
        guard terminal.cursorVisible, scrollOffset == 0, cursorShown || !focused else { return }
        let m = canvas.metrics
        let col = min(terminal.cursorX, terminal.cols - 1)
        let row = lineAtRow == nil ? terminal.cursorY : cursorRow
        guard let row, row >= 0, row < terminal.rows else { return }
        let line = terminal.line(abs: terminal.cursorAbs)
        let cell = line?.cell(col) ?? Cell()
        let x = canvas.contentX + Float(col) * m.cellWidth
        let y = canvas.contentY + Float(row) * m.cellHeight
        let width = m.cellWidth * Float(max(cell.width, 1))
        guard focused else {
            sol_canvas_stroke_rect(canvas.raw, x, y, width, m.cellHeight, TerminalPalette.cursor, m.lineThickness)
            return
        }
        switch terminal.cursorShape.flatMap({ $0 == 0 ? nil : $0 }) ?? cursorStyle {
        case 1, 2:
            sol_canvas_fill_rect(canvas.raw, x, y, width, m.cellHeight, TerminalPalette.cursor, 1)
            if cell.ch != 0, cell.ch != 32 {
                var scalar = cell.ch
                var cells = max(cell.width, 1)
                sol_canvas_draw_cells(canvas.raw, x, y, &scalar, &cells, 1, TerminalPalette.background, style(cell.flags))
            }
        case 3, 4:
            sol_canvas_fill_rect(canvas.raw, x, y + m.cellHeight - m.lineThickness * 2, width, m.lineThickness * 2, TerminalPalette.cursor, 1)
        default:
            sol_canvas_fill_rect(canvas.raw, x, y, max(m.lineThickness * 2, 2), m.cellHeight, TerminalPalette.cursor, 1)
        }
    }

}
