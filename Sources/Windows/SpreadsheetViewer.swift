import CCanvas
import Foundation
import WinSDK

// A spreadsheet in the file editor, as the Mac's SpreadsheetView: CSV, TSV and .xlsx files as a grid (Core's
// Spreadsheet reads them). Column letters and row numbers stay in view as it scrolls, and so does the first row when
// it's headings (frozen; the right-click menu turns it off). Click a cell (Shift+click or drag for a range, a letter or
// number for a column or row), the arrows, Enter and Tab move, Ctrl+C copies the selection as tab-separated text,
// Ctrl+A selects it all. Drag a letter's right edge to resize its column, double-click the edge to fit it. Right-click a
// column to sort by it (the view only: the file keeps its order). A CSV's cells can be changed: double-click one, press
// F2, or select it and type; Enter or Tab keeps the change (and saves the file), Esc drops it. Under the grid: a
// workbook's sheets as tabs, its size, and the selected cell's whole value.

/// Reading the files: a CSV's text, or a workbook unzipped (with Windows' own tar, which reads zips) and its XML read.
enum SpreadsheetFiles {
    static let maxRows = 500_000

    struct Read {
        var sheets: [Spreadsheet.Sheet]
        var note: String?
        var format: Spreadsheet.TextFormat?
    }

    static func text(_ data: Data, name: String) -> Read {
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let sep = Spreadsheet.delimiter(path: name, sample: String(text.prefix(20_000)))
        let rows = Spreadsheet.csv(text, delimiter: sep, maxRows: maxRows)
        let cut = rows.count >= maxRows
        // A file cut short can't be saved back whole.
        let format = cut ? nil : Spreadsheet.TextFormat(delimiter: sep, newline: text.contains("\r\n") ? "\r\n" : "\n",
                                                         endsWithNewline: data.last == 10, bom: data.starts(with: [0xEF, 0xBB, 0xBF]))
        return Read(sheets: [Spreadsheet.Sheet(name: name, rows: rows)], note: cut ? "only its first \(maxRows) rows (read-only)" : nil, format: format)
    }

    static func workbook(_ data: Data) -> Read {
        let file = NSTemporaryDirectory() + "solanum-sheet-\(UUID().uuidString).xlsx"
        guard FileManager.default.createFile(atPath: file, contents: data) else { return Read(sheets: [], note: "Couldn't read the workbook.") }
        defer { try? FileManager.default.removeItem(atPath: file) }
        guard let wb = unzip(file, "xl/workbook.xml"), let rels = unzip(file, "xl/_rels/workbook.xml.rels") else {
            return Read(sheets: [], note: "This doesn't look like an Excel workbook (.xlsx).")
        }
        let shared = unzip(file, "xl/sharedStrings.xml").map(Spreadsheet.sharedStrings) ?? []
        var truncated = false
        let sheets = Spreadsheet.sheets(workbook: wb, rels: rels).compactMap { s -> Spreadsheet.Sheet? in
            guard let xml = unzip(file, s.part) else { return nil }
            let rows = Spreadsheet.rows(sheet: xml, shared: shared, maxRows: maxRows)
            if rows.count >= maxRows { truncated = true }
            return Spreadsheet.Sheet(name: s.name, rows: rows)
        }
        return Read(sheets: sheets, note: truncated ? "only the first \(maxRows) rows of a sheet" : nil)
    }

    /// Windows' tar (bsdtar, in System32 since Windows 10), which reads zips.
    static let tar: String = {
        var dir = [UInt16](repeating: 0, count: Int(MAX_PATH))
        let n = GetSystemDirectoryW(&dir, UINT(dir.count))
        return (n > 0 ? String(decoding: dir.prefix(Int(n)), as: UTF16.self) : "C:\\Windows\\System32") + "\\tar.exe"
    }()

    /// One file from a zip archive, read through tar with no window.
    static func unzip(_ archive: String, _ entry: String) -> Data? {
        guard let child = HiddenProcess(executable: tar, arguments: ["-xOf", archive, entry], extraEnvironment: [:]) else { return nil }
        let lock = NSLock(), done = DispatchSemaphore(value: 0)
        var out = Data(), status: Int32 = -1
        child.onOutput = { d in lock.lock(); out.append(d); lock.unlock() }
        child.onExit = { code in status = code; done.signal() }
        if done.wait(timeout: .now() + 60) == .timedOut { child.terminate(); return nil }
        lock.lock()
        defer { lock.unlock() }
        return status == 0 && !out.isEmpty ? out : nil
    }
}

final class SpreadsheetViewer {
    var invalidate: () -> Void = {}
    /// A cell changed: the sheet's rows, to save.
    var onEdit: (([[String]]) -> Void)?
    var showMenu: (_ items: [MenuItem], _ under: UIRect) -> Void = { _, _ in }
    var copy: (String) -> Void = { _ in }
    var paste: () -> String? = { nil }

