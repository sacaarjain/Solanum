import AppKit

// Chat: Claude Code in a pane, shown as a conversation instead of its terminal. Chat and Terminal are two views of one
// session: the chat is drawn from the session's transcript as it's written (ChatLog), and what you type in it goes to
// that same Claude Code in the terminal (pasted, then Return), so switching (the Chat | Terminal switch over the pane)
// loses nothing. A question Claude Code asks on its screen (a permission, a choice) is a card with its options as
// buttons, which press that option's number in the terminal. Settings › Claude Code › "Open Claude Code and
// Codex as a chat" makes it the view each new session starts in. Codex has the same, from its own records of its conversation (CodexLog,
// CodexSessions) and its own screen (CodexScreen).

/// One pane's chat: its view, and the transcript it follows.
final class ChatController {
    private(set) weak var pane: TerminalView?
    let view = ChatView()
    /// The agents with a chat, and the one this pane runs.
    static let agents: [AgentKind] = [.claude, .codex, .antigravity]
    private(set) var agent = AgentKind.claude
    var isCodex: Bool { agent == .codex }
    var isAgy: Bool { agent == .antigravity }
    /// What it's called in the chat: "Claude", "Codex", "Antigravity".
    var agentName: String { isCodex ? "Codex" : isAgy ? "Antigravity" : "Claude" }
    /// Antigravity's model, as its footer says it ("Gemini 4 Hydrogen").
    private var agyModel: String?
    /// Claude Code being stopped (ChatStop.swift): how many Escs so far, when the last was, and what was brought back.
    var stopping: ChatStopping?
    /// The side questions of the transcript's latest thread, answered in full.
    private(set) var sideAnswers: [(question: String, answer: String)] = []
    let toggle = ChatModeSwitch()
    /// The chat's header, over the terminal while that's the view: who this is, and the switch in it.
    let termHeader = ChatHeader()
    private(set) var shown = false
    /// Chosen with the switch for the session running now (else the setting decides).
    var chosen: Bool?
    private var session: String?
    private var path: String?
    /// Where the Codex here keeps its conversations.
    private var codexFiles: CodexFiles?
    private var offset: UInt64 = 0
    private var log = ChatLog()
    private var timer: Timer?
    private var reading = false
    private var checkedSessionAt = Date.distantPast
    private let queue = DispatchQueue(label: "solanum.chat")
    /// Whose each part of a Lead's chat is (ChatWorkers.swift), read on `queue` when something it goes by has changed.
    private var workersReader = ChatWorkerReader()
    private struct WorkersRead: Equatable {
        var version: Int
        var given: [String: Int]
        var live: Set<String>?
        var busy: Bool
        var dismissed: Set<String>
    }
    private var workersRead: WorkersRead?
    /// What "Needs you" has been told not to show again in this conversation (kept: ChatQuestions.Closed).
    private(set) var dismissed = Set<String>()
    static var closedQuestions = ChatQuestions.Closed.read(in: Config.shared.dir)

    func dismiss(_ asks: [ChatWorkers.Ask]) {
        dismissed.formUnion(asks.map(\.id))
        // (A worker stopped on one isn't of this conversation: its next question shows.)
        if let session {
            Self.closedQuestions.set(dismissed.filter { !$0.hasPrefix("worker:") }, for: session)
            Self.closedQuestions.write(in: Config.shared.dir)
        }
        pane.map(refreshNeeds)
    }

    func allowAgain(_ id: String) { dismissed.remove(id) }
    /// Dev aid (DevTools chat-transcript): a transcript to show, with no Claude Code running.
    var devPath: String?

    init(pane: TerminalView) {
        self.pane = pane
        view.isHidden = true
        view.controller = self
        toggle.isHidden = true
        toggle.onPick = { [weak self] chat in
            guard let self else { return }
            let was = self.shown
            self.chosen = chat
            // What's being written goes with a switch you make, to go on with it there (not when the chat opens by
            // itself, as Solanum starts, when Claude Code's screen isn't a box being written in).
            if chat != was, !chat { self.carryDraft(toChat: false) }
            self.show(chat)
            if chat != was, chat, !self.resumeCodexInput() { self.carryDraft(toChat: true) }
        }
        termHeader.chat = view
        termHeader.isHidden = true
        pane.addSubview(view)
        pane.addSubview(termHeader)
        pane.addSubview(toggle)
    }

    deinit { timer?.invalidate() }

    /// When Claude Code was last seen in front here.
    private var claudeSeen: Date?

    /// The header's room at the top of the pane, while Claude Code runs (in either view, so switching doesn't resize
    /// the terminal and make Claude Code redraw).
    var headerInset: CGFloat { toggle.isHidden ? 0 : ChatView.headerHeight }

    /// Every second (with the agent's state): the switch while Claude Code runs here, and the chat when it's wanted.
    func update(running seen: Bool, _ kind: AgentKind) {
        guard let pane else { return }
        if seen, kind != agent {
            // Another agent than the last one here: nothing of that one's conversation, its model or its mode.
            agent = kind
            session = nil
            path = nil
            (model, pickedModel, mode, usage) = (nil, nil, "default", nil)
            startOver(pane)
        }
        // A moment when something else has the foreground (Claude Code's own child, a look that missed) doesn't take
        // the header away: it'd move everything under it, and Claude Code's box with it, up and back. Gone once
        // there's no job in front (back at the shell) or it's been missing a few seconds.
        if seen { claudeSeen = Date() }
        let claudeRunning = seen || (pane.pty?.hasForegroundJob == true && !toggle.isHidden
                                     && Date().timeIntervalSince(claudeSeen ?? .distantPast) < 3)
        if toggle.isHidden == claudeRunning {
            pane.needsLayout = true
            pane.needsDisplay = true
            // The active tab over it takes the header's shade (or loses it).
            (pane.window?.windowController as? TerminalWindowController)?.rootView.columns.forEach { $0.tabBar.needsDisplay = true }
        }
        toggle.isHidden = !claudeRunning
        termHeader.isHidden = !claudeRunning || shown
        if !claudeRunning {
            if shown { show(false) }
            chosen = nil
            session = nil
            return
        }
        let want = chosen ?? Config.shared.claudeChat
        if want != shown { show(want) }
        readBranch(pane)
        // Redrawn only when what it says changes: laying its text out every second in every pane running Claude Code
        // is what crashed (CoreText freeing a fallback font on its own queue while it was being measured).
        let info = headerInfo
        let said = "\(info.lead) \(info.worker) \(info.name) \(info.branch ?? "")"
        if said != headerSaid { headerSaid = said; termHeader.needsDisplay = true }
        if shown {
            view.header.needsDisplay = true
            view.refreshQuestion(pane)
            refreshNeeds(pane)
            if pane.agent?.status != .waiting { readMode(pane) }
        }
    }

    func show(_ on: Bool) {
        guard let pane else { return }
        if !on { resumingInput = nil; submitWhenReady = nil; pickingModel = false }
        shown = on
        toggle.chat = on
        view.isHidden = !on
        termHeader.isHidden = on || toggle.isHidden
        pane.needsLayout = true
        pane.needsDisplay = true
        timer?.invalidate()
        timer = nil
        if on {
            follow()
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.follow() }
            DispatchQueue.main.async { [weak self] in self?.focusInput() }
        } else if pane.window?.firstResponder === view.input {
            pane.window?.makeFirstResponder(pane)
        }
    }

    func focusInput() {
        guard shown, let w = view.window else { return }
        w.makeFirstResponder(view.input)
    }

    /// Text sent here from a command (Send to chat): put in the chat's box after what's there, for you to send, as a
    /// paste into the terminal's box would be.
    func receive(_ text: String) {
        let box = view.input
        let old = box.string
        box.string = old.isEmpty ? text : old + (old.hasSuffix("\n") ? "\n" : "\n\n") + text
        box.setSelectedRange(NSRange(location: (box.string as NSString).length, length: 0))
        view.textDidChange(Notification(name: NSText.didChangeNotification, object: box))
        box.scrollRangeToVisible(box.selectedRange())
        DispatchQueue.main.async { [weak self] in self?.focusInput() }
    }

    /// Reads what's been added to the session's transcript (off the main thread), starting over when the session is
    /// another one (a /clear, say).
    private func follow() {
        guard let pane, !reading else { return }
        if let dev = devPath, path != dev {
            session = "dev"
            path = dev
            startOver(pane)
        }
        var looked = false
        if devPath == nil, Date().timeIntervalSince(checkedSessionAt) > 2 || session == nil {
            looked = true
            checkedSessionAt = Date()
            let codex = isCodex ? CodexSessions.conversation(of: pane) : nil
            codexFiles = codex?.files
            let id = isCodex ? codex?.id : isAgy ? AgySessions.id(of: pane) : Projects.session(of: pane)
            if let id, id != session {
                // (A Codex has no conversation until something's said in it: what was just sent goes on waiting for it.)
                let first = isCodex && session == nil
                session = id
                path = nil
                startOver(pane, keepingSent: first)
            } else if id == nil, isCodex || isAgy, session != nil {
                // On a new one (/new), with nothing said in it yet.
                session = nil
                path = nil
                startOver(pane)
            }
        }
        guard let id = session else { return }
        reading = true
        let start = offset, known = path, log = self.log
        // A worker's own chat is all its own: nothing in it to tell apart.
        let isWorker = pane.tab?.worker != nil, status = pane.agent?.status
        let project = pane.tab?.group?.project.flatMap { $0.leadPane == pane.paneID ? $0 : nil }
        var want = WorkersRead(version: 0, given: project?.colors ?? [:], live: devPath == nil || project != nil ? liveWorkers : nil,
                               busy: status == .working || status == .waiting, dismissed: dismissed)
        let last = workersRead, reader = workersReader, codex = isCodex ? codexFiles : nil, look = looked, agyLog = isAgy ? AgySessions.files.log(id) : nil
        queue.async { [weak self] in
            // (Codex goes on in another file when you go back to an earlier message: the latest's looked for now and then.)
            let p = codex.map { look || known == nil ? $0.path(id) ?? known : known } ?? known ?? agyLog ?? ClaudeSessions.transcript(id)
            if let known, p != known {
                return DispatchQueue.main.async {
                    guard let self else { return }
                    self.reading = false
                    guard log === self.log, let pane = self.pane else { return }
                    self.path = p
                    self.startOver(pane)
                }
            }
            var next = start
            if start == 0, let codex, let p {
                for part in codex.parts(p).dropLast() { Self.read(part.path, upTo: part.upTo, into: log) }
            }
            if let p, let h = FileHandle(forReadingAtPath: p) {
                defer { try? h.close() }
                let size = (try? h.seekToEnd()) ?? 0
                if size < start { next = 0 }
                if size > next {
                    try? h.seek(toOffset: next)
                    // A piece at a time, each let go before the next: a long session's file read whole, then parsed,
                    // took several times its size in memory.
                    while autoreleasepool(invoking: {
                        guard let data = try? h.read(upToCount: 4 << 20), !data.isEmpty else { return false }
                        log.feed(data)
                        next += UInt64(data.count)
                        return true
                    }) {}
                }
            }
            let side = log.sideAnswers
            let items = log.items, version = log.version, queued = log.queued, sent = log.images, withdrawn = log.withdrawn, summaries = log.summaries
            let recorded = log.recordedUsage
            want.version = version
            let threads = isWorker || want == last ? nil : reader.read(items, given: want.given, live: want.live, busy: want.busy, dismissed: want.dismissed, stay: log.questionsFrom ?? .max)
            DispatchQueue.main.async {
                guard let self else { return }
                self.reading = false
                guard log === self.log else { return }
                self.path = p
                self.offset = next
                if let m = log.model, m != self.model {
                    self.model = m
                    self.pickedModel = nil
                    self.view.bar.needsDisplay = true
                }
                if let u = recorded, u != self.usage { self.usage = u; self.view.bar.needsDisplay = true }
                if Set(sent.keys) != Set(self.view.canvas.sentImages.keys) { self.view.canvas.sentImages = sent }
                self.view.canvas.logWithdrawn = withdrawn
                self.sideAnswers = side
                if summaries != self.view.canvas.summaries { self.view.canvas.summaries = summaries }
                if threads != nil { self.workersRead = want }
                self.view.setItems(items, version: version, threads: threads)
                if threads != nil { self.pane.map(self.refreshNeeds) }
                // (Antigravity's queue is read off its screen.)
                if !self.isAgy { self.view.setQueued(queued) }
            }
        }
    }

    /// A file a conversation goes on from, as far as it does, a piece at a time.
    private static func read(_ path: String, upTo: UInt64?, into log: ChatLog) {
        guard let h = FileHandle(forReadingAtPath: path) else { return }
        defer { try? h.close() }
        var left = upTo ?? .max
        while left > 0, autoreleasepool(invoking: {
            guard let data = try? h.read(upToCount: Int(min(left, 4 << 20))), !data.isEmpty else { return false }
            log.feed(data)
            left -= UInt64(data.count)
            return true
        }) {}
    }

    /// Another session's transcript: read from its start, with nothing kept of the last one's.
    private func startOver(_ pane: TerminalView, keepingSent: Bool = false) {
        if isCodex {
            model = nil
            codexModel = nil
            usage = nil
            view.bar.needsDisplay = true
        }
        offset = 0
        log = ChatLog(isWorker: pane.tab?.worker != nil, questionsSince: Self.closedQuestions.since)
        workersReader = ChatWorkerReader()
        workersRead = nil
        dismissed = Set(session.flatMap { Self.closedQuestions.chats[$0] } ?? [])
        view.setItems([], version: -1, threads: ChatWorkerReader.Result(), keepingSent: keepingSent)
    }

    /// The switch (in the chat's header while it shows), and the chat; how far down the pane they reach.
    func layout(in bounds: NSRect) -> CGFloat {
        let w = ChatModeSwitch.width
        let h = ChatModeSwitch.height
        toggle.frame = NSRect(x: bounds.width - w - 14, y: ((ChatView.headerHeight - h) / 2).rounded(), width: w, height: h)
        termHeader.frame = NSRect(x: 0, y: 0, width: bounds.width, height: ChatView.headerHeight)
        view.frame = bounds
        return headerInset
    }

    /// What's typed in the chat, sent to Claude Code: pasted, then Return. A slash command is typed instead, as Claude
    /// Code reads commands only from what's typed.
    /// A message with pictures: pasted a piece at a time, each picture's path on its own (which Claude Code turns
    /// into "[Image #N]", as it does a file dropped on it; a path pasted with other text stays text), then Return.
    enum Part { case text(String), image(String) }
    func send(parts: [Part], submit: Bool = true) -> Bool {
        guard let pane, pane.terminal.bracketedPaste else { return false }
        pane.updateAgent()
        if pane.agent?.status == .waiting {
            guard !isCodex, submit else { return false }
            closeQuestion { [weak self] in _ = self?.send(parts: parts, submit: submit) }
            return true
        }
        if isCodex, !canPasteCodexDraft(pane) { return false }
        sentAsAnswer = false
        var at = 0.0
        for p in parts {
            switch p {
            case .text(let s):
                guard !s.isEmpty else { continue }
                later(at) { [weak pane] in pane?.sendPaste(s) }
                at += 0.08
            case .image(let path):
                later(at) { [weak pane] in pane?.sendPaste(TerminalView.shellEscaped(path)) }
                // Claude Code reads the file before the next piece.
                at += 0.3
            }
        }
        if submit, !Self.devNoReturn { pressReturn(after: at + 0.25) }
        return true
    }

    /// A message's pieces and its Return, on their way: Esc before the Return takes it all back (see interrupt).
    private var sending: [UUID: DispatchWorkItem] = [:]
    private(set) var returnPending = false
    private var pendingCommand: String?
    private var pendingPID: pid_t?

    private func finishSend() {
        sending.removeAll()
        returnPending = false
        pendingCommand = nil
        pendingPID = nil
    }

    /// A message still on its way (its Return not pressed yet) stops there, and comes back to edit. Whether one was.
    func takeBackUnsent() -> Bool {
        guard returnPending, let pane else { return false }
        let command = pendingCommand
        let pid = pendingPID
        sending.values.forEach { $0.cancel() }
        finishSend()
        // A slash command never enters the message history. Esc must
        // cancel its own Return, even on the first command of a session.
        if isCodex {
            guard let pid, pane.pty?.foregroundPID == pid, pane.pty?.foregroundAgent == .codex,
                  pane.terminal.bracketedPaste, pane.terminal.codexTranscriptMode == nil,
                  !CodexScreen.blocksSubmission(pane.terminal.screen.map { $0.text() }) else { return true }
        }
        if let command {
            pickingModel = false
            pane.send("\u{15}")
            menuCommand = nil
            view.suggestions.loading = nil
            if view.input.string.isEmpty && images.isEmpty { receive(command) }
            return true
        }
        guard let d = lastSent else { return true }
        let lines = d.text.split(separator: "\n", omittingEmptySubsequences: false).count
        pane.send(String(repeating: "\u{15}", count: lines * 2 + 2))
        giveBack(d)
        return true
    }

    private func later(_ delay: TimeInterval, _ work: @escaping () -> Void) {
        let codex = isCodex
        let pid = pane?.pty?.foregroundPID
        let id = UUID()
        let item = DispatchWorkItem { [weak self] in
            // Draft-only transfers have no Return to release the queued pieces.
            self?.sending[id] = nil
            if codex {
                guard let pane = self?.pane, let pid, pane.pty?.foregroundPID == pid,
                      pane.pty?.foregroundAgent == .codex, pane.terminal.bracketedPaste,
                      pane.terminal.codexTranscriptMode == nil,
                      !CodexScreen.blocksSubmission(pane.terminal.screen.map { $0.text() }) else {
                    self?.sending.values.forEach { $0.cancel() }
                    self?.finishSend()
                    self?.refreshSoon()
                    return
                }
            }
            work()
        }
        sending[id] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func pressReturn(after delay: TimeInterval, command: String? = nil) {
        returnPending = true
        pendingCommand = command
        pendingPID = pane?.pty?.foregroundPID
        later(delay) { [weak self] in
            self?.finishSend()
            self?.pane?.send("\r")
        }
    }

    /// The last message sent from the chat (what was typed, its pictures, when): Esc gives it back to edit.
    var lastSent: (text: String, pictures: [(path: String, n: Int)], at: Date)?

    /// Back into the box to edit: the message just sent, with its pictures, its greyed copy gone.
    func giveBack(_ d: (text: String, pictures: [(path: String, n: Int)], at: Date)) {
        view.canvas.pending.removeAll { ChatLog.sameMessage($0.text, d.text) }
        view.canvas.resending = nil
        restoreImages(d.pictures)
        view.input.string = view.boxed(d.text)
        view.textDidChange(Notification(name: NSText.didChangeNotification))
        focusInput()
        lastSent = nil
    }
    /// Dev aid (chat-no-return): a message is put in Claude Code's box but not sent, to see what it made of it.
    static var devNoReturn = false

    /// Pictures put back in the box (↑ to an earlier message of yours): each "[Image #N]" in its text with its
    /// picture, saved to a file; or back to the ones it had.
    func restoreImages(_ list: [(path: String, n: Int)]) {
        imageNumbers = Dictionary(list.map { ($0.path, $0.n) }, uniquingKeysWith: { a, _ in a })
        images = list.map(\.path)
        if images.isEmpty { imageNumbers = [:] }
    }

    /// `as`: what's sent when it's a message rather than an answer (with who it's about in front: ChatFocus.addressed).
    func send(_ typed: String, as message: String? = nil) -> Bool {
        guard let pane, pane.terminal.bracketedPaste else { return false }
        pane.updateAgent()
        sentAsAnswer = false
        view.refreshQuestion(pane)
        if let q = view.canvas.question, !q.options.isEmpty {
            // What's typed answers Claude's question when it can: an option by its number or words, or your own words
            // where it takes them ("Type something else", "tell Claude what to do differently").
            if let picked = ProjectTools.pick(typed, from: q.options.map { ($0.key, $0.label) }) {
                guard answer(q.options[picked.index].key, expected: q) else { return false }
                sentAsAnswer = true
                if let words = picked.typeIn {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak pane] in
                        guard let pane else { return }
                        if pane.terminal.bracketedPaste { pane.sendPaste(words) } else { pane.send(words) }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak pane] in pane?.send("\r") }
                    }
                }
                refreshSoon()
                return true
            }
        }
        if pane.agent?.status == .waiting {
            guard !isCodex else { return false }
            // A menu with nothing to type into (/model): it's closed, and this goes as a message.
            closeQuestion { [weak self] in _ = self?.send(typed, as: message) }
            return true
        }
        if isCodex, !canPasteCodexDraft(pane) { return false }
        let text = message ?? typed
        if text.hasPrefix("/"), !text.contains("\n") {
            pane.send(text)
            pressReturn(after: 0.25, command: text)
            return true
        }
        pane.sendPaste(text)
        pressReturn(after: 0.2)
        return true
    }

    // A selection can sit on top of a scrolled transcript. Leave each
    // layer once, waiting for Codex to redraw before deciding what is next.
    private var resumingInput: UUID?
    private var submitWhenReady: (() -> Void)?

    // The pill uses Codex's live options so the list follows this account,
    // provider, and CLI version. Never send a model name as chat text.
    private(set) var pickingModel = false

    func openModelPicker(at rect: NSRect) {
        guard let pane, !pickingModel, resumingInput == nil,
              let pid = pane.pty?.foregroundPID, pane.pty?.foregroundAgent == .codex else { return }
        let rows = pane.terminal.screen.map { $0.text() }
        if CodexScreen.modelStep(rows, question: CodexScreen.question(rows)) == nil {
            guard !CodexScreen.blocksSubmission(rows), send("/model") else { return NSSound.beep() }
        }
        pickingModel = true
        showModelOptions(at: rect, pid: pid)
    }

    private func showModelOptions(at rect: NSRect, pid: pid_t, after old: ChatAsk.Question? = nil, tries: Int = 0) {
        guard pickingModel else { return }
        guard shown, isCodex, let pane, pane.pty?.foregroundPID == pid, pane.pty?.foregroundAgent == .codex else {
            pickingModel = false
            return
        }
        let rows = pane.terminal.screen.map { $0.text() }
        guard let q = CodexScreen.question(rows), q != old, let step = CodexScreen.modelStep(rows, question: q) else {
            if tries >= 30 || (old != nil && pane.terminal.codexChatInput == .ready) {
                pickingModel = false
                readMode(pane)
                refreshSoon()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                self?.showModelOptions(at: rect, pid: pid, after: old, tries: tries + 1)
            }
            return
        }
        let choose: (String) -> Void = { [weak self, weak pane] keys in
            guard let self, let pane else { return }
            guard self.pickingModel, self.shown, pane.pty?.foregroundPID == pid, pane.pty?.foregroundAgent == .codex,
                  CodexScreen.question(pane.terminal.screen.map { $0.text() }) == q else {
                self.pickingModel = false
                self.refreshSoon()
                return
            }
            pane.send(keys)
            self.showModelOptions(at: rect, pid: pid, after: q)
        }
        var items: [DropdownItem] = [.header(step == .model ? "Model" : step == .advanced ? "Advanced reasoning · higher usage" : q.title)]
        let selected = q.options.firstIndex(where: { $0.selected }) ?? 0
        for (i, o) in q.options.enumerated() {
            let title = o.label.replacingOccurrences(of: " (current)", with: "")
            let keys = String(repeating: i < selected ? "\u{1b}[A" : "\u{1b}[B", count: abs(i - selected)) + "\r"
            items.append(.item(title, checked: o.label.contains("(current)"), detail: o.detail) { choose(keys) })
        }
        if step != .model {
            items.append(.item("Back", symbol: "chevron.left") { choose("\u{1b}") })
        } else {
            if rows.contains("↑") { items.append(.item("Previous models", symbol: "arrow.up") { choose(String(repeating: "\u{1b}[A", count: selected + 1)) }) }
            if rows.contains("↓") { items.append(.item("More models", symbol: "arrow.down") { choose(String(repeating: "\u{1b}[B", count: q.options.count - selected)) }) }
        }
        ThemedDropdown.show(items, under: view.bar, rect: rect, minWidth: 260, searchable: false, onCancel: { [weak self] in
            guard let self else { return }
            self.pickingModel = false
            if pane.pty?.foregroundPID == pid { _ = self.resumeCodexInput() }
        })
    }

    func cancelDeferredSubmit() { submitWhenReady = nil }

    func resumeCodexInput(submit: Bool = false) -> Bool {
        guard shown, isCodex, let pane, let pid = pane.pty?.foregroundPID,
              pane.pty?.foregroundAgent == .codex, pane.terminal.bracketedPaste else { return false }
        let t = pane.terminal
        let rows = t.screen.map { $0.text() }
        let picker = CodexScreen.modelStep(rows, question: CodexScreen.question(rows))
        guard resumingInput != nil || t.codexTranscriptMode != nil && t.usingAlt || picker != nil else { return false }
        pickingModel = false
        if submit {
            let text = view.input.string, paths = images
            submitWhenReady = { [weak self] in
                guard let self, self.view.input.string == text, self.images == paths else { return }
                self.view.submit()
            }
        }
        guard resumingInput == nil else { return true }
        let id = UUID()
        resumingInput = id
        var lastLevel = CodexScreen.ModelStep.advanced.rawValue + 1
        func step(_ previous: CodexScreen.TranscriptMode?, _ retries: Int) {
            guard resumingInput == id else { return }
            guard shown, isCodex, pane.pty?.foregroundPID == pid, pane.pty?.foregroundAgent == .codex,
                  t.bracketedPaste else {
                resumingInput = nil
                submitWhenReady = nil
                return
            }
            let state = t.codexChatInput
            let current = t.screen.map { $0.text() }
            if picker != nil, retries > 0, let level = CodexScreen.modelStep(current, question: CodexScreen.question(current)) {
                if level.rawValue < lastLevel {
                    lastLevel = level.rawValue
                    pane.send("\u{1b}")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { step(previous, retries - 1) }
                return
            }
            if state == .ready || state == .draft || retries == 0 || CodexScreen.blocksSubmission(current) {
                let send = submitWhenReady
                resumingInput = nil
                submitWhenReady = nil
                if state == .ready {
                    if picker != nil { pane.updateAgent(); view.refreshQuestion(pane) }
                    send?()
                } else if send != nil { _ = canPasteCodexDraft(pane) }
                else if state == .draft { carryDraft(toChat: true) }
                return
            }
            var last = previous
            if case .transcript(let mode) = state, previous == nil || previous == .copying && mode == .latest {
                pane.send("\u{1b}")
                last = mode
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { step(last, retries - 1) }
        }
        step(nil, 20)
        return true
    }

    // Don't append to a draft left in Terminal (an attachment or folded
    // paste), or deliver Return to a page, transcript selection or menu.
    private func canPasteCodexDraft(_ pane: TerminalView) -> Bool {
        let t = pane.terminal
        guard !returnPending, pane.agent?.kind == .codex else { return false }
        let state = t.codexChatInput
        guard state == .ready else {
            if let tab = pane.tab {
                pane.showCornerNotice(title: "Codex is using the terminal", symbol: ("terminal", Config.shared.theme.accent),
                                      lines: [state == .draft ? "Finish the existing draft in Terminal." : "Check the open screen in Terminal.",
                                              "Your message is still in Chat."],
                                      in: tab, button: ("Terminal", { [weak self] in self?.showTerminal() }), lifetime: 6)
            }
            return false
        }
        return true
    }

    /// An option of the question on screen, pressed in the terminal: its number, or for a menu without numbers, the
    /// arrow keys to it and Return.
    @discardableResult
    func answer(_ key: String, expected: ChatAsk.Question? = nil) -> Bool {
        guard let pane else { return false }
        if isCodex {
            // A card can outlive its terminal menu by a redraw. Never apply
            // the old option number to a different question.
            guard let shown = expected ?? view.canvas.question, view.canvas.answering == nil,
                  pane.pty?.foregroundAgent == .codex,
                  CodexScreen.question(pane.terminal.screen.map { $0.text() }) == shown else {
                refreshSoon()
                return false
            }
        }
        view.canvas.answered(key)
        let parts = key.split(separator: ":")
        guard parts.count == 3, parts[0] == "nav", let from = Int(parts[1]), let to = Int(parts[2]) else { pane.send(key); refreshSoon(); return true }
        let arrow = to > from ? "\u{1b}[B" : "\u{1b}[A"
        let menu = isCodex ? (expected ?? view.canvas.question) : nil
        let pid = pane.pty?.foregroundPID
        pane.send(String(repeating: arrow, count: abs(to - from)))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak pane] in
            guard let pane else { return }
            if let menu {
                guard let pid, pane.pty?.foregroundPID == pid, pane.pty?.foregroundAgent == .codex,
                      CodexScreen.canConfirm(menu, at: to, rows: pane.terminal.screen.map { $0.text() }) else { return }
            }
            pane.send("\r")
        }
        return true
    }

    /// The last thing sent answered the question on screen (it isn't a message of its own).
    private(set) var sentAsAnswer = false

    /// A message sent while Claude Code shows a menu it can't answer: Esc first (the menu closes), then the message,
    /// once it's gone.
    private func closeQuestion(then send: @escaping () -> Void, tries: Int = 0) {
        guard let pane else { return }
        if tries == 0 { pane.send("\u{1b}") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak pane] in
            guard let self, let pane else { return }
            pane.updateAgent()
            if pane.agent?.status != .waiting { return send() }
            // Still up after a while: once more, then give up (the message stays unsent).
            if tries == 6 { pane.send("\u{1b}") }
            if tries < 12 { self.closeQuestion(then: send, tries: tries + 1) }
        }
    }

    /// A key for the menu Claude Code shows, sent to it; the box shows what it does a moment later.
    func menuKey(_ k: String) {
        guard let pane else { return }
        pane.send(k)
        refreshSoon()
    }

    /// The "/" command just sent from the chat, while what it opened is up: a menu then is its, over the box (a
    /// question of Claude's still comes as a card).
    var menuCommand: String?

    /// Just after a command: Claude Code's screen looked at often, so a menu it opens shows at once (for a few seconds).
    func watchForMenu(_ tries: Int = 0, command: String? = nil) {
        guard let pane else { return }
        let s = view.suggestions
        if let command, tries == 0 { s.loading = command; s.isHidden = false; view.needsLayout = true; menuCommand = command }
        view.refreshQuestion(pane)
        // Opened, or it printed something and nothing opened, or long enough: the box goes over to it, or away.
        let printed = view.canvas.items.last.map { if case .output = $0.kind { return true } else { return false } } ?? false
        // (What Codex opens is a card, or its box is back with nothing opened.)
        if s.screenMenu != nil || view.canvas.side != nil || tries >= 40 || (printed && tries > 3) || ((isCodex || isAgy) && (view.canvas.question != nil || tries > 8)) {
            if s.loading != nil {
                s.loading = nil
                s.isHidden = s.screenMenu == nil && s.items.isEmpty
                view.needsLayout = true
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.watchForMenu(tries + 1) }
    }

    func refreshSoon() {
        for d in [0.08, 0.2, 0.45] {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
                guard let self, let pane = self.pane else { return }
                self.view.refreshQuestion(pane)
            }
        }
    }

    /// One of the menu's items, picked with a click: Claude Code's ❯ moved to it a step at a time (watching its
    /// screen, since section labels are skipped), then Return.
    func pickMenuItem(_ text: String, steps: Int = 0) {
        guard let pane, steps < 80 else { return }
        let t = pane.terminal
        guard let m = ChatLog.screenMenu((0..<t.rows).map { t.screen[$0].text() }), let at = m.items.firstIndex(where: \.selected),
              let to = m.items.firstIndex(where: { $0.text == text && !$0.header }) else { return }
        if at == to {
            pane.send("\r")
            return refreshSoon()
        }
        pane.send(to > at ? "\u{1b}[B" : "\u{1b}[A")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.pickMenuItem(text, steps: steps + 1) }
    }

    /// The pictures behind each "[Image #N]" in what was in Claude Code's box: the files it keeps them in (or a copy
    /// pasted here), to go with that text into the chat's box.
    func claudePictures(in text: String) -> [(path: String, n: Int)] {
        guard let pane, !isCodex, !isAgy, let pid = pane.pty?.foregroundPID, let cwd = PTYProcess.directory(of: pid),
              let re = try? NSRegularExpression(pattern: #"\[Image #(\d+)\]"#) else { return [] }
        var pictures: [(path: String, n: Int)] = []
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let r = Range(m.range(at: 1), in: text), let n = Int(text[r]), !pictures.contains(where: { $0.n == n }) else { continue }
            var retry = false
            guard let found = ClaudeImages.lookup(n, pid: pid, cwd: cwd, retry: &retry) else { continue }
            var path = found.url?.path
            if path == nil, let tiff = found.image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("solanum-draft-\(n)-\(UUID().uuidString.prefix(6)).png")
                if (try? png.write(to: url)) != nil { path = url.path }
            }
            if let path { pictures.append((path, n)) }
        }
        return pictures
    }

    /// Moves what's written between the chat's box and Claude Code's (not while it asks something on its screen).
    func carryDraft(toChat: Bool) {
        guard let pane, pane.pty?.hasForegroundJob == true, pane.agent?.status != .waiting, pane.terminal.bracketedPaste else { return }
        if toChat {
            guard view.input.string.isEmpty else { return }
            guard let text = agentBox, !text.hasPrefix("Press up to edit queued"), !text.hasPrefix("Try \"") else { return }
            // (Codex doesn't say where the pictures in its box are: that's left to send from there.)
            if isCodex, CodexScreen.hasAttachment(text) { return }
            restoreImages(claudePictures(in: text))
            view.input.string = text
            view.textDidChange(Notification(name: NSText.didChangeNotification))
            pane.send(isCodex ? CodexScreen.clearDraft(text) : String(repeating: "\u{15}", count: text.split(separator: "\n", omittingEmptySubsequences: false).count * 2))
        } else {
            let parts = view.draftParts()
            guard !parts.isEmpty, !isCodex || agentBox == nil,
                  send(parts: parts, submit: false) else { return }
            images = []
            view.input.string = ""
            view.textDidChange(Notification(name: NSText.didChangeNotification))
        }
    }

    /// What's typed in the agent's own box, from its screen; nil when it's empty.
    var agentBox: String? {
        guard let t = pane?.terminal else { return nil }
        if isCodex { return t.codexDraftText }
        return ChatLog.promptBox(t.screen.map { $0.text() }, cursorRow: t.cursorY)
    }

    func showTerminal() {
        chosen = false
        show(false)
        pane.map { $0.window?.makeFirstResponder($0) }
    }

    var paneIsWorker: String? { pane?.tab?.worker?.name }

    // MARK: The input bar

    /// The session's model, from its transcript ("claude-opus-5-5"), and one just picked, until Claude answers with it.
    var model: String?
    var pickedModel: String?
    /// Claude Code's permission mode, as its status line shows it.
    var mode = "default"
    /// Context and limits, from Claude Code's status line (when it shows them).
    var usage: ChatLog.Usage?
    /// A status line's figures for a snapshot (chat-usage), over what the terminal shows.
    static var devUsage: ChatLog.Usage?
    /// What Claude Code left running in the background (AgentsRunning's scan, or its footer's "1 shell"): shown after the
    /// limits in the bar.
    var shells: [AgentTask] { pane.map { AgentsRunning.shared.tasks(of: $0) } ?? [] }
    private var modeTarget: String?

    var modelLabel: String {
        if let p = pickedModel { return p }
        if isCodex, let m = codexModel { return m }
        if isAgy, let m = agyModel { return m }
        return model.map(ChatLog.modelName) ?? "Model"
    }

    /// /model <alias>, typed into Claude Code.
    func setModel(_ alias: String, label: String) {
        guard send("/model " + alias) else { return NSSound.beep() }
        pickedModel = label
        view.bar.needsDisplay = true
    }

    /// Presses ⇧⇥ (which cycles Claude Code's modes) until its status line shows `target`, a few times at most.
    func setMode(_ target: String) {
        guard let pane, mode != target else { return }
        modeTarget = target
        func step(_ left: Int) {
            guard let pane = self.pane, self.modeTarget == target else { return }
            self.readMode(pane)
            if self.mode == target || left == 0 {
                self.modeTarget = nil
                return
            }
            pane.send("\u{1b}[Z")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { step(left - 1) }
        }
        step(5)
        _ = pane
    }

    private var codexModel: String?
    func readMode(_ pane: TerminalView) {
        if isCodex {
            let t = pane.terminal
            if let input = t.codexInputRows(), input.upperBound + 2 <= t.lastAbs {
                let footer = ((input.upperBound + 2)...t.lastAbs).compactMap { t.line(abs: $0)?.text() }
                let name = CodexScreen.modelLabel(footer)
                if name != codexModel { codexModel = name; view.bar.needsDisplay = true }
            }
            return
        }
        if isAgy {
            // Its mode and model, in its footer.
            let t = pane.terminal
            if let f = AgyScreen.footer((max(0, t.cursorY - 2)..<t.rows).map { t.screen[$0].text() }), f.mode != mode || f.model != agyModel {
                (mode, agyModel) = (f.mode, f.model)
                view.bar.needsDisplay = true
            }
            return
        }
        // Its status line is under its input box, by the cursor (at the screen's foot only once output has filled it).
        let t = pane.terminal
        let rows = (max(0, t.cursorY - 3)..<min(t.rows, t.cursorY + 8)).map { t.screen[$0].text() }
        // A status line with no limits on it still says the context ("ez581-wt | ▓▓▓ 86% | $100.15").
        let u = Self.devUsage ?? ChatLog.usage(rows) ?? ChatLog.statusContext((min(t.rows, t.cursorY + 1)..<min(t.rows, t.cursorY + 8)).map { t.screen[$0].text() })
            .map { ChatLog.Usage(context: $0) }
        if u != usage {
            usage = u
            view.bar.needsDisplay = true
        }

        let m = ChatLog.permissionMode(rows)
        // (Its line is further down the screen while a side question's panel is up.)
        if m != mode, view.canvas.side == nil {
            mode = m
            view.bar.needsDisplay = true
        }
    }

    /// Images going with the next message (files, shown as thumbnails in the bar): Claude Code attaches an image
    /// it's given by path.
    var images: [String] = [] { didSet { if images.isEmpty { imageNumbers = [:] };  if let i = view.preview.index, i >= images.count { view.preview.toggle(i) }; view.preview.needsLayout = true; view.attachments.needsDisplay = true; view.needsLayout = true; view.needsDisplay = true } }

    /// Each picture's number in the box's text ("[Image #2]", where it goes in the message), by path.
    private(set) var imageNumbers: [String: Int] = [:]

    /// The text standing for a picture in the box.
    func token(for path: String) -> String? { imageNumbers[path].map { "[Image #\($0)]" } }

    /// A picture added: its thumbnail, and "[Image #N]" where the cursor is (deleting it there takes the picture off).
    func addImage(_ path: String) {
        guard !images.contains(path) else { return }
        imageNumbers[path] = (imageNumbers.values.max() ?? 0) + 1
        images.append(path)
        if let t = token(for: path) { view.insertMention(t) }
    }

    /// A picture taken off (from its thumbnail): its "[Image #N]" goes from the text too.
    /// How tall the chat draws a picture: as the terminal in this pane does (eight of its rows), no taller than the
    /// tallest of them, so the two views match.
    func pictureHeight(tallest: CGFloat) -> CGFloat {
        CGFloat(ImageTokens.thumbnailHeight(cell: Double(pane?.fonts.cellH ?? 17), tallest: Double(tallest)))
    }

    func removeImage(at i: Int) {
        guard images.indices.contains(i) else { return }
        let path = images[i]
        if let t = token(for: path) {
            let s = view.input.string as NSString
            let r = s.range(of: t)
            if r.location != NSNotFound {
                // With a space after it, if there's one.
                let end = r.location + r.length
                let cut = end < s.length && s.substring(with: NSRange(location: end, length: 1)) == " " ? NSRange(location: r.location, length: r.length + 1) : r
                if view.input.shouldChangeText(in: cut, replacementString: "") {
                    view.input.textStorage?.replaceCharacters(in: cut, with: "")
                    view.input.didChangeText()
                }
            }
        }
        imageNumbers[path] = nil
        if let j = images.firstIndex(of: path) { images.remove(at: j) }
    }

    /// After an edit: a picture whose "[Image #N]" was deleted goes too.
    func syncImagesWithText() {
        let text = view.input.string
        for p in images where token(for: p).map({ !text.contains($0) }) ?? false {
            imageNumbers[p] = nil
            if let j = images.firstIndex(of: p) { images.remove(at: j) }
        }
    }

    /// What's on the clipboard that can go in a message: an image (saved as a PNG), or files copied in Finder.
    var clipboardHasAttachment: Bool {
        let pb = NSPasteboard.general
        return pb.availableType(from: [.png, .tiff, .fileURL]) != nil
    }

    /// From the clipboard: an image becomes a thumbnail; files copied in Finder are added as Finder's would be.
    @discardableResult
    func attachFromClipboard() -> Bool {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            add(urls)
            return true
        }
        guard pb.availableType(from: [.png, .tiff]) != nil, let path = TerminalView.savePastedImage(pb) else { return false }
        addImage(path)
        focusInput()
        return true
    }

    /// From Finder: pictures become thumbnails, other files @mentions (relative to Claude Code's folder when inside it).
    func attachFromFinder() {
        guard let pane, !Headless.active, let w = pane.window else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        if let d = pane.currentDirectory { panel.directoryURL = URL(fileURLWithPath: d) }
        panel.beginSheetModal(for: w) { [weak self] resp in
            guard resp == .OK else { return }
            self?.add(panel.urls)
        }
    }

    static let imageTypes: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "tif", "bmp"]

    func add(_ urls: [URL]) {
        let base = pane?.currentDirectory.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        var mentions: [String] = []
        for url in urls {
            if Self.imageTypes.contains(url.pathExtension.lowercased()) {
                addImage(url.path)
            } else {
                let p = url.path
                mentions.append("@" + (base.flatMap { p.hasPrefix($0) ? String(p.dropFirst($0.count)) : nil } ?? p))
            }
        }
        if !mentions.isEmpty { view.insertMention(mentions.joined(separator: " ")) } else { focusInput() }
    }

    // MARK: Cards

    /// What became of a plan started or kept from its card, by its id; and of a worker merged or thrown away from a
    /// report, by its name (until the transcript says so itself).
    var planState: [String: String] = [:]
    var workerState: [String: String] = [:]
    /// A Discard pressed once, waiting for the second press.
    var arming: String?

    private func redraw() { view.canvas.resize(stickToBottom: view.canvas.isNearBottom) }

    func startPlan(_ plan: ChatPlan) {
        guard let pane else { return }
        planState[plan.id] = "Starting \(plan.workers.count) worker\(plan.workers.count == 1 ? "" : "s")…"
        redraw()
        Projects.call("start_workers", plan.startArguments, for: pane) { [weak self] text, failed in
            guard let self, let pane = self.pane else { return }
            self.planState[plan.id] = failed ? "Couldn't start: " + text : "Started"
            self.redraw()
            if failed {
                Projects.tell(pane, "[Solanum] The user pressed Start on your plan's card, but the workers couldn't start: \(text)")
            } else {
                var msg = "[Solanum] The user started your plan from its card. \(text)"
                if !plan.keep.isEmpty { msg += "\nWhat you kept: \(plan.keep)" }
                Projects.tell(pane, msg)
            }
        }
    }

    func keepPlan(_ plan: ChatPlan) {
        guard let pane else { return }
        planState[plan.id] = "Kept here"
        redraw()
        Projects.tell(pane, "[Solanum] The user pressed \"Keep it all here\" on your plan's card: do all of it yourself, without workers.")
    }

    func editPlan() {
        view.input.string = "Change the plan: "
        view.textDidChange(Notification(name: NSText.didChangeNotification))
        focusInput()
        view.input.setSelectedRange(NSRange(location: (view.input.string as NSString).length, length: 0))
    }

    enum ReportAction { case diff, merge, discard }

    func act(_ action: ReportAction, on name: String) {
        guard let pane, let w = Projects.worker(named: name, of: pane) else { return }
        switch action {
        case .diff:
            // Its changes since it started (committed or not, new files named) as a patch, opened over the chat.
            let script: String, dir: String
            if let wt = w.worktree {
                (script, dir) = (ProjectReports.diffScript(base: wt.base, statOnly: false), wt.folder)
            } else {
                (script, dir) = ("git diff HEAD", pane.currentDirectory ?? NSHomeDirectory())
            }
            let file = (Projects.tempFolder.hasSuffix("/") ? Projects.tempFolder : Projects.tempFolder + "/") + "solanum-\(name).diff"
            DispatchQueue.global(qos: .userInitiated).async {
                let r = Projects.sh(script, in: dir, timeout: 30)
                let text = r.out.isEmpty ? "# \(name) hasn't changed anything yet.\n" : r.out
                try? text.write(toFile: file, atomically: true, encoding: .utf8)
                DispatchQueue.main.async { [weak pane] in pane?.tab?.openFile(LocalFileSystem.shared, file) }
            }
        case .merge:
            workerState[name] = "Merging…"
            redraw()
            Projects.call("merge_worker", ["name": name], for: pane) { [weak self] text, failed in
                guard let self, let pane = self.pane else { return }
                self.workerState[name] = failed ? "Not merged (the Lead's been told why)" : "Merged"
                self.redraw()
                Projects.tell(pane, "[Solanum] The user pressed Merge on \(name)'s report. " + (failed ? "It couldn't be merged: " : "") + text)
            }
        case .discard:
            guard arming == name else {
                arming = name
                redraw()
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    if self?.arming == name { self?.arming = nil; self?.redraw() }
                }
                return
            }
            arming = nil
            workerState[name] = "Discarding…"
            redraw()
            Projects.call("discard_worker", ["name": name], for: pane) { [weak self] text, failed in
                guard let self, let pane = self.pane else { return }
                self.workerState[name] = failed ? "Not discarded" : "Discarded"
                self.redraw()
                Projects.tell(pane, "[Solanum] The user pressed Discard on \(name)'s report. " + text)
            }
        }
    }

    /// The workers still in this Lead's project.
    var liveWorkers: Set<String> { pane.map(Projects.workerNames(of:)) ?? [] }

    func workerTab(_ name: String) -> TabSession? {
        guard let tab = pane?.tab, let column = tab.owner as? TabColumn, let g = tab.group, g.project != nil else { return nil }
        return column.tabs(in: g).first { $0.worker?.name == name }
    }

    func workerStatus(_ name: String) -> AgentStatus? { workerTab(name)?.focusedPane.agent?.status }

    /// Its state's color (as on the rail), nil once it's left the project.
    func workerColor(_ name: String) -> NSColor? {
        guard let t = workerTab(name) else { return nil }
        return t.focusedPane.agent?.status.color ?? .systemGray
    }

    /// Its tab, shown.
    func openThread(_ name: String) {
        guard let t = workerTab(name) else { return NSSound.beep() }
        AgentsRunning.shared.go(to: t.focusedPane)
    }

    /// Undo on a plan's Started card: those workers stopped, asking first about any work they've done.
    func undoStart(_ names: [String]) {
        guard let tab = pane?.tab, let column = tab.owner as? TabColumn else { return }
        let tabs = names.compactMap(workerTab)
        guard !tabs.isEmpty else { return }
        Projects.stopWorkers(tabs, in: column)
        redraw()
    }

    // MARK: "/" and "@"

    private var commandsCache: (dir: String, at: Date, list: [ChatComplete.Suggestion])?
    private var filesCache: (dir: String, at: Date, list: [String])?
    private var loadingFiles = false

    /// Claude Code's commands, the user's and the project's (~/.claude, <folder>/.claude), and skills, by name.
    var commandList: [ChatComplete.Suggestion] {
        let dir = pane?.currentDirectory ?? NSHomeDirectory()
        if isCodex { return ChatComplete.codex }
        if isAgy { return ChatComplete.agy }
        if let c = commandsCache, c.dir == dir, Date().timeIntervalSince(c.at) < 30 { return c.list }
        let home = NSHomeDirectory()
        let own = ChatComplete.custom(commands: [(dir + "/.claude/commands", "project"), (home + "/.claude/commands", "user")],
                                         skills: [(dir + "/.claude/skills", "project"), (home + "/.claude/skills", "user")])
        let installed = FileManager.default.contents(atPath: home + "/.claude/plugins/installed_plugins.json").map(ChatComplete.installedPlugins) ?? []
        let custom = own + ChatComplete.pluginCommands(installed)
        let names = Set(custom.map(\.insert))
        let builtin = ChatComplete.builtins.filter { !names.contains("/" + $0.0) }.map { ChatComplete.Suggestion(insert: "/" + $0.0, label: "/" + $0.0, detail: $0.1) }
        let list = (custom + builtin).sorted { $0.insert < $1.insert }
        commandsCache = (dir, Date(), list)
        return list
    }

    /// The folder's files and folders (git's list, else a walk of it), read in the background and kept a while.
    func fileList() -> [String] {
        guard let pane, pane.remote == nil, let dir = pane.currentDirectory else { return [] }
        let stale = filesCache.map { $0.dir != dir || Date().timeIntervalSince($0.at) > 30 } ?? true
        if stale, !loadingFiles {
            loadingFiles = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var files = Projects.sh("git ls-files -co --exclude-standard 2>/dev/null | head -n 50000", in: dir, timeout: 5).out
                    .split(separator: "\n").map(String.init)
                if files.isEmpty, let e = FileManager.default.enumerator(atPath: dir) {
                    while let rel = e.nextObject() as? String, files.count < 5000 {
                        let name = (rel as NSString).lastPathComponent
                        if name.hasPrefix(".") || name == "node_modules" || name == "build" { e.skipDescendants(); continue }
                        if (e.fileAttributes?[.type] as? FileAttributeType) == .typeRegular { files.append(rel) }
                        if e.level > 6 { e.skipDescendants() }
                    }
                }
                var folders = Set<String>()
                for f in files {
                    var d = (f as NSString).deletingLastPathComponent
                    while !d.isEmpty, folders.insert(d + "/").inserted { d = (d as NSString).deletingLastPathComponent }
                }
                let all = files + folders.sorted()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.filesCache = (dir, Date(), all)
                    self.loadingFiles = false
                    self.view.updateSuggestions()
                }
            }
        }
        return filesCache?.dir == dir ? filesCache?.list ?? [] : []
    }

    // MARK: The header

    /// The branch checked out where Claude Code runs (read every few seconds while the chat shows).
    private(set) var branch: String?
    private var branchCheckedAt = Date.distantPast
    private var headerSaid = ""

    private func readBranch(_ pane: TerminalView) {
        guard Date().timeIntervalSince(branchCheckedAt) > 5, pane.remote == nil, let dir = pane.currentDirectory else { return }
        branchCheckedAt = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let out = Projects.sh("git symbolic-ref -q --short HEAD || git rev-parse -q --short HEAD", in: dir, timeout: 3).out
            let b = out.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                guard let self else { return }
                let v = b.isEmpty || b.contains("\n") ? nil : b
                if v != self.branch {
                    self.branch = v
                    self.view.header.needsDisplay = true
                    self.termHeader.needsDisplay = true
                }
            }
        }
    }

    /// Who this is, for the header: the Lead, a worker (and its branch), or Claude Code in its folder.
    var headerInfo: (lead: Bool, worker: Bool, name: String, branch: String?) {
        guard let pane else { return (false, false, agent.name, nil) }
        if let w = pane.tab?.worker { return (false, true, w.name, w.worktree?.branch ?? branch) }
        if let p = pane.tab?.group?.project, p.leadPane == pane.paneID { return (true, false, "Lead", branch) }
        let folder = pane.currentDirectory.map { ($0 as NSString).lastPathComponent } ?? ""
        return (false, false, folder.isEmpty ? agent.name : folder, branch)
    }
}

