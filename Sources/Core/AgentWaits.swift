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

    /// Its color: the working orange, whatever it waits on (it's still at work on your behalf; see AgentShown).
    var rgb: UInt32 { 0xFF9F0A }

    /// What runs in a tab an agent opened, for telling whether it waits on it: the command it sent there (open_tab,
    /// run_in_tab), when what's running started soon after it; else what the screen showed as the command. (The screen
    /// can be wrong: a command typed while the last one's final output was still coming in is read as that output, a
    /// server's "[Incubating] Problems report…" taken for a build.)
    static func tabCommand(screen: String, started: Date, sent: (command: String, at: Date)?) -> String {
        guard let sent, started >= sent.at.addingTimeInterval(-2), started <= sent.at.addingTimeInterval(60) else { return screen }
        return sent.command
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

/// The one rule for the state an agent shows, wherever it's shown (its tab's dot, the rail, the chip's menu, the pill and
/// its list, the edge strip): an agent that has finished its turn but still waits on something it started (its workers,
/// a command, reports coming in) is working, on your behalf; a Lead whose worker asks something asks too (it's what
/// holds the project up); only when nothing's left going is it done.
enum AgentShown {
    static func status(_ status: AgentStatus, hold: AgentHold?, workerAsks: Bool = false) -> AgentStatus {
        guard status == .done else { return status }
        if workerAsks { return .waiting }
        return hold == nil ? .done : .working
    }
}

enum AgentSummary {
    /// What the agents are doing in a few words: "1 ready · 2 working · 1 asks", "1 agent working". Stopped ones still
    /// waiting on something (see AgentHold, AgentShown) are counted working. A worker done with work to review
    /// (`ready`) is "ready", not "done".
    static func label(_ statuses: [AgentStatus], holds: [AgentHold?]) -> String { label(statuses, holds: holds, ready: []) }

    static func label(_ statuses: [AgentStatus], holds: [AgentHold?], ready: [Bool]) -> String {
        let held = { (i: Int) in i < holds.count ? holds[i] : nil }
        var asking = 0, working = 0, readyN = 0, done = 0
        for (i, s) in statuses.enumerated() {
            switch AgentShown.status(s, hold: held(i)) {
            case .waiting: asking += 1
            case .working: working += 1
            default:
                if s == .done, i < ready.count, ready[i] { readyN += 1 } else { done += 1 }
            }
        }
        let parts = [(readyN, "ready"), (working, "working"), (asking, asking == 1 ? "asks" : "ask"), (done, "done")].filter { $0.0 > 0 }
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
        /// What it's asking, as its screen says it (ChatLog.question's text), when it's stopped on a question.
        var question: [String]? = nil
        /// It shares the Lead's folder (no worktree): its changes are in the Lead's checkout already.
        var shared = false
        /// Lines it has added and removed (for a shared worker, in its own files).
        var changed = 0
    }

    /// A worker that's done with work to look at: commits on its branch, or (sharing the folder) changes in its files.
    static func ready(_ w: Worker) -> Bool {
        guard !w.exited, !w.starting, w.status == .done, w.hold == nil else { return false }
        return w.commits > 0 || (w.shared && w.changed > 0)
    }

    /// What a question on a screen asks, in a few words: its own question when it says one ("Run npm install?"), else
    /// what it's about (the line under "Bash command"), else its first line.
    static func asks(_ lines: [String]?) -> String? {
        let l = (lines ?? []).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = l.first else { return nil }
        let generic = ["do you want to", "would you like to"]
        if let q = l.last(where: { line in line.hasSuffix("?") && !generic.contains { line.lowercased().hasPrefix($0) } }) { return q }
        let headers = ["bash command", "edit file", "create file", "write", "read file", "fetch", "tool use"]
        if l.count > 1, headers.contains(where: { first.lowercased().hasPrefix($0) }) { return l[1] }
        return first
    }

    /// A worker's state in words, the one vocabulary the rail, the chip's menu and the agents list use: "Working ·
    /// Edit Foo.swift", "Asking · Run npm install?", "Ready to review · merges cleanly · 2 uncommitted", …
    static func worker(_ w: Worker) -> (String, Tint) {
        if w.exited { return ("Ended", .dim) }
        if w.starting { return ("Starting…", .dim) }
        guard let s = w.status else { return ("Claude Code ended", .dim) }
        switch s {
        case .working: return ("Working" + (w.activity.map { " · " + $0 } ?? ""), .status(s))
        case .waiting: return ("Asking · " + (asks(w.question) ?? "in its tab"), .status(s))
        case .failed: return ("Stopped with an error", .status(s))
        case .done:
            if let h = w.hold { return (h.label, .hold(h)) }
            if w.shared {
                return (w.changed > 0 ? "Ready to review · in your checkout" : "Done", .status(s))
            }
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

    /// The Lead's state: a worker that asks something first (it's what holds the project up), then a command it waits
    /// on, then reports to read, then the workers it waits on.
    static func lead(status: AgentStatus?, asking: [String], hold: AgentHold?, pending: Int) -> (String, Tint) {
        lead(status: status, asking: asking, hold: hold, pending: pending, activity: nil, question: nil)
    }

    /// With what it's doing (`activity`), what it asks (`question`), and how many of its workers are ready: done
    /// with nothing left going, it's "Ready to review · 2 ready".
    static func lead(status: AgentStatus?, asking: [String], hold: AgentHold?, pending: Int, activity: String?, question: [String]?,
                     ready: Int = 0) -> (String, Tint) {
        guard let status else { return ("Claude Code isn't running", .dim) }
        switch status {
        case .working: return ("Working" + (activity.map { " · " + $0 } ?? ""), .status(status))
        case .waiting: return (asks(question).map { "Asking · " + $0 } ?? "Asking you", .status(status))
        case .failed: return ("Stopped with an error", .status(status))
        case .done:
            if !asking.isEmpty { return (asking.joined(separator: ", ") + (asking.count == 1 ? " needs you" : " need you"), .status(.waiting)) }
            if case .command? = hold, let hold { return (hold.label, .hold(hold)) }
            if pending > 0 { return ("\(pending) report\(pending == 1 ? "" : "s") to read", .hold(.workers([]))) }
            if case .workers(let names)? = hold, !names.isEmpty, let hold { return (hold.label, .hold(hold)) }
            if ready > 0 { return ("Ready to review · \(ready) ready", .status(status)) }
            return ("Done", .status(status))
        }
    }

    /// How long a worker's been going: "12s", "4m", "1h 5m".
    static func elapsed(_ since: Date, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(since)))
        let m = s / 60
        return s < 60 ? "\(s)s" : m < 60 ? "\(m)m" : "\(m / 60)h \(m % 60)m"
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
        do {
            let sentAt = t0, gradle = "cd backend && ./gradlew bootRun"
            let read = "[Incubating] Problems report is available at: file:///w/build/reports/problems/problems-report.html"
            let mine = AgentHold.tabCommand(screen: read, started: sentAt.addingTimeInterval(3), sent: (gradle, sentAt))
            let later = AgentHold.tabCommand(screen: "npm test", started: sentAt.addingTimeInterval(600), sent: (gradle, sentAt))
            check("holds: a tab's command is what its agent sent there, not what the screen showed", mine == gradle
                  && CommandKind.keepsRunning(mine) && !CommandKind.keepsRunning(read) && later == "npm test"
                  && AgentHold.tabCommand(screen: "make", started: sentAt, sent: nil) == "make", mine + " / " + later)
        }
        check("holds: a Lead on its busy workers", lead == .workers(["w1", "w2"]) && lead?.label == "Waiting on w1 and w2"
              && AgentHold.workers(["a", "b", "c"]).label == "Waiting on 3 workers", "\(String(describing: lead))")
        check("holds: a Lead with reports to come", AgentHold.of(status: .done, commands: [], lead: ([("w1", false)], 2)) == .workers([])
              && AgentHold.of(status: .done, commands: [], lead: ([("w1", false)], 0)) == nil, "")
        let summary = AgentSummary.label([.done, .done, .working, .done], holds: [.workers(["w1"]), .command("make", since: t0), nil, nil])
        check("holds: what waits on something counts as working", summary == "3 working · 1 done"
              && AgentSummary.label([.done], holds: [.workers([])]) == "1 agent working"
              && AgentSummary.label([.waiting, .waiting], holds: [nil, nil]) == "2 agents ask"
              && AgentSummary.label([.done, .working, .working, .waiting], holds: [nil, nil, nil, nil], ready: [true, false, false, false]) == "1 ready · 2 working · 1 asks", summary)
        // The one rule: a Lead done with its workers still going is working; one whose worker asks, asks; all done, done.
        let leadHold = AgentHold.of(status: .done, commands: [], lead: ([("w1", true), ("w2", false)], 0))
        check("shown: a Lead done while its workers work is working, its worker asking asks, all done is done",
              AgentShown.status(.done, hold: leadHold) == .working
              && AgentShown.status(.done, hold: leadHold, workerAsks: true) == .waiting
              && AgentShown.status(.done, hold: AgentHold.of(status: .done, commands: [], lead: ([("w1", false)], 0))) == .done
              && AgentShown.status(.done, hold: .command("gh run watch", since: t0)) == .working
              && AgentShown.status(.working, hold: nil, workerAsks: true) == .working
              && AgentHold.workers(["a"]).rgb == AgentStatus.working.rgb
              && AgentRailStatus.lead(status: .done, asking: [], hold: nil, pending: 0, activity: nil, question: nil, ready: 2).0 == "Ready to review · 2 ready"
              && AgentRailStatus.lead(status: .done, asking: [], hold: .workers(["a", "b", "c", "d", "e"]), pending: 0).0 == "Waiting on 5 workers"
              && AgentSummary.label([.working, .done, .done, .done], holds: [nil, leadHold, nil, nil], ready: [false, false, true, false]) == "1 ready · 2 working · 1 done", "\(String(describing: leadHold))")
        let (ws, wt) = AgentRailStatus.worker(.init(status: .done, commits: 2, uncommitted: 1, lastMerge: .clean))
        let (ls, lt) = AgentRailStatus.lead(status: .done, asking: [], hold: .workers(["w1", "w2"]), pending: 0)
        check("rail: a worker ready to review, and its Lead waiting", ws == "Ready to review · merges cleanly · 1 uncommitted" && wt == .status(.done)
              && ls == "Waiting on w1 and w2" && lt == .hold(.workers(["w1", "w2"]))
              && AgentRailStatus.lead(status: .done, asking: [], hold: nil, pending: 3).0 == "3 reports to read"
              && AgentRailStatus.lead(status: .done, asking: ["w2"], hold: .workers(["w1"]), pending: 0).0 == "w2 needs you"
              && AgentRailStatus.lead(status: .working, asking: [], hold: nil, pending: 0, activity: "Read README.md", question: nil).0 == "Working · Read README.md"
              && AgentRailStatus.worker(.init(status: .waiting, question: ["Bash command", "npm install", "Do you want to proceed?"])).0 == "Asking · npm install"
              && AgentRailStatus.worker(.init(status: .waiting, question: ["Which branch should I base it on?"])).0 == "Asking · Which branch should I base it on?"
              && AgentRailStatus.worker(.init(status: .done, shared: true, changed: 12)).0 == "Ready to review · in your checkout"
              && AgentRailStatus.ready(.init(status: .done, commits: 1)) && !AgentRailStatus.ready(.init(status: .done))
              && AgentRailStatus.elapsed(Date(timeIntervalSince1970: 0), now: Date(timeIntervalSince1970: 12)) == "12s"
              && AgentRailStatus.elapsed(Date(timeIntervalSince1970: 0), now: Date(timeIntervalSince1970: 245)) == "4m"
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
