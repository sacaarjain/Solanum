import Foundation

// A repository's worktrees, as Git Changes and the sidebar's Git side list them: each checkout of the repository
// (`git worktree list`), with its branch, how far it is ahead of and behind what the main worktree has checked out, how
// many files it has changed, how many lines its work comes to and when it was last committed to. Read in one script, so
// an ssh host is asked once. Then the repository's local branches (GitBranch). Foundation only: Windows reads it too.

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
    /// Lines its work adds and removes: from where it parted from the main worktree's commit to its files as they are
    /// now, uncommitted changes included (untracked files aren't counted). For the main worktree, its uncommitted lines.
    var added: Int?
    var removed: Int?
    /// Its last commit: "3 days ago", and when, in seconds since 1970.
    var lastCommit: String?
    var lastCommitTime: Int?

    /// A Solanum Projects worker's (in `<repository>/.claude/worktrees/<name>`, where Claude Code and Solanum make
    /// them): that name.
    var solanumWorker: String? {
        let p = path.replacingOccurrences(of: "\\", with: "/")
        guard let r = p.range(of: "/.claude/worktrees/") else { return nil }
        let rest = p[r.upperBound...].split(separator: "/")
        return rest.first.map(String.init)
    }

    /// Where it is, as the worktree table's Folder column says it: relative to the main checkout when inside it
    /// (".claude/worktrees/fix"), "…/Solanum.worktrees/fix" in the folder beside it, otherwise in full with the home
    /// folder as ~.
    func shownFolder(main: String, home: String?) -> String {
        func trim(_ s: String) -> String {
            var s = s.replacingOccurrences(of: "\\", with: "/")
            while s.count > 1, s.hasSuffix("/") { s.removeLast() }
            return s
        }
        let p = trim(path), m = trim(main)
        if p != m, p.hasPrefix(m + "/") { return String(p.dropFirst(m.count + 1)) }
        if p.hasPrefix(m + ".worktrees/") {
            let leaf = m.split(separator: "/").last.map(String.init) ?? m
            return "…/" + leaf + p.dropFirst(m.count)
        }
        return ProjectPaths.abbreviate(p, home: home)
    }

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

    /// What `git status` looks at in the Git views: the whole checkout, less the folder Solanum's (and Claude Code's)
    /// worktrees go in, `.claude/worktrees` (another checkout, not a change; Projects tells git to ignore it, but one
    /// made by hand isn't).
    static let statusPathspec = "-- ':/' ':(top,exclude).claude/worktrees'"

    /// In the order the Git views list them: the main checkout, then Solanum's workers', then the rest by their last
    /// commit (latest first), then forgotten ones, and those whose folder is gone last. Ties keep git's order.
    static func sortedForDisplay(_ list: [GitWorktree], now: Int) -> [GitWorktree] {
        func rank(_ w: GitWorktree) -> Int {
            if w.isMain { return 0 }
            if w.prunable { return 4 }
            if w.isStale(now: now) { return 3 }
            return w.solanumWorker != nil ? 1 : 2
        }
        return list.enumerated().sorted { a, b in
            let (ra, rb) = (rank(a.element), rank(b.element))
            if ra != rb { return ra < rb }
            let (ta, tb) = (a.element.lastCommitTime ?? 0, b.element.lastCommitTime ?? 0)
            if ra == 2, ta != tb { return ta > tb }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// The list (NUL-separated where git can, git 2.36+), a group separator, then for each worktree whose folder is
    /// there: its path, behind and ahead counts against the main worktree's commit, its changed files, its last commit
    /// and the lines changed since it parted from that commit (`git diff --shortstat`), as unit-separated fields ending
    /// in a record separator. With only one worktree the second part is empty.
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
      git -C "$p" status --porcelain \(statusPathspec) 2>/dev/null | wc -l | tr -d ' \\n'
      printf '\\037'
      git -C "$p" log -1 --format='%cr%x1f%ct' 2>/dev/null | tr -d '\\n'
      printf '\\037'
      [ -n "$base" ] && mb=$(git -C "$p" merge-base "$base" HEAD 2>/dev/null) && git -C "$p" diff --shortstat "$mb" 2>/dev/null | tr -d '\\n'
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
            if f.count > 5, let lines = parseShortstat(f[5]) { (list[i].added, list[i].removed) = lines }
        }
        return list
    }

    /// `git diff --shortstat`: " 3 files changed, 42 insertions(+), 7 deletions(-)" (either count left out when it's
    /// 0) as (42, 7); nothing at all means no changes, (0, 0). nil for anything else (the script couldn't diff).
    static func parseShortstat(_ s: String) -> (Int, Int)? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return (0, 0) }
        guard t.contains("changed") else { return nil }
        var added = 0, removed = 0
        for part in t.split(separator: ",") {
            let words = part.split(separator: " ")
            guard let n = words.first.flatMap({ Int($0) }), words.count > 1 else { continue }
            if words[1].hasPrefix("insertion") { added = n } else if words[1].hasPrefix("deletion") { removed = n }
        }
        return (added, removed)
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

    // MARK: Cleaning up

    /// What removing it throws away, as the Agents side's Clean up sheet says it beside each old worktree.
    enum Loss: Equatable {
        /// Its folder's already gone: only git's note of it goes.
        case folderGone
        /// Files with uncommitted changes (and commits the main checkout's branch hasn't got, if any): removing it
        /// needs force, and those changes are lost.
        case uncommitted(Int, notMerged: Int)
        /// Commits on its branch that the main checkout's branch hasn't got. The branch stays, but they're easy to forget.
        case notMerged(Int)
        /// git won't remove it while it's locked.
        case locked
        /// Its changes couldn't be read.
        case unknown
        case clean
    }

    var loss: Loss {
        if prunable { return .folderGone }
        if locked { return .locked }
        guard let changes else { return .unknown }
        if changes > 0 { return .uncommitted(changes, notMerged: ahead ?? 0) }
        if let ahead, ahead > 0 { return .notMerged(ahead) }
        return .clean
    }

    /// "folder gone", "3 uncommitted", "3 uncommitted · ↑2 not merged", "↑2 not merged", "locked", "clean".
    var lossText: String {
        switch loss {
        case .folderGone: return "folder gone"
        case .uncommitted(let n, let ahead): return "\(n) uncommitted" + (ahead > 0 ? " · ↑\(ahead) not merged" : "")
        case .notMerged(let n): return "↑\(n) not merged"
        case .locked: return "locked"
        case .unknown: return "couldn't look inside"
        case .clean: return "clean"
        }
    }

    /// What "Ask Claude" on the Clean up sheet asks: which of them can go, and what going would lose.
    static func question(_ list: [GitWorktree], main: String, home: String?) -> String {
        let lines = list.map { w -> String in
            let at = w.branch.map { "branch \($0)" } ?? "on no branch, at \(w.head.prefix(7))"
            return "- \(w.path) (\(at)): \(w.lossText)" + (w.lastCommit.map { "; last commit \($0)" } ?? "")
        }
        return "These git worktrees of \(ProjectPaths.abbreviate(main, home: home)) have no one in them (no worker, and no open tab):\n" + lines.joined(separator: "\n")
            + "\n\nLook at what each one is for, and whether anything in it isn't on another branch or pushed. Then tell me which are safe to remove and what I'd lose with the others. Don't remove anything yet."
    }

    /// Ticked when the sheet opens: those whose removal loses nothing (a gone folder, a clean checkout).
    var removedByDefault: Bool { loss == .folderGone || loss == .clean }

    /// How the sheet removes it: a gone folder is pruned (which forgets every worktree whose folder is gone); the rest
    /// are removed, forced only when they have uncommitted changes, which the sheet said would be lost.
    var cleanupScript: String {
        if prunable { return Self.pruneScript }
        if case .uncommitted = loss { return Self.removeScript(path: path, force: true) }
        return Self.removeScript(path: path, force: false)
    }

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

