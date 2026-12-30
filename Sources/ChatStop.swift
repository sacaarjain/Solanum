import AppKit

// Stopping Claude from its chat (Esc, or the box's Stop), for good: what it's doing stops, and what you'd queued comes back
// to the box rather than being sent on (Claude Code, after an Esc, goes straight on with its queue). What waits in the
// queue can also be sent now, or taken back to edit (↑). And side questions (/btw): Claude Code answers one in a panel on
// its screen, shown here as a card at the end of the conversation; what's typed goes to it while it's up.

/// Claude Code being stopped.
struct ChatStopping {
    var pressed = 0
    var lastPress = Date.distantPast
    let since = Date()
    /// What was queued, back in the box, and what the box then held: gone from it if Claude Code had taken it after all.
    var held: [String] = []
    var box = ""
}

extension ChatController {
    /// Esc: stops what Claude is doing; a side question's panel closes first.
    func interrupt() {
        guard let pane else { return }
        if view.canvas.side != nil { return menuKey("\u{1b}") }
        if takeBackUnsent() || stopping != nil { return }
        pane.updateAgent()
        let status = pane.agent?.status
        // Nothing to stop: Esc goes no further, since a second one in Claude Code opens its rewind menu.
        // (Just after a message is sent counts as working: Claude Code has it, and may not show so yet.)
        let justSent = lastSent.map { Date().timeIntervalSince($0.at) < 3 } ?? false
        guard status == .working || status == .waiting || justSent else { return }
        // Codex accepts the next turn immediately. A delayed second Esc
        // would interrupt that turn, and reclaiming its box could erase it.
        if isCodex {
            guard pane.pty?.foregroundAgent == .codex else { return }
            lastSent = nil
            view.stopped()
            pane.send("\u{1b}")
            refreshSoon()
            return
        }
        var s = ChatStopping()
        // (While it asks something, ↑ would move in its menu: what's queued then goes when the question does, and is stopped too.)
        if status == .working, let back = bringBackQueue() { (s.held, s.box) = back }
        stopping = s
        view.stopped()
        // Once what was queued has left Claude Code's box (see bringBackQueue).
        DispatchQueue.main.asyncAfter(deadline: .now() + (s.held.isEmpty ? 0 : 0.4)) { [weak self] in self?.stopStep(force: justSent) }
    }

