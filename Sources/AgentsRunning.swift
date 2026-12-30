import AppKit

// "3 agents running": a frosted pill in the top right of each window's focused terminal (above the files-changed pill,
// which is the pane's own) while coding agents run anywhere in Solanum, with a dot for each one's state. Clicking it
// grows it into a frosted panel, as the files-changed pill does: a row for every tab running one, in any window, the
// agents that need you first; clicking a row goes to that tab.
//
// It also says when an agent finishes, or stops to ask you something, in a tab you're not looking at (in place of the
// corner card): the pill announces it for a few seconds ("✓ T1 finished · 4m"), then keeps a "1 new" badge and a ring
// on that agent's dot, and its row in the list has your prompt, the start of the reply and how long it worked, until you
// go to that tab.
//
// And what each agent left running (Claude Code's background shells, see AgentTasks): its row lists them, its status
// says how many, its dot in the pill is half orange while it's stopped but they run, and one finishing while you're
// elsewhere is announced as its news ("T1 · pytest finished").

/// Every agent running in Solanum, and which pane in each window shows the pill.
final class AgentsRunning {
    static let shared = AgentsRunning()

    /// An agent that finished (or stopped to ask something) while you weren't looking: what it was asked, the start of
    /// its reply, and how long it worked.
    struct Note {
        let status: AgentStatus
        let prompt: String?
        let reply: String?
        let worked: TimeInterval
        /// A background task that finished (its command), rather than the agent itself.
        var task: String?
        var at = Date()
    }

    struct Entry {
        weak var pane: TerminalView?
        let info: AgentInfo
        /// Unseen news from it.
        let note: Note?
        /// "Group › Tab", or the tab's name.
        let place: String
        /// The tab's name, and its group's name and color (shown as the tab bar's chip) when it's in one.
        let title: String
        let group: (name: String, color: NSColor)?
        /// Which window it's in (1-based), said only when there are several.
        let window: Int
        /// What it left running (background tasks), oldest first.
        var tasks: [AgentTask] = []
        /// What it's doing in the rail's words (AgentWords): "Working · Edit Foo.swift", "Asking · …"; for a project
        /// folded into one entry, what its agents are doing ("1 ready · 2 working").
        var words: String? = nil
        /// A worker done with work to review: the pill counts it "ready".
        var ready = false
        /// The state it shows (TerminalView.shownStatus: still waiting on something is working), when it differs.
        var shownState: AgentStatus? = nil
        /// Its project's group, or its tab's (the pill and the edge strip keep a project's dots together).
        weak var cluster: TabGroup? = nil

        /// What it's still waiting on, stopped (see AgentHold): a project's entry is its Lead's.
        var hold: AgentHold? { info.status == .done ? pane?.hold : nil }
        var shown: AgentStatus { shownState ?? info.status }
        var color: NSColor { shown.color }
        var label: String { words ?? hold?.label ?? info.status.label }

        /// Its dot in `d`, filled in the color of the state it shows; stopped otherwise with background tasks running
        /// (a server, a watcher), its right half in the working color.
        func drawDot(in d: NSRect) {
            shown.color.setFill()
            NSBezierPath(ovalIn: d).fill()
            guard !tasks.isEmpty, shown != .working, let ctx = NSGraphicsContext.current?.cgContext else { return }
            ctx.saveGState()
            ctx.clip(to: NSRect(x: d.midX, y: d.minY, width: d.width / 2, height: d.height))
            AgentStatus.working.color.setFill()
            NSBezierPath(ovalIn: d).fill()
            ctx.restoreGState()
        }
    }

    /// One for each tab running an agent, a project folded into its Lead's (the agents list's rows).
    private(set) var entries: [Entry] = []
    /// Every agent, a project's workers each on their own (the pill's count and dots).
    private(set) var all: [Entry] = []
    /// Every agent as `all` has them, each project's (or group's) together, but in tab order across the windows rather
    /// than the window's own first: the edge strip's, which stay put as you go from tab to tab. Once you've dragged the list
    /// into an order of your own, in that.
    private(set) var inTabOrder: [Entry] = []

    /// The pills laid out again at the next refresh (one folded or opened its projects, so its width changes).
    func relayoutPills() {
        signature = []
        // Now, not at the next turn of the run loop: the click that folded them redraws the pill first, which drew its
        // new dots in its old frame (sticking out on the right) until the refresh resized it.
        pending = false
        refresh()
    }
    /// The note the pills are announcing now, and whose (for a few seconds after it comes).
    private(set) var announcing: (pane: TerminalView, note: Note)?
    private var announceEnd: DispatchWorkItem?
    static let announceTime: TimeInterval = 6
    /// Unseen notes, for the pill's badge.
    var unseen: Int { entries.filter { $0.note != nil }.count }
    private var signature: [String] = []
    private var rawSignature: [String] = []

    /// What `pane`'s agent left running (background tasks), from the last scan.
    func tasks(of pane: TerminalView) -> [AgentTask] { tasks[ObjectIdentifier(pane)] ?? [] }
    private var pending = false

    /// Each agent's background tasks (by pane), from the last scan, and the processes seen running while it had stopped
    /// working (those are the background ones; one it runs while working is its own command, until it's still there once
    /// the agent stops).
    private var tasks: [ObjectIdentifier: [AgentTask]] = [:]
    private var background: [ObjectIdentifier: Set<pid_t>] = [:]
    private var lastScan = Date.distantPast
    private var scanning = false
    private static let scanEvery: TimeInterval = 2

