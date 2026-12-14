import AppKit

// Mission Control: a project's Lead tab laid out for running its workers (View › Mission Control, ⌃⌘M, or the palette's
// "Projects: Mission Control"; kept for each tab in the session). The Lead's own terminal or chat stays on the left, and
// a column of cards on the right shows each worker as it goes: what it's doing (its last tool calls, live), what it's
// asking (answered from its card), or that it's ready, with its diff a click away. Then the project's other tabs, and
// "+ New worker" at the bottom.
//
// The review (ReviewDiff.swift) opens a ready worker's diff over the Lead, file by file; comments left on its lines go to
// the worker as one message, and Approve & merge merges it. The rail's "Review N ready" (solanumReviewProject) opens it
// on the first ready worker, and Next past its last file goes on to the next one.
//
// The layout lives in the column's content view (TabColumn.select asks `arrange`): the Lead's tab view moves into a
// split of its own here, so the tab itself is unchanged. Each card is a card of the window's (see `Cards`).

enum MissionControl {
    /// The Lead tabs showing Mission Control.
    private static let shown = NSHashTable<TabSession>.weakObjects()
    /// Each one's layout, made the first time it's shown.
    private static let hosts = NSMapTable<TabSession, MissionControlView>.weakToStrongObjects()
    /// Each Lead's review (the diff open, comments waiting to go), by its pane: kept while Mission Control is off.
    private static var reviews: [String: MissionReview] = [:]

    static func isOn(_ tab: TabSession) -> Bool { shown.contains(tab) }

    static func review(for leadPane: String) -> MissionReview {
        if let r = reviews[leadPane] { return r }
        let r = MissionReview(leadPane: leadPane)
        reviews[leadPane] = r
        return r
    }

    /// A tab's project Lead, when it's one.
    static func isLead(_ tab: TabSession) -> Bool { tab.group?.project?.lead === tab }

    /// Shows or hides Mission Control in a Lead's tab, laying its column out again if it's showing.
    static func set(_ tab: TabSession, on: Bool) {
        if on { shown.add(tab) } else { shown.remove(tab) }
        if let column = tab.owner as? TabColumn, column.activeTab === tab { arrange(column) }
    }

    /// A tab restored from the session with Mission Control on: it shows once the tab is its project's Lead again.
    static func restore(_ tab: TabSession) {
        shown.add(tab)
        DispatchQueue.main.async { [weak tab] in
            if let tab, let column = tab.owner as? TabColumn, column.activeTab === tab { arrange(column) }
        }
    }

    /// View › Mission Control and the palette: on or off in the active tab's project Lead (from a worker's tab, its Lead's
    /// tab is shown with it on).
    static func toggle(in wc: TerminalWindowController?) {
        guard let tab = wc?.activeTab, let lead = tab.group?.project?.lead, let column = lead.owner as? TabColumn else { return NSSound.beep() }
        if lead !== tab {
            shown.add(lead)
            show(lead, in: column)
            return
        }
        set(lead, on: !isOn(lead))
    }

    /// Brings `tab` to the front of its column and window.
    static func show(_ tab: TabSession, in column: TabColumn) {
        column.owner?.focus(column)
        if let i = column.tabs.firstIndex(of: tab) { column.select(index: i) }
    }

    /// The rail's "Review N ready": Mission Control in that Lead's tab, its first ready worker's diff open.
    static func reviewProject(_ lead: TabSession) {
        guard isLead(lead), let column = lead.owner as? TabColumn else { return }
        shown.add(lead)
        show(lead, in: column)
        hosts.object(forKey: lead)?.openFirstReady()
    }

    private static let setUp: Void = {
        let center = NotificationCenter.default
        center.addObserver(forName: Notification.Name("solanumReviewProject"), object: nil, queue: .main) { n in
            let tab = (n.object as? TerminalView)?.tab ?? (n.object as? TabSession)
            if let tab {
                reviewProject(tab.group?.project?.lead ?? tab)
                // Taken: the rail's Review button then leaves the Git Changes page alone.
                (n.userInfo?["handled"] as? NSMutableDictionary)?["handled"] = true
            }
        }
        center.addObserver(forName: .solanumProjectsChanged, object: nil, queue: .main) { _ in
            // A project that began or ended takes Mission Control with its Lead (a tab restored with it on gets it back
            // once its project is).
            for wc in (NSApp.delegate as? AppDelegate)?.windows ?? [] { wc.columns.forEach(arrange) }
        }
    }()

    /// Lays out `column`'s content for its active tab (from TabColumn.select): Mission Control around it when it's a
    /// Lead with it on, else the tab alone, as always.
    static func arrange(_ column: TabColumn) {
        _ = setUp
        let host = column.content.subviews.first { $0 is MissionControlView } as? MissionControlView
        guard let tab = column.activeTab, isOn(tab), isLead(tab) else {
            host?.uninstall(from: column.content)
            return
        }
        let mine = hosts.object(forKey: tab) ?? {
            let h = MissionControlView(tab: tab)
            hosts.setObject(h, forKey: tab)
            return h
        }()
        if host !== mine { host?.uninstall(from: column.content) }
        mine.install(in: column.content)
    }

    // MARK: Dev

    /// Transcripts read for workers in a snapshot run, in place of their Claude Code sessions'.
    static var devTranscripts: [String: String] = [:]

