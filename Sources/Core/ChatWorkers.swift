import Foundation

// Which worker each part of a Lead's chat is about, in the worker's own color: its reports and questions, what the Lead
// did about them, and the Lead's replies, block by block (one reply can ask about several workers). It's all from names:
// Solanum knows its workers' names, and which one a message it wrote to the Lead is about; nothing's guessed beyond
// "a reply to one worker's report is about that worker", or, once it's gone on to others, by the words it shares with them. Also the replies quoting a part of the chat, and the questions
// still waiting for the user (the "Needs you" bar). Foundation only: Windows reads it too.

/// A worker's color: its place in `all`. Kept clear of the states' colors (green done, orange working, purple asking, red
/// failed), which stay on the round dots; a worker's own color is on squares, lines, names and cards.
enum WorkerColors {
    /// Blue, pink, cyan, yellow, lime, sand; as sRGB.
    static let all: [UInt32] = [0x5B8DEF, 0xE36FA8, 0x3FB8C9, 0xE9B949, 0xA9C74E, 0xC79F78]

    static func rgb(_ index: Int) -> UInt32 { all[((index % all.count) + all.count) % all.count] }

    /// The color for a worker called `name`: the one it had (a name used again keeps its color), else the first that no
    /// worker still in the project has, else the one the fewest have. `given`: every worker's so far, gone ones too.
    static func pick(_ name: String, given: [String: Int], live: Set<String>) -> Int {
        if let had = given[name] { return had }
        func uses(_ i: Int, _ names: (String) -> Bool) -> Int { given.reduce(0) { $0 + ($1.value % all.count == i && names($1.key) ? 1 : 0) } }
        return all.indices.min { a, b in
            let la = uses(a, live.contains), lb = uses(b, live.contains)
            if la != lb { return la < lb }
            let ga = uses(a) { _ in true }, gb = uses(b) { _ in true }
            return ga != gb ? ga < gb : a < b
        } ?? 0
    }

    /// Every worker's color in a chat: the project's own where it has one, the rest given in the order the chat names them
    /// (an old conversation, whose project is gone).
    static func fill(_ names: [String], given: [String: Int]) -> [String: Int] {
        var out = given
        for n in names where out[n] == nil { out[n] = pick(n, given: out, live: Set(out.keys)) }
        return out
    }
}

/// The names to look for in a chat's text.
struct WorkerNames: Equatable {
    /// Longest first, so "perf-windows" isn't taken for "perf".
    private(set) var names: [String]
    /// The characters a name can start with: most text has none to look at further.
    private let starts: Set<Character>
    /// Each as bytes, and the bytes one can start with.
    private let bytes: [[UInt8]]
    private let firstBytes: [Bool]

    init(_ list: [String]) {
        names = Set(list.filter { !$0.isEmpty }).sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
        starts = Set(names.compactMap(\.first))
        bytes = names.map { Array($0.utf8) }
        var firsts = [Bool](repeating: false, count: 256)
        for b in bytes { firsts[Int(b[0])] = true }
        firstBytes = firsts
    }

    /// Whether any of them may be in a text: its letters are there, whole name or not.
    func maybe(in text: String) -> Bool {
        guard !names.isEmpty else { return false }
        var t = text
        return t.withUTF8 { u in
            for i in 0..<u.count where firstBytes[Int(u[i])] {
                for b in bytes where b.count <= u.count - i {
                    var k = 1
                    while k < b.count, u[i + k] == b[k] { k += 1 }
                    if k == b.count { return true }
                }
            }
            return false
        }
    }

    var isEmpty: Bool { names.isEmpty }

    /// A run of a block's text. `strong`: bold or inline code, where a name that's an everyday word ("docs") is meant as one.
    struct Piece: Equatable {
        var text: String
        var strong = false
    }

    struct Mention: Equatable {
        var name: String
        /// Which piece it's in, and where: the name alone (not "solanum/" before it).
        var piece: Int
        var range: Range<String.Index>
    }

