import Foundation

// The review of a project's workers (on the Mac, in the Lead's files-changed panel: ProjectReview.swift): each worker's
// whole change read as one diff, file by file; comments left on its lines, collected for each worker and sent to it as
// one message; and which workers are listed, in what order. Foundation only, so Windows can have it later.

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

    // MARK: Which workers, in what order

    /// The workers a Lead's files-changed panel lists, in its order: those ready for review first, then those still
    /// working, each in their tabs' order; a worker that hasn't changed anything isn't listed.
    static func listed<T>(_ workers: [T], ready: (T) -> Bool, changed: (T) -> Bool) -> [T] {
        let shown = workers.filter(changed)
        return shown.filter(ready) + shown.filter { !ready($0) }
    }

    // MARK: Comments on a diff's lines

    /// The line number a diff row shows for a comment: its new one, or a removed line's old one.
    static func number(_ l: DiffFile.Line) -> Int? { l.kind == .removed ? l.old : l.new ?? l.old }

    /// Whether a row can take a comment (not a hunk's header or a note).
    static func commentable(_ l: DiffFile.Line) -> Bool { l.kind != .hunk && l.kind != .note }

    /// A comment saying `text` on rows `rows` of `file`'s diff; nil when none of them can take one.
    static func comment(on rows: ClosedRange<Int>, of file: DiffFile, text: String) -> ReviewComment? {
        let picked = rows.filter { file.lines.indices.contains($0) }.map { file.lines[$0] }.filter(commentable)
        guard let first = picked.first, let last = picked.last, let n0 = number(first), let n1 = number(last) else { return nil }
        return ReviewComment(path: file.path, line: n0, endLine: picked.count > 1 ? n1 : nil, removed: first.kind == .removed,
                             quoted: picked.map(\.text), text: text)
    }

    /// The row a comment shows under: the last row it's on.
    static func row(of c: ReviewComment, in file: DiffFile) -> Int? {
        let end = c.endLine ?? c.line
        return file.lines.indices.last { r in
            let l = file.lines[r]
            guard commentable(l), number(l) == end else { return false }
            return c.endLine == nil ? (l.kind == .removed) == c.removed : true
        }
    }

    /// The rows a comment is on (to pick them again when it's changed).
    static func rows(of c: ReviewComment, in file: DiffFile) -> ClosedRange<Int>? {
        let rows = file.lines.indices.filter { r in
            let l = file.lines[r]
            guard commentable(l), let n = number(l) else { return false }
            return n >= c.line && n <= (c.endLine ?? c.line) && (c.endLine != nil || (l.kind == .removed) == c.removed)
        }
        guard let lo = rows.first, let hi = rows.last else { return nil }
        return lo...hi
    }

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

extension CoreSelfTest {
    /// The review: comments as a message, the worker diff, the workers listed, and comments on rows.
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

        // The list: ready workers first, then working ones, in tab order; one with nothing changed left out.
        let ws: [(String, Bool, Int)] = [("a", false, 3), ("b", true, 2), ("idle", true, 0), ("c", false, 1), ("d", true, 5)]
        let order = ReviewComments.listed(ws, ready: { $0.1 }, changed: { $0.2 > 0 }).map(\.0)
        check("review: ready workers listed first, then working ones, none with nothing changed", order == ["b", "d", "a", "c"], order.joined(separator: " "))

        // Comments on the diff's rows: one line, a run with Shift, a removed line, and where each shows again.
        let f0 = files[0]
        let one = ReviewComments.comment(on: 4...4, of: f0, text: "x")
        let run = ReviewComments.comment(on: 1...3, of: f0, text: "y")
        let gone = ReviewComments.comment(on: 2...2, of: f0, text: "z")
        check("review: a comment on a line, a run of lines, and a removed line", one?.line == 41 && one?.endLine == nil && one?.quoted.count == 1
              && run?.line == 39 && run?.endLine == 40 && run?.removed == false && gone?.line == 40 && gone?.removed == true
              && ReviewComments.comment(on: 0...0, of: f0, text: "hunk") == nil,
              String(describing: [one, run, gone]))
        check("review: a comment shows under its last line, and picks its lines again",
              one.flatMap { ReviewComments.row(of: $0, in: f0) } == 4 && run.flatMap { ReviewComments.row(of: $0, in: f0) } == 3
              && gone.flatMap { ReviewComments.row(of: $0, in: f0) } == 2 && run.flatMap { ReviewComments.rows(of: $0, in: f0) } == 1...3
              && gone.flatMap { ReviewComments.rows(of: $0, in: f0) } == 2...2,
              String(describing: [one, run, gone].map { $0.flatMap { ReviewComments.row(of: $0, in: f0) } }))
    }
}
