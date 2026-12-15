import CCanvas
import Foundation
import WinSDK

// Web pages an agent opens and drives on Windows (the Mac's AgentPages.swift and AgentPageDevTools.swift): open_page,
// page_screenshot, page_read, page_console, page_eval, page_act, page_network and page_perf (their definitions are in
// ProjectTools.pageDefinitions; the pure parts in Core's PageTools and PageScripts). A page opens in Web Pages, in a tab
// of its own beside the agent's (in the background, its terminal tucked away, listed under the agent on the Agents side
// as open_tab's tabs are) or above the agent's own terminal, and only the agent that opened it can drive it.
//
// The user's rules hold (WebPagesPanel): plain http only to local addresses, https only with a certificate Windows
// trusts or one the user trusted for that host and port on a saved site; agents can't trust certificates. A page opened
// by address is a site of the agent's own (not in the bar's chips, not saved) in a WebView2 profile of the agent's own,
// kept in memory (InPrivate): its pages share a sign-in, apart from every saved site's, forgotten when Solanum quits. A
// saved site opened by name is the user's, in its own profile, signed in as they are.
//
// What the Mac does with scripts of its own in the page and AppKit's events, WebView2 does through the DevTools protocol:
// the console from Runtime and Log events (each frame's messages labelled), page_network from Network events (bodies
// asked for with Network.getResponseBody), real input from Input.dispatchMouseEvent and dispatchKeyEvent (trusted, a user
// gesture, :hover, without the user's pointer or keyboard), and page_perf's main-thread time from Performance. Those
// domains are on only for a page an agent holds (Performance only while page_perf watches); a user's own sites pay
// nothing. Scripts run with Runtime.evaluate, which waits for a promise.

/// What an agent opened on a Web Pages page: its site (one of its own for an address, or the user's saved site), the
/// agent's pane, the id it knows the page by (its tab's, or "here"), and when.
struct AgentPageUse {
    let site: String
    let pane: String
    let id: String
    let opened: Date
}

extension WebPagesStore {
    /// Pages agents opened by address: sites of their own, kept in memory only and never in the bar's chips, each with
    /// its agent's pane, whose own profile its page uses.
    nonisolated(unsafe) static var agentSites: [String: (site: WebSite, pane: String)] = [:]

    static func isAgentSite(_ id: String?) -> Bool { agentSites[id ?? ""] != nil }

    /// A site for an address an agent opened: named for its host (and port).
    static func addAgentSite(_ url: URL, pane: String) -> WebSite {
        let host = WebSites.host(of: url) ?? url.absoluteString
        let site = WebSite(name: host + (url.port.map { ":\($0)" } ?? ""), url: url.absoluteString)
        agentSites[site.id] = (site, pane)
        return site
    }

    static func removeAgentSite(_ id: String) {
        agentSites[id] = nil
        lastURL[id] = nil
    }
}

// MARK: - An agent's hold on a page

/// An agent's hold on one WebView2 page: the DevTools domains its tools need on (Runtime and Log for page_console,
/// Network for page_network and waiting for a quiet network), what they've told kept, and the keyboard guarded (the page
/// can't take it from the user's terminal by itself). On the window's thread.
final class AgentPageSession {
    private(set) var console = PageConsole()
    private(set) var network = PageNetwork()
    /// When it began: entries are timed from it.
    let began = Date()
    /// page_network keeps the bodies of requests made from now on.
    private(set) var bodies = false
    /// Requests in flight (any kind), and when the network last did something: for waiting until it's quiet.
    private(set) var inflight = 0
    private(set) var lastActivity = Date()
    /// The page's own frame (others' console messages say which frame they're from), and each script context's frame.
    private var mainFrame: String?
    private var contexts: [Int: (frame: String, origin: String)] = [:]
    /// Requests on their way that page_network keeps (fetch, XMLHttpRequest, pages and frames), by the protocol's id.
    private struct Pending {
        var entry: PageNetwork.Entry
        /// The protocol's clock when it was sent (seconds).
        var began: Double
        var wantsBody: Bool
    }
    private var pending: [String: Pending] = [:]
    private weak var web: WebPagesView?

    static let events = ["Runtime.consoleAPICalled", "Runtime.exceptionThrown", "Runtime.executionContextCreated", "Runtime.executionContextDestroyed",
                         "Runtime.executionContextsCleared", "Log.entryAdded", "Network.requestWillBeSent", "Network.responseReceived",
                         "Network.loadingFinished", "Network.loadingFailed"]

