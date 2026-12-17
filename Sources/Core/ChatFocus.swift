import Foundation

// A Lead's chat showing only what's about one worker: which messages show, which parts of one, what the thin lines in
// place of the rest say, whose the questions waiting are, the name put in front of what you send, and how the workers
// fit in the chat's header. Whose each part is comes from ChatWorkers.swift (ChatWorkerReader keeps it as the chat
// grows), so going to a worker is only picking from that. Foundation only: Windows reads it too.

enum ChatFocus {
    // MARK: What each message is about

    /// The one worker a message of yours is to: the one it opens with ("fix-login: …"), else the only one it names or
    /// quotes. nil when that's nobody, or several.
    static func told(_ message: String, names: WorkerNames) -> String? {
        if let a = address(message, names: names) { return a.name }
        let who = named(message, names: names)
        return who.count == 1 ? who[0] : nil
    }

    /// The workers a message of yours names or quotes.
    static func named(_ message: String, names: WorkerNames) -> [String] {
        guard names.maybe(in: message) else { return [] }
        var out = names.named(in: message)
        for p in ChatQuotes.parts(message, names: names) { if p.quoted, let w = p.worker, !out.contains(w) { out.append(w) } }
        return out
    }

    /// `turns` (ChatWorkers.turns), and what the Lead says after a message of yours to one worker is about that one too,
    /// as after one worker's report; so is what it says after you've started one.
    static func spoken(_ items: [ChatItem], turns: [String?], names: WorkerNames) -> [String?] {
        spoken(items, turns: turns) { told($1, names: names) }
    }

    /// `told` looked up with the item's id, for a caller that keeps the answers (ChatWorkerReader).
    static func spoken(_ items: [ChatItem], turns: [String?], told: (String, String) -> String?) -> [String?] {
        var to: String?
        return items.enumerated().map { i, item in
            switch item.kind {
            case .user(let t): to = told(item.id, t); return to
            case .started(let names): to = names.count == 1 ? names[0] : nil; return to
            case .solanum, .brief: to = nil
            case .assistant, .tools: return (i < turns.count ? turns[i] : nil) ?? to
            case .plan, .notice, .output: break
            }
            return i < turns.count ? turns[i] : nil
        }
    }

    /// Every worker some part of an item is about. `turn`: whose it is while it names nobody (`spoken`).
    static func about(_ item: ChatItem, names: WorkerNames, turn: String?) -> [String] {
        switch item.kind {
        case .user(let t): return named(t, names: names)
        case .assistant(let t):
            let whole = turn.map { [$0] } ?? []
            guard names.maybe(in: t) else { return whole }
            var blocks = WorkerBlocks(names: names, turn: turn), out: [String] = []
            for b in MarkdownDoc.parse(t) { for w in blocks.next(b).about where !out.contains(w) { out.append(w) } }
            return out
        case .tools(let calls):
            var out: [String] = []
            for c in calls { for w in c.workers where !out.contains(w) { out.append(w) } }
            if let turn, !out.contains(turn), calls.contains(where: \.workers.isEmpty) { out.append(turn) }
            return out
        case .solanum(let t): return ChatWorkers.about(t, names: names)
        case .plan(let p): return p.workers.map(\.name)
        case .started(let n): return n
        case .brief, .notice, .output: return []
        }
    }

    // MARK: Which messages show

    enum Row: Equatable {
        /// An item, by its place in the chat. `whole`: all of it, not only its parts about the worker (`parts`).
        case item(Int, whole: Bool)
        /// Those left out, one after another, with one line in their place.
        case others(Others)
    }

    struct Others: Equatable {
        var items: ClosedRange<Int>
        /// The first one's id, which stays the same as more follow it.
        var id: String
        var messages = 0
        var calls = 0
        /// What its line says.
        var text: String { messages > 0 ? ChatFocus.messages(messages) : ChatFocus.calls(calls) }
    }

