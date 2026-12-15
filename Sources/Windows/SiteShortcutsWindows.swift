import CCanvas
import Foundation

/// Web Pages' sites saved as extension shortcuts, as the Mac's WebShortcuts (WebPages.swift there): each has an icon of
/// its own with the pinned extensions' (the edge strip's, or the status bar's), its favicon, fetched once through its
/// page and kept in the extension's config folder in Core's layout (SiteShortcuts), or with none, its name's first
/// letter on a square in the theme's accent.
enum WebShortcuts {
    private static var config: URL { WindowsExtensions.configFolder }
    nonisolated(unsafe) private static var fetching: Set<String> = []
    /// Bumped each time a site's icon file changes, so every canvas reads it afresh.
    nonisolated(unsafe) private static var generation: [String: Int] = [:]

    /// The pinned sites, in the user's order.
    static var pinned: [WebSite] { SiteShortcuts.pinned(WebPagesStore.sites) }

    /// Saves a site as a shortcut, or takes it away.
    static func setPinned(_ id: String, _ pinned: Bool) {
        guard let site = WebPagesStore.site(id), site.pinned != pinned, !WebPagesStore.isAgentSite(id) else { return }
        WebPagesStore.update { sites in
            if let i = sites.firstIndex(where: { $0.id == id }) { sites[i].pinned = pinned }
        }
    }

    /// A removed site's icon goes with it.
    static func forget(_ id: String) {
        SiteShortcuts.forget(id, in: config)
        generation[id, default: 0] += 1
    }

    /// The site's favicon as an image of this canvas (read once per canvas), or nil when it has none, or none yet, or
    /// it's a kind Windows can't draw (an SVG).
    static func image(for id: String, on canvas: Canvas) -> Int32? {
        let key = "favicon|\(id)|\(generation[id] ?? 0)"
        if let known = canvas.iconCache[key] { return known >= 0 ? known : nil }
        var made: Int32 = -1
        if let data = try? Data(contentsOf: SiteShortcuts.iconFile(id, in: config)), let kind = SiteShortcuts.pictureKind(data), kind != "svg" {
            made = data.withUnsafeBytes { sol_canvas_load_image(canvas.raw, $0.bindMemory(to: UInt8.self).baseAddress, Int32($0.count)) }
        }
        canvas.iconCache[key] = made
        return made >= 0 ? made : nil
    }

    /// A site's shortcut icon in `r` (in pixels): its favicon, else its first letter on the accent, as the Mac draws it.
    static func draw(_ site: WebSite, on canvas: Canvas, in r: UIRect) {
        if let img = image(for: site.id, on: canvas) {
            sol_canvas_draw_image(canvas.raw, img, r.x, r.y, r.width, r.height, 1)
            return
        }
        letter(site.name, on: canvas, in: r)
    }

    /// A name's first letter, bold, on a rounded square in the theme's accent (dark on a light accent).
    static func letter(_ name: String, on canvas: Canvas, in r: UIRect) {
        let accent = TerminalPalette.accent, c = canvas.raw
        sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, r.width * 0.24, accent, 1)
        let lum = (0.299 * Float((accent >> 16) & 0xFF) + 0.587 * Float((accent >> 8) & 0xFF) + 0.114 * Float(accent & 0xFF)) / 255
        let letter = name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?"
        let u = Array(letter.utf16), px = r.height * 0.68
        let w = sol_canvas_measure_label(c, u, Int32(u.count), px, 1)
        sol_canvas_draw_label(c, (r.x + (r.width - w) / 2).rounded(), r.y, w + 2, r.height, u, Int32(u.count), px, 1,
                              lum > 0.62 ? 0x000000 : 0xFFFFFF, lum > 0.62 ? 0.8 : 1)
    }

    /// Looks for the site's favicon in its loaded page (Core's SiteShortcuts.fetchScript, run by the page itself through
    /// the DevTools protocol so it comes over the connection the page trusts), and keeps the first one Windows can
    /// draw (else an SVG, which the Mac can). Once per site: after that the file (or its absence) stands.
    static func fetchIfNeeded(_ site: WebSite, from web: WebPagesView) {
        guard site.pinned, !WebPagesStore.isAgentSite(site.id), !SiteShortcuts.fetched(site.id, in: config), !fetching.contains(site.id),
              web.isReady, !web.isLoading, web.url.hasPrefix("http") else { return }
        fetching.insert(site.id)
        let expression = "(async () => {\n" + SiteShortcuts.fetchScript + "\n})()"
        web.devtools("Runtime.evaluate", ["expression": expression, "awaitPromise": true, "returnByValue": true]) { result in
            fetching.remove(site.id)
            // A script that failed (the page went away meanwhile) is tried again next time the page loads.
            guard case .success(let answer) = result, answer["exceptionDetails"] == nil,
                  let value = (answer["result"] as? [String: Any])?["value"] as? [Any] else { return }
            let found = value.compactMap { ($0 as? String).flatMap { Data(base64Encoded: $0) } }
            let kinds = found.map(SiteShortcuts.pictureKind)
            let pick = kinds.firstIndex { $0 != nil && $0 != "svg" } ?? kinds.firstIndex { $0 == "svg" }
            SiteShortcuts.save(pick.map { found[$0] }, for: site.id, in: config)
            generation[site.id, default: 0] += 1
            TerminalWindow.allWindows.forEach { $0.agentsChanged() }
        }
    }
}

/// Web Pages' own icon, as the Mac draws it (WebPagesExtension.drawIcon): a white globe on a blue rounded tile.
enum WebPagesIcon {
    static func draw(on canvas: Canvas, in r: UIRect) {
        let c = canvas.raw
        let colors: [UInt32] = [0x408FF5, 0x1A54C7], alphas: [Float] = [1, 1], stops: [Float] = [0, 1]
        sol_canvas_fill_linear(c, r.x, r.y, r.width, r.height, r.width * 0.22, r.x, r.y, r.x, r.maxY, colors, alphas, stops, 2)
        let s = r.width * 0.64, cx = r.x + r.width / 2, cy = r.y + r.height / 2
        let lw = max(0.8, r.width * 0.055), white: UInt32 = 0xFFFFFF, a: Float = 0.95
        func ellipse(_ rx: Float, _ ry: Float) {
            var xy: [Float] = []
            for k in 0..<48 {
                let t = Float(k) / 48 * 2 * .pi
                xy += [cx + rx * cos(t), cy + ry * sin(t)]
            }
            xy.withUnsafeBufferPointer { sol_canvas_stroke_polyline(c, $0.baseAddress, 48, 1, white, a, lw) }
        }
        ellipse(s / 2, s / 2)
        ellipse(s / 2 - s * 0.27, s / 2)
        sol_canvas_line(c, cx - s / 2, cy, cx + s / 2, cy, white, a, lw)
        sol_canvas_line(c, cx, cy - s / 2, cx, cy + s / 2, white, a, lw)
        for f: Float in [0.22, 0.78] {
            let y = cy - s / 2 + s * f, half = s * 0.42
            sol_canvas_line(c, cx - half, y, cx + half, y, white, a, lw)
        }
    }
}
