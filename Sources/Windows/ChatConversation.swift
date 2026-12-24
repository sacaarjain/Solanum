import CCanvas
import Foundation

// The conversation, as the Mac's ChatCanvas draws it: your messages in bubbles at the right, Claude's markdown by its
// mark, its tool calls gathered into a pill (a click opens them, and each call's result), Solanum's reports and a
// Lead's plan as cards with buttons, and under the latest, what's on its way, a question Claude Code asks, its busy
// line and what's queued. Bottom-aligned: a short conversation sits by the box, and new messages keep the end in view
// unless you've scrolled up. Each item is laid out once (for its width and what it shows) and kept; drawing a frame
// only moves those ops into place, so a long conversation costs no more to draw than a short one.

extension ChatController {
    /// Ids of the cards' and pills' hover lights that depend on state beyond the item, so a change lays it out again.
    private func stateKey(_ item: ChatItem) -> String {
        switch item.kind {
        case .tools(let calls):
            return "\(openGroups.contains(item.id))" + calls.map { "\(openCalls.contains($0.id))\(fullResults.contains($0.id))" }.joined()
        case .plan(let p):
            return planState[p.id] ?? ""
        case .solanum:
            let notices = openCalls.filter { $0.hasPrefix("notice.\(item.id).") }.sorted().joined()
            let more = fullSummaries.filter { $0.hasPrefix(item.id + ".") }.sorted().joined()
            return notices + more + workerState.sorted { $0.key < $1.key }.map { $0.key + $0.value }.joined() + (arming ?? "") + liveWorkers.sorted().joined()
        case .user:
            // Its row of pictures scrolled sideways, and the bar shown while it moves, lay it out again (only it).
            let strip = sentPictures[item.id].map { "|\($0.count)|\(stripOffsets[item.id] ?? 0)|\(stripScrolledAt[item.id] != nil)" } ?? ""
            return "\(solidness(item.id))" + strip + (item.id == editingID ? "|\(resending ?? "")|\(input.isEmpty)" : "")
        case .started:
            return liveWorkers.sorted().joined() + (startedState[item.id] ?? "") + (arming ?? "")
        case .notice:
            return summaries[item.id] == nil ? "" : "\(openCalls.contains("compact." + item.id))|\(summaries[item.id]!.count)"
        default:
            return ""
        }
    }

    /// Whether an item as it's drawn says any of these workers' names (or may: a card about workers).
    private func says(_ item: ChatItem, _ names: [String]) -> Bool {
        switch item.kind {
        case .user(let t), .assistant(let t), .brief(let t), .solanum(let t): return names.contains { t.contains($0) }
        case .tools(let calls): return calls.contains { $0.workers.contains(where: names.contains) }
        case .plan, .started: return true
        case .notice, .output: return false
        }
    }

    /// The item laid out at `width`, from the kept copy when nothing it shows has changed. `turn`: the worker it's about
    /// while it names nobody; `only`: the worker it's drawn only for; `frame`: what's the same for all of this frame's items.
    private func laidOut(_ item: ChatItem, turn: String?, only: String?, previous: ChatItem.Kind?, width: Float, frame: String, paint: ChatPaint) -> ChatLaidOut {
        let prevAssistant: Bool = { if case .assistant? = previous { return true } else { return false } }()
        let key = frame + (prevAssistant ? "a" : "-") + (only == nil ? "|" : "o|") + stateKey(item), kept = layoutID(item.id)
        if let c = layouts[kept], c.key == key, c.turn == turn, c.kind == item.kind {
            if c.look == workersLook { return c }
            // A worker came or went: only what says its name is laid out again.
            if c.look == workersLook - 1, !says(item, workersChanged) {
                layouts[kept]?.look = workersLook
                if readBlocks[kept]?.look == c.look { readBlocks[kept]?.look = workersLook }
                return c
            }
        }
        let b = ChatBuilder(paint)
        var look = workerLook(turn: turn)
        look.only = only
        let h = layout(item, previousAssistant: prevAssistant, look: look, b: b, width: width)
        // A card or a pill about one worker has its line all down it.
        if let turn, b.threads.isEmpty {
            switch item.kind {
            case .tools(let calls):
                // Calls about other workers alone aren't this one's.
                let others = !calls.isEmpty && calls.allSatisfy { !$0.workers.isEmpty && !$0.workers.contains(turn) }
                if !others { b.thread(turn, from: 0, to: h - 4 * paint.s) }
            case .solanum: b.thread(turn, from: 0, to: h)
            default: break
            }
        }
        let laid = ChatLaidOut(kind: item.kind, key: key, look: workersLook, turn: turn, ops: b.ops, height: h,
                               threads: b.threads.contains { $0.worker != nil } ? b.threads : [], parts: b.parts, partial: only != nil && (readBlocks[kept]?.read.left ?? 0) > 0)
        layouts[kept] = laid
        return laid
    }

    /// The lines down the chat's left edge beside what's about a worker, each unbroken through neighboring blocks and items
    /// of the same one.
    private func drawThreads(_ placed: [ChatPlaced], _ paint: ChatPaint, x0: Float, top: Float, view: UIRect) {
        var lines: [(worker: String, y: Float, maxY: Float)] = [], going = false
        for p in placed {
            guard !p.threads.isEmpty else { going = false; continue }
            for t in p.threads {
                guard let w = t.worker else { going = false; continue }
                if going, let last = lines.last, last.worker == w { lines[lines.count - 1].maxY = p.y + t.maxY } else { lines.append((w, p.y + t.y, p.y + t.maxY)) }
                going = true
            }
        }
        let s = paint.s
        threadLines = []
        for l in lines {
            let r = UIRect(x: (x0 - 6 * s).rounded(), y: top + l.y, width: 3 * s, height: l.maxY - l.y)
            guard r.y < view.maxY, r.maxY > view.y, let c = workers.colors[l.worker] else { continue }
            paint.fill(r, WorkerColors.rgb(c), 1, radius: 1.5 * s)
            threadLines.append((l.worker, r))
        }
    }

    // MARK: Drawing