    /// Snapshot actions: mission-control (on in the active tab's Lead), mission-review (the rail's "Review N ready"),
    /// mission-diff:<worker>, mission-transcript:<worker>:<path>, mission-line:<row>[:<shift>], mission-type:<text>, mission-drag:<share>,
    /// mission-comment (saves what's typed), mission-press:<hit id>, print-mission.
    static func devAction(_ action: String, in c: TerminalWindowController) {
        func say(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
        let lead = c.activeTab.flatMap { $0.group?.project?.lead }
        let host = lead.flatMap { hosts.object(forKey: $0) }
        let arg = action.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        switch action.split(separator: ":").first.map(String.init) ?? action {
        case "mission-control": toggle(in: c)
        case "mission-review":
            guard let pane = lead?.focusedPane else { return say("mission: no Lead here") }
            NotificationCenter.default.post(name: Notification.Name("solanumReviewProject"), object: pane)
        case "mission-diff": host?.openDiff(arg)
        case "mission-transcript":
            let f = arg.split(separator: ":", maxSplits: 1).map(String.init)
            if f.count == 2 { devTranscripts[f[0]] = f[1] }
            host?.refresh(reading: true)
        case "mission-line":
            let f = arg.split(separator: ":").compactMap { Int($0) }
            if let row = f.first { host?.panel.canvas.clickRow(row, extend: f.count > 1) }
        case "mission-type": host?.panel.field.stringValue = arg.replacingOccurrences(of: "\\n", with: "\n")
        case "mission-comment": host?.panel.saveComment()
        case "mission-drag":
            // As a drag of the diff's divider to that share of the Lead's side.
            if let host, let f = Double(arg) {
                host.left.setPosition(CGFloat(f) * host.left.bounds.height, ofDividerAt: 0)
                host.panelDragged()
            }
        case "mission-press":
            guard let host else { return say("mission: not showing") }
            let canvases: [PageCanvas] = host.cardViews + [host.panel.header, host.panel.canvas, host.panel.footer]
            for v in canvases { v.display() }
            if let h = canvases.flatMap(\.hits).last(where: { $0.id == arg }) { h.action() } else {
                say("mission: no button \(arg) among \(canvases.flatMap(\.hits).map(\.id))")
            }
        case "print-mission":
            guard let host else { return say("mission: off") }
            say("mission: on=\(lead.map(isOn) ?? false) " + host.devState)
        default: say("mission: unknown \(action)")
        }
    }
}

extension TerminalWindowController {
    /// View › Mission Control (⌃⌘M).
    @objc func toggleMissionControl(_ sender: Any?) { MissionControl.toggle(in: self) }
}

// MARK: The review's state

/// A Lead's review: the worker whose diff is open and where in it, the diffs and notes read for its workers, and the
/// comments waiting to go to each (kept when the panel or Mission Control closes).
final class MissionReview {
    let leadPane: String
    /// Whose diff is open (nil: the panel is closed), its files, and the one showing.
    var worker: String?
    var files: [DiffFile] = []
    var file = 0
    var loading = false
    /// Comments waiting to be sent, by worker.
    var comments: [String: [ReviewComment]] = [:]
    /// Each worker's diff as last read, with its live facts then (read again when they change).
    var diffs: [String: (live: WorkerInfo.Live, files: [DiffFile])] = [:]
    /// What each worker's last words say of its tests ("48 tests pass").
    var tests: [String: String] = [:]
    /// Each working worker's last tool calls.
    var feeds: [String: [ReviewComments.ToolLine]] = [:]
    /// Workers whose question the user left to the Lead ("Let Lead ask me"), with the question then.
    var handed: [String: [String]] = [:]
    /// What just happened on a worker's card ("Merging…", "Sent 2 comments").
    var notes: [String: String] = [:]
    /// Diffs being read now.
    var reading: Set<String> = []

    init(leadPane: String) { self.leadPane = leadPane }

    var current: DiffFile? { files.indices.contains(file) ? files[file] : nil }
}

// MARK: The layout

/// Mission Control in a column: the Lead's tab (with the review's diff over it) on the left, the cards on the right,
/// across a divider that can be dragged.
final class MissionControlView: NSSplitView {
    weak var tab: TabSession?
    let review: MissionReview
    /// The diff over the Lead, and the Lead's tab.
    let left = MissionLeftSplit()
    let panel = ReviewPanelView()
    /// The cards. A PaneRootView, so each card in it is a card of the window's (see `Cards.leaves`); it sizes its first
    /// subview to itself, which `anchor` (hidden) takes.
    private let column = PaneRootView()
    private let anchor = NSView()
    private(set) var cardViews: [MissionCardView] = []
    private let splitDelegate = Delegate()
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var placed = false
    private var lastRead = Date.distantPast

    static let widthKey = "solanum.missionControl.width"
    static var cardsWidth: CGFloat {
        let w = UserDefaults.standard.double(forKey: widthKey)
        return w > 0 ? CGFloat(w) : 400
    }

