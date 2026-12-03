import AppKit

// Chat: Claude Code in a pane, shown as a conversation instead of its terminal. Chat and Terminal are two views of one
// session: the chat is drawn from the session's transcript as it's written (ChatLog), and what you type in it goes to
// that same Claude Code in the terminal (pasted, then Return), so switching (the Chat | Terminal switch over the pane)
// loses nothing. A question Claude Code asks on its screen (a permission, a choice) is a card with its options as
// buttons, which press that option's number in the terminal. Settings › Claude Code › "Open Claude Code as a chat"
// makes it the view each new session starts in.

/// One pane's chat: its view, and the transcript it follows.
final class ChatController {
    private weak var pane: TerminalView?
    let view = ChatView()
    let toggle = ChatModeSwitch()
    private(set) var shown = false
    /// Chosen with the switch for the session running now (else the setting decides).
    private var chosen: Bool?
    private var session: String?
    private var path: String?
    private var offset: UInt64 = 0
    private var log = ChatLog()
    private var timer: Timer?
    private var reading = false
    private var checkedSessionAt = Date.distantPast
    private let queue = DispatchQueue(label: "solanum.chat")
    /// Dev aid (DevTools chat-transcript): a transcript to show, with no Claude Code running.
    var devPath: String?

    init(pane: TerminalView) {
        self.pane = pane
        view.isHidden = true
        view.controller = self
        toggle.isHidden = true
        toggle.onPick = { [weak self] chat in
            self?.chosen = chat
            self?.show(chat)
        }
        pane.addSubview(view)
        pane.addSubview(toggle)
    }

    /// Every second (with the agent's state): the switch while Claude Code runs here, and the chat when it's wanted.
    func update(claudeRunning: Bool) {
        guard let pane else { return }
        toggle.isHidden = !claudeRunning
        if !claudeRunning {
            if shown { show(false) }
            chosen = nil
            session = nil
            return
        }
        let want = chosen ?? Config.shared.claudeChat
        if want != shown { show(want) }
        if shown {
            view.refreshQuestion(pane)
            if pane.agent?.status != .waiting { readMode(pane) }
        }
    }

    func show(_ on: Bool) {
        guard let pane else { return }
        shown = on
        toggle.chat = on
        view.isHidden = !on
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

    /// Reads what's been added to the session's transcript (off the main thread), starting over when the session is
    /// another one (a /clear, say).
    private func follow() {
        guard let pane, !reading else { return }
        if let dev = devPath, path != dev {
            session = "dev"
            path = dev
            offset = 0
            log = ChatLog(isWorker: pane.tab?.worker != nil)
            view.setItems([], version: -1)
        }
        if devPath == nil, Date().timeIntervalSince(checkedSessionAt) > 2 || session == nil {
            checkedSessionAt = Date()
            let id = Projects.session(of: pane)
            if let id, id != session {
                session = id
                path = nil
                offset = 0
                log = ChatLog(isWorker: pane.tab?.worker != nil)
                view.setItems([], version: -1)
            }
        }
        guard let id = session else { return }
        reading = true
        let start = offset, known = path, log = self.log
        queue.async { [weak self] in
            let p = known ?? ClaudeSessions.transcript(id)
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
            let items = log.items, version = log.version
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
                self.view.setItems(items, version: version)
            }
        }
    }

    func layout(in bounds: NSRect) -> CGFloat {
        let w = ChatModeSwitch.width
        toggle.frame = NSRect(x: bounds.width - w - TerminalView.scrollbarStrip, y: 10, width: w, height: 24)
        view.frame = bounds
        return toggle.isHidden ? 0 : toggle.frame.maxY
    }

    /// What's typed in the chat, sent to Claude Code: pasted, then Return. A slash command is typed instead, as Claude
    /// Code reads commands only from what's typed.
    func send(_ text: String) -> Bool {
        guard let pane, pane.terminal.bracketedPaste else { return false }
        pane.updateAgent()
        if pane.agent?.status == .waiting { return false }
        if text.hasPrefix("/"), !text.contains("\n") {
            pane.send(text)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak pane] in pane?.send("\r") }
            return true
        }
        pane.sendPaste(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak pane] in pane?.send("\r") }
        return true
    }

    /// An option of the question on screen, pressed in the terminal: its number, or for a menu without numbers, the
    /// arrow keys to it and Return.
    func answer(_ key: String) {
        guard let pane else { return }
        let parts = key.split(separator: ":")
        guard parts.count == 3, parts[0] == "nav", let from = Int(parts[1]), let to = Int(parts[2]) else { return pane.send(key) }
        let arrow = to > from ? "\u{1b}[B" : "\u{1b}[A"
        pane.send(String(repeating: arrow, count: abs(to - from)))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak pane] in pane?.send("\r") }
    }

    /// Esc: stops what Claude is doing.
    func interrupt() { pane?.send("\u{1b}") }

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
    private var modeTarget: String?

    var modelLabel: String {
        if let p = pickedModel { return p }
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
        step(4)
        _ = pane
    }

    func readMode(_ pane: TerminalView) {
        // Its status line is under its input box, by the cursor (at the screen's foot only once output has filled it).
        let t = pane.terminal
        let rows = (max(0, t.cursorY - 3)..<min(t.rows, t.cursorY + 8)).map { t.screen[$0].text() }
        let m = ChatLog.permissionMode(rows)
        if m != mode {
            mode = m
            view.bar.needsDisplay = true
        }
    }

    /// Images going with the next message (files, shown as thumbnails in the bar): Claude Code attaches an image
    /// it's given by path.
    var images: [String] = [] { didSet { view.bar.needsDisplay = true; view.needsLayout = true } }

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
        images.append(path)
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
                images.append(url.path)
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
}

