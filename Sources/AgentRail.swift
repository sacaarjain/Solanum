import AppKit

// The agent rail: the file sidebar's Agents side (its switch is on the sidebar's title row). It follows the tab shown,
// as the file tree follows its terminal. Under the title, one monospaced line: the folder and its branch. A project's tab
// shows the project: its Lead (☆) and what it's doing or waiting on, each worker (✳) with what it has changed (or how
// long it's been going), what it's doing in the same words the chip's menu and the agents list use (AgentWords), and
// its branch or the files it keeps to; what each left running; and the project's other tabs. "+ New worker" and, once
// any worker is ready, "Review N ready" sit at the foot. Any other tab offers to start a project there, under its own
// agent if one runs in it; agents in other tabs are the pill's and the edge strip's to list. A click goes to that tab;
// a worker's right-click menu shows its changes or stops it.

extension Notification.Name {
    /// The agents running changed (AgentsRunning's refresh found something new).
    static let solanumAgentsChanged = Notification.Name("SolanumAgentsChanged")
}

/// What an agent is doing, in one vocabulary for the rail, the project chip's menu and the agents pill and its list:
/// "Working · Edit Foo.swift", "Asking · Run npm install?", "Ready to review · merges cleanly". The words are Core's
/// (AgentRailStatus); the facts (panes, workers, screens) are found here.
enum AgentWords {
    struct Said {
        let text: String
        let color: NSColor
        /// A worker done with work to review (commits, or changes in its files).
        let ready: Bool
    }

    /// The pane's agent, if one's running there.
    static func running(_ p: TerminalView?) -> AgentInfo? {
        guard let p, !p.exited, p.pty?.hasForegroundJob == true || p.devPretendingClaude else { return nil }
        return p.agent
    }

    static func color(_ t: AgentRailStatus.Tint) -> NSColor {
        switch t {
        case .dim: return Config.shared.theme.dimText
        case .status(let s): return s.color
        case .hold(let h): return h.color
        }
    }

    /// The question on `pane`'s screen (a permission, a choice), as its lines.
    static func question(on pane: TerminalView) -> [String]? {
        let t = pane.terminal
        return ChatLog.agentQuestion((0..<t.rows).map { t.screen[$0].text() }, kind: pane.agent?.kind)?.text
    }

    static func worker(_ w: WorkerInfo, _ pane: TerminalView) -> Said {
        let a = running(pane)
        var f = AgentRailStatus.Worker(exited: pane.exited, starting: pane.pendingCommand != nil || !pane.hasStarted, status: a?.status,
                                       activity: w.live.activity, hold: pane.hold, commits: w.live.commits,
                                       uncommitted: w.live.uncommitted, lastMerge: w.lastMerge)
        f.shared = w.worktree == nil
        f.changed = w.live.added + w.live.removed
        if a?.status == .waiting { f.question = question(on: pane) ?? w.askedAbout }
        let (text, tint) = AgentRailStatus.worker(f)
        return Said(text: text, color: color(tint), ready: AgentRailStatus.ready(f))
    }

    /// The workers of `lead`'s project that are stopped on a question, by name.
    static func asking(in tab: TabSession?) -> [String] {
        guard let tab, let g = tab.group, let c = tab.owner as? TabColumn else { return [] }
        return c.tabs(in: g).compactMap { t in
            guard let w = t.worker, running(t.focusedPane)?.status == .waiting else { return nil }
            return w.name
        }
    }

    static func lead(_ p: ProjectInfo, pane: TerminalView?) -> Said {
        let a = running(pane)
        var ready = 0
        if let tab = pane?.tab ?? p.lead, let g = tab.group, let c = tab.owner as? TabColumn {
            for t in c.tabs(in: g) { if let w = t.worker, worker(w, t.focusedPane).ready { ready += 1 } }
        }
        let (text, tint) = AgentRailStatus.lead(status: a?.status, asking: asking(in: pane?.tab ?? p.lead), hold: pane?.hold,
                                                pending: p.pending.count, activity: pane.flatMap { leadActivity[$0.paneID] },
                                                question: a?.status == .waiting ? pane.flatMap(question(on:)) : nil, ready: ready)
        return Said(text: text, color: color(tint), ready: false)
    }

    /// The agent in `pane`, whichever it is: a worker, a project's Lead, or one on its own. Nil when none runs there.
    static func said(for pane: TerminalView) -> Said? {
        guard let tab = pane.tab else { return nil }
        if let w = tab.worker { return worker(w, pane) }
        if let p = tab.group?.project, p.leadPane == pane.paneID { return lead(p, pane: pane) }
        guard let a = running(pane) else { return nil }
        if let h = pane.hold { return Said(text: h.label, color: h.color, ready: false) }
        switch a.status {
        case .working: return Said(text: "Working", color: a.status.color, ready: false)
        case .waiting:
            let q = AgentRailStatus.asks(question(on: pane))
            return Said(text: q.map { "Asking · " + $0 } ?? "Asking you", color: a.status.color, ready: false)
        case .done: return Said(text: "Done", color: a.status.color, ready: false)
        case .failed: return Said(text: "Stopped with an error", color: a.status.color, ready: false)
        }
    }

    // MARK: Facts read off the main thread

    /// What each Lead is doing (its latest tool call), by its pane, for its "Working · …".
    private static var leadActivity: [String: String] = [:]
    private static var reading = Set<String>()
    /// The rails redraw when a fact read here changes.
    static let factsChanged = Notification.Name("SolanumRailFacts")

    /// Reads the Lead in `pane`'s latest tool call from its transcript, while it works.
    static func readActivity(of pane: TerminalView) {
        let key = pane.paneID
        guard running(pane)?.status == .working else {
            leadActivity[key] = nil
            return
        }
        guard !reading.contains(key), let id = Projects.session(of: pane) else { return }
        reading.insert(key)
        DispatchQueue.global(qos: .utility).async {
            var act: String?
            if let path = ClaudeSessions.transcript(id), let data = ClaudeTranscript.tail(of: path, bytes: 1 << 20) {
                act = ClaudeTranscript.activity(data).lastTool
            }
            DispatchQueue.main.async {
                reading.remove(key)
                guard leadActivity[key] != act else { return }
                leadActivity[key] = act
                NotificationCenter.default.post(name: factsChanged, object: nil)
            }
        }
    }

    /// The branch checked out in each folder, read every ten seconds or so while asked for.
    private static var branches: [String: (branch: String?, at: Date)] = [:]

