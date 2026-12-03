import AppKit

// A spreadsheet in the file editor: CSV, TSV and .xlsx files as a grid (Core/Spreadsheet.swift reads them). Column
// letters and row numbers stay in view while it scrolls; click a cell (⇧-click for a range, a letter or number for a
// column or row) to select, ⌘C copies the selection as tab-separated text, ⌘A selects everything. Under the grid: a
// workbook's sheets as tabs, and the selected cell's whole value.

/// Reading the files: a CSV's text, or a workbook unzipped (with the system's unzip) and its XML read.
enum SpreadsheetFiles {
    static let maxRows = 500_000

    static func text(_ data: Data, path: String) -> (sheets: [Spreadsheet.Sheet], note: String?) {
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let rows = Spreadsheet.csv(text, delimiter: Spreadsheet.delimiter(path: path, sample: String(text.prefix(20_000))), maxRows: maxRows)
        let note = rows.count >= maxRows ? "only its first \(maxRows) rows" : nil
        return ([Spreadsheet.Sheet(name: (path as NSString).lastPathComponent, rows: rows)], note)
    }

    static func workbook(_ data: Data) -> (sheets: [Spreadsheet.Sheet], note: String?) {
        let file = NSTemporaryDirectory() + "solanum-sheet-\(UUID().uuidString).xlsx"
        guard FileManager.default.createFile(atPath: file, contents: data) else { return ([], "Couldn't read the workbook.") }
        defer { try? FileManager.default.removeItem(atPath: file) }
        guard let wb = unzip(file, "xl/workbook.xml"), let rels = unzip(file, "xl/_rels/workbook.xml.rels") else {
            return ([], "This doesn't look like an Excel workbook (.xlsx).")
        }
        let shared = unzip(file, "xl/sharedStrings.xml").map(Spreadsheet.sharedStrings) ?? []
        var truncated = false
        let sheets = Spreadsheet.sheets(workbook: wb, rels: rels).compactMap { s -> Spreadsheet.Sheet? in
            guard let xml = unzip(file, s.part) else { return nil }
            let rows = Spreadsheet.rows(sheet: xml, shared: shared, maxRows: maxRows)
            if rows.count >= maxRows { truncated = true }
            return Spreadsheet.Sheet(name: s.name, rows: rows)
        }
        return (sheets, truncated ? "only the first \(maxRows) rows of a sheet" : nil)
    }

    /// One file from a zip archive.
    static func unzip(_ archive: String, _ entry: String) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = ["-p", archive, entry]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 && !data.isEmpty ? data : nil
    }
}

final class SpreadsheetView: NSView {
    private let scroll = NSScrollView()
    let grid = SheetGridView()
    let bar = SheetBar()
    private(set) var sheets: [Spreadsheet.Sheet] = []
    private(set) var current = 0
    /// Rows left out of a very large file.
    var note: String?

    override var isFlipped: Bool { true }

    init(sheets: [Spreadsheet.Sheet]) {
        self.sheets = sheets
        super.init(frame: .zero)
        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        addSubview(scroll)
        bar.sheetView = self
        addSubview(bar)
        grid.onSelect = { [weak self] in self?.bar.needsDisplay = true }
        show(0)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func scrolled() {
        grid.needsDisplay = true
        window?.invalidateCursorRects(for: grid)
    }

    func show(_ i: Int) {
        guard sheets.indices.contains(i) else { return }
        current = i
        grid.custom = [:]
        grid.rows = sheets[i].rows
        grid.scroll(.zero)
        bar.needsDisplay = true
    }

    var focusView: NSView { grid }

    override func layout() {
        super.layout()
        let bh = SheetBar.height
        scroll.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - bh))
        bar.frame = NSRect(x: 0, y: bounds.height - bh, width: bounds.width, height: bh)
        grid.fit(to: scroll.contentSize)
    }

    func applyTheme() {
        grid.needsDisplay = true
        bar.needsDisplay = true
    }
}

/// The cells, drawn as they come into view.
final class SheetGridView: NSView {
    var rows: [[String]] = [] { didSet { measure() } }
    var onSelect: (() -> Void)?
    static let rowH: CGFloat = 24
    static let headerH: CGFloat = 24
    private var widths: [CGFloat] = []
    /// Columns resized by hand (dragging a letter's right edge), kept when the file's read again.
    var custom: [Int: CGFloat] = [:]
    /// The column being resized: which, and its width and the pointer's x when the drag began.
    private var resizing: (col: Int, width: CGFloat, x: CGFloat)?
    /// Where each column starts (after the row numbers), and the row numbers' width.
    private var starts: [CGFloat] = []
    private var rowHeaderW: CGFloat = 40
    private var columns = 0
    /// The first row looks like headings: drawn bold.
    private var headed = false
    /// The selection: where it started and where it ends (row, column), -1 for a whole row or column.
    private(set) var anchor: (Int, Int)?
    private(set) var head: (Int, Int)?
    private var viewport = NSSize.zero

