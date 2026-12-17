import CCanvas
import Foundation
import WinSDK

// "3 agents running", as on the Mac (AgentsRunning.swift there): a frosted pill in the top right of each window's
// focused terminal (above its files-changed pill) while coding agents run anywhere in Solanum, with a dot in each one's
// state's color. Clicking it grows it into a frosted panel: a row for every tab running one, in any window, the ones that
// need you first; clicking a row (or ↑ ↓ and Enter) goes to that tab, and rows drag into an order of your own.
//
// It also says when an agent finishes, or stops to ask you something, in a tab you're not looking at, in place of the
// corner card: the pill announces it for a few seconds ("✓ T1 finished · 4m 23s"), then keeps a "1 new" badge and a
// ring round that agent's dot, and its row has your prompt, how long it worked and the start of the reply, until you go
// to that tab.

/// Every agent running in Solanum, in every window.
final class AgentsRunning {
    static let shared = AgentsRunning()

    /// An agent that finished (or stopped to ask something) while you weren't looking.
    struct Note {
        let status: AgentStatus
        let prompt: String?
        let reply: String?
        let worked: TimeInterval
        /// A background task that finished (its command), rather than the agent itself.
        var task: String? = nil
        var at = Date()
    }

    struct Entry {
        weak var pane: TerminalPane?
        let info: AgentInfo
        let note: Note?
        let title: String
        let group: (name: String, color: UInt32)?
        /// Which window it's in (1-based), said only when there are several.
        let window: Int
        /// What it left running (background tasks), oldest first.
        var tasks: [AgentTask] = []
        /// The state it shows (TerminalPane.shownStatus: still waiting on something is working), when it differs.
        var shownState: AgentStatus? = nil
        /// Its tab's group (a project's, or one of the user's): the pill and the edge strip keep a group's dots together.
        weak var cluster: TabGroup? = nil
        /// A worker done with work to review: the pill counts it "ready", as the Mac's.
        var ready = false

        /// What it's still waiting on, stopped (see AgentHold): a project's entry is its Lead's.
        var hold: AgentHold? { info.status == .done ? pane?.hold : nil }
        var shown: AgentStatus { shownState ?? info.status }
        var rgb: UInt32 { shown.rgb }
        var label: String { hold?.label ?? info.status.label }

        /// Its dot centered on (`x`, `y`), `r` across half: in the state it shows, half orange while what it left
        /// running runs (see AgentDot).
        func drawDot(on canvas: Canvas, x: Float, y: Float, r: Float) {
            AgentDot.draw(on: canvas, x: x, y: y, r: r, status: shown, tasks: !tasks.isEmpty)
        }
    }

    /// One dot on the pill or the edge strip: an agent's, or a folded project's (its Lead's, in the project's state),
    /// with the panes it stands for (the line or bar marking the tab you're on goes under it when it's one of them).
    struct Spot {
        let entry: Entry
        let panes: Set<ObjectIdentifier>
        /// How many agents it stands for (a folded project's Lead and workers).
        var count: Int { panes.count }
    }

    /// A run of dots sharing a group (a project's, or one of the user's), with a line in its chip's color by them; a
    /// project's folds into its Lead's dot unless every project is opened out (EdgeStrip.allOpen). `fold`: there's a
    /// project here to fold, and whether it shows open.
    struct Run {
        weak var group: TabGroup?
        let spots: [Spot]
        let fold: Bool?
    }

    /// The agents in tab order (`inTabOrder`) cut into runs by group, each project with workers folded into its Lead's
    /// dot unless `open`: the pill's dots and the edge strip's.
    static func runs(open: Bool) -> [Run] {
        var cut: [(group: TabGroup?, entries: [Entry])] = []
        for e in shared.inTabOrder {
            if let last = cut.last, last.group === e.cluster { cut[cut.count - 1].entries.append(e) } else { cut.append((e.cluster, [e])) }
        }
        return cut.map { run in
            let one = { (e: Entry) in Spot(entry: e, panes: Set(e.pane.map { [ObjectIdentifier($0)] } ?? [])) }
            let folded = foldProjects(run.entries)
            guard run.group != nil, folded.count < run.entries.count else { return Run(group: run.group, spots: run.entries.map(one), fold: nil) }
            if open { return Run(group: run.group, spots: run.entries.map(one), fold: true) }
            let kept = Set(folded.compactMap { $0.pane.map(ObjectIdentifier.init) })
            let under = Set(run.entries.compactMap { $0.pane.map(ObjectIdentifier.init) }.filter { !kept.contains($0) })
            return Run(group: run.group, spots: folded.map { e in
                guard let lead = e.pane, ProjectBook.led(by: lead) != nil else { return one(e) }
                return Spot(entry: e, panes: under.union([ObjectIdentifier(lead)]))
            }, fold: false)
        }
    }

    /// The order of agents in tab order (`clusters`: each one's group, nil for none) with each group's together where
    /// its first tab is: as indices into `clusters`. (The Mac's AgentsRunning.tabOrder.)
    static func tabOrder<G: Hashable>(_ clusters: [G?]) -> [Int] {
        var firstAt: [G: Int] = [:]
        for (i, g) in clusters.enumerated() { if let g, firstAt[g] == nil { firstAt[g] = i } }
        return clusters.indices.sorted { a, b in
            let ka = clusters[a].flatMap { firstAt[$0] } ?? a, kb = clusters[b].flatMap { firstAt[$0] } ?? b
            return ka != kb ? ka < kb : a < b
        }
    }

    /// One for each tab running an agent, a project folded into its Lead's (the agents list's rows).
    private(set) var entries: [Entry] = []
    /// Every agent, a project's workers each on their own (the pill's count).
    private(set) var all: [Entry] = []
    /// Every agent as `all` has them, each group's together, in tab order across the windows: the pill's and the edge
    /// strip's dots, which stay put as you go from tab to tab.
    private(set) var inTabOrder: [Entry] = []
    /// The news the pills are announcing now, and whose, until when.
    private(set) var announcing: (pane: TerminalPane, note: Note, until: Date)?
    static let announceTime: TimeInterval = 6
    var unseen: Int { entries.filter { $0.note != nil }.count }
    /// What the pills show, to redraw only when it changes.
    private(set) var signature = ""

    /// What `pane`'s agent left running (background tasks), from the last scan.
    func tasks(of pane: TerminalPane) -> [AgentTask] { tasksForTest[ObjectIdentifier(pane)] ?? tasks[ObjectIdentifier(pane)] ?? [] }

    // MARK: Background tasks

    /// Each tab's background tasks from the last scan, and the processes seen running while its agent had stopped
    /// working (those are the background ones; one it runs while working is its own command, until it's still there
    /// once the agent stops).
    private var tasks: [ObjectIdentifier: [AgentTask]] = [:]
    private var background: [ObjectIdentifier: Set<Int>] = [:]
    private var lastScan = Date.distantPast
    private var scanning = false

