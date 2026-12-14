import AppKit

// The review of a project's workers, in its Lead's files-changed panel (PromptChangesPanel.swift draws it). On a Lead's
// tab the files-changed pill (and the edge strip's files bar, which stands for it) speaks for the workers' work not yet
// merged: how many files, and the lines added and removed, across them. Its panel lists that work worker by worker,
// ready ones first: each with its chip in its state's color, its branch, +N −M, "Ready to review" or "Working",
// Approve & merge, and Send N comments once there are some; then its files, each unfolding into its diff. A click on a
// diff's line (Shift-click for the lines between) leaves a comment for that worker; they go to it as one message.
//
// It opens from the rail's "Review N ready" and a worker's "Review Its Changes" (both post solanumReviewProject), the
// edge strip's files bar on a Lead, View › Review (⌃⌘M) and the palette's "Projects: Review": unfolded on the first
// ready worker (from a worker's tab or menu, on that worker). With no workers, or nothing unmerged, the Lead's pill is
// its own latest prompt's changes, as any pane's is.

enum ProjectReview {
    /// Each Lead's review (the diffs read for its workers, the comments waiting to go), by its pane.
    private static var reviews: [String: LeadReview] = [:]

    static func review(for leadPane: String) -> LeadReview {
        _ = setUp
        if let r = reviews[leadPane] { return r }
        let r = LeadReview(leadPane: leadPane)
        reviews[leadPane] = r
        return r
    }

    /// A tab's project Lead, when it's one.
    static func isLead(_ tab: TabSession) -> Bool { tab.group?.project?.lead === tab }

    /// The pane in a Lead's tab its project's Lead runs in.
    static func leadPane(of lead: TabSession) -> TerminalView? {
        lead.panes.first { $0.paneID == lead.group?.project?.leadPane } ?? (isLead(lead) ? lead.focusedPane : nil)
    }

    /// The Lead's panel is open on its workers' work.
    static func isOpen(_ tab: TabSession) -> Bool {
        guard isLead(tab), let pc = leadPane(of: tab)?.promptChanges else { return false }
        return pc.expanded && pc.reviewing
    }

    /// Opens the Lead's files-changed panel on its workers' work, its tab brought to the front: unfolded on `worker`, else
    /// on the first ready worker, else the first listed. With nothing to review, a beep and a word saying so. Whether it
    /// opened.
    @discardableResult
    static func open(_ lead: TabSession, worker: String? = nil) -> Bool {
        guard isLead(lead), let column = lead.owner as? TabColumn, let pane = leadPane(of: lead) else { NSSound.beep(); return false }
        let r = review(for: pane.paneID)
        guard Config.shared.showFilesChangedPill, !r.listed.isEmpty else {
            NSSound.beep()
            ReviewToast.show(r.workers.isEmpty ? "No workers to review" : "No worker has changes to review yet", in: column)
            return false
        }
        column.owner?.focus(column)
        if let i = column.tabs.firstIndex(of: lead), column.activeTab !== lead { column.select(index: i) }
        let pc = pane.leadPromptChanges()
        // After the tab takes focus (select gives it to the Lead's pane once now and once just after).
        DispatchQueue.main.async { pc.openReview(worker: worker) }
        return true
    }

    /// View › Review (⌃⌘M) and the palette: from a Lead, folds its panel if it's open on the workers' work, else opens
    /// it; from a worker's tab, its Lead's panel unfolded on that worker.
    static func toggle(in wc: TerminalWindowController?) {
        guard let tab = wc?.activeTab, let lead = tab.group?.project?.lead else { return NSSound.beep() }
        if lead === tab, isOpen(lead) { return leadPane(of: lead)?.promptChanges?.collapse() ?? () }
        open(lead, worker: tab.worker?.name)
    }

    /// Starts following the projects (from the first tab shown): the rail's Review button, and each Lead's pill keeping
    /// up with its workers.
    static func watch() { _ = setUp }

