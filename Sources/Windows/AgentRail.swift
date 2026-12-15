import CCanvas
import Foundation
import WinSDK

// The Agents side of the left sidebar, as on the Mac (AgentRail.swift there): its Files | Agents switch is on the
// sidebar's title row. It follows the tab shown, as the file tree follows its terminal. A project's tab shows the
// project: its Lead and what it's waiting on, each worker with what it has changed (or how long it's been going), what
// it's doing (its latest tool call, or ready to review and whether it merges cleanly, or waiting for you), what it left
// running, and the project's other tabs. Any other tab shows its own agent and offers to
// make it a project. A click goes to that tab.
//
// The words are Core's (AgentRailStatus, AgentHold); the projects are ProjectBook's.

final class AgentRail {
    var invalidate: () -> Void = {}

    /// What the engine runs for "New Project Here" on a plain tab: Claude Code started there, able to start workers (the
    /// Mac's Projects.newProjectHere). Not an MCP tool, but Solanum's own action, through Projects.call like the rest.
    static let newProjectTool = "new_project_here"

    private var hits: [(rect: UIRect, id: String, run: (() -> Void)?)] = []
    private(set) var hover: String?
    private var area: UIRect?
    private var scrollY: Float = 0
    private var maxScrollY: Float = 0
    /// The replies to what its buttons asked for, under the button (New Project Here's) for a while.
    private var replies: [String: (text: String, failed: Bool, at: Date)] = [:]
    private static let replyTime: TimeInterval = 20

