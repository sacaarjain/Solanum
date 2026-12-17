import Foundation

// The pure parts of the tools agents drive web pages with (open_page, page_screenshot, page_read, page_console,
// page_eval, page_act; the Mac's AgentPages.swift does the rest): the address an agent asks for, checked by the same
// rules as the user's own pages (WebSites.validate), what page_act's arguments ask for, and the buffer a page's console
// messages wait in until the agent reads them. Foundation only.

enum PageTools {
    // MARK: Addresses

    /// An address an agent asked for: one without a scheme gets https://, or http:// for an address on the local
    /// network (as the address bar does); one starting "/", "./", "../", "?" or "#" is taken from `base` (the page's own
    /// address). Then the user's rules (WebSites.validate): plain http only to the local network.
    static func address(_ raw: String, base: URL? = nil) -> Result<URL, WebSiteProblem> {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return .failure(WebSiteProblem(message: "Give the page's address (url), or a saved site's name (site).")) }
        if let base, ["/", "./", "../", "?", "#"].contains(where: { t.hasPrefix($0) }) && !t.hasPrefix("//") {
            guard let u = URL(string: t, relativeTo: base)?.absoluteURL else { return .failure(WebSiteProblem(message: "That isn't an address that can be opened.")) }
            t = u.absoluteString
        } else if !t.contains("://") {
            let host = String(t.split(whereSeparator: { "/:?#".contains($0) }).first ?? "")
            t = (WebSites.isLocal(host: host.lowercased()) ? "http://" : "https://") + t
        }
        switch WebSites.validate(t) {
        case .success(let u): return .success(u)
        case .failure(let p):
            if p.message.hasPrefix("Plain http://") {
                return .failure(WebSiteProblem(message: p.message + " (Agents get the same rule as the user's own pages.)"))
            }
            return .failure(p)
        }
    }

    /// Whether `a` and `b` are the same page for reusing a tab: the same address but for its #fragment and a final "/".
    static func samePage(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return false }
        func key(_ u: URL) -> String {
            var s = u.absoluteString
            if let i = s.firstIndex(of: "#") { s = String(s[..<i]) }
            while s.hasSuffix("/") { s.removeLast() }
            return s.lowercased()
        }
        return key(a) == key(b)
    }

    // MARK: An agent's pages

    /// What to call an agent's pages where they're listed: each one's title, else where it is ("localhost:3000/login");
    /// those with the same title by where they are as well, and by a number when that's the same too.
    static func names(_ pages: [(title: String?, url: URL?)]) -> [String] {
        func place(_ u: URL?) -> String {
            guard let u else { return "New page" }
            if u.isFileURL { return u.lastPathComponent }
            let host = (u.host ?? u.absoluteString) + (u.port.map { ":\($0)" } ?? ""), last = u.lastPathComponent
            return last.isEmpty || last == "/" ? host : host + "/" + last
        }
        let titles = pages.map { p -> String in
            let t = (p.title ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return t.isEmpty ? place(p.url) : t
        }
        var seen: [String: Int] = [:]
        return zip(titles, pages).map { t, p in
            let at = place(p.url)
            let name = t != at && titles.filter { $0 == t }.count > 1 ? "\(t) · \(at)" : t
            let n = (seen[name] ?? 0) + 1
            seen[name] = n
            return n == 1 ? name : "\(name) (\(n))"
        }
    }

    /// Which of a row's chips, `widths` wide and `gap` apart, fit in `room`, in their order: all, or as many as leave
    /// `more` for the menu of the rest. `current` is always one of them, in the last one's place if it must be.
    static func fitting(_ widths: [Double], gap: Double, more: Double, room: Double, current: Int?) -> [Int] {
        if widths.reduce(0, { $0 + $1 + gap }) - gap <= room { return Array(widths.indices) }
        var out: [Int] = [], used = 0.0
        for (i, w) in widths.enumerated() {
            guard used + w + gap + more <= room else { break }
            used += w + gap
            out.append(i)
        }
        guard let c = current, widths.indices.contains(c), !out.contains(c) else { return out }
        while let last = out.last, used + widths[c] + gap + more > room {
            used -= widths[last] + gap
            out.removeLast()
        }
        return out + [c]
    }

    // MARK: page_act

    /// What to act on: a CSS selector, or the text an element shows (a button's label, a link's words, a field's label
    /// or placeholder).
    struct Target: Equatable {
        var selector: String?
        var text: String?
        var isEmpty: Bool { selector == nil && text == nil }
    }

    enum Wait: Equatable {
        /// Until something matching appears (or, `gone`, is gone).
        case target(Target, gone: Bool)
        /// Until the page has loaded and its network has been quiet a moment.
        case load
    }

    /// How far a drag goes, in the page's points (y down).
    struct Offset: Equatable {
        var dx: Double
        var dy: Double
    }

    enum Action: Equatable {
        /// `real`: the system's mouse events, sent to the page's view (trusted, a user gesture, timed by Event Timing).
        case click(Target, real: Bool = false)
        case fill(Target, value: String, submit: Bool)
        /// `real`: the system's key events (trusted, as from the keyboard), for shortcuts; they type no text.
        case press(key: String, target: Target, real: Bool = false)
        /// Into view (a target), to "top" or "bottom", or by `by` points down (negative: up).
        case scroll(Target, to: String?, by: Double?)
        case select(Target, option: String)
        /// `real` (the default): the pointer over it as the system moves it, so :hover styles apply.
        case hover(Target, real: Bool = true)
        /// From a target to another (`to`) or by an offset, in `moves` pointer moves.
        case drag(Target, to: Target, by: Offset?, moves: Int)
        /// An address (relative ones from the page's own), "back", "forward" or "reload".
        case navigate(String)
        case wait(Wait, timeout: Double)

        var name: String {
            switch self {
            case .click: return "click"
            case .fill: return "fill"
            case .press: return "press"
            case .scroll: return "scroll"
            case .select: return "select"
            case .hover: return "hover"
            case .drag: return "drag"
            case .navigate: return "navigate"
            case .wait: return "wait"
            }
        }
    }

    static let actions = ["click", "fill", "press", "scroll", "select", "hover", "drag", "navigate", "wait"]
    static let defaultMoves = 12
    static let defaultWait: Double = 10
    static let maxWait: Double = 60

    private static func string(_ v: Any?) -> String? {
        if let s = v as? String { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : s }
        if let n = v as? NSNumber, !(v is Bool) { return n.stringValue }
        return nil
    }

    /// page_act's arguments: one action, or `steps`, a list of them run in order.
    static func parseActions(_ args: [String: Any]) -> Result<[Action], WebSiteProblem> {
        if let steps = args["steps"] {
            guard let list = steps as? [Any], !list.isEmpty else { return .failure(WebSiteProblem(message: "steps is a list of actions, each like {\"action\": \"click\", \"selector\": \"#save\"}.")) }
            if list.count > 50 { return .failure(WebSiteProblem(message: "At most 50 steps in one call.")) }
            var out: [Action] = []
            for (i, s) in list.enumerated() {
                guard let d = s as? [String: Any] else { return .failure(WebSiteProblem(message: "Step \(i + 1) isn't an object like {\"action\": \"click\", \"selector\": \"#save\"}.")) }
                if d["steps"] != nil { return .failure(WebSiteProblem(message: "Step \(i + 1): steps can't hold steps.")) }
                switch parseAction(d) {
                case .success(let a): out.append(a)
                case .failure(let p): return .failure(WebSiteProblem(message: "Step \(i + 1): " + p.message))
                }
            }
            return .success(out)
        }
        return parseAction(args).map { [$0] }
    }

    /// One action from its arguments.
    static func parseAction(_ d: [String: Any]) -> Result<Action, WebSiteProblem> {
        func fail(_ s: String) -> Result<Action, WebSiteProblem> { .failure(WebSiteProblem(message: s)) }
        guard let action = string(d["action"])?.lowercased() else {
            return fail("Say which action: " + actions.joined(separator: ", ") + ".")
        }
        let target = Target(selector: string(d["selector"]), text: string(d["text"]))
        let real = d["real"] as? Bool
        let value = d["value"] as? String ?? string(d["value"])
        func needTarget(_ what: String) -> WebSiteProblem? {
            target.isEmpty ? WebSiteProblem(message: "\(action) needs what to \(what): a selector (CSS), or the text it shows (text).") : nil
        }
        switch action {
        case "click":
            if let p = needTarget("click") { return .failure(p) }
            return .success(.click(target, real: real ?? false))
        case "fill", "type":
            if let p = needTarget("fill") { return .failure(p) }
            guard let value else { return fail("fill needs value: the text to put in the field (\"\" empties it).") }
            return .success(.fill(target, value: value, submit: d["submit"] as? Bool ?? false))
        case "press":
            guard let key = string(d["key"]) else { return fail("press needs key: Enter, Escape, Tab, ArrowDown, a letter…") }
            return .success(.press(key: key, target: target, real: real ?? false))
        case "scroll":
            let to = string(d["value"])?.lowercased()
            if let to, to != "top", to != "bottom" { return fail("scroll's value is top or bottom (or give by: points, or a selector or text to scroll to).") }
            let by = (d["by"] as? NSNumber).map(\.doubleValue)
            return .success(.scroll(target, to: to, by: by))
        case "select":
            if let p = needTarget("select in") { return .failure(p) }
            guard let value else { return fail("select needs value: the option's value or the words it shows.") }
            return .success(.select(target, option: value))
        case "hover":
            if let p = needTarget("hover over") { return .failure(p) }
            return .success(.hover(target, real: real ?? true))
        case "drag":
            if let p = needTarget("drag") { return .failure(p) }
            let to = Target(selector: string(d["to"]), text: string(d["to_text"]))
            let dx = (d["dx"] as? NSNumber).map(\.doubleValue), dy = (d["dy"] as? NSNumber).map(\.doubleValue)
            let by = dx == nil && dy == nil ? nil : Offset(dx: dx ?? 0, dy: dy ?? 0)
            if to.isEmpty && by == nil { return fail("drag needs where to: to (a CSS selector) or to_text (the words it shows), or dx and dy (points).") }
            if !to.isEmpty && by != nil { return fail("drag goes to a place (to, to_text) or by an offset (dx, dy), not both.") }
            let moves = min(max((d["moves"] as? NSNumber)?.intValue ?? defaultMoves, 1), 100)
            return .success(.drag(target, to: to, by: by, moves: moves))
        case "navigate", "goto", "go":
            guard let url = string(d["url"]) ?? value else { return fail("navigate needs url: an address, or back, forward or reload.") }
            return .success(.navigate(url))
        case "wait":
            var t = (d["timeout_seconds"] as? NSNumber).map(\.doubleValue) ?? defaultWait
            t = min(max(t, 0.1), maxWait)
            if target.isEmpty {
                if d["gone"] as? Bool == true { return fail("gone needs a selector or text: what to wait to be gone.") }
                return .success(.wait(.load, timeout: t))
            }
            return .success(.wait(.target(target, gone: d["gone"] as? Bool ?? false), timeout: t))
        default:
            return fail("There's no action \(action). Actions: " + actions.joined(separator: ", ") + ".")
        }
    }

    /// A key with modifiers held ("Cmd+K", "ctrl+shift+p", "Shift+Tab"): the modifiers as meta, ctrl, alt and shift,
    /// and the key. A lone "+" is the key itself.
    static func chord(_ name: String) -> (modifiers: [String], key: String) {
        let parts = name.split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count > 1 else { return ([], name) }
        let names: [String: String] = ["cmd": "meta", "command": "meta", "meta": "meta", "ctrl": "ctrl", "control": "ctrl",
                                       "alt": "alt", "option": "alt", "opt": "alt", "shift": "shift"]
        var mods: [String] = []
        var key = parts.last!
        if key.isEmpty { key = "+" }   // "Cmd++"
        for p in parts.dropLast() where !p.isEmpty {
            guard let m = names[p.lowercased()] else { return ([], name) }
            if !mods.contains(m) { mods.append(m) }
        }
        let order = ["meta", "ctrl", "alt", "shift"]
        return (mods.sorted { order.firstIndex(of: $0)! < order.firstIndex(of: $1)! }, key)
    }

    /// The key press as the page's events name it: its `key` and `code` (Enter, "a" and KeyA, ArrowDown…).
    static func key(_ name: String) -> (key: String, code: String) {
        let known: [String: (String, String)] = [
            "enter": ("Enter", "Enter"), "return": ("Enter", "Enter"), "escape": ("Escape", "Escape"), "esc": ("Escape", "Escape"),
            "tab": ("Tab", "Tab"), "backspace": ("Backspace", "Backspace"), "delete": ("Delete", "Delete"), "space": (" ", "Space"),
            "arrowup": ("ArrowUp", "ArrowUp"), "arrowdown": ("ArrowDown", "ArrowDown"), "arrowleft": ("ArrowLeft", "ArrowLeft"),
            "arrowright": ("ArrowRight", "ArrowRight"), "up": ("ArrowUp", "ArrowUp"), "down": ("ArrowDown", "ArrowDown"),
            "left": ("ArrowLeft", "ArrowLeft"), "right": ("ArrowRight", "ArrowRight"), "home": ("Home", "Home"), "end": ("End", "End"),
            "pageup": ("PageUp", "PageUp"), "pagedown": ("PageDown", "PageDown"),
        ]
        if let k = known[name.lowercased()] { return k }
        if name.count == 1, let c = name.first {
            if c.isLetter { return (name, "Key" + name.uppercased()) }
            if c.isNumber { return (name, "Digit" + name) }
            return (name, "")
        }
        return (name, name)
    }

    // MARK: page_perf

    static let defaultPerfSeconds: Double = 3
    static let maxPerfSeconds: Double = 10

    /// How long page_perf watches: its seconds, 0.5 to 10 (default 3).
    static func perfSeconds(_ v: Any?) -> Double {
        min(max((v as? NSNumber)?.doubleValue ?? defaultPerfSeconds, 0.5), maxPerfSeconds)
    }

    /// Frame times (milliseconds between frames) summed up: how many, frames a second, the median and worst gap, and
    /// how many took over 50 ms (a stutter a user sees) and over 33 ms (a dropped frame at 60 Hz).
    struct FrameStats: Equatable {
        var frames: Int
        var fps: Double
        var median: Double
        var p95: Double
        var worst: Double
        var over33: Int
        var over50: Int
    }

    static func frameStats(_ gaps: [Double]) -> FrameStats? {
        guard !gaps.isEmpty else { return nil }
        let s = gaps.sorted(), total = gaps.reduce(0, +)
        return FrameStats(frames: gaps.count, fps: total > 0 ? Double(gaps.count) * 1000 / total : 0, median: s[s.count / 2],
                          p95: s[min(s.count - 1, Int(Double(s.count) * 0.95))], worst: s.last!,
                          over33: gaps.filter { $0 > 33.4 }.count, over50: gaps.filter { $0 > 50 }.count)
    }

    // MARK: page_read

    enum ReadMode: String, CaseIterable { case text, html, outline }

    /// The most page_read, page_eval and page_console return in a reply; `file: true` saves all of it.
    static let replyLimit = 20_000

    /// `text` cut to `limit` characters at a line's end where it can be, and what was left out, said.
    static func capped(_ text: String, limit: Int = replyLimit, more: String) -> String {
        guard text.count > limit else { return text }
        var head = String(text.prefix(limit))
        if let nl = head.lastIndex(of: "\n"), head.distance(from: head.startIndex, to: nl) > limit * 3 / 4 { head = String(head[..<nl]) }
        return head + "\n… \(text.count - head.count) more characters. " + more
    }
}

