import AppKit

// Extensions, VS Code style: a marketplace page (View › Extensions, ⇧⌘X) lists what can be added to Solanum, and
// installing one turns it on. An extension can bring its own page (a sub-tab above the terminal, like Git Graph)
// and its own MCP server, which installing registers with Claude Code (`claude mcp add --scope user`), so Claude in
// any tab gets its tools. The servers are built into Solanum itself: `Solanum --mcp <name>` (SleeperMCP.swift).
//
// Installed extensions are kept in ~/.config/solanum/extensions.json ("installed", and "pinned": those whose icons the
// edge strip shows); an extension's own data under
// ~/.config/solanum/extensions/<id>/.

extension Notification.Name {
    static let solanumExtensionsChanged = Notification.Name("SolanumExtensionsChanged")
    static let solanumRemoteImageLoaded = Notification.Name("SolanumRemoteImageLoaded")
}

/// Something the marketplace offers.
struct SolanumExtension {
    let id: String
    let name: String
    /// What its page's sub-tab says.
    let pageTitle: String
    let publisher: String
    let version: String
    let summary: String
    let categories: [String]
    /// What it does, a line each.
    let features: [String]
    /// The MCP server it gives Claude Code (`Solanum --mcp <name>`), registered under this name.
    let mcpServer: String?
    /// Its tools, for the marketplace to list: (name, what it does).
    let tools: [(String, String)]
    /// Things worth knowing before installing.
    let notes: [String]
    /// Draws its icon in `rect`.
    let drawIcon: (NSRect) -> Void
    /// Its page.
    let makePage: () -> NSView & ExtensionPage
}

/// A page an extension (or the marketplace) shows above a tab's terminal.
protocol ExtensionPage: AnyObject {
    func applyTheme()
    /// What the editor header says under the sub-tab.
    var subtitle: String { get }
    /// Called when `subtitle` changes.
    var onSubtitleChanged: (() -> Void)? { get set }
    /// What takes the keyboard focus.
    var focusView: NSView { get }
    /// What the window's left sidebar does while this page shows (see `ExtensionSidebar`).
    var sidebar: ExtensionSidebar { get }
}

/// The left sidebar, for an extension's page: while the page is the active sub-tab of the window's active tab (its left
/// column's, when split), the sidebar does what the page's `sidebar` says.
///
/// - `standard` (what a page that says nothing gets): Files | Agents, as for any other tab.
/// - `hidden`: in a tab of the page's own (opened as a new tab, its terminal tucked away), the sidebar steps aside while
///   the page shows; in a tab that shows its terminal or chat too, or one an agent opened, it stays. Stepping aside is as if hidden with ⌘B, but
///   the user's own choice is kept:
///   it comes back on another sub-tab or tab, and showing it with ⌘B (or its button) keeps it for this page until
///   they leave it.
/// - `custom(view)`: the sidebar shows `view` in place of the Files | Agents content, the view's `title` on its title
///   row. The switch along its foot gets a third segment named for the extension, picked while the page shows; the
///   user can still pick Files or Agents and come back. Make the view once and give back the same one each time.
///
/// A page whose preference changes (a board choosing to show its filters, say) posts
/// `.solanumExtensionSidebarChanged` with itself as the object, and the window asks it again:
///
///     var sidebar: ExtensionSidebar { showsFilters ? .custom(filters) : .standard }
///     func filtersToggled() { NotificationCenter.default.post(name: .solanumExtensionSidebarChanged, object: self) }
enum ExtensionSidebar {
    case standard
    case hidden
    case custom(NSView & ExtensionSidebarView)
}

/// What an extension puts in the left sidebar (`ExtensionSidebar.custom`). The sidebar sizes it to the space under its
/// title row (and subtitle, if any) and above the switch.
protocol ExtensionSidebarView: AnyObject {
    /// What the sidebar's title row says.
    var title: String { get }
    /// A dim line under the title, if any.
    var subtitle: String? { get }
    /// Called when the theme changes, and when the view is put in the sidebar.
    func applyTheme()
}

extension ExtensionSidebarView {
    var subtitle: String? { nil }
}

extension ExtensionPage {
    var sidebar: ExtensionSidebar { .standard }
}

extension Notification.Name {
    /// Posted by an extension's page (the object) when its `sidebar` changes, or its custom view's title or subtitle.
    static let solanumExtensionSidebarChanged = Notification.Name("SolanumExtensionSidebarChanged")
}

enum Extensions {
    static let catalog: [SolanumExtension] = [AtlassianExtension.info, SleeperExtension.info, WebPagesExtension.info]

    static func find(_ id: String) -> SolanumExtension? { catalog.first { $0.id == id } }

    // MARK: Installed

    private static var file: URL { Config.shared.dir.appendingPathComponent("extensions.json") }
    private static var loaded = false
    private static var _installed: [String] = []
    private static var _pinned: [String] = []

    static var installed: [String] {
        if !loaded {
            loaded = true
            if let data = try? Data(contentsOf: file), let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                _installed = (j["installed"] as? [String] ?? []).filter { find($0) != nil }
                _pinned = pinnedSet(installed: _installed, stored: j["pinned"] as? [String])
            }
        }
        return _installed
    }

    static func isInstalled(_ id: String) -> Bool { installed.contains(id) }

    // MARK: Pinned to the edge strip

    /// The installed extensions whose icons the edge strip shows, in the order they were installed.
    static var pinned: [String] {
        _ = installed
        return _pinned
    }

    static func isPinned(_ id: String) -> Bool { pinned.contains(id) }

    /// Which installed extensions are pinned, from what extensions.json says: with no "pinned" list (written before
    /// pinning was a choice) every installed one is, so nothing leaves the strip; otherwise those on the list that are
    /// still installed, in the installed order.
    static func pinnedSet(installed: [String], stored: [String]?) -> [String] { ExtensionPins.pinned(installed: installed, stored: stored) }

    /// Pins `id` to the edge strip, or takes it off (it stays installed, and still listed by the strip's Extensions button).
    static func setPinned(_ id: String, _ on: Bool) {
        guard isInstalled(id), on != isPinned(id) else { return }
        _pinned = ExtensionPins.setting(id, on, pinned: _pinned, installed: installed)
        save()
    }

    private static func save() {
        let j: [String: Any] = ["installed": _installed, "pinned": _pinned]
        if let data = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) {
            try? FileManager.default.createDirectory(at: Config.shared.dir, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        NotificationCenter.default.post(name: .solanumExtensionsChanged, object: nil)
    }

    /// Turns it on and registers its MCP server with Claude Code; `done` gets the registration's outcome.
    static func install(_ id: String, done: ((ClaudeMCP.Outcome) -> Void)? = nil) {
        guard let ext = find(id) else { return }
        // Newly installed: pinned to the edge strip too.
        if !installed.contains(id) { _installed.append(id); _pinned.append(id); save() }
        guard let server = ext.mcpServer else { done?(.ok); return }
        ClaudeMCP.register(server) { outcome in
            NotificationCenter.default.post(name: .solanumExtensionsChanged, object: nil)
            done?(outcome)
        }
    }

    /// Turns it off, closes its pages and takes its MCP server out of Claude Code.
    static func uninstall(_ id: String, done: ((ClaudeMCP.Outcome) -> Void)? = nil) {
        guard let ext = find(id) else { return }
        _ = installed
        _installed.removeAll { $0 == id }
        _pinned.removeAll { $0 == id }
        save()
        for wc in NSApp.windows.compactMap({ $0.windowController as? TerminalWindowController }) {
            for tab in wc.allTabs {
                for ed in tab.editors where ed.mode == .extensionPage(id) { tab.closeEditor(ed) }
            }
        }
        guard let server = ext.mcpServer else { done?(.ok); return }
        ClaudeMCP.unregister(server) { outcome in
            NotificationCenter.default.post(name: .solanumExtensionsChanged, object: nil)
            done?(outcome)
        }
    }

    // MARK: Opening pages

    /// The marketplace, above the focused tab's terminal.
    /// `showing`: the extension it opens on (Show in Extensions, from the edge strip).
    static func showMarketplace(in wc: TerminalWindowController?, themes: Bool = false, showing ext: String? = nil) {
        guard let tab = wc?.activeTab else { return NSSound.beep() }
        MarketplaceCanvas.showThemes = themes
        MarketplaceCanvas.showExtension = ext
        tab.openFile(LocalFileSystem.shared, NSHomeDirectory(), mode: .extensions)
        // Already open: it turns to that extension.
        if ext != nil { tab.editors.first { $0.mode == .extensions }?.pageView?.applyTheme() }
    }

    /// An installed extension's page, above `tab`'s terminal (the focused tab's, without one).
    @discardableResult
    static func showPage(_ id: String, in tab: TabSession?, focus: Bool = true) -> FileEditorView? {
        guard isInstalled(id), let tab = tab ?? (NSApp.keyWindow?.windowController as? TerminalWindowController)?.activeTab
                ?? NSApp.windows.compactMap({ $0.windowController as? TerminalWindowController }).first?.activeTab else { return nil }
        tab.openFile(LocalFileSystem.shared, NSHomeDirectory(), mode: .extensionPage(id), focus: focus)
        return tab.editors.first { $0.mode == .extensionPage(id) }
    }

    /// Every open page of an extension, in every window.
    static func openPages(_ id: String) -> [(tab: TabSession, editor: FileEditorView)] {
        var out: [(TabSession, FileEditorView)] = []
        for wc in NSApp.windows.compactMap({ $0.windowController as? TerminalWindowController }) {
            for tab in wc.allTabs {
                for ed in tab.editors where ed.mode == .extensionPage(id) { out.append((tab, ed)) }
            }
        }
        return out
    }

    /// The tab whose terminal runs process `pid` (Claude Code, the parent of an MCP server), if any.
    static func tab(runningPID pid: pid_t) -> TabSession? {
        for wc in NSApp.windows.compactMap({ $0.windowController as? TerminalWindowController }) {
            for tab in wc.allTabs {
                for p in tab.panes {
                    guard let shell = p.pty?.pid else { continue }
                    if p.pty?.foregroundPID == pid || Self.isDescendant(pid, of: shell) { return tab }
                }
            }
        }
        return nil
    }

    /// Whether `pid` is `ancestor` or one of its descendants.
    static func isDescendant(_ pid: pid_t, of ancestor: pid_t) -> Bool {
        var p = pid
        for _ in 0..<12 {
            if p == ancestor { return true }
            if p <= 1 { return false }
            var info = proc_bsdinfo()
            guard proc_pidinfo(p, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return false }
            p = pid_t(info.pbi_ppid)
        }
        return false
    }

    /// At launch: listen for the MCP servers (other processes) asking for a view or saying Claude left notes.
    static func start() {
        SleeperExtension.start()
    }
}