    init(tab: TabSession) {
        self.tab = tab
        review = MissionControl.review(for: tab.group?.project?.leadPane ?? tab.focusedPane.paneID)
        super.init(frame: .zero)
        isVertical = true
        dividerStyle = .thin
        delegate = splitDelegate
        addArrangedSubview(left)
        addArrangedSubview(column)
        // The cards keep their width as the window's resized; the Lead takes the rest.
        setHoldingPriority(.init(250), forSubviewAt: 0)
        setHoldingPriority(.init(270), forSubviewAt: 1)
        anchor.isHidden = true
        column.addSubview(anchor)
        column.postsFrameChangedNotifications = true
        panel.host = self
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: column, queue: nil) { [weak self] _ in
            self?.layoutCards()
        })
        observers.append(center.addObserver(forName: .solanumProjectsChanged, object: nil, queue: .main) { [weak self] _ in
            self?.refresh(reading: true)
        })
        observers.append(center.addObserver(forName: .solanumConfigChanged, object: nil, queue: .main) { [weak self] _ in
            self?.restyle()
        })
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        timer?.invalidate()
    }

    override var dividerThickness: CGFloat { DividerBand.thickness }
    override func drawDivider(in rect: NSRect) { DividerBand.drawGrip(in: rect, vertical: true) }

    override func layout() {
        super.layout()
        // The cards' width, once there's room to give it.
        if !placed, bounds.width > 400 {
            placed = true
            setPosition(max(300, bounds.width - Self.cardsWidth - dividerThickness), ofDividerAt: 0)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil else { return }
        refresh(reading: true)
        // What the workers are doing changes on their screens without a word to anyone: looked at every 2 seconds.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refresh(reading: Date().timeIntervalSince(self.lastRead) > 6)
        }
    }

    /// Puts Mission Control in `content`, the tab's view in it.
    func install(in content: NSView) {
        guard let tab else { return }
        if superview !== content {
            removeFromSuperview()
            content.addSubview(self, positioned: .below, relativeTo: nil)
        }
        if tab.view.superview !== left {
            tab.view.removeFromSuperview()
            left.addArrangedSubview(tab.view)
        }
        frame = content.bounds
        autoresizingMask = [.width, .height]
        if review.worker != nil { showPanel() }
        needsLayout = true
        layoutSubtreeIfNeeded()
        layoutCards()
        tab.focus()
    }

    /// Takes Mission Control out of `content`, leaving the tab's view there as it always is.
    func uninstall(from content: NSView) {
        if let tab, tab.view.superview === left, (tab.owner as? TabColumn)?.activeTab === tab {
            tab.view.removeFromSuperview()
            tab.view.frame = content.bounds
            tab.view.autoresizingMask = [.width, .height]
            content.addSubview(tab.view)
            tab.view.needsLayout = true
        }
        removeFromSuperview()
        windowRoot(of: content)?.needsLayout = true
    }

    private func windowRoot(of v: NSView?) -> WindowRootView? {
        var v = v
        while let x = v, !(x is WindowRootView) { v = x.superview }
        return v as? WindowRootView
    }

    private final class Delegate: NSObject, NSSplitViewDelegate {
        func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
            max(proposed, 320)
        }

        func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
            min(proposed, splitView.bounds.width - 280)
        }

        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard let s = notification.object as? MissionControlView, s.placed, s.arrangedSubviews.count == 2,
                  NSApp.currentEvent?.type == .leftMouseDragged else { return }
            UserDefaults.standard.set(Double(s.arrangedSubviews[1].frame.width), forKey: MissionControlView.widthKey)
        }
    }

    // MARK: The project

    var project: ProjectInfo? { tab?.group?.project }
    var tabColumn: TabColumn? { tab?.owner as? TabColumn }
    var leadPane: TerminalView? { tab.flatMap { t in t.panes.first { $0.paneID == project?.leadPane } ?? t.focusedPane } }

    /// The project's tabs other than the Lead's: its workers, and the others in its group.
    var groupTabs: [TabSession] {
        guard let column = tabColumn, let g = tab?.group else { return [] }
        return column.tabs(in: g).filter { $0 !== tab }
    }

    func workerTab(_ name: String) -> TabSession? { groupTabs.first { $0.worker?.name == name } }

    /// The workers ready for review, in their tabs' order, with their files (as read so far; 1 for one not read yet).
    var readyQueue: [(name: String, files: Int)] {
        cards.compactMap { c in c.state == .ready ? (c.name, review.diffs[c.name]?.files.count ?? 1) : nil }
    }

    // MARK: Cards

    private(set) var cards: [WorkerCard] = []

    /// Reads each worker's state again (its tab's screen and agent), and, with `reading`, its transcript and diff off the
    /// main thread; redraws the cards.
    func refresh(reading: Bool = false) {
        guard let tab, MissionControl.isLead(tab) else { return }
        cards = groupTabs.compactMap { t in t.worker.map { WorkerCard(t, $0, review: review) } }
        if reading { readWorkers() }
        // A worker merged or discarded: its review goes.
        let names = Set(cards.map(\.name))
        if let w = review.worker, !names.contains(w) { closePanel() }
        for k in review.comments.keys where !names.contains(k) && review.comments[k]?.isEmpty != false { review.comments[k] = nil }
        syncCardViews()
        panel.refresh()
    }

    /// Each worker's last tool calls (working), and its diff and what it said of its tests (ready), read off the main
    /// thread when they may have changed.
    private func readWorkers() {
        lastRead = Date()
        let review = self.review
        let lead = leadPane?.currentDirectory
        for c in cards {
            guard let t = workerTab(c.name), let w = t.worker else { continue }
            if let id = Projects.session(of: t.focusedPane) { w.session = id }
            let transcript = MissionControl.devTranscripts[c.name] ?? w.session.flatMap(ClaudeSessions.transcript)
            switch c.state {
            case .working:
                guard let path = transcript else { continue }
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let tools = ClaudeTranscript.tail(of: path, bytes: 1 << 19).map { ReviewComments.recentTools($0, count: 3) } ?? []
                    DispatchQueue.main.async {
                        guard review.feeds[c.name] != tools else { return }
                        review.feeds[c.name] = tools
                        self?.refresh()
                    }
                }
            case .ready, .finished:
                if review.diffs[c.name]?.live != w.live { loadDiff(c.name, lead: lead) }
                if let path = transcript, review.tests[c.name] == nil {
                    DispatchQueue.global(qos: .utility).async { [weak self] in
                        let reply = ClaudeTranscript.tail(of: path, bytes: 4 << 20).flatMap { ClaudeTranscript.lastExchange($0).reply } ?? ""
                        let note = ReviewComments.testsNote(reply)
                        DispatchQueue.main.async {
                            guard let note, review.tests[c.name] != note else { return }
                            review.tests[c.name] = note
                            self?.refresh()
                        }
                    }
                }
            default: break
            }
        }
    }

    /// Reads a worker's whole diff (its worktree since its base, or what it changed in the Lead's folder), then
    /// `done`.
    func loadDiff(_ name: String, lead: String? = nil, done: (() -> Void)? = nil) {
        guard let w = workerTab(name)?.worker, !review.reading.contains(name) else { return }
        let (script, dir): (String, String?) = w.worktree.map { (ReviewComments.diffScript(base: $0.base), $0.folder) }
            ?? (ReviewComments.sharedDiffScript(claims: w.claims), lead ?? leadPane?.currentDirectory)
        guard let dir else { return }
        review.reading.insert(name)
        let live = w.live, review = self.review
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let files = ReviewComments.files(Projects.sh(script, in: dir, timeout: 30).out)
            DispatchQueue.main.async {
                review.reading.remove(name)
                review.diffs[name] = (live, files)
                if review.worker == name {
                    review.files = files
                    review.file = min(review.file, max(0, files.count - 1))
                    review.loading = false
                }
                self?.refresh()
                done?()
            }
        }
    }

    /// The card views, one for each worker and for each of the project's other tabs, and the New worker button.
    private func syncCardViews() {
        var models: [MissionCardView.Kind] = [.header] + cards.map { .worker($0) }
        for t in groupTabs where t.worker == nil { models.append(.tab(t)) }
        models.append(.newWorker)
        var views: [MissionCardView] = []
        for (i, m) in models.enumerated() {
            let v = cardViews.indices.contains(i) ? cardViews[i] : MissionCardView()
            v.host = self
            v.kind = m
            if v.superview !== column { column.addSubview(v) }
            v.needsDisplay = true
            views.append(v)
        }
        for v in cardViews.dropFirst(models.count) { v.removeFromSuperview() }
        cardViews = views
        layoutCards()
    }

    /// Stacks the cards from the top, New worker along the bottom; any that don't fit are left out of sight.
    func layoutCards() {
        let b = column.bounds, gap = Cards.gap
        guard b.width > 0 else { return }
        var y: CGFloat = 0
        let bottom = cardViews.last
        let bottomH: CGFloat = 34
        for v in cardViews where v !== bottom {
            v.frame.size.width = b.width
            let h = v.measure()
            let fits = y + h <= b.height - bottomH - gap
            v.isHidden = !fits
            if fits { v.frame = NSRect(x: 0, y: column.isFlipped ? y : b.height - y - h, width: b.width, height: h) }
            y += h + gap
        }
        bottom?.frame = NSRect(x: 0, y: column.isFlipped ? b.height - bottomH : 0, width: b.width, height: bottomH)
        windowRoot(of: self)?.updateCards()
    }

    private func restyle() {
        cardViews.forEach { $0.needsDisplay = true }
        panel.restyle()
        layoutCards()
    }

    // MARK: Actions

    func openTab(_ name: String) {
        guard let t = workerTab(name), let column = tabColumn else { return }
        MissionControl.show(t, in: column)
    }

    /// Opens `name`'s diff over the Lead, at its first file (`last`: its last).
    func openDiff(_ name: String, last: Bool = false) {
        review.worker = name
        review.loading = true
        review.files = review.diffs[name]?.files ?? []
        review.file = last ? max(0, review.files.count - 1) : 0
        panel.composing = nil
        showPanel()
        loadDiff(name) { [weak self] in
            guard let self, self.review.worker == name else { return }
            if last { self.review.file = max(0, self.review.files.count - 1) }
            self.panel.reload()
        }
        refresh()
    }

    func openFirstReady() {
        refresh()
        if let first = readyQueue.first { openDiff(first.name) }
    }

    /// Next (1) or Prev (-1): the worker's next file, else on through the review queue.
    func step(_ by: Int) {
        guard let name = review.worker else { return }
        guard let to = ReviewComments.step(readyQueue, from: name, file: review.file, by: by) else { return NSSound.beep() }
        panel.composing = nil
        if to.name == name {
            review.file = to.file
            panel.reload()
        } else {
            openDiff(to.name, last: by < 0)
        }
    }

    func closePanel() {
        review.worker = nil
        review.files = []
        review.file = 0
        panel.composing = nil
        guard panel.superview != nil else { return }
        panel.removeFromSuperview()
        left.adjustSubviews()
        windowRoot(of: self)?.updateCards()
        refresh()
    }

    private func showPanel() {
        panel.reload()
        guard panel.superview !== left else { return }
        left.insertArrangedSubview(panel, at: 0)
        left.adjustSubviews()
        left.layoutSubtreeIfNeeded()
        left.setPosition(panelHeight(), ofDividerAt: 0)
        windowRoot(of: self)?.updateCards()
    }

    /// The diff's height share the divider was dragged to, by window, for the rest of the session.
    static var draggedShare: [ObjectIdentifier: CGFloat] = [:]

    /// How tall the diff opens: where its divider was last dragged in this window, else 45% of the room, and at least a
    /// dozen of its lines; but never so tall the Lead's terminal shows fewer than 8 rows.
    private func panelHeight() -> CGFloat {
        let room = left.bounds.height - left.dividerThickness
        let share = window.flatMap { Self.draggedShare[ObjectIdentifier($0)] } ?? 0.45
        let dozen = ReviewPanelView.headerH + ReviewPanelView.footerH + 12 * ReviewDiffCanvas.rowH + 12
        let want = window.flatMap { Self.draggedShare[ObjectIdentifier($0)] } != nil ? room * share : max(room * share, dozen)
        let lead = leadPane
        let leadMin = (lead.map { $0.padTop + 8 * $0.fonts.cellH + 10 } ?? 160) + (lead?.chatShown == true ? 90 : 0)
        return max(120, min(want, room - leadMin)).rounded()
    }

    /// The user dragged the diff's divider: kept for the next diff opened in this window.
    func panelDragged() {
        guard panel.superview === left, let w = window, left.bounds.height > 0 else { return }
        Self.draggedShare[ObjectIdentifier(w)] = panel.frame.height / max(1, left.bounds.height - left.dividerThickness)
    }

    /// Merges a worker (merge_worker, as the Lead would), telling the Lead; then on to the next ready one if its diff
    /// was open.
    func merge(_ name: String) {
        guard let pane = leadPane else { return }
        review.notes[name] = "Merging…"
        refresh()
        let wasOpen = review.worker == name
        let next = wasOpen ? ReviewComments.step(readyQueue.filter { $0.name != name }, from: name, file: 0, by: 1) : nil
        Projects.call("merge_worker", ["name": name], for: pane) { [weak self] text, failed in
            guard let self else { return }
            self.review.notes[name] = failed ? "Not merged: " + text : nil
            // Merged: what was waiting to be said about it has nowhere to go.
            if !failed { self.review.comments[name] = nil }
            Projects.tell(pane, "[Solanum] The user pressed Merge on \(name)'s card in Mission Control. " + (failed ? "It couldn't be merged: " : "") + text)
            if !failed, wasOpen {
                if let n = next { self.openDiff(n.name) } else { self.closePanel() }
            }
            self.refresh(reading: true)
        }
    }

    /// Sends the comments waiting for `name` as one message (tell_worker, as the Lead would), and tells the Lead.
    func sendComments(_ name: String) {
        guard let pane = leadPane, let list = review.comments[name], !list.isEmpty else { return }
        review.notes[name] = "Sending \(list.count) comment\(list.count == 1 ? "" : "s")…"
        refresh()
        Projects.call("tell_worker", ["name": name, "message": ReviewComments.message(list)], for: pane) { [weak self] text, failed in
            guard let self else { return }
            if failed {
                self.review.notes[name] = "Not sent: " + text
            } else {
                self.review.comments[name] = nil
                self.review.notes[name] = "Sent \(list.count) comment\(list.count == 1 ? "" : "s")"
                Projects.tell(pane, "[Solanum] The user sent \(name) \(list.count) review comment\(list.count == 1 ? "" : "s") on its diff from Mission Control; it's working on them.")
            }
            self.refresh()
        }
    }

    /// Picks option `index` of the question on a worker's screen (answer_worker, as the Lead would).
    func answer(_ name: String, option index: Int) {
        guard let pane = leadPane else { return }
        Projects.call("answer_worker", ["name": name, "answer": "\(index + 1)"], for: pane) { [weak self] text, failed in
            self?.review.notes[name] = failed ? text : nil
            self?.review.handed[name] = nil
            self?.refresh()
        }
    }

    /// "Let Lead ask me": the Lead is told to ask the user about the worker's question, and answer it.
    func handToLead(_ name: String, question: [String]) {
        guard let pane = leadPane else { return }
        review.handed[name] = question
        let q = question.filter { !$0.isEmpty }.joined(separator: " / ")
        Projects.tell(pane, "[Solanum] \(name) is waiting on a question in its tab: \(q). The user would rather you ask them about it: ask, then answer it with answer_worker.")
        refresh()
    }

    /// Interrupts a worker (Esc in its tab, as Claude Code takes it), leaving its tab and work.
    func stop(_ name: String) {
        guard let t = workerTab(name) else { return }
        t.focusedPane.send("\u{1b}")
        review.notes[name] = "Interrupted: its tab waits for you"
        refresh()
    }

    /// Pushes a worker's branch and opens a pull request for it (gh), in a tab of its own in its folder.
    func pullRequest(_ name: String) {
        guard let w = workerTab(name)?.worker, let wt = w.worktree, let column = tabColumn else { return NSSound.beep() }
        let t = column.addTab(cwd: wt.folder)
        t.focusedPane.pendingCommand = "git push -u origin \(shellQuote(wt.branch)) && gh pr create --fill --head \(shellQuote(wt.branch))"
    }

    func newWorker() {
        guard let pane = leadPane else { return }
        NotificationCenter.default.post(name: Notification.Name("solanumAddWorker"), object: pane)
    }

    // MARK: Dev

    var devState: String {
        let c = cards.map { "\($0.name)=\($0.state)" + ($0.files.map { "/\($0)f" } ?? "") + ($0.feed.isEmpty ? "" : "/\($0.feed.count)tools") }
        let shownCards = cardViews.filter { !$0.isHidden }.count
        return "cards=[\(c.joined(separator: " "))] shown=\(shownCards)/\(cardViews.count) diff=\(review.worker ?? "-"):\(review.file)/\(review.files.count) "
            + "comments=\(review.comments.mapValues(\.count)) composing=\(panel.composing.map { "\($0.first)-\($0.last)" } ?? "-") "
            + "left.h=\(Int(left.bounds.height)) lead.h=\(Int(tab?.view.frame.height ?? 0)) lead=\(Int(left.frame.width)) cards.w=\(Int(column.frame.width)) panel.h=\(panel.superview == nil ? 0 : Int(panel.frame.height))"
    }
}

