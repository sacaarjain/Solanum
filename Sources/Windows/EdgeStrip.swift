import CCanvas
import Foundation
import WinSDK

// The agents and files-changed pills as a thin strip down the window's right edge (Settings › Pills go › Edge strip), as
// on the Mac (EdgeStrip.swift there), as deep as the status bar, instead of covering the terminals' top right: a dot for
// each agent running in Solanum, in tab order, a group's together beside a line in its chip's color (in the color of the
// state it shows, ringed when it has news, half orange while what it left running runs), a short bar at the left of the
// dot of this tab's agent, gliding as you go from tab to tab; a project with workers folds into its Lead's dot unless the
// chevron under the dots (shared with the pill's arrow) opens every project out. Under a rule, a bar for what the
// focused tab's latest prompt changed (green and red in proportion to the lines added and removed) with how many files
// and, sideways under it, the lines added and removed. Clicking the dots opens the agents' list, as the pill did, and
// clicking the bar opens the files-changed panel, each just left of the strip; pointing at it shows nothing, as on the
// Mac. News (an agent finishing in another tab) shows as the pill said it, one line each at the top right of the focused
// terminal, for a few seconds. At the bottom, under a line, the icons of the sites saved as extension shortcuts (Web
// Pages), each opening its page in a new tab (Ctrl-click: in the active one), with a right-click menu; under them all,
// the Extensions button.

final class EdgeStrip {
    /// The room it takes at the window's edge at 100%: the status bar's height, so the cards (which end `cardGap` short of
    /// each) are as far from the window's right edge as from its bottom, as on the Mac.
    static let frameWidth: Float = 26
    private static let cardGap: Float = 3
    private static let dot: Float = 8, step: Float = 17
    private static let count: Float = 10.5, countH: Float = 14
    /// The marks over the dots and the files' bar: their size, the square they're in, and the room down to what's under.
    private static let markSize: Float = 13, markBox: Float = 18, markStep: Float = 25
    private static let lineH: Float = 30
    /// How far a news line slides in from, and how long it takes.
    private static let slide: Float = 48, slideTime = 0.3

    var invalidate: () -> Void = {}
    var animate: () -> Void = {}
    var openAgents: () -> Void = {}
    var openFiles: () -> Void = {}

    private var hits: [(rect: UIRect, id: String, run: (() -> Void)?)] = []
    private(set) var hover: String?
    private var strip: UIRect?

    /// News lines: whose, what, until when, and since when (for sliding in).
    private struct Notice {
        weak var pane: TerminalPane?
        let note: AgentsRunning.Note
        let until: Date
        let since: Date
    }
    private var notices: [Notice] = []

    /// News from `pane` (AgentsRunning.announce): a line of its own, under any already up; a newer one from the same
    /// agent takes its place.
    func add(_ note: AgentsRunning.Note, from pane: TerminalPane) {
        notices.removeAll { $0.pane == nil || $0.pane === pane }
        notices.append(Notice(pane: pane, note: note, until: Date().addingTimeInterval(AgentsRunning.announceTime), since: Date()))
        animate()
        invalidate()
    }

    private var entries: [AgentsRunning.Entry] { AppSettings.shared.agentsPill ? AgentsRunning.shared.entries.filter { $0.pane != nil } : [] }

    // MARK: Folding

    /// Every project opened out into its Lead and workers (the handle under the dots, or the pill's arrow), for as long
    /// as Solanum runs; folded, each project with workers is its Lead's dot.
    static var allOpen = false
    /// The projects opening out or folding, all together, and since when: the dots slide, the arrows morph.
    private(set) static var folding: (opening: Bool, start: Date)?
    private static let foldTime: TimeInterval = 0.24

    /// The projects opening out or folding right now (the pill's arrow morphs along).
    static var isFolding: Bool { folding.map { Date().timeIntervalSince($0.start) < foldTime } ?? false }

    /// How far open the projects are drawn (1 open, 0 folded), easing while they move.
    static func openness() -> Float {
        guard let f = folding else { return allOpen ? 1 : 0 }
        let t = Float(min(1, Date().timeIntervalSince(f.start) / foldTime))
        let eased = 1 - pow(1 - t, 3)
        return f.opening ? eased : 1 - eased
    }