    /// Looks again at what the agents on this PC have running, off the window's thread, every couple of seconds.
    private func scanTasks(_ panes: [TerminalPane]) {
        guard !scanning, Date().timeIntervalSince(lastScan) >= 2 else { return }
        var shells: [ObjectIdentifier: DWORD] = [:]
        var byID: [ObjectIdentifier: TerminalPane] = [:]
        for p in panes where p.sshArguments == nil && p.shellProcessID != 0 {
            shells[ObjectIdentifier(p)] = p.shellProcessID
            byID[ObjectIdentifier(p)] = p
        }
        guard !shells.isEmpty || !tasks.isEmpty else { return }
        scanning = true
        lastScan = Date()
        let post = TerminalWindow.onAnyWindowThread
        startThread { [weak self] in
            let found = AgentTasks.scan(shells)
            post { self?.took(found, byID) }
        }
    }

    private func took(_ found: [ObjectIdentifier: [AgentTask]], _ panes: [ObjectIdentifier: TerminalPane]) {
        scanning = false
        var changed = false
        for (id, pane) in panes {
            let now = found[id] ?? []
            let running = Set(now.map(\.pid))
            let idle = pane.agentShown.map { $0.status != .working } ?? false
            var bg = background[id, default: []].intersection(running)
            if idle { bg.formUnion(running) }
            background[id] = bg
            var shown = now.filter { bg.contains($0.pid) }
            let before = tasks[id] ?? []
            // Claude Code's own footer says how many background shells it has ("· 1 shell ·"): ones the scan didn't
            // find (out of its reach, or started some other way) still count, as "a background shell" (pids below 0).
            if idle {
                let missing = ChatLog.backgroundShells(Self.footer(of: pane)) - shown.count
                if missing > 0 {
                    for i in 1...missing {
                        shown.append(before.first { $0.pid == -i } ?? AgentTask(pid: -i, command: "a background shell", started: Date()))
                    }
                }
            }
            // One that's finished while the agent's stopped, in a tab you're not looking at: news.
            if idle, pane.host?.isWatching(pane) == false, let done = before.first(where: { t in !shown.contains { $0.pid == t.pid } }),
               let status = pane.agentShown?.status {
                announce(Note(status: status, prompt: nil, reply: nil, worked: Date().timeIntervalSince(done.started), task: done.shown), from: pane)
            }
            if shown != before { tasks[id] = shown; changed = true }
        }
        for id in tasks.keys where panes[id] == nil { tasks[id] = nil; background[id] = nil; changed = true }
        if changed {
            refresh()
            TerminalWindow.allWindows.forEach { $0.agentsChanged() }
        }
    }

    /// The rows from the cursor down, where Claude Code's footer is (under its input box).
    static func footer(of pane: TerminalPane) -> [String] {
        let t = pane.terminal
        guard t.rows > 0 else { return [] }
        return (max(0, t.cursorY)..<min(t.rows, t.cursorY + 8)).map { t.screen[$0].text() }
    }

    /// For tests: a tab's background tasks, as if scanned (and kept, whatever the scans find, until set again; empty
    /// lets the scans have it back).
    func setTasksForTest(_ list: [AgentTask], for pane: TerminalPane) {
        tasks[ObjectIdentifier(pane)] = list
        tasksForTest[ObjectIdentifier(pane)] = list.isEmpty ? nil : list
        refresh()
    }
    private var tasksForTest: [ObjectIdentifier: [AgentTask]] = [:]

    /// The order you've dragged them into (by pane), for as long as Solanum runs; empty for theirs.
    private var ownOrder: [ObjectIdentifier] = []
    var hasOwnOrder: Bool { !ownOrder.isEmpty }

    func move(_ pane: TerminalPane, to index: Int) {
        var order = entries.compactMap { $0.pane.map(ObjectIdentifier.init) }
        let id = ObjectIdentifier(pane)
        guard let from = order.firstIndex(of: id) else { return }
        order.remove(at: from)
        order.insert(id, at: min(max(0, index), order.count))
        ownOrder = order
        refresh()
    }

    func resetOrder() {
        ownOrder = []
        refresh()
    }

