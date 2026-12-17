import Foundation

// Collision warnings: while a project runs, Solanum compares the files its workers have changed in their worktrees (and
// the Lead's uncommitted files), every half a minute or so, and when two have changed the same file it tells the Lead
// once, with whether the changed lines overlap (git will stop on those at merge) or not. Found from `git diff -U0`,
// whose hunks say which lines of the file as it was each one changed. Foundation only: Windows reads it too.

enum ProjectCollisions {
    /// Lines of a file as it was (the commit a worker started from) that a change touched; an insertion after line n is
    /// n…n+1, a new file 0…0.
    struct Hunk: Equatable {
        let lo: Int
        let hi: Int
    }

    /// Two who changed the same file: workers' names, or `lead` for the Lead's uncommitted changes. `lines`: where their
    /// changes overlap or touch, if they do.
    struct Collision: Equatable {
        let a: String
        let b: String
        let file: String
        let lines: ClosedRange<Int>?

        /// Told once per pair and file, and again if they come to overlap.
        var key: String { "\(a)|\(b)|\(file)|\(lines == nil ? "apart" : "overlap")" }
    }

    /// What the Lead's uncommitted changes are called among the workers'.
    static let lead = "(the Lead)"

    /// Changes this close together conflict in git, too (they touch).
    static let slack = 1

    /// The files a `git diff -U0` changes and the lines of each, as it was, its hunks touch. Untracked files (`new`)
    /// count as new files.
    static func hunks(_ diff: String, new: [String] = []) -> [String: [Hunk]] {
        var out: [String: [Hunk]] = [:]
        var file: String?
        var from: String?
        // A file with Windows line endings has \r\n in its lines, one Character to Swift.
        for line in ProjectChecks.lines(diff) {
            if line.hasPrefix("diff --git ") {
                file = nil
                from = nil
                // "diff --git a/x b/x": the name after " b/", for files with no hunks (a mode change, a binary).
                if let r = line.range(of: " b/", options: .backwards) { file = String(line[r.upperBound...]) }
            } else if line.hasPrefix("--- ") {
                let p = String(line.dropFirst(4))
                from = p == "/dev/null" ? nil : p.hasPrefix("a/") ? String(p.dropFirst(2)) : p
            } else if line.hasPrefix("+++ ") {
                let p = String(line.dropFirst(4))
                file = p == "/dev/null" ? from : p.hasPrefix("b/") ? String(p.dropFirst(2)) : p
            } else if line.hasPrefix("@@ "), let f = file, let h = hunk(line) {
                out[f, default: []].append(h)
            } else if line.hasPrefix("Binary files "), let f = file {
                out[f, default: []].append(Hunk(lo: 0, hi: Int.max / 2))
            }
        }
        for f in new where out[f] == nil { out[f] = [Hunk(lo: 0, hi: 0)] }
        return out
    }

    /// "@@ -40,3 +40,5 @@ …": lines 40 to 42 of the file as it was.
    static func hunk(_ header: String) -> Hunk? {
        let parts = header.split(separator: " ")
        guard parts.count >= 3, parts[1].hasPrefix("-") else { return nil }
        let old = parts[1].dropFirst().split(separator: ",")
        guard let start = old.first.flatMap({ Int($0) }) else { return nil }
        let count = old.count > 1 ? Int(old[1]) ?? 1 : 1
        if count == 0 { return Hunk(lo: start, hi: start + 1) }
        return Hunk(lo: start, hi: start + count - 1)
    }

    /// Every pair that changed the same file, in the order given (names sorted within a pair).
    static func find(_ changes: [(who: String, files: [String: [Hunk]])]) -> [Collision] {
        var out: [Collision] = []
        for i in changes.indices {
            for j in changes.indices where j > i {
                let (x, y) = (changes[i], changes[j])
                for file in Set(x.files.keys).intersection(y.files.keys).sorted() {
                    var lo = Int.max, hi = Int.min
                    for a in x.files[file] ?? [] {
                        for b in y.files[file] ?? [] where a.lo <= b.hi + slack && b.lo <= a.hi + slack {
                            lo = min(lo, a.lo, b.lo)
                            hi = max(hi, a.hi, b.hi)
                        }
                    }
                    let names = [x.who, y.who].sorted { $0 == lead ? false : $1 == lead ? true : $0 < $1 }
                    out.append(Collision(a: names[0], b: names[1], file: file, lines: lo <= hi ? max(lo, 1)...max(hi, 1) : nil))
                }
            }
        }
        return out
    }