    private static let font = NSFont.systemFont(ofSize: 12.5)
    private static let bold = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let headerFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private func measure() {
        columns = rows.map(\.count).max() ?? 0
        let sample = rows.prefix(400)
        widths = (0..<columns).map { c in
            let w = sample.map { c < $0.count ? PageCanvas.textWidth($0[c], Self.font) : 0 }.max() ?? 0
            return min(320, max(64, w + 18, PageCanvas.textWidth(Spreadsheet.columnName(c), Self.headerFont) + 18))
        }
        for (c, w) in custom where c < widths.count { widths[c] = w }
        rowHeaderW = max(40, PageCanvas.textWidth(String(rows.count), Self.headerFont) + 20)
        layoutColumns()
        if let first = rows.first, rows.count > 1, !first.isEmpty {
            headed = first.allSatisfy { !$0.isEmpty && Double($0) == nil }
        } else { headed = false }
        anchor = nil
        head = nil
        fit(to: viewport)
        needsDisplay = true
    }

    private func layoutColumns() {
        var x = rowHeaderW
        starts = widths.map { w in defer { x += w }; return x }
    }

    /// The column whose right edge is at `x` (within a few points), in the letters' row.
    private func edge(at p: NSPoint) -> Int? {
        guard p.y < visibleRect.minY + Self.headerH, p.x > visibleRect.minX + rowHeaderW else { return nil }
        return starts.indices.first { abs(starts[$0] + widths[$0] - p.x) <= 4 }
    }

    /// A column as wide as its widest cell (of its first 5,000).
    private func autofit(_ c: Int) {
        let w = rows.prefix(5000).map { c < $0.count ? PageCanvas.textWidth($0[c], headed && $0 == rows[0] ? Self.bold : Self.font) : 0 }.max() ?? 0
        setWidth(c, min(800, max(40, w + 18)))
    }

    private func setWidth(_ c: Int, _ w: CGFloat) {
        widths[c] = w
        custom[c] = w
        layoutColumns()
        fit(to: viewport)
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        let vis = visibleRect
        for c in starts.indices {
            let x = starts[c] + widths[c]
            guard x > vis.minX + rowHeaderW, x < vis.maxX + 4 else { continue }
            addCursorRect(NSRect(x: x - 4, y: vis.minY, width: 8, height: Self.headerH), cursor: .resizeLeftRight)
        }
    }

    func fit(to size: NSSize) {
        viewport = size
        let w = rowHeaderW + widths.reduce(0, +)
        let h = Self.headerH + CGFloat(rows.count) * Self.rowH
        setFrameSize(NSSize(width: max(w, size.width), height: max(h, size.height)))
    }

