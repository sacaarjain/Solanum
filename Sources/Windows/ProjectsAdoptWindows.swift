import Foundation

/// Linking tabs to a project after the fact, so nothing has to be started again. As the Mac's ProjectsAdopt: the Lead
/// takes on a Claude Code session in another tab as a worker (adopt_worker), or the user does from a tab's menu (Make
/// Worker of …); a tab running Claude Code takes over a project's group whose Lead has gone out of it (Make Lead of This
/// Group); a worker is let go (Let Go of Worker). One taken on is like one that joined: its folder and branch are its own.
extension Projects {
    /// The project whose group `pane` is in, when its Lead isn't in that group any more (moved out of it).
    static func leadless(_ pane: TerminalPane) -> ProjectInfo? {
        guard let g = pane.group, let p = ProjectBook.project(for: g), p.lead?.group !== g || p.lead == nil else { return nil }
        return p
    }

    /// Makes `pane` a Lead: of the project in its group whose Lead has gone out of it, else its own (New Project Here).
    static func takeLead(_ pane: TerminalPane) -> Result<ProjectInfo, ProjectTools.ProjectError> {
        if let p = ProjectBook.led(by: pane), p.group == nil || p.group === pane.group { return .success(p) }
        if let g = pane.group, let p = ProjectBook.project(for: g) {
            if let lead = p.lead, lead !== pane, lead.group === g { return .failure(.init("\"\(p.name)\" has a Lead already: \(title(lead)).")) }
            // A project it led before, elsewhere, is let go of: one Lead, one project.
            if let mine = ProjectBook.led(by: pane), mine !== p { mine.lead = nil }
            p.workers.removeAll { $0.pane === pane }
            p.lead = pane
            p.leadSession = session(of: pane)
            pane.refreshAgent()
            p.leadStoppedAt = pane.agent?.status == .done ? Date() : nil
            let workers = p.workers.filter { $0.pane != nil }.map(\.name)
            TerminalWindow.postNotice(NoticeRules.relinked("Now the Lead of \(p.name)", place: place(pane),
                                                           detail: workers.isEmpty ? "Workers it takes on report here" : "Its workers report here: " + workers.joined(separator: ", ")), about: pane)
            if !workers.isEmpty {
                p.pending.append("[Solanum] You're now the Lead of \"\(p.name)\", taking over its group: its workers (\(workers.joined(separator: ", "))) report to you. project_status shows where each is.")
                deliverSoon()
            }
            changed()
            return .success(p)
        }
        makeProject(pane, folder: folder(of: pane) ?? home)
        guard let p = ProjectBook.led(by: pane) else { return .failure(.init("Couldn't make this tab a Lead.")) }
        TerminalWindow.postNotice(NoticeRules.relinked("Now the Lead of \(p.name)", place: place(pane), detail: "Workers it takes on report here"), about: pane)
        return .success(p)
    }