/// The Chat | Terminal switch over a pane running Claude Code (see SlidingSwitch).
final class ChatModeSwitch: SlidingSwitch {
    static let width: CGFloat = 140
    static let height: CGFloat = 26
    var chat: Bool {
        get { selected == 0 }
        set { selected = newValue ? 0 : 1 }
    }
    var onPick: ((Bool) -> Void)?

    init() {
        super.init(titles: ["Chat", "Terminal"], font: .systemFont(ofSize: 12, weight: .semibold), backed: true)
        onPickIndex = { [weak self] i in self?.onPick?(i == 0) }
        selected = 1
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// The chat's jump-to-bottom button, drawn as the terminal's (TerminalView's jump pill): the accent's circle with a white
/// arrow down, lighter while the pointer's on it.
final class ChatDownButton: NSView {
    /// The terminal's 30pt circle, and a point around it for its shadow.
    static let size: CGFloat = 32
    var onPress: () -> Void = {}
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let th = Config.shared.theme
        // Inset so the shadow has room inside the view.
        let r = bounds.insetBy(dx: 1, dy: 1)
        ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 4, color: NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.setFillColor((hovered ? th.accent.blended(withFraction: 0.18, of: .white) ?? th.accent : th.accent).cgColor)
        ctx.fillEllipse(in: r)
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(2)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let cx = r.midX, cy = r.midY
        ctx.move(to: CGPoint(x: cx, y: cy - 7)); ctx.addLine(to: CGPoint(x: cx, y: cy + 6))
        ctx.move(to: CGPoint(x: cx - 5, y: cy + 1)); ctx.addLine(to: CGPoint(x: cx, y: cy + 6)); ctx.addLine(to: CGPoint(x: cx + 5, y: cy + 1))
        ctx.strokePath()
    }
}

/// The chat: the conversation, scrolled, and the box to type in under it.
final class ChatView: NSView, NSTextViewDelegate {
    weak var controller: ChatController?
    private let scroll = NSScrollView()
    let backdrop = ChatHeaderBackdrop()
    /// Dev aid: the blurred band under the header.
    var devFade: String {
        "backdrop: \(Int(backdrop.frame.height)) image=\(backdrop.image.map { "\(Int($0.size.width))x\(Int($0.size.height))" } ?? "none")"
    }
    let canvas = ChatCanvas()
    /// Scrolled up: the terminal's jump-to-bottom button, bottom right of the conversation; a click glides to the latest.
    let downButton = ChatDownButton()
    private let inputScroll = NSScrollView()
    let input = ChatInputView()
    let bar = ChatInputBar()
    let header = ChatHeader()
    let attachments = ChatAttachments()
    /// The pictures' strip scrolls sideways when they don't all fit.
    let attachScroll = NSScrollView()
    /// How many pictures it had at the last layout: one added scrolls it to the end, to show it.
    private var attachCount = 0
    let preview = ChatImagePreview()
    let suggestions = ChatSuggestions()
    /// What waits for you, over the box (ChatNeedsYou.swift).
    let needs = ChatNeedsYou()
    /// What waits, as last given, before it's sorted by who shows.
    var asked: [ChatWorkers.Ask] = []
    /// Who the message in the box is to while only one worker's shown, and that it goes without it (ChatFocusView.swift).
    let boxPill = ChatBoxPill()
    var pillOff = false
    /// Where the chat was when it went to one worker, to come back to.
    var cameFrom: ChatPlaceKept?
    /// Esc closed the list for the word starting here; it stays closed until another word.
    private var dismissedAt: Int?
    static let headerHeight: CGFloat = 46
    private var version = -2

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.documentView = canvas
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        addSubview(scroll)
        canvas.chat = self
        input.isRichText = false
        input.allowsUndo = true
        input.drawsBackground = false
        input.font = .systemFont(ofSize: 14)
        input.textContainerInset = NSSize(width: 6, height: 9)
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.delegate = self
        input.chat = self
        // Grows with what's typed, and the box scrolls (only what's in it shows: views no longer clip what's drawn
        // past their edges by default, so a long message's lines drew up over the conversation).
        input.isVerticallyResizable = true
        input.isHorizontallyResizable = false
        input.autoresizingMask = [.width]
        input.minSize = NSSize(width: 0, height: 0)
        input.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        inputScroll.documentView = input
        inputScroll.clipsToBounds = true
        inputScroll.contentView.clipsToBounds = true
        // Scrolled (the cursor moved up past its top, a line added above): drawn again around it, as typing does;
        // what was drawn where it scrolled from stayed over the conversation until something else redrew it.
        inputScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: inputScroll.contentView, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.needsDisplay = true
            self.canvas.setNeedsDisplay(self.canvas.visibleRect)
            self.inputScroll.needsDisplay = true
        }
        inputScroll.drawsBackground = false
        inputScroll.hasVerticalScroller = true
        inputScroll.autohidesScrollers = true
        inputScroll.borderType = .noBorder
        addSubview(inputScroll)
        bar.chat = self
        addSubview(bar)
        header.chat = self
        // The header frosts what's scrolled up out of view above the conversation: the backdrop draws it there, blurred, as
        // if it went on under the header (macOS's own blur, within a window, came out a flat grey panel; and drawing the
        // conversation under the header let text AppKit had drawn ahead show there sharp as it scrolled in).
        backdrop.canvas = canvas
        canvas.backdrop = backdrop
        addSubview(backdrop)
        addSubview(header)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            self?.canvas.scrolled()
            self?.showDownButton()
        }
        downButton.onPress = { [weak self] in self?.glideToBottom() }
        downButton.isHidden = true
        addSubview(downButton)
        needs.chat = self
        needs.isHidden = true
        addSubview(needs)
        boxPill.chat = self
        boxPill.isHidden = true
        input.addSubview(boxPill)
        attachments.chat = self
        attachScroll.documentView = attachments
        attachScroll.drawsBackground = false
        attachScroll.hasHorizontalScroller = true
        attachScroll.hasVerticalScroller = false
        attachScroll.autohidesScrollers = true
        attachScroll.scrollerStyle = .overlay
        attachScroll.horizontalScrollElasticity = .allowed
        attachScroll.verticalScrollElasticity = .none
        attachScroll.borderType = .noBorder
        attachScroll.clipsToBounds = true
        attachScroll.isHidden = true
        // Scrolled: the preview stays over its picture.
        attachScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: attachScroll.contentView, queue: .main) { [weak self] _ in
            guard let self, !self.preview.isHidden else { return }
            self.placePreview()
        }
        addSubview(attachScroll)
        preview.chat = self
        preview.isHidden = true
        addSubview(preview)
        suggestions.chat = self
        suggestions.isHidden = true
        addSubview(suggestions)
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The preview of a picture in the box's strip, over its thumbnail (as far as the strip shows it).
    func placePreview() {
        let strip = attachScroll.frame
        let thumb = preview.index.flatMap { attachments.thumbRect($0) }.map { convert($0, from: attachments) }
        preview.place(above: strip, thumb: thumb, in: bounds)
    }

    func applyTheme() {
        let th = Config.shared.theme
        input.textColor = th.foreground
        input.insertionPointColor = th.foreground
        canvas.forgetThreads()
        styleImageTokens()
        needsDisplay = true
        canvas.needsDisplay = true
        header.needsDisplay = true
        bar.needsDisplay = true
        suggestions.needsDisplay = true
        needs.needsDisplay = true
        boxPill.needsDisplay = true
    }

    private var inputHeight: CGFloat {
        guard let lm = input.layoutManager, let tc = input.textContainer else { return 40 }
        lm.ensureLayout(for: tc)
        return min(180, max(42, lm.usedRect(for: tc).height + 18))
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 14
        let w = bounds.width - pad * 2
        let x = ((bounds.width - w) / 2).rounded()
        placePill()
        let ih = inputHeight
        let barH: CGFloat = 40
        // Pictures going with the message, in a strip at the top of the box (pushing the conversation up), one row that
        // scrolls sideways when they don't fit.
        let count = controller?.images.count ?? 0
        let stripH: CGFloat = count == 0 ? 0 : attachments.pictureHeight + 12
        let box = NSRect(x: x, y: bounds.height - ih - barH - stripH - pad, width: w, height: ih + barH + stripH)
        attachScroll.isHidden = stripH == 0
        attachScroll.frame = NSRect(x: box.minX + 8, y: box.minY + 6, width: box.width - 16, height: max(0, stripH - 6))
        let visibleW = attachScroll.contentSize.width
        attachments.frame = NSRect(x: 0, y: 0, width: max(visibleW, attachments.contentWidth), height: max(0, stripH - 6))
        let clip = attachScroll.contentView
        let most = max(0, attachments.frame.width - visibleW)
        if count > attachCount, count > 0 {
            // One added: scrolled to the end, where it is.
            clip.scroll(to: NSPoint(x: most, y: 0))
        } else if clip.bounds.minX > most {
            // One removed: still within the row.
            clip.scroll(to: NSPoint(x: most, y: 0))
        }
        attachScroll.reflectScrolledClipView(clip)
        attachCount = count
        inputScroll.frame = NSRect(x: box.minX + 8, y: box.minY + stripH, width: box.width - 16, height: ih)
        placePreview()
        let sh = suggestions.screenMenu.map { suggestions.menuHeight($0) } ?? (suggestions.loading != nil ? 40 : CGFloat(min(suggestions.items.count, ChatSuggestions.maxRows)) * ChatSuggestions.rowH + 10)
        suggestions.frame = NSRect(x: box.minX, y: box.minY - sh - 6, width: min(box.width, suggestions.screenMenu == nil ? 620 : 680), height: sh)
        bar.frame = NSRect(x: box.minX + 6, y: box.maxY - barH, width: box.width - 12, height: barH - 4)
        input.frame.size.width = inputScroll.contentSize.width
        input.textContainer?.containerSize = NSSize(width: inputScroll.contentSize.width, height: .greatestFiniteMagnitude)
        input.textContainer?.widthTracksTextView = true
        placePill()
        // The box's height just changed with what's typed: the line being written stays in view.
        if window?.firstResponder === input { input.scrollRangeToVisible(input.selectedRange()) }
        let atBottom = canvas.isNearBottom
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.headerHeight)
        // "Needs you" is over the box, and the conversation ends over that.
        let needsH = needs.isHidden ? 0 : needs.height(in: box.minY - Self.headerHeight)
        needs.frame = NSRect(x: box.minX, y: box.minY - 8 - needsH, width: box.width, height: needsH)
        let foot = needs.isHidden ? box.minY : needs.frame.minY
        // Under the header: what's scrolled up out of view shows in the header, blurred (the backdrop), never itself.
        scroll.frame = NSRect(x: 0, y: Self.headerHeight, width: bounds.width, height: max(0, foot - 8 - Self.headerHeight))
        backdrop.frame = header.frame
        // While a sidebar slides, the conversation (Markdown, code, pictures: ~9ms to lay out a long one) is laid out
        // again only every 48pt of width, not every frame, and exactly once the slide ends; in between it's clipped or
        // a little short of the edge. Laid out each frame, it dropped most of the slide's frames.
        let size = ChatDownButton.size
        downButton.frame = NSRect(x: scroll.frame.maxX - size - 22, y: scroll.frame.maxY - size - 12, width: size, height: size)
        let target = scroll.contentSize.width
        if needs.gliding, canvas.frame.width == target, canvas.frame.height > scroll.frame.height + 300 {
            // "Needs you" sliding open or shut: only how much of the conversation shows changes, so a long one isn't laid out
            // again for each frame; its end stays in view.
            if atBottom { scroll.contentView.scroll(to: NSPoint(x: 0, y: canvas.frame.height - scroll.contentSize.height)) }
        } else if !TerminalView.holdingPTYSize || canvas.frame.width == 0 || abs(target - canvas.frame.width) >= 48 {
            canvas.frame.size.width = target
            canvas.resize(stickToBottom: atBottom)
        }
        showDownButton()
    }

    /// The down button shows while the conversation is scrolled up from its latest lines (as the terminal's does).
    func showDownButton() {
        let doc = canvas.frame.height, clip = scroll.contentView.bounds
        let hide = doc <= clip.height || clip.maxY >= doc - 40
        if downButton.isHidden != hide { downButton.isHidden = hide }
    }

    /// Glides to the latest of the conversation.
    func glideToBottom() {
        let clip = scroll.contentView
        let y = max(0, canvas.frame.height - clip.bounds.height)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            clip.animator().setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: y))
        } completionHandler: { [weak self] in
            guard let self else { return }
            self.scroll.reflectScrolledClipView(clip)
            self.showDownButton()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let th = Config.shared.theme
        // The box to type in.
        let top = attachScroll.isHidden ? inputScroll.frame.minY : attachScroll.frame.minY - 6
        let box = NSRect(x: inputScroll.frame.minX - 8, y: top, width: inputScroll.frame.width + 16, height: bar.frame.maxY + 4 - top)
        let path = NSBezierPath(roundedRect: box, xRadius: 14, yRadius: 14)
        (th.isDark ? NSColor.black.withAlphaComponent(0.28) : th.foreground.withAlphaComponent(0.04)).setFill()
        path.fill()
        th.foreground.withAlphaComponent(window?.firstResponder === input ? 0.24 : 0.12).setStroke()
        path.lineWidth = 1
        path.stroke()
        if input.string.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: th.dimText]
            let at = NSPoint(x: inputScroll.frame.minX + 11 + (boxPill.isHidden ? 0 : boxPill.frame.width + 7), y: inputScroll.frame.minY + 10)
            if boxPill.isHidden { (placeholder as NSString).draw(at: at, withAttributes: attrs) } else {
                // Beside the pill, it's cut short where the box ends.
                let a = attrs.merging([.paragraphStyle: PageCanvas.para()]) { $1 }
                (placeholder as NSString).draw(in: NSRect(x: at.x, y: at.y, width: max(0, inputScroll.frame.maxX - 6 - at.x), height: 20), withAttributes: a)
            }
        }
    }

    /// The box's hint, for what's going on: a worker's pane, Claude busy, a plan to answer.
    var placeholder: String {
        if let w = controller?.paneIsWorker { return "Message \(w) directly (usually you'd ask the Lead)…" }
        if canvas.side != nil { return "Ask another side question, or Esc to go back to the conversation" }
        if suggestions.screenMenu != nil { return "↑ ↓ to move, Return to pick, Esc to close Claude Code's menu" }
        let name = controller?.agentName ?? "Claude"
        if canvas.busy != nil {
            if controller?.isCodex == true { return "Add to what Codex is doing…" }
            if controller?.isAgy == true { return canvas.waiting.isEmpty ? "Queue a message for when Antigravity stops…" : "Press ↑ to edit queued messages" }
            return canvas.waiting.isEmpty ? "Queue a message for when Claude stops…" : "Press ↑ to edit queued messages"
        }
        if canvas.awaitingPlan { return "Or reply: \"go\", \"keep it all here\"…" }
        return boxPill.isHidden ? "Message \(name)…" : ChatFocus.placeholder
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        updateSuggestions()
        // The cursor stays in view as it moves (↑ to a line scrolled out of the box above).
        input.scrollRangeToVisible(input.selectedRange())
    }

    /// The "/" or "@" list for the word at the cursor, or none.
    func updateSuggestions() {
        let sel = input.selectedRange()
        var items: [ChatComplete.Suggestion] = []
        var range: (Int, Int)?
        if sel.length == 0, let c = controller, let t = ChatComplete.token(input.string, cursor: sel.location), dismissedAt != t.start {
            range = (t.start, t.end)
            if t.kind == "/" {
                items = ChatComplete.commands(t.query, all: c.commandList)
            } else {
                items = ChatComplete.files(t.query, in: c.fileList()).map { ChatComplete.Suggestion(insert: "@" + $0, label: $0, detail: "") }
            }
        } else if ChatComplete.token(input.string, cursor: sel.location)?.start != dismissedAt {
            dismissedAt = nil
        }
        if items.map(\.insert) != suggestions.items.map(\.insert) { suggestions.selected = 0; suggestions.top = 0 }
        suggestions.items = items
        suggestions.range = range
        suggestions.isHidden = items.isEmpty && suggestions.screenMenu == nil && suggestions.loading == nil
        suggestions.needsDisplay = true
        needsLayout = true
    }

    /// The list's pick in place of the word being typed. A command with nothing else written runs at once (Return,
    /// Tab or a click), opening what it opens (a menu shows over the box); a file just goes in.
    func acceptSuggestion(_ i: Int) {
        guard suggestions.items.indices.contains(i), let r = suggestions.range else { return }
        let pick = suggestions.items[i].insert
        input.insertText(pick + " ", replacementRange: NSRange(location: r.0, length: r.1 - r.0))
        suggestions.items = []
        suggestions.isHidden = true
        controller?.focusInput()
        if pick.hasPrefix("/"), input.string.trimmingCharacters(in: .whitespaces) == pick, controller?.images.isEmpty ?? true { submit() }
    }

    /// Keys for the list while it's open: ↑ ↓ move, ⏎ or ⇥ takes the pick, Esc closes it.
    func suggestionKey(_ e: NSEvent) -> Bool {
        guard !suggestions.isHidden, !suggestions.items.isEmpty else { return false }
        switch e.keyCode {
        case 125: suggestions.select((suggestions.selected + 1) % suggestions.items.count)
        case 126: suggestions.select((suggestions.selected + suggestions.items.count - 1) % suggestions.items.count)
        case 36, 76, 48: acceptSuggestion(suggestions.selected)
        case 53:
            dismissedAt = suggestions.range?.0
            suggestions.isHidden = true
        default: return false
        }
        suggestions.needsDisplay = true
        return true
    }

    func textDidChange(_ notification: Notification) {
        controller?.syncImagesWithText()
        styleImageTokens()
        updateSuggestions()
        needsLayout = true
        needsDisplay = true
        bar.needsDisplay = true
    }

    /// Each picture's "[Image #N]" in the box as a chip: on a tint, in the accent.
    func styleImageTokens() {
        guard let ts = input.textStorage, let c = controller else { return }
        let all = NSRange(location: 0, length: ts.length)
        let th = Config.shared.theme
        ts.beginEditing()
        ts.removeAttribute(.backgroundColor, range: all)
        ts.addAttribute(.foregroundColor, value: th.foreground, range: all)
        styleQuotes(ts)
        // A worker's name it opens with ("fix-login: …"), which shows as its pill once it's sent.
        if let to = ChatFocus.address(ts.string, names: canvas.look.names), let c = canvas.look.colors[to.name]?.text {
            ts.addAttribute(.foregroundColor, value: c, range: NSRange(location: 0, length: (to.name as NSString).length + 1))
        }
        let s = ts.string as NSString
        for p in c.images {
            guard let t = c.token(for: p) else { continue }
            let r = s.range(of: t)
            if r.location != NSNotFound {
                ts.addAttribute(.backgroundColor, value: th.accent.withAlphaComponent(th.isDark ? 0.28 : 0.18), range: r)
                ts.addAttribute(.foregroundColor, value: th.isDark ? th.accent.mix(.white, 0.35) : th.accent.mix(.black, 0.25), range: r)
            }
        }
        ts.endEditing()
        // What's typed next is plain, not the chip's.
        input.typingAttributes = [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: th.foreground]
    }

    /// The "[Image #N]" ending just before `location`, if one of the pictures' (⌫ there takes it all).
    func imageToken(endingAt location: Int) -> NSRange? {
        guard let c = controller else { return nil }
        let s = input.string as NSString
        for p in c.images {
            guard let t = c.token(for: p) else { continue }
            let r = s.range(of: t)
            if r.location != NSNotFound, r.location + r.length == location { return r }
        }
        return nil
    }

    /// @mentions put in where the cursor is, with a space around them.
    func insertMention(_ s: String) {
        let r = input.selectedRange()
        let before = r.location > 0 ? (input.string as NSString).substring(with: NSRange(location: r.location - 1, length: 1)) : " "
        input.insertText((before == " " || before == "\n" ? "" : " ") + s + " ", replacementRange: r)
        controller?.focusInput()
    }

    func textDidBeginEditing(_ notification: Notification) { needsDisplay = true }
    func textDidEndEditing(_ notification: Notification) { needsDisplay = true }

    func setQueued(_ q: [String]) {
        guard q != canvas.queued else { return }
        let atBottom = canvas.isNearBottom
        canvas.queued = q
        canvas.resize(stickToBottom: atBottom)
        needsDisplay = true
    }

    /// When the busy line was kept on past Claude's stopping, waiting for its reply.
    private var lingering: Date?
    /// Stopped with Esc: the busy line isn't kept on, until Claude's working again.
    private var stoppedByUser = false

    func stopped() {
        stoppedByUser = true
        lingering = nil
        if canvas.busy != nil {
            canvas.busy = nil
            canvas.resize(stickToBottom: canvas.isNearBottom)
            needsDisplay = true
        }
    }

    /// Claude's last word isn't in yet: the conversation ends with your message, a notice, or tool calls.
    private var awaitingReply: Bool {
        switch canvas.items.last?.kind {
        case .assistant?, .plan?, .notice?, nil: return false
        default: return true
        }
    }

    /// The conversation as read, and whose each part of it is when that's been read again.
    func setItems(_ items: [ChatItem], version v: Int, threads: ChatWorkerReader.Result?, keepingSent: Bool = false) {
        let was = canvas.threads
        if let threads, threads != was {
            canvas.threads = threads
            if let f = canvas.focus, threads.colors[f] == nil { endFocus() }
            header.needsDisplay = true
            boxPill.needsDisplay = true
            if threads.colors != was.colors, !input.quotes.isEmpty { styleImageTokens() }
        }
        guard v != version else {
            // The same messages, with other names, colors or turns.
            if let threads, threads.colors != was.colors || threads.gone != was.gone || threads.turns != was.turns { canvas.resize(stickToBottom: canvas.isNearBottom) }
            return
        }
        version = v
        defer {
            // The reply's come: the busy line kept for it goes.
            if lingering != nil, !awaitingReply {
                lingering = nil
                canvas.busy = nil
                canvas.resize(stickToBottom: canvas.isNearBottom)
            }
        }
        if v < 0 { if !keepingSent { canvas.pending = [] }; canvas.queued = []; endFocus() }
        let atBottom = canvas.isNearBottom
        canvas.items = items
        canvas.resize(stickToBottom: atBottom || v < 0)
        needsDisplay = true
    }

    /// The question on the terminal, if Claude Code's asking one, and what it's doing.
    func refreshQuestion(_ pane: TerminalView) {
        let status = pane.agent?.status
        var question: ChatAsk.Question?
        let codex = controller?.isCodex == true, agy = controller?.isAgy == true
        let side = codex || agy ? nil : sideQuestion(pane)
        // A menu Claude Code shows (/model, /mcp, /agents…) opened from the box: over the box, to pick from.
        var onScreen: ChatLog.ScreenMenu?
        if agy {
            let t = pane.terminal, rows = (0..<t.rows).map { t.screen[$0].text() }
            if status == .waiting { question = AgyScreen.question(rows) ?? ChatAsk.Question(kind: .other, title: "", options: []) }
            if question == nil, suggestions.loading == nil { controller?.menuCommand = nil }
            setQueued(AgyScreen.queued(rows))
        } else if codex {
            let t = pane.terminal, rows = (0..<t.rows).map { t.screen[$0].text() }
            if controller?.pickingModel == true {
                // The live picker is anchored to the model button.
            } else if let q = CodexScreen.question(rows) {
                question = q
            } else if let page = CodexScreen.page(rows) {
                question = page
            } else if status == .waiting || status != .working && t.codexInputRows() == nil && controller?.menuCommand != nil {
                // A page of its own, or a menu that can't be read: to see to in the terminal.
                question = ChatAsk.Question(kind: .other, title: "", options: [])
            }
            if question == nil, suggestions.loading == nil { controller?.menuCommand = nil }
        } else if status != .working, side == nil {
            // The whole screen: on a fresh one Claude Code draws near the top, not the foot.
            let rows = (0..<pane.terminal.rows).map { pane.terminal.screen[$0].text() }
            // A "/" command sent from here opens what follows it, until Claude Code's prompt is back.
            if controller?.menuCommand != nil, ChatLog.hasPrompt(rows), !(suggestions.loading != nil) { controller?.menuCommand = nil }
            switch ChatAsk.read(rows, waiting: status == .waiting, fromCommand: controller?.menuCommand != nil) {
            case .question(let q)?: question = q
            case .menu(let m)?: onScreen = m
            case nil:
                if status == .waiting {
                    // No menu to read: what's on screen above the cursor, so it's clear what it's waiting for.
                    let t = pane.terminal
                    let near = (max(0, t.cursorY - 8)...min(t.rows - 1, t.cursorY + 2)).map { t.screen[$0].text().trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty && !$0.allSatisfy { "─│╭╮╰╯ ".contains($0) } }
                    question = ChatAsk.Question(kind: .other, title: "", options: [], text: Array(near.suffix(6)))
                }
            }
        }
        var busy: String?
        if status == .working {
            // Its busy line is just above its input box, where the cursor is.
            let t = pane.terminal
            let rows = (max(0, t.cursorY - (codex ? 30 : 10))..<min(t.rows, t.cursorY + 2)).map { t.screen[$0].text().trimmingCharacters(in: .whitespaces) }
            busy = codex ? CodexScreen.busy(rows) ?? "Working…" : agy ? AgyScreen.busy(rows) ?? "Working…" : rows.last { $0.contains("esc to interrupt") || ($0.contains("…") && $0.contains("(")) }.map(ChatCards.busy) ?? "Working…"
            if controller?.stopping != nil { busy = "Stopping…" }
        }
        // Done working before its reply is in the transcript (written a moment later): the busy line stays until
        // the reply comes (setItems), so there's no gap with nothing going on.
        if status == .working, controller?.stopping == nil { stoppedByUser = false }
        if busy == nil, question == nil, let was = canvas.busy, awaitingReply, !stoppedByUser {
            if lingering == nil { lingering = Date() }
            if let l = lingering, Date().timeIntervalSince(l) < 20 { busy = was } else { lingering = nil }
        } else if busy != nil {
            lingering = nil
        }
        if onScreen != suggestions.screenMenu {
            suggestions.screenMenu = onScreen
            suggestions.isHidden = onScreen == nil && suggestions.items.isEmpty && suggestions.loading == nil
            suggestions.needsDisplay = true
            needsLayout = true
            needsDisplay = true
        }
        if question != canvas.question || busy != canvas.busy || side != canvas.side {
            // A new question comes into view, and so does a side question's answer.
            let atBottom = canvas.isNearBottom || (question != nil && canvas.question == nil) || (side != nil && canvas.side == nil)
            // A side question's answer, come whole: from its top, when it's longer than the view.
            let answered = atBottom && side != nil && side?.loading == false && side?.exchanges.last?.asking == false
                && (canvas.side?.loading == true || canvas.side?.exchanges.last?.asking != false)
            canvas.side = side
            canvas.question = question
            canvas.busy = busy
            canvas.resize(stickToBottom: atBottom)
            if answered {
                canvas.display()
                canvas.showSideTop()
            }
            needsDisplay = true
            bar.needsDisplay = true
        }
    }

    /// The side question's panel as it's read (sideQuestion).
    var sideReading: SideReading?

    /// The box's text with its pictures, as pieces to paste: each picture where its "[Image #N]" is (those without
    /// one first), the text between them.
    func pieces(_ text: String, images: [String]) -> [ChatController.Part] {
        guard let c = controller else { return [.text(text)] }
        var parts: [ChatController.Part] = []
        var placed: [(range: Range<String.Index>, path: String)] = []
        for p in images {
            if let t = c.token(for: p), let r = text.range(of: t) { placed.append((r, p)) } else { parts.append(.image(p)) }
        }
        var at = text.startIndex
        for (r, p) in placed.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            parts.append(.text(String(text[at..<r.lowerBound])))
            parts.append(.image(p))
            at = r.upperBound
        }
        parts.append(.text(String(text[at...])))
        return parts
    }

    /// What's in the box, as pieces for Claude Code's box (none when it's empty).
    func draftParts() -> [ChatController.Part] {
        let text = input.string
        let images = (controller?.images ?? []).filter { ChatInputBar.thumbnail($0) != nil }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty else { return [] }
        return images.isEmpty ? [.text(text)] : pieces(text, images: images)
    }

    /// Return in the box: the message goes to Claude Code.
    func submit() {
        let own = input.string.trimmingCharacters(in: .whitespacesAndNewlines)
        // To the worker whose pill's in the box.
        let typed = pillWorker.map { ChatFocus.addressed(own, to: $0, names: canvas.look.names) } ?? own
        var text = typed
        let images = (controller?.images ?? []).filter { ChatInputBar.thumbnail($0) != nil }
        guard !text.isEmpty || !images.isEmpty else { return }
        // A side question's panel is up, and what's typed goes to it: another for it, not a message.
        if canvas.side != nil {
            guard !own.isEmpty, controller?.askAside(own) == true else { return NSSound.beep() }
            input.string = ""
            needsLayout = true
            return
        }
        if controller?.resumeCodexInput(submit: true) == true { return }
        // The pictures, each pasted on its own where its "[Image #N]" is (those without one first), the text around them.
        var parts: [ChatController.Part] = []
        if !images.isEmpty {
            parts = pieces(text, images: images)
            text = parts.map { if case .image(let p) = $0 { return TerminalView.shellEscaped(p) } else if case .text(let s) = $0 { return s } else { return "" } }.joined()
        }
        let numbered = images.compactMap { p in controller?.imageNumbers[p].map { (path: p, n: $0) } }
        guard (parts.isEmpty ? controller?.send(own, as: text) : controller?.send(parts: parts)) == true else {
            NSSound.beep()
            return
        }
        controller?.images = []
        input.string = ""
        pillOff = false
        historyIndex = nil
        needsLayout = true
        needsDisplay = true
        // An answer to the question on screen: no message of its own to wait for.
        if controller?.sentAsAnswer == true {
            canvas.resize(stickToBottom: true)
            return
        }
        // Greyed until Claude Code takes it (queued while it works), sliding up from the box.
        // Sent again after being taken back to edit: into its greyed bubble, in place; else a new greyed one.
        let shown = typed.isEmpty ? text : typed
        if !shown.hasPrefix("/") {
            controller?.lastSent = (shown, numbered, Date())
        }
        let pics = images.compactMap { NSImage(contentsOfFile: $0) }
        if !pics.isEmpty { canvas.pendingPictures[shown] = pics }
        // A command ("/mcp") isn't a message: nothing greyed waits for it; what it opens is looked for at once.
        if shown.hasPrefix("/"), !shown.contains("\n") {
            controller?.watchForMenu(command: shown)
        } else if canvas.editingID != nil { canvas.resending = shown } else { canvas.addPending(shown) }
        canvas.resize(stickToBottom: true)
    }

    // MARK: History

    /// Where ↑ has got to among what was sent (nil: the text being written), and that text, kept.
    private var historyIndex: Int?
    private var draft = ""
    private var draftPillOff = false
    private var draftImages: [(path: String, n: Int)] = []

    /// ↑ on the first line, ↓ on the last: the messages sent before, as a shell's history.
    func historyKey(up: Bool) -> Bool {
        let text = input.string as NSString
        let sel = input.selectedRange()
        if up, text.substring(to: sel.location).contains("\n") { return false }
        if !up, text.substring(from: min(text.length, sel.location + sel.length)).contains("\n") { return false }
        if up, input.string.isEmpty, historyIndex == nil, canvas.busy != nil, !canvas.waiting.isEmpty, let c = controller, !c.isCodex {
            c.pullQueued()
            return true
        }
        var history: [String] = []
        var ids: [String?] = []
        for item in canvas.items { if case .user(let t) = item.kind, history.last != t { history.append(t); ids.append(item.id) } }
        for p in canvas.pending where history.last != p.text { history.append(p.text); ids.append(nil) }
        guard !history.isEmpty else { return false }
        defer {
            // The pictures of the message shown, as Claude Code's ↑ brings them back; the draft's own again after.
            if let c = controller {
                if let i = historyIndex, ids.indices.contains(i), let id = ids[i] {
                    c.restoreImages(canvas.savedPictures(for: id, text: history[i]))
                } else if historyIndex == nil {
                    c.restoreImages(draftImages)
                } else {
                    c.restoreImages([])
                }
                styleImageTokens()
            }
        }
        var i: Int
        if up {
            if historyIndex == nil {
                draft = input.string
                draftPillOff = pillOff
                draftImages = (controller?.images ?? []).compactMap { p in controller?.imageNumbers[p].map { (p, $0) } }
            }
            i = (historyIndex ?? history.count) - 1
            guard i >= 0 else { return true }
        } else {
            guard let at = historyIndex else { return false }
            i = at + 1
        }
        let s: String
        if i >= history.count {
            s = draft
            pillOff = draftPillOff
            historyIndex = nil
        } else {
            s = boxed(history[i])
            historyIndex = i
        }
        input.string = s
        input.setSelectedRange(NSRange(location: (s as NSString).length, length: 0))
        input.scrollRangeToVisible(input.selectedRange())
        needsLayout = true
        needsDisplay = true
        bar.needsDisplay = true
        return true
    }
}