// MARK: Claude Code's MCP servers

enum ClaudeMCP {
    enum Outcome {
        case ok
        case failed(String)
        /// Headless runs don't touch Claude Code's settings.
        case skipped
    }

    enum Status: Equatable {
        case registered
        /// Under that name, but running something else (another Solanum, or an older build somewhere else).
        case other(String)
        case missing
        case unknown
    }

    /// What Claude Code runs for an extension's server.
    static var executable: String { Bundle.main.executablePath ?? "/Applications/Solanum.app/Contents/MacOS/Solanum" }

    static func command(for server: String) -> String {
        "claude mcp add --scope user \(server) -- \(shellQuote(executable)) --mcp \(server)"
    }

    /// Whether ~/.claude.json lists the server for every project (user scope).
    static func status(_ server: String, done: @escaping (Status) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
            var s = Status.unknown
            if let data = try? Data(contentsOf: url), let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let entry = (j["mcpServers"] as? [String: Any])?[server] as? [String: Any] {
                    let cmd = entry["command"] as? String ?? ""
                    s = cmd == executable ? .registered : .other(cmd)
                } else {
                    s = .missing
                }
            }
            DispatchQueue.main.async { done(s) }
        }
    }

    static func register(_ server: String, done: @escaping (Outcome) -> Void) {
        run("claude mcp remove --scope user \(server) >/dev/null 2>&1; " + command(for: server), done: done)
    }

    static func unregister(_ server: String, done: @escaping (Outcome) -> Void) {
        run("claude mcp remove --scope user \(server)", done: done)
    }

    /// In the login shell, as a Solanum tab would run it (so `claude` is found where you installed it).
    private static func run(_ script: String, done: @escaping (Outcome) -> Void) {
        if Headless.active {
            FileHandle.standardError.write("headless: \(script)\n".data(using: .utf8)!)
            return done(.skipped)
        }
        let shell = ShellIntegration.userShell()
        let flags = (shell as NSString).lastPathComponent == "zsh" ? "-lic" : "-lc"
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: shell)
            p.arguments = [flags, "command -v claude >/dev/null 2>&1 || { echo 'Claude Code (the claude command) isn’t installed.' >&2; exit 127; }; " + script]
            let err = Pipe()
            p.standardOutput = FileHandle.nullDevice
            p.standardError = err
            p.standardInput = FileHandle.nullDevice
            var outcome = Outcome.failed("Couldn't start \(shell).")
            if (try? p.run()) != nil {
                DispatchQueue.global().asyncAfter(deadline: .now() + 30) { if p.isRunning { p.terminate() } }
                let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                p.waitUntilExit()
                // Shell startup files can print anything: keep the last line, which is claude's.
                let last = text.split(separator: "\n").last.map(String.init) ?? "claude exited with \(p.terminationStatus)."
                outcome = p.terminationStatus == 0 ? .ok : .failed(last)
            }
            DispatchQueue.main.async { done(outcome) }
        }
    }
}

// MARK: Asking Claude from a page

enum ExtensionChat {
    /// Sends `prompt` to Claude Code in the tab showing `view`: to the Claude already running there, else starting
    /// one in its terminal (or, when that's busy with something else, in a new tab). `submit` presses ↩ after it.
    static func ask(_ prompt: String, from view: NSView, submit: Bool = true) {
        var v: NSView? = view
        var tab: TabSession?
        while let cur = v {
            if let area = cur as? EditorAreaView { tab = area.tab; break }
            v = cur.superview
        }
        guard let tab else { return NSSound.beep() }
        ask(prompt, in: tab, submit: submit)
    }

    static func ask(_ prompt: String, in tab: TabSession, submit: Bool = true) {
        if let pane = tab.panes.first(where: { $0.pty?.foregroundAgent == .claude }) {
            return send(prompt, to: pane, submit: submit)
        }
        tab.showTerminal()
        let pane = tab.focusedPane
        if pane.hasStarted, !pane.exited, !pane.terminal.usingAlt, pane.remote == nil, !pane.hasRunningJob {
            let alias = Config.shared.shellIntegration ? AliasStore.shared.alias(running: "claude") : nil
            pane.send("\u{15}" + (alias ?? "claude") + "\r")
            pane.window?.makeFirstResponder(pane)
            return whenReady(pane, prompt, submit: submit)
        }
        if !pane.hasStarted {
            pane.pendingCommand = "claude"
            tab.focus()
            return whenReady(pane, prompt, submit: submit)
        }
        AgentChats.startChat(.claude, text: prompt, from: pane)
    }

    /// Claude Code's message box is there to paste into: not a question of its own (whether the folder's trusted, as it
    /// starts), which ↩ would answer, nor a side question's panel.
    private static func messageBox(_ pane: TerminalView) -> Bool {
        let t = pane.terminal
        return ChatLog.hasPrompt((0..<t.rows).map { t.screen[$0].text() }) && !pane.sidePanelUp
    }

    private static func send(_ text: String, to pane: TerminalView, submit: Bool) {
        guard pane.terminal.bracketedPaste, pane.agent?.status != .waiting, messageBox(pane) else { return pane.chatPasteFailed(text) }
        pane.sendPaste(text)
        pane.window?.makeFirstResponder(pane)
        if submit {
            // After the paste lands, as ↩ typed by hand.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { pane.send("\r") }
        }
    }

    /// Once Claude Code has started in `pane` and is ready for input.
    private static func whenReady(_ pane: TerminalView, _ text: String, submit: Bool) {
        let deadline = Date().addingTimeInterval(45)
        Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak pane] t in
            guard let pane else { return t.invalidate() }
            pane.updateAgent()
            let ready = pane.pty?.foregroundAgent == .claude && pane.pty?.hasForegroundJob == true && AgentChats.readyForPaste(
                bracketed: pane.terminal.bracketedPaste, status: pane.agent?.status, quietFor: Date().timeIntervalSince(pane.lastOutputAt)) && messageBox(pane)
            guard ready || pane.exited || Date() > deadline else { return }
            t.invalidate()
            if ready { send(text, to: pane, submit: submit) } else { pane.chatPasteFailed(text) }
        }
    }
}