    /// The conversation in `view` (the part of the tab over the box).
    func drawConversation(_ paint: ChatPaint, in view: UIRect) {
        let s = paint.s
        let w = layoutWidth(view.width) - 32 * s, x0 = view.x + 16 * s
        strips = []
        copies = []
        // Laid out in the theme's colors: again once a new theme has eased in.
        if !TerminalPalette.isFading, laidColors != TerminalPalette.current {
            laidColors = TerminalPalette.current
            layouts = [:]
            sideLaid = nil
        }
        // Kept layouts for items that have gone (a /clear) go too.
        if layouts.count > items.count * (focus == nil ? 1 : 2) + 50 {
            let ids = Set(items.flatMap { [$0.id, Self.focusedKey + $0.id] })
            layouts = layouts.filter { ids.contains($0.key) }
            readBlocks = readBlocks.filter { ids.contains($0.key) }
        }
        // Each item and where it sits from the top of the conversation.
        var placed: [ChatPlaced] = []
        var y: Float = 14 * s
        let only = rows, count = only?.count ?? items.count
        let from = max(0, count - shownCount)
        if items.isEmpty && question == nil && busy == nil && side == nil {
            let b = ChatBuilder(paint)
            let h = b.wrapped("\(agent.name) is running in this tab. Type below to talk to it; Terminal, at the top right, shows its screen.",
                              x: 0, y: 0, width: w, pixels: ChatLook.small * s, color: ChatLook.dim)
            placed.append(ChatPlaced(id: "intro", ops: b.ops, y: y, h: h))
            y += h + 16 * s
        }
        if from > 0 {
            let b = ChatBuilder(paint), label = "Show earlier messages (\(from) more)"
            let lw = paint.width(label, pixels: ChatLook.small * s)
            let r = UIRect(x: (w - lw) / 2 - 8 * s, y: 0, width: lw + 16 * s, height: 22 * s)
            b.fill(r, ChatLook.fg, 0.06, radius: 11 * s, hover: "earlier", hoverAlpha: 0.12)
            b.text(label, x: r.x + 8 * s, y: r.y + (r.height - b.lineHeight(ChatLook.small * s)) / 2, width: lw + 2, pixels: ChatLook.small * s, color: ChatLook.dim)
            b.hit("earlier", r)
            placed.append(ChatPlaced(id: "earlier", ops: b.ops, y: y, h: r.height))
            y += 34 * s
        }
        // Answered before anything was said (Claude Code asking whether to trust the folder, as it starts): first.
        if from == 0, only == nil {
            for st in settled where st.after == nil && st.id != answering?.settled {
                let b = ChatBuilder(paint)
                let h = settledLine(st, b: b, x: ChatLook.indent * s, y: 0, width: w - ChatLook.indent * s)
                placed.append(ChatPlaced(id: "settled.\(st.id)", ops: b.ops, y: y, h: h))
                y += h + 10 * s
            }
        }
        var previous: ChatItem.Kind?
        // Turns: each of your messages and what came after it, until your next; folded ones show only the message.
        var frames: [(id: String, y: Float, h: Float)] = []
        var turn: (id: String, top: Float)?, bottom = y
        func endTurn() {
            if let t = turn { frames.append((t.id, t.top, max(0, bottom - t.top))) }
            turn = nil
        }
        let frame = "\(w)|\(s)|\(paint.cellWidth)|\(focus ?? "")|"
        let whose = only == nil ? workers.turns : workers.spoken, turns = whose.count == items.count ? whose : []
        for row in from..<count {
            var n = row, part: String?
            if let only {
                switch only[row] {
                case .item(let at, let whole):
                    n = at
                    part = whole ? nil : focus
                case .others(let o):
                    // Those left out: one line in their place. (Over the end of a turn, unless what's folded is all of them.)
                    if items[o.items].contains(where: { if case .user = $0.kind { return true } else { return false } }) { endTurn() }
                    if let t = turn, collapsedTurns.contains(t.id) { continue }
                    let b = ChatBuilder(paint), h = b.othersLine(o.text, id: o.id, x: 0, y: 0, width: w)
                    placed.append(ChatPlaced(id: Self.othersID + o.id, ops: b.ops, y: y, h: h))
                    y += h + 14 * s
                    previous = nil
                    continue
                }
            }
            let item = items[n]
            if isReplaced(item.id) { continue }
            let isUser: Bool = { if case .user = item.kind { return true } else { return false } }()
            if isUser {
                endTurn()
                turn = (item.id, y)
            } else if let t = turn, collapsedTurns.contains(t.id) {
                continue
            }
            let l = laidOut(item, turn: turns.isEmpty ? nil : turns[n], only: part, previous: previous, width: w, frame: frame, paint: paint)
            placed.append(ChatPlaced(id: item.id, ops: l.ops, y: y, h: l.height, user: isUser, threads: l.threads, parts: l.parts, partial: l.partial))
            y += l.height
            if isUser, collapsedTurns.contains(item.id) {
                // What it hides, in a chip under it; a click shows it again.
                let b = ChatBuilder(paint), label = ChatText.foldedLabel(ChatText.followers(of: item.id, in: items))
                let lw = paint.width(label, pixels: 12 * s, flags: 1) + 20 * s
                let r = UIRect(x: w - lw, y: 0, width: lw, height: 22 * s)
                b.fill(r, ChatLook.fg, 0.08, radius: 11 * s, hover: "fold." + item.id, hoverAlpha: 0.14)
                b.text(label, x: r.x + 10 * s, y: (r.height - b.lineHeight(12 * s)) / 2, width: lw - 18 * s, pixels: 12 * s, flags: 1, color: ChatLook.dim)
                b.hit("fold." + item.id, r)
                placed.append(ChatPlaced(id: "fold." + item.id, ops: b.ops, y: y + 6 * s, h: r.height))
                y += 6 * s + r.height
            }
            bottom = y
            y += 14 * s
            previous = item.kind
            // A question answered from the chat, settled into a line where it was asked.
            for st in settled where st.after == item.id && st.id != answering?.settled {
                let b = ChatBuilder(paint)
                let h = settledLine(st, b: b, x: ChatLook.indent * s, y: 0, width: w - ChatLook.indent * s)
                placed.append(ChatPlaced(id: "settled.\(st.id)", ops: b.ops, y: y - 4 * s, h: h))
                y += h - 4 * s + 10 * s
            }
        }
        endTurn()
        // What changes from moment to moment: laid out each frame (there's little of it).
        let tail = ChatBuilder(paint), way = onTheirWay
        var spinnerAt: Float?
        var ty: Float = 0
        // Your messages on their way, each sliding up from the box.
        func place(_ list: [ChatOnItsWay], _ kind: String, label: String? = nil, last: Bool = false) {
            for (i, m) in list.enumerated() {
                let b = ChatBuilder(paint), p = entrance(m.at)
                let h = userBubble(m.text, pictures: m.pictures, b: b, y: 0, width: w, solid: 0, label: last && i == list.count - 1 ? nil : label)
                placed.append(ChatPlaced(id: "\(kind).\(i)", ops: b.ops, y: y, h: h, shift: (1 - p) * 44 * s, opacity: max(0.05, p)))
                y += h + (last && i == list.count - 1 ? 0 : 14 * s)
            }
        }
        place(way.sending, "sending")
        if let q = question { ty = drawQuestion(q, b: tail, x: ChatLook.indent * s, y: ty, width: w - ChatLook.indent * s) + 14 * s }
        if let b = busy {
            spinnerAt = y + ty
            tail.text(b, x: ChatLook.indent * s, y: ty, width: w - ChatLook.indent * s, pixels: ChatLook.body * s, color: isCodex || isAgy ? ChatLook.dim : ChatLook.claude)
            ty += 26 * s
        }
        placed.append(ChatPlaced(id: "tail", ops: tail.ops, y: y, h: ty, threads: tail.threads))
        y += ty
        // What's queued behind Claude's work, under its busy line.
        place(way.waiting, "waiting", label: "Queued", last: true)
        // What can be done with them, once, under the last: Claude Code takes them all together.
        if !way.waiting.isEmpty {
            let b = ChatBuilder(paint), h = queueActions(b, width: w)
            placed.append(ChatPlaced(id: "queue", ops: b.ops, y: y, h: h + 2 * s))
            y += h + 14 * s
        }
        var sideTop: Float?
        if let side {
            sideTop = y
            let l = sideCard(side, paint: paint, width: w)
            placed.append(ChatPlaced(id: "side", ops: l.ops, y: y, h: l.height))
            y += l.height + 14 * s
        }
        let content = y + 8 * s

        // Bottom-aligned, scrolled up `fromBottom`. Grown while scrolled up, it stays where it was.
        // (And so it does while what's under it opens out or folds: "Needs you", a longer box.)
        let grew = max(0, content - lastContent) + (lastView - view.height)
        if lastContent > 0, fromBottom > 0, grew != 0 {
            fromBottom += grew
            scrollTarget += grew
        }
        lastContent = content
        lastView = view.height
        let most = ChatText.maxScroll(content: content, view: view.height)
        // Filtered to a worker, or to everyone again: what was in view stays where it was.
        if pendingPlace != nil {
            let was = fromBottom
            fromBottom = scrollForFocus(placed, content: content, view: view, paint: paint) ?? min(was, most)
            scrollTarget = fromBottom
        }
        // A side question's answer longer than the view: from its top, the question first.
        if pendingSideTop {
            pendingSideTop = false
            if let at = sideTop, content - at > view.height {
                fromBottom = content - view.height - at + 12 * s
                scrollTarget = fromBottom
            }
        }
        // A turn picked from the keyboard: its message near the top.
        if let id = pendingReveal, let f = frames.first(where: { $0.id == id }) {
            pendingReveal = nil
            fromBottom = content - view.height - f.y + 24 * s
            scrollTarget = fromBottom
        }
        if let up = scrollShowing(placed, content: content, view: view, paint: paint) {
            fromBottom = up
            scrollTarget = up
        }
        fromBottom = min(max(fromBottom, 0), most)
        scrollTarget = min(max(scrollTarget, 0), most)
        let top = view.y + ChatText.top(content: content, view: view.height, fromBottom: fromBottom)

        placedPieces = placed
        turnFrames = frames
        contentOrigin = (x0, top)
        conversationRect = view
        sol_canvas_push_clip(paint.canvas.raw, view.x, view.y, view.width, view.height)
        defer { sol_canvas_pop_clip(paint.canvas.raw) }
        drawTurnSelection(paint, x0: x0, top: top, width: w)
        if flashedItem != nil { drawFlash(placed, paint, x0: x0, top: top, width: w) }
        if !workers.names.isEmpty { drawThreads(placed, paint, x0: x0, top: top, view: view) } else if !threadLines.isEmpty { threadLines = [] }
        for piece in placed {
            let py = top + piece.y + piece.shift
            guard py < view.maxY, py + piece.h > view.y else { continue }
            if piece.opacity < 1 { sol_canvas_push_opacity(paint.canvas.raw, piece.opacity) }
            paint.draw(piece.ops, dx: x0, dy: py, hover: hover, clip: view)
            if piece.opacity < 1 { sol_canvas_pop_opacity(paint.canvas.raw) }
            drawSelection(in: piece, paint: paint, dx: x0, dy: py)
            noteCopies(piece.ops, id: piece.id, dx: x0, dy: py, in: view, paint)
            for op in piece.ops {
                guard case let .hit(id, r) = op else { continue }
                // What's in view of it: the rest is under the header, the box or what's over it, and isn't there to click.
                let from = max(r.y + py, view.y), to = min(r.y + r.height + py, view.maxY)
                guard to > from else { continue }
                let abs = UIRect(x: r.x + x0, y: from, width: r.width, height: to - from)
                // A row of pictures that scrolls sideways isn't something to click: kept for the wheel.
                if id.hasPrefix("strip.") { strips.append((String(id.dropFirst("strip.".count)), abs)) } else { hits.append((id, abs)) }
            }
        }
        // The flower turning by the busy line, which the window draws again by itself between frames (drawSpinners).
        spinnerRect = nil
        if let at = spinnerAt {
            let r = UIRect(x: (x0 - s).rounded(), y: (top + at - s).rounded(), width: (22 * s).rounded(), height: (22 * s).rounded())
            if r.y < view.maxY, r.maxY > view.y {
                ChatSpinner.draw(on: paint.canvas, in: r, scale: s)
                if r.y >= view.y, r.maxY <= view.maxY { spinnerRect = r }
            }
        }
        drawCopies(paint, in: view)
        drawReplies(paint, x0: x0, top: top, width: w, in: view)
        // Scrolled up: a hint that there's more below.
        if fromBottom > 1 {
            let r = UIRect(x: view.x + view.width - 46 * s, y: view.maxY - 40 * s, width: 30 * s, height: 30 * s)
            paint.fill(r, TerminalPalette.page, 0.95, radius: 15 * s)
            paint.fill(r, ChatLook.fg, hover == "bottom" ? 0.16 : 0.08, radius: 15 * s)
            paint.icon(0xE74B, r, pixels: 11 * s, color: ChatLook.fg)
            hits.append(("bottom", r))
        }
    }

