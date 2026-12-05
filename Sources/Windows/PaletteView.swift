import CCanvas
import Foundation

/// Draws the command palette over the window.
struct PaletteView {
    let canvas: Canvas
    let model: PaletteModel
    let layout: PaletteLayout
    var hoveredRow: Int?
    /// In Search in Project Folder's find bar: the button under the pointer (see `PaletteFindPart`).
    var hoveredPart: PaletteFindPart? = nil

    /// Both fields' text at one size, typed in or not, so neither grows or shrinks as the caret goes between them.
    static func fieldPixels(_ model: PaletteModel, scale: Float) -> Float { (model.find != nil ? 14 : 15) * scale }

    private var scale: Float { layout.scale }
    private var fg: UInt32 { TerminalPalette.foreground }

    private func label(_ text: String, _ r: UIRect, pixels: Float, semibold: Bool = false, color: UInt32? = nil, alpha: Float = 1) {
        let units = Array(text.utf16)
        sol_canvas_draw_label(canvas.raw, r.x, r.y, r.width, r.height, units, Int32(units.count), pixels, semibold ? 1 : 0, color ?? fg, alpha)
    }

    private func width(of text: String, pixels: Float, semibold: Bool = false) -> Float {
        let units = Array(text.utf16)
        return sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels, semibold ? 1 : 0)
    }

    func draw() {
        let p = layout.panel, radius = 12 * scale
        // A soft edge of shadow, then the panel.
        for (grow, alpha) in [(Float(10), Float(0.06)), (6, 0.08), (3, 0.12)] {
            let g = grow * scale
            sol_canvas_fill_rounded(canvas.raw, p.x - g, p.y - g + 2 * scale, p.width + g * 2, p.height + g * 2, radius + g, 0x000000, alpha)
        }
        sol_canvas_fill_rounded(canvas.raw, p.x, p.y, p.width, p.height, radius, TerminalPalette.mix(TerminalPalette.surface, TerminalPalette.chrome, 0.75), 1)
        sol_canvas_stroke_rounded(canvas.raw, p.x + 0.5, p.y + 0.5, p.width - 1, p.height - 1, radius, fg, 0.14, 1)
        drawField()
        sol_canvas_fill_rect(canvas.raw, p.x + 10 * scale, layout.dividerY, p.width - 20 * scale, 1, fg, 0.10)
        if model.rows.isEmpty {
            label(model.emptyMessage, insetRow(layout.row(0)), pixels: 13 * scale, alpha: 0.55)
            return
        }
        for visible in 0..<model.visibleRowCount where model.scrollTop + visible < model.rows.count {
            drawRow(model.rows[model.scrollTop + visible], index: model.scrollTop + visible, in: layout.row(visible), visible: visible)
        }
        // Its scrollbar, down the rows' right, inside the panel's edge.
        let first = layout.row(0), last = layout.row(max(model.visibleRowCount - 1, 0)), model = self.model
        let track = UIRect(x: first.x, y: first.y, width: first.width - 4 * scale, height: last.maxY - first.y)
        ScrollBars.draw(id: "palette", on: canvas, track: track, axis: .vertical, total: Double(model.rows.count), visible: Double(model.visibleRowCount),
                        offset: Double(model.scrollTop), scale: scale) { top in
            model.scroll(by: Int(top.rounded()) - model.scrollTop)
        }
    }

    private func drawField() {
        let pixels = Self.fieldPixels(model, scale: scale)
        if let find = model.find {
            // Search in Project Folder: a chevron for the replace row, VS Code's toggles, and the replace row itself.
            let chevron = UIRect(x: layout.icon.x - 2 * scale, y: layout.icon.midY - 13 * scale, width: layout.icon.width + 4 * scale, height: 26 * scale)
            if hoveredPart == .chevron { sol_canvas_fill_rounded(canvas.raw, chevron.x, chevron.y, chevron.width, chevron.height, 5 * scale, fg, 0.10) }
            sol_canvas_draw_icon(canvas.raw, layout.icon.x, layout.icon.y, layout.icon.width, layout.icon.height,
                                 find.replaceShown ? 0xE70D : 0xE76C, 12 * scale, fg, hoveredPart == .chevron ? 0.95 : 0.6)
            let toggles: [(String, Bool)] = [("Aa", find.options.matchCase), ("ab", find.options.wholeWord), (".*", find.options.regex)]
            for (i, t) in toggles.enumerated() {
                let r = layout.toggle(i)
                if t.1 {
                    sol_canvas_fill_rounded(canvas.raw, r.x, r.y, r.width, r.height, 5 * scale, TerminalPalette.accent, 0.3)
                    sol_canvas_stroke_rounded(canvas.raw, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 5 * scale, TerminalPalette.accent, 0.8, 1)
                } else if hoveredPart == .toggle(i) {
                    sol_canvas_fill_rounded(canvas.raw, r.x, r.y, r.width, r.height, 5 * scale, fg, 0.10)
                }
                let w = width(of: t.0, pixels: 12.5 * scale, semibold: true)
                label(t.0, UIRect(x: (r.x + (r.width - w) / 2).rounded(), y: r.y, width: w + 2, height: r.height), pixels: 12.5 * scale, semibold: true, alpha: t.1 || hoveredPart == .toggle(i) ? 1 : 0.55)
            }
            if find.replaceShown {
                let b = layout.replaceAllButton
                sol_canvas_fill_rounded(canvas.raw, b.x, b.y, b.width, b.height, 6 * scale, fg, hoveredPart == .replaceAll ? 0.16 : 0.08)
                sol_canvas_stroke_rounded(canvas.raw, b.x + 0.5, b.y + 0.5, b.width - 1, b.height - 1, 6 * scale, fg, 0.16, 1)
                let w = width(of: "Replace All", pixels: 12 * scale, semibold: true)
                label("Replace All", UIRect(x: (b.x + (b.width - w) / 2).rounded(), y: b.y, width: w + 2, height: b.height), pixels: 12 * scale, semibold: true)
            }
            // The field not being typed in, as plain text (or its placeholder).
            if find.replaceShown {
                let other = model.editingReplace ? layout.field : layout.replaceField
                let text = model.editingReplace ? model.query : model.replacement
                let hint = model.editingReplace ? model.placeholder : "Replace  (Enter replaces all)"
                sol_canvas_push_clip(canvas.raw, other.x, other.y, other.width, other.height)
                label(text.isEmpty ? hint : text, other, pixels: pixels, alpha: text.isEmpty ? 0.45 : 1)
                sol_canvas_pop_clip(canvas.raw)
            }
        } else {
            sol_canvas_draw_icon(canvas.raw, layout.icon.x, layout.icon.y, layout.icon.width, layout.icon.height, model.icon, 14 * scale, TerminalPalette.accent, 0.9)
        }
        let typingReplace = model.find?.replaceShown == true && model.editingReplace
        let f = typingReplace ? layout.replaceField : layout.field
        let placeholder = typingReplace ? "Replace  (Enter replaces all)" : model.placeholder
        // A long path slides left, so the caret stays in view.
        let beforeCaret = width(of: model.textBeforeCaret, pixels: pixels)
        let shift = max(beforeCaret - f.width + 4 * scale, 0).rounded()
        if model.fieldText.isEmpty {
            label(placeholder, f, pixels: pixels, alpha: 0.45)
        } else {
            sol_canvas_push_clip(canvas.raw, f.x, f.y, f.width, f.height)
            if let r = model.selection {
                let chars = Array(model.fieldText)
                let from = width(of: String(chars[..<r.lowerBound]), pixels: pixels), to = width(of: String(chars[..<r.upperBound]), pixels: pixels)
                let h = 22 * scale
                sol_canvas_fill_rounded(canvas.raw, f.x + from - shift, (f.midY - h / 2).rounded(), to - from, h, 3 * scale, TerminalPalette.accent, 0.35)
            }
            let full = width(of: model.fieldText, pixels: pixels).rounded(.up) + 8 * scale
            label(model.fieldText, UIRect(x: f.x - shift, y: f.y, width: max(full, f.width + shift), height: f.height), pixels: pixels)
            sol_canvas_pop_clip(canvas.raw)
        }
        // No caret while there's a selection, as in Windows' own fields; else it blinks, as every field's.
        guard model.selection == nil, CaretBlink.shown else { return }
        let caretX = f.x + beforeCaret - shift
        let height = 20 * scale
        sol_canvas_fill_rect(canvas.raw, caretX.rounded(), (f.midY - height / 2).rounded(), max(scale.rounded(), 1), height, TerminalPalette.accent, 1)
    }

    private func insetRow(_ r: UIRect) -> UIRect {
        let inset = 14 * scale
        return UIRect(x: r.x + inset, y: r.y, width: r.width - inset * 2, height: r.height)
    }

    private func drawRow(_ item: PaletteItem, index: Int, in r: UIRect, visible: Int) {
        if item.isHeader {
            if visible > 0 { sol_canvas_fill_rect(canvas.raw, r.x + 10 * scale, r.y + 8 * scale, r.width - 20 * scale, 1, fg, 0.10) }
            let lowered = UIRect(x: r.x + 14 * scale, y: r.y + 10 * scale, width: r.width - 28 * scale, height: r.height - 10 * scale)
            label(item.keepsCase ? item.title : item.title.uppercased(), lowered, pixels: 11 * scale, semibold: true, alpha: item.keepsCase ? 0.75 : 0.5)
            return
        }
        let inset = 2 * scale
        if index == model.selected {
            sol_canvas_fill_rounded(canvas.raw, r.x + inset, r.y + scale, r.width - inset * 2, r.height - scale * 2, 7 * scale, TerminalPalette.accent, 0.20)
        } else if hoveredRow == visible {
            sol_canvas_fill_rounded(canvas.raw, r.x + inset, r.y + scale, r.width - inset * 2, r.height - scale * 2, 7 * scale, fg, 0.06)
        }
        let content = insetRow(r)
        var right = content.maxX
        if !item.shortcut.isEmpty {
            let pixels = 11.5 * scale, textWidth = width(of: item.shortcut, pixels: pixels, semibold: true).rounded(.up)
            let chipWidth = textWidth + 12 * scale, chipHeight = 20 * scale
            let chipX = right - chipWidth, chipY = (r.midY - chipHeight / 2).rounded()
            sol_canvas_fill_rounded(canvas.raw, chipX, chipY, chipWidth, chipHeight, 5 * scale, fg, 0.08)
            label(item.shortcut, UIRect(x: chipX + 6 * scale, y: chipY, width: textWidth + 2, height: chipHeight), pixels: pixels, semibold: true, alpha: 0.75)
            right = chipX - 8 * scale
        }
        if !item.category.isEmpty {
            let pixels = 11.5 * scale, w = width(of: item.category, pixels: pixels).rounded(.up)
            label(item.category, UIRect(x: right - w, y: r.y, width: w + 2, height: r.height), pixels: pixels, alpha: 0.5)
            right -= w + 12 * scale
        }
        label(item.title, UIRect(x: content.x, y: r.y, width: max(right - content.x, 0), height: r.height), pixels: 13 * scale)
    }
}

/// The find bar's buttons, for hovering: the chevron (the replace row), a toggle (Aa, ab, .*), Replace All.
enum PaletteFindPart: Equatable { case chevron, toggle(Int), replaceAll }
