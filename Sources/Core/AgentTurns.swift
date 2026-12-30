import Foundation

/// One prompt → response exchange inside an AI agent session (Claude Code) running in a block.
///
/// Agents don't emit shell-integration marks per turn, so turns are read from the transcript itself:
/// Claude Code echoes each submitted prompt as a line starting with "❯" on a shaded background,
/// while its live input box uses an unshaded "❯" between two "───" rules.
struct AgentTurn {
    /// Absolute line of the "❯" prompt line; identifies the turn.
    let promptLine: Int
    /// Last line of a multi-line prompt.
    let promptEnd: Int
    /// Last line of the response (trailing blank lines trimmed).
    let end: Int
    /// 1-based position within its session.
    let index: Int

    var hasResponse: Bool { end > promptEnd }
    var responseLineCount: Int { max(0, end - promptEnd) }
}

extension Terminal {
    var atCodexPromptStart: Bool {
        guard cursorVisible, cursorX == 2, line(abs: cursorAbs)?.cells.first?.ch == 0x203A else { return false }
        if codexInputRows()?.lowerBound == cursorAbs { return true }
        // With no background color Codex draws a rule above the input instead of shaded padding.
        guard cursorAbs > screenTopAbs, let above = line(abs: cursorAbs - 1)?.cells else { return false }
        return above.prefix(min(20, cols)).allSatisfy { $0.ch == 0x2500 }
    }

    private static let promptGlyphs: Set<UInt32> = [0x276F, 0x21]  // ❯, ! (bash mode)

    var codexTranscriptMode: CodexScreen.TranscriptMode? {
        for row in screen.reversed() where !row.isBlank {
            let hint = row.text()
            if !hint.trimmingCharacters(in: .whitespaces).isEmpty { return CodexScreen.TranscriptMode.read(hint) }
        }
        return nil
    }

    // Codex leaves the composer visible under selection and scroll controls.
    // In those states Return acts on the transcript instead of submitting.
    enum CodexChatInput: Equatable {
        case ready, draft, transcript(CodexScreen.TranscriptMode), unavailable
    }

    var codexChatInput: CodexChatInput {
        if usingAlt, let mode = codexTranscriptMode { return .transcript(mode) }
        guard cursorVisible, codexInputRows() != nil,
              !CodexScreen.blocksSubmission(screen.map { $0.text() }) else { return .unavailable }
        return codexDraftText == nil ? .ready : .draft
    }

    func codexMenuRow() -> Int? {
        PromptBands.codexMenuRow(in: screenTopAbs..<(lastAbs + 1), line: line(abs:))
    }

    // Depending on the terminal's color response, Codex draws either shaded
    // padding or horizontal rules on each side of the composer.
    func codexInputRows() -> ClosedRange<Int>? {
        guard let bg = line(abs: cursorAbs)?.cells.first?.bg else { return nil }
        if bg == 0 {
            guard cursorVisible, cursorAbs > screenTopAbs, cursorAbs < lastAbs else { return nil }
            func rule(_ a: Int) -> Bool {
                guard let cells = line(abs: a)?.cells, cells.first?.ch == 0x2500 else { return false }
                return cells.prefix(min(20, cols)).allSatisfy { $0.ch == 0x2500 }
            }
            var first = cursorAbs
            while first > screenTopAbs, line(abs: first)?.cells.first?.ch != 0x203A {
                guard let ch = line(abs: first)?.cells.first?.ch, ImageTokens.isSpace(ch) else { return nil }
                first -= 1
            }
            guard first > screenTopAbs, line(abs: first)?.cells.first?.ch == 0x203A, rule(first - 1),
                  let foot = ((cursorAbs + 1)...lastAbs).first(where: rule) else { return nil }
            return first...(foot - 1)
        }
        var start = cursorAbs, end = cursorAbs
        while start > screenTopAbs, line(abs: start - 1)?.cells.first?.bg == bg { start -= 1 }
        guard start < cursorAbs, line(abs: start)?.text().isEmpty == true,
              line(abs: start + 1)?.cells.first?.ch == 0x203A else { return nil }
        while end < lastAbs, line(abs: end + 1)?.cells.first?.bg == bg { end += 1 }
        guard end > cursorAbs, line(abs: end)?.text().isEmpty == true, codexMenuRow() != start + 1 else { return nil }
        return (start + 1)...(end - 1)
    }

