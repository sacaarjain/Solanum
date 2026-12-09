import AppKit

// The agents and files-changed pills as a thin strip down the window's right edge (Settings › Pills go › Edge strip),
// taking 14 points from the terminals instead of covering their top right: a dot for each agent running in Solanum (in
// its state's color, ringed when it has news, half orange while what it left running runs), and under a rule, a bar
// for what the focused pane's latest prompt changed (green and red in proportion to the lines added and removed) with
// how many files. Pointing at it brings up a card with the details; clicking the dots (or below the bar) opens the
// agents' list, as the pill did, and clicking the bar opens the files-changed panel. A click puts the card away, and it
// stays away while either panel is open. News (an agent finishing
// in another tab) brings the card up by itself for a few seconds, as the pill announced it.

final class EdgeStripView: PageCanvas {
    /// The strip's own width (it also takes the gap at the terminals' right).
    static let width: CGFloat = 14
    private static let dot: CGFloat = 7
    private static let step: CGFloat = 14
    private static let countFont = NSFont.systemFont(ofSize: 9, weight: .bold)

    private let card = FrostedCard()
    private let summary = EdgeSummaryCanvas()
    private var hideSoon: DispatchWorkItem?

    override init(frame: NSRect) {
        super.init(frame: frame)
        usesCursorRects = true
        card.isHidden = true
        card.body.addSubview(summary)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var windowController: TerminalWindowController? { window?.windowController as? TerminalWindowController }
    /// The pane whose files-changed bar shows: the window's focused terminal.
    private var pane: TerminalView? { windowController?.activeTab?.focusedPane }
    private var entries: [AgentsRunning.Entry] { Config.shared.showAgentsPill ? AgentsRunning.shared.entries : [] }
    /// The focused pane's changes, when it has some to show.
    private var changes: PromptChangesController? {
        guard Config.shared.showFilesChangedPill, let pc = pane?.promptChanges, pc.active, !pc.tracker.files.isEmpty else { return nil }
        return pc
    }

    /// What it shows changed (agents, news, the focused pane's changes): redraw, and the card with it.
    func refresh() {
        guard !isHidden else { return hideSummary() }
        needsDisplay = true
        if AgentsRunning.shared.announcing != nil, !entries.isEmpty { showSummary() }
        else if hover == nil, !card.isHidden { scheduleHide() }
        if !card.isHidden { placeSummary() }
    }

    override func tip(for id: String) -> String? { nil }

    override var hover: String? {
        didSet {
            guard hover != oldValue else { return }
            if hover != nil { showSummary() } else { scheduleHide() }
        }
    }

    override func render() -> CGFloat {
        let r = bounds
        // The strip's own column, centered in its width (which takes in the gap beside the terminals).
        let cx = (r.minX + Self.width / 2 + 1).rounded()
        let list = entries
        var y: CGFloat = 12
        // Room for the dots above the files' bar.
        let room = max(0, Int((r.height - 12 - 80) / Self.step))
        let shown = list.count > room ? max(0, room - 1) : list.count
        for e in list.prefix(shown) {
            let d = NSRect(x: cx - Self.dot / 2, y: y, width: Self.dot, height: Self.dot)
            if !measuring {
                drawDot(e, in: d)
                // This tab's agent: a short tick at its left.
                if e.pane != nil, e.pane === pane { fill(NSRect(x: d.minX - 5, y: d.minY, width: 2, height: d.height), th.accent, radius: 1) }
            }
            y += Self.step
        }
        if shown < list.count {
            // The rest, as a count.
            _ = text("+\(list.count - shown)", Self.countFont, th.dimText, x: 0, y: y - 3, width: Self.width + 2, align: .center)
            y += Self.step
        }
        // The dots, together: a click opens the agents' list (as the pill did), to pick one there.
        if !list.isEmpty {
            hit(NSRect(x: 0, y: 0, width: r.width, height: y - (Self.step - Self.dot) / 2), "agents") { [weak self] in self?.openList() }
        }
        if let pc = changes {
            if !list.isEmpty {
                fill(NSRect(x: cx - 3, y: y + 2, width: 6, height: 1), th.dimText.withAlphaComponent(0.5))
                y += 11
            }
            let files = pc.tracker.files
            let added = CGFloat(files.map(\.added).reduce(0, +)), removed = CGFloat(files.map(\.removed).reduce(0, +))
            let bar = NSRect(x: cx - 1.5, y: y, width: 3, height: 38)
            if !measuring {
                let total = added + removed
                let greenH = total > 0 ? (bar.height * added / total).rounded() : bar.height
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).addClip()
                fill(NSRect(x: bar.minX, y: bar.minY, width: bar.width, height: greenH), total > 0 ? th.green : th.dimText)
                fill(NSRect(x: bar.minX, y: bar.minY + greenH, width: bar.width, height: bar.height - greenH), th.red)
                NSGraphicsContext.restoreGraphicsState()
            }
            let n = "\(files.count)"
            let tw = PageCanvas.textWidth(n, Self.countFont)
            _ = text(n, Self.countFont, th.foreground, x: (cx - tw / 2).rounded(), y: bar.maxY + 4, width: tw + 2)
            let spot = NSRect(x: 0, y: bar.minY - 4, width: r.width, height: bar.height + 22)
            hit(spot, "files") { [weak self, weak pc] in
                self?.hideSummary()
                pc?.expand()
            }
            y = spot.maxY
        }
        // Anywhere else on it: the agents' list.
        if !list.isEmpty, y < r.height {
            hit(NSRect(x: 0, y: y, width: r.width, height: r.height - y), "list") { [weak self] in self?.openList() }
        }
        return r.height
    }

