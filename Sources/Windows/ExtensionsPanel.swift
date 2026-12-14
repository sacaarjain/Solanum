import CCanvas
import Foundation
import WinSDK

/// The Extensions page (Ctrl+Shift+X, or the puzzle piece left of the theme name), in a sub-tab of its own as on the Mac:
/// what's installed, each with Open and Uninstall, and the marketplace, each with Install (WindowsExtensions).
final class ExtensionsPanel: ColumnPanel {
    var invalidate: () -> Void = {}
    /// Opens an installed extension's page.
    var open: (String) -> Void = { _ in }
    /// An extension was uninstalled: its pages close.
    var uninstalled: (String) -> Void = { _ in }

    /// The buttons drawn last frame ("install:<id>", "open:<id>", "uninstall:<id>"), and the one under the pointer.
    private var buttons: [(id: String, rect: UIRect)] = []
    private var hovered: String?

    func draw(on canvas: Canvas, in a: UIRect, scale s: Float) {
        let p = PanelPaint(canvas: canvas, scale: s)
        p.backdrop(a, TerminalPalette.page)
        sol_canvas_push_clip(canvas.raw, a.x, a.y, a.width, a.height)
        defer { sol_canvas_pop_clip(canvas.raw) }
        buttons = []
        let pad = 24 * s, width = min(a.width - pad * 2, 720 * s)
        var y = a.y + 22 * s
        p.label("Extensions", UIRect(x: a.x + pad, y: y, width: width, height: 30 * s), pixels: 22, semibold: true)
        y += 34 * s
        let about = Array("Add features to Solanum. An extension can bring its own page, beside your terminal like Git Graph, and give Claude Code new tools through an MCP server that Solanum runs itself.".utf16)
        y += sol_canvas_paragraph(canvas.raw, a.x + pad, y, width, about, Int32(about.count), 12.5 * s, 0, TerminalPalette.foreground, 0.55, 0) + 22 * s
        let installed = WindowsExtensions.installed.compactMap(WindowsExtensions.find)
        let offered = WindowsExtensions.catalog
        for (title, list, empty) in [("Installed", installed, "Nothing installed yet."), ("Marketplace", offered, "Nothing here yet. Extensions you can add will show up here.")] {
            let cardWidth = min(width, 420 * s)
            p.label(title.uppercased(), UIRect(x: a.x + pad, y: y, width: width, height: 16 * s), pixels: 10.5, semibold: true, alpha: 0.5)
            let count = "\(list.count)", cw = p.width(count, pixels: 10.5)
            p.label(count, UIRect(x: a.x + pad + cardWidth - cw, y: y, width: cw + 1, height: 16 * s), pixels: 10.5, alpha: 0.35)
            y += 22 * s
            if list.isEmpty {
                // An empty card where the extensions would be listed.
                let card = UIRect(x: a.x + pad, y: y, width: cardWidth, height: 56 * s)
                // Solanum's one corner radius, its panes' cards', as every surface an extension page draws has on the Mac.
                sol_canvas_fill_rounded(canvas.raw, card.x, card.y, card.width, card.height, 8 * s, TerminalPalette.foreground, 0.04)
                sol_canvas_stroke_rounded(canvas.raw, card.x + 0.5, card.y + 0.5, card.width - 1, card.height - 1, 8 * s, TerminalPalette.foreground, 0.08, 1)
                p.icon(0xEA86, UIRect(x: card.x + 12 * s, y: card.y, width: 24 * s, height: card.height), pixels: 14, alpha: 0.35)
                let text = Array(empty.utf16)
                _ = sol_canvas_paragraph(canvas.raw, card.x + 44 * s, card.y + (title == "Installed" ? 19 : 11) * s, card.width - 56 * s, text, Int32(text.count), 12 * s, 0,
                                         TerminalPalette.foreground, 0.55, 0)
                y += card.height + 22 * s
                continue
            }
            for ext in list {
                y += drawCard(ext, p: p, canvas: canvas, x: a.x + pad, y: y, width: cardWidth, inInstalled: title == "Installed", scale: s) + 10 * s
            }
            y += 12 * s
        }
    }

