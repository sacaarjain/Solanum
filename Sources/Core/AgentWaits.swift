import Foundation

// An agent that has finished its turn isn't necessarily done. It may be waiting on a command it started (tests in the
// background, or in a tab it opened) or, as a project's Lead, on its workers. Its dot then shows that it's still waiting
// (a ring rather than a filled dot), and its status says what it's waiting on. Commands that keep running until they're
// stopped (dev servers, watchers, see CommandKind) don't count: nothing waits for them to end.
//
// What's shared by both systems: what a stopped agent waits on, given what's running; the words the pill and the
// Agents side use for it; how the agents pill folds a project into one entry; and going through a project's tabs.
// Each system finds the facts (its panes, tabs, background tasks) and draws. Foundation only.

enum AgentHold: Equatable {
    /// Waiting on a command it started: what it runs and since when.
    case command(String, since: Date)
    /// A Lead waiting on its workers (by name), or on their reports reaching it (no names).
    case workers([String])

    var label: String { label(now: Date()) }

    func label(now: Date) -> String {
        switch self {
        case .command(let c, let since):
            let m = Int(now.timeIntervalSince(since) / 60)
            return "Waiting on \(TaskLines.compact(c))" + (m > 0 ? " · \(m)m" : "")
        case .workers(let names):
            if names.isEmpty { return "Reports coming in" }
            return "Waiting on " + (names.count <= 2 ? names.joined(separator: " and ") : "\(names.count) workers")
        }
    }

    /// Its ring's color, as the Mac's system colors: orange on a command, teal on workers.
    var rgb: UInt32 {
        switch self {
        case .command: return 0xFF9F0A
        case .workers: return 0x40C8E0
        }
    }

    /// The oldest of the commands an agent started that will end (not a server or a watcher).
    static func waited(_ commands: [(command: String, since: Date)]) -> (command: String, since: Date)? {
        commands.filter { !CommandKind.keepsRunning($0.command) }.min { $0.since < $1.since }
    }

    /// A Lead's wait on its workers: those still busy (working, asking, or waiting on a command of their own) by name;
    /// with none, reports still to reach it; else nothing.
    static func lead(workers: [(name: String, busy: Bool)], pending: Int) -> AgentHold? {
        let busy = workers.filter(\.busy).map(\.name)
        if !busy.isEmpty { return .workers(busy) }
        return pending > 0 ? .workers([]) : nil
    }

    /// What a stopped agent waits on: a command it started, else (as a Lead) its workers. Nil unless it's done.
    static func of(status: AgentStatus?, commands: [(command: String, since: Date)], lead: (workers: [(name: String, busy: Bool)], pending: Int)?) -> AgentHold? {
        guard status == .done else { return nil }
        if let c = waited(commands) { return .command(c.command, since: c.since) }
        return lead.flatMap { Self.lead(workers: $0.workers, pending: $0.pending) }
    }
}

enum AgentSummary {
    /// What the agents are doing in a few words: "2 need you · 1 working · 1 running a command · 3 done", "1 agent
    /// working". Stopped ones still waiting (see AgentHold) aren't counted done: on a command, "running a command"; a
    /// Lead on its workers, "waiting on workers".
    static func label(_ statuses: [AgentStatus], holds: [AgentHold?]) -> String {
        let waiting = statuses.filter { $0 == .waiting }.count
        let working = statuses.filter { $0 == .working }.count
        let running = holds.filter { if case .command? = $0 { return true }; return false }.count
        let onWorkers = holds.filter { if case .workers? = $0 { return true }; return false }.count
        let done = statuses.count - waiting - working - running - onWorkers
        let parts = [(waiting, waiting == 1 ? "needs you" : "need you"), (working, "working"), (running, running == 1 ? "running a command" : "running commands"),
                     (onWorkers, "waiting on workers"), (done, "done")].filter { $0.0 > 0 }
        if parts.count == 1, let only = parts.first { return "\(only.0) agent\(only.0 == 1 ? "" : "s") \(only.1)" }
        return parts.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
    }