/// What a page's console said since it was opened: messages (console.log, .warn, .error…), uncaught errors and
/// rejected promises, and requests that failed, oldest first, the latest `capacity` kept. page_console reads what's
/// new since its last read.
struct PageConsole {
    struct Entry: Equatable {
        let seq: Int
        let level: String
        let text: String
        /// Where: a script's file and line for an uncaught error, else the frame's address when it isn't the page's.
        let source: String
        let time: Date
    }

    static let levels = ["log", "info", "debug", "warn", "error", "uncaught", "rejection", "network", "page"]
    static let maxText = 4000

    private(set) var entries: [Entry] = []
    private(set) var count = 0
    /// The last entry a read returned.
    private(set) var readUpTo = 0
    let capacity: Int

    init(capacity: Int = 500) { self.capacity = max(1, capacity) }

    /// A message: its text cut to `maxText`; the oldest goes once there are `capacity`.
    mutating func add(level: String, text: String, source: String = "", time: Date = Date()) {
        count += 1
        let l = Self.levels.contains(level) ? level : "log"
        let t = text.count > Self.maxText ? String(text.prefix(Self.maxText)) + "… (\(text.count - Self.maxText) more characters)" : text
        entries.append(Entry(seq: count, level: l, text: t, source: source, time: time))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }

