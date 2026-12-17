import CCanvas
import Foundation
import WinSDK

/// The buttons along the top of a sidebar, in order. Each has its icon and what it says when hovered.
enum SidebarButton: Int, CaseIterable {
    /// As the Mac's, left to right; the magnifying glass is Search in Project Folder (Ctrl+Shift+F) on this folder.
    case pin, parent, newFile, newFolder, refresh, search, more

    var glyph: UInt16 {
        switch self {
        case .pin: return 0xE718
        case .parent: return 0xE74A
        case .newFile: return 0xE8A5
        case .newFolder: return 0xE8B7
        case .refresh: return 0xE72C
        case .search: return 0xE721
        case .more: return 0xE712
        }
    }

    /// New File and New Folder carry a plus, as the Mac's doc.badge.plus and folder.badge.plus do.
    var hasPlus: Bool { self == .newFile || self == .newFolder }
}

/// What a tab remembers about the left sidebar, as on the Mac: a pin in one tab says nothing about the others.
struct SidebarPlace {
    var tree = FileTree.Place()
    var pinned: String?
    var followed: String?
    /// Its Files or Agents, shown again on returning to it (nil: not chosen yet, it takes what's showing).
    var mode: SidebarMode?
}

/// The left sidebar shows files (the tree) or agents (the Agents side: the project and its agents, see AgentRail),
/// switched on its title row, as on the Mac.
enum SidebarMode: String { case files, agents }

/// The Files | Agents switch along the left sidebar's foot, as on the Mac (so a long title has the whole top row): a
/// thumb that glides to the word picked. The sidebar's area (its title, files and Agents side) ends above the foot.
enum SidebarModeSwitch {
    static let titles = ["Files", "Agents"]
    static let slideTime = 0.24
    /// The files and the agents going by under it, as on the Mac.
    static let contentTime = 0.3

    /// The strip along the bottom that holds the switch, under the sidebar's area: the Mac's 36 points, and the 3 the
    /// sidebar's card stops short of its area (so the switch sits 6 points above the card's edge, as the Mac's).
    static func foot(_ scale: Float) -> Float { (36 * scale).rounded() + (3 * scale).rounded() }

    static func rect(_ l: SidebarLayout) -> UIRect {
        UIRect(x: l.area.x + 8 * l.scale, y: (l.area.maxY + 6 * l.scale).rounded(), width: max(l.area.width - 16 * l.scale, 0), height: (24 * l.scale).rounded())
    }

    /// The heading's room: the whole title row.
    static func title(_ l: SidebarLayout) -> UIRect { l.title }

    /// Where the Agents side goes: everything under the title row.
    static func rail(_ l: SidebarLayout) -> UIRect {
        let top = l.title.maxY + 4 * l.scale
        return UIRect(x: l.area.x, y: top, width: l.area.width, height: max(l.area.maxY - top, 0))
    }

    /// The word at `x`.
    static func mode(atX x: Float, _ l: SidebarLayout) -> SidebarMode {
        let r = rect(l)
        return x < r.x + r.width / 2 ? .files : .agents
    }
}

/// A file sidebar: one tree, and where it is. There are two, on the left and right of a window.
final class FileSidebar {
    let tree = FileTree()
    /// The user's own choice (Ctrl+B, its button), kept between launches.
    var chosen: Bool
    /// Stepped aside for an extension's page that wants no sidebar (Web Pages in a tab of its own, see
    /// TerminalWindow.followExtensionPage): hidden without changing `chosen`, which it goes back to.
    var stepsAside = false
    /// Showing (or sliding in): chosen, and not stepped aside. Setting it is the user's choice.
    var isVisible: Bool {
        get { chosen && !stepsAside }
        set { chosen = newValue }
    }
    var width: Float
    /// The folder it stays on, instead of following the terminal.
    var pinned: String?
    /// It's on this one instead for now: whose files were picked (its tab's `pickedFolder`), until another tab's shown. Not a
    /// pin: the pin doesn't light for it, and it isn't kept.
    var picked: String?
    /// Where the tree was before that, which is what the tab keeps.
    var beforePick: FileTree.Place?
    /// The folder it stays on, for either reason.
    var stays: String? { picked ?? pinned }
    /// Whose files these are, in a project with more than one checkout.
    let tabs = FilesTabs()
    /// The terminal folder last followed. It only moves when that changes, so browsing elsewhere stays put until then.
    var followed: String?
    var isFocused = false
    var hoveredRow: Int?
    /// The folder whose repository badge is under the pointer.
    var hoveredRepoBadge: String?
    var hoveredButton: SidebarButton?
    /// The pointer's on the heading (the tab's name), which a click renames.
    var hoveredTitle = false
    /// Scrolled sideways, in pixels, to read names too long for its width; and how far it can go (from the last drawing).
    var scrollX: Float = 0
    var maxScrollX: Float = 0

