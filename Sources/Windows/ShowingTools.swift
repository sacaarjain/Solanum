import Foundation

// The tools that show the user things on Windows, as the Mac's AgentTabs.swift has them (their definitions are in Core's
// ProjectTools, the showing block): open_file shows a file in a tab of its own beside the agent's, in the background, or
// above its own terminal; highlight_tab, and open_file's and open_tab's `highlight`, light a tab up for the user until they
// go to it. The rules for lighting are Core's TabAttention.

/// The tabs an agent asked the user to look at, by tab (its id): kept here rather than on the tab, as it's for now only:
/// not saved with the session, as the agent that asked is gone after a restart. Read on the window's thread.
enum TabLights {
    static var lit: [UInt: TabAttention] = [:]
}

extension TerminalPane {
    /// An agent asks the user to look here (highlight_tab): lit on the tab bar and the Agents side until it's next shown,
    /// or the agent takes it away.
    var attention: TabAttention? {
        get { TabLights.lit.isEmpty ? nil : TabLights.lit[id] }
        set {
            guard newValue != TabLights.lit[id] else { return }
            TabLights.lit[id] = newValue
            host?.attentionChanged(self)
        }
    }

    /// The tab its window shows, in the window with the keyboard: the user's looking at it already.
    var showingInFocusedWindow: Bool { host.map { $0.isFocused && $0.isShowing(self) } ?? false }
}

extension Projects {
    // MARK: highlight_tab

    /// A tab `pane`'s agent may light up: one it opened (by its id or name), or for a project's Lead, one of its workers'
    /// (by the worker's name or its tab's).
    private static func highlightable(_ key: String?, of pane: TerminalPane) -> Result<TerminalPane, ProjectTools.ProjectError> {
        let k = (key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return .failure(.init("Say which tab: its id from open_tab or open_file (tab-3), or its name; for a Lead, a worker's name.")) }
        let mine = ProjectBook.openers.filter { $0.pane == pane.paneID && $0.tab != nil }.sorted { $0.opened < $1.opened }
        if let o = mine.first(where: { $0.id == k }) ?? mine.last(where: { $0.tab.map(title)?.caseInsensitiveCompare(k) == .orderedSame }), let t = o.tab {
            return .success(t)
        }
        if let p = ProjectBook.led(by: pane),
           let w = p.workers.first(where: { $0.pane != nil && ($0.name == k || $0.pane.map(title)?.caseInsensitiveCompare(k) == .orderedSame) }),
           let t = w.pane {
            return .success(t)
        }
        let list = mine.map { "\($0.id) (\($0.tab.map(title) ?? ""))" }
        var text = "There's no tab \(k) you can light: one you opened (open_tab, open_file), or for a project's Lead, one of its workers'."
        if !list.isEmpty { text += " Yours: " + list.joined(separator: ", ") + "." }
        return .failure(.init(text))
    }

    /// Who's asking, as the user knows it: a worker's name, "Lead", or its tab's name.
    private static func askerName(_ pane: TerminalPane) -> String {
        if let w = ProjectBook.worker(pane) { return w.worker.name }
        if ProjectBook.led(by: pane) != nil { return "Lead" }
        return title(pane)
    }

    /// How the tools name a tab: its id (and name), a worker's name, or its name.
    private static func toolName(_ t: TerminalPane) -> String {
        if let id = ProjectBook.opener(of: t)?.id { return t.customTitle.map { "\(id) (\"\($0)\")" } ?? id }
        return ProjectBook.worker(t)?.worker.name ?? title(t)
    }

    /// Lights `t` for the user (or takes its light away), as `pane`'s agent asked. What to tell the agent.
    static func highlight(_ t: TerminalPane, _ ask: TabAttention.Ask, by pane: TerminalPane) -> String {
        let name = toolName(t)
        switch TabAttention.apply(ask, to: t.attention, showing: t.showingInFocusedWindow, by: pane.paneID, byName: askerName(pane)) {
        case .lit(let a):
            t.attention = a
            return "\(name) is lit for the user, with your note: \"\(a.note)\". It stays lit until they go to it (or highlight_tab with clear: true)."
        case .relit(let a):
            t.attention = a
            return "\(name)'s highlight now says: \"\(a.note)\"."
        case .showing:
            return "\(name) is the tab the user is looking at already, so it isn't lit."
        case .cleared:
            t.attention = nil
            return "\(name) isn't lit any more."
        case .notLit:
            return "\(name) wasn't lit."
        }
    }

