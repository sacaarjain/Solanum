import CCanvas
import Foundation
import WinSDK

/// The Extensions page (Ctrl+Shift+X, or the puzzle piece left of the theme name), in a sub-tab of its own, laid out as
/// the Mac's marketplace (MarketplaceCanvas in Extensions.swift there): Installed and Marketplace, a card each with its
/// icon, name, publisher and version, what it does, and Install or its Installed mark; and the extension picked, in
/// full beside them (under them when the page is narrow): its pills, Install or Open and Uninstall, what installing did,
/// its features and what's good to know. Installing turns it on and leaves you here, as on the Mac; Open shows its page.
/// And Themes, the themes people share, as on the Mac: from the themes service (Core/ThemeService.swift) with likes,
/// install counts and Report, or, until one is set up, from the GitHub repository (Core/ThemeMarketplace.swift); each a
/// card in its own colors, installed with a click.
final class ExtensionsPanel: ColumnPanel {
    var invalidate: () -> Void = {}
    /// Runs work on the window's thread (downloads finish on their own).
    var post: (@escaping () -> Void) -> Void = { $0() }
    var showsThemes = false
    /// Opens an installed extension's page.
    var open: (String) -> Void = { _ in }
    /// An extension was uninstalled: its pages close.
    var uninstalled: (String) -> Void = { _ in }
    /// What was drawn to click this frame, by id ("card:<id>", "install:<id>", "open:<id>", "uninstall:<id>", "tab:themes"),
    /// the one under the pointer, and the one the button went down on.
    private var buttons: [(id: String, rect: UIRect)] = []
    private var hovered: String?
    private var pressed: String?
    /// The extension shown in full: the first in the catalog until another's picked, as on the Mac.
    private(set) var selected = WindowsExtensions.catalog.first?.id ?? ""
    /// What installing or uninstalling one did, shown above its details: (text, whether it went well).
    private var messages: [String: (String, Bool)] = [:]

    private enum Load { case idle, loading, loaded, failed }
    private var load = Load.idle
    private var entries: [ThemeMarketplace.Entry] = []
    private var busy: Set<String> = []
    private var failedOne: [String: String] = [:]
    /// Where things to click were drawn this frame.
    private var spots: [(UIRect, () -> Void)] = []
    private var scrollY: Float = 0
    /// How tall the page drew last frame, and the area it had: how far it can scroll.
    private var contentHeight: Float = 0
    private var viewHeight: Float = 0
    /// The theme whose card asks what's wrong with it (its flag pressed).
    private var reporting: String?
    /// Signing in to like a theme: the code to type on GitHub, shown above the cards while Solanum waits.
    private var signInCode: String?

    /// Shows `id` in full (Show in Extensions, from elsewhere), on the Extensions side.
    func show(_ id: String) {
        guard WindowsExtensions.find(id) != nil else { return }
        selected = id
        showsThemes = false
        invalidate()
    }

    func draw(on canvas: Canvas, in a: UIRect, scale s: Float) {
        let p = PanelPaint(canvas: canvas, scale: s)
        spots = []
        buttons = []
        p.backdrop(a, TerminalPalette.page)
        sol_canvas_push_clip(canvas.raw, a.x, a.y, a.width, a.height)
        defer { sol_canvas_pop_clip(canvas.raw) }
        viewHeight = a.height
        // Themes' cards load as they come: their page scrolls as before, as far as you like.
        if showsThemes { contentHeight = .greatestFiniteMagnitude }
        scrollY = max(0, min(scrollY, contentHeight - a.height))
        let pad = 24 * s
        let top = a.y + 22 * s - scrollY
        var y = top
        p.label(showsThemes ? "Themes" : "Extensions", UIRect(x: a.x + pad, y: y, width: a.width - pad * 2 - 220 * s, height: 30 * s), pixels: 22, semibold: true)
        // Extensions | Themes, at the right, as the Mac's buttons: the one showing filled in the accent.
        var bx = a.x + a.width - pad
        for (title, themes) in [("Themes", true), ("Extensions", false)] {
            bx -= button(p, title, id: "tab:" + (themes ? "themes" : "extensions"), right: bx, y: y + 1 * s,
                         style: showsThemes == themes ? .primary : .secondary) + 8 * s
        }
        y += 34 * s
        if showsThemes {
            drawThemes(p, canvas: canvas, a: a, x: a.x + pad, y: y, width: a.width - pad * 2, s: s)
            return
        }
        y += paragraph(p, "Add features to Solanum. An extension can bring its own page (beside your terminal, like Git Graph) and give Claude Code new tools through an MCP server that Solanum runs itself.",
                       x: a.x + pad, y: y, width: min(720 * s, a.width - pad * 2), pixels: 12.5, alpha: 0.55) + 22 * s

        // A list and the one picked beside it, or under it when there isn't room.
        let wide = a.width >= 860 * s
        let listW = wide ? 320 * s : a.width - pad * 2
        let installed = WindowsExtensions.catalog.filter { WindowsExtensions.isInstalled($0.id) }
        let available = WindowsExtensions.catalog.filter { !WindowsExtensions.isInstalled($0.id) }
        if WindowsExtensions.find(selected) == nil { selected = WindowsExtensions.catalog.first?.id ?? "" }
        var ly = y
        for (title, list) in [("Installed", installed), ("Marketplace", available)] {
            p.label(title.uppercased(), UIRect(x: a.x + pad, y: ly, width: listW, height: 16 * s), pixels: 10.5, semibold: true, alpha: 0.55)
            let count = "\(list.count)", cw = p.width(count, pixels: 10.5)
            p.label(count, UIRect(x: a.x + pad + listW - cw, y: ly, width: cw + 1, height: 16 * s), pixels: 10.5, alpha: 0.385)
            ly += 20 * s
            if list.isEmpty {
                p.label(title == "Installed" ? "Nothing installed yet." : "You have everything.", UIRect(x: a.x + pad, y: ly, width: listW, height: 18 * s),
                        pixels: 12, alpha: 0.55)
                ly += 28 * s
            }
            for ext in list { ly = card(ext, p: p, canvas: canvas, x: a.x + pad, y: ly, width: listW, scale: s) + 8 * s }
            ly += 10 * s
        }
        var dy = y
        if let ext = WindowsExtensions.find(selected) {
            if wide {
                let dx = a.x + pad + listW + 24 * s
                dy = detail(ext, p: p, canvas: canvas, x: dx, y: y, width: a.x + a.width - pad - dx, scale: s)
            } else {
                p.fill(UIRect(x: a.x + pad, y: ly, width: a.width - pad * 2, height: max(1, s.rounded())), TerminalPalette.foreground, Self.border)
                dy = detail(ext, p: p, canvas: canvas, x: a.x + pad, y: ly + 18 * s, width: a.width - pad * 2, scale: s)
            }
        }
        contentHeight = max(ly, dy) + 30 * s - top
    }

