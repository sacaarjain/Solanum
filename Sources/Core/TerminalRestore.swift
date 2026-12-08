import Foundation

extension Terminal {
    /// The primary buffer as text with SGR styling, minus the idle prompt at the bottom (the new shell
    /// prints its own). Soft-wrapped lines are joined so they reflow at the restored width. The commands in it carry
    /// their shell-integration marks (OSC 133), so fed back in they're commands again, to click, copy and step through;
    /// each says how long it ran (`solanum-took`), which also tells the terminal it isn't a command finishing now.
    func restorableText(maxLines: Int) -> String {
        var lines = (0..<scrollback.count).map { scrollback[$0] } + (usingAlt ? primaryScreen : screen)
        if !usingAlt, let b = currentBlock, b.state == .prompt {
            lines = Array(lines.prefix(max(0, b.promptLine - dropped)))
        }
        while let l = lines.last, l.isBlank { lines.removeLast() }
        let firstLine = dropped + max(0, lines.count - maxLines)
        let marks = restoreMarks(from: firstLine, to: dropped + lines.count - 1)
        var out = ""
        var style: (UInt32, UInt32, CellFlags) = (0, 0, [])
        for (i, l) in lines.suffix(maxLines).enumerated() {
            let abs = firstLine + i
            out += marks.before[abs] ?? ""
            var inLine = (marks.inLine[abs] ?? []).sorted { $0.col < $1.col }
            let end = l.wrapped ? l.cells.count : l.trimmedLength
            for x in 0..<end where l.cells[x].width != 0 {
                while let m = inLine.first, m.col <= x { out += m.mark; inLine.removeFirst() }
                let c = l.cells[x]
                if (c.fg, c.bg, c.flags) != style {
                    style = (c.fg, c.bg, c.flags)
                    out += Terminal.sgr(c)
                }
                out += l.string(at: x)
            }
            // A mark past the line's text (an empty command after a prompt ending in a space) keeps its column.
            var col = end
            for m in inLine {
                if m.col > col { out += String(repeating: " ", count: m.col - col); col = m.col }
                out += m.mark
            }
            if !l.wrapped {
                if style != (0, 0, []) { out += "\u{1b}[0m"; style = (0, 0, []) }
                out += "\r\n"
            }
        }
        if style != (0, 0, []) { out += "\u{1b}[0m" }
        return out + marks.after
    }

    /// The OSC 133 marks for the commands between those lines: what goes before a line, at a column in one, and after
    /// the last. A command whose prompt is before `from` is left out; one still running ends unknown (no exit code).
    private func restoreMarks(from: Int, to: Int) -> (before: [Int: String], inLine: [Int: [(col: Int, mark: String)]], after: String) {
        var before: [Int: String] = [:]
        var inLine: [Int: [(col: Int, mark: String)]] = [:]
        var after = ""
        func put(_ mark: String, before line: Int) {
            if line > to { after += mark } else { before[line, default: ""] += mark }
        }
        for b in blocks where b.state != .prompt && !b.onHost && b.promptLine >= from && b.promptLine <= to {
            put("\u{1b}]133;A\u{07}", before: b.promptLine)
            if let c = b.commandLine, c <= to { inLine[c, default: []].append((b.commandCol, "\u{1b}]133;B\u{07}")) }
            for (l, col) in b.continuationCols where l <= to { inLine[l, default: []].append((col, "\u{1b}]133;B\u{07}")) }
            put("\u{1b}]133;C\u{07}", before: b.outputLine ?? b.promptLine + 1)
            let took = String(format: "%.3f", b.duration ?? 0)
            let code = b.state == .finished ? b.exitCode.map(String.init) ?? "" : ""
            let end = b.state == .finished ? (b.endLine ?? b.promptLine) + 1 : to + 1
            put("\u{1b}]133;D;\(code);solanum-took=\(took)\u{07}", before: max(end, b.outputLine ?? b.promptLine + 1))
        }
        return (before, inLine, after)
    }

    private static func sgr(_ c: Cell) -> String {
        var p = ["0"]
        let f = c.flags
        if f.contains(.bold) { p.append("1") }
        if f.contains(.dim) { p.append("2") }
        if f.contains(.italic) { p.append("3") }
        if !f.intersection(CellFlags.anyUnderline).isEmpty { p.append("4") }
        if f.contains(.inverse) { p.append("7") }
        if f.contains(.invisible) { p.append("8") }
        if f.contains(.strike) { p.append("9") }
        for (v, base) in [(c.fg, 38), (c.bg, 48)] {
            switch v >> 24 {
            case 1: p.append("\(base);5;\(v & 0xFF)")
            case 2: p.append("\(base);2;\((v >> 16) & 0xFF);\((v >> 8) & 0xFF);\(v & 0xFF)")
            default: break
            }
        }
        return "\u{1b}[" + p.joined(separator: ";") + "m"
    }
}