    // MARK: Scrolling

    /// The wheel: up for positive, by `pixels`, gliding there.
    func scroll(by pixels: Float) {
        scrollTarget = min(max(scrollTarget + pixels, 0), ChatText.maxScroll(content: lastContent, view: lastView))
        guard !gliding else { return }
        gliding = true
        glide()
    }

    private func glide() {
        let d = scrollTarget - fromBottom
        if abs(d) < 0.5 {
            fromBottom = scrollTarget
            gliding = false
        } else {
            fromBottom += d * 0.35
        }
        invalidate()
        if gliding { later(1.0 / 60) { [weak self] in self?.glide() } }
    }

    // MARK: Items

    private func layout(_ item: ChatItem, previousAssistant: Bool, look: ChatWorkerLook, b: ChatBuilder, width w: Float) -> Float {
        let s = b.s, indent = ChatLook.indent * s
        switch item.kind {
        case .user(let t) where item.id == editingID:
            // Greyed where it was while it's edited, then what's sent in its place, until Claude Code has it.
            return userBubble(resending ?? t, pictures: sentPictures[item.id] ?? [], id: item.id, b: b, y: 0, width: w, solid: 0,
                              label: resending == nil && !input.isEmpty ? "Editing in the box below" : nil)
        case .user(let t):
            return userBubble(t, pictures: sentPictures[item.id] ?? [], id: item.id, b: b, y: 0, width: w, solid: solidness(item.id))
        case .assistant(let t):
            // Read once and kept: another width only lays it out again.
            let read: ChatBlocks, kept = layoutID(item.id)
            if let r = readBlocks[kept], r.look == workersLook, r.turn == look.turn, r.text == t, r.read.shows.isEmpty == (look.only == nil) { read = r.read } else {
                read = ChatBlocks(t, look)
                readBlocks[kept] = (t, workersLook, look.turn, read)
            }
            let h = assistant(read, look: look, b: b, y: 0, width: w)
            return read.left == 0 ? h : b.othersLine(ChatFocus.lines(read.left), id: item.id, x: 0, y: h + 6 * s, width: w)
        case .tools(let calls):
            return tools(item.id, calls, look: look, b: b, x: indent, y: 0, width: w - indent)
        case .brief(let t):
            return note(title: "Brief from the Lead", subtitle: "sent when it started", star: true, body: t, b: b, x: 0, width: w)
        case .solanum(let t):
            let fromLead = t.hasPrefix("[From the Lead]")
            let body = String(t.dropFirst(fromLead ? "[From the Lead]".count : t.hasPrefix("[Solanum]") ? "[Solanum]".count : 0))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if fromLead { return note(title: "From the Lead", subtitle: nil, star: true, body: body, b: b, x: 0, width: w) }
            let notices = ChatCards.tabNotices(body)
            if !notices.isEmpty { return tabNotices(notices, id: item.id, b: b, x: indent, width: w - indent) }
            var report = ChatCards.report(body)
            if report.workers.isEmpty {
                if let n = ChatWorkers.note(body), let rgb = look.rgb(n.name) { return workerNote(n, rgb: rgb, look: look, b: b, x: indent, width: w - indent) }
                return note(title: nil, subtitle: nil, star: false, body: body, look: look, b: b, x: indent, width: w - indent)
            }
            // Several workers' reports: only the one's shown, and a line for the rest.
            let all = report.workers.count
            if let only = look.only, all > 1 { report.workers.removeAll { $0.name != only } }
            let h = self.report(report, id: item.id, look: look, b: b, x: indent, width: w - indent), left = all - report.workers.count
            return left == 0 ? h : b.othersLine(ChatFocus.reports(left), id: item.id, x: 0, y: h + 12 * s, width: w)
        case .plan(let plan):
            var y: Float = 0
            // What it's for, as Claude's message when it didn't say it first.
            if !plan.summary.isEmpty, !previousAssistant {
                var whole = look
                whole.only = nil
                y = assistant(ChatBlocks(plan.summary, whole), look: whole, b: b, y: 0, width: w) + 12 * s
                if !b.threads.isEmpty { b.thread(nil, from: y, to: y) }
            }
            return self.plan(plan, look: look, b: b, x: indent, y: y, width: w - indent)
        case .started(let names):
            return started(names, id: item.id, look: look, b: b, x: indent, width: w - indent)
        case .notice(let t):
            if let summary = summaries[item.id] { return compacted(summary, id: item.id, b: b, width: w) }
            let tw = b.p.width(t, pixels: ChatLook.small * s)
            b.text(t, x: (w - tw) / 2, y: 0, width: tw + 2, pixels: ChatLook.small * s, color: ChatLook.dim)
            return 18 * s
        case .output(let t):
            // Under the command it came from, at the right: Claude Code's "⎿" turned around, at the edge under the command's
            // bubble, and the text beside it, moved over as one block so its lines still line up with each other.
            let hook = 18 * s, from = b.mark
            let h = b.mono(t, x: w * 0.2, y: -4 * s, width: w * 0.8 - hook, color: ChatLook.dim, maxLines: 30) - 4 * s
            let lines = Array(b.ops[from...])
            let right = lines.map { op -> Float in
                if case let .mono(t, x, _, _, _, _) = op { return x + Float(t.count) * b.p.cellWidth } else { return 0 }
            }.max() ?? 0
            let dx = max(0, w - hook - right)
            b.replace(from: from, with: lines.map { op in
                if case let .mono(t, x, y, c, a, bold) = op { return .mono(t, x: x + dx, y: y, color: c, alpha: a, bold: bold) } else { return op }
            })
            let line = max(1, (1.2 * s).rounded()), edge = w - 4 * s, foot = -4 * s + b.p.cellHeight * 0.58
            b.fill(UIRect(x: edge - line, y: -6 * s, width: line, height: foot + 6 * s), ChatLook.dim, 1, radius: 0)
            b.fill(UIRect(x: edge - 8 * s, y: foot - line, width: 8 * s, height: line), ChatLook.dim, 1, radius: 0)
            return h
        }
    }

    /// Claude's mark, by its message.
    private func mark(_ b: ChatBuilder, y: Float) {
        if isCodex || isAgy { return b.add(.mark(agent, UIRect(x: 1 * b.s, y: y + 3 * b.s, width: 13 * b.s, height: 13 * b.s), alpha: 0.85)) }
        b.text("✻", x: 2 * b.s, y: y, width: 18 * b.s, pixels: 14 * b.s, flags: 1, color: ChatLook.claude)
    }

    private func assistant(_ t: ChatBlocks, look: ChatWorkerLook, b: ChatBuilder, y: Float, width w: Float) -> Float {
        mark(b, y: y)
        let indent = ChatLook.indent * b.s
        return y + b.markdown(t, x: indent, y: y, width: w - indent, workers: look, leads: true)
    }

