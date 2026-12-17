import CCanvas
import Foundation
import WinSDK

// The pill and panel of "Files changed this prompt", as on the Mac: over the focused tab when it runs Claude Code on
// this PC, a frosted pill in the terminal's top right ("3 files changed +42 −7") once a prompt has changed a file;
// clicking it grows it into a frosted panel there listing the files, each unfolding to its diff. ‹ › (or ← →) step back
// through earlier prompts' changes, Whole chat adds them all up, Ask starts a question to Claude naming the files and
// where they changed. A click outside, Esc or ✕ shrinks it back into the pill. What changed is PromptChangesTracker's.
// On a project's Lead with work of its workers not merged yet, the pill counts that work and the panel reviews it, worker
// by worker: a click on a diff's line leaves a comment for its worker, sent as one message, and Approve & merge merges
// it (ProjectReviewWindows.swift).

final class PromptChangesPanel {
    /// The window's: redraw, open a file above a tab's terminal, and keep frames coming while something moves.
    var invalidate: () -> Void = {}
    var openFile: (TerminalPane, String) -> Void = { _, _ in }
    var animate: () -> Void = {}

    /// The tab it's showing.
    private(set) weak var pane: TerminalPane?
    var tracker: PromptChangesTracker? { testTracker ?? pane?.promptChanges }
    /// For drawing off screen (--prompt-changes): a tracker of its own, with no tab.
    var testTracker: PromptChangesTracker?

    enum Showing: Equatable { case following, prompt(String), chat }
    private(set) var showing: Showing = .following
    private(set) var expanded = false

    init() { ProjectReview.watch() }

    // MARK: A Lead's review

    /// On a project's Lead: its review of the workers' work (ProjectReviewWindows.swift).
    var review: LeadReview? { pane.flatMap(review(of:)) }

    private func review(of pane: TerminalPane) -> LeadReview? {
        guard testTracker == nil, ProjectReview.isLead(pane) else { return nil }
        let r = ProjectReview.review(for: pane)
        r.onChange = { [weak self] in self?.leadChanged() }
        return r
    }

    /// The Lead's own prompt's changes, asked for in the panel instead of its workers' (until it folds).
    private var ownChanges = false
    /// The panel shows the workers' work: on a Lead with some not merged, unless its own changes were asked for.
    var reviewing: Bool { !ownChanges && pillIsWork }
    /// On a Lead, its workers' work not yet merged, added up; nil with none.
    private func workTally(_ pane: TerminalPane?) -> ReviewState.Counts? {
        guard AppSettings.shared.filesChangedPill, let pane else { return nil }
        return review(of: pane)?.tally
    }
    /// The pill counts the Lead's workers' work.
    var pillIsWork: Bool { workTally(pane) != nil }

    /// What the pill counts: on a Lead, its workers' work not yet merged; else the latest prompt's changes.
    var pillCounts: ReviewState.Counts {
        if let t = workTally(pane) { return t }
        let f = tracker?.files ?? []
        return (f.count, f.map(\.added).reduce(0, +), f.map(\.removed).reduce(0, +))
    }

    /// What the edge strip's files bar counts over `pane` (it stands for the pill): its latest prompt's files, or on a
    /// Lead its workers' work, as that many files with their lines; nil when the pill wouldn't show.
    func stripFiles(over pane: TerminalPane) -> [ChangedFile]? {
        guard shows(over: pane) else { return nil }
        guard let t = workTally(pane) else { return pane.promptChanges.files }
        return (0..<max(t.files, 1)).map { i in ChangedFile(path: "\(i)", added: i == 0 ? t.added : 0, removed: i == 0 ? t.removed : 0) }
    }

    /// The Lead's workers changed (or a diff was read): the pill, and the panel if it's open.
    func leadChanged() {
        if expanded {
            if !(pane.map(shows) ?? false) { collapse(animated: false) } else { changed(); reviewChanged() }
        }
        invalidate()
    }

    /// Opens the panel on the Lead's workers' work, scrolled to `worker` (else the first ready one, else the first).
    func openReview(on lead: TerminalPane, worker: String?) {
        follow(lead)
        guard let r = review else { return }
        ownChanges = false
        let listed = r.listed
        let target = worker.flatMap { n in listed.contains { $0.name == n } ? n : nil } ?? listed.first?.name
        if expanded { changed() } else { expand(keeping: true) }
        unfold(worker: target)
    }

    /// The panel's switch between the workers' work and the Lead's own prompt's changes.
    func toggleOwn() {
        ownChanges.toggle()
        changed()
    }

    /// Opens a worker's changed file above the Lead's terminal.
    func openWorkerFile(_ name: String, _ path: String) {
        guard let pane, let file = review?.absolute(name, path) else { return }
        collapse()
        openFile(pane, file)
    }

    // MARK: What's shown

    struct Shown {
        let title: String
        let prompt: AgentPrompt?
        let files: [ChangedFile]
        let fromGit: Bool
        let key: String
        let promptID: String?
        let step: (Int, Int)?
        let scope: String
    }

    private var steps: [PromptChangesTracker.Entry] { tracker?.entries.filter { !$0.files.isEmpty } ?? [] }

    var shown: Shown {
        guard let t = tracker else { return Shown(title: "This prompt", prompt: nil, files: [], fromGit: false, key: "-", promptID: nil, step: nil, scope: "for my last prompt") }
        if showing == .chat {
            return Shown(title: "This whole chat", prompt: nil, files: t.chatFiles, fromGit: t.chatFromGit, key: "chat", promptID: nil, step: nil, scope: "in this chat")
        }
        var entry = t.pillEntry
        if case .prompt(let id) = showing, let e = t.entries.first(where: { $0.prompt.id == id }) { entry = e }
        guard let e = entry else {
            return Shown(title: "This prompt", prompt: nil, files: [], fromGit: false, key: "-", promptID: nil, step: nil, scope: "for my last prompt")
        }
        let ago = (t.entries.count - 1) - (t.entries.firstIndex(of: e) ?? (t.entries.count - 1))
        let title = ago == 0 ? "This prompt" : ago == 1 ? "The prompt before" : "\(ago) prompts ago"
        let place = steps.firstIndex(of: e).map { ($0 + 1, steps.count) }
        let words = e.prompt.text.replacingOccurrences(of: "\n", with: " ")
        let scope = ago == 0 ? "for my last prompt" : "for my prompt “\(words.count > 50 ? String(words.prefix(48)) + "…" : words)”"
        return Shown(title: title, prompt: e.prompt, files: e.files, fromGit: e.fromGit, key: "p:" + e.prompt.id, promptID: e.prompt.id, step: place, scope: scope)
    }

    /// Whether the pill (or panel) shows over `pane`: Claude Code running in it on this PC, a prompt that changed something,
    /// the pill on in Settings, and the terminal showing.
    /// On a Lead, its workers' work not merged yet is enough.
    func shows(over pane: TerminalPane) -> Bool {
        guard AppSettings.shared.filesChangedPill, pane.showsTerminal || pane.editors.isEmpty else { return false }
        return ownShows(pane) || workTally(pane) != nil
    }

    /// The tab's own latest prompt changed something, with Claude Code running in it on this PC.
    private func ownShows(_ pane: TerminalPane) -> Bool {
        pane.agent?.kind == .claude && pane.sshArguments == nil && !pane.promptChanges.files.isEmpty
    }

    /// The tab whose changes show: the focused one. Another tab focused folds the panel.
    func follow(_ pane: TerminalPane?) {
        guard pane !== self.pane else { return }
        if expanded { collapse(animated: false) }
        self.pane = pane
        showing = .following
        ownChanges = false
        forget(except: [], key: nil)
    }

    /// The tracker's said something changed.
    func trackerChanged(_ from: PromptChangesTracker) {
        guard from === tracker else { return }
        let s = shown
        forget(except: Set(s.files.map(\.path)), key: s.key)
        if expanded, !(pane.map(shows) ?? false) { collapse(animated: false) }
        invalidate()
    }

    /// Opens the panel at a prompt's changes (the chip on its box in the terminal).
    func show(prompt id: String, in pane: TerminalPane) {
        follow(pane)
        showing = id == tracker?.pillEntry?.prompt.id ? .following : .prompt(id)
        // On a Lead, its own prompt's, not its workers'.
        ownChanges = review != nil
        if expanded { changed() } else { expand(keeping: true) }
    }

    func step(_ by: Int) {
        let list = steps
        guard !reviewing, showing != .chat, let p = shown.promptID, let i = list.firstIndex(where: { $0.prompt.id == p }) else { return }
        let j = i + by
        guard list.indices.contains(j) else { return }
        showing = j == list.count - 1 ? .following : .prompt(list[j].prompt.id)
        changed()
    }

    func toggleChat() {
        showing = showing == .chat ? .following : .chat
        changed()
    }

    private func changed() {
        if reviewing, let r = review {
            let keys = r.listed.flatMap { w in (r.files(w.name) ?? []).map { ReviewComments.key(w.name, $0.path) } }
            forget(except: Set(keys), key: "review")
        } else {
            let s = shown
            forget(except: Set(s.files.map(\.path)), key: s.key)
        }
        invalidate()
    }

    // MARK: Growing and shrinking

    /// The pill grows into the panel (and shrinks back): since when, which way, and the panel's picture meanwhile.
    private var morph: (start: Date, opening: Bool)?
    private static let growTime = 0.3, shrinkTime = 0.22
    private var picture: Int32 = -1
    private var pictureCanvas: Canvas?
    private var pictureSize: (Float, Float) = (0, 0)
    private var needsPicture = false

    var isAnimating: Bool { morph != nil || !moving.isEmpty }

    var onExpand: () -> Void = {}

    /// On a Lead with its workers' work (from the pill or the edge strip), on the first ready worker.
    func expand(keeping: Bool = false) {
        guard !expanded, let pane, shows(over: pane) else { return }
        if !keeping, pillIsWork { return openReview(on: pane, worker: nil) }
        onExpand()
        expanded = true
        if !keeping { showing = .following; ownChanges = false }
        changed()
        scrollY = 0
        morph = (Date(), true)
        needsPicture = true
        prefetch()
        animate()
        invalidate()
    }

