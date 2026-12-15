import Foundation

// A Lead's review of its workers' work, as both apps keep it: the diffs read for each worker (and the facts they were
// read at, to tell when to read them again), the comments waiting to go to each, and what just happened to each
// ("Merging…", "Sent 2 comments"). The apps find the workers, read the diffs and call merge_worker and tell_worker
// (the Mac's ProjectReview.swift, Windows' ProjectReviewWindows.swift); their files-changed panels draw it. The diff
// parsing, the comments' own model and the message they make are ReviewComments.swift's.

final class ReviewState {
    /// What a worker's work came to when its diff was read; read again once any of it changes. What it's doing now isn't
    /// in it: that changes with every tool call.
    struct Facts: Equatable {
        var added = 0
        var removed = 0
        var commits = 0
        var uncommitted = 0
        /// The files its lines changed are in.
        var files = 0
    }

    /// What a worker is shown as having changed.
    typealias Counts = (files: Int, added: Int, removed: Int)

    /// Comments waiting to be sent, by worker (kept while the panel's folded).
    var comments: [String: [ReviewComment]] = [:]
    /// Each worker's diff as last read, with its facts then.
    private(set) var diffs: [String: (facts: Facts, files: [DiffFile])] = [:]
    /// What just happened, by worker, shown under its name.
    private(set) var notes: [String: String] = [:]
    /// Diffs being read now.
    private(set) var reading: Set<String> = []
    /// Whether the panel's open on it (its diffs are read then, and read again as the workers change).
    var watching = false
    /// Something changed: the pill and panel redraw.
    var onChange: (() -> Void)?

    init() {}

    // MARK: What's counted

    /// A worker's diff, once read.
    func files(_ name: String) -> [DiffFile]? { diffs[name]?.files }

    func isReading(_ name: String) -> Bool { reading.contains(name) }

    func note(_ name: String) -> String? { notes[name] }

    /// What a worker has changed: its diff once read (and still current), else what its facts say (a change with no file
    /// count yet is at least one file).
    func counts(_ name: String, _ facts: Facts) -> Counts {
        if let d = diffs[name], d.facts == facts {
            let c = ReviewComments.counts(d.files)
            return (d.files.count, c.added, c.removed)
        }
        return (facts.added + facts.removed > 0 ? max(facts.files, 1) : facts.files, facts.added, facts.removed)
    }

    /// Whether a worker has changed anything (one that hasn't isn't listed).
    static func changed(_ c: Counts) -> Bool { c.files > 0 || c.added + c.removed > 0 }

    /// What the pill and the edge strip's bar count: the listed workers' files and lines, added up; nil with none.
    static func tally(_ listed: [Counts]) -> Counts? {
        guard !listed.isEmpty else { return nil }
        return (listed.map(\.files).reduce(0, +), listed.map(\.added).reduce(0, +), listed.map(\.removed).reduce(0, +))
    }

    // MARK: Following the workers

    /// The workers now: what's kept for one that's gone is let go.
    func keep(only names: Set<String>) {
        for k in comments.keys where !names.contains(k) { comments[k] = nil }
        for k in diffs.keys where !names.contains(k) { diffs[k] = nil }
        for k in notes.keys where !names.contains(k) { notes[k] = nil }
    }

    /// Whether a listed worker's diff should be read (again): while the panel's open, when it hasn't been or its work has
    /// changed since.
    func wantsRead(_ name: String, _ facts: Facts) -> Bool {
        watching && (diffs[name].map { $0.facts != facts } ?? true)
    }

    /// A read of `name`'s diff begins: false when one's already going.
    func beginReading(_ name: String) -> Bool { reading.insert(name).inserted }

    /// `name`'s diff, read at `facts`.
    func read(_ name: String, facts: Facts, files: [DiffFile]) {
        reading.remove(name)
        diffs[name] = (facts, files)
        onChange?()
    }

    // MARK: Approve & merge

    /// Merging `name` begins.
    func merging(_ name: String) {
        notes[name] = "Merging…"
        onChange?()
    }

    /// merge_worker said `text`: what to tell the Lead. Merged, what was waiting to be said about it has nowhere to go.
    func merged(_ name: String, text: String, failed: Bool) -> String {
        notes[name] = failed ? "Not merged: " + text : nil
        if !failed { comments[name] = nil }
        return "[Solanum] The user pressed Approve & merge on \(name)'s changes in the files-changed panel. " + (failed ? "It couldn't be merged: " : "") + text
    }

    // MARK: Sending the comments

    /// Sending the comments waiting for `name` begins: the message (for tell_worker), and how many it says ("2
    /// comments"); nil with none.
    func sending(_ name: String) -> (message: String, count: String)? {
        guard let list = comments[name], !list.isEmpty else { return nil }
        let n = "\(list.count) comment\(list.count == 1 ? "" : "s")"
        notes[name] = "Sending \(n)…"
        onChange?()
        return (ReviewComments.message(list), n)
    }