    /// A message of yours, as the Mac's: its text in a bubble at the right, its pictures in a row under it (a click on a
    /// sent one shows it larger), as tall as the terminal draws them and each its own shape, the row scrolling sideways
    /// (Shift and the wheel) when they don't all fit. Each picture has its "Image #N" on it, Claude Code's number for it
    /// from the "[Image #N]" in the text, so the two can be matched. `solid` is 1 once sent (the accent's tint, a solid
    /// line), 0 while it's on its way (greyed and dashed, with what's happening to it under it), and between as it turns
    /// from one to the other; the same size either way, so it doesn't move when it turns solid.
    @discardableResult
    func userBubble(_ t: String, pictures: [String] = [], id: String? = nil, b: ChatBuilder, y: Float, width w: Float, solid: Float, label: String? = nil) -> Float {
        let s = b.s, px = ChatLook.body * s
        let longest = t.split(separator: "\n").map { b.p.width(String($0), pixels: px) }.max() ?? 0
        let tw = min(w * 0.72 - 28 * s, longest + 2)
        let hasText = !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var whole = UIRect(x: w, y: y, width: 0, height: 0)
        if hasText {
            let mark = b.mark, quoted = quotedText(t, b: b, room: w * 0.72 - 28 * s, shade: 0.5 + 0.5 * solid)
            let tw = quoted?.width ?? tw
            let h = quoted?.height ?? b.flow(MarkdownDoc.inline(t), x0: 0, width: tw, y: 0, pixels: px, color: ChatLook.fg, alpha: 0.5 + 0.5 * solid)
            // The text was flowed at 0; moved into the bubble.
            let textOps = Array(b.ops[mark...])
            let r = UIRect(x: w - tw - 28 * s, y: y, width: tw + 28 * s, height: h + 20 * s)
            func between(_ a: Float, _ b: Float) -> Float { a + (b - a) * solid }
            let ink = TerminalPalette.mix(TerminalPalette.accent, ChatLook.fg, solid)
            // Once sent, its corner by the edge it comes from is all but square; on its way, dashed, the dashes closing up as
            // it turns solid.
            let bubble: [ChatOp] = [.bubble(r, color: ink, fill: between(0.05, TerminalPalette.isDark ? 0.2 : 0.13), line: between(0.4, 0.35), radius: 14 * s,
                                            corner: between(14, 4) * s, dash: (4 + 18 * solid) * s, gap: 3 * (1 - solid) * s)]
            let dx = r.x + 14 * s, dy = r.y + 10 * s
            b.replace(from: mark, with: bubble + textOps.map { $0.moved(dx, dy) })
            whole = r
        }
        if !pictures.isEmpty {
            // The pictures' row, at the right like the bubble, as wide as they need up to most of the width.
            let ph = pictureRowHeight(pictures, b.p), gap = 6 * s
            let laid = ImageTokens.row(pictures.map { p -> (width: Double, height: Double) in
                let z = pictureSize(p, on: b.p.canvas)
                return (Double(z?.w ?? 0), Double(z?.h ?? 0))
            }, height: Double(ph), gap: Double(gap))
            let shownW = min(Float(laid.width), w - ChatLook.indent * s)
            let strip = UIRect(x: w - shownW, y: hasText ? whole.maxY + 6 * s : y, width: shownW, height: ph)
            let key = id ?? "pending." + t
            let numbers = ChatPictures.numbers(in: t)
            let overflow = Float(laid.width) - shownW
            let offset = Float(ImageTokens.clampScroll(Double(stripOffsets[key] ?? 0), content: laid.width, visible: Double(shownW)))
            stripOverflow[key] = overflow > 0.5 ? overflow : nil
            if overflow > 0.5 { b.hit("strip." + key, strip) }
            b.add(.clip(UIRect(x: strip.x, y: strip.y - 1, width: strip.width, height: strip.height + 2)))
            for (n, (path, place)) in zip(pictures, laid.xs).enumerated() {
                let tile = UIRect(x: strip.x + Float(place.x) - offset, y: strip.y, width: Float(place.width), height: ph)
                let seenX = max(tile.x, strip.x), seenMaxX = min(tile.maxX, strip.maxX)
                guard seenMaxX > seenX else { continue }
                let hid = id.map { "pic.\($0).\(n)" }
                b.add(.picture(path, tile, alpha: 0.5 + 0.5 * solid, hover: hid))
                if numbers.indices.contains(n) { b.add(.imageTag(numbers[n], tile)) }
                if let hid { b.hit(hid, UIRect(x: seenX, y: tile.y, width: seenMaxX - seenX, height: tile.height)) }
            }
            // While it scrolls: a thin bar along its foot, where the row's shown part is.
            if overflow > 0.5, stripScrolledAt[key] != nil {
                let knob = max(24 * s, shownW * shownW / Float(laid.width))
                let kx = strip.x + (shownW - knob) * offset / overflow
                let bar = UIRect(x: kx + 2 * s, y: strip.maxY - 8 * s, width: knob - 4 * s, height: 5 * s)
                b.fill(bar, 0x000000, TerminalPalette.isDark ? 0.55 : 0.4, radius: 2.5 * s)
                b.stroke(bar, 0xFFFFFF, 0.35, radius: 2.5 * s)
            }
            b.add(.clip(nil))
            whole = hasText ? UIRect(x: min(whole.x, strip.x), y: whole.y, width: w - min(whole.x, strip.x), height: strip.maxY - whole.y) : strip
        }
        guard let label else { return whole.maxY }
        let lw = min(w, b.p.width(label, pixels: 12 * s) + 2)
        b.text(label, x: whole.maxX - lw, y: whole.maxY + 3 * s, width: lw, pixels: 12 * s, color: ChatLook.dim)
        return whole.maxY + 20 * s
    }

    /// How tall the chat draws a row of pictures: as the terminal in this tab does (eight of its rows), no taller than the
    /// tallest of them, so a small one isn't blown up and the two views match (Core's ImageTokens).
    func pictureRowHeight(_ paths: [String], _ p: ChatPaint) -> Float {
        let tallest = paths.compactMap { pictureSize($0, on: p.canvas)?.h }.max().map { Double($0 * p.s) } ?? .infinity
        return Float(ImageTokens.thumbnailHeight(cell: Double(p.cellHeight), tallest: tallest)).rounded()
    }

    /// A row of pictures moved sideways by `dx` (within its ends), its bar shown, then faded.
    func scrollStrip(_ key: String, by dx: Float) {
        guard let most = stripOverflow[key] else { return }
        stripOffsets[key] = max(0, min(most, (stripOffsets[key] ?? 0) + dx))
        let at = Date()
        stripScrolledAt[key] = at
        invalidate()
        later(1) { [weak self] in
            guard let self, self.stripScrolledAt[key] == at else { return }
            self.stripScrolledAt[key] = nil
            self.invalidate()
        }
    }

    /// The width the conversation is laid out at. While the tab's width keeps changing (the window dragged to a new size)
    /// it follows only every 48 points, and exactly once the width has been still a moment; in between, the conversation
    /// is clipped or a little short of the edge. Laid out at each step, a long one (Markdown, code, pictures) made the drag
    /// drop frames, as it did on the Mac. A change on its own is followed at once.
    func layoutWidth(_ width: Float) -> Float {
        let now = Date(), settle = 0.3
        if width != widthSeen {
            if laidWidth == 0 || now.timeIntervalSince(widthChangedAt) > settle { laidWidth = width }
            widthSeen = width
            widthChangedAt = now
            later(settle) { [weak self] in
                guard let self, Date().timeIntervalSince(self.widthChangedAt) >= settle - 0.01, self.laidWidth != self.widthSeen else { return }
                self.invalidate()
            }
        }
        if abs(width - laidWidth) >= 48 * scale || now.timeIntervalSince(widthChangedAt) >= settle - 0.01 { laidWidth = width }
        return laidWidth
    }

    /// Where Claude Code compacted the conversation, as on the Mac: a line across with a pill in it that opens what it kept
    /// (its summary, which Claude goes on from), rather than that summary shown as a message of yours.
    private func compacted(_ summary: String, id itemID: String, b: ChatBuilder, width w: Float) -> Float {
        let s = b.s, id = "compact." + itemID, open = openCalls.contains(id)
        let label = "Conversation compacted", hint = open ? "Hide summary" : "Show summary"
        let lw = b.p.width(label, pixels: ChatLook.small * s), hw = b.p.width(hint, pixels: ChatLook.small * s)
        let pw = 30 * s + lw + 14 * s + hw + 22 * s
        let pill = UIRect(x: ((w - pw) / 2).rounded(), y: 0, width: pw, height: 24 * s)
        b.fill(UIRect(x: 0, y: pill.midY - 0.5 * s, width: max(0, pill.x - 10 * s), height: s), ChatLook.fg, 0.1)
        b.fill(UIRect(x: pill.maxX + 10 * s, y: pill.midY - 0.5 * s, width: max(0, w - pill.maxX - 10 * s), height: s), ChatLook.fg, 0.1)
        b.fill(pill, ChatLook.fg, 0.05, radius: 12 * s, hover: id, hoverAlpha: 0.09)
        b.stroke(pill, ChatLook.fg, 0.1, radius: 12 * s)
        b.icon(0xE895, UIRect(x: pill.x + 10 * s, y: pill.y, width: 14 * s, height: pill.height), pixels: 9.5 * s, color: ChatLook.dim)
        let ty = (pill.y + (pill.height - b.lineHeight(ChatLook.small * s)) / 2).rounded()
        b.text(label, x: pill.x + 30 * s, y: ty, width: lw + 2, pixels: ChatLook.small * s, color: ChatLook.dim)
        b.text(hint, x: pill.x + 44 * s + lw, y: ty, width: hw + 2, pixels: ChatLook.small * s, color: TerminalPalette.accent)
        b.icon(open ? 0xE70D : 0xE76C, UIRect(x: pill.maxX - 18 * s, y: pill.y, width: 10 * s, height: pill.height), pixels: 8 * s, color: ChatLook.dim)
        b.hit(id, pill)
        guard open else { return pill.maxY + 8 * s }
        let top = pill.maxY + 10 * s, mark = b.mark
        b.text("What Claude kept of the conversation before it", x: 18 * s, y: top + 12 * s, width: w - 36 * s, pixels: ChatLook.body * s, flags: 1)
        let h = b.markdown(summary, x: 18 * s, y: top + 40 * s, width: w - 36 * s)
        b.insert(b.plainCard(UIRect(x: 0, y: top, width: w, height: 40 * s + h + 14 * s)), at: mark)
        return top + 40 * s + h + 22 * s
    }

    /// A message from Solanum or the Lead that isn't a report: its badge or title, and the text, in a card.
    private func note(title: String?, subtitle: String?, star: Bool, body: String, look: ChatWorkerLook? = nil, b: ChatBuilder, x: Float, width w: Float) -> Float {
        let s = b.s, inner = w - 36 * s, mark = b.mark
        if let title {
            var tx = x + 18 * s
            if star {
                b.icon(0xE734, UIRect(x: tx, y: 13 * s, width: 14 * s, height: 20 * s), pixels: 12 * s)
                tx += 22 * s
            }
            let tw = b.text(title, x: tx, y: 13 * s, width: inner, pixels: ChatLook.body * s, flags: 1)
            if let subtitle { b.text(subtitle, x: tx + tw + 8 * s, y: 14.5 * s, width: inner - tw - 30 * s, pixels: 12 * s, color: ChatLook.dim) }
        } else {
            b.solanumBadge(x: x + 18 * s, y: 13 * s)
        }
        let h = b.markdown(body, x: x + 18 * s, y: 44 * s, width: inner, workers: look)
        let r = UIRect(x: x, y: 0, width: w, height: 44 * s + h + 14 * s)
        b.insert(b.plainCard(r), at: mark)
        return r.maxY
    }

