import AppKit

// A Lead's chat showing only what's about one worker (ChatFocus.swift, in Core, says which messages and parts those are):
// gone to from its pill in the header (ChatFilter.swift) or a click on its name anywhere in the chat, with a thin line in
// place of what's left out, and its pill in the box, which puts its name in front of what's sent. It's the tab's own,
// and isn't kept over a restart. Esc doesn't leave it: that stops Claude.

/// Where a message is laid out in the conversation, or (`part`) a part of one.
struct ChatPlace: Equatable {
    var id: String
    var part: Int?
    var top: CGFloat, end: CGFloat
    func moved(_ d: CGFloat) -> ChatPlace { ChatPlace(id: id, part: part, top: top + d, end: end + d) }
}

/// Where the conversation was before it went to one worker: coming back with nothing scrolled, it's there again.
struct ChatPlaceKept {
    /// How far from the view's top what was first in it was; at the bottom, that.
    var first: ChatPlace?
    var atBottom: Bool
    /// Where it was scrolled to once only the one worker showed.
    var scrolled: CGFloat
    /// How many of the messages were drawn, of how many.
    var shown: Int, of: Int
}

extension ChatView {
    /// Shows only what's about `name` (nil: everyone), with the first thing in view that's in both kept where it is.
    func focus(on name: String?) {
        guard name != canvas.focus else { return controller?.focusInput() ?? () }
        guard name.map({ canvas.look.colors[$0] != nil }) ?? true else { return NSSound.beep() }
        guard let sv = canvas.enclosingScrollView else { return }
        let was = canvas.focus, clip = sv.contentView
        canvas.clearSelection()
        canvas.currentFind = nil
        // What's in view, part by part, and how far down it each is.
        let top = clip.bounds.minY, foot = clip.bounds.maxY
        let all = canvas.places()
        let seen = all.filter { $0.end > top && $0.top < foot }.flatMap { p -> [ChatPlace] in
            let parts = canvas.parts(of: p)
            return parts.isEmpty ? [p] : parts
        }.filter { $0.end > top + 4 && $0.top < foot }
        let atBottom = canvas.isNearBottom
        if was == nil {
            cameFrom = ChatPlaceKept(first: seen.first?.moved(-top), atBottom: atBottom, scrolled: top, shown: canvas.shownCount, of: canvas.items.count)
        }
        canvas.focus = name
        canvas.focusOpened = []
        canvas.focusSent = []
        pillOff = false
        let back = name == nil ? cameFrom : nil
        // Nothing scrolled since it went to the worker: right back to where it was.
        let returns = back.map { abs($0.scrolled - top) < 1 || ($0.atBottom && atBottom) } ?? false
        canvas.shownCount = name != nil ? 150 : (back?.shown ?? 150) + canvas.items.count - (back?.of ?? canvas.items.count)
        var kept = returns ? back?.first.map { [$0] } ?? [] : seen.map { $0.moved(-top) }
        var near: String?
        if let i = (kept.first ?? seen.first).flatMap({ k in canvas.items.firstIndex { $0.id == k.id } }) { near = canvas.include(near: i) }
        controller?.pane.map { controller?.refreshNeeds($0) }
        needsLayout = true
        needsDisplay = true
        layoutSubtreeIfNeeded()
        canvas.resize(stickToBottom: returns && back?.atBottom == true, glides: false)
        if !(returns && back?.atBottom == true) {
            let now = canvas.places(), ids = Set(now.map(\.id))
            kept = kept.filter { ids.contains($0.id) }
            var parts: [String: [ChatPlace]] = [:]
            var y: CGFloat?
            for k in kept {
                guard let whole = now.first(where: { $0.id == k.id }) else { continue }
                var at: ChatPlace? = whole
                if k.part != nil {
                    let list = parts[k.id] ?? canvas.parts(of: whole)
                    parts[k.id] = list
                    at = list.first { $0.part == k.part }
                }
                if let at { y = at.top - k.top; break }
            }
            // Nothing that was in view is left: the nearest there is, under the line for what's left out.
            if y == nil, let p = now.first(where: { $0.id == near }) { y = p.top - 46 }
            if let y {
                clip.scroll(to: NSPoint(x: 0, y: max(0, min(y, canvas.frame.height - sv.contentSize.height))))
                sv.reflectScrolledClipView(clip)
            }
        }
        // (Going from one worker to another, only being at the bottom is remembered.)
        if was == nil { cameFrom?.scrolled = clip.bounds.minY } else if name != nil { cameFrom?.scrolled = -1 } else { cameFrom = nil }
        if name == nil { cameFrom = nil }
        header.filter.picked()
        styleImageTokens()
        controller?.focusInput()
        canvas.refreshPointer()
        followFiles()
    }

    /// The Files side and the status bar go where the worker it's filtered to works.
    private func followFiles() {
        guard let tab = controller?.pane?.tab else { return }
        tab.windowController?.followChat(tab)
    }

