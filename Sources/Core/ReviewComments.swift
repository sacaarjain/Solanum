import Foundation

// Mission Control's review (MissionControl.swift on the Mac): a worker's whole change read as one diff, file by file;
// comments left on its lines, collected for each worker and sent to it as one message; the review queue's way through
// the ready workers' files; and what a worker card says of a worker (its question, its last tool calls, its tests).
// Foundation only, so Windows can have it later.

/// A comment left on a line (or a run of lines) of a worker's diff, waiting to be sent to it.
struct ReviewComment: Equatable {
    var path: String
    /// The line it's on: the file's new line number, or, on a removed line, its old one.
    var line: Int
    /// The last line of a run picked with Shift (nil: the one line).
    var endLine: Int?
    /// On a removed line, numbered as the file was.
    var removed = false
    /// The lines it's on, as the diff shows them.
    var quoted: [String]
    var text: String
}

enum ReviewComments {
    // MARK: Comments

    /// Where a comment is, as `file:line`: "Sources/a.swift:40", "Sources/a.swift:40-42", a removed line said to be one.
    static func location(_ c: ReviewComment) -> String {
        let lines = c.endLine.map { $0 != c.line ? "\(c.line)-\($0)" : "\(c.line)" } ?? "\(c.line)"
        return "\(c.path):\(lines)" + (c.removed ? " (a removed line)" : "")
    }

    /// The comments as one message to the worker, in file and line order: each one's place, the lines it's on quoted,
    /// then what the user said.
    static func message(_ comments: [ReviewComment]) -> String {
        let sorted = comments.enumerated().sorted { a, b in
            (a.element.path, a.element.line, a.offset) < (b.element.path, b.element.line, b.offset)
        }.map(\.element)
        let n = sorted.count
        var parts = ["Review comments on your diff (\(n) comment\(n == 1 ? "" : "s")). Change what each asks for, commit, and finish your turn when they're all done:"]
        for c in sorted {
            var block = location(c)
            for q in c.quoted.prefix(6) { block += "\n> " + q.trimmingCharacters(in: .whitespaces) }
            if c.quoted.count > 6 { block += "\n> …" }
            block += "\n" + c.text.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append(block)
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: The diff

    /// Prints a worker's whole change since `base` as one diff: what it committed and what it hasn't, and files it made
    /// but hasn't added (as new files, compared with nothing, so its index isn't touched).
    static func diffScript(base: String) -> String {
        "git diff --no-color --no-ext-diff \(quote(base)) | head -c 400000; "
            + "git ls-files --others --exclude-standard | head -n 200 | while IFS= read -r f; do git diff --no-color --no-index -- /dev/null \"$f\"; done | head -c 200000"
    }

    /// The diff of a worker that shares the Lead's folder: what's uncommitted there, in its own files if it claimed any.
    static func sharedDiffScript(claims: [String]) -> String {
        let paths = claims.map { quote(":(glob)" + $0) }.joined(separator: " ")
        return "git diff --no-color --no-ext-diff HEAD" + (paths.isEmpty ? "" : " -- " + paths) + " | head -c 400000"
    }

    /// `diffScript`'s output, file by file (files with nothing to show, a mode change alone, left out).
    static func files(_ diff: String) -> [DiffFile] {
        DiffFile.parse(diff).filter { !$0.lines.isEmpty }
    }

    /// Lines added and removed in all of `files`.
    static func counts(_ files: [DiffFile]) -> (added: Int, removed: Int) {
        (files.map(\.added).reduce(0, +), files.map(\.removed).reduce(0, +))
    }

    // MARK: The review queue

    /// Where Next (`by` 1) or Prev (-1) goes from file `file` of `name`'s diff: its next file, else the first file of the
    /// next worker in the queue (Prev: the last file of the one before). A worker no longer in the queue goes on from
    /// the start. nil: nowhere further.
    static func step(_ queue: [(name: String, files: Int)], from name: String, file: Int, by: Int) -> (name: String, file: Int)? {
        guard let i = queue.firstIndex(where: { $0.name == name }) else {
            let first = by > 0 ? queue.first { $0.files > 0 } : queue.last { $0.files > 0 }
            return first.map { ($0.name, by > 0 ? 0 : $0.files - 1) }
        }
        let f = file + by
        if f >= 0, f < queue[i].files { return (name, f) }
        var j = i + by
        while queue.indices.contains(j) {
            if queue[j].files > 0 { return (queue[j].name, by > 0 ? 0 : queue[j].files - 1) }
            j += by
        }
        return nil
    }

    /// "1 of 3 files".
    static func position(_ file: Int, of count: Int) -> String {
        count == 0 ? "no changes" : "\(file + 1) of \(count) file\(count == 1 ? "" : "s")"
    }

    // MARK: What a card says

    /// What a worker's words say of its tests, in a few words: "48 tests pass", "tests pass", "2 tests fail" (nil: they
    /// don't say). Read from its report today; the Projects engine's own checks (Projects.checkState) are to say it
    /// for sure once they run.
    static func testsNote(_ summary: String) -> String? {
        let s = summary.lowercased()
        func match(_ pattern: String) -> [String]? {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
            return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } ?? "" }
        }
        if let m = match(#"(\d+)\s+(?:tests?\s+|checks?\s+)?(?:fail(?:ed|ing|s|ures?)?)\b"#), let n = Int(m[1]), n > 0 {
            return "\(n) test\(n == 1 ? "" : "s") fail"
        }
        if let m = match(#"(\d+)\s*/\s*(\d+)\s+(?:tests?|checks?)?\s*(?:pass|passed|passing)"#), let a = Int(m[1]), let b = Int(m[2]) {
            return a == b ? "\(a) tests pass" : "\(b - a) of \(b) tests fail"
        }
        if let m = match(#"(\d+)\s+(?:(?:tests?|checks?)\s+)?(?:all\s+)?(?:pass|passed|passing|green)\b"#), let n = Int(m[1]) {
            return "\(n) test\(n == 1 ? "" : "s") pass"
        }
        if match(#"\b(?:tests?|checks?|selftest)\s+(?:all\s+)?(?:pass|passed|passing|green)\b|\ball[- ]pass\b|\ball (?:tests|checks) pass"#) != nil {
            return "tests pass"
        }
        return nil
    }

