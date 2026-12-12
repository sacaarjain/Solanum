import CCanvas
import Foundation
import WinSDK

// The Agents side of the left sidebar, as on the Mac (AgentRail.swift there): its Files | Agents switch is on the
// sidebar's title row. It follows the tab shown, as the file tree follows its terminal. A project's tab shows the
// project: its Lead and what it's waiting on, each worker with what it has changed (or how long it's been going), what
// it's doing (its latest tool call, or ready to review and whether it merges cleanly, or waiting for you), what it left
// running, its Diff, Merge and Discard, and the project's other tabs. Any other tab shows its own agent and offers to
// make it a project. A click goes to that tab.
//
// The words are Core's (AgentRailStatus, AgentHold); the projects are ProjectBook's; Diff, Merge and Discard run the
// Lead's tools through Projects.call, as if the Lead had called them.

final class AgentRail {
    var invalidate: () -> Void = {}
    /// A question over the window (Discard asks first).
    var ask: (DialogModel) -> Void = { _ in }
    /// A worker's changes (worker_diff's reply), shown as a page in the tab you're in.
    var showDiff: (_ text: String, _ name: String) -> Void = { _, _ in }

    /// What the engine runs for "New Project Here" on a plain tab: Claude Code started there, able to start workers (the
    /// Mac's Projects.newProjectHere). Not an MCP tool, but Solanum's own action, through Projects.call like the rest.
    static let newProjectTool = "new_project_here"

    private var hits: [(rect: UIRect, id: String, run: (() -> Void)?)] = []
    private(set) var hover: String?
    private var area: UIRect?
    private var scrollY: Float = 0
    private var maxScrollY: Float = 0
    /// Replies from its buttons (a merge's, a discard's), under the worker's row (or the New Project button) for a while.
    private var replies: [String: (text: String, failed: Bool, at: Date)] = [:]
    /// Calls still under way, by what they're for.
    private var calling: Set<String> = []
    private static let replyTime: TimeInterval = 20

    /// For tests: each row's status, by its id, as last drawn.
    private(set) var statuses: [String: String] = [:]

    // MARK: Drawing

    private struct Paint {
        let p: PanelPaint
        var s: Float { p.scale }
        var fg: UInt32 { TerminalPalette.foreground }
        let measuring: Bool

        func text(_ t: String, _ r: UIRect, pixels: Float, semibold: Bool = false, color: UInt32? = nil, alpha: Float = 1) {
            guard !measuring, r.width > 0 else { return }
            p.label(t, r, pixels: pixels, semibold: semibold, color: color, alpha: alpha)
        }
    }

    /// The rail for `active` (the left column's tab), drawn in `area` of `window`.
    func draw(on canvas: Canvas, area: UIRect, scale: Float, window: TerminalWindow, active: TerminalPane?) {
        hits = []
        statuses = [:]
        self.area = area
        let paint = Paint(p: PanelPaint(canvas: canvas, scale: scale), measuring: false)
        sol_canvas_push_clip(canvas.raw, area.x, area.y, area.width, area.height)
        let full = render(paint, area: area, top: area.y - scrollY, window: window, active: active)
        sol_canvas_pop_clip(canvas.raw)
        maxScrollY = max(0, full - area.height)
        if scrollY > maxScrollY { scrollY = maxScrollY }
        drawTip(paint.p, within: area)
    }

    private func hit(_ r: UIRect, _ id: String, _ run: (() -> Void)?) {
        guard let area, let shown = r.intersection(area) else { return }
        hits.append((shown, id, run))
    }

