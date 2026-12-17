import Foundation
import WinSDK

/// The window test's "files:" steps (WindowSelfTest runs them after the dialogs'): whose files the Files side shows, in a
/// project whose Lead has one worker in a worktree and two in its own folder, with a worktree no one's in. The tabs and their
/// list; a pick going to the same folder there with the folder path and the branch, until another tab is shown; not a pin,
/// nor saved, and pinning by hand from it; the chat's filter taking them along, and back; a folder gone; whose copy an open
/// file is. Then an agent's page's bar (only its own pages, a site of the user's opening beside it), the frosted cards, and
/// Clean up's Ask Claude. Each takes snapshots (files-*.png).
func filesTabsWindowTest(window: TerminalWindow, pane main: TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("files: " + name, action, done)) }
    func snapshot(_ name: String) -> Bool {
        window.redrawNowForTest()
        return snapshots.map { window.saveSnapshot(to: $0 + "\\files-" + name + ".png") } ?? true
    }
    func index(_ p: TerminalPane?) -> Int? { p.flatMap { p in window.panes.firstIndex { $0 === p } } }
    func select(_ p: TerminalPane?) { if let i = index(p) { window.selectTab(i) } }
    func key(_ k: Int32, ctrl: Bool = false, shift: Bool = false) { _ = window.keyDown(k, shift: shift, ctrl: ctrl, alt: false) }
    /// What's checked, printed when it changes.
    var said = ""
    func tell(_ s: String) -> Bool {
        if s != said { said = s; print("    " + s) }
        return true
    }
    func same(_ a: String?, _ b: String) -> Bool { a.map { FilePlaces.key(ProjectPlaces.long($0)) } == FilePlaces.key(b) }
    let scratch = WindowsPath.join(ProjectPlaces.long(NSTemporaryDirectory()), "solanum-files-\(GetCurrentProcessId())")
    let repo = WindowsPath.join(scratch, "shop"), fix = WindowsPath.join(repo, ".claude\\worktrees\\fix"), old = WindowsPath.join(scratch, "shop-old")
    var made = false, wasShown = false, before = 0
    var lead: TerminalPane?, tabs: [TerminalPane] = [], project: ProjectInfo?
    var files: FilesTabs { window.leftFiles }
    func state() -> String {
        window.redrawNowForTest()
        return "places \(files.places.map { "\($0.name)@\($0.branch ?? "-")+\($0.shares.count)\($0.spare ? " spare" : "")" }) of \(files.current ?? -1) inside '\(files.inside)' root \(window.leftRootForTesting ?? "-") "
            + "picked \(window.leftPicked ?? "-") pinned \(window.leftPinned ?? "-") path \(window.statusFolderForTest ?? "-") branch \(window.statusBranchForTest ?? "-")"
    }
    /// The left sidebar, the folder path and the branch are all there.
    func shows(_ folder: String, branch: String) -> Bool {
        _ = tell(state())
        return same(window.leftRootForTesting, folder) && same(window.statusFolderForTest, folder) && window.statusBranchForTest == branch
    }
    func pick(_ name: String) {
        window.redrawNowForTest()
        if let i = files.places.firstIndex(where: { $0.name == name }), let r = files.testRect("place.\(i)") { window.click(r) }
    }

    step("a repository with a worker's worktree, and one no one's in", {
        before = window.panes.count
        wasShown = window.leftSidebarVisible
        try? FileManager.default.createDirectory(atPath: WindowsPath.join(repo, "Sources\\Core"), withIntermediateDirectories: true)
        startThread {
            let set = Projects.sh("git init -q -b main && git config user.email files@example.com && git config user.name Files && printf '.claude/\\n' > .gitignore"
                                  + " && printf 'one\\n' > notes.txt && printf 'two\\n' > Sources/Core/deep.txt && printf 'three\\n' > Sources/top.txt && git add . && git commit -qm base"
                                  + " && git worktree add -q -b solanum/fix .claude/worktrees/fix && git worktree add -q -b old-one ../shop-old"
                                  + " && printf 'changed\\n' > .claude/worktrees/fix/notes.txt", in: repo)
            TerminalWindow.onAnyWindowThread {
                made = set.ok
                if !made { print("    git: \(set.err)") }
            }
        }
    }, done: { made })
    step("(the Lead's tab and its workers')", {
        window.showLeftSidebarForTest(true)
        window.setSidebarMode(.files)
        for cwd in [repo, fix, repo, repo] { if let t = window.openProjectTab(cwd: cwd, at: nil, column: 0, group: nil, select: false) { tabs.append(t) } }
    }, done: { tabs.count == 4 && tabs.allSatisfy(\.atPrompt) })
    step("the Files side has a tab for the Lead and one for the worker elsewhere", {
        lead = tabs.removeFirst()
        guard let lead else { return }
        let g = TabGroup(color: .blue)
        g.name = "Shop"
        for (t, name) in zip([lead] + tabs, ["Lead", "fix", "csv", "docs"]) { t.group = g; t.customTitle = name }
        let p = ProjectInfo(lead: lead, name: "Shop", folder: repo, group: g, ownsGroup: true)
        Projects.devFrozenLive = true
        let base = ""
        p.workers = [WorkerInfo(name: "fix", task: "Fix it", worktree: ProjectTools.Worktree(branch: "solanum/fix", folder: fix, base: base), pane: tabs[0]),
                     WorkerInfo(name: "csv", task: "Export it", pane: tabs[1]), WorkerInfo(name: "docs", task: "Write it", pane: tabs[2])]
        p.workers[0].live = WorkerInfo.Live(added: 1, removed: 1, commits: 0, uncommitted: 1, activity: nil, files: 1)
        project = p
        ProjectBook.add(p)
        Projects.changed()
        select(lead)
        // (A project starting turns the sidebar to its Agents side.)
        window.setSidebarMode(.files)
    }, done: {
        guard window.activePane === lead, shows(repo, branch: "main"), files.places.count == 3 else { return false }
        return files.places.map(\.name) == ["Lead", "fix", "shop-old"] && files.places[0].shares.map(\.name) == ["csv", "docs"] && files.places[2].spare
            && files.current == 0 && files.places[0].about == "main \u{00B7} also csv and docs"
            && files.testHits.contains("place.0") && files.testHits.contains("place.1") && !files.testHits.contains("place.2") && files.testHits.contains("list") && window.sidebarSideForTest(after: 0) == 0
            && window.leftListRect.y == window.leftTabsRect.maxY && snapshot("tabs")
    })
    step("its tip: the end of its folder, and who else is in it", { if let r = files.testRect("place.0") { window.hover(r) } }, done: {
        window.redrawNowForTest()
        return files.lastTip.hasSuffix("\\shop\nAlso csv and docs") && snapshot("tip")
    })
    step("a click on the worker's goes to its folder, with the folders open there too", {
        if let e = window.leftEntry(named: "Sources") { window.leftTree.toggle(e.path) }
        pick("fix")
    }, done: {
        shows(fix, branch: "solanum/fix") && files.current == 1 && !files.isGliding && window.leftPinned == nil && same(window.leftPicked, fix) && window.sidebarMode == .files
            && window.leftEntry(named: "top.txt").map { same($0.path, fix + "\\Sources\\top.txt") } == true && window.leftGitCode(named: "notes.txt") == "M" && snapshot("picked")
    })
    step("its line is there, in the worker's color", done: {
        guard let line = files.line, let r = files.testRect("place.1") else { return false }
        let color = WorkerColors.rgb(project?.colors["fix"] ?? 0)
        return line.color == color && abs(line.x - (r.x - window.leftTabsRect.x) - 8 * Float(GetDpiForWindow(window.hwnd)) / 96) < 1
    })
    step("it glides: halfway in its place and its color", done: {
        let a = FilesTabs.Line(of: "a", x: 0, width: 40, color: 0xFF0000), b = FilesTabs.Line(of: "b", x: 80, width: 60, color: 0x0000FF)
        let half = FilesTabs.between(a, b, at: FilesTabs.glideTime / 2), end = FilesTabs.between(a, b, at: FilesTabs.glideTime)
        return half.x == 70 && half.width == 57.5 && half.color & 0xFF > 0xC0 && (half.color >> 16) & 0xFF < 0x40 && end.x == 80 && end.color == 0x0000FF
    })
    step("it isn't a pin, and isn't saved", done: {
        guard let i = index(lead) else { return false }
        return window.sessionForTest.tabs[i].pinned == nil && lead?.git?.branch == "main"
    })
    step("another tab shows its own files", { select(tabs[1]) }, done: { window.activePane === tabs[1] && shows(repo, branch: "main") && files.current == 0 })
    step("the worker's own tab, the worker's", { select(tabs[0]) }, done: { window.activePane === tabs[0] && shows(fix, branch: "solanum/fix") && window.leftPicked == nil && files.current == 1 })
    step("back on the Lead's, the pick is over", { select(lead) }, done: { window.activePane === lead && shows(repo, branch: "main") && window.leftPicked == nil })
    step("from a folder inside, to the same one there", { window.leftTree.setRoot(repo + "\\Sources\\Core") }, done: {
        _ = tell(state())
        return files.inside == "Sources\\Core" && files.current == 0
    })
    step("(the worker's tab clicked)", { pick("fix") }, done: { _ = tell(state()); return same(window.leftRootForTesting, fix + "\\Sources\\Core") && window.leftEntry(named: "deep.txt") != nil })

    // Pinned by hand, from a pick: that's kept.
    step("the pin, on a folder picked, pins it", { window.click(window.leftButton(.pin)) }, done: {
        same(window.leftPinned, fix + "\\Sources\\Core") && window.leftPicked == nil && lead?.pickedFolder == nil
    })
    step("and it's kept from tab to tab", { select(tabs[1]); select(lead) }, done: {
        window.activePane === lead && same(window.leftPinned, fix + "\\Sources\\Core") && same(window.leftRootForTesting, fix + "\\Sources\\Core") && same(window.statusFolderForTest, repo)
    })
    step("unpinned, the tab's own again", { window.click(window.leftButton(.pin)) }, done: { window.leftPinned == nil && shows(repo, branch: "main") })

    // The chat's filter.
    step("the Lead's chat filtered to a worker: the files and the bottom row go along", {
        lead?.chat.focus = "fix"
        if let lead { window.followChat(lead) }
    }, done: { shows(fix, branch: "solanum/fix") && files.current == 1 })
    step("(another tab)", { select(tabs[2]) }, done: { window.activePane === tabs[2] && shows(repo, branch: "main") })
    step("coming back to it goes there again", { select(lead) }, done: { window.activePane === lead && shows(fix, branch: "solanum/fix") })
    step("a worker in the Lead's folder: the Lead's", {
        lead?.chat.focus = "csv"
        if let lead { window.followChat(lead) }
    }, done: { shows(repo, branch: "main") })
    step("everyone: the Lead's", {
        lead?.chat.focus = "fix"
        if let lead { window.followChat(lead) }
        lead?.chat.focus = nil
        if let lead { window.followChat(lead) }
    }, done: { shows(repo, branch: "main") && window.leftPicked == nil })

    // The same from the filter itself, in the chat's header (ChatFilterBar).
    let chatFile = WindowsPath.join(scratch, "chat.jsonl")
    func filter(_ id: String) {
        window.redrawNowForTest()
        if let r = lead?.chat.headerHits.last(where: { $0.id == id })?.rect { window.click(r) }
    }
    step("(its chat, with its workers in the header)", {
        let said = ["{\"type\":\"user\",\"uuid\":\"fc-1\",\"message\":{\"content\":\"Where are we?\"}}",
                    "{\"type\":\"assistant\",\"uuid\":\"fc-2\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"- fix: it's in.\\n- csv: still at it.\"}]}}"]
        try? (said.joined(separator: "\n") + "\n").write(toFile: chatFile, atomically: true, encoding: .utf8)
        guard let chat = lead?.chat else { return }
        let rule = String(repeating: "\u{2500}", count: 40)
        (chat.devPath, chat.devStatus, chat.devRows, chat.devCursor, chat.chosen) = (chatFile, .done, ["\u{25CF} Done.", "", rule, "\u{276F} ", rule], 3, true)
        chat.update()
        chat.readNow()
    }, done: {
        window.redrawNowForTest()
        return lead?.chat.shown == true && lead?.chat.headerHits.contains { $0.id == "worker.fix" } == true && shows(repo, branch: "main")
    })
    step("a worker picked in the chat's header: the files, the folder path and the branch go to its worktree", { filter("worker.fix") }, done: {
        shows(fix, branch: "solanum/fix") && lead?.chat.focus == "fix" && lead?.chat.pillWorker == "fix" && files.current == 1 && snapshot("chat-filter")
    })
    step("(another tab, its own files)", { select(tabs[2]) }, done: { window.activePane === tabs[2] && shows(repo, branch: "main") })
    step("back on the Lead's, it's still that worker's", { select(lead) }, done: { window.activePane === lead && shows(fix, branch: "solanum/fix") && lead?.chat.focus == "fix" })
    step("Everyone brings them back", { filter("filter.everyone") }, done: { shows(repo, branch: "main") && lead?.chat.focus == nil && window.leftPicked == nil })
    step("so does another session, with one picked", {
        filter("worker.fix")
        try? FileManager.default.copyItem(atPath: chatFile, toPath: chatFile + "2")
        lead?.chat.devPath = chatFile + "2"
        lead?.chat.readNow()
    }, done: { lead?.chat.focus == nil && shows(repo, branch: "main") })
    step("(its chat goes)", {
        guard let chat = lead?.chat else { return }
        (chat.devPath, chat.devStatus, chat.devRows, chat.chosen) = (nil, nil, nil, nil)
    }, done: {
        lead?.chat.update()
        return lead?.chat.running == false && lead?.chat.shown == false
    })

    // The list.
    step("the list has everyone, and the worktree no one's in", { window.redrawNowForTest(); if let r = files.testRect("list") { window.click(r) } }, done: {
        _ = tell("list \(window.menuTitles)")
        return window.menuTitles.filter { !$0.isEmpty } == ["Whose files", "Lead", "csv", "docs", "fix", "Other worktrees", "shop-old"] && files.listOpen && snapshot("list")
    })
    step("(Esc)", { key(Win.VK_ESCAPE) }, done: { window.menuTitles.isEmpty && !files.listOpen })
    step("the one no one's in, picked from it, has a tab meanwhile", {
        window.redrawNowForTest()
        if let r = files.testRect("list") { window.click(r) }
        window.pickMenuForTest("shop-old")
    }, done: { shows(old, branch: "old-one") && files.testHits.contains("place.2") && snapshot("spare") })
    step("its worktree removed: back to the tab's own", {
        startThread { _ = Projects.sh("git worktree remove --force ../shop-old", in: repo) }
    }, done: { shows(repo, branch: "main") && window.leftPicked == nil })

    // Switching sides: the tabs are there as Files comes in.
    step("Agents, then Files: the tabs slide in with it", { window.setSidebarMode(.agents); window.setSidebarMode(.files) }, done: {
        window.redrawNowForTest()
        return files.shows && window.leftListRect.y == window.leftTabsRect.maxY && window.sidebarSideForTest(after: 1) == 0
    })

    // Whose copy a file is.
    func editor(_ p: TerminalPane?) -> EditorItem? { p.flatMap { $0.editors.indices.contains($0.activeEditor) ? $0.editors[$0.activeEditor] : nil } }
    step("a worker's copy of a file: its name on the header, its square on the tab", {
        pick("fix")
        if let lead { window.showFile(fix + "\\notes.txt", in: lead) }
    }, done: {
        window.redrawNowForTest()
        return (editor(lead)?.panel as? FileEditorPanel)?.owner?.name == "fix" && editor(lead)?.workersCopy?.color == project?.colors["fix"] && snapshot("owner")
    })
    step("the Lead's of the same name: the Lead's pill, no square", {
        if let lead { window.showFile(repo + "\\notes.txt", in: lead) }
    }, done: {
        window.redrawNowForTest()
        return (editor(lead)?.panel as? FileEditorPanel)?.owner?.isLead == true && editor(lead)?.workersCopy == nil && lead?.editors.count == 2 && snapshot("owner-lead")
    })
    step("(they close)", { if let lead { window.closeAllEditors(in: lead) } }, done: { lead?.editors.isEmpty == true })

    // An agent's page's bar.
    if WebPagesView.runtimeVersion != nil {
        var replies: [String] = [], hadWeb = false, siteTab: TerminalPane?, count = 0
        let site = WebSite(name: "Files site", url: "http://127.0.0.1:9/")
        var pages: [TerminalPane] { lead.map { l in Projects.pages(of: l).map(\.tab) } ?? [] }
        func panel(_ p: TerminalPane?) -> WebPagesPanel? { p.flatMap(Projects.webPanel) }
        func ids(_ p: TerminalPane?) -> [String] { window.redrawNowForTest(); return panel(p)?.parts.map(\.id) ?? [] }
        step("an agent opens three pages", {
            hadWeb = WindowsExtensions.isInstalled(WindowsExtensions.webPages.id)
            WindowsExtensions.install(WindowsExtensions.webPages.id)
            WebPagesStore.update { $0.append(site) }
            guard let lead else { return }
            for path in ["orders", "login", "reports"] {
                Projects.call("open_page", ["url": "http://127.0.0.1:41029/" + path, "wait": false], for: lead) { text, _ in replies.append(text) }
            }
        }, done: { replies.count == 3 && pages.count == 3 })
        step("its bar has those three, and none of the user's sites", { select(pages.first) }, done: {
            let shown = ids(pages.first)
            _ = tell("bar \(shown) titles \(pages.map(\.tabTitle))")
            return window.activePane === pages.first && shown.filter { $0.hasPrefix("agent:") } == ["agent:0", "agent:1", "agent:2"] && !shown.contains("add")
                && !shown.contains { $0.hasPrefix("site:") } && pages.first?.tabTitle == "127.0.0.1:41029/orders" && snapshot("agent-pages")
        })
        step("a click goes to another's tab", { if let r = panel(pages.first)?.parts.first(where: { $0.id == "agent:2" })?.rect { window.click(r) } }, done: {
            window.activePane === pages.last && ids(pages.last).contains("agent:0")
        })
        step("a site of the user's opens beside it, the agent's page as it was", {
            count = window.panes.count
            window.showWebPages(site: site.id)
        }, done: {
            guard window.panes.count == count + 1, pages.last.map({ $0 !== window.activePane }) == true else { return false }
            siteTab = window.activePane
            return panel(siteTab)?.siteID == site.id && panel(siteTab)?.agentUse == nil && panel(pages.last)?.agentUse?.site == panel(pages.last)?.siteID
                && ids(siteTab).contains("site:" + site.id) && ids(siteTab).contains("add")
        })
        step("closing one goes to the one beside it", {
            if let i = index(siteTab) { window.closeTab(i) }
            select(pages.first)
            panel(pages.first)?.press("agentx:0")
        }, done: { pages.count == 2 && window.activePane === pages.first && index(siteTab) == nil })
        step("(they all close)", {
            for t in pages { if let i = index(t) { window.closeTab(i) } }
            WebPagesStore.update { $0.removeAll { $0.id == site.id } }
            if !hadWeb { WindowsExtensions.uninstall(WindowsExtensions.webPages.id) }
            select(lead)
        }, done: { pages.isEmpty && window.activePane === lead })
    }

    // Frosted glass: the command palette, a question, a form; what's behind it blurred.
    step("the command palette is frosted", { key(0x50, ctrl: true, shift: true) }, done: { window.isPaletteOpen && snapshot("palette") && GlassCard.lastFrost == 1 })
    step("(Esc)", { key(Win.VK_ESCAPE) }, done: { !window.isPaletteOpen })
    step("so is a question's card", { window.ask(DialogModel(title: "Close this tab?", message: "It's only a test.", primary: "Close") {}) }, done: { snapshot("question") && GlassCard.lastFrost == 1 })
    step("(Esc)", { key(Win.VK_ESCAPE) }, done: { window.dialogTitle == nil })
    var wasTheme: String?
    step("a form's, in a light theme: its fields are there to read", {
        wasTheme = AppSettings.shared.file["theme"]
        AppSettings.shared.set("theme", "Light Modern")
        if let lead { ProjectSheetsWindows.addWorker(to: lead, in: window) }
    }, done: { !TerminalPalette.isDark && window.sheet != nil && snapshot("form-light") && GlassCard.lastFrost == 1 })
    step("(Esc, and the theme back)", {
        key(Win.VK_ESCAPE)
        if let wasTheme { AppSettings.shared.set("theme", wasTheme) } else { AppSettings.shared.remove("theme") }
    }, done: { window.sheet == nil && TerminalPalette.isDark })

    // Clean up's Ask Claude.
    var cleanUp: GitWorktree { var w = GitWorktree(path: old.replacingOccurrences(of: "\\", with: "/")); w.branch = "old-one"; w.changes = 2; return w }
    var asked = ""
    step("Clean up's Ask Claude asks about each of them, and closes", {
        ProjectSheetsWindows.cleanUpWorktrees([cleanUp], main: repo, in: window, removed: {}, ask: { asked = $0 }, openGitChanges: { _ in })
        window.redrawNowForTest()
        _ = window.sheet?.testPress("ask")
    }, done: { window.sheet == nil && asked.contains("shop-old") && asked.contains("old-one") && asked.contains("Don't remove anything yet") })
    let rule = String(repeating: "\u{2500}", count: 40), box = ["\u{25CF} Done.", "", rule, "\u{276F} ", rule]
    step("into Claude Code's message box, and sent once it's landed", {
        guard let lead else { return }
        lead.agentForTest = AgentInfo(kind: .claude, status: .done)
        (lead.chat.devRows, lead.chat.devKeys) = (box, [])
        window.askClaude(asked, in: lead)
    }, done: { lead?.chat.devKeys == [asked, "\r"] && window.notices.isEmpty })
    var tried = Date()
    /// Asked with that on its screen: on the clipboard, with a card, and no Return.
    func refused(_ what: String, _ rows: [String], _ status: AgentStatus, snap: Bool = false) {
        step(what, {
            guard let lead else { return }
            lead.setClipboard("before")
            lead.agentForTest = AgentInfo(kind: .claude, status: status)
            (lead.chat.devRows, lead.chat.devKeys) = (rows, [])
            window.askClaude(asked, in: lead)
            tried = Date()
        }, done: {
            guard Date().timeIntervalSince(tried) > 0.5, lead?.chat.devKeys.isEmpty == true, !window.notices.isEmpty else { return false }
            return lead?.clipboardText()?.replacingOccurrences(of: "\r\n", with: "\n") == asked && (!snap || snapshot("clipboard"))
        })
        step("(its card goes)", { window.notices.dismissAllForTest() }, done: { window.notices.isEmpty })
    }
    refused("on the clipboard, with a card, while it asks whether the folder's trusted", ["Do you trust the files in this folder?", "", "\u{276F} 1. Yes, proceed", "  2. No, exit"], .done, snap: true)
    refused("and while it waits on a question, its box showing or not", box, .waiting)
    // (Its panel over a prompt still on the screen.)
    let side = ["\u{256D}" + rule + "\u{256E}", "\u{2502} > what does it do?", "\u{2502} It stops Claude.", "\u{2502} " + rule, "\u{2502} > ", "\u{2502} esc to go back"]
    step("(a /btw panel over it, as Claude Code draws one)", done: { ChatSide.isUp(box + side) && ChatLog.hasPrompt(box + side) })
    refused("and while a side question's panel is up, which would take it", box + side, .done)
    step("(it's asked nothing)", { lead?.chat.devRows = nil; lead?.chat.devKeys = [] }, done: { true })
    step("(everything goes)", {
        lead?.agentForTest = nil
        Projects.devFrozenLive = false
        if let p = project { ProjectBook.remove(p) }
        for t in tabs + [lead].compactMap({ $0 }) { if let i = index(t) { window.closeTab(i) } }
        select(main)
        window.setSidebarMode(.files)
        window.showLeftSidebarForTest(wasShown)
    }, done: {
        guard window.panes.count == before, window.activePane === main, window.notices.isEmpty else { return false }
        try? FileManager.default.removeItem(atPath: scratch)
        return true
    })
    return steps
}
