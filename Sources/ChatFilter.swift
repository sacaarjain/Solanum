import AppKit

// The filter in a Lead's chat header: "Filter chat", Everyone, then a pill for each worker in the project, in its color,
// with a purple dot while a question from or about it waits. A click on one shows only what's about it; on it again, or on
// Everyone, everyone. The workers scroll sideways when they don't all fit (ChatFilterRow, in Core, says how it all fits).

final class ChatHeaderFilter {
    private unowned let header: ChatHeader
    private var row = ChatFilterRow()
    private var scroll: CGFloat = 0
    /// Where the row was drawn, and how much of each edge fades when there's more past it.
    private var rect = NSRect.zero
    private var fade: CGFloat = 0
    private var slide: (from: CGFloat, to: CGFloat, start: CFTimeInterval)?
    private var timer: Timer?
    /// The worker picked, to come into view the next time it's drawn.
    private var reveals = false

    private static let font = NSFont.systemFont(ofSize: 12, weight: .semibold), wordsFont = NSFont.systemFont(ofSize: 12)
    private static let pillH: CGFloat = 22, pad: CGFloat = 8, square: CGFloat = 8, gap: CGFloat = 5, dot: CGFloat = 6
    /// The room a dot at an edge takes of the row.
    private static let dotRoom: CGFloat = 9
    private static let symbolW: CGFloat = 16, slideTime: CFTimeInterval = 0.24

    init(_ header: ChatHeader) { self.header = header }
    deinit { timer?.invalidate() }

    private struct Worker {
        let name: String
        let color: NSColor, text: NSColor
        let gone: Bool
    }

    private var chat: ChatView? { header.chat }
    private var th: Theme { header.th }
    private var focus: String? { chat?.canvas.focus }

    /// Those in the project now, in their tabs' order, and the one shown though it's left.
    private var workers: [Worker] {
        guard let chat, let c = chat.controller, c.shown, header === chat.header else { return [] }
        let look = chat.canvas.look
        var out = c.leadsWorkers.map { w -> Worker in
            let color = WorkerTint.color(w.color)
            return Worker(name: w.name, color: color, text: WorkerTint.text(color, th), gone: false)
        }
        if let f = focus, !out.contains(where: { $0.name == f }), let l = look.colors[f] { out.append(Worker(name: f, color: l.color, text: l.text, gone: look.gone[f] != nil)) }
        return out
    }

    private func width(_ name: String, waits: Bool) -> CGFloat {
        ceil(PageCanvas.textWidth(name, Self.font)) + Self.pad * 2 + Self.square + Self.gap + (waits ? Self.gap + Self.dot : 0)
    }

    // MARK: Drawing

    /// Draws it up to `end` (the Chat | Terminal switch), past the title, which starts at `from`: whether there's room for that,
    /// and where the branch has to stop, `branch` being how wide it'd be. nil with no workers: there's none of it.
    func draw(from: CGFloat, title: CGFloat, to end: CGFloat, branch: CGFloat) -> (title: Bool, branchEnd: CGFloat)? {
        let list = workers
        guard !list.isEmpty else {
            row = ChatFilterRow()
            rect = .zero
            return nil
        }
        let waits = chat?.needs.waits ?? []
        let now = ChatFilterRow(pills: list.map { ($0.name, Double(width($0.name, waits: waits.contains($0.name)))) })
        if now != row {
            // One came, left, or asks something: what's in view stays where it is.
            let to = now.keeping(Double(scroll), of: row)
            if let s = slide { slide = (s.from + CGFloat(to) - scroll, CGFloat(now.keeping(Double(s.to), of: row)), s.start) }
            scroll = CGFloat(to)
            row = now
        }
        let everyone = ceil(PageCanvas.textWidth(ChatFocus.everyone, Self.font)) + Self.pad * 2, words = ceil(PageCanvas.textWidth(ChatFocus.filter, Self.wordsFont)) + 4
        let right = end - 12, start = from + title
        let fit = row.fit(room: Double(right - start), branch: branch > 0 ? Double(branch) + 14 : 0, words: Double(words), fixed: Double(Self.symbolW + 6 + everyone + 4))
        let mid = header.bounds.height / 2
        if fit.menu { return menuPill(list, waits, from: from, title: title, to: right, mid: mid) }

        rect = NSRect(x: right - CGFloat(fit.row), y: mid - Self.pillH / 2 - 2, width: CGFloat(fit.row), height: Self.pillH + 4)
        var x = rect.minX - 4 - everyone
        pill(NSRect(x: x, y: mid - Self.pillH / 2, width: everyone, height: Self.pillH), on: focus == nil, id: "filter.everyone")
        x -= 6 + Self.symbolW + (fit.words ? CGFloat(words) : 0)
        let left = x
        header.symbol("line.3.horizontal.decrease", NSRect(x: x, y: mid - 9, width: Self.symbolW, height: 18), th.dimText, size: 10.5, weight: .medium)
        if fit.words { header.text(ChatFocus.filter, Self.wordsFont, th.dimText, x: x + Self.symbolW + 2, y: mid - 7.5, width: words) }
        // A menu of them all, as it is where there's no room for more.
        let label = NSRect(x: x - 2, y: mid - 11, width: rect.minX - 4 - everyone - x, height: 22)
        header.hit(label, "filter.words") { [weak self] in self?.menu(under: label) }

        drawRow(list, waits, mid: mid)
        return (true, left - 14)
    }