    /// The checkout `here` is on, when it's another than the Lead's (its own worktree or clone, on a branch). Runs git.
    static func ownCheckout(here: String, leadFolder: String) -> ProjectTools.Worktree? {
        let mine = sh("git rev-parse --show-toplevel && git rev-parse --abbrev-ref HEAD", in: here, timeout: 10)
        let leads = sh("git rev-parse --show-toplevel && git rev-parse HEAD", in: leadFolder, timeout: 10)
        let m = mine.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let l = leads.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard mine.ok, leads.ok, m.count == 2, l.count == 2, !ProjectPaths.same(m[0], l[0]), m[1] != "HEAD" else { return nil }
        let base = sh("git merge-base HEAD '\(l[1])' 2>/dev/null", in: here, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? nil : ProjectTools.Worktree(branch: m[1], folder: m[0], base: base)
    }

    /// Makes `pane` a worker in `p`: into its group with the tabs it opened, out of the project it was in (whose Lead is
    /// told). Its name, or why not.
    static func attach(_ pane: TerminalPane, to p: ProjectInfo, name wanted: String?, task: String, worktree: ProjectTools.Worktree?)
        -> Result<String, ProjectTools.ProjectError> {
        guard let lead = p.lead, let g = p.group, let window = lead.host else { return .failure(.init("The project's Lead is gone.")) }
        guard pane.host === window else { return .failure(.init("That tab is in another window: move it into the Lead's window first.")) }
        guard pane !== lead else { return .failure(.init("That's the Lead's own tab.")) }
        let before = ProjectBook.worker(pane)
        if let b = before {
            b.project.workers.removeAll { $0 === b.worker }
            if b.project !== p {
                b.project.letGo[pane.paneID] = b.worker.name
                b.project.pending.append("[Solanum] \"\(b.worker.name)\" is now a worker in \"\(p.name)\"; it's no longer yours.")
            }
        }
        let others = p.workers.filter { $0.pane != nil }.map(\.name)
        let old = before?.worker
        var name = wanted.flatMap(ProjectTools.cleanName) ?? old?.name ?? ProjectTools.cleanName(title(pane)) ?? "worker"
        if others.contains(name) { name = (2...99).map { "\(name)-\($0)" }.first { !others.contains($0) } ?? name }
        window.regroupForProject(pane, into: g)
        // A tab an agent opened is its own now: a worker, not one of the Lead's tabs.
        ProjectBook.removeOpener(of: pane)
        for opened in ProjectBook.opened(by: pane) where opened.group !== g && opened.host === window && ProjectBook.worker(opened) == nil {
            window.regroupForProject(opened, into: g)
        }
        let info = WorkerInfo(name: name, task: task.isEmpty ? (old?.task ?? "") : task, worktree: old?.worktree ?? worktree, pane: pane)
        info.joined = old?.joined ?? true
        info.claims = old?.claims ?? []
        info.reports = old?.reports ?? true
        info.session = session(of: pane) ?? old?.session
        let taken = Set(p.workers.filter { $0.pane != nil }.map(\.index))
        info.index = (1...ProjectTools.maxWorkers + 4).first { !taken.contains($0) } ?? 1
        p.letGo[pane.paneID] = nil
        p.workers.append(info)
        changed()
        deliverSoon()
        TerminalWindow.postNotice(NoticeRules.relinked("Now a worker in \(p.name)", place: place(pane), detail: "As \(name), reporting to the Lead (\(title(lead)))"), about: pane)
        return .success(name)
    }

    /// "Group › Tab", as a chat's card names its tab.
    private static func place(_ pane: TerminalPane) -> String {
        NoticeRules.place(tab: title(pane), group: pane.group.map { $0.name.isEmpty ? nil : $0.name } ?? nil)
    }

    /// What the session taken on is told, so it knows its reports go to the Lead now.
    static func adoptedNote(_ name: String, _ p: ProjectInfo, task: String) -> String {
        "[Solanum] You're now \"\(name)\", a worker in the project \"\(p.name)\"; its Lead (\(p.lead.map(title) ?? "its Lead")) has taken you on." +
            (task.isEmpty ? "" : " What the Lead has you down for: \(task)") +
            " Carry on with what you're doing unless the Lead says otherwise. Each time you finish a turn, a report goes to the Lead with your last message as its summary, so end turns with a short one: what you changed, how you checked it, what's left. Messages from it start with \"[From the Lead]\"; tell_lead reaches it sooner."
    }

    /// adopt_worker (see the Mac's).
    static func adoptWorker(_ req: ProjectTools.Request) -> Data {
        let want = (req.args["tab"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let task = (req.args["task"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        typealias Ask = (pane: TerminalPane, project: ProjectInfo, here: String, leadFolder: String, keeps: Bool)
        let checked: Result<Ask, ProjectTools.ProjectError> = onMain {
            guard let me = caller(req) else { return .failure(.init(notInSolanumText)) }
            guard let window = me.host else { return .failure(.init("This tab can't take on workers.")) }
            if let found = ProjectBook.worker(me), leadless(me) == nil {
                return .failure(.init("You're \"\(found.worker.name)\", a worker in \"\(found.project.name)\"; only its Lead takes on workers."))
            }
            guard !want.isEmpty else { return .failure(.init("Say which tab (tab): " + claudeTabs(in: window, besides: me))) }
            guard let t = tabNamed(want, in: window, besides: me) else {
                return .failure(.init("No tab in this window matches \"\(want)\". " + claudeTabs(in: window, besides: me)))
            }
            if let p = ProjectBook.led(by: t) { return .failure(.init("\(title(t)) is the Lead of \"\(p.name)\"; a Lead can't be a worker.")) }
            guard t.agent?.kind == .claude else { return .failure(.init("\(title(t)) isn't running Claude Code: start it there first (run_in_tab), then take it on.")) }
            let p: ProjectInfo
            switch takeLead(me) {
            case .failure(let e): return .failure(e)
            case .success(let x): p = x
            }
            if let found = ProjectBook.worker(t), found.project === p { return .failure(.init("\(title(t)) is already \"\(found.worker.name)\", your worker.")) }
            let leadFolder = folder(of: me) ?? p.folder
            return .success((t, p, folder(of: t) ?? leadFolder, leadFolder, ProjectBook.worker(t)?.worker.worktree != nil))
        }
        let ask: Ask
        switch checked {
        case .failure(let e): return ProjectTools.reply(e.message, error: true)
        case .success(let a): ask = a
        }
        let worktree = ask.keeps ? nil : ownCheckout(here: ask.here, leadFolder: ask.leadFolder)
        return onMain {
            let p = ask.project
            let from = ProjectBook.worker(ask.pane)?.project
            switch attach(ask.pane, to: p, name: req.args["name"] as? String, task: task, worktree: worktree) {
            case .failure(let e): return ProjectTools.reply(e.message, error: true)
            case .success(let name):
                let w = ProjectBook.worker(ask.pane)?.worker
                let place = w?.worktree.map { "on its own branch \($0.branch), in \(abbreviate($0.folder)) (worker_diff and merge_worker work on it)" }
                    ?? "in \(abbreviate(ask.here))" + (ProjectPaths.same(ask.here, ask.leadFolder) ? ", your folder" : "")
                let told = send(adoptedNote(name, p, task: task), to: ask.pane)
                return ProjectTools.reply("\"\(name)\" is now your worker, \(place)" + (from.flatMap { $0 !== p ? ", taken over from \"\($0.name)\" (whose Lead is told)" : nil } ?? "") + ". " +
                    (told.map { "It couldn't be told yet (\($0)); tell_worker it once it can take a message." } ?? "It's been told its reports come to you.") +
                    " Its report comes each time it finishes a turn; merging or discarding it lets it go, leaving its tab, folder and branch.")
            }
        }
    }

    /// A tab in `window` named `want`: its open_tab id, a worker's name, or its tab's name (whole, then in part).
    private static func tabNamed(_ want: String, in window: TerminalWindow, besides me: TerminalPane) -> TerminalPane? {
        let w = want.lowercased()
        let tabs = window.panes.filter { $0 !== me }
        let running = tabs.filter { $0.agent?.kind == .claude }
        for list in [running, tabs] {
            if let t = list.first(where: { ProjectBook.opener(of: $0)?.id.lowercased() == w || ProjectBook.worker($0)?.worker.name == w || title($0).lowercased() == w }) { return t }
        }
        for list in [running, tabs] {
            if let t = list.first(where: { title($0).lowercased().contains(w) }) { return t }
        }
        return nil
    }

    private static func claudeTabs(in window: TerminalWindow, besides me: TerminalPane) -> String {
        let names = window.panes.filter { $0 !== me && $0.agent?.kind == .claude }.map { t -> String in
            let n = "\"\(title(t))\""
            if let f = ProjectBook.worker(t) { return n + " (\(f.worker.name), a worker in \"\(f.project.name)\")" }
            if let p = ProjectBook.led(by: t) { return n + " (Lead of \"\(p.name)\")" }
            return n
        }
        return names.isEmpty ? "No other tab here runs Claude Code." : "Tabs running Claude Code: " + names.joined(separator: ", ") + "."
    }

    // MARK: From a tab's menu

    /// Make Worker of `p`, the Lead told it was the user.
    static func makeWorker(_ pane: TerminalPane, of p: ProjectInfo) {
        let here = folder(of: pane) ?? p.folder
        let leadFolder = p.lead.flatMap(folder(of:)) ?? p.folder
        let keeps = ProjectBook.worker(pane)?.worker.worktree != nil
        DispatchQueue.global(qos: .userInitiated).async {
            let worktree = keeps ? nil : ownCheckout(here: here, leadFolder: leadFolder)
            DispatchQueue.main.async {
                guard case .success(let name) = attach(pane, to: p, name: nil, task: "", worktree: worktree) else { return }
                let w = ProjectBook.worker(pane)?.worker
                let place = w?.worktree.map { "on its own branch \($0.branch), in \(abbreviate($0.folder))" }
                    ?? "in \(abbreviate(here))" + (ProjectPaths.same(here, leadFolder) ? ", your folder" : "")
                let told = send(adoptedNote(name, p, task: ""), to: pane)
                p.pending.append("[Solanum] The user made \"\(name)\" (the Claude Code session in \(title(pane))) a worker in your project, \(place)." +
                    (told.map { " It couldn't be told yet (\($0)); tell_worker it once it can take a message." } ?? " It's been told its reports come to you.") +
                    " Its report comes each time it finishes a turn; project_status shows it; merging or discarding it lets it go, leaving its tab, folder and branch.")
                deliverSoon()
            }
        }
    }

    /// Let Go of Worker: a tab of its own again (its session, folder and branch stay); the Lead's told.
    static func letGo(_ pane: TerminalPane) {
        guard let found = ProjectBook.worker(pane) else { return }
        let (p, w) = (found.project, found.worker)
        p.letGo[pane.paneID] = w.name
        release(w, from: p)
        TerminalWindow.postNotice(NoticeRules.relinked("Let go of \(w.name)", place: place(pane), detail: "A tab of its own again; its session, folder and branch stay"), about: pane)
        p.pending.append("[Solanum] The user let \"\(w.name)\" go: its tab is a tab of its own again, its session, folder and branch as they were" +
            (w.worktree.map { " (\($0.branch))" } ?? "") + ".")
        deliverSoon()
    }

    /// The tab menu's items for linking `pane` to a project (none when there's nothing to do).
    static func linkItems(for pane: TerminalPane, in window: TerminalWindow) -> [MenuItem] {
        var items: [MenuItem] = []
        let worker = ProjectBook.worker(pane)
        if pane.agent?.kind == .claude, ProjectBook.led(by: pane) == nil || leadless(pane) != nil {
            let leads = ProjectBook.projects.filter { $0.lead?.host === window && $0.lead !== pane }
            if let p = ProjectBook.project(for: pane.group), leadless(pane) == nil, worker == nil {
                items.append(MenuItem(title: "Make Worker of \(p.name)") { makeWorker(pane, of: p) })
            } else {
                for p in leads where p !== worker?.project && p !== ProjectBook.project(for: pane.group) {
                    items.append(MenuItem(title: (worker == nil ? "Make Worker of " : "Move Worker to ") + p.name) { makeWorker(pane, of: p) })
                }
            }
            if leadless(pane) != nil {
                items.append(MenuItem(title: "Make Lead of This Group") { _ = takeLead(pane) })
            }
        }
        if worker != nil { items.append(MenuItem(title: "Let Go of Worker") { letGo(pane) }) }
        return items
    }
}
