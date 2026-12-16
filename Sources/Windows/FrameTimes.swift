import CCanvas
import Foundation

/// How long each piece of a frame takes to draw, for the window test's PERF lines (PerfWindowTest). Off, a piece is only
/// drawn. On, what it asked Direct2D for is drawn before the next begins, so its time is its own.
enum FrameTimes {
    static var on = false
    /// Milliseconds on the clock in all, by piece, in the order they first came.
    private(set) static var pieces: [(name: String, ms: Double)] = []

    static func start() {
        pieces = []
        on = true
    }

    @discardableResult
    static func piece<T>(_ name: String, on canvas: Canvas? = nil, _ draw: () -> T) -> T {
        guard on else { return draw() }
        let start = DispatchTime.now().uptimeNanoseconds
        let out = draw()
        if let canvas { sol_canvas_flush(canvas.raw) }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        if let i = pieces.firstIndex(where: { $0.name == name }) { pieces[i].ms += ms } else { pieces.append((name, ms)) }
        return out
    }
}
