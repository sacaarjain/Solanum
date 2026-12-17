import CCanvas
import Foundation

// The chat's box, as the Mac's: several lines (Shift+Enter for a new one; Enter sends), growing to a few and then
// scrolling with the caret's line kept in view. Under the text, its bar: + to attach files (as @mentions), the model
// (/model), the permission mode (Shift+Tab in Claude Code, read from its status line), and Send (Stop while Claude
// works and nothing's typed). Typing "/" at the start or "@" after a space lists commands or files over the box; a menu
// Claude Code opens on its screen (/model, /mcp) is drawn there instead, its keys going to it.

extension ChatController {
    private var px: Float { ChatLook.body * scale }
    private var lineH: Float { (px * ChatLook.lineHeight).rounded() }
    private var maxBoxLines: Int { 7 }

    /// The box's lines as it wraps them, at the width it has.
    func boxLines(_ paint: ChatPaint, width: Float) -> [ChatText.Line] {
        let q = quotesInBox, pill = boxPill(paint)
        if !q.lines.isEmpty { return quotedBoxLines(paint, width: width, q, pill: pill) }
        return ChatText.wrap(input.text, width: width, first: pill?.width ?? 0, measure: { paint.width($0, pixels: px) })
    }

    private var lastBoxWidth: Float { max(boxRect.width - 28 * scale, 20) }

    /// Where the caret's line is kept in view, after a change.
    func keepCaretInView(_ lines: [ChatText.Line]) {
        let k = ChatText.line(of: input.caret, in: lines)
        if k < boxScroll { boxScroll = k } else if k >= boxScroll + maxBoxLines { boxScroll = k - maxBoxLines + 1 }
        boxScroll = max(0, min(boxScroll, max(0, lines.count - maxBoxLines)))
    }

    // MARK: Drawing

    /// Where the box goes at the foot of `a`, as tall as its lines (a few at most).
    func boxFrame(_ paint: ChatPaint, in a: UIRect) -> UIRect {
        let s = paint.s, pad = 14 * s
        if !pictures.isEmpty {
            // As tall as the terminal draws pictures, no taller than the tallest (Core's ImageTokens); unknown, the most.
            let tallest = pictures.compactMap { pictureSize($0.path, on: paint.canvas)?.h }.max().map { Double($0 * s) } ?? .infinity
            boxPictureHeight = Float(ImageTokens.thumbnailHeight(cell: Double(paint.cellHeight), tallest: tallest)).rounded()
        }
        let lines = boxLines(paint, width: a.width - pad * 2 - 28 * s)
        let inputH = max(42 * s, Float(min(lines.count, maxBoxLines)) * lineH + 18 * s), barH = 40 * s, stripH = pictureStripHeight(s)
        return UIRect(x: a.x + pad, y: a.maxY - pad - inputH - barH - stripH, width: a.width - pad * 2, height: inputH + barH + stripH)
    }

