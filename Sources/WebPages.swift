import AppKit
import WebKit

// The Web Pages extension: sites the user saves by name and address, each opened in a page above the terminal
// (WebPagesPage.swift). The sites and the rules they're held to (plain http only on the local network, a certificate
// trusted only for its own site) are Core's (Core/WebSites.swift), shared with Windows; this file keeps them for the
// Mac, puts them in the command palette, and gives snapshot runs their actions.

extension Notification.Name {
    static let solanumWebSitesChanged = Notification.Name("SolanumWebSitesChanged")
    /// A pinned site's icon was fetched: its shortcut is drawn again.
    static let solanumWebShortcutIconChanged = Notification.Name("SolanumWebShortcutIconChanged")
}

enum WebPagesExtension {
    static let id = "web-pages"

    static let info = SolanumExtension(
        id: id,
        name: "Web Pages",
        pageTitle: "Web",
        publisher: "Solanum",
        version: "1.0.0",
        summary: "Open the web apps you use beside your terminal: a NAS, a router, a file drop or a dashboard, saved by name.",
        categories: ["Web", "Network"],
        features: [
            "Save sites by name and address, and switch between them from a bar of chips above the page.",
            "Plain http:// works for addresses on your own network (192.168.x.x, 10.x.x.x, name.local); everything else needs https://.",
            "A self-signed certificate is never accepted silently: you see its SHA-256 fingerprint and trust that exact certificate for that site only.",
            "Upload files with the page's own buttons or by dragging them onto it; downloads go to your Downloads folder.",
            "Off the network? A clear “Can't reach” page with Retry, not a blank one.",
            "Command palette: “Web: Open <site>” for each site and “Web: Add Site…”.",
        ],
        mcpServer: nil,
        tools: [],
        notes: [
            "Your sites, and the certificates you trust for them, are kept in ~/.config/solanum/extensions/web-pages/sites.json.",
            "Each site keeps its own cookies and site data, so you stay signed in between launches; removing a site clears them.",
        ],
        drawIcon: drawIcon,
        makePage: { WebPagesView() })

    /// A globe on a blue tile.
    static func drawIcon(_ r: NSRect) {
        let tile = NSBezierPath(roundedRect: r, xRadius: r.width * 0.22, yRadius: r.width * 0.22)
        NSGradient(starting: NSColor(srgbRed: 0.25, green: 0.56, blue: 0.96, alpha: 1), ending: NSColor(srgbRed: 0.10, green: 0.33, blue: 0.78, alpha: 1))?
            .draw(in: tile, angle: -90)
        let s = r.width * 0.64
        let g = NSRect(x: r.midX - s / 2, y: r.midY - s / 2, width: s, height: s)
        NSColor.white.withAlphaComponent(0.95).setStroke()
        let lw = max(0.8, r.width * 0.055)
        let ring = NSBezierPath(ovalIn: g)
        ring.lineWidth = lw
        ring.stroke()
        let meridian = NSBezierPath(ovalIn: g.insetBy(dx: s * 0.27, dy: 0))
        meridian.lineWidth = lw
        meridian.stroke()
        let lines = NSBezierPath()
        lines.lineWidth = lw
        lines.move(to: NSPoint(x: g.minX, y: g.midY)); lines.line(to: NSPoint(x: g.maxX, y: g.midY))
        lines.move(to: NSPoint(x: g.midX, y: g.minY)); lines.line(to: NSPoint(x: g.midX, y: g.maxY))
        for f: CGFloat in [0.22, 0.78] {
            let y = g.minY + s * f, half = s * 0.42
            lines.move(to: NSPoint(x: g.midX - half, y: y)); lines.line(to: NSPoint(x: g.midX + half, y: y))
        }
        lines.stroke()
    }

    // MARK: Opening

    /// The page above the focused tab's terminal (opened there if need be), on this site.
    @discardableResult
    static func open(siteId: String?, in tab: TabSession? = nil, focus: Bool = true) -> WebPagesView? {
        if !Extensions.isInstalled(id) { Extensions.install(id) }
        // A page made now starts on this site, rather than on the one last shown and then moving.
        if let siteId, WebSiteStore.shared.site(siteId) != nil { WebSiteStore.shared.lastSite = siteId }
        guard let page = Extensions.showPage(id, in: tab, focus: focus)?.pageView as? WebPagesView else { return nil }
        if let siteId { page.select(siteId) }
        return page
    }

