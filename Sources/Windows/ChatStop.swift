import Foundation
import WinSDK

// Stopping Claude from its chat (Esc, or the box's Stop) for good, as on the Mac (ChatStop.swift there): what it's doing
// stops, and what you'd queued comes back to the box rather than being sent on (Claude Code, after an Esc, goes straight on
// with its queue). What waits in the queue can also be sent now, or taken back to edit (↑). And side questions (/btw):
// Claude Code answers one in a panel on its screen, shown here as a card at the end of the conversation; what's typed goes
// to it while it's up.

/// Claude Code being stopped.
struct ChatStopping {
    var pressed = 0
    var lastPress = Date.distantPast
    /// What was queued, back in the box.
    var held: ChatHeld?
}

/// Messages brought back from Claude Code's queue to the box.
struct ChatHeld {
    /// What was queued, as it is in the box.
    let texts: [String]
    /// All the box then held, a piece at a time: those, and what was being written.
    var parts: [String]
    /// The messages in the conversation by then: one of these that comes after them was sent after all.
    let known: Set<String>
    var box: String { parts.joined(separator: "\n\n") }
}

/// A side question's panel being read whole: what's been read, and the last page asked for (from where, and when).
struct ChatSideReading {
    var panel = ChatSidePanel()
    var asked: Int?
    var at = Date.distantPast
    var still = 0
}

/// A side question's card as laid out, kept until what it says, which of its questions shows, its width or the theme changes.
struct ChatSideLaid {
    let side: ChatSide
    let at: Int
    let width: Float
    let scale: Float
    let ops: [ChatOp]
    let height: Float
}

extension ChatController {
    typealias Pictures = [(path: String, n: Int)]

    // MARK: Stopping

    /// Esc: stops what Claude is doing; a side question's panel closes first.
    func interrupt() {
        guard let pane else { return }
        pane.refreshAgent(now: true)
        refreshScreen()
        if side != nil { return menuKey("\u{1b}") }
        if takeBackUnsent() || stopping != nil { return }
        // Nothing to stop: Esc goes no further, since a second one in Claude Code opens its rewind menu.
        // (Just after a message is sent counts as working: Claude Code has it, and may not show so yet.)
        let justSent = recentlySent(within: 3) != nil, working = status == .working
        guard working || status == .waiting || justSent else { return }
        stopping = ChatStopping()
        // (While it asks something, ↑ would move in its menu: what's queued then goes when the question does, and is stopped too.)
        // (Codex can't give its back: they go in, and it's stopped again.)
        let held = working && !isCodex ? bringBackQueue { [weak self] _ in self?.stopStep(force: justSent) } : nil
        stopping?.held = held
        busy = working ? "Stopping…" : nil
        if held == nil { stopStep(force: justSent) }
        invalidate()
    }

    /// The box's Stop: Claude itself, with a side question's panel up too (it's put away first).
    func stopClaude() {
        guard side != nil else { return interrupt() }
        closeSide { [weak self] in self?.interrupt() }
    }

    /// Esc, again while Claude goes on with something else that was waiting, until it's stayed stopped (AgentStop).
    private func stopStep(force: Bool = false) {
        guard var s = stopping, let pane else { return }
        // (Looked at now: the tab looks once a second, and Esc on what it saw then could be one too many.)
        pane.refreshAgent(now: true)
        guard devStatus != nil || pane.agent?.kind == agent else { return stopping = nil }
        let working = status == .working || status == .waiting
        switch AgentStop.step(working: working || (force && s.pressed == 0), pressed: s.pressed, sincePress: Date().timeIntervalSince(s.lastPress)) {
        case .press:
            keys("\u{1b}")
            s.pressed += 1
            s.lastPress = Date()
            stopping = s
        case .wait: break
        case .stopped: return stopped(s)
        case .gaveUp:
            stopping = nil
            _ = MessageBeep(UINT(bitPattern: -1))
            return
        }
        later(0.1) { [weak self] in self?.stopStep() }
    }

