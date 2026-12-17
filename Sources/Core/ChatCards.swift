import Foundation

// What the chat's cards show, read from what Solanum and Claude Code write: a worker report's facts, worker by worker
// (from ProjectReports.text's lines); a worker's brief, its task alone; a permission prompt on Claude Code's screen
// (what it wants to do, and its options in a few words); and Claude Code's busy line, tidied.
// Foundation only: Windows reads it too.

enum ChatCards {
    // MARK: Tab notices

    /// What Solanum told an agent about a tab it opened (AgentTabs.watchOpened): "tab-8 (qa runs) finished: npm test
    /// exited 0 after 23.1s. Its last lines: …", or "tab-8 (qa runs): its shell ended. …".
    struct TabNotice: Equatable {
        var tab: String
        var title: String
        var command: String?
        var exit: Int?
        var after: String?
        var ended = false
        /// All of it, as sent.
        var text: String

        /// In a few words: "exited 0 after 23.1s", "its shell ended".
        var outcome: String {
            if ended { return "its shell ended" }
            return "exited \(exit ?? 0)" + (after.map { " after " + $0 } ?? "")
        }
    }

    /// The tab notices a "[Solanum]" message (without that prefix) is made of; none when it's anything else.
    static func tabNotices(_ body: String) -> [TabNotice] {
        var chunks: [[String]] = []
        for line in body.components(separatedBy: "\n") {
            if line.range(of: #"^tab-\d+ \("#, options: .regularExpression) != nil { chunks.append([line]) } else if !chunks.isEmpty { chunks[chunks.count - 1].append(line) } else if !line.trimmingCharacters(in: .whitespaces).isEmpty { return [] }
        }
        guard let finished = try? NSRegularExpression(pattern: #"^(tab-\d+) \((.*?)\) finished: ([\s\S]*?) exited (-?\d+)(?: after (.+?))?\.(?= Its last lines:|\n|$)"#),
              let ended = try? NSRegularExpression(pattern: #"^(tab-\d+) \((.*?)\): its shell ended"#) else { return [] }
        var out: [TabNotice] = []
        for c in chunks {
            let text = c.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let ns = text as NSString, all = NSRange(location: 0, length: ns.length)
            func group(_ m: NSTextCheckingResult, _ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
            if let m = finished.firstMatch(in: text, range: all) {
                out.append(TabNotice(tab: group(m, 1) ?? "", title: group(m, 2) ?? "", command: group(m, 3), exit: group(m, 4).flatMap { Int($0) },
                                     after: group(m, 5), text: text))
            } else if let m = ended.firstMatch(in: text, range: all) {
                out.append(TabNotice(tab: group(m, 1) ?? "", title: group(m, 2) ?? "", ended: true, text: text))
            } else {
                return []
            }
        }
        return out
    }

    // MARK: Reports

    struct Report: Equatable {
        struct Worker: Equatable {
            var name: String
            /// How long its turn took ("6 min").
            var worked = ""
            var branch: String?
            var commits = 0
            var files = 0
            var added = 0
            var removed = 0
            var uncommitted = 0
            /// Whether its branch merges into the Lead's checkout, in a few words: "merges cleanly into main".
            var merge: String?
            /// Its commits merge cleanly.
            var mergeable = false
            /// The Lead's branch, that it merges into.
            var into: String?
            /// It shares the Lead's folder (its work is already there).
            var shared = false
            var tokens: String?
            /// How much of what it read went on catching up, before its first edit: "75%".
            var catchUp: String?
            /// Its last message.
            var summary = ""
        }
        /// What came before the reports: notes of what the user did.
        var notes: String
        var workers: [Worker]
    }

    /// A "[Solanum]" message (without that prefix), read as its notes and its workers' reports. The Lead's own
    /// instructions at the end are left out.
    static func report(_ body: String) -> Report {
        var notes: [String] = []
        var workers: [Report.Worker] = []
        var inSummary = false
        for raw in body.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("(Look with worker_diff") { break }
            if let (name, worked) = finished(line) {
                workers.append(Report.Worker(name: name, worked: worked))
                inSummary = false
                continue
            }
            guard var w = workers.last else {
                if line == "A worker finished:" || (line.hasSuffix(" worker reports:") && Int(line.prefix { $0.isNumber }) != nil) { continue }
                notes.append(raw)
                continue
            }
            if inSummary {
                if raw.hasPrefix(">") {
                    let s = raw.dropFirst().hasPrefix(" ") ? String(raw.dropFirst(2)) : String(raw.dropFirst())
                    w.summary += (w.summary.isEmpty ? "" : "\n") + s
                    workers[workers.count - 1] = w
                    continue
                }
                inSummary = false
            }
            if line.hasPrefix("Branch "), let colon = line.range(of: ": ") {
                w.branch = String(line[line.index(line.startIndex, offsetBy: 7)..<colon.lowerBound])
                for part in line[colon.upperBound...].components(separatedBy: "; ") {
                    let p = part.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
                    if p.hasSuffix(" commits") || p.hasSuffix(" commit") { w.commits = Int(p.prefix { $0.isNumber }) ?? 0 }
                    else if p.contains(" changed") { (w.files, w.added, w.removed) = ProjectReports.lineCounts(p) }
                    else if p.contains("still uncommitted") { w.uncommitted = Int(p.prefix { $0.isNumber }) ?? 0 }
                }
            } else if line.hasPrefix("Its commits merge cleanly") {
                w.mergeable = true
                w.into = between(line, "into your ", ".")
                w.merge = "merges cleanly" + (w.into.map { " into " + $0 } ?? "")
            } else if line.hasPrefix("Its commits would conflict") {
                w.into = between(line, "into your ", " in:")
                let files = line.range(of: " in: ").map { line[$0.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " .")) } ?? ""
                let n = files.split(separator: ",").count
                w.merge = "conflicts in " + (n > 2 ? "\(n) files" : files)
            } else if line.hasPrefix("Its commits don't conflict") {
                let files = between(line, "uncommitted changes in (", ")") ?? ""
                let n = files.split(separator: ",").count
                w.merge = "commit or stash " + (n > 2 ? "\(n) of your files" : files) + " first"
            } else if line.hasPrefix("It works in your folder") {
                w.shared = true
                if let stat = between(line, "where git shows: ", ".") ?? between(line, "where git shows: ", "") { (w.files, w.added, w.removed) = ProjectReports.lineCounts(stat) }
            } else if line.hasPrefix("Catching up: ") {
                w.catchUp = between(line, "(", "%)").map { $0 + "%" }
            } else if line.hasPrefix("Tokens: ") {
                w.tokens = between(line, "Tokens: ", " in all") ?? between(line, "Tokens: ", " written")
            } else if line == "Its last message:" || (line.hasPrefix("Its last ") && line.hasSuffix(" messages, oldest first:")) {
                inSummary = true
            }
            workers[workers.count - 1] = w
        }
        // One that finished more than once, reported so (as they were before ProjectReports.onePerWorker): once.
        for (i, w) in workers.enumerated().reversed() where workers[(i + 1)...].contains(where: { $0.name == w.name }) {
            guard let k = workers.lastIndex(where: { $0.name == w.name }) else { continue }
            workers[k].summary = [w.summary, workers[k].summary].filter { !$0.isEmpty }.joined(separator: "\n\n---\n\n")
            if workers[k].worked == ProjectReports.duration(0) { workers[k].worked = w.worked }
            workers.remove(at: i)
        }
        while notes.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { notes.removeLast() }
        return Report(notes: notes.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), workers: workers)
    }

    /// "fix-login finished its turn (6 min)." → its name and time.
    private static func finished(_ line: String) -> (String, String)? {
        guard let r = line.range(of: " finished its turn ("), line.hasSuffix(")."), !line[..<r.lowerBound].contains(" "), r.lowerBound > line.startIndex else { return nil }
        return (String(line[..<r.lowerBound]), String(line[r.upperBound..<line.index(line.endIndex, offsetBy: -2)]))
    }

    private static func between(_ s: String, _ a: String, _ b: String) -> String? {
        guard let ra = s.range(of: a) else { return nil }
        if b.isEmpty { return String(s[ra.upperBound...]) }
        guard let rb = s.range(of: b, range: ra.upperBound..<s.endIndex) else { return nil }
        return String(s[ra.upperBound..<rb.lowerBound])
    }

    /// The facts line under a worker's name: "3 files · 2 commits · merges cleanly into main · 38k tokens".
    static func factsLine(_ w: Report.Worker) -> String { factsLine(w, claims: []) }

    /// The same, with the files a worker sharing the Lead's folder keeps to: "4 files, all in Sources/Export/**".
    static func factsLine(_ w: Report.Worker, claims: [String]) -> String {
        var parts: [String] = []
        if w.files > 0 {
            let within = w.shared && !claims.isEmpty ? (w.files == 1 ? ", in " : ", all in ") + claims.joined(separator: ", ") : ""
            parts.append("\(w.files) file\(w.files == 1 ? "" : "s")" + within)
        }
        if w.branch != nil { parts.append(w.commits == 0 ? "no commits" : "\(w.commits) commit\(w.commits == 1 ? "" : "s")") }
        if w.uncommitted > 0 { parts.append("\(w.uncommitted) uncommitted") }
        if w.shared { parts.append("already in your checkout") }
        if let m = w.merge { parts.append(m) }
        if let t = w.tokens { parts.append("\(t) tokens") }
        if let c = w.catchUp { parts.append("\(c) catching up") }
        if !w.worked.isEmpty { parts.append(w.worked) }
        return parts.joined(separator: " · ")
    }

    /// The report card's note beside its title on the project's other workers still at work: "bump-deps still running",
    /// "2 still running"; nil with none.
    static func stillRunning(_ names: [String]) -> String? {
        names.isEmpty ? nil : names.count == 1 ? "\(names[0]) still running" : "\(names.count) still running"
    }

    // MARK: A worker's brief

    /// A worker's first prompt (ProjectTools.brief): its name and its task alone, without what every brief says.
    static func brief(_ prompt: String) -> (name: String, task: String)? {
        guard prompt.hasPrefix("You're \""), let end = prompt.range(of: "\", a worker in the Solanum project"),
              let start = prompt.range(of: "\nYour task:\n") else { return nil }
        let name = String(prompt[prompt.index(prompt.startIndex, offsetBy: 8)..<end.lowerBound])
        let rest = prompt[start.upperBound...]
        let stop = ["\n\nWhat the Lead already knows", "\n\nWhat the Lead found about your part", "\n\nWhat the user wrote about your part", "\n\nContext from another member", "\n\nCode the Lead points you to", "\n\nIf you need something the Lead knew",
                    "\n\nTo tell the Lead something", "\n\nWhen you're done"].compactMap { rest.range(of: $0)?.lowerBound }.min()
        let task = stop.map { rest[..<$0] } ?? rest
        return (name, task.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Permission prompts

    struct Permission: Equatable {
        /// What it wants to do: "run a command".
        let action: String
        /// The command, the file, the page.
        let code: [String]
        /// What it said about it, and its question.
        let context: String
    }

    /// The headers of Claude Code's permission prompts, and what each asks to do.
    static let actions = ["Bash command": "run a command", "Edit file": "edit a file", "Create file": "create a file", "Write file": "write a file",
                          "Read file": "read a file", "Fetch": "fetch a page", "Web Search": "search the web", "Tool use": "use a tool",
                          "Notebook edit": "edit a notebook"]

    /// A question that's one of Claude Code's permission prompts ("Bash command", "Edit file"…), read for its card.
    static func permission(_ text: [String]) -> Permission? {
        let lines = text.map { $0.trimmingCharacters(in: .whitespaces) }
        guard let header = lines.first else { return nil }
        guard let action = actions[header] else { return nil }
        let rest = lines.dropFirst()
        let question = rest.last { $0.hasSuffix("?") }
        let body = rest.filter { !$0.isEmpty && $0 != question }
        guard let first = body.first else { return nil }
        if header == "Bash command" {
            return Permission(action: action, code: [first], context: (Array(body.dropFirst()) + [question].compactMap { $0 }).joined(separator: " · "))
        }
        return Permission(action: action, code: Array(body.prefix(8)), context: question ?? "")
    }

    /// A permission prompt's option, in a few words: "Allow once", "Allow for this project", "Deny".
    static func shortLabel(_ label: String) -> String {
        let l = label.lowercased()
        if l == "yes" || l == "yes, proceed" || l == "yes, just this once" { return "Allow once" }
        // Codex's.
        if l.contains("don't ask again for commands that start with") { return "Always allow ones like it" }
        if l.contains("don't ask again for these files") { return "Allow these files" }
        if l.hasPrefix("no") { return "Deny" }
        if l.contains("don't ask again for this domain") { return "Allow this domain" }
        if l.contains("allow all edits") { return "Allow edits this session" }
        if l.contains("don't ask again") { return "Allow for this project" }
        return label
    }

    // MARK: The busy line

    /// Claude Code's busy line, tidied: "✻ Drafting… (20s · ↓ 1.2k tokens · esc to interrupt)" → "Drafting… 20s".
    static func busy(_ line: String) -> String {
        var s = Substring(line.trimmingCharacters(in: .whitespaces))
        while let c = s.first, !c.isLetter { s = s.dropFirst() }
        guard let open = s.firstIndex(of: "(") else { return s.trimmingCharacters(in: .whitespaces) }
        let head = s[..<open].trimmingCharacters(in: .whitespaces)
        let first = s[s.index(after: open)...].prefix { $0 != "·" && $0 != ")" && $0 != "•" }.trimmingCharacters(in: .whitespaces)
        let isTime = !first.isEmpty && first.first?.isNumber == true && first.allSatisfy { $0.isNumber || "dhms ".contains($0) }
        return isTime ? head + " " + first : head
    }
}
