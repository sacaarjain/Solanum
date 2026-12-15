// Headless harness for the page-devtools spike: WKWebViews configured as Solanum's Web Pages makes them, with and
// without the agent capture (read from Sources/AgentPages.swift, so it's what ships), the opt-in recorder, and
// isInspectable; and synthesized NSEvents for real hover, drag and keys. No Dock icon, no menu bar, never activates;
// its one window is transparent and click-through, as a Solanum snapshot run's are.
//   Bench bench <port> <runs>  |  Bench input <port>  |  Bench probe <port>
import AppKit
import WebKit

let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : "bench"
let port = args.count > 2 ? args[2] : "41010"
let runs = args.count > 3 ? Int(args[3]) ?? 15 : 15
let base = "http://127.0.0.1:\(port)"
// Run from the repository's top folder.
let repo = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let here = repo.appendingPathComponent("Tools/PageDevToolsSpike")

func shippedCapture() -> String {
    let src = try! String(contentsOf: repo.appendingPathComponent("Sources/AgentPages.swift"), encoding: .utf8)
    let a = src.range(of: "static let capture = #\"\"\"\n")!.upperBound
    let b = src.range(of: "\"\"\"#", range: a..<src.endIndex)!.lowerBound
    // Swift's multi-line literal strips the closing delimiter's indent (4 spaces) from each line.
    return src[a..<b].split(separator: "\n", omittingEmptySubsequences: false).map { $0.hasPrefix("    ") ? String($0.dropFirst(4)) : String($0) }.joined(separator: "\n")
}
let capture = shippedCapture()
let recorderSrc = try! String(contentsOf: here.appendingPathComponent("recorder.js"), encoding: .utf8)

final class Sink: NSObject, WKScriptMessageHandler {
    var count = 0
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) { count += 1 }
}
final class Nav: NSObject, WKNavigationDelegate {
    var done: (() -> Void)?
    var lastResponse: HTTPURLResponse?
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { done?(); done = nil }
    func webView(_ w: WKWebView, decidePolicyFor r: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if r.isForMainFrame { lastResponse = r.response as? HTTPURLResponse }
        decisionHandler(.allow)
    }
}

struct Config { let name: String; let capture: Bool; let recorder: String?; let inspectable: Bool }
let configs = [
    Config(name: "plain (user's page)", capture: false, recorder: nil, inspectable: false),
    Config(name: "plain + isInspectable", capture: false, recorder: nil, inspectable: true),
    Config(name: "agent capture (today)", capture: true, recorder: nil, inspectable: false),
    Config(name: "capture + recorder, headers", capture: true, recorder: "false", inspectable: false),
    Config(name: "capture + recorder, bodies", capture: true, recorder: "true", inspectable: false),
]

let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
window.alphaValue = 0
window.ignoresMouseEvents = true
window.hasShadow = false
window.isReleasedWhenClosed = false
let host = NSView(frame: window.contentView!.bounds)
window.contentView!.addSubview(host)