    /// The box, in the frame `boxFrame` gave.
    func drawBox(_ paint: ChatPaint, at box: UIRect, focused: Bool) {
        let s = paint.s, barH = 40 * s
        boxRect = box
        let width = box.width - 28 * s
        let lines = boxLines(paint, width: width)
        keepCaretInView(lines)
        let shownLines = min(lines.count, maxBoxLines)
        // As the Mac's: a shade over what's behind it (the conversation's background, a theme's picture showing through),
        // not a color of its own.
        paint.fill(box, TerminalPalette.isDark ? 0x000000 : ChatLook.fg, TerminalPalette.isDark ? 0.28 : 0.04, radius: 14 * s)
        paint.stroke(box, ChatLook.fg, focused ? 0.24 : 0.12, radius: 14 * s)
        let stripH = pictureStripHeight(s)
        if stripH > 0 { drawPictures(paint, in: UIRect(x: box.x + 12 * s, y: box.y + 10 * s, width: box.width - 24 * s, height: stripH)) }
        let tx = box.x + 14 * s, ty = box.y + 10 * s + stripH, pill = boxPill(paint)
        if input.isEmpty {
            let hint = side != nil && workerName == nil ? "Ask another side question, or Esc to go back to the conversation"
                : ChatText.placeholder(worker: workerName, menu: screenMenu != nil, page: page != nil, busy: busy != nil, waiting: !onTheirWay.waiting.isEmpty,
                                       awaitingPlan: awaitingPlan, about: pill != nil, codex: isCodex, name: agentName)
            let after = pill?.width ?? 0
            paint.label(hint, UIRect(x: tx + after, y: ty, width: width - after, height: lineH), pixels: px, color: ChatLook.dim)
        }
        let chars = Array(input.text)
        let tokens = pictures.map { Array(ChatPictures.token($0.n)) }
        let quotes = quotesInBox
        func x(_ line: ChatText.Line, _ at: Int) -> Float { boxX(paint, chars, line, at, quotes) }
        sol_canvas_push_clip(paint.canvas.raw, tx - 2 * s, ty, width + 8 * s, Float(shownLines) * lineH)
        // Each quote's bar, down all its lines.
        for bar in quotes.bars {
            guard let first = lines.firstIndex(where: { $0.end >= bar.range.lowerBound }), let last = lines.lastIndex(where: { $0.start <= bar.range.upperBound }) else { continue }
            let top = ty + Float(first - boxScroll) * lineH + 2 * s
            paint.fill(UIRect(x: tx, y: top, width: 3 * s, height: Float(last - first + 1) * lineH - 4 * s), bar.rgb, 1, radius: 1.5 * s)
        }
        for k in boxScroll..<min(lines.count, boxScroll + maxBoxLines) {
            let l = lines[k], ly = ty + Float(k - boxScroll) * lineH
            if let sel = input.selection, sel.lowerBound <= l.end, sel.upperBound >= l.start {
                let x0 = x(l, max(sel.lowerBound, l.start)), x1 = sel.upperBound > l.end ? x(l, l.end) + 6 * s : x(l, sel.upperBound)
                paint.fill(UIRect(x: tx + x0, y: ly + 1 * s, width: max(x1 - x0, 2 * s), height: lineH - 2 * s), TerminalPalette.accent, 0.35)
            }
            // The worker it's to, on the line its name will open.
            if let pill, pill.at == l.start { drawBoxPill(paint, pill.name, x: tx, y: ly, lineHeight: lineH) }
            if let quoted = quotes.line(at: l.start) {
                drawQuotedLine(paint, chars, l, quoted, quotes, x: tx, y: ly, height: lineH, width: width)
            } else if l.end > l.start {
                // A worker's name it opens with ("fix-login: …"), which shows as its pill once it's sent, in its color.
                let to = k == 0 && !workers.names.isEmpty ? ChatFocus.address(input.text, names: workers.names)?.name : nil
                if let to, let c = workers.colors[to], to.count < l.end {
                    let w = x(l, to.count + 1)
                    paint.label(to + ":", UIRect(x: tx, y: ly, width: w + 4 * s, height: lineH), pixels: px, color: WorkerTint.text(WorkerColors.rgb(c)))
                    sol_canvas_push_clip(paint.canvas.raw, tx + w, ly, max(0, width + 8 * s - w), lineH)
                    drawLine(paint, chars, l, x: tx, y: ly, width: width, tokens: tokens) { x(l, $0) }
                    sol_canvas_pop_clip(paint.canvas.raw)
                } else {
                    drawLine(paint, chars, l, x: tx, y: ly, width: width, tokens: tokens) { x(l, $0) }
                }
            }
            if focused, CaretBlink.shown, input.selection == nil, ChatText.line(of: input.caret, in: lines) == k {
                // In the text's color, as the Mac's caret.
                paint.fill(UIRect(x: (tx + x(l, input.caret)).rounded(), y: ly + 2 * s, width: max((1.5 * s).rounded(), 1), height: lineH - 4 * s), ChatLook.fg, 1)
            }
        }
        sol_canvas_pop_clip(paint.canvas.raw)
        drawBar(paint, in: UIRect(x: box.x + 6 * s, y: box.maxY - barH, width: box.width - 12 * s, height: barH - 4 * s))
        if screenMenu != nil { drawScreenMenu(paint, above: box) } else if let p = page { drawPage(p, paint, above: box) } else if let c = opening { drawOpening(c, paint, above: box) } else if !suggestions.isEmpty { drawSuggestions(paint, above: box) } else { listRect = nil }
    }

    /// A line of the box's text: each picture's "[Image #N]" in it as a chip, on a tint in the accent, as the Mac's.
    private func drawLine(_ paint: ChatPaint, _ chars: [Character], _ l: ChatText.Line, x tx: Float, y ly: Float, width: Float, tokens: [[Character]],
                          at: (Int) -> Float) {
        let s = paint.s
        var pieces: [(range: Range<Int>, token: Bool)] = []
        var i = l.start, plain = l.start
        while i < l.end {
            if let t = tokens.first(where: { i + $0.count <= l.end && Array(chars[i..<(i + $0.count)]) == $0 }) {
                if plain < i { pieces.append((plain..<i, false)) }
                pieces.append((i..<(i + t.count), true))
                i += t.count
                plain = i
            } else {
                i += 1
            }
        }
        if plain < l.end { pieces.append((plain..<l.end, false)) }
        let accent = TerminalPalette.accent, dark = TerminalPalette.isDark
        for piece in pieces {
            let x0 = at(piece.range.lowerBound), text = String(chars[piece.range])
            if piece.token {
                let w = at(piece.range.upperBound) - x0
                paint.fill(UIRect(x: tx + x0, y: ly + 1 * s, width: w, height: lineH - 2 * s), accent, dark ? 0.28 : 0.18, radius: 2 * s)
                let ink = dark ? TerminalPalette.mix(0xFFFFFF, accent, 0.35) : TerminalPalette.mix(0x000000, accent, 0.25)
                paint.label(text, UIRect(x: tx + x0, y: ly, width: w + 2 * s, height: lineH), pixels: px, color: ink)
            } else {
                paint.label(text, UIRect(x: tx + x0, y: ly, width: max(width + 6 * s - x0, 0), height: lineH), pixels: px, color: ChatLook.fg)
            }
        }
    }