    private func drawDot(_ e: AgentsRunning.Entry, in d: NSRect) {
        let color = e.info.status.color
        color.setFill()
        NSBezierPath(ovalIn: d).fill()
        // Stopped, but with background tasks running: its right half in the working color.
        if !e.tasks.isEmpty, e.info.status != .working {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: NSRect(x: d.midX, y: d.minY, width: d.width / 2, height: d.height)).addClip()
            AgentStatus.working.color.setFill()
            NSBezierPath(ovalIn: d).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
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
        card.isHidden = false
        card.refreshCard()
        placeSummary()
        summary.needsDisplay = true
    }

    /// Left of the strip, level with its top.
    private func placeSummary() {
        summary.entries = entries
        summary.here = pane
        summary.changes = changes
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
            // Still pointed at, or still announcing: it stays.
            if !self.panelOpen, self.hover != nil || (AgentsRunning.shared.announcing != nil && !self.entries.isEmpty) { return }
            self.card.isHidden = true
        }
        hideSoon = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func hideSummary() {
        hideSoon?.cancel()
        hideSoon = nil
        card.isHidden = true
    }

    /// Dev aid: what it shows, and whether the card's up.
    var devState: String {
        "edge: shown=\(!isHidden) frame=\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height)) dots=\(entries.count) files=\(changes?.tracker.files.count ?? 0) card=\(!card.isHidden)"
    }
}

/// The card beside the strip: a row for each agent (its dot, its tab, what it's doing), the news being announced at the
/// top while it is, and what the focused pane's latest prompt changed.
final class EdgeSummaryCanvas: PageCanvas {
    var entries: [AgentsRunning.Entry] = []
    weak var changes: PromptChangesController?
    /// The window's focused terminal: its agent's row is marked "here".
    weak var here: TerminalView?
    private static let hereFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let chipFont = NSFont.systemFont(ofSize: 10, weight: .bold)
    private static let font = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let headFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    private static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
    private static let rowH: CGFloat = 22

