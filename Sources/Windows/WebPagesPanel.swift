import CCanvas
import Foundation
import WinSDK

/// The Web Pages extension's page, in a sub-tab above a tab's terminal as the Mac's is: a bar of the saved sites (one
/// chip each, the one shown picked out) and "Add Site…"; under it back, forward and reload and the address, dim; and the
/// site itself, in a WebView2 page (WebPagesView) placed over the rest. A site that can't be reached, a certificate
/// that isn't trusted, plain http to a public address and a missing WebView2 runtime each get a page of their own
/// drawn here instead.
final class WebPagesPanel: ColumnPanel {
    var invalidate: () -> Void = {}
    /// The window's menus, a question asked in the palette, and a question with buttons.
    var showMenu: (_ items: [MenuItem], _ x: Float, _ y: Float) -> Void = { _, _, _ in }
    var askText: (_ placeholder: String, _ text: String, _ live: @escaping (String) -> [PaletteItem]) -> Void = { _, _, _ in }
    var ask: (DialogModel) -> Void = { _ in }
    var copy: (String) -> Void = { _ in }
    var openInBrowser: (String) -> Void = { _ in }
    /// The page was clicked and has the keyboard: its tab should be the one with it.
    var tookKeyboard: () -> Void = {}
    /// When the page was last given the keyboard by its tab being shown, until it says it has it, which is a moment later:
    /// by then another tab may be.
    private var gaveKeyboard: Date?
    var wasGivenKeyboard: Bool { gaveKeyboard.map { Date().timeIntervalSince($0) < 1 } ?? false }
    /// One of Solanum's shortcuts pressed in the page: true if the window took it.
    var shortcut: (_ key: Int32, _ shift: Bool, _ ctrl: Bool, _ alt: Bool) -> Bool = { _, _, _, _ in false }

    enum State: Equatable {
        /// No site to show (none saved yet).
        case empty
        /// The site is loading or loaded: the web page shows.
        case page
        /// Nothing answered (lastError says how WebView2 put it).
        case unreachable
        /// Its certificate isn't trusted: its fingerprint, for the host and port it's for.
        case untrusted(fingerprint: String, host: String, port: Int)
        /// Plain http to a public address, which isn't loaded: the address.
        case insecure(String)
        /// Not loaded, for this reason (an address that isn't one).
        case refused(String)
        /// Didn't load for another reason (WebView2's COREWEBVIEW2_WEB_ERROR_STATUS).
        case loadFailed(Int32)
        case noRuntime
        /// WebView2 couldn't start (an HRESULT).
        case failed(Int32)
    }

    /// The window the page is a child window of.
    let parent: HWND
    private(set) var siteID: String?
    private(set) var state: State = .empty
    /// Each site's page, made the first time it's shown: each in a WebView2 profile of its own (the site's id), so no
    /// site shares another's cookies, cache, connections or accepted certificates.
    private var webs: [String: WebPagesView] = [:]
    private var web: WebPagesView? { siteID.flatMap { webs[$0] } }
    /// Where the page goes, from the last frame drawn; and that frame (see `placeAll`).
    private(set) var webArea: UIRect?
    private var drawnFrame = -1
    private(set) var webShown = false
    /// The page has the keyboard.
    private(set) var hasKeyboard = false
    /// An untrusted certificate met while loading, which the load failing shows as the trust page.
    private var refusedCertificate: (fingerprint: String, host: String, port: Int)?
    /// The address being loaded, for Retry and after trusting.
    private var loadingURL: String?
    /// A download started since the last page was asked for: that navigation ends in a download, not a page.
    private var downloadSinceStart = false
    /// A download's note at the page's foot: "Saved report.pdf to Downloads", which shows it in Explorer (path), or
    /// why it couldn't be (no path).
    private(set) var note: (text: String, path: String?)?
    /// How WebView2 said the last page that didn't load failed (COREWEBVIEW2_WEB_ERROR_STATUS).
    private(set) var lastError: Int32 = 0
    /// The address being typed in the bar, while it is.
    private var addressEdit: TextFieldState?
    private(set) var lastDownload: String?
    /// The buttons drawn last frame, by what they do, and the one under the pointer.
    var parts: [(id: String, rect: UIRect)] = []
    private(set) var hovered: String?

    /// For tests: where the WebView2 profile goes (else %LOCALAPPDATA%\Solanum\WebView2).
    nonisolated(unsafe) static var userDataOverride: String?
    nonisolated(unsafe) private static var frame = 0
    nonisolated(unsafe) private static var all: [Weak] = []
    private struct Weak { weak var panel: WebPagesPanel? }

    init(parent: HWND, site: String?) {
        self.parent = parent
        siteID = site
        // A page an agent opened (open_page) starts as its, on its site.
        agentUse = Self.starting
        Self.starting = nil
        Self.all = Self.all.filter { $0.panel != nil } + [Weak(panel: self)]
    }

    /// Its page or tab is closed: the keyboard comes back to the window first, wherever in a page it was (a page's
    /// window going while it has the keyboard leaves it with no window at all, and what's typed next goes nowhere), and
    /// the pages go at once rather than when the tab finally does (once its shell has exited).
    func closePages() {
        let focus = GetFocus()
        if hasKeyboard || (focus != nil && focus != parent && IsChild(parent, focus)) { SetFocus(parent) }
        hasKeyboard = false
        webShown = false
        addressEdit = nil
        webs.values.forEach { $0.close() }
    }

    deinit {
        if hasKeyboard { SetFocus(parent) }
        webs.values.forEach { $0.close() }
        // An agent's own sites (by address) go with their page.
        for id in webs.keys where WebPagesStore.isAgentSite(id) { WebPagesStore.removeAgentSite(id) }
    }

    /// Every page redraws after the sites change (in any page, or from the palette).
    static func sitesChanged() {
        for case let panel? in all.map(\.panel) {
            // A site removed: its page goes.
            for id in panel.webs.keys where WebPagesStore.site(id) == nil {
                panel.webs[id]?.close()
                panel.webs[id] = nil
            }
            if let id = panel.siteID, WebPagesStore.site(id) == nil {
                panel.siteID = nil
                panel.webShown = false
                panel.show(nil)
            }
            panel.invalidate()
        }
    }

    var site: WebSite? { WebPagesStore.site(siteID) }

    /// What its tab saves of it, as the Mac's: the site shown and where; an agent's page by address, all of it.
    var saved: SavedSession.Page {
        var p = SavedSession.Page(path: "", page: WindowsExtensions.webPages.id)
        guard let id = siteID, let site else { return p }
        p.site = id
        let at = address.isEmpty ? WebPagesStore.lastURL[id] : address
        p.url = at
        if WebPagesStore.isAgentSite(id) { (p.name, p.address) = (site.name, site.url) }
        if let use = agentUse, use.site == id { (p.agentPane, p.agentID) = (use.pane, use.id) }
        return p
    }
    /// What its sub-tab, and a tab of its own, say: the site's name ("PiDrop"), as the Mac's; an agent's page, its title.
    var tabTitle: String? { agentUse == nil ? site?.name : PageTools.names([agentPlace]).first }
    /// The Mac's dimText.
    private static let dimAlpha: Float = 0.55
    var title: String { web?.title ?? "" }
    var address: String { web?.url ?? "" }
    var isReady: Bool { web?.isReady ?? false }

    // MARK: Showing a site

    /// Shows a site (by id), or with nil the one shown last, else the first.
    func show(_ id: String?) {
        let wanted = WebPagesStore.site(id) ?? WebPagesStore.site(siteID) ?? WebPagesStore.site(WebPagesStore.lastSite) ?? WebPagesStore.sites.first
        guard let wanted else {
            siteID = nil
            state = .empty
            invalidate()
            return
        }
        addressEdit = nil
        // The site shown before keeps its page, hidden, where it was left.
        if let id = siteID, id != wanted.id {
            if let at = web?.url, !at.isEmpty { WebPagesStore.lastURL[id] = at }
            web?.show(false)
            webShown = false
            if hasKeyboard { hasKeyboard = false; SetFocus(parent) }
            siteID = wanted.id
            if !WebPagesStore.isAgentSite(wanted.id) { WebPagesStore.lastSite = wanted.id }
            // Already open: it shows as it was.
            if let open = web, open.isReady, !open.url.isEmpty {
                state = .page
                loadingURL = open.url
                invalidate()
                return
            }
        }
        siteID = wanted.id
        if !WebPagesStore.isAgentSite(wanted.id) { WebPagesStore.lastSite = wanted.id }
        load(WebPagesStore.lastURL[wanted.id] ?? wanted.url)
    }