    /// Looks again at what the agents on this Mac have running (off the main thread, every couple of seconds).
    private func scanTasks(_ panes: [TerminalView]) {
        guard !scanning, Date().timeIntervalSince(lastScan) >= Self.scanEvery else { return }
        var agents: [pid_t: TerminalView] = [:]
        for p in panes where p.remote == nil { if let pid = p.pty?.foregroundPID { agents[pid] = p } }
        guard !agents.isEmpty || !tasks.isEmpty else { return }
        scanning = true
        lastScan = Date()
        let pids = Set(agents.keys)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = AgentTasks.scan(pids)
            DispatchQueue.main.async { self?.took(found, agents) }
        }
    }

    private func took(_ found: [pid_t: [AgentTask]], _ agents: [pid_t: TerminalView]) {
        scanning = false
        var changed = false
        var live = Set<ObjectIdentifier>()
        for (pid, pane) in agents {
            let id = ObjectIdentifier(pane)
            live.insert(id)
            let now = found[pid] ?? []
            let running = Set(now.map(\.pid))
            let idle = pane.agent.map { $0.status != .working } ?? false
            var bg = background[id, default: []].intersection(running)
            if idle { bg.formUnion(running) }
            background[id] = bg
            var shown = now.filter { bg.contains($0.pid) }
            let before = tasks[id] ?? []
            // Claude Code's own footer says how many background shells it has ("· 1 shell ·"): ones the scan didn't
            // find (out of its reach, or started some other way) still count, as "a background shell" (pids below 0).
            if idle {
                let t = pane.terminal
                let rows = t.rows > 0 ? (max(0, t.cursorY)..<min(t.rows, t.cursorY + 8)).map { t.screen[$0].text() } : []
                let missing = ChatLog.backgroundShells(rows) - shown.count
                if missing > 0 {
                    for i in 1...missing {
                        let p = pid_t(-i)
                        shown.append(before.first { $0.pid == p } ?? AgentTask(pid: p, command: "a background shell", started: Date()))
                    }
                }
            }
            // One that's finished while the agent's stopped, in a tab you're not looking at: news.
            if idle, !pane.isWatched, let done = before.first(where: { t in !shown.contains { $0.pid == t.pid } }), let status = pane.agent?.status {
                let note = Note(status: status, prompt: nil, reply: nil, worked: Date().timeIntervalSince(done.started), task: TaskLines.compact(done.shown))
                announce(note, from: pane)
            }
            if shown != before { tasks[id] = shown; changed = true; pane.chat?.view.bar.needsDisplay = true }
        }
        // Panes whose agent has gone (or that aren't on this Mac) have none, unless set by hand (DevTools).
        for id in tasks.keys where !live.contains(id) && !devTasks.contains(id) { tasks[id] = nil; background[id] = nil; changed = true }
        if changed { setNeedsRefresh() }
    }

    /// Dev aid: panes whose tasks were set by hand (no scan clears them).
    private var devTasks = Set<ObjectIdentifier>()
    func devSetTasks(_ list: [AgentTask], for pane: TerminalView) {
        devTasks.insert(ObjectIdentifier(pane))
        tasks[ObjectIdentifier(pane)] = list
        pane.chat?.view.bar.needsDisplay = true
        setNeedsRefresh()
    }

    /// Looked at again once this turn of the run loop is over (an agent changed, or a tab or pane was picked), however
    /// many ask.
    func setNeedsRefresh() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }

    private var tickPending = false
    private var lastRefresh = Date.distantPast
    /// Every pane's own look each second, for what nothing announces (the question on its screen, say). They share one
    /// refresh each half second: it goes through every agent, so one for each pane grew with the square of them.
    func tick() {
        guard !pending, !tickPending else { return }
        tickPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, 0.5 - Date().timeIntervalSince(lastRefresh))) { [weak self] in
            guard let self else { return }
            self.tickPending = false
            if !self.pending { self.refresh() }
        }
    }

    /// The order you've dragged the agents into (by pane), for as long as Solanum runs; empty for theirs.
    private var ownOrder: [ObjectIdentifier] = []
    var hasOwnOrder: Bool { !ownOrder.isEmpty }

    /// Puts `pane`'s agent at `index` in the list (dragged there); the rest keep the order they're shown in.
    func move(_ pane: TerminalView, to index: Int) {
        var order = entries.compactMap { $0.pane.map(ObjectIdentifier.init) }
        let id = ObjectIdentifier(pane)
        guard let from = order.firstIndex(of: id) else { return }
        order.remove(at: from)
        order.insert(id, at: min(max(0, index), order.count))
        ownOrder = order
        refresh()
    }

    /// Back to the agents that need you first.
    func resetOrder() {
        ownOrder = []
        refresh()
    }

    private func refresh() {
        pending = false
        lastRefresh = Date()
        let windows = (NSApp.delegate as? AppDelegate)?.windows ?? []
        var list: [Entry] = []
        for (w, wc) in windows.enumerated() {
            for tab in wc.allTabs {
                for p in tab.panes {
                    // An agent still running (one that's exited, failed or not, is no longer running).
                    guard let info = p.agent, info.status != .failed, p.pty?.hasForegroundJob == true || p.devPretendingClaude else {
                        if p.agentNote != nil { p.agentNote = nil }
                        continue
                    }
                    // Seen once you're looking at it; stale once it's working again.
                    if p.agentNote != nil, p.isWatched || info.status == .working { p.agentNote = nil }
                    let said = AgentWords.said(for: p)
                    list.append(Entry(pane: p, info: info, note: p.agentNote, place: Self.place(of: tab), title: tab.title,
                                      group: tab.group.map { ($0.displayName, $0.color.color) }, window: w + 1,
                                      tasks: tasks[ObjectIdentifier(p)] ?? [], words: said?.text, ready: said?.ready ?? false,
                                      shownState: p.shownStatus, cluster: tab.group))
                }
            }
        }
        // Any agent's change (a worker's too, which folding can hide) redraws the rails.
        // (And which tab each window shows: the rail follows it.)
        let raw = list.map { "\($0.pane.map { ObjectIdentifier($0).hashValue } ?? 0) \($0.info.status) \($0.tasks.count) \($0.pane?.hold.map { "\($0.color)\($0.label)" } ?? "")" }
            + windows.map { "active \($0.activeTab.map { ObjectIdentifier($0).hashValue } ?? 0)" }
        if raw != rawSignature {
            rawSignature = raw
            DispatchQueue.main.async { NotificationCenter.default.post(name: .solanumAgentsChanged, object: nil) }
            // A tab's dot shows what its agent waits on (see AgentHold), which another tab's agent can change.
            for wc in windows { wc.columns.forEach { $0.tabBar.needsDisplay = true } }
        }
        // Each project's (or group's) agents together, the window's own first, in tab order within each.
        let mine = (NSApp.keyWindow?.windowController as? TerminalWindowController ?? windows.first)?.activeTab?.group
        var firstAt: [ObjectIdentifier: Int] = [:]
        for (i, e) in list.enumerated() { if let g = e.cluster { firstAt[ObjectIdentifier(g)] = firstAt[ObjectIdentifier(g)] ?? i } }
        inTabOrder = Self.tabOrder(list.map { $0.cluster.map(ObjectIdentifier.init) }).map { list[$0] }
        all = list.enumerated().sorted { a, b in
            func key(_ x: (offset: Int, element: Entry)) -> (Int, Int) {
                guard let g = x.element.cluster else { return (2, x.offset) }
                return (g === mine ? 0 : 1, firstAt[ObjectIdentifier(g)] ?? x.offset)
            }
            let ka = key(a), kb = key(b)
            return ka != kb ? ka < kb : a.offset < b.offset
        }.map(\.element)
        list = Self.foldProjects(list)
        // In the order you've put them in (dragged in the list), any not placed yet after; else the ones that need you
        // first, then those working, then the rest; in tab order within each.
        let ids = Set(list.compactMap { $0.pane.map(ObjectIdentifier.init) })
        ownOrder.removeAll { !ids.contains($0) }
        let placed = Dictionary(ownOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        list = list.enumerated().sorted { a, b in
            let pa = a.element.pane.flatMap { placed[ObjectIdentifier($0)] } ?? Int.max
            let pb = b.element.pane.flatMap { placed[ObjectIdentifier($0)] } ?? Int.max
            if pa != pb { return pa < pb }
            let ua = Self.order(a.element.shown), ub = Self.order(b.element.shown)
            return ua != ub ? ua < ub : a.offset < b.offset
        }.map(\.element)
        // The dots go in the order you've put the list in, each project's together where its row is; else in tab order.
        if !ownOrder.isEmpty {
            var rank: [ObjectIdentifier: Int] = [:], groupRank: [ObjectIdentifier: Int] = [:]
            for (i, e) in list.enumerated() {
                if let p = e.pane { rank[ObjectIdentifier(p)] = i }
                if let g = e.cluster, groupRank[ObjectIdentifier(g)] == nil { groupRank[ObjectIdentifier(g)] = i }
            }
            func at(_ e: Entry) -> Int { e.pane.flatMap { rank[ObjectIdentifier($0)] } ?? e.cluster.flatMap { groupRank[ObjectIdentifier($0)] } ?? Int.max }
            inTabOrder = inTabOrder.enumerated().sorted { a, b in
                let ra = at(a.element), rb = at(b.element)
                return ra != rb ? ra < rb : a.offset < b.offset
            }.map(\.element)
        }
        if let a = announcing, a.pane.agentNote == nil || !list.contains(where: { $0.pane === a.pane }) { announcing = nil }
        scanTasks(list.compactMap(\.pane))
        // (Each task by its minutes running too, so the list's "12m" moves on.)
        let sig = list.map { e in
            "\(e.pane.map { ObjectIdentifier($0).hashValue } ?? 0) \(e.info.status) \(e.place) \(e.note != nil) \(e.hold?.label ?? "") \(e.label) "
                + e.tasks.map { "\($0.pid):\(Int(-$0.started.timeIntervalSinceNow / 60))" }.joined(separator: ",")
        }
            + [announcing.map { "announcing \(ObjectIdentifier($0.pane).hashValue)" } ?? "-"]
            + [Self.label(all)] + all.map { "\($0.shown)\($0.ready)" }
        let changed = sig != signature
        entries = list
        signature = sig
        if changed { NotificationCenter.default.post(name: .solanumAgentsChanged, object: nil) }
        // Each window's pill, over its focused terminal (hidden while its tab shows only a file).
        for wc in windows {
            wc.rootView.edgeStrip.refresh()
            // A tab showing only a page or a file (an extension's, say) has it over that page instead, as the edge strip
            // shows on every tab.
            let tab = wc.activeTab
            let host = !list.isEmpty && Config.shared.showAgentsPill ? tab?.focusedPane : nil
            let page = host != nil && tab?.showsTerminal == false ? tab?.editor : nil
            if host == nil, wc.agentsPillIfMade == nil { continue }
            wc.agentsPill.set(host: host, page: page, changed: changed)
        }
    }

    /// The order of agents in tab order (`clusters`: each one's project or group, nil for none) with each project's (or
    /// group's) together where its first tab is: as indices into `clusters`.
    static func tabOrder<G: Hashable>(_ clusters: [G?]) -> [Int] {
        var firstAt: [G: Int] = [:]
        for (i, g) in clusters.enumerated() { if let g, firstAt[g] == nil { firstAt[g] = i } }
        return clusters.indices.sorted { a, b in
            let ka = clusters[a].flatMap { firstAt[$0] } ?? a, kb = clusters[b].flatMap { firstAt[$0] } ?? b
            return ka != kb ? ka < kb : a < b
        }
    }

    /// A project is one entry, its Lead's: the most pressing state among its Lead and workers (asking, then working),
    /// news from any of them, what they're doing counted ("1 ready · 2 working"), and "Lead + 3 workers" for its name
    /// (beside its group's chip). A Lead without workers is "Lead". Workers whose Lead isn't running Claude Code stay
    /// entries of their own.
    static func foldProjects(_ list: [Entry]) -> [Entry] {
        var byLead: [String: Int] = [:]
        for (i, e) in list.enumerated() {
            if let pane = e.pane, let p = pane.tab?.group?.project, pane.paneID == p.leadPane { byLead[p.leadPane] = i }
        }
        guard !byLead.isEmpty else { return list }
        var out = list
        var drop = Set<Int>()
        var members: [Int: [Entry]] = [:]
        for (i, e) in list.enumerated() {
            guard let tab = e.pane?.tab, tab.worker != nil, let p = tab.group?.project, let lead = byLead[p.leadPane] else { continue }
            members[lead, default: []].append(e)
            drop.insert(i)
        }
        for lead in byLead.values {
            let e = list[lead]
            let workers = members[lead] ?? []
            let all = [e] + workers
            let status = all.map(\.info.status).min { order($0) < order($1) } ?? e.info.status
            let shown = all.map(\.shown).min { order($0) < order($1) } ?? e.shown
            let name = e.pane?.tab?.group?.project?.name ?? e.title
            let n = workers.count
            out[lead] = Entry(pane: e.pane, info: AgentInfo(kind: e.info.kind, status: status), note: all.compactMap(\.note).first,
                              place: n == 0 ? "\(name) · Lead" : "\(name) · Lead + \(n) worker\(n == 1 ? "" : "s")",
                              title: n == 0 ? "Lead" : "Lead + \(n) worker\(n == 1 ? "" : "s")",
                              group: e.group, window: e.window, tasks: all.flatMap(\.tasks),
                              words: n == 0 ? e.words : label(all), shownState: shown, cluster: e.cluster)
        }
        return out.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
    }

    private static func order(_ s: AgentStatus) -> Int {
        switch s {
        case .waiting: return 0
        case .working: return 1
        case .done: return 2
        case .failed: return 3
        }
    }

    static func place(of tab: TabSession) -> String {
        tab.group.map { "\($0.displayName) › \(tab.title)" } ?? tab.title
    }

    /// An agent finished (or is asking something) in `pane`, while you weren't looking: every window's pill announces it
    /// for a few seconds, then keeps it as news until you go there. False when there's no pill to say it (turned off,
    /// or no window shows a terminal), for the corner card to say it instead.
    @discardableResult
    func announce(_ note: Note, from pane: TerminalView) -> Bool {
        let windows = (NSApp.delegate as? AppDelegate)?.windows ?? []
        guard Config.shared.showAgentsPill, windows.contains(where: { $0.activeTab?.showsTerminal == true }) else { return false }
        pane.agentNote = note
        announcing = (pane, note)
        announceEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.announcing = nil
            self.setNeedsRefresh()
        }
        announceEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.announceTime, execute: end)
        // The edge strips keep each piece of news as a line of its own (several at once stack).
        if Config.shared.pillsOnEdge { for wc in windows { wc.rootView.edgeStrip.add(note, from: pane) } }
        setNeedsRefresh()
        return true
    }

    /// Brings `pane` forward: its window, its column, its tab, and the pane itself within the tab.
    func go(to pane: TerminalView) {
        // Going there is seeing it.
        pane.agentNote = nil
        if announcing?.pane === pane { announcing = nil }
        guard let tab = pane.tab, let column = tab.owner as? TabColumn, let i = column.tabs.firstIndex(of: tab), let owner = column.owner else { return }
        // The pane first, so the tab focuses it when it's shown.
        tab.paneDidFocus(pane)
        owner.focus(column)
        column.select(index: i)
        owner.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        pane.window?.makeFirstResponder(pane)
        setNeedsRefresh()
    }

    /// What they're doing, as the pill and its list say it: "1 needs you · 2 working · 5 done" (what's none left out),
    /// "1 agent working", "8 agents done". (All of them are running: a done one sits at its prompt, waiting for more.)
    static func label(_ statuses: [AgentStatus]) -> String { label(statuses, holds: statuses.map { _ in nil }) }

    /// What the agents are doing in a few words: "2 need you · 1 working · 1 running a command · 3 done". Stopped ones
    /// still waiting (see AgentHold) aren't counted done: on a command, "running a command"; a Lead on its workers,
    /// "waiting on workers".
    static func label(_ entries: [Entry]) -> String {
        AgentSummary.label(entries.map(\.shown), holds: entries.map { _ in nil }, ready: entries.map(\.ready))
    }

    static func label(_ statuses: [AgentStatus], holds: [AgentHold?]) -> String { AgentSummary.label(statuses, holds: holds) }

    /// Dev aid: what's counted, and where the pills show.
    var devState: String {
        let shown = ((NSApp.delegate as? AppDelegate)?.windows ?? []).filter { $0.agentsPillIfMade?.shown == true }.count
        return "agents=\(entries.map { "\($0.place):\($0.info.status.label)\($0.note != nil ? "(new)" : "")\($0.tasks.isEmpty ? "" : "[\($0.tasks.map(\.shown).joined(separator: "; "))]")" }) pills=\(shown) announcing=\(announcing?.pane.tab.map(AgentsRunning.place) ?? "-")"
    }
}

