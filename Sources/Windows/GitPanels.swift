import CCanvas
import Foundation
import WinSDK

/// What's shown over a column's terminal instead of it: Git Changes or Git Graph, as on the Mac. Esc closes it.
protocol ColumnPanel: AnyObject {
    func draw(on canvas: Canvas, in area: UIRect, scale: Float)
    /// True if it dealt with the mouse.
    func mouse(_ message: UINT, x: Float, y: Float, in area: UIRect, scale: Float) -> Bool
    /// Scrolls by lines, up for positive: 3 a wheel notch, and one at a time under a finger.
    func scroll(lines: Int, x: Float, y: Float, in area: UIRect, scale: Float)
    /// True if it dealt with the key. Characters come through `typed`.
    func key(_ key: Int32, shift: Bool, ctrl: Bool) -> Bool
    func typed(_ text: String)
    /// Looks again (the files, the history), as Refresh does.
    func reload()
    /// The pointer has gone somewhere else: nothing stays hovered.
    func mouseLeft()
    /// About ten times a second, while it's in a tab: for work on a timer (a file followed as it changes).
    func tick()
    /// Edits not yet saved, which closing it would lose.
    var hasUnsavedChanges: Bool { get }
    /// Saves them; `done` with whether it worked.
    func save(_ done: @escaping (Bool) -> Void)
}

extension ColumnPanel {
    func mouseLeft() {}
    func tick() {}
    var hasUnsavedChanges: Bool { false }
    func save(_ done: @escaping (Bool) -> Void) { done(true) }
}

/// Drawing in the interface font and in the terminal's, for the panels.
struct PanelPaint {
    let canvas: Canvas, scale: Float
    var fg: UInt32 { TerminalPalette.foreground }

    /// `mono`: in the monospaced font (Cascadia Mono, else Consolas), where the Mac uses its monospaced system font.
    func label(_ text: String, _ r: UIRect, pixels: Float = 12.5, semibold: Bool = false, mono: Bool = false, color: UInt32? = nil, alpha: Float = 1) {
        let units = Array(text.utf16)
        sol_canvas_draw_label(canvas.raw, r.x, r.y, r.width, r.height, units, Int32(units.count), pixels * scale, (semibold ? 1 : 0) | (mono ? 4 : 0), color ?? fg, alpha)
    }

    func width(_ text: String, pixels: Float = 12.5, semibold: Bool = false, mono: Bool = false) -> Float {
        // Measured once for each text, size and weight: the pills and panels ask for the same widths every frame, and
        // laying text out to measure it is what took their time.
        let key = PanelPaint.WidthKey(text: text, pixels: pixels * scale, semibold: semibold, mono: mono)
        if let known = PanelPaint.widths[key] { return known }
        let units = Array(text.utf16)
        let w = sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels * scale, (semibold ? 1 : 0) | (mono ? 4 : 0)).rounded(.up)
        if PanelPaint.widths.count > 4000 { PanelPaint.widths = [:] }
        PanelPaint.widths[key] = w
        return w
    }

    struct WidthKey: Hashable {
        let text: String
        let pixels: Float
        let semibold: Bool
        var mono = false
    }
    nonisolated(unsafe) static var widths: [WidthKey: Float] = [:]

    func icon(_ glyph: UInt16, _ r: UIRect, pixels: Float = 12, color: UInt32? = nil, alpha: Float = 1) {
        sol_canvas_draw_icon(canvas.raw, r.x, r.y, r.width, r.height, glyph, pixels * scale, color ?? fg, alpha)
    }

    /// A background of the window's own, as see-through as the window is (see `sol_canvas_backdrop_rect`).
    func backdrop(_ r: UIRect, _ color: UInt32) {
        sol_canvas_backdrop_rect(canvas.raw, r.x, r.y, r.width, r.height, color)
    }

    func fill(_ r: UIRect, _ color: UInt32, _ alpha: Float, radius: Float = 0) {
        if radius > 0 { sol_canvas_fill_rounded(canvas.raw, r.x, r.y, r.width, r.height, radius * scale, color, alpha) }
        else { sol_canvas_fill_rect(canvas.raw, r.x, r.y, r.width, r.height, color, alpha) }
    }

    /// A line of text in the terminal's font, one cell a character, cut at `maxCells`.
    func mono(_ text: String, x: Float, y: Float, maxCells: Int, color: UInt32, bold: Bool = false) {
        var scalars = Array(text.replacingOccurrences(of: "\t", with: "    ").unicodeScalars.prefix(max(maxCells, 0)).map(\.value))
        guard !scalars.isEmpty else { return }
        var widths = [UInt8](repeating: 1, count: scalars.count)
        sol_canvas_draw_cells(canvas.raw, x, y, &scalars, &widths, Int32(scalars.count), color, bold ? Int32(SOL_STYLE_BOLD) : 0)
    }

    /// A button with an icon, highlighted under the pointer.
    func button(_ glyph: UInt16, _ r: UIRect, hovered: Bool, alpha: Float = 0.75) {
        if hovered { fill(r, fg, 0.10, radius: 4) }
        icon(glyph, r, pixels: 11, alpha: hovered ? 0.95 : alpha)
    }

    /// A pill with words in it.
    func textButton(_ text: String, _ r: UIRect, hovered: Bool, primary: Bool = false, enabled: Bool = true) {
        fill(r, primary ? TerminalPalette.accent : fg, primary ? (enabled ? (hovered ? 1 : 0.85) : 0.35) : (hovered ? 0.14 : 0.08), radius: 5)
        let w = width(text, pixels: 12, semibold: true)
        label(text, UIRect(x: r.x + (r.width - w) / 2, y: r.y, width: w + 2, height: r.height), pixels: 12, semibold: true,
              color: primary ? TerminalPalette.background : nil, alpha: enabled ? 1 : 0.5)
    }
}