    private(set) var sheets: [Spreadsheet.Sheet]
    private(set) var current = 0
    /// Rows left out of a very large file.
    let note: String?
    /// How a CSV is written back: set when its cells can be changed.
    let format: Spreadsheet.TextFormat?
    var editable: Bool { format != nil }

    /// The sheet's rows, as in the file.
    private(set) var rows: [[String]] = []
    private var columns = 0
    /// Each column's width, in points (times the scale on screen), and those resized by hand.
    private var widths: [Float] = []
    private(set) var custom: [Int: Float] = [:]
    private var measured = false
    private var rowHeaderW: Float = 40
    /// The first row looks like headings: bold, kept in view (frozen) unless that's turned off, kept first when sorting.
    private(set) var headed = false
    private(set) var freeze = true
    private var frozen: Bool { headed && freeze && !rows.isEmpty }
    /// The order rows are shown in (indexes into `rows`), and the column it's sorted by.
    private var order: [Int] = []
    private(set) var sorted: (col: Int, ascending: Bool)?
    /// The selection, in shown rows: where it started and where it ends (row, column), -1 for a whole row or column.
    private(set) var anchor: (Int, Int)?
    private(set) var head: (Int, Int)?
    /// The first shown row scrolled to (after the frozen one, when it's kept), and how far it's scrolled sideways, in points.
    private var top = 0
    private var left: Float = 0
    /// The cell being changed, and its text.
    private(set) var editing: (row: Int, col: Int, field: TextFieldState)?
    private var fieldMouse = FieldMouse()
    private var fieldRect: UIRect?
    private var fieldPainter: FieldPainter?

    private enum Drag { case select, resize(col: Int, width: Float, x: Float), field }
    private var drag: Drag?
    private var pointer: (x: Float, y: Float)?
    private var hoveredTab: Int?
    /// Where the last frame put things, for the mouse.
    private var grid = UIRect(x: 0, y: 0, width: 0, height: 0)
    private var tabs: [(Int, UIRect)] = []
    private var scale: Float = 1
    private var visibleRows = 1
    private var bodyRows = 1

    static let pixels: Float = 12.5
    static let headerPixels: Float = 11

    init(_ read: SpreadsheetFiles.Read, keeping old: SpreadsheetViewer? = nil) {
        sheets = read.sheets
        note = read.note
        format = read.format
        if let old, old.sheets.map(\.name) == sheets.map(\.name) {
            current = old.current
            custom = old.custom
            freeze = old.freeze
            top = old.top
            left = old.left
        }
        show(current, reset: old == nil)
        if let old, let s = old.sorted, s.col < columns { sort(by: s.col, ascending: s.ascending, keepSelection: false) }
    }

    func show(_ i: Int, reset: Bool = true) {
        guard sheets.indices.contains(i) else { return }
        current = i
        rows = sheets[i].rows
        columns = rows.map(\.count).max() ?? 0
        order = Array(rows.indices)
        sorted = nil
        if let first = rows.first, rows.count > 1, !first.isEmpty {
            headed = first.allSatisfy { !$0.isEmpty && Double($0) == nil }
        } else { headed = false }
        measured = false
        editing = nil
        if reset { top = 0; left = 0; anchor = nil; head = nil; custom = [:] }
        invalidate()
    }

    // MARK: Rows and columns

    private func row(_ r: Int) -> [String] { r >= 0 && r < order.count ? rows[order[r]] : [] }
    private func cell(_ r: Int, _ c: Int) -> String { let cells = row(r); return c >= 0 && c < cells.count ? cells[c] : "" }

    /// The columns' widths from their first few hundred cells, between 64 and 320 points; those set by hand kept.
    private func measure(_ p: PanelPaint) {
        let s = p.scale
        let sample = rows.prefix(400)
        widths = (0..<columns).map { c in
            var w: Float = 0
            for (i, r) in sample.enumerated() where c < r.count && !r[c].isEmpty {
                w = max(w, p.width(Self.shown(r[c]), pixels: Self.pixels, semibold: headed && i == 0) / s)
            }
            return min(320, max(64, w + 18, p.width(Spreadsheet.columnName(c), pixels: Self.headerPixels, semibold: true) / s + 18))
        }
        for (c, w) in custom where c < widths.count { widths[c] = w }
        rowHeaderW = max(40, p.width(String(rows.count), pixels: Self.headerPixels, semibold: true) / s + 20)
        measured = true
    }

