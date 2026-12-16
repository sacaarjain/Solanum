import Foundation

/// A worker started in a folder that's there already (start_workers' `folder`): another checkout of the Lead's repository,
/// on a branch of its own. It works there, its branch is merged as any worker's is, and its folder and branch stay when it
/// goes: the project didn't make them. Its edits to the Lead's checkout and to other workers' folders are refused, by the
/// hook ProjectClaims has.
enum ProjectFolders {
    struct Place: Equatable {
        /// The checkout's top folder, and the branch it's on ("HEAD" on none).
        let top: String
        let branch: String
        /// The repository it's a checkout of, shared by all its worktrees.
        let common: String
        /// Where its branch left the Lead's commit.
        let base: String
        /// Files with uncommitted changes there.
        let changes: Int
    }

    /// Run in the folder: where it is (`parse`), against the Lead's commit `lead`.
    static func script(lead: String) -> String {
        """
        top=$(git rev-parse --show-toplevel 2>/dev/null) || exit 1
        common=$(cd "$(git rev-parse --git-common-dir)" && pwd -P)
        printf '%s\\037%s\\037%s\\037%s\\037%s' "$top" "$(git rev-parse --abbrev-ref HEAD)" "$common" "$(git merge-base HEAD '\(lead)' 2>/dev/null)" "$(git status --porcelain | wc -l | tr -d ' ')"
        """
    }

    static func parse(_ out: String) -> Place? {
        let f = out.components(separatedBy: "\u{1F}").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard f.count == 5, !f[0].isEmpty else { return nil }
        return Place(top: f[0], branch: f[1], common: f[2], base: f[3], changes: Int(f[4]) ?? 0)
    }

    /// Why `name` can't work in `folder`, or nil. `lead`: the Lead's checkout. `taken`: other workers' folders, by name.
    static func problem(_ name: String, folder: String, place: Place?, lead: Place?, taken: [(name: String, folder: String)]) -> String? {
        guard let place else { return "\(name)'s folder, \(folder), isn't in a git repository." }
        guard let lead, place.common == lead.common else {
            return "\(name)'s folder, \(folder), is a checkout of another repository than yours, so its work couldn't be merged into it. The user can start Claude Code there, and it can join you (join_project)."
        }
        if place.top == lead.top { return "\(name)'s folder, \(folder), is in your own checkout: leave folder out, and give it its files with worktree: false." }
        if place.branch == "HEAD" || place.branch.isEmpty { return "\(name)'s folder, \(folder), isn't on a branch: check one out there first." }
        if place.base.isEmpty { return "\(name)'s branch, \(place.branch), shares no history with yours." }
        if let t = taken.first(where: { $0.folder == place.top }) { return "\(t.name) already works in \(place.top)." }
        return nil
    }

    /// Whether a worker in a folder of its own may change `path` (all of them absolute, links resolved): not what's in the
    /// Lead's checkout or another worker's folder. A folder inside another is its own, so the innermost one counts.
    static func decide(path: String, own: String, lead: String, others: [(name: String, folder: String)]) -> ProjectClaims.Decision {
        func holds(_ root: String) -> Bool { !root.isEmpty && (path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")) }
        let theirs = [(whose: "the Lead's checkout", folder: lead)] + others.map { (whose: "the worker \"\($0.name)\"'s folder", folder: $0.folder) }
        guard let at = theirs.filter({ holds($0.folder) }).max(by: { $0.folder.count < $1.folder.count }) else { return .allow }
        if holds(own), own.count >= at.folder.count { return .allow }
        return .deny("\(path) is in \(at.whose). You work in \(own): change the same file there instead, and leave this one alone. If it has to change here, say so in your summary.")
    }

    /// Where it works, for its brief.
    static func brief(branch: String, folder: String, lead: String) -> String {
        "You work in \(folder) (this folder), a checkout that was here before you, on its branch \(branch); no other worker works here. The Lead works in \(lead): Solanum refuses your edits there and in other workers' folders, and don't change files there through the shell either. Uncommitted changes you find here aren't yours: leave them as they are, and out of your commits."
    }
}
