import AppKit

// Git Changes (⌃⌘S, or the status bar's list of changes): the repository's state as a page in a tab above the
// terminal, like the Git Graph. The branch and how it stands against its upstream on top, then the changed files
// grouped as git groups them. Clicking a file unfolds its changes right there; a button opens them side by side in
// a sub-tab. It keeps itself current while it's showing. The same page shows one commit from the Git Graph.
// A repository with more than one worktree lists them under the branch, as a table: each one's name, branch and folder,
// how it stands against the main checkout, its work (lines changed since it parted from main) and who's in it (this tab,
// a Projects worker and its state, the Lead, other tabs). Clicking one shows its changes here instead, as does picking
// it in Showing:; its buttons show its Git Graph, open a tab there, compare it with main, merge a worker that's ready
// (as merge_worker does, telling the Lead) and remove it. The repository's name in the header switches to the
// repositories beside it. The commit box is one line at the bottom until a message is being written.

/// `git status`, parsed: each file once per place it has changes (a file can be both staged and changed again).
struct GitStatusReport: Equatable {
    struct Entry: Equatable {
        let path: String
        /// What a renamed or copied file was called.
        var oldPath: String?
        /// M, A, D, R, C, T, U (conflict) or ? (untracked).
        let code: Character
        /// Lines added and removed; nil when git doesn't count them (binary files, untracked files).
        var added: Int?
        var removed: Int?
    }

    var root = ""
    var branch = ""
    var detached = false
    var upstream: String?
    var ahead = 0
    var behind = 0
    var lastCommit: String?
    var lastCommitDate: String?
    var conflicts: [Entry] = []
    var staged: [Entry] = []
    var changed: [Entry] = []
    var untracked: [Entry] = []

    /// Set when this is one commit's files (in `changed`) rather than the working tree. A worktree compared with the
    /// main one (Compare) is one too, with no hash: its files as they are now against where it parted from main.
    struct Commit: Equatable {
        let hash: String
        let short: String
        let author: String
        let date: String
        let subject: String
        /// What it's compared with: its first parent, or the empty tree for a repository's first commit.
        let base: String
    }
    var commit: Commit?
    /// A worktree compared with the main checkout: its files against the commit it parted from, uncommitted ones too.
    var isComparison: Bool { commit?.hash.isEmpty == true }

    var isClean: Bool { conflicts.isEmpty && staged.isEmpty && changed.isEmpty && untracked.isEmpty }

    /// The top folder; status; staged and unstaged line counts; the last commit, split by the record separator.
    static let script = """
    git rev-parse --show-toplevel && git status --porcelain=v2 --branch -z \(GitWorktree.statusPathspec) && printf '\\036' && git diff --cached --numstat -z \
    && printf '\\036' && git diff --numstat -z && printf '\\036' && { git log -1 --format='%s%x00%cr' 2>/dev/null; true; }
    """

    /// The top folder, the commit and what it's compared with; the files changed; their line counts.
    static func script(commit hash: String) -> String {
        """
        h=\(shellQuote(hash)); base=$(git rev-parse -q --verify "$h^" || git hash-object -t tree /dev/null)
        git rev-parse --show-toplevel && git log -1 --format='%H%x1f%h%x1f%an%x1f%ar%x1f%s' "$h" && printf '%s\\036' "$base" \
        && git diff --name-status -M -z "$base" "$h" && printf '\\036' && git diff --numstat -M -z "$base" "$h"
        """
    }

    init?(commitOutput: Data) {
        let parts = String(decoding: commitOutput, as: UTF8.self).components(separatedBy: "\u{1E}")
        guard parts.count == 3 else { return nil }
        let head = parts[0].components(separatedBy: "\n")
        guard head.count == 3, head[0].hasPrefix("/") else { return nil }
        let f = head[1].components(separatedBy: "\u{1F}")
        guard f.count == 5 else { return nil }
        root = head[0]
        commit = Commit(hash: f[0], short: f[1], author: f[2], date: f[3], subject: f[4], base: head[2])
        changed = Self.nameStatus(parts[1], lines: Self.lineCounts(parts[2]))
    }

    /// A worktree against the main checkout's commit (where it parted from it), its uncommitted changes included: the
    /// top folder, its branch, that commit; the files changed; their line counts.
    static func compareScript(main: String) -> String {
        """
        b=$(git -C \(shellQuote(main)) rev-parse -q --verify HEAD) && mb=$(git merge-base "$b" HEAD) || exit 1
        git rev-parse --show-toplevel && { git symbolic-ref -q --short HEAD || git rev-parse --short HEAD; } && printf '%s\\036' "$mb" \\
        && git diff --name-status -M -z "$mb" && printf '\\036' && git diff --numstat -M -z "$mb"
        """
    }

    init?(compareOutput: Data, against mainName: String) {
        let parts = String(decoding: compareOutput, as: UTF8.self).components(separatedBy: "\u{1E}")
        guard parts.count == 3 else { return nil }
        let head = parts[0].components(separatedBy: "\n")
        guard head.count == 3, head[0].hasPrefix("/") else { return nil }
        root = head[0]
        branch = head[1]
        let name = (root as NSString).lastPathComponent
        commit = Commit(hash: "", short: String(head[2].prefix(7)), author: "", date: "", subject: "\(name) against \(mainName)", base: head[2])
        changed = Self.nameStatus(parts[1], lines: Self.lineCounts(parts[2]))
    }

    /// `git diff --name-status -z`: "M<NUL>path<NUL>", or for a rename or copy "R100<NUL>old<NUL>new<NUL>".
    private static func nameStatus(_ s: String, lines: [String: (Int?, Int?)]) -> [Entry] {
        var out: [Entry] = []
        let names = s.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var i = 0
        while i + 1 < names.count {
            guard let code = names[i].first else { break }
            let moved = code == "R" || code == "C"
            guard !moved || i + 2 < names.count else { break }
            let path = moved ? names[i + 2] : names[i + 1]
            out.append(Entry(path: path, oldPath: moved ? names[i + 1] : nil, code: code, added: lines[path]?.0, removed: lines[path]?.1))
            i += moved ? 3 : 2
        }
        return out
    }

    init?(output: Data) {
        let parts = String(decoding: output, as: UTF8.self).components(separatedBy: "\u{1E}")
        guard parts.count == 4, let nl = parts[0].firstIndex(of: "\n") else { return nil }
        root = String(parts[0][..<nl])
        guard root.hasPrefix("/") else { return nil }
        let stagedLines = Self.lineCounts(parts[1]), changedLines = Self.lineCounts(parts[2])
        var oid = ""
        let fields = parts[0][parts[0].index(after: nl)...].split(separator: "\0", omittingEmptySubsequences: false)
        var i = 0
        func entry(_ path: String, old: String? = nil, code: Character, lines: [String: (Int?, Int?)]) -> Entry {
            Entry(path: path, oldPath: old, code: code, added: lines[path]?.0, removed: lines[path]?.1)
        }
        while i < fields.count {
            let f = fields[i]
            i += 1
            if f.hasPrefix("# branch.oid ") {
                oid = String(f.dropFirst(13))
            } else if f.hasPrefix("# branch.head ") {
                branch = String(f.dropFirst(14))
            } else if f.hasPrefix("# branch.upstream ") {
                upstream = String(f.dropFirst(18))
            } else if f.hasPrefix("# branch.ab ") {
                let ab = f.dropFirst(12).split(separator: " ")
                if ab.count == 2 {
                    ahead = Int(ab[0].dropFirst()) ?? 0
                    behind = Int(ab[1].dropFirst()) ?? 0
                }
            } else if let kind = f.first, "12u".contains(kind), f.dropFirst().first == " " {
                // Fields before the path: 8 for ordinary entries, 9 for renames/copies, 10 for conflicts.
                let n = kind == "1" ? 8 : kind == "2" ? 9 : 10
                let p = f.split(separator: " ", maxSplits: n, omittingEmptySubsequences: false)
                var old: String?
                if kind == "2", i < fields.count { old = String(fields[i]); i += 1 }
                guard p.count == n + 1, p[1].count == 2 else { continue }
                let path = String(p[n])
                if kind == "u" {
                    conflicts.append(entry(path, code: "U", lines: [:]))
                    continue
                }
                let x = p[1].first!, y = p[1].last!
                if x != "." { staged.append(entry(path, old: old, code: x, lines: stagedLines)) }
                if y != "." { changed.append(entry(path, code: y, lines: changedLines)) }
            } else if f.hasPrefix("? ") {
                untracked.append(entry(String(f.dropFirst(2)), code: "?", lines: [:]))
            }
        }
        if branch == "(detached)" {
            detached = true
            branch = String(oid.prefix(7))
        }
        let log = parts[3].trimmingCharacters(in: .newlines).components(separatedBy: "\0")
        if log.count == 2, !log[0].isEmpty {
            lastCommit = log[0]
            lastCommitDate = log[1]
        }
    }

    /// `git diff --numstat -z`: "added<TAB>removed<TAB>path", or for a rename an empty path and then both names.
    private static func lineCounts(_ s: String) -> [String: (Int?, Int?)] {
        var out: [String: (Int?, Int?)] = [:]
        let f = s.split(separator: "\0", omittingEmptySubsequences: false)
        var i = 0
        while i < f.count {
            let p = f[i].split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            i += 1
            guard p.count == 3 else { continue }
            var path = String(p[2])
            if path.isEmpty, i + 1 < f.count {
                path = String(f[i + 1])
                i += 2
            }
            out[path] = (Int(p[0]), Int(p[1]))
        }
        return out
    }
}

/// One line of a file's changes, as unfolded under its row.
struct GitDiffLine: Equatable {
    enum Kind { case hunk, added, removed, context, note }
    let kind: Kind
    var old: Int?
    var new: Int?
    let text: String

    /// Lines shown per file; past that, opening it in a tab shows them all.
    static let limit = 3000

    /// `git diff` output: what's in its hunks, without the file headers. A conflict's combined diff has a column
    /// per side and "@@@" hunks, so its lines have no single old and new number.
    static func parse(_ output: Data) -> [GitDiffLine] {
        var out: [GitDiffLine] = []
        var old = 0, new = 0, columns = 1, inHunk = false
        for raw in String(decoding: output, as: UTF8.self).components(separatedBy: "\n") {
            if raw.hasPrefix("Binary files ") || raw.hasPrefix("GIT binary patch") {
                return [GitDiffLine(kind: .note, text: "Binary file: no text changes to show.")]
            }
            if raw.hasPrefix("@@") {
                inHunk = true
                columns = raw.hasPrefix("@@@") ? 2 : 1
                if columns == 1 {
                    // "@@ -12,3 +14,5 @@ the function it's in"
                    let f = raw.split(separator: " ")
                    if f.count > 2 {
                        old = Int(f[1].dropFirst().split(separator: ",").first ?? "") ?? 0
                        new = Int(f[2].dropFirst().split(separator: ",").first ?? "") ?? 0
                    }
                }
                out.append(GitDiffLine(kind: .hunk, text: raw))
                continue
            }
            guard inHunk, !raw.isEmpty, !raw.hasPrefix("\\") else { continue }
            let prefix = raw.prefix(columns), text = String(raw.dropFirst(columns))
            if out.count >= limit {
                out.append(GitDiffLine(kind: .note, text: "Showing the first \(limit) lines. Open it in a tab to see them all."))
                break
            }
            if columns > 1 {
                out.append(GitDiffLine(kind: prefix.contains("+") ? .added : prefix.contains("-") ? .removed : .context, text: text))
            } else if prefix == "+" {
                out.append(GitDiffLine(kind: .added, new: new, text: text))
                new += 1
            } else if prefix == "-" {
                out.append(GitDiffLine(kind: .removed, old: old, text: text))
                old += 1
            } else {
                out.append(GitDiffLine(kind: .context, old: old, new: new, text: text))
                old += 1
                new += 1
            }
        }
        return out
    }

