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
    }
    private var targets: [String: Target] = [:]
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
        // How long workers have been going moves on.
        minuteTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self, !self.isHiddenOrHasHiddenAncestor else { return }
            self.needsDisplay = true
        }
    }

    override func tip(for id: String) -> String? {
        if id.hasPrefix("worker.") { return "Go to this worker's tab (right-click for its changes)" }
        if id.hasPrefix("lead.") || id.hasPrefix("agent.") || id.hasPrefix("tab.") { return "Go to this tab" }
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
            if !p.info.pending.isEmpty { return ("\(p.info.pending.count) report\(p.info.pending.count == 1 ? "" : "s") to read", a.status.color) }
            let busy = p.column.tabs(in: p.group).compactMap { t -> String? in
                guard let w = t.worker, Self.agent(t.focusedPane)?.status == .working else { return nil }
                return w.name
            }
            return (busy.isEmpty ? "Done" : "Waiting on " + busy.joined(separator: ", "), a.status.color)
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
        let here = (tab?.panes ?? []).filter { Self.agent($0) != nil }
        if !here.isEmpty, let tab {
            y = section("THIS TAB", y: y, pad: pad)
            for pane in here {
                guard let a = Self.agent(pane) else { continue }
                let id = "agent.\(pane.paneID)"
                targets[id] = .pane(pane)
                y = row(id: id, name: tab.title, right: nil, status: a.status.label.capitalizedFirst, dot: a.status.color,
                        tasks: tasks(of: pane), y: y, pad: pad, width: w, current: true)
            }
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
            y = row(id: id, name: "Lead", right: nil, status: s, dot: c, tasks: tasks(of: lp), y: y, pad: pad, width: w, current: lp.tab === activeTab)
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
                y = row(id: id, name: info.name, right: right, status: s, dot: c, tasks: tasks(of: pane), y: y, pad: pad, width: w, current: t === activeTab)
            }
        }

        let rest = tabs.filter { $0 !== p.info.lead && $0.worker == nil }
        if !rest.isEmpty {
            y = section("TABS", y: y, pad: pad)
            for t in rest {
                guard let i = p.column.tabs.firstIndex(of: t) else { continue }
                let id = "tab.\(ObjectIdentifier(t).hashValue).\(i)"
                targets[id] = .tab(t)
                let r = NSRect(x: pad - 4, y: y, width: w - pad * 2 + 8, height: 24)
                markCurrent(r, current: t === activeTab, hovered: hover == id)
                symbol("terminal", NSRect(x: pad, y: y, width: 14, height: 24), th.dimText, size: 10)
                text(t.title, Self.lineFont, th.foreground, x: pad + 20, y: y + 4, width: w - pad * 2 - 24)
                hit(r, id) { [weak self] in self?.go(id) }
                y += 26
            }
        }
        return y
    }

    /// The tab the window shows: its row lit, with a bar at its left, as a sidebar marks what's open.
    private func markCurrent(_ r: NSRect, current: Bool, hovered: Bool) {
        if current {
            fill(r, th.accent.withAlphaComponent(th.isDark ? 0.18 : 0.13), radius: PageCanvas.radius)
            fill(NSRect(x: r.minX, y: r.minY + 6, width: 3, height: r.height - 12), th.accent, radius: 1.5)
        } else if hovered {
            fill(r, th.foreground.withAlphaComponent(0.07), radius: PageCanvas.radius)
        }
    }

    /// A row: its dot and name, what's on the right (lines changed, or how long), its state under them, then what it left
    /// running. The y after it.
    private func row(id: String, name: String, right: [(String, NSColor)]?, status: String, dot: NSColor, tasks: [AgentTask],
                     y y0: CGFloat, pad: CGFloat, width w: CGFloat, current: Bool = false) -> CGFloat {
        let lines = tasks.map { t -> String in
            let s = max(0, Int(-t.started.timeIntervalSinceNow))
            return "▸ \(t.shown) · " + (s < 60 ? "<1m" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h \(s % 3600 / 60)m")
        }
        let h: CGFloat = 40 + CGFloat(lines.count) * 15
        let r = NSRect(x: pad - 4, y: y0, width: w - pad * 2 + 8, height: h)
        markCurrent(r, current: current, hovered: hover == id)
        fill(NSRect(x: pad + 2, y: y0 + 10, width: 7, height: 7), dot, radius: 3.5)
        var rightW: CGFloat = 0
        if let right {
            rightW = right.reduce(0) { $0 + PageCanvas.textWidth($1.0, Self.countFont) }
            var x = w - pad - rightW
            for (s, c) in right {
                text(s, Self.countFont, c, x: x, y: y0 + 5, width: PageCanvas.textWidth(s, Self.countFont) + 1)
                x += PageCanvas.textWidth(s, Self.countFont)
            }
        }
        text(name, Self.nameFont, th.foreground, x: pad + 16, y: y0 + 4, width: w - pad * 2 - 16 - rightW - 6)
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
        case .tab(let t)?:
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
