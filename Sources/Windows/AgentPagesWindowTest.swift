import Foundation
import WinSDK

/// The window test's agent page steps (WindowSelfTest runs them as its "pages" section, after Web Pages' own): the page
/// tools driving a real page from a server the test runs on 127.0.0.1, as an agent in the test's tab would through
/// Solanum's pipe. open_page opens it in a background tab of its own; page_console shows its log (and its frame's,
/// labelled); page_network lists a fetch; a real hover turns on its :hover style; a real drag moves an element; a real
/// click and key are trusted, and the page never takes the keyboard; page_screenshot, page_perf and close_tab work; a card
/// drawn over a page cuts a hole in it. Without WebView2's runtime, nothing (Web Pages' own steps say so).
func agentPagesWindowTest(window: TerminalWindow, pane: TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("pages: " + name, action, done)) }
    guard WebPagesView.runtimeVersion != nil else { return steps }

    let html = """
        <!doctype html><html><head><title>Agent page test</title><style>
        body { font-family: Segoe UI, sans-serif; margin: 24px; background: #fdf6e3; color: #222 }
        #hov { width: 140px; height: 40px; background: rgb(200, 0, 0); color: white }
        #hov:hover { background: rgb(0, 128, 0) }
        #box { position: absolute; left: 20px; top: 260px; width: 60px; height: 60px; background: #36c; touch-action: none }
        </style></head><body>
        <h1>Agent page test</h1>
        <div id="hov">Hover me</div>
        <p><button id="fetch" onclick="fetch('/api/data').then(r => r.text()).then(t => { document.getElementById('got').textContent = t })">Fetch</button>
        <span id="got"></span></p>
        <p><button id="count">Count</button> <span id="n">0</span> <span id="trusted"></span> <input id="field"></p>
        <iframe src="/frame" width="240" height="40"></iframe>
        <div id="box"></div>
        <script>
        console.log('hello from the page', { a: 1 });
        document.getElementById('count').addEventListener('click', e => {
          const n = document.getElementById('n'); n.textContent = +n.textContent + 1;
          document.getElementById('trusted').textContent = e.isTrusted ? 'trusted' : 'untrusted';
        });
        window.keys = [];
        document.addEventListener('keydown', e => window.keys.push(e.key + (e.isTrusted ? '!' : '')));
        const box = document.getElementById('box'); let drag = null;
        box.addEventListener('pointerdown', e => { drag = { dx: e.clientX - box.offsetLeft }; box.setPointerCapture(e.pointerId); });
        box.addEventListener('pointermove', e => { if (drag) box.style.left = (e.clientX - drag.dx) + 'px'; });
        box.addEventListener('pointerup', () => { drag = null; });
        </script></body></html>
        """
    let server = WebPagesTestServer(replies: [
        "/": .init(type: "text/html; charset=utf-8", body: html),
        "/frame": .init(type: "text/html; charset=utf-8", body: "<!doctype html><body>frame<script>console.warn('from the frame')</script></body>"),
        "/api/data": .init(type: "application/json", body: #"{"ok":true,"from":"solanum"}"#),
    ])

    // Each tool is called as the pipe would call it, off the window's thread; its answer comes back here.
    var reply: (text: String, failed: Bool)?
    func call(_ tool: String, _ args: [String: Any] = [:]) {
        reply = nil
        Projects.call(tool, args, for: pane) { text, failed in
            reply = (text, failed)
            print("    \(tool)\(failed ? " (failed)" : ""): " + text.prefix(900).replacingOccurrences(of: "\n", with: "\n      "))
        }
    }
    func answered(_ wants: String...) -> Bool {
        guard let r = reply else { return false }
        return !r.failed && wants.allSatisfy { r.text.contains($0) }
    }
    var tabID = ""
    var pageTab: TerminalPane? { ProjectBook.openers.first { $0.pane == pane.paneID && $0.id == tabID }?.tab }
    var panel: WebPagesPanel? { pageTab.flatMap(Projects.webPanel) }
    /// The page doesn't have the keyboard: the window does (or nothing of Solanum's).
    func keyboardKept() -> Bool {
        guard let f = GetFocus() else { return true }
        return f == window.hwnd || !IsChild(window.hwnd, f)
    }

    step("a server to load from", done: { server != nil })
    step("open_page opens it in a tab of its own, in the background", { call("open_page", ["url": server?.url ?? ""]) }, done: {
        guard answered("Opened", "in the background", "Agent page test"), let r = reply,
              let m = r.text.range(of: #"tab-\d+"#, options: .regularExpression) else { return false }
        tabID = String(r.text[m])
        return window.activePane === pane && pageTab != nil && pageTab?.showsTerminal == false && panel?.agentUse?.id == tabID
    })
    step("listed under its agent", done: { pageTab.flatMap(Projects.opener) === pane && pageTab.map(Projects.title) == "Agent page test" })
    step("page_read reads it", { call("page_read") }, done: { answered("Agent page test", "Hover me") })
    step("page_read's outline has selectors", { call("page_read", ["mode": "outline"]) }, done: { answered("button \"Fetch\"", "(#fetch)") })
    step("page_console shows its log, and its frame's, labelled", { call("page_console") }, done: {
        answered("[log] hello from the page", "[warn] from the frame", "(frame http://127.0.0.1:")
    })
    step("page_act clicks (the page's own events), which fetches", { call("page_act", ["action": "click", "selector": "#fetch"]) }, done: { answered("Clicked button") })
    step("page_network lists the fetch, with its status", { call("page_network") }, done: { answered("GET 200 fetch", "/api/data") })
    step("page_network shows it in full", { call("page_network", ["id": 2, "all": true]) }, done: {
        answered("/api/data", "Response headers", "application/json") || answered("Status: 200")
    })
    step("bodies kept from now on", { call("page_network", ["bodies": true]) }, done: { answered("Bodies are kept") })
    step("(fetch again)", { call("page_act", ["action": "click", "selector": "#fetch"]) }, done: { answered("Clicked") })
    step("with its body", { call("page_network", ["filter": "/api/"]) }, done: {
        guard answered("/api/data"), let r = reply, let m = r.text.range(of: #"#(\d+) .*GET 200 fetch"#, options: .regularExpression) else { return false }
        let n = Int(r.text[m].dropFirst().prefix { $0.isNumber }) ?? 0
        call("page_network", ["id": n])
        return true
    })
    step("(its body)", done: { answered(#"{"ok":true,"from":"solanum"}"#) })
    step("a real hover turns its :hover style on", { call("page_act", ["action": "hover", "selector": "#hov"]) }, done: { answered("Its :hover styles apply now") })
    step("(the style it has)", { call("page_eval", ["script": "getComputedStyle(document.getElementById('hov')).backgroundColor"]) },
         done: { answered("rgb(0, 128, 0)") })
    step("a real drag moves an element", { call("page_act", ["action": "drag", "selector": "#box", "dx": 120, "dy": 0]) }, done: { answered("Dragged", "12 moves") })
    step("(where it is now)", { call("page_eval", ["script": "document.getElementById('box').offsetLeft"]) }, done: {
        guard let r = reply, !r.failed, let x = Int(r.text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return x >= 120 && x <= 160
    })
    step("a real click is trusted", { call("page_act", ["action": "click", "selector": "#count", "real": true]) }, done: { answered("Clicked", "trusted") })
    step("(its handler saw it trusted)", { call("page_eval", ["script": "document.getElementById('trusted').textContent + ' ' + document.getElementById('n').textContent"]) },
         done: { answered("trusted 1") && !answered("untrusted") })
    step("a real key is trusted", { call("page_act", ["action": "press", "key": "a", "selector": "#field", "real": true]) }, done: { answered("Pressed a") })
    step("(its handler saw it)", { call("page_eval", ["script": "window.keys.join(',')"]) }, done: { answered("a!") })
    step("the page never took the keyboard", done: { keyboardKept() })
    step("page_act fills, then waits", {
        call("page_act", ["steps": [["action": "fill", "selector": "#field", "value": "typed"], ["action": "wait", "text": "Agent page test"]] as [[String: Any]]])
    }, done: { answered("Filled input", "showed after") })
    step("page_screenshot pictures it", { call("page_screenshot") }, done: {
        guard answered("Pictured what shows of the page"), let r = reply, let m = r.text.range(of: #"in (.+\.png):"#, options: .regularExpression) else { return false }
        let path = String(r.text[m].dropFirst(3).dropLast())
        if let dir = snapshots { try? FileManager.default.copyItem(atPath: path, toPath: dir + "\\agent-page.png") }
        return (Projects.pngSize(path)?.width ?? 0) > 100
    })
    step("and one element of it", { call("page_screenshot", ["selector": "#hov"]) }, done: { answered("Pictured #hov") })
    step("and all of it", { call("page_screenshot", ["full_page": true]) }, done: { answered("Pictured the whole page") })
    step("page_perf watches it", { call("page_perf", ["seconds": 1, "actions": [["action": "click", "selector": "#count", "real": true] as [String: Any]]]) },
         done: { answered("Watched it for", "Frames:", "Main thread") })
    step("still without the keyboard", done: { keyboardKept() })

    // A card the window draws over a page (the agents pill, say) shows through it: a hole in the page's window.
    var hole: UIRect?
    step("a card over the page leaves a hole in it", {
        if let t = pageTab, let i = window.panes.firstIndex(where: { $0 === t }) { window.selectTab(i) }
    }, done: {
        guard let p = panel, p.webShown, let area = p.webArea, let host = p.agentWeb?.hostForTest else {
            window.invalidateForWebPages()
            return false
        }
        let r = hole ?? UIRect(x: area.x + 20, y: area.y + 20, width: 90, height: 30)
        hole = r
        WebPagesPanel.cardForTest = (r, 0)
        window.invalidateForWebPages()
        let region = CreateRectRgn(0, 0, 0, 0)
        defer { DeleteObject(region) }
        guard GetWindowRgn(host, region) != 0 else { return false }
        let inHole = PtInRegion(region, Int32(r.x - area.x + 10), Int32(r.y - area.y + 10))
        let beside = PtInRegion(region, Int32(r.maxX - area.x + 40), Int32(r.y - area.y + 10))
        return !inHole && beside
    })
    step("and none once it's gone", { WebPagesPanel.cardForTest = nil }, done: {
        window.invalidateForWebPages()
        guard let host = panel?.agentWeb?.hostForTest else { return false }
        let region = CreateRectRgn(0, 0, 0, 0)
        defer { DeleteObject(region) }
        return GetWindowRgn(host, region) == 0
    })
    step("(back to the test's tab)", {
        if let i = window.panes.firstIndex(where: { $0 === pane }) { window.selectTab(i) }
    }, done: { window.activePane === pane && keyboardKept() })

    step("another agent's page isn't this one's", { call("page_read", ["tab": "tab-9999"]) }, done: { reply?.failed == true })
    weak var closing: TerminalPane?
    step("close_tab closes it", {
        closing = pageTab
        call("close_tab", ["tab": tabID])
    }, done: { answered("Closed") && !window.panes.contains { $0 === closing } })
    step("(the server stops)", { server?.stop() }, done: { true })
    return steps
}
