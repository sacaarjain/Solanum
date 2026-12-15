import CCanvas
import Foundation
import WinSDK

// A sheet over the window, as the Mac's (ProjectSheet in ProjectSheets.swift): the window dims, and a card in the middle
// holds a form. Drawn by Solanum in the theme's colors, with DialogView's card (Windows 11's ContentDialog): its buttons
// on a darker strip along the bottom, the main one in the accent color.
//
// The form is drawn by its owner's `content`, from the top of the card down, in points (the painter scales them), with
// the kit here: labels, one-line and wrapping fields (TextFieldState under them, so they edit as every field does:
// caret, selection, copy and paste, undo), segmented choices, checkboxes with a dim line under them, a dropdown (the
// window's menu, under it), lines of red under what's wrong, and buttons. Tab and Shift+Tab go from field to field, Enter
// in a one-line field presses the main button (`onSubmit`), and Esc or Cancel closes it. While it's open it has the
// keyboard and the mouse (TerminalWindow routes them here, as it does the palette's and a dialog's); closed, the
// terminal has them back.

final class Sheet {
    /// A field on the card: one line (Enter presses the main button) or several (Enter is a new line there).
    final class Field {
        var state: TextFieldState
        let placeholder: String
        let lines: Int
        /// Its text centered across it (a number's field).
        var centred = false
        /// Where its text went in the last frame drawn; nil when it wasn't drawn (hidden), so Tab passes it by.
        fileprivate(set) var rect: UIRect?
        fileprivate var mouse = FieldMouse()
        fileprivate var scrollY: Float = 0
        fileprivate var wrapped: (text: String, width: Float, pixels: Float, lines: [Range<Int>])?
        fileprivate var lastPress: (time: DWORD, x: Float, y: Float, clicks: Int)?
        fileprivate var dragging = false

        var text: String { state.text }
        var multiline: Bool { lines > 1 }

        fileprivate init(_ value: String, placeholder: String, lines: Int) {
            state = TextFieldState(value, multiline: lines > 1)
            self.placeholder = placeholder
            self.lines = lines
        }

        /// Puts `s` in it, as if typed over everything (tests, a picked value).
        func set(_ s: String) {
            state.selectAll()
            if s.isEmpty { state.deleteSelection() } else { state.insert(s) }
        }
    }

    /// The card's width, in points (narrower in a narrow window).
    let width: Float
    private(set) var fields: [Field] = []
    private(set) weak var focused: Field?
    /// Enter in a one-line field, or with no field focused: the main button.
    var onSubmit: (() -> Void)?
    /// Draws the form (see SheetPaint) and returns its height in points.
    var content: ((SheetPaint) -> Float)?
    /// A click outside the card closes it (the Web Pages site sheet, as on the Mac).
    var closesOnOutsideClick = false
    /// Closed, however it was (Esc, Cancel, done).
    var onClose: (() -> Void)?

    // Set by the window that shows it.
    var invalidate: () -> Void = {}
    var dismiss: () -> Void = {}
    var openMenu: (_ items: [MenuItem], _ under: UIRect) -> Void = { _, _ in }

    fileprivate(set) var hover: String?
    fileprivate(set) var pressed: String?
    fileprivate var hits: [(rect: UIRect, id: String, run: () -> Void)] = []
    private(set) var card = UIRect(x: 0, y: 0, width: 0, height: 0)
    fileprivate var footerTop: Float?
    private var pendingSurrogate: UInt16?
    private var pressedOutside = false
    /// The canvas it was last drawn on, for measuring text where the mouse lands.
    private var canvas: Canvas?
    /// What's wrong, as the last frame said it (in red), for tests.
    fileprivate(set) var testErrors: [String] = []
    private var scale: Float = 1

    init(width: Float) {
        self.width = width
    }

    /// A field, in the order Tab goes through them.
    func field(_ value: String, placeholder: String, lines: Int = 1) -> Field {
        let f = Field(value, placeholder: placeholder, lines: lines)
        fields.append(f)
        return f
    }

    func redraw() { invalidate() }

    func close() { dismiss() }

    /// Gone from the window: its owner hears, and the closures that hold it (its form's, its buttons') let it go.
    func closed() {
        let then = onClose
        onClose = nil
        content = nil
        onSubmit = nil
        hits = []
        focused = nil
        then?()
    }

    /// Gives `field` the keyboard, its text all selected as Tab leaves it.
    func focus(_ field: Field?, selectAll: Bool = false) {
        focused = field
        if selectAll, let f = field, !f.multiline { f.state.selectAll() }
        invalidate()
    }

    /// The first field, as the sheet opens.
    func focusFirst() { focus(fields.first) }

    // MARK: Drawing

