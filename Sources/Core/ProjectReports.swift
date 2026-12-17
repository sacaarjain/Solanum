import Foundation

// Reports: when a worker finishes a turn, Solanum tells the project's Lead in facts it gathers itself rather than the
// worker's word alone: what its branch holds (commits, files, lines), whether that merges cleanly into the Lead's
// checkout, how many tokens it used, and its own closing summary. Reports that come in close together go as one
// message, pasted into the Lead's Claude Code only when it's idle and the user hasn't typed anything since it finished
// (they'd be writing to it). And the scripts behind the Lead's tools to look at, merge and throw away a worker's work.
// Foundation only: Windows reads it too.

enum ProjectReports {
    /// Whether a worker's branch merges into the Lead's checkout as it stands.
    enum MergeCheck: Equatable {
        case clean
        case conflicts([String])
        /// It would merge, but git won't while these files, which its commits change, have uncommitted changes in the
        /// Lead's checkout.
        case uncommitted([String])
        /// git too old for merge-tree --write-tree (before 2.38), or no branch.
        case unknown
    }

    struct Facts {
        var name: String
        /// How long its turn took.
        var worked: TimeInterval = 0
        var branch: String?
        var commits = 0
        var uncommitted = 0
        /// "4 files changed, 120 insertions(+), 30 deletions(-)" against where it started, uncommitted changes included.
        var shortstat = ""
        /// Its changed files, a line each: "src/a.swift | 12 ++--".
        var files: [String] = []
        var merge: MergeCheck = .unknown
        /// The Lead's branch, that the merge check is against.
        var into: String?
        var outputTokens: Int?
        var context: Int?
        var summary: String?
        /// What it read before its first edit, next to all it read.
        var rampUp: ClaudeTranscript.RampUp?
        /// Shares the Lead's folder (no worktree of its own).
        var shared = false
        /// How the project's checks went on it (ProjectChecks.reportLine), when it has some.
        var checks: String?
        /// Its session's tokens in all, when counted (ProjectUsage).
        var tokens: ProjectUsage.Tokens?
    }

    // MARK: Gathering

    /// Run in the worker's worktree: commits since `base`, files with uncommitted changes, the short and the per-file
    /// stat against `base` (uncommitted changes included; untracked files counted apart), separated by \u{1E}.
    static func factsScript(base: String) -> String {
        let b = quote(base)
        return """
        git rev-list --count \(b)..HEAD 2>/dev/null; printf '\\036'
        git status --porcelain | wc -l | tr -d ' '; printf '\\036'
        git diff --shortstat \(b) 2>/dev/null; printf '\\036'
        git diff --stat=100,70 \(b) 2>/dev/null | sed '$d' | head -n 15; printf '\\036'
        git ls-files --others --exclude-standard | head -n 15
        """
    }

    static func parseFacts(_ out: String, into f: inout Facts) {
        let p = out.components(separatedBy: "\u{1E}").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard p.count >= 4 else { return }
        f.commits = Int(p[0]) ?? 0
        f.uncommitted = Int(p[1]) ?? 0
        f.shortstat = p[2]
        f.files = p[3].split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if p.count > 4 {
            let untracked = p[4].split(separator: "\n").map { String($0) + " (new, not added)" }
            f.files += untracked
        }
    }

    /// Run in the Lead's folder: its branch, then whether `branch` merges into it (git merge-tree, which touches nothing):
    /// "clean", or "conflicts" and the files, or "unknown"; then the files the branch changes, and the files with
    /// uncommitted changes in the Lead's checkout (git refuses a merge that would overwrite those).
    static func mergeCheckScript(branch: String) -> String {
        let b = quote(branch)
        return """
        git symbolic-ref -q --short HEAD || git rev-parse --short HEAD; printf '\\036'
        out=$(git merge-tree --write-tree --name-only --no-messages HEAD \(b) 2>/dev/null); s=$?
        if [ $s -eq 0 ]; then echo clean; elif [ $s -eq 1 ]; then echo conflicts; printf '%s\\n' "$out" | sed 1d; else echo unknown; fi
        printf '\\036'; git diff --name-only HEAD...\(b) 2>/dev/null
        printf '\\036'; git status --porcelain 2>/dev/null | cut -c4-
        """
    }

