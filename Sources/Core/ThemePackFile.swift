import Foundation

// A theme to hand to someone: a theme file ("Name.solanumtheme", a zip of its theme.json and the pictures it names) or,
// for a theme without pictures, a link that carries the theme itself (its JSON deflated, in base64url):
// solanum://theme/<payload>, or https://<the themes service>/t#<payload> for places that only link the web. Both apps
// make and read them here, and the themes service (server/themes) checks uploads by the same rules, so a theme that
// passes here passes there. Foundation only: Windows reads it too.

enum ThemePack {
    static let fileExtension = "solanumtheme"
    /// The file type both apps register (exported by the Mac's Info.plist; a ProgID on Windows).
    static let typeIdentifier = "app.solanum.theme"
    static let linkPrefix = "solanum://theme/"
    /// The format written; a file of a later one says it's from a newer Solanum.
    static let format = 1

    static let maxPictures = 3
    static let maxBytes = 5 * 1024 * 1024
    static let maxJSONBytes = 64 * 1024
    static let maxPictureSide = 8192
    static let maxLinkPayload = 12_000

    struct Problem: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// A theme read from a file or link: its theme.json (pictures named plainly: "background.jpg") and its pictures.
    struct Contents {
        var json: [String: Any]
        var pictures: [String: Data]
        var name: String { json["name"] as? String ?? "Theme" }
        var author: String { json["author"] as? String ?? "" }
    }

    // MARK: The rules

    /// Every key a shared theme may have. Anything else is refused (by the service) or left out (when packing).
    static let keys: Set<String> = ["name", "author", "description", "background", "background2", "foreground", "cursor", "selection",
                                    "accent", "chrome", "ansi", "icon", "background-image", "background-image-blur",
                                    "background-image-tint", "format"]

    static func isColor(_ v: Any?) -> Bool {
        guard let s = v as? String, s.hasPrefix("#") else { return false }
        let h = s.dropFirst()
        return [3, 6, 8].contains(h.count) && h.allSatisfy { $0.isHexDigit }
    }

    private static func plainText(_ v: Any?, max: Int, required: Bool) -> Bool {
        guard let s = v as? String else { return !required && v == nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return (!required || !t.isEmpty) && s.count <= max && !s.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// A picture's name in a theme file: background or icon, .png or .jpg.
    static func isPictureName(_ s: String, _ base: String) -> Bool { s == base + ".png" || s == base + ".jpg" }

    /// What's wrong with a theme's JSON for sharing, or nil when nothing is.
    static func problem(_ j: [String: Any]) -> String? {
        // What the picture's numbers mean is said by the theme file in the themes folder, not a shared one (whose numbers
        // always have today's meaning): tolerated, and never shared (`prepare` leaves it out), so older Solanums read it.
        if let extra = j.keys.filter({ !keys.contains($0) && $0 != ThemeBackdrop.versionKey }).sorted().first { return "It has a setting themes don't have (\(extra.prefix(40)))." }
        if !plainText(j["name"], max: 60, required: true) { return "Its name is missing or longer than 60 letters." }
        if !plainText(j["author"], max: 40, required: false) { return "Its author's name is longer than 40 letters." }
        if !plainText(j["description"], max: 200, required: false) { return "Its description is longer than 200 letters." }
        for key in ["background", "foreground"] where !isColor(j[key]) { return "Its \(key) color is missing or isn't a color (#RRGGBB)." }
        for key in ["background2", "cursor", "selection", "accent", "chrome"] where j[key] != nil && !isColor(j[key]) {
            return "Its \(key) color isn't a color (#RRGGBB)."
        }
        guard let ansi = j["ansi"] as? [Any], ansi.count == 16, ansi.allSatisfy(isColor) else { return "It needs its 16 terminal colors." }
        if let icon = j["icon"] {
            guard let s = icon as? String, s == "flower" || s == "none" || isPictureName(s, "icon") || isPlanet(s) else { return "Its icon isn't one Solanum has." }
        }
        if let image = j["background-image"] {
            guard let s = image as? String, isPictureName(s, "background") else { return "Its background picture isn't named as a theme file names it." }
        }
        for (key, top) in [("background-image-blur", 100.0), ("background-image-tint", 0.95)] where j[key] != nil {
            guard let n = j[key] as? NSNumber, n.doubleValue >= 0, n.doubleValue <= top else { return "Its \(key) is out of range." }
        }
        if let f = j["format"] {
            guard let n = f as? Int, n >= 1 else { return "It isn't a theme file." }
            if n > format { return "It was made by a newer Solanum. Update Solanum to open it." }
        }
        return nil
    }

    private static func isPlanet(_ s: String) -> Bool {
        guard s.hasPrefix("planet:") else { return false }
        let n = s.dropFirst(7)
        return !n.isEmpty && n.count <= 40 && n.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || " -'".contains($0)) }
    }

