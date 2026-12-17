import AppKit

// Whose files the Files side shows, in a project whose workers have worktrees of their own: a banner in that one's color over
// the tree, with a square for each of the others. A click on one goes to the same folder there, the tab staying where it is
// (it's the side's pin, which each tab keeps). The rules are Core's (FilePlaces), shared with Windows.

extension Projects {
    /// The project's checkouts: its Lead's, then each worker's that has one of its own. Fewer than two: nothing to go between.
    static func places(_ p: ProjectInfo) -> [FilePlace] {
        let workers = projectWorkers(p).compactMap { w -> FilePlace? in
            guard let wt = w.info.worktree else { return nil }
            return FilePlace(name: w.info.name, folder: wt.folder, branch: wt.branch, color: p.colors[w.info.name] ?? 0, changed: w.info.live.files)
        }
        return workers.isEmpty ? [] : [FilePlace(name: "Lead", folder: p.folder, branch: AgentWords.branch(of: p.folder))] + workers
    }

    /// Whose copy a file on this Mac is, of every project's.
    static func place(of path: String) -> FilePlace? {
        for p in allProjects() {
            let all = places(p)
            if let i = FilePlaces.owner(of: path, in: all) { return all[i] }
        }
        return nil
    }
}

extension FilePlace {
    /// Its color, as it's drawn: the theme's accent for the Lead.
    func tint(_ th: Theme) -> NSColor { color.map(WorkerTint.color) ?? th.accent }
}

final class FilesBanner: PageCanvas, DropdownAnchor {
    static let height: CGFloat = 42
    private(set) var places: [FilePlace] = []
    /// The one shown; nil: a folder that's none of theirs.
    private(set) var current: Int?
    /// The folder shown inside it ("Sources/Core"), when it isn't its top one.
    private var inside = ""
    var onPick: ((Int) -> Void)?
    var dropdownWanted: Bool { !isHidden }
    var dropdownOpen = false { didSet { needsDisplay = true } }

    private static let nameFont = NSFont.systemFont(ofSize: 13, weight: .semibold), subFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
    private static let cell: CGFloat = 23, gap: CGFloat = 2

    func show(_ places: [FilePlace], current: Int?, inside: String) {
        guard places != self.places || current != self.current || inside != self.inside else { return }
        (self.places, self.current, self.inside) = (places, current, inside)
        needsDisplay = true
    }

    override func tip(for id: String) -> String? {
        if id == "list" { return current.map { places[$0].folder } ?? "Whose files to show" }
        guard id.hasPrefix("place."), let i = Int(id.dropFirst(6)), places.indices.contains(i) else { return nil }
        return i == current ? "\(places[i].name)'s files" : "Show \(places[i].name)'s files"
    }

    /// The Lead's star or a worker's square, centered in `r`.
    private func mark(_ p: FilePlace, in r: NSRect, size: CGFloat) {
        if p.isLead { return symbol("star.fill", r, p.tint(th), size: size, weight: .semibold) }
        fill(NSRect(x: r.midX - size / 2, y: r.midY - size / 2, width: size, height: size), p.tint(th), radius: size * 0.3)
    }

    override func render() -> CGFloat {
        guard !places.isEmpty else { return Self.height }
        let r = NSRect(x: 8.5, y: 0.5, width: bounds.width - 17, height: Self.height - 1), now = current.map { places[$0] }
        let tint = now?.tint(th) ?? th.dimText
        fill(r, tint.withAlphaComponent(th.isDark ? 0.22 : 0.16), radius: 9)
        stroke(r, tint.withAlphaComponent(0.6), radius: 9)
        // The squares at the right: as many as leave the name its room, the one shown always among them.
        let least: CGFloat = 92
        let shown = PageTools.fitting(places.map { _ in Double(Self.cell) }, gap: Double(Self.gap), more: 20, room: Double(max(0, r.width - least - 10)), current: current)
        let more = places.count - shown.count
        var x = r.maxX - 8 - CGFloat(shown.count) * (Self.cell + Self.gap) + Self.gap - (more > 0 ? 22 : 0)
        let left = x
        for i in shown {
            let p = places[i], c = NSRect(x: x, y: r.midY - Self.cell / 2, width: Self.cell, height: Self.cell), id = "place.\(i)"
            if i == current {
                fill(c, p.tint(th).withAlphaComponent(0.34), radius: 7)
                stroke(c.insetBy(dx: 0.5, dy: 0.5), p.tint(th), radius: 7, width: 1.3)
            } else if hover == id { fill(c, th.foreground.withAlphaComponent(0.12), radius: 7) }
            mark(p, in: c, size: p.isLead ? 10 : 10.5)
            hit(c.insetBy(dx: -Self.gap / 2, dy: -6), id) { [weak self] in self?.onPick?(i) }
            x += Self.cell + Self.gap
        }
        if more > 0 {
            text("+\(more)", .systemFont(ofSize: 11, weight: .medium), th.dimText, x: x, y: r.midY - 7, width: 22)
            hit(NSRect(x: x - 2, y: r.minY, width: 26, height: r.height), "more") { [weak self] in self?.list() }
        }
        // Whose: its name, and under it its branch (after the folder, inside it).
        // (Where there's little room its own mark goes: the picked square says it, and the name needs it more.)
        let marked = left - r.minX > 138, tx = r.minX + (marked ? 29 : 10), room = left - (marked ? 8 : 5) - tx
        if hover == "list" || dropdownOpen { fill(NSRect(x: r.minX + 3, y: r.minY + 3, width: left - r.minX - 7, height: r.height - 6), th.foreground.withAlphaComponent(0.06), radius: 7) }
        if let now, marked { mark(now, in: NSRect(x: r.minX + 8, y: r.minY, width: 16, height: r.height), size: 11) }
        let nw = text(now?.name ?? "Another folder", Self.nameFont, th.foreground, x: tx, y: r.minY + 4.5, width: room - 14)
        symbol("chevron.down", NSRect(x: tx + min(nw, room - 14) + 3, y: r.minY + 5, width: 11, height: 16), th.dimText, size: 8, weight: .bold)
        let sub = [inside, now?.branch ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        text(sub, Self.subFont, th.foreground.withAlphaComponent(0.62), x: tx, y: r.minY + 21.5, width: room)
        hit(NSRect(x: r.minX, y: r.minY, width: left - r.minX - 4, height: r.height), "list") { [weak self] in self?.list() }
        return Self.height
    }

    /// All of them, with their branches and how much they've changed.
    private func list() {
        let items = places.enumerated().map { i, p in
            DropdownItem.item(p.name, checked: i == current, detail: [p.branch, p.changes].compactMap { $0 }.joined(separator: " · "), color: p.tint(th)) { [weak self] in self?.onPick?(i) }
        }
        ThemedDropdown.show([.header("Whose files")] + items, under: self, rect: NSRect(x: 8, y: 0, width: bounds.width - 16, height: Self.height), minWidth: bounds.width - 16, searchable: items.count > 8)
    }
}