    func collapse(animated: Bool = true) {
        guard expanded else { return }
        expanded = false
        anchor = nil
        focus = nil
        review?.watching = false
        // A comment being written is let go (those kept stay with the review).
        composing = nil
        unfoldWorker = nil
        if animated {
            morph = (Date(), false)
            needsPicture = true
            animate()
        } else {
            morph = nil
        }
        invalidate()
    }

    // MARK: Folding files

    private var open: Set<String> = []
    private var diffs: [String: DiffFile] = [:]
    private var loading: Set<String> = []
    private var forKey: String?
    private var moving: [String: (from: Float, to: Float, start: Date)] = [:]
    private var openOnLoad: Set<String> = []
    private static let foldTime = 0.22

    private func forget(except paths: Set<String>, key: String?) {
        if key != forKey { open = []; forKey = key; anchor = nil; focus = nil; moving = [:]; openOnLoad = []; scrollX = [:]; scrollY = 0; composing = nil }
        open = open.intersection(paths)
        diffs = diffs.filter { paths.contains($0.key) }
        prefetch()
    }

    private func openness(_ path: String) -> Float {
        guard let m = moving[path] else { return open.contains(path) && diffFor(path) != nil ? 1 : 0 }
        let t = Float(min(1, max(0, Date().timeIntervalSince(m.start) / Self.foldTime)))
        let eased = 1 - pow(1 - t, 3)
        return m.from + (m.to - m.from) * eased
    }

    private func setOpen(_ path: String, _ on: Bool) {
        let from = openness(path)
        if on {
            open.insert(path)
            guard diffFor(path) != nil else {
                openOnLoad.insert(path)
                return load(path)
            }
        } else {
            open.remove(path)
            openOnLoad.remove(path)
        }
        move(path, from: from, to: on ? 1 : 0)
    }

    private func move(_ path: String, from: Float, to: Float) {
        moving[path] = (from, to, Date())
        animate()
        invalidate()
    }

    private var prefetching = false
    private func prefetch() {
        guard expanded else { return }
        // A Lead's review: each worker's whole diff, read again as it changes.
        if reviewing, let r = review {
            r.watching = true
            r.refresh()
            return
        }
        guard !prefetching, let t = tracker else { return }
        prefetching = true
        let key = shown.key
        t.diffs(prompt: shown.promptID) { [weak self] all in
            guard let self else { return }
            self.prefetching = false
            guard self.shown.key == key else { return }
            for (path, d) in all { self.diffs[path] = d }
            for path in self.openOnLoad where all[path] != nil && self.open.contains(path) { self.move(path, from: 0, to: 1) }
            self.openOnLoad.subtract(all.keys)
            self.invalidate()
        }
    }

    private func load(_ path: String) {
        if let (name, _) = reviewKey(path) { return review?.loadDiff(name) ?? () }
        guard let t = tracker, !loading.contains(path) else { return }
        loading.insert(path)
        t.diff(path, prompt: shown.promptID) { [weak self] f in
            guard let self else { return }
            self.loading.remove(path)
            if let f { self.diffs[path] = f }
            if self.openOnLoad.remove(path) != nil, f != nil, self.open.contains(path) { self.move(path, from: 0, to: 1) }
            self.invalidate()
        }
    }

    /// From the window's animation timer. True while there's more to show.
    func tick() -> Bool {
        let now = Date()
        moving = moving.filter { now.timeIntervalSince($0.value.start) < Self.foldTime }
        if let m = morph, now.timeIntervalSince(m.start) >= (m.opening ? Self.growTime : Self.shrinkTime) {
            morph = nil
            freePicture()
        }
        return isAnimating
    }

    // MARK: Asking and opening

    var agentName: String { pane?.agent?.kind.name ?? "Claude" }

    /// A line naming the files and where they changed, in Claude's input box for you to finish (not sent).
    func ask(about paths: [String]? = nil) {
        guard let pane, let t = tracker else { return }
        let s = shown
        let files = s.files.filter { paths?.contains($0.path) ?? true }
        guard !files.isEmpty else { return }
        var got: [String: DiffFile] = [:]
        var left = files.filter { !$0.binary }.count
        let finish = { [weak self, weak pane] in
            guard let pane else { return }
            let text = PromptChanges.ask(about: files.map { ($0, got[$0.path]) }, scope: s.scope)
            self?.lastAsk = text
            self?.collapse()
            pane.sendToChat(text)
        }
        if left == 0 { return finish() }
        for f in files where !f.binary {
            t.diff(f.path, prompt: s.promptID) { d in
                if let d { got[f.path] = d }
                left -= 1
                if left == 0 { finish() }
            }
        }
    }

    /// For tests: the last line Ask started.
    private(set) var lastAsk: String?

    func openFile(_ path: String) {
        guard let pane, let t = tracker else { return }
        collapse()
        openFile(pane, t.absolute(path))
    }

    // MARK: Layout

    private static let pillHeight: Float = 30
    private var hits: [(rect: UIRect, id: String, run: (() -> Void)?)] = []
    private(set) var hover: String?
    private var panelRect: UIRect?
    private var pillRect: UIRect?
    private var diffAreas: [(path: String, rect: UIRect)] = []

    /// The strip down the terminal's right that its scrollbar takes: the pill and panel end where it starts.
    static let barStrip: Float = 14

    private func pillWidth(_ p: PanelPaint) -> Float {
        let c = counts
        return 34 * p.scale + p.width(pillLabel, pixels: 12, semibold: true) + 10 * p.scale + p.width(c.0, pixels: 11.5, semibold: true)
            + 6 * p.scale + p.width(c.1, pixels: 11.5, semibold: true) + 14 * p.scale
    }
    private var pillLabel: String {
        let n = pillCounts.files
        return n == 1 ? "1 file changed" : "\(n) files changed"
    }
    private var counts: (String, String) {
        let c = pillCounts
        return ("+\(c.added)", "−\(c.removed)")
    }

    /// How far down the terminal the pill starts: under the window's agents pill when that's over the same terminal.
    var below: Float = 0

    func pillFrame(in area: UIRect, _ p: PanelPaint) -> UIRect {
        let s = p.scale, inset = 10 * s + below, right = Self.barStrip * s
        let w = min(pillWidth(p), area.width - inset - right)
        return UIRect(x: (area.maxX - w - right).rounded(), y: (area.y + inset).rounded(), width: w.rounded(), height: (Self.pillHeight * s).rounded())
    }

    private func panelFrame(in area: UIRect, _ p: PanelPaint) -> UIRect {
        let s = p.scale, inset = 10 * s + below, right = Self.barStrip * s
        // The workers' work is wider: a worker's name, branch and buttons on one line, and its diffs.
        let w = min((reviewing ? 580 : 560) * s, max(320 * s, area.width * 0.5), area.width - inset - right)
        let content = render(p, width: w, top: 0, measuring: true)
        let h = max(120 * s, min(content, area.height - inset - 10 * s))
        return UIRect(x: (area.maxX - w - right).rounded(), y: (area.y + inset).rounded(), width: w.rounded(), height: h.rounded())
    }

    /// How far down the panel's list is scrolled, and how far it can go.
    private var scrollY: Float = 0
    private var scrollMaxY: Float = 0

    // MARK: Drawing

    /// Over `pane`'s terminal (`area`), after it's drawn.
    func draw(over pane: TerminalPane, area: UIRect, canvas: Canvas, scale s: Float) {
        hits = []
        diffAreas = []
        rows = []
        pillRect = nil
        panelRect = nil
        let p = PanelPaint(canvas: canvas, scale: s)
        guard pane === self.pane, shows(over: pane) || morph != nil else { return }
        drawContents(area: area, p)
    }

    /// Not drawn this frame (its pill is on the edge strip, the panel closed): no spot of it takes the mouse.
    func notShown() {
        hits = []
        diffAreas = []
        rows = []
        pillRect = nil
        panelRect = nil
    }

    /// Off screen, with `testTracker`: the pill, or the panel with `open` unfolded.
    func drawForTest(area: UIRect, canvas: Canvas, scale s: Float, expand: Bool, open paths: [String] = []) {
        hits = []
        diffAreas = []
        rows = []
        if expand && !expanded {
            expanded = true
            prefetch()
            for path in paths { setOpen(path, true) }
            moving = [:]
        }
        drawContents(area: area, PanelPaint(canvas: canvas, scale: s))
    }

    private func drawContents(area: UIRect, _ p: PanelPaint) {
        let s = p.scale, canvas = p.canvas
        let pill = pillFrame(in: area, p)
        // The panel's size means laying out all it shows: only while it's open, or growing or shrinking.
        if let m = morph {
            let panel = panelFrame(in: area, p)
            // The panel's picture, from the pill's size and place to its own (or back), on a frosted card that does the same.
            let span = m.opening ? Self.growTime : Self.shrinkTime
            let t = Float(min(1, Date().timeIntervalSince(m.start) / span))
            let e = m.opening ? 1 - pow(1 - t, 3) : t * t
            let k = m.opening ? e : 1 - e
            let r = UIRect(x: pill.x + (panel.x - pill.x) * k, y: pill.y + (panel.y - pill.y) * k,
                           width: pill.width + (panel.width - pill.width) * k, height: pill.height + (panel.height - pill.height) * k)
            card(p, r)
            if needsPicture || sol_canvas_layer_alive(canvas.raw, picture) == 0 || pictureCanvas !== canvas { makePicture(p, panel) }
            // The pill shows through at the start of growing and the end of shrinking.
            let pillAlpha = max(0, 1 - k * 4)
            if pillAlpha > 0 { drawPill(p, pill: r, alpha: pillAlpha) }
            if picture >= 0 { sol_canvas_layer_draw(canvas.raw, picture, r.x, r.y, r.width, r.height, min(1, k * 2)) }
            return
        }
        if expanded {
            let panel = panelFrame(in: area, p)
            panelRect = panel
            card(p, panel)
            sol_canvas_push_clip(canvas.raw, panel.x, panel.y, panel.width, panel.height)
            let full = render(p, width: panel.width, top: panel.y - scrollY, x0: panel.x, measuring: false, clip: panel)
            sol_canvas_pop_clip(canvas.raw)
            scrollMaxY = max(0, full - panel.height)
            // Opened on a worker: its group at the top, once its diff's here. A comment being started: its box in view.
            if let name = scrollToGroup, let top = groupTops[name] {
                scrollToGroup = nil
                scrollY = min(max(0, top - 6 * s), scrollMaxY)
                invalidate()
            } else if revealComposer, let (top, bottom) = composerSpan {
                revealComposer = false
                let margin = 40 * s
                if bottom + margin > scrollY + panel.height { scrollY = min(scrollMaxY, bottom + margin - panel.height) }
                if top - margin < scrollY { scrollY = max(0, top - margin) }
                invalidate()
            }
            drawHoverTip(p, within: area)
            if scrollY > scrollMaxY { scrollY = scrollMaxY }
            if scrollMaxY > 0 {
                ScrollBars.draw(id: "prompt-changes", on: canvas, track: UIRect(x: panel.x, y: panel.y + 4 * s, width: panel.width - 2 * s, height: panel.height - 8 * s),
                                axis: .vertical, total: Double(full), visible: Double(panel.height), offset: Double(scrollY), scale: s) { [weak self] top in
                    self?.scrollY = Float(top)
                    self?.invalidate()
                }
            }
        } else {
            pillRect = pill
            card(p, pill)
            drawPill(p, pill: pill, alpha: 1)
            // On a Lead with its workers' work, on the first ready worker (expand does that).
            hits.append((pill, "pill", { [weak self] in self?.expand() }))
            drawHoverTip(p, within: area)
        }
    }

