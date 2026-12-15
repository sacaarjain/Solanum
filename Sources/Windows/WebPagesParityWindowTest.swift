import Foundation
import WinSDK

/// The window test's "web parity:" steps (WindowSelfTest runs them after the parity scenes'). First every way of opening
/// Web Pages, each as on the Mac: the edge strip's Web Pages icon and a pinned site's, the status bar's icons, the
/// Extensions popover and an icon's Open in New Tab give it a tab of its own beside the active one, the page alone, the
/// left sidebar stepping aside (and back on the tab before it); the status bar's Extensions menu, a new tab above its
/// terminal; the marketplace's Open, the palette and Ctrl-click (Open Here), the active tab, above its terminal. And
/// closing a web page's tab and typing at once, the keyboard back with the terminal. Then Web Pages' scenes for scripts/parity/run.sh, set up as it sets up the Mac's
/// (one pinned site, Docs, at an address nothing answers: 127.0.0.1:41029), each saved as parity-<scene>.png: the page in its own tab,
/// a site's menu, many sites (the "N more" chip), no sites, the edge strip's Extensions popover and Web Pages' icon menu,
/// the status bar's Extensions menu, the certificate page; and the edge strip at 150%.
func webPagesParityWindowTest(window: TerminalWindow, pane main: TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("web parity: " + name, action, done)) }
    func snapshot(_ name: String) -> Bool {
        window.redrawNowForTest()
        return snapshots.map { window.saveSnapshot(to: $0 + "\\" + name) } ?? true
    }
    func index(_ p: TerminalPane?) -> Int? { p.flatMap { p in window.panes.firstIndex { $0 === p } } }
    func select(_ p: TerminalPane?) { if let i = index(p) { window.selectTab(i) } }
    func key(_ k: Int32, ctrl: Bool = false, shift: Bool = false) { _ = window.keyDown(k, shift: shift, ctrl: ctrl, alt: false) }
    var said = ""
    func tell(_ s: String) -> Bool {
        if s != said { said = s; print("    " + s) }
        return true
    }

    let siteID = "parity-docs", docs = "site." + siteID
    var otherSites: [WebSite] = [], hadWebPages = false, wasShown = false, placement: String?
    var home: TerminalPane?, page: TerminalPane?

    step("Web Pages installed, its one site Docs pinned, the sidebar out, the pills on the edge strip", {
        hadWebPages = WindowsExtensions.isInstalled(WindowsExtensions.webPages.id)
        wasShown = window.leftSidebarVisible
        placement = AppSettings.shared.file["pill-placement"]
        WindowsExtensions.install(WindowsExtensions.webPages.id)
        WindowsExtensions.setPinned(WindowsExtensions.webPages.id, true)
        otherSites = WebPagesStore.sites.filter { $0.id != siteID }
        _ = WebPagesStore.update { $0 = [WebSite(id: siteID, name: "Docs", url: "http://127.0.0.1:41029/", pinned: true)] }
        AppSettings.shared.set("pill-placement", "edge")
        window.newTab()
        window.showLeftSidebarForTest(true)
        window.setSidebarMode(.files)
    }, done: {
        guard window.activePane.atPrompt, window.leftSidebarVisible, window.showsEdgeStrip else { return false }
        home = window.activePane
        window.redrawNowForTest()
        return window.currentLayout.leftWidth > 0 && window.edgeStrip.testRect(ExtensionTiles.webPagesTile) != nil && window.edgeStrip.testRect(docs) != nil
    })

    // Closing a web page's tab, then typing straight away: the keyboard is the window's again at once (a page's window
    // going while it has the keyboard would leave it with none), and what's typed reaches the terminal. A few times over.
    for n in 1...3 {
        var hadFocus = false
        step("closing a web page's tab, then typing at once (\(n)): a page with the keyboard", {
            select(home)
            page = window.openWebPagesInOwnTab(site: siteID)
        }, done: {
            guard let web = page?.panel as? WebPagesPanel, web.isReady else { return false }
            web.focusPageForTest()
            return true
        })
        step("closing a web page's tab, then typing at once (\(n)): the keyboard back, the command run", {
            hadFocus = (page?.panel as? WebPagesPanel)?.pageHasFocusForTest ?? false
            if let i = index(page) { window.closeTab(i) }
            select(home)
            home?.type("echo web-closed-\(n)")
            home?.pressEnter()
        }, done: {
            let focus = GetFocus(), hwnd = window.hwnd
            let stuck = focus.map { $0 != hwnd && IsChild(hwnd, $0) } ?? false
            return tell("close and type \(n): page had the keyboard \(hadFocus), focus stuck in a child \(stuck)")
                && !stuck && (!hadFocus || focus == hwnd) && (home?.visibleText.contains("\nweb-closed-\(n)") ?? false) && index(page) == nil
        })
    }

    // Each way in: a tab of its own, the sidebar aside; back on the tab before it, the sidebar's back; the tab closes.
    func entry(_ name: String, site: String?, go: @escaping () -> Void) {
        step("\(name): Web Pages in a tab of its own, the sidebar aside", {
            select(home)
            go()
        }, done: {
            window.redrawNowForTest()
            let a = window.activePane, web = a.panel as? WebPagesPanel
            guard a !== home, let web, !a.showsTerminal else { return false }
            if let site, web.siteID != site { return false }
            page = a
            return tell("\(name): aside=\(window.sidebarStepsAsideForTest) left=\(window.currentLayout.leftWidth)")
                && window.sidebarStepsAsideForTest && window.currentLayout.leftWidth == 0
        })
        step("\(name): the tab before it, the sidebar back", { select(home) }, done: {
            !window.sidebarStepsAsideForTest && window.leftSidebarVisible && window.currentLayout.leftWidth > 0
        })
        step("\(name): (its tab closes)", { if let i = index(page) { window.closeTab(i) } }, done: { index(page) == nil && window.activePane === home })
    }
    entry("the edge strip's Web Pages icon", site: nil) { if let r = window.edgeStrip.testRect(ExtensionTiles.webPagesTile) { window.click(r) } }
    entry("a pinned site's icon on the edge strip", site: siteID) { if let r = window.edgeStrip.testRect(docs) { window.click(r) } }
    entry("the Extensions popover's Web Pages", site: nil) {
        if let r = window.edgeStrip.testRect(EdgeStrip.extensionsButton) { window.openExtensionsPopover(beside: r) }
        if let r = window.menuRow("Web Pages") { window.click(r) }
    }
    entry("the Extensions popover's site shortcut", site: siteID) {
        if let r = window.edgeStrip.testRect(EdgeStrip.extensionsButton) { window.openExtensionsPopover(beside: r) }
        if let r = window.menuRow("Docs") { window.click(r) }
    }
    entry("an icon's menu, Open in New Tab", site: nil) {
        if let items = ExtensionTiles.menu(ExtensionTiles.webPagesTile, in: window, unpin: "Unpin from Edge Strip"),
           let open = items.first(where: { $0.title == "Open in New Tab" }) { open.run() }
    }
    step("the marketplace's pin takes Web Pages' icon off the edge strip, and puts it back", {
        select(home)
        window.showExtensions()
        (window.activePane.panel as? ExtensionsPanel)?.press("pin:" + WindowsExtensions.webPages.id)
    }, done: {
        window.redrawNowForTest()
        return !WindowsExtensions.isPinned(WindowsExtensions.webPages.id) && window.edgeStrip.testRect(ExtensionTiles.webPagesTile) == nil
            && (window.activePane.panel as? ExtensionsPanel)?.buttonsForTest.contains("pin2:" + WindowsExtensions.webPages.id) == true
    })
    step("(pinned again, from its details' button)", {
        (window.activePane.panel as? ExtensionsPanel)?.press("pin2:" + WindowsExtensions.webPages.id)
        if let home, let ext = home.editors.first(where: { $0.panel is ExtensionsPanel })?.panel { window.closeEditor(ext, in: home) }
    }, done: {
        window.redrawNowForTest()
        return WindowsExtensions.isPinned(WindowsExtensions.webPages.id) && window.edgeStrip.testRect(ExtensionTiles.webPagesTile) != nil && home?.editors.isEmpty == true
    })
    // The Mac's other ways: above this tab's terminal (the marketplace's Open, the palette), the sidebar staying.
    func here(_ name: String, site: String?, go: @escaping () -> Void) {
        step("\(name): Web Pages above this tab's terminal, the sidebar staying", {
            select(home)
            go()
        }, done: {
            guard let home, window.activePane === home, let web = home.editors.first(where: { $0.panel is WebPagesPanel })?.panel as? WebPagesPanel else { return false }
            if let site, web.siteID != site { return false }
            return home.showsTerminal && !window.sidebarStepsAsideForTest && window.leftSidebarVisible
        })
        step("\(name): (the page closes)", {
            guard let home else { return }
            for e in home.editors where e.panel is WebPagesPanel || e.panel is ExtensionsPanel { window.closeEditor(e.panel, in: home) }
        }, done: { home?.editors.isEmpty == true })
    }
    here("the marketplace's Open", site: nil) {
        window.showExtensions()
        (window.activePane.panel as? ExtensionsPanel)?.press("open:" + WindowsExtensions.webPages.id)
    }
    here("the palette's Web: Open Docs", site: siteID) { window.webPagesPaletteItems().first { $0.title == "Web: Open Docs" }?.run() }
    here("Ctrl-click (Open Here)", site: nil) { window.openTile(ExtensionTiles.webPagesTile, here: true) }
    step("the status bar's icons, with the pills over the terminal", {
        AppSettings.shared.set("pill-placement", "over")
        window.agentsChanged()
    }, done: {
        window.redrawNowForTest()
        return !window.showsEdgeStrip && window.siteTileRects.map(\.id) == [ExtensionTiles.webPagesTile, docs]
    })
    entry("the status bar's Web Pages icon", site: nil) {
        if let r = window.siteTileRects.first(where: { $0.id == ExtensionTiles.webPagesTile })?.rect { window.click(r) }
    }
    step("the status bar's Extensions menu: Web Pages in a new tab, above its terminal, the sidebar staying", {
        select(home)
        window.clickExtensionsForTest()
        if let r = window.menuRow("Web Pages") { window.click(r) }
    }, done: {
        let a = window.activePane
        guard a !== home, a.panel is WebPagesPanel else { return false }
        page = a
        return a.showsTerminal && !window.sidebarStepsAsideForTest && window.leftSidebarVisible
    })
    step("(its tab closes)", { if let i = index(page) { window.closeTab(i) } }, done: { index(page) == nil })

    // The parity scenes (scripts/parity/run.sh's "webpages-…"), the pills on the edge strip again.
    step("(the pills back on the edge strip)", {
        AppSettings.shared.set("pill-placement", "edge")
        window.agentsChanged()
        select(home)
    }, done: { window.showsEdgeStrip && window.activePane === home })
    var web: WebPagesPanel? { page?.panel as? WebPagesPanel }
    step("webpages-tab: Web Pages from its icon, on Docs, which doesn't answer", {
        if let r = window.edgeStrip.testRect(ExtensionTiles.webPagesTile) { window.click(r) }
        page = window.activePane
    }, done: {
        guard let web, page !== home else { return false }
        return tell("webpages-tab: \(web.state)") && web.state != .page && web.state != .empty && snapshot("parity-webpages-tab.png")
    })
    step("webpages-menu: Docs' menu, under its chip", { web?.siteMenuForTest(siteID) }, done: {
        window.menuTitles.contains("Save as Extension Shortcut") || window.menuTitles.contains("Remove Extension Shortcut") ? snapshot("parity-webpages-menu.png") : false
    })
    step("(the menu closes)", { key(Win.VK_ESCAPE) }, done: { window.menuTitles.isEmpty })
    let many = ["Router", "Home file drop", "Grafana dashboard", "Printer", "Pi-hole", "Synology NAS", "Home Assistant"]
    step("webpages-many: more sites than fit, under \"N more\"", {
        _ = WebPagesStore.update { sites in
            sites += many.enumerated().map { WebSite(id: "parity-\($0.offset)", name: $0.element, url: "https://192.168.1.\($0.offset + 10)/") }
        }
    }, done: { WebPagesStore.sites.count == 8 && snapshot("parity-webpages-many.png") })
    step("webpages-trust: a certificate Windows doesn't trust", {
        _ = WebPagesStore.update { $0.removeAll { $0.id != siteID } }
        _ = web?.certificateForTest("https://127.0.0.1:8443/", der: Array("parity certificate".utf8))
        web?.finishedForTest(ok: false, error: 5)
    }, done: {
        if case .untrusted = web?.state { return snapshot("parity-webpages-trust.png") }
        return false
    })
    step("webpages-empty: no sites", { _ = WebPagesStore.update { $0 = [] } }, done: { web?.state == .empty && snapshot("parity-webpages-empty.png") })
    step("(its tab closes, Docs back)", {
        if let i = index(page) { window.closeTab(i) }
        _ = WebPagesStore.update { $0 = [WebSite(id: siteID, name: "Docs", url: "http://127.0.0.1:41029/", pinned: true)] }
        select(home)
    }, done: { index(page) == nil && WebPagesStore.sites.count == 1 })
    step("webpages-popover: the edge strip's Extensions popover", {
        if let r = window.edgeStrip.testRect(EdgeStrip.extensionsButton) { window.openExtensionsPopover(beside: r) }
    }, done: { window.menuTitles.contains("Docs") && snapshot("parity-webpages-popover.png") })
    step("its right-click unpins Docs, which stays listed until it closes", {
        if let r = window.menuRow("Docs") {
            let position = LPARAM(Int(r.x + r.width / 2) & 0xFFFF) | (LPARAM(Int(r.y + r.height / 2) & 0xFFFF) << 16)
            _ = SendMessageW(window.hwnd, Win.WM_RBUTTONUP, 0, position)
        }
    }, done: { WebPagesStore.site(siteID)?.pinned == false && window.menuTitles.contains("Docs") })
    step("(pinned again, and it closes)", {
        WebShortcuts.setPinned(siteID, true)
        key(Win.VK_ESCAPE)
    }, done: { window.menuTitles.isEmpty && WebPagesStore.site(siteID)?.pinned == true })
    step("webpages-tile-menu: Web Pages' icon's menu", {
        if let r = window.edgeStrip.testRect(ExtensionTiles.webPagesTile) { window.edgeStrip.showTileMenu(ExtensionTiles.webPagesTile, r) }
    }, done: { window.menuTitles.contains("Unpin from Edge Strip") && snapshot("parity-webpages-tile-menu.png") })
    step("(the menu closes)", { key(Win.VK_ESCAPE) }, done: { window.menuTitles.isEmpty })
    step("webpages-strip-150: the edge strip at 150%", { window.setScaleForTest(1.5) }, done: { snapshot("parity-webpages-strip-150.png") })
    step("(back to 100%)", { window.setScaleForTest(nil) }, done: { true })
    step("webpages-statusbar: the status bar's Extensions menu, the pills over the terminal", {
        AppSettings.shared.set("pill-placement", "over")
        window.agentsChanged()
        window.redrawNowForTest()
        window.clickExtensionsForTest()
    }, done: { window.menuTitles.contains("Add More\u{2026}") && snapshot("parity-webpages-statusbar.png") })
    step("(it closes, and everything's put back)", {
        key(Win.VK_ESCAPE)
        if let i = index(home) { window.closeTab(i) }
        _ = WebPagesStore.update { $0 = otherSites }
        if !hadWebPages { WindowsExtensions.uninstall(WindowsExtensions.webPages.id) }
        if let placement { AppSettings.shared.set("pill-placement", placement) } else { AppSettings.shared.remove("pill-placement") }
        window.showLeftSidebarForTest(wasShown)
        window.agentsChanged()
    }, done: { window.menuTitles.isEmpty && index(home) == nil })
    return steps
}