/// The Lead's side: the review's diff over the Lead's tab, across a divider that can be dragged.
final class MissionLeftSplit: NSSplitView {
    private let splitDelegate = Delegate()

    override init(frame: NSRect) {
        super.init(frame: frame)
        isVertical = false
        dividerStyle = .thin
        delegate = splitDelegate
    }

    required init?(coder: NSCoder) { fatalError() }

    override var dividerThickness: CGFloat { DividerBand.thickness }
    override func drawDivider(in rect: NSRect) { DividerBand.drawGrip(in: rect, vertical: false) }

    private final class Delegate: NSObject, NSSplitViewDelegate {
        func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat { max(proposed, 120) }
        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard let s = notification.object as? NSSplitView, NSApp.currentEvent?.type == .leftMouseDragged else { return }
            (s.superview as? MissionControlView)?.panelDragged()
        }
        func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
            min(proposed, splitView.bounds.height - 140)
        }
    }
}

// MARK: A worker's card

/// What a worker's card shows, read from its tab when the cards are refreshed.
struct WorkerCard {
    enum State: String { case starting, working, asking, ready, finished, ended, failed }

    let name: String
    let branch: String?
    let state: State
    let added: Int
    let removed: Int
    let started: Date
    /// Its last tool calls and its busy line ("Wiring the menu item… 4m"), working.
    let feed: [ReviewComments.ToolLine]
    let busy: String?
    /// What it asks, and its options' labels.
    let question: [String]
    let options: [String]
    let handed: Bool
    /// Its diff's files (once read), and what it said of its tests.
    let files: Int?
    let tests: String?
    let comments: Int
    let note: String?