// MARK: Pictures from the web

/// Player photos, team logos and avatars: fetched once, kept in memory and on disk (~/Library/Caches).
///
/// A picture that doesn't come is tried again, sooner after a network error (10s, doubling to 5 minutes) than after
/// a 403 or 404 (an hour), and the page is redrawn when it's due, so it comes back by itself. A fetch that never
/// finishes is given up on after a minute and tried again. Each of these goes to ~/Library/Logs/Solanum/images.log
/// (what failed, why, and how many are loading and failing), to say why a page shows initials instead of photos.
final class RemoteImages {
    static let shared = RemoteImages()
    private let cache = NSCache<NSURL, NSImage>()
    /// Fetches under way, and when each began.
    private var loading: [URL: Date] = [:]
    /// Pictures that didn't come: when to try again, how many tries so far, and why the last one failed.
    private var failed: [URL: (retry: Date, attempts: Int, problem: String)] = [:]
    private var retryTimer: Timer?
    /// A fetch taking longer than this is taken to be stuck.
    static let stuckAfter: TimeInterval = 60
    private lazy var dir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let d = base.appendingPathComponent((Bundle.main.bundleIdentifier ?? "local.solanum.terminal") + "/images", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private func file(for url: URL) -> URL {
        let name = url.absoluteString.unicodeScalars.reduce(into: UInt64(1469598103934665603)) { h, c in h = (h ^ UInt64(c.value)) &* 1099511628211 }
        return dir.appendingPathComponent(String(name, radix: 16))
    }

    /// The picture if it's here; otherwise nil, and it's fetched (`.solanumRemoteImageLoaded` says when).
    func image(_ url: URL?) -> NSImage? {
        guard let url else { return nil }
        if let img = cache.object(forKey: url as NSURL) { return img }
        let now = Date()
        if let started = loading[url] {
            guard now.timeIntervalSince(started) > Self.stuckAfter else { return nil }
            Self.log("stuck \(Int(now.timeIntervalSince(started)))s, trying again: \(url.absoluteString)\(state)")
        }
        if let f = failed[url], now < f.retry { return nil }
        let path = file(for: url)
        // Already on disk: read now, in this draw. The memory cache lets pictures go when the Mac runs short of memory,
        // and loading one back in the background drew it as its stand-in (initials on a plain disc) for a frame or
        // two first, so avatars blinked between the two as the pages redrew. These files are small (a few KB).
        if loading[url] == nil, let d = try? Data(contentsOf: path), let img = NSImage(data: d) {
            cache.setObject(img, forKey: url as NSURL)
            return img
        }
        loading[url] = now
        let attempts = failed[url]?.attempts ?? 0
        DispatchQueue.global(qos: .utility).async {
            let (img, problem, permanent) = Self.load(url, from: path)
            DispatchQueue.main.async { self.finished(url, img, problem: problem, permanent: permanent, attempts: attempts) }
        }
        return nil
    }

    /// From disk, or else from the web (and then kept on disk): the picture, or why there isn't one and whether
    /// trying again soon would help.
    private static func load(_ url: URL, from path: URL) -> (NSImage?, String, Bool) {
        var problem = "not cached"
        do {
            let d = try Data(contentsOf: path)
            if let img = NSImage(data: d) { return (img, "", false) }
            // A bad copy: fetched again below.
            try? FileManager.default.removeItem(at: path)
            problem = "cached copy (\(d.count) bytes) didn't decode, removed"
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            problem = "cached copy unreadable: \(error.localizedDescription)"
        }
        guard !Headless.active || ProcessInfo.processInfo.environment["SOLANUM_SNAPSHOT_NET"] != nil else {
            return (nil, problem + " (headless, no network)", false)
        }
        do {
            let d = try Sleeper.fetch(url)
            guard let img = NSImage(data: d) else { return (nil, problem + "; fetched \(d.count) bytes that didn't decode", false) }
            try? d.write(to: path, options: .atomic)
            return (img, "", false)
        } catch SleeperError.http(let code, _) where code == 403 || code == 404 {
            return (nil, problem + "; HTTP \(code)", true)
        } catch {
            return (nil, problem + "; " + error.localizedDescription, false)
        }
    }

    private func finished(_ url: URL, _ img: NSImage?, problem: String, permanent: Bool, attempts: Int) {
        loading[url] = nil
        if let img {
            cache.setObject(img, forKey: url as NSURL)
            if let f = failed.removeValue(forKey: url) {
                Self.log("loaded after \(f.attempts) failed tries: \(url.absoluteString)")
            }
            NotificationCenter.default.post(name: .solanumRemoteImageLoaded, object: url)
            return
        }
        let n = attempts + 1
        let wait: TimeInterval = permanent ? 3600 : min(300, 10 * pow(2, Double(min(n, 6) - 1)))
        failed[url] = (Date().addingTimeInterval(wait), n, problem)
        // The first few tries, then now and then, so a long outage doesn't fill the log.
        if n <= 3 || n % 12 == 0 {
            Self.log("failed (try \(n), again in \(Int(wait))s): \(problem): \(url.absoluteString)\(state)")
        }
        scheduleRetry()
    }

    /// Redraws the pages when the next failed picture is due, so it's tried again without waiting for a click.
    private func scheduleRetry() {
        let now = Date()
        guard let next = failed.values.map(\.retry).filter({ $0 > now }).min() else { return }
        if let t = retryTimer, t.isValid, t.fireDate <= next { return }
        retryTimer?.invalidate()
        let t = Timer(fire: next.addingTimeInterval(0.1), interval: 0, repeats: false) { [weak self] _ in
            self?.retryTimer = nil
            NotificationCenter.default.post(name: .solanumRemoteImageLoaded, object: nil)
        }
        RunLoop.main.add(t, forMode: .common)
        retryTimer = t
    }

    /// How many are loading (and the oldest) and failing, for the log.
    private var state: String {
        let oldest = loading.values.min().map { " (oldest \(Int(Date().timeIntervalSince($0)))s)" } ?? ""
        return " [loading \(loading.count)\(oldest), failed \(failed.count), pid \(getpid())]"
    }

    // MARK: The log

    private static let logQueue = DispatchQueue(label: "solanum.images.log")
    private static let logPath: String? = {
        if let p = ProcessInfo.processInfo.environment["SOLANUM_IMAGES_LOG"] { return p }
        return Headless.active ? nil : NSHomeDirectory() + "/Library/Logs/Solanum/images.log"
    }()
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    /// Appends a line; past 512 KB the log moves to images.old.log and starts again.
    static func log(_ text: String) {
        guard let path = logPath else { return }
        let line = stamp.string(from: Date()) + " " + text + "\n"
        logQueue.async {
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? Int, size > 512 * 1024 {
                let old = (path as NSString).deletingPathExtension + ".old.log"
                try? fm.removeItem(atPath: old)
                try? fm.moveItem(atPath: path, toPath: old)
            }
            if !fm.fileExists(atPath: path) {
                try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                fm.createFile(atPath: path, contents: nil)
            }
            guard let h = FileHandle(forWritingAtPath: path) else { return }
            h.seekToEndOfFile()
            h.write(line.data(using: .utf8)!)
            h.closeFile()
        }
    }
}

extension NSView {
    /// Whether the mouse, at `e`, is on this view (or something in it) rather than on something else in the window, or
    /// something over it.
    func isUnderPointer(_ e: NSEvent) -> Bool {
        guard let root = window?.contentView?.superview ?? window?.contentView, let v = root.hitTest(root.convert(e.locationInWindow, from: nil)) else { return false }
        return v === self || v.isDescendant(of: self)
    }

    /// Follows the pointer over this view, and no further. `.inVisibleRect` alone doesn't stop at the view's edges: where
    /// nothing above it clips, its visible rect is the whole window, and AppKit asked this view for the pointer's shape
    /// over all the others. In a scroll view, what shows of it. Call from `updateTrackingAreas`.
    func trackPointer(_ options: NSTrackingArea.Options) {
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        let clipped = enclosingScrollView != nil
        addTrackingArea(NSTrackingArea(rect: clipped ? .zero : bounds, options: clipped ? options.union(.inVisibleRect) : options, owner: self))
    }
}

/// What a view's cursor rects came to when it last drew: AppKit works them out again only when they've changed. Each time
/// it does, it picks the pointer afresh for the whole window, wherever the pointer is.
struct CursorSpots {
    private var last: [NSRect]?