    /// Its contents from `top`: their height.
    private func render(_ d: Paint, area: UIRect, top: Float, window: TerminalWindow, active: TerminalPane?) -> Float {
        let s = d.s
        var y = top + 8 * s
        guard let active else { return 0 }
        if let p = ProjectBook.project(of: active) ?? ProjectBook.project(for: active.group) {
            return project(d, p, y: y, area: area, window: window, active: active) + 8 * s - top
        }

        // Not a project's tab: its own agent, if one's running, and the offer to make it a project.
        let pad = 12 * s
        let agent = active.agentShown.flatMap { $0.status == .failed ? nil : $0 }
        if let agent {
            y = section(d, "THIS TAB", y: y, area: area)
            let hold = active.hold
            let status = hold?.label ?? agent.status.label
            y = row(d, id: "agent", name: active.tabTitle, right: nil, status: status, tint: hold.map { .hold($0) } ?? .status(agent.status),
                    mark: agent.kind, tasks: AgentsRunning.shared.tasks(of: active), y: y, area: area, current: true) { [weak self] in self?.go(active) }
            y += 6 * s
        }
        y += 8 * s
        let note = agent == nil
            ? "This tab isn't a project. Start one here: Claude Code in this tab can then hand pieces of your request to workers in tabs beside it, and they show here."
            : "This tab isn't a project. Ask Claude Code here to split the work, or start a new project: its workers show here."
        y += paragraph(d, note, x: area.x + pad + 4 * s, y: y, width: area.width - pad * 2 - 8 * s) + 12 * s
        let label = "New Project Here", bw = d.p.width(label, pixels: 12, semibold: true) + 40 * s
        let b = UIRect(x: area.x + pad + 4 * s, y: y, width: bw, height: 26 * s)
        if !d.measuring {
            d.p.fill(b, TerminalPalette.accent, hover == "new" ? 0.26 : 0.16, radius: 6)
            PromptChangesPanel.sparkles(d.p, UIRect(x: b.x + 10 * s, y: b.y + 6 * s, width: 14 * s, height: 14 * s), color: TerminalPalette.accent)
            d.text(label, UIRect(x: b.x + 30 * s, y: b.y, width: bw - 34 * s, height: b.height), pixels: 12, semibold: true, color: TerminalPalette.accent)
        }
        hit(b, "new") { [weak self] in self?.call(AgentRail.newProjectTool, [:], for: active, key: "new") }
        y += 26 * s + 8 * s
        y = replyLines(d, "new", x: area.x + pad + 4 * s, y: y, width: area.width - pad * 2 - 8 * s) + 6 * s
        let elsewhere = AgentsRunning.shared.entries.filter { $0.pane !== active }.count
        if elsewhere > 0 {
            y += paragraph(d, "\(elsewhere) more running in other tabs: the agents pill lists them.", x: area.x + pad + 4 * s, y: y,
                           width: area.width - pad * 2 - 8 * s) + 4 * s
        }
        return y + 8 * s - top
    }

    private func section(_ d: Paint, _ title: String, y: Float, area: UIRect) -> Float {
        let s = d.s
        d.text(title, UIRect(x: area.x + 14 * s, y: y + 4 * s, width: area.width - 28 * s, height: 16 * s), pixels: 10, semibold: true, alpha: 0.5)
        return y + 22 * s
    }

    private func paragraph(_ d: Paint, _ text: String, x: Float, y: Float, width: Float) -> Float {
        let units = Array(text.utf16)
        return sol_canvas_paragraph(d.p.canvas.raw, x, y, max(width, 1), units, Int32(units.count), 11.5 * d.s, 0, d.fg, 0.5, d.measuring ? 1 : 0)
    }