    /// The command for one file: what's staged, what isn't, (for an untracked file) all of it as new, or what a
    /// commit changed against `base`.
    static func script(for e: GitStatusReport.Entry, mode: EditorMode, base: String?) -> String {
        let quoted = shellQuote(":(literal)" + e.path)
        let diff = "git diff --no-color --no-ext-diff"
        let staged = mode == .stagedDiff
        let command: String
        if case .commitDiff(let hash) = mode, let base {
            // No hash: a worktree compared with main, so its files as they are now.
            command = "\(diff) -M \(shellQuote(base)) \(hash.isEmpty ? "" : shellQuote(hash)) -- \(quoted)" + (e.oldPath.map { " " + shellQuote(":(literal)" + $0) } ?? "")
        } else if e.code == "?" {
            command = "\(diff) --no-index -- /dev/null \(shellQuote(e.path))"
        } else if staged {
            // Both names, or a rename would look like a whole new file.
            command = "\(diff) --cached -M -- \(quoted)" + (e.oldPath.map { " " + shellQuote(":(literal)" + $0) } ?? "")
        } else {
            command = "\(diff) -- \(quoted)"
        }
        return command + " | head -n \(limit + 20)"
    }
}

/// The page itself, scrolling.
final class GitStatusView: NSView {
    private let scroll = NSScrollView()
    private let rowsView: GitStatusRowsView
    private let commitBox = GitCommitBox()
    private let runner: GitRunner
    /// Asks for a fresh report; every few seconds while it's showing.
    var onRefresh: (() -> Void)?
    /// Types a git command in this tab's terminal (when one failed for want of a password, say).
    var onRunInTerminal: ((String) -> Void)?
    private var timer: Timer?
    private var report: GitStatusReport?
    /// What's running (the commit box says so, and its buttons wait).
    private var busy: String? { didSet { report.map { commitBox.update($0, busy: busy) } } }

    /// A file's full path was clicked (or chosen from its menu) to be shown this way.
    var onOpen: ((String, EditorMode) -> Void)? {
        get { rowsView.onOpen }
        set { rowsView.onOpen = newValue }
    }
    /// A worktree was clicked: show its changes on this page.
    var onShowWorktree: ((String) -> Void)? {
        get { rowsView.onShowWorktree }
        set { rowsView.onShowWorktree = newValue }
    }
    /// A new terminal tab in a worktree's folder.
    var onOpenTab: ((String) -> Void)? {
        get { rowsView.onOpenTab }
        set { rowsView.onOpenTab = newValue }
    }
    /// The top folder of the checkout shown.
    var root: String? { report?.root }
    /// Reached from a folder's list of repositories: a link back to it, on top.
    var back: (title: String, action: () -> Void)? {
        didSet {
            guard comparing == nil else { return }
            rowsView.backTitle = back?.title
            rowsView.onBack = back?.action
        }
    }
    /// Another repository picked from the header's button: shown here instead.
    var onShowRepo: ((String) -> Void)?
    /// The folder this repository was picked from (its list's), where the header's button looks for the others; the
    /// main checkout's own folder otherwise.
    var repoParent: String?
    private var repoChoices: (parent: String, repos: [GitRepoSummary])?
    /// A worktree compared with main is showing (Compare), in place of the checkout's changes.
    private var comparing: GitWorktree?

    init(runner: GitRunner) {
        self.runner = runner
        rowsView = GitStatusRowsView(runner: runner)
        super.init(frame: .zero)
        commitBox.isHidden = true
        addSubview(commitBox)
        commitBox.onCommit = { [weak self] push in self?.commit(thenPush: push) }
        commitBox.onPull = { [weak self] in self?.perform(.pull) }
        commitBox.onPush = { [weak self] in self?.perform(.push(upstream: self?.report?.upstream != nil)) }
        commitBox.onHeightChange = { [weak self] in self?.needsLayout = true }
        rowsView.onAction = { [weak self] action in self?.perform(action) }
        rowsView.onPickRepo = { [weak self] rect in self?.pickRepo(at: rect) }
        rowsView.onCompare = { [weak self] w in self?.compare(w) }
        rowsView.onMerge = { [weak self] w, worker in self?.merge(w, worker) }
        scroll.documentView = rowsView
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { timer?.invalidate() }

    override var isFlipped: Bool { true }
    /// Takes focus so ⌘W and the other editor commands reach the editor around it.
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil else { return }
        // Catches changes the sidebar wouldn't report (it may be hidden, or on another folder).
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            if NSApp.isActive { self?.onRefresh?() }
        }
        timer?.tolerance = 1
    }

    func show(_ report: GitStatusReport) {
        self.report = report
        if rowsView.repoName.isEmpty { rowsView.repoName = (report.root as NSString).lastPathComponent }
        // While a worktree is compared, the checkout's changes wait behind it.
        guard comparing == nil else { return commitBox.update(report, busy: busy) }
        apply(report)
    }

    private func apply(_ report: GitStatusReport) {
        // A commit's files are history: nothing to stage or commit there.
        let editable = report.commit == nil
        if commitBox.isHidden == editable { commitBox.isHidden = !editable; needsLayout = true }
        commitBox.update(self.report ?? report, busy: busy)
        rowsView.editable = editable
        rowsView.report = report
        rowsView.fitSize()
    }

    /// The tab this page's window shows (the page is in it).
    private var activeTab: TabSession? { (window?.windowController as? TerminalWindowController)?.activeTab }

    /// The repository's worktrees (one, usually: then none are listed), with who's in each: Projects workers, Leads,
    /// this tab and the other tabs whose shells are there.
    func showWorktrees(_ list: [GitWorktree]) {
        let local = runner.remote == nil
        let tab = activeTab
        rowsView.owners = local ? Self.tabNames(for: list, excluding: tab) : [:]
        rowsView.workers = local ? GitWho.workers() : [:]
        rowsView.leads = local ? GitWho.leads(in: list.map(\.path)) : []
        rowsView.here = local ? tab?.focusedPane.currentDirectory.flatMap { GitWho.holder(of: $0, in: list.map(\.path)) } : nil
        if let main = list.first(where: \.isMain) { rowsView.repoName = (main.path as NSString).lastPathComponent }
        rowsView.worktrees = list.count > 1 ? GitWorktree.sortedForDisplay(list, now: Int(Date().timeIntervalSince1970)) : []
    }

    /// The tabs whose shells are in each worktree (the deepest one holding their folder), by its path. A tab running
    /// an agent there is marked ✳. `excluding`: this window's tab, which the table marks "this tab" instead.
    static func tabNames(for list: [GitWorktree], excluding: TabSession? = nil) -> [String: [String]] {
        guard list.count > 1 else { return [:] }
        var out: [String: [String]] = [:]
        for tab in ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs) where tab !== excluding && tab.worker == nil {
            for p in tab.panes where p.remote == nil {
                guard let dir = p.currentDirectory,
                      let w = list.filter({ dir == $0.path || dir.hasPrefix($0.path + "/") }).max(by: { $0.path.count < $1.path.count }) else { continue }
                let title = String((tab.customTitle ?? tab.title).drop { !$0.isLetter && !$0.isNumber })
                let name = (p.agent != nil && p.pty?.hasForegroundJob == true ? "✳ " : "") + title
                if !(out[w.path] ?? []).contains(name) { out[w.path, default: []].append(name) }
            }
        }
        return out
    }

    func applyTheme() {
        rowsView.needsDisplay = true
        commitBox.applyTheme()
    }

    override func layout() {
        super.layout()
        // The commit box at the bottom (one line until a message is being written), so the changes come first.
        let h = commitBox.isHidden ? 0 : commitBox.preferredHeight
        scroll.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - h)
        commitBox.frame = NSRect(x: 0, y: bounds.height - h, width: bounds.width, height: h)
        rowsView.fitSize()
    }

    // MARK: Other repositories, comparing and merging

    /// The header's repository button: the repositories in the folder this one is in (or was picked from), the one
    /// shown checked; picking one shows it here.
    private func pickRepo(at rect: NSRect) {
        guard let root = report?.root else { return }
        let main = rowsView.worktrees.first(where: \.isMain)?.path ?? root
        let parent = repoParent ?? (main as NSString).deletingLastPathComponent
        let show = { [weak self] (repos: [GitRepoSummary]) in
            guard let self else { return }
            let menu = NSMenu()
            for r in repos {
                let item = ActionMenuItem(r.relativePath(from: parent)) { [weak self] in
                    if r.path != main { self?.onShowRepo?(r.path) }
                }
                item.state = r.path == main ? .on : .off
                menu.addItem(item)
            }
            if repos.isEmpty {
                let none = NSMenuItem(title: "No repositories in \(FilePaths.abbreviate(parent, home: self.runner.fileSystem.home))", action: nil, keyEquivalent: "")
                none.isEnabled = false
                menu.addItem(none)
            }
            ThemedDropdown.show(menu, at: NSPoint(x: rect.minX, y: rect.maxY + 4), in: self.rowsView)
        }
        if let c = repoChoices, c.parent == parent { return show(c.repos) }
        guard GitRepoScan.shouldScan(parent) else { return show([]) }
        let script = GitRepoScan.script(root: parent, home: runner.remote == nil ? NSHomeDirectory() : nil)
        GitRunner(dir: parent, remote: runner.remote).run(script, timeout: 30) { [weak self] _, out, _ in
            let repos = GitRepoScan.folded(GitRepoScan.parse(out, root: parent)).filter { !$0.linked }
            self?.repoChoices = (parent, repos)
            show(repos)
        }
    }

    /// Compare: the worktree's files against where it parted from the main checkout's commit (its uncommitted changes
    /// too), shown here with a link back.
    private func compare(_ w: GitWorktree) {
        guard let main = rowsView.worktrees.first(where: \.isMain) else { return }
        let there = GitRunner(dir: w.path, remote: runner.remote)
        there.run(GitStatusReport.compareScript(main: main.path), timeout: 30) { [weak self] status, out, err in
            guard let self else { return }
            guard status == 0, let r = GitStatusReport(compareOutput: out, against: main.branch ?? main.name) else {
                ThemedAlertView.show("Couldn't compare \(w.name)", err.trimmingCharacters(in: .whitespacesAndNewlines), in: self.window)
                return
            }
            self.comparing = w
            self.rowsView.runner = there
            self.rowsView.backTitle = "Back to Git Changes"
            self.rowsView.onBack = { [weak self] in self?.endCompare() }
            self.apply(r)
        }
    }

    private func endCompare() {
        comparing = nil
        rowsView.runner = runner
        rowsView.backTitle = back?.title
        rowsView.onBack = back?.action
        if let r = report { apply(r) }
        onRefresh?()
    }

    /// Merge, for a Projects worker that's ready: as its report card's Merge does (merge_worker, for its Lead), after
    /// asking; the Lead is told either way.
    private func merge(_ w: GitWorktree, _ worker: GitWho.Worker) {
        guard let lead = worker.lead, busy == nil else { return }
        let into = rowsView.worktrees.first(where: \.isMain)?.branch ?? "main"
        confirm("Merge \(worker.name) into \(into)?",
                detail: "Its branch \(w.shownBranch) is merged into the Lead's checkout, and its tab and worktree are closed. The Lead is told.",
                button: "Merge") { [weak self] in
            self?.busy = "Merging \(worker.name)…"
            Projects.call("merge_worker", ["name": worker.name], for: lead) { [weak self] text, failed in
                guard let self else { return }
                self.busy = nil
                Projects.tell(lead, "[Solanum] The user pressed Merge on \(worker.name) in Git Changes. " + (failed ? "It couldn't be merged: " : "") + text)
                if failed { ThemedAlertView.show("\(worker.name) wasn't merged", text, in: self.window) }
                self.onRefresh?()
                NotificationCenter.default.post(name: .solanumGitStatusChanged, object: self.runner.fileSystem)
            }
        }
    }

    // MARK: Changing the repository

    /// Commits what's staged; with nothing staged, everything (after asking). Then pushes, if asked.
    private func commit(thenPush: Bool) {
        guard let r = report, busy == nil else { return }
        let message = commitBox.message
        guard !message.isEmpty else {
            NSSound.beep()
            window?.makeFirstResponder(commitBox.text)
            return
        }
        let go = { [weak self] (all: Bool) in
            self?.perform(.commit(message: message, all: all)) { [weak self] in
                self?.commitBox.text.string = ""
                self?.commitBox.text.needsDisplay = true
                if thenPush { self?.perform(.push(upstream: r.upstream != nil)) }
            }
        }
        guard r.staged.isEmpty else { go(false); return }
        let n = Set((r.changed + r.untracked).map(\.path)).count
        confirm("There are no staged changes. Stage all \(n) change\(n == 1 ? "" : "s") and commit them?",
                detail: "That includes untracked files.", button: "Stage All and Commit") { go(true) }
    }

    /// Runs `action` in the repository (asking first when it throws work away), then reads the page again.
    func perform(_ action: GitAction, then: (() -> Void)? = nil) {
        switch action {
        case .discard(let paths):
            return confirm("Discard changes to \(Self.names(paths))?", detail: "This can't be undone.", button: "Discard") { [weak self] in
                self?.run(action, then: then)
            }
        case .delete(let paths):
            return confirm("Delete \(Self.names(paths))?", detail: "The untracked file\(paths.count == 1 ? " is" : "s are") deleted, not moved to the Trash.",
                           button: "Delete") { [weak self] in self?.run(action, then: then) }
        case .discardAll:
            let n = report?.changed.count ?? 0
            return confirm("Discard all \(n) change\(n == 1 ? "" : "s")?", detail: "Untracked files stay. This can't be undone.", button: "Discard All") { [weak self] in
                self?.run(action, then: then)
            }
        case .newWorktree:
            return promptNewWorktree()
        case .removeWorktree(let path, _):
            // With changes in it, git wants --force; asked here, once, rather than failing first.
            let w = rowsView.worktrees.first { $0.path == path }
            let n = w?.changes ?? 0
            let lost = n > 0 ? "Its \(n) uncommitted change\(n == 1 ? "" : "s") will be lost. " : ""
            return confirm("Remove the worktree “\(w?.name ?? (path as NSString).lastPathComponent)”?",
                           detail: lost + "Its folder is deleted; the branch \(w?.shownBranch ?? "") stays.", button: "Remove") { [weak self] in
                self?.run(.removeWorktree(path: path, force: n > 0), then: then)
            }
        default:
            run(action, then: then)
        }
    }

    /// Asks for a branch (an existing one, or a new one from the current commit) and adds a worktree for it beside the
    /// repository: ~/Projects/app.worktrees/<branch>. In a themed card over the window (GitWorktreeSheet).
    private func promptNewWorktree() {
        guard let window, let r = report else { return }
        let main = rowsView.worktrees.first(where: \.isMain)?.path ?? r.root
        let text = "Another checkout of this repository, on its own branch, so work there doesn't touch this one. "
            + "A new branch starts at \(r.branch)'s current commit. It goes in \(FilePaths.abbreviate(main + ".worktrees", home: runner.fileSystem.home))."
        GitWorktreeSheet.show(in: window, title: "New Worktree", text: text) { [weak self] branch in
            self?.run(.addWorktree(path: GitWorktree.suggestedPath(repository: main, branch: branch), branch: branch))
        }
    }

    private static func names(_ paths: [String]) -> String {
        paths.count == 1 ? "“\((paths[0] as NSString).lastPathComponent)”" : "\(paths.count) files"
    }

    private func run(_ action: GitAction, then: (() -> Void)? = nil) {
        guard busy == nil else { return NSSound.beep() }
        busy = action.busy
        runner.run(action.script, timeout: 300) { [weak self] status, out, err in
            guard let self else { return }
            self.busy = nil
            self.onRefresh?()
            NotificationCenter.default.post(name: .solanumGitStatusChanged, object: self.runner.fileSystem)
            NotificationCenter.default.post(name: .solanumFilesChanged, object: self.runner.fileSystem)
            guard status == 0 else {
                let output = (err.isEmpty ? String(decoding: out, as: UTF8.self) : err).trimmingCharacters(in: .whitespacesAndNewlines)
                return self.showError(action, output: output)
            }
            then?()
        }
    }

    private func showError(_ action: GitAction, output: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "\(action.busy.replacingOccurrences(of: "…", with: "")) failed"
        alert.informativeText = output.split(separator: "\n", omittingEmptySubsequences: false).suffix(14).joined(separator: "\n")
        alert.addButton(withTitle: "OK")
        let typed = action.typed
        // Pushing and pulling can need a password or passphrase: the terminal can ask for it.
        if typed != nil, onRunInTerminal != nil { alert.addButton(withTitle: "Run in Terminal") }
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertSecondButtonReturn, let typed { self?.onRunInTerminal?(typed) }
        }
    }

    private func confirm(_ title: String, detail: String, button: String, _ action: @escaping () -> Void) {
        guard let window else { return }
        if Headless.active { return action() }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { action() } }
    }

    var devCommitBox: GitCommitBox { commitBox }
    /// Dev aids: worktree-new:<branch>, worktree-show:<name>, worktree-remove:<name>, worktree-tab:<name>,
    /// worktree-press:<name>:<button>, worktree-hover:<name>, worktree-more:_, worktree-picker:<repository or _>, worktree-back:_,
    /// worktree-sheet:<branch> (New Worktree's card, typed in and added).
    func devWorktree(_ what: String, _ arg: String) {
        let main = rowsView.worktrees.first(where: \.isMain)?.path ?? report?.root ?? ""
        if what == "new" { return run(.addWorktree(path: GitWorktree.suggestedPath(repository: main, branch: arg), branch: arg)) }
        if what == "more" { return rowsView.devMore() }
        if what == "hover" { return rowsView.devHover(arg) }
        if what == "sheet" {
            return (window?.contentView?.subviews.compactMap { $0 as? GitWorktreeSheet }.first)?.devAdd(arg) ?? ()
        }
        if what == "back" { return rowsView.onBack?() ?? () }
        if what == "picker" {
            if arg == "_" { return rowsView.devPicker() }
            if let c = repoChoices?.repos.first(where: { $0.name == arg }) { onShowRepo?(c.path) }
            return
        }
        if what == "press" {
            let f = arg.split(separator: ":", maxSplits: 1).map(String.init)
            if f.count == 2, let w = rowsView.worktrees.first(where: { $0.name == f[0] }) { rowsView.devPress(w, f[1]) }
            return
        }
        guard let w = rowsView.worktrees.first(where: { $0.name == arg }) else { return }
        switch what {
        case "show": onShowWorktree?(w.path)
        case "remove": perform(.removeWorktree(path: w.path, force: false))
        case "tab": onOpenTab?(w.path)
        default: break
        }
    }
    var devWorktrees: String {
        rowsView.worktrees.map { w in
            "\(w.name)[\(w.shownBranch)\(w.isMain ? ",main" : "")\(w.path == report?.root ? ",showing" : "") ↑\(w.ahead ?? 0)↓\(w.behind ?? 0) changes=\(w.changes ?? -1) tabs=\(rowsView.owners[w.path] ?? [])]"
        }.joined(separator: " ")
    }
    func devAction(_ name: String, _ path: String?) { rowsView.devAction(name, path) }
    func devHoverWorktree(_ name: String) { rowsView.devHover(name) }

    /// Dev aids (DevTools status-click, status-open, status-all).
    func devClick(_ path: String) { rowsView.devToggle(path) }
    func devOpen(_ path: String) { rowsView.devOpen(path) }
    func devToggleAll() { rowsView.toggleAll() }
}