    /// tell_worker said `text`: what to tell the Lead once they're sent (nil when they weren't).
    func sent(_ name: String, count n: String, text: String, failed: Bool) -> String? {
        defer { onChange?() }
        if failed {
            notes[name] = "Not sent: " + text
            return nil
        }
        comments[name] = nil
        notes[name] = "Sent \(n)"
        return "[Solanum] The user sent \(name) \(n) on its changes from the files-changed panel; it's working on them."
    }

    // MARK: The comments

    /// Keeps a comment for `worker`: in place of comment `index` when it's one being changed, else after the others.
    func keep(_ c: ReviewComment, for worker: String, replacing index: Int?) {
        var list = comments[worker] ?? []
        if let i = index, list.indices.contains(i) { list[i] = c } else { list.append(c) }
        comments[worker] = list
    }

    /// Lets comment `index` of `worker`'s go. Whether there was one.
    @discardableResult
    func deleteComment(_ worker: String, _ index: Int) -> Bool {
        guard comments[worker]?.indices.contains(index) == true else { return false }
        comments[worker]?.remove(at: index)
        if comments[worker]?.isEmpty == true { comments[worker] = nil }
        return true
    }

    /// The comments waiting for `worker` on `file`, by the row each shows under, with its place in the worker's list;
    /// not `skipping` (the one being changed).
    func comments(_ worker: String, on file: DiffFile, skipping: Int? = nil) -> [Int: [(Int, ReviewComment)]] {
        var under: [Int: [(Int, ReviewComment)]] = [:]
        for (i, cm) in (comments[worker] ?? []).enumerated() where cm.path == file.path && i != skipping {
            if let row = ReviewComments.row(of: cm, in: file) { under[row, default: []].append((i, cm)) }
        }
        return under
    }

    /// For dev aids: the diffs read, the comments waiting and the notes.
    var devState: String {
        "read=\(diffs.mapValues { $0.files.map(\.path) }) comments=\(comments.mapValues(\.count)) notes=\(notes)"
    }
}

/// The lines a comment's being written on, in a review's diff `key` (ReviewComments.key), and which comment when one's
/// being changed.
struct ReviewDraft: Equatable {
    let key: String
    var rows: ClosedRange<Int>
    var editing: Int?
}

extension ReviewComments {
    /// A worker's file among those a Lead's review lists (a worker's name has no colon).
    static func key(_ worker: String, _ path: String) -> String { worker + ":" + path }

    /// The worker and path a review's key names.
    static func split(_ key: String) -> (worker: String, path: String)? {
        guard let i = key.firstIndex(of: ":") else { return nil }
        return (String(key[..<i]), String(key[key.index(after: i)...]))
    }

    /// The draft a click on row `row` of `file` (`key`) makes: a comment on that line, or with `extend` (Shift) on the
    /// lines from the one being started in the same file to it. Nil when the row can't take a comment.
    static func click(_ key: String, row: Int, of file: DiffFile, extend: Bool, current: ReviewDraft?) -> ReviewDraft? {
        guard file.lines.indices.contains(row), commentable(file.lines[row]) else { return nil }
        if extend, let c = current, c.key == key {
            return ReviewDraft(key: key, rows: min(c.rows.lowerBound, row)...max(c.rows.upperBound, row), editing: c.editing)
        }
        return ReviewDraft(key: key, rows: row...row)
    }

    /// What the box for a comment says before anything's typed.
    static func placeholder(_ rows: ClosedRange<Int>) -> String {
        rows.count == 1 ? "Comment on this line" : "Comment on these \(rows.count) lines"
    }

    /// Where a waiting comment is, over its words: "Line 41", "Lines 40–42".
    static func lines(_ c: ReviewComment) -> String {
        c.endLine.map { $0 != c.line ? "Lines \(c.line)–\($0)" : "Line \(c.line)" } ?? "Line \(c.line)"
    }
}