    /// Opens every project out, or folds them all, on every window's strip and pill (at once with animations off).
    static func toggleFold() {
        allOpen.toggle()
        folding = AgentsPill.reduceMotion ? nil : (allOpen, Date())
        for w in TerminalWindow.allWindows {
            w.edgeStrip.animate()
            w.agentsPill.animate()
        }
        AgentsRunning.shared.relayoutPills()
    }

    /// From the window's animation timer: true while a line is sliding in, the bar gliding or the projects folding.
    func tick() -> Bool {
        let now = Date()
        if let f = Self.folding, now.timeIntervalSince(f.start) >= Self.foldTime { Self.folding = nil }
        if let m = barMove, now.timeIntervalSince(m.start) >= Self.barTime { barMove = nil }
        return notices.contains { now.timeIntervalSince($0.since) < Self.slideTime } || barMove != nil || Self.folding != nil
    }

    // MARK: The bar marking this tab's agent

    /// Where the bar at the left of this tab's agent's dot is (its top, from the strip's top), and where it's gliding from.
    private var barAt: Float?
    private var barMove: (from: Float, start: Date)?
    private static let barTime: TimeInterval = 0.2

    private var barNow: Float? {
        guard let to = barAt else { return nil }
        guard let m = barMove else { return to }
        let t = Float(min(1, Date().timeIntervalSince(m.start) / Self.barTime))
        return t >= 1 ? to : m.from + (to - m.from) * (1 - pow(1 - t, 3))
    }

    private func moveBar(to y: Float?) {
        guard y != barAt else { return }
        let from = barNow
        barAt = y
        guard let from, y != nil, !AgentsPill.reduceMotion else {
            barMove = nil
            return
        }
        barMove = (from, Date())
        animate()
    }

    // MARK: Drawing

    /// The room between two dots, and the extra between runs while the projects are open.
    private static let spotGap: Float = step - dot, runGap: Float = 5
    /// An icon at the foot, the square it's lit in, and the room between two.
    private static let extIcon: Float = 18, extCell: Float = 24, extGap: Float = 4
    static let extensionsButton = "extensions"

