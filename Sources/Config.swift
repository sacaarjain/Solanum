import AppKit

extension Notification.Name {
    static let solanumConfigChanged = Notification.Name("SolanumConfigChanged")
    static let solanumThemeWillChange = Notification.Name("SolanumThemeWillChange")
}

/// User preferences, persisted as `key = value` lines in ~/.config/solanum/config.
final class Config {
    static let shared = Config()

    /// A new theme is announced just before it's set (`.solanumThemeWillChange`), so windows can ease into it (see
    /// `WindowRootView.beginThemeFade`).
    var themeName = ThemeLibrary.defaultName {
        willSet {
            if newValue.caseInsensitiveCompare(themeName) != .orderedSame { NotificationCenter.default.post(name: .solanumThemeWillChange, object: nil) }
        }
    }
    var fontFamily = "System Mono"
    var fontSize: CGFloat = 13
    var lineHeight: CGFloat = 1.3
    /// The file editor's Tab: this many columns a level, and spaces rather than a tab character. Each file's own
    /// indentation wins over both when it has some (see `Indentation`).
    var editorTabSize = 4
    var editorInsertSpaces = true
    var opacity: CGFloat = 0.95
    var blur = true
    /// What a see-through background shows: "wallpaper" (the desktop's picture, drawn by Solanum, the same in front or
    /// not) or "windows" (whatever's behind the window). See `Backdrop`.
    var seeThrough = "windows"
    var cursorStyle = "bar"
    var cursorBlink = true
    var ligatures = true
    /// Which ⌥ keys act as Meta: both, left, right or off.
    var optionAsMeta = "both"
    /// A ring of the bell plays the system alert sound too (it always flashes the pane).
    var audibleBell = false
    var boldIsBright = false
    /// In ssh, after `sudo -i -u` (or su), have that shell report its folder and user (Follow This Shell's Folder).
    var followSudoShells = true
    /// On light themes, darken text too faint to read (colors programs chose for dark backgrounds).
    var minimumContrast = true
    var scrollback = 10_000
    var shell = ""
    var shellIntegration = true
    var notifyAfterSeconds: Double = 10
    var copyOnSelect = false
    var confirmQuit = true
    /// The theme's icon in the status bar, beside its name (a planet theme's planet, Solanum's flower, else a
    /// palette). Off: just the name.
    var themeIcon = true
    /// File and folder icons: "solanum", or the id of an installed VS Code icon theme (see IconPacks).
    var fileIcons = IconPacks.solanumID
    /// How long Keep Awake (⇧⌘A, or the status bar's cup) keeps the Mac awake.
    static let defaultKeepAwakeSeconds = 28800
    var keepAwakeOnLaunch = false
    var keepAwakeSeconds = Config.defaultKeepAwakeSeconds {
        didSet { keepAwakeSeconds = min(max(keepAwakeSeconds, 1), 31_536_000) }
    }

    /// 28800 as "8h", 5400 as "1h 30m", 90 as "1m 30s".
    static func shortDuration(_ seconds: Int) -> String {
        let parts = [(seconds / 3600, "h"), (seconds % 3600 / 60, "m"), (seconds % 60, "s")].filter { $0.0 > 0 }
        return parts.isEmpty ? "0s" : parts.map { "\($0.0)\($0.1)" }.joined(separator: " ")
    }

    var restoreSession = true
    /// Restoring a session continues the agents that were running in it.
    var continueAgents = true
    /// The diffs Claude Code prints under its edits are folded out of the terminal (the "files changed" pill shows them).
    var hideAgentEditDiffs = true
    /// Claude Code in a Solanum tab is reminded what's still open in "Needs you" (QuestionsHook): Solanum's alone.
    var remindOpenQuestions = true
    /// Over a pane running Claude Code, the pill saying what its latest prompt changed (and the chips on prompts' boxes).
    var showFilesChangedPill = true
    /// In each window's focused terminal, the pill saying how many agents run in Solanum, listing their tabs.
    var showAgentsPill = true
    /// Where those two pills go: "over" the terminal's top right, or "edge": a thin strip down the window's right edge
    /// (a dot per agent, a bar for the files changed), details on hover.
    var pillPlacement = "over"
    /// Clicking a file or page an agent opened (on the Agents side): "full", its tab; "split", beside the tab you're on.
    var agentFileClick = "full"
    var agentFilesInSplit: Bool { agentFileClick == "split" }
    var pillsOnEdge: Bool { pillPlacement == "edge" }
    /// Claude Code in a pane opens as a chat (drawn from its session) rather than its terminal; the switch over the pane
    /// goes between them either way.
    var claudeChat = false
    /// Safari's Web Inspector (its Develop menu) can attach to the user's own Web Pages sites (an agent's pages always).
    var webInspector = false
    /// By an agent's command, what continues it where that's not the default; empty for not at all.
    var continueCommands: [String: String] = [:]