    private static func shown(_ s: String) -> String {
        s.contains("\n") || s.contains("\r") ? s.replacingOccurrences(of: "\r\n", with: " \u{23CE} ").replacingOccurrences(of: "\n", with: " \u{23CE} ") : s
    }

    private var totalWidth: Float { widths.reduce(0, +) }

    /// Where column `c` starts on screen.
    private func columnX(_ c: Int) -> Float {
        var x = grid.x + rowHeaderW * scale - left * scale
        for i in 0..<min(c, widths.count) { x += widths[i] * scale }
        return x
    }

    private func column(atX x: Float) -> Int? {
        guard x >= grid.x + rowHeaderW * scale else { return nil }
        var at = grid.x + rowHeaderW * scale - left * scale
        for (c, w) in widths.enumerated() {
            if x < at + w * scale { return c }
            at += w * scale
        }
        return nil
    }

    private var rowH: Float { (24 * scale).rounded() }

    /// The shown rows in view, and where each is drawn: the frozen first row under the letters, then from `top`.
    private func laidOut() -> [(r: Int, y: Float)] {
        var out: [(Int, Float)] = []
        var y = grid.y + rowH
        let bottom = grid.maxY
        if frozen {
            out.append((0, y))
            y += rowH
        }
        var r = (frozen ? 1 : 0) + top
        while r < order.count, y < bottom {
            out.append((r, y))
            y += rowH
            r += 1
        }
        return out
    }

    /// Rows that scroll (all but the frozen one).
    private var scrollingRows: Int { max(order.count - (frozen ? 1 : 0), 0) }

    private func clampScroll() {
        top = max(0, min(top, max(scrollingRows - bodyRows, 0)))
        let room = max(grid.width / scale - rowHeaderW - 12, 0)
        left = max(0, min(left, max(totalWidth - room, 0)))
    }

    /// The selection as rows and columns.
    var selection: (rows: ClosedRange<Int>, cols: ClosedRange<Int>)? {
        guard let a = anchor, let h = head else { return nil }
        let r = a.0 < 0 || h.0 < 0 ? 0...max(0, order.count - 1) : min(a.0, h.0)...max(a.0, h.0)
        let c = a.1 < 0 || h.1 < 0 ? 0...max(0, columns - 1) : min(a.1, h.1)...max(a.1, h.1)
        return (r, c)
    }

    /// The cell the selection's at: "B12" (its row in the file), and what's in it.
    var selectedCell: (ref: String, value: String)? {
        guard let h = head, h.0 >= 0, h.1 >= 0, h.0 < order.count else { return nil }
        return (Spreadsheet.columnName(h.1) + String(order[h.0] + 1), cell(h.0, h.1))
    }

    // MARK: Sorting

    /// The rows shown by `col` (numbers as numbers, the rest as Explorer sorts names), the heading row kept first.
    func sort(by col: Int, ascending: Bool, keepSelection: Bool = true) {
        let fixed = headed ? 1 : 0
        let rest = Array(rows.indices.dropFirst(fixed)).sorted { a, b in
            let x = col < rows[a].count ? rows[a][col] : "", y = col < rows[b].count ? rows[b][col] : ""
            // Empty cells last either way; ties keep the file's order.
            if x.isEmpty != y.isEmpty { return !x.isEmpty }
            let cmp: Int
            if let dx = Double(x), let dy = Double(y) { cmp = dx < dy ? -1 : dx > dy ? 1 : 0 }
            else {
                let c = x.localizedStandardCompare(y)
                cmp = c == .orderedAscending ? -1 : c == .orderedDescending ? 1 : 0
            }
            if cmp == 0 { return a < b }
            return ascending ? cmp < 0 : cmp > 0
        }
        order = Array(rows.indices.prefix(fixed)) + rest
        sorted = (col, ascending)
        if !keepSelection { anchor = nil; head = nil }
        invalidate()
    }

    func unsort() {
        order = Array(rows.indices)
        sorted = nil
        invalidate()
    }

    // MARK: Drawing

