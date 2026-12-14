import CCanvas
import Foundation
import WinSDK

/// The Extensions page (Ctrl+Shift+X, or the puzzle piece left of the theme name), in a sub-tab of its own as on the Mac:
/// what's installed, each with Open and Uninstall, and the marketplace, each with Install (WindowsExtensions); and Themes, the themes people share, as on
/// the Mac: from the themes service (Core/ThemeService.swift) with likes, install counts and Report, or, until one is set
/// up, from the GitHub repository (Core/ThemeMarketplace.swift); each a card in its own colors, installed with a click.
final class ExtensionsPanel: ColumnPanel {
    var invalidate: () -> Void = {}
    /// Runs work on the window's thread (downloads finish on their own).
    var post: (@escaping () -> Void) -> Void = { $0() }
    var showsThemes = false
    /// Opens an installed extension's page.
    var open: (String) -> Void = { _ in }
    /// An extension was uninstalled: its pages close.
    var uninstalled: (String) -> Void = { _ in }
    /// The extensions' buttons drawn last frame ("install:<id>", "open:<id>", "uninstall:<id>"), and the one under the
    /// pointer.
    private var buttons: [(id: String, rect: UIRect)] = []
    private var hovered: String?

    private enum Load { case idle, loading, loaded, failed }
    private var load = Load.idle
    private var entries: [ThemeMarketplace.Entry] = []
    private var busy: Set<String> = []
    private var failedOne: [String: String] = [:]
    /// Where things to click were drawn this frame.
    private var spots: [(UIRect, () -> Void)] = []
    private var scrollY: Float = 0
    /// The theme whose card asks what's wrong with it (its flag pressed).
    private var reporting: String?
    /// Signing in to like a theme: the code to type on GitHub, shown above the cards while Solanum waits.
    private var signInCode: String?

    func draw(on canvas: Canvas, in a: UIRect, scale s: Float) {
        let p = PanelPaint(canvas: canvas, scale: s)
        spots = []
        buttons = []
        p.backdrop(a, TerminalPalette.page)
        sol_canvas_push_clip(canvas.raw, a.x, a.y, a.width, a.height)
        defer { sol_canvas_pop_clip(canvas.raw) }
        let pad = 24 * s, width = min(a.width - pad * 2, (showsThemes ? 1000 : 720) * s)
        var y = a.y + 22 * s - scrollY
        p.label(showsThemes ? "Themes" : "Extensions", UIRect(x: a.x + pad, y: y, width: width, height: 30 * s), pixels: 22, semibold: true)
        // Extensions | Themes, at the right.
        var bx = a.x + a.width - pad
        for (title, themes) in [("Themes", true), ("Extensions", false)] {
            let w = p.width(title, pixels: 12.5, semibold: true) + 24 * s
            let r = UIRect(x: bx - w, y: y + 1 * s, width: w, height: 28 * s)
            let on = showsThemes == themes
            p.fill(r, on ? TerminalPalette.accent : TerminalPalette.foreground, on ? 1 : 0.08, radius: 6)
            p.label(title, UIRect(x: r.x + 12 * s, y: r.y, width: w, height: r.height), pixels: 12.5, semibold: true,
                    color: on ? TerminalPalette.background : nil)
            spots.append((r, { [weak self] in
                guard let self else { return }
                self.showsThemes = themes
                self.scrollY = 0
                if themes { self.fetch(force: false) }
                self.invalidate()
            }))
            bx = r.x - 8 * s
        }
        y += 34 * s
        if showsThemes { return drawThemes(p, canvas: canvas, a: a, x: a.x + pad, y: y, width: a.width - pad * 2, s: s) }
        let about = Array("Add features to Solanum. An extension can bring its own page, beside your terminal like Git Graph, and give Claude Code new tools through an MCP server that Solanum runs itself.".utf16)
        y += sol_canvas_paragraph(canvas.raw, a.x + pad, y, width, about, Int32(about.count), 12.5 * s, 0, TerminalPalette.foreground, 0.55, 0) + 22 * s
        let installed = WindowsExtensions.installed.compactMap(WindowsExtensions.find)
        let offered = WindowsExtensions.catalog
        for (title, list, empty) in [("Installed", installed, "Nothing installed yet."), ("Marketplace", offered, "Nothing here yet. Extensions you can add will show up here.")] {
            let cardWidth = min(width, 420 * s)
            p.label(title.uppercased(), UIRect(x: a.x + pad, y: y, width: width, height: 16 * s), pixels: 10.5, semibold: true, alpha: 0.5)
            let count = "\(list.count)", cw = p.width(count, pixels: 10.5)
            p.label(count, UIRect(x: a.x + pad + cardWidth - cw, y: y, width: cw + 1, height: 16 * s), pixels: 10.5, alpha: 0.35)
            y += 22 * s
            if list.isEmpty {
                // An empty card where the extensions would be listed.
                let card = UIRect(x: a.x + pad, y: y, width: cardWidth, height: 56 * s)
                // Solanum's one corner radius, its panes' cards', as every surface an extension page draws has on the Mac.
                sol_canvas_fill_rounded(canvas.raw, card.x, card.y, card.width, card.height, 8 * s, TerminalPalette.foreground, 0.04)
                sol_canvas_stroke_rounded(canvas.raw, card.x + 0.5, card.y + 0.5, card.width - 1, card.height - 1, 8 * s, TerminalPalette.foreground, 0.08, 1)
                p.icon(0xEA86, UIRect(x: card.x + 12 * s, y: card.y, width: 24 * s, height: card.height), pixels: 14, alpha: 0.35)
                let text = Array(empty.utf16)
                _ = sol_canvas_paragraph(canvas.raw, card.x + 44 * s, card.y + (title == "Installed" ? 19 : 11) * s, card.width - 56 * s, text, Int32(text.count), 12 * s, 0,
                                         TerminalPalette.foreground, 0.55, 0)
                y += card.height + 22 * s
                continue
            }
            for ext in list {
                y += drawCard(ext, p: p, canvas: canvas, x: a.x + pad, y: y, width: cardWidth, inInstalled: title == "Installed", scale: s) + 10 * s
            }
            y += 12 * s
        }
    }

