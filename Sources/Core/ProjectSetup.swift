import Foundation

// What the Projects flow's sheets ask and say, shared by the Mac's (ProjectSheets.swift) and Windows' (ProjectSheetsWindows
// .swift), so both ask the same things in the same words and start projects and workers alike.

/// What the New project sheet asked for.
struct ProjectSetup {
    var folder: String
    var name: String
    var firstMessage: String
    /// The workers' Claude Code permission mode (ProjectTools.workerModes).
    var mode: String
    /// Start them with the Lead's uncommitted changes rather than from its last commit.
    var includeChanges: Bool
    var uncommitted: Int
    var atMost: Int

    /// Each project's choices, by its Lead's pane, for the engine to hold its workers to.
    static var chosen: [String: ProjectSetup] = [:]

    /// What the Lead is told of them, after its introduction.
    var note: String {
        var s = "[Solanum] The user's choices for this project's workers: start them in permission mode \(mode) (pass mode: \"\(mode)\" to start_workers), and at most \(atMost) at once."
        if includeChanges, uncommitted > 0 {
            s += " They'd like the workers to start with their \(uncommitted) uncommitted change\(uncommitted == 1 ? "" : "s"), which worktrees don't carry: before you start workers, ask them whether to commit those files first."
        } else {
            s += " They start from the last commit."
        }
        return s
    }

    // MARK: The sheet's words

    /// What the workers may do without asking: the segments' titles, the mode each picks, and the line under them.
    static let modes: [(title: String, mode: String, hint: String)] = [
        ("Ask first", "manual", "Each one stops to ask before it edits a file or runs a command: you answer in its tab."),
        ("Edit files", "acceptEdits", "Each edits files without asking, and asks before it runs a command."),
        ("Edit and run", "auto", "Each edits and runs what it needs without stopping to ask; in its own worktree, its edits can't touch your checkout."),
    ]
    /// Edit and run, picked when the sheet opens.
    static let defaultMode = 2
    static let defaultAtMost = 4

    /// "At most N workers": what was typed, kept between one and ProjectTools.maxWorkers (4 when it isn't a number).
    static func atMost(_ typed: String) -> Int {
        min(ProjectTools.maxWorkers, max(1, Int(typed.trimmingCharacters(in: .whitespaces)) ?? defaultAtMost))
    }

    /// The folder's git state, read as the sheet opens: its branch and how many files have uncommitted changes.
    struct Facts: Equatable {
        var repo: Bool
        var branch: String?
        var uncommitted: Int
    }

    /// Run in the folder (sh): the branch on one line, the count of changed files on the next.
    static let factsScript = "git rev-parse --abbrev-ref HEAD && git status --porcelain | wc -l"

    static func parseFacts(ok: Bool, output: String) -> Facts {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        return ok && lines.count >= 2 ? Facts(repo: true, branch: lines[0], uncommitted: Int(lines[1]) ?? 0) : Facts(repo: false, branch: nil, uncommitted: 0)
    }

    /// "git repo · on main · 2 uncommitted files", under the folder; nil facts while they're being read.
    static func factsLine(_ facts: Facts?) -> String {
        guard let f = facts else { return "Looking at the folder…" }
        guard f.repo else { return "Not a git repository: workers share the folder, each keeping to its own files." }
        let changes = f.uncommitted == 0 ? "nothing uncommitted" : "\(f.uncommitted) uncommitted file\(f.uncommitted == 1 ? "" : "s")"
        return "git repo · on \(f.branch ?? "?") · \(changes)"
    }

    /// "Start them from": the two choices, with uncommitted changes to bring along.
    static func startFromChoices(_ uncommitted: Int) -> [String] {
        ["Last commit", "Include my \(uncommitted) change\(uncommitted == 1 ? "" : "s")"]
    }

    static let noChangesHint = "Workers start from your last commit (you have no uncommitted changes to bring along)."
    static let messagePlaceholder = "What should the Lead work on? (You can tell it later, too.)"
    static let atMostWords = "workers at once (each one costs its own tokens)"
}

