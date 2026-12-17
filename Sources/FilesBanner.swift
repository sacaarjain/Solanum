import AppKit

// Whose files the Files side shows, in a project with more than one checkout: their names in a row over the tree, as tabs. A
// click on one goes to the same folder there, the tab of the window staying where it is (it's the side's pin, which each tab
// keeps). The rules are Core's (FilePlaces), shared with Windows.

extension Projects {
    /// Each repository's worktrees by the folder asked from, read again every fifteen seconds or so while asked for.
    private static var trees: [String: (list: [(folder: String, branch: String?)]?, at: Date)] = [:]

    private static func worktrees(of folder: String) -> [(folder: String, branch: String?)]? {
        let had = trees[folder]
        if let had, Date().timeIntervalSince(had.at) < 15 { return had.list }
        trees[folder] = (had?.list, Date())
        DispatchQueue.global(qos: .utility).async {
            let list = FilePlaces.trees(sh("git worktree list --porcelain", in: folder, timeout: 5).out)
            DispatchQueue.main.async {
                trees[folder] = (list, Date())
                let same = had?.list.map { $0.count == list.count && zip($0, list).allSatisfy { $0 == $1 } } ?? list.isEmpty
                if !same { NotificationCenter.default.post(name: AgentWords.factsChanged, object: nil) }
            }
        }
        return had?.list
    }

    /// The project's checkouts (FilePlaces.all). Fewer than two: none, as there's nothing to go between.
    static func places(_ p: ProjectInfo) -> [FilePlace] {
        let workers = projectWorkers(p).map { w in
            FilePlaces.Worker(name: w.info.name, color: p.colors[w.info.name] ?? 0, worktree: w.info.worktree.map { ($0.folder, $0.branch) },
                              cwd: w.tab.focusedPane.remote == nil ? w.tab.focusedPane.currentDirectory : nil, changed: w.info.worktree == nil ? nil : w.info.live.files)
        }
        let column = p.lead?.owner as? TabColumn
        let tabs = (column?.tabs ?? []).filter { $0.worker == nil && $0 !== p.lead }.compactMap { t in
            t.focusedPane.remote == nil ? t.focusedPane.currentDirectory.map { (title: t.title, cwd: $0) } : nil
        }
        return FilePlaces.all(lead: p.folder, branch: AgentWords.branch(of: p.folder), workers: workers, trees: worktrees(of: p.folder), skip: [Updater.worktree], tabs: tabs)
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
    func tint(_ th: Theme) -> NSColor { spare ? th.dimText : color.map(WorkerTint.color) ?? th.accent }
}

final class FilesBanner: PageCanvas, DropdownAnchor {
    static let height: CGFloat = 49
    private(set) var places: [FilePlace] = []
    /// The one shown; nil: a folder that's none of theirs.
    private(set) var current: Int?
    /// The folder shown inside it ("Sources/Core"), when it isn't its top one.
    private var inside = ""
    var onPick: ((Int) -> Void)?
    var dropdownWanted: Bool { !isHidden }
    var dropdownOpen = false { didSet { needsDisplay = true } }

    private static let font = NSFont.systemFont(ofSize: 12.5, weight: .medium), bold = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let subFont = NSFont.systemFont(ofSize: 10.5), moreFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private static let pad: CGFloat = 12, gap: CGFloat = 16, rowH: CGFloat = 26

    func show(_ places: [FilePlace], current: Int?, inside: String) {
        guard places != self.places || current != self.current || inside != self.inside else { return }
        (self.places, self.current, self.inside) = (places, current, inside)
        needsDisplay = true
    }