    /// Whether `spots` (in `view`) differ from last time's, or the view shows somewhere else in its window.
    mutating func changed(_ spots: [NSRect], in view: NSView) -> Bool {
        let now = [view.convert(view.visibleRect.intersection(view.bounds), to: nil)] + spots
        guard now != last else { return false }
        last = now
        if CursorDebug.active { FileHandle.standardError.write("cursor: rects changed in \(type(of: view))\n".data(using: .utf8)!) }
        return true
    }

    mutating func forget() { last = nil }
}

// MARK: A page drawn by hand

/// A flipped view drawn in one pass that also lays it out: `render()` draws (or, while `measuring`, only works out
/// how tall it is), and registers clickable spots as it goes. Hover and clicks are handled here.
class PageCanvas: NSView {
    /// Solanum's one corner radius, the same as its panes' cards (Cards.radius): every surface an extension page draws
    /// (cards, rows, panels, forms, buttons, fields) uses it. Only circles, pills, checkboxes and icons differ.
    static let radius: CGFloat = Cards.radius
    struct Hit {
        let rect: NSRect
        let id: String
        let action: () -> Void
    }

    private(set) var hits: [Hit] = []
    /// Lets go of what its spots do, which often holds the view it's in (a sheet that's closed).
    func dropHits() { hits = [] }
    var hover: String? { didSet { if hover != oldValue { needsDisplay = true } } }
    private var pressed: String?
    /// True while only measuring: nothing is drawn.
    private(set) var measuring = false
    /// The part being redrawn (everything, outside a draw).
    private(set) var dirty: NSRect = .infinite
    private var imageObserver: NSObjectProtocol?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        imageObserver = NotificationCenter.default.addObserver(forName: .solanumRemoteImageLoaded, object: nil, queue: .main) { [weak self] _ in
            self?.needsDisplay = true
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { imageObserver.map(NotificationCenter.default.removeObserver) }

    /// Draws everything (or measures it), top to bottom; the height used.
    func render() -> CGFloat { 0 }

    /// The height `render()` needs at the current width.
    func measure() -> CGFloat {
        // The spots stay as last drawn: measuring adds none, and clearing them left nothing to hover or click until the
        // next draw (the files-changed panel measures itself every layout, without redrawing).
        measuring = true
        let h = render()
        measuring = false
        return h
    }

    override func draw(_ dirtyRect: NSRect) {
        hits = []
        dirty = dirtyRect
        _ = render()
        dirty = .infinite
        if usesCursorRects, cursorSpots.changed(hits.map(\.rect) + extraCursorRects().map(\.0), in: self) { window?.invalidateCursorRects(for: self) }
    }

    private var cursorSpots = CursorSpots()

    override func viewDidUnhide() {
        super.viewDidUnhide()
        cursorSpots.forget()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        cursorSpots.forget()
    }

    /// The pointer's shape from cursor rects, which AppKit keeps to by itself (a hand on each spot, an arrow elsewhere),
    /// not only from mouse-moved events: for a canvas over the terminal (the files-changed pill and panel), which may
    /// come up under a pointer that hasn't moved, among views that set the pointer their own way.
    var usesCursorRects = false

    /// Spots with a pointer of their own besides the ones that take a click (an I-beam over text that can be selected),
    /// for the cursor rects.
    func extraCursorRects() -> [(NSRect, NSCursor)] { [] }

    override func resetCursorRects() {
        guard usesCursorRects else { return super.resetCursorRects() }
        // None may overlap: where two cursor rects do, AppKit doesn't say which wins, and the pointer flickered between
        // them as it moved (a hand and an arrow, all over the pill). So the hands, then the canvas's own (less the hands),
        // then the arrow over what's left.
        // Within its bounds: where nothing above it clips, its visible rect runs on past them (over the whole window,
        // for the edge strip), and an arrow there fought the pointer of whatever was under it (a web page's hand).
        let shown = visibleRect.intersection(bounds)
        let hands = hits.map { $0.rect.intersection(shown) }.filter { !$0.isEmpty }
        var claimed = hands.map { ($0, NSCursor.pointingHand) }
        for (r, c) in extraCursorRects() {
            claimed += Self.subtract(hands, from: r.intersection(shown)).map { ($0, c) }
        }
        for piece in Self.subtract(claimed.map(\.0), from: shown) { addCursorRect(piece, cursor: .arrow) }
        // Hands overlapping hands (a button on its row) show the same pointer either way.
        for (r, c) in claimed { addCursorRect(r, cursor: c) }
    }

    /// `r` less `cuts`, as rectangles that don't overlap them (or each other).
    static func subtract(_ cuts: [NSRect], from r: NSRect) -> [NSRect] {
        guard !r.isEmpty else { return [] }
        var pieces = [r]
        for c in cuts where !c.isEmpty {
            pieces = pieces.flatMap { p -> [NSRect] in
                let i = p.intersection(c)
                guard !i.isEmpty else { return [p] }
                var out: [NSRect] = []
                if i.minY > p.minY { out.append(NSRect(x: p.minX, y: p.minY, width: p.width, height: i.minY - p.minY)) }
                if i.maxY < p.maxY { out.append(NSRect(x: p.minX, y: i.maxY, width: p.width, height: p.maxY - i.maxY)) }
                if i.minX > p.minX { out.append(NSRect(x: p.minX, y: i.minY, width: i.minX - p.minX, height: i.height)) }
                if i.maxX < p.maxX { out.append(NSRect(x: i.maxX, y: i.minY, width: p.maxX - i.maxX, height: i.height)) }
                return out
            }
        }
        return pieces
    }

    /// The pointer's move, from the window when this canvas's own tracking may not have caught up (see
    /// PromptChangesController).
    func pointerMoved(to windowPoint: NSPoint) { pointer(at: windowPoint) }

    /// Whether `r` needs drawing now (it's being drawn, not measured, and it's in the part being redrawn).
    func visible(_ r: NSRect) -> Bool { !measuring && r.intersects(dirty) }

    func hit(_ rect: NSRect, _ id: String, _ action: @escaping () -> Void) {
        guard !measuring else { return }
        hits.append(Hit(rect: rect, id: id, action: action))
    }

    private func hitAt(_ e: NSEvent) -> Hit? {
        let p = convert(e.locationInWindow, from: nil)
        return hits.last { $0.rect.contains(p) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // Cursor updates too: over the terminal (the files-changed panel), it hands the pointer to what's on top of it.
        trackPointer([.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow])
    }

    override func mouseMoved(with e: NSEvent) { pointer(at: e.locationInWindow) }

    override func cursorUpdate(with e: NSEvent) { pointer(at: e.locationInWindow) }

    /// What's under the pointer, looked at again where it is now (after this view's appeared or grown under it, with
    /// no move to say so): hover, the pointer's shape and the tooltip.
    func refreshPointer() {
        guard let w = window else { return }
        updateTrackingAreas()
        pointer(at: w.mouseLocationOutsideOfEventStream)
    }

    /// The tooltip for a spot, by its id (none, unless a canvas says).
    func tip(for id: String) -> String? { nil }

    /// The pointer's shape at `p` (in this view) where there's no spot: an arrow, unless a canvas says (an I-beam over
    /// text that can be selected).
    func cursor(at p: NSPoint) -> NSCursor? { nil }

    private func pointer(at windowPoint: NSPoint) {
        // Tracking areas fire under whatever covers this view (the ticket panel over the board, a form over the page):
        // only the view a click would reach shows hover and sets the pointer.
        guard isTopmost(at: windowPoint) else { hover = nil; toolTip = nil; return }
        let p = convert(windowPoint, from: nil)
        let h = hits.last { $0.rect.contains(p) }
        hover = h?.id
        toolTip = h.flatMap { tip(for: $0.id) }
        (h == nil ? cursor(at: p) ?? .arrow : NSCursor.pointingHand).set()
    }

    override func mouseExited(with e: NSEvent) {
        hover = nil
        if isTopmost(at: e.locationInWindow) { NSCursor.arrow.set() }
    }

    /// Whether a click at `p` (in window coordinates) would come to this view (or something in it).
    private func isTopmost(at p: NSPoint) -> Bool {
        guard let root = window?.contentView?.superview ?? window?.contentView,
              let v = root.hitTest(root.convert(p, from: nil)) else { return true }
        return v === self || v.isDescendant(of: self)
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        pressed = hitAt(e)?.id
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        defer { pressed = nil; needsDisplay = true }
        guard let h = hitAt(e), h.id == pressed else { return }
        h.action()
    }

    func isPressed(_ id: String) -> Bool { pressed == id && hover == id }

    // MARK: Drawing helpers

    static let diffLineH: CGFloat = 18
    static let diffFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)

    /// A file's diff, line by line: old and new line numbers, then the text on its color (green added, red removed,
    /// the hunk's header tinted). `after` draws what goes under a line (a comment on it), given where the text starts,
    /// and says where it ended. With `scrollX` (nil cuts long lines off with …), the lines' text is whole, moved that
    /// far left and kept within its column (the numbers stay). The height used.
    @discardableResult
    func diffLines(_ f: DiffFile, x: CGFloat, y y0: CGFloat, width: CGFloat, scrollX: CGFloat? = nil,
                   after: ((DiffFile.Line, CGFloat, CGFloat) -> CGFloat)? = nil) -> CGFloat {
        let lineH = Self.diffLineH, mono = Self.diffFont
        // Room for the numbers the file goes up to.
        let biggest = f.lines.compactMap { max($0.old ?? 0, $0.new ?? 0) }.max() ?? 0
        let numW = max(28, PageCanvas.textWidth(String(biggest), mono) + 10)
        let textX = x + numW * 2 + 12
        var y = y0
        for l in f.lines {
            let r = NSRect(x: x, y: y, width: width, height: lineH)
            if visible(r) {
                switch l.kind {
                case .added: fill(r, th.green.withAlphaComponent(th.isDark ? 0.16 : 0.14))
                case .removed: fill(r, th.red.withAlphaComponent(th.isDark ? 0.16 : 0.12))
                case .hunk: fill(r, th.accent.withAlphaComponent(0.08))
                default: break
                }
                if l.kind == .hunk {
                    text(l.text, mono, th.dimText, x: x + numW * 2 + 10, y: y + 1, width: width - numW * 2 - 14)
                } else {
                    if let o = l.old { text("\(o)", mono, th.dimText.withAlphaComponent(0.6), x: x, y: y + 1, width: numW - 6, align: .right) }
                    if let n = l.new { text("\(n)", mono, th.dimText.withAlphaComponent(0.6), x: x + numW, y: y + 1, width: numW - 6, align: .right) }
                    let mark = l.kind == .added ? "+" : l.kind == .removed ? "−" : " "
                    text(mark, mono, l.kind == .added ? th.green : l.kind == .removed ? th.red : th.dimText, x: x + numW * 2, y: y + 1, width: 10)
                    let s = l.text.replacingOccurrences(of: "\t", with: "    "), color = l.kind == .note ? th.dimText : th.foreground
                    if let dx = scrollX, let ctx = NSGraphicsContext.current?.cgContext {
                        ctx.saveGState()
                        ctx.clip(to: NSRect(x: textX, y: y, width: max(0, width - (textX - x) - 4), height: lineH))
                        text(s, mono, color, x: textX - dx, y: y + 1, width: Self.textWidth(s, mono) + 2)
                        ctx.restoreGState()
                    } else {
                        text(s, mono, color, x: textX, y: y + 1, width: width - (textX - x) - 4)
                    }
                }
            }
            y += lineH
            if let after { y = after(l, y, textX - (scrollX ?? 0)) }
        }
        return y
    }

    /// How far a diff drawn by `diffLines` at `width` can scroll sideways: its widest line past its text column.
    static func diffScrollWidth(_ f: DiffFile, width: CGFloat) -> CGFloat {
        let biggest = f.lines.compactMap { max($0.old ?? 0, $0.new ?? 0) }.max() ?? 0
        let numW = max(28, textWidth(String(biggest), diffFont) + 10)
        let column = width - numW * 2 - 12 - 4
        // The longest lines by characters, measured (a monospaced font, but wide characters are wider).
        let long = f.lines.filter { $0.kind != .hunk }.map { $0.text.replacingOccurrences(of: "\t", with: "    ") }
            .sorted { $0.count > $1.count }.prefix(8)
        let widest = long.map { textWidth($0, diffFont) }.max() ?? 0
        return max(0, widest + 12 - column)
    }

    var th: Theme { Config.shared.theme }

    static func para(_ align: NSTextAlignment = .left, _ mode: NSLineBreakMode = .byTruncatingTail) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.alignment = align
        p.lineBreakMode = mode
        return p
    }