@MainActor func make(_ c: Config, sink: Sink, nav: Nav) -> WKWebView {
    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = .nonPersistent()   // as an agent's in-memory store
    cfg.preferences.isElementFullscreenEnabled = true
    if c.capture {
        cfg.userContentController.addUserScript(WKUserScript(source: capture, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        cfg.userContentController.add(sink, name: "solanumPage")
    }
    if let r = c.recorder {
        cfg.userContentController.addUserScript(WKUserScript(source: recorderSrc.replacingOccurrences(of: "%BODIES%", with: r), injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }
    let w = WKWebView(frame: host.bounds, configuration: cfg)
    if c.inspectable { w.isInspectable = true }
    w.navigationDelegate = nav
    host.addSubview(w)
    return w
}

@MainActor func load(_ w: WKWebView, _ nav: Nav, _ url: String) async {
    await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
        nav.done = { k.resume() }
        w.load(URLRequest(url: URL(string: url)!))
    }
}
@MainActor func eval(_ w: WKWebView, _ js: String) async -> Any? {
    try? await w.callAsyncJavaScript(js, contentWorld: .page)
}
@MainActor func waitResult(_ w: WKWebView, timeout: Double = 30) async -> [String: Any]? {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if let d = await eval(w, "return window.__result || null") as? [String: Any] { return d }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return nil
}
func stats(_ xs: [Double]) -> String {
    let s = xs.sorted(); guard !s.isEmpty else { return "-" }
    let med = s[s.count / 2], p90 = s[min(s.count - 1, Int(Double(s.count) * 0.9))]
    return String(format: "median %7.1f  p90 %7.1f  (n=%d)", med, p90, s.count)
}

@MainActor func bench() async {
    var views: [(Config, WKWebView, Nav, Sink)] = []
    for c in configs { let n = Nav(), s = Sink(); views.append((c, make(c, sink: s, nav: n), n, s)) }
    let tests = ProcessInfo.processInfo.environment["BENCH_HEAVY"] != nil
        ? [("fetch-heavy: 1500 fetch + 500 XHR of 8 KB, ms", "/fetch?n=1500&x=500", "ms"), ("console-heavy: 5000 console.log, ms", "/console?n=5000", "ms")]
        : [("page load, ms (loadEventEnd)", "/load", "load"), ("fetch-heavy: 300 fetch + 100 XHR of 8 KB, ms", "/fetch?n=300&x=100", "ms")]
    for (title, path, key) in tests {
        var res = [String: [Double]](), wall = [String: [Double]]()
        for i in 0..<(runs + 2) {
            for (c, w, n, _) in (i % 2 == 0 ? views : views.reversed()) {
                let t0 = Date()
                await load(w, n, base + path + (path.contains("?") ? "&" : "?") + "r=\(i)")
                guard let d = await waitResult(w), let v = (d[key] as? NSNumber)?.doubleValue else { print("no result for \(c.name)"); continue }
                if i >= 2 { res[c.name, default: []].append(v); wall[c.name, default: []].append(Date().timeIntervalSince(t0) * 1000) }
            }
        }
        print("\n== \(title)")
        for c in configs { print(c.name.padding(toLength: 30, withPad: " ", startingAt: 0), stats(res[c.name] ?? []), "  wall", stats(wall[c.name] ?? [])) }
    }
    if tests.count == 2 && tests[0].1.contains("1500") { return }
    // What the recorder holds after a fetch-heavy run, and its size.
    for (c, w, n, _) in views where c.recorder != nil {
        await load(w, n, base + "/fetch?n=300&x=100&r=final")
        _ = await waitResult(w)
        try? await Task.sleep(nanoseconds: 300_000_000)
        let d = await eval(w, "const l = window.__solanumRec.log; return { n: l.length, chars: JSON.stringify(l).length, sample: JSON.stringify(l[3]).slice(0, 400) }") as? [String: Any]
        print("\n\(c.name): \(d ?? [:])")
    }
    let (_, w, n, _) = views[0]
    print("\nmain document response (navigation delegate, free): status \(n.lastResponse?.statusCode ?? -1), headers \(n.lastResponse?.allHeaderFields.count ?? 0)")
    _ = w
}

@MainActor func probe() async {
    let n = Nav(), s = Sink()
    let w = make(Config(name: "probe", capture: false, recorder: nil, inspectable: false), sink: s, nav: n)
    await load(w, n, base + "/load?r=probe")
    _ = await waitResult(w)
    let d = await eval(w, """
        const r = performance.getEntriesByType('resource');
        return {
          responseStatusSupported: 'responseStatus' in PerformanceResourceTiming.prototype,
          sampleResource: r[0] ? { name: r[0].name, initiatorType: r[0].initiatorType, responseStatus: r[0].responseStatus, transferSize: r[0].transferSize, encodedBodySize: r[0].encodedBodySize, duration: Math.round(r[0].duration) } : null,
          supportedEntryTypes: PerformanceObserver.supportedEntryTypes,
          userActivation: typeof navigator.userActivation,
          dataTransferConstructible: (() => { try { new DataTransfer(); return true; } catch (e) { return false; } })(),
          memory: typeof performance.memory,
          ua: navigator.userAgent,
        };
        """)
    print(d ?? "nil")
}

/// What a page_perf would see: frames (requestAnimationFrame) for a second, visible and parked as a background agent tab
/// is, and the Event Timing entries a slow click leaves.
@MainActor func frames() async {
    let n = Nav(), s = Sink()
    let w = make(Config(name: "frames", capture: false, recorder: nil, inspectable: false), sink: s, nav: n)
    await load(w, n, base + "/hover")
    let js = """
        const ts = []; const t0 = performance.now();
        await new Promise(res => { const f = t => { ts.push(t); if (t - t0 < 1000) requestAnimationFrame(f); else res(); }; requestAnimationFrame(f); });
        const d = ts.slice(1).map((t, i) => t - ts[i]);
        return { frames: ts.length, worstMs: Math.round(Math.max(...d)), visibility: document.visibilityState, hidden: document.hidden };
        """
    print("visible:", await eval(w, js) ?? "nil")
    let park = NSView(frame: NSRect(x: -40_000, y: -40_000, width: 1, height: 1))
    host.addSubview(park); park.addSubview(w); w.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
    try? await Task.sleep(nanoseconds: 300_000_000)
    print("parked: ", await eval(w, js) ?? "nil")
    _ = await eval(w, "window.__ev = []; new PerformanceObserver(l => __ev.push(...l.getEntries().map(e => ({ name: e.name, dur: Math.round(e.duration), proc: Math.round(e.processingEnd - e.processingStart) })))).observe({ type: 'event', durationThreshold: 16, buffered: true }); box.addEventListener('click', () => { const t = performance.now(); while (performance.now() - t < 120); });")
    func ev(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: w.convert(NSPoint(x: 200, y: 160), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    w.mouseDown(with: ev(.leftMouseDown)); w.mouseUp(with: ev(.leftMouseUp))
    try? await Task.sleep(nanoseconds: 800_000_000)
    print("event timing after a 120 ms click handler (real click):", await eval(w, "return JSON.stringify(__ev)") ?? "nil")
    _ = await eval(w, "__ev.length = 0; box.click()")
    try? await Task.sleep(nanoseconds: 800_000_000)
    print("event timing after box.click() from script:", await eval(w, "return JSON.stringify(__ev)") ?? "nil")
}

/// Synthesized NSEvents straight to the web view (never through the window server: nothing reaches the user's pointer).
@MainActor func input() async {
    let n = Nav(), s = Sink()
    let w = make(Config(name: "input", capture: false, recorder: nil, inspectable: false), sink: s, nav: n)
    await load(w, n, base + "/hover")
    func ev(_ type: NSEvent.EventType, _ p: NSPoint, pressure: Float = 0) -> NSEvent {
        // p is in the page's CSS points (top-left origin); the web view is flipped.
        let inWindow = w.convert(p, to: nil)
        return NSEvent.mouseEvent(with: type, location: inWindow, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: pressure)!
    }
    func state(_ label: String) async {
        let d = await eval(w, "const b = document.getElementById('box'); const l = __log.splice(0); return { hover: b.matches(':hover'), bg: getComputedStyle(b).backgroundColor, events: l.map(e => e.t + (e.trusted ? '✓' : '✗') + '@' + e.x + ',' + e.y + (e.b !== undefined ? ' b' + e.b : '') + (e.key ? ' ' + e.key : '')).join(' '), field: document.getElementById('field').value, active: navigator.userActivation ? navigator.userActivation.isActive : 'n/a' }")
        print(label.padding(toLength: 34, withPad: " ", startingAt: 0), d ?? "nil")
    }
    func settle() async { try? await Task.sleep(nanoseconds: 150_000_000) }
    print("web view isFlipped=\(w.isFlipped), window key=\(window.isKeyWindow), app active=\(NSApp.isActive)")
    await state("before")
    // Hover alternatives, while the window isn't active.
    let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: w.convert(NSPoint(x: 200, y: 160), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
    w.mouseEntered(with: enter); w.mouseMoved(with: ev(.mouseMoved, NSPoint(x: 201, y: 161))); await settle()
    await state("mouseEntered + mouseMoved")
    window.acceptsMouseMovedEvents = true
    window.sendEvent(ev(.mouseMoved, NSPoint(x: 202, y: 162))); await settle()
    await state("window.sendEvent(mouseMoved)")
    if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0) {
        cg.location = window.convertPoint(toScreen: w.convert(NSPoint(x: 203, y: 163), to: nil))
        if let e = NSEvent(cgEvent: cg) { w.scrollWheel(with: e) }
    }
    try? await Task.sleep(nanoseconds: 400_000_000)
    await state("zero scrollWheel at #box")
    w.mouseDragged(with: ev(.leftMouseDragged, NSPoint(x: 204, y: 164))); await settle()
    await state("mouseDragged (no down)")
    w.mouseMoved(with: ev(.mouseMoved, NSPoint(x: 600, y: 500))); await settle()
    w.mouseMoved(with: ev(.mouseMoved, NSPoint(x: 200, y: 160))); await settle()
    await state("mouseMoved onto #box")
    w.mouseMoved(with: ev(.mouseMoved, NSPoint(x: 600, y: 500))); await settle()
    await state("mouseMoved off")
    let other = NSTextView(frame: NSRect(x: 0, y: 0, width: 10, height: 10)); host.addSubview(other, positioned: .below, relativeTo: nil)
    window.makeFirstResponder(other)
    print("first responder before click: \(type(of: window.firstResponder!))")
    w.mouseDown(with: ev(.leftMouseDown, NSPoint(x: 210, y: 170))); w.mouseUp(with: ev(.leftMouseUp, NSPoint(x: 210, y: 170))); await settle()
    print("first responder after click: \(type(of: window.firstResponder!))")
    window.makeFirstResponder(other)
    await state("click on #box")
    w.mouseDown(with: ev(.leftMouseDown, NSPoint(x: 450, y: 150), pressure: 1))
    for i in 1...10 { w.mouseDragged(with: ev(.leftMouseDragged, NSPoint(x: 450 + Double(i) * 15, y: 150 + Double(i) * 10), pressure: 1)); try? await Task.sleep(nanoseconds: 16_000_000) }
    w.mouseUp(with: ev(.leftMouseUp, NSPoint(x: 600, y: 250))); await settle()
    await state("pointer drag across #pad")
    print("first responder after drag: \(type(of: window.firstResponder!))")
    window.makeFirstResponder(other)
    _ = await eval(w, "document.getElementById('field').focus()")
    await settle()
    print("first responder after JS focus(): \(type(of: window.firstResponder!))")
    window.makeFirstResponder(other)
    if ProcessInfo.processInfo.environment["KEYS_FR"] != nil { window.makeFirstResponder(w) }
    print("first responder is web view: \(window.firstResponder === w)")
    for ch in ["h", "i"] {
        let code: UInt16 = ch == "h" ? 4 : 34
        for t in [NSEvent.EventType.keyDown, .keyUp] {
            let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code)!
            if t == .keyDown { w.keyDown(with: e) } else { w.keyUp(with: e) }
        }
    }
    await settle()
    await state("keys h,i into focused #field")

    // Parked as Solanum parks a background agent tab: in the window, 40,000 points off.
    let park = NSView(frame: NSRect(x: -40_000, y: -40_000, width: 1, height: 1))
    host.addSubview(park)
    park.addSubview(w)
    w.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
    await settle()
    w.mouseMoved(with: ev(.mouseMoved, NSPoint(x: 600, y: 500))); await settle()
    await state("parked: mouseMoved off")
    w.mouseMoved(with: ev(.mouseMoved, NSPoint(x: 200, y: 160))); await settle()
    await state("parked: mouseMoved onto #box")
    w.mouseDown(with: ev(.leftMouseDown, NSPoint(x: 210, y: 170))); w.mouseUp(with: ev(.leftMouseUp, NSPoint(x: 210, y: 170))); await settle()
    await state("parked: click on #box")
    w.mouseDragged(with: ev(.leftMouseDragged, NSPoint(x: 600, y: 500))); await settle()
    await state("parked: mouseDragged (no down) off")
    w.mouseDragged(with: ev(.leftMouseDragged, NSPoint(x: 200, y: 160))); await settle()
    await state("parked: mouseDragged (no down) on")
    let shot: NSImage? = await withCheckedContinuation { k in w.takeSnapshot(with: nil) { img, _ in k.resume(returning: img) } }
    if let shot, let tiff = shot.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
        let c = rep.colorAt(x: Int(200 * rep.size.width / 1000 * CGFloat(rep.pixelsWide) / rep.size.width), y: Int(160 * CGFloat(rep.pixelsHigh) / rep.size.height))
        print("parked snapshot pixel at #box: \(c.map { String(format: "r%.2f g%.2f b%.2f", $0.redComponent, $0.greenComponent, $0.blueComponent) } ?? "-")")
    }
}

NSApplication.shared.setActivationPolicy(.prohibited)
window.orderFrontRegardless()   // transparent and click-through; never key, never activates the app
Task { @MainActor in
    switch mode {
    case "probe": await probe()
    case "frames": await frames()
    case "input": await input()
    default: await bench()
    }
    exit(0)
}
NSApplication.shared.run()