/// The pill and its panel for one window: they sit over the window's tabs (not inside a pane), so switching tabs leaves
/// them where they are; only the focused terminal they're placed over changes, and it places them (top right of it,
/// with its files-changed pill under them).
final class AgentsPillController {
    private weak var root: NSView?
    /// The terminal it's over, which lays it out; nil while it isn't shown.
    private(set) weak var pane: TerminalView?
    private let card = FrostedCard()
    let pill = AgentsPill()
    private let panel = FrostedCard()
    let list = AgentsListCanvas()
    private let scroll: CanvasScroll
    private(set) var shown = false
    private(set) var expanded = false
    private var morphing = false
    private var ghost: PromptChangesGhost?
    private var targetFrame: NSRect = .zero
    private var outsideClicks: Any?
    /// The note last announced here (to pulse once per note), and the pulse's timer.
    private var pulsedAt: Date?
    private var pulseTimer: Timer?
    /// The pill changes width (announcing, or back): it slides to its new width rather than jumping.
    private var animateWidth = false
    /// Its width changing, stepped here frame by frame (from, to, when it began): the pill stays against the card's
    /// right edge at each step. An animator() frame moved the card as one picture with its contents already where the
    /// new width puts them, so they rode the moving left edge and jumped right at the end.
    private var widthAnim: (from: NSRect, to: NSRect, start: CFTimeInterval)?
    private var widthTimer: Timer?
    private static let widthTime: CFTimeInterval = 0.25

