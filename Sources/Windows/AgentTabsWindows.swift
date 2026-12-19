import Foundation

// Tabs an agent opens on Windows (the Mac's AgentTabs.swift; the tools' definitions are in Core's ProjectTools): a
// terminal tab beside the agent's, opened in the background, for what the user should see or what keeps running (a dev
// server, a watcher, a log tail). Each remembers who opened it (TabOpener, in ProjectBook), so only that agent can type
// into it (its project's Lead can read and close it too), and it's told when a command there finishes.

extension Projects {
    /// The last tab id given (open_tab's, and open_file's in ShowingTools.swift).
    private(set) static var tabCount = 0

    /// A tab's id taken (restored ones too), so new ones count on from it.
    static func noteTabID(_ id: String) {
        if id.hasPrefix("tab-"), let n = Int(id.dropFirst(4)) { tabCount = max(tabCount, n) }
    }

    /// The pane that opened `tab`, if it's still there.
    static func opener(of tab: TerminalPane) -> TerminalPane? {
        ProjectBook.opener(of: tab).flatMap { pane($0.pane) }
    }

    /// A coding agent (an Antigravity, a Codex, a Claude Code) started in `tab`, which a project's Lead opened: the tab
    /// becomes one of the project's workers, as one that joined does (its report each time it finishes a turn,
    /// tell_worker and answer_worker reach it, and letting it go leaves the tab). The Lead's told.
    static func agentStarted(inOpened tab: TerminalPane) {
        guard let o = ProjectBook.opener(of: tab), let lead = pane(o.pane), let p = ProjectBook.led(by: lead), let g = p.group,
              let window = lead.host, tab.host === window else { return }
        let others = p.workers.filter { $0.pane != nil }.map(\.name)
        var name = ProjectTools.cleanName(o.id.hasPrefix("tab-") ? title(tab) : o.id) ?? ProjectTools.cleanName(title(tab)) ?? "worker"
        if others.contains(name) { name = (2...99).map { "\(name)-\($0)" }.first { !others.contains($0) } ?? name }
        let kind = tab.agent?.kind.name ?? "An agent"
        let command = tab.terminal.currentBlock?.command ?? ""
        let info = WorkerInfo(name: name, task: command.isEmpty ? "\(kind), started in a tab you opened" : "\(kind): \(command)", pane: tab)
        info.joined = true
        let taken = Set(p.workers.filter { $0.pane != nil }.map(\.index))
        info.index = (1...ProjectTools.maxWorkers + 4).first { !taken.contains($0) } ?? 1
        if tab.group !== g { window.regroupForProject(tab, into: g) }
        ProjectBook.removeOpener(of: tab)
        p.workers.append(info)
        changed()
        p.pending.append("[Solanum] \(kind), which you started in the tab \"\(title(tab))\", is now your worker \"\(name)\": each time it finishes a turn its report comes to you (what's on its screen, as it keeps no transcript Solanum reads), and tell_worker or answer_worker reach it. Discarding it lets it go, leaving its tab; discard_worker with close: true ends it and closes its tab.")
        deliverSoon()
    }

    /// A tab the caller opened, by its id or its name.
    private static func ownTab(_ key: String?, of pane: TerminalPane) -> Result<(tab: TerminalPane, opener: TabOpener), ProjectTools.ProjectError> {
        let k = (key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return .failure(.init("Say which tab: its id from open_tab, or its name.")) }
        let mine = ProjectBook.openers.filter { $0.pane == pane.paneID && $0.tab != nil }.sorted { $0.opened < $1.opened }
        if let o = mine.first(where: { $0.id == k }) ?? mine.last(where: { $0.tab.map(title)?.caseInsensitiveCompare(k) == .orderedSame }), let t = o.tab {
            return .success((t, o))
        }
        if ProjectBook.openers.contains(where: { $0.id == k || $0.tab.map(title)?.caseInsensitiveCompare(k) == .orderedSame }) {
            return .failure(.init("\(k) isn't a tab you opened: you can only run commands in or rename the tabs you opened (open_tab). A project's Lead can read and close any in its project (read_tab, close_tab), and ask a worker to run something in its own (tell_worker)."))
        }
        let list = mine.map { "\($0.id) (\($0.tab.map(title) ?? ""))" }
        return .failure(.init("There's no tab \(k) open." + (list.isEmpty ? " You haven't opened any (open_tab)." : " Yours: " + list.joined(separator: ", ") + ".")))
    }

