import CCanvas
import Foundation
import WinSDK

/// One terminal: a shell, its emulator, and what's selected and being typed. A window shows one pane at a time, its tab's.
/// Everything runs on the thread with the message loop, including the emulator: output is handed over from the reading
/// thread, not fed from it.
final class TerminalPane: TerminalDelegate, Groupable {
    private static var nextID: UInt = 1
    let id: UInt
    private(set) weak var host: TerminalWindow?
    private let hwnd: HWND
    /// The window's canvas (or a snapshot's), with its terminal area set to this pane's: in a split window there are two.
    private var canvas: Canvas {
        let c = drawTarget ?? host!.canvas!
        // Moved up by the part of the text being drawn above a grown picture strip (see draw); set here, since this is
        // read all through drawing and would put back an area moved any other way.
        if let area = host?.area(for: self) { c.terminalArea = UIRect(x: area.x, y: area.y - liftShift, width: area.width, height: area.height) }
        return c
    }
    /// Which column of a split window the tab is in: 0, or 1 for the right one.
    var column = 0
    /// Where `drawOverlays(on:)` is drawing, when it isn't the window.
    private var drawTarget: Canvas?
    /// How far up the text being drawn is moved, above a grown picture strip (see draw).
    private var liftShift: Float = 0
    /// For tests: taken for a coding agent running (Claude Code's pictures are drawn); and where the last frame drew the
    /// terminal's text, its first row's top, once for each part drawn (a part above a grown picture strip higher).
    var agentForTest: AgentInfo?
    private(set) var textTopsForTest: [Float] = []
    var imageLiftsForTest: [ImageTokens.Lift] { imageChips.lifts }
    /// A picture strip is growing, the text above it moving up (see ImageChips.growing).
    var picturesGrowing: Bool { imageChips.growing }
    /// For tests: scrolled back this many lines.
    func scrollForTest(lines: Int) {
        scrollOffset = min(max(lines, 0), maxScroll)
        invalidate()
    }
    /// For tests: the pictures' places this frame.
    var pictureRectsForTest: [UIRect] { imageChips.chips.map(\.rect) }
    /// A picture in Claude Code's screen is open larger, over the window (it may go past the terminal).
    var showsLargePicture: Bool { imageChips.popup != nil }
    /// For tests: text straight into the terminal, as if the program had written it.
    func feedForTest(_ text: String) {
        Array(text.utf8).withUnsafeBufferPointer { terminal.feed($0) }
        invalidate()
    }
    private(set) var terminal: Terminal
    private var pty: ConPTY?
    private var selection: TerminalSelection?
    private var selecting = false
    private(set) var scrollOffset = 0
    var focused = false
    /// Proves a question for a password came from ssh in this tab (see Askpass).
    let askpassToken = Askpass.makeToken()
    /// A question from ssh waiting for an answer, shown over the bottom of the terminal.
    private(set) var question: (prompt: String, field: TextFieldState, secret: Bool, reply: (String?) -> Void)?
    /// The password this tab's ssh session signed in with, for the sidebar's own connection. Only in memory, encrypted,
    /// and dropped when the session ends.
    private(set) var rememberedPassword: ProtectedSecret?
    /// The sidebar's own connection to the host this tab is ssh'd into.
    private(set) var remote: RemoteConnection?
    private var sshStartedAt: Date?
    private var remoteAttempts = 0
    private var remoteRetryAt: Date?
    /// Why the sidebar's last connection failed, and what it was asked, for tests.
    private(set) var remoteDiagnostics: [String] = []
    private var lastRemoteFailure: String?
    /// Where the terminal's shell is on the host, as the sidebar's connection last found it.
    private(set) var remoteShellFolder: String?
    private var nextShellProbe = Date.distantPast
    private var probingShell = false
    /// Asks the window to look again, as the remote connection comes and goes.
    var onRemoteChange: (() -> Void)?

    /// The session dropped (ssh's 255 after it had signed in): which host, and how to reach it again.
    private(set) var lost: (host: String, command: String, block: Block?)?
    /// Reconnect is on its way, so the bar stays hidden.
    private(set) var reconnecting = false
    /// The dropped session's password, kept (in memory, encrypted) so that Reconnect signs both connections back in
    /// without asking. Gone once used, or when the bar goes.
    private var reconnectPassword: ProtectedSecret?
    /// How many times Reconnect has answered ssh with the kept password, for tests.
    private(set) var reconnectedCount = 0
    /// Whether this session got as far as the sidebar's connection signing in, which a refused password never does.
    private var sessionSignedIn = false

    /// A command to run once the shell first reaches its prompt.
    var pendingCommand: String?
    /// A restored tab's agent or ssh session, carried on when the tab is first shown (see SavedSession).
    var resumeOnShow: String?

    /// What would carry this tab on after a restart: ssh back to its host, or the agent running here continued.
    var resumeCommand: String? {
        if let args = sshArguments, let target = RemoteConnection.connectionArguments(args), !target.isEmpty {
            return "ssh " + target.map(Self.powerShellWord).joined(separator: " ")
        }
        guard let b = terminal.currentBlock, b.state == .running else { return nil }
        // What was typed (claude, npx codex, …), or else the agent's program running under the shell (an alias for it);
        // continued with what Settings has for it, as on the Mac.
        let agent = AgentResume.agent(typed: b.command) ?? ProcessTree.descendantNames(of: shellProcessID).first { AgentResume.commands[$0] != nil }
        return agent.flatMap { AppSettings.shared.continueCommand(forAgent: $0) }
    }

    var group: TabGroup?
    /// What each prompt sent to Claude Code here changed (see PromptChangesTracker), for the files-changed pill.
    let promptChanges = PromptChangesTracker()
    /// News from the agent here you haven't seen (see AgentsRunning): it finished, or is asking you something.
    var agentNote: AgentsRunning.Note?
    private var promptChangesTickedAt = Date.distantPast
    /// A name given to the tab, in place of the one it would have.
    var customTitle: String?
    /// The git repository its folder is in.
    let ownGit = TabGit()
    var git: GitInfo? { ownGit.info }
    /// Whose files show instead of this tab's own, on this PC, as on the Mac: one of the project's tabs clicked in Files, or
    /// the worker its chat is filtered to. The sidebar and the status bar are there until another tab's shown. Not a pin,
    /// and not kept with the session.
    var pickedFolder: String? { didSet { if pickedFolder != oldValue { pickedGit = pickedFolder.map { _ in TabGit() } } } }
    /// That folder's repository.
    private(set) var pickedGit: TabGit?
    /// The one the status bar shows.
    var shownGit: TabGit { pickedGit ?? ownGit }
    /// Where the worker its chat was last filtered to has this tab's folder (nil: it works in it too), so coming back to the
    /// tab goes there at once.
    var chatsPlace: (worker: String, from: String, folder: String?)?
    /// Pages open above the terminal (Git Graph, Git Changes, a commit, a file), as on the Mac; see EditorArea.swift.
    var editors: [EditorItem] = []
    var activeEditor = 0
    /// How much of the column the pages take.
    var editorFraction: Float = 0.55
    /// Whether the terminal shows below the pages (the strip's terminal button).
    var showsTerminal = true
    /// How far its strip of sub-tabs is scrolled along, when they don't all fit.
    var stripScroll: Float = 0
    /// Whether the keyboard is with the pages rather than the terminal.
    var editorFocused = false
    /// The page showing above the terminal.
    var panel: ColumnPanel? { editors.indices.contains(activeEditor) ? editors[activeEditor].panel : nil }
    /// Where keys and typing go: the page, while it has the keyboard.
    var focusedPanel: ColumnPanel? { editorFocused ? panel : nil }
    /// Where a link under the pointer is, while Ctrl's held over it: drawn underlined.
    var hoveredLink: (line: Int, start: Int, end: Int)?
    /// Where the sidebar was while this tab was showing. Nil until it has been.
    var sidebarPlace: SidebarPlace?
    private var pendingSurrogate: UInt16?
    private var lastMouseCell: (Int, Int)?
    /// Wheel movement not yet a whole line (or, for a program reading the mouse, a whole notch), so a touchpad's small
    /// steps add up instead of each moving a full notch.
    private var wheelRemainder: Double = 0
    /// Lines a finger has scrolled not yet a wheel notch, for a program reading the mouse.
    private var touchLines = 0
    private var lastResize: Date?
    private var pendingClick: (() -> Void)?
    private var pendingClickDeadline = Date.distantPast
    private var awaitingCursorEcho = false
    static let clickTimer: UINT_PTR = 2
    private var afterSelectionDeleted: [[UInt8]]?
    private var selectionDeleteDeadline: Date?
    private var quietWork: ((Bool) -> Void)?
    private var quietStart = Date.distantPast
    private(set) var lastOutputAt = Date.distantPast
    static let quietTimer: UINT_PTR = 3

    /// Output waiting for the message loop.
    private let inboxLock = NSLock()
    private var inbox: [UInt8] = []
    private var outputPosted = false
    /// Above this the reading thread waits, which holds back a program printing faster than can be drawn.
    private static let inboxLimit = 8 * 1024 * 1024

    /// Starts a shell. Nil if it can't.
    /// This tab's own command history, kept across restarts (`historyFile`): ↑ in its shell goes through what ran here,
    /// as on the Mac, while Ctrl+R and Command History still have every tab's.
    let historyID: String

    /// Where each tab's history is kept: %APPDATA%\Solanum\history\<id>.
    static func historyFile(_ id: String) -> String? {
        guard let appData = ProcessInfo.processInfo.environment["APPDATA"] else { return nil }
        // Tests keep theirs apart, and never touch the real ones.
        let dir = CommandLine.arguments.contains("--window-test") ? NSTemporaryDirectory() + "solanum-history-\(GetCurrentProcessId())" : appData + "\\Solanum\\history"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir + "\\" + id + ".txt"
    }

    /// `paneID`: a restored tab's own (see `paneID`); `environment`: more for its shell (a project's worker's name and ports).
    init?(host: TerminalWindow, commandLine: String, cols: Int, rows: Int, cwd: String? = nil, restoring text: String? = nil, history: String? = nil,
          paneID: String? = nil, environment extra: [String: String] = [:]) {
        historyID = history ?? UUID().uuidString
        self.paneID = paneID ?? UUID().uuidString
        id = Self.nextID
        Self.nextID += 1
        self.host = host
        hwnd = host.hwnd
        terminal = Terminal(cols: cols, rows: rows, scrollbackLimit: AppSettings.shared.scrollback)
        terminal.delegate = self
        terminal.repaintedByConsole = true
        if !FileManager.default.fileExists(atPath: AliasFile.scriptURL.path) { AliasFile.save(AliasFile.load()) }
        if let text, !text.isEmpty {
            // Moved up into scrollback, since the console is about to draw on a screen it thinks is empty.
            Array((text + String(repeating: "\r\n", count: rows)).utf8).withUnsafeBufferPointer { terminal.feed($0) }
            terminal.scrollbackPushes = 0
        }
        let home = ProcessInfo.processInfo.environment["USERPROFILE"]
        var exe = [UInt16](repeating: 0, count: 1024)
        _ = GetModuleFileNameW(nil, &exe, DWORD(exe.count))
        // Claude Code with its classic renderer (its full-screen one takes the screen from what Solanum adds for it).
        let environment = ["TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "Solanum", "CLAUDE_CODE_NO_FLICKER": "0", "SOLANUM_ALIASES": AliasFile.scriptURL.path,
                           "SOLANUM_ASKPASS_EXE": String(decodingCString: exe, as: UTF16.self),
                           "SOLANUM_ASKPASS_PIPE": host.askpassPipeName, "SOLANUM_ASKPASS_TOKEN": askpassToken]
            .merging(Self.historyFile(historyID).map { ["SOLANUM_HISTFILE": $0] } ?? [:]) { a, _ in a }
            // Solanum's MCP server finds this tab through these (Projects); a worker's own environment with them.
            .merging(["SOLANUM_PANE_ID": self.paneID].merging(Projects.pipeName.isEmpty ? [:] : ["SOLANUM_SOCKET": Projects.pipeName]) { a, _ in a }) { a, _ in a }
            // `claude` typed here is reminded of what's open in "Needs you" (Solanum's PowerShell function, QuestionsHook).
            .merging(Projects.questionsHookFile().map { [QuestionsHook.settingsVariable: $0] } ?? [:]) { a, _ in a }
            .merging(extra) { _, b in b }
        guard let pty = ConPTY(commandLine: commandLine, extraEnvironment: environment, cwd: cwd ?? home, cols: cols, rows: rows) else { return nil }
        self.pty = pty
        let target = UInt(bitPattern: hwnd), id = id
        pty.onData = { [weak self] bytes in self?.receive(bytes, window: target, id: id) }
        pty.onExit = { code in
            PostMessageW(HWND(bitPattern: target), Win.WM_EXITED, WPARAM(id), LPARAM(code))
        }
    }

    func terminate() {
        question?.reply(nil)
        question = nil
        rememberedPassword = nil
        reconnectPassword = nil
        remote?.close()
        remote = nil
        pty?.terminate()
    }

    /// Its size, as the window has just changed. Later, `reanchorIfSettled` deals with what that did to the shell.
    func resize(cols: Int, rows: Int) {
        // Under the chat, a run of sizes (the window being dragged) reaches Claude Code once, when it stops.
        if chat.holdsResize(cols: cols, rows: rows) { return }
        guard cols != terminal.cols || rows != terminal.rows else { return }
        // Getting shorter is what moves the console's rows without PSReadLine knowing. It deals with width by itself.
        let shorter = rows < terminal.rows
        terminal.resize(cols: cols, rows: rows)
        pty?.resize(cols: cols, rows: rows)
        updateHidden()
        scrollOffset = min(scrollOffset, maxScroll)
        if shorter || lastResize != nil { lastResize = Date() }
    }

    /// Redraw Terminal, its first half: the program is told the window got a column narrower (its own size here stays as
    /// it is), so that when `endRedraw` puts it back, it paints the whole screen again, as after any resize. What a
    /// resize mid-output left garbled (Claude Code's, say) comes out whole.
    func beginRedraw() {
        guard terminal.cols > 2 else { return }
        pty?.resize(cols: terminal.cols - 1, rows: terminal.rows)
    }

    func endRedraw() {
        pty?.resize(cols: terminal.cols, rows: terminal.rows)
        invalidate()
    }

    func setFocused(_ on: Bool) {
        guard on != focused else { return }
        focused = on
        if terminal.focusEvents { send(on ? "\u{1b}[I" : "\u{1b}[O") }
    }