    static func highlightTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let ask: TabAttention.Ask
            switch TabAttention.ask(note: req.args["note"], clear: req.args["clear"]) {
            case .failure(let e): return ProjectTools.reply(e.message, error: true)
            case .success(let a): ask = a
            }
            switch highlightable(req.args["tab"] as? String, of: pane) {
            case .failure(let e): return ProjectTools.reply(e.message, error: true)
            case .success(let t): return ProjectTools.reply(highlight(t, ask, by: pane))
            }
        }
    }

    /// open_file's and open_tab's `highlight`: its note, or why it's no good. nil: none asked for.
    static func highlightArg(_ req: ProjectTools.Request) -> Result<String, ProjectTools.ProjectError>? {
        guard let raw = req.args["highlight"] else { return nil }
        guard let s = raw as? String else { return .failure(.init("highlight is a short note: why the user should look at it, or what to do there.")) }
        let note = TabAttention.clean(s)
        return note.isEmpty ? nil : .success(note)
    }

    // MARK: open_file

    static func openFile(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let window = pane.host, let mineAt = window.panes.firstIndex(where: { $0 === pane }) else {
                return ProjectTools.reply("This tab can't show files.", error: true)
            }
            let raw = (req.args["path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return ProjectTools.reply("Give the file's path.", error: true) }
            let here = folder(of: pane) ?? home
            let expanded = raw == "~" ? home : raw.hasPrefix("~/") || raw.hasPrefix("~\\") ? home + "\\" + raw.dropFirst(2) : raw
            let path = windowsPath(ProjectPaths.resolve(windowsPath(expanded), in: here))
            var dir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &dir) else {
                return ProjectTools.reply("There's no file \(path).", error: true)
            }
            if dir.boolValue { return ProjectTools.reply("\(path) is a folder, not a file.", error: true) }
            let whereTo = (req.args["where"] as? String ?? "new_tab").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["new_tab", "here", ""].contains(whereTo) else {
                return ProjectTools.reply("where is new_tab or here, not \(whereTo).", error: true)
            }
            let line = (req.args["line"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            var lightNote: String?
            switch highlightArg(req) {
            case .failure(let e)?: return ProjectTools.reply(e.message, error: true)
            case .success(let n)?: lightNote = n
            case nil: break
            }
            /// The tab it's in, lit as asked: what to add to the reply.
            func light(_ t: TerminalPane) -> String { lightNote.map { " " + highlight(t, .set($0), by: pane) } ?? "" }

            let fileName = AnyPath.name(path)
            let markdown = MarkdownDoc.isMarkdown(path: path)
            let image = FileEditorPanel.imageExtensions.contains(fileName.split(separator: ".").last.map { $0.lowercased() } ?? "")
            let media = MediaViewer.kind(of: fileName)
            let shown: String
            switch media {
            case .pdf?: shown = " (a PDF)"
            case .video?: shown = " (a video)"
            case .audio?: shown = " (audio)"
            case nil: shown = image ? " (an image)" : markdown ? " (Markdown, rendered)" : ""
            }
            let isText = media == nil && !image && !markdown
            let at = line != nil && isText ? " at line \(line!)" : ""
            let name = abbreviate(path)
            let what = name + shown
            let key = TerminalWindow.agentFileKey(path, rendered: markdown)

            if whereTo == "here" {
                _ = window.showFileForAgent(path, rendered: markdown, line: isText ? line : nil, in: pane, newTabAt: nil, group: nil)
                return ProjectTools.reply("Opened \(what)\(at) above your terminal, in your own tab." + light(pane))
            }

            // Already showing in a tab this agent opened for it: that tab again.
            if let t = ProjectBook.opened(by: pane).first(where: { !$0.showsTerminal && $0.editors.count == 1 && $0.editors[0].key == key }),
               let w = t.host {
                if isText, let line { _ = w.showFileForAgent(path, rendered: false, line: line, in: t, newTabAt: nil, group: nil) }
                let id = ProjectBook.opener(of: t)?.id ?? title(t)
                return ProjectTools.reply("\(name) is already open in \(id), a tab of its own\(at.isEmpty ? "" : "; it's" + at)." + light(t))
            }

            // Beside the caller: after its group, or after it and the tabs it opened beside it.
            let tabs = window.panes
            var index = mineAt + 1
            if let g = pane.group {
                index = (tabs.lastIndex { $0.group === g } ?? mineAt) + 1
            } else {
                while index < tabs.count, tabs[index].group == nil, ProjectBook.opener(of: tabs[index])?.pane == pane.paneID { index += 1 }
            }
            let id = "tab-\(tabCount + 1)"
            noteTabID(id)
            guard let new = window.showFileForAgent(path, rendered: markdown, line: isText ? line : nil, in: pane, newTabAt: index, group: pane.group) else {
                return ProjectTools.reply("Couldn't open a tab; open it here instead (where: here).", error: true)
            }
            ProjectBook.addOpener(TabOpener(pane: pane.paneID, id: id, tab: new))
            changed()
            return ProjectTools.reply("Opened \(what)\(at) in \(id), a tab of its own beside you, in the background; it shows under you in the Agents side. close_tab \(id) closes it." + light(new))
        }
    }
}