    func continueCommand(for kind: AgentKind) -> String { continueCommands[kind.command] ?? kind.defaultContinueCommand }

    func setContinueCommand(_ command: String, for kind: AgentKind) {
        let text = command.trimmingCharacters(in: .whitespaces)
        continueCommands[kind.command] = text == kind.defaultContinueCommand ? nil : text
    }

    var restoreScrollback = true
    /// Where ⌘T opens a tab: "current" (the focused terminal's folder, as Terminal does) or "home".
    var newTabFolder = "current"
    /// Look for new commits in the repository Solanum was built from, on the branch it was built from, once a day (see Updater).
    var checkForUpdates = true
    /// Where files passing between two ssh hosts are staged on this Mac; empty for the default (see `transferStagingDir`).
    var transferFolder = ""
    /// The themes service's address (ThemeService), for trying one before it's built in; empty for the built-in one.
    var themesService = "" { didSet { ThemeService.configured = themesService.isEmpty ? nil : themesService } }
    var windowColumns = 110
    var windowRows = 32
    var padding: CGFloat = 16

    /// ~/.config/solanum, or (for tests, so they never touch yours) `SOLANUM_CONFIG_DIR`.
    let dir = ProcessInfo.processInfo.environment["SOLANUM_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/solanum")
    var fileURL: URL { dir.appendingPathComponent("config") }
    var themesDir: URL { dir.appendingPathComponent("themes") }

    private var lastSave = Date.distantPast
    private var watcher: DispatchSourceFileSystemObject?

    var theme: Theme { ThemeLibrary.theme(named: themeName) }