    /// What a worker tells the Lead, or asks: a card in its color, headed by its chip.
    private func workerNote(_ n: ChatWorkers.Note, rgb: UInt32, look: ChatWorkerLook, b: ChatBuilder, x: Float, width w: Float) -> Float {
        let s = b.s, inner = w - 40 * s, mark = b.mark
        var y = 14 * s
        let chip = b.chip(n.name, look, x: x + 20 * s, y: y, maxWidth: inner * 0.6)
        stateWord(n.kind == .asks ? "Asks" : "Says", dot: n.kind == .asks ? AgentStatus.waiting.rgb : nil, b: b, x: x + 30 * s + chip, y: y)
        y += 31 * s
        y += b.markdown(n.text, x: x + 20 * s, y: y, width: inner, workers: look)
        let r = UIRect(x: x, y: 0, width: w, height: y + 14 * s)
        b.insert(b.workerCard(r, rgb), at: mark)
        return r.maxY
    }

    /// A state in a card's header, beside the worker's chip: its round dot, and the word. Returns its width.
    @discardableResult
    private func stateWord(_ word: String, dot: UInt32?, alpha: Float = 0.88, b: ChatBuilder, x: Float, y: Float) -> Float {
        let s = b.s, px = ChatLook.small * s, high = ChatPaint.chipHeight(tag: false) * s, from: Float = dot == nil ? 0 : 14 * s
        if let dot { b.dot(dot, x: x, midY: y + high / 2) }
        return from + b.text(word, x: x + from, y: y + (high - b.lineHeight(px)) / 2, width: 200 * s, pixels: px, color: ChatLook.fg, alpha: alpha)
    }

    // MARK: Tool calls

    private func tools(_ itemID: String, _ calls: [ChatTool], look: ChatWorkerLook, b: ChatBuilder, x: Float, y y0: Float, width w: Float) -> Float {
        let s = b.s, cw = b.p.cellWidth, ch = b.p.cellHeight
        let single = calls.count == 1 ? calls[0] : nil
        let id = single.map { "call." + $0.id } ?? "group." + itemID
        let open = single.map { openCalls.contains($0.id) } ?? openGroups.contains(itemID)
        let failed = calls.filter(\.failed).count
        let pendingCall = calls.contains { $0.result == nil }
        var label = single?.summary ?? ChatLog.groupSummary(calls)
        if single == nil, failed > 0 { label += " · \(failed) failed" }
        let stats = single.flatMap { $0.added + $0.removed > 0 ? (" · +\($0.added)", " −\($0.removed)") : nil }
        let statCells = stats.map { $0.0.count + $0.1.count } ?? 0
        let cells = min(label.count, max(Int((w - 60 * s) / max(cw, 1)) - statCells, 4))
        let shown = cells < label.count ? String(label.prefix(max(cells - 1, 1))) + "…" : label
        let r = UIRect(x: x, y: y0, width: Float(shown.count + statCells) * cw + 52 * s, height: max(26 * s, ch + 8 * s))
        b.fill(r, ChatLook.fg, 0.05, radius: 7 * s, hover: id, hoverAlpha: 0.09)
        b.stroke(r, ChatLook.fg, 0.08, radius: 7 * s)
        b.dot(failed > 0 ? ChatLook.red : pendingCall ? ChatLook.dim : ChatLook.green, x: r.x + 11 * s, midY: r.midY)
        let ty = r.y + (r.height - ch) / 2
        // (Under its names, which go to their workers.)
        b.hit(id, r)
        b.mono(shown, naming: look.names.isEmpty ? [] : calls.flatMap(\.workers), look, x: r.x + 26 * s, y: ty, alpha: 0.8)
        if let (a, d) = stats {
            let sx = r.x + 26 * s + Float(shown.count) * cw
            b.add(.mono(a, x: sx, y: ty, color: ChatLook.green, alpha: 1, bold: false))
            b.add(.mono(d, x: sx + Float(a.count) * cw, y: ty, color: ChatLook.red, alpha: 1, bold: false))
        }
        b.icon(open ? 0xE70D : 0xE76C, UIRect(x: r.maxX - 20 * s, y: r.y, width: 12 * s, height: r.height), pixels: 8.5 * s, color: ChatLook.dim)
        var y = r.maxY + 4 * s
        if let c = single {
            if open { y = result(c, b: b, x: x + 14 * s, y: y, width: w - 14 * s) }
            return y
        }
        guard open else { return y }
        for c in calls {
            let cid = "call." + c.id
            let cr = UIRect(x: x + 14 * s, y: y, width: w - 14 * s, height: max(22 * s, ch + 4 * s))
            b.fill(cr, ChatLook.fg, 0, radius: 5 * s, hover: cid, hoverAlpha: 0.06)
            b.dot(c.failed ? ChatLook.red : c.result == nil ? ChatLook.dim : ChatLook.green, x: cr.x + 6 * s, midY: cr.midY)
            var right: Float = 0
            let cy = cr.y + (cr.height - ch) / 2
            if c.added + c.removed > 0 {
                let a = "+\(c.added)", d = " −\(c.removed)"
                right = Float(a.count + d.count) * cw + 6 * s
                b.add(.mono(a, x: cr.maxX - right, y: cy, color: ChatLook.green, alpha: 1, bold: false))
                b.add(.mono(d, x: cr.maxX - right + Float(a.count) * cw, y: cy, color: ChatLook.red, alpha: 1, bold: false))
            }
            let fit = max(Int((cr.width - 26 * s - right) / max(cw, 1)), 4)
            b.hit(cid, cr)
            b.mono(c.summary.count > fit ? String(c.summary.prefix(fit - 1)) + "…" : c.summary, naming: look.names.isEmpty ? [] : c.workers, look,
                   x: cr.x + 20 * s, y: cy, alpha: 0.85)
            y = cr.maxY + 1 * s
            if openCalls.contains(c.id) { y = result(c, b: b, x: x + 34 * s, y: y, width: w - 34 * s) }
        }
        return y
    }

    /// A call's result: its first 14 lines (all of them on asking), wrapped.
    private func result(_ c: ChatTool, b: ChatBuilder, x: Float, y: Float, width w: Float) -> Float {
        guard let res = c.result else { return y }
        let s = b.s
        let all = res.split(separator: "\n", omittingEmptySubsequences: false)
        let whole = fullResults.contains(c.id)
        let more = all.count > 14 && !whole
        let mark = b.mark
        let h = b.mono((whole ? Array(all) : Array(all.prefix(14))).joined(separator: "\n"), x: x + 8 * s, y: y + 5 * s, width: w - 16 * s, color: ChatLook.dim)
        var bottom = y + h + 10 * s
        if more {
            b.link("Show all \(all.count) lines", id: "all." + c.id, x: x + 8 * s, y: bottom - 4 * s, pixels: 12 * s)
            bottom += 20 * s
        }
        b.insert([.fill(UIRect(x: x, y: y, width: w, height: bottom - y), color: ChatLook.fg, alpha: 0.05, radius: 6 * s, hover: nil, hoverAlpha: 0)], at: mark)
        return bottom + 6 * s
    }

    /// What Solanum told Claude about tabs it opened: a line each, as a tool call's, in green or red; a click shows all
    /// of what was sent.
    private func tabNotices(_ notices: [ChatCards.TabNotice], id itemID: String, b: ChatBuilder, x: Float, width w: Float) -> Float {
        let s = b.s, cw = b.p.cellWidth, ch = b.p.cellHeight
        var y: Float = 0
        for (n, t) in notices.enumerated() {
            let id = "notice.\(itemID).\(n)"
            let failed = !t.ended && (t.exit ?? 0) != 0
            let title = t.title.isEmpty ? t.tab : t.title, outcome = " · " + t.outcome
            let cmd = t.command.map { "  " + ($0.split(separator: "\n").first.map(String.init) ?? $0) } ?? ""
            let room = max(Int((w - 94 * s) / max(cw, 1)) - title.count - outcome.count, 0)
            let shownCmd = String(cmd.prefix(room))
            let r = UIRect(x: x, y: y, width: Float(title.count + outcome.count + shownCmd.count) * cw + 74 * s, height: max(26 * s, ch + 8 * s))
            b.fill(r, ChatLook.fg, 0.05, radius: 7 * s, hover: id, hoverAlpha: 0.09)
            b.stroke(r, ChatLook.fg, 0.08, radius: 7 * s)
            b.icon(0xE737, UIRect(x: r.x + 8 * s, y: r.y, width: 14 * s, height: r.height), pixels: 10 * s, color: ChatLook.dim)
            b.dot(t.ended ? ChatLook.dim : failed ? ChatLook.red : ChatLook.green, x: r.x + 30 * s, midY: r.midY)
            var tx = r.x + 44 * s
            let ty = r.y + (r.height - ch) / 2
            b.add(.mono(title, x: tx, y: ty, color: ChatLook.fg, alpha: 0.9, bold: true))
            tx += Float(title.count) * cw
            b.add(.mono(outcome, x: tx, y: ty, color: failed ? ChatLook.red : ChatLook.dim, alpha: 1, bold: false))
            tx += Float(outcome.count) * cw
            if !shownCmd.isEmpty { b.add(.mono(shownCmd, x: tx, y: ty, color: ChatLook.dim, alpha: 0.75, bold: false)) }
            b.icon(openCalls.contains(id) ? 0xE70D : 0xE76C, UIRect(x: r.maxX - 20 * s, y: r.y, width: 12 * s, height: r.height), pixels: 8.5 * s, color: ChatLook.dim)
            b.hit(id, r)
            y = r.maxY + 4 * s
            if openCalls.contains(id) {
                let mark = b.mark
                let h = b.mono("[Solanum] " + t.text, x: x + 22 * s, y: y + 6 * s, width: w - 30 * s, color: ChatLook.dim)
                b.insert([.fill(UIRect(x: x + 14 * s, y: y, width: w - 14 * s, height: h + 12 * s), color: ChatLook.fg, alpha: 0.05, radius: 6 * s, hover: nil, hoverAlpha: 0)], at: mark)
                y += h + 18 * s
            }
        }
        return y
    }

