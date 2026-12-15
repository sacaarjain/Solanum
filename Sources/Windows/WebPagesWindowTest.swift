import Foundation
import WinSDK

/// The window test's Web Pages steps (WindowSelfTest runs them as its "web" section): installing it from Extensions,
/// adding a site in its dialog, the site loading from a server the test runs on 127.0.0.1, a download, a site that
/// can't be reached, plain http to a public address refused, an untrusted certificate trusted for its site alone, the
/// page hiding under the palette, and closing. Without WebView2's runtime the page says so, and the steps that need a
/// page check that instead.
func webPagesWindowTest(window: TerminalWindow, pane: TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("web: " + name, action, done)) }
    func snapshot(_ name: String) -> Bool { snapshots.map { window.saveSnapshot(to: $0 + "\\" + name) } ?? true }
    func key(_ k: Int32, ctrl: Bool = false, shift: Bool = false) { _ = window.keyDown(k, shift: shift, ctrl: ctrl, alt: false) }

    let scratch = NSTemporaryDirectory() + "solanum-web-test-\(ProcessInfo.processInfo.processIdentifier)"
    let downloads = scratch + "\\Downloads"
    try? FileManager.default.createDirectory(atPath: downloads, withIntermediateDirectories: true)
    _ = SetEnvironmentVariableW(wide("SOLANUM_DOWNLOADS"), wide(downloads))
    WebPagesPanel.userDataOverride = scratch + "\\WebView2"
    let runtime = WebPagesView.runtimeVersion
    print("WebView2 runtime: \(runtime ?? "not installed")")

    let html = """
        <!doctype html><html><head><title>Solanum web test</title></head>
        <body style="font-family: Segoe UI, sans-serif; margin: 32px; background: #fdf6e3; color: #222">
        <h1 style="color: #b5452c">Solanum web test</h1><p>A page served by the window test, on this computer only.</p>
        <p><input type="file" multiple></p><p><a href="/download">Download report.txt</a></p></body></html>
        """
    let server = WebPagesTestServer(replies: [
        "/": .init(type: "text/html; charset=utf-8", body: html),
        "/download": .init(type: "text/plain", body: "hello from solanum\n", attachment: "report.txt"),
    ])
    // A port nothing listens on: one the server had, closed again.
    let closed = WebPagesTestServer(replies: [:])
    let closedPort = closed?.port ?? 9
    closed?.stop()
    // Open puts the page in a tab of its own (as on the Mac): the tab it's in.
    var page: TerminalPane = pane
    var web: WebPagesPanel? { page.panel as? WebPagesPanel }
    var captured: Int32?

    step("a server to load from", done: { server != nil })
    step("Install from Extensions, then Open", {
        window.showExtensions()
        (pane.panel as? ExtensionsPanel)?.press("install:" + WindowsExtensions.webPages.id)
        (pane.panel as? ExtensionsPanel)?.press("open:" + WindowsExtensions.webPages.id)
        page = window.activePane
    }, done: { page !== pane && web != nil && WindowsExtensions.isInstalled("web-pages") && web?.state == .empty && !page.showsTerminal })
    step("with no sites, it says how to add one", done: { snapshot("web-empty.png") })
    step("Extensions lists it as installed", done: { window.installedExtensionItems().map(\.title) == ["Web Pages"] })

    // Adding a site: its name and its address, in the Mac's dialog (a Sheet; SheetsWindowTest.swift tries it further).
    func problems() -> [String] {
        window.redrawNowForTest()
        return window.sheet?.testErrors ?? []
    }
    step("Add Site opens its dialog, the keyboard in Name", { web?.press("add") }, done: { web?.siteSheetForTest?.focused == 0 })
    step("a name", { window.typeIntoWindow("Test page") }, done: { web?.siteSheetForTest?.name == "Test page" })
    step("Tab goes to its address", { key(Win.VK_TAB) }, done: { web?.siteSheetForTest?.focused == 1 })
    step("a public http address is refused under it", { window.typeIntoWindow("http://203.0.113.5/") },
         done: { web?.siteSheetForTest?.address == "http://203.0.113.5/" && problems().count == 1 })
    step("a local one is taken", {
        for _ in 0..<40 { key(Win.VK_BACK) }
        window.typeIntoWindow(server?.url ?? "")
    }, done: { web?.siteSheetForTest?.address == server?.url && problems().isEmpty })
    step("Enter saves it and shows it", { key(Win.VK_RETURN) }, done: {
        window.sheet == nil && WebPagesStore.sites.map(\.name) == ["Test page"] && web?.site?.name == "Test page"
            && FileManager.default.fileExists(atPath: WebPagesStore.file.path)
    })
    step("the palette offers it", { key(0x50, ctrl: true, shift: true); window.typeIntoWindow("web: open test") },
         done: { window.paletteSelection?.title == "Web: Open Test page" })
    step("(the palette closes)", { key(Win.VK_ESCAPE) }, done: { !window.isPaletteOpen })

    guard runtime != nil else {
        step("without WebView2, the page says so", done: { web?.state == .noRuntime && snapshot("web-no-runtime.png") })
        step("closes", {
            if let i = window.panes.firstIndex(where: { $0 === page }) { window.closeTab(i) }
            if let ext = pane.editors.first(where: { $0.panel is ExtensionsPanel })?.panel { window.closeEditor(ext, in: pane) }
        }, done: { pane.editors.isEmpty && !pane.editorFocused })
        return steps
    }
    step("the site loads", done: { web?.state == .page && web?.title == "Solanum web test" && web?.webShown == true })
    step("its picture", {
        captured = nil
        let dir = snapshots ?? scratch
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        web?.capture(to: dir + "\\web-page.png") { captured = $0 }
    }, done: { captured == 0 && snapshot("web.png") })
    step("the address shows", done: { web?.address.hasPrefix(server?.url ?? "-") == true })
    step("hidden under the palette", { key(0x50, ctrl: true, shift: true) }, done: { window.isPaletteOpen && web?.webShown == false })
    step("and back after", { key(Win.VK_ESCAPE) }, done: { !window.isPaletteOpen && web?.webShown == true })
    var editorsBefore = 0
    step("a file dropped on the page is left to it", {
        editorsBefore = page.editors.count
        let file = scratch + "\\dropped.txt"
        FileManager.default.createFile(atPath: file, contents: Data("dropped".utf8))
        if let r = web?.webArea { window.dropFilesForTest([file], atX: r.x + r.width / 2, y: r.y + r.height / 2) }
    }, done: { page.editors.count == editorsBefore && web != nil && web?.webShown == true && !page.visibleText.contains("dropped.txt") })
    step("kept with the tab", done: { window.savedPagesForTest(of: window.activeIndex).contains("web-pages") })

    // A download goes to Downloads, under its own name, with a note that shows it.
    step("a download saves to Downloads", { web?.navigateForTest((server?.url ?? "") + "download") }, done: {
        guard let path = web?.lastDownload, let data = FileManager.default.contents(atPath: path) else { return false }
        return path.lowercased() == (downloads + "\\report.txt").lowercased() && String(decoding: data, as: UTF8.self) == "hello from solanum\n"
            && web?.note?.text == "Saved report.txt to Downloads"
    })
    step("a second one gets a name of its own", { web?.navigateForTest((server?.url ?? "") + "download") }, done: {
        web?.lastDownload?.lowercased() == (downloads + "\\report (2).txt").lowercased() && FileManager.default.fileExists(atPath: web?.lastDownload ?? "")
    })
    step("with its note, the page staying", done: { web?.state == .page && web?.webShown == true && snapshot("web-download.png") })

    // Plain http to a public address isn't loaded (stopped before it connects).
    step("plain http to a public address is refused", { web?.navigateForTest("http://203.0.113.5/") }, done: {
        if case .insecure = web?.state { return web?.webShown == false && (server?.asked.count ?? 0) >= 1 }
        return false
    })
    step("its page", done: { snapshot("web-refused.png") })
    step("Retry goes back to the site, not the download", { web?.press("msg:retry") }, done: {
        web?.state == .page && web?.webShown == true && web?.title == "Solanum web test"
            && !FileManager.default.fileExists(atPath: downloads + "\\report (3).txt")
    })

    // A certificate the system doesn't trust: refused, shown, and trusted for this site's host and port only.
    let certificate: [UInt8] = Array("a self-signed certificate".utf8), other: [UInt8] = Array("another one".utf8)
    let secure = "https://127.0.0.1:8443/"
    step("an untrusted certificate is refused", {
        _ = web?.certificateForTest(secure, der: certificate)
        web?.finishedForTest(ok: false, error: 5)
    }, done: {
        if case .untrusted(let fingerprint, "127.0.0.1", 8443) = web?.state { return fingerprint == WebSites.fingerprint(certificate) }
        return false
    })
    step("and its fingerprint shown", done: { snapshot("web-untrusted.png") })
    step("Trust pins it for this site", { web?.press("msg:trust") }, done: {
        let site = WebPagesStore.sites.first
        return site?.trusts(WebSites.fingerprint(certificate), host: "127.0.0.1", port: 8443) == true && web?.certificateForTest(secure, der: certificate) == true
    })
    step("not another certificate there, nor the same one elsewhere", done: {
        web?.certificateForTest(secure, der: other) == false && web?.certificateForTest("https://127.0.0.1:8444/", der: certificate) == false
    })
    step("(back to the page)", { web?.press("msg:retry") }, done: { web?.state == .page })
    var traced = ""
    func trace() -> Bool {
        let now = "state \(String(describing: web?.state)), ready \(web?.isReady ?? false), shown \(web?.webShown ?? false), title '\(web?.title ?? "")', at \(web?.address ?? "")"
        if now != traced { traced = now; print("    web: \(now)") }
        return true
    }
    step("another site at the same address opens in a page of its own", {
        WebPagesStore.update { $0.append(WebSite(name: "Same place", url: server?.url ?? "")) }
        if let id = WebPagesStore.sites.last?.id { window.showWebPages(site: id) }
    }, done: { trace() && web?.site?.name == "Same place" && web?.state == .page && web?.isReady == true })
    step("and loads", done: { trace() && web?.title == "Solanum web test" && web?.webShown == true })
    step("without the first site's trust", done: { snapshot("web-same-place.png") && web?.certificateForTest(secure, der: certificate) == false })
    // A site that doesn't answer.
    step("a site that can't be reached", {
        WebPagesStore.update { $0.append(WebSite(name: "Nowhere", url: "http://127.0.0.1:\(closedPort)/")) }
        if let id = WebPagesStore.sites.last?.id { window.showWebPages(site: id) }
    }, done: { web?.state == .unreachable && web?.webShown == false })
    step("says so, with Retry", done: { snapshot("web-unreachable.png") })
    step("its chip goes back to the first", { web?.press("site:" + (WebPagesStore.sites.first?.id ?? "")) },
         done: { web?.state == .page && web?.site?.name == "Test page" && web?.title == "Solanum web test" })
    step("closes with its tab", { if let i = window.panes.firstIndex(where: { $0 === page }) { window.closeTab(i) } },
         done: { !window.panes.contains { $0 === page } })
    step("(the server stops, and Extensions closes)", {
        server?.stop()
        if let ext = pane.editors.first(where: { $0.panel is ExtensionsPanel })?.panel { window.closeEditor(ext, in: pane) }
    }, done: { pane.editors.isEmpty && !pane.editorFocused })
    return steps
}