/// The box to type in: Return sends, ⇧Return is a new line, Esc stops Claude.
final class ChatInputView: NSTextView {
    weak var chat: ChatView?
    /// The quotes in it, each with its bar's color (ChatReply.swift).
    var quotes: [(range: NSRange, bar: NSColor)] = []

    override func draw(_ dirtyRect: NSRect) {
        drawQuotes()
        super.draw(dirtyRect)
    }

    /// Focused, it hears every move of the mouse in the window, and would set its I-beam over whatever's there (the status
    /// bar's hand flickered with it).
    override func mouseMoved(with e: NSEvent) { if isUnderPointer(e) { super.mouseMoved(with: e) } }
    override func cursorUpdate(with e: NSEvent) { if isUnderPointer(e) { super.cursorUpdate(with: e) } }

    override func keyDown(with e: NSEvent) {
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if e.keyCode == 53, mods.isEmpty, !hasMarkedText(), let chat, chat.preview.isHidden,
           let c = chat.controller, c.isCodex {
            c.cancelDeferredSubmit()
            if c.takeBackUnsent() { return }
        }
        // A Codex choice card follows the terminal selection. Escape goes
        // back one level, including from /status. It mustn't stop a task.
        if let chat, let c = chat.controller, c.isCodex, let q = chat.canvas.question,
           chat.preview.isHidden, !hasMarkedText(), mods.intersection([.shift, .command, .option, .control]).isEmpty {
            if e.keyCode == 53 { return c.menuKey("\u{1b}") }
            if string.isEmpty, q.kind == .choice, !q.options.isEmpty,
               [36, 76, 125, 126].contains(e.keyCode) {
                guard let pane = c.pane, chat.canvas.answering == nil,
                      let live = CodexScreen.question(pane.terminal.screen.map { $0.text() }),
                      live.kind == .choice, live.title == q.title, live.options.map(\.label) == q.options.map(\.label)
                else { return c.refreshSoon() }
                switch e.keyCode {
                case 126: return c.menuKey("\u{1b}[A")
                case 125: return c.menuKey("\u{1b}[B")
                case 36, 76: return c.menuKey("\r")
                default: break
                }
            }
        }
        // Claude Code's menu showing: its keys go to it (Esc whatever's typed; the rest with nothing typed).
        if mods.intersection([.shift, .command, .option, .control]).isEmpty, chat?.suggestions.screenMenu != nil, let c = chat?.controller {
            let empty = string.isEmpty
            switch e.keyCode {
            case 126 where empty: return c.menuKey("\u{1b}[A")
            case 125 where empty: return c.menuKey("\u{1b}[B")
            case 36 where empty, 76 where empty: return c.menuKey("\r")
            case 53: return c.menuKey("\u{1b}")
            default: break
            }
        }
        // ⌃R with text picked in the conversation: Reply to it, as its button does.
        if chat?.canvas.replyKey(e) == true { return }
        // Side questions: ← and → in an empty box go between them.
        if mods.intersection([.shift, .command, .option, .control]).isEmpty, string.isEmpty, e.keyCode == 123 || e.keyCode == 124,
           chat?.canvas.side != nil, chat?.pageSide(e.keyCode == 123 ? -1 : 1) == true { return }
        // Claude's question in the conversation: its option's number, typed in an empty box, answers it.
        if mods.intersection([.shift, .command, .option, .control]).isEmpty, string.isEmpty, let c = chat?.controller,
           let key = e.charactersIgnoringModifiers, key.count == 1, Int(key) != nil,
           chat?.canvas.question?.options.contains(where: { $0.key == key }) == true, chat?.canvas.answering == nil {
            c.answer(key)
            return
        }
        if mods.intersection([.shift, .command, .option, .control]).isEmpty, chat?.suggestionKey(e) == true { return }
        if e.keyCode == 126 || e.keyCode == 125, mods.intersection([.shift, .command, .option, .control]).isEmpty,
           chat?.historyKey(up: e.keyCode == 126) == true { return }
        if e.keyCode == 36 || e.keyCode == 76, !mods.contains(.shift), !mods.contains(.option), !hasMarkedText() {
            chat?.submit()
            return
        }
        if e.keyCode == 53, mods.isEmpty {
            // A picture's preview open: Esc closes it, and stops nothing.
            if let p = chat?.preview, !p.isHidden { return p.close() }
            chat?.controller?.interrupt()
            return
        }
        super.keyDown(with: e)
    }

    /// A click in the box closes a picture's preview, and lets go of the prompt picked in the conversation.
    override func mouseDown(with e: NSEvent) {
        if let p = chat?.preview, !p.isHidden { p.close() }
        chat?.canvas.selectTurn(nil)
        super.mouseDown(with: e)
    }

    /// ⌫ just after a picture's "[Image #N]" takes the whole of it (and the picture), as Claude Code's box does.
    override func deleteBackward(_ sender: Any?) {
        let sel = selectedRange()
        if sel.length == 0, let r = chat?.imageToken(endingAt: sel.location) {
            setSelectedRange(r)
        }
        super.deleteBackward(sender)
    }

    override func becomeFirstResponder() -> Bool {
        chat?.needsDisplay = true
        return super.becomeFirstResponder()
    }

    /// ⌘V with a picture (or files from Finder) on the clipboard attaches it; text pastes as text.
    override func paste(_ sender: Any?) {
        let pb = NSPasteboard.general
        let hasFiles = pb.availableType(from: [.fileURL]) != nil
        if (hasFiles || pb.string(forType: .string) == nil), chat?.controller?.attachFromClipboard() == true { return }
        super.paste(sender)
    }

    /// A plain-text view turns Paste off when the clipboard holds only a picture; here it attaches it.
    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(paste(_:)), chat?.controller?.clipboardHasAttachment == true { return true }
        return super.validateMenuItem(item)
    }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == .png || type == .tiff, chat?.controller?.attachFromClipboard() == true { return true }
        return super.readSelection(from: pboard, type: type)
    }
}

/// The conversation, drawn.
final class ChatCanvas: PageCanvas {
    override init(frame: NSRect) {
        super.init(frame: frame)
        // The I-beam over text (it can be selected), the hand over what can be clicked.
        usesCursorRects = true
    }

    required init?(coder: NSCoder) { fatalError() }

    weak var chat: ChatView?
    /// Claude's color (its mark here, as on the rail and the tabs).
    static let claude = NSColor(srgbRed: 0.91, green: 0.53, blue: 0.35, alpha: 1)
    /// Claude's text, tool lines and cards start this far in, past its mark.
    static let indent: CGFloat = 26
    var items: [ChatItem] = [] { didSet { focusRows = nil; noteArrivals(oldValue) } }
    /// Sent from here but not yet in the transcript: shown greyed (queued while Claude works), as the terminal does.
    var pending: [(text: String, at: Date)] = [] { didSet { needsDisplay = true } }
    /// Your messages taken back to edit (Esc before Claude answered): greyed where they are; and those the next
    /// message replaced, not shown. What's been sent again in their place, until Claude Code has it.
    /// Taken back here (Esc, its text back in the box), and by Claude Code (stopped before it answered, in the
    /// transcript). Only your latest message can be: one with a later message after it was replaced by it, not shown.
    var takenBackIDs = Set<String>() { didSet { focusRows = nil; needsDisplay = true } }
    var logWithdrawn = Set<String>() { didSet { if logWithdrawn != oldValue { focusRows = nil; needsDisplay = true } } }
    /// Your latest message, when it's been taken back to edit (greyed where it is).
    var editingID: String? { editingID(in: items) }
    private func editingID(in list: [ChatItem]) -> String? {
        if takenBackIDs.isEmpty, logWithdrawn.isEmpty { return nil }
        guard let last = list.last(where: { if case .user = $0.kind { return true } else { return false } }) else { return nil }
        return takenBackIDs.contains(last.id) || logWithdrawn.contains(last.id) ? last.id : nil
    }
    /// Taken back and then replaced by a later message of yours: not shown.
    func isReplaced(_ id: String) -> Bool { (takenBackIDs.contains(id) || logWithdrawn.contains(id)) && id != lastUserID }
    private var lastUserID: String? { items.last { if case .user = $0.kind { return true } else { return false } }?.id }
    var resending: String? { didSet { needsDisplay = true } }

    /// What Claude Code put back in its box: your latest message saying it, greyed while it's edited.
    func takenBack(_ text: String) {
        guard let item = items.last(where: { if case .user(let t) = $0.kind { return ChatLog.sameMessage(t, text) } else { return false } }) else { return }
        takenBackIDs.insert(item.id)
        resize(stickToBottom: isNearBottom)
    }
    /// The pictures sent with your messages (by item id), from the transcript; drawn in their bubbles.
    var sentImages: [String: [Data]] = [:] { didSet { drawn = [:]; needsDisplay = true } }
    /// What Claude Code kept when it compacted the conversation, by its notice's id (ChatLog.summaries).
    var summaries: [String: String] = [:] { didSet { drawn = [:]; needsDisplay = true } }
    private var decodedImages: [String: [NSImage]] = [:]