    func load() {
        try? FileManager.default.createDirectory(at: themesDir, withIntermediateDirectories: true)
        ThemeLibrary.loadCustomThemes(from: themesDir)
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else {
            save()
            return
        }
        continueCommands = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            apply(key: key, value: value)
        }
    }

    private func apply(key: String, value: String) {
        func bool() -> Bool { ["true", "yes", "on", "1"].contains(value.lowercased()) }
        func num() -> CGFloat? { Double(value).map { CGFloat($0) } }
        if key.hasPrefix("continue-command-") {
            continueCommands[String(key.dropFirst("continue-command-".count))] = value
            return
        }
        switch key {
        case "theme": themeName = ThemeLibrary.all.contains { $0.name.caseInsensitiveCompare(value) == .orderedSame } ? value : ThemeLibrary.defaultName
        case "font-family": fontFamily = value.isEmpty ? "System Mono" : value
        case "font-size": if let n = num() { fontSize = min(max(n, 8), 40) }
        case "line-height": if let n = num() { lineHeight = min(max(n, 0.9), 2.0) }
        case "editor-tab-size": if let n = Int(value) { editorTabSize = min(max(n, 1), 8) }
        case "editor-insert-spaces": editorInsertSpaces = bool()
        case "background-opacity": if let n = num() { opacity = min(max(n, 0.3), 1) }
        case "background-blur": blur = bool()
        case "see-through": seeThrough = value.lowercased() == "wallpaper" ? "wallpaper" : "windows"
        case "cursor-style": cursorStyle = value.lowercased()
        case "cursor-blink": cursorBlink = bool()
        case "font-ligatures": ligatures = bool()
        case "option-as-meta":
            switch value.lowercased() {
            case "left", "right": optionAsMeta = value.lowercased()
            case "false", "no", "off", "none": optionAsMeta = "off"
            default: optionAsMeta = "both"
            }
        case "audible-bell": audibleBell = bool()
        case "bold-is-bright": boldIsBright = bool()
        case "follow-sudo-shells": followSudoShells = bool()
        case "minimum-contrast": minimumContrast = bool()
        case "scrollback-lines": if let n = Int(value) { scrollback = min(max(n, 100), 200_000) }
        case "shell": shell = value
        case "shell-integration": shellIntegration = bool()
        case "notify-after-seconds": if let n = Double(value) { notifyAfterSeconds = n }
        case "keep-awake-seconds": if let n = Int(value) { keepAwakeSeconds = n }
        case "keep-awake-on-launch": keepAwakeOnLaunch = bool()
        case "copy-on-select": copyOnSelect = bool()
        case "confirm-quit": confirmQuit = bool()
        case "theme-icon", "planet-companion": themeIcon = bool()
        case "file-icons": fileIcons = value.isEmpty ? IconPacks.solanumID : value
        case "restore-session": restoreSession = bool()
        case "restore-scrollback": restoreScrollback = bool()
        case "continue-agents": continueAgents = bool()
        case "hide-agent-edit-diffs": hideAgentEditDiffs = bool()
        case "remind-open-questions": remindOpenQuestions = bool()
        case "files-changed-pill": showFilesChangedPill = bool()
        case "agents-pill": showAgentsPill = bool()
        case "pill-placement": pillPlacement = value.lowercased() == "edge" ? "edge" : "over"
        case "agent-file-click": agentFileClick = value.lowercased() == "split" ? "split" : "full"
        case "claude-chat": claudeChat = bool()
        case "web-inspector": webInspector = bool()
        case "new-tab-folder": newTabFolder = value.lowercased() == "home" ? "home" : "current"
        case "check-for-updates": checkForUpdates = bool()
        case "transfer-folder": transferFolder = value
        case "themes-service": themesService = value
        case "window-columns": if let n = Int(value) { windowColumns = min(max(n, 40), 400) }
        case "window-rows": if let n = Int(value) { windowRows = min(max(n, 10), 200) }
        case "padding": if let n = num() { padding = min(max(n, 0), 60) }
        default: break
        }
    }

    func save() {
        let text = """
        # Solanum configuration. Edit here or in Solanum › Settings (⌘,). Changes apply live.
        # Custom themes: drop JSON files into ~/.config/solanum/themes/ (see README).

        theme = \(themeName)
        font-family = \(fontFamily)
        font-size = \(fmt(fontSize))
        line-height = \(fmt(lineHeight))
        font-ligatures = \(ligatures)

        # The file editor's Tab: spaces to the next multiple of the tab size (or a tab character, false). A file
        # already indented with tabs, or 2 spaces a level, keeps its own way.
        editor-tab-size = \(editorTabSize)
        editor-insert-spaces = \(editorInsertSpaces)

        background-opacity = \(fmt(opacity))
        background-blur = \(blur)
        # What shows through: wallpaper (your desktop picture, always) | windows (whatever is behind the window).
        see-through = \(seeThrough)
        padding = \(fmt(padding))

        # The theme's icon beside its name in the status bar (Outer Wilds themes: their planet).
        theme-icon = \(themeIcon)

        # File and folder icons: solanum, or the id of a VS Code icon theme in ~/.config/solanum/icon-packs/.
        file-icons = \(fileIcons)

        # bar | block | underline
        cursor-style = \(cursorStyle)
        cursor-blink = \(cursorBlink)

        # Which Option keys act as Meta: both | left | right | off. Either way Option types the characters a
        # keyboard layout puts on it that are plain ASCII, such as @ [ ] { } | ~ on German and French layouts.
        option-as-meta = \(optionAsMeta)
        # Play the alert sound when a program rings the bell (it always flashes the pane).
        audible-bell = \(audibleBell)
        bold-is-bright = \(boldIsBright)
        # In ssh, after sudo -i -u (or su), have that shell report its folder and user, so the sidebar follows it.
        follow-sudo-shells = \(followSudoShells)

        # On light themes, darken text too faint to read, such as colors a program chose for dark backgrounds.
        minimum-contrast = \(minimumContrast)
        copy-on-select = \(copyOnSelect)
        scrollback-lines = \(scrollback)

        # Leave empty to use your login shell.
        shell = \(shell)
        shell-integration = \(shellIntegration)

        # Notify when a command running in the background takes at least this long (0 = off).
        notify-after-seconds = \(fmt(CGFloat(notifyAfterSeconds)))

        # How long Keep Awake (⇧⌘A, or the cup in the status bar) keeps the Mac awake, in seconds.
        keep-awake-seconds = \(keepAwakeSeconds)
        keep-awake-on-launch = \(keepAwakeOnLaunch)

        confirm-quit = \(confirmQuit)

        # Reopen windows, tabs, splits, tab names and groups on launch; optionally with recent output.
        restore-session = \(restoreSession)
        restore-scrollback = \(restoreScrollback)

        # Restoring a session continues the coding agents that were running in it. Solanum knows each one's command;
        # continue-command-<agent> = <command> replaces it, and left empty skips that agent.
        continue-agents = \(continueAgents)

        # The diffs Claude Code prints under its edits stay out of the terminal: the "files changed" pill over the pane
        # shows them. The edit's own line and summary still show.
        hide-agent-edit-diffs = \(hideAgentEditDiffs)

        # Claude Code in a Solanum tab is told, each time you send it a message, what's still open in the chat's "Needs
        # you", to check off what you've answered. Only in Solanum: your own Claude Code settings aren't changed.
        remind-open-questions = \(remindOpenQuestions)

        # Over a pane running Claude Code, a pill saying what your latest prompt changed, opening those files' diffs.
        files-changed-pill = \(showFilesChangedPill)

        # In each window, a pill saying how many coding agents are running in Solanum, listing their tabs to go to.
        agents-pill = \(showAgentsPill)

        # Where those pills go: over (the terminal's top right) or edge (a thin strip down the window's right edge,
        # a dot per agent and a bar for the files changed, details on hover).
        pill-placement = \(pillPlacement)
        agent-file-click = \(agentFileClick)

        # Claude Code in a pane opens as a chat instead of its terminal (the Chat | Terminal switch over the pane goes
        # between them either way).
        claude-chat = \(claudeChat)
        \(continueCommands.sorted { $0.key < $1.key }.map { "continue-command-\($0.key) = \($0.value)" }.joined(separator: "\n"))

        # Safari's Web Inspector (Develop menu, in Safari) can inspect the pages of your saved Web Pages sites: their
        # network, script debugger, timelines and layers. Pages an agent opens can always be inspected.
        web-inspector = \(webInspector)

        # Where ⌘T opens a new tab: current (the focused terminal's folder) | home
        new-tab-folder = \(newTabFolder)

        # Once a day, look for new commits in the repository Solanum was built from, on the branch it was built from, and offer to update.
        check-for-updates = \(checkForUpdates)

        # Files copied between two ssh hosts land here on this Mac first and are deleted once delivered.
        # Leave empty for ~/Library/Caches/Solanum/Transfers.
        transfer-folder = \(transferFolder)

        # The themes marketplace's service (server/themes), if not the built-in one. Empty for the built-in one.
        themes-service = \(themesService)

        window-columns = \(windowColumns)
        window-rows = \(windowRows)

        """
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        lastSave = Date()
        try? text.write(to: fileURL, atomically: true, encoding: .utf8)
        startWatching()
    }

    static let defaultTransferDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Solanum/Transfers")

    var transferStagingDir: URL {
        transferFolder.isEmpty ? Self.defaultTransferDir : URL(fileURLWithPath: (transferFolder as NSString).expandingTildeInPath)
    }

    private func fmt(_ v: CGFloat) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.2f", Double(v))
    }

    /// Saves and broadcasts a change.
    func commit() {
        save()
        FontSet.invalidate()
        NotificationCenter.default.post(name: .solanumConfigChanged, object: nil)
    }

    func startWatching() {
        watcher?.cancel()
        let fd = open(fileURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let renamed = !src.data.intersection([.rename, .delete]).isEmpty
            if Date().timeIntervalSince(self.lastSave) > 0.5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.reloadFromDisk() }
            }
            if renamed {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.startWatching() }
            }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        watcher = src
    }

    func reloadFromDisk() {
        load()
        FontSet.invalidate()
        NotificationCenter.default.post(name: .solanumConfigChanged, object: nil)
    }
}