    func draw(on canvas: Canvas, in b: UIRect, _ p: PanelPaint, _ s: Float) {
        lastCanvasRef = canvas
        if !measured || scale != s { scale = s; measure(p) }
        let barH = (30 * s).rounded()
        grid = UIRect(x: b.x, y: b.y, width: b.width, height: max(b.height - barH, rowH * 2))
        bodyRows = max(Int((grid.height - rowH * (frozen ? 2 : 1)) / rowH), 1)
        visibleRows = bodyRows
        clampScroll()
        let fg = p.fg, line = fg
        let c = canvas.raw
        let rows = laidOut()
        let headBG = TerminalPalette.mix(fg, TerminalPalette.page, TerminalPalette.isDark ? 0.08 : 0.05)
        let sel = selection
        let rhw = rowHeaderW * s
        // Which columns are in view.
        var cols: [(Int, Float, Float)] = []
        var x = grid.x + rhw - left * s
        for (i, w) in widths.enumerated() {
            let ww = w * s
            if x + ww > grid.x + rhw && x < grid.maxX { cols.append((i, x, ww)) }
            if x >= grid.maxX { break }
            x += ww
        }
        sol_canvas_push_clip(c, grid.x, grid.y, grid.width, grid.height)
        sol_canvas_push_clip(c, grid.x + rhw, grid.y + rowH, max(grid.width - rhw, 0), max(grid.height - rowH, 0))
        for (r, y) in rows {
            if r == 0 && frozen && top > 0 {
                p.fill(UIRect(x: grid.x, y: y, width: grid.width, height: rowH), TerminalPalette.mix(fg, TerminalPalette.page, TerminalPalette.isDark ? 0.04 : 0.02), 1)
            }
            let cells = row(r)
            let bold = headed && r < order.count && order[r] == 0
            for (ci, cx, cw) in cols {
                let rect = UIRect(x: cx, y: y, width: cw, height: rowH)
                if let sel, sel.rows.contains(r), sel.cols.contains(ci) { p.fill(rect, TerminalPalette.accent, TerminalPalette.isDark ? 0.2 : 0.14) }
                if ci < cells.count, !cells[ci].isEmpty, !(editing.map { $0.row == r && $0.col == ci } ?? false) {
                    let text = Self.shown(cells[ci])
                    let inner = UIRect(x: cx + 8 * s, y: y, width: max(cw - 16 * s, 1), height: rowH)
                    if Double(cells[ci]) != nil {
                        let tw = min(p.width(text, pixels: Self.pixels, semibold: bold), inner.width)
                        p.label(text, UIRect(x: inner.maxX - tw, y: y, width: tw + 1, height: rowH), pixels: Self.pixels, semibold: bold)
                    } else {
                        p.label(text, inner, pixels: Self.pixels, semibold: bold)
                    }
                }
                p.fill(UIRect(x: cx + cw - 1, y: y, width: 1, height: rowH), line, 0.08)
            }
            p.fill(UIRect(x: grid.x, y: y + rowH - 1, width: grid.width, height: 1), line, r == 0 && frozen && top > 0 ? 0.2 : 0.08)
        }
        // The selected cell's outline.
        if let h = head, h.0 >= 0, h.1 >= 0, h.1 < widths.count, let at = rows.first(where: { $0.r == h.0 }) {
            sol_canvas_stroke_rounded(c, columnX(h.1) + 1, at.y + 1, widths[h.1] * s - 2, rowH - 2, 0, TerminalPalette.accent, 1, 2 * s)
        }
        // The cell being changed: its text in a field over it.
        fieldRect = nil
        if let e = editing, e.col < widths.count, let at = rows.first(where: { $0.r == e.row }) {
            let r = UIRect(x: columnX(e.col) + 2 * s, y: at.y + 2 * s, width: widths[e.col] * s - 4 * s, height: rowH - 4 * s)
            p.fill(r, TerminalPalette.mix(fg, TerminalPalette.page, TerminalPalette.isDark ? 0.1 : 0.04), 1)
            let inner = UIRect(x: r.x + 5 * s, y: r.y, width: r.width - 8 * s, height: r.height)
            let painter = FieldPainter(canvas: canvas, scale: s, pixels: Self.pixels)
            painter.draw(e.field, in: inner, focused: true, caretInset: 3)
            fieldRect = inner
            fieldPainter = painter
        }
        sol_canvas_pop_clip(c)
        // Column letters along the top, row numbers down the side.
        p.fill(UIRect(x: grid.x, y: grid.y, width: grid.width, height: rowH), headBG, 1)
        let dim = TerminalPalette.mix(fg, TerminalPalette.background, 0.45)
        sol_canvas_push_clip(c, grid.x + rhw, grid.y, max(grid.width - rhw, 0), rowH)
        for (ci, cx, cw) in cols {
            let r = UIRect(x: cx, y: grid.y, width: cw, height: rowH)
            if let sel, sel.cols.contains(ci) { p.fill(r, TerminalPalette.accent, 0.18) }
            var label = Spreadsheet.columnName(ci)
            if let srt = sorted, srt.col == ci { label += srt.ascending ? " \u{25B2}" : " \u{25BC}" }
            let tw = p.width(label, pixels: Self.headerPixels, semibold: true)
            p.label(label, UIRect(x: cx + (cw - tw) / 2, y: grid.y, width: tw + 2, height: rowH), pixels: Self.headerPixels, semibold: true,
                    color: sorted?.col == ci ? TerminalPalette.accent : dim)
            p.fill(UIRect(x: cx + cw - 1, y: grid.y, width: 1, height: rowH), line, 0.08)
        }
        sol_canvas_pop_clip(c)
        p.fill(UIRect(x: grid.x, y: grid.y + rowH, width: rhw, height: grid.height - rowH), headBG, 1)
        for (r, y) in rows {
            let rr = UIRect(x: grid.x, y: y, width: rhw, height: rowH)
            if let sel, sel.rows.contains(r) { p.fill(rr, TerminalPalette.accent, 0.18) }
            let label = String(order[r] + 1), tw = p.width(label, pixels: Self.headerPixels, semibold: true)
            p.label(label, UIRect(x: rr.maxX - 8 * s - tw, y: y, width: tw + 2, height: rowH), pixels: Self.headerPixels, semibold: true, color: dim)
        }
        p.fill(UIRect(x: grid.x, y: grid.y, width: rhw, height: rowH), headBG, 1)
        p.fill(UIRect(x: grid.x, y: grid.y + rowH - 1, width: grid.width, height: 1), fg, 0.14)
        p.fill(UIRect(x: grid.x + rhw - 1, y: grid.y, width: 1, height: grid.height), fg, 0.14)
        sol_canvas_pop_clip(c)
        // Scrollbars, as everywhere else.
        let id = "sheet:\(ObjectIdentifier(self).hashValue)", room = (12 * s).rounded()
        let headTop = grid.y + rowH * (frozen ? 2 : 1)
        ScrollBars.draw(id: id + ":v", on: canvas, track: UIRect(x: grid.x, y: headTop, width: grid.width, height: grid.maxY - headTop - room),
                        axis: .vertical, total: Double(scrollingRows), visible: Double(bodyRows), offset: Double(top), scale: s) { [weak self] t in
            guard let self else { return }
            self.top = Int(t.rounded())
            self.clampScroll()
            self.invalidate()
        }
        ScrollBars.draw(id: id + ":h", on: canvas, track: UIRect(x: grid.x + rhw, y: grid.y, width: grid.width - rhw - room, height: grid.height),
                        axis: .horizontal, total: Double(totalWidth), visible: Double((grid.width - rhw) / s), offset: Double(left), scale: s) { [weak self] l in
            guard let self else { return }
            self.left = Float(l)
            self.clampScroll()
            self.invalidate()
        }
        drawBar(UIRect(x: b.x, y: grid.maxY, width: b.width, height: b.maxY - grid.maxY), p, s)
    }

