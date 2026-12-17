import AppKit
import JavaScriptCore
import WebKit

// Web pages an agent opens and drives: open_page, page_screenshot, page_read, page_console, page_eval and page_act
// (their definitions are in ProjectTools.pageDefinitions, the pure parts in Core/PageTools.swift). A page opens in
// Solanum's Web Pages, in a tab of its own beside the agent's (opened in the background, its terminal tucked away,
// listed under the agent on the Agents side, as open_file's tabs are) or above the agent's own terminal, and only the
// agent that opened it can drive it.
//
// The user's rules hold (WebPagesView): plain http only to local addresses, https only with a certificate macOS trusts
// or one the user trusted for that host and port on a saved site; agents can't trust certificates. A page opened by
// address is a site of the agent's own (WebSiteStore.addAgentSite: not in the bar's chips, not saved with the user's
// sites; its tab keeps it, to show again) in the website data store of every agent's page, apart from every saved site's
// and kept, so what's signed into there stays signed in. A saved site opened by name is the user's, with its own data store, signed in as they are.
// Downloads go where Web Pages puts them; file pickers aren't driven.
//
// Everything happens through the page's own script (callAsyncJavaScript in the page's world), so clicks and keys are
// the page's events, not the system's: :hover styles and file pickers don't happen.

enum AgentPageScripts {
    static let handler = "solanumPage"