    private static let setUp: Void = {
        let center = NotificationCenter.default
        center.addObserver(forName: Notification.Name("solanumReviewProject"), object: nil, queue: .main) { n in
            guard let tab = (n.object as? TerminalView)?.tab ?? (n.object as? TabSession), let lead = tab.group?.project?.lead else { return }
            open(lead, worker: tab.worker?.name)
            // Taken: the rail's Review button then leaves the Git Changes page alone.
            (n.userInfo?["handled"] as? NSMutableDictionary)?["handled"] = true
        }
        center.addObserver(forName: .solanumProjectsChanged, object: nil, queue: .main) { _ in
            // Each Lead's pill and panel follow its workers; a project that ended takes its review with it.
            let leads = Projects.allPanes.filter { p in p.tab?.group?.project?.leadPane == p.paneID }
            let ids = Set(leads.map(\.paneID))
            for k in reviews.keys where !ids.contains(k) { reviews[k] = nil }
            for p in leads {
                let r = review(for: p.paneID)
                r.refresh()
                // A Lead gets its pill once a worker has something to show, whether or not Claude Code shows there yet.
                if p.promptChanges != nil || !r.listed.isEmpty { p.leadPromptChanges().leadChanged() }
            }
        }
    }()

    // MARK: Dev

    /// Snapshot actions: review-open (⌃⌘M), review-rail (the rail's "Review N ready"), review-diff:<worker> (a worker's
    /// "Review Its Changes"), review-line:<row>[:shift] (a click on the row'th diff line shown), review-type:<text>,
    /// review-comment (keeps what's typed), review-press:<hit id> (merge.<worker>, send.<worker>, file.<worker>:<path>,
    /// own…), review-esc, print-review.
    static func devAction(_ action: String, in c: TerminalWindowController) {
        func say(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
        let lead = c.activeTab.flatMap { $0.group?.project?.lead }
        let pane = lead.flatMap(leadPane)
        let pc = pane?.promptChanges
        let arg = action.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        switch action.split(separator: ":").first.map(String.init) ?? action {
        case "review-open": toggle(in: c)
        case "review-rail":
            guard let pane else { return say("review: no Lead here") }
            let asked = NSMutableDictionary()
            NotificationCenter.default.post(name: Notification.Name("solanumReviewProject"), object: pane, userInfo: ["handled": asked])
            say("review: rail handled=\(asked["handled"] as? Bool ?? false)")
        case "review-diff":
            guard let t = c.allTabs.first(where: { $0.worker?.name == arg }) else { return say("review: no worker \(arg)") }
            NotificationCenter.default.post(name: Notification.Name("solanumReviewProject"), object: t.focusedPane)
        case "review-line":
            let f = arg.split(separator: ":")
            guard let pc, let row = f.first.flatMap({ Int($0) }) else { return say("review: no panel") }
            say("review: \(pc.devClickRow(row, shift: f.count > 1))")
        case "review-type": pc?.devType(arg.replacingOccurrences(of: "\\n", with: "\n"))
        case "review-comment": pc?.devSaveComment()
        case "review-press":
            guard let pc, pc.expanded else { return say("review: not showing") }
            if !pc.devCanvas.devPress(arg) { say("review: no button \(arg) among \(pc.devCanvas.hits.map(\.id))") }
        case "review-esc":
            // Esc, to whatever has focus.
            guard let w = c.window, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                             context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)
            else { return }
            w.firstResponder?.keyDown(with: e)
        case "print-review":
            let r = pane.map { review(for: $0.paneID) }
            say("review: open=\(lead.map(isOpen) ?? false) pill=\(pc?.devPillState ?? "-") " + (r?.devState ?? "-") + " " + (pc?.devReviewState ?? ""))
        default: say("review: unknown \(action)")
        }
    }
}

extension TerminalWindowController {
    /// View › Review (⌃⌘M).
    @objc func toggleReview(_ sender: Any?) { ProjectReview.toggle(in: self) }
}

// MARK: A Lead's review