    // MARK: Cards

    /// A Lead's proposed split: a row for each worker (its name, where it works, why it's a worker), one for what the
    /// Lead keeps, and Start, Keep it all here, Edit plan.
    private func plan(_ plan: ChatPlan, look: ChatWorkerLook, b: ChatBuilder, x: Float, y y0: Float, width w: Float) -> Float {
        let s = b.s, inner = w - 40 * s, mark = b.mark, state = planState[plan.id]
        let nameW = max(92 * s, (plan.workers.map { Float($0.name.count) * b.p.cellWidth }.max() ?? 0) + 18 * s)
        var y = y0 + 16 * s
        let tw = b.text("Plan", x: x + 20 * s, y: y, width: inner, pixels: ChatLook.body * s, flags: 1)
        b.text(ChatText.planSubtitle(plan), x: x + 28 * s + tw, y: y + 1.5 * s, width: inner - tw, pixels: ChatLook.small * s, color: ChatLook.dim)
        y += 32 * s
        func row(_ name: String, ink: UInt32 = ChatLook.fg, badge: () -> Float, reason: String) {
            b.add(.mono(name, x: x + 20 * s, y: y + (20 * s - b.p.cellHeight) / 2, color: ink, alpha: 1, bold: true))
            b.nameHit(name, look, UIRect(x: x + 20 * s, y: y, width: Float(name.count) * b.p.cellWidth, height: 20 * s))
            let bw = badge()
            b.text(reason, x: x + 20 * s + nameW + bw + 12 * s, y: y, width: max(0, inner - nameW - bw - 12 * s), pixels: ChatLook.small * s, color: ChatLook.dim)
        }
        // Each worker on a line, as the Mac's: where it works (its own worktree and branch, or the Lead's folder and its
        // files, Core's words) and why it's a worker of its own.
        for wk in plan.workers {
            let chip = ChatText.planChip(wk, in: plan)
            row(wk.name, ink: look.ink(wk.name), badge: {
                b.badge(chip.text, glyph: chip.own ? 0xE8CB : 0xF57C, color: chip.own ? 0xE8B93C : 0x78AAFF, x: x + 20 * s + nameW, y: y,
                        maxWidth: max(120 * s, (inner - nameW) * 0.55))
            }, reason: ChatText.why(wk))
            y += 30 * s
        }
        if !plan.keep.isEmpty {
            row("Lead", badge: { b.badge("kept here", color: nil, x: x + 20 * s + nameW, y: y) }, reason: plan.keep.replacingOccurrences(of: "\n", with: " "))
            y += 30 * s
        }
        y += 4 * s
        if let state {
            b.text(state, x: x + 20 * s, y: y + 2 * s, width: inner, pixels: ChatLook.small * s)
            y += 24 * s
        } else if plan.answered {
            b.text("Answered", x: x + 20 * s, y: y + 2 * s, width: inner, pixels: ChatLook.small * s, color: ChatLook.dim)
            y += 24 * s
        } else {
            var bx = x + 20 * s
            let n = plan.workers.count
            bx += b.button("Start \(n) worker\(n == 1 ? "" : "s")", id: "plan.start." + plan.id, x: bx, y: y, height: 30 * s, style: .primary) + 8 * s
            bx += b.button("Keep it all here", id: "plan.keep." + plan.id, x: bx, y: y, height: 30 * s, style: .secondary) + 8 * s
            b.button("Edit plan", id: "plan.edit." + plan.id, x: bx, y: y, height: 30 * s, style: .secondary)
            y += 30 * s
        }
        let r = UIRect(x: x, y: y0, width: w, height: y + 18 * s - y0)
        b.insert(b.plainCard(r), at: mark)
        return r.maxY
    }

    /// The user started a plan from its card: its workers, each with its state's dot (a click goes to its tab).
    private func started(_ names: [String], id: String, look: ChatWorkerLook, b: ChatBuilder, x: Float, width w: Float) -> Float {
        let s = b.s, mark = b.mark, live = liveWorkers
        var y = 16 * s, tx = x + 18 * s
        tx += b.solanumBadge(x: tx, y: y) + 10 * s
        let title = "Started \(names.count) worker\(names.count == 1 ? "" : "s")"
        // Undo at its right, while any of them is still in the project (pressed once, it asks); or what became of them.
        var right: Float = 0
        if let state = startedState[id] {
            right = b.p.width(state, pixels: ChatLook.small * s) + 4 * s
            b.text(state, x: x + w - 16 * s - right, y: y + 1.5 * s, width: right, pixels: ChatLook.small * s, color: ChatLook.dim)
        } else if !names.filter(live.contains).isEmpty {
            let armed = arming == "undo." + id
            right = b.button(armed ? "Stop them and discard their work?" : "Undo", id: "undo." + id, x: x + w - 16 * s, y: y - 4 * s, height: 28 * s,
                             style: armed ? .danger : .secondary, rightAligned: true)
        }
        tx += b.text(title, x: tx, y: y, width: w - (tx - x) - right - 24 * s, pixels: ChatLook.body * s, flags: 1) + 8 * s
        b.text("in tabs beside this one", x: tx, y: y + 1.5 * s, width: max(0, x + w - 24 * s - right - tx), pixels: ChatLook.small * s, color: ChatLook.dim)
        y += 34 * s
        var cx = x + 18 * s
        for name in names {
            let cw = b.p.width(name, pixels: ChatLook.small * s, flags: look.rgb(name) == nil ? 0 : 1) + 34 * s
            if cx + cw > x + w - 16 * s, cx > x + 18 * s { cx = x + 18 * s; y += 34 * s }
            // (A click shows only what's about it, as on its name anywhere; one without a color goes to its tab.)
            let r = UIRect(x: cx, y: y, width: cw, height: 26 * s), named = look.rgb(name) != nil, id = (named ? Self.nameID : "thread.") + name
            b.fill(r, ChatLook.fg, 0.05, radius: 13 * s, hover: named || live.contains(name) ? id : nil, hoverAlpha: 0.1)
            b.stroke(r, ChatLook.fg, 0.12, radius: 13 * s)
            b.dot(workerPane(name)?.agent?.status.rgb ?? ChatLook.dim, x: r.x + 11 * s, midY: r.midY)
            b.text(name, x: r.x + 24 * s, y: r.y + (r.height - b.lineHeight(ChatLook.small * s)) / 2, width: cw - 26 * s, pixels: ChatLook.small * s,
                   flags: look.rgb(name) == nil ? 0 : 1, color: look.ink(name))
            if named { b.nameHit(name, look, r) } else if live.contains(name) { b.hit(id, r) }
            cx += cw + 8 * s
        }
        let r = UIRect(x: x, y: 0, width: w, height: y + 26 * s + 16 * s)
        b.insert(b.plainCard(r), at: mark)
        return r.maxY
    }

    /// Workers' reports. One worker's is a card in its color, headed by its chip; several share a plain one, each with its
    /// chip over its part and its line beside it. For each, its branch and lines, the facts, its last message, and Merge,
    /// Diff, Open worker and Discard (or what became of it), and Filter to it.
    private func report(_ report: ChatCards.Report, id: String, look: ChatWorkerLook, b: ChatBuilder, x: Float, width w: Float) -> Float {
        let s = b.s, inner = w - 40 * s, mark = b.mark, left = x + 20 * s
        let names = report.workers.map(\.name)
        let running = ChatCards.stillRunning(liveWorkers.filter { !names.contains($0) && workerPane($0)?.agent?.status == .working }.sorted())
        func notes(_ y: Float) -> Float {
            report.notes.isEmpty ? 0 : b.markdown(report.notes, x: left, y: y, width: inner, color: ChatLook.dim, pixels: ChatLook.small * s, workers: look) + 8 * s
        }
        if names.count == 1, let rgb = look.rgb(names[0]) {
            var y = 14 * s
            y += reportHeader(report.workers[0], note: running, look: look, b: b, x: left, y: y, width: inner) + 7 * s
            y += notes(y)
            y = reportBody(report.workers[0], id: id, look: look, b: b, x: left, y: y, width: inner)
            let r = UIRect(x: x, y: 0, width: w, height: y + 10 * s)
            b.insert(b.workerCard(r, rgb), at: mark)
            return r.maxY
        }
        var y = 16 * s, tx = left
        tx += b.solanumBadge(x: tx, y: y) + 10 * s
        let n = names.count
        tx += b.text(n == 1 ? "\(names[0]) finished" : "\(n) workers finished", x: tx, y: y, width: inner - (tx - x), pixels: ChatLook.body * s, flags: 1) + 10 * s
        if let running {
            b.text(running, x: tx, y: y + 1.5 * s, width: max(0, x + w - 20 * s - tx), pixels: ChatLook.small * s, color: ChatLook.dim)
        }
        y += 30 * s
        y += notes(y)
        for wk in report.workers {
            b.fill(UIRect(x: left, y: y, width: inner, height: max(1, s.rounded())), ChatLook.fg, 0.1)
            y += 14 * s
            let top = y
            y += reportHeader(wk, note: nil, look: look, b: b, x: left, y: y, width: inner) + 7 * s
            y = reportBody(wk, id: id, look: look, b: b, x: left, y: y, width: inner)
            if n > 1, look.rgb(wk.name) != nil {
                // (The card's own heading is nobody's.)
                if b.threads.isEmpty { b.thread(nil, from: 0, to: top) }
                b.thread(wk.name, from: top, to: y - 6 * s)
            }
            y += 4 * s
        }
        if !b.threads.isEmpty { b.thread(nil, from: y, to: y) }
        let r = UIRect(x: x, y: 0, width: w, height: y + 10 * s)
        b.insert(n == 1 ? b.tintedCard(r, AgentStatus.done.rgb) : b.plainCard(r), at: mark)
        return r.maxY
    }

