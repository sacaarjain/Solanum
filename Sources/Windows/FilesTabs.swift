import CCanvas
import Foundation
import WinSDK

// Whose files the Files side shows, in a project with more than one checkout, as on the Mac (FilesBanner.swift there, whose
// measures and words it keeps): their names in a row over the tree, as tabs, in place of the path. A click on one goes to
// the same folder there, the window's own tab staying where it is, until another of the window's is shown. The rules are
// Core's (FilePlaces).

/// A repository's worktrees as last read, for all that shows them: the Agents side's old worktrees, and the Files side's
/// tabs. Read in the background, again once that's a minute old (or at once for `fresh`).
enum WorktreesRead {
    struct Read {
        let main: String
        let all: [GitWorktree]
        let at: Date
    }
    private static var reads: [String: Read] = [:]
    private static var reading: [String: [() -> Void]] = [:]

    /// What's known of `folder`'s repository. `then` once it's as fresh as was asked for (at once when it is already).
    @discardableResult
    static func of(_ folder: String, maxAge: TimeInterval = 60, fresh: Bool = false, then: (() -> Void)? = nil) -> Read? {
        let had = reads[folder]
        if !fresh, let had, Date().timeIntervalSince(had.at) < maxAge { then?(); return had }
        if reading[folder] != nil {
            if let then { reading[folder]?.append(then) }
            return had
        }
        reading[folder] = then.map { [$0] } ?? []
        let script = "git rev-parse --show-toplevel >/dev/null 2>&1 || exit 3\n\(GitWorktree.script)"
        GitPlace(dir: folder, remote: nil).run(script, timeout: 30) { status, out, _ in
            let all = status == 0 ? GitWorktree.parse(out) : []
            TerminalWindow.onAnyWindowThread {
                let changed = reads[folder].map { $0.all != all } ?? !all.isEmpty
                reads[folder] = Read(main: all.first(where: \.isMain)?.path ?? "", all: all, at: Date())
                let waiting = reading.removeValue(forKey: folder) ?? []
                if changed {
                    ProjectPlaces.mayHaveChanged()
                    TerminalWindow.allWindows.forEach { $0.agentsChanged() }
                }
                waiting.forEach { $0() }
            }
        }
        return had
    }

    /// The next one to ask reads them again (a branch switched, a worker come or gone).
    static func outOfDate(_ folder: String) {
        if let r = reads[folder] { reads[folder] = Read(main: r.main, all: r.all, at: .distantPast) }
    }
}

/// Each project's checkouts (FilePlaces.all), worked out again only when what they're made from has changed.
enum ProjectPlaces {
    private struct Inputs: Equatable {
        struct Worker: Equatable { let name: String, color: Int, folder: String?, branch: String?, cwd: String?, changed: Int? }
        struct Tab: Equatable { let title: String, cwd: String }
        let lead: String, branch: String?, workers: [Worker], tabs: [Tab], trees: Date?
    }
    private struct Kept { var version: Int, inputs: Inputs, places: [FilePlace] }
    private static var kept: [ObjectIdentifier: Kept] = [:]
    private static var version = 0, checked = -1
    /// Moves on whenever some project's places aren't what they were.
    private(set) static var stamp = 0

    /// A tab's folder, title or agent, a worker or a worktree: something a project's places are made from may be another.
    static func mayHaveChanged() { version &+= 1 }

