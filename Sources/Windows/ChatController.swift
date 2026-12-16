import Foundation

// The chat view on Windows, as the Mac's (ChatView.swift there): Claude Code in a tab shown as a conversation instead
// of its terminal. Chat and Terminal are two views of one session: the chat is drawn from the session's transcript as
// it's written (Core's ChatLog), and what's typed in it goes to that same Claude Code in the terminal (pasted, then
// Return), so switching (the Chat | Terminal switch over the tab) loses nothing. A question Claude Code asks on its
// screen is a card with its options as buttons, which press that option in the terminal. Settings › Claude Code ›
// "Open Claude Code as a chat" makes it the view each new session starts in.
//
// This file has the session and what's sent; ChatConversation.swift lays out and draws the conversation and its cards,
// ChatBox.swift the box to type in, ChatHeader.swift the bar over the tab with the switch. Their drawing-free rules
// (wrapping, tables, the box's editing) are Core's ChatText and ChatInputText.

extension AppSettings {
    /// Settings › Claude Code › "Open Claude Code as a chat": the view each new Claude Code session starts in.
    var claudeChat: Bool { file.bool("claude-chat", false) }
}

/// One tab's chat: its state, the transcript it follows, and what it sends to Claude Code.
final class ChatController {
    private(set) weak var pane: TerminalPane?
    /// Claude Code runs in the tab: the header and its switch show over it (in either view, so switching doesn't resize
    /// the terminal and make Claude Code redraw).
    private(set) var running = false
    /// The conversation shows in place of the terminal.
    private(set) var shown = false
    /// Chosen with the switch for the session running now (else the setting decides).
    var chosen: Bool?
    /// The view a restored tab was in, for when its Claude Code starts again.
    var restored: Bool?
    /// What the session file keeps: the view Claude Code was shown in, while it runs; else what's still to restore.
    var saved: Bool? { running ? shown : restored }
    private var claudeSeen = Date.distantPast

    private var session: String?
    private var path: String?
    private var offset: UInt64 = 0
    private(set) var log = ChatLog()
    private var reading = false
    /// Where the transcript is read, and what it says of the workers worked out (ChatWorkerReader's one thread).
    private let readingQueue = DispatchQueue(label: "solanum.chat", qos: .userInitiated)
    private var checkedSessionAt = Date.distantPast
    private var followedAt = Date.distantPast
    /// For tests: a transcript to show, as if Claude Code ran here; and its state.
    var devPath: String?
    var devStatus: AgentStatus?

    init(pane: TerminalPane) { self.pane = pane }

    // MARK: Conversation state (drawn by ChatConversation.swift)

    var items: [ChatItem] = []
    var itemsVersion = -1
    /// Whose each part of a Lead's chat is, the workers' colors, and what waits for you (Core's ChatWorkers): worked out
    /// with the transcript, off the window's thread, when what it's from changes (`WorkersFrom`).
    private(set) var workers = ChatWorkerReader.Result()
    private var workerReader = ChatWorkerReader()
    private var workersFrom: WorkersFrom?
    private var workersWanted: WorkersFrom?
    /// Goes up when the names, colors or who's left the project change, and the names that did: items laid out before that don't say any of
    /// them stay as they are.
    private(set) var workersLook = 0
    private(set) var workersChanged: [String] = []
    /// The worker the question on screen is about, as last looked for (questionWorker).
    var askedAbout: (question: ChatAsk.Question, look: Int, worker: String?)?
    /// The lines beside what's about each worker, as last drawn in view.
    var threadLines: [(worker: String, rect: UIRect)] = []
    /// Questions closed by hand in the "Needs you" bar.
    var dismissed = Set<String>()
    var openGroups = Set<String>()
    var openCalls = Set<String>()
    var fullResults = Set<String>()
    var fullSummaries = Set<String>()
    /// A long session's latest items; earlier ones on asking.
    var shownCount = 150
    /// What became of a plan started or kept from its card, by its id; of a worker merged or thrown away, by its name.
    var planState: [String: String] = [:]
    var workerState: [String: String] = [:]
    /// A Discard (by the worker's name) or an Undo ("undo." and its card's id) pressed once, waiting for the second press.
    var arming: String?
    /// What became of the workers a Started card's Undo stopped, by its id.
    var startedState: [String: String] = [:]
    /// Sent from here and not yet in the transcript: greyed where they'll be.
    var pending: [ChatOnItsWay] = []
    /// Messages in Claude Code's queue while it works, from its transcript.
    var queued: [String] = []
    /// Taken back to edit (see pullQueued): what's in the queue isn't shown until Claude Code says it has changed.
    var pulled = false
    /// A command just sent ("/mcp"), while what it opens is looked for: said over the box.
    var opening: String?
    /// The rows of a command's page on Claude Code's screen (/config, a server of /mcp's), in its prompt's place, where
    /// there's no menu to read off it: shown over the box as it is, every key going to it.
    var page: Range<Int>?
    private var pageText: [String] = []
    /// Since when its prompt's been gone from its screen, and that it's been seen there.
    private var promptGone: Date?
    private var promptSeen = false
    /// Your messages taken back to edit (Esc before Claude answered), here and by Claude Code (in its transcript).
    var takenBack = Set<String>()
    var withdrawn = Set<String>()
    /// What Claude Code kept when it compacted the conversation, by its notice's id (ChatLog.summaries).
    var summaries: [String: String] = [:]
    /// What's been sent in place of one taken back, until it's in the transcript.
    var resending: String?
    /// Sent messages turning from their greyed copy into themselves: when each began.
    var turningSolid: [String: Date] = [:]
    var animatingMessages = false
    /// Where the flower turns by the busy line, as last drawn (ChatSpinner.swift); nil when it isn't in view.
    var spinnerRect: UIRect?
    /// The pictures sent with your messages (by item id), as files; each file's size in pixels; and the one shown larger
    /// (its thumbnail's id and its file). See ChatSentPictures.swift.
    var sentPictures: [String: [String]] = [:]
    var pictureSizes: [String: (w: Float, h: Float)] = [:]
    var preview: (id: String, path: String)?
    /// Rows of pictures that don't all fit, scrolled sideways (ChatConversation.swift): how far each is (by its message's
    /// id), when it last moved (a bar shows where it is for a moment after), how much of it is out of sight, and where
    /// each was drawn.
    var stripOffsets: [String: Float] = [:]
    var stripScrolledAt: [String: Date] = [:]
    var stripOverflow: [String: Float] = [:]
    var strips: [(key: String, rect: UIRect)] = []
    /// The box's row of pictures: how far it's scrolled, how tall its pictures are, and where it was drawn.
    var boxStripOffset: Float = 0
    var boxPictureHeight: Float = 0
    var boxStrip: (rect: UIRect, overflow: Float)?
    var boxStripCount = 0
    /// The width the conversation was last laid out at, the width it was last given, and when that changed (see
    /// layoutWidth).
    var laidWidth: Float = 0
    var widthSeen: Float = 0
    var widthChangedAt = Date.distantPast
    /// A size for Claude Code's terminal held back while the window's being resized under the chat (see holdsResize).
    var heldSize: (cols: Int, rows: Int)?
    var sizeAskedAt = Date.distantPast
    var releasingSize = false
    /// A question Claude Code asks on its screen (read by Core's ChatAsk: a permission, AskUserQuestion's choice, another
    /// menu), its busy line, and a menu it shows (/model, /mcp).
    var question: ChatAsk.Question? { didSet { if let a = answering, a.question != question { answering = nil } } }
    /// The question on screen just answered from the chat, and the answer: shown on its card until it goes.
    var answering: (question: ChatAsk.Question, answer: String, settled: Int)?
    /// Questions answered from the chat, each settled into a line after what came before it (by item id).
    var settled: [ChatSettled] = []
    /// The "/" command just sent from the chat, while what it opened is up: a menu then is its (a question of Claude's
    /// still comes as a card).
    var menuCommand: String?
    var busy: String?
    var screenMenu: ChatLog.ScreenMenu?
    /// The session's model (from its transcript) and one just picked, until Claude answers with it; its permission mode
    /// and usage, from its status line.
    var model: String?
    var pickedModel: String?
    var mode = "default"
    var usage: ChatLog.Usage?
    /// The usage bars as last drawn (for the window test).
    var usageBars: [UIRect] = []
    /// How many background shells Claude Code's footer says it has ("· 2 shells ·"), from under its box; and where the
    /// bar's chip for them was drawn.
    var footerShells = 0
    var shellsRect: UIRect?
    private var modeTarget: String?

