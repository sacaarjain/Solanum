import CCanvas
import Foundation
import WinSDK

// The chat's header, over a tab while Claude Code runs there (in either view, so switching doesn't resize the terminal):
// who this is (Claude Code in its folder, the Lead, or a worker on its branch) and the Chat | Terminal switch, its
// thumb sliding to the side picked. And the chat as a whole: drawn in the tab's terminal area, and the mouse in it.

/// What the mouse did, as the tab passes it on.
enum ChatMouse { case move, down, doubleDown, up, rightDown, leave }
/// How the pointer looks over the chat.
enum ChatPointer { case hand, text, arrow }

extension ChatController {
    /// The header's height while Claude Code runs here, at a scale; else none.
    func headerHeight(_ scale: Float) -> Float { running ? (40 * scale).rounded() : 0 }

    /// The header in `r`, the strip over the tab's terminal area.
    func drawHeader(on canvas: Canvas, in r: UIRect, scale s: Float) {
        headerRect = r
        headerHits = []
        guard running, r.height > 0 else { return }
        let paint = ChatPaint(canvas: canvas, s: s)
        // Shaded across its card, whose edges are a little past `r` (EditorSplit.inset); what's outside the card is painted
        // over after (drawCards). The background itself is the window's, already drawn.
        let edge = (3 * s).rounded()
        paint.fill(UIRect(x: r.x - edge, y: r.y, width: r.width + edge * 2, height: r.height), 0x000000, TerminalPalette.isDark ? 0.16 : 0.05)
        let info = headerInfo, mid = r.y + r.height / 2
        var x = r.x + 18 * s
        if info.lead {
            paint.icon(0xE734, UIRect(x: x, y: mid - 9 * s, width: 14 * s, height: 18 * s), pixels: 12.5 * s, color: ChatLook.fg)
        } else if isCodex || isAgy {
            AgentMarks.draw(agent, on: canvas, in: UIRect(x: x, y: mid - 7.5 * s, width: 15 * s, height: 15 * s), scale: s)
        } else {
            paint.label("✻", UIRect(x: x, y: mid - 10 * s, width: 18 * s, height: 20 * s), pixels: 14 * s, flags: 1, color: ChatLook.claude)
        }
        x += 24 * s
        let switchW = 140 * s, switchH = 26 * s
        let room = r.width - switchW - 40 * s - (x - r.x)
        let name = min(paint.width(info.name, pixels: 14 * s, flags: 1), room * 0.5)
        // A Lead's workers, against the switch; the branch in what they leave (and in a very narrow pane, they take the title's).
        let filtered = drawFilter(paint, from: x, title: name + 10 * s, to: r.maxX - switchW - 14 * s, branch: info.branch.map { Float($0.count) * paint.cellWidth } ?? 0, in: r)
        if filtered?.title != false {
            paint.label(info.name, UIRect(x: x, y: r.y, width: name + 2, height: r.height), pixels: 14 * s, flags: 1, color: ChatLook.fg)
            x += name + 10 * s
        }
        if let b = info.branch {
            if info.worker {
                let bw = min(Float(b.count) * paint.cellWidth, max(0, room * 0.5 - 70 * s))
                let br = UIRect(x: x, y: mid - 10 * s, width: bw + 30 * s, height: 20 * s)
                let c = ChatLook.yellow, ink = TerminalPalette.isDark ? c : TerminalPalette.mix(c, 0x000000, 0.65)
                paint.fill(br, c, TerminalPalette.isDark ? 0.15 : 0.12, radius: 5 * s)
                paint.icon(0xE8CB, UIRect(x: br.x + 7 * s, y: br.y, width: 12 * s, height: br.height), pixels: 10 * s, color: ink)
                paint.mono(String(b.prefix(max(Int(bw / max(paint.cellWidth, 1)), 1))), x: br.x + 23 * s, y: mid - paint.cellHeight / 2, color: ink)
                x = br.maxX + 8 * s
                paint.label("· a worker", UIRect(x: x, y: r.y, width: max(0, r.maxX - switchW - 30 * s - x), height: r.height), pixels: 12.5 * s, color: ChatLook.dim)
            } else {
                let cells = max(Int(((filtered?.branchEnd ?? r.maxX - switchW - 30 * s) - x) / max(paint.cellWidth, 1) + 0.2), 0)
                // (Cut to almost nothing, it's only a "…".)
                if cells >= b.count || cells > 3 { paint.mono(cells < b.count ? String(b.prefix(cells - 1)) + "\u{2026}" : b, x: x, y: mid - paint.cellHeight / 2, color: ChatLook.dim) }
            }
        }
        // Its bottom edge.
        paint.fill(UIRect(x: r.x - edge, y: r.maxY - max(1, s.rounded()), width: r.width + edge * 2, height: max(1, s.rounded())), ChatLook.fg, 0.1)
        // The switch: Chat | Terminal.
        let sw = UIRect(x: r.maxX - switchW - 14 * s, y: (mid - switchH / 2).rounded(), width: switchW, height: switchH)
        let radius = 8 * s, half = sw.width / 2
        paint.fill(sw, TerminalPalette.background, 0.85, radius: radius)
        paint.fill(sw, ChatLook.fg, 0.08, radius: radius)
        let pill = UIRect(x: sw.x + thumb * half + 2 * s, y: sw.y + 2 * s, width: half - 4 * s, height: sw.height - 4 * s)
        paint.fill(pill, ChatLook.fg, TerminalPalette.isDark ? 0.17 : 0.12, radius: radius - 2 * s)
        for (i, title) in ["Chat", "Terminal"].enumerated() {
            let cell = UIRect(x: sw.x + Float(i) * half, y: sw.y, width: half, height: sw.height)
            let w = paint.width(title, pixels: 12 * s, flags: 1)
            let on = (i == 0) == shown
            paint.label(title, UIRect(x: cell.x + (half - w) / 2, y: cell.y, width: w + 2, height: cell.height), pixels: 12 * s, flags: 1,
                        color: on ? ChatLook.fg : ChatLook.dim)
            headerHits.append((i == 0 ? "switch.chat" : "switch.terminal", cell))
        }
    }

