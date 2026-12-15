import Foundation
import WinSDK

/// The window test's "showing:" steps (WindowSelfTest runs them after Web Pages', which leaves it installed): the left
/// sidebar stepping aside for Web Pages in a tab of its own and coming back on another tab, the sidebar's slide holding
/// the terminal's size until it ends, highlight_tab (set, on the tab bar, a collapsed group's chip and the Agents side,
/// then cleared by going to the tab), open_file (Markdown, a picture, text here) and, split, the edge strip and right
/// sidebar at the window's right edge.
func sidebarWindowTest(window: TerminalWindow, pane main: TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("showing: " + name, action, done)) }
    func snapshot(_ name: String) -> Bool {
        window.redrawNowForTest()
        return snapshots.map { window.saveSnapshot(to: $0 + "\\" + name) } ?? true
    }
    func index(_ p: TerminalPane?) -> Int? { p.flatMap { p in window.panes.firstIndex { $0 === p } } }
    func select(_ p: TerminalPane?) { if let i = index(p) { window.selectTab(i) } }
    var replies: [String] = []
    func call(_ tool: String, _ args: [String: Any], for p: TerminalPane?) {
        guard let p else { return }
        Projects.call(tool, args, for: p) { reply, failed in replies.append((failed ? "failed: " : "") + reply) }
    }
    func said(_ text: String) -> Bool { replies.last?.contains(text) == true }

    var home: TerminalPane?, page: TerminalPane?, slid = false, wasShown = false
    let files = NSTemporaryDirectory() + "solanum-showing-\(GetCurrentProcessId())"

    // The sidebar and Web Pages in a tab of its own.
    step("a tab, the sidebar showing", {
        wasShown = window.leftSidebarVisible
        WindowsExtensions.install(WindowsExtensions.webPages.id)
        window.newTab()
        window.showLeftSidebarForTest(true)
    }, done: {
        guard window.activePane.atPrompt, window.leftSidebarVisible, !window.holdsSizeForTest else { return false }
        home = window.activePane
        return window.currentLayout.leftWidth > 0
    })
    step("Web Pages in a tab of its own: the sidebar steps aside, the tabs slide", {
        page = window.openWebPagesInOwnTab()
        slid = !window.animatesSidebars || window.tabStripSlidingForTest
    }, done: {
        guard let page, window.activePane === page, !page.showsTerminal else { return false }
        return slid && window.sidebarStepsAsideForTest && !window.leftSidebarVisible && window.currentLayout.leftWidth == 0
            && !window.holdsSizeForTest && snapshot("sidebar-page-aside.png")
    })
    step("another tab: it's back as it was, at once", { select(home) }, done: {
        !window.sidebarStepsAsideForTest && window.leftSidebarVisible && window.currentLayout.leftWidth > 0 && !window.holdsSizeForTest
            && snapshot("sidebar-back.png")
    })
    step("the page's tab again: aside again", { select(page) }, done: { window.sidebarStepsAsideForTest && window.currentLayout.leftWidth == 0 })
    step("Ctrl+B over the page shows it there", { _ = window.keyDown(0x42, shift: false, ctrl: true, alt: false) }, done: {
        !window.sidebarStepsAsideForTest && window.leftSidebarVisible
    })
    step("leaving and coming back, it steps aside again", {
        select(home)
        select(page)
    }, done: { window.sidebarStepsAsideForTest && !window.leftSidebarVisible })
    step("a tab an agent opened keeps it", {
        if let page, let home { ProjectBook.addOpener(TabOpener(pane: home.paneID, id: "tab-page-test", tab: page)) }
        window.redrawNowForTest()
    }, done: { !window.sidebarStepsAsideForTest && window.leftSidebarVisible })
    step("and so does the page above a terminal", {
        if let page { ProjectBook.removeOpener(of: page) }
        select(home)
        window.showWebPages(in: home, focus: false)
    }, done: {
        home?.editors.contains { $0.panel is WebPagesPanel } == true && !window.sidebarStepsAsideForTest && window.leftSidebarVisible
    })
    step("(the page's tab closes, and the page above the terminal)", {
        if let i = index(page) { window.closeTab(i) }
        if let home, let web = home.editors.first(where: { $0.panel is WebPagesPanel })?.panel { window.closeEditor(web, in: home) }
    }, done: { index(page) == nil && home?.editors.isEmpty == true && !window.sidebarStepsAsideForTest })

    // The sidebar's slide: the terminal's size held until it ends.
    var cols = 0, held = false
    step("hiding the sidebar holds the terminal's size until the slide ends", {
        select(home)
        cols = home?.terminal.cols ?? 0
        _ = window.keyDown(0x42, shift: false, ctrl: true, alt: false)
        held = !window.animatesSidebars || (window.holdsSizeForTest && home?.terminal.cols == cols)
    }, done: { held && !window.holdsSizeForTest && !window.leftSidebarVisible && (home?.terminal.cols ?? 0) > cols })
    step("and showing it again", {
        cols = home?.terminal.cols ?? 0
        _ = window.keyDown(0x42, shift: false, ctrl: true, alt: false)
        held = !window.animatesSidebars || (window.holdsSizeForTest && home?.terminal.cols == cols)
    }, done: { held && !window.holdsSizeForTest && window.leftSidebarVisible && (home?.terminal.cols ?? Int.max) < cols })

    // highlight_tab.
    var opened: TerminalPane?
    step("a tab the agent opened, to light", { call("open_tab", ["title": "previews"], for: home) }, done: {
        guard said("Opened tab-"), let home, let t = ProjectBook.opened(by: home).first else { return false }
        opened = t
        return window.activePane === home
    })
    step("highlight_tab lights it: an outline and a dot on the tab bar", {
        call("highlight_tab", ["tab": "previews", "note": "3 design previews to pick from"], for: home)
    }, done: {
        guard said("is lit for the user"), let i = index(opened) else { return false }
        return opened?.attention?.note == "3 design previews to pick from" && window.litTabsForTest == [i] && snapshot("tabs-lit.png")
    })
    step("and on the Agents side, its row with the note", { window.setSidebarMode(.agents) }, done: {
        guard let t = opened else { return false }
        window.redrawNowForTest()
        return window.agentRail.litNotes["opened.\(t.id)"]?.note == "3 design previews to pick from" && snapshot("agents-lit.png")
    })
    step("a collapsed group hiding it rings its chip", {
        window.setSidebarMode(.files)
        let g = TabGroup(color: .green)
        g.name = "Previews"
        opened?.group = g
        g.collapsed = true
    }, done: {
        guard let i = index(opened), window.activePane === home else { return false }
        return window.currentLayout.tab(i).width == 0 && opened?.attention != nil && snapshot("tabs-lit-chip.png")
    })
    step("a tab it can't light says so", {
        opened?.group?.collapsed = false
        call("highlight_tab", ["tab": "tab-1000", "note": "x"], for: home)
    }, done: { said("failed: There's no tab tab-1000") })
    step("going to it clears it", { select(opened) }, done: { opened?.attention == nil && window.litTabsForTest.isEmpty })
    step("lit again from its own tab, then cleared by the agent", {
        select(home)
        call("highlight_tab", ["tab": "previews", "note": "sign in here"], for: home)
    }, done: { said("is lit for the user") && opened?.attention != nil })
    step("clear: true takes it away", { call("highlight_tab", ["tab": "previews", "clear": true], for: home) }, done: {
        said("isn't lit any more") && opened?.attention == nil
    })
    step("a note or clear is needed", { call("highlight_tab", ["tab": "previews"], for: home) }, done: { said("failed: Say why") })

    // open_file.
    let markdown = files + "\\notes.md", picture = files + "\\dot.png", text = files + "\\lines.txt"
    step("files to show", {
        try? FileManager.default.createDirectory(atPath: files, withIntermediateDirectories: true)
        try? "# Previews\n\nThree designs to pick from:\n\n- **Calm**, the default\n- *Bold*\n- `Mono`\n".write(toFile: markdown, atomically: true, encoding: .utf8)
        let png = "iVBORw0KGgoAAAANSUhEUgAAABgAAAAYCAIAAABvFaqvAAAAS0lEQVR4nGPQsImiCmIYmQY9q9DARKQZhNUI/MZhMYigKVjNQjeISFMwzaKNQSSZgmbWqEFD3qDBlyCpmdeomfvxG4dL8dAqaklCAB/YZ+dhxQyGAAAAAElFTkSuQmCC"
        try? Data(base64Encoded: png)?.write(to: URL(fileURLWithPath: picture))
        try? (1...40).map { "line \($0)" }.joined(separator: "\n").write(toFile: text, atomically: true, encoding: .utf8)
    }, done: { FileManager.default.fileExists(atPath: markdown) && FileManager.default.fileExists(atPath: picture) })
    var mdTab: TerminalPane?
    step("open_file: Markdown, rendered, in a tab of its own beside, in the background", {
        call("open_file", ["path": markdown], for: home)
    }, done: {
        guard said("(Markdown, rendered) in tab-"), let home else { return false }
        mdTab = ProjectBook.opened(by: home).first { $0.editors.first?.panel is MarkdownPreviewPanel }
        return mdTab.map { !$0.showsTerminal && $0.editors.count == 1 } == true && window.activePane === home
    })
    step("it shows rendered", { select(mdTab) }, done: { window.activePane === mdTab && snapshot("open-file-markdown.png") })
    step("asked again, the same tab", { select(home); call("open_file", ["path": markdown], for: home) }, done: { said("is already open in tab-") })
    var picTab: TerminalPane?
    step("open_file: a picture, lit", { call("open_file", ["path": picture, "highlight": "the new icon"], for: home) }, done: {
        guard said("(an image) in tab-"), said("is lit for the user"), let home else { return false }
        picTab = ProjectBook.opened(by: home).last
        return picTab?.attention?.note == "the new icon" && (picTab?.editors.first?.panel as? FileEditorPanel) != nil
    })
    step("it shows as itself", { select(picTab) }, done: { picTab?.attention == nil && snapshot("open-file-image.png") })
    step("open_file here: text above the terminal, at its line", {
        select(home)
        call("open_file", ["path": text, "where": "here", "line": 30], for: home)
    }, done: {
        said("at line 30 above your terminal") && home?.editors.contains { $0.key == TerminalWindow.agentFileKey(text, rendered: false) } == true
            && home?.showsTerminal == true
    })
    step("a folder isn't a file", { call("open_file", ["path": files], for: home) }, done: { said("is a folder, not a file") })
    step("(its tabs close)", {
        for t in [opened, mdTab, picTab] { if let i = index(t) { window.closeTab(i) } }
        if let home { for e in home.editors { window.closeEditor(e.panel, in: home) } }
    }, done: { [opened, mdTab, picTab].allSatisfy { index($0) == nil } && home?.editors.isEmpty == true })

    // Split, the edge strip and the right sidebar at the window's right edge.
    var placement = false
    step("split, the edge strip at the window's edge and the right sidebar inside it", {
        placement = AppSettings.shared.pillsOnEdge
        AppSettings.shared.set("pill-placement", "edge")
        select(home)
        window.splitRight()
    }, done: {
        guard window.isSplit, window.activePane.atPrompt else { return false }
        if window.currentLayout.rightWidth == 0 { window.toggleRightSidebarForTest() }
        let l = window.currentLayout
        guard l.rightWidth > 0, l.edgeWidth > 0 else { return false }
        return l.edgeStrip.maxX == l.width && l.rightSidebar.maxX == l.edgeStrip.x && l.rightTerminal.maxX <= l.rightSidebar.x
            && snapshot("split-edge-strip.png")
    })
    step("(the split closes, and things go back as they were)", {
        window.toggleRightSidebarForTest()
        let right = window.activePane
        if let i = index(right), right !== home { window.closeTab(i) }
        AppSettings.shared.set("pill-placement", placement ? "edge" : "over")
        if let i = index(home) { window.closeTab(i) }
        window.showLeftSidebarForTest(wasShown)
        try? FileManager.default.removeItem(atPath: files)
        select(main)
    }, done: { !window.isSplit && index(home) == nil && !window.holdsSizeForTest && window.activePane === main })
    return steps
}