    var awaitingPlan: Bool {
        guard case .plan(let p)? = items.last?.kind else { return false }
        return !p.answered && planState[p.id] == nil
    }

    private func chip(_ paint: ChatPaint, _ label: String, id: String, x: Float, bar: UIRect) -> Float {
        let s = paint.s, f: Float = 12 * s
        let w = (paint.width(label, pixels: f, flags: 1) + 22 * s).rounded()
        let r = UIRect(x: x.rounded(), y: (bar.y + (bar.height - 26 * s) / 2).rounded(), width: w, height: (26 * s).rounded())
        if hover == id { paint.fill(r, ChatLook.fg, 0.08, radius: 13 * s) }
        paint.stroke(r, ChatLook.fg, 0.16, radius: 13 * s)
        paint.label(label, UIRect(x: r.x + 11 * s, y: r.y, width: w, height: r.height), pixels: f, flags: 1, color: ChatLook.fg, alpha: 0.9)
        hits.append((id, r))
        return w
    }

    private func drawBar(_ paint: ChatPaint, in bar: UIRect) {
        let s = paint.s
        var x = bar.x + 4 * s
        let plus = UIRect(x: x.rounded(), y: (bar.y + (bar.height - 26 * s) / 2).rounded(), width: (30 * s).rounded(), height: (26 * s).rounded())
        if hover == "attach" { paint.fill(plus, ChatLook.fg, 0.08, radius: 13 * s) }
        paint.stroke(plus, ChatLook.fg, 0.16, radius: 13 * s)
        paint.icon(0xE710, plus, pixels: 10.5 * s, color: ChatLook.fg, alpha: 0.8)
        hits.append(("attach", plus))
        x += 38 * s
        x += chip(paint, modelLabel, id: "model", x: x, bar: bar) + 8 * s
        if !isCodex { x += chip(paint, ChatLog.modeName(mode), id: "mode", x: x, bar: bar) }
        x += 14 * s
        // Usage, when Claude Code's status line shows it, as on the Mac: each a bar filled to its percentage, green, yellow
        // from 70% and red from 90%, with the number in the same color. Every figure fits before any is dropped: in a
        // narrow pane the 5h reset time goes first, then the bars get shorter, then they go, then the labels shorten, and
        // only then the context.
        if let u = usage {
            let f: Float = 11.5 * s, room = bar.maxX - 44 * s - x
            var parts: [(label: String, value: Int)] = []
            if let v = u.context { parts.append(("Context", v)) }
            if let v = u.fiveHour { parts.append(("5h", v)) }
            if let v = u.week { parts.append(("Week", v)) }
            if let v = u.month { parts.append(("Month", v)) }
            func named(_ label: String, _ short: Bool) -> String { short ? ["Context": "Ctx", "Week": "Wk"][label] ?? label : label }
            func extra(_ label: String, _ showReset: Bool) -> String { showReset && label == "5h" ? u.reset.map { " (\($0))" } ?? "" : "" }
            func partWidth(_ i: Int, _ p: (label: String, value: Int), _ showReset: Bool, _ barW: Float, _ short: Bool) -> Float {
                paint.width(named(p.label, short) + " ", pixels: f) + (barW > 0 ? barW + 5 * s : 0) + paint.width("\(p.value)%", pixels: f)
                    + paint.width(extra(p.label, showReset), pixels: f) + (i > 0 ? 12 * s : 0)
            }
            let limitsOnly = parts.count > 1 ? parts.filter { $0.label != "Context" } : parts
            let fits: [(showReset: Bool, barW: Float, short: Bool, shown: [(label: String, value: Int)])] = [
                (true, 36 * s, false, parts), (false, 36 * s, false, parts), (false, 20 * s, false, parts), (false, 0, false, parts),
                (false, 0, true, parts), (false, 0, true, limitsOnly)]
            let pick = fits.first { o in o.shown.enumerated().reduce(Float(0)) { $0 + partWidth($1.offset, $1.element, o.showReset, o.barW, o.short) } <= room }
                ?? (showReset: false, barW: 0, short: true, shown: limitsOnly)
            usageBars = []
            var ux = x
            for (i, part) in pick.shown.enumerated() {
                guard ux + partWidth(i, part, pick.showReset, pick.barW, pick.short) <= x + room else { break }
                if i > 0 { ux += 12 * s }
                let label = named(part.label, pick.short) + " ", lw = paint.width(label, pixels: f)
                paint.label(label, UIRect(x: ux, y: bar.y, width: lw + 2, height: bar.height), pixels: f, color: ChatLook.dim)
                ux += lw
                let color = TerminalPalette.ansi[part.value >= 90 ? 1 : part.value >= 70 ? 3 : 2]
                if pick.barW > 0 {
                    // On whole pixels, as the Mac's are at its scale: a track between two rows is drawn thin and faint.
                    let barH = (5 * s).rounded()
                    let track = UIRect(x: ux.rounded(), y: (bar.y + (bar.height - barH) / 2).rounded(), width: pick.barW.rounded(), height: barH)
                    paint.fill(track, ChatLook.fg, 0.12, radius: barH / 2)
                    if part.value > 0 {
                        paint.fill(UIRect(x: track.x, y: track.y, width: max(barH, (track.width * Float(min(part.value, 100)) / 100).rounded()), height: barH), color, 1, radius: barH / 2)
                    }
                    usageBars.append(track)
                    ux += pick.barW + 5 * s
                }
                let pct = "\(part.value)%", pw = paint.width(pct, pixels: f)
                paint.label(pct, UIRect(x: ux, y: bar.y, width: pw + 2, height: bar.height), pixels: f, color: color)
                ux += pw
                let e = extra(part.label, pick.showReset)
                if !e.isEmpty {
                    let ew = paint.width(e, pixels: f)
                    paint.label(e, UIRect(x: ux, y: bar.y, width: ew + 2, height: bar.height), pixels: f, color: ChatLook.dim)
                    ux += ew
                }
            }
            x = ux + 10 * s
        }
        // What it left running in the background, after the week's limit: "● 2 shells", its dot in the working orange;
        // the pointer on it lists them (drawShellsTip).
        let shells = shellCount
        shellsRect = nil
        if shells > 0 {
            let f: Float = 11.5 * s, label = shells == 1 ? "1 shell" : "\(shells) shells"
            let sx = x + (usage == nil ? 0 : 2 * s), lw = paint.width(label, pixels: f)
            let r = UIRect(x: sx, y: bar.y, width: 11 * s + lw + 2 * s, height: bar.height)
            if r.maxX <= bar.maxX - 44 * s {
                paint.fill(UIRect(x: sx, y: bar.y + bar.height / 2 - 3 * s, width: 6 * s, height: 6 * s), AgentStatus.working.rgb, 1, radius: 3 * s)
                paint.label(label, UIRect(x: sx + 11 * s, y: bar.y, width: lw + 2, height: bar.height), pixels: f, color: hover == "shells" ? ChatLook.fg : ChatLook.dim)
                hits.append(("shells", r))
                shellsRect = r
                x = r.maxX + 10 * s
            }
        }
        // Send at the right (Stop while Claude works and nothing's typed), and the hint before it.
        let empty = input.trimmed.isEmpty && pictures.isEmpty
        let stop = empty && busy != nil
        let send = UIRect(x: bar.maxX - 32 * s, y: bar.y + (bar.height - 30 * s) / 2, width: 30 * s, height: 30 * s)
        let id = stop ? "stop" : "send", on = stop || !empty
        paint.fill(send, TerminalPalette.accent, on ? (hover == id ? 0.85 : 1) : 0.35, radius: 15 * s)
        let ink: UInt32 = TerminalPalette.chatLuminance(TerminalPalette.accent) > 0.55 ? 0x000000 : 0xFFFFFF
        paint.icon(stop ? 0xE71A : 0xE74A, send, pixels: (stop ? 10 : 12) * s, color: ink, alpha: on ? 1 : 0.6)
        hits.append((id, send))
        let hint = "@ files · / commands", hw = paint.width(hint, pixels: 11.5 * s)
        if send.x - 12 * s - hw > x { paint.label(hint, UIRect(x: send.x - 12 * s - hw, y: bar.y, width: hw + 2, height: bar.height), pixels: 11.5 * s, color: ChatLook.dim) }
    }

