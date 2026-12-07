import AppKit

// Tabs an agent opens (open_tab, run_in_tab, read_tab, rename_tab, close_tab; their definitions are in
// ProjectTools.swift): a terminal tab beside the agent's, opened in the background, for what the user should see or
// what keeps running (a dev server, a watcher, a log tail). Each remembers who opened it (TabOpener), so the Agents
// side lists it under that agent and the pill's list under its row, and only that agent can type into, read or close it.

/// Who opened a tab (open_tab): the agent's pane, the id the tools know it by, and when.
final class TabOpener {
    let pane: String
    let id: String
    let opened: Date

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
        if p.exited { return ("ended", .ended) }
        if let c = p.pendingCommand { return ("starting " + Self.short(c), .starting) }
        let t = p.terminal
        if let b = t.currentBlock, b.state == .running {
            return ("running · " + TerminalView.formatDuration(b.duration ?? 0), .running)
        }
        if p.pty?.hasForegroundJob == true { return ("running " + (p.pty?.foregroundProcessName ?? ""), .running) }
        if let b = t.blocks.last(where: { $0.state == .finished && !$0.command.isEmpty }) {
            let code = b.exitCode ?? 0
            return (code == 0 ? "✓ done" : "✗ exited \(code)", code == 0 ? .ok : .failed)
        }
        return ("shell", .idle)
    }

    private static func short(_ s: String) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > 40 ? String(one.prefix(39)) + "…" : one
    }
}

extension Projects {
    private static var tabCount = 0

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
            return .failure(.init("\(k) isn't a tab you opened: you can only run in, read and close the tabs you opened (open_tab)."))
        }
        let list = mine.map { "\($0.opener?.id ?? "") (\($0.title))" }
        return .failure(.init("There's no tab \(k) open." + (list.isEmpty ? " You haven't opened any (open_tab)." : " Yours: " + list.joined(separator: ", ") + ".")))
    }

    // MARK: open_tab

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

            // Where it goes: after the caller's group (or the caller, and the tabs it opened beside it), or at the end
            // of the group asked for.
            func end(of g: TabGroup) -> Int { (column.tabs.lastIndex { $0.group === g } ?? column.tabs.count - 1) + 1 }
            func besideCaller() -> Int {
                if let g = tab.group { return end(of: g) }
                var at = mineAt + 1
                while at < column.tabs.count, column.tabs[at].group == nil, column.tabs[at].opener?.pane == pane.paneID { at += 1 }
                return at
            }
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
            if !command.isEmpty { new.focusedPane.pendingCommand = command }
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
            return ProjectTools.reply(text)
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
                type(command, into: p)
                return ProjectTools.reply("Typed into \(name). read_tab \(name) to see what it did.")
            }
            if p.pendingCommand != nil || !p.hasStarted {
                if p.pendingCommand == nil { p.pendingCommand = command; return ProjectTools.reply("\(name)'s shell is starting; it runs that once it's ready.") }
                return ProjectTools.reply("\(name) is still starting its first command; try again once it runs (read_tab).", error: true)
            }
            let running = (p.terminal.currentBlock?.state == .running) || p.pty?.hasForegroundJob == true
            if running {
                let what = p.terminal.currentBlock.map(\.command).flatMap { $0.isEmpty ? nil : $0 } ?? p.pty?.foregroundProcessName ?? "a command"
                return ProjectTools.reply("\(name) is still running \(what). Wait for it, type into it with input: true, or open another tab.", error: true)
            }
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

    static func readTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let t: TabSession
            switch ownTab(req.args["tab"] as? String, of: pane) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let x): t = x }
            let want = min(400, max(1, (req.args["lines"] as? NSNumber)?.intValue ?? 60))
            let p = t.focusedPane, term = p.terminal
            let name = t.opener?.id ?? t.title

            // Its last lines, wrapped lines joined, blank ones at the end dropped.
            var lines: [String] = []
            var cur = ""
            let last = max(term.cursorAbs, term.firstAbs)
            for i in max(term.firstAbs, last - want * 2)...last {
                guard let l = term.line(abs: i) else { continue }
                cur += l.text(trim: !l.wrapped)
                if !l.wrapped { lines.append(cur); cur = "" }
            }
            if !cur.isEmpty { lines.append(cur) }
            while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
            if lines.count > want { lines = Array(lines.suffix(want)) }

            var head = "\(name) (\(t.title)), in \(FilePaths.abbreviate(p.currentDirectory ?? "", home: NSHomeDirectory())): "
            if p.exited {
                head += "its shell has ended."
            } else if let c = p.pendingCommand {
                head += "starting; \(c) runs once its shell is ready."
            } else if let b = term.currentBlock, b.state == .running {
                head += "running \(b.command.isEmpty ? "a command" : b.command) for \(TerminalView.formatDuration(b.duration ?? 0))."
            } else if p.pty?.hasForegroundJob == true {
                head += "running \(p.pty?.foregroundProcessName ?? "a command")."
            } else if let b = term.blocks.last(where: { $0.state == .finished && !$0.command.isEmpty }) {
                head += "at its prompt. The last command, \(b.command), exited \(b.exitCode ?? 0)" + (b.duration.map { " after \(TerminalView.formatDuration($0))" } ?? "") + "."
            } else {
                head += "at its prompt."
            }
            if term.usingAlt { head += " A full-screen program is showing; this is its screen." }
            return ProjectTools.reply(head + "\n\n" + (lines.isEmpty ? "(nothing printed yet)" : lines.joined(separator: "\n")))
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

    static func closeTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let t: TabSession
            switch ownTab(req.args["tab"] as? String, of: pane) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let x): t = x }
            guard let c = t.owner as? TabColumn else { return ProjectTools.reply("Couldn't close it.", error: true) }
            let name = "\(t.opener?.id ?? "") (\(t.title))"
            t.terminateAll()
            c.tabDidClose(t)
            changed()
            return ProjectTools.reply("Closed \(name).")
        }
    }
}