/// The Chat | Terminal switch over a pane running Claude Code.
final class ChatModeSwitch: NSView {
    static let width: CGFloat = 132
    var chat = false { didSet { needsDisplay = true } }
    var onPick: ((Bool) -> Void)?
    private static let font = NSFont.systemFont(ofSize: 11, weight: .semibold)

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let th = Config.shared.theme
        let bg = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        th.background.withAlphaComponent(0.85).setFill()
        bg.fill()
        th.foreground.withAlphaComponent(0.08).setFill()
        bg.fill()
        let half = bounds.width / 2
        for (i, title) in ["Chat", "Terminal"].enumerated() {
            let r = NSRect(x: CGFloat(i) * half, y: 0, width: half, height: bounds.height)
            let on = (i == 0) == chat
            if on {
                th.foreground.withAlphaComponent(th.isDark ? 0.18 : 0.13).setFill()
                let pill = r.insetBy(dx: 2, dy: 2)
                NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
            }
            let p = NSMutableParagraphStyle()
            p.alignment = .center
            let h = Self.font.ascender - Self.font.descender
            (title as NSString).draw(in: NSRect(x: r.minX, y: r.midY - h / 2 - 1, width: r.width, height: h + 2),
                                     withAttributes: [.font: Self.font, .foregroundColor: on ? th.foreground : th.dimText, .paragraphStyle: p])
        }
    }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        onPick?(p.x < bounds.width / 2)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

/// The chat: the conversation, scrolled, and the box to type in under it.
final class ChatView: NSView, NSTextViewDelegate {
    weak var controller: ChatController?
    private let scroll = NSScrollView()
    let canvas = ChatCanvas()
    private let inputScroll = NSScrollView()
    let input = ChatInputView()
    let bar = ChatInputBar()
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
        input.font = .systemFont(ofSize: 13)
        input.textContainerInset = NSSize(width: 6, height: 8)
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.delegate = self
        input.chat = self
        inputScroll.documentView = input
        inputScroll.drawsBackground = false
        inputScroll.hasVerticalScroller = true
        inputScroll.autohidesScrollers = true
        inputScroll.borderType = .noBorder
        addSubview(inputScroll)
        bar.chat = self
        addSubview(bar)
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }

    func applyTheme() {
        let th = Config.shared.theme
        input.textColor = th.foreground
        input.insertionPointColor = th.foreground
        needsDisplay = true
        canvas.needsDisplay = true
    }

    private var inputHeight: CGFloat {
        guard let lm = input.layoutManager, let tc = input.textContainer else { return 40 }
        lm.ensureLayout(for: tc)
        return min(180, max(40, lm.usedRect(for: tc).height + 16))
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 14
        let w = min(bounds.width - pad * 2, ChatCanvas.maxWidth)
        let x = ((bounds.width - w) / 2).rounded()
        let ih = inputHeight
        let barH: CGFloat = 32
        let box = NSRect(x: x, y: bounds.height - ih - barH - pad, width: w, height: ih + barH)
        inputScroll.frame = NSRect(x: box.minX + 8, y: box.minY, width: box.width - 16, height: ih)
        bar.frame = NSRect(x: box.minX + 6, y: box.maxY - barH, width: box.width - 12, height: barH - 4)
        input.frame.size.width = inputScroll.contentSize.width
        input.textContainer?.containerSize = NSSize(width: inputScroll.contentSize.width, height: .greatestFiniteMagnitude)
        input.textContainer?.widthTracksTextView = true
        let atBottom = canvas.isNearBottom
        scroll.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, box.minY - 8))
        canvas.frame.size.width = scroll.contentSize.width
        canvas.resize(stickToBottom: atBottom)
    }

    override func draw(_ dirtyRect: NSRect) {
        let th = Config.shared.theme
        // The box to type in.
        let box = NSRect(x: inputScroll.frame.minX - 8, y: inputScroll.frame.minY, width: inputScroll.frame.width + 16, height: bar.frame.maxY + 4 - inputScroll.frame.minY)
        let path = NSBezierPath(roundedRect: box, xRadius: 12, yRadius: 12)
        th.background.withAlphaComponent(0.35).setFill()
        path.fill()
        th.foreground.withAlphaComponent(0.07).setFill()
        path.fill()
        th.foreground.withAlphaComponent(window?.firstResponder === input ? 0.28 : 0.14).setStroke()
        path.lineWidth = 1
        path.stroke()
        if input.string.isEmpty {
            let hint = controller?.paneIsWorker.map { "Message \($0) directly (usually you'd ask the Lead)…" } ?? "Message Claude…  (⏎ sends, ⇧⏎ new line, esc stops it)"
            (hint as NSString).draw(at: NSPoint(x: inputScroll.frame.minX + 11, y: inputScroll.frame.minY + 10),
                                    withAttributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: th.dimText])
        }
    }

    func textDidChange(_ notification: Notification) {
        needsLayout = true
        needsDisplay = true
        bar.needsDisplay = true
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

    func setItems(_ items: [ChatItem], version v: Int) {
        guard v != version else { return }
        version = v
        let atBottom = canvas.isNearBottom
        canvas.items = items
        canvas.resize(stickToBottom: atBottom || v < 0)
    }

    /// The question on the terminal, if Claude Code's asking one, and what it's doing.
    func refreshQuestion(_ pane: TerminalView) {
        let status = pane.agent?.status
        var question: ChatCanvas.Question?
        if status == .waiting {
            // The whole screen: on a fresh one Claude Code draws near the top, not the foot.
            let rows = (0..<pane.terminal.rows).map { pane.terminal.screen[$0].text() }
            if let q = ChatLog.question(rows) {
                question = .init(text: q.text, options: q.options.map { ($0.key, $0.label) })
            } else {
                // No menu to read: what's on screen above the cursor, so it's clear what it's waiting for.
                let t = pane.terminal
                let near = (max(0, t.cursorY - 8)...min(t.rows - 1, t.cursorY + 2)).map { t.screen[$0].text().trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty && !$0.allSatisfy { "─│╭╮╰╯ ".contains($0) } }
                question = .init(text: Array(near.suffix(6)), options: [])
            }
        }
        var busy: String?
        if status == .working {
            // Its busy line is just above its input box, where the cursor is.
            let t = pane.terminal
            let rows = (max(0, t.cursorY - 10)..<min(t.rows, t.cursorY + 2)).map { t.screen[$0].text().trimmingCharacters(in: .whitespaces) }
            busy = rows.last { $0.contains("esc to interrupt") || ($0.contains("…") && $0.contains("(")) } ?? "Working…"
        }
        if question != canvas.question || busy != canvas.busy {
            // A new question comes into view.
            let atBottom = canvas.isNearBottom || (question != nil && canvas.question == nil)
            canvas.question = question
            canvas.busy = busy
            canvas.resize(stickToBottom: atBottom)
        }
    }

    /// Return in the box: the message goes to Claude Code.
    func submit() {
        var text = input.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = controller?.images ?? []
        guard !text.isEmpty || !images.isEmpty else { return }
        // The pictures by path, which Claude Code turns into attached images.
        if !images.isEmpty { text = (images.map(TerminalView.shellEscaped) + [text]).joined(separator: " ") }
        guard controller?.send(text) == true else {
            NSSound.beep()
            return
        }
        controller?.images = []
        input.string = ""
        needsLayout = true
        needsDisplay = true
        canvas.resize(stickToBottom: true)
    }
}