    /// The chat in `a` (the tab's terminal area): the conversation, and the box under it.
    func draw(on canvas: Canvas, in a: UIRect, scale s: Float, focused: Bool) {
        scale = s
        area = a
        hits = []
        var paint = ChatPaint(canvas: canvas, s: s)
        paintForInput = paint
        paint.picture = { [unowned self] path, r, lit in
            self.drawPicture(path, in: r, radius: 6 * s, lit: lit, paint: ChatPaint(canvas: canvas, s: s))
        }
        // No background of its own: the window's is there, and drawn again in `a`, a little inside the card, it showed as a
        // square within it where the window is see-through.
        let box = boxFrame(paint, in: a), bar = needsFrame(paint, over: box, in: a)
        drawConversation(paint, in: UIRect(x: a.x, y: a.y, width: a.width, height: max(0, (bar ?? box).y - 8 * s - a.y)))
        if let bar { drawNeeds(paint, in: bar) } else { needs.rect = nil }
        drawBox(paint, at: box, focused: focused)
        drawPreview(paint, in: a)
        drawShellsTip(paint, within: a)
        drawTip(paint, within: a)
    }

    // MARK: The mouse

    /// How the pointer looks at a point of the window: a hand over what can be clicked, the I-beam over the conversation's
    /// words and the box's, else the arrow; nil when it isn't over the chat or its header.
    func pointer(x: Float, y: Float) -> ChatPointer? {
        if running, let h = headerRect, h.contains(x, y) { return headerHits.contains { $0.rect.contains(x, y) } ? .hand : .arrow }
        guard shown, area.contains(x, y) else { return nil }
        if selectingInBox || selectingConversation { return .text }
        // (The shells chip only shows a tip.)
        if hits.contains(where: { $0.rect.contains(x, y) && $0.id != "shells" }) { return .hand }
        if listRect?.contains(x, y) == true { return .arrow }
        if boxRect.contains(x, y) {
            // Its text, between any pictures above and the buttons under it.
            return y >= boxRect.y + pictureStripHeight(scale) && y < boxRect.maxY - 40 * scale ? .text : .arrow
        }
        return isOverConversationText(x: x, y: y) ? .text : .arrow
    }