    /// A message's pictures as files (in the temporary folder), each with the number its "[Image #N]" has in `text`.
    func savedPictures(for id: String, text: String) -> [(path: String, n: Int)] {
        guard let data = sentImages[id], !data.isEmpty else { return [] }
        let numbers = (try? NSRegularExpression(pattern: #"\[Image #(\d+)\]"#)).map { re in
            re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range(at: 1), in: text).flatMap { Int(text[$0]) } }
        } ?? []
        return data.enumerated().compactMap { i, d in
            let ext = d.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "png" : d.starts(with: [0xFF, 0xD8]) ? "jpg" : "png"
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("solanum-chat-\(id.prefix(36))-\(i).\(ext)")
            if !FileManager.default.fileExists(atPath: url.path) { try? d.write(to: url) }
            return (url.path, i < numbers.count ? numbers[i] : (numbers.max() ?? 0) + i + 1)
        }
    }
    private func pictures(_ id: String) -> [NSImage] {
        if let d = decodedImages[id] { return d }
        let list = (sentImages[id] ?? []).compactMap { NSImage(data: $0) }.filter { $0.size.width > 0 && $0.size.height > 0 }
        if !list.isEmpty { decodedImages[id] = list }
        return list
    }

    /// Messages in Claude Code's queue (sent here or typed in its box) while it works, from its transcript.
    var queued: [String] = [] { didSet { if queued != oldValue { pulled = false; needsDisplay = true } } }
    /// Taken back to edit (↑): not shown, until the queue changes.
    var pulled = false { didSet { needsDisplay = true } }
    /// What's waiting to be sent, oldest first: the queue (while Claude works), then what's been sent from here and
    /// isn't in it yet.
    /// What's waiting under the busy line: Claude Code's queue, and what was sent here while it worked.
    var queuedNow: [(text: String, at: Date?)] {
        let sending = Set(sendingNow.map(\.text))
        return waiting.filter { !sending.contains($0.text) }
    }
    var waiting: [(text: String, at: Date?)] {
        var q: [(text: String, at: Date?)] = busy != nil && !pulled ? queued.map { ($0, nil) } : []
        for p in pending {
            // Claude Code's copy of one sent from here (its pictures numbered its own way): shown as it was typed.
            if let j = q.firstIndex(where: { $0.at == nil && ChatLog.sameMessage($0.text, p.text) }) {
                q[j] = (p.text, p.at)
            } else {
                q.append((p.text, p.at))
            }
        }
        return q
    }
    /// When each message came in, for its entrance (not those already there when the chat opened).
    private var appeared: [String: Date] = [:]
    /// How far below its place something comes in from, when not the usual (a sent message going on with its copy's slide).
    private var slideFrom: [String: CGFloat] = [:]
    private var seen = Set<String>()
    private var animation: Timer?
    private static let entrance: TimeInterval = 0.32
    /// Claude Code's question on its screen, as a card at the end of the conversation.
    var question: ChatAsk.Question? { didSet {
        if let a = answering, a.question != question { answering = nil }
        if question != oldValue { findQuestionWorker() }
    } }
    /// The question on screen just answered from the chat, and the answer: shown on its card until it goes.
    private(set) var answering: (question: ChatAsk.Question, answer: String, settled: UUID)?
    /// Questions answered from the chat, each settled into a line after what came before it (by item id).
    struct Settled {
        let id = UUID()
        let answer: String
        let about: String
        let after: String?
    }
    private(set) var settled: [Settled] = []

    /// An option of the question on screen picked (a button, its number, words typed): its card shows the answer, and
    /// once it's gone a line stays where it was asked.
    func answered(_ key: String) {
        guard let q = question, let o = q.options.first(where: { $0.key == key }) else { return }
        let picked = q.kind == .permission ? ChatCards.shortLabel(o.label) : o.label
        let who = chat?.controller?.paneIsWorker ?? chat?.controller?.agentName ?? "Claude"
        var about = q.kind == .permission ? q.action.map { "\(who) wanted to \($0)" } ?? q.title : q.title.isEmpty ? "\(who) asked" : q.title
        if let code = q.code.first, q.kind == .permission { about += ": " + code }
        let line = Settled(answer: picked, about: about, after: items.last?.id)
        settled.append(line)
        answering = (q, picked, line.id)
        resize(stickToBottom: isNearBottom)
    }
    var busy: String? { didSet { if busy == nil { spinnerView.isHidden = true } } }
    /// A side question's panel on Claude Code's screen, as a card at the end (ChatStop.swift).
    var side: ChatSide? { didSet { if side?.exchanges.count != oldValue?.exchanges.count { sideAt = nil } } }
    /// Which of the side questions shows (nil: the last), and where its card was drawn.
    var sideAt: Int?
    var sideTop: CGFloat?
    /// Turning by the busy line while there is one.
    private let spinnerView = ChatSpinner()
    /// Where the conversation starts: under what's over the pane's top right (the pills).
    var contentTop: CGFloat = 14 { didSet { if contentTop != oldValue { resize(stickToBottom: isNearBottom) } } }
    /// Tool groups opened (by item id), and tool calls showing their result (by call id).
    private var openGroups = Set<String>() { didSet { drawn = [:] } }
    private var openCalls = Set<String>() { didSet { drawn = [:] } }
    /// Tool results shown whole, past their first lines.
    private var fullResults = Set<String>() { didSet { drawn = [:] } }
    /// Reports' summaries shown whole, past their first paragraph (by item id and worker).
    private var fullSummaries = Set<String>() { didSet { drawn = [:] } }
    /// How many of the latest messages are drawn.
    var shownCount = 150
    /// Where each message was drawn, and its text (for copying it).
    private var messageRects: [(NSRect, String)] = []
    /// The conversation's height, as last measured: a short one sits at the bottom, over the box to type in.
    private var measured: CGFloat = 0

    private static let bodyFont = NSFont.systemFont(ofSize: 14)
    private static let smallFont = NSFont.systemFont(ofSize: 12.5)
    private static let boldFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
    private static let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let nameFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
    private static let badgeFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)

    var isNearBottom: Bool {
        guard let sv = enclosingScrollView else { return true }
        return sv.contentView.bounds.maxY >= frame.height - 40
    }

    /// An unanswered plan is the last thing said: the box's hint says it can be answered in words.
    var awaitingPlan: Bool {
        guard let last = items.last, case .plan(let p) = last.kind else { return false }
        return !p.answered && chat?.controller?.planState[p.id] == nil
    }

    func addPending(_ text: String) {
        pending.append((text, Date()))
        if busy != nil { queuedPending.insert(text) }
        animate()
    }
    /// Those sent while Claude was working (queued, so shown under its busy line; the rest go above it, where they'll
    /// be once it has them).
    var queuedPending = Set<String>()
    /// The pictures going with each message on its way (by its text), drawn in its greyed bubble as they will be.
    var pendingPictures: [String: [NSImage]] = [:]

    /// What's sent from here and on its way (not queued behind Claude's work), above the busy line.
    var sendingNow: [(text: String, at: Date)] {
        let q = busy != nil && !pulled ? queued : []
        // One that hasn't turned up in Claude Code's queue or its transcript within a minute isn't coming: not shown.
        return pending.filter { p in !queuedPending.contains(p.text) && !q.contains { ChatLog.sameMessage($0, p.text) } && Date().timeIntervalSince(p.at) < 60 }
    }

    /// New messages: one of yours takes the place of its greyed copy (the one saying the same, else the oldest), or
    /// of the message it was sent again for after being taken back to edit, turning solid where that was; the rest
    /// fade and slide in. What was there when the chat opened comes in without moving.
    private func noteArrivals(_ old: [ChatItem]) {
        if items.isEmpty {
            seen = []
            appeared = [:]
            drawn = [:]
            return
        }
        let first = seen.isEmpty, now = Date()
        var editing = first ? nil : editingID(in: old)
        // What comes in is drawn as well as what was (the oldest isn't let go to keep to shownCount), so the height
        // changes only where things change, at the foot, and nothing moves for the top going.
        if !first { shownCount += items.filter { !seen.contains($0.id) }.count }
        for it in items where !seen.contains(it.id) {
            seen.insert(it.id)
            if case .user(let t) = it.kind {
                if focus != nil, !first, editing != nil || !pending.isEmpty { focusSent.insert(it.id) }
                if editing != nil {
                    editing = nil
                    resending = nil
                    turningSolid[it.id] = now
                    continue
                }
                // Several that waited in Codex go in as one.
                if chat?.controller?.isCodex == true, let n = (2...max(2, pending.count)).first(where: { n in
                    n <= pending.count && ChatLog.sameMessage(pending.prefix(n).map(\.text).joined(separator: "\n"), t) }) {
                    queuedPending.subtract(pending.prefix(n).map(\.text))
                    pending.removeFirst(n)
                    turningSolid[it.id] = now
                    continue
                }
                if let i = pending.firstIndex(where: { ChatLog.sameMessage($0.text, t) }) ?? (pending.isEmpty || first ? nil : 0) {
                    let p = pending.remove(at: i)
                    queuedPending.remove(p.text)
                    // The greyed copy turns into it where it is (going on with its slide up if that's not over): sent just
                    // now, even among what a new session's chat first reads.
                    turningSolid[it.id] = now
                    if now.timeIntervalSince(p.at) < Self.entrance { appeared[it.id] = p.at; slideFrom[it.id] = 44 }
                    continue
                }
            }
            if first { continue }
            appeared[it.id] = now
        }
        if pending.isEmpty, resending == nil { pendingPictures = [:] }
        if !appeared.isEmpty || !turningSolid.isEmpty { animate() }
    }

    private func animate() {
        guard animation == nil else { return }
        animation = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            guard let self else { return t.invalidate() }
            let now = Date()
            self.appeared = self.appeared.filter { now.timeIntervalSince($0.value) < Self.entrance }
            self.turningSolid = self.turningSolid.filter { now.timeIntervalSince($0.value) < Self.turnTime }
            let moving = !self.appeared.isEmpty || !self.turningSolid.isEmpty || self.pending.contains { now.timeIntervalSince($0.at) < Self.entrance }
            self.needsDisplay = true
            if !moving {
                t.invalidate()
                self.animation = nil
            }
        }
    }

    /// How far into its entrance something is, eased (1: in place).
    private func entrance(_ at: Date?) -> CGFloat {
        guard let at else { return 1 }
        let p = CGFloat(min(1, Date().timeIntervalSince(at) / Self.entrance))
        return 1 - pow(1 - p, 3)
    }

    /// Draws something on its way in: faded, and `distance` lower than where it settles.
    private func entering<T>(_ p: CGFloat, distance: CGFloat = 14, _ draw: () -> T) -> T {
        guard !measuring, p < 1, let ctx = NSGraphicsContext.current?.cgContext else { return draw() }
        ctx.saveGState()
        ctx.translateBy(x: 0, y: (1 - p) * distance)
        ctx.setAlpha(max(0.05, p))
        defer { ctx.restoreGState() }
        return draw()
    }

    /// `glides`: what moved in view glides there (not when the chat goes to one worker, or back to everyone).
    func resize(stickToBottom: Bool, glides: Bool = true) {
        // New lines in while scrolled up: the down button may be wanted now.
        defer { chat?.showDownButton() }
        let before = measured, visibleH = enclosingScrollView?.contentSize.height ?? 0
        let h = max(measure(), visibleH)
        if abs(frame.height - h) > 0.5 { setFrameSize(NSSize(width: frame.width, height: h)) }
        needsDisplay = true
        if stickToBottom { scroll(NSPoint(x: 0, y: max(0, h - visibleH))) }
        // Kept to the bottom (or sitting there, short), what's in view moved by the change in height: it glides there
        // instead (the busy line coming or going, a question, a message turning solid).
        let delta = measured - before
        if !glides { glideFrom = 0 }
        if glides, before > 0, abs(delta) > 0.5, abs(delta) < 400, stickToBottom || measured < visibleH { glide(by: delta) }
        // What's under the pointer, looked at again once it's moved there (a tooltip left behind goes).
        if abs(delta) > 0.5 { DispatchQueue.main.asyncAfter(deadline: .now() + Self.glideTime + 0.05) { [weak self] in self?.refreshPointer() } }
    }

    // MARK: Gliding

    private var glideFrom: CGFloat = 0
    private var glideStart = Date.distantPast
    private var glideTimer: Timer?
    private static let glideTime: TimeInterval = 0.22

    /// How far from where it's laid out the content's drawn now, easing to nothing.
    var glideOffset: CGFloat {
        let p = min(1, Date().timeIntervalSince(glideStart) / Self.glideTime)
        return glideFrom * CGFloat(pow(1 - p, 3))
    }

    private func glide(by delta: CGFloat) {
        guard window != nil else { return }
        glideFrom = glideOffset + delta
        glideStart = Date()
        guard glideTimer == nil else { return }
        glideTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            guard let self else { return t.invalidate() }
            self.needsDisplay = true
            if Date().timeIntervalSince(self.glideStart) >= Self.glideTime {
                self.glideFrom = 0
                t.invalidate()
                self.glideTimer = nil
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return super.draw(dirtyRect) }
        ctx.saveGState()
        // What's above the view may have changed with it: the header's blur of it follows.
        if !drawingBackdrop { backdrop?.contentDrew() }
        let off = glideOffset
        if off != 0 {
            ctx.translateBy(x: 0, y: off)
            // What lands in the part being redrawn (and a little around it, for what's sliding in), not the whole
            // conversation: that drew every message shown on every frame of it.
            super.draw(dirtyRect.offsetBy(dx: 0, dy: -off).insetBy(dx: 0, dy: -Self.around))
        } else {
            super.draw(dirtyRect)
        }
        ctx.restoreGState()
    }

    // MARK: Under the header

    weak var backdrop: ChatHeaderBackdrop?
    private var drawingBackdrop = false

    /// Scrolled: what's just above the view changed, for the header's blur of it.
    func scrolled() { backdrop?.scrolled() }

    /// The `height` of the conversation just above what's in view (and `pad` around it, for the blur's edges), drawn as
    /// it is; and how far down the picture the view's top is. nil at the very top, with nothing above.
    func abovePicture(height: CGFloat, pad: CGFloat) -> (NSBitmapImageRep, CGFloat)? {
        let v = visibleRect
        guard v.height > 0, v.minY > 0 else { return nil }
        let top = max(bounds.minY, v.minY - height - pad)
        let band = NSRect(x: 0, y: top, width: bounds.width, height: min(bounds.maxY, v.minY + pad) - top)
        guard band.height > 0, band.width > 0, let rep = bitmapImageRepForCachingDisplay(in: band) else { return nil }
        drawingBackdrop = true
        cacheDisplay(in: band, to: rep)
        drawingBackdrop = false
        return (rep, v.minY - top)
    }

    // MARK: Selecting text

    /// The text drawn this pass, in order (each block drawAttributed draws: a paragraph, a code block, a tool's result,
    /// a bubble), and where: for selecting and copying.
    private(set) var runs: [(rect: NSRect, text: NSAttributedString)] = []
    /// Which each run is part of: your message, Claude's side, or neither (for ⌘F's scopes).
    enum RunKind { case prompt, response, other }
    private(set) var runKinds: [RunKind] = []
    var runKind = RunKind.response
    /// Whose each run is (its block's worker), for a reply quoting it; and whose is being drawn.
    private(set) var runWorkers: [String?] = []
    var runWorker: String?
    /// The text being drawn opens with a worker's chip.
    var drawsTag = false

    // MARK: Workers' threads (ChatThreads.swift)

    /// Whose each item is, every worker's color, and what waits for the user.
    var threads = ChatWorkerReader.Result() {
        didSet {
            focusRows = nil
            guard threads.colors != oldValue.colors || threads.names != oldValue.names || threads.gone != oldValue.gone else { return }
            let now = threads, was = oldValue
            forgetThreads(naming: Set(now.colors.keys).union(was.colors.keys).filter { now.colors[$0] != was.colors[$0] || now.gone[$0] != was.gone[$0] })
        }
    }
    private(set) var look = ChatThreadLook()
    /// Texts gone through for whose each block is, by their place in the chat; and tool calls' lines with names colored.
    var threadTexts: [String: ChatThreadText] = [:]
    var namedLabels: [String: NSAttributedString] = [:]
    // MARK: Only one worker (ChatFocusView.swift)

    /// The worker the chat shows only what's about.
    var focus: String? { didSet {
        guard focus != oldValue else { return }
        focusRows = nil
        drawn = drawn.filter { !$0.key.hasPrefix(Self.focusedKey) }
    } }
    /// Messages shown whole all the same: a line in place of some clicked, or sent from here since.
    var focusOpened = Set<String>() { didSet { focusRows = nil } }
    var focusSent = Set<String>() { didSet { focusRows = nil } }
    private var focusRows: [ChatFocus.Row]?
    /// What shows of the conversation while only one worker's does (nil: all of it): worked out when something it goes by changes.
    var rows: [ChatFocus.Row]? {
        guard let focus else { return nil }
        if let r = focusRows { return r }
        let r = ChatFocus.rows(items, threads, on: focus, opened: focusOpened, sent: editingID.map { focusSent.union([$0]) } ?? focusSent) { self.isReplaced($0.id) }
        focusRows = r
        return r
    }
    /// Set while a message is drawn with only its parts about this worker.
    private var drawingPart: String?
    private static let focusedKey = "\u{1}"
    private func drawnKey(_ id: String) -> String { focus == nil ? id : Self.focusedKey + id }
    /// Where each message is laid out, and each part of one, looked for while measuring.
    private(set) var placing: [ChatPlace]?
    var placingParts: [ChatPlace]?
    var lift: CGFloat { max(0, (enclosingScrollView?.contentSize.height ?? bounds.height) - measured) }

    /// Every message as laid out now, from the top of the conversation as it's drawn.
    func places() -> [ChatPlace] {
        placing = []
        defer { placing = nil }
        _ = measure()
        return (placing ?? []).map { $0.moved(lift) }
    }

    /// The parts of one of the Lead's replies that show, `p` being where all of it is.
    func parts(of p: ChatPlace) -> [ChatPlace] {
        guard let i = items.firstIndex(where: { $0.id == p.id }), case .assistant(let t) = items[i].kind, !look.names.isEmpty else { return [] }
        let only = focus != nil && rows?.contains(.item(i, whole: false)) == true ? focus : nil
        placingParts = []
        defer { placingParts = nil }
        let turns = focus == nil ? threads.turns : threads.spoken
        _ = MarkdownLite.draw(t, in: self, x: 0, y: p.top, width: bounds.width - 32 - Self.indent, measuring: true,
                              thread: threadText(p.id, t, turn: i < turns.count ? turns[i] : nil, isMessage: true), only: only)
        return (placingParts ?? []).map { ChatPlace(id: p.id, part: $0.part, top: $0.top, end: $0.end) }
    }

    /// The stretches about a worker drawn this pass, and where the item being drawn began among them.
    var bars: [ThreadBar] = []
    private(set) var barsFrom = 0
    /// What a reply can be to, as drawn this pass, and the one under the pointer (ChatReply.swift); sent messages' quotes.
    private(set) var replySpots: [ReplySpot] = []
    /// The message "Needs you" went to, lit a moment, and where it was drawn.
    var flashedItem: (id: String, at: Date)?
    private(set) var flashedRect: NSRect?
    /// Where a message is laid out, looked for while measuring.
    private var sought: (id: String, rect: NSRect?)?
    func place(of id: String) -> NSRect? {
        sought = (id, nil)
        defer { sought = nil }
        _ = measure()
        return sought?.rect
    }
    var hoveredReply: ReplySpot?
    var quotedBubbles: [String: [BubblePart]] = [:]
    /// The one worker Claude Code's question on screen names.
    private var questionWorker: String?

    /// Other names, colors or theme: worked out again as it's drawn. With only some workers new (`naming`), what doesn't
    /// name them is kept: one joining cost the whole conversation's layout.
    func forgetThreads(naming changed: Set<String>? = nil) {
        quotedBubbles = [:]
        if threads.colors.isEmpty, look.colors.isEmpty { return }
        look = ChatThreadLook(threads, th)
        if let changed { threadTexts = threadTexts.filter { t in !changed.contains { t.value.source.contains($0) } } } else { threadTexts = [:] }
        namedLabels = [:]
        drawn = [:]
        findQuestionWorker()
    }

    private func findQuestionWorker() {
        let said = question.map { q in look.names.named(in: ([q.title, q.context] + q.code).joined(separator: "\n")) } ?? []
        questionWorker = said.count == 1 ? said[0] : nil
    }
    /// Your messages' bubbles as last drawn, by item id: a click on one picks its turn.
    var userRects: [(rect: NSRect, id: String)] = []
    /// Each turn (by its message's id) and where it was last laid out.
    var turnFrames: [(id: String, rect: NSRect)] = []
    /// The turn picked (by its message's id), and those folded.
    var selectedTurnID: String?
    var collapsedTurns = Set<String>()
    /// A turn just copied from: lit for a moment.
    var flashed: (id: String, at: Date)?
    /// Code blocks and tables drawn this pass, for their Copy buttons; the one just copied (and when); where the
    /// pointer is.
    var copyRects: [NSRect] = []
    var copied: (key: String, at: Date)?
    var pointerPoint: NSPoint?
    /// ⌘F in the chat: what's searched for, where, the match to show, and those found in the last drawing.
    var findExpression: NSRegularExpression?
    var findScope = SearchScope.all
    var currentFind: (run: Int, location: Int)?
    var drawnFinds: [(run: Int, range: NSRange)] = []
    var findMatches: [(run: Int, range: NSRange)] = []
    /// Told how many there are when that changes (the find bar's count).
    var onFindCount: ((Int, Int) -> Void)?
    /// A place in that text: a block, and a character in it.
    private struct Spot: Comparable {
        var run: Int, char: Int
        static func < (a: Spot, b: Spot) -> Bool { a.run != b.run ? a.run < b.run : a.char < b.char }
    }
    private var anchor: Spot?
    private var head: Spot?
    private(set) var selecting = false
    /// Laid out once for a block being selected in (or under the pointer), as NSAttributedString.draw lays it out.
    private var layouts: [Int: (storage: NSTextStorage, lm: NSLayoutManager, tc: NSTextContainer)] = [:]

    func layout(_ i: Int) -> (storage: NSTextStorage, lm: NSLayoutManager, tc: NSTextContainer)? {
        guard runs.indices.contains(i) else { return nil }
        if let l = layouts[i], l.storage.string == runs[i].text.string { return l }
        let storage = NSTextStorage(attributedString: runs[i].text)
        let lm = NSLayoutManager(), tc = NSTextContainer(size: NSSize(width: runs[i].rect.width, height: .greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        lm.ensureLayout(for: tc)
        layouts[i] = (storage, lm, tc)
        return layouts[i]
    }

    /// The character at a point: in the block under it, else the start of the next block (or the end of the last).
    private func spot(at p: NSPoint) -> Spot? {
        guard !runs.isEmpty else { return nil }
        if let i = runs.firstIndex(where: { $0.rect.insetBy(dx: -4, dy: -2).contains(p) }) ?? runs.firstIndex(where: { p.y >= $0.rect.minY - 2 && p.y <= $0.rect.maxY + 2 }),
           let l = layout(i) {
            var frac: CGFloat = 0
            let local = NSPoint(x: min(max(p.x - runs[i].rect.minX, 0), runs[i].rect.width), y: p.y - runs[i].rect.minY)
            let c = l.lm.characterIndex(for: local, in: l.tc, fractionOfDistanceBetweenInsertionPoints: &frac)
            return Spot(run: i, char: min(runs[i].text.length, c + (frac > 0.5 ? 1 : 0)))
        }
        if let next = runs.firstIndex(where: { $0.rect.minY > p.y }) { return Spot(run: next, char: 0) }
        return Spot(run: runs.count - 1, char: runs[runs.count - 1].text.length)
    }

    /// The selected characters of block `i`.
    private func selected(in i: Int) -> NSRange? {
        guard let a = anchor, let h = head, a != h else { return nil }
        let lo = min(a, h), hi = max(a, h)
        guard i >= lo.run, i <= hi.run, runs.indices.contains(i) else { return nil }
        let start = i == lo.run ? lo.char : 0, end = i == hi.run ? hi.char : runs[i].text.length
        return end > start ? NSRange(location: start, length: end - start) : nil
    }

    var selectedText: String? {
        guard let a = anchor, let h = head, a != h else { return nil }
        let lo = min(a, h), hi = max(a, h)
        let parts = (lo.run...hi.run).compactMap { i in selected(in: i).map { ChatThreadText.plain(runs[i].text, $0) } }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// Whose what's picked is: the one worker the blocks it's in are about.
    var selectedWorker: String? {
        guard let a = anchor, let h = head, a != h else { return nil }
        let whose = (min(a, h).run...max(a, h).run).filter { selected(in: $0) != nil }.map { runWorkers.indices.contains($0) ? runWorkers[$0] : nil }
        return Set(whose).count == 1 ? whose[0] : nil
    }

    /// Where the last character picked was drawn.
    var selectionEnd: NSRect? {
        guard let a = anchor, let h = head, a != h,
              let i = (min(a, h).run...max(a, h).run).last(where: { selected(in: $0) != nil }), let range = selected(in: i), let l = layout(i) else { return nil }
        let glyphs = l.lm.glyphRange(forCharacterRange: NSRange(location: NSMaxRange(range) - 1, length: 1), actualCharacterRange: nil)
        return l.lm.boundingRect(forGlyphRange: glyphs, in: l.tc).offsetBy(dx: runs[i].rect.minX, dy: runs[i].rect.minY)
    }

    /// Dev aid (DevTools chat-pick): `text` picked, where it was last drawn; whether it's there.
    func devPick(_ text: String) -> Bool {
        guard let i = runs.indices.last(where: { runKinds[$0] != .prompt && runs[$0].text.string.contains(text) }) ?? runs.indices.last(where: { runs[$0].text.string.contains(text) }) else { return false }
        let r = (runs[i].text.string as NSString).range(of: text)
        anchor = Spot(run: i, char: r.location)
        head = Spot(run: i, char: NSMaxRange(r))
        needsDisplay = true
        return true
    }

    /// Dev aid (DevTools chat-select): a drag from one point to another (fractions of what's in view); what it selected.
    func devSelect(from a: NSPoint, to b: NSPoint) -> String? {
        let v = visibleRect
        func at(_ f: NSPoint) -> NSPoint { NSPoint(x: v.minX + f.x * v.width, y: v.minY + f.y * v.height) }
        anchor = spot(at: at(a))
        head = spot(at: at(b))
        needsDisplay = true
        return selectedText
    }

    func clearSelection() {
        guard anchor != nil else { return }
        anchor = nil
        head = nil
        needsDisplay = true
    }

    override func extraCursorRects() -> [(NSRect, NSCursor)] { runs.map { ($0.rect, NSCursor.iBeam) } }

    /// An I-beam over text (anything drawn can be selected), as the cursor rects say: the pointer's set again on every
    /// move, which would otherwise make it an arrow.
    override func cursor(at p: NSPoint) -> NSCursor? { nameAt(p) != nil ? .pointingHand : runs.contains { $0.rect.insetBy(dx: -2, dy: -1).contains(p) } ? .iBeam : nil }

    // Where the pointer is, for the Copy buttons on code blocks and tables (see ChatTurns.swift).
    override func mouseMoved(with e: NSEvent) {
        super.mouseMoved(with: e)
        pointerChanged(convert(e.locationInWindow, from: nil))
    }

    override func mouseExited(with e: NSEvent) {
        super.mouseExited(with: e)
        pointerChanged(nil)
    }

    override func mouseDown(with e: NSEvent) {
        if let i = chat?.preview.index { chat?.preview.toggle(i) }
        // A sent picture's preview closes on a click anywhere else (one on its thumbnail closes it itself).
        if chat?.preview.sent != nil, !(hover?.hasPrefix("pic.") ?? false) { chat?.preview.close() }
        // On a button, a link, a card's control: as before.
        if let h = hover {
            if h != "reply.selection" { clearSelection() }
            return super.mouseDown(with: e)
        }
        // Text: select it (a worker's name shows only that worker, if it's only clicked: mouseUp; a double-click a word, a triple-click the whole block); anywhere else, back to typing.
        let p = convert(e.locationInWindow, from: nil)
        guard let s = spot(at: p), runs[s.run].rect.insetBy(dx: -4, dy: -2).contains(p) || e.modifierFlags.contains(.shift) else {
            clearSelection()
            // In a turn, outside its text (your message, or around Claude's reply): picks it.
            if let id = turnAt(p) {
                selectTurn(id)
                window?.makeFirstResponder(self)
                return
            }
            selectTurn(nil)
            chat?.controller?.focusInput()
            return
        }
        window?.makeFirstResponder(self)
        if e.modifierFlags.contains(.shift), anchor != nil {
            head = s
        } else if e.clickCount == 2 {
            let r = runs[s.run].text.doubleClick(at: min(s.char, max(0, runs[s.run].text.length - 1)))
            anchor = Spot(run: s.run, char: r.location)
            head = Spot(run: s.run, char: r.location + r.length)
        } else if e.clickCount >= 3 {
            anchor = Spot(run: s.run, char: 0)
            head = Spot(run: s.run, char: runs[s.run].text.length)
        } else {
            anchor = s
            head = s
        }
        selecting = true
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        guard selecting else { return super.mouseDragged(with: e) }
        autoscroll(with: e)
        if let s = spot(at: convert(e.locationInWindow, from: nil)), s != head {
            head = s
            needsDisplay = true
        }
    }

    override func mouseUp(with e: NSEvent) {
        guard selecting else { return super.mouseUp(with: e) }
        selecting = false
        // Reply comes up by what's picked.
        needsDisplay = true
        // A click that selected nothing: on one of your messages, picks its turn (as a click on a prompt does in the
        // terminal); elsewhere, back to typing.
        if selectedText == nil {
            clearSelection()
            let p = convert(e.locationInWindow, from: nil)
            if e.clickCount == 1, let name = nameAt(p) {
                chat?.focus(on: name)
                return
            }
            if let id = turnAt(p) {
                // Again on the one picked: let go of it.
                selectTurn(selectedTurnID == id ? nil : id)
                window?.makeFirstResponder(self)
                return
            }
            selectTurn(nil)
            chat?.controller?.focusInput()
        }
    }

    /// The turn at a point: your message's bubble, or anywhere in what came after it.
    func turnAt(_ p: NSPoint) -> String? {
        userRects.last(where: { $0.rect.contains(p) })?.id ?? turnFrames.last(where: { $0.rect.insetBy(dx: -8, dy: -7).contains(p) })?.id
    }

    @objc func copy(_ sender: Any?) {
        guard let t = selectedText else { return NSSound.beep() }
        Self.copy(t)
    }

    @objc override func selectAll(_ sender: Any?) {
        guard !runs.isEmpty else { return }
        anchor = Spot(run: 0, char: 0)
        head = Spot(run: runs.count - 1, char: runs[runs.count - 1].text.length)
        needsDisplay = true
    }

    /// Typing while text is selected goes back to the box (Esc just lets go of the selection).
    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 {
            if let p = chat?.preview, !p.isHidden { return p.close() }
            // With nothing picked, as in the box: it stops Claude.
            if anchor == nil, selectedTurnID == nil { chat?.controller?.interrupt() }
            if anchor == nil { selectTurn(nil) }
            return clearSelection()
        }
        if replyKey(e) { return }
        clearSelection()
        chat?.controller?.focusInput()
        chat?.input.keyDown(with: e)
    }

    override func tip(for id: String) -> String? {
        if id.hasPrefix("group.") { return "Show each tool call" }
        if id.hasPrefix("pic.") { return "Preview" }
        if id.hasPrefix("notice.") { return "What Solanum told Claude about the tab" }
        if id.hasPrefix("call.") { return "Show what it returned" }
        if id.hasPrefix("answer.") { return question?.options.first { "answer." + $0.key == id }?.label }
        if id.hasPrefix("reply.") { return "Quote it in your message" + (id == "reply.selection" ? " (⌃R)" : "") }
        if id.hasPrefix(Self.nameID) { return ChatFocus.filterTip(String(id.dropFirst(Self.nameID.count)), shown: false) }
        if id.hasPrefix(Self.othersID) { return "Show here" }
        if id.hasPrefix("undo.") { return "Stop these workers (you're asked what to do with any work they've done)" }
        if id.hasPrefix("thread.") { return ChatFocus.openTip(String(id.dropFirst(7))) }
        if id.hasPrefix("filter.") { let name = String(id.dropFirst(7)); return ChatFocus.filterTip(name, shown: name == focus) }
        return nil
    }

    private var cardStyleDark: Bool { th.isDark }

    /// A card's width: in from Claude's mark, and not the whole pane.
    private func cardWidth(_ w: CGFloat) -> CGFloat { w - Self.indent }

    // MARK: Drawn before

    /// What drawing a message came to: where it was, and the text, spots and places it added. Every pass (a scroll's
    /// frame, a key typed, the header's blur) went through the Markdown of every message shown to find the few in view;
    /// one that's out of it adds what it did before instead. (A class: a pass looks at every message's, and
    /// needn't copy its lists to look.)
    private final class Drawn {
        let item: ChatItem
        let width: CGFloat, top: CGFloat, end: CGFloat
        /// The pictures' height goes by the terminal's font.
        let cell: CGFloat
        /// Drawn, not only measured: measuring adds none of what's below but `places`.
        let whole: Bool
        let places: [(NSRect, String)]
        var runs: [(rect: NSRect, text: NSAttributedString)] = []
        var kinds: [RunKind] = []
        /// Whose it is while it names nobody, each run's worker, and the lines beside it.
        let turn: String?
        /// The worker it was drawn only for.
        var part: String?
        var owners: [String?] = []
        var bars: [ThreadBar] = []
        var replies: [ReplySpot] = []
        var hits: [Hit] = []
        var copies: [NSRect] = []
        var strips: [(rect: NSRect, key: String, overflow: CGFloat)] = []
        /// A report's workers, and how each was doing (its card says, and has its buttons).
        var workers: [String] = []
        var doing: [String] = []

        init(item: ChatItem, width: CGFloat, top: CGFloat, end: CGFloat, cell: CGFloat, whole: Bool, places: [(NSRect, String)], turn: String?) {
            self.item = item
            self.width = width
            self.top = top
            self.end = end
            self.cell = cell
            self.whole = whole
            self.places = places
            self.turn = turn
        }
    }
    private var drawn: [String: Drawn] = [:]
    /// How far past its place something may draw (a message sliding in, an output's hook).
    private static let around: CGFloat = 60
    private var cellHeight: CGFloat { chat?.controller?.pictureHeight(tallest: 10_000) ?? 0 }

    /// What a report's card shows of a worker besides the report itself, looked up once a pass.
    private var workersDoing: [String: String] = [:]
    private func doing(_ name: String) -> String {
        if let d = workersDoing[name] { return d }
        guard let c = chat?.controller else { return "" }
        let d = "\(c.liveWorkers.contains(name)) \(c.workerState[name] ?? "") \(c.arming == name) \(c.workerTab(name)?.worker?.claims ?? [])"
        workersDoing[name] = d
        return d
    }

    private func reportWorkers(_ item: ChatItem) -> [String] {
        guard case .solanum(let t) = item.kind, t.hasPrefix("[Solanum]") else { return [] }
        let body = t.dropFirst("[Solanum]".count).trimmingCharacters(in: .whitespacesAndNewlines)
        return parsedNotices(body).isEmpty ? parsedReport(body).workers.map(\.name) : []
    }

    /// The same each time it's drawn at one width: not on its way in, being edited, or a plan's card.
    private func settledIn(_ item: ChatItem) -> Bool {
        switch item.kind {
        case .plan, .started: return false
        case .user where item.id == editingID: return false
        default: return appeared[item.id] == nil && turningSolid[item.id] == nil
        }
    }

    /// Adds what `item` did when it was last drawn, if it'd be the same and isn't in the part being drawn; its end.
    private func drawnBefore(_ item: ChatItem, turn: String?, y: CGFloat, width w: CGFloat) -> CGFloat? {
        guard let d = drawn[drawnKey(item.id)], d.width == w, d.turn == turn, d.part == drawingPart, d.cell == cellHeight, settledIn(item), d.item == item,
              d.workers.isEmpty || d.workers.map(doing) == d.doing else { return nil }
        if measuring {
            messageRects += d.places.map { ($0.0.offsetBy(dx: 0, dy: y - d.top), $0.1) }
            return y + (d.end - d.top)
        }
        // Its spots act where they were drawn, so one that's moved is drawn again.
        guard d.whole, d.top == y, !NSRect(x: 0, y: y - Self.around, width: bounds.width, height: d.end - y + Self.around * 2).intersects(dirty) else { return nil }
        if findExpression == nil {
            runs += d.runs
            runKinds += d.kinds
            runWorkers += d.owners
        } else {
            for (n, (r, k)) in zip(d.runs, d.kinds).enumerated() {
                runs.append(r)
                runKinds.append(k)
                runWorkers.append(d.owners[n])
                _ = findIn(run: runs.count - 1, r.text.string)
            }
        }
        messageRects += d.places
        for h in d.hits { hit(h.rect, h.id, h.action) }
        copyRects += d.copies
        strips += d.strips
        bars += d.bars
        replySpots += d.replies
        return d.end
    }

    private func recording() -> (places: Int, runs: Int, hits: Int, copies: Int, strips: Int, bars: Int, replies: Int) {
        (messageRects.count, runs.count, hits.count, copyRects.count, strips.count, bars.count, replySpots.count)
    }

    private func keep(_ item: ChatItem, turn: String?, since n: (places: Int, runs: Int, hits: Int, copies: Int, strips: Int, bars: Int, replies: Int), top: CGFloat, end: CGFloat, width: CGFloat) {
        guard settledIn(item) else { return drawn[drawnKey(item.id)] = nil }
        let d = Drawn(item: item, width: width, top: top, end: end, cell: cellHeight, whole: !measuring, places: Array(messageRects[n.places...]), turn: turn)
        d.part = drawingPart
        if !measuring {
            d.runs = Array(runs[n.runs...])
            d.kinds = Array(runKinds[n.runs...])
            d.owners = Array(runWorkers[n.runs...])
            d.bars = Array(bars[n.bars...])
            d.replies = Array(replySpots[n.replies...])
            d.hits = Array(hits[n.hits...])
            d.copies = Array(copyRects[n.copies...])
            d.strips = Array(strips[n.strips...])
        }
        d.workers = reportWorkers(item)
        d.doing = d.workers.map(doing)
        drawn[drawnKey(item.id)] = d
    }

    override func render() -> CGFloat {
        let w = bounds.width - 32
        let x0 = ((bounds.width - w) / 2).rounded()
        // A short conversation sits at the bottom, by the box to type in.
        let lift = measuring ? 0 : max(0, (enclosingScrollView?.contentSize.height ?? bounds.height) - measured)
        var y: CGFloat = contentTop + lift
        messageRects = []
        workersDoing = [:]
        if !measuring { runs = []; runKinds = []; runWorkers = []; bars = []; barsFrom = 0; replySpots = []; layouts = [:]; copyRects = []; drawnFinds = []; strips = [] }
        if items.isEmpty && question == nil && busy == nil {
            y += paragraph("\(chat?.controller?.agent.name ?? "Claude Code") is running in this pane. Type below to talk to it; Terminal, at the top right, shows its screen.",
                           Self.smallFont, th.dimText, x: x0, y: y, width: w) + 16
        }
        // A long session's latest messages; earlier ones on asking (each is measured on every redraw).
        let only = rows, count = only?.count ?? items.count
        let from = max(0, count - shownCount)
        if from > 0 {
            let label = "Show earlier messages (\(from) more)"
            let lw = PageCanvas.textWidth(label, Self.smallFont)
            let r = NSRect(x: x0 + (w - lw) / 2 - 8, y: y, width: lw + 16, height: 22)
            fill(r, th.foreground.withAlphaComponent(hover == "earlier" ? 0.12 : 0.06), radius: 11)
            text(label, Self.smallFont, th.dimText, x: r.minX + 8, y: r.minY + 3, width: lw + 2)
            hit(r, "earlier") { [weak self] in
                guard let self else { return }
                self.clearSelection()
                self.shownCount += 150
                self.resize(stickToBottom: false)
            }
            y += 34
        }
        // Answered before anything was said (Claude Code asking whether to trust the folder, as it starts): first.
        if from == 0, only == nil {
            for s in settled where s.after == nil && s.id != answering?.settled {
                y = drawSettled(s, x: x0 + Self.indent, y: y, width: cardWidth(w)) + 10
            }
        }
        var previous: ChatItem.Kind?
        // Turns: each of your messages and what came after it, until your next (see ChatTurns.swift).
        var frames: [(id: String, rect: NSRect)] = []
        var turn: (id: String, top: CGFloat)?
        var bottom = y
        func endTurn() {
            if let t = turn { frames.append((t.id, NSRect(x: x0, y: t.top, width: w, height: max(0, bottom - t.top)))) }
            turn = nil
        }
        userRects = []
        let turns = only == nil ? threads.turns : threads.spoken
        defer { drawingPart = nil }
        for n in from..<count {
            var i = n
            if let only {
                switch only[n] {
                case .item(let at, let whole):
                    i = at
                    drawingPart = whole ? nil : focus
                case .others(let o):
                    // Those left out: one line in their place. (Over the end of a turn, unless what's folded is all of them.)
                    if items[o.items].contains(where: { if case .user = $0.kind { return true } else { return false } }) { endTurn() }
                    if let t = turn, collapsedTurns.contains(t.id) { continue }
                    if !measuring { bars.append(ThreadBar(worker: nil, top: y, end: y)) }
                    y = othersLine(o.text, id: o.id, x: x0, y: y, width: w) { [weak self] in
                        guard let self else { return }
                        self.focusOpened.formUnion(self.items[o.items].map(\.id))
                    } + 14
                    previous = nil
                    continue
                }
            }
            let item = items[i]
            if isReplaced(item.id) { continue }
            let whose = i < turns.count ? turns[i] : nil
            let p = entrance(appeared[item.id]), itemTop = y
            let isUser: Bool = { if case .user = item.kind { return true } else { return false } }()
            if isUser {
                endTurn()
                turn = (item.id, y)
            } else if let t = turn, collapsedTurns.contains(t.id) {
                continue  // folded: not drawn
            }
            runKind = isUser ? .prompt : .response
            if let end = drawnBefore(item, turn: whose, y: y, width: w) {
                y = end
            } else {
                let start = recording()
                let top = y
                barsFrom = bars.count
                runWorker = whose
                y = entering(p, distance: slideFrom[item.id] ?? (isUser ? 30 : 12)) { draw(item, turn: whose, after: previous, x: x0, y: y, width: w) }
                runWorker = nil
                if bars.count == start.bars { threadBar(threadOwner(item, whose), top, item.isTools ? y - 4 : y) }
                keep(item, turn: whose, since: start, top: top, end: y, width: w)
            }
            if isUser, let r = messageRects.last?.0 {
                userRects.append((r, item.id))
                if collapsedTurns.contains(item.id) { y = foldedChip(item.id, x: r.maxX, y: y + 6) }
            }
            if measuring {
                placing?.append(ChatPlace(id: item.id, part: nil, top: itemTop, end: y))
                if sought?.id == item.id { sought?.rect = NSRect(x: x0, y: itemTop, width: w, height: y - itemTop) }
            } else if flashedItem?.id == item.id {
                flashedRect = NSRect(x: x0, y: itemTop, width: w, height: y - itemTop)
            }
            bottom = y
            y += 14
            previous = item.kind
            for s in settled where s.after == item.id && s.id != answering?.settled { y = drawSettled(s, x: x0 + Self.indent, y: y - 4, width: cardWidth(w)) + 10 }
        }
        runKind = .other
        endTurn()
        turnFrames = frames
        if !measuring { drawTurnSelection() }
        // What's been sent and is on its way: greyed, sliding up from the box, where it'll be once Claude Code has it
        // (and the same size, so nothing moves when it turns solid).
        runKind = .prompt
        for m in sendingNow {
            y = entering(entrance(m.at), distance: 44) { pendingBubble(m.text, x: x0, y: y, width: w) } + 14
        }
        runKind = .other
        if let q = question {
            let top = y
            y = drawQuestion(q, x: x0 + Self.indent, y: y, width: cardWidth(w)) + 14
            barsFrom = bars.count
            threadBar(questionWorker, top, y - 14)
        }
        drawThreadLines(x: x0)
        if let b = busy {
            spinner(x: x0, y: y)
            text(b, Self.bodyFont, chat?.controller.map { $0.isCodex || $0.isAgy } == true ? th.dimText : Self.claude, x: x0 + Self.indent, y: y, width: w - Self.indent)
            y += 26
        }
        // What's queued behind Claude's work, under its busy line.
        runKind = .prompt
        defer { runKind = .other }
        let waits = queuedNow
        for (i, m) in waits.enumerated() {
            y = entering(entrance(m.at), distance: 44) { pendingBubble(m.text, x: x0, y: y, width: w, label: i < waits.count - 1 ? "Queued" : nil) } + (i < waits.count - 1 ? 14 : 0)
        }
        // What can be done with them, once, under the last: Claude Code takes them all together.
        if !waits.isEmpty { y = queueActions(x: x0, y: y, width: w) + 14 }
        if let s = side { y = drawSide(s, x: x0 + Self.indent, y: y, width: cardWidth(w)) + 14 }
        drawItemFlash()
        drawReplies()
        let h = y + 8
        if measuring { measured = h } else { foundDrawn() }
        return h
    }

    /// A message of yours: its text in a bubble at the right, its pictures in a row under it (each previewed by a
    /// click when it's been sent), as tall as the terminal draws them and each its own shape, the row scrolling sideways
    /// when they don't all fit; solid, or greyed and dashed while it's on its way (the same size either way, so it
    /// doesn't move when it turns solid). Where it was drawn, its pictures too.
    /// "Image #N" on a picture's foot, so it can be matched with the "[Image #N]" in the text.
    static func drawImageTag(_ n: Int, in r: NSRect) {
        let f = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        let label = "Image #\(n)"
        let tw = PageCanvas.textWidth(label, f)
        guard r.width >= tw + 20, r.height >= 30 else { return }
        let pill = NSRect(x: r.minX + 6, y: r.maxY - 6 - 18, width: tw + 12, height: 18)
        NSColor.black.withAlphaComponent(0.62).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6).fill()
        (label as NSString).draw(at: NSPoint(x: pill.minX + 6, y: pill.minY + 2.5), withAttributes: [.font: f, .foregroundColor: NSColor.white.withAlphaComponent(0.92)])
    }

    private func messageBubble(_ t: String, pictures pics: [NSImage], data: [Data], id: String?, x: CGFloat, y: CGFloat, width w: CGFloat, solid: CGFloat) -> NSRect {
        let shade = 0.5 + 0.5 * solid
        let a = MarkdownLite.inline(t, font: Self.bodyFont, color: th.foreground.withAlphaComponent(shade))
        // One that quotes something: its quotes, each with its bar, and your words.
        let parts = bubbleParts(t, font: Self.bodyFont, shade: shade)
        let longest = parts.map { $0.map { $0.width + $0.inset }.max() ?? 0 } ?? t.split(separator: "\n").map { PageCanvas.textWidth(String($0), Self.bodyFont) }.max() ?? 0
        let tw = min(w * 0.72 - 28, longest + 2)
        let h = parts.map { zip($0, [nil] + $0.map { $0 }).reduce(0) { $0 + $1.0.gap(after: $1.1) + attributedHeight($1.0.text, width: tw - $1.0.inset) } } ?? attributedHeight(a, width: tw)
        var r = NSRect(x: x + w - tw - 28, y: y, width: tw + 28, height: h + 20)
        let hasText = !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasText {
            bubble(r, solid: solid)
            if let parts {
                var py = r.minY + 10
                for (p, before) in zip(parts, [nil] + parts.map { $0 }) {
                    py += p.gap(after: before)
                    runWorker = p.worker
                    drawsTag = p.tagged
                    let ph = drawAttributed(p.text, x: r.minX + 14 + p.inset, y: py, width: tw - p.inset)
                    drawsTag = false
                    if p.quoted { fill(NSRect(x: r.minX + 14, y: py, width: 3, height: ph), p.bar, radius: 1.5) }
                    py += ph
                }
                runWorker = nil
            } else {
                drawAttributed(a, x: r.minX + 14, y: r.minY + 10, width: tw)
            }
        } else {
            r = NSRect(x: x + w, y: y, width: 0, height: 0)
        }
        guard !pics.isEmpty else { return r }
        // The pictures' row, at the right like the bubble, as wide as they need up to most of the width.
        let ph = chat?.controller?.pictureHeight(tallest: pics.map(\.size.height).max() ?? 0) ?? 130
        let laid = ImageTokens.row(pics.map { (Double($0.size.width), Double($0.size.height)) }, height: Double(ph), gap: 6)
        let shownW = min(CGFloat(laid.width), w - Self.indent)
        let strip = NSRect(x: x + w - shownW, y: hasText ? r.maxY + 6 : y, width: shownW, height: ph)
        let key = id ?? "pending." + t
        // Each picture's number, as its "[Image #N]" in the text has it (in order).
        let numbers = (try? NSRegularExpression(pattern: #"\[Image #(\d+)\]"#)).map { re in
            re.matches(in: t, range: NSRange(t.startIndex..., in: t)).compactMap { Range($0.range(at: 1), in: t).flatMap { Int(t[$0]) } }
        } ?? []
        let overflow = CGFloat(laid.width) - shownW
        let offset = CGFloat(ImageTokens.clampScroll(Double(stripOffsets[key] ?? 0), content: laid.width, visible: Double(shownW)))
        if !measuring {
            stripOffsets[key] = offset == 0 ? nil : offset
            strips.append((strip, key, overflow))
        }
        if visible(strip.insetBy(dx: -2, dy: -2)) {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: strip.insetBy(dx: 0, dy: -1)).addClip()
        }
        for (n, (img, place)) in zip(pics, laid.xs).enumerated() {
            let tr = NSRect(x: strip.minX + CGFloat(place.x) - offset, y: strip.minY, width: CGFloat(place.width), height: ph)
            let seen = tr.intersection(strip)
            guard !seen.isEmpty else { continue }
            let hid = id.map { "pic.\($0).\(n)" }
            if visible(seen) {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: tr, xRadius: 8, yRadius: 8).addClip()
                // Filled, keeping its shape (cut at the sides only past the row's limits).
                let k = max(tr.width / max(1, img.size.width), tr.height / max(1, img.size.height))
                let dw = img.size.width * k, dh = img.size.height * k
                img.draw(in: NSRect(x: tr.midX - dw / 2, y: tr.midY - dh / 2, width: dw, height: dh), from: .zero, operation: .sourceOver,
                         fraction: 0.5 + 0.5 * solid, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
                NSGraphicsContext.restoreGraphicsState()
                let edge = NSBezierPath(roundedRect: tr.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
                th.foreground.withAlphaComponent(hid != nil && hover == hid ? 0.5 : 0.15).setStroke()
                edge.stroke()
                if numbers.indices.contains(n) { Self.drawImageTag(numbers[n], in: tr) }
            }
            if let id, let hid {
                let d = data.indices.contains(n) ? data[n] : nil
                hit(seen, hid) { [weak self] in
                    guard let self, let chat = self.chat else { return }
                    chat.preview.showSent(img, data: d, name: "\(id)-\(n)", near: chat.convert(seen, from: self))
                }
            }
        }
        if visible(strip.insetBy(dx: -2, dy: -2)) {
            // While it scrolls: a thin bar along its foot, where the row's shown part is.
            if overflow > 0, let at = stripScrolledAt[key], Date().timeIntervalSince(at) < 0.9 {
                let knob = max(24, shownW * shownW / CGFloat(laid.width))
                let kx = strip.minX + (shownW - knob) * offset / overflow
                fill(NSRect(x: kx + 2, y: strip.maxY - 8, width: knob - 4, height: 5), NSColor.black.withAlphaComponent(th.isDark ? 0.55 : 0.4), radius: 2.5)
                stroke(NSRect(x: kx + 2, y: strip.maxY - 8, width: knob - 4, height: 5), NSColor.white.withAlphaComponent(0.35), radius: 2.5)
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        return r.union(strip)
    }

    /// How far each message's row of pictures is scrolled sideways (by its item id), and when it last moved (its bar
    /// shows a moment after).
    private var stripOffsets: [String: CGFloat] = [:]
    private var stripScrolledAt: [String: Date] = [:]
    /// The rows of pictures drawn, each with its key and how much of it is out of sight.
    private var strips: [(rect: NSRect, key: String, overflow: CGFloat)] = []

    /// A sideways scroll (a trackpad, or Shift with a mouse's wheel) over a row of pictures that doesn't all fit moves
    /// the row; anything else scrolls the conversation.
    override func scrollWheel(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        var dx = e.scrollingDeltaX, dy = e.scrollingDeltaY
        if e.modifierFlags.contains(.shift), dx == 0 { dx = dy; dy = 0 }
        guard abs(dx) > abs(dy), let s = strips.last(where: { $0.rect.contains(p) && $0.overflow > 0 }) else { return super.scrollWheel(with: e) }
        scrollStrip(s.key, by: e.hasPreciseScrollingDeltas ? -dx : -dx * 12)
    }

    /// A row of pictures moved sideways by `dx` (within its ends), its bar shown, then faded.
    func scrollStrip(_ key: String, by dx: CGFloat) {
        guard let s = strips.last(where: { $0.key == key }) else { return }
        stripOffsets[key] = max(0, min(s.overflow, (stripOffsets[key] ?? 0) + dx))
        stripScrolledAt[key] = Date()
        setNeedsDisplay(s.rect.insetBy(dx: -4, dy: -4))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, let at = self.stripScrolledAt[key], Date().timeIntervalSince(at) >= 0.9 else { return }
            self.stripScrolledAt[key] = nil
            self.setNeedsDisplay(s.rect.insetBy(dx: -4, dy: -4))
        }
        refreshPointer()
    }

    /// Dev aid (chat-strip): every row of pictures scrolled to its start or its end.
    func devScrollStrips(toEnd: Bool) {
        for s in strips { scrollStrip(s.key, by: toEnd ? s.overflow + 1 : -(s.overflow + 1)) }
    }

    /// One on its way: greyed where it'll be (with its pictures), and under it what's happening, when it's anything
    /// but being sent (queued behind Claude's work, being edited).
    private func pendingBubble(_ t: String, x: CGFloat, y: CGFloat, width w: CGFloat, label: String? = nil, pictures given: [NSImage]? = nil) -> CGFloat {
        let r = messageBubble(t, pictures: given ?? pendingPictures[t] ?? [], data: [], id: nil, x: x, y: y, width: w, solid: 0)
        guard let label else { return r.maxY }
        let lw = min(w, PageCanvas.textWidth(label, Self.smallFont) + 2)
        text(label, Self.smallFont, th.dimText, x: r.maxX - lw, y: r.maxY + 3, width: lw, align: .right)
        return r.maxY + 20
    }

    /// Solanum's flower by the busy line, turning (a view of its own, so the conversation isn't redrawn for it).
    private func spinner(x: CGFloat, y: CGFloat) {
        guard !measuring else { return }
        let r = NSRect(x: x - 1, y: y - 2 + glideOffset, width: 22, height: 22)
        if spinnerView.superview !== self { addSubview(spinnerView) }
        if spinnerView.frame != r || spinnerView.isHidden {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.busy != nil else { return }
                self.spinnerView.frame = r
                self.spinnerView.isHidden = false
            }
        }
    }

    /// Claude's mark, by its message.
    private func mark(x: CGFloat, y: CGFloat) {
        if let c = chat?.controller, c.isCodex || c.isAgy { return c.agent.drawMark(in: NSRect(x: x + 1, y: y + 2, width: 13, height: 13), alpha: 0.85) }
        let m = ChatHeader.claudeMark
        let r = NSRect(x: x + 2, y: y, width: m.size.width, height: m.size.height)
        if visible(r) { m.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil) }
    }

    /// A card that isn't tinted: a dark well (a light one on a light theme), with a faint edge.
    func plainCard(_ r: NSRect) {
        fill(r, th.isDark ? NSColor.black.withAlphaComponent(0.24) : th.foreground.withAlphaComponent(0.035), radius: 12)
        stroke(r, th.foreground.withAlphaComponent(0.11), radius: 12)
    }

    /// Whose the line beside an item is, when it's one thing (not a message, with its blocks): its turn's, unless its tool
    /// calls were all on others.
    private func threadOwner(_ item: ChatItem, _ turn: String?) -> String? {
        guard let turn, case .tools(let calls) = item.kind else { return turn }
        return calls.contains { $0.workers.isEmpty || $0.workers.contains(turn) } ? turn : nil
    }

    private func tintedCard(_ r: NSRect, _ tint: NSColor) {
        fill(r, tint.withAlphaComponent(th.isDark ? 0.09 : 0.06), radius: 12)
        stroke(r, tint.withAlphaComponent(0.4), radius: 12)
    }

    /// A branch's chip (a worker's own worktree), and a chip for a worker sharing the Lead's folder: the mockups' amber
    /// and blue.
    private static let branchTint = NSColor(srgbRed: 0xE8 / 255, green: 0xB9 / 255, blue: 0x3C / 255, alpha: 1)
    private static let sharedTint = NSColor(srgbRed: 0x78 / 255, green: 0xAA / 255, blue: 1, alpha: 1)

    /// A small label in a color (a branch, "own worktree", "kept here"); returns its width.
    @discardableResult
    private func badge(_ s: String, symbol sym: String? = nil, color: NSColor?, x: CGFloat, y: CGFloat, maxWidth: CGFloat = 400) -> CGFloat {
        let tw = min(PageCanvas.textWidth(s, Self.badgeFont), maxWidth - (sym == nil ? 14 : 30))
        let w = tw + (sym == nil ? 14 : 30)
        let r = NSRect(x: x, y: y, width: w, height: 20)
        let c = color ?? th.foreground
        fill(r, c.withAlphaComponent(color == nil ? 0.08 : th.isDark ? 0.15 : 0.12), radius: 5)
        // On a dark theme its words a little lighter than its mark (#f2d98a beside #E8B93C); on a light one, both darker.
        let fg = color == nil ? th.foreground.withAlphaComponent(0.85) : th.isDark ? c.mix(.white, 0.4) : c.mix(.black, 0.4)
        var tx = r.minX + 7
        if let sym {
            symbol(sym, NSRect(x: tx, y: r.minY, width: 12, height: 20), color == nil || !th.isDark ? fg : c, size: 10, weight: .semibold)
            tx += 16
        }
        text(s, Self.badgeFont, fg, x: tx, y: r.minY + 2.5, width: tw + 1)
        return w
    }

    /// "Solanum", filled, heading its cards.
    @discardableResult
    private func solanumBadge(x: CGFloat, y: CGFloat) -> CGFloat {
        pill("Solanum", x: x, y: y, height: 20, color: th.accent, filled: true, font: .systemFont(ofSize: 11.5, weight: .semibold))
    }

    private func dot(_ color: NSColor, x: CGFloat, midY: CGFloat) {
        fill(NSRect(x: x, y: midY - 3.5, width: 7, height: 7), color, radius: 3.5)
    }

    /// A user's bubble: rounded, but for the corner by the right edge it comes from.
    /// Your message's bubble: `solid` 1 once sent (the accent's tint, a solid line, its bottom right corner pointed),
    /// 0 while on its way (greyed, dashed, every corner round), and between as it turns from one to the other.
    private func bubble(_ r: NSRect, solid s: CGFloat = 1) {
        guard visible(r.insetBy(dx: -1, dy: -1)) else { return }
        let p = NSBezierPath()
        p.move(to: NSPoint(x: r.midX, y: r.minY))
        p.appendArc(from: NSPoint(x: r.maxX, y: r.minY), to: NSPoint(x: r.maxX, y: r.maxY), radius: 14)
        p.appendArc(from: NSPoint(x: r.maxX, y: r.maxY), to: NSPoint(x: r.minX, y: r.maxY), radius: 14 - 10 * s)
        p.appendArc(from: NSPoint(x: r.minX, y: r.maxY), to: NSPoint(x: r.minX, y: r.minY), radius: 14)
        p.appendArc(from: NSPoint(x: r.minX, y: r.minY), to: NSPoint(x: r.maxX, y: r.minY), radius: 14)
        p.close()
        th.foreground.withAlphaComponent(0.05 * (1 - s)).blended(withFraction: s, of: th.accent.withAlphaComponent(th.isDark ? 0.2 : 0.13))?.setFill()
        p.fill()
        if s < 1 {
            // The dashes close up as it turns solid.
            let dash: [CGFloat] = [4 + 3 * s * 6, 3 * (1 - s)]
            p.setLineDash(dash, count: 2, phase: 0)
        }
        th.foreground.withAlphaComponent(0.25).blended(withFraction: s, of: th.accent.withAlphaComponent(0.35))?.setStroke()
        p.lineWidth = 1
        p.stroke()
    }

    /// Sent messages turning from their greyed copy into themselves: when each began.
    private var turningSolid: [String: Date] = [:]
    private static let turnTime: TimeInterval = 0.35

    /// How far a message has turned solid (1: it has, or never had a greyed copy), eased.
    private func solidness(_ id: String) -> CGFloat {
        guard let at = turningSolid[id] else { return 1 }
        let p = CGFloat(min(1, Date().timeIntervalSince(at) / Self.turnTime))
        return 1 - pow(1 - p, 2)
    }

    private func draw(_ item: ChatItem, turn: String?, after previous: ChatItem.Kind?, x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        var y = y0
        switch item.kind {
        case .user(let t) where item.id == editingID:
            // Taken back to edit: greyed where it was, then what's sent in its place, until Claude Code has it.
            let r = pendingBubble(resending ?? t, x: x, y: y, width: w, label: resending != nil ? nil : "Editing in the box below",
                                  pictures: resending == nil ? pictures(item.id) : nil)
            messageRects.append((NSRect(x: x, y: y, width: w, height: r - y), t))
            return r
        case .user(let t):
            // Yours: on a tint, at the right, its pictures under its text.
            let r = messageBubble(t, pictures: pictures(item.id), data: sentImages[item.id] ?? [], id: item.id, x: x, y: y, width: w, solid: solidness(item.id))
            messageRects.append((r, t))
            return r.maxY
        case .assistant(let t):
            return assistant(t, id: item.id, turn: turn, x: x, y: y, width: w)
        case .tools(let calls):
            return drawTools(item.id, calls, x: x + Self.indent, y: y, width: w - Self.indent)
        case .brief(let t):
            let inner = w - 40
            let bodyH = MarkdownLite.draw(t, in: self, x: x + 20, y: 0, width: inner, measuring: true)
            let r = NSRect(x: x, y: y, width: w, height: 46 + bodyH + 14)
            plainCard(r)
            symbol("star", NSRect(x: x + 18, y: y + 14, width: 14, height: 18), th.foreground, size: 12, weight: .semibold)
            let tw = text("Brief from the Lead", Self.boldFont, th.foreground, x: x + 40, y: y + 14, width: inner)
            text("sent when it started", Self.smallFont, th.dimText, x: x + 48 + tw, y: y + 15.5, width: inner - tw - 30)
            _ = MarkdownLite.draw(t, in: self, x: x + 20, y: y + 46, width: inner, measuring: measuring)
            messageRects.append((r, t))
            return r.maxY
        case .solanum(let t):
            let fromLead = t.hasPrefix("[From the Lead]")
            let body = t.replacingOccurrences(of: fromLead ? "[From the Lead]" : "[Solanum]", with: "", options: .anchored).trimmingCharacters(in: .whitespacesAndNewlines)
            let cw = cardWidth(w), cx = x + Self.indent
            if fromLead {
                return note(title: "From the Lead", star: true, body: body, x: x, y: y, width: w)
            }
            let notices = parsedNotices(body)
            if !notices.isEmpty { return drawTabNotices(notices, id: item.id, x: cx, y: y, width: cw) }
            var report = parsedReport(body)
            if report.workers.isEmpty {
                if let n = ChatWorkers.note(body), look.colors[n.name] != nil { return workerNote(n, id: item.id, x: cx, y: y, width: cw) }
                return note(title: nil, star: false, body: body, x: cx, y: y, width: cw)
            }
            // Several workers' reports: only the one's shown, and a line for the rest.
            let all = report.workers.count
            if let drawingPart, all > 1 { report.workers.removeAll { $0.name != drawingPart } }
            y = drawReport(report, id: item.id, x: cx, y: y, width: cw)
            let left = all - report.workers.count
            return left == 0 ? y : othersLine(ChatFocus.reports(left), id: item.id, x: x, y: y + 12, width: w) { [weak self] in self?.focusOpened.insert(item.id) }
        case .plan(let plan):
            // What it's for, as Claude's message when it didn't say it first.
            if !plan.summary.isEmpty, !(previous.map { if case .assistant = $0 { return true } else { return false } } ?? false) {
                y = assistant(plan.summary, id: item.id, turn: nil, x: x, y: y, width: w) + 12
            }
            return drawPlan(plan, x: x + Self.indent, y: y, width: cardWidth(w))
        case .started(let names):
            return drawStarted(names, id: item.id, x: x + Self.indent, y: y, width: cardWidth(w))
        case .notice(let t):
            if let summary = summaries[item.id] { return drawCompacted(summary, id: item.id, x: x, y: y, width: w) }
            text(t, Self.smallFont, th.dimText, x: x, y: y, width: w, align: .center)
            return y + 18
        case .output(let t):
            // Under the command it came from, at the right: Claude Code's "⎿" turned around, at the edge under the command's
            // bubble, and the text beside it.
            let hook: CGFloat = 18
            let a = NSAttributedString(string: t, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: th.dimText,
                                                                      .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .right; return p }()])
            let h = drawAttributed(a, x: x + w * 0.2, y: y - 6, width: w * 0.8 - hook)
            if !measuring {
                let edge = x + w - 4, foot = y + 3
                th.dimText.setFill()
                NSRect(x: edge - 1.2, y: y - 8, width: 1.2, height: foot - y + 8).fill()
                NSRect(x: edge - 8, y: foot - 1.2, width: 8, height: 1.2).fill()
            }
            messageRects.append((NSRect(x: x + w * 0.2, y: y - 6, width: w * 0.8, height: h), t))
            return y - 6 + h
        }
    }

    private func assistant(_ t: String, id: String, turn: String?, x: CGFloat, y: CGFloat, width w: CGFloat) -> CGFloat {
        mark(x: x, y: y + 1)
        let first = runs.count
        let thread = threadText(id, t, turn: turn, isMessage: true)
        let h = MarkdownLite.draw(t, in: self, x: x + Self.indent, y: y, width: w - Self.indent, measuring: measuring, thread: thread, only: drawingPart)
        let left = thread?.left ?? 0
        if !measuring {
            // With some of it left out, a reply quotes what shows.
            let said = left == 0 ? t : runs[first...].map { ChatThreadText.plain($0.text, NSRange(location: 0, length: $0.text.length)) }.joined(separator: "\n")
            replySpots.append(ReplySpot(rect: NSRect(x: x, y: y, width: w, height: h), id: id, text: said, worker: runsWorker(from: first), hovers: true))
        }
        messageRects.append((NSRect(x: x, y: y, width: w, height: h), t))
        guard left > 0 else { return y + h }
        return othersLine(ChatFocus.lines(left), id: id, x: x, y: y + h + 6, width: w) { [weak self] in self?.focusOpened.insert(id) }
    }

    /// Where Claude Code compacted the conversation: a line across, with a pill in it that opens what it kept (its summary,
    /// which Claude goes on from), rather than that summary shown as a message of yours.
    private func drawCompacted(_ summary: String, id itemID: String, x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        let id = "compact." + itemID
        let open = openCalls.contains(id)
        let label = "Conversation compacted"
        let hint = open ? "Hide summary" : "Show summary"
        let lw = PageCanvas.textWidth(label, Self.smallFont), hw = PageCanvas.textWidth(hint, Self.smallFont)
        let pw = 30 + lw + 14 + hw + 22
        let pill = NSRect(x: (x + (w - pw) / 2).rounded(), y: y0, width: pw, height: 24)
        if !measuring {
            th.foreground.withAlphaComponent(0.1).setFill()
            NSRect(x: x, y: pill.midY - 0.5, width: max(0, pill.minX - 10 - x), height: 1).fill()
            NSRect(x: pill.maxX + 10, y: pill.midY - 0.5, width: max(0, x + w - pill.maxX - 10), height: 1).fill()
        }
        fill(pill, th.foreground.withAlphaComponent(hover == id ? 0.09 : 0.05), radius: 12)
        stroke(pill, th.foreground.withAlphaComponent(0.1), radius: 12)
        symbol("arrow.triangle.2.circlepath", NSRect(x: pill.minX + 10, y: pill.minY, width: 14, height: 24), th.dimText, size: 9.5, weight: .semibold)
        text(label, Self.smallFont, th.dimText, x: pill.minX + 30, y: pill.minY + 4.5, width: lw + 1)
        text(hint, Self.smallFont, hover == id ? th.foreground : th.accent, x: pill.minX + 44 + lw, y: pill.minY + 4.5, width: hw + 1)
        symbol(open ? "chevron.down" : "chevron.right", NSRect(x: pill.maxX - 18, y: pill.minY, width: 10, height: 24), th.dimText, size: 8, weight: .semibold)
        hit(pill, id) { [weak self] in
            guard let self else { return }
            if self.openCalls.contains(id) { self.openCalls.remove(id) } else { self.openCalls.insert(id) }
            self.resize(stickToBottom: false)
        }
        guard open else { return pill.maxY + 8 }
        let inner = w - 36
        let bodyH = MarkdownLite.draw(summary, in: self, x: x + 18, y: 0, width: inner, measuring: true)
        let r = NSRect(x: x, y: pill.maxY + 10, width: w, height: 38 + bodyH + 12)
        plainCard(r)
        text("What Claude kept of the conversation before it", Self.boldFont, th.foreground, x: x + 18, y: r.minY + 12, width: inner)
        _ = MarkdownLite.draw(summary, in: self, x: x + 18, y: r.minY + 38, width: inner, measuring: measuring)
        messageRects.append((r, summary))
        return r.maxY + 8
    }

    /// A message from Solanum or the Lead that isn't a report: its badge or title, and the text.
    private func note(title: String?, star: Bool, body: String, x: CGFloat, y: CGFloat, width w: CGFloat) -> CGFloat {
        let inner = w - 36
        let bodyH = MarkdownLite.draw(body, in: self, x: x + 18, y: 0, width: inner, measuring: true)
        let r = NSRect(x: x, y: y, width: w, height: 44 + bodyH + 12)
        plainCard(r)
        if let title {
            var tx = x + 18
            if star {
                symbol("star", NSRect(x: tx, y: y + 13, width: 14, height: 18), th.foreground, size: 12, weight: .semibold)
                tx += 22
            }
            text(title, Self.boldFont, th.foreground, x: tx, y: y + 13, width: inner)
        } else {
            solanumBadge(x: x + 18, y: y + 13)
        }
        _ = MarkdownLite.draw(body, in: self, x: x + 18, y: y + 42, width: inner, measuring: measuring)
        messageRects.append((r, body))
        return r.maxY
    }

    /// What a worker told the Lead, or is asking: a card in its color, headed by its chip.
    private func workerNote(_ n: ChatWorkers.Note, id: String, x: CGFloat, y: CGFloat, width w: CGFloat) -> CGFloat {
        let inner = w - 40
        let h = MarkdownLite.draw(n.text, in: self, x: x + 20, y: 0, width: inner, measuring: true, thread: threadText(id, n.text, turn: n.name, isMessage: false))
        let r = NSRect(x: x, y: y, width: w, height: 46 + h + 12)
        workerCard(r, n.name)
        let cw = workerChip(n.name, x: x + 20, y: y + 14, maxWidth: inner - 60)
        let tx = x + 20 + cw + 10
        if n.kind == .asks { dot(AgentStatus.waiting.color, x: tx, midY: y + 25.5) }
        text(n.kind == .asks ? "Asks" : "Says", Self.smallFont, th.foreground.withAlphaComponent(0.85), x: n.kind == .asks ? tx + 13 : tx, y: y + 17.5, width: 60)
        _ = MarkdownLite.draw(n.text, in: self, x: x + 20, y: y + 46, width: inner, measuring: measuring, thread: threadText(id, n.text, turn: n.name, isMessage: false))
        messageRects.append((r, n.text))
        if !measuring { replySpots.append(ReplySpot(rect: r, id: id, text: n.text, worker: n.name, hovers: false)) }
        return r.maxY
    }

    private func workerCard(_ r: NSRect, _ name: String) {
        guard let c = look.colors[name]?.color else { return plainCard(r) }
        fill(r, c.withAlphaComponent(th.isDark ? 0.11 : 0.08), radius: 12)
        stroke(r, c.withAlphaComponent(0.5), radius: 12)
    }

    // MARK: Tool calls

    private func drawTools(_ itemID: String, _ calls: [ChatTool], x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        var y = y0
        let single = calls.count == 1 ? calls[0] : nil
        let id = single.map { "call." + $0.id } ?? "group." + itemID
        let open = single.map { openCalls.contains($0.id) } ?? openGroups.contains(itemID)
        let failed = calls.filter(\.failed).count
        let pending = calls.contains { $0.result == nil }
        var label = single?.summary ?? ChatLog.groupSummary(calls)
        if single == nil, failed > 0 { label += " · \(failed) failed" }
        let lines = single.map { $0.added + $0.removed > 0 ? (" · +\($0.added)", " −\($0.removed)") : nil } ?? nil
        let statW = lines.map { PageCanvas.textWidth($0.0 + $0.1, Self.monoFont) } ?? 0
        let lw = min(PageCanvas.textWidth(label, Self.monoFont), w - 60 - statW)
        let r = NSRect(x: x, y: y, width: lw + statW + 52, height: 26)
        fill(r, th.foreground.withAlphaComponent(hover == id ? 0.09 : 0.05), radius: 7)
        stroke(r, th.foreground.withAlphaComponent(0.08), radius: 7)
        dot(failed > 0 ? th.ansi[1] : pending ? th.dimText : th.ansi[2], x: r.minX + 11, midY: r.midY)
        let shade = th.foreground.withAlphaComponent(0.8)
        if let a = named(label, calls.flatMap(\.workers), font: Self.monoFont, color: shade) {
            self.label(a, x: r.minX + 26, y: r.minY + 5, width: lw + 1)
        } else {
            text(label, Self.monoFont, shade, x: r.minX + 26, y: r.minY + 5, width: lw + 1)
        }
        if let (a, d) = lines {
            let sx = r.minX + 26 + lw
            text(a, Self.monoFont, th.ansi[2], x: sx, y: r.minY + 5, width: statW)
            text(d, Self.monoFont, th.ansi[1], x: sx + PageCanvas.textWidth(a, Self.monoFont), y: r.minY + 5, width: statW)
        }
        symbol(open ? "chevron.down" : "chevron.right", NSRect(x: r.maxX - 20, y: r.minY, width: 12, height: 26), th.dimText, size: 8.5, weight: .semibold)
        if let c = single {
            hit(r, id) { [weak self] in self?.toggleCall(c.id) }
            y = r.maxY + 4
            if open { y = result(c, x: x + 14, y: y, width: w - 14) }
            return y
        }
        hit(r, id) { [weak self] in self?.toggleGroup(itemID) }
        y = r.maxY + 4
        guard open else { return y }
        for c in calls {
            let cid = "call." + c.id
            let cr = NSRect(x: x + 14, y: y, width: w - 14, height: 22)
            if hover == cid { fill(cr, th.foreground.withAlphaComponent(0.06), radius: 5) }
            dot(c.failed ? th.ansi[1] : c.result == nil ? th.dimText : th.ansi[2], x: cr.minX + 6, midY: cr.midY)
            var right: CGFloat = 0
            if c.added + c.removed > 0 {
                let a = "+\(c.added)", d = " −\(c.removed)"
                right = PageCanvas.textWidth(a + d, Self.monoFont) + 6
                text(a, Self.monoFont, th.ansi[2], x: cr.maxX - right, y: cr.minY + 4, width: right)
                text(d, Self.monoFont, th.ansi[1], x: cr.maxX - right + PageCanvas.textWidth(a, Self.monoFont), y: cr.minY + 4, width: right)
            }
            let shade = th.foreground.withAlphaComponent(0.85)
            if let a = named(c.summary, c.workers, font: Self.monoFont, color: shade) {
                self.label(a, x: cr.minX + 20, y: cr.minY + 4, width: cr.width - 26 - right)
            } else {
                text(c.summary, Self.monoFont, shade, x: cr.minX + 20, y: cr.minY + 4, width: cr.width - 26 - right)
            }
            hit(cr, cid) { [weak self] in self?.toggleCall(c.id) }
            y += 23
            if openCalls.contains(c.id) { y = result(c, x: x + 34, y: y, width: w - 34) }
        }
        return y
    }

    /// What Solanum told Claude about tabs it opened: a line each, as a tool call's ("⧉ qa runs · exited 0 after 23.1s"),
    /// in green or red; a click shows all of what was sent.
    private func drawTabNotices(_ notices: [ChatCards.TabNotice], id itemID: String, x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        var y = y0
        for (n, t) in notices.enumerated() {
            let id = "notice.\(itemID).\(n)"
            let open = openCalls.contains(id)
            let failed = !t.ended && (t.exit ?? 0) != 0
            let title = t.title.isEmpty ? t.tab : t.title
            let outcome = " · " + t.outcome
            let bold = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
            let tw = PageCanvas.textWidth(title, bold), ow = PageCanvas.textWidth(outcome, Self.monoFont)
            let cmd = t.command.map { "  " + ($0.split(separator: "\n").first.map(String.init) ?? $0) } ?? ""
            let cw = min(PageCanvas.textWidth(cmd, Self.monoFont), max(0, w - 94 - tw - ow))
            let r = NSRect(x: x, y: y, width: 50 + tw + ow + cw + 24, height: 26)
            fill(r, th.foreground.withAlphaComponent(hover == id ? 0.09 : 0.05), radius: 7)
            stroke(r, th.foreground.withAlphaComponent(0.08), radius: 7)
            symbol("macwindow", NSRect(x: r.minX + 8, y: r.minY, width: 14, height: 26), th.dimText, size: 10)
            dot(t.ended ? th.dimText : failed ? th.ansi[1] : th.ansi[2], x: r.minX + 32, midY: r.midY)
            var tx = r.minX + 44
            text(title, bold, th.foreground.withAlphaComponent(0.9), x: tx, y: r.minY + 5, width: tw + 1)
            tx += tw
            text(outcome, Self.monoFont, failed ? th.ansi[1] : th.dimText, x: tx, y: r.minY + 5, width: ow + 1)
            tx += ow
            if cw > 0 { text(cmd, Self.monoFont, th.dimText.withAlphaComponent(0.75), x: tx, y: r.minY + 5, width: cw) }
            symbol(open ? "chevron.down" : "chevron.right", NSRect(x: r.maxX - 20, y: r.minY, width: 12, height: 26), th.dimText, size: 8.5, weight: .semibold)
            hit(r, id) { [weak self] in
                guard let self else { return }
                if self.openCalls.contains(id) { self.openCalls.remove(id) } else { self.openCalls.insert(id) }
                self.resize(stickToBottom: false)
            }
            y = r.maxY + 4
            if open {
                // All of it, as Claude got it, the tab's last lines indented under it.
                let a = MarkdownLite.wrappedMono("[Solanum] " + t.text, font: Self.monoFont, color: th.dimText)
                let ah = attributedHeight(a, width: w - 30)
                let box = NSRect(x: x + 14, y: y, width: w - 14, height: ah + 12)
                fill(box, th.foreground.withAlphaComponent(0.05), radius: 6)
                drawAttributed(a, x: box.minX + 8, y: box.minY + 6, width: box.width - 16)
                messageRects.append((box, t.text))
                y = box.maxY + 6
            }
        }
        return y
    }

    /// A call's result: its first 14 lines (all of them on asking), wrapped.
    private func result(_ c: ChatTool, x: CGFloat, y: CGFloat, width w: CGFloat) -> CGFloat {
        guard let res = c.result else { return y }
        let all = res.split(separator: "\n", omittingEmptySubsequences: false)
        let whole = fullResults.contains(c.id)
        let shown = (whole ? Array(all) : Array(all.prefix(14))).joined(separator: "\n")
        let a = MarkdownLite.wrappedMono(shown, font: Self.monoFont, color: th.dimText)
        let ah = attributedHeight(a, width: w - 16)
        let more = all.count > 14 && !whole
        let box = NSRect(x: x, y: y, width: w, height: ah + 10 + (more ? 22 : 0))
        fill(box, th.foreground.withAlphaComponent(0.05), radius: 6)
        drawAttributed(a, x: box.minX + 8, y: box.minY + 5, width: box.width - 16)
        if more {
            let label = "Show all \(all.count) lines"
            let lr = NSRect(x: box.minX + 8, y: box.maxY - 20, width: PageCanvas.textWidth(label, Self.smallFont) + 4, height: 18)
            text(label, Self.smallFont, hover == "all." + c.id ? th.foreground : th.accent, x: lr.minX, y: lr.minY, width: lr.width)
            hit(lr, "all." + c.id) { [weak self] in
                self?.fullResults.insert(c.id)
                self?.resize(stickToBottom: false)
            }
        }
        return box.maxY + 6
    }

    /// Dev aid: every tool group open, and every call's result.
    func devOpenAll() {
        for item in items { if case .tools(let calls) = item.kind { openGroups.insert(item.id); calls.forEach { openCalls.insert($0.id) } } }
        for item in items { if case .solanum = item.kind { (0..<8).forEach { openCalls.insert("notice.\(item.id).\($0)") } } }
        for item in items where summaries[item.id] != nil { openCalls.insert("compact." + item.id) }
        resize(stickToBottom: false)
    }

    private func toggleGroup(_ id: String) {
        if openGroups.contains(id) { openGroups.remove(id) } else { openGroups.insert(id) }
        resize(stickToBottom: false)
    }

    private func toggleCall(_ id: String) {
        if openCalls.contains(id) { openCalls.remove(id) } else { openCalls.insert(id) }
        resize(stickToBottom: false)
    }

    /// Right-click: copy the message under the pointer, or the whole conversation.
    override func rightMouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let menu = NSMenu()
        if let t = selectedText {
            menu.addItem(ActionMenuItem("Reply") { [weak self] in self?.replyToSelection() })
            menu.addItem(ActionMenuItem("Copy") { Self.copy(t) })
        } else if let s = replySpots.last(where: { $0.rect.contains(p) }) {
            menu.addItem(ActionMenuItem("Reply") { [weak self] in self?.chat?.reply(s.text, worker: s.worker) })
        }
        if let m = messageRects.last(where: { $0.0.contains(p) }) {
            menu.addItem(ActionMenuItem("Copy Message") { Self.copy(m.1) })
        }
        menu.addItem(ActionMenuItem("Copy Conversation") { [weak self] in self.map { Self.copy($0.transcriptText) } })
        if let c = chat?.controller {
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem("Show Terminal") { c.showTerminal() })
        }
        NSMenu.popUpContextMenu(menu, with: e, for: self)
    }

    /// A sent picture, opened in the Mac's viewer (from a copy in the temporary folder).
    static func openPicture(_ data: Data?, name: String) {
        guard let data else { return }
        let ext = data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "png" : data.starts(with: [0xFF, 0xD8]) ? "jpg"
            : data.starts(with: [0x47, 0x49, 0x46]) ? "gif" : "webp"
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("solanum-chat-\(name.prefix(48)).\(ext)")
        guard (try? data.write(to: url)) != nil else { return }
        NSWorkspace.shared.open(url)
    }

    static func copy(_ s: String) {
        AgentChats.clipboard.clearContents()
        AgentChats.clipboard.setString(s, forType: .string)
    }

    /// With its bold, lists and links for apps that take them (mail, Teams, a document); the words alone for the rest.
    static func copy(_ s: String, html: String) {
        let pb = AgentChats.clipboard
        pb.declareTypes([.html, .string], owner: nil)
        pb.setString(html, forType: .html)
        pb.setString(s, forType: .string)
    }

    /// The conversation as text: each message, the tool calls in a line.
    var transcriptText: String {
        items.map { item -> String in
            switch item.kind {
            case .user(let t): return "❯ " + t
            case .assistant(let t): return t
            case .tools(let calls): return "(" + ChatLog.groupSummary(calls) + ")"
            case .brief(let t): return "Brief: " + t
            case .solanum(let t): return t
            case .notice(let t): return "— " + t + " —"
            case .output(let t): return "⎿ " + t
            case .plan(let p): return "Plan: " + p.workers.map { "\($0.name): \($0.task)" }.joined(separator: "\n") + (p.keep.isEmpty ? "" : "\nKept here: " + p.keep)
            case .started(let names): return "Started " + names.joined(separator: ", ")
            }
        }.joined(separator: "\n\n")
    }

    // MARK: Cards

    /// Lays out a card's contents twice: measured (for the card behind them), then drawn.
    func twice(_ top: CGFloat, _ body: (Bool, CGFloat) -> CGFloat, card: (NSRect) -> Void, x: CGFloat, width: CGFloat) -> CGFloat {
        let h = body(false, top)
        let r = NSRect(x: x, y: top, width: width, height: h)
        card(r)
        if !measuring { _ = body(true, top) }
        return r.maxY
    }

    /// A Lead's proposed split: a row for each worker (its name, where it works, why it's a worker), one for what the
    /// Lead keeps, and Start, Keep it all here, Edit plan.
    private func drawPlan(_ plan: ChatPlan, x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        let state = chat?.controller?.planState[plan.id]
        let inner = w - 40
        let nameW = max(92, (plan.workers.map { PageCanvas.textWidth($0.name, Self.nameFont) }.max() ?? 0) + 18)
        return twice(y0, { draw, top in
            var y = top + 16
            if draw {
                let tw = text("Plan", Self.boldFont, th.foreground, x: x + 20, y: y, width: inner)
                let n = plan.workers.count
                text("\(n) worker\(n == 1 ? "" : "s")" + (plan.keep.isEmpty ? "" : ", 1 kept here") + (plan.handoff.isEmpty ? "" : " · with a handoff of \(plan.handoff.split(separator: "\n").count) lines"), Self.smallFont, th.dimText, x: x + 28 + tw, y: y + 1.5, width: inner - tw)
            }
            y += 32
            func row(_ name: String, badge draw: () -> CGFloat, reason: String) {
                let tw = text(name, Self.nameFont, look.colors[name]?.text ?? th.foreground, x: x + 20, y: y + 1, width: nameW - 8)
                nameHit(name, NSRect(x: x + 20, y: y, width: tw, height: 20))
                let bw = draw()
                text(reason, Self.smallFont, th.dimText, x: x + 20 + nameW + bw + 12, y: y + 2, width: max(0, inner - nameW - bw - 12))
            }
            // Each worker on a line: where it works (its own worktree and branch, or the Lead's folder and its files) and why
            // it's a worker of its own.
            for wk in plan.workers {
                if draw {
                    let chip = ChatText.planChip(wk, in: plan)
                    row(wk.name, badge: {
                        badge(chip.text, symbol: chip.own ? "arrow.triangle.branch" : "rectangle.split.2x1", color: chip.own ? Self.branchTint : Self.sharedTint,
                              x: x + 20 + nameW, y: y, maxWidth: max(120, (inner - nameW) * 0.55))
                    }, reason: ChatText.why(wk))
                }
                y += 30
            }
            if !plan.keep.isEmpty {
                if draw { row("Lead", badge: { badge("kept here", color: nil, x: x + 20 + nameW, y: y) }, reason: plan.keep.replacingOccurrences(of: "\n", with: " ")) }
                y += 30
            }
            y += 4
            if let state {
                if draw { text(state, Self.smallFont, th.foreground, x: x + 20, y: y + 2, width: inner) }
                y += 24
            } else if plan.answered {
                if draw { text("Answered", Self.smallFont, th.dimText, x: x + 20, y: y + 2, width: inner) }
                y += 24
            } else {
                if draw, let c = chat?.controller {
                    var bx = x + 20
                    let n = plan.workers.count
                    bx += button("Start \(n) worker\(n == 1 ? "" : "s")", id: "plan.start." + plan.id, x: bx, y: y, height: 30, style: .primary) { [weak c] in c?.startPlan(plan) } + 8
                    bx += button("Keep it all here", id: "plan.keep." + plan.id, x: bx, y: y, height: 30, style: .secondary) { [weak c] in c?.keepPlan(plan) } + 8
                    _ = button("Edit plan", id: "plan.edit." + plan.id, x: bx, y: y, height: 30, style: .secondary) { [weak c] in c?.editPlan() }
                }
                y += 30
            }
            return y + 18 - top
        }, card: plainCard, x: x, width: w)
    }

    /// The user started a plan from its card: its workers, each with its state's dot, and Undo.
    private func drawStarted(_ names: [String], id: String, x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        let c = chat?.controller
        let live = names.filter { c?.workerTab($0) != nil }
        return twice(y0, { draw, top in
            var y = top + 16
            if draw {
                var tx = x + 18
                tx += solanumBadge(x: tx, y: y) + 10
                let title = "Started \(names.count) worker\(names.count == 1 ? "" : "s")"
                tx += text(title, Self.boldFont, th.foreground, x: tx, y: y + 1, width: w - (tx - x) - 80) + 8
                text("in tabs beside this one", Self.smallFont, th.dimText, x: tx, y: y + 2.5, width: max(0, w - (tx - x) - 90))
                if !live.isEmpty, let c {
                    button("Undo", id: "undo." + id, x: x + w - 16, y: y - 4, height: 28, style: .secondary, rightAligned: true) { [weak c] in c?.undoStart(live) }
                }
            }
            y += 34
            var cx = x + 18
            for name in names {
                let cw = PageCanvas.textWidth(name, Self.smallFont) + 34
                if cx + cw > x + w - 16, cx > x + 18 {
                    cx = x + 18
                    y += 34
                }
                if draw {
                    let r = NSRect(x: cx, y: y, width: cw, height: 26)
                    let cid = "thread." + name
                    fill(r, th.foreground.withAlphaComponent(hover == cid ? 0.1 : 0.05), radius: 13)
                    stroke(r, th.foreground.withAlphaComponent(0.12), radius: 13)
                    dot(c?.workerColor(name) ?? th.dimText, x: r.minX + 11, midY: r.midY)
                    text(name, Self.smallFont, look.colors[name]?.text ?? th.foreground, x: r.minX + 24, y: r.minY + 4.5, width: cw - 26)
                    if look.colors[name] != nil { nameHit(name, r) } else if live.contains(name), let c { hit(r, cid) { [weak c] in c?.openThread(name) } }
                }
                cx += cw + 8
            }
            return y + 26 + 16 - top
        }, card: plainCard, x: x, width: w)
    }

    /// Workers' reports: for each, its branch and lines, the facts (files, commits, whether it merges, tokens), its
    /// last message, and Merge, Diff, Open worker (or what became of it), and Filter to it.
    /// Solanum's notices and reports, parsed once (each pass parsed every one in the conversation again).
    private var noticesCache: [String: [ChatCards.TabNotice]] = [:]
    private var reportCache: [String: ChatCards.Report] = [:]
    private func parsedNotices(_ body: String) -> [ChatCards.TabNotice] {
        if let n = noticesCache[body] { return n }
        let n = ChatCards.tabNotices(body)
        if noticesCache.count > 2000 { noticesCache = [:] }
        noticesCache[body] = n
        return n
    }
    private func parsedReport(_ body: String) -> ChatCards.Report {
        if let r = reportCache[body] { return r }
        let r = ChatCards.report(body)
        if reportCache.count > 2000 { reportCache = [:] }
        reportCache[body] = r
        return r
    }

    private func drawReport(_ report: ChatCards.Report, id: String, x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        let c = chat?.controller
        let inner = w - 40
        let names = report.workers.map(\.name)
        let running = (c?.liveWorkers ?? []).filter { !names.contains($0) && c?.workerStatus($0) == .working }.sorted()
        // One worker's is all its own: in its color, headed by its chip.
        let alone = names.count == 1 && look.colors[names[0]] != nil
        return twice(y0, { draw, top in
            var y = top + (alone ? 14 : 16)
            if draw, !alone {
                var tx = x + 20
                tx += solanumBadge(x: tx, y: y) + 10
                let n = report.workers.count
                let title = n == 1 ? "\(names[0]) finished" : "\(n) workers finished"
                tx += text(title, Self.boldFont, th.foreground, x: tx, y: y + 1, width: inner - (tx - x)) + 10
                if let s = ChatCards.stillRunning(running) {
                    text(s, Self.smallFont, th.dimText, x: tx, y: y + 2.5, width: max(0, x + w - 20 - tx))
                }
            }
            if !alone { y += 30 }
            if !report.notes.isEmpty {
                let a = MarkdownLite.inline(report.notes, font: Self.smallFont, color: th.dimText)
                y += (draw ? drawAttributed(a, x: x + 20, y: y, width: inner) : attributedHeight(a, width: inner)) + 8
            }
            for wk in report.workers {
                let sectionTop = y
                if !alone {
                    if draw { line(y, from: x + 20, to: x + w - 20, th.foreground.withAlphaComponent(0.1)) }
                    y += 14
                }
                let tx0 = alone ? x + 20 : x + 34, room = alone ? inner : inner - 14
                let state = c?.workerState[wk.name]
                y = reportHead(wk, state: state, draw: draw, x: look.colors[wk.name] == nil ? x + 20 : tx0, y: y, width: room)
                let facts = ChatCards.factsLine(wk, claims: c?.workerTab(wk.name)?.worker?.claims ?? [])
                if !facts.isEmpty {
                    let a = NSAttributedString(string: facts, attributes: [.font: Self.smallFont, .foregroundColor: th.dimText])
                    y += (draw ? drawAttributed(a, x: tx0, y: y, width: room) : attributedHeight(a, width: room)) + 8
                }
                if !wk.summary.isEmpty {
                    // Its first paragraph; the rest on asking.
                    let key = id + "." + wk.name
                    let paras = wk.summary.components(separatedBy: "\n\n")
                    let whole = fullSummaries.contains(key) || paras.count == 1
                    let shown = whole ? wk.summary : paras[0]
                    y += MarkdownLite.draw(shown, in: self, x: tx0, y: y, width: room, measuring: !draw,
                                           thread: threadText(key, shown, turn: wk.name, isMessage: false)) + 6
                    if !whole {
                        let label = "Show the rest"
                        if draw {
                            let lr = NSRect(x: tx0, y: y, width: PageCanvas.textWidth(label, Self.smallFont) + 4, height: 18)
                            text(label, Self.smallFont, hover == "more." + key ? th.foreground : th.accent, x: lr.minX, y: lr.minY, width: lr.width)
                            hit(lr, "more." + key) { [weak self] in
                                self?.fullSummaries.insert(key)
                                self?.resize(stickToBottom: false)
                            }
                        }
                        y += 24
                    }
                }
                // Its buttons, the last but Discard showing only what's about it, here, whether or not it's still around.
                let filters = look.colors[wk.name] != nil, name = wk.name
                var buttons: [(title: String, id: String, style: ButtonStyle, action: () -> Void)] = []
                if let c, state == nil, c.liveWorkers.contains(name) {
                    if wk.branch != nil, wk.commits > 0, wk.mergeable {
                        buttons.append(("Merge into " + (wk.into ?? "your branch"), "merge." + name, .primary, { [weak c] in c?.act(.merge, on: name) }))
                    }
                    buttons.append(("Diff", "diff." + name, .secondary, { [weak c] in c?.act(.diff, on: name) }))
                    buttons.append((ChatFocus.openWorker, "thread." + name, .secondary, { [weak c] in c?.openThread(name) }))
                    if wk.branch != nil {
                        let armed = c.arming == name
                        buttons.append((armed ? "Discard its work?" : "Discard", "discard." + name, armed ? .danger : .plain, { [weak c] in c?.act(.discard, on: name) }))
                    }
                }
                func width(_ title: String) -> CGFloat { PageCanvas.textWidth(title, .systemFont(ofSize: 12, weight: .semibold)) + 24 }
                var bx = tx0
                if let state, c != nil {
                    let sw = PageCanvas.textWidth(state, Self.smallFont)
                    if draw { text(state, Self.smallFont, th.foreground, x: tx0, y: y + (filters ? 5 : 4), width: room) }
                    bx += filters ? min(sw, room) + 14 : 0
                }
                if c != nil, filters {
                    // Without its name where there's no room for that.
                    let long = ChatFocus.filterTo(name, shown: focus == name, short: false)
                    let short = buttons.reduce(bx - tx0 + width(long)) { $0 + width($1.title) + 8 } > room
                    buttons.insert((ChatFocus.filterTo(name, shown: focus == name, short: short), "filter." + name, .secondary, { [weak self] in
                        self?.chat?.focus(on: self?.focus == name ? nil : name)
                    }), at: wk.branch != nil && !buttons.isEmpty ? buttons.count - 1 : buttons.count)
                }
                for b in buttons {
                    // On another line when that's still too much.
                    if bx > tx0, bx + width(b.title) > tx0 + room { bx = tx0; y += 34 }
                    if draw { button(b.title, id: b.id, x: bx, y: y, height: 28, style: b.style, action: b.action) }
                    bx += width(b.title) + 8
                }
                if !buttons.isEmpty { y += 36 } else if state != nil, c != nil { y += 28 }
                y += 4
                if draw, !alone { threadBar(wk.name, sectionTop + 10, y) }
                if draw, !wk.summary.isEmpty {
                    replySpots.append(ReplySpot(rect: NSRect(x: x, y: sectionTop, width: w, height: y - sectionTop), id: id + "." + wk.name, text: wk.summary, worker: wk.name, hovers: false))
                }
            }
            return y + 10 - top
        }, card: { [weak self] r in
            guard let self else { return }
            if alone { self.workerCard(r, names[0]) } else if self.look.colors.isEmpty { self.tintedCard(r, AgentStatus.done.color) } else { self.plainCard(r) }
        }, x: x, width: w)
    }

    /// A worker's row in its report: its chip, "Finished", its branch and lines (its name by its state's dot in a chat that
    /// hasn't read whose it is yet); the branch on a line of its own when there's no room for it. The y under it.
    private func reportHead(_ wk: ChatCards.Report.Worker, state: String?, draw: Bool, x: CGFloat, y: CGFloat, width w: CGFloat) -> CGFloat {
        // Once it's left the project, that rather than that it finished.
        let gone = look.gone[wk.name], word = gone?.word ?? "Finished"
        let color: NSColor = gone != nil || state == "Discarded" ? th.dimText : state == "Merged" ? th.accent : AgentStatus.done.color
        let stat = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let added = "+\(wk.added)", removed = " −\(wk.removed)"
        let statW = wk.added + wk.removed > 0 ? PageCanvas.textWidth(added, stat) + PageCanvas.textWidth(removed, stat) + 12 : 0
        let place = wk.branch ?? (wk.shared ? "Lead's folder" : nil)
        let placeW = place.map { PageCanvas.textWidth($0, Self.badgeFont) + 18 } ?? 0
        let nameW = PageCanvas.textWidth(wk.name, Self.boldFont) + 34, doneW = PageCanvas.textWidth(word, Self.smallFont)
        // A second line for what the first has no room for: the branch, then its lines too; "Finished" goes last, to its dot.
        let headW = nameW + 10 + 13 + doneW + 12
        let statBelow = statW > 0 && headW + statW > w, below = place != nil && headW + placeW + statW > w || statBelow
        let says = headW - 12 <= w
        guard draw else { return y + (below ? 52 : 30) }
        var tx = x
        if look.colors[wk.name] != nil {
            tx += workerChip(wk.name, x: tx, y: y, maxWidth: w - 17) + 10
            dot(color, x: tx, midY: y + 11.5)
            tx += 13 + (says ? 12 : 0) + (!says ? 0 : text(word, Self.smallFont, th.foreground.withAlphaComponent(gone == nil ? 0.85 : 0.6), x: tx + 13, y: y + 3.5, width: doneW + 1))
        } else {
            dot(color, x: tx, midY: y + 12)
            tx += 14 + text(wk.name, Self.boldFont, th.foreground, x: tx + 14, y: y + 3, width: w - statW - 14) + 12
        }
        if let place {
            let px = below ? x : tx, py = below ? y + 27 : y + 3
            let pw = min(placeW, x + w - px - (statBelow ? statW : 0))
            symbol(wk.branch != nil ? "arrow.triangle.branch" : "rectangle.split.2x1", NSRect(x: px, y: py - 1, width: 13, height: 19), th.dimText, size: 10, weight: .semibold)
            text(place, Self.badgeFont, th.dimText, x: px + 17, y: py + 1, width: pw - 17)
            if !below { tx += pw + 12 }
            if statBelow { tx = px + pw + 12 }
        } else if statBelow {
            tx = x
        }
        if statW > 0 {
            let sy = statBelow ? y + 27 : y + 3.5
            text(added, stat, th.ansi[2], x: tx, y: sy, width: 80)
            text(removed, stat, th.ansi[1], x: tx + PageCanvas.textWidth(added, stat), y: sy, width: 80)
        }
        return y + (below ? 52 : 30)
    }

    /// A question Claude Code is asking on its screen, as a card at the end of the conversation. A permission prompt
    /// says what Claude wants to do ("Claude wants to run a command"), the command or file in a code box, and its options
    /// as buttons in a row ("Allow once" the main one); Claude's own question (AskUserQuestion) is its words, then each
    /// option with what it means; another menu, its text and an option a row; no menu, what's on screen and Answer in
    /// the Terminal. Once answered, it shows the answer in place of its options until Claude Code moves on.
    private func drawQuestion(_ q: ChatAsk.Question, x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        let c = chat?.controller
        let inner = w - 40
        let who = c?.paneIsWorker ?? c?.agentName ?? "Claude", agent = c?.agent.name ?? "Claude Code"
        let answer = answering.flatMap { $0.question == q ? $0.answer : nil }
        return twice(y0, { draw, top in
            var y = top + 16
            if let name = questionWorker {
                if draw { workerChip(name, x: x + 20, y: y - 2, maxWidth: inner) }
                y += 31
            }
            // What it's about: a permission's sentence, the question's own words, or "Claude is asking".
            let title: String
            if q.kind == .permission, let action = q.action { title = "\(who) wants to \(action)" }
            else if !q.title.isEmpty { title = q.title }
            else { title = q.options.isEmpty ? "\(agent) is waiting for you in the terminal" : "\(who) is asking" }
            if q.kind == .choice {
                // AskUserQuestion: who's asking, and its header chip.
                if draw {
                    dot(AgentStatus.waiting.color, x: x + 20, midY: y + 9)
                    let lw = text("\(who) asks", Self.smallFont, th.dimText, x: x + 34, y: y + 1, width: inner - 14)
                    if !q.header.isEmpty { badge(q.header, color: AgentStatus.waiting.color, x: x + 34 + lw + 10, y: y - 1, maxWidth: inner - lw - 30) }
                }
                y += 28
                let a = NSAttributedString(string: title, attributes: [.font: Self.boldFont, .foregroundColor: th.foreground])
                y += (draw ? drawAttributed(a, x: x + 20, y: y, width: inner) : attributedHeight(a, width: inner)) + 12
            } else {
                let a = NSAttributedString(string: title, attributes: [.font: Self.boldFont, .foregroundColor: th.foreground])
                let th0 = attributedHeight(a, width: inner - 14)
                if draw {
                    dot(AgentStatus.waiting.color, x: x + 20, midY: y + 9.5)
                    drawAttributed(a, x: x + 34, y: y, width: inner - 14)
                }
                y += max(20, th0) + 10
            }
            if !q.code.isEmpty {
                let code = MarkdownLite.wrappedMono(q.code.joined(separator: "\n"), font: .monospacedSystemFont(ofSize: 13, weight: .regular), color: th.foreground)
                let ch = attributedHeight(code, width: inner - 28)
                let box = NSRect(x: x + 20, y: y, width: inner, height: ch + 22)
                if draw {
                    fill(box, th.isDark ? NSColor.black.withAlphaComponent(0.3) : th.foreground.withAlphaComponent(0.06), radius: 8)
                    drawAttributed(code, x: box.minX + 14, y: box.minY + 11, width: inner - 28)
                }
                y = box.maxY + 12
            }
            if !q.context.isEmpty {
                let a = NSAttributedString(string: q.context, attributes: [.font: Self.smallFont, .foregroundColor: th.dimText])
                y += (draw ? drawAttributed(a, x: x + 20, y: y, width: inner) : attributedHeight(a, width: inner)) + 12
            }
            if q.kind == .other, q.title.isEmpty || q.options.isEmpty {
                // Read no other way: what's on screen above it.
                for l in q.text where l != q.title {
                    if l.isEmpty { y += 8; continue }
                    let a = MarkdownLite.wrappedMono(l, font: Self.monoFont, color: th.foreground.withAlphaComponent(0.85))
                    y += (draw ? drawAttributed(a, x: x + 20, y: y, width: inner) : attributedHeight(a, width: inner)) + 2
                }
                y += 8
            }
            if let answer {
                // Answered: what was picked, in place of the options, until Claude Code moves on.
                if draw {
                    let bw = badge(answer, symbol: "checkmark", color: th.accent, x: x + 20, y: y + 2, maxWidth: inner)
                    text("Sent to \(agent)", Self.smallFont, th.dimText, x: x + 20 + bw + 10, y: y + 4, width: inner - bw - 10)
                }
                return y + 24 + 16 - top
            }
            if q.options.isEmpty {
                // Nothing to press here: the way to answer, as a button.
                if draw {
                    button(c?.isCodex == true ? "Open Terminal" : "Answer in the Terminal", id: "terminal", x: x + 20, y: y, height: 30, symbol: "terminal", style: .primary) { [weak c] in c?.showTerminal() }
                }
                return y + 30 + 16 - top
            }
            if q.kind == .permission {
                // Its options in a row (onto another when they don't fit), the first the main one.
                let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
                var bx = x + 20
                for (i, o) in q.options.enumerated() {
                    let short = ChatCards.shortLabel(o.label)
                    let bw = PageCanvas.textWidth(short, font) + 24
                    if bx + bw > x + w - 20, bx > x + 20 {
                        bx = x + 20
                        y += 36
                    }
                    if draw { button(short, id: "answer." + o.key, x: bx, y: y, height: 30, style: i == 0 ? .primary : .secondary) { [weak c] in c?.answer(o.key, expected: q) } }
                    bx += bw + 8
                }
                y += 42
            } else {
                // An option a row: its number, its words, and under them what it means.
                for o in q.options {
                    let id = "answer." + o.key
                    let shown = o.key.hasPrefix("nav:") ? "" : o.key
                    let lx: CGFloat = shown.isEmpty ? 12 : 34
                    let detail = o.detail.isEmpty ? nil : NSAttributedString(string: o.detail, attributes: [.font: Self.smallFont, .foregroundColor: th.dimText])
                    let dh = detail.map { attributedHeight($0, width: inner - lx - 12) + 2 } ?? 0
                    let br = NSRect(x: x + 20, y: y, width: inner, height: 32 + dh)
                    if draw {
                        let selected = c?.isCodex == true && o.selected
                        let color = selected ? th.accent : th.foreground
                        fill(br, color.withAlphaComponent(selected ? 0.20 : hover == id ? 0.14 : 0.07), radius: 7)
                        stroke(br, color.withAlphaComponent(selected ? 0.7 : 0.1), radius: 7)
                        if !shown.isEmpty {
                            let nr = NSRect(x: br.minX + 8, y: br.minY + 7, width: 18, height: 18)
                            fill(nr, th.foreground.withAlphaComponent(0.08), radius: 5)
                            text(shown, Self.badgeFont, th.dimText, x: nr.minX, y: nr.minY + 1.5, width: nr.width, align: .center)
                        }
                        text(o.label, q.kind == .choice ? Self.boldFont.withSize(13.5) : Self.bodyFont, th.foreground, x: br.minX + lx, y: br.minY + 7, width: br.width - lx - 12)
                        if let detail { drawAttributed(detail, x: br.minX + lx, y: br.minY + 27, width: inner - lx - 12) }
                        hit(br, id) { [weak c] in c?.answer(o.key, expected: q) }
                    }
                    y += br.height + 6
                }
                y += 6
            }
            // The other ways to answer: a number, words of your own where it takes them, the terminal.
            let numbers = q.options.allSatisfy { Int($0.key) != nil } && q.options.count > 1 ? "Press 1–\(q.options.count), " : ""
            let words = q.takesWords ? "type your own answer below, " : ""
            var lead = c?.isCodex == true && q.kind == .choice ? "↑ ↓ move · Return choose · Esc back · " : numbers + words + "or "
            lead = lead.prefix(1).uppercased() + lead.dropFirst()
            let link = "answer in the terminal"
            if draw {
                let lw = PageCanvas.textWidth(lead, Self.smallFont)
                text(lead, Self.smallFont, th.dimText, x: x + 20, y: y - 4, width: lw + 2)
                let lr = NSRect(x: x + 20 + lw, y: y - 4, width: PageCanvas.textWidth(link, Self.smallFont) + 2, height: 18)
                text(link, Self.smallFont, hover == "terminal" ? th.foreground : th.dimText, x: lr.minX, y: lr.minY, width: lr.width)
                hit(lr, "terminal") { [weak c] in c?.showTerminal() }
            }
            return y + 14 + 12 - top
        }, card: { [weak self] r in self?.tintedCard(r, AgentStatus.waiting.color) }, x: x, width: w)
    }

    /// A question answered from the chat, settled into a line where it was asked: what was picked, and what about.
    private func drawSettled(_ s: Settled, x: CGFloat, y: CGFloat, width w: CGFloat) -> CGFloat {
        let r = NSRect(x: x, y: y, width: w, height: 24)
        guard !measuring, visible(r) else { return r.maxY }
        symbol("checkmark.circle.fill", NSRect(x: x, y: y + 2, width: 16, height: 20), AgentStatus.waiting.color.withAlphaComponent(0.8), size: 12)
        let aw = text(s.answer, NSFont.systemFont(ofSize: 12.5, weight: .semibold), th.foreground.withAlphaComponent(0.85), x: x + 20, y: y + 4, width: w - 20)
        text("· " + s.about, Self.smallFont, th.dimText, x: x + 26 + aw, y: y + 4, width: w - aw - 26)
        return r.maxY
    }

    // MARK: Text

    func attributedHeight(_ a: NSAttributedString, width: CGFloat) -> CGFloat {
        let key = HeightKey(text: a, width: width)
        if let h = heights[key] { return h }
        let h = ceil(a.boundingRect(with: NSSize(width: max(1, width), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        if heights.count > 5000 { heights = [:] }
        heights[key] = h
        return h
    }

    /// Heights worked out before, by text (its attributes too) and width: every pass lays out the whole conversation
    /// (twice for a card, and again for the header's blur), and a long block took milliseconds each time (a worker's
    /// report, its screen's last lines and all, made a scroll stutter).
    private struct HeightKey: Hashable {
        let text: NSAttributedString
        let width: CGFloat
    }
    private var heights: [HeightKey: CGFloat] = [:]

    @discardableResult
    func drawAttributed(_ a: NSAttributedString, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        let h = attributedHeight(a, width: width)
        let r = NSRect(x: x, y: y, width: width, height: h)
        guard !measuring else { return h }
        // Kept for selecting; what's selected in it is lit behind the text.
        let i = runs.count
        runs.append((r, a))
        runKinds.append(runKind)
        runWorkers.append(runWorker)
        let tagged = drawsTag
        let found = findIn(run: i, a.string)
        // (A chip's a little taller than its line.)
        if visible(tagged ? r.insetBy(dx: 0, dy: -3) : r) {
            if tagged { drawTag(a, drawLayout(a, width: width).lm, in: r) }
            if !found.isEmpty, let l = layout(i) {
                for f in found {
                    let glyphs = l.lm.glyphRange(forCharacterRange: f.range, actualCharacterRange: nil)
                    (f.current ? th.ansi[3].withAlphaComponent(0.75) : th.ansi[3].withAlphaComponent(0.3)).setFill()
                    l.lm.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: l.tc) { rect, _ in
                        NSBezierPath(roundedRect: NSRect(x: rect.minX + r.minX - 1, y: rect.minY + r.minY, width: max(rect.width, 3) + 2, height: rect.height),
                                     xRadius: 3, yRadius: 3).fill()
                    }
                }
            }
            if let range = selected(in: i), let l = layout(i) {
                let glyphs = l.lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                th.accent.withAlphaComponent(th.isDark ? 0.38 : 0.28).setFill()
                l.lm.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: l.tc) { rect, _ in
                    NSRect(x: rect.minX + r.minX, y: rect.minY + r.minY, width: max(rect.width, 3), height: rect.height).fill()
                }
            }
            // Laid out once, and only the lines in the part being redrawn drawn: a.draw laid all of it out again on
            // every pass.
            let l = drawLayout(a, width: width)
            let part = dirty.intersection(r).offsetBy(dx: -r.minX, dy: -r.minY)
            let glyphs = l.lm.glyphRange(forBoundingRect: part, in: l.tc)
            l.lm.drawBackground(forGlyphRange: glyphs, at: r.origin)
            l.lm.drawGlyphs(forGlyphRange: glyphs, at: r.origin)
        }
        return h
    }

    /// Text laid out to draw, by text and width (as `heights`).
    private var drawLayouts: [HeightKey: (storage: NSTextStorage, lm: NSLayoutManager, tc: NSTextContainer)] = [:]

    func drawLayout(_ a: NSAttributedString, width: CGFloat) -> (storage: NSTextStorage, lm: NSLayoutManager, tc: NSTextContainer) {
        let key = HeightKey(text: a, width: width)
        if let l = drawLayouts[key] { return l }
        let storage = NSTextStorage(attributedString: a)
        let lm = NSLayoutManager(), tc = NSTextContainer(size: NSSize(width: max(1, width), height: .greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        lm.ensureLayout(for: tc)
        if drawLayouts.count > 400 { drawLayouts = [:] }
        drawLayouts[key] = (storage, lm, tc)
        return (storage, lm, tc)
    }
}

/// Markdown as Claude writes it, drawn simply: paragraphs, headings, lists, quotes, rules and fenced code, with bold,
/// italics, inline code and links within lines.
enum MarkdownLite {
    /// Parsed before, by text, font, color and theme: every pass of the chat (each frame of a scroll, and again for the
    /// header's blur) went through every message's markdown again.
    private struct InlineKey: Hashable { let s: String, font: NSFont, color: NSColor, theme: String }
    private static var inlineCache: [InlineKey: NSAttributedString] = [:]

    static func inline(_ s: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let key = InlineKey(s: s, font: font, color: color, theme: Config.shared.themeName)
        if let a = inlineCache[key] { return a }
        let a = parseInline(s, font: font, color: color)
        // A theme being edited changes its colors under the same name: not kept.
        if ThemeLibrary.draft != nil { return a }
        if inlineCache.count > 4000 { inlineCache = [:] }
        inlineCache[key] = a
        return a
    }

    private static func parseInline(_ s: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let parsed = (try? NSAttributedString(markdown: s, options: .init(allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                                         failurePolicy: .returnPartiallyParsedIfPossible)))
            ?? NSAttributedString(string: s)
        let th = Config.shared.theme
        let para = NSMutableParagraphStyle()
        // Body text at 14 on about 22 points a line.
        para.lineSpacing = font.pointSize >= 14 ? 5 : 3
        parsed.enumerateAttributes(in: NSRange(location: 0, length: parsed.length)) { attrs, range, _ in
            var f = font
            var c = color
            var extra: [NSAttributedString.Key: Any] = [:]
            if let raw = attrs[.inlinePresentationIntent] as? NSNumber {
                let intent = InlinePresentationIntent(rawValue: raw.uintValue)
                if intent.contains(.code) {
                    f = .monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
                    extra[.backgroundColor] = th.foreground.withAlphaComponent(0.09)
                }
                if intent.contains(.code) || intent.contains(.stronglyEmphasized) { extra[.chatStrong] = true }
                if intent.contains(.stronglyEmphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
                if intent.contains(.emphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
                if intent.contains(.strikethrough) { extra[.strikethroughStyle] = 1 }
            }
            if let link = attrs[.link] {
                c = th.accent
                extra[.link] = link
            }
            var a: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: c, .paragraphStyle: para]
            a.merge(extra) { $1 }
            out.append(NSAttributedString(string: parsed.attributedSubstring(from: range).string, attributes: a))
        }
        return out
    }

    /// Draws `s` (or, measuring, only works out its height) at x, y in `canvas`; the height.
    /// `thread`: whose each block is, with its names colored (a Lead's chat). `only`: just the blocks about this worker, as if
    /// the rest weren't there (`thread` counts those).
    static func draw(_ s: String, in canvas: ChatCanvas, x: CGFloat, y y0: CGFloat, width w: CGFloat, measuring: Bool, thread: ChatThreadText? = nil, only: String? = nil) -> CGFloat {
        var y = y0
        let whole = canvas.runWorker
        defer {
            canvas.runWorker = whole
            canvas.drawsTag = false
        }
        // A block's text as it's drawn (its worker's, its line added once it's drawn).
        var worker: String?, about: [String] = [], blockTop: CGFloat = 0, past: CGFloat = 0
        func owned(_ kind: WorkerBlocks.Kind, _ a: NSAttributedString) -> NSAttributedString {
            guard let thread else { return a }
            let b = thread.next(kind, a)
            worker = b.worker
            about = b.about
            canvas.runWorker = b.worker
            canvas.drawsTag = b.tagged
            past = 0
            if b.tagged, case .item = kind {
                // A point with its chip gets more room than a plain one, its line a little past it.
                y += 6
                past = 3
                blockTop = y - past
            }
            return b.text ?? a
        }
        func drewBlock(to end: CGFloat) {
            thread?.shown += 1
            if !measuring, thread?.isMessage == true { canvas.threadBar(worker, blockTop, end + past) }
            if measuring, let thread { canvas.placingParts?.append(ChatPlace(id: "", part: thread.at, top: blockTop, end: end)) }
        }
        let th = Config.shared.theme
        let body = NSFont.systemFont(ofSize: 14)
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        var lines = s.components(separatedBy: "\n")[...]
        var paragraph: [String] = []
        // The space above a block, from what's on either side of it: most above a heading, least under one and
        // between the items of one list or quote, a paragraph's worth otherwise.
        enum Block { case none, paragraph, heading, list, quote, other }
        var last = Block.none
        // The block drawn above this one (not one left out), and where that left off.
        var above = Block.none, before = (y: y0, above: Block.none)
        func begin(_ b: Block) {
            before = (y, above)
            switch (above, b) {
            case (.none, _): break
            case (.heading, _): y += 8
            case (_, .heading): y += 22
            case (.list, .list), (.quote, .quote): y += 6
            case (.paragraph, .list): y += 10
            default: y += 14
            }
            last = b
            above = b
            blockTop = y
        }
        /// Whether the block begun is left out: it's about others.
        func leftOut() -> Bool {
            guard let only, let thread, !ChatFocus.shows(about, on: only) else { return false }
            (y, above) = before
            thread.left += 1
            return true
        }
        // A list item's own lines after its first are drawn as a paragraph, and are whose the item is.
        var goesOn = false, inItem = false
        func flush() {
            guard !paragraph.isEmpty else { return }
            begin(.paragraph)
            let a = owned(goesOn ? .item(99) : .paragraph, inline(paragraph.joined(separator: "\n"), font: body, color: th.foreground))
            paragraph = []
            if leftOut() { return }
            y += measuring ? canvas.attributedHeight(a, width: w) : canvas.drawAttributed(a, x: x, y: y, width: w)
            drewBlock(to: y)
        }
        while let line = lines.popFirst() {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") {
                flush()
                begin(.other)
                var code: [String] = []
                while let l = lines.popFirst(), !l.trimmingCharacters(in: .whitespaces).hasPrefix("```") { code.append(l) }
                // Long lines wrap (at any character) rather than run off the box.
                let a = owned(.code, wrappedMono(code.joined(separator: "\n").replacingOccurrences(of: "\t", with: "    "), font: mono, color: th.foreground.withAlphaComponent(0.9)))
                if leftOut() { continue }
                let th2 = canvas.attributedHeight(a, width: w - 20)
                let r = NSRect(x: x, y: y, width: w, height: th2 + 14)
                if !measuring {
                    canvas.fill(r, th.foreground.withAlphaComponent(0.06), radius: 8)
                    canvas.drawAttributed(a, x: x + 10, y: y + 7, width: w - 20)
                    canvas.copyable(r, text: code.joined(separator: "\n"), table: false)
                }
                y += r.height
                drewBlock(to: y)
            } else if t.isEmpty {
                flush()
                inItem = false
            } else if let level = t.firstIndex(where: { $0 != "#" }).map({ t.distance(from: t.startIndex, to: $0) }), level > 0, level <= 6, t.dropFirst(level).hasPrefix(" ") {
                flush()
                begin(.heading)
                let size: CGFloat = level == 1 ? 18 : level == 2 ? 16 : 14.5
                let a = owned(.heading(level), inline(String(t.dropFirst(level + 1)), font: .systemFont(ofSize: size, weight: .semibold), color: th.foreground))
                if leftOut() { continue }
                y += measuring ? canvas.attributedHeight(a, width: w) : canvas.drawAttributed(a, x: x, y: y, width: w)
                drewBlock(to: y)
            } else if t == "---" || t == "***" {
                flush()
                begin(.other)
                if only != nil {
                    // Between parts that may not show: not drawn, nor counted.
                    (y, above) = before
                    thread?.rule()
                    continue
                }
                if !measuring { canvas.fill(NSRect(x: x, y: y + 4, width: w, height: 1), th.foreground.withAlphaComponent(0.15)) }
                y += 9
                thread?.rule()
                worker = nil
                past = 0
                drewBlock(to: y)
            } else if let m = listMarker(line) {
                flush()
                begin(.list)
                let indent = CGFloat(m.depth) * 16
                let a = owned(.item(m.depth), inline(m.text, font: body, color: th.foreground))
                if leftOut() {
                    inItem = true
                    continue
                }
                if !measuring { canvas.text(m.marker, body, th.dimText, x: x + indent, y: y, width: 22) }
                let tx = x + indent + (m.marker.count > 1 ? 22 : 14)
                y += (measuring ? canvas.attributedHeight(a, width: w - (tx - x)) : canvas.drawAttributed(a, x: tx, y: y, width: w - (tx - x)))
                drewBlock(to: y)
                inItem = true
            } else if t.hasPrefix(">") {
                // A quote, all its lines together: one bar beside it, and what's in it (a list, code, paragraphs) drawn as
                // it'd be anywhere. Often a draft to send on, so it has a Copy button.
                flush()
                begin(.quote)
                var quoted: [String] = []
                var next: Substring? = line[...]
                while let l = next {
                    let lt = l.trimmingCharacters(in: .whitespaces)
                    guard lt.hasPrefix(">") else { lines.insert(String(l), at: lines.startIndex); break }
                    let inner = lt.dropFirst()
                    quoted.append(String(inner.hasPrefix(" ") ? inner.dropFirst() : inner))
                    next = lines.popFirst().map { $0[...] }
                }
                let soft = th.foreground.withAlphaComponent(0.88)
                let a = owned(.other, inline(quoted.joined(separator: "\n"), font: body, color: soft))
                if leftOut() { continue }
                let top = y
                // Only words: as they are, with the workers' names in their colors.
                let plain = !quoted.contains { q in
                    let q = q.trimmingCharacters(in: .whitespaces)
                    return q.isEmpty || q.hasPrefix("#") || q.hasPrefix(">") || q.hasPrefix("|") || q.hasPrefix("```") || listMarker(q) != nil
                }
                if plain {
                    y += measuring ? canvas.attributedHeight(a, width: w - 14) : canvas.drawAttributed(a, x: x + 14, y: y, width: w - 14)
                } else {
                    let tagged = canvas.drawsTag
                    canvas.drawsTag = false
                    y += draw(quoted.joined(separator: "\n"), in: canvas, x: x + 14, y: y, width: w - 14, measuring: measuring) - 4
                    canvas.runWorker = worker ?? whole
                    canvas.drawsTag = tagged
                }
                if !measuring {
                    canvas.fill(NSRect(x: x, y: top, width: 3, height: y - top), th.foreground.withAlphaComponent(0.25), radius: 1.5)
                    let words = quoted.map { q -> String in
                        let head = q.prefix { $0 == "#" }.count
                        return inline(head > 0 && q.dropFirst(head).hasPrefix(" ") ? String(q.dropFirst(head + 1)) : q, font: body, color: soft).string
                    }
                    canvas.copyable(NSRect(x: x, y: top, width: w, height: y - top), text: words.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), table: false, above: true,
                                    html: MarkdownHTML.render(quoted.joined(separator: "\n")))
                }
                drewBlock(to: y)
            } else if t.hasPrefix("|") {
                // A table: its rows in columns, the first row bold; a cell too wide for its column ends in "…".
                flush()
                begin(.other)
                var rows: [[String]] = []
                var next: Substring? = line[...]
                while let l = next {
                    let lt = l.trimmingCharacters(in: .whitespaces)
                    guard lt.hasPrefix("|") else { lines.insert(String(l), at: lines.startIndex); break }
                    if !lt.replacingOccurrences(of: "|", with: "").allSatisfy({ $0 == "-" || $0 == ":" || $0 == " " }) {
                        var cells = lt.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                        if cells.first == "" { cells.removeFirst() }
                        if cells.last == "" { cells.removeLast() }
                        rows.append(cells)
                    }
                    next = lines.popFirst().map { $0[...] }
                }
                let top = y
                let mine = thread?.next(table: rows)
                worker = mine?.worker
                about = mine?.about ?? []
                past = 0
                if leftOut() { continue }
                if thread != nil { canvas.runWorker = worker }
                canvas.drawsTag = false
                y = table(rows, styled: mine?.table, in: canvas, x: x, y: y, width: w, measuring: measuring)
                drewBlock(to: y)
                if !measuring, let header = rows.first {
                    let md = ([header, header.map { _ in "---" }] + rows.dropFirst()).map { "| " + $0.joined(separator: " | ") + " |" }
                    canvas.copyable(NSRect(x: x, y: top, width: min(w, tableWidth(rows, width: w)), height: y - top), text: md.joined(separator: "\n"), table: true)
                }
            } else {
                if paragraph.isEmpty { goesOn = last == .list && (inItem || line.hasPrefix("  ")) }
                paragraph.append(line)
            }
        }
        flush()
        return max(18, y - y0 + 4)
    }

    /// Monospaced text that wraps at any character.
    static func wrappedMono(_ s: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byCharWrapping
        p.lineSpacing = 2
        return NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: p])
    }

    /// How wide a table's drawn, in `width`.
    static func tableWidth(_ rows: [[String]], width w: CGFloat) -> CGFloat {
        min(w, StyledTable(cells(rows)).natural.reduce(0) { $0 + min($1, 376) })
    }

    /// A table's rows in columns sized to their contents (shrunk to fit `width`): the first row bold, a rule under it.
    static func table(_ rows: [[String]], styled: StyledTable? = nil, in canvas: ChatCanvas, x: CGFloat, y y0: CGFloat, width w: CGFloat, measuring: Bool) -> CGFloat {
        guard !rows.isEmpty else { return y0 }
        let th = Config.shared.theme
        let n = rows.map(\.count).max() ?? 0
        // Each column as wide as its widest cell when they all fit; otherwise the narrow ones keep theirs and the wide
        // ones share the rest by how wide they'd be. Cells wrap (they were cut short with "…").
        let styled = styled ?? StyledTable(cells(rows))
        let natural = styled.natural
        var widths = natural
        if natural.reduce(0, +) > w {
            var fixed = Set<Int>()
            while true {
                let wide = (0..<n).filter { !fixed.contains($0) }
                let room = w - fixed.reduce(0) { $0 + natural[$1] }
                let fair = room / CGFloat(max(1, wide.count))
                let fits = wide.filter { natural[$0] <= fair }
                if fits.isEmpty {
                    let sum = wide.reduce(0) { $0 + natural[$1] }
                    for c in wide { widths[c] = max(40, room * natural[c] / max(1, sum)) }
                    break
                }
                fixed.formUnion(fits)
            }
        }
        let total = widths.reduce(0, +)
        var y = y0
        for (i, cells) in styled.cells.enumerated() {
            let rowH = max(24, (cells.enumerated().map { c, a in canvas.attributedHeight(a, width: max(1, widths[c] - 12)) }.max() ?? 0) + 8)
            if !measuring {
                var cx = x
                for (c, a) in cells.enumerated() {
                    canvas.drawAttributed(a, x: cx, y: y + 3, width: max(1, widths[c] - 12))
                    cx += widths[c]
                }
            }
            y += rowH
            if !measuring { canvas.fill(NSRect(x: x, y: y - 1, width: min(w, total), height: 1), th.foreground.withAlphaComponent(i == 0 ? 0.2 : 0.07)) }
        }
        return y
    }

    /// A table's cells as text that can be selected and found, the first row bold.
    static func cells(_ rows: [[String]]) -> [[NSAttributedString]] {
        let th = Config.shared.theme
        let body = NSFont.systemFont(ofSize: 13), bold = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        return rows.enumerated().map { i, r in
            r.map { cell in
                // Code, bold and links in a cell, as anywhere else.
                let a = NSMutableAttributedString(attributedString: inline(cell, font: i == 0 ? bold : body, color: th.foreground.withAlphaComponent(i == 0 ? 1 : 0.9)))
                a.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: a.length))
                return a
            }
        }
    }

    /// Cells with names colored, and how wide each column would be (a name's semibold, a little wider).
    struct StyledTable {
        let cells: [[NSAttributedString]]
        let natural: [CGFloat]
        init(_ cells: [[NSAttributedString]]) {
            self.cells = cells
            var widest = [CGFloat](repeating: 0, count: cells.map(\.count).max() ?? 0)
            for row in cells { for (c, a) in row.enumerated() { widest[c] = max(widest[c], ceil(a.size().width)) } }
            natural = widest.map { $0 + 16 }
        }
    }

    /// A list item's marker ("•", "1."), how deep it is, and its text.
    static func listMarker(_ line: String) -> (marker: String, depth: Int, text: String)? {
        let spaces = line.prefix { $0 == " " }.count
        let t = line.dropFirst(spaces)
        if t.hasPrefix("- ") || t.hasPrefix("* ") || t.hasPrefix("+ ") { return ("•", spaces / 2, String(t.dropFirst(2))) }
        let digits = t.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count < 4, t.dropFirst(digits.count).hasPrefix(". ") {
            return (digits + ".", spaces / 3, String(t.dropFirst(digits.count + 2)))
        }
        return nil
    }
}