    /// One line, cut off with … to fit `width`; returns the width it took.
    @discardableResult
    func text(_ s: String, _ font: NSFont, _ color: NSColor, x: CGFloat, y: CGFloat, width: CGFloat, align: NSTextAlignment = .left) -> CGFloat {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: Self.para(align)]
        let w = min(width, Self.textWidth(s, font))
        let h = ceil(font.ascender - font.descender + font.leading) + 1
        let r = NSRect(x: x, y: y, width: max(0, width), height: h)
        if visible(r) { (s as NSString).draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs) }
        return w
    }

    /// Wrapped to `width`; returns the height it took.
    @discardableResult
    func paragraph(_ s: String, _ font: NSFont, _ color: NSColor, x: CGFloat, y: CGFloat, width: CGFloat, maxLines: Int = 0, align: NSTextAlignment = .left) -> CGFloat {
        let p = NSMutableParagraphStyle()
        p.alignment = align
        p.lineBreakMode = .byWordWrapping
        p.lineSpacing = 2
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: p]
        var bound = (s as NSString).boundingRect(with: NSSize(width: max(1, width), height: .greatestFiniteMagnitude),
                                                 options: [.usesLineFragmentOrigin], attributes: attrs)
        if maxLines > 0 { bound.size.height = min(bound.height, CGFloat(maxLines) * (font.ascender - font.descender + font.leading + 2)) }
        let r = NSRect(x: x, y: y, width: width, height: ceil(bound.height))
        if visible(r) { (s as NSString).draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs) }
        return ceil(bound.height)
    }

    /// Measured once for each string and font (text() asks for every string it draws, every pass).
    static func textWidth(_ s: String, _ font: NSFont) -> CGFloat {
        let key = WidthKey(s: s, font: font)
        if let w = widths[key] { return w }
        let w = ceil((s as NSString).size(withAttributes: [.font: font]).width)
        if widths.count > 20000 { widths = [:] }
        widths[key] = w
        return w
    }
    private struct WidthKey: Hashable { let s: String, font: NSFont }
    private static var widths: [WidthKey: CGFloat] = [:]

    func fill(_ r: NSRect, _ color: NSColor, radius: CGFloat = 0) {
        guard visible(r) else { return }
        color.setFill()
        (radius > 0 ? NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius) : NSBezierPath(rect: r)).fill()
    }

    func stroke(_ r: NSRect, _ color: NSColor, radius: CGFloat = 0, width: CGFloat = 1) {
        guard visible(r.insetBy(dx: -1, dy: -1)) else { return }
        color.setStroke()
        let path = NSBezierPath(roundedRect: pixelAligned(r).insetBy(dx: width / 2, dy: width / 2), xRadius: radius, yRadius: radius)
        path.lineWidth = width
        path.stroke()
    }

    func line(_ y: CGFloat, from x0: CGFloat, to x1: CGFloat, _ color: NSColor? = nil) {
        fill(NSRect(x: x0, y: y, width: x1 - x0, height: 1), color ?? th.border)
    }

    /// A rounded label: returns its width.
    @discardableResult
    func pill(_ s: String, x: CGFloat, y: CGFloat, height: CGFloat = 18, color: NSColor, filled: Bool = false,
              font: NSFont = .systemFont(ofSize: 10, weight: .bold), minWidth: CGFloat = 0, rightAligned: Bool = false) -> CGFloat {
        let w = max(minWidth, Self.textWidth(s, font) + 12)
        let r = NSRect(x: rightAligned ? x - w : x, y: y, width: w, height: height)
        fill(r, filled ? color : color.withAlphaComponent(th.isDark ? 0.20 : 0.14), radius: height / 2)
        let tc: NSColor = filled ? (color.luminance > 0.6 ? .black : .white) : (th.isDark ? color : color.mix(.black, 0.3))
        text(s, font, tc, x: r.minX, y: r.minY + (height - (font.ascender - font.descender)) / 2 - 1, width: w, align: .center)
        return w
    }

    /// A picture clipped to a circle (or rounded square), over a disc in case it's missing or see-through; `initials`
    /// show while it loads. With a person's `colorKey` (`JiraUser.colorKey`), the disc behind their initials is in
    /// their own color, the same wherever and whenever they're drawn (`AvatarColor`).
    func avatar(_ url: URL?, _ r: NSRect, initials: String = "", square: Bool = false, fit: Bool = false, bg: NSColor? = nil,
                colorKey: String? = nil) {
        guard visible(r) else { return }
        let path = square ? NSBezierPath(roundedRect: r, xRadius: r.width * 0.22, yRadius: r.width * 0.22) : NSBezierPath(ovalIn: r)
        let img = RemoteImages.shared.image(url)
        let own = img == nil ? colorKey.map { Self.personColor($0) } : nil
        (own ?? bg ?? th.foreground.withAlphaComponent(th.isDark ? 0.10 : 0.08)).setFill()
        path.fill()
        if let img {
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            let s = img.size
            if fit {
                let inset = r.insetBy(dx: r.width * 0.1, dy: r.height * 0.1)
                img.draw(in: inset, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else if s.width > 0, s.height > 0 {
                // Fill the circle, keeping the top (faces are near the top of a headshot).
                let scale = max(r.width / s.width, r.height / s.height)
                let w = s.width * scale, h = s.height * scale
                img.draw(in: NSRect(x: r.midX - w / 2, y: r.minY, width: w, height: h), from: .zero, operation: .sourceOver,
                         fraction: 1, respectFlipped: true, hints: nil)
            }
            NSGraphicsContext.restoreGraphicsState()
        } else if !initials.isEmpty {
            let f = NSFont.systemFont(ofSize: max(9, r.height * 0.36), weight: .semibold)
            text(initials, f, own == nil ? th.dimText : .white, x: r.minX, y: r.midY - (f.ascender - f.descender) / 2 - 1, width: r.width, align: .center)
        }
    }

    /// The color `AvatarColor` gives the person `key` names.
    static func personColor(_ key: String) -> NSColor {
        let v = AvatarColor.rgb(for: key)
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    static func initials(_ name: String) -> String {
        let parts = name.split(separator: " ").prefix(2)
        return parts.compactMap { $0.first.map(String.init) }.joined().uppercased()
    }

    func symbol(_ name: String, _ r: NSRect, _ color: NSColor, size: CGFloat = 12, weight: NSFont.Weight = .medium) {
        guard visible(r) else { return }
        guard let img = Self.symbolImage(name, color, size: size, weight: weight) else { return }
        let s = img.size
        img.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height), from: .zero,
                 operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// Made once for each name, color, size and weight: making it took longer than drawing it, on every pass.
    private struct SymbolKey: Hashable { let name: String, color: NSColor, size: CGFloat, weight: CGFloat }
    private static var symbols: [SymbolKey: NSImage] = [:]
    static func symbolImage(_ name: String, _ color: NSColor, size: CGFloat, weight: NSFont.Weight) -> NSImage? {
        let key = SymbolKey(name: name, color: color, size: size, weight: weight.rawValue)
        if let img = symbols[key] { return img }
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight).applying(.init(paletteColors: [color]))
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return nil }
        if symbols.count > 500 { symbols = [:] }
        symbols[key] = img
        return img
    }

    enum ButtonStyle { case primary, secondary, plain, danger }

    /// A button; returns its width. `x` is its right edge when `rightAligned`.
    @discardableResult
    func button(_ title: String, id: String, x: CGFloat, y: CGFloat, height: CGFloat = 28, symbol sym: String? = nil,
                style: ButtonStyle = .secondary, rightAligned: Bool = false, enabled: Bool = true, action: @escaping () -> Void) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let w = title.isEmpty ? height : Self.textWidth(title, font) + (sym == nil ? 24 : 40)
        let r = NSRect(x: rightAligned ? x - w : x, y: y, width: w, height: height)
        let hot = hover == id && enabled, down = isPressed(id)
        let fg: NSColor
        switch style {
        case .primary:
            fill(r, th.accent.withAlphaComponent(enabled ? (down ? 0.75 : hot ? 0.9 : 1) : 0.4), radius: PageCanvas.radius)
            fg = th.accent.luminance > 0.55 ? NSColor.black.withAlphaComponent(0.85) : .white
        case .secondary:
            fill(r, th.foreground.withAlphaComponent(down ? 0.16 : hot ? 0.12 : 0.07), radius: PageCanvas.radius)
            stroke(r, th.border, radius: PageCanvas.radius)
            fg = enabled ? th.foreground : th.dimText
        case .plain:
            if hot { fill(r, th.foreground.withAlphaComponent(down ? 0.12 : 0.07), radius: PageCanvas.radius) }
            fg = enabled ? th.accent : th.dimText
        case .danger:
            fill(r, th.red.withAlphaComponent(down ? 0.3 : hot ? 0.22 : 0.14), radius: PageCanvas.radius)
            fg = th.isDark ? th.red : th.red.mix(.black, 0.25)
        }
        var tx = r.minX + 12
        if let sym {
            // Alone, it's centered.
            let sr = title.isEmpty ? NSRect(x: r.minX, y: r.minY, width: r.width, height: height) : NSRect(x: tx, y: r.minY, width: 14, height: height)
            symbol(sym, sr, fg, size: 11.5, weight: .semibold)
            tx += 18
        }
        if !title.isEmpty { text(title, font, fg, x: tx, y: r.minY + (height - 15) / 2, width: r.maxX - tx - 8) }
        if enabled { hit(r, id, action) }
        return w
    }

    /// "5m ago", "3h ago", "Tue".
    static func ago(_ d: Date) -> String {
        let s = -d.timeIntervalSinceNow
        if s < 60 { return "just now" }
        if s < 3600 { return "\(Int(s / 60))m ago" }
        if s < 86_400 { return "\(Int(s / 3600))h ago" }
        if s < 7 * 86_400 { return "\(Int(s / 86_400))d ago" }
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f.string(from: d)
    }
}