    /// What's new since the last read (`all`: every one kept), of these levels (nil: every level), and how many new ones
    /// were pushed out unread. Marks them read.
    mutating func read(all: Bool = false, levels: Set<String>? = nil) -> (entries: [Entry], missed: Int) {
        let from = all ? 0 : readUpTo
        let firstKept = entries.first?.seq ?? count + 1
        let missed = max(0, firstKept - from - 1)
        let out = entries.filter { $0.seq > from && (levels == nil || levels!.contains($0.level)) }
        readUpTo = count
        return (out, missed)
    }

    var unread: Int { count - readUpTo }

    /// The entries as lines: "[error] text  (source)", with the time since `start`.
    static func format(_ list: [Entry], since start: Date) -> String {
        list.map { e in
            let t = max(0, e.time.timeIntervalSince(start))
            return String(format: "%6.1fs ", t) + "[\(e.level)] " + e.text + (e.source.isEmpty ? "" : "  (\(e.source))")
        }.joined(separator: "\n")
    }
}

/// What a page asked of the network since it was opened, the latest `capacity` kept: its fetch and XMLHttpRequest calls
/// (from its own script, AgentPageScripts.capture), and the pages and frames it loaded (from Web Pages' navigation),
/// each with its status, time, size and headers; and, while bodies are on for the page, what was sent and what came
/// back, each cut to `bodyLimit`, at most `pageBodyLimit` of them kept in all (the oldest let go first). page_network
/// reads what's new since its last read.
struct PageNetwork {
    struct Entry: Equatable {
        var seq = 0
        /// fetch, xhr, document (the page itself) or frame.
        var kind = "fetch"
        var method = "GET"
        var url = ""
        /// nil: no answer came (it failed, or was stopped).
        var status: Int?
        var statusText = ""
        var ms: Double?
        var size: Int?
        var mime = ""
        var requestHeaders: [[String]] = []
        var responseHeaders: [[String]] = []
        var error = ""
        var requestBody: String?
        var responseBody: String?
        /// The body's whole length when it was cut (or let go), in characters.
        var responseLength: Int?
        var bodyDropped = false
        var time = Date()