    /// With the pointer on the shells chip: what's still running, a line each, in a tip over it.
    func drawShellsTip(_ paint: ChatPaint, within a: UIRect) {
        guard hover == "shells", let chip = shellsRect else { return }
        let s = paint.s, px: Float = 12 * s, lineH = (px * 1.45).rounded()
        let lines = ["Still running in the background (↓ in the terminal to manage):"] + shellLines
        let w = min((lines.map { paint.width($0, pixels: px) }.max() ?? 0) + 26 * s, a.width - 12 * s)
        let h = Float(lines.count) * lineH + 14 * s
        let box = UIRect(x: max(a.x + 6 * s, min(chip.x - 8 * s, a.maxX - w - 6 * s)).rounded(), y: max(a.y + 6 * s, chip.y - h - 4 * s).rounded(), width: w.rounded(), height: h)
        paint.fill(UIRect(x: box.x, y: box.y + 2 * s, width: box.width, height: box.height), 0x000000, 0.25, radius: 6 * s)
        paint.fill(box, TerminalPalette.mix(ChatLook.fg, TerminalPalette.chrome, 0.12), 1, radius: 6 * s)
        paint.stroke(box, ChatLook.fg, 0.18, radius: 6 * s)
        for (i, line) in lines.enumerated() {
            paint.label(line, UIRect(x: box.x + 11 * s, y: box.y + 7 * s + Float(i) * lineH, width: box.width - 18 * s, height: lineH), pixels: px,
                        color: i == 0 ? ChatLook.dim : ChatLook.fg)
        }
    }

    private func listCard(_ paint: ChatPaint, _ r: UIRect) {
        let s = paint.s
        paint.fill(r, TerminalPalette.mix(ChatLook.fg, TerminalPalette.background, TerminalPalette.isDark ? 0.07 : 0.03), 1, radius: 10 * s)
        paint.stroke(r, ChatLook.fg, 0.16, radius: 10 * s)
    }

