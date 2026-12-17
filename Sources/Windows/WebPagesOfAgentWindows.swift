import CCanvas
import Foundation
import WinSDK

// A page an agent opened (open_page) shows in its bar the pages that agent has open, and none of the user's own sites, as on
// the Mac (WebPagesOfAgent.swift there): a click goes to one of those, in its own tab, and can't put another site where the
// agent's page was. Their names and which of them fit are Core's (PageTools).

extension WebPagesPanel {
    /// The pages open now from the agent whose page this is, oldest first, this one among them; empty on the user's own.
    var agentPages: [(tab: TerminalPane, page: WebPagesPanel)] {
        guard let mine = agentUse?.pane else { return [] }
        return Projects.allPanes.flatMap { tab in tab.editors.compactMap { $0.panel as? WebPagesPanel }.filter { $0.agentUse?.pane == mine }.map { (tab, $0) } }
            .sorted { ($0.1.agentUse?.opened ?? .distantPast) < ($1.1.agentUse?.opened ?? .distantPast) }
    }

    /// What names the agent's page: its title, and where it is.
    var agentPlace: (title: String?, url: URL?) {
        guard let use = agentUse else { return (nil, nil) }
        // (With a notice in its place, the page has the browser's error page's title: not one to go by.)
        let at = siteID == use.site ? shownAddress : agentWeb?.url
        return (siteID == use.site && state != .page ? nil : agentWeb?.title, at.flatMap { URL(string: $0) } ?? WebPagesStore.site(use.site)?.address)
    }

    /// The agent's pages' bars say its other pages too: drawn again as one loads, opens or closes.
    static func redrawAgentBars() {
        for w in TerminalWindow.allWindows where w.panes.contains(where: { p in p.editors.contains { ($0.panel as? WebPagesPanel)?.agentUse != nil } }) { w.invalidateForWebPages() }
    }

    /// To another of the agent's pages: its tab.
    func goToAgentPage(_ tab: TerminalPane, _ page: WebPagesPanel? = nil) {
        guard let window = tab.host, let i = window.panes.firstIndex(where: { $0 === tab }) else { return }
        if window.activePane !== tab { window.selectTab(i) }
        // (One above the agent's own terminal can be behind a file there.)
        if let page, let k = tab.editors.firstIndex(where: { $0.panel === page }) { tab.activeEditor = k; window.invalidateForWebPages() }
        if window.hwnd != parent { window.goTo(tab) }
    }

    /// One of the agent's pages closed: its tab; one above the agent's own terminal only goes back to the user's sites.
    func closeAgentPage(_ tab: TerminalPane, _ page: WebPagesPanel) {
        if page.agentUse?.id == "here" { return page.leaveAgent() }
        guard let window = tab.host else { return }
        // From the page itself, to the one beside it rather than wherever the tab bar would go.
        let list = agentPages
        if window.activePane === tab, let i = list.firstIndex(where: { $0.tab === tab }), list.count > 1 {
            goToAgentPage(list[i + 1 < list.count ? i + 1 : i - 1].tab)
        }
        if let i = window.panes.firstIndex(where: { $0 === tab }) { window.closeTab(i) }
        Self.redrawAgentBars()
    }

