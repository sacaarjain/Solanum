import AppKit

// The agents and files-changed pills as a thin strip down the window's right edge (Settings › Pills go › Edge strip),
// as deep as the status bar along the bottom, instead of covering the terminals' top right: a dot for each agent running in Solanum (in
// its state's color, ringed when it has news, half orange while what it left running runs), and under a rule, a bar
// for what the focused pane's latest prompt changed (green and red in proportion to the lines added and removed) with
// how many files and, sideways under it, the lines added and removed. Clicking the dots opens the agents' list, as the
// pill did, and clicking the bar opens the files-changed panel, each just left of the strip. News (an agent finishing
// in another tab) shows as the pill said it, one line beside that agent's dot, for a few seconds.
// At the bottom, under a line, the icons of the extensions pinned to the strip and the sites saved as extension shortcuts
// (Web Pages), each opening its page in a new tab beside the active one (⌘-click: in the active tab), with a right-click
// menu; under them all, the Extensions button, listing every installed extension in a popover beside the strip.
// Everything above that line scrolls when it's taller than the room.

final class EdgeStripView: PageCanvas {
    /// The strip's own width, the status bar's height, so the cards end as far from the window's right edge as from its
    /// bottom (it also takes the gap at the terminals' right, as the status bar has the gap over it).
    static let width: CGFloat = StatusBarView.height
    private static let dot: CGFloat = 8
    private static let step: CGFloat = 17
    private static let countFont = NSFont.systemFont(ofSize: 10.5, weight: .bold)
    /// The marks over the dots and the files' bar: their size, the square they're in, and the room down to what's under.
    private static let markSize: CGFloat = 13, markBox: CGFloat = 18, markStep: CGFloat = 25

    private let card = FrostedCard()
    private let summary = EdgeSummaryCanvas()
    /// News (an agent finishing, or asking something, in another tab): the pill's one line each, stacked at the top right
    /// of the focused terminal, under its header, each for a few seconds.
    private struct Notice {
        weak var pane: TerminalView?
        let note: AgentsRunning.Note
        let card: FrostedCard
        let line: EdgeNoticeLine
        let until: Date
    }
    private var notices: [Notice] = []
    private var hideSoon: DispatchWorkItem?

    override init(frame: NSRect) {
        super.init(frame: frame)
        usesCursorRects = true
        card.isHidden = true
        card.body.addSubview(summary)
        // An extension installed or taken out, or a site pinned or its favicon fetched: its icon comes, goes or changes
        // at the bottom.
        observers = [.solanumExtensionsChanged, .solanumWebSitesChanged, .solanumWebShortcutIconChanged].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in self?.needsDisplay = true }
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    private var observers: [NSObjectProtocol] = []

    private var windowController: TerminalWindowController? { window?.windowController as? TerminalWindowController }
    /// The pane whose files-changed bar shows: the window's focused terminal.
    private var pane: TerminalView? { windowController?.activeTab?.focusedPane }
    private var entries: [AgentsRunning.Entry] { Config.shared.showAgentsPill ? AgentsRunning.shared.entries : [] }
    /// The dots: every agent, each worker on its own, a project's (or group's) together, in tab order across the windows:
    /// going to another tab doesn't move them, only the bar at their left.
    private var dots: [AgentsRunning.Entry] { Config.shared.showAgentsPill ? AgentsRunning.shared.inTabOrder : [] }
    /// The focused pane's changes, when it has some to show.
    private var changes: PromptChangesController? {
        guard Config.shared.showFilesChangedPill, let pc = pane?.promptChanges, pc.active, !pc.tracker.files.isEmpty else { return nil }
        return pc
    }

    /// What the files' bar adds up: how many files and lines changed, and what a click on it opens.
    private struct Tally {
        let files: Int
        let added: Int
        let removed: Int
        /// The project's workers' work, not the pane's latest prompt.
        let project: Bool
        let open: () -> Void
    }

    /// The bar's: on a project's Lead, its workers' work not yet merged, added up as the Lead's pill counts it (each
    /// one's diff once read, else its branch against where it started, uncommitted work too, or a shared folder's
    /// worker's own files, as the rail counts them), a click opening the Lead's panel on it; else (or with none) what the
    /// focused pane's latest prompt changed, a click opening its panel.
    private var tally: Tally? {
        guard Config.shared.showFilesChangedPill, let pane else { return nil }
        if let p = pane.tab?.group?.project, p.leadPane == pane.paneID {
            if let t = ProjectReview.review(for: pane.paneID).tally {
                return Tally(files: t.files, added: t.added, removed: t.removed, project: true) { [weak self, weak pane] in
                    self?.hideSummary()
                    guard let pane else { return }
                    NotificationCenter.default.post(name: Notification.Name("solanumReviewProject"), object: pane)
                }
            }
        }
        guard let pc = changes else { return nil }
        let files = pc.tracker.files
        return Tally(files: files.count, added: files.map(\.added).reduce(0, +), removed: files.map(\.removed).reduce(0, +), project: false) { [weak self, weak pc] in
            self?.hideSummary()
            pc?.expand()
        }
    }

    /// What it shows changed (agents, news, the focused pane's changes): redraw, and the card with it.
    func refresh() {
        guard !isHidden else { return hideSummary() }
        needsDisplay = true
        if !card.isHidden { placeSummary() }
        showNote()
    }

    override func tip(for id: String) -> String? {
        if let t = tiles.first(where: { $0.id == id }) { return "\(t.name), ⌘-click to open here" }
        if id == Self.extensionsButton { return "Extensions" }
        guard id == "fold" else { return nil }
        return Self.allOpen ? "Fold each project into one" : "Show each project's Lead and workers"
    }

    // MARK: The agents

    /// One agent's dot on the strip, or a folded project's, standing for its Lead and workers.
    private struct Spot {
        let entry: AgentsRunning.Entry
        /// The panes it stands for: the bar at the left marks it when the window's focused pane is one of them.
        let panes: [ObjectIdentifier]
        /// How many agents it stands for (a folded project's Lead and workers).
        let count: Int
    }

    /// A run of spots sharing a project (or group), with the line in its chip's color beside them; a project's folds into
    /// its Lead's dot unless the handle under all the dots has opened them out.
    private struct Run {
        let group: TabGroup?
        let spots: [Spot]
        let fold: (key: String, open: Bool)?
    }


