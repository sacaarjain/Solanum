import Foundation

// Workers' own worktrees: each worker of a project in a git repository gets a checkout of its own, on a branch of its
// own (solanum/<name>), made from the Lead's commit, so workers can't step on each other's files or the Lead's. The
// worktree goes in the repository's .claude/worktrees/<name> (where Claude Code's own --worktree puts them, so the
// folder the user already trusted Claude Code in covers it, and git is told to ignore it there), and it's made ready to
// work in: what git doesn't carry (installed packages and build output, cloned, which on APFS takes no space; .env files,
// CLAUDE.local.md and Claude Code's local settings, with their permission rules, copied; and whatever .worktreeinclude
// names), and Claude Code's memory for the Lead's folder shared with it. Foundation only: Windows reads it too.

enum ProjectWorktrees {
    static func branch(_ name: String) -> String { "solanum/" + name }

    static func folder(repository root: String, name: String) -> String { trimmed(root) + "/.claude/worktrees/" + name }

    // MARK: The Lead's checkout

    /// Where the Lead is: its repository's top folder, the folder inside it ("app/" or ""), the commit it's on, and how
    /// many files have uncommitted changes.
    struct Checkout: Equatable {
        var top: String
        var prefix: String
        var head: String
        var changes: Int
    }

    static let checkoutScript = """
    top=$(git rev-parse --show-toplevel 2>/dev/null) || exit 1
    printf '%s\\037%s\\037%s\\037%s' "$top" "$(git rev-parse --show-prefix)" "$(git rev-parse -q --verify --short HEAD)" "$(git status --porcelain | wc -l | tr -d ' ')"
    """