    /// Under the grid: a workbook's sheets as tabs, the size, and the selected cell's whole value.
    private func drawBar(_ r: UIRect, _ p: PanelPaint, _ s: Float) {
        tabs = []
        p.fill(UIRect(x: r.x, y: r.y, width: r.width, height: 1), p.fg, 0.12)
        var x = r.x + 10 * s
        if sheets.count > 1 {
            for (i, sh) in sheets.enumerated() {
                let w = p.width(sh.name, pixels: 12, semibold: true) + 20 * s
                guard x + w < r.maxX - 100 * s else { break }
                let t = UIRect(x: x, y: r.y + 4 * s, width: w, height: r.height - 8 * s)
                if i == current { p.fill(t, TerminalPalette.accent, TerminalPalette.isDark ? 0.25 : 0.16, radius: 6) }
                else if hoveredTab == i { p.fill(t, p.fg, 0.07, radius: 6) }
                p.label(sh.name, UIRect(x: t.x + 10 * s, y: t.y, width: w - 12 * s, height: t.height), pixels: 12, semibold: true,
                        alpha: i == current ? 1 : 0.6)
                tabs.append((i, t))
                x += w + 4 * s
            }
            x += 8 * s
        }
        var size = "\(rows.count) row\(rows.count == 1 ? "" : "s") \u{00D7} \(columns) column\(columns == 1 ? "" : "s")" + (note.map { " \u{00B7} " + $0 } ?? "")
        if let srt = sorted { size += " \u{00B7} sorted by \(Spreadsheet.columnName(srt.col)) \(srt.ascending ? "A\u{2013}Z" : "Z\u{2013}A")" }
        if format == nil, note == nil { size += " \u{00B7} read-only" }
        let sw = min(p.width(size, pixels: 11.5), max(r.width * 0.4, 0))
        p.label(size, UIRect(x: x, y: r.y, width: sw + 2, height: r.height), pixels: 11.5, alpha: 0.5)
        x += sw + 16 * s
        if let cell = selectedCell {
            let rw = p.width(cell.ref, pixels: 11.5, semibold: true)
            p.label(cell.ref, UIRect(x: x, y: r.y, width: rw + 2, height: r.height), pixels: 11.5, semibold: true, color: TerminalPalette.accent)
            x += rw + 10 * s
            p.label(Self.shown(cell.value), UIRect(x: x, y: r.y, width: max(r.maxX - x - 10 * s, 0), height: r.height), pixels: 12)
        }
    }