    private func runs(_ list: [AgentsRunning.Entry]) -> [Run] {
        AgentsPill.runs(list).map { run in
            let one = { (e: AgentsRunning.Entry) in Spot(entry: e, panes: e.pane.map { [ObjectIdentifier($0)] } ?? [], count: 1) }
            // A project with workers: one spot, its Lead's in the project's state, unless opened out.
            let folded = AgentsRunning.foldProjects(run.entries)
            guard let p = run.group?.project, folded.count < run.entries.count else {
                return Run(group: run.group, spots: run.entries.map(one), fold: nil)
            }
            let open = Self.allOpen || Self.folding.map { !$0.opening } == true
            guard !open else { return Run(group: run.group, spots: run.entries.map(one), fold: (p.leadPane, true)) }
            let kept = Set(folded.compactMap { $0.pane.map(ObjectIdentifier.init) })
            let under = run.entries.compactMap { $0.pane.map(ObjectIdentifier.init) }.filter { !kept.contains($0) }
            let spots = folded.map { e -> Spot in
                guard e.pane?.paneID == p.leadPane, let lead = e.pane else { return one(e) }
                return Spot(entry: e, panes: [ObjectIdentifier(lead)] + under, count: 1 + under.count)
            }
            return Run(group: run.group, spots: spots, fold: (p.leadPane, false))
        }
    }

    /// The room between two dots, and the extra between runs.
    private static let spotGap: CGFloat = step - dot
    private static let runGap: CGFloat = 5
    /// The arrow under a project's dots: its room (with the gap over it).
    private static let arrowH: CGFloat = 11

    /// Where the bar marking this tab's agent is (its top), and where it's gliding from.
    private var barAt: CGFloat?
    private var barMove: (from: CGFloat, start: Date)?
    private var barTimer: Timer?
    private static let barTime: TimeInterval = 0.2

    /// The bar's top now: on its spot, or on its way there.
    private var barNow: CGFloat? {
        guard let to = barAt else { return nil }
        guard let m = barMove else { return to }
        let t = min(1, Date().timeIntervalSince(m.start) / Self.barTime)
        if t >= 1 { return to }
        let eased = 1 - pow(1 - t, 3)
        return m.from + (to - m.from) * CGFloat(eased)
    }

