import AppKit
import UniformTypeIdentifiers

// The card over a window for sharing a theme and for taking one in, in Solanum's own colors like ThemedAlertView:
// Share Theme…'s three ways (a theme file, a link, the marketplace), signing in with GitHub (a code to type on
// github.com), publishing, reporting a marketplace theme, and "Install this theme?" for a theme file or link opened
// in Solanum, each with the theme drawn as a marketplace card draws it. Escape or a click outside closes it.

final class ThemeSheet: PageCanvas {
    enum Mode {
        /// Its theme ready to share (or why it isn't).
        case share(name: String, Result<ThemePack.Contents, ThemePack.Problem>)
        /// Signing in to publish (or to like); `then` once signed in.
        case signIn
        case publishing(String)
        case message(title: String, text: String, ok: Bool)
        case install(ThemePack.Contents, from: String)
        case report(ThemeMarketplace.Entry)
    }

    private(set) var mode: Mode
    private var feedback: (String, Bool)?
    private var afterSignIn: (() -> Void)?
    /// The theme shared, as its JSON file (for the GitHub fallback).
    private var sharing: Theme?
    private var card = NSRect.zero
    private var closing = false
    private weak var previousResponder: NSResponder?
    private var picture: NSImage?

    private static let cardWidth: CGFloat = 440
    private static let pad: CGFloat = 22

