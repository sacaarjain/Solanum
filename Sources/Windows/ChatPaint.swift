import CCanvas
import Foundation

// Drawing for the chat view (ChatController.swift): what an item of the conversation is drawn with, laid out once and
// kept (ChatOp), and the painter that draws it. Text is measured once for each piece, size and weight, and kept: a long
// conversation measures the same words over and over, and that's what made the Mac's slow.

/// A piece of the chat as laid out, relative to where its item starts.
enum ChatOp {
    /// A line of text in the interface font (flags: 1 semibold, 2 italic).
    case text(String, UIRect, pixels: Float, flags: Int32, color: UInt32, alpha: Float)
    /// Text in the terminal's font, a cell a character, from its top left.
    case mono(String, x: Float, y: Float, color: UInt32, alpha: Float, bold: Bool)
    /// A rectangle, lit to `hoverAlpha` while the pointer's on `hover`.
    case fill(UIRect, color: UInt32, alpha: Float, radius: Float, hover: String?, hoverAlpha: Float)
    case stroke(UIRect, color: UInt32, alpha: Float, radius: Float)
    /// A message's bubble, its bottom right corner (by the edge it comes from) `corner` round; its outline dashed while
    /// there's a gap.
    case bubble(UIRect, color: UInt32, fill: Float, line: Float, radius: Float, corner: Float, dash: Float, gap: Float)
    /// A picture's tile, its edge brighter while the pointer's on `hover`.
    case picture(String, UIRect, alpha: Float, hover: String?)
    /// A glyph of the system's icon font.
    case icon(UInt16, UIRect, pixels: Float, color: UInt32, alpha: Float)
    /// An agent's mark, as on its tab.
    case mark(AgentKind, UIRect, alpha: Float)
    /// A button: its words, and what it does by its id (see ChatController.perform).
    case button(String, id: String, UIRect, style: ChatButtonStyle)
    /// Words that do something, brighter under the pointer.
    case link(String, id: String, UIRect, pixels: Float)
    /// Somewhere a click does something, by its id.
    case hit(String, UIRect)
    /// A worker's name on a pill in its color, with a square of it: `tag` opens a block of the Lead's, else it heads a card;
    /// `gone`, the worker's left the project.
    case chip(String, UInt32, UIRect, tag: Bool, gone: Bool)
    /// "Image #N" on a picture's foot (`UIRect` is the picture's tile), to match it with the "[Image #N]" in the text.
    case imageTag(Int, UIRect)
    /// Something that can be copied, with a Copy button under the pointer (ChatCopies.swift).
    case copyable(ChatCopyable, UIRect)
    /// What follows drawn only within `UIRect` (a row of pictures scrolled sideways), until a `clip(nil)`.
    case clip(UIRect?)
}

extension ChatOp {
    /// The same, over by (dx, dy).
    func moved(_ dx: Float, _ dy: Float) -> ChatOp {
        func m(_ r: UIRect) -> UIRect { UIRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height) }
        switch self {
        case let .text(t, r, px, f, c, a): return .text(t, m(r), pixels: px, flags: f, color: c, alpha: a)
        case let .mono(t, x, y, c, a, bold): return .mono(t, x: x + dx, y: y + dy, color: c, alpha: a, bold: bold)
        case let .fill(r, c, a, rad, id, ha): return .fill(m(r), color: c, alpha: a, radius: rad, hover: id, hoverAlpha: ha)
        case let .stroke(r, c, a, rad): return .stroke(m(r), color: c, alpha: a, radius: rad)
        case let .bubble(r, c, fill, line, rad, corner, dash, gap): return .bubble(m(r), color: c, fill: fill, line: line, radius: rad, corner: corner, dash: dash, gap: gap)
        case let .picture(p, r, a, id): return .picture(p, m(r), alpha: a, hover: id)
        case let .icon(g, r, px, c, a): return .icon(g, m(r), pixels: px, color: c, alpha: a)
        case let .mark(kind, r, a): return .mark(kind, m(r), alpha: a)
        case let .button(t, id, r, style): return .button(t, id: id, m(r), style: style)
        case let .link(t, id, r, px): return .link(t, id: id, m(r), pixels: px)
        case let .hit(id, r): return .hit(id, m(r))
        case let .chip(n, rgb, r, tag, gone): return .chip(n, rgb, m(r), tag: tag, gone: gone)
        case let .imageTag(n, r): return .imageTag(n, m(r))
        case let .copyable(what, r): return .copyable(what, m(r))
        case let .clip(r): return .clip(r.map(m))
        }
    }
}