final class GitStatusRowsView: NSView {
    private enum Row {
        case top
        case clean
        case section(String, Int)
        case file(GitStatusReport.Entry, EditorMode)
        case diff(GitDiffLine)
        case loading
        case gap
        /// The worktree table: its heading, a row for each, "+N more", and the line under it.
        case worktreeHeading
        case worktree(GitWorktree)
        case moreWorktrees(Int)
        case worktreeHint
        case back(String)
    }

    /// A file's place on the page: the same file can be both staged and changed.
    private struct Key: Hashable {
        let path: String
        let staged: Bool
    }

    /// Where its git commands run: the checkout shown (or the worktree compared).
    var runner: GitRunner
    var report: GitStatusReport? {
        didSet {
            refreshUnfolded()
            guard report != oldValue else { return }
            rebuild()
        }
    }
    var onOpen: ((String, EditorMode) -> Void)?
    /// Stage, unstage, discard… (off for a commit's files, which are history).
    var onAction: ((GitAction) -> Void)?
    var editable = true { didSet { needsDisplay = true } }
    /// The repository's worktrees, listed when there's more than one.
    var worktrees: [GitWorktree] = [] {
        didSet { if worktrees != oldValue { rebuild() } }
    }
    /// Names of the tabs working in each worktree, by its path.
    var owners: [String: [String]] = [:] {
        didSet { if owners != oldValue { needsDisplay = true } }
    }
    /// The Projects workers with worktrees of their own (by `GitWho.key` of their folder), the worktrees projects'
    /// Leads are in, and the one this window's tab is in.
    var workers: [String: GitWho.Worker] = [:]
    var leads: Set<String> = []
    var here: String? { didSet { if here != oldValue { needsDisplay = true } } }
    /// Every worktree listed, rather than the first few and "+N more".
    private var allWorktrees = false
    /// The header's repository button and the Showing: control's parts, as last drawn, for clicks.
    private var topHits: [(rect: NSRect, action: () -> Void)] = []
    /// The worktree table's columns' left edges (Name, Branch, Folder, vs main, Changes, Who) and its right edge.
    private var columns: [CGFloat] = []
    /// The table's box, behind its heading and rows.
    private var tableBox: NSRect?
    /// The Showing: control has the header's first line to itself or goes under it.
    private var showingOwnLine = false
    /// The header's repository button: the repositories beside this one, to switch to.
    var onPickRepo: ((NSRect) -> Void)?
    /// A worktree's Compare and Merge buttons.
    var onCompare: ((GitWorktree) -> Void)?
    var onMerge: ((GitWorktree, GitWho.Worker) -> Void)?
    /// The repository's name, for its button.
    var repoName = ""
    var onShowWorktree: ((String) -> Void)?
    var onOpenTab: ((String) -> Void)?
    var backTitle: String? { didSet { if backTitle != oldValue { rebuild() } } }
    var onBack: (() -> Void)?
    private var rows: [Row] = []
    /// Where each row starts, and the end of the last.
    private var offsets: [CGFloat] = [0]
    private var unfolded = Set<Key>()
    private var diffs: [Key: [GitDiffLine]] = [:]
    private var hovered: Int? {
        didSet {
            guard hovered != oldValue else { return }
            for r in [oldValue, hovered].compactMap({ $0 }) where r < rows.count { setNeedsDisplay(rect(ofRow: r)) }
        }
    }
    private var toggleAllRect = NSRect.zero
    private var builtWidth: CGFloat = 0
    private var builtHeight: CGFloat = 0
    private static let left: CGFloat = 24
    private static let lineHeight: CGFloat = 18