    @discardableResult
    static func show(_ mode: Mode, in window: NSWindow?) -> ThemeSheet? {
        let w = window ?? NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.windowController is TerminalWindowController }
        guard let w, let content = w.contentView else { return nil }
        // One at a time: one already up (or still fading out) goes at once.
        content.subviews.compactMap { $0 as? ThemeSheet }.forEach { $0.closing ? $0.removeFromSuperview() : $0.close(animated: false) }
        let v = ThemeSheet(mode)
        v.frame = content.bounds
        v.autoresizingMask = [.width, .height]
        content.addSubview(v, positioned: .above, relativeTo: nil)
        v.previousResponder = w.firstResponder
        w.makeFirstResponder(v)
        v.alphaValue = 0
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; v.animator().alphaValue = 1 }
        return v
    }

    /// The card showing over `window`, if one is.
    static func current(in window: NSWindow?) -> ThemeSheet? {
        window?.contentView?.subviews.lazy.compactMap { $0 as? ThemeSheet }.first { !$0.closing }
    }

    private init(_ mode: Mode) {
        self.mode = mode
        super.init(frame: .zero)
        setMode(mode)
        ThemeAccount.shared.onChange = { [weak self] in self?.needsDisplay = true }
    }

    required init?(coder: NSCoder) { fatalError() }

    func setMode(_ m: Mode) {
        mode = m
        feedback = nil
        picture = nil
        if case .install(let c, _) = m, let file = c.json["background-image"] as? String, let data = c.pictures[file] { picture = NSImage(data: data) }
        if case .share(_, .success(let c)) = m, let file = c.json["background-image"] as? String, let data = c.pictures[file] { picture = NSImage(data: data) }
        needsDisplay = true
    }

    // MARK: Drawing

    override func render() -> CGFloat {
        let th = Config.shared.theme
        if !measuring {
            NSColor.black.withAlphaComponent(th.isDark ? 0.4 : 0.22).setFill()
            bounds.fill()
        }
        let h = measuring ? 0 : body(at: card.minY, measure: true)
        card = NSRect(x: round((bounds.width - Self.cardWidth) / 2), y: round(max(20, (bounds.height - h) / 2)), width: Self.cardWidth, height: h)
        if !measuring {
            let path = NSBezierPath(roundedRect: card.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
            shadow.shadowBlurRadius = 24
            shadow.shadowOffset = NSSize(width: 0, height: -6)
            shadow.set()
            th.background.mix(th.isDark ? .white : .black, th.isDark ? 0.06 : 0.02).withAlphaComponent(1).setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()
            th.border.setStroke()
            path.stroke()
            _ = body(at: card.minY, measure: false)
        }
        return bounds.height
    }

    /// Lays out (and, unless measuring, draws) the card's contents from `top`; the card's height.
    private var drawing = true
    private func body(at top: CGFloat, measure: Bool) -> CGFloat {
        drawing = !measure
        defer { drawing = true }
        let th = Config.shared.theme, pad = Self.pad, x = card.minX + pad, w = Self.cardWidth - pad * 2
        var y = top + pad
        func title(_ s: String) { if drawing { text(s, .systemFont(ofSize: 15, weight: .semibold), th.foreground, x: x, y: y, width: w) }; y += 26 }
        func para(_ s: String, _ color: NSColor? = nil, size: CGFloat = 12) {
            y += drawing ? paragraph(s, .systemFont(ofSize: size), color ?? th.dimText, x: x, y: y, width: w) : measureParagraph(s, size: size, width: w)
        }
        func preview(_ e: ThemeMarketplace.Entry) {
            if drawing { themePreview(e, NSRect(x: x, y: y, width: w, height: 120), image: picture) }
            y += 132
        }
        func buttons(_ list: [(String, String, PageCanvas.ButtonStyle, Bool, () -> Void)]) {
            // Right to left, the first one rightmost.
            var bx = card.maxX - pad
            if drawing {
                for b in list { bx -= button(b.0, id: b.1, x: bx, y: y, height: 28, style: b.2, rightAligned: true, enabled: b.3, action: b.4) + 8 }
            }
            y += 28
        }
        func feedbackLine() {
            guard let (msg, ok) = feedback else { return }
            y += 4
            para(msg, ok ? th.green : th.red, size: 11.5)
        }

        switch mode {
        case .share(let name, let ready):
            title("Share \u{201C}\(name)\u{201D}")
            switch ready {
            case .failure(let p):
                para("It can't be shared as it is: " + p.message)
                y += 16
                buttons([("Done", "close", .secondary, true, { [weak self] in self?.close() })])
            case .success(let c):
                preview(ThemePack.previewEntry(c))
                option(&y, x: x, w: w, title: "Save Theme File\u{2026}", id: "share.file", style: .secondary,
                       detail: "A file to send to anyone. Opened in Solanum, on the Mac or Windows, it installs the theme" + (c.pictures.isEmpty ? "." : ", pictures and all.")) { [weak self] in self?.saveFile(c) }
                let linkable = c.pictures.isEmpty
                option(&y, x: x, w: w, title: "Copy Link", id: "share.link", style: .secondary, enabled: linkable,
                       detail: linkable ? "A link that carries the theme itself. Clicked, or pasted into Install Theme from Link\u{2026}, it offers to install it."
                                        : "Themes with a picture don't fit in a link: share the file instead.") { [weak self] in self?.copyLink(c) }
                if ThemeService.enabled {
                    let acct = ThemeAccount.shared
                    option(&y, x: x, w: w, title: "Publish to Marketplace\u{2026}", id: "share.publish", style: .primary,
                           detail: "Sent for review; once it's approved, anyone can install it from Extensions \u{203A} Themes."
                            + (acct.signedIn ? "" : " You'll sign in with GitHub first.")) { [weak self] in self?.publish() }
                    if acct.signedIn, let login = acct.login {
                        if drawing {
                            let tw = text("Signed in to GitHub as @\(login)", .systemFont(ofSize: 11), th.dimText, x: x, y: y + 2, width: w - 80)
                            button("Sign Out", id: "share.signout", x: x + tw + 6, y: y - 3, height: 22, style: .plain) { acct.signOut() }
                        }
                        y += 20
                    }
                } else {
                    option(&y, x: x, w: w, title: "Propose on GitHub\u{2026}", id: "share.github", style: .secondary,
                           detail: "A pull request to the themes repository, with GitHub's gh if it's signed in.") { [weak self] in self?.proposeOnGitHub() }
                }
                feedbackLine()
                y += 8
                buttons([("Done", "close", .secondary, true, { [weak self] in self?.close() })])
            }

        case .signIn:
            title("Sign in with GitHub")
            let acct = ThemeAccount.shared
            switch acct.progress {
            case .idle, .starting:
                para("Asking GitHub for a code\u{2026}")
                y += 12
                buttons([("Cancel", "close", .secondary, true, { [weak self] in self?.close() })])
            case .code(let code):
                para("Enter this code on GitHub to let Solanum publish themes as you. The themes service only learns your GitHub name.")
                y += 12
                let box = NSRect(x: x, y: y, width: w, height: 64)
                if drawing {
                    fill(box, th.foreground.withAlphaComponent(0.06), radius: PageCanvas.radius)
                    stroke(box, th.border, radius: PageCanvas.radius)
                    text(code.userCode, .monospacedSystemFont(ofSize: 30, weight: .semibold), th.foreground, x: box.minX, y: box.minY + 13, width: box.width, align: .center)
                }
                y += 76
                if drawing {
                    symbol("hourglass", NSRect(x: x, y: y, width: 14, height: 16), th.dimText, size: 11)
                    text("Waiting for you to enter it at " + code.verificationURL.replacingOccurrences(of: "https://", with: "") + "\u{2026}",
                         .systemFont(ofSize: 11.5), th.dimText, x: x + 20, y: y, width: w - 20)
                }
                y += 28
                buttons([("Copy Code & Open GitHub", "signin.open", .primary, true, { [weak self] in self?.openGitHub(code) }),
                         ("Cancel", "close", .secondary, true, { [weak self] in self?.close() })])
            case .finishing:
                para("Signing in\u{2026}")
                y += 12
                buttons([("Cancel", "close", .secondary, true, { [weak self] in self?.close() })])
            case .failed(let why):
                para(why, th.red)
                y += 12
                buttons([("Try Again", "signin.retry", .primary, true, { [weak self] in self?.startSignIn() }),
                         ("Cancel", "close", .secondary, true, { [weak self] in self?.close() })])
            }

        case .publishing(let name):
            title("Publishing \u{201C}\(name)\u{201D}")
            para("Sending it for review\u{2026}")
            y += 12

        case .message(let t, let body, let ok):
            if drawing {
                let mark = NSRect(x: x, y: y, width: 22, height: 22), color = ok ? th.green : th.red
                fill(mark, color.withAlphaComponent(0.18), radius: 11)
                symbol(ok ? "checkmark" : "exclamationmark", mark, color, size: 11, weight: .bold)
                text(t, .systemFont(ofSize: 15, weight: .semibold), th.foreground, x: x + 28, y: y + 1, width: w - 28)
            }
            y += 28
            para(body)
            y += 16
            buttons([("OK", "close", .primary, true, { [weak self] in self?.close() })])

        case .install(let c, let from):
            title("Install \u{201C}\(c.name)\u{201D}?")
            preview(ThemePack.previewEntry(c))
            var about = [c.author.isEmpty ? "" : "by " + c.author, from, c.pictures.isEmpty ? "" : "with a picture"].filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
            if about.isEmpty { about = from }
            para(about)
            if let d = c.json["description"] as? String, !d.isEmpty { y += 2; para(d, th.foreground.withAlphaComponent(0.85)) }
            if let old = ThemeImport.replaced(c) { y += 2; para("It replaces your theme \u{201C}\(old.name)\u{201D}.", th.yellow) }
            feedbackLine()
            y += 14
            buttons([("Install & Apply", "install.apply", .primary, true, { [weak self] in self?.install(c, apply: true) }),
                     ("Install", "install.only", .secondary, true, { [weak self] in self?.install(c, apply: false) }),
                     ("Cancel", "close", .plain, true, { [weak self] in self?.close() })])

        case .report(let e):
            title("Report \u{201C}\(e.name)\u{201D}")
            para("Someone reviews every report, and takes the theme down if it shouldn't be there. What's wrong with it?")
            y += 12
            for (i, reason) in ["It's offensive", "It copies someone else's work", "It's broken or empty", "Something else"].enumerated() {
                if drawing { button(reason, id: "report.\(i)", x: x, y: y, height: 28, style: .secondary) { [weak self] in self?.report(e, reason) } }
                y += 34
            }
            feedbackLine()
            y += 8
            buttons([("Cancel", "close", .plain, true, { [weak self] in self?.close() })])
        }
        return y + pad - top
    }

    /// One way to share: its button, and what it does beside it.
    private func option(_ y: inout CGFloat, x: CGFloat, w: CGFloat, title: String, id: String, style: PageCanvas.ButtonStyle, enabled: Bool = true,
                        detail: String, action: @escaping () -> Void) {
        let th = Config.shared.theme, bw: CGFloat = 196
        if drawing { button(title, id: id, x: x, y: y, height: 28, style: style, enabled: enabled, action: action) }
        let h = drawing ? paragraph(detail, .systemFont(ofSize: 11.5), enabled ? th.dimText : th.dimText.withAlphaComponent(0.4), x: x + bw, y: y - 1, width: w - bw)
            : measureParagraph(detail, size: 11.5, width: w - bw)
        y += max(34, h + 10)
    }

    private func measureParagraph(_ s: String, size: CGFloat, width: CGFloat) -> CGFloat {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        p.lineSpacing = 2
        let r = (s as NSString).boundingRect(with: NSSize(width: max(1, width), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin],
                                             attributes: [.font: NSFont.systemFont(ofSize: size), .paragraphStyle: p])
        return ceil(r.height)
    }

    // MARK: Doing

    private func saveFile(_ c: ThemePack.Contents) {
        let data = ThemePack.file(c)
        if Headless.active {
            let path = ProcessInfo.processInfo.environment["SOLANUM_DEV_THEME_FILE"]
            if let path { try? data.write(to: URL(fileURLWithPath: path)) }
            FileHandle.standardError.write("theme-file: \(path ?? "(not saved)") \(data.count) bytes\n".data(using: .utf8)!)
            feedback = ("Saved \(ThemePack.fileName(c)).", true)
            return needsDisplay = true
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = ThemePack.fileName(c)
        panel.allowedContentTypes = [UTType(exportedAs: ThemePack.typeIdentifier)]
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        guard let w = window else { return }
        panel.beginSheetModal(for: w) { [weak self] r in
            guard r == .OK, let url = panel.url, let self else { return }
            do {
                try data.write(to: url)
                self.feedback = ("Saved \(url.lastPathComponent). Send it to anyone with Solanum.", true)
            } catch {
                self.feedback = ("Couldn't save it: \(error.localizedDescription)", false)
            }
            self.needsDisplay = true
        }
    }

    private func copyLink(_ c: ThemePack.Contents) {
        do {
            let app = try ThemePack.link(c)
            let link = ThemePack.webLink(app) ?? app
            ThemeImport.copy(link, what: "theme-link")
            feedback = ("Link copied. Paste it anywhere: clicking it opens Solanum.", true)
        } catch {
            feedback = ((error as? ThemePack.Problem)?.message ?? "Couldn't make a link.", false)
        }
        needsDisplay = true
    }

    private func openGitHub(_ code: ThemeService.DeviceCode) {
        ThemeImport.copy(code.userCode, what: "theme-code")
        if let url = URL(string: code.verificationURL) { NSWorkspace.shared.open(url) }
    }

    private func startSignIn() {
        ThemeAccount.shared.signIn { [weak self] ok in
            guard let self, ok, let then = self.afterSignIn else { return }
            self.afterSignIn = nil
            then()
        }
        needsDisplay = true
    }

    /// Signs in (showing the code) when needed, then does `then`.
    func signedIn(_ then: @escaping () -> Void) {
        if ThemeAccount.shared.signedIn { return then() }
        afterSignIn = then
        setMode(.signIn)
        startSignIn()
    }

    func showShare(_ theme: Theme) { sharing = theme }

    private func publish() {
        guard case .share(let name, .success) = mode, let theme = sharing else { return }
        signedIn { [weak self] in
            guard let self else { return }
            // Packed again with the signed-in name as its author (if it has none of its own).
            guard let c = try? ThemeImport.prepare(theme, author: ThemeAccount.shared.login ?? ""),
                  let session = ThemeAccount.shared.session, let r = ThemeService.upload(ThemePack.file(c), session: session) else { return }
            self.setMode(.publishing(name))
            ThemeHTTP.send(r, timeout: 120) { [weak self] data, status in
                guard let self else { return }
                if status == 401 { ThemeAccount.shared.expired() }
                let ok = status == 200 || status == 202
                let said = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })?["message"] as? String
                self.setMode(.message(title: ok ? "Sent for review" : "Couldn't publish it",
                                      text: ok ? (said ?? "It appears in the marketplace once it's approved.") : ThemeService.message(data, status: status), ok: ok))
            }
        }
    }

    private func proposeOnGitHub() {
        guard let theme = sharing else { return }
        let w = window
        close()
        ThemeMarket.proposeOnGitHub(theme, from: w)
    }

    private func install(_ c: ThemePack.Contents, apply: Bool) {
        if let problem = ThemeImport.install(c, apply: apply) {
            feedback = (problem, false)
            return needsDisplay = true
        }
        close()
    }

    private func report(_ e: ThemeMarketplace.Entry, _ reason: String) {
        guard let r = ThemeService.report(e.id, reason: reason, session: ThemeAccount.shared.session) else { return }
        ThemeHTTP.send(r) { [weak self] data, status in
            guard let self else { return }
            if status == 200 {
                self.setMode(.message(title: "Thanks", text: "Someone will look at \u{201C}\(e.name)\u{201D}.", ok: true))
            } else {
                self.feedback = (ThemeService.message(data, status: status), false)
                self.needsDisplay = true
            }
        }
    }

    // MARK: Events

    override func mouseDown(with event: NSEvent) {
        if !card.contains(convert(event.locationInWindow, from: nil)) {
            if case .publishing = mode { return }
            return close()
        }
        super.mouseDown(with: event)
    }
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { close() } else if event.modifierFlags.contains(.command) { super.keyDown(with: event) }
    }
    override func cancelOperation(_ sender: Any?) { close() }

    func close(animated: Bool = true) {
        guard superview != nil, !closing else { return }
        closing = true
        if case .signIn = mode { ThemeAccount.shared.cancel() }
        ThemeAccount.shared.onChange = nil
        if let w = window, w.firstResponder === self {
            let back = (previousResponder as? NSView).flatMap { $0.window === w ? $0 : nil } ?? (previousResponder as? NSWindow)
            w.makeFirstResponder(back)
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.12; animator().alphaValue = 0 }) { [weak self] in self?.removeFromSuperview() }
        } else {
            removeFromSuperview()
        }
    }

    /// Dev aid (DevTools theme-sheet-press): presses a button on the card, as a click would.
    @discardableResult
    func devPressButton(_ id: String) -> Bool {
        guard let h = hits.first(where: { $0.id == id }) else {
            FileHandle.standardError.write("theme-sheet: nothing to press called \(id); there are \(hits.map(\.id))\n".data(using: .utf8)!)
            return false
        }
        h.action()
        return true
    }

    var devSummary: String {
        switch mode {
        case .share(let n, let r): if case .failure(let p) = r { return "share \(n): \(p.message)" }; return "share \(n)" + (feedback.map { ": " + $0.0 } ?? "")
        case .signIn: return "sign-in \(ThemeAccount.shared.progress)"
        case .publishing(let n): return "publishing \(n)"
        case .message(let t, let b, _): return "message \(t): \(b)"
        case .install(let c, let from): return "install \(c.name) \(from)" + (feedback.map { ": " + $0.0 } ?? "")
        case .report(let e): return "report \(e.id)" + (feedback.map { ": " + $0.0 } ?? "")
        }
    }
}