    /// The chat on one worker. One of your messages shows when it names or quotes the worker, or when the reply to it has
    /// something about it. `opened`: items shown all the same, whole (a line clicked). `sent`: your messages sent from
    /// here while only this worker's shown, which stay with what the Lead says to them, whoever it's about. `hidden`: items
    /// that don't show in any case.
    static func rows(_ items: [ChatItem], _ found: ChatWorkerReader.Result, on worker: String, opened: Set<String> = [], sent: Set<String> = [],
                     hidden: (ChatItem) -> Bool = { _ in false }) -> [Row] {
        var shows = [Bool](repeating: false, count: items.count), whole = shows
        // Your messages what comes now is the reply to (several, sent one after another).
        var asked: [Int] = [], lastWasYours = false, keeping = false
        for (i, item) in items.enumerated() {
            let own = i < found.about.count && found.about[i].contains(worker)
            shows[i] = own
            switch item.kind {
            case .user:
                asked = lastWasYours ? asked + [i] : [i]
                lastWasYours = true
                keeping = sent.contains(item.id)
                if keeping { shows[i] = true; whole[i] = true }
            case .output:
                // What a command of yours printed goes with it (below).
                break
            case .solanum, .brief, .started:
                asked = []
                lastWasYours = false
                keeping = false
            case .assistant, .tools, .plan, .notice:
                lastWasYours = false
                if own { asked.forEach { shows[$0] = true } }
                if keeping { shows[i] = true; whole[i] = true }
            }
            if opened.contains(item.id) { shows[i] = true; whole[i] = true }
        }
        var out: [Row] = [], left: Others?, yours = false
        func close() {
            if let l = left, l.messages + l.calls > 0 { out.append(.others(l)) }
            left = nil
        }
        for (i, item) in items.enumerated() {
            if hidden(item) { continue }
            var on = shows[i], m = 1, c = 0
            switch item.kind {
            case .user: yours = on
            case .output: on = on || yours; m = 0
            case .tools(let calls): m = 0; c = max(1, calls.count)
            default: break
            }
            if on {
                close()
                out.append(.item(i, whole: whole[i]))
            } else {
                var l = left ?? Others(items: i...i, id: item.id)
                l.items = l.items.lowerBound...i
                l.messages += m
                l.calls += c
                left = l
            }
        }
        close()
        return out
    }

    // MARK: Which parts of a message show

    /// Whether one of a reply's blocks shows. One naming several workers, this one among them, does.
    static func shows(_ about: [String], on worker: String) -> Bool { about.contains(worker) }

    /// Which of a message's blocks show, and how many lines are left out (a rule between blocks isn't one, and goes).
    static func parts(_ blocks: [MarkdownDoc.Block], whose: [WorkerBlocks.Block], on worker: String) -> (shows: [Bool], left: Int) {
        var left = 0
        let on = zip(blocks, whose).map { b, w -> Bool in
            if case .rule = b { return false }
            if shows(w.about, on: worker) { return true }
            left += 1
            return false
        }
        return (on, left)
    }

    // MARK: What's said in place of the rest

    private static func count(_ n: Int, _ one: String) -> String { "\(n) \(one)\(n == 1 ? "" : "s") about others" }
    static func messages(_ n: Int) -> String { count(n, "message") }
    /// With only tool calls left out.
    static func calls(_ n: Int) -> String { count(n, "tool call") }
    /// Within a reply.
    static func lines(_ n: Int) -> String { count(n, "more line") }
    /// Within a card of several workers' reports.
    static func reports(_ n: Int) -> String { count(n, "more report") }

    static let filter = "Filter chat"
    static let everyone = "Everyone"
    static let placeholder = "Message Claude about this worker…"

    // MARK: Words on a worker's card, and tooltips

    /// To its own tab, while it has one.
    static let openWorker = "Open worker"
    static func openTip(_ name: String) -> String { "Go to \(name)'s own tab" }
    /// What a click on its name in the header does. `shown`: the chat shows only that worker; `short`: no room for the name.
    static func filterTo(_ name: String, shown: Bool, short: Bool) -> String { shown ? "Show everyone" : short ? filter : "Filter to \(name)" }
    static func filterTip(_ name: String, shown: Bool) -> String { shown ? "Show everyone in this chat again" : "Show only what's about \(name) in this chat" }

