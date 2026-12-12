import CCanvas
import Foundation

// Solanum's flower in outline (in the theme's accent), turning clockwise and breathing by the chat's busy line while
// Claude works, as on the Mac: about a turn every 3 seconds, growing and shrinking a little as it goes. The shape is
// SolanumArt.drawOutline's there.

enum ChatSpinner {
    /// The flower's edge, unturned, from its center with a radius of 1 (y up): broad lobes narrowing to pointed tips.
    private static let petals: [(x: Double, y: Double)] = (0..<120).map { i in
        let step = 2 * Double.pi / 5, a = Double(i) / 120 * 2 * .pi
        let d = a.truncatingRemainder(dividingBy: step), t = abs(d - step / 2) / (step / 2)  // 1 at a tip, 0 in a notch
        let r = 0.42 + 0.48 * pow(sin(t * .pi / 2), 0.9) + pow(t, 14) * 0.1
        return (cos(a + .pi / 2) * r, sin(a + .pi / 2) * r)
    }
    /// The cone at its middle, leaning as the full flower's does.
    private static let cone: [(x: Double, y: Double)] = {
        let len = 0.5, w = 0.3
        func curve(_ p0: (Double, Double), _ p1: (Double, Double), _ p2: (Double, Double), _ p3: (Double, Double)) -> [(x: Double, y: Double)] {
            (0..<12).map { i in
                let t = Double(i) / 12, u = 1 - t
                let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                func mix(_ v0: Double, _ v1: Double, _ v2: Double, _ v3: Double) -> Double {
                    let start = a * v0 + b * v1, end = c * v2 + d * v3
                    return start + end
                }
                return (x: mix(p0.0, p1.0, p2.0, p3.0), y: mix(p0.1, p1.1, p2.1, p3.1))
            }
        }
        let back = (-len * 0.18, 0.0), tip = (len, 0.0)
        let outline = curve(back, (-len * 0.18, w * 0.75), (len * 0.55, w * 0.55), tip) + curve(tip, (len * 0.55, -w * 0.55), (-len * 0.18, -w * 0.75), back)
        let co = cos(-0.35), si = sin(-0.35)
        return outline.map { p in
            let x = co * p.x - si * p.y, y = si * p.x + co * p.y
            return (x: x, y: y)
        }
    }()

    /// For tests: the moment to draw, so two redraws show the same flower.
    static var timeForTest: Double?

    static func draw(on canvas: Canvas, in r: UIRect, scale s: Float, time t: Double = timeForTest ?? Date().timeIntervalSinceReferenceDate) {
        let turn = -(t * 2.1).truncatingRemainder(dividingBy: 2 * .pi), co = cos(turn), si = sin(turn)
        let breathe = Float(0.82 + 0.18 * (0.5 + 0.5 * sin(t * 3.2))), width = 1.3 * s
        let size = (min(r.width, r.height) - 4 * s) * breathe, radius = size / 2 - width / 2
        let cx = r.x + r.width / 2, cy = r.y + r.height / 2
        func line(_ points: [(x: Double, y: Double)], closed: Bool) {
            // Turned, and flipped to run down the screen.
            var xy: [Float] = []
            for p in points {
                let x = p.x * co - p.y * si, y = p.x * si + p.y * co
                xy.append(cx + Float(x) * radius)
                xy.append(cy - Float(y) * radius)
            }
            sol_canvas_stroke_polyline(canvas.raw, xy, Int32(points.count), closed ? 1 : 0, TerminalPalette.accent, 1, width)
        }
        line(petals, closed: true)
        // A midrib into each lobe.
        for k in 0..<5 {
            let a = Double.pi / 2 + Double(k) * 2 * .pi / 5
            line([(cos(a) * 0.34, sin(a) * 0.34), (cos(a) * 0.66, sin(a) * 0.66)], closed: false)
        }
        line(cone, closed: true)
    }
}