enum ChatButtonStyle { case primary, secondary, plain, danger }

/// The chat's colors and sizes, as the Mac's ChatCanvas has them.
enum ChatLook {
    /// Claude's orange, for its mark and the busy line.
    static let claude: UInt32 = 0xE8875A
    static let yellow: UInt32 = 0xFFD60A
    static let blue: UInt32 = 0x0A84FF
    static let indent: Float = 26
    static let body: Float = 14
    static let small: Float = 12.5
    static let lineHeight: Float = 1.5
    static var fg: UInt32 { TerminalPalette.foreground }
    static var dim: UInt32 { TerminalPalette.mix(TerminalPalette.foreground, TerminalPalette.background, 0.55) }
    static var green: UInt32 { TerminalPalette.isDark ? 0x30D158 : 0x248A3D }
    static var red: UInt32 { TerminalPalette.isDark ? 0xFF453A : 0xD70015 }
}

/// Draws the chat's ops on a canvas, at a scale, and keeps what it has measured.
struct ChatPaint {
    let canvas: Canvas
    let s: Float
    /// Draws a picture's tile (the chat's, which keeps the pictures it has loaded).
    var picture: (_ path: String, _ r: UIRect, _ lit: Bool) -> Void = { _, _, _ in }

    private struct Key: Hashable { let text: String; let pixels: Float; let flags: Int32 }
    nonisolated(unsafe) private static var widths: [Key: Float] = [:]