    /// A report's first row: the worker's chip, its state's dot, its branch and the lines it changed (the branch on a line
    /// of its own when there's no room for it), and `note` at the right where it fits. Returns its height.
    private func reportHeader(_ wk: ChatCards.Report.Worker, note: String?, look: ChatWorkerLook, b: ChatBuilder, x: Float, y: Float, width w: Float) -> Float {
        let s = b.s, high = ChatPaint.chipHeight(tag: false) * s, state = workerState[wk.name]
        var nx = x + b.chip(wk.name, look, x: x, y: y, maxWidth: w * 0.6) + 10 * s
        // Once it's left the project, that rather than that it finished.
        let gone = look.gone[wk.name]
        let dot = gone != nil || state == "Discarded" ? ChatLook.dim : state == "Merged" ? TerminalPalette.accent : AgentStatus.done.rgb
        nx += stateWord(gone?.word ?? "Finished", dot: dot, alpha: gone == nil ? 0.88 : 0.6, b: b, x: nx, y: y) + 10 * s
        // Its branch, dim, after its symbol; or that it works in the Lead's folder.
        let place = wk.branch ?? (wk.shared ? "Lead's folder" : nil), px = 11.5 * s
        let added = "+\(wk.added)", removed = "\u{2212}\(wk.removed)", changed = wk.added + wk.removed > 0
        let addedW = b.p.width(added, pixels: 13 * s, flags: 1), removedW = b.p.width(removed, pixels: 13 * s, flags: 1)
        let statsW = changed ? addedW + 5 * s + removedW : 0
        var height = high
        func branch(_ t: String, x bx: Float, y by: Float, width bw: Float) {
            b.icon(wk.branch != nil ? 0xE8CB : 0xF57C, UIRect(x: bx, y: by, width: 12 * s, height: high), pixels: 10 * s, color: ChatLook.dim)
            let lh = b.lineHeight(px)
            b.text(t, x: bx + 17 * s, y: by + (high - lh) / 2, width: bw - 17 * s, pixels: px, flags: 4, color: ChatLook.dim)
        }
        if let place {
            let bw = 17 * s + b.p.width(place, pixels: px, flags: 4) + 2
            if nx + bw + (changed ? 10 * s + statsW : 0) <= x + w {
                branch(place, x: nx, y: y, width: bw)
                nx += bw + 10 * s
            } else {
                branch(place, x: x, y: y + high + 2 * s, width: w)
                height += high + 2 * s
            }
        }
        if changed {
            let ty = y + (high - b.lineHeight(13 * s)) / 2
            b.text(added, x: nx, y: ty, width: addedW + 2, pixels: 13 * s, flags: 1, color: ChatLook.green)
            b.text(removed, x: nx + addedW + 5 * s, y: ty, width: removedW + 2, pixels: 13 * s, flags: 1, color: ChatLook.red)
            nx += statsW + 10 * s
        }
        if let note {
            let nw = b.p.width(note, pixels: ChatLook.small * s)
            if nx + nw <= x + w {
                b.text(note, x: x + w - nw, y: y + (high - b.lineHeight(ChatLook.small * s)) / 2, width: nw + 2, pixels: ChatLook.small * s, color: ChatLook.dim)
            }
        }
        return height
    }

    /// A report's facts, its last message, and what to do about it. Returns where it ends.
    private func reportBody(_ wk: ChatCards.Report.Worker, id: String, look: ChatWorkerLook, b: ChatBuilder, x: Float, y y0: Float, width w: Float) -> Float {
        let s = b.s, name = wk.name
        var y = y0
        let facts = ChatCards.factsLine(wk)
        if !facts.isEmpty { y += b.wrapped(facts, x: x, y: y, width: w, pixels: ChatLook.small * s, color: ChatLook.dim) + 6 * s }
        if !wk.summary.isEmpty {
            // Its first paragraph; the rest on asking.
            let key = id + "." + name
            let paras = wk.summary.components(separatedBy: "\n\n")
            let whole = fullSummaries.contains(key) || paras.count == 1
            y += b.markdown(whole ? wk.summary : paras[0], x: x, y: y, width: w, workers: look) + 10 * s
            if !whole {
                b.link("Show the rest", id: "more." + key, x: x, y: y, pixels: ChatLook.small * s)
                y += 24 * s
            }
        }
        // Its buttons, the last but Discard showing only what's about it, here, whether or not it's still around.
        let filters = look.rgb(name) != nil, state = workerState[name]
        var buttons: [(title: String, id: String, style: ChatButtonStyle)] = []
        if state == nil, liveWorkers.contains(name) {
            if wk.branch != nil, wk.commits > 0, wk.mergeable { buttons.append(("Merge into " + (wk.into ?? "your branch"), "merge." + name, .primary)) }
            buttons.append(("Diff", "diff." + name, .secondary))
            buttons.append((ChatFocus.openWorker, "thread." + name, .secondary))
            if wk.branch != nil { buttons.append((arming == name ? "Discard its work?" : "Discard", "discard." + name, arming == name ? .danger : .plain)) }
        }
        func width(_ title: String) -> Float { b.p.width(title, pixels: 12.5 * s, flags: 1).rounded(.up) + 28 * s }
        var bx = x
        if let state {
            let sw = b.p.width(state, pixels: ChatLook.small * s)
            b.text(state, x: x, y: y + (filters ? 5 : 4) * s, width: w, pixels: ChatLook.small * s)
            if filters { bx += min(sw, w) + 14 * s }
        }
        if filters {
            // Without its name where there's no room for that.
            let shown = focus == name, long = ChatFocus.filterTo(name, shown: shown, short: false)
            let short = buttons.reduce(bx - x + width(long)) { $0 + width($1.title) + 8 * s } > w
            buttons.insert((ChatFocus.filterTo(name, shown: shown, short: short), "filter." + name, .secondary), at: wk.branch != nil && !buttons.isEmpty ? buttons.count - 1 : buttons.count)
        }
        for button in buttons {
            // On another line when that's still too much.
            if bx > x, bx + width(button.title) > x + w { bx = x; y += 34 * s }
            bx += b.button(button.title, id: button.id, x: bx, y: y, height: 28 * s, style: button.style) + 8 * s
        }
        return y + (!buttons.isEmpty ? 34 : state != nil ? 28 : 0) * s
    }