    /// What a button does, shown under it while the pointer's on it, as the Mac's tooltips.
    private func tip(_ id: String) -> String? {
        let name = { (prefix: String) in String(id.dropFirst(prefix.count)).split(separator: "/").last.map(String.init) ?? "" }
        switch id {
        case "pill": return pillIsWork ? "Your workers' changes not merged yet: click to review them, comment and merge"
            : "Files your prompts changed: click to see them, and step back through earlier prompts"
        case "own": return reviewing ? "The Lead's own latest prompt's changes" : "Back to the workers' changes"
        case "close": return "Close (Esc)"
        case "prev": return "An earlier prompt's changes (←)"
        case "next": return "A later prompt's changes (→)"
        case "chat": return showing == .chat ? "Back to the prompt's changes" : "Everything changed in this chat"
        case "askall": return "Start a question to \(agentName) about these changes"
        default:
            if id.hasPrefix("merge.") { return "Merge \(id.dropFirst(6))'s branch into the Lead's checkout, after the project's checks" }
            if id.hasPrefix("send.") { return "Send the comments to \(id.dropFirst(5)) as one message" }
            if id.hasPrefix("note.") { return review?.note(String(id.dropFirst(5))) }
            if id.hasPrefix("c.edit.") { return "Change this comment" }
            if id.hasPrefix("c.delete.") { return "Delete this comment" }
            if id.hasPrefix("askfile.") { return "Ask \(agentName) about the change to \(name("askfile."))" }
            if id.hasPrefix("openfile.") { return "Open \(name("openfile.")) above the terminal" }
            if id.hasPrefix("file.") { return open.contains(String(id.dropFirst(5))) ? "Hide the changes" : "Show the changes" }
            return nil
        }
    }