    /// A sideways swipe or Shift+wheel: true if it moved.
    @discardableResult
    func scrollSideways(by pixels: Float) -> Bool {
        let next = min(max(scrollX + pixels, 0), maxScrollX)
        guard next != scrollX else { return false }
        scrollX = next
        return true
    }
    /// A file transfer under way (uploading, downloading), said in place of the path.
    var transfer: String?
    /// Where something dragged over it would go: a folder in it, or its root.
    var dropFolder: String?

    /// How much of it is showing, from 0 to 1, while it slides in or out.
    var shown: Float

    /// Files or Agents (only the left one has the switch).
    var mode: SidebarMode = .files {
        didSet { if mode != oldValue { modeSlide = (oldValue == .agents ? 1 : 0, Date()) } }
    }
    /// The switch's thumb gliding to `mode`: from where, since when.
    var modeSlide: (from: Float, start: Date)?
    var hoveredSwitch = false

    /// Where the switch's thumb is: 0 over Files, 1 over Agents.
    func thumb(now: Date = Date()) -> Float {
        let target: Float = mode == .agents ? 1 : 0
        guard let s = modeSlide else { return target }
        let p = Float(min(1, now.timeIntervalSince(s.start) / SidebarModeSwitch.slideTime))
        return s.from + (target - s.from) * (1 - pow(1 - p, 3))
    }

    /// Which side shows under the switch: 0 the files, 1 the agents, between while one pushes the other out, as if both were
    /// on one strip: Agents comes in from the right, Files from the left.
    func side(now: Date = Date()) -> Float {
        let target: Float = mode == .agents ? 1 : 0
        guard let s = modeSlide else { return target }
        let p = Float(min(1, now.timeIntervalSince(s.start) / SidebarModeSwitch.contentTime))
        return s.from + (target - s.from) * (1 - pow(1 - p, 4))
    }

    /// True while the thumb and the sides glide: drawn again.
    func tickSwitch() -> Bool {
        guard let s = modeSlide else { return false }
        if Date().timeIntervalSince(s.start) >= SidebarModeSwitch.contentTime { modeSlide = nil }
        return true
    }

    /// Put straight in place, without the glide (returning to a tab).
    func setMode(_ m: SidebarMode) {
        mode = m
        modeSlide = nil
    }

    /// Git's letters for its rows (see SidebarGitStatus), for the folder `gitRoot`; nil outside a repository.
    var git: SidebarGitStatus?
    var gitRoot: String?
    var gitRunning = false
    var gitCheckedAt = Date.distantPast
    /// Repositories a few folders down from the root (Core's GitRepoScan), by path as `repoKey` writes it: a badge on
    /// each one's folder, and on a collapsed folder holding some, as on the Mac.
    var repos: [String: GitRepoSummary] = [:]
    var reposRoot: String?
    var reposRunning = false
    var reposCheckedAt = Date.distantPast
    /// Where the badges were drawn last, for a click on one (Git Changes for that folder).
    var repoBadges: [(path: String, rect: UIRect)] = []

    /// A path as `repos` keys it: as it is on a host, lowercased on this PC, whose paths don't care about case.
    static func repoKey(_ path: String) -> String { AnyPath.isUnix(path) ? path : path.lowercased() }

