import Foundation

// What a restart keeps of projects on Windows (the Mac's Session.swift ProjectState, WorkerState and OpenerState): each
// worker tab who it is, each project's group its Lead, each tab an agent opened who opened it and what it was running.

/// A worker tab's WorkerInfo, kept with the tab.
struct SavedWorker: Codable {
    var name: String
    var task: String
    var branch: String?
    var folder: String?
    var base: String?
    var claims: [String]?
    var session: String?
    var index: Int?
    /// It joined on its own (join_project): its folder and branch aren't the project's to remove.
    var joined: Bool?
}

/// A tab's TabOpener, kept with the tab, and the command it was running (run again when it comes back).
struct SavedOpener: Codable {
    var pane: String
    var id: String
    var opened: Double
    var command: String?
}

/// A project, kept with its group.
struct SavedProject: Codable {
    var name: String
    var folder: String
    var ownsGroup: Bool
    /// The Lead's tab, among the session's tabs.
    var leadTab: Int
    var handoff: String?
    var leadSession: String?
    var setup: String?
    var env: [String: String]?
    var letGo: [String: String]?
    /// Each worker's color (ProjectInfo.colors).
    var colors: [String: Int]?
}

extension Projects {
    /// A tab's part: its pane's id, and who it is to a project or an agent.
    static func save(_ pane: TerminalPane, into tab: inout SavedSession.Tab) {
        tab.id = pane.paneID
        if let w = ProjectBook.worker(pane)?.worker {
            tab.worker = SavedWorker(name: w.name, task: w.task, branch: w.worktree?.branch, folder: w.worktree?.folder, base: w.worktree?.base,
                                     claims: w.claims.isEmpty ? nil : w.claims, session: w.session, index: w.index, joined: w.joined ? true : nil)
        }
        if let o = ProjectBook.opener(of: pane) {
            // What it was running (or was about to, not shown since it came back), not an ssh login or an agent.
            var command: String?
            if let c = pane.pendingCommand {
                command = c
            } else if let b = pane.terminal.currentBlock, b.state == .running, !b.command.isEmpty, !b.isAgentSession, pane.sshArguments == nil {
                command = b.command
            }
            tab.opener = SavedOpener(pane: o.pane, id: o.id, opened: o.opened.timeIntervalSince1970, command: command)
        }
    }

    /// Each project's group: its project, its Lead found among `panes` (the session's tabs, in order).
    static func save(groups: [TabGroup], panes: [TerminalPane], into session: inout SavedSession) {
        for (i, g) in groups.enumerated() where session.groups.indices.contains(i) {
            guard let p = ProjectBook.project(for: g), let lead = p.lead, let ti = panes.firstIndex(where: { $0 === lead }) else { continue }
            session.groups[i].project = SavedProject(name: p.name, folder: p.folder, ownsGroup: p.ownsGroup, leadTab: ti,
                                                     handoff: p.handoff.isEmpty ? nil : p.handoff, leadSession: p.leadSession,
                                                     setup: p.setup.isEmpty ? nil : p.setup, env: p.env.isEmpty ? nil : p.env,
                                                     letGo: p.letGo.isEmpty ? nil : p.letGo, colors: p.colors.isEmpty ? nil : p.colors)
        }
    }

    /// Projects come back: each worker tab knows who it is, each project's group its Lead, and tabs agents opened run
    /// their commands again (a dev server, a watcher) without waiting to be shown.
    static func restore(_ session: SavedSession, panes restored: [(tab: Int, pane: TerminalPane)], groups: [TabGroup]) {
        func pane(at i: Int) -> TerminalPane? { restored.first { $0.tab == i }?.pane }
        var made: [ProjectInfo] = []
        for (g, saved) in zip(groups, session.groups) {
            guard let ps = saved.project, let lead = pane(at: ps.leadTab) else { continue }
            let p = ProjectInfo(lead: lead, name: ps.name, folder: ps.folder, group: g, ownsGroup: ps.ownsGroup)
            p.handoff = ps.handoff ?? ""
            p.leadSession = ps.leadSession
            // Its Claude Code, continued after a restart: with the hook telling it what's open in "Needs you", as when
            // Solanum started it (questionsHookArgument).
            if let c = lead.resumeOnShow, !c.contains(" --settings "), AgentResume.agent(typed: c) == "claude" {
                lead.resumeOnShow = c + questionsHookArgument(lead.shell)
            }
            p.setup = ps.setup ?? ""
            p.env = ps.env ?? [:]
            p.letGo = ps.letGo ?? [:]
            // Before its workers: one without a color (an older session) is given one as it's added.
            p.colors = ps.colors ?? [:]
            made.append(p)
        }
        for (i, tab) in session.tabs.enumerated() {
            guard let t = pane(at: i) else { continue }
            if let w = tab.worker, let p = made.first(where: { $0.group === t.group }) {
                let wt = w.branch.flatMap { b in w.folder.flatMap { f in w.base.map { ProjectTools.Worktree(branch: b, folder: f, base: $0) } } }
                let info = WorkerInfo(name: w.name, task: w.task, worktree: wt, pane: t)
                info.claims = w.claims ?? []
                info.session = w.session
                info.index = w.index ?? 0
                info.joined = w.joined ?? false
                p.workers.append(info)
            }
            if let o = tab.opener {
                noteTabID(o.id)
                ProjectBook.addOpener(TabOpener(pane: o.pane, id: o.id, tab: t, opened: Date(timeIntervalSince1970: o.opened)))
                if let c = o.command, t.pendingCommand == nil, t.resumeOnShow == nil { t.pendingCommand = c; t.agentSentCommand = true; t.sentCommand = (c, Date()) }
            }
        }
        made.forEach(ProjectBook.add)
        changed()
    }
}
