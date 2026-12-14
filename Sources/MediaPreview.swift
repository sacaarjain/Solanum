import AppKit
import AVKit
import PDFKit

/// Files the editor shows as a preview rather than as text.
enum MediaKind {
    case image, pdf, video, audio

    /// By extension; an explicit list since UTType maps e.g. `.ts` (TypeScript) to MPEG transport streams.
    init?(path: String) {
        switch (path as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "heic", "heif", "tiff", "tif", "bmp", "webp", "svg", "ico", "icns": self = .image
        case "pdf": self = .pdf
        case "mp4", "m4v", "mov": self = .video
        case "mp3", "m4a", "aac", "wav", "aiff", "aif", "flac", "caf": self = .audio
        default: return nil
        }
    }
}

/// Remote media is copied over before it's shown; larger files open as "too large".
let maxPreviewFileSize = 200 * 1024 * 1024

/// Read-only view of an image, PDF, video or audio file at a local URL.
final class MediaPreviewView: NSView {
    let kind: MediaKind
    /// Dimensions or page count and file size, for the editor header; nil if the file couldn't be opened.
    private(set) var info: String?
    private var content: NSView!
    private var player: AVPlayer?

    init(kind: MediaKind, url: URL) {
        self.kind = kind
        super.init(frame: .zero)
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map {
            ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
        }
        var details: String?
        switch kind {
        case .image:
            let zv = ImageZoomView()
            if let img = NSImage(contentsOf: url) {
                zv.image = img
                // Pixel size, not points (a 2x screenshot reports half its size in points).
                let px = img.representations.map { NSSize(width: $0.pixelsWide, height: $0.pixelsHigh) }.first { $0.width > 0 } ?? img.size
                details = "\(Int(px.width)) × \(Int(px.height))"
            }
            zv.onZoom = { [weak self] in self?.onZoom?() }
            content = zv
        case .pdf:
            let pv = PDFView()
            pv.autoScales = true
            pv.displaysPageBreaks = true
            if let doc = PDFDocument(url: url) {
                pv.document = doc
                details = doc.pageCount == 1 ? "1 page" : "\(doc.pageCount) pages"
            }
            content = pv
        case .video, .audio:
            let pv = AVPlayerView()
            pv.controlsStyle = .inline
            pv.showsFullScreenToggleButton = kind == .video
            let player = AVPlayer(url: url)
            pv.player = player
            self.player = player
            details = kind == .video ? "Video" : "Audio"
            content = pv
        }
        if details != nil { info = [details, bytes].compactMap { $0 }.joined(separator: " · ") }
        addSubview(content)
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Takes keyboard focus (Space plays and pauses the player; arrows page through a PDF).
    var focusView: NSView { (content as? ImageZoomView)?.focusView ?? content }

    /// The image's or PDF's zoom changed (the header shows it).
    var onZoom: (() -> Void)?

    /// How far an image is zoomed, as a percentage of its size (fitted, or as zoomed); nil for anything else.
    var zoomPercent: Int? { (content as? ImageZoomView).map { Int(($0.magnification * 100).rounded()) } }

    override func layout() {
        super.layout()
        content.frame = bounds
    }

    func applyTheme() {
        let bg = Config.shared.theme.background
        if let pv = content as? PDFView { pv.backgroundColor = bg }
        if let zv = content as? ImageZoomView { zv.backgroundColor = bg }
    }

    // ⌘+ ⌘− ⌘0 (View's Bigger Text, Smaller Text and Default Text Size) zoom an image or PDF while it has the focus,
    // rather than the terminal's text.
    @objc func increaseFontSize(_ sender: Any?) { zoom(by: 1) }
    @objc func decreaseFontSize(_ sender: Any?) { zoom(by: -1) }
    @objc func resetFontSize(_ sender: Any?) { zoom(by: 0) }

    private func zoom(by step: Int) {
        if let zv = content as? ImageZoomView {
            step == 0 ? zv.fit() : zv.zoom(by: step > 0 ? 1.25 : 0.8)
        } else if let pv = content as? PDFView {
            if step == 0 { pv.autoScales = true } else if step > 0 { pv.zoomIn(nil) } else { pv.zoomOut(nil) }
        }
    }

    /// Video and audio leave those to the text size, as anywhere else.
    override func responds(to aSelector: Selector!) -> Bool {
        if aSelector == #selector(increaseFontSize(_:)) || aSelector == #selector(decreaseFontSize(_:)) || aSelector == #selector(resetFontSize(_:)) {
            return kind == .image || kind == .pdf
        }
        return super.responds(to: aSelector)
    }

    /// Stop playback when the file's sub-tab is switched away from or closed.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { player?.pause() }
    }
}

/// An image on the theme's background, fitted to the view (never past its own size) until it's zoomed: a pinch, or
/// ⌘+ and ⌘−. Zoomed in past the view, it scrolls; ⌘0 fits it again.
final class ImageZoomView: NSScrollView {
    private let imageView = FocusableImageView()
    /// Following the view's size (until a zoom).
    private(set) var fitted = true
    var onZoom: (() -> Void)?
    private let margin: CGFloat = 16

    var image: NSImage? {
        get { imageView.image }
        set {
            imageView.image = newValue
            imageView.frame = NSRect(origin: .zero, size: newValue?.size ?? .zero)
            fit()
        }
    }

    init() {
        super.init(frame: .zero)
        contentView = CenteringClipView()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.animates = true
        documentView = imageView
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        borderType = .noBorder
        drawsBackground = true
        allowsMagnification = true
        minMagnification = 0.02
        maxMagnification = 32
        NotificationCenter.default.addObserver(self, selector: #selector(pinched), name: NSScrollView.didEndLiveMagnifyNotification, object: self)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// What fits it in the view, with a margin around it, but no bigger than it is.
    private var fitMagnification: CGFloat {
        let size = imageView.frame.size
        guard size.width > 0, size.height > 0, bounds.width > 2 * margin, bounds.height > 2 * margin else { return 1 }
        return min(1, (bounds.width - 2 * margin) / size.width, (bounds.height - 2 * margin) / size.height)
    }

    func fit() {
        fitted = true
        applyFit()
    }

    private func applyFit() {
        let m = max(minMagnification, fitMagnification)
        if abs(magnification - m) > 0.0001 { magnification = m }
        onZoom?()
    }

    func zoom(by factor: CGFloat) {
        guard imageView.image != nil else { return }
        fitted = false
        let center = NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        setMagnification(min(max(magnification * factor, minMagnification), maxMagnification), centeredAt: center)
        onZoom?()
    }

    @objc private func pinched() {
        fitted = false
        onZoom?()
    }

    override func layout() {
        super.layout()
        if fitted { applyFit() }
    }

    /// Takes the keyboard focus for it (so ⌘+ and ⌘− reach it).
    var focusView: NSView { imageView }
}

/// An image view that takes the keyboard focus (a plain one doesn't, unless it's editable).
private final class FocusableImageView: NSImageView {
    override var acceptsFirstResponder: Bool { true }
}

/// Keeps a document smaller than the view in its middle.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposed)
        guard let doc = documentView else { return r }
        let f = doc.frame
        if r.width > f.width { r.origin.x = f.minX - (r.width - f.width) / 2 }
        if r.height > f.height { r.origin.y = f.minY - (r.height - f.height) / 2 }
        return r
    }
}