        var failed: Bool { !error.isEmpty || status == nil || status == 0 || (status ?? 0) >= 400 }
    }

    static let bodyLimit = 64 * 1024
    static let pageBodyLimit = 2 * 1024 * 1024
    static let maxHeaders = 100
    static let maxHeaderValue = 2000

    private(set) var entries: [Entry] = []
    private(set) var count = 0
    private(set) var readUpTo = 0
    /// The bodies kept, in UTF-8 bytes.
    private(set) var bodyBytes = 0
    let capacity: Int

    init(capacity: Int = 500) { self.capacity = max(1, capacity) }

    private static func bytes(_ e: Entry) -> Int { (e.requestBody?.utf8.count ?? 0) + (e.responseBody?.utf8.count ?? 0) }

    private static func cut(_ s: String?, limit: Int) -> String? {
        guard let s else { return nil }
        guard s.utf8.count > limit else { return s }
        // At a character's edge, under `limit` bytes.
        var out = String(s.utf8.prefix(limit)) ?? ""
        while out.isEmpty == false && out.utf8.count > limit { out.removeLast() }
        if out.isEmpty { out = String(String(s.prefix(limit / 4))) }
        return out
    }

    private static func headers(_ h: [[String]]) -> [[String]] {
        h.prefix(maxHeaders).compactMap { p in
            guard p.count == 2 else { return nil }
            return [p[0], p[1].count > maxHeaderValue ? String(p[1].prefix(maxHeaderValue)) + "…" : p[1]]
        }
    }

