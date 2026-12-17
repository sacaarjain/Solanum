import CCanvas
import Foundation
import WinSDK

// Your messages on their way and the pictures in them, as on the Mac. A message sent from the chat shows at once, greyed
// and dashed with its pictures: above the busy line, or under it while it waits in Claude Code's queue (whose own copy of
// it is the same message, shown once). When it turns up in the transcript it turns solid: the dashes close up and the
// accent comes in. The pictures sent with a message come from the transcript, drawn in rows under its text; a click
// shows one larger, and a click on that opens it.

/// A message sent from the chat that isn't in the transcript yet.
struct ChatOnItsWay {
    let text: String
    let at: Date
    var pictures: [String] = []
    /// Each picture's number in the text ("[Image #2]").
    var numbers: [Int] = []
    /// Sent while Claude was working, so it waits in Claude Code's queue.
    var queued = false
    /// When it was last seen in the queue.
    var seenQueued: Date?
}

enum ChatSentPictures {
    /// The transcript's pictures as files in the temporary folder, by item id (those in `known` have theirs already).
    static func save(_ images: [String: [Data]], known: [String: [String]]) -> [String: [String]] {
        var out = known.filter { images[$0.key] != nil }
        for (id, list) in images where out[id] == nil {
            let name = String(id.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }.prefix(48))
            out[id] = list.enumerated().map { i, d in
                let ext = d.starts(with: [0xFF, 0xD8]) ? "jpg" : d.starts(with: [0x47, 0x49, 0x46]) ? "gif" : d.starts(with: [0x52, 0x49, 0x46, 0x46]) ? "webp" : "png"
                let path = NSTemporaryDirectory() + "solanum-chat-\(name)-\(i).\(ext)"
                if !FileManager.default.fileExists(atPath: path) { try? d.write(to: URL(fileURLWithPath: path)) }
                return path
            }
        }
        return out
    }
}

extension ChatController {
    static let turnTime: TimeInterval = 0.35, slideTime: TimeInterval = 0.32
    private static let thumbSide: Int32 = 480, previewSide: Int32 = 1600

    // MARK: On their way

    /// New in the transcript: yours take the place of their greyed copies, turning solid.
    func noteArrivals(_ new: [ChatItem], editing: Bool = false) {
        let now = Date()
        var editing = editing
        for item in new {
            // Sent while the chat's on one worker: it stays in it.
            if focus != nil, case .user = item.kind, editing || !pending.isEmpty { focusSent.insert(item.id) }
            if editing, case .user = item.kind {
                // Sent in place of the one taken back.
                editing = false
                resending = nil
                turningSolid[item.id] = now
                continue
            }
            // Several that waited in Codex go in as one.
            if isCodex, pending.count > 1, case .user(let t) = item.kind, let n = (2...pending.count).first(where: { n in
                ChatLog.sameMessage(pending.prefix(n).map(\.text).joined(separator: "\n"), t) }) {
                pending.removeFirst(n)
                turningSolid[item.id] = now
                continue
            }
            guard case .user(let t) = item.kind, let i = pending.firstIndex(where: { ChatLog.sameMessage($0.text, t) }) else { continue }
            pending.remove(at: i)
            turningSolid[item.id] = now
        }
        // One that hasn't turned up in Claude Code's queue or its transcript within a minute isn't coming.
        for i in pending.indices where queued.contains(where: { ChatLog.sameMessage($0, pending[i].text) }) { pending[i].seenQueued = now }
        // (What waits in Codex isn't in its records until it's taken: it waits here as long as Codex works.)
        pending.removeAll { !(isCodex && $0.queued && busy != nil) && now.timeIntervalSince(max($0.at, $0.seenQueued ?? $0.at)) > 60 }
        if !turningSolid.isEmpty { animateMessages() }
    }

    // MARK: Taken back to edit

    private var lastUserID: String? { items.last { if case .user = $0.kind { return true } else { return false } }?.id }

    /// Your latest message, when it's been taken back to edit (Esc before Claude answered): greyed where it is.
    var editingID: String? { lastUserID.flatMap { takenBack.contains($0) || withdrawn.contains($0) ? $0 : nil } }

    /// Taken back, and a later message of yours sent in its place: not shown.
    func isReplaced(_ id: String) -> Bool { (takenBack.contains(id) || withdrawn.contains(id)) && id != lastUserID }

    /// Your latest message, if it says `text`, taken back.
    func markTakenBack(_ text: String) {
        resending = nil
        guard let item = items.last(where: { if case .user = $0.kind { return true } else { return false } }),
              case .user(let t) = item.kind, ChatLog.sameMessage(t, text) else { return }
        takenBack.insert(item.id)
    }

    /// What's on its way: being sent (above the busy line), and waiting for Claude to finish (under it). A message sent
    /// from here and Claude Code's copy of it in its queue are one.
    var onTheirWay: (sending: [ChatOnItsWay], waiting: [ChatOnItsWay]) {
        guard busy != nil else { return (pending, []) }
        var rest = pending, waiting: [ChatOnItsWay] = []
        for q in pulled ? [] : queued {
            if let i = rest.firstIndex(where: { ChatLog.sameMessage($0.text, q) }) { waiting.append(rest.remove(at: i)) }
            else { waiting.append(ChatOnItsWay(text: q, at: .distantPast)) }
        }
        return (rest.filter { !$0.queued }, waiting + rest.filter(\.queued))
    }