/// A Lead's review: its workers' diffs as last read, the comments waiting to go to each, and what just happened to each
/// ("Merging…", "Sent 2 comments").
final class LeadReview {
    let leadPane: String
    /// Comments waiting to be sent, by worker (kept while the panel's folded).
    var comments: [String: [ReviewComment]] = [:]
    /// Each worker's diff as last read, with its live facts then (read again when they change).
    private(set) var diffs: [String: (live: WorkerInfo.Live, files: [DiffFile])] = [:]
    /// What just happened, by worker, shown under its name.
    private(set) var notes: [String: String] = [:]
    /// Diffs being read now.
    private var reading: Set<String> = []
    /// Whether the panel's open on it (its diffs are read then, and read again as the workers change).
    var watching = false
    /// Something changed: the pill and panel redraw.
    var onChange: (() -> Void)?

    init(leadPane: String) { self.leadPane = leadPane }

    var pane: TerminalView? { Projects.allPanes.first { $0.paneID == leadPane } }

    /// One of the Lead's workers, as the panel lists it.
    struct Worker {
        let tab: TabSession
        let info: WorkerInfo
        var name: String { info.name }
        /// Done, with work to review (as the rail says it).
        let ready: Bool
        /// Its chip's color: a ready worker's green, else its state's.
        let color: NSColor
        let files: Int
        let added: Int
        let removed: Int
    }

