import AppKit

// The review's panel (ProjectReview.swift): a worker's diff over its Lead, one file at a time, with ‹ Prev and Next ›
// going on through the ready workers. A click on a line (Shift-click for a run of them) opens a box
// for a comment under it; comments collect for each worker until "Send N comments" sends them to it as one message
// (ReviewComments.message), and "Approve & merge" merges it as the Lead would.

final class ReviewPanelView: NSView {
    weak var host: ReviewSplit?
    let header = ReviewHeaderCanvas()
    let canvas = ReviewDiffCanvas()
    let footer = ReviewFooterCanvas()
    private(set) lazy var scroll = CanvasScroll(canvas)
    let field = ReviewCommentField()

    /// The rows a comment's being written on (and which comment, when one's being changed).
    var composing: ClosedRange<Int>? {
        didSet { if composing == nil { editing = nil; field.stringValue = ""; field.removeFromSuperview() } }
    }
    var editing: Int?

    static let headerH: CGFloat = 40
    static let footerH: CGFloat = 42

    override init(frame: NSRect) {
        super.init(frame: frame)
        header.panel = self
        footer.panel = self
        canvas.panel = self
        addSubview(header)
        addSubview(scroll)
        addSubview(footer)
        field.panel = self
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    var review: LeadReview? { host?.review }

    override func layout() {
        super.layout()
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.headerH)
        footer.frame = NSRect(x: 0, y: bounds.height - Self.footerH, width: bounds.width, height: Self.footerH)
        scroll.frame = NSRect(x: 0, y: Self.headerH, width: bounds.width, height: max(0, bounds.height - Self.headerH - Self.footerH))
        scroll.refit()
        placeField()
    }

    /// Esc closes the review (a comment being written takes it first, to let the comment go).
    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 { return close() }
        super.keyDown(with: e)
    }

    override func cancelOperation(_ sender: Any?) { close() }

    private func close() {
        host?.close()
    }

    /// The worker's chip's color: a ready worker's green, else its state's.
    var tint: NSColor {
        guard let host, let name = review?.worker else { return AgentStatus.done.color }
        if host.isReady(name) { return AgentStatus.done.color }
        return host.worker(name).map { AgentWords.worker($0.info, $0.tab.focusedPane).color } ?? AgentStatus.done.color
    }

    override func draw(_ dirtyRect: NSRect) {
        // The worker's edge (a ready one's green), inside the window's outline of the card.
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Cards.radius, yRadius: Cards.radius)
        tint.withAlphaComponent(0.35).setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    /// The height its diff would like: its rows, up to the room there is.
    var preferredHeight: CGFloat {
        let rows = CGFloat(review?.current?.lines.count ?? 3)
        return Self.headerH + Self.footerH + rows * ReviewDiffCanvas.rowH + 16
    }

    /// The file (or worker) changed: drawn again from the top.
    func reload() {
        canvas.forget()
        refresh()
        scroll.scrollToTop()
    }

    /// Drawn again where it is.
    func refresh() {
        header.needsDisplay = true
        footer.needsDisplay = true
        scroll.refit()
        placeField()
    }

    func restyle() {
        canvas.forget()
        field.restyle()
        refresh()
        needsDisplay = true
    }

    /// The comment box's field, where the canvas left room for it.
    private func placeField() {
        guard composing != nil, let r = canvas.composeField else {
            field.removeFromSuperview()
            return
        }
        if field.superview !== canvas {
            canvas.addSubview(field)
            field.restyle()
            window?.makeFirstResponder(field)
        }
        field.frame = r
    }

    /// Starts a comment on `rows`, or changes comment `index`.
    func compose(_ rows: ClosedRange<Int>, editing index: Int? = nil, text: String = "") {
        composing = rows
        editing = index
        field.stringValue = text
        field.placeholderString = rows.count == 1 ? "Comment on this line" : "Comment on these \(rows.count) lines"
        refresh()
        window?.makeFirstResponder(field)
        canvas.scrollToVisible(canvas.composeBox ?? .zero)
    }

    /// Keeps what's typed as a comment for the worker.
    func saveComment() {
        guard let rows = composing, let review, let name = review.worker, let f = review.current else { return }
        let words = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { composing = nil; return refresh() }
        let picked = rows.filter { f.lines.indices.contains($0) }.map { f.lines[$0] }.filter { $0.kind != .hunk && $0.kind != .note }
        guard let first = picked.first, let last = picked.last, let n0 = ReviewDiffCanvas.number(first), let n1 = ReviewDiffCanvas.number(last) else { return }
        let c = ReviewComment(path: f.path, line: n0, endLine: picked.count > 1 ? n1 : nil, removed: first.kind == .removed,
                              quoted: picked.map(\.text), text: words)
        var list = review.comments[name] ?? []
        if let i = editing, list.indices.contains(i) { list[i] = c } else { list.append(c) }
        review.comments[name] = list
        composing = nil
        host?.refresh()
        refresh()
        window?.makeFirstResponder(canvas)
    }

    func cancelComment() {
        composing = nil
        refresh()
        window?.makeFirstResponder(canvas)
    }
}