    /// The Mac's hairline: the text color, faint.
    private static var border: Float { TerminalPalette.isDark ? 0.10 : 0.14 }

    /// A row in the list, as the Mac's: its icon, name, publisher and version, what it does, and Install or Installed.
    /// Returns where it ends.
    private func card(_ ext: WindowsExtension, p: PanelPaint, canvas: Canvas, x: Float, y: Float, width: Float, scale s: Float) -> Float {
        let r = UIRect(x: x, y: y, width: width, height: 78 * s)
        let id = "card:" + ext.id, sel = ext.id == selected
        if sel {
            p.fill(r, TerminalPalette.accent, 0.12, radius: 8)
            sol_canvas_stroke_rounded(canvas.raw, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 8 * s, TerminalPalette.accent, 0.5, 1)
        } else if hovered == id {
            p.fill(r, TerminalPalette.foreground, 0.05, radius: 8)
        } else {
            p.fill(r, TerminalPalette.surface, 0.5, radius: 8)
        }
        buttons.append((id, r))
        let icon = UIRect(x: r.x + 12 * s, y: r.y + 14 * s, width: 46 * s, height: 46 * s)
        ExtensionIconPaint.draw(ext.id, glyph: ext.glyph, canvas: canvas, x: icon.x, y: icon.y, size: icon.width)
        let tx = icon.maxX + 12 * s, tw = r.maxX - tx - 12 * s
        let installed = WindowsExtensions.isInstalled(ext.id)
        // Room at the right for Install, or for Installed.
        p.label(ext.name, UIRect(x: tx, y: r.y + 10 * s, width: tw - (installed ? 100 : 70) * s, height: 20 * s), pixels: 13, semibold: true)
        p.label("\(ext.publisher) \u{00B7} v\(MarketplaceInfo.version(ext.id))", UIRect(x: tx, y: r.y + 29 * s, width: tw, height: 16 * s), pixels: 11, alpha: 0.55)
        p.label(ext.summary, UIRect(x: tx, y: r.y + 47 * s, width: tw, height: 17 * s), pixels: 11.5, alpha: 0.8)
        if !installed {
            button(p, "Install", id: "install:" + ext.id, right: r.maxX - 10 * s, y: r.y + 9 * s, height: 22, style: .primary)
        } else {
            let pw = pill(p, "Installed", right: r.maxX - 10 * s, y: r.y + 11 * s, color: TerminalPalette.ansi[2])
            pinToggle(ext, p: p, right: r.maxX - 10 * s - pw - 6 * s, y: r.y + 8 * s)
        }
        return r.maxY
    }

