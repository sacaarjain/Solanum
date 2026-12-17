import Foundation

// A project's checkouts as the Files side goes between them: the Lead's folder, and each worker's worktree. Whose a path is,
// and where the same folder is in another's. Foundation only: Windows reads it too.

struct FilePlace: Equatable {
    /// "Lead", or the worker's name.
    var name: String
    var folder: String
    var branch: String?
    /// The worker's color (WorkerColors); nil for the Lead, and for a worktree no worker's in.
    var color: Int?
    /// How many files it's changed, when that's known.
    var changed: Int?

    /// A worktree of the repository's that no one in the project is in.
    var spare = false
    /// Workers that work in this one's folder: the same files.
    var shares: [Sharer] = []
    /// Tabs whose shells are in it (a spare one's: the servers it's kept for, say).
    var tabs: [String] = []

    struct Sharer: Equatable {
        var name: String
        var color: Int
    }

    /// Under its name: its branch, and who else works there.
    var about: String {
        [branch, shares.isEmpty ? nil : "also " + ClaudeTranscript.joined(shares.map(\.name))].compactMap { $0 }.joined(separator: " · ")
    }

    var isLead: Bool { color == nil && !spare }

    /// "3 changed", for the list of them.
    var changes: String? { changed.flatMap { $0 > 0 ? "\($0) changed" : nil } }
}

enum FilePlaces {
    /// A worker, for `all`: where its own worktree is (one Solanum made, or was given), else the folder its shell is in.
    struct Worker {
        var name: String
        var color: Int
        var worktree: (folder: String, branch: String)?
        var cwd: String?
        var changed: Int?
    }

    /// A project's places: the Lead's checkout, the workers' that are in another, then the repository's other worktrees.
    /// `trees`: `git worktree list` (nil: not read yet). `skip`: worktrees that aren't anyone's work (the updater's).
    static func all(lead folder: String, branch: String?, workers: [Worker], trees: [(folder: String, branch: String?)]?, skip: [String] = [],
                    tabs: [(title: String, cwd: String)] = []) -> [FilePlace] {
        let list = (trees ?? []).map { FilePlace(name: "", folder: $0.folder, branch: $0.branch) }
        let home = owner(of: folder, in: list)
        let lead = FilePlace(name: "Lead", folder: home.map { list[$0].folder } ?? folder, branch: home.flatMap { list[$0].branch } ?? branch)
        var out = [lead]
        func at(_ f: String) -> Int? { out.firstIndex { trimmed($0.folder) == trimmed(f) } }
        for w in workers {
            // Its own worktree; else the checkout its shell is in (one told to work in one that was there already, or that
            // went there itself); else the Lead's folder.
            let own = w.worktree.map { (folder: $0.folder, branch: Optional($0.branch)) } ?? w.cwd.flatMap { owner(of: $0, in: list) }.map { (folder: list[$0].folder, branch: list[$0].branch) }
            if let i = own.map({ at($0.folder) }) ?? 0 {
                out[i].shares.append(.init(name: w.name, color: w.color))
            } else if let own {
                out.append(FilePlace(name: w.name, folder: own.folder, branch: own.branch, color: w.color, changed: w.changed))
            }
        }
        for t in list where at(t.folder) == nil && !skip.contains(where: { trimmed($0) == trimmed(t.folder) }) {
            out.append(FilePlace(name: trimmed(t.folder).split(separator: "/").last.map(String.init) ?? t.folder, folder: t.folder, branch: t.branch, spare: true))
        }
        for t in tabs { if let i = owner(of: t.cwd, in: out), out[i].spare { out[i].tabs.append(t.title) } }
        return out.count > 1 ? out : []
    }

    /// `git worktree list --porcelain`, as folders and branches; those whose folder is gone, or with no files (bare), left out.
    static func trees(_ porcelain: String) -> [(folder: String, branch: String?)] {
        porcelain.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n").compactMap { block in
            let lines = block.split(separator: "\n").map(String.init)
            guard let first = lines.first(where: { $0.hasPrefix("worktree ") }), !lines.contains("bare"), !lines.contains(where: { $0.hasPrefix("prunable") }) else { return nil }
            let branch = lines.first { $0.hasPrefix("branch ") }.map { $0.dropFirst(7).replacingOccurrences(of: "refs/heads/", with: "") }
            return (String(first.dropFirst(9)), branch ?? lines.first { $0.hasPrefix("HEAD ") }.map { String($0.dropFirst(5).prefix(7)) })
        }
    }

    private static func trimmed(_ p: String) -> String {
        var p = p.replacingOccurrences(of: "\\", with: "/")
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Where `path` is inside `folder` ("" for the folder itself), nil when it isn't.
    static func inside(_ path: String, _ folder: String) -> String? {
        let p = trimmed(path), f = trimmed(folder)
        if p == f { return "" }
        let under = f == "/" ? f : f + "/"
        return p.hasPrefix(under) ? String(p.dropFirst(under.count)) : nil
    }

    /// Whose `path` is: the innermost folder it's in, as worktrees are usually kept inside the Lead's.
    static func owner(of path: String, in places: [FilePlace]) -> Int? {
        places.indices.filter { inside(path, places[$0].folder) != nil }.max { trimmed(places[$0].folder).count < trimmed(places[$1].folder).count }
    }

    /// The same folder in another place: where `path` would be there, or the nearest one above it that's there
    /// (`exists`), the place's own folder at most.
    static func counterpart(of path: String, in places: [FilePlace], to: Int, exists: (String) -> Bool) -> String {
        let there = trimmed(places[to].folder)
        guard let at = owner(of: path, in: places), var rest = inside(path, places[at].folder) else { return there }
        while !rest.isEmpty {
            let p = there + "/" + rest
            if exists(p) { return p }
            rest = rest.range(of: "/", options: .backwards).map { String(rest[..<$0.lowerBound]) } ?? ""
        }
        return there
    }

    /// The folders open in one place, as they'd be in another.
    static func moved(_ open: Set<String>, in places: [FilePlace], from: Int, to: Int) -> Set<String> {
        let there = trimmed(places[to].folder)
        return Set(open.compactMap { p in
            guard owner(of: p, in: places) == from, let rest = inside(p, places[from].folder), !rest.isEmpty else { return nil }
            return there + "/" + rest
        })
    }
}