    /// Stopped before it answered, the message it was on comes back as well (Claude Code puts it in its box, and takes it out
    /// of the conversation): over what's in the box by then.
    private func stopped(_ s: ChatStopping) {
        stopping = nil
        busy = nil
        var held = s.held
        let there = agentsBox, back = unanswered(there, held: held != nil)
        if let back {
            let untouched = held?.box == input.text
            markTakenBack(back.text)
            pending.removeAll { ChatLog.sameMessage($0.text, back.text) }
            lastSent = nil
            // (What's in the box keeps its pictures' numbers.)
            let all = ChatPictures.numbered([(input.text, pictures), back])
            fill([all[1].text] + (input.isEmpty ? [] : [all[0].text]), pictures: all[1].pictures + all[0].pictures)
            if untouched { held?.parts.insert(all[1].text, at: 0) }
        }
        if there != nil, back != nil || held != nil { clearClaudesBox() }
        // Taken into the conversation just as it was brought back: it was sent, so it isn't in the box too.
        if let held { later(0.6) { [weak self] in self?.dropSent(held) } }
        invalidate()
    }

    /// The message Claude was on when it was stopped, when Claude Code has put it back in its box (`there`), or it never got
    /// into the conversation.
    private func unanswered(_ there: String?, held: Bool) -> (text: String, pictures: Pictures)? {
        let recent = recentlySent(within: 30)
        guard let there else {
            // (Codex has every message it's been given, and what's queued there goes in as it's stopped.)
            guard let d = recent, !isCodex, !items.suffix(12).contains(where: { if case .user(let t) = $0.kind { return ChatLog.sameMessage(t, d.text) } else { return false } }) else { return nil }
            return (d.text, d.pictures)
        }
        // (Its box shows a long paste as "[Pasted text #1 +20 lines]": the words are the message's.)
        func same(_ t: String) -> Bool { there.contains("[Pasted text #") || ChatLog.sameMessage(there, t) }
        if let d = recent, same(d.text) { return (d.text, d.pictures) }
        if let last = items.last(where: { if case .notice = $0.kind { return false } else { return true } }), case .user(let t) = last.kind, same(t) {
            let numbers = ChatPictures.numbers(in: t), saved = sentPictures[last.id] ?? []
            return (t, saved.isEmpty ? claudePictures(in: t) : zip(saved, numbers).map { (path: $0, n: $1) })
        }
        guard input.isEmpty, !held else { return nil }
        return (there, claudePictures(in: there))
    }

    // MARK: The queue

    /// What waits in Claude Code's queue, put in the box (before what's being written there), and out of its queue: ↑ takes
    /// all of it into its own box, which is then cleared. The words are those written here or the transcript's, whole, not
    /// what its box shows of them. nil with nothing waiting; `done` once its box is clear, or false if it never showed them.
    private func bringBackQueue(then done: @escaping (Bool) -> Void) -> ChatHeld? {
        let waiting = onTheirWay.waiting
        guard pane != nil, !waiting.isEmpty else { return nil }
        keys("\u{1b}[A")
        // No longer waiting here, nor shown from Claude Code's queue until that changes.
        pulled = true
        pending.removeAll { p in waiting.contains { ChatLog.sameMessage($0.text, p.text) } }
        var back = waiting.map { m in (text: m.text, pictures: m.pictures.isEmpty ? claudePictures(in: m.text) : zip(m.pictures, m.numbers).map { (path: $0, n: $1) }) }
        if !input.trimmed.isEmpty { back.append((input.trimmed, pictures)) }
        let all = ChatPictures.numbered(back)
        let held = ChatHeld(texts: all.prefix(waiting.count).map(\.text), parts: all.map(\.text), known: Set(items.map(\.id)))
        fill(held.parts, pictures: all.flatMap(\.pictures))
        lastSent = nil
        emptyClaudesBox(then: done)
        return held
    }

    /// ↑ in an empty box while messages wait in the queue, or Edit under them: they come back to edit, as ↑ in Claude Code's
    /// own box does. Claude goes on.
    func pullQueued() {
        guard stopping == nil, !isCodex else { return }
        var held: ChatHeld?
        held = bringBackQueue { [weak self] taken in
            self?.later(0.6) {
                guard let self, let held else { return }
                self.dropSent(held)
                // It never left the queue, then: it's shown there again, and isn't in the box too.
                if !taken, self.pulled, self.queued.contains(where: { q in held.texts.contains { ChatLog.sameMessage($0, q) } }) {
                    self.pulled = false
                    self.drop(held.texts, from: held)
                    self.invalidate()
                }
            }
        }
    }

