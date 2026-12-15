import Foundation

// Extensions' icons as data, shared by the Mac and Windows so both draw the same one: a rounded tile shading from one
// color at its top to another at its foot, with a glyph of white strokes on it. The Mac's drawing of Web Pages'
// (WebPagesExtension.drawIcon) is where these numbers come from; Windows draws them with Direct2D
// (ExtensionIconPaint in ExtensionsPanel.swift).

/// How an extension's icon looks, in a square `1` on a side (scale by the size it's drawn at).
struct ExtensionIcon: Hashable {
    /// One stroke of the glyph.
    enum Stroke: Hashable {
        /// An ellipse in the rectangle from (x, y), `width` by `height`.
        case ellipse(x: Double, y: Double, width: Double, height: Double)
        /// A straight line.
        case line(x0: Double, y0: Double, x1: Double, y1: Double)
    }

    /// The tile's color at its top and at its foot (0xRRGGBB).
    let top: UInt32
    let bottom: UInt32
    /// The tile's corner radius, as a share of its width.
    let corner: Double
    /// The glyph, drawn in white at `glyphAlpha`, its lines `lineWidth` wide (at least `minLineWidth` points).
    let strokes: [Stroke]
    let lineWidth: Double
    let minLineWidth: Double
    let glyphAlpha: Double

    /// The glyph as SVG path data in a square `size` on a side (for Direct2D's path geometry, which takes SVG's
    /// commands): each ellipse as two half arcs, each line as a move and a line.
    func svgPath(size: Double = 100) -> String {
        func n(_ v: Double) -> String {
            let r = (v * size * 1000).rounded() / 1000
            return r == r.rounded() ? String(Int(r)) : String(r)
        }
        return strokes.map { s -> String in
            switch s {
            case let .ellipse(x, y, w, h):
                let rx = n(w / 2), ry = n(h / 2), cy = n(y + h / 2), l = n(x), r = n(x + w)
                return "M\(l) \(cy)A\(rx) \(ry) 0 1 1 \(r) \(cy)A\(rx) \(ry) 0 1 1 \(l) \(cy)Z"
            case let .line(x0, y0, x1, y1):
                return "M\(n(x0)) \(n(y0))L\(n(x1)) \(n(y1))"
            }
        }.joined(separator: " ")
    }
}

enum ExtensionIcons {
    /// Web Pages: a globe (its outline, a meridian, the equator, the axis and two parallels) on a blue tile.
    static let webPages: ExtensionIcon = {
        // The globe fills 64% of the tile, centered.
        let s = 0.64, g = (1 - s) / 2, mid = 0.5
        var strokes: [ExtensionIcon.Stroke] = [
            .ellipse(x: g, y: g, width: s, height: s),
            .ellipse(x: g + s * 0.27, y: g, width: s * 0.46, height: s),
            .line(x0: g, y0: mid, x1: g + s, y1: mid),
            .line(x0: mid, y0: g, x1: mid, y1: g + s),
        ]
        for f in [0.22, 0.78] {
            let y = g + s * f, half = s * 0.42
            strokes.append(.line(x0: mid - half, y0: y, x1: mid + half, y1: y))
        }
        return ExtensionIcon(top: 0x408FF5, bottom: 0x1A54C7, corner: 0.22, strokes: strokes,
                             lineWidth: 0.055, minLineWidth: 0.8, glyphAlpha: 0.95)
    }()

    /// The icon an extension (by its id) is drawn with, if it has one here.
    static func icon(for id: String) -> ExtensionIcon? {
        switch id {
        case "web-pages": return webPages
        default: return nil
        }
    }
}