    var tabTitle: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        // A file tab, with its terminal hidden: the file showing, as on the Mac.
        if !showsTerminal, editors.indices.contains(activeEditor) { return editors[activeEditor].title }
        // In an ssh session, the server it's connected to.
        if let sshHost { return sshHost }
        // Without the status glyph an agent puts first (Claude Code's ✳ or spinner): the tab shows its mark and status itself.
        return WindowText.tabTitle(title: terminal.title.map(AgentKind.withoutStatusGlyph), folder: terminal.cwd, home: ProcessInfo.userFolder)
    }

    /// Whether the shell is waiting at its prompt, with no program running that might want a key.
    var atPrompt: Bool { !terminal.usingAlt && terminal.currentBlock?.state == .prompt }

    // MARK: - ssh

    /// The ssh session running in this tab: what it was started with, and the host it went to.
    var sshArguments: [String]? {
        guard terminal.sshControlPath != nil else { return nil }
        return terminal.sshArgs.map { $0.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init) } ?? []
    }

    var sshHost: String? {
        guard let args = sshArguments else { return nil }
        return SSHHostList.destination(fromArguments: args).map(SSHHostList.hostLabel) ?? "ssh"
    }

    /// ssh asks a question: shown over the terminal, typed unseen when it's for a secret.
    func ask(_ prompt: String, reply: @escaping (String?) -> Void) {
        question?.reply(nil)
        question = (prompt.trimmingCharacters(in: .whitespacesAndNewlines), TextFieldState(""), Askpass.isSecret(prompt), reply)
        invalidate()
    }

    private func answer(_ text: String?) {
        guard let current = question else { return }
        question = nil
        if let text, Askpass.isPassword(current.prompt), !current.prompt.hasPrefix("For the sidebar: "), AppSettings.shared.rememberSSHPasswords {
            rememberedPassword = ProtectedSecret(text)
        }
        lastAnswerLength = text?.count
        current.reply(text)
        invalidate()
    }

    /// How long the last answer was, never what it was: for tests to check what went to ssh.
    private(set) var lastAnswerLength: Int?

    var hasQuestion: Bool { question != nil }
    var questionPrompt: String? { question?.prompt }
    var hasRememberedPassword: Bool { rememberedPassword != nil }

    /// A key while ssh's question is showing. True if it's dealt with; characters come through `questionTyped`.
    func questionKey(_ key: Int32, ctrl: Bool) -> Bool {
        guard var current = question else { return false }
        switch key {
        case Win.VK_RETURN: answer(current.field.text); return true
        case Win.VK_ESCAPE: answer(nil); return true
        case Win.VK_BACK: current.field.deleteBackward(word: ctrl && !current.secret)
        case Win.VK_DELETE: current.field.deleteForward()
        case Win.VK_LEFT: current.field.move(by: -1)
        case Win.VK_RIGHT: current.field.move(by: 1)
        case 0x56 where ctrl:
            if let pasted = clipboardText() { current.field.insert(pasted) }
        default: return false
        }
        question = current
        invalidate()
        return true
    }

    func questionTyped(_ unit: UInt16) {
        guard var current = question, unit >= 0x20, unit != 0x7F, let scalar = Unicode.Scalar(unit) else { return }
        current.field.insert(String(Character(scalar)))
        question = current
        invalidate()
    }

    /// The session has started or ended. Ending it forgets its password, closes the sidebar's connection, and drops any
    /// question it left unanswered.
    private func sshChanged() {
        if terminal.sshControlPath == nil {
            rememberedPassword = nil
            if question != nil { answer(nil) }
            remote?.close()
            remote = nil
            sshStartedAt = nil
            remoteAttempts = 0
            remoteRetryAt = nil
            lastRemoteFailure = nil
            sessionSignedIn = false
            remoteShellFolder = nil
            onRemoteChange?()
        } else if sshStartedAt == nil {
            sshStartedAt = Date()
        }
    }

    /// Opens the sidebar's connection once the terminal has signed in: straight after a password is answered, or a few
    /// seconds in when there was no question (a key). A failed one is tried again a couple of times, quietly.
    private func manageRemote() {
        guard let args = sshArguments, let started = sshStartedAt, let host else { return }
        probeShellFolder()
        if let remote, case .failed(let why) = remote.state {
            lastRemoteFailure = why
            remoteDiagnostics.append("failed: " + remote.errorText.suffix(400))
            self.remote = nil
            remoteRetryAt = remoteAttempts < 3 ? Date().addingTimeInterval(5) : nil
            onRemoteChange?()
        }
        guard remote == nil, !hasQuestion else { return }
        let signedIn = rememberedPassword != nil || Date().timeIntervalSince(started) > 3
        guard signedIn, remoteAttempts < 3, Date() >= (remoteRetryAt ?? .distantPast) else { return }
        remoteAttempts += 1
        guard let connection = RemoteConnection(arguments: args, askpassPipe: host.askpassPipeName, post: { [weak host] work in host?.runOnWindowThreadPublic(work) }) else { return }
        connection.onChange = { [weak self] in
            guard let self else { return }
            if connection.state == .ready {
                self.remoteAttempts = 0
                self.sessionSignedIn = true
                // Back in: whatever was lost is found.
                self.clearLost()
            }
            self.onRemoteChange?()
        }
        remote = connection
        connection.start()
        onRemoteChange?()
    }

    /// Every couple of seconds, where the terminal's shell is on the host: the remote shell may say itself (OSC 7), but
    /// most don't.
    private func probeShellFolder() {
        guard let remote, remote.state == .ready, !probingShell, Date() >= nextShellProbe, let session = terminal.sshControlPath else { return }
        probingShell = true
        remote.shellFolder(session: session) { [weak self, weak remote] folder in
            self?.host?.runOnWindowThreadPublic {
                guard let self, let remote, remote === self.remote else { return }
                self.probingShell = false
                self.nextShellProbe = Date().addingTimeInterval(2)
                if let folder, folder != self.remoteShellFolder {
                    self.remoteShellFolder = folder
                    self.onRemoteChange?()
                }
            }
        }
    }

    /// Where the terminal is on the host, when that's known.
    var remoteTerminalFolder: String? { terminal.remoteCwd ?? remoteShellFolder }

    /// Where the sidebar should go on the host: the terminal's folder there, else home.
    var remoteFolder: String? {
        guard let remote, remote.state == .ready else { return nil }
        return remoteTerminalFolder ?? remote.home
    }

    /// Whether a `cd` can be typed into the ssh session: outside full-screen programs, as on the Mac, since its prompt
    /// can't be seen from here.
    var canChangeRemoteFolder: Bool { sshArguments != nil && !terminal.usingAlt && !hasQuestion }

    /// What the sidebar says while there's nothing to list from the host.
    var remoteStatus: String? {
        guard sshArguments != nil, let host = sshHost else { return nil }
        switch remote?.state {
        case .ready: return nil
        case .failed(let why)?: return why
        case .connecting?: return "Connecting to \(host)…"
        case nil:
            guard remoteAttempts >= 3 else { return "Connecting to \(host)…" }
            return "Couldn't connect to \(host) for the sidebar." + (lastRemoteFailure.map { "\n" + $0 } ?? "")
        }
    }

    /// An answer for the sidebar's connection: the remembered password, when that's what it asks for. Anything else (a
    /// one-time code) is asked here, marked as for the sidebar.
    func answerForRemote(_ prompt: String, reply: @escaping (String?) -> Void) {
        remoteDiagnostics.append("asked: " + prompt + (rememberedPassword == nil ? " (nothing remembered)" : ""))
        if Askpass.isPassword(prompt), let password = rememberedPassword {
            password.reveal { reply($0) }
            return
        }
        ask("For the sidebar: " + prompt, reply: reply)
    }

    /// ssh's own question for the terminal: answered with the dropped session's password straight after Reconnect,
    /// else asked here.
    func answerForTerminal(_ prompt: String, reply: @escaping (String?) -> Void) {
        if Askpass.isPassword(prompt), let password = reconnectPassword {
            reconnectedCount += 1
            reconnectPassword = nil
            rememberedPassword = password
            lastAnswerLength = nil
            password.reveal { reply($0) }
            return
        }
        ask(prompt, reply: reply)
    }

    // MARK: - Lost connection

    func terminalSSHExited(_ t: Terminal, status: Int) {
        remoteDiagnostics.append("ssh exited \(status), signed in: \(sessionSignedIn), arguments: \(sshArguments ?? [])")
        let wasReconnecting = reconnecting
        reconnecting = false
        lost?.block = terminal.currentBlock
        // A try at logging back in that didn't work out (it never got as far as signing in): still lost. Reconnect is
        // offered again, on the card if it was up, else on the bar.
        if let lost, wasReconnecting, !sessionSignedIn {
            if let card = lostNotice, !card.isGone { offerReconnect(host: lost.host, title: "Couldn't reconnect to \(lost.host)", card: true) }
            invalidate()
            return
        }
        guard status == 255, sessionSignedIn || wasReconnecting, let args = sshArguments,
              let target = RemoteConnection.connectionArguments(args) else {
            if lost != nil { invalidate() }
            return
        }
        let name = sshHost ?? "the ssh host"
        lost = (name, "ssh " + target.map(Self.powerShellWord).joined(separator: " "), terminal.currentBlock)
        lostFolder = terminal.remoteCwd
        if let password = rememberedPassword { reconnectPassword = password }
        offerReconnect(host: name, title: "Lost connection to \(name)", card: !isOnScreen)
        if !(host?.isFocused ?? false) { flashTaskbarButton(hwnd) }
        invalidate()
    }

    /// The folder the lost session was in, for the card.
    private var lostFolder: String?

    /// In a window that's showing (not minimized), in a tab that's in front.
    private var isOnScreen: Bool {
        guard let host, IsWindowVisible(host.hwnd), !IsIconic(host.hwnd) else { return false }
        return host.isShowing(self)
    }

    /// Reconnect is offered in one place at a time, as on the Mac: on a card in the window's corner when this tab
    /// wasn't on screen as the connection dropped (the bar in it wouldn't be seen; the card can take a password too),
    /// up for ten minutes unless it's dealt with; else, and once the card's gone, on the bar in the terminal.
    private func offerReconnect(host name: String, title: String, card: Bool) {
        lostNotice?.dismiss()
        lostNotice = nil
        noticeReconnect = nil
        if card {
            var rules = NoticeRules.lostConnection(host: name, place: noticePlace, folder: lostFolder)
            rules.title = title
            lostNotice = TerminalWindow.postNotice(rules, about: self,
                                                   button: ("Reconnect", { [weak self] in self?.reconnectFromNotice(host: name) }),
                                                   keepsOpen: true, lifetime: 600)
        }
        invalidate()
    }

    func terminalBlockFinished(_ t: Terminal, block: Block) {
        // A commit, a checkout, an edit: git's state may have changed.
        host?.paneCommandFinished(self)
        // A long command in a tab you're not watching: a card when it's done. Not one an agent ran here (run_in_tab,
        // open_tab): its finishing is that agent's news (Projects tells it), not yours.
        let byAgent = agentSentCommand
        if !block.command.isEmpty { agentSentCommand = false }
        if !isWatched, !byAgent, let card = NoticeRules.commandFinished(command: block.command, duration: block.duration, exitCode: block.exitCode,
                                                              threshold: AppSettings.shared.notifyAfterSeconds, place: noticePlace) {
            TerminalWindow.postNotice(card, about: self)
        }
        // Something else run here since: the bar's question has gone away.
        if let lost, block !== lost.block, terminal.sshControlPath == nil, !reconnecting, !block.command.isEmpty { clearLost() }
    }

    private func clearLost() {
        // Back in (or moved on): the card's question has gone away.
        lostNotice?.dismiss()
        lostNotice = nil
        noticeReconnect = nil
        guard lost != nil || reconnectPassword != nil else { return }
        lost = nil
        lostFolder = nil
        reconnecting = false
        reconnectPassword = nil
        invalidate()
    }

    /// A word for PowerShell, quoted when it needs to be.
    static func powerShellWord(_ word: String) -> String {
        let plain = !word.isEmpty && word.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "@._:=/-+,".unicodeScalars.contains($0) }
        return plain && !word.hasPrefix("@") ? word : "'" + word.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// The bar's Reconnect: ssh again, at the prompt once the shell is at one.
    func reconnect() {
        guard let lost, terminal.sshControlPath == nil, !terminal.usingAlt else { _ = MessageBeep(UINT(bitPattern: -1)); return }
        reconnecting = true
        pendingCommand = lost.command
        invalidate()
    }

    /// The bar's Close: lets go of the kept password; the window closes the tab.
    func dismissLost() { clearLost() }

    /// Not while the card offers Reconnect: one place at a time.
    var showsLostBar: Bool { lost != nil && terminal.sshControlPath == nil && !reconnecting && (lostNotice?.isGone ?? true) }

    enum LostBarButton { case reconnect, close }

    /// Where the bar and its two buttons are: in the terminal's top right corner, as on the Mac.
    func lostBarLayout() -> (box: UIRect, reconnect: UIRect, close: UIRect)? {
        guard showsLostBar, let lost, let area = canvas.terminalArea else { return nil }
        let s = Float(GetDpiForWindow(hwnd)) / 96
        func width(_ text: String, _ semibold: Bool) -> Float {
            let u = Array(text.utf16)
            return sol_canvas_measure_label(canvas.raw, u, Int32(u.count), 12 * s, semibold ? 1 : 0).rounded(.up)
        }
        let reconnectW = width("Reconnect", true) + 12 * s, closeW = width("Close", true) + 12 * s
        let labelW = min(width("Lost connection to \(lost.host)", true), 320 * s)
        let w = min(32 * s + labelW + 8 * s + reconnectW + 4 * s + closeW + 8 * s, area.width - 24 * s), h = 32 * s
        let box = UIRect(x: area.maxX - 12 * s - w, y: area.y + 10 * s, width: w, height: h)
        let close = UIRect(x: box.maxX - 8 * s - closeW, y: box.y + 5 * s, width: closeW, height: h - 10 * s)
        let reconnect = UIRect(x: close.x - 4 * s - reconnectW, y: close.y, width: reconnectW, height: close.height)
        return (box, reconnect, close)
    }

    func lostBarButton(atX x: Float, y: Float) -> LostBarButton? {
        guard let l = lostBarLayout(), l.box.contains(x, y) else { return nil }
        if l.reconnect.contains(x, y) { return .reconnect }
        if l.close.contains(x, y) { return .close }
        return nil
    }

    func lostBarContains(x: Float, y: Float) -> Bool { lostBarLayout()?.box.contains(x, y) ?? false }

    private func drawLostBar() {
        guard let l = lostBarLayout(), let lost else { return }
        let s = Float(GetDpiForWindow(hwnd)) / 96, fg = TerminalPalette.foreground, b = l.box
        sol_canvas_fill_rounded(canvas.raw, b.x, b.y + 2 * s, b.width, b.height, 8 * s, 0x000000, 0.25)
        sol_canvas_fill_rounded(canvas.raw, b.x, b.y, b.width, b.height, 8 * s, TerminalPalette.mix(TerminalPalette.surface, TerminalPalette.chrome, 0.75), 1)
        sol_canvas_stroke_rounded(canvas.raw, b.x + 0.5, b.y + 0.5, b.width - 1, b.height - 1, 8 * s, TerminalPalette.foreground, 0.15, 1)
        sol_canvas_draw_icon(canvas.raw, b.x + 8 * s, b.y, 20 * s, b.height, 0xE7BA, 12 * s, TerminalPalette.ansi[1], 1)
        let text = Array("Lost connection to \(lost.host)".utf16)
        sol_canvas_draw_label(canvas.raw, b.x + 32 * s, b.y, l.reconnect.x - b.x - 40 * s, b.height, text, Int32(text.count), 12 * s, 1, fg, 0.9)
        for (title, r) in [("Reconnect", l.reconnect), ("Close", l.close)] {
            if hoveredLostButton == (title == "Reconnect" ? .reconnect : .close) {
                sol_canvas_fill_rounded(canvas.raw, r.x, r.y, r.width, r.height, 5 * s, fg, 0.08)
            }
            let u = Array(title.utf16)
            sol_canvas_draw_label(canvas.raw, r.x + 6 * s, r.y, r.width - 12 * s, r.height, u, Int32(u.count), 12 * s, 1, TerminalPalette.accent, 1)
        }
    }

    var hoveredLostButton: LostBarButton?

    /// Timed work that doesn't depend on being the pane on screen.
    // MARK: - Coding agents

    /// The coding agent running here and what it's doing (see Core/AgentState.swift), as on the Mac; nil when none.
    private(set) var agent: AgentInfo?
    /// Images pasted into Claude Code, drawn where it lists them (see ImageChips).
    let imageChips = ImageChips()
    /// The shell it runs, when it's one Solanum knows (see Shells).
    var shell: ShellOption?

    // MARK: The chat view (see ChatController)

    /// Claude Code here shown as a chat, and the Chat | Terminal switch over it.
    private(set) lazy var chat = ChatController(pane: self)
    /// The chat's dropdowns (the model, the mode, its right-click menu), opened by the window: under or over `at`.
    var showChatMenu: (_ items: [MenuItem], _ at: UIRect, _ above: Bool) -> Void = { _, _, _ in }
    /// Files picked to attach to a chat message; nil when cancelled.
    var pickFilesForChat: () -> [String]? = { nil }

    // MARK: Claude's code boxes (see Core's CodeBoxFinder)

    /// Code blocks, tables and quotes in Claude's replies on screen, each with a Copy button, as on the Mac.
    private(set) var codeBoxes: [CodeBox] = []
    /// What the last scan looked at (the transcripts and the screen), so an unchanged one isn't done again.
    private var boxScanKey: String?
    private var boxScanning = false
    /// The Copy buttons drawn this frame, by index into `codeBoxes`; the one hovered; the one saying "Copied".
    private var copyButtons: [(rect: UIRect, box: Int, region: UIRect, shown: Bool)] = []
    private var hoverCopyButton: Int?
    /// The box the pointer's over, whose Copy button shows (the others' stay hidden till the pointer comes to them).
    private var hoverBox: Int?
    private var copiedBox: (box: Int, until: Date)?

    /// Re-finds Claude's code blocks, tables and quotes whenever its transcript or the screen has moved on. Skipped while
    /// it's working (the screen churns, and the reply isn't in the transcript yet). Code blocks come from Claude's
    /// transcript, which is only here for Claude on this PC; tables and quotes are found from the screen alone, so over
    /// ssh they still get theirs.
    private func refreshCodeBoxes() {
        let before = codeBoxes.count
        codeBoxes.removeAll { !terminal.stillShows($0) }
        if codeBoxes.count != before { invalidate() }
        guard let agent, agent.kind == .claude, agent.status != .working, !boxScanning, let host else { return }
        boxScanning = true
        let cwd = sshArguments == nil ? terminal.cwd : nil
        let home = ProcessInfo.processInfo.environment["USERPROFILE"] ?? ""
        DispatchQueue.global(qos: .utility).async { [weak self, weak host] in
            let found: (blocks: [String], signature: String) = cwd.map { ClaudeTranscript.codeBlocks(cwd: $0, home: home) } ?? ([], "screen")
            host?.runOnWindowThreadPublic {
                guard let self else { return }
                let t = self.terminal
                let key = "\(found.signature)|\(t.firstAbs)|\(t.lastAbs)|\(t.cols)|\(t.cursorAbs)"
                guard key != self.boxScanKey else { self.boxScanning = false; return }
                self.boxScanKey = key
                // The scan reads the whole scrollback, so it runs on a copy, off the window's thread.
                let lines = t.snapshot()
                LineSnapshot.scanQueue.async { [weak self, weak host] in
                    let boxes = lines.findBoxes(code: found.blocks)
                    host?.runOnWindowThreadPublic {
                        guard let self else { return }
                        self.boxScanning = false
                        self.codeBoxes = boxes.filter { self.terminal.stillShows($0) }
                        self.copiedBox = nil
                        self.invalidate()
                    }
                }
            }
        }
    }

    /// A selection's text: inside a code block or quote, that stretch of the original (no indentation, no line breaks
    /// where the screen wrapped a long line); anywhere else, what's on screen.
    private func selectedText(_ s: TerminalSelection) -> String {
        let o = s.ordered
        if let box = codeBoxes.first(where: { $0.kind != .table && $0.contains(line: o.start.line) && $0.contains(line: o.end.line) }),
           let text = box.sourceText(from: GridPos(line: o.start.line, col: o.start.col), to: GridPos(line: o.end.line, col: o.end.col), columns: terminal.cols) {
            return text
        }
        return s.text(in: terminal)
    }

    /// Copy on a box: the original code, the quote's text, or the table as markdown (and as HTML, so Word, Excel, Teams
    /// and the like paste a real table). "Copied" shows on its button for a moment.
    private func copyBox(_ i: Int) {
        guard codeBoxes.indices.contains(i) else { return }
        let box = codeBoxes[i]
        setClipboard(box.copyText, html: box.html)
        copiedBox = (i, Date().addingTimeInterval(1.5))
        invalidate()
    }

    private var dpiScale: Float { Float(GetDpiForWindow(hwnd)) / 96 }

    private func drawCodeBoxes(top: Int) {
        codeBoxView(boxes: codeBoxes, top: top).drawPanels()
    }

    /// Code boxes and prompt boxes over the terminal: with lines hidden on screen, placed by the row each line is on.
    private func codeBoxView(boxes: [CodeBox], top: Int) -> CodeBoxView {
        var v = CodeBoxView(canvas: canvas, terminal: terminal, boxes: boxes, top: top, scale: dpiScale)
        if !hiddenRanges.isEmpty {
            v.rowOf = { [unowned self] in self.row(ofLine: $0) }
            v.bottom = line(atRow: terminal.rows - 1)
        }
        return v
    }

    /// Prompts sent to Claude Code: in place of the grey it paints behind them, a box in the theme's accent with a
    /// border, as the boxes around code have (see Core's PromptBands).
    private func drawPromptBands(top: Int, renderer: inout TerminalRenderer) {
        // From a little above the screen, so a prompt that starts above it is still known as one.
        renderer.plainBackgrounds = codeBoxView(boxes: [], top: top).drawPromptBands()
    }

    private func drawCopyButtons(top: Int) {
        if let copied = copiedBox, Date() >= copied.until { copiedBox = nil }
        let showing = hoverBox
        copyButtons = codeBoxView(boxes: codeBoxes, top: top)
            .drawButtons(hover: hoverCopyButton, copied: copiedBox?.box, shows: { $0 == showing })
    }

    /// Whether a point is on a Copy button that shows: the pointer becomes a hand there.
    func isOverCopyButton(x: Float, y: Float) -> Bool { copyButtons.contains { $0.shown && $0.rect.contains(x, y) } }

    /// The pointer left the terminal: the Copy button it showed goes.
    func mouseLeftBoxes() {
        _ = chat.mouse(.leave, x: -1, y: -1)
        guard hoverBox != nil || hoverCopyButton != nil else { return }
        hoverBox = nil
        hoverCopyButton = nil
        invalidate()
    }

    // MARK: Corner cards (see CornerNotices and Core's NoticeRules)

    /// The agent working and stopping, for a card once it's stopped a while.
    private var agentWatch = AgentStopWatch()
    /// The lost-connection card, while it's up.
    private weak var lostNotice: CornerNotice?
    /// Reconnect pressed on that card: when, and whether a password has gone from it since.
    private var noticeReconnect: (host: String, at: Date, sent: Bool)?

    /// "Group › Tab", for a card's first line.
    private var noticePlace: String { NoticeRules.place(tab: tabTitle, group: group?.name) }

    private var isWatched: Bool { host?.isWatching(self) ?? false }

    /// An agent that worked at least "Notify after" seconds and then stopped (done, or waiting on you) in a tab you're
    /// not watching gets a card, as a long command does.
    private func checkAgentStopped() {
        let stopped = agent?.status == .done || agent?.status == .waiting
        guard let worked = agentWatch.settled(stillStopped: stopped), let a = agent else { return }
        let threshold = AppSettings.shared.notifyAfterSeconds
        guard threshold > 0, worked >= threshold, !isWatched else { return }
        let onScreen = terminal.currentBlock.flatMap { terminal.agentTurns(in: $0).last }.map { terminal.agentPromptText($0) }
        let waiting = a.status == .waiting, place = noticePlace, name = a.kind.name
        // Your latest prompt and the start of Claude's answer, from its newest transcript for this folder, as on the
        // Mac (read off the window's thread: it can be long); else, over ssh or for another agent, the prompt on screen.
        let cwd = a.kind == .claude && sshArguments == nil ? terminal.cwd : nil
        let home = ProcessInfo.processInfo.environment["USERPROFILE"] ?? ""
        DispatchQueue.global(qos: .utility).async { [weak self, weak host] in
            let exchange = cwd.flatMap { Self.lastClaudeExchange(cwd: $0, home: home) }
            host?.runOnWindowThreadPublic {
                guard let self else { return }
                let prompt = (exchange?.prompt ?? onScreen).map { ClaudeTranscript.summary($0, limit: 80) }
                let reply = exchange?.reply.map { ClaudeTranscript.summary($0) }
                // The agents pill says it, in place of the corner card, when there's one to say it.
                if AgentsRunning.shared.announce(AgentsRunning.Note(status: waiting ? .waiting : .done, prompt: prompt, reply: reply, worked: worked), from: self) {
                    return
                }
                TerminalWindow.postNotice(NoticeRules.agentStopped(agent: name, waiting: waiting, worked: worked, prompt: prompt, place: place, reply: reply),
                                          about: self)
            }
        }
    }

    /// The latest prompt and the start of Claude's answer in the newest Claude Code session started in `cwd`, read from
    /// the end of its transcript (further back only if the prompt isn't in the last stretch).
    private static func lastClaudeExchange(cwd: String, home: String) -> (prompt: String?, reply: String?)? {
        guard let dir = ClaudeTranscript.projectFolder(cwd: cwd, home: home) else { return nil }
        let fm = FileManager.default
        let newest = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".jsonl") }.map { dir + "/" + $0 }
            .max { ((try? fm.attributesOfItem(atPath: $0)[.modificationDate] as? Date) ?? .distantPast) < ((try? fm.attributesOfItem(atPath: $1)[.modificationDate] as? Date) ?? .distantPast) }
        guard let path = newest else { return nil }
        for bytes in [2 << 20, 16 << 20] {
            guard let data = ClaudeTranscript.tail(of: path, bytes: bytes) else { return nil }
            let found = ClaudeTranscript.lastExchange(data)
            if found.prompt != nil || data.count < bytes - 1024 { return found }
        }
        return nil
    }

    /// Reconnect on the lost-connection card: logs back in here without leaving the tab you're in; if the host asks
    /// for a password, the card asks for it.
    private func reconnectFromNotice(host name: String) {
        reconnect()
        guard reconnecting || pendingCommand != nil, let notice = lostNotice else { return }
        notice.hideButton()
        notice.setTitle("Reconnecting to \(name)\u{2026}")
        noticeReconnect = (name, Date(), false)
    }

    /// For five minutes after Reconnect on the card, or until logged in (the card goes then): ssh's password question
    /// is asked in the card too; a wrong password's "try again" asks again.
    private func watchNoticeSecret() {
        guard let watch = noticeReconnect else { return }
        guard let notice = lostNotice, !notice.isGone, Date().timeIntervalSince(watch.at) < 300 else {
            noticeReconnect = nil
            lostNotice?.endSecret()
            return
        }
        if let q = question, q.secret {
            guard !notice.hasSecret else { return }
            notice.setTitle(watch.sent ? "Try again: \(watch.host)" : "Log in to \(watch.host)")
            notice.askSecret(q.prompt) { [weak self] secret in self?.answerFromNotice(secret) }
        } else if notice.hasSecret {
            // Answered in the tab instead, or ssh stopped asking.
            notice.endSecret()
        }
    }

    /// Only into the question the card asked: if that's gone, the password isn't sent anywhere.
    private func answerFromNotice(_ secret: String) {
        guard let watch = noticeReconnect, let notice = lostNotice else { return }
        notice.endSecret()
        guard let q = question, q.secret else {
            notice.setTitle("\(watch.host) stopped asking; open the tab to log in")
            return
        }
        answer(secret)
        noticeReconnect?.sent = true
        notice.setTitle("Logging in to \(watch.host)\u{2026}")
    }
    /// The agent last seen running, and one that exited with an error (shown as failed until another command runs).
    private var runningAgent: AgentKind?
    private var failedAgent: AgentKind?
    private var agentCheckedAt = Date.distantPast

    /// Looks again, at most once a second, at which agent is running and its state. True if what's shown changed.
    private func updateAgent() -> Bool {
        guard Date().timeIntervalSince(agentCheckedAt) >= 1 else { return false }
        agentCheckedAt = Date()
        defer { refreshCodeBoxes() }
        // Something's running (or, without shell integration to say, may be).
        let busy = terminal.currentBlock.map { $0.state == .running } ?? true
        var kind: AgentKind?
        if busy {
            // What was typed (an agent's command, or through npx and the like), else Claude Code's title (also over ssh), else
            // the agent's program running under the shell (an alias for it, a script).
            kind = terminal.currentBlock.flatMap { AgentResume.agent(typed: $0.command) }.flatMap(AgentKind.named)
            let titled = kind == nil ? AgentKind.fromTitle(terminal.title) : nil
            if kind == nil { kind = titled }
            // (Codex's title turns too, as it works: what's running says which it is.)
            if titled != nil, AgentKind.spins(terminal.title), ProcessTree.descendantNames(of: shellProcessID).contains(where: { AgentKind.detect(name: $0, path: "", args: []) == .codex }) { kind = .codex }
            if kind == nil {
                kind = ProcessTree.descendantNames(of: shellProcessID).lazy.compactMap { AgentKind.detect(name: $0, path: "", args: []) }.first
            }
        }
        var next: AgentInfo?
        if let kind {
            runningAgent = kind
            failedAgent = nil
            next = AgentInfo(kind: kind, status: terminal.agentScreenStatus())
            // The command it runs in is Claude Code's session, whatever it's called (an alias, a script), as on the Mac.
            if ChatController.agents.contains(kind), let b = terminal.currentBlock, b.state == .running, !b.runsAgent { b.runsAgent = true }
        } else {
            if let r = runningAgent {
                runningAgent = nil
                if terminal.blocks.last(where: { $0.state == .finished })?.failed == true { failedAgent = r }
            }
            if busy && terminal.currentBlock != nil { failedAgent = nil }
            if let f = failedAgent { next = AgentInfo(kind: f, status: .failed) }
        }
        guard next != agent else { return false }
        agentWatch.update(working: next?.status == .working)
        let old = agent
        agent = next
        Projects.agentChanged(self, from: old)
        return true
    }

    /// Ten times a second or so, from the window's timer. True when something the tab shows has changed.
    @discardableResult
    func tick() -> Bool {
        let agentChanged = updateAgent()
        chat.update()
        tickWork()
        tickPromptChanges()
        checkAgentStopped()
        watchNoticeSecret()
        // An image Claude Code hasn't finished writing yet: look again.
        // "Copied" on a code box's button has had its moment.
        let copiedDone = copiedBox.map { Date() >= $0.until } ?? false
        return agentChanged || imageChips.wantsRetry || copiedDone
    }

    /// Once a second while Claude Code runs here on this PC: its session's prompts, and what each changed.
    private func tickPromptChanges() {
        guard agent?.kind == .claude, sshArguments == nil, AppSettings.shared.filesChangedPill,
              Date().timeIntervalSince(promptChangesTickedAt) >= 1 else { return }
        promptChangesTickedAt = Date()
        if promptChanges.onChange == nil {
            promptChanges.post = { [weak host] work in host?.runOnWindowThreadPublic(work) }
            promptChanges.onChange = { [weak self] in
                guard let self else { return }
                self.host?.promptChangesChanged(self)
            }
        }
        promptChanges.tick(session: ClaudeImages.session(under: shellProcessID), cwd: terminal.cwd, working: agent?.status == .working)
    }

    private func tickWork() {
        manageRemote()
        // The card offering Reconnect has gone (closed, timed out, or clicked through to here): the bar takes over.
        if lost != nil, let card = lostNotice, card.isGone {
            lostNotice = nil
            noticeReconnect = nil
            invalidate()
        }
        // A command on the ssh host has finished once its prompt is back and the output has stopped.
        if terminal.sshControlPath != nil, Date().timeIntervalSince(lastOutputAt) > 0.3, terminal.remoteOutputQuiet() { invalidate() }
        if let command = pendingCommand, atPrompt {
            pendingCommand = nil
            write(Array((command + "\r").utf8))
        }
        // Should the cursor never get there (the box closed, say), what's waiting still goes.
        if let deadline = selectionDeleteDeadline, Date() > deadline { endDeletingSelection() }
        checkChatPaste()
        reanchorIfSettled()
        followIfSwitched()
    }

    func draw(cursorShown: Bool = true, style: Int = 6) {
        drawnForTest = Date()
        if let a = awaitedForTest, a.drawn == nil, terminal.screen.contains(where: { $0.text().contains(a.text) }) { awaitedForTest!.drawn = drawnForTest }
        if chat.shown, let area = host?.area(for: self) {
            return chat.draw(on: canvas, in: area, scale: dpiScale, focused: focused)
        }
        var renderer = TerminalRenderer(canvas: canvas, terminal: terminal)
        renderer.scrollOffset = scrollOffset
        renderer.selection = selection
        renderer.findMatches = findBar?.cells ?? [:]
        updateHidden()
        if !hiddenRanges.isEmpty {
            renderer.lineAtRow = { [unowned self] in self.line(atRow: $0) }
            renderer.cursorRow = row(ofLine: terminal.cursorAbs)
            renderer.scrollRange = maxScroll
        }
        renderer.focused = focused
        renderer.cursorShown = cursorShown
        renderer.cursorStyle = style
        let dpiScale = Float(GetDpiForWindow(hwnd)) / 96
        if (agent ?? agentForTest) != nil && !terminal.usingAlt {
            imageChips.layout(terminal: terminal, top: overlayTop, canvas: canvas, shell: shellProcessID, scale: dpiScale,
                              lineAt: { [unowned self] in self.line(atRow: $0) }, rowOf: { [unowned self] in self.row(ofLine: $0) })
            renderer.hiddenText = imageChips.hidden
        } else {
            imageChips.clear()
        }
        // Claude's code boxes count rows up from the bottom of the screen, which holds below any output collapsed in view;
        // with some in view they wait until it's expanded or scrolled away, rather than be drawn on the wrong rows.
        let screenTop = overlayTop
        promptChips = []
        textTopsForTest = []
        func content() {
            drawCodeBoxes(top: screenTop)
            if agent != nil && !terminal.usingAlt { drawPromptBands(top: screenTop, renderer: &renderer) }
            // Where the text is drawn, as the renderer has it (for the window test).
            textTopsForTest.append(renderer.canvas.contentY)
            renderer.drawContents()
            drawCopyButtons(top: screenTop)
            drawCollapsedChips()
            drawPromptChangeChips(top: screenTop)
            drawBlockButtons()
        }
        let lifts = imageChips.lifts
        if lifts.isEmpty {
            content()
        } else {
            // Thumbnails grown taller than their blank rows: the text above each is drawn that much higher (the
            // terminal's area moved up for that part, clipped to it).
            // Text moved up past the terminal's top goes out of sight there, not over the tab bar above it.
            let area = canvas.terminalArea ?? UIRect(x: -100_000, y: -100_000, width: 200_000, height: 200_000)
            sol_canvas_push_clip(canvas.raw, area.x, area.y, area.width, area.height)
            defer { sol_canvas_pop_clip(canvas.raw) }
            for seg in ImageTokens.segments(lifts) {
                let shift = Float(seg.shift)
                let top = seg.from.isFinite ? Float(seg.from) : -100_000, bottom = seg.to.isFinite ? Float(seg.to) : 100_000
                sol_canvas_push_clip(canvas.raw, -100_000, top - shift, 200_000, bottom - top)
                liftShift = shift
                content()
                liftShift = 0
                sol_canvas_pop_clip(canvas.raw)
            }
            _ = canvas  // the area back where it was
        }
        imageChips.draw(on: canvas, scale: dpiScale)
        // The link under the pointer, while Ctrl's held.
        if let h = hoveredLink {
            let m = canvas.metrics
            if let row = row(ofLine: h.line), row >= 0 && row < terminal.rows {
                sol_canvas_fill_rect(canvas.raw, canvas.contentX + Float(h.start) * m.cellWidth, canvas.contentY + Float(row + 1) * m.cellHeight - max(m.lineThickness, 1),
                                     Float(h.end - h.start + 1) * m.cellWidth, max(m.lineThickness, 1), TerminalPalette.accent, 1)
            }
        }
        drawSelectedStop()
        drawSelectionBar()
        drawLostBar()
        drawQuestion()
        if let findBar, let area = canvas.terminalArea { findBar.bar.draw(on: canvas, in: area, scale: Float(GetDpiForWindow(hwnd)) / 96) }
    }

    // MARK: - Find (Ctrl+F), as the Mac's ⌘F, with VS Code's toggles

    private(set) var findBar: TerminalFindBar?
    /// The find bar has the keyboard.
    var findFocused: Bool { findBar?.bar.focused == true }
    /// Opens the scope's menu under a rectangle (the window's menus).
    var showFindScopeMenu: (_ items: [MenuItem], _ under: UIRect) -> Void = { _, _ in }

    /// Ctrl+F: the bar, its text selected to type over; again, back to it.
    func showFind() {
        if findBar == nil {
            findBar = TerminalFindBar()
            runFind()
        }
        findBar?.bar.focused = true
        findBar?.bar.selectAll()
        invalidate()
    }

    func closeFind() {
        findBar = nil
        invalidate()
    }

    /// Searches again, from the last match at or above the bottom of what's showing, and shows it.
    func runFind() {
        guard let findBar else { return }
        findBar.search(terminal, bottomLine: line(atRow: terminal.rows - 1) ?? terminal.lastAbs)
        revealFindMatch()
        invalidate()
    }

    func stepFind(_ d: Int) {
        guard let findBar else { return }
        if findBar.matches.isEmpty && !findBar.bar.field.text.isEmpty {
            findBar.search(terminal, bottomLine: line(atRow: terminal.rows - 1) ?? terminal.lastAbs)
        } else {
            findBar.step(d)
        }
        revealFindMatch()
        invalidate()
    }

    /// The current match in view: scrolled so it's in the middle, when it isn't showing.
    private func revealFindMatch() {
        guard let line = findBar?.currentLine else { return }
        // A match in collapsed output: that output opens, as on the Mac.
        if let b = terminal.blocks.first(where: { b in b.collapsed && b.outputLine.map { $0 <= line } == true && (b.endLine ?? -1) >= line }) {
            b.collapsed = false
            updateHidden()
        }
        reveal(line: line, context: terminal.rows / 2)
    }

    /// A key while the bar has the keyboard; nil for those that go on as usual (the app's Ctrl keys).
    func findKey(_ key: Int32, shift: Bool, ctrl: Bool) -> Bool? {
        guard let findBar else { return nil }
        switch findBar.bar.key(key, shift: shift, ctrl: ctrl, paste: { clipboardText() }, copy: { setClipboard($0) }) {
        case .handled: invalidate()
        case .changed: runFind()
        case .step(let d): stepFind(d)
        case .close: closeFind()
        case .pass: return ctrl ? nil : false
        }
        return true
    }

    func findTyped(_ unit: UInt16) {
        guard let findBar, unit >= 0x20, unit != 0x7F, let scalar = Unicode.Scalar(unit) else { return }
        findBar.bar.type(String(Character(scalar)))
        runFind()
    }

    /// Alt+C, W or R with the bar open: a toggle flipped, and the search again.
    func findAltKey(_ key: Int32) -> Bool {
        guard findBar != nil, FindBar.flip(key) else { return false }
        runFind()
        return true
    }

    /// The pointer over the bar: true when it's taken. A press elsewhere in the terminal gives it the keyboard back.
    /// The part of the find bar under the pointer, if it's on the bar (for the pointer's look).
    func findPart(atX x: Float, y: Float) -> FindBar.Part? { findBar?.bar.part(atX: x, y: y) }

    func findMouse(_ message: UINT, x: Float, y: Float) -> Bool {
        guard let findBar else { return false }
        let bar = findBar.bar
        // Selecting in the field by dragging, wherever the pointer goes meanwhile.
        if message == Win.WM_MOUSEMOVE, bar.drag(x: x) { invalidate(); return true }
        if message == Win.WM_LBUTTONUP { bar.releaseMouse() }
        let part = bar.part(atX: x, y: y)
        if part != bar.hovered { bar.hovered = part; invalidate() }
        guard let part else {
            if message == Win.WM_LBUTTONDOWN && bar.focused { bar.focused = false; invalidate() }
            return false
        }
        if message == Win.WM_LBUTTONDOWN || message == Win.WM_LBUTTONDBLCLK {
            bar.press(part, x: x, y: y, shift: GetKeyState(Win.VK_SHIFT) < 0)
            invalidate()
        }
        if message == Win.WM_LBUTTONUP {
            switch bar.release(part) {
            case .changed: runFind()
            case .step(let d): stepFind(d)
            case .close: closeFind()
            case .scope:
                if let r = bar.rect(.scope) {
                    let items = SearchScope.allCases.map { scope in
                        MenuItem(title: scope.title, isChecked: scope == bar.scope) { [weak self, weak bar] in
                            bar?.scope = scope
                            bar?.focused = true
                            self?.runFind()
                        }
                    }
                    showFindScopeMenu(items, r)
                }
            case .none: break
            }
        }
        return true
    }

    /// What's drawn over the terminal (the lost connection bar, ssh's question), on another canvas: for snapshots.
    func drawOverlays(on target: Canvas) {
        drawTarget = target
        defer { drawTarget = nil }
        drawSelectedStop()
        drawLostBar()
        drawQuestion()
    }

    /// ssh's question, in a box along the bottom of the terminal, with a lock for a secret.
    private func drawQuestion() {
        guard let current = question, let area = canvas.terminalArea else { return }
        let s = Float(GetDpiForWindow(hwnd)) / 96, fg = TerminalPalette.foreground
        let box = UIRect(x: area.x + 16 * s, y: area.maxY - 64 * s, width: max(area.width - 32 * s, 200 * s), height: 48 * s)
        sol_canvas_fill_rounded(canvas.raw, box.x, box.y + 2 * s, box.width, box.height, 10 * s, 0x000000, 0.25)
        sol_canvas_fill_rounded(canvas.raw, box.x, box.y, box.width, box.height, 10 * s, TerminalPalette.mix(TerminalPalette.surface, TerminalPalette.chrome, 0.75), 1)
        sol_canvas_stroke_rounded(canvas.raw, box.x + 0.5, box.y + 0.5, box.width - 1, box.height - 1, 10 * s, TerminalPalette.accent, 0.8, 1)
        sol_canvas_draw_icon(canvas.raw, box.x + 10 * s, box.y, 24 * s, box.height, current.secret ? 0xE72E : 0xE897, 13 * s, TerminalPalette.accent, 1)
        let prompt = Array(current.prompt.utf16)
        let promptWidth = min(sol_canvas_measure_label(canvas.raw, prompt, Int32(prompt.count), 12.5 * s, 0), box.width * 0.55)
        sol_canvas_draw_label(canvas.raw, box.x + 40 * s, box.y, promptWidth + 2, box.height, prompt, Int32(prompt.count), 12.5 * s, 0, fg, 0.8)
        let fieldX = box.x + 48 * s + promptWidth, field = UIRect(x: fieldX, y: box.y + 9 * s, width: box.maxX - 12 * s - fieldX, height: 30 * s)
        sol_canvas_fill_rounded(canvas.raw, field.x, field.y, field.width, field.height, 5 * s, TerminalPalette.mix(0x000000, TerminalPalette.background, 0.3), 1)
        let shown = current.secret ? String(repeating: "•", count: current.field.text.count) : current.field.text
        let caretText = current.secret ? String(repeating: "•", count: current.field.caret) : current.field.beforeCaret
        let units = Array(shown.utf16), before = Array(caretText.utf16)
        sol_canvas_draw_label(canvas.raw, field.x + 8 * s, field.y, field.width - 16 * s, field.height, units, Int32(units.count), 13 * s, 0, fg, 1)
        let caretX = field.x + 8 * s + sol_canvas_measure_label(canvas.raw, before, Int32(before.count), 13 * s, 0)
        sol_canvas_fill_rect(canvas.raw, caretX.rounded(), field.y + 7 * s, max(s.rounded(), 1), field.height - 14 * s, TerminalPalette.accent, 1)
    }

    // MARK: - Output

    /// On the reading thread.
    private func receive(_ bytes: UnsafeBufferPointer<UInt8>, window: UInt, id: UInt) {
        while true {
            inboxLock.lock()
            if inbox.count < Self.inboxLimit { break }
            inboxLock.unlock()
            Thread.sleep(forTimeInterval: 0.002)
        }
        inbox.append(contentsOf: bytes)
        let post = !outputPosted
        outputPosted = true
        inboxLock.unlock()
        if post { PostMessageW(HWND(bitPattern: window), Win.WM_OUTPUT, WPARAM(id), 0) }
    }

    /// For tests: text as the reading thread hands it over (called off the window's thread).
    func receiveForTest(_ text: String) {
        let window = UInt(bitPattern: hwnd)
        Array(text.utf8).withUnsafeBufferPointer { receive($0, window: window, id: id) }
    }
    /// For tests: when this was last drawn, and a piece of text looked for on its screen: when it was first drawn there.
    private(set) var drawnForTest = Date.distantPast
    var awaitedForTest: (text: String, drawn: Date?)?

    func drainOutput() {
        inboxLock.lock()
        let bytes = inbox
        inbox = []
        outputPosted = false
        inboxLock.unlock()
        bytes.withUnsafeBufferPointer { terminal.feed($0) }
        lastOutputAt = Date()
        awaitingCursorEcho = false
        runPendingClick()
        if scrollOffset > 0 { scrollOffset += terminal.scrollbackPushes }
        terminal.scrollbackPushes = 0
        updateHidden()
        scrollOffset = min(scrollOffset, maxScroll)
        guard !terminal.syncOutput else { return }
        host?.panePrinted(self)
    }

    private func invalidate() { host?.paneChanged(self) }

    /// Once the window has stopped changing size and the console has redrawn (see `PowerShellIntegration.reanchorKey`).
    func reanchorIfSettled() {
        guard let last = lastResize, Date().timeIntervalSince(last) > 0.25 else { return }
        lastResize = nil
        if terminal.currentBlock?.state == .prompt { pty?.write(PowerShellIntegration.reanchorKey) }
    }

    // MARK: - Keyboard

    private func isDown(_ key: Int32) -> Bool { GetKeyState(key) < 0 }

    /// Keys that don't type a character. True if it's dealt with, and shouldn't go on to become one.
    func keyDown(_ key: Int32) -> Bool {
        keyDown(key, shift: isDown(Win.VK_SHIFT), ctrl: isDown(Win.VK_CONTROL), alt: isDown(Win.VK_MENU))
    }

    /// A picture on the clipboard (a screenshot, an image copied from a page) and no text with it.
    private static var clipboardHasOnlyImage: Bool {
        let image = IsClipboardFormatAvailable(Win.CF_DIB) || IsClipboardFormatAvailable(2) || IsClipboardFormatAvailable(17)
            || IsClipboardFormatAvailable(RegisterClipboardFormatW(wide("PNG")))
        return image && !IsClipboardFormatAvailable(13)
    }

    func keyDown(_ key: Int32, shift: Bool, ctrl: Bool, alt: Bool) -> Bool {
        // Not Shift, Ctrl, Alt or the Windows key alone: a shortcut going through (Ctrl+` to a worker, say) writes nothing
        // here, and what's been typed since its agent stopped holds back the reports waiting for it.
        if !(0x10...0x12).contains(key), key != 0x5B, key != 0x5C { lastKeyAt = Date() }
        if key == Win.VK_F4 && alt { return false }
        // The chat's box has the keyboard while it shows; what it doesn't take never reaches Claude Code's screen.
        if chat.shown { return chat.key(key, shift: shift, ctrl: ctrl, alt: alt) }

        // Plain Ctrl+C, V and X act on the clipboard where that can't take anything from the program.
        if ctrl && !shift && !alt {
            switch key {
            case 0x41:
                // Ctrl+A selects just what's being typed (Claude Code's box, a shell's command line, here or on an ssh
                // host), never the whole conversation; typing or Backspace then replaces it. Elsewhere it's the program's.
                guard let text = editableInput(), !text.isEmpty else { break }
                showInputSelection(text, anchor: 0, head: text.stops.count - 1)
                return true
            case 0x43:
                // With nothing selected it's the program's interrupt. Copying clears the selection, so a second one is too.
                guard let chosen = selection, !chosen.isEmpty else { break }
                copySelection()
                selection = nil
                invalidate()
                return true
            case 0x56:
                // An image on the clipboard goes to a coding agent the way it takes one: on Windows Claude Code reads it
                // off the clipboard on Alt+V (Ctrl+V only ever brings it text), so that's what it's sent, as on the Mac
                // where Ctrl+V does it.
                if (agent != nil || agentInputActive) && Self.clipboardHasOnlyImage {
                    typed(0x76, meta: true)
                    return true
                }
                // Full-screen programs have their own use for it (vim's block selection, nano's page down). Ctrl+Shift+V
                // still pastes there.
                if terminal.usingAlt { break }
                paste()
                return true
            case 0x58:
                if let chosen = selection, !chosen.isEmpty, replaceSelectedInput(with: []) {
                    setClipboard(selectedText(chosen))
                    return true
                }
            default: break
            }
        }

        // Ctrl+Shift is what's left for the app: on its own, Ctrl+C and Ctrl+V belong to the shell.
        if ctrl && shift && !alt {
            switch key {
            case 0x43:
                // A selection, or with none the picked (or last) command or prompt, as the Mac's Shift-Command-C.
                if let chosen = selection, !chosen.isEmpty { copySelection() } else { copyStopCommand() }
                return true
            case 0x56:
                paste()
                return true
            case 0x58:
                cutSelection()
                return true
            default: break
            }
        }
        if shift && !ctrl && !alt {
            switch key {
            case Win.VK_INSERT:
                paste()
                return true
            case Win.VK_PRIOR, Win.VK_NEXT:
                guard !terminal.usingAlt else { break }
                scroll(by: (key == Win.VK_PRIOR ? 1 : -1) * max(terminal.rows - 1, 1))
                return true
            default: break
            }
        }

        // Ctrl+Up and Down step through commands and prompts, Ctrl+Alt+C copies one with its output and Ctrl+Alt+R runs it
        // again, as the Mac's Command-Up and Down, Option-Command-C and R. Full-screen programs keep them.
        if ctrl && !shift && !alt && (key == Win.VK_UP || key == Win.VK_DOWN) && !terminal.usingAlt {
            if key == Win.VK_UP { selectPreviousStop() } else { selectNextStop() }
            return true
        }
        if ctrl && alt && !shift && key == 0x43 { if pickedBlocks.count > 1 { copyPicked() } else { copyStopWithOutput() }; return true }
        if ctrl && alt && !shift && key == 0x52 { rerunStop(); return true }
        // Esc puts away a picked command (or several) first.
        if key == Win.VK_ESCAPE && !ctrl && !alt && (selectedStop != nil || !pickedBlocks.isEmpty) {
            selectedStop = nil
            pickedBlocks = []
            invalidate()
            return true
        }

        // Shift and the arrows select in what's being typed, as in a text field: Ctrl a word at a time, Home and End to
        // its ends. Elsewhere (output, a full-screen program) the keys go to the program as ever.
        if shift && !alt, [Win.VK_LEFT, Win.VK_RIGHT, Win.VK_UP, Win.VK_DOWN, Win.VK_HOME, Win.VK_END].contains(key),
           !(ctrl && (key == Win.VK_UP || key == Win.VK_DOWN)), selectInput(key: key, word: ctrl) {
            return true
        }
        // Left or Right with text selected there: to its start or end, and it's let go. Up and Down just let it go.
        if !shift && !alt && !ctrl, [Win.VK_LEFT, Win.VK_RIGHT, Win.VK_UP, Win.VK_DOWN].contains(key), collapseInputSelection(key: key) {
            return true
        }
        // Backspace or Delete takes out text selected in the line being typed, whatever else is held.
        if (key == Win.VK_BACK || key == Win.VK_DELETE) && selection != nil && replaceSelectedInput(with: []) { return true }
        // PSReadLine undoes on Ctrl+Z itself. Claude Code's undo is Ctrl+_.
        if key == 0x5A && ctrl && !shift && !alt && agentInputActive {
            input([0x1F])
            return true
        }

        let mod = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0)
        func csi(_ s: String) -> String { "\u{1b}[" + s }
        func letter(_ c: String) -> String {
            if mod > 1 { return csi("1;\(mod)\(c)") }
            return terminal.appCursorKeys ? "\u{1b}O" + c : csi(c)
        }
        func tilde(_ n: Int) -> String { mod > 1 ? csi("\(n);\(mod)~") : csi("\(n)~") }
        func function(_ c: String) -> String { mod > 1 ? csi("1;\(mod)\(c)") : "\u{1b}O" + c }

        var out: String?
        switch key {
        case Win.VK_UP: out = letter("A")
        case Win.VK_DOWN: out = letter("B")
        case Win.VK_RIGHT: out = letter("C")
        case Win.VK_LEFT: out = letter("D")
        case Win.VK_HOME: out = letter("H")
        case Win.VK_END: out = letter("F")
        case Win.VK_INSERT: out = tilde(2)
        case Win.VK_DELETE: out = tilde(3)
        case Win.VK_PRIOR: out = tilde(5)
        case Win.VK_NEXT: out = tilde(6)
        case Win.VK_BACK: out = alt ? "\u{1b}\u{7f}" : (ctrl ? "\u{08}" : "\u{7f}")
        case Win.VK_RETURN:
            // Shift+Enter: a new line instead of sending, in Claude Code (as on the Mac) and at a shell's prompt alike. Both
            // take a line feed (Ctrl+J) for it; a plain Enter sends. Full-screen programs get Enter as ever.
            if shift && !alt && !ctrl && !terminal.usingAlt {
                out = "\n"
            } else {
                out = alt ? "\u{1b}\r" : "\r"
            }
        case Win.VK_ESCAPE: out = "\u{1b}"
        case Win.VK_TAB:
            if ctrl { return false }
            out = shift ? csi("Z") : "\t"
        case Win.VK_SPACE:
            if ctrl { out = alt ? "\u{1b}\u{00}" : "\u{00}" }
        case Win.VK_F1...Win.VK_F12:
            let table = ["P", "Q", "R", "S", "15", "17", "18", "19", "20", "21", "23", "24"]
            let code = table[Int(key - Win.VK_F1)]
            out = key < Win.VK_F1 + 4 ? function(code) : tilde(Int(code)!)
        default: break
        }
        guard let out else { return false }
        input(Array(out.utf8))
        return true
    }

    /// A character from the keyboard or an input method, which arrives in UTF-16 units.
    func typed(_ unit: UInt16, meta: Bool) {
        lastKeyAt = Date()
        if chat.shown {
            if !meta { chat.typed(unit) }
            return
        }
        if UTF16.isLeadSurrogate(unit) {
            pendingSurrogate = unit
            return
        }
        var units = [unit]
        if let lead = pendingSurrogate, UTF16.isTrailSurrogate(unit) { units = [lead, unit] }
        pendingSurrogate = nil
        // Anything that prints replaces a selection, space included. Control characters go through as usual.
        let prints = !meta && unit >= 0x20 && unit != 0x7F
        input((meta ? [0x1B] : []) + Array(String(decoding: units, as: UTF16.self).utf8), replacesSelection: prints)
    }

    // MARK: - Selecting what's being typed from the keyboard

    /// A selection made with Shift and the arrows: its stops (see Core's InputText) and the selection it made, so the
    /// next press carries on from it while it's still the one showing.
    private var keySelection: (anchor: Int, head: Int, made: TerminalSelection?)?

    /// A shell's command line being typed: this PC's at its prompt, or an ssh host's (nothing running there).
    private func shellRun() -> (start: Int, col: Int, last: Int, index: (Int, Int) -> Int)? {
        guard let b = terminal.currentBlock else { return nil }
        if b.state == .prompt, let start = b.commandLine { return terminal.commandRun(line: start, col: b.commandCol) }
        // Claude Code's box isn't a shell's command line, though its ❯ looks like a prompt.
        guard agent == nil, !agentInputActive else { return nil }
        return terminal.hostCommandRun()
    }

    /// The text being typed, wherever the cursor is in it: Claude Code's input box, or a shell's command line (here or
    /// on an ssh host). Nil in a full-screen program, one that takes the mouse, or output.
    private func editableInput() -> InputText? {
        guard !terminal.usingAlt, terminal.mouseMode == .none, let b = terminal.currentBlock else { return nil }
        if b.state == .running, let rows = terminal.agentInputRows(b), rows.contains(terminal.cursorAbs) {
            return terminal.agentInputText(rows)
        }
        guard let run = shellRun() else { return nil }
        return terminal.commandText(start: run.start, col: run.col, last: run.last)
    }

    /// Shift and an arrow: starts a selection at the cursor or moves the end of the one going. False when the cursor
    /// isn't in text being typed.
    private func selectInput(key: Int32, word: Bool) -> Bool {
        guard let text = editableInput(), !text.isEmpty else { return false }
        var anchor = text.index(of: GridPos(line: terminal.cursorAbs, col: terminal.cursorX)), head = anchor
        if let k = keySelection, let made = k.made, made == selection, k.anchor < text.stops.count, k.head < text.stops.count {
            anchor = k.anchor
            head = k.head
        } else if let s = selection, !s.isEmpty {
            // One made with the mouse in the text: carried on from its end.
            let (start, end) = s.ordered
            let a = GridPos(line: start.line, col: start.col), b = GridPos(line: end.line, col: end.col)
            if a >= text.stops[0], b <= text.stops[text.stops.count - 1] {
                anchor = text.index(of: a)
                head = text.index(of: b)
            }
        }
        switch key {
        case Win.VK_LEFT: head = word ? text.wordLeft(head) : text.left(head)
        case Win.VK_RIGHT: head = word ? text.wordRight(head) : text.right(head)
        case Win.VK_HOME: head = word ? 0 : text.lineStart(head)
        case Win.VK_END: head = word ? text.stops.count - 1 : text.lineEnd(head)
        case Win.VK_UP: head = text.vertical(head, by: -1)
        default: head = text.vertical(head, by: 1)
        }
        showInputSelection(text, anchor: anchor, head: head)
        return true
    }

    private func showInputSelection(_ text: InputText, anchor: Int, head: Int) {
        let lo = min(anchor, head), hi = max(anchor, head)
        if lo < hi {
            // The selection's end is exclusive here: the stop after the last character, as a mouse selection's is.
            let a = text.stops[lo], b = text.stops[hi]
            selection = anchor <= head ? TerminalSelection(anchor: (a.line, a.col), head: (b.line, b.col))
                                       : TerminalSelection(anchor: (b.line, b.col), head: (a.line, a.col))
        } else {
            selection = nil
        }
        selecting = false
        keySelection = (anchor, head, selection)
        selectedStop = nil
        scrollOffset = 0
        host?.restartBlink()
        invalidate()
    }

    /// Left or Right with text selected in what's being typed: the cursor goes to the selection's start or end, and it's
    /// let go, as in a text field. False when the selection isn't in the text being typed.
    private func collapseInputSelection(key: Int32) -> Bool {
        guard let s = selection, !s.isEmpty, let text = editableInput(), !text.isEmpty else { return false }
        let (start, end) = s.ordered
        let a = GridPos(line: start.line, col: start.col), b = GridPos(line: end.line, col: end.col)
        guard a >= text.stops[0], b <= text.stops[text.stops.count - 1] else { return false }
        selection = nil
        keySelection = nil
        invalidate()
        guard key == Win.VK_LEFT || key == Win.VK_RIGHT else { return false }
        let to = key == Win.VK_LEFT ? a : b
        placeCursor(line: to.line, col: to.col)
        return true
    }

    /// Input from the person: shows the live screen again, as typing does in any terminal.
    private func input(_ bytes: [UInt8], replacesSelection: Bool = false) {
        scrollOffset = 0
        selectedStop = nil
        host?.restartBlink()
        invalidate()
        if afterSelectionDeleted != nil {
            // Keys typed while a selection is still going follow it, in order.
            afterSelectionDeleted?.append(bytes)
        } else if !replacesSelection || !replaceSelectedInput(with: bytes) {
            selection = nil
            write(bytes)
        }
    }

    private func write(_ bytes: [UInt8]) {
        // In an ssh session, Enter at the host's prompt marks a command there (Terminal.remoteEnterPressed), so its
        // command line can be clicked into and selected. Not while an agent runs: its box isn't a shell's prompt.
        if terminal.sshControlPath != nil, agent == nil {
            if bytes == [13] {
                // A sudo -i (or su) entered: once that shell's prompt is up, Follow This Shell's Folder.
                if Self.switchesUser(terminal.cursorLineText) { followAfterSwitch = Date() }
                terminal.remoteEnterPressed()
            } else {
                terminal.remoteKeyPressed()
            }
        }
        let encoded = terminal.win32InputMode ? Win32Input.encode(bytes) : bytes
        // A big paste goes in pieces, so Windows 10's console host takes it all.
        if encoded.count > 512 { pty?.writePaced(encoded) } else { pty?.write(encoded) }
    }

    private func send(_ text: String) { pty?.write(Array(text.utf8)) }

    // MARK: - Projects (ProjectsWindows.swift)

    /// Names this pane to Solanum's MCP server, through SOLANUM_PANE_ID in its shell; kept across restarts, so the tabs
    /// its agent opened, and its project, still know it.
    let paneID: String
    /// When a key was last typed here: Projects won't paste a report into a prompt being written.
    private(set) var lastKeyAt = Date.distantPast
    /// An agent typed the command now running (run_in_tab, open_tab): no corner card when it finishes.
    var agentSentCommand = false
    /// The command an agent sent here last (open_tab, run_in_tab) and when: what's running, whatever the screen shows
    /// (AgentHold.tabCommand).
    var sentCommand: (command: String, at: Date)?

    /// Keys sent as if typed (Return, arrows, a command), whether or not the tab is showing.
    func sendKeys(_ text: String) { write(Array(text.utf8)) }

    /// Text pasted as Ctrl+V would (bracketed for an agent), whether or not the tab is showing.
    func sendPaste(_ raw: String) {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r").replacingOccurrences(of: "\u{1b}", with: "")
        let bracketed = terminal.bracketedPaste || agent != nil
        write(Array((bracketed ? "\u{1b}[200~" + text + "\u{1b}[201~" : text).utf8))
    }

    /// Looks again at the agent running here: at most once a second, or `now` (stopping it, where what was so a second ago
    /// would be one Esc too many).
    func refreshAgent(now: Bool = false) {
        if now { agentCheckedAt = .distantPast }
        _ = updateAgent()
    }

    // MARK: - A shell as someone else on the host (sudo -i -u), as on the Mac

    /// The line Follow This Shell's Folder types: from then on, each prompt of that shell (bash) reports its folder
    /// (OSC 7) and its user and home, so Solanum knows whose shell it is. A leading space keeps it out of its history.
    static let followLine = #" PROMPT_COMMAND='printf "\033]7;file://%s%s\007\033]1337;SolanumUser=%s:%s\007" "${HOSTNAME:-$(hostname)}" "$PWD" "${USER:-$(id -un)}" "$HOME"'"${PROMPT_COMMAND:+;$PROMPT_COMMAND}""#

    /// `followLine`, then a printf that moves back up over the lines the prompt and the echoed command took and clears
    /// from there, so the next prompt comes up where this one was.
    static func followCommand(promptWidth: Int, columns: Int) -> String {
        var lines = 1, text = ""
        for _ in 0..<3 {
            text = followLine + "; printf '\\033[\(lines)A\\033[J'"
            lines = max(1, (promptWidth + text.count - 1) / max(columns, 1) + 1)
        }
        return text
    }

    /// Commands at the host's prompt that start a shell as someone else: sudo -i / -s / su, su.
    private static let switchesUserPattern = try! NSRegularExpression(pattern:
        #"(^|[\s;&|])(sudo\s+((-u\s+\S+|-\S+)\s+)*?(-[a-zA-Z]*[is][a-zA-Z]*\b|su\b|(bash|sh|zsh)\b)|su(\s+-|\s+-l|\s+--login)?(\s+[A-Za-z_][\w.-]*)?\s*$)"#)

    static func switchesUser(_ command: String) -> Bool {
        switchesUserPattern.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) != nil
    }

    /// Follow This Shell's Folder (in the palette): the shell on the host reports whose it is from its next prompt.
    @discardableResult
    func followShellFolder() -> Bool {
        guard remote != nil || terminal.sshControlPath != nil, !terminal.usingAlt else { return false }
        send("\u{15}" + Self.followCommand(promptWidth: terminal.cursorX, columns: terminal.cols) + "\r")
        return true
    }

    /// When a sudo -i was entered, until its shell's prompt is up (two minutes at most).
    private var followAfterSwitch: Date?

    private func followIfSwitched() {
        guard let at = followAfterSwitch else { return }
        guard Date().timeIntervalSince(at) < 120 else { followAfterSwitch = nil; return }
        // The new shell's prompt, settled (not sudo's password question, which isn't a prompt).
        guard Date().timeIntervalSince(at) > 0.4, Date().timeIntervalSince(lastOutputAt) > 0.35, terminal.atEmptyHostPrompt() else { return }
        followAfterSwitch = nil
        followShellFolder()
    }

    /// The user the shell runs as, when it isn't the ssh login (a shell from `sudo -i -u`).
    var borrowedUser: String? {
        guard let user = terminal.remoteUser?.name, user != remote?.loginUser else { return nil }
        return user
    }

    /// Whether files dropped here (or on a sidebar folder on its host, while it has the keyboard) go through this shell:
    /// an ssh shell at its prompt.
    var canSendToHost: Bool { remote?.state == .ready && terminal.atEmptyHostPrompt() }

    /// Types into the shell, for SudoHandoff: the copy it's given to do.
    func typeIntoShell(_ text: String) { send(text) }

    // MARK: - Mouse

    private func cell(at lParam: LPARAM) -> (col: Int, row: Int) {
        let m = canvas.metrics
        let x = Float(Int16(truncatingIfNeeded: lParam & 0xFFFF)) - canvas.contentX
        let y = imageChips.unlifted(Float(Int16(truncatingIfNeeded: (lParam >> 16) & 0xFFFF))) - canvas.contentY
        return (min(max(Int(x / m.cellWidth + 0.5), 0), terminal.cols), min(max(Int(y / m.cellHeight), 0), terminal.rows - 1))
    }

    private func report(button: Int, col: Int, row: Int, press: Bool, motion: Bool = false) {
        let col = min(col, terminal.cols - 1)
        var code = button + (motion ? 32 : 0)
        if isDown(Win.VK_SHIFT) { code += 4 }
        if isDown(Win.VK_MENU) { code += 8 }
        if isDown(Win.VK_CONTROL) { code += 16 }
        if terminal.mouseSGR {
            send("\u{1b}[<\(code);\(col + 1);\(row + 1)\(press ? "M" : "m")")
        } else {
            if !press { code = 3 + (code & ~3 & ~64) }
            pty?.write([0x1B, 0x5B, 0x4D, UInt8(min(255, 32 + code)), UInt8(min(255, 33 + col)), UInt8(min(255, 33 + row))])
        }
    }

    /// A text line's height, which a finger moves the terminal by.
    var lineHeight: Float { canvas.metrics.cellHeight }

    /// A finger dragged on the terminal (see `TouchScroll`): up for positive, by lines, or for a program reading the
    /// mouse, a wheel notch per 3 lines. `position` is in the window's client coordinates.
    func touchScroll(lines: Int, at position: LPARAM) {
        if chat.shown { return chat.scroll(by: Float(lines) * lineHeight) }
        guard terminal.mouseMode != .none else { return scrollLines(lines, at: position) }
        if touchLines != 0 && (touchLines > 0) != (lines > 0) { touchLines = 0 }
        touchLines += lines
        let notches = touchLines / 3
        touchLines -= notches * 3
        if notches != 0 { scrollLines(notches, at: position) }
    }

    func mouse(_ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) {
        // Pasted images' thumbnails: hover rings one, a click shows it larger, a click on that opens it.
        let px = Float(Int16(truncatingIfNeeded: lParam & 0xFFFF)), py = Float(Int16(truncatingIfNeeded: (lParam >> 16) & 0xFFFF))
        // The chat's header (its switch), and the chat while it shows.
        let chatEvent: ChatMouse? = [Win.WM_MOUSEMOVE: .move, Win.WM_LBUTTONDOWN: .down, Win.WM_LBUTTONDBLCLK: .doubleDown, Win.WM_LBUTTONUP: .up,
                                     Win.WM_RBUTTONDOWN: .rightDown][message]
        if let chatEvent, chat.mouse(chatEvent, x: px, y: py, shift: isDown(Win.VK_SHIFT)) { return }
        if chat.shown { return }
        // Claude's code boxes: over one, its Copy button shows; a press on that copies the box.
        let inBox = copyButtons.first { $0.region.contains(px, py) }?.box
        if message == Win.WM_MOUSEMOVE, !selecting, inBox != hoverBox { hoverBox = inBox; invalidate() }
        let onCopy = copyButtons.first { $0.box == hoverBox && $0.rect.contains(px, py) }?.box
        if message == Win.WM_MOUSEMOVE, !selecting, onCopy != hoverCopyButton { hoverCopyButton = onCopy; invalidate() }
        if message == Win.WM_LBUTTONDOWN, let onCopy { copyBox(onCopy); return }
        if message == Win.WM_MOUSEMOVE, !selecting, imageChips.hovered(atX: px, y: py) { invalidate() }
        if message == Win.WM_LBUTTONDOWN {
            let result = imageChips.click(atX: px, y: py)
            if result.changed { invalidate() }
            if result.used { return }
        }
        let (col, row) = cell(at: lParam)
        if terminal.mouseMode != .none && !isDown(Win.VK_SHIFT) {
            reportMouse(message, wParam, col: col, row: row)
            return
        }
        let abs = line(atRow: row) ?? terminal.screenTopAbs - scrollOffset + row
        // A command's "Copy output" and "Send to chat", and the bar over several picked ones.
        if blockMouse(message, x: px, y: py, line: abs, col: col) { return }
        // A prompt's "files changed" chip opens the files-changed panel at that prompt.
        let chip = promptChips.first(where: { $0.rect.contains(px, py) })?.prompt
        if chip != hoverPromptChip, message == Win.WM_MOUSEMOVE { hoverPromptChip = chip; invalidate() }
        if message == Win.WM_LBUTTONDOWN, let chip {
            host?.promptPanel.show(prompt: chip, in: self)
            return
        }
        // "⋯ N lines hidden" after a collapsed command shows its output again.
        if message == Win.WM_LBUTTONDOWN, let chip = collapsedChips.first(where: { $0.rect.contains(px, py) }),
           let b = terminal.blocks.first(where: { $0.id == chip.block }) {
            b.collapsed = false
            invalidate()
            return
        }
        // Ctrl over a link underlines it, and Ctrl+click opens it.
        if message == Win.WM_MOUSEMOVE || message == Win.WM_LBUTTONDOWN {
            let found = isDown(Win.VK_CONTROL) && !selecting ? link(atLine: abs, col: col) : nil
            let shown = found.map { (abs, $0.start, $0.end) }
            if shown?.0 != hoveredLink?.line || shown?.1 != hoveredLink?.start || shown?.2 != hoveredLink?.end {
                hoveredLink = shown
                invalidate()
            }
            if message == Win.WM_LBUTTONDOWN, let found {
                host?.openLink(found.target, isURL: found.isURL)
                return
            }
        }
        switch message {
        case Win.WM_LBUTTONDOWN:
            selection = TerminalSelection(anchor: (abs, col), head: (abs, col))
            selecting = true
            SetCapture(hwnd)
        case Win.WM_LBUTTONDBLCLK:
            selection = wordSelection(line: abs, col: col)
            selecting = false
        case Win.WM_MOUSEMOVE:
            guard selecting else { return }
            selection?.head = (abs, col)
        case Win.WM_LBUTTONUP:
            guard selecting else { return }
            selecting = false
            ReleaseCapture()
            if let chosen = selection, !chosen.isEmpty, AppSettings.shared.copyOnSelect { setClipboard(selectedText(chosen)) }
            if selection?.isEmpty == true {
                selection = nil
                whenCursorSettled { [weak self] in self?.clicked(line: abs, col: col) }
            }
        case Win.WM_RBUTTONUP:
            // As in Windows consoles: right-click copies a selection, and pastes when there isn't one.
            if selection != nil {
                copySelection()
                selection = nil
            } else {
                paste()
            }
        default:
            return
        }
        invalidate()
    }

    private func reportMouse(_ message: UINT, _ wParam: WPARAM, col: Int, row: Int) {
        switch message {
        case Win.WM_LBUTTONDOWN, Win.WM_LBUTTONDBLCLK:
            SetCapture(hwnd)
            report(button: 0, col: col, row: row, press: true)
        case Win.WM_MBUTTONDOWN: report(button: 1, col: col, row: row, press: true)
        case Win.WM_RBUTTONDOWN: report(button: 2, col: col, row: row, press: true)
        case Win.WM_LBUTTONUP:
            ReleaseCapture()
            report(button: 0, col: col, row: row, press: false)
        case Win.WM_MBUTTONUP: report(button: 1, col: col, row: row, press: false)
        case Win.WM_RBUTTONUP: report(button: 2, col: col, row: row, press: false)
        case Win.WM_MOUSEMOVE:
            if let last = lastMouseCell, last == (col, row) { return }
            lastMouseCell = (col, row)
            let held = wParam & Win.MK_LBUTTON != 0 ? 0 : (wParam & Win.MK_MBUTTON != 0 ? 1 : (wParam & Win.MK_RBUTTON != 0 ? 2 : 3))
            guard terminal.mouseMode == .any || (terminal.mouseMode == .button && held != 3) else { return }
            report(button: held, col: col, row: row, press: true, motion: true)
        default: break
        }
    }

    /// Pictures' row scrolled along by `notches` of a wheel (or a swipe's share of one), at a point in the window. True if
    /// a row was there.
    func scrollThumbnails(by notches: Float, atX x: Float, y: Float) -> Bool {
        // (And the workers in the chat's header, when they don't all fit.)
        if chat.shown { return chat.wheelFilter(notches: notches, x: x, y: y, sideways: true) }
        let s = Float(GetDpiForWindow(hwnd)) / 96
        guard imageChips.scrollSideways(by: notches * 120 * s, atX: x, y: y) else { return false }
        invalidate()
        return true
    }

    func wheel(_ wParam: WPARAM, _ lParam: LPARAM) {
        let delta = Int(Int16(truncatingIfNeeded: (wParam >> 16) & 0xFFFF))
        guard delta != 0 else { return }
        if chat.shown {
            var at = POINT(x: LONG(Int16(truncatingIfNeeded: lParam & 0xFFFF)), y: LONG(Int16(truncatingIfNeeded: (lParam >> 16) & 0xFFFF)))
            ScreenToClient(hwnd, &at)
            return chat.wheel(notches: Float(delta) / Float(Win.WHEEL_DELTA), x: Float(at.x), y: Float(at.y))
        }
        // Over a row of pictures wider than its strip, the wheel moves it along (it can't scroll up or down).
        var at = POINT(x: LONG(Int16(truncatingIfNeeded: lParam & 0xFFFF)), y: LONG(Int16(truncatingIfNeeded: (lParam >> 16) & 0xFFFF)))
        ScreenToClient(hwnd, &at)
        if scrollThumbnails(by: -Float(delta) / Float(Win.WHEEL_DELTA), atX: Float(at.x), y: Float(at.y)) { return }
        // Turning back starts afresh, so a little left over one way doesn't swallow the first step the other.
        if wheelRemainder != 0 && (wheelRemainder > 0) != (delta > 0) { wheelRemainder = 0 }
        // In lines, at the speed set (3 a notch unless it's changed); a touchpad's small steps add up.
        wheelRemainder += Double(delta) / Double(Win.WHEEL_DELTA) * AppSettings.shared.scrollSpeed
        // A program reading the mouse gets wheel notches instead, one per 3 lines' worth.
        let unit: Double = terminal.mouseMode != .none ? 3 : 1
        let steps = Int(wheelRemainder / unit)
        guard steps != 0 else { return }
        wheelRemainder -= Double(steps) * unit
        // The wheel's position is in screen coordinates.
        var point = POINT(x: LONG(Int16(truncatingIfNeeded: lParam & 0xFFFF)), y: LONG(Int16(truncatingIfNeeded: (lParam >> 16) & 0xFFFF)))
        ScreenToClient(hwnd, &point)
        scrollLines(steps, at: LPARAM(point.x & 0xFFFF) | (LPARAM(point.y & 0xFFFF) << 16))
    }

    /// Scrolls up (positive) or down, from the wheel or a finger: the scrollback by lines; a program on the other screen
    /// by as many arrow keys; or, for a program reading the mouse, by as many wheel notches.
    private func scrollLines(_ amount: Int, at position: LPARAM) {
        let up = amount > 0
        if terminal.mouseMode != .none {
            let (col, row) = cell(at: position)
            for _ in 0..<abs(amount) { report(button: up ? 64 : 65, col: col, row: row, press: true) }
        } else if terminal.usingAlt {
            if terminal.altScroll {
                let key = terminal.appCursorKeys ? (up ? "\u{1b}OA" : "\u{1b}OB") : (up ? "\u{1b}[A" : "\u{1b}[B")
                send(String(repeating: key, count: abs(amount)))
            }
        } else {
            scroll(by: amount)
        }
    }

    /// Sends the shell to a folder, when it's waiting at its prompt. Quotes are doubled, the way PowerShell escapes them.
    func changeDirectory(to path: String) {
        if AnyPath.isUnix(path) {
            guard canChangeRemoteFolder else { _ = MessageBeep(UINT(bitPattern: -1)); return }
            selection = nil
            // Ctrl+U first clears whatever's half typed at the remote prompt.
            write(Array(("\u{15}cd -- " + RemoteConnection.quote(path) + "\r").utf8))
            nextShellProbe = Date().addingTimeInterval(0.4)
            return
        }
        guard atPrompt else { return }
        selection = nil
        write(Array("cd -LiteralPath '\(path.replacingOccurrences(of: "'", with: "''"))'\r".utf8))
    }

    /// Types a command at the prompt and runs it: over ssh whenever the session's at one, as far as can be told (Ctrl+U
    /// clears what's half typed there first), and here when the shell is. False if it can't.
    @discardableResult
    func typeCommand(_ command: String) -> Bool {
        if sshArguments != nil {
            guard canChangeRemoteFolder else { return false }
            write(Array(("\u{15}" + command + "\r").utf8))
            return true
        }
        guard atPrompt else { return false }
        selection = nil
        write(Array((command + "\r").utf8))
        return true
    }

    // MARK: - Links

    /// A link at a cell: a program's own (OSC 8), a web address, or a file on this PC that the text names. Where it is
    /// on that line.
    func link(atLine line: Int, col: Int) -> (target: String, isURL: Bool, start: Int, end: Int)? {
        guard let here = terminal.line(abs: line), col < here.cells.count else { return nil }
        if let url = here.links?[col] {
            var a = col, b = col
            while a > 0, here.links?[a - 1] == url { a -= 1 }
            while b + 1 < here.cells.count, here.links?[b + 1] == url { b += 1 }
            return (url, true, a, b)
        }
        // The whole of a line the screen wrapped, and the cell each UTF-16 unit of it came from.
        var first = line, last = line
        while first > terminal.firstAbs, terminal.line(abs: first - 1)?.wrapped == true { first -= 1 }
        while last < terminal.lastAbs, terminal.line(abs: last)?.wrapped == true { last += 1 }
        var text = "", map: [(line: Int, col: Int)] = []
        for a in first...last {
            guard let l = terminal.line(abs: a) else { continue }
            let n = l.wrapped ? l.cells.count : l.trimmedLength
            for c in 0..<n where l.cells[c].width != 0 {
                let ch = l.cells[c].ch == 0 ? 32 : l.cells[c].ch
                guard let scalar = Unicode.Scalar(ch) else { continue }
                for _ in String(Character(scalar)).utf16 { map.append((a, c)) }
                text.unicodeScalars.append(scalar)
            }
        }
        guard let at = map.firstIndex(where: { $0.line == line && $0.col == col }) else { return nil }
        func span(_ r: NSRange) -> (Int, Int)? {
            guard r.location <= at, at < r.location + r.length else { return nil }
            let cells = map[r.location..<(r.location + r.length)].filter { $0.line == line }.map(\.col)
            return cells.min().flatMap { a in cells.max().map { (a, $0) } }
        }
        for (r, url) in TextLinks.urls(in: text) {
            if let (a, b) = span(r) { return (url.absoluteString, true, a, b) }
        }
        // Files: only this PC's, which can be opened from here.
        guard sshArguments == nil, let cwd = terminal.cwd else { return nil }
        let ns = NSString(string: text)
        var candidates: [(NSRange, String)] = TextLinks.mentions(in: text).map { ($0.range, $0.path) }
        if let re = Self.windowsPath {
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) { candidates.insert((m.range(at: 1), ns.substring(with: m.range(at: 1))), at: 0) }
        }
        for (r, raw) in candidates {
            guard let (a, b) = span(r) else { continue }
            let path = raw.replacingOccurrences(of: "/", with: "\\")
            let full = path.dropFirst().hasPrefix(":") ? path : WindowsPath.join(cwd, path.hasPrefix(".\\") ? String(path.dropFirst(2)) : path)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue { return (full, false, a, b) }
        }
        return nil
    }

    /// Windows paths: from a drive (C:\a\b.txt), or relative with backslashes (src\a.c), and a line number after.
    private static let windowsPath = try? NSRegularExpression(pattern: #"((?:[A-Za-z]:\\|\.\\)?(?:[\w.~@+-]+\\)+[\w.~@+-]+|[A-Za-z]:\\[\w.~@+-]+)(?::\d+)?"#)

    func scrollToTop() {
        updateHidden()
        scrollOffset = terminal.usingAlt ? 0 : maxScroll
        invalidate()
    }

    func scrollToBottom() {
        scrollOffset = 0
        invalidate()
    }

    /// For its scrollbar: lines in all, how many show, and how far down from the top it's scrolled.
    var scrollMetrics: (total: Double, visible: Double, top: Double) {
        (Double(maxScroll + terminal.rows), Double(terminal.rows), Double(maxScroll - scrollOffset))
    }

    /// Its scrollbar dragged: `top` lines down from the top.
    func scroll(toTop top: Double) {
        updateHidden()
        scrollOffset = min(max(maxScroll - Int(top.rounded()), 0), maxScroll)
        invalidate()
    }

    private func scroll(by lines: Int) {
        updateHidden()
        scrollOffset = min(max(scrollOffset + lines, 0), maxScroll)
        invalidate()
    }

    // MARK: - Command blocks

    /// Where Ctrl+Up and Ctrl+Down stop, as the Mac's Command-Up and Down do: finished commands, and each prompt of an agent
    /// session (Claude Code) in place of its whole block. A block is known by its id, as its lines move when the screen
    /// reflows; a prompt by its line.
    enum BlockStop: Equatable {
        case block(id: Int, line: Int)
        case turn(line: Int)
        var line: Int {
            switch self {
            case .block(_, let line), .turn(let line): return line
            }
        }
    }

    /// The command or prompt picked with Ctrl+Up and Down, drawn outlined.
    private(set) var selectedStop: BlockStop?

    func blockStops() -> [BlockStop] {
        guard !terminal.usingAlt else { return [] }
        var out: [BlockStop] = []
        for b in terminal.blocks where b.state != .prompt {
            let turns = terminal.agentTurns(in: b)
            if !turns.isEmpty {
                out += turns.map { .turn(line: $0.promptLine) }
            } else if b.state == .finished {
                out.append(.block(id: b.id, line: b.promptLine))
            }
        }
        return out
    }

    private var selectedBlock: Block? {
        guard case .block(let id, _)? = selectedStop else { return nil }
        return terminal.blocks.first { $0.id == id }
    }

    private var selectedTurn: AgentTurn? {
        guard case .turn(let line)? = selectedStop else { return nil }
        return terminal.agentTurn(at: line)
    }

    private func currentStopIndex(_ list: [BlockStop]) -> Int? {
        switch selectedStop {
        case .block(let id, _)?: return list.firstIndex { if case .block(let other, _) = $0 { return other == id }; return false }
        case .turn(let line)?: return list.firstIndex { $0 == .turn(line: line) }
        case nil: return nil
        }
    }

    /// Ctrl+Up: the command or prompt before the one picked, or the last one.
    func selectPreviousStop() {
        if chat.shown { return chat.stepTurn(-1) }
        let list = blockStops()
        guard !list.isEmpty else { return }
        select(list[currentStopIndex(list).map { max($0 - 1, 0) } ?? list.count - 1])
    }

    /// Ctrl+Down: the one after, or past the last, nothing picked and the live screen.
    func selectNextStop() {
        if chat.shown { return chat.stepTurn(1) }
        let list = blockStops()
        if let i = currentStopIndex(list), i + 1 < list.count {
            select(list[i + 1])
        } else {
            selectedStop = nil
            scrollOffset = 0
            invalidate()
        }
    }

    func select(_ stop: BlockStop) {
        selectedStop = stop
        selection = nil
        reveal(line: stop.line)
        invalidate()
    }

    /// Scrolls so a line shows, `context` rows below the top, unless it's on screen already.
    private func reveal(line a: Int, context: Int = 1) {
        updateHidden()
        if let r = row(ofLine: a), r >= 0, r < terminal.rows { return }
        // A line inside collapsed output: the command it's under.
        var d = absToDisplay(a)
        if d == nil, let h = hiddenRanges.first(where: { $0.contains(a) }) { d = absToDisplay(h.lowerBound - 1) }
        guard let d else { return }
        scrollOffset = min(max(totalDisplayLines - terminal.rows - (d - context), 0), maxScroll)
    }

    /// The picked command or prompt, or else the last command that finished.
    private var targetBlock: Block? { selectedBlock ?? terminal.blocks.last { $0.state == .finished } }

    private func text(lines from: Int, _ to: Int) -> String {
        guard to >= from else { return "" }
        let chosen = TerminalSelection(anchor: (from, 0), head: (to, terminal.cols))
        return chosen.text(in: terminal).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
    }

    /// What a command printed, or what Claude said to a prompt.
    private func outputText(_ b: Block) -> String {
        // One still running (a dev server) has printed up to the prompt's line or the screen's end.
        guard let o = b.outputLine, let e = terminal.outputEnd(of: b), e >= o else { return "" }
        return text(lines: o, e)
    }

    private func responseText(_ t: AgentTurn) -> String { t.hasResponse ? text(lines: t.promptEnd + 1, t.end) : "" }

    /// Ctrl+Shift+C with nothing selected, as the Mac's Shift-Command-C: the command, or the prompt. False if there's none.
    @discardableResult
    func copyStopCommand() -> Bool {
        if chat.shown { return chat.copyPrompt() }
        if let t = selectedTurn {
            setClipboard(terminal.agentPromptText(t))
            return true
        }
        guard let b = targetBlock, !b.command.isEmpty else { return false }
        setClipboard(b.command)
        return true
    }

    /// Ctrl+Alt+C, as the Mac's Option-Command-C: the command and what it printed, or the prompt and Claude's reply.
    @discardableResult
    func copyStopWithOutput() -> Bool {
        if chat.shown { return chat.copyResponse() }
        if let t = selectedTurn {
            let reply = responseText(t)
            setClipboard(terminal.agentPromptText(t) + (reply.isEmpty ? "" : "\n\n" + reply))
            return true
        }
        guard let b = targetBlock else { return false }
        let out = outputText(b)
        setClipboard("$ \(b.command)" + (out.isEmpty ? "" : "\n" + out))
        return true
    }

    /// Ctrl+Alt+R, as the Mac's Option-Command-R: runs the picked (or last) command again, at a prompt.
    func rerunStop() {
        guard atPrompt, let b = targetBlock, b.state == .finished, !b.command.isEmpty else { return }
        selectedStop = nil
        input(Array((b.command.replacingOccurrences(of: "\n", with: "\r") + "\r").utf8))
    }

    /// The picked block or prompt, outlined in the accent color over its lines, as on the Mac.
    private func drawSelectedStop() {
        // Several picked: each outlined.
        if pickedBlocks.count > 1 {
            let keep = selectedStop
            for b in picked {
                selectedStop = .block(id: b.id, line: b.promptLine)
                drawOneStop()
            }
            selectedStop = keep
            return
        }
        drawOneStop()
    }

    private func drawOneStop() {
        guard let stop = selectedStop, !terminal.usingAlt else { return }
        let first: Int, last: Int
        switch stop {
        case .block:
            guard let b = selectedBlock else { return }
            (first, last) = (b.promptLine, b.lastLine(cursorAbs: terminal.cursorAbs))
        case .turn:
            guard let t = selectedTurn else { return }
            (first, last) = (t.promptLine, t.end)
        }
        let top = terminal.screenTopAbs - scrollOffset
        // The rows its lines show on (fewer, with output collapsed).
        let shown = hiddenRanges.isEmpty ? nil : (first...min(last, first + 5000)).compactMap { row(ofLine: $0) }.filter { $0 >= 0 && $0 < terminal.rows }
        let a = shown.map { $0.min() ?? terminal.rows } ?? max(first - top, 0)
        let z = shown.map { $0.max() ?? -1 } ?? min(last - top, terminal.rows - 1)
        guard a <= z else { return }
        let m = canvas.metrics, s = Float(GetDpiForWindow(hwnd)) / 96
        let x = canvas.contentX - 4 * s, y = canvas.contentY + Float(a) * m.cellHeight - 2 * s
        let w = Float(terminal.cols) * m.cellWidth + 8 * s, h = Float(z - a + 1) * m.cellHeight + 4 * s
        sol_canvas_fill_rounded(canvas.raw, x, y, w, h, 6 * s, TerminalPalette.accent, 0.09)
        sol_canvas_stroke_rounded(canvas.raw, x + 0.5, y + 0.5, w - 1, h - 1, 6 * s, TerminalPalette.accent, 0.85, max(1, s.rounded()))
        // A prompt's place among its session's, "Prompt 3 of 7": set into Claude Code's divider line above the prompt at
        // its right, the line stopping short of it, as on the Mac; with no divider there, plain text just above the
        // outline; on its first line, in a pill, when there's no room above.
        if case .turn = stop, let t = selectedTurn, (row(ofLine: first) ?? first - top) == a, let b = terminal.blockContaining(t.promptLine) {
            let text = "Prompt \(t.index) of \(terminal.agentTurns(in: b).count)", units = Array(text.utf16)
            let pixels = max(10 * s, m.cellHeight * 0.62)
            let tw = sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels, 1)
            let dividerRow = a - 1
            let isDivider = dividerRow >= 0 && (row(ofLine: first - 1) ?? first - 1 - top) == dividerRow && terminal.line(abs: first - 1).map { l in
                let chars = l.cells.prefix(l.trimmedLength).map(\.ch).filter { $0 != 0 && $0 != 0x20 }
                return chars.count >= 8 && chars.allSatisfy { $0 == 0x2500 || $0 == 0x2501 }
            } == true
            if isDivider {
                // The line's cells under the label give way to the background, with a little room either side.
                let rowY = canvas.contentY + Float(dividerRow) * m.cellHeight
                let textX = (x + w - tw - 8 * s).rounded()
                sol_canvas_backdrop_rect(canvas.raw, textX - 8 * s, rowY, x + w - textX + 8 * s, m.cellHeight, TerminalPalette.background)
                sol_canvas_draw_label(canvas.raw, textX, rowY, tw + 2, m.cellHeight, units, Int32(units.count), pixels, 1, TerminalPalette.accent, 1)
                return
            }
            let ph = (pixels * 1.45).rounded(), pw = (tw + 14 * s).rounded()
            let above = (y - 2 * s - ph).rounded(), px = (x + w - (above >= 0 ? 0 : 6 * s) - pw).rounded()
            let py = above >= 0 ? above : (canvas.contentY + Float(a) * m.cellHeight + (m.cellHeight - ph) / 2).rounded()
            if above < 0 {
                sol_canvas_fill_rounded(canvas.raw, px, py, pw, ph, ph / 2, TerminalPalette.background, 0.85)
                sol_canvas_fill_rounded(canvas.raw, px, py, pw, ph, ph / 2, TerminalPalette.accent, 0.14)
            }
            sol_canvas_draw_label(canvas.raw, above < 0 ? px + 7 * s : x + w - tw - 2, py, tw + 2, ph, units, Int32(units.count), pixels, 1,
                                  TerminalPalette.accent, 1)
        }
    }

    /// The prompts sent to agents in this tab, oldest first: each one's text, its number and how long the reply is.
    func sentPrompts() -> [(stop: BlockStop, text: String, detail: String)] {
        var out: [(BlockStop, String, String)] = []
        for b in terminal.blocks {
            for t in terminal.agentTurns(in: b) {
                let text = terminal.agentPromptText(t)
                out.append((.turn(line: t.promptLine), text, "Prompt \(t.index) · " + (t.hasResponse ? "\(t.responseLineCount) lines" : "no response yet")))
            }
        }
        return out
    }

    /// The commands run in this tab that have finished, oldest first.
    func finishedCommands() -> [(stop: BlockStop, command: String, failed: Bool)] {
        terminal.blocks.filter { $0.state == .finished && !$0.command.isEmpty }.map { (.block(id: $0.id, line: $0.promptLine), $0.command, $0.failed) }
    }

    // MARK: - Click to place the cursor

    /// Runs `work` once the screen has settled: the program has finished redrawing (Claude Code hides the cursor and
    /// parks it below its interface mid-frame) and has echoed arrow keys sent for an earlier click. Reading the cursor
    /// before that is what makes clicks miss. Waits a short while at most; a newer request replaces an older one.
    private func whenCursorSettled(timeout: TimeInterval = 0.3, _ work: @escaping () -> Void) {
        pendingClick = work
        pendingClickDeadline = Date().addingTimeInterval(timeout)
        runPendingClick()
        if pendingClick != nil { _ = SetTimer(hwnd, Self.clickTimer, 20, nil) }
    }

    func runPendingClick() {
        guard let work = pendingClick else { return }
        let settled = terminal.usingAlt || terminal.mouseMode != .none || (terminal.cursorVisible && !awaitingCursorEcho)
        guard settled || Date() >= pendingClickDeadline else { return }
        pendingClick = nil
        KillTimer(hwnd, Self.clickTimer)
        awaitingCursorEcho = false
        work()
    }

    private func sendArrows(_ count: Int, back: String, forward: String) {
        guard count != 0 else { return }
        let key = (terminal.appCursorKeys ? "\u{1b}O" : "\u{1b}[") + (count < 0 ? back : forward)
        send(String(repeating: key, count: abs(count)))
        awaitingCursorEcho = true
    }

    /// A plain click, as on the Mac: in the line being typed it moves the cursor there; otherwise it picks the prompt or
    /// finished command under it (outlined, as Ctrl+Up and Down pick them), or puts that one down again if it's picked
    /// already; anywhere else, nothing stays picked.
    private func clicked(line: Int, col: Int) {
        if !pickedBlocks.isEmpty { pickedBlocks = [] }
        if placeCursor(line: line, col: col) {
            if selectedStop != nil { selectedStop = nil; invalidate() }
            return
        }
        guard !terminal.usingAlt else { return }
        if let t = terminal.agentTurn(containing: line) {
            let stop = BlockStop.turn(line: t.promptLine)
            selectedStop = selectedStop == stop ? nil : stop
        } else if let b = terminal.blockContaining(line), BlockActions.pickable(b) {
            if case .block(let id, _)? = selectedStop, id == b.id { selectedStop = nil } else { selectedStop = .block(id: b.id, line: b.promptLine) }
        } else {
            selectedStop = nil
        }
        invalidate()
    }

    /// Moves the cursor to a click in the line being typed. False if the click wasn't there.
    @discardableResult
    private func placeCursor(line: Int, col: Int) -> Bool {
        guard !terminal.usingAlt, terminal.mouseMode == .none, let block = terminal.currentBlock else { return false }
        let col = min(col, terminal.cols - 1)
        if block.state == .running {
            guard let rows = terminal.agentInputRows(block), rows.contains(line), rows.contains(terminal.cursorAbs) else { return false }
            placeAgentCursor(row: line - rows.lowerBound, col: col, sentVertical: false)
            return true
        } else if let input = shellRun(), line >= input.start, line <= input.last {
            // A shell's command line, this PC's or an ssh host's: arrows to the click, stopping at the end of the text.
            let cursor = input.index(terminal.cursorAbs, terminal.cursorX)
            let textEnd = input.index(input.last, terminal.line(abs: input.last)?.trimmedLength ?? 0)
            sendArrows(min(input.index(line, col), max(textEnd, cursor)) - cursor, back: "D", forward: "C")
            return true
        }
        return false
    }

    /// Claude Code word-wraps its input box itself, so cells don't map linearly to text. Up or down to the row first
    /// (it moves by visual row), wait for the redraw, then fix the column.
    private func placeAgentCursor(row: Int, col: Int, sentVertical: Bool, giveUpAt: Date = .distantFuture, then: (() -> Void)? = nil) {
        guard let block = terminal.currentBlock, block.state == .running else { return }
        func again(_ deadline: Date) {
            awaitingCursorEcho = true
            whenCursorSettled { [weak self] in self?.placeAgentCursor(row: row, col: col, sentVertical: true, giveUpAt: deadline, then: then) }
        }
        guard let rows = terminal.agentInputRows(block), rows.contains(terminal.cursorAbs) else {
            // Caught partway through a redraw after our arrows, with the box not all there: look again in a moment.
            if sentVertical, Date() < giveUpAt { again(giveUpAt) }
            return
        }
        let target = rows.lowerBound + row
        guard rows.contains(target) else { return }
        if terminal.cursorAbs == target {
            sendArrows(terminal.agentCursorArrows(toCol: col), back: "D", forward: "C")
            then?()
        } else if sentVertical {
            // An unrelated redraw (the spinner, say) can land before the echo of our arrows: wait for the next one.
            if Date() < giveUpAt { again(giveUpAt) }
        } else {
            sendArrows(target - terminal.cursorAbs, back: "A", forward: "B")
            again(Date().addingTimeInterval(2))
        }
    }

    // MARK: - Replacing selected input

    /// Whether the cursor is in Claude Code's input box.
    private var agentInputActive: Bool {
        guard !terminal.usingAlt, let block = terminal.currentBlock, block.state == .running,
              let rows = terminal.agentInputRows(block) else { return false }
        return rows.contains(terminal.cursorAbs)
    }

    /// Replaces the selection, when it's in the line being typed, with `bytes` (nothing: just takes it out), as a text
    /// box does. False when it isn't, and nothing has happened.
    @discardableResult
    private func replaceSelectedInput(with bytes: [UInt8]) -> Bool {
        guard let chosen = selection, !chosen.isEmpty, !terminal.usingAlt, terminal.mouseMode == .none,
              let block = terminal.currentBlock else { return false }
        let (start, end) = chosen.trimmed(cols: terminal.cols)
        if let picked = shellSelection(start: start, end: end) {
            // Selecting with PSReadLine's own Shift+Left, rather than backspacing, makes it one step for Ctrl+Z.
            sendArrows(picked.to - picked.cursor, back: "D", forward: "C")
            send(String(repeating: "\u{1b}[1;2D", count: picked.to - picked.from))
            write(bytes.isEmpty ? [0x7F] : bytes)
        } else if !replaceAgentSelection(block, start: start, end: end, with: bytes) {
            return false
        }
        selection = nil
        invalidate()
        return true
    }

    /// A selection as character offsets in the shell's command line being typed (this PC's or an ssh host's), clipped
    /// to its text, with the cursor's offset. Nil when none of it is in the command.
    private func shellSelection(start: (line: Int, col: Int), end: (line: Int, col: Int)) -> (from: Int, to: Int, cursor: Int)? {
        guard let input = shellRun(), end.line >= input.start, start.line <= input.last else { return nil }
        let textEnd = input.index(input.last, terminal.line(abs: input.last)?.trimmedLength ?? 0)
        let from = min(input.index(start.line, start.col), textEnd)
        let to = end.line > input.last ? textEnd : min(input.index(end.line, end.col), textEnd)
        guard to > from else { return nil }
        return (from, to, input.index(terminal.cursorAbs, terminal.cursorX))
    }

    /// Any number of rows of Claude Code's input box, the selection clipped to the box's text. Keys are worked through
    /// in order, so within a row arrows, backspaces and the replacement could all go at once. Across rows it re-wraps
    /// as characters go, and the breaks between rows may or may not be characters, so those are counted and topped up
    /// after it's redrawn. Anything typed meanwhile waits in `afterSelectionDeleted`.
    private func replaceAgentSelection(_ block: Block, start: (line: Int, col: Int), end: (line: Int, col: Int), with bytes: [UInt8]) -> Bool {
        guard block.state == .running, let rows = terminal.agentInputRows(block), rows.contains(terminal.cursorAbs),
              end.line >= rows.lowerBound, start.line <= rows.upperBound else { return false }
        let first = max(start.line, rows.lowerBound), last = min(end.line, rows.upperBound)
        let startCol = first == start.line ? max(2, min(start.col, terminal.agentTextEnd(first))) : 2
        let endCol = last == end.line ? min(end.col, terminal.agentTextEnd(last)) : terminal.agentTextEnd(last)
        guard last > first || endCol > startCol else { return false }
        let targetOffset = terminal.agentInputOffset(rows, line: first, col: startCol)
        let count = (first...last).reduce(0) { n, a in
            n + terminal.charCount(a, from: a == first ? startCol : 2, to: a == last ? endCol : terminal.agentTextEnd(a))
        }
        // In the queue from the start, so it goes even if the cursor can't be placed.
        afterSelectionDeleted = bytes.isEmpty ? [] : [bytes]
        selectionDeleteDeadline = Date().addingTimeInterval(6)
        placeAgentCursor(row: last - rows.lowerBound, col: endCol, sentVertical: false) { [weak self] in
            guard let self else { return }
            self.send(String(repeating: "\u{7f}", count: count))
            if first == last {
                self.endDeletingSelection()
            } else {
                // Only the breaks between rows can be left over, and only one each.
                self.backspaceAgentInput(toOffset: targetOffset, atMost: last - first)
            }
        }
        return true
    }

    /// Tops up what the first backspaces left: from the cursor back to `target` characters into the input, measured
    /// after each redraw, since it re-wraps as characters go (text before the target never moves). Measuring before
    /// the program has answered would count everything again, so it waits for the answer, and `atMost` caps the total
    /// so that a bad reading can't eat into the text before the selection.
    private func backspaceAgentInput(toOffset target: Int, atMost: Int) {
        whenOutputQuiet { [weak self] answered in
            guard let self, self.afterSelectionDeleted != nil else { return }
            guard answered, atMost > 0, let block = self.terminal.currentBlock, let rows = self.terminal.agentInputRows(block),
                  rows.contains(self.terminal.cursorAbs) else { return self.endDeletingSelection() }
            let left = self.terminal.agentInputOffset(rows, line: self.terminal.cursorAbs, col: self.terminal.cursorX) - target
            guard left > 0 else { return self.endDeletingSelection() }
            let count = min(left, atMost)
            self.send(String(repeating: "\u{7f}", count: count))
            self.backspaceAgentInput(toOffset: target, atMost: atMost - count)
        }
    }

    func endDeletingSelection() {
        guard let waiting = afterSelectionDeleted else { return }
        afterSelectionDeleted = nil
        selectionDeleteDeadline = nil
        waiting.forEach(write)
    }

    /// Runs `work` once the program has answered and stopped drawing for a moment, since it may take several frames to
    /// work through a burst of keys. `work` gets false if nothing arrived within two seconds.
    private func whenOutputQuiet(_ work: @escaping (Bool) -> Void) {
        quietWork = work
        quietStart = Date()
        _ = SetTimer(hwnd, Self.quietTimer, 20, nil)
    }

    func runQuietWork() {
        guard let work = quietWork else { return }
        let answered = lastOutputAt > quietStart && Date().timeIntervalSince(lastOutputAt) >= 0.15 && terminal.cursorVisible
        let late = Date().timeIntervalSince(quietStart) > 2
        guard answered || late else { return }
        quietWork = nil
        KillTimer(hwnd, Self.quietTimer)
        work(answered)
    }

    private func wordSelection(line: Int, col: Int) -> TerminalSelection? {
        guard let l = terminal.line(abs: line) else { return nil }
        func isWord(_ x: Int) -> Bool {
            let ch = l.cell(x).ch
            return ch != 0 && ch != 32
        }
        let col = min(col, terminal.cols - 1)
        guard isWord(col) else { return nil }
        var start = col, end = col
        while start > 0, isWord(start - 1) { start -= 1 }
        while end + 1 < terminal.cols, isWord(end + 1) { end += 1 }
        return TerminalSelection(anchor: (line, start), head: (line, end + 1))
    }

    // MARK: - Clipboard

    private func copySelection() {
        guard let selection, !selection.isEmpty else { return }
        // It stays selected, as in a text box: what's typed or pasted next can replace it.
        setClipboard(selectedText(selection))
    }

    private func cutSelection() {
        guard let selection, !selection.isEmpty else { return }
        let text = selection.text(in: terminal)
        if replaceSelectedInput(with: []) { setClipboard(text) }
    }

    /// How many times the clipboard was found busy, for the window test to report.
    private(set) static var clipboardBusyCount = 0

    /// Only one program can have the clipboard open at a time, and others look at it the moment it changes: clipboard
    /// history, cloud clipboards, password managers. So a failure is usually only a moment's wait.
    private func openClipboard() -> Bool {
        for attempt in 0..<20 {
            if OpenClipboard(hwnd) { return true }
            if attempt == 0 { Self.clipboardBusyCount += 1 }
            Sleep(10)
        }
        return false
    }

    func setClipboard(_ text: String) { setClipboard(text, html: nil) }

    /// Text, and with `html` that too, in Windows' "HTML Format" (what Word, Excel, Outlook and Teams paste from).
    func setClipboard(_ text: String, html: String?) {
        let units = wide(text)
        let bytes = units.count * MemoryLayout<UInt16>.size
        guard openClipboard() else { return }
        defer { CloseClipboard() }
        EmptyClipboard()
        guard let memory = GlobalAlloc(Win.GMEM_MOVEABLE, SIZE_T(bytes)), let pointer = GlobalLock(memory) else { return }
        units.withUnsafeBytes { pointer.copyMemory(from: $0.baseAddress!, byteCount: bytes) }
        GlobalUnlock(memory)
        SetClipboardData(Win.CF_UNICODETEXT, memory)
        guard let html else { return }
        let payload = Array(Self.clipboardHTML(html).utf8) + [0]
        let format = wide("HTML Format").withUnsafeBufferPointer { RegisterClipboardFormatW($0.baseAddress) }
        guard format != 0, let block = GlobalAlloc(Win.GMEM_MOVEABLE, SIZE_T(payload.count)), let p = GlobalLock(block) else { return }
        payload.withUnsafeBytes { p.copyMemory(from: $0.baseAddress!, byteCount: payload.count) }
        GlobalUnlock(block)
        SetClipboardData(format, block)
    }

    /// HTML wrapped as Windows' clipboard wants it: a header giving where the document and the fragment start and end,
    /// in bytes of UTF-8.
    static func clipboardHTML(_ fragment: String) -> String {
        let before = "<html><body><!--StartFragment-->", after = "<!--EndFragment--></body></html>"
        let header = "Version:0.9\r\nStartHTML:0000000000\r\nEndHTML:0000000000\r\nStartFragment:0000000000\r\nEndFragment:0000000000\r\n"
        let startHTML = header.utf8.count, startFragment = startHTML + before.utf8.count
        let endFragment = startFragment + fragment.utf8.count, endHTML = endFragment + after.utf8.count
        func n(_ v: Int) -> String { String(format: "%010d", v) }
        return "Version:0.9\r\nStartHTML:\(n(startHTML))\r\nEndHTML:\(n(endHTML))\r\nStartFragment:\(n(startFragment))\r\nEndFragment:\(n(endFragment))\r\n"
            + before + fragment + after
    }

    func clipboardText() -> String? {
        guard openClipboard() else { return nil }
        defer { CloseClipboard() }
        guard let memory = GetClipboardData(Win.CF_UNICODETEXT), let pointer = GlobalLock(memory) else { return nil }
        defer { GlobalUnlock(memory) }
        return String(decodingCString: pointer.assumingMemoryBound(to: UInt16.self), as: UTF16.self)
    }

    func paste() {
        guard let text = clipboardText(), !text.isEmpty else { return }
        pasteText(text)
    }

    /// Text as a paste: bracketed when the program asked, so it isn't run as it arrives.
    func pasteText(_ raw: String) {
        var text = raw
        text = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        // Pasted text could otherwise end the bracketing early, and run what follows.
        text = text.replacingOccurrences(of: "\u{1b}", with: "")
        // Coding agents always take a bracketed paste (Claude Code shows "[Pasted text +N lines]" for one), but Windows 10's
        // console host doesn't pass on their asking for it, so for them it's bracketed regardless.
        let bracketed = terminal.bracketedPaste || agent != nil
        input(Array((bracketed ? "\u{1b}[200~" + text + "\u{1b}[201~" : text).utf8), replacesSelection: true)
    }

    // MARK: - Send to Chat, as the Mac's Option-Command-S

    /// The picked command (or the last to finish) with what it printed, for a chat; nil for a prompt picked in an agent's
    /// session, or with no command to send.
    var chatTranscript: String? {
        if pickedBlocks.count > 1 { return pickedTranscript }
        guard selectedTurn == nil, let b = targetBlock, !b.command.isEmpty else { return nil }
        return BlockActions.transcript([entry(b)])
    }

    /// Text waiting for the agent starting here to be ready, and how long it may wait.
    private var chatPaste: (text: String, deadline: Date, send: Bool)?

    /// Pastes `text` once the agent starting in this tab is ready for it. A question it asks first (trusting the folder,
    /// say) can take as long as it takes.
    /// `send`: a message for Claude Code, once its box is there, and sent.
    func pasteWhenAgentReady(_ text: String, send: Bool = false) {
        chatPaste = (text, Date().addingTimeInterval(45), send)
    }

    /// Sends Claude Code here a message: pasted into its box, then Return once it's landed, as typed by hand. On the
    /// clipboard instead (a card says so) while it's asking something, which Return would answer, or its box isn't there.
    func sendToClaude(_ text: String) {
        guard agentShown?.status != .waiting, hasMessageBox else { return chatPasteFailed(text) }
        chat.paste(text)
        chat.later(0.25) { [weak self] in
            // (A question can have come up since: the text waits in the box then.)
            guard let self, self.agentShown?.status != .waiting, self.hasMessageBox else { return }
            self.chat.keys("\r")
        }
    }

    /// Claude Code's message box is there to paste into: not a question of its own (whether the folder's trusted, as it
    /// starts), nor a side question's panel.
    var hasMessageBox: Bool {
        let rows = chat.devRows ?? (0..<terminal.rows).map { terminal.screen[$0].text() }
        return ChatLog.hasPrompt(rows) && !ChatSide.isUp(rows)
    }

    private func checkChatPaste() {
        guard let waiting = chatPaste else { return }
        _ = updateAgent()
        if agent?.status == .waiting { chatPaste?.deadline = Date().addingTimeInterval(45) }
        let ready = agent != nil && AgentChats.readyForPaste(status: agent?.status, quietFor: Date().timeIntervalSince(lastOutputAt)) && (!waiting.send || hasMessageBox)
        guard ready || Date() > waiting.deadline else { return }
        chatPaste = nil
        if ready { waiting.send ? sendToClaude(waiting.text) : pasteText(waiting.text) } else { chatPasteFailed(waiting.text) }
    }

    /// Into this tab's chat, unless it's asking a question (which could take the paste as its answer).
    func sendToChat(_ text: String) {
        // Shown as the chat: into the chat's own box (a paste into the terminal's lands in a box that's hidden).
        if chat.shown { return chat.receive(text) }
        if agent?.status == .waiting { return chatPasteFailed(text) }
        pasteText(text)
        scrollOffset = 0
        invalidate()
    }

    /// The text would have been lost: it goes on the clipboard, and a card says so.
    func chatPasteFailed(_ text: String) {
        setClipboard(text)
        _ = MessageBeep(UINT(0x30))
        TerminalWindow.postNotice(NoticeRules.Card(title: "Couldn't paste into the chat", mark: .failed,
                                                   lines: [tabTitle, "It's on the clipboard, ready for Ctrl+V."]), about: self)
    }

    /// Whether text is waiting to be pasted into a chat starting here: for tests.
    var isWaitingToPasteIntoChat: Bool { chatPaste != nil }

    // MARK: - A command's buttons, and picking several, as on the Mac

    /// Commands picked with Ctrl+click (the Mac's ⌘-click), by id, in the order picked; empty with one or none (the one
    /// is `selectedStop`).
    private(set) var pickedBlocks: [Int] = []
    /// The finished command under the pointer, which shows its badge and buttons.
    private var hoveredBlock: Int?
    /// Where the buttons and the bar's parts were drawn this frame, and the one under the pointer.
    private var blockButtons: [(rect: UIRect, part: String, block: Int)] = []
    private var hoveredBlockButton: String?
    /// The command whose output was just copied: its button says "Copied" a moment.
    private var copiedBlock: Int?

    private func entry(_ b: Block) -> String { BlockActions.entry(command: b.command, output: outputText(b)) }

    private var picked: [Block] { BlockActions.chronological(terminal.blocks.filter { pickedBlocks.contains($0.id) }) }
    private var pickedTranscript: String { BlockActions.transcript(picked.map(entry)) }

    /// Copy All, from the bar or Ctrl+Alt+C: every picked command with its output, oldest first.
    func copyPicked() {
        guard !pickedBlocks.isEmpty else { return }
        setClipboard(pickedTranscript)
    }

    /// Ctrl+click on a finished command: in or out of the picked ones. The one picked before (outlined) starts them off.
    private func togglePicked(_ b: Block) {
        var list = pickedBlocks
        if list.isEmpty, case .block(let id, _)? = selectedStop { list = [id] }
        list = BlockActions.toggle(b.id, in: list)
        if list.count <= 1 {
            pickedBlocks = []
            selectedStop = list.first.flatMap { id in terminal.blocks.first { $0.id == id } }.map { .block(id: $0.id, line: $0.promptLine) }
        } else {
            pickedBlocks = list
            selectedStop = .block(id: b.id, line: b.promptLine)
        }
        invalidate()
    }

    /// The buttons, the bar, Ctrl+click and the pointer over a command. True when it dealt with the mouse.
    private func blockMouse(_ message: UINT, x: Float, y: Float, line: Int, col: Int) -> Bool {
        let on = blockButtons.first { $0.rect.contains(x, y) }
        let key = on.map { "\($0.block):\($0.part)" }
        if message == Win.WM_MOUSEMOVE, !selecting {
            let under = terminal.usingAlt ? nil : terminal.blockContaining(line).flatMap { BlockActions.pickable($0) ? $0.id : nil }
            // Over its buttons the command stays the one hovered.
            let hovered = on?.block ?? under
            if hovered != hoveredBlock || key != hoveredBlockButton {
                hoveredBlock = hovered
                hoveredBlockButton = key
                invalidate()
            }
        }
        if let on, message == Win.WM_LBUTTONDOWN {
            pressBlockButton(on.part, block: on.block, at: on.rect)
            return true
        }
        if on != nil { return message != Win.WM_MOUSEMOVE }
        // Ctrl+click on a finished command, not on a link: picks it as well, or puts it down.
        if message == Win.WM_LBUTTONDOWN, isDown(Win.VK_CONTROL), !terminal.usingAlt, link(atLine: line, col: col) == nil,
           let b = terminal.blockContaining(line), b.state == .finished, terminal.agentTurn(containing: line) == nil {
            togglePicked(b)
            return true
        }
        return false
    }

    private func pressBlockButton(_ part: String, block id: Int, at rect: UIRect) {
        switch part {
        case "copy":
            guard let b = terminal.blocks.first(where: { $0.id == id }) else { return }
            setClipboard(entry(b))
            copiedBlock = id
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.host?.runOnWindowThreadPublic {
                    guard let self, self.copiedBlock == id else { return }
                    self.copiedBlock = nil
                    self.invalidate()
                }
            }
        case "send":
            guard let b = terminal.blocks.first(where: { $0.id == id }) else { return }
            host?.showSendToChat(text: BlockActions.transcript([entry(b)]), from: self, under: rect)
        case "all-copy": copyPicked()
        case "all-send": host?.showSendToChat(text: pickedTranscript, from: self, under: rect)
        case "all-clear": pickedBlocks = []; selectedStop = nil
        default: break
        }
        invalidate()
    }

    /// After a send: nothing stays picked, as on the Mac.
    func sentToChat() {
        pickedBlocks = []
        invalidate()
    }

    /// Each command's badge and buttons (see BlockButtonsView).
    private func drawBlockButtons() {
        let s = Float(GetDpiForWindow(hwnd)) / 96
        let stop: Int? = { if case .block(let id, _)? = selectedStop { return id }; return nil }()
        let view = BlockButtonsView(canvas: canvas, terminal: terminal, scale: s, row: { [unowned self] in self.row(ofLine: $0) },
                                    picked: Set(pickedBlocks), outlined: stop, hovered: hoveredBlock, hoveredButton: hoveredBlockButton, copied: copiedBlock)
        blockButtons = blockButtons.filter { $0.part.hasPrefix("all-") } + view.draw()
    }

    /// Over several picked commands: the bar at the bottom right (see BlockButtonsView).
    private func drawSelectionBar() {
        blockButtons.removeAll { $0.part.hasPrefix("all-") }
        // Picked ones that have since gone (out of what's kept) don't count.
        let live = pickedBlocks.filter { id in terminal.blocks.contains { $0.id == id } }
        if live.count != pickedBlocks.count { pickedBlocks = live.count > 1 ? live : [] }
        guard pickedBlocks.count > 1, let area = canvas.terminalArea else { return }
        blockButtons += BlockButtonsView.drawSelectionBar(count: pickedBlocks.count, hovered: hoveredBlockButton, canvas: canvas, area: area,
                                                          scale: Float(GetDpiForWindow(hwnd)) / 96)
    }

    /// Over a command's Copy output or Send to chat, or the picked commands' bar: the arrow shows there, not the I-beam.
    func isOverBlockButton(x: Float, y: Float) -> Bool { blockButtons.contains { $0.rect.contains(x, y) } }

    /// For tests: the buttons drawn last, by part ("copy", "send", "all-copy"…).
    func blockButtonRect(_ part: String) -> UIRect? { blockButtons.first { $0.part == part }?.rect }
    var pickedCount: Int { pickedBlocks.count }
    /// For tests: a spot on the first line of the command that ran `command`, a few cells in.
    func spot(onCommand command: String) -> UIRect? {
        guard let b = terminal.blocks.last(where: { $0.command == command && $0.state == .finished }), let r = row(ofLine: b.promptLine),
              r >= 0, r < terminal.rows else { return nil }
        let m = canvas.metrics
        return UIRect(x: canvas.contentX + 4 * m.cellWidth, y: canvas.contentY + Float(r) * m.cellHeight, width: m.cellWidth, height: m.cellHeight)
    }
    /// For tests: Ctrl+click on the command that ran `command`.
    func togglePickedForTest(command: String) {
        if let b = terminal.blocks.last(where: { $0.command == command && $0.state == .finished }) { togglePicked(b) }
    }

    // MARK: - Collapsed output, as the Mac's Shift-Command-E

    /// Lines hidden under collapsed commands (finished ones), in order and merged.
    private(set) var hiddenRanges: [ClosedRange<Int>] = []
    /// Where "⋯ N lines hidden" was drawn this frame, for each collapsed command showing.
    private var collapsedChips: [(rect: UIRect, block: Int)] = []

    private func updateHidden() {
        guard !terminal.usingAlt else { hiddenRanges = []; return }
        let first = terminal.firstAbs
        var ranges: [ClosedRange<Int>] = []
        for b in terminal.blocks where b.collapsed && b.state == .finished {
            guard let o = b.outputLine, let e = b.endLine, e >= o, e >= first else { continue }
            ranges.append(max(o, first)...e)
        }
        // Claude Code's edit diffs, shown in the files-changed panel instead, as on the Mac.
        ranges += agentEditDiffs().filter { $0.upperBound >= first }.map { max($0.lowerBound, first)...$0.upperBound }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Int>] = []
        for r in ranges {
            if let last = merged.last, r.lowerBound <= last.upperBound + 1 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        hiddenRanges = merged
    }

    /// The diffs Claude Code printed under its edits here, worked out again at most every 0.3 s while output comes (it
    /// reads the session's whole output).
    private var editDiffs: (ranges: [ClosedRange<Int>], key: String, at: Date) = ([], "", .distantPast)

    private func agentEditDiffs() -> [ClosedRange<Int>] {
        guard AppSettings.shared.filesChangedPill, AppSettings.shared.hideAgentEditDiffs, sshArguments == nil else { return [] }
        let key = "\(terminal.firstAbs) \(terminal.lastAbs) \(terminal.blocks.count) \(lastOutputAt.timeIntervalSince1970)"
        if key == editDiffs.key || Date().timeIntervalSince(editDiffs.at) < 0.3 { return editDiffs.ranges }
        var out: [ClosedRange<Int>] = []
        for b in terminal.blocks where b.isAgentSession || (b.state == .running && agent?.kind == .claude) {
            out += terminal.agentEditDiffRanges(in: b)
        }
        editDiffs = (out, key, Date())
        return out
    }

    private var hiddenCount: Int { hiddenRanges.reduce(0) { $0 + $1.count } }
    /// Every line that shows, scrollback and screen, less what's collapsed.
    private var totalDisplayLines: Int { terminal.usingAlt ? terminal.rows : terminal.scrollback.count + terminal.rows - hiddenCount }
    /// How far up it scrolls.
    var maxScroll: Int { max(totalDisplayLines - terminal.rows, 0) }

    private func displayToAbs(_ d: Int) -> Int {
        var a = terminal.firstAbs + d
        for h in hiddenRanges {
            if h.lowerBound <= a { a += h.count } else { break }
        }
        return a
    }

    /// Nil for a line that's hidden.
    private func absToDisplay(_ a: Int) -> Int? {
        var hidden = 0
        for h in hiddenRanges {
            if h.upperBound < a { hidden += h.count } else if h.lowerBound <= a { return nil } else { break }
        }
        return a - terminal.firstAbs - hidden
    }

    /// The line on a screen row, nil past the end. With nothing collapsed, rows run on from the top as they always have.
    func line(atRow r: Int) -> Int? {
        guard !hiddenRanges.isEmpty else { return terminal.screenTopAbs - scrollOffset + r }
        let d = max(totalDisplayLines - terminal.rows - scrollOffset, 0) + r
        return d < totalDisplayLines ? displayToAbs(d) : nil
    }

    /// The row a line is on (off the screen above or below as it may be), nil when it's hidden.
    func row(ofLine a: Int) -> Int? {
        guard !hiddenRanges.isEmpty else { return a - (terminal.screenTopAbs - scrollOffset) }
        guard let d = absToDisplay(a) else { return nil }
        return d - max(totalDisplayLines - terminal.rows - scrollOffset, 0)
    }

    /// The line the overlays (pasted images, code boxes) count rows from: up from the bottom row, which runs on
    /// unbroken below any collapsed output in view.
    private var overlayTop: Int {
        guard !hiddenRanges.isEmpty else { return terminal.screenTopAbs - scrollOffset }
        return (line(atRow: terminal.rows - 1) ?? terminal.lastAbs) - (terminal.rows - 1)
    }

    /// Ctrl+Shift+E, as the Mac's Shift-Command-E: the picked command's output (or the last's) hidden or shown again.
    @discardableResult
    func toggleCollapse() -> Bool {
        if chat.shown { chat.toggleFold(); return true }
        guard !terminal.usingAlt, let b = targetBlock, b.state == .finished, b.hasOutput else { return false }
        b.collapsed.toggle()
        selectedStop = .block(id: b.id, line: b.promptLine)
        updateHidden()
        reveal(line: b.promptLine)
        invalidate()
        return true
    }

    func setAllCollapsed(_ on: Bool) {
        if chat.shown { return chat.foldAll(on) }
        for b in terminal.blocks where b.state == .finished && (on ? b.hasOutput : true) { b.collapsed = on }
        if !on { for b in terminal.blocks { b.collapsed = false } }
        updateHidden()
        scrollOffset = min(scrollOffset, maxScroll)
        invalidate()
    }

    /// "⋯ N lines hidden" after each collapsed command on screen, as the Mac shows it; a click opens it again.
    /// Where each prompt's "✎ N files changed" was drawn this frame, and its prompt.
    private var promptChips: [(rect: UIRect, prompt: String)] = []

    /// On the box of a prompt you sent that changed files (see PromptChangesPanel): a chip at its right saying how many,
    /// which opens the files-changed panel at that prompt, as on the Mac.
    private func drawPromptChangeChips(top: Int) {
        guard AppSettings.shared.filesChangedPill, agent?.kind == .claude, sshArguments == nil, !terminal.usingAlt,
              !promptChanges.entries.isEmpty else { return }
        let bottom = line(atRow: terminal.rows - 1) ?? top + terminal.rows - 1
        let bands = PromptBands.find({ terminal.line(abs: $0) }, from: max(top - 40, terminal.firstAbs), through: bottom)
        let m = canvas.metrics, s = dpiScale, c = canvas.raw, fg = TerminalPalette.foreground
        let px = max(10, Float(AppSettings.shared.fontSize) - 2.5) * s * 1.33
        let right = canvas.contentX + Float(terminal.cols) * m.cellWidth + 4 * s
        for b in bands {
            guard let r0 = (b.first...b.last).lazy.compactMap({ self.row(ofLine: $0) }).first(where: { $0 >= 0 && $0 < self.terminal.rows }) else { continue }
            let typed = (b.first...b.last).compactMap { terminal.line(abs: $0)?.text() }.joined(separator: " ")
            guard let entry = promptChanges.entry(matching: typed), !entry.files.isEmpty else { continue }
            let n = entry.files.count
            let text = "\(n) file\(n == 1 ? "" : "s") changed", units = Array(text.utf16)
            let tw = sol_canvas_measure_label(c, units, Int32(units.count), px, 0).rounded(.up)
            let h = (px * 1.25 + 4 * s).rounded(), w = (tw + px + 18 * s).rounded()
            let rect = UIRect(x: (right - w - 8 * s).rounded(), y: (canvas.contentY + Float(r0) * m.cellHeight + (m.cellHeight - h) / 2).rounded(), width: w, height: h)
            let hot = hoverPromptChip == entry.prompt.id
            sol_canvas_fill_rounded(c, rect.x, rect.y, rect.width, rect.height, 5 * s, TerminalPalette.surface, 1)
            if hot { sol_canvas_fill_rounded(c, rect.x, rect.y, rect.width, rect.height, 5 * s, fg, 0.08) }
            sol_canvas_draw_icon(c, rect.x + 7 * s, rect.y, px, rect.height, 0xE70F, px * 0.75, fg, hot ? 0.85 : 0.55)
            sol_canvas_draw_label(c, rect.x + 7 * s + px + 3 * s, rect.y, tw + 2, rect.height, units, Int32(units.count), px, 0, fg, hot ? 0.85 : 0.55)
            promptChips.append((rect, entry.prompt.id))
        }
    }

    /// The prompt chip under the pointer.
    private var hoverPromptChip: String?

    /// Whether a point is on a prompt's "files changed" chip: the pointer becomes a hand there.
    func isOverPromptChip(x: Float, y: Float) -> Bool { promptChips.contains { $0.rect.contains(x, y) } }

    private func drawCollapsedChips() {
        collapsedChips = []
        guard !hiddenRanges.isEmpty else { return }
        let m = canvas.metrics, s = Float(GetDpiForWindow(hwnd)) / 96
        for b in terminal.blocks where b.collapsed && b.state == .finished {
            guard let o = b.outputLine, let e = b.endLine, e >= o else { continue }
            let at = b.commandLine ?? b.promptLine
            guard let r = row(ofLine: max(o - 1, at)), r >= 0, r < terminal.rows, let line = terminal.line(abs: max(o - 1, at)) else { continue }
            let text = "\u{22EF} \(e - o + 1) line\(e - o == 0 ? "" : "s") hidden", units = Array(text.utf16)
            let pixels = max(10 * s, m.cellHeight * 0.62)
            let tw = sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels, 1)
            let ph = (pixels * 1.45).rounded(), pw = (tw + 14 * s).rounded()
            let used = line.text().trimmingCharacters(in: .whitespaces).isEmpty ? 0 : line.text().count
            let px = min(canvas.contentX + Float(used + 2) * m.cellWidth, canvas.contentX + Float(terminal.cols) * m.cellWidth - pw).rounded()
            let py = (canvas.contentY + Float(r) * m.cellHeight + (m.cellHeight - ph) / 2).rounded()
            sol_canvas_fill_rounded(canvas.raw, px, py, pw, ph, ph / 2, TerminalPalette.accent, 0.16)
            sol_canvas_draw_label(canvas.raw, px + 7 * s, py, tw + 2, ph, units, Int32(units.count), pixels, 1, TerminalPalette.accent, 1)
            collapsedChips.append((UIRect(x: px, y: py, width: pw, height: ph), b.id))
        }
    }

    // MARK: - Clear Buffer, Refresh Tab, and commands put at the prompt

    /// PowerShell, Git Bash and WSL's bash redraw their prompt at the top for Ctrl+L.
    private var shellClearsWithCtrlL: Bool {
        guard sshArguments == nil, let shell else { return false }
        return shell.isPowerShell || shell.id == "git-bash" || shell.id.hasPrefix("wsl:")
    }

    /// Ctrl+Shift+K, as the Mac's Command-K: everything above the prompt goes. At a shell that redraws its prompt for
    /// Ctrl+L, the screen too, the prompt at the top (the shell's redraw keeps ConPTY's copy of the screen agreeing);
    /// elsewhere, only what's scrolled off the top. Nothing in a full-screen program.
    @discardableResult
    func clearBuffer() -> Bool {
        guard !terminal.usingAlt else { return false }
        selection = nil
        selectedStop = nil
        scrollOffset = 0
        if atPrompt && shellClearsWithCtrlL {
            terminal.clearBuffer()
            write([0x0C])
        } else {
            terminal.clearScrollback()
        }
        if findBar != nil { runFind() }
        invalidate()
        return true
    }

    /// Refresh Tab, as the Mac's Command-R: the program redraws, for a screen that got garbled. A resize a column narrower
    /// and back has ConPTY and the program draw everything again; what's running carries on.
    func refreshDisplay() {
        invalidate()
        guard let pty, terminal.cols > 2 else { return }
        pty.resize(cols: terminal.cols - 1, rows: terminal.rows)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.host?.runOnWindowThreadPublic {
                guard let self else { return }
                self.pty?.resize(cols: self.terminal.cols, rows: self.terminal.rows)
                self.invalidate()
            }
        }
    }

    /// At a prompt, or in an ssh session (whose prompt Solanum may not see), outside full-screen programs: where a
    /// command can be put to edit or run.
    var canTakeCommand: Bool { !terminal.usingAlt && (atPrompt || sshArguments != nil) }

    /// Replaces what's typed at the prompt with `command`, and runs it with `run`: Esc clears the line in PowerShell and
    /// Command Prompt, Ctrl+E Ctrl+U in bash and zsh (WSL, Git Bash, a host over ssh). False when it can't go there.
    @discardableResult
    func putCommand(_ command: String, run: Bool) -> Bool {
        guard canTakeCommand else { return false }
        let clears = sshArguments == nil && (shell?.isPowerShell == true || shell?.id == "cmd") ? "\u{1b}" : "\u{05}\u{15}"
        input(Array(clears.utf8))
        pasteText(command)
        if run { input([0x0D]) }
        scrollOffset = 0
        invalidate()
        return true
    }

    /// The picked command, or the last that finished: for saving as a snippet.
    var commandForSnippet: String? {
        guard let b = targetBlock, !b.command.isEmpty else { return nil }
        return b.command
    }

    /// Commands for Command History, most recent first: the shell's own history file, and what was run in Solanum; on
    /// an ssh host, its bash and zsh history.
    func commandHistory(also session: [String], _ done: @escaping ([String]) -> Void) {
        if let remote, sshArguments != nil {
            let n = HistoryFile.limit
            remote.run("tail -n \(n) ~/.bash_history 2>/dev/null; tail -n \(n) ~/.zsh_history 2>/dev/null", timeout: 10) { [weak self] text, _ in
                let found = HistoryFile.newestFirst(HistoryFile.parse(text ?? ""))
                self?.host?.runOnWindowThreadPublic { done(found) }
            }
            return
        }
        let env = ProcessInfo.processInfo.environment
        var fromFile: [String] = []
        if shell?.isPowerShell ?? true, let appData = env["APPDATA"] {
            let path = appData + "\\Microsoft\\Windows\\PowerShell\\PSReadLine\\ConsoleHost_history.txt"
            if let data = FileManager.default.contents(atPath: path) { fromFile = HistoryFile.parsePowerShell(String(decoding: data, as: UTF8.self)) }
        } else if shell?.id == "git-bash", let home = env["USERPROFILE"] {
            if let data = FileManager.default.contents(atPath: home + "\\.bash_history") { fromFile = HistoryFile.parse(String(decoding: data, as: UTF8.self)) }
        }
        done(HistoryFile.newestFirst(fromFile + session))
    }

    // MARK: - For tests

    func type(_ text: String) {
        for unit in text.utf16 { PostMessageW(hwnd, Win.WM_CHAR, WPARAM(unit), 0) }
    }

    /// Seconds since the program last printed anything, for tests.
    var lastOutputAge: TimeInterval { Date().timeIntervalSince(lastOutputAt) }

    /// The selected text, for tests.
    var selectedTextForTesting: String? { selection.map(selectedText) }

    /// A plain click on a cell of the screen.
    func click(col: Int, row: Int) {
        let m = canvas.metrics
        let x = Int(canvas.contentX + (Float(col) + 0.1) * m.cellWidth), y = Int(canvas.contentY + (Float(row) + 0.5) * m.cellHeight)
        let position = LPARAM(x & 0xFFFF) | (LPARAM(y & 0xFFFF) << 16)
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDOWN, 1, position)
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, position)
    }

    /// Drags the mouse from one cell to another, selecting what's between.
    /// `last`: does something around the last move (for tests of what that draws), which it makes itself.
    func drag(fromCol: Int, fromRow: Int, toCol: Int, toRow: Int, last: ((_ move: () -> Void) -> Void)? = nil) {
        let m = canvas.metrics
        func position(_ col: Int, _ row: Int) -> LPARAM {
            let x = Int(canvas.contentX + (Float(col) + 0.1) * m.cellWidth), y = Int(canvas.contentY + (Float(row) + 0.5) * m.cellHeight)
            return LPARAM(x & 0xFFFF) | (LPARAM(y & 0xFFFF) << 16)
        }
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDOWN, Win.MK_LBUTTON, position(fromCol, fromRow))
        if let last {
            _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, Win.MK_LBUTTON, position(toCol - 3, toRow))
            last { _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, Win.MK_LBUTTON, position(toCol, toRow)) }
        } else {
            _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, Win.MK_LBUTTON, position(toCol, toRow))
        }
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, position(toCol, toRow))
    }

    func drag(fromCol: Int, toCol: Int, row: Int) { drag(fromCol: fromCol, fromRow: row, toCol: toCol, toRow: row) }

    func pressEscape() { PostMessageW(hwnd, Win.WM_KEYDOWN, WPARAM(Win.VK_ESCAPE), 0) }

    var hasSelection: Bool { selection != nil }

    func pressBackspace() { PostMessageW(hwnd, Win.WM_KEYDOWN, WPARAM(Win.VK_BACK), 0) }

    var shellProcessID: DWORD { pty?.processID ?? 0 }

    func pressEnter() { PostMessageW(hwnd, Win.WM_KEYDOWN, WPARAM(Win.VK_RETURN), 0) }

    var isSettlingResize: Bool { lastResize != nil }

    /// The row the cursor is on, as far as what's on screen goes.
    var cursorRowText: String { terminal.screen[terminal.cursorY].text() }

    /// The text as it was written, with lines the window wrapped joined up again.
    var logicalText: String {
        var out = ""
        for line in terminal.scrollback.toArray() + terminal.screen {
            out += line.text(trim: !line.wrapped)
            if !line.wrapped { out += "\n" }
        }
        return out
    }

    /// The rows as they show, collapsed output left out: for tests.
    var shownRowsText: String {
        updateHidden()
        return (0..<terminal.rows).compactMap { line(atRow: $0).flatMap { terminal.line(abs: $0)?.text() } }.joined(separator: "\n")
    }

    /// How many "⋯ N lines hidden" chips showed in the last frame: for tests.
    var collapsedChipCount: Int { collapsedChips.count }

    var visibleText: String {
        (terminal.scrollback.toArray().map { $0.text() } + terminal.screen.map { $0.text() }).joined(separator: "\n")
    }

    // MARK: - TerminalDelegate

    func terminalSend(_ bytes: [UInt8]) { pty?.write(bytes) }

    func terminalTitleChanged(_ t: Terminal) { host?.paneDetailsChanged(self) }

    func terminalCwdChanged(_ t: Terminal) {
        sshChanged()
        host?.paneDetailsChanged(self)
    }

    func terminalBell(_ t: Terminal) {
        if !(host?.isFocused ?? false) { flashTaskbarButton(hwnd) }
        if AppSettings.shared.audibleBell { MessageBeep(0) }
    }

    func terminalClipboardWrite(_ t: Terminal, text: String) { setClipboard(text) }
    func terminalScreenSwitched(_ t: Terminal) { scrollOffset = 0 }
    func terminalSyncEnded(_ t: Terminal) { invalidate() }

    func terminalColor(_ t: Terminal, code: Int) -> (UInt8, UInt8, UInt8) {
        switch code {
        case 10: return TerminalPalette.tuple(TerminalPalette.foreground)
        case 11: return TerminalPalette.tuple(TerminalPalette.background)
        case 12: return TerminalPalette.tuple(TerminalPalette.cursor)
        default: return TerminalPalette.tuple(TerminalPalette.indexed(min(max(code - 256, 0), 255)))
        }
    }

    func terminalPixelSize(_ t: Terminal) -> (width: Int, height: Int) {
        let m = canvas.metrics
        return (Int(Float(t.cols) * m.cellWidth), Int(Float(t.rows) * m.cellHeight))
    }
}

/// What's known of a folder's git repository, for the status bar.
final class TabGit {
    var info: GitInfo?
    /// What git's doing there ("Pulling…").
    var busy: String?
    /// The folder this is about.
    var key: String?
    var checkedAt = Date.distantPast
    /// Outside a repository, as on the Mac: the one repository inside the folder, which the bar follows as if the folder
    /// were it (its top folder), or with two or more inside, those (the bar's "3 repos" lists them).
    var following: String?
    var repos: [GitRepoSummary] = []
}
