import AppKit
import WebKit

// Open Preview (right-click a Markdown file in the sidebar): the file rendered the way GitHub shows it, in the
// theme's colors, in a tab above the terminal. MarkdownHTML (in Core) makes its HTML; the page has scripts turned off, and
// links open in the browser.

extension MarkdownHTML {
    /// A full page in GitHub's layout, colored by `theme`; `base` resolves relative links and images.
    static func page(_ body: String, theme th: Theme, base: URL?) -> String {
        let bg = th.background.hexString, fg = th.foreground.hexString, accent = th.accent.hexString
        let dim = th.dimText.hexString, border = th.border.hexString, surface = th.surface.hexString
        return """
        <!doctype html><html><head><meta charset="utf-8">\(base.map { "<base href=\"\(escape($0.absoluteString))\">" } ?? "")
        <style>
        :root { color-scheme: \(th.isDark ? "dark" : "light"); }
        html { background: \(bg); }
        body { margin: 0 auto; max-width: 880px; padding: 28px 36px 60px; color: \(fg); background: \(bg);
               font: 15px/1.6 -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
        h1, h2, h3, h4, h5, h6 { margin: 24px 0 16px; font-weight: 600; line-height: 1.25; }
        h1 { font-size: 2em; padding-bottom: .3em; border-bottom: 1px solid \(border); }
        h2 { font-size: 1.5em; padding-bottom: .3em; border-bottom: 1px solid \(border); }
        h3 { font-size: 1.25em; } h4 { font-size: 1em; } h5 { font-size: .875em; } h6 { font-size: .85em; color: \(dim); }
        p, ul, ol, blockquote, pre, table { margin: 0 0 16px; }
        a { color: \(accent); text-decoration: none; } a:hover { text-decoration: underline; }
        ul, ol { padding-left: 2em; } li + li { margin-top: .25em; } li.task { list-style: none; margin-left: -1.4em; }
        li > ul, li > ol { margin: .25em 0 0; }
        blockquote { padding: 0 1em; color: \(dim); border-left: .25em solid \(border); margin-left: 0; }
        code { font: 85% ui-monospace, SFMono-Regular, Menlo, monospace; padding: .2em .4em; border-radius: 6px; background: \(surface); }
        pre { padding: 16px; overflow: auto; border-radius: 6px; background: \(surface); line-height: 1.45; }
        pre code { padding: 0; background: none; font-size: 85%; }
        hr { height: .25em; padding: 0; margin: 24px 0; background: \(border); border: 0; }
        table { border-collapse: collapse; display: block; overflow: auto; }
        th, td { padding: 6px 13px; border: 1px solid \(border); } th { font-weight: 600; }
        tr:nth-child(2n) td { background: \(surface); }
        img { max-width: 100%; } kbd { font: 11px ui-monospace, monospace; padding: 3px 5px; border: 1px solid \(border); border-radius: 6px; }
        </style></head><body>
        \(body)
        </body></html>
        """
    }
}

/// The rendered page. Links open in the browser (or scroll, within the page); relative images load from the file's
/// folder on this Mac.
final class MarkdownPreviewView: NSView, WKNavigationDelegate {
    private let web: WKWebView
    private var scrollY: Double = 0
    private var pageFile: URL?
    private var folder: URL?

    override init(frame: NSRect) {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        web = WKWebView(frame: .zero, configuration: config)
        super.init(frame: frame)
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        addSubview(web)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { if let f = pageFile { try? FileManager.default.removeItem(at: f) } }

    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        web.frame = bounds
    }