    /// A picture's kind ("png" or "jpg") and size, from its bytes; nil if it's neither, or of no sane size.
    static func picture(_ d: Data) -> (ext: String, width: Int, height: Int)? {
        let b = [UInt8](d.prefix(256 * 1024))
        func be16(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }
        var found: (String, Int, Int)?
        if b.count >= 24, b[0..<8] == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], b[12..<16] == [0x49, 0x48, 0x44, 0x52] {
            found = ("png", be16(16) << 16 | be16(18), be16(20) << 16 | be16(22))
        } else if b.count >= 4, b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF {
            // The first frame header (SOF0–SOF15, but not DHT, JPG or DAC) gives its size.
            var i = 2
            while i + 9 < b.count, b[i] == 0xFF {
                let marker = b[i + 1]
                if marker == 0xFF { i += 1; continue }
                let len = be16(i + 2)
                if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                    found = ("jpg", be16(i + 7), be16(i + 5))
                    break
                }
                i += 2 + len
            }
        }
        guard let (ext, w, h) = found, w >= 1, h >= 1, w <= maxPictureSide, h <= maxPictureSide else { return nil }
        return (ext, w, h)
    }

    // MARK: Theme files

    /// A theme's JSON made ready to share: the marketplace's packing (pictures named plainly, the author added), keys
    /// themes don't have left out, and its pictures read with `picture` (given the theme's own name for each: a name
    /// in the themes folder, or a full path) and named after what they are.
    static func prepare(_ themeJSON: Data, author: String, picture read: (String) -> Data?) throws -> Contents {
        guard let pack = ThemeMarketplace.package(themeJSON, author: author),
              var j = try? JSONSerialization.jsonObject(with: pack.json) as? [String: Any] else { throw Problem("Its file isn't a theme Solanum can read.") }
        j = j.filter { keys.contains($0.key) }
        j["format"] = nil
        var pictures: [String: Data] = [:], total = 0
        for f in pack.files {
            let key = f.as.hasPrefix("icon.") ? "icon" : "background-image", base = key == "icon" ? "icon" : "background"
            guard let data = read(f.from) else { throw Problem("Its picture \(f.from) is missing.") }
            guard let kind = picture(data) else { throw Problem("Its picture \(f.from) isn't a PNG or JPEG of up to \(maxPictureSide) pixels a side.") }
            total += data.count
            guard total <= maxBytes else { throw Problem("Its pictures come to more than \(maxBytes / 1024 / 1024) MB.") }
            let name = base + "." + kind.ext
            pictures[name] = data
            j[key] = name
        }
        if let p = problem(j) { throw Problem(p) }
        return Contents(json: j, pictures: pictures)
    }

    static func json(_ j: [String: Any], pretty: Bool) -> Data {
        var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { options.insert(.prettyPrinted) }
        return (try? JSONSerialization.data(withJSONObject: j, options: options)) ?? Data()
    }

    /// The theme file's bytes: theme.json first (deflated), then its pictures (stored: they're compressed already).
    static func file(_ c: Contents) -> Data {
        var j = c.json
        j["format"] = format
        var entries = [ZipArchive.Entry(name: "theme.json", data: json(j, pretty: true), compress: true)]
        for name in c.pictures.keys.sorted() { entries.append(ZipArchive.Entry(name: name, data: c.pictures[name]!)) }
        return ZipArchive.write(entries)
    }

    /// The file name to save it as: the theme's name, without what file names can't have.
    static func fileName(_ c: Contents) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let name = c.name.unicodeScalars.map { bad.contains($0) ? "-" : String($0) }.joined().trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return (name.isEmpty ? "Theme" : name) + "." + fileExtension
    }

    /// A theme file read and checked: only theme.json and the pictures it names, each a real PNG or JPEG.
    static func read(_ data: Data) throws -> Contents {
        let entries: [ZipArchive.Entry]
        do { entries = try ZipArchive.read(data, maxEntries: 1 + maxPictures, maxTotal: maxBytes + maxJSONBytes) } catch let p as ZipArchive.Problem { throw Problem(p.message) }
        guard let theme = entries.first(where: { $0.name == "theme.json" }), theme.data.count <= maxJSONBytes,
              let j = try? JSONSerialization.jsonObject(with: theme.data) as? [String: Any] else { throw Problem("It isn't a theme file (it has no theme.json).") }
        if let p = problem(j) { throw Problem(p) }
        let named = [j["background-image"], j["icon"]].compactMap { $0 as? String }.filter { isPictureName($0, "background") || isPictureName($0, "icon") }
        var pictures: [String: Data] = [:], total = 0
        for e in entries where e.name != "theme.json" {
            guard named.contains(e.name) else { throw Problem("It holds a file its theme doesn't use (\(e.name.prefix(60))).") }
            guard let kind = picture(e.data), e.name.hasSuffix("." + kind.ext) else { throw Problem("Its picture \(e.name) isn't the PNG or JPEG it says it is.") }
            total += e.data.count
            guard total <= maxBytes else { throw Problem("Its pictures come to more than \(maxBytes / 1024 / 1024) MB.") }
            pictures[e.name] = e.data
        }
        if let missing = named.first(where: { pictures[$0] == nil }) { throw Problem("Its picture \(missing) is missing from the file.") }
        var json = j
        json["format"] = nil
        return Contents(json: json, pictures: pictures)
    }

    // MARK: Links

    /// A link carrying the theme: solanum://theme/<payload>. A theme with pictures has none (they'd make it far too
    /// long): share its file instead.
    static func link(_ c: Contents) throws -> String {
        guard c.pictures.isEmpty else { throw Problem("It has a picture, which a link can't carry. Share its file instead.") }
        let payload = Deflate.base64url(Deflate.compress([UInt8](json(c.json, pretty: false))))
        guard payload.count <= maxLinkPayload else { throw Problem("It's too big for a link. Share its file instead.") }
        return linkPrefix + payload
    }

    /// The same link for places that only make web links clickable: the themes service's page, which hands it to
    /// Solanum. nil until a service is set up.
    static func webLink(_ appLink: String) -> String? {
        guard appLink.hasPrefix(linkPrefix), let base = ThemeService.baseURL else { return nil }
        return base + "/t#" + appLink.dropFirst(linkPrefix.count)
    }

    /// Whether some text (a pasted link, say) carries a theme link, in either form.
    static func payload(in text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var rest: Substring
        if let r = t.range(of: linkPrefix) { rest = t[r.upperBound...] }
        else if let r = t.range(of: "/t#"), t.hasPrefix("https://") || t.hasPrefix("http://") { rest = t[r.upperBound...] }
        else { return nil }
        rest = rest.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        return rest.isEmpty ? nil : String(rest)
    }

    /// The theme a link carries, checked as a file's is.
    static func read(link text: String) throws -> Contents {
        guard let payload = payload(in: text) else { throw Problem("That isn't a Solanum theme link.") }
        guard payload.count <= maxLinkPayload, let packed = Deflate.fromBase64url(payload),
              let raw = Deflate.inflate(packed, limit: maxJSONBytes),
              let j = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any] else {
            throw Problem("The link is cut short or damaged. Ask for it again, or for the theme's file.")
        }
        if let p = problem(j) { throw Problem(p) }
        if j["background-image"] != nil || (j["icon"] as? String).map({ isPictureName($0, "icon") }) == true {
            throw Problem("The link names a picture it can't carry. Ask for the theme's file instead.")
        }
        var json = j
        json["format"] = nil
        return Contents(json: json, pictures: [:])
    }

    // MARK: Installing

    /// The files installing it writes to the themes folder, the theme file last (so it never shows without its
    /// pictures): its pictures as "<base>-background.jpg" and so on, and its JSON as "<base>.json", noting the
    /// marketplace theme it is, if it is one (as ThemeMarketplace.installNames names them).
    static func installFiles(_ c: Contents, base: String, marketplace: String? = nil) -> [(name: String, data: Data)] {
        var j = c.json
        var out: [(String, Data)] = []
        for key in ["background-image", "icon"] {
            guard let v = j[key] as? String, let data = c.pictures[v] else { continue }
            j[key] = base + "-" + v
            out.append((base + "-" + v, data))
        }
        j["marketplace"] = marketplace
        // Its picture's numbers have today's meaning: noted, so Windows doesn't take them for its old ones.
        j = ThemeBackdrop.marked(j)
        out.append((base + ".json", json(j, pretty: true)))
        return out
    }

    /// For drawing its preview before it's installed, as a marketplace card draws one.
    static func previewEntry(_ c: Contents) -> ThemeMarketplace.Entry {
        let j = c.json, bg = j["background"] as? String ?? "#000000"
        let ansi = j["ansi"] as? [String] ?? []
        return ThemeMarketplace.Entry(id: ThemeMarketplace.slug(c.name), name: c.name, author: c.author, description: j["description"] as? String ?? "",
                                      dark: (HexColor(bg)?.luminance ?? 0) < 0.5, background: bg, background2: j["background2"] as? String,
                                      foreground: j["foreground"] as? String ?? "#FFFFFF", accent: j["accent"] as? String, ansi: ansi,
                                      image: j["background-image"] as? String, files: [])
    }
}
