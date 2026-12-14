import AppKit

// Git Changes opened on a folder that isn't a repository (~/Projects, say): the repositories inside it, a few folders
// down (GitRepoScan), as cards in two columns (one when the page is narrow): each one's name and branch, where it is,
// how it stands in words ("3 changed · 2 worktrees", "↑2 to push · clean") and its last commit with its subject.
// Clicking one shows its changes on the same page, with a way back to this list.

final class GitReposView: NSView {
    private let scroll = NSScrollView()
    private let list: GitReposListView
    /// Asks for the list again; every 15 seconds while it's showing.
    var onRefresh: (() -> Void)?
    private var timer: Timer?

    var onShowRepo: ((String) -> Void)? {
        get { list.onShowRepo }
        set { list.onShowRepo = newValue }
    }
    var onOpenTab: ((String) -> Void)? {
        get { list.onOpenTab }
        set { list.onOpenTab = newValue }
    }

    init(root: String, shownRoot: String, local: Bool) {
        list = GitReposListView(root: root, shownRoot: shownRoot, local: local)
        super.init(frame: .zero)
        scroll.documentView = list
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { timer?.invalidate() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            if NSApp.isActive { self?.onRefresh?() }
        }
        timer?.tolerance = 3
    }

    func show(_ repos: [GitRepoSummary]) {
        // A repository's worktrees are part of it, not repositories of their own. The latest committed to first.
        list.repos = GitRepoScan.folded(repos).enumerated().sorted { a, b in
            let (ta, tb) = (a.element.lastCommitTime ?? 0, b.element.lastCommitTime ?? 0)
            return ta != tb ? ta > tb : a.offset < b.offset
        }.map(\.element)
        list.fitSize()
    }

    func applyTheme() { list.needsDisplay = true }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        list.fitSize()
    }

    var devRepos: [GitRepoSummary] { list.repos ?? [] }
}

final class GitReposListView: NSView {
    private let root: String
    private let shownRoot: String
    private let local: Bool
    /// nil until the first look.
    var repos: [GitRepoSummary]? {
        didSet {
            guard repos != oldValue else { return }
            hovered = nil
            fitSize()
            needsDisplay = true
        }
    }
    var onShowRepo: ((String) -> Void)?
    var onOpenTab: ((String) -> Void)?
    private var hovered: Int? {
        didSet { if hovered != oldValue { needsDisplay = true } }
    }
    private static let left: CGFloat = 24
    private static let cardHeight: CGFloat = 108
    private static let gap: CGFloat = 10
    private static let titleFont = NSFont.systemFont(ofSize: 16, weight: .bold)
    private static let hintFont = NSFont.systemFont(ofSize: 11.5)