    /// The names in a block, in order. A name counts whole: not in a longer word or name, a path ("docs/setup.md") or a
    /// file ("docs.md"), but in its branch ("solanum/fix-login"). One with no hyphen is likely an everyday word, so it
    /// counts only at the block's start, in bold or code, or in quotes.
    func mentions(in pieces: [Piece]) -> [Mention] {
        // Most text has none of them, which is quicker to see than to go through it a character at a time.
        guard !names.isEmpty, pieces.contains(where: { maybe(in: $0.text) }) else { return [] }
        var out: [Mention] = []
        var atStart = true
        for (p, piece) in pieces.enumerated() {
            let t = piece.text
            var i = t.startIndex
            while i < t.endIndex {
                let c = t[i]
                let before = i > t.startIndex ? t[t.index(before: i)] : nil
                if starts.contains(c), Self.canStart(after: before, in: t, at: i), let name = names.first(where: { t[i...].hasPrefix($0) && Self.canEnd(t, t.index(i, offsetBy: $0.count)) }) {
                    let end = t.index(i, offsetBy: name.count)
                    let quoted = before.map { "\"'“‘".contains($0) } ?? false
                    if name.contains("-") || atStart || piece.strong || quoted || before == "/" { out.append(Mention(name: name, piece: p, range: i..<end)) }
                    atStart = false
                    i = end
                    continue
                }
                if !c.isWhitespace, !"[(\"'“‘*".contains(c) { atStart = false }
                i = t.index(after: i)
            }
        }
        return out
    }

    private static func isNamePart(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "-" || c == "_" }

    private static func canStart(after c: Character?, in t: String, at i: String.Index) -> Bool {
        guard let c else { return true }
        if c == "/" { return t[..<i].hasSuffix("solanum/") }
        return !isNamePart(c) && c != "." && c != "@" && c != "~"
    }

    private static func canEnd(_ t: String, _ i: String.Index) -> Bool {
        guard i < t.endIndex else { return true }
        let c = t[i]
        if isNamePart(c) || c == "/" { return false }
        // "docs.md" is a file; "docs." ends a sentence.
        if c == "." { let n = t.index(after: i); return n == t.endIndex || !(t[n].isLetter || t[n].isNumber) }
        return true
    }

    /// A block that opens by naming one worker, "fix-login: Should an empty…", "**fix-login** — …", "[fix-login] …": the
    /// Lead's told to start its points so (ProjectReports.nameEachPoint). The name's drawn as a tag and the text goes on
    /// from `rest` (a piece, and where in it).
    struct Tag: Equatable {
        var name: String
        var piece: Int
        var rest: String.Index
    }

    func tag(_ pieces: [Piece], mentions: [Mention]) -> Tag? {
        guard let m = mentions.first, pieces[..<m.piece].allSatisfy({ $0.text.allSatisfy(\.isWhitespace) }),
              pieces[m.piece].text[..<m.range.lowerBound].allSatisfy({ $0.isWhitespace || "[(\"“`".contains($0) }) else { return nil }
        var p = m.piece, i = m.range.upperBound, sawMark = false, bracket = false
        while p < pieces.count {
            let t = pieces[p].text
            while i < t.endIndex {
                let c = t[i]
                if c == ":" || c == "—" || c == "–" { if sawMark { return Tag(name: m.name, piece: p, rest: i) }; sawMark = true }
                else if c == "]" || c == ")" || c == "\"" || c == "”" { bracket = bracket || c == "]" }
                else if c == "-", !sawMark, t.index(after: i) < t.endIndex, t[t.index(after: i)] == " " { sawMark = true }
                else if !c.isWhitespace { return sawMark || bracket ? Tag(name: m.name, piece: p, rest: i) : nil }
                i = t.index(after: i)
            }
            p += 1
            if p < pieces.count { i = pieces[p].text.startIndex }
        }
        return nil  // Only the name: a heading, say, which shows as it is.
    }

    /// Plain text's names: a note's, a question's.
    func named(in text: String) -> [String] {
        var out: [String] = []
        for m in mentions(in: [Piece(text: text)]) where !out.contains(m.name) { out.append(m.name) }
        return out
    }
}

/// Goes through one message's blocks in order, telling whose each is.
struct WorkerBlocks {
    enum Kind: Equatable {
        case heading(Int)
        /// A list's item, and how deep it's nested.
        case item(Int)
        case paragraph
        /// A quote or a table: its own names, else as the block before it.
        case other
        /// Code: never read for names, as the block before it.
        case code
    }

    struct Block: Equatable {
        /// Whose it is: a line in its color goes beside it. nil: nobody's, or several workers'.
        var worker: String?
        var mentions: [WorkerNames.Mention] = []
        var tag: WorkerNames.Tag?
        /// It names nobody: `worker` is whose report it answers, or (once it's gone on to others) by its words, or nil.
        var guessed = false
        /// Every worker it's about, for showing only one's (ChatFocus): whose it is, or the several it's under, and those it names.
        var about: [String] = []
    }

    private enum Owner: Equatable {
        case unsaid, worker(String), several([String])
    }

