import AppKit
import UniformTypeIdentifiers

/// One row in the sidebar tree. `children` is nil until the folder has been listed.
final class FileNode {
    let item: FileItem
    weak var parent: FileNode?
    var children: [FileNode]?
    /// `children` minus hidden files when those are switched off.
    var shown: [FileNode] = []

    init(_ item: FileItem, parent: FileNode?) {
        self.item = item
        self.parent = parent
    }
}

/// A sidebar's own drag: its files' paths, for other sidebars and the tab bar.
let internalDragType = NSPasteboard.PasteboardType("local.solanum.file-path")

/// Hideable file tree on the left of a window (⌘B). It follows the focused pane's folder, on this Mac or,
/// inside an ssh session, on the remote host, unless the tab has a folder pinned (⇧⌘B, the pin button, or a
/// folder's context menu); then it stays put until unpinned. Each tab keeps its own pin. Click a file to open it in the editor; double-click a
/// folder to cd there; right-click for file operations. Files dragged between sidebars, or in from Finder,
/// move within one file system (⌥ copies) and copy between two (⌘ moves); ssh files drag out to Finder too.
final class FileSidebarView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
    var onOpenFile: ((FileSystem, String) -> Void)?
    /// Shows a file while the focus stays on the tree (a click, Space), so Return can go on to rename it.
    var onShowFile: ((FileSystem, String) -> Void)?
    /// Double-click on a file: open it in a tab of its own (no terminal).
    var onOpenFileInTab: ((FileSystem, String) -> Void)?
    /// The focused terminal, when it's a shell from `sudo -i -u` on this sidebar's host: files from this Mac dropped
    /// here go through it (see SudoHandoff), as its user's folders aren't the login's to write.
    var sudoShell: (() -> TerminalView?)?
    /// "Open Working Tree": the file's uncommitted changes side by side.
    var onOpenDiff: ((FileSystem, String) -> Void)?
    /// Git Changes for a folder: a repository's, or (for a folder with repositories inside) the list of them.
    var onOpenGitChanges: ((FileSystem, String) -> Void)?
    /// "Open Preview": a Markdown file rendered as on the web.
    var onOpenPreview: ((FileSystem, String) -> Void)?
    /// The magnifying glass: search the text of the files in this folder.
    var onSearchFolder: ((FileSystem, String) -> Void)?
    var onChangeDirectory: ((String) -> Void)?

    /// The tree stays on the pinned folder instead of following the terminal.
    private(set) var isPinned = false
    /// It's there for one of the project's tabs (whose files, see FilesBanner) rather than pinned by hand: until another tab
    /// of the window's, which shows its own.
    private(set) var isPicked = false
    /// One of those was clicked: its folder, or nil for the tab's own again.
    var onPicked: ((String?) -> Void)?
    /// The pin was set or cleared here (nil: unpinned), so the active tab can keep it.
    var onPinChanged: (((fs: FileSystem, path: String)?) -> Void)?
    /// What the terminal last asked to show, re-applied on unpin.
    private var lastFollow: (fs: FileSystem, directory: String?, status: String?)?
    /// The file open in the active tab's editor.
    private var editorFile: (fs: FileSystem, path: String)?

    /// The terminal's folder and the open file, when they're on the machine the tree shows. Their rows are
    /// highlighted (or, inside a collapsed folder, that folder is marked) and revealed when they change.
    private var terminalTarget: String? { lastFollow.flatMap { $0.fs === fs && $0.status == nil ? $0.directory : nil } }
    private var fileTarget: String? { editorFile.flatMap { $0.fs === fs ? $0.path : nil } }

    private(set) var fs: FileSystem = LocalFileSystem.shared
    private(set) var rootPath: String?
    private var rootNodes: [FileNode] = []
    private var shownRoot: [FileNode] = []
    /// The terminal folder last followed; the tree re-roots only when that changes.
    private var followed: String?
    private var loadToken = 0
    /// The machine and folder the rows were listed from (nil: none yet). While the tree moves somewhere else, the old
    /// rows give way to "Loading…" rather than sit under the new folder's name (a slow ssh listing, say).
    private var listedRoot: (fs: FileSystem, path: String)?
    /// Folders left open in the active tab, per machine (keyed by host label, "" for this Mac), so moving to
    /// another folder and back re-opens them. Each tab keeps its own (see `applyTabOpenFolders`).
    private var openFolders: [String: Set<String>] = [:]
    private var openFoldersKey: String { fs.hostLabel ?? "" }
    /// Folders were opened or closed here, so the active tab can keep them.
    var onOpenFoldersChanged: (([String: Set<String>]) -> Void)?
    /// The tree moved to another folder (browsed to, or following the terminal), so the active tab can keep its place:
    /// the machine, the folder shown, and the terminal folder at the time.
    var onPlaceChanged: ((FileSystem, String, String?) -> Void)?
    /// Shared by every sidebar, so files copied in one can be pasted in another (on another host, say).
    private static var clipboard: (fs: FileSystem, paths: [String], cut: Bool)?
    /// What this sidebar is dragging, and from where (its file system may change before the drop).
    private(set) var dragOrigin: (fs: FileSystem, paths: [String])?
    /// Which of the dragged paths are folders.
    private(set) var dragFolders: Set<String> = []
    /// Git changes under the folder shown (nil outside a repository), refreshed while the sidebar is up.
    private var gitStatus: GitTreeStatus?
    private var gitRunning = false
    private var gitAgain = false
    /// Repositories a few folders down from the root (GitRepoScan): badges on their folders, and on collapsed
    /// folders holding some.
    private var repos: [String: GitRepoSummary] = [:]
    private var repoScanRunning = false
    private var lastRepoScan = Date.distantPast
    /// Folders being listed again (by file system and path), and whether another listing was asked for meanwhile:
    /// it runs once this one is back, so a slow or stalled connection doesn't pile up requests.
    private var listing: [String: Bool] = [:]
    /// Every 10 s while on screen: ssh folders are listed again (this Mac's report changes as they happen)
    /// and git status is re-read.
    private var pollTimer: Timer?
    /// Changes on disk under a local root, as they happen.
    private var watcher: FSEventStreamRef?
    /// The root as FSEvents reports it: realpath(3), e.g. /tmp → /private/tmp (URL's symlink resolving goes the
    /// other way, dropping /private).
    private var watchedRealRoot = ""
    /// Where git keeps the root's repository, when that's outside the root (see `gitDirs(outside:)`): watched too.
    private var watchedGitDirs: [String] = []

    /// Transfers in progress ("Copying a.txt to host:~/dir"); the latest is shown in the status bar.
    private var activities: [(id: Int, text: String)] = []
    private var nextActivity = 0
    var onActivity: ((String?) -> Void)?
    private var showHidden = UserDefaults.standard.object(forKey: "solanum.sidebar.showHidden") as? Bool ?? true

    private let titleLabel = PassThroughLabel(labelWithString: "")
    private let titleEditor = NSTextField()
    /// Renames the active tab (empty: back to the default name).
    var onRenameTab: ((String) -> Void)?
    /// The active tab's own name, if it has one, and its shell's folder (the title otherwise).
    private var tabName: String?
    private var shellFolder: (path: String, home: String?)?
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var buttons: [SidebarHeaderButton] = []
    private var pinButton: SidebarHeaderButton { buttons[0] }
    let outline = FileOutlineView()
    private let scroll = NSScrollView()
    private var lastScrollX: CGFloat = 0

    /// Files (the tree), Agents (the rail: projects and agents, see AgentRail) or Git (the repository's worktrees and
    /// branches, see GitSidebar): switched on the title row.
    enum Mode: String { case files, agents }
    var mode: Mode = .files {
        didSet {
            guard mode != oldValue else { return }
            if showsModeSwitch, !Headless.active { UserDefaults.standard.set(mode.rawValue, forKey: "solanum.sidebar.mode") }
            if showsModeSwitch { onModeChanged?(mode) }
            // Files or Agents chosen (⌃⌘A, say) while an extension's side shows: that's what shows now.
            let from: Side = showingExtension ? .ext : Side(oldValue)
            showingExtension = false
            applyMode()
            updateHeader()
            if !switchingTab, !picking { slideIn(from: from, to: side) }
        }
    }
    /// Told when Files or Agents is chosen, to keep it with the active tab (see `applyTabMode`).
    var onModeChanged: ((Mode) -> Void)?
    private var switchingTab = false

    /// The tab gone to's own Files or Agents, put straight in place (the slide is for choosing one).
    func applyTabMode(_ m: Mode) {
        guard m != mode else { return }
        switchingTab = true
        defer { switchingTab = false }
        slideGeneration += 1
        for v in allSideViews { v.layer?.removeAnimation(forKey: "slide") }
        mode = m
        modeSwitch.mode = m
    }

    // MARK: An extension's side

    /// The three things the switch along the foot can show: Files, Agents, and an extension page's own view.
    private enum Side: Int {
        case files, agents, ext
        init(_ m: Mode) { self = m == .files ? .files : .agents }
    }
    /// An extension page's own view (see `ExtensionSidebar.custom`) and its name, for the switch's third segment.
    private var extensionSide: (name: String, view: NSView & ExtensionSidebarView)?
    /// The extension's side is picked (else Files or Agents, as `mode` says).
    private var showingExtension = false
    private let extensionSubtitle = NSTextField(labelWithString: "")
    private var picking = false
    private var side: Side { showingExtension && extensionSide != nil ? .ext : Side(mode) }
    private var allSideViews: [NSView] { [scroll, subtitleLabel, banner, railScroll, extensionSubtitle] + buttons + [extensionSide?.view].compactMap { $0 } }

    /// What the extension page showing wants here: its view, put straight in place and picked when it's new (the page
    /// just came up); nil while no such page shows. The same view again only catches up its title.
    func setExtensionSide(name: String, view: (NSView & ExtensionSidebarView)?) {
        guard showsModeSwitch else { return }
        if let view, view === extensionSide?.view {
            extensionSide?.name = name
            modeSwitch.extensionName = name
            updateHeader()
            needsLayout = true
            return
        }
        slideGeneration += 1
        for v in allSideViews { v.layer?.removeAnimation(forKey: "slide") }
        extensionSide?.view.removeFromSuperview()
        extensionSide = view.map { (name, $0) }
        modeSwitch.extensionName = view == nil ? nil : name
        if let view {
            view.isHidden = true
            addSubview(view, positioned: .below, relativeTo: modeSwitch)
            view.applyTheme()
        }
        showingExtension = view != nil
        applyMode()
        updateHeader()
    }

    /// Dev aids (DevTools sidebar-pick, print-ext-sidebar): a segment of the switch picked as a click would, and what shows.
    func devPick(_ i: Int) { modeSwitch.onPickIndex?(i) }
    /// Dev aid (sidebar-slide:<i>): that segment picked, and what shows of Files' parts as they slide: each one's place, and
    /// whether it's moving.
    func devSlide(_ i: Int) {
        func say(_ when: String) {
            let parts = [("tabs", banner), ("path", subtitleLabel), ("buttons", buttons[0]), ("tree", scroll), ("agents", railScroll)] as [(String, NSView)]
            let s = parts.map { n, v in "\(n)=\(v.isHidden ? "hidden" : "y\(Int(v.frame.minY))")\(v.layer?.animation(forKey: "slide") == nil ? "" : "~")" }.joined(separator: " ")
            FileHandle.standardError.write("slide \(when): \(s)\n".data(using: .utf8)!)
        }
        say("before")
        devPick(i)
        say("start")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { say("midway") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { say("after") }
    }
    var devExtensionState: String {
        "side=\(side) mode=\(mode) switch=\(modeSwitch.titles.joined(separator: "|"))@\(modeSwitch.selected) thumb=\(modeSwitch.devThumb) title=\(titleLabel.stringValue) "
            + "extView=\(extensionSide.map { "\(type(of: $0.view)) hidden=\($0.view.isHidden) frame=\(NSStringFromRect($0.view.frame))" } ?? "none")"
    }

    /// A segment of the switch picked: Files, Agents or the extension's, sliding in.
    private func pick(_ new: Side) {
        let old = side
        guard new != old else { return }
        picking = true
        if new == .ext {
            showingExtension = true
        } else {
            showingExtension = false
            let m: Mode = new == .files ? .files : .agents
            if m != mode { mode = m }
        }
        picking = false
        applyMode()
        updateHeader()
        slideIn(from: old, to: new)
    }

    /// Switched while on screen: the two sides are on one strip in the switch's order (Files, Agents), so the one
    /// picked comes in from the side it's on, pushing the other out. Moved on their layers, so the sidebar laying itself
    /// out meanwhile (the agents' list refreshes often) can't cut it short, as it did moving their frames.
    private func slideIn(from old: Side, to new: Side) {
        guard window != nil, showsModeSwitch, old != new, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        layoutSubtreeIfNeeded()
        let files: [NSView] = [scroll, hasBanner ? banner : subtitleLabel] + buttons
        func views(_ s: Side) -> [NSView] {
            switch s {
            case .files: return files
            case .agents: return [railScroll]
            case .ext: return [extensionSubtitle] + [extensionSide?.view].compactMap { $0 }
            }
        }
        let forward = new.rawValue > old.rawValue
        let incoming = views(new), outgoing = views(old)
        let shift = (forward ? 1 : -1) * bounds.width
        slideGeneration += 1
        let generation = slideGeneration
        clipsToBounds = true
        for v in allSideViews {
            v.wantsLayer = true
            v.layer?.removeAnimation(forKey: "slide")
        }
        outgoing.forEach { $0.isHidden = false }
        func move(_ v: NSView, from: CGFloat, to: CGFloat, hold: Bool) {
            let a = CABasicAnimation(keyPath: "transform.translation.x")
            a.fromValue = from
            a.toValue = to
            a.duration = 0.3
            a.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.85, 0.25, 1)
            if hold {
                a.fillMode = .forwards
                a.isRemovedOnCompletion = false
            }
            v.layer?.add(a, forKey: "slide")
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            // A later switch has its own ending.
            guard let self, self.slideGeneration == generation else { return }
            outgoing.forEach { $0.layer?.removeAnimation(forKey: "slide") }
            self.applyMode()
        }
        incoming.forEach { move($0, from: shift, to: 0, hold: false) }
        outgoing.forEach { move($0, from: 0, to: -shift, hold: true) }
        CATransaction.commit()
    }
    private var slideGeneration = 0

    /// The left sidebar has the switch; the right one is files only.
    var showsModeSwitch = true { didSet { if !showsModeSwitch { mode = .files }; applyMode() } }
    private let modeSwitch = SidebarModeSwitch()
    let rail = AgentRailView()
    private let railScroll = NSScrollView()
    /// Set while this sidebar tells others its git status changed, so it doesn't take its own word as news.
    private var postingGitStatus = false
    private let placeholder = NSTextField(wrappingLabelWithString: "")
    /// The title, the buttons and the folder shown, or, in a project with worktrees, whose folder it is.
    private var headerHeight: CGFloat { hasBanner ? 57 + FilesBanner.height : 76 }
    /// Files has the banner (kept while another side shows, so the tree stays where it is as it slides away).
    private var hasBanner = false
    private let banner = FilesBanner()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true  // a card (see `Cards`) from the start, not becoming one mid-draw
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.toolTip = "Click to rename this tab"
        titleEditor.font = .systemFont(ofSize: 13, weight: .semibold)
        titleEditor.isBordered = false
        titleEditor.focusRingType = .none
        // Drawn over the label's exact frame, so the text stays put; the box around it is drawn by `draw`.
        titleEditor.drawsBackground = false
        titleEditor.isHidden = true
        titleEditor.delegate = self
        titleEditor.cell?.isScrollable = true
        addSubview(titleEditor)
        subtitleLabel.font = .systemFont(ofSize: 10.5)
        subtitleLabel.lineBreakMode = .byTruncatingHead
        addSubview(titleLabel)
        addSubview(subtitleLabel)
        banner.isHidden = true
        banner.onPick = { [weak self] i in self?.go(to: i) }
        addSubview(banner)
        for (symbol, tip, action) in [("pin", "Pin This Folder (⇧⌘B)", #selector(togglePinFromButton(_:))),
                                      ("arrow.up", "Parent Folder", #selector(goToParent(_:))),
                                      ("doc.badge.plus", "New File…", #selector(newFile(_:))),
                                      ("folder.badge.plus", "New Folder…", #selector(newFolder(_:))),
                                      ("arrow.clockwise", "Refresh", #selector(refresh(_:))),
                                      ("magnifyingglass", "Search in Project Folder (⇧⌘F)", #selector(searchFolder(_:))),
                                      ("ellipsis", "More", #selector(showMoreMenu(_:)))] {
            let b = SidebarHeaderButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(), target: self, action: action)
            b.isBordered = false
            b.toolTip = tip
            b.imageScaling = .scaleProportionallyDown
            b.symbolConfiguration = .init(pointSize: 11, weight: .medium)
            buttons.append(b)
            addSubview(b)
        }

        let column = NSTableColumn(identifier: .init("name"))
        column.resizingMask = []
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.rowHeight = 22
        outline.indentationPerLevel = 12
        outline.allowsMultipleSelection = true
        // Sized by `fitColumn` instead, so every row ends at the same place.
        outline.columnAutoresizingStyle = .noColumnAutoresizing
        outline.autoresizesOutlineColumn = false
        outline.focusRingType = .none
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(rowClicked(_:))
        outline.doubleAction = #selector(rowDoubleClicked(_:))
        outline.sidebar = self
        outline.registerForDraggedTypes([.fileURL, internalDragType])
        NotificationCenter.default.addObserver(self, selector: #selector(filesChanged(_:)), name: .solanumFilesChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appBecameActive(_:)), name: NSApplication.didBecomeActiveNotification, object: nil)
        outline.setDraggingSourceOperationMask([.copy, .move], forLocal: false)
        outline.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        scroll.documentView = outline
        // Rows keep their marks at the edge in view as the tree scrolls sideways.
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            guard let self, self.lastScrollX != self.scroll.contentView.bounds.minX else { return }
            self.lastScrollX = self.scroll.contentView.bounds.minX
            self.outline.enumerateAvailableRowViews { row, _ in row.needsDisplay = true }
        }
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        addSubview(scroll)

        modeSwitch.onPick = { [weak self] m in self?.pick(Side(m)) }
        modeSwitch.onPickExtension = { [weak self] in self?.pick(.ext) }
        addSubview(modeSwitch)
        extensionSubtitle.font = .systemFont(ofSize: 10.5)
        extensionSubtitle.lineBreakMode = .byTruncatingTail
        extensionSubtitle.isHidden = true
        addSubview(extensionSubtitle)
        groupChip.isHidden = true
        addSubview(groupChip)
        NotificationCenter.default.addObserver(forName: Notification.Name("solanumTabGroupChanged"), object: nil, queue: .main) { [weak self] n in
            guard let self, n.object == nil || n.object as AnyObject? === self.shownTab else { return }
            self.updateHeader()
        }
        railScroll.documentView = rail
        railScroll.drawsBackground = false
        railScroll.hasVerticalScroller = true
        railScroll.autohidesScrollers = true
        railScroll.borderType = .noBorder
        railScroll.isHidden = true
        // The rail's buttons sit at the bottom of what shows: drawn again as it scrolls, so none is left behind.
        railScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: railScroll.contentView, queue: .main) { [weak self] _ in
            self?.rail.needsDisplay = true
        }
        addSubview(railScroll)
        rail.onOpenGitChanges = { [weak self] path in self?.onOpenGitChanges?(LocalFileSystem.shared, path) }
        // A worktree added or removed (on Git Changes, say) changes the repositories found inside the folder at once,
        // rather than at the next look in 20 seconds; a project starting or ending changes the title row's name.
        NotificationCenter.default.addObserver(forName: .solanumGitStatusChanged, object: nil, queue: .main) { [weak self] n in
            guard let self, !self.postingGitStatus, (n.object as AnyObject?) === self.fs as AnyObject else { return }
            self.lastRepoScan = .distantPast
            self.refreshRepos()
        }
        NotificationCenter.default.addObserver(forName: .solanumProjectsChanged, object: nil, queue: .main) { [weak self] _ in
            self?.updateHeader()
            self?.updateAgentsDot()
        }
        NotificationCenter.default.addObserver(forName: AgentWords.factsChanged, object: nil, queue: .main) { [weak self] _ in self?.updateBanner() }
        rail.onNewProject = { [weak self] in Projects.newProjectHere(self?.window?.windowController as? TerminalWindowController) }
        mode = Mode(rawValue: UserDefaults.standard.string(forKey: "solanum.sidebar.mode") ?? "") ?? .files
        applyMode()

        placeholder.alignment = .center
        placeholder.font = .systemFont(ofSize: 11.5)
        placeholder.isHidden = true
        addSubview(placeholder)
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// A dot on the switch's Agents while Files (or an extension's side) shows and an agent asks the user to look at a
    /// tab the Agents side lists for the tab shown (highlight_tab): its project's, or the tabs its agents opened. A lit
    /// tab in another project lights that project's switch, not this one's.
    private func updateAgentsDot() {
        let wc = window?.windowController as? TerminalWindowController
        let shown = wc?.activeTab
        modeSwitch.agentsDot = showsModeSwitch && side != .agents && (wc?.allTabs ?? []).contains { $0.attention != nil && Self.listed($0, for: shown) }
    }

    /// For snapshot runs (print-agents-dot): the dot's state, and the side shown.
    var devAgentsDot: String { "agents dot: \(modeSwitch.agentsDot) side: \(side)" }

    /// Whether the Agents side, following `active`, lists `t`: in a project, its tabs and those its tabs' agents opened;
    /// else those opened by an agent in `active` or in the tab that opened it.
    static func listed(_ t: TabSession, for active: TabSession?) -> Bool {
        guard let active else { return false }
        let by = t.opener?.pane
        if let g = active.group, g.project != nil, let c = active.owner as? TabColumn {
            let tabs = c.tabs(in: g)
            return tabs.contains { $0 === t } || (by.map { id in tabs.contains { $0.panes.contains { $0.paneID == id } } } ?? false)
        }
        guard let by else { return false }
        let near = [active, Projects.opener(of: active)?.tab].compactMap { $0 }
        return near.contains { $0.panes.contains { $0.paneID == by } }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAgentsDot()
    }

    /// Shows the tree and its buttons, or the rail or the Git side in their place.
    private func applyMode() {
        let shown = side
        let files = shown == .files
        modeSwitch.isHidden = !showsModeSwitch
        if shown == .ext { modeSwitch.showExtension() } else { modeSwitch.mode = mode }
        updateAgentsDot()
        buttons.forEach { $0.isHidden = !files }
        if files { updateBanner() } else { banner.isHidden = true; subtitleLabel.isHidden = true }
        scroll.isHidden = !files
        if !files { placeholder.isHidden = true }
        railScroll.isHidden = shown != .agents
        extensionSide?.view.isHidden = shown != .ext
        extensionSubtitle.isHidden = shown != .ext || (extensionSide?.view.subtitle ?? "").isEmpty
        needsLayout = true
    }

    /// The strip along the bottom that holds Files | Agents | Git.
    static let switchFoot: CGFloat = 36

    override func layout() {
        super.layout()
        // Title, then the buttons, then the folder shown. Files | Agents runs along the bottom, so a long title has
        // the whole top row.
        let foot: CGFloat = showsModeSwitch ? Self.switchFoot : 0
        modeSwitch.frame = NSRect(x: 8, y: bounds.height - foot + 6, width: max(0, bounds.width - 16), height: 24)
        var titleX: CGFloat = 12
        if !groupChip.isHidden {
            let cw = min(groupChip.fittingWidth, max(40, bounds.width * 0.55 - 24))
            groupChip.frame = NSRect(x: 12, y: 7, width: cw, height: 20)
            titleX = groupChip.frame.maxX + 8
        }
        titleLabel.frame = NSRect(x: titleX, y: 8, width: max(20, bounds.width - 12 - titleX), height: 18)
        titleEditor.frame = titleLabel.frame
        window?.invalidateCursorRects(for: self)
        var x: CGFloat = 7
        for b in buttons {
            b.frame = NSRect(x: x, y: 31, width: 22, height: 22)
            x += 24
        }
        subtitleLabel.frame = NSRect(x: 12, y: 57, width: bounds.width - 24, height: 14)
        scroll.frame = NSRect(x: 0, y: headerHeight, width: bounds.width, height: max(0, bounds.height - headerHeight - foot))
        banner.frame = NSRect(x: 0, y: 57, width: bounds.width, height: FilesBanner.height)
        fitColumn()
        placeholder.frame = NSRect(x: 14, y: headerHeight + 20, width: bounds.width - 28, height: 80)
        railScroll.frame = NSRect(x: 0, y: 32, width: bounds.width, height: max(0, bounds.height - 32 - foot))
        rail.frame.size.width = railScroll.contentSize.width
        if mode == .agents { rail.resize() }
        if let v = extensionSide?.view {
            extensionSubtitle.frame = NSRect(x: 12, y: 29, width: max(0, bounds.width - 24), height: 14)
            let top: CGFloat = extensionSubtitle.isHidden ? 32 : 48
            v.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top - foot))
        }
    }

    func applyTheme() {
        let th = Config.shared.theme
        titleLabel.textColor = th.foreground
        titleEditor.textColor = th.foreground
        titleEditor.backgroundColor = th.background
        subtitleLabel.textColor = th.dimText
        extensionSubtitle.textColor = th.dimText
        extensionSide?.view.applyTheme()
        placeholder.textColor = th.dimText
        buttons.forEach { $0.tint = th.foreground }
        updatePinButton()
        appearance = NSAppearance(named: th.isDark ? .darkAqua : .aqua)
        outline.reloadData()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let th = Config.shared.theme
        // A card on the window's chrome (see `Cards`): the outline around it is the gutter's.
        th.tabBarTint.setFill()
        bounds.fill()
        // Hovering the tab's name outlines it like a text field: clicking edits it, in the same box stretched to
        // the full width and outlined in the accent.
        let renaming = !titleEditor.isHidden
        if hoverTitle || renaming {
            let r = renaming ? NSRect(x: titleBox.minX, y: titleBox.minY, width: titleLabel.frame.maxX + 6 - titleBox.minX, height: titleBox.height) : titleBox
            let box = NSBezierPath(roundedRect: pixelAligned(r), xRadius: 5, yRadius: 5)
            th.background.withAlphaComponent(0.5).setFill()
            box.fill()
            (renaming ? th.accent.withAlphaComponent(0.8) : th.border).setStroke()
            box.lineWidth = 1
            box.stroke()
        }
    }

    // MARK: Hovering the name

    private var hoverTitle = false
    /// Dev aid (DevTools hover-title): shows the hover outline without a pointer.
    func devHoverTitle() { hoverTitle = true; needsDisplay = true }

    /// Around the tab's name as drawn (not the label's full width). None while the title row names the project or the
    /// repository instead: that isn't the tab's to rename.
    private var titleBox: NSRect {
        guard showsTabName else { return .zero }
        let w = min(titleLabel.intrinsicContentSize.width, titleLabel.frame.width)
        return NSRect(x: titleLabel.frame.minX - 6, y: titleLabel.frame.minY - 4, width: max(w, 40) + 14, height: titleLabel.frame.height + 8)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: NSRect(x: 0, y: 0, width: bounds.width, height: headerHeight),
                                       options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways], owner: self))
    }

    override func mouseMoved(with e: NSEvent) {
        let h = titleBox.contains(convert(e.locationInWindow, from: nil))
        if h != hoverTitle {
            hoverTitle = h
            needsDisplay = true
        }
        buttons.forEach { $0.syncHover(e) }
    }

    override func mouseExited(with e: NSEvent) {
        if hoverTitle {
            hoverTitle = false
            needsDisplay = true
        }
        buttons.forEach { $0.syncHover(e) }
    }

    override func resetCursorRects() {
        if titleEditor.isHidden { addCursorRect(titleBox, cursor: .iBeam) }
    }

    // MARK: Following the terminal

    /// Points the tree at `directory` on `fs` (the focused pane's folder). `status` replaces the tree with a message.
    func show(fs newFS: FileSystem, directory: String?, status: String? = nil) {
        let moved = lastFollow.map { $0.fs !== newFS || $0.directory != directory } ?? true
        lastFollow = (newFS, directory, status)
        guard !isPinned else {
            if moved { reveal(terminalTarget) }
            refreshMarks()
            return
        }
        if let status {
            fs = newFS
            followed = nil
            rootPath = nil
            watchRoot()
            listedRoot = nil
            rootNodes = []; shownRoot = []
            outline.reloadData()
            updateHeader()
            showPlaceholder(status)
            return
        }
        let sameFS = newFS === fs
        guard !sameFS || directory != followed || rootPath == nil else { return }
        fs = newFS
        followed = directory
        setRoot(directory ?? newFS.home ?? "/")
    }

    private func setRoot(_ path: String) {
        rootPath = path
        if !isPicked { onPlaceChanged?(fs, path, followed) }
        gitStatus = nil
        repos = [:]
        lastRepoScan = .distantPast
        updateHeader()
        reload(expanding: openFolders[openFoldersKey] ?? [], revealTargets: true)
        refreshGit()
        watchRoot()
    }

    deinit {
        if let w = watcher {
            FSEventStreamStop(w)
            FSEventStreamInvalidate(w)
            FSEventStreamRelease(w)
        }
        pollTimer?.invalidate()
    }

    /// The file open in the editor (nil when none); its row is highlighted and revealed.
    func setEditorFile(_ path: String?, fs fileFS: FileSystem?) {
        let next = path.flatMap { p in fileFS.map { ($0, p) } }
        guard next?.1 != editorFile?.path || next?.0 !== editorFile?.fs else { return }
        editorFile = next
        reveal(fileTarget)
        refreshMarks()
    }

    /// The active tab: its own name (nil if it has none) and its shell's folder; its group shows as a chip.
    func setTab(name: String?, folder: String?, home: String?, tab: TabSession? = nil) {
        tabName = name
        shellFolder = folder.map { ($0, home) }
        if let tab { shownTab = tab }
        updateHeader()
    }

    /// The tab this sidebar shows, for its group's chip.
    private weak var shownTab: TabSession?
    private let groupChip = SidebarGroupChip()

    /// The group's chip at the head of the title row, as on the tab bar (its name, or the project's, in its color), the
    /// tab's title after it.
    private func updateGroupChip() {
        let g = shownTab?.group
        groupChip.group = g
        groupChip.isHidden = g == nil
        needsLayout = true
    }

    /// The project the active tab is in, if any.
    private var activeProject: ProjectInfo? { (window?.windowController as? TerminalWindowController)?.activeTab?.group?.project }

    /// The title row names the tab, which a click renames (but for an extension's side, which names itself).
    private var showsTabName: Bool { side != .ext }

    private func updateHeader() {
        // The tab's name, or else the folder its shell is in (else the folder shown).
        defer { updateBanner(); updateGroupChip(); updateAgentsDot(); window?.invalidateCursorRects(for: self); if hoverTitle { needsDisplay = true } }
        titleLabel.toolTip = showsTabName ? "Click to rename this tab" : nil
        if side == .ext, let v = extensionSide?.view {
            titleLabel.stringValue = v.title
            extensionSubtitle.stringValue = v.subtitle ?? ""
            let none = (v.subtitle ?? "").isEmpty
            if extensionSubtitle.isHidden != none {
                extensionSubtitle.isHidden = none
                needsLayout = true
            }
            return
        }
        // A project's name is on its chip, so Agents names the tab, as Files does.
        if let tabName {
            titleLabel.stringValue = tabName
        } else if let (path, home) = shellFolder {
            titleLabel.stringValue = path == home ? "~" : path == "/" ? "/" : (path as NSString).lastPathComponent
        } else if let rootPath {
            titleLabel.stringValue = rootPath == fs.home ? "~" : rootPath == "/" ? "/" : (rootPath as NSString).lastPathComponent
        } else {
            titleLabel.stringValue = fs.hostLabel ?? "Files"
        }
        guard let rootPath else {
            subtitleLabel.stringValue = ""
            return
        }
        let shown = FilePaths.abbreviate(rootPath, home: fs.home)
        subtitleLabel.stringValue = (isPinned ? "Pinned · " : "") + (fs.hostLabel.map { "\($0):\(shown)" } ?? shown)
        subtitleLabel.toolTip = rootPath
    }

    // MARK: Renaming the tab

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if showsTabName, titleBox.contains(p) {
            hoverTitle = false
            needsDisplay = true
            beginRename()
        } else {
            super.mouseDown(with: e)
        }
    }

    private func beginRename() {
        titleEditor.stringValue = tabName ?? ""
        titleEditor.placeholderString = titleLabel.stringValue
        titleEditor.isHidden = false
        titleLabel.isHidden = true
        needsDisplay = true
        window?.makeFirstResponder(titleEditor)
        titleEditor.currentEditor()?.selectAll(nil)
    }

    private func endRename(commit: Bool) {
        guard !titleEditor.isHidden else { return }
        titleEditor.isHidden = true
        titleLabel.isHidden = false
        needsDisplay = true
        if commit { onRenameTab?(titleEditor.stringValue) }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if let r = renaming, (obj.object as? NSTextField) === r.field { return endInlineRename(commit: true, refocus: false) }
        guard (obj.object as? NSTextField) === titleEditor else { return }
        endRename(commit: true)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if let r = renaming, control === r.field {
            switch selector {
            case #selector(insertNewline(_:)):
                checkName()
                if nameTaken { NSSound.beep() } else { endInlineRename(commit: true, refocus: true) }
            case #selector(cancelOperation(_:)): endInlineRename(commit: false, refocus: true)
            default: return false
            }
            return true
        }
        guard control === titleEditor, selector == #selector(cancelOperation(_:)) else { return false }
        endRename(commit: false)
        window?.makeFirstResponder(outline)
        return true
    }

    // MARK: Whose files

    /// The banner: for a tab in a project whose workers have worktrees of their own, on this Mac.
    private func updateBanner() {
        guard side == .files else { return }
        let project = fs.isRemote ? nil : activeProject
        let places = project.map(Projects.places) ?? []
        // The one shown merged or discarded, its folder gone: back to the tab's own.
        if isPinned, !fs.isRemote, let rootPath, banner.current != nil || rootPath.contains("/.claude/worktrees/"), !FileManager.default.fileExists(atPath: rootPath) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.isPicked { self.onPicked?(nil) } else { self.unpin() }
            }
        }
        let at = rootPath.flatMap { FilePlaces.owner(of: $0, in: places) }
        banner.show(places, current: at, inside: at.flatMap { i in rootPath.flatMap { FilePlaces.inside($0, places[i].folder) } } ?? rootPath.map { FilePaths.abbreviate($0, home: fs.home) } ?? "")
        let hide = places.isEmpty || rootPath == nil
        if hasBanner == hide {
            hasBanner = !hide
            needsLayout = true
        }
        banner.isHidden = hide
        subtitleLabel.isHidden = !hide
    }

    /// To another's files: the folder shown, as it is there, with the same folders open in it.
    private func go(to i: Int) {
        let places = banner.places
        guard places.indices.contains(i), i != banner.current else { return }
        var folder = places[i].folder
        if let rootPath, let from = banner.current {
            folder = FilePlaces.counterpart(of: rootPath, in: places, to: i) { var dir: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &dir) && dir.boolValue }
            openFolders[openFoldersKey, default: []].formUnion(FilePlaces.moved(openFolders[openFoldersKey] ?? [], in: places, from: from, to: i))
            onOpenFoldersChanged?(openFolders)
        }
        // The terminal's own folder is followed as ever; another's shows until you go back, or to another tab.
        let own = lastFollow.map { $0.fs === LocalFileSystem.shared && $0.directory == folder } ?? false
        if own, isPinned, !isPicked { unpin() } else { onPicked?(own ? nil : folder) }
    }

    /// Dev aid (files-of:<name>, files-list, print-files-of): a click on that one's square, the list, and what shows.
    func devFiles(_ action: String) {
        banner.display()
        if action == "files-list" { banner.hits.first { $0.id == "list" }?.action() }
        if action.hasPrefix("files-of:"), let i = banner.places.firstIndex(where: { $0.name == action.dropFirst(9) }) { go(to: i) }
        let now = banner.current.map { banner.places[$0].name } ?? "-"
        FileHandle.standardError.write("files: hidden=\(banner.isHidden) of=\(now) root=\(rootPath ?? "-") pinned=\(isPinned && !isPicked) picked=\(isPicked) places=\(banner.places.map { "\($0.name):\($0.branch ?? "-"):\($0.changed ?? -1)" }) open=\(expandedPaths.sorted())\n".data(using: .utf8)!)
    }

    // MARK: Pinning

    /// Keeps the tree on `path` (default: the folder shown now) whatever folder the terminal moves to.
    func pin(_ path: String? = nil, fs pinFS: FileSystem? = nil) {
        guard let target = path ?? rootPath else { return NSSound.beep() }
        let changed = pinFS.map { $0 !== fs } ?? false
        if let pinFS { fs = pinFS }
        isPinned = true
        isPicked = false
        if target != rootPath || changed { setRoot(target) } else { updateHeader() }
        updatePinButton()
        onPinChanged?((fs, target))
    }

    /// Goes back to following the focused pane's folder.
    func unpin() {
        guard isPinned else { return }
        isPinned = false
        isPicked = false
        updatePinButton()
        onPinChanged?(nil)
        if let last = lastFollow {
            // Forget the pinned root so `show` re-roots even if the terminal's folder hasn't changed.
            followed = nil
            rootPath = nil
            show(fs: last.fs, directory: last.directory, status: last.status)
        } else {
            updateHeader()
        }
    }

    func togglePin() { isPinned && !isPicked ? unpin() : pin() }

    /// Switching tabs: shows the new tab's pin (nil: none). The `show` that follows re-roots an unpinned tree.
    func applyTabPin(_ pinned: (fs: FileSystem, path: String)?, picked: Bool = false) {
        if let pinned {
            let same = isPinned && isPicked == picked
            isPicked = picked
            guard !isPinned || pinned.fs !== fs || pinned.path != rootPath else {
                if !same { updatePinButton() }
                return
            }
            isPinned = true
            fs = pinned.fs
            setRoot(pinned.path)
        } else {
            guard isPinned else { return }
            isPinned = false
            isPicked = false
            followed = nil
            rootPath = nil
        }
        updatePinButton()
    }


    /// Switching tabs: back to the folder this tab's tree was on (one browsed to, on this Mac or an ssh host), unless
    /// its terminal has moved since; then the `show` that follows goes with the terminal as usual.
    func applyTabPlace(_ place: (fs: FileSystem, root: String, followed: String?)?, fs tabFS: FileSystem, directory: String?) {
        guard let place, place.fs === tabFS, place.followed == directory else { return }
        let moved = place.fs !== fs || place.root != rootPath
        fs = place.fs
        followed = place.followed
        if moved { setRoot(place.root) }
    }

    /// Switching tabs: the new tab's open folders (none for a brand-new tab), re-opened in the tree shown now.
    /// If the tab is somewhere else, the `show` that follows re-roots with them.
    func applyTabOpenFolders(_ folders: [String: Set<String>]) {
        openFolders = folders
        if rootPath != nil { reload(expanding: folders[openFoldersKey] ?? []) }
    }

    @objc private func togglePinFromButton(_ sender: Any?) { togglePin() }

    private func updatePinButton() {
        let th = Config.shared.theme
        let isPinned = isPinned && !isPicked
        pinButton.image = NSImage(systemSymbolName: isPinned ? "pin.fill" : "pin", accessibilityDescription: "Pin")
        pinButton.tint = isPinned ? th.accent : th.foreground
        pinButton.toolTip = isPinned ? "Unpin — follow Solanum's current folder again (⇧⌘B)" : "Pin This Folder (⇧⌘B)"
        pinButton.isActive = isPinned
    }

    private func showPlaceholder(_ text: String?) {
        placeholder.stringValue = text ?? ""
        placeholder.isHidden = text == nil || side != .files
    }

    // MARK: Loading

    private var expandedPaths: Set<String> {
        var out = Set<String>()
        func walk(_ nodes: [FileNode]) {
            for n in nodes where n.item.isDirectory && outline.isItemExpanded(n) {
                out.insert(n.item.path)
                walk(n.shown)
            }
        }
        walk(shownRoot)
        return out
    }

    /// Lists the root again, then re-opens the folders in `expanding` (and, after re-rooting, the folders
    /// down to the terminal's folder and the open file).
    private func reload(expanding: Set<String>, revealTargets: Bool = false) {
        guard let root = rootPath else { return }
        if renaming != nil { reloadAfterRename = true; return }
        loadToken += 1
        let token = loadToken
        let fs = self.fs
        // Rows from another folder (or machine) mustn't stay up under this one's name while it's listed. Over ssh
        // that takes a while, so they go now; on this Mac only if the listing is slow (no flash for a quick one).
        if let listed = listedRoot, listed.fs !== fs || listed.path != root {
            if fs.isRemote || listed.fs.isRemote {
                showLoading()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    guard let self, token == self.loadToken, self.listedRoot.map({ $0.fs !== fs || $0.path != root }) ?? false else { return }
                    self.showLoading()
                }
            }
        }
        fs.list(root) { [weak self] result in
            guard let self, token == self.loadToken, fs === self.fs else { return }
            switch result {
            case .failure(let e):
                self.listedRoot = nil
                self.rootNodes = []; self.shownRoot = []
                self.outline.reloadData()
                self.showPlaceholder(e.localizedDescription)
            case .success(let items):
                self.listedRoot = (fs, root)
                self.rootNodes = FilePaths.sortedForDisplay(self.withDeleted(items, in: root)).map { FileNode($0, parent: nil) }
                self.shownRoot = self.filter(self.rootNodes)
                self.outline.reloadData()
                self.showPlaceholder(items.isEmpty ? "This folder is empty." : nil)
                self.reexpand(self.shownRoot, expanding, token)
                if revealTargets {
                    self.reveal(self.terminalTarget)
                    self.reveal(self.fileTarget)
                }
                self.refreshMarks()
            }
        }
    }

    private func showLoading() {
        listedRoot = nil
        rootNodes = []; shownRoot = []
        outline.reloadData()
        showPlaceholder("Loading…")
    }

    /// Dev aid (DevTools print-sidebar-rows): the folder shown, where the rows came from, and the first few.
    var devRowsState: String {
        "root=\(fs.hostLabel.map { $0 + ":" } ?? "")\(rootPath ?? "nil") listed=\(listedRoot.map { ($0.fs.hostLabel.map { $0 + ":" } ?? "") + $0.path } ?? "nil") "
            + "placeholder=\(placeholder.isHidden ? "none" : placeholder.stringValue.debugDescription) rows=\(shownRoot.prefix(4).map(\.item.name))"
    }

    private func reexpand(_ nodes: [FileNode], _ paths: Set<String>, _ token: Int) {
        for n in nodes where n.item.isDirectory && paths.contains(n.item.path) {
            loadChildren(n) { [weak self] in
                guard let self, token == self.loadToken else { return }
                self.outline.expandItem(n)
                self.reexpand(n.shown, paths, token)
            }
        }
    }

    private func loadChildren(_ node: FileNode, _ then: (() -> Void)? = nil) {
        let fs = self.fs
        fs.list(node.item.path) { [weak self] result in
            guard let self, fs === self.fs else { return }
            let items = self.withDeleted((try? result.get()) ?? [], in: node.item.path)
            node.children = FilePaths.sortedForDisplay(items).map { FileNode($0, parent: node) }
            node.shown = self.filter(node.children ?? [])
            self.outline.reloadItem(node, reloadChildren: true)
            then?()
            self.refreshMarks()
        }
    }

    private func filter(_ nodes: [FileNode]) -> [FileNode] {
        showHidden ? nodes : nodes.filter { !$0.item.isHidden }
    }

    @objc func refresh(_ sender: Any?) {
        reload(expanding: expandedPaths)
        refreshGit()
    }

    // MARK: Git status

    /// Re-reads `git status` for the folder shown (on its machine), then updates the rows' letters and tints,
    /// and adds or drops the rows of deleted files.
    private func refreshGit() {
        guard let root = rootPath else { return }
        refreshRepos()
        if gitRunning { gitAgain = true; return }
        gitRunning = true
        let fs = self.fs
        GitRunner(dir: root, remote: fs as? RemoteSession).run(GitTreeStatus.script, timeout: 15) { [weak self] status, out, _ in
            guard let self else { return }
            self.gitRunning = false
            if self.gitAgain {
                self.gitAgain = false
                return self.refreshGit()
            }
            guard fs === self.fs, root == self.rootPath else { return }
            let next = status == 0 ? GitTreeStatus(output: out, root: root) : nil
            guard next != self.gitStatus else { return }
            let deletedBefore = Set(self.gitStatus?.deleted.keys.map { $0 } ?? [])
            self.gitStatus = next
            self.postingGitStatus = true
            NotificationCenter.default.post(name: .solanumGitStatusChanged, object: fs)
            self.postingGitStatus = false
            deletedBefore.union(next?.deleted.keys.map { $0 } ?? []).forEach(self.refreshFolder)
            self.refreshMarks()
        }
        if pollTimer == nil {
            pollTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                guard let self, NSApp.isActive, self.isOnScreen else { return }
                if self.fs.isRemote { self.refreshVisible() } else { self.refreshGit() }
            }
            pollTimer?.tolerance = 2
        }
    }

    /// Looks for repositories under the root again: at once for a new root, then at most every 20 seconds (a minute
    /// over ssh) as git status is refreshed.
    private func refreshRepos() {
        guard let root = rootPath, !repoScanRunning, GitRepoScan.shouldScan(root),
              Date().timeIntervalSince(lastRepoScan) > (fs.isRemote ? 60 : 20) else { return }
        repoScanRunning = true
        lastRepoScan = Date()
        let fs = self.fs
        let script = GitRepoScan.script(root: root, home: fs.isRemote ? nil : NSHomeDirectory())
        GitRunner(dir: root, remote: fs as? RemoteSession).run(script, timeout: 30) { [weak self] _, out, _ in
            guard let self else { return }
            self.repoScanRunning = false
            guard fs === self.fs, root == self.rootPath else { return }
            let found = Dictionary(GitRepoScan.parse(out, root: root).map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
            guard found != self.repos else { return }
            self.repos = found
            self.refreshMarks()
        }
    }

    /// A folder's repository badge: its branch and state if it's a repository; how many are inside if it's a collapsed
    /// folder holding some.
    static let showsRepoBadges = true

    private func repoBadge(_ n: FileNode) -> SidebarRowView.RepoBadge? {
        guard Self.showsRepoBadges else { return nil }
        guard n.item.isDirectory, !repos.isEmpty else { return nil }
        if let r = repos[n.item.path] {
            return .init(branch: r.branch, changes: r.changes ?? 0, ahead: r.ahead ?? 0, behind: r.behind ?? 0, inside: 0)
        }
        guard !outline.isItemExpanded(n) else { return nil }
        // Worktrees count with their repository; a folder holding only worktrees (Solanum.worktrees) says so.
        let all = Array(repos.values)
        // Counted before folding: folded, the worktrees of a repository found elsewhere in the tree go into its count.
        let linked = GitRepoScan.inside(n.item.path, all.filter(\.linked))
        if linked > 0, GitRepoScan.inside(n.item.path, all.filter { !$0.linked }) == 0 {
            return .init(branch: "", changes: 0, ahead: 0, behind: 0, inside: linked, worktrees: true)
        }
        let k = GitRepoScan.inside(n.item.path, GitRepoScan.folded(all))
        return k > 0 ? .init(branch: "", changes: 0, ahead: 0, behind: 0, inside: k) : nil
    }

    /// A row's repository badge was clicked: Git Changes for it.
    func repoBadgeClicked(row: Int) {
        guard let n = node(at: row) else { return }
        onOpenGitChanges?(fs, n.item.path)
    }

    @objc private func gitChangesFromMenu(_ sender: Any?) {
        if let n = targets.first { onOpenGitChanges?(fs, n.item.path) }
    }

    var devRepos: String {
        repos.values.sorted { $0.path < $1.path }.map { r in
            "\(r.relativePath(from: rootPath ?? "")):\(r.branch)\(r.linked ? "(linked)" : "") ±\(r.changes ?? -1) ↑\(r.ahead ?? 0)↓\(r.behind ?? 0)"
        }.joined(separator: " ")
    }

    // MARK: Keeping up with changes on disk

    private var isOnScreen: Bool { window?.isVisible == true && !isHidden && frame.maxX > 0 }

    /// Lists the root and every open folder again, updating just the rows that changed, and re-reads git
    /// status. For coming back to a sidebar (its tab, the app, the sidebar itself) and polling ssh folders.
    func refreshVisible() {
        guard rootPath != nil else { return }
        ([rootPath].compactMap { $0 } + expandedPaths.sorted()).forEach(refreshFolder)
    }

    /// Watches a local root for changes (FSEvents, coalesced over 0.4 s); nothing for ssh, which is polled.
    private func watchRoot() {
        if let w = watcher {
            FSEventStreamStop(w)
            FSEventStreamInvalidate(w)
            FSEventStreamRelease(w)
            watcher = nil
        }
        guard !fs.isRemote, let root = rootPath else { return }
        watchedRealRoot = realpath(root, nil).map { p in defer { free(p) }; return String(cString: p) } ?? root
        watchedGitDirs = Self.gitDirs(outside: watchedRealRoot)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            guard let info else { return }
            let sidebar = Unmanaged<FileSidebarView>.fromOpaque(info).takeUnretainedValue()
            sidebar.changedOnDisk(unsafeBitCast(paths, to: NSArray.self) as? [String] ?? [])
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, ([root] + watchedGitDirs) as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.4,
                                               FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes)) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        watcher = stream
    }

    /// The folders git keeps `root`'s repository in, when they're outside it, so commits and staging there are seen:
    /// a worktree's (its `.git` is a file naming <repository>/.git/worktrees/<name>, and its branches are in
    /// <repository>/.git), or the repository's when `root` is a folder inside it. Empty outside a repository.
    static func gitDirs(outside root: String) -> [String] {
        let fm = FileManager.default
        func real(_ p: String) -> String { realpath(p, nil).map { r in defer { free(r) }; return String(cString: r) } ?? p }
        func outside(_ p: String) -> Bool { !(p == root || p.hasPrefix(root + "/")) }
        var dir = root
        while !dir.isEmpty {
            let dotGit = (dir == "/" ? "" : dir) + "/.git"
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit, isDirectory: &isDir) {
                if isDir.boolValue { return outside(dotGit) ? [real(dotGit)] : [] }
                guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8), text.hasPrefix("gitdir: ") else { return [] }
                var g = text.dropFirst(8).trimmingCharacters(in: .whitespacesAndNewlines)
                if !g.hasPrefix("/") { g = dir + "/" + g }
                let gitDir = real(g)
                var dirs = [gitDir]
                if let c = try? String(contentsOfFile: gitDir + "/commondir", encoding: .utf8) {
                    var common = c.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !common.hasPrefix("/") { common = gitDir + "/" + common }
                    common = real(common)
                    // The worktree's own folder is inside the repository's: watching that covers both.
                    dirs = gitDir.hasPrefix(common + "/") ? [common] : [gitDir, common]
                }
                return dirs.filter(outside)
            }
            if dir == "/" { break }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return []
    }

    /// Folders that changed on disk (reported by FSEvents): those listed in the tree are re-listed in place.
    /// While the sidebar is hidden nothing happens; it catches up when shown again.
    private func changedOnDisk(_ realPaths: [String]) {
        guard isOnScreen, let root = rootPath else { return }
        var dirs = Set<String>()
        var gitChanged = false
        for p in realPaths {
            var real = p
            while real.count > 1 && real.hasSuffix("/") { real.removeLast() }
            if watchedGitDirs.contains(where: { real == $0 || real.hasPrefix($0 + "/") }) {
                gitChanged = true
                continue
            }
            guard real == watchedRealRoot || real.hasPrefix(watchedRealRoot + "/") else { continue }
            let dir = root + real.dropFirst(watchedRealRoot.count)
            if dir.contains("/.git/") || dir.hasSuffix("/.git") { gitChanged = true }
            // Only folders listed in the tree matter (busy hidden folders like ~/Library change constantly).
            if dir == root || loadedNode(at: dir)?.children != nil { dirs.insert(dir) }
        }
        // Listing a folder refreshes git status too; inside .git only git status can have changed (a commit).
        dirs.forEach(refreshFolder)
        if dirs.isEmpty && gitChanged { refreshGit() }
    }

    override var isHidden: Bool {
        didSet { if oldValue && !isHidden { refreshVisible() } }
    }

    @objc private func appBecameActive(_ note: Notification) {
        if isOnScreen { refreshVisible() }
    }

    /// `items` plus a row for each file git tracks in `dir` that's gone from disk.
    private func withDeleted(_ items: [FileItem], in dir: String) -> [FileItem] {
        guard let names = gitStatus?.deleted[dir] else { return items }
        let present = Set(items.map(\.name))
        return items + names.filter { !present.contains($0) }.map {
            FileItem(name: $0, path: FilePaths.join(dir, $0), isDirectory: false, isDeleted: true)
        }
    }

    @objc private func filesChanged(_ note: Notification) {
        guard (note.object as AnyObject?) === fs, (note.userInfo?["sender"] as AnyObject?) !== self else { return }
        refreshGit()
        if let dirs = note.userInfo?["dirs"] as? [String] { Set(dirs).forEach(refreshFolder) } else { refresh(nil) }
    }

    /// Re-lists one folder already in the tree and inserts / removes just the rows that changed, so open
    /// folders, the selection and the scroll position stay as they are. A folder not loaded yet needs nothing.
    private func refreshFolder(_ dir: String) {
        if renaming != nil { reloadAfterRename = true; return }
        let parent: FileNode?
        if dir == rootPath {
            parent = nil
        } else if let n = loadedNode(at: dir), n.children != nil {
            parent = n
        } else {
            return
        }
        let fs = self.fs
        let key = "\(ObjectIdentifier(fs).hashValue)\n\(dir)"
        guard listing[key] == nil else { listing[key] = true; return }
        listing[key] = false
        fs.list(dir) { [weak self] result in
            guard let self else { return }
            if self.listing.removeValue(forKey: key) == true, fs === self.fs {
                DispatchQueue.main.async { self.refreshFolder(dir) }
            }
            guard fs === self.fs, let items = try? result.get() else { return }
            guard parent != nil || dir == self.rootPath else { return }
            let old = parent?.children ?? self.rootNodes
            let oldShown = parent?.shown ?? self.shownRoot
            // Rows that are still there keep their node, and with it whether they're open and what's loaded inside.
            let byName = Dictionary(old.map { ($0.item.name, $0) }, uniquingKeysWith: { a, _ in a })
            let fresh = FilePaths.sortedForDisplay(self.withDeleted(items, in: dir)).map { item -> FileNode in
                if let n = byName[item.name], n.item.isDirectory == item.isDirectory, n.item.isDeleted == item.isDeleted { return n }
                return FileNode(item, parent: parent)
            }
            let shown = self.filter(fresh)
            if let parent {
                parent.children = fresh
                parent.shown = shown
            } else {
                self.rootNodes = fresh
                self.shownRoot = shown
                self.showPlaceholder(items.isEmpty ? "This folder is empty." : nil)
            }
            let diff = shown.difference(from: oldShown) { $0 === $1 }
            self.outline.beginUpdates()
            for case .remove(let i, _, _) in diff.removals.reversed() {
                self.outline.removeItems(at: IndexSet(integer: i), inParent: parent, withAnimation: .effectFade)
            }
            for case .insert(let i, _, _) in diff.insertions {
                self.outline.insertItems(at: IndexSet(integer: i), inParent: parent, withAnimation: .effectFade)
            }
            self.outline.endUpdates()
            if let path = self.selectAfterRefresh, let n = self.loadedNode(at: path) {
                self.selectAfterRefresh = nil
                let row = self.outline.row(forItem: n)
                if row >= 0 { self.outline.selectRowIndexes([row], byExtendingSelection: false); self.outline.scrollRowToVisible(row) }
            }
            self.refreshMarks()
        }
        refreshGit()
    }

    /// Dev aids (DevTools sidebar-expand / sidebar-import / print-rows).
    func devExpand(_ name: String) {
        if let n = shownRoot.first(where: { $0.item.name == name }) { loadChildren(n) { [weak self] in self?.outline.expandItem(n) } }
    }
    /// The folder it's on, for Search in Project Folder.
    var shownFolder: (fs: FileSystem, path: String)? { rootPath.map { (fs, $0) } }

    /// Dev aid (DevTools sidebar-search): presses the magnifying glass.
    func devPressSearch() { buttons.first { $0.action == #selector(searchFolder(_:)) }?.performClick(nil) }

    @objc private func searchFolder(_ sender: Any?) {
        guard let (fs, path) = shownFolder else { return NSSound.beep() }
        onSearchFolder?(fs, path)
    }

    /// Dev aid (DevTools sidebar-click): a real click on the top-level row `name`.
    func devClick(_ name: String) {
        guard let w = window, let n = shownRoot.first(where: { $0.item.name == name }) else { return }
        let r = outline.rect(ofRow: outline.row(forItem: n))
        let p = outline.convert(NSPoint(x: r.minX + 80, y: r.midY), to: nil)
        func event(_ t: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        // The table tracks the press until it sees the release, so the release goes in the queue first.
        if let up = event(.leftMouseUp) { NSApp.postEvent(up, atStart: false) }
        if let down = event(.leftMouseDown) { w.sendEvent(down) }
    }

    /// Dev aid (DevTools sidebar-repo): a real click on the repository badge of the top-level row `name`.
    func devClickRepo(_ name: String) {
        guard let w = window, let n = shownRoot.first(where: { $0.item.name == name }) else { return }
        let row = outline.row(forItem: n)
        guard let rv = outline.rowView(atRow: row, makeIfNecessary: false) as? SidebarRowView, rv.repoRect != .zero else {
            return FileHandle.standardError.write("sidebar-repo: no badge on \(name)\n".data(using: .utf8)!)
        }
        let p = rv.convert(NSPoint(x: rv.repoRect.midX, y: rv.repoRect.midY), to: nil)
        func event(_ t: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        if let up = event(.leftMouseUp) { NSApp.postEvent(up, atStart: false) }
        if let down = event(.leftMouseDown) { w.sendEvent(down) }
    }

    /// Dev aids (DevTools sidebar-rename / sidebar-rename-to): starts renaming the top-level row `name`, and
    /// finishes it with `name` typed in, as Return does.
    func devBeginRename(_ name: String) {
        if let n = shownRoot.first(where: { $0.item.name == name }) { beginInlineRename(n) }
    }
    func devFinishRename(_ name: String) {
        renaming?.field.stringValue = name
        endInlineRename(commit: true, refocus: true)
    }
    func devImport(_ path: String) { if let root = rootPath { importFiles([path], into: root) } }
    var devRows: String {
        (0..<outline.numberOfRows).compactMap { node(at: $0) }.map {
            String(repeating: "  ", count: outline.level(forItem: $0)) + $0.item.name + (outline.isItemExpanded($0) ? "/ (open)" : "")
        }.joined(separator: "\n")
    }

    /// The node for `path` among the folders listed so far.
    private func loadedNode(at path: String) -> FileNode? {
        var nodes = rootNodes
        while let n = nodes.first(where: { path == $0.item.path || path.hasPrefix($0.item.path + "/") }) {
            if n.item.path == path { return n }
            nodes = n.children ?? []
        }
        return nil
    }

    /// Tells the other sidebars showing `fs` which folders changed.
    private func announce(_ fs: FileSystem, _ dirs: [String]) {
        NotificationCenter.default.post(name: .solanumFilesChanged, object: fs, userInfo: ["sender": self, "dirs": dirs])
    }

    private func beginActivity(_ text: String) -> Int {
        nextActivity += 1
        activities.append((nextActivity, text))
        onActivity?(text)
        return nextActivity
    }

    private func endActivity(_ id: Int) {
        activities.removeAll { $0.id == id }
        onActivity?(activities.last?.text)
    }

    private static func describe(_ paths: [String], move: Bool, into dir: String, on fs: FileSystem) -> String {
        let what = paths.count == 1 ? (paths[0] as NSString).lastPathComponent : "\(paths.count) items"
        let place = (fs.hostLabel.map { $0 + ":" } ?? "") + FilePaths.abbreviate(dir, home: fs.home)
        return "\(move ? "Moving" : "Copying") \(what) to \(place)"
    }

    // MARK: Terminal folder and open file

    /// Expands the folders down to `path` (somewhere under the root) and scrolls its row into view.
    private func reveal(_ path: String?) {
        guard let path, let root = rootPath, path != root else { return }
        let prefix = root == "/" ? "/" : root + "/"
        guard path.hasPrefix(prefix) else { return }
        let names = path.dropFirst(prefix.count).split(separator: "/").map(String.init)
        let token = loadToken
        func step(_ nodes: [FileNode], _ i: Int) {
            // Stops quietly if the tree was re-rooted meanwhile or the item is filtered out (hidden files).
            guard token == loadToken, i < names.count, let n = nodes.first(where: { $0.item.name == names[i] }) else { return }
            guard i < names.count - 1 else {
                let row = outline.row(forItem: n)
                if row >= 0 { outline.scrollRowToVisible(row) }
                refreshMarks()
                return
            }
            guard n.item.isDirectory else { return }
            let descend = { [weak self] in
                guard let self else { return }
                self.outline.expandItem(n)
                step(n.shown, i + 1)
            }
            if n.children == nil { loadChildren(n, descend) } else { descend() }
        }
        step(shownRoot, 0)
    }

    /// Called after anything that changes the rows, so it also re-fits the column.
    private func refreshMarks() {
        outline.enumerateAvailableRowViews { rowView, row in
            if let rv = rowView as? SidebarRowView, let n = node(at: row) { applyMarks(rv, n) }
        }
        fitColumn()
    }

    private func marks(_ n: FileNode) -> (terminal: SidebarRowView.Mark, file: SidebarRowView.Mark) {
        let collapsed = n.item.isDirectory && !outline.isItemExpanded(n)
        func mark(_ target: String?) -> SidebarRowView.Mark {
            guard let target else { return .none }
            if target == n.item.path { return .here }
            return collapsed && target.hasPrefix(n.item.path + "/") ? .inside : .none
        }
        return (mark(terminalTarget), mark(fileTarget))
    }

    private func applyMarks(_ rv: SidebarRowView, _ n: FileNode) {
        (rv.terminalMark, rv.fileMark) = marks(n)
        rv.repo = repoBadge(n)
        let code = n.item.isDeleted ? "D" : gitStatus?.code(for: n.item.path, isDirectory: n.item.isDirectory)
        rv.git = code.map { c in
            let b = GitTreeStatus.badge(c)
            return SidebarRowView.GitBadge(letter: b.letter, color: b.color, tinted: !n.item.isDirectory)
        }
    }

    /// Names are never cut short: the column is as wide as the longest row (scroll sideways to see it all), or the
    /// sidebar when everything fits. Rows all end at the column's edge, so the git letters line up there.
    private func fitColumn() {
        guard let column = outline.tableColumns.first else { return }
        let font = NSFont.systemFont(ofSize: 12.5)
        var widest: CGFloat = 0
        for row in 0..<outline.numberOfRows {
            guard let n = node(at: row) else { continue }
            let name = ceil((n.item.name as NSString).size(withAttributes: [.font: font]).width)
            // Room on the right for the git letter, plus the terminal glyph and open-file dot when shown. Not for a
            // repository's badge: it fits itself into what room the name leaves (widening the column for it put the
            // rows' outlines past the sidebar's edge).
            let m = marks(n)
            let trailing: CGFloat = 26 + (m.terminal == .none ? 0 : 18) + (m.file == .inside ? 11 : 0)
            // The cell's indent, then the icon (2 + 16 + 5) before the name.
            widest = max(widest, outline.frameOfCell(atColumn: 0, row: row).minX + 23 + name + trailing)
        }
        let width = max(scroll.contentView.bounds.width - outline.intercellSpacing.width, widest)
        if abs(column.width - width) > 0.5 { column.width = width }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        if let n = notification.userInfo?["NSObject"] as? FileNode, openFolders[openFoldersKey]?.contains(n.item.path) != true {
            openFolders[openFoldersKey, default: []].insert(n.item.path)
            onOpenFoldersChanged?(openFolders)
        }
        reloadIcon(notification)
        refreshMarks()
    }

    /// An icon pack can draw open folders differently.
    private func reloadIcon(_ notification: Notification) {
        guard IconPacks.current != nil, let n = notification.userInfo?["NSObject"] as? FileNode else { return }
        let row = outline.row(forItem: n)
        if row >= 0 { outline.reloadData(forRowIndexes: [row], columnIndexes: [0]) }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        reloadIcon(notification)
        if let n = notification.userInfo?["NSObject"] as? FileNode {
            // Folders inside close with it.
            let path = n.item.path
            openFolders[openFoldersKey] = openFolders[openFoldersKey]?.filter { $0 != path && !$0.hasPrefix(path + "/") }
            onOpenFoldersChanged?(openFolders)
        }
        refreshMarks()
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = item as? FileNode else { return shownRoot.count }
        return n.shown.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let n = item as? FileNode else { return shownRoot[index] }
        return n.shown[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? FileNode)?.item.isDirectory ?? false
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let n = notification.userInfo?["NSObject"] as? FileNode, n.children == nil else { return }
        loadChildren(n)
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let rv = SidebarRowView()
        if let n = item as? FileNode { applyMarks(rv, n) }
        return rv
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FileNode else { return nil }
        let id = NSUserInterfaceItemIdentifier("FileCell")
        let cell = (outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView) ?? makeCell(id)
        let th = Config.shared.theme
        if node.item.isDeleted {
            cell.textField?.attributedStringValue = NSAttributedString(string: node.item.name, attributes: [
                .strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: th.foreground.withAlphaComponent(0.45),
                .font: cell.textField?.font ?? .systemFont(ofSize: 12.5)])
        } else {
            cell.textField?.stringValue = node.item.name
            cell.textField?.textColor = node.item.isHidden ? th.foreground.withAlphaComponent(0.55) : th.foreground.withAlphaComponent(0.9)
        }
        if let img = IconPacks.current?.icon(forName: node.item.name, directory: node.item.isDirectory,
                                             expanded: outlineView.isItemExpanded(node), light: !th.isDark) {
            cell.imageView?.image = img
            return cell
        }
        let symbol = node.item.isDirectory ? "folder.fill" : Self.symbol(for: node.item.name)
        let tint = node.item.isDirectory ? th.accent.withAlphaComponent(0.85) : th.dimText
        cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular).applying(.init(paletteColors: [tint])))
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let img = NSImageView()
        let text = NSTextField(labelWithString: "")
        text.font = .systemFont(ofSize: 12.5)
        text.lineBreakMode = .byClipping
        for v in [img, text] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(v)
        }
        cell.imageView = img
        cell.textField = text
        NSLayoutConstraint.activate([
            img.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            img.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            img.widthAnchor.constraint(equalToConstant: 16),
            text.leadingAnchor.constraint(equalTo: img.trailingAnchor, constant: 5),
            // Clear of the git letter drawn at the row's right edge.
            text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -20),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    /// The kind of file (Core/FileKind.swift, shared with Windows) as an SF Symbol.
    static func symbol(for name: String) -> String {
        switch FileKind(name: name) {
        case .image: return "photo"
        case .archive: return "doc.zipper"
        case .pdf: return "doc.richtext"
        case .video: return "film"
        case .audio: return "waveform"
        case .text: return "doc.text"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .other: return "doc"
        }
    }

    // MARK: Clicks

    private func node(at row: Int) -> FileNode? {
        row >= 0 ? outline.item(atRow: row) as? FileNode : nil
    }

    @objc private func rowClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard let n = node(at: row) else { return }
        // Clicks on the disclosure triangle already toggled the folder.
        if let e = NSApp.currentEvent, outline.frameOfOutlineCell(atRow: row).contains(outline.convert(e.locationInWindow, from: nil)) { return }
        if NSApp.currentEvent?.modifierFlags.contains(.command) == true || NSApp.currentEvent?.modifierFlags.contains(.shift) == true { return }
        if n.item.isDeleted { return }
        if n.item.isDirectory {
            outline.isItemExpanded(n) ? outline.collapseItem(n) : outline.expandItem(n)
        } else {
            onShowFile?(fs, n.item.path)
        }
    }

    @objc private func rowDoubleClicked(_ sender: Any?) {
        guard let n = node(at: outline.clickedRow), !n.item.isDeleted else { return }
        if n.item.isDirectory { onChangeDirectory?(n.item.path) } else { onOpenFileInTab?(fs, n.item.path) }
    }

    /// Opens the selected file, or toggles the selected folder: ⌘↓ moves the focus into the file, Space stays here.
    func openSelection(focus: Bool) {
        guard let n = node(at: outline.selectedRow), !n.item.isDeleted else { return }
        if n.item.isDirectory {
            outline.isItemExpanded(n) ? outline.collapseItem(n) : outline.expandItem(n)
        } else if focus {
            onOpenFile?(fs, n.item.path)
        } else {
            onShowFile?(fs, n.item.path)
        }
    }

    // MARK: Targets of an action

    /// The clicked row (or the selection, if the click was inside it); the keyboard selection otherwise.
    private func targetNodes(fromMenu: Bool) -> [FileNode] {
        let clicked = outline.clickedRow
        if fromMenu, clicked >= 0, !outline.selectedRowIndexes.contains(clicked) {
            return node(at: clicked).map { [$0] } ?? []
        }
        return outline.selectedRowIndexes.compactMap { node(at: $0) }
    }

    /// Folder that new or pasted items go into: the clicked folder, the clicked file's folder, or the root.
    private func destinationFolder(_ nodes: [FileNode]) -> String? {
        guard let n = nodes.first else { return rootPath }
        return n.item.isDirectory ? n.item.path : FilePaths.parent(n.item.path)
    }

    private var menuContext = false

    private func names(in dir: String, on fs: FileSystem? = nil, _ done: @escaping (Set<String>) -> Void) {
        (fs ?? self.fs).list(dir) { done(Set(((try? $0.get()) ?? []).map(\.name))) }
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let nodes = targetNodes(fromMenu: true)
        let single = nodes.count == 1 ? nodes.first : nil
        func add(_ title: String, _ action: Selector, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menuContext = true
        if let n = single, !n.item.isDirectory {
            add("Open", #selector(openFromMenu(_:)))
            if MarkdownHTML.isMarkdown(path: n.item.name), !n.item.isDeleted {
                add("Open Preview", #selector(openPreviewFromMenu(_:)))
            }
            if n.item.isDeleted || gitStatus?.code(for: n.item.path, isDirectory: false) != nil {
                add("Open Working Tree", #selector(openDiffFromMenu(_:)))
            }
        }
        if let n = single, n.item.isDirectory {
            add("Open in Solanum", #selector(cdFromMenu(_:)))
            add("Pin as Sidebar Root", #selector(pinFromMenu(_:)))
            if repos[n.item.path] != nil || GitRepoScan.inside(n.item.path, Array(repos.values)) > 0 {
                add("Show Git Changes", #selector(gitChangesFromMenu(_:)))
            }
        }
        if single != nil { menu.addItem(.separator()) }
        add("New File…", #selector(newFile(_:)))
        add("New Folder…", #selector(newFolder(_:)))
        menu.addItem(.separator())
        if !nodes.isEmpty {
            add("Cut", #selector(cut(_:)))
            add("Copy", #selector(copy(_:)))
        }
        add("Paste", #selector(paste(_:)), enabled: Self.clipboard != nil)
        if !nodes.isEmpty {
            add("Duplicate", #selector(duplicate(_:)))
            menu.addItem(.separator())
            add(nodes.count > 1 ? "Copy Paths" : "Copy Path", #selector(copyPath(_:)))
            if single != nil { add("Rename…", #selector(rename(_:))) }
            add(fs.isRemote ? "Delete…" : "Move to Trash", #selector(delete(_:)))
        }
        menu.addItem(.separator())
        if fs.isRemote {
            if !nodes.isEmpty { add("Download to Downloads", #selector(download(_:))) }
            add("Upload Files Here…", #selector(uploadPicker(_:)))
        } else {
            add("Reveal in Finder", #selector(revealInFinder(_:)))
            if let n = single, !n.item.isDirectory { add("Open with Default App", #selector(openExternally(_:))) }
            if !nodes.isEmpty, !nodes.contains(where: \.item.isDeleted), let with = OpenWith.item(for: nodes.map(\.item.path)) { menu.addItem(with) }
        }
        add("Refresh", #selector(refresh(_:)))
    }

    func menuDidClose(_ menu: NSMenu) {
        // Actions run after the menu closes; let them see the clicked row first.
        DispatchQueue.main.async { self.menuContext = false }
    }

    private var targets: [FileNode] { targetNodes(fromMenu: menuContext) }

    @objc private func openFromMenu(_ sender: Any?) {
        if let n = targets.first { onOpenFile?(fs, n.item.path) }
    }

    @objc private func openPreviewFromMenu(_ sender: Any?) {
        if let n = targets.first { onOpenPreview?(fs, n.item.path) }
    }

    @objc private func openDiffFromMenu(_ sender: Any?) {
        if let n = targets.first { onOpenDiff?(fs, n.item.path) }
    }

    @objc private func cdFromMenu(_ sender: Any?) {
        if let n = targets.first { onChangeDirectory?(n.item.path) }
    }

    @objc private func pinFromMenu(_ sender: Any?) {
        if let n = targets.first, n.item.isDirectory { pin(n.item.path) }
    }

    @objc private func showMoreMenu(_ sender: NSButton) {
        let menu = NSMenu()
        let hidden = ActionMenuItem("Show Hidden Files", checked: showHidden) { [weak self] in self?.toggleHidden() }
        menu.addItem(hidden)
        menu.addItem(ActionMenuItem("Collapse All") { [weak self] in self?.outline.collapseItem(nil, collapseChildren: true) })
        ThemedDropdown.show(menu, under: sender, rect: sender.bounds)
    }

    private func toggleHidden() {
        showHidden.toggle()
        UserDefaults.standard.set(showHidden, forKey: "solanum.sidebar.showHidden")
        reload(expanding: expandedPaths)
    }

    @objc private func goToParent(_ sender: Any?) {
        guard let root = rootPath, root != "/" else { return }
        setRoot(FilePaths.parent(root))
    }

    // MARK: File operations

    private func fail(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        if let w = window { alert.beginSheetModal(for: w) } else { alert.runModal() }
        refresh(nil)
    }

    @objc func newFile(_ sender: Any?) { startCreating(folder: false) }
    @objc func newFolder(_ sender: Any?) { startCreating(folder: true) }

    /// A new file or folder, as in VS Code: an empty row at the top of the folder it goes in (opened first), named in
    /// place as a rename is. Return makes it (a file then opens); Escape, clicking away or no name takes the row away.
    private var creating: (dir: String, folder: Bool)?

    private func startCreating(folder: Bool) {
        guard renaming == nil, creating == nil, let dir = destinationFolder(targets) else { return }
        let parent = targets.first.flatMap { $0.item.isDirectory ? $0 : $0.parent }
        let add = { [weak self] in
            guard let self, self.renaming == nil else { return }
            let n = FileNode(FileItem(name: "", path: FilePaths.join(dir, ".solanum-new"), isDirectory: folder), parent: parent)
            if let parent { parent.shown.insert(n, at: 0) } else { self.shownRoot.insert(n, at: 0) }
            self.outline.insertItems(at: [0], inParent: parent, withAnimation: .effectFade)
            self.creating = (dir, folder)
            self.beginInlineRename(n)
        }
        guard let parent, !outline.isItemExpanded(parent) else { return add() }
        if parent.children == nil {
            loadChildren(parent) { [weak self] in
                self?.outline.expandItem(parent)
                add()
            }
        } else {
            outline.expandItem(parent)
            add()
        }
    }

    /// The names already in the folder being named in (renaming or making): one of those is shown red and isn't taken.
    private var takenNames: Set<String> = []
    /// What's typed is one of them.
    private var nameTaken = false

    /// Whether `name` is taken in the folder, other than by the item being renamed (on this Mac, whatever its case, as
    /// its disk mostly doesn't tell cases apart).
    private func isTaken(_ name: String, except own: String) -> Bool {
        guard !name.isEmpty else { return false }
        if fs.isRemote { return name != own && takenNames.contains(name) }
        let folded = name.lowercased()
        return folded != own.lowercased() && takenNames.contains { $0.lowercased() == folded }
    }

    /// Red while what's typed is taken.
    private func checkName() {
        guard let r = renaming else { return }
        let name = r.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        nameTaken = isTaken(name, except: r.node.item.name)
        let th = Config.shared.theme
        r.field.textColor = nameTaken ? th.red : th.foreground
        r.field.layer?.borderColor = (nameTaken ? th.red : th.accent).cgColor
        r.field.toolTip = nameTaken ? "A file or folder “\(name)” is already here. Choose a different name." : nil
    }

    func controlTextDidChange(_ obj: Notification) {
        if let r = renaming, (obj.object as? NSTextField) === r.field { checkName() }
    }

    /// Refreshes, keeping `dir` open so a newly created item is visible.
    private func refreshShowing(_ dir: String) {
        var paths = expandedPaths
        var d = dir
        while let root = rootPath, d.hasPrefix(root), d != root {
            paths.insert(d)
            d = FilePaths.parent(d)
        }
        reload(expanding: paths)
    }

    @objc func rename(_ sender: Any?) {
        guard let n = targets.first else { return }
        // From the context menu: once it has closed, or the row's field loses focus to it straight away.
        DispatchQueue.main.async { [weak self] in self?.beginInlineRename(n) }
    }

    /// Return (or F2) on the selected row.
    func renameSelection() {
        if let n = node(at: outline.selectedRow) { beginInlineRename(n) }
    }

    // MARK: Renaming in place

    /// The row being renamed, as in VS Code: its name becomes a field right there, with the name before the
    /// extension selected. Return or clicking away renames; Escape puts the name back.
    private var renaming: (node: FileNode, field: NSTextField, fill: NSLayoutConstraint)?
    /// Reloads that came in meanwhile (a reload would take the field away mid-edit), run once it's done.
    private var reloadAfterRename = false
    /// The renamed item's new path, selected once its folder has been listed again.
    private var selectAfterRefresh: String?

    private func beginInlineRename(_ n: FileNode) {
        guard renaming == nil, !n.item.isDeleted else { return }
        let row = outline.row(forItem: n)
        guard row >= 0 else { return }
        outline.selectRowIndexes([row], byExtendingSelection: false)
        outline.scrollRowToVisible(row)
        guard let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
              let field = cell.textField else { return }
        let th = Config.shared.theme
        field.stringValue = n.item.name
        field.textColor = th.foreground
        field.isEditable = true
        field.isSelectable = true
        field.drawsBackground = true
        field.backgroundColor = th.background
        field.focusRingType = .none
        field.wantsLayer = true
        field.layer?.borderWidth = 1
        field.layer?.borderColor = th.accent.cgColor
        field.layer?.cornerRadius = 3
        field.delegate = self
        // As wide as the row allows (still clear of the git letter), so a longer name has room.
        let fill = field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -20)
        fill.isActive = true
        renaming = (n, field, fill)
        takenNames = []
        nameTaken = false
        names(in: creating?.dir ?? FilePaths.parent(n.item.path)) { [weak self] names in
            guard let self, self.renaming?.node === n else { return }
            self.takenNames = names
            self.checkName()
        }
        window?.makeFirstResponder(field)
        let stem = n.item.isDirectory ? n.item.name : (n.item.name as NSString).deletingPathExtension
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: (stem.isEmpty ? n.item.name : stem).utf16.count)
    }

    /// `refocus`: back to the tree (Return, Escape), as opposed to focus having already moved elsewhere.
    private func endInlineRename(commit: Bool, refocus: Bool) {
        guard let (n, field, fill) = renaming else { return }
        renaming = nil
        if refocus { window?.makeFirstResponder(outline) }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        fill.isActive = false
        field.isEditable = false
        field.isSelectable = false
        field.drawsBackground = false
        field.layer?.borderWidth = 0
        field.delegate = nil
        field.toolTip = nil
        let taken = isTaken(name, except: n.item.name)
        let usable = !name.isEmpty && !name.contains("/") && name != "." && name != ".." && !taken
        if let c = creating {
            creating = nil
            // The row was only for naming: gone, and the real one comes with the folder's listing.
            let parent = n.parent
            if let i = (parent?.shown ?? shownRoot).firstIndex(where: { $0 === n }) {
                if let parent { parent.shown.remove(at: i) } else { shownRoot.remove(at: i) }
                outline.removeItems(at: [i], inParent: parent, withAnimation: .effectFade)
            }
            if commit, usable {
                let path = FilePaths.join(c.dir, name)
                fs.perform(c.folder ? .makeDirectory(path) : .makeFile(path)) { [weak self] error in
                    guard let self else { return }
                    if let error { return self.fail(c.folder ? "Couldn't create the folder" : "Couldn't create the file", error) }
                    self.selectAfterRefresh = path
                    self.refreshShowing(c.dir)
                    if !c.folder { self.onOpenFile?(self.fs, path) }
                }
            }
            if reloadAfterRename {
                reloadAfterRename = false
                refreshVisible()
            }
            return
        }
        let dir = FilePaths.parent(n.item.path)
        if commit, name != n.item.name, usable {
            let to = FilePaths.join(dir, name)
            field.stringValue = name
            fs.perform(.move(n.item.path, to: to)) { [weak self] error in
                guard let self else { return }
                if let error {
                    self.outline.reloadItem(n)
                    return self.fail("Couldn't rename “\(n.item.name)”", error)
                }
                NotificationCenter.default.post(name: .solanumFileRenamed, object: self.fs, userInfo: ["old": n.item.path, "new": to])
                self.selectAfterRefresh = to
                self.refreshFolder(dir)
                self.announce(self.fs, [dir])
            }
        } else {
            outline.reloadItem(n)
        }
        if reloadAfterRename {
            reloadAfterRename = false
            refreshVisible()
        }
    }

    @objc func delete(_ sender: Any?) {
        let nodes = targets
        guard !nodes.isEmpty, let w = window else { return }
        let alert = NSAlert()
        let what = nodes.count == 1 ? "“\(nodes[0].item.name)”" : "\(nodes.count) items"
        if fs.isRemote {
            alert.messageText = "Delete \(what)?"
            alert.informativeText = "This permanently deletes \(nodes.count == 1 ? "it" : "them") on \(fs.hostLabel ?? "the server"). This can't be undone."
            alert.addButton(withTitle: "Delete")
        } else {
            alert.messageText = "Move \(what) to the Trash?"
            alert.addButton(withTitle: "Move to Trash")
        }
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: w) { [weak self] resp in
            guard let self, resp == .alertFirstButtonReturn else { return }
            self.fs.perform(.delete(nodes.map(\.item.path))) { error in
                if let error { return self.fail("Couldn't delete \(what)", error) }
                self.refresh(nil)
            }
        }
    }

    @objc func copy(_ sender: Any?) { stash(cut: false) }
    @objc func cut(_ sender: Any?) { stash(cut: true) }

    private func stash(cut: Bool) {
        let paths = targets.map(\.item.path)
        guard !paths.isEmpty else { return }
        Self.clipboard = (fs, paths, cut)
        // Also put the paths on the system clipboard so they can be pasted into the terminal.
        NSPasteboard.general.clearContents()
        if fs.isRemote {
            NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
        } else {
            NSPasteboard.general.writeObjects(paths.map { URL(fileURLWithPath: $0) as NSURL })
            NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
        }
    }

    @objc func paste(_ sender: Any?) {
        guard let clip = Self.clipboard, let dir = destinationFolder(targets) else {
            NSSound.beep()
            return
        }
        copyOrMove(clip.paths, from: clip.fs, into: dir, move: clip.cut)
        if clip.cut { Self.clipboard = nil }
    }

    @objc func duplicate(_ sender: Any?) {
        let nodes = targets
        guard let first = nodes.first else { return }
        let dir = FilePaths.parent(first.item.path)
        transfer(nodes.filter { FilePaths.parent($0.item.path) == dir }.map(\.item.path), into: dir, move: false)
    }

    /// Copies or moves `paths` (on this sidebar's file system) into `dir`, renaming on collisions.
    private func transfer(_ paths: [String], into dir: String, move: Bool) {
        let fs = self.fs
        let activity = beginActivity(Self.describe(paths, move: move, into: dir, on: fs))
        let sources = move ? Array(Set(paths.map(FilePaths.parent))) : []
        names(in: dir) { [weak self] existing in
            var taken = existing
            var remaining = paths.count
            var firstError: Error?
            for p in paths {
                let name = (p as NSString).lastPathComponent
                if move && FilePaths.parent(p) == dir { remaining -= 1; continue }
                if move && (dir == p || dir.hasPrefix(p + "/")) { remaining -= 1; continue }
                let target = FilePaths.uniqueName(name, taken: taken)
                taken.insert(target)
                let to = FilePaths.join(dir, target)
                fs.perform(move ? .move(p, to: to) : .copy(p, to: to)) { error in
                    if firstError == nil { firstError = error }
                    remaining -= 1
                    if remaining == 0 { self?.finishTransfer(firstError, dir, sources, move, activity) }
                }
            }
            if remaining == 0 { self?.finishTransfer(firstError, dir, sources, move, activity) }
        }
    }

    private func finishTransfer(_ error: Error?, _ dir: String, _ sources: [String], _ move: Bool, _ activity: Int) {
        endActivity(activity)
        if let error { return fail(move ? "Couldn't move the items" : "Couldn't copy the items", error) }
        ([dir] + sources).forEach(refreshFolder)
        announce(fs, [dir] + sources)
    }

    /// Copies or moves `paths` from `src` into `dir` on `dst` (this sidebar's file system unless given).
    /// Within one file system that's a plain cp / mv; between two, each item is streamed across in turn
    /// (see `FileTransfer`) and a move deletes the originals once all of them have arrived. `then` gets
    /// the new paths.
    private func copyOrMove(_ paths: [String], from src: FileSystem, into dir: String, on dst: FileSystem? = nil,
                            move: Bool, then: (([String]) -> Void)? = nil) {
        let dst = dst ?? fs
        guard !paths.isEmpty else { return }
        if src === dst && dst === fs { return transfer(paths, into: dir, move: move) }
        let what = paths.count == 1 ? "“\((paths[0] as NSString).lastPathComponent)”" : "\(paths.count) items"
        let activity = beginActivity(Self.describe(paths, move: move, into: dir, on: dst))
        names(in: dir, on: dst) { [weak self] existing in
            var taken = existing
            let jobs = paths.map { p -> (from: String, name: String) in
                let name = FilePaths.uniqueName((p as NSString).lastPathComponent, taken: taken)
                taken.insert(name)
                return (p, name)
            }
            func finish(_ error: Error?) {
                guard let self else { return }
                self.endActivity(activity)
                self.announce(dst, [dir])
                if dst === self.fs { self.refreshFolder(dir) }
                if let error {
                    self.fail(move ? "Couldn't move \(what)" : "Couldn't copy \(what)", error)
                    return
                }
                then?(jobs.map { FilePaths.join(dir, $0.name) })
                guard move else { return }
                let sources = Array(Set(paths.map(FilePaths.parent)))
                src.perform(.delete(paths)) { [weak self] error in
                    guard let self else { return }
                    self.announce(src, sources)
                    if src === self.fs { sources.forEach(self.refreshFolder) }
                    if let error { self.fail("Copied \(what), but couldn't remove the originals", error) }
                }
            }
            func next(_ i: Int) {
                guard i < jobs.count else { return finish(nil) }
                FileTransfer.copy(jobs[i].from, from: src, into: dir, as: jobs[i].name, on: dst) { error in
                    if let error { return finish(error) }
                    next(i + 1)
                }
            }
            next(0)
        }
    }

    @objc func copyPath(_ sender: Any?) {
        let paths = targets.map(\.item.path)
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    @objc private func revealInFinder(_ sender: Any?) {
        let urls = targets.map { URL(fileURLWithPath: $0.item.path) }
        if urls.isEmpty, let root = rootPath {
            NSWorkspace.shared.open(URL(fileURLWithPath: root))
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    @objc private func openExternally(_ sender: Any?) {
        targets.forEach { NSWorkspace.shared.open(URL(fileURLWithPath: $0.item.path)) }
    }

    @objc private func download(_ sender: Any?) {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path ?? NSHomeDirectory()
        copyOrMove(targets.map(\.item.path), from: fs, into: downloads, on: LocalFileSystem.shared, move: false) { paths in
            NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
        }
    }

    @objc private func uploadPicker(_ sender: Any?) {
        guard let w = window, let dir = destinationFolder(targets) else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Upload"
        panel.message = "Upload to \(fs.hostLabel ?? "server"):\(dir)"
        panel.beginSheetModal(for: w) { [weak self] resp in
            guard resp == .OK else { return }
            self?.importFiles(panel.urls.map(\.path), into: dir)
        }
    }

    /// Files from Finder: copied (here) or uploaded (ssh).
    private func importFiles(_ localPaths: [String], into dir: String) {
        if let pane = sudoShell?(), (fs as? RemoteSession) === pane.remote, SudoHandoff.canSend(through: pane) {
            let activity = beginActivity(Self.describe(localPaths, move: false, into: dir, on: fs))
            pane.sendToHost(localPaths, into: dir) { [weak self] in
                self?.endActivity(activity)
                self?.refreshFolder(dir)
            }
            return
        }
        copyOrMove(localPaths, from: LocalFileSystem.shared, into: dir, move: false)
    }

    // MARK: Drag and drop

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let n = item as? FileNode, !n.item.isDeleted else { return nil }
        if let remote = fs as? RemoteSession { return RemoteFilePromise(remote, n.item) }
        let pb = NSPasteboardItem()
        pb.setString(n.item.path, forType: internalDragType)
        pb.setString(URL(fileURLWithPath: n.item.path).absoluteString, forType: .fileURL)
        pb.setString(n.item.path, forType: .string)
        return pb
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forItems draggedItems: [Any]) {
        dragOrigin = (fs, draggedItems.compactMap { ($0 as? FileNode)?.item.path })
        dragFolders = Set(draggedItems.compactMap { ($0 as? FileNode).flatMap { $0.item.isDirectory ? $0.item.path : nil } })
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragOrigin = nil
        dragFolders = []
    }

    private func dropFolder(_ item: Any?) -> FileNode? {
        guard let n = item as? FileNode else { return nil }
        return n.item.isDirectory ? n : n.parent
    }

    /// A drag from this or another sidebar: where it came from, and whether it moves. As in Finder, it
    /// moves within one file system and copies between two; ⌥ forces a copy, ⌘ a move.
    private func sidebarDrag(_ info: NSDraggingInfo) -> (fs: FileSystem, paths: [String], move: Bool)? {
        guard let origin = (info.draggingSource as? FileOutlineView)?.sidebar?.dragOrigin else { return nil }
        let mask = info.draggingSourceOperationMask
        let move = origin.fs === fs ? mask != .copy : mask == .generic
        return (origin.fs, origin.paths, move)
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        let target = dropFolder(item)
        outlineView.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
        if let drag = sidebarDrag(info) {
            guard drag.move else { return .copy }
            return info.draggingSourceOperationMask.contains(.move) ? .move : .generic
        }
        return info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let dir = dropFolder(item)?.item.path ?? rootPath else { return false }
        if let drag = sidebarDrag(info) {
            copyOrMove(drag.paths, from: drag.fs, into: dir, move: drag.move)
            return !drag.paths.isEmpty
        }
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        importFiles(urls.map(\.path), into: dir)
        return true
    }
}

/// An ssh file or folder dragged out of the sidebar. Finder (or any app that takes file promises) gets it
/// downloaded to wherever it's dropped; the terminal and other sidebars read its path from the pasteboard.
final class RemoteFilePromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
    private let remote: RemoteSession
    private let item: FileItem

    init(_ remote: RemoteSession, _ item: FileItem) {
        self.remote = remote
        self.item = item
        super.init()
        fileType = item.isDirectory ? UTType.folder.identifier : UTType.data.identifier
        delegate = self
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [internalDragType, .string]
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == internalDragType || type == .string ? item.path : super.pasteboardPropertyList(forType: type)
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        item.name
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        let dir = url.deletingLastPathComponent().path
        let taken = Set((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [])
        FileTransfer.copy(item.path, from: remote, into: dir, as: FilePaths.uniqueName(url.lastPathComponent, taken: taken),
                          on: LocalFileSystem.shared, completionHandler)
    }
}

/// Keyboard shortcuts for the tree, as in VS Code: Return (or F2) renames, ⌘↓ opens, Space shows, ⌘⌫ deletes,
/// ⌘C / ⌘X / ⌘V copy, cut and paste.
final class FileOutlineView: NSOutlineView {
    weak var sidebar: FileSidebarView?

    /// Right-click: the row under the pointer is picked (as in Finder; on empty space, nothing is), and its menu shows as
    /// Solanum's dropdown, acting on what's picked.
    override func rightMouseDown(with e: NSEvent) { _ = menu(for: e) }

    /// A click on a folder's repository badge opens Git Changes for it rather than picking the row.
    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let r = row(at: p)
        if r >= 0, let rv = rowView(atRow: r, makeIfNecessary: false) as? SidebarRowView, rv.repoRect.contains(convert(p, to: rv)) {
            sidebar?.repoBadgeClicked(row: r)
            return
        }
        super.mouseDown(with: e)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let sidebar else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let r = row(at: p)
        if r >= 0, !selectedRowIndexes.contains(r) { selectRowIndexes([r], byExtendingSelection: false) }
        if r < 0 { deselectAll(nil) }
        let m = NSMenu()
        sidebar.menuNeedsUpdate(m)
        sidebar.menuDidClose(m)
        ThemedDropdown.show(m, at: p, in: self)
        return nil
    }

    // Disclosure triangles and row contents sit a little in from the edge, inside the rounded selection
    // highlight (which is inset 6pt) instead of hanging off its left end.
    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        super.frameOfOutlineCell(atRow: row).offsetBy(dx: 7, dy: 0)
    }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        var r = super.frameOfCell(atColumn: column, row: row)
        r.origin.x += 7
        r.size.width = max(0, r.size.width - 13)
        return r
    }

    override func keyDown(with e: NSEvent) {
        let mods = e.modifierFlags.intersection([.command, .control, .option, .shift])
        switch (e.keyCode, mods) {
        case (36, []), (76, []), (120, []): sidebar?.renameSelection()
        case (125, .command): sidebar?.openSelection(focus: true)
        case (49, []): sidebar?.openSelection(focus: false)
        case (51, .command): sidebar?.delete(nil)
        case (7, .command): sidebar?.cut(nil)
        default: super.keyDown(with: e)
        }
    }

    @objc func copy(_ sender: Any?) { sidebar?.copy(sender) }
    @objc func paste(_ sender: Any?) { sidebar?.paste(sender) }
    @objc func cut(_ sender: Any?) { sidebar?.cut(sender) }
}

/// Selection highlight in the theme's colors, plus markers for the terminal's folder and the open file.
final class SidebarRowView: NSTableRowView {
    /// `here`: this row is it. `inside`: it's somewhere in this collapsed folder.
    enum Mark { case none, here, inside }

    var terminalMark = Mark.none { didSet { if terminalMark != oldValue { needsDisplay = true; updateTip() } } }
    var fileMark = Mark.none { didSet { if fileMark != oldValue { needsDisplay = true; updateTip() } } }

    /// Git's letter for the row (U, A, M, D, R, C), and whether the row is shaded in its color (files, not folders).
    struct GitBadge: Equatable {
        let letter: String
        let color: NSColor
        let tinted: Bool
    }
    var git: GitBadge? { didSet { if git != oldValue { needsDisplay = true } } }

    /// On a repository's folder: its branch, changed files and how it stands against its upstream. On a collapsed
    /// folder with repositories inside: how many.
    struct RepoBadge: Equatable {
        var branch: String
        var changes: Int
        var ahead: Int
        var behind: Int
        var inside: Int
        /// What's inside is worktrees (of a repository elsewhere), not repositories.
        var worktrees = false

        static let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)

        typealias Part = (String, NSFont, NSColor)

        /// What it says, in pieces with their colors, the branch cut to `keep` characters at each end.
        private func parts(_ th: Theme, keep: Int?) -> [Part] {
            if inside > 0 { return [("\(inside) \(worktrees ? "worktree" : "repo")\(inside == 1 ? "" : "s")", Self.font, th.dimText)] }
            var out: [Part] = []
            if let keep {
                let name = branch.count > keep * 2 + 1 ? String(branch.prefix(keep)) + "…" + String(branch.suffix(keep)) : branch
                out.append((name, Self.font, GitPalette.gold(th)))
            }
            // As in the Git views: changes gold, ahead green, behind red.
            if changes > 0 { out.append(("●\(changes)", Self.countFont, GitPalette.gold(th))) }
            if ahead > 0 { out.append(("↑\(ahead)", Self.countFont, GitPalette.ahead(th))) }
            if behind > 0 { out.append(("↓\(behind)", Self.countFont, GitPalette.behind(th))) }
            return out
        }

        /// What fits in `room` beside the folder's name: the branch shortened (its middle left out) or left out, the
        /// counts kept; nil when not even they fit (the outline and the tooltip still say it's a repository). It had
        /// been drawn over long names.
        func parts(_ th: Theme, fitting room: CGFloat) -> [Part]? {
            let keeps: [Int?] = inside > 0 ? [nil] : [8, 6, 4, 2, nil]
            for k in keeps {
                let p = parts(th, keep: k)
                if !p.isEmpty, Self.width(p) <= room { return p }
            }
            return nil
        }

        static func width(_ parts: [Part]) -> CGFloat {
            parts.reduce(CGFloat(10)) { $0 + ceil(($1.0 as NSString).size(withAttributes: [.font: $1.1]).width) + 4 } - 4
        }

        var tip: String {
            if inside > 0 { return worktrees ? "\(inside) worktree\(inside == 1 ? "" : "s") inside · click for Git Changes" : "\(inside) repositor\(inside == 1 ? "y" : "ies") inside · click for Git Changes" }
            var t = "Repository on \(branch)"
            if changes > 0 { t += " · \(changes) changed file\(changes == 1 ? "" : "s")" }
            if ahead > 0 { t += " · \(ahead) to push" }
            if behind > 0 { t += " · \(behind) to pull" }
            return t + " · click for Git Changes"
        }
    }
    var repo: RepoBadge? { didSet { if repo != oldValue { needsDisplay = true; updateTip() } } }
    /// Where the repository badge was drawn, for clicks on it.
    private(set) var repoRect = NSRect.zero
    /// Made once rather than on every row redraw.
    private static let letterFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)

    private func updateTip() {
        var parts: [String] = []
        if terminalMark == .here { parts.append("Solanum is in this folder") }
        if terminalMark == .inside { parts.append("Solanum is in a folder inside") }
        if fileMark == .here { parts.append("Open in the editor") }
        if fileMark == .inside { parts.append("The open file is inside") }
        if let repo { parts.append(repo.tip) }
        toolTip = parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        let th = Config.shared.theme
        let pill = bounds.insetBy(dx: 6, dy: 1)
        // A dark, muted wash in the change's color.
        if let git, git.tinted {
            git.color.withAlphaComponent(th.isDark ? 0.12 : 0.16).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5).fill()
        }
        if terminalMark == .here || fileMark == .here {
            th.accent.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5).fill()
        }
        // A repository's folder: outlined, so it stands out among the folders around it.
        if let repo, repo.inside == 0 {
            let box = NSBezierPath(roundedRect: pill.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
            th.accent.withAlphaComponent(0.06).setFill()
            box.fill()
            th.accent.withAlphaComponent(th.isDark ? 0.55 : 0.6).setStroke()
            box.lineWidth = 1
            box.stroke()
        }
        // Right edge: a terminal glyph where the shell is (faded on a collapsed folder it's inside), and a dot
        // on a collapsed folder holding the open file. The edge that's in view: the column can be wider than the
        // sidebar (a long name somewhere), and these would sit past it, cut off.
        var x = min(pill.maxX, visibleRect.maxX - 6) - 7
        if let git {
            let attrs: [NSAttributedString.Key: Any] = [.font: Self.letterFont, .foregroundColor: git.color.withAlphaComponent(0.9)]
            let size = (git.letter as NSString).size(withAttributes: attrs)
            (git.letter as NSString).draw(at: NSPoint(x: x - size.width, y: bounds.midY - size.height / 2), withAttributes: attrs)
            x -= size.width + 6
        }
        if terminalMark != .none {
            let color = terminalMark == .here ? th.accent : th.accent.withAlphaComponent(0.55)
            let config = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold).applying(.init(paletteColors: [color]))
            if let img = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
                img.draw(in: NSRect(x: x - img.size.width, y: bounds.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
                x -= img.size.width + 5
            }
        }
        if fileMark == .inside {
            th.accent.withAlphaComponent(0.7).setFill()
            NSBezierPath(ovalIn: NSRect(x: x - 6, y: bounds.midY - 3, width: 6, height: 6)).fill()
            x -= 11
        }
        repoRect = .zero
        if let repo, let parts = repo.parts(th, fitting: x - 2 - (nameEnd + 8)) {
            let w = RepoBadge.width(parts)
            let box = NSRect(x: x - w - 2, y: bounds.midY - 8, width: w, height: 16)
            th.foreground.withAlphaComponent(th.isDark ? 0.08 : 0.07).setFill()
            NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
            var tx = box.minX + 5
            for (s, font, color) in parts {
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
                let size = (s as NSString).size(withAttributes: attrs)
                (s as NSString).draw(at: NSPoint(x: tx, y: bounds.midY - size.height / 2), withAttributes: attrs)
                tx += ceil(size.width) + 4
            }
            repoRect = box
        }
    }

    /// Where the row's name ends.
    private var nameEnd: CGFloat {
        guard numberOfColumns > 0, let tf = (view(atColumn: 0) as? NSTableCellView)?.textField else { return 0 }
        let f = convert(tf.bounds, from: tf)
        return f.minX + min(f.width, ceil(tf.attributedStringValue.size().width))
    }

    override func drawSelection(in dirtyRect: NSRect) {
        let th = Config.shared.theme
        let color = isEmphasized ? th.accent.withAlphaComponent(0.28) : th.foreground.withAlphaComponent(0.1)
        color.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 5, yRadius: 5).fill()
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

/// Borderless icon button for the sidebar header: highlights on hover and while pressed.
final class SidebarHeaderButton: NSButton {
    var tint: NSColor = .labelColor { didSet { applyTint() } }
    /// Drawn tinted at full strength (e.g. the pin while a folder is pinned).
    var isActive = false { didSet { applyTint() } }
    private var hovering = false { didSet { applyTint(); needsDisplay = true } }

    private func applyTint() {
        contentTintColor = hovering || isActive ? tint : tint.withAlphaComponent(0.6)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    /// Lit only while the pointer is over it, whatever events it got: a missed mouse-exit would leave it lit until next
    /// hovered. The header calls this as the pointer moves over it or leaves.
    func syncHover(_ e: NSEvent) {
        let over = !isHidden && window != nil && bounds.contains(convert(e.locationInWindow, from: nil))
        if over != hovering { hovering = over }
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        // A popped-up menu swallows the mouse-exit; re-check where the pointer ended up.
        if let w = window { hovering = bounds.contains(convert(w.mouseLocationOutsideOfEventStream, from: nil)) }
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovering || isHighlighted {
            Config.shared.theme.foreground.withAlphaComponent(isHighlighted ? 0.2 : 0.1).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }
}

/// A label that lets clicks through to its superview (the sidebar handles double-click-to-rename).
final class PassThroughLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}


/// The sidebar's switch between its files, its agents and its repository, on the title row (see SlidingSwitch): a
/// segmented box with 7 pt corners, as in the mockups.
final class SidebarModeSwitch: SlidingSwitch {
    static let width: CGFloat = 150
    private static let modes: [FileSidebarView.Mode] = [.files, .agents]
    var mode: FileSidebarView.Mode {
        get { Self.modes[min(selected, Self.modes.count - 1)] }
        set { selected = Self.modes.firstIndex(of: newValue) ?? 0 }
    }
    var onPick: ((FileSidebarView.Mode) -> Void)?
    /// The third segment, for an extension page's own side of the sidebar (nil: just Files | Agents).
    var extensionName: String? {
        didSet {
            guard extensionName != oldValue else { return }
            if extensionName == nil, selected >= Self.modes.count { selected = 0 }
            titles = ["Files", "Agents"] + [extensionName].compactMap { $0 }
        }
    }
    var onPickExtension: (() -> Void)?
    /// The extension's segment picked.
    func showExtension() { if extensionName != nil { selected = Self.modes.count } }
    /// A dot in the accent after "Agents": a tab in this window asks the user to look (highlight_tab).
    var agentsDot = false { didSet { if agentsDot != oldValue { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard agentsDot, titles.count > 1 else { return }
        let cell = bounds.width / CGFloat(titles.count)
        let x = cell * 1.5 + PageCanvas.textWidth(titles[1], font) / 2 + 4
        Config.shared.theme.accent.setFill()
        NSBezierPath(ovalIn: NSRect(x: x, y: bounds.midY - 3.5, width: 6, height: 6)).fill()
    }

    init() {
        super.init(titles: ["Files", "Agents"], font: .systemFont(ofSize: 11.5, weight: .medium), backed: false)
        cornerRadius = 7
        onPickIndex = { [weak self] i in
            guard let self else { return }
            if i >= Self.modes.count { self.onPickExtension?() } else { self.onPick?(Self.modes[i]) }
        }
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// Two words side by side, the one picked on a thumb that slides over to the other when it's picked, and can be
/// dragged across (let go, it settles on the nearer). The sidebar's Files | Agents and the chat's Chat | Terminal: the
/// same shape, its corners the panes' cards' and the thumb's just inside them.
class SlidingSwitch: NSView {
    var titles: [String] { didSet { needsDisplay = true } }
    let font: NSFont
    /// Drawn over something busy (the terminal): the theme's background under its tint.
    let backed: Bool
    var onPickIndex: ((Int) -> Void)?
    var selected = 0 { didSet { if selected != oldValue { slide() } } }
    /// Its corners (the thumb's are 2 pt inside them); the panes' cards' unless set.
    var cornerRadius: CGFloat?
    /// Where the thumb is: 0 over the first word, 1 over the second.
    private var thumb: CGFloat = 0
    /// Dev aid (print-ext-sidebar): where the thumb is.
    var devThumb: CGFloat { thumb }
    private var drag: (startX: CGFloat, thumbAt: CGFloat, moved: Bool)?
    private var timer: Timer?
    private var from: CGFloat = 0, started: CFTimeInterval = 0

    init(titles: [String], font: NSFont, backed: Bool) {
        self.titles = titles
        self.font = font
        self.backed = backed
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    private var cellWidth: CGFloat { bounds.width / CGFloat(max(1, titles.count)) }

    /// To the word picked: gliding, once it's on screen.
    private func slide() {
        let target = CGFloat(selected)
        guard window != nil, drag == nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, thumb != target else {
            timer?.invalidate()
            timer = nil
            if drag == nil { thumb = target }
            needsDisplay = true
            return
        }
        from = thumb
        started = CACurrentMediaTime()
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] t in
            guard let self else { return t.invalidate() }
            let p = min(1, (CACurrentMediaTime() - self.started) / 0.24)
            let eased = 1 - pow(1 - p, 3)
            self.thumb = self.from + (CGFloat(self.selected) - self.from) * CGFloat(eased)
            self.needsDisplay = true
            if p >= 1 {
                t.invalidate()
                self.timer = nil
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    override func draw(_ dirtyRect: NSRect) {
        let th = Config.shared.theme
        let r = cornerRadius ?? Cards.radius
        let bg = NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r)
        if backed {
            th.background.withAlphaComponent(0.85).setFill()
            bg.fill()
        }
        th.foreground.withAlphaComponent(backed ? 0.08 : 0.06).setFill()
        bg.fill()
        let w = cellWidth
        let pill = NSRect(x: thumb * w, y: 0, width: w, height: bounds.height).insetBy(dx: 2, dy: 2)
        th.foreground.withAlphaComponent(th.isDark ? 0.17 : 0.12).setFill()
        NSBezierPath(roundedRect: pill, xRadius: r - 2, yRadius: r - 2).fill()
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        let h = font.ascender - font.descender
        for (i, title) in titles.enumerated() {
            // Lit as the thumb comes under it.
            let lit = max(0, 1 - abs(thumb - CGFloat(i)))
            let color = th.dimText.blended(withFraction: lit, of: th.foreground) ?? th.foreground
            (title as NSString).draw(in: NSRect(x: CGFloat(i) * w, y: bounds.midY - h / 2 - 1, width: w, height: h + 2),
                                     withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: p])
        }
    }

    override func mouseDown(with e: NSEvent) {
        timer?.invalidate()
        timer = nil
        drag = (convert(e.locationInWindow, from: nil).x, thumb, false)
    }

    override func mouseDragged(with e: NSEvent) {
        guard var d = drag else { return }
        let x = convert(e.locationInWindow, from: nil).x
        if abs(x - d.startX) > 3 { d.moved = true }
        drag = d
        guard d.moved else { return }
        thumb = min(max(d.thumbAt + (x - d.startX) / cellWidth, 0), CGFloat(titles.count - 1))
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        guard let d = drag else { return }
        drag = nil
        let x = convert(e.locationInWindow, from: nil).x
        let i = d.moved ? Int(thumb.rounded()) : min(titles.count - 1, max(0, Int(x / cellWidth)))
        if i != selected { onPickIndex?(i) }
        // Back to (or on to) what's picked, from wherever it was let go.
        slide()
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}


/// The tab's group, as the tab bar draws it: a rounded chip in the group's color with its name (the project's, for a
/// project), or a dot for a group with no name.
final class SidebarGroupChip: NSView {
    weak var group: TabGroup? { didSet { needsDisplay = true } }
    private static let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    var label: String { group.map { $0.project?.name ?? $0.name } ?? "" }
    var fittingWidth: CGFloat { label.isEmpty ? 20 : ceil((label as NSString).size(withAttributes: [.font: Self.font]).width) + 16 }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let g = group else { return }
        let color = g.color.color
        if label.isEmpty {
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.midX - 6, y: bounds.midY - 6, width: 12, height: 12)).fill()
            return
        }
        color.withAlphaComponent(0.88).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        para.alignment = .center
        let ink: NSColor = color.luminance > 0.6 ? NSColor(white: 0.1, alpha: 1) : .white
        (label as NSString).draw(in: NSRect(x: 6, y: bounds.midY - 7.5, width: bounds.width - 12, height: 15),
                                 withAttributes: [.font: Self.font, .foregroundColor: ink, .paragraphStyle: para])
    }
}