extension CoreSelfTest {
    /// A Lead's review as both apps keep it: counts, reading again, merging and sending, and the comments' list.
    static func reviewState(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        let diff = """
            diff --git a/a.txt b/a.txt
            --- a/a.txt
            +++ b/a.txt
            @@ -1,3 +1,4 @@
             one
            -two
            +2
            +2.5
             three

            """
        let files = ReviewComments.files(diff)
        let r = ReviewState()
        var changes = 0
        r.onChange = { changes += 1 }
        let live = ReviewState.Facts(added: 2, removed: 1, commits: 1, uncommitted: 0, files: 0)
        check("review state: unread, a change counts as a file", r.counts("w", live) == (1, 2, 1) && r.counts("w", .init()) == (0, 0, 0)
              && !ReviewState.changed(r.counts("w", .init())) && ReviewState.changed(r.counts("w", live)))
        check("review state: read only while watching, and not twice at once", !r.wantsRead("w", live))
        r.watching = true
        check("review state: wants a diff not read yet", r.wantsRead("w", live) && r.beginReading("w") && !r.beginReading("w") && r.isReading("w"))
        r.read("w", facts: live, files: files)
        check("review state: a read diff counts, until the work changes", r.counts("w", live) == (1, 2, 1) && !r.wantsRead("w", live) && !r.isReading("w")
              && r.wantsRead("w", ReviewState.Facts(added: 3, removed: 1, commits: 2)) && changes == 1)
        check("review state: the tally adds up the listed", ReviewState.tally([(1, 2, 1), (3, 10, 0)]).map { [$0.files, $0.added, $0.removed] } == [4, 12, 1]
              && ReviewState.tally([]) == nil)

        // Comments: one kept, a second, the first changed, one in another file; by the row each shows under.
        let f = files[0]
        let a = ReviewComments.comment(on: 1...1, of: f, text: "a")!, b = ReviewComments.comment(on: 3...4, of: f, text: "b")!
        r.keep(a, for: "w", replacing: nil)
        r.keep(b, for: "w", replacing: nil)
        r.keep(ReviewComments.comment(on: 1...1, of: f, text: "a2")!, for: "w", replacing: 0)
        let under = r.comments("w", on: f)
        check("review state: comments kept, changed in place, by their rows", r.comments["w"]?.map(\.text) == ["a2", "b"]
              && under[1]?.map(\.0) == [0] && under[4]?.map(\.0) == [1] && r.comments("w", on: f, skipping: 1)[4] == nil,
              String(describing: r.comments["w"]))

        // Sending them: the message, then the note and the word for the Lead; a failure keeps them.
        let s = r.sending("w")
        check("review state: sending says how many, in one message", s?.count == "2 comments" && s?.message.hasPrefix("Review comments on your diff (2 comments)") == true
              && r.note("w") == "Sending 2 comments…")
        check("review state: not sent keeps them", r.sent("w", count: "2 comments", text: "no tab", failed: true) == nil && r.note("w") == "Not sent: no tab"
              && r.comments["w"]?.count == 2)
        let told = r.sent("w", count: "2 comments", text: "Sent.", failed: false)
        check("review state: sent lets them go, and tells the Lead", told == "[Solanum] The user sent w 2 comments on its changes from the files-changed panel; it's working on them."
              && r.note("w") == "Sent 2 comments" && r.comments["w"] == nil && r.sending("w") == nil)

        // Merging: a refusal says why and keeps the comments; merged lets them go.
        r.keep(a, for: "w", replacing: nil)
        r.merging("w")
        check("review state: merging", r.note("w") == "Merging…")
        let refused = r.merged("w", text: "w is still working.", failed: true)
        check("review state: not merged says why", r.note("w") == "Not merged: w is still working." && r.comments["w"]?.count == 1
              && refused.hasSuffix("It couldn't be merged: w is still working."))
        _ = r.merged("w", text: "Merged.", failed: false)
        check("review state: merged lets its comments go", r.note("w") == nil && r.comments["w"] == nil)

        // Deleting, and a worker gone.
        r.keep(a, for: "w", replacing: nil)
        r.keep(b, for: "x", replacing: nil)
        check("review state: deleting the last comment lets the list go", r.deleteComment("w", 0) && r.comments["w"] == nil && !r.deleteComment("w", 0))
        r.keep(only: ["w"])
        check("review state: a worker gone takes its comments and diff", r.comments["x"] == nil && r.files("w") != nil)
        r.keep(only: [])
        check("review state: and all of them", r.files("w") == nil)

        // Drafts: a click, Shift-click to a run (either way), Shift-click in another file starts again, a hunk's header takes none.
        let key = ReviewComments.key("w", f.path)
        let one = ReviewComments.click(key, row: 3, of: f, extend: false, current: nil)
        let run = ReviewComments.click(key, row: 1, of: f, extend: true, current: one)
        let other = ReviewComments.click(ReviewComments.key("x", f.path), row: 2, of: f, extend: true, current: run)
        check("review state: drafts from clicks and Shift-clicks", one?.rows == 3...3 && run?.rows == 1...3 && other?.rows == 2...2
              && ReviewComments.click(key, row: 0, of: f, extend: false, current: nil) == nil
              && ReviewComments.split(key).map { [$0.worker, $0.path] } == ["w", "a.txt"]
              && ReviewComments.placeholder(1...3) == "Comment on these 3 lines" && ReviewComments.lines(b) == "Lines 2–3",
              String(describing: [one, run, other]))
    }
}