    /// The order the pill lists them in, and which state a folded project shows: needing you, then working, then the rest.
    static func order(_ s: AgentStatus) -> Int {
        switch s {
        case .waiting: return 0
        case .working: return 1
        case .done: return 2
        case .failed: return 3
        }
    }
}

/// The Agents side's words for a project's Lead and workers, and the color of each one's dot.
enum AgentRailStatus {
    enum Tint: Equatable {
        /// Grey: not running, starting, ended.
        case dim
        case status(AgentStatus)
        case hold(AgentHold)
    }

    struct Worker {
        var exited = false
        /// Its command (Claude Code) hasn't started yet.
        var starting = false
        /// Its agent's state, nil when it isn't running (ended).
        var status: AgentStatus?
        var activity: String?
        var hold: AgentHold?
        var commits = 0
        var uncommitted = 0
        var lastMerge: ProjectReports.MergeCheck?
    }

    /// A worker's state in words: "Working · Edit Foo.swift", "Ready to review · merges cleanly · 2 uncommitted", …
    static func worker(_ w: Worker) -> (String, Tint) {
        if w.exited { return ("Ended", .dim) }
        if w.starting { return ("Starting…", .dim) }
        guard let s = w.status else { return ("Claude Code ended", .dim) }
        switch s {
        case .working: return ("Working" + (w.activity.map { " · " + $0 } ?? ""), .status(s))
        case .waiting: return ("Needs you · in its tab", .status(s))
        case .failed: return ("Stopped with an error", .status(s))
        case .done:
            if let h = w.hold { return (h.label, .hold(h)) }
            var text = w.commits > 0 ? "Ready to review" : "Done"
            if case .uncommitted(let files)? = w.lastMerge, w.commits > 0 {
                text += " · commit your changes to \(files.count == 1 ? files[0] : "\(files.count) files") first"
            } else if case .conflicts(let files)? = w.lastMerge, w.commits > 0 {
                text += " · conflicts in \(files.count) file\(files.count == 1 ? "" : "s")"
            } else if w.lastMerge == .clean, w.commits > 0 {
                text += " · merges cleanly"
            }
            if w.uncommitted > 0 { text += " · \(w.uncommitted) uncommitted" }
            return (text, .status(s))
        }
    }

    /// The Lead's state: a worker that needs you first (it's what holds the project up), then a command it waits on, then
    /// reports to read, then the workers it waits on.
    static func lead(status: AgentStatus?, asking: [String], hold: AgentHold?, pending: Int) -> (String, Tint) {
        guard let status else { return ("Claude Code isn't running", .dim) }
        switch status {
        case .working: return ("Working", .status(status))
        case .waiting: return ("Needs you", .status(status))
        case .failed: return ("Stopped with an error", .status(status))
        case .done:
            if !asking.isEmpty { return (asking.joined(separator: ", ") + (asking.count == 1 ? " needs you" : " need you"), .status(.waiting)) }
            if case .command? = hold, let hold { return (hold.label, .hold(hold)) }
            if pending > 0 { return ("\(pending) report\(pending == 1 ? "" : "s") to read", .hold(.workers([]))) }
            if case .workers(let names)? = hold, !names.isEmpty, let hold { return (hold.label, .hold(hold)) }
            return ("Done", .status(status))
        }
    }

    /// How long a worker's been going: "<1m", "12m", "1h 5m".
    static func elapsed(_ since: Date, now: Date = Date()) -> String {
        let m = Int(now.timeIntervalSince(since) / 60)
        return m < 1 ? "<1m" : m < 60 ? "\(m)m" : "\(m / 60)h \(m % 60)m"
    }
}

