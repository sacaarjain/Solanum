import Foundation

// What both apps share about the icons at the foot of the edge strip (and in the status bar beside its Extensions
// button): the extensions pinned there, and Web Pages' sites saved as extension shortcuts, each with its favicon kept in
// the extension's config folder. One file layout, one rule for what's pinned and one order, so a config folder synced
// between a Mac and a PC reads the same on both. Foundation only.

/// Which installed extensions show their icons on the edge strip ("pinned" in extensions.json).
enum ExtensionPins {
    /// From what extensions.json says: with no "pinned" list (written before pinning was a choice) every installed one
    /// is, so nothing leaves the strip; otherwise those on the list that are still installed, in the installed order.
    static func pinned(installed: [String], stored: [String]?) -> [String] {
        guard let stored else { return installed }
        return installed.filter(stored.contains)
    }

    /// The list after pinning `id` (kept in the installed order) or unpinning it.
    static func setting(_ id: String, _ on: Bool, pinned: [String], installed: [String]) -> [String] {
        on ? installed.filter { $0 == id || pinned.contains($0) } : pinned.filter { $0 != id }
    }
}

/// Web Pages' sites saved as extension shortcuts, and their favicons' files.
enum SiteShortcuts {
    /// The pinned sites, in the user's order (the sites' own): the first nearest the Extensions button.
    static func pinned(_ sites: [WebSite]) -> [WebSite] { sites.filter(\.pinned) }

    /// `<config folder>/extensions/web-pages/icons`: `<data id>.icon` holds a site's favicon as the site served it, and
    /// `<data id>.none` says it has none (so it isn't asked again). `<data id>` is `dataIdentifier`'s UUID.
    static func iconsDir(in config: URL) -> URL { WebSites.file(in: config).deletingLastPathComponent().appendingPathComponent("icons") }
    static func iconFile(_ id: String, in config: URL) -> URL { iconsDir(in: config).appendingPathComponent(dataIdentifier(id).uuidString + ".icon") }
    static func noneFile(_ id: String, in config: URL) -> URL { iconsDir(in: config).appendingPathComponent(dataIdentifier(id).uuidString + ".none") }

    /// The site's id when it's a UUID (as Solanum makes them), else one made from it.
    static func dataIdentifier(_ siteId: String) -> UUID {
        if let u = UUID(uuidString: siteId) { return u }
        let h = SHA256Hash.hash(Array(siteId.utf8))
        return UUID(uuid: (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8], h[9], h[10], h[11], h[12], h[13], h[14], h[15]))
    }

    /// Whether it's been looked for: found, or found to be missing.
    static func fetched(_ id: String, in config: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: iconFile(id, in: config).path) || fm.fileExists(atPath: noneFile(id, in: config).path)
    }

    /// Keeps what was found (the favicon's bytes), or that there's none.
    static func save(_ found: Data?, for id: String, in config: URL) {
        try? FileManager.default.createDirectory(at: iconsDir(in: config), withIntermediateDirectories: true)
        if let found { try? found.write(to: iconFile(id, in: config), options: .atomic) } else { try? Data().write(to: noneFile(id, in: config)) }
    }

    /// A removed site's icon goes with it.
    static func forget(_ id: String, in config: URL) {
        try? FileManager.default.removeItem(at: iconFile(id, in: config))
        try? FileManager.default.removeItem(at: noneFile(id, in: config))
    }

    /// The script each app runs in a pinned site's loaded page (as an async function's body) to find its favicon: its
    /// `<link rel=icon>`s (an apple-touch-icon last), then /favicon.ico, each fetched by the page itself so it comes over
    /// the connection the page trusts; up to four, each base64, at most 1 MiB. The app keeps the first it can draw.
    static let fetchScript = """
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

    /// What kind of picture the bytes are, by their first bytes: "png", "ico", "gif", "jpeg", "bmp", "webp" or "svg";
    /// nil for anything else (an HTML error page served as the favicon, say).
    static func pictureKind(_ d: Data) -> String? {
        let b = [UInt8](d.prefix(512))
        func starts(_ p: [UInt8], at i: Int = 0) -> Bool { b.count >= i + p.count && Array(b[i..<i + p.count]) == p }
        if starts([0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if starts([0, 0, 1, 0]) || starts([0, 0, 2, 0]) { return "ico" }
        if starts(Array("GIF8".utf8)) { return "gif" }
        if starts([0xFF, 0xD8, 0xFF]) { return "jpeg" }
        if starts(Array("BM".utf8)) { return "bmp" }
        if starts(Array("RIFF".utf8)), starts(Array("WEBP".utf8), at: 8) { return "webp" }
        let text = String(decoding: b, as: UTF8.self).lowercased()
        if text.contains("<svg") { return "svg" }
        return nil
    }
}
