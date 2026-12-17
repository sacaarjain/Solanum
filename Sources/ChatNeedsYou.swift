import AppKit

// "Needs you", over the chat's box: every question still waiting for you, the Lead's (ChatWorkers.waiting) and those of
// workers stopped on one on their own screens. One line until it's clicked, then a row for each: a click goes to it, and
// under the pointer a row has Reply and ✕ (not shown again this session).

final class ChatNeedsYou: PageCanvas {
    weak var chat: ChatView?
    private(set) var asks: [ChatWorkers.Ask] = []
    /// How many of them, the first, are the one worker's the chat shows (nil: everyone shows).
    private(set) var own: Int?
    /// The workers a question waits from or about, for their dots in the header.
    private(set) var waits = Set<String>()
    private(set) var open = false
    /// How far its rows are scrolled, when there are more than show.
    private var scrolled: CGFloat = 0

    private static let headH: CGFloat = 34, rowH: CGFloat = 34, maxRows = 6
    private static let font = NSFont.systemFont(ofSize: 12.5), boldFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let textFont = NSFont.systemFont(ofSize: 13)

    /// What waits now; whether that's changed.
    func show(_ list: [ChatWorkers.Ask], own n: Int? = nil, waits who: Set<String> = []) -> Bool {
        guard list != asks || n != own || who != waits else { return false }
        asks = list
        own = n
        waits = who
        if asks.isEmpty {
            open = false
            stopGlide()
            shownPart = 0
        }
        needsDisplay = true
        return true
    }

    /// How tall it is in a chat `room` tall: its rows are no more than about half of that.
    func height(in room: CGFloat) -> CGFloat {
        let rows = CGFloat(min(asks.count, Self.maxRows, max(2, Int(room * 0.45 / Self.rowH)))) * Self.rowH
        return Self.headH + (shownPart == 1 ? rows : (rows * shownPart).rounded())
    }

    private var most: CGFloat { max(0, CGFloat(asks.count) * Self.rowH - (bounds.height - Self.headH)) }

    override func scrollWheel(with e: NSEvent) {
        guard open, most > 0 else { return super.scrollWheel(with: e) }
        let d = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * Self.rowH
        scroll(to: scrolled - d)
        refreshPointer()
    }

    func scroll(to y: CGFloat) {
        scrolled = y
        needsDisplay = true
    }

