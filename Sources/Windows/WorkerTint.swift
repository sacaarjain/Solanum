import Foundation

// A worker's own color (WorkerColors) as it's drawn: in the Lead's chat and on the Agents side.

enum WorkerTint {
    /// The color as text: lighter on a dark theme, darker on a light one, so it reads.
    static func text(_ rgb: UInt32) -> UInt32 { TerminalPalette.mix(TerminalPalette.isDark ? 0xFFFFFF : 0x000000, rgb, 0.45) }
}