    /// Everyone again without a word: another session, or no such worker any more.
    func endFocus() {
        guard canvas.focus != nil else { return }
        canvas.focus = nil
        canvas.focusOpened = []
        canvas.focusSent = []
        canvas.shownCount = max(150, cameFrom?.shown ?? 150)
        cameFrom = nil
        pillOff = false
        needsLayout = true
        needsDisplay = true
        header.needsDisplay = true
        followFiles()
    }

    // MARK: The box

    /// Who what's in the box is to: the worker whose pill's in it. Not a side question, nor with a worker's name there
    /// already (one sent, and taken back to edit), nor with that worker quoted.
    var pillWorker: String? {
        guard let f = canvas.focus, !pillOff, canvas.side == nil,
              ChatFocus.words(input.string).flatMap({ ChatFocus.address(String(input.string[$0...]), names: canvas.look.names) }) == nil,
              !ChatQuotes.parts(input.string, names: WorkerNames([f])).contains(where: { $0.quoted && $0.worker == f }) else { return nil }
        return f
    }

    /// The pill at the start of what's typed (under a quote it opens with, where the name will go), the words after it on
    /// its line.
    func placePill() {
        guard let lm = input.layoutManager, let tc = input.textContainer else { return }
        let text = input.string, len = (text as NSString).length
        var at: Int? = pillWorker == nil ? nil : 0
        if at != nil, ChatQuotes.quotedLines(text).first?.lowerBound == text.startIndex {
            at = ChatFocus.words(text).map { NSRange(text.startIndex..<$0, in: text).length } ?? (text.hasSuffix("\n") ? len : nil)
        }
        guard let at, let name = pillWorker else {
            if !tc.exclusionPaths.isEmpty { tc.exclusionPaths = [] }
            boxPill.isHidden = true
            return
        }
        let size = boxPill.size(name), x = tc.lineFragmentPadding
        var y: CGFloat = 0
        if at > 0 {
            tc.exclusionPaths = []
            lm.ensureLayout(for: tc)
            y = at >= len ? lm.extraLineFragmentRect.minY : lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: at), effectiveRange: nil).minY
        }
        let room = NSRect(x: 0, y: y + 1, width: x + size.width + 2, height: 10)
        if tc.exclusionPaths.first?.bounds != room { tc.exclusionPaths = [NSBezierPath(rect: room)] }
        let f = NSRect(x: input.textContainerInset.width + x, y: input.textContainerInset.height + y - 1.5, width: size.width, height: size.height)
        if boxPill.frame != f { boxPill.frame = f }
        boxPill.isHidden = false
        // Faint while nothing's put in front of what's typed: a command, say.
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        boxPill.faint = ChatFocus.words(said) != nil && ChatFocus.addressed(said, to: name, names: canvas.look.names) == said
    }

    /// The pill's ✕: what's being written goes without the name (the next message has it again).
    func dropPill() {
        pillOff = true
        needsLayout = true
        needsDisplay = true
        controller?.focusInput()
    }

    /// A sent message as it goes back in the box to edit, with the name it was sent with, or without one. `keepsPill`: it's
    /// what was in the box already, so its pill's as it was.
    func boxed(_ text: String, keepsPill: Bool = false) -> String {
        if let f = canvas.focus, !keepsPill { pillOff = ChatFocus.addressed(text, to: f, names: canvas.look.names) != text }
        return text
    }

    /// Dev aid (DevTools print-chat-focus): who shows, each thing in view and how far down it is, the lines for the rest, and the box.
    var devFocus: String {
        let top = canvas.visibleRect.minY, foot = canvas.visibleRect.maxY
        let seen = canvas.places().filter { $0.end > top && $0.top < foot }.map { "\($0.id.prefix(12))@\(Int($0.top - top))" }
        return header.filter.devState + "\nfocus: in view \(seen) others=\(canvas.hits.map(\.id).filter { $0.hasPrefix(ChatCanvas.othersID) }) y=\(Int(top)) of \(Int(canvas.frame.height)) shown=\(canvas.shownCount) "
            + "pill=\(boxPill.isHidden ? "-" : boxPill.faint ? "faint" : "on") at \(boxPill.frame) box=\(input.string.debugDescription) sent=\(controller?.lastSent?.text.debugDescription ?? "-") pending=\(canvas.pending.map(\.text))"
    }
}

/// The worker's pill in the box, and its ✕.
final class ChatBoxPill: PageCanvas {
    weak var chat: ChatView?
    var faint = false { didSet { if faint != oldValue { alphaValue = faint ? 0.45 : 1 } } }
    private static let font = NSFont.systemFont(ofSize: 12, weight: .semibold), close: CGFloat = 18

    func size(_ name: String) -> NSSize { NSSize(width: min(220, PageCanvas.textWidth(name, Self.font) + 30) + Self.close, height: 20) }

    override func tip(for id: String) -> String? { "Send without it" }