/// A project's tabs in turn (the Mac's ⌃` and ⌃⇧`): its Lead, then each worker.
enum ProjectCycle {
    /// The member `by` steps from `current` (the Lead first, then the rest in order), or nil when there's nowhere to go
    /// (not in the project, or it's alone).
    static func step<T>(_ members: [T], lead: (T) -> Bool, current: (T) -> Bool, by: Int) -> T? {
        let ordered = members.filter(lead) + members.filter { !lead($0) }
        guard ordered.count > 1, let at = ordered.firstIndex(where: current) else { return nil }
        return ordered[((at + by) % ordered.count + ordered.count) % ordered.count]
    }
}

/// The agents pill lists a project as one entry, its Lead's: workers whose Lead is listed fold into it.
enum ProjectFold {
    enum Role: Equatable {
        case none
        /// The Lead of the project with this id.
        case lead(Int)
        case worker(Int)
    }

    /// For each entry kept, in order: its index and the indices of the workers folded into it.
    static func fold(_ roles: [Role]) -> [(index: Int, workers: [Int])] {
        var leadAt: [Int: Int] = [:]
        for (i, r) in roles.enumerated() { if case .lead(let p) = r, leadAt[p] == nil { leadAt[p] = i } }
        var members: [Int: [Int]] = [:]
        var dropped = Set<Int>()
        for (i, r) in roles.enumerated() {
            guard case .worker(let p) = r, let lead = leadAt[p] else { continue }
            members[lead, default: []].append(i)
            dropped.insert(i)
        }
        return roles.indices.filter { !dropped.contains($0) }.map { ($0, members[$0] ?? []) }
    }

    /// "Solanum · Lead + 2 workers".
    static func place(_ name: String, workers: Int) -> String { "\(name) · Lead + \(workers) worker\(workers == 1 ? "" : "s")" }

    /// The state a folded project shows: the most pressing of its Lead's and workers'.
    static func status(_ all: [AgentStatus]) -> AgentStatus? { all.min { AgentSummary.order($0) < AgentSummary.order($1) } }
}

/// A tab an agent opened (open_tab), as the Agents side lists it under that agent: what its command is doing.
enum OpenedTabState: Equatable {
    /// Its command is waiting for the shell's first prompt.
    case starting
    /// Running, for this long (when known).
    case running(TimeInterval?)
    case ok
    case failed(Int)
    /// At its prompt, nothing run yet.
    case idle

    /// From the tab's facts: a command still to send, the one running and for how long, the last one's exit code.
    static func of(pending: Bool, running: Bool, runningFor: TimeInterval?, lastExit: Int?) -> OpenedTabState {
        if pending { return .starting }
        if running { return .running(runningFor) }
        guard let lastExit else { return .idle }
        return lastExit == 0 ? .ok : .failed(lastExit)
    }

    /// "running 12s", "starting", "done", "exit 1", "idle".
    var said: String {
        switch self {
        case .starting: return "starting"
        case .running(let d): return d.map { "running " + Self.short($0) } ?? "running"
        case .ok: return "done"
        case .failed(let code): return "exit \(code)"
        case .idle: return "idle"
        }
    }

    /// How long, briefly: 12s, 4m, 1h 5m.
    static func short(_ d: TimeInterval) -> String {
        let s = max(0, Int(d))
        return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h \(s % 3600 / 60)m"
    }
}

