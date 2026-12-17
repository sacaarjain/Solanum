import CCanvas
import Foundation

// What a click in the chat or its header would do, in a tip by the pointer's place once it's rested there a moment: the words
// are the Mac's tooltips.

extension ChatController {
    private static let tipDelay = 0.6

    private func tipText(_ id: String) -> String? {
        func after(_ prefix: String) -> String? { id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : nil }
        switch id {
        case "filter.words", "filter.menu": return ChatFocus.filter
        case "filter.left", "filter.right": return "Go to one that needs you"
        case "filter.everyone": return nil
        case "pill.close": return "Send without it"
        case "need.clear": return "Take all of these off the list"
        case "reply.selection": return "Quote it in your message (Ctrl+R)"
        case "reply.message": return "Quote it in your message"
        case "side.prev": return "The question before"
        case "side.next": return "The question after"
        case "side.up": return "Earlier"
        case "side.down": return side.map { "\($0.below) more line\($0.below == 1 ? "" : "s")" }
        default: break
        }
        if let n = after("worker.") ?? after("filter.") { return ChatFocus.filterTip(n, shown: focus == n) }
        if let n = after(Self.nameID) { return ChatFocus.filterTip(n, shown: false) }
        if let n = after("thread.") { return ChatFocus.openTip(n) }
        if id.hasPrefix(Self.othersID) { return "Show here" }
        if id.hasPrefix("need.close.") { return "Don't show this one again" }
        if id.hasPrefix("need.reply.") { return "Quote it in your message" }
        return nil
    }

    /// The pointer's on another thing (nil: on none), at `rect`.
    func tipMoved(to id: String?, _ rect: UIRect?) {
        tip = nil
        guard let id, let rect, tipText(id) != nil else { return }
        tip = (id, rect, false)
        later(Self.tipDelay) { [weak self] in
            guard let self, let t = self.tip, t.id == id, t.rect == rect, !t.shown, self.hover == id else { return }
            self.tip?.shown = true
            self.invalidate()
        }
    }

    func drawTip(_ paint: ChatPaint, within a: UIRect) {
        guard let t = tip, t.shown, hover == t.id, let text = tipText(t.id) else { return }
        let s = paint.s, px = 12 * s, w = min(paint.width(text, pixels: px) + 20 * s, a.width - 12 * s).rounded(), h = (24 * s).rounded()
        let x = min(max(t.rect.x + (t.rect.width - w) / 2, a.x + 6 * s), a.maxX - w - 6 * s), under = max(t.rect.maxY + 6 * s, a.y + 4 * s)
        let box = UIRect(x: x.rounded(), y: (under + h <= a.maxY - 4 * s ? under : t.rect.y - 6 * s - h).rounded(), width: w, height: h)
        paint.fill(UIRect(x: box.x, y: box.y + 2 * s, width: box.width, height: box.height), 0x000000, 0.25, radius: 6 * s)
        paint.fill(box, TerminalPalette.mix(ChatLook.fg, TerminalPalette.chrome, 0.12), 1, radius: 6 * s)
        paint.stroke(box, ChatLook.fg, 0.18, radius: 6 * s)
        paint.label(text, UIRect(x: box.x + 10 * s, y: box.y, width: w - 18 * s, height: h), pixels: px, color: ChatLook.fg)
    }
}