    init(root: String, shownRoot: String, local: Bool) {
        self.root = root
        self.shownRoot = shownRoot
        self.local = local
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var title: String { GitRepoScan.title(shownRoot: shownRoot) }
    private var subtitle: String { GitRepoScan.subtitle(found: repos?.count) }

    /// The subtitle sits beside the title when there's room, under it otherwise.
    private var subtitleBeside: Bool {
        width(title, [.font: Self.titleFont]) + 10 + width(subtitle, [.font: Self.hintFont]) <= bounds.width - Self.left * 2
    }
    private var cardsTop: CGFloat { subtitleBeside ? 58 : 76 }
    /// Two columns when the page is wide enough for both to read.
    private var columns: Int { bounds.width >= 700 ? 2 : 1 }
    private var cardWidth: CGFloat { (bounds.width - Self.left * 2 - Self.gap * CGFloat(columns - 1)) / CGFloat(columns) }
    private var cardRows: Int { ((repos?.count ?? 0) + columns - 1) / columns }
    private var cardsBottom: CGFloat { cardsTop + CGFloat(cardRows) * (Self.cardHeight + Self.gap) }

    func fitSize() {
        let width = enclosingScrollView?.contentSize.width ?? 0
        if width != frame.width { setFrameSize(NSSize(width: width, height: frame.height)) }
        let h = cardsBottom + 50
        let size = NSSize(width: width, height: max(h, enclosingScrollView?.contentSize.height ?? 0))
        if size != frame.size { setFrameSize(size) }
    }

    private func cardRect(_ i: Int) -> NSRect {
        let col = i % columns, row = i / columns
        return NSRect(x: Self.left + CGFloat(col) * (cardWidth + Self.gap), y: cardsTop + CGFloat(row) * (Self.cardHeight + Self.gap),
                      width: cardWidth, height: Self.cardHeight)
    }

    private func row(at e: NSEvent) -> Int? {
        let p = convert(e.locationInWindow, from: nil)
        guard let repos else { return nil }
        return repos.indices.first { cardRect($0).contains(p) }
    }

    /// On a hovered card: a new tab in that repository.
    private func tabButton(_ i: Int) -> NSRect {
        let r = cardRect(i)
        return NSRect(x: r.maxX - 34, y: r.maxY - 32, width: 24, height: 24)
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with e: NSEvent) { hovered = row(at: e) }
    override func mouseExited(with e: NSEvent) { hovered = nil }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(superview?.superview?.superview)
        guard let i = row(at: e), let r = repos?[i] else { return }
        if tabButton(i).contains(convert(e.locationInWindow, from: nil)) { return onOpenTab?(r.path) ?? () }
        onShowRepo?(r.path)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let i = row(at: event), let r = repos?[i] else { return nil }
        let menu = NSMenu()
        menu.addItem(ActionMenuItem("Show Its Changes") { [weak self] in self?.onShowRepo?(r.path) })
        menu.addItem(ActionMenuItem("Open in a New Tab") { [weak self] in self?.onOpenTab?(r.path) })
        if local {
            menu.addItem(ActionMenuItem("Show in Finder") {
                if Headless.active { return FileHandle.standardError.write("headless: reveal \(r.path)\n".data(using: .utf8)!) }
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: r.path)])
            })
        }
        menu.addItem(ActionMenuItem("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(r.path, forType: .string)
        })
        ThemedDropdown.show(menu, at: convert(event.locationInWindow, from: nil), in: self)
        return nil
    }

    // MARK: Drawing

    private func width(_ s: String, _ attrs: [NSAttributedString.Key: Any]) -> CGFloat { ceil((s as NSString).size(withAttributes: attrs).width) }

    private func symbol(_ name: String, _ color: NSColor, _ size: CGFloat) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .semibold).applying(.init(paletteColors: [color])))
    }

    private func truncating(_ mode: NSLineBreakMode) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = mode
        return p
    }

    override func draw(_ dirtyRect: NSRect) {
        let th = Config.shared.theme
        let right = bounds.width - Self.left
        // "~/Projects isn't a repository", then what was found in it.
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: Self.titleFont, .foregroundColor: th.foreground, .paragraphStyle: truncating(.byTruncatingHead)]
        let tw = min(width(title, titleAttrs), right - Self.left)
        (title as NSString).draw(in: NSRect(x: Self.left, y: 18, width: tw, height: 22), withAttributes: titleAttrs)
        let dim: [NSAttributedString.Key: Any] = [.font: Self.hintFont, .foregroundColor: th.dimText, .paragraphStyle: truncating(.byTruncatingTail)]
        if subtitleBeside {
            (subtitle as NSString).draw(in: NSRect(x: Self.left + tw + 10, y: 22.5, width: right - Self.left - tw - 10, height: 16), withAttributes: dim)
        } else {
            (subtitle as NSString).draw(in: NSRect(x: Self.left, y: 46, width: right - Self.left, height: 16), withAttributes: dim)
        }
        for (i, r) in (repos ?? []).enumerated() where cardRect(i).intersects(dirtyRect) { drawCard(i, r, th) }
        if let repos, !repos.isEmpty {
            let hint = "Click one to show its changes here. The page then has a ‹ back to \(shownRoot), and its name in the header becomes a switcher between these repositories."
            let p = NSMutableParagraphStyle()
            p.lineBreakMode = .byWordWrapping
            (hint as NSString).draw(with: NSRect(x: Self.left, y: cardsBottom + 4, width: right - Self.left, height: 40), options: [.usesLineFragmentOrigin],
                                    attributes: [.font: Self.hintFont, .foregroundColor: th.dimText, .paragraphStyle: p])
        }
    }

    /// A repository's card: its name with its branch in gold on the right; where it is; how it stands, in words; its
    /// last commit and subject.
    private func drawCard(_ i: Int, _ r: GitRepoSummary, _ th: Theme) {
        let rect = cardRect(i)
        let hover = hovered == i
        let path = NSBezierPath(roundedRect: pixelAligned(rect).insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        (th.isDark ? NSColor.black.withAlphaComponent(hover ? 0.3 : 0.22) : th.foreground.withAlphaComponent(hover ? 0.07 : 0.04)).setFill()
        path.fill()
        (hover ? th.accent.withAlphaComponent(0.6) : th.foreground.withAlphaComponent(0.1)).setStroke()
        path.lineWidth = 1
        path.stroke()
        let x = rect.minX + 14, inner = rect.width - 28
        // The branch on the right, then the name in what's left.
        let gold = GitPalette.gold(th)
        let mono: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: gold,
                                                   .paragraphStyle: truncating(.byTruncatingMiddle)]
        let bw = min(width(r.branch, mono), inner * 0.45)
        let bx = rect.maxX - 14 - bw
        (r.branch as NSString).draw(in: NSRect(x: bx, y: rect.minY + 14, width: bw, height: 16), withAttributes: mono)
        if let img = symbol(r.detached ? "circle.dotted" : "arrow.triangle.branch", GitPalette.branchMark(th), 11) {
            img.draw(in: NSRect(x: bx - 6 - img.size.width, y: rect.minY + 21 - img.size.height / 2, width: img.size.width, height: img.size.height))
        }
        let nameAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .bold), .foregroundColor: th.foreground,
                                                        .paragraphStyle: truncating(.byTruncatingMiddle)]
        (r.name as NSString).draw(in: NSRect(x: x, y: rect.minY + 12, width: max(30, bx - 26 - x), height: 19), withAttributes: nameAttrs)
        // Where it is.
        let rel = r.relativePath(from: root)
        let place = shownRoot.hasSuffix("/") ? shownRoot + rel : shownRoot + "/" + rel
        (place as NSString).draw(in: NSRect(x: x, y: rect.minY + 37, width: inner, height: 16),
                                 withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular), .foregroundColor: th.dimText,
                                                  .paragraphStyle: truncating(.byTruncatingHead)])
        // How it stands, in words.
        let state = NSMutableAttributedString()
        let font = NSFont.systemFont(ofSize: 12.5)
        for (k, part) in r.stateWords.enumerated() {
            if k > 0 { state.append(NSAttributedString(string: " · ", attributes: [.font: font, .foregroundColor: th.dimText])) }
            let color: NSColor
            switch part.part {
            case .changed: color = gold
            case .ahead: color = GitPalette.ahead(th)
            case .behind: color = GitPalette.behind(th)
            case .worktrees, .clean, .detached: color = th.dimText
            }
            state.append(NSAttributedString(string: part.text, attributes: [.font: font, .foregroundColor: color]))
        }
        state.addAttribute(.paragraphStyle, value: truncating(.byTruncatingTail), range: NSRange(location: 0, length: state.length))
        state.draw(in: NSRect(x: x, y: rect.minY + 59, width: inner, height: 17))
        // Its last commit.
        var rx = rect.maxX - 14
        if hover, let img = symbol("terminal", th.accent, 11) {
            let b = tabButton(i)
            th.foreground.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: b, xRadius: 6, yRadius: 6).fill()
            img.draw(in: NSRect(x: b.midX - img.size.width / 2, y: b.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
            rx = b.minX - 6
        }
        if let line = r.lastCommitLine {
            (line as NSString).draw(in: NSRect(x: x, y: rect.minY + 82, width: rx - x, height: 16),
                                    withAttributes: [.font: Self.hintFont, .foregroundColor: th.dimText, .paragraphStyle: truncating(.byTruncatingTail)])
        }
    }
}
