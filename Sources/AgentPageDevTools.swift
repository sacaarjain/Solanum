import AppKit
import WebKit

// What a browser's developer tools give, for an agent's own pages (AgentPages.swift has the rest): page_network (the
// requests a page made, with status, time, headers and, asked for, bodies), page_perf (frames, slow interactions,
// loading), and real input for page_act (the system's mouse and key events, sent to the page's view: :hover styles,
// trusted events, drags). Nothing here runs for a page until an agent asks.
//
// Real input goes straight to the web view (NSResponder's mouseDown(with:) and so on), never through the window
// server: the user's pointer doesn't move and nothing outside the page sees it, and it works in a tab in the
// background (parked out of sight, AgentPages.layOut). It never takes the keyboard (PageWebView refuses).

extension Projects {
    // MARK: page_network

    static func pageNetwork(_ req: ProjectTools.Request) -> Data {
        let r: AgentPageRef
        switch resolvePage(req) { case .failure(let d): return d.data; case .success(let x): r = x }
        var said: [String] = []
        if let on = req.args["bodies"] as? Bool {
            let was = onMain { r.page.agentBodies }
            onMain { r.page.setAgentBodies(on) }
            if on != was {
                said.append(on ? "Bodies are kept for this page from now on (each cut to 64 KB, the newest 2 MB in all); requests before now have none."
                               : "Bodies are no longer kept for this page; those kept so far stay.")
            }
        }
        if let raw = req.args["id"] {
            let n = (raw as? NSNumber)?.intValue ?? Int(String(describing: raw).trimmingCharacters(in: CharacterSet(charactersIn: "# ")))
            guard let n else { return ProjectTools.reply("id is a request's number from page_network's list (12, or #12).", error: true) }
            guard let got = onMain({ r.page.networkEntry(n) }) else { return ProjectTools.reply("This page's network isn't caught.", error: true) }
            guard let e = got.entry else { return ProjectTools.reply("There's no request #\(n) kept for this page (only the last 500 are).", error: true) }
            var text = PageNetwork.detail(e, since: got.start)
            if e.responseBody == nil && !e.bodyDropped && ["fetch", "xhr"].contains(e.kind) && !(onMain { r.page.agentBodies }) {
                text += "\n\n(No bodies: page_network with bodies: true keeps them for requests from then on.)"
            }
            if req.args["file"] as? Bool ?? false {
                let path = (pagesDir() as NSString).appendingPathComponent("\(r.id)-request-\(n).txt")
                do { try text.write(toFile: path, atomically: true, encoding: .utf8) } catch {
                    return ProjectTools.reply("Couldn't write \(path): \(error.localizedDescription)", error: true)
                }
                return ProjectTools.reply((said + ["Saved request #\(n) in full (\(text.count) characters) to \(path)."]).joined(separator: "\n"))
            }
            return ProjectTools.reply((said + [PageTools.capped(text, more: "page_network with id and file: true saves all of it.")]).joined(separator: "\n"))
        }

        // What the page has yet to send (it sends in batches), and a moment for it to arrive.
        _ = runJS(r.web, "if (window.__solanumPage && window.__solanumPage.flush) window.__solanumPage.flush(); return true;", timeout: 3)
        pause(0.15)
        let all = req.args["all"] as? Bool ?? false
        let failedOnly = req.args["failed_only"] as? Bool ?? false
        let filter = (req.args["filter"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let got = onMain({ r.page.readNetwork(all: all, filter: filter, failedOnly: failedOnly) }) else {
            return ProjectTools.reply("This page's network isn't caught.", error: true)
        }
        var text = status(r) + "\n" + said.map { $0 + "\n" }.joined()
        let n = got.entries.count
        let which = (failedOnly ? "failed " : "") + (n == 1 ? "request" : "requests") + (filter.map { $0.isEmpty ? "" : " to addresses with \"\($0)\"" } ?? "")
        if got.entries.isEmpty {
            text += "No \(which) " + (all ? "since it opened." : "new since you last read.")
        } else {
            text += "\(n) \(which) \(all ? "kept since it opened" : "new since you last read") (#number for id; seconds since it opened):\n"
                + PageTools.capped(PageNetwork.format(got.entries, since: got.start), more: "Give filter or failed_only to narrow it.")
        }
        if got.missed > 0 { text += "\n(\(got.missed) older ones were dropped: only the last 500 are kept.)" }

        // The page's other loads (images, scripts, styles, fonts), from its resource timing: no status is told there.
        if !failedOnly {
            let js = """
                const f = __a.filter;
                const list = performance.getEntriesByType('resource').filter(e => e.initiatorType !== 'fetch' && e.initiatorType !== 'xmlhttprequest' && e.initiatorType !== 'beacon'
                  && (!f || e.name.toLowerCase().includes(f)));
                return { count: list.length, rows: list.slice(-150).map(e => [Math.round(e.startTime), e.initiatorType, Math.round(e.duration), e.transferSize || e.encodedBodySize || 0, e.name]) };
                """
            if case .value(let v, _) = runJS(r.web, js, args: ["filter": filter ?? NSNull()], timeout: 5), let d = v as? [String: Any],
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
        }
        if !(onMain { r.page.agentBodies }) { text += "\nBodies aren't kept: bodies: true keeps them from now on; id shows one request in full." }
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
        if let p = onMain({ r.page.agentProblem }) { return ProjectTools.reply("The page isn't showing. " + p, error: true) }
        let seconds = PageTools.perfSeconds(req.args["seconds"])
        // Started now, and gone by itself a little after (the frames stop asking, the observer's let go).
        let start = """
            if (window.__solanumPerf && !window.__solanumPerf.stop) window.__solanumPerf.stop = true;
            const P = window.__solanumPerf = { gaps: [], events: [], t0: performance.now(), stop: false, last: 0 };
            const max = __a.max;
            const frame = t => { if (P.last) P.gaps.push(t - P.last); P.last = t; if (!P.stop && t - P.t0 < max) requestAnimationFrame(frame); };
            requestAnimationFrame(frame);
            try {
              P.po = new PerformanceObserver(l => { for (const e of l.getEntries()) if (P.events.length < 300) P.events.push(e); });
              P.po.observe({ type: 'event', durationThreshold: 16 });
              setTimeout(() => P.po && P.po.disconnect(), max);
            } catch (e) {}
            return true;
            """
        switch runJS(r.web, start, args: ["max": (seconds + 70) * 1000]) {
        case .error(let e): return ProjectTools.reply("Couldn't start watching: \(e)", error: true)
        case .timedOut: return ProjectTools.reply("The page didn't answer.", error: true)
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

        let stop = """
            const P = window.__solanumPerf;
            const out = { kept: !!P };
            if (P) {
              P.stop = true; if (P.po) P.po.disconnect();
              out.gaps = P.gaps;
              out.events = P.events.map(e => ({ name: e.name, ms: Math.round(e.duration), work: Math.round(e.processingEnd - e.processingStart),
                wait: Math.round(e.processingStart - e.startTime), at: Math.round(e.startTime - P.t0), what: e.target && e.target.nodeType === 1 ? __S.describe(e.target) : '' }));
              delete window.__solanumPerf;
            }
            const lcp = await new Promise(res => {
              try { const o = new PerformanceObserver(l => { const x = l.getEntries(); o.disconnect(); res(x[x.length - 1] || null); }); o.observe({ type: 'largest-contentful-paint', buffered: true }); setTimeout(() => res(null), 150); }
              catch (e) { res(null); }
            });
            if (lcp) out.lcp = { ms: Math.round(lcp.startTime), what: lcp.element ? __S.describe(lcp.element) : (lcp.url || ''), size: lcp.size };
            out.paint = performance.getEntriesByType('paint').map(p => [p.name, Math.round(p.startTime)]);
            const n = performance.getEntriesByType('navigation')[0];
            if (n) out.nav = { type: n.type, ttfb: Math.round(n.responseStart - n.startTime), dcl: Math.round(n.domContentLoadedEventEnd - n.startTime),
              load: Math.round(n.loadEventEnd - n.startTime), bytes: n.transferSize || 0 };
            const res = performance.getEntriesByType('resource');
            out.resources = res.length;
            out.bytes = res.reduce((a, e) => a + (e.transferSize || 0), 0);
            out.slowest = res.slice().sort((a, b) => b.duration - a.duration).slice(0, 8).map(e => [Math.round(e.duration), e.initiatorType, e.transferSize || e.encodedBodySize || 0, e.name]);
            return out;
            """
        let got: [String: Any]
        switch runJS(r.web, stop, timeout: 10) {
        case .error(let e): return ProjectTools.reply("Couldn't read what it saw: \(e)", error: true)
        case .timedOut: return ProjectTools.reply("The page didn't answer when it was time to read what it saw.", error: true)
        case .value(let v, _): got = v as? [String: Any] ?? [:]
        }
        return ProjectTools.reply(status(r) + "\n" + perfReport(got, watched: watched, did: did))
    }

    static func perfReport(_ got: [String: Any], watched: Double, did: [String]) -> String {
        func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
        var lines: [String] = [String(format: "Watched it for %.1f seconds", watched) + (did.isEmpty ? "." : ", doing:")]
        lines += did.map { "  " + $0 }
        if got["kept"] as? Bool != true {
            lines.append("A new page loaded meanwhile, so the frames and interactions weren't kept; what follows is the new page's loading.")
        } else if let f = PageTools.frameStats((got["gaps"] as? [Any] ?? []).map(num)) {
            lines.append(String(format: "Frames: %d (%.0f a second); between frames: median %.1f ms, 95%% within %.1f ms, worst %.0f ms; %d over 50 ms (a stutter you'd see), %d over 33 ms (a dropped frame at 60 Hz).",
                                f.frames, f.fps, f.median, f.p95, f.worst, f.over50, f.over33))
        } else {
            lines.append("Frames: none drawn (the page wasn't asked to draw).")
        }
        if got["kept"] as? Bool == true {
            let events = got["events"] as? [[String: Any]] ?? []
            if events.isEmpty {
                lines.append("Interactions over 16 ms: none. (Event Timing counts only real input: page_act's real: true, or hover.)")
            } else {
                // One line per interaction (its events end on the same frame): the one whose handlers took longest.
                var byEnd: [Int: [String: Any]] = [:]
                for e in events {
                    let end = Int(num(e["at"]) + num(e["ms"]))
                    if let have = byEnd[end], num(have["work"]) >= num(e["work"]) { continue }
                    byEnd[end] = e
                }
                let top = byEnd.values.sorted { num($0["ms"]) > num($1["ms"]) }.prefix(10)
                lines.append("Interactions over 16 ms (Event Timing; from input to the next frame), slowest first:")
                for e in top {
                    lines.append(String(format: "  %@ at %.1fs: %.0f ms (handlers %.0f ms, waited %.0f ms)", e["name"] as? String ?? "?", num(e["at"]) / 1000,
                                        num(e["ms"]), num(e["work"]), num(e["wait"])) + ((e["what"] as? String).map { $0.isEmpty ? "" : " on " + $0 } ?? ""))
                }
            }
        }
        var load: [String] = []
        if let n = got["nav"] as? [String: Any] {
            load.append("first byte \(Int(num(n["ttfb"]))) ms")
            for p in got["paint"] as? [[Any]] ?? [] where p.count == 2 {
                load.append("\((p[0] as? String) == "first-contentful-paint" ? "first contentful paint" : "first paint") \(Int(num(p[1]))) ms")
            }
            if let l = got["lcp"] as? [String: Any] {
                load.append("largest contentful paint \(Int(num(l["ms"]))) ms" + ((l["what"] as? String).map { $0.isEmpty ? "" : " (\($0))" } ?? ""))
            }
            load.append("DOM ready \(Int(num(n["dcl"]))) ms")
            if num(n["load"]) > 0 { load.append("loaded \(Int(num(n["load"]))) ms") }
            lines.append("Loading (\(n["type"] as? String ?? "navigate")): " + load.joined(separator: ", ") + "; "
                         + "\(Int(num(got["resources"]))) other loads, \(PageNetwork.size(Int(num(n["bytes"]) + num(got["bytes"])))) over the network.")
        }
        let slow = got["slowest"] as? [[Any]] ?? []
        if !slow.isEmpty {
            lines.append("Slowest loads:")
            for s in slow where s.count == 4 {
                let size = Int(num(s[2]))
                lines.append("  \(Int(num(s[0]))) ms \(s[1])" + (size > 0 ? " " + PageNetwork.size(size) : "") + "  \(s[3])")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Real input

    /// Where `el` is (found by `t`, scrolled into view): the page's point at its middle, in the web view's window, what
    /// it is, and what's on top of it there if anything is. A failure says why.
    private static func locate(_ t: PageTools.Target, kind: String, on r: AgentPageRef) -> Result<(point: NSPoint, what: String, over: String?, info: [String: Any]), ProjectTools.ProjectError> {
        if let p = onMain({ r.page.agentProblem }) { return .failure(.init("The page isn't showing. " + p)) }
        let js = """
            const el = __S.find(__a.t, __a.kind);
            if (el.disabled) throw new Error(__S.describe(el) + ' is disabled.');
            const p = __S.center(el), over = __S.covered(el, p);
            const dnd = !!(el.closest('[draggable=true]') || ((el.closest('a[href]') || el.tagName === 'IMG') && !el.closest('[draggable=false]')));
            return { x: p.x, y: p.y, what: __S.describe(el), over: over ? __S.describe(over) : null, dnd };
            """
        switch runJS(r.web, js, args: ["t": targetArgs(t), "kind": kind]) {
        case .error(let e): return .failure(.init(e))
        case .timedOut: return .failure(.init("The page didn't answer within 10 seconds."))
        case .value(let v, _):
            guard let d = v as? [String: Any], let x = (d["x"] as? NSNumber)?.doubleValue, let y = (d["y"] as? NSNumber)?.doubleValue else {
                return .failure(.init("Couldn't find where it is."))
            }
            guard let p = onMain({ windowPoint(r.web, x, y) }) else { return .failure(.init("The page isn't in a window, so it can't be given the system's events.")) }
            return .success((p, d["what"] as? String ?? "it", d["over"] as? String, d))
        }
    }

    /// The page's point (CSS pixels from its viewport's top left) in its web view's window; nil out of one.
    static func windowPoint(_ w: WKWebView, _ x: Double, _ y: Double) -> NSPoint? {
        guard w.window != nil else { return nil }
        let z = w.pageZoom * w.magnification
        // The web view is flipped: y down, as the page's.
        return w.convert(NSPoint(x: x * z, y: y * z), to: nil)
    }

    /// A mouse event at `p` (the window's point), handed to the web view itself. `held`: the left button is down
    /// meanwhile, as the page's events' buttons say (WebKit reads them from NSEvent.pressedMouseButtons, the mouse's own
    /// state, not from the event; that says so only while the event is handed over, on the main thread).
    static func mouse(_ w: WKWebView, _ type: NSEvent.EventType, at p: NSPoint, pressure: Float, clicks: Int = 1, held: Bool = false) {
        guard let win = w.window, let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                             windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: pressure) else { return }
        withButtons(held ? 1 : nil) {
            switch type {
            case .leftMouseDown: w.mouseDown(with: e)
            case .leftMouseUp: w.mouseUp(with: e)
            case .leftMouseDragged: w.mouseDragged(with: e)
            default: break
            }
        }
    }

    /// NSEvent.pressedMouseButtons answers `buttons` while `body` runs (nil: as it is), and as before after.
    private static func withButtons(_ buttons: Int?, _ body: () -> Void) {
        guard let buttons, let m = class_getClassMethod(NSEvent.self, #selector(getter: NSEvent.pressedMouseButtons)) else { return body() }
        let original = method_getImplementation(m)
        let ours: @convention(block) (AnyObject) -> Int = { _ in buttons }
        let imp = imp_implementationWithBlock(ours)
        method_setImplementation(m, imp)
        defer {
            method_setImplementation(m, original)
            imp_removeBlock(imp)
        }
        body()
    }

    /// The pointer over a point, as the system would move it. A left-button drag event with no button down: WebKit
    /// takes it as the pointer moving (:hover, mouseover, pointermove with no buttons) even while Solanum isn't the
    /// active app, where it ignores a plain mouse move. (Checked headless: open_page on a page with a :hover style, then
    /// page_act hover says its :hover styles apply.)
    static func movePointer(_ w: WKWebView, to p: NSPoint) { mouse(w, .leftMouseDragged, at: p, pressure: 0) }

    static func realClick(_ t: PageTools.Target, on r: AgentPageRef) -> Result<String, ProjectTools.ProjectError> {
        let at: NSPoint, what: String, over: String?
        switch locate(t, kind: "click", on: r) { case .failure(let e): return .failure(e); case .success(let x): (at, what, over) = (x.point, x.what, x.over) }
        onMain {
            movePointer(r.web, to: at)
            mouse(r.web, .leftMouseDown, at: at, pressure: 1, held: true)
            mouse(r.web, .leftMouseUp, at: at, pressure: 0)
        }
        settleAfter(r.web)
        return .success("Clicked " + what + " with the system's mouse events (trusted, a user gesture)"
                        + (over.map { ". Note: \($0) is on top of it there, so the click went to that" } ?? "") + ".")
    }

    static func realHover(_ t: PageTools.Target, on r: AgentPageRef) -> Result<String, ProjectTools.ProjectError> {
        let at: NSPoint, what: String, over: String?
        switch locate(t, kind: "any", on: r) { case .failure(let e): return .failure(e); case .success(let x): (at, what, over) = (x.point, x.what, x.over) }
        onMain { movePointer(r.web, to: at) }
        pause(0.15)
        var hovered = ""
        if case .value(let v, _) = runJS(r.web, "return __S.find(__a.t, 'any').matches(':hover');", args: ["t": targetArgs(t)], timeout: 3), let h = v as? Bool {
            hovered = h ? " Its :hover styles apply now (until the pointer moves on)." : " It isn't :hover now" + (over.map { ": \($0) is on top of it there" } ?? "") + "."
        }
        return .success("The pointer is over " + what + ", moved there as the system moves it." + hovered)
    }

    /// The system's key code and characters for a key: Enter, Escape, Tab, arrows, a letter or digit, and the like.
    private static func keyCode(_ key: String) -> (code: UInt16, chars: String)? {
        func f(_ u: Int) -> String { String(UnicodeScalar(UInt32(u)).map(Character.init) ?? " ") }
        let named: [String: (UInt16, String)] = [
            "enter": (36, "\r"), "return": (36, "\r"), "escape": (53, "\u{1b}"), "esc": (53, "\u{1b}"), "tab": (48, "\t"), "backspace": (51, "\u{7f}"),
            "delete": (117, f(NSDeleteFunctionKey)), "space": (49, " "), "up": (126, f(NSUpArrowFunctionKey)), "arrowup": (126, f(NSUpArrowFunctionKey)),
            "down": (125, f(NSDownArrowFunctionKey)), "arrowdown": (125, f(NSDownArrowFunctionKey)), "left": (123, f(NSLeftArrowFunctionKey)),
            "arrowleft": (123, f(NSLeftArrowFunctionKey)), "right": (124, f(NSRightArrowFunctionKey)), "arrowright": (124, f(NSRightArrowFunctionKey)),
            "home": (115, f(NSHomeFunctionKey)), "end": (119, f(NSEndFunctionKey)), "pageup": (116, f(NSPageUpFunctionKey)), "pagedown": (121, f(NSPageDownFunctionKey)),
        ]
        if let k = named[key.lowercased()] { return k }
        let letters: [Character: UInt16] = ["a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
                                            "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
                                            "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
                                            "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50, "+": 24]
        if key.count == 1, let c = key.lowercased().first, let code = letters[c] { return (code, key) }
        return nil
    }

    static func realPress(_ key: String, target t: PageTools.Target, on r: AgentPageRef) -> Result<String, ProjectTools.ProjectError> {
        if let p = onMain({ r.page.agentProblem }) { return .failure(.init("The page isn't showing. " + p)) }
        let chord = PageTools.chord(key)
        guard let k = keyCode(chord.key) else {
            return .failure(.init("real: true presses Enter, Escape, Tab, Backspace, Delete, Space, the arrows, Home, End, PageUp, PageDown, or a letter, digit or punctuation key, with Cmd, Ctrl, Option or Shift (\"Cmd+K\"); not \(chord.key)."))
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
        var flags: NSEvent.ModifierFlags = []
        if chord.modifiers.contains("meta") { flags.insert(.command) }
        if chord.modifiers.contains("ctrl") { flags.insert(.control) }
        if chord.modifiers.contains("alt") { flags.insert(.option) }
        if chord.modifiers.contains("shift") { flags.insert(.shift) }
        let sent: Bool = onMain {
            guard let win = r.web.window else { return false }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
                                               context: nil, characters: flags.contains(.shift) ? k.chars.uppercased() : k.chars, charactersIgnoringModifiers: k.chars,
                                               isARepeat: false, keyCode: k.code) else { continue }
                if type == .keyDown { r.web.keyDown(with: e) } else { r.web.keyUp(with: e) }
            }
            return true
        }
        guard sent else { return .failure(.init("The page isn't in a window, so it can't be given the system's events.")) }
        settleAfter(r.web)
        let name = (chord.modifiers.map { ["meta": "Cmd", "ctrl": "Ctrl", "alt": "Option", "shift": "Shift"][$0] ?? $0 } + [chord.key]).joined(separator: "+")
        return .success("Pressed \(name) in \(into) with the system's key events (trusted keydown and keyup; they type no text and don't take the user's keyboard: fill types).")
    }

    static func drag(_ t: PageTools.Target, to: PageTools.Target, by: PageTools.Offset?, moves: Int, on r: AgentPageRef) -> Result<String, ProjectTools.ProjectError> {
        let from: (point: NSPoint, what: String, over: String?, info: [String: Any])
        switch locate(t, kind: "any", on: r) { case .failure(let e): return .failure(e); case .success(let x): from = x }
        let fx = (from.info["x"] as? NSNumber)?.doubleValue ?? 0, fy = (from.info["y"] as? NSNumber)?.doubleValue ?? 0
        // Where to, in the page's points.
        var tx = fx, ty = fy, toWhat = ""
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
                tx = (d["x"] as? NSNumber)?.doubleValue ?? fx; ty = (d["y"] as? NSNumber)?.doubleValue ?? fy
                toWhat = d["what"] as? String ?? "there"
            }
        }
        // Something the browser drags itself (draggable, a link, an image) would start the system's drag, which follows
        // the user's own pointer: its drag events come from the page's script instead.
        if from.info["dnd"] as? Bool == true {
            let js = """
                const src = __S.find(__a.t, 'any');
                const dt = new DataTransfer();
                const ev = (el, type, x, y) => el.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, dataTransfer: dt }));
                if (!ev(src, 'dragstart', __a.fx, __a.fy)) return 'The page stopped the drag of ' + __S.describe(src) + ' as it started (preventDefault on dragstart).';
                ev(src, 'drag', __a.fx, __a.fy);
                const dst = document.elementFromPoint(__a.tx, __a.ty);
                let dropped = false;
                if (dst) {
                  ev(dst, 'dragenter', __a.tx, __a.ty);
                  const over = !ev(dst, 'dragover', __a.tx, __a.ty);
                  if (over) { ev(dst, 'drop', __a.tx, __a.ty); dropped = true; }
                }
                ev(src, 'dragend', __a.tx, __a.ty);
                return 'Dragged ' + __S.describe(src) + ' to ' + (dst ? __S.describe(dst) : 'nowhere on the page') + ' with drag events from the page\\'s script (it\\'s draggable, and a real drag would be the system\\'s)'
                  + (dst ? (dropped ? ', and dropped it there.' : ': it doesn\\'t take drops there (dragover wasn\\'t accepted), so nothing was dropped.') : '.');
                """
            switch runJS(r.web, js, args: ["t": targetArgs(t), "fx": fx, "fy": fy, "tx": tx, "ty": ty]) {
            case .error(let e): return .failure(.init(e))
            case .timedOut: return .failure(.init("The page didn't answer within 10 seconds."))
            case .value(let v, _):
                settleAfter(r.web)
                return .success(v as? String ?? "Dragged it.")
            }
        }
        guard let start = onMain({ windowPoint(r.web, fx, fy) }) else { return .failure(.init("The page isn't in a window, so it can't be given the system's events.")) }
        onMain {
            movePointer(r.web, to: start)
            mouse(r.web, .leftMouseDown, at: start, pressure: 1, held: true)
        }
        for i in 1...moves {
            let f = Double(i) / Double(moves)
            onMain { if let p = windowPoint(r.web, fx + (tx - fx) * f, fy + (ty - fy) * f) { mouse(r.web, .leftMouseDragged, at: p, pressure: 1, held: true) } }
            pause(0.016)
        }
        onMain { if let p = windowPoint(r.web, tx, ty) { mouse(r.web, .leftMouseUp, at: p, pressure: 0) } }
        settleAfter(r.web)
        return .success("Dragged " + from.what + " to " + toWhat + " in \(moves) moves, with the system's mouse events (pointer events, button held).")
    }
}
