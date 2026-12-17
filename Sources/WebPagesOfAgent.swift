import AppKit
import WebKit

// A page an agent opened (open_page) shows in its bar the pages that agent has open, and none of the user's own sites: a
// click goes to one of those, in its own tab, and can't put another site where the agent's page was. Their names and which
// of them fit are Core's (PageTools), shared with Windows.

extension WebPagesView {
    /// The pages open now from the agent whose page this is, oldest first, this one among them; empty on the user's own.
    var agentPages: [(tab: TabSession, page: WebPagesView)] {
        guard let mine = agentUse?.pane else { return [] }
        return Extensions.openPages(WebPagesExtension.id)
            .compactMap { t, ed in (ed.pageView as? WebPagesView).flatMap { p in p.agentUse?.pane == mine ? (t, p) : nil } }
            .sorted { ($0.1.agentUse?.opened ?? .distantPast) < ($1.1.agentUse?.opened ?? .distantPast) }
    }

    /// What names the agent's page: its title, and where it is.
    var agentPlace: (title: String?, url: URL?) {
        let at = agentUse?.site, w = agentWeb
        return (w?.title, w?.url ?? store.site(at)?.address)
    }

    /// The agent's pages' bars say its other pages too: drawn again as one loads, opens or closes.
    static func redrawAgentBars() {
        for (_, ed) in Extensions.openPages(WebPagesExtension.id) {
            if let p = ed.pageView as? WebPagesView, p.agentUse != nil { p.redrawBar() }
        }
    }

    /// To another of the agent's pages: its tab.
    func goToAgentPage(_ tab: TabSession) {
        guard let column = tab.owner as? TabColumn, let i = column.tabs.firstIndex(where: { $0 === tab }) else { return NSSound.beep() }
        if column.activeTab !== tab { column.select(index: i) }
        if let w = tab.view.window, w !== window, !Headless.active { w.makeKeyAndOrderFront(nil) }
    }

    /// One of the agent's pages closed: its tab; one above the agent's own terminal only goes back to the user's sites.
    func closeAgentPage(_ tab: TabSession, _ page: WebPagesView) {
        if page.agentUse?.id == "here" { return page.leaveAgent() }
        // From the page itself, to the one beside it rather than wherever the tab bar would go.
        let list = agentPages
        if tab === (tab.owner as? TabColumn)?.activeTab, let i = list.firstIndex(where: { $0.tab === tab }), list.count > 1 {
            goToAgentPage(list[i + 1 < list.count ? i + 1 : i - 1].tab)
        }
        (tab.owner as? TabColumn)?.closeTabs([tab])
        DispatchQueue.main.async { Self.redrawAgentBars() }
    }

    func showAgentPageMenu(_ tab: TabSession, _ page: WebPagesView, name: String, rect: NSRect) {
        let url = page.agentPlace.url
        ThemedDropdown.show([
            .header(name),
            .item("Copy Address", symbol: "doc.on.doc") {
                AgentChats.clipboard.clearContents()
                AgentChats.clipboard.setString(url?.absoluteString ?? "", forType: .string)
            },
            .item("Open in Browser", symbol: "safari") { [weak self] in self?.openInBrowser(url) },
            .separator,
            .item("Close Page", symbol: "xmark") { [weak self, weak page] in if let page { self?.closeAgentPage(tab, page) } },
        ], under: bar, rect: rect, minWidth: 200, searchable: false)
    }
}

extension WebBar {
    /// The agent's pages, a chip each with the one showing picked out, in the sites' row; those that don't fit go under
    /// "N more". The one showing is always among those drawn.
    func renderAgentPages(_ page: WebPagesView, width w: CGFloat, pad: CGFloat) {
        let list = page.agentPages
        let names = PageTools.names(list.map { $0.page.agentPlace })
        let font = NSFont.systemFont(ofSize: 12.5, weight: .medium), bold = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        let widths = names.map { min(200, PageCanvas.textWidth($0, bold)) + 42 }
        let shown = PageTools.fitting(widths.map(Double.init), gap: 6, more: 96, room: Double(w - pad * 2), current: list.firstIndex { $0.page === page })
        agentChips = []
        var x = pad
        for i in shown {
            let (tab, p) = list[i], id = "agent.\(i)", on = p === page, r = NSRect(x: x, y: 8, width: widths[i], height: 28)
            let hovered = hover == id || hover == "agentx.\(i)"
            if on {
                fill(r, th.accent.withAlphaComponent(th.isDark ? 0.22 : 0.16), radius: 14)
                stroke(r, th.accent.withAlphaComponent(0.55), radius: 14)
            } else {
                fill(r, th.foreground.withAlphaComponent(hovered ? 0.10 : 0.05), radius: 14)
            }
            symbol("sparkles", NSRect(x: r.minX + 10, y: r.minY, width: 14, height: r.height), on ? th.accent : th.dimText, size: 10, weight: .semibold)
            text(names[i], on ? bold : font, on ? th.foreground : th.foreground.withAlphaComponent(0.85), x: r.minX + 27, y: r.minY + 6,
                 width: r.width - 37 - (hovered ? 14 : 0))
            hit(r, id) { [weak page] in page?.goToAgentPage(tab) }
            if hovered {
                let xr = NSRect(x: r.maxX - 22, y: r.midY - 8, width: 16, height: 16), over = hover == "agentx.\(i)"
                if over { fill(xr, th.foreground.withAlphaComponent(0.14), radius: 8) }
                symbol("xmark", xr, th.foreground.withAlphaComponent(over ? 0.95 : 0.6), size: 8, weight: .bold)
                hit(xr.insetBy(dx: -2, dy: -2), "agentx.\(i)") { [weak page, weak p] in if let p { page?.closeAgentPage(tab, p) } }
            }
            agentChips.append((i, r, p.agentPlace.url?.absoluteString ?? names[i]))
            x += r.width + 6
        }
        guard shown.count < list.count else { return }
        let label = "\(list.count - shown.count) more"
        let r = NSRect(x: x, y: 8, width: PageCanvas.textWidth(label, font) + 34, height: 28)
        fill(r, th.foreground.withAlphaComponent(hover == "more" ? 0.10 : 0.05), radius: 14)
        text(label, font, th.foreground.withAlphaComponent(0.85), x: r.minX + 12, y: r.minY + 6, width: r.width - 30)
        symbol("chevron.down", NSRect(x: r.maxX - 20, y: r.minY, width: 12, height: r.height), th.dimText, size: 8.5, weight: .bold)
        // All of them, to go through in one place.
        hit(r, "more") { [weak self, weak page] in
            guard let self, let page else { return }
            let items = list.indices.map { i in
                DropdownItem.item(names[i], checked: list[i].page === page, detail: list[i].page.agentPlace.url?.absoluteString ?? "") { [weak page] in page?.goToAgentPage(list[i].tab) }
            }
            ThemedDropdown.show(items, under: self, rect: r, minWidth: 260, searchable: list.count > 8)
        }
    }

    /// A right-click on one of the agent's chips: its menu. Whether it was on one.
    func agentMenu(at p: NSPoint) -> Bool {
        guard let page, let c = agentChips.first(where: { $0.rect.contains(p) }), page.agentPages.indices.contains(c.index) else { return false }
        let (tab, of) = page.agentPages[c.index]
        page.showAgentPageMenu(tab, of, name: PageTools.names(page.agentPages.map { $0.page.agentPlace })[c.index], rect: c.rect)
        return true
    }
}