    let names: WorkerNames
    /// The worker whose report or question this message answers (ChatWorkers.turns), for the blocks that name none.
    let turn: String?
    private var section = Owner.unsaid
    private var sectionLevel = 7
    private var items: [(depth: Int, owner: Owner)] = []
    private var last = Owner.unsaid
    /// The block before was a paragraph a list or code under it belongs to: one ending in ":", opening with a worker's name
    /// ("fix-login: the sign-in"), or all bold about one, as a title is.
    private var leadIn = false
    /// What's been said of each worker so far in the message, in order: once it's gone on to another than the one it answers,
    /// a block that names nobody may be about either.
    private var said: [(worker: String, text: String)] = []

    /// Whose a block naming nobody is, from the words it shares with what was said of each ("commit the zoom fix?", after
    /// "fix-zoom: the zoom fix works"); nil when they don't tell.
    private func likely(_ pieces: [WorkerNames.Piece]) -> String? {
        let words = ChatWorkers.contentWords(pieces.map(\.text).joined()).subtracting(Self.common)
        let shared = said.map { ($0.worker, words.intersection(ChatWorkers.contentWords($0.text)).count) }.sorted { $0.1 > $1.1 }
        guard let best = shared.first, best.1 >= 2, shared.count < 2 || shared[1].1 < best.1 else { return nil }
        return best.0
    }

    /// Words that say nothing of whose something is.
    private static let common: Set<String> = ["one", "once", "if", "are", "may", "without", "was", "were", "has", "have", "not", "no", "but", "by", "from", "will", "still", "before", "after",
                                              "until", "any", "all", "first", "last", "what", "which", "than", "there", "here", "my", "your", "i'll", "some", "each", "as", "so", "about"]

    init(names: WorkerNames, turn: String?) {
        self.names = names
        self.turn = turn
    }

    /// `rows`: for a table, the row each piece is in, its header's 0. One that names a single worker in passing, in a cell or
    /// two, isn't that one's: only with it in the header, or in most of the rows.
    mutating func next(_ kind: Kind, _ pieces: [WorkerNames.Piece], rows: [Int]? = nil) -> Block {
        let found = kind == .code ? [] : names.mentions(in: pieces)
        let tag = names.tag(pieces, mentions: found)
        var distinct: [String] = []
        for m in found where !distinct.contains(m.name) { distinct.append(m.name) }
        var own: Owner = tag.map { .worker($0.name) } ?? (distinct.count == 1 ? .worker(found[0].name) : distinct.isEmpty ? .unsaid : .several(distinct))
        if let rows, let all = rows.max(), distinct.count == 1 {
            let named = Set(found.map { rows.indices.contains($0.piece) ? rows[$0.piece] : 0 })
            if !named.contains(0), named.count * 2 <= all { own = .unsaid }
        }
        var owner = own
        switch kind {
        case .heading(let level):
            items = []
            if own != .unsaid || level <= sectionLevel { section = own; sectionLevel = own == .unsaid ? 7 : level }
            if own == .unsaid { owner = section }
        case .item(let depth):
            items.removeAll { $0.depth >= depth }
            if own == .unsaid { owner = items.last?.owner ?? (leadIn ? last : section) }
            if items.isEmpty, own == .unsaid, owner == .unsaid { owner = section }
            items.append((depth, owner))
        case .paragraph:
            items = []
            if own == .unsaid { owner = section }
        case .other, .code:
            if own == .unsaid { owner = last == .unsaid ? section : last }
        }
        if case .item = kind {} else {
            let end = pieces.last { !$0.text.allSatisfy(\.isWhitespace) }?.text.last { !$0.isWhitespace }
            let title: Bool
            if case .worker = own { title = tag != nil || pieces.allSatisfy { $0.strong || $0.text.allSatisfy(\.isWhitespace) } } else { title = false }
            leadIn = kind == .paragraph && (end == ":" || title)
        }
        last = owner
        let worker: String?, about: [String]
        var guessed = false
        switch owner {
        case .worker(let n): worker = n; about = [n]
        case .several(let list): worker = nil; about = list
        case .unsaid where turn != nil && said.contains { $0.worker != turn }:
            worker = likely(pieces)
            guessed = true
            // (Whoever it may be about sees it.)
            about = worker.map { [$0] } ?? said.map(\.worker) + (said.contains { $0.worker == turn } ? [] : [turn].compactMap { $0 })
        case .unsaid: worker = turn; about = turn.map { [$0] } ?? []; guessed = turn != nil
        }
        if let w = worker, !names.isEmpty, kind != .code {
            let text = pieces.map(\.text).joined() + " "
            if let i = said.firstIndex(where: { $0.worker == w }) { said[i].text += text } else { said.append((w, text)) }
        }
        return Block(worker: worker, mentions: found, tag: tag, guessed: guessed, about: about + distinct.filter { !about.contains($0) })
    }