    /// "Web: Open <site>" for each site and "Web: Add Site…", while the extension's installed.
    static func paletteItems() -> [CommandPalette.Item] {
        guard Extensions.isInstalled(id) else { return [] }
        var out = WebSiteStore.shared.sites.map { site in
            CommandPalette.Item(title: "Web: Open \(site.name)", path: site.url, shortcut: "") { open(siteId: site.id) }
        }
        out.append(CommandPalette.Item(title: "Web: Add Site…", path: "Web Pages", shortcut: "") { open(siteId: nil)?.showAddSheet() })
        return out
    }
}

// MARK: Extension shortcuts

/// Sites saved as extension shortcuts: each has an icon of its own with the installed extensions' (the edge strip's),
/// its favicon, fetched once through its page and kept in the extension's config folder, or with none, its name's first
/// letter on a square in the theme's accent.
enum WebShortcuts {
    /// `<config folder>/extensions/web-pages/icons`: `<site id>.icon` holds the favicon as the site served it, and
    /// `<site id>.none` says the site has none (so it isn't asked again).
    static var iconsDir: URL { WebSites.file(in: Config.shared.dir).deletingLastPathComponent().appendingPathComponent("icons") }
    private static func iconFile(_ id: String) -> URL { iconsDir.appendingPathComponent(WebSiteStore.dataIdentifier(id).uuidString + ".icon") }
    private static func noneFile(_ id: String) -> URL { iconsDir.appendingPathComponent(WebSiteStore.dataIdentifier(id).uuidString + ".none") }

    /// The pinned sites, in the user's order.
    static var pinned: [WebSite] { WebSiteStore.shared.sites.filter(\.pinned) }

    /// The favicons read so far, by site id (nil: it has none, or none yet).
    private static var images: [String: NSImage?] = [:]
    private static var fetching: Set<String> = []

    static func image(for id: String) -> NSImage? {
        if let known = images[id] { return known }
        let img = NSImage(contentsOf: iconFile(id)).flatMap { $0.isValid && $0.size.width > 0 ? $0 : nil }
        images[id] = img
        return img
    }