    func draw(on canvas: Canvas, width w: Float, height h: Float, scale s: Float) {
        self.canvas = canvas
        scale = s
        let c = canvas.raw, fg = TerminalPalette.foreground
        let cw = min((width * s).rounded(), w - 32 * s)
        // Measured first: the card's height is the form's.
        let measure = SheetPaint(sheet: self, canvas: canvas, scale: s, x: 0, y: 0, width: cw / s, measuring: true)
        footerTop = nil
        let contentHeight = (content?(measure) ?? 0) * s
        card = UIRect(x: ((w - cw) / 2).rounded(), y: max((20 * s).rounded(), ((h - contentHeight) / 2.4).rounded()), width: cw, height: contentHeight.rounded())

        // The window behind dims; the card and its shadow, one color throughout as the Mac's (no strip under its buttons).
        sol_canvas_fill_rect(c, 0, 0, w, h, 0x000000, TerminalPalette.isDark ? 0.45 : 0.3)
        // As the Mac's: 14-point corners, a deep soft shadow below it, a faint outline.
        let r = card, radius = 14 * s
        for k in 1...4 {
            let k = Float(k)
            sol_canvas_fill_rounded(c, r.x - k * 3 * s, r.y - k * 2 * s + 10 * s, r.width + k * 6 * s, r.height + k * 6 * s, radius + k * 3 * s, 0x000000, 0.07)
        }
        sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, radius, Sheet.body, 1)
        sol_canvas_stroke_rounded(c, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, radius, fg, TerminalPalette.isDark ? 0.14 : 0.16, 1)