    /// The strip in `strip`, and the news over `terminal` (the focused tab's), unless a panel's open. `files`: the focused tab's latest prompt's changes, if they show.
    func draw(on canvas: Canvas, strip r: UIRect, terminal: UIRect, scale s: Float, here: TerminalPane?, files: [ChangedFile]?, panelOpen: Bool) {
        hits = []
        strip = r
        let p = PanelPaint(canvas: canvas, scale: s), c = canvas.raw, fg = TerminalPalette.foreground
        let agents = AppSettings.shared.agentsPill && !entries.isEmpty
        // Midway between the terminals' cards (which end a little short of the strip) and the window's edge, as on the Mac.
        let cx = (r.x + (Self.frameWidth - Self.cardGap) / 2 * s).rounded()
        // A count across the strip, its middle on the dots' and the bar's (labels start at their rectangle's left).
        func centered(_ text: String, _ top: Float, _ alpha: Float) {
            let u = Array(text.utf16), w = sol_canvas_measure_label(c, u, Int32(u.count), Self.count * s, 1)
            sol_canvas_draw_label(c, cx - w / 2, top, w + 2, Self.countH * s, u, Int32(u.count), Self.count * s, 1, fg, alpha)
        }
        // At the very bottom, the Extensions button; over it the pinned sites' icons (Web Pages' shortcuts), the first
        // nearest it, with a line over the topmost.
        var roomEnd = r.maxY
        do {
            // 8 points over the foot of the terminals' cards (3 over the status bar), as the Mac's strip ends with them.
            let cell = Self.extCell * s, gap = Self.extGap * s
            var y = r.maxY - (3 * s).rounded() - 8 * s - cell
            let button = UIRect(x: cx - cell / 2, y: y, width: cell, height: cell)
            let id = Self.extensionsButton
            if hover == id { p.fill(UIRect(x: button.x - s, y: button.y - s, width: button.width + 2 * s, height: button.height + 2 * s), fg, 0.12, radius: 5) }
            p.icon(0xEA86, button, pixels: Self.markSize, color: hover == id ? TerminalPalette.accent : nil, alpha: hover == id ? 1 : 0.6)
            hits.append((UIRect(x: r.x, y: button.y - gap / 2, width: r.width, height: button.height + gap + 4 * s), id, { [weak self] in
                self?.openExtensions(button)
            }))
            y -= cell + gap
            let tiles = ExtensionTiles.list()
            for t in tiles {
                let cellR = UIRect(x: cx - cell / 2, y: y, width: cell, height: cell)
                if hover == t.id { p.fill(UIRect(x: cellR.x - s, y: cellR.y - s, width: cellR.width + 2 * s, height: cellR.height + 2 * s), fg, 0.12, radius: 5) }
                let icon = Self.extIcon * s
                ExtensionTiles.draw(t, p, UIRect(x: cellR.x + (cell - icon) / 2, y: cellR.y + (cell - icon) / 2, width: icon, height: icon))
                hits.append((UIRect(x: r.x, y: cellR.y - gap / 2, width: r.width, height: cell + gap), t.id, { [weak self] in self?.openTile(t.id, here: false) }))
                y -= cell + gap
            }
            let line = y + cell + gap - 7 * s
            p.fill(UIRect(x: cx - 7 * s, y: line, width: 14 * s, height: max(1, s.rounded())), fg, 0.25)
            roomEnd = line - 3 * s
        }
        var y = r.y + 8 * s
        // The agents' mark over the dots, as the pill has it.
        if agents {
            PromptChangesPanel.sparkles(p, UIRect(x: cx - 8 * s, y: y + s, width: 16 * s, height: 16 * s), color: TerminalPalette.accent)
            y += Self.markStep * s
        }
        // Room for the dots above the files' bar (and its mark) and the icons at the foot.
        let budget = max(0, roomEnd - y - (files == nil ? 28 : 172) * s)
        let runs = agents ? AgentsRunning.runs(open: Self.allOpen || Self.folding.map { !$0.opening } == true) : []
        let open = Self.openness()
        let mine = here.map(ObjectIdentifier.init)
        var barY: Float?
        var anyFold = false, cut = 0, drawn = 0
        // As many dots as there's room for; past that, the last place says how many more ("+3").
        let total = runs.reduce(0) { $0 + $1.spots.count }, fits = Int(budget / (Self.step * s))
        let limit = total > fits ? max(0, fits - 1) : total
        for (k, run) in runs.enumerated() {
            // Apart while the projects are open; folded, their dots sit evenly, one under another.
            if k > 0 { y += Self.runGap * s * open }
            let top = y
            var end = y
            // Opening out or folding: the spots after the Lead's slide from it (and fade in), or back into it.
            let slide = run.fold != nil ? open : 1
            for (i, spot) in run.spots.enumerated() {
                guard drawn < limit else { cut += 1; continue }
                drawn += 1
                let at = i == 0 ? y : top + (y - top) * slide
                let cy = at + Self.dot * s / 2
                if i > 0, slide < 1 { sol_canvas_push_opacity(c, slide) }
                dot(spot.entry, on: canvas, x: cx, y: cy, s: s)
                if i > 0, slide < 1 { sol_canvas_pop_opacity(c) }
                if let mine, spot.panes.contains(mine), barY == nil { barY = at - r.y }
                end = at + Self.dot * s
                y = (i == 0 ? at + Self.dot * s : top + (y - top) + Self.dot * s) + Self.spotGap * s
            }
            if run.fold != nil, run.spots.count > 1 { y = end + Self.spotGap * s }
            if let g = run.group, end > top { p.fill(UIRect(x: cx + Self.dot * s / 2 + 4 * s, y: top, width: 2 * s, height: end - top), g.color.rgb, 0.9, radius: 1) }
            if run.fold != nil { anyFold = true }
        }
        dotsDrawn = drawn
        if cut > 0 {
            // The rest, as a count.
            centered("+\(cut)", y - 4 * s, 0.55)
            y += Self.step * s
        }
        // One handle under all the dots when a project is folded into one: a chevron in the accent, pointing down to
        // open every project out to its Lead and workers, up to fold them back. It morphs as they move: down, flat, up.
        let dotsEnd = y
        var handle: UIRect?
        if anyFold {
            let a = UIRect(x: cx - 5 * s, y: y - Self.spotGap * s + 7 * s, width: 10 * s, height: 5 * s)
            let flip = 1 - 2 * open       // 1 pointing down, 0 flat, -1 pointing up
            let half = a.height / 2 * flip, mid = a.y + a.height / 2
            let xy: [Float] = [a.x, mid - half, a.x + a.width / 2, mid + half, a.maxX, mid - half]
            xy.withUnsafeBufferPointer { sol_canvas_stroke_polyline(c, $0.baseAddress, 3, 0, TerminalPalette.accent, hover == "fold" ? 1 : 0.85, 1.5 * s) }
            handle = UIRect(x: r.x, y: a.y - 5 * s, width: r.width, height: a.height + 10 * s)
            y = a.maxY + Self.spotGap * s
        }
        // This tab's agent: a short bar at its left, gliding to another as you go from tab to tab.
        moveBar(to: barY)
        if let b = barNow { p.fill(UIRect(x: cx - Self.dot * s / 2 - 6 * s, y: r.y + b, width: 2 * s, height: Self.dot * s), TerminalPalette.accent, 1, radius: 1) }
        // The dots, together: a click opens the agents' list (as the pill did), to pick one there; the handle under them
        // folds the projects or opens them out.
        if agents {
            hits.append((UIRect(x: r.x, y: r.y, width: r.width, height: dotsEnd - Self.spotGap * s / 2 - r.y), "agents", { [weak self] in self?.openAgents() }))
        }
        if let handle { hits.append((handle, "fold", { Self.toggleFold() })) }
        if let files {
            if agents {
                p.fill(UIRect(x: cx - 5 * s, y: y + 2 * s, width: 10 * s, height: max(1, s.rounded())), fg, 0.3)
                y += 11 * s
            }
            let top = y
            // The files-changed pill's mark over the bar, as the pill had it.
            p.icon(0xE8A5, UIRect(x: cx - Self.markBox / 2 * s, y: y, width: Self.markBox * s, height: Self.markBox * s), pixels: Self.markSize, color: TerminalPalette.accent)
            y += Self.markStep * s
            let added = Float(files.map(\.added).reduce(0, +)), removed = Float(files.map(\.removed).reduce(0, +))
            let bar = UIRect(x: cx - 2 * s, y: y, width: 4 * s, height: 42 * s)
            let total = added + removed
            let greenH = total > 0 ? (bar.height * added / total).rounded() : bar.height
            p.fill(UIRect(x: bar.x, y: bar.y, width: bar.width, height: greenH), total > 0 ? TerminalPalette.ansi[2] : fg, total > 0 ? 1 : 0.4, radius: 2)
            if bar.height - greenH > 0 { p.fill(UIRect(x: bar.x, y: bar.y + greenH, width: bar.width, height: bar.height - greenH), TerminalPalette.ansi[1], 1, radius: 2) }
            y = bar.maxY + 4 * s
            centered("\(files.count)", y, 1)
            y += 18 * s
            // Under the count, sideways (read top to bottom), as on the Mac: the lines added, then removed, on one line
            // turned a quarter clockwise and centered across the strip (the digits sit half a point low in their line).
            let lineHeight = Self.countH * s
            for (text, color) in [("+\(Int(added))", TerminalPalette.ansi[2]), (" −\(Int(removed))", TerminalPalette.ansi[1])] {
                let u = Array(text.utf16), w = sol_canvas_measure_label(c, u, Int32(u.count), Self.count * s, 1).rounded(.up)
                sol_canvas_draw_label_turned(c, cx + lineHeight / 2 + 0.5 * s, y, w + 2, lineHeight, u, Int32(u.count), Self.count * s, 1, color, 1)
                y += w
            }
            y += 4 * s
            hits.append((UIRect(x: r.x, y: top - 4 * s, width: r.width, height: y - top + 4 * s), "files", { [weak self] in self?.openFiles() }))
        }
        if !panelOpen { drawNotices(p, over: terminal) }
    }

