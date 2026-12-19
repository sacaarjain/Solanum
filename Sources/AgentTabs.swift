import AppKit

// Tabs an agent opens (open_tab, run_in_tab, read_tab, rename_tab, close_tab, highlight_tab; their definitions are in
// ProjectTools.swift): a terminal tab beside the agent's, opened in the background, for what the user should see or
// what keeps running (a dev server, a watcher, a log tail). Each remembers who opened it (TabOpener), so the Agents
// side lists it under that agent and the pill's list under its row, and only that agent can type into it; it, or its
// project's Lead, can read and close it.

/// Who opened a tab (open_tab): the agent's pane, the id the tools know it by, and when.
final class TabOpener {
    let pane: String
    let id: String
    let opened: Date
    /// When the agent last read it (read_tab): a notice about a command that ended before that isn't news.
    var lastRead: Date?

    init(pane: String, id: String, opened: Date = Date()) {
        self.pane = pane
        self.id = id
        self.opened = opened
        Projects.noteTabID(id)
    }
}

extension TabSession {
    /// An opened tab's state in a few words: the command running and for how long, or how the last one ended.
    enum OpenedState { case starting, running, ok, failed, idle, ended }

    func openedState() -> (text: String, state: OpenedState) {
        let p = focusedPane
        // A file shown alone (open_file), its shell not started.
        if !showsTerminal, !p.hasStarted, let ed = editor { return (ed.mode == .preview ? "preview" : "file", .idle) }
        if p.exited { return ("ended", .ended) }
        if let c = p.pendingCommand { return ("starting " + Self.short(c), .starting) }
        let t = p.terminal
        if let b = t.currentBlock, b.state == .running {
            return ("running · " + TerminalView.formatDuration(b.duration ?? 0), .running)
        }
        if p.pty?.hasForegroundJob == true { return ("running " + (p.pty?.foregroundProcessName ?? ""), .running) }
        if let b = t.blocks.last(where: { $0.state == .finished && !$0.command.isEmpty && !$0.restored }) {
            let code = b.exitCode ?? 0
            return (code == 0 ? "✓ done" : "✗ exited \(code)", code == 0 ? .ok : .failed)
        }
        return ("shell", .idle)
    }

    private static func short(_ s: String) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > 40 ? String(one.prefix(39)) + "…" : one
    }

    /// Its highlight (attention) came or went: the tab bar and the Agents side show it.
    func attentionChanged() {
        owner?.tabDidUpdate(self)
        NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil)
    }

    /// The tab its window shows, in the window in front: the user's looking at it already.
    var showingInKeyWindow: Bool { isShown && (owner as? TabColumn)?.owner?.window?.isKeyWindow == true }
}

extension Projects {
    static var tabCount = 0

    /// A tab's id taken (restored ones too), so new ones count on from it.
    static func noteTabID(_ id: String) {
        if id.hasPrefix("tab-"), let n = Int(id.dropFirst(4)) { tabCount = max(tabCount, n) }
    }

