import AppKit

/// New Worktree's question, in Solanum's own colors as ThemedAlertView's messages are: the window dims and a card asks
/// for a branch (an existing one, or a new one from the current commit), saying where the worktree goes. Return adds
/// it; Escape, Cancel or a click outside the card lets it go. It lives inside the window, so it never takes over another
/// one or the app.
final class GitWorktreeSheet: NSView, NSTextFieldDelegate {
    private static let cardWidth: CGFloat = 380
    private let titleLabel: NSTextField
    private let textLabel: NSTextField
    let field = NSTextField()
    private let cancel = BarButton("Cancel", filled: false)
    private let add = BarButton("Add Worktree", filled: true)
    private var card = NSRect.zero
    private var onAdd: ((String) -> Void)?
    private weak var previousResponder: NSResponder?
    private let pad: CGFloat = 22

    /// Shows it over `window`; `onAdd` gets the branch typed (not empty).
    @discardableResult
    static func show(in window: NSWindow, title: String, text: String, onAdd: @escaping (String) -> Void) -> GitWorktreeSheet? {
        guard let content = window.contentView else { return nil }
        content.subviews.compactMap { $0 as? GitWorktreeSheet }.forEach { $0.close() }
        let v = GitWorktreeSheet(title: title, text: text)
        v.onAdd = onAdd
        v.frame = content.bounds
        v.autoresizingMask = [.width, .height]
        content.addSubview(v, positioned: .above, relativeTo: nil)
        v.previousResponder = window.firstResponder
        window.makeFirstResponder(v.field)
        return v
    }

    private init(title: String, text: String) {
        let th = Config.shared.theme
        titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = th.foreground
        textLabel = NSTextField(wrappingLabelWithString: text)
        textLabel.font = .systemFont(ofSize: 12.5)
        textLabel.textColor = th.dimText
        super.init(frame: .zero)
        wantsLayer = true
        field.placeholderString = "Branch, e.g. fix-login"
        field.font = .systemFont(ofSize: 13)
        field.textColor = th.foreground
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = self
        field.cell?.isScrollable = true
        field.placeholderAttributedString = NSAttributedString(string: "Branch, e.g. fix-login",
                                                               attributes: [.foregroundColor: th.dimText, .font: NSFont.systemFont(ofSize: 13)])
        [titleLabel, textLabel, field, cancel, add].forEach(addSubview)
        cancel.onPress = { [weak self] in self?.close() }
        add.onPress = { [weak self] in self?.submit() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let w = Self.cardWidth, inner = w - pad * 2
        let textH = ceil(textLabel.sizeThatFits(NSSize(width: inner, height: .greatestFiniteMagnitude)).height)
        let h = pad + 20 + 8 + textH + 14 + 34 + 18 + 30 + pad
        card = NSRect(x: round((bounds.width - w) / 2), y: round((bounds.height - h) / 2), width: w, height: h)
        var y = card.minY + pad
        titleLabel.frame = NSRect(x: card.minX + pad, y: y, width: inner, height: 20)
        y += 28
        textLabel.frame = NSRect(x: card.minX + pad, y: y, width: inner, height: textH)
        y += textH + 14
        field.frame = NSRect(x: card.minX + pad + 10, y: y + 8, width: inner - 20, height: 18)
        y += 34 + 18
        let aw = add.preferredWidth, cw = cancel.preferredWidth
        add.frame = NSRect(x: card.maxX - pad - aw, y: y, width: aw, height: 30)
        cancel.frame = NSRect(x: add.frame.minX - 8 - cw, y: y, width: cw, height: 30)
    }

    override func draw(_ dirtyRect: NSRect) {
        let th = Config.shared.theme
        NSColor.black.withAlphaComponent(th.isDark ? 0.4 : 0.22).setFill()
        bounds.fill()
        let path = NSBezierPath(roundedRect: card.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.shadowBlurRadius = 24
        shadow.shadowOffset = NSSize(width: 0, height: -6)
        shadow.set()
        th.background.mix(th.isDark ? .white : .black, th.isDark ? 0.06 : 0.02).withAlphaComponent(1).setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        th.border.setStroke()
        path.stroke()
        // The field's box: dark and outlined, the outline in the accent while it's being typed in.
        let box = NSRect(x: card.minX + pad, y: field.frame.minY - 8, width: card.width - pad * 2, height: 34)
        let bp = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        (th.isDark ? NSColor.black.withAlphaComponent(0.28) : th.foreground.withAlphaComponent(0.04)).setFill()
        bp.fill()
        (window?.firstResponder === field.currentEditor() ? th.accent.withAlphaComponent(0.7) : th.foreground.withAlphaComponent(0.14)).setStroke()
        bp.stroke()
    }

    private func submit() {
        let branch = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !branch.isEmpty else { return NSSound.beep() }
        let done = onAdd
        close()
        done?(branch)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(insertNewline(_:)) { submit(); return true }
        if selector == #selector(cancelOperation(_:)) { close(); return true }
        return false
    }

    func controlTextDidBeginEditing(_ obj: Notification) { needsDisplay = true }

    // Clicks outside the card let it go; nothing reaches the window underneath.
    override func mouseDown(with event: NSEvent) {
        if !card.contains(convert(event.locationInWindow, from: nil)) { close() }
    }
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
    override func cancelOperation(_ sender: Any?) { close() }

    func close() {
        guard superview != nil else { return }
        onAdd = nil
        if let w = window {
            let back = (previousResponder as? NSView).flatMap { $0.window === w ? $0 : nil }
            w.makeFirstResponder(back)
        }
        removeFromSuperview()
    }

    /// Dev aid (DevTools worktree-sheet:<branch>): typed and added.
    func devAdd(_ branch: String) {
        field.stringValue = branch
        submit()
    }
}
