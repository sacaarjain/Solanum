import AppKit

// Git Changes opened on a folder that isn't a repository (~/Projects, say): the repositories inside it, a few folders
// down (GitRepoScan), each with its branch, how it stands against its upstream, its changes and its last commit.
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
        // A repository's worktrees are part of it, not repositories of their own.
        list.repos = GitRepoScan.folded(repos)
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
    private static let top: CGFloat = 92
    private static let rowHeight: CGFloat = 34

    init(root: String, shownRoot: String, local: Bool) {
        self.root = root
        self.shownRoot = shownRoot
        self.local = local
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func fitSize() {
        let width = enclosingScrollView?.contentSize.width ?? 0
        let h = Self.top + CGFloat(max(1, repos?.count ?? 0)) * Self.rowHeight + 40
        let size = NSSize(width: width, height: max(h, enclosingScrollView?.contentSize.height ?? 0))
        if size != frame.size { setFrameSize(size) }
    }

    private func rowRect(_ i: Int) -> NSRect {
        NSRect(x: 12, y: Self.top + CGFloat(i) * Self.rowHeight, width: bounds.width - 24, height: Self.rowHeight - 2)
    }

    private func row(at e: NSEvent) -> Int? {
        let p = convert(e.locationInWindow, from: nil)
        guard let repos, p.y >= Self.top else { return nil }
        let i = Int((p.y - Self.top) / Self.rowHeight)
        return i < repos.count && rowRect(i).contains(p) ? i : nil
    }

    private func tabButton(_ i: Int) -> NSRect {
        let r = rowRect(i)
        return NSRect(x: r.maxX - 30, y: r.midY - 11, width: 22, height: 22)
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
        // The folder, and what was found in it.
        if let img = symbol("folder", th.accent, 15) {
            img.draw(in: NSRect(x: Self.left, y: 20 + (22 - img.size.height) / 2, width: img.size.width, height: img.size.height))
        }
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: th.foreground,
                                                         .paragraphStyle: truncating(.byTruncatingHead)]
        (shownRoot as NSString).draw(in: NSRect(x: Self.left + 26, y: 20, width: right - Self.left - 26, height: 22), withAttributes: titleAttrs)
        let n = repos?.count ?? 0
        let found: String
        if repos == nil {
            found = "Looking for repositories inside…"
        } else if n == 0 {
            found = "Not a repository, and there are none inside it, up to \(GitRepoScan.depth) folders down."
        } else {
            let more = n > GitRepoScan.limit ? "the first \(GitRepoScan.limit) " : "\(n) "
            found = "Not a repository · \(more)repositor\(n == 1 ? "y" : "ies") inside, up to \(GitRepoScan.depth) folders down"
        }
        let dim: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: th.dimText, .paragraphStyle: truncating(.byTruncatingTail)]
        (found as NSString).draw(in: NSRect(x: Self.left, y: 50, width: right - Self.left, height: 16), withAttributes: dim)
        th.border.setFill()
        NSRect(x: Self.left, y: Self.top - 12, width: right - Self.left, height: 1).fill()
        for (i, r) in (repos ?? []).enumerated() where rowRect(i).intersects(dirtyRect) { drawRow(i, r, th) }
    }

    /// The repository's place under the folder (its own name bold) and its branch on the left; against its upstream,
    /// its changes and its last commit on the right.
    private func drawRow(_ i: Int, _ r: GitRepoSummary, _ th: Theme) {
        let rect = rowRect(i)
        let hover = hovered == i
        if hover {
            th.foreground.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        }
        let textY = rect.minY + 8
        var x = Self.left + 4
        if let img = symbol(r.linked ? "arrow.triangle.branch" : "shippingbox", th.dimText, 11) {
            img.draw(in: NSRect(x: x + (16 - img.size.width) / 2, y: rect.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
        }
        x += 26
        var rx = rect.maxX - 12
        if hover, let img = symbol("terminal", th.accent, 11) {
            let b = tabButton(i)
            th.foreground.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: b, xRadius: 5, yRadius: 5).fill()
            img.draw(in: NSRect(x: b.midX - img.size.width / 2, y: b.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
            rx = b.minX - 8
        }
        let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: th.dimText]
        func putRight(_ s: String, _ attrs: [NSAttributedString.Key: Any]) {
            rx -= width(s, attrs)
            (s as NSString).draw(at: NSPoint(x: rx, y: textY + 1), withAttributes: attrs)
            rx -= 12
        }
        if let age = r.lastCommit { putRight(age, small) }
        if let c = r.changes {
            if c == 0 {
                putRight("clean", small)
            } else {
                putRight("\(c) changed", [.font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium), .foregroundColor: GitTreeStatus.badge("M").color])
            }
        }
        let pillFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        var pills: [(String, NSColor)] = []
        if let a = r.ahead, a > 0 { pills.append(("↑ \(a)", th.accent)) }
        if let b = r.behind, b > 0 { pills.append(("↓ \(b)", GitTreeStatus.badge("M").color)) }
        for (s, c) in pills.reversed() {
            let pw = width(s, [.font: pillFont]) + 14
            rx -= pw
            c.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: NSRect(x: rx, y: rect.midY - 9, width: pw, height: 18), xRadius: 9, yRadius: 9).fill()
            (s as NSString).draw(at: NSPoint(x: rx + 7, y: rect.midY - 7), withAttributes: [.font: pillFont, .foregroundColor: c])
            rx -= 6
        }
        if r.ahead == nil, !r.detached { putRight("no upstream", small) }
        if r.worktrees > 0 { putRight("\(r.worktrees) worktree\(r.worktrees == 1 ? "" : "s")", small) }
        let limit = rx - 4
        // "Archive/old/" dim, then "legacy-api" bold.
        let rel = r.relativePath(from: root)
        let parent = rel.contains("/") ? String(rel[...rel.lastIndex(of: "/")!]) : ""
        let parentAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: th.dimText, .paragraphStyle: truncating(.byTruncatingHead)]
        if !parent.isEmpty {
            let pw = min(width(parent, parentAttrs), max(0, (limit - x) * 0.4))
            (parent as NSString).draw(in: NSRect(x: x, y: textY, width: pw, height: 17), withAttributes: parentAttrs)
            x += pw
        }
        let nameAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12.5, weight: .semibold), .foregroundColor: th.foreground,
                                                        .paragraphStyle: truncating(.byTruncatingMiddle)]
        let nw = min(width(r.name, nameAttrs), max(30, limit - x))
        (r.name as NSString).draw(in: NSRect(x: x, y: textY, width: nw, height: 17), withAttributes: nameAttrs)
        x += nw + 8
        if limit - x > 30 {
            let mono: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: th.dimText,
                                                       .paragraphStyle: truncating(.byTruncatingMiddle)]
            let b = r.branch
            (b as NSString).draw(in: NSRect(x: x, y: textY + 1.5, width: min(width(b, mono), limit - x), height: 16), withAttributes: mono)
        }
    }
}
