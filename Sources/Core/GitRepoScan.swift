import Foundation

// The repositories inside a folder that isn't one itself (~/Projects, say), a few folders down: for the file sidebar's
// badges on their folders, and for Git Changes, which lists them when it's opened on such a folder. One script reads them
// all, each with its branch, changed files, how it stands against its upstream and its last commit, so an ssh host is
// asked once. Foundation only: Windows reads it too.

struct GitRepoSummary: Equatable {
    /// Its top folder.
    var path: String
    /// Its branch, or the commit it's on.
    var branch = ""
    var detached = false
    /// Its `.git` is a file: a worktree of another repository, or a submodule.
    var linked = false
    /// For a worktree: the top folder of the repository it belongs to (nil for a submodule).
    var mainRepo: String?
    /// For a repository: how many of its worktrees were found too (folded into it, see `GitRepoScan.folded`).
    var worktrees = 0
    /// Files with uncommitted changes (untracked ones too).
    var changes: Int?
    /// Against its upstream; nil without one.
    var ahead: Int?
    var behind: Int?
    var lastCommit: String?
    var lastCommitTime: Int?
    /// Its last commit's subject line.
    var lastSubject: String?

    var name: String {
        path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
    }

    /// Where it is under `root`: "Archive/legacy-api".
    func relativePath(from root: String) -> String {
        let r = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(r) ? String(path.dropFirst(r.count)) : path
    }

    /// How it stands, in words, as its card on the folder's page says it: "3 changed", "2 worktrees", "↑2 to push",
    /// "↓3 to pull", or "clean". Each with what it is, for its color.
    enum Part: Equatable { case changed, worktrees, ahead, behind, clean, detached }
    var stateWords: [(text: String, part: Part)] {
        var out: [(String, Part)] = []
        if let c = changes, c > 0 { out.append(("\(c) changed", .changed)) }
        if worktrees > 0 { out.append(("\(worktrees) worktree\(worktrees == 1 ? "" : "s")", .worktrees)) }
        if let a = ahead, a > 0 { out.append(("↑\(a) to push", .ahead)) }
        if let b = behind, b > 0 { out.append(("↓\(b) to pull", .behind)) }
        if detached { out.append(("detached", .detached)) }
        if changes == 0 { out.append(("clean", .clean)) }
        return out
    }

    /// "Last commit 2 hours ago · Fix the login form", or nil before its first commit.
    var lastCommitLine: String? {
        guard let when = lastCommit else { return nil }
        return "Last commit \(when)" + (lastSubject.map { $0.isEmpty ? "" : " · " + $0 } ?? "")
    }
}

enum GitRepoScan {
    /// How many folders down it looks: ~/Projects/work/team/app is found from ~/Projects.
    static let depth = 3
    /// At most this many repositories are read.
    static let limit = 100
    /// Folders never looked in: installed packages and build output, which can hold thousands of folders (and checkouts
    /// of their own). Hidden folders are skipped too.
    static let skipped = ["node_modules", "build", ".build", "DerivedData", "Pods", "Carthage", "vendor", "target", "dist",
                          "__pycache__", "venv", "site-packages", "bower_components"]
    /// In a Mac's home folder, macOS asks the user before an app reads these, so they're looked in only when the scan
    /// starts inside them (the sidebar showing ~/Documents has been let in already).
    static let protectedInHome = ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music", "Library", "Applications", "Public"]

    /// Whether `root` is worth looking in: not the whole disk, nor the system's own top folders (/Volumes would reach
    /// every mounted drive, network ones too).
    static func shouldScan(_ root: String) -> Bool {
        var r = root.replacingOccurrences(of: "\\", with: "/")
        while r.count > 1, r.hasSuffix("/") { r.removeLast() }
        if r.isEmpty || ["/", "/System", "/Volumes", "/private", "/private/var", "/dev", "/usr", "/bin", "/sbin", "/etc", "/var", "/Library", "/cores"].contains(r) { return false }
        // A Windows drive's top (C:/).
        if r.count <= 3, r.dropFirst().hasPrefix(":") { return false }
        return true
    }

    /// Folders in a Windows profile that hold thousands of others and no work of the user's (AppData isn't hidden by its
    /// name, as a dot-folder is, so `find` would go all through it).
    static let windowsSkipped = ["AppData", "Application Data", "Local Settings", "$Recycle.Bin", "System Volume Information"]