    private func stepWidth() {
        guard let a = widthAnim else { widthTimer?.invalidate(); widthTimer = nil; return }
        let t = min(1, (CACurrentMediaTime() - a.start) / Self.widthTime)
        if ProcessInfo.processInfo.environment["SOLANUM_DEBUG_PILL"] != nil {
            FileHandle.standardError.write(String(format: "pill-step: t=%.2f x=%.0f w=%.0f at %.3f\n", t, card.frame.minX, card.frame.width, CACurrentMediaTime()).data(using: .utf8)!)
        }
        let e = CGFloat(1 - pow(1 - t, 3))
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { (x + (y - x) * e).rounded() }
        card.frame = t >= 1 ? a.to : NSRect(x: mix(a.from.minX, a.to.minX), y: a.to.minY, width: mix(a.from.width, a.to.width), height: a.to.height)
        let body = card.body.bounds
        pill.frame = t >= 1 ? NSRect(x: 0, y: 0, width: body.width, height: body.height)
            : NSRect(x: body.width - a.to.width, y: 0, width: a.to.width, height: AgentsPill.height)
        if t >= 1 {
            widthAnim = nil
            widthTimer?.invalidate()
            widthTimer = nil
        }
    }

    init(root: NSView) {
        self.root = root
        scroll = CanvasScroll(list)
        pill.usesCursorRects = true
        list.usesCursorRects = true
        pill.onClick = { [weak self] in
            // While it announces an agent's news, a click goes to that agent; otherwise it opens the list.
            if let a = AgentsRunning.shared.announcing { self?.go(to: a.pane) } else { self?.expand() }
        }
        list.controller = self
        card.isHidden = true
        panel.isHidden = true
        card.body.addSubview(pill)
        // Pinned to the card's right edge at its own width: as the card grows or shrinks (folding projects, news), it
        // grows to the left, the arrow and dots at the right staying put.
        pill.autoresizingMask = [.minXMargin, .height]
        scroll.autoresizingMask = [.width, .height]
        panel.body.addSubview(scroll)
        root.addSubview(card)
        root.addSubview(panel)
    }

    deinit {
        if let m = outsideClicks { NSEvent.removeMonitor(m) }
        pulseTimer?.invalidate()
        card.removeFromSuperview()
        panel.removeFromSuperview()
    }

    /// The page it's over instead of the terminal, in a tab that shows only a page or a file: it places itself there
    /// (under the page's header), and again as the page is resized.
    private weak var page: NSView?
    private var pageObserver: NSObjectProtocol?

    /// Over `host` (the window's focused terminal; or, with `page`, that tab's page), or hidden (nil). `changed`: what
    /// it says has changed.
    func set(host: TerminalView?, page: NSView? = nil, changed: Bool) {
        let pageMoved = page !== self.page
        if pageMoved {
            if let o = pageObserver { NotificationCenter.default.removeObserver(o) }
            pageObserver = nil
            self.page = page
            if let page {
                page.postsFrameChangedNotifications = true
                pageObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: page, queue: .main) { [weak self] _ in
                    self?.layoutOverPage()
                }
            }
        }
        let moved = host !== pane || pageMoved
        if moved, expanded { collapse(animated: false) }
        let old = pane
        pane = host
        let shown = host != nil
        let relayout = moved || changed || shown != self.shown
        if changed || shown != self.shown {
            if abs(pill.preferredWidth - card.frame.width) > 1, !card.isHidden { animateWidth = true }
            if let a = AgentsRunning.shared.announcing, a.note.at != pulsedAt { pulsedAt = a.note.at; pulse() }
            pill.needsDisplay = true
            card.refreshCard()
            // The list follows as agents come, go or change state.
            if expanded { refitPanel() }
        }
        self.shown = shown
        // Over another tab: its line goes to that tab's agent.
        pill.hostTab = host?.tab
        card.isHidden = !shown || expanded || Config.shared.pillsOnEdge
        // The terminal it's over places it (and moves its files-changed pill under it); the one it left moves its own back up.
        if moved { old?.needsLayout = true }
        // Laid out now, not at the terminal's next layout: its new content (more dots, an arrow) drawn in its old frame
        // until then stuck out on the right before the card caught up.
        if relayout { if page != nil { layoutOverPage() } else { host?.needsLayout = true; host?.layoutSubtreeIfNeeded() } }
    }

    /// Laid out again where it is: over its page, or by its terminal.
    private func relayoutHost() { if page != nil { layoutOverPage() } else { pane?.needsLayout = true } }

    /// Placed over the page it's on (see `page`): its top right, under the page's header.
    private func layoutOverPage() {
        guard let page, let pane, page.window != nil else { return }
        layout(in: page.bounds, top: EditorHeaderView.height, of: pane, over: page)
    }

    /// Where the pill ends in `pane`'s terms, while it's over it (its files-changed pill goes under it).
    func bottom(in pane: TerminalView) -> CGFloat? {
        guard shown, pane === self.pane, !Config.shared.pillsOnEdge, let root else { return nil }
        return pane.convert(card.frame, from: root).maxY
    }

    /// Placed by the terminal it's over: top right of `bounds` (the terminal's), under `top` (its find bar, when open);
    /// the panel opens from there, as tall as its rows (up to the terminal's height).
    func layout(in bounds: NSRect, top: CGFloat, of pane: TerminalView, over view: NSView? = nil) {
        // Over a page, only as the page places it (the tab's terminal, hidden, doesn't).
        guard pane === self.pane, (view == nil) == (page == nil), let root else { return }
        let space: NSView = view ?? pane
        let inset: CGFloat = 10, right = view == nil ? TerminalView.scrollbarStrip : 6
        let w = min(pill.preferredWidth, 420, bounds.width - inset - right)
        var frame = space.convert(NSRect(x: bounds.width - w - right, y: top + inset, width: w, height: AgentsPill.height), to: root)
        // On the edge strip instead: hidden, but where its list grows from and shrinks back into (the strip's top).
        if Config.shared.pillsOnEdge, let strip = (root as? WindowRootView)?.edgeStrip, strip.superview != nil, !strip.isHidden {
            frame = NSRect(x: strip.frame.minX, y: strip.frame.minY + 6, width: strip.frame.width, height: AgentsPill.height)
        }
        // Switched to the edge strip: hidden at once, not at the next refresh (an empty card was left for a moment).
        if Config.shared.pillsOnEdge {
            card.isHidden = true
            animateWidth = false
            widthAnim = nil
        }
        if animateWidth, frame != card.frame, !expanded, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            animateWidth = false
            // Growing or shrinking to the left, its right edge where it is: stepped frame by frame (stepWidth).
            widthAnim = (card.frame, frame, CACurrentMediaTime())
            stepWidth()
            if widthTimer == nil {
                let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in self?.stepWidth() }
                RunLoop.main.add(timer, forMode: .common)
                widthTimer = timer
            }
        } else if let a = widthAnim, !expanded {
            // Laid out again on the way (each terminal layout asks): carry on toward where it's going now.
            if a.to != frame { widthAnim = (card.frame, frame, CACurrentMediaTime()) }
        } else {
            widthAnim = nil
            if !card.frame.equalTo(frame) {
                animateWidth = false
                card.frame = frame
            }
            // Settled: the card's whole width.
            let settled = NSRect(x: 0, y: 0, width: card.body.bounds.width, height: card.body.bounds.height)
            if !pill.frame.equalTo(settled) { pill.frame = settled }
        }
        let pw = min(400, max(300, bounds.width * 0.4), bounds.width - inset - right)
        // Measured only while it's open (expand opens it after this has run): every terminal layout measured it.
        guard expanded else { return }
        list.frame.size.width = pw
        let listH = list.measure() + 12
        let h = max(80, min(listH, bounds.height - top - inset * 2))
        targetFrame = space.convert(NSRect(x: bounds.width - pw - right, y: top + inset, width: pw, height: h), to: root)
        // From the edge strip: just left of it, over whatever pane is there (an editor's, too).
        if Config.shared.pillsOnEdge, let strip = (root as? WindowRootView)?.edgeStrip, strip.superview != nil, !strip.isHidden {
            let eh = max(80, min(listH, strip.frame.height - 12))
            targetFrame = NSRect(x: strip.frame.minX - pw - 6, y: strip.frame.minY + 6, width: pw, height: eh)
        }
        if expanded && !morphing { panel.frame = targetFrame }
    }

    private func refitPanel() {
        if page != nil { layoutOverPage() } else {
            pane?.needsLayout = true
            pane?.layoutSubtreeIfNeeded()
        }
        scroll.frame = panel.body.bounds.insetBy(dx: 0, dy: 6)
        scroll.refit()
        panel.refreshCard()
        list.needsDisplay = true
    }

    /// Two soft pulses of the news's color, as it comes.
    private func pulse() {
        pulseTimer?.invalidate()
        let start = CACurrentMediaTime(), length = 1.6
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            let e = CACurrentMediaTime() - start
            if e >= length {
                timer.invalidate()
                self.pulseTimer = nil
                self.pill.pulse = 0
            } else {
                self.pill.pulse = CGFloat(sin(e / length * 2 * .pi * 2 - .pi / 2) * 0.5 + 0.5)
            }
            self.pill.needsDisplay = true
        }
        RunLoop.main.add(t, forMode: .common)
        pulseTimer = t
    }

    func applyTheme() {
        card.refreshCard()
        panel.refreshCard()
        pill.needsDisplay = true
        list.needsDisplay = true
    }

    private func makeGhost(at frame: NSRect, picture: NSImage?) -> PromptChangesGhost {
        let g = PromptChangesGhost(frame: frame, picture: picture)
        ghost?.removeFromSuperview()
        ghost = g
        root?.addSubview(g, positioned: .above, relativeTo: nil)
        return g
    }

    /// The pill grows into the list, as the files-changed pill grows into its panel (that one folds away first).
    func expand() {
        guard !expanded, shown, let pane, let root else { return }
        pane.promptChanges?.collapse(animated: false)
        expanded = true
        // Over everything else in the window.
        root.addSubview(panel, positioned: .above, relativeTo: nil)
        refitPanel()
        let from = card.frame, to = targetFrame
        panel.frame = to
        refitPanel()
        panel.isHidden = false
        panel.alphaValue = 0
        let g = makeGhost(at: from, picture: panel.picture())
        g.alphaValue = 0
        morphing = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.expanded else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.3
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.85, 0.25, 1)
                g.animator().frame = to
            }, completionHandler: { [weak self] in
                guard let self, self.expanded else { return }
                self.morphing = false
                self.panel.alphaValue = 1
                g.removeFromSuperview()
                if self.ghost === g { self.ghost = nil }
                self.card.isHidden = true
                self.card.alphaValue = 1
                self.relayoutHost()
                self.list.display()
                self.root?.window?.invalidateCursorRects(for: self.list)
                self.list.refreshPointer()
            })
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.1
                g.animator().alphaValue = 1
                self.card.animator().alphaValue = 0
            }
        }
        root.window?.makeFirstResponder(list)
        watchOutsideClicks(true)
    }

    /// The list shrinks back into the pill.
    func collapse(animated: Bool = true) {
        guard expanded else { return }
        expanded = false
        list.keyed = nil
        watchOutsideClicks(false)
        if let w = root?.window, w.firstResponder === list { w.makeFirstResponder(pane) }
        let showPill = { [weak self] in
            guard let self, !self.expanded else { return }
            self.morphing = false
            self.ghost?.removeFromSuperview()
            self.ghost = nil
            self.panel.isHidden = true
            self.panel.alphaValue = 1
            self.card.alphaValue = 1
            self.card.isHidden = !self.shown || Config.shared.pillsOnEdge
            if self.shown { self.pill.refreshPointer() }
            self.relayoutHost()
        }
        guard animated, !panel.isHidden, shown else { return showPill() }
        morphing = true
        let g = makeGhost(at: panel.frame, picture: panel.picture())
        panel.alphaValue = 0
        let into = card.frame
        card.isHidden = Config.shared.pillsOnEdge
        card.alphaValue = 0
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.9, 0.6)
                g.animator().frame = into
            }, completionHandler: showPill)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) { [weak self] in
                guard let self, !self.expanded else { return }
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.09
                    g.animator().alphaValue = 0
                    self.card.animator().alphaValue = 1
                }
            }
        }
    }

    /// A click anywhere in the window but the list folds it back (the click still does what it does there).
    private func watchOutsideClicks(_ on: Bool) {
        if let m = outsideClicks { NSEvent.removeMonitor(m); outsideClicks = nil }
        guard on else { return }
        root?.window?.acceptsMouseMovedEvents = true
        outsideClicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .mouseMoved]) { [weak self] e in
            guard let self, let root = self.root, e.window === root.window else { return e }
            if e.type == .mouseMoved {
                if !self.morphing { self.list.pointerMoved(to: e.locationInWindow) }
                return e
            }
            if !self.panel.frame.contains(root.convert(e.locationInWindow, from: nil)) { self.collapse() }
            return e
        }
    }

    /// A row was clicked: the list folds away and that agent's tab comes forward.
    func go(to pane: TerminalView) {
        collapse(animated: pane === self.pane)
        AgentsRunning.shared.go(to: pane)
    }

    /// The terminal it's over (the list says which agent is "here").
    var host: TerminalView? { pane }
}