/// A canvas in a scroll view, sized to what it draws.
final class CanvasScroll: NSScrollView {
    let canvas: PageCanvas

    init(_ canvas: PageCanvas) {
        self.canvas = canvas
        super.init(frame: .zero)
        documentView = canvas
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Re-measures the canvas (after its content or width changed).
    func refit() {
        let w = contentView.bounds.width
        guard w > 0 else { return }
        canvas.frame.size.width = w
        let h = max(canvas.measure(), contentView.bounds.height)
        canvas.frame = NSRect(x: 0, y: 0, width: w, height: h)
        canvas.needsDisplay = true
    }

    override func layout() {
        super.layout()
        if abs(canvas.frame.width - contentView.bounds.width) > 0.5 || canvas.frame.height < contentView.bounds.height { refit() }
    }

    func scrollToTop() { contentView.scroll(to: .zero); reflectScrolledClipView(contentView) }
}

// MARK: The marketplace

final class ExtensionsPageView: NSView, ExtensionPage {
    private let scroll: CanvasScroll
    private let canvas = MarketplaceCanvas()
    private var observer: NSObjectProtocol?

    var subtitle: String { "Solanum Extensions · add pages to Solanum and tools to Claude Code" }
    var onSubtitleChanged: (() -> Void)?

    override init(frame: NSRect) {
        scroll = CanvasScroll(canvas)
        super.init(frame: frame)
        addSubview(scroll)
        canvas.onChange = { [weak self] in self?.scroll.refit() }
        observer = NotificationCenter.default.addObserver(forName: .solanumExtensionsChanged, object: nil, queue: .main) { [weak self] _ in
            self?.canvas.refreshStatus()
        }
        canvas.refreshStatus()
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { observer.map(NotificationCenter.default.removeObserver) }

    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        scroll.frame = bounds
        scroll.refit()
    }

    func applyTheme() { scroll.refit() }
    var focusView: NSView { canvas }
}

final class MarketplaceCanvas: PageCanvas {
    var onChange: (() -> Void)?
    private var selected = Extensions.catalog.first?.id ?? ""
    /// Extensions, or the themes people share (ThemeMarket.swift).
    static var showThemes = false
    /// An extension to show, the next time the page draws.
    static var showExtension: String?
    private var themesShown = MarketplaceCanvas.showThemes
    private var themesLoaded = false
    private var mcp: [String: ClaudeMCP.Status] = [:]
    private var busy: Set<String> = []
    private var messages: [String: (String, Bool)] = [:]

