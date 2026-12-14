import AppKit

// The sidebar's Git side (Files | Agents | Git on its title row): the repository the terminal is in, as the file tree
// follows the terminal's folder. Under the folder and branch, its worktrees: each one's branch, how far ahead of the
// main checkout it is (or how many files it has changed, or how long it's been left), where it is and who's in it (this
// tab, a Projects worker and its state, or no tab). Then its local branches, each against its upstream. A click on a
// worktree (or on a branch checked out in one) opens its Git Changes; right-click for more. Outside a repository it
// lists the repositories inside the folder, if there are any.

/// The Git views' colors, from the mockups: ahead green, behind red, changed counts and branches gold. On a light theme
/// each is darkened just enough to read (as the terminal's minimum contrast does).
enum GitPalette {
    static func ahead(_ th: Theme) -> NSColor { readable("#8EE08E", th) }
    static func behind(_ th: Theme) -> NSColor { readable("#FF8A8A", th) }
    /// Changed counts and branch names.
    static func gold(_ th: Theme) -> NSColor { readable("#F2D98A", th) }
    /// The branch mark beside a branch's name.
    static func branchMark(_ th: Theme) -> NSColor { readable("#E8B93C", th, minimum: 3) }

    private static var cache: [String: NSColor] = [:]
    private static func readable(_ hex: String, _ th: Theme, minimum: CGFloat = 4.5) -> NSColor {
        let c = NSColor(hex: hex)
        guard !th.isDark else { return c }
        let key = hex + th.background.hexString + "\(minimum)"
        if let hit = cache[key] { return hit }
        let out = NSColor(cgColor: RenderPalette.adjusted(c.cgColor, over: th.background.cgColor, minimum: minimum, dim: false)) ?? c
        if cache.count > 64 { cache = [:] }
        cache[key] = out
        return out
    }
}

/// Who's in each worktree: a Projects worker (its name and state, from the Projects model), a project's Lead, or the
/// tabs whose shells are there. Read-only: it looks at the tabs, it doesn't change them.
enum GitWho {
    struct Worker {
        let name: String
        /// "ready", "working", "asks", "done", "starting", "ended"
        let state: String
        let dot: NSColor
        let tab: TabSession
        /// The project's Lead, which merges it.
        let lead: TerminalView?
        /// It's finished and has commits to merge.
        let ready: Bool
    }

    /// A path as both sides compare it (/tmp and /private/tmp are the same folder).
    static func key(_ path: String) -> String {
        var p = (path as NSString).resolvingSymlinksInPath
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Every worker with a worktree of its own, by its folder.
    static func workers() -> [String: Worker] {
        var out: [String: Worker] = [:]
        for tab in ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs) {
            guard let w = tab.worker, let wt = w.worktree else { continue }
            let pane = tab.focusedPane
            let lead = tab.group?.project.flatMap { p in Projects.allPanes.first { $0.paneID == p.leadPane } }
            let (state, dot, ready) = Self.state(w, pane)
            out[key(wt.folder)] = Worker(name: w.name, state: state, dot: dot, tab: tab, lead: lead, ready: ready)
        }
        return out
    }

    /// A worker's state in a word, the color of its dot, and whether it's ready to merge.
    private static func state(_ w: WorkerInfo, _ pane: TerminalView) -> (String, NSColor, Bool) {
        let grey = Config.shared.theme.dimText
        if pane.exited { return ("ended", grey, false) }
        if pane.pendingCommand != nil || !pane.hasStarted { return ("starting", grey, false) }
        guard !pane.exited, pane.pty?.hasForegroundJob == true || pane.devPretendingClaude, let a = pane.agent else { return ("ended", grey, false) }
        switch a.status {
        case .working: return ("working", a.status.color, false)
        case .waiting: return ("asks", a.status.color, false)
        case .failed: return ("failed", a.status.color, false)
        case .done: return w.live.commits > 0 ? ("ready", a.status.color, true) : ("done", a.status.color, false)
        }
    }