    /// A folder's repository badge: its branch and state if it's a repository; how many are inside if it's a collapsed
    /// folder holding some ("2 worktrees" when they're only worktrees).
    func repoBadge(_ path: String, expanded: Bool) -> (text: String, changes: Int, ahead: Int, behind: Int)? {
        guard reposRoot == tree.root, !repos.isEmpty else { return nil }
        let key = Self.repoKey(path)
        if let r = repos[key] { return (r.branch, r.changes ?? 0, r.ahead ?? 0, r.behind ?? 0) }
        guard !expanded else { return nil }
        let all = Array(repos.values), sep = AnyPath.isUnix(path) ? "/" : "\\"
        func inside(_ list: [GitRepoSummary]) -> Int { list.filter { Self.repoKey($0.path).hasPrefix(key + sep) }.count }
        let k = inside(GitRepoScan.folded(all))
        guard k > 0 else { return nil }
        if inside(all.filter { !$0.linked }) == 0 { return ("\(k) worktree\(k == 1 ? "" : "s")", 0, 0, 0) }
        return ("\(k) repo\(k == 1 ? "" : "s")", 0, 0, 0)
    }

    /// The folder is a repository found, or holds some.
    func hasRepos(_ path: String) -> Bool {
        let key = Self.repoKey(path), sep = AnyPath.isUnix(path) ? "/" : "\\"
        return repos[key] != nil || repos.keys.contains { $0.hasPrefix(key + sep) }
    }

    init(visible: Bool, width: Float) {
        chosen = visible
        self.width = width
        shown = visible ? 1 : 0
        tree.deletedNames = { [unowned self] folder in self.gitRoot == self.tree.root ? self.git?.deletedNames(in: folder) ?? [] : [] }
    }

    /// Lists a folder off the message loop, since a slow or disconnected drive can take a long time to answer.
    /// Straight from Windows (FindFirstFileW), names and attributes together: Foundation's `resourceValues` crashed
    /// (an illegal-instruction trap inside it) listing a folder.
    static func list(_ folder: String) -> [FileEntry]? {
        let pattern = WindowsPath.join(folder, "*")
        var data = WIN32_FIND_DATAW()
        let found = wide(pattern).withUnsafeBufferPointer { FindFirstFileW($0.baseAddress, &data) }
        guard let found, found != INVALID_HANDLE_VALUE else {
            // An empty folder still lists (as nothing); one that can't be read doesn't.
            return GetLastError() == DWORD(ERROR_FILE_NOT_FOUND) ? [] : nil
        }
        defer { FindClose(found) }
        var entries: [FileEntry] = []
        repeat {
            let name = withUnsafeBytes(of: data.cFileName) { raw -> String in
                let units = raw.bindMemory(to: UInt16.self)
                let end = units.firstIndex(of: 0) ?? units.count
                return String(decoding: units[..<end], as: UTF16.self)
            }
            guard name != ".", name != ".." else { continue }
            let attributes = data.dwFileAttributes
            entries.append(FileEntry(name: name, path: WindowsPath.join(folder, name),
                                     isDirectory: attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0,
                                     isHidden: attributes & DWORD(FILE_ATTRIBUTE_HIDDEN) != 0 || name.hasPrefix(".")))
        } while FindNextFileW(found, &data)
        return entries
    }
}

struct SidebarView {
    let canvas: Canvas
    let sidebar: FileSidebar
    var layout: SidebarLayout
    /// The terminal's folder, whose row is picked out.
    var terminalFolder: String?
    var home: String?
    /// The ssh host it's showing, if it isn't this machine.
    var host: String?
    /// What it's waiting for, or why it can't show anything, instead of the list.
    var status: String?
    /// The tab's own name, shown as the heading in place of the folder's, as on the Mac.
    var tabName: String?
    /// The tab's name being typed in the heading, and what it says while empty (the name it falls back to).
    var titleField: (field: TextFieldState, placeholder: String)?
    /// The Files | Agents switch along its foot (the left sidebar's).
    var showsModeSwitch = false
    /// The tab's group, as a chip before the title as on the Mac: its project's name (else its own) on its color; a dot
    /// in its color when it has no name.
    var groupChip: (label: String, color: UInt32)?
    /// A dot in the accent after "Agents" while Files shows: an agent asks the user to look at a tab in this window
    /// (highlight_tab), as on the Mac.
    var agentsDot = false

    private var scale: Float { layout.scale }
    private var fg: UInt32 { TerminalPalette.foreground }

