import AppKit
import CryptoKit

// Session restore: windows, tabs, split layouts, working directories, tab names, groups and (optionally)
// recent scrollback are saved to ~/.config/solanum/session.json on quit and periodically, and rebuilt on
// launch with fresh shells. Running processes can't survive a quit, so only their output comes back.

struct PaneState: Codable {
    var cwd: String?
    var text: String?
    /// The coding agent running here (on this Mac), by its command; restoring continues its session (Settings › Preferences).
    var agent: String?
    /// From sessions saved before `agent`: Claude Code was running here.
    var claude: Bool?
    /// The agent's own session (Claude Code or Codex), so restoring resumes this pane's chat rather than the
    /// folder's newest one, which another pane in the same folder may have.
    var agentSession: String?
    /// An ssh session was running here: how it was started (`ssh`'s arguments) and the folder it was in on the host.
    /// Restoring logs in again and goes back there, once the tab is first shown.
    var ssh: String?
    var remoteCwd: String?
    /// Names this pane's own shell history (see `ShellIntegration.historyFile`), so ↑ after a restart gives what was
    /// run here.
    var history: String?
    /// The pane's id (SOLANUM_PANE_ID), kept so the tabs its agent opened, and its project, still know it.
    var id: String?
    /// Claude Code was shown as the chat (true) or in the terminal (false): restored that way.
    var chat: Bool?
}

indirect enum PaneNode: Codable {
    case pane(PaneState)
    case split(vertical: Bool, fractions: [Double], children: [PaneNode])
}

struct TabState: Codable {
    var title: String?
    var group: Int?
    /// A Projects worker's tab: who it is (see WorkerState).
    var worker: WorkerState?
    /// A tab an agent opened (open_tab): who, and what it was running, to run again.
    var opener: OpenerState?
    var focused: Int
    var layout: PaneNode
    /// Local files open above the terminal, the one showing, and whether it's a file tab (terminal hidden).
    var files: [String]?
    /// For each of `files`, the ssh host it's on (nil: this Mac) and how that host was reached (`ssh`'s arguments).
    var fileHosts: [String?]?
    var fileSSH: [String?]?
    var activeFile: Int?
    /// For each of `files`, the page it is instead of a file: "extensions" (the marketplace) or an extension's id.
    /// Its entry in `files` is empty, so a build from before pages were kept skips it.
    var pages: [String?]?
    var terminalHidden: Bool?
    /// The sidebar's pinned folder for this tab, and for one on an ssh host, the host and how it was reached (as for
    /// `fileHosts`): restored waiting for a connection to that host, and pinned there again once logged in.
    var pinnedFolder: String?
    var pinnedHost: String?
    var pinnedSSH: String?
    /// The sidebar's Files or Agents while this tab was active ("files" / "agents"), shown again on returning to it.
    var sidebar: String?
    /// The page its Web Pages showed, to show again.
    var web: WebState?

    struct WebState: Codable, Equatable {
        /// The site, and where on it.
        var site: String
        var url: String?
        /// A page an agent opened by address (a site of its own, not saved with the user's): its name and address, and
        /// the agent's pane and the id it knows the page by.
        var name: String?
        var address: String?
        var agentPane: String?
        var agentID: String?
    }
}

extension TabState {
    /// How a page is saved in `pages`: nil for a file, or a mode that isn't kept (a diff, a graph).
    static func pageName(_ mode: EditorMode) -> String? {
        switch mode {
        case .extensions: return "extensions"
        case .extensionPage(let id): return id
        default: return nil
        }
    }

    /// The page saved as `name`, if it can still be shown: an extension that's gone or was uninstalled isn't.
    static func pageMode(_ name: String) -> EditorMode? {
        if name == "extensions" { return .extensions }
        return Extensions.find(name) != nil && Extensions.isInstalled(name) ? .extensionPage(name) : nil
    }
}

struct GroupState: Codable {
    var name: String
    var color: String
    var collapsed: Bool
    /// It's a project's group (Projects.swift): kept so a restart brings the project back, its Lead and workers.
    var project: ProjectState?
}