    /// A parsed Markdown block (MarkdownDoc), as `next` takes it.
    mutating func next(_ block: MarkdownDoc.Block) -> Block {
        switch block {
        case .heading(let level, let spans): return next(.heading(level), Self.pieces(spans))
        case .paragraph(let spans): return next(.paragraph, Self.pieces(spans))
        case .listItem(let depth, _, _, let spans): return next(.item(depth), Self.pieces(spans))
        case .quote(let spans): return next(.other, Self.pieces(spans))
        case .table(let header, let rows):
            var spans: [MarkdownDoc.Span] = [], at: [Int] = []
            for (i, row) in ([header] + rows).enumerated() {
                for cell in row {
                    spans += cell + [.init(text: " ", style: .plain)]
                    at += Array(repeating: i, count: cell.count + 1)
                }
            }
            return next(.other, Self.pieces(spans), rows: at)
        case .code: return next(.code, [])
        case .rule:
            items = []
            return Block()
        }
    }

    /// Spans as pieces, one for one.
    static func pieces(_ spans: [MarkdownDoc.Span]) -> [WorkerNames.Piece] {
        spans.map { s in
            switch s.style {
            case .bold, .boldItalic, .code: return .init(text: s.text, strong: true)
            default: return .init(text: s.text)
            }
        }
    }
}

enum ChatWorkers {
    // MARK: Whose each item is