    /// The deepest of `paths` holding `dir`.
    static func holder(of dir: String, in paths: [String]) -> String? {
        let d = key(dir)
        return paths.filter { d == key($0) || d.hasPrefix(key($0) + "/") }.max { $0.count < $1.count }
    }

    /// The projects' Leads: the worktree each one's shell is in.
    static func leads(in paths: [String]) -> Set<String> {
        var out = Set<String>()
        for tab in ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs) {
            guard let p = tab.group?.project, tab === p.lead,
                  let pane = tab.panes.first(where: { $0.paneID == p.leadPane }), let dir = pane.currentDirectory,
                  let w = holder(of: dir, in: paths) else { continue }
            out.insert(w)
        }
        return out
    }
}

final class GitSidebarView: PageCanvas {
    /// Git Changes for a folder (a worktree's, or a repository's inside the folder shown).
    var onOpenGitChanges: ((String) -> Void)?
    /// The repository found (its top folder), or none: the sidebar's title row names it.
    var onRepoChanged: ((String?) -> Void)?

    private var fs: FileSystem = LocalFileSystem.shared
    private var folder: String?
    /// The repository's top folder; nil outside one (or before the first look).
    private(set) var top: String?
    private var head: String?
    private var worktrees: [GitWorktree] = []
    private var branches: [GitLocalBranch] = []
    /// Outside a repository: those inside the folder (the file tree's scan).
    private var reposInside: [GitRepoSummary] = []
    private var looked = false
    private var loading = false
    private var again = false
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    private static let nameFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let lineFont = NSFont.systemFont(ofSize: 12)
    private static let monoFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    private static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private static let sectionFont = NSFont.systemFont(ofSize: 11, weight: .semibold)