    // MARK: What waits for you

    /// The workers a question is from or about: its own, else those it names, else the one the message it's in answers.
    static func who(_ a: ChatWorkers.Ask, items: [ChatItem], _ found: ChatWorkerReader.Result) -> [String] {
        let i = a.worker == nil ? items.lastIndex { $0.id == a.item } : nil
        if a.kind == .plan { return i.flatMap { $0 < found.about.count ? found.about[$0] : nil } ?? [] }
        return who(a, names: found.names, spoken: i.flatMap { $0 < found.spoken.count ? found.spoken[$0] : nil })
    }

    static func who(_ a: ChatWorkers.Ask, names: WorkerNames, spoken: String?) -> [String] {
        if let w = a.worker { return [w] }
        let said = a.kind == .plan ? [] : names.named(in: a.text)
        return said.isEmpty && a.kind != .plan ? spoken.map { [$0] } ?? [] : said
    }

    /// "Needs you" on one worker: its own questions first, then the others', each in the order they were.
    static func asks(_ asks: [ChatWorkers.Ask], on worker: String, items: [ChatItem], _ found: ChatWorkerReader.Result) -> (own: [ChatWorkers.Ask], others: [ChatWorkers.Ask]) {
        var own: [ChatWorkers.Ask] = [], others: [ChatWorkers.Ask] = []
        for a in asks { if who(a, items: items, found).contains(worker) { own.append(a) } else { others.append(a) } }
        return (own, others)
    }

    /// What "Needs you" says, and after it in gray. `own`: how many are the worker's (nil: everyone shows).
    static func needs(_ all: Int, own: Int?) -> (said: String, more: String?) {
        let n = own ?? all
        let said = n == 0 ? "Nothing here needs you" : n == 1 ? "1 needs you" : "\(n) need you"
        return (said, all > n ? "+\(all - n) from others" : nil)
    }

    // MARK: What you send

    /// A message with "fix-login: " in front, so the Lead knows who it's about: in front of your own words when it opens
    /// with a quote (which has to start its line). As it is when it's a command, opens with the name (or is to another worker
    /// by its own), or quotes the worker. Done as it's sent: a message keeps the name it went with.
    static func addressed(_ message: String, to worker: String, names all: WorkerNames) -> String {
        guard let first = message.first(where: { !$0.isWhitespace }), first != "/", first != "!" else { return message }
        let names = WorkerNames([worker])
        guard !ChatQuotes.parts(message, names: names).contains(where: { $0.quoted && $0.worker == worker }), let at = words(message) else { return message }
        let own = String(message[at...])
        guard address(own, names: all) == nil else { return message }
        if let m = names.mentions(in: [.init(text: own)]).first, own[..<m.range.lowerBound].allSatisfy({ !$0.isLetter && !$0.isNumber && !$0.isNewline }) { return message }
        return message[..<at] + worker + ": " + own
    }

    /// Where your own words start, past the quote a message opens with; nil when there are none.
    static func words(_ message: String) -> String.Index? {
        var i = message.startIndex
        while i < message.endIndex {
            let end = message[i...].firstIndex(where: \.isNewline) ?? message.endIndex, line = message[i..<end]
            if line != ">", !line.hasPrefix("> "), !line.allSatisfy(\.isWhitespace) { return i }
            guard end < message.endIndex else { return nil }
            i = message.index(after: end)
        }
        return nil
    }

    /// The worker a message (or your words under a quote) opens with, "fix-login: …", which shows as its pill, and the rest.
    static func address(_ text: String, names: WorkerNames) -> (name: String, rest: String)? {
        guard let name = names.names.first(where: { text.hasPrefix($0) && text.dropFirst($0.count).hasPrefix(": ") }) else { return nil }
        return (name, String(text.dropFirst(name.count + 2)))
    }
}