    /// Fewer than two: none, as there's nothing to go between.
    static func of(_ p: ProjectInfo) -> [FilePlace] {
        let read = WorktreesRead.of(p.folder), id = ObjectIdentifier(p)
        if let k = kept[id], k.version == version { return k.places }
        let local = { (pane: TerminalPane?) in pane.flatMap(Projects.folder(of:)).map(long) }
        let workers = p.workers.map { w in
            Inputs.Worker(name: w.name, color: p.colors[w.name] ?? 0, folder: w.worktree.map { long($0.folder) }, branch: w.worktree?.branch, cwd: local(w.pane),
                          changed: w.worktree == nil ? nil : w.live.files)
        }
        let tabs = (p.lead?.host?.allPanes ?? []).filter { t in t !== p.lead && !p.workers.contains { $0.pane === t } }
            .compactMap { t in local(t).map { Inputs.Tab(title: t.tabTitle, cwd: $0) } }
        let inputs = Inputs(lead: long(p.folder), branch: p.lead?.git?.branch, workers: workers, tabs: tabs, trees: read?.at)
        if let k = kept[id], k.inputs == inputs {
            kept[id]?.version = version
            return k.places
        }
        // Someone came or went: so may a worktree have.
        if let k = kept[id], k.inputs.workers.map(\.folder) != workers.map(\.folder) { WorktreesRead.outOfDate(p.folder) }
        let places = FilePlaces.all(lead: inputs.lead, branch: inputs.branch, workers: workers.map { w in
            FilePlaces.Worker(name: w.name, color: w.color, worktree: w.folder.map { ($0, w.branch ?? "") }, cwd: w.cwd, changed: w.changed)
        }, trees: read.map { FilePlaces.trees($0.all) }, skip: [Updater.worktree], tabs: tabs.map { ($0.title, $0.cwd) })
        if kept[id]?.places != places { stamp += 1 }
        kept[id] = Kept(version: version, inputs: inputs, places: places)
        return places
    }

    /// Every project's, brought up to date: what `stamp` counts.
    static func settle() {
        guard checked != version || ProjectBook.projects.contains(where: { kept[ObjectIdentifier($0)] == nil }) else { return }
        checked = version
        let now = Set(ProjectBook.projects.map { ObjectIdentifier($0) })
        if kept.keys.contains(where: { !now.contains($0) }) {
            kept = kept.filter { now.contains($0.key) }
            stamp += 1
        }
        ProjectBook.projects.forEach { _ = of($0) }
    }

    /// Whose copy a file on this PC is, of every project's.
    static func place(of path: String) -> FilePlace? {
        let path = long(path)
        for p in ProjectBook.projects {
            let all = of(p)
            if let i = FilePlaces.owner(of: path, in: all) { return all[i] }
        }
        return nil
    }

    /// A short path (C:\Users\RUNNER~1\…, as TEMP's can be) in full, as git prints it; any other as it is.
    static func long(_ path: String) -> String {
        guard path.contains("~"), !AnyPath.isUnix(path) else { return path }
        if let known = longs[path] { return known }
        var out = [UInt16](repeating: 0, count: 1024)
        let n = wide(path).withUnsafeBufferPointer { GetLongPathNameW($0.baseAddress, &out, DWORD(out.count)) }
        let full = n > 0 && n < DWORD(out.count) ? String(decoding: out.prefix(Int(n)), as: UTF16.self) : path
        longs[path] = full
        return full
    }
    private static var longs: [String: String] = [:]
}

extension FilePlace {
    /// Its color, as it's drawn: the theme's accent for the Lead, a dim one for a worktree no one's in.
    var tint: UInt32 {
        spare ? TerminalPalette.mix(TerminalPalette.foreground, TerminalPalette.background, 0.55) : color.map(WorkerColors.rgb) ?? TerminalPalette.accent
    }

    /// Who else works in its folder: " works" or " work" after their names.
    fileprivate var sharers: String? { shares.isEmpty ? nil : ClaudeTranscript.joined(shares.map(\.name)) }
}

/// The tabs over a file sidebar's tree.
final class FilesTabs {
    /// How much of the sidebar they take, in points: the names' row, then a dim line under it.
    static let height: Float = 49
    private(set) var places: [FilePlace] = []
    /// The one shown; nil: a folder that's none of theirs.
    private(set) var current: Int?
    /// The folder shown inside it ("Sources\Core"), when it isn't its top one.
    private(set) var inside = ""
    /// The list of them all is open.
    var listOpen = false
    private(set) var hover: String?
    /// It's been pressed: its tip stays away from the files it brought until the pointer's been somewhere else.
    private var quiet = false
    private var hits: [(rect: UIRect, id: String)] = []
    private var root: String?