    init(runner: GitRunner) {
        self.runner = runner
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private func key(_ e: GitStatusReport.Entry, _ mode: EditorMode) -> Key { Key(path: e.path, staged: mode == .stagedDiff) }
    /// What a file's row opens: a commit's files are compared within the commit.
    private var changedMode: EditorMode { report?.commit.map { .commitDiff($0.hash) } ?? .diff }
    private func canUnfold(_ e: GitStatusReport.Entry) -> Bool { !e.path.hasSuffix("/") }
    /// Side by side in a sub-tab: not for a worktree compared with main, which has no commit to show it at.
    private func canOpen(_ e: GitStatusReport.Entry) -> Bool { canUnfold(e) && report?.isComparison != true }
    private var allEntries: [(GitStatusReport.Entry, EditorMode)] {
        rows.compactMap { if case .file(let e, let m) = $0, canUnfold(e) { return (e, m) } else { return nil } }
    }

    private func rebuild() {
        rows = []
        hovered = nil
        builtHeight = enclosingScrollView?.contentSize.height ?? 0
        if let r = report {
            if let backTitle { rows.append(.back(backTitle)) }
            rows.append(.top)
            if worktrees.count > 1, r.commit == nil {
                rows.append(.section("Worktrees", worktrees.count))
                rows.append(.worktreeHeading)
                let (limit, hint) = worktreeRoom(r)
                var shown = Array(worktrees.prefix(limit))
                if let s = worktrees.first(where: isShowing), !shown.contains(where: { $0.path == s.path }) { shown[shown.count - 1] = s }
                rows += worktrees.filter { w in shown.contains { $0.path == w.path } }.map { .worktree($0) }
                if allWorktrees || shown.count < worktrees.count { rows.append(.moreWorktrees(allWorktrees ? 0 : worktrees.count - shown.count)) }
                if hint { rows.append(.worktreeHint) }
                rows.append(.gap)
            }
            if r.isClean { rows.append(.clean) }
            // Staged files show what the next commit would change; the rest, what isn't staged yet.
            for (title, list, mode) in [("Conflicts", r.conflicts, EditorMode.diff), ("Staged", r.staged, .stagedDiff),
                                        (r.commit == nil ? "Changes" : "Files", r.changed, changedMode), ("Untracked", r.untracked, .diff)] where !list.isEmpty {
                rows.append(.section(title, list.count))
                for e in list {
                    rows.append(.file(e, mode))
                    let k = key(e, mode)
                    guard unfolded.contains(k) else { continue }
                    if let lines = diffs[k] {
                        rows += lines.isEmpty ? [.diff(GitDiffLine(kind: .note, text: "No text changes to show."))] : lines.map { .diff($0) }
                    } else {
                        rows.append(.loading)
                    }
                }
                rows.append(.gap)
            }
            // Folded files that have gone stop being remembered.
            let present = Set(allEntries.map { key($0.0, $0.1) })
            unfolded.formIntersection(present)
        }
        layoutRows()
    }

    private func layoutRows() {
        builtWidth = bounds.width
        layoutColumns()
        showingOwnLine = needsShowingLine()
        var y: CGFloat = 0
        offsets = [0]
        offsets.reserveCapacity(rows.count + 1)
        for r in rows {
            y += height(of: r)
            offsets.append(y)
        }
        // The table's box: from its heading to its last row ("+N more" included).
        tableBox = nil
        if let a = rows.firstIndex(where: { if case .worktreeHeading = $0 { return true } else { return false } }),
           let b = rows.lastIndex(where: { r in
               switch r { case .worktree, .moreWorktrees: return true; default: return false }
           }) {
            tableBox = NSRect(x: Self.left, y: offsets[a], width: bounds.width - Self.left * 2, height: offsets[b + 1] - offsets[a])
        }
        fitSize()
        needsDisplay = true
    }

    // MARK: The worktree table

    private static let tableFont = NSFont.systemFont(ofSize: 12.5)
    private static let tableBold = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let tableMono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let folderMono = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    private static let headingFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private static let badgeFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
    private static let cellPad: CGFloat = 10

    private var mainWorktree: GitWorktree? { worktrees.first(where: \.isMain) }
    private var mainName: String { mainWorktree?.branch ?? "main" }

    /// Fixed columns, worked out once for each rebuild from the widest name, branch and folder, the folder giving way
    /// first when the page is narrow, then the branch and the name.
    private func layoutColumns() {
        guard worktrees.count > 1 else { return columns = [] }
        let w = { (s: String, f: NSFont) in ceil((s as NSString).size(withAttributes: [.font: f]).width) }
        let pad = Self.cellPad * 2
        var name = worktrees.map { w(worktreeTitle($0), Self.tableBold) + (isHere($0) ? w("this tab", Self.badgeFont) + 18 : 0) }.max() ?? 0
        var branch = worktrees.map { w($0.shownBranch, Self.tableMono) }.max() ?? 0
        var folder = worktrees.map { w(shownFolder($0), Self.folderMono) }.max() ?? 0
        name = min(max(name, w("Name", Self.headingFont)) + pad, 220)
        branch = min(max(branch, 50) + pad, 240)
        folder = min(max(folder, 60) + pad, 300)
        let vs = max(w("vs main", Self.headingFont), w("↑99 ↓99", Self.tableMono)) + pad
        let changes = max(w("+999 −999", Self.tableMono), w("12 changed", Self.tableFont)) + pad
        let total = bounds.width - Self.left * 2
        // Who has room for the widest row's buttons (they cover it on hover).
        let buttons = worktrees.map { wt in worktreeButtons(wt).reduce(CGFloat(0)) { $0 + w($1.title, Self.buttonFont) + 23 } }.max() ?? 0
        let who = max(160, buttons + 16)
        // Narrow: the folder, then the branch, then the name shrink (down to a minimum each).
        var over = name + branch + folder + vs + changes + who - total
        for k in [2, 1, 0] where over > 0 {
            let cut = { (v: inout CGFloat, least: CGFloat) in let c = min(over, max(0, v - least)); v -= c; over -= c }
            if k == 2 { cut(&folder, 70) } else if k == 1 { cut(&branch, 70) } else { cut(&name, 70) }
        }
        var x = Self.left
        columns = []
        for c in [name, branch, folder, vs, changes] {
            columns.append(x)
            x += c
        }
        columns.append(x)
        columns.append(Self.left + total)
    }

    private func shownFolder(_ w: GitWorktree) -> String {
        w.shownFolder(main: mainWorktree?.path ?? report?.root ?? "", home: runner.fileSystem.home)
    }

    /// The worktree this window's tab is in.
    private func isHere(_ w: GitWorktree) -> Bool { here == w.path }

    /// A worktree's buttons, left to right, shown on its row on hover: the main one's Graph (and Open, when this tab
    /// isn't there); the others' Open, Compare, Merge (a worker that's ready) and Remove (one of yours, not the one
    /// shown); Prune for one whose folder is gone. The rest of each one's Git Graph is on its right-click menu.
    private func worktreeButtons(_ w: GitWorktree) -> [(title: String, run: () -> Void)] {
        guard !w.bare else { return [] }
        if w.prunable { return [("Prune", { [weak self] in self?.onAction?(.pruneWorktrees) })] }
        var out: [(title: String, run: () -> Void)] = []
        if w.isMain { out.append(("Graph", { [weak self] in self?.onOpen?(w.path, .graph) })) }
        if !isHere(w) { out.append(("Open", { [weak self] in self?.onOpenTab?(w.path) })) }
        guard !w.isMain else { return out }
        out.append(("Compare", { [weak self] in self?.onCompare?(w) }))
        let worker = workers[GitWho.key(w.path)]
        if let worker, worker.ready, worker.lead != nil, editable { out.append(("Merge", { [weak self] in self?.onMerge?(w, worker) })) }
        if worker == nil, !isShowing(w), !isUpdater(w), editable {
            out.append(("Remove", { [weak self] in self?.onAction?(.removeWorktree(path: w.path, force: false)) }))
        }
        return out
    }

    private static let buttonFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)

    /// Where a row's buttons go: right-aligned in the row, over its Who column.
    private func buttonRects(_ row: NSRect, _ titles: [String]) -> [NSRect] {
        var x = bounds.width - Self.left - 8
        var out: [NSRect] = []
        for t in titles.reversed() {
            let w = width(t, [.font: Self.buttonFont]) + 18
            x -= w
            out.insert(NSRect(x: x, y: row.midY - 11, width: w, height: 22), at: 0)
            x -= 5
        }
        return out
    }

    /// How many worktrees the table lists before "+N more", and whether the line under it fits: past five, four; and
    /// fewer (the line going first) when the page is too short for the first changed file to show under them as it
    /// opens.
    private func worktreeRoom(_ r: GitStatusReport) -> (rows: Int, hint: Bool) {
        if allWorktrees { return (worktrees.count, true) }
        var rows = worktrees.count <= 5 ? worktrees.count : 4
        let avail = enclosingScrollView?.contentSize.height ?? 0
        guard avail > 0 else { return (rows, true) }
        // Above the first file: the back link, the header, the table's title and heading, the gap after it, and the
        // changes' title and first row.
        let top: CGFloat = r.commit != nil ? 0 : needsShowingLine() ? 106 : 72
        let fixed = (backTitle != nil ? 34 : 0) + top + 30 + 26 + 14 + 30 + 28
        func need(_ n: Int, _ hint: Bool) -> CGFloat {
            fixed + CGFloat(n) * Self.worktreeRowHeight + (n < worktrees.count ? 26 : 0) + (hint ? 26 : 0)
        }
        if need(rows, true) <= avail { return (rows, true) }
        while rows > 2, need(rows, false) > avail { rows -= 1 }
        return (rows, false)
    }

    static let worktreeRowHeight: CGFloat = 30

    func fitSize() {
        let width = enclosingScrollView?.contentSize.width ?? 0
        // How many worktrees are listed depends on how tall the page is.
        let tall = enclosingScrollView?.contentSize.height ?? 0
        if worktrees.count > 1, abs(tall - builtHeight) > 1 {
            builtHeight = tall
            return rebuild()
        }
        let h = (offsets.last ?? 0) + 12
        let size = NSSize(width: width, height: max(h, enclosingScrollView?.contentSize.height ?? 0))
        if size != frame.size { setFrameSize(size) }
        // Long lines wrap, so a new width means new heights.
        if width != builtWidth, width > 0 { layoutRows() }
    }

    private func rect(ofRow i: Int) -> NSRect { NSRect(x: 0, y: offsets[i], width: bounds.width, height: offsets[i + 1] - offsets[i]) }

    // MARK: Unfolding

    private func setUnfolded(_ on: Bool, _ e: GitStatusReport.Entry, _ mode: EditorMode) {
        let k = key(e, mode)
        if on {
            unfolded.insert(k)
            load(e, mode)
        } else {
            unfolded.remove(k)
        }
        rebuild()
    }

    private func load(_ e: GitStatusReport.Entry, _ mode: EditorMode) {
        let k = key(e, mode)
        runner.run(GitDiffLine.script(for: e, mode: mode, base: report?.commit?.base), timeout: 20) { [weak self] _, out, _ in
            guard let self, self.unfolded.contains(k) else { return }
            let lines = GitDiffLine.parse(out)
            guard self.diffs[k] != lines else { return }
            self.diffs[k] = lines
            self.rebuild()
        }
    }

    /// Unfolded files can change without the report changing (the same number of lines, different text).
    private func refreshUnfolded() {
        guard report?.commit == nil else { return }
        for (e, m) in allEntries where unfolded.contains(key(e, m)) { load(e, m) }
    }

    /// Expand All when anything is folded, otherwise Collapse All.
    func toggleAll() {
        let entries = allEntries
        if entries.allSatisfy({ unfolded.contains(key($0.0, $0.1)) }) {
            unfolded.removeAll()
        } else {
            for (e, m) in entries where !unfolded.contains(key(e, m)) {
                unfolded.insert(key(e, m))
                load(e, m)
            }
        }
        rebuild()
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func fileRow(at e: NSEvent) -> Int? {
        let at = convert(e.locationInWindow, from: nil).y
        // The last row starting at or above the point.
        var lo = 0, hi = rows.count - 1
        guard hi >= 0, at >= 0, at < offsets[rows.count] else { return nil }
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if offsets[mid] <= at { lo = mid } else { hi = mid - 1 }
        }
        if case .file = rows[lo] { return lo }
        return nil
    }