/// Over the chat: whose session it is (☆ the Lead, ✳ Claude Code or a worker), its branch, and the Chat | Terminal
/// switch (a view of the pane's own, put here).
/// Solanum's flower in outline (in the theme's accent), turning clockwise and breathing by the chat's busy line while Claude
/// works: about a turn every 3 s, growing and shrinking a little as it goes.
final class ChatSpinner: NSView {
    private var timer: Timer?
    override var isFlipped: Bool { true }
    override var isHidden: Bool { didSet { tick() } }
    override func viewDidMoveToWindow() { tick() }

    private func tick() {
        let on = !isHidden && window != nil
        if on, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.needsDisplay = true }
        } else if !on {
            timer?.invalidate()
            timer = nil
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let t = Date().timeIntervalSinceReferenceDate
        let breathe = 0.82 + 0.18 * (0.5 + 0.5 * sin(t * 3.2))
        let size = (min(bounds.width, bounds.height) - 4) * breathe
        let r = CGRect(x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size, height: size)
        ctx.saveGState()
        // Its drawing is y-up.
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        // Clockwise (its drawing's angles go the other way), in the theme's accent.
        SolanumArt.drawOutline(in: ctx, rect: r, color: Config.shared.theme.accent.cgColor, lineWidth: 1.3,
                               turn: -CGFloat((t * 2.1).truncatingRemainder(dividingBy: 2 * .pi)))
        ctx.restoreGState()
    }
}

