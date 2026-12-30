import AppKit

/// Every setting, for the command palette: its title, what it says of itself, its page and section, read from the
/// pages themselves (built off screen, as they first open), so the list is never behind them, and your aliases and
/// shortcuts are in it by name. Picking one opens Settings there (see SettingsWindowController.reveal).
enum SettingsSearch {
    struct Entry: Equatable {
        let page: SettingsWindowController.Page
        /// The section it's under, as written ("Claude Code").
        let section: String?
        let title: String
        let detail: String?

        /// Settings › Preferences › Claude Code
        var path: String { (["Settings", page.title] + (section.map { [$0] } ?? [])).joined(separator: " › ") }
    }

    private static var cache: [Entry]?
    private static var watching: [NSObjectProtocol] = []
    private static var warming: DispatchWorkItem?

    /// More words a setting is found by, where its title doesn't say what people look for: its key in the config file,
    /// and the usual names for it.
    static let extraWords: [String: String] = [
        "Lines kept per tab": "scrollback-lines scrollback history buffer",
        "Notify after (seconds)": "notify-after-seconds notification long command",
        "Bell sound": "audible-bell beep",
        "Staging folder": "transfer-folder upload download",
        "Keep text readable on light themes": "minimum-contrast",
        "What shows through": "see-through transparency wallpaper",
        "Background opacity": "background-opacity transparency translucent",
        "Blur behind the window": "background-blur vibrancy",
        "Theme icon": "theme-icon planet flower",
        "Icon pack": "file-icons",
        "Continue coding agents": "continue-agents resume claude codex restart",
        "Reload workspace every time": "restore-session reopen tabs",
        "Include recent output": "restore-scrollback",
        "Files-changed pill": "files-changed-pill diffs",
        "Remind Claude of open questions": "remind-open-questions needs you questions hook settle claude settings remind",
        "Clicking a file or page an agent opened": "agent-file-click split view full artifact picture png page open beside",
        "Open Claude Code and Codex as a chat": "claude-chat codex chat view conversation",
        "Safari's Web Inspector for your sites": "web-inspector develop devtools inspect safari",
        "Show edits in the files-changed pill": "hide-agent-edit-diffs",
        "Agents running pill": "agents-pill",
        "New tabs open in": "new-tab-folder home",
        "Keep awake for (seconds)": "keep-awake-seconds caffeinate sleep",
        "Start Caffeinate on launch": "keep-awake-on-launch coffee cup automatic startup sleep",
        "Option key acts as Meta": "option-as-meta alt",
        "Copy on select": "copy-on-select clipboard selection",
        "Check for updates daily": "check-for-updates",
        "Padding": "padding margin spacing",
        "Font": "font-family typeface",
        "Size": "font-size",
        "Line height": "line-height",
        "Ligatures": "font-ligatures",
        "Tab size": "editor-tab-size indent",
        "Insert spaces": "editor-insert-spaces indent",
        "Style": "cursor-style block bar underline",
        "Blink": "cursor-blink",
    ]

    /// Worked out again a moment after it's gone stale (and soon after launch), so the palette never waits for it.
    static func warmSoon(after delay: TimeInterval = 1.5) {
        warming?.cancel()
        let w = DispatchWorkItem { _ = entries() }
        warming = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    /// The settings, worked out once and again after anything in Settings changes (a new alias, a theme…).
    static func entries() -> [Entry] {
        if let cache { return cache }
        if watching.isEmpty {
            watching.append(NotificationCenter.default.addObserver(forName: .solanumConfigChanged, object: nil, queue: .main) { _ in
                cache = nil
                warmSoon()
            })
        }
        let ctl = SettingsWindowController.shared
        var out: [Entry] = []
        for page in SettingsWindowController.Page.allCases {
            walk(SettingsPages.make(page, controller: ctl, plain: true)) { row, section in
                let words = [row.detailText, extraWords[row.devTitle]].compactMap { $0 }.joined(separator: " ")
                out.append(Entry(page: page, section: section, title: row.devTitle, detail: words.isEmpty ? nil : words))
            }
        }
        cache = out
        return out
    }

    /// Each row of `page` in order, with the section it's under; not "More" or "Less", nor rows with no title.
    private static func walk(_ page: NSView, _ each: (SettingRow, String?) -> Void) {
        var section: String?
        func visit(_ v: NSView) {
            if let id = v.identifier?.rawValue, id.hasPrefix("section:") { section = String(id.dropFirst(8)); return }
            if let row = v as? SettingRow {
                if !(row is SettingsMoreRow), !row.devTitle.trimmingCharacters(in: .whitespaces).isEmpty { each(row, section) }
                return
            }
            v.subviews.forEach(visit)
        }
        visit(page)
    }

    /// The row on a page built for showing that `s` came from (by its section and title; by its title alone if the
    /// section's gone).
    static func row(_ s: Entry, in page: NSView) -> SettingRow? {
        var exact: SettingRow?, loose: SettingRow?
        walk(page) { row, section in
            guard row.devTitle == s.title else { return }
            if section == s.section, exact == nil { exact = row }
            if loose == nil { loose = row }
        }
        return exact ?? loose
    }

    /// The row lit up in the theme's accent, fading out, so it's found at a glance.
    static func flash(_ row: NSView) {
        row.wantsLayer = true
        guard let layer = row.layer else { return }
        layer.cornerRadius = 8
        let fade = CABasicAnimation(keyPath: "backgroundColor")
        fade.fromValue = Config.shared.theme.accent.withAlphaComponent(0.28).cgColor
        fade.toValue = NSColor.clear.cgColor
        fade.duration = 1.6
        fade.beginTime = CACurrentMediaTime() + 0.25
        fade.fillMode = .backwards
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        layer.add(fade, forKey: "solanum.flash")
    }
}