    /// The "/" commands or "@" files matching the word being typed: ↑ ↓ and Enter or a click to take one.
    private func drawSuggestions(_ paint: ChatPaint, above box: UIRect) {
        let s = paint.s, rowH = 28 * s, rows = min(suggestions.count, 8)
        let h = Float(rows) * rowH + 10 * s
        let r = UIRect(x: box.x, y: box.y - h - 6 * s, width: min(box.width, 620 * s), height: h)
        listRect = r
        listCard(paint, r)
        suggestionTop = ChatText.reveal(suggestionSelected, top: suggestionTop, rows: 8, count: suggestions.count)
        if suggestions.count > 8 {
            let track = h - 14 * s, th = max(18 * s, track * 8 / Float(suggestions.count))
            let ty = r.y + 7 * s + (track - th) * Float(suggestionTop) / Float(suggestions.count - 8)
            paint.fill(UIRect(x: r.maxX - 6 * s, y: ty, width: 3 * s, height: th), ChatLook.fg, 0.25, radius: 1.5 * s)
        }
        for i in suggestionTop..<min(suggestions.count, suggestionTop + 8) {
            let sg = suggestions[i]
            let row = UIRect(x: r.x + 5 * s, y: r.y + 5 * s + Float(i - suggestionTop) * rowH, width: r.width - 14 * s, height: rowH)
            let id = "pick.\(i)"
            if i == suggestionSelected { paint.fill(row, TerminalPalette.accent, TerminalPalette.isDark ? 0.25 : 0.16, radius: 6 * s) }
            else if hover == id { paint.fill(row, ChatLook.fg, 0.06, radius: 6 * s) }
            let cells = min(sg.label.count, Int((sg.detail.isEmpty ? row.width - 20 * s : row.width * 0.5) / max(paint.cellWidth, 1)))
            paint.mono(String(sg.label.prefix(cells)), x: row.x + 10 * s, y: row.y + (rowH - paint.cellHeight) / 2, color: ChatLook.fg)
            if !sg.detail.isEmpty {
                let dx = row.x + 10 * s + Float(cells) * paint.cellWidth + 14 * s
                paint.label(sg.detail, UIRect(x: dx, y: row.y, width: max(0, row.maxX - dx - 10 * s), height: rowH), pixels: 12 * s, color: ChatLook.dim)
            }
            hits.append((id, row))
        }
    }

    /// A command's page, drawn as Claude Code has it on its screen, in its own colors. Taller than there's room for, the part
    /// around what's picked.
    private func drawPage(_ rows: Range<Int>, _ paint: ChatPaint, above box: UIRect) {
        guard let pane else { return }
        let s = paint.s, pad = 10 * s, cell = paint.cellHeight, text = screenRows
        guard cell > 0, rows.upperBound <= text.count else { return }
        let room = max(1, Int((box.y - area.y - 12 * s - pad * 2) / cell))
        var shown = rows
        if rows.count > room {
            let at = rows.last { text[$0].drop { $0 == " " }.first == "❯" } ?? rows.upperBound - 1
            let top = max(rows.lowerBound, min(at - room / 2, rows.upperBound - room))
            shown = top..<(top + room)
        }
        let h = Float(shown.count) * cell + pad * 2
        let r = UIRect(x: box.x, y: box.y - h - 6 * s, width: box.width, height: h)
        listRect = r
        listCard(paint, r)
        sol_canvas_push_clip(paint.canvas.raw, r.x, r.y, r.width, r.height)
        defer { sol_canvas_pop_clip(paint.canvas.raw) }
        if devRows != nil {
            for (i, row) in shown.enumerated() { paint.mono(text[row], x: r.x + pad, y: r.y + pad + Float(i) * cell, color: ChatLook.fg) }
        } else {
            TerminalRenderer(canvas: paint.canvas, terminal: pane.terminal).drawRows(shown, x: r.x + pad, y: r.y + pad)
        }
    }

    /// A key for the page on Claude Code's screen, as the terminal sends it. False for the window's own shortcuts.
    private func pageKey(_ vk: Int32, shift: Bool, ctrl: Bool) -> Bool {
        let plain: [Int32: String] = [0x26: "\u{1b}[A", 0x28: "\u{1b}[B", 0x27: "\u{1b}[C", 0x25: "\u{1b}[D", 0x24: "\u{1b}[H", 0x23: "\u{1b}[F",
                                      0x21: "\u{1b}[5~", 0x22: "\u{1b}[6~", 0x2E: "\u{1b}[3~", 0x08: "\u{7f}", 0x0D: "\r", 0x1B: "\u{1b}",
                                      0x09: shift ? "\u{1b}[Z" : "\t"]
        if !ctrl {
            guard let k = plain[vk] else { return false }
            menuKey(k)
            return true
        }
        // Ctrl+V pastes there (a key or an address it asks for); Ctrl with another letter is that control character.
        if vk == 0x56 {
            if let t = pane?.clipboardText(), !t.isEmpty { paste(t) }
        } else if (0x41...0x5A).contains(vk), !shift {
            menuKey(String(UnicodeScalar(UInt8(vk - 0x40))))
        } else { return false }
        return true
    }

