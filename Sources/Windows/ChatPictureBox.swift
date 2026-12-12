import CCanvas
import Foundation

// Pictures going with the chat's next message, as the Mac's: pasted (Ctrl+V with a picture on the clipboard) or
// attached (+, From Clipboard or Files…), each one an "[Image #N]" in the text and a thumbnail in a strip at the top of
// the box (× takes it away, as does deleting its "[Image #N]"). Sent, each one's path is pasted on its own where its
// "[Image #N]" is, which Claude Code takes as a picture (Core's ChatPictures).

extension ChatController {
    /// The strip of thumbnails' height, with pictures in the box.
    func pictureStripHeight(_ s: Float) -> Float { pictures.isEmpty ? 0 : 62 * s }

    /// A picture going with the message: its "[Image #N]" put in at the caret.
    func addPicture(_ path: String) {
        let n = ChatPictures.nextNumber(pictures)
        pictures.append((path, n))
        let chars = Array(input.text)
        let before = input.caret > 0 && !chars[input.caret - 1].isWhitespace ? " " : ""
        input.insert(before + ChatPictures.token(n) + " ")
        updateSuggestions()
        invalidate()
    }

    /// Ctrl+V with a picture (and no text) on the clipboard: it goes with the message. False when there's none.
    func pastePicture() -> Bool {
        guard ChatClipboard.hasPicture, !ChatClipboard.hasText, let path = ChatClipboard.savePicture() else { return false }
        addPicture(path)
        return true
    }

    /// × on a thumbnail: the picture and its "[Image #N]" go.
    func removePicture(_ i: Int) {
        guard pictures.indices.contains(i) else { return }
        let token = ChatPictures.token(pictures[i].n)
        pictures.remove(at: i)
        let t = input.text
        if let r = t.range(of: token + " ") ?? t.range(of: token) {
            let start = t.distance(from: t.startIndex, to: r.lowerBound), end = t.distance(from: t.startIndex, to: r.upperBound)
            input.replace(range: start..<end, with: "")
        }
        invalidate()
    }

    /// Pictures whose "[Image #N]" was deleted from the text go too.
    func syncPictures() {
        if !pictures.isEmpty { pictures = ChatPictures.kept(pictures, in: input.text) }
    }

    /// The message and its pictures sent a piece at a time: its text pasted, each picture's path pasted on its own
    /// (Claude Code reads the file before the next piece), then Return.
    func send(parts: [ChatPictures.Part]) -> Bool {
        guard pane != nil, devPath == nil || devStatus != nil else { return false }
        if status == .waiting {
            closeQuestion { [weak self] in _ = self?.send(parts: parts) }
            return true
        }
        var at = 0.0
        for part in parts {
            switch part {
            case .text(let s):
                later(at) { [weak self] in self?.paste(s) }
                at += 0.08
            case .image(let path):
                later(at) { [weak self] in self?.paste(ChatPictures.pastedPath(path)) }
                at += 0.3
            }
        }
        pressReturn(after: at + 0.25)
        return true
    }

    // MARK: Thumbnails

    /// A picture file as an image on this canvas: kept for the window's own canvas, loaded afresh on another (a
    /// snapshot's), whose images go with it.
    func image(_ path: String, on canvas: Canvas, side: Int32 = 256) -> Int32? {
        let own = canvas === pane?.host?.canvas, key = "\(side)|" + path
        if own, let id = thumbnails[key] { return id >= 0 ? id : nil }
        let id = sol_canvas_load_image_file(canvas.raw, Array(path.utf16) + [0], side)
        if own { thumbnails[key] = id }
        return id >= 0 ? id : nil
    }

    /// The strip of thumbnails in `r`, each with its × to take it away.
    func drawPictures(_ paint: ChatPaint, in r: UIRect) {
        let s = paint.s, h = r.height - 8 * s
        var x = r.x
        for (i, p) in pictures.enumerated() {
            var w = h
            if let id = image(p.path, on: paint.canvas) {
                var iw: Int32 = 0, ih: Int32 = 0
                sol_canvas_image_size(paint.canvas.raw, id, &iw, &ih)
                if iw > 0, ih > 0 { w = min(120 * s, max(36 * s, h * Float(iw) / Float(ih))) }
                guard x + w <= r.maxX else { break }
                // Filled, keeping its shape (cut at the sides when it's wider than its tile).
                let k = max(w / Float(max(iw, 1)), h / Float(max(ih, 1)))
                let dw = Float(iw) * k, dh = Float(ih) * k
                sol_canvas_fill_rounded_image(paint.canvas.raw, id, x, r.y, w, h, 6 * s, x + (w - dw) / 2, r.y + (h - dh) / 2, dw, dh)
            } else {
                guard x + w <= r.maxX else { break }
                paint.fill(UIRect(x: x, y: r.y, width: w, height: h), ChatLook.fg, 0.08, radius: 6 * s)
                paint.icon(0xEB9F, UIRect(x: x, y: r.y, width: w, height: h), pixels: 16 * s, color: ChatLook.dim)
            }
            let tile = UIRect(x: x, y: r.y, width: w, height: h)
            paint.stroke(tile, ChatLook.fg, 0.15, radius: 6 * s)
            paint.label(ChatPictures.token(p.n), UIRect(x: x + 4 * s, y: tile.maxY - 16 * s, width: w - 8 * s, height: 14 * s), pixels: 10 * s, flags: 1,
                        color: 0xFFFFFF, alpha: 0.9)
            let close = UIRect(x: tile.maxX - 18 * s, y: tile.y + 2 * s, width: 16 * s, height: 16 * s)
            paint.fill(close, 0x000000, hover == "unpic.\(i)" ? 0.8 : 0.55, radius: 8 * s)
            paint.icon(0xE711, close, pixels: 8 * s, color: 0xFFFFFF)
            hits.append(("unpic.\(i)", close))
            x += w + 8 * s
        }
    }
}