    /// In place of the path: in a project with more than one checkout, on this PC.
    var shows: Bool { !places.isEmpty && root != nil }

    /// What they're to say: the project's places and the folder the tree shows. `glides`: the line goes to another's name
    /// rather than being there at once.
    func show(_ places: [FilePlace], root: String?, home: String?, glides: Bool) {
        guard places != self.places || root != self.root else { return }
        (self.places, self.root) = (places, root)
        let at = root.map(ProjectPlaces.long)
        current = at.flatMap { FilePlaces.owner(of: $0, in: places) }
        inside = current.flatMap { i in at.flatMap { FilePlaces.inside($0, places[i].folder) }?.replacingOccurrences(of: "/", with: "\\") }
            ?? root.map { WindowText.crumbs($0, home: home).joined(separator: "\\") } ?? ""
        guard let current else { return }
        if glides, let was = line, was.of != places[current].folder { glide = (was, Date()) }
    }

    // MARK: The line

    /// The line under the one shown: it glides to another's name, its color turning into that one's on the way. Its place is
    /// from the sidebar's left edge, in pixels.
    struct Line {
        var of: String
        var x: Float
        var width: Float
        var color: UInt32
    }
    private(set) var line: Line?
    private var glide: (from: Line, at: Date)?
    static let glideTime = 0.24
    var isGliding: Bool { glide != nil }

    /// Where it is `t` seconds into a glide from one name to another.
    static func between(_ a: Line, _ b: Line, at t: Double) -> Line {
        guard t < glideTime else { return b }
        let k = Float(1 - pow(1 - max(0, t / glideTime), 3))
        return Line(of: b.of, x: a.x + (b.x - a.x) * k, width: a.width + (b.width - a.width) * k, color: TerminalPalette.mix(b.color, a.color, k))
    }

    /// True while it's on its way: drawn again.
    func tick() -> Bool {
        guard let g = glide else { return false }
        if Date().timeIntervalSince(g.at) >= Self.glideTime { glide = nil }
        return true
    }

    // MARK: Drawing

    private static let pad: Float = 12, gap: Float = 16, rowH: Float = 26, markW: Float = 15, shareStep: Float = 12, mostShares = 5
    /// Down the middle of the names' letters.
    private static let midY: Float = 11

    private func marksWidth(_ p: FilePlace) -> Float {
        Self.markW + Self.shareStep * Float(min(p.shares.count, Self.mostShares)) + (p.isLead && !p.shares.isEmpty ? 1.5 : 0)
    }

    /// Left of a name: the Lead's star, a worker's square in its color, an outlined one for a worktree no one's in.
    private func mark(_ d: PanelPaint, _ p: FilePlace, x: Float, y: Float, alpha: Float) {
        let s = d.scale
        if p.isLead { return d.icon(0xE735, UIRect(x: x - 1 * s, y: y - 7 * s, width: 13 * s, height: 14 * s), pixels: 11, color: p.tint, alpha: alpha) }
        let q = UIRect(x: (x + 1 * s).rounded(), y: (y - 4 * s).rounded(), width: (8 * s).rounded(), height: (8 * s).rounded())
        if p.spare {
            sol_canvas_stroke_rounded(d.canvas.raw, q.x + 0.6 * s, q.y + 0.6 * s, q.width - 1.2 * s, q.height - 1.2 * s, 2 * s, p.tint, alpha, 1.2 * s)
        } else {
            d.fill(q, p.tint, alpha, radius: 2.5)
        }
    }