    private func label(_ text: String, _ r: UIRect, pixels: Float, semibold: Bool = false, alpha: Float = 1) {
        let units = Array(text.utf16)
        sol_canvas_draw_label(canvas.raw, r.x, r.y, r.width, r.height, units, Int32(units.count), pixels, semibold ? 1 : 0, fg, alpha)
    }

    private func icon(_ glyph: UInt16, _ r: UIRect, pixels: Float, color: UInt32? = nil, alpha: Float = 1) {
        sol_canvas_draw_icon(canvas.raw, r.x, r.y, r.width, r.height, glyph, pixels, color ?? fg, alpha)
    }

    func draw() {
        let a = layout.area
        sidebar.repoBadges = []
        let foot = showsModeSwitch ? SidebarModeSwitch.foot(scale) : 0
        sol_canvas_backdrop_rect(canvas.raw, a.x, a.y, a.width, a.height + foot, TerminalPalette.chrome)
        // Along the foot, under what scrolls.
        if showsModeSwitch { drawModeSwitch() }
        sol_canvas_push_clip(canvas.raw, a.x, a.y, a.width, a.height)
        defer { sol_canvas_pop_clip(canvas.raw) }

        let crumbs = sidebar.tree.root.map { WindowText.crumbs($0, home: home) } ?? []
        drawTitle(tabName ?? crumbs.last ?? "Files")
        // The Agents side is drawn in the rest (AgentRail), in place of the buttons, the path and the tree.
        let side = showsModeSwitch ? sidebar.side() : 0
        guard side < 1 else { return }
        var files = self
        files.layout = SidebarLayout(area: UIRect(x: a.x - (side * a.width).rounded(), y: a.y, width: a.width, height: a.height), scale: scale,
                                     tabsHeight: layout.tabsHeight)
        files.drawFiles(crumbs)
        if side == 0 { sidebar.tabs.drawTip(PanelPaint(canvas: canvas, scale: scale), within: a) }
    }

