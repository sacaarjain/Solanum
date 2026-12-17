import CCanvas
import Foundation

// The filter in a Lead's chat header, as on the Mac (ChatFilter.swift there): "Filter chat", Everyone, then a pill for each
// worker in the project, in its color, with a purple dot while a question from or about it waits. A click on one shows only
// what's about it; on it again, or on Everyone, everyone. The workers scroll sideways when they don't all fit (ChatFilterRow,
// in Core, says how it all fits; its sizes are in points, here times the scale).

struct ChatFilterBar {
    var row = ChatFilterRow()
    /// In points, as the row's sizes are.
    var scroll: Double = 0
    /// Where the row was drawn (nil: none of it is), and how much of each edge fades when there's more past it.
    var rect: UIRect?
    var fade: Double = 0
    var slide: (from: Double, to: Double, start: Date)?
    var sliding = false
    /// The worker picked, to come into view the next time it's drawn.
    var reveals = false

    static let pillH: Float = 22, pad: Float = 8, square: Float = 8, gap: Float = 5, dot: Float = 6
    /// The room a dot at an edge takes of the row.
    static let dotRoom: Double = 9
    static let symbolW: Float = 16, slideTime: TimeInterval = 0.24
    static let font: Float = 12

    struct Worker {
        var name: String
        var rgb: UInt32
        var gone = false
    }
}

extension ChatController {
    private typealias Bar = ChatFilterBar

    /// Those in the project now, in their tabs' order, and the one shown though it's left; none for anyone but a Lead.
    private var filterWorkers: [Bar.Worker] {
        guard shown, let pane, let p = ProjectBook.led(by: pane) else { return [] }
        let panes = pane.host?.panes ?? []
        func place(_ w: WorkerInfo) -> Int { w.pane.flatMap { q in panes.firstIndex { $0 === q } } ?? .max }
        var out = p.workers.enumerated().map { (at: (place($1), $0), w: $1) }.sorted { $0.at < $1.at }
            .map { Bar.Worker(name: $0.w.name, rgb: WorkerColors.rgb(p.colors[$0.w.name] ?? 0)) }
        if let f = focus, !out.contains(where: { $0.name == f }), let c = workers.colors[f] { out.append(Bar.Worker(name: f, rgb: WorkerColors.rgb(c), gone: workers.gone[f] != nil)) }
        return out
    }

    // MARK: Drawing

    /// Draws it up to `end` (the Chat | Terminal switch), past the title, which starts at `from`: whether there's room for that,
    /// and where the branch has to stop, `branch` being how wide it'd be. nil with no workers: there's none of it.
    func drawFilter(_ paint: ChatPaint, from: Float, title: Float, to end: Float, branch: Float, in header: UIRect) -> (title: Bool, branchEnd: Float)? {
        let list = filterWorkers, s = paint.s
        guard !list.isEmpty else {
            filter.row = ChatFilterRow()
            filter.rect = nil
            return nil
        }
        let waits = needs.waits
        func wide(_ t: String, flags: Int32 = 1) -> Float { (paint.width(t, pixels: Bar.font * s, flags: flags) / s).rounded(.up) }
        func pillWidth(_ name: String) -> Float { wide(name) + Bar.pad * 2 + Bar.square + Bar.gap + (waits.contains(name) ? Bar.gap + Bar.dot : 0) }
        let now = ChatFilterRow(pills: list.map { ($0.name, Double(pillWidth($0.name))) })
        if now != filter.row {
            // One came, left, or asks something: what's in view stays where it is.
            let to = now.keeping(filter.scroll, of: filter.row)
            if let g = filter.slide { filter.slide = (g.from + to - filter.scroll, now.keeping(g.to, of: filter.row), g.start) }
            filter.scroll = to
            filter.row = now
        }
        let everyone = wide(ChatFocus.everyone) + Bar.pad * 2, words = wide(ChatFocus.filter, flags: 0) + 4
        let right = end - 12 * s, start = from + title
        let fit = now.fit(room: Double((right - start) / s), branch: branch > 0 ? Double(branch / s) + 14 : 0, words: Double(words), fixed: Double(Bar.symbolW + 6 + everyone + 4))
        let mid = header.midY
        if fit.menu { return menuPill(list, waits, from: from, title: title, to: right, mid: mid, paint) }

        let rect = UIRect(x: (right - Float(fit.row) * s).rounded(), y: mid - (Bar.pillH / 2 + 2) * s, width: Float(fit.row) * s, height: (Bar.pillH + 4) * s)
        filter.rect = rect
        var x = rect.x - (4 + everyone) * s
        everyonePill(UIRect(x: x, y: mid - Bar.pillH / 2 * s, width: everyone * s, height: Bar.pillH * s), paint)
        x -= (6 + Bar.symbolW + (fit.words ? words : 0)) * s
        let left = x
        filterSymbol(x: x, mid: mid, paint)
        if fit.words {
            paint.label(ChatFocus.filter, UIRect(x: x + (Bar.symbolW + 2) * s, y: header.y, width: words * s, height: header.height), pixels: Bar.font * s, color: ChatLook.dim)
        }
        // A menu of them all, as it is where there's no room for more.
        headerHits.append(("filter.words", UIRect(x: x - 2 * s, y: mid - 11 * s, width: rect.x - (4 + everyone) * s - x, height: 22 * s)))
        drawFilterRow(list, waits, mid: mid, paint)
        return (true, left - 14 * s)
    }

