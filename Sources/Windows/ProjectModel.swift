import Foundation

// Projects on Windows: what the Mac's Projects.swift keeps about each project (see ProjectInfo and WorkerInfo there),
// with a tab being a TerminalPane. Core's ProjectTools, ProjectReports, ProjectWorktrees and ProjectClaims have the
// logic both systems share; this file is only the bookkeeping, so the projects engine (ProjectsWindows.swift), the
// Agents side of the sidebar and the chat all read the same thing.
//
// A Claude Code tab becomes a project's Lead the moment it starts its first worker: it's put in a tab group named for
// its folder (or keeps its own group), and each worker is a tab in that group. With its last worker gone the Lead
// is still one, ready for the next: the project ends when its Lead's tab closes, or with Stop Project.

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
    /// Its workers, in the order they started. One that starts, joins or comes back is given its color here.
    var workers: [WorkerInfo] = [] {
        didSet {
            for (i, w) in workers.enumerated() where colors[w.name] == nil {
                colors[w.name] = WorkerColors.pick(w.name, given: colors, live: Set(workers[..<i].map(\.name)))
            }
        }
    }
    /// Each worker's own color by its name (WorkerColors), gone ones too: a name used again keeps its color.
    var colors: [String: Int] = [:]
    /// The command run in a worker's folder when it reports (ProjectChecks; empty: none), one worker's at a time.
    var checks = ""
    let checkQueue = DispatchQueue(label: "solanum.project-checks")
    /// The most tokens its workers may use (ProjectUsage; 0: no limit), and how far they've got, as last told.
    var budgetTokens = 0
    var budgetLevel = ProjectUsage.Level.under
    /// Tokens of its workers that have gone (merged, discarded, closed), still counted.
    var pastUsage = ProjectUsage.Tokens()
    /// Its notes board (post_note).
    var notes: [ProjectNotes.Note] = []
    /// Workers the Lead discarded, by their panes' ids: it can still close their tabs, and those they opened (close_tab).
    var letGo: [String: String] = [:]
    /// Files two of its workers (or one and the Lead) have both changed, as last compared, and those the Lead's been told of.
    var collisions: [ProjectCollisions.Collision] = []
    var collisionsTold: Set<String> = []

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
    /// Its base follows its branch when it's reset or rebased onto another (the collision pass sees it).
    var worktree: ProjectTools.Worktree?
    weak var pane: TerminalPane?
    let started = Date()
    /// Its Claude Code session, once seen (kept after Claude Code ends, for its transcript).
    var session: String?
    /// The question it's stopped on that the Lead was last told of (so it's told once).
    var askedAbout: [String]?
    /// When the Lead stopped it (tell_worker's interrupt, with no message).
    var stoppedByLead: Date?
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
    /// Its results and questions go to the Lead (start_workers' reports, the New worker sheet's "Reports to the Lead");
    /// false, they stay in its own tab, as on the Mac.
    var reports = true
    /// The folder it started in (in its worktree, where the Lead's folder is in the Lead's checkout): checks run there.
    var cwd: String?
    /// How the project's checks went on it, last time they ran (ProjectChecks).
    var check: ProjectChecks.State?
    /// Its session's tokens, counted as its transcript grows (ProjectUsage).
    var usage = ProjectUsage.Counter()
    /// Notes posted on the project's board since it last had a message (post_note).
    var unreadNotes: [ProjectNotes.Note] = []
    /// Started as a fork of this session (WarmStart), and the copies of that session's transcript made for it, removed
    /// once it runs.
    var forkedFrom: String?
    var forkCopies: [String] = []

    struct Live: Equatable {
        var added = 0
        var removed = 0
        var commits = 0
        var uncommitted = 0
        var activity: String?
        /// The files its lines changed are in (the review's pill on the Lead counts them).
        var files = 0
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

    // MARK: Tabs agents opened (open_tab)

    /// Every tab an agent opened that's still open, and who opened it.
    private(set) static var openers: [TabOpener] = []

    static func addOpener(_ o: TabOpener) { openers.append(o); changed() }
    static func removeOpener(of pane: TerminalPane) { openers.removeAll { $0.tab === pane || $0.tab == nil } }
    /// Who opened this tab, if an agent did.
    static func opener(of pane: TerminalPane) -> TabOpener? { openers.first { $0.tab === pane } }
    /// The tabs `pane`'s agent opened that are still open, oldest first.
    static func opened(by pane: TerminalPane) -> [TerminalPane] {
        openers.filter { $0.pane == pane.paneID }.sorted { $0.opened < $1.opened }.compactMap(\.tab)
    }

    // MARK: Plans proposed (propose_plan)

    /// The last plan each Lead proposed, by its pane's id, for the chat's card: propose_plan's arguments (summary,
    /// workers, keep, handoff, …) as Claude sent them, and when.
    static var plans: [String: (args: [String: Any], at: Date)] = [:]
    static func plan(for pane: TerminalPane) -> (args: [String: Any], at: Date)? { plans[pane.paneID] }
}

/// Who opened a tab (open_tab): the agent's pane (by its id), the id the tools know the tab by, and when. Only that
/// agent can type into it, and it or its project's Lead read or close it; the Agents side lists it under that agent.
final class TabOpener {
    let pane: String
    let id: String
    let opened: Date
    weak var tab: TerminalPane?
    /// When the agent last read it (read_tab): a notice about a command that ended before that isn't news.
    var lastRead: Date?

    init(pane: String, id: String, tab: TerminalPane, opened: Date = Date()) {
        self.pane = pane
        self.id = id
        self.tab = tab
        self.opened = opened
    }
}