    /// The files' side: its buttons, the path and the tree.
    private func drawFiles(_ crumbs: [String]) {
        let a = layout.area, tree = sidebar.tree, folder = tree.root
        for button in SidebarButton.allCases {
            let r = layout.button(button.rawValue)
            let on = button == .pin && sidebar.pinned != nil && sidebar.picked == nil
            if sidebar.hoveredButton == button { sol_canvas_fill_rounded(canvas.raw, r.x, r.y, r.width, r.height, 4 * scale, fg, 0.10) }
            icon(button.glyph, r, pixels: 12 * scale, color: on ? TerminalPalette.accent : nil, alpha: on ? 1 : 0.7)
            if button.hasPlus {
                // The badge: a small plus at the bottom right, cut out of what's behind it.
                let b = UIRect(x: r.x + r.width / 2 + 1 * scale, y: r.y + r.height / 2 + 0.5 * scale, width: 9 * scale, height: 9 * scale)
                sol_canvas_fill_ellipse(canvas.raw, b.x + b.width / 2, b.y + b.height / 2, 4.8 * scale, 4.8 * scale, TerminalPalette.chrome, 1)
                icon(0xE710, b, pixels: 7 * scale, alpha: 0.85)
            }
        }
        let path = folder.map { AnyPath.isUnix($0) ? (crumbs.first == "~" ? "~/" + crumbs.dropFirst().joined(separator: "/") : $0) : crumbs.joined(separator: "\\") } ?? ""
        if sidebar.tabs.shows {
            sidebar.tabs.draw(PanelPaint(canvas: canvas, scale: scale), in: layout.tabs, instead: sidebar.transfer)
        } else if let transfer = sidebar.transfer {
            label(transfer, layout.subtitle, pixels: 11 * scale, alpha: 0.8)
        } else {
            label((sidebar.pinned != nil ? "Pinned · " : "") + (host.map { $0 + ":" } ?? "") + path, layout.subtitle, pixels: 11 * scale, alpha: 0.5)
        }

        let list = layout.list
        sol_canvas_push_clip(canvas.raw, list.x, list.y, list.width, list.height)
        defer { sol_canvas_pop_clip(canvas.raw) }
        if let status {
            for (i, line) in status.split(separator: "\n").prefix(4).enumerated() {
                label(String(line), UIRect(x: a.x + 12 * scale, y: list.y + (4 + 20 * Float(i)) * scale, width: a.width - 24 * scale, height: 20 * scale),
                      pixels: (i == 0 ? 12.5 : 11.5) * scale, alpha: i == 0 ? 0.5 : 0.4)
            }
            return
        }
        if tree.rootFailed {
            label("Can't read this folder", UIRect(x: a.x + 12 * scale, y: list.y + 4 * scale, width: a.width - 24 * scale, height: 22 * scale), pixels: 12.5 * scale, alpha: 0.5)
            return
        }
        if tree.rows.isEmpty && !tree.isLoadingRoot {
            label("Empty folder", UIRect(x: a.x + 12 * scale, y: list.y + 4 * scale, width: a.width - 24 * scale, height: 22 * scale), pixels: 12.5 * scale, alpha: 0.5)
            return
        }
        // Something dragged over its root: the whole list is where it goes.
        if let drop = sidebar.dropFolder, drop == tree.root {
            sol_canvas_stroke_rounded(canvas.raw, list.x + 3 * scale, list.y + scale, list.width - 6 * scale, list.height - 4 * scale, 6 * scale, TerminalPalette.accent, 0.8, 1.5 * scale)
        }
        // How wide the widest row is: names too long for the sidebar scroll sideways, as in VS Code.
        let first = layout.row(0), contentWidth = widestRow(first)
        sidebar.maxScrollX = max(contentWidth - first.width, 0)
        sidebar.scrollX = min(max(sidebar.scrollX, 0), sidebar.maxScrollX)
        let showing = layout.rowsShowing + 1
        for visible in 0..<showing where tree.scrollTop + visible < tree.rows.count {
            drawRow(tree.rows[tree.scrollTop + visible], in: layout.row(visible), visible: visible)
        }
        // Its scrollbars, as everything that scrolls has: down the right (kept clear of the edge that resizes it), and
        // along the bottom while a name runs past the edge.
        let showingRows = layout.rowsShowing, id = "sidebar:\(ObjectIdentifier(tree).hashValue)", edge = (6 * scale).rounded()
        ScrollBars.draw(id: id, on: canvas, track: UIRect(x: list.x, y: list.y, width: a.maxX - list.x - edge, height: list.height),
                        axis: .vertical, total: Double(tree.rows.count), visible: Double(showingRows), offset: Double(tree.scrollTop), scale: scale) { top in
            tree.scrollTop = min(max(Int(top.rounded()), 0), max(tree.rows.count - showingRows, 0))
        }
        let owner = sidebar
        ScrollBars.draw(id: id + ":h", on: canvas, track: UIRect(x: list.x, y: list.y, width: a.maxX - list.x - edge - 12 * scale, height: list.height),
                        axis: .horizontal, total: Double(contentWidth), visible: Double(first.width), offset: Double(owner.scrollX), scale: scale) { left in
            owner.scrollX = min(max(Float(left), 0), owner.maxScrollX)
        }
    }

    /// Names' widths, measured once each (at a scale).
    private static var nameWidths: [String: Float] = [:]

