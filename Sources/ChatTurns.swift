import AppKit

// The chat's turns, as the terminal has them for Claude Code (AgentTurnsView.swift): each of your messages and what
// came after it, until your next. A click on your message picks its turn (outlined, "Prompt 3 of 7"); ⌘↑ ⌘↓ go from
// one to the next, ⌘J lists them to pick from, ⌘⇧C copies its prompt, ⌘⌥C what Claude said, ⌘⇧E folds it. Code
// blocks and tables get a Copy button where the pointer is, and ⌘F finds in the chat. The pane's menu commands come
// here while the chat shows (see TerminalActions.swift).

extension ChatCanvas {
    /// Your messages' ids, oldest first.
    var turnIDs: [String] { items.compactMap { if case .user = $0.kind, !isReplaced($0.id) { return $0.id } else { return nil } } }

    /// What ⌘⇧C, ⌘⌥C and ⌘⇧E act on: the turn picked, else the latest.
    var targetTurnID: String? { selectedTurnID ?? turnIDs.last }

    func selectTurn(_ id: String?) {
        guard id != selectedTurnID else { return }
        selectedTurnID = id
        needsDisplay = true
    }

    /// Your message.
    func promptText(_ id: String) -> String? {
        items.first { $0.id == id }.flatMap { if case .user(let t) = $0.kind { return t } else { return nil } }
    }