    private func toggle() {
        open.toggle()
        if open { scrolled = 0 }
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            stopGlide()
            return reach(open ? 1 : 0)
        }
        glideFrom = (shownPart, CACurrentMediaTime())
        if glide == nil {
            // (A timer, not the display's link: that stops while the window's covered, and left it open with no height.)
            let t = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] _ in self?.glideStep() }
            RunLoop.main.add(t, forMode: .common)
            glide = t
        }
    }

    // Opening, it slides up from its line, quickly, its rows coming in as it goes; closing, back down into it.

    /// How much of its rows shows: 0 folded, 1 open.
    private var shownPart: CGFloat = 0
    private var glide: Timer?
    private var glideFrom: (part: CGFloat, at: CFTimeInterval) = (0, 0)
    private static let glideTime: CFTimeInterval = 0.19
    var gliding: Bool { glide != nil }

    /// Dev aid (headless): when each frame of it was drawn and how tall it was.
    private var devFrames: [(CFTimeInterval, CGFloat)] = []

    private func glideStep() {
        defer {
            if Headless.active {
                let before = CACurrentMediaTime()
                chat?.layoutSubtreeIfNeeded()
                devFrames.append((CACurrentMediaTime() - before, frame.height))
                if !gliding {
                    FileHandle.standardError.write("needs-glide: \(devFrames.count) frames, layout ms \(devFrames.map { String(format: "%.1f", $0.0 * 1000) }) heights \(devFrames.map { Int($0.1) }) bottom=\(chat?.canvas.isNearBottom ?? false)\n".data(using: .utf8)!)
                    devFrames = []
                }
            }
        }
        let t = min(1, max(0, (CACurrentMediaTime() - glideFrom.at) / Self.glideTime)), to: CGFloat = open ? 1 : 0
        if t >= 1 { stopGlide() }
        reach(t >= 1 ? to : glideFrom.part + (to - glideFrom.part) * CGFloat(1 - pow(1 - t, 3)))
    }

    private func reach(_ part: CGFloat) {
        shownPart = part
        needsDisplay = true
        chat?.needsLayout = true
        chat?.needsDisplay = true
    }

    private func stopGlide() {
        glide?.invalidate()
        glide = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window == nil, gliding else { return }
        stopGlide()
        shownPart = open ? 1 : 0
    }

    override func tip(for id: String) -> String? {
        if id.hasPrefix("need.close.") { return "Don't show this one again" }
        if id == "need.clear" { return "Take all of these off the list" }
        if id.hasPrefix("need.reply.") { return "Quote it in your message" }
        return nil
    }

    override func render() -> CGFloat {
        guard !asks.isEmpty else { return bounds.height }
        scrolled = min(max(0, scrolled), most)
        let r = bounds
        fill(r, th.isDark ? NSColor.black.withAlphaComponent(0.28) : th.foreground.withAlphaComponent(0.04), radius: 12)
        // Its line: how many, the first one's text while it's folded, and which way it opens.
        if hover == "need.toggle", !open { fill(r, th.foreground.withAlphaComponent(0.05), radius: 12) }
        fill(NSRect(x: r.minX + 13, y: r.minY + Self.headH / 2 - 4, width: 8, height: 8), own == 0 ? th.dimText.withAlphaComponent(0.5) : AgentStatus.waiting.color, radius: 4)
        var x = r.minX + 31
        let said = ChatFocus.needs(asks.count, own: own)
        x += text(said.said, Self.boldFont, th.foreground.withAlphaComponent(own == 0 ? 0.6 : 0.92), x: x, y: r.minY + 9, width: r.width - 60) + 9
        if let more = said.more { text(more, Self.font, th.dimText, x: x, y: r.minY + 9, width: r.maxX - 36 - x) } else if !open { text(Self.line(asks[0].text), Self.font, th.dimText, x: x, y: r.minY + 9, width: r.maxX - 36 - x) }
        symbol(open ? "chevron.down" : "chevron.up", NSRect(x: r.maxX - 28, y: r.minY, width: 16, height: Self.headH), th.dimText, size: 9.5, weight: .semibold)
        hit(NSRect(x: r.minX, y: r.minY, width: r.width, height: Self.headH), "need.toggle") { [weak self] in self?.toggle() }
        // Open, with several of Claude's own: all of them at once. (A worker stopped on one waits whatever's closed here.)
        let own = asks.filter { $0.kind == .question }
        if open, own.count > 1 {
            let w = PageCanvas.textWidth("Clear all", Self.font) + 1
            text("Clear all", Self.font, hover == "need.clear" ? th.foreground : th.accent, x: r.maxX - 40 - w, y: r.minY + 9, width: w)
            hit(NSRect(x: r.maxX - 46 - w, y: r.minY, width: w + 12, height: Self.headH), "need.clear") { [weak self] in self?.chat?.controller?.dismiss(own) }
        }
        if shownPart > 0 { rows(NSRect(x: r.minX, y: r.minY + Self.headH, width: r.width, height: r.height - Self.headH)) }
        stroke(r, th.foreground.withAlphaComponent(0.14), radius: 12)
        return bounds.height
    }

    private func rows(_ part: NSRect) {
        guard !measuring, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).addClip()
        ctx.clip(to: part)
        ctx.setAlpha(min(1, shownPart * 1.4))
        for (i, a) in asks.enumerated() {
            let r = NSRect(x: part.minX, y: part.minY + CGFloat(i) * Self.rowH - scrolled, width: part.width, height: Self.rowH)
            let seen = r.intersection(part)
            guard !seen.isEmpty else { continue }
            let hot = ["need.\(i)", "need.reply.\(i)", "need.close.\(i)"].contains(hover)
            if hot { fill(r, th.foreground.withAlphaComponent(0.07)) }
            line(r.minY, from: r.minX, to: r.maxX, th.foreground.withAlphaComponent(0.08))
            hit(seen, "need.\(i)") { [weak self] in self?.chat?.go(to: a) }
            var x = r.minX + 12, right = r.maxX - 12
            if hot {
                symbol("xmark", NSRect(x: right - 16, y: r.minY, width: 16, height: r.height), hover == "need.close.\(i)" ? th.foreground : th.dimText, size: 9.5, weight: .semibold)
                hit(NSRect(x: right - 20, y: r.minY, width: 28, height: r.height).intersection(part), "need.close.\(i)") { [weak self] in self?.chat?.controller?.dismiss([a]) }
                right -= 26
                let w = PageCanvas.textWidth("Reply", Self.font)
                text("Reply", Self.font, hover == "need.reply.\(i)" ? th.foreground : th.accent, x: right - w, y: r.minY + 9, width: w + 1)
                hit(NSRect(x: right - w - 6, y: r.minY, width: w + 10, height: r.height).intersection(part), "need.reply.\(i)") { [weak self] in self?.chat?.reply(a.text, worker: a.worker) }
                right -= w + 12
            }
            if let w = a.worker, let look = chat?.canvas.look, let c = look.colors[w] {
                x += nameChip(w, c, gone: look.gone[w] != nil, small: true, x: x, y: r.minY + 7, maxWidth: r.width * 0.45) + 9
            } else if a.worker != nil || chat?.canvas.look.names.isEmpty == false {
                x += text(a.worker ?? "Lead", Self.font, th.foreground.withAlphaComponent(0.85), x: x, y: r.minY + 9, width: r.width * 0.4) + 9
            }
            text(Self.line(a.text), Self.textFont, th.foreground, x: x, y: r.minY + 8.5, width: right - x)
        }
        if most > 0, !gliding {
            // More than show: where its rows are.
            let knob = max(20, part.height * part.height / (part.height + most))
            fill(NSRect(x: part.maxX - 5, y: part.minY + 2 + (part.height - 4 - knob) * scrolled / most, width: 3, height: knob), th.foreground.withAlphaComponent(0.25), radius: 1.5)
        }
        ctx.restoreGState()
    }

    private static func line(_ s: String) -> String { s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ") }

    // MARK: What waits

    /// `asks` with the workers stopped on a question (`stopped`: name, and what it asks), each once: not when the Lead's
    /// words already ask it, after it was told of it or with the same text.
    static func adding(_ stopped: [(name: String, text: String)], to asks: [ChatWorkers.Ask], items: [ChatItem]) -> [ChatWorkers.Ask] {
        var out = asks
        for s in stopped {
            let theirs = asks.filter { $0.worker == s.name }
            if !theirs.isEmpty {
                if theirs.contains(where: { ChatQuotes.quotes($0.text, s.text) || ChatQuotes.quotes(s.text, $0.text) }) { continue }
                let told = items.lastIndex { item in
                    guard case .solanum(let t) = item.kind, t.hasPrefix("[Solanum]"),
                          let n = ChatWorkers.note(t.dropFirst("[Solanum]".count).trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
                    return n.name == s.name && n.kind == .asks
                }
                if let told, items[told...].contains(where: { i in theirs.contains { $0.item == i.id } }) { continue }
            }
            out.append(ChatWorkers.Ask(id: askID(s.name) + s.text, kind: .worker, item: nil, worker: s.name, text: s.text))
        }
        return out
    }

    static func askID(_ worker: String) -> String { "worker:\(worker):" }
}

extension Projects {
    /// settle_questions: the call itself, in the transcript, is what takes them off (ChatWorkers.waiting); this says what's left.
    static func settleQuestions(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let asks = pane.chat.flatMap { $0.view.isHidden ? nil : $0.view.canvas.threads.asks }
            return ProjectTools.reply(ChatQuestions.reply(ChatQuestions.settles(req.args), asks))
        }
    }
}

