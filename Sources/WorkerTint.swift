import AppKit

// A worker's own color (WorkerColors) as it's drawn: in the Lead's chat and on the Agents side.

enum WorkerTint {
    /// The line beside what's about a worker.
    static let lineWidth: CGFloat = 3

    private static let all: [NSColor] = WorkerColors.all.map { v in
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    static func color(_ index: Int) -> NSColor { all[((index % all.count) + all.count) % all.count] }

    /// A worker's that's left the project.
    static func faded(_ c: NSColor) -> NSColor { c.withAlphaComponent(0.6) }

    /// The color as text: lighter on a dark theme, darker on a light one, so it reads.
    static func text(_ c: NSColor, _ th: Theme) -> NSColor { c.mix(th.isDark ? .white : .black, 0.45) }
}