    /// The one picked, in full, as the Mac shows it. Returns where it ends.
    private func detail(_ ext: WindowsExtension, p: PanelPaint, canvas: Canvas, x: Float, y y0: Float, width: Float, scale s: Float) -> Float {
        var y = y0
        ExtensionIconPaint.draw(ext.id, glyph: ext.glyph, canvas: canvas, x: x, y: y, size: 84 * s)
        let tx = x + 84 * s + 18 * s, tw = x + width - tx
        p.label(ext.name, UIRect(x: tx, y: y + 1 * s, width: tw, height: 28 * s), pixels: 20, semibold: true)
        var px = tx
        px += pill(p, ext.publisher, x: px, y: y + 32 * s, color: TerminalPalette.accent) + 6 * s
        px += pill(p, "v" + MarketplaceInfo.version(ext.id), x: px, y: y + 32 * s, color: TerminalPalette.foreground) + 6 * s
        for c in MarketplaceInfo.categories(ext.id) { px += pill(p, c, x: px, y: y + 32 * s, color: TerminalPalette.ansi[4]) + 6 * s }
        var bx = tx
        let by = y + 58 * s
        if WindowsExtensions.isInstalled(ext.id) {
            bx += button(p, "Open \(ext.pageTitle)", id: "open:" + ext.id, x: bx, y: by, glyph: 0xE8A7, style: .primary) + 8 * s
            let pinned = WindowsExtensions.isPinned(ext.id)
            bx += button(p, pinned ? "Unpin from Edge Strip" : "Pin to Edge Strip", id: "pin2:" + ext.id, x: bx, y: by,
                         glyph: pinned ? 0xE77A : 0xE718, style: .secondary) + 8 * s
            bx += button(p, "Uninstall", id: "uninstall:" + ext.id, x: bx, y: by, style: .danger) + 8 * s
        } else {
            bx += button(p, "Install", id: "install:" + ext.id, x: bx, y: by, glyph: 0xE896, style: .primary) + 8 * s
        }
        y += 100 * s

        if let (message, good) = messages[ext.id] {
            let mh = paragraph(p, message, x: 0, y: 0, width: width - 44 * s, pixels: 12, measure: true)
            let color = good ? TerminalPalette.ansi[2] : TerminalPalette.ansi[1]
            p.fill(UIRect(x: x, y: y, width: width, height: mh + 20 * s), color, 0.12, radius: 8)
            p.icon(good ? 0xE73E : 0xE7BA, UIRect(x: x + 8 * s, y: y + 10 * s, width: 16 * s, height: 16 * s), pixels: 12, color: color)
            _ = paragraph(p, message, x: x + 30 * s, y: y + 10 * s, width: width - 44 * s, pixels: 12)
            y += mh + 32 * s
        }

        y += paragraph(p, ext.summary, x: x, y: y, width: width, pixels: 13) + 18 * s
        // An extension with an MCP server shows a Claude Code section here on the Mac; none on Windows has one yet.

        p.label("FEATURES", UIRect(x: x, y: y, width: width, height: 16 * s), pixels: 10.5, semibold: true, alpha: 0.55)
        y += 22 * s
        for f in ext.features {
            p.icon(0xE73E, UIRect(x: x, y: y, width: 14 * s, height: 16 * s), pixels: 10, color: TerminalPalette.accent)
            y += paragraph(p, f, x: x + 22 * s, y: y, width: width - 22 * s, pixels: 12.5) + 8 * s
        }
        let notes = MarketplaceInfo.notes(ext.id)
        if !notes.isEmpty {
            y += 12 * s
            p.label("GOOD TO KNOW", UIRect(x: x, y: y, width: width, height: 16 * s), pixels: 10.5, semibold: true, alpha: 0.55)
            y += 22 * s
            for n in notes {
                p.icon(0xE946, UIRect(x: x, y: y, width: 14 * s, height: 16 * s), pixels: 11, alpha: 0.55)
                y += paragraph(p, n, x: x + 22 * s, y: y, width: width - 22 * s, pixels: 12, alpha: 0.85) + 8 * s
            }
        }
        return y
    }

    // MARK: Drawing, as the Mac's page does

    private enum Style { case primary, secondary, danger }

    /// A button, as the Mac's: `x` its left edge, or `right` its right; an icon before its title if `glyph`. Returns its
    /// width. Lit under the pointer, darker while pressed.
    @discardableResult
    private func button(_ p: PanelPaint, _ title: String, id: String, x: Float? = nil, right: Float? = nil, y: Float, height: Float = 28,
                        glyph: UInt16? = nil, style: Style) -> Float {
        let s = p.scale
        let w = p.width(title, pixels: 12, semibold: true) + (glyph == nil ? 24 : 40) * s
        let r = UIRect(x: right.map { $0 - w } ?? x ?? 0, y: y, width: w, height: (height * s).rounded())
        let hot = hovered == id, down = hot && pressed == id
        let fg: UInt32
        switch style {
        case .primary:
            p.fill(r, TerminalPalette.accent, down ? 0.75 : hot ? 0.9 : 1, radius: 8)
            fg = HexColor(rgb: TerminalPalette.accent).luminance > 0.55 ? 0x000000 : 0xFFFFFF
        case .secondary:
            p.fill(r, TerminalPalette.foreground, down ? 0.16 : hot ? 0.12 : 0.07, radius: 8)
            sol_canvas_stroke_rounded(p.canvas.raw, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 8 * s, TerminalPalette.foreground, Self.border, 1)
            fg = TerminalPalette.foreground
        case .danger:
            let red = TerminalPalette.ansi[1]
            p.fill(r, red, down ? 0.3 : hot ? 0.22 : 0.14, radius: 8)
            fg = TerminalPalette.isDark ? red : TerminalPalette.mix(0x000000, red, 0.25)
        }
        var tx = r.x + 12 * s
        if let glyph {
            p.icon(glyph, UIRect(x: tx, y: r.y, width: 14 * s, height: r.height), pixels: 11.5, color: fg)
            tx += 18 * s
        }
        p.label(title, UIRect(x: tx, y: r.y, width: r.maxX - tx - 8 * s, height: r.height), pixels: 12, semibold: true,
                color: fg, alpha: style == .primary && fg == 0x000000 ? 0.85 : 1)
        buttons.append((id, r))
        return w
    }