    /// The workers a message from Solanum is about: those that report in it, the one it's from or that's asking, else
    /// those it names. None for tab notices and the Lead's messages to a worker.
    static func about(_ message: String, names: WorkerNames) -> [String] {
        guard message.hasPrefix("[Solanum]") else { return [] }
        let body = message.dropFirst("[Solanum]".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard ChatCards.tabNotices(body).isEmpty else { return [] }
        let reports = ProjectReports.workerNames(inReport: body)
        if !reports.isEmpty { return reports }
        if let n = note(body) { return [n.name] }
        return names.named(in: body)
    }

    /// For each of a chat's items, the worker it's about while it names nobody: what comes after a message from Solanum
    /// about one worker is about that one, until the next message (yours or Solanum's). The message itself is too.
    static func turns(_ items: [ChatItem], names: WorkerNames) -> [String?] { turns(items) { _, t in about(t, names: names) } }

    /// `about` looked up with the item's id, for a caller that keeps the answers (ChatWorkerReader).
    fileprivate static func turns(_ items: [ChatItem], about: (String, String) -> [String]) -> [String?] {
        var now: String?
        return items.map { item in
            switch item.kind {
            case .solanum(let t):
                let who = about(item.id, t)
                now = who.count == 1 ? who[0] : nil
                return now
            case .assistant, .tools: return now
            case .plan: return nil
            case .user, .brief, .started, .notice: now = nil; return nil
            case .output: return nil
            }
        }
    }

    /// Every worker a chat names, in the order they come up: plans, starts, reports, questions, and calls about them.
    static func names(in items: [ChatItem]) -> [String] { names(in: items, kept: { $1() }) }

    fileprivate static func names(in items: [ChatItem], kept: (String, () -> [String]) -> [String]) -> [String] {
        var out: [String] = [], seen = Set<String>()
        func add(_ n: String) { if seen.insert(n).inserted { out.append(n) } }
        for item in items {
            switch item.kind {
            case .plan(let p): p.workers.forEach { add($0.name) }
            case .started(let n): n.forEach(add)
            case .tools(let calls): calls.forEach { $0.workers.forEach(add) }
            case .solanum(let t) where t.hasPrefix("[Solanum]"):
                kept(item.id) {
                    let body = t.dropFirst("[Solanum]".count).trimmingCharacters(in: .whitespacesAndNewlines)
                    return ProjectReports.workerNames(inReport: body) + [note(body)?.name].compactMap { $0 }
                }.forEach(add)
            default: continue
            }
        }
        return out
    }

    // MARK: A worker's message to the Lead

    struct Note: Equatable {
        enum Kind: Equatable { case says, asks }
        var name: String
        var kind: Kind
        /// What it says, or the question and its options, without what Solanum tells the Lead to do about it.
        var text: String
    }

    /// A "[Solanum]" message (without that prefix) that's one worker's: `From "csv-export": …` (tell_lead), or
    /// `"csv-export" is asking something and is stopped until it's answered: …`.
    static func note(_ body: String) -> Note? {
        if body.hasPrefix("From \""), let end = body.range(of: "\": ") {
            let name = String(body[body.index(body.startIndex, offsetBy: 6)..<end.lowerBound])
            guard ProjectTools.cleanName(name) == name else { return nil }
            let text = String(body[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return Note(name: name, kind: text.hasSuffix("?") ? .asks : .says, text: text)
        }
        guard body.hasPrefix("\""), let end = body.range(of: "\" is asking something and is stopped until it's answered:") else { return nil }
        let name = String(body[body.index(after: body.startIndex)..<end.lowerBound])
        guard ProjectTools.cleanName(name) == name else { return nil }
        var text = String(body[end.upperBound...])
        for tail in ["\nAnswer it with answer_worker", "\n(Its screen shows no menu"] { if let r = text.range(of: tail) { text = String(text[..<r.lowerBound]) } }
        return Note(name: name, kind: .asks, text: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Waiting for you

    /// Something that waits for the user, for the "Needs you" bar.
    struct Ask: Equatable {
        enum Kind: Equatable {
            /// A question in the Lead's words.
            case question
            /// A worker's stopped on a question on its own screen.
            case worker
            /// A plan to start or keep.
            case plan
        }
        /// Stays the same while it waits (for dismissing it): the item's id and the question's place in it.
        var id: String
        var kind: Kind
        /// The chat's item it's in (nil: a worker's own, which opens its tab).
        var item: String?
        var worker: String?
        var text: String
        /// `worker` is only by its words (WorkerBlocks), or nobody's said.
        var guessed = false
    }

    /// The questions in one of the Lead's replies: each sentence ending in "?", the last one of a block standing for it,
    /// with whose it is. Not those in code, quotes, headings or tables.
    static func questions(in text: String, names: WorkerNames, turn: String?) -> [(text: String, worker: String?, guessed: Bool)] {
        guard text.contains("?") else { return [] }
        var blocks = WorkerBlocks(names: names, turn: turn)
        var out: [(String, String?, Bool)] = []
        for block in MarkdownDoc.parse(text) {
            let whose = blocks.next(block)
            let spans: [MarkdownDoc.Span]
            switch block {
            case .paragraph(let s), .listItem(_, _, _, let s): spans = s
            default: continue
            }
            var plain = ""
            for (i, s) in spans.enumerated() {
                if let t = whose.tag, i < t.piece { continue }
                plain += whose.tag.map { i == $0.piece ? String(s.text[$0.rest...]) : s.text } ?? s.text
            }
            if let q = lastQuestion(plain) { out.append((q, whose.worker, whose.guessed)) }
        }
        return out
    }

    /// The last sentence of `t` that's a question ("OK to delete it?"), with the one before it when it's only a few words.
    static func lastQuestion(_ t: String) -> String? {
        let c = Array(t)
        func ends(_ i: Int) -> Bool { i + 1 >= c.count || c[i + 1].isWhitespace || "\")”’*".contains(c[i + 1]) }
        // Not one in quotation marks: that's someone's words, or an example.
        guard let q = c.indices.last(where: { c[$0] == "?" && ends($0) && !($0 + 1 < c.count && "\"”’".contains(c[$0 + 1])) }) else { return nil }
        func start(before i: Int) -> Int {
            var k = i - 1
            while k >= 0 { if ".!?\n".contains(c[k]), ends(k) { return k + 1 }; k -= 1 }
            return 0
        }
        var s = start(before: q)
        if q - s < 28, s > 0 { s = start(before: s - 1) }
        let out = String(c[s...q]).trimmingCharacters(in: .whitespacesAndNewlines)
        return out.filter(\.isLetter).count < 2 ? nil : out
    }

    /// What in a Lead's chat waits for the user, oldest first. A question counts in the last thing the Lead said before it
    /// stopped (what it says between its tool calls it goes on to answer itself), and stays until it's settled: by a message
    /// of yours that quotes it (ChatQuotes), or is plainly its answer (ChatQuestions.answered; one to a worker, "fix-login:
    /// yes", is to that one's alone), or by Claude, which checks off what you've answered in other words
    /// (settle_questions). `stay`: the first item from which that's so; before it, your next message ends them all. `busy`:
    /// the Lead's working, so the end of its chat isn't the end of its turn. `dismissed`: asks closed by hand.
    static func waiting(_ items: [ChatItem], names: WorkerNames, turns: [String?], busy: Bool, dismissed: Set<String> = [], stay: Int = 0) -> [Ask] {
        waiting(items, names: names, turns: turns, spoken: ChatFocus.spoken(items, turns: turns, names: names), busy: busy, dismissed: dismissed, stay: stay) { questions(in: $1, names: names, turn: $2) }
    }

    fileprivate static func waiting(_ items: [ChatItem], names: WorkerNames, turns: [String?], spoken: [String?], busy: Bool, dismissed: Set<String>, stay: Int,
                                    questions: (String, String, String?) -> [(text: String, worker: String?, guessed: Bool)]) -> [Ask] {
        var out: [Ask] = []
        var lastSaid: Int?
        func close() {
            defer { lastSaid = nil }
            guard let i = lastSaid, case .assistant(let t) = items[i].kind else { return }
            for (n, q) in questions(items[i].id, t, turns.indices.contains(i) ? turns[i] : nil).enumerated() {
                out.append(Ask(id: "\(items[i].id)?\(n)", kind: .question, item: items[i].id, worker: q.worker, text: q.text, guessed: q.guessed))
            }
            // (Now, not at the end: once the latest is answered, so are those it stood for.)
            out = latest(out)
        }
        for (i, item) in items.enumerated() {
            switch item.kind {
            case .assistant: lastSaid = i
            case .tools(let calls):
                for c in calls where c.settles?.isEmpty != true {
                    let gone = ChatQuestions.matching(c.settles, out).ids
                    out.removeAll { gone.contains($0.id) }
                }
                // Checking questions off isn't going on with the work: what it said just before is still its last word.
                if calls.isEmpty || calls.contains(where: { $0.settles?.isEmpty == true }) { lastSaid = nil }
            case .user(let t):
                close()
                let quotes = ChatQuotes.parts(t, names: names).compactMap { $0.quoted ? $0.words : nil }
                if !quotes.isEmpty {
                    out.removeAll { a in quotes.contains { ChatQuotes.quotes($0, a.text) } }
                    continue
                }
                // To one worker: only its own.
                let to = ChatFocus.address(t, names: names)
                let theirs = to.map { w in out.filter { a in ChatFocus.who(a, names: names, spoken: items.lastIndex { $0.id == a.item }.flatMap { $0 < spoken.count ? spoken[$0] : nil }).contains(w.name) } } ?? out
                let gone = i < stay ? Set(theirs.map(\.id)) : ChatQuestions.answered(by: to?.rest ?? t, theirs)
                out.removeAll { gone.contains($0.id) }
            case .solanum: close()
            case .started, .brief: close(); out = []
            case .plan(let p):
                lastSaid = nil
                if !p.answered {
                    let n = p.workers.count
                    out.append(Ask(id: item.id, kind: .plan, item: item.id, worker: nil, text: "Start \(n == 1 ? "this worker" : "these \(n) workers")?"))
                }
            case .notice, .output: continue
            }
        }
        if !busy { close() }
        return out.filter { !dismissed.contains($0.id) }
    }

    /// Asked again in a later reply, in much the same words: the latest stands for them all. (Two in one reply are two.)
    /// It stays whose it was when the latest asking doesn't name anyone.
    private static func latest(_ asks: [Ask]) -> [Ask] {
        guard asks.count > 1 else { return asks }
        var asks = asks
        let words = asks.map { contentWords($0.text) }
        return asks.indices.filter { i in
            guard let by = asks.indices.first(where: { j in
                guard j > i, asks[i].kind == .question, asks[j].kind == .question, asks[i].item != asks[j].item,
                      asks[i].worker == asks[j].worker || asks[i].worker == nil || asks[j].worker == nil || asks[i].guessed || asks[j].guessed else { return false }
                // Said of one worker, then again in a reply to another's report: the same, when it says enough to tell
                // ("Ready to merge?" could be either's).
                let sameWorker = asks[i].worker == asks[j].worker || asks[i].worker == nil || asks[j].worker == nil
                guard sameWorker || min(words[i].count, words[j].count) >= 5 else { return false }
                if words[i] == words[j] { return true }
                let both = words[i].intersection(words[j]).count
                return both >= 3 && Double(both) >= 0.6 * Double(min(words[i].count, words[j].count))
            }) else { return true }
            if asks[by].worker == nil || asks[by].guessed, let w = asks[i].worker { (asks[by].worker, asks[by].guessed) = (w, asks[i].guessed) }
            return false
        }.map { asks[$0] }
    }

    /// As "Needs you" lists them: the newest at the top, those asked in one message in the order they are in it.
    static func newestFirst(_ asks: [Ask]) -> [Ask] {
        var groups: [[Ask]] = []
        for a in asks { if let i = a.item, groups.last?.last?.item == i { groups[groups.count - 1].append(a) } else { groups.append([a]) } }
        return groups.reversed().flatMap { $0 }
    }

    private static let smallWords: Set<String> = ["want", "me", "to", "do", "you", "should", "i", "the", "a", "an", "it", "its", "is", "in", "on", "of", "for", "and", "or", "so",
                                                  "can", "shall", "ok", "that", "this", "these", "those", "they", "them", "when", "now", "with", "at", "then", "be", "would", "like"]

    static func contentWords(_ t: String) -> Set<String> {
        Set(t.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "-" || $0 == "/") }.map(String.init)).subtracting(smallWords)
    }
}

/// A worker that's no longer in the project: its chip fades, and its cards say so.
enum WorkerGone: Equatable {
    case merged, removed

    var word: String { self == .merged ? "Merged" : "Removed" }
}

extension ChatWorkers {
    /// What a chat says of its workers' comings and goings: those that have been in the project (a plan's own haven't yet),
    /// and those whose work went in since they were last started.
    static func comings(_ items: [ChatItem], about: (String, String) -> [String]) -> (been: Set<String>, merged: Set<String>) {
        var been = Set<String>(), merged = Set<String>()
        func started(_ names: [String]) {
            been.formUnion(names)
            merged.subtract(names)
        }
        for item in items {
            switch item.kind {
            case .started(let names): started(names)
            case .tools(let calls):
                for c in calls where !c.workers.isEmpty && !c.failed && c.result != nil {
                    switch ClaudeTranscript.solanumTool(c.name) {
                    case "start_workers"?: started(c.workers)
                    case "merge_worker"?: if c.result?.hasPrefix("Merged ") == true { merged.formUnion(c.workers) }
                    default: been.formUnion(c.workers)
                    }
                }
            case .solanum(let t) where t.hasPrefix("[Solanum]"):
                let who = about(item.id, t)
                been.formUnion(who)
                // What you merged yourself, from its card or in Git Changes.
                if t.contains("Merged solanum/") || t.contains("The user merged ") { merged.formUnion(who.filter { t.contains("Merged solanum/\($0) ") || t.contains("The user merged \($0)") }) }
            default: continue
            }
        }
        return (been.union(merged), merged)
    }
}

/// One chat's workers, followed as it grows: what each item came to is kept, so a message more costs that message and not
/// the conversation. Used from one thread (the chat's reading queue).
final class ChatWorkerReader {
    struct Result: Equatable {
        var names = WorkerNames([])
        /// For each item, the worker it's about while it names nobody (WorkerBlocks' `turn`).
        var turns: [String?] = []
        var asks: [ChatWorkers.Ask] = []
        /// Every worker's color (WorkerColors.rgb), gone ones too.
        var colors: [String: Int] = [:]
        /// Those that have left the project since.
        var gone: [String: WorkerGone] = [:]
        /// For showing only what's about one worker (ChatFocus.swift): `turns` with your messages to one worker counted too,
        /// and every worker some part of each item is about.
        var spoken: [String?] = []
        var about: [[String]] = []
    }

    private var names = WorkerNames([])
    private var said: [String: [String]] = [:]
    private var about: [String: [String]] = [:]
    private var questions: [String: [(text: String, worker: String?, guessed: Bool)]] = [:]
    private var spokenTo: [String: String?] = [:]
    private var parts: [String: (turn: String?, size: Int, about: [String])] = [:]

    private func asked(_ id: String, _ text: String, _ turn: String?) -> [(text: String, worker: String?, guessed: Bool)] {
        if let q = questions[id] { return q }
        let q = ChatWorkers.questions(in: text, names: names, turn: turn)
        questions[id] = q
        return q
    }

    /// `given`: the project's colors, and so its workers' names; `live`: those in it now (nil: not known, so only those the
    /// chat says were merged count as gone); `busy`: the Lead's working.
    func read(_ items: [ChatItem], given: [String: Int], live: Set<String>? = nil, busy: Bool, dismissed: Set<String> = [], stay: Int = 0) -> Result {
        let inChat = ChatWorkers.names(in: items) { id, find in
            if let n = said[id] { return n }
            let n = find()
            said[id] = n
            return n
        }
        let colors = WorkerColors.fill(inChat, given: given), now = WorkerNames(Array(colors.keys))
        if now != names {
            names = now
            about = [:]
            questions = [:]
            spokenTo = [:]
            parts = [:]
        }
        // An ordinary chat: only what it asks.
        guard !names.isEmpty else {
            return Result(asks: ChatWorkers.waiting(items, names: names, turns: [], spoken: [], busy: busy, dismissed: dismissed, stay: stay, questions: asked), colors: [:])
        }
        let turns = ChatWorkers.turns(items) { id, text in
            if let a = about[id] { return a }
            let a = ChatWorkers.about(text, names: names)
            about[id] = a
            return a
        }
        let spoken = ChatFocus.spoken(items, turns: turns) { id, text in
            if let w = spokenTo[id] { return w }
            let w = ChatFocus.told(text, names: names)
            spokenTo[id] = .some(w)
            return w
        }
        let asks = ChatWorkers.waiting(items, names: names, turns: turns, spoken: spoken, busy: busy, dismissed: dismissed, stay: stay, questions: asked)
        let (been, merged) = ChatWorkers.comings(items) { id, _ in about[id] ?? [] }
        var gone: [String: WorkerGone] = [:]
        for n in live.map({ been.union(given.keys).subtracting($0) }) ?? merged { gone[n] = merged.contains(n) ? .merged : .removed }
        let all = zip(items, spoken).map { item, turn -> [String] in
            // Only texts take reading; what a group of tool calls is on can grow.
            let size: Int
            switch item.kind {
            case .assistant(let t), .user(let t): size = t.utf8.count
            case .solanum: return about[item.id] ?? []
            default: return ChatFocus.about(item, names: names, turn: turn)
            }
            if let p = parts[item.id], p.turn == turn, p.size == size { return p.about }
            let a = ChatFocus.about(item, names: names, turn: turn)
            parts[item.id] = (turn, size, a)
            return a
        }
        return Result(names: names, turns: turns, asks: asks, colors: colors, gone: gone, spoken: spoken, about: all)
    }
}

/// Replying to a part of the chat: the part goes in the box as a Markdown quote ("> …"), and what you type goes under it.
/// It's the message's own text, so it's edited, sent and read like the rest of it.
enum ChatQuotes {
    /// Longer than this it's cut: enough to tell which part it is (Claude has the whole of it above).
    static let maxLength = 600

    /// `text` as a quote, named for its worker when it doesn't name it itself.
    static func quote(_ text: String, worker: String?) -> String {
        var t = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count > maxLength { t = String(t.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines) + "…" }
        if let w = worker, WorkerNames([w]).named(in: t).isEmpty { t = w + ": " + t }
        return t.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces).isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
    }

    /// The box's text with a quote added at its end, and an empty line under it to type on (the caret goes at the end).
    static func adding(_ text: String, worker: String?, to box: String) -> String {
        var b = box
        while let c = b.last, c.isWhitespace { b.removeLast() }
        return (b.isEmpty ? "" : b + "\n\n") + quote(text, worker: worker) + "\n"
    }

    struct Part: Equatable {
        /// Without its "> "s, when quoted.
        var text: String
        var quoted: Bool
        /// Whose the quote is; your words under it are to that one too.
        var worker: String?
        /// Without the "fix-login: " a quote opens with (`quote` adds it), to find part of a question by.
        var words: String { worker.flatMap { text.hasPrefix($0 + ":") ? String(text.dropFirst($0.count + 1)) : nil } ?? text }
    }

    /// A message of yours as its quotes and your words, in order; one part when it quotes nothing.
    static func parts(_ message: String, names: WorkerNames) -> [Part] {
        guard message.hasPrefix(">") || message.contains("\n>") else { return [Part(text: message, quoted: false)] }
        var out: [(lines: [String], quoted: Bool)] = []
        for line in message.components(separatedBy: "\n") {
            let q = line == ">" || line.hasPrefix("> ")
            let l = q ? String(line.dropFirst(line == ">" ? 1 : 2)) : line
            if out.last?.quoted == q { out[out.count - 1].lines.append(l) } else { out.append(([l], q)) }
        }
        var worker: String?
        return out.compactMap { p in
            let t = p.lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return nil }
            if p.quoted {
                let who = names.named(in: t)
                let pieces = [WorkerNames.Piece(text: t)]
                worker = names.tag(pieces, mentions: names.mentions(in: pieces))?.name ?? (who.count == 1 ? who[0] : nil)
            }
            return Part(text: t, quoted: p.quoted, worker: worker)
        }
    }

    /// Where the quoted lines are in the box as it's typed in, for drawing them as quotes: each line's range without its
    /// newline.
    static func quotedLines(_ box: String) -> [Range<String.Index>] {
        guard box.hasPrefix(">") || box.contains("\n>") else { return [] }
        var out: [Range<String.Index>] = [], i = box.startIndex
        while true {
            let end = box[i...].firstIndex(of: "\n") ?? box.endIndex
            let l = box[i..<end]
            if l == ">" || l.hasPrefix("> ") { out.append(i..<end) }
            guard end < box.endIndex else { return out }
            i = box.index(after: end)
        }
    }

    /// Whether `quote` is (or has in it) the question `ask`: by their letters and digits alone, as Markdown's marks go when
    /// text is picked in the chat.
    static func quotes(_ quote: String, _ ask: String) -> Bool {
        func plain(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }
        let q = plain(quote), a = plain(ask)
        guard !a.isEmpty, !q.isEmpty else { return false }
        // Part of the question is enough, when it's more than a word or two.
        return q.contains(a) || (q.count >= 12 && a.contains(q)) || (a.count > 40 && q.contains(String(a.suffix(40))))
    }
}
