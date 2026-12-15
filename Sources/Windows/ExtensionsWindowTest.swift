import Foundation
import WinSDK

/// The window test's "extensions:" steps (WindowSelfTest runs them before Web Pages', which starts with it not
/// installed, and they leave it so): the marketplace laid out as the Mac's, Web Pages picked and shown in full beside
/// the list with its icon (the Mac's blue tile and white globe); Install moving it to Installed and staying on the page,
/// with Open and Uninstall; Open showing its page; Uninstall closing that page and putting it back in the Marketplace.
func extensionsWindowTest(window: TerminalWindow, pane: TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("extensions: " + name, action, done)) }
    func snapshot(_ name: String) -> Bool {
        window.redrawNowForTest()
        return snapshots.map { window.saveSnapshot(to: $0 + "\\" + name) } ?? true
    }
    let id = WindowsExtensions.webPages.id
    var page: ExtensionsPanel? { pane.panel as? ExtensionsPanel }
    /// What the page drew last, drawn now.
    func drawn() -> [String] {
        window.redrawNowForTest()
        return page?.buttonsForTest ?? []
    }
    var fraction: Float = 0

    step("the page opens on Web Pages, offered in the Marketplace", {
        WindowsExtensions.uninstall(id)
        fraction = pane.editorFraction
        // Most of the column, so its details show as well as the list.
        pane.editorFraction = 0.9
        window.showExtensions()
    }, done: {
        guard let page, page.selected == id, !page.showsThemes else { return false }
        let b = drawn()
        return b.contains("card:" + id) && b.filter { $0 == "install:" + id }.count == 2 && !b.contains("open:" + id)
            && snapshot("extensions-marketplace.png")
    })
    step("Install: it moves to Installed, and the page stays, with Open and Uninstall", { page?.press("install:" + id) }, done: {
        guard WindowsExtensions.isInstalled(id), let page, page.messageForTest(id) != nil else { return false }
        let b = drawn()
        return b.contains("open:" + id) && b.contains("uninstall:" + id) && !b.contains("install:" + id)
            && snapshot("extensions-installed.png")
    })
    // Open puts it in a tab of its own beside this one, the page alone (as its icon on the edge strip does).
    step("Open shows its page, in a tab of its own", { page?.press("open:" + id) }, done: {
        window.activePane !== pane && window.activePane.panel is WebPagesPanel && !window.activePane.showsTerminal
    })
    step("back to Extensions", { if let i = window.panes.firstIndex(where: { $0 === pane }) { window.selectTab(i) } },
         done: { page != nil && window.activePane === pane })
    step("Uninstall closes its page, and it's back in the Marketplace", { page?.press("uninstall:" + id) }, done: {
        guard !WindowsExtensions.isInstalled(id), !window.panes.contains(where: { $0.editors.contains { $0.key == id } }), page?.messageForTest(id) == nil else { return false }
        let b = drawn()
        return b.contains("install:" + id) && !b.contains("uninstall:" + id) && snapshot("extensions-uninstalled.png")
    })
    step("closes", {
        if let page { window.closeEditor(page, in: pane) }
        pane.editorFraction = fraction
    }, done: { pane.editors.isEmpty && !pane.editorFocused })
    return steps
}
