import AppKit

// The review: a worker's diff over its project's Lead, file by file (ReviewDiff.swift draws it), with the Lead's terminal
// or chat still under it. It opens from the rail's "Review N ready" and the edge strip's files bar on a Lead (both post
// solanumReviewProject), a worker's right-click "Review Its Changes" in the rail, View › Review and ⌃⌘M, and the
// palette's "Projects: Review": on the first ready worker (from a worker's tab, on that worker), else the first with
// changes. ‹ Prev and Next › go through its files and on through the ready workers; comments left on its lines go to the
// worker as one message, and Approve & merge merges it. ✕ (or Esc in it) closes it, leaving the Lead's tab as it was.
//
// While it's open, the column's content holds a split of the diff over the Lead's tab view (`ReviewSplit`, put there by
// `arrange`, which TabColumn.select asks), so the tab itself is unchanged.

enum ProjectReview {
    /// Each Lead's review (the worker whose diff is open, comments waiting to go), by its pane.
    private static var reviews: [String: LeadReview] = [:]
    /// Each Lead tab's split, made the first time its review opens.
    private static let hosts = NSMapTable<TabSession, ReviewSplit>.weakToStrongObjects()

    static func review(for leadPane: String) -> LeadReview {
        if let r = reviews[leadPane] { return r }
        let r = LeadReview(leadPane: leadPane)
        reviews[leadPane] = r
        return r
    }

    /// A tab's project Lead, when it's one.
    static func isLead(_ tab: TabSession) -> Bool { tab.group?.project?.lead === tab }

    /// A review open over this Lead's tab.
    static func isOpen(_ tab: TabSession) -> Bool { isLead(tab) && hosts.object(forKey: tab)?.review.worker != nil }

    private static func host(for lead: TabSession) -> ReviewSplit {
        if let h = hosts.object(forKey: lead) { return h }
        let h = ReviewSplit(tab: lead)
        hosts.setObject(h, forKey: lead)
        return h
    }

    /// Opens the review over `lead`'s tab, brought to the front: `worker`'s diff, else the first ready worker's, else the
    /// first with changes. With none, a beep and a word that there's nothing to review. Whether it opened.
    @discardableResult
    static func open(_ lead: TabSession, worker: String? = nil) -> Bool {
        _ = setUp
        guard isLead(lead), let column = lead.owner as? TabColumn else { NSSound.beep(); return false }
        let h = host(for: lead)
        let named = worker.flatMap { h.worker($0) != nil ? $0 : nil }
        guard let name = named ?? h.readyQueue.first?.name ?? h.changedWorkers.first else {
            NSSound.beep()
            ReviewToast.show(h.workers.isEmpty ? "No workers to review" : "No worker has changes to review yet", in: column)
            return false
        }
        h.open(name)
        column.owner?.focus(column)
        if let i = column.tabs.firstIndex(of: lead) { column.select(index: i) } else { arrange(column) }
        // After the tab takes focus (select gives it to the Lead's pane once now and once just after).
        DispatchQueue.main.async { [weak h] in h?.focusDiff() }
        return true
    }

    /// View › Review (⌃⌘M) and the palette: from a Lead, closes its review if it's open, else opens it; from a worker's
    /// tab, its Lead's tab with that worker's diff.
    static func toggle(in wc: TerminalWindowController?) {
        guard let tab = wc?.activeTab, let lead = tab.group?.project?.lead else { return NSSound.beep() }
        if lead === tab, isOpen(lead) { return hosts.object(forKey: lead)?.close() ?? () }
        open(lead, worker: tab.worker?.name)
    }

