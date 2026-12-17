import CCanvas
import Foundation

/// The card of a form over the window (New project, New worker, Clean up, a site, a question) and the command palette's
/// panel, as the Mac's (SheetCard.swift, CommandPalette.swift there), so they all look the same: frosted glass, what's
/// behind blurred under a wash of the theme's background, with a thin edge and a soft shadow. A form's dims the window
/// around it, not under its glass.
enum GlassCard {
    static let radius: Float = 14
    /// How the last one's glass went (see sol_canvas_frost_rounded): 1 blurred. For tests.
    static private(set) var lastFrost: Int32 = 0

    /// `r`, in a window `width` by `height`; `dims`: the window around it. (Points' sizes are `s` pixels.)
    static func draw(_ r: UIRect, on canvas: Canvas, width: Float, height: Float, scale s: Float, radius: Float = GlassCard.radius, dims: Bool) {
        let c = canvas.raw, dark = TerminalPalette.isDark, card: [Float] = [r.x, r.y, r.width, r.height, radius * s]
        // The glass first: it blurs what's been drawn, which the dimming and the shadow would darken. Where it can't blur,
        // it's the wash's color, solid.
        lastFrost = sol_canvas_frost_rounded(c, r.x, r.y, r.width, r.height, radius * s, 40 * s, tint, covers)
        func around(_ outer: [Float], _ alpha: Float) {
            outer.withUnsafeBufferPointer { o in card.withUnsafeBufferPointer { sol_canvas_fill_around(c, o.baseAddress!, $0.baseAddress!, 0x000000, alpha) } }
        }
        if dims { around([0, 0, width, height, 0], dark ? 0.45 : 0.22) }
        for (grow, alpha) in [(Float(26), Float(0.035)), (19, 0.045), (13, 0.055), (8, 0.065), (4, 0.075)] {
            let g = grow * s
            around([r.x - g, r.y - g + 10 * s, r.width + g * 2, r.height + g * 2, radius * s + g], dims ? alpha : alpha * 0.6)
        }
        sol_canvas_stroke_rounded(c, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, radius * s, TerminalPalette.foreground, dark ? 0.16 : 0.18, 1)
    }

    /// The Mac's wash is the theme's background at 0.55 over the system's own glass, which is a grey (near white in a light
    /// theme) over the blur already. The two as one color, and how much of what's behind it covers.
    static var tint: UInt32 { TerminalPalette.mix(0xFFFFFF, TerminalPalette.background, TerminalPalette.isDark ? 0.055 : 0.3) }
    static let covers: Float = 0.77
}