/// Where a comment's written: Return keeps it, Shift-Return starts a new line, Esc lets it go.
final class ReviewCommentField: NSTextField, NSTextFieldDelegate {
    weak var panel: ReviewPanelView?

    init() {
        super.init(frame: .zero)
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = false
        maximumNumberOfLines = 0
        cell?.wraps = true
        cell?.isScrollable = false
        delegate = self
        restyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    func restyle() {
        let th = Config.shared.theme
        font = .systemFont(ofSize: 12.5)
        textColor = th.foreground
        if let p = placeholderString {
            placeholderAttributedString = NSAttributedString(string: p, attributes: [.font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: th.dimText])
        }
    }

    override var placeholderString: String? {
        didSet { if placeholderString != nil, placeholderAttributedString?.string != placeholderString { restyle() } }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                panel?.saveComment()
            }
            return true
        }
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            panel?.cancelComment()
            return true
        }
        return false
    }
}

// MARK: The header and footer

/// Whose diff it is (the worker's chip, its branch, +N −M), the file showing and where it is in the diff, and ‹ Prev,
/// Next › and ✕.
final class ReviewHeaderCanvas: PageCanvas {
    weak var panel: ReviewPanelView?

    override func render() -> CGFloat {
        let h = bounds.height
        line(h - 1, from: 0, to: bounds.width, th.foreground.withAlphaComponent(0.06))
        guard let panel, let host = panel.host, let review = panel.review, let name = review.worker else { return h }
        // Right to left: ✕, Next ›, ‹ Prev.
        let x0 = NSRect(x: bounds.width - 34, y: (h - 24) / 2, width: 24, height: 24)
        if hover == "close" { fill(x0, th.foreground.withAlphaComponent(isPressed("close") ? 0.14 : 0.08), radius: 6) }
        symbol("xmark", x0, hover == "close" ? th.foreground : th.dimText, size: 10, weight: .semibold)
        hit(x0, "close") { [weak host] in host?.close() }
        var right = x0.minX - 8
        for (title, id, by) in [("Next ›", "next", 1), ("‹ Prev", "prev", -1)] {
            right -= small(title, id: id, rightEdge: right, y: (h - 26) / 2) { [weak host] in host?.step(by) } + 6
        }
        right -= 6
        var x: CGFloat = 12
        // The worker, in its state's color (a ready one's green).
        let cf = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let cw = PageCanvas.textWidth(name, cf) + 16
        let chip = NSRect(x: x, y: (h - 20) / 2, width: cw, height: 20)
        let tint = panel.tint
        fill(chip, tint.withAlphaComponent(th.isDark ? 0.22 : 0.16), radius: 5)
        let chipText = th.isDark ? tint.mix(.white, 0.55) : tint.mix(.black, 0.4)
        text(name, cf, chipText, x: chip.minX, y: chip.minY + 3, width: cw, align: .center)
        x = chip.maxX + 9
        let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let w = host.worker(name)?.info
        if let b = w?.worktree?.branch ?? (w != nil ? "the Lead's folder" : nil), right - x > 120 {
            x += text(b, mono, th.dimText, x: x, y: (h - 14) / 2, width: min(220, right - x - 100)) + 9
        }
        if let c = host.counts, c.added + c.removed > 0, right - x > 90 {
            x += text("+\(c.added)", mono, th.green, x: x, y: (h - 14) / 2, width: 60) + 5
            x += text("−\(c.removed)", mono, th.red, x: x, y: (h - 14) / 2, width: 60) + 12
        }
        // The file, and where it is: "AuthStore.swift  1 of 3 files".
        let f = review.current
        let pos = review.loading && f == nil ? "Reading its changes…" : ReviewComments.position(review.file, of: review.files.count)
        let pf = NSFont.systemFont(ofSize: 12), pw = PageCanvas.textWidth(pos, pf)
        if let f, right - x - pw > 60 {
            let tf = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
            x += text((f.path as NSString).lastPathComponent, tf, th.isDark ? .white : th.foreground, x: x, y: (h - 16) / 2, width: right - x - pw - 10) + 10
        }
        text(pos, pf, th.dimText, x: x, y: (h - 15) / 2, width: max(0, right - x))
        return h
    }