    /// An agent's dot centered on (`x`, `y`): in the state it shows, half orange while what it left running runs; ringed
    /// with news.
    private func dot(_ e: AgentsRunning.Entry, on canvas: Canvas, x: Float, y: Float, s: Float) {
        let r = Self.dot * s / 2
        e.drawDot(on: canvas, x: x, y: y, r: r)
        if e.note != nil {
            let ring = r + 2.5 * s
            sol_canvas_stroke_rounded(canvas.raw, x - ring, y - ring, ring * 2, ring * 2, ring, e.rgb, 0.45, 1.5 * s)
        }
    }

    // MARK: The icons at the foot

    /// Opens a pinned site's page: in a new tab beside the active one, or `here`, in the active tab.
    var openSite: (_ id: String, _ here: Bool) -> Void = { _, _ in }
    /// The Extensions button's menu, beside the strip at `r`.
    var showExtensions: (_ r: UIRect) -> Void = { _ in }
    /// A pinned site's right-click menu, beside the strip at `r`.
    var showTileMenu: (_ id: String, _ r: UIRect) -> Void = { _, _ in }

    private func openTile(_ id: String, here: Bool) { openSite(id, here) }
    private func openExtensions(_ r: UIRect) { showExtensions(r) }

    // MARK: News

    /// The news lines still due (not run out, their agent not since seen), stacked at the top right of the focused
    /// terminal, each sliding in from the strip as it comes.
    private func drawNotices(_ p: PanelPaint, over area: UIRect) {
        let now = Date()
        notices.removeAll { $0.pane == nil || $0.until <= now || $0.pane?.agentNote == nil }
        let s = p.scale, c = p.canvas.raw
        var y = area.y + 10 * s
        for n in notices {
            guard let pane = n.pane else { continue }
            let label = AgentsRunning.announcement(n.note, pane)
            let w = min(34 * s + p.width(label, pixels: 12, semibold: true) + 14 * s, 360 * s, area.width - 40 * s)
            let t = Float(min(1, now.timeIntervalSince(n.since) / Self.slideTime)), e = 1 - pow(1 - t, 3)
            let r = UIRect(x: (area.maxX - w - PromptChangesPanel.barStrip * s + Self.slide * s * (1 - e)).rounded(), y: y, width: w, height: Self.lineH * s)
            sol_canvas_push_opacity(c, e)
            PromptChangesPanel.card(p, r)
            let tint = n.note.status.rgb
            p.fill(r, tint, 0.2, radius: PromptChangesPanel.radius)
            if hover == "notice.\(ObjectIdentifier(pane).hashValue)" { p.fill(r, TerminalPalette.foreground, 0.08, radius: PromptChangesPanel.radius) }
            let bx = r.x + 19 * s, by = r.y + r.height / 2, br = 8 * s
            sol_canvas_fill_ellipse(c, bx, by, br, br, tint, 1)
            if n.note.status == .waiting {
                let q = Array("?".utf16), qw = sol_canvas_measure_label(c, q, 1, 11 * s, 1)
                sol_canvas_draw_label(c, bx - qw / 2, by - br, qw + 2, br * 2, q, 1, 11 * s, 1, 0xFFFFFF, 1)
            } else {
                sol_canvas_draw_icon(c, bx - br, by - br, br * 2, br * 2, 0xE73E, 9 * s, 0xFFFFFF, 1)
            }
            p.label(label, UIRect(x: r.x + 34 * s, y: r.y, width: max(0, r.width - 44 * s), height: r.height), pixels: 12, semibold: true)
            sol_canvas_pop_opacity(c)
            hits.append((r, "notice.\(ObjectIdentifier(pane).hashValue)", { [weak self, weak pane] in
                guard let self, let pane else { return }
                self.notices.removeAll { $0.pane === pane }
                AgentsRunning.shared.go(to: pane)
            }))
            y += r.height + 6 * s
        }
    }

