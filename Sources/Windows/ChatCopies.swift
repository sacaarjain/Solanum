import CCanvas
import Foundation

// The Copy button of a code block, a table or a quote in the chat, as on the Mac (ChatTurns.swift there): with the pointer
// over it, at its top right. A quote is often a draft to send on, so it's copied with its bold, lists and links for the
// programs that take them (Outlook, Teams, Word), and as plain text for the rest.

/// What can be copied, as laid out in a message: what's copied, and how.
struct ChatCopyable {
    enum Kind { case code, table, quote }
    var kind: Kind
    var text: String
    /// Its Markdown, which is copied as HTML too.
    var markdown: String?
}

/// One drawn in view: where it and its button are in the window.
struct ChatCopy {
    var key: String
    var rect: UIRect
    var button: UIRect
    var label: String
    var what: ChatCopyable

    /// The part of the window that shows its button.
    func contains(_ x: Float, _ y: Float) -> Bool { rect.contains(x, y) || button.contains(x, y) }
}

extension ChatController {
    private static let copiedTime: TimeInterval = 1.2

    /// Those of a piece drawn at (dx, dy), kept for the pointer. A code block's button is inside its top right; a table's and a
    /// quote's just above it, as they've no box of their own.
    func noteCopies(_ ops: [ChatOp], id: String, dx: Float, dy: Float, in view: UIRect, _ paint: ChatPaint) {
        let s = paint.s
        for (i, op) in ops.enumerated() {
            guard case let .copyable(what, r) = op else { continue }
            let rect = UIRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height)
            guard rect.y < view.maxY, rect.maxY > view.y else { continue }
            let key = "copy.\(id).\(i)", done = justCopied(key), label = done ? "Copied" : what.kind == .table ? "Copy table" : "Copy"
            let w = (paint.width(label, pixels: 11.5 * s, flags: 1) + (done ? 34 : 20) * s).rounded()
            let button = what.kind == .code ? UIRect(x: rect.maxX - w - 6 * s, y: rect.y + 6 * s, width: w, height: 20 * s)
                : UIRect(x: rect.maxX - w, y: rect.y - 24 * s, width: w, height: 20 * s)
            copies.append(ChatCopy(key: key, rect: rect, button: button, label: label, what: what))
        }
    }

    private func justCopied(_ key: String) -> Bool { copied.map { $0.key == key && Date().timeIntervalSince($0.at) < Self.copiedTime } ?? false }

    /// The button of the one under the pointer, and of the one just copied, over the conversation.
    func drawCopies(_ paint: ChatPaint, in view: UIRect) {
        let s = paint.s, fg = ChatLook.fg
        for c in copies where c.key == hoveredCopy || justCopied(c.key) {
            let b = c.button, done = justCopied(c.key), from = max(b.y, view.y), to = min(b.maxY, view.maxY)
            guard to > from else { continue }
            paint.fill(b, TerminalPalette.mix(fg, TerminalPalette.background, hover == c.key ? 0.24 : 0.15), 1, radius: 6 * s)
            paint.stroke(b, fg, 0.18, radius: 6 * s)
            if done { paint.icon(0xE73E, UIRect(x: b.x + 8 * s, y: b.y, width: 12 * s, height: b.height), pixels: 9 * s, color: ChatLook.green) }
            paint.label(c.label, UIRect(x: b.x + (done ? 24 : 10) * s, y: b.y, width: b.width, height: b.height), pixels: 11.5 * s, flags: 1, color: done ? ChatLook.green : fg)
            hits.append((c.key, UIRect(x: b.x, y: from, width: b.width, height: to - from)))
        }
    }

    /// The pointer moved: which one it's over (the innermost: code in a quote has its own), its button showing.
    func copyHover(x: Float, y: Float) {
        let over = conversationRect.contains(x, y) ? copies.filter { $0.contains(x, y) } : []
        let now = (over.first { $0.button.contains(x, y) && $0.key == hoveredCopy } ?? over.min { $0.rect.height < $1.rect.height })?.key
        if now != hoveredCopy { hoveredCopy = now; invalidate() }
    }

    func performCopy(_ id: String) -> Bool {
        guard id.hasPrefix("copy."), let c = copies.first(where: { $0.key == id }) else { return false }
        pane?.setClipboard(c.what.text, html: c.what.markdown.map(MarkdownHTML.render))
        let at = Date()
        copied = (id, at)
        later(Self.copiedTime + 0.05) { [weak self] in
            guard let self, self.copied?.at == at else { return }
            self.copied = nil
            self.invalidate()
        }
        return true
    }
}
