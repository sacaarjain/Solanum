import CCanvas
import Foundation
import WinSDK

// The Agents side of the left sidebar, as on the Mac (AgentRail.swift there, whose measures and words it keeps): its
// Files | Agents switch is along the sidebar's foot. It follows the tab shown, as the file tree follows its terminal. A project's tab shows the
// project: its Lead and what it's waiting on, each worker with what it has changed (or how long it's been going), what
// it's doing (its latest tool call, or ready to review and whether it merges cleanly, or waiting for you), what it left
// running, and the project's other tabs. Any other tab shows its own agent and offers to
// make it a project. A click goes to that tab.
//
// The words are Core's (AgentRailStatus, AgentHold); the projects are ProjectBook's.

final class AgentRail {
    var invalidate: () -> Void = {}
    /// The window's: a tab shown in split view or full, and a menu opened at a point.
    var showInSplit: (TerminalPane) -> Void = { _ in }
    var showFull: (TerminalPane) -> Void = { _ in }
    var showMenu: (_ items: [MenuItem], _ x: Float, _ y: Float) -> Void = { _, _, _ in }
    /// The tabs agents opened, by their rows' ids, as last drawn (for their right-click menu).
    private var openedTabs: [String: TerminalPane] = [:]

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

        func text(_ t: String, _ r: UIRect, pixels: Float, semibold: Bool = false, mono: Bool = false, color: UInt32? = nil, alpha: Float = 1) {
            guard !measuring, r.width > 0 else { return }
            p.label(t, r, pixels: pixels, semibold: semibold, mono: mono, color: color, alpha: alpha)
        }
    }

    // MARK: The Mac's measures (AgentRail.swift there), in points

    /// Rows: their rounded fill from `rowX`, their marks from `innerX`; a row's dot, name and state after its mark.
    private static let rowX: Float = 6, innerX: Float = 16
    private static let dotX: Float = innerX + 13 + 7, nameX: Float = dotX + 7 + 7
    /// The dim headings' and lines' alpha (the Mac's dimText), and a row's state's, a little lighter.
    private static let dimAlpha: Float = 0.55
    private static var statusAlpha: Float { TerminalPalette.isDark ? 0.72 : 0.68 }
    private static var dim: UInt32 { TerminalPalette.mix(TerminalPalette.foreground, TerminalPalette.background, dimAlpha) }

    /// The rail for `active` (the left column's tab), drawn in `area` of `window`.
    func draw(on canvas: Canvas, area: UIRect, scale: Float, window: TerminalWindow, active: TerminalPane?) {
        hits = []
        statuses = [:]
        litNotes = [:]
        showsOpened = false
        counting = []
        self.area = area
        shown = active
        let paint = Paint(p: PanelPaint(canvas: canvas, scale: scale), measuring: false)
        sol_canvas_push_clip(canvas.raw, area.x, area.y, area.width, area.height)
        let full = render(paint, area: area, top: area.y - scrollY, window: window, active: active)
        sol_canvas_pop_clip(canvas.raw)
        maxScrollY = max(0, full - area.height)
        if scrollY > maxScrollY { scrollY = maxScrollY }
        drawTip(paint.p, within: area)
        drawnCounts = counts
    }

    /// When each worker whose time running shows started (no lines changed yet to show instead), and those times as drawn.
    private var counting: [Date] = []
    private(set) var drawnCounts: [String] = []
    private var counts: [String] { counting.map { AgentRailStatus.elapsed($0) } }
    /// A time it shows has moved on since it was drawn (by seconds, for the first minute).
    var isBehind: Bool { !counting.isEmpty && counts != drawnCounts }

    private func hit(_ r: UIRect, _ id: String, _ run: (() -> Void)?) {
        guard let area, let shown = r.intersection(area) else { return }
        hits.append((shown, id, run))
    }

    /// Its contents from `top`: their height. As the Mac's: one line under the title (the folder and its branch), then
    /// the project (its Lead, workers and other tabs, "+ New worker" and "Review N ready" at the foot), or this tab's own
    /// agent and the offer to start a project here.
    private func render(_ d: Paint, area: UIRect, top: Float, window: TerminalWindow, active: TerminalPane?) -> Float {
        let s = d.s
        var y = top
        guard let active else { return 0 }
        let project = ProjectBook.project(of: active) ?? ProjectBook.project(for: active.group)
        let folder = project?.folder ?? Projects.folder(of: active)
        if let folder, active.sshArguments == nil {
            y = subtitle(d, folder: folder, branch: (project?.lead ?? active).git.map(\.branch), y: y, area: area)
        }
        if let p = project {
            // Its buttons stay at the foot of what shows, the rows going under them as they scroll: kept clear of them.
            let pinned = p.lead.map { $0.sshArguments == nil } ?? false
            if pinned { sol_canvas_push_clip(d.p.canvas.raw, area.x, area.y, area.width, max(0, area.maxY - (30 * s).rounded() - 18 * s - area.y)) }
            let (end, ready) = self.project(d, p, y: y, area: area, window: window, active: active)
            if pinned { sol_canvas_pop_clip(d.p.canvas.raw) }
            return footer(d, p, ready: ready, y: end, top: top, area: area, window: window) - top
        }

        // Not a project's tab: its own agent, if one's running, and the offer to make it a project.
        let agent = active.agentShown.flatMap { $0.status == .failed ? nil : $0 }
        // Opened by an agent: that agent first, with the tabs it opened (this one lit).
        if let by = Self.opener(of: active), by !== active {
            y = section(d, "OPENED BY", y: y, area: area)
            let a = by.agentShown
            y = row(d, id: "opener", name: by.tabTitle, right: nil, status: a.map { by.hold?.label ?? $0.status.label } ?? "Its agent isn't running",
                    tint: a.map { st in by.hold.map { .hold($0) } ?? .status(st.status) } ?? .dim, mark: a.map { Mark.agent($0.kind) },
                    tasks: AgentsRunning.shared.tasks(of: by), y: y, area: area, current: false) { [weak self] in self?.go(by) }
            y = openedRows(d, by, y: y, area: area, active: active) + 6 * s
            // Not a place to start a project from: that's its agent's tab.
            if agent == nil { return y + 8 * s - top }
        }
        // Its own agent, when one runs here; agents in other tabs are the pill's and the edge strip's to list.
        if let agent {
            y = section(d, "THIS TAB", y: y, area: area)
            let hold = active.hold
            y = row(d, id: "agent", name: active.tabTitle, right: nil, status: hold?.label ?? agent.status.label,
                    tint: hold.map { .hold($0) } ?? .status(agent.status), mark: .agent(agent.kind),
                    tasks: AgentsRunning.shared.tasks(of: active), y: y, area: area, current: true) { [weak self] in self?.go(active) }
            y = openedRows(d, active, y: y, area: area, active: active)
        }
        // Straight under the folder line when its agent isn't above it, with a little more room.
        if active.sshArguments == nil, ProjectBook.worker(active) == nil {
            y = startCard(d, claudeHere: agent != nil, y: y + (agent == nil ? 10 : 2) * s, area: area, window: window, active: active)
            y = replyLines(d, "new", x: area.x + 24 * s, y: y, width: area.width - 48 * s)
        }
        if active.sshArguments == nil, let folder { y = oldWorktreesLine(d, folder: folder, y: y + 4 * s, area: area, window: window) }
        // Tabs opened from here by an agent that's since ended.
        if agent == nil, !ProjectBook.opened(by: active).isEmpty {
            y = section(d, "TABS OPENED FROM HERE", y: y, area: area)
            for t in ProjectBook.opened(by: active) { y = openedRow(d, t, y: y, area: area, indent: 0, active: active) }
        }
        return y + 8 * s - top
    }

    /// "…\Projects\Solanum · main": the folder (cut from the front to fit) and the branch checked out there, in the
    /// monospaced font, as the Mac's. The y after it.
    private func subtitle(_ d: Paint, folder: String, branch: String?, y: Float, area: UIRect) -> Float {
        let s = d.s, px: Float = 11.5
        let tail = branch.flatMap { $0.isEmpty ? nil : " \u{00B7} " + $0 } ?? ""
        let room = max(40 * s, area.width - 24 * s - d.p.width(tail, pixels: px, mono: true))
        let unix = AnyPath.isUnix(folder), sep = unix ? "/" : "\\"
        var parts = WindowText.crumbs(folder, home: unix ? nil : ProcessInfo.userFolder)
        var path = parts.joined(separator: sep)
        if parts.first == "~" { path = "~" + sep + parts.dropFirst().joined(separator: sep) }
        while d.p.width(path, pixels: px, mono: true) > room, parts.count > 1 {
            parts.removeFirst()
            path = "\u{2026}" + sep + parts.joined(separator: sep)
        }
        d.text(path + tail, UIRect(x: area.x + 12 * s, y: y + 2 * s, width: area.width - 24 * s, height: 16 * s), pixels: px, mono: true, alpha: Self.dimAlpha)
        return y + 20 * s
    }

    /// A heading: small capitals, with room above it.
    private func section(_ d: Paint, _ title: String, y: Float, area: UIRect) -> Float {
        let s = d.s
        d.text(title, UIRect(x: area.x + Self.innerX * s, y: y + 12 * s, width: area.width - Self.innerX * 2 * s, height: 15 * s), pixels: 11,
               semibold: true, alpha: Self.dimAlpha)
        return y + 32 * s
    }

    /// Wrapped text at `pixels`: its height.
    private func paragraph(_ d: Paint, _ text: String, x: Float, y: Float, width: Float, pixels: Float = 12, color: UInt32? = nil, alpha: Float = 1) -> Float {
        let units = Array(text.utf16)
        return sol_canvas_paragraph(d.p.canvas.raw, x, y, max(width, 1), units, Int32(units.count), pixels * d.s, 0, color ?? d.fg, alpha, d.measuring ? 1 : 0)
    }

    /// The offer on a tab that isn't a project's, as on the Mac: a tinted card with what a project is, its button, and a
    /// word on running Claude yourself. The y after it.
    private func startCard(_ d: Paint, claudeHere: Bool, y y0: Float, area: UIRect, window: TerminalWindow, active: TerminalPane) -> Float {
        let s = d.s, x = area.x + 10 * s, inner = area.width - 20 * s - 28 * s
        let title = claudeHere ? "Make this tab a project" : "Start a project here"
        let body = claudeHere
            ? "Claude here becomes the Lead. Tell it what you want; it splits the work into workers only when that's worth it."
            : "Runs Claude in this tab as the Lead. Tell it what you want; it splits the work into workers only when that's worth it."
        let hint = claudeHere
            ? "Or just ask Claude here to split the work: it starts its first worker, and this tab turns into a project."
            : "Or run claude yourself. Any Claude tab can turn into a project later, when it starts its first worker."
        let measure = Paint(p: d.p, measuring: true)
        let bodyH = paragraph(measure, body, x: 0, y: 0, width: inner, pixels: 12.5).rounded(.up)
        let hintH = paragraph(measure, hint, x: 0, y: 0, width: inner, pixels: 11.5).rounded(.up)
        let h = (14 + 18 + 10) * s + bodyH + (10 + 30 + 10) * s + hintH + 14 * s
        let card = UIRect(x: x, y: y0, width: area.width - 20 * s, height: h)
        let accent = TerminalPalette.accent, dark = TerminalPalette.isDark
        if !d.measuring {
            d.p.fill(card, accent, dark ? 0.12 : 0.08, radius: 10)
            sol_canvas_stroke_rounded(d.p.canvas.raw, card.x + 0.5, card.y + 0.5, card.width - 1, card.height - 1, 10 * s, accent, dark ? 0.30 : 0.35, 1)
            d.p.icon(0xE734, UIRect(x: card.x + 14 * s, y: y0 + 14 * s, width: 14 * s, height: 18 * s), pixels: 11, color: accent)
        }
        var y = y0 + 14 * s
        d.text(title, UIRect(x: card.x + 36 * s, y: y, width: inner - 22 * s, height: 18 * s), pixels: 13.5, semibold: true)
        y += 28 * s
        _ = paragraph(d, body, x: card.x + 14 * s, y: y, width: inner, pixels: 12.5, alpha: 0.85)
        y += bodyH + 10 * s
        wideButton(d, claudeHere ? "Make It a Project" : "New Project", id: "new", UIRect(x: card.x + 14 * s, y: y, width: inner, height: 30 * s),
                   primary: true) { [weak window, weak active] in
            // The New project sheet first (its folder, name and the workers' settings), as on the Mac; it starts the project.
            guard let window, let active else { return }
            Projects.newProjectHere(window, pane: active)
        }
        y += 40 * s
        _ = paragraph(d, hint, x: card.x + 14 * s, y: y, width: inner, pixels: 11.5, alpha: Self.dimAlpha)
        return y0 + h + 4 * s
    }

    /// A button filling `r`, its title centered: the accent's (primary) or a bordered one, as the Mac's.
    private func wideButton(_ d: Paint, _ title: String, id: String, _ r: UIRect, primary: Bool, action: @escaping () -> Void) {
        let s = d.s, hot = hover == id
        if !d.measuring {
            let c = d.p.canvas.raw
            if primary {
                d.p.fill(r, TerminalPalette.accent, hot ? 0.9 : 1, radius: 7)
            } else {
                d.p.fill(r, d.fg, hot ? 0.12 : 0.08, radius: 7)
                sol_canvas_stroke_rounded(c, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 7 * s, d.fg, TerminalPalette.isDark ? 0.12 : 0.18, 1)
            }
            let ink: UInt32 = primary ? (TerminalPalette.chatLuminance(TerminalPalette.accent) > 0.55 ? 0x1A1A1A : 0xFFFFFF) : d.fg
            let w = min(d.p.width(title, pixels: 12.5, semibold: true), r.width - 12 * s)
            d.text(title, UIRect(x: (r.x + (r.width - w) / 2).rounded(), y: r.y, width: w + 2, height: r.height), pixels: 12.5, semibold: true, color: ink)
        }
        hit(r, id, action)
    }

    private func project(_ d: Paint, _ p: ProjectInfo, y y0: Float, area: UIRect, window: TerminalWindow, active: TerminalPane) -> (Float, [WorkerInfo]) {
        let s = d.s
        var y = y0
        let tabs = window.allPanes.filter { p.group != nil && $0.group === p.group }
        let workers = p.workers
        var ready: [WorkerInfo] = []
        // Each worker's words (Core's), and whether it's ready to review.
        func said(_ w: WorkerInfo) -> (text: String, tint: AgentRailStatus.Tint, ready: Bool) {
            let f = Self.facts(of: w)
            let (text, tint) = AgentRailStatus.worker(f)
            return (text, tint, AgentRailStatus.ready(f))
        }
        let words = workers.map(said)
        let leadBranch = p.lead?.git.map(\.branch).flatMap { $0.isEmpty ? nil : $0 }

        y = section(d, "LEAD", y: y, area: area)
        if let lead = p.lead {
            let asking = workers.compactMap { w in w.pane?.agentShown?.status == .waiting ? w.name : nil }
            let (text, tint) = AgentRailStatus.lead(status: lead.agentShown?.status, asking: asking, hold: lead.hold, pending: p.pending.count,
                                                    activity: nil, question: nil, ready: words.filter { $0.ready }.count)
            // Its branch as a chip under its state, as a worker's is.
            y = row(d, id: "lead", name: "Lead", right: nil, context: context(of: lead, session: p.leadSession),
                    chip: leadBranch.map { Chip(label: $0, tint: Self.branchTint, kind: .branch) }, status: text, tint: tint, mark: .lead,
                    tasks: AgentsRunning.shared.tasks(of: lead), y: y, area: area, current: lead === active) { [weak self] in self?.go(lead) }
            y = openedRows(d, lead, y: y, area: area, active: active)
        }

        if !workers.isEmpty {
            y = section(d, "WORKERS", y: y, area: area)
            for (w, word) in zip(workers, words) {
                let pane = w.pane
                if word.ready { ready.append(w) }
                let right: [(String, UInt32)] = w.live.added + w.live.removed > 0
                    ? [("+\(w.live.added)", TerminalPalette.ansi[2]), (" \u{2212}\(w.live.removed)", TerminalPalette.ansi[1])]
                    : [(AgentRailStatus.elapsed(w.started), Self.dim)]
                if !d.measuring, w.live.added + w.live.removed == 0 { counting.append(w.started) }
                // Its branch (yellow): its own worktree's, or the one it's on in a folder of its own when that isn't the
                // Lead's; else it works in the Lead's folder (blue), on the files it keeps to.
                let own = w.worktree == nil ? pane?.git.map(\.branch).flatMap { $0.isEmpty || $0 == leadBranch ? nil : $0 } : nil
                let chip: Chip = (w.worktree?.branch ?? own).map { Chip(label: $0, tint: Self.branchTint, kind: .branch) }
                    ?? Chip(label: "Lead's folder" + (w.claims.isEmpty ? "" : " \u{00B7} " + w.claims.joined(separator: ", ")), tint: Self.sharedTint, kind: .split)
                y = row(d, id: "worker.\(w.name)", name: w.name, right: right, context: context(of: pane, session: w.session), chip: chip,
                        status: word.text, tint: word.tint, mark: .agent(pane?.agentShown?.kind ?? .claude),
                        tasks: pane.map { AgentsRunning.shared.tasks(of: $0) } ?? [], y: y, area: area, current: pane === active, lit: pane?.attention,
                        own: p.colors[w.name].map(WorkerColors.rgb), lineBelow: pane.map(Self.openedExtent) ?? 0) { [weak self] in
                    if let pane { self?.go(pane) }
                }
                if let pane { y = openedRows(d, pane, y: y, area: area, active: active) }
            }
        } else {
            y += 6 * s
            y += paragraph(d, "Ask the Lead to split the work; workers show here.", x: area.x + Self.innerX * s, y: y,
                           width: area.width - Self.innerX * 2 * s, alpha: Self.dimAlpha) + 4 * s
        }

        // The project's other tabs (not ones listed under the agent that opened them).
        let listed = [p.lead].compactMap { $0 } + workers.compactMap(\.pane)
        let rest = tabs.filter { t in
            t !== p.lead && !workers.contains { $0.pane === t } && !(Self.opener(of: t).map { o in listed.contains { $0 === o } } ?? false)
        }
        if !rest.isEmpty {
            y = section(d, "TABS", y: y, area: area)
            for t in rest {
                let id = "tab.\(t.id)"
                let r = UIRect(x: area.x + Self.rowX * s, y: y, width: area.width - Self.rowX * 2 * s, height: 30 * s)
                markCurrent(d, r, current: t === active, hovered: hover == id)
                if !d.measuring { d.p.icon(EditorItem.Glyph.terminal, UIRect(x: area.x + Self.innerX * s, y: y, width: 14 * s, height: r.height), pixels: 11, alpha: Self.dimAlpha) }
                d.text(t.tabTitle, UIRect(x: area.x + (Self.innerX + 22) * s, y: y, width: area.width - (Self.innerX * 2 + 24) * s, height: r.height), pixels: 13, semibold: true)
                statuses[id] = t.tabTitle
                hit(r, id) { [weak self] in self?.go(t) }
                y += 32 * s
            }
        }
        if p.lead?.sshArguments == nil { y = oldWorktreesLine(d, folder: p.folder, y: y, area: area, window: window) }
        return (y, ready)
    }

    /// What Core's words for a worker are made from (its pane's agent, what it has changed), as the Mac's AgentWords.
    static func facts(of w: WorkerInfo) -> AgentRailStatus.Worker {
        let pane = w.pane
        var f = AgentRailStatus.Worker(exited: pane == nil, starting: pane.map { $0.pendingCommand != nil || $0.shellProcessID == 0 } ?? false,
                                       status: pane?.agentShown?.status, activity: w.live.activity, hold: pane?.hold,
                                       commits: w.live.commits, uncommitted: w.live.uncommitted, lastMerge: w.lastMerge)
        f.shared = w.worktree == nil
        f.changed = w.live.added + w.live.removed
        return f
    }

    /// At the foot of what shows (or under the rows, when they're longer), as on the Mac: "+ New worker", and "Review N
    /// ready" beside it once any worker is. The y after them.
    private func footer(_ d: Paint, _ p: ProjectInfo, ready: [WorkerInfo], y y0: Float, top: Float, area: UIRect, window: TerminalWindow) -> Float {
        guard let lead = p.lead, lead.sshArguments == nil else { return y0 }
        let s = d.s, h = (30 * s).rounded(), x = area.x + 10 * s, w = area.width - 20 * s
        // At the bottom of the rail however many rows there are, as the Mac's: they scroll under it (render keeps them clear).
        let y = area.maxY - h - 10 * s
        let addWorker = { [weak window, weak lead] in
            guard let window, let lead else { return }
            ProjectSheetsWindows.addWorker(to: lead, in: window)
        }
        if ready.isEmpty {
            wideButton(d, "+ New worker", id: "addWorker", UIRect(x: x, y: y, width: w, height: h), primary: false, action: addWorker)
        } else {
            let half = ((w - 8 * s) / 2).rounded()
            wideButton(d, "+ New worker", id: "addWorker", UIRect(x: x, y: y, width: half, height: h), primary: false, action: addWorker)
            wideButton(d, "Review \(ready.count) ready", id: "review", UIRect(x: x + half + 8 * s, y: y, width: w - half - 8 * s, height: h), primary: true) {
                [weak lead] in
                if let lead { ProjectReview.open(lead) }
            }
        }
        // (Room under the rows for the buttons, so the last of them scrolls clear.)
        return y0 + 16 * s + h + 10 * s
    }

    // MARK: Old worktrees

    /// The repository's worktrees no one's in: no worker has it, no tab's shell is in it, and it isn't the main checkout
    /// (left by a project that ended, or made by hand), nor the one Solanum's own updates are built in. From the reading the
    /// Files side's tabs share (WorktreesRead), asked for as the rail's drawn. `main` is the main checkout; paths are git's.
    private var worktreesRead: (folder: String, main: String, old: [GitWorktree], at: Date)?

    private func readWorktrees(_ folder: String, fresh: Bool = false, then: (() -> Void)? = nil) {
        if !fresh, let r = worktreesRead, r.folder == folder, Date().timeIntervalSince(r.at) < 60 { return }
        guard fresh || asking != folder else { return }
        asking = folder
        WorktreesRead.of(folder, fresh: fresh) { [weak self] in
            guard let self, let read = WorktreesRead.of(folder) else { return }
            self.asking = nil
            let key = { (p: String) in FilePlaces.key(ProjectPlaces.long(p)) }, all = read.all
            let paths = all.map { key($0.path) }
            let workers = Set(ProjectBook.projects.flatMap(\.workers).compactMap { $0.worktree.map { key($0.folder) } } + [key(Updater.worktree)])
            // The deepest worktree holding each tab's folder.
            let held = Set(TerminalWindow.allWindows.flatMap(\.allPanes).compactMap { pane -> String? in
                guard let dir = Projects.folder(of: pane).map(key) else { return nil }
                return paths.filter { dir == $0 || dir.hasPrefix($0 + "/") }.max { $0.count < $1.count }
            })
            let old = all.filter { !$0.isMain && !workers.contains(key($0.path)) && !held.contains(key($0.path)) }
            let changed = self.worktreesRead.map { $0.main != read.main || $0.old != old } ?? true
            self.worktreesRead = (folder, read.main, old, Date())
            if changed { self.invalidate() }
            then?()
        }
    }
    /// The folder being read for this.
    private var asking: String?

    /// "3 old worktrees · Clean up…": opens the Clean up sheet (ProjectSheetsWindows), which lists them with what removing
    /// each loses and removes the ones ticked. Nothing with none. The y after it.
    private func oldWorktreesLine(_ d: Paint, folder: String, y y0: Float, area: UIRect, window: TerminalWindow) -> Float {
        if !d.measuring { readWorktrees(folder) }
        guard let r = worktreesRead, r.folder == folder, !r.old.isEmpty, !r.main.isEmpty else { return y0 }
        let s = d.s, n = r.old.count, id = "oldWorktrees"
        let lead = "\(n) old worktree\(n == 1 ? "" : "s") · ", link = "Clean up…"
        let y = y0 + 8 * s, h = 17 * s
        let lw = d.p.width(lead, pixels: 12), kw = d.p.width(link, pixels: 12)
        // In the middle, as the New worker button under it is.
        let x = area.x + max(Self.innerX * s, ((area.width - 20 * s - lw - kw) / 2).rounded())
        if !d.measuring { GitIcons.draw(.branch, in: UIRect(x: x, y: y, width: 13 * s, height: h), on: d.p.canvas, scale: s, color: d.fg, alpha: Self.dimAlpha, points: 11) }
        d.text(lead, UIRect(x: x + 20 * s, y: y, width: lw + 1, height: h), pixels: 12, alpha: Self.dimAlpha)
        d.text(link, UIRect(x: x + 20 * s + lw, y: y, width: kw + 2, height: h), pixels: 12, color: hover == id ? d.fg : TerminalPalette.accent)
        statuses[id] = lead + link
        hit(UIRect(x: x, y: y - 2 * s, width: 20 * s + lw + kw + 4 * s, height: h + 4 * s), id) { [weak self, weak window] in
            guard let self, let window else { return }
            self.cleanUpWorktrees(folder: folder, in: window)
        }
        return y + 24 * s
    }

    /// The Clean up sheet, from the worktrees just read again (some may have gone or been taken since the line was drawn).
    func cleanUpWorktrees(folder: String, in window: TerminalWindow) {
        // Shown once the read's back (it's quick); the line keeps the last read meanwhile.
        readWorktrees(folder, fresh: true) { [weak self, weak window] in
            guard let self, let window, let r = self.worktreesRead, r.folder == folder, !r.old.isEmpty else { return }
            ProjectSheetsWindows.cleanUpWorktrees(r.old, main: r.main, in: window, removed: { [weak self] in
                self?.readWorktrees(folder, fresh: true)
            }, ask: { [weak self, weak window] question in
                if let window { self?.askClaude(question, in: window) }
            }, openGitChanges: { [weak window] main in
                guard let window, !window.panes.isEmpty else { return }
                window.showGitChanges(in: window.activePane, place: GitPlace(dir: Projects.windowsPath(main), remote: nil))
            })
        }
    }

    /// To the Claude Code in the tab this is about, else its project's Lead, else one started here.
    private func askClaude(_ question: String, in window: TerminalWindow) {
        guard let tab = shown ?? window.panes.first else { return }
        let lead = (ProjectBook.project(of: tab) ?? ProjectBook.project(for: tab.group))?.lead
        let to = Projects.runsClaude(tab) ? tab : lead.flatMap { Projects.runsClaude($0) ? $0 : nil } ?? tab
        if to !== tab { AgentsRunning.shared.go(to: to) }
        (to.host ?? window).askClaude(question, in: to)
    }
    /// The tab it was last drawn for.
    private weak var shown: TerminalPane?

    /// The tab the window shows: its row lit.
    private func markCurrent(_ d: Paint, _ r: UIRect, current: Bool, hovered: Bool) {
        guard !d.measuring else { return }
        // A shade of the text's color, as the Mac's (the accent is for rows that ask to be looked at).
        if current {
            d.p.fill(r, d.fg, TerminalPalette.isDark ? 0.10 : 0.07, radius: 8)
        } else if hovered {
            d.p.fill(r, d.fg, TerminalPalette.isDark ? 0.05 : 0.04, radius: 8)
        }
    }

    /// Where the last row's dot was drawn (the tabs its agent opened hang from it).
    private var lastDot: Float = 0
    /// Tabs agents opened are listed (their commands' states move on, so it's drawn again every few seconds).
    private(set) var showsOpened = false

    /// Whether the Agents side, following `active`, lists `t`: in a project, its tabs and those its tabs' agents opened;
    /// else those opened by `active`'s agent or by the agent that opened it. (The switch's dot is for these only.)
    static func listed(_ t: TerminalPane, for active: TerminalPane?, in window: TerminalWindow) -> Bool {
        guard let active else { return false }
        let by = opener(of: t)
        if let p = ProjectBook.project(of: active) ?? ProjectBook.project(for: active.group), let g = p.group {
            let tabs = window.allPanes.filter { $0.group === g }
            return tabs.contains { $0 === t } || (by.map { o in tabs.contains { $0 === o } } ?? false)
        }
        guard let by else { return false }
        return by === active || by === opener(of: active)
    }

    /// The agent's pane that opened `tab` (open_tab), in any window.
    static func opener(of tab: TerminalPane) -> TerminalPane? {
        guard let o = ProjectBook.opener(of: tab) else { return nil }
        return TerminalWindow.allWindows.lazy.flatMap(\.allPanes).first { $0.paneID == o.pane }
    }

    /// How far `openedRows` takes the tabs `pane`'s agent opened, in points (nothing when none).
    private static func openedExtent(_ pane: TerminalPane) -> Float {
        let list = ProjectBook.opened(by: pane)
        return list.isEmpty ? 0 : 2 + list.reduce(Float(0)) { $0 + openedHeight($1) } + 4
    }

    /// The tabs `pane`'s agent opened, under its row: a line down from under its dot, curving into each. The y after them.
    private func openedRows(_ d: Paint, _ pane: TerminalPane, y y0: Float, area: UIRect, active: TerminalPane) -> Float {
        let list = ProjectBook.opened(by: pane)
        guard !list.isEmpty else { return y0 }
        let s = d.s, x = area.x + (Self.dotX + 3.5) * s, r = 6 * s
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
        for t in list { y = openedRow(d, t, y: y, area: area, indent: (Self.dotX + 8 - Self.rowX) * s, active: active) }
        return y + 4 * s
    }

    /// A tab an agent opened: its name, and on the right a dot in its state's color with what's running there (and for
    /// how long) or how it ended; a coding agent in it, its mark and what it's doing.
    private func openedRow(_ d: Paint, _ t: TerminalPane, y: Float, area: UIRect, indent: Float, active: TerminalPane) -> Float {
        showsOpened = true
        let s = d.s
        let id = "opened.\(t.id)"
        let r = UIRect(x: area.x + Self.rowX * s + indent, y: y, width: area.width - Self.rowX * 2 * s - indent, height: (Self.openedHeight(t) - 2) * s)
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
        let sw = min(d.p.width(said, pixels: 11, mono: true) + 2 * s, (r.width - 40 * s) / 2)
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
        d.text(t.tabTitle, UIRect(x: nameX, y: y, width: max(0, sx - 14 * s - nameX), height: 24 * s), pixels: 12)
        d.text(said, UIRect(x: sx, y: y, width: sw, height: 24 * s), pixels: 11, mono: true, color: saidColor, alpha: saidColor == nil ? Self.dimAlpha : 1)
        if let lit = t.attention { litNote(d, lit, UIRect(x: nameX, y: y + 19 * s, width: max(0, r.maxX - 8 * s - nameX), height: 16 * s)) }
        openedTabs[id] = t
        hit(r, id) { [weak self] in self?.open(t) }
        return y + Self.openedHeight(t) * s
    }

    /// How far an opened tab's row takes (with the gap after it), before scaling: taller when it's lit, for its note.
    private static func openedHeight(_ t: TerminalPane) -> Float { t.attention == nil ? 26 : 42 }

    /// A row an agent asked the user to look at (highlight_tab), as on the Mac: lit in the accent.
    private func markLit(_ d: Paint, _ r: UIRect, _ lit: TabAttention?) {
        guard lit != nil, !d.measuring else { return }
        d.p.fill(r, TerminalPalette.accent, TerminalPalette.isDark ? 0.16 : 0.10, radius: 8)
        sol_canvas_stroke_rounded(d.p.canvas.raw, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 8 * d.s, TerminalPalette.accent, 0.65, 1)
    }

    /// A lit row's note, in the accent, on one line (the whole of it, and who asked, on hover).
    private func litNote(_ d: Paint, _ a: TabAttention, _ r: UIRect) {
        let ink = TerminalPalette.isDark ? TerminalPalette.mix(0xFFFFFF, TerminalPalette.accent, 0.25) : TerminalPalette.mix(0x000000, TerminalPalette.accent, 0.15)
        d.text(a.note, r, pixels: 12, color: ink)
    }

    /// A worker's branch line: its branch (yellow, git's branch mark), or the Lead's folder and the files it keeps to
    /// (blue, a split rectangle), as on the Mac.
    private struct Chip {
        let label: String
        let tint: UInt32
        let kind: GitIcons.Kind
    }
    private static let branchTint: UInt32 = 0xE8B93C, sharedTint: UInt32 = 0x78AAFF

    /// What comes before a row's dot: the Lead's star, or its agent's mark (Claude's ✳).
    private enum Mark {
        case lead
        case agent(AgentKind)
    }

    /// A row, as the Mac's: its mark, dot and name, what's on the right (lines changed, or how long, and how full its
    /// context is), its state under the name, a branch line, then what it left running. The y after it.
    private func row(_ d: Paint, id: String, name: String, right: [(String, UInt32)]?, context: (String, UInt32)? = nil, chip: Chip? = nil,
                     status: String, tint: AgentRailStatus.Tint, mark: Mark?,
                     tasks: [AgentTask], y y0: Float, area: UIRect, current: Bool, lit: TabAttention? = nil, own: UInt32? = nil,
                     lineBelow: Float = 0, go: @escaping () -> Void) -> Float {
        let s = d.s, x0 = area.x, w = area.width
        // The same one started several times is one line ("4× …"), long paths cut to their last part (TaskLines).
        let lines = TaskLines.group(tasks.map { ($0.shown, $0.started) }).map { $0.shown() }
        let chipH: Float = chip == nil ? 0 : 22
        // Lit (its tab asks the user to look, highlight_tab): the note under its name.
        let noteH: Float = lit == nil ? 0 : 17
        let h = (50 + noteH + chipH + Float(lines.count) * 17) * s
        let r = UIRect(x: x0 + Self.rowX * s, y: y0, width: w - Self.rowX * 2 * s, height: h)
        markCurrent(d, r, current: current, hovered: hover == id)
        markLit(d, r, lit)
        litNotes[id] = lit
        statuses[id] = status
        let nameY = y0 + 8 * s, mid = y0 + 16 * s
        lastDot = mid - 3.5 * s
        // Its dot in the state it shows (Core's AgentShown: still waiting on something it started is working, a full
        // orange dot); stopped otherwise with something it left running (a server, a watcher), its right half orange.
        let shown: AgentStatus?
        switch tint {
        case .hold: shown = .working
        case .status(let st): shown = st
        case .dim: shown = nil
        }
        let half = !tasks.isEmpty && shown != nil && shown != .working
        // A worker's own color: a line at the row's left, and its name (the dot stays its state's).
        if let own {
            // `lineBelow`: the tabs it opened, listed under it, which the line runs down beside to the last of.
            let below = lineBelow > 0 ? (lineBelow - 1) * s : 0
            if !d.measuring { d.p.fill(UIRect(x: r.x + 2 * s, y: r.y + 7 * s, width: 3 * s, height: h - 14 * s + below), own, 1, radius: 1.5) }
            statuses[id + ".color"] = String(own, radix: 16)
        }
        statuses[id + ".dot"] = (shown.map { "\($0)" } ?? "none") + (half ? " half" : "")
        if !d.measuring {
            // The mark, then the dot.
            switch mark {
            case .lead?:
                let star = TerminalPalette.isDark ? TerminalPalette.mix(0xFFFFFF, TerminalPalette.accent, 0.35) : TerminalPalette.accent
                d.p.icon(0xE734, UIRect(x: x0 + Self.innerX * s, y: mid - 7 * s, width: 13 * s, height: 14 * s), pixels: 10.5, color: star)
            case .agent(let k)?:
                AgentMarks.draw(k, on: d.p.canvas, in: UIRect(x: x0 + Self.innerX * s, y: mid - 6.5 * s, width: 13 * s, height: 13 * s), scale: s)
            case nil: break
            }
            let cx = x0 + (Self.dotX + 3.5) * s
            if let shown {
                AgentDot.draw(on: d.p.canvas, x: cx, y: mid, r: 3.5 * s, status: shown, tasks: !tasks.isEmpty)
            } else {
                sol_canvas_fill_ellipse(d.p.canvas.raw, cx, mid, 3.5 * s, 3.5 * s, d.fg, Self.dimAlpha)
            }
        }
        let nameX = x0 + Self.nameX * s, end = x0 + w - Self.innerX * s
        // The right column is for short things (+42 −7, 38s): its context after the rest ("48m · 34% ctx"), left out when
        // that would take more than two fifths of the row, and said on the branch line instead.
        let fits: ([(String, UInt32)]) -> Bool = { $0.reduce(0) { $0 + d.p.width($1.0, pixels: 11, mono: true) } <= (end - nameX) * 0.4 }
        let withContext = context.map { (right.map { $0 + [(" \u{00B7} ", Self.dim)] } ?? []) + [$0] }
        let shownRight = withContext.flatMap { fits($0) ? $0 : nil } ?? right
        let contextBelow = withContext.map { !fits($0) } ?? false ? context : nil
        if let context { statuses[id + ".ctx"] = context.0 + (contextBelow != nil ? " (below)" : "") }
        var rightW: Float = 0
        if let right = shownRight, fits(right) {
            rightW = right.reduce(0) { $0 + d.p.width($1.0, pixels: 11, mono: true) }
            var x = end - rightW
            for (t, c) in right {
                let tw = d.p.width(t, pixels: 11, mono: true)
                d.text(t, UIRect(x: x, y: nameY + 1.5 * s, width: tw + 2 * s, height: 15 * s), pixels: 11, mono: true, color: c)
                x += tw
            }
            rightW += 8 * s
        }
        d.text(name, UIRect(x: nameX, y: nameY, width: max(end - nameX - rightW, 0), height: 17 * s), pixels: 13, semibold: true,
               color: own.map { WorkerTint.text($0) })
        if let lit { litNote(d, lit, UIRect(x: nameX, y: nameY + 19 * s, width: max(end - nameX, 0), height: 16 * s)) }
        d.text(status, UIRect(x: nameX, y: nameY + (19 + noteH) * s, width: max(end - nameX, 0), height: 16 * s), pixels: 12, alpha: Self.statusAlpha)
        var ty = nameY + (38 + noteH) * s
        if let chip {
            // The context it had no room for on the right, at this line's end.
            let below = contextBelow.map { ($0.0, $0.1, d.p.width($0.0, pixels: 11, mono: true)) }
            let room = end - nameX - (below.map { $0.2 + 8 * s } ?? 0)
            let cw = min(room, d.p.width(chip.label, pixels: 11, mono: true) + 32 * s)
            let c = UIRect(x: nameX, y: ty, width: max(0, cw), height: 17 * s)
            let dark = TerminalPalette.isDark
            if !d.measuring {
                d.p.fill(c, chip.tint, dark ? 0.16 : 0.18, radius: 5)
                GitIcons.draw(chip.kind, in: UIRect(x: c.x + 6 * s, y: c.y, width: 12 * s, height: c.height), on: d.p.canvas, scale: s,
                              color: dark ? chip.tint : TerminalPalette.mix(0x000000, chip.tint, 0.35), alpha: 1, points: 11)
            }
            let ink = dark ? TerminalPalette.mix(0xFFFFFF, chip.tint, 0.45) : TerminalPalette.mix(0x000000, chip.tint, 0.5)
            d.text(chip.label, UIRect(x: c.x + 22 * s, y: c.y + 1 * s, width: max(0, c.width - 28 * s), height: 15 * s), pixels: 11, mono: true, color: ink)
            if let below {
                d.text(below.0, UIRect(x: end - below.2, y: c.y + 1 * s, width: below.2 + 2 * s, height: 15 * s), pixels: 11, mono: true, color: below.1)
            }
            ty += chipH * s
        }
        for l in lines {
            d.text(l, UIRect(x: nameX, y: ty, width: max(end - nameX, 0), height: 16 * s), pixels: 11.5, mono: true, alpha: Self.dimAlpha)
            ty += 17 * s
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

    /// A file or page an agent opened (shown without its terminal): what clicking it does is the user's to choose.
    private static func isFile(_ t: TerminalPane) -> Bool { !t.showsTerminal && !t.editors.isEmpty }

    /// A tab an agent opened, clicked: a file or page as Settings say (its tab, or split view), anything else its tab.
    private func open(_ t: TerminalPane, full: Bool = false) {
        guard Self.isFile(t) else { return go(t) }
        if AppSettings.shared.agentFilesInSplit && !full { showInSplit(t) } else { showFull(t) }
        invalidate()
    }

    /// Its right-click menu, for a tab an agent opened: the other of what a click does, and Close Tab.
    func menu(at id: String) -> [MenuItem]? {
        guard id.hasPrefix("opened."), let t = openedTabs[id] else { return nil }
        var items: [MenuItem] = []
        if Self.isFile(t) {
            items.append(AppSettings.shared.agentFilesInSplit ? MenuItem(title: "Open in Full View", run: { [weak self] in self?.open(t, full: true) })
                                                               : MenuItem(title: "Open in Split View", run: { [weak self] in self?.showInSplit(t); self?.invalidate() }))
        } else {
            items.append(MenuItem(title: "Go to Tab", run: { [weak self] in self?.go(t) }))
        }
        items.append(.separator)
        items.append(MenuItem(title: "Close Tab", run: { [weak t] in if let t { t.host?.closePane(t) } }))
        return items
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
        if message == Win.WM_RBUTTONUP, let h = hits.last(where: { $0.rect.contains(x, y) }), let items = menu(at: h.id) { showMenu(items, x, y) }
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
        if id == "new" { return "Start Claude Code here as a project's Lead, able to start workers" }
        if id == "addWorker" { return "Start a worker of your own in this project" }
        if id == "review" { return "Look over what the workers that are done changed" }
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
