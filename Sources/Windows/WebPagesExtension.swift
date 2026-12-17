import Foundation

// Extensions on Windows, as on the Mac (Extensions.swift there): the Extensions page offers them, installing one turns
// it on, and an installed one's page opens in a sub-tab above a tab's terminal. Web Pages is the first. What's
// installed is kept in %APPDATA%\Solanum\extensions.json, in the Mac's format; an extension's own data under
// %APPDATA%\Solanum\extensions\<id>\.

/// Something the Extensions page offers.
struct WindowsExtension {
    let id: String
    let name: String
    /// What its page's sub-tab says.
    let pageTitle: String
    let publisher: String
    let summary: String
    /// What it does, a line each.
    let features: [String]
    /// Its icon (Segoe Fluent Icons).
    let glyph: UInt16
}

enum WindowsExtensions {
    static let webPages = WindowsExtension(
        id: "web-pages", name: "Web Pages", pageTitle: "Web", publisher: "Solanum",
        summary: "Keep the sites you use by name, and open each in a page above your terminal.",
        features: ["A bar of your saved sites, one click each", "Uploads, downloads and dropped files work as in a browser",
                   "Plain http only to this computer and your local network",
                   "A self-signed certificate is trusted only when you say so, for that site alone"],
        glyph: 0xE774)

    static let catalog: [WindowsExtension] = [webPages]

    static func find(_ id: String) -> WindowsExtension? { catalog.first { $0.id == id } }

    /// Where Solanum's settings live: %APPDATA%\Solanum, or a folder of the test's own in a window test.
    static let configFolder: URL = AppSettings.folder
        ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("solanum-window-test-\(ProcessInfo.processInfo.processIdentifier)")

    private static var file: URL { configFolder.appendingPathComponent("extensions.json") }
    private static var loaded = false
    private static var _installed: [String] = []
    private static var _pinned: [String] = []

    static var installed: [String] {
        if !loaded {
            loaded = true
            if let data = try? Data(contentsOf: file), let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                _installed = (j["installed"] as? [String] ?? []).filter { find($0) != nil }
                _pinned = ExtensionPins.pinned(installed: _installed, stored: j["pinned"] as? [String])
            }
        }
        return _installed
    }

    static func isInstalled(_ id: String) -> Bool { installed.contains(id) }

    /// The installed extensions whose icons the edge strip (or the status bar) shows, in the order they were installed,
    /// as on the Mac (Core's ExtensionPins).
    static var pinned: [String] {
        _ = installed
        return _pinned
    }

    static func isPinned(_ id: String) -> Bool { pinned.contains(id) }

    /// Pins `id` to the edge strip, or takes it off (it stays installed, and still listed by the Extensions button).
    static func setPinned(_ id: String, _ on: Bool) {
        guard isInstalled(id), on != isPinned(id) else { return }
        _pinned = ExtensionPins.setting(id, on, pinned: _pinned, installed: installed)
        save()
    }

    /// Newly installed, it's pinned to the edge strip too, as on the Mac.
    static func install(_ id: String) {
        guard find(id) != nil, !installed.contains(id) else { return }
        _installed.append(id)
        _pinned.append(id)
        save()
    }

    static func uninstall(_ id: String) {
        guard installed.contains(id) else { return }
        _installed.removeAll { $0 == id }
        _pinned.removeAll { $0 == id }
        save()
    }

    private static func save() {
        // Kept as the Mac keeps it, so a file synced between them reads the same.
        let j: [String: Any] = ["installed": _installed, "pinned": _pinned]
        if let data = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) {
            try? FileManager.default.createDirectory(at: configFolder, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        // Every window's edge strip and status bar follow (installed, pinned).
        TerminalWindow.allWindows.forEach { $0.agentsChanged() }
    }
}

/// The saved sites (WebSites, in Core), shared by every Web Pages page: the file, and what's remembered while Solanum
/// runs (the last site shown and each site's last address).
enum WebPagesStore {
    static var file: URL { WebSites.file(in: WindowsExtensions.configFolder) }