    static func lineText(_ r: ClosedRange<Int>) -> String {
        if r.upperBound >= Int.max / 4 { return "the whole file" }
        return r.lowerBound == r.upperBound ? "line \(r.lowerBound)" : "lines \(r.lowerBound)–\(r.upperBound)"
    }

    /// Whether a message from `message(_:)` is about `worker` (to take it back once that worker's merged or gone).
    static func isAbout(_ message: String, worker w: String) -> Bool {
        message.hasPrefix("[Solanum] \(w) changed ") || message.hasPrefix("[Solanum] \(w) and ") || message.contains(" and \(w) both changed ")
    }

    /// Who changed what, as its message starts.
    private static func who(_ c: Collision) -> String {
        c.b == lead ? "\(c.a) changed \(c.file)\(yours)" : "\(c.a) and \(c.b) both changed \(c.file)"
    }

    private static let yours = ", which you have uncommitted changes in"
    private static let apart = ", in different places, so git should merge both; worth a look when you merge."

    /// What the Lead's told.
    static func message(_ c: Collision) -> String {
        let who = who(c)
        guard let r = c.lines else { return "[Solanum] \(who)\(apart)" }
        let what = r.upperBound >= Int.max / 4 ? "(it's binary or new in both: one will have to win)" : "(\(lineText(r)) overlap)"
        let next = c.b == lead
            ? "Merging it will stop there: commit yours first, or tell \(c.a) to leave that part (tell_worker)."
            : "Merging the second will stop there: tell one to leave that part to the other (tell_worker), or plan to resolve it when you merge."
        return "[Solanum] \(who) \(what). \(next)"
    }

    /// Messages waiting for the Lead (without their "[Solanum]") with those of one pair that changed several files in
    /// different places said once, where the first was.
    static func joined(_ notes: [String]) -> [String] {
        var out: [String] = [], places: [String: Int] = [:], files: [String: [String]] = [:]
        for n in notes {
            guard n.hasSuffix(apart), let verb = n.range(of: " changed ") else { out.append(n); continue }
            var file = String(n[verb.upperBound...].dropLast(apart.count))
            let mine = file.hasSuffix(yours)
            if mine { file = String(file.dropLast(yours.count)) }
            let who = String(n[..<verb.upperBound]), key = who + (mine ? "+" : "-")
            files[key, default: []].append(file)
            guard let at = places[key] else {
                places[key] = out.count
                out.append(n)
                continue
            }
            let all = files[key] ?? []
            out[at] = "\(who)\(all.count) files\(mine ? " you have uncommitted changes in" : ""), in different places, so git should merge them; worth a look when you merge: "
                + all.dropLast().joined(separator: ", ") + " and " + (all.last ?? "") + "."
        }
        return out
    }

    /// Takes back what's waiting to be told of a pair and file that no longer collide (`kept`: those that do): one has
    /// committed, or undone it. It's told again if it comes back.
    static func dropSettled(_ pending: inout [String], kept: [Collision], told: inout Set<String>) {
        func isOf(_ m: String, _ c: Collision) -> Bool {
            let start = "[Solanum] " + who(c)
            return m.hasPrefix(start + ",") || m.hasPrefix(start + " (")
        }
        pending.removeAll { m in
            guard m.hasPrefix("[Solanum] "), m.hasSuffix(apart) || m.contains(" overlap). ") || m.contains("one will have to win). "),
                  !kept.contains(where: { isOf(m, $0) }) else { return false }
            told = told.filter { k in
                let p = k.components(separatedBy: "|")
                return p.count != 4 || !isOf(m, Collision(a: p[0], b: p[1], file: p[2], lines: nil))
            }
            return true
        }
    }
}