    override func tip(for id: String) -> String? {
        if id == "list" { return "Every worker and worktree" }
        if id == "about" { return current.map { i in ([places[i].folder] + (places[i].shares.isEmpty ? [] : [ClaudeTranscript.joined(places[i].shares.map(\.name)) + (places[i].shares.count == 1 ? " works" : " work") + " here too"])).joined(separator: "\n") } }
        guard id.hasPrefix("place."), let i = Int(id.dropFirst(6)), places.indices.contains(i) else { return nil }
        let who = places[i].shares.map(\.name)
        return places[i].folder + (who.isEmpty ? "" : "\nAlso " + ClaudeTranscript.joined(who))
    }

    /// Left of a name: the Lead's star, a worker's square in its color, an outlined one for a worktree no one's in.
    private func mark(_ p: FilePlace, x: CGFloat, midY: CGFloat, strength: CGFloat) {
        let c = p.tint(th).withAlphaComponent(strength), q = NSRect(x: x + 1, y: midY - 4, width: 8, height: 8)
        if p.isLead { return symbol("star.fill", NSRect(x: x, y: midY - 6.25, width: 11, height: 12), c, size: 9, weight: .semibold) }
        if p.spare { return stroke(q.insetBy(dx: 0.6, dy: 0.6), c, radius: 2, width: 1.2) }
        fill(q, c, radius: 2.5)
    }
    private static let markW: CGFloat = 15, shareStep: CGFloat = 12, mostShares = 5
    private func marksWidth(_ p: FilePlace) -> CGFloat { Self.markW + Self.shareStep * CGFloat(min(p.shares.count, Self.mostShares)) + (p.isLead && !p.shares.isEmpty ? 1.5 : 0) }

    /// The line under the one shown: it glides to another's name, its color turning into that one's on the way.
    private struct Line {
        var of: String
        var x: CGFloat
        var width: CGFloat
        var color: NSColor
    }
    private var lineNow: Line?
    private var glide: (from: Line, at: CFTimeInterval)?
    private var timer: Timer?
    private static let glideTime: CFTimeInterval = 0.24