    /// The bar goes to `y` (nil: no spot here is this tab's), gliding there from where it was, unless Reduce Motion is on.
    private func moveBar(to y: CGFloat?) {
        guard y != barAt else { return }
        let from = barNow
        barAt = y
        guard let from, y != nil, window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            barMove = nil
            return
        }
        barMove = (from, Date())
        guard barTimer == nil else { return }
        barTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self, let m = self.barMove else { return timer.invalidate() }
            self.needsDisplay = true
            if Date().timeIntervalSince(m.start) >= Self.barTime {
                self.barMove = nil
                self.barTimer = nil
                timer.invalidate()
            }
        }
    }

    /// The projects opening out or folding, all together: their workers' dots slide down from their Leads' (or back up).
    private static var folding: (opening: Bool, start: Date)?
    /// Every project opened out (the handle under the dots, or the pill's arrow), for as long as Solanum runs.
    static var allOpen = false
    private static let foldTime: TimeInterval = 0.24
    private var foldTimer: Timer?

    /// How far open the projects are drawn (1 open, 0 folded), easing while they move.
    /// The projects opening out or folding right now (the pill's arrow morphs along).
    static var isFolding: Bool { folding.map { Date().timeIntervalSince($0.start) < foldTime } ?? false }

    static func openness() -> CGFloat {
        guard let f = folding else { return allOpen ? 1 : 0 }
        let t = min(1, Date().timeIntervalSince(f.start) / foldTime)
        let eased = CGFloat(1 - pow(1 - t, 3))
        return f.opening ? eased : 1 - eased
    }

    /// Opens every project out or folds them all, the dots sliding (at once with Reduce Motion), on every window's strip.
    func toggleFold() {
        let opening = !Self.allOpen
        Self.allOpen = opening
        let strips = ((NSApp.delegate as? AppDelegate)?.windows ?? []).map(\.rootView.edgeStrip)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            Self.folding = nil
            strips.forEach { $0.needsDisplay = true }
            return
        }
        Self.folding = (opening, Date())
        foldTimer?.invalidate()
        foldTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] timer in
            strips.forEach { $0.needsDisplay = true }
            guard let f = Self.folding, Date().timeIntervalSince(f.start) < Self.foldTime else {
                Self.folding = nil
                strips.forEach { $0.needsDisplay = true }
                self?.foldTimer = nil
                return timer.invalidate()
            }
        }
    }

    // MARK: The extensions and the scrolling

    /// An extension's icon, the square it's lit in when pointed at, and the room between two.
    private static let extIcon: CGFloat = 18
    private static let extCell: CGFloat = 24
    private static let extGap: CGFloat = 4
    /// How far the scrolling part has scrolled down, and how tall it was when last drawn.
    private var scroll: CGFloat = 0
    private var contentH: CGFloat = 0
    /// The scrolling part's room: from the strip's top to just above the extensions' line (all of it with none).
    private var room: NSRect = .zero
    /// When it was last scrolled: the thin bar at the right shows for a moment after, then fades.
    private var lastScroll: Date?
    private var scrollBarTimer: Timer?
    private static let scrollBarShown: TimeInterval = 0.8, scrollBarFade: TimeInterval = 0.3
    /// How far the agents run into the edge they're cut off at, fading out.
    private static let edgeFade: CGFloat = 12

    /// The installed extensions pinned to the strip, in the catalog's order.
    private var pinned: [SolanumExtension] { Extensions.catalog.filter { Extensions.isPinned($0.id) } }

    /// The Extensions button's spot, under the icons, and its square (which its popover opens beside).
    private static let extensionsButton = "extensions"
    private var extensionsButtonRect: NSRect = .zero

    private typealias Tile = ExtensionTiles.Tile

    /// The pinned extensions first (the first nearest the bottom), then the pinned sites above them, in the sites' order.
    private var tiles: [Tile] { ExtensionTiles.list(theme: th) }

    /// The modifier keys of the click being handled (⌘: open in the active tab).
    private var clickFlags: NSEvent.ModifierFlags = []

    override func mouseUp(with e: NSEvent) {
        clickFlags = e.modifierFlags
        defer { clickFlags = [] }
        super.mouseUp(with: e)
    }

    /// Opens an icon's page: in a new tab beside the active one, in its folder (focused), or `here`, in the active tab.
    private func open(_ id: String, here: Bool) { ExtensionTiles.open(id, in: windowController, here: here) }

    override func rightMouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        guard let h = hits.last(where: { $0.rect.contains(p) }), showMenu(h.id) else { return super.rightMouseDown(with: e) }
    }

    /// An icon's right-click menu, beside it: open in a new tab or here, then Remove Extension Shortcut and Copy Address
    /// for a site, or Unpin from Edge Strip and Show in Extensions for an extension. False when `id` isn't an icon of
    /// the block.
    @discardableResult
    private func showMenu(_ id: String) -> Bool {
        guard let h = hits.last(where: { $0.id == id }), let items = ExtensionTiles.menu(id, in: windowController, unpin: "Unpin from Edge Strip") else { return false }
        ThemedDropdown.show(items, under: self, rect: h.rect, minWidth: 220, searchable: false)
        return true
    }

    /// The Extensions button's popover, beside the strip, level with the button's foot: every installed extension, pinned
    /// or not, and the sites pinned as shortcuts, each with its icon. Typing filters them (↩ opens the first); a click
    /// opens one as its icon on the strip does (⌘-click: here), a right-click pins or unpins it; Browse extensions… at
    /// the foot opens the Extensions page.
    private func showExtensions() {
        guard hits.contains(where: { $0.id == Self.extensionsButton }) else { return }
        // A site unpinned here stays listed until the popover closes, to pin it back.
        let sites = Extensions.isInstalled(WebPagesExtension.id) ? WebShortcuts.pinned.map(\.id) : []
        let theme = th
        let rows = { () -> [DropdownItem] in
            func icon(_ draw: @escaping (NSRect) -> Void) -> NSImage {
                NSImage(size: NSSize(width: 16, height: 16), flipped: true) { r in draw(r); return true }
            }
            let exts = Extensions.catalog.filter { Extensions.isInstalled($0.id) }
            let shown = WebSiteStore.shared.sites.filter { sites.contains($0.id) }
            guard !exts.isEmpty || !shown.isEmpty else { return [.header("No extensions installed")] }
            var out: [DropdownItem] = shown.isEmpty ? [] : [.header("Extensions")]
            for ext in exts {
                let id = "ext.\(ext.id)", pinned = Extensions.isPinned(ext.id)
                var row = DropdownItem.item(ext.name, detail: pinned ? "pinned" : nil) { [weak self] in self?.open(id, here: false) }
                row.commandAction = { [weak self] in self?.open(id, here: true) }
                row.secondaryAction = { Extensions.setPinned(ext.id, !pinned) }
                row.image = icon(ext.drawIcon)
                out.append(row)
            }
            if !shown.isEmpty { out.append(.header("Site shortcuts")) }
            for site in shown {
                let id = "site.\(site.id)"
                var row = DropdownItem.item(site.name, detail: site.pinned ? "pinned" : nil) { [weak self] in self?.open(id, here: false) }
                row.commandAction = { [weak self] in self?.open(id, here: true) }
                row.secondaryAction = { WebShortcuts.setPinned(site.id, !site.pinned) }
                row.image = icon { WebShortcuts.draw(site, in: $0, theme: theme) }
                out.append(row)
            }
            return out
        }
        ThemedDropdown.show(rows(), under: self, rect: extensionsButtonRect, minWidth: 250, placeholder: "Search extensions", leftOf: true,
                            footer: ("Browse extensions…", { [weak self] in Extensions.showMarketplace(in: self?.windowController) }), source: rows)
    }
    private var maxScroll: CGFloat { max(0, contentH - room.height) }

    override func draw(_ dirtyRect: NSRect) {
        // Everything is drawn every pass: what's drawn above the extensions is placed as if unscrolled, and moved up
        // with the scroll, so a part's place on screen isn't where it's drawn.
        super.draw(.infinite)
    }

    override func scrollWheel(with e: NSEvent) {
        guard maxScroll > 0 else { return super.scrollWheel(with: e) }
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * Self.step
        scroll(to: scroll - dy)
        // What's under the pointer now.
        pointerMoved(to: e.locationInWindow)
    }

    /// Scrolls the part above the extensions to `y` (kept within what there is), showing the thin bar for a moment.
    private func scroll(to y: CGFloat) {
        let v = min(max(0, y), maxScroll).rounded()
        lastScroll = Date()
        if scrollBarTimer == nil {
            scrollBarTimer = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] timer in
                guard let self, let last = self.lastScroll else { return timer.invalidate() }
                self.needsDisplay = true
                if Date().timeIntervalSince(last) > Self.scrollBarShown + Self.scrollBarFade {
                    self.lastScroll = nil
                    self.scrollBarTimer = nil
                    timer.invalidate()
                }
            }
        }
        scroll = v
        display()
    }

    /// How strongly the thin bar shows (1 just after a scroll, fading to 0).
    private var scrollBarAlpha: CGFloat {
        guard let last = lastScroll else { return 0 }
        let t = Date().timeIntervalSince(last)
        return t < Self.scrollBarShown ? 1 : CGFloat(max(0, 1 - (t - Self.scrollBarShown) / Self.scrollBarFade))
    }

    /// A spot in the scrolling part: placed where it's drawn, moved up with the scroll and cut at its room's edges.
    private func scrolledHit(_ rect: NSRect, _ id: String, _ action: @escaping () -> Void) {
        let shown = rect.offsetBy(dx: 0, dy: -scroll).intersection(room)
        guard !shown.isEmpty else { return }
        hit(shown, id, action)
    }

    override func render() -> CGFloat {
        let r = bounds
        // The strip's own column, centered in its width (which takes in the gap beside the terminals).
        let cx = r.midX.rounded()
        // At the very bottom, the Extensions button; over it the pinned extensions' icons, the first nearest it, with a
        // line over the topmost: a click on one opens its page above the tab's terminal.
        let exts = tiles
        var roomEnd = r.height
        do {
            var y = r.height - 8 - Self.extCell
            let button = NSRect(x: cx - Self.extCell / 2, y: y, width: Self.extCell, height: Self.extCell)
            let id = Self.extensionsButton
            extensionsButtonRect = button
            if !measuring {
                if hover == id { fill(button.insetBy(dx: -1, dy: -1), th.foreground.withAlphaComponent(isPressed(id) ? 0.2 : 0.12), radius: 5) }
                symbol("puzzlepiece.extension", button, hover == id ? th.accent : th.dimText, size: Self.markSize, weight: .semibold)
            }
            hit(NSRect(x: 0, y: button.minY - Self.extGap / 2, width: r.width, height: button.height + Self.extGap + 4), id) { [weak self] in self?.showExtensions() }
            y -= Self.extCell + Self.extGap
            for ext in exts {
                let cell = NSRect(x: cx - Self.extCell / 2, y: y, width: Self.extCell, height: Self.extCell)
                let id = ext.id
                if !measuring {
                    if hover == id { fill(cell.insetBy(dx: -1, dy: -1), th.foreground.withAlphaComponent(isPressed(id) ? 0.2 : 0.12), radius: 5) }
                    let icon = NSRect(x: cell.midX - Self.extIcon / 2, y: cell.midY - Self.extIcon / 2, width: Self.extIcon, height: Self.extIcon)
                    NSGraphicsContext.saveGraphicsState()
                    ext.draw(icon)
                    NSGraphicsContext.restoreGraphicsState()
                }
                hit(NSRect(x: 0, y: cell.minY - Self.extGap / 2, width: r.width, height: cell.height + Self.extGap), id) { [weak self] in
                    guard let self else { return }
                    self.open(id, here: self.clickFlags.contains(.command))
                }
                y -= Self.extCell + Self.extGap
            }
            let line = y + Self.extCell + Self.extGap - 7
            fill(NSRect(x: cx - 7, y: line, width: 14, height: 1), th.dimText.withAlphaComponent(0.45))
            roomEnd = line - 3
        }
        room = NSRect(x: 0, y: 0, width: r.width, height: max(0, roomEnd))
        scroll = min(max(0, scroll), maxScroll)
        // Everything above them, cut off at the line, scrolled; its edges fading where there's more past them.
        let ctx = measuring ? nil : NSGraphicsContext.current?.cgContext
        if let ctx {
            ctx.saveGState()
            ctx.clip(to: room)
            ctx.beginTransparencyLayer(in: room, auxiliaryInfo: nil)
            ctx.translateBy(x: 0, y: -scroll)
        }
        let end = renderScrolled(r, cx: cx)
        if let ctx {
            ctx.translateBy(x: 0, y: scroll)
            fadeEdges(ctx, top: scroll > 0, bottom: end - scroll > room.height)
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }
        if !measuring {
            contentH = end
            // It got shorter (projects folding, an agent gone): no farther down than there is.
            if scroll > maxScroll { DispatchQueue.main.async { [weak self] in self?.needsDisplay = true } }
            let a = scrollBarAlpha
            if a > 0, maxScroll > 0 {
                let h = max(16, room.height * room.height / contentH)
                let y = (room.height - h) * min(1, scroll / maxScroll)
                fill(NSRect(x: r.maxX - 2.5, y: y + 1, width: 2, height: h - 2), th.dimText.withAlphaComponent(0.7 * a), radius: 1)
            }
        }
        return r.height
    }

    /// Fades the scrolling part out toward its room's top and bottom edges, where more of it is cut off.
    private func fadeEdges(_ ctx: CGContext, top: Bool, bottom: Bool) {
        guard top || bottom,
              let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: [CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 0)] as CFArray,
                                 locations: [0, 1]) else { return }
        ctx.saveGState()
        ctx.setBlendMode(.destinationOut)
        if top {
            ctx.saveGState()
            ctx.clip(to: NSRect(x: room.minX, y: room.minY, width: room.width, height: Self.edgeFade))
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: room.minY), end: CGPoint(x: 0, y: room.minY + Self.edgeFade), options: [])
            ctx.restoreGState()
        }
        if bottom {
            ctx.saveGState()
            ctx.clip(to: NSRect(x: room.minX, y: room.maxY - Self.edgeFade, width: room.width, height: Self.edgeFade))
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: room.maxY), end: CGPoint(x: 0, y: room.maxY - Self.edgeFade), options: [])
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    /// The part that scrolls, drawn as if unscrolled: the agents' mark, their dots, the fold handle and the files' bar;
    /// where it ends.
    private func renderScrolled(_ r: NSRect, cx: CGFloat) -> CGFloat {
        let list = dots
        var y: CGFloat = 8
        // The agents' mark over the dots, whichever agents they are: the sparkles, in the theme's accent.
        if !list.isEmpty {
            if !measuring { symbol("sparkles", NSRect(x: cx - Self.markBox / 2, y: y, width: Self.markBox, height: Self.markBox), th.accent, size: Self.markSize, weight: .semibold) }
            y += Self.markStep
        }
        // Every dot, however many: past the room, the strip scrolls.
        let shownTally = tally
        let here = pane.map(ObjectIdentifier.init)
        var barY: CGFloat?
        var anyFold = false
        for (k, run) in runs(list).enumerated() {
            // Apart while the projects are open; folded, their dots sit evenly, one under another.
            if k > 0 { y += Self.runGap * Self.openness() }
            let top = y
            var end = y
            // Opening out or folding: the spots after the Lead's slide from it (and fade in), or back into it.
            let open = run.fold != nil ? Self.openness() : 1
            for (i, s) in run.spots.enumerated() {
                let at = i == 0 ? y : top + (y - top) * open
                let d = NSRect(x: cx - Self.dot / 2, y: at, width: Self.dot, height: Self.dot)
                if !measuring {
                    if i > 0, open < 1 { NSGraphicsContext.current?.cgContext.setAlpha(open) }
                    drawDot(s.entry, in: d)
                    if i > 0, open < 1 { NSGraphicsContext.current?.cgContext.setAlpha(1) }
                }
                if let here, s.panes.contains(here) { barY = at }
                end = d.maxY
                y = (i == 0 ? d.maxY : top + (y - top) + Self.dot) + Self.spotGap
            }
            if run.fold != nil, run.spots.count > 1 { y = end + Self.spotGap }
            if let g = run.group {
                fill(NSRect(x: cx + Self.dot / 2 + 4, y: top, width: 2, height: end - top), g.color.color.withAlphaComponent(0.9), radius: 1)
            }
            if run.fold != nil { anyFold = true }
        }
        // One handle under all the dots when a project is folded into one: a chevron in the accent, pointing down to open
        // every project out to its Lead and workers, up to fold them back. It morphs as they move: down, flat, then up.
        var handle: NSRect?
        let dotsEnd = y
        if anyFold {
            let a = NSRect(x: cx - 5, y: y - Self.spotGap + 7, width: 10, height: 5)
            if !measuring {
                let flip = 1 - 2 * Self.openness()      // 1 pointing down, 0 flat, -1 pointing up
                let half = a.height / 2 * flip
                let path = NSBezierPath()
                path.move(to: NSPoint(x: a.minX, y: a.midY - half))
                path.line(to: NSPoint(x: a.midX, y: a.midY + half))
                path.line(to: NSPoint(x: a.maxX, y: a.midY - half))
                path.lineWidth = 1.5
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                th.accent.withAlphaComponent(hover == "fold" ? 1 : 0.85).setStroke()
                path.stroke()
            }
            handle = NSRect(x: 0, y: a.minY - 5, width: r.width, height: a.height + 10)
            y = a.maxY + Self.spotGap
        }
        // This tab's agent: a short bar at its left, gliding to another as you go from tab to tab.
        if !measuring {
            moveBar(to: barY)
            if let b = barNow { fill(NSRect(x: cx - Self.dot / 2 - 6, y: b, width: 2, height: Self.dot), th.accent, radius: 1) }
        }
        // The dots, together: a click opens the agents' list (as the pill did), to pick one there; the handle under them
        // folds the projects or opens them out.
        if !list.isEmpty {
            scrolledHit(NSRect(x: 0, y: 0, width: r.width, height: dotsEnd - Self.spotGap / 2), "agents") { [weak self] in self?.openList() }
        }
        if let handle { scrolledHit(handle, "fold") { [weak self] in self?.toggleFold() } }
        if let t = shownTally {
            if !list.isEmpty {
                fill(NSRect(x: cx - 5, y: y + 2, width: 10, height: 1), th.dimText.withAlphaComponent(0.5))
                y += 11
            }
            // The files-changed pill's mark over the bar, as the pill had it.
            if !measuring { symbol("doc.text.magnifyingglass", NSRect(x: cx - Self.markBox / 2, y: y, width: Self.markBox, height: Self.markBox), th.accent, size: Self.markSize, weight: .semibold) }
            y += Self.markStep
            let added = CGFloat(t.added), removed = CGFloat(t.removed)
            let bar = NSRect(x: cx - 2, y: y, width: 4, height: 42)
            if !measuring {
                let total = added + removed
                let greenH = total > 0 ? (bar.height * added / total).rounded() : bar.height
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).addClip()
                fill(NSRect(x: bar.minX, y: bar.minY, width: bar.width, height: greenH), total > 0 ? th.green : th.dimText)
                fill(NSRect(x: bar.minX, y: bar.minY + greenH, width: bar.width, height: bar.height - greenH), th.red)
                NSGraphicsContext.restoreGraphicsState()
            }
            let n = "\(t.files)"
            // Centered by its ink (a "1" sits right of its advance's middle), as the sideways numbers under it are.
            let tw = PageCanvas.textWidth(n, Self.countFont)
            _ = text(n, Self.countFont, th.foreground, x: cx - Self.ink(NSAttributedString(string: n, attributes: [.font: Self.countFont])).midX, y: bar.maxY + 4, width: tw + 2)
            // Under the count, sideways (read top to bottom): the lines added, then removed.
            let plus = NSAttributedString(string: "+\(Int(added))", attributes: [.font: Self.countFont, .foregroundColor: th.green])
            let minus = NSAttributedString(string: " −\(Int(removed))", attributes: [.font: Self.countFont, .foregroundColor: th.red])
            let both = NSMutableAttributedString(attributedString: plus)
            both.append(minus)
            let top = bar.maxY + 22
            if !measuring, let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                // Turned a quarter clockwise, the line's baseline is `ascender` left of where it starts: its ink's
                // middle (across the strip) goes on the strip's center line, a point right, where the count looks centered.
                ctx.translateBy(x: cx + 1 + Self.countFont.ascender - Self.ink(both).midY, y: top)
                ctx.rotate(by: .pi / 2)
                plus.draw(at: .zero)
                minus.draw(at: NSPoint(x: plus.size().width, y: 0))
                ctx.restoreGState()
            }
            let runLength = ceil(plus.size().width + minus.size().width)
            let spot = NSRect(x: 0, y: bar.minY - Self.markStep - 4, width: r.width, height: top + runLength + 4 - (bar.minY - Self.markStep - 4))
            scrolledHit(spot, "files", t.open)
            y = spot.maxY
        }
        return y + 8
    }

    /// The ink of `s` as drawn on one line: x from where it starts, y up from its baseline.
    private static func ink(_ s: NSAttributedString) -> CGRect {
        CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(s), .useGlyphPathBounds)
    }

    private func drawDot(_ e: AgentsRunning.Entry, in d: NSRect) {
        let color = e.color
        e.drawDot(in: d)
        // Unseen news: a ring around it.
        if e.note != nil {
            color.withAlphaComponent(0.45).setStroke()
            let ring = NSBezierPath(ovalIn: d.insetBy(dx: -2.5, dy: -2.5))
            ring.lineWidth = 1.5
            ring.stroke()
        }
    }

    private func openList() {
        hideSummary()
        guard let wc = windowController, let ap = wc.agentsPillIfMade, ap.shown else { return }
        ap.expand()
    }

    // MARK: The card

    /// A panel opened from the strip is up: the card keeps out of its way.
    private var panelOpen: Bool {
        windowController?.agentsPillIfMade?.expanded == true || pane?.promptChanges?.expanded == true
    }

    private func showSummary() {
        hideSoon?.cancel()
        hideSoon = nil
        guard let root = superview, !entries.isEmpty || changes != nil, !panelOpen else { return hideSummary() }
        if card.superview !== root || root.subviews.last !== card { root.addSubview(card, positioned: .above, relativeTo: nil) }
        summary.entries = entries
        summary.here = pane
        summary.changes = changes
        // What's pointed at comes first: the files' bar puts the files on top.
        if hover != nil { summary.filesFirst = hover == "files" }
        card.isHidden = false
        for n in notices { n.card.isHidden = true }
        card.refreshCard()
        placeSummary()
        summary.needsDisplay = true
    }

    /// Left of the strip, level with its top.
    private func placeSummary() {
        summary.entries = entries
        summary.here = pane
        summary.changes = changes
        // What's pointed at comes first: the files' bar puts the files on top.
        if hover != nil { summary.filesFirst = hover == "files" }
        let w: CGFloat = 310
        summary.frame.size.width = w
        let h = summary.measure()
        let maxH = max(60, frame.height - 12)
        card.frame = NSRect(x: frame.minX - w - 6, y: frame.minY + 6, width: w, height: min(h, maxH))
        summary.frame = card.body.bounds
        summary.needsDisplay = true
    }

    private func scheduleHide() {
        guard hideSoon == nil, !card.isHidden else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hideSoon = nil
            // Still pointed at: it stays. Gone, news being announced comes back as its line.
            if !self.panelOpen, self.hover != nil { return }
            self.card.isHidden = true
            self.showNote()
        }
        hideSoon = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// News from `pane` (AgentsRunning.announce): a line of its own, under any already up.
    func add(_ note: AgentsRunning.Note, from pane: TerminalView) {
        // A newer note from the same agent takes its line's place.
        drop { $0.pane === pane }
        let card = FrostedCard()
        let line = EdgeNoticeLine()
        line.note = note
        line.pane = pane
        line.usesCursorRects = true
        line.autoresizingMask = [.width, .height]
        line.onClick = { [weak self, weak pane] in
            guard let pane else { return }
            self?.drop { $0.pane === pane }
            AgentsRunning.shared.go(to: pane)
        }
        card.body.addSubview(line)
        card.isHidden = true
        let until = Date().addingTimeInterval(AgentsRunning.announceTime)
        notices.append(Notice(pane: pane, note: note, card: card, line: line, until: until))
        DispatchQueue.main.asyncAfter(deadline: .now() + AgentsRunning.announceTime + 0.05) { [weak self] in self?.showNote() }
        showNote()
    }

    /// Takes lines away: ones on screen slide back out to the right as they fade (`animated`), the rest just go.
    private func drop(animated: Bool = false, where gone: (Notice) -> Bool) {
        for n in notices where gone(n) {
            let card = n.card
            guard animated, !card.isHidden, card.superview != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
                card.removeFromSuperview()
                continue
            }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                card.animator().frame = card.frame.offsetBy(dx: Self.slide, dy: 0)
                card.animator().alphaValue = 0
            }, completionHandler: { card.removeFromSuperview() })
        }
        notices.removeAll(where: gone)
    }

    /// How far a line slides in from (and back out to), rightwards.
    private static let slide: CGFloat = 48

    /// The news lines still due (not run out, their agent not since seen), stacked at the top right of the focused
    /// terminal under its header; while nothing else is up there (the card, a panel).
    private func showNote() {
        let now = Date()
        drop(animated: true) { $0.pane == nil || $0.until <= now || $0.pane?.agentNote == nil }
        guard let root = superview, !isHidden, card.isHidden, !panelOpen, let host = pane, host.window != nil else {
            for n in notices { n.card.isHidden = true }
            return
        }
        let top = (host.chat?.headerInset ?? 0) + 10
        var y = top
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for n in notices {
            if n.card.superview !== root || root.subviews.last !== n.card { root.addSubview(n.card, positioned: .above, relativeTo: nil) }
            let w = min(n.line.preferredWidth, 360, host.bounds.width - 40)
            let to = host.convert(NSRect(x: host.bounds.width - w - TerminalView.scrollbarStrip, y: y, width: w, height: AgentsPill.height), to: root)
            n.card.refreshCard()
            n.line.needsDisplay = true
            if n.card.isHidden, !still {
                // Coming up: in from the right (from the strip), fading in.
                n.card.frame = to.offsetBy(dx: Self.slide, dy: 0)
                n.card.alphaValue = 0
                n.card.isHidden = false
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.3
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.85, 0.25, 1)
                    n.card.animator().frame = to
                    n.card.animator().alphaValue = 1
                }
            } else if !n.card.frame.equalTo(to), !still {
                // Moving up as one above it goes.
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.25
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.85, 0.25, 1)
                    n.card.animator().frame = to
                }
            } else {
                n.card.frame = to
                n.card.isHidden = false
                n.card.alphaValue = 1
            }
            y += AgentsPill.height + 6
        }
    }

    func hideSummary() {
        hideSoon?.cancel()
        hideSoon = nil
        card.isHidden = true
        if isHidden || panelOpen { for n in notices { n.card.isHidden = true } }
    }

    /// Dev aid: the spots in order, each a tab's name (a folded project's "name+N"), the one with the bar marked "*"
    /// and each project's arrow "v" (folded) or "^" (open).
    private var devSpots: String {
        let here = pane.map(ObjectIdentifier.init)
        return runs(dots).map { run in
            run.spots.map { s in
                (s.count > 1 ? "\(s.entry.pane?.tab?.group?.project?.name ?? s.entry.title)+\(s.count - 1)" : s.entry.title)
                    + (here.map { s.panes.contains($0) } == true ? "*" : "")
            }.joined(separator: " ") + (run.fold.map { $0.open ? " ^" : " v" } ?? "")
        }.joined(separator: " | ") + " bar=\(barAt.map { "\(Int($0))" } ?? "-")" + (barMove != nil ? " gliding(at \(barNow.map { "\(Int($0))" } ?? "-"))" : "")
    }

    /// Dev aid: what it shows, and whether the card's up.
    var devState: String {
        "edge: shown=\(!isHidden) frame=\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height)) dots=\(dots.count) [\(devSpots)] files=\(tally.map { "\($0.files) +\($0.added) -\($0.removed)\($0.project ? " (project)" : "")" } ?? "0") card=\(!card.isHidden) notes=\(notices.filter { !$0.card.isHidden }.count) announcing=\(AgentsRunning.shared.announcing != nil) hover=\(hover ?? "-") scroll=\(Int(scroll))/\(Int(maxScroll)) room=\(Int(room.height)) content=\(Int(contentH)) exts=[\(tiles.map { $0.id.hasPrefix("site.") ? "site:" + $0.name : String($0.id.dropFirst(4)) }.joined(separator: " "))] scrollbar=\(String(format: "%.2f", scrollBarAlpha))"
    }

    /// Dev aid: a spot's id as dev actions name it: a site's shortcut as "site:<name>".
    func devID(_ arg: String) -> String {
        guard arg.hasPrefix("site:") else { return arg }
        let name = String(arg.dropFirst(5))
        return WebSiteStore.shared.sites.first { $0.name == name }.map { "site.\($0.id)" } ?? arg
    }

    /// Dev aid (edge-press, edge-press-cmd): presses a spot, as a click (with ⌘ held) would.
    func devPress(_ arg: String, command: Bool) -> Bool {
        clickFlags = command ? [.command] : []
        defer { clickFlags = [] }
        return devPress(devID(arg))
    }

    /// Dev aid (edge-menu): an icon's right-click menu.
    func devMenu(_ arg: String) -> Bool {
        display()
        return showMenu(devID(arg))
    }

    /// Dev aid (edge-scroll): scrolls the part above the extensions by `arg` points (down when positive), or to its
    /// "top" or "bottom".
    func devScroll(_ arg: String) {
        display()
        scroll(to: arg == "top" ? 0 : arg == "bottom" ? maxScroll : scroll + (Double(arg).map { CGFloat($0) } ?? 0))
    }
}