    /// Scrolled up from the end by this much (pixels), and where it's gliding to.
    var fromBottom: Float = 0
    var scrollTarget: Float = 0
    var lastContent: Float = 0
    var lastView: Float = 0
    var gliding = false
    /// Under the pointer, and what can be clicked where, as last drawn.
    var hover: String?
    var hits: [(id: String, rect: UIRect)] = []
    /// Items as laid out, by id: kept until what they show or the width changes.
    var layouts: [String: ChatLaidOut] = [:]
    /// Claude's messages as read (their blocks, and whose each is), by item id: kept while their text, worker and names are
    /// the same.
    var readBlocks: [String: (text: String, look: Int, turn: String?, read: ChatBlocks)] = [:]
    /// The theme's colors they were laid out in.
    var laidColors: ThemeColors?
    /// Where things were drawn last, for the mouse.
    var area = UIRect(x: 0, y: 0, width: 0, height: 0)
    var boxRect = UIRect(x: 0, y: 0, width: 0, height: 0)
    var listRect: UIRect?
    var scale: Float = 1
    /// The last frame's painter, to measure the box's text between frames (keys, clicks).
    var paintForInput: ChatPaint?
    /// The conversation as last placed (each item's ops and where it sits), where its top was, and its frame: for
    /// selecting text and the turns (ChatSelection.swift).
    var placedPieces: [ChatPlaced] = []
    var contentOrigin: (x: Float, y: Float) = (0, 0)
    var conversationRect = UIRect(x: 0, y: 0, width: 0, height: 0)
    /// Text selected in the conversation, from where the drag began to where it is.
    var selAnchor: ChatSpot?
    var selHead: ChatSpot?
    var selectingConversation = false
    /// The turns as last drawn, the one picked (outlined, "Prompt 2 of 3"), those folded, and one to scroll to.
    var turnFrames: [(id: String, y: Float, h: Float)] = []
    var selectedTurn: String?
    var collapsedTurns = Set<String>()
    var pendingReveal: String?
    /// The header's switch, as last drawn.
    var headerRect: UIRect?
    var headerHits: [(id: String, rect: UIRect)] = []

    /// The Lead's message under the pointer (its item's id), and the Reply button it shows, as last drawn (ChatReplies.swift).
    var hoveredReply: String?
    var replyButtonRect: UIRect?

    /// "Needs you", over the box (ChatNeedsYouBar.swift): what it shows, what that was worked out from, what each stopped
    /// worker asked when last read, and the message a row went to: to scroll to, and lit a moment.
    var needs = ChatNeeds()
    var needsFrom: ChatNeeds.From?
    var stoppedRead: [String: (text: String, at: Date)] = [:]
    var pendingShow: (item: String, text: String)?
    var flashedItem: (item: String, at: Date)?

    // MARK: The box (ChatBox.swift)

    var input = ChatInputText()
    /// The quotes in it, as last looked for (see quotesInBox).
    var boxQuotes = ChatBoxQuotes()
    /// Pictures going with the next message, each with its number ("[Image #N]" in the text; ChatPictureBox.swift).
    var pictures: [(path: String, n: Int)] = []
    var suggestions: [ChatComplete.Suggestion] = []
    var suggestionRange: (Int, Int)?
    var suggestionSelected = 0
    var suggestionTop = 0
    var dismissedAt: Int?
    var boxScroll = 0
    var historyIndex: Int?
    var draft = ""
    var selectingInBox = false
    var pendingSurrogate: UInt16?
    var commandsCache: (dir: String, at: Date, list: [ChatComplete.Suggestion])?
    var filesCache: (dir: String, at: Date, list: [String])?
    var loadingFiles = false

    func invalidate() { if let pane { pane.host?.paneChanged(pane) } }