    /// A tab the caller may close or read (ProjectTabs): one it opened or, for a project's Lead, any in its project; and how
    /// the tools name it.
    private static func projectTab(_ key: String?, of pane: TerminalPane, to use: ProjectTabs.Use) -> Result<(tab: TerminalPane, name: String), ProjectTools.ProjectError> {
        // A Lead's project: its group's tabs, those its workers opened wherever they are, and those it let go.
        let project = ProjectBook.led(by: pane)
        let letGo = project?.letGo ?? [:]
        let members = Set(letGo.keys).union(project?.workers.compactMap { $0.pane?.paneID } ?? [])
        let all = allPanes
        let listed = all.map { t -> ProjectTabs.Tab in
            let o = ProjectBook.opener(of: t), w = project?.workers.first { $0.pane === t }
            let of = ProjectBook.project(for: t.group) ?? ProjectBook.project(of: t)
            let here = project != nil && (w != nil || of === project)
            // Let go, and nobody else's since: not in (or leading) another project.
            let gone = w == nil && of == nil ? letGo[t.paneID] : nil
            let theirs = o.map { members.contains($0.pane) } == true && (of == nil || here)
            return ProjectTabs.Tab(id: o?.id, title: title(t), worker: w?.name ?? gone, mine: o?.pane == pane.paneID,
                                   inProject: t !== pane && (here || gone != nil || theirs), needsDiscard: w?.joined == false)
        }
        return ProjectTabs.find(key, in: listed, leads: project != nil, to: use).map { (all[$0], listed[$0].name) }
    }

    // MARK: open_tab