    /// Whether it's been looked for: found, or found to be missing.
    static func fetched(_ id: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: iconFile(id).path) || fm.fileExists(atPath: noneFile(id).path)
    }

    /// A site's shortcut icon in `r`: its favicon, else its first letter on the accent.
    static func draw(_ site: WebSite, in r: NSRect, theme th: Theme) {
        if let img = image(for: site.id) {
            NSGraphicsContext.current?.imageInterpolation = .high
            img.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        let accent = th.accent.usingColorSpace(.sRGB) ?? th.accent
        accent.setFill()
        NSBezierPath(roundedRect: r, xRadius: r.width * 0.24, yRadius: r.width * 0.24).fill()
        let lum = 0.299 * accent.redComponent + 0.587 * accent.greenComponent + 0.114 * accent.blueComponent
        let letter = site.name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?"
        let font = NSFont.systemFont(ofSize: r.height * 0.68, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: lum > 0.62 ? NSColor.black.withAlphaComponent(0.8) : NSColor.white]
        let size = (letter as NSString).size(withAttributes: attrs)
        (letter as NSString).draw(at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2), withAttributes: attrs)
    }

    /// Looks for the site's favicon in its loaded page (its `<link rel=icon>`, else /favicon.ico), fetched by the page
    /// itself so it comes over the same connection the page trusts, and keeps the first one that's a picture. Once per
    /// site: after that the file (or its absence) stands.
    static func fetchIfNeeded(_ site: WebSite, from web: WKWebView) {
        guard site.pinned, !fetched(site.id), !fetching.contains(site.id), web.url != nil, !web.isLoading else { return }
        fetching.insert(site.id)
        let js = """
        const links = [...document.querySelectorAll('link[rel~="icon" i], link[rel="shortcut icon" i], link[rel="apple-touch-icon" i]')]
          .filter(l => l.href).sort((a, b) => (a.rel.toLowerCase().includes('apple') ? 1 : 0) - (b.rel.toLowerCase().includes('apple') ? 1 : 0));
        const urls = [...links.map(l => l.href), new URL('/favicon.ico', location.href).href];
        const out = [];
        for (const u of [...new Set(urls)].slice(0, 4)) {
          try {
            const r = await fetch(u, { credentials: 'include' });
            if (!r.ok) continue;
            const b = new Uint8Array(await r.arrayBuffer());
            if (!b.length || b.length > 1048576) continue;
            let s = '';
            for (let i = 0; i < b.length; i += 32768) s += String.fromCharCode.apply(null, b.subarray(i, i + 32768));
            out.push(btoa(s));
          } catch (e) {}
        }
        return out;
        """
        web.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { result in
            fetching.remove(site.id)
            guard case .success(let value) = result else { return }
            let found = ((value as? [Any]) ?? []).compactMap { ($0 as? String).flatMap { Data(base64Encoded: $0) } }
                .first { NSImage(data: $0).map { $0.isValid && $0.size.width > 0 } == true }
            try? FileManager.default.createDirectory(at: iconsDir, withIntermediateDirectories: true)
            if let found { try? found.write(to: iconFile(site.id), options: .atomic) } else { try? Data().write(to: noneFile(site.id)) }
            images[site.id] = nil
            if Headless.active { FileHandle.standardError.write("web: shortcut icon for \(site.name): \(found.map { "\($0.count) bytes" } ?? "none")\n".data(using: .utf8)!) }
            NotificationCenter.default.post(name: .solanumWebShortcutIconChanged, object: nil)
        }
    }

    /// Saves a site as a shortcut, or takes it away.
    static func setPinned(_ id: String, _ pinned: Bool) {
        guard var site = WebSiteStore.shared.site(id), site.pinned != pinned else { return }
        site.pinned = pinned
        WebSiteStore.shared.update(site)
    }

    /// A removed site's icon goes with it.
    static func forget(_ id: String) {
        try? FileManager.default.removeItem(at: iconFile(id))
        try? FileManager.default.removeItem(at: noneFile(id))
        images[id] = nil
    }

    /// Opens the site's page: in a new tab beside the window's active one (in its folder), or, `here`, in the active tab.
    static func open(_ siteId: String, in wc: TerminalWindowController?, here: Bool) {
        guard let wc else { return }
        let tab = here ? wc.activeTab : wc.openTabBeside()
        WebPagesExtension.open(siteId: siteId, in: tab)
        // A tab of its own: the page alone, its terminal closed until asked for.
        if !here { tab?.hideTerminal() }
    }
}

// MARK: The saved sites

/// The sites, read once from the config folder and written back on every change; every page and the palette follow.
final class WebSiteStore {
    static let shared = WebSiteStore()
    private(set) var sites: [WebSite]
    private let file = WebSites.file(in: Config.shared.dir)

    /// Within this run of Solanum: the site last shown, and where each site was last (a page opened again goes back
    /// there).
    var lastSite: String?
    var lastURL: [String: URL] = [:]

    private init() { sites = WebSites.load(from: file) }

    func site(_ id: String?) -> WebSite? { sites.first { $0.id == id } ?? agentSites[id ?? ""]?.site }

    // MARK: Agents' pages

    /// Pages agents opened by address (open_page, AgentPages.swift): sites of their own, kept in memory only and never
    /// in the bar's chips, each with its agent's pane, whose own website data store it uses.
    private(set) var agentSites: [String: (site: WebSite, pane: String)] = [:]
    /// An agent's website data, by its pane: in memory only, apart from every saved site's, and gone when Solanum quits.
    private var agentStores: [String: WKWebsiteDataStore] = [:]

    func isAgentSite(_ id: String?) -> Bool { agentSites[id ?? ""] != nil }