extension ChatController {
    /// "Needs you" brought up to date: what the Lead's chat leaves waiting, and the workers stopped on a question now.
    func refreshNeeds(_ pane: TerminalView) {
        var asks = view.canvas.threads.asks
        if let tab = pane.tab, let p = tab.group?.project, p.leadPane == pane.paneID {
            let names = AgentWords.asking(in: tab)
            // One that's gone on: its next question shows, even in the same words.
            for id in dismissed where id.hasPrefix("worker:") && !names.contains(where: { id.hasPrefix(ChatNeedsYou.askID($0)) }) { allowAgain(id) }
            if !names.isEmpty {
                let stopped = names.map { n -> (name: String, text: String) in
                    let t = workerTab(n)
                    let said = t.flatMap { AgentWords.question(on: $0.focusedPane) } ?? t?.worker?.askedAbout
                    return (n, AgentRailStatus.asks(said) ?? "Waiting for an answer in its tab")
                }
                asks = ChatNeedsYou.adding(stopped, to: asks, items: view.canvas.items)
            }
        }
        asks.removeAll { dismissed.contains($0.id) }
        view.setNeeds(ChatWorkers.newestFirst(asks))
    }
}

extension ChatView {
    func setNeeds(_ asks: [ChatWorkers.Ask]) {
        // One worker's first, and whose each is, for the dots in the header.
        let items = canvas.items, found = canvas.threads
        let waits = Set(asks.flatMap { ChatFocus.who($0, items: items, found) })
        var list = asks, own: Int?
        if let f = canvas.focus {
            let split = ChatFocus.asks(asks, on: f, items: items, found)
            list = split.own + split.others
            own = split.own.count
        }
        guard needs.show(list, own: own, waits: waits) else { return }
        header.needsDisplay = true
        needs.isHidden = asks.isEmpty
        needsLayout = true
        needsDisplay = true
    }

