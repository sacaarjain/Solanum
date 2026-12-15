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

    enum Action: Equatable {
        case click(Target)
        case fill(Target, value: String, submit: Bool)
        case press(key: String, target: Target)
        /// Into view (a target), to "top" or "bottom", or by `by` points down (negative: up).
        case scroll(Target, to: String?, by: Double?)
        case select(Target, option: String)
        case hover(Target)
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
            case .navigate: return "navigate"
            case .wait: return "wait"
            }
        }
    }

    static let actions = ["click", "fill", "press", "scroll", "select", "hover", "navigate", "wait"]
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
        let value = d["value"] as? String ?? string(d["value"])
        func needTarget(_ what: String) -> WebSiteProblem? {
            target.isEmpty ? WebSiteProblem(message: "\(action) needs what to \(what): a selector (CSS), or the text it shows (text).") : nil
        }
        switch action {
        case "click":
            if let p = needTarget("click") { return .failure(p) }
            return .success(.click(target))
        case "fill", "type":
            if let p = needTarget("fill") { return .failure(p) }
            guard let value else { return fail("fill needs value: the text to put in the field (\"\" empties it).") }
            return .success(.fill(target, value: value, submit: d["submit"] as? Bool ?? false))
        case "press":
            guard let key = string(d["key"]) else { return fail("press needs key: Enter, Escape, Tab, ArrowDown, a letter…") }
            return .success(.press(key: key, target: target))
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
            return .success(.hover(target))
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