    /// An installed extension's pin, just left of its Installed mark (`right` its right edge), as the Mac's: filled in the
    /// accent while its icon is on the edge strip, a click pinning or unpinning it.
    private func pinToggle(_ ext: WindowsExtension, p: PanelPaint, right: Float, y: Float) {
        let s = p.scale, id = "pin:" + ext.id, pinned = WindowsExtensions.isPinned(ext.id), hot = hovered == id
        let r = UIRect(x: right - 24 * s, y: y, width: 24 * s, height: 24 * s)
        if pinned || hot {
            p.fill(r, pinned ? TerminalPalette.accent : TerminalPalette.foreground, hot && pressed == id ? 0.28 : hot ? 0.2 : 0.14, radius: 6)
        }
        p.icon(pinned ? 0xE840 : 0xE718, r, pixels: 11, color: pinned ? TerminalPalette.accent : nil, alpha: pinned ? 1 : 0.55)
        buttons.append((id, r))
    }

    /// A rounded label in `color`, faint behind its text, as the Mac's pills: `x` its left edge, or `right` its right.
    /// Returns its width.
    @discardableResult
    private func pill(_ p: PanelPaint, _ text: String, x: Float? = nil, right: Float? = nil, y: Float, color: UInt32) -> Float {
        let s = p.scale, h = 18 * s
        let w = p.width(text, pixels: 10, semibold: true) + 12 * s
        let r = UIRect(x: right.map { $0 - w } ?? x ?? 0, y: y, width: w, height: h)
        p.fill(r, color, TerminalPalette.isDark ? 0.20 : 0.14, radius: 9)
        let tc = TerminalPalette.isDark ? color : TerminalPalette.mix(0x000000, color, 0.3)
        p.label(text, UIRect(x: r.x + 6 * s, y: r.y, width: w - 6 * s, height: h), pixels: 10, semibold: true, color: tc)
        return w
    }

    /// Wrapped text; returns its height (and only measures, with `measure`).
    private func paragraph(_ p: PanelPaint, _ text: String, x: Float, y: Float, width: Float, pixels: Float, alpha: Float = 1, measure: Bool = false) -> Float {
        let u = Array(text.utf16)
        return sol_canvas_paragraph(p.canvas.raw, x, y, width, u, Int32(u.count), pixels * p.scale, 0, TerminalPalette.foreground, alpha, measure ? 1 : 0)
    }

    // MARK: Installing

    /// Turns it on, as the Mac's Install does: it moves to Installed and stays shown here, with Open to show its page.
    private func install(_ id: String) {
        guard let ext = WindowsExtensions.find(id) else { return }
        WindowsExtensions.install(id)
        selected = id
        messages[id] = ("Installed. Open \(ext.pageTitle) shows its page in a tab of its own, and its icon is pinned to the edge strip.", true)
    }

    /// Turns it off and closes its pages, as the Mac's Uninstall does.
    private func uninstall(_ id: String) {
        WindowsExtensions.uninstall(id)
        messages[id] = nil
        uninstalled(id)
    }



    // MARK: Themes

    /// The index, read again when asked (or the first time).
    private func fetch(force: Bool) {
        guard force || load == .idle || load == .failed else { return }
        load = .loading
        if ThemeService.enabled, let r = ThemeService.list(session: ThemeMarketShare.storedSession()?.token) {
            startThread { [weak self] in
                let (data, status) = ThemeMarketShare.send(r, timeout: 20)
                self?.post {
                    guard let self else { return }
                    if status == 401 { ThemeMarketShare.forgetSession() }
                    if status == 200, let data { self.entries = ThemeService.parseList(data); self.load = .loaded } else { self.load = .failed }
                    self.invalidate()
                }
            }
            return
        }
        startThread { [weak self] in
            let file = NSTemporaryDirectory() + "solanum-themes-index-\(UUID().uuidString).json"
            let ok = wide(ThemeMarketplace.indexURL).withUnsafeBufferPointer { u in wide(file).withUnsafeBufferPointer { sol_download_file(u.baseAddress, $0.baseAddress) } } == 0
            let data = ok ? FileManager.default.contents(atPath: file) : nil
            try? FileManager.default.removeItem(atPath: file)
            self?.post {
                guard let self else { return }
                if let data { self.entries = ThemeMarketplace.parseIndex(data); self.load = .loaded } else { self.load = .failed }
                self.invalidate()
            }
        }
    }

    /// Marketplace themes installed, by id: the theme's name (their files say where they came from).
    private func installed() -> [String: String] {
        var out: [String: String] = [:]
        for (name, file) in AppSettings.shared.customThemeFiles {
            if let data = try? Data(contentsOf: file), let id = ThemeMarketplace.marketplaceID(data) { out[id] = name }
        }
        return out
    }