/// The box to type in: Return sends, ⇧Return is a new line, Esc stops Claude.
final class ChatInputView: NSTextView {
    weak var chat: ChatView?

    override func keyDown(with e: NSEvent) {
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if e.keyCode == 36 || e.keyCode == 76, !mods.contains(.shift), !mods.contains(.option), !hasMarkedText() {
            chat?.submit()
            return
        }
        if e.keyCode == 53, mods.isEmpty {
            chat?.controller?.interrupt()
            return
        }
        super.keyDown(with: e)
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

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == .png || type == .tiff, chat?.controller?.attachFromClipboard() == true { return true }
        return super.readSelection(from: pboard, type: type)
    }
}

/// The conversation, drawn.
final class ChatCanvas: PageCanvas {
    weak var chat: ChatView?
    static let maxWidth: CGFloat = 1100
    var items: [ChatItem] = []
    struct Question: Equatable {
        let text: [String]
        let options: [(String, String)]
        static func == (a: Question, b: Question) -> Bool { a.text == b.text && a.options.map(\.0) == b.options.map(\.0) && a.options.map(\.1) == b.options.map(\.1) }
    }
    var question: Question?
    var busy: String?
    /// Where the conversation starts: under what's over the pane's top right (the switch, the pills).
    var contentTop: CGFloat = 52 { didSet { if contentTop != oldValue { resize(stickToBottom: isNearBottom) } } }
    /// Tool groups opened (by item id), and tool calls showing their result (by call id).
    private var openGroups = Set<String>()
    private var openCalls = Set<String>()
    /// Tool results shown whole, past their first lines.
    private var fullResults = Set<String>()
    /// How many of the latest messages are drawn.
    private var shownCount = 150
    /// Where each message was drawn, and its text (for copying it).
    private var messageRects: [(NSRect, String)] = []

