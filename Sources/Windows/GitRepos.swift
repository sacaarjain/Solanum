import Foundation

// Repositories inside a folder that isn't one (Projects, say), as on the Mac (GitRepos.swift there): found by Core's
// GitRepoScan, a few folders down, in one script, so an ssh host is asked once. The status bar follows the one inside
// as if the folder were it, or with more, lists them; Git Changes on such a folder lists them to pick from; the file
// sidebar puts a badge on each one's folder.

enum RepoScanner {
    /// What each place had inside, and when it was looked at. On the window's thread only.
    private static var known: [String: (at: Date, repos: [GitRepoSummary])] = [:]
    private static var waiting: [String: [([GitRepoSummary]) -> Void]] = [:]

    /// The repositories inside `place`'s folder (not counting one it is), worktrees folded into theirs, paths as this
    /// PC (or the host) writes them. Looked for again when what's known is older than `maxAge`. `post` runs work on the
    /// window's thread, where `done` is called.
    static func scan(_ place: GitPlace, maxAge: TimeInterval, post: @escaping (@escaping () -> Void) -> Void,
                     _ done: @escaping ([GitRepoSummary]) -> Void) {
        guard GitRepoScan.shouldScan(place.dir) else { return done([]) }
        let key = place.key
        if let k = known[key], Date().timeIntervalSince(k.at) < maxAge { return done(k.repos) }
        if waiting[key] != nil { waiting[key]!.append(done); return }
        waiting[key] = [done]
        let root = GitPlace.shPath(place.dir)
        let script = GitRepoScan.script(root: root, home: nil, skip: place.onHost ? [] : GitRepoScan.windowsSkipped)
        place.run(script, timeout: place.onHost ? 40 : 20) { _, out, _ in
            let found = GitRepoScan.folded(GitRepoScan.parse(out, root: root)).map { r -> GitRepoSummary in
                var r = r
                r.path = place.localPath(r.path)
                r.mainRepo = r.mainRepo.map(place.localPath)
                return r
            }
            post {
                known[key] = (Date(), found)
                if known.count > 200 { known = known.filter { Date().timeIntervalSince($0.value.at) < 300 } }
                let calls = waiting.removeValue(forKey: key) ?? []
                calls.forEach { $0(found) }
            }
        }
    }

    /// What was last found in a place, however old.
    static func cached(_ place: GitPlace) -> [GitRepoSummary]? { known[place.key]?.repos }

    /// Forgets a place's (a repository was added or removed there).
    static func forget(_ place: GitPlace) { known[place.key] = nil }
}