/// The card beside the strip: a row for each agent (its dot, its tab, what it's doing), the news being announced at the
/// top while it is, and what the focused pane's latest prompt changed.
final class EdgeSummaryCanvas: PageCanvas {
    var entries: [AgentsRunning.Entry] = []
    weak var changes: PromptChangesController?
    /// The files first, the agents under them (pointed at the files' bar); else the other way round.
    var filesFirst = false
    /// The window's focused terminal: its agent's row is marked "here".
    weak var here: TerminalView?
    private static let font = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let hereFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let chipFont = NSFont.systemFont(ofSize: 10, weight: .bold)
    private static let headFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    private static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
    private static let rowH: CGFloat = 26
    /// The rows' inset from the card's sides, and their content's from the rows' (so a lit row's color has a margin).
    private static let inset: CGFloat = 6, pad: CGFloat = 8

    override func render() -> CGFloat {
        let w = bounds.width
        let left = Self.inset + Self.pad, right = w - Self.inset - Self.pad
        var y: CGFloat = 8
        let sections: [(CGFloat) -> CGFloat?] = filesFirst
            ? [{ self.filesSection($0, left: left, right: right) }, { self.agentsSection($0, w: w, left: left, right: right) }]
            : [{ self.agentsSection($0, w: w, left: left, right: right) }, { self.filesSection($0, left: left, right: right) }]
        var drew = false
        for section in sections {
            // A rule between the two, when both have something.
            let at = drew ? y + 12 : y
            guard let end = section(at) else { continue }
            if drew { line(y + 6, from: left, to: right, th.dimText.withAlphaComponent(0.25)) }
            y = end
            drew = true
        }
        return y + 8
    }