    /// Looked at again from each window's timer: which agents run, in what state, with what news. True when what the
    /// pills show has changed.
    @discardableResult
    func refresh() -> Bool {
        var list: [Entry] = []
        let windows = TerminalWindow.allWindows
        for (w, window) in windows.enumerated() {
            for p in window.allPanes {
                guard let info = p.agentShown, info.status != .failed else {
                    if p.agentNote != nil { p.agentNote = nil }
                    continue
                }
                // Seen once you're looking at it; stale once it's working again.
                if p.agentNote != nil, window.isWatching(p) || info.status == .working { p.agentNote = nil }
                list.append(Entry(pane: p, info: info, note: p.agentNote, title: p.tabTitle,
                                  group: p.group.map { ($0.name, $0.color.rgb) }, window: w + 1, tasks: tasks(of: p),
                                  shownState: p.shownStatus, cluster: p.group,
                                  ready: ProjectBook.worker(p).map { AgentRailStatus.ready(AgentRail.facts(of: $0.worker)) } ?? false))
            }
        }
        // (A worker's state, which folding hides, still shows on the Agents side and its tab: their holds are in the signature.)
        let holds = list.map { "\($0.pane?.hold?.label ?? "")\($0.shown)\($0.tasks.count)\($0.ready)" }.joined(separator: ",")
        // Every agent's background tasks are looked for, workers' too (folded into their Lead's entry below).
        let panes = list.compactMap(\.pane)
        all = list
        inTabOrder = Self.tabOrder(list.map { $0.cluster.map(ObjectIdentifier.init) }).map { list[$0] }
        list = Self.foldProjects(list)
        let ids = Set(list.compactMap { $0.pane.map(ObjectIdentifier.init) })
        ownOrder.removeAll { !ids.contains($0) }
        let placed = Dictionary(ownOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        list = list.enumerated().sorted { a, b in
            let pa = a.element.pane.flatMap { placed[ObjectIdentifier($0)] } ?? Int.max
            let pb = b.element.pane.flatMap { placed[ObjectIdentifier($0)] } ?? Int.max
            if pa != pb { return pa < pb }
            let ua = AgentSummary.order(a.element.shown), ub = AgentSummary.order(b.element.shown)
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
        if let a = announcing, Date() >= a.until || a.pane.agentNote == nil || !panes.contains(where: { $0 === a.pane }) { announcing = nil }
        scanTasks(panes)
        // (Each task by its minutes running too, so the list's "12m" moves on; the dots' order, as tabs move.)
        let sig = list.map { e in "\(e.pane.map { ObjectIdentifier($0).hashValue } ?? 0) \(e.info.kind.command) \(e.shown) \(e.title) \(e.group?.name ?? "-") \(e.note != nil) \(e.window) "
            + e.tasks.map { "\($0.pid):\(Int(-$0.started.timeIntervalSinceNow / 60))" }.joined(separator: ",") }
            .joined(separator: "|") + (announcing.map { " announcing \($0.note.at.timeIntervalSince1970)" } ?? "") + " \(ownOrder.count) " + holds
            + " " + inTabOrder.map { "\($0.pane.map { ObjectIdentifier($0).hashValue } ?? 0)\($0.note != nil)" }.joined(separator: ",")
        entries = list
        let changed = sig != signature
        signature = sig
        return changed
    }

    /// The pills laid out again now (projects folded or opened out, so their widths change), every window drawn again.
    func relayoutPills() {
        refresh()
        TerminalWindow.allWindows.forEach { $0.agentsChanged() }
    }

    /// A project is one entry, its Lead's (see Core's ProjectFold): the most pressing state among its Lead and workers
    /// (needing you, then working), news from any of them, their tasks, and "Lead + 3 workers" for its name. Workers
    /// whose Lead isn't running an agent stay entries of their own.
    static func foldProjects(_ list: [Entry]) -> [Entry] {
        let projects = ProjectBook.projects
        func id(_ p: ProjectInfo?) -> Int? { p.flatMap { p in projects.firstIndex { $0 === p } } }
        let roles = list.map { e -> ProjectFold.Role in
            guard let pane = e.pane else { return .none }
            if let i = id(ProjectBook.led(by: pane)) { return .lead(i) }
            if let i = id(ProjectBook.worker(pane)?.project) { return .worker(i) }
            return .none
        }
        return ProjectFold.fold(roles).map { kept in
            let e = list[kept.index]
            guard !kept.workers.isEmpty else { return e }
            let all = [e] + kept.workers.map { list[$0] }
            let status = ProjectFold.status(all.map(\.info.status)) ?? e.info.status
            let shown = all.map(\.shown).min { AgentSummary.order($0) < AgentSummary.order($1) } ?? e.shown
            let name = e.pane.flatMap { ProjectBook.led(by: $0)?.name } ?? e.title
            let n = kept.workers.count
            // Its group's chip says the project's name; without one, its name is said here.
            let title = e.group.map { !$0.name.isEmpty } == true ? "Lead + \(n) worker\(n == 1 ? "" : "s")" : ProjectFold.place(name, workers: n)
            return Entry(pane: e.pane, info: AgentInfo(kind: e.info.kind, status: status), note: all.compactMap(\.note).first, title: title,
                         group: e.group, window: e.window, tasks: all.flatMap(\.tasks), shownState: shown, cluster: e.cluster)
        }
    }

    /// An agent finished (or is asking something) in `pane` while you weren't looking: every window's pill announces it
    /// for a few seconds, then keeps it as news until you go there. False when no pill would say it (turned off, or no
    /// window shows a terminal), for the corner card to say it instead.
    @discardableResult
    func announce(_ note: Note, from pane: TerminalPane) -> Bool {
        guard AppSettings.shared.agentsPill, TerminalWindow.allWindows.contains(where: { $0.showsAgentsPill }) else { return false }
        pane.agentNote = note
        announcing = (pane, note, Date().addingTimeInterval(Self.announceTime))
        // The edge strips say it as a line of its own (several at once stack).
        if AppSettings.shared.pillsOnEdge { TerminalWindow.allWindows.forEach { $0.edgeStrip.add(note, from: pane) } }
        refresh()
        TerminalWindow.allWindows.forEach { $0.agentsChanged() }
        return true
    }

    /// Brings `pane` forward: its window and its tab.
    func go(to pane: TerminalPane) {
        pane.agentNote = nil
        if announcing?.pane === pane { announcing = nil }
        pane.host?.goTo(pane)
        refresh()
        TerminalWindow.allWindows.forEach { $0.agentsChanged() }
    }

    /// "1 needs you · 2 working · 5 done", "1 agent working", "8 agents done".
    static func label(_ statuses: [AgentStatus]) -> String { AgentSummary.label(statuses, holds: statuses.map { _ in nil }) }

    /// As that, but stopped ones still waiting (see AgentHold) aren't counted done: "1 running a command", "1 agent
    /// waiting on workers".
    static func label(_ entries: [Entry]) -> String { AgentSummary.label(entries.map(\.shown), holds: entries.map { _ in nil }, ready: entries.map(\.ready)) }

    /// "T1 finished · 4m 23s", "T2 needs you".
    static func announcement(_ n: Note, _ pane: TerminalPane) -> String {
        let name = pane.tabTitle
        if let t = n.task { return "\(name) · \(t.count > 32 ? String(t.prefix(30)) + "…" : t) finished" }
        return n.status == .waiting ? "\(name) needs you" : "\(name) finished · \(NoticeRules.formatDuration(n.worked))"
    }
}

/// One window's pill and its list, over the window's focused terminal.
final class AgentsPill {
    var invalidate: () -> Void = {}
    var animate: () -> Void = {}

    private(set) weak var pane: TerminalPane?
    private(set) var expanded = false
    /// On the edge strip instead (Settings › Pills go): only its list shows, grown from the strip's top. Switched there,
    /// the pill is gone at once, and nothing of its slide is left for when it comes back.
    var onEdge = false {
        didSet {
            guard onEdge, !oldValue else { return }
            widthFrom = nil
            lastWidth = 0
            lineMove = nil
        }
    }
    private var entries: [AgentsRunning.Entry] { AgentsRunning.shared.entries }

    private var hits: [(rect: UIRect, id: String, run: (() -> Void)?)] = []
    private(set) var hover: String?
    private var pillRect: UIRect?
    private var panelRect: UIRect?
    /// The row picked with the arrow keys.
    private var keyed: Int?

    /// Growing out of the pill (or back), and the pulse as news comes.
    private var morph: (start: Date, opening: Bool)?
    private var pulseStart: Date?
    private var pulsedFor: Date?
    private static let growTime = 0.3, shrinkTime = 0.22, pulseTime = 1.6
    /// The pill sliding to a new width (news coming or going).
    private var widthFrom: (width: Float, start: Date)?
    private var lastWidth: Float = 0

    var isAnimating: Bool { morph != nil || pulseStart != nil || widthFrom != nil || lineMove != nil || EdgeStrip.isFolding }

    /// From the window's animation timer. True while there's more to show.
    func tick() -> Bool {
        let now = Date()
        if let m = lineMove, now.timeIntervalSince(m.start) >= Self.lineTime { lineMove = nil }
        if let m = morph, now.timeIntervalSince(m.start) >= (m.opening ? Self.growTime : Self.shrinkTime) { morph = nil }
        if let p = pulseStart, now.timeIntervalSince(p) >= Self.pulseTime { pulseStart = nil }
        if let w = widthFrom, now.timeIntervalSince(w.start) >= 0.25 {
            widthFrom = nil
            // Whatever it's drawn at next is where it settles (not a new slide from where this one began).
            lastWidth = 0
        }
        return isAnimating
    }

    /// Not drawn this frame (on the edge strip, closed): no spot of it takes the mouse.
    func notShown() {
        hits = []
        pillRect = nil
        panelRect = nil
    }

    /// The pill shows over `pane`, or nowhere (nil). New news pulses.
    func follow(_ pane: TerminalPane?) {
        if pane !== self.pane, expanded { collapse(animated: false) }
        self.pane = pane
        if let a = AgentsRunning.shared.announcing, a.note.at != pulsedFor {
            pulsedFor = a.note.at
            pulseStart = Date()
            animate()
        }
    }

    /// The files-changed panel folds when this opens (and this when it does).
    var onExpand: () -> Void = {}

    func expand() {
        guard !expanded, pane != nil, !entries.isEmpty else { return }
        onExpand()
        expanded = true
        keyed = nil
        morph = (Date(), true)
        animate()
        invalidate()
    }

    func collapse(animated: Bool = true) {
        guard expanded else { return }
        expanded = false
        drag = nil
        morph = animated ? (Date(), false) : nil
        if animated { animate() }
        invalidate()
    }

    private func go(to pane: TerminalPane) {
        collapse(animated: pane === self.pane)
        AgentsRunning.shared.go(to: pane)
    }

    // MARK: Sizes

    private static let pillHeight: Float = 30, maxDots = 10, rowHeight: Float = 38, lineH: Float = 17

    /// The pill's words: the news while it announces it, else what every agent is doing (each worker on its own).
    private var label: String {
        if let a = AgentsRunning.shared.announcing { return AgentsRunning.announcement(a.note, a.pane) }
        return AgentsRunning.label(AgentsRunning.shared.all)
    }
    private var badge: String? {
        let n = AgentsRunning.shared.unseen
        return n > 0 && AgentsRunning.shared.announcing == nil ? "\(n) new" : nil
    }

    // The dots as on the Mac's pill and the edge strip: 7 points with 7 between, a ringed one (unseen news) 12 wide so its
    // ring keeps clear of the dots beside it; between runs (projects, groups) 5 more only while projects are opened out.
    private static let dotSize: Float = 7, dotGap: Float = 7, runGap: Float = 5, afterDots: Float = 4
    private static func slot(_ e: AgentsRunning.Entry) -> Float { e.note != nil ? 12 : dotSize }
    private static var runSpace: Float { dotGap + (EdgeStrip.allOpen ? runGap : 0) }
    // The fold arrow: 4 wide, 4 after what's before it, its end 13 from the pill's edge (as far as the sparkles are from
    // the other), or `badgeGap` before the badge, which sits `badgeEnd` from the edge.
    private static let arrowW: Float = 8, endPad: Float = 13, badgeGap: Float = 6, badgeEnd: Float = 8

    /// The runs of dots (folded unless every project is opened out), as many as fit the pill's widest (420) after its
    /// label, mark, arrow and badge, the rest counted ("+3"); whether there's a project to fold; how many there are.
    private func spots(_ p: PanelPaint) -> (runs: [AgentsRunning.Run], canFold: Bool, total: Int) {
        let all = AgentsRunning.runs(open: EdgeStrip.allOpen)
        let canFold = all.contains { $0.fold != nil }
        let s = p.scale
        let room = 420 - 32 - p.width(label, pixels: 12, semibold: true) / s - 8 - 60 - (badge.map { p.width($0, pixels: 10, semibold: true) / s + 24 } ?? 0)
        var left = max(Self.maxDots, Int(room / (Self.dotSize + Self.dotGap))), total = 0
        var cut: [AgentsRunning.Run] = []
        for run in all {
            total += run.spots.count
            guard left > 0 else { continue }
            cut.append(AgentsRunning.Run(group: run.group, spots: Array(run.spots.prefix(left)), fold: run.fold))
            left -= min(left, run.spots.count)
        }
        return (cut, canFold, total)
    }

    /// Its width at rest, in pixels.
    private func pillWidth(_ p: PanelPaint) -> Float {
        let s = p.scale
        if AgentsRunning.shared.announcing != nil { return 34 * s + p.width(label, pixels: 12, semibold: true) + 14 * s }
        let sp = spots(p)
        let shown = sp.runs.flatMap(\.spots)
        let dots = shown.reduce(Float(0)) { $0 + Self.slot($1.entry) } + Float(max(0, shown.count - sp.runs.count)) * Self.dotGap
            + Float(max(0, sp.runs.count - 1)) * Self.runSpace
        var w = 32 * s + p.width(label, pixels: 12, semibold: true) + (dots > 0 ? (8 + dots + Self.afterDots) * s : 0)
        if sp.total > shown.count { w += 4 * s + p.width("+\(sp.total - shown.count)", pixels: 11, semibold: true) }
        if sp.canFold { w += Self.arrowW * s }
        if let b = badge {
            w += ((sp.canFold ? Self.badgeGap : 4) + 12 + Self.badgeEnd) * s + p.width(b, pixels: 10, semibold: true)
        } else {
            w += (sp.canFold ? Self.endPad : 12) * s
        }
        return w
    }

    /// The width its contents are laid out at: where it's going, while it slides there (its card grows or shrinks to the
    /// left, the contents held against its right edge, so the arrow and dots stay put).
    private var contentWidth: Float = 0

    /// Where the pill would go over `area`: its bottom is where the files-changed pill starts.
    func pillFrame(in area: UIRect, _ p: PanelPaint) -> UIRect {
        let s = p.scale, inset = 10 * s, right = PromptChangesPanel.barStrip * s
        var w = min(pillWidth(p), 420 * s, area.width - inset - right)
        contentWidth = w.rounded()
        if abs(w - lastWidth) > 1, lastWidth > 0, widthFrom == nil, !expanded { widthFrom = (lastWidth, Date()); animate() }
        if let f = widthFrom {
            let t = Float(min(1, Date().timeIntervalSince(f.start) / 0.25))
            let e = 1 - pow(1 - t, 3)
            let target = w
            w = f.width + (target - f.width) * e
            if t >= 1 { lastWidth = target }
        } else {
            lastWidth = w
        }
        return UIRect(x: (area.maxX - w - right).rounded(), y: (area.y + inset).rounded(), width: w.rounded(), height: (Self.pillHeight * s).rounded())
    }

    private func panelFrame(in area: UIRect, _ p: PanelPaint) -> UIRect {
        let s = p.scale, inset = 10 * s, right = PromptChangesPanel.barStrip * s
        let w = min(400 * s, max(300 * s, area.width * 0.4), area.width - inset - right)
        let h = max(80 * s, min(renderList(p, width: w, top: 0, x0: 0, measuring: true) + 2 * s, area.height - inset * 2))
        return UIRect(x: (area.maxX - w - right).rounded(), y: (area.y + inset).rounded(), width: w.rounded(), height: h.rounded())
    }

    /// How far down the list is scrolled.
    private var scrollY: Float = 0
    private var scrollMaxY: Float = 0

    // MARK: The line under this tab's agent

    /// Where the line under the dot of the agent in the tab it's drawn over is (its middle, from the pill's right edge),
    /// and where it's gliding from as you go from tab to tab.
    private var lineAt: Float?
    private var lineMove: (from: Float, start: Date)?
    private static let lineTime: TimeInterval = 0.2

    private var lineNow: Float? {
        guard let to = lineAt else { return nil }
        guard let m = lineMove else { return to }
        let t = Float(min(1, Date().timeIntervalSince(m.start) / Self.lineTime))
        return t >= 1 ? to : m.from + (to - m.from) * (1 - pow(1 - t, 3))
    }

    private func moveLine(to x: Float?) {
        guard x != lineAt else { return }
        let from = lineNow
        lineAt = x
        guard let from, x != nil, !Self.reduceMotion else {
            lineMove = nil
            return
        }
        lineMove = (from, Date())
        animate()
    }

    /// Windows' own "Animation effects" setting is off (SPI_GETCLIENTAREAANIMATION), which turns off motion like this.
    static var reduceMotion: Bool {
        var on: WindowsBool = true
        _ = SystemParametersInfoW(UINT(0x1042), 0, &on, 0)
        return !on.boolValue
    }

    // MARK: Drawing

    /// Over `pane`'s terminal (`area`): the pill, or the list. Where the pill ends (for the files-changed pill under it);
    /// nil when it isn't shown.
    @discardableResult
    func draw(over pane: TerminalPane, area: UIRect, canvas: Canvas, scale s: Float) -> Float? {
        hits = []
        rowRects = []
        pillRect = nil
        panelRect = nil
        guard pane === self.pane, !entries.isEmpty || morph != nil, !onEdge || expanded || morph != nil else { return nil }
        lastScale = s
        let p = PanelPaint(canvas: canvas, scale: s)
        let pill = pillFrame(in: area, p)
        let bottom = pill.maxY - area.y
        if let m = morph {
            let panel = panelFrame(in: area, p)
            let span = m.opening ? Self.growTime : Self.shrinkTime
            let t = Float(min(1, Date().timeIntervalSince(m.start) / span))
            let e = m.opening ? 1 - pow(1 - t, 3) : t * t
            let k = m.opening ? e : 1 - e
            let r = UIRect(x: pill.x + (panel.x - pill.x) * k, y: pill.y + (panel.y - pill.y) * k,
                           width: pill.width + (panel.width - pill.width) * k, height: pill.height + (panel.height - pill.height) * k)
            PromptChangesPanel.card(p, r)
            sol_canvas_push_clip(canvas.raw, r.x, r.y, r.width, r.height)
            if k < 0.35 {
                sol_canvas_push_opacity(canvas.raw, 1 - k / 0.35)
                drawPill(p, UIRect(x: r.x, y: r.y, width: pill.width, height: pill.height), recording: false)
                sol_canvas_pop_opacity(canvas.raw)
            } else {
                sol_canvas_push_opacity(canvas.raw, min(1, (k - 0.35) / 0.4))
                renderList(p, width: panel.width, top: r.y, x0: r.x, measuring: false, clip: r, recording: false)
                sol_canvas_pop_opacity(canvas.raw)
            }
            sol_canvas_pop_clip(canvas.raw)
            return bottom
        }
        if expanded {
            let panel = panelFrame(in: area, p)
            panelRect = panel
            PromptChangesPanel.card(p, panel)
            sol_canvas_push_clip(canvas.raw, panel.x, panel.y, panel.width, panel.height)
            let full = renderList(p, width: panel.width, top: panel.y - scrollY, x0: panel.x, measuring: false, clip: panel)
            sol_canvas_pop_clip(canvas.raw)
            scrollMaxY = max(0, full + 12 * s - panel.height)
            if scrollY > scrollMaxY { scrollY = scrollMaxY }
            drawHoverTip(p, within: area)
            return bottom
        }
        pillRect = pill
        PromptChangesPanel.card(p, pill)
        // The whole pill first: the fold arrow's spot, recorded after, is over it.
        hits.append((pill, "agents", { [weak self] in
            guard let self else { return }
            // While it announces news, a click goes to that agent; otherwise it opens the list.
            if let a = AgentsRunning.shared.announcing { self.go(to: a.pane) } else { self.expand() }
        }))
        sol_canvas_push_clip(canvas.raw, pill.x, pill.y, pill.width, pill.height)
        drawPill(p, pill, recording: true)
        sol_canvas_pop_clip(canvas.raw)
        drawHoverTip(p, within: area)
        return bottom
    }

    /// The pill's contents in its card `card`: laid out at `contentWidth`, against the card's right edge.
    private func drawPill(_ p: PanelPaint, _ card: UIRect, recording: Bool) {
        let s = p.scale, fg = TerminalPalette.foreground, c = p.canvas.raw
        let r = UIRect(x: card.maxX - contentWidth, y: card.y, width: contentWidth, height: card.height)
        if let a = AgentsRunning.shared.announcing {
            // The news, on its state's color, pulsing as it comes.
            let tint = a.note.status.rgb
            let pulse: Float = pulseStart.map { Float(sin(Date().timeIntervalSince($0) / Self.pulseTime * 2 * .pi * 2 - .pi / 2) * 0.5 + 0.5) } ?? 0
            p.fill(card, tint, 0.14 + 0.22 * pulse, radius: PromptChangesPanel.radius)
            if hover == "agents" { p.fill(card, fg, 0.08, radius: PromptChangesPanel.radius) }
            let cx = r.x + 19 * s, cy = r.y + r.height / 2, rad = 8 * s
            sol_canvas_fill_ellipse(c, cx, cy, rad, rad, tint, 1)
            if a.note.status == .waiting {
                let t = Array("?".utf16), tw = sol_canvas_measure_label(c, t, 1, 11 * s, 1)
                sol_canvas_draw_label(c, cx - tw / 2, cy - rad, tw + 2, rad * 2, t, 1, 11 * s, 1, 0xFFFFFF, 1)
            } else {
                sol_canvas_draw_icon(c, cx - rad, cy - rad, rad * 2, rad * 2, 0xE73E, 9 * s, 0xFFFFFF, 1)
            }
            p.label(label, UIRect(x: r.x + 34 * s, y: r.y, width: max(0, r.width - 44 * s), height: r.height), pixels: 12, semibold: true)
            return
        }
        if hover == "agents" { p.fill(card, fg, 0.08, radius: PromptChangesPanel.radius) }
        // The agents' mark (whichever agents they are), the sparkles, as on the edge strip, and a frame in the accent.
        sol_canvas_stroke_rounded(c, card.x + 0.5, card.y + 0.5, card.width - 1, card.height - 1, PromptChangesPanel.radius * s, TerminalPalette.accent, 0.35, 1)
        PromptChangesPanel.sparkles(p, UIRect(x: r.x + 11 * s, y: r.y + (r.height - 14 * s) / 2, width: 14 * s, height: 14 * s), color: TerminalPalette.accent)
        p.label(label, UIRect(x: r.x + 32 * s, y: r.y, width: max(0, r.width - 40 * s), height: r.height), pixels: 12, semibold: true)
        var x = r.x + 32 * s + p.width(label, pixels: 12, semibold: true) + 8 * s
        let sp = spots(p)
        let mine = pane.map(ObjectIdentifier.init)
        var mineAt: Float?
        let cy = r.y + r.height / 2
        // Each agent's dot (or a folded project's), a group's together under a short line in its chip's color, so other
        // projects' agents read as theirs.
        for (k, run) in sp.runs.enumerated() {
            if k > 0 { x += Self.runSpace * s }
            let start = x
            for (i, spot) in run.spots.enumerated() {
                if i > 0 { x += Self.dotGap * s }
                let e = spot.entry
                let slot = Self.slot(e) * s
                let cx = x + slot / 2
                if mineAt == nil, let mine, spot.panes.contains(mine) { mineAt = r.maxX - cx }
                e.drawDot(on: p.canvas, x: cx, y: cy, r: Self.dotSize * s / 2)
                // Unseen news: a ring round its dot.
                if e.note != nil {
                    let ring = Self.dotSize * s / 2 + 2.5 * s
                    sol_canvas_stroke_rounded(c, cx - ring, cy - ring, ring * 2, ring * 2, ring, e.rgb, 1, 1.2 * s)
                }
                x += slot
            }
            if let g = run.group { p.fill(UIRect(x: start, y: (cy - 9 * s).rounded(), width: x - start, height: 2 * s), g.color.rgb, 0.9, radius: 1) }
        }
        if !sp.runs.isEmpty { x += Self.afterDots * s }
        // The line under the dot of the agent in this tab, gliding to another's as you go from tab to tab (kept from the
        // right edge, which stays put as the pill grows or shrinks).
        if recording {
            moveLine(to: mineAt)
            spotsDrawn = sp.runs.reduce(0) { $0 + $1.spots.count }
        }
        if let lx = lineNow { p.fill(UIRect(x: (r.maxX - lx - 4 * s).rounded(), y: (cy + 6 * s).rounded(), width: 8 * s, height: 2 * s), TerminalPalette.accent, 1, radius: 1) }
        let shownCount = sp.runs.reduce(0) { $0 + $1.spots.count }
        if sp.total > shownCount {
            let m = "+\(sp.total - shownCount)"
            x += 2 * s
            p.label(m, UIRect(x: x, y: r.y, width: 40 * s, height: r.height), pixels: 11, semibold: true, alpha: 0.55)
            x += p.width(m, pixels: 11, semibold: true) + 2 * s
        }
        if sp.canFold {
            // The arrow that opens every project out into its Lead and workers (or folds them back), as the edge strip's
            // handle does: pointing right while folded, left while open, morphing through a line (› | ‹) as they move.
            let ax = x + 4 * s, aw = 4 * s, ah = 8 * s
            let flip = 1 - 2 * EdgeStrip.openness()      // 1 pointing right, 0 a line, -1 pointing left
            let half = aw / 2 * flip, mid = ax + aw / 2
            let xy: [Float] = [mid - half, cy - ah / 2, mid + half, cy, mid - half, cy + ah / 2]
            xy.withUnsafeBufferPointer {
                sol_canvas_stroke_polyline(c, $0.baseAddress, 3, 0, TerminalPalette.accent, hover == "fold" ? 1 : 0.85, 1.5 * s)
            }
            // The whole arrow's area, full height: from just after the dots to the pill's edge (or halfway to the badge).
            let end = badge == nil ? card.maxX : x + (Self.arrowW + Self.badgeGap / 2) * s
            if recording {
                let spot = UIRect(x: x - 2 * s, y: card.y, width: end - (x - 2 * s), height: card.height)
                hits.append((spot, "fold", { EdgeStrip.toggleFold() }))
            }
            x += Self.arrowW * s
        }
        if let b = badge {
            x += (sp.canFold ? Self.badgeGap : 4) * s
            let bw = p.width(b, pixels: 10, semibold: true) + 12 * s
            let chip = UIRect(x: x, y: r.y + (r.height - 18 * s) / 2, width: bw, height: 18 * s)
            p.fill(chip, TerminalPalette.accent, TerminalPalette.isDark ? 0.2 : 0.14, radius: 9)
            p.label(b, UIRect(x: chip.x + 6 * s, y: chip.y, width: bw, height: chip.height), pixels: 10, semibold: true, color: TerminalPalette.accent)
        }
    }

    /// The lines under a row's name: its unseen news (your prompt, then how long it worked and the start of the reply).
    private func news(_ e: AgentsRunning.Entry) -> [(String, Float)] {
        var out: [(String, Float)] = []
        if let n = e.note {
            if let t = n.task {
                out.append(("✓ \(t) finished · ran \(NoticeRules.formatDuration(n.worked))", 0.8))
            } else {
                if let q = n.prompt, !q.isEmpty { out.append(("❯ " + q, 0.8)) }
                out.append(("Worked \(NoticeRules.formatDuration(n.worked))" + (n.reply.map { " · " + $0 } ?? ""), 0.55))
            }
        }
        // How long each has run, in whole minutes.
        for t in e.tasks {
            let s = max(0, Int(-t.started.timeIntervalSinceNow))
            let ran = s < 60 ? "under a minute" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h \(s % 3600 / 60)m"
            out.append(("▸ \(t.shown) · \(ran)", 0.55))
        }
        return out
    }

    private func height(_ e: AgentsRunning.Entry) -> Float {
        let n = news(e).count
        return Self.rowHeight + (n == 0 ? 0 : Float(n) * Self.lineH + 4)
    }

    /// A row being dragged to a new place: which, where it was grabbed, and where the pointer is.
    private struct Drag {
        let index: Int
        let grab: Float
        let start: (x: Float, y: Float)
        var y: Float
        var started = false
    }
    private var drag: Drag?
    private var rowRects: [UIRect] = []
    private var listTop: Float = 0

    /// The list's contents from `top`: its height.
    @discardableResult
    private func renderList(_ p: PanelPaint, width: Float, top: Float, x0: Float, measuring: Bool, clip: UIRect? = nil, recording: Bool = true) -> Float {
        let s = p.scale, fg = TerminalPalette.foreground
        let pad = 16 * s, w = width - pad * 2
        var y = top + 10 * s
        let list = entries.filter { $0.pane != nil }
        func hit(_ r: UIRect, _ id: String, _ run: (() -> Void)?) {
            guard !measuring, recording else { return }
            if let shown = clip.map({ r.intersection($0) }) ?? r { hits.append((shown, id, run)) }
        }
        var right = x0 + width - pad + 6 * s
        // ✕, and with an order of your own, a way back to the agents that need you first.
        let close = UIRect(x: right - 26 * s, y: y - 2 * s, width: 26 * s, height: 26 * s)
        if !measuring {
            if hover == "close" { p.fill(close, fg, 0.07, radius: PromptChangesPanel.radius) }
            p.icon(0xE711, close, pixels: 11, color: TerminalPalette.accent)
        }
        hit(close, "close") { [weak self] in self?.collapse() }
        right -= 28 * s
        if AgentsRunning.shared.hasOwnOrder {
            let tw = p.width("Reset order", pixels: 12, semibold: true) + 20 * s
            let r = UIRect(x: right - tw, y: y - 2 * s, width: tw, height: 26 * s)
            if !measuring {
                if hover == "reset" { p.fill(r, fg, 0.07, radius: PromptChangesPanel.radius) }
                p.label("Reset order", UIRect(x: r.x + 10 * s, y: r.y, width: tw, height: r.height), pixels: 12, semibold: true, color: TerminalPalette.accent)
            }
            hit(r, "reset") { AgentsRunning.shared.resetOrder() }
            right -= tw + 4 * s
        }
        if !measuring {
            p.label(AgentsRunning.label(AgentsRunning.shared.all), UIRect(x: x0 + pad, y: y, width: max(0, right - x0 - pad), height: 22 * s), pixels: 13.5, semibold: true)
        }
        y += 32 * s
        listTop = y
        let several = Set(list.map(\.window)).count > 1
        let heights = list.map { height($0) * s }
        if let d = drag, d.started, list.indices.contains(d.index), !measuring {
            let lifted = heights[d.index]
            let liftedTop = min(max(d.y - d.grab, listTop), listTop + heights.reduce(0, +) - lifted)
            let to = target(for: d, heights: heights)
            var others = Array(list.indices)
            others.remove(at: d.index)
            for (k, i) in others.enumerated() {
                if k == to { y += lifted }
                drawRow(p, list[i], i, at: y, x0: x0, width: w, pad: pad, several: several, lit: false, measuring: measuring, recording: false)
                y += heights[i]
            }
            if to >= others.count { y += lifted }
            for (grow, alpha) in [(Float(10), Float(0.08)), (5, 0.12), (2, 0.16)] {
                let g = grow * s
                sol_canvas_fill_rounded(p.canvas.raw, x0 + pad - 6 * s - g, liftedTop - g + 3 * s, w + 12 * s + g * 2, lifted - 4 * s + g * 2,
                                        PromptChangesPanel.radius * s + g, 0x000000, alpha)
            }
            drawRow(p, list[d.index], d.index, at: liftedTop, x0: x0, width: w, pad: pad, several: several, lit: true, measuring: measuring, recording: false, lifted: true)
            return y + 4 * s - top
        }
        for (i, e) in list.enumerated() {
            drawRow(p, e, i, at: y, x0: x0, width: w, pad: pad, several: several, lit: hover == "agent.\(i)" || keyed == i, measuring: measuring, recording: recording)
            if recording, !measuring, let pane = e.pane {
                let full = UIRect(x: x0 + pad - 6 * s, y: y, width: w + 12 * s, height: heights[i] - 4 * s)
                rowRects.append(full)
                hit(full, "agent.\(i)") { [weak self] in self?.go(to: pane) }
            }
            y += heights[i]
        }
        return y + 4 * s - top
    }

    private func target(for d: Drag, heights: [Float]) -> Int {
        let top = d.y - d.grab
        var gap = listTop, best = 0, bestDistance = abs(top - gap), k = 0
        for i in heights.indices where i != d.index {
            gap += heights[i]
            k += 1
            if abs(top - gap) < bestDistance { best = k; bestDistance = abs(top - gap) }
        }
        return best
    }

    private func drawRow(_ p: PanelPaint, _ e: AgentsRunning.Entry, _ i: Int, at y: Float, x0: Float, width w: Float, pad: Float, several: Bool,
                         lit: Bool, measuring: Bool, recording: Bool, lifted: Bool = false) {
        guard !measuring, let pane = e.pane else { return }
        let s = p.scale, fg = TerminalPalette.foreground, c = p.canvas.raw
        let lines = news(e)
        let extra = lines.isEmpty ? 0 : (Float(lines.count) * Self.lineH + 4) * s
        let full = UIRect(x: x0 + pad - 6 * s, y: y, width: w + 12 * s, height: (Self.rowHeight - 4) * s + extra)
        let r = UIRect(x: full.x, y: full.y, width: full.width, height: (Self.rowHeight - 4) * s)
        if lifted { p.fill(full, PromptChangesPanel.mix(TerminalPalette.background, TerminalPalette.surface, 0.5), 1, radius: PromptChangesPanel.radius) }
        if e.note != nil {
            p.fill(full, e.rgb, TerminalPalette.isDark ? 0.16 : 0.12, radius: PromptChangesPanel.radius)
        } else {
            p.fill(full, TerminalPalette.surface, 0.5, radius: PromptChangesPanel.radius)
        }
        if lit { p.fill(full, fg, 0.07, radius: PromptChangesPanel.radius) }
        // Its mark and its state's dot, as on its tab.
        let mark = 16 * s
        AgentMarks.draw(e.info.kind, on: p.canvas, in: UIRect(x: r.x + 10 * s, y: r.y + (r.height - mark) / 2, width: mark, height: mark), scale: s)
        e.drawDot(on: p.canvas, x: r.x + 10 * s + mark + 6 * s, y: r.y + r.height / 2, r: 3.5 * s)
        let nameX = r.x + 10 * s + mark + 16 * s
        // Stopped but not idle: what it left running (said already when it's what it waits on).
        let running = !e.tasks.isEmpty && e.hold == nil ? " · \(e.tasks.count) task\(e.tasks.count == 1 ? "" : "s") running" : ""
        let place = pane === self.pane ? " · here" : several ? " · window \(e.window)" : ""
        // The name keeps its room: a status too long for the row first leaves out how many tasks are running (each is listed
        // under it), then is cut short, down to two fifths of the row (a folded project's "Lead + 2 workers" beside its chip).
        let room = r.maxX - 12 * s - nameX, gap = 10 * s
        let chipRoom: Float = e.group.map { g in g.name.isEmpty ? 18 * s : min(p.width(g.name, pixels: 11, semibold: true) + 14 * s, 120 * s) + 8 * s } ?? 0
        let nameRoom = chipRoom + p.width(e.title, pixels: 12.5, semibold: true) + gap
        var status = e.label + running + place
        if nameRoom + p.width(status, pixels: 11.5, semibold: true) > room, !running.isEmpty { status = e.label + place }
        let statusW = p.width(status, pixels: 11.5, semibold: true)
        let sw = nameRoom + statusW > room ? min(statusW, max(room - nameRoom, room * 0.4)) : statusW
        let nameEnd = r.maxX - 12 * s - sw - gap
        var x = nameX
        // A tab in a group: the group's chip, in its color, as the tab bar draws it; then the tab's name.
        if let g = e.group, !g.name.isEmpty {
            let cw = min(p.width(g.name, pixels: 11, semibold: true) + 14 * s, max(40 * s, (nameEnd - x) * 0.45))
            let chip = UIRect(x: x, y: r.y + (r.height - 20 * s) / 2, width: cw, height: 20 * s)
            p.fill(chip, g.color, 0.88, radius: 6)
            p.label(g.name, UIRect(x: chip.x + 7 * s, y: chip.y, width: cw - 14 * s, height: chip.height), pixels: 11, semibold: true,
                    color: Self.luminance(g.color) > 0.6 ? 0x1A1A1A : 0xFFFFFF)
            x = chip.maxX + 8 * s
        } else if let g = e.group {
            sol_canvas_fill_ellipse(c, x + 5 * s, r.y + r.height / 2, 5 * s, 5 * s, g.color, 1)
            x += 18 * s
        }
        p.label(e.title, UIRect(x: x, y: r.y, width: max(0, nameEnd - x), height: r.height), pixels: 12.5, semibold: true)
        p.label(status, UIRect(x: r.maxX - 12 * s - sw, y: r.y, width: sw + 2 * s, height: r.height), pixels: 11.5, semibold: true,
                color: PromptChangesPanel.mix(e.rgb, fg, 0.25))
        var ly = r.maxY - 4 * s
        for (line, alpha) in lines {
            p.label(line, UIRect(x: nameX, y: ly, width: max(0, full.maxX - 12 * s - nameX), height: Self.lineH * s), pixels: 11.5, alpha: alpha)
            ly += Self.lineH * s
        }
    }

    private static func luminance(_ c: UInt32) -> Float {
        (0.2126 * Float((c >> 16) & 0xFF) + 0.7152 * Float((c >> 8) & 0xFF) + 0.0722 * Float(c & 0xFF)) / 255
    }

    /// What the pointer's on does, as the Mac's tooltips say it.
    private func tip(_ id: String) -> String? {
        if id == "agents" {
            return AgentsRunning.shared.announcing != nil ? "Go to this agent's tab" : "Tabs running agents, in every window: click to see them and go to one"
        }
        if id == "fold" { return EdgeStrip.allOpen ? "Fold each project into one" : "Show each project's Lead and workers" }
        if id == "close" { return "Close (Esc)" }
        if id == "reset" { return "Back to the agents that need you first" }
        if id.hasPrefix("agent.") { return "Go to this tab (drag to reorder)" }
        return nil
    }

    private func drawHoverTip(_ p: PanelPaint, within bounds: UIRect) {
        guard drag?.started != true, let hover, let text = tip(hover), let r = hits.last(where: { $0.id == hover })?.rect else { return }
        PromptChangesPanel.drawTip(p, text, under: r, within: bounds)
    }

    // MARK: Mouse and keys

    func contains(x: Float, y: Float) -> Bool { (pillRect?.contains(x, y) ?? false) || (panelRect?.contains(x, y) ?? false) }

    func wantsHand(x: Float, y: Float) -> Bool? {
        guard contains(x: x, y: y) else { return nil }
        return hits.last { $0.rect.contains(x, y) && $0.run != nil } != nil
    }

    /// True when the pill or list took it; a press outside the open list folds it (and goes on).
    func mouse(_ message: UINT, x: Float, y: Float) -> Bool {
        let inside = contains(x: x, y: y)
        let over = inside && drag?.started != true ? hits.last(where: { $0.rect.contains(x, y) })?.id : nil
        if over != hover { hover = over; invalidate() }
        switch message {
        case Win.WM_LBUTTONDOWN, Win.WM_LBUTTONDBLCLK:
            guard inside else {
                if expanded { collapse() }
                return false
            }
            if expanded, let i = rowRects.firstIndex(where: { $0.contains(x, y) }), hits.last(where: { $0.rect.contains(x, y) })?.id.hasPrefix("agent.") == true {
                drag = Drag(index: i, grab: y - rowRects[i].y, start: (x, y), y: y)
                return true
            }
            if let h = hits.last(where: { $0.rect.contains(x, y) }), let run = h.run { run() }
            invalidate()
            return true
        case Win.WM_MOUSEMOVE:
            guard var d = drag else { return inside }
            if !d.started, hypot(x - d.start.x, y - d.start.y) < 4 { return true }
            d.started = true
            d.y = y
            drag = d
            invalidate()
            return true
        case Win.WM_LBUTTONUP:
            guard let d = drag else { return inside }
            drag = nil
            let list = entries.filter { $0.pane != nil }
            if !d.started {
                // A click, not a drag: go to that tab.
                if list.indices.contains(d.index), let pane = list[d.index].pane { go(to: pane) }
            } else if list.indices.contains(d.index), let pane = list[d.index].pane {
                AgentsRunning.shared.move(pane, to: target(for: Drag(index: d.index, grab: d.grab, start: d.start, y: y), heights: list.map { height($0) * lastScale }))
            }
            invalidate()
            return true
        default:
            return inside
        }
    }

    /// The scale last drawn at (for dropping a dragged row where it was shown).
    var lastScale: Float = 1

    func wheel(x: Float, y: Float, delta: Float) -> Bool {
        guard let panel = panelRect, panel.contains(x, y) else { return pillRect?.contains(x, y) ?? false }
        scrollY = min(max(0, scrollY - delta), scrollMaxY)
        invalidate()
        return true
    }

    /// Esc, ↑ ↓ and Enter while the list's open.
    func key(_ key: Int32) -> Bool {
        guard expanded else { return false }
        let list = entries.filter { $0.pane != nil }
        let n = list.count
        switch key {
        case Win.VK_ESCAPE:
            if drag != nil { drag = nil } else { collapse() }
        case 0x28: keyed = n == 0 ? nil : min(n - 1, (keyed ?? -1) + 1)
        case 0x26: keyed = n == 0 ? nil : max(0, (keyed ?? n) - 1)
        case Win.VK_RETURN:
            if let k = keyed, list.indices.contains(k), let pane = list[k].pane { go(to: pane) }
        default:
            return false
        }
        invalidate()
        return true
    }

    // MARK: For tests

    var testHits: [String] { hits.map(\.id) }
    func testRect(_ id: String) -> UIRect? { hits.last { $0.id == id }?.rect }
    /// How many dots the pill last drew, and where the line under this tab's agent's is (from its right edge).
    private(set) var spotsDrawn = 0
    var testLineAt: Float? { lineAt }
}
