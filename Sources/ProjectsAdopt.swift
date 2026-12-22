import AppKit

/// Linking tabs to a project after the fact, so nothing has to be started again: the Lead takes on a Claude Code session
/// in another tab as a worker (adopt_worker), or the user does from a tab's menu (Make Worker of …); a tab running Claude
/// Code takes over a group whose Lead is gone (Make Lead of This Group); a worker is let go (Let Go of Worker). A worker
/// taken on this way is like one that joined (join_project): its folder and branch are its own, never removed.
extension Projects {
    /// The pane in `tab` running Claude Code, if one is.
    static func claudePane(_ tab: TabSession) -> TerminalView? {
        tab.panes.first { $0.agent?.kind == .claude } ?? tab.panes.first { $0.terminal.currentBlock?.isAgentSession == true }
    }

    /// `p`'s Lead, while it's still in the project's group.
    static func liveLead(_ p: ProjectInfo, in g: TabGroup) -> TabSession? {
        guard let lead = p.lead, lead.group === g, lead.owner is TabColumn else { return nil }
        return lead
    }

    /// The projects in `wc` that have their Lead, each once.
    static func projects(in wc: TerminalWindowController) -> [ProjectInfo] {
        var seen = Set<ObjectIdentifier>()
        return wc.allTabs.compactMap { t -> ProjectInfo? in
            guard let g = t.group, let p = g.project, liveLead(p, in: g) === t else { return nil }
            return seen.insert(ObjectIdentifier(p)).inserted ? p : nil
        }
    }