        hits = []
        testErrors = []
        for f in fields { f.rect = nil }
        let paint = SheetPaint(sheet: self, canvas: canvas, scale: s, x: r.x, y: r.y, width: cw / s, measuring: false)
        footerTop = nil
        _ = content?(paint)
        // The field with the keyboard was hidden (a choice changed): the next one shown has it.
        if let f = focused, f.rect == nil { focused = fields.first { $0.rect != nil } }
    }

    /// The Mac's card: the background a little toward white (toward black, on a light theme).
    static var body: UInt32 { TerminalPalette.mix(TerminalPalette.isDark ? 0xFFFFFF : 0x000000, TerminalPalette.background, TerminalPalette.isDark ? 0.07 : 0.02) }
    static var strip: UInt32 { TerminalPalette.mix(0x000000, body, TerminalPalette.isDark ? 0.18 : 0.04) }

    /// Where the focused field's caret is, in the window, for the system caret (which places an IME's window there).
    var caretRect: UIRect? {
        guard let f = focused, let r = f.rect, let canvas else { return nil }
        let pixels = Sheet.fieldPixels * scale
        if f.multiline {
            let lh = Sheet.lineHeight * scale
            let lines = layOut(f, width: r.width, canvas: canvas)
            let i = Sheet.line(of: f.state.caret, in: lines, text: f.text)
            let chars = Array(f.text)
            let x = Sheet.measure(String(chars[lines[i].lowerBound..<min(f.state.caret, lines[i].upperBound)]), pixels, canvas)
            return UIRect(x: r.x + x, y: r.y + Float(i) * lh - f.scrollY, width: 1, height: lh)
        }
        let painter = FieldPainter(canvas: canvas, scale: scale, pixels: Sheet.fieldPixels)
        let shift = f.centred ? 0 : painter.scroll(f.state, in: r)
        let x = Sheet.measure(f.state.beforeCaret, pixels, canvas) - shift + (f.centred ? Sheet.centreOffset(f, r, pixels, canvas) : 0)
        return UIRect(x: r.x + x, y: r.y, width: 1, height: r.height)
    }

    // MARK: Fields' text

    static let fieldPixels: Float = 13
    static let lineHeight: Float = 18

    static func measure(_ s: String, _ pixels: Float, _ canvas: Canvas) -> Float {
        guard !s.isEmpty else { return 0 }
        let units = Array(s.utf16)
        return sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels, 0)
    }

    fileprivate static func centreOffset(_ f: Field, _ r: UIRect, _ pixels: Float, _ canvas: Canvas) -> Float {
        max(0, ((r.width - measure(f.text, pixels, canvas)) / 2).rounded())
    }

    /// A wrapping field's lines, as ranges of its characters (a line's break not in it), wrapped at spaces to `width`.
    fileprivate func layOut(_ f: Field, width: Float, canvas: Canvas) -> [Range<Int>] {
        let pixels = Sheet.fieldPixels * scale
        if let w = f.wrapped, w.text == f.text, w.width == width, w.pixels == pixels { return w.lines }
        let chars = Array(f.text)
        var out: [Range<Int>] = []
        var start = 0
        while start <= chars.count {
            // One paragraph: up to the next line break.
            let end = chars[start...].firstIndex(of: "\n") ?? chars.count
            var lineStart = start
            while true {
                if lineStart >= end { out.append(lineStart..<lineStart); break }
                if Sheet.measure(String(chars[lineStart..<end]), pixels, canvas) <= width { out.append(lineStart..<end); break }
                // The longest run that fits, broken after a space where there is one.
                var fit = lineStart + 1, lastSpace: Int?
                var i = lineStart
                while i < end {
                    if Sheet.measure(String(chars[lineStart...i]), pixels, canvas) > width { break }
                    fit = i + 1
                    if chars[i] == " " { lastSpace = i + 1 }
                    i += 1
                }
                let cut = lastSpace ?? fit
                out.append(lineStart..<cut)
                lineStart = cut
            }
            start = end + 1
        }
        if out.isEmpty { out = [0..<0] }
        f.wrapped = (f.text, width, pixels, out)
        return out
    }

    /// The line the caret at `index` is on: at the end of a line that wrapped, the next one's start.
    fileprivate static func line(of index: Int, in lines: [Range<Int>], text: String) -> Int {
        for (i, l) in lines.enumerated() {
            if index < l.upperBound || (index == l.upperBound && (i == lines.count - 1 || lines[i + 1].lowerBound > l.upperBound)) {
                if index >= l.lowerBound { return i }
            }
        }
        return max(0, lines.count - 1)
    }

    /// The character nearest `x` on line `i`.
    private func index(atX x: Float, line i: Int, _ f: Field, _ lines: [Range<Int>], _ canvas: Canvas) -> Int {
        let pixels = Sheet.fieldPixels * scale, l = lines[i], chars = Array(f.text)
        guard x > 0 else { return l.lowerBound }
        var previous: Float = 0
        for k in l {
            let w = Sheet.measure(String(chars[l.lowerBound...k]), pixels, canvas)
            if w >= x { return x - previous < w - x ? k : k + 1 }
            previous = w
        }
        return l.upperBound
    }

    /// Draws field `f`'s text in `r`: its selection, its caret while it has the keyboard, else its placeholder.
    fileprivate func drawText(_ f: Field, in r: UIRect, canvas: Canvas, scale s: Float) {
        let focusedHere = focused === f
        guard f.multiline else {
            let painter = FieldPainter(canvas: canvas, scale: s, pixels: Sheet.fieldPixels)
            if f.centred, !f.text.isEmpty {
                let dx = Sheet.centreOffset(f, r, Sheet.fieldPixels * s, canvas)
                painter.draw(f.state, in: UIRect(x: r.x + dx, y: r.y, width: r.width - dx, height: r.height), focused: focusedHere, placeholder: f.placeholder)
            } else {
                painter.draw(f.state, in: r, focused: focusedHere, placeholder: f.placeholder)
            }
            return
        }
        let c = canvas.raw, fg = TerminalPalette.foreground, pixels = Sheet.fieldPixels * s, lh = (Sheet.lineHeight * s).rounded()
        let lines = layOut(f, width: r.width, canvas: canvas)
        let chars = Array(f.text)
        // Kept so the caret's line shows.
        let caretLine = Sheet.line(of: f.state.caret, in: lines, text: f.text)
        let top = Float(caretLine) * lh
        if top < f.scrollY { f.scrollY = top }
        if top + lh > f.scrollY + r.height { f.scrollY = top + lh - r.height }
        f.scrollY = max(0, min(f.scrollY, max(0, Float(lines.count) * lh - r.height)))
        sol_canvas_push_clip(c, r.x, r.y, r.width, r.height)
        defer { sol_canvas_pop_clip(c) }
        if f.text.isEmpty, !f.placeholder.isEmpty {
            let units = Array(f.placeholder.utf16)
            _ = sol_canvas_paragraph(c, r.x, r.y + 1 * s, r.width, units, Int32(units.count), pixels, 0, fg, 0.45, 0)
        }
        for (i, l) in lines.enumerated() {
            let y = r.y + Float(i) * lh - f.scrollY
            guard y + lh > r.y, y < r.maxY else { continue }
            if let sel = f.state.selection {
                let a = max(sel.lowerBound, l.lowerBound), b = min(sel.upperBound, l.upperBound)
                // A selection running on past the line's end takes in its break too.
                let past = sel.upperBound > l.upperBound && sel.lowerBound <= l.upperBound && i < lines.count - 1
                if a < b || past {
                    let x0 = Sheet.measure(String(chars[l.lowerBound..<a]), pixels, canvas)
                    let x1 = Sheet.measure(String(chars[l.lowerBound..<b]), pixels, canvas) + (past ? 4 * s : 0)
                    sol_canvas_fill_rect(c, (r.x + x0).rounded(), y, (x1 - x0).rounded(.up), lh, TerminalPalette.accent, focusedHere ? 0.32 : 0.16)
                }
            }
            if !l.isEmpty {
                let units = Array(String(chars[l]).utf16)
                sol_canvas_draw_label(c, r.x, y, r.width + 4, lh, units, Int32(units.count), pixels, 0, fg, 1)
            }
        }
        if focusedHere, CaretBlink.shown {
            let l = lines[caretLine]
            let x = Sheet.measure(String(chars[l.lowerBound..<min(max(f.state.caret, l.lowerBound), l.upperBound)]), pixels, canvas)
            sol_canvas_fill_rect(c, (r.x + x).rounded(), r.y + Float(caretLine) * lh - f.scrollY + 2 * s, max((1.5 * s).rounded(), 1), lh - 4 * s,
                                 TerminalPalette.accent, 1)
        }
    }

    // MARK: Keys

    /// A key while it's open: nothing reaches the terminal behind. False only for a key that's to become a character
    /// (WM_CHAR, typed into the field with the keyboard), and Alt+F4.
    func key(_ key: Int32, shift: Bool, ctrl: Bool, alt: Bool) -> Bool {
        if [Win.VK_SHIFT, Win.VK_CONTROL, Win.VK_MENU].contains(key) { return true }
        if alt, key == Win.VK_F4 { return false }
        switch key {
        case Win.VK_ESCAPE:
            close()
            return true
        case Win.VK_TAB where !ctrl:
            moveFocus(back: shift)
            return true
        case Win.VK_RETURN:
            // A new line in a field of several (Ctrl+Enter starts it from there); otherwise the main button.
            if let f = focused, f.multiline, !ctrl {
                f.state.insert("\n")
                invalidate()
            } else {
                onSubmit?()
                invalidate()
            }
            return true
        default: break
        }
        guard let f = focused else { return ctrl || alt || !Sheet.makesCharacter(key) }
        if f.multiline, let used = multilineKey(f, key, shift: shift, ctrl: ctrl) {
            if used { invalidate() }
            return true
        }
        if f.state.key(key, shift: shift, ctrl: ctrl) != .pass {
            invalidate()
            return true
        }
        // Characters come as WM_CHAR. With Ctrl or Alt they'd be control codes, which have no place in a field.
        return ctrl || alt || !Sheet.makesCharacter(key)
    }

    /// Keys that type something: letters, digits, the space, punctuation and the number pad's.
    private static func makesCharacter(_ key: Int32) -> Bool {
        key == Win.VK_SPACE || (0x30...0x5A).contains(key) || (0x60...0x6F).contains(key) || (0xBA...0xE2).contains(key) || key == 0xE5
    }

    /// The keys a field of several lines takes its own way: up and down a line, Home and End of the line, and a paste
    /// with its line breaks. Nil for the rest, which every field takes alike.
    private func multilineKey(_ f: Field, _ key: Int32, shift: Bool, ctrl: Bool) -> Bool? {
        guard let canvas, let r = f.rect else { return nil }
        switch key {
        case Win.VK_UP, Win.VK_DOWN:
            let lines = layOut(f, width: r.width, canvas: canvas)
            let i = Sheet.line(of: f.state.caret, in: lines, text: f.text)
            let to = key == Win.VK_UP ? i - 1 : i + 1
            guard lines.indices.contains(to) else {
                f.state.move(to: key == Win.VK_UP ? 0 : f.text.count, extend: shift)
                return true
            }
            let chars = Array(f.text), l = lines[i]
            let x = Sheet.measure(String(chars[l.lowerBound..<min(f.state.caret, l.upperBound)]), Sheet.fieldPixels * scale, canvas)
            f.state.move(to: index(atX: x, line: to, f, lines, canvas), extend: shift)
            return true
        case Win.VK_HOME where !ctrl, Win.VK_END where !ctrl:
            let lines = layOut(f, width: r.width, canvas: canvas)
            let l = lines[Sheet.line(of: f.state.caret, in: lines, text: f.text)]
            f.state.move(to: key == Win.VK_HOME ? l.lowerBound : l.upperBound, extend: shift)
            return true
        case 0x56 where ctrl && !shift, Win.VK_INSERT where shift && !ctrl:
            guard let s = FieldClipboard.text() else { return true }
            f.state.insert(s)
            return true
        default:
            return nil
        }
    }

    /// Tab: the next field shown (Shift+Tab, the one before), round from either end.
    func moveFocus(back: Bool) {
        let shown = fields.filter { $0.rect != nil }
        guard !shown.isEmpty else { return }
        let at = focused.flatMap { f in shown.firstIndex { $0 === f } }
        let next = at.map { (back ? $0 - 1 + shown.count : $0 + 1) % shown.count } ?? (back ? shown.count - 1 : 0)
        focus(shown[next], selectAll: true)
    }

    /// A character typed (WM_CHAR), into the field with the keyboard. Surrogate pairs come in two.
    func typed(_ unit: UInt16) {
        guard let f = focused, unit >= 0x20, unit != 0x7F else { return }
        if UTF16.isLeadSurrogate(unit) { pendingSurrogate = unit; return }
        var units = [unit]
        if let lead = pendingSurrogate, UTF16.isTrailSurrogate(unit) { units = [lead, unit] }
        pendingSurrogate = nil
        f.state.insert(String(decoding: units, as: UTF16.self))
        invalidate()
    }

    // MARK: Mouse

    /// The field under a point, if one is.
    private func field(atX x: Float, y: Float) -> Field? { fields.last { $0.rect.map { $0.contains(x, y) || Self.box($0, scale).contains(x, y) } ?? false } }

    /// A field's box around its text: where a press still lands in it.
    fileprivate static func box(_ text: UIRect, _ s: Float) -> UIRect { UIRect(x: text.x - 10 * s, y: text.y - 8 * s, width: text.width + 20 * s, height: text.height + 16 * s) }

    func isOverField(x: Float, y: Float) -> Bool { field(atX: x, y: y) != nil }

    /// A move, press or release over the window: the sheet takes them all.
    func mouse(_ message: UINT, x: Float, y: Float, shift: Bool) {
        let hit = hits.last { $0.rect.contains(x, y) }
        switch message {
        case Win.WM_MOUSEMOVE:
            if let f = fields.first(where: { $0.dragging }) { drag(f, x: x, y: y) }
            if hit?.id != hover { hover = hit?.id; invalidate() }
        case Win.WM_LBUTTONDOWN, Win.WM_LBUTTONDBLCLK:
            pressedOutside = !card.contains(x, y)
            if let f = field(atX: x, y: y) {
                press(f, x: x, y: y, shift: shift)
            } else {
                pressed = hit?.id
            }
            invalidate()
        case Win.WM_LBUTTONUP:
            for f in fields where f.dragging { f.dragging = false; f.mouse.release() }
            let was = pressed
            pressed = nil
            if let hit, hit.id == was { hit.run() }
            else if closesOnOutsideClick, pressedOutside, !card.contains(x, y) { close() }
            invalidate()
        default: break
        }
    }

    private func press(_ f: Field, x: Float, y: Float, shift: Bool) {
        guard let r = f.rect, let canvas else { return }
        focused = f
        if !f.multiline {
            let painter = FieldPainter(canvas: canvas, scale: scale, pixels: Sheet.fieldPixels)
            let inner = f.centred ? UIRect(x: r.x + Sheet.centreOffset(f, r, Sheet.fieldPixels * scale, canvas), y: r.y, width: r.width, height: r.height) : r
            f.mouse.press(&f.state, x: x, y: y, in: inner, painter: painter, shift: shift)
            f.dragging = true
            return
        }
        let now = GetTickCount()
        var clicks = 1
        if let last = f.lastPress, now &- last.time <= GetDoubleClickTime(), abs(last.x - x) < 4, abs(last.y - y) < 4 { clicks = last.clicks + 1 }
        f.lastPress = (now, x, y, clicks)
        f.state.press(at: multilineIndex(f, x: x, y: y, r: r, canvas: canvas), extend: shift, clicks: clicks)
        f.dragging = clicks == 1
    }

    private func drag(_ f: Field, x: Float, y: Float) {
        guard let r = f.rect, let canvas else { return }
        if GetKeyState(0x01) >= 0 { f.dragging = false; return }
        if f.multiline {
            f.state.drag(to: multilineIndex(f, x: x, y: y, r: r, canvas: canvas))
        } else {
            let painter = FieldPainter(canvas: canvas, scale: scale, pixels: Sheet.fieldPixels)
            let inner = f.centred ? UIRect(x: r.x + Sheet.centreOffset(f, r, Sheet.fieldPixels * scale, canvas), y: r.y, width: r.width, height: r.height) : r
            if !f.mouse.drag(&f.state, x: x, in: inner, painter: painter) { f.dragging = false }
        }
        invalidate()
    }

    private func multilineIndex(_ f: Field, x: Float, y: Float, r: UIRect, canvas: Canvas) -> Int {
        let lines = layOut(f, width: r.width, canvas: canvas), lh = (Sheet.lineHeight * scale).rounded()
        let i = min(max(Int((y - r.y + f.scrollY) / lh), 0), lines.count - 1)
        return index(atX: x - r.x, line: i, f, lines, canvas)
    }

    /// The wheel over a field of several lines scrolls it.
    func wheel(x: Float, y: Float, notches: Float) {
        guard let f = field(atX: x, y: y), f.multiline, let r = f.rect, let canvas else { return }
        let lh = (Sheet.lineHeight * scale).rounded(), lines = layOut(f, width: r.width, canvas: canvas)
        f.scrollY = max(0, min(f.scrollY - notches * lh * 3, max(0, Float(lines.count) * lh - r.height)))
        invalidate()
    }

    // MARK: For tests

    var testHits: [String] { hits.map(\.id) }
    func testRect(_ id: String) -> UIRect? { hits.last { $0.id == id }?.rect }
    /// Presses what's drawn as `id` (a checkbox, a segment, a button). False when nothing is.
    func testPress(_ id: String) -> Bool {
        guard let h = hits.last(where: { $0.id == id }) else { return false }
        h.run()
        invalidate()
        return true
    }
    var focusedIndex: Int? { focused.flatMap { f in fields.firstIndex { $0 === f } } }
}

