import CCanvas
import Foundation
import WinSDK

/// PDFs, videos and audio in the file panel, as the Mac's MediaPreview. A PDF's pages are drawn by Windows' own PDF
/// renderer, down the page to scroll through, each drawn again sharper when the page gets wider. A video or song shows
/// Explorer's thumbnail of it (a frame, an album's cover), its length and size, and Play opens it in its app. A file on
/// an ssh host is copied over first; the panel reads it (up to its limit) as it does a picture.
final class MediaViewer {
    enum Kind { case pdf, video, audio }

    static let pdfExtensions: Set<String> = ["pdf"]
    static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "avi", "mkv", "webm", "wmv", "mpg", "mpeg", "3gp"]
    static let audioExtensions: Set<String> = ["mp3", "wav", "m4a", "aac", "flac", "ogg", "oga", "opus", "wma", "aif", "aiff"]

    static func kind(of name: String) -> Kind? {
        let ext = name.split(separator: ".").last.map { $0.lowercased() } ?? ""
        if pdfExtensions.contains(ext) { return .pdf }
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        return nil
    }

    let kind: Kind
    let name: String
    var invalidate: () -> Void = {}
    /// Runs work on the window's thread.
    private let post: (@escaping () -> Void) -> Void
    /// Everything that touches the PDF happens here, one thing at a time (closing it too).
    private let queue = DispatchQueue(label: "solanum.media")
    private var problem: String?
    private var ready = false

    // A PDF.
    private var document: UnsafeMutableRawPointer?
    private var pageSizes: [(width: Float, height: Float)] = []
    /// Each page drawn, as a PNG, and how wide it was drawn.
    private var rendered: [Int: (width: UInt32, png: Data)] = [:]
    private var rendering: Int?
    /// Pages put on a canvas, by page (the canvas held weakly, as the panel's own picture).
    private var images: [Int: (canvas: WeakCanvas, id: Int32, width: UInt32)] = [:]
    private var scrollY: Float = 0
    private var contentHeight: Float = 0
    private var viewHeight: Float = 0

    // A video or song.
    private var file: String?
    private var bytes = 0
    private var duration: Double = 0
    private var thumbnail: Data?
    private var thumbImage: (canvas: WeakCanvas, id: Int32, width: Int32, height: Int32)?
    private var playRect: UIRect?
    private var hoveringPlay = false

    /// `data`: the file's bytes (a PDF, or media from an ssh host); `localPath`: the file on this PC, when it's here.
    init(kind: Kind, name: String, data: Data?, localPath: String?, post: @escaping (@escaping () -> Void) -> Void) {
        self.kind = kind
        self.name = name
        self.post = post
        bytes = data?.count ?? localPath.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0))?[.size] as? Int } ?? 0
        queue.async { [weak self] in self?.load(data: data, localPath: localPath) }
    }

    deinit {
        freeImages()
        if let document {
            let doc = UInt(bitPattern: document)
            queue.async { sol_pdf_close(UnsafeMutableRawPointer(bitPattern: doc)) }
        }
    }

    /// On the queue.
    private func load(data: Data?, localPath: String?) {
        switch kind {
        case .pdf:
            var pages: Int32 = 0
            let doc = (data ?? localPath.flatMap { FileManager.default.contents(atPath: $0) }).flatMap { d in
                d.withUnsafeBytes { sol_pdf_open($0.bindMemory(to: UInt8.self).baseAddress, Int32($0.count), &pages) }
            }
            var sizes: [(width: Float, height: Float)] = []
            if let doc {
                for i in 0..<Int(pages) {
                    var w: Float = 0, h: Float = 0
                    sol_pdf_page_size(doc, Int32(i), &w, &h)
                    sizes.append((max(w, 1), max(h, 1)))
                }
            }
            post { [weak self] in
                guard let self else { if let doc { sol_pdf_close(doc) }; return }
                self.document = doc
                self.pageSizes = sizes
                if doc == nil { self.problem = "Windows can't read this PDF (or it has a password)." }
                self.ready = true
                self.invalidate()
            }
        case .video, .audio:
            // From an ssh host: copied to a folder of Solanum's, to have a file Explorer and the player can open.
            var path = localPath
            if path == nil, let data {
                let dir = WindowsPath.join(NSTemporaryDirectory(), "Solanum-media")
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                let copy = WindowsPath.join(dir, name)
                if (try? data.write(to: URL(fileURLWithPath: copy))) != nil { path = copy }
            }
            var thumb: Data?, seconds: Double = 0
            if let path {
                var length: Int32 = 0
                if let png = sol_shell_thumbnail(wide(path), 512, &length) {
                    thumb = Data(bytes: png, count: Int(length))
                    sol_free(png)
                }
                seconds = sol_media_duration(wide(path))
            }
            post { [weak self] in
                guard let self else { return }
                self.file = path
                self.thumbnail = thumb
                self.duration = seconds
                if path == nil { self.problem = "Couldn't copy this file over to play it." }
                self.ready = true
                self.invalidate()
            }
        }
    }

    // MARK: Drawing

    func draw(on canvas: Canvas, in b: UIRect, _ p: PanelPaint, _ s: Float) {
        guard ready else {
            p.label("Loading\u{2026}", UIRect(x: b.x + 16 * s, y: b.y + 12 * s, width: b.width - 32 * s, height: 22 * s), alpha: 0.55)
            return
        }
        if let problem {
            p.label(problem, UIRect(x: b.x + 16 * s, y: b.y + 12 * s, width: b.width - 32 * s, height: 22 * s), alpha: 0.55)
            return
        }
        switch kind {
        case .pdf: drawPDF(on: canvas, in: b, p, s)
        case .video, .audio: drawMedia(on: canvas, in: b, p, s)
        }
    }

    /// The width each page is drawn at here: the room there is, up to a page and a half of its own size.
    private func pageWidth(_ i: Int, _ b: UIRect, _ s: Float) -> Float {
        min(b.width - 40 * s, pageSizes[i].width * 1.5 * s).rounded()
    }

    private func drawPDF(on canvas: Canvas, in b: UIRect, _ p: PanelPaint, _ s: Float) {
        let gap = 14 * s
        viewHeight = b.height
        var y = b.y + 16 * s - scrollY
        var wanted: Int?
        var showing: [Int] = []
        var top = 0
        for i in pageSizes.indices {
            let w = pageWidth(i, b, s), h = (w * pageSizes[i].height / pageSizes[i].width).rounded()
            let r = UIRect(x: (b.x + (b.width - w) / 2).rounded(), y: y.rounded(), width: w, height: h)
            if r.maxY >= b.y && r.y <= b.maxY {
                showing.append(i)
                if r.y <= b.y + b.height / 2 { top = i }
                // The paper, then the page on it once it's drawn; drawn again when it's much wider than it was.
                p.fill(UIRect(x: r.x, y: r.y + 2 * s, width: r.width, height: r.height), 0x000000, 0.18, radius: 2)
                p.fill(r, 0xFFFFFF, 1)
                let target = UInt32(w)
                if let done = rendered[i] {
                    if let id = image(i, on: canvas) { sol_canvas_draw_image(canvas.raw, id, r.x, r.y, r.width, r.height, 1) }
                    if Float(done.width) < Float(target) * 0.85, wanted == nil { wanted = i }
                } else {
                    let label = "Page \(i + 1)", lw = p.width(label, pixels: 12)
                    p.label(label, UIRect(x: r.x + (r.width - lw) / 2, y: r.y + 12 * s, width: lw + 2, height: 20 * s), pixels: 12, color: 0x000000, alpha: 0.35)
                    if wanted == nil { wanted = i }
                }
            }
            y += h + gap
        }
        contentHeight = y + scrollY - b.y + 16 * s
        // Pages well out of sight let go of their pictures.
        for (i, img) in images where !showing.contains(where: { abs($0 - i) <= 2 }) {
            if let c = img.canvas.canvas { sol_canvas_free_image(c.raw, img.id) }
            images[i] = nil
        }
        if let wanted { render(wanted, width: UInt32(pageWidth(wanted, b, s))) }
        // Where it's at, under the pages.
        if !pageSizes.isEmpty {
            let text = "Page \(top + 1) of \(pageSizes.count)", tw = p.width(text, pixels: 11.5) + 18 * s
            let pill = UIRect(x: (b.x + (b.width - tw) / 2).rounded(), y: b.maxY - 32 * s, width: tw, height: 22 * s)
            p.fill(pill, TerminalPalette.page, 0.92, radius: 11)
            p.label(text, UIRect(x: pill.x + 9 * s, y: pill.y, width: tw, height: pill.height), pixels: 11.5, alpha: 0.7)
        }
    }

    /// Page `i` on this canvas, put there from its PNG when it isn't yet (or was drawn again since).
    private func image(_ i: Int, on canvas: Canvas) -> Int32? {
        guard let done = rendered[i] else { return nil }
        if let img = images[i], img.canvas.canvas === canvas, img.width == done.width { return img.id }
        if let img = images[i], let c = img.canvas.canvas { sol_canvas_free_image(c.raw, img.id) }
        let id = done.png.withUnsafeBytes { sol_canvas_load_image(canvas.raw, $0.bindMemory(to: UInt8.self).baseAddress, Int32($0.count)) }
        guard id >= 0 else { return nil }
        images[i] = (WeakCanvas(canvas), id, done.width)
        return id
    }

    /// Draws page `i` `width` pixels wide in the background, one page at a time; the window draws it when it's done.
    private func render(_ i: Int, width: UInt32) {
        guard rendering == nil, let document, width > 0 else { return }
        rendering = i
        let doc = UInt(bitPattern: document)
        queue.async { [weak self] in
            var length: Int32 = 0
            var png: Data?
            if let bytes = sol_pdf_render(UnsafeMutableRawPointer(bitPattern: doc), Int32(i), width, &length) {
                png = Data(bytes: bytes, count: Int(length))
                sol_free(bytes)
            }
            self?.post {
                guard let self else { return }
                self.rendering = nil
                // One that can't be drawn is left blank rather than asked for again and again.
                self.rendered[i] = (width, png ?? Data())
                self.invalidate()
            }
        }
    }

    private func drawMedia(on canvas: Canvas, in b: UIRect, _ p: PanelPaint, _ s: Float) {
        // The thumbnail (or a big mark for its kind), then its name, what it is, and Play.
        var picture: (id: Int32, width: Int32, height: Int32)?
        if let data = thumbnail, !data.isEmpty {
            if let t = thumbImage, t.canvas.canvas === canvas {
                picture = (t.id, t.width, t.height)
            } else {
                if let t = thumbImage, let c = t.canvas.canvas { sol_canvas_free_image(c.raw, t.id) }
                let id = data.withUnsafeBytes { sol_canvas_load_image(canvas.raw, $0.bindMemory(to: UInt8.self).baseAddress, Int32($0.count)) }
                var w: Int32 = 0, h: Int32 = 0
                sol_canvas_image_size(canvas.raw, id, &w, &h)
                if id >= 0, w > 0, h > 0 {
                    thumbImage = (WeakCanvas(canvas), id, w, h)
                    picture = (id, w, h)
                }
            }
        }
        let box = UIRect(x: b.x + 24 * s, y: b.y + 24 * s, width: max(b.width - 48 * s, 1), height: max(b.height - 150 * s, 60 * s))
        var y: Float
        if let picture {
            let fit = min(box.width / Float(picture.width), box.height / Float(picture.height), 1.5 * s)
            let w = (Float(picture.width) * fit).rounded(), h = (Float(picture.height) * fit).rounded()
            let r = UIRect(x: (box.x + (box.width - w) / 2).rounded(), y: (box.y + (box.height - h) / 2).rounded(), width: w, height: h)
            sol_canvas_draw_image(canvas.raw, picture.id, r.x, r.y, r.width, r.height, 1)
            y = r.maxY + 18 * s
        } else {
            let side = min(120 * s, box.height)
            let r = UIRect(x: (box.x + (box.width - side) / 2).rounded(), y: (box.y + (box.height - side) / 2).rounded(), width: side, height: side)
            p.fill(r, TerminalPalette.accent, 0.12, radius: 18)
            p.icon(kind == .video ? 0xE714 : 0xE8D6, r, pixels: 44, color: TerminalPalette.accent, alpha: 0.9)
            y = r.maxY + 18 * s
        }
        let title = name, tw = p.width(title, pixels: 14, semibold: true)
        p.label(title, UIRect(x: b.x + max((b.width - tw) / 2, 16 * s), y: y, width: min(tw + 2, b.width - 32 * s), height: 22 * s), pixels: 14, semibold: true)
        y += 24 * s
        var facts = [kind == .video ? "Video" : "Audio"]
        if duration > 0 { facts.append(NoticeRules.formatDuration(duration)) }
        facts.append(FileEditorPanel.size(bytes))
        let detail = facts.joined(separator: "  \u{00B7}  "), dw = p.width(detail, pixels: 12)
        p.label(detail, UIRect(x: b.x + (b.width - dw) / 2, y: y, width: dw + 2, height: 20 * s), pixels: 12, alpha: 0.6)
        y += 32 * s
        let bw = 120 * s
        let play = UIRect(x: (b.x + (b.width - bw) / 2).rounded(), y: y.rounded(), width: bw, height: 30 * s)
        playRect = play
        p.textButton("Play", play, hovered: hoveringPlay, primary: true, enabled: file != nil)
        let note = "Opens in its app, as a double click in Explorer would.", nw = p.width(note, pixels: 11.5)
        p.label(note, UIRect(x: b.x + (b.width - nw) / 2, y: play.maxY + 10 * s, width: nw + 2, height: 18 * s), pixels: 11.5, alpha: 0.45)
    }

    // MARK: Pointer

    /// True when it was the viewer's.
    func mouse(_ message: UINT, x: Float, y: Float) -> Bool {
        guard kind != .pdf, let play = playRect else { return false }
        let over = play.contains(x, y)
        if over != hoveringPlay { hoveringPlay = over; invalidate() }
        if over, message == Win.WM_LBUTTONUP { openInApp(); return true }
        return over
    }

    func mouseLeft() {
        if hoveringPlay { hoveringPlay = false; invalidate() }
    }

    func scroll(lines: Int, scale s: Float) {
        guard kind == .pdf else { return }
        scrollY = min(max(scrollY - Float(lines) * 40 * s, 0), max(contentHeight - viewHeight, 0))
        invalidate()
    }

    /// Page Up and Down, Home and End through a PDF.
    func key(_ key: Int32) -> Bool {
        guard kind == .pdf else { return false }
        switch key {
        case Win.VK_NEXT: scrollY += viewHeight * 0.9
        case Win.VK_PRIOR: scrollY -= viewHeight * 0.9
        case Win.VK_HOME: scrollY = 0
        case Win.VK_END: scrollY = contentHeight
        case Win.VK_DOWN: scrollY += 40
        case Win.VK_UP: scrollY -= 40
        default: return false
        }
        scrollY = min(max(scrollY, 0), max(contentHeight - viewHeight, 0))
        invalidate()
        return true
    }

    func openInApp() {
        guard let file else { return }
        _ = wide(file).withUnsafeBufferPointer { ShellExecuteW(nil, nil, $0.baseAddress, nil, nil, 1) }
    }

    func freeImages() {
        for img in images.values { if let c = img.canvas.canvas { sol_canvas_free_image(c.raw, img.id) } }
        images = [:]
        if let t = thumbImage, let c = t.canvas.canvas { sol_canvas_free_image(c.raw, t.id) }
        thumbImage = nil
    }

    /// For tests: pages and whether the first is drawn.
    var pageCount: Int { pageSizes.count }
    var firstPageDrawn: Bool { (rendered[0]?.png.count ?? 0) > 0 }
}