    /// Its chips in the bar's first row, `bar`, the one showing picked out; those that don't fit go under "N more". The one
    /// showing is always among those drawn.
    func drawAgentPages(_ p: PanelPaint, bar: UIRect, pad: Float, chipY: Float, chipH: Float) {
        let s = p.scale, c = p.canvas.raw, fg = p.fg, accent = TerminalPalette.accent, round = chipH / 2, list = agentPages
        let names = PageTools.names(list.map { $0.page.agentPlace })
        let widths = names.map { min(200 * s, p.width($0, pixels: 12.5, semibold: true)) + 42 * s }
        let shown = PageTools.fitting(widths.map(Double.init), gap: Double(6 * s), more: Double(96 * s), room: Double(bar.width - pad * 2),
                                      current: list.firstIndex { $0.page === self })
        var x = bar.x + pad
        for i in shown {
            let id = "agent:\(i)", xid = "agentx:\(i)", on = list[i].page === self, hot = hovered == id || hovered == xid
            let r = UIRect(x: x, y: chipY, width: widths[i], height: chipH)
            if on {
                sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, round, accent, TerminalPalette.isDark ? 0.22 : 0.16)
                sol_canvas_stroke_rounded(c, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, round, accent, 0.55, 1)
            } else {
                sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, round, fg, hot ? 0.10 : 0.05)
            }
            PromptChangesPanel.sparkles(p, UIRect(x: r.x + 10 * s, y: r.y + 8 * s, width: 12 * s, height: 12 * s), color: on ? accent : fg, alpha: on ? 1 : 0.55)
            p.label(names[i], UIRect(x: r.x + 27 * s, y: r.y, width: r.width - 37 * s - (hot ? 14 * s : 0), height: r.height), semibold: on, alpha: on ? 1 : 0.85)
            parts.append((id, r))
            if hot {
                let xr = UIRect(x: r.maxX - 22 * s, y: (r.midY - 8 * s).rounded(), width: 16 * s, height: 16 * s)
                if hovered == xid { sol_canvas_fill_rounded(c, xr.x, xr.y, xr.width, xr.height, 8 * s, fg, 0.14) }
                p.icon(0xE711, xr, pixels: 8, alpha: hovered == xid ? 0.95 : 0.6)
                parts.append((xid, UIRect(x: xr.x - 2 * s, y: xr.y - 2 * s, width: xr.width + 4 * s, height: xr.height + 4 * s)))
            }
            x += r.width + 6 * s
        }
        guard shown.count < list.count else { return }
        let label = "\(list.count - shown.count) more"
        let r = UIRect(x: x, y: chipY, width: p.width(label) + 34 * s, height: chipH)
        sol_canvas_fill_rounded(c, r.x, r.y, r.width, r.height, round, fg, hovered == "more" ? 0.10 : 0.05)
        p.label(label, UIRect(x: r.x + 12 * s, y: r.y, width: r.width - 30 * s, height: r.height), alpha: 0.85)
        p.icon(0xE70D, UIRect(x: r.maxX - 20 * s, y: r.y, width: 12 * s, height: r.height), pixels: 8.5, alpha: 0.55)
        parts.append(("more", r))
    }

    /// "agent:2", "agentx:2": which of its pages.
    private func agentPage(_ id: String) -> (tab: TerminalPane, page: WebPagesPanel, name: String)? {
        let list = agentPages
        guard let i = id.split(separator: ":").last.flatMap({ Int($0) }), list.indices.contains(i) else { return nil }
        return (list[i].tab, list[i].page, PageTools.names(list.map { $0.page.agentPlace })[i])
    }

    /// A chip pressed, or the × on it. Whether it was one of these.
    func pressAgentPage(_ id: String) -> Bool {
        guard id.hasPrefix("agent:") || id.hasPrefix("agentx:") else { return false }
        if let at = agentPage(id) { if id.hasPrefix("agentx:") { closeAgentPage(at.tab, at.page) } else { goToAgentPage(at.tab, at.page) } }
        return true
    }

    /// All of them, under "N more", to go through in one place.
    func listAgentPages(under r: UIRect) {
        let list = agentPages, names = PageTools.names(list.map { $0.page.agentPlace })
        showMenu(list.indices.map { i in
            MenuItem(title: names[i], isChecked: list[i].page === self, detail: list[i].page.agentPlace.url?.absoluteString) { [weak self, weak tab = list[i].tab, weak page = list[i].page] in
                if let tab { self?.goToAgentPage(tab, page) }
            }
        }, r.x, r.maxY + 4)
    }

    /// A right-click on one of the agent's chips: its menu.
    func agentPageMenu(_ id: String) {
        guard let at = agentPage(id), let chip = parts.first(where: { $0.id == "agent:" + (id.split(separator: ":").last ?? "") })?.rect else { return }
        let url = at.page.agentPlace.url?.absoluteString ?? ""
        showMenu([
            .header(at.name),
            MenuItem(title: "Copy Address", icon: 0xE8C8) { [weak self] in self?.copy(url) },
            MenuItem(title: "Open in Browser", icon: 0xE8A7) { [weak self] in if !url.isEmpty { self?.openInBrowser(url) } },
            .separator,
            MenuItem(title: "Close Page", icon: 0xE711) { [weak self, weak tab = at.tab, weak page = at.page] in if let tab, let page { self?.closeAgentPage(tab, page) } },
        ], chip.x, chip.maxY + 4)
    }
}
