import AppKit
import UserNotifications

// GridPos is in Core/CodeBoxFinder.swift, shared with Windows.

struct Selection: Equatable {
    enum Mode { case char, word, line }
    var mode: Mode
    var aStart: GridPos, aEnd: GridPos
    var hStart: GridPos, hEnd: GridPos
    var start: GridPos { min(aStart, hStart) }
    var end: GridPos { max(aEnd, hEnd) }
    /// Top rule of Claude Code's input box, when the selection lies inside it: the box is redrawn lower down
    /// whenever Claude prints above it, and the selection moves with it (see `followInputBox`).
    var inputBoxTop: Int?
    /// ⌥-drag: the columns between the two ends on every line between them, not running text.
    var rect = false
    /// A rectangular selection's columns.
    var cols: ClosedRange<Int> { min(aStart.col, hStart.col)...max(aEnd.col, hEnd.col) }
}

// SearchMatch and SearchScope are Core's (TerminalSearch.swift), shared with Windows.

/// Pre-resolved CGColors for the current theme.
final class RenderPalette {
    let theme: Theme
    let fg: CGColor
    let bg: CGColor
    let cursor: CGColor
    let cursorText: CGColor
    let selection: CGColor
    let accent: CGColor
    let match: CGColor
    let matchCurrent: CGColor
    let matchText: CGColor
    let ansi: [CGColor]
    let boldIsBright: Bool
    private var rgbCache: [UInt32: CGColor] = [:]
    /// Text too faint against its background is adjusted (see `readable`): light themes only, since programs
    /// mostly pick their colors for dark backgrounds.
    let adjustsContrast: Bool
    /// What default-background text is measured against: on a gradient, its end closest to the text, the hardest to read on.
    private let contrastBase: CGColor
    private struct ContrastKey: Hashable {
        let fg: ObjectIdentifier, bg: ObjectIdentifier?, dim: Bool
    }
    /// The colors are kept alongside the result so their identities in the key stay theirs.
    private var contrastCache: [ContrastKey: (fg: CGColor, bg: CGColor?, out: CGColor)] = [:]

    init(theme: Theme, boldIsBright: Bool) {
        self.theme = theme
        self.boldIsBright = boldIsBright
        adjustsContrast = Config.shared.minimumContrast && !theme.isDark
        contrastBase = (theme.background2.map { $0.luminance < theme.background.luminance ? $0 : theme.background } ?? theme.background).cgColor
        fg = theme.foreground.cgColor
        bg = theme.background.cgColor
        cursor = theme.cursor.cgColor
        cursorText = theme.background.cgColor
        selection = theme.selection.cgColor
        accent = theme.accent.cgColor
        match = theme.yellow.withAlphaComponent(0.35).cgColor
        matchCurrent = NSColor(hex: "#FF9F1C").cgColor
        matchText = NSColor.black.cgColor
        ansi = (0..<256).map { theme.paletteColor($0).cgColor }
    }

    /// `fg`, darkened or lightened just enough to read over `bg` (nil: the window's background), its hue kept.
    /// Text the same color as its background stays that way: that's how programs hide it. `dim` text is drawn at
    /// half strength (so asks less of the color, and is measured as it'll look).
    func readable(_ fg: CGColor, over bg: CGColor?, dim: Bool) -> CGColor {
        let key = ContrastKey(fg: ObjectIdentifier(fg), bg: bg.map { ObjectIdentifier($0) }, dim: dim)
        if let hit = contrastCache[key] { return hit.out }
        let out = Self.adjusted(fg, over: bg ?? contrastBase, minimum: dim ? Self.minimumDimContrast : Self.minimumContrast, dim: dim)
        if contrastCache.count > 4096 { contrastCache.removeAll() }
        contrastCache[key] = (fg, bg, out)
        return out
    }

    static let minimumContrast: CGFloat = 4.5
    static let minimumDimContrast: CGFloat = 3

