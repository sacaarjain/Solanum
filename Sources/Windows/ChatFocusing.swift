import CCanvas
import Foundation

// A Lead's chat filtered to one worker, as on the Mac (ChatFocusView.swift there; ChatFocus.swift, in Core, says which messages
// and parts show): gone to from its pill in the header (ChatFilterBar.swift) or a click on its name anywhere in the chat, with
// a thin line in place of what's left out, and its pill in the box, which puts its name in front of what's sent. It's the
// tab's own, and isn't kept over a restart. Esc doesn't leave it: that stops Claude.

/// What's shown of a filtered chat is worked out from this: again only when some of it changed.
struct ChatFocusFrom: Equatable {
    var items: Int
    var workers: Int
    var focus: String
    var opened: Set<String>
    var sent: Set<String>
    var editing: String?
    var takenBack: Set<String>
    var withdrawn: Set<String>
}

/// Where a message, or one block of it (`part`), was: how far down the view its top is.
struct ChatPlace: Equatable {
    var id: String
    var part: Int?
    var top: Float
}

/// Where the conversation was before it went to one worker: coming back with nothing scrolled, it's there again.
struct ChatPlaceKept {
    /// What was first in view; at the bottom, that.
    var first: ChatPlace?
    var atBottom: Bool
    /// How far down the conversation the view's top was once only the one worker showed (nil: not drawn yet).
    var scrolled: Float?
    /// How many of the messages were laid out, of how many.
    var shown: Int
    var of: Int
}

/// Where the next frame puts the conversation, once it's laid out for who shows now.
struct ChatPlacePending {
    /// What was in view, the first of them that's still there put back where it was.
    var kept: [ChatPlace]
    /// With none of them there, the message nearest to where it was.
    var near: String?
    var toBottom: Bool
    /// It's just gone from everyone to one worker: where that puts it is kept (`cameFrom`).
    var entering: Bool
}

extension ChatController {
    static let nameID = "focus.", othersID = "others."
    /// Kept layouts of a filtered chat are apart from everyone's, which are as they were when it's left.
    static let focusedKey = "\u{1}"
    func layoutID(_ id: String) -> String { focus == nil ? id : Self.focusedKey + id }

    // MARK: Going in and out

    /// Shows only what's about `name` (nil: everyone), with the first thing in view that's in both kept where it is.
    func focus(on name: String?) {
        guard name != focus else { return }
        guard name.map({ workers.colors[$0] != nil }) ?? true else { return }
        let was = focus, seen = placesInView(), atBottom = fromBottom < 1, top = scrolledTop
        clearConversationSelection()
        if was == nil {
            cameFrom = ChatPlaceKept(first: seen.first, atBottom: atBottom, scrolled: nil, shown: shownCount, of: items.count)
        }
        focus = name
        forgetFocus()
        let back = name == nil ? cameFrom : nil
        // Nothing scrolled since it went to the worker: right back to where it was.
        let returns = back.map { b in (b.scrolled.map { abs($0 - top) < 1 } ?? true) || (b.atBottom && atBottom) } ?? false
        shownCount = name != nil ? 150 : (back?.shown ?? 150) + items.count - (back?.of ?? items.count)
        let kept = returns ? back?.first.map { [$0] } ?? [] : seen
        var near: String?
        if let k = kept.first ?? seen.first, let i = items.firstIndex(where: { $0.id == k.id }) { near = include(near: i) }
        pendingPlace = ChatPlacePending(kept: kept, near: near, toBottom: returns && back?.atBottom == true, entering: was == nil)
        // (Going from one worker to another, only being at the bottom is remembered.)
        if was != nil { if name == nil { cameFrom = nil } else { cameFrom?.scrolled = -1 } }
        needsFrom = nil
        refreshNeeds()
        filter.reveals = true
        focusChanged()
    }

    /// Everyone again without a word: another session, or no such worker any more.
    func endFocus() {
        guard focus != nil else { return }
        focus = nil
        forgetFocus()
        shownCount = max(150, cameFrom?.shown ?? 150)
        cameFrom = nil
        pendingPlace = nil
        needsFrom = nil
        focusChanged()
    }

    private func forgetFocus() {
        focusOpened = []
        focusSent = []
        focusRows = nil
        pillOff = false
        hover = nil
        hoveredReply = nil
        layouts = layouts.filter { !$0.key.hasPrefix(Self.focusedKey) }
        readBlocks = readBlocks.filter { !$0.key.hasPrefix(Self.focusedKey) }
    }

    /// The Files side and the folder path go where the worker it's filtered to works.
    private func focusChanged() {
        if let pane { pane.host?.followChat(pane) }
        invalidate()
    }