    /// A request: its headers and bodies cut to size, numbered; the oldest goes once there are `capacity`, and the
    /// oldest bodies once they'd be over `pageBodyLimit` in all. Returns its number.
    @discardableResult
    mutating func add(_ entry: Entry) -> Int {
        count += 1
        var e = entry
        e.seq = count
        e.requestHeaders = Self.headers(e.requestHeaders)
        e.responseHeaders = Self.headers(e.responseHeaders)
        if let b = e.responseBody, b.utf8.count > Self.bodyLimit {
            e.responseLength = e.responseLength ?? b.count
            e.responseBody = Self.cut(b, limit: Self.bodyLimit)
        }
        e.requestBody = Self.cut(e.requestBody, limit: Self.bodyLimit)
        entries.append(e)
        bodyBytes += Self.bytes(e)
        if entries.count > capacity {
            for old in entries.prefix(entries.count - capacity) { bodyBytes -= Self.bytes(old) }
            entries.removeFirst(entries.count - capacity)
        }
        // Over the page's budget: the oldest bodies go (the newest is kept, being under bodyLimit).
        var i = 0
        while bodyBytes > Self.pageBodyLimit && i < entries.count - 1 {
            let b = Self.bytes(entries[i])
            if b > 0 {
                bodyBytes -= b
                if let r = entries[i].responseBody { entries[i].responseLength = entries[i].responseLength ?? r.count }
                entries[i].requestBody = nil
                entries[i].responseBody = nil
                entries[i].bodyDropped = true
            }
            i += 1
        }
        return count
    }