extension AgentHold {
    static func selfTest(_ check: (String, Bool, String) -> Void) {
        let t0 = Date(timeIntervalSince1970: 5000)
        let cmds: [(command: String, since: Date)] = [("npm run dev", t0), ("npx playwright test", t0.addingTimeInterval(60)), ("make check", t0.addingTimeInterval(120))]
        let held = AgentHold.of(status: .done, commands: cmds, lead: nil)
        check("holds: the oldest command that ends, not a server", held == .command("npx playwright test", since: t0.addingTimeInterval(60))
              && held?.label(now: t0.addingTimeInterval(60 + 150)) == "Waiting on npx playwright test · 2m", "\(String(describing: held))")
        check("holds: only when it's stopped", AgentHold.of(status: .working, commands: cmds, lead: nil) == nil
              && AgentHold.of(status: .done, commands: [("npm run dev", t0)], lead: nil) == nil, "")
        let lead = AgentHold.of(status: .done, commands: [], lead: ([("w1", true), ("w2", true), ("w3", false)], 0))
        check("holds: a Lead on its busy workers", lead == .workers(["w1", "w2"]) && lead?.label == "Waiting on w1 and w2"
              && AgentHold.workers(["a", "b", "c"]).label == "Waiting on 3 workers", "\(String(describing: lead))")
        check("holds: a Lead with reports to come", AgentHold.of(status: .done, commands: [], lead: ([("w1", false)], 2)) == .workers([])
              && AgentHold.of(status: .done, commands: [], lead: ([("w1", false)], 0)) == nil, "")
        let summary = AgentSummary.label([.done, .done, .working, .done], holds: [.workers(["w1"]), .command("make", since: t0), nil, nil])
        check("holds: the pill counts them apart", summary == "1 working · 1 running a command · 1 waiting on workers · 1 done"
              && AgentSummary.label([.done], holds: [.workers([])]) == "1 agent waiting on workers"
              && AgentSummary.label([.waiting, .waiting], holds: [nil, nil]) == "2 agents need you", summary)
        let (ws, wt) = AgentRailStatus.worker(.init(status: .done, commits: 2, uncommitted: 1, lastMerge: .clean))
        let (ls, lt) = AgentRailStatus.lead(status: .done, asking: [], hold: .workers(["w1", "w2"]), pending: 0)
        check("rail: a worker ready to review, and its Lead waiting", ws == "Ready to review · merges cleanly · 1 uncommitted" && wt == .status(.done)
              && ls == "Waiting on w1 and w2" && lt == .hold(.workers(["w1", "w2"]))
              && AgentRailStatus.lead(status: .done, asking: [], hold: nil, pending: 3).0 == "3 reports to read"
              && AgentRailStatus.lead(status: .done, asking: ["w2"], hold: .workers(["w1"]), pending: 0).0 == "w2 needs you"
              && AgentRailStatus.worker(.init(status: .working, activity: "Edit a.swift")).0 == "Working · Edit a.swift", "\(ws) | \(ls)")
        let names = ["w1", "lead", "w2", "other"]
        let next = ProjectCycle.step(Array(names.prefix(3)), lead: { $0 == "lead" }, current: { $0 == "w2" }, by: 1)
        let back = ProjectCycle.step(Array(names.prefix(3)), lead: { $0 == "lead" }, current: { $0 == "lead" }, by: -1)
        check("projects: going through one, Lead first", next == "lead" && back == "w2"
              && ProjectCycle.step(names.prefix(3).map { $0 }, lead: { $0 == "lead" }, current: { $0 == "other" }, by: 1) == nil, "\(String(describing: next)) \(String(describing: back))")
        check("opened tabs: what their commands are doing",
              OpenedTabState.of(pending: true, running: false, runningFor: nil, lastExit: 0).said == "starting"
              && OpenedTabState.of(pending: false, running: true, runningFor: 75, lastExit: nil).said == "running 1m"
              && OpenedTabState.of(pending: false, running: false, runningFor: nil, lastExit: 2).said == "exit 2"
              && OpenedTabState.of(pending: false, running: false, runningFor: nil, lastExit: 0).said == "done"
              && OpenedTabState.of(pending: false, running: false, runningFor: nil, lastExit: nil).said == "idle", "")
        let folded = ProjectFold.fold([.worker(1), .none, .lead(1), .worker(1), .worker(2)])
        check("projects: the pill folds one into its Lead", folded.map(\.index) == [1, 2, 4] && folded[1].workers == [0, 3]
              && ProjectFold.place("Solanum", workers: 2) == "Solanum · Lead + 2 workers" && ProjectFold.status([.done, .working, .waiting]) == .waiting,
              "\(folded)")
    }
}
