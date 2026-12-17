import Foundation

extension CoreSelfTest {
    /// The page tools' pure parts (PageTools.swift): addresses agents ask for, page_act's arguments, the console buffer.
    static func pageTools(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        func ok(_ s: String, base: String? = nil) -> String? {
            if case .success(let u) = PageTools.address(s, base: base.flatMap(URL.init(string:))) { return u.absoluteString }
            return nil
        }
        func why(_ s: String) -> String { if case .failure(let p) = PageTools.address(s) { return p.message }; return "" }

        // Addresses: the user's own rules, with the address bar's defaults.
        check("page tools: an address without a scheme", ok("localhost:3000/login") == "http://localhost:3000/login" && ok("127.0.0.1:41010") == "http://127.0.0.1:41010"
              && ok("example.com/docs") == "https://example.com/docs" && ok("nas.local") == "http://nas.local", String(describing: ok("localhost:3000/login")))
        check("page tools: plain http only to the local network", ok("http://192.168.1.4:8080/") != nil && ok("http://example.com") == nil
              && why("http://example.com").hasPrefix("Plain http://") && why("http://example.com").contains("Agents get the same rule"), why("http://example.com"))
        check("page tools: what can't be opened", ok("ftp://x.local") == nil && ok("file:///etc/passwd") == nil && ok("javascript:alert(1)") == nil
              && why("").contains("site") && ok("  ") == nil, why("file:///etc/passwd"))
        check("page tools: relative to the page", ok("/two.html", base: "http://127.0.0.1:41010/a/b") == "http://127.0.0.1:41010/two.html"
              && ok("../c", base: "http://127.0.0.1:41010/a/b") == "http://127.0.0.1:41010/c" && ok("?q=1", base: "https://example.com/p") == "https://example.com/p?q=1"
              && ok("/two.html") == nil, String(describing: ok("../c", base: "http://127.0.0.1:41010/a/b")))
        check("page tools: a relative address stays to the page's rules", ok("//example.com/x", base: "http://127.0.0.1/") == nil)
        func at(_ t: String?, _ u: String) -> (title: String?, url: URL?) { (t, URL(string: u)) }
        let names = PageTools.names([at("Shop", "http://localhost:3000/"), at("", "http://127.0.0.1:8793/focus.html"), at("Docs", "http://localhost:3000/a"), at(" Docs ", "http://localhost:3000/b"),
                                     at(nil, "http://127.0.0.1:8793/x/focus.html"), at(nil, "http://localhost:3000/")])
        check("page tools: an agent's pages named", names == ["Shop", "127.0.0.1:8793/focus.html", "Docs · localhost:3000/a", "Docs · localhost:3000/b", "127.0.0.1:8793/focus.html (2)", "localhost:3000"], "\(names)")
        func fit(_ room: Double, _ current: Int?) -> [Int] { PageTools.fitting([100, 100, 100, 100], gap: 10, more: 50, room: room, current: current) }
        check("page tools: which of an agent's pages fit", fit(430, 0) == [0, 1, 2, 3] && fit(429, 0) == [0, 1, 2] && fit(429, 3) == [0, 1, 3] && fit(300, 2) == [0, 2] && fit(40, 1) == [1] && fit(40, nil) == [],
              "\(fit(429, 0)) \(fit(429, 3)) \(fit(300, 2)) \(fit(40, 1))")
        check("page tools: the same page", PageTools.samePage(URL(string: "http://localhost:3000/"), URL(string: "http://localhost:3000#top"))
              && PageTools.samePage(URL(string: "http://LOCALHOST:3000/a/"), URL(string: "http://localhost:3000/a"))
              && !PageTools.samePage(URL(string: "http://localhost:3000/a"), URL(string: "http://localhost:3000/b")) && !PageTools.samePage(nil, nil))

        // page_act's arguments.
        func one(_ d: [String: Any]) -> PageTools.Action? { if case .success(let a) = PageTools.parseAction(d) { return a }; return nil }
        func err(_ d: [String: Any]) -> String { if case .failure(let p) = PageTools.parseActions(d) { return p.message }; return "" }
        check("page tools: click by selector or text", one(["action": "click", "selector": "#save"]) == .click(.init(selector: "#save", text: nil))
              && one(["action": "Click", "text": "Sign in"]) == .click(.init(selector: nil, text: "Sign in")) && err(["action": "click"]).contains("selector"))
        check("page tools: fill", one(["action": "fill", "selector": "#q", "value": "x", "submit": true]) == .fill(.init(selector: "#q", text: nil), value: "x", submit: true)
              && one(["action": "fill", "selector": "#q", "value": ""]) == .fill(.init(selector: "#q", text: nil), value: "", submit: false)
              && one(["action": "type", "text": "Email", "value": "a@b.c"]) != nil && err(["action": "fill", "selector": "#q"]).contains("value"))
        check("page tools: press, scroll, select, hover", one(["action": "press", "key": "Enter"]) == .press(key: "Enter", target: .init())
              && err(["action": "press"]).contains("key") && one(["action": "scroll", "value": "bottom"]) == .scroll(.init(), to: "bottom", by: nil)
              && one(["action": "scroll", "by": -200]) == .scroll(.init(), to: nil, by: -200) && err(["action": "scroll", "value": "middle"]).contains("top or bottom")
              && one(["action": "select", "selector": "#c", "value": "Blue"]) == .select(.init(selector: "#c", text: nil), option: "Blue")
              && err(["action": "select", "selector": "#c"]).contains("value") && one(["action": "hover", "text": "Menu"]) == .hover(.init(selector: nil, text: "Menu")))
        check("page tools: navigate and wait", one(["action": "navigate", "url": "back"]) == .navigate("back") && err(["action": "navigate"]).contains("url")
              && one(["action": "wait"]) == .wait(.load, timeout: 10) && one(["action": "wait", "selector": "#x", "timeout_seconds": 500]) == .wait(.target(.init(selector: "#x", text: nil), gone: false), timeout: 60)
              && one(["action": "wait", "text": "Saved", "gone": true, "timeout_seconds": 0]) == .wait(.target(.init(selector: nil, text: "Saved"), gone: true), timeout: 0.1)
              && err(["action": "wait", "gone": true]).contains("gone needs"))
        check("page tools: what isn't an action", err([:]).hasPrefix("Say which action") && err(["action": "dance"]).hasPrefix("There's no action dance")
              && err(["action": "click", "selector": "   "]).contains("selector"))
        if case .success(let steps) = PageTools.parseActions(["steps": [["action": "fill", "selector": "#a", "value": "1"], ["action": "click", "text": "Go"]]]) {
            check("page tools: steps", steps.map(\.name) == ["fill", "click"])
        } else { check("page tools: steps", false) }
        check("page tools: bad steps say which", err(["steps": [["action": "click", "text": "Go"], ["action": "fill"]]]).hasPrefix("Step 2: ")
              && err(["steps": []]).contains("list") && err(["steps": [["steps": []]]]).contains("can't hold steps") && err(["steps": ["click"]]).hasPrefix("Step 1"))
        check("page tools: keys", PageTools.key("enter") == ("Enter", "Enter") && PageTools.key("a") == ("a", "KeyA") && PageTools.key("7") == ("7", "Digit7")
              && PageTools.key("down") == ("ArrowDown", "ArrowDown") && PageTools.key("space") == (" ", "Space") && PageTools.key("F5") == ("F5", "F5"))

        // The console's buffer.
        var c = PageConsole(capacity: 3)
        let t0 = Date(timeIntervalSince1970: 1000)
        c.add(level: "log", text: "one", time: t0)
        c.add(level: "error", text: "two", source: "app.js:3:1", time: t0.addingTimeInterval(1.5))
        var r = c.read()
        check("page tools: console, what's new", r.entries.map(\.text) == ["one", "two"] && r.missed == 0 && c.unread == 0)
        check("page tools: console lines", PageConsole.format(r.entries, since: t0) == "   0.0s [log] one\n   1.5s [error] two  (app.js:3:1)", PageConsole.format(r.entries, since: t0))
        check("page tools: console, nothing new since", c.read().entries.isEmpty)
        for i in 3...6 { c.add(level: i == 5 ? "warn" : "weird", text: "m\(i)") }
        r = c.read()
        check("page tools: console keeps the latest, says how many were missed", r.entries.map(\.text) == ["m4", "m5", "m6"] && r.missed == 1 && r.entries.first?.level == "log",
              "\(r.entries.map(\.text)) missed \(r.missed)")
        check("page tools: console, all of it, by level", c.read(all: true, levels: ["warn"]).entries.map(\.text) == ["m5"] && c.read(all: true).entries.count == 3)
        c.add(level: "log", text: String(repeating: "x", count: PageConsole.maxText + 10))
        check("page tools: console cuts long messages", c.read().entries.last.map { $0.text.hasPrefix(String(repeating: "x", count: 10)) && $0.text.hasSuffix("(10 more characters)") } == true)

        // Long replies.
        let long = (1...3000).map { "line \($0)" }.joined(separator: "\n")
        let cut = PageTools.capped(long, limit: 1000, more: "Use file.")
        check("page tools: a long reply is cut at a line", cut.count < 1100 && cut.hasSuffix("Use file.") && cut.contains("\n… ") && PageTools.capped("short", more: "x") == "short")

        // Real input, drags and keys with modifiers.
        check("page tools: real click and press, hover real by default", one(["action": "click", "selector": "#a", "real": true]) == .click(.init(selector: "#a", text: nil), real: true)
              && one(["action": "press", "key": "k", "real": true]) == .press(key: "k", target: .init(), real: true)
              && one(["action": "hover", "selector": "#m"]) == .hover(.init(selector: "#m", text: nil), real: true)
              && one(["action": "hover", "selector": "#m", "real": false]) == .hover(.init(selector: "#m", text: nil), real: false))
        check("page tools: drag", one(["action": "drag", "selector": "#card", "to": "#done"]) == .drag(.init(selector: "#card", text: nil), to: .init(selector: "#done", text: nil), by: nil, moves: 12)
              && one(["action": "drag", "text": "Slider", "dx": 120, "moves": 500]) == .drag(.init(selector: nil, text: "Slider"), to: .init(), by: .init(dx: 120, dy: 0), moves: 100)
              && err(["action": "drag", "selector": "#a"]).contains("where to") && err(["action": "drag", "to": "#b"]).contains("needs what to drag")
              && err(["action": "drag", "selector": "#a", "to": "#b", "dy": 3]).contains("not both"))
        check("page tools: keys with modifiers", PageTools.chord("Cmd+K") == (["meta"], "K") && PageTools.chord("shift+ctrl+p") == (["ctrl", "shift"], "p")
              && PageTools.chord("Enter") == ([], "Enter") && PageTools.chord("Cmd++") == (["meta"], "+") && PageTools.chord("Hyper+K") == ([], "Hyper+K")
              && PageTools.chord("+") == ([], "+"), "\(PageTools.chord("shift+ctrl+p"))")

        // page_perf.
        check("page tools: perf seconds", PageTools.perfSeconds(nil) == 3 && PageTools.perfSeconds(60) == 10 && PageTools.perfSeconds(0) == 0.5 && PageTools.perfSeconds(4.5) == 4.5)
        let fs = PageTools.frameStats([16.7, 16.6, 16.7, 60, 16.7, 40, 16.6, 16.7, 16.7, 16.7])
        check("page tools: frame stats", fs.map { $0.frames == 10 && abs($0.fps - 10 / 0.2344 ) < 0.5 && $0.worst == 60 && $0.over50 == 1 && $0.over33 == 2 && $0.median == 16.7 } == true
              && PageTools.frameStats([]) == nil, String(describing: fs))

        // page_network's buffer.
        var n = PageNetwork(capacity: 3)
        func req(_ url: String, _ status: Int?, body: String? = nil, error: String = "") -> PageNetwork.Entry {
            var e = PageNetwork.Entry()
            e.url = url; e.status = status; e.responseBody = body; e.error = error; e.time = t0; e.ms = 12; e.size = 2048
            e.requestHeaders = [["X-Test", "1"]]; e.responseHeaders = [["Content-Type", "application/json"]]
            return e
        }
        n.add(req("http://h/api/a", 200)); n.add(req("http://h/api/b", 500)); n.add(req("http://h/img.png", nil, error: "offline"))
        var nr = n.read()
        check("page tools: network, what's new", nr.entries.map(\.seq) == [1, 2, 3] && nr.missed == 0 && n.read().entries.isEmpty)
        check("page tools: network lines", PageNetwork.format([nr.entries[0]], since: t0) == "#1       0.0s GET 200 fetch 12 ms 2.0 KB  http://h/api/a"
              && PageNetwork.format([nr.entries[2]], since: t0).hasSuffix("http://h/img.png  failed: offline"), PageNetwork.format([nr.entries[0]], since: t0))
        check("page tools: network, failed and filtered", n.read(all: true, failedOnly: true).entries.map(\.seq) == [2, 3]
              && n.read(all: true, filter: "API").entries.map(\.seq) == [1, 2])
        n.add(req("http://h/api/c", 204))
        nr = n.read()
        check("page tools: network keeps the latest 500 (here 3), says how many were missed", nr.entries.map(\.seq) == [4] && n.read(all: true).entries.map(\.seq) == [2, 3, 4]
              && n.entry(1) == nil && n.entry(4)?.url == "http://h/api/c")
        let d = PageNetwork.detail(n.entry(2)!, since: t0)
        check("page tools: network detail", d.hasPrefix("#2 GET http://h/api/b\nStatus: 500") && d.contains("X-Test: 1") && d.contains("Content-Type: application/json"), d)

        var b = PageNetwork()
        let big = String(repeating: "é", count: PageNetwork.bodyLimit)   // two bytes each
        b.add(req("http://h/big", 200, body: big))
        let kept = b.entry(1)!
        check("page tools: a body is cut to 64 KB", kept.responseBody!.utf8.count <= PageNetwork.bodyLimit && kept.responseBody!.utf8.count > PageNetwork.bodyLimit - 4
              && kept.responseLength == big.count && PageNetwork.detail(kept, since: t0).contains("(the first 64.0 KB of 65536 characters)"))
        for i in 2...40 { b.add(req("http://h/\(i)", 200, body: String(repeating: "x", count: 60_000))) }
        let withBodies = b.read(all: true).entries.filter { $0.responseBody != nil }
        check("page tools: bodies kept to 2 MB a page, the newest", b.bodyBytes <= PageNetwork.pageBodyLimit && withBodies.last?.seq == 40
              && b.entry(1)?.bodyDropped == true && b.entry(1)?.responseBody == nil && PageNetwork.detail(b.entry(1)!, since: t0).contains("were let go"), "\(b.bodyBytes)")
        var h = PageNetwork.Entry()
        h.responseHeaders = (0..<150).map { ["h\($0)", String(repeating: "v", count: 5000)] }
        var hb = PageNetwork()
        hb.add(h)
        check("page tools: headers capped", hb.entry(1)!.responseHeaders.count == PageNetwork.maxHeaders && hb.entry(1)!.responseHeaders[0][1].count == PageNetwork.maxHeaderValue + 1)
    }
}