    /// Send now, under what's queued: Claude stops what it's doing and takes them, which is what one Esc does.
    func sendQueueNow() {
        guard let pane, stopping == nil, !onTheirWay.waiting.isEmpty else { return }
        pane.refreshAgent(now: true)
        guard status == .working else { return }
        // (Antigravity's Esc puts what's queued back in its box: Alt+M sends it.)
        keys(isAgy ? "\u{1b}m" : "\u{1b}")
    }

    /// Those of what was brought back that Claude had taken all the same, out of the box: they're in the conversation.
    private func dropSent(_ held: ChatHeld) {
        let sent = items.compactMap { item -> String? in if case .user(let t) = item.kind, !held.known.contains(item.id) { return t } else { return nil } }
        guard !sent.isEmpty else { return }
        let all = held.texts.joined(separator: "\n")
        if sent.contains(where: { ChatLog.sameMessage($0, all) }) { return drop(held.texts, from: held) }
        drop(held.texts.filter { t in sent.contains { ChatLog.sameMessage($0, t) } }, from: held)
    }

    /// Out of the box, unless it's been written in since.
    private func drop(_ gone: [String], from held: ChatHeld) {
        guard !gone.isEmpty, input.text == held.box else { return }
        var parts = held.parts
        for g in gone { if let i = parts.firstIndex(of: g) { parts.remove(at: i) } }
        fill(parts, pictures: pictures, keepsPill: true)
    }

    private func fill(_ parts: [String], pictures list: Pictures, keepsPill: Bool = false) {
        let text = boxed(parts.joined(separator: "\n\n"), keepsPill: keepsPill)
        input.set(text)
        pictures = ChatPictures.kept(list, in: text)
        historyIndex = nil
        boxScroll = 0
        updateSuggestions()
        invalidate()
    }

    /// The pictures behind each "[Image #N]" in what was in Claude Code's box: the files it keeps them in.
    private func claudePictures(in text: String) -> Pictures {
        let numbers = ChatPictures.numbers(in: text)
        guard !numbers.isEmpty, !isCodex, !isAgy, let pane, let canvas = pane.host?.canvas, let session = ClaudeImages.session(under: pane.shellProcessID) else { return [] }
        var retry = false
        return Set(numbers).sorted().compactMap { n in ClaudeImages.lookup(n, session: session, canvas: canvas, retry: &retry).map { (path: $0.path, n: n) } }
    }

    // MARK: Claude Code's box

    /// What's in it, from its screen: not the hints it shows in an empty one.
    var agentsBox: String? {
        if isCodex { return pane?.terminal.codexDraftText }
        return ChatLog.promptBox(screenRows, cursorRow: cursorRow).flatMap { $0.hasPrefix("Try \"") || $0.hasPrefix("Press up to edit") ? nil : $0 }
    }

    /// Whatever it holds, out of it (Ctrl+U clears a line before the cursor): it's in this one. Whether it held anything.
    @discardableResult
    private func clearClaudesBox() -> Bool {
        guard status != .waiting, let text = agentsBox else { return false }
        keys(isCodex ? CodexScreen.clearDraft(text) : String(repeating: "\u{15}", count: text.split(separator: "\n", omittingEmptySubsequences: false).count * 2))
        return true
    }

    /// Cleared once what ↑ brought there shows, in a moment.
    private func emptyClaudesBox(after delay: Double = 0.25, tries: Int = 4, then done: @escaping (Bool) -> Void) {
        later(delay) { [weak self] in
            guard let self else { return }
            // Another message is on its way through it meanwhile.
            if self.returnPending || self.lastSent != nil { return done(true) }
            if self.clearClaudesBox() { return self.later(0.15) { done(true) } }
            if tries > 0 { self.emptyClaudesBox(after: 0.2, tries: tries - 1, then: done) } else { done(false) }
        }
    }

    // MARK: Side questions