    // MARK: Mouse

    /// The column whose right edge is at `x` (within a few pixels), in the letters' row.
    private func edge(_ x: Float, _ y: Float) -> Int? {
        guard y >= grid.y, y < grid.y + rowH, x > grid.x + rowHeaderW * scale else { return nil }
        var at = grid.x + rowHeaderW * scale - left * scale
        for (c, w) in widths.enumerated() {
            at += w * scale
            if abs(at - x) <= 4 * scale { return c }
            if at > x + 4 * scale { break }
        }
        return nil
    }

    /// Over a letter's right edge, where the pointer shows ↔ (or dragging one).
    func wantsResizeCursor(x: Float, y: Float) -> Bool {
        if case .resize = drag { return true }
        return edge(x, y) != nil
    }

    /// Over the cell being changed, where the pointer's an I-beam.
    func wantsIBeam(x: Float, y: Float) -> Bool { fieldRect?.contains(x, y) ?? false }

    /// The shown row and column under a point: -1 for the letters' row or the numbers' column, nil outside the grid.
    private func place(_ x: Float, _ y: Float) -> (row: Int, col: Int)? {
        guard grid.contains(x, y) else { return nil }
        let inLetters = y < grid.y + rowH, inNumbers = x < grid.x + rowHeaderW * scale
        if inLetters && inNumbers { return (-1, -1) }
        let row = inLetters ? -1 : laidOut().first { y >= $0.y && y < $0.y + rowH }?.r
        let col = inNumbers ? -1 : column(atX: x)
        guard let row, let col else { return nil }
        return (row, col)
    }

    func mouse(_ message: UINT, x: Float, y: Float) -> Bool {
        switch message {
        case Win.WM_MOUSEMOVE:
            pointer = (x, y)
            let tab = tabs.first { $0.1.contains(x, y) }?.0
            if tab != hoveredTab { hoveredTab = tab; invalidate() }
            switch drag {
            case .resize(let col, let width, let from)?:
                setWidth(col, max(30, width + (x - from) / scale))
            case .select?:
                guard let a = anchor else { break }
                // Past an edge, it scrolls that way, as a spreadsheet does.
                if y > grid.maxY - rowH / 2 { top += 1 } else if y < grid.y + rowH * (frozen ? 2 : 1), top > 0 { top -= 1 }
                clampScroll()
                let clampedY = min(max(y, grid.y + rowH + 1), grid.maxY - 1)
                let clampedX = min(max(x, grid.x + rowHeaderW * scale + 1), grid.maxX - 1)
                guard let at = place(clampedX, clampedY) else { break }
                head = (a.0 < 0 ? -1 : max(at.row, 0), a.1 < 0 ? -1 : max(at.col, 0))
                invalidate()
            case .field?:
                guard var e = editing, let r = fieldRect, let painter = fieldPainter else { break }
                fieldMouse.drag(&e.field, x: x, in: r, painter: painter)
                editing = e
                invalidate()
            case nil: break
            }
            return true
        case Win.WM_LBUTTONDOWN, Win.WM_LBUTTONDBLCLK:
            let double = message == Win.WM_LBUTTONDBLCLK
            if let t = tabs.first(where: { $0.1.contains(x, y) })?.0 {
                commitEdit()
                if t != current { show(t) }
                return true
            }
            // In the field: the caret, a selection, a word.
            if var e = editing, let r = fieldRect, let painter = fieldPainter, r.contains(x, y) {
                fieldMouse.press(&e.field, x: x, y: y, in: r, painter: painter, shift: GetKeyState(Win.VK_SHIFT) < 0)
                editing = e
                drag = .field
                invalidate()
                return true
            }
            commitEdit()
            if let c = edge(x, y) {
                if double { autofit(c) } else { drag = .resize(col: c, width: widths[c], x: x) }
                return true
            }
            guard let at = place(x, y) else { return false }
            if at.row == -1 && at.col == -1 { selectAll(); return true }
            let to = (at.row, at.col)
            if GetKeyState(Win.VK_SHIFT) < 0, anchor != nil { head = to } else { anchor = to; head = to }
            drag = .select
            if double, at.row >= 0, at.col >= 0 { beginEdit(at.row, at.col, typed: nil); drag = nil }
            invalidate()
            return true
        case Win.WM_LBUTTONUP:
            if case .field? = drag { fieldMouse.release() }
            drag = nil
            invalidate()
            return true
        case Win.WM_RBUTTONUP:
            commitEdit()
            menu(x, y)
            return true
        default:
            return false
        }
    }