    /// The agents: their heading and a row each; where it ends (nil with none).
    private func agentsSection(_ y0: CGFloat, w: CGFloat, left: CGFloat, right: CGFloat) -> CGFloat? {
        guard !entries.isEmpty else { return nil }
        var y = header("sparkles", AgentsRunning.label(entries), y: y0, left: left, right: right).maxY + 2
        for e in entries {
            let row = NSRect(x: Self.inset, y: y, width: w - Self.inset * 2, height: Self.rowH)
            drawRow(e, in: row, left: left, right: right)
            y = row.maxY
        }
        return y
    }

    /// The files changed: a heading with the lines added and removed; where it ends (nil with none).
    private func filesSection(_ y: CGFloat, left: CGFloat, right: CGFloat) -> CGFloat? {
        if let pc = changes {
            let files = pc.tracker.files
            let row = header("doc.text.magnifyingglass", files.count == 1 ? "1 file changed" : "\(files.count) files changed", y: y, left: left, right: right)
            let cy = AtlassianHeader.textY(Self.countFont, in: row)
            let plus = "+\(files.map(\.added).reduce(0, +))", minus = "−\(files.map(\.removed).reduce(0, +))"
            let mw = PageCanvas.textWidth(minus, Self.countFont) + 2, pw = PageCanvas.textWidth(plus, Self.countFont) + 2
            _ = text(minus, Self.countFont, th.red, x: right - mw, y: cy, width: mw)
            _ = text(plus, Self.countFont, th.green, x: right - mw - 6 - pw, y: cy, width: pw)
            return row.maxY
        }
        return nil
    }

