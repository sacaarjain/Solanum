import AppKit

// What the Git views share: their colors, and who holds each worktree (this tab, a Projects worker and its state, a
// Lead). Git Changes' worktree table and the Agents side's old worktrees use them.

/// The Git views' colors, from the mockups: ahead green, behind red, changed counts and branches gold. On a light theme
/// each is darkened just enough to read (as the terminal's minimum contrast does).
enum GitPalette {
    static func ahead(_ th: Theme) -> NSColor { readable("#8EE08E", th) }
    static func behind(_ th: Theme) -> NSColor { readable("#FF8A8A", th) }
    /// Changed counts and branch names.
    static func gold(_ th: Theme) -> NSColor { readable("#F2D98A", th) }
    /// The branch mark beside a branch's name.
    static func branchMark(_ th: Theme) -> NSColor { readable("#E8B93C", th, minimum: 3) }

    private static var cache: [String: NSColor] = [:]
    private static func readable(_ hex: String, _ th: Theme, minimum: CGFloat = 4.5) -> NSColor {
        let c = NSColor(hex: hex)
        guard !th.isDark else { return c }
        let key = hex + th.background.hexString + "\(minimum)"
        if let hit = cache[key] { return hit }
        let out = NSColor(cgColor: RenderPalette.adjusted(c.cgColor, over: th.background.cgColor, minimum: minimum, dim: false)) ?? c
        if cache.count > 64 { cache = [:] }
        cache[key] = out
        return out
    }
}

/// Who's in each worktree: a Projects worker (its name and state, from the Projects model), a project's Lead, or the
/// tabs whose shells are there. Read-only: it looks at the tabs, it doesn't change them.
enum GitWho {
    struct Worker {
        let name: String
        /// "ready", "working", "asks", "done", "starting", "ended"
        let state: String
        let dot: NSColor
        let tab: TabSession
        /// The project's Lead, which merges it.
        let lead: TerminalView?
        /// It's finished and has commits to merge.
        let ready: Bool
    }

    /// A path as both sides compare it (/tmp and /private/tmp are the same folder).
    static func key(_ path: String) -> String {
        var p = (path as NSString).resolvingSymlinksInPath
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Every worker with a worktree of its own, by its folder.
    static func workers() -> [String: Worker] {
        var out: [String: Worker] = [:]
        for tab in ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs) {
            guard let w = tab.worker, let wt = w.worktree else { continue }
            let pane = tab.focusedPane
            let lead = tab.group?.project.flatMap { p in Projects.allPanes.first { $0.paneID == p.leadPane } }
            let (state, dot, ready) = Self.state(w, pane)
            out[key(wt.folder)] = Worker(name: w.name, state: state, dot: dot, tab: tab, lead: lead, ready: ready)
        }
        return out
    }

    /// A worker's state in a word, the color of its dot, and whether it's ready to merge.
    private static func state(_ w: WorkerInfo, _ pane: TerminalView) -> (String, NSColor, Bool) {
        let grey = Config.shared.theme.dimText
        if pane.exited { return ("ended", grey, false) }
        if pane.pendingCommand != nil || !pane.hasStarted { return ("starting", grey, false) }
        guard !pane.exited, pane.pty?.hasForegroundJob == true || pane.devPretendingClaude, let a = pane.agent else { return ("ended", grey, false) }
        switch a.status {
        case .working: return ("working", a.status.color, false)
        case .waiting: return ("asks", a.status.color, false)
        case .failed: return ("failed", a.status.color, false)
        case .done: return w.live.commits > 0 ? ("ready", a.status.color, true) : ("done", a.status.color, false)
        }
    }

    /// The deepest of `paths` holding `dir`.
    static func holder(of dir: String, in paths: [String]) -> String? {
        let d = key(dir)
        return paths.filter { d == key($0) || d.hasPrefix(key($0) + "/") }.max { $0.count < $1.count }
    }

    /// The projects' Leads: the worktree each one's shell is in.
    static func leads(in paths: [String]) -> Set<String> {
        var out = Set<String>()
        for tab in ((NSApp.delegate as? AppDelegate)?.windows ?? []).flatMap(\.allTabs) {
            guard let p = tab.group?.project, tab === p.lead,
                  let pane = tab.panes.first(where: { $0.paneID == p.leadPane }), let dir = pane.currentDirectory,
                  let w = holder(of: dir, in: paths) else { continue }
            out.insert(w)
        }
        return out
    }

    /// A path cut to fit `width` from the front, keeping its last folders: "…/Projects/Solanum".
    static func fit(_ path: String, _ font: NSFont, _ width: CGFloat) -> String {
        guard PageCanvas.textWidth(path, font) > width else { return path }
        var parts = path.split(separator: "/").map(String.init)
        while parts.count > 1 {
            parts.removeFirst()
            let s = "…/" + parts.joined(separator: "/")
            if PageCanvas.textWidth(s, font) <= width { return s }
        }
        return "…/" + (parts.last ?? path)
    }
}