    private static var _sites: [WebSite]?
    static var sites: [WebSite] {
        if _sites == nil { _sites = WebSites.load(from: file) }
        return _sites ?? []
    }

    /// The site shown last, which a page opened without one shows.
    nonisolated(unsafe) static var lastSite: String?
    /// Where each site was last, by its id, so going back to it goes back there.
    nonisolated(unsafe) static var lastURL: [String: String] = [:]

    /// A saved site, or a page an agent opened by address (AgentPagesWindows.swift).
    static func site(_ id: String?) -> WebSite? { id.flatMap { id in sites.first { $0.id == id } ?? agentSites[id]?.site } }

    /// Saves them; a problem writing the file is the message, else nil.
    @discardableResult
    static func update(_ change: (inout [WebSite]) -> Void) -> String? {
        var all = sites
        change(&all)
        _sites = all
        var problem: String?
        do { try WebSites.save(all, to: file) } catch { problem = "Couldn't save your sites (\(error.localizedDescription))." }
        WebPagesPanel.sitesChanged()
        // A site pinned or unpinned, renamed or removed: the edge strip's and the status bar's icons follow.
        TerminalWindow.allWindows.forEach { $0.agentsChanged() }
        return problem
    }

    /// For tests: reads the file again.
    static func reload() { _sites = nil }
}

// The window's side of Web Pages: opening its page (TerminalWindow.showWebPages), wiring it to the window, and
// placing the pages after each frame.
extension TerminalWindow {
    func wireWebPages(_ panel: WebPagesPanel) {
        panel.invalidate = { [weak self] in self?.invalidateForWebPages() }
        panel.showMenu = { [weak self] items, x, y in self?.showMenuForWebPages(items, x: x, y: y) }
        panel.askText = { [weak self] placeholder, text, live in self?.askForWebPages(placeholder: placeholder, text: text, live: live) }
        panel.ask = { [weak self] question in self?.ask(question) }
        panel.copy = { [weak self, weak panel] text in panel.flatMap { self?.owner(of: $0) }?.setClipboard(text) }
        panel.openInBrowser = { [weak self] url in self?.onOpenURL(url) }
        panel.shortcut = { [weak self] key, shift, ctrl, alt in self?.keyDown(key, shift: shift, ctrl: ctrl, alt: alt) ?? false }
        panel.tookKeyboard = { [weak self, weak panel] in
            // Clicked into: its tab, and its page, have the keyboard.
            guard let self, let panel, let pane = self.owner(of: panel) else { return }
            // Not a click: a page in a tab that's been left since it was given the keyboard (it says so a moment late, and again
            // when what it shows is replaced), or whose terminal was clicked meanwhile. The next frame takes it back.
            let seen = self.visiblePanes.contains { $0 === pane } && pane.editors.indices.contains(pane.activeEditor) && pane.editors[pane.activeEditor].panel === panel
            if !seen || (panel.wasGivenKeyboard && !(pane === self.activePane && pane.editorFocused)) { return self.invalidateForWebPages() }
            if pane !== self.activePane, let i = self.panes.firstIndex(where: { $0 === pane }) { self.selectTab(i) }
            if let i = pane.editors.firstIndex(where: { $0.panel === panel }) { pane.activeEditor = i }
            self.setEditorFocus(true, in: pane)
        }
    }

    /// After a whole frame: each Web Pages page shown where it was drawn, or hidden (see WebPagesPanel.placeAll).
    func placeWebPages(visible: [TerminalPane], overlaid: Bool) {
        let active = activePane
        WebPagesPanel.placeAll(in: panes, overlaid: overlaid) { pane in
            visible.contains { $0 === pane } && pane === active && pane.editorFocused
        }
    }