    /// Renders `markdown`; `folder` is the file's folder on this Mac (nil for an ssh file: its images can't load).
    func show(_ markdown: String, folder: URL?) {
        self.folder = folder
        let html = MarkdownHTML.page(MarkdownHTML.render(markdown), theme: Config.shared.theme, base: folder)
        // Keep the place when re-rendering after a save.
        web.evaluateJavaScript("window.scrollY") { [weak self] y, _ in
            guard let self else { return }
            self.scrollY = (y as? Double) ?? 0
            // From a file, so the page may read images next to the Markdown (loadHTMLString can't).
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("solanum-preview-\(ObjectIdentifier(self).hashValue).html")
            guard (try? html.write(to: file, atomically: true, encoding: .utf8)) != nil else {
                self.web.loadHTMLString(html, baseURL: folder)
                return
            }
            self.pageFile = file
            self.web.loadFileURL(file, allowingReadAccessTo: URL(fileURLWithPath: "/"))
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if scrollY > 0 { webView.evaluateJavaScript("window.scrollTo(0, \(scrollY))") }
        // Shown again (the file changed) while find's open: its matches again.
        if let f = lastFind { find(f.query, f.options, f.done) }
    }

    // MARK: Find (⌘F), as in the file editor and the terminal

    /// What's being looked for, to find again when the page is shown again; nil with find closed.
    private var lastFind: (query: String, options: EditorFindOptions, done: (Int) -> Void)?

    /// The page's own scripts are off; these are Solanum's (which still run). Marks each match in the page's text, the
    /// current one brighter, scrolled to the middle.
    private static let findScript = #"""
    if (!window.solanumFind) {
      window.solanumMarks = []; window.solanumCurrent = -1;
      window.solanumClearFind = function () {
        document.querySelectorAll('mark.solanum-find').forEach(function (m) {
          var p = m.parentNode; p.replaceChild(document.createTextNode(m.textContent), m); p.normalize();
        });
        window.solanumMarks = []; window.solanumCurrent = -1;
      };
      window.solanumFind = function (q, matchCase, wholeWord, regex) {
        window.solanumClearFind();
        if (!document.getElementById('solanum-find-style')) {
          var s = document.createElement('style'); s.id = 'solanum-find-style';
          s.textContent = 'mark.solanum-find{background:rgba(255,214,0,.35);color:inherit;border-radius:2px}' +
                          'mark.solanum-find.current{background:#ff9632;color:#000}';
          document.head.appendChild(s);
        }
        if (!q) return 0;
        var pattern = regex ? q : q.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
        if (wholeWord) pattern = '\\b(?:' + pattern + ')\\b';
        var re; try { re = new RegExp(pattern, matchCase ? 'g' : 'gi'); } catch (e) { return -1; }
        var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, { acceptNode: function (n) {
          return /^(SCRIPT|STYLE)$/.test(n.parentNode.nodeName) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT; } });
        var nodes = []; while (walker.nextNode()) nodes.push(walker.currentNode);
        for (var i = 0; i < nodes.length && window.solanumMarks.length < 10000; i++) {
          var node = nodes[i], text = node.nodeValue, last = 0, frag = null, m;
          re.lastIndex = 0;
          while ((m = re.exec(text)) !== null) {
            if (m[0].length === 0) { re.lastIndex++; continue; }
            if (!frag) frag = document.createDocumentFragment();
            frag.appendChild(document.createTextNode(text.slice(last, m.index)));
            var mark = document.createElement('mark'); mark.className = 'solanum-find'; mark.textContent = m[0];
            frag.appendChild(mark); window.solanumMarks.push(mark);
            last = m.index + m[0].length;
          }
          if (frag) { frag.appendChild(document.createTextNode(text.slice(last))); node.parentNode.replaceChild(frag, node); }
        }
        return window.solanumMarks.length;
      };
      window.solanumFindStep = function (d) {
        var n = window.solanumMarks.length; if (!n) return 0;
        if (window.solanumCurrent >= 0) window.solanumMarks[window.solanumCurrent].classList.remove('current');
        window.solanumCurrent = (window.solanumCurrent + d + n) % n;
        var m = window.solanumMarks[window.solanumCurrent]; m.classList.add('current'); m.scrollIntoView({ block: 'center' });
        return window.solanumCurrent + 1;
      };
    }
    """#

    private static func jsString(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    /// Bumped by each find, so an answer for one that's been overtaken (typing) is dropped.
    private var findGeneration = 0

    /// Marks `query`'s matches and goes to the first, in one call (two would let a later find land between them);
    /// `done` gets how many (-1: a regular expression that doesn't parse).
    func find(_ query: String, _ o: EditorFindOptions, _ done: @escaping (Int) -> Void) {
        lastFind = (query, o, done)
        findGeneration += 1
        let generation = findGeneration
        let call = "(function(){ var n = solanumFind(\(Self.jsString(query)), \(o.matchCase), \(o.wholeWord), \(o.regex)); if (n > 0) solanumFindStep(1); return n; })()"
        web.evaluateJavaScript(Self.findScript + call) { [weak self] result, _ in
            guard self?.findGeneration == generation else { return }
            done((result as? NSNumber)?.intValue ?? 0)
        }
    }

    /// The next match (`d` 1) or the one before (-1); `done` gets which (from 1).
    func findStep(_ d: Int, _ done: @escaping (Int) -> Void) {
        web.evaluateJavaScript("window.solanumFindStep ? solanumFindStep(\(d)) : 0") { result, _ in done((result as? NSNumber)?.intValue ?? 0) }
    }

    func clearFind() {
        lastFind = nil
        web.evaluateJavaScript("window.solanumClearFind && solanumClearFind()")
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard action.navigationType == .linkActivated, let url = action.request.url else { return decisionHandler(.allow) }
        // A link to a heading on this page ("#install", resolved against the file's folder) scrolls there.
        if let id = url.fragment, url.path == webView.url?.path || url.standardizedFileURL.path == folder?.standardizedFileURL.path {
            let q = id.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
            webView.evaluateJavaScript("document.getElementById('\(q)')?.scrollIntoView()")
            return decisionHandler(.cancel)
        }
        NSWorkspace.shared.open(url)
        decisionHandler(.cancel)
    }
}