/// The kit a sheet's form is drawn with, in points from the card's top left (scaled here), as the Mac's
/// ProjectFormCanvas. Measuring, it draws nothing and only adds up heights.
final class SheetPaint {
    private unowned let sheet: Sheet
    let canvas: Canvas
    let scale: Float
    private let ox: Float, oy: Float
    /// The card's width, in points.
    let width: Float
    let measuring: Bool

    fileprivate init(sheet: Sheet, canvas: Canvas, scale: Float, x: Float, y: Float, width: Float, measuring: Bool) {
        self.sheet = sheet
        self.canvas = canvas
        self.scale = scale
        ox = x
        oy = y
        self.width = width
        self.measuring = measuring
    }

    var hover: String? { sheet.hover }
    var fg: UInt32 { TerminalPalette.foreground }
    var red: UInt32 { TerminalPalette.ansi[1] }
    var accent: UInt32 { TerminalPalette.accent }

    /// A rectangle in points, in the window's pixels.
    func rect(_ x: Float, _ y: Float, _ w: Float, _ h: Float) -> UIRect {
        let s = scale
        return UIRect(x: (ox + x * s).rounded(), y: (oy + y * s).rounded(), width: (w * s).rounded(), height: (h * s).rounded())
    }

    func hit(_ r: UIRect, _ id: String, _ run: @escaping () -> Void) {
        guard !measuring else { return }
        sheet.hits.append((r, id, run))
    }