    /// Runs `work` on the window's thread after `delay` seconds.
    func later(_ delay: Double, _ work: @escaping () -> Void) {
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let host = self?.pane?.host else { return }
            host.runOnWindowThreadPublic(work)
        }
    }

    var status: AgentStatus? { devStatus ?? pane?.agent?.status }

    // MARK: Projects adapter (win-projects)

    // The engine's own ways in (ProjectsWindows), which work whether or not the tab is showing. The plan card reads the
    // plan from the transcript, as the Mac's does; Projects.showsPlanCard asks `shown` so propose_plan's reply says so.

    /// Keys typed into Claude Code's terminal, as they are ("\r", "\u{1b}", "/model opus").
    func keys(_ text: String) {
        if devRows != nil { devKeys.append(text) } else { pane?.sendKeys(text) }
    }
    /// For tests: Claude Code's screen and its cursor's row, stood in for, and what's been typed into it.
    var devRows: [String]?
    var devCursor = 0
    var devKeys: [String] = []
    private var cursorRow: Int { devRows != nil ? devCursor : pane?.terminal.cursorY ?? 0 }

    /// Text pasted into Claude Code's box (bracketed, so it isn't run as it arrives).
    func paste(_ text: String) {
        if devRows != nil { devKeys.append(text) } else { pane?.sendPaste(text) }
    }

    // MARK: The switch

    /// Ten times a second, from the tab's tick: the header while Claude Code runs here, and the chat when it's wanted.
    func update() {
        guard let pane else { return }
        let seen = pane.agent?.kind == .claude || devPath != nil
        // A moment when something else has the foreground doesn't take the header away (it'd move everything under it
        // up and back): gone once it's been missing a few seconds.
        if seen { claudeSeen = Date() }
        let now = seen || (running && Date().timeIntervalSince(claudeSeen) < 3)
        if now != running {
            running = now
            pane.host?.chatHeaderChanged()
            if now, chosen == nil, let r = restored { chosen = r }
            restored = nil
        }
        guard running else {
            if shown { show(false) }
            chosen = nil
            session = nil
            return
        }
        let want = chosen ?? AppSettings.shared.claudeChat
        if want != shown { show(want) }
        if shown {
            if Date().timeIntervalSince(followedAt) >= 0.5 { follow() }
            refreshScreen()
            readWorkers()
            refreshNeeds()
            if status != .waiting { readMode() }
        }
    }

    func show(_ on: Bool) {
        shown = on
        thumbTarget = on ? 0 : 1
        slideThumb()
        if on { follow() }
        invalidate()
    }

    /// The switch picked: Chat or Terminal. What's being written goes with it, to go on with it there.
    func pick(chat: Bool) {
        let was = shown
        chosen = chat
        if chat != was, !chat { carryDraft(toChat: false) }
        show(chat)
        if chat != was, chat { carryDraft(toChat: true) }
    }

    /// Where the switch's thumb is: 0 over Chat, 1 over Terminal, gliding to its target.
    var thumb: Float = 1
    private var thumbTarget: Float = 1
    private var thumbFrom: Float = 1
    private var thumbStarted = Date.distantPast

    private func slideThumb() {
        guard thumb != thumbTarget else { return }
        thumbFrom = thumb
        thumbStarted = Date()
        stepThumb()
    }

    private func stepThumb() {
        let p = Float(min(1, Date().timeIntervalSince(thumbStarted) / 0.24))
        let eased = 1 - pow(1 - p, 3)
        thumb = thumbFrom + (thumbTarget - thumbFrom) * eased
        invalidate()
        if p < 1 { later(1.0 / 60) { [weak self] in self?.stepThumb() } }
    }

    func showTerminal() { pick(chat: false) }

    /// Whether a new size for Claude Code's terminal waits (see TerminalPane.resize). While the chat shows in its place,
    /// its screen isn't seen, and each size it's given makes it draw all of it again: so of a run of sizes (a window
    /// being dragged to a new size), the first goes through at once and the rest are held, the last given once they've
    /// stopped a moment. As the Mac holds the terminal's size while a sidebar slides.
    func holdsResize(cols: Int, rows: Int) -> Bool {
        guard !releasingSize, shown, let pane else { return false }
        guard cols != pane.terminal.cols || rows != pane.terminal.rows else {
            // Back to the size it has: nothing to give it.
            heldSize = nil
            return false
        }
        let now = Date(), settle = 0.3
        let running = now.timeIntervalSince(sizeAskedAt) < settle
        sizeAskedAt = now
        guard running else { return false }
        heldSize = (cols, rows)
        later(settle) { [weak self] in
            guard let self, let size = self.heldSize, Date().timeIntervalSince(self.sizeAskedAt) >= settle - 0.01 else { return }
            self.heldSize = nil
            self.releasingSize = true
            self.pane?.resize(cols: size.cols, rows: size.rows)
            self.releasingSize = false
        }
        return true
    }

    // MARK: Following the transcript

    /// Where a Claude Code session's transcript is: %USERPROFILE%\.claude\projects\<folder>\<session>.jsonl.
    static func transcript(_ id: String) -> String? {
        guard !id.isEmpty, id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        let home = ProcessInfo.processInfo.environment["USERPROFILE"] ?? NSHomeDirectory()
        let projects = home + "\\.claude\\projects"
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: projects)) ?? []).lazy.map { projects + "\\" + $0 + "\\" + id + ".jsonl" }.first { fm.fileExists(atPath: $0) }
    }

    /// Reads what's been added to the session's transcript (off the window's thread), starting over when the session
    /// is another one (a /clear, say).
    func follow() {
        guard let pane, !reading else { return }
        followedAt = Date()
        let worker = ProjectBook.worker(pane) != nil
        if let dev = devPath, path != dev {
            session = "dev"
            path = dev
            offset = 0
            log = ChatLog(isWorker: worker)
            forgetWorkers()
        }
        if devPath == nil, Date().timeIntervalSince(checkedSessionAt) > 2 || session == nil {
            checkedSessionAt = Date()
            if let id = ClaudeImages.session(under: pane.shellProcessID), id != session {
                session = id
                path = nil
                offset = 0
                log = ChatLog(isWorker: worker)
                sentPictures = [:]
                queued = []
                pulled = false
                opening = nil
                takenBack = []
                withdrawn = []
                resending = nil
                preview = nil
                settled = []
                answering = nil
                stripOffsets = [:]
                dismissed = []
                forgetWorkers()
                setItems([], version: -1)
            }
        }
        guard let id = session else { return }
        reading = true
        let start = offset, known = path, log = self.log, saved = sentPictures, reader = workerReader
        var from = workersNow(version: 0)
        let had = workersFrom
        readingQueue.async { [weak self] in
            let p = known ?? Self.transcript(id)
            var next = start
            if let p, let h = FileHandle(forReadingAtPath: p) {
                defer { try? h.close() }
                let size = (try? h.seekToEnd()) ?? 0
                if size < start { next = 0 }
                if size > next {
                    try? h.seek(toOffset: next)
                    let data = h.readDataToEndOfFile()
                    log.feed(data)
                    next += UInt64(data.count)
                }
            }
            let items = log.items, version = log.version, m = log.model, queued = log.queued, withdrawn = log.withdrawn, summaries = log.summaries
            let sent = ChatSentPictures.save(log.images, known: saved)
            from?.version = version
            let found = from.flatMap { $0 == had ? nil : reader.read(items, given: $0.given, live: $0.live, busy: $0.busy, dismissed: $0.dismissed) }
            guard let host = self?.pane?.host else { self?.reading = false; return }
            host.runOnWindowThreadPublic {
                guard let self else { return }
                self.reading = false
                guard log === self.log else { return }
                self.path = p
                self.offset = next
                if let m, m != self.model {
                    self.model = m
                    self.pickedModel = nil
                }
                self.sentPictures = sent
                if queued != self.queued { self.pulled = false }
                self.withdrawn = withdrawn
                self.summaries = summaries
                self.queued = queued
                if let found, let from { self.setWorkers(found, from: from) }
                self.setItems(items, version: version)
            }
        }
    }

    // MARK: Whose each part is

    /// What the workers' part is worked out from: again only when one of these changed.
    private struct WorkersFrom: Equatable {
        var version: Int
        var given: [String: Int]
        /// Those in the project now; nil when it's not known (a test's transcript without a project).
        var live: Set<String>?
        var busy: Bool
        var dismissed: Set<String>
    }

    /// That, as it is now; nil in a worker's own chat, which has none.
    private func workersNow(version: Int) -> WorkersFrom? {
        guard let pane, ProjectBook.worker(pane) == nil else { return nil }
        // A Lead stopped on a question of its own isn't done either.
        let project = ProjectBook.led(by: pane)
        return WorkersFrom(version: version, given: project?.colors ?? [:], live: devPath == nil || project != nil ? liveWorkers : nil,
                           busy: status == .working || status == .waiting, dismissed: dismissed)
    }

    /// Looked at with each tick: worked out again when the project's workers, the Lead's state or what's closed by hand
    /// changed since (new messages bring theirs with them, see `follow`).
    func readWorkers() {
        guard !reading, itemsVersion > 0, let from = workersNow(version: itemsVersion), from != workersFrom, from != workersWanted else { return }
        workersWanted = from
        let items = self.items, reader = workerReader
        readingQueue.async { [weak self] in
            let found = reader.read(items, given: from.given, live: from.live, busy: from.busy, dismissed: from.dismissed)
            guard let host = self?.pane?.host else { return }
            host.runOnWindowThreadPublic {
                guard let self, reader === self.workerReader, self.workersWanted == from else { return }
                // Another message came meanwhile: it brought its own.
                guard from.version == self.itemsVersion else { self.workersWanted = nil; return }
                self.setWorkers(found, from: from)
                self.refreshNeeds()
                self.invalidate()
            }
        }
    }

    private func setWorkers(_ found: ChatWorkerReader.Result, from: WorkersFrom) {
        workersFrom = from
        workersWanted = nil
        if found.names != workers.names || found.colors != workers.colors || found.gone != workers.gone {
            let all = Set(found.colors.keys).union(workers.colors.keys), was = workers
            workersChanged = all.filter { found.colors[$0] != was.colors[$0] || found.gone[$0] != was.gone[$0] }
            workersLook += 1
        }
        workers = found
    }

    /// The workers as a piece of the chat is drawn with them; `turn`, whose it is while it names nobody.
    func workerLook(turn: String? = nil) -> ChatWorkerLook {
        ChatWorkerLook(names: workers.names, colors: workers.colors, gone: workers.gone, turn: turn)
    }

    private func forgetWorkers() {
        workerReader = ChatWorkerReader()
        workersFrom = nil
        workersWanted = nil
        if !workers.names.isEmpty { workersLook += 1 }
        workersChanged = []
        workers = ChatWorkerReader.Result()
        layouts = [:]
        readBlocks = [:]
    }

    /// For tests: the transcript read at once, on this thread.
    func readNow() {
        guard let p = devPath, let data = FileManager.default.contents(atPath: p) else { return }
        log = ChatLog(isWorker: false)
        log.feed(data)
        path = p
        session = "dev"
        offset = UInt64(data.count)
        model = log.model
        // A new log counts its versions from the start again: what it has replaces what's shown, whatever its number.
        itemsVersion = Int.min
        sentPictures = ChatSentPictures.save(log.images, known: [:])
        queued = log.queued
        withdrawn = log.withdrawn
        summaries = log.summaries
        forgetWorkers()
        let list = log.items, reader = workerReader
        if let from = workersNow(version: log.version) {
            setWorkers(readingQueue.sync { reader.read(list, given: from.given, live: from.live, busy: from.busy, dismissed: from.dismissed) }, from: from)
        }
        setItems(list, version: log.version)
    }

    func setItems(_ list: [ChatItem], version: Int) {
        guard version != itemsVersion else { return }
        itemsVersion = version
        let before = Set(items.map(\.id)), editing = editingID
        items = list
        noteArrivals(list.filter { !before.contains($0.id) }, editing: editing != nil)
        refreshNeeds()
        invalidate()
    }

    // MARK: Claude Code's screen

    var screenRows: [String] {
        if let devRows { return devRows }
        guard let t = pane?.terminal else { return [] }
        return (0..<t.rows).map { t.screen[$0].text() }
    }

    /// Its question (a permission, a choice), its busy line, its menu and its mode, as its screen shows them now.
    func refreshScreen() {
        guard pane != nil, devPath == nil || devStatus != nil else { return }
        let rows = screenRows, cursor = cursorRow
        var q: ChatAsk.Question?
        var menu: ChatLog.ScreenMenu?
        // A "/" command sent from here owns what follows it, until Claude Code's prompt is back.
        if menuCommand != nil, opening == nil, ChatLog.hasPrompt(rows) { menuCommand = nil }
        if status == .working {
            // A menu a command opened (/mcp, /agents) while Claude works.
            menu = ChatLog.screenMenu(rows)
        } else {
            switch ChatAsk.read(rows, waiting: status == .waiting, fromCommand: menuCommand != nil) {
            case .question(let found)?: q = found
            case .menu(let m)?: menu = m
            case nil:
                if status == .waiting {
                    // No menu to read: what's on screen above the cursor, so it's clear what it's waiting for.
                    let lo = max(0, min(cursor - 8, rows.count)), hi = max(lo, min(rows.count, cursor + 3))
                    let near = rows[lo..<hi].map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty && !$0.allSatisfy { "─│╭╮╰╯ ".contains($0) } }
                    q = ChatAsk.Question(kind: .other, title: "", options: [], text: Array(near.suffix(6)))
                }
            }
        }
        // Anything else in its prompt's place, once it's been there a moment (it's drawn again between the two).
        var shownPage: Range<Int>?
        if ChatLog.hasPrompt(rows) {
            promptGone = nil
            promptSeen = true
        } else {
            let since = promptGone ?? Date()
            promptGone = since
            if q == nil, menu == nil, promptSeen, page != nil || Date().timeIntervalSince(since) > (opening != nil ? 0.15 : 0.6) { shownPage = ChatLog.pageRows(rows) }
        }
        let shownText = shownPage.map { Array(rows[$0]) } ?? []
        if shownPage != page || shownText != pageText {
            page = shownPage
            pageText = shownText
            if page != nil { opening = nil }
            invalidate()
        }
        var b: String?
        if status == .working {
            let near = (min(max(0, cursor - 10), rows.count)..<min(rows.count, max(cursor, 0) + 2)).map { rows[$0].trimmingCharacters(in: .whitespaces) }
            b = near.last { $0.contains("esc to interrupt") || ($0.contains("…") && $0.contains("(")) }.map(ChatCards.busy) ?? "Working…"
        }
        if q != question || b != busy || menu != screenMenu {
            question = q
            busy = b
            screenMenu = menu
            if menu != nil { opening = nil }
            invalidate()
        }
    }

    /// Just after a command: Claude Code's screen looked at often, for a few seconds, so a menu it opens shows at once.
    private func watchForMenu(_ command: String) {
        opening = command
        menuCommand = command
        let known = Set(items.map(\.id))
        func look(_ tries: Int) {
            later(0.1) { [weak self] in
                guard let self, self.opening == command else { return }
                self.refreshScreen()
                // It printed something instead, or Claude set to work on it (a command that's a prompt), or it's been long enough.
                let printed = self.items.contains { item in
                    if case .output = item.kind { return !known.contains(item.id) }
                    return false
                }
                if tries >= 40 || printed || (tries > 5 && self.busy != nil) { self.opening = nil }
                self.invalidate()
                if self.opening != nil { look(tries + 1) }
            }
        }
        look(0)
    }

    /// A key for the menu on Claude Code's screen; what it does shows a moment later.
    func menuKey(_ k: String) {
        keys(k)
        for d in [0.08, 0.2, 0.45] { later(d) { [weak self] in self?.refreshScreen() } }
    }

    /// Its status line and footer, under its input box by the cursor (at the screen's foot only once output has filled it):
    /// its usage, its permission mode, and how many shells it has in the background.
    func readMode() {
        guard pane != nil, devPath == nil || devRows != nil else { return }
        let all = screenRows, cursor = cursorRow
        func rows(_ from: Int, _ to: Int) -> [String] { from < to ? Array(all[from..<to]) : [] }
        let near = rows(max(0, min(all.count, cursor - 3)), min(all.count, cursor + 8))
        let under = rows(max(0, min(all.count, cursor + 1)), min(all.count, cursor + 8))
        // A status line with no limits on it still says the context ("ez581-wt | ▓▓▓ 86% | $100.15").
        let u = ChatLog.usage(near) ?? ChatLog.statusContext(under).map { ChatLog.Usage(context: $0) }
        let m = ChatLog.permissionMode(near)
        // Counted while it isn't working (as the Mac's AgentsRunning does): at work, its footer shows other things.
        let f = status == .working ? footerShells : ChatLog.backgroundShells(rows(max(0, min(all.count, cursor)), min(all.count, cursor + 8)))
        if u != usage || m != mode || f != footerShells {
            usage = u
            mode = m
            footerShells = f
            invalidate()
        }
    }

    /// What Claude Code left running in the background, as the bar's chip lists it: the commands AgentsRunning found
    /// under it, and one line for each shell its footer counts that the scan didn't find (out of its reach, or started
    /// some other way), as the Mac counts them.
    var shellLines: [String] {
        let found = pane.map { AgentsRunning.shared.tasks(of: $0) } ?? []
        let missing = max(0, footerShells - found.count)
        let lines = TaskLines.group(found.map { ($0.shown, $0.started) }).map { $0.shown() }
        return lines + Array(repeating: "▸ a background shell", count: missing)
    }

    /// How many shells it has in the background (the chip's number).
    var shellCount: Int {
        let found = pane.map { AgentsRunning.shared.tasks(of: $0).count } ?? 0
        return max(found, footerShells)
    }

    // MARK: Sending

    /// A message's Return on its way: Esc before it's pressed takes the message back (see interrupt).
    private var sendGeneration = 0
    private(set) var returnPending = false
    /// The last message sent from the chat, and when: Esc gives it back to edit.
    var lastSent: (text: String, pictures: [(path: String, n: Int)], at: Date)?

    func pressReturn(after delay: Double) {
        returnPending = true
        let g = sendGeneration
        later(delay) { [weak self] in
            guard let self, self.sendGeneration == g else { return }
            self.returnPending = false
            self.keys("\r")
        }
    }

    /// What's typed in the chat, sent to Claude Code: pasted, then Return. A slash command is typed instead, as Claude
    /// Code reads commands only from what's typed. While it asks a question, what's typed answers it when it can.
    @discardableResult
    func send(_ text: String, submit: Bool = true) -> Bool {
        guard pane != nil, devPath == nil || devStatus != nil else { return false }
        // A command's page is open: it'd take the text as its own. Closed first.
        if pageOpen, submit, status != .waiting {
            closeQuestion { [weak self] in self?.send(text, submit: submit) }
            return true
        }
        if status == .waiting, submit {
            if let q = ChatAsk.question(screenRows)?.question ?? question, !q.options.isEmpty,
               let picked = ProjectTools.pick(text, from: q.options.map { ($0.key, $0.label) }) {
                answer(q.options[picked.index].key)
                if let words = picked.typeIn {
                    later(0.6) { [weak self] in
                        self?.paste(words)
                        self?.later(0.3) { self?.keys("\r") }
                    }
                }
                return true
            }
            // A menu with nothing to type into (/model): it's closed, and this goes as a message.
            closeQuestion { [weak self] in self?.send(text, submit: submit) }
            return true
        }
        if text.hasPrefix("/"), !text.contains("\n") {
            keys(text)
            if submit { pressReturn(after: 0.25) }
            return true
        }
        paste(text)
        if submit { pressReturn(after: 0.2) }
        return true
    }

    /// The box's message sent: greyed where it'll be until Claude Code has it.
    func submit() {
        let text = input.trimmed
        guard !text.isEmpty || !pictures.isEmpty else { return }
        if let m = screenMenu, !m.items.isEmpty { return menuKey("\r") }
        // With pictures, a piece at a time: each picture's path pasted on its own where its "[Image #N]" is.
        let parts = ChatPictures.pieces(text, pictures: pictures)
        guard pictures.isEmpty ? send(text) : send(parts: parts) else { return }
        if !text.hasPrefix("/"), editingID != nil {
            // In place of the one taken back, greyed there until Claude Code has it.
            resending = text
        } else if !text.hasPrefix("/") {
            pending.append(ChatOnItsWay(text: text, at: Date(), pictures: pictures.map(\.path), numbers: pictures.map(\.n), queued: busy != nil))
            animateMessages()
        } else if !text.contains("\n") {
            watchForMenu(text)
        }
        lastSent = (text, pictures, Date())
        pictures = []
        historyIndex = nil
        input = ChatInputText()
        boxScroll = 0
        fromBottom = 0
        scrollTarget = 0
        updateSuggestions()
        invalidate()
    }

    /// An option of the question on screen, pressed in the terminal: its number, or for a menu without numbers, the
    /// arrow keys to it and Return.
    func answer(_ key: String) {
        answered(key)
        let parts = key.split(separator: ":")
        guard parts.count == 3, parts[0] == "nav", let from = Int(parts[1]), let to = Int(parts[2]) else { return keys(key) }
        keys(String(repeating: to > from ? "\u{1b}[B" : "\u{1b}[A", count: abs(to - from)))
        later(0.15) { [weak self] in self?.keys("\r") }
    }

    /// A command's page or menu is on Claude Code's screen, in its prompt's place.
    private var pageOpen: Bool { promptSeen && (screenMenu != nil || page != nil) && !ChatLog.hasPrompt(screenRows) }

    /// A message sent while Claude Code shows a menu it can't answer: Esc first, then the message once it's gone.
    func closeQuestion(then send: @escaping () -> Void, tries: Int = 0) {
        if tries == 0 { keys("\u{1b}") }
        later(0.15) { [weak self] in
            guard let self else { return }
            if self.status != .waiting, !self.pageOpen { return send() }
            if tries == 6 { self.keys("\u{1b}") }
            if tries < 12 { self.closeQuestion(then: send, tries: tries + 1) }
        }
    }

    /// Esc in the box: what waits in the queue comes back to edit, and Claude goes on; with nothing waiting (or something
    /// being written), Claude stops. Stopping with a message waiting makes Claude Code send it at once, so it can't be
    /// taken back that way.
    func escape() {
        if !returnPending, input.isEmpty, busy != nil, !onTheirWay.waiting.isEmpty { pullQueued() } else { interrupt() }
    }

    /// Esc: a message whose Return hasn't gone yet comes back to edit; else Claude stops, and a message it hadn't begun
    /// on comes back from its box to this one.
    func interrupt() {
        if returnPending, let d = lastSent {
            sendGeneration += 1
            returnPending = false
            let lines = d.text.split(separator: "\n", omittingEmptySubsequences: false).count
            keys(String(repeating: "\u{15}", count: lines * 2 + 2))
            giveBack(d)
            return
        }
        let justSent = lastSent.map { Date().timeIntervalSince($0.at) < 3 } ?? false
        guard status == .working || justSent else { return }
        // Stopped, Claude Code goes on to what's queued: that's sent, not to be given back.
        let waiting = !onTheirWay.waiting.isEmpty
        keys("\u{1b}")
        busy = nil
        takeBackPromptBox(after: 0.8, orLastSent: !waiting)
        invalidate()
    }

    private func giveBack(_ d: (text: String, pictures: [(path: String, n: Int)], at: Date)) {
        pending.removeAll { ChatLog.sameMessage($0.text, d.text) }
        markTakenBack(d.text)
        pictures = d.pictures
        input.set(d.text)
        lastSent = nil
        updateSuggestions()
        invalidate()
    }

    /// What's in Claude Code's box (a message put back there, a queue pulled back), moved to this one.
    private func takeBackPromptBox(after delay: Double, orLastSent: Bool) {
        later(delay) { [weak self] in
            guard let self, self.pane != nil, self.input.isEmpty else { return }
            guard let text = ChatLog.promptBox(self.screenRows, cursorRow: self.cursorRow), !text.hasPrefix("Try \""), !text.hasPrefix("Press up to edit") else {
                // Not there, so it comes back from here, unless Claude has it and is at work on it.
                if orLastSent, self.status != .working, let d = self.lastSent, Date().timeIntervalSince(d.at) < 8 { self.giveBack(d) }
                return
            }
            self.pending = []
            self.markTakenBack(text)
            if let d = self.lastSent, ChatLog.sameMessage(d.text, text) { self.pictures = d.pictures; self.input.set(d.text) } else { self.input.set(text) }
            self.updateSuggestions()
            // Cleared there (Ctrl+U clears a line before the cursor), so sending it doesn't add it twice.
            keys(String(repeating: "\u{15}", count: text.split(separator: "\n", omittingEmptySubsequences: false).count * 2))
            self.invalidate()
        }
    }

    /// ↑ or Esc in an empty box while messages wait in Claude Code's queue: they come back to edit, as ↑ in its own box does.
    func pullQueued() {
        let waiting = onTheirWay.waiting
        guard !pulled, !waiting.isEmpty else { return }
        pulled = true
        pending.removeAll { p in waiting.contains { $0.text == p.text } }
        keys("\u{1b}[A")
        takePulled(waiting, known: Set(items.map(\.id)))
        invalidate()
    }

    /// What was queued, once it's in Claude Code's box: moved to this one, as it was written here, with its pictures.
    private func takePulled(_ waiting: [ChatOnItsWay], known: Set<String>, tries: Int = 0) {
        later(tries == 0 ? 0.4 : 0.2) { [weak self] in
            guard let self, self.pane != nil else { return }
            let there = ChatLog.promptBox(self.screenRows, cursorRow: self.cursorRow)
                .flatMap { $0.hasPrefix("Try \"") || $0.hasPrefix("Press up to edit") ? nil : $0 }
            // Cleared there whatever becomes of it, so the next message isn't added to it.
            func clear() {
                guard let there else { return }
                self.keys(String(repeating: "\u{15}", count: there.split(separator: "\n", omittingEmptySubsequences: false).count * 2 + 2))
            }
            // Claude took it just before: it's been sent, and ↑ brought back only a copy from the history.
            let sent = self.items.contains { item in
                guard case .user(let t) = item.kind, !known.contains(item.id) else { return false }
                return waiting.contains { ChatLog.sameMessage($0.text, t) }
            }
            if sent {
                clear()
                self.pulled = false
                return self.invalidate()
            }
            guard there != nil else {
                if tries < 4 { return self.takePulled(waiting, known: known, tries: tries + 1) }
                // Still in the queue, then: shown there again.
                self.pulled = false
                self.pending.insert(contentsOf: waiting.filter { $0.at != .distantPast }, at: 0)
                return self.invalidate()
            }
            let written = self.input.text, text = waiting.map(\.text).joined(separator: "\n")
            // The pictures of one message: two would each have an [Image #1].
            let withPictures = waiting.filter { !$0.pictures.isEmpty }
            if withPictures.count == 1, self.pictures.isEmpty { self.pictures = Array(zip(withPictures[0].pictures, withPictures[0].numbers)).map { (path: $0, n: $1) } }
            self.input.set(written.isEmpty ? text : text + "\n" + written)
            self.lastSent = nil
            clear()
            self.updateSuggestions()
            self.invalidate()
        }
    }

    /// Switching with something written: it goes with it, to the terminal's box or from it.
    private func carryDraft(toChat: Bool) {
        guard let pane, devPath == nil, pane.agent?.kind == .claude, status != .waiting else { return }
        if toChat {
            guard input.isEmpty, let text = ChatLog.promptBox(screenRows, cursorRow: pane.terminal.cursorY),
                  !text.hasPrefix("Press up to edit queued"), !text.hasPrefix("Try \"") else { return }
            input.set(text)
            keys(String(repeating: "\u{15}", count: text.split(separator: "\n", omittingEmptySubsequences: false).count * 2))
        } else {
            guard !input.isEmpty else { return }
            send(input.text, submit: false)
            input = ChatInputText()
        }
    }

    // MARK: Model and mode

    var modelLabel: String { pickedModel ?? model.map(ChatLog.modelName) ?? "Model" }

    /// /model <alias>, typed into Claude Code.
    func setModel(_ alias: String, label: String) {
        guard send("/model " + alias) else { return }
        pickedModel = label
        invalidate()
    }

    /// Presses Shift+Tab (which cycles Claude Code's modes) until its status line shows `target`, a few times at most.
    func setMode(_ target: String) {
        guard mode != target else { return }
        modeTarget = target
        func step(_ left: Int) {
            guard modeTarget == target else { return }
            readMode()
            if mode == target || left == 0 { modeTarget = nil; return }
            keys("\u{1b}[Z")
            later(0.35) { step(left - 1) }
        }
        step(5)
    }

    // MARK: Who this is

    /// For the header: the Lead, a worker (and its branch), or Claude Code in its folder.
    var headerInfo: (lead: Bool, worker: Bool, name: String, branch: String?) {
        guard let pane else { return (false, false, "Claude Code", nil) }
        let branch = pane.git.map { $0.branch }.flatMap { $0.isEmpty ? nil : $0 }
        if let w = ProjectBook.worker(pane)?.worker { return (false, true, w.name, w.worktree?.branch ?? branch) }
        if ProjectBook.led(by: pane) != nil { return (true, false, "Lead", branch) }
        let cwd = pane.terminal.cwd ?? ""
        let folder = cwd.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? ""
        return (false, false, folder.isEmpty ? "Claude Code" : folder, branch)
    }

    var workerName: String? { pane.flatMap { ProjectBook.worker($0)?.worker.name } }

    // MARK: Cards

    /// The workers still in this Lead's project.
    var liveWorkers: Set<String> { Set(pane.flatMap { ProjectBook.led(by: $0)?.workers.map(\.name) } ?? []) }

    func workerPane(_ name: String) -> TerminalPane? {
        pane.flatMap { ProjectBook.led(by: $0)?.workers.first { $0.name == name }?.pane }
    }

    /// Solanum's word to the Lead, as the Mac's Projects.tell: typed into its Claude Code.
    private func tell(_ text: String) { send(text) }

    private func plan(_ id: String) -> ChatPlan? {
        items.lazy.compactMap { item -> ChatPlan? in if case .plan(let p) = item.kind, p.id == id { return p } else { return nil } }.first
    }

    func startPlan(_ plan: ChatPlan) {
        guard let pane else { return }
        let n = plan.workers.count
        planState[plan.id] = "Starting \(n) worker\(n == 1 ? "" : "s")…"
        invalidate()
        Projects.call("start_workers", plan.startArguments, for: pane) { [weak self] text, failed in
            guard let self else { return }
            self.planState[plan.id] = failed ? "Couldn't start: " + text : "Started"
            self.invalidate()
            if failed {
                self.tell("[Solanum] The user pressed Start on your plan's card, but the workers couldn't start: \(text)")
            } else {
                var msg = "[Solanum] The user started your plan from its card. \(text)"
                if !plan.keep.isEmpty { msg += "\nWhat you kept: \(plan.keep)" }
                self.tell(msg)
            }
        }
    }

    func keepPlan(_ plan: ChatPlan) {
        planState[plan.id] = "Kept here"
        invalidate()
        tell("[Solanum] The user pressed \"Keep it all here\" on your plan's card: do all of it yourself, without workers.")
    }

    func editPlan() {
        input.set("Change the plan: ")
        updateSuggestions()
        invalidate()
    }

    enum ReportAction { case diff, merge, discard }

    func act(_ action: ReportAction, on name: String) {
        guard let pane else { return }
        switch action {
        case .diff:
            // Its changes since it started, as a patch, opened over the chat.
            Projects.call("worker_diff", ["name": name], for: pane) { [weak self] text, failed in
                guard let self, let pane = self.pane else { return }
                let temp = ProcessInfo.processInfo.environment["TEMP"] ?? NSTemporaryDirectory()
                let file = temp + (temp.hasSuffix("\\") ? "" : "\\") + "solanum-\(name).diff"
                let body = failed || text.isEmpty ? "# \(name): \(text.isEmpty ? "nothing changed yet" : text)\n" : text
                guard (try? body.write(toFile: file, atomically: true, encoding: .utf8)) != nil else { return }
                pane.host?.showFile(file, in: pane)
            }
        case .merge:
            workerState[name] = "Merging…"
            invalidate()
            Projects.call("merge_worker", ["name": name], for: pane) { [weak self] text, failed in
                guard let self else { return }
                self.workerState[name] = failed ? "Not merged (the Lead's been told why)" : "Merged"
                self.invalidate()
                self.tell("[Solanum] The user pressed Merge on \(name)'s report. " + (failed ? "It couldn't be merged: " : "") + text)
            }
        case .discard:
            guard arming == name else {
                arming = name
                invalidate()
                later(5) { [weak self] in if self?.arming == name { self?.arming = nil; self?.invalidate() } }
                return
            }
            arming = nil
            workerState[name] = "Discarding…"
            invalidate()
            Projects.call("discard_worker", ["name": name], for: pane) { [weak self] text, failed in
                guard let self else { return }
                self.workerState[name] = failed ? "Not discarded" : "Discarded"
                self.invalidate()
                self.tell("[Solanum] The user pressed Discard on \(name)'s report. " + text)
            }
        }
    }

    /// Undo on a plan's Started card: pressed once it asks; again, the workers still in the project are stopped and their
    /// work thrown away (discard_worker, closing their tabs), and the Lead's told.
    func undoStart(_ itemID: String) {
        guard let pane, let item = items.first(where: { $0.id == itemID }), case .started(let names) = item.kind else { return }
        let live = names.filter(liveWorkers.contains)
        guard !live.isEmpty else { return }
        let key = "undo." + itemID
        guard arming == key else {
            arming = key
            invalidate()
            later(5) { [weak self] in if self?.arming == key { self?.arming = nil; self?.invalidate() } }
            return
        }
        arming = nil
        startedState[itemID] = "Stopping…"
        invalidate()
        var left = live.count, notes: [String] = [], failures = 0
        for name in live {
            Projects.call("discard_worker", ["name": name, "close": true], for: pane) { [weak self] text, failed in
                guard let self else { return }
                notes.append(text)
                if failed { failures += 1 }
                left -= 1
                guard left == 0 else { return }
                self.startedState[itemID] = failures == 0 ? "Stopped" : failures == live.count ? "Couldn't stop them" : "Not all stopped"
                self.invalidate()
                self.tell("[Solanum] The user pressed Undo on your plan's Started card: \(live.joined(separator: ", ")) " + (failures == 0 ? "stopped, their work thrown away." : "weren't all stopped.")
                          + "\n" + notes.joined(separator: "\n"))
            }
        }
    }

    func openThread(_ name: String) {
        guard let p = workerPane(name) else { return }
        p.host?.goTo(p)
    }

    // MARK: Clicks

    /// What a click on something with an id does.
    func perform(_ id: String) {
        func after(_ prefix: String) -> String? { id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : nil }
        if performNeed(id) { return invalidate() }
        if id == "earlier" { shownCount += 150 }
        else if id == "bottom" { scroll(by: -scrollTarget) }
        else if let g = after("group.") { if openGroups.contains(g) { openGroups.remove(g) } else { openGroups.insert(g) } }
        else if let c = after("call.") { if openCalls.contains(c) { openCalls.remove(c) } else { openCalls.insert(c) } }
        else if id.hasPrefix("compact.") { if openCalls.contains(id) { openCalls.remove(id) } else { openCalls.insert(id) } }
        else if id.hasPrefix("notice.") { if openCalls.contains(id) { openCalls.remove(id) } else { openCalls.insert(id) } }
        else if let c = after("all.") { fullResults.insert(c) }
        else if let t = after("fold.") { collapsedTurns.remove(t) }
        else if let i = after("unpic.").flatMap({ Int($0) }) { removePicture(i) }
        else if id.hasPrefix("pic.") { togglePreview(id) }
        else if id == "preview.open" { openPreview() }
        else if let k = after("more.") { fullSummaries.insert(k) }
        else if let p = after("plan.start.") { plan(p).map(startPlan) }
        else if let p = after("plan.keep.") { plan(p).map(keepPlan) }
        else if after("plan.edit.") != nil { editPlan() }
        else if let n = after("merge.") { act(.merge, on: n) }
        else if let n = after("diff.") { act(.diff, on: n) }
        else if let n = after("discard.") { act(.discard, on: n) }
        else if let n = after("thread.") { openThread(n) }
        else if let u = after("undo.") { undoStart(u) }
        else if let k = after("answer.") { answer(k) }
        else if id == "terminal" || id == "switch.terminal" { showTerminal() }
        else if id == "switch.chat" { pick(chat: true) }
        else if let i = after("pick.").flatMap({ Int($0) }) { acceptSuggestion(i) }
        else if let i = after("menu.").flatMap({ Int($0) }), let m = screenMenu, m.items.indices.contains(i) { pickMenuItem(m.items[i].text) }
        else if id == "send" { submit() }
        else if id == "stop" { interrupt() }
        else if id == "model" { modelMenu() }
        else if id == "mode" { modeMenu() }
        else if id == "attach" { attachMenu() }
        else if id == "reply.selection" { replyToSelection() }
        else if id == "reply.message", let m = hoveredReply, let item = items.first(where: { $0.id == m }), case .assistant(let t) = item.kind {
            reply(t, worker: placedPieces.first { $0.id == m }?.worker)
        }
        invalidate()
    }

    /// One of Claude Code's menu items, picked with a click: its ❯ moved to it a step at a time, then Return.
    func pickMenuItem(_ text: String, steps: Int = 0) {
        guard pane != nil, steps < 80, let m = ChatLog.screenMenu(screenRows), let at = m.items.firstIndex(where: \.selected),
              let to = m.items.firstIndex(where: { $0.text == text && !$0.header }) else { return }
        if at == to { return menuKey("\r") }
        keys(to > at ? "\u{1b}[B" : "\u{1b}[A")
        later(0.05) { [weak self] in self?.pickMenuItem(text, steps: steps + 1) }
    }

    private var menuAnchor: UIRect { hits.last { $0.id == "model" }?.rect ?? boxRect }

    private func modelMenu() {
        guard let pane else { return }
        let current = modelLabel.lowercased()
        var items = [("Opus", "opus"), ("Sonnet", "sonnet"), ("Haiku", "haiku")].map { label, alias in
            MenuItem(title: label, isChecked: current.hasPrefix(alias), run: { [weak self] in self?.setModel(alias, label: label) })
        }
        items.append(.separator)
        items.append(MenuItem(title: "Other… (/model)", run: { [weak self] in
            self?.input.set("/model ")
            self?.updateSuggestions()
            self?.invalidate()
        }))
        pane.showChatMenu(items, hits.last { $0.id == "model" }?.rect ?? boxRect, true)
    }

    private func modeMenu() {
        guard let pane else { return }
        // The ones Shift+Tab cycles through (auto mode where Claude Code offers it).
        let items = ["default", "acceptEdits", "plan", "auto"].map { m in
            MenuItem(title: ChatLog.modeName(m), isChecked: mode == m, run: { [weak self] in self?.setMode(m) })
        }
        pane.showChatMenu(items, hits.last { $0.id == "mode" }?.rect ?? boxRect, true)
    }

    /// Files go with a message as @mentions (Claude Code reads them); a picture on the clipboard is pasted into Claude
    /// Code's own box from the terminal, as Windows has no file path for it.
    private func attachMenu() {
        guard let pane else { return }
        let items = [MenuItem(title: "From Clipboard", isEnabled: ChatClipboard.hasPicture, run: { [weak self] in
                         guard let self, let path = ChatClipboard.savePicture() else { return }
                         self.addPicture(path)
                     }),
                     MenuItem(title: "Files…", run: { [weak self] in self?.attachFiles() })]
        pane.showChatMenu(items, hits.last { $0.id == "attach" }?.rect ?? boxRect, true)
    }

    private func attachFiles() {
        guard let pane, let picked = pane.pickFilesForChat(), !picked.isEmpty else { return }
        let base = (pane.terminal.cwd ?? "").replacingOccurrences(of: "/", with: "\\")
        // Pictures go as pictures; other files as @mentions.
        for path in picked where ChatPictures.isImage(path) { addPicture(path) }
        let files = picked.filter { !ChatPictures.isImage($0) }
        guard !files.isEmpty else { return }
        let mentions = files.map { path -> String in
            let p = path.replacingOccurrences(of: "/", with: "\\")
            let rel = !base.isEmpty && p.lowercased().hasPrefix(base.lowercased() + "\\") ? String(p.dropFirst(base.count + 1)) : p
            return "@" + (rel.contains(" ") ? "\"\(rel)\"" : rel)
        }
        let before = input.text.isEmpty || input.text.hasSuffix(" ") || input.text.hasSuffix("\n") ? "" : " "
        input.insert(before + mentions.joined(separator: " ") + " ")
        updateSuggestions()
        invalidate()
    }
}