    /// The branch checked out in `folder` (as last read: a fresh read is started when it's old).
    static func branch(of folder: String) -> String? {
        let had = branches[folder]
        if let had, Date().timeIntervalSince(had.at) < 10 { return had.branch }
        branches[folder] = (had?.branch, Date())
        DispatchQueue.global(qos: .utility).async {
            let out = Projects.sh("git symbolic-ref -q --short HEAD || git rev-parse -q --short HEAD", in: folder, timeout: 3).out
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let b = out.isEmpty || out.contains("\n") ? nil : out
            DispatchQueue.main.async {
                branches[folder] = (b, Date())
                if b != had?.branch { NotificationCenter.default.post(name: factsChanged, object: nil) }
            }
        }
        return had?.branch
    }
}

final class AgentRailView: PageCanvas {
    /// Git Changes for a folder (a worker's worktree).
    var onOpenGitChanges: ((String) -> Void)?
    var onNewProject: (() -> Void)?

    private static let nameFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let lineFont = NSFont.systemFont(ofSize: 12)
    private static let sectionFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private static let monoFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let subtitleFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    private static let chipFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
    private static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    private static let taskFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    private static let cardTitleFont = NSFont.systemFont(ofSize: 13.5, weight: .bold)
    private static let cardFont = NSFont.systemFont(ofSize: 12.5)
    private static let hintFont = NSFont.systemFont(ofSize: 11.5)