    /// One extension's card: its icon, name and publisher, what it does, and its buttons. Returns its height.
    private func drawCard(_ ext: WindowsExtension, p: PanelPaint, canvas: Canvas, x: Float, y: Float, width: Float, inInstalled: Bool, scale s: Float) -> Float {
        let isInstalled = WindowsExtensions.isInstalled(ext.id)
        let textX = x + 52 * s, textW = width - 64 * s
        let summary = Array(ext.summary.utf16)
        let summaryH = sol_canvas_paragraph(canvas.raw, textX, 0, textW, summary, Int32(summary.count), 12 * s, 0, 0, 0, 1)
        var featuresH: Float = 0
        if !inInstalled {
            for f in ext.features {
                let u = Array(("\u{2022}  " + f).utf16)
                featuresH += sol_canvas_paragraph(canvas.raw, textX, 0, textW, u, Int32(u.count), 11.5 * s, 0, 0, 0, 1) + 2 * s
            }
        }
        let h = 14 * s + 20 * s + 4 * s + summaryH + (featuresH > 0 ? 8 * s + featuresH : 0) + 12 * s + 28 * s + 14 * s
        let card = UIRect(x: x, y: y, width: width, height: h)
        sol_canvas_fill_rounded(canvas.raw, card.x, card.y, card.width, card.height, 8 * s, TerminalPalette.foreground, 0.04)
        sol_canvas_stroke_rounded(canvas.raw, card.x + 0.5, card.y + 0.5, card.width - 1, card.height - 1, 8 * s, TerminalPalette.foreground, 0.08, 1)
        p.icon(ext.glyph, UIRect(x: card.x + 12 * s, y: card.y + 12 * s, width: 28 * s, height: 28 * s), pixels: 20, color: TerminalPalette.accent)
        var ty = card.y + 14 * s
        p.label(ext.name, UIRect(x: textX, y: ty, width: textW, height: 20 * s), pixels: 14, semibold: true)
        let nameW = p.width(ext.name, pixels: 14, semibold: true)
        p.label(ext.publisher, UIRect(x: textX + nameW + 8 * s, y: ty, width: max(textW - nameW - 8 * s, 0), height: 20 * s), pixels: 11.5, alpha: 0.45)
        ty += 24 * s
        ty += sol_canvas_paragraph(canvas.raw, textX, ty, textW, summary, Int32(summary.count), 12 * s, 0, TerminalPalette.foreground, 0.7, 0)
        if featuresH > 0 {
            ty += 8 * s
            for f in ext.features {
                let u = Array(("\u{2022}  " + f).utf16)
                ty += sol_canvas_paragraph(canvas.raw, textX, ty, textW, u, Int32(u.count), 11.5 * s, 0, TerminalPalette.foreground, 0.55, 0) + 2 * s
            }
        }
        ty += 12 * s
        var bx = textX
        let actions: [(id: String, title: String, primary: Bool)] = inInstalled
            ? [("open:" + ext.id, "Open", true), ("uninstall:" + ext.id, "Uninstall", false)]
            : isInstalled ? [("open:" + ext.id, "Installed \u{2014} Open", false)] : [("install:" + ext.id, "Install", true)]
        for action in actions {
            let r = UIRect(x: bx, y: ty, width: p.width(action.title, pixels: 12, semibold: true) + 28 * s, height: (28 * s).rounded())
            p.textButton(action.title, r, hovered: hovered == action.id, primary: action.primary)
            buttons.append((action.id, r))
            bx = r.maxX + 8 * s
        }
        return h
    }

    func mouse(_ message: UINT, x: Float, y: Float, in area: UIRect, scale: Float) -> Bool {
        let under = buttons.first { $0.rect.contains(x, y) }?.id
        if under != hovered {
            hovered = under
            invalidate()
        }
        guard message == Win.WM_LBUTTONUP, let id = under else { return false }
        press(id)
        return true
    }

    func mouseLeft() {
        if hovered != nil { hovered = nil; invalidate() }
    }

    /// What a button does, by its id ("install:web-pages"); the tests press them too.
    func press(_ id: String) {
        let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        switch parts[0] {
        case "install":
            WindowsExtensions.install(parts[1])
            open(parts[1])
        case "open": open(parts[1])
        case "uninstall":
            WindowsExtensions.uninstall(parts[1])
            uninstalled(parts[1])
        default: break
        }
        invalidate()
    }

    func scroll(lines: Int, x: Float, y: Float, in area: UIRect, scale: Float) {}
    func key(_ key: Int32, shift: Bool, ctrl: Bool) -> Bool { false }
    func typed(_ text: String) {}
    func reload() { invalidate() }
}