    /// A section's heading: its mark (as on the strip) and its words in small capitals; the row it takes.
    @discardableResult
    private func header(_ mark: String, _ words: String, y: CGFloat, left: CGFloat, right: CGFloat) -> NSRect {
        let head = NSRect(x: left, y: y, width: right - left, height: 22)
        symbol(mark, NSRect(x: left - 2, y: head.minY, width: 14, height: head.height), th.accent, size: 10, weight: .semibold)
        _ = text(words.uppercased(), Self.headFont, th.dimText, x: left + 17, y: AtlassianHeader.textY(Self.headFont, in: head), width: head.width - 17)
        return head
    }

    /// One agent, everything on its row's middle: its dot (ringed with news), its group's chip, its tab's name, and
    /// what it's doing on the right.
    private func drawRow(_ e: AgentsRunning.Entry, in row: NSRect, left: CGFloat, right: CGFloat) {
        let isHere = e.pane != nil && e.pane === here
        if isHere { fill(row, th.accent.withAlphaComponent(0.16), radius: 6) }
        let ty = AtlassianHeader.textY(Self.font, in: row)
        let d = NSRect(x: left, y: (row.midY - 3.5).rounded(), width: 7, height: 7)
        if !measuring {
            e.drawDot(in: d)
            if e.note != nil {
                e.color.withAlphaComponent(0.5).setStroke()
                let ring = NSBezierPath(ovalIn: d.insetBy(dx: -2.5, dy: -2.5))
                ring.lineWidth = 1.5
                ring.stroke()
            }
        }
        var status = e.label.replacingOccurrences(of: "…", with: "")
        if !e.tasks.isEmpty, e.hold == nil { status += " · \(e.tasks.count) running" }
        if isHere { status += " · here" }
        let sw = min(PageCanvas.textWidth(status, Self.font) + 2, (right - left) * 0.42)
        let statusColor = e.info.status == .waiting ? e.info.status.color : e.hold != nil ? e.color : isHere ? th.foreground : th.dimText
        _ = text(status, Self.font, statusColor, x: right - sw, y: ty, width: sw)
        var x = d.maxX + 10
        let nameEnd = right - sw - 10
        // Its group: a small chip in the group's color, as on the tab bar (a dot for an unnamed one).
        if let g = e.group, !g.name.isEmpty {
            let cw = min(PageCanvas.textWidth(g.name, Self.chipFont) + 12, max(30, (nameEnd - x) * 0.4))
            let chip = NSRect(x: x, y: (row.midY - 8.5).rounded(), width: cw, height: 17)
            fill(chip, g.color.withAlphaComponent(0.88), radius: 5)
            _ = text(g.name, Self.chipFont, g.color.luminance > 0.6 ? NSColor(white: 0.1, alpha: 1) : .white,
                     x: chip.minX + 6, y: AtlassianHeader.textY(Self.chipFont, in: chip), width: cw - 12)
            x = chip.maxX + 7
        } else if let g = e.group {
            fill(NSRect(x: x, y: (row.midY - 4).rounded(), width: 8, height: 8), g.color, radius: 4)
            x += 15
        }
        _ = text(e.title, isHere ? Self.hereFont : Self.font, th.foreground, x: x, y: ty, width: nameEnd - x)
    }
}

