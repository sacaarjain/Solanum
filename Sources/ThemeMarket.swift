import AppKit

// The themes side of the Extensions page (and Settings › Themes' Share Theme…): themes people share, from the themes
// service (Core/ThemeService.swift) with likes, install counts and Report, or, until one is set up, from the GitHub
// repository ThemeMarketplace names; installed into the themes folder. Share Theme… opens ThemeSheet (a theme file, a
// link, or the marketplace); proposing one as a pull request is left only for when there's no service.

final class ThemeMarket {
    static let shared = ThemeMarket()
    enum State: Equatable { case idle, loading, loaded, failed(String) }
    private(set) var state = State.idle
    private(set) var entries: [ThemeMarketplace.Entry] = []
    /// Marketplace themes installed, by id: the theme's name.
    private(set) var installed: [String: String] = [:]
    private(set) var busy: Set<String> = []
    private(set) var messages: [String: (String, Bool)] = [:]
    var onChange: (() -> Void)?

    /// The index, read again when asked (or the first time).
    func load(force: Bool = false) {
        noteInstalled()
        guard force || state == .idle || { if case .failed = state { return true } else { return false } }() else { return }
        state = .loading
        onChange?()
        if ThemeService.enabled, let r = ThemeService.list(session: ThemeAccount.shared.session) {
            ThemeHTTP.send(r, timeout: 20) { [weak self] data, status in
                guard let self else { return }
                if status == 401 { ThemeAccount.shared.expired() }
                if status == 200, let data {
                    self.entries = ThemeService.parseList(data)
                    self.state = .loaded
                } else {
                    self.state = .failed(ThemeService.message(data, status: status))
                }
                self.onChange?()
            }
            return
        }
        // Past GitHub's cache of a few minutes, so a theme just merged shows.
        guard let url = URL(string: ThemeMarketplace.indexURL + "?t=\(Int(Date().timeIntervalSince1970))") else { return }
        // Never from a cache: the list changes as themes are merged.
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 20)
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let data, (response as? HTTPURLResponse).map({ $0.statusCode == 200 }) ?? true {
                    self.entries = ThemeMarketplace.parseIndex(data)
                    self.state = .loaded
                } else {
                    self.state = .failed(error?.localizedDescription ?? "The themes list didn't come (\((response as? HTTPURLResponse)?.statusCode ?? 0)).")
                }
                self.onChange?()
            }
        }.resume()
    }

    /// Which installed themes came from the marketplace (their files say so).
    func noteInstalled() {
        var found: [String: String] = [:]
        for t in ThemeLibrary.custom {
            guard let f = t.file, let data = try? Data(contentsOf: f), let id = ThemeMarketplace.marketplaceID(data) else { continue }
            found[id] = t.name
        }
        installed = found
    }

    /// Its files downloaded into the themes folder, then the themes read again; `apply` switches to it.
    func install(_ e: ThemeMarketplace.Entry, apply: Bool) {
        guard !busy.contains(e.id) else { return }
        busy.insert(e.id)
        messages[e.id] = nil
        onChange?()
        if e.fromService { return installFromService(e, apply: apply) }
        let dir = Config.shared.themesDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let group = DispatchGroup()
        var failed: [String] = []
        var themeData: Data?
        for (remote, local) in ThemeMarketplace.installNames(e) {
            guard let url = URL(string: ThemeMarketplace.rawBase + remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!) else { continue }
            group.enter()
            URLSession.shared.dataTask(with: url) { data, response, _ in
                DispatchQueue.main.async {
                    defer { group.leave() }
                    guard let data, (response as? HTTPURLResponse).map({ $0.statusCode == 200 }) ?? true else { failed.append(local); return }
                    if remote.hasSuffix("/theme.json") { themeData = data } else { try? data.write(to: dir.appendingPathComponent(local)) }
                }
            }.resume()
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.busy.remove(e.id)
            // The theme file last, once its pictures are there, so it never shows without them.
            if let data = themeData, let json = ThemeMarketplace.installedJSON(data, entry: e), failed.isEmpty {
                try? json.write(to: dir.appendingPathComponent(e.id + ".json"))
                ThemeLibrary.loadCustomThemes(from: dir)
                self.noteInstalled()
                if apply, let name = self.installed[e.id] { self.apply(name) }
                self.messages[e.id] = ("Installed", true)
            } else {
                self.messages[e.id] = ("Couldn't download " + (failed.isEmpty ? "it" : failed.joined(separator: ", ")), false)
            }
            self.onChange?()
        }
    }

    /// Its theme file from the service, checked as any theme file is, then installed under its id.
    private func installFromService(_ e: ThemeMarketplace.Entry, apply: Bool) {
        guard let r = ThemeService.download(e.id) else { return }
        ThemeHTTP.send(r, timeout: 60) { [weak self] data, status in
            guard let self else { return }
            self.busy.remove(e.id)
            do {
                guard status == 200, let data else { throw ThemePack.Problem(ThemeService.message(data, status: status)) }
                let c = try ThemePack.read(data)
                if let problem = ThemeImport.install(c, marketplace: e.id, apply: apply) { throw ThemePack.Problem(problem) }
                if let i = self.entries.firstIndex(where: { $0.id == e.id }) { self.entries[i].installs += 1 }
                self.messages[e.id] = ("Installed", true)
            } catch {
                self.messages[e.id] = ((error as? ThemePack.Problem)?.message ?? "Couldn't install it.", false)
            }
            self.onChange?()
        }
    }

    /// Likes it (or not), signing in first if needed; the count changes at once, and back if the service says no.
    func toggleLike(_ e: ThemeMarketplace.Entry, from window: NSWindow?) {
        guard let session = ThemeAccount.shared.session else {
            let sheet = ThemeSheet.show(.signIn, in: window)
            sheet?.signedIn { [weak self, weak sheet] in
                sheet?.close()
                self?.load(force: true)
            }
            return
        }
        guard let i = entries.firstIndex(where: { $0.id == e.id }), let r = ThemeService.like(e.id, on: !e.liked, session: session) else { return }
        let was = entries[i]
        entries[i].liked.toggle()
        entries[i].likes = max(0, was.likes + (was.liked ? -1 : 1))
        onChange?()
        ThemeHTTP.send(r) { [weak self] data, status in
            guard let self, let k = self.entries.firstIndex(where: { $0.id == e.id }) else { return }
            if status == 200, let j = data.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) {
                self.entries[k].likes = j["likes"] as? Int ?? self.entries[k].likes
            } else {
                if status == 401 { ThemeAccount.shared.expired() }
                self.entries[k].liked = was.liked
                self.entries[k].likes = was.likes
                self.messages[e.id] = (ThemeService.message(data, status: status), false)
            }
            self.onChange?()
        }
    }

    func apply(_ name: String) {
        Config.shared.themeName = name
        Config.shared.commit()
        onChange?()
    }

    func remove(_ e: ThemeMarketplace.Entry) {
        let dir = Config.shared.themesDir
        for (_, local) in ThemeMarketplace.installNames(e) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(local)) }
        if let name = installed[e.id], Config.shared.themeName == name { apply(ThemeLibrary.defaultName) }
        ThemeLibrary.loadCustomThemes(from: dir)
        noteInstalled()
        onChange?()
    }

    // MARK: Sharing

    /// Share Theme…: a custom theme as a file, a link, or (with the service) published to the marketplace.
    static func share(_ theme: Theme, from window: NSWindow?) {
        let ready: Result<ThemePack.Contents, ThemePack.Problem>
        do { ready = .success(try ThemeImport.prepare(theme, author: ThemeAccount.shared.login ?? "")) } catch {
            ready = .failure(error as? ThemePack.Problem ?? ThemePack.Problem(error.localizedDescription))
        }
        ThemeSheet.show(.share(name: theme.name, ready), in: window)?.showShare(theme)
    }

    /// Without the themes service: proposes a custom theme to the GitHub repository, packed as its folder, as a pull
    /// request with gh if it's signed in; else the folder zipped (in Downloads) and the repository's upload page opened.
    static func proposeOnGitHub(_ theme: Theme, from window: NSWindow?) {
        guard let file = theme.file, let data = try? Data(contentsOf: file) else { return NSSound.beep() }
        let dir = Config.shared.themesDir
        DispatchQueue.global(qos: .userInitiated).async {
            let author = shell("gh api user -q .login 2>/dev/null").out.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let pack = ThemeMarketplace.package(data, author: author) else { return }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("solanum-share-\(UUID().uuidString)").appendingPathComponent(pack.id)
            try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
            try? pack.json.write(to: temp.appendingPathComponent("theme.json"))
            for f in pack.files {
                let from = f.from.hasPrefix("/") ? URL(fileURLWithPath: f.from) : dir.appendingPathComponent(f.from)
                try? FileManager.default.copyItem(at: from, to: temp.appendingPathComponent(f.as))
            }
            var result: (ok: Bool, message: String, url: URL?)
            if !author.isEmpty {
                let r = shell(ThemeMarketplace.shareScript(packed: temp.path, id: pack.id, name: theme.name))
                let link = r.out.split(separator: "\n").last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
                result = r.ok ? (true, "Your pull request is open: when it's merged, “\(theme.name)” is in everyone's marketplace.", URL(string: link))
                    : (false, "gh couldn't open the pull request: " + (r.err.isEmpty ? r.out : r.err).suffix(400), nil)
            } else {
                // No gh: a zip to drag onto GitHub's upload page, which makes the fork and pull request.
                let zip = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/\(pack.id).zip")
                try? FileManager.default.removeItem(at: zip)
                let r = shell("cd \(quote(temp.deletingLastPathComponent().path)) && /usr/bin/zip -qr \(quote(zip.path)) \(quote(pack.id))")
                result = r.ok ? (true, "“\(pack.id).zip” is in your Downloads. Unzip it and drag the folder onto the page that's opening; GitHub makes the pull request.",
                                 URL(string: ThemeMarketplace.uploadURL))
                    : (false, "Couldn't make the zip: " + r.err, nil)
            }
            DispatchQueue.main.async {
                if let url = result.url { NSWorkspace.shared.open(url) }
                guard !Headless.active else { return FileHandle.standardError.write("share: \(result.message)\n".data(using: .utf8)!) }
                ThemeSheet.show(.message(title: result.ok ? "Theme shared" : "Couldn't share the theme", text: result.message, ok: result.ok), in: window)
            }
        }
    }

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// A login shell's PATH (gh is often in Homebrew's folder, which an app from the Dock doesn't have).
    private static func shell(_ script: String) -> (ok: Bool, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { return (false, "", error.localizedDescription) }
        let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus == 0, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }
}

