import Foundation

// The review of a project's workers (ProjectReview.swift on the Mac): a worker's whole change read as one diff, file by
// file; comments left on its lines, collected for each worker and sent to it as one message; and the way through the
// ready workers' files. Foundation only, so Windows can have it later.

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

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

extension CoreSelfTest {
    /// The review: comments as a message, the worker diff, and the way through the ready workers.
    static func projectReview(_ results: Results) {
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
    }
}