    /// A ready worker's line: "Ready to review · 3 files · tests pass".
    static func readyLine(files: Int?, tests: String?) -> String {
        var parts = ["Ready to review"]
        if let n = files { parts.append(n == 0 ? "no changes" : "\(n) file\(n == 1 ? "" : "s")") }
        if let t = tests { parts.append(t) }
        return parts.joined(separator: " · ")
    }

    /// A worker's question in a line for its card, its command or file apart to be shown as code: "Asks: allow ",
    /// "npm install", " in its worktree?". Any other question: its last line.
    static func askLine(_ text: [String]) -> (before: String, code: String?, after: String) {
        if let p = ChatCards.permission(text), let code = p.code.first {
            if p.action == "run a command" { return ("Asks: allow ", code, " in its worktree?") }
            return ("Asks: \(p.action) ", (code as NSString).lastPathComponent, "?")
        }
        let lines = text.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let q = lines.last { $0.hasSuffix("?") } ?? lines.last ?? "a question in its tab"
        return ("Asks: " + q, nil, "")
    }

    /// A question's option as a button on a card: "Yes", "Always", "No", or its own words, cut short.
    static func optionLabel(_ label: String) -> String {
        let l = label.lowercased()
        if l == "yes" { return "Yes" }
        if l.hasPrefix("yes") && (l.contains("don't ask again") || l.contains("allow all") || l.contains("always")) { return "Always" }
        if l == "no" || l.hasPrefix("no,") || l.hasPrefix("no ") { return "No" }
        let first = label.split(separator: ",").first.map(String.init) ?? label
        return first.count > 26 ? String(first.prefix(25)) + "…" : first
    }

    /// How long something's been going: "40s", "4m", "1h 5m".
    static func elapsed(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }

    // MARK: A working worker's last tool calls

    /// One of a session's tool calls, as Claude Code shows it: "Write(Export.swift)", with the lines it wrote.
    struct ToolLine: Equatable {
        var text: String
        var added = 0
        var removed = 0
    }

    /// A session's last `count` tool calls, oldest first, from its transcript's tail (its to-do list's updates left out).
    static func recentTools(_ data: Data, count: Int = 3) -> [ToolLine] {
        var out: [ToolLine] = []
        func lines(_ s: Any?) -> Int {
            guard let s = s as? String, !s.isEmpty else { return 0 }
            return s.split(separator: "\n", omittingEmptySubsequences: false).count - (s.hasSuffix("\n") ? 1 : 0)
        }
        for raw in data.split(separator: UInt8(ascii: "\n")) {
            guard raw.contains(UInt8(ascii: "t")),
                  let record = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any],
                  record["type"] as? String == "assistant", record["isSidechain"] as? Bool != true,
                  let message = record["message"] as? [String: Any], let parts = message["content"] as? [[String: Any]] else { continue }
            for part in parts where part["type"] as? String == "tool_use" {
                let name = part["name"] as? String ?? "Tool"
                guard name != "TodoWrite" else { continue }
                let input = part["input"] as? [String: Any] ?? [:]
                var t = ToolLine(text: toolText(name, input))
                switch name {
                case "Write": t.added = lines(input["content"])
                case "Edit":
                    t.added = lines(input["new_string"])
                    t.removed = lines(input["old_string"])
                case "MultiEdit":
                    for e in input["edits"] as? [[String: Any]] ?? [] {
                        t.added += lines(e["new_string"])
                        t.removed += lines(e["old_string"])
                    }
                default: break
                }
                out.append(t)
                if out.count > count * 4 { out.removeFirst(out.count - count) }
            }
        }
        return Array(out.suffix(count))
    }

    /// "Write(Export.swift)", "Bash(npm test)", "Grep(signIn)".
    static func toolText(_ name: String, _ input: [String: Any]) -> String {
        func cut(_ s: String, _ n: Int = 48) -> String {
            let line = s.split(separator: "\n").first.map(String.init) ?? s
            return line.count > n ? String(line.prefix(n - 1)) + "…" : line
        }
        let shown = name.hasPrefix("mcp__") ? name.components(separatedBy: "__").last ?? name : name
        if let p = input["file_path"] as? String ?? input["notebook_path"] as? String { return "\(shown)(\((p as NSString).lastPathComponent))" }
        if let c = input["command"] as? String { return "\(shown)(\(cut(c)))" }
        if let p = input["pattern"] as? String { return "\(shown)(\(cut(p, 32)))" }
        if let d = input["description"] as? String { return "\(shown)(\(cut(d)))" }
        if let u = input["url"] as? String ?? input["query"] as? String { return "\(shown)(\(cut(u)))" }
        return shown
    }

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

extension CoreSelfTest {
    /// Mission Control's review: comments as a message, the worker diff, the queue, and what its cards say.
    static func missionControl(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }

        let a = ReviewComment(path: "Sources/AuthStore.swift", line: 41, quoted: ["        guard !name.isEmpty else { throw AuthError.emptyUser }"],
                              text: "Say which field was empty in the error.\n")
        let b = ReviewComment(path: "Sources/AuthStore.swift", line: 40, endLine: 42, quoted: ["let name = user.trimmingCharacters(in: .whitespaces)", "guard x", "let session"],
                              text: "Use .whitespacesAndNewlines.")
        let c = ReviewComment(path: "README.md", line: 7, removed: true, quoted: ["Old line"], text: "Keep this one.")
        let msg = ReviewComments.message([a, b, c])
        check("review: comments as one message, by file and line, each quoted", msg == """
            Review comments on your diff (3 comments). Change what each asks for, commit, and finish your turn when they're all done:

            README.md:7 (a removed line)
            > Old line
            Keep this one.

            Sources/AuthStore.swift:40-42
            > let name = user.trimmingCharacters(in: .whitespaces)
            > guard x
            > let session
            Use .whitespacesAndNewlines.

            Sources/AuthStore.swift:41
            > guard !name.isEmpty else { throw AuthError.emptyUser }
            Say which field was empty in the error.
            """, msg)
        check("review: one comment's message says so", ReviewComments.message([a]).hasPrefix("Review comments on your diff (1 comment)."), ReviewComments.message([a]))
        check("review: a comment's place", ReviewComments.location(a) == "Sources/AuthStore.swift:41"
              && ReviewComments.location(ReviewComment(path: "x", line: 3, endLine: 3, quoted: [], text: "")) == "x:3", ReviewComments.location(b))