/// A change's letter and colour, as the Mac shows them: green added, orange modified, red deleted or conflicted.
enum GitLook {
    static func badge(_ c: Character) -> (letter: String, color: UInt32) {
        switch c {
        case "?": return ("U", 0x72BD78)
        case "A", "C": return ("A", 0x72BD78)
        case "R": return ("R", 0x72BD78)
        case "M", "T": return ("M", 0xE09C54)
        case "D": return ("D", 0xE06B6B)
        case "U": return ("C", 0xE06B6B)
        default: return (String(c), 0xE09C54)
        }
    }

    static func diffColor(_ kind: GitDiffKind) -> UInt32 {
        switch kind {
        case .added: return 0x72BD78
        case .removed: return 0xE06B6B
        case .hunk: return TerminalPalette.accent
        case .header: return TerminalPalette.foreground
        case .context: return TerminalPalette.foreground
        }
    }

    /// "3 hours ago", from git's seconds.
    static func ago(_ date: Date) -> String {
        let s = max(Int(Date().timeIntervalSince(date)), 0)
        func n(_ v: Int, _ unit: String) -> String { "\(v) \(unit)\(v == 1 ? "" : "s") ago" }
        if s < 60 { return "just now" }
        if s < 3600 { return n(s / 60, "minute") }
        if s < 86400 { return n(s / 3600, "hour") }
        if s < 86400 * 30 { return n(s / 86400, "day") }
        if s < 86400 * 365 { return n(s / (86400 * 30), "month") }
        return n(s / (86400 * 365), "year")
    }
}

// MARK: - Git Changes

/// The repository's changes, staged and not, with the selected file's diff beside them and a message to commit with.
final class GitChangesPanel: ColumnPanel {
    /// As the Mac's (and VS Code's) Source Control: what's staged, changes to tracked files, and files git doesn't track.
    /// Also as the Mac's: a repository's worktrees when it has more than one, and a folder that isn't a repository's
    /// repositories inside it.
    enum Section: Equatable { case staged, changes, untracked, worktrees, repos }
    enum Row: Equatable {
        case header(Section, count: Int)
        case file(GitChange, staged: Bool)
        case worktree(GitWorktree)
        case repo(GitRepoSummary)
        /// Reached from a folder's list of repositories: back to it.
        case back(String)
    }
    enum Action: Equatable {
        case stage, unstage, discard, stageAll, unstageAll, stageTracked, stageUntracked, discardAll
        case newWorktree, pruneWorktrees, removeWorktree, openTab
    }

    /// Where it's showing: the repository (or worktree) it was opened on, or one picked since.
    private(set) var place: GitPlace
    /// The repository's worktrees, listed when there's more than one (see Core's GitWorktree), paths as this PC's.
    private(set) var worktrees: [GitWorktree] = []
    /// A folder that isn't a repository: the repositories inside it, to pick from. Nil while it's showing one.
    private(set) var repos: [GitRepoSummary]?
    /// A repository picked from a folder's list: that folder, to go back to.
    private(set) var parent: String?
    /// The sub-tab's title ("Git Changes · api"), when what it shows changes.
    var retitle: (String) -> Void = { _ in }
    /// A new terminal tab in a folder (a worktree's, or a repository's from the list).
    var openTab: ((String) -> Void)?
    /// Asks for a line of text (a new worktree's branch): what to say, and what to do with it.
    var askText: (_ placeholder: String, _ action: @escaping (String) -> (title: String, detail: String), _ done: @escaping (String) -> Void) -> Void = { _, _, _ in }
    /// The tabs whose folders are in each worktree, by its path: names, an agent's marked ✳.
    var tabsIn: ([GitWorktree]) -> [String: [String]] = { _ in [:] }
    private var owners: [String: [String]] = [:]
    private(set) var info: GitInfo?
    private(set) var rows: [Row] = []
    var message = TextFieldState("")
    private(set) var selected: Int?
    private var listScroll = 0, diffScroll = 0
    /// How far the diff is scrolled sideways, in characters; its longest line's length (tabs as four spaces), and how
    /// many characters fit across, as last drawn.
    private var diffColumn = 0, diffWidest = 0, diffAcross = 80
    private(set) var diff: [(kind: GitDiffKind, text: String)] = []
    private var hoveredRow: Int?
    private var hoveredPart: String?
    /// What it's doing ("Committing…"), or what went wrong, said in the bar.
    private(set) var note: String?
    private(set) var problem = false
    /// Draws again; tells the window the status bar's count may have changed; closes it; asks before throwing changes away.
    var invalidate: () -> Void = {}
    var statusChanged: () -> Void = {}
    var close: () -> Void = {}
    var confirm: (_ question: String, _ button: String, _ run: @escaping () -> Void) -> Void = { _, _, run in run() }
    /// Runs on the window's thread.
    var post: (@escaping () -> Void) -> Void = { $0() }
    var cellSize: (width: Float, height: Float) = (8, 16)

    init(place: GitPlace) { self.place = place }

    func reload() {
        if repos != nil { return loadRepos() }
        let at = place.key
        place.run(GitInfo.statusScript, timeout: 20) { [weak self] status, out, _ in
            self?.post {
                guard let self, self.place.key == at else { return }
                self.info = status == 0 ? GitInfo(statusOutput: out) : nil
                // Not a repository: the repositories inside it, to pick from.
                if self.info == nil, GitRepoScan.shouldScan(self.place.dir) { return self.loadRepos() }
                self.rebuild()
                self.loadDiff()
                self.loadWorktrees()
                self.invalidate()
            }
        }
    }

    /// The repository's worktrees, and so the sub-tab's name when it's showing one other than the main checkout.
    private func loadWorktrees() {
        let at = place.key, place = self.place
        place.run(GitWorktree.script, timeout: 30) { [weak self] status, out, _ in
            let list = (status == 0 ? GitWorktree.parse(out) : []).map { w -> GitWorktree in
                var w = w
                w.path = place.localPath(w.path)
                return w
            }
            self?.post {
                guard let self, self.place.key == at else { return }
                let next = list.count > 1 ? list : []
                let owners = place.onHost ? [:] : self.tabsIn(next)
                if next != self.worktrees || owners != self.owners {
                    self.worktrees = next
                    self.owners = owners
                    self.rebuild()
                    self.invalidate()
                }
                self.retitle(self.title)
            }
        }
    }