    private func filterSymbol(x: Float, mid: Float, _ paint: ChatPaint) {
        // Three lines, each shorter than the one over it (the Mac's "line.3.horizontal.decrease"; the icon font's filter is a funnel).
        let s = paint.s, line = max(1, (1.3 * s).rounded())
        for (i, w) in [11, 7, 3].enumerated() {
            let lw = Float(w) * s
            paint.fill(UIRect(x: (x + (Bar.symbolW * s - lw) / 2).rounded(), y: (mid + Float(i - 1) * 3.5 * s - line / 2).rounded(), width: lw.rounded(), height: line), ChatLook.dim, 1, radius: line / 2)
        }
    }

    /// Everyone's pill: a quiet gray one while everyone shows.
    private func everyonePill(_ r: UIRect, _ paint: ChatPaint) {
        let on = focus == nil, hot = hover == "filter.everyone", s = paint.s
        if on || hot { paint.fill(r, ChatLook.fg, on ? 0.13 : 0.06, radius: r.height / 2) }
        paint.label(ChatFocus.everyone, UIRect(x: r.x + Bar.pad * s, y: r.y, width: r.width - Bar.pad * s, height: r.height), pixels: Bar.font * s, flags: 1,
                    color: on || hot ? ChatLook.fg : ChatLook.dim)
        headerHits.append(("filter.everyone", r))
    }

    private func drawFilterRow(_ list: [Bar.Worker], _ waits: Set<String>, mid: Float, _ paint: ChatPaint) {
        guard let rect = filter.rect else { return }
        let s = paint.s, shown = Double(rect.width / s), row = filter.row
        filter.fade = min(22, max(5, (shown - row.widest) / 2))
        if filter.reveals, let i = focus.flatMap({ f in row.pills.firstIndex { $0.name == f } }) { slideFilter(to: i) }
        filter.reveals = false
        stepFilter()
        filter.scroll = row.clamped(filter.scroll, shown)
        let scroll = filter.scroll, most = row.most(shown), more = (left: scroll > 0.5, right: scroll < most - 0.5)
        func place(_ i: Int) -> UIRect {
            UIRect(x: rect.x + Float(row.x(i) - scroll) * s, y: mid - Bar.pillH / 2 * s, width: Float(row.pills[i].width) * s, height: Bar.pillH * s)
        }
        /// The pills between two places across, at an opacity.
        func draw(from x0: Float, to x1: Float, _ opacity: Float) {
            guard x1 > x0 else { return }
            sol_canvas_push_clip(paint.canvas.raw, x0, rect.y, x1 - x0, rect.height)
            for (i, w) in list.enumerated() {
                let r = place(i)
                if r.x < x1, r.maxX > x0 { filterPill(w, waits.contains(w.name), in: r, opacity, paint) }
            }
            sol_canvas_pop_clip(paint.canvas.raw)
        }
        // One further along is asking: its dot's at that edge, with the row faded out before it.
        let past = row.waitingPast(waits, scroll: scroll, shown: shown, dot: Double(Bar.pad + Bar.dot / 2))
        // Toward an edge with more past it the row fades out, a few pixels at a time.
        let fade = Float(filter.fade) * s, step = max(1, (2 * s).rounded())
        func edge(_ on: Bool, _ dot: Bool) -> (clear: Float, all: Float) {
            guard on else { return (0, 0) }
            let clear = dot ? Float(min(Bar.dotRoom, filter.fade)) * s : 0
            return (clear.rounded(), (clear + fade).rounded())
        }
        let l = edge(more.left, past.left != nil), r = edge(more.right, past.right != nil)
        draw(from: rect.x + l.all, to: rect.maxX - r.all, 1)
        for (e, way) in [(l, Float(1)), (r, -1)] where e.all > e.clear {
            let side = way > 0 ? rect.x : rect.maxX
            for at in stride(from: e.clear, to: e.all, by: step) {
                let to = min(at + step, e.all), a = side + at * way, b = side + to * way
                draw(from: min(a, b), to: max(a, b), ((at + to) / 2 - e.clear) / (e.all - e.clear))
            }
        }
        for (i, w) in list.enumerated() {
            let p = place(i), x0 = max(p.x, rect.x), x1 = min(p.maxX, rect.maxX)
            if x1 > x0 { headerHits.append(("worker." + w.name, UIRect(x: x0, y: p.y, width: x1 - x0, height: p.height))) }
        }
        for (i, x, id) in [(past.left, rect.x + 4 * s, "filter.left"), (past.right, rect.maxX - 4 * s, "filter.right")] where i != nil {
            waitingDot(UIRect(x: x - Bar.dot / 2 * s, y: mid - Bar.dot / 2 * s, width: Bar.dot * s, height: Bar.dot * s), 1, paint)
            headerHits.append((id, UIRect(x: x - 8 * s, y: rect.y, width: 16 * s, height: rect.height)))
        }
    }