    static func openTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let window = pane.host, let mineAt = window.panes.firstIndex(where: { $0 === pane }) else {
                return ProjectTools.reply("This tab can't open tabs.", error: true)
            }
            let here = folder(of: pane) ?? home
            var cwd = here
            if let raw = (req.args["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                let expanded = raw == "~" ? home : raw.hasPrefix("~/") || raw.hasPrefix("~\\") ? home + "\\" + raw.dropFirst(2) : raw
                cwd = windowsPath(ProjectPaths.resolve(expanded, in: here))
                var dir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: cwd, isDirectory: &dir), dir.boolValue else {
                    return ProjectTools.reply("There's no folder \(cwd).", error: true)
                }
            }
            let title = (req.args["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let command = (req.args["command"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let focus = req.args["focus"] as? Bool ?? false
            // Lit for the user once it's open (highlight_tab's note: ShowingTools.swift).
            var lightNote: String?
            switch highlightArg(req) {
            case .failure(let e)?: return ProjectTools.reply(e.message, error: true)
            case .success(let n)?: lightNote = n
            case nil: break
            }
            let tabs = window.panes

            // Where it goes: after the caller's group (or the caller, and the tabs it opened beside it), or at the end
            // of the group asked for.
            func end(of g: TabGroup) -> Int { (tabs.lastIndex { $0.group === g } ?? tabs.count - 1) + 1 }
            func besideCaller() -> Int {
                if let g = pane.group { return end(of: g) }
                var at = mineAt + 1
                while at < tabs.count, tabs[at].group == nil, ProjectBook.opener(of: tabs[at])?.pane == pane.paneID { at += 1 }
                return at
            }
            let asked = (req.args["group"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var group: TabGroup?
            var at: Int
            var made = false
            switch asked.lowercased() {
            case "":
                group = pane.group
                at = besideCaller()
            case "none":
                at = besideCaller()
            default:
                if let g = TabGroupOps.groups(in: tabs).first(where: { $0.name.caseInsensitiveCompare(asked) == .orderedSame }) {
                    group = g
                    at = end(of: g)
                } else {
                    let g = TabGroup(color: TabGroupOps.nextColor(in: tabs))
                    g.name = asked
                    group = g
                    made = true
                    at = besideCaller()
                }
            }

            let id = "tab-\(tabCount + 1)"
            noteTabID(id)
            guard let new = window.openProjectTab(cwd: cwd, at: min(at, tabs.count), column: pane.column, group: group, select: focus) else {
                return ProjectTools.reply("Couldn't open a tab.", error: true)
            }
            if !title.isEmpty { new.customTitle = title }
            ProjectBook.addOpener(TabOpener(pane: pane.paneID, id: id, tab: new))
            if !command.isEmpty { new.pendingCommand = command; new.agentSentCommand = true; new.sentCommand = (command, Date()) }
            changed()

            var text = "Opened \(id)" + (title.isEmpty ? "" : " (\"\(title)\")")
            if let g = group {
                text += made ? " in a new group, \(g.name)" : g === pane.group ? " beside you, in your group" + (g.name.isEmpty ? "" : " \(g.name)") : " in the group \(g.name)"
            } else {
                text += pane.group == nil ? " beside you" : " outside any group"
            }
            text += ", in \(abbreviate(cwd))"
            text += command.isEmpty ? ", at a shell prompt." : ", running: \(command)"
            text += focus ? " It's showing now." : " It opened in the background; it shows under you in the Agents side."
            text += " read_tab \(id) for its output."
            if let n = lightNote { text += " " + highlight(new, .set(n), by: pane) }
            return ProjectTools.reply(text)
        }
    }

    // MARK: run_in_tab

    static func runInTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let t: TerminalPane, o: TabOpener
            switch ownTab(req.args["tab"] as? String, of: pane) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let x): (t, o) = x }
            let command = req.args["command"] as? String ?? ""
            guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ProjectTools.reply("Give the command to run.", error: true) }
            let name = o.id
            if t.host == nil { return ProjectTools.reply("\(name)'s shell has ended; close it and open another.", error: true) }
            if req.args["input"] as? Bool ?? false {
                t.agentSentCommand = true
                type(command, into: t)
                return ProjectTools.reply("Typed into \(name). read_tab \(name) to see what it did.")
            }
            // Its shell hasn't reached its first prompt yet (just opened, or just restored): the command waits for it.
            if t.pendingCommand != nil || t.terminal.currentBlock == nil {
                if t.pendingCommand == nil {
                    t.pendingCommand = command
                    t.agentSentCommand = true
                    t.sentCommand = (command, Date())
                    return ProjectTools.reply("\(name)'s shell is starting; it runs that once it's ready.")
                }
                return ProjectTools.reply("\(name) is still starting its first command; try again once it runs (read_tab).", error: true)
            }
            if t.terminal.currentBlock?.state == .running || t.terminal.usingAlt {
                let what = t.terminal.currentBlock.map(\.command).flatMap { $0.isEmpty ? nil : $0 } ?? TerminalWindow.runningProgram(in: t) ?? "a command"
                return ProjectTools.reply("\(name) is still running \(what). Wait for it, type into it with input: true, or open another tab.", error: true)
            }
            t.agentSentCommand = true
            t.sentCommand = (command, Date())
            type(command, into: t)
            changed()
            return ProjectTools.reply("Running in \(name): \(command). read_tab \(name) for its output.")
        }
    }

    /// Types `text` and Return, as the user would (a paste when it's several lines).
    private static func type(_ text: String, into p: TerminalPane) {
        if text.contains("\n") {
            p.sendPaste(text)
            later(0.15) { [weak p] in p?.sendKeys("\r") }
        } else {
            p.sendKeys(text + "\r")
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
        let dir = WindowsPath.join(tempFolder, "solanum-tabs")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return WindowsPath.join(dir, "\(id).txt")
    }

    static func readTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let t: TerminalPane
            switch projectTab(req.args["tab"] as? String, of: pane, to: .read) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let x): t = x.tab }
            // Its opener's own read makes a notice old news; its Lead's doesn't, as the worker still hasn't seen it.
            let o = ProjectBook.opener(of: t)
            if o?.pane == pane.paneID { o?.lastRead = Date() }
            let want = min(400, max(1, (req.args["lines"] as? NSNumber)?.intValue ?? 60))
            let term = t.terminal
            let name = o?.id ?? ProjectBook.worker(t)?.worker.name ?? title(t)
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

            var head = "\(name) (\(title(t))), in \(abbreviate(folder(of: t) ?? "")): "
            if t.host == nil {
                head += "its shell has ended."
            } else if let c = t.pendingCommand {
                head += "starting; \(c) runs once its shell is ready."
            } else if let b = term.currentBlock, b.state == .running {
                head += "running \(b.command.isEmpty ? "a command" : b.command) for \(NoticeRules.formatDuration(b.duration ?? 0))."
            } else if term.currentBlock == nil, let prog = TerminalWindow.runningProgram(in: t) {
                head += "running \(prog)."
            } else if let b = term.blocks.last(where: { $0.state == .finished && !$0.command.isEmpty && !$0.restored }) {
                head += "at its prompt. The last command, \(b.command), exited \(b.exitCode ?? 0)" + (b.duration.map { " after \(NoticeRules.formatDuration($0))" } ?? "") + "."
            } else {
                head += "at its prompt."
            }
            if term.usingAlt { head += " A full-screen program is showing; this is its screen." }

            if toFile {
                let path = outputFile(o?.id ?? ProjectTools.cleanName(name) ?? "tab")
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
        weak var tab: TerminalPane?
        let opener: TabOpener
        let text: String
        let ended: Date
        init(tab: TerminalPane?, opener: TabOpener, text: String, ended: Date) { self.tab = tab; self.opener = opener; self.text = text; self.ended = ended }
    }

    /// Notices waiting for each opener (by its pane id), the last finished command noted in each opened tab, and when
    /// each agent last finished a turn.
    static var tabNotes: [String: [TabNote]] = [:]
    private static var notedBlock: [String: Int] = [:]
    static var turnEnded: [String: Date] = [:]
    static var notesAt: Date?
    /// Tabs closed by close_tab (their opener's, or its project's Lead's): their ending isn't news.
    private static var closedByOpener = Set<String>()

    /// Every second, for a tab an agent opened: a command that's finished there since is noted for that agent.
    static func watchOpened(_ p: TerminalPane, _ o: TabOpener) {
        let name = "\(o.id) (\(title(p)))"
        guard let b = p.terminal.blocks.last(where: { $0.state == .finished }), notedBlock[p.paneID] != b.id else { return }
        notedBlock[p.paneID] = b.id
        guard !b.command.isEmpty, !b.isAgentSession, !b.restored, (b.endTime ?? Date()) >= o.opened else { return }
        let code = b.exitCode ?? 0
        var text = "[Solanum] \(name) finished: \(b.command) exited \(code)" + (b.duration.map { " after \(NoticeRules.formatDuration($0))" } ?? "") + "."
        if let out = b.outputLine, let e = b.endLine {
            let tail = Self.text(p.terminal, from: max(out, e - 40), to: e).suffix(code == 0 ? 6 : 15)
            if !tail.isEmpty { text += " Its last lines:\n" + tail.map { "    " + $0 }.joined(separator: "\n") }
        }
        text += "\n(read_tab \(o.id) for more; file: true saves all of it.)"
        queue(TabNote(tab: p, opener: o, text: text, ended: b.endTime ?? Date()), for: o.pane)
    }

    /// An opened tab's shell ended (its tab closes with it), unless its opener closed it.
    static func openedTabEnded(_ p: TerminalPane) {
        guard let o = ProjectBook.opener(of: p) else { return }
        if closedByOpener.remove(p.paneID) != nil { return }
        queue(TabNote(tab: nil, opener: o, text: "[Solanum] \(o.id) (\(title(p))): its shell ended, and its tab closed. open_tab opens another.", ended: Date()), for: o.pane)
    }

    private static func queue(_ n: TabNote, for pane: String) {
        tabNotes[pane, default: []].append(n)
        if notesAt == nil { notesAt = Date().addingTimeInterval(3) }
    }

    /// Pastes each agent's waiting notices into its Claude Code once it's finished its turn and the user isn't typing
    /// there (as workers' reports go to a Lead; a Lead's go with those). One it has read the tab since is dropped.
    static func deliverTabNotes() {
        for (id, notes) in tabNotes {
            let live = notes.filter { n in (n.opener.lastRead ?? .distantPast) < n.ended }
            guard !live.isEmpty, let p = pane(id) else { tabNotes[id] = nil; continue }
            if let proj = ProjectBook.led(by: p) {
                proj.pending += live.map(\.text)
                tabNotes[id] = nil
                deliverSoon()
                continue
            }
            tabNotes[id] = live
            p.refreshAgent()
            let stopped = turnEnded[id] ?? live.map(\.ended).min()
            guard runsClaude(p), ProjectReports.canDeliver(
                leadDone: p.agent?.status == .done, bracketed: true,
                quietFor: Date().timeIntervalSince(p.lastOutputAt), lastKey: p.lastKeyAt, stoppedAt: stopped, aside: p.sidePanelUp) else { continue }
            tabNotes[id] = nil
            turnEnded[id] = nil
            p.sendPaste(ProjectReports.message(live.map(\.text)))
            later(0.4) { [weak p] in p?.sendKeys("\r") }
        }
    }

    // MARK: rename_tab

    static func renameTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let newTitle = (req.args["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = (req.args["tab"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var target: TerminalPane?
            if key.isEmpty {
                target = pane
            } else if case .success(let x) = ownTab(key, of: pane) {
                target = x.tab
            } else if let p = ProjectBook.led(by: pane) {
                // A Lead's workers, by name.
                target = p.workers.first { $0.name == key || $0.pane.map(title)?.caseInsensitiveCompare(key) == .orderedSame }?.pane
            }
            if target == nil, key.caseInsensitiveCompare(title(pane)) == .orderedSame { target = pane }
            guard let t = target else {
                if case .failure(let e) = ownTab(key, of: pane) { return ProjectTools.reply(e.message, error: true) }
                return ProjectTools.reply("There's no tab \(key) you can rename.", error: true)
            }
            let was = title(t)
            t.customTitle = newTitle.isEmpty ? nil : newTitle
            changed()
            return ProjectTools.reply(newTitle.isEmpty ? "\(was) is back to its own name, \(title(t))." : "Renamed \(was) to \(newTitle).")
        }
    }

    // MARK: close_tab

    /// How close_tab names a tab an agent opened.
    static func closeName(_ t: TerminalPane) -> String { ProjectTabs.Tab(id: ProjectBook.opener(of: t)?.id, title: title(t)).name }

    static func closeTab(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let t: TerminalPane, name: String
            switch projectTab(req.args["tab"] as? String, of: pane, to: .close) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let x): (t, name) = x }
            guard let host = t.host else { return ProjectTools.reply("Couldn't close it.", error: true) }
            // What a worker that's closed had opened stays, and is still the Lead's to close.
            var left = ""
            if let p = ProjectBook.led(by: pane), let w = p.workers.first(where: { $0.pane === t }) {
                p.letGo[t.paneID] = w.name
                left = ProjectTabs.leftOpen(ProjectBook.opened(by: t).map(closeName))
                release(w, from: p)
            }
            if ProjectBook.opener(of: t) != nil { closedByOpener.insert(t.paneID) }
            host.closePane(t)
            changed()
            return ProjectTools.reply("Closed \(name)." + left)
        }
    }
}