/// "3 agents running ● ● ●": a dot in each agent's state's color.
final class AgentsPill: PageCanvas {
    static let height: CGFloat = 30
    private static let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let maxDots = 10
    var onClick: (() -> Void)?
    /// The tab it's drawn over (its host terminal's, or the page's): the line goes under that tab's agent's dot.
    weak var hostTab: TabSession? { didSet { if hostTab !== oldValue { needsDisplay = true } } }

    /// How lit the pulse is (0 to 1), as news comes.
    var pulse: CGFloat = 0
    private static let badgeFont = NSFont.systemFont(ofSize: 10, weight: .bold)

    override func tip(for id: String) -> String? {
        if id == "fold" { return EdgeStripView.allOpen ? "Fold each project into one" : "Show each project's Lead and workers" }
        return AgentsRunning.shared.announcing != nil ? "Go to this agent's tab" : "Tabs running agents, in every window: click to see them and go to one"
    }

    /// Every agent, in tab order (each project's together, where its first tab is), as the edge strip has them.
    private var entries: [AgentsRunning.Entry] { AgentsRunning.shared.inTabOrder }
    private var label: String {
        if let a = AgentsRunning.shared.announcing { return Self.announcement(a.note, a.pane) }
        return AgentsRunning.label(AgentsRunning.shared.all)
    }
    private var badge: String? {
        let n = AgentsRunning.shared.unseen
        return n > 0 && AgentsRunning.shared.announcing == nil ? "\(n) new" : nil
    }

    /// "T1 finished · 4m", "T2 asks", "T1 · pytest finished".
    static func announcement(_ n: AgentsRunning.Note, _ pane: TerminalView) -> String {
        let name = pane.tab?.title ?? pane.agent?.kind.name ?? "Agent"
        if let t = n.task { return "\(name) · \(t.count > 32 ? String(t.prefix(30)) + "…" : t) finished" }
        return n.status == .waiting ? "\(name) asks" : "\(name) finished · \(TerminalView.formatDuration(n.worked))"
    }

    /// The room an agent's dot takes: the dot, 7 points (as on the edge strip), or 12 with a ring round it for unseen
    /// news, so the ring keeps clear of the dots beside it. `dotGap` goes between two.
    private static func slot(_ e: AgentsRunning.Entry) -> CGFloat { e.note != nil ? 12 : dotSize }
    private static let dotSize: CGFloat = 7, dotGap: CGFloat = 7

