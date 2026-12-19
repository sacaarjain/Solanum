import AppKit

/// One column of tabs. A window has one, or two side by side (⌘D, like VS Code's editor groups): each with
/// its own tabs, active tab, groups, tab strip in the title bar, and the area showing its active tab. All tab
/// and group operations live here; the window controller lays the columns out and tracks which is focused.
final class TabColumn: NSObject, TabOwner {
    private(set) var tabs: [TabSession] = []
    private(set) var activeIndex = 0
    let tabBar = TabBarView()
    /// Shows the active tab.
    let content = NSView()
    weak var owner: TerminalWindowController?

    var activeTab: TabSession? { tabs.indices.contains(activeIndex) ? tabs[activeIndex] : nil }
    var isFocused: Bool { owner?.focused === self }
    /// The first column's strip starts after the window's traffic lights.
    var isLeading: Bool { owner?.columns.first === self }
    var trafficLightInset: CGFloat { isLeading ? owner?.trafficLightInset ?? 12 : 10 }
    var window: NSWindow? { owner?.window }

    init(owner: TerminalWindowController) {
        self.owner = owner
        super.init()
        tabBar.controller = self
    }

    // MARK: Tabs

    /// Opens a tab at the end of the strip, outside any group, as Edge does (⌘T and the + button).
    @discardableResult
    func addTab(cwd: String?) -> TabSession {
        insertTab(cwd: cwd, at: tabs.count, group: nil)
    }

    /// The focused terminal's folder, when it's on this Mac (a new shell can't start in an ssh host's folder).
    var currentLocalFolder: String? {
        guard let pane = activeTab?.focusedPane, pane.remote == nil else { return nil }
        return pane.currentDirectory
    }

    /// ⌘T and the + button: a tab in the current terminal's folder, or at home (Settings › Preferences).
    @discardableResult
    func newTab() -> TabSession {
        addTab(cwd: Config.shared.newTabFolder == "home" ? nil : currentLocalFolder)
    }

    /// ⌃⌘T: a new tab where the focused terminal is. On an ssh session that's the same host and folder (and the same
    /// user, after `sudo -i -u`), logged in again over the shared connection, as ⌘D does; on this Mac, its folder.
    @discardableResult
    func newTabOnSameHost() -> TabSession {
        let pane = activeTab?.focusedPane
        guard let login = pane?.sameHostCommand else { return addTab(cwd: currentLocalFolder) }
        let tab = addTab(cwd: nil)
        tab.focusedPane.pendingCommand = login.command
        if login.switchesUser { tab.focusedPane.expectUserSwitch() }
        return tab
    }

    /// `openFolders`: the sidebar folders it starts with open (none: everything closed).
    /// `select`: false leaves the tab showing as it was (a project's worker, starting beside it).
    @discardableResult
    func insertTab(cwd: String?, at index: Int, group: TabGroup?, openFolders: [String: Set<String>] = [:], select: Bool = true) -> TabSession {
        let tab = TabSession(cwd: cwd)
        tab.owner = self
        tab.group = group
        tab.openFolders = openFolders
        tabs.insert(tab, at: index)
        if select {
            self.select(index: index)
        } else {
            if index <= activeIndex { activeIndex += 1 }
            refreshTabBar()
        }
        return tab
    }

