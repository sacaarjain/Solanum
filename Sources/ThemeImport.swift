import AppKit
import UniformTypeIdentifiers

// Taking a shared theme in: a theme file (Name.solanumtheme) double-clicked, dropped on Solanum or chosen with File ›
// Import Theme…, or a theme link (solanum://theme/…, or the themes service's https form) clicked or pasted with
// Install Theme from Link…. Each is read and checked (Core/ThemePackFile.swift), then shown in its own colors with
// "Install?" (ThemeSheet); installing writes it into the themes folder.

enum ThemeImport {
    static func isThemeFile(_ url: URL) -> Bool { url.isFileURL && url.pathExtension.lowercased() == ThemePack.fileExtension }
    static func isThemeLink(_ url: URL) -> Bool { url.scheme?.lowercased() == "solanum" && ThemePack.payload(in: url.absoluteString) != nil }

    static func open(file url: URL, in window: NSWindow? = nil) {
        let contents: ThemePack.Contents
        do {
            let data = try Data(contentsOf: url)
            contents = try ThemePack.read(data)
        } catch {
            return problem("Couldn't open \u{201C}\(url.lastPathComponent)\u{201D}", (error as? ThemePack.Problem)?.message ?? error.localizedDescription, in: window)
        }
        ThemeSheet.show(.install(contents, from: "from a theme file"), in: window)
    }

    static func open(link: String, in window: NSWindow? = nil) {
        do {
            ThemeSheet.show(.install(try ThemePack.read(link: link), from: "from a link"), in: window)
        } catch {
            problem("Couldn't read the theme link", (error as? ThemePack.Problem)?.message ?? error.localizedDescription, in: window)
        }
    }

    /// Install Theme from Link…: the link on the clipboard.
    static func fromClipboard(in window: NSWindow?) {
        let text = Headless.active ? ProcessInfo.processInfo.environment["SOLANUM_DEV_CLIPBOARD"] : NSPasteboard.general.string(forType: .string)
        guard let text, ThemePack.payload(in: text) != nil else {
            return problem("Copy a theme link first", "A theme link starts with solanum://theme/ (or is a themes service link ending in /t#…). Copy one, then choose Install Theme from Link… again.", in: window)
        }
        open(link: text, in: window)
    }

    /// File › Import Theme…
    static func runPanel(in window: NSWindow?) {
        guard !Headless.active else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(exportedAs: ThemePack.typeIdentifier)]
        panel.message = "Choose a theme file (.solanumtheme) to install."
        let done: (NSApplication.ModalResponse) -> Void = { r in
            if r == .OK, let url = panel.url { open(file: url, in: window) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }

    private static func problem(_ title: String, _ text: String, in window: NSWindow?) {
        if Headless.active { FileHandle.standardError.write("theme-import: \(title): \(text)\n".data(using: .utf8)!) }
        ThemeSheet.show(.message(title: title, text: text, ok: false), in: window)
    }

    /// Puts text on the clipboard (a test run prints it instead, leaving the real one alone).
    static func copy(_ s: String, what: String) {
        if Headless.active { return FileHandle.standardError.write("\(what): \(s)\n".data(using: .utf8)!) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    // MARK: Sharing one of yours

    /// A custom theme ready to share: its file read, its pictures from the themes folder.
    static func prepare(_ theme: Theme, author: String) throws -> ThemePack.Contents {
        guard let file = theme.file, let data = try? Data(contentsOf: file) else { throw ThemePack.Problem("Its file can't be read.") }
        let dir = Config.shared.themesDir
        return try ThemePack.prepare(data, author: author) { name in
            try? Data(contentsOf: name.hasPrefix("/") ? URL(fileURLWithPath: name) : dir.appendingPathComponent(name))
        }
    }

    // MARK: Installing

    /// The theme of yours installing `c` replaces: one with its name.
    static func replaced(_ c: ThemePack.Contents) -> Theme? {
        ThemeLibrary.custom.first { $0.name.caseInsensitiveCompare(c.name) == .orderedSame }
    }

    /// Writes it into the themes folder (replacing your theme of the same name), reads the themes again and, with
    /// `apply`, switches to it. A problem, in words, if it couldn't.
    @discardableResult
    static func install(_ c: ThemePack.Contents, marketplace: String? = nil, apply: Bool) -> String? {
        let dir = Config.shared.themesDir, fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var c = c
        let base: String
        if let id = marketplace {
            base = id
        } else if let old = replaced(c), let file = old.file {
            base = file.deletingPathExtension().lastPathComponent
            c.json["name"] = old.name
        } else {
            // Not over a built-in theme's name (it would never be chosen), nor over another file.
            if ThemeLibrary.builtIn.contains(where: { $0.name.caseInsensitiveCompare(c.name) == .orderedSame }) { c.json["name"] = ThemeLibrary.uniqueName(c.name) }
            let slug = ThemeMarketplace.slug(c.name)
            var b = slug, n = 2
            while fm.fileExists(atPath: dir.appendingPathComponent(b + ".json").path) { b = "\(slug)-\(n)"; n += 1 }
            base = b
        }
        do {
            for f in ThemePack.installFiles(c, base: base, marketplace: marketplace) { try f.data.write(to: dir.appendingPathComponent(f.name), options: .atomic) }
        } catch {
            return "Couldn't write it to the themes folder: \(error.localizedDescription)"
        }
        ThemeLibrary.loadCustomThemes(from: dir)
        ThemeMarket.shared.noteInstalled()
        let name = c.json["name"] as? String ?? c.name
        if apply {
            Config.shared.themeName = ThemeLibrary.custom.first { $0.file?.lastPathComponent == base + ".json" }?.name ?? name
            Config.shared.commit()
        } else {
            NotificationCenter.default.post(name: .solanumConfigChanged, object: nil)
        }
        if Headless.active { FileHandle.standardError.write("theme-installed: \(name) as \(base).json\(apply ? ", applied" : "")\n".data(using: .utf8)!) }
        return nil
    }
}
