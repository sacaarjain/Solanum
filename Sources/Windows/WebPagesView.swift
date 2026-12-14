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

    /// WebView2's runtime's version, or nil when it isn't installed.
    static var runtimeVersion: String? {
        var buffer = [UInt16](repeating: 0, count: 128)
        let n = sol_webview_runtime_version(&buffer, Int32(buffer.count))
        guard n > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF16.self)
    }

    /// Starts making it in `parent`, hidden, in a WebView2 profile of its own named `profile` (a site's id); `onReady` (or
    /// `failure`) says how that went.
    init(parent: HWND, userData: String, profile: String) {
        try? FileManager.default.createDirectory(atPath: userData, withIntermediateDirectories: true)
        var callbacks = SolWebViewCallbacks()
        callbacks.context = Unmanaged.passUnretained(self).toOpaque()
        callbacks.ready = { context, hr in
            guard let me = WebPagesView.from(context) else { return }
            if hr >= 0 { me.isReady = true; me.onReady() } else { me.failure = hr; me.onReady() }
        }
        callbacks.starting = { context, url, length in
            guard let me = WebPagesView.from(context) else { return 1 }
            return me.onStarting(WebPagesView.string(url, length)) ? 1 : 0
        }
        callbacks.finished = { context, ok, error in WebPagesView.from(context)?.onFinished(ok != 0, error) }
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
        var hr: Int32 = 0
        view = wide(userData).withUnsafeBufferPointer { data in
            wide(profile).withUnsafeBufferPointer { sol_webview_create(UnsafeMutableRawPointer(parent), data.baseAddress, $0.baseAddress, callbacks, &hr) }
        }
        if view == nil { failure = hr < 0 ? hr : -1 }
    }

    deinit { if let view { sol_webview_destroy(view) } }

    /// Closes it now (the page's child window goes); nothing is told after.
    func close() {
        if let view { sol_webview_destroy(view) }
        view = nil
        isReady = false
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

    func navigate(_ url: String) { if let view { wide(url).withUnsafeBufferPointer { sol_webview_navigate(view, $0.baseAddress) } } }
    func show(_ shown: Bool) { if let view { sol_webview_show(view, shown ? 1 : 0) } }
    func place(_ r: UIRect) {
        if let view { sol_webview_resize(view, Int32(r.x.rounded()), Int32(r.y.rounded()), Int32(r.width.rounded()), Int32(r.height.rounded())) }
    }
    func back() { if let view { sol_webview_back(view) } }
    func forward() { if let view { sol_webview_forward(view) } }
    func reload() { if let view { sol_webview_reload(view) } }
    func stop() { if let view { sol_webview_stop(view) } }
    func focus() { if let view { sol_webview_focus(view) } }
    var canGoBack: Bool { view.map { sol_webview_can_go_back($0) != 0 } ?? false }
    var canGoForward: Bool { view.map { sol_webview_can_go_forward($0) != 0 } ?? false }
    var title: String { text { sol_webview_title($0, $1, $2) } }
    var url: String { text { sol_webview_url($0, $1, $2) } }
    /// Saves what the page shows, as a PNG; `onCaptured` says when.
    func capture(to path: String) { if let view { wide(path).withUnsafeBufferPointer { sol_webview_capture(view, $0.baseAddress) } } }
}
