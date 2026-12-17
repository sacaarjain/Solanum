import Foundation

// A project's checkouts as the Files side goes between them: the Lead's folder, and each worker's worktree. Whose a path is,
// and where the same folder is in another's. Foundation only: Windows reads it too.

struct FilePlace: Equatable {
    /// "Lead", or the worker's name.
    var name: String
    var folder: String
    var branch: String?
    /// The worker's color (WorkerColors); nil for the Lead.
    var color: Int?
    /// How many files it's changed, when that's known.
    var changed: Int?

    var isLead: Bool { color == nil }

    /// "3 changed", for the list of them.
    var changes: String? { changed.flatMap { $0 > 0 ? "\($0) changed" : nil } }
}

enum FilePlaces {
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