struct ProjectState: Codable {
    var name: String
    var folder: String
    var ownsGroup: Bool
    /// The Lead: its tab (in the column's tabs) and its pane (in that tab's panes).
    var leadTab: Int
    var leadPane: Int
    var handoff: String?
    var leadSession: String?
    var setup: String?
    var env: [String: String]?
    var letGo: [String: String]?
    /// Each worker's color (ProjectInfo.colors).
    var colors: [String: Int]?
}

/// A tab's TabOpener, kept with the tab, and the command it was running (run again when it comes back).
struct OpenerState: Codable {
    var pane: String
    var id: String
    var opened: Double
    var command: String?
}

/// A worker tab's WorkerInfo, kept with the tab.
struct WorkerState: Codable {
    var name: String
    var task: String
    var branch: String?
    var folder: String?
    var base: String?
    var claims: [String]?
    var session: String?
    var index: Int?
    /// It joined on its own (join_project): its folder and branch aren't the project's to remove.
    var joined: Bool?
    /// Its reports and questions don't go to the Lead (the user's own worker).
    var quiet: Bool?
    /// It works in a folder that was there before it: neither that nor its branch is the project's to remove.
    var keepsFolder: Bool?
}

/// The right-hand column of a split window.
struct ColumnState: Codable {
    var active: Int
    var groups: [GroupState]
    var tabs: [TabState]
    /// Read from sessions saved before pins were per tab (see `TabState.pinnedFolder`).
    var pinnedFolder: String?
}

/// A window: its (left, or only) column's tabs at the top level, as before splits existed, plus the right
/// column when split.
struct WindowState: Codable {
    var frame: String?
    var active: Int
    var groups: [GroupState]
    var tabs: [TabState]
    /// Read from sessions saved before pins were per tab (see `TabState.pinnedFolder`).
    var pinnedFolder: String?
    var right: ColumnState?
    var splitFraction: Double?
    var rightSidebar: Bool?
}

struct SessionState: Codable {
    var version = 1
    var windows: [WindowState]
}

enum SessionStore {
    /// Lines of scrollback kept per pane.
    static let maxLines = 5000

    private static var env: [String: String] { ProcessInfo.processInfo.environment }

    /// SOLANUM_SESSION_FILE points tests at a scratch file; snapshot runs otherwise never touch the real session.
    static var url: URL {
        env["SOLANUM_SESSION_FILE"].map { URL(fileURLWithPath: $0) } ?? Config.shared.dir.appendingPathComponent("session.json")
    }

    /// Saved even with "Reload workspace every time" off, so the last session can still be offered at launch.
    static var enabled: Bool {
        env["SOLANUM_SNAPSHOT"] == nil || env["SOLANUM_SESSION_FILE"] != nil
    }

    /// What's on file, as its hash (it can be several MB). Encoding, comparing and writing happen on `file`, in order.
    private static var lastWritten: SHA256.Digest?
    private static let file = DispatchQueue(label: "solanum.session", qos: .userInitiated)

    /// Set while quitting, after the last save: what closes on the way out doesn't change what's on file.
    private static var stopped = false

    static func stopSaving() { stopped = true }