    private func column(at x: CGFloat) -> Int? {
        guard x >= rowHeaderW, !starts.isEmpty else { return nil }
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= x { lo = mid } else { hi = mid - 1 }
        }
        return x < starts[lo] + widths[lo] ? lo : nil
    }

    /// The selection as rows and columns.
    var selection: (rows: ClosedRange<Int>, cols: ClosedRange<Int>)? {
        guard let a = anchor, let h = head else { return nil }
        let r = a.0 < 0 || h.0 < 0 ? 0...max(0, rows.count - 1) : min(a.0, h.0)...max(a.0, h.0)
        let c = a.1 < 0 || h.1 < 0 ? 0...max(0, columns - 1) : min(a.1, h.1)...max(a.1, h.1)
        return (r, c)
    }

    /// The cell the selection's at: "B12", and what's in it.
    var selectedCell: (ref: String, value: String)? {
        guard let h = head, h.0 >= 0, h.1 >= 0 else { return nil }
        let v = h.0 < rows.count && h.1 < rows[h.0].count ? rows[h.0][h.1] : ""
        return (Spreadsheet.columnName(h.1) + String(h.0 + 1), v)
    }

    override func draw(_ dirtyRect: NSRect) {
        let th = Config.shared.theme
        let vis = visibleRect
        let line = th.foreground.withAlphaComponent(0.08)
        let first = max(0, Int((vis.minY - Self.headerH) / Self.rowH))
        let last = min(rows.count - 1, Int((vis.maxY - Self.headerH) / Self.rowH) + 1)
        let c0 = column(at: max(rowHeaderW, vis.minX + rowHeaderW)) ?? 0
        let c1 = column(at: vis.maxX) ?? max(0, columns - 1)
        let sel = selection
        let numPara = NSMutableParagraphStyle()
        numPara.alignment = .right
        numPara.lineBreakMode = .byTruncatingTail
        let textPara = NSMutableParagraphStyle()
        textPara.lineBreakMode = .byTruncatingTail
        if first <= last, columns > 0 {
            for r in first...last {
                let y = Self.headerH + CGFloat(r) * Self.rowH
                let cells = rows[r]
                for c in c0...max(c0, c1) where c < columns {
                    let cell = NSRect(x: starts[c], y: y, width: widths[c], height: Self.rowH)
                    if let sel, sel.rows.contains(r), sel.cols.contains(c) {
                        th.accent.withAlphaComponent(th.isDark ? 0.2 : 0.14).setFill()
                        cell.fill()
                    }
                    if c < cells.count, !cells[c].isEmpty {
                        let s = cells[c]
                        let numeric = Double(s) != nil
                        let f = headed && r == 0 ? Self.bold : Self.font
                        (s.replacingOccurrences(of: "\n", with: " ⏎ ") as NSString).draw(
                            with: cell.insetBy(dx: 8, dy: 4), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                            attributes: [.font: f, .foregroundColor: th.foreground, .paragraphStyle: numeric ? numPara : textPara])
                    }
                    line.setFill()
                    NSRect(x: cell.maxX - 1, y: y, width: 1, height: Self.rowH).fill()
                }
                line.setFill()
                NSRect(x: vis.minX, y: y + Self.rowH - 1, width: vis.width, height: 1).fill()
            }
        }
        // The selected cell's outline.
        if let h = head, h.0 >= 0, h.1 >= 0, h.1 < columns {
            let r = NSRect(x: starts[h.1], y: Self.headerH + CGFloat(h.0) * Self.rowH, width: widths[h.1], height: Self.rowH)
            th.accent.setStroke()
            let p = NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5))
            p.lineWidth = 2
            p.stroke()
        }
        // Column letters along the top and row numbers down the side, where they're in view.
        let headBG = th.background.mix(th.foreground, th.isDark ? 0.08 : 0.05).withAlphaComponent(1)
        let dim = th.dimText
        headBG.setFill()
        NSRect(x: vis.minX, y: vis.minY, width: vis.width, height: Self.headerH).fill()
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        if columns > 0 {
            for c in c0...max(c0, c1) where c < columns {
                let r = NSRect(x: starts[c], y: vis.minY, width: widths[c], height: Self.headerH)
                if let sel, sel.cols.contains(c) { th.accent.withAlphaComponent(0.18).setFill(); r.fill() }
                (Spreadsheet.columnName(c) as NSString).draw(with: r.insetBy(dx: 2, dy: 5), options: .usesLineFragmentOrigin,
                                                             attributes: [.font: Self.headerFont, .foregroundColor: dim, .paragraphStyle: center])
                line.setFill()
                NSRect(x: r.maxX - 1, y: r.minY, width: 1, height: r.height).fill()
            }
        }
        headBG.setFill()
        NSRect(x: vis.minX, y: vis.minY, width: rowHeaderW, height: vis.height).fill()
        if first <= last {
            for r in first...last {
                let rr = NSRect(x: vis.minX, y: Self.headerH + CGFloat(r) * Self.rowH, width: rowHeaderW, height: Self.rowH)
                guard rr.maxY > vis.minY + Self.headerH else { continue }
                if let sel, sel.rows.contains(r) { th.accent.withAlphaComponent(0.18).setFill(); rr.fill() }
                (String(r + 1) as NSString).draw(with: rr.insetBy(dx: 6, dy: 5), options: .usesLineFragmentOrigin,
                                                 attributes: [.font: Self.headerFont, .foregroundColor: dim, .paragraphStyle: numPara])
            }
        }
        headBG.setFill()
        NSRect(x: vis.minX, y: vis.minY, width: rowHeaderW, height: Self.headerH).fill()
        th.foreground.withAlphaComponent(0.14).setFill()
        NSRect(x: vis.minX, y: vis.minY + Self.headerH - 1, width: vis.width, height: 1).fill()
        NSRect(x: vis.minX + rowHeaderW - 1, y: vis.minY, width: 1, height: vis.height).fill()
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(e.locationInWindow, from: nil)
        // A letter's right edge: drag to resize the column, double-click to fit it to its contents.
        if let c = edge(at: p) {
            if e.clickCount == 2 { autofit(c) } else { resizing = (c, widths[c], p.x) }
            return
        }
        let vis = visibleRect
        let inColumnHeader = p.y < vis.minY + Self.headerH
        let inRowHeader = p.x < vis.minX + rowHeaderW
        let row = inColumnHeader ? -1 : Int((p.y - Self.headerH) / Self.rowH)
        let col = inRowHeader ? -1 : column(at: p.x) ?? -2
        guard col != -2, row < rows.count, !(inColumnHeader && inRowHeader) else {
            if inColumnHeader && inRowHeader { selectAll(nil) }
            return
        }
        let at = (row, col)
        if e.modifierFlags.contains(.shift), anchor != nil { head = at } else { anchor = at; head = at }
        needsDisplay = true
        onSelect?()
    }

    override func mouseUp(with e: NSEvent) { resizing = nil }

    override func mouseDragged(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if let r = resizing {
            setWidth(r.col, max(30, r.width + p.x - r.x))
            return
        }
        guard anchor != nil else { return }
        autoscroll(with: e)
        let row = max(0, min(rows.count - 1, Int((p.y - Self.headerH) / Self.rowH)))
        guard let col = column(at: max(p.x, rowHeaderW)) else { return }
        head = (anchor!.0 < 0 ? -1 : row, anchor!.1 < 0 ? -1 : col)
        needsDisplay = true
        onSelect?()
    }

    @objc override func selectAll(_ sender: Any?) {
        anchor = (-1, -1)
        head = (-1, -1)
        needsDisplay = true
        onSelect?()
    }

    @objc func copy(_ sender: Any?) {
        guard let sel = selection else { return NSSound.beep() }
        let text = sel.rows.map { r -> String in
            sel.cols.map { c in r < rows.count && c < rows[r].count ? rows[r][c] : "" }.joined(separator: "\t")
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    override func keyDown(with e: NSEvent) {
        guard var h = head, h.0 >= 0, h.1 >= 0 else { return super.keyDown(with: e) }
        switch e.keyCode {
        case 123: h.1 = max(0, h.1 - 1)
        case 124: h.1 = min(columns - 1, h.1 + 1)
        case 125, 36: h.0 = min(rows.count - 1, h.0 + 1)
        case 126: h.0 = max(0, h.0 - 1)
        case 48: h.1 = min(columns - 1, h.1 + 1)
        default: return super.keyDown(with: e)
        }
        if e.modifierFlags.contains(.shift) { head = h } else { anchor = h; head = h }
        scrollToVisible(NSRect(x: starts[h.1] - rowHeaderW, y: CGFloat(h.0) * Self.rowH, width: widths[h.1] + rowHeaderW, height: Self.rowH + Self.headerH))
        needsDisplay = true
        onSelect?()
    }
}

/// Under the grid: a workbook's sheets as tabs, the size, and the selected cell's whole value.
final class SheetBar: PageCanvas {
    weak var sheetView: SpreadsheetView?
    static let height: CGFloat = 30

    override func render() -> CGFloat {
        guard let sv = sheetView else { return bounds.height }
        fill(NSRect(x: 0, y: 0, width: bounds.width, height: 1), th.border)
        var x: CGFloat = 10
        let f = NSFont.systemFont(ofSize: 12, weight: .medium)
        if sv.sheets.count > 1 {
            for (i, s) in sv.sheets.enumerated() {
                let w = PageCanvas.textWidth(s.name, f) + 20
                let r = NSRect(x: x, y: 4, width: w, height: 22)
                let id = "sheet.\(i)"
                if i == sv.current { fill(r, th.accent.withAlphaComponent(th.isDark ? 0.25 : 0.16), radius: 6) }
                else if hover == id { fill(r, th.foreground.withAlphaComponent(0.07), radius: 6) }
                text(s.name, f, i == sv.current ? th.foreground : th.dimText, x: r.minX + 10, y: r.minY + 3, width: w - 12)
                hit(r, id) { sv.show(i) }
                x += w + 4
            }
            x += 8
        }
        let rows = sv.grid.rows
        let size = "\(rows.count) row\(rows.count == 1 ? "" : "s") × \(rows.map(\.count).max() ?? 0) columns" + (sv.note.map { " · " + $0 } ?? "")
        x += text(size, .systemFont(ofSize: 11.5), th.dimText, x: x, y: 8, width: max(0, bounds.width * 0.4)) + 16
        if let cell = sv.grid.selectedCell {
            let mono = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
            x += text(cell.ref, mono, th.accent, x: x, y: 8, width: 70) + 10
            text(cell.value.replacingOccurrences(of: "\n", with: " ⏎ "), .systemFont(ofSize: 12), th.foreground, x: x, y: 7.5, width: max(0, bounds.width - x - 10))
        }
        return bounds.height
    }
}
