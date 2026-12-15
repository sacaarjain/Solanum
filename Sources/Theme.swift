import AppKit

extension NSColor {
    convenience init(hex: String, alpha: CGFloat = 1) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        if s.count == 3 {
            let r = (v >> 8) & 0xF, g = (v >> 4) & 0xF, b = v & 0xF
            self.init(srgbRed: CGFloat(r * 17) / 255, green: CGFloat(g * 17) / 255, blue: CGFloat(b * 17) / 255, alpha: alpha)
        } else if s.count == 8 {
            // #RRGGBBAA
            self.init(srgbRed: CGFloat((v >> 24) & 0xFF) / 255, green: CGFloat((v >> 16) & 0xFF) / 255,
                      blue: CGFloat((v >> 8) & 0xFF) / 255, alpha: CGFloat(v & 0xFF) / 255)
        } else {
            self.init(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                      blue: CGFloat(v & 0xFF) / 255, alpha: alpha)
        }
    }

    var srgb: NSColor { usingColorSpace(.sRGB) ?? self }

    /// "#RRGGBB", or "#RRGGBBAA" when not fully opaque.
    var hexString: String {
        let (r, g, b) = rgbBytes
        let a = UInt8(max(0, min(255, (srgb.alphaComponent * 255).rounded())))
        return a == 255 ? String(format: "#%02X%02X%02X", r, g, b) : String(format: "#%02X%02X%02X%02X", r, g, b, a)
    }

    var luminance: CGFloat {
        let c = srgb
        return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
    }

    var rgbBytes: (UInt8, UInt8, UInt8) {
        let c = srgb
        return (UInt8(max(0, min(255, c.redComponent * 255))), UInt8(max(0, min(255, c.greenComponent * 255))),
                UInt8(max(0, min(255, c.blueComponent * 255))))
    }

    func mix(_ other: NSColor, _ t: CGFloat) -> NSColor {
        srgb.blended(withFraction: t, of: other.srgb) ?? self
    }
}

struct Theme {
    var name: String
    var background: NSColor
    /// Optional second color for a vertical background gradient (top → bottom).
    var background2: NSColor?
    var foreground: NSColor
    var cursor: NSColor
    var selection: NSColor
    var accent: NSColor
    /// Optional hue for the chrome wash (tab bar, status bar, sidebars); Solanum purple when nil.
    var chrome: NSColor?
    var ansi: [NSColor]
    /// The JSON file a custom theme was loaded from; nil for built-in themes.
    var file: URL?
    /// A picture behind everything (see `Backdrop`), as Windows has it.
    var image: ThemeImage?
    /// What shows beside its name and on its card (see `ThemeIcon`): "planet:<name>", "flower", "none" or a picture's
    /// file in the themes folder; nil for the planet it's named after.
    var icon: String?

    var isCustom: Bool { file != nil }

    /// The theme in the JSON format read from ~/.config/solanum/themes/.
    var json: [String: Any] {
        var j: [String: Any] = ["name": name, "background": background.hexString, "foreground": foreground.hexString,
                                "cursor": cursor.hexString, "selection": selection.hexString, "accent": accent.hexString,
                                "ansi": ansi.map(\.hexString)]
        if let b2 = background2 { j["background2"] = b2.hexString }
        if let c = chrome { j["chrome"] = c.hexString }
        if let icon { j["icon"] = icon }
        // As Windows writes it, so a theme moves between them whole.
        if let image {
            j["background-image"] = image.file
            j["background-image-blur"] = (image.blur * 10).rounded() / 10
            j["background-image-tint"] = (image.tint * 100).rounded() / 100
            // Its numbers have the Mac's meaning, which Windows draws to (ThemeBackdrop).
            j[ThemeBackdrop.versionKey] = ThemeBackdrop.version
        }
        return j
    }

    var isDark: Bool { background.luminance < 0.5 }
    var red: NSColor { ansi[1] }
    var green: NSColor { ansi[2] }
    var yellow: NSColor { ansi[3] }

