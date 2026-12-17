import AppKit
import WebKit

// The Web Pages extension's page: a bar of the saved sites (a chip each, "+ Add site…", and a site's right-click
// Rename / Remove / Copy Address / Open in Browser / Save as Extension Shortcut), then back / forward / reload / the
// shortcut's pin and the address, and under them the site itself in a WKWebView, one per site so each keeps its place
// while you switch.
//
// The rules (Core/WebSites.swift): plain http only to the local network, else a page saying so; an https certificate
// the system doesn't trust only when the user trusted that exact certificate (its SHA-256) for this site, else a page
// showing its fingerprint with "Trust this certificate for <site>". A site that doesn't answer gets "Can't reach
// <name>: are you on the network it's on?" with Retry. Files: the page's file inputs open a file picker, files dragged
// onto it go to the page as in a browser, and downloads are saved to Downloads with a note to reveal them.

final class WebPagesView: NSView, ExtensionPage, ExtensionPageTitled, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let bar = WebBar()
    private let notice = WebNotice()
    private lazy var noticeScroll = CanvasScroll(notice)
    private let toast = WebToast()
    private var sheet: WebSiteSheet?
    private var observers: [NSObjectProtocol] = []
    var onSubtitleChanged: (() -> Void)?

    /// A web view per site opened on this page, by site id.
    private var webs: [String: WKWebView] = [:]
    private var progress: [ObjectIdentifier: NSKeyValueObservation] = [:]
    /// The site shown.
    private(set) var current: String?
    /// What a site's page shows instead of the web view, when something's wrong.
    enum Problem {
        case trust(TrustAsk)
        case unreachable(URL, String)
        case refused(URL)
        case failed(URL, String)
    }
    struct TrustAsk {
        let url: URL
        let host: String
        let port: Int
        let fingerprint: String
        /// A different certificate was trusted here before.
        let changed: Bool
    }
    private(set) var problems: [String: Problem] = [:]
    /// Certificates turned away, by site and then origin, until the page that wanted them fails (then it's the trust page).
    private var refusedCerts: [String: [String: TrustAsk]] = [:]
    /// The address each site's main frame is on its way to.
    private var heading: [String: URL] = [:]
    /// Where each download is being saved.
    private var downloads: [ObjectIdentifier: URL] = [:]

    var store: WebSiteStore { .shared }
    var currentSite: WebSite? { store.site(current) }
    var web: WKWebView? { current.flatMap { webs[$0] } }

    /// The tab says the site's name ("PiDrop"), not "Web".
    var tabTitle: String? { agentUse != nil ? PageTools.names([agentPlace]).first : currentSite?.name }
    /// A site gets the whole width in a tab of its own; the sidebar comes back on any other tab.
    var sidebar: ExtensionSidebar { .hidden }

    var subtitle: String {
        guard let s = currentSite else { return store.sites.isEmpty ? "Web Pages · add a site" : "Web Pages" }
        return "Web Pages · \(s.name)"
    }

    /// What takes the keyboard when the user goes to this page (FileEditor.focus, a sheet closing): asking for it hands the
    /// web view the keyboard, as only the user's doing can (PageWebView).
    var focusView: NSView {
        guard current != nil, problems[current ?? ""] == nil, let w = web else { return notice }
        (w as? PageWebView)?.handOver()
        return w
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        bar.page = self
        notice.page = self
        toast.page = self
        addSubview(bar)
        addSubview(noticeScroll)
        addSubview(toast)
        toast.isHidden = true
        observers.append(NotificationCenter.default.addObserver(forName: .solanumWebSitesChanged, object: nil, queue: .main) { [weak self] _ in
            self?.sitesChanged()
        })
        // Safari's Web Inspector for the user's own sites, as Settings say (an agent's page always has it).
        observers.append(NotificationCenter.default.addObserver(forName: .solanumConfigChanged, object: nil, queue: .main) { [weak self] _ in
            self?.updateInspectable()
        })
        // An agent done with a saved site of the user's lets go of it (its capture comes out).
        for name in [Notification.Name.solanumAgentsChanged, .solanumProjectsChanged] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.checkAgentGone()
                if self?.agentUse != nil { self?.redrawBar() }
            })
        }
        // A page an agent opened (open_page) starts on its site, not the user's last.
        if let use = Self.starting {
            Self.starting = nil
            agentUse = use
            select(use.site)
            return
        }
        // A tab come back: on the page it showed, an agent's too.
        if let r = Self.restoring {
            Self.restoring = nil
            if let address = r.address {
                store.restoreAgentSite(WebSite(id: r.site, name: r.name ?? address, url: address), pane: r.agentPane ?? "")
                if let pane = r.agentPane { agentUse = AgentUse(site: r.site, pane: pane, id: r.agentID ?? "here", opened: Date()) }
            }
            if let u = r.url.flatMap(URL.init(string:)), WebPagesView.policy(u) == .allow { store.lastURL[r.site] = u }
            if store.site(r.site) != nil {
                select(r.site)
                return
            }
        }
        let start = store.lastSite.flatMap { store.site($0) } ?? store.sites.first
        if let start { select(start.id) } else { refresh() }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        for w in webs.values { w.stopLoading() }
        // An agent's page by address goes with its page.
        for id in webs.keys where WebSiteStore.shared.isAgentSite(id) { WebSiteStore.shared.removeAgentSite(id) }
    }

    override var isFlipped: Bool { true }

    func applyTheme() {
        for w in webs.values { w.underPageBackgroundColor = Config.shared.theme.background }
        sheet?.applyTheme()
        refresh()
    }

    private var webArea: NSRect {
        NSRect(x: 0, y: WebBar.height, width: bounds.width, height: max(0, bounds.height - WebBar.height))
    }

    override func layout() {
        super.layout()
        bar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: WebBar.height)
        for w in webs.values { w.frame = webArea }
        noticeScroll.frame = webArea
        noticeScroll.refit()
        layoutToast()
        headlessShot?.frame = webArea
    }

    private func layoutToast() {
        let w = min(460, bounds.width - 32)
        toast.frame = NSRect(x: 16, y: bounds.height - 16 - WebToast.height, width: w, height: WebToast.height)
    }

    /// Redraws the bar and shows the web view or the notice in its place.
    func refresh() {
        let problem = current.flatMap { problems[$0] }
        for (id, w) in webs { w.isHidden = id != current || problem != nil }
        noticeScroll.isHidden = current != nil && problem == nil
        noticeScroll.refit()
        noticeScroll.scrollToTop()
        bar.needsDisplay = true
        headlessShot?.isHidden = web?.isHidden ?? true
        onSubtitleChanged?()
    }

    private func sitesChanged() {
        // A site removed: its web view goes, and the page moves to another.
        for id in webs.keys where store.site(id) == nil {
            webs[id]?.stopLoading()
            webs[id]?.removeFromSuperview()
            webs[id] = nil
            problems[id] = nil
        }
        if current != nil && currentSite == nil {
            current = nil
            if let first = store.sites.first { return select(first.id) }
        }
        refresh()
    }

    // MARK: Sites

    /// Shows this site: its web view as it was, or a new one at its last place this session (else its address).
    func select(_ id: String) {
        guard let site = store.site(id) else { return }
        current = id
        if !store.isAgentSite(id) { store.lastSite = id }
        if webs[id] == nil, let url = store.lastURL[id] ?? site.address {
            let w = makeWebView(for: site)
            webs[id] = w
            addSubview(w, positioned: .below, relativeTo: noticeScroll)
            w.frame = webArea
            load(url, in: w, site: id)
        }
        refresh()
        if !Headless.active, window?.firstResponder === bar, let w = web {
            (w as? PageWebView)?.handOver()
            window?.makeFirstResponder(w)
        }
    }

    /// Each site has its own cookies, cache and connections (WebSiteStore.dataStore): a certificate trusted for one site
    /// can't carry another over a connection they'd otherwise share, and signing out of one leaves the others.
    private func makeWebView(for site: WebSite) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = store.dataStore(for: site)
        cfg.preferences.isElementFullscreenEnabled = true
        // The agent's own page here (open_page): its console caught for page_console.
        let agent = agentUse?.site == site.id
        if agent { AgentPageScripts.install(in: cfg.userContentController, relay: relay) }
        let w = PageWebView(frame: webArea, configuration: cfg)
        // Safari's Web Inspector (Develop menu) can attach: an agent's page always, the user's sites as Settings say.
        w.isInspectable = agent || Config.shared.webInspector
        if agent { startConsole(w) }
        w.navigationDelegate = self
        w.uiDelegate = self
        w.allowsBackForwardNavigationGestures = true
        w.allowsMagnification = true
        w.underPageBackgroundColor = Config.shared.theme.background
        progress[ObjectIdentifier(w)] = w.observe(\.estimatedProgress) { [weak self] _, _ in
            DispatchQueue.main.async { self?.bar.needsDisplay = true }
        }
        return w
    }

    private func load(_ url: URL, in w: WKWebView, site: String) {
        problems[site] = nil
        // Checked with the server, not shown from the cache alone, so its certificate is looked at again each time.
        w.load(URLRequest(url: url, cachePolicy: .reloadRevalidatingCacheData))
        refresh()
    }

    /// An address typed in the bar: gone to in this site's page. Without a scheme it's https://, or http:// for an
    /// address on your own network; plain http:// stays for local addresses only (WebSites.validate says why not).
    func go(to typed: String) {
        guard let id = current, let w = web else { return }
        var t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if !t.contains("://") {
            let host = String(t.split(whereSeparator: { "/:?#".contains($0) }).first ?? "")
            t = (WebSites.isLocal(host: host.lowercased()) ? "http://" : "https://") + t
        }
        switch WebSites.validate(t) {
        case .success(let url): load(url, in: w, site: id)
        case .failure(let p): toast.show(.failed(t, p.message))
        }
        (w as? PageWebView)?.handOver()
        window?.makeFirstResponder(w)
    }

    func reload() {
        guard let id = current, let w = web else { return }
        if problems[id] != nil { return retry() }
        if w.isLoading { w.stopLoading() } else { w.reload() }
        bar.needsDisplay = true
    }

    /// Tries the address that failed again (or the site's own, if nothing has).
    func retry() {
        guard let id = current, let site = currentSite, let w = web else { return }
        let url: URL?
        switch problems[id] {
        case .trust(let a)?: url = a.url
        case .unreachable(let u, _)?, .refused(let u)?, .failed(let u, _)?: url = u
        case nil: url = w.url ?? site.address
        }
        if let url { load(url, in: w, site: id) }
    }

    func goBack() {
        guard let id = current, let w = web else { return }
        // From a notice, back to the page that was there before it.
        if problems[id] != nil { problems[id] = nil; return refresh() }
        w.goBack()
    }

    func goForward() { web?.goForward() }

    /// Trusts the certificate the trust page shows, for this site's host and port, and loads the page again.
    func trustShown() {
        // An agent's page has no saved site to keep it for: the user trusts it on a site of their own.
        guard let id = current, var site = currentSite, !store.isAgentSite(id), case .trust(let a)? = problems[id] else { return }
        site.trust(a.fingerprint, host: a.host, port: a.port)
        store.update(site)
        refusedCerts[id] = nil
        if let w = web { load(a.url, in: w, site: id) }
    }

    /// Adds a site from the form (or a snapshot action); it's shown at once.
    func addSite(name: String, address: String) -> Result<WebSite, WebSiteProblem> {
        let n: String
        switch WebSites.checkName(name, among: store.sites) {
        case .failure(let e): return .failure(e)
        case .success(let s): n = s
        }
        switch WebSites.validate(address) {
        case .failure(let e): return .failure(e)
        case .success(let url):
            let site = WebSite(name: n, url: url.absoluteString)
            store.add(site)
            select(site.id)
            return .success(site)
        }
    }

    // MARK: Forms

    func showAddSheet() {
        let s = WebSiteSheet(.add, page: self)
        s.onSubmit = { [weak self] sheet in
            guard let self else { return nil }
            switch self.addSite(name: sheet.name.stringValue, address: sheet.address.stringValue) {
            case .failure(let e): return e.message
            case .success: return nil
            }
        }
        present(s)
    }

    func showRename(_ site: WebSite) {
        let s = WebSiteSheet(.rename(site), page: self)
        s.onSubmit = { [weak self] sheet in
            guard let self, var site = self.store.site(site.id) else { return nil }
            switch WebSites.checkName(sheet.name.stringValue, among: self.store.sites, except: site.id) {
            case .failure(let e): return e.message
            case .success(let n): site.name = n; self.store.update(site); return nil
            }
        }
        present(s)
    }

    func confirmRemove(_ site: WebSite) {
        let s = WebSiteSheet(.remove(site), page: self)
        s.onSubmit = { [weak self] _ in self?.store.remove(site.id); return nil }
        present(s)
    }

    /// A form over the whole window (the page can be a short strip above the terminal).
    private func present(_ s: WebSiteSheet) {
        closeSheet()
        guard let content = window?.contentView else { return NSSound.beep() }
        sheet = s
        s.frame = content.bounds
        s.autoresizingMask = [.width, .height]
        content.addSubview(s, positioned: .above, relativeTo: nil)
        s.appear()
    }

    // Its form goes with it, when another tab's shown or it's closed.
    override func viewDidHide() {
        super.viewDidHide()
        dropSheet()
    }

    override func viewWillMove(toWindow w: NSWindow?) {
        super.viewWillMove(toWindow: w)
        if w !== window { dropSheet() }
    }

    private func dropSheet() {
        sheet?.removeFromSuperview()
        sheet = nil
    }

    func closeSheet() {
        guard let s = sheet else { return }
        sheet = nil
        s.removeFromSuperview()
        if !Headless.active { window?.makeFirstResponder(focusView) }
    }

    /// A site's right-click menu, under its chip.
    func showSiteMenu(_ site: WebSite, rect: NSRect) {
        let items: [DropdownItem] = [
            .header(site.name),
            .item("Rename…", symbol: "pencil") { [weak self] in self?.showRename(site) },
            .item("Copy Address", symbol: "doc.on.doc") {
                AgentChats.clipboard.clearContents()
                AgentChats.clipboard.setString(site.url, forType: .string)
            },
            .item("Open in Browser", symbol: "safari") { [weak self] in self?.openInBrowser(site.id == self?.current ? self?.web?.url ?? site.address : site.address) },
            site.pinned
                ? .item("Remove Extension Shortcut", symbol: "pin.slash") { [weak self] in self?.setPinned(site.id, false) }
                : .item("Save as Extension Shortcut", symbol: "pin") { [weak self] in self?.setPinned(site.id, true) },
            .separator,
            .item("Remove…", symbol: "trash") { [weak self] in self?.confirmRemove(site) },
        ]
        ThemedDropdown.show(items, under: bar, rect: rect, minWidth: 200, searchable: false)
    }

    /// Saves the site as an extension shortcut (its icon at the edge strip's bottom, beside the extensions'), or takes it
    /// away; its favicon is fetched from its page now if it's loaded, else when it next is.
    func setPinned(_ id: String, _ pinned: Bool) {
        WebShortcuts.setPinned(id, pinned)
        if pinned, let site = store.site(id), let w = webs[id] { WebShortcuts.fetchIfNeeded(site, from: w) }
    }

    func openInBrowser(_ url: URL?) {
        guard let url else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: Navigation

    private func siteId(of w: WKWebView) -> String? { webs.first { $0.value === w }?.key }

    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = a.request.url, let id = siteId(of: w) else { return decisionHandler(.cancel) }
        let main = a.targetFrame?.isMainFrame ?? true
        if a.shouldPerformDownload { return decisionHandler(.download) }
        switch Self.policy(url) {
        case .allow:
            if main { heading[id] = url }
            if networks[ObjectIdentifier(w)] != nil {
                pendingLoads[ObjectIdentifier(w), default: [:]][url.absoluteString] = (a.request.httpMethod ?? "GET", a.request.allHTTPHeaderFields ?? [:], Date())
            }
            decisionHandler(.allow)
        case .insecure:
            decisionHandler(.cancel)
            if main { show(.refused(url), for: id) }
        case .elsewhere:
            decisionHandler(.cancel)
            // mailto: and the like go to their own apps, but only from a link the user clicked.
            if a.navigationType == .linkActivated, ["mailto", "tel", "sms", "facetime"].contains(url.scheme?.lowercased() ?? "") { openInBrowser(url) }
        }
    }

    enum Policy { case allow, insecure, elsewhere }

    /// https, the page's own about:, blob: and data: addresses, and plain http to the local network (WebSites).
    static func policy(_ url: URL) -> Policy {
        switch url.scheme?.lowercased() ?? "" {
        case "https", "wss", "about", "blob", "data": return .allow
        case "http", "ws": return WebSites.allowsInsecure(url) ? .allow : .insecure
        default: return .elsewhere
        }
    }

    func webView(_ w: WKWebView, decidePolicyFor r: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if networks[ObjectIdentifier(w)] != nil { recordLoad(w, r) }
        let disposition = (r.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        decisionHandler(disposition.hasPrefix("attachment") || !r.canShowMIMEType ? .download : .allow)
    }

    func webView(_ w: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ w: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    func webView(_ w: WKWebView, didCommit navigation: WKNavigation!) {
        guard let id = siteId(of: w) else { return }
        if let url = w.url { store.lastURL[id] = url }
        if consoles[ObjectIdentifier(w)] != nil { consoles[ObjectIdentifier(w)]?.add(level: "page", text: "loading \(w.url?.absoluteString ?? "-")") }
        bar.needsDisplay = true
    }

    func webView(_ w: WKWebView, didFinish navigation: WKNavigation!) {
        guard let id = siteId(of: w) else { return }
        pendingLoads[ObjectIdentifier(w)] = nil
        if let url = w.url { store.lastURL[id] = url }
        bar.needsDisplay = true
        if agentUse != nil {
            onSubtitleChanged?()
            Self.redrawAgentBars()
        }
        if let site = store.site(id), problems[id] == nil { WebShortcuts.fetchIfNeeded(site, from: w) }
        if Headless.active { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.refreshHeadlessShot() } }
    }

    func webView(_ w: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(w, error) }
    func webView(_ w: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(w, error) }

    private func failed(_ w: WKWebView, _ error: Error) {
        guard let id = siteId(of: w) else { return }
        if networks[ObjectIdentifier(w)] != nil { recordFailedLoad(w, error) }
        bar.needsDisplay = true
        let e = error as NSError
        let url = (e.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? heading[id] ?? w.url ?? store.site(id)?.address
        guard let url else { return }
        // A certificate turned away for this address: that's why it failed.
        if let host = WebSites.host(of: url), let ask = refusedCerts[id]?[WebSites.origin(host: host, port: WebSites.port(of: url))] {
            refusedCerts[id] = nil
            return show(.trust(TrustAsk(url: url, host: ask.host, port: ask.port, fingerprint: ask.fingerprint, changed: ask.changed)), for: id)
        }
        // Stopped, or handed over to a download: nothing to show.
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
        if e.domain == "WebKitErrorDomain" && (e.code == 102 || e.code == 204) { return }
        if e.domain == NSURLErrorDomain {
            switch e.code {
            case NSURLErrorAppTransportSecurityRequiresSecureConnection: return show(.refused(url), for: id)
            case NSURLErrorCannotConnectToHost, NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorNetworkConnectionLost,
                 NSURLErrorNotConnectedToInternet, NSURLErrorDNSLookupFailed, NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed:
                return show(.unreachable(url, e.localizedDescription), for: id)
            default: break
            }
        }
        show(.failed(url, e.localizedDescription), for: id)
    }

    private func show(_ p: Problem, for id: String) {
        problems[id] = p
        if id == current { refresh() }
    }

    // MARK: Certificates

    func webView(_ w: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust, let id = siteId(of: w) else {
            return completionHandler(.performDefaultHandling, nil)
        }
        let host = space.host.lowercased(), port = space.port > 0 ? space.port : 443
        // The system's own check can reach the network (revocation), so not on the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            let systemTrusted = SecTrustEvaluateWithError(trust, nil)
            let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
            let fingerprint = leaf.map { WebSites.fingerprint([UInt8](SecCertificateCopyData($0) as Data)) }
            DispatchQueue.main.async { [weak self] in
                if Headless.active {
                    FileHandle.standardError.write("web: certificate from \(host):\(port) \(fingerprint ?? "-") system-trusted=\(systemTrusted)\n".data(using: .utf8)!)
                }
                if systemTrusted { return completionHandler(.performDefaultHandling, nil) }
                guard let self, let fingerprint, let site = self.store.site(id) else { return completionHandler(.cancelAuthenticationChallenge, nil) }
                if self.store.trusts(site, fingerprint, host: host, port: port) { return completionHandler(.useCredential, URLCredential(trust: trust)) }
                let origin = WebSites.origin(host: host, port: port)
                let ask = TrustAsk(url: URL(string: "https://\(origin)/")!, host: host, port: port, fingerprint: fingerprint, changed: site.pins[origin] != nil)
                self.refusedCerts[id, default: [:]][origin] = ask
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }

    // MARK: Windows and files

    /// A link to a new window (target=_blank, window.open) opens here instead.
    func webView(_ w: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for a: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = a.request.url, Self.policy(url) != .elsewhere { w.load(a.request) }
        return nil
    }

    /// A file input: the file picker, over this window (in a snapshot run, the files a test set with web-pick).
    func webView(_ w: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        if Headless.active {
            let files = WebPagesDev.pickedFiles
            WebPagesDev.pickedFiles = nil
            FileHandle.standardError.write("headless: file picker (multiple: \(parameters.allowsMultipleSelection)) -> \(files?.map(\.path) ?? [])\n".data(using: .utf8)!)
            return completionHandler(files.map { parameters.allowsMultipleSelection ? $0 : Array($0.prefix(1)) })
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.prompt = "Choose"
        guard let win = window else { return completionHandler(panel.runModal() == .OK ? panel.urls : nil) }
        panel.beginSheetModal(for: win) { completionHandler($0 == .OK ? panel.urls : nil) }
    }

    func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        ThemedAlertView.show(currentSite?.name ?? "Web page", message, in: window) { completionHandler() }
    }

    // MARK: Downloads

    func download(_ d: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let dir = WebSiteStore.downloadsDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let taken = Set(downloads.values.map(\.lastPathComponent))
        let name = WebSites.downloadName(suggestedFilename) { taken.contains($0) || FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
        let url = dir.appendingPathComponent(name)
        downloads[ObjectIdentifier(d)] = url
        completionHandler(url)
    }

    func downloadDidFinish(_ d: WKDownload) {
        guard let url = downloads.removeValue(forKey: ObjectIdentifier(d)) else { return }
        toast.show(.saved(url))
        if Headless.active { FileHandle.standardError.write("web: saved \(url.path)\n".data(using: .utf8)!) }
    }

    func download(_ d: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let url = downloads.removeValue(forKey: ObjectIdentifier(d))
        toast.show(.failed(url?.lastPathComponent ?? "the file", error.localizedDescription))
    }

    func reveal(_ url: URL) {
        if Headless.active { return FileHandle.standardError.write("headless: reveal \(url.path)\n".data(using: .utf8)!) }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: Headless snapshots

    /// In a snapshot run, a picture of the web view laid over it: its page is drawn in another process, which a
    /// snapshot (drawn from the views) doesn't capture.
    private var headlessShot: NSImageView?

    /// Clicks and drops go through it to the web view, as they would with no picture there.
    private final class HeadlessShotView: NSImageView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func refreshHeadlessShot() {
        guard Headless.active, let w = web, !w.isHidden else { headlessShot?.isHidden = true; return }
        w.takeSnapshot(with: nil) { [weak self] img, err in
            guard let self else { return }
            if let err { FileHandle.standardError.write("web: snapshot failed: \(err.localizedDescription)\n".data(using: .utf8)!) }
            guard let img else { return }
            if self.headlessShot == nil {
                let v = HeadlessShotView()
                v.imageScaling = .scaleAxesIndependently
                self.addSubview(v, positioned: .above, relativeTo: w)
                self.headlessShot = v
            }
            self.headlessShot?.image = img
            self.headlessShot?.frame = self.webArea
            self.headlessShot?.isHidden = self.web?.isHidden ?? true
        }
    }

    // MARK: Agents

    /// What an agent opened on this page (open_page, AgentPages.swift): its site (one of its own for an address, or
    /// the user's saved site), the agent's pane, the id the agent knows it by (its tab's, or "here"), and when.
    struct AgentUse {
        let site: String
        let pane: String
        let id: String
        let opened: Date
    }

    /// The agent's page a page made now starts on (Extensions.showPage makes it).
    static var starting: AgentUse?
    /// The page a page made now shows, as its tab saved it (TabColumn.makeTab sets it).
    static var restoring: TabState.WebState?

    /// What its tab saves of it: the site it shows, and where; for an agent's page by address, all of it.
    var savedState: TabState.WebState? {
        guard let id = current, let site = store.site(id) else { return nil }
        var s = TabState.WebState(site: id, url: (webs[id]?.url ?? store.lastURL[id])?.absoluteString)
        if store.isAgentSite(id) { (s.name, s.address) = (site.name, site.url) }
        if let use = agentUse, use.site == id { (s.agentPane, s.agentID) = (use.pane, use.id) }
        return s
    }
    private(set) var agentUse: AgentUse?
    /// The agent's page's web view.
    var agentWeb: WKWebView? { agentUse.flatMap { webs[$0.site] } }

    /// Each agent's web view's console (page_console) and network (page_network), and when they began.
    private var consoles: [ObjectIdentifier: PageConsole] = [:]
    private var networks: [ObjectIdentifier: PageNetwork] = [:]
    private var consoleStart: [ObjectIdentifier: Date] = [:]
    /// Whether page_network keeps bodies, by web view.
    private var bodiesOn: Set<ObjectIdentifier> = []
    /// Pages and frames on their way, by address: how they were asked for, for page_network.
    private var pendingLoads: [ObjectIdentifier: [String: (method: String, headers: [String: String], start: Date)]] = [:]
    /// Whether the agent's pane has been seen running an agent (so its stopping means it's done).
    private var agentSeen = false
    private lazy var relay = AgentPageScripts.Relay(self)

    /// This page becomes the agent's, on its site (shown now), its console caught from here on.
    func attachAgent(_ use: AgentUse) {
        // Another site of the user's it had: let go of that one.
        if let old = agentUse, old.site != use.site, !store.isAgentSite(old.site), let w = webs[old.site] { release(w, site: old.site) }
        agentUse = use
        select(use.site)
        guard let w = webs[use.site], consoles[ObjectIdentifier(w)] == nil else { return }
        AgentPageScripts.install(in: w.configuration.userContentController, relay: relay)
        w.isInspectable = true
        startConsole(w)
        // The page already there gets it now; the next ones get it as they start.
        w.evaluateJavaScript(AgentPageScripts.capture, completionHandler: nil)
    }

    /// Goes to `url` in the agent's web view.
    func agentLoad(_ url: URL) {
        guard let use = agentUse, let w = webs[use.site] else { return }
        if current != use.site { select(use.site) }
        load(url, in: w, site: use.site)
    }

    /// Shows the agent's site, if the user switched this page to another.
    func showAgentSite() {
        if let use = agentUse, current != use.site { select(use.site) }
    }

    private func startConsole(_ w: WKWebView) {
        consoles[ObjectIdentifier(w)] = PageConsole()
        networks[ObjectIdentifier(w)] = PageNetwork()
        consoleStart[ObjectIdentifier(w)] = Date()
    }

    /// The agent's capture out of a saved site's web view (the agent's done with it): its console and network no
    /// longer caught, its page put back as it was, Safari's inspector as Settings say.
    private func release(_ w: WKWebView, site: String) {
        let k = ObjectIdentifier(w)
        AgentPageScripts.uninstall(from: w)
        consoles[k] = nil
        networks[k] = nil
        consoleStart[k] = nil
        pendingLoads[k] = nil
        bodiesOn.remove(k)
        w.isInspectable = Config.shared.webInspector
    }

    /// The agent's done when its pane is gone, or stopped running the agent it was seen running: a saved site of the
    /// user's is let go of (its page stays, the user's). A site of the agent's own (by address) stays as it is.
    private func checkAgentGone() {
        guard let use = agentUse, !store.isAgentSite(use.site) else { return }
        let pane = Projects.allPanes.first { $0.paneID == use.pane }
        let running = pane != nil && AgentsRunning.shared.all.contains { $0.pane === pane }
        if running { agentSeen = true; return }
        guard pane == nil || agentSeen else { return }
        if let w = webs[use.site] { release(w, site: use.site) }
        agentUse = nil
        agentSeen = false
        refresh()
    }

    /// The agent's page here closed by the user (one above the agent's own terminal): back to the user's own sites.
    func leaveAgent() {
        guard let use = agentUse else { return }
        if let w = webs[use.site] { release(w, site: use.site) }
        agentUse = nil
        agentSeen = false
        guard store.isAgentSite(use.site) else { return refresh() }
        store.removeAgentSite(use.site)
        sitesChanged()
    }

    func redrawBar() { bar.needsDisplay = true }

    /// Safari's inspector on each web view: an agent's always, the user's as Settings say.
    private func updateInspectable() {
        for (id, w) in webs { w.isInspectable = agentUse?.site == id || Config.shared.webInspector }
    }

    /// page_network's bodies for the agent's page, from now on (on: every frame, pages to come too).
    func setAgentBodies(_ on: Bool) {
        guard let w = agentWeb, networks[ObjectIdentifier(w)] != nil else { return }
        let k = ObjectIdentifier(w)
        guard bodiesOn.contains(k) != on else { return }
        AgentPageScripts.setScripts(in: w.configuration.userContentController, bodies: on)
        if on { bodiesOn.insert(k) } else { bodiesOn.remove(k) }
        w.evaluateJavaScript("window.__solanumBodies = \(on); undefined", completionHandler: nil)
    }

    var agentBodies: Bool { agentWeb.map { bodiesOn.contains(ObjectIdentifier($0)) } ?? false }

    /// A page or frame's answer, for page_network.
    private func recordLoad(_ w: WKWebView, _ r: WKNavigationResponse) {
        let k = ObjectIdentifier(w)
        let url = r.response.url?.absoluteString ?? ""
        let asked = pendingLoads[k]?.removeValue(forKey: url)
        var e = PageNetwork.Entry()
        e.kind = r.isForMainFrame ? "document" : "frame"
        e.method = asked?.method ?? "GET"
        e.url = url
        e.mime = r.response.mimeType ?? ""
        if let h = r.response as? HTTPURLResponse {
            e.status = h.statusCode
            e.statusText = HTTPURLResponse.localizedString(forStatusCode: h.statusCode)
            e.responseHeaders = h.allHeaderFields.map { ["\($0.key)", "\($0.value)"] }.sorted { $0[0].lowercased() < $1[0].lowercased() }
        } else {
            e.status = 200
        }
        if r.response.expectedContentLength >= 0 { e.size = Int(r.response.expectedContentLength) }
        if let asked {
            e.ms = Date().timeIntervalSince(asked.start) * 1000
            e.requestHeaders = asked.headers.map { [$0.key, $0.value] }.sorted { $0[0] < $1[0] }
        }
        networks[k]?.add(e)
    }

    /// A page that never answered, for page_network.
    private func recordFailedLoad(_ w: WKWebView, _ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && (ns.code == 102 || ns.code == 204) { return }
        let url = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString ?? w.url?.absoluteString ?? ""
        let asked = pendingLoads[ObjectIdentifier(w)]?.removeValue(forKey: url)
        var e = PageNetwork.Entry()
        e.kind = "document"
        e.method = asked?.method ?? "GET"
        e.url = url
        e.error = ns.localizedDescription
        if let asked { e.ms = Date().timeIntervalSince(asked.start) * 1000 }
        networks[ObjectIdentifier(w)]?.add(e)
    }

    /// The agent's network: what's new (or all of it), with how many were missed; nil if it isn't caught.
    func readNetwork(all: Bool, filter: String?, failedOnly: Bool) -> (entries: [PageNetwork.Entry], missed: Int, start: Date)? {
        guard let w = agentWeb, let start = consoleStart[ObjectIdentifier(w)], var n = networks[ObjectIdentifier(w)] else { return nil }
        let r = n.read(all: all, filter: filter, failedOnly: failedOnly)
        networks[ObjectIdentifier(w)] = n
        return (r.entries, r.missed, start)
    }

    /// One of the agent's requests by its number, and when its page opened.
    func networkEntry(_ seq: Int) -> (entry: PageNetwork.Entry?, start: Date)? {
        guard let w = agentWeb, let start = consoleStart[ObjectIdentifier(w)], let n = networks[ObjectIdentifier(w)] else { return nil }
        return (n.entry(seq), start)
    }

    /// A message from a page's capture (AgentPageScripts.capture): its console, or a request that ended.
    func consoleMessage(_ m: WKScriptMessage) {
        guard let w = m.webView, consoles[ObjectIdentifier(w)] != nil, let d = m.body as? [String: Any] else { return }
        if d["kind"] as? String == "requests" { (d["list"] as? [[String: Any]] ?? []).forEach { networkMessage(w, $0) }; return }
        var source = d["source"] as? String ?? ""
        if source.isEmpty, !m.frameInfo.isMainFrame { source = "frame " + (m.frameInfo.request.url?.absoluteString ?? "") }
        consoles[ObjectIdentifier(w)]?.add(level: d["level"] as? String ?? "log", text: d["text"] as? String ?? "", source: source)
    }

    private func networkMessage(_ w: WKWebView, _ d: [String: Any]) {
        func pairs(_ v: Any?) -> [[String]] { (v as? [Any] ?? []).compactMap { ($0 as? [Any])?.map { "\($0)" } } }
        var e = PageNetwork.Entry()
        e.kind = d["type"] as? String == "xhr" ? "xhr" : "fetch"
        e.method = d["method"] as? String ?? "GET"
        e.url = d["url"] as? String ?? ""
        e.status = (d["status"] as? NSNumber)?.intValue
        e.statusText = d["statusText"] as? String ?? ""
        e.ms = (d["ms"] as? NSNumber)?.doubleValue
        e.size = (d["size"] as? NSNumber)?.intValue
        e.mime = d["mime"] as? String ?? ""
        e.requestHeaders = pairs(d["reqHeaders"])
        e.responseHeaders = pairs(d["resHeaders"])
        e.error = d["error"] as? String ?? ""
        e.requestBody = d["reqBody"] as? String
        e.responseBody = d["resBody"] as? String
        if let n = (d["resLength"] as? NSNumber)?.intValue, let b = e.responseBody, n > b.count { e.responseLength = n }
        // When it was asked for (it reaches Solanum later, in a batch).
        if let at = (d["at"] as? NSNumber)?.doubleValue, at > 0 { e.time = Date(timeIntervalSince1970: at / 1000) }
        networks[ObjectIdentifier(w)]?.add(e)
    }

    /// The agent's console: what's new (or all of it), as lines, with how many were missed; nil if it isn't caught.
    func readConsole(all: Bool, levels: Set<String>?) -> (text: String, count: Int, missed: Int)? {
        guard let w = agentWeb, let start = consoleStart[ObjectIdentifier(w)], var c = consoles[ObjectIdentifier(w)] else { return nil }
        let r = c.read(all: all, levels: levels)
        consoles[ObjectIdentifier(w)] = c
        return (PageConsole.format(r.entries, since: start), r.entries.count, r.missed)
    }

    /// How many of the agent's console entries there are so far, and how many of them are errors (to say what an action
    /// brought).
    var agentConsoleCounts: (all: Int, errors: Int) {
        guard let w = agentWeb, let c = consoles[ObjectIdentifier(w)] else { return (0, 0) }
        return (c.count, c.entries.filter { ["error", "uncaught", "rejection", "network"].contains($0.level) }.count)
    }

    /// What's wrong with the agent's page, in words for the agent, when it shows a notice instead of the page.
    var agentProblem: String? {
        guard let id = agentUse?.site else { return nil }
        switch problems[id] {
        case .trust(let a)?:
            return "It shows Solanum's certificate notice instead of the page: \(WebSites.origin(host: a.host, port: a.port)) answered with a certificate macOS doesn't trust\(a.changed ? ", and not the one the user trusted there before" : "") (SHA-256 \(WebSites.displayFingerprint(a.fingerprint))). Agents can't trust certificates: ask the user to trust it for this address on one of their own saved Web Pages sites, or use an address whose certificate is trusted."
        case .unreachable(let u, let d)?: return "It shows \"Can't reach\" instead of the page: nothing answered at \(u.absoluteString) (\(d))."
        case .refused(let u)?: return "It shows a notice instead of the page: plain http:// isn't allowed to \(WebSites.host(of: u) ?? u.absoluteString), only to addresses on this machine or the local network; use https://."
        case .failed(let u, let d)?: return "It shows a notice instead of the page: \(u.absoluteString) didn't load (\(d))."
        case nil: return nil
        }
    }

    // MARK: Dev

    var devState: String {
        let sites = store.sites.map { "\($0.name)=\($0.url)\($0.pins.isEmpty ? "" : " pins=\($0.pins)")\($0.pinned ? " pinned" : "")" }
        var s = "web: sites [\(sites.joined(separator: ", "))] current=\(currentSite?.name ?? "-")"
        if let w = web { s += " url=\(w.url?.absoluteString ?? "-") title=\(w.title ?? "-") loading=\(w.isLoading) back=\(w.canGoBack)" }
        if let w = web { s += " inspectable=\(w.isInspectable) captured=\(consoles[ObjectIdentifier(w)] != nil)" }
        // Where it is in the window, from its top left (for click-at).
        if let w = web, let c = w.window?.contentView {
            let r = w.convert(w.bounds, to: c)
            s += " frame=\(Int(r.minX)),\(Int(c.bounds.height - r.maxY)),\(Int(r.width))x\(Int(r.height))"
        }
        switch current.flatMap({ problems[$0] }) {
        case .trust(let a)?: s += " problem=trust \(a.host):\(a.port) \(a.fingerprint)\(a.changed ? " changed" : "")"
        case .unreachable(let u, let d)?: s += " problem=unreachable \(u) (\(d))"
        case .refused(let u)?: s += " problem=refused \(u)"
        case .failed(let u, let d)?: s += " problem=failed \(u) (\(d))"
        case nil: break
        }
        if let w = web, let window, let root = window.contentView?.superview ?? window.contentView {
            let p = root.convert(NSPoint(x: w.bounds.midX, y: w.bounds.midY), from: w)
            // The view a dragged file lands on: the first, from what's under the pointer up, that takes files.
            let files: Set<NSPasteboard.PasteboardType> = [.fileURL, NSPasteboard.PasteboardType("NSFilenamesPboardType"), .URL]
            var v = root.hitTest(p)
            while let x = v, Set(x.registeredDraggedTypes).isDisjoint(with: files) { v = x.superview }
            s += " drop-target=\(v.map { String(describing: type(of: $0)) } ?? "none") (hit \(root.hitTest(p).map { String(describing: type(of: $0)) } ?? "none"))"
        }
        if let a = agentUse { s += " agent=\(a.id)\(store.isAgentSite(a.site) ? " (by address)" : " (saved site)")" }
        if agentUse != nil { s += " pages=\(PageTools.names(agentPages.map { $0.page.agentPlace })) tab=\(tabTitle ?? "-")" }
        if let sheet { s += " sheet=\(sheet.devState)" }
        if !toast.isHidden { s += " toast=\(toast.devText)" }
        return s
    }

    func devEval(_ js: String) {
        web?.evaluateJavaScript(js) { r, e in
            FileHandle.standardError.write("web-eval: \(r.map { "\($0)" } ?? "-")\(e.map { " error: \($0.localizedDescription)" } ?? "")\n".data(using: .utf8)!)
        }
    }

    func devTrust() { trustShown() }
    func devSheetSet(_ field: String, _ value: String) { sheet?.devSet(field, value) }
    func devSheetSubmit() { sheet?.submit() }
    func devSiteMenu(_ name: String) {
        guard let site = store.sites.first(where: { $0.name == name }) else { return }
        showSiteMenu(site, rect: bar.chipRect(site.id) ?? .zero)
    }
}

// MARK: The bar

final class WebBar: PageCanvas, DropdownAnchor, NSTextFieldDelegate {
    static let height: CGFloat = 78
    weak var page: WebPagesView?
    /// The address being edited: a field over where it's drawn (a click on the address), Return going there.
    private let addressField = NSTextField()
    private var addressRect = NSRect.zero
    private var editingAddress = false
    var dropdownWanted: Bool { true }
    var dropdownOpen = false { didSet { needsDisplay = true } }
    private var chips: [(id: String, rect: NSRect)] = []
    /// An agent's pages as drawn (renderAgentPages): which, where, and the address for its tooltip.
    var agentChips: [(index: Int, rect: NSRect, address: String)] = []

    func chipRect(_ id: String) -> NSRect? { chips.first { $0.id == id }?.rect }

    override func render() -> CGFloat {
        guard let page else { return 0 }
        let w = bounds.width, pad: CGFloat = 14
        fill(NSRect(x: 0, y: 0, width: w, height: Self.height), th.tabBarTint)
        line(Self.height - 1, from: 0, to: w)

        // An agent's page has that agent's pages there, not the user's sites (WebPagesOfAgent.swift).
        if page.agentUse != nil { renderAgentPages(page, width: w, pad: pad) } else { renderSites(page, width: w, pad: pad) }

        // Back, forward, reload, the address, Open in Browser.
        let y: CGFloat = 42
        let web = page.web
        let problem = page.current.flatMap { page.problems[$0] } != nil
        var bx = pad - 4
        for (id, sym, enabled, act) in [
            ("back", "chevron.left", (web?.canGoBack ?? false) || (problem && web?.url != nil), { [weak page] in page?.goBack() }),
            ("forward", "chevron.right", web?.canGoForward ?? false, { [weak page] in page?.goForward() }),
            ("reload", web?.isLoading == true ? "xmark" : "arrow.clockwise", web != nil, { [weak page] in page?.reload() }),
            ("pin", page.currentSite?.pinned == true ? "pin.fill" : "pin", page.currentSite != nil && !page.store.isAgentSite(page.current), { [weak page] in
                guard let page, let s = page.currentSite else { return }
                page.setPinned(s.id, !s.pinned)
            }),
        ] as [(String, String, Bool, () -> Void)] {
            let r = NSRect(x: bx, y: y, width: 28, height: 28)
            if enabled && hover == id { fill(r, th.foreground.withAlphaComponent(isPressed(id) ? 0.14 : 0.08), radius: PageCanvas.radius) }
            let on = id == "pin" && page.currentSite?.pinned == true
            // The pin's glyph sits higher in its box than the arrows': nudged down to line up with them.
            symbol(sym, id == "pin" ? r.offsetBy(dx: 0, dy: 1.5) : r, on ? th.accent : enabled ? th.foreground.withAlphaComponent(0.85) : th.dimText.withAlphaComponent(0.4), size: 11.5, weight: .semibold)
            if enabled { hit(r, id, act) }
            bx += 30
        }
        let shown = page.shownAddress
        if let shown {
            let ax = bx + 8
            let secure = shown.scheme?.lowercased() == "https"
            symbol(secure ? "lock" : "lock.open", NSRect(x: ax, y: y, width: 12, height: 28), th.dimText, size: 10, weight: .medium)
            let mono = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
            addressRect = NSRect(x: ax + 14, y: y + 2, width: max(0, w - ax - 14 - pad - 36), height: 24)
            if !editingAddress {
                if hover == "address" { fill(addressRect, th.foreground.withAlphaComponent(0.06), radius: 6) }
                text(shown.absoluteString, mono, th.dimText, x: ax + 18, y: y + 7, width: max(0, w - ax - 18 - pad - 40))
                hit(addressRect, "address") { [weak self] in self?.beginEditingAddress() }
            }
            let open = NSRect(x: w - pad - 28, y: y, width: 28, height: 28)
            if hover == "browser" { fill(open, th.foreground.withAlphaComponent(isPressed("browser") ? 0.14 : 0.08), radius: PageCanvas.radius) }
            symbol("safari", open, th.foreground.withAlphaComponent(0.75), size: 12, weight: .regular)
            hit(open, "browser") { [weak page] in page?.openInBrowser(page?.shownAddress) }
        }
        // How far the page has loaded, along the bottom edge.
        if let web, web.isLoading, !problem {
            fill(NSRect(x: 0, y: Self.height - 2, width: w * CGFloat(max(0.05, web.estimatedProgress)), height: 2), th.accent)
        }
        return Self.height
    }

    private func renderSites(_ page: WebPagesView, width w: CGFloat, pad: CGFloat) {
        // The sites, a chip each, then "+ Add site…"; those that don't fit go under "N more".
        chips = []
        let font = NSFont.systemFont(ofSize: 12.5, weight: .medium), bold = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        let addFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let addW = PageCanvas.textWidth("Add site…", addFont) + 36
        var x = pad
        let sites = page.store.sites
        var hidden: [WebSite] = []
        for (i, s) in sites.enumerated() {
            let on = s.id == page.current
            let tw = min(200, PageCanvas.textWidth(s.name, on ? bold : font)) + 38
            let room = w - pad - addW - 8 - (i < sites.count - 1 ? 90 : 0)
            if x + tw > room && !chips.isEmpty { hidden = Array(sites[i...]); break }
            let r = NSRect(x: x, y: 8, width: tw, height: 28)
            if on {
                fill(r, th.accent.withAlphaComponent(th.isDark ? 0.22 : 0.16), radius: 14)
                stroke(r, th.accent.withAlphaComponent(0.55), radius: 14)
            } else {
                fill(r, th.foreground.withAlphaComponent(hover == "chip." + s.id ? 0.10 : 0.05), radius: 14)
            }
            let secure = s.address?.scheme?.lowercased() == "https"
            symbol(secure ? "lock.fill" : "network", NSRect(x: r.minX + 10, y: r.minY, width: 14, height: r.height),
                   on ? th.accent : th.dimText, size: 9.5, weight: .semibold)
            // Hovered: an × at its end to remove the site (asked first), over the end of its name.
            let hovered = hover == "chip." + s.id || hover == "chipx." + s.id
            text(s.name, on ? bold : font, on ? th.foreground : th.foreground.withAlphaComponent(0.85), x: r.minX + 27, y: r.minY + 6,
                 width: tw - 35 - (hovered ? 14 : 0))
            hit(r, "chip." + s.id) { [weak page] in page?.select(s.id) }
            if hovered {
                let xr = NSRect(x: r.maxX - 22, y: r.midY - 8, width: 16, height: 16)
                if hover == "chipx." + s.id { fill(xr, th.foreground.withAlphaComponent(0.14), radius: 8) }
                symbol("xmark", xr, th.foreground.withAlphaComponent(hover == "chipx." + s.id ? 0.95 : 0.6), size: 8, weight: .bold)
                hit(xr.insetBy(dx: -2, dy: -2), "chipx." + s.id) { [weak page] in page?.confirmRemove(s) }
            }
            chips.append((s.id, r))
            x += tw + 6
        }
        if !hidden.isEmpty {
            let label = "\(hidden.count) more"
            let r = NSRect(x: x, y: 8, width: PageCanvas.textWidth(label, font) + 34, height: 28)
            fill(r, th.foreground.withAlphaComponent(hover == "more" ? 0.10 : 0.05), radius: 14)
            text(label, font, th.foreground.withAlphaComponent(0.85), x: r.minX + 12, y: r.minY + 6, width: r.width - 30)
            symbol("chevron.down", NSRect(x: r.maxX - 20, y: r.minY, width: 12, height: r.height), th.dimText, size: 8.5, weight: .bold)
            hit(r, "more") { [weak self, weak page] in
                guard let self, let page else { return }
                let items = hidden.map { s in DropdownItem.item(s.name, checked: s.id == page.current, detail: s.url) { [weak page] in page?.select(s.id) } }
                ThemedDropdown.show(items, under: self, rect: r, minWidth: 240, searchable: hidden.count > 8)
            }
            x = r.maxX + 6
        }
        let add = NSRect(x: x, y: 8, width: addW, height: 28)
        if hover == "add" { fill(add, th.foreground.withAlphaComponent(isPressed("add") ? 0.12 : 0.07), radius: 14) }
        symbol("plus", NSRect(x: add.minX + 10, y: add.minY, width: 14, height: add.height), th.accent, size: 10.5, weight: .bold)
        text("Add site…", addFont, th.accent, x: add.minX + 27, y: add.minY + 6, width: addW - 30)
        hit(add, "add") { [weak page] in page?.showAddSheet() }
    }

    /// The address as a field to type in, all of it selected.
    func beginEditingAddress() {
        guard let page, let shown = page.shownAddress else { return }
        if addressField.superview == nil {
            // Its text centred in the box, top to bottom, as the address reads in the bar when not editing.
            let cell = CenteredTextFieldCell()
            cell.horizontalInset = 6
            cell.isEditable = true
            cell.isScrollable = true
            cell.wraps = false
            addressField.cell = cell
            addressField.isBordered = false
            addressField.drawsBackground = true
            addressField.focusRingType = .none
            addressField.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            addressField.delegate = self
            addressField.wantsLayer = true
            addressField.layer?.cornerRadius = 6
            addSubview(addressField)
        }
        addressField.textColor = th.foreground
        addressField.backgroundColor = th.background.blended(withFraction: 0.1, of: th.foreground) ?? th.background
        addressField.stringValue = shown.absoluteString
        addressField.frame = NSRect(x: addressRect.minX, y: addressRect.minY + 4, width: addressRect.width, height: addressRect.height - 6)
        addressField.isHidden = false
        editingAddress = true
        needsDisplay = true
        window?.makeFirstResponder(addressField)
        addressField.currentEditor()?.selectAll(nil)
    }

    private func endEditingAddress(go: Bool) {
        guard editingAddress else { return }
        editingAddress = false
        let typed = addressField.stringValue
        addressField.isHidden = true
        needsDisplay = true
        if go { page?.go(to: typed) } else if let w = page?.web { window?.makeFirstResponder(w) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) { endEditingAddress(go: true); return true }
        if sel == #selector(NSResponder.cancelOperation(_:)) { endEditingAddress(go: false); return true }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) { endEditingAddress(go: false) }

    override func tip(for id: String) -> String? {
        switch id {
        case "back": return "Back"
        case "forward": return "Forward"
        case "reload": return page?.web?.isLoading == true ? "Stop" : "Reload"
        case "pin": return page?.currentSite?.pinned == true ? "Remove Extension Shortcut" : "Save as Extension Shortcut"
        case "browser": return "Open in Browser"
        case "add": return "Save a site by name and address"
        case "address": return "Click to type an address"
        default:
            if id.hasPrefix("agentx.") { return "Close this page" }
            if id.hasPrefix("agent.") { return agentChips.first { "agent.\($0.index)" == id }?.address }
            if id.hasPrefix("chipx."), let s = page?.store.site(String(id.dropFirst(6))) { return "Remove \(s.name)…" }
            if id.hasPrefix("chip."), let s = page?.store.site(String(id.dropFirst(5))) { return s.url + " · right-click for more" }
            return nil
        }
    }

    override func rightMouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if page?.agentUse != nil { if !agentMenu(at: p) { super.rightMouseDown(with: e) }; return }
        guard let page, let chip = chips.first(where: { $0.rect.contains(p) }), let site = page.store.site(chip.id) else { return super.rightMouseDown(with: e) }
        page.showSiteMenu(site, rect: chip.rect)
    }
}

extension WebPagesView {
    /// The address the bar shows: where the page is (or the one that failed).
    var shownAddress: URL? {
        guard let id = current else { return nil }
        switch problems[id] {
        case .trust(let a)?: return a.url
        case .unreachable(let u, _)?, .refused(let u)?, .failed(let u, _)?: return u
        case nil: return web?.url ?? currentSite?.address
        }
    }
}

// MARK: In the web view's place

/// No sites yet, a certificate to decide on, a site that doesn't answer, or a plain http address that isn't allowed.
final class WebNotice: PageCanvas {
    weak var page: WebPagesView?

    override func render() -> CGFloat {
        guard let page else { return 0 }
        fill(bounds, th.background)
        let w = min(580, bounds.width - 48)
        let x = (bounds.width - w) / 2
        var y: CGFloat = 28
        let titleFont = NSFont.systemFont(ofSize: 19, weight: .bold), body = NSFont.systemFont(ofSize: 13)

        func head(_ sym: String, _ color: NSColor, _ title: String) {
            let disc = NSRect(x: x, y: y, width: 38, height: 38)
            fill(disc, color.withAlphaComponent(0.16), radius: 19)
            symbol(sym, disc, color, size: 16, weight: .semibold)
            let th0 = paragraph(title, titleFont, th.foreground, x: x + 52, y: y + 7, width: w - 52)
            y += max(38, th0 + 7) + 14
        }
        func say(_ s: String, _ color: NSColor? = nil) { y += paragraph(s, body, color ?? th.foreground.withAlphaComponent(0.85), x: x, y: y, width: w) + 12 }

        guard let id = page.current, let site = page.currentSite else {
            let icon = NSRect(x: x, y: y, width: 52, height: 52)
            if visible(icon) { WebPagesExtension.drawIcon(icon) }
            y += 66
            y += paragraph("Open your web apps beside the terminal", titleFont, th.foreground, x: x, y: y, width: w) + 10
            say("Save a site by name and address (a NAS, a router, a file drop, a dashboard) and it opens here, one chip each in the bar above.")
            say("Addresses on your own network (192.168.x.x, 10.x.x.x, name.local) can use plain http://; everything else needs https://. A self-signed certificate is shown to you to trust, once, for that site only.",
                th.dimText)
            y += 6
            button("Add Site…", id: "add", x: x, y: y, height: 32, symbol: "plus", style: .primary) { [weak page] in page?.showAddSheet() }
            return y + 60
        }

        switch page.problems[id] {
        case .trust(let a)?:
            let place = WebSites.origin(host: a.host, port: a.port)
            let agents = page.store.isAgentSite(id)
            if agents {
                head("lock.trianglebadge.exclamationmark", th.yellow, "This page's certificate isn't trusted")
                say("An agent opened \(place), which answered with a certificate macOS doesn't trust, as a device's own self-signed certificate is. Agents can't trust certificates. If this is your device, save it as a site of your own (Add Site…) and trust its certificate there, after checking the fingerprint below: pages agents open at \(place) then accept that certificate too.")
            } else if a.changed {
                head("exclamationmark.shield.fill", th.red, "This site's certificate has changed")
                say("You trusted a different certificate for \(place) before. If you didn't replace the certificate on that device, something else may be answering in its place: don't trust this one.")
            } else {
                head("lock.trianglebadge.exclamationmark", th.yellow, "This site's certificate isn't trusted")
                say("\(place) answered with a certificate macOS doesn't trust, as a device's own self-signed certificate is. If this is your device, check that the fingerprint below is its certificate's, then trust it. It's trusted for \(site.name) at \(place) only, and you'll be asked again if it ever changes.")
            }
            text("SHA-256 FINGERPRINT", .systemFont(ofSize: 10, weight: .bold), th.dimText, x: x, y: y, width: w)
            y += 18
            let pairs = WebSites.displayFingerprint(a.fingerprint).split(separator: ":")
            let lines = [pairs.prefix(16).joined(separator: ":"), pairs.dropFirst(16).joined(separator: ":")]
            let box = NSRect(x: x, y: y, width: w, height: 52)
            fill(box, th.surface, radius: PageCanvas.radius)
            stroke(box, th.border, radius: PageCanvas.radius)
            let mono = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
            for (i, l) in lines.enumerated() { text(l, mono, th.foreground, x: box.minX + 12, y: box.minY + 9 + CGFloat(i) * 17, width: w - 24) }
            y = box.maxY + 18
            let tw = agents ? -8 : button(a.changed ? "Trust the New Certificate for \(site.name)" : "Trust this certificate for \(site.name)", id: "trust", x: x, y: y, height: 32,
                                          symbol: "checkmark.shield", style: a.changed ? .danger : .primary) { [weak page] in page?.trustShown() }
            button("Try Again", id: "retry", x: x + tw + 8, y: y, height: 32, style: .secondary) { [weak page] in page?.retry() }
            y += 32
        case .unreachable(let u, let detail)?:
            head("wifi.exclamationmark", th.yellow, "Can't reach \(site.name): are you on the network it's on?")
            let place = WebSites.host(of: u).map { WebSites.origin(host: $0, port: WebSites.port(of: u)) } ?? u.absoluteString
            say("Nothing answered at \(place). If it's a device at home or at work, check that you're on its network (or its VPN) and that it's turned on.")
            say(detail, th.dimText)
            y += 4
            button("Retry", id: "retry", x: x, y: y, height: 32, symbol: "arrow.clockwise", style: .primary) { [weak page] in page?.retry() }
            y += 32
        case .refused(let u)?:
            head("hand.raised.fill", th.red, "Plain http:// isn't allowed to \(WebSites.host(of: u) ?? u.absoluteString)")
            say("Unencrypted pages open only from addresses on your own network (like 192.168.x.x, 10.x.x.x or name.local), where nobody between you and the device can read or change them. Use this site's https:// address instead.")
            say(u.absoluteString, th.dimText)
            y += 4
            if page.web?.url != nil {
                button("Back", id: "back", x: x, y: y, height: 32, symbol: "chevron.left", style: .secondary) { [weak page] in page?.goBack() }
                y += 32
            }
        case .failed(let u, let detail)?:
            head("exclamationmark.triangle.fill", th.yellow, "Couldn't open \(site.name)")
            say(detail)
            say(u.absoluteString, th.dimText)
            y += 4
            button("Retry", id: "retry", x: x, y: y, height: 32, symbol: "arrow.clockwise", style: .primary) { [weak page] in page?.retry() }
            y += 32
        case nil:
            break
        }
        return y + 60
    }
}

// MARK: Downloads' note

final class WebToast: PageCanvas {
    static let height: CGFloat = 44
    weak var page: WebPagesView?
    enum Kind { case saved(URL), failed(String, String) }
    private var kind: Kind?
    private var hideTimer: Timer?

    func show(_ k: Kind) {
        kind = k
        isHidden = false
        needsDisplay = true
        superview?.addSubview(self, positioned: .above, relativeTo: nil)
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in self?.isHidden = true }
    }

    var devText: String {
        switch kind {
        case .saved(let u)?: return "Saved \(u.lastPathComponent) to Downloads"
        case .failed(let n, let e)?: return "Couldn't download \(n): \(e)"
        case nil: return ""
        }
    }

    override func render() -> CGFloat {
        guard let kind else { return 0 }
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        fill(r, th.background.mix(th.surface, 0.5), radius: PageCanvas.radius)
        stroke(r, th.border, radius: PageCanvas.radius)
        switch kind {
        case .saved(let url):
            symbol("arrow.down.circle", NSRect(x: 12, y: 0, width: 18, height: bounds.height), th.green, size: 14)
            let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
            let lw = PageCanvas.textWidth("Show in Finder", font) + 20
            text("Saved \(url.lastPathComponent) to Downloads", font, th.foreground, x: 38, y: 13, width: bounds.width - 38 - lw - 30)
            text("Show in Finder", font, th.accent, x: bounds.width - lw - 24, y: 13, width: lw)
            hit(bounds, "reveal") { [weak self] in self?.page?.reveal(url); self?.isHidden = true }
        case .failed(let name, let e):
            symbol("exclamationmark.triangle.fill", NSRect(x: 12, y: 0, width: 18, height: bounds.height), th.red, size: 13)
            text("Couldn't download \(name): \(e)", .systemFont(ofSize: 12.5, weight: .medium), th.foreground, x: 38, y: 13, width: bounds.width - 70)
            hit(bounds, "dismiss") { [weak self] in self?.isHidden = true }
        }
        symbol("xmark", NSRect(x: bounds.width - 24, y: 0, width: 14, height: bounds.height), th.dimText, size: 9, weight: .bold)
        return bounds.height
    }
}

// MARK: Add, rename, remove

/// A form in the middle of the dimmed page (drawn in the page, not a window, so it themes like the rest and snapshot
/// runs show it): a new site's name and address, a new name, or whether to remove one.
final class WebSiteSheet: NSView {
    enum Kind { case add, rename(WebSite), remove(WebSite) }
    let kind: Kind
    weak var page: WebPagesView?
    let name = ThemedField("", placeholder: "Home file drop", mono: false)
    let address = ThemedField("", placeholder: "http://192.168.1.20:8080", mono: true)
    /// Returns what's wrong, or nil when it's done (the form then closes).
    var onSubmit: ((WebSiteSheet) -> String?)?
    var error: String? { didSet { needsLayout = true; canvas.needsDisplay = true } }
    private let canvas = WebSheetCanvas()
    private let glass = SheetGlass()

    init(_ kind: Kind, page: WebPagesView) {
        self.kind = kind
        self.page = page
        super.init(frame: .zero)
        canvas.sheet = self
        addSubview(glass)
        addSubview(canvas)
        for f in [name, address] {
            f.layer?.cornerRadius = PageCanvas.radius
            f.target = self
            f.action = #selector(fieldReturn)
        }
        switch kind {
        case .add:
            addSubview(name)
            addSubview(address)
            // Tab goes from the name to the address and back.
            name.nextKeyView = address
            address.nextKeyView = name
        case .rename(let s): name.stringValue = s.name; addSubview(name)
        case .remove: break
        }
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func applyTheme() {
        let th = Config.shared.theme
        for f in [name, address] {
            f.textColor = th.foreground
            f.layer?.backgroundColor = th.background.withAlphaComponent(0.6).cgColor
        }
        canvas.needsDisplay = true
    }

    var title: String {
        switch kind {
        case .add: return "Add a site"
        case .rename(let s): return "Rename “\(s.name)”"
        case .remove(let s): return "Remove “\(s.name)”?"
        }
    }

    var primary: String {
        switch kind {
        case .add: return "Add Site"
        case .rename: return "Rename"
        case .remove: return "Remove"
        }
    }

    var card: NSRect {
        let w = min(500, bounds.width - 32)
        let h: CGFloat
        switch kind {
        case .add: h = 322
        case .rename: h = 168
        case .remove: h = 170
        }
        let total = h + (error == nil ? 0 : 46)
        return NSRect(x: (bounds.width - w) / 2, y: max(16, min(bounds.height * 0.12, bounds.height - total - 16)), width: w, height: total)
    }

    override func layout() {
        super.layout()
        canvas.frame = bounds
        let c = card
        glass.cover(c, of: self)
        let top: CGFloat = { if case .add = kind { return 98 }; return 82 }()
        name.frame = NSRect(x: c.minX + 28, y: c.minY + top, width: c.width - 56, height: 30)
        address.frame = NSRect(x: c.minX + 28, y: c.minY + top + 64, width: c.width - 56, height: 30)
        // (The text being typed keeps centred as the fields get their size: ThemedField moves its editor's box. Moving
        // the editor too, inside that box, put the name's text low when the sheet opened.)
    }

    func appear() {
        needsLayout = true
        layoutSubtreeIfNeeded()
        if case .remove = kind { window?.makeFirstResponder(canvas); return }
        // Focused once the first layout pass is through: focused during it, the name's text sat a little low and right
        // until you clicked away and back.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            self.window?.makeFirstResponder(self.name)
        }
    }

    @objc private func fieldReturn() { submit() }

    func submit() {
        if let e = onSubmit?(self) { error = e; needsLayout = true } else { page?.closeSheet() }
    }

    func cancel() { page?.closeSheet() }

    override func cancelOperation(_ sender: Any?) { cancel() }

    func devSet(_ field: String, _ value: String) { (field == "address" ? address : name).stringValue = value }

    var devState: String { "\(title): name=\(name.stringValue) address=\(address.stringValue)" + (error.map { " error=\($0)" } ?? "") }
}

final class WebSheetCanvas: PageCanvas {
    weak var sheet: WebSiteSheet?

    override func render() -> CGFloat {
        guard let sheet else { return 0 }
        let c = sheet.card
        SheetCard.draw(c, over: bounds)
        text(sheet.title, .systemFont(ofSize: 17, weight: .bold), th.foreground, x: c.minX + 28, y: c.minY + 24, width: c.width - 56)
        let label = NSFont.systemFont(ofSize: 10, weight: .bold), small = NSFont.systemFont(ofSize: 12)
        switch sheet.kind {
        case .add:
            text("A name and an address, to open it here from its chip or the command palette.", small, th.dimText, x: c.minX + 28, y: c.minY + 50, width: c.width - 56)
            text("NAME", label, th.dimText, x: c.minX + 28, y: c.minY + 81, width: 200)
            text("ADDRESS", label, th.dimText, x: c.minX + 28, y: c.minY + 145, width: 200)
            paragraph("Starts with http:// or https://. Plain http:// is only for addresses on your own network (192.168.x.x, 10.x.x.x, name.local); a self-signed https certificate is shown to you to trust the first time.",
                      small, th.dimText, x: c.minX + 28, y: c.minY + 202, width: c.width - 56)
        case .rename:
            text("NAME", label, th.dimText, x: c.minX + 28, y: c.minY + 65, width: 200)
        case .remove(let s):
            paragraph("\(s.url) goes from your sites\(s.pins.isEmpty ? "" : ", and so does the certificate you trusted for it"). The site itself isn't touched.",
                      .systemFont(ofSize: 13), th.foreground.withAlphaComponent(0.85), x: c.minX + 28, y: c.minY + 58, width: c.width - 56)
        }
        if let e = sheet.error {
            let er = NSRect(x: c.minX + 28, y: c.maxY - 96, width: c.width - 56, height: 38)
            fill(er, th.red.withAlphaComponent(0.12), radius: PageCanvas.radius)
            symbol("exclamationmark.triangle", NSRect(x: er.minX + 8, y: er.minY, width: 16, height: er.height), th.red, size: 11)
            paragraph(e, small, th.red, x: er.minX + 30, y: er.minY + 4, width: er.width - 40, maxLines: 2)
        }
        let by = c.maxY - 48
        var danger = false
        if case .remove = sheet.kind { danger = true }
        let pw = button(sheet.primary, id: "primary", x: c.maxX - 24, y: by, height: 30, style: danger ? .danger : .primary, rightAligned: true) { [weak sheet] in
            sheet?.submit()
        }
        button("Cancel", id: "cancel", x: c.maxX - 24 - pw - 8, y: by, height: 30, style: .secondary, rightAligned: true) { [weak sheet] in sheet?.cancel() }
        text("esc to close", .systemFont(ofSize: 11), th.dimText.withAlphaComponent(0.7), x: c.minX + 28, y: by + 8, width: 200)
        return bounds.height
    }

    override func mouseUp(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if let s = sheet, !s.card.contains(p) { return s.cancel() }
        super.mouseUp(with: e)
    }

    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 { sheet?.cancel(); return }
        if e.keyCode == 36 { sheet?.submit(); return }
        super.keyDown(with: e)
    }
}

/// A Web Pages web view, which takes the keyboard only from the user: a click in it, a key pressed while the keyboard is
/// in its page (the address bar, Tab), or Solanum handing it over because the user went to its tab or site (handOver).
/// Never because its page asked (an element's focus(), as sign-in pages do as they load and page_act's fill does), and
/// never while it isn't showing: WebKit would make it the window's first responder even in a tab in the background or
/// parked out of sight (AgentPages.layOut), and what the user typed into their terminal would go into the page.
/// The refusal is the window's (TerminalNSWindow.makeFirstResponder), before anything resigns.
final class PageWebView: WKWebView {
    private var handedOver = false

    /// Solanum gives this the keyboard now, for the user: good until this turn of the run loop ends.
    func handOver() {
        handedOver = true
        DispatchQueue.main.async { [weak self] in self?.handedOver = false }
    }

    /// Whether it may take the keyboard now.
    var mayTakeKeyboard: Bool { showing && (handedOver || fromUser) }

    /// In a window, not hidden, and at least partly inside the window (not parked off where nothing shows).
    private var showing: Bool {
        guard let win = window, let content = win.contentView, !isHiddenOrHasHiddenAncestor else { return false }
        return content.bounds.intersects(convert(bounds, to: content))
    }

    /// The event being handled is the user's, aimed here: a click in it, or a key pressed in its page.
    private var fromUser: Bool {
        guard let e = NSApp.currentEvent, e.window === window else { return false }
        switch e.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: return bounds.contains(convert(e.locationInWindow, from: nil))
        case .keyDown:
            guard let page = superview, let fr = window?.firstResponder as? NSView else { return false }
            return fr.isDescendant(of: page)
        default: return false
        }
    }

    /// Debug aid (SOLANUM_DEBUG_PAGE_FOCUS=1): logs each time the window asks, and the answer.
    func logAsk() {
        guard ProcessInfo.processInfo.environment["SOLANUM_DEBUG_PAGE_FOCUS"] != nil else { return }
        let e = NSApp.currentEvent
        FileHandle.standardError.write("page focus: may=\(mayTakeKeyboard) showing=\(showing) handed=\(handedOver) event=\(e.map { "\($0.type.rawValue) at \(convert($0.locationInWindow, from: nil))" } ?? "none")\n".data(using: .utf8)!)
    }
}
