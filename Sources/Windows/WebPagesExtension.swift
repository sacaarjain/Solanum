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

    static var installed: [String] {
        if !loaded {
            loaded = true
            if let data = try? Data(contentsOf: file), let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                _installed = (j["installed"] as? [String] ?? []).filter { find($0) != nil }
            }
        }
        return _installed
    }

    static func isInstalled(_ id: String) -> Bool { installed.contains(id) }

    static func install(_ id: String) {
        guard find(id) != nil, !installed.contains(id) else { return }
        _installed.append(id)
        save()
    }

    static func uninstall(_ id: String) {
        guard installed.contains(id) else { return }
        _installed.removeAll { $0 == id }
        save()
    }

    private static func save() {
        // Kept as the Mac keeps it, so a file synced between them reads the same.
        let j: [String: Any] = ["installed": _installed]
        if let data = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) {
            try? FileManager.default.createDirectory(at: configFolder, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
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

    /// The status bar's Extensions menu: each installed extension, opening its page.
    func installedExtensionItems() -> [MenuItem] {
        WindowsExtensions.installed.compactMap(WindowsExtensions.find).map { ext in
            MenuItem(title: ext.name, icon: ext.glyph) { [weak self] in self?.showExtension(ext.id) }
        }
    }

    func showExtension(_ id: String) {
        if id == WindowsExtensions.webPages.id { showWebPages() }
    }

    /// Closes an extension's pages in every tab, as uninstalling it does.
    func closeExtensionPages(_ id: String) {
        for pane in panes {
            for item in pane.editors where item.key == id { closeEditor(item.panel, in: pane) }
        }
    }
}
