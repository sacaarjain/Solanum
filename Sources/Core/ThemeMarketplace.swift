import Foundation

// The themes marketplace, before the themes service (ThemeService) is set up: themes people share, in a GitHub repository (sacaarjain/solanum-themes), one folder each
// holding its theme.json (Solanum's theme format) and the pictures it names, listed in an index.json the repository
// rebuilds as themes are merged. Both apps read the same files, so a theme looks the same on the Mac and on Windows.
// Installing one copies its files into the themes folder (pictures renamed after it, so two themes' "background.jpg"
// don't meet); sharing one packs it as such a folder for a pull request. Foundation only: Windows reads it too.

enum ThemeMarketplace {
    static let repository = "sacaarjain/solanum-themes"
    /// Where its files are read from (SOLANUM_THEMES_BASE points tests at a copy, a file:// folder).
    static var rawBase: String {
        ProcessInfo.processInfo.environment["SOLANUM_THEMES_BASE"] ?? "https://raw.githubusercontent.com/\(repository)/main/"
    }
    static var indexURL: String { rawBase + "index.json" }
    static var pageURL: String { "https://github.com/\(repository)" }
    /// Where a zip can be dropped to propose a theme without `gh` (GitHub makes the fork and pull request).
    static var uploadURL: String { pageURL + "/upload/main" }

    struct Entry: Equatable {
        /// Its folder in the repository.
        let id: String
        let name: String
        let author: String
        let description: String
        let dark: Bool
        let background: String
        let background2: String?
        let foreground: String
        let accent: String?
        let ansi: [String]
        /// Its background picture's file, if it has one (for a preview).
        let image: String?
        /// Every file in its folder, as paths in the repository ("hyper-light/theme.json").
        let files: [String]
        /// From the themes service (ThemeService), which counts these; the repository doesn't.
        var fromService = false
        var likes = 0
        var installs = 0
        /// Whether you liked it (signed in).
        var liked = false
    }

    static func parseIndex(_ data: Data) -> [Entry] {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let list = j["themes"] as? [[String: Any]] else { return [] }
        return list.compactMap { t in
            guard let id = t["id"] as? String, let name = t["name"] as? String, let bg = t["background"] as? String,
                  let fg = t["foreground"] as? String, let files = t["files"] as? [String], files.contains(id + "/theme.json") else { return nil }
            return Entry(id: id, name: name, author: t["author"] as? String ?? "", description: t["description"] as? String ?? "",
                         dark: t["dark"] as? Bool ?? true, background: bg, background2: t["background2"] as? String, foreground: fg,
                         accent: t["accent"] as? String, ansi: t["ansi"] as? [String] ?? [], image: t["image"] as? String, files: files)
        }
    }

    /// "#RRGGBB" (or with alpha) as 0xRRGGBB, for drawing a theme's colors before it's installed.
    /// Where its preview picture is read from: the service's copy, or its file in the repository.
    static func previewURL(_ e: Entry) -> String? {
        guard let file = e.image else { return nil }
        if e.fromService { return ThemeService.preview(e.id) }
        return rawBase + e.id + "/" + (file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file)
    }

    static func rgb(_ hex: String) -> UInt32? {
        let h = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard h.count >= 6, let v = UInt32(h.prefix(6), radix: 16) else { return nil }
        return v
    }

    // MARK: Installing

    /// What installing `entry` writes to the themes folder: for each file in the repository, its name there. The
    /// theme.json becomes "<id>.json"; a picture "<id>-<its name>".
    static func installNames(_ entry: Entry) -> [(remote: String, local: String)] {
        entry.files.compactMap { path in
            guard path.hasPrefix(entry.id + "/") else { return nil }
            let name = String(path.dropFirst(entry.id.count + 1))
            guard !name.isEmpty, !name.contains("/"), !name.hasPrefix(".") else { return nil }
            return (path, name == "theme.json" ? entry.id + ".json" : entry.id + "-" + name)
        }
    }