    /// A site for an address an agent opened: named for its host (and port).
    func addAgentSite(_ url: URL, pane: String) -> WebSite {
        let host = WebSites.host(of: url) ?? url.absoluteString
        let port = url.port.map { ":\($0)" } ?? ""
        let site = WebSite(id: "agent-" + UUID().uuidString, name: host + port, url: url.absoluteString)
        agentSites[site.id] = (site, pane)
        return site
    }

    func removeAgentSite(_ id: String) {
        agentSites[id] = nil
        lastURL[id] = nil
    }

    /// The website data store a site's page uses: an agent's own for its pages, else the site's (dataStore(for:)).
    func dataStore(for site: WebSite) -> WKWebsiteDataStore {
        guard let pane = agentSites[site.id]?.pane else { return Self.dataStore(for: site.id) }
        if let s = agentStores[pane] { return s }
        let s = WKWebsiteDataStore.nonPersistent()
        agentStores[pane] = s
        return s
    }

    /// Whether the certificate with this SHA-256 is trusted for this site at this host and port: one the user trusted
    /// for it, or, for an agent's page, one the user trusted for that host and port on any of their saved sites.
    func trusts(_ site: WebSite, _ fingerprint: String, host: String, port: Int) -> Bool {
        if site.trusts(fingerprint, host: host, port: port) { return true }
        return isAgentSite(site.id) && sites.contains { $0.trusts(fingerprint, host: host, port: port) }
    }

    func add(_ site: WebSite) { sites.append(site); save() }

    func update(_ site: WebSite) {
        guard let i = sites.firstIndex(where: { $0.id == site.id }) else { return }
        sites[i] = site
        save()
    }

    func remove(_ id: String) {
        sites.removeAll { $0.id == id }
        lastURL[id] = nil
        if lastSite == id { lastSite = nil }
        WebShortcuts.forget(id)
        save()
        // Its cookies and cache go too, once its web views have (the pages drop them on the notice `save` posts).
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Self.forgetData(of: id) }
    }

    /// A site's own website data: kept by macOS for Solanum under an identifier made from the site's id (in a snapshot
    /// run, kept in memory only, so tests never touch yours).
    static func dataStore(for siteId: String) -> WKWebsiteDataStore {
        Headless.active ? .nonPersistent() : WKWebsiteDataStore(forIdentifier: dataIdentifier(siteId))
    }

    private static func forgetData(of siteId: String) {
        guard !Headless.active else { return }
        WKWebsiteDataStore.remove(forIdentifier: dataIdentifier(siteId)) { _ in }
    }

    /// The site's id when it's a UUID (as Solanum makes them), else one made from it.
    static func dataIdentifier(_ siteId: String) -> UUID {
        if let u = UUID(uuidString: siteId) { return u }
        let h = SHA256Hash.hash(Array(siteId.utf8))
        return UUID(uuid: (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8], h[9], h[10], h[11], h[12], h[13], h[14], h[15]))
    }

    private func save() {
        do { try WebSites.save(sites, to: file) } catch {
            ThemedAlertView.show("Couldn't save your sites", "Solanum couldn't write \(file.path): \(error.localizedDescription)")
        }
        NotificationCenter.default.post(name: .solanumWebSitesChanged, object: nil)
    }

    /// Where downloads go: the Downloads folder (a snapshot run's own folder, so tests never write into yours).
    static var downloadsDir: URL {
        if let d = ProcessInfo.processInfo.environment["SOLANUM_DOWNLOADS_DIR"], !d.isEmpty { return URL(fileURLWithPath: d) }
        if Headless.active { return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("solanum-downloads-\(getpid())") }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
    }
}

extension CommandPalette {
    static func webPagesItems() -> [Item] { WebPagesExtension.paletteItems() }
}

// MARK: Snapshot actions

/// web-open:<name>, web-add:<name>|<url>, print-web, and the rest listed in `run`, for snapshot runs (DevTools).
enum WebPagesDev {
    /// Files the next file picker answers with, in a headless run (which shows none): web-pick:<path>|<path>.
    static var pickedFiles: [URL]?