    /// How far a message has turned solid (1: it has, or never had a greyed copy), eased.
    func solidness(_ id: String) -> Float {
        guard let at = turningSolid[id] else { return 1 }
        let p = Float(min(1, max(0, Date().timeIntervalSince(at) / Self.turnTime)))
        return 1 - (1 - p) * (1 - p)
    }

    /// How far a message sent from here is into coming up from the box, eased (1: in place).
    func entrance(_ at: Date) -> Float {
        let p = Float(min(1, max(0, Date().timeIntervalSince(at) / Self.slideTime)))
        return 1 - pow(1 - p, 3)
    }

    /// Sixty frames a second while a message comes in or turns solid.
    func animateMessages() {
        guard !animatingMessages else { return }
        animatingMessages = true
        stepMessages()
    }

    private func stepMessages() {
        let now = Date()
        turningSolid = turningSolid.filter { now.timeIntervalSince($0.value) < Self.turnTime }
        invalidate()
        guard !turningSolid.isEmpty || pending.contains(where: { now.timeIntervalSince($0.at) < Self.slideTime }) else {
            animatingMessages = false
            return
        }
        later(1.0 / 60) { [weak self] in self?.stepMessages() }
    }

    // MARK: Pictures

    /// A picture file's size in pixels (kept), or nil when it can't be read.
    func pictureSize(_ path: String, on canvas: Canvas) -> (w: Float, h: Float)? {
        if let s = pictureSizes[path] { return s.w > 0 ? s : nil }
        var w: Int32 = 0, h: Int32 = 0
        let ok = wide(path).withUnsafeBufferPointer { sol_image_file_size(canvas.raw, $0.baseAddress, &w, &h) } >= 0 && w > 0 && h > 0
        pictureSizes[path] = ok ? (Float(w), Float(h)) : (0, 0)
        return ok ? (Float(w), Float(h)) : nil
    }

    /// Draws a picture filling `r`, keeping its shape (cut at the sides when it's wider than its tile).
    func drawPicture(_ path: String, in r: UIRect, radius: Float, lit: Bool, paint: ChatPaint, large: Bool = false) {
        let side = large ? Self.previewSide : Self.thumbSide
        if let id = image(path, on: paint.canvas, side: side) {
            var iw: Int32 = 0, ih: Int32 = 0
            sol_canvas_image_size(paint.canvas.raw, id, &iw, &ih)
            let k = max(r.width / Float(max(iw, 1)), r.height / Float(max(ih, 1))), dw = Float(iw) * k, dh = Float(ih) * k
            sol_canvas_fill_rounded_image(paint.canvas.raw, id, r.x, r.y, r.width, r.height, radius, r.x + (r.width - dw) / 2, r.y + (r.height - dh) / 2, dw, dh)
        } else {
            paint.fill(r, ChatLook.fg, 0.08, radius: radius)
            paint.icon(0xEB9F, r, pixels: 20 * paint.s, color: ChatLook.dim)
        }
        paint.stroke(r, ChatLook.fg, lit ? 0.5 : 0.15, radius: radius)
    }

    /// A click on a sent picture: shown larger by its thumbnail, or put away when it's the one showing.
    func togglePreview(_ id: String) {
        let open = preview?.id
        closePreview()
        guard open != id, let dot = id.lastIndex(of: "."), let n = Int(id[id.index(after: dot)...]) else { return }
        let list = sentPictures[String(id[..<dot].dropFirst("pic.".count))] ?? []
        if list.indices.contains(n) { preview = (id, list[n]) }
    }

    @discardableResult
    func closePreview() -> Bool {
        guard let p = preview else { return false }
        preview = nil
        // The larger copy isn't kept.
        pane?.host?.canvas?.dropPicture(Self.pictureKey(p.path, Self.previewSide))
        invalidate()
        return true
    }

    /// A click on the larger picture: opened in the program Windows opens such a file with.
    func openPreview() {
        guard let p = preview else { return }
        closePreview()
        _ = wide(p.path).withUnsafeBufferPointer { ShellExecuteW(nil, nil, $0.baseAddress, nil, nil, 1) }
    }

    /// The larger picture, over the conversation: above its thumbnail where there's room, else below.
    func drawPreview(_ paint: ChatPaint, in a: UIRect) {
        guard let p = preview else { return }
        let s = paint.s, m = 8 * s
        guard let near = hits.last(where: { $0.id == p.id })?.rect, let z = pictureSize(p.path, on: paint.canvas) else { closePreview(); return }
        let k = min(520 * s / z.w, 380 * s / z.h, 2 * s, (a.width - 4 * m) / z.w, (a.height - 4 * m) / z.h)
        let w = (z.w * k).rounded() + 2 * m, h = (z.h * k).rounded() + 2 * m
        let y = near.y - m - h >= a.y + m ? near.y - m - h : min(near.maxY + m, a.maxY - h - m)
        let card = UIRect(x: max(a.x + m, min(near.maxX - w, a.maxX - w - m)), y: max(a.y + m, y), width: w, height: h)
        paint.fill(card, TerminalPalette.mix(ChatLook.fg, TerminalPalette.background, TerminalPalette.isDark ? 0.1 : 0.03), 1, radius: 12 * s)
        paint.stroke(card, ChatLook.fg, 0.2, radius: 12 * s)
        drawPicture(p.path, in: UIRect(x: card.x + m, y: card.y + m, width: w - 2 * m, height: h - 2 * m), radius: 6 * s, lit: false, paint: paint, large: true)
        hits.append(("preview.open", card))
    }
}
