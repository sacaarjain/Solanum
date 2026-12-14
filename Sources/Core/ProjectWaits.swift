import Foundation

// wait_for: instead of an agent sleeping and polling (`sleep 60; gh run view`, a loop on a build), it asks Solanum to
// wait for what it's waiting on, and the call returns when that happens: a worker's report or question (for the Lead),
// a shell command or job exiting, a GitHub Actions run finishing, a file or folder changing, a branch moving, or (for a
// worker) a message for it. Whichever comes first; at the timeout it says it's still waiting. Foundation only: Windows
// reads it too.

enum ProjectWaits {
    static let defaultTimeout: TimeInterval = 600
    static let maxTimeout: TimeInterval = 1800

    /// What a wait_for call waits on.
    struct Ask: Equatable {
        /// A worker's name, or "any".
        var worker: String?
        var command: String?
        var job: String?
        var githubRun: String?
        var path: String?
        var branch: String?
        var messages = false
        var timeout: TimeInterval = defaultTimeout

        var isEmpty: Bool { worker == nil && command == nil && job == nil && githubRun == nil && path == nil && branch == nil && !messages }
    }

    /// A number as JSON gives it (Int, Double or NSNumber, as each system's Foundation reads it), or in a string.
    static func number(_ v: Any?) -> Double? {
        if let i = v as? Int { return Double(i) }
        if let d = v as? Double { return d }
        if let n = v as? NSNumber { return n.doubleValue }
        return (v as? String).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }

    static func parse(_ args: [String: Any]) -> Result<Ask, ProjectTools.ProjectError> {
        func string(_ k: String) -> String? {
            let v = (args[k] as? String ?? (args[k] is Bool ? nil : number(args[k]).map { String(Int($0)) }))?.trimmingCharacters(in: .whitespacesAndNewlines)
            return v?.isEmpty == false ? v : nil
        }
        var a = Ask()
        a.worker = string("worker").map { $0.lowercased() == "any" ? "any" : ProjectTools.cleanName($0) ?? $0 }
        a.command = string("command")
        a.job = string("job")
        a.githubRun = string("github_run")
        a.path = string("path")
        a.branch = string("branch")
        a.messages = args["messages"] as? Bool ?? false
        if let t = number(args["timeout_seconds"]) {
            a.timeout = min(maxTimeout, max(5, t))
        }
        if let r = a.githubRun, r != "latest", !r.allSatisfy(\.isNumber) {
            return .failure(.init("github_run is a run's id (the number in its URL, or from gh run list) or \"latest\"."))
        }
        if let b = a.branch, b.hasPrefix("-") || b.contains("..") || b.contains(" ") { return .failure(.init("\"\(b)\" isn't a branch name.")) }
        if a.command != nil, a.job != nil { return .failure(.init("Give command or job, not both: job waits on one started before.")) }
        if a.isEmpty { return .failure(.init("Say what to wait for: worker, command, job, github_run, path, branch or messages.")) }
        return .success(a)
    }

    /// Run in the caller's folder: watches a GitHub Actions run (the newest on the folder's branch for "latest") until it
    /// finishes, then shows it; exits as the run ended (0 when it succeeded). One light look a minute: GitHub's API
    /// allows an account 5,000 calls an hour, shared by every agent on it (gh run watch makes several every few seconds).
    static func githubScript(_ run: String) -> String {
        let pick = run == "latest"
            ? "b=$(git branch --show-current 2>/dev/null); id=$(gh run list ${b:+--branch \"$b\"} --limit 1 --json databaseId --jq '.[0].databaseId' 2>&1) || { echo \"$id\"; exit 2; }"
            : "id=\(run)"
        return pick + """

        [ -n "$id" ] || { echo "No GitHub Actions run found for this branch."; exit 2; }
        echo "GitHub Actions run $id:"
        while :; do
          st=$(gh run view "$id" --json status --jq .status 2>&1) || { echo "$st"; exit 2; }
          [ "$st" = completed ] && break
          sleep 60
        done
        c=$(gh run view "$id" --json conclusion --jq .conclusion 2>/dev/null)
        gh run view "$id" 2>&1 | head -n 40
        [ "$c" = success ]
        """
    }

    /// Whether something waiting for the Lead came from worker `name`: its report, its question, what it told the Lead or
    /// another worker, its joining or leaving.
    static func about(_ text: String, worker name: String) -> Bool {
        let first = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
        return first.hasPrefix(name + " finished its turn") || first.contains("\"\(name)\"") || first.hasPrefix("[Solanum] \(name) ")
    }

