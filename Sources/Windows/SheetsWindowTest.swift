import Foundation
import WinSDK

/// The window test's "dialogs:" steps (WindowSelfTest runs them after the agents' pages'): the Mac's dialogs drawn over
/// the window (Sheet). New project from the Agents side (typing, Tab and Shift+Tab, a folder that isn't one said under
/// it, a field of several lines, the segmented choice, Enter starting it, Esc closing it); New worker from a project's
/// "+ New worker" (a task asked for, the context choice and its dropdown, Write it, Ctrl+Enter starting it, Lead
/// decides); Clean up old worktrees from the Agents side's line (a real repository and worktree, removed); and Web
/// Pages' site dialog (Change Address, Tab round, an address refused under it, the certificate choice, a name taken,
/// a click outside closing it). Each takes snapshots. Nothing starts Claude Code: the sheets' answers are caught.
func sheetsWindowTest(window: TerminalWindow, pane main: TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("dialogs: " + name, action, done)) }
    func snapshot(_ name: String) -> Bool {
        window.redrawNowForTest()
        return snapshots.map { window.saveSnapshot(to: $0 + "\\" + name) } ?? true
    }
    func key(_ k: Int32, ctrl: Bool = false, shift: Bool = false) { _ = window.keyDown(k, shift: shift, ctrl: ctrl, alt: false) }
    func type(_ text: String) { window.typeIntoWindow(text) }
    var sheet: Sheet? { window.sheet }
    func field(_ i: Int) -> String? { sheet.flatMap { $0.fields.indices.contains(i) ? $0.fields[i].text : nil } }
    func errors() -> [String] {
        window.redrawNowForTest()
        return sheet?.testErrors ?? []
    }
    func index(_ p: TerminalPane?) -> Int? { p.flatMap { p in window.panes.firstIndex { $0 === p } } }

    var before = 0, wasShown = false, tab: TerminalPane?, folder = ""
    var started: ProjectSetup?

    // New project, from the Agents side of a tab that isn't one.
    step("a tab, the Agents side showing", {
        before = window.panes.count
        wasShown = window.leftSidebarVisible
        window.newTab()
        window.setSidebarMode(.agents)
        ProjectSheetsWindows.startProjectForTest = { started = $0 }
    }, done: {
        guard window.panes.count == before + 1, window.activePane.atPrompt, let cwd = window.activePane.terminal.cwd else { return false }
        tab = window.activePane
        folder = cwd
        window.redrawNowForTest()
        return window.agentRail.testRect("new") != nil
    })
    step("New Project Here opens the sheet, the keyboard in Folder", { if let r = window.agentRail.testRect("new") { window.click(r) } }, done: {
        guard let s = sheet, s.focusedIndex == 0, s.fields.count == 4 else { return false }
        return field(2) == "" && field(3) == "4" && started == nil && snapshot("sheet-new-project.png")
    })
    step("Tab goes to Name, its text all selected, and typing replaces it", {
        key(Win.VK_TAB)
        type("Sheet test")
    }, done: { sheet?.focusedIndex == 1 && field(1) == "Sheet test" })
    step("Shift+Tab goes back to Folder; a folder that isn't one is said under it as it's typed", {
        key(Win.VK_TAB, shift: true)
        type("C:\\no\\such\\folder")
    }, done: {
        sheet?.focusedIndex == 0 && field(0) == "C:\\no\\such\\folder"
            && errors().contains { $0.hasPrefix("There's no folder at") } && snapshot("sheet-new-project-error.png")
    })
    step("Enter doesn't start it there", { key(Win.VK_RETURN) }, done: { sheet != nil && started == nil })
    step("the folder put right, the error goes", { sheet?.fields[0].set(folder) }, done: { field(0) == folder && errors().isEmpty })
    step("a first message of two lines: Enter is a new line there", {
        if let s = sheet { s.focus(s.fields[2]) }
        type("Line one")
    }, done: { field(2) == "Line one" })
    step("(Enter, then the second line)", {
        key(Win.VK_RETURN)
        type("Line two")
    }, done: { field(2) == "Line one\nLine two" && sheet != nil && snapshot("sheet-new-project-message.png") })
    step("Ask first, picked from the segments", { _ = sheet?.testPress("mode.0") }, done: { sheet?.testHits.contains("mode.0") == true })
    step("At most: 9 is held to the most that run at once", {
        if let s = sheet { s.focus(s.fields[3], selectAll: true) }
        type("9")
    }, done: { field(3) == "9" })
    step("Enter in a one-line field starts the project with what was chosen", { key(Win.VK_RETURN) }, done: {
        guard let s = started, sheet == nil else { return false }
        return s.name == "Sheet test" && s.mode == "manual" && s.atMost == ProjectTools.maxWorkers && s.firstMessage == "Line one\nLine two"
            && ProjectPaths.normalize(s.folder).lowercased() == ProjectPaths.normalize(folder).lowercased()
    })
    step("again: Esc closes it and nothing starts", {
        started = nil
        if let r = window.agentRail.testRect("new") { window.click(r) }
    }, done: { sheet != nil })
    step("(Esc)", { key(Win.VK_ESCAPE) }, done: { sheet == nil && started == nil })
    step("and Cancel does too", {
        if let r = window.agentRail.testRect("new") { window.click(r) }
    }, done: {
        window.redrawNowForTest()
        guard let r = sheet?.testRect("cancel") else { return false }
        window.click(r)
        return sheet == nil && started == nil
    })

    // New worker, from a project's "+ New worker". A project put in ProjectBook by hand, its Lead a stand-in agent.
    var project: ProjectInfo?
    var asked: [String: Any]?
    step("a project, with + New worker on its Agents side", {
        ProjectSheetsWindows.startProjectForTest = nil
        guard let lead = tab else { return }
        let g = TabGroup(color: .green)
        g.name = "Sheets"
        lead.group = g
        lead.agentForTest = AgentInfo(kind: .claude, status: .done)
        let p = ProjectInfo(lead: lead, name: "Sheets", folder: folder, group: g, ownsGroup: true)
        project = p
        ProjectBook.add(p)
        ProjectSheetsWindows.startWorkerForTest = { args in
            asked = args
            return ("Started worker-1.", false)
        }
        window.redrawNowForTest()
    }, done: {
        window.redrawNowForTest()
        return window.agentRail.testRect("addWorker") != nil
    })
    step("+ New worker opens its sheet, the keyboard in Name", { if let r = window.agentRail.testRect("addWorker") { window.click(r) } }, done: {
        guard let s = sheet, s.focusedIndex == 0 else { return false }
        return s.testHits.contains("own") && s.testHits.contains("reports") && snapshot("sheet-new-worker.png")
    })
    step("Enter without a task asks for one", { key(Win.VK_RETURN) }, done: { errors() == ["Give it a task."] && asked == nil })
    step("a task, in its box", {
        key(Win.VK_TAB)
        type("Write the docs")
    }, done: { sheet?.focusedIndex == 1 && field(1) == "Write the docs" })
    step("Copy from: its dropdown of the members", {
        _ = sheet?.testPress("context.1")
    }, done: {
        window.redrawNowForTest()
        return sheet?.testHits.contains("from") == true && sheet?.testHits.contains("depth.1") == true
    })
    step("(the dropdown opens)", { if let r = sheet?.testRect("from") { window.click(r) } }, done: {
        window.menuTitles.contains("The Lead") && snapshot("sheet-new-worker-copy.png")
    })
    step("Esc closes the dropdown, not the sheet", { key(Win.VK_ESCAPE) }, done: { window.menuTitles.isEmpty && sheet != nil })
    step("Write it: the keyboard goes to its box", { _ = sheet?.testPress("context.2") }, done: {
        window.redrawNowForTest()
        return sheet?.focusedIndex == 3
    })
    step("(its words)", { type("The docs are in docs/.") }, done: { field(3) == "The docs are in docs/." })
    step("no worktree of its own: its files", { _ = sheet?.testPress("own") }, done: {
        window.redrawNowForTest()
        return sheet?.fields[2].text == "" && snapshot("sheet-new-worker-write.png")
    })
    step("Ctrl+Enter starts it through start_workers, and the Lead is told", { key(Win.VK_RETURN, ctrl: true) }, done: {
        guard sheet == nil, let a = asked, let w = (a["workers"] as? [[String: Any]])?.first else { return false }
        return w["name"] as? String == "worker-1" && w["task"] as? String == "Write the docs" && w["context"] as? String == "The docs are in docs/."
            && w["context_by"] as? String == "user" && w["worktree"] as? Bool == false && a["worktrees"] as? Bool == false
            && project?.pending.last?.hasPrefix("[Solanum] The user started a worker of their own, worker-1") == true
    })
    step("Lead decides: nothing starts; the Lead is asked", {
        asked = nil
        if let r = window.agentRail.testRect("addWorker") { window.click(r) }
    }, done: { sheet?.focusedIndex == 0 })
    // (Characters typed arrive after the keys pressed in the same step: one step each.)
    step("(a name)", { type("Docs Two") }, done: { field(0) == "Docs Two" })
    step("(a task)", {
        key(Win.VK_TAB)
        type("More docs.")
    }, done: { field(1) == "More docs." })
    step("(Lead decides, Enter)", {
        _ = sheet?.testPress("context.3")
        key(Win.VK_RETURN, ctrl: true)
    }, done: {
        asked == nil && project?.pending.last?.hasPrefix("[Solanum] The user wants a new worker, docs-two: More docs. Decide") == true
            && snapshot("sheet-new-worker-sent.png")
    })
    step("(it closes by itself)", done: { sheet == nil })
    step("(the project goes)", {
        ProjectSheetsWindows.startWorkerForTest = nil
        tab?.agentForTest = nil
        project?.pending = []
        if let p = project { ProjectBook.remove(p) }
        tab?.group = nil
        Projects.changed()
    }, done: { ProjectBook.projects.isEmpty })

    // Clean up old worktrees: a repository with a worktree no one's in, in a tab of its own.
    let scratch = NSTemporaryDirectory() + "solanum-sheets-\(GetCurrentProcessId())"
    let repo = scratch + "\\repo", old = scratch + "\\repo-old"
    var made = false, repoTab: TerminalPane?
    step("a repository with an old worktree", {
        try? FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        let r = Projects.sh("git init -q && git -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m init && git worktree add -q ../repo-old -b old-one",
                            in: repo, timeout: 30)
        made = r.ok
        if !r.ok { print("dialogs: git said: \(r.err)") }
        repoTab = window.openProjectTab(cwd: repo, at: nil, column: 0, group: nil, select: true)
    }, done: { made && repoTab?.atPrompt == true && repoTab?.terminal.cwd != nil })
    step("the Agents side says so", {}, done: {
        window.redrawNowForTest()
        return window.agentRail.statuses["oldWorktrees"] == "1 old worktree · Clean up…" && snapshot("sheet-clean-up-line.png")
    })
    step("Clean up… lists it, ticked (it loses nothing)", { if let r = window.agentRail.testRect("oldWorktrees") { window.click(r) } }, done: {
        window.redrawNowForTest()
        guard let s = sheet else { return false }
        return s.testHits.contains { $0.hasPrefix("wt.") } && s.testHits.contains("remove") && snapshot("sheet-clean-up.png")
    })
    step("Remove takes it away and closes", { _ = sheet?.testPress("remove") }, done: {
        sheet == nil && !FileManager.default.fileExists(atPath: old)
    })
    step("and the line goes", {}, done: {
        window.redrawNowForTest()
        return window.agentRail.statuses["oldWorktrees"] == nil || window.agentRail.testRect("oldWorktrees") == nil
    })
    step("(its tab closes)", {
        if let i = index(repoTab) { window.closeTab(i) }
        if let i = index(tab) { window.closeTab(i) }
        window.setSidebarMode(.files)
        window.showLeftSidebarForTest(wasShown)
    }, done: { window.panes.count == before })

    // Web Pages' site dialog: Change Address on a site of the test's own (its certificate trusted), in a tab of its own
    // (the page above a terminal resizes it, and the main tab's terminal is left as it was for the steps after these).
    var siteID = "", webTab: TerminalPane?
    var web: WebPagesPanel? { webTab?.editors.first { $0.panel is WebPagesPanel }?.panel as? WebPagesPanel }
    step("a tab for Web Pages", {
        before = window.panes.count
        window.newTab()
    }, done: {
        guard window.panes.count == before + 1, window.activePane.atPrompt else { return false }
        webTab = window.activePane
        return true
    })
    var form: (name: String, address: String, focused: Int?)? { web?.siteSheetForTest }
    step("a site, in Web Pages above the terminal", {
        WindowsExtensions.install(WindowsExtensions.webPages.id)
        let site = WebSite(name: "Sheet site", url: "http://127.0.0.1:9/", pins: ["127.0.0.1:9": String(repeating: "ab", count: 32)])
        siteID = site.id
        WebPagesStore.update { $0.append(site) }
        window.showWebPages(in: webTab, focus: false)
    }, done: { web != nil })
    step("Change Address opens the dialog, the keyboard in Address", { web?.editAddress(siteID) }, done: {
        form?.focused == 1 && form?.address == "http://127.0.0.1:9/" && form?.name == "Sheet site" && snapshot("sheet-web-edit.png")
    })
    step("Tab goes round: Name, then Address", { key(Win.VK_TAB) }, done: { form?.focused == 0 })
    step("(and Shift+Tab back)", { key(Win.VK_TAB, shift: true) }, done: { form?.focused == 1 })
    step("an address that isn't http is said under it as it's typed", { type("ftp://files") }, done: {
        form?.address == "ftp://files" && errors() == ["Only http:// and https:// addresses can be opened."] && snapshot("sheet-web-error.png")
    })
    step("another address: the certificate trusted for it is offered to keep", {
        for _ in 0..<20 { key(Win.VK_BACK) }
        type("http://127.0.0.1:10/")
    }, done: {
        window.redrawNowForTest()
        return form?.address == "http://127.0.0.1:10/" && errors().isEmpty && sheet?.testHits.contains("keepTrust") == true
            && snapshot("sheet-web-trust.png")
    })
    step("not kept, Enter saves it", {
        _ = sheet?.testPress("keepTrust")
        key(Win.VK_RETURN)
    }, done: {
        guard sheet == nil, let s = WebPagesStore.sites.first(where: { $0.id == siteID }) else { return false }
        return s.url == "http://127.0.0.1:10/" && s.pins.isEmpty
    })
    step("Add Site: a name that's taken is said under it", {
        web?.addSite()
        type("sheet site")
    }, done: { form?.focused == 0 && errors() == ["There's already a site named \u{201C}sheet site\u{201D}."] })
    step("Enter with no address says that too, and adds nothing", { key(Win.VK_RETURN) }, done: {
        errors().count == 2 && WebPagesStore.sites.filter { $0.name.lowercased() == "sheet site" }.count == 1 && snapshot("sheet-web-add.png")
    })
    step("a click outside the card closes it", {
        let l = window.currentLayout
        window.click(UIRect(x: 4, y: l.height - 40, width: 2, height: 2))
    }, done: { sheet == nil && form == nil })
    step("(the site goes, and its tab)", {
        WebPagesStore.update { $0.removeAll { $0.id == siteID } }
        if let i = index(webTab) { window.closeTab(i) }
        if let i = index(main) { window.selectTab(i) }
        try? FileManager.default.removeItem(atPath: scratch)
    }, done: {
        window.panes.count == before && window.activePane === main && window.sheet == nil && !WebPagesStore.sites.contains { $0.id == siteID }
    })
    return steps
}