    /// A question Claude Code is asking on its screen, as the Mac's card (Core's ChatAsk reads it). A permission is what
    /// Claude wants to do, the command or file in a box, and its options in a row in a few words; AskUserQuestion is its
    /// header chip, the question, and an option a row, each with what it means under it; another menu, its text and an
    /// option a row; nothing to read, Answer in the Terminal. Answered from here, the answer shows in place of the options
    /// until Claude Code moves on.
    private func drawQuestion(_ q: ChatAsk.Question, b: ChatBuilder, x: Float, y y0: Float, width w: Float) -> Float {
        let s = b.s, inner = w - 40 * s, mark = b.mark
        let who = workerName ?? agentName
        let answer = answering.flatMap { $0.question == q ? $0.answer : nil }
        // About one worker, going by its text: its chip over the rest, and its line beside the card.
        let about = questionWorker(q)
        func card(_ bottom: Float) -> Float {
            let r = UIRect(x: x, y: y0, width: w, height: bottom - y0)
            if let about {
                if y0 > 0 { b.thread(nil, from: 0, to: y0) }
                b.thread(about, from: y0, to: bottom)
                b.thread(nil, from: bottom, to: bottom)
            }
            b.insert(b.tintedCard(r, AgentStatus.waiting.rgb), at: mark)
            return r.maxY
        }
        var y = y0 + 16 * s
        if let about {
            b.chip(about, workerLook(), x: x + 20 * s, y: y - 2 * s, maxWidth: inner)
            y += 30 * s
        }
        // What it's about: a permission's sentence, the question's own words, or "Claude is asking".
        let title: String
        if q.kind == .permission, let action = q.action { title = "\(who) wants to \(action)" }
        else if !q.title.isEmpty { title = q.title }
        else { title = q.options.isEmpty ? "\(agent.name) is waiting for you in the terminal" : "\(who) is asking" }
        if q.kind == .choice {
            // AskUserQuestion: who's asking, and its header chip, over the question.
            b.dot(AgentStatus.waiting.rgb, x: x + 20 * s, midY: y + 10 * s)
            let lw = b.text("\(who) asks", x: x + 34 * s, y: y, width: inner - 14 * s, pixels: ChatLook.small * s, color: ChatLook.dim)
            if !q.header.isEmpty {
                b.badge(q.header, color: AgentStatus.waiting.rgb, x: x + 44 * s + lw, y: y, maxWidth: max(0, inner - lw - 30 * s))
            }
            y += 28 * s
            y += b.wrapped(title, x: x + 20 * s, y: y, width: inner, pixels: ChatLook.body * s, flags: 1) + 10 * s
        } else {
            b.dot(AgentStatus.waiting.rgb, x: x + 20 * s, midY: y + 10 * s)
            y += max(20 * s, b.wrapped(title, x: x + 34 * s, y: y, width: inner - 14 * s, pixels: ChatLook.body * s, flags: 1)) + 10 * s
        }
        if !q.code.isEmpty {
            let codeMark = b.mark
            let ch = b.mono(q.code.joined(separator: "\n"), x: x + 34 * s, y: y + 11 * s, width: inner - 28 * s)
            let box = UIRect(x: x + 20 * s, y: y, width: inner, height: ch + 22 * s)
            b.insert([.fill(box, color: TerminalPalette.isDark ? 0x000000 : ChatLook.fg, alpha: TerminalPalette.isDark ? 0.3 : 0.06, radius: 8 * s, hover: nil, hoverAlpha: 0)], at: codeMark)
            y = box.maxY + 12 * s
        }
        if !q.context.isEmpty { y += b.wrapped(q.context, x: x + 20 * s, y: y, width: inner, pixels: ChatLook.small * s, color: ChatLook.dim) + 12 * s }
        if q.kind == .other, q.title.isEmpty || q.options.isEmpty {
            // Read no other way: what's on screen above it.
            for l in q.text where l != q.title {
                if l.isEmpty { y += 8 * s; continue }
                y += b.mono(l, x: x + 20 * s, y: y, width: inner, alpha: 0.85) + 2 * s
            }
            y += 8 * s
        }
        if let answer {
            // Answered: what was picked, in place of the options, until Claude Code moves on.
            let bw = b.badge(answer, glyph: 0xE73E, color: TerminalPalette.accent, x: x + 20 * s, y: y + 2 * s, maxWidth: inner)
            b.text("Sent to \(agent.name)", x: x + 30 * s + bw, y: y + 2 * s, width: max(0, inner - bw - 10 * s), pixels: ChatLook.small * s, color: ChatLook.dim)
            return card(y + 40 * s)
        }
        if q.options.isEmpty {
            // Nothing to press here: the way to answer, as a button.
            b.button("Answer in the Terminal", id: "terminal", x: x + 20 * s, y: y, height: 30 * s, style: .primary)
            return card(y + 46 * s)
        }
        if q.kind == .permission {
            // Its options in a row (onto another when they don't fit), the first the main one.
            var bx = x + 20 * s
            for (i, o) in q.options.enumerated() {
                let short = ChatCards.shortLabel(o.label)
                let bw = b.p.width(short, pixels: 12.5 * s, flags: 1).rounded(.up) + 28 * s
                if bx + bw > x + w - 20 * s, bx > x + 20 * s { bx = x + 20 * s; y += 36 * s }
                bx += b.button(short, id: "answer." + o.key, x: bx, y: y, height: 30 * s, style: i == 0 ? .primary : .secondary) + 8 * s
            }
            y += 42 * s
        } else {
            // An option a row: its number, its words, and under them what it means.
            let labelPx = (q.kind == .choice ? 13.5 : ChatLook.body) * s, labelH = b.lineHeight(labelPx)
            for o in q.options {
                let id = "answer." + o.key, row = b.mark
                let shown = o.key.hasPrefix("nav:") ? "" : o.key
                let lx: Float = (shown.isEmpty ? 12 : 34) * s
                b.text(o.label, x: x + 20 * s + lx, y: y + (32 * s - labelH) / 2, width: inner - lx - 12 * s, pixels: labelPx, flags: q.kind == .choice ? 1 : 0)
                var dh: Float = 0
                if !o.detail.isEmpty {
                    dh = b.wrapped(o.detail, x: x + 20 * s + lx, y: y + 25 * s, width: inner - lx - 12 * s, pixels: ChatLook.small * s, color: ChatLook.dim) + 4 * s
                }
                let br = UIRect(x: x + 20 * s, y: y, width: inner, height: 32 * s + dh)
                var under: [ChatOp] = [.fill(br, color: ChatLook.fg, alpha: 0.07, radius: 7 * s, hover: id, hoverAlpha: 0.14),
                                       .stroke(br, color: ChatLook.fg, alpha: 0.1, radius: 7 * s)]
                if !shown.isEmpty {
                    let nr = UIRect(x: br.x + 8 * s, y: br.y + 7 * s, width: 18 * s, height: 18 * s)
                    under.append(.fill(nr, color: ChatLook.fg, alpha: 0.08, radius: 5 * s, hover: nil, hoverAlpha: 0))
                    under.append(.mono(shown, x: nr.x + (nr.width - Float(shown.count) * b.p.cellWidth) / 2, y: nr.y + (nr.height - b.p.cellHeight) / 2,
                                       color: ChatLook.dim, alpha: 1, bold: true))
                }
                b.insert(under, at: row)
                b.hit(id, br)
                y += br.height + 6 * s
            }
            y += 6 * s
        }
        // The other ways to answer: a number, words of your own where it takes them, the terminal.
        let numbers = q.options.count > 1 && q.options.allSatisfy({ Int($0.key) != nil }) ? "Press 1–\(q.options.count), " : ""
        let words = q.takesWords ? "type your own answer below, " : ""
        var lead = numbers + words + "or "
        lead = lead.prefix(1).uppercased() + lead.dropFirst()
        let lw = b.text(lead, x: x + 20 * s, y: y - 4 * s, width: inner, pixels: 12 * s, color: ChatLook.dim)
        b.link("answer in the terminal", id: "terminal", x: x + 20 * s + lw, y: y - 4 * s, pixels: 12 * s)
        return card(y + 26 * s)
    }

    /// The one worker a question's own text names, kept while it's the same question.
    private func questionWorker(_ q: ChatAsk.Question) -> String? {
        guard !workers.names.isEmpty else { return nil }
        if let a = askedAbout, a.look == workersLook, a.question == q { return a.worker }
        let said = [q.title, q.header, q.context, q.code.joined(separator: "\n")]
        let named = Set(said.flatMap { workers.names.named(in: $0) })
        let one = named.count == 1 ? named.first : nil
        askedAbout = (q, workersLook, one)
        return one
    }

    /// A question answered from the chat, settled into a line where it was asked: what was picked, and what about.
    private func settledLine(_ st: ChatSettled, b: ChatBuilder, x: Float, y: Float, width w: Float) -> Float {
        let s = b.s
        b.icon(0xEC61, UIRect(x: x, y: y + 2 * s, width: 16 * s, height: 20 * s), pixels: 12 * s, color: AgentStatus.waiting.rgb, alpha: 0.8)
        let aw = b.text(st.answer, x: x + 20 * s, y: y + 2 * s, width: w - 20 * s, pixels: 12.5 * s, flags: 1, color: ChatLook.fg, alpha: 0.85)
        b.text("· " + st.about, x: x + 26 * s + aw, y: y + 2 * s, width: max(0, w - aw - 26 * s), pixels: ChatLook.small * s, color: ChatLook.dim)
        return y + 24 * s
    }

    /// An option of the question on screen picked (a button, its number, words typed): its card shows the answer, and
    /// once it's gone a line stays where it was asked.
    func answered(_ key: String) {
        guard let q = question, let o = q.options.first(where: { $0.key == key }) else { return }
        let picked = q.kind == .permission ? ChatCards.shortLabel(o.label) : o.label
        let who = workerName ?? agentName
        var about = q.kind == .permission ? q.action.map { "\(who) wanted to \($0)" } ?? q.title : q.title.isEmpty ? "\(who) asked" : q.title
        if let code = q.code.first, q.kind == .permission { about += ": " + code }
        let line = ChatSettled(id: (settled.last?.id ?? 0) + 1, answer: picked, about: about, after: items.last?.id)
        settled.append(line)
        answering = (q, picked, line.id)
        invalidate()
    }
}

/// A question answered from the chat, as a line where it was asked (after the item `after`).
struct ChatSettled {
    let id: Int
    let answer: String
    let about: String
    let after: String?
}

/// An item of the conversation as laid out: kept until what it shows, its worker, the width or the theme changes.
struct ChatLaidOut {
    let kind: ChatItem.Kind
    let key: String
    /// The workers' names and colors it was drawn with (ChatController.workersLook), and the worker it's about while it
    /// names nobody.
    var look: Int
    let turn: String?
    let ops: [ChatOp]
    let height: Float
    /// Whose each stretch of it is; empty when it's nobody's.
    let threads: [ChatThread]
    /// Where each block of the Lead's words that shows is, and whether some are left out (the chat's on one worker).
    var parts: [ChatPart] = []
    var partial = false
}
