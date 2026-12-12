import Foundation
import WinSDK

// Settings › Appearance › Share Theme…, as on the Mac: one of your own themes proposed to the marketplace. It's packed
// as its folder there (Core's ThemeMarketplace.package), then a pull request is opened with GitHub's gh if that's signed
// in; else the folder is left in Downloads, to drag onto the repository's upload page, which makes the pull request.

enum ThemeShare {
    struct Result {
        let ok: Bool
        let title: String
        let message: String
        var url: String?
        /// The packed folder, to show for dragging onto the upload page.
        var folder: String?
    }

    /// The theme's file as Solanum writes themes: as it is, or made so from a Windows Terminal or VS Code one.
    static func solanumJSON(_ spec: ThemeSpec, file: URL) -> Data? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let own = j?["name"] is String && j?["background"] is String && j?["ansi"] is [Any]
        return own ? data : ThemeFiles.json(spec)
    }

    /// The theme packed in `parent`, in a folder named after it: its theme.json and pictures. nil when a file of its
    /// can't be read or written, as a theme missing its picture isn't worth sharing.
    static func pack(_ spec: ThemeSpec, file: URL, author: String, in parent: String) -> (id: String, folder: String)? {
        guard let data = solanumJSON(spec, file: file), let pack = ThemeMarketplace.package(data, author: author) else { return nil }
        let fm = FileManager.default, folder = WindowsPath.join(parent, pack.id)
        do {
            try? fm.removeItem(atPath: folder)
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try pack.json.write(to: URL(fileURLWithPath: WindowsPath.join(folder, "theme.json")))
            for f in pack.files {
                guard let from = ThemeFiles.imageURL(ThemeImage(file: f.from)) else { return nil }
                try fm.copyItem(atPath: from.path, toPath: WindowsPath.join(folder, f.as))
            }
        } catch { return nil }
        return (pack.id, folder)
    }

    /// Shares it, off the window's thread; `done` gets what came of it there.
    static func share(_ spec: ThemeSpec, file: URL, done: @escaping (Result) -> Void) {
        startThread {
            let r = run(spec, file: file)
            TerminalWindow.onAnyWindowThread { done(r) }
        }
    }

    private static func run(_ spec: ThemeSpec, file: URL) -> Result {
        let failed = "Couldn't share the theme", temp = Projects.tempFolder
        let me = Projects.sh("gh api user -q .login", in: temp, timeout: 30)
        let author = me.ok ? me.out.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if author.isEmpty {
            let downloads = WindowsPath.join(WindowsPath.join(Projects.home, "Downloads"), "Solanum theme")
            guard let p = pack(spec, file: file, author: "", in: downloads) else {
                return Result(ok: false, title: failed, message: "Its files couldn't be packed. Check that the theme's pictures are still there.")
            }
            return Result(ok: true, title: "One more step on GitHub",
                          message: "The theme is packed in the folder \u{201C}\(p.id)\u{201D}. Drag that folder onto the page that's opening, and GitHub makes the pull request.",
                          url: ThemeMarketplace.uploadURL, folder: p.folder)
        }
        let parent = WindowsPath.join(temp, "solanum-share-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(atPath: parent) }
        guard let p = pack(spec, file: file, author: author, in: parent) else {
            return Result(ok: false, title: failed, message: "Its files couldn't be packed. Check that the theme's pictures are still there.")
        }
        let r = Projects.sh(ThemeMarketplace.shareScript(packed: GitPlace.shPath(p.folder), id: p.id, name: spec.name), in: temp, timeout: 180)
        guard r.ok else {
            return Result(ok: false, title: failed, message: "gh couldn't open the pull request: " + String((r.err.isEmpty ? r.out : r.err).suffix(400)))
        }
        let link = r.out.split(whereSeparator: \.isNewline).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return Result(ok: true, title: "Theme shared", message: "Your pull request is open. Once it's merged, \u{201C}\(spec.name)\u{201D} is in everyone's marketplace.",
                      url: link.hasPrefix("https://") ? link : nil)
    }
}