    init(_ tab: TabSession, _ w: WorkerInfo, review: MissionReview) {
        name = w.name
        branch = w.worktree?.branch
        started = w.started
        let pane = tab.focusedPane
        let rows = (0..<pane.terminal.rows).map { pane.terminal.screen[$0].text() }
        let diff = review.diffs[w.name]
        let counts = diff.map { ReviewComments.counts($0.files) }
        added = w.live.added > 0 || w.live.removed > 0 || counts == nil ? w.live.added : counts!.added
        removed = w.live.added > 0 || w.live.removed > 0 || counts == nil ? w.live.removed : counts!.removed
        files = diff?.files.count
        tests = review.tests[w.name]
        comments = review.comments[w.name]?.count ?? 0
        note = review.notes[w.name]
        feed = review.feeds[w.name] ?? []
        var question: [String] = [], options: [String] = []
        switch pane.agent?.status {
        case .working?: state = .working
        case .waiting?:
            state = .asking
            if let q = ChatLog.question(rows) {
                question = q.text
                options = q.options.map(\.label)
            }
        case .done?:
            let changed = w.live.added + w.live.removed + w.live.commits + w.live.uncommitted > 0 || (diff.map { !$0.files.isEmpty } ?? false)
            // Not read yet: ready until its diff says it changed nothing.
            state = changed || diff == nil ? .ready : .finished
        case .failed?: state = .failed
        case nil: state = pane.exited || (pane.hasStarted && pane.pendingCommand == nil && Date().timeIntervalSince(w.started) > 20) ? .ended : .starting
        }
        busy = state == .working ? rows.last { $0.contains("esc to interrupt") || ($0.contains("…") && $0.contains("(") && $0.contains("s ·")) }.map(ChatCards.busy) : nil
        self.question = question
        self.options = options
        handed = review.handed[w.name].map { $0 == question } ?? false
    }

