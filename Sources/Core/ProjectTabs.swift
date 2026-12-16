import Foundation

/// Which tab close_tab closes or read_tab reads, the same on the Mac and Windows: one the caller opened or, for a
/// project's Lead, any in its project: those its workers opened, those the user put in its group, and a worker it let go and what that opened.
enum ProjectTabs {
    struct Tab {
        /// Its id from open_tab (tab-3), if an agent opened it.
        var id: String?
        var title: String
        /// The worker it is, or was before the Lead let it go.
        var worker: String?
        /// The caller opened it.
        var mine = false
        /// In the project the caller leads (never the Lead's own tab).
        var inProject = false
        /// A worker the Lead started, still in the project: discard_worker closes it, as it sees to its work too.
        var needsDiscard = false

        var name: String { id.map { "\($0) (\(title))" } ?? (worker.map { $0 == title ? $0 : "\($0) (\(title))" } ?? title) }

        func matches(_ key: String) -> Bool { id == key || worker == key || title.caseInsensitiveCompare(key) == .orderedSame }
    }

    enum Use: String { case close, read }

    /// The tab `key` names, by its place in `tabs` (every tab open), or why the caller can't `use` it.
    static func find(_ key: String?, in tabs: [Tab], leads: Bool, to use: Use) -> Result<Int, ProjectTools.ProjectError> {
        let k = (key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return .failure(.init("Say which tab: its id from open_tab, or its name.")) }
        let mine = tabs.indices.filter { tabs[$0].mine }
        let project = tabs.indices.filter { leads && tabs[$0].inProject && !tabs[$0].mine }
        // An id is one tab's; then the caller's own by name, the latest; then the project's, if only one has the name.
        if let i = (mine + project).first(where: { tabs[$0].id == k }) ?? mine.last(where: { tabs[$0].matches(k) }) { return .success(i) }
        let named = project.filter { tabs[$0].worker == k }
        let found = named.isEmpty ? project.filter { tabs[$0].matches(k) } : named
        if found.count > 1 {
            let ids = found.compactMap { tabs[$0].id }
            return .failure(.init("\(found.count) tabs in your project are called \(k)." + (ids.isEmpty ? " Ask the user which to \(use.rawValue)." : " Say which by its id: \(ids.joined(separator: ", ")).")))
        }
        if let i = found.first {
            guard use == .close, tabs[i].needsDiscard else { return .success(i) }
            let w = tabs[i].worker ?? k
            return .failure(.init("\(k) is your worker \"\(w)\"'s own tab: discard_worker \(w) closes it, with its worktree and branch (merge_worker first, to keep its work)."))
        }
        if tabs.contains(where: { $0.matches(k) }) {
            return .failure(.init(leads ? "\(k) isn't in your project: you can \(use.rawValue) the tabs you opened and any in your project."
                                        : "\(k) isn't a tab you opened: you can only \(use.rawValue) the tabs you opened (open_tab)."))
        }
        let list = (mine + project.filter { use == .read || !tabs[$0].needsDiscard }).map { tabs[$0].name }
        return .failure(.init("There's no tab \(k) open." + (list.isEmpty ? " You have none to \(use.rawValue)." : " You can \(use.rawValue): " + list.joined(separator: ", ") + ".")))
    }

    /// For a Lead whose worker has gone: the tabs that worker opened, still open. Empty: none.
    static func leftOpen(_ names: [String]) -> String {
        names.isEmpty ? "" : " Still open, opened by it: " + names.joined(separator: ", ") + ". close_tab closes \(names.count == 1 ? "it" : "each") if nothing needs \(names.count == 1 ? "it" : "them")."
    }
}