    /// Names in a row, the one shown bright and underlined in its color, its branch under them. The worktrees no one's in are
    /// in the list at the end of the row, with the names that don't fit, unless one of them's what shows. `instead`: said
    /// in place of the branch (files on their way).
    func draw(_ d: PanelPaint, in r: UIRect, instead: String? = nil) {
        hits = []
        guard shows else { return }
        let s = d.scale, w = r.width / s, rowH = Self.rowH, pad = Self.pad
        let tabs = places.indices.filter { !places[$0].spare || $0 == current }
        let widths = tabs.map { marksWidth(places[$0]) + min(150, d.width(places[$0].name, semibold: true) / s) }
        let shown = PageTools.fitting(widths.map(Double.init), gap: Double(Self.gap), more: 18, room: Double(max(0, w - pad * 2 - 18)),
                                      current: current.flatMap { tabs.firstIndex(of: $0) })
        let rule = (r.y + (rowH - 1) * s).rounded()
        d.fill(UIRect(x: r.x + pad * s, y: rule, width: r.width - pad * 2 * s, height: 1), d.fg, TerminalPalette.isDark ? 0.10 : 0.12)
        let textY = r.y + (Self.midY - 9.5) * s, midY = r.y + Self.midY * s
        var x = pad
        for k in shown {
            let i = tabs[k], p = places[i], id = "place.\(i)", on = i == current, lit = on || hover == id, tw = widths[k]
            mark(d, p, x: r.x + x * s, y: midY, alpha: lit ? 1 : 0.7)
            // Then a square for each worker that works in the same folder.
            for (n, sharer) in p.shares.prefix(Self.mostShares).enumerated() {
                let sx = x + 1 + (p.isLead ? 1.5 : 0) + Self.shareStep * Float(n + 1)
                d.fill(UIRect(x: (r.x + sx * s).rounded(), y: (midY - 4 * s).rounded(), width: (8 * s).rounded(), height: (8 * s).rounded()), WorkerColors.rgb(sharer.color),
                       lit ? 1 : 0.7, radius: 2.5)
            }
            let nx = x + marksWidth(p)
            d.label(p.name, UIRect(x: r.x + nx * s, y: textY, width: (tw - marksWidth(p)) * s + 2, height: 19 * s), semibold: on, alpha: on ? 1 : hover == id ? 0.9 : 0.6)
            if on {
                let to = Line(of: p.folder, x: x * s, width: tw * s, color: p.tint)
                let now = glide.map { Self.between($0.from, to, at: Date().timeIntervalSince($0.at)) } ?? to
                line = now
                d.fill(UIRect(x: r.x + now.x, y: rule - (1 * s).rounded(), width: now.width, height: (2 * s).rounded()), now.color, 1, radius: 1)
            }
            hits.append((UIRect(x: r.x + (x - Self.gap / 2) * s, y: r.y, width: (tw + Self.gap) * s, height: rowH * s), id))
            x += tw + Self.gap
        }
        // All of them: how many names didn't fit, and an arrow.
        let more = tabs.count - shown.count, litMore = hover == "list" || listOpen, ink: Float = litMore ? 1 : 0.55
        d.icon(0xE70D, UIRect(x: r.x + (w - pad - 11) * s, y: textY, width: 11 * s, height: 19 * s), pixels: 8.5, alpha: ink)
        if more > 0 {
            let t = "+\(more)", tw = d.width(t, pixels: 11.5, semibold: true)
            d.label(t, UIRect(x: r.x + (w - pad - 15) * s - tw, y: textY, width: tw + 2, height: 19 * s), pixels: 11.5, semibold: true, alpha: ink)
        }
        let reach: Float = more > 0 ? 40 : 22
        hits.append((UIRect(x: r.x + (w - pad - reach) * s, y: r.y, width: (pad + reach) * s, height: rowH * s), "list"))
        let sub = instead ?? [inside, current.map { places[$0].about } ?? ""].filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
        let room = r.width - pad * 2 * s
        d.label(sub, UIRect(x: r.x + pad * s, y: r.y + (rowH + 2) * s, width: room, height: 16 * s), pixels: 10.5, alpha: 0.55)
        hits.append((UIRect(x: r.x + pad * s, y: r.y + (rowH + 2) * s, width: min(room, d.width(sub, pixels: 10.5)), height: 16 * s), "about"))
    }