    private func project(_ d: Paint, _ p: ProjectInfo, y y0: Float, area: UIRect, window: TerminalWindow, active: TerminalPane) -> Float {
        let s = d.s, pad = 12 * s, x0 = area.x
        var y = y0
        let tabs = window.allPanes.filter { p.group != nil && $0.group === p.group }
        let workers = p.workers
        // The project: its name (in its group's color, as on its chip) and where it is.
        if !d.measuring, let g = p.group {
            sol_canvas_fill_ellipse(d.p.canvas.raw, x0 + pad + 6 * s, y + 9 * s, 4 * s, 4 * s, g.color.rgb, 1)
        }
        d.text(p.name, UIRect(x: x0 + pad + 16 * s, y: y, width: area.width - pad * 2 - 16 * s, height: 18 * s), pixels: 13, semibold: true)
        y += 19 * s
        let count = " · \(workers.count) worker\(workers.count == 1 ? "" : "s")"
        let home = ProcessInfo.processInfo.environment["USERPROFILE"]
        let folder = WindowText.crumbs(p.folder, home: home).suffix(3).joined(separator: AnyPath.isUnix(p.folder) ? "/" : "\\")
        d.text(folder + count, UIRect(x: x0 + pad + 16 * s, y: y, width: area.width - pad * 2 - 16 * s, height: 16 * s), pixels: 11.5, alpha: 0.5)
        y += 18 * s

        y = section(d, "LEAD", y: y, area: area)
        if let lead = p.lead {
            let asking = workers.compactMap { w in w.pane?.agentShown?.status == .waiting ? w.name : nil }
            let (text, tint) = AgentRailStatus.lead(status: lead.agentShown?.status, asking: asking, hold: lead.hold, pending: p.pending.count)
            y = row(d, id: "lead", name: "Lead", right: nil, status: text, tint: tint, mark: lead.agentShown?.kind,
                    tasks: AgentsRunning.shared.tasks(of: lead), y: y, area: area, current: lead === active) { [weak self] in self?.go(lead) }
        }

        if !workers.isEmpty {
            y = section(d, "WORKERS", y: y, area: area)
            for w in workers {
                let pane = w.pane
                let (text, tint) = AgentRailStatus.worker(.init(exited: pane == nil, starting: pane.map { $0.pendingCommand != nil || $0.shellProcessID == 0 } ?? false,
                                                                status: pane?.agentShown?.status, activity: w.live.activity, hold: pane?.hold,
                                                                commits: w.live.commits, uncommitted: w.live.uncommitted, lastMerge: w.lastMerge))
                let right: [(String, UInt32)] = w.live.added + w.live.removed > 0
                    ? [("+\(w.live.added)", TerminalPalette.ansi[2]), (" −\(w.live.removed)", TerminalPalette.ansi[1])]
                    : [(AgentRailStatus.elapsed(w.started), TerminalPalette.mix(TerminalPalette.foreground, TerminalPalette.background, 0.5))]
                y = row(d, id: "worker.\(w.name)", name: w.name, right: right, status: text, tint: tint, mark: pane?.agentShown?.kind,
                        tasks: pane.map { AgentsRunning.shared.tasks(of: $0) } ?? [], y: y, area: area, current: pane === active) { [weak self] in
                    if let pane { self?.go(pane) }
                }
                y = buttons(d, w, lead: p.lead, y: y, area: area)
            }
        }

        // The project's other tabs.
        let rest = tabs.filter { t in t !== p.lead && !workers.contains { $0.pane === t } }
        if !rest.isEmpty {
            y = section(d, "TABS", y: y, area: area)
            for t in rest {
                let id = "tab.\(t.id)"
                let r = UIRect(x: x0 + pad - 4 * s, y: y, width: area.width - pad * 2 + 8 * s, height: 24 * s)
                markCurrent(d, r, current: t === active, hovered: hover == id)
                // Its name centered on its icon, as the rows above center theirs on their dots.
                if !d.measuring { d.p.icon(EditorItem.Glyph.terminal, UIRect(x: x0 + pad, y: y, width: 14 * s, height: r.height), pixels: 10, alpha: 0.55) }
                d.text(t.tabTitle, UIRect(x: x0 + pad + 20 * s, y: y, width: area.width - pad * 2 - 24 * s, height: r.height), pixels: 11.5)
                statuses[id] = t.tabTitle
                hit(r, id) { [weak self] in self?.go(t) }
                y += 26 * s
            }
        }
        return y
    }

    /// The tab the window shows: its row lit.
    private func markCurrent(_ d: Paint, _ r: UIRect, current: Bool, hovered: Bool) {
        guard !d.measuring else { return }
        if current {
            d.p.fill(r, TerminalPalette.accent, TerminalPalette.isDark ? 0.18 : 0.13, radius: 6)
        } else if hovered {
            d.p.fill(r, d.fg, 0.07, radius: 6)
        }
    }