    /// The script, run in `root`. `home` (this Mac's, for a local scan; nil over ssh) keeps out the folders macOS guards;
    /// `skip`, more folder names never looked in (Windows passes `windowsSkipped`). Each repository found is a record: its folder relative to `root`, "L" when its .git is a file, its branch ("@"
    /// and a commit when detached), changed files, behind and ahead of its upstream, and its last commit (when, and its
    /// subject), as
    /// unit-separated fields ending in a record separator. `root` itself, if it's a repository, isn't listed.
    static func script(root: String, home: String?, skip: [String] = []) -> String {
        var prune = ["\\( -name '.?*' ! -name .git \\)"] + (skipped + skip).map { "-name \(quote($0))" }
        if let home {
            let r = root.hasSuffix("/") ? String(root.dropLast()) : root
            for name in protectedInHome {
                let p = home + "/" + name
                if p.hasPrefix(r + "/") { prune.append("-path \(quote("." + p.dropFirst(r.count)))") }
            }
        }
        return """
        find . -maxdepth \(depth + 1) \\( \(prune.joined(separator: " -o ")) \\) -prune -o -name .git -print -prune 2>/dev/null \
        | head -n \(limit + 1) | while IFS= read -r g; do
          d=${g%/.git}
          [ "$d" = . ] && continue
          printf '%s\\037' "$d"
          [ -f "$g" ] && { printf L; git -C "$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null | tr -d '\\n'; }
          printf '\\037'
          { git -C "$d" symbolic-ref -q --short HEAD 2>/dev/null || { printf @; git -C "$d" rev-parse -q --short HEAD 2>/dev/null; }; } | tr -d '\\n'
          printf '\\037'
          git -C "$d" status --porcelain \(GitWorktree.statusPathspec) 2>/dev/null | wc -l | tr -d ' \\n'
          printf '\\037'
          git -C "$d" rev-list --left-right --count '@{u}...HEAD' 2>/dev/null | tr -d '\\n'
          printf '\\037'
          git -C "$d" log -1 --format='%cr%x1f%ct%x1f%s' 2>/dev/null | tr -d '\\n'
          printf '\\036'
        done
        """
    }

    /// The script's output, as repositories under `root`, in the order of their paths.
    static func parse(_ output: Data, root: String) -> [GitRepoSummary] {
        let r = root.hasSuffix("/") ? String(root.dropLast()) : root
        var out: [GitRepoSummary] = []
        for record in String(decoding: output, as: UTF8.self).components(separatedBy: "\u{1E}") {
            let f = record.components(separatedBy: "\u{1F}")
            guard f.count >= 4, f[0].hasPrefix("./") else { continue }
            var s = GitRepoSummary(path: r + "/" + f[0].dropFirst(2))
            s.linked = f[1].hasPrefix("L")
            // A worktree's common folder is its repository's .git; a submodule's is inside another's .git/modules.
            let common = String(f[1].dropFirst())
            if common.hasSuffix("/.git") { s.mainRepo = String(common.dropLast(5)) }
            if f[2].hasPrefix("@") {
                s.detached = true
                s.branch = String(f[2].dropFirst())
            } else {
                s.branch = f[2]
            }
            s.changes = Int(f[3])
            if f.count > 4 {
                let counts = f[4].split(whereSeparator: { $0 == "\t" || $0 == " " }).compactMap { Int($0) }
                if counts.count == 2 { (s.behind, s.ahead) = (counts[0], counts[1]) }
            }
            if f.count > 6, !f[5].isEmpty {
                s.lastCommit = f[5]
                s.lastCommitTime = Int(f[6].trimmingCharacters(in: .whitespacesAndNewlines))
                if f.count > 7 { s.lastSubject = f[7].trimmingCharacters(in: .newlines) }
            }
            out.append(s)
        }
        return out.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// Worktrees folded into their repository when it's among them too (counted on it), so a repository with three
    /// worktrees is one repository; those whose repository is elsewhere stay.
    static func folded(_ repos: [GitRepoSummary]) -> [GitRepoSummary] {
        let paths = Set(repos.filter { !$0.linked }.map(\.path))
        var counts: [String: Int] = [:]
        for r in repos where r.linked { if let m = r.mainRepo, paths.contains(m) { counts[m, default: 0] += 1 } }
        return repos.filter { r in !(r.linked && r.mainRepo.map(paths.contains) == true) }.map { r in
            var r = r
            r.worktrees = counts[r.path] ?? 0
            return r
        }
    }

    /// The folder's page, on top: "~/Projects isn't a repository", then what was found in it.
    static func title(shownRoot: String) -> String { "\(shownRoot) isn't a repository" }

    static func subtitle(found n: Int?) -> String {
        guard let n else { return "Looking for repositories inside it…" }
        let looked = "looked \(depth) levels down, skipping node_modules and build folders"
        if n == 0 { return "No repositories inside it · " + looked }
        let count = n > limit ? "The first \(limit) repositories" : "\(n) repositor\(n == 1 ? "y" : "ies")"
        return "\(count) inside it · " + looked
    }

    /// For a folder: the repositories somewhere inside it (not counting one it is itself).
    static func inside(_ folder: String, _ repos: [GitRepoSummary]) -> Int {
        let f = folder.hasSuffix("/") ? folder : folder + "/"
        return repos.filter { $0.path.hasPrefix(f) }.count
    }

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