/// One line of news: the pill's announcement for its note ("✓ Viewer finished · 4m", "? Viewer needs you"), on its
/// state's color; a click goes there.
final class EdgeNoticeLine: PageCanvas {
    var note: AgentsRunning.Note?
    weak var pane: TerminalView?
    var onClick: (() -> Void)?
    private static let font = NSFont.systemFont(ofSize: 12, weight: .semibold)

    private var label: String {
        guard let note, let pane else { return "" }
        return AgentsPill.announcement(note, pane)
    }

    var preferredWidth: CGFloat { 34 + PageCanvas.textWidth(label, Self.font) + 14 }

    override func tip(for id: String) -> String? { "Go to this agent's tab" }

    override func render() -> CGFloat {
        let r = bounds
        guard let note else { return r.height }
        let tint = note.status.color
        fill(r, tint.withAlphaComponent(0.2), radius: PageCanvas.radius)
        if hover == "notice" { fill(r, th.foreground.withAlphaComponent(0.08), radius: PageCanvas.radius) }
        let badge = NSRect(x: 11, y: (r.midY - 8).rounded(), width: 16, height: 16)
        fill(badge, tint, radius: 8)
        symbol(note.status == .waiting ? "questionmark" : "checkmark", badge, .white, size: 9, weight: .heavy)
        _ = text(label, Self.font, th.foreground, x: 34, y: AtlassianHeader.textY(Self.font, in: r), width: r.width - 34 - 10)
        hit(r, "notice") { [weak self] in self?.onClick?() }
        return r.height
    }
}