        // A worker's diff: a change to a tracked file, then a file it made but hasn't added (git diff --no-index).
        let diff = """
            diff --git a/Sources/AuthStore.swift b/Sources/AuthStore.swift
            index 1111111..2222222 100644
            --- a/Sources/AuthStore.swift
            +++ b/Sources/AuthStore.swift
            @@ -39,5 +39,7 @@ final class AuthStore {
                 func signIn(_ user: String, password: String) async throws -> Session {
            -        let session = try await api.login(user, password)
            +        let name = user.trimmingCharacters(in: .whitespaces)
            +        guard !name.isEmpty else { throw AuthError.emptyUser }
            +        let session = try await api.login(name, password)
                     store.save(session)
            diff --git a/Tests/AuthTests.swift b/Tests/AuthTests.swift
            new file mode 100644
            index 0000000..3333333
            --- /dev/null
            +++ b/Tests/AuthTests.swift
            @@ -0,0 +1,2 @@
            +import XCTest
            +final class AuthTests: XCTestCase {}
            diff --git a/script.sh b/script.sh
            old mode 100644
            new mode 100755

            """
        let files = ReviewComments.files(diff)
        let counts = ReviewComments.counts(files)
        check("review: a worker's diff, file by file (a mode change alone left out)", files.map(\.path) == ["Sources/AuthStore.swift", "Tests/AuthTests.swift"]
              && counts == (5, 1) && files[0].lines[2].kind == .removed && files[0].lines[2].old == 40 && files[0].lines[3].new == 40
              && files[0].lines[5].new == 42 && files[0].lines[6].new == 43 && files[1].oldPath == nil && files[1].lines.last?.new == 2,
              String(describing: files.map { ($0.path, $0.lines.map { "\($0.kind) \($0.old ?? -1) \($0.new ?? -1)" }) }))
        check("review: the diff script reads untracked files without adding them", ReviewComments.diffScript(base: "ab'c").contains("git diff --no-color --no-ext-diff 'ab'\\''c'")
              && ReviewComments.diffScript(base: "x").contains("--no-index -- /dev/null") && !ReviewComments.diffScript(base: "x").contains("git add"),
              ReviewComments.diffScript(base: "ab'c"))
        check("review: a shared folder's diff, in its claimed files", ReviewComments.sharedDiffScript(claims: ["src/*.ts"]).contains("HEAD -- ':(glob)src/*.ts'")
              && !ReviewComments.sharedDiffScript(claims: []).contains(" -- "), ReviewComments.sharedDiffScript(claims: ["src/*.ts"]))

        // The queue: fix-login's 3 files, then csv-export's 2 (a worker with none skipped).
        let q: [(name: String, files: Int)] = [("fix-login", 3), ("empty", 0), ("csv-export", 2)]
        func s(_ n: String, _ f: Int, _ by: Int) -> String { ReviewComments.step(q, from: n, file: f, by: by).map { "\($0.name):\($0.file)" } ?? "end" }
        check("review queue: Next and Prev through files, then on to the next ready worker",
              s("fix-login", 0, 1) == "fix-login:1" && s("fix-login", 2, 1) == "csv-export:0" && s("csv-export", 1, 1) == "end"
              && s("csv-export", 0, -1) == "fix-login:2" && s("fix-login", 0, -1) == "end" && s("gone", 0, 1) == "fix-login:0" && s("gone", 0, -1) == "csv-export:1",
              [s("fix-login", 2, 1), s("csv-export", 0, -1), s("gone", 0, -1)].joined(separator: " "))
        check("review: the file's place", ReviewComments.position(0, of: 3) == "1 of 3 files" && ReviewComments.position(0, of: 1) == "1 of 1 file"
              && ReviewComments.position(0, of: 0) == "no changes")