extension MarketplaceCanvas {
    /// The marketplace's themes: a card for each, its colors as a little terminal (its picture behind, if it has one),
    /// with Install, Apply or Applied.
    func renderThemes(x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        let m = ThemeMarket.shared
        var y = y0
        switch m.state {
        case .idle, .loading:
            text("Loading themes…", .systemFont(ofSize: 12.5), th.dimText, x: x, y: y, width: w)
            return y + 30
        case .failed(let why):
            text("Couldn't load the themes. " + why, .systemFont(ofSize: 12.5), th.red, x: x, y: y, width: w - 100)
            button("Try Again", id: "themes.retry", x: x + w, y: y - 4, height: 26, style: .secondary, rightAligned: true) { m.load(force: true) }
            return y + 36
        case .loaded: break
        }
        if m.entries.isEmpty {
            y += paragraph("No themes yet. Be the first: in Settings › Themes, pick a theme of yours and choose Share Theme…",
                           .systemFont(ofSize: 12.5), th.dimText, x: x, y: y, width: w)
            return y + 20
        }
        let cardW: CGFloat = 300, gap: CGFloat = 16
        let cols = max(1, Int((w + gap) / (cardW + gap)))
        let cw = (w - CGFloat(cols - 1) * gap) / CGFloat(cols)
        let cardH: CGFloat = 214
        for (i, e) in m.entries.enumerated() {
            let cx = x + CGFloat(i % cols) * (cw + gap), cy = y + CGFloat(i / cols) * (cardH + gap)
            themeCard(e, NSRect(x: cx, y: cy, width: cw, height: cardH))
        }
        return y + CGFloat((m.entries.count + cols - 1) / cols) * (cardH + gap)
    }