    /// The repositories inside the folder (again at most every 20 seconds), as a list.
    private func loadRepos() {
        let at = place.key
        RepoScanner.scan(place, maxAge: 20, post: post) { [weak self] found in
            guard let self, self.place.key == at else { return }
            self.info = nil
            self.repos = found
            self.diff = []
            self.rebuild()
            self.retitle(self.title)
            self.invalidate()
        }
    }

    /// The same path however it was written (git's C:/a, Windows' C:\a, either case).
    private static func same(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> String {
            var t = s.replacingOccurrences(of: "\\", with: "/").lowercased()
            while t.count > 1, t.hasSuffix("/") { t.removeLast() }
            return t
        }
        return norm(a) == norm(b)
    }

    /// The checkout this page shows.
    private func isShowing(_ w: GitWorktree) -> Bool { Self.same(w.path, info?.root ?? place.dir) }

    /// Solanum's own worktree, where updates are built (Updater.swift): listed, but not Solanum's to remove from here.
    private func isUpdater(_ w: GitWorktree) -> Bool { !place.onHost && Self.same(w.path, Updater.worktree) }

    /// "Git Changes", or with what it shows when that's a worktree or a repository picked from a folder's list.
    var title: String {
        if parent != nil || (repos != nil && !place.dir.isEmpty) { return "Git Changes \u{00B7} " + AnyPath.name(place.dir) }
        if let shown = worktrees.first(where: isShowing), !shown.isMain { return "Git Changes \u{00B7} " + shown.name }
        return "Git Changes"
    }

    /// Shows another folder here: a worktree, a repository from the list, or back to the list.
    private func retarget(_ dir: String) {
        place = GitPlace(dir: dir, remote: place.remote)
        info = nil
        worktrees = []
        repos = nil
        owners = [:]
        rows = []
        diff = []
        selected = nil
        listScroll = 0
        note = nil
        reload()
        retitle(title)
        invalidate()
    }

    func showWorktree(_ w: GitWorktree) {
        guard !isShowing(w), !w.prunable, !w.bare else { return }
        retarget(w.path)
    }

    func showRepo(_ r: GitRepoSummary) {
        guard repos != nil else { return }
        parent = place.dir
        retarget(r.path)
    }

    func back() {
        guard let p = parent else { return }
        parent = nil
        retarget(p)
    }

    private func rebuild() {
        let before = selected.flatMap { rows.indices.contains($0) ? rows[$0] : nil }
        let changes = info?.changes ?? []
        let staged = changes.filter { $0.staged != "." && $0.staged != "?" }
        let tracked = changes.filter { $0.unstaged != "." && $0.unstaged != "?" }
        let untracked = changes.filter { $0.unstaged == "?" }
        rows = []
        if let parent { rows.append(.back("All repositories in " + AnyPath.name(parent))) }
        if let repos {
            if !repos.isEmpty { rows += [.header(.repos, count: repos.count)] + repos.map { .repo($0) } }
            selected = nil
            return
        }
        if worktrees.count > 1, info != nil { rows += [.header(.worktrees, count: worktrees.count)] + worktrees.map { .worktree($0) } }
        if !staged.isEmpty { rows += [.header(.staged, count: staged.count)] + staged.map { .file($0, staged: true) } }
        if !tracked.isEmpty || untracked.isEmpty { rows += [.header(.changes, count: tracked.count)] + tracked.map { .file($0, staged: false) } }
        if !untracked.isEmpty { rows += [.header(.untracked, count: untracked.count)] + untracked.map { .file($0, staged: false) } }
        // The same file stays selected, or the first there is.
        if let before, case .file(let c, let s) = before {
            selected = rows.firstIndex { if case .file(let d, let t) = $0 { return d.path == c.path && t == s }; return false }
        }
        if selected == nil || !(selected.map { rows.indices.contains($0) } ?? false) { selected = rows.firstIndex { if case .file = $0 { return true }; return false } }
    }

    private var selectedFile: (change: GitChange, staged: Bool)? {
        guard let i = selected, rows.indices.contains(i), case .file(let c, let s) = rows[i] else { return nil }
        return (c, s)
    }