    /// Everyone's pill: a quiet gray one while everyone shows.
    private func pill(_ r: NSRect, on: Bool, id: String) {
        if on || header.hover == id { header.fill(r, th.foreground.withAlphaComponent(on ? 0.13 : 0.06), radius: r.height / 2) }
        header.text(ChatFocus.everyone, Self.font, on || header.hover == id ? th.foreground : th.dimText, x: r.minX + Self.pad, y: r.midY - 7.5, width: r.width - Self.pad * 2 + 1)
        header.hit(r, id) { [weak self] in self?.pick(nil) }
    }

    private func drawRow(_ list: [Worker], _ waits: Set<String>, mid: CGFloat) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let shown = Double(rect.width)
        fade = min(22, max(5, (rect.width - CGFloat(row.widest)) / 2))
        if reveals, let i = focus.flatMap({ f in row.pills.firstIndex { $0.name == f } }) { go(to: i) }
        reveals = false
        stepSlide()
        scroll = CGFloat(row.clamped(Double(scroll), shown))
        let most = CGFloat(row.most(shown)), more = (left: scroll > 0.5, right: scroll < most - 0.5)
        ctx.saveGState()
        ctx.clip(to: rect)
        if more.left || more.right { ctx.beginTransparencyLayer(in: rect, auxiliaryInfo: nil) }
        for (i, w) in list.enumerated() {
            let r = NSRect(x: rect.minX + CGFloat(row.x(i)) - scroll, y: mid - Self.pillH / 2, width: CGFloat(row.pills[i].width), height: Self.pillH)
            let seen = r.intersection(rect)
            guard !seen.isEmpty else { continue }
            draw(w, waits.contains(w.name), in: r)
            header.hit(seen, "worker." + w.name) { [weak self] in self?.pick(self?.focus == w.name ? nil : w.name) }
        }
        // One further along is asking: its dot's at that edge, with the row faded out before it.
        let past = row.waitingPast(waits, scroll: Double(scroll), shown: shown, dot: Double(Self.pad + Self.dot / 2))
        if more.left || more.right {
            fadeEdges(ctx, more, dots: (past.left != nil, past.right != nil))
            ctx.endTransparencyLayer()
        }
        ctx.restoreGState()
        for (i, x, id) in [(past.left, rect.minX + 4, "filter.left"), (past.right, rect.maxX - 4, "filter.right")] {
            guard let i else { continue }
            header.fill(NSRect(x: x - Self.dot / 2, y: mid - Self.dot / 2, width: Self.dot, height: Self.dot), AgentStatus.waiting.color, radius: Self.dot / 2)
            header.hit(NSRect(x: x - 8, y: rect.minY, width: 16, height: rect.height), id) { [weak self] in
                self?.go(to: i)
                self?.chat?.controller?.focusInput()
            }
        }
    }

    /// One worker's pill: filled and ringed when it's the one shown, dimmed when another is.
    private func draw(_ w: Worker, _ waits: Bool, in r: NSRect, named: Bool = true) {
        let on = focus == w.name, hot = header.hover == "worker." + w.name
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        if focus != nil, !on { ctx.setAlpha(hot ? 0.85 : 0.5) }
        let color = w.gone ? th.foreground : w.color
        if on {
            header.fill(r, color.withAlphaComponent(w.gone ? 0.09 : 0.28), radius: r.height / 2)
            header.stroke(r.insetBy(dx: 0.6, dy: 0.6), w.gone ? color.withAlphaComponent(0.35) : color, radius: r.height / 2 - 0.6, width: 1.2)
        } else if hot {
            header.fill(r, color.withAlphaComponent(0.13), radius: r.height / 2)
        }
        let sq = NSRect(x: r.minX + Self.pad, y: r.midY - Self.square / 2, width: Self.square, height: Self.square)
        if w.gone { header.stroke(sq, WorkerTint.faded(w.color), radius: 2.5, width: 1.5) } else { header.fill(sq, w.color, radius: 2.5) }
        let nameW = r.width - Self.pad * 2 - Self.square - Self.gap - (waits ? Self.gap + Self.dot : 0)
        if named { header.text(w.name, Self.font, w.gone ? WorkerTint.faded(w.text) : w.text, x: sq.maxX + Self.gap, y: r.midY - 7.5, width: nameW + 1) }
        if waits { header.fill(NSRect(x: r.maxX - Self.pad - Self.dot, y: r.midY - Self.dot / 2, width: Self.dot, height: Self.dot), AgentStatus.waiting.color, radius: Self.dot / 2) }
        ctx.restoreGState()
    }

    /// Fades the row out toward an edge with more past it, as the edge strip does.
    private func fadeEdges(_ ctx: CGContext, _ more: (left: Bool, right: Bool), dots: (left: Bool, right: Bool)) {
        guard let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: [CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 0)] as CFArray, locations: [0, 1]) else { return }
        ctx.setBlendMode(.destinationOut)
        for (on, dot, edge, way) in [(more.left, dots.left, rect.minX, CGFloat(1)), (more.right, dots.right, rect.maxX, -1)] where on {
            let clear = dot ? min(Self.dotRoom, fade) : 0, from = edge + clear * way, to = from + fade * way
            ctx.saveGState()
            ctx.clip(to: NSRect(x: min(edge, to), y: rect.minY, width: abs(to - edge), height: rect.height))
            ctx.drawLinearGradient(g, start: CGPoint(x: from, y: 0), end: CGPoint(x: to, y: 0), options: [.drawsBeforeStartLocation])
            ctx.restoreGState()
        }
        ctx.setBlendMode(.normal)
    }

    // MARK: No room

    /// Too narrow for even one of them: the symbol and who's shown, which open the menu. The name comes before the title, and
    /// is cut short only when that's not enough (or left out, with room for a letter or two).
    private func menuPill(_ list: [Worker], _ waits: Set<String>, from: CGFloat, title: CGFloat, to right: CGFloat, mid: CGFloat) -> (title: Bool, branchEnd: CGFloat) {
        rect = .zero
        let w = focus.flatMap { f in list.first { $0.name == f } }
        // The dot's for whoever asks: which, the menu says. Not where it'd cut the name short.
        let name = w?.name ?? ChatFocus.everyone, full = ceil(PageCanvas.textWidth(name, Self.font)), dotW = Self.gap + Self.dot
        var fixed = Self.symbolW + 6 + Self.pad * 2 + (w == nil ? 0 : Self.square + Self.gap)
        let asks = !waits.isDisjoint(with: list.map(\.name)) && fixed + full + dotW <= right - from
        if asks { fixed += dotW }
        let titled = fixed + full <= right - from - title
        var nameW = titled ? full : min(full, right - from - fixed)
        if nameW < min(full, 24) {
            nameW = 0
            if w == nil { fixed = Self.symbolW }
        }
        let x = right - fixed - nameW
        header.symbol("line.3.horizontal.decrease", NSRect(x: x, y: mid - 9, width: Self.symbolW, height: 18), th.dimText, size: 10.5, weight: .medium)
        let r = NSRect(x: x + Self.symbolW + 6, y: mid - Self.pillH / 2, width: right - x - Self.symbolW - 6, height: Self.pillH)
        if let w { draw(w, asks, in: r, named: nameW > 0) } else if nameW > 0 {
            header.fill(r, th.foreground.withAlphaComponent(header.hover == "filter.menu" ? 0.18 : 0.13), radius: r.height / 2)
            header.text(name, Self.font, th.foreground, x: r.minX + Self.pad, y: r.midY - 7.5, width: nameW + 1)
            if asks { header.fill(NSRect(x: r.maxX - Self.pad - Self.dot, y: mid - Self.dot / 2, width: Self.dot, height: Self.dot), AgentStatus.waiting.color, radius: Self.dot / 2) }
        }
        let all = NSRect(x: x - 2, y: r.minY, width: right - x + 2, height: r.height)
        header.hit(all, "filter.menu") { [weak self] in self?.menu(under: all) }
        return (titled, x - 14)
    }

    /// Everyone and each worker, to pick from.
    private func menu(under r: NSRect) {
        let waits = chat?.needs.waits ?? []
        var rows = [DropdownItem.item(ChatFocus.everyone, checked: focus == nil) { [weak self] in self?.pick(nil) }, .separator]
        for w in workers {
            var row = DropdownItem.item(w.name, checked: focus == w.name, detail: waits.contains(w.name) ? "needs you" : nil) { [weak self] in self?.pick(w.name) }
            row.image = NSImage(size: NSSize(width: 16, height: 16), flipped: true) { r in
                w.color.setFill()
                NSBezierPath(roundedRect: r.insetBy(dx: 3, dy: 3), xRadius: 3, yRadius: 3).fill()
                return true
            }
            rows.append(row)
        }
        ThemedDropdown.show(rows, under: header, rect: r, minWidth: 190, searchable: false)
    }

    private func pick(_ name: String?) { chat?.focus(on: name) }

    /// The chat's gone to a worker, or back to everyone: its pill comes into view.
    func picked() {
        reveals = true
        header.needsDisplay = true
    }

    // MARK: Scrolling

    /// A swipe, or a mouse's wheel, over the row moves it; whether it did.
    func scrollWheel(with e: NSEvent) -> Bool {
        guard rect.contains(header.convert(e.locationInWindow, from: nil)), row.most(Double(rect.width)) > 0 else { return false }
        let d = abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) ? e.scrollingDeltaX : e.scrollingDeltaY
        move(by: -(e.hasPreciseScrollingDeltas ? d : d * 24))
        header.refreshPointer()
        return true
    }

    private func move(by d: CGFloat) {
        stopSlide()
        scroll = CGFloat(row.clamped(Double(scroll + d), Double(rect.width)))
        header.needsDisplay = true
    }

    /// Slides until pill `i` is wholly in view.
    private func go(to i: Int) {
        let to = CGFloat(row.revealing(i, from: Double(slide?.to ?? scroll), shown: Double(rect.width), fade: Double(fade + Self.dotRoom)))
        guard abs(to - scroll) > 0.5 else { return }
        header.needsDisplay = true
        guard header.window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return scroll = to }
        slide = (scroll, to, CACurrentMediaTime())
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.header.needsDisplay = true
            if self.slide == nil { self.stopSlide() }
        }
    }

    private func stepSlide() {
        guard let s = slide else { return }
        let t = min(1, (CACurrentMediaTime() - s.start) / Self.slideTime)
        scroll = s.from + (s.to - s.from) * CGFloat(1 - pow(1 - t, 3))
        if t >= 1 { slide = nil }
    }

    private func stopSlide() {
        timer?.invalidate()
        timer = nil
        slide = nil
    }

    // MARK: Dev aids

    /// DevTools chat-filter-scroll: by points, or to "start", "middle" or "end".
    func devScroll(_ arg: String) {
        let most = CGFloat(row.most(Double(rect.width)))
        move(by: arg == "start" ? -scroll : arg == "middle" ? most / 2 - scroll : arg == "end" ? most - scroll : CGFloat(Double(arg) ?? 0))
    }
    var devState: String {
        "filter: shown=\(focus ?? "everyone") workers=[\(row.pills.map(\.name).joined(separator: " "))] scroll=\(Int(scroll))/\(Int(row.most(Double(rect.width)))) row=\(Int(rect.width)) hits=\(header.hits.map(\.id)) waits=\((chat?.needs.waits ?? []).sorted())"
    }
}

extension ChatController {
    /// The workers in this Lead's project now, in their tabs' order, and each one's color; none for anyone else.
    var leadsWorkers: [(name: String, color: Int)] {
        guard let pane, let tab = pane.tab, let column = tab.owner as? TabColumn, let g = tab.group, let p = g.project, p.leadPane == pane.paneID else { return [] }
        return column.tabs(in: g).compactMap { $0.worker?.name }.map { ($0, p.colors[$0] ?? 0) }
    }
}