    private func install(_ e: ThemeMarketplace.Entry, apply: Bool) {
        guard !busy.contains(e.id), let dir = ThemeFiles.folder else { return }
        busy.insert(e.id)
        failedOne[e.id] = nil
        invalidate()
        if e.fromService { return installFromService(e, into: dir, apply: apply) }
        startThread { [weak self] in
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var problem: String?
            var themeData: Data?
            for (remote, local) in ThemeMarketplace.installNames(e) {
                let target = dir.appendingPathComponent(remote.hasSuffix("/theme.json") ? local + ".download" : local).path
                let url = ThemeMarketplace.rawBase + (remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote)
                let ok = wide(url).withUnsafeBufferPointer { u in wide(target).withUnsafeBufferPointer { sol_download_file(u.baseAddress, $0.baseAddress) } } == 0
                if !ok { problem = "Couldn't download \(local)"; break }
                if remote.hasSuffix("/theme.json") {
                    themeData = FileManager.default.contents(atPath: target)
                    try? FileManager.default.removeItem(atPath: target)
                }
            }
            // The theme file last, once its pictures are there.
            if problem == nil, let data = themeData, let json = ThemeMarketplace.installedJSON(data, entry: e) {
                try? json.write(to: dir.appendingPathComponent(e.id + ".json"))
            } else if problem == nil {
                problem = "Its theme.json couldn't be read"
            }
            self?.post {
                guard let self else { return }
                self.busy.remove(e.id)
                if let problem { self.failedOne[e.id] = problem }
                AppSettings.shared.reloadThemes()
                if apply, problem == nil, let name = self.installed()[e.id] { AppSettings.shared.set("theme", name) }
                self.invalidate()
            }
        }
    }

    /// Its theme file from the service (which counts the install), checked as any theme file is, installed under its id.
    private func installFromService(_ e: ThemeMarketplace.Entry, into dir: URL, apply: Bool) {
        guard let r = ThemeService.download(e.id) else { return }
        startThread { [weak self] in
            let (data, status) = ThemeMarketShare.send(r, timeout: 60)
            var result: Result<String, ThemePack.Problem>
            do {
                guard status == 200, let data else { throw ThemePack.Problem(ThemeService.message(data, status: status)) }
                result = ThemeMarketShare.install(try ThemePack.read(data), into: dir, apply: false, reload: false, marketplace: e.id)
            } catch {
                result = .failure(error as? ThemePack.Problem ?? ThemePack.Problem("Couldn't install it."))
            }
            self?.post {
                guard let self else { return }
                self.busy.remove(e.id)
                AppSettings.shared.reloadThemes()
                switch result {
                case .success(let name):
                    if let i = self.entries.firstIndex(where: { $0.id == e.id }) { self.entries[i].installs += 1 }
                    if apply { AppSettings.shared.set("theme", name) }
                case .failure(let p): self.failedOne[e.id] = p.message
                }
                self.invalidate()
            }
        }
    }

