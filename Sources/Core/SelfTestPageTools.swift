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
    }
}