    enum Align { case left, center, right }

    /// A width of text, in points.
    func measure(_ s: String, pixels: Float = 13, semibold: Bool = false, mono: Bool = false) -> Float {
        let units = Array(s.utf16)
        return sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels * scale, (semibold ? 1 : 0) | (mono ? 4 : 0)) / scale
    }

    /// A rectangle filled (`r` in the window's pixels; the radius in points).
    func canvasFill(_ r: UIRect, _ color: UInt32, _ alpha: Float, radius: Float = 0) {
        guard !measuring else { return }
        if radius > 0 { sol_canvas_fill_rounded(canvas.raw, r.x, r.y, r.width, r.height, radius * scale, color, alpha) }
        else { sol_canvas_fill_rect(canvas.raw, r.x, r.y, r.width, r.height, color, alpha) }
    }

    /// A line of text from (x, y), cut with "…" to `width`. Its width, in points.
    @discardableResult
    /// `mono`: in the monospaced font, as the Mac's sheets show branches, folders and what removing one loses.
    func text(_ s: String, x: Float, y: Float, width w: Float, pixels: Float = 13, semibold: Bool = false, color: UInt32? = nil,
              alpha: Float = 1, align: Align = .left, mono: Bool = false) -> Float {
        let units = Array(s.utf16), flags: Int32 = (semibold ? 1 : 0) | (mono ? 4 : 0)
        let tw = min(sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels * scale, flags) / scale, w)
        guard !measuring, w > 0, !s.isEmpty else { return tw }
        let dx: Float = align == .left ? 0 : align == .center ? (w - tw) / 2 : w - tw
        let r = rect(x + dx, y, tw + 2, (pixels * 1.45).rounded())
        sol_canvas_draw_label(canvas.raw, r.x, r.y, max(r.width, 1), r.height, units, Int32(units.count), pixels * scale, flags, color ?? fg, alpha)
        return tw
    }

    /// Wrapped text: its height, in points.
    @discardableResult
    func paragraph(_ s: String, x: Float, y: Float, width w: Float, pixels: Float = 11.5, semibold: Bool = false, color: UInt32? = nil,
                   alpha: Float = 1) -> Float {
        let units = Array(s.utf16), r = rect(x, y, w, 0)
        let h = sol_canvas_paragraph(canvas.raw, r.x, r.y, max(r.width, 1), units, Int32(units.count), pixels * scale, semibold ? 1 : 0,
                                     color ?? fg, alpha, measuring ? 1 : 0)
        return (h / scale).rounded(.up)
    }

    /// A dim line of explanation: its height.
    @discardableResult
    func hint(_ s: String, x: Float, y: Float, width: Float) -> Float { paragraph(s, x: x, y: y, width: width, alpha: 0.55) }

    /// What's wrong, in red: its height.
    @discardableResult
    func error(_ s: String, x: Float, y: Float, width: Float) -> Float {
        if !measuring { sheet.testErrors.append(s) }
        return paragraph(s, x: x, y: y, width: width, color: red, alpha: 0.95)
    }

    /// The form's title, with a glyph before it when there's one.
    /// `branch`: git's branch mark before it (the Mac's arrow.triangle.branch), in place of a glyph.
    func title(_ s: String, glyph: UInt16? = nil, branch: Bool = false, x: Float, y: Float, width: Float) {
        var tx = x
        if branch {
            if !measuring { GitIcons.draw(.branch, in: rect(x, y, 18, 24), on: canvas, scale: scale, color: accent, alpha: 1, points: 17) }
            tx += 26
        } else if let glyph {
            if !measuring { sol_canvas_draw_icon(canvas.raw, rect(x, y, 18, 24).x, rect(x, y, 18, 24).y, 18 * scale, 24 * scale, glyph, 14 * scale, accent, 1) }
            tx += 26
        }
        text(s, x: tx, y: y, width: width - (tx - x), pixels: 18, semibold: true)
    }

    /// A field's label, and dim words after it ("(optional)").
    func fieldLabel(_ s: String, extra: String? = nil, x: Float, y: Float, width: Float) {
        let w = text(s, x: x, y: y, width: width, pixels: 12, semibold: true, alpha: 0.9)
        if let extra { text(extra, x: x + w + 4, y: y + 0.5, width: width - w - 4, pixels: 11.5, alpha: 0.55) }
    }

    /// A field's box: dark under it, a border, the accent's ring while it's being typed in.
    func box(_ r: UIRect, focused: Bool) {
        guard !measuring else { return }
        let c = canvas.raw, s = scale, radius = 6 * s
        sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, radius, 0x000000, TerminalPalette.isDark ? 0.28 : 0.04)
        if focused {
            sol_canvas_stroke_rounded(c, r.x + 0.75 * s, r.y + 0.75 * s, r.width - 1.5 * s, r.height - 1.5 * s, radius, accent, 0.85, 1.5 * s)
        } else {
            sol_canvas_stroke_rounded(c, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, radius, fg, TerminalPalette.isDark ? 0.14 : 0.18, 1)
        }
    }

    /// Field `f` in the box at (x, y), `w` by `h` points: one line centered down it, or several from its top.
    func place(_ f: Sheet.Field, x: Float, y: Float, width w: Float, height h: Float) {
        let r = rect(x, y, w, h)
        box(r, focused: sheet.focused === f)
        let s = scale
        let inner = f.multiline ? UIRect(x: r.x + 10 * s, y: r.y + 8 * s, width: r.width - 20 * s, height: r.height - 16 * s)
            : UIRect(x: r.x + 10 * s, y: (r.y + r.height / 2 - 10 * s).rounded(), width: r.width - 20 * s, height: (20 * s).rounded())
        guard !measuring else { return }
        f.rect = inner
        sheet.drawText(f, in: inner, canvas: canvas, scale: s)
    }

    /// Choices side by side, the picked one lit; a click picks.
    func segments(_ titles: [String], picked: Int, id: String, x: Float, y: Float, width w: Float, pick: @escaping (Int) -> Void) {
        let r = rect(x, y, w, 32), s = scale, c = canvas.raw
        if !measuring {
            sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, 6 * s, 0x000000, TerminalPalette.isDark ? 0.25 : 0.04)
            sol_canvas_stroke_rounded(c, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 6 * s, fg, TerminalPalette.isDark ? 0.10 : 0.14, 1)
        }
        let n = Float(titles.count), sw = (w - 4 - (n - 1) * 2) / n
        for (i, t) in titles.enumerated() {
            let seg = rect(x + 2 + Float(i) * (sw + 2), y + 2, sw, 28)
            let on = i == picked, segID = "\(id).\(i)"
            if !measuring {
                if on { sol_canvas_fill_rounded(c, seg.x, seg.y, seg.width, seg.height, 4 * s, accent, TerminalPalette.isDark ? 0.35 : 0.22) }
                else if hover == segID { sol_canvas_fill_rounded(c, seg.x, seg.y, seg.width, seg.height, 4 * s, fg, 0.05) }
                let units = Array(t.utf16), px = 12 * s
                let tw = min(sol_canvas_measure_label(c, units, Int32(units.count), px, 1), seg.width - 8 * s)
                sol_canvas_draw_label(c, (seg.x + (seg.width - tw) / 2).rounded(), seg.y, tw + 2, seg.height, units, Int32(units.count), px, on ? 1 : 0,
                                      fg, on ? 1 : 0.7)
            }
            hit(seg, segID) { pick(i) }
        }
    }

    /// A checkbox's box alone: the accent's with a tick when on, an outline when off.
    func checkMark(_ b: UIRect, on: Bool) {
        guard !measuring else { return }
        let c = canvas.raw, s = scale
        if on {
            sol_canvas_fill_rounded(c, b.x, b.y, b.width, b.height, 4 * s, accent, 1)
            let ink: UInt32 = HexColor(rgb: accent).luminance > 0.55 ? 0x000000 : 0xFFFFFF
            sol_canvas_draw_icon(c, b.x, b.y, b.width, b.height, 0xE73E, 10 * s, ink, 1)
        } else {
            sol_canvas_stroke_rounded(c, b.x + 0.6 * s, b.y + 0.6 * s, b.width - 1.2 * s, b.height - 1.2 * s, 4 * s, fg, 0.35, 1.2 * s)
        }
    }

    /// A checkbox with its title and, under it, a dim line. Its height, in points.
    @discardableResult
    /// `monoDetail`: the line under it in the monospaced font (a branch), as the Mac's.
    func checkbox(_ title: String, detail: String?, on: Bool, id: String, x: Float, y: Float, width w: Float, monoDetail: Bool = false,
                  toggle: @escaping () -> Void) -> Float {
        checkMark(rect(x, y + 1, 16, 16), on: on)
        text(title, x: x + 26, y: y - 1, width: w - 26)
        var h: Float = 18
        if let detail {
            text(detail, x: x + 26, y: y + 18, width: w - 26, pixels: 11.5, alpha: 0.55, mono: monoDetail)
            h += 17
        }
        hit(rect(x, y - 2, w, h + 4), id, toggle)
        return h
    }

    /// A dropdown showing `title`: a press opens `items` (the window's menu) under it.
    func dropdown(_ title: String, id: String, x: Float, y: Float, width w: Float, items: @escaping () -> [MenuItem]) {
        let r = rect(x, y, w, 32)
        box(r, focused: hover == id)
        if !measuring {
            text(title, x: x + 12, y: y + 6, width: w - 40)
            sol_canvas_draw_icon(canvas.raw, r.maxX - 28 * scale, r.y, 18 * scale, r.height, 0xE70D, 9 * scale, fg, 0.6)
        }
        hit(r, id) { [weak sheet = self.sheet] in sheet?.openMenu(items(), r) }
    }

    /// A thin line across the card at `y`.
    func line(_ y: Float, from x0: Float, to x1: Float, alpha: Float = 0.1) {
        guard !measuring else { return }
        let r = rect(x0, y, x1 - x0, 0)
        sol_canvas_fill_rect(canvas.raw, r.x, r.y, r.width, 1, fg, TerminalPalette.isDark ? alpha : alpha + 0.02)
    }

    /// Words in the accent color that do something when clicked. Their width, in points.
    @discardableResult
    func link(_ s: String, id: String, x: Float, y: Float, action: @escaping () -> Void) -> Float {
        let w = text(s, x: x, y: y, width: 300, pixels: 11.5, color: hover == id ? fg : accent)
        hit(rect(x - 2, y - 4, w + 4, 22), id, action)
        return w
    }

    /// Where the strip the buttons sit on starts (DialogView's darker one): from here to the card's foot.
    func footer(_ y: Float) {
        if sheet.footerTop == nil { sheet.footerTop = y }
    }

    /// A button of its own width ending at `right`: the accent's (the main one), or bordered. Its width, in points.
    @discardableResult
    func button(_ title: String, id: String, right: Float, y: Float, primary: Bool, enabled: Bool = true, action: @escaping () -> Void) -> Float {
        let units = Array(title.utf16), c = canvas.raw, s = scale
        let tw = sol_canvas_measure_label(c, units, Int32(units.count), 13 * s, 0) / s
        let w = max(96, (tw + 32).rounded())
        let r = rect(right - w, y, w, 32)
        if !measuring {
            let hot = hover == id && enabled, down = sheet.pressed == id && enabled
            if primary {
                sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, 4 * s, accent, !enabled ? 0.4 : down ? 0.75 : hot ? 0.9 : 1)
            } else {
                sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, 4 * s, TerminalPalette.mix(fg, Sheet.body, down ? 0.14 : hot ? 0.11 : 0.08), 1)
                sol_canvas_stroke_rounded(c, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 4 * s, fg, 0.12, 1)
            }
            let ink: UInt32 = primary ? (HexColor(rgb: accent).luminance > 0.55 ? 0x000000 : 0xFFFFFF) : fg
            let px = tw * s
            sol_canvas_draw_label(c, (r.x + (r.width - px) / 2).rounded(), r.y, px + 2, r.height, units, Int32(units.count), 13 * s, 0, ink, enabled ? 1 : 0.6)
        }
        if enabled { hit(r, id, action) }
        return w
    }
}