    /// The palette's Web commands, once Web Pages is installed: "Web: Open <site>" for each site, and "Web: Add Site…".
    func webPagesPaletteItems() -> [PaletteItem] {
        guard WindowsExtensions.isInstalled(WindowsExtensions.webPages.id) else { return [] }
        var items = WebPagesStore.sites.map { site in
            PaletteItem(title: "Web: Open \(site.name)", category: site.url) { [weak self] in self?.showWebPages(site: site.id) }
        }
        items.append(PaletteItem(title: "Web: Add Site\u{2026}", category: "Web Pages") { [weak self] in
            guard let self else { return }
            self.showWebPages()
            (self.activePane.panel as? WebPagesPanel)?.addSite()
        })
        return items
    }

    /// The status bar's Extensions menu, as the Mac's: each installed extension with its icon, opening its page in a new
    /// tab, above that tab's terminal (the Mac's openExtensionInNewTab).
    func installedExtensionItems() -> [MenuItem] {
        WindowsExtensions.installed.compactMap(WindowsExtensions.find).map { ext in
            var item = MenuItem(title: ext.name) { [weak self] in self?.openExtensionInNewTab(ext.id) }
            item.picture = { canvas, r in ExtensionIconWindows.draw(ext.id, on: canvas, in: r) }
            return item
        }
    }

    /// The edge strip's Extensions popover's rows (TerminalWindow.openExtensionsPopover), as the Mac's: the installed
    /// extensions, then under "Site shortcuts" the pinned sites listed when it opened (`sites`), each with its icon and
    /// "pinned" while it is. With site shortcuts the extensions have a heading of their own too.
    func extensionsPopoverRows(sites: [String]) -> [MenuItem] {
        let exts = WindowsExtensions.catalog.filter { WindowsExtensions.isInstalled($0.id) }
        let shown = WebPagesStore.sites.filter { sites.contains($0.id) }
        guard !exts.isEmpty || !shown.isEmpty else { return [.header("No extensions installed")] }
        var out: [MenuItem] = shown.isEmpty ? [] : [.header("Extensions")]
        for ext in exts {
            let id = "ext.\(ext.id)", pinned = WindowsExtensions.isPinned(ext.id)
            var row = MenuItem(title: ext.name, detail: pinned ? "pinned" : nil) { [weak self] in self?.openTile(id, here: false) }
            row.ctrlRun = { [weak self] in self?.openTile(id, here: true) }
            row.secondaryRun = { WindowsExtensions.setPinned(ext.id, !pinned) }
            row.picture = { canvas, r in ExtensionIconWindows.draw(ext.id, on: canvas, in: r) }
            out.append(row)
        }
        if !shown.isEmpty { out.append(.header("Site shortcuts")) }
        for site in shown {
            let id = "site.\(site.id)"
            var row = MenuItem(title: site.name, detail: site.pinned ? "pinned" : nil) { [weak self] in self?.openTile(id, here: false) }
            row.ctrlRun = { [weak self] in self?.openTile(id, here: true) }
            row.secondaryRun = { WebShortcuts.setPinned(site.id, !site.pinned) }
            row.picture = { canvas, r in WebShortcuts.draw(site, on: canvas, in: r) }
            out.append(row)
        }
        return out
    }

    /// An extension's page above the active tab's terminal, as the marketplace's Open shows it on the Mac.
    func showExtension(_ id: String) {
        if id == WindowsExtensions.webPages.id { showWebPages() }
    }

    /// An installed extension's page in a new tab (in the active tab's folder), above its terminal, as the Mac's status
    /// bar Extensions menu opens it.
    func openExtensionInNewTab(_ id: String) {
        guard WindowsExtensions.isInstalled(id), id == WindowsExtensions.webPages.id else { return }
        newTab()
        showWebPages(in: activePane)
    }

    /// Closes an extension's pages in every tab, as uninstalling it does.
    func closeExtensionPages(_ id: String) {
        for pane in panes {
            for item in pane.editors where item.key == id { closeEditor(item.panel, in: pane) }
        }
    }
}