    /// The theme.json as installed: its pictures named as `installNames` put them, and where it came from noted (so
    /// the marketplace knows it's installed, and from what).
    static func installedJSON(_ data: Data, entry: Entry) -> Data? {
        guard var j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let renames = Dictionary(installNames(entry).map { (String($0.remote.dropFirst(entry.id.count + 1)), $0.local) }, uniquingKeysWith: { a, _ in a })
        for key in ["background-image", "icon"] {
            if let v = j[key] as? String, let local = renames[v] { j[key] = local }
        }
        j["marketplace"] = entry.id
        // Its picture's numbers have today's meaning: noted, so Windows doesn't take them for its old ones.
        j = ThemeBackdrop.marked(j)
        return try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys])
    }

    /// The marketplace theme a theme file came from, if it did.
    static func marketplaceID(_ themeJSON: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: themeJSON) as? [String: Any])?["marketplace"] as? String
    }

    // MARK: Sharing

    /// A folder name for a theme: its name in lowercase, words joined by dashes.
    static func slug(_ name: String) -> String {
        var out = ""
        for ch in name.lowercased() {
            if ch.isLetter || ch.isNumber { out.append(ch) } else if !out.isEmpty, out.last != "-" { out.append("-") }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "theme" : out
    }

    /// A theme packed for the repository: its theme.json (pictures named plainly, the marketplace's own note left
    /// out, the author added) and, for each picture, the file in the themes folder to copy and its name in the folder.
    static func package(_ themeJSON: Data, author: String) -> (id: String, json: Data, files: [(from: String, as: String)])? {
        guard var j = try? JSONSerialization.jsonObject(with: themeJSON) as? [String: Any], let name = j["name"] as? String else { return nil }
        let id = slug(name)
        j["marketplace"] = nil
        // Shared, its picture's numbers always have today's meaning; older Solanums don't know the key that says so.
        j[ThemeBackdrop.versionKey] = nil
        if (j["author"] as? String ?? "").isEmpty, !author.isEmpty { j["author"] = author }
        var files: [(String, String)] = []
        for (key, base) in [("background-image", "background"), ("icon", "icon")] {
            guard let v = j[key] as? String, !v.isEmpty, !v.hasPrefix("planet:"), v != "flower", v != "none" else { continue }
            let ext = v.split(separator: ".").last.map(String.init)?.lowercased() ?? "png"
            let plain = base + "." + ext
            files.append((v, plain))
            j[key] = plain
        }
        guard let data = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) else { return nil }
        return (id, data, files)
    }

    /// The shell script that proposes a packed theme (in `packed`, a folder named after it) as a pull request with
    /// GitHub's gh: the repository forked (or, for its owner, used as it is), a branch with the folder added, pushed,
    /// and the pull request opened. Prints the pull request's address last.
    static func shareScript(packed: String, id: String, name: String) -> String {
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let branch = "theme-" + id
        return """
        set -e
        me=$(gh api user -q .login)
        work=$(mktemp -d)
        cd "$work"
        if [ "$me" = "\(repository.split(separator: "/")[0])" ]; then
          gh repo clone \(repository) themes -- --depth 1 -q
          head="\(branch)"
        else
          gh repo fork \(repository) --clone=false >/dev/null 2>&1 || true
          gh repo clone "$me/\(repository.split(separator: "/")[1])" themes -- --depth 1 -q
          head="$me:\(branch)"
        fi
        cd themes
        git checkout -q -b \(q(branch))
        rm -rf \(q(id)) && cp -R \(q(packed)) \(q(id))
        git add \(q(id))
        git -c user.name="$me" -c user.email="$me@users.noreply.github.com" commit -q -m \(q("Add the theme " + name))
        git push -q -f origin \(q(branch))
        gh pr create --repo \(repository) --head "$head" --title \(q("Theme: " + name)) --body \(q("Shared from Solanum's Settings › Themes."))
        """
    }
}