    private func underline(to: Line) -> Line {
        if let was = lineNow, was.of != to.of, window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            glide = (was, CACurrentMediaTime())
            if timer == nil {
                let t = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    self.needsDisplay = true
                    if self.glide == nil { self.timer?.invalidate(); self.timer = nil }
                }
                RunLoop.main.add(t, forMode: .common)
                timer = t
            }
        }
        var out = to
        if let g = glide {
            let t = (CACurrentMediaTime() - g.at) / Self.glideTime
            if t >= 1 { glide = nil } else {
                let k = CGFloat(1 - pow(1 - max(0, t), 3))
                out.x = g.from.x + (to.x - g.from.x) * k
                out.width = g.from.width + (to.width - g.from.width) * k
                out.color = g.from.color.mix(to.color, k)
                if Headless.active { FileHandle.standardError.write("files-line: x=\(Int(out.x)) w=\(Int(out.width)) \(out.color.hexString)\n".data(using: .utf8)!) }
            }
        }
        lineNow = out
        return out
    }

    deinit { timer?.invalidate() }

    /// Names in a row, the one shown bright and underlined in its color, its branch under them. The worktrees no one's in are
    /// in the list at the end of the row, with the names that don't fit, unless one of them's what shows.
    override func render() -> CGFloat {
        guard !places.isEmpty else { return Self.height }
        let w = bounds.width, rule = Self.rowH - 0.5
        let tabs = places.indices.filter { !places[$0].spare || $0 == current }
        let widths = tabs.map { marksWidth(places[$0]) + min(150, ceil(PageCanvas.textWidth(places[$0].name, Self.bold))) }
        let shown = PageTools.fitting(widths.map(Double.init), gap: Double(Self.gap), more: 18, room: Double(max(0, w - Self.pad * 2 - 18)), current: current.flatMap { tabs.firstIndex(of: $0) })
        line(rule, from: Self.pad, to: w - Self.pad, th.foreground.withAlphaComponent(th.isDark ? 0.10 : 0.12))
        var x = Self.pad
        for k in shown {
            let i = tabs[k], p = places[i], id = "place.\(i)", on = i == current, tw = widths[k]
            mark(p, x: x, midY: 10.5, strength: on || hover == id ? 1 : 0.7)
            // Then a square for each worker that works in the same folder.
            for (n, w) in p.shares.prefix(Self.mostShares).enumerated() {
                fill(NSRect(x: x + 1 + (p.isLead ? 1.5 : 0) + Self.shareStep * CGFloat(n + 1), y: 6.5, width: 8, height: 8), WorkerTint.color(w.color).withAlphaComponent(on || hover == id ? 1 : 0.7), radius: 2.5)
            }
            text(p.name, on ? Self.bold : Self.font, th.foreground.withAlphaComponent(on ? 1 : hover == id ? 0.9 : 0.6), x: x + marksWidth(p), y: 3, width: tw - marksWidth(p) + 1)
            if on, !measuring {
                let l = underline(to: Line(of: p.folder, x: x, width: tw, color: p.tint(th)))
                fill(NSRect(x: l.x, y: rule - 1.5, width: l.width, height: 2), l.color, radius: 1)
            }
            hit(NSRect(x: x - Self.gap / 2, y: 0, width: tw + Self.gap, height: Self.rowH), id) { [weak self] in self?.onPick?(i) }
            x += tw + Self.gap
        }
        // All of them: how many names didn't fit, and an arrow.
        let more = tabs.count - shown.count, lit = hover == "list" || dropdownOpen
        symbol("chevron.down", NSRect(x: w - Self.pad - 11, y: 4, width: 11, height: 16), lit ? th.foreground : th.dimText, size: 9, weight: .semibold)
        if more > 0 {
            let s = "+\(more)", sw = PageCanvas.textWidth(s, Self.moreFont)
            text(s, Self.moreFont, lit ? th.foreground : th.dimText, x: w - Self.pad - 15 - sw, y: 4, width: sw + 1)
        }
        hit(NSRect(x: w - Self.pad - (more > 0 ? 40 : 22), y: 0, width: Self.pad + (more > 0 ? 40 : 22), height: Self.rowH), "list") { [weak self] in self?.list() }
        let sub = [inside, current.map { places[$0].about } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        text(sub, Self.subFont, th.dimText, x: Self.pad, y: Self.rowH + 4.5, width: w - Self.pad * 2)
        hit(NSRect(x: Self.pad, y: Self.rowH + 2, width: min(w - Self.pad * 2, PageCanvas.textWidth(sub, Self.subFont)), height: 16), "about") { [weak self] in self?.list() }
        return Self.height
    }

    /// Every worker, those in someone else's folder too, then the repository's other worktrees.
    private func list() {
        func item(_ i: Int) -> DropdownItem {
            let p = places[i], runs = p.tabs.isEmpty ? nil : (p.tabs.count == 1 ? "\(p.tabs[0]) runs here" : "\(p.tabs.count) tabs run here")
            return .item(p.name, checked: i == current, detail: [p.branch, p.changes, runs].compactMap { $0 }.joined(separator: " · "), color: p.tint(th)) { [weak self] in self?.onPick?(i) }
        }
        var items: [DropdownItem] = [.header("Whose files")], spare: [DropdownItem] = []
        for i in places.indices {
            if places[i].spare { spare.append(item(i)); continue }
            items.append(item(i))
            for s in places[i].shares {
                items.append(.item(s.name, detail: places[i].isLead ? "in the Lead's folder" : "in \(places[i].name)'s folder", color: WorkerTint.color(s.color)) { [weak self] in self?.onPick?(i) })
            }
        }
        if !spare.isEmpty { items += [.separator, .header("Other worktrees")] + spare }
        ThemedDropdown.show(items, under: self, rect: NSRect(x: 8, y: 0, width: bounds.width - 16, height: Self.rowH), minWidth: bounds.width - 16, searchable: places.count > 8)
    }
}