    /// The WebView2 profile an agent's pages by address share: its pane's (ASCII letters, digits, - and _, at most 64).
    static func profile(_ pane: String) -> String {
        "agent-" + String(String(pane.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }).prefix(57))
    }

    /// Turns the domains on and listens; `then` once the network is caught (the first page waits for it).
    func start(on web: WebPagesView, then: @escaping () -> Void) {
        self.web = web
        web.guardFocus(true)
        for e in Self.events { web.listen(e) }
        web.devtools("Runtime.enable") { _ in }
        web.devtools("Log.enable") { _ in }
        // The page behaves as if it had the keyboard (focus, :focus, key events to what has focus), without taking it.
        web.devtools("Emulation.setFocusEmulationEnabled", ["enabled": true]) { _ in }
        web.devtools("Page.getFrameTree") { [weak self] r in
            if case .success(let d) = r { self?.mainFrame = ((d["frameTree"] as? [String: Any])?["frame"] as? [String: Any])?["id"] as? String }
        }
        web.devtools("Network.enable", ["maxPostDataSize": PageNetwork.bodyLimit]) { [weak web] r in
            // An older runtime that doesn't know maxPostDataSize: without it.
            if case .failure = r, let web { web.devtools("Network.enable") { _ in then() } } else { then() }
        }
    }

    /// Off again (the agent's done with a saved site of the user's): the page is as it was.
    func stop(on web: WebPagesView) {
        for e in Self.events { web.listen(e, false) }
        for d in ["Runtime.disable", "Log.disable", "Network.disable"] { web.devtools(d) { _ in } }
        web.devtools("Emulation.setFocusEmulationEnabled", ["enabled": false]) { _ in }
        web.guardFocus(false)
    }

    func setBodies(_ on: Bool) { bodies = on }

    /// How many console entries there are so far, and how many of them are errors (to say what an action brought).
    var consoleCounts: (all: Int, errors: Int) {
        (console.count, console.entries.filter { ["error", "uncaught", "rejection", "network"].contains($0.level) }.count)
    }

    func readConsole(all: Bool, levels: Set<String>?) -> (text: String, count: Int, missed: Int) {
        let r = console.read(all: all, levels: levels)
        return (PageConsole.format(r.entries, since: began), r.entries.count, r.missed)
    }

    func readNetwork(all: Bool, filter: String?, failedOnly: Bool) -> (entries: [PageNetwork.Entry], missed: Int) {
        network.read(all: all, filter: filter, failedOnly: failedOnly)
    }

    func networkEntry(_ seq: Int) -> PageNetwork.Entry? { network.entry(seq) }

    // MARK: Events

    func event(_ name: String, _ json: String) {
        guard let p = json.data(using: .utf8).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] else { return }
        switch name {
        case "Runtime.consoleAPICalled": consoleCalled(p)
        case "Runtime.exceptionThrown": exceptionThrown(p)
        case "Runtime.executionContextCreated":
            if let c = p["context"] as? [String: Any], let id = (c["id"] as? NSNumber)?.intValue, let aux = c["auxData"] as? [String: Any], let frame = aux["frameId"] as? String {
                contexts[id] = (frame, c["origin"] as? String ?? "")
            }
        case "Runtime.executionContextDestroyed": if let id = (p["executionContextId"] as? NSNumber)?.intValue { contexts[id] = nil }
        case "Runtime.executionContextsCleared": contexts = [:]
        case "Log.entryAdded": logEntry(p["entry"] as? [String: Any] ?? [:])
        case "Network.requestWillBeSent": requestSent(p)
        case "Network.responseReceived": responseReceived(p)
        case "Network.loadingFinished": loadingEnded(p, failed: false)
        case "Network.loadingFailed": loadingEnded(p, failed: true)
        default: break
        }
    }

    /// "frame <its origin>" for a script context that isn't the page's own frame's.
    private func frameLabel(_ context: Any?) -> String {
        guard let id = (context as? NSNumber)?.intValue, let c = contexts[id], let main = mainFrame, c.frame != main else { return "" }
        return "frame " + (c.origin.isEmpty ? c.frame : c.origin)
    }

    private func consoleCalled(_ p: [String: Any]) {
        let level: String
        switch p["type"] as? String ?? "log" {
        case "warning": level = "warn"
        case "error", "assert": level = "error"
        case "info": level = "info"
        case "debug": level = "debug"
        default: level = "log"
        }
        let args = p["args"] as? [[String: Any]] ?? []
        console.add(level: level, text: Self.consoleText(args), source: frameLabel(p["executionContextId"]))
    }

    private func exceptionThrown(_ p: [String: Any]) {
        guard let d = p["exceptionDetails"] as? [String: Any] else { return }
        let text = d["text"] as? String ?? ""
        let described = (d["exception"] as? [String: Any]).map(Self.describe) ?? ""
        var source = ""
        if let url = d["url"] as? String, !url.isEmpty {
            source = url + ":\(((d["lineNumber"] as? NSNumber)?.intValue ?? 0) + 1):\(((d["columnNumber"] as? NSNumber)?.intValue ?? 0) + 1)"
        }
        let frame = frameLabel(d["executionContextId"])
        if !frame.isEmpty { source = source.isEmpty ? frame : frame + ", " + source }
        console.add(level: text.contains("(in promise)") ? "rejection" : "uncaught", text: described.isEmpty ? text : described, source: source)
    }

    private func logEntry(_ e: [String: Any]) {
        let source = e["source"] as? String ?? "", text = e["text"] as? String ?? "", url = e["url"] as? String ?? ""
        let level: String
        switch e["level"] as? String ?? "" {
        case "error": level = source == "network" ? "network" : "error"
        case "warning": level = "warn"
        case "info": level = "info"
        default: return   // verbose: the browser's chatter (violations), not the page's
        }
        console.add(level: level, text: url.isEmpty || text.contains(url) ? text : text + " (" + url + ")")
    }

    /// console.log's arguments as one line: its format (%s, %d, %o, %c…) filled in, the rest after, each as the
    /// browser's console would show it.
    static func consoleText(_ args: [[String: Any]]) -> String {
        var rest = args[...]
        var out: [String] = []
        if let first = rest.first, first["type"] as? String == "string", let format = first["value"] as? String, format.contains("%") {
            rest = rest.dropFirst()
            var s = ""
            var i = format.startIndex
            while i < format.endIndex {
                let c = format[i]
                let next = format.index(after: i)
                if c == "%", next < format.endIndex, "sdifoOc%".contains(format[next]) {
                    let f = format[next]
                    if f == "%" { s.append("%") }
                    else if let a = rest.first {
                        rest = rest.dropFirst()
                        if f != "c" { s += describe(a) }
                    } else { s.append(c); s.append(f) }
                    i = format.index(after: next)
                } else {
                    s.append(c)
                    i = next
                }
            }
            out.append(s)
        }
        out += rest.map(describe)
        return out.joined(separator: " ")
    }

    /// A value the protocol sent (a RemoteObject), as the page's console shows it.
    static func describe(_ o: [String: Any]) -> String {
        let type = o["type"] as? String ?? "", subtype = o["subtype"] as? String ?? ""
        let description = o["description"] as? String
        switch type {
        case "string": return o["value"] as? String ?? description ?? ""
        case "undefined": return "undefined"
        case "number", "boolean", "bigint", "symbol": return description ?? (o["value"].map { "\($0)" } ?? "")
        case "function": return "[function " + (description?.split(separator: "(").first.map { $0.replacingOccurrences(of: "function", with: "").trimmingCharacters(in: .whitespaces) } ?? "") + "]"
        default: break
        }
        switch subtype {
        case "null": return "null"
        case "error":
            // Its name and message, then a few lines of its stack.
            let lines = (description ?? "Error").split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            return lines.prefix(7).joined(separator: "\n")
        case "node": return "<" + (description ?? "node") + ">"
        default: break
        }
        if let preview = o["preview"] as? [String: Any] { return previewText(preview) }
        return description ?? type
    }

    private static func previewText(_ p: [String: Any]) -> String {
        let props = p["properties"] as? [[String: Any]] ?? []
        func value(_ v: [String: Any]) -> String {
            let t = v["type"] as? String ?? "", text = v["value"] as? String ?? ""
            if t == "string" { return "\"" + text.replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
            if t == "object" && (v["subtype"] as? String) == "null" { return "null" }
            return text
        }
        let more = p["overflow"] as? Bool == true ? ",…" : ""
        if p["subtype"] as? String == "array" { return "[" + props.map(value).joined(separator: ",") + more + "]" }
        return "{" + props.map { "\"\($0["name"] as? String ?? "")\":" + value($0) }.joined(separator: ",") + more + "}"
    }

    // MARK: The network

    private func requestSent(_ p: [String: Any]) {
        guard let id = p["requestId"] as? String, let request = p["request"] as? [String: Any] else { return }
        lastActivity = Date()
        let began = (p["timestamp"] as? NSNumber)?.doubleValue ?? 0
        // A redirect: the request so far ends with the redirect's answer, and goes on as a new one.
        if let was = pending.removeValue(forKey: id), let r = p["redirectResponse"] as? [String: Any] {
            var e = was.entry
            answer(&e, r)
            e.ms = max(0, began - was.began) * 1000
            network.add(e)
        } else {
            inflight += 1
        }
        let url = request["url"] as? String ?? ""
        let frame = p["frameId"] as? String
        let kind: String?
        switch p["type"] as? String ?? "" {
        case "Fetch": kind = "fetch"
        case "XHR": kind = "xhr"
        case "Document": kind = frame == nil || frame == mainFrame || mainFrame == nil ? "document" : "frame"
        default: kind = nil   // images, scripts, styles…: page_network lists them from the page's resource timing
        }
        if kind == "document" && p["redirectResponse"] == nil { console.add(level: "page", text: "loading " + url) }
        guard let kind, !url.hasPrefix("data:") else { return }
        var e = PageNetwork.Entry()
        e.kind = kind
        e.method = (request["method"] as? String ?? "GET").uppercased()
        e.url = url
        e.requestHeaders = Self.pairs(request["headers"])
        if let wall = (p["wallTime"] as? NSNumber)?.doubleValue, wall > 0 { e.time = Date(timeIntervalSince1970: wall) }
        let wants = bodies && (kind == "fetch" || kind == "xhr")
        if wants { e.requestBody = request["postData"] as? String ?? ((request["hasPostData"] as? Bool == true) ? "[a body the browser didn't keep]" : nil) }
        pending[id] = Pending(entry: e, began: began, wantsBody: wants)
    }

    private static func pairs(_ headers: Any?) -> [[String]] {
        ((headers as? [String: Any]) ?? [:]).map { [$0.key, "\($0.value)"] }.sorted { $0[0].lowercased() < $1[0].lowercased() }
    }

    private func answer(_ e: inout PageNetwork.Entry, _ r: [String: Any]) {
        e.status = (r["status"] as? NSNumber)?.intValue
        e.statusText = r["statusText"] as? String ?? ""
        e.responseHeaders = Self.pairs(r["headers"])
        e.mime = r["mimeType"] as? String ?? ""
        if let length = e.responseHeaders.first(where: { $0[0].lowercased() == "content-length" }).flatMap({ Int($0[1]) }) { e.size = length }
    }

    private func responseReceived(_ p: [String: Any]) {
        lastActivity = Date()
        guard let id = p["requestId"] as? String, var got = pending[id], let r = p["response"] as? [String: Any] else { return }
        answer(&got.entry, r)
        if let url = r["url"] as? String, !url.isEmpty { got.entry.url = url }
        pending[id] = got
    }

    private func loadingEnded(_ p: [String: Any], failed: Bool) {
        inflight = max(0, inflight - 1)
        lastActivity = Date()
        guard let id = p["requestId"] as? String, var got = pending.removeValue(forKey: id) else { return }
        let ended = (p["timestamp"] as? NSNumber)?.doubleValue ?? got.began
        got.entry.ms = max(0, ended - got.began) * 1000
        if failed {
            let canceled = p["canceled"] as? Bool == true
            // A page that became a download, or one left for another: nothing failed.
            if canceled && got.entry.kind == "document" { return }
            got.entry.status = nil
            got.entry.error = (p["errorText"] as? String ?? "failed") + (canceled ? " (stopped)" : "")
            network.add(got.entry)
            return
        }
        if got.entry.size == nil, let n = (p["encodedDataLength"] as? NSNumber)?.intValue, n > 0 { got.entry.size = n }
        // Its body, asked for: not a stream (server-sent events never end) nor a big download read twice.
        guard got.wantsBody, !got.entry.mime.contains("event-stream"), (got.entry.size ?? 0) <= 5_000_000, let web else {
            network.add(got.entry)
            return
        }
        let entry = got.entry
        web.devtools("Network.getResponseBody", ["requestId": id]) { [weak self] r in
            guard let self else { return }
            var e = entry
            if case .success(let d) = r, let body = d["body"] as? String {
                var text: String? = body
                if d["base64Encoded"] as? Bool == true {
                    let bytes = Data(base64Encoded: body) ?? Data()
                    let textual = e.mime.hasPrefix("text/") || ["json", "xml", "javascript", "html", "csv", "x-www-form-urlencoded"].contains { e.mime.contains($0) }
                    text = textual ? String(decoding: bytes, as: UTF8.self) : "[\(e.mime.isEmpty ? "binary" : e.mime), \(PageNetwork.size(bytes.count))]"
                }
                e.responseBody = text
                if let t = text, t.count > 0 { e.responseLength = t.count }
            }
            self.network.add(e)
        }
    }
}

// MARK: - The tools

/// awaitMain's answer, once.
private final class AwaitBox<T> {
    var value: T?
    var done = false
    let lock = NSLock()
}

extension Projects {
    // MARK: Waiting on the window's thread

    /// Whether this is the windows' thread (where WebView2's answers come).
    private static var onWindowThread: Bool {
        guard let w = TerminalWindow.allWindows.first else { return true }
        return GetWindowThreadProcessId(w.hwnd, nil) == GetCurrentThreadId()
    }