    override func render() -> CGFloat {
        guard let chat, let name = chat.canvas.focus else { return bounds.height }
        let look = chat.canvas.look
        nameChip(name, look.colors[name] ?? (th.dimText, th.foreground), gone: look.gone[name] != nil, small: true, x: 0, y: 0, maxWidth: bounds.width - Self.close)
        let r = NSRect(x: bounds.width - Self.close, y: 0, width: Self.close, height: bounds.height)
        symbol("xmark", r, hover == "pill.close" ? th.foreground : th.dimText, size: 8.5, weight: .semibold)
        hit(r, "pill.close") { [weak chat] in chat?.dropPill() }
        return bounds.height
    }

    // The box under it would set its I-beam.
    override func cursorUpdate(with e: NSEvent) { mouseMoved(with: e) }
}

extension ChatCanvas {
    static let nameID = "focus.", othersID = "others."

    /// A worker's name or pill drawn at `r`: a click shows only what's about it.
    func nameHit(_ name: String, _ r: NSRect) {
        guard !measuring, name != focus, look.colors[name] != nil else { return }
        hit(r, Self.nameID + name) { [weak self] in self?.chat?.focus(on: name) }
    }

    /// The worker whose name (in its color) or pill is at `p` in the conversation's text, unless it's the one shown.
    func nameAt(_ p: NSPoint) -> String? {
        guard !look.names.isEmpty, let i = runs.firstIndex(where: { $0.rect.insetBy(dx: 0, dy: -3).contains(p) }) else { return nil }
        let a = runs[i].text, r = runs[i].rect
        guard a.length > 0 else { return nil }
        let l = drawLayout(a, width: r.width)
        let at = NSPoint(x: p.x - r.minX, y: min(max(p.y - r.minY, 0), r.height - 1))
        let c = l.lm.characterIndex(for: at, in: l.tc, fractionOfDistanceBetweenInsertionPoints: nil)
        guard c < a.length else { return nil }
        var range = NSRange()
        let whole = NSRange(location: 0, length: a.length)
        guard let name = (a.attribute(.workerTag, at: c, longestEffectiveRange: &range, in: whole) ?? a.attribute(.workerName, at: c, longestEffectiveRange: &range, in: whole)) as? String,
              name != focus, look.colors[name] != nil else { return nil }
        // On the name, not past the end of its line.
        var on = false
        l.lm.enumerateEnclosingRects(forGlyphRange: l.lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil), withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: l.tc) { box, stop in
            if box.insetBy(dx: 0, dy: -3).contains(at) { on = true; stop.pointee = true }
        }
        return on ? name : nil
    }

    /// Dev aid (DevTools chat-name): where a worker's name was last drawn in the text in view.
    func devName(_ name: String) -> NSRect? {
        for run in runs where run.rect.intersects(visibleRect) {
            var found: NSRect?
            for key in [NSAttributedString.Key.workerTag, .workerName] where found == nil {
                run.text.enumerateAttribute(key, in: NSRange(location: 0, length: run.text.length)) { v, r, stop in
                    guard v as? String == name else { return }
                    let l = drawLayout(run.text, width: run.rect.width)
                    let b = l.lm.boundingRect(forGlyphRange: l.lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil), in: l.tc).offsetBy(dx: run.rect.minX, dy: run.rect.minY)
                    if visibleRect.contains(NSPoint(x: b.midX, y: b.midY)) { found = b; stop.pointee = true }
                }
            }
            if let found { return found }
        }
        return nil
    }

    /// A thin line across in place of what's left out, with how much that is; a click shows it there. The y under it.
    func othersLine(_ said: String, id: String, x: CGFloat, y: CGFloat, width w: CGFloat, _ open: @escaping () -> Void) -> CGFloat {
        let r = NSRect(x: x, y: y, width: w, height: 18), hid = Self.othersID + id
        guard !measuring else { return r.maxY }
        let font = NSFont.systemFont(ofSize: 12), tw = PageCanvas.textWidth(said, font), on = hover == hid
        if visible(r) {
            let tx = (r.midX - tw / 2).rounded(), line = th.foreground.withAlphaComponent(on ? 0.2 : 0.1)
            fill(NSRect(x: r.minX, y: r.midY, width: max(0, tx - 12 - r.minX), height: 1), line)
            fill(NSRect(x: tx + tw + 12, y: r.midY, width: max(0, r.maxX - tx - tw - 12), height: 1), line)
            text(said, font, on ? th.foreground : th.dimText, x: tx, y: r.minY + 1.5, width: tw + 1)
        }
        hit(r, hid) { [weak self] in
            open()
            self?.resize(stickToBottom: false, glides: false)
        }
        return r.maxY
    }

    /// Enough of the conversation drawn to have item `i` in it; with only one worker showing, the nearest to it that's left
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

    /// For going to a message: drawn, and everyone shown again if it's not among what shows of the one worker.
    func bring(_ id: String) {
        if !shows(id) { chat?.focus(on: nil) }
        if let i = items.firstIndex(where: { $0.id == id }) { include(near: i) }
    }
}