    /// One extension's card: its icon, name and publisher, what it does, and its buttons. Returns its height.
    private func drawCard(_ ext: WindowsExtension, p: PanelPaint, canvas: Canvas, x: Float, y: Float, width: Float, inInstalled: Bool, scale s: Float) -> Float {
        let isInstalled = WindowsExtensions.isInstalled(ext.id)
        let textX = x + 52 * s, textW = width - 64 * s
        let summary = Array(ext.summary.utf16)
        let summaryH = sol_canvas_paragraph(canvas.raw, textX, 0, textW, summary, Int32(summary.count), 12 * s, 0, 0, 0, 1)
        var featuresH: Float = 0
        if !inInstalled {
            for f in ext.features {
                let u = Array(("\u{2022}  " + f).utf16)
                featuresH += sol_canvas_paragraph(canvas.raw, textX, 0, textW, u, Int32(u.count), 11.5 * s, 0, 0, 0, 1) + 2 * s
            }
        }
        let h = 14 * s + 20 * s + 4 * s + summaryH + (featuresH > 0 ? 8 * s + featuresH : 0) + 12 * s + 28 * s + 14 * s
        let card = UIRect(x: x, y: y, width: width, height: h)
        sol_canvas_fill_rounded(canvas.raw, card.x, card.y, card.width, card.height, 8 * s, TerminalPalette.foreground, 0.04)
        sol_canvas_stroke_rounded(canvas.raw, card.x + 0.5, card.y + 0.5, card.width - 1, card.height - 1, 8 * s, TerminalPalette.foreground, 0.08, 1)
        p.icon(ext.glyph, UIRect(x: card.x + 12 * s, y: card.y + 12 * s, width: 28 * s, height: 28 * s), pixels: 20, color: TerminalPalette.accent)
        var ty = card.y + 14 * s
        p.label(ext.name, UIRect(x: textX, y: ty, width: textW, height: 20 * s), pixels: 14, semibold: true)
        let nameW = p.width(ext.name, pixels: 14, semibold: true)
        p.label(ext.publisher, UIRect(x: textX + nameW + 8 * s, y: ty, width: max(textW - nameW - 8 * s, 0), height: 20 * s), pixels: 11.5, alpha: 0.45)
        ty += 24 * s
        ty += sol_canvas_paragraph(canvas.raw, textX, ty, textW, summary, Int32(summary.count), 12 * s, 0, TerminalPalette.foreground, 0.7, 0)
        if featuresH > 0 {
            ty += 8 * s
            for f in ext.features {
                let u = Array(("\u{2022}  " + f).utf16)
                ty += sol_canvas_paragraph(canvas.raw, textX, ty, textW, u, Int32(u.count), 11.5 * s, 0, TerminalPalette.foreground, 0.55, 0) + 2 * s
            }
        }
        ty += 12 * s
        var bx = textX
        let actions: [(id: String, title: String, primary: Bool)] = inInstalled
            ? [("open:" + ext.id, "Open", true), ("uninstall:" + ext.id, "Uninstall", false)]
            : isInstalled ? [("open:" + ext.id, "Installed \u{2014} Open", false)] : [("install:" + ext.id, "Install", true)]
        for action in actions {
            let r = UIRect(x: bx, y: ty, width: p.width(action.title, pixels: 12, semibold: true) + 28 * s, height: (28 * s).rounded())
            p.textButton(action.title, r, hovered: hovered == action.id, primary: action.primary)
            buttons.append((action.id, r))
            bx = r.maxX + 8 * s
        }
        return h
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
        // The extensions' buttons light up under the pointer; the themes' spots just click.
        let under = buttons.first { $0.rect.contains(x, y) }?.id
        if under != hovered {
            hovered = under
            invalidate()
        }
        guard message == Win.WM_LBUTTONUP else { return false }
        if let id = under {
            press(id)
            return true
        }
        guard let spot = spots.last(where: { $0.0.contains(x, y) }) else { return false }
        spot.1()
        invalidate()
        return true
    }

    func mouseLeft() {
        if hovered != nil { hovered = nil; invalidate() }
    }

    /// What an extension's button does, by its id ("install:web-pages"); the tests press them too.
    func press(_ id: String) {
        let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        switch parts[0] {
        case "install":
            WindowsExtensions.install(parts[1])
            open(parts[1])
        case "open": open(parts[1])
        case "uninstall":
            WindowsExtensions.uninstall(parts[1])
            uninstalled(parts[1])
        default: break
        }
        invalidate()
    }

    func scroll(lines: Int, x: Float, y: Float, in area: UIRect, scale: Float) {
        scrollY = max(0, scrollY - Float(lines) * 40 * scale)
        invalidate()
    }

    func key(_ key: Int32, shift: Bool, ctrl: Bool) -> Bool { false }
    func typed(_ text: String) {}
    func reload() { invalidate() }
}