    static func run(_ action: String, in c: TerminalWindowController) {
        func say(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
        func page() -> WebPagesView? { Extensions.openPages(WebPagesExtension.id).first { $0.tab === c.activeTab }?.editor.pageView as? WebPagesView }
        let arg = action.firstIndex(of: ":").map { String(action[action.index(after: $0)...]) } ?? ""
        switch action.split(separator: ":", maxSplits: 1).first.map(String.init) ?? action {
        case "web-add":
            // web-add:<name>|<url> — saves a site, as the Add Site form would (its error printed if it can't).
            let parts = arg.split(separator: "|", maxSplits: 1).map(String.init)
            let p = WebPagesExtension.open(siteId: nil, in: c.activeTab, focus: false)
            switch p?.addSite(name: parts.first ?? "", address: parts.count > 1 ? parts[1] : "") {
            case .failure(let e)?: say("web-add: \(e.message)")
            case .success(let s)?: say("web-add: \(s.name) \(s.url)")
            case nil: say("web-add: no page")
            }
        case "web-open":
            // web-open:<name> — the page on that site (or, with no name, as it opens).
            let site = WebSiteStore.shared.sites.first { $0.name == arg }
            if !arg.isEmpty && site == nil { say("web-open: no site named \(arg)") }
            WebPagesExtension.open(siteId: site?.id, in: c.activeTab, focus: false)
        case "web-sheet": page()?.showAddSheet()
        case "web-sheet-set":
            // web-sheet-set:<name|address>=<text>
            let kv = arg.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { page()?.devSheetSet(kv[0], kv[1]) }
        case "web-sheet-submit": page()?.devSheetSubmit()
        case "web-menu": page()?.devSiteMenu(arg)
        case "web-trust": page()?.devTrust()
        case "web-retry": page()?.retry()
        case "web-back": page()?.goBack()
        case "web-reload": page()?.reload()
        case "web-pick": pickedFiles = arg.split(separator: "|").map { URL(fileURLWithPath: String($0)) }
        case "web-click":
            // web-click:<css selector> — clicks it in the page (as a user would, so a file input asks for files).
            page()?.devEval("document.querySelector(\(jsString(arg))).click(); 'clicked'")
        case "web-eval": page()?.devEval(arg)
        case "web-shot": page()?.refreshHeadlessShot()
        case "web-drop":
            // web-drop:<fx>:<fy>:<path>|<path> — files dragged onto the web view at that fraction of it and dropped,
            // through the web view's own drag handling (as a drag from Finder comes).
            let parts = arg.split(separator: ":", maxSplits: 2).map(String.init)
            guard parts.count == 3, let fx = Double(parts[0]), let fy = Double(parts[1]), let w = page()?.web else { return say("web-drop: no web view") }
            let files = parts[2].split(separator: "|").map { URL(fileURLWithPath: String($0)) }
            let pb = NSPasteboard(name: NSPasteboard.Name("solanum.dev.drop.\(getpid())"))
            pb.clearContents()
            pb.writeObjects(files as [NSURL])
            let at = w.convert(NSPoint(x: w.bounds.width * fx, y: w.bounds.height * (w.isFlipped ? fy : 1 - fy)), to: nil)
            let info = DevDrag(window: w.window, location: at, pasteboard: pb)
            let entered = w.draggingEntered(info)
            // WebKit answers a drag's updates from the page, a moment later: ask a few times, as moving the pointer does.
            _ = w.draggingUpdated(info)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                _ = w.draggingUpdated(info)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    let updated = w.draggingUpdated(info)
                    let ok = w.prepareForDragOperation(info) && w.performDragOperation(info)
                    w.concludeDragOperation(info)
                    say("web-drop: entered=\(entered.rawValue) updated=\(updated.rawValue) performed=\(ok)")
                }
            }
        case "print-web":
            guard let p = page() else { return say("web: no page in this tab") }
            say(p.devState)
        default: say("web: unknown action \(action)")
        }
    }

    static func jsString(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }
}

/// A drag as AppKit would hand it to a view, for web-drop.
private final class DevDrag: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    let draggingLocation: NSPoint
    let draggingPasteboard: NSPasteboard
    init(window: NSWindow?, location: NSPoint, pasteboard: NSPasteboard) {
        draggingDestinationWindow = window
        draggingLocation = location
        draggingPasteboard = pasteboard
    }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .generic, .link] }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 4242 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