    /// The dots shown, cut into runs that share a project (or group): each run's group (nil for tabs in none) and its
    /// entries, in order.
    static func runs(_ list: [AgentsRunning.Entry]) -> [(group: TabGroup?, entries: [AgentsRunning.Entry])] {
        var out: [(group: TabGroup?, entries: [AgentsRunning.Entry])] = []
        for e in list {
            if let last = out.last, last.group === e.cluster { out[out.count - 1].entries.append(e) } else { out.append((e.cluster, [e])) }
        }
        return out
    }
    /// The room between two runs of dots, besides `dotGap`: only while projects are opened out, as on the edge strip.
    private static let runGap: CGFloat = 5
    private static var runSpace: CGFloat { dotGap + (EdgeStripView.allOpen ? runGap : 0) }
    /// After the last dot, before the "+N", the fold arrow or the badge.
    private static let afterDots: CGFloat = 4

    /// One dot: an agent's, or a folded project's (its Lead's, in the project's state), with the panes it stands for.
    private struct Spot {
        let entry: AgentsRunning.Entry
        let panes: Set<ObjectIdentifier>
    }

    /// The runs of dots, a project with workers folded into its Lead's dot unless opened out (the arrow at the end,
    /// shared with the edge strip's handle); and whether there's a project to fold.
    private var spots: (runs: [(group: TabGroup?, spots: [Spot])], canFold: Bool, total: Int) {
        var canFold = false
        var out: [(group: TabGroup?, spots: [Spot])] = []
        for run in Self.runs(entries) {
            let one = { (e: AgentsRunning.Entry) in Spot(entry: e, panes: Set(e.pane.map { [ObjectIdentifier($0)] } ?? [])) }
            let folded = AgentsRunning.foldProjects(run.entries)
            guard let p = run.group?.project, folded.count < run.entries.count else {
                out.append((run.group, run.entries.map(one)))
                continue
            }
            canFold = true
            if EdgeStripView.allOpen {
                out.append((run.group, run.entries.map(one)))
                continue
            }
            let kept = Set(folded.compactMap { $0.pane.map(ObjectIdentifier.init) })
            let under = Set(run.entries.compactMap { $0.pane.map(ObjectIdentifier.init) }.filter { !kept.contains($0) })
            out.append((run.group, folded.map { e in
                guard e.pane?.paneID == p.leadPane, let lead = e.pane else { return one(e) }
                return Spot(entry: e, panes: under.union([ObjectIdentifier(lead)]))
            }))
        }
        // As many as fit the pill's widest (420pt) after its label, mark, arrow and badge, the rest counted ("+3"):
        // a fixed 10 cut off a whole project opened out when there was room for it.
        let room = 420 - 32 - PageCanvas.textWidth(label, Self.font) - 8 - 60 - (badge.map { PageCanvas.textWidth($0, Self.badgeFont) + 24 } ?? 0)
        var left = max(Self.maxDots, Int(room / (Self.dotSize + Self.dotGap))), total = 0
        var cut: [(group: TabGroup?, spots: [Spot])] = []
        for run in out {
            total += run.spots.count
            guard left > 0 else { continue }
            cut.append((run.group, Array(run.spots.prefix(left))))
            left -= min(left, run.spots.count)
        }
        return (cut, canFold, total)
    }
    private static let moreFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    // The fold arrow: 4 wide, 4 after what's before it. Its drawn right end (the 1.5 stroke's round cap reaching 0.75
    // past it) as far from the pill's edge as the sparkles' glyph is from the other, 12 (`endPad`); or `badgeGap` before
    // the badge, which sits `badgeEnd` from the edge.
    private static let arrowW: CGFloat = 8
    private static let endPad: CGFloat = 13, badgeGap: CGFloat = 6, badgeEnd: CGFloat = 8

    var preferredWidth: CGFloat {
        if AgentsRunning.shared.announcing != nil { return 34 + PageCanvas.textWidth(label, Self.font) + 14 }
        let s = spots
        let shown = s.runs.flatMap(\.spots)
        let dots = shown.reduce(CGFloat(0)) { $0 + Self.slot($1.entry) } + CGFloat(max(0, shown.count - s.runs.count)) * Self.dotGap
            + CGFloat(max(0, s.runs.count - 1)) * Self.runSpace
        var w = 32 + PageCanvas.textWidth(label, Self.font) + (dots > 0 ? 8 + dots + Self.afterDots : 0)
        if s.total > shown.count { w += 2 + PageCanvas.textWidth("+\(s.total - shown.count)", Self.moreFont) + 2 }
        if s.canFold { w += Self.arrowW }
        if let b = badge {
            w += (s.canFold ? Self.badgeGap : 4) + PageCanvas.textWidth(b, Self.badgeFont) + 12 + Self.badgeEnd
        } else {
            w += s.canFold ? Self.endPad : 12
        }
        return w
    }

    // The line under the dot of the agent in the window's own tab, gliding to another's as you go from tab to tab.
    private var lineAt: CGFloat?
    private var lineMove: (from: CGFloat, start: Date)?
    private var lineTimer: Timer?
    private static let lineTime: TimeInterval = 0.2

    private var lineNow: CGFloat? {
        guard let to = lineAt else { return nil }
        guard let m = lineMove else { return to }
        let t = min(1, Date().timeIntervalSince(m.start) / Self.lineTime)
        return t >= 1 ? to : m.from + (to - m.from) * CGFloat(1 - pow(1 - t, 3))
    }