    private func load(_ url: String) {
        guard site != nil else { return }
        switch WebSites.validate(url) {
        case .failure(let problem):
            state = .refused(problem.message)
            invalidate()
            return
        case .success:
            break
        }
        guard WebPagesView.runtimeVersion != nil else {
            state = .noRuntime
            invalidate()
            return
        }
        if web == nil, let id = siteID { webs[id] = makeWeb(profile: id) }
        if let failure = web?.failure {
            state = .failed(failure)
            invalidate()
            return
        }
        refusedCertificate = nil
        loadingURL = url
        state = .page
        web?.navigate(url)
        invalidate()
    }

    private func makeWeb(profile: String) -> WebPagesView {
        let folder = Self.userDataOverride ?? ((ProcessInfo.processInfo.environment["LOCALAPPDATA"] ?? NSTemporaryDirectory()) + "\\Solanum\\WebView2")
        // An agent's site by address: one profile for every page agents open, apart from each saved site's, kept so what's
        // signed into there (an artifact's site) stays signed in, as on the Mac.
        let agents = WebPagesStore.isAgentSite(profile)
        let web = WebPagesView(parent: parent, userData: folder, profile: agents ? "agent-pages" : profile)
        // The agent's page: its console and network caught from its first request.
        if agentUse?.site == profile { web.agent = AgentPageSession() }
        // What a page tells counts only while it's the one shown (a site's page left behind can still finish loading).
        web.onReady = { [weak self, weak web] in
            guard let self, let web, web === self.web else { return }
            if let failure = web.failure { self.state = failure == Self.fileNotFound ? .noRuntime : .failed(failure) }
            self.invalidate()
        }
        let site = profile
        web.onStarting = { [weak self, weak web] url in
            guard let self, let web else { return true }
            return self.starting(url, for: site, shown: web === self.web)
        }
        web.onFinished = { [weak self, weak web] ok, error in
            guard let self, let web, web === self.web else { return }
            self.finished(ok, error)
        }
        web.onChanged = { [weak self, weak web] in
            self?.invalidate()
            if let self, let web, web === self.agentWeb {
                self.agentChanged()
                Self.redrawAgentBars()
            }
        }
        web.onCertificate = { [weak self, weak web] url, der in
            guard let self, let web else { return false }
            return self.certificate(url, der, for: site, shown: web === self.web)
        }
        web.onSaveAs = { name in
            // Taken: a file there, or a download still on its way to that name.
            let folder = FileOps.downloadsFolder
            let chosen = WebSites.downloadName(name) { taken in
                let path = WindowsPath.join(folder, taken)
                return FileManager.default.fileExists(atPath: path) || Self.saving.contains(path.lowercased())
            }
            let path = WindowsPath.join(folder, chosen)
            Self.saving.insert(path.lowercased())
            return path
        }
        web.onDownload = { [weak self] path, state in
            if state != Int32(SOL_WEB_DOWNLOAD_STARTED) { Self.saving.remove(path.lowercased()) }
            self?.downloaded(path, state)
        }
        web.onKey = { [weak self] key, shift, ctrl, alt in
            guard let self, Self.isSolanumShortcut(key, shift: shift, ctrl: ctrl, alt: alt) else { return false }
            return self.shortcut(key, shift, ctrl, alt)
        }
        web.onFocused = { [weak self] in
            self?.hasKeyboard = true
            self?.tookKeyboard()
            self?.gaveKeyboard = nil
        }
        web.onCaptured = { [weak self] hr in self?.captured?(hr) }
        return web
    }

    /// Downloads on their way, by their path (lowercased), in every page: their names are taken.
    nonisolated(unsafe) private static var saving: Set<String> = []

    /// HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND): what WebView2 says when its runtime isn't installed.
    private static let fileNotFound = Int32(bitPattern: 0x8007_0002)

    /// Keys Solanum keeps while the page has the keyboard: Ctrl+Shift with anything (the palette, Extensions, ...),
    /// Ctrl+Tab, Ctrl+T, Ctrl+W, Ctrl+1 to 9 and Ctrl+Page Up/Down. The rest are the page's (Ctrl+C, Ctrl+F, ...).
    static func isSolanumShortcut(_ key: Int32, shift: Bool, ctrl: Bool, alt: Bool) -> Bool {
        guard ctrl, !alt else { return false }
        if shift { return ![Win.VK_SHIFT, Win.VK_CONTROL].contains(key) }
        return [Win.VK_TAB, 0x54, 0x57, 0x21, 0x22].contains(key) || (0x31...0x39).contains(key)
    }

    /// Plain http goes only to this computer and the local network; other addresses (about:blank, data:) load.
    private func starting(_ url: String, for site: String, shown: Bool) -> Bool {
        guard let u = URL(string: url), let scheme = u.scheme?.lowercased() else { return true }
        if scheme == "http" && !WebSites.allowsInsecure(u) {
            guard shown else { return false }
            state = .insecure(url)
            invalidate()
            return false
        }
        if (scheme == "http" || scheme == "https") && shown {
            refusedCertificate = nil
            downloadSinceStart = false
            loadingURL = url
            if case .insecure = state { state = .page }
        }
        return true
    }

    private func finished(_ ok: Bool, _ error: Int32) {
        if ok {
            state = .page
            if let id = siteID, let at = web?.url, !at.isEmpty { WebPagesStore.lastURL[id] = at }
            // A pinned site's favicon, for its shortcut, the first time its page loads.
            if let site, let web { WebShortcuts.fetchIfNeeded(site, from: web) }
        } else if downloadSinceStart || isDownload() {
            // A link to a file: it downloads, and the page it was on stays.
            downloadSinceStart = false
            if let at = web?.url, !at.isEmpty { loadingURL = at }
        } else if let c = refusedCertificate {
            state = .untrusted(fingerprint: c.fingerprint, host: c.host, port: c.port)
        } else if case .insecure = state {
            // Stopped here (plain http to a public address): its page stays.
        } else if error == 14 {
            // Stopped (Esc, or another page asked for): nothing to say.
        } else {
            lastError = error
            state = Self.isUnreachable(error) || error == 0 ? .unreachable : .loadFailed(error)
        }
        invalidate()
    }

    /// A navigation that failed while the page it left is still showing: one that became a download (WebView2 says it
    /// failed before it says the download started). One that really failed shows its error in place of the page, so the
    /// page's address is then the one asked for.
    private func isDownload() -> Bool {
        guard let at = web?.url, !at.isEmpty, at != "about:blank", let asked = loadingURL else { return false }
        return at != asked
    }

    /// An untrusted certificate: accepted only when the site whose page met it has pinned exactly it, for that host and
    /// port.
    private func certificate(_ url: String, _ der: [UInt8], for id: String, shown: Bool) -> Bool {
        let fingerprint = WebSites.fingerprint(der)
        guard let u = URL(string: url), let host = WebSites.host(of: u) else { return false }
        let port = WebSites.port(of: u)
        if WebPagesStore.site(id)?.trusts(fingerprint, host: host, port: port) == true { return true }
        // An agent's page by address: one the user trusted for that host and port on a saved site of theirs.
        if WebPagesStore.isAgentSite(id), WebPagesStore.sites.contains(where: { $0.trusts(fingerprint, host: host, port: port) }) { return true }
        if shown { refusedCertificate = (fingerprint, host, port) }
        return false
    }

    /// Trusts the certificate the trust page shows, for this site at that host and port, and loads it again.
    func trustCertificate() {
        guard case .untrusted(let fingerprint, let host, let port) = state, let id = siteID else { return }
        WebPagesStore.update { sites in
            if let i = sites.firstIndex(where: { $0.id == id }) { sites[i].trust(fingerprint, host: host, port: port) }
        }
        retry()
    }