final class ChatHeader: PageCanvas {
    weak var chat: ChatView?
    /// The workers to show only one of (ChatFilter.swift).
    lazy var filter = ChatHeaderFilter(self)
    var codexLimits: [CodexLimit] = [] {
        didSet { if codexLimits != oldValue { needsDisplay = true } }
    }

    /// Reserve space before the mode switch. In small panes keep both
    /// percentages ahead of the branch name, then fall back to a short label.
    private func drawLimits(right: CGFloat, available: CGFloat) -> CGFloat {
        guard chat?.controller?.isCodex == true, !codexLimits.isEmpty else { return 0 }
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let full = codexLimits.map { "\($0.label) \($0.remaining)%" }.joined(separator: "  ·  ") + " left"
        let compact = codexLimits.map { "\($0.label == "Week" ? "7d" : $0.label) \($0.remaining)%" }.joined(separator: "  ") + " left"
        for label in [full, compact, "Limits"] {
            let width = ceil(PageCanvas.textWidth(label, font)) + 2
            guard width + 12 <= available else { continue }
            let rect = NSRect(x: right - width, y: bounds.midY - 8, width: width, height: 16)
            let lowest = codexLimits.map(\.remaining).min() ?? 100
            let color = lowest <= 10 ? th.ansi[1] : lowest <= 25 ? th.ansi[3] : th.foreground
            text(label, font, color, x: rect.minX, y: rect.minY, width: width)
            hit(rect.insetBy(dx: -3, dy: -5), "codex.limits") {}
            return width + 12
        }
        return 0
    }

