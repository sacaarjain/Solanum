import Foundation

// Settings › System › Release History, on both platforms: a branch's pushes, newest first, read from the repository
// Solanum was built from. Each is a commit on the branch's own line (a merge is one release, not each commit it brought
// in), with the version build.sh gives it (0.1.<commits>), its message, who and when. main shows all of its line;
// another branch only what main hasn't got.
//
// The page reads what the repository already has first, which takes no time, then fetches and reads again.

struct Release: Equatable {
    let hash: String
    let version: Int
    let author: String
    let date: Date
    let subject: String
    /// The message's first paragraph after the subject (attribution lines left out).
    let summary: String
}

struct ReleaseHistory: Equatable {
    static let main = "main"
    static let limit = 150

    var releases: [Release] = []
    /// The branches to choose from: main, then those on origin with commits main hasn't got.
    var branches = [ReleaseHistory.main]
    /// The repository's page on its site.
    var web: String?

    /// The branch's line, the commits it's made of with their parents (for the versions), the remote, and the branches.
    /// `fetch` brings origin's branches up to date first.
    static func script(branch: String, fetch: Bool, limit: Int = limit) -> String {
        """
        \(fetch ? "git fetch --quiet origin 2>/dev/null" : ":")
        main=origin/main; git rev-parse -q --verify origin/main >/dev/null || main=HEAD
        \(branch == main ? "ref=$main; range=$main" : "ref=refs/remotes/origin/\(shellQuote(branch)); range=\"$main..$ref\"")
        git log --first-parent -n \(limit) --format='%H%x1f%an%x1f%at%x1f%s%x1f%b%x1e' "$range"
        printf '\\035'
        git rev-list --parents "$ref"
        printf '\\035'
        git remote get-url origin 2>/dev/null
        printf '\\035'
        git for-each-ref --no-merged="$main" --format='%(refname)' refs/remotes/origin
        """
    }

    init() {}

    init(output: Data) {
        let parts = String(decoding: output, as: UTF8.self).components(separatedBy: "\u{1d}")
        let versions = parts.count > 1 ? Self.versions(parts[1]) : [:]
        for record in parts[0].components(separatedBy: "\u{1e}") {
            let f = record.trimmingCharacters(in: .newlines).components(separatedBy: "\u{1f}")
            guard f.count == 5 else { continue }
            releases.append(Release(hash: f[0], version: versions[f[0]] ?? 0, author: f[1],
                                    date: Date(timeIntervalSince1970: TimeInterval(f[2]) ?? 0), subject: f[3], summary: Self.summary(f[4])))
        }
        web = parts.count > 2 ? Self.webURL(parts[2].trimmingCharacters(in: .whitespacesAndNewlines)) : nil
        if parts.count > 3 {
            let prefix = "refs/remotes/origin/"
            branches += parts[3].split(whereSeparator: \.isNewline).filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
                .filter { $0 != "HEAD" && $0 != Self.main }
        }
    }

    /// Each commit on the line's version, which is how many commits it's made of (`git rev-list --count`), from one
    /// `git rev-list --parents`: up from the line's oldest, each adds those the ones before it didn't have. Asking git
    /// for each count took most of the page's time.
    static func versions(_ graph: String) -> [String: Int] {
        var parents: [Substring: [Substring]] = [:]
        var tip: Substring?
        for line in graph.split(whereSeparator: \.isNewline) {
            let f = line.split(separator: " ")
            guard let hash = f.first else { continue }
            if tip == nil { tip = hash }
            parents[hash] = Array(f.dropFirst())
        }
        var line: [Substring] = []
        while let hash = tip, let p = parents[hash] {
            line.append(hash)
            tip = p.first
        }
        var seen = Set<Substring>(), out: [String: Int] = [:]
        for hash in line.reversed() {
            var next = [hash]
            while let h = next.popLast() {
                guard let p = parents[h], seen.insert(h).inserted else { continue }
                next += p
            }
            out[String(hash)] = seen.count
        }
        return out
    }

    /// The line over the timeline: how many there are, the one running, and how many are newer.
    func status(branch: String, built: String?) -> String {
        guard !releases.isEmpty else {
            return branch == Self.main ? "Couldn't read main's history." : "Nothing on \(branch) that main hasn't got."
        }
        let n = releases.count
        var text = n >= Self.limit ? "Latest \(n) releases" : "\(n) release\(n == 1 ? "" : "s")"
        if let built, let i = releases.firstIndex(where: { $0.hash.hasPrefix(built) }) {
            text += " · running 0.1.\(releases[i].version) (\(releases[i].hash.prefix(7)))"
            if i > 0 { text += " · \(i) newer" }
        }
        return text
    }

    /// The body's first paragraph, joined onto one line; attribution trailers (Co-Authored-By:, Signed-off-by:) dropped.
    static func summary(_ body: String) -> String {
        let paragraphs = body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n").map { p in
            p.split(separator: "\n").filter { line in
                let l = line.lowercased()
                return !l.hasPrefix("co-authored-by:") && !l.hasPrefix("signed-off-by:") && !l.hasPrefix("claude-session:")
            }.joined(separator: " ")
        }
        return (paragraphs.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "").trimmingCharacters(in: .whitespaces)
    }

    /// A GitHub (or similar) page for the repository, from its remote: https://host/owner/repo.
    static func webURL(_ remote: String) -> String? {
        var r = remote.trimmingCharacters(in: .whitespaces)
        guard !r.isEmpty else { return nil }
        if r.hasSuffix(".git") { r.removeLast(4) }
        if r.hasPrefix("git@"), let colon = r.firstIndex(of: ":") {
            return "https://" + r[r.index(r.startIndex, offsetBy: 4)..<colon] + "/" + r[r.index(after: colon)...]
        }
        if r.hasPrefix("https://") || r.hasPrefix("http://") {
            // Credentials in the URL aren't for showing.
            if let at = r.firstIndex(of: "@"), let scheme = r.range(of: "://"), at > scheme.upperBound {
                return String(r[..<scheme.upperBound]) + r[r.index(after: at)...]
            }
            return r
        }
        return nil
    }

    // MARK: What's been read (on the main thread)

    /// The branch the page shows, and each one's history as last read: shown at once when it's picked or opened again.
    static var branch = main
    static var read: [String: ReleaseHistory] = [:]
    private static var fetched: Date?
    /// Origin was fetched within the last minute (another branch was just looked at), so what's here will do.
    static var isFresh: Bool { fetched.map { Date().timeIntervalSince($0) < 60 } ?? false }
    static func didFetch() { fetched = Date() }
}