/// The workers in a Lead's chat header: "Filter chat", Everyone, then a pill for each in a row that scrolls sideways when
/// they don't all fit.
struct ChatFilterRow: Equatable {
    /// Each worker's name, and how wide its pill is.
    var pills: [(name: String, width: Double)] = []
    static let gap: Double = 3
    /// The least of the row that shows beside the words "Filter chat" when it doesn't all fit.
    static let roomy: Double = 300

    static func == (a: ChatFilterRow, b: ChatFilterRow) -> Bool { a.pills.count == b.pills.count && zip(a.pills, b.pills).allSatisfy { $0 == $1 } }

    var width: Double { pills.reduce(0) { $0 + $1.width } + Self.gap * Double(max(0, pills.count - 1)) }
    var widest: Double { pills.map(\.width).max() ?? 0 }
    /// Where a pill starts in the row, unscrolled.
    func x(_ i: Int) -> Double { pills[..<i].reduce(0) { $0 + $1.width + Self.gap } }

    // MARK: Fitting

    struct Fit: Equatable {
        /// "Filter chat" beside its symbol.
        var words: Bool
        /// How much of the branch there's room for, and of the row.
        var branch: Double
        var row: Double
        /// Too narrow for even one pill: the symbol and who's picked, which open a menu of them all.
        var menu = false
    }

    /// How it all fits in `room`, from the title's end to the Chat | Terminal switch. As that gets narrow the words go
    /// first (`words` wide), then the branch is cut short; the row is never narrower than its widest pill. `fixed`: the symbol
    /// and Everyone. Each with the gap beside it.
    func fit(room: Double, branch: Double, words: Double, fixed: Double) -> Fit {
        let left = room - branch - fixed
        if left - words >= min(width, Self.roomy) { return Fit(words: true, branch: branch, row: min(width, left - words)) }
        if left >= min(width, widest) { return Fit(words: false, branch: branch, row: min(width, left)) }
        if room - fixed >= widest { return Fit(words: false, branch: room - fixed - widest, row: widest) }
        return Fit(words: false, branch: 0, row: 0, menu: true)
    }

    // MARK: Scrolling

    func most(_ shown: Double) -> Double { max(0, width - shown) }
    func clamped(_ scroll: Double, _ shown: Double) -> Double { min(max(0, scroll), most(shown)) }

    /// The scroll with pill `i` wholly in view, clear of the fade at the edges where there's more: as it is when it is already.
    func revealing(_ i: Int, from scroll: Double, shown: Double, fade: Double) -> Double {
        guard pills.indices.contains(i) else { return clamped(scroll, shown) }
        let a = x(i), b = a + pills[i].width, m = min(fade, max(0, (shown - pills[i].width) / 2))
        return clamped(a - m < scroll ? a - m : b + m > scroll + shown ? b + m - shown : scroll, shown)
    }

    /// The nearest worker past each edge with a question waiting. `dot`: how far in from a pill's end its dot is; it's past
    /// an edge when that isn't in view.
    func waitingPast(_ waits: Set<String>, scroll: Double, shown: Double, dot: Double) -> (left: Int?, right: Int?) {
        let at = pills.indices.filter { waits.contains(pills[$0].name) }.map { (i: $0, x: x($0) + pills[$0].width - dot) }
        return (at.last { $0.x < scroll + dot }?.i, at.first { $0.x > scroll + shown - dot }?.i)
    }

    /// The scroll that keeps what's in view where it is as workers come and go: the first pill in view that's still there.
    func keeping(_ scroll: Double, of old: ChatFilterRow) -> Double {
        for (i, p) in old.pills.enumerated() where old.x(i) + p.width > scroll {
            if let j = pills.firstIndex(where: { $0.name == p.name }) { return scroll + x(j) - old.x(i) }
        }
        return scroll
    }
}

extension WorkerNames {
    /// Whether any of them may be in a text: most have none, and needn't be gone through.
    func maybe(in text: String) -> Bool { names.contains { text.contains($0) } }
}