    func retry() {
        guard let site else { return show(nil) }
        load(loadingURL ?? WebPagesStore.lastURL[site.id] ?? site.url)
    }

    private func downloaded(_ path: String, _ state: Int32) {
        let name = WindowsPath.name(path)
        switch state {
        case Int32(SOL_WEB_DOWNLOAD_STARTED):
            downloadSinceStart = true
        case Int32(SOL_WEB_DOWNLOAD_DONE):
            lastDownload = path
            showNote("Saved \(name) to Downloads", path: path)
        default: showNote("Couldn't download \(name)", path: nil)
        }
        invalidate()
    }

    // MARK: Placing the page

    /// After each whole frame a window draws: every Web Pages page in it shows where its page was drawn, if it was
    /// (its sub-tab showing, in a tab that's showing), with nothing of the window's over it (a menu, the palette, a
    /// question); else it's hidden. `keyboard`: which page should have the keyboard.
    static func placeAll(in panes: [TerminalPane], overlaid: Bool, keyboard: (TerminalPane) -> Bool) {
        for pane in panes {
            for item in pane.editors {
                guard let panel = item.panel as? WebPagesPanel else { continue }
                let drawn = panel.drawnFrame == frame
                panel.place(shown: drawn && !overlaid, keyboard: drawn && keyboard(pane) && pane.panel === panel)
                // The cards drawn over it show through it (a page is a window of its own, over the window's drawing).
                if panel.webShown, let area = panel.webArea { panel.web?.cut(cards.filter { $0.rect.x < area.maxX && $0.rect.maxX > area.x && $0.rect.y < area.maxY && $0.rect.maxY > area.y }) }
            }
        }
        cards = []
        frame += 1
    }

    /// Cards the window drew this frame over what's under them (PromptChangesPanel.card: the agents pill, the
    /// files-changed pill, their lists), in its pixels with their corners' radius: a page under one has a hole there.
    nonisolated(unsafe) private static var cards: [(rect: UIRect, radius: Float)] = []

    /// A card drawn over the window's content this frame (see `cards`).
    static func drawnOver(_ r: UIRect, radius: Float) { cards.append((r, radius)) }

    /// A paint starts: the cards are this paint's (one that only redraws the status bar doesn't place pages).
    static func paintBegins() {
        cards.removeAll(keepingCapacity: true)
        if let card = cardForTest { cards.append(card) }
    }

    /// For tests: a card each paint draws (as the agents pill would).
    nonisolated(unsafe) static var cardForTest: (rect: UIRect, radius: Float)?

    /// Whether a point of the window is on a web page that's showing.
    static func covers(_ x: Float, _ y: Float, in panes: [TerminalPane]) -> Bool {
        panes.contains { pane in
            pane.editors.contains { item in
                guard let panel = item.panel as? WebPagesPanel, panel.webShown, let r = panel.webArea else { return false }
                return r.contains(x, y)
            }
        }
    }

    private func place(shown wanted: Bool, keyboard: Bool) {
        let shown = wanted && state == .page && webArea != nil
        if let web, let r = webArea, shown { web.place(r) }
        if shown != webShown {
            webShown = shown
            // Parked for an agent (see `park`), it stays drawing off where anything shows.
            if shown || !isParked { web?.show(shown) } else { parkWeb() }
        }
        if keyboard && shown && !hasKeyboard && addressEdit == nil && GetForegroundWindow() == parent {
            gaveKeyboard = Date()
            web?.focus()
        } else if hasKeyboard && !(keyboard && shown) {
            // Back to the window, which has the keyboard everywhere else.
            hasKeyboard = false
            SetFocus(parent)
        }
    }

    // MARK: Drawing

    /// The bar's height, as the Mac's WebBar: the chips' row, then the address row.
    static let barHeight: Float = 78

    private func layout(_ a: UIRect, _ s: Float) -> (bar: UIRect, web: UIRect) {
        let bar = UIRect(x: a.x, y: a.y, width: a.width, height: (Self.barHeight * s).rounded())
        return (bar, UIRect(x: a.x, y: bar.maxY, width: a.width, height: max(a.maxY - bar.maxY, 0)))
    }

    /// The bar's colour: the tab bar's wash of the theme's chrome colour, as the Mac's (Theme.tabBarTint).
    private var barTint: UInt32 { TerminalPalette.mix(TerminalPalette.chrome, TerminalPalette.page, TerminalPalette.isDark ? 0.42 : 0.09) }
    private var borderAlpha: Float { TerminalPalette.isDark ? 0.10 : 0.14 }

    /// The address the bar shows: where the page is, or the one that failed (the Mac's shownAddress).
    var shownAddress: String? {
        guard let site else { return nil }
        switch state {
        case .page: return address.isEmpty ? (loadingURL ?? WebPagesStore.lastURL[site.id] ?? site.url) : address
        case .untrusted(_, let host, let port): return "https://\(WebSites.origin(host: host, port: port))/"
        case .insecure(let url): return url
        default: return loadingURL ?? site.url
        }
    }

    /// The chips drawn last frame (for their menus, under them), the sites that didn't fit, and the address's box.
    private var chips: [(id: String, rect: UIRect)] = []
    private var hiddenSites: [WebSite] = []
    private var addressRect: UIRect?

