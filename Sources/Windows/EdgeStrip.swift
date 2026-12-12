import CCanvas
import Foundation
import WinSDK

// The agents and files-changed pills as a thin strip down the window's right edge (Settings › Pills go › Edge strip), as
// on the Mac (EdgeStrip.swift there), taking 14 points from the terminals instead of covering their top right: a dot for
// each agent running in Solanum (in its state's color, a ring while it's stopped but still waiting, ringed again when it
// has news, half orange while what it left running runs), and under a rule, a bar for what the focused tab's latest
// prompt changed (green and red in proportion to the lines added and removed) with how many files and, sideways under it,
// the lines added and removed. Clicking the dots opens the agents' list, as the pill did, and clicking the bar opens the
// files-changed panel, each just left of the strip. Pointing at it shows the details in a card beside it. News (an
// agent finishing in another tab) shows as the pill said it, one line each at the top right of the focused terminal,
// for a few seconds.

final class EdgeStrip {
    /// The strip's width at 100%.
    static let width: Float = 14
    private static let dot: Float = 7, step: Float = 14
    private static let cardWidth: Float = 310, rowH: Float = 26, lineH: Float = 30
    /// How far a news line slides in from, and how long it takes.
    private static let slide: Float = 48, slideTime = 0.3

    var invalidate: () -> Void = {}
    var animate: () -> Void = {}
    var openAgents: () -> Void = {}
    var openFiles: () -> Void = {}

    private var hits: [(rect: UIRect, id: String, run: (() -> Void)?)] = []
    private(set) var hover: String?
    private var strip: UIRect?
    private var cardRect: UIRect?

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

    /// From the window's animation timer: true while a line is sliding in.
    func tick() -> Bool {
        let now = Date()
        return notices.contains { now.timeIntervalSince($0.since) < Self.slideTime }
    }

    private var entries: [AgentsRunning.Entry] { AppSettings.shared.agentsPill ? AgentsRunning.shared.entries.filter { $0.pane != nil } : [] }

    // MARK: Drawing

    /// The strip in `strip`; the card beside it while it's pointed at, or else the news over `terminal` (the focused
    /// tab's), unless a panel's open. `files`: the focused tab's latest prompt's changes, if they show.
    func draw(on canvas: Canvas, strip r: UIRect, terminal: UIRect, scale s: Float, here: TerminalPane?, files: [ChangedFile]?, panelOpen: Bool) {
        hits = []
        strip = r
        cardRect = nil
        let p = PanelPaint(canvas: canvas, scale: s), c = canvas.raw, fg = TerminalPalette.foreground
        let list = entries
        let cx = (r.x + r.width / 2).rounded()
        var y = r.y + 8 * s
        // The agents pill's mark over the dots, as the pill had it.
        if !list.isEmpty {
            PromptChangesPanel.sparkles(p, UIRect(x: cx - 6 * s, y: y, width: 12 * s, height: 12 * s), color: TerminalPalette.accent)
            y += 20 * s
        }
        // Room for the dots above the files' bar (and its mark).
        let room = max(0, Int((r.maxY - y - (files == nil ? 100 : 170) * s) / (Self.step * s)))
        let shown = list.count > room ? max(0, room - 1) : list.count
        for e in list.prefix(shown) {
            let cy = y + Self.dot * s / 2
            dot(e, on: canvas, x: cx, y: cy, s: s)
            // This tab's agent: a short tick at its left.
            if e.pane === here { p.fill(UIRect(x: cx - Self.dot * s / 2 - 5 * s, y: y, width: 2 * s, height: Self.dot * s), TerminalPalette.accent, 1, radius: 1) }
            y += Self.step * s
        }
        if shown < list.count {
            // The rest, as a count.
            p.label("+\(list.count - shown)", UIRect(x: r.x - 2 * s, y: y - 4 * s, width: r.width + 4 * s, height: 12 * s), pixels: 9, semibold: true, alpha: 0.55)
            y += Self.step * s
        }
        // The dots, together: a click opens the agents' list (as the pill did), to pick one there.
        if !list.isEmpty {
            hits.append((UIRect(x: r.x, y: r.y, width: r.width, height: y - r.y), "agents", { [weak self] in self?.openAgents() }))
        }
        if let files {
            if !list.isEmpty {
                p.fill(UIRect(x: cx - 3 * s, y: y + 2 * s, width: 6 * s, height: max(1, s.rounded())), fg, 0.3)
                y += 11 * s
            }
            let top = y
            // The files-changed pill's mark over the bar, as the pill had it.
            p.icon(0xE8A5, UIRect(x: cx - 7 * s, y: y, width: 14 * s, height: 14 * s), pixels: 10, color: TerminalPalette.accent)
            y += 20 * s
            let added = Float(files.map(\.added).reduce(0, +)), removed = Float(files.map(\.removed).reduce(0, +))
            let bar = UIRect(x: cx - 1.5 * s, y: y, width: 3 * s, height: 38 * s)
            let total = added + removed
            let greenH = total > 0 ? (bar.height * added / total).rounded() : bar.height
            p.fill(UIRect(x: bar.x, y: bar.y, width: bar.width, height: greenH), total > 0 ? TerminalPalette.ansi[2] : fg, total > 0 ? 1 : 0.4, radius: 1.5)
            if bar.height - greenH > 0 { p.fill(UIRect(x: bar.x, y: bar.y + greenH, width: bar.width, height: bar.height - greenH), TerminalPalette.ansi[1], 1, radius: 1.5) }
            y = bar.maxY + 4 * s
            p.label("\(files.count)", UIRect(x: r.x - 2 * s, y: y, width: r.width + 4 * s, height: 12 * s), pixels: 9, semibold: true)
            y += 16 * s
            // Under the count, sideways (read top to bottom), as on the Mac: the lines added, then removed, on one line
            // turned a quarter clockwise and centered across the strip.
            let lineHeight = 12 * s
            for (text, color) in [("+\(Int(added))", TerminalPalette.ansi[2]), (" −\(Int(removed))", TerminalPalette.ansi[1])] {
                let u = Array(text.utf16), w = sol_canvas_measure_label(c, u, Int32(u.count), 9 * s, 1).rounded(.up)
                sol_canvas_draw_label_turned(c, cx + lineHeight / 2, y, w + 2, lineHeight, u, Int32(u.count), 9 * s, 1, color, 1)
                y += w
            }
            y += 4 * s
            hits.append((UIRect(x: r.x, y: top - 4 * s, width: r.width, height: y - top + 4 * s), "files", { [weak self] in self?.openFiles() }))
        }
        // Pointed at: the details beside it. Otherwise, the news.
        if hover == "agents" || hover == "files", !panelOpen, !list.isEmpty || files != nil {
            drawCard(p, beside: r, list: list, files: files, here: here, filesFirst: hover == "files")
        } else if !panelOpen {
            drawNotices(p, over: terminal)
        }
    }