    /// A side question's panel on Claude Code's screen, if it's up: looked for by its line of keys, near the cursor.
    func sideQuestion(_ rows: [String], cursor: Int) -> ChatSide? {
        let from = min(max(0, cursor - 8), rows.count), near = from..<max(from, min(rows.count, cursor + 9))
        guard near.contains(where: { ChatSide.isFoot(rows[$0]) }), let shown = ChatSide.shown(rows) else {
            sideReading = nil
            return nil
        }
        var r = sideReading ?? ChatSideReading()
        r.panel.add(shown)
        var side = r.panel.side
        // Only part of it fits on Claude Code's screen: scrolled through once, for the rest. (A page that hasn't moved it
        // yet is waited for; one that never does leaves what there is, with arrows to go through it.)
        if let way = r.panel.next, r.still < 4 {
            let moved = r.asked != shown.above
            if moved || Date().timeIntervalSince(r.at) > 0.4 {
                r.still = moved ? 0 : r.still + 1
                (r.asked, r.at) = (shown.above, Date())
                menuKey(way == .up ? "\u{1b}[5~" : "\u{1b}[6~")
            }
            side.loading = true
        } else if r.panel.next == nil {
            (r.asked, r.still) = (nil, 0)
        }
        sideReading = r
        return side.filled(from: sideAnswers)
    }

    /// Which of the side questions shows: the last, until the arrows go to another.
    var sideShown: Int { min(sideAt ?? .max, max(0, (side?.exchanges.count ?? 1) - 1)) }

    /// Another of the side questions, with its answer: -1 the one before, 1 the one after. Whether there was one.
    @discardableResult
    func pageSide(_ by: Int) -> Bool {
        guard let n = side?.exchanges.count, n > 1 else { return false }
        let at = min(max(0, sideShown + by), n - 1)
        guard at != sideShown else { return false }
        sideAt = at == n - 1 ? nil : at
        (fromBottom, scrollTarget) = (0, 0)
        pendingSideTop = true
        invalidate()
        return true
    }

    /// Another side question, for the panel that's up.
    func askAside(_ text: String) {
        // To the card's end, as for a message: the view may be at the top of a long answer before it.
        (fromBottom, scrollTarget, sideAt) = (0, 0, nil)
        paste(text.hasPrefix("/btw ") ? String(text.dropFirst(5)) : text)
        later(0.2) { [weak self] in self?.menuKey("\r") }
    }

    /// The panel closed for good, whatever it's doing (Esc only stops an answer that's still coming); `go` once it has.
    func closeSide(then go: (() -> Void)? = nil) {
        menuKey("\u{18}x")
        guard let go else { return }
        func look(_ tries: Int) {
            later(0.2) { [weak self] in
                guard let self else { return }
                self.refreshScreen()
                if self.side == nil { go() } else if tries > 0 { look(tries - 1) }
            }
        }
        look(10)
    }

    // MARK: Drawing

    /// Under what's queued: "Queued · sends when Claude finishes · Send now · Edit". Its height.
    func queueActions(_ b: ChatBuilder, width w: Float) -> Float {
        let s = b.s, px = ChatLook.small * s
        var right = w
        func link(_ title: String, _ id: String) {
            let lw = b.p.width(title, pixels: px)
            b.add(.link(title, id: id, UIRect(x: right - lw, y: 3 * s, width: lw + 2, height: b.lineHeight(px)), pixels: px))
            b.hit(id, UIRect(x: right - lw - 5 * s, y: 0, width: lw + 10 * s, height: 22 * s))
            right -= lw
        }
        func plain(_ t: String) {
            let lw = b.p.width(t, pixels: px)
            b.text(t, x: right - lw, y: 3 * s, width: lw + 2, pixels: px, color: ChatLook.dim)
            right -= lw
        }
        func dot() {
            right -= 7 * s
            plain("·")
            right -= 7 * s
        }
        if !isCodex {
            link("Edit", "queue.edit")
            dot()
        }
        link("Send now", "queue.now")
        dot()
        plain(w <= 420 * s ? "Queued" : isCodex ? "Queued · Codex sees it after this step" : "Queued · sends when \(agentName) finishes")
        return 20 * s
    }

    /// The side question's card, laid out again only when something in it changed.
    func sideCard(_ side: ChatSide, paint: ChatPaint, width: Float) -> ChatSideLaid {
        if let l = sideLaid, l.side == side, l.at == sideShown, l.width == width, l.scale == paint.s { return l }
        let b = ChatBuilder(paint), x = ChatLook.indent * paint.s
        let h = drawSide(side, b: b, x: x, width: width - x)
        let laid = ChatSideLaid(side: side, at: sideShown, width: width, scale: paint.s, ops: b.ops, height: h)
        sideLaid = laid
        return laid
    }