    /// The box's Stop: Claude itself, with a side question's panel up too (it's put away first).
    func stopClaude() {
        guard view.canvas.side != nil else { return interrupt() }
        closeSide()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, let pane = self.pane else { return }
            self.view.refreshQuestion(pane)
            if self.view.canvas.side == nil { self.interrupt() }
        }
    }

    /// Esc, again while Claude goes on with something else that was waiting, until it's stayed stopped (AgentStop).
    private func stopStep(force: Bool = false) {
        guard var s = stopping, let pane else { return }
        guard !pane.exited, pane.pty?.hasForegroundJob == true else { return stopping = nil }
        pane.updateAgent()
        let working = pane.agent?.status == .working || pane.agent?.status == .waiting
        switch AgentStop.step(working: working || (force && s.pressed == 0), pressed: s.pressed, sincePress: Date().timeIntervalSince(s.lastPress)) {
        case .press:
            pane.send("\u{1b}")
            s.pressed += 1
            s.lastPress = Date()
            stopping = s
        case .wait: break
        case .stopped: return stopped(s)
        case .gaveUp:
            stopping = nil
            return NSSound.beep()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.stopStep() }
    }

    private func stopped(_ s: ChatStopping) {
        stopping = nil
        view.stopped()
        if s.held.isEmpty { return takeBackPromptBox() }
        var s = s
        // Stopped before it answered, the message it was on comes back as well (Claude Code puts it in its box, and takes it
        // out of the conversation): over what was queued after it.
        if let on = unanswered(), view.input.string == s.box {
            view.canvas.takenBack(on)
            let own = images.compactMap { p in imageNumbers[p].map { (path: p, n: $0) } }
            fill(on + "\n\n" + s.box, pictures: claudePictures(in: on) + own)
            s.box = view.input.string
        }
        clearClaudesBox()
        // Taken into the conversation just as it was brought back: it was sent, so it isn't in the box too.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.view.input.string == s.box else { return }
            let sent = self.view.canvas.items.suffix(12).compactMap { item -> String? in if case .user(let t) = item.kind { return t } else { return nil } }
            let left = s.held.filter { h in !sent.contains { ChatLog.sameMessage($0, h) } }
            guard left.count < s.held.count else { return }
            let gone = s.held.filter { !left.contains($0) }
            let kept = gone.reduce(s.box) { b, g in b.replacingOccurrences(of: g, with: "") }.components(separatedBy: "\n\n").filter { !$0.isEmpty }.joined(separator: "\n\n")
            self.fill(kept, pictures: self.claudePictures(in: kept), keepsPill: true)
        }
    }

    // MARK: The queue

    /// What waits in Claude Code's queue, put in the box (before what's being written there), and out of its queue: ↑ takes
    /// all of it into its own box, which is then cleared. The words are the transcript's, whole, not what its box shows of
    /// them ("[Pasted text #1 +20 lines]"). What came back, and what the box holds now; nil with nothing waiting.
    private func bringBackQueue() -> (held: [String], box: String)? {
        guard let pane else { return nil }
        let canvas = view.canvas, waiting = canvas.queuedNow.map(\.text)
        guard !waiting.isEmpty else { return nil }
        // Claude Code's own copy where it has one: its pictures are numbered as its files are.
        let held = waiting.map { w in canvas.queued.first { ChatLog.sameMessage($0, w) } ?? w }
        pane.send("\u{1b}[A")
        canvas.held(waiting)
        let draft = view.input.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let own = images.compactMap { p in imageNumbers[p].map { (path: p, n: $0) } }
        var pictures = claudePictures(in: held.joined(separator: "\n"))
        if pictures.isEmpty, let d = lastSent, waiting.contains(where: { ChatLog.sameMessage($0, d.text) }) { pictures = d.pictures }
        fill((held + (draft.isEmpty ? [] : [draft])).joined(separator: "\n\n"), pictures: pictures + own.filter { o in !pictures.contains { $0.path == o.path } })
        lastSent = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.clearClaudesBox() }
        return (held, view.input.string)
    }

    /// The message Claude was on when it was stopped, when Claude Code has put it back in its box.
    private func unanswered() -> String? {
        guard pane != nil, case .user(let t)? = view.canvas.items.last(where: { if case .notice = $0.kind { return false } else { return true } })?.kind else { return nil }
        guard let box = agentBox else { return nil }
        return box.contains("[Pasted text #") || ChatLog.sameMessage(box, t) ? t : nil
    }

    private func fill(_ text: String, pictures: [(path: String, n: Int)], keepsPill: Bool = false) {
        restoreImages(pictures)
        let text = view.boxed(text, keepsPill: keepsPill)
        view.input.string = text
        view.textDidChange(Notification(name: NSText.didChangeNotification))
        focusInput()
        view.input.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        view.input.scrollRangeToVisible(view.input.selectedRange())
    }

    /// Whatever Claude Code's box holds, out of it (⌃U clears a line before the cursor): it's in this one.
    private func clearClaudesBox() {
        guard let pane, pane.agent?.status != .waiting else { return }
        guard let text = agentBox else { return }
        pane.send(isCodex ? CodexScreen.clearDraft(text) : String(repeating: "\u{15}", count: text.split(separator: "\n", omittingEmptySubsequences: false).count * 2))
    }

    /// ↑ in an empty box while messages wait in the queue, or Edit under them: they come back to edit, as ↑ in Claude Code's
    /// own box does. Claude goes on.
    func pullQueued() { if !isCodex { _ = bringBackQueue() } }

    /// Send now, under what's queued: Claude stops what it's doing and takes them, which is what one Esc does.
    func sendQueueNow() {
        guard let pane, stopping == nil, !view.canvas.queuedNow.isEmpty else { return }
        pane.updateAgent()
        guard pane.agent?.status == .working else { return }
        // (Antigravity's Esc puts what's queued back in its box: Alt+M sends it.)
        pane.send(isAgy ? "\u{1b}m" : "\u{1b}")
    }

    /// Stopped before Claude had answered, a message goes back to its box: to this one, then, to edit and send again, over
    /// what's being written here. (Left there, it'd be joined to the next one sent.)
    private func takeBackPromptBox() {
        guard pane != nil else { return }
        let draft = view.input.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let own = images.compactMap { p in imageNumbers[p].map { (path: p, n: $0) } }
        func back(_ text: String, _ pictures: [(path: String, n: Int)]) {
            view.canvas.pending.removeAll { ChatLog.sameMessage($0.text, text) }
            view.canvas.resending = nil
            lastSent = nil
            guard !draft.isEmpty || !own.isEmpty else { return fill(text, pictures: pictures) }
            // (What's in the box keeps its pictures' numbers.)
            let all = ChatPictures.numbered([(draft, own), (text, pictures)])
            fill(all[1].text + (draft.isEmpty ? "" : "\n\n" + all[0].text), pictures: all[1].pictures + all[0].pictures)
        }
        let box = agentBox
        let recent = lastSent.flatMap { Date().timeIntervalSince($0.at) < 30 ? $0 : nil }
        guard let text = box, !text.hasPrefix("Try \""), !text.hasPrefix("Press up to edit") else {
            // Nothing back there. One that never got into the conversation is given back from here; one that did was sent.
            // (Codex has every message it's been given, and what's queued there goes in as it's stopped.)
            if let d = recent, !isCodex, !view.canvas.items.suffix(12).contains(where: { if case .user(let t) = $0.kind { return ChatLog.sameMessage(t, d.text) } else { return false } }) { back(d.text, d.pictures) }
            return
        }
        if isCodex, CodexScreen.hasAttachment(text) { return }
        if let d = recent, text.contains("[Pasted text #") || ChatLog.sameMessage(text, d.text) {
            view.canvas.takenBack(d.text)
            back(d.text, d.pictures)
        } else {
            let whole = unanswered()
            // Something else that was in its box stays there while there's a draft here.
            guard whole != nil || draft.isEmpty && own.isEmpty else { return }
            view.canvas.takenBack(whole ?? text)
            view.canvas.pending = []
            // Its pictures come back with it, to go again when it's sent again.
            back(whole ?? text, claudePictures(in: whole ?? text))
        }
        clearClaudesBox()
    }

    // MARK: Side questions

    /// Another side question, for the panel that's up.
    func askAside(_ text: String) -> Bool {
        guard let pane else { return false }
        var t = text
        if t.hasPrefix("/btw ") { t = String(t.dropFirst(5)) }
        if pane.terminal.bracketedPaste { pane.sendPaste(t) } else { pane.send(t) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak pane] in pane?.send("\r") }
        refreshSoon()
        return true
    }

    /// The panel closed for good, whatever it's doing (Esc only stops an answer that's still coming).
    func closeSide() { menuKey("\u{18}x") }
}

