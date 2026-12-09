import AppKit

// The agents and files-changed pills as a thin strip down the window's right edge (Settings › Pills go › Edge strip),
// taking 14 points from the terminals instead of covering their top right: a dot for each agent running in Solanum (in
// its state's color, ringed when it has news, half orange while what it left running runs), and under a rule, a bar
// for what the focused pane's latest prompt changed (green and red in proportion to the lines added and removed) with
// how many files. Pointing at it brings up a card with the details; clicking the dots (or below the bar) opens the
// agents' list, as the pill did, and clicking the bar opens the files-changed panel. A click puts the card away, and it
// stays away while either panel is open. News (an agent finishing
// in another tab) shows as the pill said it, one line beside that agent's dot, for a few seconds.

final class EdgeStripView: PageCanvas {
    /// The strip's own width (it also takes the gap at the terminals' right).
    static let width: CGFloat = 14
    private static let dot: CGFloat = 7
    private static let step: CGFloat = 14
    private static let countFont = NSFont.systemFont(ofSize: 9, weight: .bold)

    private let card = FrostedCard()
    private let summary = EdgeSummaryCanvas()
    /// News (an agent finishing, or asking something, in another tab): the pill's one line, beside that agent's dot.
    private let noteCard = FrostedCard()
    private let notePill = AgentsPill()
    private var hideSoon: DispatchWorkItem?

    override init(frame: NSRect) {
        super.init(frame: frame)
        usesCursorRects = true
        card.isHidden = true
        card.body.addSubview(summary)
        noteCard.isHidden = true
        noteCard.body.addSubview(notePill)
        notePill.usesCursorRects = true
        notePill.autoresizingMask = [.width, .height]
        notePill.onClick = { [weak self] in
            self?.noteCard.isHidden = true
            if let a = AgentsRunning.shared.announcing { AgentsRunning.shared.go(to: a.pane) }
        }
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
        if !card.isHidden { placeSummary() }
        showNote()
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
        let cx = (r.minX + Self.width / 2 + 3).rounded()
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
        noteCard.isHidden = true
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
            // Still pointed at: it stays. Gone, news being announced comes back as its line.
            if !self.panelOpen, self.hover != nil { return }
            self.card.isHidden = true
            self.showNote()
        }
        hideSoon = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// The news, while it's announced and nothing else is up (the card, a panel): one line beside its agent's dot.
    private func showNote() {
        guard let root = superview, !isHidden, let a = AgentsRunning.shared.announcing, card.isHidden, !panelOpen else {
            noteCard.isHidden = true
            return
        }
        if noteCard.superview !== root || root.subviews.last !== noteCard { root.addSubview(noteCard, positioned: .above, relativeTo: nil) }
        let i = entries.firstIndex { $0.pane === a.pane } ?? 0
        let dotMid = 12 + CGFloat(i) * Self.step + Self.dot / 2
        let w = min(notePill.preferredWidth, 360)
        noteCard.frame = NSRect(x: frame.minX - w - 6, y: (frame.minY + dotMid - AgentsPill.height / 2).rounded(), width: w, height: AgentsPill.height)
        noteCard.isHidden = false
        noteCard.refreshCard()
        notePill.needsDisplay = true
    }

    func hideSummary() {
        hideSoon?.cancel()
        hideSoon = nil
        card.isHidden = true
        if isHidden || panelOpen { noteCard.isHidden = true }
    }

    /// Dev aid: what it shows, and whether the card's up.
    var devState: String {
        "edge: shown=\(!isHidden) frame=\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height)) dots=\(entries.count) files=\(changes?.tracker.files.count ?? 0) card=\(!card.isHidden) note=\(!noteCard.isHidden) announcing=\(AgentsRunning.shared.announcing != nil) hover=\(hover ?? "-")"
    }
}

/// The card beside the strip: a row for each agent (its dot, its tab, what it's doing), the news being announced at the
/// top while it is, and what the focused pane's latest prompt changed.
final class EdgeSummaryCanvas: PageCanvas {
    var entries: [AgentsRunning.Entry] = []
    weak var changes: PromptChangesController?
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
        if !entries.isEmpty {
            let head = NSRect(x: left, y: y, width: right - left, height: 20)
            _ = text(AgentsRunning.label(entries.map(\.info.status)).uppercased(), Self.headFont, th.dimText,
                     x: left, y: AtlassianHeader.textY(Self.headFont, in: head), width: head.width)
            y = head.maxY + 2
        }
        for e in entries {
            let row = NSRect(x: Self.inset, y: y, width: w - Self.inset * 2, height: Self.rowH)
            drawRow(e, in: row, left: left, right: right)
            y = row.maxY
        }
        if let pc = changes {
            if !entries.isEmpty {
                y += 6
                line(y, from: left, to: right, th.dimText.withAlphaComponent(0.25))
                y += 6
            }
            let row = NSRect(x: Self.inset, y: y, width: w - Self.inset * 2, height: Self.rowH)
            let ty = AtlassianHeader.textY(Self.font, in: row), cy = AtlassianHeader.textY(Self.countFont, in: row)
            let files = pc.tracker.files
            _ = text(files.count == 1 ? "1 file changed" : "\(files.count) files changed", Self.font, th.foreground, x: left, y: ty, width: (right - left) * 0.6)
            let plus = "+\(files.map(\.added).reduce(0, +))", minus = "−\(files.map(\.removed).reduce(0, +))"
            let mw = PageCanvas.textWidth(minus, Self.countFont) + 2, pw = PageCanvas.textWidth(plus, Self.countFont) + 2
            _ = text(minus, Self.countFont, th.red, x: right - mw, y: cy, width: mw)
            _ = text(plus, Self.countFont, th.green, x: right - mw - 6 - pw, y: cy, width: pw)
            y = row.maxY
        }
        return y + 8
    }

    /// One agent, everything on its row's middle: its dot (ringed with news), its group's chip, its tab's name, and
    /// what it's doing on the right.
    private func drawRow(_ e: AgentsRunning.Entry, in row: NSRect, left: CGFloat, right: CGFloat) {
        let isHere = e.pane != nil && e.pane === here
        if isHere { fill(row, th.accent.withAlphaComponent(0.16), radius: 6) }
        let ty = AtlassianHeader.textY(Self.font, in: row)
        let d = NSRect(x: left, y: (row.midY - 3.5).rounded(), width: 7, height: 7)
        if !measuring {
            e.info.status.color.setFill()
            NSBezierPath(ovalIn: d).fill()
            if e.note != nil {
                e.info.status.color.withAlphaComponent(0.5).setStroke()
                let ring = NSBezierPath(ovalIn: d.insetBy(dx: -2.5, dy: -2.5))
                ring.lineWidth = 1.5
                ring.stroke()
            }
        }
        var status = e.info.status.label.replacingOccurrences(of: "…", with: "")
        if !e.tasks.isEmpty { status += " · \(e.tasks.count) running" }
        if isHere { status += " · here" }
        let sw = min(PageCanvas.textWidth(status, Self.font) + 2, (right - left) * 0.42)
        let statusColor = e.info.status == .waiting ? e.info.status.color : isHere ? th.foreground : th.dimText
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