    /// The window's messages, handled for a moment: on its own thread, what waits for WebView2 lets its answers in.
    private static func pump(until end: Date, while waiting: () -> Bool) {
        var msg = MSG()
        while waiting() && Date() < end {
            if PeekMessageW(&msg, nil, 0, 0, UINT(1) /* PM_REMOVE */) {
                TranslateMessage(&msg)
                DispatchMessageW(&msg)
            } else {
                _ = MsgWaitForMultipleObjects(0, nil, false, DWORD(min(50, max(1, end.timeIntervalSinceNow * 1000))), DWORD(0x04FF) /* QS_ALLINPUT */)
            }
        }
    }

    /// Starts `start` on the window's thread and waits for it to call back, at most `timeout` seconds (nil then).
    static func awaitMain<T>(timeout: TimeInterval, _ start: @escaping (@escaping (T) -> Void) -> Void) -> T? {
        let box = AwaitBox<T>()
        if onWindowThread {
            start { v in if !box.done { box.value = v; box.done = true } }
            pump(until: Date().addingTimeInterval(timeout)) { !box.done }
            return box.value
        }
        let sem = DispatchSemaphore(value: 0)
        TerminalWindow.onAnyWindowThread {
            start { v in
                box.lock.lock()
                if !box.done { box.value = v; box.done = true; sem.signal() }
                box.lock.unlock()
            }
        }
        _ = sem.wait(timeout: .now() + timeout)
        box.lock.lock(); defer { box.lock.unlock() }
        box.done = true
        return box.value
    }

    /// Waits a moment: this thread asleep, or the window's messages handled.
    static func pause(_ seconds: TimeInterval) {
        guard onWindowThread else { return Thread.sleep(forTimeInterval: seconds) }
        pump(until: Date().addingTimeInterval(seconds)) { true }
    }

    /// A DevTools protocol call, waited for.
    static func devtools(_ web: WebPagesView, _ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 10) -> Result<[String: Any], DevToolsError> {
        awaitMain(timeout: timeout) { done in web.devtools(method, params) { done($0) } } ?? .failure(DevToolsError(message: "The page didn't answer within \(Int(timeout)) seconds."))
    }

    /// Several DevTools protocol calls in order, each once the last has been answered; the first that failed says why.
    static func devtoolsInOrder(_ web: WebPagesView, _ calls: [(String, [String: Any])], timeout: TimeInterval = 10) -> String? {
        let r: String?? = awaitMain(timeout: timeout) { done in
            func next(_ i: Int) {
                guard i < calls.count else { return done(nil) }
                web.devtools(calls[i].0, calls[i].1) { r in
                    if case .failure(let e) = r { return done(e.message) }
                    next(i + 1)
                }
            }
            next(0)
        }
        guard let r else { return "The page didn't answer within \(Int(timeout)) seconds." }
        return r
    }

    enum JSOutcome {
        case value(Any?, json: String)
        case error(String)
        case timedOut
    }