extension TerminalView {
    /// A side question's panel is up on Claude Code's screen: what's pasted would go in it.
    var sidePanelUp: Bool { ChatSide.isUp((0..<terminal.rows).map { terminal.screen[$0].text() }) }
}

extension ChatView {
    /// A side question's panel on Claude Code's screen, if it's up: looked for by its line of keys, near the cursor.
    func sideQuestion(_ pane: TerminalView) -> ChatSide? {
        let t = pane.terminal
        let near = max(0, t.cursorY - 8)..<min(t.rows, t.cursorY + 9)
        guard near.contains(where: { ChatSide.isFoot(t.screen[$0].text()) }), let shown = ChatSide.shown((0..<t.rows).map { t.screen[$0].text() }) else {
            sideReading = nil
            return nil
        }
        var r = sideReading ?? SideReading()
        r.panel.add(shown)
        var side = r.panel.side
        // Only part of it fits on Claude Code's screen: scrolled through once, for the rest. (A page that hasn't moved it
        // yet is waited for; one that never does leaves what there is, with buttons to go through it.)
        if let way = r.panel.next, r.still < 4 {
            let moved = r.asked != shown.above
            if moved || Date().timeIntervalSince(r.at) > 0.4 {
                r.still = moved ? 0 : r.still + 1
                (r.asked, r.at) = (shown.above, Date())
                controller?.menuKey(way == .up ? "\u{1b}[5~" : "\u{1b}[6~")
            }
            side.loading = true
        } else if r.panel.next == nil {
            (r.asked, r.still) = (nil, 0)
        }
        sideReading = r
        return side.filled(from: controller?.sideAnswers ?? [])
    }