    private func worktreeRow(at e: NSEvent) -> (Int, GitWorktree)? {
        let at = convert(e.locationInWindow, from: nil).y
        for (i, r) in rows.enumerated() where offsets[i] <= at && at < offsets[i + 1] {
            if case .worktree(let w) = r { return (i, w) }
        }
        return nil
    }

    /// The checkout this page shows.
    private func isShowing(_ w: GitWorktree) -> Bool { w.path == report?.root }

    /// Solanum's own worktree, where updates are built (Updater.swift): listed, but not Solanum's to remove from here.
    private func isUpdater(_ w: GitWorktree) -> Bool { runner.remote == nil && w.path == Updater.worktree }

    private func worktreeTitle(_ w: GitWorktree) -> String { isUpdater(w) ? "Solanum's updates" : w.name }

    private func entry(_ i: Int?) -> (GitStatusReport.Entry, EditorMode)? {
        guard let i, rows.indices.contains(i), case .file(let e, let m) = rows[i] else { return nil }
        return (e, m)
    }

    private func full(_ e: GitStatusReport.Entry) -> String { FilePaths.join(report?.root ?? "", e.path) }

    /// The hovered row's button that opens the changes side by side in a sub-tab.
    private func openButton(_ row: NSRect) -> NSRect {
        NSRect(x: bounds.width - Self.left - 20, y: row.midY - 11, width: 22, height: 22)
    }

    /// What a file's row offers, right to left before its open button: Stage, and Discard (or Delete, untracked);
    /// Unstage when staged; Mark Resolved in a conflict.
    private func actions(_ e: GitStatusReport.Entry, _ mode: EditorMode) -> [(symbol: String, tip: String, action: GitAction)] {
        guard editable, report?.commit == nil else { return [] }
        let p = [e.path]
        if mode == .stagedDiff { return [("minus", "Unstage", .unstage(p + (e.oldPath.map { [$0] } ?? [])))] }
        if e.code == "U" { return [("plus", "Mark Resolved (stage it)", .stage(p))] }
        if e.code == "?" { return [("plus", "Stage", .stage(p)), ("trash", "Delete", .delete(p))] }
        return [("plus", "Stage", .stage(p)), ("arrow.uturn.backward", "Discard Changes", .discard(p))]
    }

    private func actionRects(_ row: NSRect, count: Int) -> [NSRect] {
        let open = openButton(row)
        return (0..<count).map { NSRect(x: open.minX - CGFloat($0 + 1) * 24, y: open.minY, width: 22, height: 22) }
    }

    /// A section's links on its right: Unstage All; Stage All and Discard All; Stage All (untracked).
    private func sectionLinks(_ title: String, _ row: NSRect) -> [(rect: NSRect, title: String, action: GitAction)] {
        guard editable, report?.commit == nil else { return [] }
        let links: [(String, GitAction)]
        switch title {
        case "Staged": links = [("Unstage All", .unstageAll)]
        case "Changes": links = [("Stage All", .stageTracked), ("Discard All", .discardAll)]
        case "Untracked": links = [("Stage All", .stageUntracked)]
        case "Worktrees": links = [("New Worktree…", .newWorktree)] + (worktrees.contains(where: \.prunable) ? [("Prune", .pruneWorktrees)] : [])
        default: links = []
        }
        var x = bounds.width - Self.left
        return links.map { t, a in
            let w = width(t, Self.linkAttrs) + 8
            x -= w
            defer { x -= 10 }
            return (NSRect(x: x, y: row.minY + 5, width: w, height: 22), t, a)
        }
    }