    func draw(on canvas: Canvas, in a: UIRect, scale s: Float) {
        let p = PanelPaint(canvas: canvas, scale: s), c = canvas.raw, fg = TerminalPalette.foreground, accent = TerminalPalette.accent
        p.backdrop(a, TerminalPalette.page)
        sol_canvas_push_clip(c, a.x, a.y, a.width, a.height)
        defer { sol_canvas_pop_clip(c) }
        drawnFrame = Self.frame
        parts = []
        chips = []
        let (bar, webRect) = layout(a, s)
        webArea = webRect
        checkAgentGone()
        sol_canvas_fill_rect(c, bar.x, bar.y, bar.width, bar.height, barTint, 1)
        sol_canvas_fill_rect(c, bar.x, bar.maxY - 1, bar.width, 1, fg, borderAlpha)

        // The sites, a chip each, then "+ Add site…"; those that don't fit go under "N more".
        let pad = 14 * s, chipH = (28 * s).rounded(), chipY = (bar.y + 8 * s).rounded(), round = chipH / 2
        let addTitle = "Add site\u{2026}"
        let addW = p.width(addTitle, pixels: 12.5) + 36 * s
        func picked(_ r: UIRect) {
            sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, round, accent, TerminalPalette.isDark ? 0.22 : 0.16)
            sol_canvas_stroke_rounded(c, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, round, accent, 0.55, 1)
        }
        var x = bar.x + pad
        // An agent's page has that agent's pages there, not the user's sites (WebPagesOfAgentWindows.swift).
        let agents = agentUse != nil, sites = agents ? [] : WebPagesStore.sites
        if agents { drawAgentPages(p, bar: bar, pad: pad, chipY: chipY, chipH: chipH) }
        hiddenSites = []
        for (i, site) in sites.enumerated() {
            let on = site.id == siteID
            let tw = min(200 * s, p.width(site.name, pixels: 12.5, semibold: on)) + 38 * s
            let room = bar.maxX - pad - addW - 8 * s - (i < sites.count - 1 ? 90 * s : 0)
            if x + tw > room && !chips.isEmpty { hiddenSites = Array(sites[i...]); break }
            let r = UIRect(x: x, y: chipY, width: tw, height: chipH)
            let id = "site:" + site.id, xid = "chipx:" + site.id
            if on { picked(r) } else { sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, round, fg, hovered == id ? 0.10 : 0.05) }
            let secure = site.address?.scheme?.lowercased() == "https"
            p.icon(secure ? 0xE72E : 0xE774, UIRect(x: r.x + 10 * s, y: r.y, width: 14 * s, height: r.height), pixels: 9.5,
                   color: on ? accent : nil, alpha: on ? 1 : 0.55)
            // Pointed at: an × at its end to remove the site (asked first), over the end of its name.
            let hot = hovered == id || hovered == xid
            p.label(site.name, UIRect(x: r.x + 27 * s, y: r.y, width: tw - 35 * s - (hot ? 14 * s : 0), height: r.height), pixels: 12.5,
                    semibold: on, alpha: on ? 1 : 0.85)
            parts.append((id, r))
            if hot {
                let xr = UIRect(x: r.maxX - 22 * s, y: (r.y + r.height / 2 - 8 * s).rounded(), width: 16 * s, height: 16 * s)
                if hovered == xid { sol_canvas_fill_rounded(c, xr.x, xr.y, xr.width, xr.height, 8 * s, fg, 0.14) }
                p.icon(0xE711, xr, pixels: 8, alpha: hovered == xid ? 0.95 : 0.6)
                parts.append((xid, UIRect(x: xr.x - 2 * s, y: xr.y - 2 * s, width: xr.width + 4 * s, height: xr.height + 4 * s)))
            }
            chips.append((site.id, r))
            x += tw + 6 * s
        }
        if !hiddenSites.isEmpty {
            let label = "\(hiddenSites.count) more"
            let r = UIRect(x: x, y: chipY, width: p.width(label, pixels: 12.5) + 34 * s, height: chipH)
            sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, round, fg, hovered == "more" ? 0.10 : 0.05)
            p.label(label, UIRect(x: r.x + 12 * s, y: r.y, width: r.width - 30 * s, height: r.height), pixels: 12.5, alpha: 0.85)
            p.icon(0xE70D, UIRect(x: r.maxX - 20 * s, y: r.y, width: 12 * s, height: r.height), pixels: 8.5, alpha: 0.55)
            parts.append(("more", r))
            x = r.maxX + 6 * s
        }
        if !agents {
            let add = UIRect(x: x, y: chipY, width: addW, height: chipH)
            if hovered == "add" { sol_canvas_fill_rounded(c, add.x, add.y, add.width, add.height, round, fg, 0.07) }
            p.icon(0xE710, UIRect(x: add.x + 10 * s, y: add.y, width: 14 * s, height: add.height), pixels: 10.5, color: accent)
            p.label(addTitle, UIRect(x: add.x + 27 * s, y: add.y, width: addW - 30 * s, height: add.height), pixels: 12.5, color: accent)
            parts.append(("add", add))
        }

        // Back, forward, reload (stop while loading), the shortcut's pin, the address, Open in Browser.
        let y = (bar.y + 42 * s).rounded(), b = (28 * s).rounded()
        var bx = bar.x + pad - 4 * s
        let problem = state != .page && state != .empty
        let loading = state == .page && web?.isLoading == true
        let pinned = site?.pinned == true
        let buttons: [(String, UInt16, Bool)] = [
            ("back", 0xE76B, (web?.canGoBack ?? false) || (problem && !(web?.url.isEmpty ?? true))),
            ("forward", 0xE76C, web?.canGoForward ?? false),
            ("reload", loading ? 0xE711 : 0xE72C, site != nil),
            ("pin", pinned ? 0xE840 : 0xE718, site != nil && !WebPagesStore.isAgentSite(siteID)),
        ]
        for (id, glyph, enabled) in buttons {
            let r = UIRect(x: bx, y: y, width: b, height: b)
            if enabled && hovered == id { sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, 6 * s, fg, 0.08) }
            let on = id == "pin" && pinned
            p.icon(glyph, r, pixels: 11.5, color: on ? accent : nil, alpha: on ? 1 : enabled ? 0.85 : 0.22)
            if enabled { parts.append((id, r)) }
            bx += 30 * s
        }
        addressRect = nil
        if let shown = shownAddress {
            let ax = bx + 8 * s
            p.icon(shown.lowercased().hasPrefix("https:") ? 0xE72E : 0xE785, UIRect(x: ax, y: y, width: 12 * s, height: b), pixels: 10, alpha: 0.55)
            let ar = UIRect(x: ax + 14 * s, y: y + 2 * s, width: max(0, bar.maxX - ax - 14 * s - pad - 36 * s), height: 24 * s)
            addressRect = ar
            if let edit = addressEdit {
                // Being typed in: a field over where it reads, all of it selected to start.
                let f = UIRect(x: ar.x, y: ar.y + 2 * s, width: ar.width, height: ar.height - 2 * s)
                sol_canvas_fill_rounded(c, f.x, f.y, f.width, f.height, 6 * s, TerminalPalette.mix(fg, TerminalPalette.background, 0.1), 1)
                FieldPainter(canvas: canvas, scale: s, pixels: 11.5)
                    .draw(edit, in: UIRect(x: f.x + 6 * s, y: f.y, width: f.width - 12 * s, height: f.height), focused: true, caretInset: 4, id: "web-address")
            } else {
                if hovered == "address" { sol_canvas_fill_rounded(c, ar.x, ar.y, ar.width, ar.height, 6 * s, fg, 0.06) }
                p.label(shown, UIRect(x: ax + 18 * s, y: ar.y, width: max(0, ar.width - 8 * s), height: ar.height), pixels: 11.5, mono: true, alpha: Self.dimAlpha)
                parts.append(("address", ar))
            }
            let open = UIRect(x: bar.maxX - pad - b, y: y, width: b, height: b)
            if hovered == "browser" { sol_canvas_fill_rounded(c, open.x, open.y, open.width, open.height, 6 * s, fg, 0.08) }
            p.icon(0xE8A7, open, pixels: 12, alpha: 0.75)
            parts.append(("browser", open))
        }
        // Loading, along the bar's foot (WebView2 doesn't say how far along it is).
        if loading { sol_canvas_fill_rect(c, bar.x, bar.maxY - 2 * s, (bar.width * 0.3).rounded(), 2 * s, accent, 1) }

        if state != .page { drawMessage(p, canvas: canvas, in: webRect, scale: s) }
        drawToast(p, canvas: canvas, in: a, scale: s)
    }

    /// A button as the Mac's pages draw them (PageCanvas.button): its words, with a glyph before them; the accent for
    /// the main one, a red wash for a dangerous one, else a faint fill with a border. Its width.
    @discardableResult
    private func pageButton(_ p: PanelPaint, _ title: String, id: String, x: Float, y: Float, glyph: UInt16? = nil, style: ButtonStyle = .secondary) -> Float {
        let s = p.scale, c = p.canvas.raw, fg = TerminalPalette.foreground, h = (32 * s).rounded()
        let w = p.width(title, pixels: 12, semibold: true) + (glyph == nil ? 24 : 40) * s
        let r = UIRect(x: x, y: y, width: w, height: h), hot = hovered == id
        let ink: UInt32, inkAlpha: Float
        switch style {
        case .primary:
            sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, 8 * s, TerminalPalette.accent, hot ? 0.9 : 1)
            let light = HexColor(rgb: TerminalPalette.accent).luminance > 0.55
            ink = light ? 0x000000 : 0xFFFFFF
            inkAlpha = light ? 0.85 : 1
        case .secondary:
            sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, 8 * s, fg, hot ? 0.12 : 0.07)
            sol_canvas_stroke_rounded(c, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 8 * s, fg, borderAlpha, 1)
            ink = fg
            inkAlpha = 1
        case .danger:
            let red = TerminalPalette.ansi[1]
            sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, 8 * s, red, hot ? 0.22 : 0.14)
            ink = TerminalPalette.isDark ? red : TerminalPalette.mix(0x000000, red, 0.25)
            inkAlpha = 1
        }
        var tx = r.x + 12 * s
        if let glyph {
            p.icon(glyph, UIRect(x: tx, y: r.y, width: 14 * s, height: h), pixels: 11.5, color: ink, alpha: inkAlpha)
            tx += 18 * s
        }
        p.label(title, UIRect(x: tx, y: r.y, width: r.maxX - tx - 8 * s, height: h), pixels: 12, semibold: true, color: ink, alpha: inkAlpha)
        parts.append(("msg:" + id, r))
        return w
    }
    private enum ButtonStyle { case primary, secondary, danger }

    /// What shows where the page would, as the Mac's WebNotice: no sites yet, a certificate to decide on, a site that
    /// doesn't answer, a plain http address that isn't allowed, a page that didn't load; and Windows' own two, WebView2
    /// missing or not starting.
    private func drawMessage(_ p: PanelPaint, canvas: Canvas, in r: UIRect, scale s: Float) {
        let c = canvas.raw, fg = TerminalPalette.foreground
        let yellow = TerminalPalette.ansi[3], red = TerminalPalette.ansi[1]
        sol_canvas_backdrop_rect(c, r.x, r.y, r.width, r.height, TerminalPalette.background)
        sol_canvas_push_clip(c, r.x, r.y, r.width, r.height)
        defer { sol_canvas_pop_clip(c) }
        let w = min(580 * s, r.width - 48 * s), x = (r.x + (r.width - w) / 2).rounded()
        var y = r.y + 28 * s
        func paragraph(_ t: String, pixels: Float, semibold: Bool = false, alpha: Float, at px: Float, width: Float) -> Float {
            let u = Array(t.utf16)
            return sol_canvas_paragraph(c, px, y, width, u, Int32(u.count), pixels * s, semibold ? 1 : 0, fg, alpha, 0)
        }
        // A tinted disc with the glyph in its colour, and the title beside it.
        func head(_ glyph: UInt16, _ color: UInt32, _ title: String) {
            let d = 38 * s
            sol_canvas_fill_ellipse(c, x + d / 2, y + d / 2, d / 2, d / 2, color, 0.16)
            p.icon(glyph, UIRect(x: x, y: y, width: d, height: d), pixels: 16, color: color)
            y += 7 * s
            let th = paragraph(title, pixels: 19, semibold: true, alpha: 1, at: x + 52 * s, width: w - 52 * s)
            y += max(31 * s, th) + 14 * s
        }
        func say(_ t: String, dim: Bool = false) { y += paragraph(t, pixels: 13, alpha: dim ? 0.55 : 0.85, at: x, width: w) + 12 * s }
        let name = site?.name ?? "the site"
        switch state {
        case .page: return
        case .empty:
            let icon = 52 * s
            ExtensionIconWindows.draw(WindowsExtensions.webPages.id, on: canvas, in: UIRect(x: x, y: y, width: icon, height: icon))
            y += 66 * s
            y += paragraph("Open your web apps beside the terminal", pixels: 19, semibold: true, alpha: 1, at: x, width: w) + 10 * s
            say("Save a site by name and address (a NAS, a router, a file drop, a dashboard) and it opens here, one chip each in the bar above.")
            say("Addresses on your own network (192.168.x.x, 10.x.x.x, name.local) can use plain http://; everything else needs https://. A self-signed certificate is shown to you to trust, once, for that site only.", dim: true)
            y += 6 * s
            pageButton(p, "Add Site\u{2026}", id: "add", x: x, y: y, glyph: 0xE710, style: .primary)
        case .untrusted(let fingerprint, let host, let port):
            let place = WebSites.origin(host: host, port: port)
            let agents = WebPagesStore.isAgentSite(siteID)
            let changed = !agents && site?.pins[place] != nil
            if agents {
                head(0xE72E, yellow, "This page's certificate isn't trusted")
                say("An agent opened \(place), which answered with a certificate Windows doesn't trust, as a device's own self-signed certificate is. Agents can't trust certificates. If this is your device, save it as a site of your own (Add Site\u{2026}) and trust its certificate there, after checking the fingerprint below: pages agents open at \(place) then accept that certificate too.")
            } else if changed {
                head(0xEA18, red, "This site's certificate has changed")
                say("You trusted a different certificate for \(place) before. If you didn't replace the certificate on that device, something else may be answering in its place: don't trust this one.")
            } else {
                head(0xE72E, yellow, "This site's certificate isn't trusted")
                say("\(place) answered with a certificate Windows doesn't trust, as a device's own self-signed certificate is. If this is your device, check that the fingerprint below is its certificate's, then trust it. It's trusted for \(name) at \(place) only, and you'll be asked again if it ever changes.")
            }
            p.label("SHA-256 FINGERPRINT", UIRect(x: x, y: y, width: w, height: 14 * s), pixels: 10, semibold: true, alpha: 0.55)
            y += 18 * s
            let pairs = WebSites.displayFingerprint(fingerprint).split(separator: ":")
            let lines = [pairs.prefix(16).joined(separator: ":"), pairs.dropFirst(16).joined(separator: ":")]
            let box = UIRect(x: x, y: y, width: w, height: 52 * s)
            sol_canvas_fill_rounded(c, box.x, box.y, box.width, box.height, 8 * s, TerminalPalette.surface, 1)
            sol_canvas_stroke_rounded(c, box.x + 0.5, box.y + 0.5, box.width - 1, box.height - 1, 8 * s, fg, borderAlpha, 1)
            for (i, l) in lines.enumerated() {
                p.label(l, UIRect(x: box.x + 12 * s, y: box.y + (9 + Float(i) * 17) * s, width: w - 24 * s, height: 16 * s), pixels: 11.5, semibold: true)
            }
            y = box.maxY + 18 * s
            var bx = x
            if agents {
                bx += pageButton(p, "Add Site\u{2026}", id: "add", x: bx, y: y, glyph: 0xE710) + 8 * s
            } else {
                bx += pageButton(p, changed ? "Trust the New Certificate for \(name)" : "Trust this certificate for \(name)", id: "trust", x: bx, y: y,
                                 glyph: 0xEA18, style: changed ? .danger : .primary) + 8 * s
            }
            pageButton(p, "Try Again", id: "retry", x: bx, y: y)
        case .unreachable:
            head(0xE871, yellow, "Can't reach \(name): are you on the network it's on?")
            let at = loadingURL ?? site?.url ?? ""
            let place = URL(string: at).flatMap { u in WebSites.host(of: u).map { WebSites.origin(host: $0, port: WebSites.port(of: u)) } } ?? at
            say("Nothing answered at \(place). If it's a device at home or at work, check that you're on its network (or its VPN) and that it's turned on.")
            say(Self.describe(lastError), dim: true)
            y += 4 * s
            pageButton(p, "Retry", id: "retry", x: x, y: y, glyph: 0xE72C, style: .primary)
        case .insecure(let url):
            let host = URL(string: url).flatMap { WebSites.host(of: $0) } ?? url
            head(0xE7BA, red, "Plain http:// isn't allowed to \(host)")
            say("Unencrypted pages open only from addresses on your own network (like 192.168.x.x, 10.x.x.x or name.local), where nobody between you and the device can read or change them. Use this site's https:// address instead.")
            say(url, dim: true)
            y += 4 * s
            if !(web?.url.isEmpty ?? true) { pageButton(p, "Back", id: "back", x: x, y: y, glyph: 0xE76B) }
        case .refused(let message):
            head(0xE7BA, red, "\(name) wasn't opened")
            say(message)
            say(site?.url ?? "", dim: true)
            y += 4 * s
            pageButton(p, "Change Address\u{2026}", id: "edit", x: x, y: y)
        case .loadFailed(let status):
            head(0xE7BA, yellow, "Couldn't open \(name)")
            say(Self.describe(status))
            say(loadingURL ?? site?.url ?? "", dim: true)
            y += 4 * s
            pageButton(p, "Retry", id: "retry", x: x, y: y, glyph: 0xE72C, style: .primary)
        case .noRuntime:
            head(0xE7BA, yellow, "Web Pages needs Microsoft Edge WebView2")
            say("Sites open in WebView2, the part of Microsoft Edge that shows web pages in apps. It comes with Windows 11 and most of Windows 10, but isn't on this PC. Install the Evergreen Runtime, then try again.")
            y += 4 * s
            let bw = pageButton(p, "Get WebView2", id: "install", x: x, y: y, style: .primary)
            pageButton(p, "Try Again", id: "retry", x: x + bw + 8 * s, y: y)
        case .failed(let hr):
            head(0xE7BA, yellow, "The page couldn't start")
            say("WebView2 said 0x\(String(UInt32(bitPattern: hr), radix: 16, uppercase: true)).")
            y += 4 * s
            pageButton(p, "Try Again", id: "retry", x: x, y: y, style: .primary)
        }
    }

    /// WebView2's reason a page didn't load (COREWEBVIEW2_WEB_ERROR_STATUS), in words.
    static func describe(_ status: Int32) -> String {
        switch status {
        case 6: return "The server can't be reached."
        case 7: return "The request timed out."
        case 8: return "The server's answer wasn't understood."
        case 9: return "The connection was stopped."
        case 10: return "The connection was reset."
        case 11: return "The connection was lost."
        case 12: return "Could not connect to the server."
        case 13: return "A server with the specified hostname could not be found."
        case 15: return "Too many redirects."
        case 17, 18: return "The server asked to sign in."
        case 1, 2, 3, 4, 5: return "The server's certificate isn't valid."
        default: return "Something went wrong (WebView2 said \(status))."
        }
    }

    /// WebView2's reasons that mean nothing answered (the Mac's unreachable errors): the rest are "Couldn't open".
    static func isUnreachable(_ status: Int32) -> Bool { [6, 7, 9, 10, 11, 12, 13].contains(status) }

    /// A download's note at the page's foot, as the Mac's WebToast: "Saved report.pdf to Downloads" with Show in
    /// Explorer, or that it couldn't be saved; for eight seconds, or until clicked. The page has a hole there.
    private func drawToast(_ p: PanelPaint, canvas: Canvas, in a: UIRect, scale s: Float) {
        guard let note else { return }
        let c = canvas.raw, fg = TerminalPalette.foreground
        let w = min(460 * s, a.width - 32 * s), h = (44 * s).rounded()
        let r = UIRect(x: (a.x + 16 * s).rounded(), y: (a.maxY - 16 * s - h).rounded(), width: w, height: h)
        Self.drawnOver(r, radius: 8 * s)
        sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, 8 * s, TerminalPalette.mix(TerminalPalette.background, TerminalPalette.surface, 0.5), 1)
        sol_canvas_stroke_rounded(c, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 8 * s, fg, borderAlpha, 1)
        if note.path != nil {
            p.icon(0xE896, UIRect(x: r.x + 12 * s, y: r.y, width: 18 * s, height: h), pixels: 14, color: TerminalPalette.ansi[2])
            let link = "Show in Explorer", lw = p.width(link, pixels: 12.5) + 20 * s
            p.label(note.text, UIRect(x: r.x + 38 * s, y: r.y, width: r.width - 38 * s - lw - 30 * s, height: h), pixels: 12.5)
            p.label(link, UIRect(x: r.maxX - lw - 24 * s, y: r.y, width: lw, height: h), pixels: 12.5, color: TerminalPalette.accent)
        } else {
            p.icon(0xE7BA, UIRect(x: r.x + 12 * s, y: r.y, width: 18 * s, height: h), pixels: 13, color: TerminalPalette.ansi[1])
            p.label(note.text, UIRect(x: r.x + 38 * s, y: r.y, width: r.width - 70 * s, height: h), pixels: 12.5)
        }
        p.icon(0xE711, UIRect(x: r.maxX - 24 * s, y: r.y, width: 14 * s, height: h), pixels: 9, alpha: 0.55)
        parts.append(("toast", r))
    }

    // MARK: Mouse and keys

    func mouse(_ message: UINT, x: Float, y: Float, in area: UIRect, scale: Float) -> Bool {
        let under = parts.last { $0.rect.contains(x, y) }?.id
        if under != hovered {
            hovered = under
            invalidate()
        }
        // A press anywhere but the address field ends typing there, going nowhere.
        if addressEdit != nil, message == Win.WM_LBUTTONDOWN || message == Win.WM_RBUTTONDOWN, !(addressRect?.contains(x, y) ?? false) {
            endEditingAddress(go: false)
        }
        if message == Win.WM_RBUTTONUP {
            if let id = under, id.hasPrefix("agent:") || id.hasPrefix("agentx:") { agentPageMenu(id) }
            if let id = under, id.hasPrefix("site:") || id.hasPrefix("chipx:") { siteMenu(String(id.drop { $0 != ":" }.dropFirst())) }
            return true
        }
        guard message == Win.WM_LBUTTONUP, let id = under else { return message != Win.WM_MOUSEMOVE }
        press(id)
        return true
    }

    func mouseLeft() {
        if hovered != nil { hovered = nil; invalidate() }
    }

    /// What a button does, by its id (the tests press them too).
    func press(_ id: String) {
        switch id {
        case "add", "msg:add": addSite()
        case "back", "msg:back": goBack()
        case "forward": web?.forward()
        case "reload": reload()
        case "msg:retry": retry()
        case "pin": if let site { setPinned(site.id, !site.pinned) }
        case "address": beginEditingAddress()
        case "browser": if let at = shownAddress { openInBrowser(at) }
        case "more": showHiddenSites()
        case "toast":
            if let path = note?.path { FileOps.onReveal(path) }
            note = nil
        case "msg:trust": trustCertificate()
        case "msg:edit": if let id = siteID { editAddress(id) }
        case "msg:install": openInBrowser("https://developer.microsoft.com/microsoft-edge/webview2/")
        default:
            if pressAgentPage(id) { break }
            if id.hasPrefix("chipx:") { remove(String(id.dropFirst(6))) }
            else if id.hasPrefix("site:") { show(String(id.dropFirst(5))) }
        }
        invalidate()
    }

    /// From a notice, back to the page that was there before it; else the page's own Back.
    func goBack() {
        if state != .page && state != .empty, web?.isReady == true, !(web?.url.isEmpty ?? true) {
            state = .page
            loadingURL = web?.url
            return invalidate()
        }
        web?.back()
    }

    /// The sites that didn't fit, under "N more": the one showing ticked, each with its address.
    private func showHiddenSites() {
        guard let r = parts.first(where: { $0.id == "more" })?.rect else { return }
        if agentUse != nil { return listAgentPages(under: r) }
        let items = hiddenSites.map { site in
            MenuItem(title: site.name, isChecked: site.id == siteID, detail: site.url) { [weak self] in self?.show(site.id) }
        }
        showMenu(items, r.x, r.maxY + 4)
    }

    func scroll(lines: Int, x: Float, y: Float, in area: UIRect, scale: Float) {}

    func key(_ key: Int32, shift: Bool, ctrl: Bool) -> Bool {
        if addressEdit != nil {
            // Enter goes there, Esc doesn't; the rest are the field's.
            if key == Win.VK_RETURN { endEditingAddress(go: true); return true }
            if key == Win.VK_ESCAPE { endEditingAddress(go: false); return true }
            guard var field = addressEdit else { return false }
            let result = field.key(key, shift: shift, ctrl: ctrl)
            addressEdit = field
            invalidate()
            return result != .pass || ctrl
        }
        // F5 and Ctrl+R reload, as in a browser; Enter and Tab go into the page.
        if key == 0x74 || (ctrl && key == 0x52) { press("reload"); return true }
        if (key == Win.VK_RETURN || key == Win.VK_TAB) && !ctrl && webShown { web?.focus(); return true }
        return false
    }

    func typed(_ text: String) {
        guard addressEdit != nil else { return }
        let clean = text.filter { c in !c.isNewline && c != "\t" && (c.asciiValue ?? 32) >= 32 }
        guard !clean.isEmpty else { return }
        addressEdit?.insert(clean)
        invalidate()
    }

    /// Opened, or Refresh: the site (the last one shown, else the first) loads, or loads again; while it's loading, it
    /// stops (the bar's reload is a stop then, as the Mac's).
    func reload() {
        if state != .page && state != .empty { return retry() }
        guard siteID != nil, state == .page, let web, web.isReady else { return show(siteID) }
        if web.isLoading { web.stop() } else { web.reload() }
        invalidate()
    }

    // MARK: The address

    /// The address as a field to type in, all of it selected; the page gives up the keyboard meanwhile.
    func beginEditingAddress() {
        guard let shown = shownAddress else { return }
        addressEdit = TextFieldState(shown, selected: true)
        if hasKeyboard { hasKeyboard = false; SetFocus(parent) }
        tookKeyboard()
        invalidate()
    }

    private func endEditingAddress(go: Bool) {
        guard let typed = addressEdit?.text else { return }
        addressEdit = nil
        invalidate()
        if go { self.go(to: typed) }
    }

    /// The address being typed in the bar, for tests.
    var addressEditForTest: String? { addressEdit?.text }

    /// An address typed in the bar, gone to in this site's page, as the Mac's: without a scheme it's https://, or http://
    /// for an address on your own network; plain http:// stays for local addresses only (WebSites.validate says why not).
    func go(to typed: String) {
        var t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, site != nil else { return }
        if !t.contains("://") {
            let host = String(t.split(whereSeparator: { "/:?#".contains($0) }).first ?? "")
            t = (WebSites.isLocal(host: host.lowercased()) ? "http://" : "https://") + t
        }
        switch WebSites.validate(t) {
        case .success(let url): load(url.absoluteString)
        case .failure(let problem): showNote("Couldn't open \(t): \(problem.message)", path: nil)
        }
    }

    /// Shows the download note (or a problem) for eight seconds.
    private func showNote(_ text: String, path: String?) {
        let shown = (text: text, path: path)
        note = shown
        noteSerial += 1
        let serial = noteSerial
        Projects.later(8) { [weak self] in
            guard let self, self.noteSerial == serial else { return }
            self.note = nil
            self.invalidate()
        }
        invalidate()
    }
    private var noteSerial = 0


    // MARK: Sites

    /// Add Site: the Mac's dialog (WebSiteSheet), a name and an address; the site is saved and shown.
    func addSite() { siteSheet(editing: nil) }

    /// The dialog for adding a site, or for changing one's name and address (Rename…, Change Address…, and Change
    /// Address on a page that couldn't load), as the Mac's: Name and Address fields, Tab from one to the other and back,
    /// the keyboard in Name as it opens (in Address from Change Address), and what's wrong said in red under the field as
    /// it's typed (WebSites.checkName and validate, Core's). Changing the address of a site whose certificate was
    /// trusted asks whether to keep that trust. Enter saves; Esc, Cancel or a click outside closes.
    private func siteSheet(editing id: String?, address focusAddress: Bool = false) {
        guard let window = TerminalWindow.allWindows.first(where: { $0.hwnd == parent }) else { return }
        let site = id.flatMap { WebPagesStore.site($0) }
        if id != nil, site == nil { return }
        let sheet = Sheet(width: 500)
        sheet.closesOnOutsideClick = true
        let name = sheet.field(site?.name ?? "", placeholder: "Home file drop")
        let address = sheet.field(site?.url ?? "", placeholder: "http://192.168.1.20:8080")
        // Once Add is pressed, an empty field says so too; before, only what's typed is judged.
        var tried = false
        var keepTrust = true
        func checkedName() -> Result<String, WebSiteProblem> { WebSites.checkName(name.text, among: WebPagesStore.sites, except: id) }
        func checkedAddress() -> Result<URL, WebSiteProblem> { WebSites.validate(address.text) }
        func problem<T>(_ r: Result<T, WebSiteProblem>, typed: String) -> String? {
            guard tried || !typed.trimmingCharacters(in: .whitespaces).isEmpty, case .failure(let e) = r else { return nil }
            return e.message
        }
        let submit: () -> Void = { [weak self] in
            tried = true
            guard case .success(let n) = checkedName(), case .success(let url) = checkedAddress() else { return sheet.redraw() }
            sheet.close()
            self?.saveSite(name: n, url: url.absoluteString, editing: id, keepTrust: keepTrust)
        }
        sheet.onSubmit = submit
        sheet.content = { p in
            let pad: Float = 28, inner = p.width - pad * 2
            var y: Float = 24
            p.text(site.map { "Edit \u{201C}\($0.name)\u{201D}" } ?? "Add a site", x: pad, y: y, width: inner, pixels: 17, semibold: true)
            y += 28
            p.text("A name and an address, to open it here from its chip or the command palette.", x: pad, y: y, width: inner, pixels: 12, alpha: 0.6)
            y += 31
            func label(_ s: String) {
                p.text(s, x: pad, y: y, width: 200, pixels: 10, semibold: true, alpha: 0.6)
                y += 17
            }
            func field(_ f: Sheet.Field, _ problem: String?) {
                p.place(f, x: pad, y: y, width: inner, height: 32)
                y += 32
                if let problem {
                    y += 6
                    if !p.measuring { sol_canvas_draw_icon(p.canvas.raw, p.rect(pad, y, 14, 16).x, p.rect(pad, y, 14, 16).y, 14 * p.scale, 16 * p.scale, 0xE7BA, 10 * p.scale, p.red, 1) }
                    y += p.error(problem, x: pad + 20, y: y, width: inner - 20)
                }
                y += 17
            }
            label("NAME")
            field(name, problem(checkedName(), typed: name.text))
            label("ADDRESS")
            field(address, problem(checkedAddress(), typed: address.text))
            // A certificate trusted for it: kept, or forgotten with the old address.
            if let site, !site.pins.isEmpty, address.text.trimmingCharacters(in: .whitespaces) != site.url {
                let origins = site.pins.keys.sorted().joined(separator: ", ")
                y += p.checkbox("Keep the certificate you trusted for it", detail: "Trusted for \(origins)", on: keepTrust, id: "keepTrust",
                                x: pad, y: y, width: inner) { keepTrust.toggle(); sheet.redraw() } + 14
            }
            y += p.hint("Starts with http:// or https://. Plain http:// is only for addresses on your own network (192.168.x.x, 10.x.x.x, name.local); a self-signed https certificate is shown to you to trust the first time.",
                        x: pad, y: y, width: inner) + 20
            p.footer(y)
            y += 16
            let pw = p.button(site == nil ? "Add Site" : "Save", id: "primary", right: pad + inner + 4, y: y, primary: true) { submit() }
            p.button("Cancel", id: "cancel", right: pad + inner + 4 - pw - 8, y: y, primary: false) { sheet.close() }
            return y + 32 + 16
        }
        window.showSheet(sheet)
        if focusAddress { sheet.focus(address, selectAll: true) }
        siteSheetShown = (sheet, name, address)
    }

    /// The site dialog last shown, for tests.
    private var siteSheetShown: (sheet: Sheet, name: Sheet.Field, address: Sheet.Field)?

    var siteSheetForTest: (name: String, address: String, focused: Int?)? {
        guard let s = siteSheetShown, window?.sheet === s.sheet else { return nil }
        return (s.name.text, s.address.text, s.sheet.focusedIndex)
    }

    private var window: TerminalWindow? { TerminalWindow.allWindows.first { $0.hwnd == parent } }

    private func saveSite(name: String, url: String, editing id: String?, keepTrust: Bool = true) {
        if let id {
            let moved = WebPagesStore.site(id)?.url != url
            WebPagesStore.update { sites in
                guard let i = sites.firstIndex(where: { $0.id == id }) else { return }
                sites[i].name = name
                sites[i].url = url
                if moved, !keepTrust { sites[i].pins = [:] }
            }
            // A new address loads afresh; a new name alone leaves the page as it is.
            guard moved else { return invalidate() }
            WebPagesStore.lastURL[id] = nil
            siteID = id
            show(id)
        } else {
            let site = WebSite(name: name, url: url)
            WebPagesStore.update { $0.append(site) }
            // An agent's page stays what it is: the user's site opens beside it.
            if agentUse != nil { window?.showWebPages(site: site.id) } else { show(site.id) }
        }
    }

    /// Change Address: the site's dialog, the keyboard in its address.
    func editAddress(_ id: String) { siteSheet(editing: id, address: true) }

    /// A site's right-click menu, under its chip, as the Mac's: Rename…, Copy Address, Open in Browser, Save as (or
    /// Remove) Extension Shortcut, and Remove….
    private func siteMenu(_ id: String) {
        guard let site = WebPagesStore.site(id), let chip = chips.first(where: { $0.id == id })?.rect else { return }
        let at = { WebPagesStore.lastURL[id] ?? site.url }
        showMenu([
            .header(site.name),
            MenuItem(title: "Rename\u{2026}", icon: 0xE70F) { [weak self] in self?.rename(id) },
            MenuItem(title: "Copy Address", icon: 0xE8C8) { [weak self] in self?.copy(site.url) },
            MenuItem(title: "Open in Browser", icon: 0xE8A7) { [weak self] in self?.openInBrowser(id == self?.siteID ? self?.shownAddress ?? at() : at()) },
            site.pinned
                ? MenuItem(title: "Remove Extension Shortcut", icon: 0xE77A) { [weak self] in self?.setPinned(id, false) }
                : MenuItem(title: "Save as Extension Shortcut", icon: 0xE718) { [weak self] in self?.setPinned(id, true) },
            .separator,
            MenuItem(title: "Remove\u{2026}", icon: 0xE74D) { [weak self] in self?.remove(id) },
        ], chip.x, chip.maxY + 4)
    }

    /// For tests: the site's menu, as a right-click on its chip shows it.
    func siteMenuForTest(_ id: String) { siteMenu(id) }

    /// Saves the site as an extension shortcut (its icon at the edge strip's foot, beside the extensions'), or takes it
    /// away; its favicon is fetched from its page now if it's loaded, else when it next is.
    func setPinned(_ id: String, _ pinned: Bool) {
        WebShortcuts.setPinned(id, pinned)
        if pinned, let site = WebPagesStore.site(id), let w = webs[id] { WebShortcuts.fetchIfNeeded(site, from: w) }
        invalidate()
    }

    private func rename(_ id: String) { siteSheet(editing: id) }

    /// Remove…, or a chip's ×: asked first, as the Mac's.
    private func remove(_ id: String) {
        guard let site = WebPagesStore.site(id) else { return }
        ask(DialogModel(title: "Remove \u{201C}\(site.name)\u{201D}?",
                        message: "\(site.url) goes from your sites\(site.pins.isEmpty ? "" : ", and so does the certificate you trusted for it"). The site itself isn't touched.",
                        primary: "Remove") {
            WebPagesStore.lastURL[id] = nil
            if WebPagesStore.lastSite == id { WebPagesStore.lastSite = nil }
            WebShortcuts.forget(id)
            WebPagesStore.update { $0.removeAll { $0.id == id } }
        })
    }

    // MARK: Agents

    /// The agent's page a page made now starts on (AgentPagesWindows.swift's open_page sets it just before).
    nonisolated(unsafe) static var starting: AgentPageUse?
    /// What an agent opened on this page (open_page): its site (one of its own for an address, or the user's saved
    /// site), its pane, the id it knows it by (its tab's, or "here"), and when.
    private(set) var agentUse: AgentPageUse?
    /// The agent's page's WebView2 page.
    var agentWeb: WebPagesView? { agentUse.flatMap { webs[$0.site] } }
    /// The agent's page's title or address changed (its tab's name follows).
    var agentChanged: () -> Void = {}

    /// This page becomes the agent's, on its site (shown now), its console and network caught from here on.
    func attachAgent(_ use: AgentPageUse) {
        // Another site of the user's it had: let go of that one.
        if let old = agentUse, old.site != use.site, !WebPagesStore.isAgentSite(old.site), let w = webs[old.site] { release(w) }
        agentUse = use
        show(use.site)
        if let w = webs[use.site], w.agent == nil {
            let hold = AgentPageSession()
            w.agent = hold
            if w.isReady { hold.start(on: w) {} }
        }
    }

    /// Goes to `url` in the agent's page.
    func agentLoad(_ url: URL) {
        guard let use = agentUse else { return }
        if siteID != use.site { show(use.site) }
        load(url.absoluteString)
    }

    /// Shows the agent's site, if the user switched this page to another.
    func showAgentSite() {
        if let use = agentUse, siteID != use.site { show(use.site) }
    }

    /// The agent's hold out of a saved site's page (the agent's done with it): its domains off, the page the user's.
    private func release(_ w: WebPagesView) {
        w.agent?.stop(on: w)
        w.agent = nil
    }

    /// The agent's done when its tab is gone: a saved site of the user's is let go of (its page stays, the user's). A
    /// site of the agent's own (by address) stays as it is.
    private func checkAgentGone() {
        guard let use = agentUse, !WebPagesStore.isAgentSite(use.site), Projects.pane(use.pane) == nil else { return }
        if let w = webs[use.site] { release(w) }
        agentUse = nil
    }

    /// The agent's page here closed by the user (one above the agent's own terminal): back to the user's own sites.
    func leaveAgent() {
        guard let use = agentUse else { return }
        if let w = webs[use.site] { release(w) }
        agentUse = nil
        guard WebPagesStore.isAgentSite(use.site) else { return invalidate() }
        WebPagesStore.removeAgentSite(use.site)
        Self.sitesChanged()
    }

    /// What's wrong with the agent's page, in words for the agent, when a notice shows instead of the page.
    var agentProblem: String? {
        guard let use = agentUse else { return nil }
        if siteID != use.site { return "It isn't on the page you opened." }
        switch state {
        case .page: return nil
        case .empty: return "It has no page."
        case .unreachable: return "It shows \"Can't reach\" instead of the page: nothing answered at \(loadingURL ?? site?.url ?? "its address") (\(Self.describe(lastError)))."
        case .untrusted(let fingerprint, let host, let port):
            return "It shows Solanum's certificate notice instead of the page: \(WebSites.origin(host: host, port: port)) answered with a certificate Windows doesn't trust (SHA-256 \(WebSites.displayFingerprint(fingerprint))). Agents can't trust certificates: ask the user to trust it for this address on one of their own saved Web Pages sites, or use an address whose certificate is trusted."
        case .refused(let message): return "It shows a notice instead of the page: " + message
        case .insecure(let url): return "It shows a notice instead of the page: plain http:// isn't allowed to \(URL(string: url).flatMap { WebSites.host(of: $0) } ?? url), only to addresses on this computer or the local network; use https://."
        case .loadFailed(let status): return "It shows a notice instead of the page: \(loadingURL ?? site?.url ?? "its address") didn't load (\(Self.describe(status)))"
        case .noRuntime: return "WebView2's runtime (Microsoft Edge's) isn't installed on this PC, so Web Pages can't show pages: ask the user to install it."
        case .failed(let hr): return "The page couldn't start: WebView2 said 0x\(String(UInt32(bitPattern: hr), radix: 16, uppercase: true))."
        }
    }

    /// Parked for an agent until then: while its tab isn't showing, its page is laid out at the size it would have, off
    /// where anything shows, and drawn (a page WebView2 hides doesn't draw: no pictures, frames or real pointer).
    private var parkedUntil: Date?
    private var isParked: Bool { (parkedUntil ?? .distantPast) > Date() }

    /// Parks the page for `seconds` more (each page tool does, as it starts).
    func park(for seconds: TimeInterval = 30) {
        let until = Date().addingTimeInterval(seconds)
        parkedUntil = until
        if !webShown { parkWeb() }
        Projects.later(seconds + 0.5) { [weak self] in
            guard let self, self.parkedUntil == until else { return }
            self.parkedUntil = nil
            if !self.webShown { self.web?.show(false) }
        }
    }

    private func parkWeb() {
        guard let web, state == .page else { return }
        var client = RECT()
        GetClientRect(parent, &client)
        let w = webArea?.width ?? max(Float(client.right - client.left) - 80, 320)
        let h = webArea?.height ?? max(Float(client.bottom - client.top) - 160, 240)
        // To the left of the window's own area: clipped away, yet drawn.
        web.place(UIRect(x: -(w + 64), y: 0, width: w, height: h))
        web.show(true)
    }

    // MARK: For tests

    /// Saves what the page shows as a PNG; `done` with 0, or why not.
    var captured: ((Int32) -> Void)?
    func capture(to path: String, done: @escaping (Int32) -> Void) {
        captured = done
        web?.capture(to: path)
    }

    /// As if the server sent this certificate (its DER bytes) for `url`: true if it would be accepted.
    func certificateForTest(_ url: String, der: [UInt8]) -> Bool { siteID.map { certificate(url, der, for: $0, shown: true) } ?? false }
    func finishedForTest(ok: Bool, error: Int32) { finished(ok, error) }
    func navigateForTest(_ url: String) { web?.navigate(url) }
    /// Gives the page the keyboard, as a click in it does.
    func focusPageForTest() { web?.focus() }
    /// Whether the keyboard is in one of its pages' windows.
    var pageHasFocusForTest: Bool {
        guard let focus = GetFocus() else { return false }
        return webs.values.contains { w in w.hostForTest.map { $0 == focus || IsChild($0, focus) } ?? false }
    }
}