    override init(frame: NSRect) {
        super.init(frame: frame)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .solanumGitStatusChanged, object: nil, queue: .main) { [weak self] n in
            guard let self, (n.object as AnyObject?) === self.fs as AnyObject, self.isShowing else { return }
            self.reload()
        })
        // The worktree Git Changes shows in this window, marked as picked.
        observers.append(center.addObserver(forName: Notification.Name("solanumGitShowing"), object: nil, queue: .main) { [weak self] n in
            guard let self, (n.object as AnyObject?) === self.window, self.isShowing else { return }
            self.resize()
        })
        for name in [Notification.Name.solanumProjectsChanged, .solanumAgentsChanged] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.isShowing else { return }
                self.resize()
            })
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        timer?.invalidate()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private var isShowing: Bool { window != nil && !isHiddenOrHasHiddenAncestor }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil else { return }
        // Worktrees come and go, and their branches move on, without this tab's folder changing.
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self, NSApp.isActive || Headless.active, self.isShowing else { return }
            self.reload()
        }
        timer?.tolerance = 2
    }

    /// The folder the sidebar shows (the terminal's), on its machine.
    func show(fs: FileSystem, folder: String?) {
        guard fs !== self.fs || folder != self.folder else { return }
        self.fs = fs
        self.folder = folder
        top = nil
        head = nil
        worktrees = []
        branches = []
        looked = false
        onRepoChanged?(nil)
        resize()
        if isShowing { reload() }
    }

    /// Outside a repository: the repositories the file tree found inside the folder.
    func showReposInside(_ repos: [GitRepoSummary]) {
        let folded = GitRepoScan.folded(repos).filter { !$0.linked }
        guard folded != reposInside else { return }
        reposInside = folded
        if top == nil { resize() }
    }

    /// Reads the repository again: its top folder, its branches, its worktrees. In one script, so an ssh host is
    /// asked once.
    func reload() {
        guard let folder else { return }
        if loading { again = true; return }
        loading = true
        let fs = self.fs
        let script = "git rev-parse --show-toplevel 2>/dev/null || exit 3\nprintf '\\034'\n( \(GitLocalBranch.script) )\nprintf '\\034'\n( \(GitWorktree.script) )"
        GitRunner(dir: folder, remote: fs as? RemoteSession).run(script, timeout: 30) { [weak self] status, out, _ in
            guard let self else { return }
            self.loading = false
            if self.again { self.again = false; return self.reload() }
            guard fs === self.fs, folder == self.folder else { return }
            self.looked = true
            let parts = out.split(separator: 0x1C, maxSplits: 2, omittingEmptySubsequences: false)
            let top = status == 0 && parts.count == 3 ? String(decoding: parts[0], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let branches = top == nil ? [] : GitLocalBranch.parse(Data(parts[1]))
            let worktrees = top == nil ? [] : GitWorktree.sortedForDisplay(GitWorktree.parse(Data(parts[2])), now: Int(Date().timeIntervalSince1970))
            if top != self.top { self.onRepoChanged?(top) }
            guard top != self.top || branches != self.branches || worktrees != self.worktrees else { return self.needsDisplay = true }
            self.top = top
            self.branches = branches
            self.worktrees = worktrees
            self.head = branches.first(where: \.isHead)?.name
            self.resize()
        }
    }

    /// Fits its height to what it shows (it's in a scroll view), and redraws.
    func resize() {
        let h = max(measure(), enclosingScrollView?.contentSize.height ?? 0)
        if abs(frame.height - h) > 0.5 { setFrameSize(NSSize(width: frame.width, height: h)) }
        needsDisplay = true
    }

    override func tip(for id: String) -> String? {
        if id.hasPrefix("wt.") { return "Show its changes (right-click for more)" }
        if id.hasPrefix("branch.") { return "Show its changes, in the worktree it's checked out in" }
        if id.hasPrefix("repo.") { return "Show its changes" }
        return nil
    }

    // MARK: Drawing

    /// The tab this sidebar's window shows, and the worktree its shell is in.
    private var activeTab: TabSession? { (window?.windowController as? TerminalWindowController)?.activeTab }
    /// The worktree the active tab's Git Changes page shows; nil when it shows none (its own checkout is marked then).
    private var shownPath: String? { activeTab?.editor?.statusRoot }

    override func render() -> CGFloat {
        let pad: CGFloat = 12, w = bounds.width
        var y: CGFloat = 4
        guard let top else {
            if !looked { return y + 8 }
            y += paragraph(folder == nil ? "No folder to look in." : "This folder isn't in a git repository.", Self.lineFont, th.dimText,
                           x: pad + 4, y: y + 4, width: w - pad * 2 - 8) + 10
            if !reposInside.isEmpty {
                y = section("REPOSITORIES INSIDE · \(reposInside.count)", y: y, pad: pad)
                for r in reposInside { y = repoRow(r, y: y, pad: pad, width: w) }
            }
            return y + 8
        }
        // Where it is, and the branch checked out here.
        let tail = head.map { " · " + $0 } ?? ""
        let room = w - pad * 2 - 4 - PageCanvas.textWidth(tail, Self.monoFont)
        text(Self.fit(FilePaths.abbreviate(top, home: fs.home), Self.monoFont, room) + tail, Self.monoFont, th.dimText, x: pad + 2, y: y, width: w - pad * 2 - 4)
        y += 20

        let mainPath = worktrees.first(where: \.isMain)?.path ?? top
        let paths = worktrees.map(\.path)
        let local = fs.isRemote == false
        let workers = local ? GitWho.workers() : [:]
        let leads = local ? GitWho.leads(in: paths) : []
        let here = local ? activeTab?.focusedPane.currentDirectory.flatMap { GitWho.holder(of: $0, in: paths) } : nil
        let now = Int(Date().timeIntervalSince1970)

        y = section("WORKTREES", y: y, pad: pad)
        let list = worktrees.isEmpty ? [GitWorktree(path: top, branch: head, isMain: true)] : worktrees
        let picked = shownPath.flatMap { s in paths.contains(s) ? s : nil } ?? here
        for wt in list {
            y = worktreeRow(wt, main: mainPath, worker: workers[GitWho.key(wt.path)], lead: leads.contains(wt.path), here: here == wt.path,
                            picked: picked == wt.path, now: now, y: y, pad: pad, width: w)
        }
        if !branches.isEmpty {
            y += 4
            y = section("BRANCHES", y: y, pad: pad)
            // The one checked out here first, then the latest committed to.
            for b in branches.filter(\.isHead) + branches.filter({ !$0.isHead }) { y = branchRow(b, y: y, pad: pad, width: w) }
        }
        return y + 10
    }

    /// A path cut to fit `width` from the front, keeping its last folders: "…/Projects/Solanum".
    static func fit(_ path: String, _ font: NSFont, _ width: CGFloat) -> String {
        guard PageCanvas.textWidth(path, font) > width else { return path }
        var parts = path.split(separator: "/").map(String.init)
        while parts.count > 1 {
            parts.removeFirst()
            let s = "…/" + parts.joined(separator: "/")
            if PageCanvas.textWidth(s, font) <= width { return s }
        }
        return "…/" + (parts.last ?? path)
    }

    private func section(_ title: String, y: CGFloat, pad: CGFloat) -> CGFloat {
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.sectionFont, .foregroundColor: th.dimText, .kern: 0.8]
        if visible(NSRect(x: pad, y: y + 8, width: bounds.width, height: 16)) {
            (title as NSString).draw(at: NSPoint(x: pad + 2, y: y + 8), withAttributes: attrs)
        }
        return y + 28
    }

    private func branchMark(_ x: CGFloat, midY: CGFloat, faded: Bool = false) {
        symbol("arrow.triangle.branch", NSRect(x: x, y: midY - 7, width: 14, height: 14),
               GitPalette.branchMark(th).withAlphaComponent(faded ? 0.6 : 1), size: 10.5, weight: .semibold)
    }

    /// A worktree: its branch with how it stands on the right, then where it is and who's in it. The one this tab is in
    /// is lit; one left for a week with nothing changed, or whose folder is gone, is faded.
    private func worktreeRow(_ wt: GitWorktree, main: String, worker: GitWho.Worker?, lead: Bool, here: Bool, picked: Bool, now: Int,
                             y y0: CGFloat, pad: CGFloat, width w: CGFloat) -> CGFloat {
        let id = "wt.\(wt.path)"
        let r = NSRect(x: pad - 4, y: y0, width: w - pad * 2 + 8, height: 46)
        let stale = wt.prunable || wt.isStale(now: now)
        if picked {
            fill(r, th.foreground.withAlphaComponent(th.isDark ? 0.10 : 0.08), radius: PageCanvas.radius)
        } else if hover == id {
            fill(r, th.foreground.withAlphaComponent(0.06), radius: PageCanvas.radius)
        }
        let a: CGFloat = stale && hover != id ? 0.6 : 1
        branchMark(pad + 1, midY: y0 + 15, faded: stale)
        // On the right: changed files (gold), else ahead of the main checkout (green), else how long it's been left.
        var right: (String, NSColor)?
        if wt.prunable {
            right = ("gone", th.red.withAlphaComponent(0.85))
        } else if let n = wt.changes, n > 0 {
            right = ("\(n)", GitPalette.gold(th))
        } else if let ahead = wt.ahead, ahead > 0 {
            right = ("↑\(ahead)", GitPalette.ahead(th))
        } else if stale, let t = wt.lastCommitTime {
            right = ("\(max(1, (now - t) / 86400))d", th.dimText)
        }
        var rightW: CGFloat = 0
        if let (s, c) = right {
            rightW = PageCanvas.textWidth(s, Self.countFont) + 2
            text(s, Self.countFont, c.withAlphaComponent(a), x: w - pad - rightW, y: y0 + 8, width: rightW)
        }
        let name = wt.branch ?? wt.shownBranch
        text(name, Self.nameFont, th.foreground.withAlphaComponent(a), x: pad + 20, y: y0 + 6, width: w - pad * 2 - 26 - rightW)
        // Under it: who's in it, and where it is (the folder cut from the front to leave room for who).
        var sx = pad + 20
        if let worker {
            fill(NSRect(x: sx, y: y0 + 29, width: 6, height: 6), worker.dot, radius: 3)
            sx += 11
        }
        let room = w - pad - sx - 4
        let line: String
        if let worker {
            line = "worker \(worker.name) · \(worker.state)"
        } else {
            let who = wt.prunable ? "folder gone" : here ? "this tab" : lead ? "Lead" : wt.solanumWorker != nil ? "Solanum's · no tab" : wt.isMain ? nil : "no tab"
            // The main checkout (and the one this tab is in) by where it is, then who; the rest by who, then where.
            let first = wt.isMain || here
            let folder = first ? FilePaths.abbreviate(wt.path, home: fs.home) : wt.shownFolder(main: main, home: fs.home)
            let whoPart = who.map { first ? " · " + $0 : $0 + " · " } ?? ""
            let fitted = Self.fit(folder, Self.lineFont, room - PageCanvas.textWidth(whoPart, Self.lineFont))
            line = first ? fitted + whoPart : whoPart + fitted
        }
        text(line, Self.lineFont, th.dimText.withAlphaComponent(a), x: sx, y: y0 + 24, width: room)
        hit(r, id) { [weak self] in
            guard !wt.prunable, !wt.bare else { return }
            self?.onOpenGitChanges?(wt.path)
        }
        return y0 + 48
    }

    /// A local branch: the one checked out here bold; against its upstream on the right.
    private func branchRow(_ b: GitLocalBranch, y y0: CGFloat, pad: CGFloat, width w: CGFloat) -> CGFloat {
        let id = "branch.\(b.name)"
        let r = NSRect(x: pad - 4, y: y0, width: w - pad * 2 + 8, height: 24)
        let checkedOut = worktrees.first { $0.branch == b.name }
        if hover == id, checkedOut != nil { fill(r, th.foreground.withAlphaComponent(0.06), radius: PageCanvas.radius) }
        branchMark(pad + 1, midY: y0 + 12)
        var rx = w - pad
        func right(_ s: String, _ c: NSColor) {
            let sw = PageCanvas.textWidth(s, Self.countFont) + 1
            rx -= sw
            text(s, Self.countFont, c, x: rx, y: y0 + 5, width: sw)
            rx -= 6
        }
        if let behind = b.behind, behind > 0 { right("↓\(behind)", GitPalette.behind(th)) }
        if let ahead = b.ahead, ahead > 0 { right("↑\(ahead)", GitPalette.ahead(th)) }
        let font = b.isHead ? NSFont.systemFont(ofSize: 12.5, weight: .semibold) : NSFont.systemFont(ofSize: 12.5)
        text(b.name, font, b.isHead ? th.foreground : th.foreground.withAlphaComponent(0.85), x: pad + 20, y: y0 + 4, width: rx - pad - 24)
        hit(r, id) { [weak self] in
            if let wt = checkedOut { self?.onOpenGitChanges?(wt.path) }
        }
        return y0 + 24
    }

    /// A repository inside the folder (outside a repository): its name, its branch and how it stands.
    private func repoRow(_ repo: GitRepoSummary, y y0: CGFloat, pad: CGFloat, width w: CGFloat) -> CGFloat {
        let id = "repo.\(repo.path)"
        let r = NSRect(x: pad - 4, y: y0, width: w - pad * 2 + 8, height: 44)
        if hover == id { fill(r, th.foreground.withAlphaComponent(0.06), radius: PageCanvas.radius) }
        symbol("shippingbox", NSRect(x: pad + 1, y: y0 + 8, width: 14, height: 14), th.dimText, size: 10.5)
        text(repo.name, Self.nameFont, th.foreground, x: pad + 20, y: y0 + 5, width: w - pad * 2 - 24)
        let words = repo.stateWords.map(\.text).joined(separator: " · ")
        text(repo.branch + (words.isEmpty ? "" : " · " + words), Self.lineFont, th.dimText, x: pad + 20, y: y0 + 23, width: w - pad * 2 - 24)
        hit(r, id) { [weak self] in self?.onOpenGitChanges?(repo.path) }
        return y0 + 46
    }

    // MARK: Right-click

    override func rightMouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        guard let h = hits.last(where: { $0.rect.contains(p) }) else { return super.rightMouseDown(with: e) }
        let menu = NSMenu()
        if h.id.hasPrefix("wt."), let wt = worktrees.first(where: { "wt.\($0.path)" == h.id }) {
            if !wt.prunable, !wt.bare { menu.addItem(ActionMenuItem("Show Its Changes") { [weak self] in self?.onOpenGitChanges?(wt.path) }) }
            if let worker = GitWho.workers()[GitWho.key(wt.path)] {
                menu.addItem(ActionMenuItem("Go to \(worker.name)'s Tab") { AgentsRunning.shared.go(to: worker.tab.focusedPane) })
            }
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(wt.path, forType: .string)
            })
            if !fs.isRemote, !wt.prunable {
                menu.addItem(ActionMenuItem("Show in Finder") {
                    if Headless.active { return FileHandle.standardError.write("headless: reveal \(wt.path)\n".data(using: .utf8)!) }
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: wt.path)])
                })
            }
        } else if h.id.hasPrefix("branch."), let b = branches.first(where: { "branch.\($0.name)" == h.id }) {
            if let wt = worktrees.first(where: { $0.branch == b.name }) {
                menu.addItem(ActionMenuItem("Show Its Changes") { [weak self] in self?.onOpenGitChanges?(wt.path) })
            } else if let top {
                // Not checked out anywhere: a worktree of its own beside the repository, so it can be worked on.
                let main = worktrees.first(where: \.isMain)?.path ?? top
                menu.addItem(ActionMenuItem("New Worktree for It") { [weak self] in self?.addWorktree(branch: b.name, main: main) })
            }
            menu.addItem(ActionMenuItem("Copy Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(b.name, forType: .string)
            })
        } else {
            h.action()
            return
        }
        ThemedDropdown.show(menu, at: p, in: self)
    }

    private func addWorktree(branch: String, main: String) {
        guard let folder else { return }
        let path = GitWorktree.suggestedPath(repository: main, branch: branch)
        GitRunner(dir: folder, remote: fs as? RemoteSession).run(GitWorktree.addScript(path: path, branch: branch), timeout: 120) { [weak self] status, _, err in
            guard let self else { return }
            if status != 0 {
                ThemedAlertView.show("Couldn't add the worktree", err.trimmingCharacters(in: .whitespacesAndNewlines), in: self.window)
            }
            NotificationCenter.default.post(name: .solanumGitStatusChanged, object: self.fs)
            self.reload()
        }
    }

    /// Dev aid (DevTools print-git-sidebar): what it shows.
    var devState: String {
        "top=\(top ?? "nil") head=\(head ?? "nil") worktrees=\(worktrees.map { "\($0.name)[\($0.shownBranch) ↑\($0.ahead ?? 0) +\($0.added ?? -1)−\($0.removed ?? -1)]" }) branches=\(branches.map(\.name)) inside=\(reposInside.map(\.name))"
    }
    func devClick(_ prefix: String) {
        hits.first { $0.id.hasPrefix(prefix) }?.action()
    }
}