    /// Nothing comes back: the tabs were closed one by one, or Restart Fresh was asked for.
    static func forget() {
        guard enabled, !stopped else { return }
        finalSaves += 1
        file.sync {
            lastWritten = nil
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: Panes' text

    /// A pane's text as last read, and what the terminal was like then: reading it goes through every cell.
    private final class SavedText {
        var key = ""
        var text = ""
    }
    private static let texts = NSMapTable<TerminalView, SavedText>.weakToStrongObjects()
    /// Set while the autosave gathers what it has just read, a pane at a time.
    private static var gathering = false
    private static var readingAhead = false
    /// Goes up when a closing window or quitting saves (or forgets) the session: an autosave under way then gives up,
    /// rather than put what's been stopped since over it.
    private static var finalSaves = 0

    /// Everything that changes a terminal's text: output, a resize, clearing it, and while a command runs, the time (how
    /// long it has run is kept with it).
    private static func key(_ p: TerminalView) -> String {
        let t = p.terminal
        return "\(p.lastOutputAt.timeIntervalSinceReferenceDate) \(t.cols)x\(t.rows) \(t.scrollback.count) \(t.dropped) \(t.usingAlt) \(t.blocks.count) \(t.cursorX),\(t.cursorY)"
            + (t.currentBlock?.state == .running ? " \(Date().timeIntervalSinceReferenceDate)" : "")
    }

    static func text(of p: TerminalView) -> String {
        let saved = texts.object(forKey: p) ?? SavedText()
        let now = key(p)
        if saved.key == now || gathering && !saved.key.isEmpty { return saved.text }
        saved.text = p.terminal.restorableText(maxLines: maxLines)
        saved.key = now
        texts.setObject(saved, forKey: p)
        return saved.text
    }

    /// Dev aid (DevTools check-session-text): panes whose kept text isn't what reading them now gives.
    static func devStale(_ windows: [TerminalWindowController]) -> (panes: Int, stale: Int) {
        let panes = windows.flatMap(\.allTabs).flatMap(\.panes)
        // (How long a command has run, read a moment apart, differs.)
        func timeless(_ t: String) -> String { t.replacingOccurrences(of: "took=[0-9.]+", with: "", options: .regularExpression) }
        return (panes.count, panes.filter { timeless(text(of: $0)) != timeless($0.terminal.restorableText(maxLines: maxLines)) }.count)
    }

    /// The autosave: reads the panes that changed one at a time, letting the app go on between them (all at once froze
    /// it for a quarter of a second with 20 full tabs), then saves.
    static func autosave(_ windows: @escaping () -> [TerminalWindowController]) {
        guard enabled, !stopped, !readingAhead else { return }
        readingAhead = true
        let before = finalSaves
        var left = !Config.shared.restoreScrollback ? [] : windows().flatMap(\.allTabs).flatMap(\.panes)
            .filter { ($0.hasStarted || $0.restoredFrom == nil) && texts.object(forKey: $0)?.key != key($0) }
        func next() {
            guard finalSaves == before else { return readingAhead = false }
            if let p = left.popLast() {
                _ = text(of: p)
                return DispatchQueue.main.async(execute: next)
            }
            readingAhead = false
            gathering = true
            save(windows())
            gathering = false
        }
        next()
    }

    static func load() -> SessionState? {
        guard enabled, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SessionState.self, from: data)
    }

    /// Saves the given windows. `sync` writes before returning (used at quit); otherwise the write happens
    /// in the background.
    /// With no windows open there's nothing to save: the last ones closed stay on file, to come back.
    static func save(_ windows: [TerminalWindowController], sync: Bool = false) {
        guard enabled, !stopped, !windows.isEmpty else { return }
        if sync { finalSaves += 1 }
        let state = SessionState(windows: windows.map(\.sessionState))
        let target = url
        let write = {
            guard let data = try? JSONEncoder().encode(state) else { return }
            let hash = SHA256.hash(data: data)
            guard hash != lastWritten else { return }
            lastWritten = hash
            try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Scrollback can contain anything that was printed, so keep the file private to the user.
            if FileManager.default.createFile(atPath: target.path, contents: data, attributes: [.posixPermissions: 0o600]) == false {
                try? data.write(to: target, options: .atomic)
            }
        }
        if sync { file.sync(execute: write) } else { file.async(execute: write) }
    }
}

// MARK: - Capturing state

extension TerminalWindowController {
    var sessionState: WindowState {
        let left = Self.state(of: columns[0])
        let right = columns.count > 1 ? Self.state(of: columns[1]) : nil
        return WindowState(
            frame: window.map { NSStringFromRect($0.frame) },
            active: left.active, groups: left.groups, tabs: left.tabs,
            pinnedFolder: nil,
            right: right.map { ColumnState(active: $0.active, groups: $0.groups, tabs: $0.tabs, pinnedFolder: nil) },
            splitFraction: right == nil ? nil : Double(rootView.splitFraction),
            rightSidebar: right == nil ? nil : rootView.rightSidebarVisible)
    }