    /// How far down the conversation the view's top is.
    private var scrolledTop: Float { max(0, lastContent - lastView - fromBottom) }

    /// What's in view, as last drawn, part by part, and how far down it each is.
    private func placesInView() -> [ChatPlace] {
        let v = conversationRect, off = contentOrigin.y - v.y, m = 4 * scale, ids = Set(items.map(\.id))
        return placedPieces.filter { ids.contains($0.id) && $0.y + $0.h + off > m && $0.y + off < v.height }.flatMap { p -> [ChatPlace] in
            guard !p.parts.isEmpty else { return [ChatPlace(id: p.id, top: p.y + off)] }
            return p.parts.filter { p.y + $0.maxY + off > m && p.y + $0.y + off < v.height }.map { ChatPlace(id: p.id, part: $0.n, top: p.y + $0.y + off) }
        }
    }

    /// How far up from its end the conversation goes for who shows now, once it's laid out; nil with nothing to go by.
    func scrollForFocus(_ placed: [ChatPlaced], content: Float, view: UIRect, paint: ChatPaint) -> Float? {
        guard let p = pendingPlace else { return nil }
        pendingPlace = nil
        var up: Float?
        if p.toBottom { up = 0 } else {
            var y: Float?
            for k in p.kept {
                guard let whole = placed.first(where: { $0.id == k.id }) else { continue }
                if let n = k.part { y = whole.parts.first { $0.n == n }.map { whole.y + $0.y - k.top } } else { y = whole.y - k.top }
                if y != nil { break }
            }
            // Nothing that was in view is left: the nearest there is, under the line for what's left out.
            if y == nil, let near = placed.first(where: { $0.id == p.near }) { y = near.y - 46 * paint.s }
            up = y.map { content - view.height - max(0, $0) }
        }
        if p.entering {
            let at = min(max(up ?? fromBottom, 0), ChatText.maxScroll(content: content, view: view.height))
            cameFrom?.scrolled = max(0, content - view.height - at)
        }
        return up
    }

    // MARK: What shows

    /// What shows of the conversation while only one worker's does (nil: all of it): worked out when something it goes by changes.
    var rows: [ChatFocus.Row]? {
        guard let focus else { return nil }
        let from = ChatFocusFrom(items: itemsVersion, workers: workersVersion, focus: focus, opened: focusOpened, sent: focusSent, editing: editingID,
                                 takenBack: takenBack, withdrawn: withdrawn)
        if let r = focusRows, r.from == from { return r.rows }
        let r = ChatFocus.rows(items, workers, on: focus, opened: focusOpened, sent: from.editing.map { focusSent.union([$0]) } ?? focusSent) { self.isReplaced($0.id) }
        focusRows = (from, r)
        return r
    }

    /// Enough of the conversation laid out to have item `i` in it; with only one worker showing, the nearest to it that's left
    /// (its id).
    @discardableResult
    func include(near i: Int) -> String? {
        guard items.indices.contains(i) else { return nil }
        guard let rows else {
            if i < items.count - shownCount { shownCount = items.count - i + 20 }
            return items[i].id
        }
        var best: (row: Int, item: Int)?
        for (n, row) in rows.enumerated() {
            guard case .item(let j, _) = row else { continue }
            if best.map({ abs(j - i) <= abs($0.item - i) }) ?? true { best = (n, j) }
        }
        guard let best else { return nil }
        if best.row < rows.count - shownCount { shownCount = rows.count - best.row + 20 }
        return items[best.item].id
    }

    /// Whether a message shows now (all of them, with everyone).
    func shows(_ id: String) -> Bool {
        guard let rows else { return true }
        return rows.contains { if case .item(let i, _) = $0 { return items[i].id == id } else { return false } }
    }

    /// For going to a message: laid out, and everyone shown again if it's not among what shows of the one worker.
    func bring(_ id: String) {
        if !shows(id) { focus(on: nil) }
        if let i = items.firstIndex(where: { $0.id == id }) { include(near: i) }
    }

    /// What a click on a worker's name, its card's Filter button or a line for what's left out does; false for another id.
    func performFocus(_ id: String) -> Bool {
        if id.hasPrefix(Self.nameID) {
            focus(on: String(id.dropFirst(Self.nameID.count)))
        } else if id.hasPrefix("filter.") {
            let name = String(id.dropFirst(7))
            focus(on: focus == name ? nil : name)
        } else if id.hasPrefix(Self.othersID) {
            // All that's left out there; or the rest of the message it's in.
            let of = String(id.dropFirst(Self.othersID.count))
            for case .others(let o) in rows ?? [] where o.id == of {
                focusOpened.formUnion(items[o.items].map(\.id))
                return true
            }
            focusOpened.insert(of)
        } else if id == "pill.close" {
            // What's being written goes without the name (the next message has it again).
            pillOff = true
        } else { return false }
        return true
    }