    /// Rows: their rounded fill from `rowX`, their marks from `innerX`; a row's dot, name and state after its mark.
    private static let rowX: CGFloat = 6, innerX: CGFloat = 16
    private static let dotX: CGFloat = innerX + 13 + 7, nameX: CGFloat = dotX + 7 + 7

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
        // "+ New worker", wherever it's pressed, opens the New worker sheet (ProjectSheets).
        ProjectSheets.observe()
        for name in [Notification.Name.solanumProjectsChanged, .solanumAgentsChanged, AgentWords.factsChanged] {
            NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
        }
        // A worktree removed (by the Clean up sheet, or on Git Changes): the old worktrees line looks again.
        NotificationCenter.default.addObserver(forName: .solanumGitStatusChanged, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.worktreesRead?.at = .distantPast
            if !self.isHiddenOrHasHiddenAncestor { self.resize() }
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
        // How long workers have been going moves on (by the second in their first minute); so do the commands in tabs
        // agents opened, and what the Lead is doing.
        var ticks = 0
        minuteTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            ticks += 1
            guard let self, !self.isHiddenOrHasHiddenAncestor else { return }
            if let p = self.project, let lp = Projects.allPanes.first(where: { $0.paneID == p.info.leadPane }) { AgentWords.readActivity(of: lp) }
            if ticks % 6 == 0 || self.showsOpened || self.youngWorkers { self.needsDisplay = true }
        }
    }

    override func tip(for id: String) -> String? {
        // A lit tab's whole note, and who asked.
        let litTab: TabSession?
        switch targets[id] {
        case .worker(let p, _)?: litTab = p.tab
        case .opened(let t)?: litTab = t
        default: litTab = nil
        }
        if let a = litTab?.attention { return "\(a.byName) asks you to look: \(a.note)" }
        if id.hasPrefix("worker.") { return "Go to this worker's tab (right-click for its changes)" }
        if id.hasPrefix("lead.") || id.hasPrefix("agent.") || id.hasPrefix("tab.") || id.hasPrefix("opener.") { return "Go to this tab" }
        if id.hasPrefix("opened.") { return "Go to this tab, which its agent opened (right-click to close it)" }
        if id == "new" { return "Start Claude Code here as a project's Lead, able to start workers" }
        if id == "addWorker" { return "Start a worker of your own in this project" }
        if id == "review" { return "Look over what the workers that are done changed" }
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

    /// Some worker started under a minute ago (its time is said in seconds, so it's redrawn every few).
    private var youngWorkers: Bool {
        targets.values.contains { if case .worker(_, let w) = $0 { return Date().timeIntervalSince(w.started) < 60 } else { return false } }
    }

    /// A path cut to fit `width` from the front, keeping its last folders: "…/Projects/Solanum".
    private static func fit(_ path: String, _ width: CGFloat, _ font: NSFont) -> String {
        guard PageCanvas.textWidth(path, font) > width else { return path }
        var parts = path.split(separator: "/").map(String.init)
        while parts.count > 1 {
            parts.removeFirst()
            let s = "…/" + parts.joined(separator: "/")
            if PageCanvas.textWidth(s, font) <= width { return s }
        }
        return "…/" + (parts.last ?? path)
    }

    private func tasks(of pane: TerminalView) -> [AgentTask] {
        AgentsRunning.shared.tasks(of: pane)
    }

    /// A row's state, a little lighter than the dim headings.
    private var statusColor: NSColor { th.foreground.withAlphaComponent(th.isDark ? 0.72 : 0.68) }

    // MARK: Drawing

    override func render() -> CGFloat {
        targets = [:]
        let w = bounds.width
        var y: CGFloat = 0
        let tab = activeTab
        // One line under the title: where it is, and its branch.
        let folder = project?.info.folder ?? tab?.focusedPane.currentDirectory
        if let folder, tab?.focusedPane.remote == nil {
            y = subtitle(folder: folder, branchFolder: project.flatMap { p in Projects.allPanes.first { $0.paneID == p.info.leadPane }?.currentDirectory } ?? folder, y: y, width: w)
        }
        if let p = project {
            // Its buttons stay at the foot of what shows, the rows going under them as they scroll: kept clear of them.
            if !measuring {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: NSRect(x: 0, y: 0, width: w, height: footerY - 8)).addClip()
                clippedRows = true
            }
            defer { if clippedRows { NSGraphicsContext.restoreGraphicsState(); clippedRows = false } }
            return project(p, y: y, width: w)
        }

        // Not a project's tab: its own agent, if one's running, and the offer to make it a project.
        // Opened by an agent: that agent first, with the tabs it opened (this one lit).
        if let tab, let by = Projects.opener(of: tab), let byTab = by.tab, byTab !== tab {
            y = section("OPENED BY", y: y)
            let id = "opener.\(by.paneID)"
            targets[id] = .pane(by)
            let said = AgentWords.said(for: by)
            y = row(id: id, name: byTab.title, right: nil, status: said?.text ?? "Its agent isn't running", dot: said?.color ?? th.dimText,
                    mark: AgentWords.running(by).map { .agent($0.kind) }, tasks: tasks(of: by), y: y, width: w)
            y = openedRows(by, y: y, width: w) + 6
            // Not a place to start a project from: that's its agent's tab.
            if !tab.panes.contains(where: { AgentWords.running($0) != nil }) { return y + 8 }
        }
        let here = (tab?.panes ?? []).filter { AgentWords.running($0) != nil }
        // Its own agent, when one runs here; agents in other tabs are the pill's and the edge strip's to list.
        if let tab, !here.isEmpty {
            y = section("THIS TAB", y: y)
            for pane in here {
                guard let a = AgentWords.running(pane), let said = AgentWords.said(for: pane) else { continue }
                let id = "agent.\(pane.paneID)"
                targets[id] = .pane(pane)
                y = row(id: id, name: tab.title, right: nil, status: said.text, dot: said.color, mark: .agent(a.kind),
                        tasks: tasks(of: pane), y: y, width: w, current: true)
                y = openedRows(pane, y: y, width: w)
            }
        }
        // Straight under the folder line when its agent isn't above it, with a little more room.
        if tab?.focusedPane.remote == nil, tab?.worker == nil { y = startCard(claudeHere: !here.isEmpty, y: y + (here.isEmpty ? 10 : 2), width: w) }
        if let folder, tab?.focusedPane.remote == nil { y = oldWorktreesLine(folder: folder, y: y + 4, width: w) }
        // Tabs opened from here by an agent that's since ended.
        let orphans = (tab?.panes ?? []).filter { AgentWords.running($0) == nil }.flatMap { Projects.opened(by: $0) }
        if !orphans.isEmpty {
            y = section("TABS OPENED FROM HERE", y: y)
            for t in orphans { y = openedRow(t, y: y, width: w, indent: 0) }
        }
        return y + 8
    }

    /// "~/Projects/Solanum · main": the folder (cut from the front to fit) and the branch checked out there.
    private func subtitle(folder: String, branchFolder: String, y: CGFloat, width w: CGFloat) -> CGFloat {
        let branch = AgentWords.branch(of: branchFolder).map { " · " + $0 } ?? ""
        let room = w - 24 - PageCanvas.textWidth(branch, Self.subtitleFont)
        let path = Self.fit(FilePaths.abbreviate(folder, home: NSHomeDirectory()), max(40, room), Self.subtitleFont)
        text(path + branch, Self.subtitleFont, th.dimText, x: 12, y: y + 2, width: w - 24)
        return y + 20
    }

    /// A heading: small capitals, tracked out, with room above it.
    private func section(_ title: String, y: CGFloat) -> CGFloat {
        let r = NSRect(x: Self.innerX, y: y + 12, width: bounds.width - Self.innerX * 2, height: 15)
        if visible(r) {
            let attrs: [NSAttributedString.Key: Any] = [.font: Self.sectionFont, .foregroundColor: th.dimText, .kern: 11 * 0.07,
                                                        .paragraphStyle: PageCanvas.para()]
            (title as NSString).draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
        }
        return y + 32
    }

    /// The offer on a tab that isn't a project's: a tinted card with what a project is, its button, and a word on
    /// running Claude yourself.
    // MARK: Old worktrees

    /// The repository's worktrees no one's in: no worker has it, no tab's shell is in it, and it isn't the main checkout
    /// (left by a project that ended, or made by hand). Read in the background, again after a minute or a git change.
    /// `main` is the repository's main checkout (the folder may be in another of its worktrees).
    private var worktreesRead: (folder: String, main: String, old: [GitWorktree], at: Date)?
    private var readingWorktrees = false
    /// What waits for the read going on.
    private var afterRead: [() -> Void] = []

    /// Reads them when the last read is a minute old (or another folder's), or now when `fresh`; `then` runs once
    /// they're read (by the read already going, if one is).
    private func readWorktrees(_ folder: String, fresh: Bool = false, then: (() -> Void)? = nil) {
        if readingWorktrees {
            if let then { afterRead.append(then) }
            return
        }
        if !fresh, let r = worktreesRead, r.folder == folder, Date().timeIntervalSince(r.at) < 60 { then?(); return }
        readingWorktrees = true
        let script = "git rev-parse --show-toplevel >/dev/null 2>&1 || exit 3\n\(GitWorktree.script)"
        GitRunner(dir: folder, remote: nil).run(script, timeout: 30) { [weak self] status, out, _ in
            guard let self else { return }
            self.readingWorktrees = false
            let waiting = self.afterRead + (then.map { [$0] } ?? [])
            self.afterRead = []
            defer { waiting.forEach { $0() } }
            guard status == 0 else {
                self.worktreesRead = (folder, "", [], Date())
                return
            }
            let all = GitWorktree.parse(out)
            let main = all.first(where: \.isMain)?.path ?? ""
            let paths = all.map(\.path)
            let workers = GitWho.workers()
            let held = Set(((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs).flatMap(\.panes)
                .compactMap { $0.currentDirectory.flatMap { GitWho.holder(of: $0, in: paths) } }.map(GitWho.key))
            // (Solanum's own updates are built in one: it isn't left over.)
            let own = GitWho.key(Updater.worktree)
            let old = all.filter { !$0.isMain && GitWho.key($0.path) != own && workers[GitWho.key($0.path)] == nil && !held.contains(GitWho.key($0.path)) }
            let changed = self.worktreesRead.map { $0.main != main || $0.old.map(\.path) != old.map(\.path) } ?? true
            self.worktreesRead = (folder, main, old, Date())
            if changed { self.resize() }
        }
    }

    /// "3 old worktrees · Clean up…": opens the Clean up sheet (ProjectSheets), which lists them with what removing each
    /// loses and removes the ones ticked. Nothing with none.
    private func oldWorktreesLine(folder: String, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        if !measuring { readWorktrees(folder) }
        guard let r = worktreesRead, r.folder == folder, !r.old.isEmpty, !r.main.isEmpty else { return y0 }
        let n = r.old.count
        let lead = "\(n) old worktree\(n == 1 ? "" : "s") · ", link = "Clean up…"
        let id = "oldWorktrees"
        let y = y0 + 8
        let lw = PageCanvas.textWidth(lead, Self.lineFont), kw = PageCanvas.textWidth(link, Self.lineFont)
        // In the middle, as the New worker button under it is.
        let x = max(Self.innerX, ((w - 20 - lw - kw) / 2).rounded())
        symbol("arrow.triangle.branch", NSRect(x: x, y: y, width: 13, height: 17), th.dimText, size: 10)
        text(lead, Self.lineFont, th.dimText, x: x + 20, y: y, width: lw + 1)
        let lr = NSRect(x: x + 20 + lw, y: y, width: kw + 2, height: 17)
        text(link, Self.lineFont, hover == id ? th.foreground : th.accent, x: lr.minX, y: lr.minY, width: lr.width)
        hit(NSRect(x: x, y: y - 2, width: 20 + lw + kw + 4, height: 21), id) { [weak self] in self?.cleanUpWorktrees(folder: folder) }
        return y + 24
    }

    /// The Clean up sheet, from a fresh look at the worktrees (the line's may be a minute old).
    func cleanUpWorktrees(folder: String) {
        readWorktrees(folder, fresh: true) { [weak self] in
            guard let self, let r = self.worktreesRead, r.folder == folder, !r.old.isEmpty, !r.main.isEmpty else { return }
            ProjectSheets.cleanUpWorktrees(r.old, main: r.main, in: self.window, ask: { [weak self] q in self?.askClaude(q) }) { [weak self] main in self?.onOpenGitChanges?(main) }
        }
    }

    /// To the Claude in this tab, else its project's Lead, else one started here.
    private func askClaude(_ question: String) {
        guard let tab = activeTab else { return NSSound.beep() }
        let runs = { (t: TabSession) in t.panes.contains { $0.pty?.foregroundAgent == .claude } }
        let lead = project.flatMap { p in Projects.allPanes.first { $0.paneID == p.info.leadPane }?.tab }
        let to = runs(tab) ? tab : lead.flatMap { runs($0) ? $0 : nil } ?? tab
        if to !== tab, let pane = to.panes.first(where: { $0.pty?.foregroundAgent == .claude }) { AgentsRunning.shared.go(to: pane) }
        ExtensionChat.ask(question, in: to)
    }

    /// Dev aid: the Clean up sheet for the active tab's folder, as its link opens it.
    func devCleanUp() {
        if let folder = project?.info.folder ?? activeTab?.focusedPane.currentDirectory { cleanUpWorktrees(folder: folder) }
    }

    private func startCard(claudeHere: Bool, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        let x: CGFloat = 10, inner = w - x * 2 - 28
        let title = claudeHere ? "Make this tab a project" : "Start a project here"
        let body = claudeHere
            ? "Claude here becomes the Lead. Tell it what you want; it splits the work into workers only when that's worth it."
            : "Runs Claude in this tab as the Lead. Tell it what you want; it splits the work into workers only when that's worth it."
        let hint = claudeHere
            ? "Or just ask Claude here to split the work: it starts its first worker, and this tab turns into a project."
            : "Or run claude yourself. Any Claude tab can turn into a project later, when it starts its first worker."
        // Measured first, for the card's height.
        var h: CGFloat = 14 + 18 + 10
        let bodyH = ceilHeight(body, Self.cardFont, inner), hintH = ceilHeight(hint, Self.hintFont, inner)
        h += bodyH + 10 + 30 + 10 + hintH + 14
        let card = NSRect(x: x, y: y0, width: w - x * 2, height: h)
        fill(card, th.accent.withAlphaComponent(th.isDark ? 0.12 : 0.08), radius: 10)
        stroke(card, th.accent.withAlphaComponent(th.isDark ? 0.30 : 0.35), radius: 10)
        var y = y0 + 14
        symbol("star", NSRect(x: card.minX + 14, y: y, width: 14, height: 18), th.accent, size: 12, weight: .semibold)
        text(title, Self.cardTitleFont, th.foreground, x: card.minX + 36, y: y, width: inner - 22)
        y += 18 + 10
        paragraph(body, Self.cardFont, th.foreground.withAlphaComponent(0.85), x: card.minX + 14, y: y, width: inner)
        y += bodyH + 10
        let b = NSRect(x: card.minX + 14, y: y, width: inner, height: 30)
        wideButton(claudeHere ? "Make It a Project" : "New Project", id: "new", b, primary: true) { [weak self] in self?.onNewProject?() }
        y += 30 + 10
        paragraph(hint, Self.hintFont, th.dimText, x: card.minX + 14, y: y, width: inner)
        return y0 + h + 4
    }

    private func ceilHeight(_ s: String, _ font: NSFont, _ width: CGFloat) -> CGFloat {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        p.lineSpacing = 2
        return ceil((s as NSString).boundingRect(with: NSSize(width: max(1, width), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin],
                                                 attributes: [.font: font, .paragraphStyle: p]).height)
    }

    /// A button filling `r`, its title centered: the accent's (primary) or a bordered one.
    private func wideButton(_ title: String, id: String, _ r: NSRect, primary: Bool, action: @escaping () -> Void) {
        let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let hot = hover == id, down = isPressed(id)
        let fg: NSColor
        if primary {
            fill(r, th.accent.withAlphaComponent(down ? 0.75 : hot ? 0.9 : 1), radius: 7)
            fg = th.accent.luminance > 0.55 ? NSColor.black.withAlphaComponent(0.85) : .white
        } else {
            fill(r, th.foreground.withAlphaComponent(down ? 0.16 : hot ? 0.12 : 0.08), radius: 7)
            stroke(r, th.foreground.withAlphaComponent(th.isDark ? 0.12 : 0.18), radius: 7)
            fg = th.foreground
        }
        text(title, font, fg, x: r.minX + 6, y: r.minY + (r.height - 16) / 2, width: r.width - 12, align: .center)
        hit(r, id, action)
    }

    private func project(_ p: Project, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        var y = y0
        let tabs = p.column.tabs(in: p.group)
        let workers = tabs.compactMap { t in t.worker.map { (t, $0) } }
        let leadPane = Projects.allPanes.first { $0.paneID == p.info.leadPane }
        y = section("LEAD", y: y)
        if let lp = leadPane {
            let id = "lead.\(lp.paneID)"
            targets[id] = .pane(lp)
            let said = AgentWords.lead(p.info, pane: lp)
            let branch = lp.currentDirectory.flatMap { AgentWords.branch(of: $0) }
            // Its branch as a chip under its state, as a worker's is: a long branch name beside "Lead" ran over it.
            y = row(id: id, name: "Lead", right: nil, context: context(of: lp, counter: nil), status: said.text, dot: said.color, mark: .lead,
                    branch: branch, tasks: tasks(of: lp), y: y, width: w, current: lp.tab === activeTab)
            for pane in lp.tab?.panes ?? [lp] { y = openedRows(pane, y: y, width: w) }
        }

        let leadBranch = leadPane?.currentDirectory.flatMap { AgentWords.branch(of: $0) }
        var ready: [(TerminalView, WorkerInfo)] = []
        if !workers.isEmpty {
            y = section("WORKERS", y: y)
            for (t, info) in workers {
                let pane = t.focusedPane
                let id = "worker.\(pane.paneID)"
                targets[id] = .worker(pane, info)
                let said = AgentWords.worker(info, pane)
                if said.ready { ready.append((pane, info)) }
                let right: [(String, NSColor)]
                if info.live.added + info.live.removed > 0 {
                    right = [("+\(info.live.added)", th.ansi[2]), (" −\(info.live.removed)", th.ansi[1])]
                } else {
                    right = [(AgentRailStatus.elapsed(info.started), th.dimText)]
                }
                // Its branch: its own worktree's, or, for one that joined from a folder of its own (no worktree Solanum
                // made), the branch checked out there when that isn't the Lead's; nil when it works in the Lead's folder.
                let ownBranch: String? = info.worktree == nil ? pane.currentDirectory.flatMap { AgentWords.branch(of: $0) }
                    .flatMap { b in b == leadBranch ? nil : b } : nil
                y = row(id: id, name: info.name, right: right, context: context(of: pane, counter: info.usage), status: said.text, dot: said.color,
                        mark: .agent(AgentWords.running(pane)?.kind ?? .claude),
                        worker: info, color: p.info.colors[info.name].map(WorkerTint.color), branch: ownBranch, tasks: tasks(of: pane), y: y, width: w,
                        current: t === activeTab, lit: t.attention, lineBelow: Self.openedExtent(t.panes))
                for p in t.panes { y = openedRows(p, y: y, width: w) }
            }
        } else {
            y += 6
            y += paragraph("Ask the Lead to split the work; workers show here.", Self.lineFont, th.dimText, x: Self.innerX, y: y,
                           width: w - Self.innerX * 2) + 4
        }

        // The project's other tabs: not ones listed under the agent that opened them.
        let listed = Set(([p.info.lead].compactMap { $0 } + workers.map(\.0)).flatMap(\.panes).map(\.paneID))
        let rest = tabs.filter { t in t !== p.info.lead && t.worker == nil && !(t.opener.map { listed.contains($0.pane) } ?? false) }
        if !rest.isEmpty {
            y = section("TABS", y: y)
            for t in rest {
                guard let i = p.column.tabs.firstIndex(of: t) else { continue }
                let id = "tab.\(ObjectIdentifier(t).hashValue).\(i)"
                targets[id] = .tab(t)
                let r = NSRect(x: Self.rowX, y: y, width: w - Self.rowX * 2, height: 30)
                markCurrent(r, current: t === activeTab, hovered: hover == id)
                symbol("terminal", NSRect(x: Self.innerX, y: y, width: 14, height: 30), th.dimText, size: 11)
                text(t.title, Self.nameFont, th.foreground, x: Self.innerX + 22, y: AtlassianHeader.textY(Self.nameFont, in: r), width: w - Self.innerX * 2 - 24)
                hit(r, id) { [weak self] in self?.go(id) }
                y += 32
            }
        }
        y = oldWorktreesLine(folder: p.info.folder, y: y, width: w)
        return footer(p, ready: ready, y: y, width: w)
    }

    /// The rows are being drawn clipped clear of the buttons at the foot.
    private var clippedRows = false
    private static let footerHeight: CGFloat = 30

    /// Where the buttons at the foot go: the bottom of what shows, but not past the rail's own (a swipe beyond the end
    /// bounces the view, and the buttons following it there left a copy behind).
    private var footerY: CGFloat {
        let clip = enclosingScrollView?.contentView.bounds
        let visibleBottom = clip.map { min($0.maxY, max(bounds.height, $0.height)) } ?? bounds.height
        return visibleBottom - Self.footerHeight - 10
    }

    /// At the foot of what shows, however many rows there are (they scroll under it, and end clear of it): "+ New worker",
    /// and "Review N ready" once any worker is.
    private func footer(_ p: Project, ready: [(TerminalView, WorkerInfo)], y y0: CGFloat, width w: CGFloat) -> CGFloat {
        let h = Self.footerHeight, x: CGFloat = 10
        let y = footerY
        if clippedRows { NSGraphicsContext.restoreGraphicsState(); clippedRows = false }
        let lead = p.info.leadPane
        let addWorker = {
            guard let pane = Projects.allPanes.first(where: { $0.paneID == lead }) else { return }
            NotificationCenter.default.post(name: Notification.Name("solanumAddWorker"), object: pane)
        }
        if ready.isEmpty {
            wideButton("+ New worker", id: "addWorker", NSRect(x: x, y: y, width: w - x * 2, height: h), primary: false, action: addWorker)
        } else {
            let half = (w - x * 2 - 8) / 2
            wideButton("+ New worker", id: "addWorker", NSRect(x: x, y: y, width: half, height: h), primary: false, action: addWorker)
            let first = ready[0]
            wideButton("Review \(ready.count) ready", id: "review", NSRect(x: x + half + 8, y: y, width: half, height: h), primary: true) { [weak self] in
                guard let pane = Projects.allPanes.first(where: { $0.paneID == lead }) else { return }
                // Mission Control's review, where it's there to take it (it says so); else the first ready worker's changes.
                let asked = NSMutableDictionary()
                NotificationCenter.default.post(name: Notification.Name("solanumReviewProject"), object: pane, userInfo: ["handled": asked])
                if asked["handled"] as? Bool == true { return }
                if let wt = first.1.worktree { self?.onOpenGitChanges?(wt.folder) } else { AgentsRunning.shared.go(to: first.0) }
            }
        }
        // (Room under the rows for the buttons, so the last of them scrolls clear.)
        return y0 + 16 + h + 10
    }

    /// Some tabs agents opened are listed (their commands' states move on, so it's redrawn every few seconds).
    private var showsOpened: Bool { targets.values.contains { if case .opened = $0 { return true } else { return false } } }

    /// How far `openedRows` takes the tabs these panes' agents opened (nothing when none).
    private static func openedExtent(_ panes: [TerminalView]) -> CGFloat {
        panes.reduce(0) { sum, p in
            let list = Projects.opened(by: p)
            return list.isEmpty ? sum : sum + 2 + list.reduce(0) { $0 + openedHeight($1) } + 4
        }
    }

    /// The tabs `pane`'s agent opened, under its row. The y after them.
    private func openedRows(_ pane: TerminalView, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        var y = y0 + 2
        let list = Projects.opened(by: pane)
        guard !list.isEmpty else { return y0 }
        // A line down from under the agent's dot, curving into each tab it opened: one stroke, rounded.
        // Into each row's name line: a lit one (highlight_tab) is taller, its note under its name.
        let x = Self.dotX + 3.5, r: CGFloat = 6
        let tops = list.indices.map { i in y + list[..<i].reduce(0) { $0 + Self.openedHeight($1) } }
        if !measuring {
            let path = NSBezierPath()
            let lastMid = tops[tops.count - 1] + 13
            path.move(to: NSPoint(x: x, y: lastDot + 12))
            path.line(to: NSPoint(x: x, y: lastMid - r))
            for i in list.indices {
                let mid = tops[i] + 13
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
        for t in list { y = openedRow(t, y: y, width: w, indent: Self.dotX + 8 - Self.rowX) }
        return y + 4
    }

    /// How long, briefly: 12s, 4m, 1h 5m.
    private static func short(_ d: TimeInterval) -> String {
        let s = max(0, Int(d))
        return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h \(s % 3600 / 60)m"
    }

    /// How far an opened tab's row takes (with the gap after it): taller when it's lit, for its note.
    private static func openedHeight(_ t: TabSession) -> CGFloat { t.attention == nil ? 26 : 42 }

    /// A row an agent asked the user to look at (highlight_tab): lit in the accent.
    private func markLit(_ r: NSRect) {
        fill(r, th.accent.withAlphaComponent(th.isDark ? 0.16 : 0.10), radius: 8)
        stroke(r, th.accent.withAlphaComponent(0.65), radius: 8)
    }

    /// A lit row's note, in the accent, on one line (the whole of it on hover).
    private func litNote(_ a: TabAttention, x: CGFloat, y: CGFloat, width: CGFloat) {
        text(a.note, Self.lineFont, th.isDark ? th.accent.mix(.white, 0.25) : th.accent.mix(.black, 0.15), x: x, y: y, width: width)
    }

    /// A tab an agent opened: its name, and on the right a dot in its state's color with what's running there (and for
    /// how long) or how it ended; lit, with its note under its name, while it asks the user to look (highlight_tab).
    private func openedRow(_ t: TabSession, y: CGFloat, width w: CGFloat, indent: CGFloat) -> CGFloat {
        let id = "opened.\(ObjectIdentifier(t).hashValue)"
        targets[id] = .opened(t)
        let r = NSRect(x: Self.rowX + indent, y: y, width: w - Self.rowX * 2 - indent, height: Self.openedHeight(t) - 2)
        markCurrent(r, current: t === activeTab, hovered: hover == id)
        if t.attention != nil, !measuring { markLit(r) }
        // A coding agent running in it (an Antigravity or Codex it started): shown as one, its mark and what it's doing.
        if let a = t.agent {
            let said: String
            switch a.status {
            case .working: said = "working"
            case .waiting: said = "asks"
            case .done: said = "done"
            case .failed: said = "failed"
            }
            let sw = min(PageCanvas.textWidth(said, Self.countFont) + 1, (r.width - 40) / 2)
            let sx = r.maxX - 8 - sw
            if !measuring { _ = a.draw(at: r.minX + 5, midY: y + 12) }
            let nameX = r.minX + 5 + AgentInfo.markSide + 3 + 6 + 6
            text(t.title, Self.lineFont, th.foreground, x: nameX, y: y + 4.5, width: sx - 8 - nameX)
            text(said, Self.countFont, a.status == .waiting ? a.status.color : th.dimText, x: sx, y: y + 5, width: sw)
            if let lit = t.attention { litNote(lit, x: nameX, y: y + 21, width: r.maxX - 8 - nameX) }
            hit(r, id) { [weak self] in self?.go(id) }
            return y + Self.openedHeight(t)
        }
        let (stateText, state) = t.openedState()
        var isPage = false
        if !t.showsTerminal, case .extensionPage? = t.editor?.mode { isPage = true }
        let dot: NSColor, said: String
        let running = t.focusedPane.terminal.currentBlock.flatMap { $0.state == .running ? $0.duration : nil }
        switch state {
        case .running: dot = AgentStatus.working.color; said = running.map { "running " + Self.short($0) } ?? "running"
        case .starting: dot = AgentStatus.working.color; said = "starting"
        case .ok: dot = th.ansi[2]; said = "done"
        case .failed:
            dot = th.ansi[1]
            said = "exit \(t.focusedPane.terminal.blocks.last { $0.state == .finished && !$0.command.isEmpty && !$0.restored }?.exitCode ?? 1)"
        case .idle:
            dot = th.dimText.withAlphaComponent(0.6)
            // A file shown alone (open_file) says what it is; a web page (open_page), "page".
            said = isPage ? "page" : stateText == "file" || stateText == "preview" ? stateText : "idle"
        case .ended: dot = th.dimText.withAlphaComponent(0.6); said = "ended"
        }
        let sw = min(PageCanvas.textWidth(said, Self.countFont) + 1, (r.width - 40) / 2)
        let sx = r.maxX - 8 - sw
        symbol(isPage ? "globe" : stateText == "file" || stateText == "preview" ? "doc" : "terminal", NSRect(x: r.minX + 5, y: y, width: 14, height: 24), th.dimText, size: 10)
        text(t.title, Self.lineFont, th.foreground, x: r.minX + 24, y: y + 4.5, width: sx - 14 - (r.minX + 24))
        fill(NSRect(x: sx - 11, y: y + 9, width: 6, height: 6), dot, radius: 3)
        text(said, Self.countFont, state == .failed ? th.ansi[1] : th.dimText, x: sx, y: y + 5, width: sw)
        if let lit = t.attention { litNote(lit, x: r.minX + 24, y: y + 21, width: r.maxX - 8 - (r.minX + 24)) }
        hit(r, id) { [weak self] in self?.go(id) }
        return y + Self.openedHeight(t)
    }

    /// The tab the window shows: its row lit.
    private func markCurrent(_ r: NSRect, current: Bool, hovered: Bool) {
        if current {
            fill(r, th.foreground.withAlphaComponent(th.isDark ? 0.10 : 0.07), radius: 8)
        } else if hovered {
            fill(r, th.foreground.withAlphaComponent(th.isDark ? 0.05 : 0.04), radius: 8)
        }
    }

    /// What comes before a row's dot: the Lead's star, or its agent's mark (Claude's ✳).
    private enum Mark {
        case lead
        case agent(AgentKind)
    }

    /// The yellow of a worktree's branch chip, and the blue of a shared folder's, as text on their tint.
    private var branchTint: NSColor { NSColor(srgbRed: 232 / 255, green: 185 / 255, blue: 60 / 255, alpha: 1) }
    private var sharedTint: NSColor { NSColor(srgbRed: 120 / 255, green: 170 / 255, blue: 1, alpha: 1) }
    private func chipText(_ tint: NSColor) -> NSColor { th.isDark ? tint.mix(.white, 0.45) : tint.mix(.black, 0.5) }

    /// Spot for each worker's tokens ("4k tok"), once they're known.
    /// What it has written so far ("52k"), from its transcript (the engine's usage), beside its chip.
    private func tokens(of w: WorkerInfo) -> String? { Projects.usage(of: w).map { ProjectReports.tokens($0.output) } }

    /// A row: its mark, dot and name, what's on the right (lines changed, or how long), its state under
    /// the name, a worker's branch or files, then what it left running. The y after it.
    /// How full an agent's context is: the percent its Claude Code status line shows (read off its screen, as the chat
    /// bar reads it), else the tokens its last turn read, from its transcript (`counter`, a worker's). Yellow from 60%,
    /// red from 80%: it'll compact soon.
    private func context(of pane: TerminalView, counter: ProjectUsage.Counter?) -> (String, NSColor)? {
        let t = pane.terminal
        if t.rows > 0 {
            let rows = (max(0, t.cursorY - 3)..<min(t.rows, t.cursorY + 8)).map { t.screen[$0].text() }
            let below = (min(t.rows, t.cursorY + 1)..<min(t.rows, t.cursorY + 8)).map { t.screen[$0].text() }
            if let pct = ChatLog.usage(rows)?.context ?? ChatLog.statusContext(below) {
                return ("\(pct)% ctx", pct >= 80 ? th.ansi[1] : pct >= 60 ? th.yellow : th.dimText)
            }
        }
        if let n = counter?.context, n > 0 { return (ProjectReports.tokens(n) + " ctx", th.dimText) }
        return nil
    }

    private func row(id: String, name: String, right: [(String, NSColor)]?, context: (String, NSColor)? = nil, status: String, dot: NSColor,
                     mark: Mark?, worker: WorkerInfo? = nil, color: NSColor? = nil, branch: String? = nil, tasks: [AgentTask],
                     y y0: CGFloat, width w: CGFloat, current: Bool = false, lit: TabAttention? = nil, lineBelow: CGFloat = 0) -> CGFloat {
        // The same one started several times is one line ("4× …"), long paths cut to their last part (TaskLines).
        let lines = TaskLines.group(tasks.map { ($0.shown, $0.started) }).map { $0.shown() }
        let chipH: CGFloat = worker == nil && branch == nil ? 0 : 22
        // Lit (its tab asks the user to look, highlight_tab): the note under its name.
        let noteH: CGFloat = lit == nil ? 0 : 17
        let h: CGFloat = 50 + noteH + chipH + CGFloat(lines.count) * 17
        let r = NSRect(x: Self.rowX, y: y0, width: w - Self.rowX * 2, height: h)
        markCurrent(r, current: current, hovered: hover == id)
        if lit != nil, !measuring { markLit(r) }
        let nameY = y0 + 8, mid = y0 + 16
        // A worker's own color: a line at the row's left, and its name (the dot stays its state's).
        // `lineBelow`: the tabs it opened, listed under it, which the line runs down beside to the last of.
        if let color { fill(NSRect(x: r.minX + 3, y: r.minY + 8, width: WorkerTint.lineWidth, height: h - 16 + lineBelow), color, radius: WorkerTint.lineWidth / 2) }
        // The mark, then the state's dot (a ring while it waits on something, as on its tab).
        if !measuring {
            switch mark {
            case .lead?: symbol("star", NSRect(x: Self.innerX, y: mid - 7, width: 13, height: 14), th.isDark ? th.accent.mix(.white, 0.35) : th.accent, size: 11, weight: .semibold)
            case .agent(let k)?: k.drawMark(in: NSRect(x: Self.innerX, y: mid - 6.5, width: 13, height: 13))
            case nil: break
            }
        }
        let dotRect = NSRect(x: Self.dotX, y: mid - 3.5, width: 7, height: 7)
        fill(dotRect, dot, radius: 3.5)
        // Stopped with something it left running (a server, a watcher): the right half in the working color, as its dot
        // in the pill and on the edge strip.
        if !tasks.isEmpty, dot != AgentStatus.working.color, !measuring, let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.clip(to: NSRect(x: dotRect.midX, y: dotRect.minY, width: dotRect.width / 2, height: dotRect.height))
            fill(dotRect, AgentStatus.working.color, radius: 3.5)
            ctx.restoreGState()
        }
        lastDot = mid - 3.5
        var rightW: CGFloat = 0
        // The right column is for short things (+42 −7, 38s): one that would take more than ~40% of the row is left out
        // rather than run over the name.
        // Its context after the rest ("48m · 34% ctx"), left out first when there isn't room.
        let fits: ([(String, NSColor)]) -> Bool = { $0.reduce(0) { $0 + PageCanvas.textWidth($1.0, Self.monoFont) } <= (w - Self.innerX - Self.nameX) * 0.4 }
        let withContext = context.map { (right.map { $0 + [(" · ", th.dimText.withAlphaComponent(0.6))] } ?? []) + [$0] }
        let right = withContext.flatMap { fits($0) ? $0 : nil } ?? right
        // No room for it there (lines changed take it): on the branch's line instead, before the tokens.
        let contextBelow = withContext.map { !fits($0) } ?? false ? context : nil
        if let right, fits(right) {
            rightW = right.reduce(0) { $0 + PageCanvas.textWidth($1.0, Self.monoFont) }
            var x = w - Self.innerX - rightW
            for (s, c) in right {
                text(s, Self.monoFont, c, x: x, y: nameY + 1.5, width: PageCanvas.textWidth(s, Self.monoFont) + 1)
                x += PageCanvas.textWidth(s, Self.monoFont)
            }
            rightW += 8
        }
        text(name, Self.nameFont, color.map { WorkerTint.text($0, th) } ?? th.foreground, x: Self.nameX, y: nameY, width: w - Self.innerX - Self.nameX - rightW)
        if let lit { litNote(lit, x: Self.nameX, y: nameY + 19, width: w - Self.innerX - Self.nameX) }
        text(status, Self.lineFont, statusColor, x: Self.nameX, y: nameY + 19 + noteH, width: w - Self.innerX - Self.nameX)
        var ty = nameY + 38 + noteH
        if worker != nil || branch != nil {
            // Its branch (yellow): its own worktree's, or the one it's on in a folder of its own, or the Lead's. Else it works
            // in the Lead's folder (blue), on the files it keeps to.
            let label: String, tint: NSColor, sym: String
            if let wt = worker?.worktree {
                (label, tint, sym) = (wt.branch, branchTint, "arrow.triangle.branch")
            } else if let branch {
                (label, tint, sym) = (branch, branchTint, "arrow.triangle.branch")
            } else {
                let files = worker?.claims.joined(separator: ", ") ?? ""
                (label, tint, sym) = ("Lead's folder" + (files.isEmpty ? "" : " · " + files), sharedTint, "rectangle.split.2x1")
            }
            let tok = worker.flatMap { tokens(of: $0) }
            let below = contextBelow.map { $0.0 + (tok == nil ? "" : " · ") }
            let tokW = (tok.map { PageCanvas.textWidth($0, Self.monoFont) + 8 } ?? 0) + (below.map { PageCanvas.textWidth($0, Self.monoFont) + (tok == nil ? 8 : 0) } ?? 0)
            let room = w - Self.innerX - Self.nameX - tokW
            let cw = min(room, PageCanvas.textWidth(label, Self.chipFont) + 14 + 18)
            let chip = NSRect(x: Self.nameX, y: ty, width: max(0, cw), height: 17)
            fill(chip, tint.withAlphaComponent(th.isDark ? 0.16 : 0.18), radius: 5)
            symbol(sym, NSRect(x: chip.minX + 6, y: chip.minY, width: 12, height: 17), th.isDark ? tint : tint.mix(.black, 0.35), size: 9.5, weight: .semibold)
            text(label, Self.chipFont, chipText(tint), x: chip.minX + 22, y: chip.minY + 1.5, width: chip.width - 28)
            var tx = w - Self.innerX - tokW + 8
            if let below, let c = contextBelow {
                let parts = below.components(separatedBy: " · ")
                text(parts[0], Self.monoFont, c.1, x: tx, y: chip.minY + 1.5, width: tokW)
                tx += PageCanvas.textWidth(parts[0], Self.monoFont)
                if parts.count > 1 {
                    text(" · ", Self.monoFont, th.dimText.withAlphaComponent(0.6), x: tx, y: chip.minY + 1.5, width: 30)
                    tx += PageCanvas.textWidth(" · ", Self.monoFont)
                }
            }
            if let tok { text(tok, Self.monoFont, th.dimText, x: tx, y: chip.minY + 1.5, width: tokW) }
            ty += chipH
        }
        for l in lines {
            text(l, Self.taskFont, th.dimText, x: Self.nameX, y: ty, width: w - Self.innerX - Self.nameX)
            ty += 17
        }
        hit(r, id) { [weak self] in self?.go(id) }
        return y0 + h + 2
    }

    // MARK: Clicks

    /// A file or page an agent opened (shown without its terminal): what clicking it does is the user's to choose.
    private func isFile(_ t: TabSession) -> Bool { !t.showsTerminal && t.editor != nil }

    private func showInSplit(_ id: String) {
        guard case .opened(let t)? = targets[id], let wc = window?.windowController as? TerminalWindowController else { return }
        wc.showInSplit(t)
    }

    private func go(_ id: String, full: Bool = false) {
        if case .opened(let t)? = targets[id], isFile(t), let wc = window?.windowController as? TerminalWindowController {
            return Config.shared.agentFilesInSplit && !full ? wc.showInSplit(t) : wc.showFull(t)
        }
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
        guard let h = hits.last(where: { $0.rect.contains(p) }), let menu = menu(for: h.id) else { return super.rightMouseDown(with: e) }
        NSMenu.popUpContextMenu(menu, with: e, for: self)
    }

    /// Dev aid (rail-*): its rows' ids and titles; a click on one; its right-click menu's items, one of them picked.
    var devRows: [String] { hits.compactMap { h in targets[h.id].map { t in
        switch t {
        case .opened(let tab): return "\(h.id)=opened:\(tab.title)"
        case .tab(let tab): return "\(h.id)=tab:\(tab.title)"
        case .pane, .worker: return "\(h.id)=agent"
        }
    } } }
    /// A row by its id, or by the title of the tab it is.
    private func devID(_ s: String) -> String {
        hits.first { h in if case .opened(let t)? = targets[h.id] { return t.title == s } else { return false } }?.id ?? s
    }
    func devClick(_ id: String) { go(devID(id)) }
    func devMenu(_ id: String, pick: String?) -> [String] {
        guard let m = menu(for: devID(id)) else { return [] }
        if let pick, let i = m.items.firstIndex(where: { $0.title == pick }) { m.performActionForItem(at: i) }
        return m.items.map { $0.isSeparatorItem ? "---" : $0.title }
    }

    private func menu(for id: String) -> NSMenu? {
        guard let target = targets[id] else { return nil }
        let menu = NSMenu()
        func item(_ title: String, _ action: @escaping () -> Void) {
            menu.addItem(ActionMenuItem(title, action))
        }
        if case .opened(let t) = target, isFile(t) {
            // The other of what a click does.
            if Config.shared.agentFilesInSplit { item("Open in Full View") { [weak self] in self?.go(id, full: true) } }
            else { item("Open in Split View") { [weak self] in self?.showInSplit(id) } }
        } else {
            item("Go to Tab") { [weak self] in self?.go(id) }
        }
        if case .worker(let pane, let w) = target {
            // Its changes in its Lead's files-changed panel (ProjectReview.swift).
            item("Review Its Changes") { NotificationCenter.default.post(name: Notification.Name("solanumReviewProject"), object: pane) }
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
        return menu
    }

    private static func close(_ pane: TerminalView) {
        guard let tab = pane.tab, let c = tab.owner as? TabColumn else { return }
        Projects.stopWorkers([tab], in: c)
    }
}