    /// Starts a tab that isn't showing: its terminals are laid out at the size they'd have, which starts their shells.
    func startInBackground(_ tab: TabSession, tries: Int = 20) {
        guard tab !== activeTab, tab.focusedPane.hasStarted == false else { return }
        // Before the window has its size (just restored, or full screen still coming in) there's no room to start a
        // shell in: try again shortly, rather than leave it waiting until the tab's shown.
        guard content.bounds.width > 50, content.bounds.height > 30 else {
            if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak tab] in
                if let self, let tab, tab.owner === self { self.startInBackground(tab, tries: tries - 1) }
            } }
            return
        }
        tab.view.frame = content.bounds
        tab.view.needsLayout = true
        tab.view.layoutSubtreeIfNeeded()
    }

    func select(index: Int) {
        guard tabs.indices.contains(index) else { return }
        // A project's group stays collapsed: the tab gone into shows beside its Lead (see hiddenInGroup).
        if let g = tabs[index].group, g.project == nil { g.collapsed = false }
        content.subviews.forEach { $0.removeFromSuperview() }
        activeIndex = index
        let tab = tabs[index]
        tab.rang = false
        tab.attention = nil
        tab.view.frame = content.bounds
        tab.view.autoresizingMask = [.width, .height]
        content.addSubview(tab.view)
        tab.view.needsLayout = true
        tab.focus()
        DispatchQueue.main.async { tab.focus() }
        updateTitle()
        tabBar.needsLayout = true
        tabBar.needsDisplay = true
        // The agents pill goes on the terminal now showing.
        AgentsRunning.shared.setNeedsRefresh()
        // A project's Lead's pill follows its workers' work (ProjectReview.swift).
        ProjectReview.watch()
    }

    func closeTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        closeTabs([tabs[index]])
    }

    /// Closes tabs, asking first if any of them still has a running process.
    func closeTabs(_ list: [TabSession]) {
        guard !list.isEmpty else { return }
        let close = { [weak self] in
            for t in list { t.terminateAll(); self?.tabDidClose(t) }
        }
        let unsaved = list.contains { $0.hasUnsavedFile }
        guard unsaved || list.contains(where: { $0.hasRunningJobs }) && Config.shared.confirmQuit, let w = owner?.window else { return close() }
        let alert = NSAlert()
        alert.messageText = list.count == 1 ? "Close this tab?" : "Close \(list.count) tabs?"
        alert.informativeText = unsaved ? "A file open in the editor has unsaved changes, which will be lost."
                              : list.count == 1 ? "A process is still running in this tab and will be terminated."
                                                : "Processes are still running in these tabs and will be terminated."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: w) { resp in
            if resp == .alertFirstButtonReturn { close() }
        }
    }

    func moveTab(from: Int, to: Int) {
        guard from != to, tabs.indices.contains(from), tabs.indices.contains(to) else { return }
        let t = tabs.remove(at: from)
        tabs.insert(t, at: to)
        if activeIndex == from { activeIndex = to }
        else if from < activeIndex && to >= activeIndex { activeIndex -= 1 }
        else if from > activeIndex && to <= activeIndex { activeIndex += 1 }
        // Dropped between two tabs of a group: join it. Dragged clear of its own group: leave it.
        let left = to > 0 ? tabs[to - 1].group : nil
        let right = to + 1 < tabs.count ? tabs[to + 1].group : nil
        if let l = left, l === right { t.group = l }
        else if let g = t.group, g !== left, g !== right { t.group = nil }
        refreshTabBar()
    }

    // MARK: Names & groups

    func renameTab(_ tab: TabSession, to name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        tab.customTitle = n.isEmpty ? nil : n
        tabDidUpdate(tab)
    }

    /// Groups in tab-bar order.
    var groups: [TabGroup] {
        var out: [TabGroup] = []
        for t in tabs { if let g = t.group, !out.contains(where: { $0 === g }) { out.append(g) } }
        return out
    }

    func tabs(in g: TabGroup) -> [TabSession] { tabs.filter { $0.group === g } }

    /// Moves a whole group, in one piece, in front of the tab at `index` (tabs.count = the end).
    func moveGroup(_ g: TabGroup, before index: Int) {
        let members = tabs(in: g)
        guard !members.isEmpty else { return }
        let anchor = index < tabs.count ? tabs[index] : nil
        guard anchor?.group !== g else { return }
        let active = activeTab
        var rest = tabs.filter { $0.group !== g }
        rest.insert(contentsOf: members, at: anchor.flatMap { rest.firstIndex(of: $0) } ?? rest.count)
        tabs = rest
        activeIndex = active.flatMap { tabs.firstIndex(of: $0) } ?? 0
        refreshTabBar()
    }

    /// Gathers several tabs (in their tab-bar order) into a new group where the first of them is, then opens
    /// its name for editing. Tabs are pulled out of any group they were in; no other group is split.
    func addToNewGroup(_ list: [TabSession]) {
        let picked = tabs.filter { list.contains($0) }
        guard let first = picked.first, let firstIndex = tabs.firstIndex(of: first) else { return }
        let active = activeTab
        var rest = tabs.filter { !picked.contains($0) }
        var at = tabs[..<firstIndex].filter { !picked.contains($0) }.count
        // Landing inside another group would split it; go after that group instead.
        while at > 0, at < rest.count, let g = rest[at].group, rest[at - 1].group === g { at += 1 }
        rest.insert(contentsOf: picked, at: at)
        tabs = rest
        let g = makeGroup()
        picked.forEach { $0.group = g }
        activeIndex = active.flatMap { tabs.firstIndex(of: $0) } ?? 0
        refreshTabBar()
        tabBar.beginEditing(group: g)
    }

    func addTabs(_ list: [TabSession], to g: TabGroup) {
        tabs.filter { list.contains($0) }.forEach { addTab($0, to: g) }
    }

    /// Moves `tab` to `index` (in the array without it), keeping the active tab selected.
    private func reposition(_ tab: TabSession, to index: (([TabSession]) -> Int)) {
        guard let from = tabs.firstIndex(of: tab) else { return }
        let active = activeTab
        tabs.remove(at: from)
        tabs.insert(tab, at: min(index(tabs), tabs.count))
        activeIndex = active.flatMap { tabs.firstIndex(of: $0) } ?? 0
    }

    /// Starts a new group with this tab (in an unused color) and opens its name for editing.
    func addToNewGroup(_ tab: TabSession) {
        if tab.group != nil { removeFromGroup(tab) }
        let g = makeGroup()
        tab.group = g
        refreshTabBar()
        tabBar.beginEditing(group: g)
    }

    func makeGroup() -> TabGroup {
        let used = Set(groups.map(\.color))
        return TabGroup(color: TabGroupColor.allCases.first { !used.contains($0) } ?? .grey)
    }

    /// Dropping a tab onto another puts it right after the target in the target's group, or starts a new
    /// group holding both and opens its name for editing.
    func groupTab(_ tab: TabSession, with target: TabSession) {
        guard tab !== target, tab.group == nil || tab.group !== target.group else { return }
        let g = target.group ?? makeGroup()
        let isNew = target.group == nil
        reposition(tab) { rest in (rest.firstIndex(of: target) ?? rest.count - 1) + 1 }
        tab.group = g
        target.group = g
        refreshTabBar()
        if isNew { tabBar.beginEditing(group: g) }
    }

    func addTab(_ tab: TabSession, to g: TabGroup) {
        guard tab.group !== g else { return }
        reposition(tab) { rest in (rest.lastIndex { $0.group === g } ?? rest.count - 1) + 1 }
        tab.group = g
        if tab === activeTab { g.collapsed = false }
        refreshTabBar()
    }

    /// Takes a tab out of its group, placing it just after the group.
    func removeFromGroup(_ tab: TabSession) {
        guard let g = tab.group else { return }
        let from = tabs.firstIndex(of: tab) ?? 0
        reposition(tab) { rest in rest.lastIndex { $0.group === g }.map { $0 + 1 } ?? from }
        tab.group = nil
        refreshTabBar()
    }

    func ungroup(_ g: TabGroup) {
        tabs(in: g).forEach { $0.group = nil }
        refreshTabBar()
    }

    func newTab(in g: TabGroup, cwd: String? = nil, openFolders: [String: Set<String>] = [:]) {
        let end = (tabs.lastIndex { $0.group === g } ?? tabs.count - 1) + 1
        insertTab(cwd: cwd, at: end, group: g, openFolders: openFolders)
    }

    /// Collapsing hides a group's tabs; if the active tab is among them, the nearest visible tab takes over.
    func setCollapsed(_ g: TabGroup, _ collapsed: Bool) {
        g.collapsed = collapsed
        if collapsed, let active = activeTab, active.group === g, active.hiddenInGroup {
            let order = tabs.indices.sorted { abs($0 - activeIndex) < abs($1 - activeIndex) }
            if let i = order.first(where: { !tabs[$0].hiddenInGroup }) {
                select(index: i)
            } else {
                insertTab(cwd: nil, at: tabs.count, group: nil)
            }
        }
        refreshTabBar()
    }

    func refreshTabBar() {
        updateTitle()
        tabBar.needsLayout = true
        tabBar.needsDisplay = true
    }

    func tabDidUpdate(_ tab: TabSession) {
        if tab === activeTab { updateTitle() }
        tabBar.needsDisplay = true
    }

    func isActiveTab(_ tab: TabSession) -> Bool { tab === activeTab && (owner?.window?.isKeyWindow ?? false) }

    func tabDidFocus(_ tab: TabSession) { owner?.columnDidFocus(self) }

    func tabWantsClose(_ tab: TabSession) { closeTabs([tab]) }

    /// A file tab (just the file, no terminal) right after the active tab, or at `index`.
    func addFileTab(_ ed: FileEditorView, at index: Int? = nil) {
        let tab = TabSession(cwd: ed.fs.isRemote ? nil : FilePaths.parent(ed.path))
        tab.fileOrigin = (ed.fs, FilePaths.parent(ed.path))
        tab.owner = self
        // Opened from a tab (a link in it, its sidebar, one of its files moved out), it goes right after that tab and
        // joins its group, as Edge does: put there outside the group, it split the group in two. (Given a place, the
        // caller sees to the group.)
        if index == nil { tab.group = activeTab?.group }
        tabs.insert(tab, at: min(index ?? activeIndex + 1, tabs.count))
        tab.showFileOnly(ed)
        select(index: tabs.firstIndex(of: tab) ?? tabs.count - 1)
    }

    /// Goes to the tab in this window that has the file open, or opens it in a new file tab.
    @discardableResult
    func showInOwnTab(_ fs: FileSystem, _ path: String) -> FileEditorView {
        for c in owner?.columns ?? [self] {
            for (t, tab) in c.tabs.enumerated() {
                guard let i = tab.editors.firstIndex(where: { $0.fs === fs && $0.path == path && $0.mode == .file }) else { continue }
                c.select(index: t)
                tab.activateEditor(i)
                owner?.columnDidFocus(c)
                return tab.editors[i]
            }
        }
        let ed = FileEditorView(fs: fs, path: path, mode: .file)
        addFileTab(ed)
        return ed
    }

    func tabDidClose(_ tab: TabSession) {
        guard let idx = tabs.firstIndex(of: tab) else { return }
        Projects.workerClosed(tab, in: self)
        owner?.rememberClosed(tab, from: self, at: idx)
        tabs.remove(at: idx)
        if tabs.isEmpty {
            owner?.columnDidEmpty(self)
            return
        }
        let next = idx < activeIndex ? activeIndex - 1 : min(activeIndex, tabs.count - 1)
        activeIndex = -1
        select(index: next)
    }

    /// The window shows the focused column's tab in its title, status bar and sidebars.
    private func updateTitle() { owner?.columnDidChange(self) }

    // MARK: Moving tabs between columns

    /// Takes a tab out of this column without closing it (it's moving to the other column).
    func detach(_ tab: TabSession) {
        guard let idx = tabs.firstIndex(of: tab) else { return }
        tab.view.removeFromSuperview()
        tabs.remove(at: idx)
        tabBar.clearTabSelection()
        if tabs.isEmpty { return owner?.columnDidEmpty(self) ?? () }
        let next = idx < activeIndex ? activeIndex - 1 : min(activeIndex, tabs.count - 1)
        activeIndex = -1
        select(index: next)
    }

    /// Takes in a tab from the other column and shows it: at the end of the strip (outside any group), or at `index`,
    /// where it joins a group whose tabs are either side of it, as a tab moved there in its own strip would.
    func adopt(_ tab: TabSession, keepGroup: Bool = false, at index: Int? = nil) {
        tab.owner = self
        if !keepGroup { tab.group = nil }
        let at = min(max(index ?? tabs.count, 0), tabs.count)
        tabs.insert(tab, at: at)
        if !keepGroup, index != nil {
            let left = at > 0 ? tabs[at - 1].group : nil
            let right = at + 1 < tabs.count ? tabs[at + 1].group : nil
            if let l = left, l === right { tab.group = l }
        }
        if activeIndex >= at { activeIndex += 1 }
        select(index: at)
    }

    /// Rebuilds this column's tabs and groups from a saved session. Returns false if nothing usable was saved.
    func restore(tabs saved: [TabState], groups savedGroups: [GroupState], active: Int) -> Bool {
        let groups = savedGroups.map { gs -> TabGroup in
            let g = TabGroup(color: TabGroupColor(rawValue: gs.color) ?? .grey)
            g.name = gs.name
            g.collapsed = gs.collapsed
            return g
        }
        tabs = saved.map { makeTab($0, group: $0.group.flatMap { groups.indices.contains($0) ? groups[$0] : nil }) }
        guard !tabs.isEmpty else { return false }
        // Projects come back: each worker tab knows who it is, and each project's group its Lead.
        for (t, ts) in zip(tabs, saved) {
            guard let w = ts.worker else { continue }
            let wt = w.branch.flatMap { b in w.folder.flatMap { f in w.base.map { ProjectTools.Worktree(branch: b, folder: f, base: $0) } } }
            let info = WorkerInfo(name: w.name, task: w.task, worktree: wt)
            info.claims = w.claims ?? []
            info.session = w.session
            info.index = w.index ?? 0
            info.joined = w.joined ?? false
            info.reports = w.quiet != true
            info.keepsFolder = w.keepsFolder ?? false
            t.worker = info
        }
        var anyProject = false
        for (g, gs) in zip(groups, savedGroups) {
            guard let ps = gs.project, tabs.indices.contains(ps.leadTab) else { continue }
            let lead = tabs[ps.leadTab]
            let pane = lead.panes.indices.contains(ps.leadPane) ? lead.panes[ps.leadPane] : lead.focusedPane
            let p = ProjectInfo(lead: lead, leadPane: pane.paneID, name: ps.name, folder: ps.folder, ownsGroup: ps.ownsGroup)
            p.handoff = ps.handoff ?? ""
            p.leadSession = ps.leadSession
            p.letGo = ps.letGo ?? [:]
            p.setup = ps.setup ?? ""
            p.env = ps.env ?? [:]
            p.restoreColors(ps.colors, workers: tabs.filter { $0.group === g }.compactMap { $0.worker?.name })
            // The Lead's Claude Code, continued after a restart: with the hook telling it what's open in "Needs you",
            // as when Solanum started it (Projects.questionsHookSettings).
            if let c = pane.pendingCommand, !c.contains(" --settings "), saved.indices.contains(ps.leadTab),
               let leaf = Self.leaves(saved[ps.leadTab].layout).dropFirst(ps.leadPane).first,
               (leaf.agent.flatMap(AgentKind.named) ?? (leaf.claude == true ? .claude : nil)) == .claude,
               let hook = Projects.questionsHookSettings() {
                pane.pendingCommand = c + hook
            }
            g.project = p
            anyProject = true
        }
        if anyProject {
            Projects.startLive()
            NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil)
        }
        select(index: min(max(active, 0), tabs.count - 1))
        // Tabs agents opened run their commands (a dev server, a watcher) without waiting to be shown.
        // (Once the window's laid out: a tab's size comes from the column's.)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            for t in self.tabs where t.opener != nil && t.focusedPane.pendingCommand != nil { self.startInBackground(t) }
        }
        if tabs.contains(where: { $0.opener != nil }) { NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil) }
        return true
    }

    /// A saved layout's panes, in the order the tab's `panes` are rebuilt in.
    private static func leaves(_ n: PaneNode) -> [PaneState] {
        switch n {
        case .pane(let p): return [p]
        case .split(_, _, let children): return children.flatMap(leaves)
        }
    }

    /// A tab rebuilt from saved state: fresh shells in the saved folders with the old output above, its name,
    /// group, and open files (local ones); a file tab comes back as one.
    private func makeTab(_ ts: TabState, group: TabGroup?) -> TabSession {
        let t = TabSession(restoring: ts)
        t.owner = self
        t.customTitle = ts.title
        t.group = group
        // Opened by an agent: still under it, running again what it ran.
        if let o = ts.opener {
            t.opener = TabOpener(pane: o.pane, id: o.id, opened: Date(timeIntervalSince1970: o.opened))
            if let c = o.command, t.focusedPane.pendingCommand == nil { t.focusedPane.pendingCommand = c; t.focusedPane.sentCommand = (c, Date()) }
        }
        // Local files that are still there; files on an ssh host, waiting for a connection to it (one per host and
        // way of reaching it, shared by the tab's files).
        var waiting: [String: RemoteSession] = [:]
        // Extension pages (and the marketplace), where they were among the files.
        let files: [(fs: FileSystem, path: String, mode: EditorMode)] = (ts.files ?? []).enumerated().compactMap { i, path in
            if let name = ts.pages.flatMap({ $0.indices.contains(i) ? $0[i] : nil }) {
                return TabState.pageMode(name).map { (LocalFileSystem.shared, NSHomeDirectory(), $0) }
            }
            let host = ts.fileHosts.flatMap { $0.indices.contains(i) ? $0[i] : nil }
            let ssh = ts.fileSSH.flatMap { $0.indices.contains(i) ? $0[i] : nil }
            guard let host, let ssh else { return FileManager.default.fileExists(atPath: path) ? (LocalFileSystem.shared, path, .file) : nil }
            let key = host + "\n" + ssh
            let session = waiting[key] ?? RemoteSession(awaiting: host, sshArgs: ssh)
            waiting[key] = session
            return (session, path, .file)
        }
        // The pinned folder: on this Mac, or on an ssh host, waiting (with the tab's files there) for a connection to
        // it; once the tab's logged in there, the pin moves to that session (see `repinAfterReconnect`).
        t.sidebarMode = ts.sidebar.flatMap(FileSidebarView.Mode.init(rawValue:))
        if let pin = ts.pinnedFolder {
            if let host = ts.pinnedHost {
                let key = host + "\n" + (ts.pinnedSSH ?? "")
                let session = waiting[key] ?? RemoteSession(awaiting: host, sshArgs: ts.pinnedSSH ?? "")
                waiting[key] = session
                t.pinnedFolder = (session, pin)
            } else {
                t.pinnedFolder = (LocalFileSystem.shared, pin)
            }
        }
        // Its Web Pages on the page it showed (made as its files open).
        WebPagesView.restoring = ts.web
        defer { WebPagesView.restoring = nil }
        if ts.terminalHidden == true, let first = files.first {
            t.fileOrigin = (first.fs, first.mode == .file ? FilePaths.parent(first.path) : first.path)
            t.showFileOnly(FileEditorView(fs: first.fs, path: first.path, mode: first.mode))
            files.dropFirst().forEach { t.openFile($0.fs, $0.path, mode: $0.mode, focus: false) }
        } else {
            files.forEach { t.openFile($0.fs, $0.path, mode: $0.mode, focus: false) }
        }
        if let a = ts.activeFile { t.activateEditor(a, focus: false) }
        return t
    }

    /// ⇧⌘T: brings a closed tab back where it was (in its group, if that's still around).
    func reopen(_ state: TabState, at index: Int, group: TabGroup?) {
        let g = group.flatMap { g in tabs.contains { $0.group === g } ? g : nil }
        let t = makeTab(state, group: g)
        var i = min(index, tabs.count)
        if let g, let first = tabs.firstIndex(where: { $0.group === g }), let last = tabs.lastIndex(where: { $0.group === g }) {
            i = min(max(i, first), last + 1)
        } else {
            // Not into the middle of some other group.
            while i > 0, i < tabs.count, let og = tabs[i].group, tabs[i - 1].group === og { i += 1 }
        }
        tabs.insert(t, at: i)
        select(index: i)
    }

    // MARK: Actions (the window's menu commands land here for the focused column)

    /// ⌥⌘T: a new tab at the end of the current tab's group; with no group, the current tab and a new one right
    /// after it become a new group, whose name field opens. The new tab starts where the current one is: the
    /// terminal's folder (on this Mac) and the same sidebar folders open.
    func newTabInGroup() {
        guard let current = activeTab, let i = tabs.firstIndex(of: current) else { addTab(cwd: nil); return }
        let cwd = currentLocalFolder
        if let g = current.group { return newTab(in: g, cwd: cwd, openFolders: current.openFolders) }
        let g = makeGroup()
        current.group = g
        insertTab(cwd: cwd, at: i + 1, group: g, openFolders: current.openFolders)
        // After the new tab's own (async) focus, or that would take the keyboard from the name field.
        DispatchQueue.main.async { [weak self] in self?.tabBar.beginEditing(group: g) }
    }

    /// Next/previous tab, skipping tabs hidden in collapsed groups.
    func stepTab(_ d: Int) {
        guard tabs.count > 1 else { return }
        var i = activeIndex
        for _ in 1..<tabs.count {
            i = (i + d + tabs.count) % tabs.count
            if !tabs[i].hiddenInGroup { return select(index: i) }
        }
    }

    var hasRunningJobs: Bool { tabs.contains { $0.hasRunningJobs } }
}