    override func scrollWheel(with e: NSEvent) { if !filter.scrollWheel(with: e) { super.scrollWheel(with: e) } }

    override func tip(for id: String) -> String? {
        switch id {
        case "codex.limits":
            return codexLimits.map { limit in
                let reset = limit.reset.map { " · resets " + DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? ""
                return "\(limit.label) · \(limit.remaining)% left" + reset
            }.joined(separator: "\n")
        case "filter.words", "filter.menu": return ChatFocus.filter
        case "filter.left", "filter.right": return "Go to one that needs you"
        default:
            guard id.hasPrefix("worker.") else { return nil }
            let name = String(id.dropFirst(7))
            return ChatFocus.filterTip(name, shown: chat?.canvas.focus == name)
        }
    }
    private static let nameFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
    private static let branchFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    /// Claude's ✳, drawn once: it isn't in the system font, so laying it out means finding a font that has it, every time.
    static let claudeMark: NSImage = {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .bold), .foregroundColor: ChatCanvas.claude]
        let s = NSAttributedString(string: "✳", attributes: attrs)
        let size = s.size()
        return NSImage(size: NSSize(width: ceil(size.width), height: ceil(size.height)), flipped: true) { r in s.draw(in: r); return true }
    }()

    /// The header's shade over the pane's background (the active tab over it takes it too, so it runs up into the tab).
    static func shade(_ th: Theme) -> NSColor { NSColor.black.withAlphaComponent(th.isDark ? 0.16 : 0.05) }

    override func render() -> CGFloat {
        guard let info = chat?.controller?.headerInfo else { return bounds.height }
        // A shade darker than the conversation or terminal under it, so it reads as its own bar: full by the tab (which
        // takes the same shade), fading toward the conversation scrolling up under it.
        let shade = Self.shade(th)
        NSGradient(colors: [shade, shade, shade.withAlphaComponent(shade.alphaComponent * 0.35)], atLocations: [0, 0.4, 1], colorSpace: .sRGB)?
            .draw(in: bounds, angle: 90)
        let mid = bounds.height / 2
        var x: CGFloat = 18
        if info.lead {
            symbol("star", NSRect(x: x, y: mid - 9, width: 14, height: 18), th.foreground, size: 12.5, weight: .semibold)
        } else {
            if let c = chat?.controller, c.isCodex || c.isAgy {
                c.agent.drawMark(in: NSRect(x: x, y: mid - 7.5, width: 15, height: 15))
            } else {
                Self.claudeMark.draw(in: NSRect(x: x + 1, y: mid - 9, width: Self.claudeMark.size.width, height: Self.claudeMark.size.height),
                                     from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
        x += 24
        let right = bounds.width - ChatModeSwitch.width - 30
        let reserved = drawLimits(right: right, available: right - x - 50)
        let room = max(0, right - reserved - 10 - x)
        let bold = Self.nameFont
        // A Lead's workers, against the switch; the branch in what they leave (and in a very narrow pane, they take the title's).
        let filtered = filter.draw(from: x, title: min(PageCanvas.textWidth(info.name, bold), room * 0.5) + 10, to: bounds.width - ChatModeSwitch.width - 14 - reserved,
                                   branch: info.branch.map { PageCanvas.textWidth($0, Self.branchFont) } ?? 0), branchEnd = filtered?.branchEnd
        if filtered?.title != false { x += text(info.name, bold, th.foreground, x: x, y: mid - 9, width: room * 0.5) + 10 }
        if let b = info.branch {
            let mono = Self.branchFont
            if info.worker {
                let bw = min(PageCanvas.textWidth(b, mono), max(0, room * 0.5 - 70))
                let r = NSRect(x: x, y: mid - 10, width: bw + 30, height: 20)
                let c = NSColor.systemYellow
                fill(r, c.withAlphaComponent(th.isDark ? 0.15 : 0.12), radius: 5)
                let fg = th.isDark ? c : c.mix(.black, 0.35)
                symbol("arrow.triangle.branch", NSRect(x: r.minX + 7, y: r.minY, width: 12, height: 20), fg, size: 10, weight: .semibold)
                text(b, mono, fg, x: r.minX + 23, y: r.minY + 2.5, width: bw + 1)
                x = r.maxX + 8
                text("· a worker", .systemFont(ofSize: 12.5), th.dimText, x: x, y: mid - 8, width: max(0, right - reserved - x))
            } else {
                let bw = max(0, (branchEnd ?? (right - reserved)) - x)
                // (Cut to almost nothing, it's only a "…".)
                if branchEnd == nil || bw >= min(26, PageCanvas.textWidth(b, mono)) { text(b, mono, th.dimText, x: x, y: mid - 7.5, width: bw) }
            }
        }
        // Its bottom edge: a hairline that fades out toward both ends.
        let edge = th.foreground.withAlphaComponent(0.14)
        NSGradient(colors: [edge.withAlphaComponent(0), edge, edge, edge.withAlphaComponent(0)], atLocations: [0, 0.2, 0.8, 1],
                   colorSpace: .sRGB)?.draw(in: NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1), angle: 0)
        return bounds.height
    }
}

/// The "/" commands or "@" files matching the word being typed, over the box: ↑ ↓ and ⏎ or a click to take one.
final class ChatSuggestions: PageCanvas {
    weak var chat: ChatView?
    var items: [ChatComplete.Suggestion] = []
    /// A menu Claude Code shows on its screen, drawn here instead (see ChatLog.screenMenu).
    var screenMenu: ChatLog.ScreenMenu?
    static let menuMaxRows = 12
    /// A command just sent, while what it opens is on its way ("Opening /mcp…").
    var loading: String? { didSet { needsDisplay = true } }

    /// The row under the pointer is the one picked (Return takes it), as in a menu.
    override var hover: String? {
        didSet {
            guard hover != oldValue, let h = hover, h.hasPrefix("pick."), let i = Int(h.dropFirst(5)), items.indices.contains(i) else { return }
            selected = i
        }
    }

    /// The rows of a menu shown: around the one picked, at most menuMaxRows.
    private func menuWindow(_ m: ChatLog.ScreenMenu) -> Range<Int> {
        let n = m.items.count, k = Self.menuMaxRows
        guard n > k else { return 0..<n }
        let at = m.items.firstIndex(where: \.selected) ?? 0
        let lo = max(0, min(at - k / 2, n - k))
        return lo..<(lo + k)
    }

    func menuHeight(_ m: ChatLog.ScreenMenu) -> CGFloat {
        (m.title.isEmpty ? 0 : 30) + CGFloat(menuWindow(m).count) * 26 + 34
    }

    private func drawMenu(_ m: ChatLog.ScreenMenu) {
        let card = bounds.insetBy(dx: 0.5, dy: 0.5)
        fill(card, th.background.mix(th.foreground, th.isDark ? 0.07 : 0.03).withAlphaComponent(1), radius: 10)
        stroke(card, th.border, radius: 10)
        var y: CGFloat = 8
        if !m.title.isEmpty {
            let tw = text(m.title[0], .systemFont(ofSize: 13, weight: .semibold), th.foreground, x: 14, y: y + 2, width: bounds.width - 28)
            if m.title.count > 1 { text(m.title[1], .systemFont(ofSize: 12), th.dimText, x: 14 + tw + 10, y: y + 3, width: max(0, bounds.width - tw - 38)) }
            y += 30
        }
        let mono = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .medium), small = NSFont.systemFont(ofSize: 12)
        for i in menuWindow(m) {
            let item = m.items[i]
            let r = NSRect(x: 5, y: y, width: bounds.width - 10, height: 26)
            let id = "menu.\(i)"
            if item.header {
                text(item.text, .systemFont(ofSize: 11.5, weight: .semibold), th.dimText, x: r.minX + 10, y: r.minY + 7, width: r.width - 20)
            } else {
                // Lit under the pointer (a click picks it); else where Claude Code's ❯ is (Return picks that).
                let pointing = hover?.hasPrefix("menu.") ?? false
                if hover == id || (item.selected && !pointing) { fill(r, th.accent.withAlphaComponent(th.isDark ? 0.25 : 0.16), radius: 6) }
                else if item.selected { stroke(r.insetBy(dx: 0.5, dy: 0.5), th.accent.withAlphaComponent(0.35), radius: 6) }
                let lw = text(item.text, mono, th.foreground, x: r.minX + 10, y: r.minY + 5, width: item.detail.isEmpty ? r.width - 20 : r.width * 0.6)
                if !item.detail.isEmpty { text(item.detail, small, th.dimText, x: r.minX + 10 + lw + 14, y: r.minY + 6, width: max(0, r.width - lw - 34)) }
                let pick = item.text
                hit(r, id) { [weak self] in self?.chat?.controller?.pickMenuItem(pick) }
            }
            y += 26
        }
        text(m.hint, .systemFont(ofSize: 11.5), th.dimText, x: 14, y: bounds.height - 24, width: bounds.width - 28)
    }
    var selected = 0
    var range: (Int, Int)?
    static let rowH: CGFloat = 28
    /// Rows shown at once; the rest scroll (the wheel, or ↑ ↓ past the edge).
    static let maxRows = 8
    /// The first row shown.
    var top = 0

    /// Picks a row, scrolling it into view.
    func select(_ i: Int) {
        selected = i
        if i < top { top = i } else if i >= top + Self.maxRows { top = i - Self.maxRows + 1 }
        needsDisplay = true
    }

    override func scrollWheel(with e: NSEvent) {
        guard items.count > Self.maxRows else { return }
        let step = e.hasPreciseScrollingDeltas ? -e.scrollingDeltaY / Self.rowH : -e.scrollingDeltaY
        wheel += step
        let rows = Int(wheel.rounded(.towardZero))
        guard rows != 0 else { return }
        wheel -= CGFloat(rows)
        top = max(0, min(items.count - Self.maxRows, top + rows))
        needsDisplay = true
        refreshPointer()
    }
    private var wheel: CGFloat = 0

    /// The whole description, which the row may cut short.
    override func tip(for id: String) -> String? {
        guard id.hasPrefix("pick."), let i = Int(id.dropFirst(5)), items.indices.contains(i), !items[i].detail.isEmpty else { return nil }
        return items[i].label + " — " + items[i].detail
    }

    override func render() -> CGFloat {
        if let m = screenMenu {
            drawMenu(m)
            return bounds.height
        }
        if let l = loading {
            let card = bounds.insetBy(dx: 0.5, dy: 0.5)
            fill(card, th.background.mix(th.foreground, th.isDark ? 0.07 : 0.03).withAlphaComponent(1), radius: 10)
            stroke(card, th.border, radius: 10)
            let dots = String(repeating: ".", count: Int(Date().timeIntervalSinceReferenceDate * 3) % 3 + 1)
            text("Opening " + l + dots, .systemFont(ofSize: 12.5), th.dimText, x: 14, y: 12, width: bounds.width - 28)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.33) { [weak self] in if self?.loading != nil { self?.needsDisplay = true } }
            return bounds.height
        }
        let card = bounds.insetBy(dx: 0.5, dy: 0.5)
        fill(card, th.background.mix(th.foreground, th.isDark ? 0.07 : 0.03).withAlphaComponent(1), radius: 10)
        stroke(card, th.border, radius: 10)
        let mono = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .medium)
        let small = NSFont.systemFont(ofSize: 12)
        top = max(0, min(top, items.count - Self.maxRows))
        // Where the rows shown are among them all, when there are more.
        if items.count > Self.maxRows {
            let track = bounds.height - 14
            let h = max(18, track * CGFloat(Self.maxRows) / CGFloat(items.count))
            let y = 7 + (track - h) * CGFloat(top) / CGFloat(items.count - Self.maxRows)
            fill(NSRect(x: bounds.width - 6, y: y, width: 3, height: h), th.foreground.withAlphaComponent(0.25), radius: 1.5)
        }
        for (i, s) in items.enumerated() where i >= top && i < top + Self.maxRows {
            let r = NSRect(x: 5, y: 5 + CGFloat(i - top) * Self.rowH, width: bounds.width - 14, height: Self.rowH)
            let id = "pick.\(i)"
            if i == selected { fill(r, th.accent.withAlphaComponent(th.isDark ? 0.25 : 0.16), radius: 6) }
            else if hover == id { fill(r, th.foreground.withAlphaComponent(0.06), radius: 6) }
            let lw = text(s.label, mono, th.foreground, x: r.minX + 10, y: r.minY + 6, width: s.detail.isEmpty ? r.width - 20 : min(r.width * 0.5, r.width - 20))
            if !s.detail.isEmpty {
                text(s.detail, small, th.dimText, x: r.minX + 10 + lw + 14, y: r.minY + 6.5, width: max(0, r.width - lw - 34))
            }
            hit(r, id) { [weak self] in self?.chat?.acceptSuggestion(i) }
        }
        return bounds.height
    }
}