/// Fonts and cell metrics shared by all terminal views.
final class FontSet {
    let regular: CTFont
    let bold: CTFont
    let italic: CTFont
    let boldItalic: CTFont
    let size: CGFloat
    let cellW: CGFloat
    let cellH: CGFloat
    let ascent: CGFloat
    let descent: CGFloat
    let capHeight: CGFloat
    let baseline: CGFloat
    let underlineOffset: CGFloat
    let lineWidth: CGFloat
    let ligatures: Bool
    private(set) var attrs: [[NSAttributedString.Key: Any]] = []
    private var glyphCache: [UInt32: Bool] = [:]

    private static var cached: FontSet?
    static var current: FontSet {
        if let c = cached { return c }
        let f = FontSet(config: Config.shared)
        cached = f
        return f
    }
    static func invalidate() { cached = nil }

    init(config: Config) {
        let size = config.fontSize
        self.size = size
        let base: NSFont
        let isSystem = config.fontFamily == "System Mono" || config.fontFamily.isEmpty
        if isSystem {
            base = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        } else {
            base = NSFontManager.shared.font(withFamily: config.fontFamily, traits: [], weight: 5, size: size)
                ?? NSFont(name: config.fontFamily, size: size)
                ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        }
        let fm = NSFontManager.shared
        let boldFont: NSFont = isSystem ? NSFont.monospacedSystemFont(ofSize: size, weight: .bold) : fm.convert(base, toHaveTrait: .boldFontMask)
        func italicize(_ f: NSFont) -> NSFont {
            let it = fm.convert(f, toHaveTrait: .italicFontMask)
            if it.fontName != f.fontName { return it }
            var t = AffineTransform(scaleByX: size, byY: size)
            t.prepend(AffineTransform(m11: 1, m12: 0, m21: 0.2, m22: 1, tX: 0, tY: 0))
            return NSFont(descriptor: f.fontDescriptor, textTransform: t) ?? f
        }
        regular = base as CTFont
        bold = boldFont as CTFont
        italic = italicize(base) as CTFont
        boldItalic = italicize(boldFont) as CTFont

        var glyph = CGGlyph(0)
        var ch: UniChar = 0x4D // "M"
        CTFontGetGlyphsForCharacters(regular, &ch, &glyph, 1)
        var adv = CGSize.zero
        CTFontGetAdvancesForGlyphs(regular, .horizontal, &glyph, &adv, 1)
        cellW = adv.width > 0 ? adv.width : size * 0.6
        ascent = CTFontGetAscent(regular)
        descent = CTFontGetDescent(regular)
        capHeight = CTFontGetCapHeight(regular)
        let natural = ceil(ascent + descent + CTFontGetLeading(regular))
        cellH = max(natural, round(natural * config.lineHeight))
        baseline = round((cellH - (ascent + descent)) / 2 + ascent)
        underlineOffset = max(1.5, -CTFontGetUnderlinePosition(regular))
        lineWidth = max(1, round(size / 13))
        ligatures = config.ligatures

        let fromContext = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)
        let lig = NSAttributedString.Key(kCTLigatureAttributeName as String)
        for f in [regular, bold, italic, boldItalic] {
            attrs.append([.font: f, fromContext: true, lig: ligatures ? 1 : 0])
        }
    }

    @inline(__always) func styleIndex(_ flags: CellFlags) -> Int {
        (flags.contains(.bold) ? 1 : 0) + (flags.contains(.italic) ? 2 : 0)
    }

    /// Whether the primary font has its own glyph for a scalar (so it can be batched on the grid).
    func hasGlyph(_ v: UInt32) -> Bool {
        if v < 0x7F { return true }
        if let c = glyphCache[v] { return c }
        var result = false
        if v <= 0xFFFF {
            var u = UniChar(v)
            var g = CGGlyph(0)
            result = CTFontGetGlyphsForCharacters(regular, &u, &g, 1)
        }
        glyphCache[v] = result
        return result
    }

    /// A symbol this font lacks, as drawn from the fallback font Core Text picks for it, with the scale that sizes it
    /// to this font's capitals. Fallback fonts draw icons at their own size and height (Menlo's ↻ is lowercase-sized
    /// and sits on the baseline), out of line with the text beside them.
    struct Symbol {
        let font: CTFont
        let glyph: CGGlyph
        let ink: CGRect
        let scale: CGFloat
    }
    private var symbolCache: [Int: Symbol?] = [:]

    /// Nil for what's drawn as is: text, glyphs the font has, color emoji, the stars and asterisks of spinners (their
    /// sizes differ on purpose), glyphs drawn to span the line (⎿) and dots too small to be icons.
    func symbol(_ v: UInt32, style: Int) -> Symbol? {
        let key = Int(v) << 2 | style
        if let s = symbolCache[key] { return s }
        let s = measureSymbol(v, style: style)
        symbolCache[key] = s
        return s
    }

    private func measureSymbol(_ v: UInt32, style: Int) -> Symbol? {
        switch v {
        case 0x2721...0x274B: return nil
        case 0x2190...0x21FF, 0x2300...0x23FF, 0x25A0...0x27BF, 0x27F0...0x27FF, 0x2900...0x297F, 0x2B00...0x2BFF: break
        default: return nil
        }
        guard !hasGlyph(v), let scalar = Unicode.Scalar(v) else { return nil }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(scalar), attributes: attrs[style]))
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun], runs.count == 1, CTRunGetGlyphCount(runs[0]) == 1,
              let found = (CTRunGetAttributes(runs[0]) as NSDictionary)[kCTFontAttributeName] else { return nil }
        let font = found as! CTFont
        guard !CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) else { return nil }
        var glyph = CGGlyph(0)
        CTRunGetGlyphs(runs[0], CFRange(location: 0, length: 1), &glyph)
        let ink = CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, nil, 1)
        guard ink.height > 0, ink.width > 0, ink.height <= capHeight * 1.25,
              max(ink.width, ink.height) >= capHeight * 0.45 else { return nil }
        let fit = min(capHeight / ink.height, cellW * 0.92 / ink.width)
        return Symbol(font: font, glyph: glyph, ink: ink, scale: min(1.35, max(0.8, fit)))
    }
}

// Snippet and SnippetStore are Core's (Snippets.swift), shared with Windows.