    private func waitingDot(_ r: UIRect, _ opacity: Float, _ paint: ChatPaint) { paint.fill(r, AgentStatus.waiting.rgb, opacity, radius: r.height / 2) }

    /// One worker's pill: filled and ringed when it's the one shown, dimmed when another is.
    private func filterPill(_ w: Bar.Worker, _ waits: Bool, in r: UIRect, _ opacity: Float, named: Bool = true, _ paint: ChatPaint) {
        let on = focus == w.name, hot = hover == "worker." + w.name, s = paint.s, k = opacity * (focus != nil && !on ? hot ? 0.85 : 0.5 : 1)
        let color = w.gone ? ChatLook.fg : w.rgb
        if on {
            paint.fill(r, color, (w.gone ? 0.09 : 0.28) * k, radius: r.height / 2)
            sol_canvas_stroke_rounded(paint.canvas.raw, r.x + 0.6 * s, r.y + 0.6 * s, r.width - 1.2 * s, r.height - 1.2 * s, r.height / 2 - 0.6 * s, color, (w.gone ? 0.35 : 1) * k, 1.2 * s)
        } else if hot {
            paint.fill(r, color, 0.13 * k, radius: r.height / 2)
        }
        let sq = UIRect(x: r.x + Bar.pad * s, y: r.y + (r.height - Bar.square * s) / 2, width: Bar.square * s, height: Bar.square * s)
        if w.gone {
            let line = 1.5 * s
            sol_canvas_stroke_rounded(paint.canvas.raw, sq.x + line / 2, sq.y + line / 2, sq.width - line, sq.height - line, 2.5 * s - line / 2, w.rgb, WorkerTint.faded * k, line)
        } else {
            paint.fill(sq, w.rgb, k, radius: 2.5 * s)
        }
        let x = sq.maxX + Bar.gap * s, end = r.maxX - (Bar.pad + (waits ? Bar.gap + Bar.dot : 0)) * s
        if named { paint.label(w.name, UIRect(x: x, y: r.y, width: max(0, end - x) + 2, height: r.height), pixels: Bar.font * s, flags: 1, color: WorkerTint.text(w.rgb), alpha: (w.gone ? WorkerTint.faded : 1) * k) }
        if waits { waitingDot(UIRect(x: r.maxX - (Bar.pad + Bar.dot) * s, y: r.y + (r.height - Bar.dot * s) / 2, width: Bar.dot * s, height: Bar.dot * s), k, paint) }
    }

    // MARK: No room