    /// What's new since the last read (`all`: every one kept), whose address contains `filter` (any case), only the
    /// failed ones if asked, and how many new ones were pushed out unread. Marks them read.
    mutating func read(all: Bool = false, filter: String? = nil, failedOnly: Bool = false) -> (entries: [Entry], missed: Int) {
        let from = all ? 0 : readUpTo
        let firstKept = entries.first?.seq ?? count + 1
        let missed = max(0, firstKept - from - 1)
        let f = filter?.lowercased()
        let out = entries.filter { e in
            e.seq > from && (f == nil || f!.isEmpty || e.url.lowercased().contains(f!)) && (!failedOnly || e.failed)
        }
        readUpTo = count
        return (out, missed)
    }

    func entry(_ seq: Int) -> Entry? { entries.first { $0.seq == seq } }

    static func size(_ n: Int) -> String {
        n < 1024 ? "\(n) B" : n < 1024 * 1024 ? String(format: "%.1f KB", Double(n) / 1024) : String(format: "%.1f MB", Double(n) / 1024 / 1024)
    }

    /// One line each: number, seconds since `start`, method, status, kind, time, size, address.
    static func format(_ list: [Entry], since start: Date) -> String {
        list.map { e in
            var s = String(format: "#%-4d %6.1fs ", e.seq, max(0, e.time.timeIntervalSince(start))) + e.method + " "
            s += e.status.map { String($0) } ?? "—"
            s += " " + e.kind
            if let ms = e.ms { s += String(format: " %.0f ms", ms) }
            if let n = e.size { s += " " + size(n) }
            s += "  " + e.url
            if !e.error.isEmpty { s += "  failed: " + e.error }
            return s
        }.joined(separator: "\n")
    }

    /// One request in full: what it was, its headers both ways, and its bodies if they were kept.
    static func detail(_ e: Entry, since start: Date) -> String {
        var s = "#\(e.seq) \(e.method) \(e.url)\n"
        s += "Status: " + (e.status.map { "\($0)\(e.statusText.isEmpty ? "" : " " + e.statusText)" } ?? "no answer") + (e.error.isEmpty ? "" : " (failed: \(e.error))") + "\n"
        s += "Kind: \(e.kind)" + (e.mime.isEmpty ? "" : ", \(e.mime)") + String(format: ", %.1fs after the page opened", max(0, e.time.timeIntervalSince(start)))
        if let ms = e.ms { s += String(format: ", took %.0f ms", ms) }
        if let n = e.size { s += ", " + size(n) }
        s += "\n\nRequest headers (those the page set):\n" + (e.requestHeaders.isEmpty ? "(none)" : e.requestHeaders.map { "\($0[0]): \($0[1])" }.joined(separator: "\n"))
        s += "\n\nResponse headers:\n" + (e.responseHeaders.isEmpty ? "(none)" : e.responseHeaders.map { "\($0[0]): \($0[1])" }.joined(separator: "\n"))
        if let b = e.requestBody { s += "\n\nRequest body:\n" + b }
        if let b = e.responseBody {
            s += "\n\nResponse body" + (e.responseLength.map { " (the first \(size(b.utf8.count)) of \($0) characters)" } ?? "") + ":\n" + b
        } else if e.bodyDropped {
            s += "\n\n(Its bodies were let go: only the newest 2 MB of bodies are kept.)"
        }
        return s
    }
}