    /// A side question's panel being read whole: what's been read, and the last page asked for (from where, and when).
    struct SideReading {
        var panel = ChatSidePanel()
        var asked: Int?
        var at = Date.distantPast
        var still = 0
    }

    /// Another of the side questions, with its answer: -1 the one before, 1 the one after. Whether there was one.
    @discardableResult
    func pageSide(_ by: Int) -> Bool {
        guard let n = canvas.side?.exchanges.count, n > 1 else { return false }
        let at = min(max(0, canvas.sideShown + by), n - 1)
        guard at != canvas.sideShown else { return false }
        canvas.sideAt = at == n - 1 ? nil : at
        canvas.resize(stickToBottom: true)
        canvas.display()
        canvas.showSideTop()
        return true
    }
}

extension ChatCanvas {
    private static let small = NSFont.systemFont(ofSize: 12.5), bold = NSFont.systemFont(ofSize: 14, weight: .semibold)

    /// Brought back to the box: no longer waiting here, nor shown from Claude Code's queue until that changes.
    func held(_ texts: [String]) {
        pending.removeAll { p in texts.contains { ChatLog.sameMessage($0, p.text) } }
        queuedPending.subtract(texts)
        pulled = true
        resize(stickToBottom: isNearBottom)
    }

    /// Under what's queued: "Queued · sends when Claude finishes · Send now · Edit". The y under it.
    func queueActions(x: CGFloat, y: CGFloat, width w: CGFloat) -> CGFloat {
        var right = x + w
        func link(_ title: String, _ id: String, _ action: @escaping () -> Void) {
            let lw = PageCanvas.textWidth(title, Self.small) + 1
            text(title, Self.small, hover == id ? th.foreground : th.accent, x: right - lw, y: y + 3, width: lw)
            hit(NSRect(x: right - lw - 5, y: y, width: lw + 10, height: 22), id, action)
            right -= lw
        }
        func plain(_ s: String) {
            let lw = PageCanvas.textWidth(s, Self.small) + 1
            text(s, Self.small, th.dimText, x: right - lw, y: y + 3, width: lw)
            right -= lw
        }
        let codex = chat?.controller?.isCodex == true
        if !codex {
            link("Edit", "queue.edit") { [weak self] in self?.chat?.controller?.pullQueued() }
            plain("  ·  ")
        }
        link("Send now", "queue.now") { [weak self] in self?.chat?.controller?.sendQueueNow() }
        plain(w <= 420 ? "Queued  ·  " : codex ? "Queued · Codex sees it after this step  ·  " : "Queued · sends when \(chat?.controller?.agentName ?? "Claude") finishes  ·  ")
        return y + 20
    }

    /// Which of the side questions shows: the last, until the arrows go to another.
    var sideShown: Int { min(sideAt ?? .max, max(0, (side?.exchanges.count ?? 1) - 1)) }

    /// The card from its top, when it's taller than the view: the question, then its answer.
    func showSideTop() {
        // (The chat's header is over the top of it.)
        let over = chat?.controller?.headerInset ?? 0
        guard let top = sideTop, let view = enclosingScrollView?.contentSize.height, frame.height - top > view - over else { return }
        scroll(NSPoint(x: 0, y: max(0, top - over - 12)))
    }