    /// The project's workers, in their tabs' order, across the windows.
    var workers: [Worker] {
        guard let g = pane?.tab?.group else { return [] }
        return ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs).filter { $0.group === g }.compactMap { t in
            guard let w = t.worker else { return nil }
            let said = AgentWords.worker(w, t.focusedPane)
            // Its diff once read (and still current), else what the rail counts.
            let (files, added, removed): (Int, Int, Int)
            if let d = diffs[w.name], Self.same(d.live, w.live) {
                let c = ReviewComments.counts(d.files)
                (files, added, removed) = (d.files.count, c.added, c.removed)
            } else {
                let l = w.live
                (files, added, removed) = (l.added + l.removed > 0 ? max(l.files, 1) : l.files, l.added, l.removed)
            }
            return Worker(tab: t, info: w, ready: said.ready, color: said.ready ? AgentStatus.done.color : said.color, files: files, added: added, removed: removed)
        }
    }

    /// The workers listed: ready ones first, then working ones; none that hasn't changed anything.
    var listed: [Worker] { ReviewComments.listed(workers, ready: \.ready, changed: { $0.files > 0 || $0.added + $0.removed > 0 }) }

    /// What the pill and the edge strip's bar count: the listed workers' files and lines, added up; nil with none.
    var tally: (files: Int, added: Int, removed: Int)? {
        let l = listed
        guard !l.isEmpty else { return nil }
        return (l.map(\.files).reduce(0, +), l.map(\.added).reduce(0, +), l.map(\.removed).reduce(0, +))
    }

    /// Whether a worker's work is as it was (what it's doing now aside, which changes with every tool call).
    private static func same(_ a: WorkerInfo.Live, _ b: WorkerInfo.Live) -> Bool {
        (a.added, a.removed, a.commits, a.uncommitted, a.files) == (b.added, b.removed, b.commits, b.uncommitted, b.files)
    }

    /// A worker's diff, once read.
    func files(_ name: String) -> [DiffFile]? { diffs[name]?.files }

    func isReading(_ name: String) -> Bool { reading.contains(name) }

    func note(_ name: String) -> String? { notes[name] }

    /// The workers changed: comments for one gone are let go, and while the panel's open, each listed worker's diff is
    /// read again if it may have changed.
    func refresh() {
        let all = workers
        let names = Set(all.map(\.name))
        for k in comments.keys where !names.contains(k) { comments[k] = nil }
        for k in diffs.keys where !names.contains(k) { diffs[k] = nil }
        for k in notes.keys where !names.contains(k) { notes[k] = nil }
        if watching {
            for w in ReviewComments.listed(all, ready: \.ready, changed: { $0.files > 0 || $0.added + $0.removed > 0 })
            where diffs[w.name].map({ !Self.same($0.live, w.info.live) }) ?? true {
                loadDiff(w.name)
            }
        }
    }

    /// Reads a worker's whole diff (its worktree since its base, or what it changed in the Lead's folder).
    func loadDiff(_ name: String) {
        guard let w = workers.first(where: { $0.name == name })?.info, !reading.contains(name) else { return }
        let (script, dir): (String, String?) = w.worktree.map { (ReviewComments.diffScript(base: $0.base), $0.folder) }
            ?? (ReviewComments.sharedDiffScript(claims: w.claims), pane?.currentDirectory)
        guard let dir else { return }
        reading.insert(name)
        let live = w.live
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let files = ReviewComments.files(Projects.sh(script, in: dir, timeout: 30).out)
            DispatchQueue.main.async {
                guard let self else { return }
                self.reading.remove(name)
                self.diffs[name] = (live, files)
                self.onChange?()
            }
        }
    }

    /// Where a worker's file is on disk.
    func absolute(_ name: String, _ path: String) -> String? {
        guard let w = workers.first(where: { $0.name == name })?.info else { return nil }
        let base = w.worktree?.folder ?? pane?.currentDirectory
        return base.map { $0 + "/" + path }
    }

    /// Approve & merge: merges a worker (merge_worker, as the Lead would, with its checks), telling the Lead how it went.
    func merge(_ name: String) {
        guard let pane else { return }
        notes[name] = "Merging…"
        onChange?()
        Projects.call("merge_worker", ["name": name], for: pane) { [weak self] text, failed in
            guard let self else { return }
            self.notes[name] = failed ? "Not merged: " + text : nil
            // Merged: what was waiting to be said about it has nowhere to go.
            if !failed { self.comments[name] = nil }
            Projects.tell(pane, "[Solanum] The user pressed Approve & merge on \(name)'s changes in the files-changed panel. " + (failed ? "It couldn't be merged: " : "") + text)
            self.refresh()
            self.onChange?()
        }
    }

    /// Sends the comments waiting for `name` as one message (tell_worker, as the Lead would), and tells the Lead.
    func sendComments(_ name: String) {
        guard let pane, let list = comments[name], !list.isEmpty else { return }
        let n = "\(list.count) comment\(list.count == 1 ? "" : "s")"
        notes[name] = "Sending \(n)…"
        onChange?()
        Projects.call("tell_worker", ["name": name, "message": ReviewComments.message(list)], for: pane) { [weak self] text, failed in
            guard let self else { return }
            if failed {
                self.notes[name] = "Not sent: " + text
            } else {
                self.comments[name] = nil
                self.notes[name] = "Sent \(n)"
                Projects.tell(pane, "[Solanum] The user sent \(name) \(n) on its changes from the files-changed panel; it's working on them.")
            }
            self.onChange?()
        }
    }

    var devState: String {
        "listed=\(listed.map { "\($0.name)(\($0.ready ? "ready" : "working") \($0.files)f +\($0.added) −\($0.removed))" }) "
            + "tally=\(tally.map { "\($0.files)f +\($0.added) −\($0.removed)" } ?? "-") read=\(diffs.mapValues { $0.files.map(\.path) }) "
            + "comments=\(comments.mapValues(\.count)) notes=\(notes)"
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

// MARK: Where a comment's typed

/// Where a comment's written, in the panel under the lines it's on: Return keeps it, Shift-Return starts a new line, Esc
/// lets it go.
final class ReviewCommentField: NSTextField, NSTextFieldDelegate {
    var onSave: (() -> Void)?
    var onCancel: (() -> Void)?

    init() {
        super.init(frame: .zero)
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = false
        maximumNumberOfLines = 0
        cell?.wraps = true
        cell?.isScrollable = false
        delegate = self
        restyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    func restyle() {
        let th = Config.shared.theme
        font = .systemFont(ofSize: 12.5)
        textColor = th.foreground
        if let p = placeholderString {
            placeholderAttributedString = NSAttributedString(string: p, attributes: [.font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: th.dimText])
        }
    }

    override var placeholderString: String? {
        didSet { if placeholderString != nil, placeholderAttributedString?.string != placeholderString { restyle() } }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                onSave?()
            }
            return true
        }
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            onCancel?()
            return true
        }
        return false
    }
}