    /// A row clicked: the message it's in, flashed; a stopped worker's own tab.
    func go(to a: ChatWorkers.Ask) {
        if let id = a.item {
            // Another worker's shows with everyone's.
            if let f = canvas.focus, !ChatFocus.who(a, items: canvas.items, canvas.threads).contains(f) { focus(on: nil) }
            canvas.show(item: id, saying: a.text)
        } else if let w = a.worker { controller?.openThread(w) }
    }
}

extension ChatCanvas {
    /// Scrolls to a message, with `text` (a question in it) in view, and flashes it.
    func show(item id: String, saying text: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        // Under a folded message of yours, or among earlier ones: shown first.
        if let of = items[..<i].last(where: { if case .user = $0.kind { return true } else { return false } }) { collapsedTurns.remove(of.id) }
        bring(id)
        flashItem(id)
        resize(stickToBottom: false)
        guard let f = place(of: id) else { return }
        let view = enclosingScrollView?.contentSize.height ?? visibleRect.height
        func go(_ y: CGFloat) { scroll(NSPoint(x: 0, y: max(0, min(y, frame.height - view)))) }
        if !visibleRect.contains(f) { go(f.minY - 24) }
        guard f.height > view - 24 else { return }
        // Longer than the view: to the question itself.
        displayIfNeeded()
        if let r = runs.first(where: { f.contains(NSPoint(x: $0.rect.midX, y: $0.rect.midY)) && ChatQuotes.quotes($0.text.string, text) })?.rect, !visibleRect.contains(r) { go(r.midY - view / 2) }
    }

    private static let itemFlashTime: TimeInterval = 1.1

    private func flashItem(_ id: String) {
        flashedItem = (id, Date())
        // It holds a moment, then fades.
        for t in stride(from: 0.6, through: Self.itemFlashTime + 0.05, by: 0.05) {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                guard let self, let r = self.flashedRect else { return }
                self.setNeedsDisplay(r.insetBy(dx: -12, dy: -12))
            }
        }
    }

    /// The message a row of "Needs you" went to, lit a moment.
    func drawItemFlash() {
        guard !measuring, let f = flashedItem, let r = flashedRect else { return }
        let t = Date().timeIntervalSince(f.at)
        guard t < Self.itemFlashTime else { return }
        let a = CGFloat(min(1, (Self.itemFlashTime - t) / 0.5)), box = r.insetBy(dx: -8, dy: -7)
        fill(box, th.accent.withAlphaComponent(0.12 * a), radius: 12)
        stroke(box, th.accent.withAlphaComponent(0.8 * a), radius: 12, width: 1.5)
    }
}
