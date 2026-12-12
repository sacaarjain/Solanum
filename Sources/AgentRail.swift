import AppKit

// The agent rail: the file sidebar's Agents side (its switch is on the sidebar's title row). It follows the tab shown,
// as the file tree follows its terminal. A project's tab shows the project: its Lead and what it's waiting on, each
// worker with what it has changed (or how long it's been going) and what it's doing (its latest tool call, or ready to
// review and whether it merges cleanly, or waiting for you), what it left running, and the project's other tabs. Any
// other tab shows its own agent and offers to make it a project (every agent in Solanum is the pill's to list). A click
// goes to that tab; a worker's right-click menu shows its changes or stops it.

extension Notification.Name {
    /// The agents running changed (AgentsRunning's refresh found something new).
    static let solanumAgentsChanged = Notification.Name("SolanumAgentsChanged")
}

final class AgentRailView: PageCanvas {
    /// Git Changes for a folder (a worker's worktree).
    var onOpenGitChanges: ((String) -> Void)?
    var onNewProject: (() -> Void)?

    private static let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let nameFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let lineFont = NSFont.systemFont(ofSize: 11.5)
    private static let sectionFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
    private static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    private static let taskFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)

    /// What each row is, by its id, from the last render (for clicks and its menu).
    private enum Target {
        case pane(TerminalView)
        case worker(TerminalView, WorkerInfo)
        case tab(TabSession)
        /// A tab an agent opened (open_tab), listed under it.
        case opened(TabSession)
    }
    private var targets: [String: Target] = [:]
    /// Where the last row's dot was drawn (the tabs its agent opened hang from it).
    private var lastDot: CGFloat = 0
    private var minuteTimer: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        for name in [Notification.Name.solanumProjectsChanged, .solanumAgentsChanged] {
            NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { minuteTimer?.invalidate() }

    @objc private func changed(_ n: Notification) {
        guard !isHiddenOrHasHiddenAncestor else { return }
        resize()
    }

    /// Fits its height to what it shows (it's in a scroll view), and redraws.
    func resize() {
        let h = max(measure(), (enclosingScrollView?.contentSize.height ?? 0))
        if abs(frame.height - h) > 0.5 { setFrameSize(NSSize(width: frame.width, height: h)) }
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        minuteTimer?.invalidate()
        minuteTimer = nil
        guard window != nil else { return }
        // How long workers have been going moves on; so do the commands in tabs agents opened (every few seconds, while
        // some are listed).
        var ticks = 0
        minuteTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            ticks += 1
            guard let self, !self.isHiddenOrHasHiddenAncestor else { return }
            if ticks % 6 == 0 || self.showsOpened { self.needsDisplay = true }
        }
    }

    override func tip(for id: String) -> String? {
        if id.hasPrefix("worker.") { return "Go to this worker's tab (right-click for its changes)" }
        if id.hasPrefix("lead.") || id.hasPrefix("agent.") || id.hasPrefix("tab.") || id.hasPrefix("opener.") { return "Go to this tab" }
        if id.hasPrefix("opened.") { return "Go to this tab, which its agent opened (right-click to close it)" }
        if id == "new" { return "Start Claude Code here, able to start workers" }
        return nil
    }

    // MARK: What's shown

    private struct Project {
        let info: ProjectInfo
        let column: TabColumn
        let group: TabGroup
    }

    /// The tab the window shows (the rail follows it, as the file tree follows its terminal).
    private var activeTab: TabSession? { (window?.windowController as? TerminalWindowController)?.activeTab }

    /// The active tab's project, if it's in one.
    private var project: Project? {
        guard let t = activeTab, let c = t.owner as? TabColumn, let g = t.group, let p = g.project else { return nil }
        return Project(info: p, column: c, group: g)
    }

    /// A path cut to fit `width` from the front, keeping its last folders: "…/Projects/Solanum".
    private static func fit(_ path: String, _ width: CGFloat) -> String {
        guard PageCanvas.textWidth(path, lineFont) > width else { return path }
        var parts = path.split(separator: "/").map(String.init)
        while parts.count > 1 {
            parts.removeFirst()
            let s = "…/" + parts.joined(separator: "/")
            if PageCanvas.textWidth(s, lineFont) <= width { return s }
        }
        return "…/" + (parts.last ?? path)
    }

    private static func elapsed(_ since: Date) -> String {
        let m = Int(Date().timeIntervalSince(since) / 60)
        return m < 1 ? "<1m" : m < 60 ? "\(m)m" : "\(m / 60)h \(m % 60)m"
    }

    /// The pane's agent, if one's running there.
    private static func agent(_ p: TerminalView?) -> AgentInfo? {
        guard let p, !p.exited, p.pty?.hasForegroundJob == true || p.devPretendingClaude else { return nil }
        return p.agent
    }

    /// A worker's state in words, and the color of its dot.
    private func workerStatus(_ w: WorkerInfo, _ pane: TerminalView) -> (String, NSColor) {
        let grey = th.dimText
        if pane.exited { return ("Ended", grey) }
        if pane.pendingCommand != nil || !pane.hasStarted { return ("Starting…", grey) }
        guard let a = Self.agent(pane) else { return ("Claude Code ended", grey) }
        switch a.status {
        case .working:
            return ("Working" + (w.live.activity.map { " · " + $0 } ?? ""), a.status.color)
        case .waiting:
            return ("Needs you · in its tab", a.status.color)
        case .failed:
            return ("Stopped with an error", a.status.color)
        case .done:
            if let h = pane.hold { return (h.label, h.color) }
            var s = w.live.commits > 0 ? "Ready to review" : "Done"
            if case .uncommitted(let files)? = w.lastMerge, w.live.commits > 0 {
                s += " · commit your changes to \(files.count == 1 ? files[0] : "\(files.count) files") first"
            } else if case .conflicts(let files)? = w.lastMerge, w.live.commits > 0 {
                s += " · conflicts in \(files.count) file\(files.count == 1 ? "" : "s")"
            } else if w.lastMerge == .clean, w.live.commits > 0 {
                s += " · merges cleanly"
            }
            if w.live.uncommitted > 0 { s += " · \(w.live.uncommitted) uncommitted" }
            return (s, a.status.color)
        }
    }

    private func leadStatus(_ p: Project, _ pane: TerminalView?) -> (String, NSColor) {
        guard let a = Self.agent(pane) else { return ("Claude Code isn't running", th.dimText) }
        switch a.status {
        case .working: return ("Working", a.status.color)
        case .waiting: return ("Needs you", a.status.color)
        case .failed: return ("Stopped with an error", a.status.color)
        case .done:
            // A worker that needs you, first: it's what holds the project up.
            let asking = p.column.tabs(in: p.group).compactMap { t -> String? in
                guard let w = t.worker, Self.agent(t.focusedPane)?.status == .waiting else { return nil }
                return w.name
            }
            if !asking.isEmpty { return (asking.joined(separator: ", ") + (asking.count == 1 ? " needs you" : " need you"), AgentStatus.waiting.color) }
            if let pane, case .command? = pane.hold, let h = pane.hold { return (h.label, h.color) }
            if !p.info.pending.isEmpty { return ("\(p.info.pending.count) report\(p.info.pending.count == 1 ? "" : "s") to read", AgentHold.workers([]).color) }
            if let h = pane?.hold, case .workers(let names) = h, !names.isEmpty { return ("Waiting on " + names.joined(separator: ", "), h.color) }
            return ("Done", a.status.color)
        }
    }

    private func tasks(of pane: TerminalView) -> [AgentTask] {
        AgentsRunning.shared.tasks(of: pane)
    }

    // MARK: Drawing

    override func render() -> CGFloat {
        targets = [:]
        let pad: CGFloat = 12, w = bounds.width
        var y: CGFloat = 8
        if let p = project { return project(p, y: y, pad: pad, width: w) + 8 }

        // Not a project's tab: its own agent, if one's running, and the offer to make it a project.
        let tab = activeTab
        // Opened by an agent: that agent first, with the tabs it opened (this one lit).
        if let tab, let by = Projects.opener(of: tab), let byTab = by.tab, byTab !== tab {
            y = section("OPENED BY", y: y, pad: pad)
            let id = "opener.\(by.paneID)"
            targets[id] = .pane(by)
            let a = Self.agent(by)
            y = row(id: id, name: byTab.title, right: nil, status: a?.status.label.capitalizedFirst ?? "Its agent isn't running",
                    dot: a?.status.color ?? th.dimText, mark: a?.kind, tasks: tasks(of: by), y: y, pad: pad, width: w)
            y = openedRows(by, y: y, pad: pad, width: w) + 6
            // Not a place to start a project from: that's its agent's tab.
            if !tab.panes.contains(where: { Self.agent($0) != nil }) { return y + 8 }
        }
        let here = (tab?.panes ?? []).filter { Self.agent($0) != nil }
        if !here.isEmpty, let tab {
            y = section("THIS TAB", y: y, pad: pad)
            for pane in here {
                guard let a = Self.agent(pane) else { continue }
                let id = "agent.\(pane.paneID)"
                targets[id] = .pane(pane)
                y = row(id: id, name: tab.title, right: nil, status: a.status.label.capitalizedFirst, dot: a.status.color, mark: a.kind,
                        tasks: tasks(of: pane), y: y, pad: pad, width: w, current: true)
                y = openedRows(pane, y: y, pad: pad, width: w)
            }
            y += 6
        }
        // Tabs opened from here by an agent that's since ended.
        let orphans = (tab?.panes ?? []).filter { Self.agent($0) == nil }.flatMap { Projects.opened(by: $0) }
        if !orphans.isEmpty {
            y = section("TABS OPENED FROM HERE", y: y, pad: pad)
            for t in orphans { y = openedRow(t, y: y, pad: pad, width: w, indent: 0) }
            y += 6
        }
        y += 8
        let note = here.isEmpty
            ? "This tab isn't a project. Start one here: Claude Code in this tab can then hand pieces of your request to workers in tabs beside it, and they show here."
            : "This tab isn't a project. Ask Claude Code here to split the work, or start a new project: its workers show here."
        y += paragraph(note, Self.lineFont, th.dimText, x: pad + 4, y: y, width: w - pad * 2 - 8) + 12
        button("New Project Here", id: "new", x: pad + 4, y: y, height: 26, symbol: "sparkles") { [weak self] in self?.onNewProject?() }
        y += 26 + 14
        let elsewhere = AgentsRunning.shared.entries.count - (here.isEmpty ? 0 : 1)
        if elsewhere > 0 {
            y += paragraph("\(elsewhere) more running in other tabs: the agents pill lists them.", Self.lineFont, th.dimText, x: pad + 4, y: y, width: w - pad * 2 - 8) + 4
        }
        return y + 8
    }

    private func section(_ title: String, y: CGFloat, pad: CGFloat) -> CGFloat {
        text(title, Self.sectionFont, th.dimText, x: pad + 2, y: y + 6, width: bounds.width - pad * 2)
        return y + 22
    }

    private func project(_ p: Project, y y0: CGFloat, pad: CGFloat, width w: CGFloat) -> CGFloat {
        var y = y0
        let tabs = p.column.tabs(in: p.group)
        let workers = tabs.compactMap { t in t.worker.map { (t, $0) } }
        // The project: its name (in its group's color, as on its chip) and where it is.
        let chip = NSRect(x: pad + 2, y: y + 5, width: 8, height: 8)
        fill(chip, p.group.color.color, radius: 4)
        text(p.info.name, Self.titleFont, th.foreground, x: pad + 16, y: y, width: w - pad * 2 - 16)
        y += 19
        let count = " · \(workers.count) worker\(workers.count == 1 ? "" : "s")"
        let room = w - pad * 2 - 16 - PageCanvas.textWidth(count, Self.lineFont)
        text(Self.fit(FilePaths.abbreviate(p.info.folder, home: NSHomeDirectory()), room) + count, Self.lineFont, th.dimText, x: pad + 16, y: y, width: w - pad * 2 - 16)
        y += 18

        let leadPane = Projects.allPanes.first { $0.paneID == p.info.leadPane }
        y = section("LEAD", y: y, pad: pad)
        if let lp = leadPane {
            let id = "lead.\(lp.paneID)"
            targets[id] = .pane(lp)
            let (s, c) = leadStatus(p, lp)
            y = row(id: id, name: "Lead", right: nil, status: s, dot: c, mark: Self.agent(lp)?.kind, tasks: tasks(of: lp), y: y, pad: pad, width: w, current: lp.tab === activeTab)
            for pane in lp.tab?.panes ?? [lp] { y = openedRows(pane, y: y, pad: pad, width: w) }
        }

        if !workers.isEmpty {
            y = section("WORKERS", y: y, pad: pad)
            for (t, info) in workers {
                let pane = t.focusedPane
                let id = "worker.\(pane.paneID)"
                targets[id] = .worker(pane, info)
                let (s, c) = workerStatus(info, pane)
                let right: [(String, NSColor)]
                if info.live.added + info.live.removed > 0 {
                    right = [("+\(info.live.added)", th.ansi[2]), (" −\(info.live.removed)", th.ansi[1])]
                } else {
                    right = [(Self.elapsed(info.started), th.dimText)]
                }
                y = row(id: id, name: info.name, right: right, status: s, dot: c, mark: Self.agent(pane)?.kind, tasks: tasks(of: pane), y: y, pad: pad, width: w, current: t === activeTab)
                for p in t.panes { y = openedRows(p, y: y, pad: pad, width: w) }
            }
        }

        // The project's other tabs: not ones listed under the agent that opened them.
        let listed = Set(([p.info.lead].compactMap { $0 } + workers.map(\.0)).flatMap(\.panes).map(\.paneID))
        let rest = tabs.filter { t in t !== p.info.lead && t.worker == nil && !(t.opener.map { listed.contains($0.pane) } ?? false) }
        if !rest.isEmpty {
            y = section("TABS", y: y, pad: pad)
            for t in rest {
                guard let i = p.column.tabs.firstIndex(of: t) else { continue }
                let id = "tab.\(ObjectIdentifier(t).hashValue).\(i)"
                targets[id] = .tab(t)
                let r = NSRect(x: pad - 4, y: y, width: w - pad * 2 + 8, height: 24)
                markCurrent(r, current: t === activeTab, hovered: hover == id)
                symbol("terminal", NSRect(x: pad, y: y, width: 14, height: 24), th.dimText, size: 10)
                // Its lowercase centered on the icon (as the rows above center theirs on their dots).
                text(t.title, Self.lineFont, th.foreground, x: pad + 20, y: AtlassianHeader.textY(Self.lineFont, in: r) + 0.5, width: w - pad * 2 - 24)
                hit(r, id) { [weak self] in self?.go(id) }
                y += 26
            }
        }
        return y
    }

    /// Some tabs agents opened are listed (their commands' states move on, so it's redrawn every few seconds).
    private var showsOpened: Bool { targets.values.contains { if case .opened = $0 { return true } else { return false } } }

    /// The tabs `pane`'s agent opened, under its row. The y after them.
    private func openedRows(_ pane: TerminalView, y y0: CGFloat, pad: CGFloat, width w: CGFloat) -> CGFloat {
        var y = y0 + 2
        let list = Projects.opened(by: pane)
        guard !list.isEmpty else { return y0 }
        // A line down from under the agent's dot, curving into each tab it opened: one stroke, rounded.
        let x = pad + 5.5, r: CGFloat = 6, h: CGFloat = 26
        if !measuring {
            let path = NSBezierPath()
            let lastMid = y + CGFloat(list.count - 1) * h + h / 2
            path.move(to: NSPoint(x: x, y: lastDot + 12))
            path.line(to: NSPoint(x: x, y: lastMid - r))
            for i in list.indices {
                let mid = y + CGFloat(i) * h + h / 2
                path.move(to: NSPoint(x: x, y: mid - r))
                path.curve(to: NSPoint(x: x + r, y: mid), controlPoint1: NSPoint(x: x, y: mid - r * 0.45), controlPoint2: NSPoint(x: x + r * 0.45, y: mid))
                path.line(to: NSPoint(x: x + 11, y: mid))
            }
            path.lineWidth = 1.25
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            th.dimText.withAlphaComponent(0.4).setStroke()
            path.stroke()
        }
        for t in list { y = openedRow(t, y: y, pad: pad, width: w, indent: 20) }
        return y + 4
    }

    /// How long, briefly: 12s, 4m, 1h 5m.
    private static func short(_ d: TimeInterval) -> String {
        let s = max(0, Int(d))
        return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h \(s % 3600 / 60)m"
    }

    /// A tab an agent opened: its name, and on the right a dot in its state's color with what's running there (and for
    /// how long) or how it ended.
    private func openedRow(_ t: TabSession, y: CGFloat, pad: CGFloat, width w: CGFloat, indent: CGFloat) -> CGFloat {
        let id = "opened.\(ObjectIdentifier(t).hashValue)"
        targets[id] = .opened(t)
        let r = NSRect(x: pad - 4 + indent, y: y, width: w - pad * 2 + 8 - indent, height: 24)
        markCurrent(r, current: t === activeTab, hovered: hover == id)
        // A coding agent running in it (an Antigravity or Codex it started): shown as one, its mark and what it's doing.
        if let a = t.agent {
            let said: String
            switch a.status {
            case .working: said = "working"
            case .waiting: said = "needs you"
            case .done: said = "done"
            case .failed: said = "failed"
            }
            let sw = min(PageCanvas.textWidth(said, Self.countFont) + 1, (r.width - 40) / 2)
            let sx = r.maxX - 8 - sw
            if !measuring { _ = a.draw(at: r.minX + 5, midY: y + 12) }
            let nameX = r.minX + 5 + AgentInfo.markSide + 3 + 6 + 6
            text(t.title, Self.lineFont, th.foreground, x: nameX, y: y + 4.5, width: sx - 8 - nameX)
            text(said, Self.countFont, a.status == .waiting ? a.status.color : th.dimText, x: sx, y: y + 5, width: sw)
            hit(r, id) { [weak self] in self?.go(id) }
            return y + 26
        }
        let (_, state) = t.openedState()
        let dot: NSColor, said: String
        let running = t.focusedPane.terminal.currentBlock.flatMap { $0.state == .running ? $0.duration : nil }
        switch state {
        case .running: dot = AgentStatus.working.color; said = running.map { "running " + Self.short($0) } ?? "running"
        case .starting: dot = AgentStatus.working.color; said = "starting"
        case .ok: dot = th.ansi[2]; said = "done"
        case .failed:
            dot = th.ansi[1]
            said = "exit \(t.focusedPane.terminal.blocks.last { $0.state == .finished && !$0.command.isEmpty && !$0.restored }?.exitCode ?? 1)"
        case .idle: dot = th.dimText.withAlphaComponent(0.6); said = "idle"
        case .ended: dot = th.dimText.withAlphaComponent(0.6); said = "ended"
        }
        let sw = min(PageCanvas.textWidth(said, Self.countFont) + 1, (r.width - 40) / 2)
        let sx = r.maxX - 8 - sw
        symbol("terminal", NSRect(x: r.minX + 5, y: y, width: 14, height: 24), th.dimText, size: 10)
        text(t.title, Self.lineFont, th.foreground, x: r.minX + 24, y: y + 4.5, width: sx - 14 - (r.minX + 24))
        fill(NSRect(x: sx - 11, y: y + 9, width: 6, height: 6), dot, radius: 3)
        text(said, Self.countFont, state == .failed ? th.ansi[1] : th.dimText, x: sx, y: y + 5, width: sw)
        hit(r, id) { [weak self] in self?.go(id) }
        return y + 26
    }

    /// The tab the window shows: its row lit.
    private func markCurrent(_ r: NSRect, current: Bool, hovered: Bool) {
        if current {
            fill(r, th.accent.withAlphaComponent(th.isDark ? 0.18 : 0.13), radius: PageCanvas.radius)
        } else if hovered {
            fill(r, th.foreground.withAlphaComponent(0.07), radius: PageCanvas.radius)
        }
    }

    /// A row: its dot and name, what's on the right (lines changed, or how long), its state under them, then what it left
    /// running. The y after it.
    private func row(id: String, name: String, right: [(String, NSColor)]?, status: String, dot: NSColor, mark: AgentKind? = nil, tasks: [AgentTask],
                     y y0: CGFloat, pad: CGFloat, width w: CGFloat, current: Bool = false) -> CGFloat {
        // The same one started several times is one line ("4× …"), long paths cut to their last part (TaskLines).
        let lines = TaskLines.group(tasks.map { ($0.shown, $0.started) }).map { $0.shown() }
        let h: CGFloat = 40 + CGFloat(lines.count) * 15
        let r = NSRect(x: pad - 4, y: y0, width: w - pad * 2 + 8, height: h)
        markCurrent(r, current: current, hovered: hover == id)
        fill(NSRect(x: pad + 2, y: y0 + 10, width: 7, height: 7), dot, radius: 3.5)
        lastDot = y0 + 10
        var rightW: CGFloat = 0
        if let right {
            rightW = right.reduce(0) { $0 + PageCanvas.textWidth($1.0, Self.countFont) }
            var x = w - pad - rightW
            for (s, c) in right {
                text(s, Self.countFont, c, x: x, y: y0 + 5, width: PageCanvas.textWidth(s, Self.countFont) + 1)
                x += PageCanvas.textWidth(s, Self.countFont)
            }
        }
        // Its agent's mark (Claude, Codex, Antigravity…) after the dot, the name after it.
        var nameX = pad + 16
        if let mark {
            if !measuring { mark.drawMark(in: NSRect(x: nameX, y: y0 + 6.5, width: 13, height: 13)) }
            nameX += 18
        }
        text(name, Self.nameFont, th.foreground, x: nameX, y: y0 + 4, width: w - pad - nameX - rightW - 6)
        text(status, Self.lineFont, th.dimText, x: pad + 16, y: y0 + 21, width: w - pad * 2 - 16)
        var ty = y0 + 38
        for l in lines {
            text(l, Self.taskFont, th.dimText, x: pad + 16, y: ty, width: w - pad * 2 - 16)
            ty += 15
        }
        hit(r, id) { [weak self] in self?.go(id) }
        return y0 + h + 2
    }

    // MARK: Clicks

    private func go(_ id: String) {
        switch targets[id] {
        case .pane(let p)?, .worker(let p, _)?: AgentsRunning.shared.go(to: p)
        case .tab(let t)?, .opened(let t)?:
            guard let c = t.owner as? TabColumn, let i = c.tabs.firstIndex(of: t) else { return }
            c.owner?.focus(c)
            c.select(index: i)
        case nil: break
        }
    }

    override func rightMouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        guard let h = hits.last(where: { $0.rect.contains(p) }), let target = targets[h.id] else { return super.rightMouseDown(with: e) }
        let menu = NSMenu()
        func item(_ title: String, _ action: @escaping () -> Void) {
            menu.addItem(ActionMenuItem(title, action))
        }
        item("Go to Tab") { [weak self] in self?.go(h.id) }
        if case .worker(let pane, let w) = target {
            if let wt = w.worktree {
                item("Show Its Changes") { [weak self] in self?.onOpenGitChanges?(wt.folder) }
                menu.addItem(.separator())
                item("Stop Worker…") { Self.close(pane) }
            } else {
                menu.addItem(.separator())
                item("Stop Worker") { Self.close(pane) }
            }
        }
        if case .opened(let t) = target, let c = t.owner as? TabColumn {
            menu.addItem(.separator())
            item("Close Tab") { c.closeTabs([t]) }
        }
        NSMenu.popUpContextMenu(menu, with: e, for: self)
    }

    private static func close(_ pane: TerminalView) {
        guard let tab = pane.tab, let c = tab.owner as? TabColumn else { return }
        Projects.stopWorkers([tab], in: c)
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