    /// What Claude said after it, before your next message.
    func responseText(_ id: String) -> String {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return "" }
        var out: [String] = []
        for item in items[(i + 1)...] {
            if case .user = item.kind { break }
            if case .assistant(let t) = item.kind { out.append(t) }
        }
        return out.joined(separator: "\n\n")
    }

    // MARK: Moving between turns

    /// ⌘↑ (-1) and ⌘↓ (1): the turn before or after the one picked (from none, ⌘↑ picks the latest); past the
    /// latest, none, at the bottom.
    func stepTurn(_ d: Int) {
        let ids = focus == nil ? turnIDs : turnIDs.filter(shows)
        guard !ids.isEmpty else { return }
        guard let s = selectedTurnID, let i = ids.firstIndex(of: s) else {
            if d < 0 { reveal(ids[ids.count - 1]) }
            return
        }
        let j = i + d
        if j >= ids.count {
            selectTurn(nil)
            resize(stickToBottom: true)
            return
        }
        reveal(ids[max(0, j)])
    }

    /// Picks a turn and scrolls to it (its message near the top), showing earlier messages if it's among them.
    func reveal(_ id: String, unfold: Bool = true) {
        if unfold { collapsedTurns.remove(id) }
        selectTurn(id)
        bring(id)
        resize(stickToBottom: false)
        guard let f = turnFrames.first(where: { $0.id == id })?.rect, let sv = enclosingScrollView else { return }
        let visible = sv.contentSize.height
        scroll(NSPoint(x: 0, y: max(0, min(f.minY - 24, frame.height - visible))))
        needsDisplay = true
    }

    /// ⌘J: your messages, newest first, to pick one to go to.
    func jumpToPrompt() {
        guard let w = window else { return }
        let ids = turnIDs
        var list: [CommandPalette.Item] = []
        for (n, id) in ids.enumerated() {
            guard let t = promptText(id) else { continue }
            let first = t.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? t
            let said = responseText(id)
            let more = said.isEmpty ? "no reply yet" : "\(said.split(separator: "\n").count) lines"
            list.append(CommandPalette.Item(title: first, path: "Prompt \(n + 1) · \(more)", shortcut: "") { [weak self] in
                guard let self else { return }
                self.reveal(id)
                self.window?.makeFirstResponder(self)
            })
        }
        guard !list.isEmpty else { return NSSound.beep() }
        CommandPalette.show(in: w, items: list.reversed(), placeholder: "Jump to prompt…")
    }

    // MARK: Copying and folding

    func copyPrompt() {
        guard let id = targetTurnID, let t = promptText(id) else { return NSSound.beep() }
        Self.copy(t)
        flash(id)
    }

    func copyResponse() {
        guard let id = targetTurnID else { return NSSound.beep() }
        let t = responseText(id)
        guard !t.isEmpty else { return NSSound.beep() }
        Self.copy(t)
        flash(id)
    }

    /// ⌘⇧E: what came after your message hidden behind a chip, or back.
    func toggleFold() {
        guard let id = targetTurnID else { return }
        if collapsedTurns.contains(id) { collapsedTurns.remove(id) } else if !responseText(id).isEmpty || followers(of: id) > 0 { collapsedTurns.insert(id) }
        reveal(id, unfold: false)
    }

    func foldAll(_ fold: Bool) {
        collapsedTurns = fold ? Set(turnIDs.filter { followers(of: $0) > 0 }) : []
        resize(stickToBottom: !fold && selectedTurnID == nil)
    }

    /// How many messages (and tool lines) follow your message before your next.
    func followers(of id: String) -> Int {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return 0 }
        return items[(i + 1)...].prefix { if case .user = $0.kind { return false } else { return true } }.count
    }

    private func flash(_ id: String) {
        flashed = (id, Date())
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.needsDisplay = true }
    }

    // MARK: Drawing

    /// The turn picked: outlined in the accent, lit faintly, its place among them at its top left. A turn just copied
    /// from is outlined for a moment.
    func drawTurnSelection() {
        for f in turnFrames {
            let picked = f.id == selectedTurnID
            let flashing = flashed.map { $0.id == f.id && Date().timeIntervalSince($0.at) < 0.45 } ?? false
            guard picked || flashing else { continue }
            let r = f.rect.insetBy(dx: -8, dy: -8)
            guard visible(r.insetBy(dx: -2, dy: -2)) else { continue }
            let p = NSBezierPath(roundedRect: r, xRadius: 12, yRadius: 12)
            th.accent.withAlphaComponent(picked ? (th.isDark ? 0.07 : 0.05) : 0.12).setFill()
            p.fill()
            th.accent.withAlphaComponent(0.85).setStroke()
            p.lineWidth = 1.5
            p.stroke()
            guard picked else { continue }
            let ids = turnIDs
            if let n = ids.firstIndex(of: f.id) {
                text("Prompt \(n + 1) of \(ids.count)", .systemFont(ofSize: 11.5, weight: .medium), th.accent, x: r.minX + 12, y: r.minY + 8, width: 160)
            }
        }
    }

    /// Under a folded turn's message: how much it hides; a click shows it again. The y under it.
    func foldedChip(_ id: String, x right: CGFloat, y: CGFloat) -> CGFloat {
        let n = followers(of: id)
        let label = "⋯ \(n) message\(n == 1 ? "" : "s") hidden"
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let lw = PageCanvas.textWidth(label, font) + 20
        let r = NSRect(x: right - lw, y: y, width: lw, height: 22)
        fill(r, th.foreground.withAlphaComponent(hover == "fold.\(id)" ? 0.14 : 0.08), radius: 11)
        text(label, font, th.dimText, x: r.minX + 10, y: r.minY + 3.5, width: lw - 18)
        hit(r, "fold.\(id)") { [weak self] in
            self?.collapsedTurns.remove(id)
            self?.resize(stickToBottom: false)
        }
        return r.maxY
    }

    /// Dev aid (chat-copy).
    func devCopy(_ n: Int) {
        display()
        guard copyRects.indices.contains(n) else { return FileHandle.standardError.write("chat-copy: \(copyRects.count) with a button\n".data(using: .utf8)!) }
        pointerPoint = NSPoint(x: copyRects[n].midX, y: copyRects[n].midY)
        redrawAll()
        display()
        hits.last { $0.id.hasPrefix("copy.") }?.action()
        let pb = AgentChats.clipboard
        FileHandle.standardError.write("chat-copy: text=\((pb.string(forType: .string) ?? "-").debugDescription)\nchat-copy: html=\((pb.string(forType: .html) ?? "-").debugDescription)\n".data(using: .utf8)!)
    }

    /// A code block or table drawn at `r`: with the pointer over it (or just copied), a Copy button at its top right.
    /// `above`: just over it instead, as for one with no box of its own. `html`: what apps that take it paste instead.
    func copyable(_ r: NSRect, text: String, table: Bool, above: Bool = false, html: String? = nil) {
        let key = "copy.\(Int(r.minY)).\(text.hashValue)"
        let justCopied = copied.map { $0.key == key && Date().timeIntervalSince($0.at) < 1.2 } ?? false
        let label = justCopied ? "Copied" : table ? "Copy table" : "Copy"
        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let pw = PageCanvas.textWidth(label, font) + (justCopied ? 34 : 20)
        // Inside a code block's top right; a table's, just above it (it has no box of its own).
        let pill = table || above ? NSRect(x: r.maxX - pw, y: r.minY - 24, width: pw, height: 20)
                         : NSRect(x: r.maxX - pw - 6, y: r.minY + 6, width: pw, height: 20)
        let area = r.union(pill)
        copyRects.append(area)
        guard justCopied || hover == key || (pointerPoint.map { area.contains($0) } ?? false) else { return }
        fill(pill, th.isDark ? NSColor.black.withAlphaComponent(0.45) : th.background.withAlphaComponent(0.95), radius: 10)
        fill(pill, th.foreground.withAlphaComponent(hover == key ? 0.16 : 0.08), radius: 10)
        if justCopied {
            symbol("checkmark", NSRect(x: pill.minX + 8, y: pill.minY, width: 12, height: 20), th.ansi[2], size: 10, weight: .bold)
        }
        self.text(label, font, justCopied ? th.ansi[2] : th.foreground, x: pill.minX + (justCopied ? 24 : 10), y: pill.minY + 2.5, width: pw)
        hit(pill, key) { [weak self] in
            if let html { Self.copy(text, html: html) } else { Self.copy(text) }
            self?.copied = (key, Date())
            self?.needsDisplay = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in self?.needsDisplay = true }
        }
    }

    /// The pointer moved to `p` (nil: it left): a redraw when it goes onto or off a code block or table.
    func pointerChanged(_ p: NSPoint?) {
        let before = pointerPoint.flatMap { q in copyRects.firstIndex { $0.contains(q) } }
        pointerPoint = p
        let after = p.flatMap { q in copyRects.firstIndex { $0.contains(q) } }
        if before != after { needsDisplay = true }
        replyHover(p)
    }

    // MARK: Finding

    /// ⌘F's matches in run `i` (whose text is `s`) as it's drawn, and which is the one shown.
    func findIn(run i: Int, _ s: String) -> [(range: NSRange, current: Bool)] {
        guard let e = findExpression, runKinds.indices.contains(i) else { return [] }
        switch findScope {
        case .all: break
        case .commands: guard runKinds[i] == .prompt else { return [] }
        case .output: guard runKinds[i] != .prompt else { return [] }
        }
        let found = EditorFind.matches(of: e, in: s).ranges
        for r in found { drawnFinds.append((i, r)) }
        return found.map { r in (r, currentFind.map { $0.run == i && $0.location == r.location } ?? false) }
    }

    /// After drawing: the matches found, and the find bar's count when it's changed.
    func foundDrawn() {
        guard findExpression != nil else { return }
        let changed = drawnFinds.count != findMatches.count || zip(drawnFinds, findMatches).contains { $0.run != $1.run || $0.range != $1.range }
        findMatches = drawnFinds
        guard changed else { return }
        // Counted once this drawing's done (a search picks its match after drawing).
        DispatchQueue.main.async { [weak self] in
            guard let self, self.findExpression != nil else { return }
            self.onFindCount?(self.currentIndex.map { $0 + 1 } ?? 0, self.findMatches.count)
        }
    }

    private var currentIndex: Int? {
        currentFind.flatMap { c in findMatches.firstIndex { $0.run == c.run && $0.range.location == c.location } }
    }

    /// Finds `query` in the conversation (earlier messages shown when they have it); the match shown is the last one
    /// at or above the bottom of the view. Its place and the count.
    @discardableResult
    func find(_ query: String, scope: SearchScope, options: EditorFindOptions) throws -> (Int, Int) {
        findScope = scope
        currentFind = nil
        guard !query.isEmpty else {
            clearFind()
            return (0, 0)
        }
        let e = try EditorFind.expression(query, options)
        findExpression = e
        // Earlier messages, not drawn yet, that have it: drawn, to be found.
        let from = max(0, items.count - shownCount)
        if from > 0, items[..<from].contains(where: { item in
            let t: String
            switch item.kind {
            case .user(let s), .assistant(let s), .brief(let s), .solanum(let s): t = s
            default: return false
            }
            return !EditorFind.matches(of: e, in: t).ranges.isEmpty
        }) {
            shownCount = max(shownCount, items.count)
            resize(stickToBottom: false)
        }
        redrawAll()
        guard !findMatches.isEmpty else { return (0, findMatches.count) }
        let bottom = visibleRect.maxY
        let i = findMatches.lastIndex { (matchRect($0)?.minY ?? .infinity) <= bottom } ?? findMatches.count - 1
        return show(i)
    }

    /// ⌘G (1) and ⌘⇧G (-1): the next match, or the one before; their place and the count.
    @discardableResult
    func stepFind(_ d: Int) -> (Int, Int) {
        guard !findMatches.isEmpty else { return (0, 0) }
        let n = findMatches.count
        let i = currentIndex.map { ($0 + d + n) % n } ?? (d > 0 ? 0 : n - 1)
        return show(i)
    }

    func clearFind() {
        findExpression = nil
        currentFind = nil
        findMatches = []
        drawnFinds = []
        needsDisplay = true
    }

    private func show(_ i: Int) -> (Int, Int) {
        let m = findMatches[i]
        currentFind = (m.run, m.range.location)
        if let r = matchRect(m), !visibleRect.insetBy(dx: 0, dy: 30).contains(r) {
            let h = enclosingScrollView?.contentSize.height ?? visibleRect.height
            scroll(NSPoint(x: 0, y: max(0, min(r.midY - h / 2, frame.height - h))))
        }
        needsDisplay = true
        return (i + 1, findMatches.count)
    }

    /// Where a match was drawn.
    private func matchRect(_ m: (run: Int, range: NSRange)) -> NSRect? {
        guard runs.indices.contains(m.run), let l = layout(m.run) else { return nil }
        let glyphs = l.lm.glyphRange(forCharacterRange: m.range, actualCharacterRange: nil)
        let b = l.lm.boundingRect(forGlyphRange: glyphs, in: l.tc)
        return b.offsetBy(dx: runs[m.run].rect.minX, dy: runs[m.run].rect.minY)
    }

    /// Everything drawn again now (not only what's in view), so the matches are all counted.
    private func redrawAll() {
        drawnFinds = []
        setNeedsDisplay(bounds)
        displayIfNeeded()
    }
}