    /// Slightly raised surface used for tabs, palette rows, etc.
    var surface: NSColor { background.mix(isDark ? .white : .black, isDark ? 0.08 : 0.05) }
    var border: NSColor { foreground.withAlphaComponent(isDark ? 0.10 : 0.14) }
    var dimText: NSColor { foreground.withAlphaComponent(0.55) }
    /// Chrome (tab bar, status bar, sidebars) gets a faint wash of the theme's chrome color, or Solanum purple.
    var tabBarTint: NSColor {
        if let c = chrome { return c.withAlphaComponent(isDark ? 0.42 : 0.09) }
        return isDark ? NSColor(srgbRed: 0.09, green: 0.03, blue: 0.17, alpha: 0.32) : SolanumArt.purpleOnLight.withAlphaComponent(0.07)
    }

    init(name: String, bg: String, bg2: String? = nil, fg: String, cursor: String? = nil, selection: String? = nil,
         accent: String, chrome: String? = nil, ansi: [String]) {
        self.name = name
        // Only the selection may be see-through: the window's transparency is the Background opacity setting, which
        // replaces the background's alpha, so an alpha anywhere else (#RRGGBBAA in a theme file) would only show up
        // in the odd spot that uses the color as it is.
        func solid(_ hex: String) -> NSColor { NSColor(hex: hex).withAlphaComponent(1) }
        background = solid(bg)
        background2 = bg2.map(solid)
        foreground = solid(fg)
        self.accent = solid(accent)
        self.chrome = chrome.map(solid)
        self.cursor = solid(cursor ?? accent)
        self.selection = selection.map { NSColor(hex: $0) } ?? solid(accent).withAlphaComponent(0.30)
        self.ansi = ansi.map(solid)
        while self.ansi.count < 16 { self.ansi.append(foreground) }
    }

    init(spec: ThemeSpec) {
        self.init(name: spec.name, bg: spec.background, bg2: spec.background2, fg: spec.foreground, cursor: spec.cursor,
                  selection: spec.selection, accent: spec.accent, chrome: spec.chrome, ansi: spec.ansi)
        image = spec.image
    }

    /// Color for an xterm 256-palette index.
    func paletteColor(_ i: Int) -> NSColor {
        if i < 16 { return ansi[i] }
        if i < 232 {
            let n = i - 16
            let levels: [CGFloat] = [0, 95, 135, 175, 215, 255]
            return NSColor(srgbRed: levels[n / 36] / 255, green: levels[(n / 6) % 6] / 255, blue: levels[n % 6] / 255, alpha: 1)
        }
        let g = CGFloat(8 + (i - 232) * 10) / 255
        return NSColor(srgbRed: g, green: g, blue: g, alpha: 1)
    }
}

enum ThemeLibrary {
    /// The planets of Outer Wilds, each colored like the planet itself (and its status-bar icon, see PlanetArt).
    static let outerWilds: [Theme] = ThemeSpecs.outerWilds.map(Theme.init(spec:))

    /// Solanum's own look, and the default: near-black with the signature purple (the first Dark Bramble). Its
    /// status-bar mark is the Solanum flower in outline (see `StatusBarView`).
    static let solanumDefault = Theme(spec: ThemeSpecs.solanumDefault)

    /// VS Code's built-in themes, with its default terminal colors. Listed after Solanum's own.
    static let vsCode: [Theme] = ThemeSpecs.vsCode.map(Theme.init(spec:))

    static var builtIn: [Theme] { [solanumDefault] + outerWilds + vsCode }

    static func isVSCode(_ t: Theme) -> Bool { !t.isCustom && vsCode.contains { $0.name == t.name } }

    static let defaultName = ThemeSpecs.defaultName

    /// Themes loaded from ~/.config/solanum/themes/*.json
    static private(set) var custom: [Theme] = [] { didSet { looked = nil } }

    /// Solanum's themes and the user's own first, VS Code's below.
    static var all: [Theme] { [solanumDefault] + outerWilds + custom + vsCode }

    /// The last theme looked up, by name: Config.theme is asked thousands of times a frame (every color drawn), and
    /// each lookup went through every theme there is.
    private static var looked: (name: String, theme: Theme)?

    static func theme(named name: String) -> Theme {
        if let l = looked, l.name == name { return l.theme }
        let t = lookUp(name)
        looked = (name, t)
        return t
    }

    private static func lookUp(_ name: String) -> Theme {
        let t = all.first { $0.name.caseInsensitiveCompare(name) == .orderedSame } ?? builtIn.first { $0.name == defaultName } ?? builtIn[0]
        // A custom theme being edited shows its unsaved colors everywhere (under its saved name, until saved).
        if let d = draft, d.file != nil, d.file == t.file {
            var shown = d
            shown.name = t.name
            return shown
        }
        return t
    }