    /// Likes it (or not), signing in with GitHub first if need be: the code goes on the clipboard, GitHub's page opens,
    /// and the code shows above the cards until it's entered.
    private func toggleLike(_ e: ThemeMarketplace.Entry) {
        guard let session = ThemeMarketShare.storedSession()?.token else {
            guard signInCode == nil else { return }
            signInCode = ""
            invalidate()
            ThemeMarketShare.signIn(code: { [weak self] code in
                self?.signInCode = code.userCode
                FieldClipboard.set(code.userCode)
                ThemeMarketShare.open(code.verificationURL)
                self?.invalidate()
            }, wanted: { [weak self] in self?.signInCode != nil }, done: { [weak self] r in
                guard let self else { return }
                self.signInCode = nil
                switch r {
                case .success: self.fetch(force: true)
                case .failure(let p): self.failedOne[e.id] = p.message
                }
                self.invalidate()
            })
            return
        }
        guard let i = entries.firstIndex(where: { $0.id == e.id }), let r = ThemeService.like(e.id, on: !e.liked, session: session) else { return }
        let was = entries[i]
        entries[i].liked.toggle()
        entries[i].likes = max(0, was.likes + (was.liked ? -1 : 1))
        invalidate()
        startThread { [weak self] in
            let (data, status) = ThemeMarketShare.send(r)
            self?.post {
                guard let self, let k = self.entries.firstIndex(where: { $0.id == e.id }) else { return }
                if status == 200, let j = data.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) {
                    self.entries[k].likes = j["likes"] as? Int ?? self.entries[k].likes
                } else {
                    if status == 401 { ThemeMarketShare.forgetSession() }
                    self.entries[k].liked = was.liked
                    self.entries[k].likes = was.likes
                    self.failedOne[e.id] = ThemeService.message(data, status: status)
                }
                self.invalidate()
            }
        }
    }

    private func report(_ e: ThemeMarketplace.Entry, _ reason: String) {
        reporting = nil
        guard let r = ThemeService.report(e.id, reason: reason, session: ThemeMarketShare.storedSession()?.token) else { return }
        startThread { [weak self] in
            let (data, status) = ThemeMarketShare.send(r)
            self?.post {
                self?.failedOne[e.id] = status == 200 ? "Thanks. Someone will look at it." : ThemeService.message(data, status: status)
                self?.invalidate()
            }
        }
    }

    private func remove(_ e: ThemeMarketplace.Entry) {
        guard let dir = ThemeFiles.folder else { return }
        let name = installed()[e.id]
        for (_, local) in ThemeMarketplace.installNames(e) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(local)) }
        if let name, AppSettings.shared.themeName == name { AppSettings.shared.set("theme", ThemeSpecs.defaultName) }
        AppSettings.shared.reloadThemes()
        invalidate()
    }

    private func drawThemes(_ p: PanelPaint, canvas: Canvas, a: UIRect, x: Float, y y0: Float, width w: Float, s: Float) {
        var y = y0
        let about = Array("Themes people have shared. Install one and it's with your others, on Windows and on the Mac alike. To share one of yours, switch to it and use Share Theme… in Settings › Appearance.".utf16)
        y += sol_canvas_paragraph(canvas.raw, x, y, min(w, 720 * s), about, Int32(about.count), 12.5 * s, 0, TerminalPalette.foreground, 0.55, 0) + 20 * s
        if let code = signInCode {
            let text = code.isEmpty ? "Asking GitHub for a sign-in code\u{2026}"
                : "Sign in with GitHub: enter \(code) on the page that opened (it's on the clipboard). Solanum waits until you have."
            p.label(text, UIRect(x: x, y: y, width: min(w, 720 * s) - 90 * s, height: 20 * s), semibold: true)
            button(p, "Cancel", x: x + min(w, 720 * s) - 80 * s, y: y - 3 * s, primary: false, s: s) { [weak self] in self?.signInCode = nil }
            y += 34 * s
        }
        switch load {
        case .idle, .loading:
            if load == .idle { fetch(force: false) }
            p.label("Loading themes…", UIRect(x: x, y: y, width: w, height: 20 * s), alpha: 0.55)
            return
        case .failed:
            p.label("Couldn't load the themes.", UIRect(x: x, y: y, width: w, height: 20 * s), color: 0xE06C75)
            let r = UIRect(x: x, y: y + 26 * s, width: 90 * s, height: 26 * s)
            p.fill(r, TerminalPalette.foreground, 0.08, radius: 6)
            p.label("Try Again", UIRect(x: r.x + 12 * s, y: r.y, width: r.width, height: r.height), semibold: true)
            spots.append((r, { [weak self] in self?.fetch(force: true); self?.invalidate() }))
            return
        case .loaded: break
        }
        if entries.isEmpty {
            p.label("No themes yet.", UIRect(x: x, y: y, width: w, height: 20 * s), alpha: 0.55)
            return
        }
        let have = installed(), current = AppSettings.shared.themeName
        let cardW = 300 * s, gap = 16 * s, cardH = 200 * s
        let cols = max(1, Int((w + gap) / (cardW + gap)))
        let cw = (w - Float(cols - 1) * gap) / Float(cols)
        for (i, e) in entries.enumerated() {
            let r = UIRect(x: x + Float(i % cols) * (cw + gap), y: y + Float(i / cols) * (cardH + gap), width: cw, height: cardH)
            guard r.maxY > a.y, r.y < a.maxY else { continue }
            sol_canvas_fill_rounded(canvas.raw, r.x, r.y, r.width, r.height, 8 * s, TerminalPalette.foreground, 0.04)
            sol_canvas_stroke_rounded(canvas.raw, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, 8 * s, TerminalPalette.foreground, 0.1, 1)
            // Its preview: its background, a prompt and a few words in its colors, its sixteen colors along the foot.
            let pv = UIRect(x: r.x + 10 * s, y: r.y + 10 * s, width: r.width - 20 * s, height: 110 * s)
            let bg = ThemeMarketplace.rgb(e.background) ?? 0, fg = ThemeMarketplace.rgb(e.foreground) ?? 0xFFFFFF
            func c(_ i: Int) -> UInt32 { e.ansi.indices.contains(i) ? ThemeMarketplace.rgb(e.ansi[i]) ?? fg : fg }
            sol_canvas_fill_rounded(canvas.raw, pv.x, pv.y, pv.width, pv.height, 6 * s, bg, 1)
            let lines: [(String, UInt32)] = [("~/projects main", c(4)), ("$ git status", fg), ("modified: theme.json", c(1)), ("new file: background.jpg", c(2))]
            for (k, l) in lines.enumerated() {
                p.mono(l.0, x: pv.x + 10 * s, y: pv.y + (8 + Float(k) * 18) * s, maxCells: 40, color: l.1)
            }
            let sw = (pv.width - 20 * s) / 16
            for k in 0..<16 { sol_canvas_fill_rounded(canvas.raw, pv.x + 10 * s + Float(k) * sw, pv.maxY - 16 * s, sw - 2 * s, 7 * s, 2 * s, c(k), 1) }
            if let accent = e.accent.flatMap(ThemeMarketplace.rgb) {
                sol_canvas_fill_rounded(canvas.raw, pv.maxX - 24 * s, pv.y + 9 * s, 13 * s, 13 * s, 6.5 * s, accent, 1)
            }
            // From the service: a heart with its likes (yours filled) beside the name, which likes it or not.
            var nameW = r.width - 24 * s
            if e.fromService {
                let likes = "\(e.likes)", lw = p.width(likes, pixels: 11.5, semibold: true) + 30 * s
                let lr = UIRect(x: r.maxX - 12 * s - lw, y: pv.maxY + 6 * s, width: lw, height: 22 * s)
                let red = c(1)
                p.icon(e.liked ? 0xEB52 : 0xEB51, UIRect(x: lr.x + 4 * s, y: lr.y, width: 16 * s, height: lr.height), pixels: 11.5, color: e.liked ? red : nil, alpha: e.liked ? 1 : 0.55)
                p.label(likes, UIRect(x: lr.x + 22 * s, y: lr.y, width: lw - 22 * s, height: lr.height), pixels: 11.5, semibold: true, color: e.liked ? red : nil, alpha: e.liked ? 1 : 0.55)
                spots.append((lr, { [weak self] in self?.toggleLike(e) }))
                nameW -= lw + 6 * s
            }
            p.label(e.name, UIRect(x: r.x + 12 * s, y: pv.maxY + 8 * s, width: nameW, height: 18 * s), pixels: 13.5, semibold: true)
            let installs = e.fromService ? (e.installs == 1 ? "1 install" : "\(e.installs) installs") : ""
            p.label([e.author.isEmpty ? "" : "by " + e.author, installs, e.image != nil ? "with a picture" : ""].filter { !$0.isEmpty }.joined(separator: " · "),
                    UIRect(x: r.x + 12 * s, y: pv.maxY + 27 * s, width: r.width - 24 * s, height: 16 * s), pixels: 11, alpha: 0.55)
            // Its buttons, or what's happening.
            let btnY = r.maxY - 34 * s
            if reporting == e.id {
                // What's wrong with it, for the reviewers.
                var rx = r.x + 12 * s
                for (title, reason) in [("Offensive", "It's offensive"), ("Copied", "It copies someone else's work"), ("Broken", "It's broken or empty")] {
                    rx += button(p, title, x: rx, y: btnY, primary: false, s: s) { [weak self] in self?.report(e, reason) } + 6 * s
                }
                // Not after all.
                let cancel = UIRect(x: r.maxX - 12 * s - 26 * s, y: btnY, width: 26 * s, height: 26 * s)
                p.icon(0xE711, cancel, pixels: 12, alpha: 0.55)
                spots.append((cancel, { [weak self] in self?.reporting = nil }))
                p.label("What's wrong with it?", UIRect(x: r.x + 12 * s, y: btnY - 18 * s, width: r.width - 24 * s, height: 16 * s), pixels: 11, alpha: 0.7)
                continue
            }
            if e.fromService, !busy.contains(e.id) {
                let fr = UIRect(x: r.maxX - 12 * s - 26 * s, y: btnY, width: 26 * s, height: 26 * s)
                p.icon(0xE7C1, fr, pixels: 12, alpha: 0.55)
                spots.append((fr, { [weak self] in self?.reporting = e.id }))
            }
            if busy.contains(e.id) {
                p.label("Downloading…", UIRect(x: r.x + 12 * s, y: btnY, width: 200 * s, height: 26 * s), alpha: 0.55)
            } else if let name = have[e.id] {
                if name == current {
                    p.label("Applied", UIRect(x: r.x + 12 * s, y: btnY, width: 100 * s, height: 26 * s), semibold: true, color: 0x8AB17D)
                } else {
                    button(p, "Apply", x: r.x + 12 * s, y: btnY, primary: true, s: s) { AppSettings.shared.set("theme", name) }
                }
                let rw = p.width("Remove", pixels: 12, semibold: true) + 24 * s
                button(p, "Remove", x: r.maxX - 12 * s - rw - (e.fromService ? 32 * s : 0), y: btnY, primary: false, s: s) { [weak self] in self?.remove(e) }
            } else {
                let w1 = button(p, "Install & Apply", x: r.x + 12 * s, y: btnY, primary: true, s: s) { [weak self] in self?.install(e, apply: true) }
                button(p, "Install", x: r.x + 20 * s + w1, y: btnY, primary: false, s: s) { [weak self] in self?.install(e, apply: false) }
            }
            if let problem = failedOne[e.id] {
                p.label(problem, UIRect(x: r.x + 12 * s, y: btnY - 18 * s, width: r.width - 24 * s, height: 16 * s), pixels: 11, color: 0xE06C75)
            }
        }
    }

    @discardableResult
    private func button(_ p: PanelPaint, _ title: String, x: Float, y: Float, primary: Bool, s: Float, _ action: @escaping () -> Void) -> Float {
        let w = p.width(title, pixels: 12, semibold: true) + 24 * s
        let r = UIRect(x: x, y: y, width: w, height: 26 * s)
        p.fill(r, primary ? TerminalPalette.accent : TerminalPalette.foreground, primary ? 1 : 0.08, radius: 6)
        p.label(title, UIRect(x: r.x + 12 * s, y: r.y, width: w, height: r.height), pixels: 12, semibold: true, color: primary ? TerminalPalette.background : nil)
        spots.append((r, action))
        return w
    }

    func mouse(_ message: UINT, x: Float, y: Float, in area: UIRect, scale: Float) -> Bool {
        // The extensions' buttons and cards light up under the pointer; the themes' spots just click.
        let under = buttons.last { $0.rect.contains(x, y) }?.id
        if under != hovered {
            hovered = under
            invalidate()
        }
        if message == Win.WM_LBUTTONDOWN {
            pressed = under
            if under != nil { invalidate() }
            return under != nil
        }
        guard message == Win.WM_LBUTTONUP else { return false }
        let down = pressed
        pressed = nil
        if let id = under {
            // Pressed and let go on the same one (a press that started elsewhere, say the divider's, doesn't click).
            if down == nil || down == id { press(id) } else { invalidate() }
            return true
        }
        guard let spot = spots.last(where: { $0.0.contains(x, y) }) else { return false }
        spot.1()
        invalidate()
        return true
    }

    func mouseLeft() {
        if hovered != nil || pressed != nil { hovered = nil; pressed = nil; invalidate() }
    }

    /// What a button or card does, by its id ("install:web-pages"); the tests press them too.
    func press(_ id: String) {
        let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        switch parts[0] {
        case "card": selected = parts[1]
        case "install": install(parts[1])
        case "open": open(parts[1])
        case "uninstall": uninstall(parts[1])
        case "pin", "pin2": WindowsExtensions.setPinned(parts[1], !WindowsExtensions.isPinned(parts[1]))
        case "tab":
            showsThemes = parts[1] == "themes"
            scrollY = 0
            if showsThemes { fetch(force: false) }
        default: break
        }
        invalidate()
    }

    /// For tests: the buttons and cards drawn last frame, by id.
    var buttonsForTest: [String] { buttons.map(\.id) }
    /// For tests: what the picked extension's details say installing it did.
    func messageForTest(_ id: String) -> String? { messages[id]?.0 }

    func scroll(lines: Int, x: Float, y: Float, in area: UIRect, scale: Float) {
        scrollY = max(0, min(scrollY - Float(lines) * 40 * scale, max(0, contentHeight - viewHeight)))
        invalidate()
    }

    func key(_ key: Int32, shift: Bool, ctrl: Bool) -> Bool { false }
    func typed(_ text: String) {}
    func reload() { invalidate() }
}

