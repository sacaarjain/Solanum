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
    /// One of Solanum's shortcuts pressed in the page: true if the window took it.
    var shortcut: (_ key: Int32, _ shift: Bool, _ ctrl: Bool, _ alt: Bool) -> Bool = { _, _, _, _ in false }

    enum State: Equatable {
        /// No site to show (none saved yet).
        case empty
        /// The site is loading or loaded: the web page shows.
        case page
        case unreachable
        /// Its certificate isn't trusted: its fingerprint, for the host and port it's for.
        case untrusted(fingerprint: String, host: String, port: Int)
        /// Not loaded, for this reason (plain http to a public address, an address that isn't one).
        case refused(String)
        case noRuntime
        /// WebView2 couldn't start (an HRESULT).
        case failed(Int32)
    }

    /// The window the page is a child window of.
    private let parent: HWND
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
    /// A download's note at the end of the address row: "Saved report.pdf to Downloads", which shows it in Explorer.
    private(set) var note: (text: String, path: String?)?
    private(set) var lastDownload: String?
    /// The buttons drawn last frame, by what they do, and the one under the pointer.
    private var parts: [(id: String, rect: UIRect)] = []
    private var hovered: String?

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

    deinit {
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
        note = nil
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
        // An agent's site by address: its agent's own profile, in memory only (its pages share a sign-in, apart from every
        // saved site's, forgotten when Solanum quits).
        let agentPane = WebPagesStore.agentSites[profile]?.pane
        let web = WebPagesView(parent: parent, userData: folder, profile: agentPane.map(AgentPageSession.profile) ?? profile, inPrivate: agentPane != nil)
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
            if let self, let web, web === self.agentWeb { self.agentChanged() }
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
            state = .refused("\(WebSites.host(of: u) ?? url) uses plain http, which Solanum allows only to this computer and your local network. Use its https:// address.")
            invalidate()
            return false
        }
        if (scheme == "http" || scheme == "https") && shown {
            refusedCertificate = nil
            downloadSinceStart = false
            loadingURL = url
            if case .refused = state { state = .page }
        }
        return true
    }

    private func finished(_ ok: Bool, _ error: Int32) {
        if ok {
            state = .page
            if let id = siteID, let at = web?.url, !at.isEmpty { WebPagesStore.lastURL[id] = at }
        } else if downloadSinceStart || isDownload() {
            // A link to a file: it downloads, and the page it was on stays.
            downloadSinceStart = false
            if let at = web?.url, !at.isEmpty { loadingURL = at }
        } else if let c = refusedCertificate {
            state = .untrusted(fingerprint: c.fingerprint, host: c.host, port: c.port)
        } else if case .refused = state {
            // Stopped here (plain http to a public address): its page stays.
        } else if error == 14 {
            // Stopped (Esc, or another page asked for): nothing to say.
        } else {
            state = .unreachable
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
            note = ("Saving \(name)\u{2026}", nil)
        case Int32(SOL_WEB_DOWNLOAD_DONE):
            note = ("Saved \(name) to Downloads", path)
            lastDownload = path
        default: note = ("Couldn't save \(name)", nil)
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
        if keyboard && shown && !hasKeyboard && GetForegroundWindow() == parent {
            web?.focus()
        } else if hasKeyboard && !(keyboard && shown) {
            // Back to the window, which has the keyboard everywhere else.
            hasKeyboard = false
            SetFocus(parent)
        }
    }

    // MARK: Drawing

    private func layout(_ a: UIRect, _ s: Float) -> (bar: UIRect, nav: UIRect, web: UIRect) {
        // As the Mac's bar, 78 points in all: the sites' chips, then the buttons and address under them.
        let barH = (42 * s).rounded(), navH = (35 * s).rounded()
        let bar = UIRect(x: a.x, y: a.y, width: a.width, height: barH)
        let nav = UIRect(x: a.x, y: bar.maxY, width: a.width, height: navH)
        let top = nav.maxY + 1
        return (bar, nav, UIRect(x: a.x, y: top, width: a.width, height: max(a.maxY - top, 0)))
    }

    func draw(on canvas: Canvas, in a: UIRect, scale s: Float) {
        let p = PanelPaint(canvas: canvas, scale: s)
        p.backdrop(a, TerminalPalette.page)
        sol_canvas_push_clip(canvas.raw, a.x, a.y, a.width, a.height)
        defer { sol_canvas_pop_clip(canvas.raw) }
        drawnFrame = Self.frame
        parts = []
        let (bar, nav, webRect) = layout(a, s)
        webArea = webRect
        checkAgentGone()

        // The sites, a chip each, then "+ Add site…", as the Mac's; first, a page an agent opened by address, which is in no
        // list of sites.
        let accent = TerminalPalette.accent, dark = TerminalPalette.isDark
        var x = bar.x + 14 * s
        let chipH = (28 * s).rounded(), chipY = (bar.y + 8 * s).rounded()
        func picked(_ r: UIRect) {
            p.fill(r, accent, dark ? 0.22 : 0.16, radius: 14)
            sol_canvas_stroke_rounded(canvas.raw, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 14 * s, accent, 0.55, 1)
        }
        if let shown = site, WebPagesStore.isAgentSite(shown.id) {
            let w = min(p.width(shown.name, pixels: 12.5, semibold: true), 220 * s) + 38 * s
            let r = UIRect(x: x, y: chipY, width: w, height: chipH)
            picked(r)
            PromptChangesPanel.sparkles(p, UIRect(x: r.x + 10 * s, y: r.y + 8 * s, width: 12 * s, height: 12 * s), color: accent)
            p.label(shown.name, UIRect(x: r.x + 27 * s, y: r.y, width: r.width - 35 * s, height: r.height), pixels: 12.5, semibold: true)
            x = r.maxX + 6 * s
        }
        let addTitle = "Add site\u{2026}", addW = p.width(addTitle, pixels: 12.5) + 36 * s
        for site in WebPagesStore.sites {
            let selected = site.id == siteID
            let w = min(p.width(site.name, pixels: 12.5, semibold: selected), 200 * s) + 38 * s
            let r = UIRect(x: x, y: chipY, width: w, height: chipH)
            guard r.maxX < bar.maxX - addW - 8 * s || x == bar.x + 14 * s else { break }
            let id = "site:" + site.id
            if selected { picked(r) } else { p.fill(r, TerminalPalette.foreground, hovered == id ? 0.10 : 0.05, radius: 14) }
            // A lock for https, else the network's mark.
            let secure = site.url.lowercased().hasPrefix("https:")
            p.icon(secure ? 0xE72E : 0xE774, UIRect(x: r.x + 10 * s, y: r.y, width: 14 * s, height: r.height), pixels: 9.5,
                   color: selected ? accent : nil, alpha: selected ? 1 : Self.dimAlpha)
            p.label(site.name, UIRect(x: r.x + 27 * s, y: r.y, width: r.width - 35 * s, height: r.height), pixels: 12.5, semibold: selected,
                    alpha: selected ? 1 : 0.85)
            parts.append((id, r))
            x = r.maxX + 6 * s
        }
        let add = UIRect(x: x, y: chipY, width: addW, height: chipH)
        if hovered == "add" { p.fill(add, TerminalPalette.foreground, 0.07, radius: 14) }
        p.icon(0xE710, UIRect(x: add.x + 10 * s, y: add.y, width: 14 * s, height: add.height), pixels: 10, color: accent)
        p.label(addTitle, UIRect(x: add.x + 27 * s, y: add.y, width: add.width - 30 * s, height: add.height), pixels: 12.5, color: accent)
        parts.append(("add", add))

        // Back, forward, reload and the site's pin; the address, its lock and Open in Browser; a download's note.
        let b = (28 * s).rounded(), by = nav.y
        var bx = nav.x + 10 * s
        let canBack = web?.canGoBack ?? false, canForward = web?.canGoForward ?? false
        let pinned = site?.pinned == true, canPin = site.map { !WebPagesStore.isAgentSite($0.id) } ?? false
        for (id, glyph, enabled) in [("back", UInt16(0xE76B), canBack), ("forward", UInt16(0xE76C), canForward), ("reload", UInt16(0xE72C), site != nil),
                                     ("pin", UInt16(pinned ? 0xE841 : 0xE718), canPin)] {
            let r = UIRect(x: bx, y: by, width: b, height: b)
            if enabled && hovered == id { p.fill(r, TerminalPalette.foreground, 0.08, radius: 6) }
            p.icon(glyph, r, pixels: 11.5, color: id == "pin" && pinned ? accent : nil, alpha: id == "pin" && pinned ? 1 : enabled ? 0.85 : 0.25)
            if enabled { parts.append((id, r)) }
            bx = r.maxX + 2 * s
        }
        var right = nav.maxX - 14 * s
        let shownAddress = state == .page ? (address.isEmpty ? (loadingURL ?? site?.url ?? "") : address) : (loadingURL ?? site?.url ?? "")
        if !shownAddress.isEmpty {
            let open = UIRect(x: right - b, y: by, width: b, height: b)
            if hovered == "browser" { p.fill(open, TerminalPalette.foreground, 0.08, radius: 6) }
            p.icon(0xE774, open, pixels: 12, alpha: 0.75)
            parts.append(("browser", open))
            right = open.x - 8 * s
        }
        if let note {
            let w = min(p.width(note.text, pixels: 12) + 8 * s, nav.width / 2)
            let r = UIRect(x: right - w, y: nav.y, width: w, height: b)
            let clickable = note.path != nil
            p.label(note.text, UIRect(x: r.x + 4 * s, y: r.y, width: r.width - 4 * s, height: r.height), pixels: 12,
                    color: clickable ? TerminalPalette.accent : nil, alpha: clickable ? (hovered == "note" ? 1 : 0.85) : 0.6)
            if clickable { parts.append(("note", r)) }
            right = r.x - 10 * s
        }
        if !shownAddress.isEmpty {
            let ax = bx + 8 * s, secure = shownAddress.lowercased().hasPrefix("https:")
            p.icon(secure ? 0xE72E : 0xE785, UIRect(x: ax, y: by, width: 12 * s, height: b), pixels: 10, alpha: Self.dimAlpha)
            p.label(shownAddress, UIRect(x: ax + 18 * s, y: by, width: max(right - ax - 18 * s, 0), height: b), pixels: 11.5, mono: true, alpha: Self.dimAlpha)
        }
        p.fill(UIRect(x: a.x, y: nav.maxY, width: a.width, height: 1), TerminalPalette.foreground, 0.08)

        if state != .page { drawMessage(p, canvas: canvas, in: webRect, scale: s) }
    }

    /// What shows where the page would: why it isn't there, and what to do.
    private func drawMessage(_ p: PanelPaint, canvas: Canvas, in r: UIRect, scale s: Float) {
        let name = site?.name ?? "the site"
        var title = "", text = "", glyph: UInt16 = 0xE774
        var buttons: [(id: String, title: String, primary: Bool)] = []
        var mono: String?
        switch state {
        case .page: return
        case .empty:
            title = "No sites yet"
            text = "Add a site by its name and address, and it opens here, above your terminal."
            buttons = [("add", "Add Site\u{2026}", true)]
        case .unreachable:
            glyph = 0xE871
            title = "Can't reach \(name)"
            text = "Are you on the network it's on? \(loadingURL ?? site?.url ?? "") didn't answer."
            buttons = [("retry", "Retry", true)]
        case .untrusted(let fingerprint, let host, let port) where WebPagesStore.isAgentSite(siteID):
            glyph = 0xE7BA
            title = "This site's certificate isn't trusted"
            text = "An agent opened \(WebSites.origin(host: host, port: port)), which sent a certificate Windows doesn't trust, such as one it "
                + "made for itself. Agents can't trust certificates. If it's yours, add it as a site of your own (Add Site\u{2026}) and trust "
                + "its certificate there after comparing its SHA-256 fingerprint with the server's: pages agents open there then accept it too."
            mono = WebSites.displayFingerprint(fingerprint)
            buttons = [("add", "Add Site\u{2026}", false), ("retry", "Try Again", false)]
        case .untrusted(let fingerprint, let host, let port):
            glyph = 0xE7BA
            title = "This site's certificate isn't trusted"
            text = "\(WebSites.origin(host: host, port: port)) sent a certificate Windows doesn't trust, such as one it made for itself. "
                + "If it's yours, compare its SHA-256 fingerprint with the server's before trusting it. Trusting it is for \(name) only, "
                + "and only while the server keeps this certificate."
            mono = WebSites.displayFingerprint(fingerprint)
            buttons = [("trust", "Trust This Certificate for \(name)", true), ("retry", "Try Again", false)]
        case .refused(let message):
            glyph = 0xE72E
            title = "\(name) wasn't opened"
            text = message
            buttons = [("edit", "Change Address\u{2026}", false)]
        case .noRuntime:
            glyph = 0xE7BA
            title = "Web Pages needs Microsoft Edge WebView2"
            text = "Sites open in WebView2, the part of Microsoft Edge that shows web pages in apps. It comes with Windows 11 and most of "
                + "Windows 10, but isn't on this PC. Install the Evergreen Runtime, then try again."
            buttons = [("install", "Get WebView2", true), ("retry", "Try Again", false)]
        case .failed(let hr):
            glyph = 0xE7BA
            title = "The page couldn't start"
            text = "WebView2 said 0x\(String(UInt32(bitPattern: hr), radix: 16, uppercase: true))."
            buttons = [("retry", "Try Again", true)]
        }
        let width = min(r.width - 48 * s, 520 * s)
        let x = r.x + (r.width - width) / 2
        let units = Array(text.utf16)
        // Where the page is short (a small sub-tab over the terminal), the icon goes and it all starts near the top, so
        // the buttons stay in view.
        let textH = sol_canvas_paragraph(canvas.raw, x, 0, width, units, Int32(units.count), 12.5 * s, 0, 0, 0, 1)
        let body = 32 * s + textH + 14 * s + (mono == nil ? 0 : 56 * s) + 30 * s
        let roomy = body + 40 * s + 48 * s <= r.height
        var y = roomy ? r.y + max(min(r.height * 0.18, 80 * s), 24 * s) : r.y + 16 * s
        if roomy {
            p.icon(glyph, UIRect(x: x, y: y, width: 28 * s, height: 28 * s), pixels: 22, alpha: 0.6)
            y += 40 * s
        }
        p.label(title, UIRect(x: x, y: y, width: width, height: 26 * s), pixels: 17, semibold: true)
        y += 32 * s
        y += sol_canvas_paragraph(canvas.raw, x, y, width, units, Int32(units.count), 12.5 * s, 0, TerminalPalette.foreground, 0.65, 0) + 14 * s
        if let mono {
            p.fill(UIRect(x: x, y: y, width: width, height: 44 * s), TerminalPalette.foreground, 0.05, radius: 6)
            let u = Array(("SHA-256  " + mono).utf16)
            _ = sol_canvas_paragraph(canvas.raw, x + 10 * s, y + 6 * s, width - 20 * s, u, Int32(u.count), 11 * s, 0, TerminalPalette.foreground, 0.8, 0)
            y += 56 * s
        }
        var bx = x
        for button in buttons {
            let w = p.width(button.title, pixels: 12, semibold: true) + 28 * s
            let rect = UIRect(x: bx, y: y, width: w, height: (30 * s).rounded())
            p.textButton(button.title, rect, hovered: hovered == "msg:" + button.id, primary: button.primary)
            parts.append(("msg:" + button.id, rect))
            bx = rect.maxX + 8 * s
        }
    }

    // MARK: Mouse and keys

    func mouse(_ message: UINT, x: Float, y: Float, in area: UIRect, scale: Float) -> Bool {
        let under = parts.last { $0.rect.contains(x, y) }?.id
        if under != hovered {
            hovered = under
            invalidate()
        }
        if message == Win.WM_RBUTTONUP {
            if let id = under, id.hasPrefix("site:") { siteMenu(String(id.dropFirst(5)), x: x, y: y) }
            else if y < area.y + 40 * scale { showMenu([MenuItem(title: "Add Site\u{2026}", icon: 0xE710) { [weak self] in self?.addSite() }], x, y) }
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
        case "back": web?.back()
        case "forward": web?.forward()
        case "reload", "msg:retry":
            if state == .page && id == "reload" && web?.isReady == true { web?.reload() } else { retry() }
        case "note": if let path = note?.path { FileOps.onReveal(path) }
        case "pin":
            if let id = siteID { _ = WebPagesStore.update { sites in if let i = sites.firstIndex(where: { $0.id == id }) { sites[i].pinned.toggle() } } }
        case "browser":
            let shown = state == .page && !address.isEmpty ? address : (loadingURL ?? site?.url ?? "")
            if !shown.isEmpty { openInBrowser(shown) }
        case "msg:trust": trustCertificate()
        case "msg:edit": if let id = siteID { editAddress(id) }
        case "msg:install": openInBrowser("https://developer.microsoft.com/microsoft-edge/webview2/")
        default:
            if id.hasPrefix("site:") { show(String(id.dropFirst(5))) }
        }
        invalidate()
    }

    func scroll(lines: Int, x: Float, y: Float, in area: UIRect, scale: Float) {}

    func key(_ key: Int32, shift: Bool, ctrl: Bool) -> Bool {
        // F5 and Ctrl+R reload, as in a browser; Enter and Tab go into the page.
        if key == 0x74 || (ctrl && key == 0x52) { press("reload"); return true }
        if (key == Win.VK_RETURN || key == Win.VK_TAB) && !ctrl && webShown { web?.focus(); return true }
        return false
    }

    func typed(_ text: String) {}

    /// Opened, or Refresh: the site (the last one shown, else the first) loads, or loads again.
    func reload() {
        if siteID != nil, state == .page, web?.isReady == true { web?.reload() } else { show(siteID) }
    }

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
            show(site.id)
        }
    }

    /// Change Address: the site's dialog, the keyboard in its address.
    func editAddress(_ id: String) { siteSheet(editing: id, address: true) }

    private func siteMenu(_ id: String, x: Float, y: Float) {
        guard let site = WebPagesStore.site(id) else { return }
        showMenu([
            MenuItem(title: "Rename\u{2026}") { [weak self] in self?.rename(id) },
            MenuItem(title: "Change Address\u{2026}") { [weak self] in self?.editAddress(id) },
            MenuItem(title: "Copy Address") { [weak self] in self?.copy(WebPagesStore.lastURL[id] ?? site.url) },
            MenuItem(title: "Open in Browser") { [weak self] in self?.openInBrowser(WebPagesStore.lastURL[id] ?? site.url) },
            .separator,
            MenuItem(title: "Remove\u{2026}") { [weak self] in self?.remove(id) },
        ], x, y)
    }

    private func rename(_ id: String) { siteSheet(editing: id) }

    private func remove(_ id: String) {
        guard let site = WebPagesStore.site(id) else { return }
        ask(DialogModel(title: "Remove \(site.name)?", message: "It goes from your sites, with any certificate you trusted for it. The site itself isn't changed.",
                        primary: "Remove") {
            WebPagesStore.lastURL[id] = nil
            if WebPagesStore.lastSite == id { WebPagesStore.lastSite = nil }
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

    /// What's wrong with the agent's page, in words for the agent, when a notice shows instead of the page.
    var agentProblem: String? {
        guard let use = agentUse else { return nil }
        if siteID != use.site { return "It isn't on the page you opened." }
        switch state {
        case .page: return nil
        case .empty: return "It has no page."
        case .unreachable: return "It shows \"Can't reach\" instead of the page: nothing answered at \(loadingURL ?? site?.url ?? "its address")."
        case .untrusted(let fingerprint, let host, let port):
            return "It shows Solanum's certificate notice instead of the page: \(WebSites.origin(host: host, port: port)) answered with a certificate Windows doesn't trust (SHA-256 \(WebSites.displayFingerprint(fingerprint))). Agents can't trust certificates: ask the user to trust it for this address on one of their own saved Web Pages sites, or use an address whose certificate is trusted."
        case .refused(let message): return "It shows a notice instead of the page: " + message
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
}