    var color: NSColor {
        switch state {
        case .working, .starting: return AgentStatus.working.color
        case .asking: return AgentStatus.waiting.color
        case .ready, .finished: return AgentStatus.done.color
        case .ended, .failed: return AgentStatus.failed.color
        }
    }
}

/// One card in Mission Control's column: a worker, one of the project's other tabs, or New worker.
final class MissionCardView: PageCanvas {
    enum Kind {
        /// "Mission Control" with its shortcut and a ✕ that turns it off, over the cards.
        case header
        case worker(WorkerCard)
        case tab(TabSession)
        case newWorker
    }

    weak var host: MissionControlView?
    var kind: Kind = .newWorker

    static let claudeOrange = NSColor(srgbRed: 0xE8 / 255, green: 0x87 / 255, blue: 0x5A / 255, alpha: 1)
    private static let pad: CGFloat = 12

    override func render() -> CGFloat {
        switch kind {
        case .header:
            let h: CGFloat = 30
            text("Mission Control", .systemFont(ofSize: 12.5, weight: .semibold), th.foreground, x: Self.pad, y: (h - 16) / 2, width: width - 80)
            let tw = PageCanvas.textWidth("Mission Control", .systemFont(ofSize: 12.5, weight: .semibold))
            text("⌃⌘M", .systemFont(ofSize: 11.5), th.dimText, x: Self.pad + tw + 8, y: (h - 15) / 2, width: 50)
            let x = NSRect(x: width - 30, y: (h - 22) / 2, width: 22, height: 22)
            if hover == "close" { fill(x, th.foreground.withAlphaComponent(isPressed("close") ? 0.14 : 0.08), radius: 6) }
            symbol("xmark", x, hover == "close" ? th.foreground : th.dimText, size: 10, weight: .semibold)
            hit(x, "close") { [weak self] in
                guard let tab = self?.host?.tab else { return }
                MissionControl.set(tab, on: false)
            }
            return h
        case .worker(let c): return renderWorker(c)
        case .tab(let t): return renderTab(t)
        case .newWorker:
            let r = bounds
            if hover == "new" { fill(r, th.foreground.withAlphaComponent(isPressed("new") ? 0.10 : 0.06)) }
            let f = NSFont.systemFont(ofSize: 12.5, weight: .medium)
            text("+ New worker", f, th.foreground.withAlphaComponent(0.9), x: 0, y: (r.height - 16) / 2, width: r.width, align: .center)
            hit(r, "new") { [weak self] in self?.host?.newWorker() }
            return 34
        }
    }

    private var width: CGFloat { bounds.width }

    /// A card's colored edge (ready green, asking purple), inside the window's own outline of it.
    private func edge(_ color: NSColor, height: CGFloat) {
        guard !measuring else { return }
        stroke(NSRect(x: 0, y: 0, width: width, height: height), color, radius: Cards.radius)
    }