    /// For tests: each row's status, by its id, as last drawn.
    private(set) var statuses: [String: String] = [:]
    /// Rows lit for the user (highlight_tab), by id, as last drawn: their tips say the whole note, and who asked.
    private(set) var litNotes: [String: TabAttention] = [:]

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
        litNotes = [:]
        showsOpened = false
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
            let end = project(d, p, y: y, area: area, window: window, active: active)
            return newWorkerButton(d, p, y: end, top: top, area: area, window: window) + 8 * s - top
        }

        // Not a project's tab: its own agent, if one's running, and the offer to make it a project.
        let pad = 12 * s
        let agent = active.agentShown.flatMap { $0.status == .failed ? nil : $0 }
        // Opened by an agent: that agent first, with the tabs it opened (this one lit).
        if let by = Self.opener(of: active), by !== active {
            y = section(d, "OPENED BY", y: y, area: area)
            let a = by.agentShown
            y = row(d, id: "opener", name: by.tabTitle, right: nil, status: a.map { by.hold?.label ?? $0.status.label } ?? "Its agent isn't running",
                    tint: a.map { st in by.hold.map { .hold($0) } ?? .status(st.status) } ?? .dim, mark: a?.kind,
                    tasks: AgentsRunning.shared.tasks(of: by), y: y, area: area, current: false) { [weak self] in self?.go(by) }
            y = openedRows(d, by, y: y, area: area, active: active) + 6 * s
            // Not a place to start a project from: that's its agent's tab.
            if agent == nil { return y + 8 * s - top }
        }
        if let agent {
            y = section(d, "THIS TAB", y: y, area: area)
            let hold = active.hold
            let status = hold?.label ?? agent.status.label
            y = row(d, id: "agent", name: active.tabTitle, right: nil, context: context(of: active, session: nil), status: status,
                    tint: hold.map { .hold($0) } ?? .status(agent.status),
                    mark: agent.kind, tasks: AgentsRunning.shared.tasks(of: active), y: y, area: area, current: true) { [weak self] in self?.go(active) }
            y = openedRows(d, active, y: y, area: area, active: active)
            y += 6 * s
        } else if !ProjectBook.opened(by: active).isEmpty {
            // Tabs opened from here by an agent that's since ended.
            y = section(d, "TABS OPENED FROM HERE", y: y, area: area)
            for t in ProjectBook.opened(by: active) { y = openedRow(d, t, y: y, area: area, indent: 0, active: active) }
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
        // The New project sheet first (its folder, name and the workers' settings), as on the Mac; it starts the project.
        hit(b, "new") { [weak window, weak active] in
            guard let window, let active else { return }
            Projects.newProjectHere(window, pane: active)
        }
        y += 26 * s + 8 * s
        y = replyLines(d, "new", x: area.x + pad + 4 * s, y: y, width: area.width - pad * 2 - 8 * s) + 6 * s
        let elsewhere = AgentsRunning.shared.entries.filter { $0.pane !== active }.count
        if elsewhere > 0 {
            y += paragraph(d, "\(elsewhere) more running in other tabs: the agents pill lists them.", x: area.x + pad + 4 * s, y: y,
                           width: area.width - pad * 2 - 8 * s) + 4 * s
        }
        if active.sshArguments == nil, let folder = Projects.folder(of: active) {
            y = oldWorktreesLine(d, folder: folder, y: y + 4 * s, area: area, window: window)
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
            y = row(d, id: "lead", name: "Lead", right: nil, context: context(of: lead, session: p.leadSession), status: text, tint: tint,
                    mark: lead.agentShown?.kind,
                    tasks: AgentsRunning.shared.tasks(of: lead), y: y, area: area, current: lead === active) { [weak self] in self?.go(lead) }
            y = openedRows(d, lead, y: y, area: area, active: active)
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
                // Its branch (yellow): its own worktree's; else it works in the Lead's folder (blue), on the files it keeps to.
                let chip: Chip = w.worktree.map { Chip(label: $0.branch, tint: Self.branchTint, glyph: 0xE8D4) }
                    ?? Chip(label: "Lead's folder" + (w.claims.isEmpty ? "" : " · " + w.claims.joined(separator: ", ")), tint: Self.sharedTint, glyph: 0xE8A9)
                y = row(d, id: "worker.\(w.name)", name: w.name, right: right, context: context(of: pane, session: w.session), chip: chip,
                        status: text, tint: tint, mark: pane?.agentShown?.kind,
                        tasks: pane.map { AgentsRunning.shared.tasks(of: $0) } ?? [], y: y, area: area, current: pane === active, lit: pane?.attention) { [weak self] in
                    if let pane { self?.go(pane) }
                }
                if let pane { y = openedRows(d, pane, y: y, area: area, active: active) }
                y += 4 * s
            }
        }

        // The project's other tabs.
        // (Not ones listed under the agent that opened them.)
        let listed = [p.lead].compactMap { $0 } + workers.compactMap(\.pane)
        let rest = tabs.filter { t in
            t !== p.lead && !workers.contains { $0.pane === t } && !(Self.opener(of: t).map { o in listed.contains { $0 === o } } ?? false)
        }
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
        if p.lead?.sshArguments == nil { y = oldWorktreesLine(d, folder: p.folder, y: y + 4 * s, area: area, window: window) }
        return y
    }

    /// "+ New worker", at the foot of what shows (or under the rows, when they're longer), as on the Mac: the New worker
    /// sheet for the project. The y after it.
    private func newWorkerButton(_ d: Paint, _ p: ProjectInfo, y y0: Float, top: Float, area: UIRect, window: TerminalWindow) -> Float {
        guard let lead = p.lead, lead.sshArguments == nil else { return y0 }
        let s = d.s, h = (28 * s).rounded(), x = area.x + 10 * s
        // Kept at the bottom of the rail while the rows above leave room.
        let y = max(y0 + 16 * s, area.maxY - h - 10 * s)
        let r = UIRect(x: x, y: y, width: area.width - 20 * s, height: h)
        if !d.measuring {
            d.p.fill(r, d.fg, hover == "addWorker" ? 0.13 : 0.07, radius: 6)
            sol_canvas_stroke_rounded(d.p.canvas.raw, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 6 * s, d.fg, 0.12, 1)
            let label = "+ New worker", w = d.p.width(label, pixels: 12, semibold: true)
            d.text(label, UIRect(x: r.x + (r.width - w) / 2, y: r.y, width: w + 2, height: r.height), pixels: 12, semibold: true)
        }
        hit(r, "addWorker") { [weak window, weak lead] in
            guard let window, let lead else { return }
            ProjectSheetsWindows.addWorker(to: lead, in: window)
        }
        return y + h + 2 * s
    }

    // MARK: Old worktrees

    /// The repository's worktrees no one's in: no worker has it, no tab's shell is in it, and it isn't the main checkout
    /// (left by a project that ended, or made by hand). Read in the background as the rail's drawn, when the last read
    /// is a minute old or another folder's (or at once after a clean-up). `main` is the main checkout; paths are git's.
    private var worktreesRead: (folder: String, main: String, old: [GitWorktree], at: Date)?
    private var readingWorktrees = false

    private func readWorktrees(_ folder: String, fresh: Bool = false) {
        guard !readingWorktrees else { return }
        if !fresh, let r = worktreesRead, r.folder == folder, Date().timeIntervalSince(r.at) < 60 { return }
        readingWorktrees = true
        let script = "git rev-parse --show-toplevel >/dev/null 2>&1 || exit 3\n\(GitWorktree.script)"
        GitPlace(dir: folder, remote: nil).run(script, timeout: 30) { [weak self] status, out, _ in
            let all = status == 0 ? GitWorktree.parse(out) : []
            TerminalWindow.onAnyWindowThread {
                guard let self else { return }
                self.readingWorktrees = false
                func key(_ p: String) -> String { ProjectPaths.normalize(p).lowercased() }
                let main = all.first(where: \.isMain)?.path ?? ""
                let paths = all.map { key($0.path) }
                let workers = Set(ProjectBook.projects.flatMap(\.workers).compactMap { $0.worktree.map { key($0.folder) } })
                // The deepest worktree holding each tab's folder.
                let held = Set(TerminalWindow.allWindows.flatMap(\.allPanes).compactMap { pane -> String? in
                    guard let dir = Projects.folder(of: pane).map(key) else { return nil }
                    return paths.filter { dir == $0 || dir.hasPrefix($0 + "/") }.max { $0.count < $1.count }
                })
                let old = all.filter { !$0.isMain && !workers.contains(key($0.path)) && !held.contains(key($0.path)) }
                let changed = self.worktreesRead.map { $0.main != main || $0.old != old } ?? true
                self.worktreesRead = (folder, main, old, Date())
                if changed { self.invalidate() }
                if let then = self.afterRead { self.afterRead = nil; then() }
            }
        }
    }

    /// "3 old worktrees · Clean up…": opens the Clean up sheet (ProjectSheetsWindows), which lists them with what removing
    /// each loses and removes the ones ticked. Nothing with none. The y after it.
    private func oldWorktreesLine(_ d: Paint, folder: String, y y0: Float, area: UIRect, window: TerminalWindow) -> Float {
        if !d.measuring { readWorktrees(folder) }
        guard let r = worktreesRead, r.folder == folder, !r.old.isEmpty, !r.main.isEmpty else { return y0 }
        let s = d.s, n = r.old.count, id = "oldWorktrees"
        let lead = "\(n) old worktree\(n == 1 ? "" : "s") · ", link = "Clean up…"
        let x = area.x + 14 * s, y = y0 + 4 * s, h = 18 * s
        let lw = d.p.width(lead, pixels: 11.5), kw = d.p.width(link, pixels: 11.5)
        if !d.measuring { d.p.icon(0xE8D4, UIRect(x: x, y: y, width: 13 * s, height: h), pixels: 10, alpha: 0.55) }
        d.text(lead, UIRect(x: x + 20 * s, y: y, width: lw + 1, height: h), pixels: 11.5, alpha: 0.55)
        d.text(link, UIRect(x: x + 20 * s + lw, y: y, width: kw + 2, height: h), pixels: 11.5, color: hover == id ? d.fg : TerminalPalette.accent)
        statuses[id] = lead + link
        hit(UIRect(x: x, y: y - 2 * s, width: 20 * s + lw + kw + 4 * s, height: h + 4 * s), id) { [weak self, weak window] in
            guard let self, let window else { return }
            self.cleanUpWorktrees(folder: folder, in: window)
        }
        return y + h + 4 * s
    }

    /// The Clean up sheet, from the worktrees just read again (some may have gone or been taken since the line was drawn).
    func cleanUpWorktrees(folder: String, in window: TerminalWindow) {
        let show = { [weak self, weak window] in
            guard let self, let window, let r = self.worktreesRead, r.folder == folder, !r.old.isEmpty else { return }
            ProjectSheetsWindows.cleanUpWorktrees(r.old, main: r.main, in: window, removed: { [weak self] in
                self?.readWorktrees(folder, fresh: true)
            }, openGitChanges: { [weak window] main in
                guard let window, !window.panes.isEmpty else { return }
                window.showGitChanges(in: window.activePane, place: GitPlace(dir: Projects.windowsPath(main), remote: nil))
            })
        }
        // Shown once the read's back (it's quick); the line keeps the last read meanwhile.
        afterRead = show
        readWorktrees(folder, fresh: true)
    }
    private var afterRead: (() -> Void)?

    /// The tab the window shows: its row lit.
    private func markCurrent(_ d: Paint, _ r: UIRect, current: Bool, hovered: Bool) {
        guard !d.measuring else { return }
        if current {
            d.p.fill(r, TerminalPalette.accent, TerminalPalette.isDark ? 0.18 : 0.13, radius: 6)
        } else if hovered {
            d.p.fill(r, d.fg, 0.07, radius: 6)
        }
    }

    /// Where the last row's dot was drawn (the tabs its agent opened hang from it).
    private var lastDot: Float = 0
    /// Tabs agents opened are listed (their commands' states move on, so it's drawn again every few seconds).
    private(set) var showsOpened = false

    /// The agent's pane that opened `tab` (open_tab), in any window.
    static func opener(of tab: TerminalPane) -> TerminalPane? {
        guard let o = ProjectBook.opener(of: tab) else { return nil }
        return TerminalWindow.allWindows.lazy.flatMap(\.allPanes).first { $0.paneID == o.pane }
    }

    /// The tabs `pane`'s agent opened, under its row: a line down from under its dot, curving into each. The y after them.
    private func openedRows(_ d: Paint, _ pane: TerminalPane, y y0: Float, area: UIRect, active: TerminalPane) -> Float {
        let list = ProjectBook.opened(by: pane)
        guard !list.isEmpty else { return y0 }
        let s = d.s, x = area.x + 12 * s + 5.5 * s, r = 6 * s
        var y = y0 + 2 * s
        // Into each row's name line: a lit one (highlight_tab) is taller, its note under its name.
        let tops = list.indices.map { i in y + list[..<i].reduce(Float(0)) { $0 + Self.openedHeight($1) * s } }
        if !d.measuring {
            let c = d.p.canvas.raw, color = d.fg
            let lastMid = tops[tops.count - 1] + 13 * s
            let down: [Float] = [x, lastDot + 12 * s, x, lastMid - r]
            down.withUnsafeBufferPointer { sol_canvas_stroke_polyline(c, $0.baseAddress, 2, 0, color, 0.3, 1.25 * s) }
            for i in list.indices {
                let mid = tops[i] + 13 * s
                // A quarter circle from the line into the row, then on to its icon.
                var xy: [Float] = []
                for k in 0...6 {
                    let a = Float(k) / 6 * .pi / 2
                    xy += [x + r - r * cos(a), mid - r + r * sin(a)]
                }
                xy += [x + 11 * s, mid]
                xy.withUnsafeBufferPointer { sol_canvas_stroke_polyline(c, $0.baseAddress, Int32(xy.count / 2), 0, color, 0.3, 1.25 * s) }
            }
        }
        for t in list { y = openedRow(d, t, y: y, area: area, indent: 20 * s, active: active) }
        return y + 4 * s
    }

    /// A tab an agent opened: its name, and on the right a dot in its state's color with what's running there (and for
    /// how long) or how it ended; a coding agent in it, its mark and what it's doing.
    private func openedRow(_ d: Paint, _ t: TerminalPane, y: Float, area: UIRect, indent: Float, active: TerminalPane) -> Float {
        showsOpened = true
        let s = d.s, pad = 12 * s
        let id = "opened.\(t.id)"
        let r = UIRect(x: area.x + pad - 4 * s + indent, y: y, width: area.width - pad * 2 + 8 * s - indent, height: (Self.openedHeight(t) - 2) * s)
        markCurrent(d, r, current: t === active, hovered: hover == id)
        markLit(d, r, t.attention)
        litNotes[id] = t.attention
        let said: String, dot: UInt32, dotAlpha: Float, saidColor: UInt32?
        var shownAlone: String?
        if let a = t.agentShown {
            switch a.status {
            case .working: said = "working"
            case .waiting: said = "needs you"
            case .done: said = "done"
            case .failed: said = "failed"
            }
            dot = a.status.rgb
            dotAlpha = 1
            saidColor = a.status == .waiting ? a.status.rgb : nil
        } else {
            let running = t.terminal.currentBlock.flatMap { $0.state == .running && !$0.command.isEmpty ? $0 : nil }
            let last = t.terminal.blocks.last { $0.state == .finished && !$0.command.isEmpty && !$0.restored }
            let state = OpenedTabState.of(pending: t.pendingCommand != nil, running: running != nil, runningFor: running?.duration,
                                          lastExit: last.map { $0.exitCode ?? 0 })
            // A page shown alone (open_page) says so, with a globe; a file shown alone, "file".
            let page = !t.showsTerminal && t.editors.indices.contains(t.activeEditor) ? t.editors[t.activeEditor].key : nil
            shownAlone = page.map { $0 == WindowsExtensions.webPages.id ? "page" : "file" }
            said = state == .idle ? shownAlone ?? state.said : state.said
            switch state {
            case .running, .starting: dot = AgentStatus.working.rgb; dotAlpha = 1
            case .ok: dot = TerminalPalette.ansi[2]; dotAlpha = 1
            case .failed: dot = TerminalPalette.ansi[1]; dotAlpha = 1
            case .idle: dot = d.fg; dotAlpha = 0.4
            }
            if case .failed = state { saidColor = TerminalPalette.ansi[1] } else { saidColor = nil }
        }
        statuses[id] = said
        let sw = min(d.p.width(said, pixels: 11, semibold: true) + 2 * s, (r.width - 40 * s) / 2)
        let sx = r.maxX - 8 * s - sw
        let nameX = r.x + 24 * s
        if !d.measuring {
            if let a = t.agentShown {
                AgentMarks.draw(a.kind, on: d.p.canvas, in: UIRect(x: r.x + 5 * s, y: y + 5.5 * s, width: 13 * s, height: 13 * s), scale: s)
            } else {
                let glyph: UInt16 = shownAlone == "page" ? 0xE774 : shownAlone == "file" ? 0xE8A5 : EditorItem.Glyph.terminal
                d.p.icon(glyph, UIRect(x: r.x + 5 * s, y: y, width: 14 * s, height: 24 * s), pixels: 10, alpha: 0.55)
            }
            sol_canvas_fill_ellipse(d.p.canvas.raw, sx - 8 * s, y + 12 * s, 3 * s, 3 * s, dot, dotAlpha)
        }
        d.text(t.tabTitle, UIRect(x: nameX, y: y, width: max(0, sx - 14 * s - nameX), height: 24 * s), pixels: 11.5)
        d.text(said, UIRect(x: sx, y: y, width: sw, height: 24 * s), pixels: 11, semibold: true, color: saidColor, alpha: saidColor == nil ? 0.55 : 1)
        if let lit = t.attention { litNote(d, lit, UIRect(x: nameX, y: y + 19 * s, width: max(0, r.maxX - 8 * s - nameX), height: 16 * s)) }
        hit(r, id) { [weak self] in self?.go(t) }
        return y + Self.openedHeight(t) * s
    }

    /// How far an opened tab's row takes (with the gap after it), before scaling: taller when it's lit, for its note.
    private static func openedHeight(_ t: TerminalPane) -> Float { t.attention == nil ? 26 : 42 }

    /// A row an agent asked the user to look at (highlight_tab), as on the Mac: lit in the accent.
    private func markLit(_ d: Paint, _ r: UIRect, _ lit: TabAttention?) {
        guard lit != nil, !d.measuring else { return }
        d.p.fill(r, TerminalPalette.accent, TerminalPalette.isDark ? 0.16 : 0.10, radius: 6)
        sol_canvas_stroke_rounded(d.p.canvas.raw, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 6 * d.s, TerminalPalette.accent, 0.65, 1)
    }

    /// A lit row's note, in the accent, on one line (the whole of it, and who asked, on hover).
    private func litNote(_ d: Paint, _ a: TabAttention, _ r: UIRect) {
        let ink = TerminalPalette.isDark ? TerminalPalette.mix(0xFFFFFF, TerminalPalette.accent, 0.25) : TerminalPalette.mix(0x000000, TerminalPalette.accent, 0.15)
        d.text(a.note, r, pixels: 11.5, color: ink)
    }

    /// A worker's branch line: its branch (yellow), or the Lead's folder and the files it keeps to (blue).
    private struct Chip {
        let label: String
        let tint: UInt32
        let glyph: UInt16
    }
    private static let branchTint: UInt32 = 0xE8B93C, sharedTint: UInt32 = 0x78AAFF

    /// A row: its dot and its agent's mark and name, what's on the right (lines changed, or how long, and how full its
    /// context is), its state under them, a worker's branch line, then what it left running. The y after it.
    private func row(_ d: Paint, id: String, name: String, right: [(String, UInt32)]?, context: (String, UInt32)? = nil, chip: Chip? = nil,
                     status: String, tint: AgentRailStatus.Tint, mark: AgentKind?,
                     tasks: [AgentTask], y y0: Float, area: UIRect, current: Bool, lit: TabAttention? = nil, go: @escaping () -> Void) -> Float {
        let s = d.s, pad = 12 * s, x0 = area.x, w = area.width
        // The same one started several times is one line ("4× …"), long paths cut to their last part (TaskLines).
        let lines = TaskLines.group(tasks.map { ($0.shown, $0.started) }).map { $0.shown() }
        let chipH: Float = chip == nil ? 0 : 20
        // Lit (its tab asks the user to look, highlight_tab): the note under its name.
        let noteH: Float = lit == nil ? 0 : 16
        let h = (40 + noteH + chipH + Float(lines.count) * 15) * s
        let r = UIRect(x: x0 + pad - 4 * s, y: y0, width: w - pad * 2 + 8 * s, height: h)
        markCurrent(d, r, current: current, hovered: hover == id)
        markLit(d, r, lit)
        litNotes[id] = lit
        statuses[id] = status
        lastDot = y0 + 10 * s
        // Its dot in the state it shows (Core's AgentShown: still waiting on something it started is working, a full
        // orange dot); stopped otherwise with something it left running (a server, a watcher), its right half orange.
        let shown: AgentStatus?
        switch tint {
        case .hold: shown = .working
        case .status(let st): shown = st
        case .dim: shown = nil
        }
        let half = !tasks.isEmpty && shown != nil && shown != .working
        statuses[id + ".dot"] = (shown.map { "\($0)" } ?? "none") + (half ? " half" : "")
        if !d.measuring {
            let cx = x0 + pad + 5.5 * s, cy = y0 + 13.5 * s
            if let shown {
                AgentDot.draw(on: d.p.canvas, x: cx, y: cy, r: 3.5 * s, status: shown, tasks: !tasks.isEmpty)
            } else {
                sol_canvas_fill_ellipse(d.p.canvas.raw, cx, cy, 3.5 * s, 3.5 * s, d.fg, 0.35)
            }
        }
        // Its agent's mark (Claude, Codex, Antigravity…) after the dot, the name after it.
        var nameX = x0 + pad + 16 * s
        // What goes on the right is short (+42 −7, 38s): its context after the rest ("48m · 34% ctx"), left out when that
        // would take more than two fifths of the row, and said on the branch line instead.
        let fits: ([(String, UInt32)]) -> Bool = { $0.reduce(0) { $0 + d.p.width($1.0, pixels: 11, semibold: true) } <= (w - pad - nameX + x0) * 0.4 }
        let dim = TerminalPalette.mix(TerminalPalette.foreground, TerminalPalette.background, 0.5)
        let withContext = context.map { (right.map { $0 + [(" · ", dim)] } ?? []) + [$0] }
        let shownRight = withContext.flatMap { fits($0) ? $0 : nil } ?? right
        let contextBelow = withContext.map { !fits($0) } ?? false ? context : nil
        if let context { statuses[id + ".ctx"] = context.0 + (contextBelow != nil ? " (below)" : "") }
        var rightW: Float = 0
        if let right = shownRight {
            rightW = right.reduce(0) { $0 + d.p.width($1.0, pixels: 11, semibold: true) }
            var x = x0 + w - pad - rightW
            for (t, c) in right {
                let tw = d.p.width(t, pixels: 11, semibold: true)
                d.text(t, UIRect(x: x, y: y0 + 4 * s, width: tw + 2 * s, height: 18 * s), pixels: 11, semibold: true, color: c)
                x += tw
            }
        }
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
        if let lit { litNote(d, lit, UIRect(x: x0 + pad + 16 * s, y: y0 + 20 * s, width: w - pad * 2 - 16 * s, height: 16 * s)) }
        d.text(status, UIRect(x: x0 + pad + 16 * s, y: y0 + (20 + noteH) * s, width: w - pad * 2 - 16 * s, height: 17 * s), pixels: 11.5,
               color: tintColor, alpha: tintColor == nil ? 0.55 : 0.95)
        var ty = y0 + (37 + noteH) * s
        if let chip {
            // The context it had no room for on the right, at this line's end.
            let below = contextBelow.map { ($0.0, $0.1, d.p.width($0.0, pixels: 11, semibold: true)) }
            let room = w - pad * 2 - 16 * s - (below.map { $0.2 + 8 * s } ?? 0)
            let cw = min(room, d.p.width(chip.label, pixels: 11, semibold: true) + 30 * s)
            let c = UIRect(x: x0 + pad + 16 * s, y: ty + 1 * s, width: max(0, cw), height: 16 * s)
            if !d.measuring {
                d.p.fill(c, chip.tint, TerminalPalette.isDark ? 0.16 : 0.18, radius: 5)
                d.p.icon(chip.glyph, UIRect(x: c.x + 5 * s, y: c.y, width: 11 * s, height: c.height), pixels: 9,
                         color: TerminalPalette.isDark ? chip.tint : TerminalPalette.mix(chip.tint, 0x000000, 0.35))
            }
            let text = TerminalPalette.isDark ? TerminalPalette.mix(chip.tint, 0xFFFFFF, 0.45) : TerminalPalette.mix(chip.tint, 0x000000, 0.5)
            d.text(chip.label, UIRect(x: c.x + 20 * s, y: c.y, width: max(0, c.width - 24 * s), height: c.height), pixels: 11, semibold: true, color: text)
            if let below {
                d.text(below.0, UIRect(x: x0 + w - pad - below.2, y: c.y, width: below.2 + 2 * s, height: c.height), pixels: 11, semibold: true, color: below.1)
            }
            ty += chipH * s
        }
        for l in lines {
            d.text(l, UIRect(x: x0 + pad + 16 * s, y: ty, width: w - pad * 2 - 16 * s, height: 15 * s), pixels: 10.5, alpha: 0.5)
            ty += 15 * s
        }
        hit(r, id, go)
        return y0 + h + 2 * s
    }

    // MARK: How full each agent's context is

    /// How full an agent's context is: the percent its Claude Code status line shows (read off its screen, as the chat
    /// bar reads it), else the tokens its last turn read, from its transcript (`session`'s). Yellow from 60%, red from
    /// 80%: it'll compact soon.
    private func context(of pane: TerminalPane?, session: String?) -> (String, UInt32)? {
        if let pane, pane.agentShown != nil {
            let t = pane.terminal
            if t.rows > 0 {
                let rows = (max(0, t.cursorY - 3)..<min(t.rows, t.cursorY + 8)).map { t.screen[$0].text() }
                let below = (min(t.rows, t.cursorY + 1)..<min(t.rows, t.cursorY + 8)).map { t.screen[$0].text() }
                if let pct = ChatLog.usage(rows)?.context ?? ChatLog.statusContext(below) {
                    let color = pct >= 80 ? TerminalPalette.ansi[1] : pct >= 60 ? TerminalPalette.ansi[3]
                        : TerminalPalette.mix(TerminalPalette.foreground, TerminalPalette.background, 0.5)
                    return ("\(pct)% ctx", color)
                }
            }
        }
        if let n = Self.contextTokens(session), n > 0 {
            return (ProjectReports.tokens(n) + " ctx", TerminalPalette.mix(TerminalPalette.foreground, TerminalPalette.background, 0.5))
        }
        return nil
    }

    /// The context each session's last message had, from its transcript, read off the window's thread at most every
    /// 15 seconds while it's shown.
    private static var tokens: [String: (n: Int, at: Date)] = [:]
    private static var reading = Set<String>()

    private static func contextTokens(_ session: String?) -> Int? {
        guard let id = session else { return nil }
        let had = tokens[id]
        if let had, Date().timeIntervalSince(had.at) < 15 { return had.n }
        guard !reading.contains(id) else { return had?.n }
        reading.insert(id)
        startThread {
            var n = 0
            if let path = PromptChangesTracker.transcript(id), let data = ClaudeTranscript.tail(of: path, bytes: 1 << 20) {
                n = ClaudeTranscript.usage(data)?.context ?? 0
            }
            TerminalWindow.onAnyWindowThread {
                reading.remove(id)
                let changed = tokens[id]?.n != n
                tokens[id] = (n, Date())
                if changed { TerminalWindow.allWindows.forEach { $0.agentsChanged() } }
            }
        }
        return had?.n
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

    /// Asks the engine for `tool` (New Project Here's), its reply shown under `key`'s button.
    private func call(_ tool: String, _ args: [String: Any], for pane: TerminalPane, key: String) {
        Projects.call(tool, args, for: pane) { [weak self] reply, failed in
            guard let self else { return }
            self.replies[key] = (reply, failed, Date())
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
        // A lit tab's whole note, and who asked.
        if let a = litNotes[id] { return "\(a.byName) asks you to look: \(a.note)" }
        if id.hasPrefix("worker.") { return "Go to this worker's tab" }
        if id == "lead" || id == "agent" || id == "opener" || id.hasPrefix("tab.") { return "Go to this tab" }
        if id.hasPrefix("opened.") { return "Go to this tab, which its agent opened" }
        if id == "new" { return "Start Claude Code here, able to start workers" }
        if id == "addWorker" { return "Start a worker of your own in this project" }
        if id == "oldWorktrees" { return "Worktrees of this repository no one's in: see what removing each loses" }
        return nil
    }

    private func drawTip(_ p: PanelPaint, within bounds: UIRect) {
        guard let hover, let text = tip(hover), let r = hits.last(where: { $0.id == hover })?.rect else { return }
        PromptChangesPanel.drawTip(p, text, under: r, within: bounds)
    }

    // MARK: For tests

    var testHits: [String] { hits.map(\.id) }
    func testRect(_ id: String) -> UIRect? { hits.last { $0.id == id }?.rect }
}
