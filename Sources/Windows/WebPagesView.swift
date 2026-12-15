import CCanvas
import Foundation
import WinSDK

/// A WebView2 page in a Solanum window (webview.cpp): Swift's side of it, with what it tells as closures. Everything
/// comes on the window's thread.
final class WebPagesView {
    private var view: OpaquePointer?
    /// Made and ready to load (until then a page asked for waits).
    private(set) var isReady = false
    /// Why it couldn't be made (an HRESULT), once it's known it can't.
    private(set) var failure: Int32?
    /// A page has been asked for and hasn't finished loading.
    private(set) var isLoading = false

    var onReady: () -> Void = {}
    /// Whether a page may load (a link followed, a redirect).
    var onStarting: (String) -> Bool = { _ in true }
    /// A page loaded (true), or didn't, with WebView2's reason (COREWEBVIEW2_WEB_ERROR_STATUS).
    var onFinished: (Bool, Int32) -> Void = { _, _ in }
    var onChanged: () -> Void = {}
    /// An untrusted certificate: the address, and its DER bytes. True accepts it.
    var onCertificate: (String, [UInt8]) -> Bool = { _, _ in false }
    /// Where to save a download the site names so (the whole path), or nil for WebView2's choice.
    var onSaveAs: (String) -> String? = { _ in nil }
    var onDownload: (String, Int32) -> Void = { _, _ in }
    /// A key with Ctrl or Alt in the page: true if Solanum took it.
    var onKey: (Int32, _ shift: Bool, _ ctrl: Bool, _ alt: Bool) -> Bool = { _, _, _, _ in false }
    var onFocused: () -> Void = {}
    var onCaptured: (Int32) -> Void = { _ in }
    /// A DevTools protocol event listened for (`listen`): its name, and its parameters as JSON.
    var onEvent: (String, String) -> Void = { _, _ in }

    /// An agent's hold on this page (AgentPagesWindows.swift): its console and network, caught through the DevTools
    /// protocol. Made before the page is, the first page waits for it to start, so none of its requests are missed.
    var agent: AgentPageSession?
    /// The address asked for while an agent's page was still being made.
    private var held: String?
    /// DevTools protocol calls waiting for their answers, by id.
    private var calls: [Int32: (Int32, String) -> Void] = [:]
    private var nextCall: Int32 = 0