        // What the cards say.
        let notes = ["fix-login is done: it trims the name. 48 tests pass.", "All tests pass and the build is clean.", "Selftest all-pass (1,204 checks).",
                     "3 tests failed; I'm looking.", "12/14 tests passed", "0 failed, 20 passed", "I renamed the menu item.", "Build: OK, 9 checks pass"]
        let read = notes.map { ReviewComments.testsNote($0) ?? "-" }
        check("cards: what a report says of its tests", read == ["48 tests pass", "tests pass", "tests pass", "3 tests fail", "2 of 14 tests fail", "20 tests pass", "-", "9 tests pass"],
              read.joined(separator: " | "))
        check("cards: a ready worker's line", ReviewComments.readyLine(files: 3, tests: "tests pass") == "Ready to review · 3 files · tests pass"
              && ReviewComments.readyLine(files: 1, tests: nil) == "Ready to review · 1 file" && ReviewComments.readyLine(files: nil, tests: nil) == "Ready to review")
        let ask = ReviewComments.askLine(["Bash command", "", "npm install", "Install the dependencies", "", "Do you want to proceed?"])
        let edit = ReviewComments.askLine(["Edit file", "Sources/App/Export.swift", "Do you want to make this edit to Export.swift?"])
        let other = ReviewComments.askLine(["Which format should the export use?"])
        check("cards: a worker's question in a line", ask.before == "Asks: allow " && ask.code == "npm install" && ask.after == " in its worktree?"
              && edit.before == "Asks: edit a file " && edit.code == "Export.swift" && other.before == "Asks: Which format should the export use?" && other.code == nil,
              "\(ask) \(edit) \(other)")
        let labels = ["Yes", "Yes, and don't ask again for npm install commands in /tmp/x", "No, and tell Claude what to do differently (esc)",
                      "Yes, allow all edits during this session (shift+tab)", "CSV with a header row and quoted fields"].map(ReviewComments.optionLabel)
        check("cards: a question's options as buttons", labels == ["Yes", "Always", "No", "Always", "CSV with a header row and…"], labels.joined(separator: " | "))
        check("cards: how long", ReviewComments.elapsed(40) == "40s" && ReviewComments.elapsed(245) == "4m" && ReviewComments.elapsed(3900) == "1h 5m")

        // A working worker's last tool calls, from its transcript.
        let transcript = [
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/w/Sources/ExportMenu.swift"}}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TodoWrite","input":{"todos":[]}}]}}"#,
            #"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"tool_use","name":"Grep","input":{"pattern":"x"}}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"Writing it."},{"type":"tool_use","name":"Write","input":{"file_path":"/w/Sources/Export.swift","content":"a\nb\nc\n"}}]}}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/w/README.md","old_string":"x","new_string":"x\ny"}}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"swift build 2>&1 | tail -5","description":"Build"}}]}}"#,
        ].joined(separator: "\n")
        let tools = ReviewComments.recentTools(Data(transcript.utf8), count: 3)
        check("cards: a worker's last tool calls, as Claude Code shows them", tools == [
            ReviewComments.ToolLine(text: "Write(Export.swift)", added: 3), ReviewComments.ToolLine(text: "Edit(README.md)", added: 2, removed: 1),
            ReviewComments.ToolLine(text: "Bash(swift build 2>&1 | tail -5)")], String(describing: tools))
        check("cards: a long command cut short", ReviewComments.toolText("Bash", ["command": String(repeating: "x", count: 80)]).count == 54
              && ReviewComments.toolText("mcp__solanum__tell_lead", [:]) == "tell_lead", ReviewComments.toolText("mcp__solanum__tell_lead", [:]))
    }
}