    /// A side question and its answer, apart from the conversation; with others before it in the same thread, arrows go
    /// between them.
    func drawSide(_ s: ChatSide, x: CGFloat, y y0: CGFloat, width w: CGFloat) -> CGFloat {
        let inner = w - 40, n = s.exchanges.count, at = sideShown
        if !measuring { sideTop = y0 }
        return twice(y0, { draw, top in
            var y = top + 14
            if draw {
                symbol("bubble.left.and.bubble.right", NSRect(x: x + 20, y: y, width: 18, height: 18), th.dimText, size: 12, weight: .medium)
                let tw = text("Side question", Self.bold, th.foreground, x: x + 46, y: y, width: inner - 90)
                if w > (n > 1 ? 560 : 440) { text("not part of the conversation", Self.small, th.dimText, x: x + 56 + tw, y: y + 1.5, width: inner - 110 - tw) }
                let cw = PageCanvas.textWidth("Close", Self.small) + 1
                text("Close", Self.small, hover == "side.close" ? th.foreground : th.accent, x: x + w - 20 - cw, y: y + 1.5, width: cw)
                hit(NSRect(x: x + w - 26 - cw, y: y - 3, width: cw + 12, height: 24), "side.close") { [weak self] in self?.chat?.controller?.closeSide() }
                if n > 1 {
                    let of = "\(at + 1) of \(n)", ow = PageCanvas.textWidth(of, Self.small) + 1
                    var bx = x + w - 20 - cw - 18
                    func arrow(_ id: String, _ sym: String, _ can: Bool, _ by: Int) {
                        bx -= 22
                        let r = NSRect(x: bx, y: y - 1, width: 22, height: 22)
                        if can, hover == id { fill(r, th.foreground.withAlphaComponent(0.1), radius: 6) }
                        symbol(sym, r, can ? th.foreground.withAlphaComponent(0.85) : th.dimText.withAlphaComponent(0.4), size: 10.5, weight: .semibold)
                        if can { hit(r, id) { [weak self] in self?.chat?.pageSide(by) } }
                    }
                    arrow("side.next", "chevron.right", at < n - 1, 1)
                    bx -= ow + 4
                    text(of, Self.small, th.dimText, x: bx, y: y + 1.5, width: ow)
                    bx -= 4
                    arrow("side.prev", "chevron.left", at > 0, -1)
                }
            }
            y += 30
            if s.exchanges.indices.contains(at), case let e = s.exchanges[at] {
                if let q = e.question {
                    let a = MarkdownLite.inline(q, font: Self.bold, color: th.foreground)
                    y += (draw ? drawAttributed(a, x: x + 20, y: y, width: inner) : attributedHeight(a, width: inner)) + 6
                }
                if !e.answer.isEmpty { y += MarkdownLite.draw(e.answer, in: self, x: x + 20, y: y, width: inner, measuring: !draw) + 4 }
                if e.asking {
                    if draw { text("Answering…", Self.small, Self.claude, x: x + 20, y: y, width: inner) }
                    y += 20
                }
                y += 8
            }
            // Only part of it's on Claude Code's screen: the rest is being read there, or couldn't be.
            if s.loading {
                if draw { text("Reading the rest…", Self.small, th.dimText, x: x + 20, y: y, width: inner) }
                y += 24
            } else if s.above + s.below > 0 {
                if draw {
                    var bx = x + 20
                    if s.above > 0 { bx += button("Earlier", id: "side.up", x: bx, y: y, height: 26, style: .secondary) { [weak self] in self?.chat?.controller?.menuKey("\u{1b}[5~") } + 8 }
                    if s.below > 0 { bx += button("\(s.below) more line\(s.below == 1 ? "" : "s")", id: "side.down", x: bx, y: y, height: 26, style: .secondary) { [weak self] in self?.chat?.controller?.menuKey("\u{1b}[6~") } + 8 }
                }
                y += 34
            }
            return y + 6 - top
        }, card: plainCard, x: x, width: w)
    }
}