    /// Runs a function body (with the library, `__a` its arguments) as the page's own script, and waits for its value
    /// (a promise's too). As a user's gesture, as the Mac's are.
    static func runJS(_ web: WebPagesView, _ body: String, args: [String: Any] = [:], timeout: TimeInterval = 10) -> JSOutcome {
        let a = (try? JSONSerialization.data(withJSONObject: args)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let expression = "(async function (__a) {\n" + PageScripts.wrap(body) + "\n})(" + a + ")"
        let params: [String: Any] = ["expression": expression, "awaitPromise": true, "returnByValue": true, "userGesture": true, "replMode": false]
        guard let r = awaitMain(timeout: timeout, { done in web.devtools("Runtime.evaluate", params) { done($0) } }) else { return .timedOut }
        switch r {
        case .failure(let e): return .error(e.message)
        case .success(let d):
            if let x = d["exceptionDetails"] as? [String: Any] {
                let described = (x["exception"] as? [String: Any])?["description"] as? String
                return .error(described.map { String($0.split(separator: "\n").first ?? "") } ?? x["text"] as? String ?? "It threw.")
            }
            guard let s = (d["result"] as? [String: Any])?["value"] as? String, let data = s.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any] else {
                return .error("The page gave back something Solanum couldn't read.")
            }
            if let e = obj["error"] as? String { return .error(e) }
            let ok = obj["ok"]
            let json = ok.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }.map { String(decoding: $0, as: UTF8.self) } ?? "null"
            return .value(ok is NSNull ? nil : ok, json: json)
        }
    }

    // MARK: Finding the caller's pages

    struct AgentPageRef {
        let id: String
        let tab: TerminalPane
        let panel: WebPagesPanel
        let web: WebPagesView
        var session: AgentPageSession? { web.agent }
    }

    /// The Web Pages page in `tab`, if it shows one.
    static func webPanel(in tab: TerminalPane) -> WebPagesPanel? {
        tab.editors.first { $0.key == WindowsExtensions.webPages.id }?.panel as? WebPagesPanel
    }

    /// The pages `pane`'s agent opened that are still open, oldest first: in tabs it opened, and in its own tab ("here").
    static func pages(of pane: TerminalPane) -> [AgentPageRef] {
        var tabs = ProjectBook.openers.filter { $0.pane == pane.paneID }.compactMap(\.tab)
        tabs.append(pane)
        var out: [AgentPageRef] = []
        for t in tabs {
            guard let p = webPanel(in: t), let use = p.agentUse, use.pane == pane.paneID, let w = p.agentWeb else { continue }
            out.append(AgentPageRef(id: use.id, tab: t, panel: p, web: w))
        }
        return out.sorted { ($0.panel.agentUse?.opened ?? .distantPast) < ($1.panel.agentUse?.opened ?? .distantPast) }
    }

    /// A page the caller opened, by its tab's id or name, "here", or (none given) the last it opened.
    static func ownPage(_ key: String?, of pane: TerminalPane) -> Result<AgentPageRef, ProjectTools.ProjectError> {
        let k = (key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let mine = pages(of: pane)
        let list = mine.map { "\($0.id) (\($0.web.url.isEmpty ? title($0.tab) : $0.web.url))" }.joined(separator: ", ")
        if k.isEmpty {
            if let last = mine.last { return .success(last) }
            return .failure(.init("You haven't opened a page: open_page opens one."))
        }
        if let p = mine.first(where: { $0.id == k }) ?? mine.last(where: { title($0.tab).caseInsensitiveCompare(k) == .orderedSame }) { return .success(p) }
        if k == "here" || ProjectBook.openers.contains(where: { $0.id == k || $0.tab.map(title)?.caseInsensitiveCompare(k) == .orderedSame }) {
            return .failure(.init("\(k) isn't a page you opened: the page tools work only on pages you opened with open_page." + (list.isEmpty ? "" : " Yours: " + list + ".")))
        }
        return .failure(.init("There's no page \(k) open." + (list.isEmpty ? " You haven't opened any (open_page)." : " Yours: " + list + ".")))
    }

    /// The page, on the window's thread, showing the agent's site and parked so it draws; an error reply if it isn't the
    /// caller's.
    static func resolvePage(_ req: ProjectTools.Request) -> Result<AgentPageRef, PageReply> {
        onMain {
            guard let pane = caller(req) else { return .failure(PageReply(notInSolanum)) }
            switch ownPage(req.args["tab"] as? String, of: pane) {
            case .failure(let e): return .failure(.reply(e.message, error: true))
            case .success(let r):
                r.panel.showAgentSite()
                r.panel.park()
                return .success(r)
            }
        }
    }

    /// The page's title and address, and whether it's loading or shows a notice instead.
    static func status(_ r: AgentPageRef) -> String {
        onMain {
            let title = r.web.title
            var s = "\(r.id): " + (title.isEmpty ? "(no title)" : "\"\(title)\"") + " at " + (r.web.url.isEmpty ? "-" : r.web.url)
            if r.web.isLoading { s += " (still loading)" }
            if let p = r.panel.agentProblem { s += ". " + p }
            return s
        }
    }

    /// Until the page has loaded (or `timeout`): whether it has.
    @discardableResult
    static func waitLoaded(_ w: WebPagesView, timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while onMain({ w.isLoading }) {
            if Date() >= end { return false }
            pause(0.15)
        }
        return true
    }

    /// After a click or a key: a moment for what it set off, and if that's a new page, until it's loaded.
    static func settleAfter(_ w: WebPagesView) {
        pause(0.3)
        waitLoaded(w, timeout: 15)
    }

    static func pagesDir() -> String {
        let dir = WindowsPath.join(tempFolder, "solanum-pages")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A path an agent gave: absolute, or from its folder (~ its home).
    private static func agentPath(_ raw: String, for pane: TerminalPane?) -> String {
        let here = pane.flatMap(folder) ?? home
        let expanded = raw == "~" ? home : raw.hasPrefix("~/") || raw.hasPrefix("~\\") ? home + "\\" + raw.dropFirst(2) : raw
        return windowsPath(ProjectPaths.resolve(expanded, in: here))
    }

    private static func write(_ text: String, to path: String) -> String? {
        do { try text.write(toFile: path, atomically: true, encoding: .utf8) } catch { return "Couldn't write \(path): \(error.localizedDescription)" }
        return nil
    }

    // MARK: open_page

    static func openPage(_ req: ProjectTools.Request) -> Data {
        // The highlight option, as open_file's and open_tab's (ShowingTools.swift): the page's tab lit for the user.
        var lightNote: String?
        switch highlightArg(req) {
        case .failure(let e)?: return ProjectTools.reply(e.message, error: true)
        case .success(let n)?: lightNote = n
        case nil: break
        }
        let opened: Result<(AgentPageRef, String), PageReply> = onMain {
            guard let pane = caller(req) else { return .failure(PageReply(notInSolanum)) }
            guard WindowsExtensions.isInstalled(WindowsExtensions.webPages.id) else {
                return .failure(.reply("Solanum's Web Pages extension isn't installed, and the page tools open pages in it: ask the user to install Web Pages (Extensions, in the status bar).", error: true))
            }
            let rawURL = (req.args["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let siteName = (req.args["site"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawURL.isEmpty && !siteName.isEmpty { return .failure(.reply("Give url or site, not both.", error: true)) }
            let whereTo = (req.args["where"] as? String ?? "new_tab").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["new_tab", "here", ""].contains(whereTo) else { return .failure(.reply("where is new_tab or here, not \(whereTo).", error: true)) }
            let focus = req.args["focus"] as? Bool ?? false
            let reuse = req.args["reuse"] as? Bool ?? true

            // The saved site, or the address.
            var saved: WebSite?
            var url: URL?
            if !siteName.isEmpty {
                guard let s = WebPagesStore.sites.first(where: { $0.name.caseInsensitiveCompare(siteName) == .orderedSame }) else {
                    let names = WebPagesStore.sites.map(\.name)
                    return .failure(.reply("The user has no saved site named \(siteName) in Web Pages." + (names.isEmpty ? " They have none; use url." : " Theirs: " + names.joined(separator: ", ") + "."), error: true))
                }
                saved = s
            }

            // An existing page of the caller's, to go somewhere else in.
            let tabKey = (req.args["tab"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !tabKey.isEmpty {
                let r: AgentPageRef
                switch ownPage(tabKey, of: pane) { case .failure(let e): return .failure(.reply(e.message, error: true)); case .success(let x): r = x }
                if let saved {
                    r.panel.attachAgent(AgentPageUse(site: saved.id, pane: pane.paneID, id: r.id, opened: r.panel.agentUse?.opened ?? Date()))
                } else {
                    guard !rawURL.isEmpty else { return .failure(.reply("Give the address to go to there (url), or a saved site (site).", error: true)) }
                    switch PageTools.address(rawURL, base: URL(string: r.web.url)) {
                    case .failure(let p): return .failure(.reply(p.message, error: true))
                    case .success(let u): r.panel.agentLoad(u)
                    }
                }
                r.panel.park()
                guard let w = r.panel.agentWeb else { return .failure(.reply("Couldn't open it there.", error: true)) }
                return .success((AgentPageRef(id: r.id, tab: r.tab, panel: r.panel, web: w), "Went to it in \(r.id)."))
            }

            if saved == nil {
                switch PageTools.address(rawURL) {
                case .failure(let p): return .failure(.reply(p.message, error: true))
                case .success(let u): url = u
                }
            }

            // Already open in a page of the caller's: that one again, loaded afresh.
            if reuse, let r = pages(of: pane).last(where: { p in
                guard let use = p.panel.agentUse else { return false }
                if let saved { return use.site == saved.id }
                return WebPagesStore.isAgentSite(use.site) && PageTools.samePage(URL(string: p.web.url) ?? WebPagesStore.site(use.site).flatMap { URL(string: $0.url) }, url)
            }) {
                if let url { r.panel.agentLoad(url) } else { r.web.reload() }
                r.panel.park()
                return .success((r, "It was already open in \(r.id); loaded it again there."))
            }

            guard let window = pane.host else { return .failure(.reply("This tab can't show pages.", error: true)) }
            let site = saved ?? WebPagesStore.addAgentSite(url!, pane: pane.paneID)
            let what = saved.map { "\($0.name) (the user's saved site, signed in as theirs)" } ?? url!.absoluteString

            if whereTo == "here" {
                let use = AgentPageUse(site: site.id, pane: pane.paneID, id: "here", opened: Date())
                WebPagesPanel.starting = use
                window.showWebPages(site: site.id, in: pane, focus: focus)
                WebPagesPanel.starting = nil
                guard let panel = webPanel(in: pane) else { return .failure(.reply("Couldn't open the page here.", error: true)) }
                // The page was already there: it becomes the agent's now.
                if panel.agentUse?.id != "here" || panel.agentUse?.site != site.id || panel.agentWeb?.agent == nil { panel.attachAgent(use) }
                panel.park()
                guard let w = panel.agentWeb else { return .failure(.reply("Couldn't open the page here.", error: true)) }
                changed()
                return .success((AgentPageRef(id: "here", tab: pane, panel: panel, web: w), "Opened \(what) above your terminal, in your own tab (its id: here)."))
            }

            // A tab of its own: after the caller's group, or after the caller and the tabs it opened beside it.
            let tabs = window.panes
            guard let mineAt = tabs.firstIndex(where: { $0 === pane }) else { return .failure(.reply("This tab can't open tabs; open it here instead (where: here).", error: true)) }
            var at: Int
            if let g = pane.group {
                at = (tabs.lastIndex { $0.group === g } ?? tabs.count - 1) + 1
            } else {
                at = mineAt + 1
                while at < tabs.count, tabs[at].group == nil, ProjectBook.opener(of: tabs[at])?.pane == pane.paneID { at += 1 }
            }
            let taken = ProjectBook.openers.compactMap { $0.id.hasPrefix("tab-") ? Int($0.id.dropFirst(4)) : nil }.max() ?? 0
            let id = "tab-\(max(taken, pageTabCount) + 1)"
            pageTabCount = max(taken, pageTabCount) + 1
            noteTabID(id)
            guard let new = window.openProjectTab(cwd: folder(of: pane) ?? home, at: min(at, tabs.count), column: pane.column, group: pane.group, select: focus) else {
                return .failure(.reply("Couldn't open the page.", error: true))
            }
            ProjectBook.addOpener(TabOpener(pane: pane.paneID, id: id, tab: new))
            let use = AgentPageUse(site: site.id, pane: pane.paneID, id: id, opened: Date())
            guard let panel = window.showAgentWebPage(use, in: new, focus: focus), let w = panel.agentWeb else {
                window.closePane(new)
                return .failure(.reply("Couldn't open the page.", error: true))
            }
            // Its tab is named for the page (its address's host until it has a title).
            if let item = new.editors.first(where: { $0.panel === panel }) { item.title = site.name }
            panel.agentChanged = { [weak new, weak panel] in
                guard let new, let panel, let item = new.editors.first(where: { $0.panel === panel }), let w = panel.agentWeb else { return }
                let t = w.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty, t != item.title { item.title = t; changed() }
            }
            panel.park()
            changed()
            return .success((AgentPageRef(id: id, tab: new, panel: panel, web: w),
                             "Opened \(what) in \(id), a tab of its own beside you" + (focus ? ", showing now." : ", in the background; it shows under you in the Agents side.")))
        }
        let r: AgentPageRef
        var said: String
        switch opened { case .failure(let d): return d.data; case .success(let x): (r, said) = x }
        if let n = lightNote, let light = onMain({ caller(req).map { highlight(r.tab, .set(n), by: $0) } }) { said += " " + light }
        let loaded = (req.args["wait"] as? Bool ?? true) ? waitLoaded(r.web, timeout: 30) : true
        var text = said + "\n" + status(r)
        if !loaded { text += " It hadn't finished loading after 30 seconds." }
        text += "\nLook with page_screenshot or page_read, act with page_act; close_tab \(r.id == "here" ? "here closes the page above your terminal" : r.id + " closes it")."
        return ProjectTools.reply(text)
    }

    /// The last page tab's number: ids count on from it, past open_tab's.
    nonisolated(unsafe) private static var pageTabCount = 0

    /// close_tab here: the page the caller opened above its own terminal goes (its tab stays). nil for any other tab.
    static func closePage(_ req: ProjectTools.Request) -> Data? {
        guard (req.args["tab"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "here" else { return nil }
        return onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let panel = webPanel(in: pane), panel.agentUse?.id == "here", panel.agentUse?.pane == pane.paneID, let window = pane.host else {
                return ProjectTools.reply("You have no page open here (above your terminal); close_tab closes the tabs you opened.", error: true)
            }
            window.closeEditor(panel, in: pane)
            changed()
            return ProjectTools.reply("Closed the page above your terminal.")
        }
    }

    // MARK: page_screenshot

    static func pageScreenshot(_ req: ProjectTools.Request) -> Data {
        let r: AgentPageRef
        switch resolvePage(req) { case .failure(let d): return d.data; case .success(let x): r = x }
        if let p = onMain({ r.panel.agentProblem }) { return ProjectTools.reply("No picture: the page isn't showing. " + p, error: true) }
        let full = req.args["full_page"] as? Bool ?? false
        let selector = (req.args["selector"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = (req.args["path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String = onMain {
            guard !raw.isEmpty else {
                let stamp = Int(Date().timeIntervalSince1970 * 1000) % 100_000_000
                return WindowsPath.join(pagesDir(), "\(r.id)-\(stamp).png")
            }
            return agentPath(raw, for: caller(req))
        }
        if let dir = AnyPath.parent(path) { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        // A moment for what a page tool just did to be drawn (a parked page starts drawing now).
        pause(0.15)

        var note = ""
        var clip: [String: Any]?
        if !selector.isEmpty {
            switch runJS(r.web, """
                const el = __S.find({ selector: __a.selector });
                el.scrollIntoView({ block: 'center', inline: 'center' });
                const b = el.getBoundingClientRect();
                return { x: b.left + scrollX, y: b.top + scrollY, w: b.width, h: b.height, what: __S.describe(el) };
                """, args: ["selector": selector]) {
            case .error(let e): return ProjectTools.reply(e, error: true)
            case .timedOut: return ProjectTools.reply("The page didn't answer.", error: true)
            case .value(let v, _):
                guard let d = v as? [String: Any], let x = (d["x"] as? NSNumber)?.doubleValue, let y = (d["y"] as? NSNumber)?.doubleValue,
                      let w = (d["w"] as? NSNumber)?.doubleValue, let h = (d["h"] as? NSNumber)?.doubleValue else { return ProjectTools.reply("Couldn't find where it is.", error: true) }
                guard w >= 1, h >= 1 else { return ProjectTools.reply("\(d["what"] as? String ?? selector) takes no room on the page (it's hidden or empty).", error: true) }
                clip = ["x": x, "y": y, "width": w, "height": h, "scale": 1]
            }
            pause(0.1)
        } else if full {
            guard case .success(let m) = devtools(r.web, "Page.getLayoutMetrics") else { return ProjectTools.reply("Couldn't measure the page.", error: true) }
            let size = (m["cssContentSize"] as? [String: Any]) ?? (m["contentSize"] as? [String: Any]) ?? [:]
            let w = (size["width"] as? NSNumber)?.doubleValue ?? 0, h = (size["height"] as? NSNumber)?.doubleValue ?? 0
            guard w >= 1, h >= 1 else { return ProjectTools.reply("The page has nothing to picture.", error: true) }
            // A very long page is pictured smaller, as the Mac's is.
            let scale = min(1, 16_000 / h)
            if scale < 1 { note = " It's a long page, so it's pictured at \(Int(scale * 100))% of its size." }
            clip = ["x": 0, "y": 0, "width": w, "height": h, "scale": scale]
        }

        if let clip {
            var params: [String: Any] = ["format": "png", "clip": clip, "fromSurface": true]
            if full { params["captureBeyondViewport"] = true }
            switch devtools(r.web, "Page.captureScreenshot", params, timeout: 30) {
            case .failure(let e): return ProjectTools.reply("Couldn't picture the page: \(e.message)", error: true)
            case .success(let d):
                guard let b64 = d["data"] as? String, let png = Data(base64Encoded: b64) else { return ProjectTools.reply("Couldn't picture the page.", error: true) }
                do { try png.write(to: URL(fileURLWithPath: path)) } catch { return ProjectTools.reply("Couldn't write \(path): \(error.localizedDescription)", error: true) }
            }
        } else {
            // What shows: WebView2's own picture of it.
            let hr: Int32? = awaitMain(timeout: 20) { done in r.panel.capture(to: path) { done($0) } }
            guard let hr else { return ProjectTools.reply("Picturing the page took too long.", error: true) }
            if hr != 0 { return ProjectTools.reply("Couldn't picture the page: WebView2 said 0x\(String(UInt32(bitPattern: hr), radix: 16, uppercase: true)).", error: true) }
        }
        let size = pngSize(path).map { "\($0.width)×\($0.height) pixels" } ?? ""
        let what = !selector.isEmpty ? "Pictured \(selector)" : full ? "Pictured the whole page" : "Pictured what shows of the page"
        return ProjectTools.reply("\(what) (\(size)) in \(path): Read it to look.\(note)\n" + status(r))
    }

    /// A PNG file's size, from its header.
    static func pngSize(_ path: String) -> (width: Int, height: Int)? {
        guard let h = FileManager.default.contents(atPath: path)?.prefix(24), h.count == 24 else { return nil }
        let b = [UInt8](h)
        func be(_ i: Int) -> Int { Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3]) }
        return (be(16), be(20))
    }

    // MARK: page_read

    static func pageRead(_ req: ProjectTools.Request) -> Data {
        let r: AgentPageRef
        switch resolvePage(req) { case .failure(let d): return d.data; case .success(let x): r = x }
        let modeRaw = (req.args["mode"] as? String ?? "text").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let mode = PageTools.ReadMode(rawValue: modeRaw.isEmpty ? "text" : modeRaw) else {
            return ProjectTools.reply("mode is text, html or outline, not \(modeRaw).", error: true)
        }
        let selector = (req.args["selector"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let toFile = req.args["file"] as? Bool ?? false
        let head = status(r)
        if let p = onMain({ r.panel.agentProblem }) { return ProjectTools.reply(head + "\nThere's nothing of the page to read. " + p, error: true) }
        let body: String
        switch mode {
        case .text: body = "const root = __a.selector ? __S.find({ selector: __a.selector }) : document.body; return root ? root.innerText : '';"
        case .html: body = "if (__a.selector) return __S.find({ selector: __a.selector }).outerHTML; return (document.doctype ? '<!DOCTYPE ' + document.doctype.name + '>\\n' : '') + document.documentElement.outerHTML;"
        case .outline: body = "const root = __a.selector ? __S.find({ selector: __a.selector }) : document; return __S.outline(root);"
        }
        let content: String
        switch runJS(r.web, body, args: ["selector": selector.isEmpty ? NSNull() : selector]) {
        case .error(let e): return ProjectTools.reply(head + "\n" + e, error: true)
        case .timedOut: return ProjectTools.reply(head + "\nThe page didn't answer within 10 seconds.", error: true)
        case .value(let v, _): content = v as? String ?? ""
        }
        if toFile {
            let path = WindowsPath.join(pagesDir(), "\(r.id)-\(mode.rawValue).\(mode == .html ? "html" : "txt")")
            if let e = write(content, to: path) { return ProjectTools.reply(e, error: true) }
            return ProjectTools.reply(head + "\nSaved its \(mode == .outline ? "outline" : mode.rawValue)\(selector.isEmpty ? "" : " (\(selector))") to \(path): \(content.count) characters, \(content.split(separator: "\n", omittingEmptySubsequences: false).count) lines.")
        }
        let what = mode == .text ? "Its text" : mode == .html ? "Its HTML" : "What can be used on it (selectors in brackets, for page_act)"
        let shown = content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "(nothing)" : PageTools.capped(content, more: "page_read with file: true saves all of it (or give a selector).")
        return ProjectTools.reply(head + "\n" + what + (selector.isEmpty ? "" : " (\(selector))") + ":\n" + shown)
    }

    // MARK: page_console

    static func pageConsole(_ req: ProjectTools.Request) -> Data {
        let r: AgentPageRef
        switch resolvePage(req) { case .failure(let d): return d.data; case .success(let x): r = x }
        var levels: Set<String>?
        if let raw = req.args["levels"] {
            let list = (raw as? [Any] ?? [raw]).compactMap { ($0 as? String)?.lowercased() }
            let bad = list.filter { !PageConsole.levels.contains($0) }
            if !bad.isEmpty { return ProjectTools.reply("There's no level \(bad.joined(separator: ", ")); levels: \(PageConsole.levels.joined(separator: ", ")).", error: true) }
            if !list.isEmpty { levels = Set(list) }
        }
        let all = req.args["all"] as? Bool ?? false
        // A moment for what the page logged just now to come through.
        pause(0.1)
        guard let got = onMain({ r.session?.readConsole(all: all, levels: levels) }) else {
            return ProjectTools.reply("This page's console isn't caught.", error: true)
        }
        var text = status(r) + "\n"
        if got.count == 0 {
            text += all ? "Its console has nothing" + (levels == nil ? "" : " of those levels") + " since it opened." : "Nothing new in its console" + (levels == nil ? "" : " of those levels") + " since you last read it."
        } else {
            text += "\(got.count) \(all ? "kept since it opened" : "new since you last read it") (seconds since it opened):\n" + PageTools.capped(got.text, more: "Give levels to narrow it.")
        }
        if got.missed > 0 { text += "\n(\(got.missed) older ones were dropped: only the last 500 are kept.)" }
        return ProjectTools.reply(text)
    }

    // MARK: page_eval

    static func pageEval(_ req: ProjectTools.Request) -> Data {
        let r: AgentPageRef
        switch resolvePage(req) { case .failure(let d): return d.data; case .success(let x): r = x }
        let script = req.args["script"] as? String ?? ""
        guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ProjectTools.reply("Give the script to run.", error: true) }
        if let p = onMain({ r.panel.agentProblem }) { return ProjectTools.reply("The page isn't showing. " + p, error: true) }
        let timeout = min(max((req.args["timeout_seconds"] as? NSNumber)?.doubleValue ?? 10, 1), 60)
        // As an expression first; a script with statements (a SyntaxError that way, so nothing ran) as a function body.
        var expr = script.trimmingCharacters(in: .whitespacesAndNewlines)
        while expr.hasSuffix(";") { expr.removeLast() }
        func run(_ body: String) -> JSOutcome {
            runJS(r.web, "const __v = await (async () => {\n" + body + "\n})();\nreturn __S.json(__v);", timeout: timeout)
        }
        var out = run("return (\n" + expr + "\n);")
        if case .error(let e) = out, e.contains("SyntaxError") { out = run(script) }
        let result: String
        switch out {
        case .timedOut: return ProjectTools.reply("It hadn't finished after \(Int(timeout)) seconds (it may still be running in the page).", error: true)
        case .error(let e): return ProjectTools.reply("It threw: \(e)", error: true)
        case .value(let v, let json): result = v as? String ?? json
        }
        if req.args["file"] as? Bool ?? false {
            let path = WindowsPath.join(pagesDir(), "\(r.id)-eval-\(Int(Date().timeIntervalSince1970 * 1000) % 100_000_000).json")
            if let e = write(result, to: path) { return ProjectTools.reply(e, error: true) }
            return ProjectTools.reply("Saved its result (\(result.count) characters of JSON) to \(path).")
        }
        return ProjectTools.reply(PageTools.capped(result, more: "page_eval with file: true saves all of it."))
    }

    // MARK: page_act

    static func pageAct(_ req: ProjectTools.Request) -> Data {
        let actions: [PageTools.Action]
        switch PageTools.parseActions(req.args) { case .failure(let p): return ProjectTools.reply(p.message, error: true); case .success(let a): actions = a }
        let r: AgentPageRef
        switch resolvePage(req) { case .failure(let d): return d.data; case .success(let x): r = x }
        let before: (all: Int, errors: Int) = onMain { r.session?.consoleCounts ?? (all: 0, errors: 0) }
        var said: [String] = []
        var failed = false
        for (i, a) in actions.enumerated() {
            let step = actions.count > 1 ? "\(i + 1). " : ""
            switch act(a, on: r) {
            case .success(let s): said.append(step + s)
            case .failure(let e):
                said.append(step + e.message + (actions.count > 1 && i < actions.count - 1 ? " Stopped there; the steps after it weren't done." : ""))
                failed = true
            }
            if failed { break }
        }
        let after: (all: Int, errors: Int) = onMain { r.session?.consoleCounts ?? (all: 0, errors: 0) }
        var text = said.joined(separator: "\n") + "\nNow " + status(r)
        if after.errors > before.errors { text += "\nIts console has \(after.errors - before.errors) new error\(after.errors - before.errors == 1 ? "" : "s") since: page_console shows them." }
        return ProjectTools.reply(text, error: failed)
    }

    static func targetArgs(_ t: PageTools.Target) -> [String: Any] {
        ["selector": t.selector ?? NSNull(), "text": t.text ?? NSNull()]
    }

    private static func seconds(_ t: Double) -> String {
        t == 1 ? "1 second" : t == t.rounded() ? "\(Int(t)) seconds" : String(format: "%.1f seconds", t)
    }

    /// One action; what it did, in words.
    static func act(_ a: PageTools.Action, on r: AgentPageRef) -> Result<String, ProjectTools.ProjectError> {
        func js(_ body: String, _ args: [String: Any], settle: Bool = true) -> Result<String, ProjectTools.ProjectError> {
            if let p = onMain({ r.panel.agentProblem }) { return .failure(.init("The page isn't showing. " + p)) }
            switch runJS(r.web, body, args: args) {
            case .error(let e): return .failure(.init(e))
            case .timedOut: return .failure(.init("The page didn't answer within 10 seconds."))
            case .value(let v, _):
                if settle { settleAfter(r.web) }
                return .success(v as? String ?? "Done.")
            }
        }
        switch a {
        case .click(let t, real: true):
            return realClick(t, on: r)
        case .click(let t, real: false):
            return js("return __S.click(__S.find(__a.t, 'click'));", ["t": targetArgs(t)])
        case .fill(let t, let value, let submit):
            return js("return __S.fill(__S.find(__a.t, 'field'), __a.value, __a.submit);", ["t": targetArgs(t), "value": value, "submit": submit], settle: submit)
        case .press(let key, let t, real: true):
            return realPress(key, target: t, on: r)
        case .press(let key, let t, real: false):
            let chord = PageTools.chord(key)
            let k = PageTools.key(chord.key)
            return js("return __S.press(__a.t.selector || __a.t.text ? __S.find(__a.t, 'any') : null, __a.key, __a.code, __a.mods);",
                      ["t": targetArgs(t), "key": k.key, "code": k.code, "mods": chord.modifiers])
        case .scroll(let t, let to, let by):
            return js("return __S.scroll(__a.t.selector || __a.t.text ? __S.find(__a.t, 'any') : null, __a.to, __a.by);",
                      ["t": targetArgs(t), "to": to ?? NSNull(), "by": by.map { NSNumber(value: $0) } ?? NSNull()], settle: false)
        case .select(let t, let option):
            return js("return __S.select(__S.find(__a.t, 'select'), __a.option);", ["t": targetArgs(t), "option": option])
        case .hover(let t, real: true):
            return realHover(t, on: r)
        case .hover(let t, real: false):
            return js("return __S.hover(__S.find(__a.t, 'any'));", ["t": targetArgs(t)], settle: false)
        case .drag(let t, let to, let by, let moves):
            return drag(t, to: to, by: by, moves: moves, on: r)
        case .navigate(let whereTo):
            let w = r.web
            switch whereTo.lowercased() {
            case "back":
                guard onMain({ w.canGoBack }) else { return .failure(.init("There's no page to go back to.")) }
                onMain { w.back() }
            case "forward":
                guard onMain({ w.canGoForward }) else { return .failure(.init("There's no page to go forward to.")) }
                onMain { w.forward() }
            case "reload":
                onMain { if r.panel.agentProblem != nil { r.panel.retry() } else { w.reload() } }
            default:
                switch PageTools.address(whereTo, base: URL(string: onMain { w.url })) {
                case .failure(let p): return .failure(.init(p.message))
                case .success(let u): onMain { r.panel.agentLoad(u) }
                }
            }
            pause(0.2)
            let done = waitLoaded(w, timeout: 30)
            return .success("Went " + (["back", "forward"].contains(whereTo.lowercased()) ? whereTo.lowercased() : whereTo.lowercased() == "reload" ? "nowhere: reloaded" : "to \(whereTo)") + (done ? "." : "; it hadn't loaded after 30 seconds."))
        case .wait(let wait, let timeout):
            let end = Date().addingTimeInterval(timeout)
            let started = Date()
            switch wait {
            case .load:
                while Date() < end {
                    let quiet = onMain { !r.web.isLoading && (r.session.map { $0.inflight == 0 && Date().timeIntervalSince($0.lastActivity) > 0.5 } ?? true) }
                    if quiet, case .value(let v, _) = runJS(r.web, "return document.readyState === 'complete';", timeout: 2), v as? Bool == true {
                        return .success(String(format: "Loaded, its network quiet, after %.1f seconds.", Date().timeIntervalSince(started)))
                    }
                    pause(0.2)
                }
                return .failure(.init("It still hadn't loaded with its network quiet after " + seconds(timeout) + "."))
            case .target(let t, let gone):
                let what = t.selector ?? "\"\(t.text ?? "")\""
                while Date() < end {
                    switch runJS(r.web, "return __S.present(__a.t);", args: ["t": targetArgs(t)], timeout: 2) {
                    case .value(let v, _):
                        if (v as? Bool ?? false) != gone {
                            return .success(String(format: "%@ %@ after %.1f seconds.", what, gone ? "was gone" : "showed", Date().timeIntervalSince(started)))
                        }
                    case .error(let e) where e.contains("isn't a CSS selector"): return .failure(.init(e))
                    default: break   // between pages: asked again
                    }
                    pause(0.2)
                }
                return .failure(.init("\(what) \(gone ? "was still there" : "hadn't shown") after " + seconds(timeout) + "."))
            }
        }
    }

    // MARK: Real input

    /// Where the target is (found as `kind`, scrolled into view): its middle in the page's points (CSS pixels from its
    /// viewport's top left, as Input.dispatchMouseEvent takes them), what it is, and what's on top of it there.
    private static func locate(_ t: PageTools.Target, kind: String, on r: AgentPageRef) -> Result<(x: Double, y: Double, what: String, over: String?, dnd: Bool), ProjectTools.ProjectError> {
        if let p = onMain({ r.panel.agentProblem }) { return .failure(.init("The page isn't showing. " + p)) }
        switch runJS(r.web, PageScripts.locate, args: ["t": targetArgs(t), "kind": kind]) {
        case .error(let e): return .failure(.init(e))
        case .timedOut: return .failure(.init("The page didn't answer within 10 seconds."))
        case .value(let v, _):
            guard let d = v as? [String: Any], let x = (d["x"] as? NSNumber)?.doubleValue, let y = (d["y"] as? NSNumber)?.doubleValue else {
                return .failure(.init("Couldn't find where it is."))
            }
            return .success((x, y, d["what"] as? String ?? "it", d["over"] as? String, d["dnd"] as? Bool ?? false))
        }
    }

    /// A mouse event for Input.dispatchMouseEvent: the browser's own, trusted, sent to the page alone (the user's pointer
    /// doesn't move, and nothing outside the page sees it).
    private static func mouse(_ type: String, _ x: Double, _ y: Double, button: String = "none", buttons: Int = 0, clicks: Int = 0) -> (String, [String: Any]) {
        ("Input.dispatchMouseEvent", ["type": type, "x": x, "y": y, "button": button, "buttons": buttons, "clickCount": clicks])
    }

    static func realClick(_ t: PageTools.Target, on r: AgentPageRef) -> Result<String, ProjectTools.ProjectError> {
        let at: (x: Double, y: Double, what: String, over: String?, dnd: Bool)
        switch locate(t, kind: "click", on: r) { case .failure(let e): return .failure(e); case .success(let x): at = x }
        if let e = devtoolsInOrder(r.web, [mouse("mouseMoved", at.x, at.y),
                                           mouse("mousePressed", at.x, at.y, button: "left", buttons: 1, clicks: 1),
                                           mouse("mouseReleased", at.x, at.y, button: "left", clicks: 1)]) {
            return .failure(.init("Couldn't click: \(e)"))
        }
        settleAfter(r.web)
        return .success("Clicked " + at.what + " with the browser's own mouse events (trusted, a user gesture)"
                        + (at.over.map { ". Note: \($0) is on top of it there, so the click went to that" } ?? "") + ".")
    }

    static func realHover(_ t: PageTools.Target, on r: AgentPageRef) -> Result<String, ProjectTools.ProjectError> {
        let at: (x: Double, y: Double, what: String, over: String?, dnd: Bool)
        switch locate(t, kind: "any", on: r) { case .failure(let e): return .failure(e); case .success(let x): at = x }
        if let e = devtoolsInOrder(r.web, [mouse("mouseMoved", at.x, at.y)]) { return .failure(.init("Couldn't move the pointer: \(e)")) }
        pause(0.15)
        var hovered = ""
        if case .value(let v, _) = runJS(r.web, "return __S.find(__a.t, 'any').matches(':hover');", args: ["t": targetArgs(t)], timeout: 3), let h = v as? Bool {
            hovered = h ? " Its :hover styles apply now (until the pointer moves on)." : " It isn't :hover now" + (at.over.map { ": \($0) is on top of it there" } ?? "") + "."
        }
        return .success("The pointer is over " + at.what + ", moved there as the browser moves it." + hovered)
    }

    /// A key's Windows virtual-key code, and the text it types when it types any: Enter, Escape, Tab, arrows, a letter
    /// or digit, and the like.
    private static func virtualKey(_ key: String) -> (code: Int, text: String?)? {
        let named: [String: (Int, String?)] = [
            "enter": (13, "\r"), "return": (13, "\r"), "escape": (27, nil), "esc": (27, nil), "tab": (9, nil), "backspace": (8, nil),
            "delete": (46, nil), "space": (32, nil), "up": (38, nil), "arrowup": (38, nil), "down": (40, nil), "arrowdown": (40, nil),
            "left": (37, nil), "arrowleft": (37, nil), "right": (39, nil), "arrowright": (39, nil), "home": (36, nil), "end": (35, nil),
            "pageup": (33, nil), "pagedown": (34, nil),
        ]
        if let k = named[key.lowercased()] { return k }
        guard key.count == 1, let c = key.uppercased().unicodeScalars.first, c.isASCII else { return nil }
        if ("A"..."Z").contains(Character(c)) || ("0"..."9").contains(Character(c)) { return (Int(c.value), nil) }
        let punctuation: [Character: Int] = [";": 186, "=": 187, "+": 187, ",": 188, "-": 189, ".": 190, "/": 191, "`": 192, "[": 219, "\\": 220, "]": 221, "'": 222]
        return punctuation[Character(c)].map { ($0, nil) }
    }

    static func realPress(_ key: String, target t: PageTools.Target, on r: AgentPageRef) -> Result<String, ProjectTools.ProjectError> {
        if let p = onMain({ r.panel.agentProblem }) { return .failure(.init("The page isn't showing. " + p)) }
        let chord = PageTools.chord(key)
        guard let vk = virtualKey(chord.key) else {
            return .failure(.init("real: true presses Enter, Escape, Tab, Backspace, Delete, Space, the arrows, Home, End, PageUp, PageDown, or a letter, digit or punctuation key, with Ctrl, Alt, Shift or Meta (\"Ctrl+K\"); not \(chord.key)."))
        }
        // The page's focus on the target first (its script's focus(): the page's, not the keyboard's).
        var into = "the page"
        if !t.isEmpty {
            switch runJS(r.web, "const el = __S.find(__a.t, 'any'); if (el.focus) el.focus({ preventScroll: true }); return __S.describe(el);", args: ["t": targetArgs(t)]) {
            case .error(let e): return .failure(.init(e))
            case .timedOut: return .failure(.init("The page didn't answer within 10 seconds."))
            case .value(let v, _): into = v as? String ?? into
            }
        }
        var modifiers = 0
        if chord.modifiers.contains("alt") { modifiers |= 1 }
        if chord.modifiers.contains("ctrl") { modifiers |= 2 }
        if chord.modifiers.contains("meta") { modifiers |= 4 }
        if chord.modifiers.contains("shift") { modifiers |= 8 }
        let names = PageTools.key(chord.key)
        let shown = chord.modifiers.contains("shift") && names.key.count == 1 ? names.key.uppercased() : names.key
        var down: [String: Any] = ["type": vk.text == nil || modifiers & 7 != 0 ? "rawKeyDown" : "keyDown", "key": shown, "code": names.code,
                                   "windowsVirtualKeyCode": vk.code, "nativeVirtualKeyCode": vk.code, "modifiers": modifiers]
        // Enter types its return (it submits a form, as the user's would); no other key types text (fill types).
        if let text = vk.text, modifiers & 7 == 0 { down["text"] = text; down["unmodifiedText"] = text }
        let up: [String: Any] = ["type": "keyUp", "key": shown, "code": names.code, "windowsVirtualKeyCode": vk.code, "nativeVirtualKeyCode": vk.code, "modifiers": modifiers]
        if let e = devtoolsInOrder(r.web, [("Input.dispatchKeyEvent", down), ("Input.dispatchKeyEvent", up)]) { return .failure(.init("Couldn't press it: \(e)")) }
        settleAfter(r.web)
        let name = (chord.modifiers.map { ["meta": "Meta", "ctrl": "Ctrl", "alt": "Alt", "shift": "Shift"][$0] ?? $0 } + [chord.key]).joined(separator: "+")
        return .success("Pressed \(name) in \(into) with the browser's own key events (trusted keydown and keyup; they type no text, but for Enter, and don't take the user's keyboard: fill types).")
    }

    static func drag(_ t: PageTools.Target, to: PageTools.Target, by: PageTools.Offset?, moves: Int, on r: AgentPageRef) -> Result<String, ProjectTools.ProjectError> {
        let from: (x: Double, y: Double, what: String, over: String?, dnd: Bool)
        switch locate(t, kind: "any", on: r) { case .failure(let e): return .failure(e); case .success(let x): from = x }
        var tx = from.x, ty = from.y, toWhat = ""
        if let by {
            tx += by.dx; ty += by.dy
            toWhat = String(format: "%.0f, %.0f points on", by.dx, by.dy)
        } else {
            // The target's middle, without scrolling the source out of view.
            let js = "const el = __S.find(__a.t, 'any'); const b = el.getBoundingClientRect(); return { x: b.left + b.width / 2, y: b.top + b.height / 2, what: __S.describe(el) };"
            switch runJS(r.web, js, args: ["t": targetArgs(to)]) {
            case .error(let e): return .failure(.init("Where to: " + e))
            case .timedOut: return .failure(.init("The page didn't answer within 10 seconds."))
            case .value(let v, _):
                let d = v as? [String: Any] ?? [:]
                tx = (d["x"] as? NSNumber)?.doubleValue ?? from.x; ty = (d["y"] as? NSNumber)?.doubleValue ?? from.y
                toWhat = d["what"] as? String ?? "there"
            }
        }
        // Something the browser drags itself (draggable, a link, an image) would start its own drag and drop, which
        // follows the system's pointer: its drag events come from the page's script instead.
        if from.dnd {
            switch runJS(r.web, PageScripts.dragEvents, args: ["t": targetArgs(t), "fx": from.x, "fy": from.y, "tx": tx, "ty": ty]) {
            case .error(let e): return .failure(.init(e))
            case .timedOut: return .failure(.init("The page didn't answer within 10 seconds."))
            case .value(let v, _):
                settleAfter(r.web)
                return .success(v as? String ?? "Dragged it.")
            }
        }
        if let e = devtoolsInOrder(r.web, [mouse("mouseMoved", from.x, from.y), mouse("mousePressed", from.x, from.y, button: "left", buttons: 1, clicks: 1)]) {
            return .failure(.init("Couldn't start the drag: \(e)"))
        }
        for i in 1...moves {
            let f = Double(i) / Double(moves)
            if let e = devtoolsInOrder(r.web, [mouse("mouseMoved", from.x + (tx - from.x) * f, from.y + (ty - from.y) * f, button: "left", buttons: 1)]) {
                _ = devtoolsInOrder(r.web, [mouse("mouseReleased", tx, ty, button: "left", clicks: 1)])
                return .failure(.init("The drag stopped part way: \(e)"))
            }
            pause(0.016)
        }
        if let e = devtoolsInOrder(r.web, [mouse("mouseReleased", tx, ty, button: "left", clicks: 1)]) { return .failure(.init("Couldn't let go: \(e)")) }
        settleAfter(r.web)
        return .success("Dragged " + from.what + " to " + toWhat + " in \(moves) moves, with the browser's own mouse events (pointer events, button held).")
    }

    // MARK: page_network

    static func pageNetwork(_ req: ProjectTools.Request) -> Data {
        let r: AgentPageRef
        switch resolvePage(req) { case .failure(let d): return d.data; case .success(let x): r = x }
        guard onMain({ r.session != nil }) else { return ProjectTools.reply("This page's network isn't caught.", error: true) }
        var said: [String] = []
        if let on = req.args["bodies"] as? Bool {
            let was = onMain { r.session?.bodies ?? false }
            onMain { r.session?.setBodies(on) }
            if on != was {
                said.append(on ? "Bodies are kept for this page from now on (each cut to 64 KB, the newest 2 MB in all); requests before now have none."
                               : "Bodies are no longer kept for this page; those kept so far stay.")
            }
        }
        let start = onMain { r.session?.began ?? Date() }
        if let raw = req.args["id"] {
            let n = (raw as? NSNumber)?.intValue ?? Int(String(describing: raw).trimmingCharacters(in: CharacterSet(charactersIn: "# ")))
            guard let n else { return ProjectTools.reply("id is a request's number from page_network's list (12, or #12).", error: true) }
            guard let e = onMain({ r.session?.networkEntry(n) }) else { return ProjectTools.reply("There's no request #\(n) kept for this page (only the last 500 are).", error: true) }
            var text = PageNetwork.detail(e, since: start)
            if e.responseBody == nil && !e.bodyDropped && ["fetch", "xhr"].contains(e.kind) && !(onMain { r.session?.bodies ?? false }) {
                text += "\n\n(No bodies: page_network with bodies: true keeps them for requests from then on.)"
            }
            if req.args["file"] as? Bool ?? false {
                let path = WindowsPath.join(pagesDir(), "\(r.id)-request-\(n).txt")
                if let err = write(text, to: path) { return ProjectTools.reply(err, error: true) }
                return ProjectTools.reply((said + ["Saved request #\(n) in full (\(text.count) characters) to \(path)."]).joined(separator: "\n"))
            }
            return ProjectTools.reply((said + [PageTools.capped(text, more: "page_network with id and file: true saves all of it.")]).joined(separator: "\n"))
        }

        // A moment for what's just ended (a body asked for) to come through.
        pause(0.15)
        let all = req.args["all"] as? Bool ?? false
        let failedOnly = req.args["failed_only"] as? Bool ?? false
        let filter = (req.args["filter"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let got = onMain({ r.session?.readNetwork(all: all, filter: filter, failedOnly: failedOnly) }) else {
            return ProjectTools.reply("This page's network isn't caught.", error: true)
        }
        var text = status(r) + "\n" + said.map { $0 + "\n" }.joined()
        let n = got.entries.count
        let which = (failedOnly ? "failed " : "") + (n == 1 ? "request" : "requests") + (filter.map { $0.isEmpty ? "" : " to addresses with \"\($0)\"" } ?? "")
        if got.entries.isEmpty {
            text += "No \(which) " + (all ? "since it opened." : "new since you last read.")
        } else {
            text += "\(n) \(which) \(all ? "kept since it opened" : "new since you last read") (#number for id; seconds since it opened):\n"
                + PageTools.capped(PageNetwork.format(got.entries, since: start), more: "Give filter or failed_only to narrow it.")
        }
        if got.missed > 0 { text += "\n(\(got.missed) older ones were dropped: only the last 500 are kept.)" }

        // The page's other loads (images, scripts, styles, fonts), from its resource timing: no status is told there.
        if !failedOnly, case .value(let v, _) = runJS(r.web, PageScripts.otherLoads, args: ["filter": filter ?? NSNull()], timeout: 5), let d = v as? [String: Any],
           let count = (d["count"] as? NSNumber)?.intValue, count > 0 {
            if all || !(filter ?? "").isEmpty {
                let rows = (d["rows"] as? [[Any]] ?? []).map { row -> String in
                    let start = (row[0] as? NSNumber)?.doubleValue ?? 0, ms = (row[2] as? NSNumber)?.intValue ?? 0, size = (row[3] as? NSNumber)?.intValue ?? 0
                    return String(format: "  %6.2fs ", start / 1000) + "\(row[1]) \(ms) ms" + (size > 0 ? " " + PageNetwork.size(size) : "") + "  \(row[4])"
                }
                text += "\n\nThe page's other loads (\(count); from its resource timing, which doesn't tell their status; seconds since this page started; any that failed are in page_console):\n"
                    + PageTools.capped(rows.joined(separator: "\n"), limit: 8000, more: "Give filter to narrow them.")
            } else {
                text += "\n\(count) other loads on this page (images, scripts, styles…): all: true or a filter lists them."
            }
        }
        if !(onMain { r.session?.bodies ?? false }) { text += "\nBodies aren't kept: bodies: true keeps them from now on; id shows one request in full." }
        return ProjectTools.reply(text)
    }

    // MARK: page_perf

    static func pagePerf(_ req: ProjectTools.Request) -> Data {
        var actions: [PageTools.Action] = []
        if let raw = req.args["actions"] {
            switch PageTools.parseActions(["steps": raw]) {
            case .failure(let p): return ProjectTools.reply("actions: " + p.message, error: true)
            case .success(let a): actions = a
            }
        }
        let r: AgentPageRef
        switch resolvePage(req) { case .failure(let d): return d.data; case .success(let x): r = x }
        if let p = onMain({ r.panel.agentProblem }) { return ProjectTools.reply("The page isn't showing. " + p, error: true) }
        let seconds = PageTools.perfSeconds(req.args["seconds"])
        onMain { r.panel.park(for: seconds + 30) }
        // The main thread's own counts, from Chromium's Performance domain: on only while it watches.
        _ = devtools(r.web, "Performance.enable", ["timeDomain": "timeTicks"])
        let metricsBefore = metrics(r.web)
        switch runJS(r.web, PageScripts.perfStart, args: ["max": (seconds + 70) * 1000]) {
        case .error(let e): _ = devtools(r.web, "Performance.disable"); return ProjectTools.reply("Couldn't start watching: \(e)", error: true)
        case .timedOut: _ = devtools(r.web, "Performance.disable"); return ProjectTools.reply("The page didn't answer.", error: true)
        case .value: break
        }
        let began = Date()
        var did: [String] = []
        for (i, a) in actions.enumerated() {
            switch act(a, on: r) {
            case .success(let s): did.append("\(i + 1). " + s)
            case .failure(let e): did.append("\(i + 1). " + e.message + (i < actions.count - 1 ? " (the actions after it weren't done)" : ""))
            }
            if did.last?.hasSuffix("(the actions after it weren't done)") == true { break }
        }
        let rest = seconds - Date().timeIntervalSince(began)
        if rest > 0 { pause(rest) }
        let watched = Date().timeIntervalSince(began)
        let metricsAfter = metrics(r.web)
        _ = devtools(r.web, "Performance.disable")

        let got: [String: Any]
        switch runJS(r.web, PageScripts.perfStop, timeout: 10) {
        case .error(let e): return ProjectTools.reply("Couldn't read what it saw: \(e)", error: true)
        case .timedOut: return ProjectTools.reply("The page didn't answer when it was time to read what it saw.", error: true)
        case .value(let v, _): got = v as? [String: Any] ?? [:]
        }
        var report = PageScripts.perfReport(got, watched: watched, did: did)
        if let main = mainThreadLine(metricsBefore, metricsAfter) { report += "\n" + main }
        return ProjectTools.reply(status(r) + "\n" + report)
    }

    /// Chromium's Performance metrics for the page now, by name.
    private static func metrics(_ web: WebPagesView) -> [String: Double] {
        guard case .success(let d) = devtools(web, "Performance.getMetrics") else { return [:] }
        var out: [String: Double] = [:]
        for m in d["metrics"] as? [[String: Any]] ?? [] {
            if let name = m["name"] as? String, let v = (m["value"] as? NSNumber)?.doubleValue { out[name] = v }
        }
        return out
    }

    /// What the page's main thread did while watched, from its metrics then and now.
    static func mainThreadLine(_ a: [String: Double], _ b: [String: Double]) -> String? {
        guard !a.isEmpty, b["TaskDuration"] != nil else { return nil }
        func ms(_ k: String) -> Int { Int((((b[k] ?? 0) - (a[k] ?? 0)) * 1000).rounded()) }
        func n(_ k: String) -> Int { Int((b[k] ?? 0) - (a[k] ?? 0)) }
        var s = "Main thread (Chromium's counts while it watched): busy \(ms("TaskDuration")) ms, of which script \(ms("ScriptDuration")) ms, "
            + "layout \(ms("LayoutDuration")) ms (\(n("LayoutCount")) layouts), style \(ms("RecalcStyleDuration")) ms (\(n("RecalcStyleCount")) recalculations)."
        if let used = b["JSHeapUsedSize"], let total = b["JSHeapTotalSize"] {
            s += " Script memory: \(PageNetwork.size(Int(used))) used of \(PageNetwork.size(Int(total)))."
        }
        return s
    }
}

/// A reply already made (an error), carried out of the window thread's part of a call.
struct PageReply: Error {
    let data: Data
    init(_ data: Data) { self.data = data }
    static func reply(_ text: String, error: Bool) -> PageReply { PageReply(ProjectTools.reply(text, error: error)) }
}