    private static func state(of c: TabColumn) -> (active: Int, groups: [GroupState], tabs: [TabState]) {
        let groups = c.groups
        return (c.activeIndex,
                groups.map { g in
                    var gs = GroupState(name: g.name, color: g.color.rawValue, collapsed: g.collapsed)
                    if let p = g.project, let lead = p.lead, let ti = c.tabs.firstIndex(of: lead) {
                        gs.project = ProjectState(name: p.name, folder: p.folder, ownsGroup: p.ownsGroup, leadTab: ti,
                                                  leadPane: lead.panes.firstIndex { $0.paneID == p.leadPane } ?? 0,
                                                  handoff: p.handoff.isEmpty ? nil : p.handoff, leadSession: p.leadSession,
                                                  setup: p.setup.isEmpty ? nil : p.setup, env: p.env.isEmpty ? nil : p.env,
                                                  letGo: p.letGo.isEmpty ? nil : p.letGo, colors: p.colors.isEmpty ? nil : p.colors)
                    }
                    return gs
                },
                c.tabs.map { t in t.savedState(group: t.group.flatMap { g in groups.firstIndex { $0 === g } }) })
    }
}

extension TabSession {
    /// Everything needed to bring this tab back (panes, folders, scrollback, name, open files), with `group` as
    /// an index into the saved groups.
    func savedState(group: Int?) -> TabState {
        // Diffs and graphs aren't files to reopen. Files on an ssh host come back waiting for a connection to it,
        // which needs to know how it was reached.
        func remote(_ ed: FileEditorView) -> RemoteSession? { ed.fs as? RemoteSession }
        // Extension pages (and the marketplace) come back too.
        let kept = editors.filter { ed in
            TabState.pageName(ed.mode) != nil
                || ed.mode == .file && (!ed.fs.isRemote || (remote(ed)?.hostLabel != nil && remote(ed)?.sshArgs?.isEmpty == false))
        }
        let anyRemote = kept.contains { $0.fs.isRemote }
        let pages = kept.map { TabState.pageName($0.mode) }
        // A pin on an ssh host: kept with the host (matched by its user@host once logged in again).
        let pinHost = pinnedFolder?.fs as? RemoteSession
        var state = TabState(title: customTitle, group: group,
                 focused: panes.firstIndex(of: focusedPane) ?? 0,
                 layout: root.subviews.first.flatMap(TabSession.node) ?? .pane(PaneState()),
                 files: kept.isEmpty ? nil : kept.map { TabState.pageName($0.mode) == nil ? $0.path : "" },
                 fileHosts: anyRemote ? kept.map { remote($0)?.hostLabel } : nil,
                 fileSSH: anyRemote ? kept.map { remote($0)?.sshArgs } : nil,
                 activeFile: kept.isEmpty ? nil : editor.flatMap { kept.firstIndex(of: $0) } ?? 0,
                 pages: pages.contains { $0 != nil } ? pages : nil,
                 terminalHidden: showsTerminal ? nil : true,
                 pinnedFolder: pinnedFolder.flatMap { $0.fs.isRemote && pinHost?.hostLabel == nil ? nil : $0.path },
                 pinnedHost: pinHost?.hostLabel,
                 pinnedSSH: pinHost.map { $0.sshArgs ?? "" })
        state.sidebar = sidebarMode?.rawValue
        state.web = Projects.webPage(in: self)?.savedState
        if let w = worker {
            state.worker = WorkerState(name: w.name, task: w.task, branch: w.worktree?.branch, folder: w.worktree?.folder, base: w.worktree?.base,
                                       claims: w.claims.isEmpty ? nil : w.claims, session: w.session, index: w.index, joined: w.joined ? true : nil,
                                       quiet: w.reports ? nil : true, keepsFolder: w.keepsFolder ? true : nil)
        }
        if let o = opener {
            // What it was running (or was about to, not shown since it came back), not an ssh login or an agent.
            let p = focusedPane
            var command: String?
            if let c = p.pendingCommand, !c.hasPrefix("\u{15}") {
                command = c
            } else if let b = p.terminal.currentBlock, b.state == .running, !b.command.isEmpty, !b.isAgentSession, p.remote == nil {
                command = b.command
            }
            state.opener = OpenerState(pane: o.pane, id: o.id, opened: o.opened.timeIntervalSince1970, command: command)
        }
        return state
    }