    /// How wide text is drawn at `pixels` (already scaled).
    func width(_ text: String, pixels: Float, flags: Int32 = 0) -> Float {
        let key = Key(text: text, pixels: pixels, flags: flags)
        if let w = Self.widths[key] { return w }
        let units = Array(text.utf16)
        let w = units.isEmpty ? 0 : sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels, flags)
        if Self.widths.count > 60_000 { Self.widths = [:] }
        Self.widths[key] = w
        return w
    }

    var cellWidth: Float { canvas.metrics.cellWidth }
    var cellHeight: Float { canvas.metrics.cellHeight }

    func label(_ text: String, _ r: UIRect, pixels: Float, flags: Int32 = 0, color: UInt32, alpha: Float = 1) {
        let units = Array(text.utf16)
        guard !units.isEmpty else { return }
        sol_canvas_draw_label(canvas.raw, r.x, r.y, r.width, r.height, units, Int32(units.count), pixels, flags, color, alpha)
    }

    func fill(_ r: UIRect, _ color: UInt32, _ alpha: Float, radius: Float = 0) {
        guard r.width > 0, r.height > 0 else { return }
        if radius > 0 { sol_canvas_fill_rounded(canvas.raw, r.x, r.y, r.width, r.height, radius, color, alpha) }
        else { sol_canvas_fill_rect(canvas.raw, r.x, r.y, r.width, r.height, color, alpha) }
    }

    func stroke(_ r: UIRect, _ color: UInt32, _ alpha: Float, radius: Float, thickness: Float = 1) {
        sol_canvas_stroke_rounded(canvas.raw, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, radius, color, alpha, max(1, thickness))
    }

    func icon(_ glyph: UInt16, _ r: UIRect, pixels: Float, color: UInt32, alpha: Float = 1) {
        sol_canvas_draw_icon(canvas.raw, r.x, r.y, r.width, r.height, glyph, pixels, color, alpha)
    }

    /// Terminal-font text from its top left, a cell a character.
    func mono(_ text: String, x: Float, y: Float, color: UInt32, bold: Bool = false) {
        var scalars = text.replacingOccurrences(of: "\t", with: "    ").unicodeScalars.map(\.value)
        guard !scalars.isEmpty else { return }
        var widths = [UInt8](repeating: 1, count: scalars.count)
        sol_canvas_draw_cells(canvas.raw, x, y, &scalars, &widths, Int32(scalars.count), color, bold ? Int32(SOL_STYLE_BOLD) : 0)
    }

    /// A button's look: filled in the accent for the main one, else a faint well.
    func button(_ title: String, _ r: UIRect, style: ChatButtonStyle, hovered: Bool) {
        let fg = ChatLook.fg, radius = 7 * s
        switch style {
        case .primary:
            fill(r, TerminalPalette.accent, hovered ? 0.85 : 1, radius: radius)
        case .secondary:
            fill(r, fg, hovered ? 0.14 : 0.07, radius: radius)
            stroke(r, fg, 0.12, radius: radius)
        case .plain:
            fill(r, fg, hovered ? 0.1 : 0, radius: radius)
        case .danger:
            fill(r, ChatLook.red, hovered ? 0.85 : 0.75, radius: radius)
        }
        let ink: UInt32 = style == .primary ? (TerminalPalette.chatLuminance(TerminalPalette.accent) > 0.55 ? 0x000000 : 0xFFFFFF)
            : style == .danger ? 0xFFFFFF : fg
        let w = width(title, pixels: 12.5 * s, flags: 1)
        label(title, UIRect(x: r.x + (r.width - w) / 2, y: r.y, width: w + 2, height: r.height), pixels: 12.5 * s, flags: 1, color: ink)
    }

    /// "Image #N" at a picture's foot, as the Mac's ChatCanvas.drawImageTag: white on a dark pill, so the picture can be
    /// matched with the "[Image #N]" in the text. Left off a picture too small to hold it.
    func imageTag(_ n: Int, in r: UIRect) {
        let words = "Image #\(n)", px = 10.5 * s
        let tw = width(words, pixels: px, flags: 1)
        guard r.width >= tw + 20 * s, r.height >= 30 * s else { return }
        let pill = UIRect(x: r.x + 6 * s, y: r.maxY - 24 * s, width: tw + 12 * s, height: 18 * s)
        fill(pill, 0x000000, 0.62, radius: 6 * s)
        label(words, UIRect(x: pill.x + 6 * s, y: pill.y, width: tw + 2, height: pill.height), pixels: px, flags: 1, color: 0xFFFFFF, alpha: 0.92)
    }

    /// A name chip's sizes: one that opens a block fits in its line of text; a card's is a little larger.
    static func chipHeight(tag: Bool) -> Float { tag ? 20 : 23 }
    private static func chipPixels(tag: Bool) -> Float { tag ? 12.5 : 13 }
    private static func chipPad(tag: Bool) -> Float { tag ? 7 : 8 }

    func chipWidth(_ name: String, tag: Bool) -> Float {
        width(name, pixels: Self.chipPixels(tag: tag) * s, flags: 1).rounded(.up) + (Self.chipPad(tag: tag) * 2 + 16) * s
    }

    /// Where a chip's name is in it, and its size.
    func chipText(_ r: UIRect, tag: Bool) -> (rect: UIRect, pixels: Float) {
        let pad = Self.chipPad(tag: tag) * s
        return (UIRect(x: r.x + pad + 14 * s, y: r.y, width: r.width - pad * 2 - 15 * s, height: r.height), Self.chipPixels(tag: tag) * s)
    }

    /// `gone`: its worker's left the project, so it's gray, with its square only an outline and its name faded.
    func chip(_ name: String, _ rgb: UInt32, _ r: UIRect, tag: Bool, gone: Bool) {
        let square = UIRect(x: r.x + Self.chipPad(tag: tag) * s, y: r.y + (r.height - 8 * s) / 2, width: 8 * s, height: 8 * s)
        if gone {
            fill(r, ChatLook.fg, 0.07, radius: r.height / 2)
            let line = 1.5 * s, inset = line / 2
            sol_canvas_stroke_rounded(canvas.raw, square.x + inset, square.y + inset, square.width - line, square.height - line, 2.5 * s - inset, rgb, WorkerTint.faded, line)
        } else {
            fill(r, rgb, 0.26, radius: r.height / 2)
            fill(square, rgb, 1, radius: 2.5 * s)
        }
        let t = chipText(r, tag: tag)
        label(name, t.rect, pixels: t.pixels, flags: 1, color: WorkerTint.text(rgb), alpha: gone ? WorkerTint.faded : 1)
    }

    /// Ops moved by (dx, dy) and drawn; `hover` is the id under the pointer.
    func draw(_ ops: [ChatOp], dx: Float, dy: Float, hover: String?, clip: UIRect) {
        for op in ops {
            switch op {
            case let .text(t, r, pixels, flags, color, alpha):
                guard r.y + dy < clip.maxY, r.maxY + dy > clip.y else { continue }
                label(t, UIRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height), pixels: pixels, flags: flags, color: color, alpha: alpha)
            case let .mono(t, x, y, color, alpha, bold):
                guard y + dy < clip.maxY, y + dy + cellHeight > clip.y else { continue }
                if alpha < 1 { sol_canvas_push_opacity(canvas.raw, alpha) }
                mono(t, x: x + dx, y: y + dy, color: color, bold: bold)
                if alpha < 1 { sol_canvas_pop_opacity(canvas.raw) }
            case let .fill(r, color, alpha, radius, id, hoverAlpha):
                guard r.y + dy < clip.maxY, r.maxY + dy > clip.y else { continue }
                fill(UIRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height), color, id != nil && id == hover ? hoverAlpha : alpha, radius: radius)
            case let .stroke(r, color, alpha, radius):
                guard r.y + dy < clip.maxY, r.maxY + dy > clip.y else { continue }
                stroke(UIRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height), color, alpha, radius: radius)
            case let .bubble(r, color, fill, line, radius, corner, dash, gap):
                guard r.y + dy < clip.maxY, r.maxY + dy > clip.y else { continue }
                sol_canvas_bubble(canvas.raw, r.x + dx + 0.5, r.y + dy + 0.5, r.width - 1, r.height - 1, radius, corner, color, fill, color, line,
                                  gap > 0 ? max(1, s * 0.75) : 1, dash, gap)
            case let .picture(path, r, alpha, id):
                guard r.y + dy < clip.maxY, r.maxY + dy > clip.y else { continue }
                if alpha < 1 { sol_canvas_push_opacity(canvas.raw, alpha) }
                picture(path, UIRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height), id != nil && id == hover)
                if alpha < 1 { sol_canvas_pop_opacity(canvas.raw) }
            case let .icon(g, r, pixels, color, alpha):
                guard r.y + dy < clip.maxY, r.maxY + dy > clip.y else { continue }
                icon(g, UIRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height), pixels: pixels, color: color, alpha: alpha)
            case let .mark(kind, r, alpha):
                guard r.y + dy < clip.maxY, r.maxY + dy > clip.y else { continue }
                AgentMarks.draw(kind, on: canvas, in: UIRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height), scale: s, alpha: alpha)
            case let .button(t, id, r, style):
                guard r.y + dy < clip.maxY, r.maxY + dy > clip.y else { continue }
                button(t, UIRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height), style: style, hovered: hover == id)
            case let .link(t, id, r, pixels):
                guard r.y + dy < clip.maxY, r.maxY + dy > clip.y else { continue }
                label(t, UIRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height), pixels: pixels,
                      // The question card's "answer in the terminal" is dim, as the Mac's, and so is a line for what's left
                      // out of a filtered chat; the others in the accent.
                      color: hover == id ? ChatLook.fg : id == "terminal" || id.hasPrefix(ChatController.othersID) ? ChatLook.dim : TerminalPalette.accent)
            case let .chip(name, rgb, r, tag, gone):
                guard r.y + dy < clip.maxY, r.maxY + dy > clip.y else { continue }
                chip(name, rgb, UIRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height), tag: tag, gone: gone)
            case let .imageTag(n, r):
                guard r.y + dy < clip.maxY, r.maxY + dy > clip.y else { continue }
                imageTag(n, in: UIRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height))
            case let .clip(r):
                if let r { sol_canvas_push_clip(canvas.raw, r.x + dx, r.y + dy, r.width, r.height) } else { sol_canvas_pop_clip(canvas.raw) }
            case .hit, .copyable:
                continue
            }
        }
    }
}

extension TerminalPalette {
    /// How light a color is, 0 to 1.
    static func chatLuminance(_ c: UInt32) -> Float {
        let r = Float((c >> 16) & 0xFF) / 255, g = Float((c >> 8) & 0xFF) / 255, b = Float(c & 0xFF) / 255
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
}