    static var allTabs: [TabSession] {
        ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs)
    }

    /// The tabs `pane`'s agent opened that are still open, oldest first.
    static func opened(by pane: TerminalView) -> [TabSession] {
        allTabs.filter { $0.opener?.pane == pane.paneID }.sorted { ($0.opener?.opened ?? .distantPast) < ($1.opener?.opened ?? .distantPast) }
    }

    /// A coding agent (an Antigravity, a Codex, a Claude Code) started in `tab`, which a project's Lead opened: the tab
    /// becomes one of the project's workers, as one that joined does (its report each time it finishes a turn,
    /// tell_worker and answer_worker reach it, and letting it go leaves the tab). The Lead's told.
    static func agentStarted(inOpened tab: TabSession) {
        guard let lead = opener(of: tab), let leadTab = lead.tab, let p = leadTab.group?.project, p.leadPane == lead.paneID,
              let g = leadTab.group, let column = leadTab.owner as? TabColumn, tab.owner === column else { return }
        let others = column.tabs(in: g).compactMap { $0.worker?.name }
        var name = ProjectTools.cleanName(tab.opener?.id.hasPrefix("tab-") == false ? tab.opener?.id ?? "" : tab.customTitle ?? tab.title)
            ?? ProjectTools.cleanName(tab.customTitle ?? tab.title) ?? "worker"
        if others.contains(name) { name = (2...99).map { "\(name)-\($0)" }.first { !others.contains($0) } ?? name }
        let kind = tab.focusedPane.agent?.kind.name ?? "An agent"
        let command = tab.focusedPane.terminal.currentBlock?.command ?? ""
        let info = WorkerInfo(name: name, task: command.isEmpty ? "\(kind), started in a tab you opened" : "\(kind): \(command)")
        info.joined = true
        let taken = Set(column.tabs(in: g).compactMap { $0.worker?.index })
        info.index = (1...ProjectTools.maxWorkers + 4).first { !taken.contains($0) } ?? 1
        // Its color, as every worker gets one (its line and name on the Agents side, its parts of the Lead's chat).
        p.giveColor(name, live: Set(others))
        tab.group = g
        tab.opener = nil
        tab.worker = info
        column.refreshTabBar()
        AgentsRunning.shared.setNeedsRefresh()
        startLive()
        NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil)
        p.pending.append("[Solanum] \(kind), which you started in the tab \"\(tab.customTitle ?? tab.title)\", is now your worker \"\(name)\": each time it finishes a turn its report comes to you (what's on its screen, as it keeps no transcript Solanum reads), and tell_worker or answer_worker reach it. Discarding it lets it go, leaving its tab; discard_worker with close: true ends it and closes its tab.")
        deliverSoon()
    }

    /// The pane that opened `tab`, if it's still there.
    static func opener(of tab: TabSession) -> TerminalView? {
        guard let id = tab.opener?.pane else { return nil }
        return allPanes.first { $0.paneID == id }
    }

    private static func changed() {
        AgentsRunning.shared.setNeedsRefresh()
        NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil)
    }

    /// A tab the caller opened, by its id or its name.
    private static func ownTab(_ key: String?, of pane: TerminalView) -> Result<TabSession, ProjectTools.ProjectError> {
        let k = (key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return .failure(.init("Say which tab: its id from open_tab, or its name.")) }
        let mine = opened(by: pane)
        if let t = mine.first(where: { $0.opener?.id == k }) ?? mine.last(where: { $0.title.caseInsensitiveCompare(k) == .orderedSame }) {
            return .success(t)
        }
        if allTabs.contains(where: { $0.opener?.id == k || $0.title.caseInsensitiveCompare(k) == .orderedSame }) {
            return .failure(.init("\(k) isn't a tab you opened: you can only run commands in or rename the tabs you opened (open_tab). A project's Lead can read and close any in its project (read_tab, close_tab), and ask a worker to run something in its own (tell_worker)."))
        }
        let list = mine.map { "\($0.opener?.id ?? "") (\($0.title))" }
        return .failure(.init("There's no tab \(k) open." + (list.isEmpty ? " You haven't opened any (open_tab)." : " Yours: " + list.joined(separator: ", ") + ".")))
    }

    /// A tab the caller may close or read (ProjectTabs): one it opened or, for a project's Lead, any in its project; and how
    /// the tools name it.
    private static func projectTab(_ key: String?, of pane: TerminalView, to use: ProjectTabs.Use) -> Result<(tab: TabSession, name: String), ProjectTools.ProjectError> {
        let own = pane.tab
        // A Lead's project: its group's tabs, those its workers opened wherever they are, and those it let go.
        let group = own?.group.flatMap { $0.project?.leadPane == pane.paneID ? $0 : nil }
        let letGo = group?.project?.letGo ?? [:]
        let all = allTabs
        let members = Set(letGo.keys).union(group == nil ? [] : all.filter { $0.group === group && $0.worker != nil }.flatMap { $0.panes.map(\.paneID) })
        let listed = all.map { t -> ProjectTabs.Tab in
            // Let go, and nobody else's since: not in (or leading) another project.
            let gone = t.worker == nil && t.group?.project == nil ? t.panes.lazy.compactMap { letGo[$0.paneID] }.first : nil
            let theirs = t.opener.map { members.contains($0.pane) } == true && (t.group?.project == nil || t.group === group)
            return ProjectTabs.Tab(id: t.opener?.id, title: t.title, worker: (t.group === group ? t.worker?.name : nil) ?? gone,
                                   mine: t.opener?.pane == pane.paneID,
                                   inProject: group != nil && t !== own && (t.group === group || gone != nil || theirs),
                                   needsDiscard: t.group === group && t.worker.map { !$0.joined && !$0.keepsFolder } == true)
        }
        return ProjectTabs.find(key, in: listed, leads: group != nil, to: use).map { (all[$0], listed[$0].name) }
    }

    // MARK: highlight_tab

    /// A tab `pane`'s agent may light up: one it opened, or for a project's Lead, one of its workers' (by name).
    private static func highlightable(_ key: String?, of pane: TerminalView) -> Result<TabSession, ProjectTools.ProjectError> {
        let k = (key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let mine = ownTab(k, of: pane)
        if case .success = mine { return mine }
        if !k.isEmpty, let own = pane.tab, own.worker == nil, let g = own.group, let p = g.project, p.leadPane == pane.paneID,
           let c = own.owner as? TabColumn,
           let t = c.tabs(in: g).first(where: { $0.worker?.name == k || ($0.worker != nil && $0.title.caseInsensitiveCompare(k) == .orderedSame) }) {
            return .success(t)
        }
        if case .failure(let e) = mine, !k.isEmpty, allTabs.contains(where: { $0.worker?.name == k }) {
            return .failure(.init(e.message + " A project's Lead can also light its own workers' tabs."))
        }
        return mine
    }

    /// Who's asking, as the user knows it: a worker's name, "Lead", or its tab's name.
    private static func askerName(_ pane: TerminalView) -> String {
        guard let t = pane.tab else { return "an agent" }
        if let w = t.worker { return w.name }
        if let p = t.group?.project, p.leadPane == pane.paneID { return "Lead" }
        return t.title
    }

    /// How the tools name a tab: its id (and name), a worker's name, or its name.
    private static func toolName(_ t: TabSession) -> String {
        if let id = t.opener?.id { return t.customTitle.map { "\(id) (\"\($0)\")" } ?? id }
        return t.worker?.name ?? t.title
    }

    /// Lights `t` for the user (or takes its light away), as `pane`'s agent asked. What to tell the agent.
    static func highlight(_ t: TabSession, _ ask: TabAttention.Ask, by pane: TerminalView) -> String {
        let name = toolName(t)
        switch TabAttention.apply(ask, to: t.attention, showing: t.showingInKeyWindow, by: pane.paneID, byName: askerName(pane)) {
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

    // MARK: open_tab

    /// Just after the last tab of group `g`.
    static func end(of g: TabGroup, in column: TabColumn) -> Int {
        (column.tabs.lastIndex { $0.group === g } ?? column.tabs.count - 1) + 1
    }

    /// Where a tab the caller opens goes: after the caller's group, or (outside any) after the caller and the tabs it
    /// opened beside it.
    static func besideCaller(_ tab: TabSession, at mineAt: Int, pane: TerminalView, in column: TabColumn) -> Int {
        if let g = tab.group { return end(of: g, in: column) }
        var at = mineAt + 1
        while at < column.tabs.count, column.tabs[at].group == nil, column.tabs[at].opener?.pane == pane.paneID { at += 1 }
        return at
    }

    static func openTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let tab = pane.tab, let column = tab.owner as? TabColumn, let mineAt = column.tabs.firstIndex(of: tab) else {
                return ProjectTools.reply("This tab can't open tabs.", error: true)
            }
            let here = pane.currentDirectory ?? NSHomeDirectory()
            var cwd = here
            if let raw = (req.args["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                let expanded = (raw as NSString).expandingTildeInPath
                cwd = expanded.hasPrefix("/") ? expanded : (here as NSString).appendingPathComponent(expanded)
                cwd = (cwd as NSString).standardizingPath
                var dir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: cwd, isDirectory: &dir), dir.boolValue else {
                    return ProjectTools.reply("There's no folder \(cwd).", error: true)
                }
            }
            let title = (req.args["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let command = (req.args["command"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let focus = req.args["focus"] as? Bool ?? false
            var lightNote: String?
            switch highlightArg(req) {
            case .failure(let e)?: return ProjectTools.reply(e.message, error: true)
            case .success(let n)?: lightNote = n
            case nil: break
            }

            // Where it goes: after the caller's group (or the caller, and the tabs it opened beside it), or at the end
            // of the group asked for.
            func end(of g: TabGroup) -> Int { Self.end(of: g, in: column) }
            func besideCaller() -> Int { Self.besideCaller(tab, at: mineAt, pane: pane, in: column) }
            let asked = (req.args["group"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var group: TabGroup?
            var at: Int
            var made = false
            switch asked.lowercased() {
            case "":
                group = tab.group
                at = besideCaller()
            case "none":
                at = besideCaller()
            default:
                if let g = column.groups.first(where: { $0.name.caseInsensitiveCompare(asked) == .orderedSame }) {
                    group = g
                    at = end(of: g)
                } else {
                    let g = column.makeGroup()
                    g.name = asked
                    group = g
                    made = true
                    at = besideCaller()
                }
            }

            let id = "tab-\(tabCount + 1)"
            let new = column.insertTab(cwd: cwd, at: min(at, column.tabs.count), group: group, select: focus)
            if !title.isEmpty { new.customTitle = title }
            new.opener = TabOpener(pane: pane.paneID, id: id)
            if !command.isEmpty { new.focusedPane.pendingCommand = command; new.focusedPane.agentSentCommand = true; new.focusedPane.sentCommand = (command, Date()) }
            if !focus { column.startInBackground(new) }
            column.refreshTabBar()
            changed()

            var text = "Opened \(id)" + (title.isEmpty ? "" : " (\"\(title)\")")
            if let g = group {
                text += made ? " in a new group, \(g.name)" : g === tab.group ? " beside you, in your group" + (g.name.isEmpty ? "" : " \(g.name)") : " in the group \(g.name)"
            } else {
                text += tab.group == nil ? " beside you" : " outside any group"
            }
            text += ", in \(FilePaths.abbreviate(cwd, home: NSHomeDirectory()))"
            text += command.isEmpty ? ", at a shell prompt." : ", running: \(command)"
            text += focus ? " It's showing now." : " It opened in the background; it shows under you in the Agents side."
            text += " read_tab \(id) for its output."
            if let n = lightNote { text += " " + highlight(new, .set(n), by: pane) }
            return ProjectTools.reply(text)
        }
    }

    // MARK: open_file

    /// Shows a file in Solanum's file view: an image or PDF as itself, Markdown rendered, other text in the editor (at
    /// `line`). In a tab of its own beside the caller (its terminal closed, listed under the agent as a tab it opened),
    /// or above the caller's own terminal.
    static func openFile(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let tab = pane.tab else { return ProjectTools.reply("This tab can't show files.", error: true) }
            let raw = (req.args["path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return ProjectTools.reply("Give the file's path.", error: true) }
            let here = pane.currentDirectory ?? NSHomeDirectory()
            let expanded = (raw as NSString).expandingTildeInPath
            let path = ((expanded.hasPrefix("/") ? expanded : (here as NSString).appendingPathComponent(expanded)) as NSString).standardizingPath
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
            func light(_ t: TabSession) -> String { lightNote.map { " " + highlight(t, .set($0), by: pane) } ?? "" }

            let fs = LocalFileSystem.shared
            let markdown = MarkdownHTML.isMarkdown(path: path)
            let mode: EditorMode = markdown ? .preview : .file
            let kind = MediaKind(path: path)
            let shown: String
            switch kind {
            case .image: shown = " (an image)"
            case .pdf: shown = " (a PDF)"
            case .video: shown = " (a video)"
            case .audio: shown = " (audio)"
            case nil: shown = markdown ? " (Markdown, rendered)" : ""
            }
            let at = line != nil && kind == nil && !markdown ? " at line \(line!)" : ""
            let name = FilePaths.abbreviate(path, home: NSHomeDirectory())
            let what = name + shown
            func reveal(_ ed: FileEditorView?) { if let line, kind == nil, !markdown { ed?.reveal(line: line, text: "") } }

            if whereTo == "here" {
                tab.openFile(fs, path, mode: mode, focus: false)
                reveal(tab.editor)
                return ProjectTools.reply("Opened \(what)\(at) above your terminal, in your own tab." + light(tab))
            }

            // Already showing in a tab this agent opened for it: that tab again.
            if let t = opened(by: pane).first(where: { !$0.showsTerminal && $0.editors.count == 1 && $0.editors[0].path == path && $0.editors[0].mode == mode }) {
                reveal(t.editors[0])
                return ProjectTools.reply("\(name) is already open in \(t.opener?.id ?? t.title), a tab of its own\(at.isEmpty ? "" : "; it's" + at)." + light(t))
            }
            guard let column = tab.owner as? TabColumn, let mineAt = column.tabs.firstIndex(of: tab) else {
                return ProjectTools.reply("This tab can't open tabs; open it here instead (where: here).", error: true)
            }
            let id = "tab-\(tabCount + 1)"
            let new = column.insertTab(cwd: (path as NSString).deletingLastPathComponent, at: min(besideCaller(tab, at: mineAt, pane: pane, in: column), column.tabs.count),
                                       group: tab.group, select: false)
            new.opener = TabOpener(pane: pane.paneID, id: id)
            new.openFile(fs, path, mode: mode, focus: false)
            // The file alone, as an extension's page shows; Show Terminal opens a shell in its folder.
            new.hideTerminal()
            reveal(new.editor)
            column.refreshTabBar()
            changed()
            return ProjectTools.reply("Opened \(what)\(at) in \(id), a tab of its own beside you, in the background; it shows under you in the Agents side. close_tab \(id) closes it." + light(new))
        }
    }

    // MARK: run_in_tab

    static func runInTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let t: TabSession
            switch ownTab(req.args["tab"] as? String, of: pane) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let x): t = x }
            let command = req.args["command"] as? String ?? ""
            guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ProjectTools.reply("Give the command to run.", error: true) }
            let p = t.focusedPane
            let name = t.opener?.id ?? t.title
            if p.exited { return ProjectTools.reply("\(name)'s shell has ended; close it and open another.", error: true) }
            if req.args["input"] as? Bool ?? false {
                p.agentSentCommand = true
                type(command, into: p)
                return ProjectTools.reply("Typed into \(name). read_tab \(name) to see what it did.")
            }
            if p.pendingCommand != nil || !p.hasStarted {
                if p.pendingCommand == nil {
                    p.pendingCommand = command
                    p.agentSentCommand = true
                    p.sentCommand = (command, Date())
                    // A tab restored at its prompt hasn't started its shell (that waits for it to be shown): start it
                    // now, or the command waited until someone looked.
                    (t.owner as? TabColumn)?.startInBackground(t)
                    return ProjectTools.reply("\(name)'s shell is starting; it runs that once it's ready.")
                }
                (t.owner as? TabColumn)?.startInBackground(t)
                return ProjectTools.reply("\(name) is still starting its first command; try again once it runs (read_tab).", error: true)
            }
            let running = (p.terminal.currentBlock?.state == .running) || p.pty?.hasForegroundJob == true
            if running {
                let what = p.terminal.currentBlock.map(\.command).flatMap { $0.isEmpty ? nil : $0 } ?? p.pty?.foregroundProcessName ?? "a command"
                return ProjectTools.reply("\(name) is still running \(what). Wait for it, type into it with input: true, or open another tab.", error: true)
            }
            p.agentSentCommand = true
            p.sentCommand = (command, Date())
            type(command, into: p)
            changed()
            return ProjectTools.reply("Running in \(name): \(command). read_tab \(name) for its output.")
        }
    }

    /// Types `text` and Return, as the user would (a paste when it's several lines).
    private static func type(_ text: String, into p: TerminalView) {
        if text.contains("\n") {
            p.sendPaste(text)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak p] in p?.send("\r") }
        } else {
            p.send(text + "\r")
        }
    }

    // MARK: read_tab

    /// A terminal's lines from `from` to `to` (absolute), wrapped lines joined, blank ones at the end dropped.
    static func text(_ term: Terminal, from: Int, to: Int) -> [String] {
        var lines: [String] = []
        var cur = ""
        guard from <= to else { return [] }
        for i in from...to {
            guard let l = term.line(abs: i) else { continue }
            cur += l.text(trim: !l.wrapped)
            if !l.wrapped { lines.append(cur); cur = "" }
        }
        if !cur.isEmpty { lines.append(cur) }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        return lines
    }

    /// Where read_tab's file: true puts a tab's output.
    static func outputFile(_ id: String) -> String {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("solanum-tabs")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return (dir as NSString).appendingPathComponent("\(id).txt")
    }

    static func readTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let t: TabSession
            switch projectTab(req.args["tab"] as? String, of: pane, to: .read) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let x): t = x.tab }
            // Its opener's own read makes a notice old news; its Lead's doesn't, as the worker still hasn't seen it.
            if t.opener?.pane == pane.paneID { t.opener?.lastRead = Date() }
            let want = min(400, max(1, (req.args["lines"] as? NSNumber)?.intValue ?? 60))
            let p = t.focusedPane, term = p.terminal
            let name = t.opener?.id ?? t.worker?.name ?? t.title
            let toFile = req.args["file"] as? Bool ?? false
            let onlyLast = req.args["last_command"] as? Bool ?? false

            // From where: everything kept, or the latest command's output (the one running, or the last to finish).
            let last = max(term.cursorAbs, term.firstAbs)
            var from = term.firstAbs
            var to = last
            if onlyLast, let b = term.blocks.last(where: { $0.state != .prompt && !$0.command.isEmpty }) {
                from = max(term.firstAbs, b.outputLine ?? b.commandLine ?? b.promptLine)
                if b.state == .finished, let e = b.endLine { to = min(last, e) }
            }
            if !toFile { from = max(from, to - want * 2) }
            var lines = text(term, from: from, to: to)
            if !toFile, lines.count > want { lines = Array(lines.suffix(want)) }

            var head = "\(name) (\(t.title)), in \(FilePaths.abbreviate(p.currentDirectory ?? "", home: NSHomeDirectory())): "
            if p.exited {
                head += "its shell has ended."
            } else if let c = p.pendingCommand {
                head += "starting; \(c) runs once its shell is ready."
            } else if let b = term.currentBlock, b.state == .running {
                head += "running \(b.command.isEmpty ? "a command" : b.command) for \(TerminalView.formatDuration(b.duration ?? 0))."
            } else if p.pty?.hasForegroundJob == true {
                head += "running \(p.pty?.foregroundProcessName ?? "a command")."
            } else if let b = term.blocks.last(where: { $0.state == .finished && !$0.command.isEmpty && !$0.restored }) {
                head += "at its prompt. The last command, \(b.command), exited \(b.exitCode ?? 0)" + (b.duration.map { " after \(TerminalView.formatDuration($0))" } ?? "") + "."
            } else {
                head += "at its prompt."
            }
            if term.usingAlt { head += " A full-screen program is showing; this is its screen." }

            if toFile {
                let path = outputFile(t.opener?.id ?? ProjectTools.cleanName(name) ?? "tab")
                do {
                    try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
                } catch {
                    return ProjectTools.reply("Couldn't write \(path): \(error.localizedDescription)", error: true)
                }
                let cut = from == term.firstAbs && term.firstAbs > 0 && !onlyLast
                return ProjectTools.reply(head + "\n\nSaved \(onlyLast ? "the latest command's output" : "its output") to \(path): \(lines.count) lines"
                    + (cut ? " (as far back as Solanum keeps; Settings › Scrollback sets how much)" : "")
                    + ". Search it (grep) or read it in parts; read_tab with file: true writes it afresh.")
            }
            return ProjectTools.reply(head + "\n\n" + (lines.isEmpty ? "(nothing printed yet)" : lines.joined(separator: "\n")))
        }
    }

    // MARK: Notices

    /// A tab's command finished (or its shell ended), for the agent that opened it.
    final class TabNote {
        weak var tab: TabSession?
        let text: String
        let ended: Date
        init(tab: TabSession, text: String, ended: Date) { self.tab = tab; self.text = text; self.ended = ended }
    }

    /// Notices waiting for each opener (by its pane id), the last finished command noted in each opened tab's pane, and
    /// when each agent last finished a turn.
    private static var tabNotes: [String: [TabNote]] = [:]
    private static var notedBlock: [String: Int] = [:]
    private static var notedEnd = Set<String>()
    static var turnEnded: [String: Date] = [:]
    private static var noteTimer: Timer?

    /// Every second, for a tab an agent opened: a command that's finished there since, or its shell ending, is noted
    /// for that agent.
    static func watchOpened(_ p: TerminalView) {
        guard let t = p.tab, let o = t.opener, p === t.focusedPane else { return }
        let name = "\(o.id) (\(t.title))"
        if p.exited {
            guard notedEnd.insert(p.paneID).inserted else { return }
            queue(TabNote(tab: t, text: "[Solanum] \(name): its shell ended. close_tab it, or open another.", ended: Date()), for: o.pane)
            return
        }
        guard let b = p.terminal.blocks.last(where: { $0.state == .finished }), notedBlock[p.paneID] != b.id else { return }
        notedBlock[p.paneID] = b.id
        guard !b.command.isEmpty, !b.isAgentSession, !b.restored, (b.endTime ?? Date()) >= o.opened else { return }
        let code = b.exitCode ?? 0
        var text = "[Solanum] \(name) finished: \(b.command) exited \(code)" + (b.duration.map { " after \(TerminalView.formatDuration($0))" } ?? "") + "."
        if let o = b.outputLine, let e = b.endLine {
            let tail = Self.text(p.terminal, from: max(o, e - 40), to: e).suffix(code == 0 ? 6 : 15)
            if !tail.isEmpty { text += " Its last lines:\n" + tail.map { "    " + $0 }.joined(separator: "\n") }
        }
        text += "\n(read_tab \(o.id) for more; file: true saves all of it.)"
        queue(TabNote(tab: t, text: text, ended: b.endTime ?? Date()), for: o.pane)
    }

    private static func queue(_ n: TabNote, for pane: String) {
        tabNotes[pane, default: []].append(n)
        guard noteTimer == nil else { return }
        noteTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { t in
            deliverTabNotes()
            if tabNotes.isEmpty { t.invalidate(); noteTimer = nil }
        }
    }

    /// Pastes each agent's waiting notices into its Claude Code once it's finished its turn and the user isn't typing
    /// there (as workers' reports go to a Lead; a Lead's go with those). One it has read the tab since is dropped.
    static func deliverTabNotes() {
        for (id, notes) in tabNotes {
            let live = notes.filter { n in n.tab.map { t in (t.opener?.lastRead ?? .distantPast) < n.ended } ?? false }
            guard !live.isEmpty, let p = allPanes.first(where: { $0.paneID == id }), !p.exited else { tabNotes[id] = nil; continue }
            if let proj = p.tab?.group?.project, proj.leadPane == id {
                proj.pending += live.map(\.text)
                tabNotes[id] = nil
                deliverSoon()
                continue
            }
            tabNotes[id] = live
            p.updateAgent()
            let stopped = turnEnded[id] ?? live.map(\.ended).min()
            guard p.pty?.foregroundAgent == .claude || p.devPretendingClaude, ProjectReports.canDeliver(
                leadDone: p.agent?.status == .done, bracketed: p.terminal.bracketedPaste || p.devPretendingClaude,
                quietFor: Date().timeIntervalSince(p.lastOutputAt), lastKey: p.lastKeyAt, stoppedAt: stopped, aside: p.sidePanelUp) else { continue }
            tabNotes[id] = nil
            turnEnded[id] = nil
            // Headless test runs: said, not typed into the shell pretending to be Claude Code.
            if p.devPretendingClaude {
                FileHandle.standardError.write("delivered to \(p.tab?.title ?? id):\n\(ProjectReports.message(live.map(\.text)))\n--\n".data(using: .utf8)!)
                continue
            }
            p.sendPaste(ProjectReports.message(live.map(\.text)))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak p] in p?.send("\r") }
        }
    }

    // MARK: rename_tab

    static func renameTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req), let own = pane.tab else { return notInSolanum }
            let title = (req.args["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = (req.args["tab"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var target: TabSession?
            if key.isEmpty {
                target = own
            } else if case .success(let t) = ownTab(key, of: pane) {
                target = t
            } else if own.worker == nil, let g = own.group, g.project != nil, let c = own.owner as? TabColumn {
                // A Lead's workers, by name.
                target = c.tabs(in: g).first { $0.worker?.name == key || $0.title.caseInsensitiveCompare(key) == .orderedSame }
            }
            if target == nil, key.caseInsensitiveCompare(own.title) == .orderedSame { target = own }
            guard let t = target, let c = t.owner as? TabColumn else {
                if case .failure(let e) = ownTab(key, of: pane) { return ProjectTools.reply(e.message, error: true) }
                return ProjectTools.reply("There's no tab \(key) you can rename.", error: true)
            }
            let was = t.title
            c.renameTab(t, to: title)
            changed()
            return ProjectTools.reply(title.isEmpty ? "\(was) is back to its own name, \(t.title)." : "Renamed \(was) to \(title).")
        }
    }

    // MARK: close_tab

    /// How close_tab names a tab an agent opened.
    static func closeName(_ t: TabSession) -> String { ProjectTabs.Tab(id: t.opener?.id, title: t.title).name }

    static func closeTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let t: TabSession, name: String
            switch projectTab(req.args["tab"] as? String, of: pane, to: .close) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let x): (t, name) = x }
            guard let c = t.owner as? TabColumn else { return ProjectTools.reply("Couldn't close it.", error: true) }
            // What a worker that's closed had opened stays, and is still the Lead's to close.
            var left = ""
            if t.worker != nil {
                left = ProjectTabs.leftOpen(t.panes.flatMap { opened(by: $0) }.map(closeName))
            }
            t.terminateAll()
            c.tabDidClose(t)
            changed()
            return ProjectTools.reply("Closed \(name)." + left)
        }
    }
}