    fileprivate static func node(_ v: NSView) -> PaneNode? {
        if let t = v as? TerminalView {
            // Not shown since it was restored: saved again as it came back, its agent and ssh session included.
            if !t.hasStarted, var saved = t.restoredFrom {
                saved.cwd = t.currentDirectory
                saved.history = t.historyID
                saved.id = t.paneID
                if !Config.shared.restoreScrollback { saved.text = nil }
                return .pane(saved)
            }
            let text = Config.shared.restoreScrollback ? SessionStore.text(of: t) : nil
            let ssh = t.remote != nil ? t.terminal.sshArgs.flatMap { $0.isEmpty ? nil : $0 } : nil
            // Also while the agent's continue command is still waiting for the new shell's first prompt.
            let waiting = t.pendingCommand != nil ? t.restoredFrom.flatMap { $0.agent ?? ($0.claude == true ? "claude" : nil) } : nil
            let running = t.pty?.foregroundAgent
            let session = running == .claude ? t.pty?.foregroundPID.flatMap(ClaudeSessions.id(group:))
                : running == .codex ? CodexSessions.conversation(of: t)?.id
                : running == nil && waiting != nil ? t.restoredFrom?.agentSession : nil
            return .pane(PaneState(cwd: t.currentDirectory, text: text?.isEmpty == false ? text : nil,
                                   agent: running?.command ?? waiting, agentSession: session,
                                   ssh: ssh, remoteCwd: ssh == nil ? nil : t.browseDirectory, history: t.historyID, id: t.paneID,
                                   chat: running.map(ChatController.agents.contains) == true ? t.chatShown : waiting != nil ? t.restoredFrom?.chat : nil))
        }
        if let s = v as? PaneSplitView {
            let children = s.arrangedSubviews.compactMap(node)
            let fractions = (s.pendingFractions ?? s.dividerFractions).map(Double.init)
            return children.count == 1 ? children[0] : .split(vertical: s.isVertical, fractions: fractions, children: children)
        }
        return v.subviews.first.flatMap(node)
    }

    /// Rebuilds a tab's pane tree. Shells start when each pane is first shown, so background tabs stay idle.
    convenience init(restoring saved: TabState) {
        var panes: [TerminalView] = []
        func build(_ n: PaneNode) -> NSView {
            switch n {
            case .pane(let p):
                let v = TerminalView(cwd: p.cwd.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil })
                v.restoredFrom = p
                if let h = p.history { v.historyID = h }
                if let id = p.id { v.paneID = id }
                if let text = p.text { v.restoredText = text + TabSession.restoredBanner }
                if let command = TabSession.continueCommand(agent: p.agent ?? (p.claude == true ? "claude" : nil), session: p.agentSession) {
                    v.pendingCommand = command
                }
                if let ssh = p.ssh, let login = RemoteSession(controlPath: "", sshArgs: ssh).reconnectCommand(in: p.remoteCwd) {
                    v.pendingCommand = "\u{15}" + login
                }
                panes.append(v)
                return v
            case .split(let vertical, let fractions, let children):
                let s = PaneSplitView()
                s.isVertical = vertical
                s.dividerStyle = .thin
                for c in children { s.addArrangedSubview(build(c)) }
                s.pendingFractions = fractions.map { CGFloat($0) }
                return s
            }
        }
        let content = build(saved.layout)
        let focus = panes.indices.contains(saved.focused) ? panes[saved.focused] : panes[0]
        self.init(content: content, focus: focus)
    }