    static func parseMergeCheck(_ out: String) -> (into: String, merge: MergeCheck) {
        let p = out.components(separatedBy: "\u{1E}")
        let into = p.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lines = (p.count > 1 ? p[1] : "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if p.count > 3 {
            func paths(_ s: String) -> [String] {
                s.split(separator: "\n").flatMap { $0.components(separatedBy: " -> ") }
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) }.filter { !$0.isEmpty }
            }
            let dirty = Set(paths(p[3]))
            let overlap = paths(p[2]).filter { dirty.contains($0) }
            if !overlap.isEmpty, lines.first != "conflicts" { return (into, .uncommitted(Array(Set(overlap)).sorted())) }
        }
        switch lines.first {
        case "clean": return (into, .clean)
        case "conflicts": return (into, .conflicts(Array(Set(lines.dropFirst())).sorted()))
        default: return (into, .unknown)
        }
    }

    // MARK: Telling the Lead

    /// From git's short stat ("3 files changed, 40 insertions(+), 2 deletions(-)"): files, lines added and removed.
    static func lineCounts(_ shortstat: String) -> (files: Int, added: Int, removed: Int) {
        var out = (files: 0, added: 0, removed: 0)
        for part in shortstat.split(separator: ",") {
            let words = part.split(separator: " ")
            guard let n = words.first.flatMap({ Int($0) }), words.count > 1 else { continue }
            if words[1].hasPrefix("file") { out.files = n } else if words[1].hasPrefix("insertion") { out.added = n } else if words[1].hasPrefix("deletion") { out.removed = n }
        }
        return out
    }

    static func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000) : n >= 1000 ? "\(Int((Double(n) / 1000).rounded()))k" : "\(n)"
    }

    static func duration(_ t: TimeInterval) -> String {
        let m = Int(t / 60)
        return m < 1 ? "under a minute" : m < 60 ? "\(m) min" : "\(m / 60) h \(m % 60) min"
    }

    /// One worker's report.
    /// A worker stopped on a question (a permission, a choice): what the Lead's told, the question and its options as
    /// the worker's screen shows them. `options` empty: what's on its screen, with no menu read.
    static func question(worker name: String, text: [String], options: [(key: String, label: String)]) -> String {
        var out = "[Solanum] \"\(name)\" is asking something and is stopped until it's answered:\n"
        out += text.map { "  " + $0 }.joined(separator: "\n")
        if !options.isEmpty {
            out += "\n" + options.enumerated().map { "  \($0.offset + 1). \($0.element.label)" }.joined(separator: "\n")
            out += "\nAnswer it with answer_worker (name \"\(name)\", answer: an option's number or its words; words that match none go "
            out += "in where it takes your own answer). If it's the user's to decide (their preference, an outside or "
            out += "irreversible action), ask them first and answer with what they say."
        } else {
            out += "\n(Its screen shows no menu to answer from here: look at its tab with read_tab, or ask the user to answer it there.)"
        }
        return out
    }

    static func text(_ f: Facts) -> String {
        var lines = ["\(f.name) finished its turn (\(duration(f.worked)))."]
        if let b = f.branch {
            var l = "Branch \(b): " + (f.commits == 0 ? "no commits" : "\(f.commits) commit\(f.commits == 1 ? "" : "s")")
            if !f.shortstat.isEmpty { l += "; " + f.shortstat }
            l += f.uncommitted == 0 ? "; nothing uncommitted." : "; \(f.uncommitted) file\(f.uncommitted == 1 ? "" : "s") still uncommitted (not in the branch yet)."
            lines.append(l)
            lines += f.files.prefix(15).map { "  " + $0 }
            let into = f.into.map { " into your \($0)" } ?? ""
            switch f.merge {
            case .clean where f.commits > 0: lines.append("Its commits merge cleanly\(into).")
            case .clean: break
            case .conflicts(let files): lines.append("Its commits would conflict\(into) in: " + files.joined(separator: ", ") + ".")
            case .uncommitted(let files):
                lines.append("Its commits don't conflict, but they change files you have uncommitted changes in (" + files.joined(separator: ", ")
                             + "), so git won't merge them until those are committed or set aside.")
            case .unknown: break
            }
        } else if f.shared {
            lines.append("It works in your folder" + (f.shortstat.isEmpty ? "." : ", where git shows: " + f.shortstat + "."))
        }
        if let c = f.checks { lines.append(c) }
        if let t = f.tokens, t.total > 0 {
            lines.append("Tokens: \(tokens(t.total)) in all (\(tokens(t.read)) read, \(tokens(t.output)) written)" + (f.context.map { ", \(tokens($0)) of context now" } ?? "") + ".")
        } else if let o = f.outputTokens {
            lines.append("Tokens: \(tokens(o)) written" + (f.context.map { ", \(tokens($0)) of context" } ?? "") + ".")
        }
        if let r = f.rampUp, r.total > 0 { lines.append(rampUpLine(r)) }
        if let s = f.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            let cut = s.count > 2500 ? String(s.prefix(2500)) + " […]" : s
            lines.append("Its last message:\n" + cut.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n"))
        }
        return lines.joined(separator: "\n")
    }

    /// "Catching up: 1.2M of 1.6M tokens read (75%) and 14 of 18 min, before its first edit."
    static func rampUpLine(_ r: ClaudeTranscript.RampUp) -> String {
        guard r.edited else { return "Catching up: it edited nothing; all \(tokens(r.total)) tokens it read went on reading (100%)." }
        let pct = Int((Double(r.before) / Double(max(1, r.total)) * 100).rounded())
        var s = "Catching up: \(tokens(r.before)) of \(tokens(r.total)) tokens read (\(pct)%)"
        if let a = r.minutesBefore, let b = r.minutes, b >= 1 { s += " and \(Int(a.rounded())) of \(Int(b.rounded())) min" }
        return s + ", before its first edit."
    }

    /// The workers a pasted report is about ("fix-login finished its turn" lines), in order.
    static func workerNames(inReport text: String) -> [String] {
        var out: [String] = []
        for line in text.split(separator: "\n") {
            guard let r = line.range(of: " finished its turn") else { continue }
            let name = String(line[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !name.contains(" "), !out.contains(name) { out.append(name) }
        }
        return out
    }

    /// So the chat can show whose each part of a reply is (WorkerNames.tag).
    static let nameEachPoint = "If your reply or your questions cover more than one worker, start each point about one with its name and a colon."

    /// Reports with those of a worker that finished more than once (the Lead was busy) as one: how things are now, from its
    /// last, with what it said each time, oldest first.
    static func onePerWorker(_ reports: [String]) -> [String] {
        let said = "\nIts last message:\n", ended = " finished its turn ("
        func name(_ r: String) -> String? { r.range(of: ended).map { String(r[..<$0.lowerBound]) }.flatMap { $0.contains(where: \.isWhitespace) ? nil : $0 } }
        let names = reports.map(name)
        return reports.indices.compactMap { i in
            guard let n = names[i] else { return reports[i] }
            let all = reports.indices.filter { names[$0] == n }
            guard all.count > 1 else { return reports[i] }
            guard i == all.last else { return nil }
            let messages = all.compactMap { k in reports[k].range(of: said).map { String(reports[k][$0.upperBound...]) } }
            var facts = reports[i].range(of: said).map { String(reports[i][..<$0.lowerBound]) } ?? reports[i]
            // The time of the turn that took any, not of a few words after it.
            let short = ended + duration(0) + ")."
            if facts.hasPrefix(n + short), let k = all.last(where: { !reports[$0].hasPrefix(n + short) }), let line = reports[k].split(separator: "\n").first {
                facts = String(line) + String(facts.dropFirst((n + short).count))
            }
            if messages.isEmpty { return facts }
            return facts + (messages.count == 1 ? said : "\nIts last \(messages.count) messages, oldest first:\n") + messages.joined(separator: "\n>\n> ---\n>\n")
        }
    }

    /// What's waiting for the Lead, as the one message pasted into its session: notes of what the user did ("[Solanum]
    /// The user merged …"), then workers' reports.
    static func message(_ pending: [String]) -> String {
        let notes = pending.filter { $0.hasPrefix("[Solanum]") }.map { $0.dropFirst(9).trimmingCharacters(in: .whitespacesAndNewlines) }
        let reports = onePerWorker(pending.filter { !$0.hasPrefix("[Solanum]") })
        var parts: [String] = []
        if !notes.isEmpty { parts.append("[Solanum] " + ProjectCollisions.joined(notes).joined(separator: "\n\n")) }
        if !reports.isEmpty {
            let head = reports.count == 1 ? "A worker finished:" : "\(reports.count) worker reports:"
            parts.append(notes.isEmpty ? "[Solanum] " + head : head)
            parts += reports
            parts.append("(Look with worker_diff; merge_worker or discard_worker when you're sure; tell_worker to answer one or send it more. Tell the user what's done. \(nameEachPoint))")
        }
        return parts.joined(separator: "\n\n")
    }

    /// What project_status gave a Lead, in two: the reports and notes that were waiting for it (as `message` puts them,
    /// which come first), and the status itself. nil when none were waiting.
    static func reports(inStatus text: String) -> (reports: String, rest: String)? {
        guard text.hasPrefix("[Solanum]"), let r = text.range(of: "\n\nProject \"", options: .backwards) else { return nil }
        return (String(text[..<r.lowerBound]), String(text[r.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Whether a report can be pasted into the Lead now: Claude Code there finished its turn (not working, not asking
    /// something, where a paste would be taken as the answer), has been quiet a moment, and the user hasn't typed into
    /// it since (they'd be writing a prompt, which the report would join). `aside`: whether a side question's panel (/btw)
    /// is up there, which would take it as another question; looked at last, as it reads the screen.
    static func canDeliver(leadDone: Bool, bracketed: Bool, quietFor: TimeInterval, lastKey: Date, stoppedAt: Date?, aside: @autoclosure () -> Bool = false) -> Bool {
        guard leadDone, bracketed, quietFor >= 1.5, let stoppedAt, lastKey < stoppedAt else { return false }
        return !aside()
    }

    /// A worker's activity and tokens so far, for project_status: "now: Edit a.swift (20 s ago); to-do 2/5: Writing
    /// tests; tokens 28k written, 1.2M read".
    static func progressLine(_ a: ClaudeTranscript.Activity?, usage: (output: Int, input: Int, context: Int)?, now: Date) -> String {
        var parts: [String] = []
        if let a {
            if let t = a.lastTool {
                let ago = a.lastToolAt.map { max(0, Int(now.timeIntervalSince($0))) }
                parts.append("now: \(t)" + (ago.map { " (\($0 < 60 ? "\($0) s" : "\($0 / 60) min") ago)" } ?? ""))
            }
            if a.todosTotal > 0 { parts.append("to-do \(a.todosDone)/\(a.todosTotal)" + (a.todo.map { ": " + $0 } ?? "")) }
        }
        if let u = usage { parts.append("tokens \(tokens(u.output)) written, \(tokens(u.input)) read") }
        return parts.joined(separator: "; ")
    }

    // MARK: Merging and throwing away

    /// git's complaint, cut to the lines that say what's wrong: errors, conflicts and the files they name, without its
    /// progress ("Updating 724901c..bff4727", "Fast-forward", "Auto-merging x") and hints. All of it when nothing's left.
    static func gitError(_ output: String) -> String {
        let lines = ProjectChecks.lines(output)
        var kept: [String] = []
        var inList = false
        for l in lines {
            let t = l.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { inList = false; continue }
            if t.hasPrefix("error:") || t.hasPrefix("fatal:") || t.hasPrefix("CONFLICT") || t.hasPrefix("Automatic merge failed") || t.hasPrefix("Aborting") {
                kept.append(t)
                inList = t.hasSuffix(":")
                continue
            }
            if inList, l.hasPrefix("\t") || l.hasPrefix("    ") { kept.append("  " + t); continue }
            inList = false
        }
        let out = kept.isEmpty ? lines.filter { !$0.hasPrefix("hint:") && !$0.hasPrefix("Updating ") && $0 != "Fast-forward" && !$0.hasPrefix("Auto-merging") }.joined(separator: "\n") : kept.joined(separator: "\n")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// git pathspecs for a sharing worker's claims (relative to the project's folder, where it's run).
    private static func pathspecs(_ claims: [String]) -> String { claims.map { quote(":(glob)" + $0) }.joined(separator: " ") }

    /// Run in the project's folder: a sharing worker's changes, to its own files only (committed nowhere; against HEAD),
    /// with untracked files among them named.
    static func sharedDiffScript(claims: [String], statOnly: Bool) -> String {
        let p = pathspecs(claims)
        return statOnly
            ? "git diff --stat=120,80 HEAD -- \(p); git ls-files --others --exclude-standard -- \(p) | sed 's/$/ (new, not added)/'"
            : "git diff HEAD -- \(p) | head -c 120000; u=$(git ls-files --others --exclude-standard -- \(p)); [ -n \"$u\" ] && printf '\\nUntracked (not added yet):\\n%s\\n' \"$u\""
    }

    /// Run in the project's folder: the files among a sharing worker's claims that differ from HEAD or are new, one a line.
    static func sharedChangedScript(claims: [String]) -> String {
        let p = pathspecs(claims)
        return "{ git diff --name-only --relative HEAD -- \(p); git ls-files --others --exclude-standard -- \(p); } | sort -u"
    }

    /// Run in the project's folder: puts a sharing worker's files back as HEAD has them (and removes those it made).
    static func revertScript(claims: [String]) -> String {
        let p = pathspecs(claims)
        // File by file: one pathspec git doesn't know would stop a checkout of them all. Files it added go back to
        // untracked first, and then, with its new ones, are removed. What's still changed after is printed.
        return """
        git diff --name-only --relative --diff-filter=a HEAD -- \(p) | while IFS= read -r f; do git checkout -q HEAD -- "$f"; done
        git diff --name-only --relative --diff-filter=A HEAD -- \(p) | while IFS= read -r f; do git rm -q --cached -- "$f" >/dev/null; done
        git clean -fq -- \(p)
        { git diff --name-only --relative HEAD -- \(p); git ls-files --others --exclude-standard -- \(p); } | sort -u
        """
    }

    /// Run in the Lead's folder: merges `branch` into its checkout (a merge commit unless it fast-forwards), printing the
    /// commit it's on after; a merge that stops is undone.
    static func mergeScript(branch: String) -> String {
        let b = quote(branch)
        return """
        git merge --no-edit \(b) >&2 || { git rev-parse -q --verify MERGE_HEAD >/dev/null && git merge --abort; exit 1; }
        git rev-parse --short HEAD
        """
    }

    /// Run in the Lead's folder: removes the worktree on `branch` (uncommitted changes and all) and the branch, printing
    /// the commit the branch was on (it can be brought back with git branch <name> <commit>). Only one Solanum made (in
    /// .claude/worktrees): a checkout the user had, and its branch, are never removed, whoever asks.
    static func discardScript(branch: String) -> String {
        let b = quote(branch)
        return """
        wt=$(git worktree list --porcelain | awk -v want="branch refs/heads/"\(b) '/^worktree /{p=substr($0,10)} $0==want{print p}')
        case "$wt" in ""|*/.claude/worktrees/*) ;; *) echo "$wt isn't a worktree Solanum made, so it stays" >&2; exit 1;; esac
        [ -n "$wt" ] && { git worktree remove --force "$wt" >&2 || exit 1; }
        last=$(git rev-parse -q --verify --short refs/heads/\(b)) || exit 0
        git branch -D \(b) >/dev/null && printf '%s' "$last"
        """
    }

    /// Run in the worker's worktree: its changes since `base`, committed and not, as a patch, with untracked files named.
    static func diffScript(base: String, statOnly: Bool) -> String {
        let b = quote(base)
        return statOnly
            ? "git diff --stat=120,80 \(b); git ls-files --others --exclude-standard | sed 's/$/ (new, not added)/'"
            : "git diff \(b) | head -c 120000; u=$(git ls-files --others --exclude-standard); [ -n \"$u\" ] && printf '\\nUntracked (not added yet):\\n%s\\n' \"$u\""
    }

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

extension ClaudeTranscript {
    /// Tokens a session used, from its transcript: written in all and read in all (each message counted once, though
    /// Claude Code logs a message's parts on lines of their own; reading counts the cached context each turn reads
    /// again), and the context its last message had.
    static func usage(_ data: Data) -> (output: Int, input: Int, context: Int)? {
        var output: [String: Int] = [:], input: [String: Int] = [:]
        var context: Int?
        var n = 0
        for raw in data.split(separator: UInt8(ascii: "\n")) {
            guard raw.contains(UInt8(ascii: "u")),
                  let record = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any],
                  record["type"] as? String == "assistant", record["isSidechain"] as? Bool != true,
                  let message = record["message"] as? [String: Any], let u = message["usage"] as? [String: Any] else { continue }
            func int(_ k: String) -> Int { (u[k] as? NSNumber)?.intValue ?? 0 }
            n += 1
            let id = message["id"] as? String ?? "#\(n)"
            let read = int("input_tokens") + int("cache_creation_input_tokens") + int("cache_read_input_tokens")
            output[id] = int("output_tokens")
            input[id] = read
            context = read + int("output_tokens")
        }
        guard let context else { return nil }
        return (output.values.reduce(0, +), input.values.reduce(0, +), context)
    }

    /// What a session read before its first edit (Edit, MultiEdit, Write, NotebookEdit) next to what it read in all,
    /// and how long that took next to its whole time: what catching up cost it. `edited` false: it changed nothing.
    struct RampUp: Equatable {
        var before: Int
        var total: Int
        var minutesBefore: Double?
        var minutes: Double?
        var edited: Bool
    }

    static func rampUp(_ data: Data) -> RampUp? {
        var read: [String: Int] = [:]
        var order: [String] = []
        var firstEdit: Int?
        var start: Date?, editAt: Date?, end: Date?
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var n = 0
        for raw in data.split(separator: UInt8(ascii: "\n")) {
            guard let record = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any], record["isSidechain"] as? Bool != true else { continue }
            if let t = (record["timestamp"] as? String).flatMap({ iso.date(from: $0) }) {
                if start == nil { start = t }
                end = t
            }
            guard record["type"] as? String == "assistant", let message = record["message"] as? [String: Any] else { continue }
            n += 1
            let id = message["id"] as? String ?? "#\(n)"
            if let u = message["usage"] as? [String: Any] {
                func int(_ k: String) -> Int { (u[k] as? NSNumber)?.intValue ?? 0 }
                if read[id] == nil { order.append(id) }
                read[id] = int("input_tokens") + int("cache_creation_input_tokens") + int("cache_read_input_tokens")
            }
            if firstEdit == nil, let parts = message["content"] as? [[String: Any]],
               parts.contains(where: { $0["type"] as? String == "tool_use" && ["Edit", "MultiEdit", "Write", "NotebookEdit"].contains($0["name"] as? String ?? "") }) {
                firstEdit = order.firstIndex(of: id) ?? order.count
                editAt = (record["timestamp"] as? String).flatMap { iso.date(from: $0) }
            }
        }
        guard !order.isEmpty else { return nil }
        let total = order.compactMap { read[$0] }.reduce(0, +)
        let before = order.prefix(firstEdit ?? order.count).compactMap { read[$0] }.reduce(0, +)
        func mins(_ a: Date?, _ b: Date?) -> Double? { a.flatMap { a in b.map { $0.timeIntervalSince(a) / 60 } } }
        return RampUp(before: before, total: total, minutesBefore: mins(start, editAt), minutes: mins(start, end), edited: firstEdit != nil)
    }

    /// What a session is doing, from its transcript: its latest tool call ("Edit Sources/a.swift") and when, and its
    /// to-do list (TodoWrite): the item in progress, and how many of how many are done.
    struct Activity: Equatable {
        var lastTool: String?
        var lastToolAt: Date?
        var todo: String?
        var todosDone = 0
        var todosTotal = 0
    }

    static func activity(_ data: Data) -> Activity {
        var a = Activity()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for raw in data.split(separator: UInt8(ascii: "\n")) {
            guard raw.contains(UInt8(ascii: "t")),
                  let record = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any],
                  record["type"] as? String == "assistant", record["isSidechain"] as? Bool != true,
                  let message = record["message"] as? [String: Any], let parts = message["content"] as? [[String: Any]] else { continue }
            for part in parts where part["type"] as? String == "tool_use" {
                let name = part["name"] as? String ?? "tool"
                let input = part["input"] as? [String: Any] ?? [:]
                if name == "TodoWrite", let todos = input["todos"] as? [[String: Any]] {
                    a.todosTotal = todos.count
                    a.todosDone = todos.filter { $0["status"] as? String == "completed" }.count
                    let current = todos.first { $0["status"] as? String == "in_progress" }
                    a.todo = (current?["activeForm"] as? String) ?? (current?["content"] as? String)
                    continue
                }
                a.lastTool = toolSummary(name, input)
                a.lastToolAt = (record["timestamp"] as? String).flatMap { iso.date(from: $0) }
            }
        }
        return a
    }

    /// A tool call in a few words: its name and what it's on.
    /// What each of Solanum's tools about a worker did, before its name: "Told fix-login".
    static let workerVerbs = ["worker_diff": "Looked at the changes of", "tell_worker": "Told", "answer_worker": "Answered", "merge_worker": "Merge",
                              "discard_worker": "Discard", "read_context": "Read the context of", "start_workers": "Start"]

    static func workerVerb(_ name: String, _ input: [String: Any]) -> String? {
        guard let tool = solanumTool(name) else { return nil }
        return tool == "tell_worker" && input["interrupt"] as? Bool == true ? "Interrupted" : workerVerbs[tool]
    }

    /// One of Solanum's own tools: "mcp__solanum__tell_worker" → "tell_worker".
    static func solanumTool(_ name: String) -> String? { name.hasPrefix("mcp__solanum__") ? String(name.dropFirst(14)) : nil }

    /// A tool's name as people read it: an MCP server's is "mcp__solanum__open_page" → "Solanum: open page".
    static func toolName(_ name: String) -> String {
        guard name.hasPrefix("mcp__"), let r = name.range(of: "__", range: name.index(name.startIndex, offsetBy: 5)..<name.endIndex) else { return name }
        let server = name[name.index(name.startIndex, offsetBy: 5)..<r.lowerBound].replacingOccurrences(of: "_", with: " ")
        let tool = name[r.upperBound...].replacingOccurrences(of: "_", with: " ")
        guard !server.isEmpty, !tool.isEmpty else { return name }
        return server.prefix(1).uppercased() + server.dropFirst() + ": " + tool
    }

    /// "a", "a and b", "a, b and c".
    static func joined(_ names: [String]) -> String {
        names.count < 2 ? names.first ?? "" : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }

    static func toolSummary(_ name: String, _ input: [String: Any]) -> String {
        func short(_ path: String) -> String {
            let parts = path.split(separator: "/")
            return parts.suffix(2).joined(separator: "/")
        }
        func cut(_ s: String, _ n: Int = 60) -> String {
            let line = s.split(separator: "\n").first.map(String.init) ?? s
            return line.count > n ? String(line.prefix(n)) + "…" : line
        }
        let who = ChatTool.workers(name, input)
        if let verb = workerVerb(name, input), !who.isEmpty { return verb + " " + joined(who) }
        if solanumTool(name) == ChatQuestions.tool {
            guard let s = ChatQuestions.settles(input) else { return "Checked off its open questions" }
            return s.isEmpty ? "Looked at its open questions" : "Checked off: " + cut(s.joined(separator: " · "), 90)
        }
        let name = toolName(name)
        if let p = input["file_path"] as? String ?? input["notebook_path"] as? String { return "\(name) \(short(p))" }
        if name == "Bash", let c = input["description"] as? String ?? input["command"] as? String { return "Bash: " + cut(c) }
        if let p = input["pattern"] as? String { return "\(name) " + cut(p, 40) }
        if let d = input["description"] as? String { return "\(name): " + cut(d) }
        if let u = input["url"] as? String ?? input["query"] as? String { return "\(name) " + cut(u) }
        return name
    }
}