    private func moveLine(to x: CGFloat?) {
        guard x != lineAt else { return }
        let from = lineNow
        lineAt = x
        guard let from, x != nil, window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            lineMove = nil
            return
        }
        lineMove = (from, Date())
        guard lineTimer == nil else { return }
        lineTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self, let m = self.lineMove else { return timer.invalidate() }
            self.needsDisplay = true
            if Date().timeIntervalSince(m.start) >= Self.lineTime {
                self.lineMove = nil
                self.lineTimer = nil
                timer.invalidate()
            }
        }
    }

    override func render() -> CGFloat {
        let r = bounds
        let ty = AtlassianHeader.textY(Self.font, in: r)
        if let a = AgentsRunning.shared.announcing {
            // The news, on its state's color, pulsing as it comes.
            let tint = a.note.status.color
            fill(r, tint.withAlphaComponent(0.14 + 0.22 * pulse), radius: PageCanvas.radius)
            if hover == "agents" { fill(r, th.foreground.withAlphaComponent(0.08), radius: PageCanvas.radius) }
            // A dot of its color with a white ✓ (finished) or ? (asking) on it.
            let badge = NSRect(x: 11, y: (r.midY - 8).rounded(), width: 16, height: 16)
            fill(badge, tint, radius: 8)
            symbol(a.note.status == .waiting ? "questionmark" : "checkmark", badge, .white, size: 9, weight: .heavy)
            text(label, Self.font, th.foreground, x: 34, y: ty, width: r.width - 34 - 10)
            hit(r, "agents") { [weak self] in self?.onClick?() }
            return r.height
        }
        if hover == "agents" { fill(r, th.foreground.withAlphaComponent(0.08), radius: PageCanvas.radius) }
        // The agents' mark (whichever agents they are), the sparkles, as on the edge strip, and a frame in the accent.
        stroke(r, th.accent.withAlphaComponent(0.35), radius: PageCanvas.radius)
        if !measuring { symbol("sparkles", NSRect(x: 10, y: (r.midY - 7).rounded(), width: 15, height: 14), th.accent, size: 11, weight: .semibold) }
        text(label, Self.font, th.foreground, x: 32, y: ty, width: r.width - 32)
        var x = 32 + PageCanvas.textWidth(label, Self.font) + 8
        let s = spots
        let mine = hostTab?.panes.map(ObjectIdentifier.init) ?? []
        var mineAt: CGFloat?
        // Each agent's dot (or a folded project's), a project's (or group's) together under a short line in its chip's
        // color, so other projects' agents read as theirs.
        for (k, run) in s.runs.enumerated() {
            if k > 0 { x += Self.runSpace }
            let start = x
            for (i, spot) in run.spots.enumerated() {
                if i > 0 { x += Self.dotGap }
                let e = spot.entry
                // Centered in its slot: a ringed one's wider, so its ring keeps clear of the dots beside it.
                let slot = Self.slot(e)
                let dot = NSRect(x: (x + (slot - Self.dotSize) / 2).rounded(), y: r.midY - Self.dotSize / 2,
                                 width: Self.dotSize, height: Self.dotSize)
                if mineAt == nil, mine.contains(where: spot.panes.contains) { mineAt = dot.midX }
                if !measuring {
                    e.drawDot(in: dot)
                    // Unseen news: a ring around its dot.
                    if e.note != nil {
                        e.color.setStroke()
                        let ring = NSBezierPath(ovalIn: dot.insetBy(dx: -2.5, dy: -2.5))
                        ring.lineWidth = 1.2
                        ring.stroke()
                    }
                }
                x += slot
            }
            if let g = run.group { fill(NSRect(x: start, y: (r.midY - 9).rounded(), width: x - start, height: 2), g.color.color.withAlphaComponent(0.9), radius: 1) }
        }
        if !s.runs.isEmpty { x += Self.afterDots }
        if !measuring {
            moveLine(to: mineAt)
            if let lx = lineNow { fill(NSRect(x: (lx - 4).rounded(), y: (r.midY + 6).rounded(), width: 8, height: 2), th.accent, radius: 1) }
        }
        let shownCount = s.runs.reduce(0) { $0 + $1.spots.count }
        if s.total > shownCount {
            let m = "+\(s.total - shownCount)"
            x += 2
            text(m, Self.moreFont, th.dimText, x: x, y: AtlassianHeader.textY(Self.moreFont, in: r), width: 40)
            x += PageCanvas.textWidth(m, Self.moreFont) + 2
        }
        hit(r, "agents") { [weak self] in self?.onClick?() }
        if s.canFold {
            // The arrow that opens every project out into its Lead and workers (or folds them back), as the edge
            // strip's handle does: pointing right while folded, left while open, morphing through a line (› | ‹) as
            // the projects open or fold (the strip's openness, eased over a quarter second).
            let a = NSRect(x: x + 4, y: r.midY - 4, width: 4, height: 8)
            if !measuring {
                let flip = 1 - 2 * EdgeStripView.openness()      // 1 pointing right, 0 a line, -1 pointing left
                let half = a.width / 2 * flip
                let path = NSBezierPath()
                path.move(to: NSPoint(x: a.midX - half, y: a.minY))
                path.line(to: NSPoint(x: a.midX + half, y: a.midY))
                path.line(to: NSPoint(x: a.midX - half, y: a.maxY))
                // Still morphing: drawn again next frame.
                if EdgeStripView.isFolding {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in self?.needsDisplay = true }
                }
                path.lineWidth = 1.5
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                th.accent.withAlphaComponent(hover == "fold" ? 1 : 0.85).setStroke()
                path.stroke()
            }
            // The whole arrow's area, full height: from just after the dots to the pill's edge (or halfway to the badge).
            let end = badge == nil ? r.maxX : x + Self.arrowW + Self.badgeGap / 2
            hit(NSRect(x: x - 2, y: 0, width: end - (x - 2), height: r.height), "fold") {
                if let strip = ((NSApp.delegate as? AppDelegate)?.windows ?? []).first?.rootView.edgeStrip {
                    strip.toggleFold()
                } else {
                    EdgeStripView.allOpen.toggle()
                }
                AgentsRunning.shared.relayoutPills()
            }
            x += Self.arrowW
        }
        if let b = badge {
            x += s.canFold ? Self.badgeGap : 4
            pill(b, x: x, y: (r.midY - 9).rounded(), height: 18, color: th.accent, font: Self.badgeFont)
        }
        return r.height
    }
}

/// The panel's list: a row for each tab running an agent (its mark and state's dot, as on its tab; the tab's name; what
/// it's doing), clicked (or picked with ↑ ↓ and ↩) to go there.
final class AgentsListCanvas: PageCanvas {
    weak var controller: AgentsPillController?
    /// The row picked with the arrow keys.
    var keyed: Int? { didSet { if keyed != oldValue { needsDisplay = true } } }
    static let rowHeight: CGFloat = 38
    private static let lineH: CGFloat = 17

    override func tip(for id: String) -> String? {
        if id == "close" { return "Close (Esc)" }
        if id == "reset" { return "Back to the agents that need you first" }
        if id.hasPrefix("agent.") { return "Go to this tab (drag to reorder)" }
        return nil
    }

    private var rows: [AgentsRunning.Entry] { AgentsRunning.shared.entries.filter { $0.pane != nil } }

    /// A row being dragged to a new place: which, where in it it was grabbed, and where the pointer is.
    private struct Drag {
        let index: Int
        let grab: CGFloat
        let start: NSPoint
        var y: CGFloat
        var started = false
    }
    private var drag: Drag?
    /// Where each row was last drawn (for picking one up).
    private var rowRects: [NSRect] = []
    private var listTop: CGFloat = 0

    private static let lineFont = NSFont.systemFont(ofSize: 11.5)
    private static let taskFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    /// The lines under its name: its news (finished or asking, unseen: your prompt, then how long it worked and the start
    /// of the reply; or which background task finished), then each task it has running, and for how long.
    private func news(_ e: AgentsRunning.Entry) -> [(String, NSColor, NSFont)] {
        var out: [(String, NSColor, NSFont)] = []
        if let n = e.note {
            if let t = n.task {
                out.append(("✓ \(t) finished · ran \(TerminalView.formatDuration(n.worked))", th.foreground.withAlphaComponent(0.8), Self.lineFont))
            } else {
                if let q = n.prompt, !q.isEmpty { out.append(((e.info.kind == .codex ? "› " : "❯ ") + q, th.foreground.withAlphaComponent(0.8), Self.lineFont)) }
                // How long it worked first, so a long reply cuts off rather than it.
                out.append(("Worked \(TerminalView.formatDuration(n.worked))" + (n.reply.map { " · " + $0 } ?? ""), th.dimText, Self.lineFont))
            }
        }
        // How long each has run, in whole minutes (the list is redrawn as the minutes turn, not every second).
        // The same one started several times is one line ("4× …"), long paths cut to their last part (TaskLines).
        for l in TaskLines.group(e.tasks.map { ($0.shown, $0.started) }) {
            out.append((l.shown(long: true), th.dimText, Self.taskFont))
        }
        // The tabs it opened (open_tab), and what's running in each.
        if let p = e.pane {
            for t in Projects.opened(by: p) { out.append(("⧉ \(t.title) · \(t.openedState().text)", th.dimText, Self.taskFont)) }
        }
        return out
    }

    private func height(_ e: AgentsRunning.Entry) -> CGFloat {
        let n = news(e).count
        return Self.rowHeight + (n == 0 ? 0 : CGFloat(n) * Self.lineH + 4)
    }