    override func render() -> CGFloat {
        let w = bounds.width
        let pad: CGFloat = 12
        var y: CGFloat = 10
        if let a = AgentsRunning.shared.announcing {
            let tint = a.note.status.color
            let band = NSRect(x: 6, y: y - 3, width: w - 12, height: Self.rowH + 2)
            fill(band, tint.withAlphaComponent(0.18), radius: 6)
            _ = text(AgentsPill.announcement(a.note, a.pane), Self.font, th.foreground, x: pad, y: y + 1, width: w - pad * 2)
            y += Self.rowH + 6
        }
        if !entries.isEmpty {
            _ = text(AgentsRunning.label(entries.map(\.info.status)).uppercased(), Self.headFont, th.dimText, x: pad, y: y, width: w - pad * 2)
            y += 18
        }
        for e in entries {
            let d = NSRect(x: pad, y: (y + Self.rowH / 2 - 3.5).rounded() - 2, width: 7, height: 7)
            if !measuring {
                e.info.status.color.setFill()
                NSBezierPath(ovalIn: d).fill()
            }
            // The one in this tab: lit, and said so.
            let isHere = e.pane != nil && e.pane === here
            if isHere { fill(NSRect(x: 6, y: y - 3, width: w - 12, height: Self.rowH), th.accent.withAlphaComponent(0.16), radius: 6) }
            var status = e.info.status.label.replacingOccurrences(of: "…", with: "")
            if !e.tasks.isEmpty { status += " · \(e.tasks.count) running" }
            if isHere { status += " · here" }
            let sw = min(PageCanvas.textWidth(status, Self.font) + 2, w * 0.4)
            _ = text(status, Self.font, e.info.status == .waiting ? e.info.status.color : isHere ? th.foreground : th.dimText,
                     x: w - pad - sw, y: y, width: sw)
            var x = d.maxX + 8
            let nameEnd = w - pad - sw - 8
            // Its group: a small chip in the group's color, as on the tab bar (a dot for an unnamed one).
            if let g = e.group, !g.name.isEmpty {
                let cw = min(PageCanvas.textWidth(g.name, Self.chipFont) + 10, max(30, (nameEnd - x) * 0.4))
                let chip = NSRect(x: x, y: (d.midY - 8).rounded(), width: cw, height: 16)
                fill(chip, g.color.withAlphaComponent(0.88), radius: 5)
                _ = text(g.name, Self.chipFont, g.color.luminance > 0.6 ? NSColor(white: 0.1, alpha: 1) : .white,
                         x: chip.minX + 5, y: chip.minY + 2, width: cw - 10)
                x = chip.maxX + 6
            } else if let g = e.group {
                fill(NSRect(x: x, y: d.midY - 4, width: 8, height: 8), g.color, radius: 4)
                x += 14
            }
            let name = e.note != nil ? "● " + e.title : e.title
            _ = text(name, isHere ? Self.hereFont : Self.font, th.foreground, x: x, y: y, width: nameEnd - x)
            y += Self.rowH
        }
        if let pc = changes {
            if !entries.isEmpty {
                line(y + 2, from: pad, to: w - pad, th.dimText.withAlphaComponent(0.25))
                y += 10
            }
            let files = pc.tracker.files
            let label = files.count == 1 ? "1 file changed" : "\(files.count) files changed"
            _ = text(label, Self.font, th.foreground, x: pad, y: y, width: w * 0.6)
            let plus = "+\(files.map(\.added).reduce(0, +))", minus = "−\(files.map(\.removed).reduce(0, +))"
            let mw = PageCanvas.textWidth(minus, Self.countFont) + 2, pw = PageCanvas.textWidth(plus, Self.countFont) + 2
            _ = text(minus, Self.countFont, th.red, x: w - pad - mw, y: y + 1, width: mw)
            _ = text(plus, Self.countFont, th.green, x: w - pad - mw - 6 - pw, y: y + 1, width: pw)
            y += Self.rowH
        }
        return y + 6
    }
}