    private static let setUp: Void = {
        let center = NotificationCenter.default
        center.addObserver(forName: Notification.Name("solanumReviewProject"), object: nil, queue: .main) { n in
            guard let tab = (n.object as? TerminalView)?.tab ?? (n.object as? TabSession), let lead = tab.group?.project?.lead else { return }
            open(lead, worker: tab.worker?.name)
            // Taken: the rail's Review button then leaves the Git Changes page alone.
            (n.userInfo?["handled"] as? NSMutableDictionary)?["handled"] = true
        }
        center.addObserver(forName: .solanumProjectsChanged, object: nil, queue: .main) { _ in
            // A project that ended takes its review with it.
            for wc in (NSApp.delegate as? AppDelegate)?.windows ?? [] {
                for column in wc.columns {
                    for t in column.tabs where !isLead(t) { hosts.object(forKey: t)?.forget() }
                    arrange(column)
                }
            }
        }
    }()

    /// Lays out `column`'s content for its active tab (from TabColumn.select): the review over it when it's a Lead
    /// with one open, else the tab alone, as always.
    static func arrange(_ column: TabColumn) {
        _ = setUp
        let shown = column.content.subviews.first { $0 is ReviewSplit } as? ReviewSplit
        guard let tab = column.activeTab, isOpen(tab), let mine = hosts.object(forKey: tab) else {
            shown?.uninstall(from: column.content)
            return
        }
        if shown !== mine { shown?.uninstall(from: column.content) }
        mine.install(in: column.content)
    }

    // MARK: Dev

    /// Snapshot actions: review-open (⌃⌘M), review-rail (the rail's "Review N ready"), review-diff:<worker>,
    /// review-step:<1|-1>, review-line:<row>[:shift], review-type:<text>, review-comment (saves what's typed),
    /// review-press:<hit id>, review-drag:<share>, review-esc, print-review.
    static func devAction(_ action: String, in c: TerminalWindowController) {
        func say(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
        let lead = c.activeTab.flatMap { $0.group?.project?.lead }
        let host = lead.flatMap { hosts.object(forKey: $0) }
        let arg = action.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        switch action.split(separator: ":").first.map(String.init) ?? action {
        case "review-open": toggle(in: c)
        case "review-rail":
            guard let pane = lead.flatMap({ l in l.panes.first { $0.paneID == l.group?.project?.leadPane } ?? l.focusedPane }) else { return say("review: no Lead here") }
            let asked = NSMutableDictionary()
            NotificationCenter.default.post(name: Notification.Name("solanumReviewProject"), object: pane, userInfo: ["handled": asked])
            say("review: rail handled=\(asked["handled"] as? Bool ?? false)")
        case "review-diff": if let lead { open(lead, worker: arg) }
        case "review-step": host?.step(Int(arg) ?? 1)
        case "review-line":
            let f = arg.split(separator: ":").compactMap { Int($0) }
            if let row = f.first { host?.panel.canvas.clickRow(row, extend: f.count > 1) }
        case "review-type": host?.panel.field.stringValue = arg.replacingOccurrences(of: "\\n", with: "\n")
        case "review-comment": host?.panel.saveComment()
        case "review-drag":
            // As a drag of the diff's divider to that share of the Lead's side.
            if let host, let f = Double(arg) {
                host.setPosition(CGFloat(f) * host.bounds.height, ofDividerAt: 0)
                host.panelDragged()
            }
        case "review-press":
            guard let host, host.superview != nil else { return say("review: not showing") }
            let canvases: [PageCanvas] = [host.panel.header, host.panel.canvas, host.panel.footer]
            for v in canvases { v.display() }
            if let h = canvases.flatMap(\.hits).last(where: { $0.id == arg }) { h.action() } else {
                say("review: no button \(arg) among \(canvases.flatMap(\.hits).map(\.id))")
            }
        case "review-hittest":
            // What a click on a button of the header would land on, through the window's own hit testing.
            guard let host, let w = c.window, let root = w.contentView else { return say("review: not showing") }
            let header = host.panel.header
            header.display()
            for h in header.hits where h.id == "next" || h.id == "prev" || h.id == "close" {
                let p = header.convert(NSPoint(x: h.rect.midX, y: h.rect.midY), to: nil)
                let v = root.hitTest(root.superview?.convert(p, from: nil) ?? p)
                say("review: \(h.id) at \(Int(p.x)),\(Int(p.y)) lands on \(v.map { String(describing: type(of: $0)) } ?? "nothing")\(v === header ? " (the header)" : "")")
            }
        case "review-esc":
            // Esc, to whatever has focus.
            guard let w = c.window, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                             context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)
            else { return }
            w.firstResponder?.keyDown(with: e)
        case "print-review":
            let content = (lead?.owner as? TabColumn)?.content
            let leadFrame = lead.map { "\(Int($0.view.frame.width))x\(Int($0.view.frame.height))" } ?? "-"
            say("review: open=\(lead.map(isOpen) ?? false) content=\(content?.subviews.map { String(describing: type(of: $0)) } ?? []) lead=\(leadFrame) "
                + (host?.devState ?? "-"))
        default: say("review: unknown \(action)")
        }
    }
}