    override func render() -> CGFloat {
        let pad: CGFloat = 16, w = bounds.width - pad * 2
        var y: CGFloat = 10
        let list = rows
        var right = bounds.width - pad + 6
        right -= button("", id: "close", x: right, y: y - 2, height: 26, symbol: "xmark", style: .plain, rightAligned: true) { [weak self] in
            self?.controller?.collapse()
        } + 2
        // Put in an order of your own: a way back to the agents that need you first.
        if AgentsRunning.shared.hasOwnOrder {
            right -= button("Reset order", id: "reset", x: right, y: y - 2, height: 26, style: .plain, rightAligned: true) {
                AgentsRunning.shared.resetOrder()
            } + 4
        }
        text(AgentsRunning.label(AgentsRunning.shared.all), .systemFont(ofSize: 13.5, weight: .bold), th.foreground, x: pad, y: y + 3, width: right - pad - 4)
        y += 32
        listTop = y
        let several = Set(list.map(\.window)).count > 1
        let heights = list.map(height)
        if !measuring { rowRects = [] }
        // While a row's dragged: the others close up around a gap where it would land, and it floats under the pointer.
        if let d = drag, d.started, list.indices.contains(d.index) {
            let lifted = heights[d.index]
            let top = min(max(d.y - d.grab, listTop), listTop + heights.reduce(0, +) - lifted)
            let to = target(for: d, heights: heights)
            var others = Array(list.indices)
            others.remove(at: d.index)
            for (k, i) in others.enumerated() {
                if k == to { y += lifted }
                drawRow(list[i], i, at: y, width: w, pad: pad, several: several, lit: false)
                y += heights[i]
            }
            if to >= others.count { y += lifted }
            if !measuring, let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 12, color: NSColor.black.withAlphaComponent(0.35).cgColor)
                drawRow(list[d.index], d.index, at: top, width: w, pad: pad, several: several, lit: true, lifted: true)
                ctx.restoreGState()
            }
            return y + 4
        }
        for (i, e) in list.enumerated() {
            drawRow(e, i, at: y, width: w, pad: pad, several: several, lit: hover == "agent.\(i)" || keyed == i)
            y += heights[i]
        }
        return y + 4
    }

    /// Where the dragged row would land among the others: the gap (between them, closed up) whose top is nearest its own.
    private func target(for d: Drag, heights: [CGFloat]) -> Int {
        let top = d.y - d.grab
        var gap = listTop, best = 0, bestDistance = abs(top - gap), k = 0
        for i in heights.indices where i != d.index {
            gap += heights[i]
            k += 1
            if abs(top - gap) < bestDistance { best = k; bestDistance = abs(top - gap) }
        }
        return best
    }

    private func drawRow(_ e: AgentsRunning.Entry, _ i: Int, at y: CGFloat, width w: CGFloat, pad: CGFloat, several: Bool, lit: Bool, lifted: Bool = false) {
        guard let p = e.pane else { return }
        let lines = news(e)
        let extra = lines.isEmpty ? 0 : CGFloat(lines.count) * Self.lineH + 4
        let full = NSRect(x: pad - 6, y: y, width: w + 12, height: Self.rowHeight - 4 + extra)
        let r = NSRect(x: full.minX, y: full.minY, width: full.width, height: Self.rowHeight - 4)
        // Lifted, it's drawn solid (the rows under it don't show through).
        if lifted { fill(full, th.background.mix(th.surface, 0.5), radius: PageCanvas.radius) }
        let base = e.note != nil ? e.info.status.color.withAlphaComponent(th.isDark ? 0.16 : 0.12) : th.surface.withAlphaComponent(0.5)
        fill(full, base, radius: PageCanvas.radius)
        if lit { fill(full, th.foreground.withAlphaComponent(0.07), radius: PageCanvas.radius) }
        if !measuring, visible(r) { e.info.draw(at: r.minX + 10, midY: r.midY, shown: e.shown) }
        let nameX = r.minX + 10 + AgentInfo.markSide + 3 + 6 + 10
        // What it's doing, in its state's color, on the right; where it is (this pane, or another window) after it.
        var status = e.label
        // Stopped but not idle: what it left running (said already when it's what it waits on).
        if !e.tasks.isEmpty, e.hold == nil { status += " · \(e.tasks.count) task\(e.tasks.count == 1 ? "" : "s") running" }
        if p === controller?.host { status += " · here" } else if several { status += " · window \(e.window)" }
        let sf = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        // At most half the row: a long activity ("Bash: …") is cut short rather than run back over the chip and name.
        let sw = min(PageCanvas.textWidth(status, sf), (r.maxX - 12 - nameX) * 0.5)
        let nf = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        let nameEnd = r.maxX - 12 - sw - 10
        var x = nameX
        // A tab in a group: the group's chip, in its color, as the tab bar draws it; then the tab's name.
        if let g = e.group, !g.name.isEmpty {
            let cf = NSFont.systemFont(ofSize: 11, weight: .bold)
            let cw = min(PageCanvas.textWidth(g.name, cf) + 14, max(40, (nameEnd - x) * 0.45))
            let chip = NSRect(x: x, y: (r.midY - 10).rounded(), width: cw, height: 20)
            fill(chip, g.color.withAlphaComponent(0.88), radius: 6)
            text(g.name, cf, g.color.luminance > 0.6 ? NSColor(white: 0.1, alpha: 1) : .white, x: chip.minX + 7, y: chip.minY + 3, width: cw - 14)
            x = chip.maxX + 8
        } else if let g = e.group {
            // An unnamed group: its dot, as on the tab bar.
            fill(NSRect(x: x, y: r.midY - 5, width: 10, height: 10), g.color, radius: 5)
            x += 18
        }
        text(e.title, nf, th.foreground, x: x, y: r.minY + (r.height - 16) / 2, width: nameEnd - x)
        text(status, sf, e.color.blended(withFraction: 0.25, of: th.foreground) ?? th.dimText,
             x: r.maxX - 12 - sw, y: r.minY + (r.height - 15) / 2, width: sw + 2)
        var ly = r.maxY - 4
        for (line, color, font) in lines {
            text(line, font, color, x: nameX, y: ly, width: full.maxX - 12 - nameX)
            ly += Self.lineH
        }
        guard !lifted, drag?.started != true else { return }
        if !measuring { rowRects.append(full) }
        hit(full, "agent.\(i)") { [weak self] in self?.controller?.go(to: p) }
    }

    // MARK: Dragging a row to reorder

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if let i = rowRects.firstIndex(where: { $0.contains(p) }) {
            drag = Drag(index: i, grab: p.y - rowRects[i].minY, start: p, y: p.y)
        }
        super.mouseDown(with: e)
    }

    override func mouseDragged(with e: NSEvent) {
        guard var d = drag else { return super.mouseDragged(with: e) }
        let p = convert(e.locationInWindow, from: nil)
        // A few points' move before it's a drag rather than a click.
        if !d.started, hypot(p.x - d.start.x, p.y - d.start.y) < 4 { return }
        if !d.started { d.started = true; hover = nil }
        d.y = p.y
        drag = d
        NSCursor.closedHand.set()
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        guard let d = drag else { return super.mouseUp(with: e) }
        drag = nil
        guard d.started else { return super.mouseUp(with: e) }
        // Let go: it takes the place it was shown in (no click).
        let list = rows
        if list.indices.contains(d.index) {
            let to = target(for: Drag(index: d.index, grab: d.grab, start: d.start, y: convert(e.locationInWindow, from: nil).y), heights: list.map(height))
            if let pane = list[d.index].pane { AgentsRunning.shared.move(pane, to: to) }
        }
        NSCursor.arrow.set()
        needsDisplay = true
        refreshPointer()
    }

    /// Dev aid: drags row `from` (by mouse events) to where row `to` is, and lets go; the order after.
    func devDrag(from: Int, to: Int) -> String {
        display()
        guard let w = window, rowRects.indices.contains(from), rowRects.indices.contains(to) else { return "no rows (\(rowRects.count))" }
        func event(_ type: NSEvent.EventType, _ y: CGFloat) -> NSEvent? {
            let p = convert(NSPoint(x: rowRects[from].midX, y: y), to: nil)
            return NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil,
                                      eventNumber: 0, clickCount: 1, pressure: 1)
        }
        let a = rowRects[from].midY, b = rowRects[to].midY + (to > from ? 8 : -8)
        if let e = event(.leftMouseDown, a) { mouseDown(with: e) }
        for k in 1...6 { if let e = event(.leftMouseDragged, a + (b - a) * CGFloat(k) / 6) { mouseDragged(with: e) } }
        if let e = event(.leftMouseUp, b) { mouseUp(with: e) }
        display()
        return AgentsRunning.shared.entries.compactMap { $0.pane?.tab?.title }.joined(separator: ",")
    }

    override func keyDown(with e: NSEvent) {
        let n = rows.count
        switch e.keyCode {
        case 53: if drag != nil { drag = nil; needsDisplay = true } else { controller?.collapse() }
        case 125: keyed = n == 0 ? nil : min(n - 1, (keyed ?? -1) + 1)
        case 126: keyed = n == 0 ? nil : max(0, (keyed ?? n) - 1)
        case 36, 76: if let k = keyed, rows.indices.contains(k), let p = rows[k].pane { controller?.go(to: p) }
        default: super.keyDown(with: e)
        }
    }
}