    /// Catches the page's console, uncaught errors, rejected promises and failed requests, counts requests in flight
    /// (for waiting until the network is quiet), and tells Solanum of each fetch and XMLHttpRequest as it ends (for
    /// page_network: its status, time and headers; its bodies too while window.__solanumBodies is set). In every frame,
    /// from the document's start. window.__solanumPage.restore() undoes it (an agent done with a user's saved site).
    static let capture = #"""
    (() => {
      if (window.__solanumPage) return;
      const h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.solanumPage;
      if (!h) return;
      const page = window.__solanumPage = { off: false };
      const net = window.__solanumNet = { inflight: 0, last: Date.now() };
      const fmt = a => {
        if (typeof a === 'string') return a;
        if (a instanceof Error) {
          const head = a.name + ': ' + a.message;
          const stack = String(a.stack || '').split('\n').filter(l => l.trim() && l.trim() !== '@').slice(0, 6);
          return stack.length ? head + '\n' + stack.join('\n') : head;
        }
        if (typeof Element !== 'undefined' && a instanceof Element) return '<' + a.tagName.toLowerCase() + (a.id ? '#' + a.id : '') + '>';
        try { const s = JSON.stringify(a); return s === undefined ? String(a) : s; } catch (e) { return String(a); }
      };
      const post = (level, args, source) => {
        if (page.off) return;
        try { h.postMessage({ level, text: Array.from(args).map(fmt).join(' '), source: source || '' }); } catch (e) {}
      };
      const consoles = {};
      for (const level of ['log', 'info', 'debug', 'warn', 'error']) {
        const orig = console[level];
        if (typeof orig !== 'function') continue;
        const ours = function (...args) { post(level, args); return orig.apply(this, args); };
        consoles[level] = [orig, ours];
        console[level] = ours;
      }
      const onError = e => {
        const t = e.target;
        if (t && t !== window && t.tagName) {
          post('network', ["couldn't load " + t.tagName.toLowerCase() + ' ' + (t.currentSrc || t.src || t.href || '')]);
          return;
        }
        post('uncaught', [e.error || e.message], e.filename ? e.filename + ':' + e.lineno + ':' + e.colno : '');
      };
      const onRejection = e => post('rejection', [e.reason]);
      window.addEventListener('error', onError, true);
      window.addEventListener('unhandledrejection', onRejection);
      const done = () => { net.inflight = Math.max(0, net.inflight - 1); net.last = Date.now(); };
      // page_network: a request as it ends. Bodies only while asked for, cut to 64 KB (Solanum keeps 2 MB a page).
      const CAP = 65536;
      const abs = u => { try { return new URL(u, location.href).href; } catch (e) { return String(u); } };
      const pairs = x => { try { return x ? Array.from(new Headers(x)).slice(0, 100) : []; } catch (e) { return []; } };
      const bodyOf = b => b == null ? null : typeof b === 'string' ? b : (typeof URLSearchParams !== 'undefined' && b instanceof URLSearchParams) ? b.toString()
        : '[' + ((b.constructor && b.constructor.name) || typeof b) + ']';
      const cut = t => t == null ? null : t.length > CAP ? t.slice(0, CAP) : t;
      // Sent in batches (a message to Solanum each costs more than the request's own bookkeeping): at most every
      // 250 ms, as the page goes, and when page_network reads (page.flush).
      let queue = [], timer = 0;
      page.flush = () => {
        if (timer) { clearTimeout(timer); timer = 0; }
        if (!queue.length || page.off) { queue = []; return; }
        const list = queue; queue = [];
        try { h.postMessage({ kind: 'requests', list }); } catch (x) {}
      };
      const send = e => { if (page.off) return; queue.push(e); if (!timer) timer = setTimeout(page.flush, 250); };
      addEventListener('pagehide', page.flush);
      const bodies = () => window.__solanumBodies === true;
      const f = window.fetch;
      const ourFetch = function (input, init) {
        if (page.off) return f.apply(this, arguments);
        const url = typeof input === 'string' ? input : (input && input.url) || String(input);
        const method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
        const want = bodies(), t0 = performance.now();
        const e = { type: 'fetch', method, url: abs(url), at: Date.now(), reqHeaders: pairs((init && init.headers) || (input && input.headers)) };
        if (want) e.reqBody = cut(bodyOf(init && init.body));
        net.inflight++; net.last = Date.now();
        return f.apply(this, arguments).then(
          r => {
            done();
            if (!r.ok) post('network', [method + ' ' + url + ' → ' + r.status + (r.statusText ? ' ' + r.statusText : '')]);
            Object.assign(e, { status: r.status, statusText: r.statusText, ms: performance.now() - t0, resHeaders: Array.from(r.headers).slice(0, 100),
              size: +r.headers.get('content-length') || null, mime: r.headers.get('content-type') || '' });
            if (r.url) e.url = r.url;
            // A stream (server-sent events) never ends, and a big download isn't read twice.
            if (want && !/event-stream/.test(e.mime) && !(e.size > 5e6)) {
              try { r.clone().text().then(t => { e.resBody = cut(t); e.resLength = t.length; send(e); }, () => send(e)); } catch (x) { send(e); }
            } else send(e);
            return r;
          },
          err => { done(); post('network', [method + ' ' + url + ' failed: ' + fmt(err)]); e.ms = performance.now() - t0; e.error = fmt(err); send(e); throw err; });
      };
      if (typeof f === 'function') window.fetch = ourFetch;
      const X = window.XMLHttpRequest && XMLHttpRequest.prototype;
      const xo = X && X.open, xs = X && X.send, xh = X && X.setRequestHeader;
      if (X) {
        X.open = function (method, url) {
          if (!page.off) this.__solanum = { type: 'xhr', method: String(method || 'GET').toUpperCase(), url: abs(String(url)), reqHeaders: [] };
          return xo.apply(this, arguments);
        };
        X.setRequestHeader = function (k, v) { if (this.__solanum && this.__solanum.reqHeaders.length < 100) this.__solanum.reqHeaders.push([String(k), String(v)]); return xh.apply(this, arguments); };
        X.send = function (body) {
          const e = this.__solanum;
          if (e && !page.off) {
            const want = bodies(), t0 = performance.now();
            e.at = Date.now();
            if (want) e.reqBody = cut(bodyOf(body));
            net.inflight++; net.last = Date.now();
            this.addEventListener('loadend', () => {
              done();
              if (this.status === 0 || this.status >= 400) post('network', [e.method + ' ' + e.url + (this.status ? ' → ' + this.status + (this.statusText ? ' ' + this.statusText : '') : ' failed')]);
              const resHeaders = String(this.getAllResponseHeaders() || '').trim().split(/[\r\n]+/).filter(Boolean).slice(0, 100)
                .map(l => { const i = l.indexOf(':'); return [l.slice(0, i).trim(), l.slice(i + 1).trim()]; });
              Object.assign(e, { status: this.status, statusText: this.statusText, ms: performance.now() - t0, resHeaders,
                mime: this.getResponseHeader('content-type') || '', size: +this.getResponseHeader('content-length') || null });
              if (!this.status) e.error = 'no answer (network error, CORS, or stopped)';
              if (want) {
                try {
                  const t = this.responseType === '' || this.responseType === 'text' ? this.responseText : this.responseType === 'json' ? JSON.stringify(this.response) : null;
                  if (t != null) { e.resBody = cut(t); e.resLength = t.length; }
                } catch (x) {}
              }
              send(e);
            });
          }
          return xs.apply(this, arguments);
        };
      }
      const ours = X ? { open: X.open, send: X.send, setRequestHeader: X.setRequestHeader } : {};
      let po = null;
      try { po = new PerformanceObserver(() => { net.last = Date.now(); }); po.observe({ type: 'resource' }); } catch (e) {}
      page.restore = () => {
        page.off = true;
        for (const level in consoles) if (console[level] === consoles[level][1]) console[level] = consoles[level][0];
        if (window.fetch === ourFetch) window.fetch = f;
        // Each put back only if it's still ours (one the page wrapped after us keeps working, ours inside it off).
        if (X) { if (X.open === ours.open) X.open = xo; if (X.send === ours.send) X.send = xs; if (X.setRequestHeader === ours.setRequestHeader) X.setRequestHeader = xh; }
        window.removeEventListener('error', onError, true);
        window.removeEventListener('unhandledrejection', onRejection);
        removeEventListener('pagehide', page.flush);
        if (po) po.disconnect();
      };
    })();
    """#

    /// Turns page_network's bodies on in a page from its start (in every frame), added beside the capture.
    static let bodiesOn = "window.__solanumBodies = true;"

    static func install(in uc: WKUserContentController, relay: Relay) {
        setScripts(in: uc, bodies: false)
        uc.removeScriptMessageHandler(forName: handler)
        uc.add(relay, name: handler)
    }

    /// The scripts the pages to come start with: the capture, and (bodies) page_network's bodies on. The handler is left
    /// as it is: replacing it would cut off the page there now.
    static func setScripts(in uc: WKUserContentController, bodies: Bool) {
        uc.removeAllUserScripts()
        if bodies { uc.addUserScript(WKUserScript(source: bodiesOn, injectionTime: .atDocumentStart, forMainFrameOnly: false)) }
        uc.addUserScript(WKUserScript(source: capture, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }

    /// Takes it out again: from the pages to come, and (restore) from the page there now. Web Pages adds no other
    /// scripts or handlers of its own.
    static func uninstall(from w: WKWebView) {
        let uc = w.configuration.userContentController
        uc.removeAllUserScripts()
        uc.removeScriptMessageHandler(forName: handler)
        w.evaluateJavaScript("window.__solanumPage && window.__solanumPage.restore && window.__solanumPage.restore(); window.__solanumBodies = false; undefined", completionHandler: nil)
    }

    /// Hands the page's messages to its WebPagesView, without keeping it (the web view's content controller keeps this).
    final class Relay: NSObject, WKScriptMessageHandler {
        weak var page: WebPagesView?
        init(_ page: WebPagesView) { self.page = page }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) { page?.consoleMessage(m) }
    }

    /// What page_read and page_act use, as `__S` (PageScripts.library, shared with Windows).
    static let library = PageScripts.library

    /// The scripts that don't parse, with why (the self-tests): the capture script, and the library inside an async
    /// function as page tools run it. Parsed only (JavaScriptCore), never run.
    static func syntaxProblems() -> [String] {
        guard let ctx = JSContext() else { return ["no JavaScript context"] }
        var out: [String] = []
        for (name, src) in [("capture", capture), ("library", "(async function (__a) {\n" + wrap("return __S.outline(document);") + "\n})"),
                            ("eval", "(async function (__a) {\n" + wrap("const __v = await (async () => {\nreturn (\n1 + 1\n);\n})();\nreturn __S.json(__v);") + "\n})")] {
            ctx.exception = nil
            // Wrapped in a function never called: parsed, not run.
            _ = ctx.evaluateScript("(function () {\n" + src + "\n})")
            if let e = ctx.exception { out.append("\(name): \(e)") }
        }
        return out
    }

    /// A function body run with the library, its value (or the error it threw) back as JSON text.
    static func wrap(_ body: String) -> String { PageScripts.wrap(body) }
}

/// A reply already made (an error), carried out of the main thread's part of a call.
struct Reply: Error {
    let data: Data
    init(_ data: Data) { self.data = data }
    static func reply(_ text: String, error: Bool) -> Reply { Reply(ProjectTools.reply(text, error: error)) }
}

/// awaitMain's answer, once.
private final class AwaitBox<T> {
    var value: T?
    var done = false
    let lock = NSLock()
}

extension Projects {
    // MARK: Waiting on the main thread

    /// Starts `start` on the main thread and waits for it to call back, at most `timeout` seconds (nil then). On the main
    /// thread itself (a snapshot run's tool: action), its run loop turns meanwhile, so WebKit's answers come.
    static func awaitMain<T>(timeout: TimeInterval, _ start: @escaping (@escaping (T) -> Void) -> Void) -> T? {
        let box = AwaitBox<T>()
        if Thread.isMainThread {
            start { v in if !box.done { box.value = v; box.done = true } }
            let end = Date().addingTimeInterval(timeout)
            while !box.done && Date() < end { RunLoop.current.run(mode: .default, before: min(end, Date().addingTimeInterval(0.05))) }
            return box.value
        }
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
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

    /// Waits a moment: the main thread's run loop turning, or this thread asleep.
    static func pause(_ seconds: TimeInterval) {
        guard Thread.isMainThread else { return Thread.sleep(forTimeInterval: seconds) }
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.current.run(mode: .default, before: min(end, Date().addingTimeInterval(0.05))) }
    }

    enum JSOutcome {
        case value(Any?, json: String)
        case error(String)
        case timedOut
    }

    /// Runs a function body (with the library, `__a` its arguments) in the page's world and waits for its value.
    static func runJS(_ w: WKWebView, _ body: String, args: [String: Any] = [:], timeout: TimeInterval = 10) -> JSOutcome {
        let src = AgentPageScripts.wrap(body)
        let r: Result<Any, Error>? = awaitMain(timeout: timeout) { done in
            w.callAsyncJavaScript(src, arguments: ["__a": args], in: nil, in: .page) { done($0) }
        }
        guard let r else { return .timedOut }
        switch r {
        case .failure(let e):
            let ns = e as NSError
            return .error(ns.userInfo["WKJavaScriptExceptionMessage"] as? String ?? ns.localizedDescription)
        case .success(let v):
            guard let s = v as? String, let d = s.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])) as? [String: Any] else {
                return .error("The page gave back something Solanum couldn't read.")
            }
            if let e = obj["error"] as? String { return .error(e) }
            let ok = obj["ok"]
            return .value(ok is NSNull ? nil : ok, json: ok.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }.map { String(decoding: $0, as: UTF8.self) } ?? "null")
        }
    }

    // MARK: Finding the caller's pages

    struct AgentPageRef {
        let id: String
        let tab: TabSession
        let page: WebPagesView
        let web: WKWebView
    }

    /// The Web Pages page in `tab`, if it shows one.
    static func webPage(in tab: TabSession) -> WebPagesView? {
        tab.editors.first { $0.mode == .extensionPage(WebPagesExtension.id) }?.pageView as? WebPagesView
    }

    /// The pages `pane`'s agent opened that are still open, oldest first: in tabs it opened, and in its own tab ("here").
    static func pages(of pane: TerminalView) -> [AgentPageRef] {
        var out: [AgentPageRef] = []
        var tabs = opened(by: pane)
        if let own = pane.tab { tabs.append(own) }
        for t in tabs {
            guard let p = webPage(in: t), let use = p.agentUse, use.pane == pane.paneID, let w = p.agentWeb else { continue }
            out.append(AgentPageRef(id: use.id, tab: t, page: p, web: w))
        }
        return out.sorted { ($0.page.agentUse?.opened ?? .distantPast) < ($1.page.agentUse?.opened ?? .distantPast) }
    }

    /// A page the caller opened, by its tab's id or name, "here", or (none given) the last it opened.
    static func ownPage(_ key: String?, of pane: TerminalView) -> Result<AgentPageRef, ProjectTools.ProjectError> {
        let k = (key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let mine = pages(of: pane)
        let list = mine.map { "\($0.id) (\($0.web.url?.absoluteString ?? $0.tab.title))" }.joined(separator: ", ")
        if k.isEmpty {
            if let last = mine.last { return .success(last) }
            return .failure(.init("You haven't opened a page: open_page opens one."))
        }
        if let p = mine.first(where: { $0.id == k }) ?? mine.last(where: { $0.tab.title.caseInsensitiveCompare(k) == .orderedSame }) { return .success(p) }
        if allTabs.contains(where: { $0.opener?.id == k || $0.title.caseInsensitiveCompare(k) == .orderedSame }) || k == "here" {
            return .failure(.init("\(k) isn't a page you opened: the page tools work only on pages you opened with open_page." + (list.isEmpty ? "" : " Yours: " + list + ".")))
        }
        return .failure(.init("There's no page \(k) open." + (list.isEmpty ? " You haven't opened any (open_page)." : " Yours: " + list + ".")))
    }

    /// The page and its web view, on the main thread; an error reply if it isn't the caller's.
    static func resolvePage(_ req: ProjectTools.Request) -> Result<AgentPageRef, Reply> {
        onMain {
            guard let pane = caller(req) else { return .failure(Reply(notInSolanum)) }
            switch ownPage(req.args["tab"] as? String, of: pane) {
            case .failure(let e): return .failure(Reply.reply(e.message, error: true))
            case .success(let r):
                r.page.showAgentSite()
                layOut(r.tab)
                return .success(r)
            }
        }
    }

    /// A tab that isn't showing, kept in its window (off where anything shows, so WebKit loads and draws its page: a web
    /// view in no window doesn't load) and laid out at the size it would have, so its page has a size to lay itself out
    /// at and be pictured at. Showing it moves it to where tabs show, as always; leaving it takes it out of the window
    /// again, until a page tool next needs it.
    static func layOut(_ tab: TabSession) {
        guard let column = tab.owner as? TabColumn, tab.view.superview !== column.content, column.content.bounds.width > 50,
              let host = column.content.superview else { return }
        let id = NSUserInterfaceItemIdentifier("solanum.agent-pages.parked")
        let holder = host.subviews.first { $0.identifier == id } ?? {
            let v = NSView(frame: NSRect(x: -40_000, y: -40_000, width: 1, height: 1))
            v.identifier = id
            v.autoresizingMask = []
            host.addSubview(v, positioned: .below, relativeTo: nil)
            return v
        }()
        if tab.view.superview !== holder { holder.addSubview(tab.view) }
        let size = column.content.bounds.size
        if tab.view.frame != NSRect(origin: .zero, size: size) { tab.view.frame = NSRect(origin: .zero, size: size) }
        tab.view.needsLayout = true
        tab.view.layoutSubtreeIfNeeded()
    }

    /// The page's title and address, and whether it's loading or shows a notice instead.
    static func status(_ r: AgentPageRef) -> String {
        onMain {
            let w = r.web
            var s = "\(r.id): " + ((w.title ?? "").isEmpty ? "(no title)" : "\"\(w.title!)\"") + " at " + (w.url?.absoluteString ?? "-")
            if w.isLoading { s += " (still loading)" }
            if let p = r.page.agentProblem { s += ". " + p }
            return s
        }
    }

    /// Until the page has loaded (or `timeout`): whether it has.
    @discardableResult
    static func waitLoaded(_ w: WKWebView, timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while onMain({ w.isLoading }) {
            if Date() >= end { return false }
            pause(0.15)
        }
        return true
    }

    private static func pagesChanged() {
        AgentsRunning.shared.setNeedsRefresh()
        NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil)
    }

    static func pagesDir() -> String {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("solanum-pages")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: open_page

    static func openPage(_ req: ProjectTools.Request) -> Data {
        var lightNote: String?
        switch highlightArg(req) {
        case .failure(let e)?: return ProjectTools.reply(e.message, error: true)
        case .success(let n)?: lightNote = n
        case nil: break
        }
        let opened: Result<(AgentPageRef, String), Reply> = onMain {
            guard let pane = caller(req) else { return .failure(Reply(notInSolanum)) }
            guard let tab = pane.tab else { return .failure(Reply.reply("This tab can't show pages.", error: true)) }
            guard Extensions.isInstalled(WebPagesExtension.id) else {
                return .failure(Reply.reply("Solanum's Web Pages extension isn't installed, and the page tools open pages in it: ask the user to install Web Pages (Extensions, on the edge strip).", error: true))
            }
            let rawURL = (req.args["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let siteName = (req.args["site"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawURL.isEmpty && !siteName.isEmpty { return .failure(Reply.reply("Give url or site, not both.", error: true)) }
            let whereTo = (req.args["where"] as? String ?? "new_tab").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["new_tab", "here", ""].contains(whereTo) else { return .failure(Reply.reply("where is new_tab or here, not \(whereTo).", error: true)) }
            let focus = req.args["focus"] as? Bool ?? false
            let reuse = req.args["reuse"] as? Bool ?? true
            let store = WebSiteStore.shared

            // The saved site, or the address.
            var saved: WebSite?
            var url: URL?
            if !siteName.isEmpty {
                guard let s = store.sites.first(where: { $0.name.caseInsensitiveCompare(siteName) == .orderedSame }) else {
                    let names = store.sites.map(\.name)
                    return .failure(Reply.reply("The user has no saved site named \(siteName) in Web Pages." + (names.isEmpty ? " They have none; use url." : " Theirs: " + names.joined(separator: ", ") + "."), error: true))
                }
                saved = s
            }

            // An existing page of the caller's, to go somewhere else in.
            let tabKey = (req.args["tab"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !tabKey.isEmpty {
                let r: AgentPageRef
                switch ownPage(tabKey, of: pane) { case .failure(let e): return .failure(Reply.reply(e.message, error: true)); case .success(let x): r = x }
                if let saved {
                    r.page.attachAgent(.init(site: saved.id, pane: pane.paneID, id: r.id, opened: r.page.agentUse?.opened ?? Date()))
                } else {
                    guard !rawURL.isEmpty else { return .failure(Reply.reply("Give the address to go to there (url), or a saved site (site).", error: true)) }
                    switch PageTools.address(rawURL, base: r.web.url) {
                    case .failure(let p): return .failure(Reply.reply(p.message, error: true))
                    case .success(let u): r.page.agentLoad(u)
                    }
                }
                layOut(r.tab)
                guard let w = r.page.agentWeb else { return .failure(Reply.reply("Couldn't open it there.", error: true)) }
                return .success((AgentPageRef(id: r.id, tab: r.tab, page: r.page, web: w), "Went to it in \(r.id)."))
            }

            if saved == nil {
                switch PageTools.address(rawURL) {
                case .failure(let p): return .failure(Reply.reply(p.message, error: true))
                case .success(let u):
                    guard WebPagesView.policy(u) == .allow else { return .failure(Reply.reply("Web Pages doesn't open \(u.absoluteString).", error: true)) }
                    url = u
                }
            }

            // Already open in a page of the caller's: that one again, loaded afresh.
            if reuse, let r = pages(of: pane).last(where: { p in
                guard let use = p.page.agentUse else { return false }
                if let saved { return use.site == saved.id }
                return store.isAgentSite(use.site) && PageTools.samePage(p.web.url ?? store.site(use.site)?.address, url)
            }) {
                if let url { r.page.agentLoad(url) } else { r.web.reload() }
                layOut(r.tab)
                return .success((r, "It was already open in \(r.id); loaded it again there."))
            }

            let site = saved ?? store.addAgentSite(url!, pane: pane.paneID)
            let what = saved.map { "\($0.name) (the user's saved site, signed in as theirs)" } ?? url!.absoluteString
            func show(in t: TabSession, id: String) -> WebPagesView? {
                let use = WebPagesView.AgentUse(site: site.id, pane: pane.paneID, id: id, opened: Date())
                WebPagesView.starting = use
                let page = Extensions.showPage(WebPagesExtension.id, in: t, focus: focus)?.pageView as? WebPagesView
                // The page was already there (in the caller's own tab): it becomes the agent's now.
                if WebPagesView.starting != nil { WebPagesView.starting = nil; page?.attachAgent(use) }
                return page
            }

            if whereTo == "here" {
                guard let page = show(in: tab, id: "here"), let w = page.agentWeb else { return .failure(Reply.reply("Couldn't open the page here.", error: true)) }
                pagesChanged()
                return .success((AgentPageRef(id: "here", tab: tab, page: page, web: w), "Opened \(what) above your terminal, in your own tab (its id: here)."))
            }
            guard let column = tab.owner as? TabColumn, let mineAt = column.tabs.firstIndex(of: tab) else {
                return .failure(Reply.reply("This tab can't open tabs; open it here instead (where: here).", error: true))
            }
            let id = "tab-\(tabCount + 1)"
            let new = column.insertTab(cwd: pane.currentDirectory ?? NSHomeDirectory(), at: min(besideCaller(tab, at: mineAt, pane: pane, in: column), column.tabs.count),
                                       group: tab.group, select: focus)
            new.opener = TabOpener(pane: pane.paneID, id: id)
            guard let page = show(in: new, id: id), let w = page.agentWeb else {
                new.terminateAll()
                column.tabDidClose(new)
                return .failure(Reply.reply("Couldn't open the page.", error: true))
            }
            // The page alone, as an extension's tab shows; Show Terminal opens a shell.
            new.hideTerminal()
            layOut(new)
            column.refreshTabBar()
            pagesChanged()
            return .success((AgentPageRef(id: id, tab: new, page: page, web: w),
                             "Opened \(what) in \(id), a tab of its own beside you" + (focus ? ", showing now." : ", in the background; it shows under you in the Agents side.")))
        }
        let r: AgentPageRef
        var said: String
        switch opened { case .failure(let d): return d.data; case .success(let x): (r, said) = x }
        // Lit for the user, as asked (highlight_tab's note).
        if let n = lightNote, let light = onMain({ caller(req).map { highlight(r.tab, .set(n), by: $0) } }) { said += " " + light }
        let loaded = (req.args["wait"] as? Bool ?? true) ? waitLoaded(r.web, timeout: 30) : true
        var text = said + "\n" + status(r)
        if !loaded { text += " It hadn't finished loading after 30 seconds." }
        text += "\nLook with page_screenshot or page_read, act with page_act; close_tab \(r.id == "here" ? "doesn't close your own tab" : r.id + " closes it")."
        return ProjectTools.reply(text)
    }

    // MARK: page_screenshot

    static func pageScreenshot(_ req: ProjectTools.Request) -> Data {
        let r: AgentPageRef
        switch resolvePage(req) { case .failure(let d): return d.data; case .success(let x): r = x }
        if let p = onMain({ r.page.agentProblem }) { return ProjectTools.reply("No picture: the page isn't showing. " + p, error: true) }
        let full = req.args["full_page"] as? Bool ?? false
        let selector = (req.args["selector"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var rect: NSRect?
        if !selector.isEmpty {
            switch runJS(r.web, """
                const el = __S.find({ selector: __a.selector });
                el.scrollIntoView({ block: 'center', inline: 'center' });
                const b = el.getBoundingClientRect();
                return { x: b.left, y: b.top, w: b.width, h: b.height, what: __S.describe(el) };
                """, args: ["selector": selector]) {
            case .error(let e): return ProjectTools.reply(e, error: true)
            case .timedOut: return ProjectTools.reply("The page didn't answer.", error: true)
            case .value(let v, _):
                guard let d = v as? [String: Any], let x = (d["x"] as? NSNumber)?.doubleValue, let y = (d["y"] as? NSNumber)?.doubleValue,
                      let w = (d["w"] as? NSNumber)?.doubleValue, let h = (d["h"] as? NSNumber)?.doubleValue else { return ProjectTools.reply("Couldn't find where it is.", error: true) }
                guard w >= 1, h >= 1 else { return ProjectTools.reply("\(d["what"] as? String ?? selector) takes no room on the page (it's hidden or empty).", error: true) }
                rect = NSRect(x: x, y: y, width: w, height: h)
            }
            pause(0.1)
        }

        let png: Data?
        var note = ""
        if full && rect == nil {
            let pdf: Result<Data, Error>? = awaitMain(timeout: 30) { done in r.web.createPDF(configuration: WKPDFConfiguration()) { done($0) } }
            switch pdf {
            case .success(let d)?: (png, note) = pngFromPDF(d)
            case .failure(let e)?: return ProjectTools.reply("Couldn't picture the whole page: \(e.localizedDescription)", error: true)
            case nil: return ProjectTools.reply("Picturing the whole page took too long.", error: true)
            }
        } else {
            let shot: (NSImage?, Error?)? = awaitMain(timeout: 20) { done in
                let cfg = WKSnapshotConfiguration()
                if let rect {
                    // The page's points to the view's: its zoom, and only what shows.
                    let z = r.web.pageZoom * r.web.magnification
                    let visible = NSRect(origin: .zero, size: r.web.bounds.size)
                    cfg.rect = NSRect(x: rect.minX * z, y: rect.minY * z, width: rect.width * z, height: rect.height * z).intersection(visible)
                }
                r.web.takeSnapshot(with: cfg) { img, err in done((img, err)) }
            }
            guard let shot else { return ProjectTools.reply("Picturing the page took too long.", error: true) }
            if let e = shot.1 { return ProjectTools.reply("Couldn't picture the page: \(e.localizedDescription)", error: true) }
            png = shot.0.flatMap(pngData)
        }
        guard let png else { return ProjectTools.reply("Couldn't picture the page.", error: true) }

        let raw = (req.args["path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String = onMain {
            guard !raw.isEmpty else {
                let stamp = Int(Date().timeIntervalSince1970 * 1000) % 100_000_000
                return (pagesDir() as NSString).appendingPathComponent("\(r.id)-\(stamp).png")
            }
            let here = caller(req)?.currentDirectory ?? NSHomeDirectory()
            let e = (raw as NSString).expandingTildeInPath
            return ((e.hasPrefix("/") ? e : (here as NSString).appendingPathComponent(e)) as NSString).standardizingPath
        }
        do {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try png.write(to: URL(fileURLWithPath: path))
        } catch {
            return ProjectTools.reply("Couldn't write \(path): \(error.localizedDescription)", error: true)
        }
        let size = NSBitmapImageRep(data: png).map { "\($0.pixelsWide)×\($0.pixelsHigh) pixels" } ?? ""
        let what = rect != nil ? "Pictured \(selector)" : full ? "Pictured the whole page" : "Pictured what shows of the page"
        return ProjectTools.reply("\(what) (\(size)) in \(path): Read it to look.\(note)\n" + status(r))
    }

    static func pngData(_ img: NSImage) -> Data? {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }

    /// The PDF's pages one above another at twice their size (less, for a very long page), on white.
    static func pngFromPDF(_ data: Data) -> (Data?, String) {
        guard let rep = NSPDFImageRep(data: data), rep.pageCount > 0 else { return (nil, "") }
        var pages: [NSRect] = []
        var height: CGFloat = 0, width: CGFloat = 0
        for i in 0..<rep.pageCount {
            rep.currentPage = i
            pages.append(rep.bounds)
            height += rep.bounds.height
            width = max(width, rep.bounds.width)
        }
        let maxPixels: CGFloat = 16_000
        let scale = max(0.25, min(2, maxPixels / max(1, height)))
        let pw = Int((width * scale).rounded()), ph = Int((height * scale).rounded())
        guard pw > 0, ph > 0, let bmp = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph, bitsPerSample: 8, samplesPerPixel: 4,
                                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return (nil, "") }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bmp)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: pw, height: ph).fill()
        var top = CGFloat(ph)
        for (i, b) in pages.enumerated() {
            rep.currentPage = i
            let h = b.height * scale
            rep.draw(in: NSRect(x: 0, y: top - h, width: b.width * scale, height: h))
            top -= h
        }
        NSGraphicsContext.restoreGraphicsState()
        return (bmp.representation(using: .png, properties: [:]), scale < 2 ? " It's a long page, so it's pictured at \(Int(scale * 100 / 2))% of the usual size." : "")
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
        if let p = onMain({ r.page.agentProblem }) { return ProjectTools.reply(head + "\nThere's nothing of the page to read. " + p, error: true) }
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
            let path = (pagesDir() as NSString).appendingPathComponent("\(r.id)-\(mode.rawValue).\(mode == .html ? "html" : "txt")")
            do { try content.write(toFile: path, atomically: true, encoding: .utf8) } catch {
                return ProjectTools.reply("Couldn't write \(path): \(error.localizedDescription)", error: true)
            }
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
        guard let got = onMain({ r.page.readConsole(all: all, levels: levels) }) else {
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
        if let p = onMain({ r.page.agentProblem }) { return ProjectTools.reply("The page isn't showing. " + p, error: true) }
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
            let path = (pagesDir() as NSString).appendingPathComponent("\(r.id)-eval-\(Int(Date().timeIntervalSince1970 * 1000) % 100_000_000).json")
            do { try result.write(toFile: path, atomically: true, encoding: .utf8) } catch {
                return ProjectTools.reply("Couldn't write \(path): \(error.localizedDescription)", error: true)
            }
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
        let before = onMain { r.page.agentConsoleCounts }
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
        let after = onMain { r.page.agentConsoleCounts }
        var text = said.joined(separator: "\n") + "\nNow " + status(r)
        if after.errors > before.errors { text += "\nIts console has \(after.errors - before.errors) new error\(after.errors - before.errors == 1 ? "" : "s") since: page_console shows them." }
        return ProjectTools.reply(text, error: failed)
    }

    static func targetArgs(_ t: PageTools.Target) -> [String: Any] {
        ["selector": t.selector ?? NSNull(), "text": t.text ?? NSNull()]
    }

    /// One action; what it did, in words.
    static func act(_ a: PageTools.Action, on r: AgentPageRef) -> Result<String, ProjectTools.ProjectError> {
        func js(_ body: String, _ args: [String: Any], settle: Bool = true) -> Result<String, ProjectTools.ProjectError> {
            if let p = onMain({ r.page.agentProblem }) { return .failure(.init("The page isn't showing. " + p)) }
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
        case .navigate(let where_):
            let w = r.web
            switch where_.lowercased() {
            case "back":
                guard onMain({ w.canGoBack }) else { return .failure(.init("There's no page to go back to.")) }
                onMain { w.goBack() }
            case "forward":
                guard onMain({ w.canGoForward }) else { return .failure(.init("There's no page to go forward to.")) }
                onMain { w.goForward() }
            case "reload":
                onMain { if r.page.problems[r.page.agentUse?.site ?? ""] != nil { r.page.retry() } else { w.reload() } }
            default:
                switch PageTools.address(where_, base: onMain { w.url }) {
                case .failure(let p): return .failure(.init(p.message))
                case .success(let u): onMain { r.page.agentLoad(u) }
                }
            }
            pause(0.2)
            let done = waitLoaded(w, timeout: 30)
            return .success("Went " + (["back", "forward"].contains(where_.lowercased()) ? where_.lowercased() : where_.lowercased() == "reload" ? "nowhere: reloaded" : "to \(where_)") + (done ? "." : "; it hadn't loaded after 30 seconds."))
        case .wait(let wait, let timeout):
            let end = Date().addingTimeInterval(timeout)
            let started = Date()
            switch wait {
            case .load:
                while Date() < end {
                    if !onMain({ r.web.isLoading }),
                       case .value(let v, _) = runJS(r.web, "const n = window.__solanumNet; return document.readyState === 'complete' && (!n || (n.inflight === 0 && Date.now() - n.last > 500));", timeout: 2),
                       v as? Bool == true {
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

    private static func seconds(_ t: Double) -> String {
        t == 1 ? "1 second" : t == t.rounded() ? "\(Int(t)) seconds" : String(format: "%.1f seconds", t)
    }

    /// After a click or a key: a moment for what it set off, and if that's a new page, until it's loaded.
    static func settleAfter(_ w: WKWebView) {
        pause(0.3)
        waitLoaded(w, timeout: 15)
    }
}