    private func themeCard(_ e: ThemeMarketplace.Entry, _ r: NSRect) {
        let m = ThemeMarket.shared
        fill(r, th.surface.withAlphaComponent(0.5), radius: PageCanvas.radius)
        stroke(r, th.border, radius: PageCanvas.radius)
        // Its preview: the theme's own background (and picture), a prompt and a few colored words.
        let pv = NSRect(x: r.minX + 10, y: r.minY + 10, width: r.width - 20, height: 120)
        if visible(pv) { themePreview(e, pv, image: ThemeMarketplace.previewURL(e).flatMap(URL.init(string:)).flatMap { RemoteImages.shared.image($0) }) }
        // From the service: a heart with its likes (yours filled), beside the name.
        var nameW = r.width - 24
        if e.fromService {
            let likes = "\(e.likes)", lw = PageCanvas.textWidth(likes, .systemFont(ofSize: 11.5, weight: .semibold)) + 30
            let lr = NSRect(x: r.maxX - 12 - lw, y: pv.maxY + 7, width: lw, height: 22)
            let hot = hover == "theme.like." + e.id
            if hot { fill(lr, th.foreground.withAlphaComponent(0.08), radius: PageCanvas.radius) }
            symbol(e.liked ? "heart.fill" : "heart", NSRect(x: lr.minX + 4, y: lr.minY, width: 16, height: 22), e.liked ? th.red : th.dimText, size: 11.5)
            text(likes, .systemFont(ofSize: 11.5, weight: .semibold), e.liked ? th.red : th.dimText, x: lr.minX + 22, y: lr.minY + 3, width: lw - 22)
            hit(lr, "theme.like." + e.id) { [weak self] in m.toggleLike(e, from: self?.window) }
            nameW -= lw + 6
        }
        text(e.name, .systemFont(ofSize: 13.5, weight: .semibold), th.foreground, x: r.minX + 12, y: pv.maxY + 10, width: nameW)
        let installs = e.fromService ? (e.installs == 1 ? "1 install" : "\(e.installs) installs") : ""
        text([e.author.isEmpty ? "" : "by " + e.author, installs, e.image != nil ? "with a picture" : ""].filter { !$0.isEmpty }.joined(separator: " · "),
             .systemFont(ofSize: 11), th.dimText, x: r.minX + 12, y: pv.maxY + 29, width: r.width - 24)
        if !e.description.isEmpty {
            text(e.description, .systemFont(ofSize: 11.5), th.foreground.withAlphaComponent(0.8), x: r.minX + 12, y: pv.maxY + 46, width: r.width - 24)
        }
        let by = r.maxY - 34
        if m.busy.contains(e.id) {
            text("Downloading…", .systemFont(ofSize: 11.5, weight: .medium), th.dimText, x: r.minX + 12, y: by + 6, width: 200)
        } else if let name = m.installed[e.id] {
            if Config.shared.themeName == name {
                pill("Applied", x: r.minX + 12, y: by + 5, height: 20, color: th.green)
            } else {
                button("Apply", id: "theme.apply." + e.id, x: r.minX + 12, y: by, height: 26, style: .primary) { m.apply(name) }
            }
            let rw = button("Remove", id: "theme.remove." + e.id, x: r.maxX - 12, y: by, height: 26, style: .plain, rightAligned: true) { m.remove(e) }
            if e.fromService { reportButton(e, right: r.maxX - 16 - rw, y: by) }
        } else {
            let iw = button("Install & Apply", id: "theme.install." + e.id, x: r.minX + 12, y: by, height: 26, style: .primary) { m.install(e, apply: true) }
            button("Install", id: "theme.get." + e.id, x: r.minX + 20 + iw, y: by, height: 26, style: .secondary) { m.install(e, apply: false) }
            if e.fromService { reportButton(e, right: r.maxX - 12, y: by) }
        }
        if let (msg, ok) = m.messages[e.id], !ok {
            text(msg, .systemFont(ofSize: 11), th.red, x: r.minX + 12, y: by - 16, width: r.width - 24)
        }
    }

