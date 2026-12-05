import CCanvas
import Foundation
import WinSDK

/// The Extensions page (Ctrl+Shift+X, or the puzzle piece left of the theme name), in a sub-tab of its own as on the Mac:
/// what's installed, and the marketplace (nothing's offered on Windows yet); and Themes, the themes people share, as on
/// the Mac (Core/ThemeMarketplace.swift): each a card in its own colors, installed into the themes folder with a click.
final class ExtensionsPanel: ColumnPanel {
    var invalidate: () -> Void = {}
    /// Runs work on the window's thread (downloads finish on their own).
    var post: (@escaping () -> Void) -> Void = { $0() }
    var showsThemes = false

    private enum Load { case idle, loading, loaded, failed }
    private var load = Load.idle
    private var entries: [ThemeMarketplace.Entry] = []
    private var busy: Set<String> = []
    private var failedOne: [String: String] = [:]
    /// Where things to click were drawn this frame.
    private var spots: [(UIRect, () -> Void)] = []
    private var scrollY: Float = 0

    func draw(on canvas: Canvas, in a: UIRect, scale s: Float) {
        let p = PanelPaint(canvas: canvas, scale: s)
        spots = []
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
        for (title, empty) in [("Installed", "Nothing installed yet."), ("Marketplace", "Nothing here yet. Extensions you can add will show up here.")] {
            p.label(title.uppercased(), UIRect(x: a.x + pad, y: y, width: width, height: 16 * s), pixels: 10.5, semibold: true, alpha: 0.5)
            let zero = "0", zw = p.width(zero, pixels: 10.5)
            p.label(zero, UIRect(x: a.x + pad + min(width, 320 * s) - zw, y: y, width: zw + 1, height: 16 * s), pixels: 10.5, alpha: 0.35)
            y += 22 * s
            // An empty card where the extensions would be listed.
            let card = UIRect(x: a.x + pad, y: y, width: min(width, 320 * s), height: 56 * s)
            // Solanum's one corner radius, its panes' cards', as every surface an extension page draws has on the Mac.
            sol_canvas_fill_rounded(canvas.raw, card.x, card.y, card.width, card.height, 8 * s, TerminalPalette.foreground, 0.04)
            sol_canvas_stroke_rounded(canvas.raw, card.x + 0.5, card.y + 0.5, card.width - 1, card.height - 1, 8 * s, TerminalPalette.foreground, 0.08, 1)
            p.icon(0xEA86, UIRect(x: card.x + 12 * s, y: card.y, width: 24 * s, height: card.height), pixels: 14, alpha: 0.35)
            let text = Array(empty.utf16)
            _ = sol_canvas_paragraph(canvas.raw, card.x + 44 * s, card.y + (title == "Installed" ? 19 : 11) * s, card.width - 56 * s, text, Int32(text.count), 12 * s, 0,
                                     TerminalPalette.foreground, 0.55, 0)
            y += card.height + 22 * s
        }
    }

    // MARK: Themes

    /// The index, read again when asked (or the first time).
    private func fetch(force: Bool) {
        guard force || load == .idle || load == .failed else { return }
        load = .loading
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
        let about = Array("Themes people have shared. Install one and it's with your others, on Windows and on the Mac alike. To share one of yours, use Share Theme… in Solanum's Settings on the Mac, or open a pull request at github.com/\(ThemeMarketplace.repository).".utf16)
        y += sol_canvas_paragraph(canvas.raw, x, y, min(w, 720 * s), about, Int32(about.count), 12.5 * s, 0, TerminalPalette.foreground, 0.55, 0) + 20 * s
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
            p.label(e.name, UIRect(x: r.x + 12 * s, y: pv.maxY + 8 * s, width: r.width - 24 * s, height: 18 * s), pixels: 13.5, semibold: true)
            let by = e.author.isEmpty ? "" : "by " + e.author
            p.label(by + (e.image != nil ? (by.isEmpty ? "" : " · ") + "with a picture" : ""), UIRect(x: r.x + 12 * s, y: pv.maxY + 27 * s, width: r.width - 24 * s, height: 16 * s),
                    pixels: 11, alpha: 0.55)
            // Its buttons, or what's happening.
            let btnY = r.maxY - 34 * s
            if busy.contains(e.id) {
                p.label("Downloading…", UIRect(x: r.x + 12 * s, y: btnY, width: 200 * s, height: 26 * s), alpha: 0.55)
            } else if let name = have[e.id] {
                if name == current {
                    p.label("Applied", UIRect(x: r.x + 12 * s, y: btnY, width: 100 * s, height: 26 * s), semibold: true, color: 0x8AB17D)
                } else {
                    button(p, "Apply", x: r.x + 12 * s, y: btnY, primary: true, s: s) { AppSettings.shared.set("theme", name) }
                }
                let rw = p.width("Remove", pixels: 12, semibold: true) + 24 * s
                button(p, "Remove", x: r.maxX - 12 * s - rw, y: btnY, primary: false, s: s) { [weak self] in self?.remove(e) }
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
        guard message == Win.WM_LBUTTONUP, let spot = spots.last(where: { $0.0.contains(x, y) }) else { return false }
        spot.1()
        invalidate()
        return true
    }

    func scroll(lines: Int, x: Float, y: Float, in area: UIRect, scale: Float) {
        guard showsThemes else { return }
        scrollY = max(0, scrollY - Float(lines) * 40 * scale)
        invalidate()
    }

    func key(_ key: Int32, shift: Bool, ctrl: Bool) -> Bool { false }
    func typed(_ text: String) {}
    func reload() { invalidate() }
}