    // MARK: The pointer

    private func over(_ x: Float, _ y: Float) -> String? { shows ? hits.last { $0.rect.contains(x, y) }?.id : nil }
    func wantsHand(x: Float, y: Float) -> Bool { over(x, y) != nil }

    /// The pointer over them (or gone, with nil). True when what's lit changed.
    func point(_ at: (x: Float, y: Float)?) -> Bool {
        let now = at.flatMap { over($0.x, $0.y) }
        guard now != hover else { return false }
        (hover, quiet) = (now, false)
        return true
    }

    enum Press { case place(Int), list }
    func press(x: Float, y: Float) -> Press? {
        guard let id = over(x, y) else { return nil }
        quiet = true
        if id.hasPrefix("place."), let i = Int(id.dropFirst(6)), places.indices.contains(i) { return .place(i) }
        return .list
    }

    private func tip(_ id: String) -> String? {
        if id == "list" { return "Every worker and worktree" }
        if id == "about" {
            return current.map { i in ([places[i].folder] + [places[i].sharers.map { $0 + (places[i].shares.count == 1 ? " works" : " work") + " here too" }].compactMap { $0 }).joined(separator: "\n") }
        }
        guard id.hasPrefix("place."), let i = Int(id.dropFirst(6)), places.indices.contains(i) else { return nil }
        return places[i].folder + (places[i].sharers.map { "\nAlso " + $0 } ?? "")
    }

    /// The tip for what the pointer's on, over all the sidebar.
    func drawTip(_ d: PanelPaint, within bounds: UIRect) {
        guard !listOpen, !quiet, let hover, let text = tip(hover), let r = hits.last(where: { $0.id == hover })?.rect else { return }
        // A folder too long for the sidebar keeps its end, which tells it from the others.
        let room = bounds.width - 32 * d.scale
        let lines = text.components(separatedBy: "\n").map { line -> String in
            var parts = line.components(separatedBy: "\\"), shown = line
            while parts.count > 1, d.width(shown, pixels: 12) > room {
                parts.removeFirst()
                shown = "\u{2026}\\" + parts.joined(separator: "\\")
            }
            return shown
        }
        lastTip = lines.joined(separator: "\n")
        PromptChangesPanel.drawTip(d, lastTip, under: r, within: bounds)
    }

    // MARK: The list

    /// Every worker, those in someone else's folder too, then the repository's other worktrees.
    func listItems(pick: @escaping (Int) -> Void) -> [MenuItem] {
        func item(_ i: Int) -> MenuItem {
            let p = places[i], runs = p.tabs.isEmpty ? nil : (p.tabs.count == 1 ? "\(p.tabs[0]) runs here" : "\(p.tabs.count) tabs run here")
            let detail = [p.branch, p.changes, runs].compactMap { $0 }.joined(separator: " \u{00B7} ")
            return MenuItem(title: p.name, isChecked: i == current, swatch: p.tint, detail: detail.isEmpty ? nil : detail) { pick(i) }
        }
        var items: [MenuItem] = [.header("Whose files")], spare: [MenuItem] = []
        for i in places.indices {
            if places[i].spare { spare.append(item(i)); continue }
            items.append(item(i))
            for s in places[i].shares {
                items.append(MenuItem(title: s.name, swatch: WorkerColors.rgb(s.color), detail: places[i].isLead ? "in the Lead's folder" : "in \(places[i].name)'s folder") { pick(i) })
            }
        }
        if !spare.isEmpty { items += [.separator, .header("Other worktrees")] + spare }
        return items
    }

    // MARK: For tests

    private(set) var lastTip = ""
    var testHits: [String] { hits.map(\.id) }
    func testRect(_ id: String) -> UIRect? { hits.last { $0.id == id }?.rect }
}
