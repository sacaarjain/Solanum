import CCanvas
import Foundation

// "Needs you", over the chat's box, as on the Mac (ChatNeedsYou.swift there): every question still waiting for you, Claude's
// (Core's ChatWorkers.waiting: each stays until it's settled) and those of workers stopped on one on their own screens, the
// newest at the top. One line until it's clicked, then it slides open on a row for each: a click goes to it, and under the
// pointer a row has Reply and ✕ (not shown again); Clear all takes Claude's own off at once. With the chat filtered to a
// worker, its own come first. It gives way to the lists and menus that open over the box.

/// The bar: what waits (none: it isn't shown), whether it's open, and how far its rows are scrolled.
struct ChatNeeds {
    var asks: [ChatWorkers.Ask] = []
    /// Each one's text on a line.
    var lines: [String] = []
    /// How many of them, the first, are the one worker's the chat shows (nil: everyone shows).
    var own: Int?
    /// The workers a question waits from or about, for their dots in the header.
    var waits = Set<String>()
    var open = false
    /// It's sliding open or shut: how much of its rows showed when that began, and when.
    var slide: (part: Float, at: Date)?
    var scrolled: Float = 0
    /// Where it was drawn last.
    var rect: UIRect?

    static let headH: Float = 34, rowH: Float = 34, maxRows = 6, slideTime: TimeInterval = 0.19

    /// How much of its rows shows: 0 folded, 1 open, and between as it slides.
    var part: Float {
        let to: Float = open ? 1 : 0
        guard let slide else { return to }
        let t = min(1, max(0, Date().timeIntervalSince(slide.at) / Self.slideTime))
        return slide.part + (to - slide.part) * Float(1 - pow(1 - t, 3))
    }

    /// How tall it is in a chat `room` tall, at a scale: its rows are no more than about half of that.
    func height(in room: Float, _ s: Float) -> Float {
        guard !asks.isEmpty else { return 0 }
        let fit = max(2, Int(room * 0.45 / (Self.rowH * s))), rows = Float(min(asks.count, Self.maxRows, fit))
        return ((Self.headH + rows * Self.rowH * part) * s).rounded()
    }