    /// A tip under `anchor` (above it when there's no room below), kept within `bounds`, as the file editor's.
    static func drawTip(_ p: PanelPaint, _ text: String, under anchor: UIRect, within bounds: UIRect) {
        let s = p.scale, fg = TerminalPalette.foreground, lines = text.components(separatedBy: "\n")
        let w = min((lines.map { p.width($0, pixels: 12) }.max() ?? 0) + 18 * s, bounds.width - 12 * s), h = (24 + 16 * Float(lines.count - 1)) * s
        let x = min(max(anchor.x + anchor.width / 2 - w / 2, bounds.x + 6 * s), bounds.maxX - w - 6 * s)
        let below = anchor.maxY + 6 * s
        let y = below + h <= bounds.maxY - 4 * s ? below : anchor.y - 6 * s - h
        let box = UIRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h)
        p.fill(UIRect(x: box.x, y: box.y + 2 * s, width: box.width, height: box.height), 0x000000, 0.25, radius: 6)
        p.fill(box, TerminalPalette.mix(fg, TerminalPalette.chrome, 0.12), 1, radius: 6)
        sol_canvas_stroke_rounded(p.canvas.raw, box.x + 0.5, box.y + 0.5, box.width - 1, box.height - 1, 6 * s, fg, 0.18, 1)
        for (i, line) in lines.enumerated() {
            p.label(line, UIRect(x: box.x + 9 * s, y: box.y + 16 * Float(i) * s, width: box.width - 18 * s, height: 24 * s), pixels: 12)
        }
    }

    /// The tip for what the pointer's on, if it has one.
    private func drawHoverTip(_ p: PanelPaint, within bounds: UIRect) {
        guard let hover, let text = tip(hover), let r = hits.last(where: { $0.id == hover })?.rect else { return }
        Self.drawTip(p, text, under: r, within: bounds)
    }

    /// Solanum's cards' corners, as on the Mac (Cards.radius).
    static let radius: Float = 8

    /// A frosted card as the Mac's FrostedCard: the window's glass under a tint between the theme's background and its
    /// raised surface, a hairline edge, and a soft shadow falling below it.
    private func card(_ p: PanelPaint, _ r: UIRect) { Self.card(p, r) }

    /// What each card drawn this frame takes its blur from: what's under it and a margin around (as
    /// sol_canvas_frost_rounded reads it), past where its shadow reaches. A frame of only part of the window draws all of
    /// it, or the blur would differ (see TerminalWindow.grown).
    static var frosted: [UIRect] = []

    static func card(_ p: PanelPaint, _ r: UIRect) {
        let c = p.canvas.raw, s = p.scale, radius = Self.radius * s, dark = TerminalPalette.isDark
        let reach = 20 * s * 2, x0 = (r.x - reach).rounded(.down), y0 = (r.y - reach).rounded(.down)
        frosted.append(UIRect(x: x0, y: y0, width: (r.maxX + reach).rounded(.up) - x0, height: (r.maxY + reach).rounded(.up) - y0))
        // A web page under it would cover it (a page is a window of its own): it leaves a hole for the card.
        WebPagesPanel.drawnOver(r, radius: radius)
        let shadow: Float = dark ? 0.45 : 0.22
        for (grow, alpha) in [(Float(22), Float(0.05)), (16, 0.07), (10, 0.1), (5, 0.14), (2, 0.2)] {
            let g = grow * s
            sol_canvas_fill_rounded(c, r.x - g, r.y - g + 8 * s, r.width + g * 2, r.height + g * 2, radius + g, 0x000000, alpha * shadow)
        }
        let tint = Self.mix(TerminalPalette.background, TerminalPalette.surface, 0.5)
        if sol_canvas_frost_rounded(c, r.x, r.y, r.width, r.height, radius, 20 * s, tint, 0.68) == 0 {
            sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, radius, tint, 0.96)
        }
        sol_canvas_stroke_rounded(c, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, radius, TerminalPalette.foreground, dark ? 0.12 : 0.1, 1)
    }

    /// Two colors mixed: `t` of the way from `a` to `b`.
    static func mix(_ a: UInt32, _ b: UInt32, _ t: Float) -> UInt32 {
        func ch(_ c: UInt32, _ shift: UInt32) -> Float { Float((c >> shift) & 0xFF) }
        func m(_ shift: UInt32) -> UInt32 { UInt32((ch(a, shift) + (ch(b, shift) - ch(a, shift)) * t).rounded()) << shift }
        return m(16) | m(8) | m(0)
    }

    /// The Mac's "sparkles": a four-pointed star with a small one at its top right, in `rect`.
    static func sparkles(_ p: PanelPaint, _ rect: UIRect, color: UInt32, alpha: Float = 1) {
        func star(cx: Float, cy: Float, r: Float) {
            let i = r * 0.28
            let xy: [Float] = [cx, cy - r, cx + i, cy - i, cx + r, cy, cx + i, cy + i, cx, cy + r, cx - i, cy + i, cx - r, cy, cx - i, cy - i]
            xy.withUnsafeBufferPointer { sol_canvas_fill_polygon(p.canvas.raw, $0.baseAddress, 8, color, alpha) }
        }
        let size = min(rect.width, rect.height), cx = rect.x + rect.width / 2, cy = rect.y + rect.height / 2
        star(cx: cx - size * 0.08, cy: cy + size * 0.06, r: size * 0.36)
        star(cx: cx + size * 0.3, cy: cy - size * 0.3, r: size * 0.14)
    }

    private func drawPill(_ p: PanelPaint, pill r: UIRect, alpha: Float) {
        let s = p.scale, fg = TerminalPalette.foreground
        // On its frosted card: lit up under the pointer.
        if hover == "pill" { p.fill(r, fg, 0.08 * alpha, radius: Self.radius) }
        p.icon(0xE8A5, UIRect(x: r.x + 10 * s, y: r.y, width: 16 * s, height: r.height), pixels: 12, color: TerminalPalette.accent, alpha: alpha)
        var x = r.x + 32 * s
        p.label(pillLabel, UIRect(x: x, y: r.y, width: max(0, r.maxX - x - 8 * s), height: r.height), pixels: 12, semibold: true, alpha: alpha)
        x += p.width(pillLabel, pixels: 12, semibold: true) + 10 * s
        let c = counts
        guard x < r.maxX - 8 * s else { return }
        p.label(c.0, UIRect(x: x, y: r.y, width: 60 * s, height: r.height), pixels: 11.5, semibold: true, color: TerminalPalette.ansi[2], alpha: alpha)
        x += p.width(c.0, pixels: 11.5, semibold: true) + 6 * s
        p.label(c.1, UIRect(x: x, y: r.y, width: 60 * s, height: r.height), pixels: 11.5, semibold: true, color: TerminalPalette.ansi[1], alpha: alpha)
    }

    /// The panel's picture for growing and shrinking: its contents as they are now, on nothing.
    private func makePicture(_ p: PanelPaint, _ panel: UIRect) {
        needsPicture = false
        let c = p.canvas.raw
        if pictureCanvas !== p.canvas || pictureSize != (panel.width, panel.height) || sol_canvas_layer_alive(c, picture) == 0 {
            freePicture()
            picture = sol_canvas_layer_make(c, panel.width, panel.height)
            pictureCanvas = p.canvas
            pictureSize = (panel.width, panel.height)
        }
        guard picture >= 0, sol_canvas_layer_begin(c, picture, 1) != 0 else { return }
        let saved = (hits, rows, diffAreas)
        _ = render(p, width: panel.width, top: -scrollY, x0: 0, measuring: false, clip: UIRect(x: 0, y: 0, width: panel.width, height: panel.height))
        (hits, rows, diffAreas) = saved
        sol_canvas_layer_end(c)
    }

    private func freePicture() {
        if let pc = pictureCanvas, picture >= 0 { sol_canvas_layer_free(pc.raw, picture) }
        picture = -1
        pictureCanvas = nil
    }

    private static let lineH: Float = 18
    /// The box a comment's typed in, and the field in it.
    private static let composerH: Float = 98, fieldH: Float = 48
    private static let commentPixels: Float = 12.5

    /// What a pass of `render` draws on, and whether it only measures.
    private struct Pass {
        let p: PanelPaint
        let measuring: Bool
        let clip: UIRect?
    }

    private func visible(_ c: Pass, _ r: UIRect) -> Bool { !c.measuring && (c.clip.map { r.maxY >= $0.y && r.y <= $0.maxY } ?? true) }

    private func hit(_ c: Pass, _ r: UIRect, _ id: String, _ run: (() -> Void)?) {
        guard !c.measuring else { return }
        let shown = c.clip.map { r.intersection($0) } ?? r
        if let shown, shown.width > 0, shown.height > 0 { hits.append((shown, id, run)) }
    }

    /// A glyph's button, 26 square, ending at `rightEdge`. Its width.
    private func button(_ c: Pass, _ glyph: UInt16, id: String, rightEdge: Float, y: Float, enabled: Bool = true, _ run: @escaping () -> Void) -> Float {
        let s = c.p.scale, r = UIRect(x: rightEdge - 26 * s, y: y, width: 26 * s, height: 26 * s)
        if visible(c, r) {
            if hover == id && enabled { c.p.fill(r, TerminalPalette.foreground, 0.07, radius: Self.radius) }
            c.p.icon(glyph, r, pixels: 11, color: enabled ? TerminalPalette.accent : TerminalPalette.foreground, alpha: enabled ? 1 : 0.4)
        }
        if enabled { hit(c, r, id, run) }
        return 26 * s
    }

    /// `primary`: filled with the accent, its words light (Approve & merge, Comment); `secondary`: on a light fill with an
    /// edge, in the text's color (Ask, Send); `plain`: in the accent (Whole chat).
    private enum Style { case primary, secondary, plain }

    /// A button with words (and a glyph before them), ending at `rightEdge`. Its width.
    private func textButton(_ c: Pass, _ title: String, id: String, rightEdge: Float, y: Float, style: Style, enabled: Bool = true,
                            icon: ((UIRect, UInt32, Float) -> Void)? = nil, _ run: @escaping () -> Void) -> Float {
        let p = c.p, s = p.scale, fg = TerminalPalette.foreground
        let tw = p.width(title, pixels: 12, semibold: true)
        let bw = tw + (icon == nil ? 24 : 40) * s
        let r = UIRect(x: rightEdge - bw, y: y, width: bw, height: 26 * s)
        if visible(c, r) {
            let hot = hover == id && enabled
            switch style {
            case .primary:
                p.fill(r, TerminalPalette.accent, enabled ? (hot ? 0.85 : 1) : 0.4, radius: Self.radius)
            case .secondary:
                p.fill(r, fg, hot ? 0.12 : 0.07, radius: Self.radius)
                sol_canvas_stroke_rounded(p.canvas.raw, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, Self.radius * s, fg, TerminalPalette.isDark ? 0.1 : 0.14, 1)
            case .plain:
                if hot { p.fill(r, fg, 0.07, radius: Self.radius) }
            }
            let color: UInt32 = style == .primary ? 0xFFFFFF : style == .secondary ? fg : TerminalPalette.accent
            let a: Float = enabled ? 1 : 0.55
            var tx = r.x + 12 * s
            if let icon {
                icon(UIRect(x: r.x + 12 * s, y: r.y, width: 14 * s, height: r.height), enabled ? color : fg, a)
                tx = r.x + 30 * s
            }
            p.label(title, UIRect(x: tx, y: r.y, width: tw + 2 * s, height: r.height), pixels: 12, semibold: true, color: enabled ? color : fg, alpha: a)
        }
        if enabled { hit(c, r, id, run) }
        return bw
    }

    /// Wrapped text from (`x`, `y`): its height. Measuring draws nothing.
    @discardableResult
    private func paragraph(_ p: PanelPaint, _ text: String, x: Float, y: Float, width: Float, pixels: Float, color: UInt32? = nil, alpha: Float = 1,
                           semibold: Bool = false, measuring: Bool = false) -> Float {
        let units = Array(text.utf16)
        guard !units.isEmpty else { return 0 }
        return sol_canvas_paragraph(p.canvas.raw, x, y, max(width, 1), units, Int32(units.count), pixels * p.scale, semibold ? 1 : 0,
                                    color ?? TerminalPalette.foreground, alpha, measuring ? 1 : 0)
    }

    /// The panel's contents, from `top`: its height. Measuring draws nothing and records nothing.
    @discardableResult
    private func render(_ p: PanelPaint, width: Float, top: Float, x0: Float = 0, measuring: Bool, clip: UIRect? = nil) -> Float {
        let s = p.scale, fg = TerminalPalette.foreground
        let c = Pass(p: p, measuring: measuring, clip: clip)
        let pad = 16 * s
        let w = width - pad * 2
        var y = top + 12 * s
        if !measuring { fileOrder = [:]; groupTops = [:]; composerSpan = nil }
        func visible(_ r: UIRect) -> Bool { self.visible(c, r) }
        func hit(_ r: UIRect, _ id: String, _ run: (() -> Void)?) { self.hit(c, r, id, run) }
        let lineH = (Self.lineH * s).rounded()

        /// One changed file's row, and under it its diff as far as it's unfolded. `key` names it among the files listed (its
        /// path; in a Lead's review, its worker's name and its path), and `worker` is whose it is in a review: its diff's
        /// lines then take comments.
        func drawFile(_ f: ChangedFile, key: String, worker: String?) {
            if !measuring { fileOrder[key] = fileOrder.count }
            let unfolded = open.contains(key)
            let shownPart = openness(key)
            let r = UIRect(x: x0 + pad, y: y, width: w, height: 32 * s)
            let id = "file." + key
            let rowHot = hover == id || hover == "openfile." + key || hover == "askfile." + key
            // Its own click first, so the buttons drawn on it (registered after) take theirs.
            hit(r, id) { [weak self] in self?.setOpen(key, !unfolded) }
            if visible(r) {
                if rowHot { p.fill(r, fg, 0.08, radius: Self.radius) } else { p.fill(r, TerminalPalette.surface, 0.6, radius: Self.radius) }
                p.icon(shownPart > 0.5 ? 0xE70D : 0xE76C, UIRect(x: r.x + 8 * s, y: r.y, width: 12 * s, height: r.height), pixels: 8.5, alpha: 0.55)
                let name = f.path.split(separator: "/").last.map(String.init) ?? f.path
                let dir = f.path.contains("/") ? String(f.path[..<f.path.lastIndex(of: "/")!]) : ""
                let stat = f.binary ? "binary" : "+\(f.added) −\(f.removed)"
                let sw = p.width(stat, pixels: 11.5, semibold: true)
                var x = r.x + 26 * s
                if f.change != .modified {
                    let word = f.change == .added ? "new" : "deleted"
                    let color = f.change == .added ? TerminalPalette.ansi[2] : TerminalPalette.ansi[1]
                    let tw = p.width(word, pixels: 10, semibold: true) + 12 * s
                    let chip = UIRect(x: x, y: r.y + 7 * s, width: tw, height: 18 * s)
                    p.fill(chip, color, 0.2, radius: 9)
                    p.label(word, UIRect(x: chip.x + 6 * s, y: chip.y, width: tw, height: chip.height), pixels: 10, semibold: true, color: color)
                    x += tw + 6 * s
                }
                let rightLimit = r.maxX - sw - 12 * s - (rowHot ? (worker == nil ? 60 : 32) * s : 0)
                let nw = min(p.width(name, pixels: 12.5, semibold: true) + 2 * s, max(0, rightLimit - x - 8 * s))
                p.label(name, UIRect(x: x, y: r.y, width: nw, height: r.height), pixels: 12.5, semibold: true, alpha: f.change == .deleted ? 0.6 : 1)
                if !dir.isEmpty, nw + 30 * s < rightLimit - x {
                    p.label(dir, UIRect(x: x + nw + 6 * s, y: r.y, width: rightLimit - x - nw - 6 * s, height: r.height), pixels: 11.5, alpha: 0.55)
                }
                if f.binary {
                    p.label(stat, UIRect(x: r.maxX - sw - 12 * s, y: r.y, width: sw + 2 * s, height: r.height), pixels: 11.5, semibold: true, alpha: 0.6)
                } else {
                    let a = "+\(f.added)", d = "−\(f.removed)"
                    p.label(a, UIRect(x: r.maxX - sw - 12 * s, y: r.y, width: sw, height: r.height), pixels: 11.5, semibold: true, color: TerminalPalette.ansi[2])
                    let dw = p.width(d, pixels: 11.5, semibold: true)
                    p.label(d, UIRect(x: r.maxX - 12 * s - dw, y: r.y, width: dw + 2 * s, height: r.height), pixels: 11.5, semibold: true, color: TerminalPalette.ansi[1])
                }
                // On the row while the pointer's on it: open the file, and (for a prompt's changes) ask the agent about it.
                if rowHot {
                    var bx = r.maxX - sw - 40 * s
                    if f.change != .deleted {
                        let o = UIRect(x: bx, y: r.y + 3 * s, width: 26 * s, height: 26 * s)
                        if hover == "openfile." + key { p.fill(o, fg, 0.1, radius: Self.radius) }
                        p.icon(0xE8A7, o, pixels: 10.5, color: TerminalPalette.accent)
                        hit(o, "openfile." + key) { [weak self] in
                            if let worker { self?.openWorkerFile(worker, f.path) } else { self?.openFile(f.path) }
                        }
                        bx -= 28 * s
                    }
                    if worker == nil {
                        let a = UIRect(x: bx, y: r.y + 3 * s, width: 26 * s, height: 26 * s)
                        if hover == "askfile." + key { p.fill(a, fg, 0.1, radius: Self.radius) }
                        Self.sparkles(p, a.insetBy(7 * s), color: TerminalPalette.accent)
                        hit(a, "askfile." + key) { [weak self] in self?.ask(about: [f.path]) }
                    }
                }
            }
            y += 36 * s
            guard shownPart > 0 else { return }
            if let d = diffFor(key), !d.isBinary {
                // Its whole height (with the comments under its lines and the box for one being written), and as much of it
                // as shows: it unfolds from the top, under its row (or folds up).
                let draft = composing?.key == key ? composing : nil
                let notes = worker.flatMap { wk in review.map { $0.state.comments(wk, on: d, skipping: draft?.editing) } } ?? [:]
                let room = notes.values.flatMap { $0 }.map { commentHeight(p, $0.1, width: w) + 10 * s }.reduce(0, +) + (draft != nil ? (Self.composerH + 10) * s : 0)
                let full = Float(d.lines.count) * lineH + 10 * s + room
                let part = (full * shownPart).rounded()
                let area = UIRect(x: x0 + pad, y: y, width: w, height: part)
                if !measuring {
                    diffAreas.append((key, area))
                    if visible(area) {
                        let visibleArea = clip.flatMap { area.intersection($0) } ?? area
                        sol_canvas_push_clip(p.canvas.raw, visibleArea.x, visibleArea.y, visibleArea.width, visibleArea.height)
                        let box = drawDiff(d, path: key, c, area: area, lineH: lineH, selectable: shownPart >= 1, clip: visibleArea, worker: worker, notes: notes, draft: draft)
                        sol_canvas_pop_clip(p.canvas.raw)
                        if let box { composerSpan = (box.y - top, box.maxY - top) }
                    }
                }
                y += part
            } else if unfolded {
                let reading = worker.map { review?.isReading($0) == true } ?? loading.contains(key)
                let note = reading ? "Loading…" : f.binary ? "Binary file." : "No changes to show."
                if visible(UIRect(x: x0 + pad + 26 * s, y: y, width: w, height: 18 * s)) {
                    p.label(note, UIRect(x: x0 + pad + 26 * s, y: y, width: w - 26 * s, height: 18 * s), pixels: 12, alpha: 0.6)
                }
                y += 28 * s
            }
        }

        if reviewing, let r = review {
            // A Lead's review: the workers' work, worker by worker, ready ones first, each under its header, then its files.
            let listed = r.listed
            var right = x0 + width - pad + 6 * s
            right -= button(c, 0xE711, id: "close", rightEdge: right, y: y - 2 * s) { [weak self] in self?.collapse() } + 2 * s
            // The Lead's own latest prompt's changes, when it has some.
            if let pane, ownShows(pane) {
                right -= textButton(c, "Lead's prompt", id: "own", rightEdge: right, y: y - 2 * s, style: .plain,
                                    icon: { r, color, a in p.icon(0xE8BD, r, pixels: 11.5, color: color, alpha: a) }) { [weak self] in self?.toggleOwn() } + 4 * s
            }
            if visible(UIRect(x: x0 + pad, y: y, width: w, height: 22 * s)) {
                p.label("Workers' changes", UIRect(x: x0 + pad, y: y, width: max(0, right - x0 - pad - 4 * s), height: 22 * s), pixels: 13.5, semibold: true)
            }
            y += 28 * s
            let files = listed.map(\.files).reduce(0, +), added = listed.map(\.added).reduce(0, +), removed = listed.map(\.removed).reduce(0, +)
            let workers = listed.count == 1 ? "1 worker" : "\(listed.count) workers"
            let summary = "\(files) file\(files == 1 ? "" : "s") · +\(added) −\(removed) across \(workers), not merged yet · click a line to comment on it, Shift-click for the lines between"
            y += paragraph(p, summary, x: x0 + pad, y: y, width: w, pixels: 11.5, alpha: 0.55, semibold: true, measuring: !visible(UIRect(x: x0 + pad, y: y, width: w, height: 40 * s))) + 12 * s
            for wk in listed {
                if !measuring { groupTops[wk.name] = y - top }
                drawWorker(c, wk, r, x: x0 + pad, y: &y, width: w)
                if let diff = r.files(wk.name) {
                    if diff.isEmpty {
                        if visible(UIRect(x: x0 + pad, y: y, width: w, height: 18 * s)) {
                            p.label("Nothing to show.", UIRect(x: x0 + pad + 12 * s, y: y, width: w - 12 * s, height: 18 * s), pixels: 12, alpha: 0.6)
                        }
                        y += 28 * s
                    }
                    for d in diff {
                        let f = ChangedFile(path: d.path, change: d.oldPath == nil ? .added : d.newPath == nil ? .deleted : .modified,
                                            added: d.added, removed: d.removed, binary: d.isBinary)
                        drawFile(f, key: ReviewComments.key(wk.name, d.path), worker: wk.name)
                    }
                } else {
                    if visible(UIRect(x: x0 + pad, y: y, width: w, height: 18 * s)) {
                        p.label("Reading \(wk.name)'s changes…", UIRect(x: x0 + pad + 12 * s, y: y, width: w - 12 * s, height: 18 * s), pixels: 12, alpha: 0.6)
                    }
                    y += 28 * s
                }
                y += 10 * s
            }
            return y + 6 * s - top
        }

        let t = shown
        // Title; ‹ › through the prompts that changed something; ✕.
        var right = x0 + width - pad + 6 * s
        right -= button(c, 0xE711, id: "close", rightEdge: right, y: y - 2 * s) { [weak self] in self?.collapse() } + 2 * s
        if let (i, n) = t.step, n > 1 {
            right -= button(c, 0xE76C, id: "next", rightEdge: right, y: y - 2 * s, enabled: i < n) { [weak self] in self?.step(1) }
            right -= button(c, 0xE76B, id: "prev", rightEdge: right, y: y - 2 * s, enabled: i > 1) { [weak self] in self?.step(-1) }
            let place = "\(i)/\(n)"
            let pw = p.width(place, pixels: 11.5, semibold: true)
            right -= pw + 6 * s
            if visible(UIRect(x: right, y: y, width: pw, height: 22 * s)) {
                p.label(place, UIRect(x: right, y: y, width: pw + 2 * s, height: 22 * s), pixels: 11.5, semibold: true, alpha: 0.55)
            }
        }
        // On a Lead with its workers' work, back to it.
        if pillIsWork {
            right -= textButton(c, "Workers", id: "own", rightEdge: right, y: y - 2 * s, style: .plain,
                                icon: { r, color, a in p.icon(0xE716, r, pixels: 11.5, color: color, alpha: a) }) { [weak self] in self?.toggleOwn() } + 4 * s
        }
        if visible(UIRect(x: x0 + pad, y: y, width: w, height: 22 * s)) {
            p.label(t.title, UIRect(x: x0 + pad, y: y, width: max(0, right - x0 - pad - 4 * s), height: 22 * s), pixels: 13.5, semibold: true)
        }
        y += 28 * s
        if let prompt = t.prompt {
            let text = "“" + prompt.text.replacingOccurrences(of: "\n", with: " ") + "”"
            let shownText = Self.fit(p, text, pixels: 12, width: w, lines: 2)
            for line in shownText {
                if visible(UIRect(x: x0 + pad, y: y, width: w, height: 17 * s)) {
                    p.label(line, UIRect(x: x0 + pad, y: y, width: w, height: 17 * s), pixels: 12, alpha: 0.55)
                }
                y += 17 * s
            }
            y += 8 * s
        }
        let added = t.files.map(\.added).reduce(0, +), removed = t.files.map(\.removed).reduce(0, +)
        let summary = "\(t.files.count) file\(t.files.count == 1 ? "" : "s") · +\(added) −\(removed)" + (t.fromGit || t.promptID == nil ? "" : " · from Claude's edits")
        let askW = textButton(c, width < 400 * s ? "Ask" : "Ask " + agentName, id: "askall", rightEdge: x0 + width - pad, y: y - 4 * s, style: .secondary,
                              enabled: !t.files.isEmpty, icon: { r, color, a in Self.sparkles(p, r.insetBy(1.5 * s), color: color, alpha: a) }) { [weak self] in self?.ask() }
        let chatGlyph: UInt16 = showing == .chat ? 0xE72B : 0xE8F1
        let chatW = textButton(c, showing == .chat ? "This prompt" : "Whole chat", id: "chat", rightEdge: x0 + width - pad - askW - 6 * s, y: y - 4 * s,
                               style: .plain, icon: { r, color, a in p.icon(chatGlyph, r, pixels: 11.5, color: color, alpha: a) }) { [weak self] in self?.toggleChat() }
        if visible(UIRect(x: x0 + pad, y: y, width: w, height: 18 * s)) {
            p.label(summary, UIRect(x: x0 + pad, y: y - 1 * s, width: max(0, w - askW - chatW - 14 * s), height: 20 * s), pixels: 11.5, semibold: true, alpha: 0.55)
        }
        y += 30 * s
        if t.files.isEmpty {
            if visible(UIRect(x: x0 + pad, y: y, width: w, height: 18 * s)) {
                p.label("Nothing changed.", UIRect(x: x0 + pad, y: y, width: w, height: 18 * s), pixels: 12, alpha: 0.6)
            }
            y += 28 * s
        }
        for f in t.files { drawFile(f, key: f.path, worker: nil) }
        return y + 6 * s - top
    }

    // MARK: A Lead's review

    /// Where each worker's group starts in the list, and each listed file's place in it, as last drawn.
    private var groupTops: [String: Float] = [:]
    private var fileOrder: [String: Int] = [:]
    /// The worker to bring into view once its diff is here (the review was opened on it), and the one to bring now.
    private var unfoldWorker: String?
    private var scrollToGroup: String?

    /// The worker and path a review's key names; nil outside a review.
    private func reviewKey(_ key: String) -> (worker: String, path: String)? { reviewing ? ReviewComments.split(key) : nil }

    /// A listed file's diff, once it's here.
    private func diffFor(_ key: String) -> DiffFile? {
        if let (name, path) = reviewKey(key) { return review?.files(name)?.first { $0.path == path } }
        return diffs[key]
    }

    /// The panel opens on a worker: its group's brought into view once its diff is here (its files stay folded).
    private func unfold(worker: String?) {
        unfoldWorker = worker
        if let worker, review?.files(worker) == nil { review?.loadDiff(worker) }
        reviewChanged()
    }

    /// The workers' diffs or facts changed: what was waiting for a diff unfolds.
    private func reviewChanged() {
        guard reviewing, let r = review else { return }
        for key in openOnLoad where open.contains(key) && diffFor(key) != nil {
            openOnLoad.remove(key)
            move(key, from: 0, to: 1)
        }
        if let name = unfoldWorker, r.files(name) != nil {
            unfoldWorker = nil
            scrollToGroup = name
            invalidate()
        }
    }

    /// A worker's header: its chip in its state's color, its state, Send N comments and Approve & merge; under it, its
    /// branch, +N −M and what just happened. `y` moves on to where its files go.
    private func drawWorker(_ c: Pass, _ wk: LeadReview.Worker, _ r: LeadReview, x x0: Float, y: inout Float, width w: Float) {
        let p = c.p, s = p.scale, fg = TerminalPalette.foreground, dark = TerminalPalette.isDark
        let name = wk.name
        let n = r.comments[name]?.count ?? 0
        let state = wk.ready ? "Ready to review" : "Working"
        let send = "Send \(n) comment\(n == 1 ? "" : "s")"
        // The buttons on the name's line when they fit beside it and its state, else on a line of their own under them.
        let buttonsW = p.width("Approve & merge", pixels: 12, semibold: true) + 24 * s + (n > 0 ? p.width(send, pixels: 12, semibold: true) + 46 * s : 0)
        let inline = 12 * s + p.width(name, pixels: 11.5, semibold: true) + 26 * s + p.width(state, pixels: 12, semibold: true) + 16 * s + buttonsW + 8 * s <= w
        let box = UIRect(x: x0, y: y, width: w, height: (inline ? 54 : 86) * s)
        let tint = wk.color
        let shows = visible(c, box)
        if shows {
            p.fill(box, tint, dark ? 0.08 : 0.06, radius: Self.radius)
            p.fill(UIRect(x: box.x, y: box.y + 6 * s, width: 3 * s, height: box.height - 12 * s), tint, 1, radius: 1.5)
        }
        // Right to left: Approve & merge, then Send N comments when there are some.
        var right = box.maxX - 8 * s
        let by = inline ? box.y + 7 * s : box.y + 54 * s
        right -= textButton(c, "Approve & merge", id: "merge." + name, rightEdge: right, y: by, style: .primary) { [weak r] in r?.merge(name) } + 6 * s
        if n > 0 {
            right -= textButton(c, send, id: "send." + name, rightEdge: right, y: by, style: .secondary,
                                icon: { r, color, a in p.icon(0xE724, r, pixels: 11.5, color: color, alpha: a) }) { [weak r] in r?.sendComments(name) } + 6 * s
        }
        if !inline { right = box.maxX - 8 * s }
        y = box.maxY + 6 * s
        guard shows else { return }
        // The worker, in its state's color (a ready one's green).
        var x = box.x + 12 * s
        let cw = min(p.width(name, pixels: 11.5, semibold: true) + 16 * s, max(40 * s, right - x - 40 * s))
        let chip = UIRect(x: x, y: box.y + 10 * s, width: cw, height: 20 * s)
        p.fill(chip, tint, dark ? 0.24 : 0.16, radius: 5)
        p.label(name, UIRect(x: chip.x + 8 * s, y: chip.y, width: cw - 14 * s, height: chip.height), pixels: 11.5, semibold: true,
                color: Self.mix(tint, dark ? 0xFFFFFF : 0x000000, dark ? 0.55 : 0.4))
        x = chip.maxX + 10 * s
        if right - x > 30 * s {
            p.label(state, UIRect(x: x, y: box.y + 10 * s, width: right - x - 8 * s, height: 20 * s), pixels: 12, semibold: true,
                    color: wk.ready ? (dark ? tint : Self.mix(tint, 0x000000, 0.25)) : fg, alpha: wk.ready ? 1 : 0.55)
        }
        // Its branch, dim, its lines added and removed, and what just happened ("Merging…", "Not merged: …").
        let branch = wk.info.worktree?.branch ?? "the Lead's folder"
        var bx = box.x + 12 * s
        let ly = box.y + 32 * s, lh = 18 * s
        let bw = min(mono(p, branch, x: 0, y: 0, color: fg, measure: true), min(260 * s, (box.maxX - bx) * 0.45))
        sol_canvas_push_clip(p.canvas.raw, bx, ly, bw, lh)
        mono(p, branch, x: bx, y: ly + 1 * s, color: fg, alpha: 0.55)
        sol_canvas_pop_clip(p.canvas.raw)
        bx += bw + 10 * s
        if wk.added + wk.removed > 0 {
            let a = "+\(wk.added)", d = "−\(wk.removed)"
            p.label(a, UIRect(x: bx, y: ly, width: p.width(a, pixels: 11.5, semibold: true) + 2 * s, height: lh), pixels: 11.5, semibold: true, color: TerminalPalette.ansi[2])
            bx += p.width(a, pixels: 11.5, semibold: true) + 5 * s
            p.label(d, UIRect(x: bx, y: ly, width: p.width(d, pixels: 11.5, semibold: true) + 2 * s, height: lh), pixels: 11.5, semibold: true, color: TerminalPalette.ansi[1])
            bx += p.width(d, pixels: 11.5, semibold: true) + 12 * s
        }
        let room = max(0, box.maxX - bx - 10 * s)
        if let note = r.note(name) {
            let bad = note.hasPrefix("Not ")
            p.label(note, UIRect(x: bx, y: ly, width: room, height: lh), pixels: 11.5, semibold: true, color: bad ? TerminalPalette.ansi[1] : fg, alpha: bad ? 1 : 0.55)
            // All of it under the pointer, when it's cut off.
            hit(c, UIRect(x: bx, y: ly, width: min(room, p.width(note, pixels: 11.5, semibold: true)), height: lh), "note." + name, nil)
        } else if n > 0 {
            p.label("\(n) comment\(n == 1 ? "" : "s") waiting", UIRect(x: bx, y: ly, width: room, height: lh), pixels: 11.5, alpha: 0.55)
        }
    }

    // MARK: Comments

    /// The lines a comment's being written on (in a review), which comment when one's being changed, and what's typed.
    private var composing: ReviewDraft?
    private var draftText = ChatInputText()
    /// The comment box's lines as last wrapped (for ↑ ↓ Home End), and where the box is in the list.
    private var composerLines: [ChatText.Line] = []
    private var composerSpan: (Float, Float)?
    private var revealComposer = false

    /// A comment's being written: the keyboard's characters go to it (TerminalWindow routes them, WM_CHAR).
    var takesCharacters: Bool { expanded && composing != nil }

    private func commentHeight(_ p: PanelPaint, _ c: ReviewComment, width: Float) -> Float {
        paragraph(p, c.text, x: 0, y: 0, width: width - 116 * p.scale, pixels: Self.commentPixels, measuring: true) + 30 * p.scale
    }

    /// A comment waiting to be sent, under its line: where, its words, Edit and ×.
    private func drawComment(_ c: Pass, _ cm: ReviewComment, worker: String, index: Int, box: UIRect, live: Bool) {
        let p = c.p, s = p.scale, fg = TerminalPalette.foreground, accent = TerminalPalette.accent
        let textW = box.width - 74 * s
        p.fill(box, accent, TerminalPalette.isDark ? 0.12 : 0.08, radius: 7)
        sol_canvas_stroke_rounded(p.canvas.raw, box.x + 0.5, box.y + 0.5, box.width - 1, box.height - 1, 7 * s, accent, 0.45, 1)
        p.label(ReviewComments.lines(cm) + " · not sent yet", UIRect(x: box.x + 10 * s, y: box.y + 4 * s, width: textW, height: 16 * s), pixels: 11, semibold: true, alpha: 0.55)
        paragraph(p, cm.text, x: box.x + 10 * s, y: box.y + 22 * s, width: textW, pixels: Self.commentPixels)
        let id = "\(worker).\(index)"
        let del = UIRect(x: box.maxX - 24 * s, y: box.y + 4 * s, width: 18 * s, height: 18 * s)
        if hover == "c.delete." + id { p.fill(del, fg, 0.1, radius: 4) }
        p.icon(0xE711, del, pixels: 8, alpha: 0.6)
        let ew = p.width("Edit", pixels: 11.5, semibold: true) + 10 * s
        let edit = UIRect(x: del.x - ew - 2 * s, y: box.y + 4 * s, width: ew, height: 18 * s)
        if hover == "c.edit." + id { p.fill(edit, fg, 0.1, radius: 4) }
        p.label("Edit", UIRect(x: edit.x + 5 * s, y: edit.y, width: ew, height: edit.height), pixels: 11.5, semibold: true, color: accent)
        guard live else { return }
        hit(c, edit, "c.edit." + id) { [weak self] in self?.editComment(worker, index) }
        hit(c, del, "c.delete." + id) { [weak self] in self?.deleteComment(worker, index) }
    }

    /// The box a comment's typed in, with Comment and Cancel under it.
    private func drawComposer(_ c: Pass, box: UIRect, rows: ClosedRange<Int>) {
        let p = c.p, s = p.scale, dark = TerminalPalette.isDark, accent = TerminalPalette.accent
        p.fill(box, dark ? 0x000000 : TerminalPalette.background, dark ? 0.25 : 1, radius: 7)
        sol_canvas_stroke_rounded(p.canvas.raw, box.x + 0.5, box.y + 0.5, box.width - 1, box.height - 1, 7 * s, accent, 0.7, 1)
        let field = UIRect(x: box.x + 10 * s, y: box.y + 8 * s, width: box.width - 20 * s, height: Self.fieldH * s)
        hit(c, field, "comment.field", nil)
        // What's typed, wrapped, the caret's line kept in view; the placeholder while it's empty.
        let px = Self.commentPixels
        let lines = ChatText.wrap(draftText.text, width: field.width - 4 * s, measure: { p.width($0, pixels: px) })
        composerLines = lines
        let lh = (px * 1.4 * s).rounded()
        let fits = max(1, Int(field.height / lh))
        let k = ChatText.line(of: draftText.caret, in: lines)
        let first = max(0, k - fits + 1)
        if draftText.isEmpty {
            p.label(ReviewComments.placeholder(rows), UIRect(x: field.x, y: field.y, width: field.width, height: lh), pixels: px, alpha: 0.45)
        }
        let chars = Array(draftText.text)
        func x(_ l: ChatText.Line, _ at: Int) -> Float { p.width(String(chars[l.start..<max(l.start, min(at, l.end))]), pixels: px) }
        sol_canvas_push_clip(p.canvas.raw, field.x - 2 * s, field.y, field.width + 4 * s, field.height)
        for i in first..<min(lines.count, first + fits) {
            let l = lines[i], ly = field.y + Float(i - first) * lh
            if let sel = draftText.selection, sel.lowerBound <= l.end, sel.upperBound >= l.start {
                let x0 = x(l, max(sel.lowerBound, l.start)), x1 = sel.upperBound > l.end ? x(l, l.end) + 6 * s : x(l, sel.upperBound)
                p.fill(UIRect(x: field.x + x0, y: ly + 1 * s, width: max(x1 - x0, 2 * s), height: lh - 2 * s), accent, 0.35)
            }
            if l.end > l.start { p.label(String(chars[l.start..<l.end]), UIRect(x: field.x, y: ly, width: field.width + 2 * s, height: lh), pixels: px) }
            if draftText.selection == nil, i == k {
                p.fill(UIRect(x: field.x + x(l, draftText.caret), y: ly + 2 * s, width: max(1.5 * s, 1), height: lh - 4 * s), accent, 1)
            }
        }
        sol_canvas_pop_clip(p.canvas.raw)
        let by = box.maxY - 34 * s
        var right = box.maxX - 8 * s
        right -= textButton(c, "Comment", id: "comment.save", rightEdge: right, y: by, style: .primary) { [weak self] in self?.saveComment() } + 6 * s
        right -= textButton(c, "Cancel", id: "comment.cancel", rightEdge: right, y: by, style: .plain) { [weak self] in self?.cancelComment() } + 6 * s
        let hint = "Enter keeps it · Shift+Enter for a new line · Esc lets it go"
        let room = right - box.x - 16 * s
        p.label(p.width(hint, pixels: 11) <= room ? hint : "Enter keeps it", UIRect(x: box.x + 10 * s, y: by, width: max(0, room), height: 26 * s), pixels: 11, alpha: 0.55)
    }

    /// A click on row `row` of a review's diff `key` (Shift: taking in the rows from the comment being started).
    private func clickRow(_ key: String, _ row: Int, extend: Bool) {
        guard let d = diffFor(key), let next = ReviewComments.click(key, row: row, of: d, extend: extend, current: composing) else { return }
        // Taking in more lines keeps what's typed.
        let extending = extend && composing?.key == key
        compose(next, text: extending ? draftText.text : "")
    }

    /// Starts a comment on the draft's lines, or changes the comment it's editing.
    private func compose(_ draft: ReviewDraft, text: String) {
        anchor = nil
        focus = nil
        composing = draft
        draftText = ChatInputText(text)
        revealComposer = true
        invalidate()
    }

    /// Keeps what's typed as a comment for the worker.
    func saveComment() {
        guard let c = composing, let (name, _) = reviewKey(c.key), let d = diffFor(c.key), let r = review else { return }
        let words = draftText.trimmed
        guard !words.isEmpty, let cm = ReviewComments.comment(on: c.rows, of: d, text: words) else { return cancelComment() }
        r.state.keep(cm, for: name, replacing: c.editing)
        composing = nil
        invalidate()
    }

    func cancelComment() {
        composing = nil
        invalidate()
    }

    private func editComment(_ worker: String, _ index: Int) {
        guard let list = review?.comments[worker], list.indices.contains(index) else { return }
        let cm = list[index]
        let key = ReviewComments.key(worker, cm.path)
        guard let d = diffFor(key), let rows = ReviewComments.rows(of: cm, in: d) else { return }
        compose(ReviewDraft(key: key, rows: rows, editing: index), text: cm.text)
    }

    private func deleteComment(_ worker: String, _ index: Int) {
        guard let r = review, r.state.deleteComment(worker, index) else { return }
        if let c = composing, reviewKey(c.key)?.worker == worker, c.editing != nil { composing = nil }
        invalidate()
    }

    /// A key while a comment's being written: Enter keeps it (Shift+Enter a new line), Esc lets it go, and the keys of
    /// any text box. Characters come as WM_CHAR (false lets them through).
    private func composerKey(_ key: Int32, ctrl: Bool, copy: (String) -> Void) -> Bool {
        let shift = testShift ?? (GetKeyState(Win.VK_SHIFT) < 0)
        switch key {
        case Win.VK_ESCAPE: cancelComment()
        case Win.VK_RETURN: if shift { draftText.insert("\n") } else { saveComment() }
        case Win.VK_BACK: draftText.deleteBackward(word: ctrl)
        case Win.VK_DELETE: draftText.deleteForward(word: ctrl)
        case Win.VK_LEFT: draftText.move(by: -1, extend: shift, word: ctrl)
        case Win.VK_RIGHT: draftText.move(by: 1, extend: shift, word: ctrl)
        case Win.VK_UP: _ = draftText.moveLine(-1, lines: composerLines, extend: shift)
        case Win.VK_DOWN: _ = draftText.moveLine(1, lines: composerLines, extend: shift)
        case Win.VK_HOME: draftText.moveToLineEdge(end: false, lines: composerLines, extend: shift)
        case Win.VK_END: draftText.moveToLineEdge(end: true, lines: composerLines, extend: shift)
        case 0x41 where ctrl: draftText.selectAll()
        case 0x43 where ctrl: if let t = draftText.selectedText { copy(t.replacingOccurrences(of: "\n", with: "\r\n")) }
        case 0x58 where ctrl:
            if let t = draftText.selectedText { copy(t.replacingOccurrences(of: "\n", with: "\r\n")); draftText.insert("") }
        case 0x56 where ctrl: if let t = pane?.clipboardText() { draftText.insert(t) }
        case 0x5A where ctrl: _ = draftText.undo()
        case 0x59 where ctrl: _ = draftText.redo()
        default:
            // Other keys with Ctrl are kept from the terminal meanwhile.
            return ctrl
        }
        invalidate()
        return true
    }

    /// A character typed while a comment's being written. Whether it took it.
    func typed(_ unit: UInt16) -> Bool {
        guard takesCharacters, unit >= 0x20, unit != 0x7F, let scalar = Unicode.Scalar(unit) else { return false }
        draftText.insert(String(Character(scalar)))
        invalidate()
        return true
    }

    /// For tests: Shift held, whatever the keyboard says.
    var testShift: Bool?

    /// The diffs' monospaced font, at the Mac's size.
    private static let monoFamily = wide("Cascadia Mono")
    private static let monoPixels: Float = 11.5

    /// One line of monospaced text from `x` (or ending at `x` with `right`), not wrapped. Its width.
    @discardableResult
    private func mono(_ p: PanelPaint, _ text: String, x: Float, y: Float, color: UInt32, alpha: Float = 1, right: Bool = false, measure: Bool = false) -> Float {
        let u = Array(text.utf16)
        guard !u.isEmpty else { return 0 }
        var used: Float = 0
        let px = Self.monoPixels * p.scale
        Self.monoFamily.withUnsafeBufferPointer { f in
            _ = sol_canvas_text_in(p.canvas.raw, f.baseAddress, 0, 0, 100_000, u, Int32(u.count), px, 0, color, 0, Int32(u.count), 1, &used)
        }
        if measure { return used }
        let x0 = right ? x - used : x
        Self.monoFamily.withUnsafeBufferPointer { f in
            _ = sol_canvas_text_in(p.canvas.raw, f.baseAddress, x0, y, 100_000, u, Int32(u.count), px, 0, color, alpha, Int32(u.count), 0, &used)
        }
        return used
    }

    /// A file's diff, as the Mac's: old and new line numbers, then the text on its color (green added, red removed, the
    /// hunk's header tinted). Long lines scroll sideways, the numbers staying put. In a review, the comments waiting on its
    /// lines show under them, and the box for one being written under the lines it's on: where that box is.
    private func drawDiff(_ d: DiffFile, path: String, _ c: Pass, area: UIRect, lineH: Float, selectable: Bool, clip: UIRect, worker: String?,
                          notes: [Int: [(Int, ReviewComment)]], draft: ReviewDraft?) -> UIRect? {
        let p = c.p, s = p.scale, fg = TerminalPalette.foreground, dark = TerminalPalette.isDark
        let biggest = d.lines.compactMap { max($0.old ?? 0, $0.new ?? 0) }.max() ?? 0
        let numW = max(28 * s, mono(p, String(biggest), x: 0, y: 0, color: fg, measure: true) + 10 * s)
        let textX = area.x + numW * 2 + 12 * s
        let column = max(0, area.maxX - textX - 4 * s)
        let widest = d.lines.filter { $0.kind != .hunk }.map { $0.text.replacingOccurrences(of: "\t", with: "    ") }
            .sorted { $0.count > $1.count }.prefix(4).map { mono(p, $0, x: 0, y: 0, color: fg, measure: true) }.max() ?? 0
        diffScrollMax[path] = max(0, widest + 12 * s - column)
        let dx = min(scrollX[path] ?? 0, diffScrollMax[path] ?? 0)
        var y = area.y
        var composer: UIRect?
        func onScreen(_ top: Float, _ h: Float) -> Bool { top + h >= clip.y && top <= clip.maxY }
        for (n, l) in d.lines.enumerated() {
            let r = UIRect(x: area.x, y: y, width: area.width, height: lineH)
            let here = onScreen(y, lineH)
            if here {
                let ty = y + 1 * s
                switch l.kind {
                case .added: p.fill(r, TerminalPalette.ansi[2], dark ? 0.16 : 0.14)
                case .removed: p.fill(r, TerminalPalette.ansi[1], dark ? 0.16 : 0.12)
                case .hunk: p.fill(r, TerminalPalette.accent, 0.08)
                default: break
                }
                if l.kind == .hunk {
                    mono(p, l.text, x: area.x + numW * 2 + 10 * s, y: ty, color: fg, alpha: 0.55)
                } else {
                    if let o = l.old { mono(p, "\(o)", x: area.x + numW - 6 * s, y: ty, color: fg, alpha: 0.33, right: true) }
                    if let nn = l.new { mono(p, "\(nn)", x: area.x + numW * 2 - 6 * s, y: ty, color: fg, alpha: 0.33, right: true) }
                    let mark = l.kind == .added ? "+" : l.kind == .removed ? "−" : " "
                    mono(p, mark, x: area.x + numW * 2, y: ty, color: l.kind == .added ? TerminalPalette.ansi[2] : l.kind == .removed ? TerminalPalette.ansi[1] : fg,
                         alpha: l.kind == .context ? 0.55 : 1)
                    let text = l.text.replacingOccurrences(of: "\t", with: "    ")
                    if let lc = UIRect(x: textX, y: y, width: column, height: lineH).intersection(clip) {
                        sol_canvas_push_clip(p.canvas.raw, lc.x, lc.y, lc.width, lc.height)
                        mono(p, text, x: textX - dx, y: ty, color: fg, alpha: l.kind == .note ? 0.55 : 1)
                        sol_canvas_pop_clip(p.canvas.raw)
                    }
                }
                // The lines a comment's being written on, marked.
                if let draft, draft.rows.contains(n) {
                    p.fill(r, TerminalPalette.accent, 0.16)
                    p.fill(UIRect(x: r.x, y: r.y, width: 2 * s, height: r.height), TerminalPalette.accent, 1)
                }
            }
            if l.kind != .hunk && selectable {
                rows.append(Row(key: "\(path)#\(n)", rect: r, text: l.text))
                if here && isSelected(rows.count - 1) { p.fill(r, TerminalPalette.accent, 0.25) }
            }
            y += lineH
            guard let worker else { continue }
            for (i, cm) in notes[n] ?? [] {
                let box = UIRect(x: area.x + 30 * s, y: y + 4 * s, width: area.width - 42 * s, height: commentHeight(p, cm, width: area.width))
                if onScreen(box.y, box.height) { drawComment(c, cm, worker: worker, index: i, box: box, live: selectable) }
                y = box.maxY + 6 * s
            }
            if let draft, draft.rows.upperBound == n {
                let box = UIRect(x: area.x + 30 * s, y: y + 4 * s, width: area.width - 42 * s, height: Self.composerH * s)
                if onScreen(box.y, box.height) { drawComposer(c, box: box, rows: draft.rows) }
                composer = box
                y = box.maxY + 6 * s
            }
        }
        return composer
    }

    // MARK: Scrolling long lines sideways

    /// How far each file's diff is scrolled sideways, and how far it can go, in pixels.
    private var scrollX: [String: Float] = [:]
    private var diffScrollMax: [String: Float] = [:]

    // MARK: Selecting lines in the diffs

    private struct Row {
        let key: String
        let rect: UIRect
        let text: String
    }
    private var rows: [Row] = []
    private var anchor: String?
    private var focus: String?
    private var selecting = false

    /// A row's place among every diff line shown: its file's place, then its line's.
    private func order(_ key: String) -> Int? {
        guard let hash = key.lastIndex(of: "#"), let n = Int(key[key.index(after: hash)...]), let f = fileOrder[String(key[..<hash])] else { return nil }
        return f * 1_000_000 + n
    }

    private func isSelected(_ i: Int) -> Bool {
        guard let anchor, let focus, let a = order(anchor), let f = order(focus), let k = order(rows[i].key) else { return false }
        return (min(a, f)...max(a, f)).contains(k)
    }

    var selectedText: String? {
        guard let anchor, let focus, let a = rows.firstIndex(where: { $0.key == anchor }), let f = rows.firstIndex(where: { $0.key == focus }) else { return nil }
        return rows[min(a, f)...max(a, f)].map(\.text).joined(separator: "\r\n")
    }

    // MARK: Mouse and keys

    /// What's under the pointer: the pill, or anywhere on the open panel.
    func contains(x: Float, y: Float) -> Bool {
        (pillRect?.contains(x, y) ?? false) || (panelRect?.contains(x, y) ?? false)
    }

    func wantsHand(x: Float, y: Float) -> Bool? {
        guard contains(x: x, y: y) else { return nil }
        return hits.last { $0.rect.contains(x, y) && $0.run != nil } != nil
    }

    /// A mouse message. True when the pill or panel took it; a press outside the open panel folds it (and goes on).
    func mouse(_ message: UINT, x: Float, y: Float) -> Bool {
        let inside = contains(x: x, y: y)
        let over = inside ? hits.last(where: { $0.rect.contains(x, y) })?.id : nil
        if over != hover { hover = over; invalidate() }
        switch message {
        case Win.WM_LBUTTONDOWN, Win.WM_LBUTTONDBLCLK:
            guard inside else {
                if expanded { collapse() }
                return false
            }
            if let row = rows.first(where: { $0.rect.contains(x, y) }), hits.last(where: { $0.rect.contains(x, y) })?.id.hasPrefix("file.") != true {
                anchor = row.key
                focus = row.key
                selecting = true
                invalidate()
                return true
            }
            anchor = nil
            focus = nil
            if let h = hits.last(where: { $0.rect.contains(x, y) }), let run = h.run { run() }
            invalidate()
            return true
        case Win.WM_MOUSEMOVE:
            if selecting, let row = rows.min(by: { abs($0.rect.midY - y) < abs($1.rect.midY - y) }) {
                if row.key != focus { focus = row.key; invalidate() }
                return true
            }
            return inside
        case Win.WM_LBUTTONUP:
            guard selecting else { return inside }
            selecting = false
            // A click on a line of a Lead's review, without a drag: a comment on it (Shift: on the lines from the one begun).
            if reviewing, let a = anchor, a == focus, let hash = a.lastIndex(of: "#"), let n = Int(a[a.index(after: hash)...]) {
                anchor = nil
                focus = nil
                clickRow(String(a[..<hash]), n, extend: testShift ?? (GetKeyState(Win.VK_SHIFT) < 0))
            }
            invalidate()
            return true
        default:
            return inside
        }
    }

    /// The wheel over the panel: its list scrolls (sideways over a diff with Shift, or a sideways swipe). True if used.
    func wheel(x: Float, y: Float, delta: Float, sideways: Bool, cellWidth: Float) -> Bool {
        guard let panel = panelRect, panel.contains(x, y) else { return pillRect?.contains(x, y) ?? false }
        if sideways, let area = diffAreas.first(where: { $0.rect.contains(x, y) }) {
            scrollX[area.path] = min(max(0, (scrollX[area.path] ?? 0) - delta), diffScrollMax[area.path] ?? 0).rounded()
        } else {
            scrollY = min(max(0, scrollY - delta), scrollMaxY)
        }
        invalidate()
        return true
    }

    /// A key while the panel's open. True if used: Esc (a selection first), ← →, Ctrl+C, Ctrl+A.
    func key(_ key: Int32, ctrl: Bool, copy: (String) -> Void) -> Bool {
        guard expanded else { return false }
        if composing != nil { return composerKey(key, ctrl: ctrl, copy: copy) }
        switch key {
        case Win.VK_ESCAPE:
            if anchor != nil { anchor = nil; focus = nil; invalidate() } else { collapse() }
            return true
        case Win.VK_LEFT where !ctrl: step(-1); return true
        case Win.VK_RIGHT where !ctrl: step(1); return true
        case 0x43 where ctrl:
            guard let text = selectedText else { return false }
            copy(text)
            return true
        case 0x41 where ctrl:
            anchor = rows.first?.key
            focus = rows.last?.key
            invalidate()
            return rows.first != nil
        default:
            return false
        }
    }

    /// Wrapped into `lines` lines at most, the last cut with "…".
    private static func fit(_ p: PanelPaint, _ text: String, pixels: Float, width: Float, lines: Int) -> [String] {
        var out: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty && out.count < lines {
            var cut = rest.endIndex
            if p.width(String(rest), pixels: pixels) > width {
                var lo = 1, hi = rest.count
                while lo < hi {
                    let mid = (lo + hi + 1) / 2
                    if p.width(String(rest.prefix(mid)), pixels: pixels) <= width { lo = mid } else { hi = mid - 1 }
                }
                cut = rest.index(rest.startIndex, offsetBy: lo)
                if out.count < lines - 1, let space = rest[..<cut].lastIndex(of: " ") { cut = rest.index(after: space) }
            }
            var line = String(rest[..<cut])
            rest = rest[cut...]
            if out.count == lines - 1 && !rest.isEmpty {
                while line.count > 1 && p.width(line + "…", pixels: pixels) > width { line.removeLast() }
                line += "…"
                rest = ""
            }
            out.append(line.trimmingCharacters(in: .whitespaces))
        }
        return out
    }

    // MARK: For tests

    var testHits: [String] { hits.map(\.id) }
    func testRect(_ id: String) -> UIRect? { hits.last { $0.id == id }?.rect }
    var testOpen: Set<String> { open }
    /// The diff lines that take a click, as last drawn.
    var testRows: [UIRect] { rows.map(\.rect) }
    /// The comment being written: its file's key, its rows, and what's typed.
    var testComposing: String? { composing.map { "\($0.key) \($0.rows.lowerBound)...\($0.rows.upperBound) " + draftText.text } }
    var testReview: String { review?.devState ?? "-" }
    var testDiffsLoaded: Set<String> { Set(diffs.keys) }
}

extension UIRect {
    func insetBy(_ d: Float) -> UIRect { UIRect(x: x + d, y: y + d, width: max(0, width - d * 2), height: max(0, height - d * 2)) }

    /// Where two rectangles overlap; nil when they don't.
    func intersection(_ o: UIRect) -> UIRect? {
        let x0 = max(x, o.x), y0 = max(y, o.y), x1 = min(maxX, o.maxX), y1 = min(maxY, o.maxY)
        return x1 > x0 && y1 > y0 ? UIRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0) : nil
    }
}