    private static let bodyFont = NSFont.systemFont(ofSize: 13)
    private static let smallFont = NSFont.systemFont(ofSize: 11.5)
    private static let boldFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let monoFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)

    var isNearBottom: Bool {
        guard let sv = enclosingScrollView else { return true }
        return sv.contentView.bounds.maxY >= frame.height - 40
    }

    func resize(stickToBottom: Bool) {
        let h = max(measure(), enclosingScrollView?.contentSize.height ?? 0)
        if abs(frame.height - h) > 0.5 { setFrameSize(NSSize(width: frame.width, height: h)) }
        needsDisplay = true
        if stickToBottom { scroll(NSPoint(x: 0, y: max(0, h - (enclosingScrollView?.contentSize.height ?? 0)))) }
    }

    override func mouseDown(with e: NSEvent) {
        super.mouseDown(with: e)
        // A click anywhere else goes back to typing.
        if hover == nil { chat?.controller?.focusInput() }
    }

    override func tip(for id: String) -> String? {
        if id.hasPrefix("group.") { return "Show each tool call" }
        if id.hasPrefix("call.") { return "Show what it returned" }
        return nil
    }

    override func render() -> CGFloat {
        let w = min(bounds.width - 28, Self.maxWidth)
        let x0 = ((bounds.width - w) / 2).rounded()
        // Clear of the switch and the pills over the top right.
        var y: CGFloat = contentTop
        messageRects = []
        if items.isEmpty {
            y += paragraph("Claude Code is running in this pane. Type below to talk to it; the switch at the top right shows its terminal.",
                           Self.smallFont, th.dimText, x: x0, y: y, width: w) + 16
        }
        // A long session's latest messages; earlier ones on asking (each is measured on every redraw).
        let from = max(0, items.count - shownCount)
        if from > 0 {
            let label = "Show earlier messages (\(from) more)"
            let lw = PageCanvas.textWidth(label, Self.smallFont)
            let r = NSRect(x: x0 + (w - lw) / 2 - 8, y: y, width: lw + 16, height: 22)
            fill(r, th.foreground.withAlphaComponent(hover == "earlier" ? 0.12 : 0.06), radius: 11)
            text(label, Self.smallFont, th.dimText, x: r.minX + 8, y: r.minY + 4, width: lw + 2)
            hit(r, "earlier") { [weak self] in
                guard let self else { return }
                self.shownCount += 150
                self.resize(stickToBottom: false)
            }
            y += 34
        }
        for item in items[from...] {
            y = draw(item, x: x0, y: y, width: w) + 12
        }
        if let q = question { y = drawQuestion(q, x: x0, y: y, width: w) + 12 }
        if let b = busy {
            symbol("sparkle", NSRect(x: x0, y: y, width: 14, height: 18), AgentStatus.working.color, size: 11)
            text(b, Self.smallFont, th.dimText, x: x0 + 20, y: y + 1, width: w - 20)
            y += 24
        }
        return y + 12
    }

    private func draw(_ item: ChatItem, x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        var y = y0
        switch item.kind {
        case .user(let t):
            // Yours: on a tint, at the right.
            let maxW = w * 0.82
            let tw = min(maxW - 24, PageCanvas.textWidth(t.split(separator: "\n").map(String.init).max { $0.count < $1.count } ?? t, Self.bodyFont) + 2)
            let h = attributedHeight(MarkdownLite.inline(t, font: Self.bodyFont, color: th.foreground), width: tw)
            let r = NSRect(x: x + w - tw - 24, y: y, width: tw + 24, height: h + 16)
            fill(r, th.accent.withAlphaComponent(th.isDark ? 0.22 : 0.14), radius: 12)
            drawAttributed(MarkdownLite.inline(t, font: Self.bodyFont, color: th.foreground), x: r.minX + 12, y: r.minY + 8, width: tw)
            messageRects.append((r, t))
            return r.maxY
        case .assistant(let t):
            symbol("sparkle", NSRect(x: x, y: y + 1, width: 14, height: 16), Config.shared.theme.accent, size: 11, weight: .semibold)
            let h = MarkdownLite.draw(t, in: self, x: x + 22, y: y, width: w - 22, measuring: measuring)
            messageRects.append((NSRect(x: x, y: y0, width: w, height: h), t))
            return y + h
        case .tools(let calls):
            let id = "group." + item.id
            let open = openGroups.contains(item.id)
            let failed = calls.contains { $0.failed }
            let summary = ChatLog.groupSummary(calls) + (failed ? " · one failed" : "")
            let r = NSRect(x: x + 18, y: y, width: min(w - 18, PageCanvas.textWidth(summary, Self.smallFont) + 36), height: 22)
            if hover == id { fill(r, th.foreground.withAlphaComponent(0.07), radius: 6) }
            symbol(open ? "chevron.down" : "chevron.right", NSRect(x: r.minX + 4, y: r.minY, width: 12, height: 22), th.dimText, size: 9, weight: .semibold)
            let plain = ChatLog.groupSummary(calls)
            text(plain, Self.smallFont, th.dimText, x: r.minX + 20, y: r.minY + 3, width: r.width - 22)
            if failed { text(" · one failed", Self.smallFont, th.ansi[1], x: r.minX + 20 + PageCanvas.textWidth(plain, Self.smallFont), y: r.minY + 3, width: 90) }
            hit(r, id) { [weak self] in self?.toggleGroup(item.id) }
            y += 24
            guard open else { return y }
            for c in calls {
                let cid = "call." + c.id
                let cr = NSRect(x: x + 34, y: y, width: w - 34, height: 20)
                if hover == cid { fill(cr, th.foreground.withAlphaComponent(0.06), radius: 5) }
                let mark = c.result == nil ? "circle.dotted" : c.failed ? "xmark.circle.fill" : "checkmark.circle.fill"
                symbol(mark, NSRect(x: cr.minX + 2, y: cr.minY, width: 14, height: 20), c.failed ? th.ansi[1] : c.result == nil ? th.dimText : th.ansi[2], size: 10)
                var right: CGFloat = 0
                if c.added + c.removed > 0 {
                    let a = "+\(c.added)", d = " −\(c.removed)"
                    right = PageCanvas.textWidth(a + d, Self.monoFont) + 6
                    text(a, Self.monoFont, th.ansi[2], x: cr.maxX - right, y: cr.minY + 3, width: right)
                    text(d, Self.monoFont, th.ansi[1], x: cr.maxX - right + PageCanvas.textWidth(a, Self.monoFont), y: cr.minY + 3, width: right)
                }
                text(c.summary, Self.monoFont, th.foreground.withAlphaComponent(0.85), x: cr.minX + 22, y: cr.minY + 3, width: cr.width - 26 - right)
                hit(cr, cid) { [weak self] in self?.toggleCall(c.id) }
                y += 21
                if openCalls.contains(c.id), let res = c.result {
                    // Its first 14 lines (all of them on asking), wrapped.
                    let all = res.split(separator: "\n", omittingEmptySubsequences: false)
                    let whole = fullResults.contains(c.id)
                    let shown = (whole ? Array(all) : Array(all.prefix(14))).joined(separator: "\n")
                    let a = MarkdownLite.wrappedMono(shown, font: Self.monoFont, color: th.dimText)
                    let ah = attributedHeight(a, width: w - 56 - 16)
                    let more = all.count > 14 && !whole
                    let box = NSRect(x: x + 56, y: y, width: w - 56, height: ah + 10 + (more ? 22 : 0))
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
                    y = box.maxY + 4
                }
            }
            return y
        case .brief(let t):
            return card(title: "Brief from the Lead", subtitle: "sent when it started", body: t, x: x, y: y, width: w, tint: th.accent)
        case .solanum(let t):
            let fromLead = t.hasPrefix("[From the Lead]")
            let body = t.replacingOccurrences(of: fromLead ? "[From the Lead]" : "[Solanum]", with: "", options: .anchored).trimmingCharacters(in: .whitespacesAndNewlines)
            // A report's workers, with what can be done with each (while they're still in the project).
            let names = fromLead ? [] : ProjectReports.workerNames(inReport: body)
            let live = names.isEmpty ? [] : (chat?.controller?.liveWorkers ?? [])
            let actionable = names.filter { live.contains($0) || chat?.controller?.workerState[$0] != nil }
            let isReport = !names.isEmpty
            return card(title: fromLead ? "From the Lead" : "Solanum", subtitle: fromLead ? nil : isReport ? "worker report" : nil, body: body, x: x, y: y, width: w,
                        tint: fromLead ? th.accent : AgentStatus.done.color, footer: actionable.isEmpty ? 0 : CGFloat(actionable.count) * 36 + 4) { [weak self] fy in
                self?.reportActions(actionable, x: x + 14, y: fy, width: w - 28)
            }
        case .plan(let plan):
            return drawPlan(plan, x: x, y: y, width: w)
        case .notice(let t):
            text(t, Self.smallFont, th.dimText, x: x, y: y, width: w, align: .center)
            return y + 18
        }
    }

    /// Dev aid: every tool group open, and every call's result.
    func devOpenAll() {
        for item in items { if case .tools(let calls) = item.kind { openGroups.insert(item.id); calls.forEach { openCalls.insert($0.id) } } }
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

    private static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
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
            case .plan(let p): return "Plan: " + p.workers.map { "\($0.name): \($0.task)" }.joined(separator: "\n") + (p.keep.isEmpty ? "" : "\nKept here: " + p.keep)
            }
        }.joined(separator: "\n\n")
    }

    private func card(title: String, subtitle: String?, body: String, x: CGFloat, y: CGFloat, width w: CGFloat, tint: NSColor,
                      footer: CGFloat = 0, drawFooter: ((CGFloat) -> Void)? = nil) -> CGFloat {
        let inner = w - 28
        let bodyH = MarkdownLite.draw(body, in: self, x: x + 14, y: y + 34, width: inner, measuring: true)
        let r = NSRect(x: x, y: y, width: w, height: 34 + bodyH + 12 + footer)
        fill(r, tint.withAlphaComponent(th.isDark ? 0.10 : 0.07), radius: 10)
        stroke(r, tint.withAlphaComponent(0.35), radius: 10)
        text(title, Self.boldFont, th.foreground, x: x + 14, y: y + 10, width: inner)
        if let s = subtitle {
            text(s, Self.smallFont, th.dimText, x: x + 20 + PageCanvas.textWidth(title, Self.boldFont), y: y + 12, width: inner)
        }
        _ = MarkdownLite.draw(body, in: self, x: x + 14, y: y + 34, width: inner, measuring: measuring)
        drawFooter?(y + 34 + bodyH + 8)
        return r.maxY
    }

    /// Under a report: for each of its workers, Diff, Merge and Discard (or what became of it).
    private func reportActions(_ names: [String], x: CGFloat, y y0: CGFloat, width w: CGFloat) {
        guard let c = chat?.controller else { return }
        var y = y0
        for name in names {
            line(y, from: x, to: x + w, th.foreground.withAlphaComponent(0.1))
            text(name, Self.boldFont, th.foreground, x: x, y: y + 9, width: w * 0.35)
            if let state = c.workerState[name] {
                text(state, Self.smallFont, th.dimText, x: x + w * 0.35, y: y + 10, width: w * 0.65, align: .right)
            } else {
                var bx = x + w
                let armed = c.arming == name
                bx -= button(armed ? "Discard its work?" : "Discard", id: "discard." + name, x: bx, y: y + 5, height: 26, style: armed ? .danger : .plain, rightAligned: true) {
                    c.act(.discard, on: name)
                } + 6
                bx -= button("Merge", id: "merge." + name, x: bx, y: y + 5, height: 26, style: .primary, rightAligned: true) { c.act(.merge, on: name) } + 6
                _ = button("Diff", id: "diff." + name, x: bx, y: y + 5, height: 26, style: .secondary, rightAligned: true) { c.act(.diff, on: name) }
            }
            y += 36
        }
    }

    /// A Lead's proposed split: why, each worker and its task, what it keeps, and Start, Keep it all here, Edit.
    private func drawPlan(_ plan: ChatPlan, x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        let tint = th.accent
        let inner = w - 28
        let state = chat?.controller?.planState[plan.id]
        // Measured, then drawn.
        func body(_ draw: Bool, _ top: CGFloat) -> CGFloat {
            var y = top
            let kept = plan.keep.isEmpty ? 0 : 1
            if draw {
                text("Plan", Self.boldFont, th.foreground, x: x + 14, y: y, width: inner)
                text("\(plan.workers.count) worker\(plan.workers.count == 1 ? "" : "s")" + (kept > 0 ? ", 1 piece kept here" : ""), Self.smallFont, th.dimText,
                     x: x + 22 + PageCanvas.textWidth("Plan", Self.boldFont), y: y + 2, width: inner)
            }
            y += 24
            if !plan.summary.isEmpty {
                let a = MarkdownLite.inline(plan.summary, font: Self.bodyFont, color: th.foreground)
                y += (draw ? drawAttributed(a, x: x + 14, y: y, width: inner) : attributedHeight(a, width: inner)) + 10
            }
            for wk in plan.workers {
                if draw { fill(NSRect(x: x + 14, y: y, width: inner, height: 1), th.foreground.withAlphaComponent(0.1)) }
                y += 8
                let where_ = plan.worktrees ? "own worktree" : "shared folder" + (wk.files.isEmpty ? "" : " · " + wk.files.joined(separator: ", "))
                if draw {
                    text(wk.name, Self.boldFont, th.foreground, x: x + 14, y: y, width: inner * 0.5)
                    text(where_, Self.smallFont, th.dimText, x: x + 14 + inner * 0.4, y: y + 2, width: inner * 0.6, align: .right)
                }
                y += 20
                let task = wk.task.split(separator: "\n").prefix(3).joined(separator: " ")
                y += (draw ? paragraph(task, Self.smallFont, th.dimText, x: x + 14, y: y, width: inner, maxLines: 3)
                           : min(attributedHeight(NSAttributedString(string: task, attributes: [.font: Self.smallFont]), width: inner), 3 * 17)) + 8
            }
            if !plan.keep.isEmpty {
                if draw { fill(NSRect(x: x + 14, y: y, width: inner, height: 1), th.foreground.withAlphaComponent(0.1)) }
                y += 8
                if draw { text("Kept here", Self.boldFont, th.foreground, x: x + 14, y: y, width: inner) }
                y += 20
                y += (draw ? paragraph(plan.keep, Self.smallFont, th.dimText, x: x + 14, y: y, width: inner, maxLines: 3)
                           : min(attributedHeight(NSAttributedString(string: plan.keep, attributes: [.font: Self.smallFont]), width: inner), 3 * 17)) + 8
            }
            y += 6
            if let state {
                if draw { text(state, Self.smallFont, th.foreground, x: x + 14, y: y + 4, width: inner) }
                y += 24
            } else if plan.answered {
                if draw { text("Answered", Self.smallFont, th.dimText, x: x + 14, y: y + 4, width: inner) }
                y += 24
            } else {
                if draw, let c = chat?.controller {
                    var bx = x + 14
                    bx += button("Start \(plan.workers.count) worker\(plan.workers.count == 1 ? "" : "s")", id: "plan.start." + plan.id, x: bx, y: y, height: 28, style: .primary) { c.startPlan(plan) } + 8
                    bx += button("Keep it all here", id: "plan.keep." + plan.id, x: bx, y: y, height: 28, style: .secondary) { c.keepPlan(plan) } + 8
                    _ = button("Edit plan", id: "plan.edit." + plan.id, x: bx, y: y, height: 28, style: .plain) { c.editPlan() }
                }
                y += 34
                if draw { text("Or reply in words: \"go\", \"keep the deps here\"…", Self.smallFont, th.dimText, x: x + 14, y: y, width: inner) }
                y += 20
            }
            return y - top
        }
        let h = body(false, y0 + 12) + 24
        let r = NSRect(x: x, y: y0, width: w, height: h)
        fill(r, tint.withAlphaComponent(th.isDark ? 0.10 : 0.07), radius: 10)
        stroke(r, tint.withAlphaComponent(0.4), radius: 10)
        _ = body(!measuring, y0 + 12)
        return r.maxY
    }

    private func drawQuestion(_ q: Question, x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        let tint = AgentStatus.waiting.color
        var y = y0 + 12
        let inner = w - 28
        // Measured first, for the card behind it.
        var h: CGFloat = 12 + 20
        for l in q.text { h += l.isEmpty ? 8 : attributedHeight(NSAttributedString(string: l, attributes: [.font: Self.monoFont]), width: inner) + 2 }
        h += CGFloat(q.options.count) * 32 + 10 + (q.options.isEmpty ? 34 : 22)
        let r = NSRect(x: x, y: y0, width: w, height: h)
        fill(r, tint.withAlphaComponent(th.isDark ? 0.12 : 0.08), radius: 10)
        stroke(r, tint.withAlphaComponent(0.5), radius: 10)
        text(q.options.isEmpty ? "Claude Code is waiting for you in the terminal" : "Claude Code is asking", Self.boldFont, th.foreground, x: x + 14, y: y, width: inner)
        y += 22
        for l in q.text {
            if l.isEmpty { y += 8; continue }
            y += paragraph(l, Self.monoFont, th.foreground.withAlphaComponent(0.85), x: x + 14, y: y, width: inner) + 2
        }
        y += 6
        for (key, label) in q.options {
            let id = "answer." + key
            let br = NSRect(x: x + 14, y: y, width: inner, height: 28)
            fill(br, th.foreground.withAlphaComponent(hover == id ? 0.14 : 0.07), radius: 7)
            text("\(key)", Self.monoFont, th.dimText, x: br.minX + 10, y: br.minY + 7, width: 16)
            text(label, Self.bodyFont, th.foreground, x: br.minX + 28, y: br.minY + 6, width: br.width - 36)
            hit(br, id) { [weak self] in self?.chat?.controller?.answer(key) }
            y += 32
        }
        if q.options.isEmpty {
            // Nothing to press here: the way to answer, as a button.
            button("Answer in the Terminal", id: "terminal", x: x + 14, y: y + 2, height: 26, symbol: "terminal", style: .primary) { [weak self] in
                self?.chat?.controller?.showTerminal()
            }
            return r.maxY
        }
        let link = "Answer in the terminal instead"
        let lw = PageCanvas.textWidth(link, Self.smallFont)
        let lr = NSRect(x: x + 14, y: y + 2, width: lw, height: 18)
        text(link, Self.smallFont, hover == "terminal" ? th.foreground : th.accent, x: lr.minX, y: lr.minY, width: lw + 2)
        hit(lr, "terminal") { [weak self] in self?.chat?.controller?.showTerminal() }
        return r.maxY
    }

    // MARK: Text

    func attributedHeight(_ a: NSAttributedString, width: CGFloat) -> CGFloat {
        ceil(a.boundingRect(with: NSSize(width: max(1, width), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
    }

    @discardableResult
    func drawAttributed(_ a: NSAttributedString, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        let h = attributedHeight(a, width: width)
        let r = NSRect(x: x, y: y, width: width, height: h)
        if visible(r) { a.draw(with: r, options: [.usesLineFragmentOrigin, .usesFontLeading]) }
        return h
    }
}

/// Markdown as Claude writes it, drawn simply: paragraphs, headings, lists, quotes, rules and fenced code, with bold,
/// italics, inline code and links within lines.
enum MarkdownLite {
    static func inline(_ s: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let parsed = (try? NSAttributedString(markdown: s, options: .init(allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                                         failurePolicy: .returnPartiallyParsedIfPossible)))
            ?? NSAttributedString(string: s)
        let th = Config.shared.theme
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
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
    static func draw(_ s: String, in canvas: ChatCanvas, x: CGFloat, y y0: CGFloat, width w: CGFloat, measuring: Bool) -> CGFloat {
        let th = Config.shared.theme
        let body = NSFont.systemFont(ofSize: 13)
        let mono = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        var y = y0
        var lines = s.components(separatedBy: "\n")[...]
        var paragraph: [String] = []
        func flush() {
            guard !paragraph.isEmpty else { return }
            let a = inline(paragraph.joined(separator: "\n"), font: body, color: th.foreground)
            y += (measuring ? canvas.attributedHeight(a, width: w) : canvas.drawAttributed(a, x: x, y: y, width: w)) + 8
            paragraph = []
        }
        while let line = lines.popFirst() {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") {
                flush()
                var code: [String] = []
                while let l = lines.popFirst(), !l.trimmingCharacters(in: .whitespaces).hasPrefix("```") { code.append(l) }
                // Long lines wrap (at any character) rather than run off the box.
                let a = wrappedMono(code.joined(separator: "\n").replacingOccurrences(of: "\t", with: "    "), font: mono, color: th.foreground.withAlphaComponent(0.9))
                let th2 = canvas.attributedHeight(a, width: w - 20)
                let r = NSRect(x: x, y: y, width: w, height: th2 + 14)
                if !measuring {
                    canvas.fill(r, th.foreground.withAlphaComponent(0.06), radius: 8)
                    canvas.drawAttributed(a, x: x + 10, y: y + 7, width: w - 20)
                }
                y += r.height + 8
            } else if t.isEmpty {
                flush()
            } else if let level = t.firstIndex(where: { $0 != "#" }).map({ t.distance(from: t.startIndex, to: $0) }), level > 0, level <= 6, t.dropFirst(level).hasPrefix(" ") {
                flush()
                let size: CGFloat = level == 1 ? 17 : level == 2 ? 15 : 13.5
                let a = inline(String(t.dropFirst(level + 1)), font: .systemFont(ofSize: size, weight: .semibold), color: th.foreground)
                y += 2
                y += (measuring ? canvas.attributedHeight(a, width: w) : canvas.drawAttributed(a, x: x, y: y, width: w)) + 6
            } else if t == "---" || t == "***" {
                flush()
                if !measuring { canvas.fill(NSRect(x: x, y: y + 6, width: w, height: 1), th.foreground.withAlphaComponent(0.15)) }
                y += 14
            } else if let m = listMarker(line) {
                flush()
                let indent = CGFloat(m.depth) * 16
                let a = inline(m.text, font: body, color: th.foreground)
                if !measuring { canvas.text(m.marker, body, th.dimText, x: x + indent, y: y, width: 22) }
                let tx = x + indent + (m.marker.count > 1 ? 22 : 14)
                y += (measuring ? canvas.attributedHeight(a, width: w - (tx - x)) : canvas.drawAttributed(a, x: tx, y: y, width: w - (tx - x))) + 4
            } else if t.hasPrefix(">") {
                flush()
                let a = inline(String(t.dropFirst()).trimmingCharacters(in: .whitespaces), font: body, color: th.dimText)
                let h = canvas.attributedHeight(a, width: w - 14)
                if !measuring {
                    canvas.fill(NSRect(x: x, y: y, width: 3, height: h), th.foreground.withAlphaComponent(0.2), radius: 1.5)
                    canvas.drawAttributed(a, x: x + 12, y: y, width: w - 14)
                }
                y += h + 4
            } else if t.hasPrefix("|") {
                // A table: its rows in columns, the first row bold; a cell too wide for its column ends in "…".
                flush()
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
                y = table(rows, in: canvas, x: x, y: y, width: w, measuring: measuring) + 8
            } else {
                paragraph.append(line)
            }
        }
        flush()
        return max(18, y - y0 - 4)
    }

    /// Monospaced text that wraps at any character.
    static func wrappedMono(_ s: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byCharWrapping
        p.lineSpacing = 2
        return NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: p])
    }

    /// A table's rows in columns sized to their contents (shrunk to fit `width`): the first row bold, a rule under it.
    static func table(_ rows: [[String]], in canvas: ChatCanvas, x: CGFloat, y y0: CGFloat, width w: CGFloat, measuring: Bool) -> CGFloat {
        guard !rows.isEmpty else { return y0 }
        let th = Config.shared.theme
        let body = NSFont.systemFont(ofSize: 12.5), bold = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        let n = rows.map(\.count).max() ?? 0
        var widths = (0..<n).map { c in rows.enumerated().map { i, r in c < r.count ? PageCanvas.textWidth(r[c], i == 0 ? bold : body) : 0 }.max() ?? 0 }
        widths = widths.map { min($0, 360) + 16 }
        let total = widths.reduce(0, +)
        if total > w { widths = widths.map { $0 * w / total } }
        var y = y0
        for (i, r) in rows.enumerated() {
            var cx = x
            if !measuring {
                for (c, cell) in r.enumerated() where c < n {
                    canvas.text(cell, i == 0 ? bold : body, th.foreground.withAlphaComponent(i == 0 ? 1 : 0.9), x: cx, y: y + 3, width: widths[c] - 12)
                    cx += widths[c]
                }
            }
            y += 22
            if !measuring { canvas.fill(NSRect(x: x, y: y - 1, width: min(w, total), height: 1), th.foreground.withAlphaComponent(i == 0 ? 0.2 : 0.07)) }
        }
        return y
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

/// Under the box to type in: + (files as @mentions), the model, the permission mode, and send.
final class ChatInputBar: PageCanvas {
    weak var chat: ChatView?
    private static let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)

    override func tip(for id: String) -> String? {
        switch id {
        case "attach": return "Add a picture or files: from the clipboard, or from Finder"
        case "model": return "The model: picking one types /model in Claude Code"
        case "mode": return "Claude Code's permission mode (⇧⇥ in the terminal)"
        case "send": return "Send (⏎)"
        default: return nil
        }
    }

    private func chip(_ label: String, id: String, x: CGFloat, symbol sym: String?) -> CGFloat {
        let w = PageCanvas.textWidth(label, Self.font) + (sym == nil ? 16 : 30)
        let r = NSRect(x: x, y: (bounds.height - 22) / 2, width: w, height: 22)
        fill(r, th.foreground.withAlphaComponent(hover == id ? 0.13 : 0.06), radius: 11)
        var tx = r.minX + 8
        if let sym {
            symbol(sym, NSRect(x: tx - 1, y: r.minY, width: 14, height: 22), th.dimText, size: 10)
            tx += 14
        }
        text(label, Self.font, th.foreground.withAlphaComponent(0.85), x: tx, y: r.minY + 3, width: w)
        return w
    }

    override func render() -> CGFloat {
        guard let c = chat?.controller else { return bounds.height }
        var x: CGFloat = 4
        // +
        let plus = NSRect(x: x, y: (bounds.height - 22) / 2, width: 22, height: 22)
        fill(plus, th.foreground.withAlphaComponent(hover == "attach" ? 0.13 : 0.06), radius: 11)
        symbol("plus", plus, th.dimText, size: 10, weight: .semibold)
        hit(plus, "attach") { [weak self] in self?.attachMenu(at: plus) }
        x += 28
        // Pictures going with the message: thumbnails, each with × on hover.
        for (i, path) in c.images.enumerated() {
            let r = NSRect(x: x, y: (bounds.height - 24) / 2, width: 24, height: 24)
            if visible(r), let img = Self.thumbnail(path) {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).addClip()
                img.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
            }
            stroke(r, th.foreground.withAlphaComponent(0.25), radius: 5)
            let id = "image.\(i)"
            if hover == id {
                fill(r, NSColor.black.withAlphaComponent(0.45), radius: 5)
                symbol("xmark", r, .white, size: 9, weight: .bold)
            }
            hit(r, id) { c.images.remove(at: i) }
            x += 30
        }
        let mw = chip(c.modelLabel, id: "model", x: x, symbol: "cpu")
        let modelRect = NSRect(x: x, y: 0, width: mw, height: bounds.height)
        hit(modelRect, "model") { [weak self] in self?.modelMenu(at: modelRect) }
        x += mw + 6
        let modeW = chip(ChatLog.modeName(c.mode), id: "mode", x: x, symbol: c.mode == "plan" ? "list.bullet.clipboard" : c.mode == "default" ? "hand.raised" : "checkmark.shield")
        let modeRect = NSRect(x: x, y: 0, width: modeW, height: bounds.height)
        hit(modeRect, "mode") { [weak self] in self?.modeMenu(at: modeRect) }
        x += modeW + 10
        // Send, at the right, and the hint before it.
        let empty = (chat?.input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) && c.images.isEmpty
        let send = NSRect(x: bounds.width - 26, y: (bounds.height - 24) / 2, width: 24, height: 24)
        fill(send, empty ? th.foreground.withAlphaComponent(0.1) : th.accent.withAlphaComponent(hover == "send" ? 0.85 : 1), radius: 12)
        symbol("arrow.up", send, empty ? th.dimText : .white, size: 11, weight: .bold)
        hit(send, "send") { [weak self] in self?.chat?.submit() }
        let hint = "@ files · / commands"
        let hw = PageCanvas.textWidth(hint, Self.font)
        if send.minX - 10 - hw > x { text(hint, Self.font, th.dimText, x: send.minX - 10 - hw, y: (bounds.height - 15) / 2, width: hw + 2) }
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
        let menu = NSMenu()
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
        for m in ["default", "acceptEdits", "plan"] {
            menu.addItem(ActionMenuItem(ChatLog.modeName(m), checked: c.mode == m) { c.setMode(m) })
        }
        ThemedDropdown.show(menu, under: self, rect: r, minWidth: 180)
    }
}