    /// A command sent, until what it opens shows.
    private func drawOpening(_ command: String, _ paint: ChatPaint, above box: UIRect) {
        let s = paint.s, r = UIRect(x: box.x, y: box.y - 46 * s, width: min(box.width, 620 * s), height: 40 * s)
        listRect = r
        listCard(paint, r)
        let dots = String(repeating: ".", count: Int(Date().timeIntervalSinceReferenceDate * 3) % 3 + 1)
        paint.label("Opening " + command + dots, UIRect(x: r.x + 14 * s, y: r.y, width: r.width - 28 * s, height: r.height), pixels: 12.5 * s, color: ChatLook.dim)
    }

    /// A menu Claude Code shows on its screen, drawn over the box: a click on an item picks it there.
    private func drawScreenMenu(_ paint: ChatPaint, above box: UIRect) {
        guard let m = screenMenu else { return }
        let s = paint.s, rowH = 26 * s, maxRows = 12
        let n = m.items.count, at = m.items.firstIndex(where: \.selected) ?? 0
        let lo = n > maxRows ? max(0, min(at - maxRows / 2, n - maxRows)) : 0, shown = lo..<min(n, lo + maxRows)
        let h = (m.title.isEmpty ? 0 : 30 * s) + Float(shown.count) * rowH + 34 * s
        let r = UIRect(x: box.x, y: box.y - h - 6 * s, width: min(box.width, 680 * s), height: h)
        listRect = r
        listCard(paint, r)
        var y = r.y + 8 * s
        if let t = m.title.first {
            let tw = paint.width(t, pixels: 13 * s, flags: 1)
            paint.label(t, UIRect(x: r.x + 14 * s, y: y, width: r.width - 28 * s, height: 22 * s), pixels: 13 * s, flags: 1, color: ChatLook.fg)
            if m.title.count > 1 {
                paint.label(m.title[1], UIRect(x: r.x + 24 * s + tw, y: y, width: max(0, r.width - tw - 38 * s), height: 22 * s), pixels: 12 * s, color: ChatLook.dim)
            }
            y += 30 * s
        }
        for i in shown {
            let item = m.items[i], row = UIRect(x: r.x + 5 * s, y: y, width: r.width - 10 * s, height: rowH), id = "menu.\(i)"
            if item.header {
                paint.label(item.text, UIRect(x: row.x + 10 * s, y: row.y, width: row.width - 20 * s, height: rowH), pixels: 11.5 * s, flags: 1, color: ChatLook.dim)
            } else {
                let pointing = hover?.hasPrefix("menu.") ?? false
                if hover == id || (item.selected && !pointing) { paint.fill(row, TerminalPalette.accent, TerminalPalette.isDark ? 0.25 : 0.16, radius: 6 * s) }
                else if item.selected { paint.stroke(row, TerminalPalette.accent, 0.35, radius: 6 * s) }
                paint.mono(item.text, x: row.x + 10 * s, y: row.y + (rowH - paint.cellHeight) / 2, color: ChatLook.fg)
                if !item.detail.isEmpty {
                    let dx = row.x + 10 * s + Float(item.text.count) * paint.cellWidth + 14 * s
                    paint.label(item.detail, UIRect(x: dx, y: row.y, width: max(0, row.maxX - dx - 10 * s), height: rowH), pixels: 12 * s, color: ChatLook.dim)
                }
                hits.append((id, row))
            }
            y += rowH
        }
        paint.label(m.hint, UIRect(x: r.x + 14 * s, y: r.maxY - 28 * s, width: r.width - 28 * s, height: 22 * s), pixels: 11.5 * s, color: ChatLook.dim)
    }

    // MARK: "/" and "@"

    /// Claude Code's commands, the user's and the project's (.claude folders), skills and plugins', by name.
    var commandList: [ChatComplete.Suggestion] {
        let home = ProcessInfo.processInfo.environment["USERPROFILE"] ?? NSHomeDirectory()
        let dir = pane?.terminal.cwd ?? home
        if isCodex { return ChatComplete.codex }
        if isAgy { return ChatComplete.agy }
        if let c = commandsCache, c.dir == dir, Date().timeIntervalSince(c.at) < 30 { return c.list }
        let own = ChatComplete.custom(commands: [(dir + "\\.claude\\commands", "project"), (home + "\\.claude\\commands", "user")],
                                      skills: [(dir + "\\.claude\\skills", "project"), (home + "\\.claude\\skills", "user")])
        let installed = FileManager.default.contents(atPath: home + "\\.claude\\plugins\\installed_plugins.json").map(ChatComplete.installedPlugins) ?? []
        let custom = own + ChatComplete.pluginCommands(installed)
        let names = Set(custom.map(\.insert))
        let builtin = ChatComplete.builtins.filter { !names.contains("/" + $0.0) }.map { ChatComplete.Suggestion(insert: "/" + $0.0, label: "/" + $0.0, detail: $0.1) }
        let list = (custom + builtin).sorted { $0.insert < $1.insert }
        commandsCache = (dir, Date(), list)
        return list
    }