    /// A flag that asks what's wrong with it (ThemeSheet), for the reviewers.
    private func reportButton(_ e: ThemeMarketplace.Entry, right: CGFloat, y: CGFloat) {
        button("", id: "theme.report." + e.id, x: right, y: y, height: 26, symbol: "flag", style: .plain, rightAligned: true) { [weak self] in
            ThemeSheet.show(.report(e), in: self?.window)
        }
    }
}

extension PageCanvas {
    /// A theme as a little terminal in its own colors (its picture behind, if it has one): a prompt, a few colored
    /// words and its sixteen colors along the foot. For marketplace cards and ThemeSheet.
    func themePreview(_ e: ThemeMarketplace.Entry, _ pv: NSRect, image: NSImage?) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: pv, xRadius: 6, yRadius: 6).addClip()
        let bg = NSColor(hex: e.background).withAlphaComponent(1), bg2 = NSColor(hex: e.background2 ?? e.background).withAlphaComponent(1)
        NSGradient(starting: bg, ending: bg2)?.draw(in: pv, angle: 90)
        if let img = image {
            let s = img.size, k = max(pv.width / max(1, s.width), pv.height / max(1, s.height))
            img.draw(in: NSRect(x: pv.midX - s.width * k / 2, y: pv.midY - s.height * k / 2, width: s.width * k, height: s.height * k),
                     from: .zero, operation: .sourceOver, fraction: 0.45, respectFlipped: true, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        let fg = NSColor(hex: e.foreground), mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        func c(_ i: Int) -> NSColor { e.ansi.indices.contains(i) ? NSColor(hex: e.ansi[i]) : fg }
        let accent = e.accent.map { NSColor(hex: $0) } ?? c(4)
        var lx = pv.minX + 10
        lx += text("~/projects", mono, c(4), x: lx, y: pv.minY + 10, width: 100) + 6
        text("main", mono, c(2), x: lx, y: pv.minY + 10, width: 60)
        text("$ git status", mono, fg, x: pv.minX + 10, y: pv.minY + 28, width: pv.width - 20)
        text("modified: theme.json", mono, c(1), x: pv.minX + 10, y: pv.minY + 46, width: pv.width - 20)
        text("new file: background.jpg", mono, c(2), x: pv.minX + 10, y: pv.minY + 64, width: pv.width - 20)
        let sw = (pv.width - 20) / 16
        for i in 0..<16 { fill(NSRect(x: pv.minX + 10 + CGFloat(i) * sw, y: pv.maxY - 18, width: sw - 2, height: 8), c(i), radius: 2) }
        fill(NSRect(x: pv.maxX - 26, y: pv.minY + 10, width: 14, height: 14), accent, radius: 7)
    }
}