/// What the marketplace shows of an extension that `WindowsExtension` doesn't carry, as the Mac's `SolanumExtension`
/// does: its version, categories, and what's good to know before installing it.
private enum MarketplaceInfo {
    static func version(_ id: String) -> String { "1.0.0" }

    static func categories(_ id: String) -> [String] {
        id == WindowsExtensions.webPages.id ? ["Web", "Network"] : []
    }

    static func notes(_ id: String) -> [String] {
        guard id == WindowsExtensions.webPages.id else { return [] }
        return ["Your sites, and the certificates you trust for them, are kept in %APPDATA%\\Solanum\\extensions\\web-pages\\sites.json."]
    }
}

/// Extensions' icons as the Mac draws them (Core/ExtensionIcons.swift): the tile shading from its top color to its
/// foot's, and the glyph's white strokes on it. One without a Core icon gets its Segoe glyph on a tile in the accent.
enum ExtensionIconPaint {
    /// Each icon's glyph as SVG path data in a 100-unit square, made once.
    nonisolated(unsafe) private static var paths: [ExtensionIcon: String] = [:]

    /// `id`'s icon, `size` on a side at (x, y); `glyph` for one Core doesn't describe.
    static func draw(_ id: String, glyph: UInt16, canvas: Canvas, x: Float, y: Float, size: Float) {
        if let icon = ExtensionIcons.icon(for: id) { return draw(icon, canvas: canvas, x: x, y: y, size: size) }
        sol_canvas_fill_rounded(canvas.raw, x, y, size, size, size * 0.22, TerminalPalette.accent, 1)
        sol_canvas_draw_icon(canvas.raw, x, y, size, size, glyph, size * 0.5, 0xFFFFFF, 0.95)
    }

    static func draw(_ icon: ExtensionIcon, canvas: Canvas, x: Float, y: Float, size: Float) {
        var colors: [UInt32] = [icon.top, icon.bottom], alphas: [Float] = [1, 1], stops: [Float] = [0, 1]
        sol_canvas_fill_linear(canvas.raw, x, y, size, size, size * Float(icon.corner), x, y, x, y + size, &colors, &alphas, &stops, 2)
        let d: String
        if let known = paths[icon] { d = known } else { d = icon.svgPath(size: 100); paths[icon] = d }
        // The path is in a 100-unit square, so its line width is in hundredths of the icon.
        let k = size / 100
        let line = max(Float(icon.minLineWidth), Float(icon.lineWidth) * size) / k
        sol_canvas_stroke_svg_path(canvas.raw, d, x, y, k, 0xFFFFFF, Float(icon.glyphAlpha), line)
    }
}