    func refreshStatus() {
        for ext in Extensions.catalog {
            guard let server = ext.mcpServer else { continue }
            ClaudeMCP.status(server) { [weak self] s in
                self?.mcp[ext.id] = s
                self?.onChange?()
            }
        }
        onChange?()
    }

    private func install(_ ext: SolanumExtension) {
        busy.insert(ext.id)
        messages[ext.id] = nil
        onChange?()
        Extensions.install(ext.id) { [weak self] outcome in
            guard let self else { return }
            self.busy.remove(ext.id)
            switch outcome {
            case .ok: self.messages[ext.id] = ("Installed. Claude Code has its tools in new Claude sessions (restart a running one, or run /mcp).", true)
            case .skipped: self.messages[ext.id] = ("Installed (headless: Claude Code left alone).", true)
            case .failed(let m): self.messages[ext.id] = ("Installed, but couldn't add its tools to Claude Code: \(m) Run the command below in a terminal.", false)
            }
            self.refreshStatus()
        }
    }

    private func uninstall(_ ext: SolanumExtension) {
        busy.insert(ext.id)
        messages[ext.id] = nil
        onChange?()
        Extensions.uninstall(ext.id) { [weak self] outcome in
            guard let self else { return }
            self.busy.remove(ext.id)
            if case .failed(let m) = outcome { self.messages[ext.id] = ("Uninstalled; Claude Code still lists its tools: \(m)", false) }
            self.refreshStatus()
        }
    }

    private func reRegister(_ ext: SolanumExtension) {
        guard let server = ext.mcpServer else { return }
        busy.insert(ext.id)
        onChange?()
        ClaudeMCP.register(server) { [weak self] outcome in
            self?.busy.remove(ext.id)
            if case .failed(let m) = outcome { self?.messages[ext.id] = ("Couldn't add its tools to Claude Code: \(m)", false) }
            else { self?.messages[ext.id] = ("Added to Claude Code. New Claude sessions have its tools.", true) }
            self?.refreshStatus()
        }
    }

    override func render() -> CGFloat {
        let pad: CGFloat = 24
        let w = bounds.width
        var y: CGFloat = 22
        // Title, and the switch between extensions and themes.
        if MarketplaceCanvas.showThemes != themesShown, MarketplaceCanvas.showThemes { themesShown = true }
        MarketplaceCanvas.showThemes = false
        if let ext = MarketplaceCanvas.showExtension, Extensions.find(ext) != nil {
            selected = ext
            themesShown = false
            MarketplaceCanvas.showExtension = nil
        }
        text(themesShown ? "Themes" : "Extensions", .systemFont(ofSize: 22, weight: .bold), th.foreground, x: pad, y: y, width: w - pad * 2 - 220)
        var sx = w - pad
        for (title, themes) in [("Themes", true), ("Extensions", false)] {
            let on = themesShown == themes
            sx -= button(title, id: "tab." + title, x: sx, y: y, height: 28, style: on ? .primary : .secondary, rightAligned: true) { [weak self] in
                guard let self else { return }
                self.themesShown = themes
                if themes {
                    ThemeMarket.shared.onChange = { [weak self] in self?.onChange?(); self?.needsDisplay = true }
                    ThemeMarket.shared.load(force: true)
                }
                self.onChange?()
            } + 8
        }
        y += 32
        if themesShown {
            ThemeMarket.shared.onChange = { [weak self] in self?.onChange?(); self?.needsDisplay = true }
            // Read again each time the page opens on it (themes are added all the time).
            if ThemeMarket.shared.state == .idle || !themesLoaded {
                themesLoaded = true
                DispatchQueue.main.async { ThemeMarket.shared.load(force: true) }
            }
            if ThemeMarket.shared.state != .loading {
                button("Refresh", id: "themes.refresh", x: w - pad, y: y + 2, height: 24, symbol: "arrow.clockwise", style: .plain, rightAligned: true) {
                    ThemeMarket.shared.load(force: true)
                }
            }
            y += paragraph("Themes people have shared. Install one and it's with your others, on the Mac and on Windows alike. To share one of yours, open Settings › Themes and choose Share Theme…",
                           .systemFont(ofSize: 12.5), th.dimText, x: pad, y: y, width: min(720, w - pad * 2 - 110))
            y += 20
            return renderThemes(x: pad, y: y, width: w - pad * 2) + 30
        }
        y += paragraph("Add features to Solanum. An extension can bring its own page (beside your terminal, like Git Graph) and give Claude Code new tools through an MCP server that Solanum runs itself.",
                       .systemFont(ofSize: 12.5), th.dimText, x: pad, y: y, width: min(720, w - pad * 2))
        y += 22

        let wide = w >= 860
        let listW = wide ? 320 : w - pad * 2
        let installed = Extensions.catalog.filter { Extensions.isInstalled($0.id) }
        let available = Extensions.catalog.filter { !Extensions.isInstalled($0.id) }
        var ly = y
        func section(_ title: String, _ list: [SolanumExtension]) {
            text(title.uppercased(), .systemFont(ofSize: 10.5, weight: .bold), th.dimText, x: pad, y: ly, width: listW)
            text("\(list.count)", .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium), th.dimText.withAlphaComponent(0.7),
                 x: pad, y: ly, width: listW, align: .right)
            ly += 20
            if list.isEmpty {
                text(title == "Installed" ? "Nothing installed yet." : "You have everything.", .systemFont(ofSize: 12), th.dimText, x: pad, y: ly, width: listW)
                ly += 28
            }
            for ext in list { ly = card(ext, x: pad, y: ly, width: listW) + 8 }
            ly += 10
        }
        section("Installed", installed)
        section("Marketplace", available)

        var dy = y
        if let ext = Extensions.find(selected) {
            if wide {
                dy = detail(ext, x: pad + listW + 24, y: y, width: w - (pad + listW + 24) - pad)
            } else {
                line(ly, from: pad, to: w - pad)
                dy = detail(ext, x: pad, y: ly + 18, width: w - pad * 2)
            }
        }
        return max(ly, dy) + 30
    }

    /// A row in the list: icon, name, publisher, summary and a button.
    private func card(_ ext: SolanumExtension, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        let h: CGFloat = 78
        let r = NSRect(x: x, y: y, width: width, height: h)
        let sel = ext.id == selected
        fill(r, sel ? th.accent.withAlphaComponent(0.12) : hover == "card." + ext.id ? th.foreground.withAlphaComponent(0.05) : th.surface.withAlphaComponent(0.5), radius: PageCanvas.radius)
        if sel { stroke(r, th.accent.withAlphaComponent(0.5), radius: PageCanvas.radius) }
        hit(r, "card." + ext.id) { [weak self] in self?.selected = ext.id; self?.onChange?() }
        let icon = NSRect(x: x + 12, y: y + 14, width: 46, height: 46)
        if visible(icon) { ext.drawIcon(icon) }
        let tx = icon.maxX + 12, tw = r.maxX - tx - 12
        let installed = Extensions.isInstalled(ext.id)
        // Room at the right for Install, or for the pin and Installed.
        text(ext.name, .systemFont(ofSize: 13, weight: .semibold), th.foreground, x: tx, y: y + 12, width: tw - (installed ? 100 : 70))
        text("\(ext.publisher) · v\(ext.version)", .systemFont(ofSize: 11), th.dimText, x: tx, y: y + 30, width: tw)
        text(ext.summary, .systemFont(ofSize: 11.5), th.foreground.withAlphaComponent(0.8), x: tx, y: y + 48, width: tw)
        if busy.contains(ext.id) {
            text("Working…", .systemFont(ofSize: 11, weight: .medium), th.dimText, x: r.maxX - 90, y: y + 12, width: 78, align: .right)
        } else if !installed {
            button("Install", id: "install." + ext.id, x: r.maxX - 10, y: y + 9, height: 22, style: .primary, rightAligned: true) { [weak self] in self?.install(ext) }
        } else {
            let pw = pill("Installed", x: r.maxX - 10, y: y + 11, color: th.green, rightAligned: true)
            pinToggle(ext, right: r.maxX - 10 - pw - 6, y: y + 8)
        }
        return y + h
    }