    /// A row: its dot (a ring while it waits on something) and its agent's mark and name, what's on the right (lines
    /// changed, or how long), its state under them, then what it left running. The y after it.
    private func row(_ d: Paint, id: String, name: String, right: [(String, UInt32)]?, status: String, tint: AgentRailStatus.Tint, mark: AgentKind?,
                     tasks: [AgentTask], y y0: Float, area: UIRect, current: Bool, go: @escaping () -> Void) -> Float {
        let s = d.s, pad = 12 * s, x0 = area.x, w = area.width
        // The same one started several times is one line ("4× …"), long paths cut to their last part (TaskLines).
        let lines = TaskLines.group(tasks.map { ($0.shown, $0.started) }).map { $0.shown() }
        let h = (40 + Float(lines.count) * 15) * s
        let r = UIRect(x: x0 + pad - 4 * s, y: y0, width: w - pad * 2 + 8 * s, height: h)
        markCurrent(d, r, current: current, hovered: hover == id)
        statuses[id] = status
        if !d.measuring {
            let cx = x0 + pad + 5.5 * s, cy = y0 + 13.5 * s
            switch tint {
            case .hold(let hold): hold.drawRing(on: d.p.canvas, x: cx, y: cy, d: 7 * s, scale: s)
            case .status(let st): sol_canvas_fill_ellipse(d.p.canvas.raw, cx, cy, 3.5 * s, 3.5 * s, st.rgb, 1)
            case .dim: sol_canvas_fill_ellipse(d.p.canvas.raw, cx, cy, 3.5 * s, 3.5 * s, d.fg, 0.35)
            }
        }
        var rightW: Float = 0
        if let right {
            rightW = right.reduce(0) { $0 + d.p.width($1.0, pixels: 11, semibold: true) }
            var x = x0 + w - pad - rightW
            for (t, c) in right {
                let tw = d.p.width(t, pixels: 11, semibold: true)
                d.text(t, UIRect(x: x, y: y0 + 4 * s, width: tw + 2 * s, height: 18 * s), pixels: 11, semibold: true, color: c)
                x += tw
            }
        }
        // Its agent's mark (Claude, Codex, Antigravity…) after the dot, the name after it.
        var nameX = x0 + pad + 16 * s
        if let mark {
            if !d.measuring { AgentMarks.draw(mark, on: d.p.canvas, in: UIRect(x: nameX, y: y0 + 7 * s, width: 13 * s, height: 13 * s), scale: s) }
            nameX += 18 * s
        }
        d.text(name, UIRect(x: nameX, y: y0 + 4 * s, width: max(x0 + w - pad - nameX - rightW - 6 * s, 0), height: 19 * s), pixels: 12.5, semibold: true)
        let tintColor: UInt32? = {
            switch tint {
            case .status(.waiting): return AgentStatus.waiting.rgb
            default: return nil
            }
        }()
        d.text(status, UIRect(x: x0 + pad + 16 * s, y: y0 + 20 * s, width: w - pad * 2 - 16 * s, height: 17 * s), pixels: 11.5,
               color: tintColor, alpha: tintColor == nil ? 0.55 : 0.95)
        var ty = y0 + 37 * s
        for l in lines {
            d.text(l, UIRect(x: x0 + pad + 16 * s, y: ty, width: w - pad * 2 - 16 * s, height: 15 * s), pixels: 10.5, alpha: 0.5)
            ty += 15 * s
        }
        hit(r, id, go)
        return y0 + h + 2 * s
    }

    /// A worker's Diff, Merge and Discard, under its row, and the last one's reply under them.
    private func buttons(_ d: Paint, _ w: WorkerInfo, lead: TerminalPane?, y y0: Float, area: UIRect) -> Float {
        let s = d.s
        var x = area.x + 12 * s + 16 * s
        let y = y0 - 4 * s
        for (title, tool, kind) in [("Diff", "worker_diff", "diff"), ("Merge", "merge_worker", "merge"), ("Discard", "discard_worker", "discard")] {
            let id = "\(kind).\(w.name)"
            let busy = calling.contains(id)
            let bw = d.p.width(title, pixels: 11, semibold: true) + 16 * s
            let r = UIRect(x: x, y: y, width: bw, height: 20 * s)
            if !d.measuring {
                d.p.fill(r, d.fg, hover == id ? 0.12 : 0.06, radius: 5)
                d.text(title, UIRect(x: r.x + 8 * s, y: r.y, width: bw - 8 * s, height: r.height), pixels: 11, semibold: true,
                       color: kind == "discard" ? TerminalPalette.ansi[1] : nil, alpha: busy ? 0.4 : 0.85)
            }
            hit(r, id) { [weak self] in
                guard let self, let lead, !busy else { return }
                if kind == "discard" {
                    let joined = w.joined
                    self.ask(DialogModel(title: joined ? "Let \(w.name) go?" : "Discard \(w.name)?",
                                         message: joined ? "It leaves the project and keeps its own folder and branch."
                                             : "Its tab closes, and its worktree and branch, with any work not merged, are removed.",
                                         primary: joined ? "Let Go" : "Discard") { [weak self] in
                        self?.call(tool, ["name": w.name], for: lead, key: w.name, busy: id)
                    })
                } else {
                    self.call(tool, ["name": w.name], for: lead, key: w.name, busy: id, diff: kind == "diff" ? w.name : nil)
                }
            }
            x += bw + 6 * s
        }
        return replyLines(d, w.name, x: area.x + 28 * s, y: y + 24 * s, width: area.width - 40 * s) + 4 * s
    }