    /// nil outside a repository.
    static func parseCheckout(_ out: String) -> Checkout? {
        let f = out.components(separatedBy: "\u{1F}")
        guard f.count == 4, !f[0].isEmpty else { return nil }
        return Checkout(top: f[0], prefix: f[1].trimmingCharacters(in: .newlines), head: f[2].trimmingCharacters(in: .whitespacesAndNewlines),
                        changes: Int(f[3].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0)
    }

    // MARK: Making one

    /// Run in the repository's top folder: makes the worktree for worker `name` from the current commit, on solanum/<name>
    /// in .claude/worktrees/<name> (with -2, -3… on both when a branch or folder of that name is left from before), and
    /// prints its branch and folder, unit-separated. git is told to ignore .claude/worktrees, in this clone only.
    static func addScript(top: String, name: String) -> String {
        let b = quote(branch(name)), p = quote(folder(repository: top, name: name))
        return """
        x=$(git rev-parse --git-path info/exclude) && mkdir -p "$(dirname "$x")" || exit 1
        git check-ignore -q .claude/worktrees/x 2>/dev/null || printf '\\n/.claude/worktrees/\\n' >> "$x"
        b=\(b); p=\(p); n=1
        while git show-ref -q --verify "refs/heads/$b" || [ -e "$p" ]; do n=$((n+1)); b=\(b)-$n; p=\(p)-$n; done
        mkdir -p "$(dirname "$p")" && git worktree add -q -b "$b" "$p" HEAD >&2 && printf '%s\\037%s' "$b" "$p"
        """
    }

    static func parseAdded(_ out: String) -> (branch: String, folder: String)? {
        let f = out.components(separatedBy: "\u{1F}")
        guard f.count == 2, !f[0].isEmpty, !f[1].isEmpty else { return nil }
        return (f[0], f[1].trimmingCharacters(in: .newlines))
    }

    // MARK: What git doesn't carry

    /// Folders of installed packages and build output: big, rebuilt slowly, never tracked. Cloned, not copied.
    static let dependencyFolders: Set<String> = ["node_modules", ".venv", "venv", "Pods", ".build", "build", "target", "DerivedData",
                                                 "vendor", "bower_components", ".gradle"]

    /// Ignored files a session needs: secrets and local settings.
    static func isCarriedFile(_ relative: String) -> Bool {
        let parts = relative.split(separator: "/")
        guard let name = parts.last else { return false }
        if name == ".env" || name.hasPrefix(".env.") || name == "CLAUDE.local.md" { return true }
        return name == "settings.local.json" && parts.count >= 2 && parts[parts.count - 2] == ".claude"
    }

    /// What to bring over from a checkout: dependency folders and carried files, as paths relative to `root`, looked for
    /// `depth` folders down (packages/web/node_modules in a monorepo). Doesn't look inside hidden folders (but .claude),
    /// dependency folders or linked ones. Those already in the new worktree (tracked) are skipped when copying.
    struct CarryOver: Equatable {
        var folders: [String] = []
        var files: [String] = []
    }

    static func carryOver(in root: String, depth: Int = 3) -> CarryOver {
        var out = CarryOver()
        let fm = FileManager.default
        let base = URL(fileURLWithPath: trimmed(root), isDirectory: true)
        var queue: [(String, Int)] = [("", 0)]
        var looked = 0
        while !queue.isEmpty, looked < 5000 {
            let (rel, level) = queue.removeFirst()
            looked += 1
            let dir = rel.isEmpty ? base : base.appendingPathComponent(rel, isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { continue }
            for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = url.lastPathComponent
                let path = rel.isEmpty ? name : rel + "/" + name
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true { continue }
                if values?.isDirectory == true {
                    if name == ".git" { continue }
                    if dependencyFolders.contains(name) { out.folders.append(path); continue }
                    if name.hasPrefix("."), name != ".claude" { continue }
                    if level < depth { queue.append((path, level + 1)) }
                } else if isCarriedFile(path) {
                    out.files.append(path)
                }
            }
        }
        // .claude/worktrees holds the workers' own checkouts.
        out.folders.removeAll { $0.hasPrefix(".claude/worktrees/") }
        out.files.removeAll { $0.hasPrefix(".claude/worktrees/") }
        return out
    }

    /// Run in the repository's top folder: the untracked paths its .worktreeinclude names (gitignore patterns), NUL
    /// separated; a folder matched whole ends in "/".
    static let includeScript = "[ -f .worktreeinclude ] && git ls-files -z --others --ignored --directory --exclude-from=.worktreeinclude | head -c 200000"

    static func parseIncluded(_ out: String) -> CarryOver {
        var c = CarryOver()
        for item in out.split(separator: "\0").map(String.init) where !item.isEmpty && !item.hasPrefix(".claude/worktrees/") {
            if item.hasSuffix("/") { c.folders.append(String(item.dropLast())) } else { c.files.append(item) }
        }
        return c
    }

    // MARK: Claude Code's memory

    /// Claude Code's folder for sessions started in `path`: ~/.claude/projects/<path, every character but letters and
    /// digits a dash>.
    static func claudeProjectFolder(for path: String, home: String) -> String {
        trimmed(home) + "/.claude/projects/" + String(trimmed(path).map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }

    /// Shares the memory Claude Code keeps for the Lead's folder with the worker's: the worker's memory folder becomes a
    /// link to the Lead's. Only when the Lead's exists and the worker's doesn't yet. Whether it did.
    @discardableResult
    static func shareMemory(lead: String, worker: String, home: String) -> Bool {
        let fm = FileManager.default
        let from = claudeProjectFolder(for: lead, home: home) + "/memory"
        let toFolder = claudeProjectFolder(for: worker, home: home)
        let to = toFolder + "/memory"
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: from, isDirectory: &isDir), isDir.boolValue,
              (try? fm.attributesOfItem(atPath: to)) == nil else { return false }
        do {
            try fm.createDirectory(atPath: toFolder, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: to, withDestinationPath: from)
            return true
        } catch {
            return false
        }
    }

    // MARK: How a worker's doing

    /// Run in a worker's worktree: its commits since `base`, its files with uncommitted changes, and the files its
    /// commits changed, unit-separated.
    static func progressScript(base: String) -> String {
        let b = quote(base)
        return "printf '%s\\037%s\\037%s' \"$(git rev-list --count \(b)..HEAD 2>/dev/null)\" \"$(git status --porcelain | wc -l | tr -d ' ')\" \"$(git diff --name-only \(b) HEAD 2>/dev/null | wc -l | tr -d ' ')\""
    }

    static func parseProgress(_ out: String) -> (commits: Int, uncommitted: Int, committedFiles: Int)? {
        let f = out.components(separatedBy: "\u{1F}").map { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard f.count == 3, let c = f[0], let u = f[1] else { return nil }
        return (c, u, f[2] ?? 0)
    }

    static func describeProgress(commits: Int, uncommitted: Int, committedFiles: Int) -> String {
        var parts: [String] = []
        parts.append(commits == 0 ? "no commits yet" : "\(commits) commit\(commits == 1 ? "" : "s") (\(committedFiles) file\(committedFiles == 1 ? "" : "s"))")
        if uncommitted > 0 { parts.append("\(uncommitted) file\(uncommitted == 1 ? "" : "s") with uncommitted changes") }
        return parts.joined(separator: ", ")
    }

    private static func trimmed(_ s: String) -> String {
        var r = s
        while r.count > 1, r.hasSuffix("/") { r.removeLast() }
        return r
    }

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