    /// A file's or folder's state, to see it change: whether it's there, and for a file its size and time, for a folder
    /// how many entries, their sizes and the newest time.
    static func signature(_ path: String, limit: Int = 20_000) -> String {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return "absent" }
        func stamp(_ p: String) -> (Int, Double) {
            let a = try? fm.attributesOfItem(atPath: p)
            return ((a?[.size] as? NSNumber)?.intValue ?? 0, (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        }
        guard isDir.boolValue else { let s = stamp(path); return "file \(s.0) \(s.1)" }
        var count = 0, size = 0
        var newest = stamp(path).1
        if let e = fm.enumerator(atPath: path) {
            while let rel = e.nextObject() as? String, count < limit {
                if rel == ".git" || rel.hasPrefix(".git/") || rel.hasSuffix("/.git") { e.skipDescendants(); continue }
                let s = stamp(path + "/" + rel)
                count += 1
                size &+= s.0
                newest = max(newest, s.1)
            }
        }
        return "folder \(count) \(size) \(newest)"
    }

    /// How a change to a watched path reads.
    static func change(from a: String, to b: String) -> String {
        if a == "absent" { return "appeared" }
        if b == "absent" { return "was removed" }
        return "changed"
    }

    /// What's said when the time's up.
    static func stillWaiting(_ ask: Ask, after t: TimeInterval, job: String?) -> String {
        var what: [String] = []
        if let w = ask.worker { what.append(w == "any" ? "any worker" : w) }
        if let job { what.append("\(job) (\(ask.command ?? ask.githubRun.map { "GitHub run \($0)" } ?? "still running"))") }
        if let p = ask.path { what.append(p) }
        if let b = ask.branch { what.append("branch \(b)") }
        if ask.messages { what.append("a message") }
        var s = "Nothing yet after \(ProjectChecks.short(t)): still waiting for " + what.joined(separator: ", ") + "."
        if let job { s += " \(job) keeps running: wait_for job \"\(job)\" waits on it again." }
        return s + " Call wait_for again to keep waiting, or do something else meanwhile."
    }
}

// The project's notes board: facts one worker posts for the others (and the Lead), which those working get as they go
// and the others with their next message.
enum ProjectNotes {
    struct Note: Equatable {
        let from: String
        let text: String
        let at: Date
    }

    static let maxLength = 4000
    static let maxNotes = 300

    /// A note as it's typed into a worker's (or the Lead's) Claude Code.
    static func message(_ n: Note) -> String { "[Project note from \(n.from)] \(n.text)" }

    /// Several, as one message.
    static func message(_ notes: [Note]) -> String {
        notes.count == 1 ? message(notes[0]) : "[Project notes]\n" + notes.map { "- \($0.from): \($0.text)" }.joined(separator: "\n")
    }

    /// read_notes' answer.
    static func board(_ notes: [Note], now: Date) -> String {
        guard !notes.isEmpty else { return "The project's notes board is empty. post_note adds to it." }
        return "The project's notes, oldest first:\n" + notes.map { n in
            let ago = max(0, Int(now.timeIntervalSince(n.at) / 60))
            return "- \(n.from) (\(ago == 0 ? "just now" : "\(ago) min ago")): \(n.text)"
        }.joined(separator: "\n")
    }
}

// Warm start: a worker can start as a fork of the Lead's Claude Code conversation (`claude --resume <id>
// --fork-session`), knowing what the Lead knows, its brief its first message. Claude Code looks a session up in the
// folder it's started in (~/.claude/projects/<folder>/<id>.jsonl), so the Lead's transcript is copied there first when
// the worker works elsewhere (its worktree); the fork writes a new session of its own, and the copy is removed once the
// worker's session is running. A fork costs the Lead's context on every turn the worker takes, so it's chosen by
// default only while that's small.
enum WarmStart {
    /// The Lead's context under which a fork costs less than catching up: a worker starting cold commonly reads about
    /// this much of the code before its first edit, and every turn it takes re-reads its whole context.
    static let autoLimit = 60_000

    /// Whether a worker starts warm, and a note for the Lead when it doesn't as asked or chosen. `asked`: start_workers'
    /// warm (nil: leave it to Solanum).
    static func decide(asked: Bool?, session: String?, context: Int?) -> (warm: Bool, note: String?) {
        if asked == false { return (false, nil) }
        guard session != nil else {
            return (false, asked == true ? "Solanum couldn't find your Claude Code session to fork, so they started cold." : nil)
        }
        if asked == true { return (true, nil) }
        guard let c = context else { return (false, nil) }
        if c <= autoLimit { return (true, nil) }
        return (false, "They started cold: your conversation's context is \(ProjectReports.tokens(c)) tokens, which every turn of a fork would read again (warm: true forks it anyway).")
    }

    /// The agent's command made to fork `session`.
    static func command(_ agent: String, session: String) -> String { agent + " --resume " + session + " --fork-session" }

    /// A transcript up to its last whole line (it may be being written).
    static func completeLines(_ data: Data) -> Data {
        guard let nl = data.lastIndex(of: 10) else { return Data() }
        return Data(data[data.startIndex...nl])
    }
}