    /// An agent's dot centered on (`x`, `y`): filled in its state's color, a ring while it waits on something, its right
    /// half in the working color while what it left running runs; ringed again, wider, with news.
    private func dot(_ e: AgentsRunning.Entry, on canvas: Canvas, x: Float, y: Float, s: Float) {
        let c = canvas.raw, r = Self.dot * s / 2
        if let hold = e.hold {
            hold.drawRing(on: canvas, x: x, y: y, d: Self.dot * s, scale: s)
        } else {
            sol_canvas_fill_ellipse(c, x, y, r, r, e.info.status.rgb, 1)
            if !e.tasks.isEmpty, e.info.status != .working {
                sol_canvas_push_clip(c, x, y - r, r, r * 2)
                sol_canvas_fill_ellipse(c, x, y, r, r, AgentStatus.working.rgb, 1)
                sol_canvas_pop_clip(c)
            }
        }
        if e.note != nil {
            let ring = r + 2.5 * s
            sol_canvas_stroke_rounded(c, x - ring, y - ring, ring * 2, ring * 2, ring, e.rgb, 0.45, 1.5 * s)
        }
    }

    // MARK: The card

    /// Left of the strip, level with its top: a row for each agent (its dot, its group's chip, its tab, what it's doing)
    /// and what the focused tab's latest prompt changed; the files first when the bar's pointed at.
    private func drawCard(_ p: PanelPaint, beside strip: UIRect, list: [AgentsRunning.Entry], files: [ChangedFile]?, here: TerminalPane?, filesFirst: Bool) {
        let s = p.scale, w = Self.cardWidth * s
        let inset = 6 * s, pad = 8 * s
        func agents(_ y0: Float, _ draw: Bool) -> Float? {
            guard !list.isEmpty else { return nil }
            var y = header(p, 0, AgentsRunning.label(list), x: 0, y: y0, w: w, draw: draw) + 2 * s
            for e in list {
                if draw { row(p, e, in: UIRect(x: cardX + inset, y: y, width: w - inset * 2, height: Self.rowH * s), here: here) }
                y += Self.rowH * s
            }
            return y
        }
        func changes(_ y0: Float, _ draw: Bool) -> Float? {
            guard let files else { return nil }
            let end = header(p, 1, files.count == 1 ? "1 file changed" : "\(files.count) files changed", x: 0, y: y0, w: w, draw: draw)
            if draw {
                let plus = "+\(files.map(\.added).reduce(0, +))", minus = "−\(files.map(\.removed).reduce(0, +))"
                let right = cardX + w - inset - pad, mw = p.width(minus, pixels: 11.5, semibold: true) + 2 * s, pw = p.width(plus, pixels: 11.5, semibold: true) + 2 * s
                p.label(minus, UIRect(x: right - mw, y: y0, width: mw, height: 22 * s), pixels: 11.5, semibold: true, color: TerminalPalette.ansi[1])
                p.label(plus, UIRect(x: right - mw - 6 * s - pw, y: y0, width: pw, height: 22 * s), pixels: 11.5, semibold: true, color: TerminalPalette.ansi[2])
            }
            return end
        }
        let order: [(Float, Bool) -> Float?] = filesFirst ? [changes, agents] : [agents, changes]
        // Measured, then drawn.
        func layout(_ draw: Bool) -> Float {
            var y = (cardTop + 8 * s), drew = false
            for section in order {
                let at = drew ? y + 12 * s : y
                guard let end = section(at, draw) else { continue }
                if drew && draw { p.fill(UIRect(x: cardX + inset + pad, y: y + 6 * s, width: w - (inset + pad) * 2, height: max(1, s.rounded())), TerminalPalette.foreground, 0.15) }
                y = end
                drew = true
            }
            return y + 8 * s - cardTop
        }
        cardX = strip.x - w - 6 * s
        cardTop = strip.y + 6 * s
        let h = min(layout(false), strip.height - 12 * s)
        let card = UIRect(x: cardX, y: cardTop, width: w, height: h)
        cardRect = card
        PromptChangesPanel.card(p, card)
        sol_canvas_push_clip(p.canvas.raw, card.x, card.y, card.width, card.height)
        _ = layout(true)
        sol_canvas_pop_clip(p.canvas.raw)
    }
    private var cardX: Float = 0, cardTop: Float = 0