    /// The widest row: its indent, arrow and icon, its name, and room for git's letter at the end.
    private func widestRow(_ r: UIRect) -> Float {
        let tree = sidebar.tree, pixels = 12.5 * scale
        var widest: Float = 0
        for row in tree.rows {
            let key = "\(pixels)|" + row.entry.name
            var w = Self.nameWidths[key]
            if w == nil {
                let units = Array(row.entry.name.utf16)
                w = sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels, 0)
                if Self.nameWidths.count > 20_000 { Self.nameWidths.removeAll() }
                Self.nameWidths[key] = w
            }
            let textStart = layout.chevron(depth: row.depth, row: r).maxX + 25 * scale - r.x
            widest = max(widest, textStart + w! + 30 * scale)
        }
        return widest.rounded(.up)
    }

    /// The heading: the tab's name (else the folder's), a soft box under it on hover to say a click renames the tab; while
    /// it's being renamed, a field with its caret.
    private func drawTitle(_ title: String) {
        var t = showsModeSwitch ? SidebarModeSwitch.title(layout) : layout.title
        let pixels = 13.5 * scale, pad = 6 * scale
        if let g = groupChip {
            let c = canvas.raw, chipPixels = 11.5 * scale, units = Array(g.label.utf16)
            let fits = max(40 * scale, min(layout.area.width * 0.55 - 24 * scale, t.width * 0.6))
            let cw = min(g.label.isEmpty ? 20 * scale : (sol_canvas_measure_label(c, units, Int32(units.count), chipPixels, 1) + 16 * scale).rounded(.up), fits)
            let chip = UIRect(x: t.x, y: (t.y + (t.height - 20 * scale) / 2).rounded(), width: cw, height: (20 * scale).rounded())
            if g.label.isEmpty {
                sol_canvas_fill_ellipse(c, chip.x + chip.width / 2, chip.y + chip.height / 2, 6 * scale, 6 * scale, g.color, 1)
            } else {
                sol_canvas_fill_rounded(c, chip.x, chip.y, chip.width, chip.height, 6 * scale, g.color, 0.88)
                let lum = (0.2126 * Float((g.color >> 16) & 0xFF) + 0.7152 * Float((g.color >> 8) & 0xFF) + 0.0722 * Float(g.color & 0xFF)) / 255
                let tw = min(sol_canvas_measure_label(c, units, Int32(units.count), chipPixels, 1), chip.width - 12 * scale)
                sol_canvas_draw_label(c, chip.x + (chip.width - tw) / 2, chip.y, tw + 1, chip.height, units, Int32(units.count), chipPixels, 1,
                                      lum > 0.6 ? 0x1A1A1A : 0xFFFFFF, 1)
            }
            let tx = chip.maxX + 8 * scale
            t = UIRect(x: tx, y: t.y, width: max(t.maxX - tx, 0), height: t.height)
        }
        if let (field, placeholder) = titleField {
            let box = UIRect(x: t.x - pad, y: t.y - 1 * scale, width: t.width + pad * 2, height: t.height + 2 * scale)
            sol_canvas_fill_rounded(canvas.raw, box.x, box.y, box.width, box.height, 5 * scale, TerminalPalette.background, 1)
            sol_canvas_stroke_rounded(canvas.raw, box.x + 0.5, box.y + 0.5, box.width - 1, box.height - 1, 5 * scale, TerminalPalette.accent, 0.9, 1)
            FieldPainter(canvas: canvas, scale: scale, pixels: 13.5, semibold: true)
                .draw(field, in: t, focused: true, placeholder: placeholder, alpha: 0.95, placeholderAlpha: 0.35, id: "name")
            return
        }
        if sidebar.hoveredTitle {
            let units = Array(title.utf16)
            let w = min(sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels, 1), t.width)
            sol_canvas_fill_rounded(canvas.raw, t.x - pad, t.y - 1 * scale, w + pad * 2, t.height + 2 * scale, 5 * scale, fg, 0.08)
        }
        label(title, t, pixels: pixels, semibold: true, alpha: 0.95)
    }

    /// Files | Agents: a soft track, the thumb a shade lighter under the word picked, each word lit as it comes under it.
    private func drawModeSwitch() {
        let r = SidebarModeSwitch.rect(layout), radius = 7 * scale
        sol_canvas_fill_rounded(canvas.raw, r.x, r.y, r.width, r.height, radius, fg, sidebar.hoveredSwitch ? 0.09 : 0.06)
        let w = r.width / 2, thumb = sidebar.thumb()
        let inset = 2 * scale
        sol_canvas_fill_rounded(canvas.raw, r.x + thumb * w + inset, r.y + inset, w - inset * 2, r.height - inset * 2, radius - inset, fg,
                                TerminalPalette.isDark ? 0.17 : 0.12)
        for (i, title) in SidebarModeSwitch.titles.enumerated() {
            let lit = max(0, 1 - abs(thumb - Float(i)))
            let units = Array(title.utf16), pixels = 11.5 * scale
            let tw = sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels, 1)
            sol_canvas_draw_label(canvas.raw, r.x + Float(i) * w + (w - tw) / 2, r.y, tw + 2, r.height, units, Int32(units.count), pixels, 1, fg, 0.5 + 0.45 * lit)
            if i == 1, agentsDot, thumb < 0.5 {
                let d = 3 * scale
                sol_canvas_fill_ellipse(canvas.raw, (r.x + w + (w + tw) / 2 + 3 * scale + d).rounded(), r.midY, d, d, TerminalPalette.accent, 1)
            }
        }
    }

    /// Where a name being typed in a row goes, inside its box.
    static func renameField(textX: Float, box: UIRect, scale: Float) -> UIRect {
        UIRect(x: textX, y: box.y, width: max(box.maxX - textX - 4 * scale, 0), height: box.height)
    }

    private func drawRow(_ row: FileTree.Row, in r: UIRect, visible: Int) {
        let tree = sidebar.tree, entry = row.entry
        let inset = 4 * scale
        let change = sidebar.gitRoot == sidebar.tree.root ? sidebar.git?.code(for: entry.path, isDirectory: entry.isDirectory) : nil
        let badge: (letter: String, color: UInt32)? = change.map { SidebarGitStatus.badge($0) }
        // A changed file: a dark, muted wash in its change's color, as on the Mac.
        if let badge, !entry.isDirectory {
            sol_canvas_fill_rounded(canvas.raw, r.x + inset, r.y + scale / 2, r.width - inset * 2, r.height - scale, 5 * scale, badge.color,
                                    TerminalPalette.isDark ? 0.12 : 0.16)
        }
        if sidebar.dropFolder == entry.path && entry.isDirectory {
            sol_canvas_fill_rounded(canvas.raw, r.x + inset, r.y + scale / 2, r.width - inset * 2, r.height - scale, 5 * scale, TerminalPalette.accent, 0.32)
        } else if tree.selection == entry.path {
            sol_canvas_fill_rounded(canvas.raw, r.x + inset, r.y + scale / 2, r.width - inset * 2, r.height - scale, 5 * scale, TerminalPalette.accent, sidebar.isFocused ? 0.26 : 0.14)
        } else if sidebar.hoveredRow == visible {
            sol_canvas_fill_rounded(canvas.raw, r.x + inset, r.y + scale / 2, r.width - inset * 2, r.height - scale, 5 * scale, fg, 0.06)
        } else if entry.path.lowercased() == terminalFolder?.lowercased() {
            sol_canvas_fill_rounded(canvas.raw, r.x + inset, r.y + scale / 2, r.width - inset * 2, r.height - scale, 5 * scale, TerminalPalette.accent, 0.08)
        }
        // Scrolled sideways: what's in the row moves left, its highlight stays; nothing's drawn past its left edge.
        var chevron = layout.chevron(depth: row.depth, row: r)
        chevron.x -= sidebar.scrollX
        sol_canvas_push_clip(canvas.raw, r.x + inset, r.y, r.width - inset, r.height)
        defer { sol_canvas_pop_clip(canvas.raw) }
        if entry.isDirectory {
            icon(tree.isExpanded(entry.path) ? 0xE70D : 0xE76C, chevron, pixels: 8 * scale, alpha: 0.7)
        }
        let iconRect = UIRect(x: chevron.maxX + 3 * scale, y: r.y, width: 16 * scale, height: r.height)
        // The icon pack's icon (see IconPacks), else Solanum's own.
        let side = (16 * scale).rounded()
        if !FileIcons.draw(name: entry.name, directory: entry.isDirectory, expanded: entry.isDirectory && tree.isExpanded(entry.path),
                           x: iconRect.x, y: (r.midY - side / 2).rounded(), size: side, on: canvas) {
            icon(entry.isDirectory ? 0xE8B7 : FileKind(name: entry.name).glyph, iconRect, pixels: 13 * scale, color: entry.isDirectory ? TerminalPalette.accent : nil, alpha: entry.isDirectory ? 0.85 : 0.65)
        }
        let textX = iconRect.maxX + 6 * scale
        // A name being typed: a field in the row, with its caret.
        if let editing = tree.editing, tree.editingRow == tree.rows.firstIndex(of: row) {
            let box = UIRect(x: textX - 4 * scale, y: r.y + 2 * scale, width: max(r.maxX - textX - 4 * scale, 40 * scale), height: r.height - 4 * scale)
            sol_canvas_fill_rounded(canvas.raw, box.x, box.y, box.width, box.height, 4 * scale, TerminalPalette.background, 1)
            sol_canvas_stroke_rounded(canvas.raw, box.x + 0.5, box.y + 0.5, box.width - 1, box.height - 1, 4 * scale, TerminalPalette.accent, 0.9, 1)
            FieldPainter(canvas: canvas, scale: scale, pixels: 12.5)
                .draw(editing.field, in: Self.renameField(textX: textX, box: box, scale: scale), focused: true, id: "rename")
            return
        }
        let dim: Float = entry.isDeleted || tree.cutPaths.contains(entry.path) ? 0.45 : entry.isHidden ? 0.5 : 0.9
        // Git's letter at the row's right edge, so they line up; the name stops clear of it.
        var nameEnd = r.maxX - 8 * scale
        // A repository's folder (or a collapsed one holding some): a pill with its branch, changes and how it stands
        // against its upstream, at the edge; a click on it opens Git Changes there.
        if entry.isDirectory, let repo = sidebar.repoBadge(entry.path, expanded: tree.isExpanded(entry.path)) {
            let pixels = 10.5 * scale
            var parts: [(String, UInt32, Float)] = [(repo.text, fg, 0.75)]
            if repo.changes > 0 { parts.append(("\u{25CF}\(repo.changes)", GitLook.badge("M").color, 0.95)) }
            if repo.ahead > 0 { parts.append(("\u{2191}\(repo.ahead)", TerminalPalette.accent, 0.95)) }
            if repo.behind > 0 { parts.append(("\u{2193}\(repo.behind)", GitLook.badge("M").color, 0.95)) }
            let widths = parts.map { p -> Float in let u = Array(p.0.utf16); return sol_canvas_measure_label(canvas.raw, u, Int32(u.count), pixels, 1).rounded(.up) }
            let gap = 5 * scale, pad = 6 * scale
            var w = widths.reduce(0, +) + gap * Float(parts.count - 1) + pad * 2
            w = min(w, max(r.width * 0.55, 40 * scale))
            let pill = UIRect(x: r.maxX - inset - 4 * scale - w, y: r.y + 3 * scale, width: w, height: r.height - 6 * scale)
            sol_canvas_fill_rounded(canvas.raw, pill.x, pill.y, pill.width, pill.height, pill.height / 2, TerminalPalette.accent, sidebar.hoveredRepoBadge == entry.path ? 0.26 : 0.13)
            sol_canvas_push_clip(canvas.raw, pill.x + pad, pill.y, max(pill.width - pad * 2, 0), pill.height)
            var x = pill.x + pad
            for (i, p) in parts.enumerated() {
                let u = Array(p.0.utf16)
                sol_canvas_draw_label(canvas.raw, x, pill.y, widths[i] + 2, pill.height, u, Int32(u.count), pixels, 1, i == 0 ? TerminalPalette.accent : p.1, p.2)
                x += widths[i] + gap
            }
            sol_canvas_pop_clip(canvas.raw)
            sidebar.repoBadges.append((entry.path, pill))
            nameEnd = pill.x - 6 * scale
        } else if let badge {
            let units = Array(badge.letter.utf16), pixels = 11 * scale
            let w = sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels, 1)
            let x = r.maxX - inset - 7 * scale - w
            sol_canvas_draw_label(canvas.raw, x, r.y, w + 2, r.height, units, Int32(units.count), pixels, 1, badge.color, 0.9)
            nameEnd = x - 6 * scale
        }
        label(entry.name, UIRect(x: textX, y: r.y, width: max(nameEnd - textX, 0), height: r.height), pixels: 12.5 * scale, alpha: dim)
        // A deleted file's name struck through, as the Mac's.
        if entry.isDeleted {
            let units = Array(entry.name.utf16)
            let w = min(sol_canvas_measure_label(canvas.raw, units, Int32(units.count), 12.5 * scale, 0), max(nameEnd - textX, 0))
            sol_canvas_fill_rect(canvas.raw, textX, (r.midY + 0.5 * scale).rounded(), w, max(scale.rounded(), 1), fg, dim)
        }
    }
}