    static func line(_ t: String) -> String { t.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ") }

    static func askID(_ worker: String) -> String { "worker:\(worker):" }

    /// `asks` with the workers stopped on a question (its name, and what it asks), each once: not when the Lead's words
    /// already ask it, after it was told of it or with the same text.
    static func adding(_ stopped: [Stopped], to asks: [ChatWorkers.Ask], items: [ChatItem]) -> [ChatWorkers.Ask] {
        var out = asks
        for s in stopped {
            let theirs = asks.filter { $0.worker == s.name }
            if !theirs.isEmpty {
                if theirs.contains(where: { ChatQuotes.quotes($0.text, s.text) || ChatQuotes.quotes(s.text, $0.text) }) { continue }
                let told = items.lastIndex { item in
                    guard case .solanum(let t) = item.kind, t.hasPrefix("[Solanum]"),
                          let n = ChatWorkers.note(t.dropFirst("[Solanum]".count).trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
                    return n.name == s.name && n.kind == .asks
                }
                if let told, items[told...].contains(where: { i in theirs.contains { $0.item == i.id } }) { continue }
            }
            out.append(ChatWorkers.Ask(id: askID(s.name) + s.text, kind: .worker, item: nil, worker: s.name, text: s.text))
        }
        return out
    }

    /// A worker stopped on a question on its own screen.
    struct Stopped: Equatable {
        var name: String
        var text: String
    }

    /// What it's worked out from: again only when one of these changed.
    struct From: Equatable {
        var version: Int
        var asks: [ChatWorkers.Ask]
        var stopped: [Stopped]
        var dismissed: Set<String>
        var focus: String?
    }
}

extension ChatController {
    // MARK: What waits

    /// Brought up to date, with each tick and when what it's from changes: what the Lead's chat leaves waiting, and the
    /// workers stopped on a question now.
    func refreshNeeds() {
        let stopped = stoppedWorkers()
        // One that's gone on: its next question shows, even in the same words.
        for id in dismissed where id.hasPrefix("worker:") && !stopped.contains(where: { id.hasPrefix(ChatNeeds.askID($0.name)) }) { dismissed.remove(id) }
        let from = ChatNeeds.From(version: itemsVersion, asks: workers.asks, stopped: stopped, dismissed: dismissed, focus: focus)
        guard from != needsFrom else { return }
        needsFrom = from
        var asks = stopped.isEmpty ? workers.asks : ChatNeeds.adding(stopped, to: workers.asks, items: items)
        asks.removeAll { dismissed.contains($0.id) }
        asks = ChatWorkers.newestFirst(asks)
        // One worker's first, and whose each is, for the dots in the header.
        let waits = Set(asks.flatMap { ChatFocus.who($0, items: items, workers) })
        var own: Int?
        if let f = focus {
            let split = ChatFocus.asks(asks, on: f, items: items, workers)
            asks = split.own + split.others
            own = split.own.count
        }
        guard asks != needs.asks || own != needs.own || waits != needs.waits else { return }
        needs.asks = asks
        needs.lines = asks.map { ChatNeeds.line($0.text) }
        needs.own = own
        needs.waits = waits
        if asks.isEmpty {
            needs.open = false
            needs.slide = nil
        }
        invalidate()
    }

    /// The project's workers waiting for an answer in their own tabs, and what each asks (its screen read once a second).
    private func stoppedWorkers() -> [ChatNeeds.Stopped] {
        guard let pane, let p = ProjectBook.led(by: pane) else { return [] }
        let waiting = p.workers.filter { $0.pane?.agentShown?.status == .waiting }
        if waiting.isEmpty {
            if !stoppedRead.isEmpty { stoppedRead = [:] }
            return []
        }
        stoppedRead = stoppedRead.filter { read in waiting.contains { $0.name == read.key } }
        return waiting.map { w in
            if let r = stoppedRead[w.name], Date().timeIntervalSince(r.at) < 1 { return .init(name: w.name, text: r.text) }
            let lines = w.pane.flatMap { q in ChatLog.agentQuestion((0..<q.terminal.rows).map { q.terminal.screen[$0].text() }, kind: q.agent?.kind)?.text } ?? w.askedAbout
            let text = AgentRailStatus.asks(lines) ?? "Waiting for an answer in its tab"
            stoppedRead[w.name] = (text, Date())
            return .init(name: w.name, text: text)
        }
    }

    func dismissNeed(_ i: Int) {
        if needs.asks.indices.contains(i) { dismiss([needs.asks[i]]) }
    }

    /// Claude's own questions, which Clear all takes off. (A worker stopped on one waits whatever's closed here.)
    private var clearable: [ChatWorkers.Ask] { needs.asks.filter { $0.kind == .question } }

    /// Opens it or folds it, sliding: frames are asked for only while it does.
    private func toggleNeeds() {
        let part = needs.part, sliding = needs.slide != nil
        needs.open.toggle()
        if needs.open { needs.scrolled = 0 }
        needs.slide = (part, Date())
        if !sliding { stepNeeds() }
    }

    private func stepNeeds() {
        guard let slide = needs.slide else { return }
        if Date().timeIntervalSince(slide.at) >= ChatNeeds.slideTime { needs.slide = nil }
        invalidate()
        if needs.slide != nil { later(1.0 / 120) { [weak self] in self?.stepNeeds() } }
    }

    // MARK: Drawing

    /// Something Claude Code's or the box's is listed over the box, where the bar is.
    private var needsCovered: Bool { screenMenu != nil || page != nil || opening != nil || !suggestions.isEmpty }

    /// Where the bar goes over the box, in the chat's `a`; nil when nothing waits (or not enough to show).
    func needsFrame(_ paint: ChatPaint, over box: UIRect, in a: UIRect) -> UIRect? {
        let h = needs.height(in: box.y - a.y, paint.s)
        guard h > 0 else { return nil }
        return UIRect(x: box.x, y: (box.y - 8 * paint.s - h).rounded(), width: box.width, height: h)
    }

    func drawNeeds(_ paint: ChatPaint, in r: UIRect) {
        needs.rect = nil
        guard !needsCovered, let first = needs.lines.first else { return }
        needs.rect = r
        let s = paint.s, fg = ChatLook.fg, headH = ChatNeeds.headH * s, font = 12.5 * s, none = needs.own == 0
        paint.fill(r, TerminalPalette.isDark ? 0x000000 : fg, TerminalPalette.isDark ? 0.28 : 0.04, radius: 12 * s)
        // Its line: how many, the first one's text while it's folded, and which way it opens.
        if hover == "need.toggle", !needs.open { paint.fill(r, fg, 0.05, radius: 12 * s) }
        paint.fill(UIRect(x: r.x + 13 * s, y: r.y + headH / 2 - 4 * s, width: 8 * s, height: 8 * s), none ? ChatLook.dim : AgentStatus.waiting.rgb, none ? 0.5 : 1, radius: 4 * s)
        let said = ChatFocus.needs(needs.asks.count, own: needs.own), title = said.said, tw = paint.width(title, pixels: font, flags: 1)
        var x = r.x + 31 * s
        paint.label(title, UIRect(x: x, y: r.y, width: min(tw + 2, r.width - 60 * s), height: headH), pixels: font, flags: 1, color: fg, alpha: none ? 0.6 : 0.92)
        x += tw + 9 * s
        if let t = said.more ?? (needs.open ? nil : first) { paint.label(t, UIRect(x: x, y: r.y, width: max(0, r.maxX - 36 * s - x), height: headH), pixels: font, color: ChatLook.dim) }
        paint.icon(needs.open ? 0xE70D : 0xE70E, UIRect(x: r.maxX - 28 * s, y: r.y, width: 16 * s, height: headH), pixels: 9 * s, color: ChatLook.dim)
        hits.append(("need.toggle", UIRect(x: r.x, y: r.y, width: r.width, height: headH)))
        if needs.open, clearable.count > 1 {
            let w = paint.width("Clear all", pixels: font)
            paint.label("Clear all", UIRect(x: r.maxX - 40 * s - w, y: r.y, width: w + 2, height: headH), pixels: font, color: hover == "need.clear" ? fg : TerminalPalette.accent)
            hits.append(("need.clear", UIRect(x: r.maxX - 46 * s - w, y: r.y, width: w + 12 * s, height: headH)))
        }
        if r.height > headH { drawNeedRows(paint, in: UIRect(x: r.x, y: r.y + headH, width: r.width, height: r.height - headH), of: r) }
        paint.stroke(r, fg, 0.14, radius: 12 * s)
    }

    private func mostScrolled(_ part: UIRect, _ s: Float) -> Float { max(0, Float(needs.asks.count) * ChatNeeds.rowH * s - part.height) }

    private func drawNeedRows(_ paint: ChatPaint, in part: UIRect, of bar: UIRect) {
        let s = paint.s, fg = ChatLook.fg, rowH = ChatNeeds.rowH * s, font = 12.5 * s, most = mostScrolled(part, s)
        needs.scrolled = min(max(0, needs.scrolled), most)
        let look = workerLook()
        sol_canvas_push_clip(paint.canvas.raw, part.x, part.y, part.width, part.height)
        // They come in as it opens.
        let sliding = needs.slide != nil
        if sliding { sol_canvas_push_opacity(paint.canvas.raw, min(1, needs.part * 1.4)) }
        for (i, a) in needs.asks.enumerated() {
            let r = UIRect(x: part.x, y: part.y + Float(i) * rowH - needs.scrolled, width: part.width, height: rowH)
            let top = max(r.y, part.y), foot = min(r.maxY, part.maxY)
            guard foot > top else { continue }
            let row = "need.\(i)", reply = "need.reply.\(i)", close = "need.close.\(i)"
            let hot = hover == row || hover == reply || hover == close
            if hot {
                // Square but at the bar's own rounded foot.
                let round = 12 * s, flat = min(foot, bar.maxY - round)
                if flat > top { paint.fill(UIRect(x: r.x, y: top, width: r.width, height: flat - top), fg, 0.07) }
                if foot > bar.maxY - round {
                    let from = max(top, bar.maxY - round)
                    sol_canvas_push_clip(paint.canvas.raw, r.x, from, r.width, foot - from)
                    paint.fill(bar, fg, 0.07, radius: round)
                    sol_canvas_pop_clip(paint.canvas.raw)
                }
            }
            paint.fill(UIRect(x: r.x, y: r.y.rounded(), width: r.width, height: max(1, s.rounded())), fg, 0.08)
            func seen(_ x: Float, _ w: Float) -> UIRect { UIRect(x: x, y: top, width: w, height: foot - top) }
            hits.append((row, seen(r.x, r.width)))
            var x = r.x + 12 * s, right = r.maxX - 12 * s
            if hot {
                paint.icon(0xE711, UIRect(x: right - 16 * s, y: r.y, width: 16 * s, height: rowH), pixels: 9 * s, color: hover == close ? fg : ChatLook.dim)
                hits.append((close, seen(right - 20 * s, 28 * s)))
                right -= 26 * s
                let w = paint.width("Reply", pixels: font)
                paint.label("Reply", UIRect(x: right - w, y: r.y, width: w + 2, height: rowH), pixels: font, color: hover == reply ? fg : TerminalPalette.accent)
                hits.append((reply, seen(right - w - 6 * s, w + 10 * s)))
                right -= w + 12 * s
            }
            if let name = a.worker, let rgb = look.rgb(name) {
                let high = ChatPaint.chipHeight(tag: true) * s, w = min(paint.chipWidth(name, tag: true), r.width * 0.45)
                paint.chip(name, rgb, UIRect(x: x, y: r.y + (rowH - high) / 2, width: w, height: high), tag: true, gone: look.gone[name] != nil)
                x += w + 9 * s
            } else if a.worker != nil || !workers.names.isEmpty {
                let who = a.worker ?? "Lead", w = min(paint.width(who, pixels: font), r.width * 0.4)
                paint.label(who, UIRect(x: x, y: r.y, width: w + 2, height: rowH), pixels: font, color: fg, alpha: 0.85)
                x += w + 9 * s
            }
            paint.label(needs.lines[i], UIRect(x: x, y: r.y, width: max(0, right - x), height: rowH), pixels: 13 * s, color: fg)
        }
        if most > 0, !sliding {
            // More than show: where its rows are.
            let knob = max(20 * s, part.height * part.height / (part.height + most))
            let y = part.y + 2 * s + (part.height - 4 * s - knob) * needs.scrolled / most
            paint.fill(UIRect(x: part.maxX - 5 * s, y: y, width: 3 * s, height: knob), fg, 0.25, radius: 1.5 * s)
        }
        if sliding { sol_canvas_pop_opacity(paint.canvas.raw) }
        sol_canvas_pop_clip(paint.canvas.raw)
    }

    // MARK: Clicks

    /// What a click on a part of the bar does; false for an id that isn't its.
    func performNeed(_ id: String) -> Bool {
        guard id.hasPrefix("need.") else { return false }
        func row(_ prefix: String) -> Int? { id.hasPrefix(prefix) ? Int(id.dropFirst(prefix.count)) : nil }
        if id == "need.toggle" {
            toggleNeeds()
        } else if id == "need.clear" {
            dismiss(clearable)
        } else if let i = row("need.close.") {
            dismissNeed(i)
        } else if let i = row("need.reply."), needs.asks.indices.contains(i) {
            reply(needs.asks[i].text, worker: needs.asks[i].worker)
        } else if let i = row("need."), needs.asks.indices.contains(i) {
            goTo(needs.asks[i])
        }
        return true
    }

    /// The wheel over the open bar's rows; false when it isn't there, or all of them show.
    func wheelNeeds(notches: Float, x: Float, y: Float) -> Bool {
        guard needs.open, let r = needs.rect, r.contains(x, y) else { return false }
        let part = UIRect(x: r.x, y: r.y + ChatNeeds.headH * scale, width: r.width, height: r.height - ChatNeeds.headH * scale), most = mostScrolled(part, scale)
        guard most > 0 else { return false }
        needs.scrolled = min(max(0, needs.scrolled - notches * ChatNeeds.rowH * scale), most)
        invalidate()
        return true
    }

    /// The message a question's in, with the question in view, flashed; a stopped worker's own tab.
    func goTo(_ a: ChatWorkers.Ask) {
        guard let id = a.item else {
            if let w = a.worker { openThread(w) }
            return
        }
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        // Another worker's shows with everyone's.
        if let f = focus, !ChatFocus.who(a, items: items, workers).contains(f) { focus(on: nil) }
        // Under a folded message of yours, or among earlier ones: shown first.
        if let of = items[..<i].last(where: { if case .user = $0.kind { return true } else { return false } }) { collapsedTurns.remove(of.id) }
        bring(id)
        pendingShow = (id, a.text)
        let at = Date()
        flashedItem = (id, at)
        // It holds a moment, then fades.
        for t in stride(from: 0.6, through: Self.flashTime + 0.05, by: 0.05) {
            later(t) { [weak self] in
                guard let self, self.flashedItem?.at == at else { return }
                if Date().timeIntervalSince(at) >= Self.flashTime { self.flashedItem = nil }
                self.invalidate()
            }
        }
        invalidate()
    }

    private static let flashTime: TimeInterval = 1.1

    /// How far up from its end the conversation goes for the question just gone to (`pendingShow`), once it's laid out: its
    /// message's top near the view's, or when that's longer than the view, the question itself in the middle. nil when it's
    /// in view already.
    func scrollShowing(_ placed: [ChatPlaced], content: Float, view: UIRect, paint: ChatPaint) -> Float? {
        guard let show = pendingShow else { return nil }
        pendingShow = nil
        guard let p = placed.first(where: { $0.id == show.item }) else { return nil }
        let top = content - view.height - min(max(fromBottom, 0), ChatText.maxScroll(content: content, view: view.height)), margin = 24 * paint.s
        func inView(_ y: Float, _ h: Float) -> Bool { y >= top && y + h <= top + view.height }
        if p.h > view.height - margin, let y = place(of: show.text, in: p, paint) {
            return inView(y, 21 * paint.s) ? nil : content - view.height - (y - view.height / 2)
        }
        return inView(p.y, p.h) ? nil : content - view.height - (p.y - margin)
    }

    /// Where `text` is in a message, going by its letters and digits (a message's words are placed one by one).
    private func place(of text: String, in p: ChatPlaced, _ paint: ChatPaint) -> Float? {
        func plain(_ s: String) -> [Character] { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let wanted = String(plain(text).prefix(40))
        var said = "", ys: [Float] = []
        for op in p.ops {
            var word = "", y: Float = 0
            switch op {
            case let .text(t, r, _, _, _, _): (word, y) = (t, r.y)
            case let .mono(t, _, my, _, _, _): (word, y) = (t, my)
            default: continue
            }
            let c = plain(word)
            said += String(c)
            ys += Array(repeating: p.y + y, count: c.count)
        }
        guard !wanted.isEmpty, let found = said.range(of: wanted) else { return nil }
        let i = said.distance(from: said.startIndex, to: found.lowerBound)
        return ys.indices.contains(i) ? ys[i] : nil
    }

    /// The message gone to, lit a moment.
    func drawFlash(_ placed: [ChatPlaced], _ paint: ChatPaint, x0: Float, top: Float, width w: Float) {
        guard let f = flashedItem, let p = placed.first(where: { $0.id == f.item }) else { return }
        let left = Self.flashTime - Date().timeIntervalSince(f.at)
        guard left > 0 else { return }
        let s = paint.s, a = Float(min(1, left / 0.5)), r = UIRect(x: x0 - 8 * s, y: top + p.y - 7 * s, width: w + 16 * s, height: p.h + 14 * s)
        paint.fill(r, TerminalPalette.accent, 0.12 * a, radius: 12 * s)
        paint.stroke(r, TerminalPalette.accent, 0.8 * a, radius: 12 * s, thickness: 1.5 * s)
    }
}