extension TerminalWindowController {
    /// View › Review (⌃⌘M).
    @objc func toggleReview(_ sender: Any?) { ProjectReview.toggle(in: self) }
}

// MARK: The review's state

/// A Lead's review: the worker whose diff is open and where in it, the diffs read for its workers, and the comments
/// waiting to go to each (kept when the review closes).
final class LeadReview {
    let leadPane: String
    /// Whose diff is open (nil: the review is closed), its files, and the one showing.
    var worker: String?
    var files: [DiffFile] = []
    var file = 0
    var loading = false
    /// Comments waiting to be sent, by worker.
    var comments: [String: [ReviewComment]] = [:]
    /// Each worker's diff as last read, with its live facts then (read again when they change).
    var diffs: [String: (live: WorkerInfo.Live, files: [DiffFile])] = [:]
    /// What just happened ("Merging…", "Sent 2 comments"), by worker, shown in the footer.
    var notes: [String: String] = [:]
    /// Diffs being read now.
    var reading: Set<String> = []

    init(leadPane: String) { self.leadPane = leadPane }

    var current: DiffFile? { files.indices.contains(file) ? files[file] : nil }
}

// MARK: The layout

/// The review's diff over the Lead's tab, across a divider that can be dragged.
final class ReviewSplit: NSSplitView {
    weak var tab: TabSession?
    let review: LeadReview
    let panel = ReviewPanelView()
    private let splitDelegate = Delegate()
    private var observers: [NSObjectProtocol] = []