/// A picture going with the message, shown larger over the box when its thumbnail is clicked (as the terminal's
/// image chips do): a click on it opens it; Open and Remove under it.
final class ChatImagePreview: PageCanvas {
    weak var chat: ChatView?
    private(set) var index: Int?
    /// Or a picture sent with a message (clicked in its bubble): itself, its bytes, and its name.
    private(set) var sent: (image: NSImage, data: Data?, name: String)?
    private var image: NSImage? {
        if let s = sent { return s.image }
        return index.flatMap { i in chat?.controller?.images.indices.contains(i) == true ? ChatInputBar.thumbnail(chat!.controller!.images[i]) : nil }
    }
    private var path: String? { index.flatMap { i in chat?.controller?.images.indices.contains(i) == true ? chat?.controller?.images[i] : nil } }

    /// A sent picture, larger, by its thumbnail at `near` (in the chat's coordinates): above it where there's room,
    /// else below. Again for the same one: closed.
    func showSent(_ image: NSImage, data: Data?, name: String, near r: NSRect) {
        if sent?.name == name { return close() }
        index = nil
        sent = (image, data, name)
        guard let bounds = superview?.bounds, image.size.width > 0, image.size.height > 0 else { return close() }
        let s = image.size
        let scale = min(520 / s.width, 380 / s.height, 2)
        let iw = (s.width * scale).rounded(), ih = (s.height * scale).rounded()
        let w = max(iw, 240) + 16, h = ih + 16 + 40
        let y = r.minY - 8 - h >= 8 ? r.minY - 8 - h : min(r.maxY + 8, bounds.height - h - 8)
        frame = NSRect(x: max(8, min(r.maxX - w, bounds.width - w - 8)), y: max(8, y), width: w, height: h)
        isHidden = false
        needsDisplay = true
    }

    func close() {
        sent = nil
        index = nil
        isHidden = true
        chat?.attachments.needsDisplay = true
        chat?.canvas.needsDisplay = true
    }

    func toggle(_ i: Int) {
        sent = nil
        index = index == i ? nil : i
        isHidden = index == nil
        chat?.attachments.needsDisplay = true
        chat?.needsLayout = true
        needsDisplay = true
    }

    /// Over the strip, by the thumbnail (`thumb`, in the chat's coordinates, as far as the strip shows it).
    func place(above strip: NSRect, thumb: NSRect?, in bounds: NSRect) {
        if sent != nil { return }
        guard index != nil, let img = image, img.size.width > 0, img.size.height > 0 else { isHidden = true; return }
        let s = img.size
        let scale = min(420 / s.width, 300 / s.height, 2)
        let iw = (s.width * scale).rounded(), ih = (s.height * scale).rounded()
        let w = max(iw, 240) + 16, h = ih + 16 + 40
        let shown = thumb.map { $0.intersection(strip) } ?? .null
        let thumbX = shown.isNull || shown.isEmpty ? (thumb.map { $0.minX < strip.minX ? strip.minX : strip.maxX - w } ?? strip.minX) : shown.minX
        frame = NSRect(x: max(8, min(thumbX, bounds.width - w - 8)), y: max(8, strip.minY - 6 - h - 8), width: w, height: h)
        isHidden = false
    }

    override func tip(for id: String) -> String? { id == "open" ? "Open it" : nil }

    override func render() -> CGFloat {
        guard let img = image, sent != nil || path != nil else { return bounds.height }
        let card = bounds.insetBy(dx: 0.5, dy: 0.5)
        fill(card, th.background.mix(th.foreground, th.isDark ? 0.07 : 0.03).withAlphaComponent(1), radius: 10)
        stroke(card, th.border, radius: 10)
        let s = img.size
        let iw = min(bounds.width - 16, (s.width * (bounds.height - 56) / max(1, s.height)).rounded())
        let r = NSRect(x: (bounds.width - iw) / 2, y: 8, width: iw, height: bounds.height - 56)
        if visible(r) {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).addClip()
            img.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            NSGraphicsContext.restoreGraphicsState()
        }
        let sentOne = sent
        let open: () -> Void = { [path] in
            if let s = sentOne { ChatCanvas.openPicture(s.data, name: s.name) } else if let path { _ = NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
        }
        hit(r, "open", open)
        let px = img.representations.first.map { "\($0.pixelsWide) × \($0.pixelsHigh)" } ?? ""
        let y = bounds.height - 38
        text(px, .systemFont(ofSize: 11, weight: .medium), th.dimText, x: 10, y: y + 8, width: bounds.width - 170)
        var bx = bounds.width - 8
        if sent == nil {
            bx -= button("Remove", id: "remove", x: bx, y: y, height: 28, style: .danger, rightAligned: true) { [weak self] in
                guard let self, let i = self.index, let c = self.chat?.controller else { return }
                self.toggle(i)
                c.removeImage(at: i)
            } + 6
        }
        button("Open", id: "openb", x: bx, y: y, height: 28, style: .secondary, rightAligned: true, action: open)
        return bounds.height
    }
}

/// The pictures going with the next message, at the top of the box: one row of thumbnails, each its picture's shape
/// and as tall as the terminal draws them, with ✕ on hover to take it out. It's the document of a scroll view that
/// scrolls sideways when they don't all fit.
final class ChatAttachments: PageCanvas {
    weak var chat: ChatView?
    private static let gap: CGFloat = 8

    override func tip(for id: String) -> String? { id.hasPrefix("image.") ? "Preview" : id.hasPrefix("remove.") ? "Remove" : nil }

    private var paths: [String] { chat?.controller?.images ?? [] }

    /// How tall the pictures are drawn: as the terminal draws them.
    var pictureHeight: CGFloat {
        let tallest = paths.compactMap { ChatInputBar.thumbnail($0)?.size.height }.max() ?? 0
        return chat?.controller?.pictureHeight(tallest: tallest > 0 ? tallest : .infinity) ?? 130
    }

    /// Each picture's place in the row.
    private var rects: [NSRect] {
        let h = pictureHeight
        let sizes = paths.map { p -> (width: Double, height: Double) in
            let s = ChatInputBar.thumbnail(p)?.size ?? .zero
            return (Double(s.width), Double(s.height))
        }
        return ImageTokens.row(sizes, height: Double(h), gap: Double(Self.gap), start: 4).xs.map { NSRect(x: CGFloat($0.x), y: 3, width: CGFloat($0.width), height: h) }
    }

    /// The whole row's width.
    var contentWidth: CGFloat { (rects.last?.maxX ?? 0) + 4 }

    func thumbRect(_ i: Int) -> NSRect? {
        let r = rects
        return r.indices.contains(i) ? r[i] : nil
    }

    override func render() -> CGFloat {
        guard let c = chat?.controller else { return bounds.height }
        for (i, (path, r)) in zip(c.images, rects).enumerated() {
            if let img = ChatInputBar.thumbnail(path) {
                if visible(r) {
                    // The picture, its shape kept (cut at the sides only past the row's limits).
                    NSGraphicsContext.saveGraphicsState()
                    NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).addClip()
                    let s = img.size, k = max(r.width / max(1, s.width), r.height / max(1, s.height))
                    img.draw(in: NSRect(x: r.midX - s.width * k / 2, y: r.midY - s.height * k / 2, width: s.width * k, height: s.height * k),
                             from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
                    NSGraphicsContext.restoreGraphicsState()
                }
            } else {
                // Gone, or not a picture: marked, and left out when sending.
                fill(r, th.foreground.withAlphaComponent(0.06), radius: 8)
                symbol("exclamationmark.triangle", r, th.ansi[3], size: 16)
            }
            stroke(r, th.foreground.withAlphaComponent(0.2), radius: 8)
            if visible(r), let tag = c.token(for: path), let n = Int(tag.filter(\.isNumber)) { ChatCanvas.drawImageTag(n, in: r) }
            let id = "image.\(i)", remove = "remove.\(i)"
            if chat?.preview.index == i { stroke(r, th.accent, radius: 8, width: 2) }
            hit(r, id) { [weak self] in self?.chat?.preview.toggle(i) }
            if hover == id || hover == remove {
                // ✕ at its top right corner, to take it out.
                let x = NSRect(x: r.maxX - 24, y: r.minY + 4, width: 20, height: 20)
                fill(x, NSColor.black.withAlphaComponent(hover == remove ? 0.8 : 0.6), radius: 10)
                stroke(x, NSColor.white.withAlphaComponent(0.35), radius: 10)
                symbol("xmark", x, .white, size: 8.5, weight: .bold)
                hit(x, remove) { [weak self] in
                    guard let self, let c = self.chat?.controller else { return }
                    if self.chat?.preview.index == i { self.chat?.preview.toggle(i) }
                    self.hover = nil
                    c.removeImage(at: i)
                }
            }
        }
        return bounds.height
    }
}

/// Under the box to type in: + (a picture or files), the model, the permission mode, and send (stop while Claude works).
final class ChatInputBar: PageCanvas {
    weak var chat: ChatView?
    private static let font = NSFont.systemFont(ofSize: 12, weight: .medium)

    override func tip(for id: String) -> String? {
        switch id {
        case "attach": return "Add a picture or files: from the clipboard, or from Finder"
        case "model" where chat?.controller?.isCodex == true: return "Choose a model and reasoning level"
        case "model": return "The model: picking one types /model in \(chat?.controller?.agent.name ?? "Claude Code")"
        case "mode": return "Claude Code's permission mode (⇧⇥ in the terminal)"
        case "send": return "Send (⏎; ⇧⏎ for a new line)"
        case "stop": return "Stop \(chat?.controller?.agentName ?? "Claude") (esc)"
        case "usage" where chat?.controller?.isCodex == true: return "How much of the conversation's room is used, and of your plan's limits, as Codex last said"
        case "usage": return "From Claude Code's status line: the session's context, and your 5-hour and weekly limits"
        case "shells":
            let list = chat?.controller?.shells ?? []
            return "Still running in the background (↓ in the terminal to manage):\n" + TaskLines.group(list.map { ($0.shown, $0.started) }).map { $0.shown() }.joined(separator: "\n")
        default: return nil
        }
    }

    /// A chip: its label in a thin outline.
    private func chip(_ label: String, id: String, x: CGFloat) -> CGFloat {
        let w = PageCanvas.textWidth(label, Self.font) + 22
        let r = NSRect(x: x, y: (bounds.height - 26) / 2, width: w, height: 26)
        if hover == id { fill(r, th.foreground.withAlphaComponent(0.08), radius: 13) }
        stroke(r, th.foreground.withAlphaComponent(0.16), radius: 13)
        text(label, Self.font, th.foreground.withAlphaComponent(0.9), x: r.minX + 11, y: r.minY + 5, width: w)
        return w
    }

    override func render() -> CGFloat {
        guard let c = chat?.controller else { return bounds.height }
        var x: CGFloat = 4
        // +
        let plus = NSRect(x: x, y: (bounds.height - 26) / 2, width: 30, height: 26)
        if hover == "attach" { fill(plus, th.foreground.withAlphaComponent(0.08), radius: 13) }
        stroke(plus, th.foreground.withAlphaComponent(0.16), radius: 13)
        symbol("plus", plus, th.foreground.withAlphaComponent(0.8), size: 10.5, weight: .semibold)
        hit(plus, "attach") { [weak self] in self?.attachMenu(at: plus) }
        x += 38
        let mw = chip(c.modelLabel, id: "model", x: x)
        let modelRect = NSRect(x: x, y: 0, width: mw, height: bounds.height)
        hit(modelRect, "model") { [weak self] in self?.modelMenu(at: modelRect) }
        x += mw + 8
        if !c.isCodex {
            let modeW = chip(ChatLog.modeName(c.mode), id: "mode", x: x)
            let modeRect = NSRect(x: x, y: 0, width: modeW, height: bounds.height)
            hit(modeRect, "mode") { [weak self] in self?.modeMenu(at: modeRect) }
            x += modeW
        }
        x += 14
        // Usage, when Claude Code's status line shows it: context, the 5-hour limit (and its reset), the week's.
        var usageEnd = x
        if let u = c.usage {
            let f = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            let room = bounds.width - 44 - x
            var parts: [(String, Int?)] = []
            if let v = u.context { parts.append(("Context", v)) }
            if let v = u.fiveHour { parts.append(("5h", v)) }
            if let v = u.week { parts.append(("Week", v)) }
            if let v = u.month { parts.append(("Month", v)) }
            // Every figure fits before any is dropped: in a narrow pane the 5h reset time goes first, then the bars
            // get shorter, then they go, then the labels shorten, and only then the context (the week's limit was the
            // one cut off, behind the reset time).
            func named(_ label: String, _ short: Bool) -> String { short ? ["Context": "Ctx", "Week": "Wk"][label] ?? label : label }
            func width(_ showReset: Bool, _ barW: CGFloat, _ short: Bool, _ shown: [(String, Int?)]) -> CGFloat {
                shown.enumerated().reduce(0) { sum, e in
                    let (i, (label, v)) = e
                    let pct = v.map { "\($0)%" } ?? "–"
                    let extra = showReset && label == "5h" ? u.reset.map { " (\($0))" } ?? "" : ""
                    return sum + PageCanvas.textWidth(named(label, short) + " ", f) + (barW > 0 ? barW + 5 : 0) + PageCanvas.textWidth(pct, f)
                        + PageCanvas.textWidth(extra, f) + (i > 0 ? 12 : 0)
                }
            }
            let limitsOnly = parts.count > 1 ? parts.filter { $0.0 != "Context" } : parts
            let fits: [(Bool, CGFloat, Bool, [(String, Int?)])] = [(true, 36, false, parts), (false, 36, false, parts), (false, 20, false, parts),
                                                                   (false, 0, false, parts), (false, 0, true, parts), (false, 0, true, limitsOnly)]
            let (showReset, barW, short, shown) = fits.first { width($0.0, $0.1, $0.2, $0.3) <= room } ?? (false, 0, true, limitsOnly)
            parts = shown
            var ux = x
            for (i, (label, v)) in parts.enumerated() {
                let pct = v.map { "\($0)%" } ?? "–"
                let extra = showReset && label == "5h" ? u.reset.map { " (\($0))" } ?? "" : ""
                let w = PageCanvas.textWidth(named(label, short) + " ", f) + (barW > 0 ? barW + 5 : 0) + PageCanvas.textWidth(pct, f) + PageCanvas.textWidth(extra, f) + (i > 0 ? 12 : 0)
                guard ux + w <= x + room else { break }
                if i > 0 { ux += 12 }
                ux += text(named(label, short) + " ", f, th.dimText, x: ux, y: (bounds.height - 15) / 2, width: 200)
                let color = (v ?? 0) >= 90 ? th.ansi[1] : (v ?? 0) >= 70 ? th.ansi[3] : th.ansi[2]
                // A bar, filled to the percentage.
                if barW > 0 {
                    let track = NSRect(x: ux, y: bounds.height / 2 - 2.5, width: barW, height: 5)
                    fill(track, th.foreground.withAlphaComponent(0.12), radius: 2.5)
                    if let v, v > 0 { fill(NSRect(x: track.minX, y: track.minY, width: max(5, barW * CGFloat(min(v, 100)) / 100), height: 5), color, radius: 2.5) }
                    ux += barW + 5
                }
                ux += text(pct, f, color, x: ux, y: (bounds.height - 15) / 2, width: 60)
                if !extra.isEmpty { ux += text(extra, f, th.dimText, x: ux, y: (bounds.height - 15) / 2, width: 120) }
            }
            usageEnd = ux + 10
        }
        // What it left running: "1 shell", after the week's limit, its dot in the working orange.
        if !c.shells.isEmpty {
            let f = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            let label = c.shells.count == 1 ? "1 shell" : "\(c.shells.count) shells"
            let sx = usageEnd + (c.usage == nil ? 0 : 2)
            let w = 6 + 5 + PageCanvas.textWidth(label, f) + 2
            if sx + w <= bounds.width - 44 {
                let r = NSRect(x: sx, y: 0, width: w, height: bounds.height)
                fill(NSRect(x: sx, y: bounds.height / 2 - 3, width: 6, height: 6), AgentStatus.working.color, radius: 3)
                text(label, f, th.dimText, x: sx + 11, y: (bounds.height - 15) / 2, width: w)
                hit(r, "shells") {}
                usageEnd = r.maxX + 10
            }
        }
        x = usageEnd
        // Send at the right (stop while Claude works and nothing's typed), and the hint before it.
        let empty = (chat?.input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) && c.images.isEmpty
        let stop = empty && chat?.canvas.busy != nil
        let send = NSRect(x: bounds.width - 32, y: (bounds.height - 30) / 2, width: 30, height: 30)
        let id = stop ? "stop" : "send"
        let on = stop || !empty
        fill(send, on ? th.accent.withAlphaComponent(hover == id ? 0.85 : 1) : th.accent.withAlphaComponent(0.35), radius: 15)
        let ink = th.accent.luminance > 0.55 ? NSColor.black.withAlphaComponent(0.85) : NSColor.white
        symbol(stop ? "stop.fill" : "arrow.up", send, on ? ink : ink.withAlphaComponent(0.6), size: stop ? 10 : 12, weight: .bold)
        hit(send, id) { [weak self] in
            // Through the view: holding the controller here kept a closed tab's whole chat in memory.
            if stop { self?.chat?.controller?.stopClaude() } else { self?.chat?.submit() }
        }
        let hint = "@ files · / commands"
        let mono = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let hw = PageCanvas.textWidth(hint, mono)
        if send.minX - 12 - hw > x { text(hint, mono, th.dimText, x: send.minX - 12 - hw, y: (bounds.height - 15) / 2, width: hw + 2) }
        return bounds.height
    }

    private static var thumbnails: [String: NSImage] = [:]
    static func thumbnail(_ path: String) -> NSImage? {
        if let t = thumbnails[path] { return t }
        guard let img = NSImage(contentsOfFile: path) else { return nil }
        thumbnails[path] = img
        return img
    }

    private func attachMenu(at r: NSRect) {
        guard let c = chat?.controller else { return }
        let menu = NSMenu()
        let clip = ActionMenuItem("From Clipboard") { if !c.attachFromClipboard() { NSSound.beep() } }
        clip.isEnabled = c.clipboardHasAttachment
        menu.addItem(clip)
        menu.addItem(ActionMenuItem("From Finder…") { c.attachFromFinder() })
        ThemedDropdown.show(menu, under: self, rect: r, minWidth: 170)
    }

    private func modelMenu(at r: NSRect) {
        guard let c = chat?.controller else { return }
        if c.isCodex { return c.openModelPicker(at: r) }
        let menu = NSMenu()
        if c.isAgy {
            // Its own menu of them, as a card.
            menu.addItem(ActionMenuItem("Choose a model… (/model)") { if c.send("/model") { c.watchForMenu(command: "/model") } else { NSSound.beep() } })
            return ThemedDropdown.show(menu, under: self, rect: r, minWidth: 190)
        }
        let current = c.modelLabel.lowercased()
        for (label, alias) in [("Opus", "opus"), ("Sonnet", "sonnet"), ("Haiku", "haiku")] {
            menu.addItem(ActionMenuItem(label, checked: current.hasPrefix(alias)) { c.setModel(alias, label: label) })
        }
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Other… (/model)") { [weak self] in
            guard let v = self?.chat else { return }
            v.input.string = "/model "
            v.textDidChange(Notification(name: NSText.didChangeNotification))
            c.focusInput()
        })
        ThemedDropdown.show(menu, under: self, rect: r, minWidth: 160)
    }

    private func modeMenu(at r: NSRect) {
        guard let c = chat?.controller else { return }
        let menu = NSMenu()
        // The ones ⇧⇥ cycles through (auto mode where Claude Code offers it).
        for m in c.isAgy ? ["acceptEdits", "auto", "plan"] : ["default", "acceptEdits", "plan", "auto"] {
            menu.addItem(ActionMenuItem(ChatLog.modeName(m), checked: c.mode == m) { c.setMode(m) })
        }
        ThemedDropdown.show(menu, under: self, rect: r, minWidth: 180)
    }
}

/// Under the chat's header: the band of the conversation it covers, blurred, so what scrolls up under it is frosted
/// (its colors and shapes there, the words not), over the pane's own background.
final class ChatHeaderBackdrop: NSView {
    weak var canvas: ChatCanvas?
    private(set) var image: NSImage?
    /// How far down the picture the header's top is.
    private var inset: CGFloat = 0
    private var pending = false
    private static let radius: CGFloat = 9
    private static let context = CIContext(options: [.useSoftwareRenderer: false])
    /// How much more of the conversation than the header's height is taken: the active tab over it shows the rest,
    /// so the blur runs on up into the tab rather than stopping at the header's top.
    private static let intoTab: CGFloat = 48
    /// Taken this much further above and below too, so a scroll can slide the picture along with the conversation
    /// every frame, and it's made again only once the scroll stops (or goes past this).
    private static let margin: CGFloat = 240
    /// Where the conversation was scrolled to when the picture was made.
    private var madeAt: CGFloat = 0
    /// How far it's scrolled since: the picture moves up as much.
    private var shift: CGFloat { canvas.map { $0.visibleRect.minY - madeAt } ?? 0 }
    private var lastScroll: CFTimeInterval = 0
    private var settle: DispatchWorkItem?

    /// Scrolled: the picture slides with it; made again once the scrolling stops, or sooner if it's run out.
    func scrolled() {
        lastScroll = CACurrentMediaTime()
        if image == nil || abs(shift) > Self.margin - 20 { refreshSoon() }
        needsDisplay = true
        tabNeedsDisplay()
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshSoon() }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// The conversation drew: what's above may have changed (not while scrolling, when it's what came into view;
    /// the picture's made again once that stops).
    func contentDrew() {
        guard CACurrentMediaTime() - lastScroll > 0.2 else { return }
        refreshSoon()
    }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Once per pass, however often it's asked.
    func refreshSoon() {
        // In a tab behind another there's no one to see it: made when its tab's shown (viewDidMoveToWindow).
        guard !pending, window != nil else { return }
        pending = true
        // Each refresh draws the conversation above the view again and blurs it: no more than about 8 a second
        // (a scroll asked for one every frame, doubling the cost of drawing it).
        let wait = max(0, 0.12 - CACurrentMediaTime() + lastRefresh)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.pending = false
            self.lastRefresh = CACurrentMediaTime()
            self.refresh()
        }
    }
    private var lastRefresh: CFTimeInterval = 0

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshSoon()
    }

    private func refresh() {
        let pad = Self.radius * 2 + Self.margin
        guard let canvas, let (rep, top) = canvas.abovePicture(height: bounds.height + Self.intoTab, pad: pad), let cg = rep.cgImage else {
            image = nil
            needsDisplay = true
            tabNeedsDisplay()
            return
        }
        let input = CIImage(cgImage: cg)
        let scale = CGFloat(cg.width) / max(1, rep.size.width)
        let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputImageKey: input.clampedToExtent(), kCIInputRadiusKey: Self.radius * scale])
        guard let out = blur?.outputImage?.cropped(to: input.extent), let blurred = Self.context.createCGImage(out, from: input.extent) else { return }
        image = NSImage(cgImage: blurred, size: rep.size)
        madeAt = canvas.visibleRect.minY
        // The view's top meets the header's foot.
        inset = top - bounds.height
        needsDisplay = true
        tabNeedsDisplay()
    }

    /// The tab bars over it draw the top of the picture (see `drawAbove`).
    private func tabNeedsDisplay() {
        (window?.windowController as? TerminalWindowController)?.rootView.columns.forEach { $0.tabBar.needsDisplay = true }
    }

    /// The picture's part above the header, drawn in `view` (the tab bar) within `path`: the blur going on up into the
    /// active tab.
    func drawAbove(in view: NSView, within path: NSBezierPath) {
        guard let image, window != nil, !isHidden, superview?.isHidden == false else { return }
        let r = view.convert(convert(NSRect(x: 0, y: -inset - shift, width: bounds.width, height: image.size.height), to: nil), from: nil)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        image.draw(in: r, from: .zero, operation: .sourceOver, fraction: 0.85, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image else { return }
        // Only within the header: the room kept above and below the band (for the blur's edges) isn't drawn, nor is
        // anything past its foot (views don't clip what they draw to themselves by default any more).
        NSBezierPath(rect: bounds).addClip()
        // What was just above the view, its foot at the header's.
        image.draw(in: NSRect(x: 0, y: -inset - shift, width: bounds.width, height: image.size.height), from: .zero, operation: .sourceOver,
                   fraction: 0.85, respectFlipped: true, hints: nil)
    }
}

extension ChatItem {
    var isTools: Bool { if case .tools = kind { return true } else { return false } }
}