    static func rgb(_ c: CGColor) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB), let p = c.converted(to: srgb, intent: .defaultIntent, options: nil)?.components,
              p.count >= 3 else { return nil }
        return (p[0], p[1], p[2])
    }

    /// WCAG relative luminance.
    private static func luminance(_ c: (r: CGFloat, g: CGFloat, b: CGFloat)) -> CGFloat {
        func lin(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
    }

    /// WCAG contrast ratio, from 1 (the same) to 21 (black on white).
    static func contrast(_ a: CGColor, _ b: CGColor) -> CGFloat {
        guard let x = rgb(a), let y = rgb(b) else { return 21 }
        let l1 = luminance(x), l2 = luminance(y)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    static func adjusted(_ fg: CGColor, over bg: CGColor, minimum: CGFloat, dim: Bool) -> CGColor {
        guard let f = rgb(fg), let b = rgb(bg), f != b else { return fg }
        // Toward black on a light background, white on a dark one; the least mix that's enough.
        let to: CGFloat = luminance(b) > 0.18 ? 0 : 1
        func color(_ t: CGFloat) -> (r: CGFloat, g: CGFloat, b: CGFloat) { (f.r + (to - f.r) * t, f.g + (to - f.g) * t, f.b + (to - f.b) * t) }
        func ratio(_ c: (r: CGFloat, g: CGFloat, b: CGFloat)) -> CGFloat {
            // Dim text is drawn at half strength over its background.
            let shown = dim ? (r: (c.r + b.r) / 2, g: (c.g + b.g) / 2, b: (c.b + b.b) / 2) : c
            let l1 = luminance(shown), l2 = luminance(b)
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }
        guard ratio(f) < minimum else { return fg }
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<12 {
            let t = (lo + hi) / 2
            if ratio(color(t)) < minimum { lo = t } else { hi = t }
        }
        let c = color(hi)
        return CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
    }

    @inline(__always) func color(_ code: UInt32, bold: Bool = false) -> CGColor {
        switch code >> 24 {
        case 1:
            var i = Int(code & 0xFF)
            if bold && boldIsBright && i < 8 { i += 8 }
            return ansi[i]
        case 2:
            if let c = rgbCache[code] { return c }
            let c = CGColor(srgbRed: CGFloat((code >> 16) & 0xFF) / 255, green: CGFloat((code >> 8) & 0xFF) / 255,
                            blue: CGFloat(code & 0xFF) / 255, alpha: 1)
            if rgbCache.count > 4096 { rgbCache.removeAll() }
            rgbCache[code] = c
            return c
        default:
            return fg
        }
    }
}

final class TerminalView: NSView, TerminalDelegate {
    let terminal: Terminal
    private(set) var pty: PTYProcess?
    /// Whether its shell has been started (a hidden file tab's terminal starts only when shown).
    var hasStarted: Bool { started }
    weak var tab: TabSession?
    private let initialDirectory: String?
    private var started = false
    private(set) var exited = false

    var fonts = FontSet.current { didSet { textAttributes = Self.textAttributes(fonts) } }
    /// `fonts.attrs` as Core Text takes them: as Swift dictionaries they'd be converted again for every string drawn.
    private lazy var textAttributes = Self.textAttributes(fonts)
    private static func textAttributes(_ f: FontSet) -> [CFDictionary] { f.attrs.map { NSDictionary(dictionary: $0) } }
    var palette = RenderPalette(theme: Config.shared.theme, boldIsBright: Config.shared.boldIsBright)
    var padX: CGFloat { Config.shared.padding }
    /// Under Claude Code's header (its name and the Chat | Terminal switch), while that's showing.
    var padTop: CGFloat { 10 + (chat?.headerInset ?? 0) }
    let padBottom: CGFloat = 6

    // View state
    var scrollOffset = 0 {
        // Anything else moving the view (typing, the wheel, the scrollbar) ends a glide in progress.
        // (Re-assigning the same value, as clamping on every redraw does, isn't moving it.)
        didSet { if scrollOffset != oldValue && !glideIsSetting && scrollGlide != nil { endGlide() } }
    }
    /// A programmatic scroll gliding to `to` (lines from the bottom; fractional while moving).
    private var scrollGlide: (from: CGFloat, to: CGFloat, start: CFTimeInterval, duration: CFTimeInterval)?
    private var scrollGlideTimer: Timer?
    private var glideIsSetting = false
    /// While a glide is between whole lines, the content is drawn this far (points) above where `scrollOffset`
    /// puts it.
    private(set) var scrollPixelShift: CGFloat = 0
    var scrollAccum: CGFloat = 0
    var ignoreScrollMomentum = false
    var selection: Selection? {
        didSet {
            guard !followingInputBox else { return }
            let anchor = selection.flatMap(inputBoxAnchor)
            selection?.inputBoxTop = anchor
        }
    }
    private var followingInputBox = false
    /// A selection made in the text being typed with ⇧ and the arrows: its stops (see `InputText`) and the selection
    /// it made, so the next ⇧-arrow carries on from its moving end while that selection is still the one shown.
    var keySelection: (anchor: Int, head: Int, made: Selection?)?
    /// The selected commands, in the order they were picked: one from a click, more with ⌘-click.
    var selectedBlocks: [Block] = [] { didSet { updateSelectionBar() } }
    /// The one a single selection is on (for several, the last picked).
    var selectedBlock: Block? {
        get { selectedBlocks.last }
        set { selectedBlocks = newValue.map { [$0] } ?? [] }
    }
    func isSelected(_ b: Block) -> Bool { selectedBlocks.contains { $0 === b } }
    /// Prompt line of the selected agent turn (see AgentTurns.swift).
    var selectedTurnLine: Int?
    /// Prompt lines of agent turns whose responses are collapsed.
    var collapsedTurns = Set<Int>()
    var hoverBlock: Block?
    var rowMap: [Int] = []
    var hiddenRanges: [ClosedRange<Int>] = []
    var searchMatches: [SearchMatch] = []
    var matchesByLine: [Int: [Int]] = [:]
    var currentMatch = -1
    var searchQuery = ""
    var searchScope = SearchScope.all
    var searchBar: SearchBar?
    /// "Files changed this prompt" (PromptChangesPanel), once Claude Code has run here.
    private(set) var promptChanges: PromptChangesController?
    /// The window's "3 agents running" pill (see AgentsRunning): placed over this terminal while it's the focused one.
    var agentsPill: AgentsPillController? { (window?.windowController as? TerminalWindowController)?.agentsPillIfMade }
    /// The agent here finished, or stopped to ask something, while you weren't looking: what the agents pill says of it
    /// until you come to this tab (or it starts working again).
    var agentNote: AgentsRunning.Note? {
        didSet {
            AgentsRunning.shared.setNeedsRefresh()
            // Its tab's dot rings while there's news, as the edge strip's does.
            if (agentNote == nil) != (oldValue == nil) { (tab?.owner as? TabColumn)?.tabBar.needsDisplay = true }
        }
    }
    /// Claude Code's session here, looked up again every few seconds (/clear starts a new one), and the process it was
    /// looked up for.
    private var claudeSession: (pid: pid_t, id: String?, at: Date)?
    /// DevTools: the pane follows a transcript of the test's own, as if Claude Code ran here.
    var devPromptChanges = false
    var dimmed = false { didSet { if dimmed != oldValue { needsDisplay = true } } }
    var blinkOn = true
    private var blinkTimer: Timer?
    private var blinkWanted = false
    private var titleTimer: Timer?
    var lastScrollTime = Date.distantPast
    /// The scrollbar widens under the pointer and can be dragged; `scrollbarGrab` is where the thumb was
    /// grabbed (0…1 down its height) while a drag is on.
    var scrollbarHover = false
    var scrollbarGrab: CGFloat?
    var hoverJumpPill = false
    var bellFlash: CGFloat = 0
    var jumpPillRect: CGRect = .zero
    var collapseChips: [(CGRect, () -> Void)] = []
    /// The link under the pointer, its card (see Links.swift), and whether the pointer is on the card.
    var hoverURL: LinkHover?
    var linkCardRect: CGRect = .null
    var hoverLinkCard = false
    private(set) var remote: RemoteSession?
    private var remoteSyncWork: DispatchWorkItem?
    private var lastTitle = ""
    private var observers: [NSObjectProtocol] = []
    private var windowObservers: [NSObjectProtocol] = []

    // Mouse interaction state (used by the input extension)
    var mouseAnchor: GridPos?
    /// The input box's top when `mouseAnchor` was pressed inside Claude Code's input box (it follows the box too).
    var mouseAnchorBoxTop: Int?
    /// The screen cell under the pointer at the last drag event: the selection only changes when the pointer
    /// moves to another cell, not when the text moves under a still pointer.
    var lastDragCell: (col: Int, row: Int)?
    var didDrag = false
    /// This press went to a link or a button, so its release isn't a click on the terminal (which would select the block).
    var pressTaken = false
    var reportingMouse = false
    var lastReportedCell: (Int, Int)?
    /// A click waiting for the screen to settle before it's interpreted (see `whenCursorSettled`).
    var pendingClick: (() -> Void)?
    var pendingClickDeadline = Date.distantPast
    var pendingClickTimer: Timer?
    /// Arrow keys were sent to move the cursor and the program hasn't redrawn since.
    var awaitingCursorEcho = false
    /// While a selection in Claude Code's box is being removed: what follows it, keys typed meanwhile included.
    var afterSelectionDeleted: [() -> Void]?
    /// Text the input method is still composing (Chinese, Japanese, Korean, a dead key), drawn at the cursor.
    var markedText = ""
    var markedSelection = NSRange(location: 0, length: 0)
    /// The key being handed to the input method, for what it passes back (see `doCommand(by:)`).
    var keyEventForInput: NSEvent?
    var selectionDeleteGeneration = 0
    /// Output from a previous session, replayed above the new shell's first prompt.
    var restoredText: String?
    /// What this pane was restored from, saved again unchanged until its shell starts (a tab not shown yet
    /// would otherwise come back empty, and without its Claude Code conversation, after the next quit).
    var restoredFrom: PaneState?
    /// Names this pane's own shell history, kept across restarts (see `PaneState.history`).
    var historyID = UUID().uuidString
    /// Names this pane to Solanum's MCP server (Projects.swift), through SOLANUM_PANE_ID in its shell.
    var paneID = UUID().uuidString
    /// When the program last printed anything (see `whenOutputQuiet`).
    var lastOutputAt = Date.distantPast
    /// When a key was last typed here (Projects won't paste a report into a prompt being written).
    var lastKeyAt = Date.distantPast
    /// Claude Code here shown as a chat (ChatView), made when Claude Code first runs here.
    var chat: ChatController?
    var chatShown: Bool { chat?.shown == true }
    /// The coding agent running here and what it's doing (see AgentStatus.swift); nil when none.
    private(set) var agent: AgentInfo? {
        // The agents pill counts it (see AgentsRunning).
        didSet { if agent != oldValue { AgentsRunning.shared.setNeedsRefresh() } }
    }
    /// The agent last seen running, and one that exited with an error (shown as failed until another command runs).
    private var runningAgent: AgentKind?
    private var failedAgent: AgentKind?
    /// When the agent started its current stretch of work, and the pending check that it has really stopped.
    private var agentWorkingSince: Date?
    private var agentStopCheck: DispatchWorkItem?
    /// Code blocks and tables from Claude Code's replies, boxed with a Copy button (see CodeBoxes.swift).
    var codeBoxes: [CodeBox] = []
    /// Thumbnails over Claude Code's "[Image #N]" (see ImageChips.swift).
    let imageChipState = ImageChipState()
    /// Copy buttons drawn this frame, by index into `codeBoxes`.
    var codeCopyButtons: [(CGRect, Int)] = []
    var hoverCopyButton: Int?
    /// The box under the mouse: only its Copy button shows (they'd cover the line above each box otherwise).
    var hoverBox: Int?
    /// The box whose button shows "Copied" for a moment.
    var copiedBox: Int?
    /// "Copy output" on the hovered command's first line, and the block it just copied.
    var blockCopyButton: (rect: CGRect, block: Block)?
    var hoverBlockCopy = false
    /// "Send to chat" beside it (see AgentChats.swift).
    var blockSendButton: (rect: CGRect, block: Block)?
    var hoverBlockSend = false
    /// The bar offering Copy All and Send to Chat while several commands are selected.
    var selectionBar: BlockSelectionBar?
    /// Text waiting for an agent starting in this pane to be ready for it, until when, and what checks.
    var chatPaste: (text: String, deadline: Date, timer: Timer)?
    /// The send menu last shown, for DevTools.
    var devSendMenu: NSMenu?
    var copiedBlock: Block?
    /// Transcript sizes + screen extent at the last scan; a scan only runs when this changes.
    private var boxScanKey = ""
    private let codexIndex = CodexCodeSource()
    private var boxScanGeneration = 0
    /// ⌘⇧Z: the shell prompt's line (text, cursor offset) as it was before each ⌘Z, newest last. Memory only,
    /// and dropped as soon as anything else is sent to the shell (see `send`).
    var redoStack: [(text: String, cursor: Int)] = []
    /// Set while undo/redo is typing, so its own keystrokes don't clear `redoStack`.
    var typingUndoRedo = false
    /// What each row and the cursor showed when last drawn, and a key of everything else drawn (see Redraw.swift).
    var drawnRows: [DrawnRow] = []
    var drawnCursor = DrawnCursor()
    var drawnFrame: Int?
    /// The whole view is to be redrawn anyway, so there's no need to work out which rows changed.
    var fullRedrawPending = true
    /// Typed (with ↩) once the shell shows its first prompt, e.g. `ssh host` for a tab opened from the hosts menu.
    var pendingCommand: String?
    /// An agent typed the command now running (run_in_tab, open_tab): its finishing is the agent's to see, not news
    /// for you, so no corner card for it.
    var agentSentCommand = false
    /// The command an agent sent here last (open_tab, run_in_tab) and when: what's running, whatever the screen shows
    /// (AgentHold.tabCommand).
    var sentCommand: (command: String, at: Date)?
    /// False: `pendingCommand` is only typed, waiting for Return.
    var pendingCommandRuns = true
    /// The ssh session here lost its connection and nothing's been decided yet: where it was, how to log back in, and
    /// the command that ended it (another one finishing means this shell has moved on).
    private var lostSession: (host: String, command: String, block: Block?)?
    /// The ssh session whose connection this pane lost, while it's still lost: files opened from it offer to
    /// reconnect through this pane.
    private(set) var lostRemote: RemoteSession?
    /// The folder the lost session was in, shown on the card.
    private var lostDir: String?
    /// Reconnect is offered in one place at a time: the card in the window's corner while it's up (the pane wasn't on
    /// screen when the connection dropped), else the bar in the pane's corner.
    private var lostBar: ConnectionLostBar?
    private weak var lostNotice: CornerNoticeView?
    /// Logging back in was asked for; if that doesn't work out, the bar comes back.
    private var reconnecting = false
    /// Reconnect from the lost-connection card: it watches this pane for a password (or passphrase, or code) question
    /// and asks it in the card, so logging back in doesn't mean going to the tab (see `watchForSecret`).
    private var secretWatch: Timer?
    /// The line (absolute) of the question the card asked, and of the one last answered.
    private var secretAskedAt: Int?
    private var secretSentAt: Int?

    init(cwd: String?) {
        initialDirectory = cwd
        terminal = Terminal(cols: 80, rows: 24, scrollbackLimit: Config.shared.scrollback)
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.isOpaque = false
        terminal.delegate = self
        registerForDraggedTypes([.fileURL])
        observers.append(NotificationCenter.default.addObserver(forName: .solanumConfigChanged, object: nil, queue: .main) { [weak self] _ in
            self?.applyConfig()
        })
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        (observers + windowObservers).forEach { NotificationCenter.default.removeObserver($0) }
        blinkTimer?.invalidate()
        titleTimer?.invalidate()
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            super.needsDisplay = newValue
            if newValue { fullRedrawPending = true }
        }
    }
    override var isOpaque: Bool { false }

    func applyConfig() {
        fonts = FontSet.current
        palette = RenderPalette(theme: Config.shared.theme, boldIsBright: Config.shared.boldIsBright)
        terminal.setScrollbackLimit(Config.shared.scrollback)
        updateBlinkTimer()
        promptChanges?.applyTheme()
        agentsPill?.applyTheme()
        // The chat (its box's text, the chips in it, its cards) in the new colors.
        chat?.view.applyTheme()
        // The pills turned on or off (Settings › Preferences › Claude Code), and Claude's diffs folded or not with them.
        updatePromptChanges()
        AgentsRunning.shared.setNeedsRefresh()
        needsLayout = true
        needsDisplay = true
    }

    // MARK: - Process lifecycle

    private func startIfNeeded() {
        guard !started, bounds.width > 50, bounds.height > 30 else { return }
        started = true
        let (cols, rows) = gridSize()
        terminal.resize(cols: cols, rows: rows)
        if let text = restoredText {
            restoredText = nil
            Array(text.utf8).withUnsafeBufferPointer { terminal.feed($0) }
        }
        let cmd = ShellIntegration.launchCommand()
        var env = cmd.env
        env["SOLANUM_HISTFILE"] = ShellIntegration.historyFile(historyID)
        env["SOLANUM_PANE_ID"] = paneID
        // `claude` typed here is reminded of what's open in "Needs you" (Solanum's shell function, QuestionsHook).
        if let hook = Projects.questionsHookFile() { env[QuestionsHook.settingsVariable] = hook }
        if !Projects.socketPath.isEmpty { env["SOLANUM_SOCKET"] = Projects.socketPath }
        guard let p = PTYProcess(executable: cmd.exe, args: cmd.args, env: env, cwd: initialDirectory, cols: cols, rows: rows) else {
            let msg = "\r\n  Solanum could not start \(cmd.exe)\r\n"
            Array(msg.utf8).withUnsafeBufferPointer { terminal.feed($0) }
            return
        }
        p.onData = { [weak self] data in self?.receive(data) }
        p.onExit = { [weak self] in self?.processExited() }
        pty = p
        p.start()
        // A project's Lead, back after a restart: its workers come back with it (each resumes its agent), rather than
        // each waiting for its tab to be shown.
        if let tab, let g = tab.group, let project = g.project, project.leadPane == paneID {
            DispatchQueue.main.async { [weak tab] in
                guard let column = tab?.owner as? TabColumn else { return }
                for t in column.tabs(in: g) where t.worker != nil { column.startInBackground(t) }
            }
        }
        // Without shell integration there's no prompt mark to wait for, so it goes in as typeahead.
        if !Config.shared.shellIntegration, let c = pendingCommand {
            pendingCommand = nil
            send(c + (pendingCommandRuns ? "\r" : ""))
        }
        updatePTYSize()
        updateBlinkTimer()
        titleTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.refreshTitle() }
        // Leeway, so every pane's ticks (and the system's) wake the app together instead of one by one.
        titleTimer?.tolerance = 0.2
    }

    private func receive(_ data: Data) {
        Self.recording?.write(data)
        lastOutputAt = Date()
        data.withUnsafeBytes { raw in
            terminal.feed(raw.bindMemory(to: UInt8.self))
        }
        let pushed = terminal.scrollbackPushes
        terminal.scrollbackPushes = 0
        if pushed > 0, var g = scrollGlide {
            // New output pushed lines into the scrollback mid-glide: keep the glide pointed at the same content.
            g.from += CGFloat(pushed)
            if g.to > 0 { g.to += CGFloat(pushed) }
            scrollGlide = g
            glideIsSetting = true
            if scrollOffset > 0 { scrollOffset += pushed }
            glideIsSetting = false
        } else if scrollOffset > 0 && pushed > 0 {
            scrollOffset += pushed
        }
        if !terminal.syncOutput {
            followInputBox()
            // Lines scrolled off the top move every row; otherwise only the rows that changed are repainted.
            if pushed > 0 { needsDisplay = true } else { redrawChanges() }
        }
        if terminal.cursorVisible { awaitingCursorEcho = false }
        if pendingClick != nil { runPendingClick() }
        if let c = pendingCommand, terminal.currentBlock?.state == .prompt, terminal.currentBlock?.commandLine != nil {
            pendingCommand = nil
            send(c + (pendingCommandRuns ? "\r" : ""))
        }
    }

    /// Development aid: SOLANUM_RECORD=/path appends everything programs print to that file, to study how they draw.
    private static let recording: FileHandle? = ProcessInfo.processInfo.environment["SOLANUM_RECORD"].flatMap { path in
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }

    /// Where Claude Code's input box starts, if `s` lies entirely inside it.
    private func inputBoxAnchor(_ s: Selection) -> Int? {
        inputBoxAnchor(s.start, s.end)
    }

    func inputBoxAnchor(_ start: GridPos, _ end: GridPos) -> Int? {
        guard let b = terminal.currentBlock, let rows = terminal.agentInputRows(b),
              rows.contains(start.line), rows.contains(end.line) else { return nil }
        return terminal.agentInputBoxTop(b)
    }

    /// Keeps a selection in Claude Code's input box on the same text when Claude prints above the box: it
    /// erases the box, writes the new output there and draws the box again lower down.
    private func followInputBox() {
        guard selection?.inputBoxTop != nil || mouseAnchorBoxTop != nil,
              let b = terminal.currentBlock, let top = terminal.agentInputBoxTop(b) else { return }
        if var s = selection, let old = s.inputBoxTop, top != old {
            let d = top - old
            s.aStart.line += d; s.aEnd.line += d; s.hStart.line += d; s.hEnd.line += d
            s.inputBoxTop = top
            followingInputBox = true
            selection = s
            followingInputBox = false
        }
        // Pressed in the box, not dragged yet: where the drag will start from moves too.
        if let old = mouseAnchorBoxTop, top != old, var a = mouseAnchor {
            a.line += top - old
            mouseAnchor = a
            mouseAnchorBoxTop = top
        }
    }

    private func processExited() {
        guard !exited else { return }
        exited = true
        blinkTimer?.invalidate()
        titleTimer?.invalidate()
        pendingClickTimer?.invalidate()
        tab?.paneDidExit(self)
    }

    func terminate() {
        exited = true
        blinkTimer?.invalidate()
        titleTimer?.invalidate()
        pty?.terminate()
    }

    func send(_ bytes: [UInt8]) {
        if !typingUndoRedo && !redoStack.isEmpty { redoStack.removeAll() }
        // In an ssh session, Enter at the host's prompt marks a command there (see Terminal.remoteEnterPressed).
        // Not while an agent is running: its input box isn't a shell's prompt.
        if terminal.sshControlPath != nil, agent == nil {
            if bytes == [13] {
                noteUserSwitch()
                terminal.remoteEnterPressed()
            } else {
                terminal.remoteKeyPressed()
            }
        }
        pty?.write(bytes)
        // A command was entered in an ssh session: look up the remote shell's folder once it has had a moment to cd.
        if remote != nil, !terminal.usingAlt, bytes.contains(13) {
            remoteSyncWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.remote?.refresh() }
            remoteSyncWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
        }
    }

    func send(_ s: String) { send(Array(s.utf8)) }

    var currentDirectory: String? {
        terminal.cwd ?? pty?.currentDirectory ?? initialDirectory
    }

    /// Where this pane's files live: the ssh host while a session is running in it, otherwise this Mac.
    var fileSystem: FileSystem { remote ?? LocalFileSystem.shared }

    /// The ssh login's user name (from user@host).
    var loginUser: String? { remote?.hostLabel.flatMap { $0.split(separator: "@").first.map(String.init) } }

    /// user@host for the shell in this pane: the user it says it runs as (see Follow This Shell's Folder), else the login.
    var shellHostLabel: String? {
        guard let label = remote?.hostLabel else { return nil }
        guard let user = terminal.remoteUser?.name, let at = label.firstIndex(of: "@") else { return label }
        return user + label[at...]
    }

    /// The home folder of the user the shell in this pane runs as, for ~ in Go to.
    var shellHome: String? {
        if let home = terminal.remoteUser?.home, home.hasPrefix("/") { return home }
        return remote?.home
    }

    /// The user the shell runs as, when it isn't the ssh login (a shell from `sudo -i -u`).
    var borrowedUser: String? {
        guard let user = terminal.remoteUser?.name, user != loginUser else { return nil }
        return user
    }

    /// The line Follow This Shell's Folder types: from then on, each prompt of that shell (bash) reports its folder
    /// (OSC 7) and its user and home, so the sidebar, status bar and Go to follow a shell from `sudo -i -u`. A
    /// leading space keeps it out of the shell's history.
    static let followLine = #" PROMPT_COMMAND='printf "\033]7;file://%s%s\007\033]1337;SolanumUser=%s:%s\007" "${HOSTNAME:-$(hostname)}" "$PWD" "${USER:-$(id -un)}" "$HOME"'"${PROMPT_COMMAND:+;$PROMPT_COMMAND}""#

    /// Types `followLine` at the prompt of the shell on the host, then erases what it typed (and its echo), so the
    /// next prompt comes up where this one was.
    func followShellFolder() {
        guard remote != nil, !terminal.usingAlt else { return NSSound.beep() }
        send("\u{15}" + Self.followCommand(promptWidth: terminal.cursorX, columns: terminal.cols) + "\r")
    }

    /// `followLine`, then a printf that moves back up over the lines the prompt and the echoed command took and clears
    /// from there.
    static func followCommand(promptWidth: Int, columns: Int) -> String {
        var lines = 1, text = ""
        for _ in 0..<3 {
            text = followLine + "; printf '\\033[\(lines)A\\033[J'"
            lines = max(1, (promptWidth + text.count - 1) / max(columns, 1) + 1)
        }
        return text
    }

    /// Commands at the host's prompt that start a shell as someone else: sudo -i / -s / su, su.
    private static let switchesUser = try! NSRegularExpression(pattern:
        #"(^|[\s;&|])(sudo\s+((-u\s+\S+|-\S+)\s+)*?(-[a-zA-Z]*[is][a-zA-Z]*\b|su\b|(bash|sh|zsh)\b)|su(\s+-|\s+-l|\s+--login)?(\s+[A-Za-z_][\w.-]*)?\s*$)"#)

    static func switchesUser(_ command: String) -> Bool {
        let ns = command as NSString
        return switchesUser.firstMatch(in: command, range: NSRange(location: 0, length: ns.length)) != nil
    }

    /// Enter on a sudo -i (or su) at the host's prompt: once that shell's prompt is up, Follow This Shell's Folder.
    private var followAfterSwitch: Date?
    private var followTimer: Timer?

    private func noteUserSwitch() {
        guard terminal.sshControlPath != nil, agent == nil, Self.switchesUser(terminal.cursorLineText) else { return }
        expectUserSwitch()
    }

    /// A shell as another user is on its way here (a sudo just entered, or a new terminal logging in as one): once its
    /// prompt is up, Follow This Shell's Folder.
    func expectUserSwitch() {
        guard Config.shared.followSudoShells else { return }
        followAfterSwitch = Date()
        followTimer?.invalidate()
        followTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] t in
            guard let self, let at = self.followAfterSwitch, Date().timeIntervalSince(at) < 120 else {
                t.invalidate()
                self?.followAfterSwitch = nil
                return
            }
            // The new shell's prompt, settled (not sudo's password question, which isn't a prompt).
            guard Date().timeIntervalSince(at) > 0.4, Date().timeIntervalSince(self.lastOutputAt) > 0.35,
                  self.terminal.atEmptyHostPrompt() else { return }
            t.invalidate()
            self.followAfterSwitch = nil
            self.followShellFolder()
        }
    }

    /// The folder the shell is in, on whichever machine `fileSystem` points at.
    var browseDirectory: String? {
        guard let remote else { return currentDirectory }
        return terminal.remoteCwd ?? remote.cwd ?? remote.home
    }

    /// For a new terminal beside this one (⌘D, a split): log in to the same ssh host, in the folder this shell is in;
    /// as the same user too, when this is a shell from `sudo -i -u` (it then follows itself, see `expectUserSwitch`).
    /// nil when this isn't an ssh session.
    var sameHostCommand: (command: String, switchesUser: Bool)? {
        guard let remote, remote.isReady else { return nil }
        let dir = browseDirectory
        if let user = borrowedUser {
            let inner = (dir.map { "cd \(shellQuote($0)) 2>/dev/null; " } ?? "") + "exec \"$SHELL\" -l"
            guard let c = remote.newTerminalCommand(in: dir, then: "sudo -i -u \(shellQuote(user)) sh -c \(shellQuote(inner))") else { return nil }
            return (c, true)
        }
        return remote.newTerminalCommand(in: dir).map { ($0, false) }
    }

    /// Whether a typed `cd` would reach a shell: not while a program (Claude Code, an editor…) has the terminal.
    var canChangeDirectory: Bool { !exited && !terminal.usingAlt && (remote != nil || !hasRunningJob) }

    /// Types a `cd` at the prompt (local, or inside a running ssh session).
    @discardableResult
    func changeDirectory(to path: String) -> Bool {
        guard canChangeDirectory else {
            NSSound.beep()
            return false
        }
        send("\u{15}cd \(shellQuote(path))\r")
        window?.makeFirstResponder(self)
        return true
    }

    private func updateRemoteSession() {
        guard terminal.sshControlPath != remote?.controlPath else { return }
        remoteSyncWork?.cancel()
        remote = terminal.sshControlPath.map { RemoteSession(controlPath: $0, sshArgs: terminal.sshArgs) }
        remote?.onChange = { [weak self] in
            guard let self else { return }
            if let remote = self.remote, remote.isReady {
                self.clearLostSession()
                NotificationCenter.default.post(name: .solanumRemoteReady, object: remote)
                // Back at the login shell (the sudo shell exited): its user and folder stop applying.
                if remote.loginShellInForeground == true, let other = self.terminal.remoteUser?.name, other != self.loginUser {
                    self.terminal.remoteUser = nil
                    self.terminal.remoteCwd = nil
                }
            }
            self.tab?.paneCwdChanged(self)
        }
        remote?.start()
    }

    private func clearLostSession() {
        lostSession = nil
        lostRemote = nil
        lostDir = nil
        reconnecting = false
        stopSecretWatch()
        lostNotice?.dismiss()
        updateLostBar()
    }

    /// Shown while the connection is lost and no ssh is running here (trying again, say), unless the card offers
    /// Reconnect already.
    private func updateLostBar() {
        guard let lost = lostSession, terminal.sshControlPath == nil, !reconnecting, lostNotice == nil else {
            lostBar?.removeFromSuperview()
            lostBar = nil
            return
        }
        guard lostBar == nil else { return }
        let bar = ConnectionLostBar(host: lost.host, onReconnect: { [weak self] in
            guard let self, let command = self.lostSession?.command else { return }
            self.reconnect(command)
        }, onClose: { [weak self] in
            guard let self else { return }
            self.tab?.requestClose(self)
        })
        lostBar = bar
        addSubview(bar)
        needsLayout = true
    }

    var devLostBar: ConnectionLostBar? { lostBar }

    /// In a window that's showing, in the tab in front (other tabs' panes aren't in a window), not covered by a file.
    private var isOnScreen: Bool {
        guard let w = window, w.isVisible, !w.isMiniaturized else { return false }
        return !isHiddenOrHasHiddenAncestor
    }

    /// True when something other than the shell is running in the foreground.
    var hasRunningJob: Bool {
        guard let pty, !exited else { return false }
        return pty.hasForegroundJob
    }

    var isRunningCommand: Bool { terminal.currentBlock?.state == .running }

    var displayTitle: String {
        // In an ssh session, the server it's connected to (the "host" of user@host), once that's known.
        if let label = remote?.hostLabel { return label.split(separator: "@").last.map(String.init) ?? label }
        if let t = terminal.title, !t.isEmpty { return Self.withoutStatusGlyph(t) }
        if let pty, pty.hasForegroundJob {
            // Prefer the command line typed at the prompt; fall back to the process name.
            if let b = terminal.currentBlock, b.state == .running, !b.command.isEmpty {
                let cmd = b.command.replacingOccurrences(of: "\n", with: " ")
                return cmd.count > 48 ? String(cmd.prefix(47)) + "…" : cmd
            }
            if let name = pty.foregroundProcessName { return name }
        }
        if let dir = currentDirectory {
            let home = NSHomeDirectory()
            if dir == home { return "~" }
            return (dir as NSString).lastPathComponent
        }
        return pty?.shellName ?? "Solanum"
    }

    /// Claude Code puts a status glyph before its title ("✳ Claude Code" when idle, a spinner such as "◐" while
    /// working); the tab already shows the agent's own mark and state, so the title goes without it. (Agent
    /// detection still reads the raw title.)
    static func withoutStatusGlyph(_ title: String) -> String { AgentKind.withoutStatusGlyph(title) }

    func refreshTitle() {
        // A command on the ssh host has finished once its prompt is back and the output has stopped.
        if terminal.sshControlPath != nil, Date().timeIntervalSince(lastOutputAt) > 0.3, terminal.remoteOutputQuiet() { needsDisplay = true }
        if tab?.opener != nil { Projects.watchOpened(self) }
        let t = displayTitle
        if t != lastTitle {
            lastTitle = t
            tab?.paneTitleChanged(self)
        }
        updateAgent()
    }

    /// Re-reads which agent is in the foreground and its state (called every second with the title).
    func updateAgent() {
        if devPretendingClaude { return }
        var next: AgentInfo?
        // Over ssh the foreground process is ssh itself; Claude Code still shows through its window title.
        let kind = pty?.foregroundAgent ?? (pty?.foregroundProcessName == "ssh" ? AgentKind.fromTitle(terminal.title) : nil)
        if let kind, !exited {
            runningAgent = kind
            failedAgent = nil
            var status = terminal.agentScreenStatus()
            // A locally opened settings picker isn't a request for input
            // from the agent. Keep real approvals visible in the agent list.
            if kind == .codex, status == .waiting {
                let rows = terminal.screen.map { $0.text() }
                if CodexScreen.modelStep(rows, question: CodexScreen.question(rows)) != nil { status = .done }
            }
            next = AgentInfo(kind: kind, status: status)
        } else if let f = failedAgent {
            if pty?.hasForegroundJob == true { failedAgent = nil } else { next = AgentInfo(kind: f, status: .failed) }
        }
        if next != agent {
            let old = agent
            agent = next
            agentChanged(from: old)
            tab?.paneTitleChanged(self)
        }
        refreshCodeBoxes()
        updatePromptChanges()
        updateChat()
        AgentsRunning.shared.tick()
    }

    /// Claude Code or Codex on this Mac: its Chat | Terminal switch, and its chat when that's the view.
    func updateChat() {
        let kind = devPretendingClaude ? .claude : pty?.foregroundAgent, talks = kind.map(ChatController.agents.contains) == true
        let claude = !exited && remote == nil && talks && pty?.hasForegroundJob == true || devPretendingClaude
        // The command it runs in is its session, whatever it's called (an alias, a script).
        if claude, let b = terminal.currentBlock, b.state == .running, !b.runsAgent { b.runsAgent = true; needsDisplay = true }
        if claude, chat == nil {
            chat = ChatController(pane: self)
            // Restored: in the chat or the terminal, as it was when Solanum quit (whatever new sessions open in).
            chat?.chosen = restoredFrom?.chat
            needsLayout = true
        }
        chat?.update(running: claude, kind ?? .claude)
    }

    /// Claude Code on this Mac: what its latest prompt has changed, followed (see PromptChangesPanel).
    private func updatePromptChanges() {
        guard Config.shared.showFilesChangedPill else { promptChanges?.active = false; return }
        if devPromptChanges {
            promptChanges?.active = true
            promptChanges?.tracker.tick(session: "dev", cwd: currentDirectory, working: true)
            return
        }
        if !exited, remote == nil, pty?.foregroundAgent == .codex {
            if promptChanges == nil { promptChanges = PromptChangesController(pane: self) }
            let conversation = CodexSessions.conversation(of: self)
            let path = conversation.flatMap { $0.files.path($0.id) }
            promptChanges?.active = true
            promptChanges?.tracker.tick(session: path == nil ? nil : conversation?.id, cwd: currentDirectory,
                                         working: agent?.status == .working, codexPath: path)
            return
        }
        guard !exited, pty?.foregroundAgent == .claude, let pid = pty?.foregroundPID else {
            promptChanges?.active = false
            return
        }
        if promptChanges == nil { promptChanges = PromptChangesController(pane: self) }
        if claudeSession?.pid != pid || Date().timeIntervalSince(claudeSession?.at ?? .distantPast) > 5 {
            claudeSession = (pid, ClaudeSessions.id(group: pid), Date())
        }
        promptChanges?.active = true
        promptChanges?.tracker.tick(session: claudeSession?.id, cwd: currentDirectory, working: agent?.status == .working)
    }

    /// A project's Lead's pill and panel, made when its workers first have something to show (ProjectReview.swift):
    /// there, they're its workers' work not yet merged.
    func leadPromptChanges() -> PromptChangesController {
        if let pc = promptChanges { return pc }
        let pc = PromptChangesController(pane: self)
        promptChanges = pc
        return pc
    }

    /// DevTools: shows the pill and panel for `transcript`, as if Claude Code ran here.
    func devFollowPromptChanges(_ transcript: String) {
        devPromptChanges = true
        if promptChanges == nil { promptChanges = PromptChangesController(pane: self) }
        promptChanges?.active = true
        promptChanges?.tracker.follow(transcript: transcript, cwd: currentDirectory)
    }

    /// An agent that worked at least "Notify after" seconds and then stopped (done, or waiting on you) in a tab
    /// you're not watching gets a corner card, as a long command does. It counts as stopped only after a few
    /// seconds without working again, so pauses between an agent's steps don't each make a card.
    private func agentChanged(from old: AgentInfo?) {
        // A coding agent started in a tab a project's Lead opened: it's one of its workers from now on.
        if old == nil, agent != nil, let tab, tab.opener != nil, tab.worker == nil { Projects.agentStarted(inOpened: tab) }
        if agent?.status == .working {
            agentStopCheck?.cancel()
            agentStopCheck = nil
            if agentWorkingSince == nil { agentWorkingSince = Date() }
            if agentNote != nil { agentNote = nil }
            return
        }
        // Stopped after working; or asking something however it came to (a question can come straight from idle,
        // its working too quick to be seen).
        let asking = agent?.status == .waiting && old?.status != .waiting
        guard old?.status == .working || asking else { return }
        let since = agentWorkingSince ?? Date()
        let stoppedAt = Date()
        let check = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.agentStopCheck = nil
            self.agentWorkingSince = nil
            guard let a = self.agent, a.status == .done || a.status == .waiting else { return }
            Projects.agentStopped(self, status: a.status, worked: stoppedAt.timeIntervalSince(since))
            let threshold = Config.shared.notifyAfterSeconds
            let d = stoppedAt.timeIntervalSince(since)
            // A question needs you however long it took to come; a finish is news only after a while.
            guard threshold > 0, d >= threshold || a.status == .waiting, !self.isWatched, let tab = self.tab else { return }
            // Read the latest exchange off the main thread, falling back to
            // the prompt on screen for agents without a local transcript.
            let onScreen = self.terminal.currentBlock.flatMap { self.terminal.agentTurns(in: $0).last }
                .map { self.terminal.agentPromptText($0) }
            let session = a.kind == .claude && self.remote == nil ? self.pty?.foregroundPID.flatMap(ClaudeSessions.id(group:)) : nil
            let codex = a.kind == .codex ? CodexSessions.conversation(of: self) : nil
            let queue = codex == nil ? DispatchQueue.global(qos: .utility) : LineSnapshot.scanQueue
            queue.async { [weak self] in
                let exchange = codex.flatMap { self?.codexIndex.lastExchange($0) } ?? session.flatMap(ClaudeSessions.lastExchange)
                DispatchQueue.main.async {
                    guard let self, let tab = self.tab, self.agent == a, !self.isWatched else { return }
                    if let codex, CodexSessions.conversation(of: self)?.id != codex.id { return }
                    let th = Config.shared.theme
                    let prompt = (exchange?.prompt ?? onScreen).map { ClaudeTranscript.summary($0, limit: 80) }
                    let reply = exchange?.reply.map { ClaudeTranscript.summary($0) }
                    // Said by the agents pill (it announces it, and its list keeps it until you come here); the corner
                    // card only when there's no pill to say it.
                    let note = AgentsRunning.Note(status: a.status, prompt: prompt, reply: reply, worked: d)
                    if AgentsRunning.shared.announce(note, from: self) {
                        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
                        return
                    }
                    var lines = [Self.place(of: tab)]
                    if let prompt, !prompt.isEmpty { lines.append((a.kind == .codex ? "› " : "❯ ") + prompt) }
                    if let reply, !reply.isEmpty { lines.append(reply) }
                    lines.append("Worked \(TerminalView.formatDuration(d))")
                    self.showCornerNotice(title: a.kind.name + (a.status == .done ? " finished" : " needs your input"),
                                          symbol: a.status == .done ? ("checkmark.circle.fill", th.ansi[2]) : ("questionmark.circle.fill", a.status.color),
                                          lines: lines, in: tab)
                    if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
                }
            }
        }
        agentStopCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: check)
    }

    /// The pane is on screen in front of the user: Solanum active, its window key, its tab showing.
    var isWatched: Bool {
        NSApp.isActive && (window?.isKeyWindow ?? false) && (tab?.isActive ?? true)
    }

    /// "Group › Tab" for a tab in a group, else the tab's name.
    private static func place(of tab: TabSession) -> String {
        tab.group.map { "\($0.displayName) › \(tab.title)" } ?? tab.title
    }

    /// Re-finds Claude's code blocks and tables on screen whenever its transcript or the screen has moved on.
    /// Skipped while it's working (the screen churns and the reply isn't in the transcript yet).
    func refreshCodeBoxes() {
        let before = codeBoxes.count
        codeBoxes.removeAll { !terminal.stillShows($0) }
        if codeBoxes.count != before { boxScanKey = ""; needsDisplay = true }
        guard let agent, agent.kind == .codex || (agent.kind == .claude && agent.status != .working) else { return }
        // Code blocks come from Claude's transcript, which is only here for Claude on this Mac. Tables and quotes are
        // found from the screen alone, so over ssh they still get theirs.
        let cwd = remote == nil ? pty?.foregroundPID.flatMap { PTYProcess.directory(of: $0) } : nil
        let scan: ([String], String) -> Void = { [weak self] blocks, signature in
            guard let self else { return }
            let key = "\(signature)|\(self.terminal.firstAbs)|\(self.terminal.lastAbs)|\(self.terminal.cols)|\(self.terminal.cursorAbs)"
            guard key != self.boxScanKey else { return }
            self.boxScanKey = key
            // The scan reads the whole scrollback, so it runs on a copy, off the main thread. A newer scan
            // supersedes it; boxes the screen no longer shows by the time it's done are dropped.
            self.boxScanGeneration += 1
            let generation = self.boxScanGeneration
            let lines = self.terminal.snapshot()
            LineSnapshot.scanQueue.async {
                let boxes = lines.findBoxes(code: blocks)
                DispatchQueue.main.async { [weak self] in
                    guard let self, generation == self.boxScanGeneration else { return }
                    self.codeBoxes = boxes.filter { self.terminal.stillShows($0) }
                    // The boxes may have moved under the mouse (or been found again in another order).
                    if let w = self.window {
                        let p = self.convert(w.mouseLocationOutsideOfEventStream, from: nil)
                        let line = self.gridPos(at: p).line
                        self.hoverBox = self.bounds.contains(p) ? self.codeBoxes.firstIndex { $0.contains(line: line) } : nil
                    }
                    self.needsDisplay = true
                }
            }
        }
        if agent.kind == .codex {
            if let conversation = CodexSessions.conversation(of: self) {
                codexIndex.read(conversation) { [weak self] blocks, signature, limits in
                    guard let self, self.agent?.kind == .codex, CodexSessions.conversation(of: self)?.id == conversation.id else { return }
                    self.chat?.termHeader.codexLimits = limits
                    scan(blocks, signature)
                }
            } else {
                chat?.termHeader.codexLimits = []
                if codeBoxes.isEmpty { scan([], "screen") }
            }
        } else if let cwd { ClaudeTranscript.codeBlocks(cwd: cwd, scan) } else { scan([], "screen") }
    }

    // MARK: - Layout

    func gridSize() -> (Int, Int) {
        let cols = Int((bounds.width - 2 * padX) / fonts.cellW)
        let rows = Int((bounds.height - padTop - padBottom) / fonts.cellH)
        return (max(cols, 10), max(rows, 3))
    }

    override func layout() {
        super.layout()
        if !started {
            startIfNeeded()
        } else {
            let (c, r) = gridSize()
            if c != terminal.cols || r != terminal.rows {
                terminal.resize(cols: c, rows: r)
                selection = nil
                clearSearchMatches()
                ptySizeChanged()
                needsDisplay = true
            }
        }
        if let sb = searchBar {
            // Under Claude Code's header (its Chat | Terminal switch), not over it.
            sb.frame = NSRect(x: bounds.width - sb.frame.width - 12, y: 8 + (chat?.headerInset ?? 0), width: sb.frame.width, height: sb.frame.height)
        }
        // The chat (and its switch), then the agents pill (all of Solanum), then this pane's files-changed pill (and its
        // panel) under it.
        var top = searchBar.map { $0.frame.maxY } ?? 0
        if let chat { top = max(top, chat.layout(in: bounds)) }
        if let ap = agentsPill, ap.pane === self {
            ap.layout(in: bounds, top: top, of: self)
            if let bottom = ap.bottom(in: self) { top = bottom - 4 }
        }
        promptChanges?.layout(in: bounds, top: top)
        if chatShown { promptChanges?.bringToFront() }
        // The conversation starts under its header, and under the pills when they're over it.
        let overIt = promptChanges?.active == true && !Config.shared.pillsOnEdge
        if let chat, chat.shown { chat.view.canvas.contentTop = top - ChatView.headerHeight + (overIt ? AgentsPill.height + 18 : 14) }
        if let bar = lostBar {
            let w = min(bar.preferredWidth, bounds.width - 16)
            bar.frame = NSRect(x: max(8, bounds.width - w - 12), y: bounds.height - ConnectionLostBar.height - 10, width: w, height: ConnectionLostBar.height)
        }
        if let bar = selectionBar {
            let w = min(bar.preferredWidth, bounds.width - 16)
            let bottom = lostBar.map { $0.frame.minY - 6 } ?? bounds.height - 10
            bar.frame = NSRect(x: max(8, bounds.width - w - 12), y: bottom - BlockSelectionBar.height, width: w, height: BlockSelectionBar.height)
        }
    }

    /// Repaints this pane, and gets whatever runs in it to repaint too: the size is reported one column narrower
    /// for a moment and then restored, and shells, Claude Code, vim… (over ssh as well) redraw on a resize.
    /// Nothing is restarted or interrupted.
    @objc func refreshDisplay(_ sender: Any?) {
        needsDisplay = true
        guard let pty, !exited else { return }
        let scale = window?.backingScaleFactor ?? 2
        pty.resize(cols: max(1, terminal.cols - 1), rows: terminal.rows,
                   pixelWidth: Int(CGFloat(terminal.cols - 1) * fonts.cellW * scale), pixelHeight: Int(CGFloat(terminal.rows) * fonts.cellH * scale))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.updatePTYSize()
            self?.needsDisplay = true
        }
    }

    /// While the sidebars slide, a terminal re-flows to its width every frame, but what runs in it (Claude Code, a
    /// shell, vim) is told its size once, when the slide ends, rather than redrawing for every column on the way.
    static var holdingPTYSize = false
    private static let heldPTYSize = NSHashTable<TerminalView>.weakObjects()

    static func releasePTYSize() {
        holdingPTYSize = false
        for v in heldPTYSize.allObjects { v.updatePTYSize() }
        heldPTYSize.removeAllObjects()
    }

    private func ptySizeChanged() {
        if Self.holdingPTYSize { Self.heldPTYSize.add(self) } else { updatePTYSize() }
    }

    private func updatePTYSize() {
        let scale = window?.backingScaleFactor ?? 2
        pty?.resize(cols: terminal.cols, rows: terminal.rows,
                    pixelWidth: Int(CGFloat(terminal.cols) * fonts.cellW * scale),
                    pixelHeight: Int(CGFloat(terminal.rows) * fonts.cellH * scale))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers = []
        guard let w = window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: w, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.blinkOn = true
                self.startBlinking()
                self.needsDisplay = true
            })
        }
        needsLayout = true
    }

    // MARK: - Cursor blink

    func updateBlinkTimer() {
        blinkTimer?.invalidate()
        blinkTimer = nil
        blinkOn = true
        blinkWanted = cursorBlinks
        startBlinking()
    }

    /// Runs only in the pane being typed in: it stops itself at its first tick anywhere else (with many tabs, a timer
    /// in each was most of what an idle Solanum did), and getting the focus or its window becoming key starts it again.
    func startBlinking() {
        guard blinkWanted, blinkTimer == nil, !exited else { return }
        blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { [weak self] timer in
            guard let self, self.isActiveForInput else {
                timer.invalidate()
                self?.blinkTimer = nil
                return
            }
            self.blinkOn.toggle()
            self.redrawChanges()
        }
    }

    var cursorBlinks: Bool {
        if let s = terminal.cursorShape { return s % 2 == 1 }
        return Config.shared.cursorBlink
    }

    enum CursorShape { case block, bar, underline }
    var cursorShapeValue: CursorShape {
        if let s = terminal.cursorShape {
            switch s {
            case 3, 4: return .underline
            case 5, 6: return .bar
            default: return .block
            }
        }
        switch Config.shared.cursorStyle {
        case "block": return .block
        case "underline": return .underline
        default: return .bar
        }
    }

    var isActiveForInput: Bool {
        guard let w = window else { return false }
        return w.isKeyWindow && w.firstResponder === self
    }

    func resetBlink() {
        blinkOn = true
        if cursorBlinks {
            blinkTimer?.fireDate = Date().addingTimeInterval(0.55)
        }
    }

    // MARK: - TerminalDelegate

    // Replies to the program's queries aren't typing, so they bypass `send` (and keep the redo history).
    func terminalSend(_ bytes: [UInt8]) { pty?.write(bytes) }
    func terminalTitleChanged(_ t: Terminal) { refreshTitle() }
    func terminalCwdChanged(_ t: Terminal) {
        updateRemoteSession()
        updateLostBar()
        refreshTitle()
        tab?.paneCwdChanged(self)
    }

    func terminalBell(_ t: Terminal) {
        bellFlash = 1
        animateBell()
        // At most a few a second: a program ringing in a loop shouldn't ring on and on.
        if Config.shared.audibleBell, Date().timeIntervalSince(Self.lastBellSound) > 0.25 {
            Self.lastBellSound = Date()
            NSSound.beep()
        }
        if let tab, !tab.isShown, !tab.rang {
            tab.rang = true
            tab.owner?.tabDidUpdate(tab)
        }
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
    }

    private static var lastBellSound = Date.distantPast

    private func animateBell() {
        Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.bellFlash -= 0.08
            if self.bellFlash <= 0 { self.bellFlash = 0; timer.invalidate() }
            self.needsDisplay = true
        }
    }

    func terminalBlockFinished(_ t: Terminal, block: Block) {
        if let lost = lostSession, block !== lost.block, terminal.sshControlPath == nil, !reconnecting, !block.command.isEmpty {
            clearLostSession()
        }
        if let k = runningAgent {
            runningAgent = nil
            // Ctrl-C (130) is the usual way out, not a failure.
            if let code = block.exitCode, code != 0, code != 130 { failedAgent = k }
            updateAgent()
        }
        tab?.paneTitleChanged(self)
        CommandHistory.shared.record(block.command)
        let byAgent = agentSentCommand
        if !block.command.isEmpty { agentSentCommand = false }
        let threshold = Config.shared.notifyAfterSeconds
        guard threshold > 0, !byAgent, let d = block.duration, d >= threshold else { return }
        guard !isWatched, let tab else { return }
        let ok = (block.exitCode ?? 0) == 0
        let th = Config.shared.theme
        let took = "Took \(TerminalView.formatDuration(d))" + (ok ? "" : " · exit \(block.exitCode ?? -1)")
        showCornerNotice(title: ok ? "Command finished" : "Command failed",
                         symbol: ok ? ("checkmark.circle.fill", th.ansi[2]) : ("xmark.octagon.fill", th.red),
                         lines: [Self.place(of: tab), block.command, took], in: tab)
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
    }

    /// A card in the top-right corner of the window being looked at (else the tab's own), for 30 seconds unless
    /// said otherwise. Clicking it goes to the tab.
    @discardableResult
    func showCornerNotice(title: String, symbol: (name: String, color: NSColor), lines: [String], in tab: TabSession,
                                  button: (title: String, action: () -> Void)? = nil, keepsOpen: Bool = false,
                                  lifetime: TimeInterval = 30) -> CornerNoticeView? {
        guard let wc = (NSApp.keyWindow?.windowController as? TerminalWindowController) ?? tab.windowController else { return nil }
        let notice = CornerNoticeView(title: title, symbol: symbol, lines: lines, button: button, keepsOpen: keepsOpen, lifetime: lifetime)
        notice.onClick = { [weak tab] in
            guard let tab, let column = tab.owner as? TabColumn, let i = column.tabs.firstIndex(of: tab), let owner = column.owner else { return }
            owner.focus(column)
            column.select(index: i)
            owner.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        wc.rootView.showNotice(notice)
        return notice
    }

    /// ssh exits with 255 when the connection drops (a network change, the Mac sleeping, the server going down).
    /// If the session had logged in, offers to log back in, in this pane, in the folder it was in.
    func terminalSSHExited(_ t: Terminal, status: Int) {
        let wasReconnecting = reconnecting
        reconnecting = false
        // A try at logging back in that didn't work out (it never got as far as logging in): still lost, and that
        // command isn't the shell moving on. Reconnect is offered again, on the card if it was up, else the bar
        // (when the session ends, see `terminalCwdChanged`).
        if let lost = lostSession, wasReconnecting {
            lostSession?.block = terminal.currentBlock
            if lostNotice != nil { offerReconnect(title: "Couldn't reconnect to \(lost.host)") }
            return
        }
        guard status == 255, let remote, remote.isReady,
              let command = remote.reconnectCommand(in: terminal.remoteCwd ?? remote.cwd) else { return }
        let host = remote.hostLabel ?? "the ssh host"
        lostSession = (host, command, terminal.currentBlock)
        lostRemote = remote
        lostDir = terminal.remoteCwd ?? remote.cwd
        offerReconnect(title: "Lost connection to \(host)", card: !isOnScreen)
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
    }

    /// Reconnect, on a card in the window's corner (`card`: the pane isn't in view, so the bar in it wouldn't be
    /// seen; the card can also take a password) or else on the bar in the pane. Once the card's gone (closed, timed
    /// out, or clicked to go to the tab), the bar takes over.
    private func offerReconnect(title: String, card: Bool = true) {
        stopSecretWatch()
        let old = lostNotice
        lostNotice = nil
        old?.dismiss()
        if card, let lost = lostSession, let tab {
            let command = lost.command, host = lost.host
            let notice = showCornerNotice(title: title, symbol: ("wifi.exclamationmark", Config.shared.theme.red),
                                          lines: [Self.place(of: tab), lostDir ?? ""].filter { !$0.isEmpty }, in: tab,
                                          button: ("Reconnect", { [weak self] in self?.reconnectFromNotice(command, host: host) }),
                                          keepsOpen: true, lifetime: 600)
            let gone = notice?.onDismiss
            notice?.onDismiss = { [weak self] n in
                gone?(n)
                guard let self, self.lostNotice === n else { return }
                self.lostNotice = nil
                self.stopSecretWatch()
                self.updateLostBar()
            }
            lostNotice = notice
        }
        updateLostBar()
    }

    /// Reconnect on the lost-connection card: logs back in here without leaving the tab you're in, and if the host
    /// asks for a password, the card asks for it.
    private func reconnectFromNotice(_ command: String, host: String) {
        reconnect(command)
        guard reconnecting || pendingCommand == command, let notice = lostNotice else { return }
        notice.hideButton()
        notice.setTitle("Reconnecting to \(host)…")
        watchForSecret(host: host)
    }

    /// Until logged in (the card goes then) or 5 minutes pass: a new password question in this pane is asked in the
    /// card; a wrong password's "try again" asks again.
    private func watchForSecret(host: String) {
        stopSecretWatch()
        let started = Date()
        secretWatch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] timer in
            guard let self, let notice = self.lostNotice, notice.superview != nil, Date().timeIntervalSince(started) < 300 else {
                timer.invalidate()
                return
            }
            guard let q = self.secretQuestion, q.line != self.secretAskedAt, q.line != self.secretSentAt else { return }
            let again = self.secretSentAt != nil
            self.secretAskedAt = q.line
            notice.setTitle(again ? "Try again: \(host)" : "Log in to \(host)")
            notice.askSecret(q.text) { [weak self] secret in self?.answerSecret(secret, host: host) }
        }
    }

    private func stopSecretWatch() {
        secretWatch?.invalidate()
        secretWatch = nil
        secretAskedAt = nil
        secretSentAt = nil
    }

    /// The question ssh is asking at the cursor, if it's one for a secret ("user@host's password:", "Enter passphrase
    /// for key …:", "Verification code:"), and the line it's on. Not once logged in, nor in a full-screen program.
    private var secretQuestion: (text: String, line: Int)? {
        guard terminal.sshControlPath == nil, !terminal.usingAlt else { return nil }
        let text = terminal.cursorLineText.trimmingCharacters(in: .whitespaces)
        let lower = text.lowercased()
        guard text.hasSuffix(":"), text.count < 200,
              ["password", "passphrase", "passcode", "verification code", "one-time", "otp"].contains(where: lower.contains) else { return nil }
        return (text, terminal.cursorAbs)
    }

    /// Only into the very question the card asked: if that's gone (timed out, and back at the shell), a password
    /// typed there would show on screen and go into its history, so it isn't sent.
    private func answerSecret(_ secret: String, host: String) {
        guard let q = secretQuestion, q.line == secretAskedAt else {
            lostNotice?.endSecret()
            lostNotice?.setTitle("\(host) stopped asking; open the tab to log in")
            return
        }
        // Straight to the pty: the program asking reads it with echo off; nothing here keeps it.
        pty?.write(Array((secret + "\r").utf8))
        secretSentAt = q.line
        lostNotice?.endSecret()
        lostNotice?.setTitle("Logging in to \(host)…")
    }

    /// Dev aids (DevTools lost-notice, notice-reconnect, notice-secret, print-notice): the card as a lost connection
    /// shows it, with `command` as how to log back in.
    func devShowLostNotice(host: String, command: String) {
        lostSession = (host, command, terminal.currentBlock)
        offerReconnect(title: "Lost connection to \(host)")
    }
    var devLostNotice: CornerNoticeView? { lostNotice }
    /// Dev aid (print-lost): what's offered for a lost connection, and where.
    var devLostState: String {
        let card = lostNotice.map { "card=\($0.devTitle.debugDescription) button=\($0.devHasButton)" } ?? "card=none"
        return "lost=\(lostSession?.host ?? "none") reconnecting=\(reconnecting) bar=\(lostBar != nil) \(card) alt=\(terminal.usingAlt) ssh=\(terminal.sshControlPath ?? "none") ready=\(remote?.isReady ?? false)"
    }

    /// Logs back in where the connection was lost, as the bar's Reconnect does.
    func reconnectLost() {
        guard let command = lostSession?.command else { return NSSound.beep() }
        reconnect(command)
    }

    /// Runs `command` at this pane's prompt (once the shell is back at one); not while something else has the pane.
    func reconnect(_ command: String) {
        guard !exited, terminal.sshControlPath == nil, !terminal.usingAlt, !hasRunningJob else { return NSSound.beep() }
        reconnecting = lostSession != nil
        updateLostBar()
        if terminal.currentBlock?.state == .prompt {
            send("\u{15}" + command + "\r")
        } else {
            pendingCommand = command
            pendingCommandRuns = true
        }
        window?.makeFirstResponder(self)
    }

    func terminalOpenSettings(_ t: Terminal) {
        SettingsWindowController.shared.present()
    }

    func terminalClipboardWrite(_ t: Terminal, text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func terminalScreenSwitched(_ t: Terminal) {
        selectedTurnLine = nil
        collapsedTurns.removeAll()
        selection = nil
        scrollOffset = 0
        clearSearchMatches()
        needsDisplay = true
    }

    func terminalSyncEnded(_ t: Terminal) { redrawChanges() }

    func terminalColor(_ t: Terminal, code: Int) -> (UInt8, UInt8, UInt8) {
        let th = palette.theme
        switch code {
        case 10: return th.foreground.rgbBytes
        case 11: return th.background.rgbBytes
        case 12: return th.cursor.rgbBytes
        default: return th.paletteColor(max(0, min(255, code - 256))).rgbBytes
        }
    }

    func terminalPixelSize(_ t: Terminal) -> (width: Int, height: Int) {
        (Int(CGFloat(terminal.cols) * fonts.cellW), Int(CGFloat(terminal.rows) * fonts.cellH))
    }

    static func formatDuration(_ d: TimeInterval) -> String {
        if d < 1 { return "\(Int(d * 1000))ms" }
        if d < 60 { return String(format: "%.1fs", d) }
        let m = Int(d) / 60, s = Int(d) % 60
        if m < 60 { return "\(m)m \(s)s" }
        return "\(m / 60)h \(m % 60)m"
    }

    // MARK: - Display mapping (scrollback + collapsed blocks)

    private var codexHistory: (block: Int, cols: Int, first: Int, top: Int, gaps: [ClosedRange<Int>])?

    private func codexGaps() -> [ClosedRange<Int>] {
        guard agent?.kind == .codex, let block = terminal.currentBlock else { codexHistory = nil; return [] }
        // Codex receives mouse coordinates in physical screen rows. Removing
        // its padding shifts selections and the Back to bottom click target.
        if terminal.usingAlt { return terminal.mouseMode == .none ? terminal.codexExtraPadding() : [] }
        // Scrollback is immutable between scrolls. Recheck only prompts that
        // can still wrap into the live screen while the user is typing.
        var split = terminal.screenTopAbs
        while split > terminal.firstAbs, let bg = terminal.line(abs: split - 1)?.cells.first?.bg, bg != 0 { split -= 1 }
        split = max(terminal.firstAbs, split - 1)
        if codexHistory?.block != block.id || codexHistory?.cols != terminal.cols ||
            codexHistory?.first != terminal.firstAbs || codexHistory?.top != split {
            codexHistory = (block.id, terminal.cols, terminal.firstAbs, split, terminal.codexExtraPadding(before: split))
        }
        return (codexHistory?.gaps ?? []) + terminal.codexExtraPadding(from: split)
    }

    func computeRowMap() {
        let rows = terminal.rows
        if rowMap.count != rows { rowMap = Array(repeating: -1, count: rows) }
        let gaps = codexGaps()
        if terminal.usingAlt {
            hiddenRanges = terminal.showsAgentTurns ? collapsedTurnRanges() : []
            hiddenRanges += gaps.filter { gap in !hiddenRanges.contains { $0.contains(gap.lowerBound) } }
            hiddenRanges.sort { $0.lowerBound < $1.lowerBound }
            let skipped = hiddenRanges.reduce(0) { $0 + $1.count }
            for r in 0..<rows { rowMap[r] = r < skipped ? -1 : displayToAbs(r - skipped) }
            return
        }
        let first = terminal.firstAbs
        var ranges: [ClosedRange<Int>] = []
        for b in terminal.blocks where b.collapsed && b.state == .finished {
            guard let o = b.outputLine, let e = b.endLine, e >= o else { continue }
            let lo = max(o, first)
            guard e >= lo, (ranges.last?.upperBound ?? Int.min) < lo else { continue }
            ranges.append(lo...e)
        }
        ranges += gaps
        ranges += collapsedTurnRanges()
        // Claude Code's edit diffs, shown in the files-changed pill's panel instead.
        if Config.shared.hideAgentEditDiffs, Config.shared.showFilesChangedPill {
            for b in terminal.blocks where isClaudeBlock(b) { ranges += terminal.agentEditDiffRanges(in: b) }
        }
        ranges = ranges.filter { $0.upperBound >= first }.map { max($0.lowerBound, first)...$0.upperBound }.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Int>] = []
        for r in ranges {
            if let last = merged.last, r.lowerBound <= last.upperBound + 1 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        hiddenRanges = merged
        let total = totalDisplayLines
        scrollOffset = max(0, min(scrollOffset, total - rows))
        let top = max(0, total - rows - scrollOffset)
        for r in 0..<rows {
            let d = top + r
            rowMap[r] = d < total ? displayToAbs(d) : -1
        }
    }

    /// A block that's a Claude Code session: its command names claude, or one of your aliases for it ("c --resume …",
    /// as a restored session continues), or it's running and Claude Code is what's in the foreground.
    private func isClaudeBlock(_ b: Block) -> Bool {
        if b.isAgentSession { return !(b === terminal.currentBlock && runningAgent == .codex) }
        if b.state == .running, runningAgent == .claude, !exited { return true }
        let first = b.command.split(separator: " ").first.map(String.init) ?? ""
        return !first.isEmpty && AliasStore.shared.aliases.contains { $0.name == first && Block.namesAgentSession($0.command) }
    }

    var totalDisplayLines: Int {
        if terminal.usingAlt { return terminal.rows }
        return terminal.scrollback.count + terminal.rows - hiddenRanges.reduce(0) { $0 + $1.count }
    }

    var maxScrollOffset: Int { max(0, totalDisplayLines - terminal.rows) }

    /// The scrollbar's track and thumb, when there's scrollback to move through.
    func scrollbarGeometry() -> (track: CGRect, thumb: CGRect)? {
        let total = totalDisplayLines, rows = terminal.rows
        guard total > rows else { return nil }
        let w: CGFloat = scrollbarHover || scrollbarGrab != nil ? 9 : 4
        let trackH = bounds.height - 16
        let thumbH = max(24, trackH * CGFloat(rows) / CGFloat(total))
        let top = CGFloat(total - rows - scrollOffset) / CGFloat(max(1, total - rows))
        let x = bounds.width - w - 3
        return (CGRect(x: x, y: 8, width: w, height: trackH), CGRect(x: x, y: 8 + (trackH - thumbH) * top, width: w, height: thumbH))
    }

    /// The strip along the right edge where the pointer works the scrollbar.
    func inScrollbarZone(_ p: NSPoint) -> Bool {
        scrollbarGeometry() != nil && p.x >= bounds.width - Self.scrollbarStrip && p.x <= bounds.width && p.y >= 4 && p.y <= bounds.height - 4
    }

    /// Scrolls so the thumb, held at `scrollbarGrab`, sits under the pointer's `y`.
    func dragScrollbar(to y: CGFloat) {
        guard let g = scrollbarGeometry() else { return }
        let thumbTop = y - (scrollbarGrab ?? 0.5) * g.thumb.height
        let travel = max(1, g.track.height - g.thumb.height)
        let frac = min(max((thumbTop - g.track.minY) / travel, 0), 1)
        let target = Int(((1 - frac) * CGFloat(maxScrollOffset)).rounded())
        if target != scrollOffset {
            scrollOffset = target
            needsDisplay = true
        }
        lastScrollTime = Date()
    }

    func displayToAbs(_ d: Int) -> Int {
        var a = terminal.firstAbs + d
        for h in hiddenRanges {
            if h.lowerBound <= a { a += h.count } else { break }
        }
        return a
    }

    func absToDisplay(_ a: Int) -> Int {
        var hidden = 0
        for h in hiddenRanges {
            if h.upperBound < a { hidden += h.count }
            else if h.lowerBound <= a { return h.lowerBound - 1 - terminal.firstAbs - hidden }
            else { break }
        }
        return a - terminal.firstAbs - hidden
    }

    /// Scrolls so that the given absolute line is visible, `context` rows from the top.
    func scrollToAbs(_ a: Int, context: Int = 1) {
        computeRowMap()
        let d = absToDisplay(a)
        let want = totalDisplayLines - terminal.rows - (d - context)
        smoothScroll(to: want)
    }

    // MARK: - Blocks

    func blockAt(abs a: Int) -> Block? {
        let blocks = terminal.blocks
        var lo = 0, hi = blocks.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if blocks[mid].promptLine <= a { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard found >= 0 else { return nil }
        let b = blocks[found]
        return a <= b.lastLine(cursorAbs: terminal.cursorAbs) ? b : nil
    }

    /// Visible blocks with the first/last screen row they occupy.
    func visibleBlockSpans() -> [(block: Block, first: Int, last: Int)] {
        guard !terminal.usingAlt else { return [] }
        var result: [(Block, Int, Int)] = []
        var cur: Block?
        var first = 0
        for r in 0..<rowMap.count {
            let a = rowMap[r]
            let b = a >= 0 ? blockAt(abs: a) : nil
            if b !== cur {
                if let c = cur { result.append((c, first, r - 1)) }
                cur = b
                first = r
            }
        }
        if let c = cur { result.append((c, first, rowMap.count - 1)) }
        return result.filter { $0.0.state != .prompt }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        fullRedrawPending = false
        // The chat covers it: only the window's background shows through.
        if chatShown {
            ctx.clear(dirtyRect)
            return
        }
        computeRowMap()
        var list: UnsafePointer<NSRect>?
        var count = 0
        getRectsBeingDrawn(&list, count: &count)
        let rects = count > 0 ? list.map { Array(UnsafeBufferPointer(start: $0, count: count)) } ?? [dirtyRect] : [dirtyRect]
        let full = rects.contains { $0.contains(bounds) }
        drawingRects = rects
        // Only some rows are being repainted: start them from clear, as a whole redraw does.
        if !full { rects.forEach { ctx.clear($0) } }
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.setShouldSmoothFonts(false)

        let spans = visibleBlockSpans()
        // Mid-glide the content sits part of a line up; the scrollbar and buttons in drawOverlays don't move.
        ctx.saveGState()
        // Under Claude Code's header nothing shows: text lifted over a grown thumbnail, or the thumbnail itself.
        if let inset = chat?.headerInset, inset > 0 {
            ctx.clip(to: CGRect(x: 0, y: inset, width: bounds.width, height: max(0, bounds.height - inset)))
        }
        if scrollPixelShift != 0 { ctx.translateBy(x: 0, y: -scrollPixelShift) }
        layoutImageChips()
        func content() {
            drawBlockBackgrounds(ctx, spans)
            drawTurnBackground(ctx)
            drawCodeBoxes(ctx)
            drawPromptBands(ctx)
            drawCells(ctx)
            drawCursor(ctx)
            drawMarkedText(ctx)
            drawBlockChrome(ctx, spans)
            drawCopyButtons(ctx)
            drawTurnChrome(ctx)
            drawPromptChangeChips(ctx)
        }
        let lifts = imageChipState.lifts
        if lifts.isEmpty {
            content()
        } else {
            // Thumbnails grown taller than their blank rows: the text above each is drawn that much higher.
            for seg in ImageTokens.segments(lifts) {
                ctx.saveGState()
                ctx.translateBy(x: 0, y: -CGFloat(seg.shift))
                let top = seg.from.isFinite ? CGFloat(seg.from) : -10_000, bottom = seg.to.isFinite ? CGFloat(seg.to) : 10_000
                ctx.clip(to: CGRect(x: -10_000, y: top, width: 20_000, height: bottom - top))
                content()
                ctx.restoreGState()
            }
        }
        drawImageChips(ctx)
        ctx.restoreGState()
        drawLinkCard(ctx)
        drawOverlays(ctx)
        drawImagePreview(ctx)
        recordDrawn(rects, full: full)
    }

    // MARK: - Smooth scrolling

    /// Glides to `target` lines from the bottom (jump to bottom, ⌘↑/⌘↓, jump to prompt, Home/End…) instead of
    /// jumping: eased over 0.2–0.35s, longer for longer trips. Scrolling by hand stays direct.
    func smoothScroll(to target: Int) {
        computeRowMap()
        let target = max(0, min(target, maxScrollOffset))
        let current = glidePosition
        lastScrollTime = Date()
        guard abs(CGFloat(target) - current) >= 1, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            endGlide()
            scrollOffset = target
            needsDisplay = true
            return
        }
        let duration = min(0.35, 0.2 + Double(abs(CGFloat(target) - current)) * 0.002)
        scrollGlide = (current, CGFloat(target), CACurrentMediaTime(), duration)
        guard scrollGlideTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.stepGlide() }
        RunLoop.main.add(t, forMode: .common)
        scrollGlideTimer = t
        stepGlide()
    }

    /// Where the view is now, in lines from the bottom (between lines while gliding).
    private var glidePosition: CGFloat { CGFloat(scrollOffset) - scrollPixelShift / fonts.cellH }

    private func stepGlide() {
        guard let g = scrollGlide else { return endGlide() }
        let p = min(1, (CACurrentMediaTime() - g.start) / g.duration)
        let e = CGFloat(1 - pow(1 - p, 3))
        let pos = max(0, g.from + (g.to - g.from) * e)
        // Rows for the line above the position; the content is then drawn shifted up by the remainder.
        glideIsSetting = true
        scrollOffset = min(Int(pos.rounded(.up)), maxScrollOffset)
        glideIsSetting = false
        scrollPixelShift = max(0, (CGFloat(scrollOffset) - pos) * fonts.cellH)
        lastScrollTime = Date()
        needsDisplay = true
        if p >= 1 {
            glideIsSetting = true
            scrollOffset = Int(g.to)
            glideIsSetting = false
            endGlide()
        }
    }

    private func endGlide() {
        scrollGlideTimer?.invalidate()
        scrollGlideTimer = nil
        scrollGlide = nil
        if scrollPixelShift != 0 {
            scrollPixelShift = 0
            needsDisplay = true
        }
    }

    func rowY(_ r: Int) -> CGFloat { padTop + CGFloat(r) * fonts.cellH }

    /// Screen rows (first, last) a box occupies, if any of it is visible.
    private func visibleRows(_ b: CodeBox) -> (Int, Int)? {
        guard let r0 = rowMap.firstIndex(where: { b.contains(line: $0) }),
              let r1 = rowMap.lastIndex(where: { b.contains(line: $0) }) else { return nil }
        return (r0, r1)
    }

    /// How far a code block's panel reaches above its first row and below its last: into the empty lines Claude leaves
    /// around it, so the code has room inside its border, or just clear of the text where there's no empty line.
    func codeBoxPadding(_ b: CodeBox, rows r0: Int, _ r1: Int) -> (top: CGFloat, bottom: CGFloat) {
        func blank(_ r: Int, _ a: Int) -> Bool { rowMap.indices.contains(r) && rowMap[r] == a && (terminal.line(abs: a)?.isBlank ?? false) }
        return (blank(r0 - 1, b.first - 1) ? 5 : 1, blank(r1 + 1, b.last + 1) ? 5 : 1)
    }

    /// A tinted, outlined panel behind each code block (tables already have their own border).
    private func drawCodeBoxes(_ ctx: CGContext) {
        let th = palette.theme
        for b in codeBoxes where b.kind == .code {
            guard let (r0, r1) = visibleRows(b) else { continue }
            var x = max(2, padX + CGFloat(b.indent) * fonts.cellW - 9)
            // Keep the edge clear of anything left of the code, such as the "⏺" before a reply's first line.
            var left = -1
            for r in r0...r1 {
                guard let l = terminal.line(abs: rowMap[r]) else { continue }
                for c in stride(from: min(b.indent, l.cells.count) - 1, to: left, by: -1)
                where l.cells[c].ch != 0 && l.cells[c].ch != 0x20 { left = c; break }
            }
            if left >= 0 { x = max(x, min(padX + CGFloat(left + 1) * fonts.cellW + 3, padX + CGFloat(b.indent) * fonts.cellW - 3)) }
            let pad = codeBoxPadding(b, rows: r0, r1)
            // Its left edge follows the cells (fractional points): on whole pixels, so the border is one crisp line.
            let rect = ctx.pixelAligned(CGRect(x: x, y: rowY(r0) - pad.top, width: bounds.width - padX + 6 - x,
                                               height: CGFloat(r1 - r0 + 1) * fonts.cellH + pad.top + pad.bottom))
            let path = CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            ctx.setFillColor(th.foreground.withAlphaComponent(0.045).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(th.border.cgColor)
            ctx.strokeInside(rect, radius: 6)
            drawBoxSelection(b, in: rect, rows: r0...r1, ctx)
        }
    }

    /// Dev aid (DevTools pretend-claude): as if Claude Code were running here, for drawing what's drawn only then.
    func devPretendClaude(_ status: AgentStatus = .waiting, kind: AgentKind = .claude) {
        devPretendingClaude = true
        agent = AgentInfo(kind: kind, status: status)
        needsDisplay = true
        // Its header and Chat | Terminal switch, as for Claude Code running.
        updateChat()
    }
    private(set) var devPretendingClaude = false

    /// Development aid (pretend-claude-off): the agent devPretendClaude pretended to run has ended.
    func devStopPretending() {
        devPretendingClaude = false
        agent = nil
        needsDisplay = true
        updateChat()
    }

    /// Lines (absolute) whose background of this color (packed) isn't painted: a prompt sent to Claude Code (see
    /// `drawPromptBands`).
    private var promptPlain: [Int: UInt32] = [:]
    private var editingPromptRows = Set<Int>()

    /// Prompts sent to Claude Code, in place of the fixed grey it paints behind them: a box in the theme's accent with a
    /// border, as the code boxes have (as on Windows; Core's PromptBands finds them).
    private func drawPromptBands(_ ctx: CGContext) {
        promptPlain = [:]
        editingPromptRows.removeAll(keepingCapacity: true)
        guard agent != nil, (!terminal.usingAlt || agent?.kind == .codex), let top = rowMap.first(where: { $0 >= 0 }), let bottom = rowMap.last(where: { $0 >= 0 }) else { return }
        // From a little above the screen, so a prompt that starts above it is still known as one.
        let bands = terminal.promptBands(from: top, through: bottom, codex: agent?.kind == .codex)
        let th = palette.theme
        let selected = selectedTurnRows
        let copying = agent?.kind == .codex && terminal.codexTranscriptMode == .copying
        let input = agent?.kind == .codex ? terminal.codexInputRows() : nil
        for b in bands {
            for a in b.first...b.last { promptPlain[a] = b.bg }
            // Use Codex's padding for the same two dividers as Claude's live editor.
            if let input, b.first == input.lowerBound - 1 {
                ctx.setFillColor(th.dimText.cgColor)
                for a in [b.first, b.last] {
                    guard let r = rowMap.firstIndex(of: a) else { continue }
                    ctx.fill(ctx.pixelAligned(CGRect(x: padX, y: rowY(r) + fonts.cellH / 2,
                                                     width: CGFloat(terminal.cols) * fonts.cellW, height: 1)))
                }
                continue
            }
            let editing = agent?.kind == .codex && !copying && b.selectedForEdit(terminal.line(abs:))
            if editing { editingPromptRows.formUnion(b.first...b.last) }
            var first = b.first, last = b.last
            if agent?.kind == .codex {
                if first < last, terminal.line(abs: first)?.text().isEmpty == true { first += 1 }
                if first < last, terminal.line(abs: last)?.text().isEmpty == true { last -= 1 }
            }
            guard let r0 = rowMap.firstIndex(where: { $0 >= first && $0 <= last }),
                  let r1 = rowMap.lastIndex(where: { $0 >= first && $0 <= last }) else { continue }
            // The prompt of the selected turn: nothing of its own inside the selection's outline and fill, which already
            // set the whole turn apart (a box of its own was a second accent border a point from the outline's).
            if let sel = selected, sel.first >= r0, sel.first <= r1 { continue }
            let x = max(2, padX - 6), right = min(padX + CGFloat(terminal.cols) * fonts.cellW + 4, contentRight)
            let inset: CGFloat = agent?.kind == .codex ? 0 : 2
            let rect = ctx.pixelAligned(CGRect(x: x, y: rowY(r0) - inset, width: right - x, height: CGFloat(r1 - r0 + 1) * fonts.cellH + 2 * inset))
            let path = CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil)
            let tint: CGFloat = editing ? (th.isDark ? 0.27 : 0.17) : (th.isDark ? 0.10 : 0.08)
            ctx.setFillColor(th.accent.withAlphaComponent(tint).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(th.accent.withAlphaComponent(editing ? 1 : 0.45).cgColor)
            ctx.strokeInside(rect, radius: 8)
        }
    }

    /// On the box of a prompt you sent that changed files (see PromptChangesPanel): a chip at its right saying how many,
    /// which opens the files-changed panel at that prompt.
    private func drawPromptChangeChips(_ ctx: CGContext) {
        guard let pc = promptChanges, pc.active, terminal.showsAgentTurns, let top = rowMap.first(where: { $0 >= 0 }),
              let bottom = rowMap.last(where: { $0 >= 0 }) else { return }
        let bands = terminal.promptBands(from: top, through: bottom, codex: agent?.kind == .codex)
        let font = NSFont.systemFont(ofSize: max(10, fonts.size - 2.5), weight: .medium)
        let right = min(padX + CGFloat(terminal.cols) * fonts.cellW + 4, contentRight)
        let inputStart = agent?.kind == .codex ? terminal.codexInputRows()?.lowerBound : nil
        for b in bands {
            let start = agent?.kind == .codex && terminal.line(abs: b.first)?.text().isEmpty == true ? b.first + 1 : b.first
            guard start <= b.last, start != inputStart,
                  let r0 = rowMap.firstIndex(where: { $0 >= start && $0 <= b.last }) else { continue }
            let typed = (b.first...b.last).compactMap { terminal.line(abs: $0)?.text() }.joined(separator: " ")
            guard let entry = pc.tracker.entry(matching: typed), !entry.files.isEmpty else { continue }
            let n = entry.files.count
            let label = "✎ \(n) file\(n == 1 ? "" : "s") changed"
            let w = ceil((label as NSString).size(withAttributes: [.font: font]).width) + 14
            let rect = drawChip(label, x: right - w - 8, centerY: rowY(r0) + fonts.cellH / 2, ctx)
            let id = entry.prompt.id
            collapseChips.append((rect, { [weak pc] in pc?.show(prompt: id) }))
        }
    }

    /// Whether a selection on line `a` is drawn by `drawBoxSelection` rather than cell by cell.
    private func selectionDrawnByBox(line a: Int) -> Bool {
        guard let s = selection, !s.rect else { return false }
        return codeBoxes.contains { $0.kind == .code && $0.contains(line: a) }
    }

    /// The selection inside a code box, as an editor draws it: one rounded shape kept within the panel, starting
    /// at the selection's first character and ending after its last, full width on the lines between.
    private func drawBoxSelection(_ b: CodeBox, in box: CGRect, rows: ClosedRange<Int>, _ ctx: CGContext) {
        guard let s = selection, !s.rect else { return }
        let cw = fonts.cellW
        let left = box.minX + 4, right = box.maxX - 4
        var group: [(lo: CGFloat, hi: CGFloat)] = []
        var groupTop: CGFloat = 0
        func flush() {
            if !group.isEmpty { ctx.addPath(Self.roundedStaircase(group, top: groupTop, rowH: fonts.cellH, radius: 4)) }
            group = []
        }
        for r in rows {
            let a = rowMap[r]
            guard a >= 0, let cols = selectionCols(forLine: a) else { flush(); continue }
            let lo = a == s.start.line && cols.lowerBound > b.indent ? max(left, padX + CGFloat(cols.lowerBound) * cw) : left
            let hi = a == s.end.line ? min(right, padX + CGFloat(cols.upperBound + 1) * cw) : right
            guard hi > lo else { flush(); continue }
            // Lines whose highlights don't touch (the end of one, the start of the next) are separate shapes.
            if let prev = group.last, lo >= prev.hi || hi <= prev.lo { flush() }
            if group.isEmpty { groupTop = rowY(r) }
            group.append((lo, hi))
        }
        flush()
        ctx.setFillColor(palette.selection)
        ctx.fillPath()
    }

    /// The outline of stacked row spans (each overlapping the next), with every corner rounded, inside and out.
    static func roundedStaircase(_ spans: [(lo: CGFloat, hi: CGFloat)], top: CGFloat, rowH: CGFloat, radius: CGFloat) -> CGPath {
        var pts: [CGPoint] = []
        for (i, s) in spans.enumerated() {
            pts.append(CGPoint(x: s.hi, y: top + CGFloat(i) * rowH))
            pts.append(CGPoint(x: s.hi, y: top + CGFloat(i + 1) * rowH))
        }
        for (i, s) in spans.enumerated().reversed() {
            pts.append(CGPoint(x: s.lo, y: top + CGFloat(i + 1) * rowH))
            pts.append(CGPoint(x: s.lo, y: top + CGFloat(i) * rowH))
        }
        // Drop repeated points and the middle of straight runs, so only real corners are left.
        var changed = true
        while changed && pts.count > 4 {
            changed = false
            for i in pts.indices.reversed() where pts.count > 4 {
                let p = pts[(i + pts.count - 1) % pts.count], v = pts[i], n = pts[(i + 1) % pts.count]
                let same = abs(p.x - v.x) < 0.5 && abs(p.y - v.y) < 0.5
                let straight = (abs(p.x - v.x) < 0.5 && abs(v.x - n.x) < 0.5) || (abs(p.y - v.y) < 0.5 && abs(v.y - n.y) < 0.5)
                if same || straight { pts.remove(at: i); changed = true }
            }
        }
        let path = CGMutablePath()
        let last = pts[pts.count - 1]
        path.move(to: CGPoint(x: (last.x + pts[0].x) / 2, y: (last.y + pts[0].y) / 2))
        for i in pts.indices {
            let p = pts[(i + pts.count - 1) % pts.count], v = pts[i], n = pts[(i + 1) % pts.count]
            let before: CGFloat = hypot(v.x - p.x, v.y - p.y), after: CGFloat = hypot(n.x - v.x, n.y - v.y)
            let r = min(radius, before / 2, after / 2)
            path.addArc(tangent1End: v, tangent2End: n, radius: r)
        }
        path.closeSubpath()
        return path
    }

    /// Dev aid (DevTools move-to): where the Copy buttons showing are.
    var devCopyButtons: String { codeCopyButtons.map { "\(Int($0.0.minX)),\(Int($0.0.minY)) \(Int($0.0.width))x\(Int($0.0.height))" }.joined(separator: " ") }

    /// "Copy" at the top right of the box under the mouse (and one just copied, saying so), when its first line is on
    /// screen.
    private func drawCopyButtons(_ ctx: CGContext) {
        codeCopyButtons = []
        let th = palette.theme
        for (i, b) in codeBoxes.enumerated() where i == hoverBox || i == copiedBox {
            guard let r = rowMap.firstIndex(of: b.first) else { continue }
            let copied = copiedBox == i
            // Above the box at its top right, flush with its right edge and a few points clear of its top border, so it
            // never covers a long first line: in the empty line Claude usually leaves before a block, or in the line of
            // text just above when that ends well short of the button ("…Push when you're ready:"). Inside the box, on
            // its first line, only when neither has room. A table's lines up with its own right border (its first line's
            // border), a few points clear of that border, drawn through the middle of its first row.
            func textClear(_ row: Int, of x: CGFloat) -> Bool {
                guard row >= 0, rowMap[row] >= 0, let l = terminal.line(abs: rowMap[row]) else { return row < 0 }
                let lastText = l.cells.lastIndex { $0.ch != 0 && $0.ch != 0x20 } ?? -1
                return padX + CGFloat(lastText + 1) * fonts.cellW < x - 110
            }
            let above = r > 0 && rowMap[r - 1] == b.first - 1 ? terminal.line(abs: b.first - 1) : nil
            let emptyAbove = above?.isBlank ?? false
            var rightX = bounds.width - padX + 6
            if b.kind == .table, let first = terminal.line(abs: b.first),
               let end = first.cells.lastIndex(where: { $0.ch != 0 && $0.ch != 0x20 }) {
                rightX = min(padX + (CGFloat(end) + 0.5) * fonts.cellW + 0.5, rightX)  // ┐ is drawn through its cell's middle
            }
            let roomAbove = above != nil && (emptyAbove || textClear(r - 1, of: rightX))
            // The panel reaches up into an empty line (see codeBoxPadding), so there the button, a few points clear of it,
            // rises into the line above that when nothing's written there under it; otherwise it keeps within the empty line.
            let boxTop = b.kind == .table ? rowY(r) + fonts.cellH / 2
                : rowY(r) - (b.kind == .code ? codeBoxPadding(b, rows: r, r).top : 1)
            let clearAbove = b.kind == .table || !emptyAbove || textClear(r - 2, of: rightX)
            let rect = drawCopyPill(copied ? "Copied" : b.kind == .table ? "Copy table" : "Copy", copied: copied, hover: hoverCopyButton == i,
                                    rightX: roomAbove ? rightX : b.kind == .table ? rightX - 6 : bounds.width - padX + 2,
                                    top: { roomAbove ? (clearAbove ? boxTop - $0 - 3 : max(self.rowY(r) - self.fonts.cellH - 1, boxTop - $0 - 3))
                                                     : self.rowY(r) + (self.fonts.cellH - $0) / 2 }, ctx)
            codeCopyButtons.append((rect, i))
        }
    }

    /// A small "⧉ Copy…" button ending at `rightX`; `top` gives its top edge from its height. Returns its rect.
    private func drawCopyPill(_ text: String, symbol: String = "doc.on.doc", copied: Bool, hover: Bool, rightX: CGFloat, top: (CGFloat) -> CGFloat,
                              _ ctx: CGContext) -> CGRect {
        let th = palette.theme
        let font = NSFont.systemFont(ofSize: max(10, fonts.size - 2.5), weight: .medium)
        let color = copied ? th.green : hover ? th.foreground : th.dimText
        let label = NSAttributedString(string: copied ? "✓ " + text : text, attributes: [.font: font, .foregroundColor: color])
        let icon = copied ? nil : NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: font.pointSize - 1, weight: .medium).applying(.init(paletteColors: [color])))
        let size = label.size()
        let w = size.width + 16 + (icon.map { $0.size.width + 4 } ?? 0)
        let h = size.height + 4
        // On whole device pixels, with the border just inside the edge, so it's one crisp line rather than smeared
        // across two or three (the box and row positions it's measured from are rarely whole).
        let rect = ctx.pixelAligned(CGRect(x: rightX - w, y: top(h), width: w, height: h))
        let pill = CGPath(roundedRect: rect, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.setFillColor(th.surface.cgColor)
        ctx.addPath(pill)
        ctx.fillPath()
        if hover || copied {
            ctx.setFillColor(th.foreground.withAlphaComponent(0.08).cgColor)
            ctx.addPath(pill)
            ctx.fillPath()
        }
        ctx.setStrokeColor(th.border.cgColor)
        ctx.strokeInside(rect, radius: 5)
        var tx = rect.minX + 8
        if let icon {
            NSGraphicsContext.saveGraphicsState()
            let flipped = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.current = flipped
            let at = ctx.pixelAligned(CGPoint(x: tx, y: rect.midY - icon.size.height / 2))
            icon.draw(in: CGRect(origin: at, size: icon.size))
            NSGraphicsContext.restoreGraphicsState()
            tx += icon.size.width + 4
        }
        // The baseline on a whole pixel too, so the text's stems and edges are as sharp as the terminal's.
        let baseline = ctx.pixelAligned(CGPoint(x: tx, y: rect.minY + 2 + font.ascender))
        drawLabel(label, at: CGPoint(x: baseline.x, y: baseline.y - font.ascender), ctx)
        return rect
    }


    /// Copies a command and its output (as ⌘⌥C does) and shows "Copied" on its button for a moment.
    func copyOutput(of b: Block) {
        AgentChats.putOnClipboard(blockText(b, includeCommand: true))
        copiedBlock = b
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.copiedBlock === b else { return }
            self.copiedBlock = nil
            self.needsDisplay = true
        }
    }

    func copyBox(_ i: Int) {
        guard codeBoxes.indices.contains(i) else { return }
        codeBoxes[i].copy()
        copiedBox = i
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.copiedBox == i else { return }
            self.copiedBox = nil
            self.needsDisplay = true
        }
    }

    /// The rounded outline around a selected block or prompt, whose tint fills exactly this shape.
    /// The strip along the right edge the scrollbar works in. What's drawn over the text (a selection's outline, a
    /// prompt's box, the files-changed pill) stops short of it, so they all end at one line.
    static let scrollbarStrip: CGFloat = 14
    /// That line.
    var contentRight: CGFloat { bounds.width - Self.scrollbarStrip }

    func selectionOutline(top: CGFloat, height: CGFloat) -> CGPath {
        CGPath(roundedRect: CGRect(x: 3, y: top + 1, width: contentRight - 3, height: height - 2), cornerWidth: 6, cornerHeight: 6, transform: nil)
    }

    /// That outline's 1.5pt line, on whole pixels so it's crisp (centered on the outline's edge, give or take a quarter
    /// point).
    func strokeSelectionOutline(top: CGFloat, height: CGFloat, _ ctx: CGContext) {
        ctx.strokeInside(CGRect(x: 3, y: top + 1, width: contentRight - 3, height: height - 2).insetBy(dx: -0.75, dy: -0.75),
                         radius: 6.75, width: 1.5)
    }

    private func drawBlockBackgrounds(_ ctx: CGContext, _ spans: [(block: Block, first: Int, last: Int)]) {
        let th = palette.theme
        for s in spans {
            let top = rowY(s.first) - 2, height = CGFloat(s.last - s.first + 1) * fonts.cellH + 4
            if isSelected(s.block) {
                // Inside its outline (drawn with the block's chrome), not past it.
                ctx.setFillColor(th.accent.withAlphaComponent(0.11).cgColor)
                ctx.addPath(selectionOutline(top: top, height: height))
                ctx.fillPath()
            } else if s.block.failed {
                ctx.setFillColor(th.red.withAlphaComponent(0.07).cgColor)
                ctx.fill(CGRect(x: 0, y: top, width: bounds.width, height: height))
            }
        }
    }

    private func selectionCols(forLine a: Int) -> ClosedRange<Int>? {
        guard let s = selection else { return nil }
        let st = s.start, en = s.end
        guard a >= st.line && a <= en.line else { return nil }
        if s.rect { return s.cols }
        let lo = a == st.line ? st.col : 0
        let hi = a == en.line ? en.col : terminal.cols - 1
        return lo <= hi ? lo...hi : nil
    }

    // Reused per-row buffers
    /// The parts of the view being repainted this frame.
    private var drawingRects: [CGRect] = []
    private var rowFG: [CGColor] = []
    private var rowBG: [CGColor?] = []
    /// The text run being put together (UTF-16), kept between rows for its storage.
    private var runText: [UniChar] = []

    private func drawCells(_ ctx: CGContext) {
        let cols = terminal.cols
        let cw = fonts.cellW, ch = fonts.cellH
        if rowFG.count != cols {
            rowFG = Array(repeating: palette.fg, count: cols)
            rowBG = Array(repeating: nil, count: cols)
        }
        let reverse = terminal.reverseVideo
        let copying = agent?.kind == .codex && terminal.codexTranscriptMode == .copying
        // Read once: Core is a module of its own, so each of these is a call, and this runs for every cell.
        let bold = CellFlags.bold.rawValue, italic = CellFlags.italic.rawValue, dim = CellFlags.dim.rawValue
        let inverse = CellFlags.inverse.rawValue, invisible = CellFlags.invisible.rawValue
        let decorated = CellFlags([.underline, .doubleUnderline, .curlyUnderline, .strike]).rawValue

        for r in 0..<rowMap.count {
            let a = rowMap[r]
            // Rows being repainted, and their neighbours for any glyph reaching into them.
            let band = rowBand(r).insetBy(dx: 0, dy: -3)
            guard a >= 0, drawingRects.contains(where: { $0.intersects(band) }), let line = terminal.line(abs: a) else { continue }
            let y = rowY(r)
            let n = min(line.cells.count, cols)
            let sel = selectionCols(forLine: a)
            // Inside a code box the selection is already drawn, as one shape within the panel (drawBoxSelection).
            let boxSel = sel != nil && selectionDrawnByBox(line: a)
            let lineMatches = matchesByLine[a]
            // "[Image #N]" with its picture drawn there instead (see ImageChips.swift).
            let hiddenText = imageChipState.hidden[a]
            let editing = editingPromptRows.contains(a)
            // A scrollback line stops at its last character; a selection still highlights to the end of the row.
            let nb = sel != nil ? cols : n

            // Resolve colors
            for x in 0..<nb {
                let c = line.cell(x)
                let flags = c.flags.rawValue
                var fg = c.fg == 0 ? palette.fg : palette.color(c.fg, bold: flags & bold != 0)
                var bg: CGColor? = c.bg == 0 || promptPlain[a] == c.bg ? nil : palette.color(c.bg)
                if copying && flags & inverse != 0 && !reverse {
                    // Retain syntax colors across a Codex drag selection.
                    bg = palette.selection
                } else if (!editing && flags & inverse != 0) != reverse {
                    let f = fg
                    fg = bg ?? palette.bg
                    bg = f
                }
                // Block characters (a progress bar, a Powerline arrow) are shapes, not text: their colors stay.
                if palette.adjustsContrast, c.ch > 32, !(c.ch >= 0x2580 && c.ch <= 0x259F), !(c.ch >= 0xE0B0 && c.ch <= 0xE0B6) {
                    fg = palette.readable(fg, over: bg, dim: flags & dim != 0)
                }
                if flags & dim != 0 { fg = fg.copy(alpha: 0.5) ?? fg }
                if let lm = lineMatches {
                    for mi in lm {
                        let m = searchMatches[mi]
                        if x >= m.start && x <= m.end {
                            if mi == currentMatch { bg = palette.matchCurrent; fg = palette.matchText } else { bg = palette.match }
                        }
                    }
                }
                if let sel, sel.contains(x) { bg = boxSel ? nil : palette.selection }
                if let hiddenText, hiddenText.contains(where: { $0.contains(x) }) { fg = .clear }
                rowFG[x] = fg
                rowBG[x] = bg
            }

            // Backgrounds (merged runs)
            var x = 0
            while x < nb {
                guard let bg = rowBG[x] else { x += 1; continue }
                var e = x + 1
                while e < nb, let b2 = rowBG[e], b2 === bg || b2 == bg { e += 1 }
                ctx.setFillColor(bg)
                ctx.fill(CGRect(x: padX + CGFloat(x) * cw, y: y, width: CGFloat(e - x) * cw, height: ch))
                x = e
            }

            // Text
            let baseY = y + fonts.baseline
            var hasDecoration = false
            var runStart = 0
            var runStyle = -1
            var runColor: CGColor = palette.fg
            func flush() {
                if !runText.isEmpty {
                    let text = CFStringCreateWithCharacters(nil, runText, runText.count) ?? "" as CFString
                    drawString(text, style: runStyle, color: runColor, x: padX + CGFloat(runStart) * cw, baseline: baseY, ctx)
                    runText.removeAll(keepingCapacity: true)
                }
                runStyle = -1
            }
            for x in 0..<n {
                let c = line.cells[x]
                let flags = c.flags.rawValue
                if flags & decorated != 0 { hasDecoration = true }
                if c.width == 0 { continue }
                let v = c.ch
                if v == 0 || v == 32 || flags & invisible != 0 { flush(); continue }
                let style = (flags & bold != 0 ? 1 : 0) + (flags & italic != 0 ? 2 : 0)
                let fg = rowFG[x]
                let isBox = (v >= 0x2500 && v <= 0x259F) || (v >= 0xE0B0 && v <= 0xE0B6)
                if isBox, drawBoxChar(v, x: padX + CGFloat(x) * cw, y: y, w: cw, h: ch, color: fg, ctx) {
                    flush()
                    continue
                }
                let simple = c.width == 1 && (v < 0x7F || fonts.hasGlyph(v)) && line.extras?[x] == nil
                if simple {
                    if runStyle == style && !runText.isEmpty && (runColor === fg || runColor == fg) {
                        runText.append(UniChar(v))
                    } else {
                        flush()
                        runStyle = style
                        runColor = fg
                        runStart = x
                        runText.append(UniChar(v))
                    }
                } else {
                    flush()
                    if c.width == 1, line.extras?[x] == nil, let sym = fonts.symbol(v, style: style) {
                        drawSymbol(sym, color: fg, x: padX + CGFloat(x) * cw, baseline: baseY, ctx)
                        continue
                    }
                    let s = line.string(at: x)
                    let cellsWide = CGFloat(c.width == 2 ? 2 : 1)
                    drawString(s, style: style, color: fg, x: padX + CGFloat(x) * cw, baseline: baseY, ctx, fitWidth: cellsWide * cw)
                }
            }
            flush()

            // Decorations
            for x in 0..<(hasDecoration ? n : 0) {
                let c = line.cells[x]
                guard !c.flags.intersection([.underline, .doubleUnderline, .curlyUnderline, .strike]).isEmpty else { continue }
                let w = CGFloat(c.width == 2 ? 2 : 1) * cw
                let x0 = padX + CGFloat(x) * cw
                ctx.setFillColor(rowFG[x])
                let lw = fonts.lineWidth
                let uy = baseY + fonts.underlineOffset
                if c.flags.contains(.underline) { ctx.fill(CGRect(x: x0, y: uy, width: w, height: lw)) }
                if c.flags.contains(.doubleUnderline) {
                    ctx.fill(CGRect(x: x0, y: uy - lw, width: w, height: lw))
                    ctx.fill(CGRect(x: x0, y: uy + lw * 1.5, width: w, height: lw))
                }
                if c.flags.contains(.curlyUnderline) {
                    ctx.setStrokeColor(rowFG[x])
                    ctx.setLineWidth(lw)
                    let path = CGMutablePath()
                    path.move(to: CGPoint(x: x0, y: uy))
                    path.addCurve(to: CGPoint(x: x0 + w, y: uy), control1: CGPoint(x: x0 + w / 3, y: uy - 2.5), control2: CGPoint(x: x0 + 2 * w / 3, y: uy + 2.5))
                    ctx.addPath(path)
                    ctx.strokePath()
                }
                if c.flags.contains(.strike) {
                    ctx.fill(CGRect(x: x0, y: y + fonts.baseline - fonts.ascent * 0.32, width: w, height: lw))
                }
            }

            // Hovered link underline, on every row of one that wraps
            if let hu = hoverURL {
                for part in hu.rows.isEmpty ? [LinkRow(line: hu.line, start: hu.start, end: hu.end)] : hu.rows where part.line == a {
                    ctx.setFillColor(palette.accent)
                    ctx.fill(CGRect(x: padX + CGFloat(part.start) * cw, y: baseY + fonts.underlineOffset,
                                    width: CGFloat(part.end - part.start + 1) * cw, height: fonts.lineWidth))
                }
            }
        }
    }

    func drawString(_ s: String, style: Int, color: CGColor, x: CGFloat, baseline: CGFloat, _ ctx: CGContext, fitWidth: CGFloat? = nil) {
        drawString(s as CFString, style: style, color: color, x: x, baseline: baseline, ctx, fitWidth: fitWidth)
    }

    private func drawString(_ s: CFString, style: Int, color: CGColor, x: CGFloat, baseline: CGFloat, _ ctx: CGContext, fitWidth: CGFloat? = nil) {
        guard let attr = CFAttributedStringCreate(nil, s, textAttributes[max(0, style)]) else { return }
        let line = CTLineCreateWithAttributedString(attr)
        var dx: CGFloat = 0
        if let fit = fitWidth {
            let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            if w < fit { dx = (fit - w) / 2 }
        }
        ctx.setFillColor(color)
        ctx.textPosition = CGPoint(x: x + dx, y: baseline)
        CTLineDraw(line, ctx)
    }

    /// A fallback symbol, sized to the capitals and centered on them and in its cell (see FontSet.symbol).
    func drawSymbol(_ s: FontSet.Symbol, color: CGColor, x: CGFloat, baseline: CGFloat, _ ctx: CGContext) {
        ctx.saveGState()
        ctx.setFillColor(color)
        ctx.translateBy(x: x + fonts.cellW / 2, y: baseline - fonts.capHeight / 2)
        ctx.scaleBy(x: s.scale, y: s.scale)
        // Glyph positions are in text space, from the text position (where the last string ended) and through the
        // flipped text matrix: zero, and the ink's middle negated, put that middle at the cell's.
        ctx.textPosition = .zero
        var glyph = s.glyph
        var at = CGPoint(x: -s.ink.midX, y: -s.ink.midY)
        CTFontDrawGlyphs(s.font, &glyph, &at, 1, ctx)
        ctx.restoreGState()
    }

    private func drawCursor(_ ctx: CGContext) {
        guard terminal.cursorVisible, !exited else { return }
        let ca = terminal.cursorAbs
        guard let r = rowMap.firstIndex(of: ca), let line = terminal.line(abs: ca) else { return }
        let cx = min(terminal.cursorX, line.cells.count - 1)
        let cell = line.cells[cx]
        let w = CGFloat(cell.width == 2 ? 2 : 1) * fonts.cellW
        let x = padX + CGFloat(cx) * fonts.cellW
        let y = rowY(r)
        let color = palette.cursor
        if !isActiveForInput {
            ctx.setStrokeColor(color.copy(alpha: 0.7) ?? color)
            ctx.setLineWidth(1)
            ctx.stroke(CGRect(x: x + 0.5, y: y + 0.5, width: w - 1, height: fonts.cellH - 1))
            return
        }
        if cursorBlinks && !blinkOn { return }
        let glyphH = ceil(fonts.ascent + fonts.descent)
        let glyphTop = y + fonts.baseline - fonts.ascent
        switch cursorShapeValue {
        case .block:
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: x, y: y, width: w, height: fonts.cellH))
            if cell.ch != 0 && cell.ch != 32 {
                drawString(line.string(at: cx), style: fonts.styleIndex(cell.flags), color: palette.cursorText,
                           x: x, baseline: y + fonts.baseline, ctx)
            }
        case .bar:
            ctx.setFillColor(color)
            let path = CGPath(roundedRect: CGRect(x: x, y: glyphTop - 1, width: 2, height: glyphH + 2), cornerWidth: 1, cornerHeight: 1, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()
        case .underline:
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: x, y: y + fonts.baseline + fonts.underlineOffset, width: w, height: 2))
        }
    }

    /// Text being composed, over the cells from the cursor on: underlined, with the part being converted thicker.
    private func drawMarkedText(_ ctx: CGContext) {
        guard !markedText.isEmpty, let r = rowMap.firstIndex(of: terminal.cursorAbs) else { return }
        let x0 = padX + CGFloat(terminal.cursorX) * fonts.cellW, y = rowY(r)
        let widths = markedText.unicodeScalars.map { CGFloat(CharWidth.of($0.value)) }
        let w = widths.reduce(0, +) * fonts.cellW
        ctx.setFillColor(palette.bg)
        ctx.fill(CGRect(x: x0, y: y, width: w, height: fonts.cellH))
        drawString(markedText, style: 0, color: palette.fg, x: x0, baseline: y + fonts.baseline, ctx)
        let uy = y + fonts.baseline + fonts.underlineOffset
        ctx.setFillColor(palette.fg)
        ctx.fill(CGRect(x: x0, y: uy, width: w, height: fonts.lineWidth))
        // The clause the input method has selected, in UTF-16 offsets.
        let sel = markedSelection
        if sel.length > 0 {
            var offset = 0, start: CGFloat?, end = x0
            var x = x0
            for (i, sc) in markedText.unicodeScalars.enumerated() {
                if offset >= sel.location && offset < sel.location + sel.length {
                    if start == nil { start = x }
                    end = x + widths[i] * fonts.cellW
                }
                offset += sc.utf16.count
                x += widths[i] * fonts.cellW
            }
            if let start { ctx.fill(CGRect(x: start, y: uy, width: end - start, height: fonts.lineWidth * 2)) }
        }
        // Where the next character goes.
        let caretX = x0 + widths.prefix(caretScalarIndex()).reduce(0, +) * fonts.cellW
        ctx.setFillColor(palette.cursor)
        ctx.fill(CGRect(x: caretX, y: y + fonts.baseline - fonts.ascent - 1, width: 2, height: ceil(fonts.ascent + fonts.descent) + 2))
    }

    /// The scalar the input method's caret sits before (its selection's start, in UTF-16 offsets).
    private func caretScalarIndex() -> Int {
        var offset = 0
        for (i, sc) in markedText.unicodeScalars.enumerated() {
            if offset >= markedSelection.location { return i }
            offset += sc.utf16.count
        }
        return markedText.unicodeScalars.count
    }

    private func drawBlockChrome(_ ctx: CGContext, _ spans: [(block: Block, first: Int, last: Int)]) {
        let th = palette.theme
        collapseChips = []
        blockCopyButton = nil
        blockSendButton = nil
        for s in spans {
            let b = s.block
            let top = rowY(s.first) - 2
            let height = CGFloat(s.last - s.first + 1) * fonts.cellH + 4
            let startsHere = spanStartsHere(s)

            if startsHere && s.first > 0 {
                ctx.setFillColor(th.border.cgColor)
                ctx.fill(ctx.pixelAligned(CGRect(x: 0, y: top - 0.5, width: bounds.width, height: 1)))
            }
            if isSelected(b) {
                ctx.setStrokeColor(th.accent.withAlphaComponent(0.85).cgColor)
                strokeSelectionOutline(top: top, height: height, ctx)
            } else if b.failed {
                ctx.setFillColor(th.red.cgColor)
                ctx.addPath(CGPath(roundedRect: CGRect(x: 3, y: top + 3, width: 3, height: height - 6), cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
                ctx.fillPath()
            } else if showsRunningBar(b), height > 6 {
                ctx.setFillColor(th.accent.withAlphaComponent(0.8).cgColor)
                ctx.addPath(CGPath(roundedRect: CGRect(x: 3, y: top + 3, width: 2, height: height - 6), cornerWidth: 1, cornerHeight: 1, transform: nil))
                ctx.fillPath()
            }

            // Status badge on the block's first line.
            var badgeRect: CGRect?
            if startsHere, let badge = blockBadge(b) {
                badgeRect = drawBadge(badge.text, color: badge.color, rightX: bounds.width - padX, centerY: rowY(s.first) + fonts.cellH / 2, ctx)
            }

            // "Copy output" beside the badge while the pointer is over a command that's printed something.
            if startsHere, b === hoverBlock || b === copiedBlock, BlockActions.offersButtons(b, outputEnd: terminal.outputEnd(of: b)) {
                let right = (badgeRect?.minX ?? bounds.width - padX) - 6
                let rect = drawCopyPill(b === copiedBlock ? "Copied" : "Copy output", copied: b === copiedBlock, hover: hoverBlockCopy,
                                        rightX: right, top: { self.rowY(s.first) + (self.fonts.cellH - $0) / 2 }, ctx)
                blockCopyButton = (rect, b)
                let send = drawCopyPill("Send to chat", symbol: "arrowshape.turn.up.right", copied: false, hover: hoverBlockSend, rightX: rect.minX - 6,
                                        top: { self.rowY(s.first) + (self.fonts.cellH - $0) / 2 }, ctx)
                blockSendButton = (send, b)
            }

            // "⋯ N lines" chip for collapsed blocks, after the command text.
            if b.collapsed, let o = b.outputLine, let e = b.endLine, e >= o {
                let cmdLine = o - 1
                if let r = rowMap.firstIndex(of: cmdLine), let l = terminal.line(abs: cmdLine) {
                    let len = l.text().count
                    let x = padX + CGFloat(min(len + 2, terminal.cols - 12)) * fonts.cellW
                    let rect = drawChip("⋯ \(e - o + 1) lines hidden", x: x, centerY: rowY(r) + fonts.cellH / 2, ctx)
                    collapseChips.append((rect, { [weak self] in
                        b.collapsed = false
                        self?.needsDisplay = true
                    }))
                }
            }
        }
    }

    /// Whether a block's first row on screen is its real start (its separator and badge go there).
    func spanStartsHere(_ s: (block: Block, first: Int, last: Int)) -> Bool {
        rowMap[s.first] == s.block.promptLine && headerIntact(s.block)
    }

    /// A running command gets a bar down its left; an agent chat (Claude Code, also when started through an
    /// alias) goes without one.
    func showsRunningBar(_ b: Block) -> Bool {
        b.state == .running && !(b.isAgentSession || terminal.agentInputBoxTop(b) != nil || (b === terminal.currentBlock && agent != nil))
    }

    /// The status badge on a block's first line, if it shows one.
    /// What it says is Core's (BlockActions.badge), shared with Windows; its color is the theme's.
    func blockBadge(_ b: Block) -> (text: String, color: NSColor)? {
        guard let badge = BlockActions.badge(b, shown: isSelected(b) || b === hoverBlock) else { return nil }
        let th = palette.theme
        switch badge.kind {
        case .running: return (badge.text, th.accent)
        case .plain: return (badge.text, th.dimText)
        case .failed: return (badge.text, th.red)
        case .succeeded: return (badge.text, th.green)
        }
    }

    /// False when the block's command line has since been overwritten (e.g. a full-screen program
    /// redrew over it), so its start marker would land in unrelated output.
    private func headerIntact(_ b: Block) -> Bool {
        let cmd = b.command.split(separator: "\n").first.map { String($0.prefix(24)) } ?? ""
        guard !cmd.isEmpty else { return true }
        let first = b.commandLine ?? b.promptLine
        let last = (b.outputLine ?? first + 1) - 1
        return (first...max(first, last)).contains { terminal.line(abs: $0)?.text().contains(cmd) ?? false }
    }

    @discardableResult
    func drawBadge(_ text: String, color: NSColor, rightX: CGFloat, centerY: CGFloat, _ ctx: CGContext) -> CGRect {
        let font = NSFont.systemFont(ofSize: max(10, fonts.size - 2.5), weight: .medium)
        let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let size = attr.size()
        let rect = ctx.pixelAligned(CGRect(x: rightX - size.width - 14, y: centerY - size.height / 2 - 2, width: size.width + 14, height: size.height + 4))
        ctx.setFillColor(palette.theme.background.withAlphaComponent(0.85).cgColor)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: rect.height / 2, cornerHeight: rect.height / 2, transform: nil))
        ctx.fillPath()
        ctx.setFillColor(color.withAlphaComponent(0.14).cgColor)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: rect.height / 2, cornerHeight: rect.height / 2, transform: nil))
        ctx.fillPath()
        drawLabel(attr, at: CGPoint(x: rect.minX + 7, y: rect.minY + 2), ctx)
        return rect
    }

    func drawChip(_ text: String, x: CGFloat, centerY: CGFloat, _ ctx: CGContext) -> CGRect {
        let th = palette.theme
        let font = NSFont.systemFont(ofSize: max(10, fonts.size - 2.5), weight: .medium)
        let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: th.dimText])
        let size = attr.size()
        let rect = ctx.pixelAligned(CGRect(x: x, y: centerY - size.height / 2 - 2, width: size.width + 14, height: size.height + 4))
        ctx.setFillColor(th.surface.cgColor)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 5, cornerHeight: 5, transform: nil))
        ctx.fillPath()
        drawLabel(attr, at: CGPoint(x: rect.minX + 7, y: rect.minY + 2), ctx)
        return rect
    }

    /// Draws UI text (not terminal text) in the flipped context.
    func drawLabel(_ attr: NSAttributedString, at p: CGPoint, _ ctx: CGContext) {
        NSGraphicsContext.saveGraphicsState()
        attr.draw(at: p)
        NSGraphicsContext.restoreGraphicsState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    }

    /// The scrollbar shows while scrolled up, for a moment after scrolling, and under the pointer.
    var scrollbarShown: Bool {
        totalDisplayLines > terminal.rows
            && (scrollOffset > 0 || Date().timeIntervalSince(lastScrollTime) < 1.2 || scrollbarHover || scrollbarGrab != nil)
    }

    private func drawOverlays(_ ctx: CGContext) {
        let th = palette.theme
        // Scroll indicator
        let recentlyScrolled = Date().timeIntervalSince(lastScrollTime) < 1.2
        let active = scrollbarHover || scrollbarGrab != nil
        if scrollbarShown, let g = scrollbarGeometry() {
            if active {
                ctx.setFillColor(th.foreground.withAlphaComponent(0.07).cgColor)
                ctx.addPath(CGPath(roundedRect: g.track, cornerWidth: g.track.width / 2, cornerHeight: g.track.width / 2, transform: nil))
                ctx.fillPath()
            }
            ctx.setFillColor(th.foreground.withAlphaComponent(scrollbarGrab != nil ? 0.55 : active ? 0.4 : 0.25).cgColor)
            ctx.addPath(CGPath(roundedRect: g.thumb, cornerWidth: g.thumb.width / 2, cornerHeight: g.thumb.width / 2, transform: nil))
            ctx.fillPath()
            if recentlyScrolled && scrollOffset == 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in self?.needsDisplay = true }
            }
        }
        // Jump-to-bottom pill
        if scrollOffset > 0 {
            let size: CGFloat = 30
            let rect = CGRect(x: bounds.width - padX - size - 6, y: bounds.height - size - 14, width: size, height: size)
            jumpPillRect = rect
            ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 8, color: NSColor.black.withAlphaComponent(0.35).cgColor)
            ctx.setFillColor((hoverJumpPill ? th.accent.blended(withFraction: 0.18, of: .white) ?? th.accent : th.accent).cgColor)
            ctx.fillEllipse(in: rect)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(2)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let cx = rect.midX, cy = rect.midY
            ctx.move(to: CGPoint(x: cx, y: cy - 7)); ctx.addLine(to: CGPoint(x: cx, y: cy + 6))
            ctx.move(to: CGPoint(x: cx - 5, y: cy + 1)); ctx.addLine(to: CGPoint(x: cx, y: cy + 6)); ctx.addLine(to: CGPoint(x: cx + 5, y: cy + 1))
            ctx.strokePath()
        } else {
            jumpPillRect = .zero
        }
        if dimmed {
            ctx.setFillColor(th.background.withAlphaComponent(0.38).cgColor)
            ctx.fill(bounds)
        }
        if bellFlash > 0 {
            ctx.setFillColor(th.foreground.withAlphaComponent(0.10 * bellFlash).cgColor)
            ctx.fill(bounds)
        }
    }

    // MARK: - Box drawing

    private static let boxTable: [UInt32: (u: UInt8, d: UInt8, l: UInt8, r: UInt8)] = {
        var t: [UInt32: (UInt8, UInt8, UInt8, UInt8)] = [:]
        // (up, down, left, right): 1 = light, 2 = heavy
        let specs: [(UInt32, UInt8, UInt8, UInt8, UInt8)] = [
            (0x2500, 0, 0, 1, 1), (0x2501, 0, 0, 2, 2), (0x2502, 1, 1, 0, 0), (0x2503, 2, 2, 0, 0),
            (0x2504, 0, 0, 1, 1), (0x2505, 0, 0, 2, 2), (0x2506, 1, 1, 0, 0), (0x2507, 2, 2, 0, 0),
            (0x2508, 0, 0, 1, 1), (0x2509, 0, 0, 2, 2), (0x250A, 1, 1, 0, 0), (0x250B, 2, 2, 0, 0),
            (0x250C, 0, 1, 0, 1), (0x250D, 0, 1, 0, 2), (0x250E, 0, 2, 0, 1), (0x250F, 0, 2, 0, 2),
            (0x2510, 0, 1, 1, 0), (0x2511, 0, 1, 2, 0), (0x2512, 0, 2, 1, 0), (0x2513, 0, 2, 2, 0),
            (0x2514, 1, 0, 0, 1), (0x2515, 1, 0, 0, 2), (0x2516, 2, 0, 0, 1), (0x2517, 2, 0, 0, 2),
            (0x2518, 1, 0, 1, 0), (0x2519, 1, 0, 2, 0), (0x251A, 2, 0, 1, 0), (0x251B, 2, 0, 2, 0),
            (0x251C, 1, 1, 0, 1), (0x251D, 1, 1, 0, 2), (0x251E, 2, 1, 0, 1), (0x251F, 1, 2, 0, 1),
            (0x2520, 2, 2, 0, 1), (0x2521, 2, 1, 0, 2), (0x2522, 1, 2, 0, 2), (0x2523, 2, 2, 0, 2),
            (0x2524, 1, 1, 1, 0), (0x2525, 1, 1, 2, 0), (0x2526, 2, 1, 1, 0), (0x2527, 1, 2, 1, 0),
            (0x2528, 2, 2, 1, 0), (0x2529, 2, 1, 2, 0), (0x252A, 1, 2, 2, 0), (0x252B, 2, 2, 2, 0),
            (0x252C, 0, 1, 1, 1), (0x252D, 0, 1, 2, 1), (0x252E, 0, 1, 1, 2), (0x252F, 0, 1, 2, 2),
            (0x2530, 0, 2, 1, 1), (0x2531, 0, 2, 2, 1), (0x2532, 0, 2, 1, 2), (0x2533, 0, 2, 2, 2),
            (0x2534, 1, 0, 1, 1), (0x2535, 1, 0, 2, 1), (0x2536, 1, 0, 1, 2), (0x2537, 1, 0, 2, 2),
            (0x2538, 2, 0, 1, 1), (0x2539, 2, 0, 2, 1), (0x253A, 2, 0, 1, 2), (0x253B, 2, 0, 2, 2),
            (0x253C, 1, 1, 1, 1), (0x253D, 1, 1, 2, 1), (0x253E, 1, 1, 1, 2), (0x253F, 1, 1, 2, 2),
            (0x2540, 2, 1, 1, 1), (0x2541, 1, 2, 1, 1), (0x2542, 2, 2, 1, 1), (0x2543, 2, 1, 2, 1),
            (0x2544, 2, 1, 1, 2), (0x2545, 1, 2, 2, 1), (0x2546, 1, 2, 1, 2), (0x2547, 2, 1, 2, 2),
            (0x2548, 1, 2, 2, 2), (0x2549, 2, 2, 2, 1), (0x254A, 2, 2, 1, 2), (0x254B, 2, 2, 2, 2),
            (0x254C, 0, 0, 1, 1), (0x254D, 0, 0, 2, 2), (0x254E, 1, 1, 0, 0), (0x254F, 2, 2, 0, 0),
            (0x2574, 0, 0, 1, 0), (0x2575, 1, 0, 0, 0), (0x2576, 0, 0, 0, 1), (0x2577, 0, 1, 0, 0),
            (0x2578, 0, 0, 2, 0), (0x2579, 2, 0, 0, 0), (0x257A, 0, 0, 0, 2), (0x257B, 0, 2, 0, 0),
            (0x257C, 0, 0, 1, 2), (0x257D, 1, 2, 0, 0), (0x257E, 0, 0, 2, 1), (0x257F, 2, 1, 0, 0),
        ]
        for s in specs { t[s.0] = (s.1, s.2, s.3, s.4) }
        return t
    }()

    /// Draws box-drawing, block-element and powerline glyphs procedurally so they join seamlessly.
    private func drawBoxChar(_ v: UInt32, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, color: CGColor, _ ctx: CGContext) -> Bool {
        let light = fonts.lineWidth
        let heavy = light * 2
        let cx = (x + w / 2).rounded(.down) + 0.5 * (light.truncatingRemainder(dividingBy: 2))
        let cy = (y + h / 2).rounded(.down)
        ctx.setFillColor(color)

        if let s = TerminalView.boxTable[v] {
            func t(_ k: UInt8) -> CGFloat { k == 2 ? heavy : light }
            let hw = max(t(s.u), t(s.d), t(s.l), t(s.r)) / 2
            if s.l > 0 { ctx.fill(CGRect(x: x, y: cy - t(s.l) / 2, width: cx - x + hw, height: t(s.l))) }
            if s.r > 0 { ctx.fill(CGRect(x: cx - hw, y: cy - t(s.r) / 2, width: x + w - cx + hw, height: t(s.r))) }
            if s.u > 0 { ctx.fill(CGRect(x: cx - t(s.u) / 2, y: y, width: t(s.u), height: cy - y + hw)) }
            if s.d > 0 { ctx.fill(CGRect(x: cx - t(s.d) / 2, y: cy - hw, width: t(s.d), height: y + h - cy + hw)) }
            return true
        }
        switch v {
        case 0x256D...0x2570: // rounded corners
            ctx.setStrokeColor(color)
            ctx.setLineWidth(light)
            let r = min(w, h) / 2
            let p = CGMutablePath()
            switch v {
            case 0x256D: p.move(to: CGPoint(x: cx, y: y + h)); p.addLine(to: CGPoint(x: cx, y: cy + r)); p.addQuadCurve(to: CGPoint(x: cx + r, y: cy), control: CGPoint(x: cx, y: cy)); p.addLine(to: CGPoint(x: x + w, y: cy))
            case 0x256E: p.move(to: CGPoint(x: cx, y: y + h)); p.addLine(to: CGPoint(x: cx, y: cy + r)); p.addQuadCurve(to: CGPoint(x: cx - r, y: cy), control: CGPoint(x: cx, y: cy)); p.addLine(to: CGPoint(x: x, y: cy))
            case 0x256F: p.move(to: CGPoint(x: cx, y: y)); p.addLine(to: CGPoint(x: cx, y: cy - r)); p.addQuadCurve(to: CGPoint(x: cx - r, y: cy), control: CGPoint(x: cx, y: cy)); p.addLine(to: CGPoint(x: x, y: cy))
            default: p.move(to: CGPoint(x: cx, y: y)); p.addLine(to: CGPoint(x: cx, y: cy - r)); p.addQuadCurve(to: CGPoint(x: cx + r, y: cy), control: CGPoint(x: cx, y: cy)); p.addLine(to: CGPoint(x: x + w, y: cy))
            }
            ctx.addPath(p)
            ctx.strokePath()
            return true
        case 0x2580: ctx.fill(CGRect(x: x, y: y, width: w, height: h / 2)); return true
        case 0x2581...0x2587:
            let f = CGFloat(v - 0x2580) / 8
            ctx.fill(CGRect(x: x, y: y + h * (1 - f), width: w, height: h * f)); return true
        case 0x2588: ctx.fill(CGRect(x: x, y: y, width: w, height: h)); return true
        case 0x2589...0x258F:
            let f = CGFloat(0x2590 - v) / 8
            ctx.fill(CGRect(x: x, y: y, width: w * f, height: h)); return true
        case 0x2590: ctx.fill(CGRect(x: x + w / 2, y: y, width: w / 2, height: h)); return true
        case 0x2591, 0x2592, 0x2593:
            let a: CGFloat = v == 0x2591 ? 0.25 : (v == 0x2592 ? 0.5 : 0.75)
            ctx.setFillColor(color.copy(alpha: a) ?? color)
            ctx.fill(CGRect(x: x, y: y, width: w, height: h)); return true
        case 0x2594: ctx.fill(CGRect(x: x, y: y, width: w, height: h / 8)); return true
        case 0x2595: ctx.fill(CGRect(x: x + w * 7 / 8, y: y, width: w / 8, height: h)); return true
        case 0x2596...0x259F:
            let masks: [UInt8] = [4, 8, 1, 13, 9, 7, 11, 2, 6, 14]
            let m = masks[Int(v - 0x2596)]
            if m & 1 != 0 { ctx.fill(CGRect(x: x, y: y, width: w / 2, height: h / 2)) }
            if m & 2 != 0 { ctx.fill(CGRect(x: x + w / 2, y: y, width: w / 2, height: h / 2)) }
            if m & 4 != 0 { ctx.fill(CGRect(x: x, y: y + h / 2, width: w / 2, height: h / 2)) }
            if m & 8 != 0 { ctx.fill(CGRect(x: x + w / 2, y: y + h / 2, width: w / 2, height: h / 2)) }
            return true
        case 0xE0B0, 0xE0B2:
            ctx.beginPath()
            if v == 0xE0B0 {
                ctx.move(to: CGPoint(x: x, y: y)); ctx.addLine(to: CGPoint(x: x + w, y: y + h / 2)); ctx.addLine(to: CGPoint(x: x, y: y + h))
            } else {
                ctx.move(to: CGPoint(x: x + w, y: y)); ctx.addLine(to: CGPoint(x: x, y: y + h / 2)); ctx.addLine(to: CGPoint(x: x + w, y: y + h))
            }
            ctx.closePath()
            ctx.fillPath()
            return true
        case 0xE0B1, 0xE0B3:
            ctx.setStrokeColor(color)
            ctx.setLineWidth(light)
            ctx.beginPath()
            if v == 0xE0B1 {
                ctx.move(to: CGPoint(x: x, y: y)); ctx.addLine(to: CGPoint(x: x + w, y: y + h / 2)); ctx.addLine(to: CGPoint(x: x, y: y + h))
            } else {
                ctx.move(to: CGPoint(x: x + w, y: y)); ctx.addLine(to: CGPoint(x: x, y: y + h / 2)); ctx.addLine(to: CGPoint(x: x + w, y: y + h))
            }
            ctx.strokePath()
            return true
        case 0xE0B4, 0xE0B6:
            ctx.beginPath()
            if v == 0xE0B4 {
                ctx.move(to: CGPoint(x: x, y: y))
                ctx.addArc(center: CGPoint(x: x, y: y + h / 2), radius: h / 2, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: false)
            } else {
                ctx.move(to: CGPoint(x: x + w, y: y))
                ctx.addArc(center: CGPoint(x: x + w, y: y + h / 2), radius: h / 2, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: true)
            }
            ctx.closePath()
            ctx.fillPath()
            return true
        default:
            return false
        }
    }
}