    /// What continues an agent's session, through the user's alias for it when they have one (aliases need shell
    /// integration); nil when it's not to be continued. A Claude Code `session` is resumed by its id (see
    /// `ClaudeSessions.resuming`), since `claude -c` takes whichever chat in the folder is newest.
    private static func continueCommand(agent: String?, session: String?) -> String? {
        guard Config.shared.continueAgents, let kind = agent.flatMap(AgentKind.named) else { return nil }
        var command = Config.shared.continueCommand(for: kind)
        guard !command.isEmpty else { return nil }
        if kind == .claude, let session { command = ClaudeSessions.resuming(command, session: session, exists: ClaudeSessions.hasTranscript(session)) }
        if kind == .codex, let session { command = CodexSessions.resuming(command, session: session) }
        let alias = Config.shared.shellIntegration ? AliasStore.shared.alias(running: kind.command) : nil
        // ⌃U first clears anything already sitting on the new shell's prompt line.
        return "\u{15}" + kind.throughAlias(command, alias: alias)
    }

    private static let restoredBanner: String = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return "\u{1b}[0m\r\n\u{1b}[2m── restored · \(f.string(from: Date())) ──\u{1b}[0m\r\n"
    }()
}

// MARK: - Claude Code sessions

/// Which chat a Claude Code process is in. Claude Code writes ~/.claude/sessions/<pid>.json while it runs, naming its
/// session (updated by /clear and /resume), and keeps each chat's transcript as ~/.claude/projects/<folder>/<id>.jsonl
/// from its first prompt on.
enum ClaudeSessions {
    private static var dir: String { NSHomeDirectory() + "/.claude/sessions" }

    /// The session of the Claude Code running as foreground process group `group`: the group leader's file, else
    /// (Claude started by a wrapper) a file whose process is in that group.
    static func id(group: pid_t) -> String? {
        func read(_ path: String) -> (pid: pid_t, id: String)? {
            guard let data = FileManager.default.contents(atPath: path),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = json["sessionId"] as? String, isID(id), let pid = (json["pid"] as? NSNumber)?.int32Value else { return nil }
            return (pid, id)
        }
        if let s = read(dir + "/\(group).json"), s.pid == group { return s.id }
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") }
        return files.lazy.compactMap { read(dir + "/" + $0) }.first { getpgid($0.pid) == group }?.id
    }

    /// Session ids are UUIDs; anything else isn't put on a command line.
    static func isID(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy { $0.isHexDigit || $0 == "-" } }

    /// The chat has a transcript to resume (in any project folder; Claude Code names them after the folder).
    static func hasTranscript(_ id: String) -> Bool { transcript(id) != nil }

    /// Where the chat's transcript is, if it has one yet.
    static func transcript(_ id: String) -> String? {
        guard isID(id) else { return nil }
        let projects = NSHomeDirectory() + "/.claude/projects"
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: projects)) ?? []).lazy.map { "\(projects)/\($0)/\(id).jsonl" }.first { fm.fileExists(atPath: $0) }
    }

    /// The latest prompt in the chat, and the start of Claude's answer to it (see ClaudeTranscript), read from the end
    /// of its transcript: further back only if the prompt's not in the last stretch (long tool output since).
    static func lastExchange(_ id: String) -> (prompt: String?, reply: String?)? {
        guard let path = transcript(id) else { return nil }
        for bytes in [2 << 20, 16 << 20, 64 << 20] {
            guard let data = ClaudeTranscript.tail(of: path, bytes: bytes) else { return nil }
            let found = ClaudeTranscript.lastExchange(data)
            if found.prompt != nil || data.count < bytes - 1024 { return found }
        }
        return nil
    }

    /// The continue command made to resume `session`: its "-c" / "--continue" becomes "--resume <id>". A chat that
    /// never got a prompt (no transcript, nothing to resume) starts fresh instead of continuing another one. A
    /// command without either flag is the user's own and kept as it is.
    static func resuming(_ command: String, session: String, exists: Bool) -> String {
        guard isID(session) else { return command }
        var words = command.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard let i = words.firstIndex(where: { $0 == "-c" || $0 == "--continue" }) else { return command }
        if exists { words[i] = "--resume " + session } else { words.remove(at: i) }
        return words.joined(separator: " ")
    }
}

// MARK: - Serializing a buffer