    override func tip(for id: String) -> String? {
        switch id {
        case "prev": return "The previous file, or the previous ready worker's last"
        case "next": return "The next file, or the next ready worker's first"
        case "close": return "Close the review (Esc; comments not sent yet are kept)"
        default: return nil
        }
    }

    /// A small button with its right edge at `rightEdge`; its width.
    @discardableResult
    func small(_ title: String, id: String, rightEdge: CGFloat, y: CGFloat, look primary: Bool = false, action: @escaping () -> Void) -> CGFloat {
        ReviewButtons.draw(self, title, id: id, rightEdge: rightEdge, y: y, primary: primary, action: action)
    }
}

/// What to do with the review: send the comments waiting, or approve and merge.
final class ReviewFooterCanvas: PageCanvas {
    weak var panel: ReviewPanelView?

    override func render() -> CGFloat {
        let h = bounds.height
        line(0, from: 0, to: bounds.width, th.foreground.withAlphaComponent(0.06))
        guard let review = panel?.review, let name = review.worker, let host = panel?.host else { return h }
        let n = review.comments[name]?.count ?? 0
        var right = bounds.width - 10
        let y = (h - 26) / 2
        if n > 0 {
            right -= ReviewButtons.draw(self, "Send \(n) comment\(n == 1 ? "" : "s") to \(name)", id: "send", rightEdge: right, y: y, primary: true) { [weak host] in
                host?.sendComments(name)
            } + 6
        }
        right -= ReviewButtons.draw(self, "Approve & merge", id: "merge", rightEdge: right, y: y, primary: n == 0) { [weak host] in host?.merge(name) } + 6
        let hint = review.notes[name] ?? (n > 0 ? "\(n) comment\(n == 1 ? "" : "s") waiting for \(name)" : "Click a line to comment on it; Shift-click to take in the lines between")
        text(hint, .systemFont(ofSize: 12), th.dimText, x: 14, y: (h - 15) / 2, width: max(0, right - 22))
        return h
    }
}

/// The review's buttons.
enum ReviewButtons {
    static func draw(_ c: PageCanvas, _ title: String, id: String, rightEdge: CGFloat, y: CGFloat, primary: Bool, action: @escaping () -> Void) -> CGFloat {
        let th = c.th, font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let w = PageCanvas.textWidth(title, font) + 22
        let r = NSRect(x: rightEdge - w, y: y, width: w, height: 26)
        let hot = c.hover == id, down = c.isPressed(id)
        if primary {
            c.fill(r, th.accent.withAlphaComponent(down ? 0.75 : hot ? 0.9 : 1), radius: 7)
            c.text(title, font, th.accent.luminance > 0.55 ? NSColor.black.withAlphaComponent(0.85) : .white, x: r.minX, y: r.minY + 5, width: w, align: .center)
        } else {
            c.fill(r, th.foreground.withAlphaComponent(down ? 0.16 : hot ? 0.12 : 0.07), radius: 7)
            c.stroke(r, th.foreground.withAlphaComponent(0.12), radius: 7)
            c.text(title, font, th.foreground, x: r.minX, y: r.minY + 5, width: w, align: .center)
        }
        c.hit(r, id, action)
        return w
    }
}

// MARK: The diff

/// The file's diff: a line number, + or −, and the line in its language's colors, on green or red; comments under the
/// lines they're on, and the box for a new one.
final class ReviewDiffCanvas: PageCanvas {
    weak var panel: ReviewPanelView?
    static let rowH: CGFloat = 20
    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let numW: CGFloat = 40, signW: CGFloat = 14

    /// Where the comment box's field goes, and the whole box (set as the diff's laid out).
    private(set) var composeField: NSRect?
    private(set) var composeBox: NSRect?
    /// Each line, colored, for the file showing.
    private var colored: [Int: NSAttributedString] = [:]
    private var coloredFor: String?

    func forget() {
        colored = [:]
        coloredFor = nil
    }

    /// The line number a row shows: its new one, or a removed line's old one.
    static func number(_ l: DiffFile.Line) -> Int? { l.kind == .removed ? l.old : l.new ?? l.old }

    /// As a click on row `row` (Shift: taking in the rows from the comment being started).
    func clickRow(_ row: Int, extend: Bool) {
        guard let panel, let f = panel.review?.current, f.lines.indices.contains(row), f.lines[row].kind != .hunk, f.lines[row].kind != .note else { return }
        if extend, let c = panel.composing {
            panel.compose(min(c.lowerBound, row)...max(c.upperBound, row), editing: panel.editing, text: panel.field.stringValue)
        } else {
            panel.compose(row...row)
        }
    }

