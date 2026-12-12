import Foundation

// Projects on Windows: what the Mac's Projects.swift keeps about each project (see ProjectInfo and WorkerInfo there),
// with a tab being a TerminalPane. Core's ProjectTools, ProjectReports, ProjectWorktrees and ProjectClaims have the
// logic both systems share; this file is only the bookkeeping, so the projects engine (ProjectsWindows.swift), the
// Agents side of the sidebar and the chat all read the same thing.
//
// A Claude Code tab becomes a project's Lead the moment it starts its first worker: it's put in a tab group named for
// its folder (or keeps its own group), and each worker is a tab in that group. When the last worker goes, a group made
// for the project goes too and the Lead is a plain tab again.

/// A project: its Lead, the group its tabs are in, and workers' reports waiting to be pasted into the Lead.
final class ProjectInfo {
    weak var lead: TerminalPane?
    let name: String
    /// The Lead's folder when the project began: workers' claims are relative to it.
    let folder: String
    /// The group was made for the project (the Lead wasn't in one), so it goes when the project does.
    let ownsGroup: Bool
    weak var group: TabGroup?
    var pending: [String] = []
    /// When the Lead last finished a turn.
    var leadStoppedAt: Date?
    /// When reports were last pasted into the Lead.
    var deliveredAt: Date?
    var leadSession: String?
    /// What the Lead last handed its workers (start_workers' handoff), and their setup and environment.
    var handoff = ""
    var setup = ""
    var env: [String: String] = [:]
    /// Its workers, in the order they started.
    var workers: [WorkerInfo] = []

    init(lead: TerminalPane, name: String, folder: String, group: TabGroup?, ownsGroup: Bool) {
        self.lead = lead
        self.name = name
        self.folder = folder
        self.group = group
        self.ownsGroup = ownsGroup
    }
}

/// A worker tab: its name, its task, when it started, and its worktree, if it has one of its own.
final class WorkerInfo {
    let name: String
    let task: String
    let worktree: ProjectTools.Worktree?
    weak var pane: TerminalPane?
    let started = Date()
    /// Its Claude Code session, once seen (kept after Claude Code ends, for its transcript).
    var session: String?
    /// The question it's stopped on that the Lead was last told of (so it's told once).
    var askedAbout: [String]?
    /// Its place in the project (1, 2…), which sets its ports (ProjectTools.port).
    var index = 0
    /// Sharing the Lead's folder: the files it may change, relative to the project's folder (empty: no claims).
    var claims: [String] = []
    /// What the Agents side shows of it, read every few seconds: lines changed since it started, its commits and
    /// uncommitted files, and its latest tool call.
    var live = Live()
    /// Its branch against the Lead's checkout, as its last report found.
    var lastMerge: ProjectReports.MergeCheck?
    /// A session of its own that joined the project (join_project): merging or discarding it only lets it go.
    var joined = false

    struct Live: Equatable {
        var added = 0
        var removed = 0
        var commits = 0
        var uncommitted = 0
        var activity: String?
    }

    init(name: String, task: String, worktree: ProjectTools.Worktree? = nil, pane: TerminalPane? = nil) {
        self.name = name
        self.task = task
        self.worktree = worktree
        self.pane = pane
    }
}

/// Every project in Solanum, in every window.
enum ProjectBook {
    private(set) static var projects: [ProjectInfo] = []
    /// Called when a project starts or ends, or its workers' facts change: the Agents side, tab strip and pills redraw.
    static var onChange: [() -> Void] = []

    static func add(_ p: ProjectInfo) { projects.append(p); changed() }
    static func remove(_ p: ProjectInfo) { projects.removeAll { $0 === p }; changed() }
    static func changed() { projects.removeAll { $0.lead == nil }; onChange.forEach { $0() } }

    /// The project this pane leads.
    static func led(by pane: TerminalPane) -> ProjectInfo? { projects.first { $0.lead === pane } }
    /// The project this pane is a worker of, and its worker record.
    static func worker(_ pane: TerminalPane) -> (project: ProjectInfo, worker: WorkerInfo)? {
        for p in projects { if let w = p.workers.first(where: { $0.pane === pane }) { return (p, w) } }
        return nil
    }
    /// The project the pane belongs to, as Lead or worker.
    static func project(of pane: TerminalPane) -> ProjectInfo? { led(by: pane) ?? worker(pane)?.project }
    /// The project whose group this is.
    static func project(for group: TabGroup?) -> ProjectInfo? {
        guard let group else { return nil }
        return projects.first { $0.group === group }
    }
}