    /// An installed extension's pin, just left of its Installed mark (`right` its right edge): filled in the accent
    /// while its icon is on the edge strip, a click pinning or unpinning it.
    private func pinToggle(_ ext: SolanumExtension, right: CGFloat, y: CGFloat) {
        let id = "pin." + ext.id, pinned = Extensions.isPinned(ext.id)
        let r = NSRect(x: right - 24, y: y, width: 24, height: 24)
        if pinned || hover == id {
            fill(r, (pinned ? th.accent : th.foreground).withAlphaComponent(isPressed(id) ? 0.28 : hover == id ? 0.2 : 0.14), radius: 6)
        }
        symbol(pinned ? "pin.fill" : "pin", r, pinned ? th.accent : th.dimText, size: 11, weight: .semibold)
        hit(r, id) { Extensions.setPinned(ext.id, !pinned) }
    }

    override func tip(for id: String) -> String? {
        guard id.hasPrefix("pin.") else { return nil }
        return Extensions.isPinned(String(id.dropFirst(4))) ? "Unpin from Edge Strip" : "Pin to Edge Strip"
    }

    private func detail(_ ext: SolanumExtension, x: CGFloat, y y0: CGFloat, width: CGFloat) -> CGFloat {
        var y = y0
        let r = NSRect(x: x, y: y, width: width, height: 0)
        let icon = NSRect(x: x, y: y, width: 84, height: 84)
        if visible(icon) { ext.drawIcon(icon) }
        let tx = icon.maxX + 18, tw = r.maxX - tx
        text(ext.name, .systemFont(ofSize: 20, weight: .bold), th.foreground, x: tx, y: y + 2, width: tw)
        var px = tx
        px += pill(ext.publisher, x: px, y: y + 32, color: th.accent) + 6
        px += pill("v" + ext.version, x: px, y: y + 32, color: th.foreground) + 6
        for c in ext.categories { px += pill(c, x: px, y: y + 32, color: th.ansi[4]) + 6 }
        let installed = Extensions.isInstalled(ext.id)
        var bx = tx
        let by = y + 58
        if busy.contains(ext.id) {
            text("Working…", .systemFont(ofSize: 12, weight: .medium), th.dimText, x: bx, y: by + 6, width: 200)
        } else if installed {
            bx += button("Open \(ext.pageTitle)", id: "open." + ext.id, x: bx, y: by, symbol: "rectangle.portrait.and.arrow.right", style: .primary) { [weak self] in
                guard let self else { return }
                var v: NSView? = self
                while let cur = v, !(cur is EditorAreaView) { v = cur.superview }
                Extensions.showPage(ext.id, in: (v as? EditorAreaView)?.tab)
            } + 8
            let pinned = Extensions.isPinned(ext.id)
            bx += button(pinned ? "Unpin from Edge Strip" : "Pin to Edge Strip", id: "pin2." + ext.id, x: bx, y: by,
                         symbol: pinned ? "pin.slash" : "pin") { Extensions.setPinned(ext.id, !pinned) } + 8
            bx += button("Uninstall", id: "uninstall." + ext.id, x: bx, y: by, style: .danger) { [weak self] in self?.uninstall(ext) } + 8
        } else {
            bx += button("Install", id: "install2." + ext.id, x: bx, y: by, symbol: "arrow.down.circle", style: .primary) { [weak self] in self?.install(ext) } + 8
        }
        y += 100

        if let (msg, good) = messages[ext.id] {
            let mh = paragraphHeight(msg, width: width - 44)
            let box = NSRect(x: x, y: y, width: width, height: mh + 20)
            fill(box, (good ? th.green : th.red).withAlphaComponent(0.12), radius: PageCanvas.radius)
            symbol(good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill", NSRect(x: x + 8, y: y + 10, width: 16, height: 16), good ? th.green : th.red)
            paragraph(msg, .systemFont(ofSize: 12), th.foreground, x: x + 30, y: y + 10, width: width - 44)
            y += mh + 32
        }

        y += paragraph(ext.summary, .systemFont(ofSize: 13), th.foreground, x: x, y: y, width: width) + 18

        // Claude Code
        if let server = ext.mcpServer {
            text("CLAUDE CODE", .systemFont(ofSize: 10.5, weight: .bold), th.dimText, x: x, y: y, width: width)
            y += 20
            let box = NSRect(x: x, y: y, width: width, height: 0)
            var by = y + 12
            let status = mcp[ext.id] ?? .unknown
            let (sym, color, line): (String, NSColor, String) = {
                switch status {
                case .registered: return ("checkmark.seal.fill", th.green, "Its MCP server “\(server)” is registered with Claude Code (user scope): every Claude session can use its tools.")
                case .other(let c): return ("exclamationmark.triangle.fill", th.yellow, "Claude Code has a server named “\(server)” that runs something else (\(c)).")
                case .missing: return installed ? ("exclamationmark.triangle.fill", th.yellow, "Not registered with Claude Code yet, so Claude can't use its tools.")
                                                : ("circle.dashed", th.dimText, "Installing registers its MCP server “\(server)” with Claude Code.")
                case .unknown: return ("questionmark.circle", th.dimText, "Couldn't read Claude Code's settings (~/.claude.json). Installing registers it with the claude command.")
                }
            }()
            let lh = paragraphHeight(line, width: width - 60)
            let boxH = 12 + max(18, lh) + 12 + 22 + 12 + (installed && status != .registered ? 34 : 0)
            fill(NSRect(x: box.minX, y: y, width: width, height: boxH), th.surface.withAlphaComponent(0.6), radius: PageCanvas.radius)
            symbol(sym, NSRect(x: x + 12, y: by, width: 18, height: 18), color, size: 14)
            paragraph(line, .systemFont(ofSize: 12), th.foreground, x: x + 40, y: by, width: width - 60)
            by += max(18, lh) + 12
            let cmd = ClaudeMCP.command(for: server)
            let cr = NSRect(x: x + 12, y: by, width: width - 24, height: 22)
            fill(cr, th.background.withAlphaComponent(0.7), radius: 5)
            text(cmd, .monospacedSystemFont(ofSize: 10.5, weight: .regular), th.dimText, x: cr.minX + 8, y: cr.minY + 4, width: cr.width - 60)
            button("", id: "copy." + ext.id, x: cr.maxX - 2, y: cr.minY, height: 22, symbol: "doc.on.doc", style: .plain, rightAligned: true) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(cmd, forType: .string)
            }
            by += 34
            if installed && status != .registered && !busy.contains(ext.id) {
                button("Add to Claude Code", id: "register." + ext.id, x: x + 12, y: by - 2, height: 26, symbol: "plus.circle", style: .secondary) { [weak self] in self?.reRegister(ext) }
            }
            y += boxH + 18
        }

        text("FEATURES", .systemFont(ofSize: 10.5, weight: .bold), th.dimText, x: x, y: y, width: width)
        y += 22
        for f in ext.features {
            symbol("checkmark", NSRect(x: x, y: y, width: 14, height: 16), th.accent, size: 10, weight: .bold)
            y += paragraph(f, .systemFont(ofSize: 12.5), th.foreground, x: x + 22, y: y, width: width - 22) + 8
        }

        if !ext.tools.isEmpty {
            y += 12
            text("TOOLS FOR CLAUDE", .systemFont(ofSize: 10.5, weight: .bold), th.dimText, x: x, y: y, width: width)
            y += 22
            for (name, what) in ext.tools {
                text(name, .monospacedSystemFont(ofSize: 11.5, weight: .semibold), th.accent, x: x, y: y, width: 190)
                y += max(18, paragraph(what, .systemFont(ofSize: 12), th.dimText, x: x + 200, y: y, width: width - 200)) + 8
            }
        }
        if !ext.notes.isEmpty {
            y += 12
            text("GOOD TO KNOW", .systemFont(ofSize: 10.5, weight: .bold), th.dimText, x: x, y: y, width: width)
            y += 22
            for n in ext.notes {
                symbol("info.circle", NSRect(x: x, y: y, width: 14, height: 16), th.dimText, size: 11)
                y += paragraph(n, .systemFont(ofSize: 12), th.foreground.withAlphaComponent(0.85), x: x + 22, y: y, width: width - 22) + 8
            }
        }
        return y
    }

    private func paragraphHeight(_ s: String, width: CGFloat) -> CGFloat {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        p.lineSpacing = 2
        return ceil((s as NSString).boundingRect(with: NSSize(width: max(1, width), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin],
                                                 attributes: [.font: NSFont.systemFont(ofSize: 12), .paragraphStyle: p]).height)
    }
}