    private static let linkAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium)]

    private func sectionRow(at e: NSEvent) -> (Int, String)? {
        let at = convert(e.locationInWindow, from: nil).y
        for (i, r) in rows.enumerated() where offsets[i] <= at && at < offsets[i + 1] {
            if case .section(let t, _) = r { return (i, t) }
        }
        return nil
    }

    override func mouseMoved(with e: NSEvent) { hovered = fileRow(at: e) ?? worktreeRow(at: e)?.0 }
    override func mouseExited(with e: NSEvent) { hovered = nil }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(superview?.superview?.superview)
        let p = convert(e.locationInWindow, from: nil)
        if toggleAllRect.contains(p) { return toggleAll() }
        if let (i, title) = sectionRow(at: e), let link = sectionLinks(title, rect(ofRow: i)).first(where: { $0.rect.contains(p) }) {
            return onAction?(link.action) ?? ()
        }
        if rows.first.map({ if case .back = $0 { return true } else { return false } }) == true, p.y < offsets[1] { return onBack?() ?? () }
        if let hit = topHits.first(where: { $0.rect.contains(p) }) { return hit.action() }
        if let (i, w) = worktreeRow(at: e) {
            let buttons = worktreeButtons(w)
            if let k = buttonRects(rect(ofRow: i), buttons.map(\.title)).firstIndex(where: { $0.contains(p) }) { return buttons[k].run() }
            if !isShowing(w), !w.prunable, !w.bare { onShowWorktree?(w.path) }
            return
        }
        for (i, r) in rows.enumerated() where offsets[i] <= p.y && p.y < offsets[i + 1] {
            if case .moreWorktrees = r {
                allWorktrees.toggle()
                return rebuild()
            }
        }
        guard let i = fileRow(at: e), let (entry, mode) = entry(i) else { return }
        let acts = actions(entry, mode)
        if let k = actionRects(rect(ofRow: i), count: acts.count).firstIndex(where: { $0.contains(p) }) { return onAction?(acts[k].action) ?? () }
        guard canUnfold(entry) else { return }
        if canOpen(entry), openButton(rect(ofRow: i)).contains(p) { onOpen?(full(entry), mode); return }
        setUnfolded(!unfolded.contains(key(entry, mode)), entry, mode)
    }

    /// Right-click: the changes in a tab, the file itself, and where it is.
    /// Right-click: shown as Solanum's dropdown (see `contextMenu(for:)`).
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let m = contextMenu(for: event) else { return nil }
        ThemedDropdown.show(m, at: convert(event.locationInWindow, from: nil), in: self)
        return nil
    }

    func contextMenu(for event: NSEvent) -> NSMenu? {
        if let (_, w) = worktreeRow(at: event) { return worktreeMenu(w) }
        guard let (entry, mode) = entry(fileRow(at: event)) else { return nil }
        let path = full(entry)
        let menu = NSMenu()
        if canOpen(entry) {
            let title = report?.commit != nil ? "Open Side by Side" : mode == .stagedDiff ? "Open Staged Changes" : "Open Working Tree"
            menu.addItem(ActionMenuItem(title) { [weak self] in self?.onOpen?(path, mode) })
            // A commit's file may not be there any more, or be different now.
            if entry.code != "D", report?.commit == nil { menu.addItem(ActionMenuItem("Open File") { [weak self] in self?.onOpen?(path, .file) }) }
            menu.addItem(.separator())
        }
        let acts = actions(entry, mode)
        for a in acts { menu.addItem(ActionMenuItem(a.tip) { [weak self] in self?.onAction?(a.action) }) }
        if !acts.isEmpty { menu.addItem(.separator()) }
        menu.addItem(ActionMenuItem("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        })
        // The file as it is now, in another app (on this Mac, and still there).
        if runner.remote == nil, entry.code != "D", FileManager.default.fileExists(atPath: path), let with = OpenWith.item(for: [path]) {
            menu.addItem(with)
        }
        return menu
    }

    /// Right-click on a worktree: show its changes, a tab there, where it is, and removing it.
    private func worktreeMenu(_ w: GitWorktree) -> NSMenu {
        let menu = NSMenu()
        if !w.prunable, !w.bare {
            if !isShowing(w) { menu.addItem(ActionMenuItem("Show Its Changes") { [weak self] in self?.onShowWorktree?(w.path) }) }
            menu.addItem(ActionMenuItem("Open in a New Tab") { [weak self] in self?.onOpenTab?(w.path) })
            if runner.remote == nil {
                menu.addItem(ActionMenuItem("Show in Finder") {
                    if Headless.active { return FileHandle.standardError.write("headless: reveal \(w.path)\n".data(using: .utf8)!) }
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: w.path)])
                })
            }
        }
        menu.addItem(ActionMenuItem("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(w.path, forType: .string)
        })
        if !w.prunable, !w.bare {
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem("Show Git Graph") { [weak self] in self?.onOpen?(w.path, .graph) })
            if !w.isMain { menu.addItem(ActionMenuItem("Compare with \(mainName)") { [weak self] in self?.onCompare?(w) }) }
        }
        let rest = worktreeButtons(w).filter { ["Merge", "Remove", "Prune"].contains($0.title) }
        if !rest.isEmpty { menu.addItem(.separator()) }
        for a in rest {
            menu.addItem(ActionMenuItem(a.title == "Remove" ? "Remove Worktree…" : a.title == "Prune" ? "Prune (its folder is gone)" : "Merge into \(mainName)…") { a.run() })
        }
        return menu
    }

    /// Dev aid: a file's (or, with no path, a section's) action by its name ("Stage", "Unstage All"…).
    func devAction(_ name: String, _ path: String?) {
        if let path, let (e, m) = rows.compactMap({ r -> (GitStatusReport.Entry, EditorMode)? in
            if case .file(let e, let m) = r, e.path == path { return (e, m) } else { return nil } }).first {
            actions(e, m).first { $0.tip.hasPrefix(name) }.map { onAction?($0.action) }
            return
        }
        for (i, r) in rows.enumerated() {
            if case .section(let t, _) = r, let link = sectionLinks(t, rect(ofRow: i)).first(where: { $0.title == name }) { return onAction?(link.action) ?? () }
        }
    }

    func devMore() {
        allWorktrees.toggle()
        rebuild()
    }
    func devPicker() { topHits.first.map { $0.action() } }
    func devPress(_ w: GitWorktree, _ title: String) { worktreeButtons(w).first { $0.title == title }?.run() }
    func devHover(_ name: String) {
        hovered = rows.firstIndex { if case .worktree(let w) = $0 { return w.name == name } else { return false } }
    }

    func devToggle(_ path: String) {
        guard let (e, m) = allEntries.first(where: { $0.0.path == path }) else { return }
        setUnfolded(!unfolded.contains(key(e, m)), e, m)
    }

    func devOpen(_ path: String) {
        if let (e, m) = allEntries.first(where: { $0.0.path == path }) { onOpen?(full(e), m) }
    }

    // MARK: Drawing

    private var diffFont: NSFont { NSFont(descriptor: (FontSet.current.regular as NSFont).fontDescriptor, size: 12) ?? .monospacedSystemFont(ofSize: 12, weight: .regular) }
    private static let gutter: CGFloat = 92
    private var diffTextWidth: CGFloat { max(40, bounds.width - Self.left * 2 - Self.gutter - 8) }

    private func shown(_ s: String) -> String { s.replacingOccurrences(of: "\t", with: "    ") }

    private func height(of row: Row) -> CGFloat {
        switch row {
        case .top:
            guard let c = report?.commit else { return showingOwnLine ? 106 : 72 }
            return 18 + commitTitleHeight(c.subject) + 6 + 18 + 18
        case .clean: return 150
        case .section: return 30
        case .file: return 28
        case .worktreeHeading: return 26
        case .worktree: return Self.worktreeRowHeight
        case .moreWorktrees: return 26
        case .worktreeHint: return 26
        case .back: return 34
        case .gap: return 14
        case .loading: return Self.lineHeight + 6
        case .diff(let line):
            let text = shown(line.text)
            guard !text.isEmpty else { return Self.lineHeight }
            let font = diffFont
            // Short plain text is one line without measuring (a page can have thousands); the rest is measured.
            let cell = ("M" as NSString).size(withAttributes: [.font: font]).width
            if text.utf8.count == text.utf16.count, CGFloat(text.utf8.count) * cell <= diffTextWidth { return Self.lineHeight }
            let h = (text as NSString).boundingRect(with: NSSize(width: diffTextWidth, height: 100_000), options: [.usesLineFragmentOrigin],
                                                    attributes: [.font: font, .paragraphStyle: Self.diffParagraph]).height
            return max(Self.lineHeight, ceil(h / Self.lineHeight) * Self.lineHeight)
        }
    }

    private static let diffParagraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byCharWrapping
        p.minimumLineHeight = lineHeight
        p.maximumLineHeight = lineHeight
        return p
    }()

    override func draw(_ dirtyRect: NSRect) {
        let th = Config.shared.theme
        guard offsets.count == rows.count + 1 else { return }
        // Only what's on screen: a page of unfolded files can be thousands of rows.
        var lo = 0, hi = rows.count - 1
        guard hi >= 0 else { return }
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if offsets[mid] <= dirtyRect.minY { lo = mid } else { hi = mid - 1 }
        }
        // The worktree table's box goes under its rows.
        if let box = tableBox, box.intersects(dirtyRect) {
            let path = NSBezierPath(roundedRect: pixelAligned(box).insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
            (th.isDark ? NSColor.black.withAlphaComponent(0.2) : th.foreground.withAlphaComponent(0.035)).setFill()
            path.fill()
            th.foreground.withAlphaComponent(th.isDark ? 0.08 : 0.12).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        var i = lo
        while i < rows.count, offsets[i] < dirtyRect.maxY {
            let rect = rect(ofRow: i)
            switch rows[i] {
            case .top: drawTop(rect, th)
            case .clean: drawClean(rect, th)
            case .section(let title, let n): drawSection(title, n, rect, th)
            case .file(let e, let m): drawFile(e, m, rect, hovered: hovered == i, th)
            case .worktree(let w): drawWorktree(w, rect, hovered: hovered == i, th)
            case .worktreeHeading: drawWorktreeHeading(rect, th)
            case .moreWorktrees(let n):
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: th.accent]
                th.foreground.withAlphaComponent(th.isDark ? 0.07 : 0.1).setFill()
                NSRect(x: Self.left + 1, y: rect.minY, width: bounds.width - Self.left * 2 - 2, height: 1).fill()
                ((n > 0 ? "+\(n) more" : "Show fewer") as NSString).draw(at: NSPoint(x: Self.left + Self.cellPad, y: rect.minY + 5), withAttributes: attrs)
            case .worktreeHint:
                let hint = "Every worktree of this repository, Solanum's or yours (git worktree list). Open puts it in a tab; Compare shows its changes against \(mainName)."
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: th.dimText, .paragraphStyle: truncating(.byTruncatingTail)]
                (hint as NSString).draw(in: NSRect(x: Self.left, y: rect.minY + 5, width: bounds.width - Self.left * 2, height: 16), withAttributes: attrs)
            case .back(let title):
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: th.accent]
                if let img = symbol("chevron.left", th.accent, 10, .semibold) {
                    img.draw(in: NSRect(x: Self.left, y: rect.minY + 16 - img.size.height / 2, width: img.size.width, height: img.size.height))
                }
                (title as NSString).draw(at: NSPoint(x: Self.left + 14, y: rect.minY + 9), withAttributes: attrs)
            case .diff(let line): drawDiff(line, rect, th)
            case .loading:
                ("Loading…" as NSString).draw(at: NSPoint(x: Self.left + 14, y: rect.minY + 3),
                                              withAttributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: th.dimText])
            case .gap: break
            }
            i += 1
        }
    }

    /// One line of a file's changes: both line numbers, a sign, and the text, wrapped if it's long.
    private func drawDiff(_ line: GitDiffLine, _ rect: NSRect, _ th: Theme) {
        let block = NSRect(x: Self.left, y: rect.minY, width: bounds.width - Self.left * 2, height: rect.height)
        let green = GitTreeStatus.badge("A").color, red = GitTreeStatus.badge("D").color
        let wash: NSColor?, sign: String, color: NSColor
        switch line.kind {
        case .added: (wash, sign, color) = (green.withAlphaComponent(th.isDark ? 0.14 : 0.18), "+", th.foreground)
        case .removed: (wash, sign, color) = (red.withAlphaComponent(th.isDark ? 0.14 : 0.16), "−", th.foreground)
        case .hunk: (wash, sign, color) = (th.accent.withAlphaComponent(0.1), "", th.dimText)
        case .note: (wash, sign, color) = (nil, "", th.dimText)
        case .context: (wash, sign, color) = (nil, "", th.foreground.withAlphaComponent(0.8))
        }
        if let wash {
            wash.setFill()
            block.fill()
        }
        let font = diffFont
        let number: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), .foregroundColor: th.dimText.withAlphaComponent(0.7)]
        func gutter(_ n: Int?, right: CGFloat) {
            guard let n else { return }
            let s = "\(n)"
            (s as NSString).draw(at: NSPoint(x: right - width(s, number), y: rect.minY + 2), withAttributes: number)
        }
        gutter(line.old, right: block.minX + 36)
        gutter(line.new, right: block.minX + 72)
        let signColor = line.kind == .added ? green : red
        (sign as NSString).draw(at: NSPoint(x: block.minX + 78, y: rect.minY), withAttributes: [.font: font, .foregroundColor: signColor])
        (shown(line.text) as NSString).draw(with: NSRect(x: block.minX + Self.gutter, y: rect.minY, width: diffTextWidth, height: rect.height),
                                            options: [.usesLineFragmentOrigin],
                                            attributes: [.font: font, .foregroundColor: color, .paragraphStyle: Self.diffParagraph])
    }

    private func symbol(_ name: String, _ color: NSColor, _ size: CGFloat, _ weight: NSFont.Weight = .medium) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight).applying(.init(paletteColors: [color])))
    }

    private func width(_ s: String, _ attrs: [NSAttributedString.Key: Any]) -> CGFloat { ceil((s as NSString).size(withAttributes: attrs).width) }

    private func truncating(_ mode: NSLineBreakMode) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = mode
        return p
    }

    private static let commitTitleFont = NSFont.systemFont(ofSize: 15, weight: .semibold)
    private var commitTitleWidth: CGFloat { max(60, bounds.width - Self.left * 2 - 24) }

    private func commitTitleHeight(_ subject: String) -> CGFloat {
        ceil((subject as NSString).boundingRect(with: NSSize(width: commitTitleWidth, height: 1000), options: [.usesLineFragmentOrigin],
                                                attributes: [.font: Self.commitTitleFont]).height)
    }

    /// The commit's subject, wrapped; its hash, author and age; the size of the change.
    private func drawCommitTop(_ c: GitStatusReport.Commit, _ r: GitStatusReport, _ rect: NSRect, _ th: Theme) {
        let right = bounds.width - Self.left
        let top = rect.minY + 18
        if let img = symbol("smallcircle.filled.circle", th.accent, 14, .semibold) {
            img.draw(in: NSRect(x: Self.left, y: top + 2, width: img.size.width, height: img.size.height))
        }
        let h = commitTitleHeight(c.subject)
        (c.subject as NSString).draw(with: NSRect(x: Self.left + 24, y: top, width: commitTitleWidth, height: h), options: [.usesLineFragmentOrigin],
                                     attributes: [.font: Self.commitTitleFont, .foregroundColor: th.foreground])
        let line = top + h + 6
        // From the right: Expand All, then the size of the change; the rest of the line is the byline's.
        var x = right
        toggleAllRect = .zero
        let entries = allEntries
        if !entries.isEmpty {
            let title = entries.allSatisfy({ unfolded.contains(key($0.0, $0.1)) }) ? "Collapse All" : "Expand All"
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: th.accent]
            x -= width(title, attrs)
            toggleAllRect = NSRect(x: x - 4, y: line - 4, width: right - x + 8, height: 22)
            (title as NSString).draw(at: NSPoint(x: x, y: line), withAttributes: attrs)
            x -= 16
        }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        var parts: [(String, NSColor)] = [("\(r.changed.count) file\(r.changed.count == 1 ? "" : "s")", th.dimText)]
        let added = r.changed.compactMap(\.added).reduce(0, +), removed = r.changed.compactMap(\.removed).reduce(0, +)
        if added > 0 { parts.append(("+\(added)", GitTreeStatus.badge("A").color)) }
        if removed > 0 { parts.append(("−\(removed)", GitTreeStatus.badge("D").color)) }
        for (s, color) in parts.reversed() {
            x -= width(s, [.font: font])
            (s as NSString).draw(at: NSPoint(x: x, y: line), withAttributes: [.font: font, .foregroundColor: color])
            x -= 10
        }
        let byline = r.isComparison ? "\(r.branch)  ·  since \(c.short), where it parted from \(mainName)  ·  uncommitted changes included"
            : "\(c.short)  ·  \(c.author)  ·  \(c.date)"
        (byline as NSString).draw(in: NSRect(x: Self.left + 24, y: line, width: max(0, x - Self.left - 30), height: 16),
                                  withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: th.dimText, .paragraphStyle: truncating(.byTruncatingTail)])
        th.border.setFill()
        NSRect(x: Self.left, y: rect.maxY - 8, width: right - Self.left, height: 1).fill()
    }

    // MARK: The header

    private static let repoFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let branchFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private static let upstreamFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let segmentFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let segmentBold = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let hintFont = NSFont.systemFont(ofSize: 11.5)

    private var repoButtonWidth: CGFloat { width(repoName, [.font: Self.repoFont]) + 38 }

    /// How the branch stands against its upstream: "↑2 ↓0 · origin/main", "not pushed yet", "detached HEAD".
    private func upstreamText(_ r: GitStatusReport) -> String {
        if r.detached { return "detached HEAD" }
        guard let u = r.upstream else { return "not pushed yet" }
        return "↑\(r.ahead) ↓\(r.behind) · \(u)"
    }

    /// The worktrees Showing: offers (not one whose folder is gone): the main one by its branch, the rest by name.
    private var showingChoices: [(title: String, worktree: GitWorktree)] {
        guard worktrees.count > 1, report?.commit == nil else { return [] }
        return worktrees.filter { !$0.prunable && !$0.bare }.map { ($0.isMain ? $0.branch ?? $0.name : $0.name, $0) }
    }

    private func segmentWidth(_ title: String) -> CGFloat { width(title, [.font: Self.segmentBold]) + 16 }

    /// The segments' box: 2 pt inside it all round, 2 pt between them.
    private func segmentsWidth(_ titles: [String]) -> CGFloat { titles.reduce(2) { $0 + segmentWidth($1) + 2 } }

    /// The Showing: control's width with every choice in it.
    private var showingWidth: CGFloat {
        let c = showingChoices
        guard c.count > 1 else { return 0 }
        return segmentsWidth(c.map(\.title)) + width("Showing:", [.font: Self.hintFont]) + 10
    }

    /// Whether Showing: goes on a line of its own, under the repository and branch (they'd crowd it otherwise).
    private func needsShowingLine() -> Bool {
        guard let r = report, r.commit == nil, showingWidth > 0 else { return false }
        let used = repoButtonWidth + 12 + 18 + width(r.branch, [.font: Self.branchFont]) + 10 + width(upstreamText(r), [.font: Self.upstreamFont]) + 24
        return used + showingWidth > bounds.width - Self.left * 2
    }

    /// The header: the repository's button (to switch to another beside it), the branch and how it stands against its
    /// upstream, and Showing: (the repository's worktrees, the one shown picked). Under them the last commit, and on the
    /// right the size of the changes and Expand All.
    private func drawTop(_ rect: NSRect, _ th: Theme) {
        guard let r = report else { return }
        if let c = r.commit { return drawCommitTop(c, r, rect, th) }
        topHits = []
        let right = bounds.width - Self.left
        let line1 = rect.minY + 12
        var x = Self.left
        // The repository, as a button.
        let box = NSRect(x: x, y: line1, width: repoButtonWidth, height: 28)
        let boxPath = NSBezierPath(roundedRect: pixelAligned(box).insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
        th.foreground.withAlphaComponent(0.08).setFill()
        boxPath.fill()
        th.foreground.withAlphaComponent(0.13).setStroke()
        boxPath.stroke()
        (repoName as NSString).draw(at: NSPoint(x: x + 11, y: line1 + 6), withAttributes: [.font: Self.repoFont, .foregroundColor: th.foreground])
        if let img = symbol("chevron.down", th.foreground.withAlphaComponent(0.8), 9, .bold) {
            img.draw(in: NSRect(x: box.maxX - 11 - img.size.width, y: box.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
        }
        topHits.append((box, { [weak self] in self?.onPickRepo?(box) }))
        x = box.maxX + 12
        // The branch, gold, and against its upstream.
        let gold = GitPalette.gold(th)
        if let img = symbol(r.detached ? "circle.dotted" : "arrow.triangle.branch", GitPalette.branchMark(th), 12, .semibold) {
            img.draw(in: NSRect(x: x, y: line1 + 14 - img.size.height / 2, width: img.size.width, height: img.size.height))
        }
        x += 18
        let showingW = showingOwnLine ? 0 : showingWidth
        let limit = right - (showingW > 0 ? showingW + 16 : 0)
        let up = upstreamText(r)
        let upW = width(up, [.font: Self.upstreamFont])
        let branchW = min(width(r.branch, [.font: Self.branchFont]), max(40, limit - x - upW - 10))
        (r.branch as NSString).draw(in: NSRect(x: x, y: line1 + 5, width: branchW, height: 18),
                                    withAttributes: [.font: Self.branchFont, .foregroundColor: gold, .paragraphStyle: truncating(.byTruncatingMiddle)])
        x += branchW + 10
        if limit - x > 30 {
            // Ahead green and behind red when they're not 0; the rest dim.
            let s = NSMutableAttributedString(string: up, attributes: [.font: Self.upstreamFont, .foregroundColor: th.dimText, .paragraphStyle: truncating(.byTruncatingTail)])
            if r.upstream != nil, !r.detached {
                let a = "↑\(r.ahead)", b = "↓\(r.behind)"
                if r.ahead > 0 { s.addAttribute(.foregroundColor, value: GitPalette.ahead(th), range: NSRange(location: 0, length: (a as NSString).length)) }
                if r.behind > 0 { s.addAttribute(.foregroundColor, value: GitPalette.behind(th), range: NSRange(location: (a as NSString).length + 1, length: (b as NSString).length)) }
            }
            s.draw(in: NSRect(x: x, y: line1 + 6, width: limit - x, height: 17))
        }
        // Showing: on the right, or on a line of its own.
        if showingWidth > 0 {
            let sy = showingOwnLine ? line1 + 36 : line1
            let sx = showingOwnLine ? Self.left : right - showingWidth
            drawShowing(x: sx, y: sy, maxX: right, th)
        }
        // The last commit; the size of the changes and Expand All on the right.
        let line2 = line1 + (showingOwnLine ? 68 : 34)
        var rx = right
        toggleAllRect = .zero
        let entries = allEntries
        if !entries.isEmpty {
            let title = entries.allSatisfy({ unfolded.contains(key($0.0, $0.1)) }) ? "Collapse All" : "Expand All"
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: th.accent]
            let w = width(title, attrs)
            toggleAllRect = NSRect(x: right - w - 4, y: line2 - 4, width: w + 8, height: 22)
            (title as NSString).draw(at: NSPoint(x: right - w, y: line2), withAttributes: attrs)
            rx -= w + 16
        }
        var summary: [(String, NSColor)] = []
        let files = Set((r.conflicts + r.staged + r.changed + r.untracked).map(\.path)).count
        if files > 0 { summary.append(("\(files) file\(files == 1 ? "" : "s")", th.dimText)) }
        let added = (r.staged + r.changed).compactMap(\.added).reduce(0, +), removed = (r.staged + r.changed).compactMap(\.removed).reduce(0, +)
        if added > 0 { summary.append(("+\(added)", GitPalette.ahead(th))) }
        if removed > 0 { summary.append(("−\(removed)", GitPalette.behind(th))) }
        let summaryFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        for (s, c) in summary.reversed() {
            rx -= width(s, [.font: summaryFont])
            (s as NSString).draw(at: NSPoint(x: rx, y: line2), withAttributes: [.font: summaryFont, .foregroundColor: c])
            rx -= 10
        }
        if let c = r.lastCommit {
            let text = "Last commit " + (r.lastCommitDate.map { "\($0) · " } ?? "· ") + c
            let dim: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: th.dimText, .paragraphStyle: truncating(.byTruncatingTail)]
            (text as NSString).draw(in: NSRect(x: Self.left, y: line2, width: max(0, rx - Self.left - 8), height: 16), withAttributes: dim)
        }
    }

    /// "Showing:" and a segment for each worktree, the one shown picked; those that don't fit are behind "…".
    private func drawShowing(x x0: CGFloat, y: CGFloat, maxX: CGFloat, _ th: Theme) {
        let label = "Showing:"
        (label as NSString).draw(at: NSPoint(x: x0, y: y + 7), withAttributes: [.font: Self.hintFont, .foregroundColor: th.dimText])
        var x = x0 + width(label, [.font: Self.hintFont]) + 10
        var choices = showingChoices
        // As many as fit (the one shown among them), the rest behind "…".
        var hidden: [(title: String, worktree: GitWorktree)] = []
        let room = maxX - x
        while choices.count > 1, segmentsWidth(choices.map(\.title) + (hidden.isEmpty ? [] : ["…"])) > room {
            guard let k = choices.lastIndex(where: { !isShowing($0.worktree) }) else { break }
            hidden.insert(choices.remove(at: k), at: 0)
        }
        let all = choices.map { ($0.title, Optional($0.worktree)) } + (hidden.isEmpty ? [] : [("…", nil)])
        let w = segmentsWidth(all.map(\.0))
        let box = NSRect(x: x, y: y, width: w, height: 28)
        let path = NSBezierPath(roundedRect: pixelAligned(box).insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        (th.isDark ? NSColor.black.withAlphaComponent(0.25) : th.foreground.withAlphaComponent(0.05)).setFill()
        path.fill()
        th.foreground.withAlphaComponent(0.1).setStroke()
        path.stroke()
        x += 2
        for (title, wt) in all {
            let sw = segmentWidth(title)
            let seg = NSRect(x: x, y: y + 2, width: sw, height: 24)
            let on = wt.map(isShowing) ?? false
            if on {
                th.accent.withAlphaComponent(th.isDark ? 0.35 : 0.22).setFill()
                NSBezierPath(roundedRect: seg, xRadius: 6, yRadius: 6).fill()
            }
            let attrs: [NSAttributedString.Key: Any] = [.font: on ? Self.segmentBold : Self.segmentFont, .foregroundColor: on ? th.foreground : th.dimText]
            (title as NSString).draw(at: NSPoint(x: seg.midX - width(title, attrs) / 2, y: y + 7), withAttributes: attrs)
            if let wt {
                topHits.append((seg, { [weak self] in if !(self?.isShowing(wt) ?? true) { self?.onShowWorktree?(wt.path) } }))
            } else {
                topHits.append((seg, { [weak self] in
                    guard let self else { return }
                    let menu = NSMenu()
                    for h in hidden { menu.addItem(ActionMenuItem(h.title) { [weak self] in self?.onShowWorktree?(h.worktree.path) }) }
                    ThemedDropdown.show(menu, at: NSPoint(x: seg.minX, y: seg.maxY + 4), in: self)
                }))
            }
            x += sw + 2
        }
    }

    private func drawClean(_ rect: NSRect, _ th: Theme) {
        let green = GitTreeStatus.badge("A").color
        if let img = symbol("checkmark.circle", green, 30, .regular) {
            img.draw(in: NSRect(x: bounds.midX - img.size.width / 2, y: rect.minY + 38, width: img.size.width, height: img.size.height))
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: th.dimText]
        let s = report?.commit != nil ? "This commit doesn't change any files." : "Nothing to commit. The working tree is clean."
        (s as NSString).draw(at: NSPoint(x: bounds.midX - width(s, attrs) / 2, y: rect.minY + 84), withAttributes: attrs)
    }

    private func drawSection(_ title: String, _ count: Int, _ rect: NSRect, _ th: Theme) {
        for link in sectionLinks(title, rect) {
            var attrs = Self.linkAttrs
            attrs[.foregroundColor] = link.title.hasPrefix("Discard") ? th.red : th.accent
            (link.title as NSString).draw(at: NSPoint(x: link.rect.minX + 4, y: rect.minY + 8), withAttributes: attrs)
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: th.dimText, .kern: 0.8]
        // The working tree's changes say whose they are ("CHANGES IN MAIN · 3").
        var shown = title
        if title == "Changes", let r = report, r.commit == nil, !r.branch.isEmpty { shown = "Changes in \(r.branch)" }
        ((shown.uppercased() + " · \(count)") as NSString).draw(at: NSPoint(x: Self.left, y: rect.minY + 9), withAttributes: attrs)
    }

    /// The table's heading: Name, Branch, Folder, vs main, Changes, Who.
    private func drawWorktreeHeading(_ rect: NSRect, _ th: Theme) {
        guard columns.count == 7 else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.headingFont, .foregroundColor: th.dimText, .kern: 0.5]
        for (i, t) in ["Name", "Branch", "Folder", "vs \(mainName)", "Changes", "Who"].enumerated() {
            (t as NSString).draw(in: NSRect(x: columns[i] + Self.cellPad, y: rect.minY + 7, width: columns[i + 1] - columns[i] - Self.cellPad, height: 15),
                                 withAttributes: attrs.merging([.paragraphStyle: truncating(.byTruncatingTail)]) { $1 })
        }
    }

    /// A worktree's row in the table: its name (and "this tab" when this window's tab is in it), branch, folder, how it
    /// stands against the main checkout, its work (lines for a worktree, changed files for the main one) and who's in
    /// it; its buttons over the right end on hover. The one shown is lit; one forgotten (a week without commits,
    /// nothing changed) or gone from disk is faded.
    private func drawWorktree(_ w: GitWorktree, _ rect: NSRect, hovered: Bool, _ th: Theme) {
        guard columns.count == 7 else { return }
        let showing = isShowing(w)
        let now = Int(Date().timeIntervalSince1970)
        let stale = w.isStale(now: now)
        let faded = w.prunable || stale
        let inner = NSRect(x: Self.left + 1, y: rect.minY, width: bounds.width - Self.left * 2 - 2, height: rect.height)
        th.foreground.withAlphaComponent(th.isDark ? 0.07 : 0.1).setFill()
        NSRect(x: inner.minX, y: rect.minY, width: inner.width, height: 1).fill()
        if showing {
            th.accent.withAlphaComponent(th.isDark ? 0.13 : 0.1).setFill()
            NSRect(x: inner.minX, y: rect.minY + 1, width: inner.width, height: rect.height - 1).fill()
        } else if hovered {
            th.foreground.withAlphaComponent(0.05).setFill()
            NSRect(x: inner.minX, y: rect.minY + 1, width: inner.width, height: rect.height - 1).fill()
        }
        let alpha: CGFloat = faded && !hovered ? 0.6 : 1
        let textY = rect.minY + 7
        func cell(_ i: Int) -> (x: CGFloat, w: CGFloat) { (columns[i] + Self.cellPad, max(0, columns[i + 1] - columns[i] - Self.cellPad * 2)) }
        func put(_ s: String, _ font: NSFont, _ color: NSColor, _ i: Int, mode: NSLineBreakMode = .byTruncatingTail, dy: CGFloat = 0) -> CGFloat {
            let (x, cw) = cell(i)
            let w = min(width(s, [.font: font]), cw)
            (s as NSString).draw(in: NSRect(x: x, y: textY + dy, width: w, height: 17),
                                 withAttributes: [.font: font, .foregroundColor: color.withAlphaComponent(color.alphaComponent * alpha), .paragraphStyle: truncating(mode)])
            return w
        }
        // Name, and "this tab".
        let title = worktreeTitle(w)
        let here = isHere(w)
        let (nx, nw) = cell(0)
        let badgeW = here ? width("this tab", [.font: Self.badgeFont]) + 12 : 0
        let tw = min(width(title, [.font: Self.tableBold]), max(20, nw - (here ? badgeW + 6 : 0)))
        (title as NSString).draw(in: NSRect(x: nx, y: textY, width: tw, height: 17),
                                 withAttributes: [.font: Self.tableBold, .foregroundColor: th.foreground.withAlphaComponent(alpha), .paragraphStyle: truncating(.byTruncatingMiddle)])
        if here {
            let b = NSRect(x: nx + tw + 6, y: rect.midY - 8, width: badgeW, height: 16)
            th.accent.withAlphaComponent(th.isDark ? 0.28 : 0.16).setFill()
            NSBezierPath(roundedRect: b, xRadius: 4, yRadius: 4).fill()
            ("this tab" as NSString).draw(at: NSPoint(x: b.minX + 6, y: b.minY + 1.5),
                                          withAttributes: [.font: Self.badgeFont, .foregroundColor: th.isDark ? th.foreground : th.accent.mix(.black, 0.25)])
        }
        // Branch (still named for one whose folder is gone), folder.
        _ = put(w.shownBranch + (w.locked ? " · locked" : ""), Self.tableMono, GitPalette.gold(th), 1, mode: .byTruncatingMiddle, dy: 0.5)
        // Cut from the front by whole folders ("…/gv/repo"), never through a name or at its end.
        _ = put(GitSidebarView.fit(shownFolder(w), Self.folderMono, cell(2).w), Self.folderMono, th.dimText, 2, mode: .byTruncatingHead, dy: 1)
        // Against the main checkout: ahead green, behind red.
        var vx = cell(3).x
        if w.isMain || w.prunable || w.ahead == nil {
            _ = put("—", Self.tableMono, th.dimText, 3)
        } else if w.ahead == 0, w.behind == 0 {
            _ = put("even", Self.tableFont, th.dimText, 3)
        } else {
            for (n, arrow, c) in [(w.ahead ?? 0, "↑", GitPalette.ahead(th)), (w.behind ?? 0, "↓", GitPalette.behind(th))] where n > 0 {
                let s = arrow + "\(n)"
                (s as NSString).draw(at: NSPoint(x: vx, y: textY + 0.5), withAttributes: [.font: Self.tableMono, .foregroundColor: c.withAlphaComponent(alpha)])
                vx += width(s, [.font: Self.tableMono]) + 7
            }
        }
        // Its work: lines for a worktree, changed files for the main one.
        if w.prunable {
            _ = put("folder gone", Self.tableFont, th.red.withAlphaComponent(0.9), 4)
        } else if !w.isMain, let a = w.added, let r = w.removed, a + r > 0 {
            var cx = cell(4).x
            for (n, sign, c) in [(a, "+", GitPalette.ahead(th)), (r, "−", GitPalette.behind(th))] where n > 0 {
                let s = sign + "\(n)"
                (s as NSString).draw(at: NSPoint(x: cx, y: textY + 0.5), withAttributes: [.font: Self.tableMono, .foregroundColor: c.withAlphaComponent(alpha)])
                cx += width(s, [.font: Self.tableMono]) + 7
            }
        } else if let n = w.changes, n > 0 {
            _ = put("\(n) changed", Self.tableFont, GitPalette.gold(th), 4)
        } else if w.changes != nil {
            _ = put("clean", Self.tableFont, th.dimText, 4)
        }
        // On hover, its buttons over the right end; who's in it in the room left.
        let buttons = hovered ? worktreeButtons(w) : []
        let rects = buttonRects(rect, buttons.map(\.title))
        var whoEnd = columns[6] - Self.cellPad
        if let first = rects.first { whoEnd = min(whoEnd, first.minX - 8) }
        var wx = columns[5] + Self.cellPad
        let worker = workers[GitWho.key(w.path)]
        var who: String
        var whoColor = th.dimText
        if let worker {
            NSColor.clear.setFill()
            worker.dot.setFill()
            NSBezierPath(ovalIn: NSRect(x: wx, y: rect.midY - 3.5, width: 7, height: 7)).fill()
            wx += 12
            who = "worker \(worker.name) · \(worker.state)"
            whoColor = th.foreground.withAlphaComponent(0.85)
        } else if leads.contains(w.path) {
            if let img = symbol("star", th.accent, 10.5, .semibold) {
                img.draw(in: NSRect(x: wx, y: rect.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
                wx += img.size.width + 5
            }
            who = "Lead"
            whoColor = th.foreground.withAlphaComponent(0.85)
        } else {
            let tabs = (owners[w.path] ?? [])
            if !tabs.isEmpty {
                who = tabs.joined(separator: ", ")
                whoColor = th.foreground.withAlphaComponent(0.85)
            } else if w.prunable || isUpdater(w) || (w.isMain && here) {
                who = ""
            } else if w.solanumWorker != nil {
                who = "Solanum's · no tab"
            } else if stale, let t = w.lastCommitTime {
                who = "no tab · \(max(1, (now - t) / 86400)) days"
            } else {
                who = "no tab"
            }
        }
        if !who.isEmpty, whoEnd - wx > 20 {
            (who as NSString).draw(in: NSRect(x: wx, y: textY, width: whoEnd - wx, height: 17),
                                   withAttributes: [.font: Self.tableFont, .foregroundColor: whoColor.withAlphaComponent(whoColor.alphaComponent * alpha),
                                                    .paragraphStyle: truncating(.byTruncatingTail)])
        }
        for (b, r) in zip(buttons, rects) {
            let path = NSBezierPath(roundedRect: pixelAligned(r).insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
            let danger = b.title == "Remove" || b.title == "Prune"
            (danger ? th.red.withAlphaComponent(0.14) : b.title == "Merge" ? th.accent.withAlphaComponent(0.85) : th.foreground.withAlphaComponent(0.08)).setFill()
            path.fill()
            if b.title != "Merge" {
                th.foreground.withAlphaComponent(0.12).setStroke()
                path.stroke()
            }
            let fg: NSColor = b.title == "Merge" ? (th.accent.luminance > 0.55 ? NSColor.black.withAlphaComponent(0.85) : .white) : danger ? (th.isDark ? th.red : th.red.mix(.black, 0.25)) : th.foreground
            let attrs: [NSAttributedString.Key: Any] = [.font: Self.buttonFont, .foregroundColor: fg]
            (b.title as NSString).draw(at: NSPoint(x: r.midX - width(b.title, attrs) / 2, y: r.minY + 4), withAttributes: attrs)
        }
    }

    /// Its status letter, icon and name, the folder it's in, and how many lines changed.
    private func drawFile(_ e: GitStatusReport.Entry, _ mode: EditorMode, _ rect: NSRect, hovered: Bool, _ th: Theme) {
        if hovered {
            th.foreground.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 12, dy: 1), xRadius: 6, yRadius: 6).fill()
        }
        let b = GitTreeStatus.badge(e.code)
        let textY = rect.minY + 6
        if canUnfold(e), let img = symbol(unfolded.contains(key(e, mode)) ? "chevron.down" : "chevron.right", th.dimText, 9, .semibold) {
            img.draw(in: NSRect(x: Self.left + 4 - img.size.width / 2, y: rect.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
        }
        let letter: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: b.color]
        (b.letter as NSString).draw(at: NSPoint(x: Self.left + 16, y: textY + 1), withAttributes: letter)
        let isFolder = e.path.hasSuffix("/")
        let clean = isFolder ? String(e.path.dropLast()) : e.path
        let name = (clean as NSString).lastPathComponent
        var x = Self.left + 36
        let icon = IconPacks.current?.icon(forName: name, directory: isFolder, light: !th.isDark)
            ?? symbol(isFolder ? "folder.fill" : FileSidebarView.symbol(for: name), isFolder ? th.accent.withAlphaComponent(0.85) : th.dimText, 11, .regular)
        if let icon {
            let side = min(16, max(icon.size.width, icon.size.height))
            icon.draw(in: NSRect(x: x + (16 - side) / 2, y: rect.midY - side / 2, width: side, height: side))
        }
        x += 22
        // The line counts on the right first, then the name, then as much of the folder as fits.
        let right = bounds.width - Self.left
        let acts = hovered ? actions(e, mode) : []
        // On hover the buttons take the right end; the line counts move along for them.
        var r = right - 26 - CGFloat(acts.count) * 24
        if hovered, canOpen(e), let img = symbol("arrow.up.forward.square", th.foreground.withAlphaComponent(0.7), 12) {
            let box = openButton(rect)
            img.draw(in: NSRect(x: box.midX - img.size.width / 2, y: box.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
        }
        for (a, box) in zip(acts, actionRects(rect, count: acts.count)) {
            let color = a.symbol == "trash" || a.symbol == "arrow.uturn.backward" ? th.red.withAlphaComponent(0.85) : th.accent
            th.foreground.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
            if let img = symbol(a.symbol, color, 11, .semibold) {
                img.draw(in: NSRect(x: box.midX - img.size.width / 2, y: box.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
            }
        }
        let stats = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        if let v = e.removed, v > 0 {
            let s = "−\(v)"
            r -= width(s, [.font: stats])
            (s as NSString).draw(at: NSPoint(x: r, y: textY + 1), withAttributes: [.font: stats, .foregroundColor: GitTreeStatus.badge("D").color])
            r -= 8
        }
        if let v = e.added, v > 0 {
            let s = "+\(v)"
            r -= width(s, [.font: stats])
            (s as NSString).draw(at: NSPoint(x: r, y: textY + 1), withAttributes: [.font: stats, .foregroundColor: GitTreeStatus.badge("A").color])
            r -= 8
        }
        if e.added == nil, e.removed == nil, e.code != "?", !isFolder, e.code != "U" {
            let s = "binary"
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: th.dimText.withAlphaComponent(0.7)]
            r -= width(s, a)
            (s as NSString).draw(at: NSPoint(x: r, y: textY + 1), withAttributes: a)
            r -= 8
        }
        let limit = r - 8
        let nameAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .paragraphStyle: truncating(.byTruncatingMiddle),
                                                        .foregroundColor: e.code == "D" ? th.foreground.withAlphaComponent(0.6) : th.foreground.withAlphaComponent(0.92)]
        let nameW = min(width(name, nameAttrs), max(30, limit - x))
        (name as NSString).draw(in: NSRect(x: x, y: textY, width: nameW, height: 17), withAttributes: nameAttrs)
        x += nameW + 8
        var dir = (clean as NSString).deletingLastPathComponent
        if let old = e.oldPath { dir = "from \(old)" }
        if !dir.isEmpty, limit - x > 24 {
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: th.dimText, .paragraphStyle: truncating(.byTruncatingHead)]
            (dir as NSString).draw(in: NSRect(x: x, y: textY + 1, width: limit - x, height: 16), withAttributes: a)
        }
    }
}