    func mouseLeft() {
        guard hoveredTab != nil else { return }
        hoveredTab = nil
        invalidate()
    }

    /// Right-click: sort by the column under the pointer, the order back, the frozen headings, copy.
    private func menu(_ x: Float, _ y: Float) {
        var items: [MenuItem] = []
        if grid.contains(x, y), let c = column(atX: x) {
            let name = headed && !rows.isEmpty && c < rows[0].count ? "\u{201C}\(rows[0][c])\u{201D}" : "Column \(Spreadsheet.columnName(c))"
            items.append(MenuItem(title: "Sort by \(name), A to Z", isChecked: sorted.map { $0.col == c && $0.ascending } ?? false,
                                  run: { [weak self] in self?.sort(by: c, ascending: true) }))
            items.append(MenuItem(title: "Sort by \(name), Z to A", isChecked: sorted.map { $0.col == c && !$0.ascending } ?? false,
                                  run: { [weak self] in self?.sort(by: c, ascending: false) }))
        }
        if sorted != nil { items.append(MenuItem(title: "Original Order", run: { [weak self] in self?.unsort() })) }
        if headed {
            if !items.isEmpty { items.append(MenuItem(isSeparator: true)) }
            items.append(MenuItem(title: "Freeze the First Row", isChecked: freeze, run: { [weak self] in self?.toggleFreeze() }))
        }
        if selection != nil {
            if !items.isEmpty { items.append(MenuItem(isSeparator: true)) }
            items.append(MenuItem(title: "Copy", shortcut: "Ctrl+C", run: { [weak self] in self?.copySelection() }))
        }
        guard !items.isEmpty else { return }
        showMenu(items, UIRect(x: x, y: y, width: 1, height: 1))
    }

    func toggleFreeze() {
        freeze.toggle()
        clampScroll()
        invalidate()
    }

    /// A column as wide as its widest cell (of its first 5,000).
    private func autofit(_ c: Int) {
        guard let canvas = lastCanvasRef else { return }
        let p = PanelPaint(canvas: canvas, scale: scale)
        var w: Float = 0
        for (i, r) in rows.prefix(5000).enumerated() where c < r.count && !r[c].isEmpty {
            w = max(w, p.width(Self.shown(r[c]), pixels: Self.pixels, semibold: headed && i == 0) / scale)
        }
        setWidth(c, min(800, max(40, w + 18)))
    }

    private weak var lastCanvasRef: Canvas?

    private func setWidth(_ c: Int, _ w: Float) {
        guard c < widths.count else { return }
        widths[c] = w
        custom[c] = w
        clampScroll()
        invalidate()
    }

    func scroll(lines: Int) {
        if GetKeyState(Win.VK_SHIFT) < 0 { left -= Float(lines) * 60 } else { top -= lines }
        clampScroll()
        invalidate()
    }

    func selectAll() {
        anchor = (-1, -1)
        head = (-1, -1)
        invalidate()
    }

    func copySelection() {
        guard let sel = selection else { return }
        copy(sel.rows.map { r in sel.cols.map { cell(r, $0) }.joined(separator: "\t") }.joined(separator: "\r\n"))
    }

    // MARK: Keys and editing