    private func loadDiff() {
        diffScroll = 0
        diffColumn = 0
        guard let f = selectedFile else { diff = []; return }
        let p = RemoteConnection.quote(f.change.path)
        let script = f.staged ? "git diff --cached --no-color -- \(p)"
            : f.change.unstaged == "?" ? "git diff --no-color --no-index -- /dev/null \(p); true" : "git diff --no-color -- \(p)"
        // From the repository's top, which the paths are relative to.
        let top = "cd -- \"$(git rev-parse --show-toplevel)\" && "
        place.run(top + script, timeout: 20) { [weak self] _, out, _ in
            let text = String(decoding: out.prefix(2_000_000), as: UTF8.self)
            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).prefix(20000)
            self?.post {
                guard let self, self.selectedFile?.change.path == f.change.path else { return }
                self.diff = lines.map { (GitDiffKind.of($0), String($0).replacingOccurrences(of: "\t", with: "    ")) }
                self.diffWidest = self.diff.map(\.text.count).max() ?? 0
                if self.diff.allSatisfy({ $0.text.isEmpty }) { self.diff = [(.context, "No changes to show (a binary file, or only its mode changed).")] }
                self.invalidate()
            }
        }
    }

    /// Runs a git command, then looks again.
    private func perform(_ label: String, _ script: String) {
        note = label
        problem = false
        invalidate()
        place.run("cd -- \"$(git rev-parse --show-toplevel)\" && " + script, timeout: 120, errors: true) { [weak self] status, out, err in
            self?.post {
                guard let self else { return }
                if status == 0 {
                    self.note = nil
                } else {
                    let said = (err.isEmpty ? String(decoding: out, as: UTF8.self) : err).trimmingCharacters(in: .whitespacesAndNewlines)
                    self.note = said.split(whereSeparator: \.isNewline).last.map(String.init) ?? "That didn't work."
                    self.problem = true
                }
                self.reload()
                self.statusChanged()
            }
        }
    }

    func act(_ action: Action, on change: GitChange?) {
        let p = change.map { RemoteConnection.quote($0.path) } ?? ""
        switch action {
        case .stage: perform("Staging…", "git add -A -- \(p)")
        case .unstage: perform("Unstaging…", "git restore --staged -- \(p) 2>/dev/null || git rm -q --cached -- \(p)")
        case .stageAll: perform("Staging…", "git add -A")
        case .unstageAll: perform("Unstaging…", "git restore --staged -- . 2>/dev/null || git rm -rq --cached -- .")
        // As the Mac's section links: Changes' Stage All is the tracked files, Untracked's the rest.
        case .stageTracked: perform("Staging…", "git add -u")
        case .stageUntracked: perform("Staging…", "git ls-files -z -o --exclude-standard | xargs -0 git add --")
        case .discardAll:
            let n = info?.changes.filter { $0.unstaged != "." && $0.unstaged != "?" }.count ?? 0
            confirm("Discard all \(n) change\(n == 1 ? "" : "s")? Untracked files stay. This can't be undone.", "Discard All") { [weak self] in
                self?.perform("Discarding…", "git restore -- . 2>/dev/null || git checkout -- .")
            }
        case .newWorktree: promptNewWorktree()
        case .pruneWorktrees: perform("Pruning…", GitWorktree.pruneScript)
        // A row's own (see `act(_:worktree:)`).
        case .removeWorktree, .openTab: break
        case .discard:
            guard let change else { return }
            let untracked = change.unstaged == "?"
            confirm(untracked ? "Delete “\(change.path)”? It isn't tracked, so it's gone for good." : "Throw away your changes to “\(change.path)”?",
                    untracked ? "Delete File" : "Discard Changes") { [weak self] in
                self?.perform("Discarding…", untracked ? "git clean -fdq -- \(p)" : "git restore -- \(p)")
            }
        }
    }

    /// A worktree row's buttons: a tab there, or removing it (asking first, saying how many uncommitted changes go with it).
    func act(_ action: Action, worktree w: GitWorktree) {
        switch action {
        case .openTab: openTab?(w.path)
        case .pruneWorktrees: act(.pruneWorktrees, on: nil)
        case .removeWorktree:
            let n = w.changes ?? 0
            let lost = n > 0 ? "Its \(n) uncommitted change\(n == 1 ? "" : "s") will be lost. " : ""
            confirm("Remove the worktree “\(w.name)”? " + lost + "Its folder is deleted; the branch \(w.shownBranch) stays.", "Remove Worktree") { [weak self] in
                self?.perform("Removing worktree…", GitWorktree.removeScript(path: GitPlace.shPath(w.path), force: n > 0))
            }
        default: break
        }
    }

    /// Asks for a branch (an existing one, or a new one from the current commit) and adds a worktree for it beside the
    /// repository: Projects\app.worktrees\<branch>.
    private func promptNewWorktree() {
        let main = worktrees.first(where: \.isMain)?.path ?? info.map { place.localPath($0.root) } ?? place.dir
        let from = info?.branch ?? "HEAD"
        let beside = AnyPath.name(main) + ".worktrees"
        askText("New worktree's branch, e.g. fix-login", { branch in
            ("Add Worktree “\(branch)”", "an existing branch, or a new one from \(from); in \(beside)")
        }) { [weak self] branch in
            let path = GitWorktree.suggestedPath(repository: GitPlace.shPath(main), branch: branch)
            self?.perform("Adding worktree…", GitWorktree.addScript(path: path, branch: branch))
        }
    }

    /// Commits what's staged, or with nothing staged, everything.
    func commit() {
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { note = "Write a message to commit with."; problem = true; invalidate(); return }
        let stagedAny = rows.contains { if case .file(_, true) = $0 { return true }; return false }
        message = TextFieldState("")
        perform("Committing…", (stagedAny ? "" : "git add -A && ") + "git commit -q -m \(RemoteConnection.quote(text))")
    }

    // Layout

    private func header(_ a: UIRect, _ s: Float) -> UIRect { UIRect(x: a.x, y: a.y, width: a.width, height: (46 * s).rounded()) }
    private func list(_ a: UIRect, _ s: Float) -> UIRect {
        let h = header(a, s), w = min(max((a.width * 0.38).rounded(), 260 * s), a.width - 200 * s)
        return UIRect(x: a.x, y: h.maxY, width: max(w, 160 * s), height: max(a.maxY - h.maxY, 0))
    }
    private func diffArea(_ a: UIRect, _ s: Float) -> UIRect {
        let l = list(a, s)
        return UIRect(x: l.maxX + 1, y: l.y, width: max(a.maxX - l.maxX - 1, 0), height: l.height)
    }
    private func rowHeight(_ s: Float) -> Float { (26 * s).rounded() }
    private func row(_ i: Int, _ a: UIRect, _ s: Float) -> UIRect {
        let l = list(a, s)
        return UIRect(x: l.x, y: l.y + 4 * s + Float(i - listScroll) * rowHeight(s), width: l.width, height: rowHeight(s))
    }
    private func closeButton(_ a: UIRect, _ s: Float) -> UIRect { UIRect(x: a.maxX - 34 * s, y: a.y + 11 * s, width: 24 * s, height: 24 * s) }
    private func refreshButton(_ a: UIRect, _ s: Float) -> UIRect { UIRect(x: a.maxX - 62 * s, y: a.y + 11 * s, width: 24 * s, height: 24 * s) }
    private func commitButton(_ a: UIRect, _ s: Float) -> UIRect { UIRect(x: refreshButton(a, s).x - 96 * s, y: a.y + 10 * s, width: 84 * s, height: 26 * s) }
    private func field(_ a: UIRect, _ s: Float) -> UIRect {
        let start = a.x + 12 * s + titleWidth
        return UIRect(x: start, y: a.y + 9 * s, width: max(commitButton(a, s).x - 10 * s - start, 80 * s), height: 28 * s)
    }
    private var titleWidth: Float = 140
    /// The buttons on a row: on its right, while it's hovered.
    private func rowButtons(_ i: Int, _ a: UIRect, _ s: Float) -> [(Action, UIRect)] {
        let r = row(i, a, s), side = 22 * s
        func at(_ k: Int) -> UIRect { UIRect(x: r.maxX - 8 * s - side * Float(k + 1) - 2 * s * Float(k), y: r.y + (r.height - side) / 2, width: side, height: side) }
        switch rows[i] {
        case .header(let section, let count):
            guard count > 0 else { return [] }
            switch section {
            case .staged: return [(.unstageAll, at(0))]
            case .changes: return [(.stageTracked, at(0)), (.discardAll, at(1))]
            case .untracked: return [(.stageUntracked, at(0))]
            case .worktrees: return [(.newWorktree, at(0))] + (worktrees.contains(where: \.prunable) ? [(.pruneWorktrees, at(1))] : [])
            case .repos: return []
            }
        case .file(_, let staged): return staged ? [(.unstage, at(0))] : [(.stage, at(0)), (.discard, at(1))]
        case .worktree(let w):
            if w.bare { return [] }
            if w.prunable { return [(.pruneWorktrees, at(0))] }
            var out: [(Action, UIRect)] = place.onHost ? [] : [(.openTab, at(0))]
            if !w.isMain, !isShowing(w), !isUpdater(w) { out.append((.removeWorktree, at(out.count))) }
            return out
        case .repo: return place.onHost ? [] : [(.openTab, at(0))]
        case .back: return []
        }
    }
    private func glyph(_ a: Action) -> UInt16 {
        switch a {
        case .stage, .stageAll, .stageTracked, .stageUntracked, .newWorktree: return 0xE710  // +
        case .unstage, .unstageAll: return 0xE738                                           // −
        case .discard, .discardAll: return 0xE7A7                                           // undo
        case .pruneWorktrees, .removeWorktree: return 0xE74D                                // a bin
        case .openTab: return 0xE756                                                        // a prompt
        }
    }

    func draw(on canvas: Canvas, in a: UIRect, scale s: Float) {
        let p = PanelPaint(canvas: canvas, scale: s), fg = p.fg
        p.backdrop(a, TerminalPalette.page)
        sol_canvas_push_clip(canvas.raw, a.x, a.y, a.width, a.height)
        defer { sol_canvas_pop_clip(canvas.raw) }
        // The bar: what this is, the message, Commit.
        let h = header(a, s)
        // On the page's own surface, as the Mac's: set off from what's under it by a hairline inset from the page's
        // rounded edges, so the active sub-tab above runs straight into it.
        p.fill(UIRect(x: a.x + 12 * s, y: h.maxY - 1, width: max(a.width - 24 * s, 0), height: 1), fg, 0.10)
        let title = "Git Changes" + (info.map { " · \($0.branch)" } ?? "")
        titleWidth = min(p.width(title, pixels: 13, semibold: true) + 20 * s, a.width * 0.3)
        p.label(title, UIRect(x: a.x + 12 * s, y: h.y, width: titleWidth - 16 * s, height: h.height), pixels: 13, semibold: true)
        let f = field(a, s)
        p.fill(f, TerminalPalette.background, 1, radius: 5)
        sol_canvas_stroke_rounded(canvas.raw, f.x + 0.5, f.y + 0.5, f.width - 1, f.height - 1, 5 * s, TerminalPalette.accent, 0.6, 1)
        let inner = UIRect(x: f.x + 8 * s, y: f.y, width: f.width - 16 * s, height: f.height)
        FieldPainter(canvas: canvas, scale: s, pixels: 12.5)
            .draw(message, in: inner, focused: true, placeholder: "Message (Ctrl+Enter commits)", placeholderAlpha: 0.4, caretInset: 6, id: "git-message")
        p.textButton("Commit", commitButton(a, s), hovered: hoveredPart == "commit", primary: true, enabled: !(info?.changes.isEmpty ?? true))
        p.button(0xE72C, refreshButton(a, s), hovered: hoveredPart == "refresh")
        p.button(0xE8BB, closeButton(a, s), hovered: hoveredPart == "close")

        // The list.
        let l = list(a, s)
        p.fill(UIRect(x: l.maxX, y: l.y, width: 1, height: l.height), fg, 0.10)
        if info == nil && repos?.isEmpty != false {
            let why = repos != nil ? "Not a git repository, and none are inside it." : "Not a git repository, or git isn't installed."
            p.label(why, UIRect(x: l.x + 14 * s, y: l.y + 10 * s + (parent != nil ? rowHeight(s) : 0), width: l.width - 28 * s, height: 22 * s), alpha: 0.55)
        }
        let now = Int(Date().timeIntervalSince1970)
        for i in rows.indices where i >= listScroll {
            let r = row(i, a, s)
            guard r.y < l.maxY else { break }
            switch rows[i] {
            case .header(let section, let count):
                let titles: [Section: String] = [.staged: "STAGED CHANGES", .changes: "CHANGES", .untracked: "UNTRACKED", .worktrees: "WORKTREES", .repos: "REPOSITORIES"]
                p.label((titles[section] ?? "") + "  \(count)", UIRect(x: r.x + 14 * s, y: r.y + 4 * s, width: r.width - 60 * s, height: r.height - 4 * s),
                        pixels: 11, semibold: true, alpha: 0.5)
            case .back(let title):
                if hoveredRow == i { p.fill(UIRect(x: r.x + 4 * s, y: r.y + 1, width: r.width - 8 * s, height: r.height - 2), fg, 0.06, radius: 5) }
                p.icon(0xE76B, UIRect(x: r.x + 12 * s, y: r.y, width: 14 * s, height: r.height), pixels: 10, color: TerminalPalette.accent)
                p.label(title, UIRect(x: r.x + 30 * s, y: r.y, width: r.width - 40 * s, height: r.height), pixels: 12, semibold: true, color: TerminalPalette.accent)
            case .worktree(let w):
                drawWorktree(w, r, hovered: hoveredRow == i, buttons: hoveredRow == i ? rowButtons(i, a, s).count : 0, now: now, p, s)
            case .repo(let repo):
                drawRepo(repo, r, hovered: hoveredRow == i, buttons: hoveredRow == i ? rowButtons(i, a, s).count : 0, p, s)
            case .file(let c, let staged):
                if selected == i { p.fill(UIRect(x: r.x + 4 * s, y: r.y + 1, width: r.width - 8 * s, height: r.height - 2), TerminalPalette.accent, 0.22, radius: 5) }
                else if hoveredRow == i { p.fill(UIRect(x: r.x + 4 * s, y: r.y + 1, width: r.width - 8 * s, height: r.height - 2), fg, 0.06, radius: 5) }
                let badge = GitLook.badge(staged ? c.staged : (c.unstaged == "?" ? "?" : c.unstaged))
                p.label(badge.letter, UIRect(x: r.x + 14 * s, y: r.y, width: 14 * s, height: r.height), pixels: 12, semibold: true, color: badge.color)
                let name = AnyPath.name(c.path.replacingOccurrences(of: "\\", with: "/")), folder = c.path.contains("/") ? String(c.path[..<c.path.lastIndex(of: "/")!]) : ""
                let nameW = min(p.width(name), r.width - 100 * s)
                p.label(name, UIRect(x: r.x + 34 * s, y: r.y, width: nameW + 2, height: r.height), alpha: c.code == "D" ? 0.6 : 0.95)
                if !folder.isEmpty {
                    p.label(folder, UIRect(x: r.x + 40 * s + nameW, y: r.y, width: max(r.maxX - 70 * s - nameW - 40 * s, 0), height: r.height), pixels: 11.5, alpha: 0.45)
                }
            }
            // A header's Stage All or Unstage All always shows; a file's buttons, when it's hovered or selected; a
            // worktree's or repository's, when it's hovered.
            var isHeader = false, isFile = false
            if case .header = rows[i] { isHeader = true }
            if case .file = rows[i] { isFile = true }
            if isHeader || hoveredRow == i || (isFile && selected == i) {
                for (action, b) in rowButtons(i, a, s) { p.button(glyph(action), b, hovered: hoveredPart == "\(i):\(action)") }
            }
        }

        // The diff.
        let d = diffArea(a, s)
        if let repos, !repos.isEmpty {
            p.label("Pick a repository to see its changes.", UIRect(x: d.x + 16 * s, y: d.y + 12 * s, width: d.width - 32 * s, height: 22 * s), alpha: 0.5)
        }
        sol_canvas_push_clip(canvas.raw, d.x, d.y, d.width, d.height)
        let cellsAcross = Int((d.width - 20 * s) / max(cellSize.width, 1))
        diffAcross = max(cellsAcross, 1)
        diffColumn = min(diffColumn, maxDiffColumn)
        for (k, line) in diff.dropFirst(diffScroll).enumerated() {
            let y = d.y + 6 * s + Float(k) * cellSize.height
            guard y < d.maxY else { break }
            if line.kind == .added || line.kind == .removed {
                p.fill(UIRect(x: d.x, y: y, width: d.width, height: cellSize.height), GitLook.diffColor(line.kind), 0.10)
            }
            p.mono(diffColumn > 0 ? String(line.text.dropFirst(diffColumn)) : line.text, x: d.x + 10 * s, y: y, maxCells: cellsAcross,
                   color: GitLook.diffColor(line.kind))
        }
        sol_canvas_pop_clip(canvas.raw)
        // The list's scrollbar and the diff's.
        let id = "changes:\(ObjectIdentifier(self).hashValue)", rowCount = rows.count, diffCount = diff.count
        let listShows = Int((l.height - 4 * s) / rowHeight(s)), diffShows = Int((d.height - 6 * s) / max(cellSize.height, 1))
        ScrollBars.draw(id: id + ":list", on: canvas, track: l, axis: .vertical, total: Double(rowCount + 2), visible: Double(listShows),
                        offset: Double(listScroll), scale: s) { [weak self] top in
            self?.listScroll = min(max(Int(top.rounded()), 0), max(rowCount - 3, 0))
            self?.invalidate()
        }
        ScrollBars.draw(id: id + ":diff", on: canvas, track: d, axis: .vertical, total: Double(diffCount + 4), visible: Double(diffShows),
                        offset: Double(diffScroll), scale: s) { [weak self] top in
            self?.diffScroll = min(max(Int(top.rounded()), 0), max(diffCount - 5, 0))
            self?.invalidate()
        }
        // Lines longer than it's wide: a sideways bar along its bottom, as the prompt's changes have.
        ScrollBars.draw(id: id + ":diffx", on: canvas, track: d, axis: .horizontal, total: Double(diffWidest + 4), visible: Double(cellsAcross),
                        offset: Double(diffColumn), scale: s) { [weak self] left in
            guard let self else { return }
            self.diffColumn = min(max(Int(left.rounded()), 0), self.maxDiffColumn)
            self.invalidate()
        }
        // What it's doing, or what went wrong.
        if let note {
            let w = min(p.width(note) + 28 * s, a.width - 24 * s)
            let r = UIRect(x: a.x + (a.width - w) / 2, y: a.maxY - 42 * s, width: w, height: 30 * s)
            p.fill(r, problem ? 0x5A2424 : TerminalPalette.chrome, 0.96, radius: 6)
            p.label(note, UIRect(x: r.x + 14 * s, y: r.y, width: w - 28 * s, height: r.height), alpha: 0.95)
        }
    }

    /// A worktree: its folder's name, branch and the tabs in it on the left; against the main checkout, its changes and
    /// its last commit on the right. The one showing is lit; one forgotten (a week without commits, nothing changed) or
    /// gone from disk is faded.
    private func drawWorktree(_ w: GitWorktree, _ r: UIRect, hovered: Bool, buttons: Int, now: Int, _ p: PanelPaint, _ s: Float) {
        let showing = isShowing(w), faded = (w.prunable || w.isStale(now: now)) && !hovered
        let box = UIRect(x: r.x + 4 * s, y: r.y + 1, width: r.width - 8 * s, height: r.height - 2)
        if showing { p.fill(box, TerminalPalette.accent, 0.16, radius: 5) } else if hovered { p.fill(box, p.fg, 0.06, radius: 5) }
        let alpha: Float = faded ? 0.5 : 1
        p.icon(w.isMain ? 0xE80F : 0xE8AB, UIRect(x: r.x + 12 * s, y: r.y, width: 16 * s, height: r.height), pixels: 11,
               color: showing ? TerminalPalette.accent : nil, alpha: (showing ? 1 : 0.6) * alpha)
        // The right first, from the right end (past the buttons while hovered): last commit, changes, against main.
        var right = r.maxX - 10 * s - Float(buttons) * 24 * s
        func put(_ text: String, color: UInt32? = nil, a: Float = 0.5, semibold: Bool = false) {
            let w = p.width(text, pixels: 11, semibold: semibold)
            guard right - w > r.x + 120 * s else { return }
            right -= w
            p.label(text, UIRect(x: right, y: r.y, width: w + 2, height: r.height), pixels: 11, semibold: semibold, color: color, alpha: a * alpha)
            right -= 10 * s
        }
        if w.prunable { put("folder gone", color: 0xE06B6B, a: 0.9, semibold: true) }
        else if buttons == 0, let age = w.lastCommit { put(age) }
        if let n = w.changes { if n == 0 { put("clean") } else { put("\(n) changed", color: GitLook.badge("M").color, a: 0.95, semibold: true) } }
        if !w.isMain, let ahead = w.ahead, let behind = w.behind {
            if ahead == 0 && behind == 0 { put("even") }
            else {
                if behind > 0 { put("\u{2193}\(behind)", color: GitLook.badge("M").color, a: 0.95, semibold: true) }
                if ahead > 0 { put("\u{2191}\(ahead)", color: TerminalPalette.accent, a: 0.95, semibold: true) }
            }
        }
        // Then the left: name, branch, and who's in it.
        var x = r.x + 34 * s
        let title = isUpdater(w) ? "Solanum's updates" : w.name
        let nameW = min(p.width(title, pixels: 12.5, semibold: true), max(right - x, 30 * s))
        p.label(title, UIRect(x: x, y: r.y, width: nameW + 2, height: r.height), pixels: 12.5, semibold: true, alpha: 0.95 * alpha)
        x += nameW + 8 * s
        if right - x > 30 * s, title != w.shownBranch {
            let branch = w.shownBranch + (w.locked ? " \u{00B7} locked" : "")
            let bw = min(p.width(branch, pixels: 11.5), right - x)
            p.label(branch, UIRect(x: x, y: r.y, width: bw + 2, height: r.height), pixels: 11.5, alpha: 0.5 * alpha)
            x += bw + 8 * s
        }
        var who = owners[w.path].map { $0.joined(separator: ", ") } ?? ""
        if showing { who = who.isEmpty ? "showing" : "showing \u{00B7} " + who }
        if !who.isEmpty, right - x > 30 * s {
            p.label(who, UIRect(x: x, y: r.y, width: right - x, height: r.height), pixels: 11, color: showing ? TerminalPalette.accent : nil, alpha: (showing ? 0.9 : 0.5) * alpha)
        }
    }

    /// A repository inside the folder: where it is, its branch; its changes and how it stands against its upstream.
    private func drawRepo(_ repo: GitRepoSummary, _ r: UIRect, hovered: Bool, buttons: Int, _ p: PanelPaint, _ s: Float) {
        if hovered { p.fill(UIRect(x: r.x + 4 * s, y: r.y + 1, width: r.width - 8 * s, height: r.height - 2), p.fg, 0.06, radius: 5) }
        p.icon(0xE8AB, UIRect(x: r.x + 12 * s, y: r.y, width: 16 * s, height: r.height), pixels: 11, color: TerminalPalette.accent, alpha: 0.85)
        var right = r.maxX - 10 * s - Float(buttons) * 24 * s
        func put(_ text: String, color: UInt32? = nil, a: Float = 0.5, semibold: Bool = false) {
            let w = p.width(text, pixels: 11, semibold: semibold)
            guard right - w > r.x + 120 * s else { return }
            right -= w
            p.label(text, UIRect(x: right, y: r.y, width: w + 2, height: r.height), pixels: 11, semibold: semibold, color: color, alpha: a)
            right -= 10 * s
        }
        if buttons == 0, let age = repo.lastCommit { put(age) }
        if let n = repo.changes, n > 0 { put("\(n) changed", color: GitLook.badge("M").color, a: 0.95, semibold: true) }
        if let behind = repo.behind, behind > 0 { put("\u{2193}\(behind)", color: GitLook.badge("M").color, a: 0.95, semibold: true) }
        if let ahead = repo.ahead, ahead > 0 { put("\u{2191}\(ahead)", color: TerminalPalette.accent, a: 0.95, semibold: true) }
        if repo.worktrees > 0 { put("\(repo.worktrees) worktree\(repo.worktrees == 1 ? "" : "s")") }
        var x = r.x + 34 * s
        let sep: Character = place.onHost ? "/" : "\\"
        let base = place.dir.last == sep ? place.dir : place.dir + String(sep)
        let name = repo.path.hasPrefix(base) ? String(repo.path.dropFirst(base.count)) : repo.name
        let nameW = min(p.width(name, pixels: 12.5, semibold: true), max(right - x, 30 * s))
        p.label(name, UIRect(x: x, y: r.y, width: nameW + 2, height: r.height), pixels: 12.5, semibold: true, alpha: 0.95)
        x += nameW + 8 * s
        if right - x > 30 * s, !repo.branch.isEmpty {
            p.label(repo.detached ? "at " + repo.branch : repo.branch, UIRect(x: x, y: r.y, width: right - x, height: r.height), pixels: 11.5, alpha: 0.5)
        }
    }

    func mouse(_ message: UINT, x: Float, y: Float, in a: UIRect, scale s: Float) -> Bool {
        let hoverBefore = (hoveredRow, hoveredPart)
        hoveredPart = nil
        hoveredRow = nil
        if closeButton(a, s).contains(x, y) { hoveredPart = "close" }
        else if refreshButton(a, s).contains(x, y) { hoveredPart = "refresh" }
        else if commitButton(a, s).contains(x, y) { hoveredPart = "commit" }
        else if list(a, s).contains(x, y) {
            hoveredRow = rows.indices.first { $0 >= listScroll && row($0, a, s).contains(x, y) }
            if let i = hoveredRow, let hit = rowButtons(i, a, s).first(where: { $0.1.contains(x, y) }) { hoveredPart = "\(i):\(hit.0)" }
        }
        if message == Win.WM_LBUTTONUP {
            switch hoveredPart {
            case "close": close()
            case "refresh": reload()
            case "commit": commit()
            default:
                if let i = hoveredRow {
                    if let hit = rowButtons(i, a, s).first(where: { $0.1.contains(x, y) }) {
                        switch rows[i] {
                        case .file(let c, _): act(hit.0, on: c)
                        case .worktree(let w): act(hit.0, worktree: w)
                        case .repo(let r): if hit.0 == .openTab { openTab?(r.path) }
                        default: act(hit.0, on: nil)
                        }
                    } else {
                        switch rows[i] {
                        case .file:
                            selected = i
                            loadDiff()
                        case .worktree(let w): showWorktree(w)
                        case .repo(let r): showRepo(r)
                        case .back: back()
                        case .header: break
                        }
                    }
                }
            }
        }
        if hoverBefore.0 != hoveredRow || hoverBefore.1 != hoveredPart || message != Win.WM_MOUSEMOVE { invalidate() }
        return true
    }

    /// As far sideways as the diff goes: its longest line's end in view, with a little room after it.
    private var maxDiffColumn: Int { max(diffWidest + 4 - diffAcross, 0) }

    /// A touchpad's sideways swipe or a tilting wheel (or Shift with the wheel) over the diff: its long lines move along.
    func scrollSideways(columns: Int) {
        let next = min(max(diffColumn + columns, 0), maxDiffColumn)
        guard next != diffColumn else { return }
        diffColumn = next
        invalidate()
    }

    func scroll(lines: Int, x: Float, y: Float, in a: UIRect, scale s: Float) {
        if diffArea(a, s).contains(x, y), GetKeyState(Win.VK_SHIFT) < 0 {
            return scrollSideways(columns: -lines * 4)
        }
        if diffArea(a, s).contains(x, y) {
            diffScroll = min(max(diffScroll - lines, 0), max(diff.count - 5, 0))
        } else {
            listScroll = min(max(listScroll - lines, 0), max(rows.count - 3, 0))
        }
        invalidate()
    }

    func key(_ key: Int32, shift: Bool, ctrl: Bool) -> Bool {
        switch key {
        case Win.VK_ESCAPE: close()
        case Win.VK_RETURN: if ctrl || !message.text.isEmpty { commit() }
        case Win.VK_UP, Win.VK_DOWN:
            let files = rows.indices.filter { if case .file = rows[$0] { return true }; return false }
            guard !files.isEmpty else { return true }
            let at = selected.flatMap { files.firstIndex(of: $0) } ?? -1
            selected = files[min(max(at + (key == Win.VK_UP ? -1 : 1), 0), files.count - 1)]
            loadDiff()
        // The message's keys, as any text field's: selecting, by word, cut, copy and paste, undo and redo.
        default: if message.key(key, shift: shift, ctrl: ctrl) == .pass { return ctrl }
        }
        invalidate()
        return true
    }

    func typed(_ text: String) {
        message.insert(text.filter { !$0.isNewline })
        invalidate()
    }

    /// The window's mouse in the message (see `DrawnFields`).
    func editField(_ id: String, _ change: (inout TextFieldState) -> Void) -> Bool {
        guard id == "git-message" else { return false }
        change(&message)
        return true
    }

    // For tests
    /// A worktree added for a branch, as New Worktree… would once it's typed.
    func addWorktreeForTesting(_ branch: String) {
        let main = worktrees.first(where: \.isMain)?.path ?? info.map { place.localPath($0.root) } ?? place.dir
        perform("Adding worktree…", GitWorktree.addScript(path: GitWorktree.suggestedPath(repository: GitPlace.shPath(main), branch: branch), branch: branch))
    }
    /// A worktree removed without asking.
    func removeWorktreeForTesting(_ name: String) {
        guard let w = worktrees.first(where: { $0.name == name }) else { return }
        perform("Removing worktree…", GitWorktree.removeScript(path: GitPlace.shPath(w.path), force: true))
    }
    var diffColumnForTesting: Int { diffColumn }
    var fileRows: [(path: String, staged: Bool)] { rows.compactMap { if case .file(let c, let s) = $0 { return (c.path, s) }; return nil } }
    func select(path: String, staged: Bool) {
        selected = rows.firstIndex { if case .file(let c, let s) = $0 { return c.path == path && s == staged }; return false }
        loadDiff()
    }
}