    override func render() -> CGFloat {
        composeField = nil
        composeBox = nil
        guard let panel, let review = panel.review, let name = review.worker else { return 0 }
        let w = bounds.width
        guard let f = review.current else {
            let says = review.loading ? "Reading \(name)'s changes…" : "\(name) hasn't changed anything yet."
            return 14 + paragraph(says, .systemFont(ofSize: 12.5), th.dimText, x: 16, y: 14, width: w - 32) + 14
        }
        if coloredFor != f.path + Config.shared.theme.name { colored = [:]; coloredFor = f.path + Config.shared.theme.name }
        let comments = (review.comments[name] ?? []).enumerated().filter { $0.element.path == f.path }
        // Each comment under the last row it's on.
        var under: [Int: [(Int, ReviewComment)]] = [:]
        for (i, c) in comments {
            let end = c.endLine ?? c.line
            let row = f.lines.indices.last { r in
                let l = f.lines[r]
                guard l.kind != .hunk, l.kind != .note, Self.number(l) == end else { return false }
                return c.endLine == nil ? (l.kind == .removed) == c.removed : true
            }
            if let row { under[row, default: []].append((i, c)) }
        }
        let textX = Self.numW + Self.signW
        var y: CGFloat = 6
        for (r, l) in f.lines.enumerated() {
            let rect = NSRect(x: 0, y: y, width: w, height: Self.rowH)
            let picked = panel.composing?.contains(r) == true
            if visible(rect) {
                switch l.kind {
                case .added: fill(rect, th.green.withAlphaComponent(th.isDark ? 0.14 : 0.13))
                case .removed: fill(rect, th.red.withAlphaComponent(th.isDark ? 0.14 : 0.11))
                case .hunk: fill(rect, th.accent.withAlphaComponent(0.06))
                default: break
                }
                if picked {
                    fill(rect, th.accent.withAlphaComponent(0.16))
                    fill(NSRect(x: 0, y: y, width: 2, height: Self.rowH), th.accent)
                } else if hover == "row.\(r)", l.kind != .hunk, l.kind != .note {
                    fill(rect, th.foreground.withAlphaComponent(0.05))
                }
                if l.kind == .hunk {
                    text("⋯  " + l.text, Self.font, th.dimText, x: textX, y: y + 3, width: w - textX - 8)
                } else {
                    if hover == "row.\(r)" && !picked && l.kind != .note {
                        // The comment button, where the line number is.
                        let b = NSRect(x: 4, y: y + 2, width: 16, height: 16)
                        fill(b, th.accent, radius: 4)
                        text("+", .systemFont(ofSize: 12, weight: .bold), th.accent.luminance > 0.55 ? .black : .white, x: b.minX, y: b.minY, width: b.width, align: .center)
                    } else if let n = Self.number(l), l.kind != .note {
                        text("\(n)", Self.font, th.dimText.withAlphaComponent(0.75), x: 0, y: y + 2, width: Self.numW - 12, align: .right)
                    }
                    let sign = l.kind == .added ? "+" : l.kind == .removed ? "−" : ""
                    if !sign.isEmpty { text(sign, Self.font, l.kind == .added ? th.green : th.red, x: Self.numW, y: y + 2, width: Self.signW) }
                    drawCode(r, l, f, x: textX, y: y + 2, width: w - textX - 6)
                }
            }
            if l.kind != .hunk && l.kind != .note {
                hit(rect, "row.\(r)") { [weak self] in
                    self?.clickRow(r, extend: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
                }
            }
            y += Self.rowH
            for (i, c) in under[r] ?? [] where panel.editing != i || panel.composing == nil {
                y = comment(c, index: i, x: textX, y: y + 4, width: w - textX - 12) + 6
            }
            if let rows = panel.composing, rows.upperBound == r {
                y = composer(x: textX, y: y + 4, width: w - textX - 12) + 6
            }
        }
        return y + 8
    }

    /// A line's text in its language's colors, cut off at the right.
    private func drawCode(_ r: Int, _ l: DiffFile.Line, _ f: DiffFile, x: CGFloat, y: CGFloat, width: CGFloat) {
        let s: NSAttributedString
        if let c = colored[r] { s = c } else {
            let m = NSMutableAttributedString(string: l.text.replacingOccurrences(of: "\t", with: "    "),
                                              attributes: [.font: Self.font, .foregroundColor: l.kind == .note ? th.dimText : th.foreground])
            if l.kind != .note, let lang = SyntaxLanguage(path: f.path) { SyntaxHighlighter.highlight(m, as: lang) }
            colored[r] = m
            s = m
        }
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.clip(to: NSRect(x: x, y: y - 2, width: max(0, width), height: Self.rowH))
        s.draw(at: NSPoint(x: x, y: y))
        ctx.restoreGState()
    }

    /// A comment waiting to be sent, under its line: its words, with Edit and ×. The box's bottom.
    private func comment(_ c: ReviewComment, index: Int, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        let f = NSFont.systemFont(ofSize: 12.5)
        let textW = width - 74
        let h = paragraphHeight(c.text, f, width: textW) + 30
        let box = NSRect(x: x, y: y, width: width, height: h)
        fill(box, th.accent.withAlphaComponent(th.isDark ? 0.10 : 0.07), radius: 7)
        stroke(box, th.accent.withAlphaComponent(0.45), radius: 7)
        let where_ = c.endLine.map { $0 != c.line ? "Lines \(c.line)–\($0)" : "Line \(c.line)" } ?? "Line \(c.line)"
        text(where_ + " · not sent yet", .systemFont(ofSize: 11, weight: .medium), th.dimText, x: box.minX + 10, y: box.minY + 6, width: textW)
        paragraph(c.text, f, th.foreground, x: box.minX + 10, y: box.minY + 22, width: textW)
        let del = NSRect(x: box.maxX - 24, y: box.minY + 4, width: 18, height: 18)
        if hover == "c.delete.\(index)" { fill(del, th.foreground.withAlphaComponent(0.1), radius: 4) }
        text("×", .systemFont(ofSize: 13, weight: .medium), th.dimText, x: del.minX, y: del.minY, width: del.width, align: .center)
        let ew = PageCanvas.textWidth("Edit", .systemFont(ofSize: 11.5, weight: .medium)) + 10
        let edit = NSRect(x: del.minX - ew - 2, y: box.minY + 4, width: ew, height: 18)
        if hover == "c.edit.\(index)" { fill(edit, th.foreground.withAlphaComponent(0.1), radius: 4) }
        text("Edit", .systemFont(ofSize: 11.5, weight: .medium), th.accent, x: edit.minX, y: edit.minY + 2, width: ew, align: .center)
        hit(edit, "c.edit.\(index)") { [weak self] in self?.edit(index) }
        hit(del, "c.delete.\(index)") { [weak self] in self?.delete(index) }
        return box.maxY
    }

    /// The box a new comment's typed in (the field sits in it): Comment and Cancel under it. Its bottom.
    private func composer(x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        let fieldH: CGFloat = 54
        let box = NSRect(x: x, y: y, width: width, height: fieldH + 44)
        composeBox = box
        composeField = NSRect(x: box.minX + 10, y: box.minY + 8, width: box.width - 20, height: fieldH - 6)
        fill(box, th.isDark ? NSColor.black.withAlphaComponent(0.22) : th.background, radius: 7)
        stroke(box, th.accent.withAlphaComponent(0.7), radius: 7)
        let by = box.maxY - 34
        var right = box.maxX - 8
        right -= ReviewButtons.draw(self, "Comment", id: "comment.save", rightEdge: right, y: by, primary: true) { [weak self] in self?.panel?.saveComment() } + 6
        right -= ReviewButtons.draw(self, "Cancel", id: "comment.cancel", rightEdge: right, y: by, primary: false) { [weak self] in self?.panel?.cancelComment() } + 6
        text("Return keeps it · Shift-Return for a new line · Esc lets it go", .systemFont(ofSize: 11), th.dimText, x: box.minX + 10, y: by + 6, width: max(0, right - box.minX - 16))
        return box.maxY
    }

    private func edit(_ index: Int) {
        guard let panel, let review = panel.review, let name = review.worker, let f = review.current,
              let c = review.comments[name]?[safe: index] else { return }
        let rows = f.lines.indices.filter { r in
            guard let n = Self.number(f.lines[r]), f.lines[r].kind != .hunk else { return false }
            return n >= c.line && n <= (c.endLine ?? c.line) && (c.endLine != nil || (f.lines[r].kind == .removed) == c.removed)
        }
        guard let lo = rows.first, let hi = rows.last else { return }
        panel.compose(lo...hi, editing: index, text: c.text)
    }

    private func delete(_ index: Int) {
        guard let panel, let review = panel.review, let name = review.worker, review.comments[name]?.indices.contains(index) == true else { return }
        review.comments[name]?.remove(at: index)
        if panel.editing == index { panel.composing = nil }
        panel.host?.refresh()
        panel.refresh()
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
