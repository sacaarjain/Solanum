import AppKit

// The card of a form over the window (New project, New worker, Clean up, a new worktree, a site, an alert): the window
// dimmed around it, its shadow, and frosted glass as the command palette has it, so they all look the same.

enum SheetCard {
    static let radius: CGFloat = 14

    /// The window dimmed over `bounds`, around the card, and the card's shadow and edge. The card itself is a SheetGlass
    /// under the view that draws this: nothing's drawn over it, so what's behind shows through.
    static func draw(_ card: NSRect, over bounds: NSRect, radius: CGFloat = SheetCard.radius) {
        let th = Config.shared.theme
        let path = NSBezierPath(roundedRect: card.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        let around = NSBezierPath(rect: bounds)
        around.append(path)
        around.windingRule = .evenOdd
        around.addClip()
        NSColor.black.withAlphaComponent(th.isDark ? 0.45 : 0.22).setFill()
        bounds.fill()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.shadowBlurRadius = 30
        shadow.shadowOffset = NSSize(width: 0, height: -10)
        shadow.set()
        th.background.withAlphaComponent(1).setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        // Its edge shows on a window of the same color.
        th.foreground.withAlphaComponent(th.isDark ? 0.16 : 0.18).setStroke()
        path.stroke()
    }
}

/// A card's background: what's behind it blurred, under a wash of the theme's background, as the command palette's is.
/// It goes right under the view that draws the card (a view's own drawing is under its subviews).
final class SheetGlass: NSView {
    private let blur = NSVisualEffectView()
    private let wash = NSView()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        blur.material = .popover
        blur.blendingMode = .withinWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = SheetCard.radius
        blur.layer?.masksToBounds = true
        wash.wantsLayer = true
        for v in [blur, wash] { v.autoresizingMask = [.width, .height] }
        blur.addSubview(wash)
        addSubview(blur)
        applyTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(applyTheme), name: .solanumConfigChanged, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    @objc private func applyTheme() {
        let th = Config.shared.theme
        blur.appearance = NSAppearance(named: th.isDark ? .darkAqua : .aqua)
        wash.layer?.backgroundColor = th.background.withAlphaComponent(0.55).cgColor
    }

    /// Under `view`, which draws its card itself.
    func go(under view: NSView) { view.superview?.addSubview(self, positioned: .below, relativeTo: view) }

    /// Where the card is, in `view`.
    func cover(_ card: NSRect, of view: NSView) {
        guard let s = superview else { return }
        let f = s.convert(card, from: view)
        guard f != frame else { return }
        frame = f
        blur.frame = bounds
        wash.frame = blur.bounds
    }
}