    /// A side question and its answer, apart from the conversation; with others before it in the same thread, arrows go
    /// between them.
    private func drawSide(_ side: ChatSide, b: ChatBuilder, x: Float, width w: Float) -> Float {
        let n = side.exchanges.count, at = sideShown
        let s = b.s, inner = w - 40 * s, small = ChatLook.small * s, mark = b.mark
        var y = 14 * s
        b.icon(0xE8F2, UIRect(x: x + 20 * s, y: y, width: 18 * s, height: 21 * s), pixels: 13 * s, color: ChatLook.dim)
        let tw = b.text("Side question", x: x + 46 * s, y: y, width: inner - 90 * s, pixels: ChatLook.body * s, flags: 1)
        if w > (n > 1 ? 560 : 440) * s { b.text("not part of the conversation", x: x + 56 * s + tw, y: y + 1.5 * s, width: inner - 110 * s - tw, pixels: small, color: ChatLook.dim) }
        let cw = b.p.width("Close", pixels: small)
        b.add(.link("Close", id: "side.close", UIRect(x: x + w - 20 * s - cw, y: y + 1.5 * s, width: cw + 2, height: b.lineHeight(small)), pixels: small))
        b.hit("side.close", UIRect(x: x + w - 26 * s - cw, y: y - 3 * s, width: cw + 12 * s, height: 24 * s))
        func arrow(_ id: String, _ glyph: UInt16, x: Float, y: Float, can: Bool = true) {
            let r = UIRect(x: x, y: y, width: 22 * s, height: 22 * s)
            if can { b.fill(r, ChatLook.fg, 0, radius: 6 * s, hover: id, hoverAlpha: 0.1) }
            b.icon(glyph, r, pixels: 10 * s, color: can ? ChatLook.fg : ChatLook.dim, alpha: can ? 0.85 : 0.4)
            if can { b.hit(id, r) }
        }
        if n > 1 {
            let of = "\(at + 1) of \(n)", ow = b.p.width(of, pixels: small)
            var bx = x + w - 38 * s - cw - 22 * s
            arrow("side.next", 0xE76C, x: bx, y: y - 0.5 * s, can: at < n - 1)
            bx -= ow + 4 * s
            b.text(of, x: bx, y: y + 1.5 * s, width: ow + 2, pixels: small, color: ChatLook.dim)
            arrow("side.prev", 0xE76B, x: bx - 26 * s, y: y - 0.5 * s, can: at > 0)
        }
        y += 30 * s
        if side.exchanges.indices.contains(at), case let e = side.exchanges[at] {
            if let q = e.question {
                y = b.flow(MarkdownDoc.inline(q), x0: x + 20 * s, width: inner, y: y, pixels: ChatLook.body * s, bold: true, color: ChatLook.fg) + 6 * s
            }
            if !e.answer.isEmpty { y += b.markdown(e.answer, x: x + 20 * s, y: y, width: inner) + 4 * s }
            if e.asking {
                b.text("Answering…", x: x + 20 * s, y: y, width: inner, pixels: small, color: ChatLook.claude)
                y += 20 * s
            }
            y += 8 * s
        }
        // Only part of it's on Claude Code's screen: the rest is being read there, or couldn't be.
        if side.loading {
            b.text("Reading the rest…", x: x + 20 * s, y: y, width: inner, pixels: small, color: ChatLook.dim)
            y += 24 * s
        } else if side.above + side.below > 0 {
            arrow("side.up", 0xE70E, x: x + 14 * s, y: y, can: side.above > 0)
            arrow("side.down", 0xE70D, x: x + 38 * s, y: y, can: side.below > 0)
            y += 28 * s
        }
        let h = y + 6 * s
        b.insert(b.plainCard(UIRect(x: x, y: 0, width: w, height: h)), at: mark)
        return h
    }
}

extension TerminalPane {
    /// A side question's panel is up on Claude Code's screen: what's pasted would go in it.
    var sidePanelUp: Bool { ChatSide.isUp((0..<terminal.rows).map { terminal.screen[$0].text() }) }
}