/// A local branch, as the sidebar's Git side lists them: whether it's checked out here, and how it stands against its
/// upstream.
struct GitLocalBranch: Equatable {
    var name: String
    /// The branch the repository's folder (where the script ran) has checked out.
    var isHead = false
    var upstream: String?
    /// Against its upstream; nil without one (or when the upstream is gone).
    var ahead: Int?
    var behind: Int?
    var lastCommitTime: Int?

    /// At most this many, the latest committed to first.
    static let limit = 40

    /// One line per branch, its fields unit-separated: "*" when checked out, its name, its upstream, how it tracks it
    /// ("[ahead 2, behind 1]", "[gone]" or nothing) and its last commit's time.
    static let script = "git for-each-ref --sort=-committerdate --count=\(limit) "
        + "--format='%(HEAD)%1f%(refname:short)%1f%(upstream:short)%1f%(upstream:track)%1f%(committerdate:unix)' refs/heads"

    static func parse(_ output: Data) -> [GitLocalBranch] {
        String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
            let f = line.components(separatedBy: "\u{1F}")
            guard f.count >= 5, !f[1].isEmpty else { return nil }
            var b = GitLocalBranch(name: f[1])
            b.isHead = f[0] == "*"
            b.upstream = f[2].isEmpty ? nil : f[2]
            let track = f[3]
            if b.upstream != nil, !track.contains("gone") {
                b.ahead = 0
                b.behind = 0
                for part in track.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).split(separator: ",") {
                    let w = part.split(separator: " ")
                    guard w.count == 2, let n = Int(w[1]) else { continue }
                    if w[0] == "ahead" { b.ahead = n } else if w[0] == "behind" { b.behind = n }
                }
            }
            b.lastCommitTime = Int(f[4].trimmingCharacters(in: .whitespaces))
            return b
        }
    }
}