    // Read the whole composer, including lines below a cursor moved back
    // into the draft. A menu can leave earlier › prompts on the same screen.
    var codexDraftText: String? {
        guard cursorVisible, let rows = codexInputRows() else { return nil }
        let lines = rows.compactMap { line(abs: $0)?.text(from: 2) }
        let text = lines.joined(separator: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if cursorAbs == rows.lowerBound, cursorX == 2,
           text == CodexScreen.placeholder || (text.hasPrefix("Try \"") && text.hasSuffix("\"") && !text.contains("\n")) { return nil }
        return text
    }

    // On the alternate screen the shell block's saved coordinates belong to
    // the primary screen. Only expose the visible Codex conversation.
    var showsAgentTurns: Bool {
        !usingAlt || (currentBlock?.isAgentSession == true && codexInputRows() != nil)
    }

    /// Codex puts both a shaded foot and a blank line after a submitted prompt.
    /// Keep one gap, reserving the shaded foot for pictures when present.
    func codexExtraPadding(from lower: Int? = nil, before upper: Int? = nil) -> [ClosedRange<Int>] {
        guard let b = currentBlock, b.isAgentSession else { return [] }
        let first = max(lower ?? firstAbs, usingAlt ? 0 : max(firstAbs, b.outputLine ?? b.promptLine))
        let limit = min(upper ?? lastAbs, codexInputRows().map { $0.lowerBound - 1 } ?? lastAbs)
        guard first < limit else { return [] }
        let menu = codexMenuRow()
        var gaps: [ClosedRange<Int>] = []
        for a in first..<limit {
            guard a != menu, let marker = line(abs: a)?.cells.first, marker.ch == 0x203A, marker.bg != 0 else { continue }
            var foot = a
            while foot + 1 < limit, line(abs: foot + 1)?.cells.first?.bg == marker.bg { foot += 1 }
            guard foot > a, line(abs: foot)?.cells.allSatisfy({ ImageTokens.isSpace($0.ch) }) == true,
                  line(abs: foot + 1)?.isBlank == true,
                  !(a..<foot).contains(where: { i in line(abs: i).map { !ImageTokens.tokens($0).isEmpty } ?? false }) else { continue }
            gaps.append(foot...foot)
        }
        return gaps
    }

    /// True for a submitted-prompt line: prompt glyph in column 0 on a non-default background.
    func isAgentPromptLine(_ a: Int) -> Bool {
        guard let l = line(abs: a), l.cells.count > 1 else { return false }
        let c = l.cells[0], next = l.cells[1].ch
        guard c.bg != 0, next == 0 || next == 0x20 || next == 0xA0 else { return false }
        if c.ch == 0x203A {
            guard blockContaining(a)?.isAgentSession == true else { return false }
            return a < screenTopAbs || (a != codexMenuRow() && a != codexInputRows()?.lowerBound)
        }
        guard !usingAlt else { return false }
        return Terminal.promptGlyphs.contains(c.ch)
    }

    /// Continuation line of a shaded prompt (the shading starts in column 0).
    private func isPromptContinuation(_ a: Int, bg: UInt32) -> Bool {
        guard let l = line(abs: a), let c = l.cells.first else { return false }
        return c.bg == bg && c.ch != 0x203A && !Terminal.promptGlyphs.contains(c.ch)
    }

    /// The live input box's top rule: a long run of "─" from column 0, followed by an unshaded "❯" line.
    private func isInputBoxTop(_ a: Int) -> Bool {
        guard let l = line(abs: a), l.cells.first?.ch == 0x2500,
              let below = line(abs: a + 1), below.cells.first?.ch == 0x276F, below.cells[0].bg == 0 else { return false }
        // A long rule from column 0; Claude Code may set something at its right end ("[Image #8] HUH", a hint), which
        // doesn't make it anything else.
        let run = l.cells.prefix { $0.ch == 0x2500 }.count
        if run >= min(20, cols / 2), run == l.trimmedLength || run >= cols / 2 { return true }
        // A conversation's title set in it can take most of it ("──── Fix the login (Branch) ─"): then what says it's the
        // box is the plain rule at its foot.
        guard run >= 2 else { return false }
        for b in (a + 2)..<(a + 2 + max(rows, 2)) {
            guard let foot = line(abs: b) else { return false }
            guard foot.cells.first?.ch == 0x2500 else { continue }
            let n = foot.cells.prefix { $0.ch == 0x2500 }.count
            return n >= min(20, cols / 2) && n == foot.trimmedLength
        }
        return false
    }

    /// Line range a block occupies that is still in the buffer.
    /// A running agent can park the cursor mid-screen (on the focused option of a question), so its range runs to the bottom.
    private func scanRange(_ b: Block) -> ClosedRange<Int>? {
        if usingAlt { return b === currentBlock && showsAgentTurns ? firstAbs...lastAbs : nil }
        let lo = max(b.outputLine ?? b.promptLine, firstAbs)
        let hi = b.state == .running ? lastAbs : min(b.lastLine(cursorAbs: cursorAbs), lastAbs)
        return lo <= hi ? lo...hi : nil
    }

    /// All agent turns inside a block, oldest first. Empty for ordinary commands.
    func agentTurns(in b: Block) -> [AgentTurn] {
        guard b.state != .prompt, let range = scanRange(b) else { return [] }
        let starts = range.filter { isAgentPromptLine($0) }
        guard !starts.isEmpty else { return [] }
        // The response to the last prompt stops at the input box (still on screen, or left behind on exit).
        // Looked for from the bottom of the screen, not only to where the block's thought to end: one that doesn't
        // count as running (a session brought back after a restart) ends at the cursor, in the box, and its last
        // turn took the box in.
        var limit = range.upperBound
        if let last = starts.last, last < limit {
            for a in stride(from: max(limit - 1, min(lastAbs, cursorAbs + 2)), to: last, by: -1) where isInputBoxTop(a) { limit = min(limit, a - 1); break }
        }
        if b.state == .running, let input = codexInputRows() { limit = min(limit, input.lowerBound - 2) }
        var turns: [AgentTurn] = []
        for (i, p) in starts.enumerated() {
            let bg = line(abs: p)?.cells[0].bg ?? 0
            var pe = p
            while pe + 1 <= limit, isPromptContinuation(pe + 1, bg: bg) { pe += 1 }
            var end = i + 1 < starts.count ? starts[i + 1] - 1 : limit
            if line(abs: p)?.cells.first?.ch == 0x203A {
                if pe > p, line(abs: pe)?.text().isEmpty == true { pe -= 1 }
                while end > pe, line(abs: end)?.text().isEmpty ?? true { end -= 1 }
            } else {
                while end > pe, line(abs: end)?.isBlank ?? true { end -= 1 }
            }
            turns.append(AgentTurn(promptLine: p, promptEnd: pe, end: max(end, pe), index: i + 1))
        }
        return turns
    }

    /// The turn whose prompt starts at the given line, if it is still a prompt line.
    func agentTurn(at promptLine: Int) -> AgentTurn? {
        guard isAgentPromptLine(promptLine), let b = blockContaining(promptLine) else { return nil }
        return agentTurns(in: b).first { $0.promptLine == promptLine }
    }

    /// The turn containing an absolute line.
    func agentTurn(containing a: Int) -> AgentTurn? {
        guard let b = blockContaining(a) else { return nil }
        return agentTurns(in: b).last { $0.promptLine <= a && a <= $0.end }
    }

    func blockContaining(_ a: Int) -> Block? {
        if usingAlt { return showsAgentTurns ? currentBlock : nil }
        return blocks.last { $0.promptLine <= a && a <= $0.lastLine(cursorAbs: cursorAbs) }
    }

    /// Top rule of a running agent session's live input box, if it is on screen.
    func agentInputBoxTop(_ b: Block) -> Int? {
        guard b.state == .running, showsAgentTurns else { return nil }
        if let rows = codexInputRows() { return rows.lowerBound - 1 }
        let lo = max(b.outputLine ?? b.promptLine, screenTopAbs)
        guard lo <= lastAbs else { return nil }
        for a in stride(from: lastAbs, through: lo, by: -1) where isInputBoxTop(a) { return a }
        return nil
    }

    /// Rows of the live input box between its two rules.
    func agentInputRows(_ b: Block) -> ClosedRange<Int>? {
        if b.state == .running, showsAgentTurns, let rows = codexInputRows() { return rows }
        guard let top = agentInputBoxTop(b), top + 1 <= lastAbs else { return nil }
        var a = top + 1
        while a + 1 <= lastAbs, line(abs: a + 1)?.cells.first?.ch != 0x2500 { a += 1 }
        return (top + 1)...a
    }

    /// Text of the prompt with the "❯ " gutter removed.
    func agentPromptText(_ t: AgentTurn) -> String {
        (t.promptLine...t.promptEnd).compactMap { line(abs: $0)?.text(from: 2) }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Edit diffs

extension Terminal {
    /// The diffs Claude Code prints under finished changes to files in an agent session's block: after an edit's
    /// "⏺ Update(a.swift)" and "  ⎿  Added 2 lines", or a shell command's "  ⎿  Updated a.swift +1 −1" (what its commands
    /// changed, inside its output), the changed lines, numbered. Hidden when Settings says so (the pill's panel, "Files
    /// changed this prompt", shows them instead); the summary lines stay. An edit waiting for your approval has no "⎿"
    /// line yet, so its diff stays, and nothing in the live input box at the bottom is touched.
    func agentEditDiffRanges(in b: Block) -> [ClosedRange<Int>] {
        guard b.state != .prompt, let range = scanRange(b) else { return [] }
        var limit = range.upperBound
        if let top = agentInputBoxTop(b) { limit = min(limit, top - 1) }
        var out: [ClosedRange<Int>] = []
        var a = range.lowerBound
        while a < limit {
            // The summary, then numbered lines: a command's own output under a "⎿ Added …" isn't numbered, so it stays.
            guard isAgentEditSummary(a), isAgentEditNumbered(a + 1) else { a += 1; continue }
            var e = a + 1
            while e + 1 <= limit, isAgentEditBody(e + 1) { e += 1 }
            out.append((a + 1)...e)
            a = e + 1
        }
        return out
    }

    /// "  ⎿  Added 2 lines", "  ⎿  Wrote 7 lines to …", "  ⎿  Updated a.swift +1 −1", "  ⎿  Deleted a.swift -11": a change to
    /// a file went through.
    private func isAgentEditSummary(_ a: Int) -> Bool {
        // Its first character, before making the whole line's text (this runs over every line of a session's block).
        guard let l = line(abs: a), l.cells.first(where: { $0.ch != 0x20 && $0.ch != 0 })?.ch == 0x23BF else { return false }
        let t = l.text().trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("⎿"), l.cells.prefix(2).allSatisfy({ $0.ch == 0x20 || $0.ch == 0 }) else { return false }
        let rest = t.dropFirst().trimmingCharacters(in: .whitespaces)
        return ["Added", "Removed", "Wrote", "Updated", "Created", "Deleted", "Renamed", "Moved"].contains { rest.hasPrefix($0) }
    }

    /// A numbered line of a diff ("      12 +let x = 1").
    private func isAgentEditNumbered(_ a: Int) -> Bool {
        guard isAgentEditBody(a), let t = line(abs: a)?.text().trimmingCharacters(in: .whitespaces) else { return false }
        return t.first?.isNumber == true
    }

    /// A line of the diff: indented past the "⎿" (numbered lines, their wrapped rest, "… +12 lines"), not blank.
    private func isAgentEditBody(_ a: Int) -> Bool {
        guard let l = line(abs: a), !l.isBlank, l.cells.count > 3 else { return false }
        return l.cells[0..<3].allSatisfy { $0.ch == 0x20 || $0.ch == 0 }
    }
}