    /// A section's heading: its mark (as on the strip) and its words in capitals; where it ends.
    private func header(_ p: PanelPaint, _ mark: Int, _ words: String, x: Float, y: Float, w: Float, draw: Bool) -> Float {
        let s = p.scale, left = cardX + 14 * s
        if draw {
            let m = UIRect(x: left - 2 * s, y: y + 4 * s, width: 13 * s, height: 13 * s)
            if mark == 0 { PromptChangesPanel.sparkles(p, m, color: TerminalPalette.accent) } else { p.icon(0xE8A5, m, pixels: 10, color: TerminalPalette.accent) }
            p.label(words.uppercased(), UIRect(x: left + 17 * s, y: y, width: w - 48 * s, height: 22 * s), pixels: 10.5, semibold: true, alpha: 0.55)
        }
        return y + 22 * s
    }

    /// One agent, everything on its row's middle: its dot, its group's chip, its tab's name, and what it's doing on the right.
    private func row(_ p: PanelPaint, _ e: AgentsRunning.Entry, in row: UIRect, here: TerminalPane?) {
        let s = p.scale, isHere = e.pane === here
        if isHere { p.fill(row, TerminalPalette.accent, 0.16, radius: 6) }
        let left = row.x + 8 * s, right = row.maxX - 8 * s
        dot(e, on: p.canvas, x: left + 3.5 * s, y: row.y + row.height / 2, s: s)
        var status = e.label.replacingOccurrences(of: "…", with: "")
        if !e.tasks.isEmpty, e.hold == nil { status += " · \(e.tasks.count) running" }
        if isHere { status += " · here" }
        let sw = min(p.width(status, pixels: 12) + 2 * s, (right - left) * 0.42)
        let color: UInt32? = e.info.status == .waiting ? e.info.status.rgb : e.hold != nil ? e.rgb : nil
        p.label(status, UIRect(x: right - sw, y: row.y, width: sw, height: row.height), pixels: 12, color: color, alpha: color != nil || isHere ? 1 : 0.55)
        var x = left + 7 * s + 10 * s
        let nameEnd = right - sw - 10 * s
        if let g = e.group, !g.name.isEmpty {
            let cw = min(p.width(g.name, pixels: 10, semibold: true) + 12 * s, max(30 * s, (nameEnd - x) * 0.4))
            let chip = UIRect(x: x, y: (row.y + row.height / 2 - 8.5 * s).rounded(), width: cw, height: 17 * s)
            p.fill(chip, g.color, 0.88, radius: 5)
            let light = (0.2126 * Float((g.color >> 16) & 0xFF) + 0.7152 * Float((g.color >> 8) & 0xFF) + 0.0722 * Float(g.color & 0xFF)) / 255 > 0.6
            p.label(g.name, UIRect(x: chip.x + 6 * s, y: chip.y, width: cw - 12 * s, height: chip.height), pixels: 10, semibold: true, color: light ? 0x1A1A1A : 0xFFFFFF)
            x = chip.maxX + 7 * s
        } else if let g = e.group {
            sol_canvas_fill_ellipse(p.canvas.raw, x + 4 * s, row.y + row.height / 2, 4 * s, 4 * s, g.color, 1)
            x += 15 * s
        }
        p.label(e.title, UIRect(x: x, y: row.y, width: max(0, nameEnd - x), height: row.height), pixels: 12, semibold: isHere)
    }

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
            run()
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
    var cardShown: Bool { cardRect != nil }
    /// The window test's stand-in for the focused tab's changed files (a stand-in agent has no tracker).
    var filesForTest: [ChangedFile]?
    var noticeCount: Int { notices.count }
}