    // MARK: The box

    /// Who what's in the box is to: the worker whose pill's in it. Not a side question, nor with a worker's name there
    /// already (one sent, and taken back to edit), nor with that worker quoted.
    var pillWorker: String? {
        guard let f = focus, !pillOff, side == nil, addressInBox == nil, !quotesInBox.workers.contains(f) else { return nil }
        return f
    }

    /// The worker what's in the box opens with, by name ("fix-login: …"), under a quote or not.
    private var addressInBox: String? {
        let t = input.text
        if let a = boxAddress, a.text == t, a.look == workersLook { return a.name }
        let name = workers.names.isEmpty ? nil : ChatFocus.words(t).flatMap { ChatFocus.address(String(t[$0...]), names: workers.names)?.name }
        boxAddress = (t, workersLook, name)
        return name
    }

    /// The pill at the start of what's typed (under a quote it opens with, where the name will go): before which character,
    /// and how much of its line it takes.
    func boxPill(_ paint: ChatPaint) -> (name: String, at: Int, width: Float)? {
        guard let name = pillWorker else { return nil }
        var at = 0
        let t = input.text
        if ChatQuotes.quotedLines(t).first?.lowerBound == t.startIndex {
            if let i = ChatFocus.words(t) { at = t.distance(from: t.startIndex, to: i) } else if t.hasSuffix("\n") { at = t.count } else { return nil }
        }
        return (name, at, pillWidth(name, paint) + 4 * paint.s)
    }

    private func pillWidth(_ name: String, _ paint: ChatPaint) -> Float { min(220 * paint.s, paint.chipWidth(name, tag: true)) + 18 * paint.s }

    /// The worker's pill in the box, and its ✕: faint while nothing's put in front of what's typed (a command, say).
    func drawBoxPill(_ paint: ChatPaint, _ name: String, x: Float, y: Float, lineHeight: Float) {
        guard let rgb = workers.colors[name].map(WorkerColors.rgb) else { return }
        let s = paint.s, high = ChatPaint.chipHeight(tag: true) * s, w = pillWidth(name, paint), top = (y + (lineHeight - high) / 2).rounded()
        let said = input.trimmed, faint = ChatFocus.words(said) != nil && ChatFocus.addressed(said, to: name, names: workers.names) == said
        if faint { sol_canvas_push_opacity(paint.canvas.raw, 0.45) }
        paint.chip(name, rgb, UIRect(x: x, y: top, width: w - 18 * s, height: high), tag: true, gone: workers.gone[name] != nil)
        let close = UIRect(x: x + w - 18 * s, y: top, width: 18 * s, height: high)
        paint.icon(0xE711, close, pixels: 8 * s, color: hover == "pill.close" ? ChatLook.fg : ChatLook.dim)
        if faint { sol_canvas_pop_opacity(paint.canvas.raw) }
        hits.append(("pill.close", close))
    }

    /// A sent message as it goes back in the box to edit, with the name it was sent with, or without one. `keepsPill`: it's
    /// what was in the box already, so its pill's as it was.
    func boxed(_ text: String, keepsPill: Bool = false) -> String {
        if let f = focus, !keepsPill { pillOff = ChatFocus.addressed(text, to: f, names: workers.names) != text }
        return text
    }
}

extension ChatBuilder {
    /// A worker's name or pill drawn at `r`: a click shows only what's about it.
    func nameHit(_ name: String, _ look: ChatWorkerLook, _ r: UIRect) {
        guard name != look.focus, look.colors[name] != nil else { return }
        hit(ChatController.nameID + name, r)
    }

    /// A thin line across in place of what's left out, with how much that is; a click shows it there. The y under it.
    func othersLine(_ said: String, id: String, x: Float, y: Float, width w: Float) -> Float {
        let r = UIRect(x: x, y: y, width: w, height: 18 * s), hid = ChatController.othersID + id, px = 12 * s, line = max(1, s.rounded())
        let tw = p.width(said, pixels: px), tx = (r.x + (w - tw) / 2).rounded(), mid = (r.midY - line / 2).rounded()
        fill(UIRect(x: r.x, y: mid, width: max(0, tx - 12 * s - r.x), height: line), fg, 0.1, hover: hid, hoverAlpha: 0.2)
        fill(UIRect(x: tx + tw + 12 * s, y: mid, width: max(0, r.maxX - tx - tw - 12 * s), height: line), fg, 0.1, hover: hid, hoverAlpha: 0.2)
        add(.link(said, id: hid, UIRect(x: tx, y: r.y, width: tw + 2, height: r.height), pixels: px))
        hit(hid, r)
        return r.maxY
    }
}