    /// The folder's files and folders, walked in the background and kept a while.
    func fileList() -> [String] {
        guard let dir = pane?.terminal.cwd, !dir.isEmpty else { return [] }
        let stale = filesCache.map { $0.dir != dir || Date().timeIntervalSince($0.at) > 30 } ?? true
        if stale, !loadingFiles {
            loadingFiles = true
            DispatchQueue.global().async { [weak self] in
                var files: [String] = []
                if let e = FileManager.default.enumerator(atPath: dir) {
                    while let rel = e.nextObject() as? String, files.count < 5000 {
                        let name = rel.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? rel
                        if name.hasPrefix(".") || name == "node_modules" || name == "build" { e.skipDescendants(); continue }
                        if (e.fileAttributes?[.type] as? FileAttributeType) == .typeRegular { files.append(rel.replacingOccurrences(of: "\\", with: "/")) }
                        if e.level > 6 { e.skipDescendants() }
                    }
                }
                var folders = Set<String>()
                for f in files {
                    var parts = f.split(separator: "/").dropLast()
                    while !parts.isEmpty, folders.insert(parts.joined(separator: "/") + "/").inserted { parts = parts.dropLast() }
                }
                let all = files + folders.sorted()
                guard let host = self?.pane?.host else { return }
                host.runOnWindowThreadPublic {
                    guard let self else { return }
                    self.filesCache = (dir, Date(), all)
                    self.loadingFiles = false
                    self.updateSuggestions()
                    self.invalidate()
                }
            }
        }
        return filesCache?.dir == dir ? filesCache?.list ?? [] : []
    }

    /// The "/" or "@" list for the word at the caret, or none.
    func updateSuggestions() {
        syncPictures()
        var list: [ChatComplete.Suggestion] = []
        var range: (Int, Int)?
        let token = ChatComplete.token(input.text, cursor: input.caretUTF16)
        if input.selection == nil, let t = token, dismissedAt != t.start {
            range = (t.start, t.end)
            if t.kind == "/" { list = ChatComplete.commands(t.query, all: commandList) }
            else { list = ChatComplete.files(t.query, in: fileList()).map { ChatComplete.Suggestion(insert: "@" + $0, label: $0, detail: "") } }
        } else if token?.start != dismissedAt {
            dismissedAt = nil
        }
        if list.map(\.insert) != suggestions.map(\.insert) { suggestionSelected = 0; suggestionTop = 0 }
        suggestions = list
        suggestionRange = range
    }

    /// The list's pick in place of the word being typed. A command with nothing else written runs at once.
    func acceptSuggestion(_ i: Int) {
        guard suggestions.indices.contains(i), let r = suggestionRange else { return }
        let pick = suggestions[i].insert
        input.replace(range: input.characters(utf16: r.0)..<input.characters(utf16: r.1), with: pick + " ")
        suggestions = []
        if pick.hasPrefix("/"), input.trimmed == pick { submit() }
        invalidate()
    }

    // MARK: Keys

