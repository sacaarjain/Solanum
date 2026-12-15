import CCanvas
import Foundation

// Pictures going with the chat's next message, as the Mac's: pasted (Ctrl+V with a picture on the clipboard) or
// attached (+, From Clipboard or Files…), each one an "[Image #N]" in the text and a picture in a row at the top of the
// box, as tall as the terminal draws them, tagged "Image #N" and scrolling sideways (the wheel) when they don't all fit
// (× takes one away, as does deleting its "[Image #N]"). Sent, each one's path is pasted on its own where its
// "[Image #N]" is, which Claude Code takes as a picture (Core's ChatPictures).

extension ChatController {
    /// The row of pictures' height, with pictures in the box (their height as last measured, see boxFrame).
    func pictureStripHeight(_ s: Float) -> Float { pictures.isEmpty ? 0 : boxPictureHeight + 12 * s }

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

    /// The row of pictures in `r`, each with its "Image #N" and its × to take it away; one just added is scrolled to.
    func drawPictures(_ paint: ChatPaint, in r: UIRect) {
        let s = paint.s, h = boxPictureHeight, gap = 8 * s
        let laid = ImageTokens.row(pictures.map { p -> (width: Double, height: Double) in
            let z = pictureSize(p.path, on: paint.canvas)
            return (Double(z?.w ?? 0), Double(z?.h ?? 0))
        }, height: Double(h), gap: Double(gap))
        let overflow = max(0, Float(laid.width) - r.width)
        if pictures.count > boxStripCount { boxStripOffset = overflow }
        boxStripCount = pictures.count
        boxStripOffset = max(0, min(boxStripOffset, overflow))
        boxStrip = (r, overflow)
        sol_canvas_push_clip(paint.canvas.raw, r.x, r.y - 1, r.width, r.height + 2)
        defer { sol_canvas_pop_clip(paint.canvas.raw) }
        for (i, (p, place)) in zip(pictures, laid.xs).enumerated() {
            let tile = UIRect(x: r.x + Float(place.x) - boxStripOffset, y: r.y, width: Float(place.width), height: h)
            guard tile.maxX > r.x, tile.x < r.maxX else { continue }
            drawPicture(p.path, in: tile, radius: 8 * s, lit: false, paint: paint)
            paint.imageTag(p.n, in: tile)
            // Its × shows while the pointer's on it, as the Mac's (always there to click).
            let close = UIRect(x: tile.maxX - 24 * s, y: tile.y + 4 * s, width: 20 * s, height: 20 * s)
            if hover == "boxpic.\(i)" || hover == "unpic.\(i)" {
                paint.fill(close, 0x000000, hover == "unpic.\(i)" ? 0.8 : 0.6, radius: 10 * s)
                paint.stroke(close, 0xFFFFFF, 0.35, radius: 10 * s)
                paint.icon(0xE711, close, pixels: 8.5 * s, color: 0xFFFFFF)
            }
            if let shown = tile.intersection(r) { hits.append(("boxpic.\(i)", shown)) }
            if close.x >= r.x, close.maxX <= r.maxX { hits.append(("unpic.\(i)", close)) }
        }
    }

    /// The wheel over the box's row of pictures, when they don't all fit: the row moves sideways. False when it isn't over it.
    func wheelPictures(notches: Float, x: Float, y: Float) -> Bool {
        guard !pictures.isEmpty, let st = boxStrip, st.overflow > 0, st.rect.contains(x, y) else { return false }
        boxStripOffset = max(0, min(st.overflow, boxStripOffset - notches * 60 * scale))
        invalidate()
        return true
    }
}