    /// Settings' theme editor's unsaved changes to a custom theme (see `ThemeEditor.Model`); nil when there are none.
    static var draft: Theme? { didSet { looked = nil } }

    static func loadCustomThemes(from dir: URL) {
        custom = []
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for f in files where f.pathExtension == "json" {
            guard let data = try? Data(contentsOf: f),
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let bg = j["background"] as? String, let fg = j["foreground"] as? String,
                  let ansi = j["ansi"] as? [String] else { continue }
            // A picture's numbers here have always had the Mac's meaning: said so in the file, once, so that moved to
            // Windows it isn't taken for one Windows saved before they meant the same there (ThemeBackdrop).
            let marked = ThemeBackdrop.marked(j)
            if marked.count != j.count, let out = try? JSONSerialization.data(withJSONObject: marked, options: [.prettyPrinted, .sortedKeys]) {
                try? out.write(to: f, options: .atomic)
            }
            let name = (j["name"] as? String) ?? f.deletingPathExtension().lastPathComponent
            var t = Theme(name: name, bg: bg, bg2: j["background2"] as? String, fg: fg,
                          cursor: j["cursor"] as? String, selection: j["selection"] as? String,
                          accent: (j["accent"] as? String) ?? (ansi.count > 4 ? ansi[4] : fg), chrome: j["chrome"] as? String, ansi: ansi)
            t.file = f
            if let file = j["background-image"] as? String, !file.isEmpty {
                var image = ThemeImage(file: file)
                if let blur = (j["background-image-blur"] as? NSNumber)?.doubleValue { image.blur = min(max(blur, 0), 100) }
                if let tint = (j["background-image-tint"] as? NSNumber)?.doubleValue { image.tint = min(max(tint, 0), 0.95) }
                t.image = image
            }
            if let icon = j["icon"] as? String, !icon.isEmpty { t.icon = icon }
            custom.append(t)
        }
        custom.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Where a theme's picture is: a name in the themes folder, or a full path.
    static func imageURL(_ image: ThemeImage) -> URL? {
        image.file.hasPrefix("/") ? URL(fileURLWithPath: image.file) : Config.shared.themesDir.appendingPathComponent(image.file)
    }

    // MARK: Editing custom themes (Settings › Appearance)

    private static var dir: URL { Config.shared.themesDir }

    /// `base`, or "base 2", "base 3"… so no two themes share a name (case-insensitively). `except` is the theme being renamed.
    static func uniqueName(_ base: String, except: URL? = nil) -> String {
        let taken = Set(all.filter { $0.file == nil || $0.file != except }.map { $0.name.lowercased() })
        let trimmed = base.trimmingCharacters(in: .whitespaces).isEmpty ? "My Theme" : base.trimmingCharacters(in: .whitespaces)
        if !taken.contains(trimmed.lowercased()) { return trimmed }
        var n = 2
        while taken.contains("\(trimmed) \(n)".lowercased()) { n += 1 }
        return "\(trimmed) \(n)"
    }

    /// Writes `theme` to its file (a new one, named after the theme, if it has none) and reloads the custom list.
    @discardableResult
    static func save(_ theme: Theme) -> Theme {
        var t = theme
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if t.file == nil {
            let slug = t.name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }.reduce(into: "") { $0.append($1) }
            var url = dir.appendingPathComponent((slug.isEmpty ? "theme" : slug) + ".json")
            var n = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = dir.appendingPathComponent("\(slug)-\(n).json")
                n += 1
            }
            t.file = url
        }
        if let data = try? JSONSerialization.data(withJSONObject: t.json, options: [.prettyPrinted, .sortedKeys]), let url = t.file {
            try? data.write(to: url, options: .atomic)
        }
        loadCustomThemes(from: dir)
        return t
    }

    /// A new custom theme copied from `base`.
    static func duplicate(_ base: Theme) -> Theme {
        var t = base
        t.file = nil
        t.name = uniqueName(base.isCustom ? base.name : "My \(base.name)")
        // Solanum Default's flower comes from being the built-in one: a copy keeps it by asking for it.
        if t.icon == nil, ThemeIcon.of(base) == .flower { t.icon = "flower" }
        return save(t)
    }

    static func delete(_ theme: Theme) {
        guard let url = theme.file else { return }
        try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        loadCustomThemes(from: dir)
    }
}