/// The icons of the extensions pinned to show (the edge strip's block at its foot, or the status bar beside the Extensions
/// button when the pills are used instead): each pinned extension ("ext.<id>"), then each site saved as an extension
/// shortcut ("site.<id>", while Web Pages is installed). What a click and a right-click on one do, for both.
enum ExtensionTiles {
    struct Tile {
        let id: String
        let name: String
        let draw: (NSRect) -> Void
    }

    static func list(theme: Theme) -> [Tile] {
        var out = Extensions.catalog.filter { Extensions.isPinned($0.id) }.map { ext in Tile(id: "ext.\(ext.id)", name: ext.name, draw: ext.drawIcon) }
        if Extensions.isInstalled(WebPagesExtension.id) {
            out += WebShortcuts.pinned.map { site in Tile(id: "site.\(site.id)", name: site.name) { WebShortcuts.draw(site, in: $0, theme: theme) } }
        }
        return out
    }

    /// Opens an icon's page: in a new tab beside the active one, in its folder (focused), or `here`, in the active tab.
    static func open(_ id: String, in wc: TerminalWindowController?, here: Bool) {
        guard let wc else { return }
        if id.hasPrefix("site.") { return WebShortcuts.open(String(id.dropFirst(5)), in: wc, here: here) }
        guard id.hasPrefix("ext.") else { return }
        let ext = String(id.dropFirst(4))
        if here { Extensions.showPage(ext, in: wc.activeTab); return }
        // A tab of its own: the page alone, its terminal closed until asked for.
        let tab = wc.openTabBeside()
        Extensions.showPage(ext, in: tab)
        tab.hideTerminal()
    }

    /// An icon's right-click menu: open in a new tab or here, then Remove Extension Shortcut and Copy Address for a site,
    /// or `unpin` and Show in Extensions for an extension. Nil when `id` isn't a pinned icon.
    static func menu(_ id: String, in wc: TerminalWindowController?, unpin: String) -> [DropdownItem]? {
        guard let t = list(theme: Config.shared.theme).first(where: { $0.id == id }) else { return nil }
        var items: [DropdownItem] = [
            .header(t.name),
            .item("Open in New Tab", symbol: "plus.square.on.square") { [weak wc] in open(id, in: wc, here: false) },
            .item("Open Here", symbol: "rectangle.portrait.and.arrow.right", detail: "⌘-click") { [weak wc] in open(id, in: wc, here: true) },
            .separator,
        ]
        if id.hasPrefix("site."), let site = WebSiteStore.shared.site(String(id.dropFirst(5))) {
            items += [
                .item("Remove Extension Shortcut", symbol: "pin.slash") { WebShortcuts.setPinned(site.id, false) },
                .item("Copy Address", symbol: "doc.on.doc") {
                    AgentChats.clipboard.clearContents()
                    AgentChats.clipboard.setString(site.url, forType: .string)
                },
            ]
        } else {
            let ext = String(id.dropFirst(4))
            items += [
                .item(unpin, symbol: "pin.slash") { Extensions.setPinned(ext, false) },
                .item("Show in Extensions", symbol: "puzzlepiece.extension") { [weak wc] in Extensions.showMarketplace(in: wc, showing: ext) },
            ]
        }
        return items
    }
}