    /// The reply to the last call for `key`, a few lines of it, while it's fresh. The y after it.
    private func replyLines(_ d: Paint, _ key: String, x: Float, y: Float, width: Float) -> Float {
        guard let r = replies[key], Date().timeIntervalSince(r.at) < Self.replyTime else { return y }
        let lines = r.text.split(separator: "\n", omittingEmptySubsequences: true).prefix(3)
        var ly = y
        for l in lines {
            d.text(String(l), UIRect(x: x, y: ly, width: width, height: 15 * d.s), pixels: 11, color: r.failed ? TerminalPalette.ansi[1] : nil,
                   alpha: r.failed ? 0.9 : 0.6)
            ly += 15 * d.s
        }
        return ly
    }

    // MARK: Actions

    private func go(_ pane: TerminalPane) {
        AgentsRunning.shared.go(to: pane)
        invalidate()
    }

    /// Runs one of the Lead's tools (or New Project Here's), its reply shown under `key`'s row; a diff as a page.
    private func call(_ tool: String, _ args: [String: Any], for pane: TerminalPane, key: String, busy: String? = nil, diff: String? = nil) {
        let busyID = busy ?? key
        calling.insert(busyID)
        invalidate()
        Projects.call(tool, args, for: pane) { [weak self] reply, failed in
            guard let self else { return }
            self.calling.remove(busyID)
            if let diff, !failed {
                self.replies[key] = nil
                self.showDiff(reply, diff)
            } else {
                self.replies[key] = (reply, failed, Date())
            }
            self.invalidate()
        }
    }

    // MARK: Mouse

    func contains(x: Float, y: Float) -> Bool { area?.contains(x, y) ?? false }

    /// A move, press or release over it. True when it took it.
    func mouse(_ message: UINT, x: Float, y: Float) -> Bool {
        let inside = contains(x: x, y: y)
        let over = inside ? hits.last(where: { $0.rect.contains(x, y) })?.id : nil
        if over != hover { hover = over; invalidate() }
        guard inside else { return false }
        if message == Win.WM_LBUTTONUP, let h = hits.last(where: { $0.rect.contains(x, y) }), let run = h.run { run() }
        return true
    }

    func leave() {
        if hover != nil { hover = nil; invalidate() }
    }

    func wantsHand(x: Float, y: Float) -> Bool { hits.last { $0.rect.contains(x, y) && $0.run != nil } != nil }

    func wheel(x: Float, y: Float, delta: Float) -> Bool {
        guard contains(x: x, y: y) else { return false }
        scrollY = min(max(0, scrollY - delta), maxScrollY)
        invalidate()
        return true
    }

    // MARK: Tips

    private func tip(_ id: String) -> String? {
        if id.hasPrefix("worker.") { return "Go to this worker's tab" }
        if id == "lead" || id == "agent" || id.hasPrefix("tab.") { return "Go to this tab" }
        if id.hasPrefix("diff.") { return "Its changes, as a page here" }
        if id.hasPrefix("merge.") { return "Merge its branch into the Lead's checkout" }
        if id.hasPrefix("discard.") { return "Stop it and throw its work away" }
        if id == "new" { return "Start Claude Code here, able to start workers" }
        return nil
    }

    private func drawTip(_ p: PanelPaint, within bounds: UIRect) {
        guard let hover, let text = tip(hover), let r = hits.last(where: { $0.id == hover })?.rect else { return }
        PromptChangesPanel.drawTip(p, text, under: r, within: bounds)
    }

    // MARK: For tests

    var testHits: [String] { hits.map(\.id) }
    func replyForTest(_ key: String) -> String? { replies[key]?.text }
    func testRect(_ id: String) -> UIRect? { hits.last { $0.id == id }?.rect }
}
