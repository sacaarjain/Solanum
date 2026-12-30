import Foundation

// Claude Code paints a fixed grey behind each prompt you've sent, which ignores the theme. Solanum finds those rows and
// draws them its own way instead: in the theme's colors, with a border, as the boxes around code. Shared by the Mac
// and Windows; each draws the box its own way.

enum PromptBands {
    /// Lines `first`...`last`, absolute, painted behind one prompt, and the background they're painted with (packed, as
    /// cells keep it).
    struct Band: Equatable {
        let first: Int
        let last: Int
        let bg: UInt32

        // Codex reverses the message text when picking an earlier prompt to edit.
        // A single reversed word inside a normal message keeps its own styling.
        func selectedForEdit(_ line: (Int) -> Line?) -> Bool {
            for a in first...last {
                guard let row = line(a) else { continue }
                for cell in row.cells where !ImageTokens.isSpace(cell.ch) && cell.ch != 0x203A {
                    return cell.flags.contains(.inverse) && row.cells.allSatisfy {
                        ImageTokens.isSpace($0.ch) || $0.ch == 0x203A || $0.flags.contains(.inverse)
                    }
                }
            }
            return false
        }
    }

    // Read the whole live screen even if the viewport clips the options or
    // the key hints. Only the last › above the hints belongs to this menu.
    static func codexMenuRow(in range: Range<Int>, line: (Int) -> Line?) -> Int? {
        let footer = CodexScreen.menuFooter(in: range) {
            guard let row = line($0), !row.isBlank else { return "" }
            return row.text()
        }
        for a in (range.lowerBound..<(footer ?? range.upperBound)).reversed() {
            guard let row = line(a), let i = row.cells.prefix(2).firstIndex(where: { $0.ch != 0 && $0.ch != 32 }),
                  row.cells[i].ch == 0x203A else { continue }
            if footer != nil { return a }

            // During a partial repaint the hints may not have arrived yet.
            // Look for another shaded option. A reply on the default background
            // or a list inside a single prompt doesn't qualify.
            guard row.cells[i].bg != 0, i + 2 < row.cells.count, (48...57).contains(row.cells[i + 2].ch),
                  ChatAsk.optionNumber(row.text(from: i)) != nil else { return nil }
            for index in [a - 1, a + 1] where range.contains(index) {
                guard let other = line(index), let bg = other.cells.first?.bg, bg != 0, bg != row.cells[i].bg else { continue }
                let label = other.text().trimmingCharacters(in: .whitespaces)
                if label.first?.isNumber == true, ChatAsk.optionNumber(label) != nil { return a }
            }
            return nil
        }
        return nil
    }

    /// The prompts in lines `from`...`through`: runs of lines whose every cell has the same background, one that isn't
    /// the default, starting at a line that begins "❯ " (or "> ") at its left edge. A prompt right under another starts
    /// its own. A prompt's later lines are indented, so one of them starting ">" (pasted npm output, a quote) stays in
    /// the prompt it's part of.
    static func find(_ line: (Int) -> Line?, from first: Int, through last: Int, codex: Bool = false, screen: Range<Int>? = nil) -> [Band] {
        func uniform(_ l: Line) -> UInt32? {
            guard let bg = l.cells.first?.bg, bg >> 24 != 0, l.cells.allSatisfy({ $0.bg == bg }) else { return nil }
            return bg
        }
        func startsPrompt(_ l: Line) -> Bool {
            guard let i = l.cells.firstIndex(where: { $0.ch != 0 && $0.ch != 0x20 }), i < 2 else { return false }
            let c = l.cells[i].ch, next = i + 1 < l.cells.count ? l.cells[i + 1].ch : 0
            return (codex ? c == 0x203A : (c == 0x276F || c == 0x3E)) && (next == 0 || next == 0x20 || next == 0xA0)
        }
        var out: [Band] = []
        var run: (start: Int, bg: UInt32)?
        guard first <= last else { return [] }
        let menuRow = codex ? codexMenuRow(in: screen ?? first..<(last + 1), line: line) : nil
        for a in first...(last + 1) {
            let l = a <= last ? line(a) : nil
            let bg = a == menuRow ? nil : l.flatMap(uniform)
            let prompt = l.map(startsPrompt) ?? false
            if let r = run, bg != r.bg || prompt {
                out.append(Band(first: r.start, last: a - 1, bg: r.bg))
                run = nil
            }
            if run == nil, let bg, prompt {
                // Codex pads the composer with a blank row above and below its text.
                let padded = codex && a > first && a - 1 > (out.last?.last ?? Int.min)
                    && line(a - 1).map { row in
                        uniform(row) == bg && row.cells.allSatisfy { $0.ch == 0 || $0.ch == 32 }
                    } == true
                run = (padded ? a - 1 : a, bg)
            }
        }
        return out
    }
}

extension Terminal {
    func promptBands(from top: Int, through bottom: Int, codex: Bool) -> [PromptBands.Band] {
        PromptBands.find(line(abs:), from: max(firstAbs, top - 40), through: bottom,
                         codex: codex, screen: screenTopAbs..<(lastAbs + 1))
    }
}
