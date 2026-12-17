import AppKit

// The card of a form over the window (New project, New worker, Clean up, a new worktree, a site, an alert): the dimmed
// window behind it, its shadow, and the theme's background as Settings has it, so they all look the same.

enum SheetCard {
    static let radius: CGFloat = 14

    /// The theme's background in `path`: its color, or from one to the other when it has two (as SettingsRootView draws it).
    static func paint(_ path: NSBezierPath, _ th: Theme) {
        if let b2 = th.background2 {
            NSGradient(starting: th.background.withAlphaComponent(1), ending: b2.withAlphaComponent(1))?.draw(in: path, angle: 90)
        } else {
            th.background.withAlphaComponent(1).setFill()
            path.fill()
        }
    }

    /// The window dimmed over `bounds`, and the card on it.
    static func draw(_ card: NSRect, over bounds: NSRect, radius: CGFloat = SheetCard.radius) {
        let th = Config.shared.theme
        NSColor.black.withAlphaComponent(th.isDark ? 0.45 : 0.22).setFill()
        bounds.fill()
        let path = NSBezierPath(roundedRect: card.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.shadowBlurRadius = 30
        shadow.shadowOffset = NSSize(width: 0, height: -10)
        shadow.set()
        th.background.withAlphaComponent(1).setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        if th.background2 != nil { paint(path, th) }
        // Its edge shows on a window of the same color.
        th.foreground.withAlphaComponent(th.isDark ? 0.16 : 0.18).setStroke()
        path.stroke()
    }
}