/// The New worker sheet's choices and what they become: start_workers' arguments, and what the Lead is told.
enum NewWorkerForm {
    /// Its context: none, a copy of a member's, words of the user's own, or the Lead's to decide.
    enum Context: Int { case nothing = 0, copy, write, leadDecides }
    static let contextTitles = ["None", "Copy from", "Write it", "Lead decides"]
    /// How much of a member's it copies.
    static let depthTitles = ["Summary", "Whole conversation"]
    static let taskPlaceholder = "What it should do, and how to check it"
    static let filesPlaceholder = "Sources/Export/**, docs/export.md"
    static let contextPlaceholder = "What it should know: where things are, decisions made, what to skip"

    /// worker-1, worker-2…: the first not taken in the project.
    static func suggestedName(taken: Set<String>) -> String {
        (1...20).map { "worker-\($0)" }.first { !taken.contains($0) } ?? "worker"
    }

    /// The name it starts with: what was typed, cleaned as start_workers cleans names, else the suggestion.
    static func name(typed: String, suggested: String) -> String {
        ProjectTools.cleanName(typed.isEmpty ? suggested : typed) ?? suggested
    }

    /// A member as the dropdown shows it.
    static func title(_ member: String) -> String { member == "lead" ? "The Lead" : member }

    /// The line under the context choice. `size`: the member's context in tokens, nil while it's measured, .some(nil)
    /// when its session can't be found.
    static func contextHint(_ context: Context, whole: Bool, size: Int??) -> String {
        switch context {
        case .nothing: return "It starts from its task alone."
        case .write: return "It goes in its brief, as what you know of its part."
        case .leadDecides: return "Nothing starts yet: the Lead is asked to work out what it needs to know and to start it."
        case .copy:
            guard whole else { return "Solanum puts a digest of its session in the brief: its task, the files it changed, its commits and its latest messages." }
            switch size {
            case .some(.some(let n)): return "A fork of its Claude Code conversation: reads ~\(max(1, Int((Double(n) / 1000).rounded())))k tokens every turn."
            case .some(.none): return "Its Claude Code session can't be found to fork, so it gets the summary instead."
            case .none: return "A fork of its Claude Code conversation. Measuring its context…"
            }
        }
    }

    /// What's missing before it can start, said under the form.
    static func problem(task: String, context: Context, written: String) -> String? {
        if task.isEmpty { return "Give it a task." }
        if context == .write, written.isEmpty { return "Write what it should know, or pick None." }
        return nil
    }

    /// Lead decides: what the Lead is asked instead of anything starting.
    static func askLead(name: String, task: String) -> String {
        let ended = task.last.map { ".!?".contains($0) } ?? false
        return "[Solanum] The user wants a new worker, \(name): \(task)\(ended ? "" : ".") Decide what context it needs (your own knowledge in context/handoff, read_first, warm: true or context_from) and start it with start_workers."
    }

    /// start_workers' arguments for the worker, as the Lead would give them. `files`: as typed, comma-separated.
    static func arguments(name: String, task: String, context: Context, from: String, whole: Bool, written: String,
                          own: Bool, reports: Bool, files: String, mode: String?) -> [String: Any] {
        var worker: [String: Any] = ["name": name, "task": task, "worktree": own, "reports": reports]
        switch context {
        case .copy:
            worker["context_from"] = from
            worker["context_depth"] = whole ? "full" : "summary"
        case .write:
            worker["context"] = written
            worker["context_by"] = "user"
            worker["warm"] = false
        default:
            worker["warm"] = false
        }
        let list = files.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !own, !list.isEmpty { worker["files"] = list }
        var args: [String: Any] = ["workers": [worker], "worktrees": own]
        if let mode { args["mode"] = mode }
        return args
    }

    /// What the Lead is told once it's started.
    static func started(name: String, task: String, context: Context, from: String, whole: Bool, reports: Bool) -> String {
        let whose = from == "lead" ? "your" : from + "'s"
        let given = context == .copy ? " It started with " + (whole ? "a fork of \(whose) conversation." : "a digest of \(whose) context.")
            : context == .write ? " They wrote it some context of their own." : ""
        return "[Solanum] The user started a worker of their own, \(name), with this task: \"\(task)\".\(given) " + (reports
            ? "It reports to you when it's done, like the others."
            : "It's theirs: its results and questions stay in its tab, so you won't hear from it unless it tells you.")
    }

    /// The words at the foot of the form, left of its buttons.
    static func footNote(starting: Bool, own: Bool) -> String {
        starting ? "Starting…" : own ? "Starts from the Lead's last commit" : "Works in the Lead's folder as it is"
    }
}