    /// The mouse over the tab: the header's switch, and the chat while it shows. True when it was the chat's.
    func mouse(_ e: ChatMouse, x: Float, y: Float, shift: Bool = false) -> Bool {
        if running, let h = headerRect, h.contains(x, y) || (e == .leave && hover?.hasPrefix("switch.") == true) {
            let id = headerHits.last { $0.rect.contains(x, y) }?.id
            if e == .move || e == .leave {
                if id != hover {
                    hover = id
                    tipMoved(to: id, headerHits.last { $0.id == id }?.rect)
                    invalidate()
                }
                if hoveredReply != nil || hoveredCopy != nil { hoveredReply = nil; hoveredCopy = nil; invalidate() }
            } else if e == .down || e == .doubleDown, let id {
                tip = nil
                if !performFilter(id) { perform(id) }
            }
            return true
        }
        guard shown else { return false }
        switch e {
        case .leave:
            tip = nil
            if hover != nil || hoveredReply != nil || hoveredCopy != nil { hover = nil; hoveredReply = nil; hoveredCopy = nil; invalidate() }
        case .move:
            if selectingConversation {
                dragConversation(x: x, y: y)
                invalidate()
                return true
            }
            if selectingInBox, let i = boxIndex(atX: x, y: y) {
                input.move(to: i, extend: true)
                invalidate()
                return true
            }
            let on = hits.last { $0.rect.contains(x, y) }
            if on?.id != hover { hover = on?.id; invalidate() }
            if on?.id != tip?.id || on?.rect != tip?.rect { tipMoved(to: on?.id, on?.rect) }
            replyHover(x: x, y: y)
            copyHover(x: x, y: y)
        case .down, .doubleDown:
            tip = nil
            let pressed = hits.last(where: { $0.rect.contains(x, y) })?.id
            // A press anywhere else puts the larger picture away.
            if preview != nil, pressed != "preview.open", pressed?.hasPrefix("pic.") != true { closePreview() }
            if let id = pressed, id.hasPrefix(Self.nameID) {
                // A worker's name: text like the rest, to select from; only clicked, the chat goes to it (on letting go).
                pressConversation(x: x, y: y, clicks: e == .doubleDown ? 2 : 1)
                pressedName = e == .down ? id : nil
                invalidate()
            } else if let id = pressed {
                perform(id)
            } else if boxRect.contains(x, y), let i = boxIndex(atX: x, y: y) {
                input.press(at: i, extend: shift, clicks: e == .doubleDown ? 2 : 1)
                selectingInBox = e == .down
                updateSuggestions()
                invalidate()
            } else if conversationRect.contains(x, y) {
                pressConversation(x: x, y: y, clicks: e == .doubleDown ? 2 : 1)
                invalidate()
            }
        case .up:
            selectingInBox = false
            let name = pressedName
            pressedName = nil
            if let name, !hasConversationSelection {
                selectingConversation = false
                clearConversationSelection()
                perform(name)
            } else if selectingConversation {
                releaseConversation(x: x, y: y)
                invalidate()
            }
        case .rightDown:
            guard let pane else { return true }
            var menu: [MenuItem] = []
            if let t = selectedConversationText ?? input.selectedText { menu.append(MenuItem(title: "Copy", run: { [weak pane] in pane?.setClipboard(t) })) }
            if hasConversationSelection {
                menu.append(MenuItem(title: "Reply", run: { [weak self] in self?.replyToSelection() }))
            } else if let spot = replySpot(x: x, y: y) {
                menu.append(MenuItem(title: "Reply", run: { [weak self] in self?.reply(spot.text, worker: spot.worker) }))
            }
            let all = ChatText.transcript(items)
            menu.append(MenuItem(title: "Copy Conversation", run: { [weak pane] in pane?.setClipboard(all) }))
            menu.append(.separator)
            menu.append(MenuItem(title: "Show Terminal", run: { [weak self] in self?.showTerminal() }))
            pane.showChatMenu(menu, UIRect(x: x, y: y, width: 1, height: 1), false)
        }
        return area.contains(x, y) || boxRect.contains(x, y)
    }

    /// The wheel over the chat: up for positive notches. Over the "/" list, the list moves instead.
    func wheel(notches: Float, x: Float, y: Float) {
        if let l = listRect, l.contains(x, y), suggestions.count > 8 {
            suggestionTop = max(0, min(suggestions.count - 8, suggestionTop - Int(notches.rounded())))
            invalidate()
            return
        }
        if wheelFilter(notches: notches, x: x, y: y) || wheelPictures(notches: notches, x: x, y: y) || wheelNeeds(notches: notches, x: x, y: y) { return }
        // Shift and the wheel over a message's row of pictures that doesn't all fit: the row moves sideways.
        if GetKeyState(Win.VK_SHIFT) < 0, let st = strips.last(where: { $0.rect.contains(x, y) }) {
            scrollStrip(st.key, by: -notches * 60 * scale)
            return
        }
        scroll(by: notches * 3 * (ChatLook.body * scale * ChatLook.lineHeight))
    }
}