    /// Makes `tab` (Claude Code in `pane`) its group's Lead: of the project there, when its Lead is gone (or was moved
    /// out of the group), else of a new one, as New Project Here makes. A group with a Lead of its own keeps it.
    static func takeLead(_ tab: TabSession, pane: TerminalView, column: TabColumn) -> Result<ProjectInfo, ProjectTools.ProjectError> {
        if let g = tab.group, let p = g.project {
            if p.leadPane == pane.paneID, p.lead === tab { return .success(p) }
            if let lead = liveLead(p, in: g), lead !== tab {
                return .failure(.init("\"\(p.name)\" has a Lead already: \(lead.customTitle ?? lead.title)."))
            }
            if let w = tab.worker {
                for x in tab.panes { p.letGo[x.paneID] = w.name }
                tab.worker = nil
            }
            p.lead = tab
            p.leadPane = pane.paneID
            p.leadSession = session(of: pane)
            pane.updateAgent()
            p.leadStoppedAt = pane.agent?.status == .done ? Date() : nil
            column.refreshTabBar()
            AgentsRunning.shared.setNeedsRefresh()
            startLive()
            NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil)
            let workers = column.tabs(in: g).compactMap { $0.worker?.name }
            notice(NoticeRules.relinked("Now the Lead of \(p.name)", place: place(tab),
                                        detail: workers.isEmpty ? "Workers it takes on report here" : "Its workers report here: " + workers.joined(separator: ", ")), about: tab)
            if !workers.isEmpty {
                p.pending.append("[Solanum] You're now the Lead of \"\(p.name)\", taking over its group: its workers (\(workers.joined(separator: ", "))) report to you. project_status shows where each is.")
                deliverSoon()
            }
            return .success(p)
        }
        makeProject(tab, pane: pane, column: column, folder: pane.currentDirectory ?? NSHomeDirectory(), undoable: false)
        guard let p = tab.group?.project else { return .failure(.init("Couldn't make this tab a Lead.")) }
        notice(NoticeRules.relinked("Now the Lead of \(p.name)", place: place(tab), detail: "Workers it takes on report here"), about: tab)
        return .success(p)
    }

    /// The checkout `here` is on, when it's another than the Lead's (its own worktree or clone, on a branch): one the Lead
    /// can see and merge. Runs git: off the main thread.
    static func ownCheckout(here: String, leadFolder: String) -> ProjectTools.Worktree? {
        let mine = sh("git rev-parse --show-toplevel && git rev-parse --abbrev-ref HEAD", in: here, timeout: 10)
        let leads = sh("git rev-parse --show-toplevel && git rev-parse HEAD", in: leadFolder, timeout: 10)
        let m = mine.out.split(separator: "\n").map(String.init), l = leads.out.split(separator: "\n").map(String.init)
        guard mine.ok, leads.ok, m.count == 2, l.count == 2, m[0] != l[0], m[1] != "HEAD" else { return nil }
        let base = sh("git merge-base HEAD \(shellQuote(l[1])) 2>/dev/null", in: here, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? nil : ProjectTools.Worktree(branch: m[1], folder: m[0], base: base)
    }

    /// Makes `tab` a worker in `p` (main thread): into the project's group after its last tab (from the other column
    /// too), with the tabs it opened, and out of the project it was in before (whose Lead is told). What it was told
    /// to do (`task`) is the Lead's context for it. Its name, or why not.
    static func attach(_ tab: TabSession, to p: ProjectInfo, name wanted: String?, task: String, worktree: ProjectTools.Worktree?)
        -> Result<String, ProjectTools.ProjectError> {
        guard let leadTab = p.lead, let leadColumn = leadTab.owner as? TabColumn, let g = leadTab.group, g.project === p,
              let column = tab.owner as? TabColumn else { return .failure(.init("The project's Lead is gone.")) }
        guard column.owner === leadColumn.owner else {
            return .failure(.init("That tab is in another window: move it into the Lead's window (drag it there) first."))
        }
        guard tab !== leadTab else { return .failure(.init("That's the Lead's own tab.")) }
        let before = tab.worker
        // Out of the project it was in, whose Lead hears of it.
        if let old = tab.group?.project, old !== p, let w = before {
            for x in tab.panes { old.letGo[x.paneID] = w.name }
            old.pending.append("[Solanum] \"\(w.name)\" is now a worker in \"\(p.name)\"; it's no longer yours.")
        }
        let others = leadColumn.tabs(in: g).filter { $0 !== tab }.compactMap { $0.worker?.name }
        var name = wanted.flatMap(ProjectTools.cleanName) ?? before?.name ?? ProjectTools.cleanName(tab.customTitle ?? tab.title) ?? "worker"
        if others.contains(name) { name = (2...99).map { "\(name)-\($0)" }.first { !others.contains($0) } ?? name }
        // Into the project's group, after its last tab.
        if column !== leadColumn {
            column.detach(tab)
            leadColumn.adopt(tab, keepGroup: true, at: (leadColumn.tabs.lastIndex { $0.group === g } ?? leadColumn.tabs.count - 1) + 1)
        } else if tab.group !== g, let from = column.tabs.firstIndex(of: tab), let last = column.tabs.lastIndex(where: { $0.group === g }) {
            column.moveTab(from: from, to: from < last ? last : last + 1)
        }
        tab.group = g
        // A tab an agent opened is its own now: a worker, not one of the Lead's tabs.
        tab.opener = nil
        // The tabs it opened (a dev server, a test run) come along, right after it.
        let paneIDs = Set(tab.panes.map(\.paneID))
        var after = tab
        for c in [column, leadColumn] {
            for opened in c.tabs where opened.opener.map({ paneIDs.contains($0.pane) }) ?? false && opened.group !== g && opened.worker == nil {
                if c !== leadColumn {
                    c.detach(opened)
                    leadColumn.adopt(opened, keepGroup: true, at: (leadColumn.tabs.firstIndex(of: after) ?? leadColumn.tabs.count - 1) + 1)
                } else if let from = leadColumn.tabs.firstIndex(of: opened), let to = leadColumn.tabs.firstIndex(of: after) {
                    leadColumn.moveTab(from: from, to: from < to ? to : to + 1)
                }
                opened.group = g
                after = opened
            }
        }
        let info = WorkerInfo(name: name, task: task.isEmpty ? (before?.task ?? "") : task, worktree: before?.worktree ?? worktree)
        // One the Lead started keeps what was its; anything else is its own, as one that joined.
        info.joined = before?.joined ?? true
        info.keepsFolder = before?.keepsFolder ?? false
        info.claims = before?.claims ?? []
        info.reports = before?.reports ?? true
        let pane = claudePane(tab) ?? tab.focusedPane
        info.session = session(of: pane) ?? before?.session
        let taken = Set(leadColumn.tabs(in: g).filter { $0 !== tab }.compactMap { $0.worker?.index })
        info.index = (1...ProjectTools.maxWorkers + 4).first { !taken.contains($0) } ?? 1
        p.giveColor(name, live: Set(others + [name]))
        p.letGo = p.letGo.filter { !paneIDs.contains($0.key) }
        tab.worker = info
        leadColumn.refreshTabBar()
        if column !== leadColumn { column.refreshTabBar() }
        AgentsRunning.shared.setNeedsRefresh()
        startLive()
        NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil)
        deliverSoon()
        notice(NoticeRules.relinked("Now a worker in \(p.name)", place: place(tab), detail: "As \(name), reporting to the Lead (\(leadTab.customTitle ?? leadTab.title))"), about: tab)
        return .success(name)
    }

    /// "Group › Tab", as a chat's card names its tab.
    private static func place(_ tab: TabSession) -> String {
        NoticeRules.place(tab: tab.customTitle ?? tab.title, group: tab.group.map(\.displayName))
    }

    /// The card in the window's corner, as a chat finishing shows.
    static func notice(_ card: NoticeRules.Card, about tab: TabSession) {
        _ = tab.focusedPane.showCornerNotice(title: card.title, symbol: ("checkmark.circle.fill", Config.shared.theme.ansi[2]), lines: card.lines, in: tab)
    }

    /// What the session taken on is told, so it knows its reports go to the Lead now.
    static func adoptedNote(_ name: String, _ p: ProjectInfo, task: String) -> String {
        let lead = p.lead.map { $0.customTitle ?? $0.title } ?? "its Lead"
        return "[Solanum] You're now \"\(name)\", a worker in the project \"\(p.name)\"; its Lead (\(lead)) has taken you on." +
            (task.isEmpty ? "" : " What the Lead has you down for: \(task)") +
            " Carry on with what you're doing unless the Lead says otherwise. Each time you finish a turn, a report goes to the Lead with your last message as its summary, so end turns with a short one: what you changed, how you checked it, what's left. Messages from it start with \"[From the Lead]\"; tell_lead reaches it sooner."
    }

    /// adopt_worker: the Lead (or a Claude Code session that becomes one: of its group, when that group's Lead is gone,
    /// else of a new project) takes on the Claude Code session in another tab as a worker, from another project too.
    static func adoptWorker(_ req: ProjectTools.Request) -> Data {
        let want = (req.args["tab"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let task = (req.args["task"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        typealias Ask = (tab: TabSession, project: ProjectInfo, here: String, leadFolder: String, keeps: Bool)
        let checked: Result<Ask, ProjectTools.ProjectError> = onMain {
            guard let me = caller(req) else { return .failure(.init(notInSolanumText)) }
            guard let myTab = me.tab, let myColumn = myTab.owner as? TabColumn, let wc = myColumn.owner else {
                return .failure(.init("This tab can't take on workers."))
            }
            if let w = myTab.worker, let p = myTab.group?.project, liveLead(p, in: myTab.group!) != nil {
                return .failure(.init("You're \"\(w.name)\", a worker in \"\(p.name)\"; only its Lead takes on workers."))
            }
            guard !want.isEmpty else { return .failure(.init("Say which tab (tab): " + claudeTabs(in: wc, besides: myTab))) }
            guard let t = tabNamed(want, in: wc, besides: myTab, by: me) else {
                return .failure(.init("No tab in this window matches \"\(want)\". " + claudeTabs(in: wc, besides: myTab)))
            }
            let tName = t.customTitle ?? t.title
            if let g = t.group, let p = g.project, liveLead(p, in: g) === t {
                return .failure(.init("\(tName) is the Lead of \"\(p.name)\"; a Lead can't be a worker."))
            }
            guard let pane = claudePane(t) else { return .failure(.init("\(tName) isn't running Claude Code: start it there first (run_in_tab), then take it on.")) }
            let p: ProjectInfo
            switch takeLead(myTab, pane: me, column: myColumn) {
            case .failure(let e): return .failure(e)
            case .success(let x): p = x
            }
            if let w = t.worker, t.group?.project === p { return .failure(.init("\(tName) is already \"\(w.name)\", your worker.")) }
            let leadFolder = me.currentDirectory ?? p.folder
            return .success((t, p, pane.currentDirectory ?? leadFolder, leadFolder, t.worker?.worktree != nil))
        }
        let ask: Ask
        switch checked {
        case .failure(let e): return ProjectTools.reply(e.message, error: true)
        case .success(let a): ask = a
        }
        let worktree = ask.keeps ? nil : ownCheckout(here: ask.here, leadFolder: ask.leadFolder)
        return onMain {
            let p = ask.project
            let from = ask.tab.worker != nil ? ask.tab.group?.project : nil
            switch attach(ask.tab, to: p, name: req.args["name"] as? String, task: task, worktree: worktree) {
            case .failure(let e): return ProjectTools.reply(e.message, error: true)
            case .success(let name):
                let w = ask.tab.worker
                let place = w?.worktree.map { "on its own branch \($0.branch), in \(FilePaths.abbreviate($0.folder, home: NSHomeDirectory())) (worker_diff and merge_worker work on it)" }
                    ?? "in \(FilePaths.abbreviate(ask.here, home: NSHomeDirectory()))" + (ask.here == ask.leadFolder ? ", your folder" : "")
                let pane = claudePane(ask.tab) ?? ask.tab.focusedPane
                let told = send(adoptedNote(name, p, task: task), to: pane)
                return ProjectTools.reply("\"\(name)\" is now your worker, \(place)" + (from.map { ", taken over from \"\($0.name)\" (whose Lead is told)" } ?? "") + ". " +
                    (told.map { "It couldn't be told yet (\($0)); tell_worker it once it can take a message." } ?? "It's been told its reports come to you.") +
                    " Its report comes each time it finishes a turn; merging or discarding it lets it go, leaving its tab, folder and branch.")
            }
        }
    }

    /// A tab in `wc` named `want`: its open_tab id, a worker's name, or its tab's name (whole, then in part). Ones running
    /// Claude Code first.
    private static func tabNamed(_ want: String, in wc: TerminalWindowController, besides me: TabSession, by pane: TerminalView) -> TabSession? {
        let w = want.lowercased()
        let tabs = wc.allTabs.filter { $0 !== me }
        let running = tabs.filter { claudePane($0) != nil }
        for list in [running, tabs] {
            if let t = list.first(where: { $0.opener?.id.lowercased() == w || $0.worker?.name == w || ($0.customTitle ?? $0.title).lowercased() == w }) { return t }
        }
        for list in [running, tabs] {
            if let t = list.first(where: { ($0.customTitle ?? $0.title).lowercased().contains(w) }) { return t }
        }
        return nil
    }

    private static func claudeTabs(in wc: TerminalWindowController, besides me: TabSession) -> String {
        let names = wc.allTabs.filter { $0 !== me && claudePane($0) != nil }.map { t -> String in
            let n = "\"\(t.customTitle ?? t.title)\""
            if let w = t.worker { return n + " (\(w.name), a worker in \"\(t.group?.project?.name ?? "?")\")" }
            if let g = t.group, let p = g.project, liveLead(p, in: g) === t { return n + " (Lead of \"\(p.name)\")" }
            return n
        }
        return names.isEmpty ? "No other tab here runs Claude Code." : "Tabs running Claude Code: " + names.joined(separator: ", ") + "."
    }

    // MARK: From a tab's menu

    /// Make Worker of `p`: as the Lead's adopt_worker does, the Lead told it was the user.
    static func makeWorker(_ tab: TabSession, of p: ProjectInfo) {
        guard let pane = claudePane(tab) else { return }
        let here = pane.currentDirectory ?? p.folder
        let leadFolder = allPanes.first { $0.paneID == p.leadPane }?.currentDirectory ?? p.folder
        let keeps = tab.worker?.worktree != nil
        DispatchQueue.global(qos: .userInitiated).async {
            let worktree = keeps ? nil : ownCheckout(here: here, leadFolder: leadFolder)
            DispatchQueue.main.async {
                guard case .success(let name) = attach(tab, to: p, name: nil, task: "", worktree: worktree) else { return NSSound.beep() }
                let w = tab.worker
                let place = w?.worktree.map { "on its own branch \($0.branch), in \(FilePaths.abbreviate($0.folder, home: NSHomeDirectory()))" }
                    ?? "in \(FilePaths.abbreviate(here, home: NSHomeDirectory()))" + (here == leadFolder ? ", your folder" : "")
                let told = send(adoptedNote(name, p, task: ""), to: pane)
                p.pending.append("[Solanum] The user made \"\(name)\" (the Claude Code session in \(tab.customTitle ?? tab.title)) a worker in your project, \(place)." +
                    (told == nil ? " It's been told its reports come to you." : " It couldn't be told yet (\(told!)); tell_worker it once it can take a message.") +
                    " Its report comes each time it finishes a turn; project_status shows it; merging or discarding it lets it go, leaving its tab, folder and branch.")
                deliverSoon()
            }
        }
    }

    /// Make Lead of This Group.
    static func makeLead(_ tab: TabSession) {
        guard let pane = claudePane(tab), let column = tab.owner as? TabColumn else { return NSSound.beep() }
        if case .failure = takeLead(tab, pane: pane, column: column) { NSSound.beep() }
    }

    /// Let Go of Worker: out of the project, a tab of its own again (its session, folder and branch stay); the Lead's told.
    static func letGo(_ tab: TabSession) {
        guard let w = tab.worker, let g = tab.group, let column = tab.owner as? TabColumn else { return }
        let p = g.project
        for x in tab.panes { p?.letGo[x.paneID] = w.name }
        release(tab, from: g, in: column)
        notice(NoticeRules.relinked("Let go of \(w.name)", place: place(tab), detail: "A tab of its own again; its session, folder and branch stay"), about: tab)
        if let p {
            p.pending.append("[Solanum] The user let \"\(w.name)\" go: its tab is a tab of its own again, its session, folder and branch as they were" +
                (w.worktree.map { " (\($0.branch))" } ?? "") + ".")
            deliverSoon()
        }
    }

    /// The tab menu's items for linking `tab` to a project (none when there's nothing to do).
    static func linkItems(for tab: TabSession, in column: TabColumn) -> [NSMenuItem] {
        guard let wc = column.owner else { return [] }
        var items: [NSMenuItem] = []
        let runs = claudePane(tab) != nil
        let mineAsLead = tab.group.flatMap { g in g.project.flatMap { liveLead($0, in: g) === tab ? $0 : nil } }
        if runs, mineAsLead == nil {
            let leads = projects(in: wc)
            // In a project's group with its Lead: that one; else any project here.
            let here = tab.group.flatMap { g in g.project.flatMap { liveLead($0, in: g) != nil ? $0 : nil } }
            if let p = here, tab.worker == nil {
                items.append(ActionMenuItem("Make Worker of \(p.name)") { makeWorker(tab, of: p) })
            } else if !leads.isEmpty {
                let sub = NSMenu()
                for p in leads where p !== tab.group?.project {
                    sub.addItem(ActionMenuItem(p.name + (p.lead.map { " (Lead: \($0.customTitle ?? $0.title))" } ?? "")) { makeWorker(tab, of: p) })
                }
                if sub.numberOfItems > 0 {
                    let item = NSMenuItem(title: tab.worker == nil ? "Make Worker of" : "Move Worker to", action: nil, keyEquivalent: "")
                    item.submenu = sub
                    items.append(item)
                }
            }
            // A group whose project has lost its Lead.
            if let g = tab.group, let p = g.project, liveLead(p, in: g) == nil {
                items.append(ActionMenuItem("Make Lead of This Group") { makeLead(tab) })
            }
        }
        if tab.worker != nil, tab.group?.project != nil {
            items.append(ActionMenuItem("Let Go of Worker") { letGo(tab) })
        }
        return items
    }
}
