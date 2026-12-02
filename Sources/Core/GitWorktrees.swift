import Foundation

// A repository's worktrees, as Git Changes lists them: each checkout of the repository (`git worktree list`), with its
// branch, how far it is ahead of and behind what the main worktree has checked out, how many files it has changed and
// when it was last committed to. Read in one script, so an ssh host is asked once. Foundation only: Windows reads it too.

struct GitWorktree: Equatable {
    var path: String
    var head = ""
    /// Its branch's short name; nil when it isn't on one (detached).
    var branch: String?
    /// The repository's own checkout: listed first by git, and the one others are compared with.
    var isMain = false
    var bare = false
    var locked = false
    /// Its folder is gone: git can forget it (`git worktree prune`).
    var prunable = false

    /// Commits on it that the main worktree hasn't got, and the other way round. nil for the main worktree itself.
    var ahead: Int?
    var behind: Int?
    /// Files with uncommitted changes (untracked ones too).
    var changes: Int?
    /// Its last commit: "3 days ago", and when, in seconds since 1970.
    var lastCommit: String?
    var lastCommitTime: Int?

    /// Its folder's name, which is how worktrees are usually told apart.
    var name: String {
        let p = path.hasSuffix("/") ? String(path.dropLast()) : path
        return p.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? p
    }

    /// The branch, or the commit it's on.
    var shownBranch: String { branch ?? (head.isEmpty ? "no commit" : String(head.prefix(7))) }

    /// Nothing committed to it for a week and nothing changed in it: probably forgotten.
    func isStale(now: Int) -> Bool {
        guard !isMain, changes == 0, let t = lastCommitTime else { return false }
        return now - t > 7 * 24 * 3600
    }

    /// The list (NUL-separated where git can, git 2.36+), a group separator, then for each worktree whose folder is
    /// there: its path, behind and ahead counts against the main worktree's commit, its changed files and its last
    /// commit, as unit-separated fields ending in a record separator. With only one worktree the second part is empty.
    static let script = """
    git worktree list --porcelain -z 2>/dev/null || git worktree list --porcelain || exit 1
    printf '\\035'
    paths=$(git worktree list --porcelain | sed -n 's/^worktree //p')
    [ "$(printf '%s\\n' "$paths" | wc -l)" -gt 1 ] || exit 0
    base=$(git -C "$(printf '%s\\n' "$paths" | head -n 1)" rev-parse -q --verify HEAD 2>/dev/null)
    printf '%s\\n' "$paths" | while IFS= read -r p; do
      [ -d "$p" ] || continue
      printf '%s\\037' "$p"
      [ -n "$base" ] && git -C "$p" rev-list --left-right --count "$base...HEAD" 2>/dev/null | tr -d '\\n'
      printf '\\037'
      git -C "$p" status --porcelain 2>/dev/null | wc -l | tr -d ' \\n'
      printf '\\037'
      git -C "$p" log -1 --format='%cr%x1f%ct' 2>/dev/null | tr -d '\\n'
      printf '\\036'
    done
    """

    /// The script's output: the worktrees in git's order, the main one first.
    static func parse(_ output: Data) -> [GitWorktree] {
        let s = String(decoding: output, as: UTF8.self)
        let halves = s.components(separatedBy: "\u{1D}")
        var list = parseList(halves[0])
        guard halves.count > 1 else { return list }
        for record in halves[1].components(separatedBy: "\u{1E}") where !record.isEmpty {
            let f = record.components(separatedBy: "\u{1F}")
            guard let i = list.firstIndex(where: { $0.path == f[0] }) else { continue }
            if f.count > 1, !list[i].isMain {
                let counts = f[1].split(whereSeparator: { $0 == "\t" || $0 == " " }).compactMap { Int($0) }
                if counts.count == 2 { (list[i].behind, list[i].ahead) = (counts[0], counts[1]) }
            }
            if f.count > 2 { list[i].changes = Int(f[2]) }
            if f.count > 4, !f[3].isEmpty {
                list[i].lastCommit = f[3]
                list[i].lastCommitTime = Int(f[4].trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        return list
    }

    /// `git worktree list --porcelain`: a block of lines for each worktree ("worktree <path>", "HEAD <sha>",
    /// "branch refs/heads/<name>", "detached", "bare", "locked [why]", "prunable [why]"), blocks ending in an empty line.
    /// With -z the lines end in NULs instead.
    static func parseList(_ s: String) -> [GitWorktree] {
        let lines = s.contains("\0")
            ? s.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            : s.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var out: [GitWorktree] = []
        var cur: GitWorktree?
        func finish() {
            if var w = cur {
                w.isMain = out.isEmpty
                out.append(w)
            }
            cur = nil
        }
        for line in lines {
            if line.isEmpty { finish(); continue }
            if line.hasPrefix("worktree ") {
                finish()
                cur = GitWorktree(path: String(line.dropFirst(9)))
            } else if line.hasPrefix("HEAD ") {
                cur?.head = String(line.dropFirst(5))
            } else if line.hasPrefix("branch ") {
                let ref = line.dropFirst(7)
                cur?.branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst(11)) : String(ref)
            } else if line == "bare" {
                cur?.bare = true
            } else if line == "locked" || line.hasPrefix("locked ") {
                cur?.locked = true
            } else if line == "prunable" || line.hasPrefix("prunable ") {
                cur?.prunable = true
            }
        }
        finish()
        return out
    }

    /// Where a new worktree for `branch` goes: beside the repository, in a folder named after it
    /// (~/Projects/Solanum → ~/Projects/Solanum.worktrees/<branch, with / as ->).
    static func suggestedPath(repository root: String, branch: String) -> String {
        var r = root
        while r.count > 1, r.hasSuffix("/") { r.removeLast() }
        let leaf = branch.replacingOccurrences(of: "/", with: "-")
        return r + ".worktrees/" + leaf
    }

    /// Adds a worktree at `path`: on `branch`, made from the current commit when it doesn't exist yet.
    static func addScript(path: String, branch: String) -> String {
        let p = quote(path), b = quote(branch)
        return """
        mkdir -p "$(dirname \(p))" || exit 1
        if git show-ref -q --verify refs/heads/\(b); then git worktree add \(p) \(b); else git worktree add -b \(b) \(p); fi
        """
    }

    /// Removes it (its folder and git's record of it). The branch stays. `force` also throws away uncommitted changes.
    static func removeScript(path: String, force: Bool) -> String {
        "git worktree remove \(force ? "--force " : "")\(quote(path))"
    }

    /// git refuses to remove a worktree with changes in it unless forced.
    static func needsForce(_ error: String) -> Bool {
        error.contains("contains modified or untracked files") || error.contains("use --force") || error.contains("is dirty")
    }

    static let pruneScript = "git worktree prune"

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