    /// True if it was used.
    func key(_ key: Int32, shift: Bool, ctrl: Bool) -> Bool {
        if var e = editing {
            switch key {
            case Win.VK_RETURN: commitEdit(); move(to: (min(order.count - 1, e.row + 1), e.col))
            case Win.VK_TAB:
                commitEdit()
                move(to: (e.row, shift ? max(0, e.col - 1) : min(columns - 1, e.col + 1)))
            case Win.VK_ESCAPE: editing = nil; invalidate()
            case Win.VK_UP where !shift && !ctrl: commitEdit(); move(to: (max(0, e.row - 1), e.col))
            case Win.VK_DOWN where !shift && !ctrl: commitEdit(); move(to: (min(order.count - 1, e.row + 1), e.col))
            default:
                if e.field.key(key, shift: shift, ctrl: ctrl, paste: { [weak self] in self?.paste() }, copy: { [weak self] in self?.copy($0) }) == .pass { return ctrl }
                editing = e
                invalidate()
            }
            return true
        }
        if ctrl {
            switch key {
            case 0x43, Win.VK_INSERT: copySelection(); return true
            case 0x41: selectAll(); return true
            case Win.VK_HOME: move(to: (0, 0), extend: shift); return true
            case Win.VK_END: move(to: (max(order.count - 1, 0), max(columns - 1, 0)), extend: shift); return true
            default: return false
            }
        }
        guard !order.isEmpty, columns > 0 else { return false }
        var h = head.map { ($0.0 < 0 ? 0 : $0.0, $0.1 < 0 ? 0 : $0.1) } ?? (frozen ? min(1, order.count - 1) : 0, 0)
        let page = max(bodyRows - 1, 1)
        switch key {
        case Win.VK_LEFT: h.1 = max(0, h.1 - 1)
        case Win.VK_RIGHT: h.1 = min(columns - 1, h.1 + 1)
        case Win.VK_UP: h.0 = max(0, h.0 - 1)
        case Win.VK_DOWN: h.0 = min(order.count - 1, h.0 + 1)
        case Win.VK_RETURN: h.0 = min(order.count - 1, h.0 + (shift ? -1 : 1)); if h.0 < 0 { h.0 = 0 }; move(to: h); return true
        case Win.VK_TAB: h.1 = shift ? max(0, h.1 - 1) : min(columns - 1, h.1 + 1); move(to: h); return true
        case Win.VK_PRIOR: h.0 = max(0, h.0 - page)
        case Win.VK_NEXT: h.0 = min(order.count - 1, h.0 + page)
        case Win.VK_HOME: h.1 = 0
        case Win.VK_END: h.1 = columns - 1
        case 0x71:  // F2: change the cell, as in Excel
            if editable { beginEdit(h.0, h.1, typed: nil) }
            return true
        case Win.VK_DELETE, Win.VK_BACK:
            // The selected cells emptied.
            if editable, let sel = selection {
                for r in sel.rows { for c in sel.cols { setCell(r, c, "", save: false) } }
                onEdit?(rows)
                invalidate()
            }
            return true
        default: return false
        }
        move(to: h, extend: shift)
        return true
    }

    /// Typing over a selected cell starts changing it, as in a spreadsheet.
    func typed(_ text: String) {
        if var e = editing {
            e.field.insert(text.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: ""))
            editing = e
            invalidate()
            return
        }
        guard editable, let h = head, h.0 >= 0, h.1 >= 0, !text.unicodeScalars.contains(where: { $0.value < 0x20 }) else { return }
        beginEdit(h.0, h.1, typed: text)
    }

    private func move(to h: (Int, Int), extend: Bool = false) {
        if extend, anchor != nil { head = h } else { anchor = h; head = h }
        reveal(h)
        invalidate()
    }

    /// Scrolls a cell into view.
    private func reveal(_ h: (Int, Int)) {
        if h.0 >= 0, !(frozen && h.0 == 0) {
            let r = h.0 - (frozen ? 1 : 0)
            if r < top { top = r } else if r >= top + bodyRows { top = r - bodyRows + 1 }
        }
        if h.1 >= 0, h.1 < widths.count {
            let start = widths.prefix(h.1).reduce(0, +), end = start + widths[h.1]
            let room = max(grid.width / scale - rowHeaderW - 12, 0)
            if start < left { left = start } else if end > left + room { left = end - room }
        }
        clampScroll()
    }

    func beginEdit(_ r: Int, _ c: Int, typed: String?) {
        guard editable, r >= 0, r < order.count, c >= 0, c < columns else { return }
        commitEdit()
        var field = TextFieldState(typed ?? cell(r, c))
        // Typed over: the caret after what was typed; double-clicked: all of it, to type over or change.
        if typed == nil { field.selectAll() }
        editing = (r, c, field)
        anchor = (r, c)
        head = (r, c)
        reveal((r, c))
        invalidate()
    }

    /// The change kept (and saved), the field gone.
    @discardableResult
    func commitEdit() -> Bool {
        guard let e = editing else { return false }
        editing = nil
        if e.field.text != cell(e.row, e.col) { setCell(e.row, e.col, e.field.text) }
        invalidate()
        return true
    }

    private func setCell(_ r: Int, _ c: Int, _ value: String, save: Bool = true) {
        guard r >= 0, r < order.count else { return }
        let src = order[r]
        var cells = rows[src]
        guard c < cells.count || !value.isEmpty else { return }
        while cells.count <= c { cells.append("") }
        cells[c] = value
        rows[src] = cells
        sheets[current].rows = rows
        if c >= columns {
            columns = c + 1
            while widths.count < columns { widths.append(64) }
        }
        if save { onEdit?(rows) }
        invalidate()
    }

    // MARK: For tests

    func setCellForTesting(_ r: Int, _ c: Int, _ value: String) {
        anchor = (r, c)
        head = (r, c)
        setCell(r, c, value)
    }
    func selectForTesting(_ r: Int, _ c: Int) { anchor = (r, c); head = (r, c); invalidate() }
    var widthsForTesting: [Float] { widths }
    func resizeForTesting(_ c: Int, _ w: Float) { setWidth(c, w) }
    var shownFirstColumnForTesting: [String] { order.map { rows[$0].first ?? "" } }
}
