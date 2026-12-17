import Foundation

// A worker's own color (WorkerColors) as it's drawn: in the Lead's chat and on the Agents side.

enum WorkerTint {
    /// The color as text: lighter on a dark theme, darker on a light one, so it reads.
    static func text(_ rgb: UInt32) -> UInt32 { TerminalPalette.mix(TerminalPalette.isDark ? 0xFFFFFF : 0x000000, rgb, 0.45) }
    /// How much of its color is left in the chip of a worker that's left the project.
    static let faded: Float = 0.6
}

/// What a piece of the chat needs to know of the workers to be drawn: the names to color, and whose it is while it names
/// nobody (ChatWorkerReader's `turns`).
struct ChatWorkerLook {
    var names = WorkerNames([])
    var colors: [String: Int] = [:]
    /// Those no longer in the project: their chips are faded.
    var gone: [String: WorkerGone] = [:]
    var turn: String?
    /// The one worker the chat shows (its name isn't something to click then), and the one a message is drawn only for: just
    /// the blocks about it.
    var focus: String?
    var only: String?
    /// How much of their colors is left, in a message still on its way.
    var shade: Float = 1

    func rgb(_ name: String) -> UInt32? { colors[name].map { shade < 1 ? TerminalPalette.mix(WorkerColors.rgb($0), TerminalPalette.background, shade) : WorkerColors.rgb($0) } }
    /// The name's color as text; the chat's own for a name without one.
    func ink(_ name: String) -> UInt32 { rgb(name).map { WorkerTint.text($0) } ?? ChatLook.fg }
}

/// A message's text read for drawing: its Markdown blocks, and whose each is and the names in it.
struct ChatBlocks {
    let blocks: [MarkdownDoc.Block]
    /// One for each block; empty when none of the names is anywhere in it (most messages): all of it is its turn's.
    let whose: [WorkerBlocks.Block]
    /// Its quotes, by block: their own lines, and what's in one that's more than words (a list, code, paragraphs), drawn as
    /// it'd be anywhere.
    let quotes: [Int: (lines: [String], inside: [ChatBlocks])]
    /// Which blocks show when it's drawn only for one worker (empty: all of them), and how many are left out.
    let shows: [Bool]
    let left: Int

    init(_ text: String, _ look: ChatWorkerLook?) {
        var quoted: [[String]] = []
        var list = MarkdownDoc.parse(text, quotes: &quoted), found: [Int: (lines: [String], inside: [ChatBlocks])] = [:]
        if !quoted.isEmpty {
            var rest = quoted[...]
            for (i, b) in list.enumerated() {
                guard case .quote = b, let lines = rest.popFirst() else { continue }
                // Its lines stay as they're broken.
                list[i] = .quote(MarkdownDoc.inline(lines.joined(separator: "\n")))
                found[i] = (lines, MarkdownDoc.isPlain(lines) ? [] : [ChatBlocks(lines.joined(separator: "\n"), nil)])
            }
        }
        blocks = list
        quotes = found
        if let look, look.only != nil || look.names.maybe(in: text) {
            var w = WorkerBlocks(names: look.names, turn: look.turn)
            whose = blocks.map { w.next($0) }
        } else {
            whose = []
        }
        if let only = look?.only {
            let parts = ChatFocus.parts(blocks, whose: whose, on: only)
            (shows, left) = (parts.shows, parts.left)
        } else {
            (shows, left) = ([], 0)
        }
    }
}

/// A stretch of a piece of the chat, from its top, and whose it is (nil: nobody's, or several workers'): the line at the
/// chat's left edge goes beside it.
struct ChatThread: Equatable {
    var worker: String?
    var y: Float
    var maxY: Float
}

/// A run of text as the chat draws it: a Markdown span, or part of one when it names a worker.
struct ChatSpan {
    var text: String
    var style: MarkdownDoc.Span.Style
    /// A worker's name, in its color (and semibold).
    var ink: UInt32?
    /// That name, when a click on it goes to the worker.
    var name: String?
    /// Cut from the same span as the run before it: what isn't a space apart stays on its line ("fix-login,").
    var joins = false
    /// The names in inline code, by character: its box stays one.
    var inks: [(range: Range<Int>, ink: UInt32, name: String?)] = []
}