    init(tab: TabSession) {
        self.tab = tab
        review = ProjectReview.review(for: tab.group?.project?.leadPane ?? tab.focusedPane.paneID)
        super.init(frame: .zero)
        isVertical = false
        dividerStyle = .thin
        delegate = splitDelegate
        panel.host = self
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .solanumProjectsChanged, object: nil, queue: .main) { [weak self] _ in
            self?.refresh(reading: true)
        })
        observers.append(center.addObserver(forName: .solanumConfigChanged, object: nil, queue: .main) { [weak self] _ in
            self?.panel.restyle()
        })
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    override var dividerThickness: CGFloat { DividerBand.thickness }
    override func drawDivider(in rect: NSRect) { DividerBand.drawGrip(in: rect, vertical: false) }

    /// Puts the review in `content`: the diff on top, the tab's view under it.
    func install(in content: NSView) {
        guard let tab else { return }
        let fresh = superview !== content || panel.superview !== self
        if superview !== content {
            removeFromSuperview()
            content.addSubview(self, positioned: .below, relativeTo: nil)
        }
        frame = content.bounds
        autoresizingMask = [.width, .height]
        if panel.superview !== self { insertArrangedSubview(panel, at: 0) }
        if tab.view.superview !== self {
            tab.view.removeFromSuperview()
            addArrangedSubview(tab.view)
        }
        adjustSubviews()
        layoutSubtreeIfNeeded()
        if fresh { setPosition(panelHeight(), ofDividerAt: 0) }
        panel.reload()
        windowRoot(of: content)?.updateCards()
    }

    /// Takes the review out of `content`, leaving the tab's view there as it always is.
    func uninstall(from content: NSView) {
        if let tab, tab.view.superview === self, (tab.owner as? TabColumn)?.activeTab === tab {
            tab.view.removeFromSuperview()
            tab.view.frame = content.bounds
            tab.view.autoresizingMask = [.width, .height]
            content.addSubview(tab.view)
            tab.view.needsLayout = true
        }
        removeFromSuperview()
        windowRoot(of: content)?.updateCards()
    }

    private func windowRoot(of v: NSView?) -> WindowRootView? {
        var v = v
        while let x = v, !(x is WindowRootView) { v = x.superview }
        return v as? WindowRootView
    }

    private final class Delegate: NSObject, NSSplitViewDelegate {
        func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat { max(proposed, 120) }
        func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
            min(proposed, splitView.bounds.height - 140)
        }
        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard let s = notification.object as? ReviewSplit, NSApp.currentEvent?.type == .leftMouseDragged else { return }
            s.panelDragged()
        }
    }

    // MARK: The project

    var tabColumn: TabColumn? { tab?.owner as? TabColumn }
    var leadPane: TerminalView? { tab.flatMap { t in t.panes.first { $0.paneID == t.group?.project?.leadPane } ?? t.focusedPane } }

    /// The project's workers, in their tabs' order.
    var workers: [(tab: TabSession, info: WorkerInfo)] {
        guard let column = tabColumn, let g = tab?.group else { return [] }
        return column.tabs(in: g).compactMap { t in t.worker.map { (t, $0) } }
    }

    func worker(_ name: String) -> (tab: TabSession, info: WorkerInfo)? { workers.first { $0.info.name == name } }

    /// Whether a worker is done with work to review, as the rail says it.
    func isReady(_ name: String) -> Bool { worker(name).map { AgentWords.worker($0.info, $0.tab.focusedPane).ready } ?? false }

    /// The workers ready for review, in their tabs' order, with their files (as read so far; 1 for one not read yet).
    var readyQueue: [(name: String, files: Int)] {
        workers.filter { AgentWords.worker($0.info, $0.tab.focusedPane).ready }.map { ($0.info.name, review.diffs[$0.info.name]?.files.count ?? 1) }
    }

    /// The workers that have changed something, ready or not.
    var changedWorkers: [String] {
        workers.filter { w in
            let l = w.info.live
            return l.added + l.removed + l.commits + l.uncommitted > 0 || review.diffs[w.info.name].map { !$0.files.isEmpty } ?? false
        }.map(\.info.name)
    }

    /// The open worker's lines added and removed: from its diff once read, else what the rail counts.
    var counts: (added: Int, removed: Int)? {
        guard let name = review.worker else { return nil }
        if let d = review.diffs[name] { return ReviewComments.counts(d.files) }
        return worker(name).map { ($0.info.live.added, $0.info.live.removed) }
    }

    // MARK: Actions

    /// The open worker's diff read again if it may have changed; a worker merged or discarded takes its review with it.
    func refresh(reading: Bool = false) {
        guard let tab, ProjectReview.isLead(tab) else { return }
        let names = Set(workers.map(\.info.name))
        if let w = review.worker, !names.contains(w) { return close() }
        for k in review.comments.keys where !names.contains(k) && review.comments[k]?.isEmpty != false { review.comments[k] = nil }
        if reading, let w = review.worker, let live = worker(w)?.info.live, review.diffs[w]?.live != live { loadDiff(w) }
        panel.refresh()
    }

    /// Reads a worker's whole diff (its worktree since its base, or what it changed in the Lead's folder), then `done`.
    func loadDiff(_ name: String, done: (() -> Void)? = nil) {
        guard let w = worker(name)?.info, !review.reading.contains(name) else { return }
        let (script, dir): (String, String?) = w.worktree.map { (ReviewComments.diffScript(base: $0.base), $0.folder) }
            ?? (ReviewComments.sharedDiffScript(claims: w.claims), leadPane?.currentDirectory)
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
                self?.panel.refresh()
                done?()
            }
        }
    }

    /// Opens `name`'s diff, at its first file (`last`: its last).
    func open(_ name: String, last: Bool = false) {
        review.worker = name
        review.loading = true
        review.files = review.diffs[name]?.files ?? []
        review.file = last ? max(0, review.files.count - 1) : 0
        panel.composing = nil
        panel.reload()
        loadDiff(name) { [weak self] in
            guard let self, self.review.worker == name else { return }
            if last { self.review.file = max(0, self.review.files.count - 1) }
            self.panel.reload()
        }
    }

    /// Gives the diff the keyboard (Esc closes the review from there).
    func focusDiff() {
        guard panel.window != nil else { return }
        panel.window?.makeFirstResponder(panel.canvas)
    }

    /// Next (1) or Prev (-1): the worker's next file, else on through the ready workers.
    func step(_ by: Int) {
        guard let name = review.worker else { return }
        // The ready workers, and the one showing even when it isn't ready (opened on its changes while it works), so its
        // own files can be gone through.
        let queue = workers.filter { $0.info.name == name || AgentWords.worker($0.info, $0.tab.focusedPane).ready }
            .map { ($0.info.name, review.diffs[$0.info.name]?.files.count ?? (review.worker == $0.info.name ? review.files.count : 1)) }
        guard let to = ReviewComments.step(queue, from: name, file: review.file, by: by) else { return NSSound.beep() }
        panel.composing = nil
        if to.name == name {
            review.file = to.file
            panel.reload()
        } else {
            open(to.name, last: by < 0)
        }
    }

    /// Closes the review (comments not sent yet are kept), leaving the Lead's tab as it always is.
    func close() {
        let focused = panel.window.map { w in (w.firstResponder as? NSView)?.isDescendant(of: panel) == true } ?? false
        forget()
        if let column = tabColumn { ProjectReview.arrange(column) } else { removeFromSuperview() }
        if focused, let tab, tabColumn?.activeTab === tab { tab.focus() }
    }

    /// The review closed, as it is when its project ends.
    func forget() {
        review.worker = nil
        review.files = []
        review.file = 0
        panel.composing = nil
    }

    /// The diff's height share the divider was dragged to, by window, for the rest of the session.
    static var draggedShare: [ObjectIdentifier: CGFloat] = [:]

    /// How tall the diff opens: where its divider was last dragged in this window, else 45% of the room, and at least a
    /// dozen of its lines; but never so tall the Lead's terminal shows fewer than 8 rows.
    private func panelHeight() -> CGFloat {
        let room = bounds.height - dividerThickness
        let dragged = window.flatMap { Self.draggedShare[ObjectIdentifier($0)] }
        let dozen = ReviewPanelView.headerH + ReviewPanelView.footerH + 12 * ReviewDiffCanvas.rowH + 12
        let want = dragged.map { room * $0 } ?? max(room * 0.45, dozen)
        let lead = leadPane
        let leadMin = (lead.map { $0.padTop + 8 * $0.fonts.cellH + 10 } ?? 160) + (lead?.chatShown == true ? 90 : 0)
        return max(120, min(want, room - leadMin)).rounded()
    }

    /// The user dragged the diff's divider: kept for the next diff opened in this window.
    func panelDragged() {
        guard panel.superview === self, let w = window, bounds.height > 0 else { return }
        Self.draggedShare[ObjectIdentifier(w)] = panel.frame.height / max(1, bounds.height - dividerThickness)
    }

    /// Merges a worker (merge_worker, as the Lead would), telling the Lead; then on to the next ready one.
    func merge(_ name: String) {
        guard let pane = leadPane else { return }
        review.notes[name] = "Merging…"
        panel.refresh()
        let next = ReviewComments.step(readyQueue.filter { $0.name != name }, from: name, file: 0, by: 1)
        Projects.call("merge_worker", ["name": name], for: pane) { [weak self] text, failed in
            guard let self else { return }
            self.review.notes[name] = failed ? "Not merged: " + text : nil
            // Merged: what was waiting to be said about it has nowhere to go.
            if !failed { self.review.comments[name] = nil }
            Projects.tell(pane, "[Solanum] The user pressed Approve & merge on \(name)'s diff in the review. " + (failed ? "It couldn't be merged: " : "") + text)
            if !failed, self.review.worker == name {
                if let n = next { self.open(n.name) } else { self.close() }
            }
            self.refresh(reading: true)
        }
    }

    /// Sends the comments waiting for `name` as one message (tell_worker, as the Lead would), and tells the Lead.
    func sendComments(_ name: String) {
        guard let pane = leadPane, let list = review.comments[name], !list.isEmpty else { return }
        let n = "\(list.count) comment\(list.count == 1 ? "" : "s")"
        review.notes[name] = "Sending \(n)…"
        panel.refresh()
        Projects.call("tell_worker", ["name": name, "message": ReviewComments.message(list)], for: pane) { [weak self] text, failed in
            guard let self else { return }
            if failed {
                self.review.notes[name] = "Not sent: " + text
            } else {
                self.review.comments[name] = nil
                self.review.notes[name] = "Sent \(n)"
                Projects.tell(pane, "[Solanum] The user sent \(name) \(n) on its diff from the review; it's working on them.")
            }
            self.panel.refresh()
        }
    }

    // MARK: Dev

    var devState: String {
        "diff=\(review.worker ?? "-"):\(review.file)/\(review.files.count) ready=\(readyQueue.map(\.name)) "
            + "comments=\(review.comments.mapValues(\.count)) composing=\(panel.composing.map { "\($0.first!)-\($0.last!)" } ?? "-") "
            + "split=\(superview != nil) h=\(Int(bounds.height)) panel.h=\(panel.superview == nil ? 0 : Int(panel.frame.height)) "
            + "focus=\(panel.window.map { w in (w.firstResponder as? NSView)?.isDescendant(of: panel) == true } ?? false)"
    }
}