    // MARK: Mouse

    func contains(x: Float, y: Float) -> Bool { hits.contains { $0.rect.contains(x, y) } || (strip?.contains(x, y) ?? false) }

    /// A move, press or release on it (its dots and bar, or a news line). True when it took it.
    func mouse(_ message: UINT, x: Float, y: Float) -> Bool {
        let over = hits.last { $0.rect.contains(x, y) }?.id
        if over != hover { hover = over; invalidate() }
        guard contains(x: x, y: y) else { return false }
        if message == Win.WM_LBUTTONUP, let h = hits.last(where: { $0.rect.contains(x, y) }), let run = h.run {
            hover = nil
            // Ctrl-click on an icon at the foot opens it in the active tab (the Mac's ⌘-click).
            if h.id.hasPrefix("site.") || h.id.hasPrefix("ext."), GetKeyState(Win.VK_CONTROL) < 0 { openSite(h.id, true) } else { run() }
            invalidate()
        }
        if message == Win.WM_RBUTTONUP, let h = hits.last(where: { $0.rect.contains(x, y) }), h.id.hasPrefix("site.") || h.id.hasPrefix("ext.") {
            hover = nil
            showTileMenu(h.id, h.rect)
            invalidate()
        }
        return true
    }

    func leave() { if hover != nil { hover = nil; invalidate() } }

