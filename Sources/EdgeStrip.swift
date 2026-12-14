import AppKit

// The agents and files-changed pills as a thin strip down the window's right edge (Settings › Pills go › Edge strip),
// taking 14 points from the terminals instead of covering their top right: a dot for each agent running in Solanum (in
// its state's color, ringed when it has news, half orange while what it left running runs), and under a rule, a bar
// for what the focused pane's latest prompt changed (green and red in proportion to the lines added and removed) with
// how many files and, sideways under it, the lines added and removed. Clicking the dots opens the agents' list, as the
// pill did, and clicking the bar opens the files-changed panel, each just left of the strip. News (an agent finishing
// in another tab) shows as the pill said it, one line beside that agent's dot, for a few seconds.

final class EdgeStripView: PageCanvas {
    /// The strip's own width (it also takes the gap at the terminals' right).
    static let width: CGFloat = 14
    private static let dot: CGFloat = 7
    private static let step: CGFloat = 14
    private static let countFont = NSFont.systemFont(ofSize: 9, weight: .bold)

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

    }

    required init?(coder: NSCoder) { fatalError() }

    private var windowController: TerminalWindowController? { window?.windowController as? TerminalWindowController }
    /// The pane whose files-changed bar shows: the window's focused terminal.
    private var pane: TerminalView? { windowController?.activeTab?.focusedPane }
    private var entries: [AgentsRunning.Entry] { Config.shared.showAgentsPill ? AgentsRunning.shared.entries : [] }
    /// The dots: every agent, each worker on its own, in the pill's order (a project's together).
    private var dots: [AgentsRunning.Entry] { Config.shared.showAgentsPill ? AgentsRunning.shared.all : [] }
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

    override func render() -> CGFloat {
        let r = bounds
        // The strip's own column, centered in its width (which takes in the gap beside the terminals).
        let cx = (r.minX + Self.width / 2 + 3).rounded()
        let list = dots
        var y: CGFloat = 8
        // The agents pill's mark over the dots, as the pill has it.
        if !list.isEmpty {
            if !measuring { AgentKind.claude.drawMark(in: NSRect(x: cx - 6.5, y: y, width: 13, height: 13)) }
            y += 20
        }
        // Room for the dots above the files' bar (and its mark).
        let room = max(0, Int((r.height - y - (changes == nil ? 100 : 170)) / Self.step))
        let shown = list.count > room ? max(0, room - 1) : list.count
        // As in the pill: a project's (or group's) dots together, a short line in its chip's color beside them.
        for (k, run) in AgentsPill.runs(Array(list.prefix(shown))).enumerated() {
            if k > 0 { y += 5 }
            let top = y
            for e in run.entries {
                let d = NSRect(x: cx - Self.dot / 2, y: y, width: Self.dot, height: Self.dot)
                if !measuring {
                    drawDot(e, in: d)
                    // This tab's agent: a short tick at its left.
                    if e.pane != nil, e.pane === pane { fill(NSRect(x: d.minX - 5, y: d.minY, width: 2, height: d.height), th.accent, radius: 1) }
                }
                y += Self.step
            }
            if let g = run.group {
                fill(NSRect(x: cx + Self.dot / 2 + 3, y: top, width: 2, height: y - top - (Self.step - Self.dot)), g.color.color.withAlphaComponent(0.9), radius: 1)
            }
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
            // The files-changed pill's mark over the bar, as the pill had it.
            if !measuring { symbol("doc.text.magnifyingglass", NSRect(x: cx - 7, y: y, width: 14, height: 14), th.accent, size: 10, weight: .semibold) }
            y += 20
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
            // Centered by its ink (a "1" sits right of its advance's middle), as the sideways numbers under it are.
            let tw = PageCanvas.textWidth(n, Self.countFont)
            _ = text(n, Self.countFont, th.foreground, x: cx - Self.ink(NSAttributedString(string: n, attributes: [.font: Self.countFont])).midX, y: bar.maxY + 4, width: tw + 2)
            // Under the count, sideways (read top to bottom): the lines added, then removed.
            let plus = NSAttributedString(string: "+\(Int(added))", attributes: [.font: Self.countFont, .foregroundColor: th.green])
            let minus = NSAttributedString(string: " −\(Int(removed))", attributes: [.font: Self.countFont, .foregroundColor: th.red])
            let both = NSMutableAttributedString(attributedString: plus)
            both.append(minus)
            let top = bar.maxY + 20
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
            let spot = NSRect(x: 0, y: bar.minY - 24, width: r.width, height: top + runLength + 4 - (bar.minY - 24))
            hit(spot, "files") { [weak self, weak pc] in
                self?.hideSummary()
                pc?.expand()
            }
            y = spot.maxY
        }
        return r.height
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

    /// Dev aid: what it shows, and whether the card's up.
    var devState: String {
        "edge: shown=\(!isHidden) frame=\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height)) dots=\(dots.count) files=\(changes?.tracker.files.count ?? 0) card=\(!card.isHidden) notes=\(notices.filter { !$0.card.isHidden }.count) announcing=\(AgentsRunning.shared.announcing != nil) hover=\(hover ?? "-")"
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