// MARK: A word that there's nothing to review

/// "No worker has changes to review yet", at the top of the Lead's column for a few seconds.
private final class ReviewToast: PageCanvas {
    private let said: String
    private static let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)

    init(_ said: String) {
        self.said = said
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func show(_ said: String, in column: TabColumn) {
        // Over the window (not in the column's content, where every view is a card).
        guard let root = column.owner?.window?.contentView else { return }
        root.subviews.compactMap { $0 as? ReviewToast }.forEach { $0.removeFromSuperview() }
        let t = ReviewToast(said)
        let at = root.convert(column.content.bounds, from: column.content)
        let w = PageCanvas.textWidth(said, font) + 32, h: CGFloat = 34
        t.frame = NSRect(x: (at.midX - w / 2).rounded(), y: root.isFlipped ? at.minY + 14 : at.maxY - 14 - h, width: w, height: h)
        root.addSubview(t, positioned: .above, relativeTo: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak t] in
            guard let t else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; t.animator().alphaValue = 0 }, completionHandler: { t.removeFromSuperview() })
        }
    }

    override func render() -> CGFloat {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        fill(r, th.background.mix(th.isDark ? .white : .black, th.isDark ? 0.08 : 0.03).withAlphaComponent(0.97), radius: 10)
        stroke(r, th.foreground.withAlphaComponent(th.isDark ? 0.14 : 0.16), radius: 10)
        text(said, Self.font, th.foreground, x: 0, y: (bounds.height - 16) / 2, width: bounds.width, align: .center)
        return bounds.height
    }
}