    func wantsHand(x: Float, y: Float) -> Bool? {
        guard contains(x: x, y: y) else { return nil }
        return hits.last { $0.rect.contains(x, y) && $0.run != nil } != nil
    }

    // MARK: For tests

    var testHits: [String] { hits.map(\.id) }
    func testRect(_ id: String) -> UIRect? { hits.last { $0.id == id }?.rect }
    /// The window test's stand-in for the focused tab's changed files (a stand-in agent has no tracker).
    var filesForTest: [ChangedFile]?
    var noticeCount: Int { notices.count }
    /// How many dots it last drew, and where the bar marking this tab's agent is (from the strip's top).
    private(set) var dotsDrawn = 0
    var testBarAt: Float? { barAt }
}

/// The icons at the foot of the edge strip, as the Mac's ExtensionTiles: the installed extensions pinned there (Web
/// Pages, "ext.web-pages"; the first nearest the Extensions button), then the sites saved as extension shortcuts
/// ("site.<id>", Web Pages' pinned sites while it's installed) above them, in the sites' order. On the status bar left of
/// its Extensions button while the pills are used instead. A click opens its page in a new tab beside the active one,
/// its terminal tucked away (Ctrl-click: in the active tab, the Mac's ⌘-click); a right-click shows its menu.
enum ExtensionTiles {
    struct Tile: Equatable {
        let id: String
        let name: String
        /// A site's address ("" for an extension).
        let url: String
    }

    /// Web Pages' own icon, which opens its page.
    static let webPagesTile = "ext." + WindowsExtensions.webPages.id

    static func list() -> [Tile] {
        var out = WindowsExtensions.catalog.filter { WindowsExtensions.isPinned($0.id) }.map { Tile(id: "ext.\($0.id)", name: $0.name, url: "") }
        if WindowsExtensions.isInstalled(WindowsExtensions.webPages.id) {
            out += WebShortcuts.pinned.map { Tile(id: "site.\($0.id)", name: $0.name, url: $0.url) }
        }
        return out
    }

    /// Its icon in `r`: the extension's own (Web Pages' globe on its blue tile), or the site's favicon, else its first
    /// letter on the accent.
    static func draw(_ t: Tile, _ p: PanelPaint, _ r: UIRect) {
        if t.id.hasPrefix("ext.") { return ExtensionIconWindows.draw(String(t.id.dropFirst(4)), on: p.canvas, in: r) }
        if let site = WebPagesStore.site(String(t.id.dropFirst(5))) { WebShortcuts.draw(site, on: p.canvas, in: r) } else { WebShortcuts.letter(t.name, on: p.canvas, in: r) }
    }

    /// An icon's right-click menu, as the Mac's: open in a new tab or here, then Remove Extension Shortcut and Copy
    /// Address for a site, or `unpin` and Show in Extensions for an extension. Nil when `id` isn't an icon shown.
    static func menu(_ id: String, in window: TerminalWindow, unpin: String) -> [MenuItem]? {
        guard let t = list().first(where: { $0.id == id }) else { return nil }
        var items: [MenuItem] = [
            .header(t.name),
            MenuItem(title: "Open in New Tab", icon: 0xE8A7) { [weak window] in window?.openTile(id, here: false) },
            MenuItem(title: "Open Here", icon: 0xE8AD, shortcut: "Ctrl+Click") { [weak window] in window?.openTile(id, here: true) },
            .separator,
        ]
        if id.hasPrefix("site.") {
            let site = String(id.dropFirst(5))
            items += [
                MenuItem(title: "Remove Extension Shortcut", icon: 0xE77A) { WebShortcuts.setPinned(site, false) },
                MenuItem(title: "Copy Address", icon: 0xE8C8) { [weak window] in window?.activePane.setClipboard(t.url) },
            ]
        } else {
            let ext = String(id.dropFirst(4))
            items += [
                MenuItem(title: unpin, icon: 0xE77A) { WindowsExtensions.setPinned(ext, false) },
                MenuItem(title: "Show in Extensions", icon: 0xEA86) { [weak window] in window?.showExtensions() },
            ]
        }
        return items
    }
}