    /// Keys while the chat shows. False for those that type a character (they come to `typed`) or aren't the chat's.
    func key(_ vk: Int32, shift: Bool, ctrl: Bool, alt: Bool) -> Bool {
        // Ctrl+Alt+C: what Claude said in the turn picked (else the latest), as the terminal's Copy Command and Output.
        if ctrl && alt && !shift && vk == 0x43 { _ = copyResponse(); return true }
        guard !alt else { return false }
        let paint = paintForInput
        let lines = paint.map { boxLines($0, width: lastBoxWidth) } ?? ChatText.wrap(input.text, width: .greatestFiniteMagnitude, measure: { Float($0.count) })
        defer { if let p = paint { keepCaretInView(boxLines(p, width: lastBoxWidth)) }; invalidate() }
        if vk == 0x1B, closePreview() { return true }
        tip = nil
        if page != nil { return pageKey(vk, shift: shift, ctrl: ctrl) }
        // Claude Code's own menu, over the box: its keys go to it.
        if screenMenu != nil, !ctrl {
            switch vk {
            case 0x26: menuKey("\u{1b}[A"); return true
            case 0x28: menuKey("\u{1b}[B"); return true
            case 0x25 where input.isEmpty: menuKey("\u{1b}[D"); return true
            case 0x27 where input.isEmpty: menuKey("\u{1b}[C"); return true
            case 0x0D where input.isEmpty: menuKey("\r"); return true
            case 0x1B: menuKey("\u{1b}"); return true
            case 0x09: menuKey("\t"); return true
            default: break
            }
        }
        // The "/" and "@" list.
        if !suggestions.isEmpty, !ctrl {
            switch vk {
            case 0x28: suggestionSelected = (suggestionSelected + 1) % suggestions.count; return true
            case 0x26: suggestionSelected = (suggestionSelected + suggestions.count - 1) % suggestions.count; return true
            case 0x0D where !shift, 0x09 where !shift: acceptSuggestion(suggestionSelected); return true
            case 0x1B:
                dismissedAt = suggestionRange?.0
                suggestions = []
                return true
            default: break
            }
        }
        // Side questions: ← and → in an empty box go between them.
        if side != nil, input.isEmpty, !ctrl, !shift, vk == 0x25 || vk == 0x27, pageSide(vk == 0x25 ? -1 : 1) { return true }
        var edited = true
        switch vk {
        case 0x0D:
            if shift { input.insert("\n") } else { submit(); return true }
        case 0x09:
            // Shift+Tab: Claude Code's next permission mode, as in its terminal.
            if shift { keys("\u{1b}[Z"); later(0.4) { [weak self] in self?.readMode() } }
            return true
        case 0x1B:
            // A selection in the conversation goes first; then Esc is Claude Code's.
            if hasConversationSelection { clearConversationSelection(); return true }
            interrupt()
            return true
        case 0x08: input.deleteBackward(word: ctrl)
        case 0x2E: input.deleteForward(word: ctrl)
        case 0x25: input.move(by: -1, extend: shift, word: ctrl); edited = false
        case 0x27: input.move(by: 1, extend: shift, word: ctrl); edited = false
        case 0x24: if ctrl { input.move(to: 0, extend: shift) } else { input.moveToLineEdge(end: false, lines: lines, extend: shift) }; edited = false
        case 0x23: if ctrl { input.move(to: input.text.count, extend: shift) } else { input.moveToLineEdge(end: true, lines: lines, extend: shift) }; edited = false
        case 0x26 where ctrl && !shift && lines.count <= 1, 0x28 where ctrl && !shift && lines.count <= 1:
            // From turn to turn (while the box is one line; with several, the box's own).
            stepTurn(vk == 0x26 ? -1 : 1)
            return true
        case 0x26, 0x28:
            let up = vk == 0x26
            if input.moveLine(up ? -1 : 1, lines: lines, extend: shift) { edited = false; break }
            if up, input.isEmpty, busy != nil, !isCodex, !onTheirWay.waiting.isEmpty { pullQueued(); return true }
            if !shift { history(up: up) }
            return true
        case 0x21: scroll(by: max(lastView - 60 * scale, 40)); return true
        case 0x22: scroll(by: -max(lastView - 60 * scale, 40)); return true
        case 0x41 where ctrl: input.selectAll(); edited = false
        case 0x43 where ctrl && shift:
            _ = copyPrompt()
            return true
        case 0x43 where ctrl:
            if let t = input.selectedText ?? selectedConversationText { pane?.setClipboard(t) }
            return true
        case 0x52 where ctrl && !shift:
            // Ctrl+R: Reply to what's picked in the conversation, as its button does (nothing, with nothing picked).
            replyToSelection()
            return true
        case 0x58 where ctrl:
            if let t = input.selectedText { pane?.setClipboard(t); input.deleteBackward() }
        case 0x56 where ctrl:
            if pastePicture() { break }
            if let t = pane?.clipboardText(), !t.isEmpty { input.insert(t) }
        case 0x5A where ctrl: if shift { input.redo() } else { input.undo() }
        case 0x59 where ctrl: input.redo()
        default:
            // Ctrl with anything else is the window's; the rest type characters.
            return ctrl
        }
        if edited { historyIndex = nil }
        updateSuggestions()
        return true
    }

    /// A character typed into the box.
    func typed(_ unit: UInt16) {
        if UTF16.isLeadSurrogate(unit) { pendingSurrogate = unit; return }
        var units = [unit]
        if let lead = pendingSurrogate, UTF16.isTrailSurrogate(unit) { units = [lead, unit] }
        pendingSurrogate = nil
        guard unit >= 0x20, unit != 0x7F else { return }
        if page != nil { return menuKey(String(decoding: units, as: UTF16.self)) }
        input.insert(String(decoding: units, as: UTF16.self))
        historyIndex = nil
        updateSuggestions()
        if let p = paintForInput { keepCaretInView(boxLines(p, width: lastBoxWidth)) }
        invalidate()
    }

    /// ↑ ↓ past the box's first or last line: your earlier messages, newest first, and back to what was being written.
    private func history(up: Bool) {
        let sent = items.compactMap { item -> String? in if case .user(let t) = item.kind, !t.hasPrefix("/") { return t } else { return nil } }
        guard !sent.isEmpty else { return }
        var i: Int
        if let h = historyIndex { i = h + (up ? -1 : 1) } else {
            guard up else { return }
            draft = input.text
            draftPillOff = pillOff
            i = sent.count - 1
        }
        if i >= sent.count {
            historyIndex = nil
            pillOff = draftPillOff
            input.set(draft)
            return
        }
        i = max(0, i)
        historyIndex = i
        input.set(boxed(sent[i]))
    }

    // MARK: The mouse in the box

    /// The character at a point in the box's text, for a press or a drag.
    func boxIndex(atX px0: Float, y py: Float) -> Int? {
        guard let paint = paintForInput else { return nil }
        let s = scale, lines = boxLines(paint, width: lastBoxWidth)
        let tx = boxRect.x + 14 * s, ty = boxRect.y + 10 * s + pictureStripHeight(s)
        let k = min(max(boxScroll + Int(floor((py - ty) / lineH)), 0), lines.count - 1)
        let l = lines[k], chars = Array(input.text), quotes = quotesInBox
        var best = l.start, bestD = Float.greatestFiniteMagnitude
        for i in l.start...l.end {
            let d = abs(tx + boxX(paint, chars, l, i, quotes) - px0)
            if d < bestD { best = i; bestD = d } else if d > bestD { break }
        }
        return best
    }
}