    /// WebView2's runtime's version, or nil when it isn't installed.
    static var runtimeVersion: String? {
        var buffer = [UInt16](repeating: 0, count: 128)
        let n = sol_webview_runtime_version(&buffer, Int32(buffer.count))
        guard n > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF16.self)
    }

    /// Starts making it in `parent`, hidden, in a WebView2 profile of its own named `profile` (a site's id; `inPrivate`:
    /// kept in memory only, as an agent's is); `onReady` (or `failure`) says how that went.
    init(parent: HWND, userData: String, profile: String, inPrivate: Bool = false) {
        try? FileManager.default.createDirectory(atPath: userData, withIntermediateDirectories: true)
        var callbacks = SolWebViewCallbacks()
        callbacks.context = Unmanaged.passUnretained(self).toOpaque()
        callbacks.ready = { context, hr in
            guard let me = WebPagesView.from(context) else { return }
            if hr >= 0 { me.isReady = true; me.ready() } else { me.failure = hr; me.held = nil; me.isLoading = false; me.onReady() }
        }
        callbacks.starting = { context, url, length in
            guard let me = WebPagesView.from(context) else { return 1 }
            let allowed = me.onStarting(WebPagesView.string(url, length))
            me.isLoading = allowed
            return allowed ? 1 : 0
        }
        callbacks.finished = { context, ok, error in
            guard let me = WebPagesView.from(context) else { return }
            me.isLoading = false
            me.onFinished(ok != 0, error)
        }
        callbacks.changed = { context in WebPagesView.from(context)?.onChanged() }
        callbacks.certificate = { context, url, length, der, derLength in
            guard let me = WebPagesView.from(context), let der, derLength > 0 else { return 0 }
            let bytes = Array(UnsafeBufferPointer(start: der, count: Int(derLength)))
            return me.onCertificate(WebPagesView.string(url, length), bytes) ? 1 : 0
        }
        callbacks.saveAs = { context, name, length, path, capacity in
            guard let me = WebPagesView.from(context), let path, let chosen = me.onSaveAs(WebPagesView.string(name, length)) else { return 0 }
            let units = Array(chosen.utf16)
            guard units.count <= Int(capacity) else { return 0 }
            for (i, u) in units.enumerated() { path[i] = u }
            return Int32(units.count)
        }
        callbacks.download = { context, path, length, state in WebPagesView.from(context)?.onDownload(WebPagesView.string(path, length), state) }
        callbacks.key = { context, key, modifiers in
            guard let me = WebPagesView.from(context) else { return 0 }
            let m = Int32(modifiers)
            return me.onKey(Int32(bitPattern: key), m & Int32(SOL_WEB_KEY_SHIFT) != 0, m & Int32(SOL_WEB_KEY_CTRL) != 0, m & Int32(SOL_WEB_KEY_ALT) != 0) ? 1 : 0
        }
        callbacks.focused = { context in WebPagesView.from(context)?.onFocused() }
        callbacks.captured = { context, hr in WebPagesView.from(context)?.onCaptured(hr) }
        callbacks.devtools = { context, id, hr, json, length in
            guard let me = WebPagesView.from(context), let done = me.calls.removeValue(forKey: id) else { return }
            done(hr, WebPagesView.string(json, length))
        }
        callbacks.event = { context, name, nameLength, json, length in
            guard let me = WebPagesView.from(context) else { return }
            let event = WebPagesView.string(name, nameLength), params = WebPagesView.string(json, length)
            me.agent?.event(event, params)
            me.onEvent(event, params)
        }
        var hr: Int32 = 0
        view = wide(userData).withUnsafeBufferPointer { data in
            wide(profile).withUnsafeBufferPointer {
                sol_webview_create(UnsafeMutableRawPointer(parent), data.baseAddress, $0.baseAddress, inPrivate ? 1 : 0, callbacks, &hr)
            }
        }
        if view == nil { failure = hr < 0 ? hr : -1 }
    }

    deinit { if let view { sol_webview_destroy(view) } }

    /// Closes it now (the page's child window goes); nothing is told after.
    func close() {
        if let view { sol_webview_destroy(view) }
        view = nil
        isReady = false
        held = nil
        // Calls still waiting are answered: the page is gone.
        let waiting = calls
        calls = [:]
        for done in waiting.values { done(Int32(bitPattern: 0x8000_FFFF), "") }
        agent = nil
    }

    /// Made: an agent's hold starts first, then the page asked for meanwhile loads.
    private func ready() {
        if let agent {
            agent.start(on: self) { [weak self] in
                guard let self, let url = self.held else { return }
                self.held = nil
                self.navigate(url)
            }
        } else if let url = held {
            held = nil
            navigate(url)
        }
        onReady()
    }

    private static func from(_ context: UnsafeMutableRawPointer?) -> WebPagesView? {
        context.map { Unmanaged<WebPagesView>.fromOpaque($0).takeUnretainedValue() }
    }

    private static func string(_ p: UnsafePointer<UInt16>?, _ n: Int32) -> String {
        guard let p, n > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: p, count: Int(n)), as: UTF16.self)
    }

    private func text(_ get: (OpaquePointer?, UnsafeMutablePointer<UInt16>?, Int32) -> Int32) -> String {
        guard let view else { return "" }
        let n = get(view, nil, 0)
        guard n > 0 else { return "" }
        var buffer = [UInt16](repeating: 0, count: Int(n))
        let got = get(view, &buffer, n)
        return String(decoding: buffer.prefix(Int(min(got, n))), as: UTF16.self)
    }

    func navigate(_ url: String) {
        // An agent's page waits until its hold has started (see `ready`).
        guard let view else { return }
        isLoading = true
        if agent != nil && !isReady && failure == nil { held = url; return }
        wide(url).withUnsafeBufferPointer { sol_webview_navigate(view, $0.baseAddress) }
    }
    func show(_ shown: Bool) { if let view { sol_webview_show(view, shown ? 1 : 0) } }
    /// The page's own child window, for tests.
    var hostForTest: HWND? { view.flatMap { sol_webview_host($0) }.map { $0.assumingMemoryBound(to: HWND__.self) } }

    /// Holes in the page where the window draws a card over it (x, y, width, height, corner radius, in its pixels).
    /// Called after every frame: nothing reaches WebView2 or Windows unless the holes changed since the last, and a page
    /// nothing has been drawn over never gets a region at all.
    func cut(_ holes: [(rect: UIRect, radius: Float)]) {
        guard let view else { return }
        let flat = holes.flatMap { [$0.rect.x, $0.rect.y, $0.rect.width, $0.rect.height, $0.radius] }
        guard flat != lastCut else { return }
        lastCut = flat
        flat.withUnsafeBufferPointer { sol_webview_cut(view, $0.baseAddress, Int32(holes.count)) }
    }
    private var lastCut: [Float] = []
    func place(_ r: UIRect) {
        if let view { sol_webview_resize(view, Int32(r.x.rounded()), Int32(r.y.rounded()), Int32(r.width.rounded()), Int32(r.height.rounded())) }
    }
    func back() { if let view { sol_webview_back(view) } }
    func forward() { if let view { sol_webview_forward(view) } }
    func reload() { if let view { isLoading = true; sol_webview_reload(view) } }
    func stop() { if let view { sol_webview_stop(view) } }
    func focus() { if let view { sol_webview_focus(view) } }
    var canGoBack: Bool { view.map { sol_webview_can_go_back($0) != 0 } ?? false }
    var canGoForward: Bool { view.map { sol_webview_can_go_forward($0) != 0 } ?? false }
    var title: String { text { sol_webview_title($0, $1, $2) } }
    var url: String { text { sol_webview_url($0, $1, $2) } }
    /// Saves what the page shows, as a PNG; `onCaptured` says when.
    func capture(to path: String) { if let view { wide(path).withUnsafeBufferPointer { sol_webview_capture(view, $0.baseAddress) } } }

    // MARK: The DevTools protocol (agents' pages)

    /// Calls a DevTools protocol method; `done` gets its result as JSON, or an error in words. On the window's thread.
    func devtools(_ method: String, _ params: [String: Any] = [:], done: @escaping (Result<[String: Any], DevToolsError>) -> Void) {
        guard let view else { return done(.failure(DevToolsError(message: "The page is closed."))) }
        let json = (try? JSONSerialization.data(withJSONObject: params)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        nextCall &+= 1
        let id = nextCall
        calls[id] = { hr, text in
            let object = text.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            if hr >= 0 { return done(.success(object ?? [:])) }
            // The protocol's error ({"code": …, "message": …}), else WebView2's HRESULT.
            let message = object?["message"] as? String ?? (object?["error"] as? [String: Any])?["message"] as? String
            done(.failure(DevToolsError(message: message ?? "WebView2 said 0x" + String(UInt32(bitPattern: hr), radix: 16, uppercase: true))))
        }
        wide(method).withUnsafeBufferPointer { m in wide(json).withUnsafeBufferPointer { p in sol_webview_devtools(view, m.baseAddress, p.baseAddress, id) } }
    }

    /// Tells `onEvent` (and the agent's hold) of this DevTools protocol event from now on, or (off) no longer.
    func listen(_ event: String, _ on: Bool = true) {
        if let view { wide(event).withUnsafeBufferPointer { sol_webview_listen(view, $0.baseAddress, on ? 1 : 0) } }
    }

    /// The page may take the keyboard only when the user clicks into it or Solanum gives it (`focus`).
    func guardFocus(_ on: Bool) { if let view { sol_webview_guard_focus(view, on ? 1 : 0) } }
}

struct DevToolsError: Error {
    let message: String
}