    /// Too narrow for even one of them: the symbol and who's shown, which open the menu. The name comes before the title, and
    /// is cut short only when that's not enough (or left out, with room for a letter or two).
    private func menuPill(_ list: [Bar.Worker], _ waits: Set<String>, from: Float, title: Float, to right: Float, mid: Float, _ paint: ChatPaint) -> (title: Bool, branchEnd: Float) {
        filter.rect = nil
        let s = paint.s, w = focus.flatMap { f in list.first { $0.name == f } }
        // The dot's for whoever asks: which, the menu says. Not where it'd cut the name short.
        let name = w?.name ?? ChatFocus.everyone, full = paint.width(name, pixels: Bar.font * s, flags: 1).rounded(.up), dotW = (Bar.gap + Bar.dot) * s
        var fixed = (Bar.symbolW + 6 + Bar.pad * 2 + (w == nil ? 0 : Bar.square + Bar.gap)) * s
        let asks = !waits.isDisjoint(with: list.map(\.name)) && fixed + full + dotW <= right - from
        if asks { fixed += dotW }
        let titled = fixed + full <= right - from - title
        var nameW = titled ? full : min(full, right - from - fixed)
        if nameW < min(full, 24 * s) {
            nameW = 0
            if w == nil { fixed = Bar.symbolW * s }
        }
        let x = right - fixed - nameW
        filterSymbol(x: x, mid: mid, paint)
        let r = UIRect(x: x + (Bar.symbolW + 6) * s, y: mid - Bar.pillH / 2 * s, width: right - x - (Bar.symbolW + 6) * s, height: Bar.pillH * s)
        if let w { filterPill(w, asks, in: r, 1, named: nameW > 0, paint) } else if nameW > 0 {
            paint.fill(r, ChatLook.fg, hover == "filter.menu" ? 0.18 : 0.13, radius: r.height / 2)
            paint.label(name, UIRect(x: r.x + Bar.pad * s, y: r.y, width: nameW + 2, height: r.height), pixels: Bar.font * s, flags: 1, color: ChatLook.fg)
            if asks { waitingDot(UIRect(x: r.maxX - (Bar.pad + Bar.dot) * s, y: mid - Bar.dot / 2 * s, width: Bar.dot * s, height: Bar.dot * s), 1, paint) }
        }
        headerHits.append(("filter.menu", UIRect(x: x - 2 * s, y: r.y, width: right - x + 2 * s, height: r.height)))
        return (titled, x - 14 * s)
    }

    /// Everyone and each worker, to pick from.
    private func filterMenu(under r: UIRect) {
        guard let pane else { return }
        var items = [MenuItem(title: ChatFocus.everyone, isChecked: focus == nil, run: { [weak self] in self?.focus(on: nil) }), .separator]
        for w in filterWorkers {
            var item = MenuItem(title: w.name, isChecked: focus == w.name, run: { [weak self] in self?.focus(on: w.name) })
            if needs.waits.contains(w.name) { item.detail = "needs you" }
            item.picture = { canvas, box in
                let side = (box.width * 0.6).rounded()
                sol_canvas_fill_rounded(canvas.raw, box.x + (box.width - side) / 2, box.y + (box.height - side) / 2, side, side, side * 0.3, w.rgb, 1)
            }
            items.append(item)
        }
        pane.showChatMenu(items, r, false)
    }

    // MARK: Clicks

    /// What a click on a part of the header's filter does; false for another id.
    func performFilter(_ id: String) -> Bool {
        if id.hasPrefix("worker.") {
            let name = String(id.dropFirst(7))
            focus(on: focus == name ? nil : name)
            return true
        }
        switch id {
        case "filter.everyone": focus(on: nil)
        case "filter.words", "filter.menu": if let r = headerHits.last(where: { $0.id == id })?.rect { filterMenu(under: r) }
        case "filter.left", "filter.right":
            guard let rect = filter.rect else { return true }
            let past = filter.row.waitingPast(needs.waits, scroll: filter.scroll, shown: Double(rect.width / scale), dot: Double(Bar.pad + Bar.dot / 2))
            if let i = id == "filter.left" ? past.left : past.right { slideFilter(to: i) }
        default: return false
        }
        invalidate()
        return true
    }

    // MARK: Scrolling

    /// The wheel, or a swipe along it (`sideways`), over the workers: they move along. False when it's not over them, or they all fit.
    func wheelFilter(notches: Float, x: Float, y: Float, sideways: Bool = false) -> Bool {
        guard shown, let r = filter.rect, r.contains(x, y), filter.row.most(Double(r.width / scale)) > 0 else { return false }
        filter.slide = nil
        filter.scroll = filter.row.clamped(filter.scroll + Double(sideways ? notches : -notches) * 72, Double(r.width / scale))
        invalidate()
        return true
    }

    /// Slides until pill `i` is wholly in view.
    private func slideFilter(to i: Int) {
        guard let r = filter.rect else { return }
        let to = filter.row.revealing(i, from: filter.slide?.to ?? filter.scroll, shown: Double(r.width / scale), fade: filter.fade + Bar.dotRoom)
        guard abs(to - filter.scroll) > 0.5 else { return }
        filter.slide = (filter.scroll, to, Date())
        guard !filter.sliding else { return }
        filter.sliding = true
        tickFilter()
    }

    private func stepFilter() {
        guard let g = filter.slide else { return }
        let t = min(1, Date().timeIntervalSince(g.start) / Bar.slideTime)
        filter.scroll = g.from + (g.to - g.from) * (1 - pow(1 - t, 3))
        if t >= 1 { filter.slide = nil }
    }

    /// Frames asked for while it slides.
    private func tickFilter() {
        later(1.0 / 60) { [weak self] in
            guard let self else { return }
            self.invalidate()
            if self.filter.slide == nil { self.filter.sliding = false } else { self.tickFilter() }
        }
    }
}