    private func renderWorker(_ c: WorkerCard) -> CGFloat {
        let pad = Self.pad, th = self.th
        var y = pad
        // ✳ ● name  branch            +42 −7 | 4m
        text("✳", .systemFont(ofSize: 14, weight: .regular), Self.claudeOrange, x: pad, y: y - 1, width: 16)
        var x = pad + 17
        fill(NSRect(x: x, y: y + 6, width: 7, height: 7), c.color, radius: 3.5)
        x += 14
        let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        var right = width - pad
        if c.added > 0 || c.removed > 0, c.state != .working && c.state != .starting && c.state != .asking {
            let r = "−\(c.removed)", a = "+\(c.added)"
            let rw = PageCanvas.textWidth(r, mono), aw = PageCanvas.textWidth(a, mono)
            text(r, mono, th.red, x: right - rw, y: y + 2, width: rw)
            text(a, mono, th.green, x: right - rw - 6 - aw, y: y + 2, width: aw)
            right -= rw + aw + 14
        } else {
            let e = ReviewComments.elapsed(Date().timeIntervalSince(c.started))
            let ew = PageCanvas.textWidth(e, mono)
            text(e, mono, th.dimText, x: right - ew, y: y + 2, width: ew)
            right -= ew + 10
        }
        let nf = NSFont.systemFont(ofSize: 13.5, weight: .bold)
        let nw = text(c.name, nf, th.isDark ? .white : th.foreground, x: x, y: y, width: max(20, right - x))
        x += nw + 7
        if let b = c.branch, right - x > 30 { text(b, mono, th.dimText, x: x, y: y + 2.5, width: right - x) }
        y += 18 + 8
        let body = NSFont.systemFont(ofSize: 12.5)
        let bodyColor = th.foreground.withAlphaComponent(0.85)
        var buttons: [(String, String, ButtonLook, () -> Void)] = []
        let name = c.name
        switch c.state {
        case .ready:
            edge(AgentStatus.done.color.withAlphaComponent(0.4), height: bounds.height)
            var line = ReviewComments.readyLine(files: c.files, tests: c.tests)
            if c.comments > 0 { line += " · \(c.comments) comment\(c.comments == 1 ? "" : "s") to send" }
            y += paragraph(line, body, bodyColor, x: pad, y: y, width: width - pad * 2) + 8
            let open = host?.review.worker == name
            buttons = [(open ? "Diff (open)" : "Diff", "diff." + name, open ? .open : .normal, { [weak self] in
                            guard let h = self?.host else { return }
                            if open { h.closePanel() } else { h.openDiff(name) }
                        }),
                       ("Merge", "merge." + name, .primary, { [weak self] in self?.host?.merge(name) })]
            if c.branch != nil { buttons.append(("PR", "pr." + name, .normal, { [weak self] in self?.host?.pullRequest(name) })) }
            buttons.append(("Open tab", "open." + name, .normal, { [weak self] in self?.host?.openTab(name) }))
        case .working, .starting:
            var lines: [(NSAttributedString)] = []
            let pv = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
            let plain = th.foreground.withAlphaComponent(0.72)
            for t in c.feed.suffix(c.busy == nil ? 3 : 2) {
                let s = NSMutableAttributedString(string: "● ", attributes: [.font: pv, .foregroundColor: th.green])
                s.append(NSAttributedString(string: t.text, attributes: [.font: pv, .foregroundColor: plain]))
                if t.added > 0 { s.append(NSAttributedString(string: "  +\(t.added)", attributes: [.font: pv, .foregroundColor: th.green])) }
                if t.removed > 0 { s.append(NSAttributedString(string: " −\(t.removed)", attributes: [.font: pv, .foregroundColor: th.red])) }
                lines.append(s)
            }
            let orange = th.isDark ? NSColor(srgbRed: 0xF0 / 255, green: 0xA3 / 255, blue: 0x7E / 255, alpha: 1) : Self.claudeOrange.mix(.black, 0.2)
            let busy = c.state == .starting ? "Starting…" : c.busy ?? (c.feed.isEmpty ? "Working… (\(ReviewComments.elapsed(Date().timeIntervalSince(c.started))))" : nil)
            if let b = busy { lines.append(NSAttributedString(string: "✳ " + b, attributes: [.font: pv, .foregroundColor: orange])) }
            let box = NSRect(x: pad, y: y, width: width - pad * 2, height: CGFloat(lines.count) * 18 + 12)
            fill(box, th.isDark ? NSColor.black.withAlphaComponent(0.25) : th.foreground.withAlphaComponent(0.05), radius: 7)
            stroke(box, th.foreground.withAlphaComponent(0.06), radius: 7)
            for (i, s) in lines.enumerated() {
                let r = NSRect(x: box.minX + 9, y: box.minY + 6 + CGFloat(i) * 18, width: box.width - 18, height: 18)
                if visible(r) {
                    let m = NSMutableAttributedString(attributedString: s)
                    m.addAttribute(.paragraphStyle, value: PageCanvas.para(), range: NSRange(location: 0, length: m.length))
                    m.draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                }
            }
            y = box.maxY + 8
            buttons = [("Open tab", "open." + name, .normal, { [weak self] in self?.host?.openTab(name) })]
            if c.state == .working { buttons.append(("Stop", "stop." + name, .normal, { [weak self] in self?.host?.stop(name) })) }
        case .asking:
            edge(AgentStatus.waiting.color.withAlphaComponent(0.45), height: bounds.height)
            let a = ReviewComments.askLine(c.question)
            let tint = th.isDark ? NSColor(srgbRed: 0xEC / 255, green: 0xD2 / 255, blue: 0xFA / 255, alpha: 1) : AgentStatus.waiting.color.mix(.black, 0.35)
            let s = NSMutableAttributedString(string: a.before, attributes: [.font: body, .foregroundColor: tint])
            if let code = a.code { s.append(NSAttributedString(string: code, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: tint])) }
            s.append(NSAttributedString(string: a.after, attributes: [.font: body, .foregroundColor: tint]))
            y += attributed(s, x: pad, y: y, width: width - pad * 2, maxLines: 3) + 8
            if c.handed {
                y += paragraph("The Lead will ask you about it.", .systemFont(ofSize: 12), th.dimText, x: pad, y: y, width: width - pad * 2) + 6
            }
            for (i, o) in c.options.enumerated() {
                buttons.append((ReviewComments.optionLabel(o), "answer.\(name).\(i)", .normal, { [weak self] in self?.host?.answer(name, option: i) }))
            }
            if !c.handed {
                let q = c.question
                buttons.append(("Let Lead ask me", "hand." + name, .normal, { [weak self] in self?.host?.handToLead(name, question: q) }))
            }
            if c.options.isEmpty { buttons.insert(("Open tab", "open." + name, .normal, { [weak self] in self?.host?.openTab(name) }), at: 0) }
        case .finished, .ended, .failed:
            let what = c.state == .finished ? "Finished its turn, changing nothing" : c.state == .failed ? "Stopped with an error" : "Claude Code ended in its tab"
            y += paragraph(what, body, bodyColor, x: pad, y: y, width: width - pad * 2) + 8
            buttons = [("Open tab", "open." + name, .normal, { [weak self] in self?.host?.openTab(name) })]
        }
        y = buttonRow(buttons, x: pad, y: y, maxX: width - pad)
        if let n = c.note {
            y += 6
            y += paragraph(n, .systemFont(ofSize: 11.5), th.dimText, x: pad, y: y, width: width - pad * 2, maxLines: 3)
        }
        return y + pad
    }

    private func renderTab(_ t: TabSession) -> CGFloat {
        let pad = Self.pad, h: CGFloat = 40
        let r = NSRect(x: 0, y: 0, width: width, height: h)
        if hover == "tab" { fill(r, th.foreground.withAlphaComponent(0.04)) }
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        text("❯_", mono, th.dimText, x: pad, y: 12, width: 24)
        let tail = Self.port(t) ?? (t.hasRunningJobs ? "running" : "")
        let tw = PageCanvas.textWidth(tail, .monospacedSystemFont(ofSize: 11, weight: .regular))
        text(tail, .monospacedSystemFont(ofSize: 11, weight: .regular), th.dimText, x: width - pad - tw, y: 13, width: tw)
        text(t.title, .systemFont(ofSize: 13, weight: .medium), th.foreground, x: pad + 26, y: 11, width: width - pad * 2 - 34 - tw)
        hit(r, "tab") { [weak self, weak t] in
            guard let t, let column = self?.host?.tabColumn else { return }
            MissionControl.show(t, in: column)
        }
        return h
    }

    /// The port a tab's server seems to be on (":3000", from its title or what it's running).
    static func port(_ t: TabSession) -> String? {
        let sources = [t.title, t.focusedPane.terminal.currentBlock?.command ?? ""]
        guard let re = try? NSRegularExpression(pattern: #"(?:localhost|127\.0\.0\.1|0\.0\.0\.0)?:(\d{4,5})\b|--port[ =](\d{4,5})\b|-p\s?(\d{4,5})\b"#) else { return nil }
        for s in sources {
            guard let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { continue }
            for i in 1...3 { if let r = Range(m.range(at: i), in: s) { return ":" + s[r] } }
        }
        return nil
    }

    enum ButtonLook { case normal, primary, open }

    /// Buttons left to right, onto another row when they don't fit; where the last row ended.
    private func buttonRow(_ buttons: [(String, String, ButtonLook, () -> Void)], x x0: CGFloat, y y0: CGFloat, maxX: CGFloat) -> CGFloat {
        guard !buttons.isEmpty else { return y0 - 8 }
        let font = NSFont.systemFont(ofSize: 12, weight: .medium), h: CGFloat = 26
        var x = x0, y = y0
        for (title, id, look, action) in buttons {
            let w = PageCanvas.textWidth(title, font) + 22
            if x + w > maxX, x > x0 { x = x0; y += h + 6 }
            let r = NSRect(x: x, y: y, width: w, height: h)
            let hot = hover == id, down = isPressed(id)
            switch look {
            case .primary:
                fill(r, th.accent.withAlphaComponent(down ? 0.75 : hot ? 0.9 : 1), radius: 7)
                text(title, font, th.accent.luminance > 0.55 ? NSColor.black.withAlphaComponent(0.85) : .white, x: r.minX, y: r.minY + 5, width: w, align: .center)
            case .normal, .open:
                fill(r, th.foreground.withAlphaComponent(down ? 0.16 : hot ? 0.12 : 0.07), radius: 7)
                stroke(r, look == .open ? th.accent : th.foreground.withAlphaComponent(0.12), radius: 7)
                text(title, font, th.foreground, x: r.minX, y: r.minY + 5, width: w, align: .center)
            }
            hit(r, id, action)
            x += w + 6
        }
        return y + h
    }

    /// Attributed text wrapped to `width`; the height it took.
    private func attributed(_ s: NSAttributedString, x: CGFloat, y: CGFloat, width: CGFloat, maxLines: Int) -> CGFloat {
        let m = NSMutableAttributedString(attributedString: s)
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        p.lineSpacing = 2
        m.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: m.length))
        var h = ceil(m.boundingRect(with: NSSize(width: max(1, width), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin]).height)
        h = min(h, CGFloat(maxLines) * 18)
        let r = NSRect(x: x, y: y, width: width, height: h)
        if visible(r) { m.draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]) }
        return h
    }
}
