import CCanvas
import Foundation
import WinSDK

/// A window: a tab bar drawn in the title bar's place, one pane per tab, and a status bar. The real title bar is gone, but
/// the window keeps its frame, so it still resizes, snaps and has a shadow. Reporting the maximize button to Windows as
/// such is what brings up Snap Layouts when the pointer rests on it.
final class TerminalWindow {
    private static let className = wide("SolanumTerminalWindow")
    private static var windows: [HWND: TerminalWindow] = [:]
    /// Every window, in a steady order (for the agents pill's "window 2").
    static var allWindows: [TerminalWindow] { windows.sorted { UInt(bitPattern: $0.key) < UInt(bitPattern: $1.key) }.map(\.value) }
    var allPanes: [TerminalPane] { panes }
    /// Runs work on a Solanum window's thread (the one all windows share), from another thread: for Settings, which has
    /// no queue of its own. With no window open it runs straight away.
    static func onAnyWindowThread(_ work: @escaping () -> Void) {
        if let w = windows.values.first { w.runOnWindowThread(work) } else { work() }
    }

    /// The window that last had the keyboard, for what's opened from elsewhere (Settings).
    private static weak var lastFocused: TerminalWindow?

    /// A file in a tab of its own in the Solanum window used last, brought to the front: a theme's file, from Settings.
    /// A card about `pane`, as on the Mac: in the window in front (else the pane's own), going to the pane's tab when
    /// clicked; the taskbar button flashes when Solanum isn't in front.
    @discardableResult
    static func postNotice(_ card: NoticeRules.Card, about pane: TerminalPane, button: (title: String, action: () -> Void)? = nil,
                           keepsOpen: Bool = false, lifetime: TimeInterval = 30) -> CornerNotice? {
        guard let own = pane.host else { return nil }
        let foreground = windows.values.first { $0.hwnd == GetForegroundWindow() }
        let shown = foreground ?? own
        let notice = CornerNotice(card, button: button, keepsOpen: keepsOpen, lifetime: lifetime)
        notice.onClick = { [weak pane] in pane?.host?.goTo(pane) }
        shown.notices.show(notice)
        shown.invalidate()
        if foreground == nil { flashTaskbarButton(own.hwnd) }
        return notice
    }

    /// A card about Solanum itself (an update), not a tab: in the window in front, else the first; the taskbar button
    /// flashes when Solanum isn't in front.
    @discardableResult
    static func postAppNotice(_ card: NoticeRules.Card, button: (title: String, action: () -> Void)? = nil, lifetime: TimeInterval = 30) -> CornerNotice? {
        let foreground = windows.values.first { $0.hwnd == GetForegroundWindow() }
        guard let shown = foreground ?? allWindows.first else { return nil }
        let notice = CornerNotice(card, button: button, lifetime: lifetime)
        shown.notices.show(notice)
        shown.invalidate()
        if foreground == nil { flashTaskbarButton(shown.hwnd) }
        return notice
    }

    /// The pane is on screen in front of the user: this window in front, its tab showing.
    func isWatching(_ pane: TerminalPane) -> Bool {
        hwnd == GetForegroundWindow() && visiblePanes.contains { $0 === pane }
    }

    /// The pane's tab is in front in its column (whether or not this window is).
    func isShowing(_ pane: TerminalPane) -> Bool { visiblePanes.contains { $0 === pane } }

    /// Brings a pane's tab to the front, and its window.
    func goTo(_ pane: TerminalPane?) {
        guard let pane, let i = panes.firstIndex(where: { $0 === pane }) else { return }
        selectTab(i)
        if IsIconic(hwnd) { ShowWindow(hwnd, 9) }
        SetForegroundWindow(hwnd)
        invalidate()
    }

    static func openFileTabInFront(_ path: String) {
        guard let w = lastFocused ?? windows.values.first, !w.panes.isEmpty else { return }
        w.openFileTab(path, column: w.activePane.column)
        if IsIconic(w.hwnd) { ShowWindow(w.hwnd, 9) }
        SetForegroundWindow(w.hwnd)
    }

    private(set) var hwnd: HWND!
    private(set) var canvas: Canvas!
    /// Cards in the top-right corner: long commands finishing, agents stopping, ssh dropping (see CornerNotices).
    let notices = CornerNoticeStack()
    private(set) var panes: [TerminalPane] = []
    private(set) var activeIndex = 0
    private(set) var isFocused = false
    private let commandLine: String
    private var hovered: WindowPart?
    private var pressed: WindowPart?
    private var tracking = false
    /// A press that began on the terminal, whose drag and release belong to it wherever they end up.
    private var terminalHasMouse = false
    private var clientWidth = 0, clientHeight = 0
    private var tabScroll: Float = 0
    private let left: FileSidebar
    private let right: FileSidebar
    private var draggingEdge: WindowPart?
    /// A file opened from a sidebar: hands it to its default app, until there's an editor. Tests look without opening.
    var onOpenFile: ((String) -> Void) = { path in
        _ = wide(path).withUnsafeBufferPointer { ShellExecuteW(nil, nil, $0.baseAddress, nil, nil, 1) }
    }
    /// Where ssh in this window's tabs asks for passwords (see Askpass).
    private var askpass: Askpass.Server!
    var askpassPipeName: String { askpass.pipeName }
    private let runLock = NSLock()
    private var runQueue: [() -> Void] = []
    private var lastLook = Date.distantPast
    /// The window was minimized when it was last time to look (see `lookForChanges`).
    private var owesLook = false

    /// Tabs picked with Ctrl or Shift, by pane.
    private var pickedTabs: Set<UInt> = []
    /// A tab's or a group's name being typed in the tab bar.
    /// `sidebarTab`: the tab's name typed in a sidebar's heading (the left one, or the right), as on the Mac.
    private enum NameTarget { case tab(UInt), group(TabGroup), sidebarTab(UInt, left: Bool) }
    private var naming: (target: NameTarget, field: TextFieldState, placeholder: String)?
    private var menu: MenuModel?
    private var hoveredCrumb: Int?
    private var hoveredGit: (column: Int, part: GitPart)?
    private var themeHovered = false
    private var extensionsHovered = false
    /// The pinned site's icon in the status bar the pointer's on (see ExtensionTiles).
    private var tileHovered: String?
    /// The tab whose place the left sidebar shows (see `syncLeftSidebar`).
    private weak var leftOwner: TerminalPane?
    /// While split, the active tab of the column that doesn't have the keyboard.
    private var otherActiveID: UInt?
    /// How far the right column's tabs are scrolled.
    private var rightTabScroll: Float = 0
    /// The left column's share of the room while split, set by dragging the band between the columns.
    private var splitFraction: Float = 0.5
    /// A press on a tab, which may turn into dragging it.
    private var tabPress: (index: Int, grab: Float, startX: Float, dragging: Bool)?
    private var draggedX: Float = 0
    private var palettePendingSurrogate: UInt16?
    private var palette: PaletteModel?
    private var hoveredPaletteRow: Int?
    private var hoveredPalettePart: PaletteFindPart?

    /// The find bar's button under a point, if any.
    private func paletteFindPart(atX x: Float, y: Float) -> PaletteFindPart? {
        guard let palette, let find = palette.find else { return nil }
        let l = paletteLayout
        if l.icon.contains(x, y) { return .chevron }
        if let i = (0..<3).first(where: { l.toggle($0).contains(x, y) }) { return .toggle(i) }
        if find.replaceShown, l.replaceAllButton.contains(x, y) { return .replaceAll }
        return nil
    }
    private var paletteRecents: [String] = TerminalWindow.loadPaletteRecents()
    private var lastDrawn = Date.distantPast
    private(set) var paints = 0
    /// Of those, the frames that drew only the status bar, and those that drew only terminals (and perhaps the bar).
    private(set) var statusBarPaints = 0
    private(set) var terminalPaints = 0

    var activePane: TerminalPane { panes[activeIndex] }

    /// Called about ten times a second, for tests.
    var onTick: (() -> Void)?

    // MARK: - Starting

    /// What diagnostics logs of the window's comings and goings.
    private static let windowStateMessages: [UINT: String] = [
        0x0005: "WM_SIZE", 0x0006: "WM_ACTIVATE", 0x0013: "WM_QUERYOPEN", 0x0018: "WM_SHOWWINDOW", 0x001C: "WM_ACTIVATEAPP",
        0x0086: "WM_NCACTIVATE", 0x0112: "WM_SYSCOMMAND", 0x0007: "WM_SETFOCUS", 0x0008: "WM_KILLFOCUS",
        0x0046: "WM_WINDOWPOSCHANGING", 0x0047: "WM_WINDOWPOSCHANGED",
    ]

    private static func registerClass() -> Bool {
        var info = WNDCLASSEXW()
        info.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
        info.style = Win.CS_DBLCLKS
        info.lpfnWndProc = { hwnd, message, wParam, lParam in
            if let hwnd, let window = TerminalWindow.windows[hwnd] {
                guard Diagnostics.enabled else { return window.handle(message, wParam, lParam) }
                // With diagnostics on: the window going to and from the taskbar, step by step, and any message slow
                // to answer (a click on the taskbar button that lit it without bringing the window up).
                let watched = TerminalWindow.windowStateMessages[message]
                let start = Date()
                let result = window.handle(message, wParam, lParam)
                let took = Date().timeIntervalSince(start)
                if let watched {
                    var extra = ""
                    if message == 0x0046 || message == 0x0047, let pos = UnsafePointer<WINDOWPOS>(bitPattern: Int(lParam))?.pointee {
                        extra = " flags=0x\(String(pos.flags, radix: 16)) at \(pos.x),\(pos.y) \(pos.cx)x\(pos.cy)"
                    }
                    Diagnostics.log("window: \(watched) w=0x\(String(wParam, radix: 16))\(extra) -> \(result); minimized=\(IsIconic(hwnd)) "
                                    + "front=\(GetForegroundWindow() == hwnd) active=\(GetActiveWindow() == hwnd)")
                }
                if took > 0.1 { Diagnostics.log("window: message 0x\(String(message, radix: 16)) took \(Int(took * 1000)) ms") }
                return result
            }
            return DefWindowProcW(hwnd, message, wParam, lParam)
        }
        info.hInstance = GetModuleHandleW(nil)
        info.hCursor = LoadCursorW(nil, Win.arrowCursor)
        info.hIcon = LoadIconW(GetModuleHandleW(nil), Win.appIcon)
        return className.withUnsafeBufferPointer { name in
            info.lpszClassName = name.baseAddress
            return RegisterClassExW(&info) != 0
        }
    }

    /// Shows the window with a shell in it. Nil, with `failure` set, if it can't.
    init?(commandLine: String, cols: Int = 110, rows: Int = 32, activate: Bool = true, session: SavedSession? = nil, failure: inout String) {
        self.commandLine = commandLine
        let saved = Self.loadSidebarSettings()
        left = FileSidebar(visible: saved.leftVisible, width: saved.leftWidth)
        right = FileSidebar(visible: saved.rightVisible, width: saved.rightWidth)
        left.tree.showHidden = saved.showHidden
        right.tree.showHidden = saved.showHidden
        let created = Self.className.withUnsafeBufferPointer { name in
            wide("Solanum").withUnsafeBufferPointer { title in
                CreateWindowExW(0, name.baseAddress, title.baseAddress, Win.WS_OVERLAPPEDWINDOW, Win.CW_USEDEFAULT,
                                Win.CW_USEDEFAULT, 800, 600, nil, nil, GetModuleHandleW(nil), nil)
            }
        }
        guard let created else {
            failure = "Couldn't create the window (error \(GetLastError()))."
            return nil
        }
        hwnd = created
        sol_use_dark_titlebar(UnsafeMutableRawPointer(created))
        // Files from Explorer can be dropped on the sidebars and terminals.
        DragAcceptFiles(created, true)
        guard let canvas = Canvas(window: UnsafeMutableRawPointer(created), fontPixels: fontPixels()) else {
            failure = "Couldn't start Direct2D (HRESULT \(String(UInt32(bitPattern: Canvas.lastError), radix: 16)))."
            DestroyWindow(created)
            return nil
        }
        self.canvas = canvas
        TerminalPalette.current = ThemeColors(AppSettings.shared.theme)
        TerminalPalette.boldIsBright = AppSettings.shared.boldIsBright
        TerminalPalette.minimumContrast = AppSettings.shared.file.bool("minimum-contrast", true)
        applyFont(to: canvas)
        canvas.padding = scaledPadding()
        applyBackdrop()
        AppSettings.shared.onChange.append { [weak self] in self?.settingsChanged() }
        KeepAwake.onChange.append { [weak self] in self?.updateSteam(); self?.invalidate() }
        ProjectBook.onChange.append { [weak self] in self?.projectBookChanged() }
        // WSL's distributions, for the shell menus, once known.
        Shells.findWSL(post: { [weak self] work in self?.runOnWindowThread(work) }, done: {})
        Self.windows[created] = self
        if !Self.testing { _ = SetTimer(created, Self.autosaveTimer, 30_000, nil) }
        askpass = Askpass.Server(post: { [weak self] work in self?.runOnWindowThread(work) })
        askpass.handler = { [weak self] request, reply in self?.answerAskpass(request, reply) ?? reply(nil) }
        for sidebar in [left, right] {
            sidebar.tree.onNeedsListing = { [weak self, weak sidebar] folder in
                guard let sidebar else { return }
                self?.listInBackground(folder, for: sidebar)
            }
        }
        sizeWindow(toCols: cols, rows: rows)
        // Takes the title bar's place out of the frame, now that it's listening.
        SetWindowPos(created, nil, 0, 0, 0, 0, Win.SWP_NOMOVE | Win.SWP_NOSIZE | Win.SWP_NOZORDER | Win.SWP_NOACTIVATE | Win.SWP_FRAMECHANGED)
        if let session { restore(session) }
        guard !panes.isEmpty || addPane() else {
            failure = "Couldn't start the shell: \(commandLine.prefix(60))"
            Self.windows[created] = nil
            DestroyWindow(created)
            return nil
        }
        ShowWindow(created, session?.maximized == true ? Win.SW_MAXIMIZE : activate ? Win.SW_SHOW : Win.SW_SHOWNOACTIVATE)
        _ = SetTimer(created, 1, 100, nil)
    }

    /// The right sidebar only exists in a split window, as on the Mac.
    private var rightIsShowing: Bool { isSplit && right.isVisible }

    // MARK: - Columns

    /// Two columns side by side, each with its own tabs, as on the Mac. The tabs stay in one list, the left column's first.
    var isSplit: Bool { panes.contains { $0.column == 1 } }
    private var splitCount: Int? { isSplit ? panes.filter { $0.column == 0 }.count : nil }

    /// The active tab of the column without the keyboard, while split.
    private var otherActivePane: TerminalPane? {
        guard isSplit, !panes.isEmpty else { return nil }
        let column = 1 - activePane.column
        return panes.first { $0.id == otherActiveID && $0.column == column } ?? panes.first { $0.column == column }
    }
    /// What's on screen: the active tab, and while split the other column's.
    var visiblePanes: [TerminalPane] { panes.isEmpty ? [] : [activePane] + (otherActivePane.map { [$0] } ?? []) }
    private var leftActivePane: TerminalPane { activePane.column == 0 ? activePane : otherActivePane ?? activePane }
    private var rightActivePane: TerminalPane? { !isSplit ? nil : activePane.column == 1 ? activePane : otherActivePane }
    /// The tab a sidebar follows: the right one's is the right column's.
    private func pane(for sidebar: FileSidebar) -> TerminalPane { sidebar === right ? rightActivePane ?? activePane : leftActivePane }
    /// The visible tab under a point of the terminal area.
    private func pane(atX x: Float) -> TerminalPane { isSplit && x >= layout.divider ? rightActivePane ?? activePane : leftActivePane }

    /// Keeps each column's tabs together, the left one's first, after anything that moved them; one column if the left
    /// one has emptied.
    private func normalizeColumns() {
        if !panes.contains(where: { $0.column == 0 }) { panes.forEach { $0.column = 0 } }
        let active = panes.indices.contains(activeIndex) ? panes[activeIndex] : nil
        // Each column's tabs, with a group's tabs together after its first one: a tab that joined a group from the other
        // column, then came back when the split closed, sits with its group, not at the end under a second chip.
        func gathered(_ list: [TerminalPane]) -> [TerminalPane] {
            var out: [TerminalPane] = [], placed = Set<ObjectIdentifier>()
            for p in list where !placed.contains(ObjectIdentifier(p)) {
                let run = p.group.map { g in list.filter { $0.group === g } } ?? [p]
                out += run
                run.forEach { placed.insert(ObjectIdentifier($0)) }
            }
            return out
        }
        panes = gathered(panes.filter { $0.column == 0 }) + gathered(panes.filter { $0.column == 1 })
        if let active, let i = panes.firstIndex(where: { $0 === active }) { activeIndex = i }
        if !isSplit {
            otherActiveID = nil
            rightTabScroll = 0
        }
    }

    /// Where a tab's terminal is drawn: its column, under any pages open above it and the chat's header while Claude
    /// Code runs there (see ChatHeader).
    func area(for pane: TerminalPane) -> UIRect {
        let r = editorSplit(for: pane).terminal, h = min(pane.chat.headerHeight(scale), r.height)
        return UIRect(x: r.x, y: r.y + h, width: r.width, height: r.height - h)
    }

    /// The chat's header over a tab: the strip above its terminal area.
    func chatHeaderArea(for pane: TerminalPane) -> UIRect {
        let r = editorSplit(for: pane).terminal
        return UIRect(x: r.x, y: r.y, width: r.width, height: min(pane.chat.headerHeight(scale), r.height))
    }

    /// The palette's "Claude Code: Switch Between Chat and Terminal": the focused tab's Claude Code from one view to the
    /// other. Without Claude Code running there, a beep.
    func switchChatView() {
        guard !panes.isEmpty, activePane.chat.running else { _ = MessageBeep(UINT(0x30)); return }
        activePane.chat.pick(chat: !activePane.chat.shown)
        invalidate()
    }

    /// Claude Code started or stopped in a tab: its header came or went, and the terminal under it is sized again.
    func chatHeaderChanged() {
        resizePanes()
        invalidate()
    }

    private func grid(for area: UIRect) -> (cols: Int, rows: Int) {
        let m = canvas.metrics
        let w = max(area.width - canvas.padding * 2, 0), h = max(area.height - canvas.padding * 2, 0)
        return (max(Int(w / m.cellWidth), 2), max(Int(h / m.cellHeight), 1))
    }

    /// Each tab sized to its column.
    private func resizePanes() {
        // Sliding: the slide's end does it (see `holdsSize`).
        guard !holdsSize else { return }
        for pane in panes {
            let g = grid(for: area(for: pane))
            pane.resize(cols: g.cols, rows: g.rows)
        }
    }

    /// Splits the window, with a new tab in the right column in this one's folder, or a new tab in the right column.
    func splitRight() {
        let cwd = activePane.sshArguments == nil ? activePane.terminal.cwd : nil
        addPane(cwd: cwd, column: 1)
    }

    /// Moves a tab to the other column, splitting the window if it isn't; it can't be the only tab.
    /// Splits the window with `pane` alone on the left and every other tab on the right: a tab dragged onto the left
    /// half of the terminals.
    func splitToLeft(_ pane: TerminalPane) {
        guard !isSplit, panes.count > 1 else { return }
        let previous = activePane
        panes.forEach { $0.column = 1 }
        pane.column = 0
        pane.group = nil
        // The right column shows the tab that was showing (or, if that's the one moving, the one beside it).
        otherActiveID = previous !== pane ? previous.id : panes.first { $0 !== pane }?.id
        normalizeColumns()
        layoutChanged()
        if let i = panes.firstIndex(where: { $0 === pane }) { activate(i) }
    }

    /// `alone`: just this tab, though it's a project's (a file or page shown in split view, or full again).
    func moveToOtherColumn(_ pane: TerminalPane, at index: Int? = nil, alone: Bool = false) {
        guard isSplit || panes.count > 1 else { return }
        let from = pane.column
        // The column it leaves keeps an active tab: the one before it, or after.
        if pane === activePane || pane.id == otherActiveID || otherActiveID == nil {
            let rest = panes.filter { $0.column == from && $0 !== pane }
            let at = panes.firstIndex { $0 === pane } ?? 0
            let stay = rest.last { r in (panes.firstIndex { $0 === r } ?? 0) < at } ?? rest.first
            if pane === activePane { otherActiveID = stay?.id } else if pane.id == otherActiveID { otherActiveID = stay?.id }
        }
        let wasSplit = isSplit
        // A project's tab takes its whole group along, as on the Mac: a Lead moved out alone left its group behind.
        if index == nil, !alone, let g = pane.group, ProjectBook.project(for: g) != nil {
            let members = panes.filter { $0.group === g && $0.column == from }
            guard wasSplit || panes.count > members.count else { return }
            for m in members { m.column = wasSplit ? 1 - from : 1 }
            normalizeColumns()
            layoutChanged()
            if let i = panes.firstIndex(where: { $0 === pane }) { activate(i) }
            return
        }
        pane.column = wasSplit ? 1 - from : 1
        pane.group = nil
        if let index, let i = panes.firstIndex(where: { $0 === pane }) {
            panes.remove(at: i)
            panes.insert(pane, at: min(index, panes.count))
            // Put among a group's tabs over there, it joins that group, as it would in its own column. Before the columns
            // are tidied, which would otherwise move it past the group's end.
            TabGroupOps.settle(pane, in: panes.filter { $0.column == pane.column })
        }
        normalizeColumns()
        layoutChanged()
        if let i = panes.firstIndex(where: { $0 === pane }) { activate(i) }
    }

    /// A tab shown in split view, beside the one you're on: moved to the other column when it's in this one (splitting
    /// the window if it isn't), else shown in the column it's in. As the Mac's; it stays in its group.
    func showInSplit(_ pane: TerminalPane) {
        let group = pane.group
        if pane.column == activePane.column {
            guard isSplit || panes.count > 1 else { return }
            let mine = activePane
            moveToOtherColumn(pane, alone: true)
            pane.group = group
            // The tab you were on stays in front where it is, the keyboard with it.
            if mine !== pane, let i = panes.firstIndex(where: { $0 === mine }) { otherActiveID = pane.id; activate(i) }
            return layoutChanged()
        }
        if let i = panes.firstIndex(where: { $0 === pane }) { activate(i) }
    }

    /// A tab shown full: one in split view comes back to the other column (the split closing with its last tab), shown
    /// there; else it's shown where it is.
    func showFull(_ pane: TerminalPane) {
        if isSplit {
            let group = pane.group
            if panes.filter({ $0.column == pane.column }).count == 1 {
                closeSplit()
            } else {
                moveToOtherColumn(pane, alone: true)
            }
            pane.group = group
            normalizeColumns()
            layoutChanged()
        }
        if let i = panes.firstIndex(where: { $0 === pane }) { activate(i) }
    }

    /// Puts the columns back together: the right one's tabs join the left one's, nothing in them lost.
    func closeSplit() {
        guard isSplit else { return }
        panes.forEach { $0.column = 0 }
        normalizeColumns()
        layoutChanged()
        detailsChanged()
    }

    /// The keyboard to the other column's active tab.
    func focusOtherColumn() {
        guard let other = otherActivePane, let i = panes.firstIndex(where: { $0 === other }) else { return }
        activate(i)
    }

    private var dpi: Float { dpiForTest ?? Float(GetDpiForWindow(hwnd)) }
    /// For tests: the window drawn at another scale (1.5 for 150%), as on a monitor set so; nil for the monitor's own.
    private var dpiForTest: Float?
    func setScaleForTest(_ s: Float?) {
        dpiForTest = s.map { $0 * 96 }
        applyFont(to: canvas)
        canvas.padding = scaledPadding()
        layoutChanged()
        invalidate()
    }
    private var scale: Float { dpi / 96 }
    private func fontPixels() -> Float { Float(AppSettings.shared.fontSize) * dpi / 72 }
    private func scaledPadding() -> Float { (Float(AppSettings.shared.padding) * scale).rounded() }

    private func applyFont(to target: Canvas) {
        target.setFont(family: AppSettings.shared.fontFamily, pixels: fontPixels(), lineHeight: Float(AppSettings.shared.lineHeight))
        if target === canvas { syncCellSizes() }
    }

    /// The pages above the terminals lay text out by the font's cell, copied when each opened: after the font changes
    /// (moving to a display of another scale, the text size, Settings) they take the new one, or each run of text would
    /// be placed by the old size and drawn at the new, running into the next.
    private func syncCellSizes() {
        guard canvas != nil else { return }
        let size = (canvas.metrics.cellWidth, canvas.metrics.cellHeight)
        for pane in panes {
            for item in pane.editors {
                switch item.panel {
                case let p as FileEditorPanel: p.cellSize = size
                case let p as MarkdownPreviewPanel: p.cellSize = size
                case let p as GitCommitPanel: p.cellSize = size
                case let p as GitChangesPanel: p.cellSize = size
                default: break
                }
            }
        }
    }

    /// Settings have changed, here or in the file: everything that depends on them follows.
    private func settingsChanged() {
        let settings = AppSettings.shared
        Diagnostics.refresh()
        // A new theme eases in over a moment rather than snapping, unless Windows has animations off. (A theme's picture,
        // behind it, changes straight away.)
        let colors = ThemeColors(settings.theme)
        if animatesSidebars && !isTesting && TerminalPalette.fade(to: colors) {
            _ = SetTimer(hwnd, Self.themeTimer, 15, nil)
        } else if !isTesting || TerminalPalette.current != colors {
            TerminalPalette.current = colors
        }
        TerminalPalette.boldIsBright = settings.boldIsBright
        TerminalPalette.minimumContrast = settings.file.bool("minimum-contrast", true)
        applyFont(to: canvas)
        canvas.padding = scaledPadding()
        applyBackdrop()
        panes.forEach { $0.terminal.setScrollbackLimit(settings.scrollback) }
        layoutChanged()
        detailsChanged()
    }

    /// What the window was last told about showing the desktop through it.
    private var appliedBackdrop: (transparent: Bool, blur: Bool)?

    /// The background as solid as asked, as on the Mac: below 1 the desktop shows through, blurred by Windows 11's
    /// acrylic if blur is on. Text and everything drawn on the background stay solid.
    private func applyBackdrop() {
        let settings = AppSettings.shared, opacity = Float(settings.opacity)
        // A theme's own picture comes first: the window shows it rather than the desktop.
        if let image = settings.theme.image, let url = ThemeFiles.imageURL(image), FileManager.default.fileExists(atPath: url.path) {
            sol_canvas_set_opacity(canvas.raw, Float(image.tint))
            showThemeImage(url, image)
            if appliedBackdrop.map({ $0 != (false, false) }) ?? true {
                appliedBackdrop = (false, false)
                sol_window_set_backdrop(UnsafeMutableRawPointer(hwnd), 0, 0)
            }
            return
        }
        if themeImageSize != nil {
            themeImageSize = nil
            themeImageShown = nil
            wallpaperKey = nil
            sol_canvas_set_wallpaper_zoom(canvas.raw, 1)
            sol_canvas_set_wallpaper(canvas.raw, nil, 0, 0, 0, 0xFFFFFFFF, 0)
        }
        let wallpaper = opacity < 1 && settings.showsWallpaper
        sol_canvas_set_opacity(canvas.raw, opacity)
        if wallpaper {
            followWallpaper(recheck: true)
        } else if wallpaperKey != nil {
            wallpaperKey = nil
            wallpaperMonitor = nil
            sol_canvas_set_wallpaper(canvas.raw, nil, 0, 0, 0, 0xFFFFFFFF, 0)
        }
        // With the wallpaper drawn in, the window itself is solid: the system has nothing to do.
        let wanted = (transparent: opacity < 1 && !wallpaper, blur: settings.blur)
        guard appliedBackdrop.map({ $0 != wanted }) ?? true else { return }
        appliedBackdrop = wanted
        sol_window_set_backdrop(UnsafeMutableRawPointer(hwnd), wanted.transparent ? 1 : 0, wanted.blur ? 1 : 0)
    }

    /// The theme's picture's size as it was made, while one is showing (see `showThemeImage`).
    private var themeImageSize: (width: Int32, height: Int32)?
    /// The picture showing and the blur it was made with, in its own pixels: made again when the window's size (or
    /// the display's scale) changes that by more than a little.
    private var themeImageShown: (url: URL, image: ThemeImage, sigma: Float)?
    /// A picture's size as it's made, by its file and when it changed, so it's read only once.
    private var themeImageMadeSize: (key: String, size: (width: Int32, height: Int32))?

    /// A theme's picture behind the window, blurred as the theme has it, made again only when it's changed. The blur
    /// is the Mac's (ThemeBackdrop): its spread in points, so in pixels of the picture as it's made, which is drawn
    /// zoomed to fill the window, it's that times the display's scale over the zoom.
    private func showThemeImage(_ url: URL, _ image: ThemeImage) {
        let modified = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let file = "\(url.path)|\(modified)"
        if themeImageMadeSize?.key != file {
            let size = wide(url.path).withUnsafeBufferPointer { path -> (Int32, Int32) in
                var w: Int32 = 0, h: Int32 = 0
                guard sol_image_file_size(canvas.raw, path.baseAddress, &w, &h) >= 0, w > 0, h > 0 else { return (0, 0) }
                // Big pictures are made no bigger than a large screen: more wouldn't show.
                let shrink = min(1, 2560 / Float(max(w, h)))
                return (Int32(Float(w) * shrink), Int32(Float(h) * shrink))
            }
            themeImageMadeSize = (file, (size.0, size.1))
        }
        guard let made = themeImageMadeSize?.size, made.width > 0 else {
            themeImageSize = nil
            return
        }
        let sigma = themeImageSigma(image, made: made)
        let color = HexColor(AppSettings.shared.theme.background)?.rgb ?? 0
        let key = "image|\(file)|\(sigma)|\(color)"
        if key != wallpaperKey {
            wallpaperKey = key
            wallpaperMonitor = nil
            let ok = wide(url.path).withUnsafeBufferPointer { sol_canvas_set_wallpaper(canvas.raw, $0.baseAddress, made.width, made.height, 2, color, sigma) >= 0 }
            themeImageSize = ok ? made : nil
        }
        themeImageShown = (url, image, sigma)
        fitThemeImage(remake: false)
    }

    /// The blur in pixels of the picture as made, at the window's size now (to a tenth, so a pixel's resize doesn't remake it).
    private func themeImageSigma(_ image: ThemeImage, made: (width: Int32, height: Int32)) -> Float {
        let w = Float(clientWidth), h = Float(clientHeight)
        let zoom = w > 0 && h > 0 ? max(w / Float(made.width), h / Float(made.height)) : 1
        return (Float(ThemeBackdrop.sigma(blur: image.blur, scale: Double(scale), zoom: Double(zoom))) * 10).rounded() / 10
    }

    /// The theme's picture filling the window, cropped to it, centered; `remake`: made again first if the window's
    /// size has changed its blur by more than a twentieth.
    private func fitThemeImage(remake: Bool = true) {
        guard let size = themeImageSize else { return }
        if remake, let shown = themeImageShown {
            let sigma = themeImageSigma(shown.image, made: size)
            if abs(sigma - shown.sigma) > max(0.2, shown.sigma * 0.05) { return showThemeImage(shown.url, shown.image) }
        }
        let w = Float(clientWidth), h = Float(clientHeight)
        let zoom = max(w / Float(size.width), h / Float(size.height))
        sol_canvas_set_wallpaper_zoom(canvas.raw, zoom)
        sol_canvas_set_wallpaper_origin(canvas.raw, ((w - Float(size.width) * zoom) / 2).rounded(), ((h - Float(size.height) * zoom) / 2).rounded())
        invalidate()
    }

    /// The wallpaper drawn in (see `followWallpaper`): what it was made from, and where its monitor is on the screen.
    private var wallpaperKey: String?
    private var wallpaperArea: (x: Int32, y: Int32) = (0, 0)
    private var wallpaperMonitor: HMONITOR?

    /// Keeps the wallpaper behind the window lined up with the screen, so the window seems to show the desktop: read
    /// again when asked (`recheck`) or the window's moved to another monitor, and made again only if it's changed.
    private func followWallpaper(recheck: Bool = false) {
        let settings = AppSettings.shared
        guard themeImageSize == nil, settings.opacity < 1, settings.showsWallpaper, recheck || wallpaperKey != nil else { return }
        let monitor = MonitorFromWindow(hwnd, DWORD(2))
        if recheck || monitor != wallpaperMonitor {
            var info = MONITORINFO()
            info.cbSize = DWORD(MemoryLayout<MONITORINFO>.size)
            guard let monitor, GetMonitorInfoW(monitor, &info) else { return }
            let center = ((info.rcMonitor.left + info.rcMonitor.right) / 2, (info.rcMonitor.top + info.rcMonitor.bottom) / 2)
            var path = [UInt16](repeating: 0, count: 2048), area = [Int32](repeating: 0, count: 4)
            var position: Int32 = 4, color: UInt32 = 0
            guard sol_wallpaper_at(center.0, center.1, &path, Int32(path.count), &area, &position, &color) >= 0 else { return }
            let file = String(decoding: path.prefix { $0 != 0 }, as: UTF16.self)
            // A slideshow changes the picture in the same file.
            let modified = ((try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            // As the Mac blurs the desktop's picture (48 points), in pixels of the monitor it's made for.
            let blur = settings.blur ? (Float(ThemeBackdrop.sigma(blur: 48)) * scale * 10).rounded() / 10 : 0
            let key = "\(file)|\(modified)|\(area)|\(position)|\(color)|\(blur)"
            if key != wallpaperKey {
                wallpaperKey = key
                if file.isEmpty {
                    sol_canvas_set_wallpaper(canvas.raw, nil, area[2], area[3], position, color, blur)
                } else {
                    _ = wide(file).withUnsafeBufferPointer { sol_canvas_set_wallpaper(canvas.raw, $0.baseAddress, area[2], area[3], position, color, blur) }
                }
            }
            wallpaperArea = (area[0], area[1])
            wallpaperMonitor = monitor
        }
        var origin = POINT()
        ClientToScreen(hwnd, &origin)
        sol_canvas_set_wallpaper_origin(canvas.raw, Float(wallpaperArea.x - origin.x), Float(wallpaperArea.y - origin.y))
        invalidate()
    }

    private var layout: WindowLayout { layout(leftWidth: (sidebarWidth(left) * left.shown).rounded()) }

    private func layout(leftWidth: Float) -> WindowLayout {
        var l = WindowLayout(width: Float(clientWidth), height: Float(clientHeight), scale: scale, tabCount: panes.count, tabScroll: tabScroll,
                             chips: chipWidths(), hiddenTabs: hiddenTabs, leftWidth: leftWidth, rightWidth: rightIsShowing ? sidebarWidth(right) : 0,
                             showsRightToggle: isSplit, splitCount: splitCount, rightTabScroll: rightTabScroll, splitFraction: splitFraction)
        // A group opening or closing: its tabs part shown.
        if let a = groupMotion {
            let f = a.shown
            for i in panes.indices where panes[i].group === a.group && tucksAway(panes[i]) { l.tabShown[i] = f }
        }
        // A worker coming out beside its Lead, or going back, in a project collapsed.
        for (id, m) in tabMotions {
            if let i = panes.firstIndex(where: { $0.id == id }) { l.tabShown[i] = m.shown }
        }
        // Windows' shells, beside the ssh hosts button.
        l.hasShellButton = true
        // The pills' strip down the right edge, when they go there.
        if showsEdgeStrip { l.edgeWidth = (EdgeStrip.frameWidth * scale).rounded() }
        return l
    }

    /// The layout once the left sidebar has finished sliding (where it's going).
    private var settledLayout: WindowLayout { layout(leftWidth: left.isVisible ? sidebarWidth(left) : 0) }

    /// Where the terminal (the left column's, when split) is drawn. While the left sidebar slides, its edge moves with the
    /// sidebar's and its right edge stays where it is, as on the Mac; what runs in it keeps its size until the slide ends
    /// (see `holdsSize`), as each resize makes the shell and programs like Claude Code redraw.
    private var terminalArea: UIRect { layout.terminal }

    /// The right column's, while split: its left edge moves with the band between the columns.
    private var rightTerminalArea: UIRect { layout.rightTerminal }

    /// The layout the tab bar is drawn with: while its tabs slide to where a sidebar that came or went at once left them
    /// (see `stripSlide`), the left width they're at on the way.
    private var tabBarLayout: WindowLayout {
        guard let s = stripSlide else { return layout }
        let l = layout
        return layout(leftWidth: s.width(to: l.leftWidth).rounded())
    }

    /// Where the left sidebar is drawn: its full width, slid partly off the window's edge while it comes and goes, down to
    /// the foot its Files | Agents switch is in (SidebarModeSwitch).
    private var leftSidebarArea: UIRect {
        let l = layout, full = sidebarWidth(left)
        return UIRect(x: l.leftWidth - full, y: l.leftSidebar.y, width: full, height: max(l.leftSidebar.height - SidebarModeSwitch.foot(scale), 0))
    }

    // MARK: - Sliding the sidebars

    private var slideStart = Date.distantPast
    private var slideFrom: Float = 0
    private static let slideTimer: UINT_PTR = 5
    /// While a group's tabs slide into or out of its chip.
    private static let groupTimer: UINT_PTR = 8
    /// While a new theme's colors ease in.
    private static let themeTimer: UINT_PTR = 9
    /// While the theme's icon is a GIF: its frames.
    private static let iconTimer: UINT_PTR = 10
    private var iconTimerRunning = false

    /// A group opening or closing, as on the Mac: its tabs slide out of its chip, or back into it, over a fifth of a second.
    private struct GroupMotion {
        let group: TabGroup
        let opening: Bool
        let start = Date()
        static let duration: Double = 0.2
        var progress: Float { Float(min(Date().timeIntervalSince(start) / Self.duration, 1)) }
        /// How much of each tab shows: eased out, quick then settling.
        var shown: Float {
            let e = 1 - pow(1 - progress, 3)
            return opening ? e : 1 - e
        }
    }
    private var groupMotion: GroupMotion?

    /// A tab coming out of a collapsed group, or going back into it: how much of it shows, eased at both ends so it's seen as a
    /// slide, as on the Mac.
    private struct TabMotion {
        let from: Float, to: Float
        let start = Date()
        static let duration: Double = 0.34
        var progress: Float { Float(min(Date().timeIntervalSince(start) / Self.duration, 1)) }
        var shown: Float {
            let t = progress, e = t < 0.5 ? 4 * t * t * t : 1 - pow(2 - 2 * t, 3) / 2
            return from + (to - from) * e
        }
    }
    /// By the tabs' ids.
    private var tabMotions: [UInt: TabMotion] = [:]

    /// Tabs whose place in a collapsed project changed (`was`: those hidden before): each slides out of, or back into, the strip.
    private func moveTucked(from was: Set<UInt>) {
        guard animatesSidebars else { return }
        let now = Set(hiddenTabs.map { panes[$0].id })
        for pane in panes where was.contains(pane.id) != now.contains(pane.id) && pane.group?.collapsed == true && pane.group !== groupMotion?.group {
            let to: Float = now.contains(pane.id) ? 0 : 1
            tabMotions[pane.id] = TabMotion(from: tabMotions[pane.id]?.shown ?? 1 - to, to: to)
        }
        if !tabMotions.isEmpty { _ = SetTimer(hwnd, Self.groupTimer, 10, nil) }
    }

    private func groupStep() {
        tabMotions = tabMotions.filter { $0.value.progress < 1 }
        if let a = groupMotion, a.progress >= 1 { groupMotion = nil }
        guard groupMotion != nil || !tabMotions.isEmpty else {
            KillTimer(hwnd, Self.groupTimer)
            settleTabScroll()
            invalidate()
            return
        }
        invalidate()
    }
    /// While the Quantum Moon's reading animates.
    private static let readingTimer: UINT_PTR = 6
    /// The files-changed panel growing, shrinking or unfolding a file.
    private static let promptPanelTimer: UINT_PTR = 13
    /// While Keep Awake is on: the cup's steam rising, about 12 times a second.
    private static let steamTimer: UINT_PTR = 7
    private var steaming = false

    /// Redraw Terminal (Ctrl+Shift+L): the tab's program repaints its whole screen, as after a resize, and the window's
    /// drawn afresh. For when output that came during a resize (Claude Code's, say) is left garbled.
    private static let redrawTimer: UINT_PTR = 12
    /// Saves what's open every half minute, as the Mac does, so a crash or the PC going down (not just closing the
    /// window) still brings back the tabs, their folders and pins.
    private static let autosaveTimer: UINT_PTR = 20
    /// While a picture strip in Claude Code grows: drawn sixty times a second.
    private static let picturesTimer: UINT_PTR = 22
    /// The flower by a chat's busy line turning, thirty times a second while one shows.
    private static let spinnerTimer: UINT_PTR = 23
    private(set) var spinnerPaints = 0
    private var spinnerTicks = 0

    private var spinningChats: [ChatController] {
        visiblePanes.filter { ($0.editors.isEmpty || editorSplit(for: $0).showsTerminal) && $0.chat.shown && $0.chat.spinnerRect != nil }.map(\.chat)
    }

    /// The next frame of the flowers alone, over the last one (each sits on nothing but the window's background), rather
    /// than the whole window thirty times a second. With something that may be over them, a whole frame now and then.
    func drawSpinners() {
        let chats = spinningChats
        guard !chats.isEmpty, !IsIconic(hwnd) else { KillTimer(hwnd, Self.spinnerTimer); return }
        // A frame's due anyway, and has them.
        guard !GetUpdateRect(hwnd, nil, false) else { return }
        spinnerTicks += 1
        let covered = menu != nil || dialog != nil || palette != nil || sheet != nil || dragGhost != nil || themeHovered || !notices.isEmpty || reading != nil
            || agentsPill.expanded || promptPanel.expanded || chats.contains { $0.listRect != nil || $0.preview != nil }
        if covered {
            if spinnerTicks % 4 == 0 { invalidate() }
            return
        }
        for chat in chats {
            guard let r = chat.spinnerRect else { continue }
            let begun = sol_canvas_begin_part(canvas.raw, TerminalPalette.background, r.x, r.y, r.width, r.height)
            guard begun >= 0 else { return invalidate() }
            if begun == 0 {
                // The theme's gradient down the whole window, as a whole frame has it (WindowChrome.draw): without it the
                // square was the gradient's top color, and flashed against the rest at each whole frame.
                sol_canvas_fill_gradient(canvas.raw, 0, 0, Float(clientWidth), Float(clientHeight), TerminalPalette.background, TerminalPalette.backgroundBottom)
                ChatSpinner.draw(on: canvas, in: r, scale: scale)
            }
            let ended = sol_canvas_end(canvas.raw)
            // A new target has no last frame to draw over.
            guard begun == 0, ended >= 0 else { return invalidate() }
            spinnerPaints += 1
        }
    }

    /// When the window last came up by itself, brought to the front while minimized (see WM_RESTORE_SELF).
    private var selfRestoredAt: Date?
    private var lastAutosave: Data?

    /// Writes the session when it's changed since it was last written. One window's session is the file's, so with
    /// several open it's left to closing them (which saves the last).
    func autosave() {
        guard !panes.isEmpty, !Self.testing, Self.windows.count == 1, SavedSession.file != nil else { return }
        let session = currentSession()
        guard let data = try? JSONEncoder().encode(session), data != lastAutosave else { return }
        lastAutosave = data
        session.save()
    }
    private weak var redrawing: TerminalPane?
    /// For tests: the size is still nudged.
    var isRedrawingTerminal: Bool { redrawing != nil }

    func redrawTerminal() {
        guard !panes.isEmpty else { return }
        if let earlier = redrawing { earlier.endRedraw() }
        redrawing = activePane
        activePane.beginRedraw()
        // Long enough for the program to have seen the narrower size, then back to its own.
        _ = SetTimer(hwnd, Self.redrawTimer, 150, nil)
        invalidate()
    }

    /// While a scrollbar shows or fades: drawn about 30 times a second.
    private static let scrollBarTimer: UINT_PTR = 11
    private var scrollBarTicking = false

    private func updateScrollBarTimer() {
        let want = ScrollBars.isAnimating
        guard want != scrollBarTicking else { return }
        scrollBarTicking = want
        if want { _ = SetTimer(hwnd, Self.scrollBarTimer, 33, nil) } else { _ = KillTimer(hwnd, Self.scrollBarTimer) }
    }

    /// The steam moves while Keep Awake is on, the window's showing and Windows' animation effects are on; else it stands still.
    func updateSteam() {
        let want = KeepAwake.isOn && animatesSidebars && !IsIconic(hwnd)
        guard want != steaming else { return }
        steaming = want
        if want { _ = SetTimer(hwnd, Self.steamTimer, 80, nil) } else { _ = KillTimer(hwnd, Self.steamTimer) }
    }

    /// Windows' own "Animation effects" setting, which turns off motion like this.
    var animatesSidebars: Bool {
        var on: WindowsBool = true
        _ = SystemParametersInfoW(UINT(0x1042), 0, &on, 0)
        return on.boolValue && IsWindowVisible(hwnd)
    }

    /// While the left sidebar slides: the terminals keep their size (in rows and columns, and what runs in them is told
    /// nothing) until it ends, drawn from their moving edge, cut off at their right edge, which stays put. One resize at the
    /// end, rather than a redraw for every column on the way (Mac's TerminalView.holdingPTYSize).
    private var holdsSize = false
    /// Each shown chat's width when the slide started: it's laid out again once, at the end, not at every frame.
    private var heldChatWidths: [UInt: Float] = [:]

    private func slideLeft() {
        let target: Float = left.isVisible ? 1 : 0
        guard animatesSidebars, left.shown != target else {
            endSlide(at: target)
            return
        }
        if !holdsSize {
            heldChatWidths = [:]
            for pane in visiblePanes where pane.chat.shown { heldChatWidths[pane.id] = area(for: pane).width }
        }
        holdsSize = true
        slideFrom = left.shown
        slideStart = Date()
        _ = SetTimer(hwnd, Self.slideTimer, 10, nil)
    }

    /// One frame: a critically damped spring, as on the Mac, which sets off gently and settles without overshooting.
    private func slideStep() {
        let target: Float = left.isVisible ? 1 : 0
        let t = Float(Date().timeIntervalSince(slideStart)), w: Float = 20
        guard t < 0.4 else { return endSlide(at: target) }
        left.shown = slideFrom + (target - slideFrom) * (1 - (1 + w * t) * exp(-w * t))
        canvas.terminalArea = terminalArea
        invalidate()
    }

    /// The left sidebar where it's going, at once (a slide under way ends there), and everything sized for it.
    private func endSlide(at target: Float) {
        KillTimer(hwnd, Self.slideTimer)
        left.shown = target
        holdsSize = false
        heldChatWidths = [:]
        layoutChanged()
    }

    // MARK: - An extension's page that wants no sidebar

    /// The page whose wish the left sidebar last followed, and whether the user showed the sidebar over it (Ctrl+B or its
    /// button), which keeps it showing there until they leave the page.
    private weak var sidebarPage: WebPagesPanel?
    private var sidebarShownOverPage = false

    /// Does what the extension page showing wants of the left sidebar, as on the Mac (Tabs.swift followExtensionPage):
    /// Web Pages wants none, so in a tab of its own (its terminal tucked away) that you opened, the sidebar steps aside
    /// while the page shows; in a tab that shows its terminal or chat too, or one an agent opened, it stays. Leaving the
    /// page puts it back as the user has it. Called with every redraw asked for, so whatever changed what shows (a tab
    /// or sub-tab picked, a page opened, moved or closed, the terminal shown) is followed; it does nothing unless that
    /// changed.
    private func followExtensionPage() {
        guard panes.indices.contains(activeIndex) else { return }
        let tab = activePane.column == 0 || !isSplit ? activePane : leftActivePane
        let page = tab.editors.indices.contains(tab.activeEditor) ? tab.editors[tab.activeEditor].panel as? WebPagesPanel : nil
        if page !== sidebarPage {
            sidebarPage = page
            sidebarShownOverPage = false
        }
        let hides = page != nil && !tab.showsTerminal && ProjectBook.opener(of: tab) == nil
        stepAside(hides && !sidebarShownOverPage)
    }

    /// The left sidebar steps aside, or comes back, as the tab changes around it: simply there or not, with no slide (and
    /// no laying out a chat at every width on the way), while the tabs, which start at its edge, slide to their new place.
    private func stepAside(_ on: Bool) {
        guard left.stepsAside != on else { return }
        let from = tabBarLayout.leftWidth
        left.stepsAside = on
        if on && left.isFocused { focusTerminal() }
        if animatesSidebars, from != settledLayout.leftWidth {
            stripSlide = StripSlide(from: from)
            _ = SetTimer(hwnd, Self.stripTimer, 10, nil)
        }
        endSlide(at: left.isVisible ? 1 : 0)
        if left.isVisible {
            if let stays = left.stays { left.tree.setRoot(stays) } else { followTerminalFolder() }
        }
    }

    /// The tabs sliding from where they started (the left sidebar's edge) to where they start now, over a fifth of a
    /// second, eased out, as the Mac's slideStripMove.
    private struct StripSlide {
        let from: Float
        let start = Date()
        static let duration: Double = 0.2
        var progress: Float { Float(min(Date().timeIntervalSince(start) / Self.duration, 1)) }
        func width(to: Float) -> Float { from + (to - from) * (1 - pow(1 - progress, 3)) }
    }
    private var stripSlide: StripSlide?
    private static let stripTimer: UINT_PTR = 44

    private func stripStep() {
        if let s = stripSlide, s.progress >= 1 {
            stripSlide = nil
            KillTimer(hwnd, Self.stripTimer)
        }
        invalidate()
    }

    // MARK: - Tabs an agent lit (highlight_tab)

    /// Redraws while a newly lit tab beats (its first few seconds), and only then.
    private static let attentionTimer: UINT_PTR = 45

    /// A tab's highlight came or went (TabLights): the tab bar and the Agents side show it.
    func attentionChanged(_ pane: TerminalPane) {
        if pane.attention?.pulse(at: Date()) != nil { _ = SetTimer(hwnd, Self.attentionTimer, 33, nil) }
        invalidate()
    }

    private func attentionStep() {
        let now = Date()
        // Once more at rest, then no more.
        if !panes.contains(where: { $0.attention?.pulse(at: now) != nil }) { KillTimer(hwnd, Self.attentionTimer) }
        invalidate()
    }

    /// What the tab bar shows of the highlights, for tests: each lit tab's index.
    var litTabsForTest: [Int] { panes.indices.filter { panes[$0].attention != nil } }

    /// For tests: whether the left sidebar has stepped aside for a page, and whether the tabs are sliding.
    var sidebarStepsAsideForTest: Bool { left.stepsAside }
    var tabStripSlidingForTest: Bool { stripSlide != nil }
    var holdsSizeForTest: Bool { holdsSize }

    private func sizeWindow(toCols cols: Int, rows: Int) {
        let m = canvas.metrics, bars = WindowLayout(width: 0, height: 0, scale: scale, tabCount: 0)
        // The window grows or shrinks by what the active tab's terminal needs (its card's margins and inset, the
        // sidebars, whatever the layout puts round it, all stay as they are), with half a cell to spare so the
        // rounding down to whole cells lands on `cols` and `rows`.
        let need = (w: Float(cols) * m.cellWidth + canvas.padding * 2 + m.cellWidth / 2,
                    h: Float(rows) * m.cellHeight + canvas.padding * 2 + m.cellHeight / 2)
        var client: (w: Float, h: Float)
        if !panes.isEmpty, clientWidth > 0 {
            let now = area(for: activePane)
            client = (Float(clientWidth) - now.width + need.w, Float(clientHeight) - now.height + need.h)
        } else {
            let sides = (left.isVisible ? sidebarWidth(left) : 0) + (rightIsShowing ? sidebarWidth(right) : 0)
            client = (need.w + 5 + sides, need.h + bars.tabBarHeight + bars.statusBarHeight)
        }
        var rect = RECT(left: 0, top: 0, right: LONG(client.w.rounded()), bottom: LONG(client.h.rounded()))
        _ = AdjustWindowRectExForDpi(&rect, Win.WS_OVERLAPPEDWINDOW, false, 0, GetDpiForWindow(hwnd))
        // The frame's top edge isn't added to the client area's height here: the title bar it stands for is gone.
        SetWindowPos(hwnd, nil, 0, 0, rect.right - rect.left, rect.bottom, Win.SWP_NOMOVE | Win.SWP_NOZORDER | Win.SWP_NOACTIVATE)
    }

    // MARK: - Tabs

    /// A new tab: at `index`, or at the end of `column` (the active tab's column unless given). `select`: false leaves the
    /// tab showing as it was (a project's worker, starting beside it); `group`, `paneID` and `environment` are a project's.
    @discardableResult
    private func addPane(at index: Int? = nil, cwd: String? = nil, restoring text: String? = nil, place: SidebarPlace? = nil, column: Int? = nil,
                         shell: ShellOption? = nil, history: String? = nil, group: TabGroup? = nil, select: Bool = true, paneID: String? = nil,
                         environment: [String: String] = [:]) -> Bool {
        let wasSplit = isSplit
        let col = column ?? index.flatMap { i in panes.indices.contains(i - 1) ? panes[i - 1].column : nil } ?? (panes.isEmpty ? 0 : activePane.column)
        let grid = clientWidth > 0 ? self.grid(for: col == 1 ? settledLayout.rightTerminal : settledLayout.terminal) : (cols: 110, rows: 32)
        // A shell asked for, else the default as Settings has it now (a window started with its own command keeps that).
        let line = shell.map(Shells.commandLine) ?? (usesDefaultShell ? AppSettings.shared.shellCommandLine : commandLine)
        guard let pane = TerminalPane(host: self, commandLine: line, cols: grid.cols, rows: grid.rows, cwd: cwd, restoring: text, history: history,
                                      paneID: paneID, environment: environment) else { return false }
        pane.group = group
        pane.shell = shell ?? Shells.identify(line)
        pane.column = col
        pane.showFindScopeMenu = { [weak self] items, r in
            guard let self else { return }
            self.openMenu(items, x: r.x, y: r.maxY + 4 * self.scale, above: false)
        }
        pane.showChatMenu = { [weak self] items, r, above in
            guard let self else { return }
            self.openMenu(items, x: r.x, y: above ? r.y - 4 * self.scale : r.maxY + 4 * self.scale, above: above, minWidth: 160 * self.scale)
        }
        pane.pickFilesForChat = { [weak self] in self?.pickOneFile(title: "Attach a File").map { [$0] } }
        pane.onRemoteChange = { [weak self, weak pane] in
            guard let self, let pane, self.visiblePanes.contains(where: { $0 === pane }) else { return }
            if pane === self.leftActivePane { self.left.followed = nil }
            if pane === self.rightActivePane { self.right.followed = nil }
            self.followTerminalFolder()
            self.invalidate()
        }
        let showing = panes.indices.contains(activeIndex) ? panes[activeIndex] : nil
        if select { showing?.setFocused(false) }
        pane.sidebarPlace = place
        let end = (panes.lastIndex { $0.column == col }).map { $0 + 1 } ?? panes.count
        panes.insert(pane, at: min(index ?? end, panes.count))
        if !select, let showing, let k = panes.firstIndex(where: { $0 === showing }) { activeIndex = k }
        normalizeColumns()
        if isSplit != wasSplit { layoutChanged() }
        if select || showing == nil { activate(panes.firstIndex { $0 === pane } ?? 0) } else { settleTabScroll(showingActive: false); invalidate() }
        return true
    }

    /// What's needed to bring a closed tab back, most recent last.
    private struct ClosedTab {
        let index: Int, folder: String?, text: String
        let place: SidebarPlace?
        let column: Int
    }
    private var closedTabs: [ClosedTab] = []

    /// The last tab closed, in its place and folder, with what it showed in its scrollback.
    func reopenClosedTab() {
        guard let closed = closedTabs.popLast() else { return }
        let column = isSplit ? closed.column : 0
        let range = panes.indices.filter { panes[$0].column == column }
        let at = min(max(closed.index, range.first ?? 0), (range.last ?? panes.count - 1) + 1)
        addPane(at: at, cwd: closed.folder, restoring: closed.text, place: closed.place, column: column)
    }

    /// In the current tab's folder, unless Settings says the home folder; in the active tab's column, or `column`; in the
    /// default shell, or `shell`.
    func newTab(column: Int? = nil, shell: ShellOption? = nil) {
        let from = column.flatMap { $0 == 1 ? rightActivePane : leftActivePane } ?? (panes.isEmpty ? nil : activePane)
        let here = AppSettings.shared.newTabFolder == "current" ? from?.terminal.cwd : nil
        addPane(cwd: here, column: column, shell: shell)
    }

    // MARK: - Shells

    /// The window was started with the default shell, so new tabs follow Settings when it changes.
    private lazy var usesDefaultShell = commandLine == AppSettings.shared.shellCommandLine

    /// Every shell here, each opening a new tab with it; the default one checked. Then changing the default.
    private func shellItems(newTabIn column: Int?) -> [MenuItem] {
        let fallback = Shells.defaultShell
        var items = Shells.available.map { shell in
            MenuItem(title: shell.name, isChecked: shell == fallback, shortcut: shell == fallback ? "Default" : "") { [weak self] in
                self?.newTab(column: column, shell: shell)
            }
        }
        items.append(.separator)
        items.append(MenuItem(title: "Change Default Shell\u{2026}") { [weak self] in self?.showDefaultShellMenu() })
        return items
    }

    /// Right-click on +: a new tab with any shell here.
    private func showNewTabShells(column: Int) {
        let r = layout.newTab(column: column)
        openMenu([MenuItem(title: "New Tab With", isEnabled: false)] + shellItems(newTabIn: column), x: r.x, y: r.maxY + 4 * scale, above: false)
    }

    /// The status bar's shell button: what this tab runs, switching it to another, a new tab with one, and the default.
    /// A click on Keep Awake's cup: while it's on, a menu to add or take off an hour, or end it; while it's off, it starts,
    /// for as long as Settings says.
    private func showKeepAwakeMenu() {
        var items: [MenuItem]
        if let left = KeepAwake.secondsLeft {
            var header = MenuItem(title: "Caffeinated \u{00B7} \(KeepAwake.shortDuration(left)) left", isEnabled: false)
            header.isHeader = true
            items = [header,
                     MenuItem(title: "Add 1 Hour") { KeepAwake.extend(by: 3600) },
                     MenuItem(title: "Subtract 1 Hour", isEnabled: left > 3600) { KeepAwake.extend(by: -3600) },
                     .separator,
                     MenuItem(title: "End Caffeinate", shortcut: "Ctrl+Shift+A") { KeepAwake.stop() }]
        } else {
            // Off, there's only one thing to do: a click starts it, for as long as Settings says.
            KeepAwake.start(seconds: AppSettings.shared.keepAwakeSeconds)
            return
        }
        let b = layout.keepAwakeButton
        openMenu(items, x: b.x, y: b.y - 4 * scale, above: true)
    }

    private func showShellMenu() {
        guard !panes.isEmpty else { return }
        let pane = activePane, current = pane.shell
        var items = [MenuItem(title: "This tab: " + (current?.name ?? "another program"), isEnabled: false), .separator,
                     MenuItem(title: "Switch This Tab To", isEnabled: false)]
        for shell in Shells.available where shell != current {
            items.append(MenuItem(title: "    " + shell.name) { [weak self, weak pane] in
                if let self, let pane { self.switchShell(of: pane, to: shell) }
            })
        }
        items += [.separator, MenuItem(title: "New Tab With", isEnabled: false)]
        items += shellItems(newTabIn: pane.column).map { item in
            var item = item
            if !item.isSeparator && item.title != "Change Default Shell\u{2026}" { item.title = "    " + item.title }
            return item
        }
        let b = layout.shellButton
        openMenu(items, x: b.x, y: b.y - 4 * scale, above: true)
    }

    /// Which shell new tabs start with: kept in Settings › Preferences › Shell.
    private func showDefaultShellMenu() {
        let fallback = Shells.defaultShell
        let items = Shells.available.map { shell in
            MenuItem(title: shell.name, isChecked: shell == fallback) { AppSettings.shared.set("shell", Shells.setting(for: shell)) }
        }
        let b = layout.shellButton
        openMenu([MenuItem(title: "Default Shell", isEnabled: false)] + items, x: b.x, y: b.y - 4 * scale, above: true)
    }

    /// A tab started again in another shell, in the same place and folder; the old one closes (Reopen Closed Tab brings it
    /// back). Something running there is asked about first.
    func switchShell(of pane: TerminalPane, to shell: ShellOption) {
        guard let i = panes.firstIndex(where: { $0 === pane }) else { return }
        let replace = { [weak self, weak pane] in
            guard let self, let pane, let i = self.panes.firstIndex(where: { $0 === pane }) else { return }
            let group = pane.group, title = pane.customTitle
            let folder = pane.sshArguments == nil ? pane.terminal.cwd : nil
            guard self.addPane(at: i, cwd: folder, column: pane.column, shell: shell) else { return }
            self.activePane.group = group
            self.activePane.customTitle = title
            if let old = self.panes.firstIndex(where: { $0 === pane }) { self.closeTab(old) }
            self.invalidate()
        }
        if panes[i].atPrompt || panes[i].terminal.currentBlock == nil { return replace() }
        ask(DialogModel(title: "Switch this tab to \(shell.name)?",
                        message: "Something is still running in it, and switching stops it. Reopen Closed Tab brings back what it showed.",
                        primary: "Switch", run: replace))
    }

    func selectTab(_ i: Int) {
        guard panes.indices.contains(i), i != activeIndex else { return }
        activate(i)
    }

    /// The next tab (or the one before) of the column with the keyboard, passing over those out of sight in a collapsed
    /// group and projects' workers, which Ctrl+` goes to. It stays put when there's no other.
    private func stepTab(_ d: Int) {
        guard !panes.isEmpty else { return }
        let hidden = hiddenTabs
        let stops = panes.indices.filter { i in
            i == activeIndex || (panes[i].column == activePane.column && !hidden.contains(i) && ProjectBook.worker(panes[i]) == nil)
        }
        guard let at = stops.firstIndex(of: activeIndex) else { return }
        selectTab(stops[(at + d + stops.count) % stops.count])
    }

    /// The `n`th tab of the column with the keyboard (Ctrl+1 to 9).
    private func selectTab(inColumn n: Int) {
        let range = panes.indices.filter { panes[$0].column == activePane.column }
        if range.indices.contains(n) { selectTab(range[n]) }
    }

    private func activate(_ i: Int) {
        let previous = panes.indices.contains(activeIndex) ? panes[activeIndex] : nil
        let tucked = Set(hiddenTabs.map { panes[$0].id })
        previous?.setFocused(false)
        // Going to the other column leaves the one before as that column's active tab.
        if let previous, previous !== panes[i], previous.column != panes[i].column, panes.contains(where: { $0 === previous }) {
            otherActiveID = previous.id
        }
        activeIndex = i
        // Gone to: what an agent asked the user to look at there is seen.
        panes[i].attention = nil
        // Gone into, a tab brings its collapsed group open; a project's stays, the tab showing beside its Lead.
        if let g = panes[i].group, g.collapsed, ProjectBook.project(for: g) == nil { g.collapsed = false }
        moveTucked(from: tucked)
        syncLeftSidebar()
        panes[i].setFocused(isFocused && !sidebarHasFocus && !panes[i].editorFocused)
        // A restored tab's agent or ssh session carries on once it's shown (the other column's too, while split).
        for pane in visiblePanes {
            if let command = pane.resumeOnShow {
                pane.resumeOnShow = nil
                pane.pendingCommand = command
            }
            // A project's Lead: its workers carry on with it, in the background.
            Projects.shown(pane)
        }
        settleTabScroll()
        detailsChanged()
    }

    /// The left sidebar keeps each tab's place (its pin, open folders, where it was): it shows the left column's active
    /// tab's, keeping the one before's.
    private func syncLeftSidebar() {
        guard !panes.isEmpty else { return }
        let owner = leftActivePane
        guard owner !== leftOwner else { return }
        if let old = leftOwner, panes.contains(where: { $0 === old }) { saveSidebarPlace(to: old) }
        restoreSidebarPlace(from: owner)
        leftOwner = owner
    }

    /// Stops the tab's shell. The tab goes when it has ended (see `paneExited`).
    func closeTab(_ i: Int) {
        guard panes.indices.contains(i) else { return }
        let terminal = panes[i].terminal
        if panes[i] === leftOwner { saveSidebarPlace(to: panes[i]) }
        closedTabs.append(ClosedTab(index: i, folder: terminal.cwd, text: terminal.restorableText(maxLines: 5000), place: panes[i].sidebarPlace,
                                    column: panes[i].column))
        if closedTabs.count > 25 { closedTabs.removeFirst() }
        // Its web pages go now, the keyboard back with the window (the tab itself goes once its shell has exited).
        for item in panes[i].editors { (item.panel as? WebPagesPanel)?.closePages() }
        panes[i].terminate()
    }

    private func paneExited(id: UInt) {
        guard let i = panes.firstIndex(where: { $0.id == id }) else { return }
        panes[i].drainOutput()
        Projects.paneClosed(panes[i])
        TabLights.lit[panes[i].id] = nil
        let wasActive = i == activeIndex, column = panes[i].column, wasSplit = isSplit
        let keep = wasActive ? nil : activePane
        let other = otherActivePane
        panes.remove(at: i)
        guard !panes.isEmpty else {
            PostMessageW(hwnd, Win.WM_CLOSE, 0, 0)
            return
        }
        if let keep, let k = panes.firstIndex(where: { $0 === keep }) {
            activeIndex = k
            normalizeColumns()
        } else {
            // The tab that took its place in the same column, or the one before it; with that column empty, the other's.
            let same = panes.indices.filter { panes[$0].column == column }
            let next = same.first { $0 >= i } ?? same.last ?? other.flatMap { o in panes.firstIndex { $0 === o } } ?? 0
            activeIndex = next
            normalizeColumns()
            panes[activeIndex].setFocused(isFocused && !sidebarHasFocus)
            syncLeftSidebar()
        }
        if isSplit != wasSplit { layoutChanged() }
        syncLeftSidebar()
        hovered = nil
        settleTabScroll()
        detailsChanged()
    }

    /// A tab's title or folder has changed.
    func paneDetailsChanged(_ pane: TerminalPane) {
        // Another folder may be another repository, or none.
        if visiblePanes.contains(where: { $0 === pane }) { refreshGit(pane) }
        detailsChanged()
    }

    private func detailsChanged() {
        ProjectPlaces.mayHaveChanged()
        settlePicks()
        followTerminalFolder()
        if !panes.isEmpty {
            _ = wide(activePane.tabTitle + " — Solanum").withUnsafeBufferPointer { SetWindowTextW(hwnd, $0.baseAddress) }
        }
        invalidate()
    }

    /// What a pane shows has changed. Only the one on screen needs drawing.
    func paneChanged(_ pane: TerminalPane) {
        guard panes.indices.contains(activeIndex), visiblePanes.contains(where: { $0 === pane }) else { return }
        terminalChanged(pane)
        // Posted messages outrank painting, so a program printing nonstop would otherwise never be seen.
        if Date().timeIntervalSince(lastDrawn) > 1.0 / 30 { UpdateWindow(hwnd) }
    }

    /// A program printed in a pane. Once it's printed nonstop for a moment, it's drawn about 60 times a second at most, the
    /// last of it when that's up: each frame waits for the one before it to be shown, and the program for the window. A
    /// short burst (a prompt, a redraw), a full-screen program and what answers a key, a click or a paste are drawn at once.
    func panePrinted(_ pane: TerminalPane) {
        let now = Date()
        if now.timeIntervalSince(lastPrinted) > 0.05 { printingSince = now }
        lastPrinted = now
        guard now.timeIntervalSince(printingSince) > 0.1, now.timeIntervalSince(lastDrawn) < 1.0 / 60, now.timeIntervalSince(lastInput) > 0.3,
              !pane.terminal.usingAlt else { return paneChanged(pane) }
        guard visiblePanes.contains(where: { $0 === pane }) else { return }
        if printedDue.isEmpty { _ = SetTimer(hwnd, Self.printedTimer, 16, nil) }
        printedDue.insert(pane.id)
    }
    /// Panes whose output waits for the next frame, by their tabs' ids; since when output's come nonstop, and the last of
    /// it; and when a key or button last went down.
    private var printedDue: Set<UInt> = []
    private var printingSince = Date.distantPast, lastPrinted = Date.distantPast, lastInput = Date.distantPast
    private static let printedTimer: UINT_PTR = 24

    private func invalidate() {
        followExtensionPage()
        wholeDue = true
        InvalidateRect(hwnd, nil, false)
    }

    // MARK: - Frames of only what changed

    /// Whether the next frame draws the whole window (`invalidate`), or only terminals that changed (by their tabs' ids,
    /// see `terminalChanged`) or the status bar.
    private var wholeDue = true
    private var terminalsDue: Set<UInt> = []

    /// What tabs show outside their terminals, some of which output can change without the window being told (a command
    /// starting puts a dot on its tab): when it isn't what the last whole frame showed, the next is a whole one.
    private struct Outside: Equatable {
        struct Tab: Equatable {
            let id: UInt, title: String, running: Bool?, agent: AgentInfo?, status: AgentStatus?, folder: String?, host: String?
        }
        let tabs: [Tab], colors: ThemeColors
    }

    /// The last whole frame, which those of only part of the window are drawn over.
    private struct WholeFrame {
        let at: Date, outside: Outside
        /// Something was over the terminals (see `terminalsCovered`).
        let covered: Bool
        /// Each terminal's card, by its tab's id.
        let cards: [UInt: UIRect]
        /// What each frosted card took its blur from.
        let frosted: [UIRect]
    }
    private var lastWhole: WholeFrame?
    /// Frames of only part go over the last whole one for this long at most: anything that counted on being drawn along
    /// with the rest still is, soon enough.
    private static let wholeEvery: TimeInterval = 2

    private var outside: Outside {
        Outside(tabs: panes.map { p in
            Outside.Tab(id: p.id, title: p.tabTitle, running: tabDot(p), agent: p.agentShown, status: p.shownStatus,
                        folder: p.sshArguments != nil ? p.remoteTerminalFolder : p.terminal.cwd, host: p.sshHost)
        }, colors: TerminalPalette.current)
    }

    /// A terminal's dot on its tab: a command running (true), the last one failed (false), or none.
    private func tabDot(_ pane: TerminalPane) -> Bool? {
        let t = pane.terminal
        if let b = t.currentBlock, b.state == .running, !b.command.isEmpty { return true }
        return t.blocks.last(where: { $0.state == .finished })?.failed == true ? false : nil
    }

    /// What a terminal (or the chat in its place) showing draws is all inside its card: the card, or nil when it isn't
    /// showing, or is so narrow that what's over it may not fit.
    private func terminalCard(_ pane: TerminalPane) -> UIRect? {
        let split = editorSplit(for: pane), l = layout
        guard split.showsTerminal || pane.editors.isEmpty else { return nil }
        let (x0, x1) = cardSpan(for: pane), top = split.editor.map { $0.maxY + split.bandHeight } ?? l.tabBarHeight
        let bottom = l.statusBar.y - (3 * scale).rounded()
        guard x1 - x0 >= (pane.pickedCount > 1 ? 480 : 240) * scale, bottom - top >= 80 * scale else { return nil }
        return UIRect(x: x0, y: top, width: x1 - x0, height: bottom - top)
    }

    /// Something's over a terminal, or on its way there, that may go past its card: frames are whole meanwhile.
    private var terminalsCovered: Bool {
        if !notices.isEmpty || reading != nil || (showsEdgeStrip && edgeStrip.showsNews) { return true }
        if agentsPill.expanded || agentsPill.isAnimating || promptPanel.expanded || promptPanel.isAnimating { return true }
        if holdsSize || stripSlide != nil || groupMotion != nil || !tabMotions.isEmpty { return true }
        if tabSplitTarget != nil || editorDropColumn != nil || fileDragPoint != nil || stripPress?.dragging == true { return true }
        if draggingEdge != nil || draggingEditorLine != nil { return true }
        return visiblePanes.contains { $0.showsLargePicture || ($0.chat.shown && ($0.chat.listRect != nil || $0.chat.preview != nil)) }
    }

    /// Something inside a terminal showing has changed (what it printed, its cursor, what's selected): only its card is
    /// drawn again, if nothing else has changed.
    private func terminalChanged(_ pane: TerminalPane) {
        followExtensionPage()
        guard !wholeDue, let card = lastWhole?.cards[pane.id] else { return invalidate() }
        terminalsDue.insert(pane.id)
        var rect = RECT(left: LONG(card.x), top: LONG(card.y), right: LONG(card.maxX), bottom: LONG(card.maxY))
        InvalidateRect(hwnd, &rect, false)
    }

    /// The visible terminal whose card has all of `r` in it.
    private func terminal(holding r: UIRect) -> TerminalPane? {
        visiblePanes.first { p in
            lastWhole?.cards[p.id].map { r.x >= $0.x && r.maxX <= $0.maxX && r.y >= $0.y && r.maxY <= $0.maxY } ?? false
        }
    }

    /// The parts of the window the frame due has to draw, when the rest is as the last frame left it; nil for a whole one.
    private func partsDue(_ dirty: RECT) -> [UIRect]? {
        guard !wholeDue, menu == nil, dialog == nil, palette == nil, sheet == nil, dragGhost == nil, tabPress?.dragging != true,
              !themeHovered, hovered != .keepAwake else { return nil }
        let bar = layout.statusBar
        // Only the status bar changed (a GIF's frame, the steam): only it is drawn again, over the last frame, rather
        // than every terminal and sidebar 20 times a second.
        let foot = UIRect(x: 0, y: bar.y, width: Float(clientWidth), height: Float(clientHeight) - bar.y)
        guard !terminalsDue.isEmpty else { return Float(dirty.top) >= bar.y ? [foot] : nil }
        guard let last = lastWhole, Date().timeIntervalSince(last.at) < Self.wholeEvery, !last.covered, !terminalsCovered else { return nil }
        var parts = terminalsDue.compactMap { last.cards[$0] }
        guard parts.count == terminalsDue.count, outside == last.outside else { return nil }
        if Float(dirty.bottom) > bar.y { parts.append(foot) }
        parts = Self.grown(parts, over: last.frosted)
        // Asked for by something else (the system, another part of Solanum): whole, unless it's in those anyway.
        guard let all = parts.dropFirst().reduce(parts.first, { $0?.union($1) }), Float(dirty.left) >= all.x, Float(dirty.top) >= all.y,
              Float(dirty.right) <= all.maxX, Float(dirty.bottom) <= all.maxY else { return nil }
        // On whole pixels, or their edges would be drawn over what's already there.
        return parts.allSatisfy { [$0.x, $0.y, $0.width, $0.height].allSatisfy { $0 == $0.rounded() } } ? parts : nil
    }

    /// `parts`, each grown to take in all that a frosted card in it blurs (so that's drawn before the card, as in a whole
    /// frame), and those that overlap made one.
    private static func grown(_ parts: [UIRect], over frosted: [UIRect]) -> [UIRect] {
        var out = parts, again = true
        while again {
            again = false
            for i in out.indices {
                for f in frosted where out[i].meets(f) && out[i].union(f) != out[i] {
                    out[i] = out[i].union(f)
                    again = true
                }
            }
            merging: for i in out.indices {
                for j in out.indices where j > i && out[i].meets(out[j]) {
                    let other = out.remove(at: j)
                    out[i] = out[i].union(other)
                    again = true
                    break merging
                }
            }
        }
        return out
    }

    /// Keeps the tabs' scroll in range and, unless the person's own scrolling is what moved them, the active tab in view.
    private func settleTabScroll(showingActive: Bool = true) {
        tabScroll = min(max(tabScroll, 0), layout.maxTabScroll(column: 0))
        rightTabScroll = min(max(rightTabScroll, 0), layout.maxTabScroll(column: 1))
        guard showingActive else { return }
        for pane in visiblePanes {
            guard let i = panes.firstIndex(where: { $0 === pane }) else { continue }
            let l = layout, to = l.scroll(showing: i)
            if l.column(ofTab: i) == 0 { tabScroll = to } else { rightTabScroll = to }
        }
    }

    /// Scrolls a column's strip of tabs (the left one's, or the only one).
    private func scrollTabs(by delta: Float, column: Int = 0) {
        if column == 1 { rightTabScroll += delta } else { tabScroll += delta }
        settleTabScroll(showingActive: false)
        invalidate()
    }

    // MARK: - Drawing

    private func chrome(on target: Canvas, layout: WindowLayout) -> WindowChrome {
        // Something from elsewhere held over a strip (the other column's tab, a sub-tab, a file): the tabs part where it
        // would land and it shows there as the tab it'll be, as on the Mac. Where it lands is worked out without the
        // gap, so it doesn't move from under the pointer.
        var layout = layout
        let gapSpot = tabStripTarget ?? fileDragPoint.flatMap { tabBarSpot(atX: $0.x, y: $0.y) }
        if let gapSpot, dragGhost != nil { layout.dropGap = gapSpot }
        var chrome = WindowChrome(canvas: target, layout: layout, tabs: panes.map(\.tabTitle), activeTab: activeIndex)
        if layout.dropGap != nil, let g = dragGhost { chrome.dropGhost = (g.title, g.glyph) }
        chrome.tabIcons = panes.map { p -> TabIcon in
            if let agent = p.agentShown { return .agent(agent) }
            if !p.showsTerminal, p.editors.indices.contains(p.activeEditor), let ext = p.editors[p.activeEditor].extensionIcon { return .extensionIcon(ext) }
            if !p.showsTerminal, p.editors.indices.contains(p.activeEditor) {
                return .file(p.editors[p.activeEditor].glyph, name: p.editors[p.activeEditor].fileName)
            }
            return tabDot(p).map { .dot(running: $0) } ?? .prompt
        }
        // Each agent's dot in the state it shows everywhere (a stopped one still waiting on something: working).
        chrome.tabStatuses = panes.map(\.shownStatus)
        // Tabs an agent asks the user to look at (highlight_tab).
        if !TabLights.lit.isEmpty {
            let now = Date()
            for (i, p) in panes.enumerated() { if let a = p.attention { chrome.lit[i] = Float(a.pulse(at: now) ?? 0) } }
        }
        chrome.hovered = hovered
        chrome.pressed = pressed
        chrome.shell = panes.isEmpty ? nil : activePane.shell
        chrome.maximized = IsZoomed(hwnd)
        chrome.focused = isFocused
        // Over ssh, the host's folder, when it's known. While split, each column's half has its own.
        func folder(_ p: TerminalPane) -> String? { p.sshArguments != nil ? p.remoteTerminalFolder : p.terminal.cwd }
        func home(_ p: TerminalPane) -> String? { p.sshArguments != nil ? p.remote?.home : ProcessInfo.userFolder }
        if !panes.isEmpty {
            let l = leftActivePane
            chrome.folder = l.pickedFolder ?? folder(l)
            chrome.home = home(l)
            chrome.sshHost = l.sshHost
            if let r = rightActivePane {
                chrome.rightFolder = r.pickedFolder ?? folder(r)
                chrome.rightHome = home(r)
                chrome.rightSSHHost = r.sshHost
            }
            chrome.otherActiveTab = otherActivePane.flatMap { o in panes.firstIndex { $0 === o } }
            chrome.git = gitBadge(l)
            if let r = rightActivePane { chrome.rightGit = gitBadge(r) }
            chrome.hoveredGit = hoveredGit
        }
        chrome.hoveredCrumb = hoveredCrumb
        for (first, group) in groupStarts() {
            let members = panes.indices.filter { panes[$0].group === group && panes[$0].column == panes[first].column }
            chrome.chips[first] = (group.chipLabel(count: members.count), group.color.rgb, members.last ?? first, group.collapsed)
        }
        chrome.picked = Set(panes.indices.filter { pickedTabs.contains(panes[$0].id) })
        if let naming {
            switch naming.target {
            case .tab(let id): if let i = panes.firstIndex(where: { $0.id == id }) { chrome.editingTab = (i, naming.field) }
            case .group(let g):
                if let first = panes.firstIndex(where: { $0.group === g }) { chrome.editingChip = (first, naming.field, naming.placeholder) }
            case .sidebarTab: break
            }
        }
        chrome.themeName = AppSettings.shared.themeName.uppercased()
        chrome.keepAwakeLeft = KeepAwake.secondsLeft.map(KeepAwake.shortDuration)
        chrome.steamTime = steaming ? Date().timeIntervalSinceReferenceDate : nil
        // As on the Mac: a planet theme's planet, Solanum Default's flower, and nothing for the rest. The Quantum Moon
        // may have wandered off (see QuantumMoon), leaving its name.
        // Or one picked in Edit Theme, a picture of your own included (see ThemeIcon).
        var icon = AppSettings.shared.themeIcon ? ThemeIcon.of(AppSettings.shared.theme) : nil
        if QuantumMoon.active && !QuantumMoon.at(.home), case .planet(.quantumMoon)? = icon { icon = nil }
        chrome.themeIcon = icon
        chrome.themeTitle = AppSettings.shared.themeName
        chrome.iconTime = Date().timeIntervalSinceReferenceDate
        // A GIF plays: the window redraws as its frames come, while it's shown.
        if icon?.isAnimated == true, IsIconic(hwnd) == false, !iconTimerRunning {
            iconTimerRunning = true
            _ = SetTimer(hwnd, Self.iconTimer, 50, nil)
        } else if icon?.isAnimated != true, iconTimerRunning {
            iconTimerRunning = false
            KillTimer(hwnd, Self.iconTimer)
        }
        chrome.moonInCorner = QuantumMoon.at(.flower)
        chrome.moonByFolders = QuantumMoon.at(.folders)
        chrome.moonHovered = moonHovered
        chrome.themeHovered = themeHovered
        chrome.extensionsHovered = extensionsHovered
        // The Extensions button and the pinned sites' icons: on the edge strip instead while it shows.
        chrome.showsExtensionsButton = !showsEdgeStrip
        chrome.siteTiles = showsEdgeStrip ? [] : ExtensionTiles.list()
        chrome.tileHovered = tileHovered
        if let press = tabPress, press.dragging {
            chrome.draggedTab = press.index
            chrome.draggedX = draggedX
        }
        chrome.dropMarker = tabDropMarker
        if let p = fileDragPoint, let spot = tabBarSpot(atX: p.x, y: p.y) {
            chrome.dropMarker = tabBarMarker(spot)
            chrome.dropMarkerColumn = spot.column
        }
        if let spot = tabStripTarget {
            chrome.dropMarker = tabBarMarker(spot)
            chrome.dropMarkerColumn = spot.column
        }
        // The parted tabs show where it goes; no bar as well. (A group's color still gets its bar.)
        if chrome.dropGhost != nil, chrome.dropMarker?.color == TerminalPalette.accent { chrome.dropMarker = nil }
        // A tab lifted out of its strip, following the pointer, leaves its place empty.
        chrome.draggedTabLifted = tabPress?.dragging == true && dragGhost != nil
        if let g = tabDropChip { chrome.dropChip = panes.firstIndex { $0.group === g } }
        if let id = sendTargetPane { chrome.sendTarget = panes.firstIndex { $0.id == id } }
        if let shape = chipDragShape {
            chrome.liftedGroup = shape.lifted
            chrome.dropMarker = shape.marker
        }
        return chrome
    }

    /// When the cursor last showed fresh: typing or clicking restarts its blink, as in other terminals.
    private var blinkStart = Date()
    private var cursorShown = true
    /// For tests: how often a field's caret has come or gone.
    private(set) var caretBlinks = 0

    func restartBlink() {
        blinkStart = Date()
        if !cursorShown { cursorShown = true; cursorBlinked() }
        if !CaretBlink.shown { CaretBlink.shown = true; caretBlinks += 1; caretBlinked() }
    }

    private func updateBlink() {
        let phase = Int(Date().timeIntervalSince(blinkStart) / 0.53) % 2 == 0
        let blinking = AppSettings.shared.cursorBlink && isFocused && palette == nil && sheet == nil && !sidebarHasFocus
        let shown = !blinking || phase
        if shown != cursorShown {
            cursorShown = shown
            cursorBlinked()
        }
        // A field's caret (the palette's, a find bar's, a name being typed) blinks whenever the window has the keyboard.
        let fieldShown = !(AppSettings.shared.cursorBlink && isFocused) || phase
        if fieldShown != CaretBlink.shown {
            CaretBlink.shown = fieldShown
            caretBlinks += 1
            caretBlinked()
        }
    }

    /// The focused terminal's cursor came or went (or the caret of the file open over it).
    private func cursorBlinked() {
        guard !panes.isEmpty, !activePane.editorFocused else { return invalidate() }
        terminalChanged(activePane)
    }

    /// The caret of whichever field has the keyboard came or went: one in a terminal (its find bar, the chat's box), one
    /// anywhere else, or none.
    private func caretBlinked() {
        guard !panes.isEmpty, palette == nil, sheet == nil, menu == nil, dialog == nil else { return invalidate() }
        if activePane.chat.shown { terminalChanged(activePane) }
        for r in CaretBlink.fields(on: canvas) {
            guard let pane = terminal(holding: r) else { return invalidate() }
            terminalChanged(pane)
        }
    }

    /// For tests: in front, with the keyboard.
    func focusForTest() {
        SetForegroundWindow(hwnd)
        SetFocus(hwnd)
    }

    /// For tests: the cursor (and the caret) the other way, as its blink would have it.
    func blinkForTest() {
        cursorShown.toggle()
        cursorBlinked()
        CaretBlink.shown.toggle()
        caretBlinked()
    }

    private var cursorStyleCode: Int {
        switch AppSettings.shared.cursorStyle {
        case "block": return 2
        case "underline": return 4
        default: return 6
        }
    }

    private func paint() {
        var ps = PAINTSTRUCT()
        _ = BeginPaint(hwnd, &ps)
        defer { EndPaint(hwnd, &ps) }
        guard !panes.isEmpty else { return }
        // (What was printed and waits for its frame may as well have this one.)
        if !wholeDue, !terminalsDue.isEmpty, !printedDue.isEmpty, printedDue.isSubset(of: terminalsDue) { printedDue = [] }
        if wholeDue { printedDue = [] }
        let parts = partsDue(ps.rcPaint), terminals = !terminalsDue.isEmpty
        wholeDue = false
        terminalsDue = []
        let begun = parts?.first.map { sol_canvas_begin_part(canvas.raw, TerminalPalette.background, $0.x, $0.y, $0.width, $0.height) }
            ?? sol_canvas_begin(canvas.raw, TerminalPalette.background)
        guard begun >= 0 else { wholeDue = true; return }
        WebPagesPanel.paintBegins()
        PromptChangesPanel.frosted = []
        defer {
            updateScrollBarTimer()
            if visiblePanes.contains(where: { $0.picturesGrowing }) { _ = SetTimer(hwnd, Self.picturesTimer, 16, nil) }
            if !spinningChats.isEmpty { _ = SetTimer(hwnd, Self.spinnerTimer, 33, nil) }
        }
        // (A new target has no last frame to draw over: then the whole window, whatever was asked for.)
        let part = begun == 0 ? parts : nil
        if let part {
            for (i, r) in part.enumerated() {
                if i > 0 { sol_canvas_next_part(canvas.raw, TerminalPalette.background, r.x, r.y, r.width, r.height) }
                drawPart(r)
            }
            if terminals { terminalPaints += 1 } else { statusBarPaints += 1 }
        } else {
            drawWhole()
        }
        let ended = FrameTimes.piece("Direct2D's end") { sol_canvas_end(canvas.raw) }
        paints += 1
        lastDrawn = Date()
        // A frame of part that didn't take, or whose frosted cards aren't where they were: the whole window.
        if let part, ended < 0 || (part.contains { r in lastWhole?.frosted.contains { r.meets($0) } == true } && PromptChangesPanel.frosted != lastWhole?.frosted) {
            invalidate()
        } else if ended < 0 {
            wholeDue = true
        }
    }

    /// The whole window, within a frame.
    private func drawWhole() {
        canvas.frameBegins()
        DrawnFields.clear(canvas)
        ScrollBars.clear(canvas)
        func piece(_ name: String, _ draw: () -> Void) { FrameTimes.piece(name, on: canvas, draw) }
        var bars: WindowChrome!
        piece("the bars worked out") { bars = chrome(on: canvas, layout: tabBarLayout) }
        piece("the background") { bars.drawGround() }
        piece("the tab bar") { bars.drawTabBar() }
        piece("the status bar") { bars.drawStatusBar() }
        for pane in visiblePanes { piece("the column") { drawColumn(pane, on: canvas, snapshot: false) } }
        piece("the pills") { drawPromptPanel(on: canvas) }
        piece("the sidebars") { drawSidebars(on: canvas, layout: layout) }
        piece("the cards") { drawCards(on: canvas) }
        piece("the edge strip") { drawEdgeStrip(on: canvas) }
        piece("what's over it all") {
            drawSplitDrop(on: canvas)
            notices.draw(on: canvas, windowWidth: Float(clientWidth), top: layout.tabBarHeight, scale: scale)
            drawPalette(on: canvas)
            drawReading(on: canvas)
            drawDragGhost(on: canvas)
            if menu == nil, sheet == nil, hovered == .keepAwake || themeHovered {
                let bar = chrome(on: canvas, layout: layout)
                bar.drawKeepAwakeTip()
                bar.drawThemeHoverCard()
            }
            if let sheet {
                sheet.draw(on: canvas, width: Float(clientWidth), height: Float(clientHeight), scale: scale)
            }
            if let menu { MenuView(canvas: canvas, menu: menu).draw() }
            if let dialog { DialogView(canvas: canvas, dialog: dialog, width: Float(clientWidth), height: Float(clientHeight), scale: scale).draw() }
            // Web pages are windows of their own over the window: each goes where its page was drawn, or hides.
            placeWebPages(visible: visiblePanes, overlaid: menu != nil || palette != nil || dialog != nil || sheet != nil)
        }
        piece("what it showed noted") {
            var cards: [UInt: UIRect] = [:]
            for pane in visiblePanes { cards[pane.id] = terminalCard(pane) }
            lastWhole = WholeFrame(at: Date(), outside: outside, covered: terminalsCovered, cards: cards, frosted: PromptChangesPanel.frosted)
        }
    }

    /// One part of the window (see `partsDue`), clipped to it: all that's in it, in the order a whole frame draws it.
    /// Fields and scrollbars in the parts not drawn keep where they were.
    private func drawPart(_ r: UIRect) {
        let l = layout
        let tabs = r.meets(UIRect(x: 0, y: 0, width: l.width, height: l.tabBarHeight))
        // (What's in the status bar starts a point above it.)
        let foot = r.meets(UIRect(x: 0, y: l.statusLine.y, width: l.width, height: l.height - l.statusLine.y))
        if tabs || foot {
            let bars = chrome(on: canvas, layout: tabBarLayout)
            bars.drawGround()
            if tabs { bars.drawTabBar() }
            if foot { bars.drawStatusBar() }
        } else {
            sol_canvas_fill_gradient(canvas.raw, 0, 0, l.width, l.height, TerminalPalette.background, TerminalPalette.backgroundBottom)
        }
        for pane in visiblePanes {
            let (x0, x1) = cardSpan(for: pane), column = columnArea(for: pane)
            if r.meets(UIRect(x: x0, y: column.y, width: x1 - x0, height: column.height)) { drawColumn(pane, on: canvas, snapshot: false, part: r) }
        }
        // The pills are frosted cards: none in this part, nothing of them to draw.
        if lastWhole?.frosted.contains(where: { r.meets($0) }) == true { drawPromptPanel(on: canvas) }
        if r.meets(l.leftSidebar) || r.meets(l.rightSidebar) { drawSidebars(on: canvas, layout: l) }
        drawCards(on: canvas)
        if r.meets(l.edgeStrip) { drawEdgeStrip(on: canvas) }
        notices.draw(on: canvas, windowWidth: Float(clientWidth), top: l.tabBarHeight, scale: scale)
        drawReading(on: canvas)
    }

    /// For tests: the window's target as the last frame left it, 0xAARRGGBB, top row first.
    func pixelsForTest() -> [UInt32]? {
        var pixels = [UInt32](repeating: 0, count: clientWidth * clientHeight)
        return sol_canvas_read_window(canvas.raw, 0, 0, Int32(clientWidth), Int32(clientHeight), &pixels) >= 0 ? pixels : nil
    }
    var widthForTest: Int { clientWidth }
    /// For tests: the tabs are as the last whole frame drew them.
    var showsTabsAsTheyAreForTest: Bool { lastWhole?.outside == outside }
    /// For tests: what keeps a terminal from being drawn alone, as the last whole frame has it.
    var wholeFrameReasonForTest: String {
        guard let last = lastWhole else { return "no whole frame yet" }
        return "covered \(last.covered) then, \(terminalsCovered) now; the same outside \(last.outside == outside); "
            + "cards \(last.cards.count); all due \(wholeDue); over it \(menu != nil || dialog != nil || palette != nil || sheet != nil); hovered \(hovered.map { "\($0)" } ?? "nothing")"
    }

    /// Where the sidebars, a tab's files and each terminal are drawn as cards, as on the Mac: rounded, outlined, on the
    /// tab bar's color, with gaps between (the bands between columns and between files and terminal are those gaps).
    var cardRects: [UIRect] {
        let l = layout, s = scale, g = (6 * s).rounded(), half = (3 * s).rounded()
        let top = l.tabBarHeight, bottom = l.statusBar.y - half
        var cards: [UIRect] = []
        func card(_ x0: Float, _ x1: Float, _ y0: Float, _ y1: Float) {
            if x1 > x0 && y1 > y0 { cards.append(UIRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)) }
        }
        if l.leftWidth > 0 { card(g, l.leftWidth - half, top, bottom) }
        // The right sidebar against the window's edge, or inside the edge strip (which has the gap at its own left).
        if l.rightWidth > 0 { card(l.rightSidebar.x + half, l.edgeWidth > 0 ? l.rightSidebar.maxX - half : l.width - g, top, bottom) }
        for pane in visiblePanes {
            let split = editorSplit(for: pane), (x0, x1) = cardSpan(for: pane)
            if let e = split.editor, split.showsTerminal {
                card(x0, x1, top, e.maxY)
                card(x0, x1, e.maxY + split.bandHeight, bottom)
            } else {
                card(x0, x1, top, bottom)
            }
        }
        return cards
    }

    /// Where a tab's cards start and end across its column: against the window's edge, a full gap; against a sidebar,
    /// half (the sidebar's card has the other half); the band between columns is a gap already.
    private func cardSpan(for pane: TerminalPane) -> (x0: Float, x1: Float) {
        let l = layout, s = scale, g = (6 * s).rounded(), half = (3 * s).rounded(), col = columnArea(for: pane)
        let x0 = col.x < 1 ? g : isSplit && pane.column == 1 ? col.x : col.x + half
        let x1 = col.maxX > l.width - 1 ? l.width - g : isSplit && pane.column == 0 ? col.maxX : col.maxX - half
        return (x0, x1)
    }

    private func drawCards(on target: Canvas) {
        let l = layout, c = target.raw, s = scale, radius = 8 * s, top = l.tabBarHeight, fg = TerminalPalette.foreground
        let cards = cardRects
        let flat = cards.flatMap { [$0.x, $0.y, $0.width, $0.height] }
        flat.withUnsafeBufferPointer { sol_canvas_backdrop_frame(c, 0, top, l.width, l.statusBar.y - top, $0.baseAddress, Int32(cards.count), radius, TerminalPalette.chrome) }
        for r in cards { sol_canvas_stroke_rounded(c, r.x + 0.5, r.y + 0.5, r.width - 1, r.height - 1, radius, fg, 0.13, 1) }
        // The active tab (each column's) opens onto its card: no edge under it, and where it starts on the card's
        // corner, that corner is square.
        let actives = [activeIndex] + (isSplit ? [rightActivePane.flatMap { p in panes.firstIndex { $0 === p } }].compactMap { $0 } : [])
        // The tabs as drawn (sliding, perhaps: see `stripSlide`), for where the active one opens onto its card.
        let bar = tabBarLayout
        for i in actives where i < l.tabCount {
            let t = bar.tab(i)
            guard t.width > 2, let under = cards.first(where: { $0.y == top && t.x < $0.maxX && t.maxX > $0.x }) else { continue }
            let x0 = max(t.x + 1, under.x), x1 = min(t.maxX - 1, under.maxX)
            sol_canvas_backdrop_rect(c, x0, top - 1, x1 - x0, 2, TerminalPalette.background)
            let flush = abs(t.x - under.x) <= 2 * s
            if flush {
                sol_canvas_backdrop_rect(c, under.x, top, radius, radius, TerminalPalette.background)
                sol_canvas_fill_rect(c, under.x, top, 1, radius, fg, 0.13)
            }
            // Its feet: each side curves out onto the card's top edge, as on the Mac (not where it runs straight down
            // into the card's edge, nor where the curve would go past the card or under the strip's arrows).
            let f = (5 * s).rounded(), far = 100 * s, view = bar.tabViewport(column: isSplit && panes[i].column == 1 ? 1 : 0)
            let leftFoot = !flush && t.x - f >= under.x + radius && t.x >= view.x - 0.5
            let rightFoot = t.maxX + f <= under.maxX - radius && t.maxX <= view.maxX + 0.5
            // The card's top edge goes from under the feet too: each curve lands on it where they end.
            let c0 = leftFoot ? t.x - f + 1 : x0, c1 = rightFoot ? t.maxX + f - 1 : x1
            sol_canvas_backdrop_rect(c, c0, top - 1, c1 - c0, 2, TerminalPalette.background)
            if leftFoot { Self.drawTabFoot(on: target, edge: t.x + 0.5, top: top, flare: f, far: far, left: true) }
            if rightFoot { Self.drawTabFoot(on: target, edge: t.maxX - 0.5, top: top, flare: f, far: far, left: false) }
        }
        // The grips, on the gaps the frame above just painted: between the columns, and between each tab's pages and
        // its terminal, as on the Mac.
        if let band = l.columnBand { Self.drawGrip(band, vertical: true, on: target, scale: s, active: draggingEdge == .columnDivider) }
        for pane in visiblePanes {
            let split = editorSplit(for: pane)
            guard let e = split.editor, split.showsTerminal else { continue }
            Self.drawGrip(UIRect(x: e.x, y: e.maxY, width: e.width, height: split.bandHeight), vertical: false, on: target, scale: s,
                          active: draggingEditorLine === pane)
        }
    }

    /// One foot of the active tab: the card's color in the corner where the tab's side (its outline's centre at `edge`)
    /// meets the card's top, outside a quarter circle, so the side curves out onto the card; then that curve's outline.
    static func drawTabFoot(on target: Canvas, edge e: Float, top: Float, flare f: Float, far: Float, left: Bool) {
        let c = target.raw
        // The quarter circle's edge half a pixel outside the outline's centre, so the side's own outline there is covered.
        let shape: [Float] = left ? [e - 0.5 - f - far, top - f - far, far + f, far + f] : [e + 0.5, top - f - far, far + f, far + f]
        let outer = left ? UIRect(x: e - 0.5 - f, y: top - f, width: f + 1, height: f) : UIRect(x: e - 0.5, y: top - f, width: f + 1, height: f)
        shape.withUnsafeBufferPointer {
            sol_canvas_backdrop_frame(c, outer.x, outer.y, outer.width, outer.height, $0.baseAddress, 1, f, TerminalPalette.background)
        }
        let d = left ? "M0 -\(f) A\(f) \(f) 0 0 1 -\(f) 0.5" : "M0 -\(f) A\(f) \(f) 0 0 0 \(f) 0.5"
        sol_canvas_stroke_svg_path(c, d, e, top, 1, TerminalPalette.foreground, 0.13, 1)
    }

    /// Three dots across the middle of a band, to show it can be dragged.
    static func drawGrip(_ r: UIRect, vertical: Bool, on target: Canvas, scale: Float, active: Bool) {
        let midX = r.x + r.width / 2, midY = r.y + r.height / 2
        for i in -1...1 {
            let d = Float(i) * 7 * scale
            sol_canvas_fill_ellipse(target.raw, vertical ? midX : midX + d, vertical ? midY + d : midY, 1.5 * scale, 1.5 * scale,
                                    TerminalPalette.foreground, active ? 0.6 : 0.35)
        }
    }

    /// A band (not a hairline) between the columns, or between a tab's pages and its terminal, with a grip to show it
    /// can be dragged, as on the Mac.
    static func drawBand(_ r: UIRect, vertical: Bool, on target: Canvas, scale: Float, active: Bool = false) {
        let c = target.raw, fg = TerminalPalette.foreground
        sol_canvas_backdrop_rect(c, r.x, r.y, r.width, r.height, TerminalPalette.chrome)
        if vertical {
            sol_canvas_fill_rect(c, r.x, r.y, 1, r.height, fg, 0.10)
            sol_canvas_fill_rect(c, r.maxX - 1, r.y, 1, r.height, fg, 0.10)
        } else {
            sol_canvas_fill_rect(c, r.x, r.y, r.width, 1, fg, 0.10)
            sol_canvas_fill_rect(c, r.x, r.maxY - 1, r.width, 1, fg, 0.10)
        }
        drawGrip(r, vertical: vertical, on: target, scale: scale, active: active)
    }

    /// What the window shows, to a PNG. For tests.
    func saveSnapshot(to path: String) -> Bool {
        guard let bitmap = Canvas(width: clientWidth, height: clientHeight, fontPixels: fontPixels()) else { return false }
        applyFont(to: bitmap)
        bitmap.padding = canvas.padding
        bitmap.terminalArea = canvas.terminalArea
        // The theme's picture, or the desktop's, behind it as in the window.
        sol_canvas_share_wallpaper(canvas.raw, bitmap.raw)
        guard sol_canvas_begin(bitmap.raw, TerminalPalette.background) >= 0 else { return false }
        chrome(on: bitmap, layout: layout).draw()
        for pane in visiblePanes { drawColumn(pane, on: bitmap, snapshot: true) }
        drawPromptPanel(on: bitmap)
        drawSidebars(on: bitmap, layout: layout)
        drawCards(on: bitmap)
        drawEdgeStrip(on: bitmap)
        drawSplitDrop(on: bitmap)
        drawPalette(on: bitmap)
        drawReading(on: bitmap)
        drawDragGhost(on: bitmap)
        sheet?.draw(on: bitmap, width: Float(clientWidth), height: Float(clientHeight), scale: scale)
        if let menu { MenuView(canvas: bitmap, menu: menu).draw() }
        if let dialog { DialogView(canvas: bitmap, dialog: dialog, width: Float(clientWidth), height: Float(clientHeight), scale: scale).draw() }
        guard sol_canvas_end(bitmap.raw) >= 0 else { return false }
        return bitmap.savePNG(to: path)
    }

    // MARK: - Messages

    private func clientPoint(_ lParam: LPARAM) -> (x: Float, y: Float) {
        (Float(Int16(truncatingIfNeeded: lParam & 0xFFFF)), Float(Int16(truncatingIfNeeded: (lParam >> 16) & 0xFFFF)))
    }

    private func screenPoint(_ lParam: LPARAM) -> (x: Float, y: Float) {
        var point = POINT(x: LONG(Int16(truncatingIfNeeded: lParam & 0xFFFF)), y: LONG(Int16(truncatingIfNeeded: (lParam >> 16) & 0xFFFF)))
        ScreenToClient(hwnd, &point)
        return (Float(point.x), Float(point.y))
    }

    private func handle(_ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
        switch message {
        case Win.WM_PAINT:
            paint()
            placeSystemCaret()
            return 0
        case Win.WM_ERASEBKGND:
            return 1
        case Win.WM_NCCALCSIZE:
            return wParam != 0 ? calculateFrame(wParam, lParam) : DefWindowProcW(hwnd, message, wParam, lParam)
        case Win.WM_NCHITTEST:
            return hitTest(wParam, lParam)
        case Win.WM_NCMOUSEMOVE:
            let (x, y) = screenPoint(lParam)
            setHovered(layout.part(atX: x, y: y), nonClient: true)
            return DefWindowProcW(hwnd, message, wParam, lParam)
        case Win.WM_NCMOUSELEAVE, Win.WM_MOUSELEAVE:
            tracking = false
            setHovered(nil, nonClient: false)
            ScrollBars.mouseLeft()
            visiblePanes.forEach { $0.mouseLeftBoxes() }
            edgeStrip.leave()
            agentRail.leave()
            _ = [left.tabs.point(nil), right.tabs.point(nil)]
            invalidate()
            if !panes.isEmpty { leaveEditors() }
            return 0
        case Win.WM_NCLBUTTONDOWN:
            if naming != nil { finishNaming(commit: true) }
            let (x, y) = screenPoint(lParam)
            let part = layout.part(atX: x, y: y)
            if part == .minimize || part == .maximize || part == .close {
                pressed = part
                invalidate()
                return 0
            }
            return DefWindowProcW(hwnd, message, wParam, lParam)
        case Win.WM_NCLBUTTONUP:
            let (x, y) = screenPoint(lParam)
            let part = layout.part(atX: x, y: y), was = pressed
            pressed = nil
            invalidate()
            if let was, part == was { pressCaptionButton(part) }
            return was == nil ? DefWindowProcW(hwnd, message, wParam, lParam) : 0
        case Win.WM_SETCURSOR:
            return setCursor(wParam, lParam)
        case Win.WM_SIZE:
            resized(width: Int(lParam & 0xFFFF), height: Int((lParam >> 16) & 0xFFFF))
            followWallpaper()
            fitThemeImage()
            return 0
        case Win.WM_MOVE:
            // The wallpaper stays put on the screen as the window moves over it.
            followWallpaper()
            return 0
        case Win.WM_SETTINGCHANGE, Win.WM_DISPLAYCHANGE:
            // A new wallpaper, or monitors added, moved or resized.
            followWallpaper(recheck: true)
            return DefWindowProcW(hwnd, message, wParam, lParam)
        case Win.WM_DPICHANGED:
            applyFont(to: canvas)
            canvas.padding = scaledPadding()
            let suggested = UnsafePointer<RECT>(bitPattern: Int(lParam))!.pointee
            SetWindowPos(hwnd, nil, suggested.left, suggested.top, suggested.right - suggested.left,
                         suggested.bottom - suggested.top, Win.SWP_NOZORDER | Win.SWP_NOACTIVATE)
            return 0
        case Win.WM_SETFOCUS, Win.WM_KILLFOCUS:
            isFocused = message == Win.WM_SETFOCUS
            if isFocused { Self.lastFocused = self }
            // A tab lit while it showed in a window in the back (highlight_tab) is seen now.
            if isFocused { visiblePanes.forEach { $0.attention = nil } }
            // Going to another window keeps the name typed so far, as clicking elsewhere does.
            if !isFocused && naming != nil { finishNaming(commit: true) }
            if !panes.isEmpty { activePane.setFocused(isFocused && !activePane.editorFocused) }
            invalidate()
            return 0
        case Win.WM_OUTPUT:
            panes.first { $0.id == UInt(wParam) }?.drainOutput()
            return 0
        case Win.WM_DROPFILES:
            droppedFromExplorer(wParam)
            return 0
        case Win.WM_EXITED:
            paneExited(id: UInt(wParam))
            return 0
        case Win.WM_RUN:
            runLock.lock()
            let work = runQueue
            runQueue = []
            runLock.unlock()
            work.forEach { $0() }
            return 0
        case Win.WM_TIMER:
            if panes.isEmpty { return 0 }
            if wParam == WPARAM(TerminalPane.clickTimer) {
                activePane.runPendingClick()
            } else if wParam == WPARAM(TerminalPane.quietTimer) {
                activePane.runQuietWork()
            } else if wParam == WPARAM(Self.slideTimer) {
                slideStep()
            } else if wParam == WPARAM(Self.stripTimer) {
                stripStep()
            } else if wParam == WPARAM(Self.attentionTimer) {
                attentionStep()
            } else if wParam == WPARAM(Self.groupTimer) {
                groupStep()
            } else if wParam == WPARAM(Self.iconTimer) {
                // Only the status bar and the card over it change.
                let l = currentLayout, top = themeHovered ? l.statusBar.y - 120 * scale : l.statusBar.y
                var rect = RECT(left: 0, top: LONG(max(top, 0)), right: LONG(clientWidth), bottom: LONG(clientHeight))
                InvalidateRect(hwnd, &rect, false)
                if IsIconic(hwnd) { iconTimerRunning = false; KillTimer(hwnd, Self.iconTimer) }
            } else if wParam == WPARAM(Self.themeTimer) {
                // Every window shows the same colors on the way; whichever ticks first moves them along.
                if !TerminalPalette.stepFade() { KillTimer(hwnd, Self.themeTimer) }
                invalidate()
            } else if wParam == WPARAM(Self.promptPanelTimer) {
                let more = promptPanel.tick(), gliding = [left.tickSwitch(), left.tabs.tick(), right.tabs.tick()].contains(true), sliding = edgeStrip.tick()
                if !agentsPill.tick() && !more && !gliding && !sliding { KillTimer(hwnd, Self.promptPanelTimer) }
                invalidate()
            } else if wParam == WPARAM(Self.readingTimer) {
                readingTick()
            } else if wParam == WPARAM(Self.printedTimer) {
                KillTimer(hwnd, Self.printedTimer)
                let due = printedDue
                printedDue = []
                for pane in visiblePanes where due.contains(pane.id) { paneChanged(pane) }
            } else if wParam == WPARAM(Self.spinnerTimer) {
                drawSpinners()
            } else if wParam == WPARAM(Self.picturesTimer) {
                KillTimer(hwnd, Self.picturesTimer)
                invalidate()
            } else if wParam == WPARAM(Self.steamTimer) {
                updateSteam()
                // The steam is in the status bar's cup.
                var rect = RECT(left: 0, top: LONG(max(currentLayout.statusBar.y, 0)), right: LONG(clientWidth), bottom: LONG(clientHeight))
                InvalidateRect(hwnd, &rect, false)
            } else if wParam == WPARAM(Self.autosaveTimer) {
                autosave()
            } else if wParam == WPARAM(Self.redrawTimer) {
                KillTimer(hwnd, Self.redrawTimer)
                redrawing?.endRedraw()
                redrawing = nil
                invalidate()
            } else if wParam == WPARAM(Self.scrollBarTimer) {
                for track in ScrollBars.moving(on: canvas) {
                    guard let pane = terminal(holding: track) else { invalidate(); break }
                    terminalChanged(pane)
                }
                updateScrollBarTimer()
            } else {
                // An agent starting, stopping or changing what it's doing shows on its tab.
                if panes.map({ $0.tick() }).contains(true) { invalidate() }
                if notices.tick() { invalidate() }
                AgentsRunning.shared.refresh()
                Projects.tick()
                // Tabs agents opened, listed on the Agents side: their commands' states move on (in tabs not showing).
                if showsAgentsSide, agentRail.showsOpened, Date().timeIntervalSince(railRedrawnAt) >= 2 {
                    railRedrawnAt = Date()
                    invalidate()
                }
                // How long a worker's been running, in seconds at first.
                if showsAgentsSide, agentRail.isBehind { invalidate() }
                // A tab's dot, title or state that no one said had changed (a command started in a tab not showing).
                if !wholeDue, !IsIconic(hwnd), let last = lastWhole, outside != last.outside { invalidate() }
                if AgentsRunning.shared.signature != agentsShownSignature {
                    agentsShownSignature = AgentsRunning.shared.signature
                    invalidate()
                }
                for pane in visiblePanes { pane.panel?.tick() }
                // Files open in tabs or sub-tabs not showing keep up with the disk too (on this PC; ssh ones catch up when shown).
                for pane in panes {
                    for (i, item) in pane.editors.enumerated() {
                        guard let file = item.panel as? FileEditorPanel else { continue }
                        let showing = visiblePanes.contains { $0 === pane } && i == pane.activeEditor
                        if !showing { file.syncTick(showing: false) }
                    }
                }
                lookForChanges()
                KeepAwake.tick()
                Diagnostics.beat()
                updateSteam()
                let awake = KeepAwake.secondsLeft.map(KeepAwake.shortDuration)
                if awake != keepAwakeShown { keepAwakeShown = awake; invalidate() }
                updateBlink()
                onTick?()
            }
            return 0
        case Win.WM_CHAR:
            lastInput = Date()
            restartBlink()
            if let menu, menu.search != nil {
                // Typed into a dropdown's search box.
                let unit = UInt16(truncatingIfNeeded: wParam)
                if unit >= 0x20, unit != 0x7F, let scalar = Unicode.Scalar(unit) {
                    menu.type(String(Character(scalar)))
                    invalidate()
                }
            } else if menu != nil || dialog != nil {
                // A menu or a question takes no text.
            } else if let sheet {
                sheet.typed(UInt16(truncatingIfNeeded: wParam))
            } else if palette == nil, promptPanel.takesCharacters {
                // A comment on a worker's diff, in the files-changed panel's review.
                _ = promptPanel.typed(UInt16(truncatingIfNeeded: wParam))
            } else if notices.hasFocusedField {
                if notices.typed(UInt16(truncatingIfNeeded: wParam)) { invalidate() }
            } else if !panes.isEmpty, activePane.hasQuestion {
                activePane.questionTyped(UInt16(truncatingIfNeeded: wParam))
            } else if let sidebar = editingSidebar {
                let unit = UInt16(truncatingIfNeeded: wParam)
                if unit >= 0x20, unit != 0x7F, let scalar = Unicode.Scalar(unit) {
                    sidebar.tree.updateEditing { $0.insert(String(Character(scalar))) }
                    invalidate()
                }
            } else if var current = naming {
                let unit = UInt16(truncatingIfNeeded: wParam)
                if unit >= 0x20, unit != 0x7F, let scalar = Unicode.Scalar(unit) {
                    current.field.insert(String(Character(scalar)))
                    naming = current
                    invalidate()
                }
            } else if palette != nil {
                paletteTyped(UInt16(truncatingIfNeeded: wParam))
            } else if !panes.isEmpty, activePane.findFocused, !activePane.editorFocused {
                activePane.findTyped(UInt16(truncatingIfNeeded: wParam))
            } else if !panes.isEmpty, let panel = activePane.focusedPanel {
                let unit = UInt16(truncatingIfNeeded: wParam)
                if unit >= 0x20, unit != 0x7F, let scalar = Unicode.Scalar(unit) { panel.typed(String(Character(scalar))); restartBlink() }
            } else if !panes.isEmpty {
                // Typing is for the terminal, wherever the keyboard was.
                focusTerminal()
                activePane.typed(UInt16(truncatingIfNeeded: wParam), meta: false)
            }
            return 0
        case Win.WM_SYSCHAR:
            if palette == nil && sheet == nil && dialog == nil && !panes.isEmpty { activePane.typed(UInt16(truncatingIfNeeded: wParam), meta: true) }
            return 0
        case 0x0006 /* WM_ACTIVATE */:
            // Made the window in front while minimized, as a click on the taskbar button does here without the restore
            // that should come with it (the button lit, the window stayed down, and only a second click, with a chime,
            // brought it up): it comes up itself, straight after, before the taskbar finds it still down and chimes.
            if wParam & 0xFFFF != 0, (wParam >> 16) & 0xFFFF != 0 { PostMessageW(hwnd, Win.WM_RESTORE_SELF, 0, 0) }
            return DefWindowProcW(hwnd, message, wParam, lParam)
        case Win.WM_RESTORE_SELF:
            if IsIconic(hwnd), GetForegroundWindow() == hwnd || inFrontForTest {
                Diagnostics.log("window: in front but still minimized; restoring it")
                selfRestoredAt = Date()
                // A test's window comes up without taking the keyboard from whoever's at it.
                ShowWindow(hwnd, inFrontForTest ? Win.SW_SHOWNOACTIVATE : Win.SW_RESTORE)
            }
            return 0
        case Win.WM_SYSCOMMAND where wParam & 0xFFF0 == Win.SC_RESTORE && !IsIconic(hwnd) && IsZoomed(hwnd)
            && selfRestoredAt.map({ Date().timeIntervalSince($0) < 1 }) == true:
            // The taskbar's own restore, arriving after the window came up by itself: a maximized window stays so.
            selfRestoredAt = nil
            return 0
        case Win.WM_ACTIVATEAPP:
            // Solanum came back to the front: the Quantum Moon may have moved while nobody was looking.
            if wParam != 0, QuantumMoon.cameToFront() { Self.windows.values.forEach { $0.invalidate() } }
            // A slideshow may have moved on while Solanum was in the background.
            if wParam != 0 { followWallpaper(recheck: true) }
            return 0
        case Win.WM_LBUTTONDOWN, Win.WM_LBUTTONUP, Win.WM_LBUTTONDBLCLK, Win.WM_MOUSEMOVE,
             Win.WM_RBUTTONDOWN, Win.WM_RBUTTONUP, Win.WM_MBUTTONDOWN, Win.WM_MBUTTONUP:
            if touchMouse(message, lParam) { return 0 }
            clientMouse(message, wParam, lParam)
            return 0
        case Win.WM_MOUSEHWHEEL:
            // A touchpad's sideways swipe or a tilting wheel, which moves the tabs. It's in small steps on a touchpad, so
            // in proportion. Positive is to the right.
            let point = screenPoint(lParam)
            guard !panes.isEmpty else { return 0 }
            let swiped = Float(Int16(truncatingIfNeeded: (wParam >> 16) & 0xFFFF)) / Float(Win.WHEEL_DELTA)
            // A sheet keeps the wheel from what's behind it.
            if sheet != nil { return 1 }
            if menu == nil, palette == nil,
               promptPanel.wheel(x: point.x, y: point.y, delta: -swiped * 40 * scale, sideways: true, cellWidth: canvas.metrics.cellWidth) { return 1 }
            // Over a tab's file sub-tabs, it moves those along, as it does the tabs; over the sidebar or a file, they
            // scroll sideways.
            if point.y >= layout.tabBarHeight {
                // Over a row of pictures in Claude Code that's wider than its strip: along it.
                if pane(atX: point.x).scrollThumbnails(by: swiped, atX: point.x, y: point.y) { return 1 }
                let part = layout.part(atX: point.x, y: point.y)
                if part == .leftSidebar || part == .rightSidebar {
                    if (part == .leftSidebar ? left : right).scrollSideways(by: swiped * 40 * scale) { invalidate() }
                    return 1
                }
                let under = pane(atX: point.x)
                if let strip = editorStrip(for: under), strip.strip.contains(point.x, point.y) { scrollStrip(under, by: swiped * 80 * scale) }
                else if let file = under.panel as? FileEditorPanel, editorSplit(for: under).page?.contains(point.x, point.y) == true {
                    file.scrollSideways(columns: Int((swiped * 4).rounded()))
                } else if let changes = under.panel as? GitChangesPanel, editorSplit(for: under).page?.contains(point.x, point.y) == true {
                    changes.scrollSideways(columns: Int((swiped * 4).rounded()))
                }
                return 1
            }
            let column = isSplit && point.x >= layout.divider ? 1 : 0
            scrollTabs(by: swiped * layout.tabWidth(column: column), column: column)
            return 1
        case Win.WM_MOUSEWHEEL:
            guard !panes.isEmpty else { return 0 }
            let (_, y) = screenPoint(lParam)
            let (x, _) = screenPoint(lParam)
            let part = layout.part(atX: x, y: y)
            let notch = Float(Int16(truncatingIfNeeded: (wParam >> 16) & 0xFFFF)) / Float(Win.WHEEL_DELTA)
            if let sheet, menu == nil {
                // Over a sheet: a field of several lines scrolls; nothing behind it does.
                sheet.wheel(x: x, y: y, notches: notch)
                return 0
            }
            if menu == nil, palette == nil,
               agentsPill.wheel(x: x, y: y, delta: notch * 60 * scale)
                || promptPanel.wheel(x: x, y: y, delta: notch * 60 * scale, sideways: isDown(Win.VK_SHIFT), cellWidth: canvas.metrics.cellWidth) {
                return 0
            }
            if let menu {
                menu.scrollBy(Int16(truncatingIfNeeded: (wParam >> 16) & 0xFFFF) > 0 ? -menu.rowHeight * 2 : menu.rowHeight * 2)
                invalidate()
            } else if let palette {
                palette.scroll(by: Int16(truncatingIfNeeded: (wParam >> 16) & 0xFFFF) > 0 ? -2 : 2)
                invalidate()
            } else if part == .leftSidebar, left.mode == .agents {
                _ = agentRail.wheel(x: x, y: y, delta: notch * 60 * scale)
            } else if part == .leftSidebar || part == .rightSidebar {
                let sidebar = part == .leftSidebar ? left : right, up = Int16(truncatingIfNeeded: (wParam >> 16) & 0xFFFF) > 0
                // Shift+wheel scrolls sideways, as everywhere in Windows.
                if isDown(Win.VK_SHIFT) { sidebar.scrollSideways(by: (up ? -40 : 40) * scale) } else {
                    sidebar.tree.scroll(by: up ? -3 : 3, rowsShowing: sidebarLayout(sidebar).rowsShowing)
                }
                invalidate()
            } else if y < layout.tabBarHeight {
                let notches = Float(Int16(truncatingIfNeeded: (wParam >> 16) & 0xFFFF)) / Float(Win.WHEEL_DELTA)
                let column = isSplit && x >= layout.divider ? 1 : 0
                scrollTabs(by: -notches * layout.tabWidth(column: column), column: column)
            } else {
                // The column under the pointer scrolls, whichever has the keyboard.
                let under = pane(atX: x)
                let split = editorSplit(for: under)
                if let editor = split.editor, editor.contains(x, y) || !split.showsTerminal {
                    let delta = Double(Int16(truncatingIfNeeded: (wParam >> 16) & 0xFFFF))
                    if let panel = under.panel, let page = split.page, page.contains(x, y) {
                        // At the scroll speed Settings has, as the terminal: lines a notch, a touchpad's small steps adding up.
                        if pageWheelRemainder != 0 && (pageWheelRemainder > 0) != (delta > 0) { pageWheelRemainder = 0 }
                        pageWheelRemainder += delta / Double(Win.WHEEL_DELTA) * AppSettings.shared.scrollSpeed
                        let lines = Int(pageWheelRemainder)
                        if lines != 0 {
                            pageWheelRemainder -= Double(lines)
                            panel.scroll(lines: lines, x: x, y: y, in: page, scale: scale)
                        }
                    } else if let strip = editorStrip(for: under), strip.strip.contains(x, y) {
                        // Over the sub-tabs, the wheel takes them along, when they don't all fit.
                        scrollStrip(under, by: -Float(Int16(truncatingIfNeeded: (wParam >> 16) & 0xFFFF)) / Float(Win.WHEEL_DELTA) * 80 * scale)
                    }
                } else {
                    under.wheel(wParam, lParam)
                }
            }
            return 0
        case Win.WM_RESTART:
            restart(fresh: false)
            return 0
        case Win.WM_CLOSE where !closeConfirmed && !sessionHandled && !Self.testing && AppSettings.shared.file.bool("confirm-quit", true):
            // Settings › Ask before closing with something running, as on the Mac. A restart doesn't ask: it brings it all back.
            let busy = panes.compactMap { pane in Self.runningProgram(in: pane).map { (pane.tabTitle, $0) } }
            guard !busy.isEmpty else { return DefWindowProcW(hwnd, message, wParam, lParam) }
            let named = busy.prefix(3).map { "\($0.1) in \($0.0)" }.joined(separator: ", ") + (busy.count > 3 ? ", and more" : "")
            ask(DialogModel(title: "Close this window?", message: "Still running: \(named). Closing stops \(busy.count == 1 ? "it" : "them").",
                            primary: "Close") { [weak self] in
                guard let self else { return }
                self.closeConfirmed = true
                PostMessageW(self.hwnd, Win.WM_CLOSE, 0, 0)
            })
            return 0
        case Win.WM_DESTROY:
            // Closing the last window keeps what it had for next time; with no tabs left (closed one by one), it starts over.
            if !sessionHandled { saveSession() }
            panes.forEach { $0.terminate() }
            Self.windows[hwnd] = nil
            if Self.windows.isEmpty { PostQuitMessage(0) }
            return 0
        default:
            return DefWindowProcW(hwnd, message, wParam, lParam)
        }
    }

    /// Keeps the frame's sides and bottom, which resize the window, and gives the top to the client area. A maximized
    /// window hangs off the screen by its frame, so there the top has to stay inside.
    private func calculateFrame(_ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
        guard let params = UnsafeMutablePointer<NCCALCSIZE_PARAMS>(bitPattern: Int(lParam)) else { return 0 }
        // Full screen: all of it is the window's, with no frame to resize by.
        if fullScreenRestore != nil { return 0 }
        let top = params.pointee.rgrc.0.top
        let result = DefWindowProcW(hwnd, Win.WM_NCCALCSIZE, wParam, lParam)
        params.pointee.rgrc.0.top = top + (IsZoomed(hwnd) ? topFrame : 0)
        return result
    }

    private var topFrame: LONG {
        let dpi = GetDpiForWindow(hwnd)
        return LONG(GetSystemMetricsForDpi(Win.SM_CYSIZEFRAME, dpi) + GetSystemMetricsForDpi(Win.SM_CXPADDEDBORDER, dpi))
    }

    private func hitTest(_ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
        if fullScreenRestore != nil {
            // Nothing to resize or drag by; the window's buttons still work.
            let (x, y) = screenPoint(lParam)
            switch layout.part(atX: x, y: y) {
            case .minimize: return Win.HTMINBUTTON
            case .maximize: return Win.HTMAXBUTTON
            case .close: return Win.HTCLOSE
            default: return Win.HTCLIENT
            }
        }
        let frame = DefWindowProcW(hwnd, Win.WM_NCHITTEST, wParam, lParam)
        guard frame == Win.HTCLIENT || frame == Win.HTCAPTION else { return frame }
        let (x, y) = screenPoint(lParam)
        if !IsZoomed(hwnd) && y < 5 * scale { return Win.HTTOP }
        switch layout.part(atX: x, y: y) {
        case .titleBar: return Win.HTCAPTION
        case .minimize: return Win.HTMINBUTTON
        case .maximize: return Win.HTMAXBUTTON
        case .close: return Win.HTCLOSE
        default: return Win.HTCLIENT
        }
    }

    private func setCursor(_ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
        // Only over the client area: the frame's edges have their own resize cursors.
        guard LRESULT(lParam & 0xFFFF) == Win.HTCLIENT else { return DefWindowProcW(hwnd, Win.WM_SETCURSOR, wParam, lParam) }
        var point = POINT()
        GetCursorPos(&point)
        ScreenToClient(hwnd, &point)
        let part = layout.part(atX: Float(point.x), y: Float(point.y))
        if dialog != nil {
            SetCursor(LoadCursorW(nil, Win.arrowCursor))
            return 1
        }
        let px = Float(point.x), py = Float(point.y)
        if let sheet {
            // The I-beam over its fields, the arrow over the rest (and over a menu open on it).
            let overMenu = menu?.frame.contains(px, py) == true
            SetCursor(LoadCursorW(nil, !overMenu && sheet.isOverField(x: px, y: py) ? Win.ibeamCursor : Win.arrowCursor))
            return 1
        }
        // A scrollbar is a control: the arrow over it, whatever it scrolls (but an edge that resizes wins).
        let resizing = draggingEdge != nil || part == .leftEdge || part == .rightEdge || part == .columnDivider
        if !resizing, ScrollBars.isOver(x: px, y: py, on: canvas) {
            SetCursor(LoadCursorW(nil, Win.arrowCursor))
            return 1
        }
        if menu == nil, palette == nil, !notices.isEmpty,
           let hand = notices.wantsHand(atX: px, y: py, canvas: canvas, windowWidth: Float(clientWidth), top: layout.tabBarHeight, scale: scale) {
            SetCursor(LoadCursorW(nil, hand ? Win.handCursor : Win.arrowCursor))
            return 1
        }
        if menu == nil, palette == nil, let hand = agentsPill.wantsHand(x: px, y: py) ?? promptPanel.wantsHand(x: px, y: py) {
            SetCursor(LoadCursorW(nil, hand ? Win.handCursor : Win.arrowCursor))
            return 1
        }
        if menu == nil, palette == nil, dialog == nil, showsEdgeStrip, let hand = edgeStrip.wantsHand(x: px, y: py) {
            SetCursor(LoadCursorW(nil, hand ? Win.handCursor : Win.arrowCursor))
            return 1
        }
        if menu == nil, palette == nil, dialog == nil, left.isVisible, left.mode == .agents, agentRail.contains(x: px, y: py) {
            SetCursor(LoadCursorW(nil, agentRail.wantsHand(x: px, y: py) ? Win.handCursor : Win.arrowCursor))
            return 1
        }
        if menu == nil, palette == nil, part == .leftSidebar || part == .rightSidebar, (part == .leftSidebar ? left : right).tabs.wantsHand(x: px, y: py) {
            SetCursor(LoadCursorW(nil, Win.handCursor))
            return 1
        }
        // What's on top decides, not what's under it: a menu shows the arrow; the palette, the I-beam over the field it's
        // typed in and the arrow over the rest; the Quantum Moon's reading, the arrow.
        if let menu, menu.frame.contains(px, py) {
            SetCursor(LoadCursorW(nil, menu.search != nil && menu.searchBox.contains(px, py) ? Win.ibeamCursor : Win.arrowCursor))
            return 1
        }
        if palette != nil {
            let l = paletteLayout
            // Either of the find bar's fields takes the I-beam; its buttons, the arrow.
            let replaceField = palette?.find?.replaceShown == true && l.replaceField.contains(px, py)
            let onText = (l.field.contains(px, py) || replaceField) && paletteFindPart(atX: px, y: py) == nil
            SetCursor(LoadCursorW(nil, onText ? Win.ibeamCursor : Win.arrowCursor))
            return 1
        }
        if reading?.contains(px, py) == true || (QuantumMoon.at(.folders) && moonRect?.contains(px, py) == true) {
            SetCursor(LoadCursorW(nil, reading?.contains(px, py) == true ? Win.arrowCursor : Win.handCursor))
            return 1
        }
        let onEdge = palette == nil && (part == .leftEdge || part == .rightEdge || part == .columnDivider) || draggingEdge != nil
        let onLink = palette == nil && part == .terminal && !panes.isEmpty && activePane.hoveredLink != nil
        if (draggingEdge != nil && draggingEditorLine != nil) || (draggingEdge == nil && draggingEditorLine == nil && junction(atX: px, y: py) != nil) {
            SetCursor(LoadCursorW(nil, Win.moveCursor))
            return 1
        }
        let onEditorLine = palette == nil && menu == nil && part == .terminal && !panes.isEmpty
            && (draggingEditorLine != nil || editorSplit(for: pane(atX: px)).divider?.contains(px, py) == true)
        if onEditorLine {
            SetCursor(LoadCursorW(nil, Win.resizeUpDownCursor))
            return 1
        }
        // The chat, where it shows in the terminal's place, and its header.
        if palette == nil, menu == nil, part == .terminal, draggingEdge == nil, !panes.isEmpty,
           case let under = pane(atX: px), editorSplit(for: under).showsTerminal || under.editors.isEmpty,
           let look = under.chat.pointer(x: px, y: py) {
            SetCursor(LoadCursorW(nil, look == .hand ? Win.handCursor : look == .text ? Win.ibeamCursor : Win.arrowCursor))
            return 1
        }
        // The arrow over a command's buttons and the picked commands' bar, as over any button.
        if palette == nil, menu == nil, part == .terminal, !panes.isEmpty, pane(atX: px).isOverBlockButton(x: px, y: py) {
            SetCursor(LoadCursorW(nil, Win.arrowCursor))
            return 1
        }
        // A pointing hand over a pasted image's thumbnail, or its larger look, as on the Mac.
        let onImage = palette == nil && menu == nil && part == .terminal && !panes.isEmpty
            && (pane(atX: px).imageChips.isOver(x: px, y: py) || pane(atX: px).isOverCopyButton(x: px, y: py) || pane(atX: px).isOverPromptChip(x: px, y: py))
        // The I-beam over an open file's text, as in any editor.
        if palette == nil, menu == nil, part == .terminal, !panes.isEmpty, draggingEdge == nil {
            let under = pane(atX: px)
            // The terminal's find bar: the I-beam over its field, the arrow over its buttons.
            if editorSplit(for: under).showsTerminal || under.editors.isEmpty, let findPart = under.findPart(atX: px, y: py) {
                SetCursor(LoadCursorW(nil, findPart == .field ? Win.ibeamCursor : Win.arrowCursor))
                return 1
            }
            if let page = editorSplit(for: under).page, page.contains(px, py), let file = under.panel as? FileEditorPanel,
               file.wantsResizeCursor(x: px, y: py) {
                SetCursor(LoadCursorW(nil, Win.resizeCursor))
                return 1
            }
            if let page = editorSplit(for: under).page, page.contains(px, py), let file = under.panel as? FileEditorPanel,
               file.wantsIBeam(x: px, y: py, in: page, scale: scale) {
                SetCursor(LoadCursorW(nil, Win.ibeamCursor))
                return 1
            }
            // A Markdown preview: the I-beam over its text, the hand over a link, as in a browser.
            if let page = editorSplit(for: under).page, page.contains(px, py), let preview = under.panel as? MarkdownPreviewPanel,
               let text = preview.pointer(x: px, y: py, in: page, scale: scale) {
                SetCursor(LoadCursorW(nil, text ? Win.ibeamCursor : Win.handCursor))
                return 1
            }
        }
        let onTerminal = palette == nil && part == .terminal && !onLink && !onImage && (panes.isEmpty || area(for: pane(atX: px)).contains(px, py)
            && (editorSplit(for: pane(atX: px)).showsTerminal || pane(atX: px).editors.isEmpty))
        // A pointing hand over the flower, which opens Settings, as on the Mac.
        let onFlower = palette == nil && menu == nil && part == .flower
        SetCursor(LoadCursorW(nil, onEdge ? Win.resizeCursor : onTerminal ? Win.ibeamCursor : onFlower || onLink || onImage ? Win.handCursor : Win.arrowCursor))
        return 1
    }

    private func setHovered(_ part: WindowPart?, nonClient: Bool) {
        if part != nil && !tracking {
            var track = TRACKMOUSEEVENT(cbSize: DWORD(MemoryLayout<TRACKMOUSEEVENT>.size),
                                        dwFlags: Win.TME_LEAVE | (nonClient ? Win.TME_NONCLIENT : 0), hwndTrack: hwnd, dwHoverTime: 0)
            tracking = TrackMouseEvent(&track)
        }
        guard part != hovered else { return }
        hovered = part
        invalidate()
    }

    /// As Windows' own caption buttons do: the system command, not ShowWindow. `ShowWindow(SW_MINIMIZE)` shrank the window
    /// without the taskbar learning it had been minimized, so it went on taking Solanum for the window in front: the next
    /// click on its button "minimized" it (the button lit up, the window stayed down) and only a second one, with a
    /// chime, brought it back.
    private func pressCaptionButton(_ part: WindowPart) {
        switch part {
        case .minimize: PostMessageW(hwnd, Win.WM_SYSCOMMAND, Win.SC_MINIMIZE, 0)
        case .maximize: PostMessageW(hwnd, Win.WM_SYSCOMMAND, IsZoomed(hwnd) ? Win.SC_RESTORE : Win.SC_MAXIMIZE, 0)
        case .close: PostMessageW(hwnd, Win.WM_CLOSE, 0, 0)
        default: break
        }
    }

    private func resized(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        clientWidth = width
        clientHeight = height
        sol_canvas_resize(canvas.raw, Int32(width), Int32(height))
        canvas.terminalArea = terminalArea
        resizePanes()
        settleTabScroll()
        invalidate()
    }

    /// The mouse over the client area: the bars take what's on them, and the terminal the rest.
    // MARK: - The Quantum Moon

    /// The moon's reading, while it's showing (see QuantumMoon), and where the moon was when it was last drawn.
    private var reading: NomaiReading?
    private var readingAnchor: UIRect?
    private var moonHovered = false

    /// Where the moon is by the folders, when it is.
    private var moonRect: UIRect? { QuantumMoon.at(.folders) ? chrome(on: canvas, layout: layout).moonRect() : nil }

    /// The pointer over the moon, a click on it (which shows its reading or puts it away), or a click while the reading
    /// shows, which puts it away: one on the wall or the box goes no further, one elsewhere still lands. True when it's
    /// taken the message.
    private func moonMouse(_ message: UINT, x: Float, y: Float) -> Bool {
        guard QuantumMoon.at(.folders) || reading != nil || moonHovered else { return false }
        let onMoon = moonRect?.contains(x, y) ?? false
        if message == Win.WM_MOUSEMOVE {
            if onMoon != moonHovered {
                moonHovered = onMoon
                invalidate()
            }
            // Over the moon, it's the only thing lit: the folder path beside it doesn't hear of the pointer.
            if onMoon && hoveredCrumb != nil {
                hoveredCrumb = nil
                invalidate()
            }
            return onMoon || (reading?.contains(x, y) ?? false)
        }
        let presses = [Win.WM_LBUTTONDOWN, Win.WM_RBUTTONDOWN, Win.WM_MBUTTONDOWN, Win.WM_LBUTTONDBLCLK]
        if let r = reading, r.dismissedAt == nil, presses.contains(message), !onMoon {
            r.dismiss()
            runReading()
            return r.contains(x, y)
        }
        guard onMoon, dialog == nil, menu == nil, palette == nil, sheet == nil else { return false }
        if message == Win.WM_LBUTTONUP {
            if let r = reading, r.dismissedAt == nil { r.dismiss() } else { reading = QuantumMoon.nextReading() }
            runReading()
        }
        return message == Win.WM_LBUTTONDOWN || message == Win.WM_LBUTTONUP || message == Win.WM_LBUTTONDBLCLK
    }

    /// Draws the reading about sixty times a second while it moves.
    private func runReading() {
        _ = SetTimer(hwnd, Self.readingTimer, 16, nil)
        invalidate()
    }

    private func readingTick() {
        guard let r = reading else { _ = KillTimer(hwnd, Self.readingTimer); return }
        // The moon moved on, or the theme changed: the script goes with it.
        if !QuantumMoon.at(.folders) { r.dismiss() }
        if r.finished {
            reading = nil
            _ = KillTimer(hwnd, Self.readingTimer)
        } else if !r.animating {
            // All typed out: nothing moves until it's put away.
            _ = KillTimer(hwnd, Self.readingTimer)
        }
        invalidate()
    }

    private func drawReading(on target: Canvas) {
        guard let r = reading else { return }
        if let moon = QuantumMoon.at(.folders) ? chrome(on: target, layout: layout).moonRect() : nil { readingAnchor = moon }
        guard let anchor = readingAnchor else { return }
        r.place(moon: anchor, width: Float(clientWidth), scale: scale, canvas: target)
        r.draw(on: target)
    }

    // MARK: - Touch

    /// Wheel movement over a tab's pages not yet a whole line.
    private var pageWheelRemainder: Double = 0

    /// A finger on the screen, held back from being a press until it's known to be a tap rather than a drag.
    private var touch: TouchScroll?

    /// A finger dragged scrolls what's under it (see `TouchScroll`), and a tap clicks. True when it's taken the message.
    private func touchMouse(_ message: UINT, _ lParam: LPARAM) -> Bool {
        switch message {
        case Win.WM_LBUTTONDOWN where TouchScroll.fromTouch:
            let (x, y) = clientPoint(lParam)
            if let t = stripTouchStart(x: x, y: y, lParam: lParam) {
                stripTouch = t
                SetCapture(hwnd)
                return true
            }
            guard let (stepPixels, apply) = touchTarget(x: x, y: y, lParam: lParam) else { return false }
            touch = TouchScroll(at: lParam, stepPixels: stepPixels, apply: apply, sideways: touchSideways(x: x, y: y))
            SetCapture(hwnd)
            return true
        case Win.WM_MOUSEMOVE:
            if stripTouch != nil {
                stripTouchMoved(lParam)
                return true
            }
            guard touch != nil else { return false }
            touch!.moved(to: lParam, slop: 8 * scale)
            invalidate()
            return true
        case Win.WM_LBUTTONUP:
            if let t = stripTouch {
                stripTouch = nil
                stripTouchEnded(t, lParam)
                return true
            }
            guard let t = touch else { return false }
            touch = nil
            ReleaseCapture()
            if !t.dragging {
                clientMouse(Win.WM_LBUTTONDOWN, Win.MK_LBUTTON, t.start)
                clientMouse(Win.WM_LBUTTONUP, 0, t.start)
            }
            return true
        default:
            return false
        }
    }

    /// A finger on a strip of sub-tabs, which is told apart by which way it goes first. Up or down from a sub-tab picks it
    /// up, to drag to the tab bar or the other column. Sideways on the active sub-tab (or on any, when they all fit, as
    /// there's nothing to scroll) picks it up to put it somewhere else along the strip. Sideways anywhere else scrolls the
    /// strip, when its sub-tabs don't all fit. Not moving, it's a tap.
    private enum StripGesture { case undecided, drag, scroll, none }
    private struct StripTouch {
        let pane: TerminalPane
        let index: Int?
        let start: LPARAM
        let x: Float, y: Float
        var lastX: Float
        var gesture = StripGesture.undecided
    }
    private var stripTouch: StripTouch?

    /// A finger going down on a sub-tab, or between them; not on a close button, an arrow or the terminal button, which a
    /// finger taps as a mouse clicks.
    private func stripTouchStart(x: Float, y: Float, lParam: LPARAM) -> StripTouch? {
        guard !panes.isEmpty, dialog == nil, menu == nil, palette == nil, sheet == nil, layout.part(atX: x, y: y) == .terminal else { return nil }
        let under = pane(atX: x)
        guard let strip = editorStrip(for: under), strip.strip.contains(x, y) else { return nil }
        switch strip.part(atX: x, y: y) {
        case .tab(let i)?: return StripTouch(pane: under, index: i, start: lParam, x: x, y: y, lastX: x)
        case nil: return StripTouch(pane: under, index: nil, start: lParam, x: x, y: y, lastX: x)
        default: return nil
        }
    }

    private func stripTouchMoved(_ lParam: LPARAM) {
        guard var t = stripTouch else { return }
        let (x, y) = clientPoint(lParam)
        if t.gesture == .undecided {
            let dx = x - t.x, dy = y - t.y
            guard max(abs(dx), abs(dy)) >= 8 * scale else { return }
            let overflows = editorStrip(for: t.pane)?.overflows ?? false
            if let i = t.index, abs(dy) > abs(dx) || i == t.pane.activeEditor || !overflows {
                t.gesture = .drag
                if t.pane !== activePane, let k = panes.firstIndex(where: { $0 === t.pane }) { activate(k) }
                var press = (pane: t.pane, index: i, x: t.x, y: t.y, dragging: false)
                beginStripDrag(&press)
            } else {
                t.gesture = overflows ? .scroll : .none
            }
            t.lastX = x
        }
        switch t.gesture {
        case .drag: _ = stripDragMouse(Win.WM_MOUSEMOVE, x: x, y: y)
        case .scroll:
            // The sub-tabs follow the finger.
            scrollStrip(t.pane, by: t.lastX - x)
            t.lastX = x
        default: break
        }
        stripTouch = t
    }

    private func stripTouchEnded(_ t: StripTouch, _ lParam: LPARAM) {
        let (x, y) = clientPoint(lParam)
        switch t.gesture {
        case .undecided:
            ReleaseCapture()
            clientMouse(Win.WM_LBUTTONDOWN, Win.MK_LBUTTON, t.start)
            clientMouse(Win.WM_LBUTTONUP, 0, t.start)
        case .drag:
            _ = stripDragMouse(Win.WM_LBUTTONUP, x: x, y: y)
        default:
            ReleaseCapture()
        }
        invalidate()
    }

    /// What a finger at a point would scroll: how far it moves per step, and the step. Nil where nothing scrolls (the tab
    /// bar, the status bar, a question, a strip of sub-tabs), so a finger there presses and drags as a mouse would.
    /// What a finger moving across scrolls, where something does: a file's long lines (unwrapped), a column at a time,
    /// and the sidebar's long names, a pixel at a time.
    private func touchSideways(x: Float, y: Float) -> TouchScroll.Axis? {
        guard !panes.isEmpty, dialog == nil, menu == nil, palette == nil, sheet == nil else { return nil }
        let part = layout.part(atX: x, y: y)
        if part == .leftSidebar || part == .rightSidebar {
            let isLeft = part == .leftSidebar
            return TouchScroll.Axis(stepPixels: 1) { [weak self] steps in
                guard let self else { return }
                if (isLeft ? self.left : self.right).scrollSideways(by: -Float(steps)) { self.invalidate() }
            }
        }
        guard part == .terminal else { return nil }
        let under = pane(atX: x)
        guard let page = editorSplit(for: under).page, page.contains(x, y), let file = under.panel as? FileEditorPanel else { return nil }
        return TouchScroll.Axis(stepPixels: canvas.metrics.cellWidth) { [weak file] steps in file?.scrollSideways(columns: -steps) }
    }

    private func touchTarget(x: Float, y: Float, lParam: LPARAM) -> (Float, (Int) -> Void)? {
        guard !panes.isEmpty, dialog == nil else { return nil }
        // A sheet scrolls nothing behind it (its menu, when one's open over it, does).
        if sheet != nil, menu == nil { return nil }
        if let menu {
            guard menu.frame.contains(x, y) else { return nil }
            return (1, { [weak self] in self?.menu?.scrollBy(-Float($0)) })
        }
        if palette != nil { return ((34 * scale).rounded(), { [weak self] in self?.palette?.scroll(by: -$0) }) }
        let part = layout.part(atX: x, y: y)
        if part == .leftSidebar || part == .rightSidebar {
            let isLeft = part == .leftSidebar
            // On the row that's selected already, a finger picks it up to drag, as a mouse would: tap a file, then drag
            // it. Anywhere else, the list scrolls.
            let sidebar = isLeft ? left : right, l = sidebarLayout(sidebar)
            if let i = l.visibleRow(atY: y).map({ $0 + sidebar.tree.scrollTop }), sidebar.tree.rows.indices.contains(i),
               sidebar.tree.rows[i].entry.path == sidebar.tree.selection { return nil }
            return ((22 * scale).rounded(), { [weak self] steps in
                guard let self else { return }
                let sidebar = isLeft ? self.left : self.right
                sidebar.tree.scroll(by: -steps, rowsShowing: self.sidebarLayout(sidebar).rowsShowing)
            })
        }
        guard part == .terminal else { return nil }
        let under = pane(atX: x), split = editorSplit(for: under)
        if let editor = split.editor, editor.contains(x, y) || !split.showsTerminal {
            guard let page = split.page, page.contains(x, y), under.panel != nil else { return nil }
            return (under.lineHeight, { [weak self, weak under] lines in
                guard let self, let under, let panel = under.panel, let page = self.editorSplit(for: under).page else { return }
                panel.scroll(lines: lines, x: x, y: y, in: page, scale: self.scale)
            })
        }
        return (under.lineHeight, { [weak under] in under?.touchScroll(lines: $0, at: lParam) })
    }

    /// A press in a field the window owns (a name being typed, a rename in the sidebar, a dropdown's search box) and the
    /// drag from it: the caret where it lands, selecting as it's dragged, as in any text field. True when it's taken.
    private var windowFieldMouse = FieldMouse()
    private var windowFieldDragging: String?

    private func fieldMouse(_ message: UINT, x: Float, y: Float) -> Bool {
        func edit(_ id: String, _ change: (inout TextFieldState) -> Void) {
            switch id {
            case "name":
                guard var current = naming else { return }
                change(&current.field)
                naming = current
            case "rename": editingSidebar?.tree.updateEditing(change)
            case "menu": menu?.editSearch(change)
            default:
                // A page's own field: git's commit message or its graph's search.
                for pane in visiblePanes {
                    let taken = (pane.panel as? GitChangesPanel)?.editField(id, change) ?? (pane.panel as? GitGraphPanel)?.editField(id, change) ?? false
                    guard taken else { continue }
                    // Its page takes the keyboard, as a press on it would.
                    if pane !== activePane, let i = panes.firstIndex(where: { $0 === pane }) { activate(i) }
                    if !pane.editorFocused { setEditorFocus(true, in: pane) }
                    break
                }
            }
            invalidate()
        }
        switch message {
        case Win.WM_LBUTTONDOWN, Win.WM_LBUTTONDBLCLK:
            guard let field = DrawnFields.at(x: x, y: y, on: canvas) else { return false }
            let shift = isDown(Win.VK_SHIFT)
            edit(field.id) { windowFieldMouse.press(&$0, x: x, y: y, in: field.rect, painter: field.painter, shift: shift) }
            windowFieldDragging = field.id
            SetCapture(hwnd)
            restartBlink()
            return true
        case Win.WM_MOUSEMOVE:
            guard let id = windowFieldDragging, let field = DrawnFields.named(id, on: canvas) else { return false }
            var dragged = false
            edit(id) { dragged = windowFieldMouse.drag(&$0, x: x, in: field.rect, painter: field.painter) }
            if !dragged { windowFieldDragging = nil }
            return dragged
        case Win.WM_LBUTTONUP:
            guard windowFieldDragging != nil else { return false }
            windowFieldDragging = nil
            windowFieldMouse.release()
            ReleaseCapture()
            return true
        default:
            return false
        }
    }

    private func clientMouse(_ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) {
        guard !panes.isEmpty else { return }
        let (x, y) = clientPoint(lParam)
        if message != Win.WM_MOUSEMOVE { lastInput = Date() }
        if moonMouse(message, x: x, y: y) { return }
        if dialog != nil {
            dialogMouse(message, x: x, y: y)
            return
        }
        if let sheet {
            // A menu opened from it (its dropdown) first; else the sheet takes every press, over the card or not.
            if menu != nil { menuMouse(message, x: x, y: y); return }
            sheet.mouse(message, x: x, y: y, shift: isDown(Win.VK_SHIFT))
            if message == Win.WM_LBUTTONDOWN { SetCapture(hwnd) } else if message == Win.WM_LBUTTONUP { ReleaseCapture() }
            return
        }
        if fieldMouse(message, x: x, y: y) { return }
        // The scrollbars, over whatever they scroll; not over an edge that resizes (a sidebar's, the line between columns),
        // which wins, nor while one's being dragged.
        var barsChanged = false
        let wasDragging = ScrollBars.isDragging
        let edgePart = layout.part(atX: x, y: y)
        let onEdge = draggingEdge != nil || draggingEditorLine != nil || edgePart == .leftEdge || edgePart == .rightEdge || edgePart == .columnDivider
        if (!onEdge || wasDragging), ScrollBars.mouse(message, x: x, y: y, on: canvas, redraw: &barsChanged) {
            if !wasDragging && ScrollBars.isDragging { SetCapture(hwnd) }
            if wasDragging && !ScrollBars.isDragging { ReleaseCapture() }
            invalidate()
            return
        }
        if barsChanged { invalidate() }
        if menu == nil, palette == nil, !notices.isEmpty,
           notices.mouse(message, x: x, y: y, canvas: canvas, windowWidth: Float(clientWidth), top: layout.tabBarHeight, scale: scale) {
            invalidate()
            return
        }
        if CornerNoticeStack.changed { invalidate() }
        if menu == nil, palette == nil, dialog == nil, agentsPill.mouse(message, x: x, y: y) {
            if message == Win.WM_LBUTTONDOWN { SetCapture(hwnd) } else if message == Win.WM_LBUTTONUP { ReleaseCapture() }
            return
        }
        if menu == nil, palette == nil, dialog == nil, promptPanel.mouse(message, x: x, y: y) {
            if message == Win.WM_LBUTTONDOWN { SetCapture(hwnd) } else if message == Win.WM_LBUTTONUP { ReleaseCapture() }
            return
        }
        if menu == nil, palette == nil, dialog == nil, showsEdgeStrip, edgeStrip.mouse(message, x: x, y: y) { return }
        if menu != nil {
            menuMouse(message, x: x, y: y)
            return
        }
        if palette != nil {
            paletteMouse(message, x: x, y: y)
            return
        }
        let part = layout.part(atX: x, y: y)
        // The line between a tab's pages and its terminal, while it's dragged, wherever the pointer goes.
        if draggingEditorLine != nil {
            // Where two dividers meet, both move (see `junction`).
            if draggingEdge != nil { _ = sidebarMouse(message, part: part, x: x, y: y) }
            _ = editorMouse(message, part: part, x: x, y: y)
            return
        }
        // A click anywhere but the name being typed keeps it and ends the typing, as on the Mac.
        let presses = [Win.WM_LBUTTONDOWN, Win.WM_RBUTTONDOWN, Win.WM_MBUTTONDOWN, Win.WM_LBUTTONDBLCLK]
        if naming != nil, presses.contains(message), !isOnNameField(part), !isOnSidebarTitleField(x: x, y: y) {
            finishNaming(commit: true)
        }
        // Likewise a name typed in a sidebar.
        if let sidebar = editingSidebar, presses.contains(message) {
            let l = sidebarLayout(sidebar)
            let onField = sidebar.tree.editingRow.map { l.row($0 - sidebar.tree.scrollTop).contains(x, y) } ?? false
            if !onField { finishSidebarEdit(commit: true) }
        }
        if tabDragMouse(message, x: x, y: y) { return }
        if stripDragMouse(message, x: x, y: y) { return }
        if chipDragMouse(message, x: x, y: y) { return }
        if part == .statusBar && !terminalHasMouse && statusBarMouse(message, x: x, y: y) { return }
        // Off the status bar, nothing on it is hovered any more; and whatever was (a button there, a tab) lets go as the
        // pointer moves on, before the sidebar or a page takes the move and returns, as they do.
        if part != .statusBar && (hoveredCrumb != nil || hoveredGit != nil || themeHovered || extensionsHovered || tileHovered != nil) {
            hoveredCrumb = nil
            hoveredGit = nil
            themeHovered = false
            extensionsHovered = false
            tileHovered = nil
            invalidate()
        }
        if message == Win.WM_MOUSEMOVE {
            setHovered(part, nonClient: false)
            // Off a terminal, its code boxes' Copy buttons go (each shows only while the pointer's over its box).
            for p in visiblePanes where !(part == .terminal && p === pane(atX: x)) { p.mouseLeftBoxes() }
        }
        if sidebarMouse(message, part: part, x: x, y: y) { return }
        if part == .terminal && !terminalHasMouse && lostBarMouse(message, x: x, y: y) { return }
        if part == .terminal && !terminalHasMouse && pane(atX: x).findMouse(message, x: x, y: y) {
            if message == Win.WM_LBUTTONDOWN { focusTerminal() }
            invalidate()
            return
        }
        let under = pane(atX: x)
        // The pages above a tab's terminal, their strip, and the line between.
        if editorMouse(message, part: part, x: x, y: y) { return }
        if message == Win.WM_LBUTTONDOWN || message == Win.WM_RBUTTONDOWN || message == Win.WM_MBUTTONDOWN || message == Win.WM_LBUTTONDBLCLK {
            terminalHasMouse = part == .terminal
            if part == .terminal {
                // A press in the other column gives it the keyboard.
                if under !== activePane, let i = panes.firstIndex(where: { $0 === under }) { activate(i) }
                setEditorFocus(false, in: under)
                focusTerminal()
            }
        }
        if terminalHasMouse || (part == .terminal && message != Win.WM_MBUTTONUP && message != Win.WM_LBUTTONUP) {
            if message == Win.WM_MOUSEMOVE { setHovered(.terminal, nonClient: false) }
            (terminalHasMouse ? activePane : under).mouse(message, wParam, lParam)
            if message == Win.WM_LBUTTONUP || message == Win.WM_RBUTTONUP || message == Win.WM_MBUTTONUP { terminalHasMouse = false }
            return
        }
        switch message {
        case Win.WM_MOUSEMOVE:
            setHovered(part, nonClient: false)
        case Win.WM_LBUTTONDBLCLK:
            // Double-clicking a tab renames it, as on the Mac.
            if case .tab(let i) = part, panes.indices.contains(i) {
                tabPress = nil
                beginNaming(.tab(panes[i].id), text: panes[i].customTitle ?? "")
            }
        case Win.WM_LBUTTONDOWN:
            if case .tab(let i) = part {
                let ctrl = isDown(Win.VK_CONTROL), shift = isDown(Win.VK_SHIFT)
                if ctrl || shift {
                    pick(i, range: shift)
                } else {
                    clearPicked()
                    selectTab(i)
                    tabPress = (i, x - layout.tab(i).x, x, false)
                }
            }
            if case .chip(let first) = part, let g = panes[first].group, let chip = layout.chip(first) {
                chipPress = (g, x - chip.x, x, false)
            }
            if part == .scrollLeft { scrollTabs(by: -layout.tabViewport.width * 0.75) }
            if part == .scrollRight { scrollTabs(by: layout.tabViewport.width * 0.75) }
            if part == .rightScrollLeft { scrollTabs(by: -layout.tabViewport(column: 1).width * 0.75, column: 1) }
            if part == .rightScrollRight { scrollTabs(by: layout.tabViewport(column: 1).width * 0.75, column: 1) }
            pressed = part
        case Win.WM_LBUTTONUP:
            if part == pressed {
                switch part {
                case .tabClose(let i): closeTab(i)
                case .newTab: newTab(column: 0)
                case .newTabRight: newTab(column: 1)
                case .closeSplit: closeSplit()
                case .chip(let first): if let g = panes[first].group { setCollapsed(g, !g.collapsed) }
                case .flower: SettingsWindow.shared.show(Updater.shared.needsAttention ? .system : nil)
                case .toggleLeft: toggleSidebar(left)
                case .hosts: showHostsMenu()
                case .shell: showShellMenu()
                case .keepAwake: showKeepAwakeMenu()
                case .toggleRight: toggleSidebar(right)
                default: break
                }
            }
            pressed = nil
        case Win.WM_MBUTTONUP:
            if case .tab(let i) = part { closeTab(i) } else if case .tabClose(let i) = part { closeTab(i) }
        case Win.WM_RBUTTONUP:
            if case .tab(let i) = part { showTabMenu(i, at: x, y: y + 4 * scale) }
            if case .tabClose(let i) = part { showTabMenu(i, at: x, y: y + 4 * scale) }
            if case .chip(let first) = part, let g = panes[first].group { showGroupMenu(g, at: x, y: y + 4 * scale) }
            // Right-click on +: which shell the new tab runs.
            if part == .newTab { showNewTabShells(column: 0) }
            if part == .newTabRight { showNewTabShells(column: 1) }
            if part == .shell { showShellMenu() }
        default: break
        }
        invalidate()
    }

    // MARK: - Sidebars

    /// A sidebar's width: what it's been dragged to, up to what leaves the terminal some room.
    private func sidebarWidth(_ sidebar: FileSidebar) -> Float {
        let other = sidebar === left ? right : left
        let taken = other.isVisible ? other.width * scale : 0
        let room = max(Float(clientWidth) - taken - 300 * scale, 160 * scale)
        return min(sidebar.width * scale, room).rounded()
    }

    private func sidebarLayout(_ sidebar: FileSidebar) -> SidebarLayout {
        SidebarLayout(area: sidebar === left ? leftSidebarArea : layout.rightSidebar, scale: scale, tabsHeight: sidebar.tabs.shows ? FilesTabs.height : 0)
    }

    private func drawSidebars(on target: Canvas, layout l: WindowLayout) {
        let home = ProcessInfo.userFolder
        for (sidebar, visible, area, edge) in [(left, l.leftSidebar, leftSidebarArea, l.leftWidth - 1), (right, l.rightSidebar, l.rightSidebar, l.rightSidebar.x)] where visible.width > 0 {
            // Each follows its own column's tab.
            let pane = panes.isEmpty ? nil : self.pane(for: sidebar)
            let folder = pane?.terminal.cwd, remoteHome = pane?.remote?.home, sshHost = pane?.sshHost, status = pane?.remoteStatus
            sol_canvas_push_clip(target.raw, visible.x, visible.y, visible.width, visible.height)
            let onHost = sidebar.tree.root.map(AnyPath.isUnix) ?? false
            let showsStatus = sidebar.stays == nil && status != nil
            if let pane { settleTabs(sidebar, pane) }
            // Moved to another folder: its git letters come at once rather than at the next look.
            if sidebar.tree.root != sidebar.gitRoot && !sidebar.gitRunning { refreshSidebarGit(sidebar) }
            var view = SidebarView(canvas: target, sidebar: sidebar,
                                   layout: SidebarLayout(area: area, scale: scale, tabsHeight: sidebar.tabs.shows ? FilesTabs.height : 0), terminalFolder: folder,
                                   home: onHost ? remoteHome : home, host: onHost || showsStatus ? sshHost : nil, status: showsStatus ? status : nil)
            view.tabName = pane?.customTitle
            if case .sidebarTab(let id, let isLeft)? = naming?.target, isLeft == (sidebar === left), id == pane?.id {
                view.titleField = (naming!.field, naming!.placeholder)
            }
            // The left one switches between its files and its agents (the Agents side, under its title row).
            view.showsModeSwitch = sidebar === left
            view.groupChip = pane?.group.map { g in (ProjectBook.project(for: g)?.name ?? g.name, g.color.rgb) }
            view.agentsDot = sidebar === left && !TabLights.lit.isEmpty && panes.contains { $0.attention != nil && AgentRail.listed($0, for: pane, in: self) }
            view.draw()
            let side = sidebar === left ? left.side() : 0
            if side > 0 {
                var rail = SidebarModeSwitch.rail(SidebarLayout(area: area, scale: scale))
                rail.x += ((1 - side) * area.width).rounded()
                agentRail.draw(on: target, area: rail, scale: scale, window: self, active: pane)
            }
            sol_canvas_pop_clip(target.raw)
            sol_canvas_fill_rect(target.raw, edge, visible.y, 1, visible.height, TerminalPalette.foreground, 0.10)
        }
    }

    func runOnWindowThreadPublic(_ work: @escaping () -> Void) { runOnWindowThread(work) }

    /// Runs `work` on the thread with the message loop. From any thread.
    private func runOnWindowThread(_ work: @escaping () -> Void) {
        runLock.lock()
        runQueue.append(work)
        runLock.unlock()
        PostMessageW(hwnd, Win.WM_RUN, 0, 0)
    }

    private func listInBackground(_ folder: String, for sidebar: FileSidebar) {
        // A folder on an ssh host is listed over the tab's own connection to it.
        if AnyPath.isUnix(folder) {
            guard let remote = panes.isEmpty ? nil : pane(for: sidebar).remote else { return }
            remote.list(folder) { [weak self, weak sidebar] entries in
                self?.runOnWindowThread {
                    guard let self, let sidebar else { return }
                    if sidebar.tree.receive(folder, entries) { self.invalidate() }
                }
            }
            return
        }
        startThread { [weak self, weak sidebar] in
            let entries = FileSidebar.list(folder)
            self?.runOnWindowThread {
                guard let self, let sidebar else { return }
                if sidebar.tree.receive(folder, entries) { self.invalidate() }
            }
        }
    }

    /// Shows the terminal's folder in the sidebars that aren't pinned.
    private func followTerminalFolder() {
        guard !panes.isEmpty else { return }
        for sidebar in [left, right] where sidebar.isVisible && sidebar.stays == nil && (sidebar === left || rightIsShowing) {
            // Over ssh, the host's folder once the sidebar's connection is up; this machine's otherwise.
            let pane = self.pane(for: sidebar)
            let local = pane.sshArguments == nil ? pane.terminal.cwd ?? ProcessInfo.processInfo.environment["USERPROFILE"] : nil
            guard let folder = pane.remoteFolder ?? local else { continue }
            guard folder != sidebar.followed || sidebar.tree.root == nil else { continue }
            sidebar.followed = folder
            sidebar.tree.setRoot(folder)
        }
    }

    /// Files change behind the sidebars' backs, so they look again every few seconds while they're showing.
    private func lookForChanges() {
        // Minimized, nothing of this shows, and each look runs git and lists every open folder: left until it's back, and
        // then done at once. (Settings still follow their file: they're for more than what shows.)
        let minimized = IsIconic(hwnd)
        guard Date().timeIntervalSince(lastLook) > 3 || (owesLook && !minimized) else { return }
        lastLook = Date()
        owesLook = minimized
        if minimized { return AppSettings.shared.reloadIfChanged() }
        for sidebar in [left, right] where sidebar.isVisible {
            sidebar.tree.refresh()
            leaveGoneFolder(sidebar)
            refreshSidebarGit(sidebar)
            // Repositories' pills on their folders are off for now, as on the Mac (see `sidebarRepoPills`).
            refreshSidebarRepos(sidebar)
        }
        visiblePanes.forEach { refreshGit($0) }
        AppSettings.shared.reloadIfChanged()
    }

    /// Reads `git status` for a sidebar's folder again (on this PC, or the ssh host it shows), for its rows' letters:
    /// at once when it's moved to another folder, else every 10 seconds, as the Mac's.
    private func refreshSidebarGit(_ sidebar: FileSidebar, now: Bool = false) {
        guard let root = sidebar.tree.root else { return }
        let moved = root != sidebar.gitRoot
        guard !sidebar.gitRunning, moved || now || Date().timeIntervalSince(sidebar.gitCheckedAt) > 10 else { return }
        let onHost = AnyPath.isUnix(root)
        let connection = onHost ? remote(for: sidebar) : nil
        if onHost && connection == nil { return }
        sidebar.gitRunning = true
        sidebar.gitCheckedAt = Date()
        GitPlace(dir: root, remote: connection).run(SidebarGitStatus.script, timeout: 15) { [weak self, weak sidebar] status, out, _ in
            let next = status == 0 ? SidebarGitStatus(output: out, root: root) : nil
            self?.runOnWindowThread {
                guard let self, let sidebar else { return }
                sidebar.gitRunning = false
                guard sidebar.tree.root == root else {
                    self.refreshSidebarGit(sidebar)
                    return
                }
                if next != sidebar.git || sidebar.gitRoot != root {
                    sidebar.git = next
                    sidebar.gitRoot = root
                    sidebar.tree.reshow()
                    self.invalidate()
                }
            }
        }
    }

    static let sidebarRepoPills = false

    /// Looks for repositories under a sidebar's folder again, for the badges on their folders: at once for a new folder,
    /// then at most every 20 seconds (a minute over ssh), as the Mac's.
    private func refreshSidebarRepos(_ sidebar: FileSidebar) {
        guard Self.sidebarRepoPills, let root = sidebar.tree.root, !sidebar.reposRunning else { return }
        let moved = root != sidebar.reposRoot, onHost = AnyPath.isUnix(root)
        guard moved || Date().timeIntervalSince(sidebar.reposCheckedAt) > (onHost ? 60 : 20) else { return }
        let connection = onHost ? remote(for: sidebar) : nil
        if onHost && connection == nil { return }
        if moved { sidebar.repos = [:]; sidebar.reposRoot = nil }
        sidebar.reposRunning = true
        sidebar.reposCheckedAt = Date()
        RepoScanner.scan(GitPlace(dir: root, remote: connection), maxAge: onHost ? 60 : 20, post: { [weak self] in self?.runOnWindowThread($0) }) { [weak self, weak sidebar] found in
            guard let self, let sidebar else { return }
            sidebar.reposRunning = false
            guard sidebar.tree.root == root else { return self.refreshSidebarRepos(sidebar) }
            let next = Dictionary(found.map { (FileSidebar.repoKey($0.path), $0) }, uniquingKeysWith: { a, _ in a })
            guard next != sidebar.repos || sidebar.reposRoot != root else { return }
            sidebar.repos = next
            sidebar.reposRoot = root
            self.invalidate()
        }
    }

    private func saveSidebarPlace(to pane: TerminalPane) {
        // On someone else's files for now: it's the tab's own place that's kept, with what's been opened since.
        var tree = left.beforePick ?? left.tree.place
        tree.expanded = left.tree.expanded
        pane.sidebarPlace = SidebarPlace(tree: tree, pinned: left.pinned, followed: left.followed, mode: left.mode)
    }

    /// Puts the left sidebar where this tab had it. A tab that hasn't had it yet starts unpinned, following its terminal,
    /// on Files or Agents as the sidebar is (its own once it's left).
    private func restoreSidebarPlace(from pane: TerminalPane) {
        (left.picked, left.beforePick) = (nil, nil)
        guard let place = pane.sidebarPlace else {
            left.pinned = nil
            left.followed = nil
            return
        }
        left.pinned = place.pinned
        left.followed = place.followed
        left.tree.restore(place.tree)
        // Its own Files or Agents, put straight in place (the glide is for choosing one).
        if let mode = place.mode { left.setMode(mode) }
    }

    /// A tab's chat was filtered to a worker (ChatController.focus), or to everyone again: its Files side and folder path
    /// go along.
    func followChat(_ pane: TerminalPane) {
        guard visiblePanes.contains(where: { $0 === pane }) else { return }
        goToChatsPlace(pane)
        filesChanged()
    }

    // MARK: Whose files show (FilesTabs)

    /// The project a tab's in, for whose files its sidebar can show: not over ssh, whose folders are the host's.
    private func project(of pane: TerminalPane) -> ProjectInfo? {
        pane.sshArguments == nil ? ProjectBook.project(of: pane) ?? ProjectBook.project(for: pane.group) : nil
    }

    /// The tab each column last showed, for whose files show to start from its own on going to another.
    private var pickTabs: [Int: UInt] = [:]

    /// A tab just gone to shows its own files, or those of the worker its chat is filtered to; and each sidebar shows those
    /// its tab has picked.
    private func settlePicks() {
        guard !panes.isEmpty else { return }
        for pane in visiblePanes where pickTabs[isSplit ? pane.column : 0] != pane.id {
            pickTabs[isSplit ? pane.column : 0] = pane.id
            pane.pickedFolder = nil
            goToChatsPlace(pane)
        }
        if !isSplit { pickTabs[1] = nil }
        showPick(left)
        if rightIsShowing { showPick(right) }
        // A folder just picked: its branch.
        for pane in visiblePanes where pane.pickedGit.map({ $0.key == nil }) == true { refreshGit(pane) }
    }

    /// The sidebar on the folder its tab has picked, or back on the tab's own (its pin's, else the terminal's).
    private func showPick(_ sidebar: FileSidebar) {
        // (Between tabs, it's still the last one's: the next one's place comes first.)
        guard sidebar !== left || leftOwner === leftActivePane else { return }
        let want = pane(for: sidebar).pickedFolder
        guard want != sidebar.picked else { return }
        if sidebar.picked == nil { sidebar.beforePick = sidebar.tree.place }
        sidebar.picked = want
        if let want { return sidebar.tree.setRoot(want) }
        sidebar.beforePick = nil
        sidebar.followed = nil
        if let pinned = sidebar.pinned { sidebar.tree.setRoot(pinned) } else { followTerminalFolder() }
    }

    /// A tab's pick changed: its sidebar, the folder path and the branch go there.
    private func filesChanged() {
        settlePicks()
        followTerminalFolder()
        invalidate()
    }

    /// To the folder of the worker `pane`'s chat is filtered to, or with everyone back to the tab's own.
    private func goToChatsPlace(_ pane: TerminalPane) {
        guard let name = pane.chat.focus, let p = project(of: pane), let cwd = pane.terminal.cwd else { pane.pickedFolder = nil; return }
        let places = ProjectPlaces.of(p)
        guard let to = places.firstIndex(where: { $0.name == name }) else { pane.pickedFolder = nil; return }
        // Where it was when last asked, meanwhile.
        if let had = pane.chatsPlace, had.worker == name, had.from == cwd { pane.pickedFolder = had.folder }
        let before = pane.pickedFolder
        var later = false
        counterpart(of: cwd, in: places, to: to) { [weak self, weak pane] there in
            guard let pane, pane.chat.focus == name, pane.terminal.cwd == cwd else { return }
            let folder = FilePlaces.key(there) == FilePlaces.key(ProjectPlaces.long(cwd)) ? nil : there
            pane.chatsPlace = (name, cwd, folder)
            // (Not over a tab picked in Files since.)
            guard pane.pickedFolder == before, folder != before else { return }
            pane.pickedFolder = folder
            if later { self?.filesChanged() }
        }
        later = true
    }

    /// The same folder in another of the places, looked for off the window's thread (at once for a place's top folder).
    private func counterpart(of path: String, in places: [FilePlace], to i: Int, then: @escaping (String) -> Void) {
        let path = ProjectPlaces.long(path)
        guard let at = FilePlaces.owner(of: path, in: places), FilePlaces.inside(path, places[at].folder) != "" else {
            return then(FilePlaces.counterpart(of: path, in: places, to: i) { _ in false })
        }
        startThread { [weak self] in
            let there = FilePlaces.counterpart(of: path, in: places, to: i) { p in
                var folder: ObjCBool = false
                return FileManager.default.fileExists(atPath: p, isDirectory: &folder) && folder.boolValue
            }
            self?.runOnWindowThread { then(there) }
        }
    }

    /// A tab of Files' clicked: the folder shown, as it is in that one's, with the same folders open in it. The terminal's own
    /// folder is followed as ever; another's shows until you go back, or to another tab.
    private func showFiles(of i: Int, _ sidebar: FileSidebar) {
        let places = sidebar.tabs.places, pane = self.pane(for: sidebar)
        guard places.indices.contains(i), i != sidebar.tabs.current else { return }
        let from = sidebar.tabs.current, root = sidebar.tree.root
        let go = { [weak self, weak sidebar, weak pane] (folder: String) in
            guard let self, let sidebar, let pane, self.pane(for: sidebar) === pane, sidebar.tree.root == root else { return }
            if let from { sidebar.tree.expand(FilePlaces.moved(Set(sidebar.tree.expanded.map(ProjectPlaces.long)), in: places, from: from, to: i)) }
            let own = pane.terminal.cwd.map { FilePlaces.key(ProjectPlaces.long($0)) == FilePlaces.key(folder) } ?? false
            if own, sidebar.picked == nil, sidebar.pinned != nil { return self.unpin(sidebar) }
            // (Gone up from it by hand, and not picked: back to it.)
            if own, sidebar.picked == nil { sidebar.followed = nil }
            pane.pickedFolder = own ? nil : folder
            self.filesChanged()
        }
        if let root, from != nil { counterpart(of: root, in: places, to: i, then: go) } else { go(places[i].folder) }
    }

    /// The list at the end of the tabs' row.
    private func listFiles(_ sidebar: FileSidebar) {
        let l = sidebarLayout(sidebar), tabs = sidebar.tabs
        let items = tabs.listItems { [weak self, weak sidebar] i in if let sidebar { self?.showFiles(of: i, sidebar) } }
        openMenu(items, x: l.area.x + 8 * scale, y: l.tabs.y + 28 * scale, above: false, search: tabs.places.count > 8 ? "Search" : nil, minWidth: l.area.width - 16 * scale)
        tabs.listOpen = true
        menu?.onClose = { [weak tabs] in tabs?.listOpen = false }
    }

    /// The tabs over a sidebar's tree say whose its folder is: the project's places, and where the tree is in them.
    private func settleTabs(_ sidebar: FileSidebar, _ pane: TerminalPane) {
        let local = sidebar.tree.root.map { !AnyPath.isUnix($0) } ?? false
        let places = local ? project(of: pane).map(ProjectPlaces.of) ?? [] : []
        if places.isEmpty, sidebar.tabs.places.isEmpty { return }
        let seen = sidebar !== left || left.mode == .files
        sidebar.tabs.show(places, root: sidebar.tree.root, home: ProcessInfo.userFolder, glides: seen && sidebar.tabs.shows && animatesSidebars)
        if sidebar.tabs.isGliding { _ = SetTimer(hwnd, Self.promptPanelTimer, 16, nil) }
    }

    /// The folder shown is gone (a worker merged or discarded, its worktree removed): back to the tab's own.
    private func leaveGoneFolder(_ sidebar: FileSidebar) {
        guard sidebar.tree.rootFailed, let root = sidebar.tree.root, !AnyPath.isUnix(root), sidebar.stays != nil,
              sidebar.tabs.current != nil || root.lowercased().contains("\\.claude\\worktrees\\") else { return }
        startThread { [weak self, weak sidebar] in
            guard !FileManager.default.fileExists(atPath: root) else { return }
            self?.runOnWindowThread {
                guard let self, let sidebar, sidebar.tree.root == root else { return }
                if sidebar.picked != nil {
                    self.pane(for: sidebar).pickedFolder = nil
                    self.filesChanged()
                } else {
                    self.unpin(sidebar)
                }
            }
        }
    }

    /// Files or Agents picked on the left sidebar's switch (shown, if it was hidden): kept with the tab it shows.
    func setSidebarMode(_ mode: SidebarMode) {
        if !left.isVisible { toggleSidebar(left) }
        guard mode != left.mode else { return }
        if animatesSidebars { left.mode = mode } else { left.setMode(mode) }
        if !panes.isEmpty { saveSidebarPlace(to: leftActivePane) }
        agentRail.leave()
        _ = SetTimer(hwnd, Self.promptPanelTimer, 16, nil)
        invalidate()
    }

    var sidebarMode: SidebarMode { left.mode }
    /// For tests: which side the left sidebar shows that many seconds from now (see `FileSidebar.side`).
    func sidebarSideForTest(after t: Double) -> Float { left.side(now: Date().addingTimeInterval(t)) }
    var leftSidebarVisible: Bool { left.isVisible }
    /// For tests: shows the left sidebar (or hides it).
    func showLeftSidebarForTest(_ on: Bool) { if left.isVisible != on { toggleSidebar(left) } }

    private func toggleSidebar(_ sidebar: FileSidebar) {
        // The right sidebar is the right column's: there's none without a split.
        guard sidebar === left || isSplit else { return }
        if sidebar === left && left.stepsAside {
            // Stepped aside for a page: shown over it, for that page only (and shown for good if it was hidden anyway).
            sidebarShownOverPage = true
            left.stepsAside = false
            left.chosen = true
        } else {
            sidebar.isVisible.toggle()
        }
        if !sidebar.isVisible && sidebar.isFocused { focusTerminal() }
        // The terminals are sized once, at the end of the slide.
        if sidebar === left {
            slideLeft()
        } else {
            layoutChanged()
        }
        if sidebar.isVisible {
            settlePicks()
            if let stays = sidebar.stays { sidebar.tree.setRoot(stays) } else { followTerminalFolder() }
            sidebar.tree.refresh()
        }
        saveSidebarSettings()
    }

    /// The bars have moved, so the terminal's area and grid have changed.
    private func layoutChanged() {
        guard clientWidth > 0 else { return }
        canvas.terminalArea = terminalArea
        resizePanes()
        settleTabScroll()
        invalidate()
    }

    private func togglePin(_ sidebar: FileSidebar) {
        if !sidebar.isVisible { toggleSidebar(sidebar) }
        // On a folder picked for now, pinning keeps it there.
        guard sidebar.picked != nil || sidebar.pinned == nil else { return unpin(sidebar) }
        sidebar.pinned = sidebar.tree.root
        dropPick(sidebar)
        followTerminalFolder()
        invalidate()
        // A pin is kept at once, not at the next half-minute's save.
        autosave()
    }

    /// Back to wherever the terminal has got to.
    private func unpin(_ sidebar: FileSidebar) {
        sidebar.pinned = nil
        sidebar.followed = nil
        dropPick(sidebar)
        followTerminalFolder()
        invalidate()
        autosave()
    }

    /// Pinned (or unpinned) by hand: whose files were picked no longer matters.
    private func dropPick(_ sidebar: FileSidebar) {
        (sidebar.picked, sidebar.beforePick) = (nil, nil)
        let pane = self.pane(for: sidebar)
        guard pane.pickedFolder != nil else { return }
        pane.pickedFolder = nil
        refreshGit(pane)
    }

    private func toggleHidden(_ sidebar: FileSidebar) {
        let on = !sidebar.tree.showHidden
        left.tree.showHidden = on
        right.tree.showHidden = on
        saveSidebarSettings()
        invalidate()
    }

    private func goToParent(_ sidebar: FileSidebar) {
        // Not a pin: it stays here only until the terminal moves (see `followTerminalFolder`).
        guard let root = sidebar.tree.root, let up = AnyPath.parent(root) else { return }
        sidebar.tree.setRoot(up)
        invalidate()
    }

    private var focusedSidebar: FileSidebar? { left.isFocused ? left : right.isFocused ? right : nil }
    private var sidebarHasFocus: Bool { focusedSidebar != nil }

    private func focus(_ sidebar: FileSidebar) {
        left.isFocused = sidebar === left
        right.isFocused = sidebar === right
        if !panes.isEmpty {
            setEditorFocus(false, in: activePane)
            activePane.setFocused(false)
        }
        invalidate()
    }

    private func focusTerminal() {
        guard sidebarHasFocus else { return }
        left.isFocused = false
        right.isFocused = false
        if !panes.isEmpty { setEditorFocus(false, in: activePane) }
        if !panes.isEmpty { activePane.setFocused(isFocused) }
        invalidate()
    }

    /// A folder opens or closes, and a file shows above the terminal with the keyboard (Space, or Ctrl+Down).
    private func activate(_ entry: FileEntry, in sidebar: FileSidebar) {
        guard !entry.isDeleted else { return }
        if entry.isDirectory { sidebar.tree.toggle(entry.path) } else { showFile(entry.path, in: pane(for: sidebar), remote: remoteIfUnix(entry.path, sidebar), focus: true) }
    }

    private func remoteIfUnix(_ path: String, _ sidebar: FileSidebar) -> RemoteConnection? { AnyPath.isUnix(path) ? remote(for: sidebar) : nil }

    /// A file shown above a tab's terminal, as on the Mac: a sub-tab of its own, or the one it has already. From this PC,
    /// or from the ssh host a sidebar shows.
    /// `line` (from 1) in view, with `text` (a search's query) selected on it.
    func showFile(_ path: String, in pane: TerminalPane, remote: RemoteConnection? = nil, line: Int? = nil, text: String? = nil, focus: Bool = true) {
        if AnyPath.isUnix(path) && remote == nil { return fileProblem() }
        let key = "file\n" + (remote.map { "\(ObjectIdentifier($0).hashValue)" } ?? "local") + "\n" + path
        if let i = pane.editors.firstIndex(where: { $0.key == key }) {
            pane.activeEditor = i
            revealActiveSubTab(pane)
            if let line, let panel = pane.editors[i].panel as? FileEditorPanel { panel.reveal(line: line, text: text) }
            if focus { setEditorFocus(true, in: pane) }
            invalidate()
            return
        }
        let name = AnyPath.name(path), folder = AnyPath.parent(path) ?? ""
        let panel = FileEditorPanel(path: path, name: name, folder: folder, isLocal: remote == nil, read: { limit, done in
            if let remote { Self.readRemote(path, remote, limit: min(limit, 4 * 1024 * 1024), done) } else { Self.readLocal(path, limit: limit, done) }
        }, write: { data, done in
            if let remote { Self.writeRemote(path, remote, data, done) } else { Self.writeLocal(path, data, done) }
        }, signature: { done in
            if let remote { Self.remoteSignature(path, remote, done) } else { Self.localSignature(path, done) }
        }, readFrom: remote != nil ? nil : { offset, done in Self.readLocal(path, from: offset, done) },
        readRange: { offset, length, done in
            if let remote { Self.readRemote(path, remote, offset: offset, length: length, done) } else { Self.readLocal(path, offset: offset, length: length, done) }
        }, countLines: { upTo, done in
            if let remote {
                remote.run("head -c \(upTo) -- \(RemoteConnection.quote(path)) | wc -l", timeout: 120) { text, code in
                    done(code == 0 ? text.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } : nil)
                }
            } else {
                Self.countLocalLines(path, upTo: upTo, done)
            }
        })
        panel.invalidate = { [weak self] in self?.invalidate() }
        panel.post = { [weak self] work in self?.runOnWindowThread(work) }
        panel.close = { [weak self, weak panel] in if let self, let panel, let pane = self.owner(of: panel) { self.closeEditor(panel, in: pane) } }
        panel.copy = { [weak pane] text in pane?.setClipboard(text) }
        panel.paste = { [weak pane] in pane?.clipboardText() }
        panel.openPreview = { [weak self, weak panel] in if let self, let panel, let pane = self.owner(of: panel) { self.showPreview(path, in: pane, remote: remote) } }
        panel.cellSize = (canvas.metrics.cellWidth, canvas.metrics.cellHeight)
        panel.showMenu = { [weak self] items, r in
            guard let self else { return }
            self.openMenu(items, x: r.x, y: r.maxY + 4 * self.scale, above: false)
        }
        panel.askText = { [weak self] placeholder, action, done in self?.askForText(placeholder: placeholder, action: action, done) }
        panel.pickFile = { [weak self] title in self?.pickOneFile(title: title) }
        panel.openFolder = { [weak self] path in self?.onOpenFile(path) }
        if let line { panel.reveal(line: line, text: text) }
        openEditor(EditorItem(key: key, title: name, glyph: FileKind(name: name).glyph, panel: panel), in: pane, focus: focus)
    }

    /// Up to `limit` bytes of a file on this PC, off the window's thread; and whether there was more.
    static func readLocal(_ path: String, limit: Int, _ done: @escaping (Data?, Bool) -> Void) {
        startThread {
            guard let handle = FileHandle(forReadingAtPath: path) else { return done(nil, false) }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: limit + 1) else { return done(Data(), false) }
            done(data.prefix(limit), data.count > limit)
        }
    }

    /// A file on this PC as Core's FileSync knows it: its modified time and size, off the window's thread (a network drive
    /// can be slow to answer). Nil when it isn't there.
    static func localSignature(_ path: String, _ done: @escaping (Bool, String?) -> Void) {
        startThread {
            var data = WIN32_FILE_ATTRIBUTE_DATA()
            let found = wide(path).withUnsafeBufferPointer { GetFileAttributesExW($0.baseAddress, GetFileExInfoStandard, &data) }
            guard found, data.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) == 0 else { return done(true, nil) }
            let written = UInt64(data.ftLastWriteTime.dwHighDateTime) << 32 | UInt64(data.ftLastWriteTime.dwLowDateTime)
            let size = UInt64(data.nFileSizeHigh) << 32 | UInt64(data.nFileSizeLow)
            done(true, "\(written) \(size)")
        }
    }

    /// A file on an ssh host: one look over the sidebar's connection (see FileSync.statScript). Not answered when the
    /// connection can't say.
    private static func remoteSignature(_ path: String, _ remote: RemoteConnection, _ done: @escaping (Bool, String?) -> Void) {
        guard remote.state == .ready else { return done(false, nil) }
        remote.run(FileSync.statScript([path]), timeout: 8) { text, code in
            guard let text, code == 0, let found = FileSync.parseStats(text, paths: [path])[path] else { return done(false, nil) }
            done(true, found)
        }
    }

    /// `length` bytes of a file on this PC from `offset` (-1: its last `length`), and its size, off the window's thread.
    static func readLocal(_ path: String, offset: Int, length: Int, _ done: @escaping (Data?, Int) -> Void) {
        startThread {
            guard let handle = FileHandle(forReadingAtPath: path) else { return done(nil, 0) }
            defer { try? handle.close() }
            guard let size = try? handle.seekToEnd() else { return done(nil, 0) }
            let from = offset < 0 ? max(Int(size) - length, 0) : min(offset, Int(size))
            guard (try? handle.seek(toOffset: UInt64(from))) != nil, let data = try? handle.read(upToCount: length) else { return done(nil, Int(size)) }
            done(data, Int(size))
        }
    }

    /// The lines of a file on this PC before byte `upTo`, counted off the window's thread.
    static func countLocalLines(_ path: String, upTo: Int, _ done: @escaping (Int?) -> Void) {
        startThread {
            guard let handle = FileHandle(forReadingAtPath: path) else { return done(nil) }
            defer { try? handle.close() }
            var left = upTo, n = 0
            while left > 0, let chunk = try? handle.read(upToCount: min(left, 4 << 20)), !chunk.isEmpty {
                n += chunk.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
                left -= chunk.count
            }
            done(n)
        }
    }

    /// The same from an ssh host: its size, then the bytes in base64.
    private static func readRemote(_ path: String, _ remote: RemoteConnection, offset: Int, length: Int, _ done: @escaping (Data?, Int) -> Void) {
        let q = RemoteConnection.quote(path)
        let take = offset < 0 ? "tail -c \(length) -- \(q)" : "tail -c +\(offset + 1) -- \(q) | head -c \(length)"
        remote.run("wc -c < \(q) && \(take) | base64", timeout: 60) { text, code in
            guard let text, code == 0 else { return done(nil, 0) }
            let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let total = Int(parts.first?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
            let data = parts.count > 1 ? Data(base64Encoded: String(parts[1]), options: .ignoreUnknownCharacters) : Data()
            done(data, total)
        }
    }

    /// The bytes of a file on this PC from `offset` to its end, and its size: for following one that grows.
    static func readLocal(_ path: String, from offset: Int, _ done: @escaping (Data?, Int) -> Void) {
        startThread {
            guard let handle = FileHandle(forReadingAtPath: path) else { return done(nil, 0) }
            defer { try? handle.close() }
            guard let size = try? handle.seekToEnd(), Int(size) >= offset, (try? handle.seek(toOffset: UInt64(offset))) != nil,
                  let data = try? handle.readToEnd() else { return done(nil, 0) }
            done(data, Int(size))
        }
    }

    /// Writes a file on this PC, in place (so it keeps its permissions and links), off the window's thread.
    static func writeLocal(_ path: String, _ data: Data, _ done: @escaping (String?) -> Void) {
        startThread {
            do {
                try data.write(to: URL(fileURLWithPath: path))
                done(nil)
            } catch {
                done(error.localizedDescription)
            }
        }
    }

    /// Writes a file on an ssh host over the sidebar's connection, as base64 that the host decodes into a file beside it,
    /// then moves into place, so a dropped connection never leaves it half written.
    private static func writeRemote(_ path: String, _ remote: RemoteConnection, _ data: Data, _ done: @escaping (String?) -> Void) {
        guard data.count <= 4 * 1024 * 1024 else { return done("files over 4 MB can't be saved on an ssh host yet") }
        let q = RemoteConnection.quote(path), temp = RemoteConnection.quote(path + ".solanum-saving")
        let script = "base64 -d > \(temp) <<'SOLANUM_EOF'\n\(data.base64EncodedString(options: .lineLength76Characters))\nSOLANUM_EOF\n"
            + "cat \(temp) > \(q) && rm -f \(temp)"
        remote.run(script, timeout: 60) { _, code in done(code == 0 ? nil : "the host said no (exit \(code))") }
    }

    /// A Markdown file rendered, in a sub-tab of its own beside its editor, as on the Mac.
    func showPreview(_ path: String, in pane: TerminalPane, remote: RemoteConnection? = nil, focus: Bool = true) {
        if AnyPath.isUnix(path) && remote == nil { return fileProblem() }
        let key = "preview\n" + (remote.map { "\(ObjectIdentifier($0).hashValue)" } ?? "local") + "\n" + path
        if focusEditor(key, in: pane) { return }
        let name = AnyPath.name(path)
        let panel = MarkdownPreviewPanel(path: path, name: name) { limit, done in
            if let remote { Self.readRemote(path, remote, limit: limit, done) } else { Self.readLocal(path, limit: limit, done) }
        }
        panel.invalidate = { [weak self] in self?.invalidate() }
        panel.post = { [weak self] work in self?.runOnWindowThread(work) }
        panel.close = { [weak self, weak panel] in if let self, let panel, let pane = self.owner(of: panel) { self.closeEditor(panel, in: pane) } }
        panel.cellSize = (canvas.metrics.cellWidth, canvas.metrics.cellHeight)
        panel.copy = { [weak self] text in self?.activePane.setClipboard(text) }
        panel.paste = { [weak self] in self?.activePane.clipboardText() }
        panel.openLink = { [weak self, weak panel] target in
            guard let self else { return }
            let pane = panel.flatMap { self.owner(of: $0) }
            if target.contains("://") || target.hasPrefix("mailto:") { return self.onOpenURL(target) }
            // A file beside it: in the editor (or its preview, for Markdown).
            let file = String(target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
            guard !file.isEmpty, let pane else { return }
            let full = AnyPath.isUnix(path) ? AnyPath.join(AnyPath.parent(path) ?? "", file)
                : WindowsPath.join(AnyPath.parent(path) ?? "", file.replacingOccurrences(of: "/", with: "\\"))
            if MarkdownDoc.isMarkdown(path: full) { self.showPreview(full, in: pane, remote: remote) } else { self.showFile(full, in: pane, remote: remote) }
        }
        openEditor(EditorItem(key: key, title: "Preview " + name, glyph: 0xE8A1, panel: panel), in: pane, focus: focus)
    }

    /// The same from an ssh host, over the sidebar's connection: its size, then its bytes in base64.
    private static func readRemote(_ path: String, _ remote: RemoteConnection, limit: Int, _ done: @escaping (Data?, Bool) -> Void) {
        let q = RemoteConnection.quote(path)
        remote.run("wc -c < \(q) && head -c \(limit) -- \(q) | base64", timeout: 60) { text, code in
            guard let text, code == 0 else { return done(nil, false) }
            let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let total = Int(parts.first?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
            let data = parts.count > 1 ? Data(base64Encoded: String(parts[1]), options: .ignoreUnknownCharacters) : Data()
            done(data, total > limit)
        }
    }

    /// Where a tab's line between its files and its terminal meets a sidebar's edge or the columns' divider, as in VS Code:
    /// the pointer is the four-way arrows there and a drag moves both. The edge, and whose line it is.
    private func junction(atX x: Float, y: Float) -> (edge: WindowPart, pane: TerminalPane)? {
        guard palette == nil, menu == nil, dialog == nil else { return nil }
        let s = scale
        for pane in visiblePanes {
            guard let band = editorSplit(for: pane).divider,
                  y >= band.y - 3 * s, y <= band.maxY + 3 * s, x >= band.x - 8 * s, x <= band.maxX + 8 * s else { continue }
            for dx in [0, -5 * s, 5 * s] {
                let p = layout.part(atX: x + dx, y: y)
                if p == .leftEdge || p == .rightEdge || p == .columnDivider { return (p, pane) }
            }
        }
        return nil
    }

    /// Takes the mouse when it's on a sidebar or its edge. Otherwise false, and it's someone else's.
    private func sidebarMouse(_ message: UINT, part: WindowPart, x: Float, y: Float) -> Bool {
        if let edge = draggingEdge {
            switch message {
            case Win.WM_MOUSEMOVE where edge == .columnDivider:
                splitFraction = layout.splitFraction(atX: x)
                layoutChanged()
            case Win.WM_MOUSEMOVE:
                let sidebar = edge == .leftEdge ? left : right
                let wanted = edge == .leftEdge ? x : layout.rightSidebar.maxX - x
                sidebar.width = min(max(wanted / scale, 160), 640)
                layoutChanged()
            case Win.WM_LBUTTONUP:
                draggingEdge = nil
                ReleaseCapture()
                saveSidebarSettings()
            default: break
            }
            return true
        }
        if message == Win.WM_LBUTTONDBLCLK && part == .columnDivider {
            // A double click puts the columns back to halves.
            splitFraction = 0.5
            layoutChanged()
            return true
        }
        if message == Win.WM_LBUTTONDOWN, let j = junction(atX: x, y: y) {
            draggingEdge = j.edge
            draggingEditorLine = j.pane
            SetCapture(hwnd)
            return true
        }
        if message == Win.WM_LBUTTONDOWN && (part == .leftEdge || part == .rightEdge || part == .columnDivider) {
            draggingEdge = part
            SetCapture(hwnd)
            return true
        }
        // A row held down: a click on it, or dragging it somewhere.
        if var press = rowPress {
            switch message {
            case Win.WM_MOUSEMOVE:
                if !press.dragging {
                    guard abs(x - press.x) > 4 * scale || abs(y - press.y) > 4 * scale else { return true }
                    press.dragging = true
                    rowPress = press
                    SetCapture(hwnd)
                    let name = AnyPath.name(press.entry.path)
                    dragGhost = DragGhost(title: name, glyph: press.entry.isDirectory ? 0xE8B7 : FileKind(name: name).glyph, x: x, y: y,
                                          grabX: 16 * scale, grabY: 14 * scale)
                }
                dragGhost?.x = x
                dragGhost?.y = y
                [left, right].forEach { $0.dropFolder = nil }
                if case .folder(let over, let folder)? = dropSpot(atX: x, y: y) { over.dropFolder = folder }
                fileDragPoint = (x, y)
                invalidate()
                return true
            case Win.WM_LBUTTONUP:
                rowPress = nil
                fileDragPoint = nil
                dragGhost = nil
                [left, right].forEach { $0.dropFolder = nil }
                if press.dragging {
                    ReleaseCapture()
                    let path = press.entry.path, copy = isDown(Win.VK_CONTROL)
                    if let spot = dropSpot(atX: x, y: y) {
                        // Onto itself or where it already is, it stays put.
                        if case .folder(let over, let folder) = spot, over === press.sidebar, !copy,
                           folder == path || AnyPath.parent(path) == folder { invalidate(); return true }
                        drop([path], at: spot, from: press.sidebar, copy: copy)
                    }
                } else if press.entry.isDirectory {
                    // A click on a folder opens or closes it.
                    press.sidebar.tree.toggle(press.entry.path)
                } else if press.entry.path != FileTree.newItemPath {
                    // A click on a file shows it above the terminal, as on the Mac. The keyboard stays here.
                    let target = pane(for: press.sidebar), before = target.editors.count
                    showFile(press.entry.path, in: target, remote: remoteIfUnix(press.entry.path, press.sidebar), focus: false)
                    clickOpened = target.editors.count > before
                        ? (target.id, ObjectIdentifier(target.editors[target.editors.count - 1].panel), press.entry.path, Date()) : nil
                }
                invalidate()
                return true
            default: break
            }
        }
        if terminalHasMouse { return false }
        guard part == .leftSidebar || part == .rightSidebar else {
            agentRail.leave()
            if [left.tabs.point(nil), right.tabs.point(nil)].contains(true) { invalidate() }
            if left.hoveredSwitch { left.hoveredSwitch = false; invalidate() }
            if left.hoveredRow != nil || right.hoveredRow != nil || left.hoveredButton != nil || right.hoveredButton != nil || left.hoveredTitle || right.hoveredTitle {
                [left, right].forEach { $0.hoveredRow = nil; $0.hoveredButton = nil; $0.hoveredTitle = false }
                invalidate()
            }
            return false
        }
        let sidebar = part == .leftSidebar ? left : right
        let l = sidebarLayout(sidebar)
        // The left one's Files | Agents switch, and the Agents side under it in place of the tree.
        if sidebar === left {
            let onSwitch = SidebarModeSwitch.rect(l).contains(x, y)
            if onSwitch != left.hoveredSwitch { left.hoveredSwitch = onSwitch; invalidate() }
            if onSwitch {
                if message == Win.WM_LBUTTONDOWN || message == Win.WM_LBUTTONDBLCLK { setSidebarMode(SidebarModeSwitch.mode(atX: x, l)) }
                return true
            }
            if left.mode == .agents, !l.title.contains(x, y) {
                if message == Win.WM_MOUSEMOVE { setHovered(part, nonClient: false) }
                if left.hoveredTitle { left.hoveredTitle = false; invalidate() }
                _ = left.tabs.point(nil)
                _ = agentRail.mouse(message, x: x, y: y)
                return true
            }
            agentRail.leave()
        }
        // Whose files: a tab of those, or the list of them.
        if sidebar.tabs.point((x, y)) { invalidate() }
        if message == Win.WM_LBUTTONUP, let press = sidebar.tabs.press(x: x, y: y) {
            if case .place(let i) = press { showFiles(of: i, sidebar) } else { listFiles(sidebar) }
            return true
        }
        let button = SidebarButton.allCases.first { l.button($0.rawValue).contains(x, y) }
        let visible = l.visibleRow(atY: y)
        let index = visible.map { $0 + sidebar.tree.scrollTop }
        let row = index.flatMap { sidebar.tree.rows.indices.contains($0) ? sidebar.tree.rows[$0] : nil }
        // A folder's repository badge: Git Changes for it (the repository's, or the list of those inside), not the row.
        let badge = sidebar.repoBadges.first { $0.rect.contains(x, y) }?.path
        if message == Win.WM_MOUSEMOVE, badge != sidebar.hoveredRepoBadge {
            sidebar.hoveredRepoBadge = badge
            invalidate()
        }
        if let badge, message == Win.WM_LBUTTONDOWN || message == Win.WM_LBUTTONDBLCLK { return true }
        if let badge, message == Win.WM_LBUTTONUP {
            showGitChanges(in: pane(for: sidebar), place: GitPlace(dir: badge, remote: remoteIfUnix(badge, sidebar)))
            return true
        }
        // A deleted file's row is just shown: a click selects it and nothing more (no opening, dragging or menu of its own).
        if let row, row.entry.isDeleted, [Win.WM_LBUTTONDOWN, Win.WM_LBUTTONDBLCLK, Win.WM_RBUTTONDOWN, Win.WM_RBUTTONUP].contains(message) {
            if message == Win.WM_LBUTTONDOWN || message == Win.WM_RBUTTONDOWN {
                focus(sidebar)
                sidebar.tree.selection = row.entry.path
                invalidate()
            }
            if message == Win.WM_RBUTTONUP { showSidebarMenu(sidebar, entry: nil, x: x, y: y) }
            return true
        }
        switch message {
        case Win.WM_MOUSEMOVE:
            setHovered(part, nonClient: false)
            let onTitle = l.title.contains(x, y)
            if sidebar.hoveredRow != visible || sidebar.hoveredButton != button || sidebar.hoveredTitle != onTitle {
                sidebar.hoveredRow = row == nil ? nil : visible
                sidebar.hoveredButton = button
                sidebar.hoveredTitle = onTitle
                invalidate()
            }
        case Win.WM_LBUTTONDOWN where l.title.contains(x, y):
            // The heading is the tab's name: a click types a new one there, as on the Mac (empty: back to the default).
            guard let heading = headingName(sidebar) else { break }
            if case .sidebarTab? = naming?.target { break }
            naming = (.sidebarTab(heading.pane.id, left: sidebar === left), TextFieldState(heading.pane.customTitle ?? ""), heading.fallback)
            sidebar.hoveredTitle = false
            invalidate()
        case Win.WM_LBUTTONDOWN:
            // Its buttons leave the keyboard where it was, so typing carries on in the terminal.
            if let button { press(button, sidebar) }
            if let row, row.entry.path != FileTree.newItemPath {
                focus(sidebar)
                sidebar.tree.selection = row.entry.path
                rowPress = (sidebar, row.entry, x, y, false)
            }
            invalidate()
        case Win.WM_RBUTTONDOWN:
            if let row, row.entry.path != FileTree.newItemPath {
                focus(sidebar)
                sidebar.tree.selection = row.entry.path
            }
            invalidate()
        case Win.WM_RBUTTONUP:
            // The list's menu: for the row under the pointer, or for the folder itself below the rows.
            if button == nil, y >= l.list.y { showSidebarMenu(sidebar, entry: row?.entry, x: x, y: y) }
        case Win.WM_LBUTTONDBLCLK:
            guard let row else { break }
            sidebar.tree.selection = row.entry.path
            if row.entry.isDirectory {
                // Back to how it was before this double click's first click, then the terminal goes there, as on the Mac (on
                // an ssh host too, by typing a cd into the session).
                sidebar.tree.toggle(row.entry.path)
                pane(for: sidebar).changeDirectory(to: row.entry.path)
                focusTerminal()
            } else {
                // A double click gives the file a tab of its own, as on the Mac. Its first click showed it above this tab's
                // terminal: that's undone, so it isn't in both places.
                if let opened = clickOpened, opened.path == row.entry.path, Date().timeIntervalSince(opened.at) < 1.5,
                   let source = panes.first(where: { $0.id == opened.pane }),
                   let i = source.editors.firstIndex(where: { ObjectIdentifier($0.panel) == opened.panel }), !source.editors[i].panel.hasUnsavedChanges {
                    _ = detachEditor(at: i, from: source)
                }
                clickOpened = nil
                openFileTab(row.entry.path, remote: remoteIfUnix(row.entry.path, sidebar), column: pane(for: sidebar).column)
            }
            invalidate()
        default: break
        }
        return true
    }

    private func press(_ button: SidebarButton, _ sidebar: FileSidebar) {
        switch button {
        case .pin: togglePin(sidebar)
        case .parent: goToParent(sidebar)
        case .newFile, .newFolder:
            // In the folder picked (or the picked file's), else the one the sidebar shows, as on the Mac.
            let picked = sidebar.tree.selection.flatMap { path in sidebar.tree.rows.first { $0.entry.path == path }?.entry }
            if let folder = targetFolder(picked, in: sidebar) { beginNew(folder: button == .newFolder, in: folder, sidebar) }
        case .refresh: sidebar.tree.refresh()
        case .search: showSearch(from: sidebar)
        case .more:
            let anchor = sidebarLayout(sidebar).button(SidebarButton.more.rawValue)
            openMenu([
                MenuItem(title: "Show Hidden Files", isChecked: sidebar.tree.showHidden) { [weak self, weak sidebar] in sidebar.map { self?.toggleHidden($0) } },
                MenuItem(title: "Collapse All") { [weak self, weak sidebar] in
                    sidebar?.tree.collapseAll()
                    self?.invalidate()
                },
            ], x: anchor.x, y: anchor.maxY + 2 * scale, above: false)
        }
    }



    // MARK: - Git

    /// Where a tab's git commands run: its folder here, or over ssh the host's, once the sidebar's connection is up.
    /// Outside a repository with only one inside, that one, which the status bar follows. Whose files were picked in the
    /// sidebar, if they were (`pickedFolder`).
    private func gitPlace(for pane: TerminalPane, top: Bool = false) -> GitPlace? {
        guard let folder = folderPlace(for: pane) else { return nil }
        if let following = pane.shownGit.following { return GitPlace(dir: following, remote: folder.remote) }
        guard top, let root = pane.shownGit.info?.root else { return folder }
        return GitPlace(dir: folder.localPath(root), remote: folder.remote)
    }

    /// The folder the tab shows (the one picked, else its own), as git's commands are given it.
    private func folderPlace(for pane: TerminalPane) -> GitPlace? {
        pane.pickedFolder.map { GitPlace(dir: $0, remote: nil) } ?? ownFolderPlace(for: pane)
    }

    private func ownFolderPlace(for pane: TerminalPane) -> GitPlace? {
        if pane.sshArguments != nil {
            guard let r = pane.remote, r.state == .ready, let dir = pane.remoteTerminalFolder ?? r.home else { return nil }
            return GitPlace(dir: dir, remote: r)
        }
        guard let dir = pane.terminal.cwd else { return nil }
        return GitPlace(dir: dir, remote: nil)
    }

    /// Reads the tab's repository state again, at most every few seconds unless `now`: its own folder's, which the Agents side
    /// and its chat say, and that of the folder picked in its place, which the status bar does.
    private func refreshGit(_ pane: TerminalPane, now: Bool = false) {
        refreshGit(pane, pane.ownGit, ownFolderPlace(for: pane), now: now)
        if let picked = pane.pickedGit { refreshGit(pane, picked, folderPlace(for: pane), now: now) }
    }

    private func refreshGit(_ pane: TerminalPane, _ g: TabGit, _ folder: GitPlace?, now: Bool) {
        guard let folder else {
            if g.info != nil || !g.repos.isEmpty { g.info = nil; g.repos = []; invalidate() }
            g.key = nil
            g.following = nil
            return
        }
        if folder.key != g.key {
            g.key = folder.key
            // A folder picked says what was last known of it until it's read.
            g.info = g === pane.ownGit ? nil : lastGit[folder.key]
            g.following = nil
            g.repos = []
            g.checkedAt = .distantPast
        }
        guard now || Date().timeIntervalSince(g.checkedAt) > 4 else { return }
        g.checkedAt = Date()
        let key = folder.key, following = g.following
        let place = following.map { GitPlace(dir: $0, remote: folder.remote) } ?? folder
        place.run(GitInfo.statusScript, timeout: 15) { [weak self, weak pane] status, out, _ in
            let info = status == 0 ? GitInfo(statusOutput: out) : nil
            self?.runOnWindowThread {
                guard let self, let pane, g === pane.ownGit || g === pane.pickedGit, g.key == key, g.following == following else { return }
                if info == nil {
                    if following != nil {
                        // The repository it followed is gone: back to the folder.
                        g.following = nil
                        g.info = nil
                        self.invalidate()
                        return self.refreshGit(pane, g, folder, now: true)
                    }
                    self.lookInside(pane, g, folder)
                } else if following == nil, !g.repos.isEmpty {
                    g.repos = []
                    self.invalidate()
                } else if following != nil {
                    // Still the only one inside? (Looked at again at most every half a minute.)
                    self.lookInside(pane, g, folder)
                }
                if following == nil, !folder.onHost {
                    if self.lastGit.count > 200 { self.lastGit = [:] }
                    self.lastGit[key] = info
                }
                guard info != g.info else { return }
                // On another branch: the project's worktrees say so too.
                if let was = g.info?.branch, was != info?.branch, let p = self.project(of: pane) { WorktreesRead.outOfDate(p.folder) }
                g.info = info
                ProjectPlaces.mayHaveChanged()
                self.invalidate()
            }
        }
    }
    /// What each folder on this PC was last known to be, by its place's key.
    private var lastGit: [String: GitInfo] = [:]

    /// Outside a repository: the repositories inside the folder (looked for again every half a minute). One, the bar
    /// follows as if the folder were it; more, the bar lists.
    private func lookInside(_ pane: TerminalPane, _ g: TabGit, _ folder: GitPlace) {
        let following = g.following
        RepoScanner.scan(folder, maxAge: 30, post: { [weak self] in self?.runOnWindowThread($0) }) { [weak self, weak pane] found in
            guard let self, let pane, g === pane.ownGit || g === pane.pickedGit, g.key == folder.key, g.following == following else { return }
            let repos = found.filter { !$0.linked }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            if repos.count == 1 {
                guard g.following != repos[0].path else { return }
                g.repos = []
                g.following = repos[0].path
                g.info = nil
                self.refreshGit(pane, g, folder, now: true)
            } else {
                // None, or more than one now: the bar lists them rather than following one.
                guard g.following != nil || repos != g.repos else { return }
                g.following = nil
                g.info = nil
                g.repos = repos
                self.invalidate()
            }
        }
    }

    /// The repositories inside the tab's folder, each with its branch and changes: picking one opens its Git Changes.
    private func showRepos(for pane: TerminalPane, at spot: UIRect) {
        guard let folder = folderPlace(for: pane), !pane.shownGit.repos.isEmpty else { return }
        var items = [MenuItem.header("Repositories in " + AnyPath.name(folder.dir))]
        let sep = folder.onHost ? "/" : "\\"
        let prefix = folder.dir.hasSuffix(sep) ? folder.dir : folder.dir + sep
        for repo in pane.shownGit.repos {
            var detail = repo.branch
            if let c = repo.changes, c > 0 { detail += " \u{00B7} \(c) changed" }
            let shown = repo.path.hasPrefix(prefix) ? String(repo.path.dropFirst(prefix.count)) : repo.name
            var item = MenuItem(title: shown, run: { [weak self, weak pane] in
                guard let self, let pane else { return }
                self.showGitChanges(in: pane, place: GitPlace(dir: repo.path, remote: folder.remote))
            })
            item.icon = 0xE8AB
            item.detail = detail.isEmpty ? nil : detail
            items.append(item)
        }
        openMenu(items, x: spot.x, y: spot.y - 2 * scale, above: true)
    }

    func paneCommandFinished(_ pane: TerminalPane) {
        guard visiblePanes.contains(where: { $0 === pane }) else { return }
        refreshGit(pane, now: true)
    }

    /// Where a git menu goes: above the part of the status bar it came from.
    private var gitMenuAnchor: UIRect?

    /// Runs a git command for the tab, saying what's going on in the status bar; on failure, what git said, with an offer
    /// to run it in the terminal, where a password or passphrase can be typed.
    private func performGit(_ label: String, _ script: String, typed: String, for pane: TerminalPane, recover: ((String) -> Bool)? = nil) {
        guard let place = gitPlace(for: pane) else { return fileProblem() }
        let g = pane.shownGit
        g.busy = label
        invalidate()
        place.run(script, timeout: 300, errors: true) { [weak self, weak pane] status, out, err in
            self?.runOnWindowThread {
                guard let self, let pane else { return }
                g.busy = nil
                self.refreshGit(pane, now: true)
                pane.panel?.reload()
                guard status != 0 else { return self.invalidate() }
                let said = (err.isEmpty ? String(decoding: out, as: UTF8.self) : err).trimmingCharacters(in: .whitespacesAndNewlines)
                if recover?(said) == true { return }
                self.showGitProblem("\(typed) didn't work", said, typed: typed, for: pane)
            }
        }
    }

    /// Commands typed into a tab, each run only if the one before worked, as its shell writes that: `a && b` in
    /// PowerShell 7, cmd and the shells of ssh hosts, WSL and Git Bash; `a; if ($?) { b }` in Windows PowerShell 5.1,
    /// which has no `&&` ("The token '&&' is not a valid statement separator"). `shell` is nil over ssh.
    static func chained(_ commands: [String], shell: ShellOption?) -> String {
        guard shell?.id == "powershell", let first = commands.first else { return commands.joined(separator: " && ") }
        return commands.dropFirst().reduce(first) { "\($0); if ($?) { \($1) }" }
    }

    /// Deleting a file (a lock git left behind) in the tab's shell, as `rm -f` does (no complaint if it's gone): PowerShell's
    /// `rm -f` is ambiguous and cmd has no rm.
    static func removeFile(_ path: String, shell: ShellOption?) -> String {
        switch shell?.id {
        case "powershell", "pwsh":
            // Gone already is fine, as with rm -f (a failed Remove-Item would stop what comes after it).
            let p = "'" + path.replacingOccurrences(of: "'", with: "''") + "'"
            return "if (Test-Path -LiteralPath \(p)) { Remove-Item -Force -LiteralPath \(p) }"
        case "cmd": return "del /f /q \"\(path.replacingOccurrences(of: "/", with: "\\"))\""
        default: return "rm -f \(RemoteConnection.quote(path))"
        }
    }

    private func showGitProblem(_ title: String, _ output: String, typed: String?, for pane: TerminalPane) {
        var items = [MenuItem(title: title, isEnabled: false)]
        for line in output.split(whereSeparator: \.isNewline).suffix(8) { items.append(MenuItem(title: "    " + String(line.prefix(110)), isEnabled: false)) }
        items.append(.separator)
        if let typed {
            let lock = GitInfo.leftoverLock(in: output)
            items.append(MenuItem(title: lock == nil ? "Run in Terminal" : "Remove the Lock in Terminal") { [weak self, weak pane] in
                // Removing a lock is only safe if no other git is running there, so that one waits for Enter.
                guard let self, let pane else { return }
                // About a folder picked in the sidebar: in a tab there, as this one's shell is somewhere else.
                let there = pane.pickedFolder
                if let there, !self.addPane(cwd: there, column: pane.column) { return }
                let to = there == nil ? pane : self.activePane
                let shell = to.sshArguments == nil ? to.shell : nil, steps = typed.components(separatedBy: " && ")
                let command = Self.chained((lock.map { [Self.removeFile($0, shell: shell)] } ?? []) + steps, shell: shell)
                if there == nil { _ = to.typeCommand(command) } else { to.pendingCommand = command }
            })
        }
        items.append(MenuItem(title: "OK") {})
        let a = gitMenuAnchor ?? layout.statusBar
        openMenu(items, x: a.x, y: a.y - 2 * scale, above: true)
    }

    /// A tab's git state for the status bar: its repository's (with the folder's name when it's one inside the tab's
    /// folder), or how many repositories are inside.
    private func gitBadge(_ pane: TerminalPane) -> GitBadge? {
        let g = pane.shownGit
        if let info = g.info {
            var b = GitBadge(info, busy: g.busy)
            b.folder = g.following.map(AnyPath.name)
            return b
        }
        return g.repos.count > 1 ? GitBadge(repos: g.repos.count) : nil
    }

    private func gitClick(_ part: GitPart, at spot: UIRect) {
        gitMenuAnchor = spot
        let pane = activePane
        if part == .repos { return showRepos(for: pane, at: spot) }
        guard let info = pane.shownGit.info else { return }
        switch part {
        case .repos: break
        case .branch: showBranches(for: pane)
        case .sync:
            var items: [MenuItem] = []
            if let upstream = info.upstream {
                items.append(MenuItem(title: "Tracking \(upstream)", isEnabled: false))
                items.append(MenuItem(title: info.behind > 0 ? "Pull (\(info.behind) incoming)" : "Pull") { [weak self, weak pane] in
                    pane.map { self?.performGit("Pulling…", "git pull", typed: "git pull", for: $0) }
                })
                items.append(MenuItem(title: info.ahead > 0 ? "Push (\(info.ahead) outgoing)" : "Push") { [weak self, weak pane] in
                    pane.map { self?.performGit("Pushing…", "git push", typed: "git push", for: $0) }
                })
                items.append(MenuItem(title: "Sync (Pull, then Push)") { [weak self, weak pane] in
                    pane.map { self?.performGit("Syncing…", "git pull && git push", typed: "git pull && git push", for: $0) }
                })
            } else if !info.detached {
                items.append(MenuItem(title: "Publish Branch") { [weak self, weak pane] in
                    pane.map { self?.performGit("Publishing…", "r=$(git remote | head -n 1)\n[ -n \"$r\" ] || { echo \"This repository has no remote to publish to.\" >&2; exit 1; }\ngit push -u \"$r\" HEAD",
                                                typed: "git push -u origin HEAD", for: $0) }
                })
            }
            items.append(.separator)
            items.append(MenuItem(title: "Fetch") { [weak self, weak pane] in
                pane.map { self?.performGit("Fetching…", "git fetch --all --prune", typed: "git fetch --all --prune", for: $0) }
            })
            items.append(MenuItem(title: "Show Git Graph") { [weak self] in self?.showGitGraph() })
            openMenu(items, x: spot.x, y: spot.y - 2 * scale, above: true)
        case .changes:
            var items = [MenuItem(title: "\(info.changes.count) changed file\(info.changes.count == 1 ? "" : "s")", isEnabled: false)]
            let place = gitPlace(for: pane)
            for c in info.changes.prefix(40) {
                let letter = GitLook.badge(c.code).letter
                let full = place.map { p in p.onHost ? AnyPath.join(info.root, c.path) : WindowsPath.join(p.localPath(info.root), c.path.replacingOccurrences(of: "/", with: "\\")) }
                // A host's files and deleted ones have nothing here to open.
                items.append(MenuItem(title: "\(letter)   \(c.path)", isEnabled: c.code != "D" && place?.onHost == false) { [weak self] in
                    if let full, let self { self.showFile(full, in: self.activePane) }
                })
            }
            if info.changes.count > 40 { items.append(MenuItem(title: "…and \(info.changes.count - 40) more", isEnabled: false)) }
            items.append(.separator)
            var show = MenuItem(title: "Show Git Changes") { [weak self] in self?.showGitChanges() }
            show.shortcut = "Ctrl+Shift+S"
            items.append(show)
            openMenu(items, x: spot.x, y: spot.y - 2 * scale, above: true)
        }
    }

    /// The branches, most recently committed to first, in the palette; picking one switches to it.
    private func showBranches(for pane: TerminalPane) {
        guard let place = gitPlace(for: pane), let info = pane.shownGit.info else { return }
        place.run(GitBranch.script, timeout: 20) { [weak self, weak pane] status, out, _ in
            let branches = status == 0 ? GitBranch.parse(out) : []
            self?.runOnWindowThread {
                guard let self, let pane else { return }
                var items = [
                    PaletteItem(title: "Show Git Graph", category: "every branch's history", shortcut: "Ctrl+Shift+G") { [weak self] in self?.showGitGraph() },
                    PaletteItem(title: "Show Git Changes", category: "what's changed", shortcut: "Ctrl+Shift+S") { [weak self] in self?.showGitChanges() },
                    PaletteItem(title: "Create New Branch…", category: "from \(info.branch)") { [weak self, weak pane] in pane.map { self?.askForBranchName(for: $0) } },
                    PaletteItem(title: "Fetch", category: "update remote branches") { [weak self, weak pane] in
                        pane.map { self?.performGit("Fetching…", "git fetch --all --prune", typed: "git fetch --all --prune", for: $0) }
                    },
                ]
                let locals = branches.filter { !$0.isRemote }, remotes = branches.filter(\.isRemote)
                if !locals.isEmpty { items.append(.header("Branches")) }
                for b in locals {
                    let current = !info.detached && b.name == info.branch
                    items.append(PaletteItem(title: b.name, category: current ? "current · \(b.date)" : b.date) { [weak self, weak pane] in
                        if !current, let pane { self?.switchBranch(b.name, tracking: false, for: pane) }
                    })
                }
                if !remotes.isEmpty { items.append(.header("Remote branches")) }
                for b in remotes {
                    items.append(PaletteItem(title: b.name, category: b.date) { [weak self, weak pane] in pane.map { self?.switchBranch(b.name, tracking: true, for: $0) } })
                }
                self.palette = PaletteModel(items: items, placeholder: "Switch branch (on \(info.branch))…", icon: 0xE8AB, emptyMessage: "No branch by that name")
                self.hoveredPaletteRow = nil
                self.activePane.setFocused(false)
                self.invalidate()
            }
        }
    }

    private func switchBranch(_ branch: String, tracking: Bool, for pane: TerminalPane) {
        let q = RemoteConnection.quote(branch)
        let script = tracking ? "git switch --track \(q)" : "git switch \(q)"
        let local = tracking ? String(branch.split(separator: "/", maxSplits: 1).last ?? Substring(branch)) : branch
        performGit("Switching…", script, typed: tracking ? "git switch --track \(branch)" : "git switch \(branch)", for: pane) { [weak self, weak pane] said in
            // Changes in the way: offer to stash them first, as VS Code does.
            guard said.contains("would be overwritten") || said.contains("commit your changes or stash them"), let self, let pane else { return false }
            let a = self.gitMenuAnchor ?? self.layout.statusBar
            self.openMenu([
                MenuItem(title: "Your changes would be overwritten by switching to \(local).", isEnabled: false),
                .separator,
                MenuItem(title: "Stash Changes and Switch") { [weak self, weak pane] in
                    guard let pane else { return }
                    self?.performGit("Switching…", "git stash push -m \(RemoteConnection.quote("Solanum: before switching to \(local)")) && \(script)",
                                     typed: "git stash && git switch \(local)", for: pane)
                },
                MenuItem(title: "Cancel") {},
            ], x: a.x, y: a.y - 2 * self.scale, above: true)
            return true
        }
    }

    /// Asks for a new branch's name in the palette: Enter creates it from here and switches to it.
    private func askForBranchName(for pane: TerminalPane) {
        let from = pane.shownGit.info?.branch ?? "HEAD"
        palette = PaletteModel(query: "", placeholder: "New branch name, from \(from)", icon: 0xE8AB, emptyMessage: "Type the new branch's name") { [weak self, weak pane] typed in
            let name = typed.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, let pane else { return [] }
            return [PaletteItem(title: "Create Branch “\(name)”", category: "from \(from), and switch to it", shortcut: "Enter") { [weak self] in
                self?.performGit("Creating branch…", "git switch -c \(RemoteConnection.quote(name))", typed: "git switch -c \(name)", for: pane)
            }]
        }
        activePane.setFocused(false)
        invalidate()
    }

    /// Git Changes or Git Graph above the active tab's terminal, at its repository's top folder.
    func showGitChanges() {
        let pane = activePane
        guard let place = gitPlace(for: pane, top: true) else { return fileProblem() }
        showGitChanges(in: pane, place: place)
    }

    /// Git Changes for a folder: a repository's, or one that isn't, whose page lists the repositories inside it.
    func showGitChanges(in pane: TerminalPane, place: GitPlace) {
        let key = "changes\n" + place.key
        if focusEditor(key, in: pane) { return }
        let panel = GitChangesPanel(place: place)
        wire(panel, in: pane)
        openEditor(EditorItem(key: key, title: "Git Changes", glyph: EditorItem.Glyph.changes, panel: panel), in: pane)
    }

    /// The Extensions page in a sub-tab of its own (Ctrl+Shift+X), as on the Mac.
    /// The status bar's Extensions button, as the Mac's: the installed extensions, each opening in a new tab, and Add More
    /// (the marketplace). With none installed, it says so above Add More.
    private func extensionsClicked(_ r: UIRect) {
        let installed = installedExtensionItems()
        var items: [MenuItem] = [.header(installed.isEmpty ? "No extensions yet" : "Extensions")] + installed
        items += [.separator, MenuItem(title: "Add More\u{2026}", icon: 0xE719, shortcut: "Ctrl+Shift+X", run: { [weak self] in self?.showExtensions() })]
        openMenu(items, x: r.x, y: r.y - 4 * scale, above: true, minWidth: 240 * scale)
    }

    /// An icon at the foot of the edge strip or in the status bar (a pinned extension's or site's, see ExtensionTiles):
    /// its page in a new tab beside the active one, that tab's terminal tucked away under it, or `here`, in the active tab.
    func openTile(_ id: String, here: Bool) {
        let site: String? = id.hasPrefix("site.") ? String(id.dropFirst(5)) : nil
        guard site != nil || id == "ext." + WindowsExtensions.webPages.id else { return }
        if here { return showWebPages(site: site) }
        openWebPagesInOwnTab(site: site)
    }

    /// The edge strip's Extensions button and its icons' menus open just left of the strip.
    private func edgeMenu(_ items: [MenuItem], beside r: UIRect, width: Float) {
        openMenu(items, x: r.x - width - 8 * scale, y: r.maxY, above: true, minWidth: width)
    }

    /// The edge strip's Extensions button's popover, as the Mac's: beside the strip, level with the button's foot, a
    /// search box ("Search extensions") over every installed extension, pinned or not, and the sites pinned as shortcuts,
    /// each with its icon (see extensionsPopoverRows). Typing filters them (Enter opens the first); a click opens one as
    /// its icon on the strip does (Ctrl-click: here), a right-click pins or unpins it, the popover staying open; Browse
    /// extensions… at its foot opens the Extensions page.
    func openExtensionsPopover(beside r: UIRect) {
        // A site unpinned here stays listed until the popover closes, to pin it back.
        let sites = WindowsExtensions.isInstalled(WindowsExtensions.webPages.id) ? WebShortcuts.pinned.map(\.id) : []
        let rows = { [weak self] () -> [MenuItem] in self?.extensionsPopoverRows(sites: sites) ?? [] }
        let width = 250 * scale
        openMenu(rows(), x: r.x - width - 8 * scale, y: r.maxY, above: true, search: "Search extensions", minWidth: width)
        menu?.source = rows
        menu?.footer = ("Browse extensions\u{2026}", { [weak self] in self?.showExtensions() })
    }

    /// For tests: what a tab's saved session keeps of its pages (a page's kind, else its path).
    func savedPagesForTest(of tab: Int) -> [String] {
        let tabs = currentSession().tabs
        guard tabs.indices.contains(tab) else { return [] }
        return (tabs[tab].pages ?? []).map { $0.page ?? $0.path }
    }

    func showExtensions() {
        let pane = activePane, key = "extensions"
        if focusEditor(key, in: pane) { return }
        let panel = ExtensionsPanel()
        panel.invalidate = { [weak self] in self?.invalidate() }
        panel.post = { [weak self] work in self?.runOnWindowThread(work) }
        panel.open = { [weak self] id in self?.showExtension(id) }
        panel.uninstalled = { [weak self] id in self?.closeExtensionPages(id) }
        openEditor(EditorItem(key: key, title: "Extensions", glyph: 0xEA86, panel: panel), in: pane)
    }

    /// The Web Pages extension's page (WebPagesPanel.swift) above a tab's terminal, showing `site` (else the one shown
    /// last). Its wiring is in WebPagesExtension.swift.
    func showWebPages(site: String? = nil, in target: TerminalPane? = nil, focus: Bool = true) {
        let pane = target ?? activePane, ext = WindowsExtensions.webPages
        guard WindowsExtensions.isInstalled(ext.id) else { return showExtensions() }
        if let open = pane.editors.first(where: { $0.key == ext.id })?.panel as? WebPagesPanel {
            // An agent's page stays what it is: a site of the user's opens beside it, in a tab of its own, as on the Mac.
            if let site, let use = open.agentUse, use.site != site, WebPagesPanel.starting == nil {
                openWebPagesInOwnTab(site: site)
                return
            }
            if focus { _ = focusEditor(ext.id, in: pane) }
            if let site { open.show(site) }
            return
        }
        let panel = WebPagesPanel(parent: hwnd, site: site)
        wireWebPages(panel)
        openEditor(EditorItem(key: ext.id, title: ext.pageTitle, glyph: ext.glyph, panel: panel), in: pane, focus: focus)
    }
    /// Web Pages in a tab of its own beside the active one (in its group, in its folder), the page alone, its terminal
    /// tucked away until asked for, as the Mac's WebPages.open for a site's shortcut. Its left sidebar steps aside while
    /// the page shows (see `followExtensionPage`). The tab.
    @discardableResult
    func openWebPagesInOwnTab(site: String? = nil) -> TerminalPane? {
        guard !panes.isEmpty, WindowsExtensions.isInstalled(WindowsExtensions.webPages.id) else { return nil }
        let from = activePane
        let cwd = from.sshArguments == nil ? from.terminal.cwd : nil
        // A project's tabs are its Lead and workers: a page's tab goes after them, outside the project.
        var at = activeIndex + 1, group = from.group
        if let g = group, ProjectBook.project(for: g) != nil {
            group = nil
            at = (panes.lastIndex { $0.group === g } ?? activeIndex) + 1
        }
        guard let tab = openProjectTab(cwd: cwd, at: at, column: from.column, group: group, select: true) else { return nil }
        showWebPages(site: site, in: tab)
        guard tab.editors.contains(where: { $0.panel is WebPagesPanel }) else { return tab }
        becomeFileTab(tab)
        return tab
    }

    /// A page an agent opened (AgentPagesWindows.swift) in a tab of its own: the page alone, as a file's tab shows,
    /// left where it is (in the background unless the agent asked to show it).
    func showAgentWebPage(_ use: AgentPageUse, in pane: TerminalPane, focus: Bool) -> WebPagesPanel? {
        WebPagesPanel.starting = use
        showWebPages(site: use.site, in: pane, focus: focus)
        WebPagesPanel.starting = nil
        guard let panel = pane.editors.first(where: { $0.key == WindowsExtensions.webPages.id })?.panel as? WebPagesPanel else { return nil }
        pane.showsTerminal = false
        if focus { setEditorFocus(true, in: pane) }
        layoutChanged()
        detailsChanged()
        return panel
    }
    func invalidateForWebPages() { invalidate() }
    func showMenuForWebPages(_ items: [MenuItem], x: Float, y: Float) { openMenu(items, x: x, y: y, above: false) }
    func askForWebPages(placeholder: String, text: String, live: @escaping (String) -> [PaletteItem]) {
        palette = PaletteModel(query: text, placeholder: placeholder, icon: 0xE774, emptyMessage: placeholder, live: live)
        activePane.setFocused(false)
        invalidate()
    }

    func showGitGraph() {
        let pane = activePane
        guard let place = gitPlace(for: pane, top: true) else { return fileProblem() }
        let key = "graph\n" + place.key
        if focusEditor(key, in: pane) { return }
        let panel = GitGraphPanel(place: place)
        panel.invalidate = { [weak self] in self?.invalidate() }
        panel.post = { [weak self] work in self?.runOnWindowThread(work) }
        panel.copy = { [weak pane] text in pane?.setClipboard(text) }
        panel.close = { [weak self, weak panel] in if let self, let panel, let pane = self.owner(of: panel) { self.closeEditor(panel, in: pane) } }
        panel.openCommit = { [weak self, weak pane] hash, subject in pane.map { self?.showCommit(hash, subject: subject, place: place, in: $0) } }
        panel.showDropdown = { [weak self] items, r, search, minWidth, closed in
            guard let self else { return closed() }
            self.openMenu(items, x: r.x, y: r.maxY + 4 * self.scale, above: false, search: search, minWidth: max(minWidth * self.scale, r.width))
            if let menu = self.menu { menu.onClose = closed } else { closed() }
        }
        panel.paste = { [weak pane] in pane?.clipboardText() }
        openEditor(EditorItem(key: key, title: "Git Graph", glyph: EditorItem.Glyph.graph, panel: panel), in: pane)
    }

    /// One commit's files and changes, as the Mac's Git page shows them, in a sub-tab of its own.
    func showCommit(_ hash: String, subject: String, place: GitPlace, in pane: TerminalPane) {
        let key = "commit\n" + hash + "\n" + place.key
        if focusEditor(key, in: pane) { return }
        let panel = GitCommitPanel(place: place, hash: hash)
        panel.invalidate = { [weak self] in self?.invalidate() }
        panel.post = { [weak self] work in self?.runOnWindowThread(work) }
        panel.copy = { [weak pane] text in pane?.setClipboard(text) }
        panel.cellSize = (canvas.metrics.cellWidth, canvas.metrics.cellHeight)
        panel.close = { [weak self, weak panel] in if let self, let panel, let pane = self.owner(of: panel) { self.closeEditor(panel, in: pane) } }
        let title = String(hash.prefix(7)) + (subject.isEmpty ? "" : " " + subject)
        openEditor(EditorItem(key: key, title: title, glyph: EditorItem.Glyph.commit, panel: panel), in: pane)
    }

    private func wire(_ panel: GitChangesPanel, in pane: TerminalPane) {
        panel.invalidate = { [weak self] in self?.invalidate() }
        panel.post = { [weak self] work in self?.runOnWindowThread(work) }
        panel.statusChanged = { [weak self, weak pane] in pane.map { self?.refreshGit($0, now: true) } }
        panel.close = { [weak self, weak panel] in if let self, let panel, let pane = self.owner(of: panel) { self.closeEditor(panel, in: pane) } }
        panel.cellSize = (canvas.metrics.cellWidth, canvas.metrics.cellHeight)
        panel.confirm = { [weak self] question, button, run in
            self?.ask(DialogModel(title: button + "?", message: question, primary: button, run: run))
        }
        // The sub-tab says which worktree, or which repository from a folder's list, it shows.
        panel.retitle = { [weak self, weak panel] title in
            guard let self, let panel, let pane = self.owner(of: panel),
                  let item = pane.editors.first(where: { $0.panel === panel }), item.title != title else { return }
            item.title = title
            self.invalidate()
        }
        panel.openTab = { [weak self] dir in self?.addPane(cwd: dir) }
        panel.askText = { [weak self] placeholder, action, done in
            guard let self else { return }
            self.palette = PaletteModel(query: "", placeholder: placeholder, icon: 0xE8AB, emptyMessage: "Type the branch's name") { typed in
                let text = typed.trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { return [] }
                let said = action(text)
                return [PaletteItem(title: said.title, category: said.detail, shortcut: "Enter") { done(text) }]
            }
            self.activePane.setFocused(false)
            self.invalidate()
        }
        panel.tabsIn = { [weak self] list in self?.tabsIn(list) ?? [:] }
    }

    /// The tabs whose folders are in each worktree (the deepest one holding theirs), by its path; a tab running an agent
    /// marked ✳, as on the Mac.
    private func tabsIn(_ list: [GitWorktree]) -> [String: [String]] {
        guard list.count > 1 else { return [:] }
        func norm(_ s: String) -> String { s.replacingOccurrences(of: "/", with: "\\").lowercased() }
        var out: [String: [String]] = [:]
        for window in Self.windows.values {
            for pane in window.panes where pane.sshArguments == nil {
                guard let dir = pane.terminal.cwd.map(norm),
                      let w = list.filter({ dir == norm($0.path) || dir.hasPrefix(norm($0.path) + "\\") }).max(by: { $0.path.count < $1.path.count })
                else { continue }
                let name = (pane.agent != nil ? "\u{2733} " : "") + pane.tabTitle
                if !(out[w.path] ?? []).contains(name) { out[w.path, default: []].append(name) }
            }
        }
        return out
    }

    // MARK: - Session and restart

    /// Set once Restart has saved (or, starting fresh, cleared) the session, so closing doesn't write it again.
    private var sessionHandled = false
    /// Closing was asked about and agreed to (see WM_CLOSE).
    private var closeConfirmed = false
    /// The window tests close windows with programs running, and nobody's there to answer.
    private static let testing = CommandLine.arguments.contains("--window-test")

    /// What a tab's shell is running, by its program's name ("python", "claude"); nil at its prompt. The console host
    /// that every shell has isn't counted.
    static func runningProgram(in pane: TerminalPane) -> String? {
        let pid = pane.shellProcessID
        guard pid != 0 else { return nil }
        let quiet: Set<String> = ["conhost.exe", "openconsole.exe"]
        guard let p = ProcessTree.descendants(of: pid).first(where: { !quiet.contains($0.name.lowercased()) }) else { return nil }
        return p.name.lowercased().hasSuffix(".exe") ? String(p.name.dropLast(4)) : p.name
    }

    private func currentSession() -> SavedSession {
        var groups: [TabGroup] = []
        let tabs = panes.map { pane -> SavedSession.Tab in
            var group: Int?
            if let g = pane.group {
                if let i = groups.firstIndex(where: { $0 === g }) { group = i } else { groups.append(g); group = groups.count - 1 }
            }
            // A tab on an ssh host comes back on this PC, with what it showed.
            var tab = SavedSession.Tab(folder: pane.sshArguments == nil ? pane.terminal.cwd : nil, title: pane.customTitle, column: pane.column,
                                       group: group, text: pane.terminal.restorableText(maxLines: SavedSession.lines),
                                       resume: pane.resumeCommand ?? pane.resumeOnShow)
            if let shell = pane.shell, shell != Shells.defaultShell { tab.shell = shell.id }
            tab.history = pane.historyID
            tab.chat = pane.chat.saved
            Projects.save(pane, into: &tab)
            // Its sidebar's pin: the sidebar's own for the tab it's showing, else what the tab kept (a host's isn't kept: the
            // tab comes back on this PC).
            let pinned = pane === leftOwner ? left.pinned : pane.sidebarPlace?.pinned
            if let pinned, !AnyPath.isUnix(pinned) { tab.pinned = pinned }
            // Its sidebar's Files or Agents.
            tab.sidebar = (pane === leftOwner ? left.mode : pane.sidebarPlace?.mode)?.rawValue
            // Its files on this PC, and their previews, and the Extensions page, as on the Mac (an ssh host's, and git's
            // pages, aren't kept).
            var pages: [SavedSession.Page] = [], active: Int?
            for (i, item) in pane.editors.enumerated() {
                if item.key == "extensions" || item.key == WindowsExtensions.webPages.id {
                    if i == pane.activeEditor { active = pages.count }
                    pages.append((item.panel as? WebPagesPanel)?.saved ?? SavedSession.Page(path: "", page: item.key))
                    continue
                }
                let parts = item.key.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3, parts[1] == "local", parts[0] == "file" || parts[0] == "preview" else { continue }
                if i == pane.activeEditor { active = pages.count }
                pages.append(SavedSession.Page(path: String(parts[2]), preview: parts[0] == "preview" ? true : nil))
            }
            if !pages.isEmpty {
                tab.pages = pages
                tab.activePage = active
                tab.terminalHidden = pane.showsTerminal ? nil : true
                tab.editorFraction = pane.editorFraction
            }
            return tab
        }
        var session = SavedSession(tabs: tabs, groups: groups.map { .init(name: $0.name, color: $0.color.rawValue, collapsed: $0.collapsed) },
                                   active: activeIndex, splitFraction: splitFraction)
        Projects.save(groups: groups, panes: panes, into: &session)
        session.maximized = IsZoomed(hwnd)
        var placement = WINDOWPLACEMENT()
        placement.length = UINT(MemoryLayout<WINDOWPLACEMENT>.size)
        if GetWindowPlacement(hwnd, &placement) {
            let r = placement.rcNormalPosition
            session.frame = [r.left, r.top, r.right, r.bottom]
        }
        return session
    }

    func saveSession() {
        if panes.isEmpty { SavedSession.clear() } else { currentSession().save() }
    }

    /// The tabs, groups, split and frame of a saved session.
    private func restore(_ session: SavedSession) {
        if let f = session.frame, f.count == 4, f[2] > f[0], f[3] > f[1] {
            SetWindowPos(hwnd, nil, f[0], f[1], f[2] - f[0], f[3] - f[1], Win.SWP_NOZORDER | Win.SWP_NOACTIVATE)
        }
        splitFraction = session.splitFraction
        let groups = session.groups.map { saved -> TabGroup in
            let g = TabGroup(color: TabGroupColor(rawValue: saved.color) ?? .blue)
            g.name = saved.name
            g.collapsed = saved.collapsed
            return g
        }
        var restored: [(tab: Int, pane: TerminalPane)] = []
        for (n, tab) in session.tabs.enumerated() {
            // A folder that's gone starts the shell where it would otherwise.
            let folder = tab.folder.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            guard addPane(cwd: folder, restoring: tab.text, column: tab.column, shell: Shells.option(tab.shell), history: tab.history, paneID: tab.id) else { continue }
            if let last = panes.last { restored.append((n, last)) }
            panes.last?.customTitle = tab.title
            panes.last?.resumeOnShow = tab.resume
            panes.last?.chat.restored = tab.chat
            // Pinned to a folder that's still there: the sidebar comes back on it.
            var isFolder: ObjCBool = false
            if let pinned = tab.pinned, let restored = panes.last, FileManager.default.fileExists(atPath: pinned, isDirectory: &isFolder), isFolder.boolValue {
                restored.sidebarPlace = SidebarPlace(tree: FileTree.Place(root: pinned), pinned: pinned, followed: nil)
                if restored === leftOwner { restoreSidebarPlace(from: restored) }
            }
            // On Files or Agents, as it was.
            if let mode = tab.sidebar.flatMap(SidebarMode.init(rawValue:)), let restored = panes.last {
                if restored.sidebarPlace == nil { restored.sidebarPlace = SidebarPlace() }
                restored.sidebarPlace?.mode = mode
                if restored === leftOwner { left.setMode(mode) }
            }
            panes.last?.group = tab.group.flatMap { groups.indices.contains($0) ? groups[$0] : nil }
            // Its files come back above its terminal, those that are still there, the one that was showing showing; a
            // file tab comes back as one.
            let pane = activePane
            let pages = tab.pages ?? tab.file.map { [SavedSession.Page(path: $0, preview: nil)] } ?? []
            var shown: Int?
            for (i, page) in pages.enumerated() where page.page == "extensions" || page.page == WindowsExtensions.webPages.id
                || FileManager.default.fileExists(atPath: page.path) {
                if page.page == "extensions" { showExtensions() }
                else if page.page == WindowsExtensions.webPages.id {
                    guard WindowsExtensions.isInstalled(page.page ?? "") else { continue }
                    // On the page it showed, an agent's too.
                    if let id = page.site {
                        if let address = page.address { WebPagesStore.agentSites[id] = (WebSite(id: id, name: page.name ?? address, url: address), page.agentPane ?? "") }
                        if let pane = page.agentPane, page.address != nil { WebPagesPanel.starting = AgentPageUse(site: id, pane: pane, id: page.agentID ?? "here", opened: Date()) }
                        if let u = page.url, !u.isEmpty { WebPagesStore.lastURL[id] = u }
                    }
                    showWebPages(site: page.site, in: pane, focus: false)
                    WebPagesPanel.starting = nil
                }
                else if page.preview == true { showPreview(page.path, in: pane) } else { showFile(page.path, in: pane, focus: false) }
                if i == tab.activePage { shown = pane.editors.count - 1 }
            }
            if !pane.editors.isEmpty {
                pane.activeEditor = shown ?? pane.editors.count - 1
                if let fraction = tab.editorFraction { pane.editorFraction = fraction }
                if tab.terminalHidden == true || (tab.pages == nil && tab.file != nil) {
                    pane.showsTerminal = false
                    setEditorFocus(true, in: pane)
                } else {
                    setEditorFocus(false, in: pane)
                }
            }
        }
        // Projects come back: each worker knows who it is, each project's group its Lead, each opened tab who opened it.
        Projects.restore(session, panes: restored, groups: groups)
        normalizeColumns()
        if panes.indices.contains(session.active) { activate(session.active) }
        layoutChanged()
    }

    // MARK: - Projects (ProjectsWindows.swift)

    /// A tab for a project's worker or one an agent opened: at `index` (or the end of `column`), in `group`, shown or
    /// left in the background.
    @discardableResult
    func openProjectTab(cwd: String?, at index: Int?, column: Int, group: TabGroup?, select: Bool, environment: [String: String] = [:]) -> TerminalPane? {
        guard addPane(at: index, cwd: cwd, column: column, group: group, select: select, environment: environment) else { return nil }
        return newestPane
    }

    /// The pane made last (the highest id).
    private var newestPane: TerminalPane? { panes.max { $0.id < $1.id } }

    /// Moves a tab into `group` (at its end), or out of its group (just past its end), keeping each group's tabs together.
    func regroupForProject(_ pane: TerminalPane, into group: TabGroup?) {
        reorder { tabs in
            if let group { TabGroupOps.add(pane, to: group, in: &tabs) } else { TabGroupOps.remove(pane, in: &tabs) }
        }
    }

    /// Moves `pane` to just after `after`.
    func moveForProject(_ pane: TerminalPane, after: TerminalPane) {
        reorder { tabs in
            tabs.removeAll { $0 === pane }
            let at = (tabs.firstIndex { $0 === after }).map { $0 + 1 } ?? tabs.count
            tabs.insert(pane, at: at)
        }
    }

    /// Closes a tab (its shell stopped; it goes once that has ended).
    func closePane(_ pane: TerminalPane) {
        if let i = panes.firstIndex(where: { $0 === pane }) { closeTab(i) }
    }

    /// What would be saved now: for tests.
    func savedSessionForTest() -> SavedSession { currentSession() }

    /// A project's facts changed: the tab strip again.
    func projectsChanged() {
        ProjectPlaces.mayHaveChanged()
        settleTabScroll(showingActive: false)
        invalidate()
    }

    /// Asks first, as restarting stops what's running in the tabs (agents and ssh sessions carry on in the new one).
    func confirmRestart(fresh: Bool) {
        ask(fresh ? DialogModel(title: "Restart Solanum fresh?", message: "Everything open now closes, and Solanum starts again with a single new tab.",
                                primary: "Restart Fresh") { [weak self] in self?.restart(fresh: true) }
                  : DialogModel(title: "Restart Solanum?", message: "Your tabs, groups and splits come back as they are, and Claude Code, other agents and ssh sessions carry on where they were.",
                                primary: "Restart") { [weak self] in self?.restart(fresh: false) })
    }

    // MARK: - Questions

    /// A question asked over the window, Windows 11's way (see DialogView).
    private var dialog: DialogModel?

    func ask(_ question: DialogModel) {
        closeMenu()
        if palette != nil { closePalette() }
        dialog = question
        invalidate()
    }

    /// The button picked: the main one, then (when there is one) the other, then Cancel.
    private func answer(_ button: Int) {
        guard let current = dialog else { return }
        dialog = nil
        invalidate()
        if button == 0 { current.run() } else if button == 1, let other = current.other { other.run() }
    }

    private func dialogMouse(_ message: UINT, x: Float, y: Float) {
        guard var current = dialog else { return }
        let hit = DialogLayout(current, width: Float(clientWidth), height: Float(clientHeight), scale: scale, canvas: canvas).button(atX: x, y: y)
        switch message {
        case Win.WM_MOUSEMOVE: current.hovered = hit
        case Win.WM_LBUTTONDOWN, Win.WM_LBUTTONDBLCLK: current.pressed = hit
        case Win.WM_LBUTTONUP:
            if let hit, hit == current.pressed { return answer(hit) }
            current.pressed = nil
        default: break
        }
        if current.hovered != dialog?.hovered || current.pressed != dialog?.pressed {
            dialog = current
            invalidate()
        }
    }

    private func dialogKey(_ key: Int32) -> Bool {
        switch key {
        case Win.VK_RETURN, Win.VK_SPACE: answer(0)
        case Win.VK_ESCAPE: answer(Int.max)
        default: break
        }
        return true
    }

    /// For tests.
    var dialogTitle: String? { dialog?.title }

    // MARK: - Sheets

    /// A form over the window (see Sheet): it has the keyboard and the mouse until it closes.
    private(set) var sheet: Sheet?
    /// The system caret, made while a sheet's field has the keyboard: hidden, but where an IME puts its window.
    private var systemCaret = false

    func showSheet(_ s: Sheet) {
        closeMenu()
        if palette != nil { closePalette() }
        if let old = sheet { sheet = nil; old.closed() }
        s.invalidate = { [weak self] in self?.invalidate() }
        s.dismiss = { [weak self, weak s] in if let s { self?.closeSheet(s) } }
        s.openMenu = { [weak self] items, r in
            guard let self else { return }
            self.openMenu(items, x: r.x, y: r.maxY + 2 * self.scale, above: false, minWidth: r.width)
        }
        sheet = s
        s.focusFirst()
        // The keyboard comes back from a web page that had it, and the terminal shows it hasn't it.
        if let f = GetFocus(), f != hwnd, IsChild(hwnd, f) { SetFocus(hwnd) }
        if !panes.isEmpty { activePane.setFocused(false) }
        restartBlink()
        invalidate()
    }

    /// Closes `s` (if it's the one showing): the terminal has the keyboard back.
    func closeSheet(_ s: Sheet) {
        guard sheet === s else { return }
        closeMenu()
        sheet = nil
        if systemCaret { DestroyCaret(); systemCaret = false }
        if !panes.isEmpty { activePane.setFocused(isFocused) }
        invalidate()
        s.closed()
    }

    /// Puts the (hidden) system caret where the sheet's caret is, so an IME's composition opens there. After a frame, never
    /// within one: BeginPaint hides the window's caret and EndPaint shows it again, so one made between the two, which
    /// BeginPaint hadn't hidden, was left showing, and blinked over the sheet's own as each frame was drawn over it.
    private func placeSystemCaret() {
        guard let r = sheet?.caretRect else {
            if systemCaret { DestroyCaret(); systemCaret = false }
            return
        }
        if !systemCaret { systemCaret = CreateCaret(hwnd, nil, 1, Int32(r.height)) }
        if systemCaret { SetCaretPos(Int32(r.x), Int32(r.y)) }
    }

    /// Ctrl+Shift+R, as the Mac's Shift-Command-R: saves what's open, starts Solanum.exe (the newest build) and closes,
    /// so everything comes back in it. Fresh (Ctrl+Alt+Shift+R) brings nothing back.
    func restart(fresh: Bool) {
        if fresh { SavedSession.clear() } else { saveSession() }
        sessionHandled = true
        guard AppRestart.launch() else {
            sessionHandled = false
            return fileProblem()
        }
        PostMessageW(hwnd, Win.WM_CLOSE, 0, 0)
    }

    // MARK: - Jump to Prompt

    /// Ctrl+J, as the Mac's Command-J: the prompts sent to Claude Code in this tab, newest first, to search and jump
    /// to; then the commands run there.
    func showSentPrompts() {
        let pane = activePane
        // The chat's turns, while it shows: picking one scrolls to it.
        if pane.chat.shown {
            let list = pane.chat.promptList
            guard !list.isEmpty else { return fileProblem() }
            let items = list.map { p in PaletteItem(title: p.title, category: p.detail) { [weak pane] in pane?.chat.reveal(p.id) } }
            palette = PaletteModel(items: items, placeholder: "Jump to prompt…", icon: 0xE721, emptyMessage: "Nothing sent matches")
            hoveredPaletteRow = nil
            pane.setFocused(false)
            invalidate()
            return
        }
        let prompts = pane.sentPrompts(), commands = pane.finishedCommands()
        guard !prompts.isEmpty || !commands.isEmpty else { return fileProblem() }
        var items: [PaletteItem] = []
        if !prompts.isEmpty { items.append(.header("Prompts")) }
        for p in prompts.reversed() {
            let first = p.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? p.text
            items.append(PaletteItem(title: first, category: p.detail) { [weak self, weak pane] in self?.jump(to: p.stop, in: pane) })
        }
        if !commands.isEmpty { items.append(.header("Commands")) }
        for c in commands.reversed() {
            items.append(PaletteItem(title: c.command, category: c.failed ? "failed" : "") { [weak self, weak pane] in self?.jump(to: c.stop, in: pane) })
        }
        palette = PaletteModel(items: items, placeholder: prompts.isEmpty ? "Jump to command…" : "Jump to prompt…", icon: 0xE721, emptyMessage: "Nothing sent matches")
        hoveredPaletteRow = nil
        pane.setFocused(false)
        invalidate()
    }

    private func jump(to stop: TerminalPane.BlockStop, in pane: TerminalPane?) {
        guard let pane else { return }
        setEditorFocus(false, in: pane)
        pane.select(stop)
    }

    // MARK: - Pages above the terminal

    /// The column a tab is shown in, pages and terminal together.
    private func columnArea(for pane: TerminalPane) -> UIRect { isSplit && pane.column == 1 ? rightTerminalArea : terminalArea }

    func editorSplit(for pane: TerminalPane) -> EditorSplit {
        let span = cardSpan(for: pane)
        var split = EditorSplit(column: columnArea(for: pane), scale: scale, hasEditors: !pane.editors.isEmpty, showsTerminal: pane.showsTerminal,
                                fraction: pane.editorFraction)
        split.cardLeft = span.x0
        split.cardRight = span.x1
        split.cardBottom = layout.statusBar.y - (3 * scale).rounded()
        return split
    }

    private func editorStrip(for pane: TerminalPane, on target: Canvas? = nil) -> EditorStrip? {
        guard let strip = editorSplit(for: pane).strip else { return nil }
        return EditorStrip(canvas: target ?? canvas, strip: strip, scale: scale, items: pane.editors, scroll: pane.stripScroll)
    }

    /// Scrolls a tab's sub-tabs along by `pixels` (positive goes further along), as far as there is.
    private func scrollStrip(_ pane: TerminalPane, by pixels: Float) {
        guard let strip = editorStrip(for: pane) else { return }
        pane.stripScroll = min(max(min(pane.stripScroll, strip.maxScroll) + pixels, 0), strip.maxScroll)
        invalidate()
    }

    /// Brings the active sub-tab into view, when they don't all fit.
    private func revealActiveSubTab(_ pane: TerminalPane) {
        guard let strip = editorStrip(for: pane) else { return }
        pane.stripScroll = strip.revealing(pane.activeEditor)
    }

    /// Goes back to a page that's open already, with the keyboard. False if it isn't open.
    private func focusEditor(_ key: String, in pane: TerminalPane) -> Bool {
        guard let i = pane.editors.firstIndex(where: { $0.key == key }) else { return false }
        pane.activeEditor = i
        revealActiveSubTab(pane)
        setEditorFocus(true, in: pane)
        invalidate()
        return true
    }

    /// Opens a page above the tab's terminal, after the others, and gives it the keyboard unless `focus` is false.
    /// `reload` is false for a page moving from another tab, which keeps what it has (edits not yet saved among them).
    private func openEditor(_ item: EditorItem, in pane: TerminalPane, focus: Bool = true, reload: Bool = true) {
        let first = pane.editors.isEmpty
        pane.editors.append(item)
        pane.activeEditor = pane.editors.count - 1
        if first { pane.showsTerminal = true }
        revealActiveSubTab(pane)
        if focus { setEditorFocus(true, in: pane) }
        if reload { item.panel.reload() }
        // The terminal gives up room to the pages the first time they come.
        if first { layoutChanged() } else { invalidate() }
    }

    /// Closes a page; the one before it shows, or with none left the terminal has the column again.
    func closeEditor(_ panel: ColumnPanel, in pane: TerminalPane) {
        guard let i = pane.editors.firstIndex(where: { $0.panel === panel }) else { return }
        closeEditor(at: i, in: pane)
    }

    private func closeEditor(at i: Int, in pane: TerminalPane, force: Bool = false) {
        guard pane.editors.indices.contains(i) else { return }
        let item = pane.editors[i]
        if !force, item.panel.hasUnsavedChanges {
            pane.activeEditor = i
            let panel = item.panel
            ask(DialogModel(title: "Save changes to \(item.title)?", message: "Your changes will be lost if you don't save them.", primary: "Save",
                            other: ("Don't Save", { [weak self, weak pane, weak panel] in
                                if let self, let pane, let panel, let k = pane.editors.firstIndex(where: { $0.panel === panel }) { self.closeEditor(at: k, in: pane, force: true) }
                            })) { [weak self, weak pane, weak panel] in
                panel?.save { saved in
                    if saved, let self, let pane, let panel, let k = pane.editors.firstIndex(where: { $0.panel === panel }) { self.closeEditor(at: k, in: pane, force: true) }
                }
            })
            return
        }
        pane.editors.remove(at: i)
        (item.panel as? WebPagesPanel)?.closePages()
        if pane.editors.isEmpty {
            pane.activeEditor = 0
            // A file tab left with nothing closes, as on the Mac.
            if !pane.showsTerminal, let k = panes.firstIndex(where: { $0 === pane }) { return closeTab(k) }
            pane.showsTerminal = true
            setEditorFocus(false, in: pane)
            layoutChanged()
            return
        }
        if i < pane.activeEditor || pane.activeEditor >= pane.editors.count { pane.activeEditor = max(pane.activeEditor - 1, 0) }
        invalidate()
    }

    /// Hides or shows the terminal under the pages. With it hidden the keyboard stays with the pages.
    private func toggleTerminal(in pane: TerminalPane) {
        guard !pane.editors.isEmpty else { return }
        pane.showsTerminal.toggle()
        setEditorFocus(!pane.showsTerminal, in: pane)
        layoutChanged()
    }

    // MARK: - File tabs

    /// The tab a page is open in, wherever it's moved since it was opened.
    func owner(of panel: ColumnPanel) -> TerminalPane? { panes.first { pane in pane.editors.contains { $0.panel === panel } } }

    /// Where a new file tab goes in a column, unless it's said: just after the active tab when that's in the column, as
    /// on the Mac; else at the column's end.
    private func fileTabIndex(column: Int) -> Int? { activePane.column == column ? activeIndex + 1 : nil }

    /// A tab of its own for a file, as on the Mac: just the file, its terminal hidden (the button at the right of its
    /// strip shows it). The shell starts in the file's folder, on this PC.
    func openFileTab(_ path: String, remote: RemoteConnection? = nil, column: Int, at index: Int? = nil) {
        if AnyPath.isUnix(path) && remote == nil { return fileProblem() }
        let folder = remote == nil ? AnyPath.parent(path) : nil
        let from = panes.isEmpty ? nil : activePane
        guard addPane(at: index ?? fileTabIndex(column: column), cwd: folder, column: column) else { return }
        let pane = activePane
        joinGroup(pane, of: from, placed: index)
        showFile(path, in: pane, remote: remote, focus: true)
        becomeFileTab(pane)
    }

    /// The sub-tab open_file shows a file in (ShowingTools.swift), as `showFile` and `showPreview` key theirs.
    static func agentFileKey(_ path: String, rendered: Bool) -> String { (rendered ? "preview" : "file") + "\nlocal\n" + path }

    /// open_file (ShowingTools.swift): a file on this PC shown for an agent, without taking the keyboard: Markdown
    /// rendered, anything else in the file panel (a picture or PDF as itself, through MediaViewer; text in its editor at
    /// `line`). In `pane`, above its terminal; or in a new tab of its own at `index` in `pane`'s column, in the background,
    /// its terminal tucked away (Show Terminal opens a shell in the file's folder), as on the Mac. The tab it's in.
    func showFileForAgent(_ path: String, rendered: Bool, line: Int?, in pane: TerminalPane, newTabAt index: Int?, group: TabGroup?) -> TerminalPane? {
        func show(in tab: TerminalPane) {
            if rendered { showPreview(path, in: tab, focus: false) } else { showFile(path, in: tab, line: line, focus: false) }
        }
        guard let index else {
            show(in: pane)
            return pane
        }
        guard let new = openProjectTab(cwd: AnyPath.parent(path), at: min(index, panes.count), column: pane.column, group: group, select: false) else { return nil }
        show(in: new)
        new.showsTerminal = false
        setEditorFocus(true, in: new)
        layoutChanged()
        detailsChanged()
        return new
    }

    /// A file opened in a new tab from a tab (a link in it, its sidebar, one of its pages moved out) goes right after that
    /// tab and joins its group, as on the Mac and in Edge: put there outside the group, it split the group in two.
    /// (Given a place, the caller sees to the group.)
    private func joinGroup(_ tab: TerminalPane, of from: TerminalPane?, placed index: Int?) {
        guard index == nil, let from, let g = from.group, from.column == tab.column,
              let i = panes.firstIndex(where: { $0 === tab }), i > 0, panes[i - 1] === from else { return }
        tab.group = g
    }

    /// Hides a tab's terminal under its pages, the keyboard with them.
    private func becomeFileTab(_ pane: TerminalPane) {
        pane.showsTerminal = false
        setEditorFocus(true, in: pane)
        layoutChanged()
        detailsChanged()
    }

    /// Takes a page out of its tab, unsaved edits and all, to go somewhere else. A file tab left with nothing closes.
    private func detachEditor(at i: Int, from pane: TerminalPane) -> EditorItem? {
        guard pane.editors.indices.contains(i) else { return nil }
        let item = pane.editors.remove(at: i)
        if pane.editors.isEmpty {
            pane.activeEditor = 0
            if !pane.showsTerminal, let k = panes.firstIndex(where: { $0 === pane }) {
                closeTab(k)
            } else {
                pane.showsTerminal = true
                setEditorFocus(false, in: pane)
            }
        } else if i < pane.activeEditor || pane.activeEditor >= pane.editors.count {
            pane.activeEditor = max(pane.activeEditor - 1, 0)
        }
        return item
    }

    /// A page's sub-tab dragged to a tab strip: a file tab of its own there.
    private func moveEditorToOwnTab(at i: Int, from pane: TerminalPane, column: Int, at index: Int?) {
        // A file tab's only page is in a tab of its own already.
        if !pane.showsTerminal && pane.editors.count == 1 && pane.column == column { return }
        guard let item = pane.editors.indices.contains(i) ? pane.editors[i] : nil else { return }
        let folder = item.key.hasPrefix("file\nlocal\n") ? AnyPath.parent(String(item.key.dropFirst(11))) : pane.terminal.cwd
        guard addPane(at: index ?? fileTabIndex(column: column), cwd: folder, column: column) else { return }
        let tab = activePane
        joinGroup(tab, of: pane, placed: index)
        _ = detachEditor(at: i, from: pane)
        openEditor(item, in: tab, focus: true, reload: false)
        becomeFileTab(tab)
    }

    /// A page's sub-tab dragged onto the other column's terminal: it goes above that column's tab's terminal.
    private func moveEditor(at i: Int, from pane: TerminalPane, into target: TerminalPane) {
        guard target !== pane, let item = detachEditor(at: i, from: pane) else { return }
        if let k = panes.firstIndex(where: { $0 === target }) { activate(k) }
        openEditor(item, in: target, focus: true, reload: false)
        layoutChanged()
    }

    /// A page's sub-tab held down, which may be dragged: along its strip, to put it somewhere else there; to a tab strip,
    /// for a file tab of its own; or over the other column's terminal, to go above it there. Let go without moving, it's
    /// a click, which the strip deals with.
    private var stripPress: (pane: TerminalPane, index: Int, x: Float, y: Float, dragging: Bool)?
    /// While one's dragged over the other column: that column, which lights up.
    private var editorDropColumn: Int?
    /// While one's dragged along its own strip: the sub-tab it would go in front of (the count, for the end).
    private var stripInsert: Int?

    /// Starts dragging the sub-tab held down: it lifts, and a copy of it follows the pointer from where it was grabbed.
    private func beginStripDrag(_ press: inout (pane: TerminalPane, index: Int, x: Float, y: Float, dragging: Bool)) {
        press.dragging = true
        stripPress = press
        SetCapture(hwnd)
        guard press.pane.editors.indices.contains(press.index), let strip = editorStrip(for: press.pane) else { return }
        let item = press.pane.editors[press.index], r = strip.tabs[press.index].rect
        dragGhost = DragGhost(title: item.title, glyph: item.glyph, x: press.x, y: press.y, grabX: press.x - r.x, grabY: press.y - r.y)
    }

    private func stripDragMouse(_ message: UINT, x: Float, y: Float) -> Bool {
        guard var press = stripPress else { return false }
        switch message {
        case Win.WM_MOUSEMOVE:
            if !press.dragging {
                guard abs(x - press.x) > 4 * scale || abs(y - press.y) > 4 * scale else { return false }
                beginStripDrag(&press)
            }
            dragGhost?.x = x
            dragGhost?.y = y
            fileDragPoint = (x, y)
            stripInsert = nil
            editorDropColumn = nil
            if let strip = editorStrip(for: press.pane), let along = stripAlong(strip, x: x, y: y) {
                // Along its own strip: where it would go there. Near either end of sub-tabs that don't all fit, they
                // scroll that way.
                let v = strip.viewport, edge = 24 * scale
                if strip.overflows && x < v.x + edge { scrollStrip(press.pane, by: -12 * scale) }
                if strip.overflows && x > v.maxX - edge { scrollStrip(press.pane, by: 12 * scale) }
                stripInsert = editorStrip(for: press.pane)?.insertion(atX: along) ?? strip.insertion(atX: along)
            } else {
                editorDropColumn = editorDropPane(atX: x, y: y, from: press.pane)?.column
            }
            invalidate()
            return true
        case Win.WM_LBUTTONUP:
            stripPress = nil
            guard press.dragging else { return false }
            ReleaseCapture()
            let insert = stripInsert
            fileDragPoint = nil
            editorDropColumn = nil
            stripInsert = nil
            dragGhost = nil
            if let spot = tabBarSpot(atX: x, y: y) {
                moveEditorToOwnTab(at: press.index, from: press.pane, column: spot.column, at: spot.at)
            } else if let insert {
                moveSubTab(in: press.pane, from: press.index, to: insert)
            } else if let target = editorDropPane(atX: x, y: y, from: press.pane) {
                moveEditor(at: press.index, from: press.pane, into: target)
            }
            invalidate()
            return true
        default:
            return false
        }
    }

    /// Whether a point is along a strip (a little above or below it counts), and where along its sub-tabs.
    private func stripAlong(_ strip: EditorStrip, x: Float, y: Float) -> Float? {
        let s = strip.strip, slack = 14 * scale
        guard y >= s.y - slack, y <= s.maxY + slack, x >= s.x, x <= s.maxX else { return nil }
        return min(max(x, strip.viewport.x), strip.viewport.maxX)
    }

    /// Puts a sub-tab in front of the one at `insert` (or at the end), keeping the same one active.
    private func moveSubTab(in pane: TerminalPane, from i: Int, to insert: Int) {
        guard pane.editors.indices.contains(i), insert != i, insert != i + 1 else { return }
        let active = pane.editors.indices.contains(pane.activeEditor) ? pane.editors[pane.activeEditor] : nil
        let item = pane.editors.remove(at: i)
        pane.editors.insert(item, at: min(insert > i ? insert - 1 : insert, pane.editors.count))
        pane.activeEditor = active.flatMap { a in pane.editors.firstIndex { $0 === a } } ?? 0
        invalidate()
    }

    // MARK: - What's dragged, under the pointer

    /// A copy of what's dragged (a tab, a group's chip, a sub-tab, a sidebar's file), drawn under the pointer wherever it
    /// goes, held where it was grabbed, so it's plain what's being moved.
    struct DragGhost {
        var title: String
        var glyph: UInt16?
        var x: Float, y: Float
        /// Where in it the pointer has it.
        var grabX: Float, grabY: Float
        var color: UInt32? = nil
    }
    private var dragGhost: DragGhost?

    private func drawDragGhost(on target: Canvas) {
        guard let g = dragGhost else { return }
        let s = scale, c = target.raw, pixels = 11.5 * s, accent = g.color ?? TerminalPalette.accent
        let units = Array(g.title.utf16)
        let text = sol_canvas_measure_label(c, units, Int32(units.count), pixels, 0)
        let iconWidth: Float = g.glyph != nil ? 22 * s : 0
        let w = min(max(text + iconWidth + 28 * s, 90 * s), 280 * s).rounded(), h = (28 * s).rounded()
        let x = (g.x - min(max(g.grabX, 10 * s), w - 10 * s)).rounded(), y = (g.y - min(max(g.grabY, 6 * s), h - 6 * s)).rounded()
        // Lifted off the window: a shadow under it, and an accent edge.
        sol_canvas_fill_rounded(c, x + 2 * s, y + 5 * s, w, h, 8 * s, 0x000000, 0.22)
        sol_canvas_fill_rounded(c, x + 1 * s, y + 2 * s, w, h, 8 * s, 0x000000, 0.18)
        sol_canvas_fill_rounded(c, x, y, w, h, 7 * s, TerminalPalette.surface, 1)
        sol_canvas_fill_rounded(c, x, y, w, h, 7 * s, accent, 0.10)
        sol_canvas_stroke_rounded(c, x + 0.75 * s, y + 0.75 * s, w - 1.5 * s, h - 1.5 * s, 7 * s, accent, 0.9, 1.5 * s)
        var tx = x + 12 * s
        if let glyph = g.glyph {
            sol_canvas_draw_icon(c, tx - 2 * s, y, 18 * s, h, glyph, 10.5 * s, accent, 0.95)
            tx += iconWidth
        }
        sol_canvas_draw_label(c, tx, y, x + w - 10 * s - tx, h, units, Int32(units.count), pixels, 0, TerminalPalette.foreground, 1)
    }

    /// While split, the other column's tab, when a sub-tab's dragged over its terminal.
    private func editorDropPane(atX x: Float, y: Float, from pane: TerminalPane) -> TerminalPane? {
        guard isSplit, layout.part(atX: x, y: y) == .terminal else { return nil }
        let under = self.pane(atX: x)
        return under.column != pane.column ? under : nil
    }

    /// The keyboard to the pages or to the terminal. The terminal's cursor shows hollow while the pages have it.
    func setEditorFocus(_ on: Bool, in pane: TerminalPane) {
        let wanted = !pane.editors.isEmpty && (on || !pane.showsTerminal)
        if pane.editorFocused != wanted {
            pane.editorFocused = wanted
            invalidate()
        }
        // The page and a sidebar don't both have the keyboard.
        if wanted && on && sidebarHasFocus {
            left.isFocused = false
            right.isFocused = false
        }
        if pane === activePane { pane.setFocused(isFocused && !wanted && !sidebarHasFocus) }
    }

    /// While the line between the pages and the terminal is dragged: the tab it belongs to.
    private weak var draggingEditorLine: TerminalPane?
    private var hoveredStrip: (pane: UInt, part: EditorStrip.Part)?

    /// The pointer has left a tab's pages: nothing there stays hovered.
    private func leaveEditors() {
        for pane in visiblePanes { pane.panel?.mouseLeft() }
        if hoveredStrip != nil {
            hoveredStrip = nil
            invalidate()
        }
    }

    /// The mouse over a tab's pages, their strip or the line under them. True if it dealt with it.
    private func editorMouse(_ message: UINT, part: WindowPart, x: Float, y: Float) -> Bool {
        if let pane = draggingEditorLine {
            if message == Win.WM_MOUSEMOVE {
                pane.editorFraction = editorSplit(for: pane).fraction(atY: y)
                invalidate()
            } else if message == Win.WM_LBUTTONUP {
                draggingEditorLine = nil
                ReleaseCapture()
                layoutChanged()
            }
            return true
        }
        guard !terminalHasMouse, part == .terminal else {
            leaveEditors()
            return false
        }
        let under = pane(atX: x), split = editorSplit(for: under)
        guard let editor = split.editor else {
            leaveEditors()
            return false
        }
        if let line = split.divider, line.contains(x, y) {
            leaveEditors()
            if message == Win.WM_LBUTTONDOWN {
                draggingEditorLine = under
                SetCapture(hwnd)
            }
            return true
        }
        guard editor.contains(x, y) else {
            leaveEditors()
            return false
        }
        let presses = [Win.WM_LBUTTONDOWN, Win.WM_RBUTTONDOWN, Win.WM_MBUTTONDOWN, Win.WM_LBUTTONDBLCLK]
        if presses.contains(message) {
            // A press on a tab's pages gives them the keyboard (and its column, while split).
            if under !== activePane, let i = panes.firstIndex(where: { $0 === under }) { activate(i) }
            setEditorFocus(true, in: under)
        }
        if message == Win.WM_MOUSEMOVE { setHovered(.terminal, nonClient: false) }
        if let strip = editorStrip(for: under), strip.strip.contains(x, y) {
            under.panel?.mouseLeft()
            let stripPart = strip.part(atX: x, y: y)
            let before = hoveredStrip
            hoveredStrip = stripPart.map { (under.id, $0) }
            if before?.pane != hoveredStrip?.pane || before?.part != hoveredStrip?.part { invalidate() }
            switch (message, stripPart) {
            case (Win.WM_LBUTTONDOWN, .tab(let i)?):
                // Held, it may be dragged off the strip (see `stripDragMouse`).
                stripPress = (under, i, x, y, false)
            case (Win.WM_LBUTTONUP, .tab(let i)?):
                under.activeEditor = i
                revealActiveSubTab(under)
                invalidate()
            case (Win.WM_LBUTTONUP, .scrollLeft?), (Win.WM_LBUTTONUP, .scrollRight?):
                // A sub-tab's width or so at a time, as the tab bar's arrows go.
                scrollStrip(under, by: (stripPart == .scrollLeft ? -1 : 1) * 160 * scale)
            case (Win.WM_LBUTTONUP, .close(let i)?), (Win.WM_MBUTTONUP, .tab(let i)?), (Win.WM_MBUTTONUP, .close(let i)?):
                closeEditor(at: i, in: under)
            case (Win.WM_LBUTTONUP, .terminal?):
                toggleTerminal(in: under)
            default: break
            }
            return true
        }
        if hoveredStrip != nil {
            hoveredStrip = nil
            invalidate()
        }
        if let panel = under.panel, let page = split.page {
            _ = panel.mouse(message, x: x, y: y, in: page, scale: scale)
            if message == Win.WM_LBUTTONDOWN { restartBlink() }
        }
        return true
    }

    /// Draws a tab's pages (strip and active page), its terminal, and the line between.
    /// With `part`, only that much of the window is being drawn: pages above the terminal that aren't in it are left.
    private func drawColumn(_ pane: TerminalPane, on target: Canvas, snapshot: Bool, part: UIRect? = nil) {
        let split = editorSplit(for: pane)
        // While the sidebar slides, the terminal (its size held) is cut off at its card's edge.
        if holdsSize {
            let span = cardSpan(for: pane)
            sol_canvas_push_clip(target.raw, span.x0, layout.tabBarHeight, span.x1 - span.x0, layout.statusBar.y - layout.tabBarHeight)
        }
        defer { if holdsSize { sol_canvas_pop_clip(target.raw) } }
        if (split.showsTerminal || pane.editors.isEmpty) && pane.chat.shown {
            // Claude Code as a chat, in place of its terminal; while the sidebar slides, at the width it had, laid out
            // again once, when the slide ends.
            var a = area(for: pane)
            if holdsSize, let w = heldChatWidths[pane.id] { a.width = w }
            pane.chat.draw(on: target, in: a, scale: scale, focused: snapshot ? pane === activePane : pane === activePane && pane.focused && !pane.editorFocused)
        } else if split.showsTerminal || pane.editors.isEmpty {
            if snapshot {
                target.terminalArea = area(for: pane)
                var renderer = TerminalRenderer(canvas: target, terminal: pane.terminal)
                renderer.scrollOffset = pane.scrollOffset
                renderer.focused = pane === activePane && !pane.editorFocused
                renderer.drawContents()
                pane.drawOverlays(on: target)
            } else {
                pane.draw(cursorShown: pane === activePane ? cursorShown : true, style: cursorStyleCode)
            }
            // Its scrollback's bar, down its right edge.
            let m = pane.scrollMetrics
            ScrollBars.draw(id: "terminal:\(pane.id)", on: target, track: area(for: pane), axis: .vertical, total: m.total, visible: m.visible,
                            offset: m.top, scale: scale) { [weak pane] in pane?.scroll(toTop: $0) }
        }
        if split.showsTerminal || pane.editors.isEmpty { pane.chat.drawHeader(on: target, in: chatHeaderArea(for: pane), scale: scale) }
        guard let editor = split.editor, let strip = editorStrip(for: pane, on: target) else { return }
        if let part, !part.meets(UIRect(x: editor.x, y: editor.y, width: editor.width, height: editor.height + split.bandHeight)) { return }
        sol_canvas_backdrop_rect(target.raw, editor.x, editor.y, editor.width, editor.height, TerminalPalette.background)
        let held = stripPress.flatMap { $0.dragging && $0.pane === pane ? $0 : nil }
        if let page = split.page, let panel = pane.panel {
            // The caret blinks with the terminal's cursor while the page has the keyboard (steady in a snapshot).
            FileEditorPanel.caretShown = snapshot || !(pane === activePane && pane.editorFocused) || cursorShown
            panel.draw(on: target, in: page, scale: scale)
            // A rounded panel in the card, as on the Mac: the card shows outside its corners. Square at the top left while
            // the first sub-tab, active, runs straight down into it there.
            let r = EditorStrip.radius(scale), shape = [page.x, page.y, page.width, page.height]
            shape.withUnsafeBufferPointer { sol_canvas_backdrop_frame(target.raw, page.x, page.y, page.width, page.height, $0.baseAddress, 1, r, TerminalPalette.background) }
            if strip.docked(active: pane.activeEditor, dragged: held?.index)?.flush == true {
                sol_canvas_backdrop_rect(target.raw, page.x, page.y, r, r, TerminalPalette.page)
            }
        }
        strip.draw(active: pane.activeEditor, hovered: hoveredStrip?.pane == pane.id ? hoveredStrip?.part : nil, showsTerminal: pane.showsTerminal,
                   focused: pane.editorFocused && pane === activePane, dragged: held?.index, marker: held == nil ? nil : stripInsert)
        if split.showsTerminal {
            Self.drawBand(UIRect(x: editor.x, y: editor.maxY, width: editor.width, height: split.bandHeight), vertical: false, on: target, scale: scale,
                          active: draggingEditorLine === pane)
        }
    }

    // MARK: - Files changed this prompt

    /// The pill and panel over the focused tab's terminal (see PromptChangesPanel).
    private(set) lazy var promptPanel: PromptChangesPanel = {
        let p = PromptChangesPanel()
        p.invalidate = { [weak self] in self?.invalidate() }
        p.animate = { [weak self] in
            guard let self else { return }
            _ = SetTimer(self.hwnd, Self.promptPanelTimer, 16, nil)
        }
        p.openFile = { [weak self] pane, path in self?.showFile(path, in: pane) }
        p.onExpand = { [weak self] in self?.agentsPill.collapse(animated: false) }
        return p
    }()

    /// A tab's tracker has news: the pill and panel show it.
    func promptChangesChanged(_ pane: TerminalPane) {
        promptPanel.trackerChanged(pane.promptChanges)
        invalidate()
    }

    private func drawPromptPanel(on target: Canvas) {
        guard !panes.isEmpty else { return }
        let pane = activePane
        var terminal = area(for: pane)
        // The terminal's find bar (Ctrl+F) sits where they would: they move down under it, 8 below, rather than behind it.
        if let find = pane.findBar?.bar.box {
            let top = find.maxY - 2 * scale
            terminal = UIRect(x: terminal.x, y: top, width: terminal.width, height: max(0, terminal.maxY - top))
        }
        // On the edge strip (Settings › Pills go): the strip, and the pills' panels opened from it just left of it.
        if showsEdgeStrip {
            let strip = layout.edgeStrip
            agentsPill.onEdge = true
            agentsPill.follow(showsAgentsPill ? pane : nil)
            promptPanel.below = 0
            promptPanel.follow(pane)
            // (The strip itself is drawn after the cards' frame, which covers the gap it's in: see drawEdgeStrip.)
            // The panels' own frames sit inside the area's right, clear of a terminal's scrollbar: this puts their right
            // edge just left of the strip, their top level with its top.
            let beside = UIRect(x: terminal.x, y: strip.y - 4 * scale, width: max(0, strip.x - 6 * scale + PromptChangesPanel.barStrip * scale - terminal.x),
                                height: strip.height + 4 * scale)
            // Their pills aren't drawn here: nothing of them is left to click (switched to the strip, they're gone at once).
            if promptPanel.expanded || promptPanel.isAnimating { promptPanel.draw(over: pane, area: beside, canvas: target, scale: scale) } else { promptPanel.notShown() }
            if agentsPill.expanded || agentsPill.isAnimating { agentsPill.draw(over: pane, area: beside, canvas: target, scale: scale) } else { agentsPill.notShown() }
            return
        }
        agentsPill.onEdge = false
        // The agents pill, top right of the focused terminal; its files-changed pill under it. A tab showing only a page
        // or a file has it over that page instead, under the page's sub-tabs, as the edge strip shows on every tab.
        agentsPill.follow(showsAgentsPill ? pane : nil)
        let agentsShown = showsAgentsPill && !AgentsRunning.shared.entries.isEmpty
        let pillArea = !pane.showsTerminal ? editorSplit(for: pane).page ?? terminal : terminal
        promptPanel.below = agentsShown && pane.showsTerminal
            ? agentsPill.pillFrame(in: terminal, PanelPaint(canvas: target, scale: scale)).maxY - terminal.y - 2 * scale : 0
        promptPanel.follow(pane)
        promptPanel.draw(over: pane, area: terminal, canvas: target, scale: scale)
        if agentsShown || agentsPill.isAnimating { agentsPill.draw(over: pane, area: pillArea, canvas: target, scale: scale) }
    }

    /// The edge strip, when the pills go there, with the card beside it or the news over the focused terminal: after the
    /// cards' frame (drawCards), as the strip is in the gap at the terminals' right that the frame paints.
    private func drawEdgeStrip(on target: Canvas) {
        guard showsEdgeStrip else { return }
        let pane = activePane
        var terminal = area(for: pane)
        if let find = pane.findBar?.bar.box {
            let top = find.maxY - 2 * scale
            terminal = UIRect(x: terminal.x, y: top, width: terminal.width, height: max(0, terminal.maxY - top))
        }
        let files = edgeStrip.filesForTest ?? promptPanel.stripFiles(over: pane)
        edgeStrip.draw(on: target, strip: layout.edgeStrip, terminal: terminal, scale: scale, here: pane, files: files,
                       panelOpen: agentsPill.expanded || promptPanel.expanded)
    }

    // MARK: - Agents running

    /// Over the focused terminal (or a tab's page, when it shows only that): the pill on in Settings. Not in a window
    /// showing the Agents side, which lists them itself.
    var showsAgentsPill: Bool {
        AppSettings.shared.agentsPill && !panes.isEmpty && (!showsAgentsSide || AppSettings.shared.pillsOnEdge)
    }

    /// The pills go down the window's right edge instead (Settings › Pills go › Edge strip), while either is on.
    var showsEdgeStrip: Bool {
        AppSettings.shared.pillsOnEdge && !panes.isEmpty && (AppSettings.shared.agentsPill || AppSettings.shared.filesChangedPill)
    }

    /// The edge strip (see EdgeStrip).
    private(set) lazy var edgeStrip: EdgeStrip = {
        let e = EdgeStrip()
        e.invalidate = { [weak self] in self?.invalidate() }
        e.animate = { [weak self] in
            guard let self else { return }
            _ = SetTimer(self.hwnd, Self.promptPanelTimer, 16, nil)
        }
        e.openAgents = { [weak self] in self?.agentsPill.expand() }
        e.openFiles = { [weak self] in self?.promptPanel.expand() }
        e.openSite = { [weak self] id, here in self?.openTile(id, here: here) }
        e.showExtensions = { [weak self] r in self?.openExtensionsPopover(beside: r) }
        e.showTileMenu = { [weak self] id, r in
            guard let self, let items = ExtensionTiles.menu(id, in: self, unpin: "Unpin from Edge Strip") else { return }
            self.edgeMenu(items, beside: r, width: 220 * self.scale)
        }
        return e
    }()

    /// The left sidebar is out, on its Agents side.
    var showsAgentsSide: Bool { left.isVisible && left.mode == .agents }

    private(set) lazy var agentsPill: AgentsPill = {
        let p = AgentsPill()
        p.invalidate = { [weak self] in self?.invalidate() }
        p.animate = { [weak self] in
            guard let self else { return }
            _ = SetTimer(self.hwnd, Self.promptPanelTimer, 16, nil)
        }
        p.onExpand = { [weak self] in self?.promptPanel.collapse(animated: false) }
        return p
    }()

    /// What the agents pills show, as this window last drew it.
    private var agentsShownSignature = ""

    /// The agents or their news changed: drawn again.
    func agentsChanged() {
        agentsShownSignature = ""
        invalidate()
    }

    // MARK: - The Agents side and projects

    /// The left sidebar's Agents side (see AgentRail).
    private(set) lazy var agentRail: AgentRail = {
        let r = AgentRail()
        r.invalidate = { [weak self] in self?.invalidate() }
        r.showInSplit = { [weak self] t in self?.showInSplit(t) }
        r.showFull = { [weak self] t in self?.showFull(t) }
        r.showMenu = { [weak self] items, x, y in self?.openMenu(items, x: x, y: y, above: false) }
        return r
    }()

    /// The projects seen last, for knowing when one starts.
    private var knownProjects: Set<ObjectIdentifier> = []
    /// When the Agents side was last drawn again for the tabs agents opened.
    private var railRedrawnAt = Date.distantPast
    /// Tabs already put on Agents for being in a project.
    private var shownAgents: Set<ObjectIdentifier> = []

    /// A project started, ended, or its workers' facts changed: drawn again. One starting here shows the Agents side, if
    /// the sidebar's out, as on the Mac.
    private func projectBookChanged() {
        let now = Set(ProjectBook.projects.map(ObjectIdentifier.init))
        let started = ProjectBook.projects.filter { !knownProjects.contains(ObjectIdentifier($0)) }
        knownProjects = now
        if left.isVisible, !panes.isEmpty, started.contains(where: { p in panes.contains { $0 === p.lead } }), left.mode != .agents {
            setSidebarMode(.agents)
        }
        // Its Lead's and workers' tabs here show Agents too, each the first time it's seen in a project (as the Mac's
        // worker tabs, made without being shown, take the Agents showing); a choice made in one afterwards is its own.
        if left.isVisible {
            for p in ProjectBook.projects {
                let members = [p.lead].compactMap { $0 } + p.workers.compactMap(\.pane)
                for t in members where panes.contains(where: { $0 === t }) && !shownAgents.contains(ObjectIdentifier(t)) {
                    shownAgents.insert(ObjectIdentifier(t))
                    if t === leftOwner { continue }
                    if t.sidebarPlace == nil { t.sidebarPlace = SidebarPlace() }
                    t.sidebarPlace?.mode = .agents
                }
            }
        }
        agentsShownSignature = ""
        invalidate()
    }

    /// Ctrl+` (Ctrl+Shift+` back): through the project the tab you're in belongs to, its Lead then each worker in turn.
    func stepInProject(_ by: Int) {
        guard !panes.isEmpty else { return }
        let tab = activePane
        guard let p = ProjectBook.project(of: tab) ?? ProjectBook.project(for: tab.group) else { _ = MessageBeep(UINT(0x30)); return }
        let members = panes.filter { t in t === p.lead || p.workers.contains { $0.pane === t } }
        guard let next = ProjectCycle.step(members, lead: { $0 === p.lead }, current: { $0 === tab }, by: by),
              let i = panes.firstIndex(where: { $0 === next }) else { _ = MessageBeep(UINT(0x30)); return }
        selectTab(i)
    }

    // MARK: - Search in Project Folder

    private struct Search {
        let folder: String
        let place: GitPlace
        var query = ""
        var options = SearchOptions()
        var results: [WorkspaceMatch] = []
        var running = false
        /// It hit the time limit.
        var stopped = false
        var generation = 0
    }
    private var search: Search?

    /// Ctrl+Shift+F: the text of the files under the folder the sidebar is on (or the terminal's), as on the Mac.
    /// `from`: the sidebar whose magnifying glass was pressed, which searches its own folder.
    func showSearch(from pressed: FileSidebar? = nil, query: String = "", options: SearchOptions? = nil, replacement: String? = nil) {
        let pane = pressed.map { self.pane(for: $0) } ?? activePane
        let sidebar = pressed ?? (pane.column == 1 && rightIsShowing ? right : left)
        let onHost = pane.sshArguments != nil
        let folder = (sidebar.isVisible ? sidebar.tree.root : nil).flatMap { AnyPath.isUnix($0) == onHost ? $0 : nil }
            ?? (onHost ? pane.remoteFolder : pane.terminal.cwd)
        guard let folder else { return fileProblem() }
        let place = GitPlace(dir: folder, remote: onHost ? pane.remote : nil)
        guard !onHost || place.remote?.state == .ready else { return fileProblem() }
        search = Search(folder: folder, place: place)
        // VS Code's find bar: toggles, and a replace field (shown again as it was after replacing).
        let find = PaletteModel.Find()
        if let options { find.options = options }
        let model = PaletteModel(query: "", placeholder: "Search in \(AnyPath.name(folder))…", icon: 0xE721,
                                 emptyMessage: "Type to search the files in \(AnyPath.name(folder))") { [weak self] typed in self?.searchRows(typed) ?? [] }
        model.find = find
        find.onChange = { [weak self] in
            self?.palette?.refresh()
            self?.invalidate()
        }
        find.onReplaceAll = { [weak self] replacement in self?.replaceInFiles(nil, lines: nil, with: replacement, confirm: true) }
        palette = model
        if let replacement {
            model.toggleReplace()
            model.setReplacement(replacement)
            model.switchField()
        }
        if !query.isEmpty { model.setQuery(query) }
        activePane.setFocused(false)
        invalidate()
    }

    /// Replaces the search's occurrences: in every file found (`paths` nil), or some, all of each file's or only on
    /// `lines`. Files on this PC; then the search again, saying what was done.
    private func replaceInFiles(_ paths: [String]?, lines: [String: Set<Int>]?, with replacement: String, confirm: Bool) {
        guard let s = search, let palette, !s.query.isEmpty, !s.results.isEmpty else { return }
        guard s.place.remote == nil else {
            palette.setNote("Replacing on an ssh host isn't available on Windows yet")
            return invalidate()
        }
        let files = paths ?? Array(Set(s.results.map(\.path))).sorted()
        let query = s.query, options = s.options, folder = s.folder
        let n = s.results.filter { files.contains($0.path) && (lines?[$0.path]?.contains($0.line) ?? true) }
            .reduce(0) { $0 + WorkspaceMatch.occurrences(of: query, in: $1.text, options: options) }
        let go = { [weak self] in
            var count = 0, changed = 0
            var failed: [String] = []
            for rel in files {
                let path = WindowsPath.join(folder, rel.replacingOccurrences(of: "/", with: "\\"))
                guard let data = FileManager.default.contents(atPath: path), let text = String(data: data, encoding: .utf8) else { failed.append(rel); continue }
                let r = WorkspaceMatch.replacing(query, with: replacement, in: text, options: options, lines: lines?[rel])
                guard r.count > 0 else { continue }
                if (try? Data(r.text.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)) != nil { count += r.count; changed += 1 } else { failed.append(rel) }
            }
            guard let self else { return }
            var note = "Replaced \(count) in \(changed) file\(changed == 1 ? "" : "s")"
            if !failed.isEmpty { note += " \u{00B7} couldn't write \(failed.joined(separator: ", "))" }
            // The search again, as it was, with what was done.
            if self.palette == nil { self.showSearch(query: query, options: options, replacement: replacement) }
            self.search?.query = ""
            self.palette?.setNote(note)
            self.palette?.refresh()
            self.invalidate()
        }
        guard confirm else { return go() }
        ask(DialogModel(title: "Replace \(n) occurrence\(n == 1 ? "" : "s") in \(files.count) file\(files.count == 1 ? "" : "s")?",
                        message: "With \u{201C}\(replacement)\u{201D}." + (s.results.count >= WorkspaceMatch.limit ? " Only the files listed (the first \(WorkspaceMatch.limit) results) are changed." : ""),
                        primary: "Replace", run: go))
    }

    /// As the Mac's: a header for each file and its matching lines under it, the query highlighted by being selected
    /// when one's opened, and a count of results and files.
    private func searchRows(_ typed: String) -> [PaletteItem] {
        guard var s = search else { return [] }
        let query = typed.trimmingCharacters(in: .whitespaces)
        let options = palette?.find?.options ?? SearchOptions()
        if query != s.query || options != s.options {
            // A note of what was replaced lasts until the search is changed by hand.
            if !s.query.isEmpty { palette?.setNote(nil) }
            s.query = query
            s.options = options
            s.results = []
            s.generation += 1
            let enough = query.count >= 2 || (options.regex && !query.isEmpty)
            let valid = !options.regex || WorkspaceMatch.expression(query, options: options) != nil
            s.running = enough && valid
            s.stopped = false
            search = s
            if enough && valid { startSearch(query, options: options, generation: s.generation) }
        }
        let shown = AnyPath.name(s.folder)
        guard !query.isEmpty else { return [] }
        guard query.count >= 2 || options.regex else { return [.header("Keep typing\u{2026}")] }
        if options.regex, WorkspaceMatch.expression(query, options: options) == nil { return [.header("Not a valid regular expression")] }
        let folder = s.folder, remote = s.place.remote
        let matches = Array(s.results.prefix(WorkspaceMatch.limit))
        // Occurrences, per line and per file (a line can hold several).
        let perLine = matches.map { WorkspaceMatch.occurrences(of: query, in: $0.text, options: options) }
        var perFile: [String: Int] = [:]
        for (i, m) in matches.enumerated() { perFile[m.path, default: 0] += perLine[i] }
        var rows: [PaletteItem] = []
        var last: String?
        for (i, m) in matches.enumerated() {
            if m.path != last {
                let k = perFile[m.path] ?? 0
                var header = PaletteItem.header("\(m.path)  \u{00B7}  \(k) match\(k == 1 ? "" : "es")")
                header.keepsCase = true
                rows.append(header)
                last = m.path
            }
            let path = remote != nil ? AnyPath.join(folder, m.path) : WindowsPath.join(folder, m.path.replacingOccurrences(of: "/", with: "\\"))
            var item = PaletteItem(title: WorkspaceMatch.excerpt(m.text, query: query, options: options),
                                   category: perLine[i] > 1 ? "line \(m.line) \u{00B7} \(perLine[i])\u{00D7}" : "line \(m.line)") { [weak self] in
                guard let self else { return }
                self.showFile(path, in: self.activePane, remote: remote, line: m.line, text: query)
            }
            // With Replace open: Ctrl+Enter in its file, Alt+Enter on its line.
            item.alternate = { [weak self] in
                guard let self, let p = self.palette else { return }
                self.replaceInFiles([m.path], lines: nil, with: p.replacement, confirm: false)
            }
            item.optionAlternate = { [weak self] in
                guard let self, let p = self.palette else { return }
                self.replaceInFiles([m.path], lines: [m.path: [m.line]], with: p.replacement, confirm: false)
            }
            rows.append(item)
        }
        let files = perFile.count, total = perLine.reduce(0, +)
        let count = s.results.count > matches.count ? "\(total)+ results (the first \(matches.count) lines)"
            : s.running ? "Searching\u{2026} \(total) so far"
            : s.stopped ? "\(total), stopped after 20 seconds"
            : "\(total) result\(total == 1 ? "" : "s")"
        // What Replace just did, before the count (or, every occurrence replaced, before saying none are left).
        let note = palette?.note.map { $0 + " \u{00B7} " } ?? ""
        if rows.isEmpty {
            return [.header(note + (s.running ? "Searching\u{2026}" : s.stopped ? "Nothing found before the 20 second limit"
                            : "Nothing in \(shown) has \u{201C}\(query)\u{201D}"))]
        }
        rows.insert(.header(note + "\(count) in \(files) file\(files == 1 ? "" : "s") \u{00B7} \(shown)"), at: 0)
        return rows
    }

    /// After a moment without typing, so each key doesn't start a search of its own. Stopped after 20 seconds, as on the Mac.
    private func startSearch(_ query: String, options: SearchOptions, generation: Int) {
        startThread { [weak self] in
            Thread.sleep(forTimeInterval: 0.18)
            self?.runOnWindowThread {
                guard let self, let s = self.search, s.generation == generation else { return }
                let script = s.place.onHost ? WorkspaceMatch.remoteScript(query: query, options: options)
                    : WorkspaceMatch.localScript(query: query, dir: GitPlace.shPath(s.folder), options: options)
                // The local script goes to its folder itself.
                let place = s.place.onHost ? s.place : GitPlace(dir: s.folder, remote: nil)
                let started = Date()
                place.run(script, timeout: 20) { [weak self] status, out, _ in
                    let found = WorkspaceMatch.parse(out)
                    let stopped = status == 124 || (status != 0 && status != 1 && Date().timeIntervalSince(started) >= 19.5)
                    self?.runOnWindowThread {
                        guard let self, var s = self.search, s.generation == generation else { return }
                        s.results = found
                        s.running = false
                        s.stopped = stopped
                        self.search = s
                        self.palette?.refresh()
                        self.invalidate()
                    }
                }
            }
        }
    }

    // MARK: - Send to Chat

    /// Ctrl+Alt+S, as the Mac's Option-Command-S: the picked (or last) command and what it printed, to an agent's chat.
    /// The menu has the chats running in any window, this one's first, then a new chat with each agent on this PC.
    func showSendToChat() {
        guard !panes.isEmpty, let text = activePane.chatTranscript else { return fileProblem() }
        showSendToChat(text: text, from: activePane, under: nil)
    }

    /// The menu of chats for `text`, under a button (a command's "Send to chat", the bar's Send to Chat) or mid-terminal.
    func showSendToChat(text: String, from: TerminalPane, under anchor: UIRect?) {
        InstalledAgents.shared.refresh(post: { [weak self] work in self?.runOnWindowThread(work) })
        var items: [MenuItem] = []
        let others = Self.windows.values.filter { $0 !== self }
        let chats = ([self] + others).flatMap { window in window.panes.compactMap { p in p.agent.map { (window, p, $0) } } }
            .filter { $0.2.status != .failed }
        if !chats.isEmpty {
            var header = MenuItem(title: "Active Chats", isEnabled: false)
            header.isHeader = true
            items.append(header)
        }
        // Each item's chat, to mark its tab while it's highlighted.
        var targets: [Int: (window: TerminalWindow, pane: UInt)] = [:]
        for (window, pane, info) in chats {
            var notes = ""
            if pane === from { notes += " (this tab)" }
            // A question on screen could take the paste as its answer.
            if info.status == .waiting { notes += " \u{00B7} waiting for you" }
            let title = pane.tabTitle.drop { !$0.isLetter && !$0.isNumber }
            var item = MenuItem(title: (title.isEmpty ? info.kind.name : String(title)) + notes, isEnabled: info.status != .waiting) { [weak window, weak pane, weak from] in
                guard let window, let pane else { return }
                from?.sentToChat()
                pane.sendToChat(text)
                window.goTo(pane)
            }
            item.agentMark = info.kind
            // The group's chip, as in the tab strip; a dot of its color when it has no name.
            if let g = pane.group {
                if g.name.isEmpty { item.swatch = g.color.rgb } else { item.chip = (g.name, g.color.rgb) }
            }
            targets[items.count] = (window, pane.id)
            items.append(item)
        }
        let kinds = InstalledAgents.shared.kinds
        if !items.isEmpty && !kinds.isEmpty { items.append(.separator) }
        for kind in kinds {
            var item = MenuItem(title: "New \(kind.name) Chat" + (from.sshArguments == nil ? "" : " on This PC")) { [weak self, weak from] in
                guard let self, let from else { return }
                from.sentToChat()
                self.startChat(kind, text: text, from: from)
            }
            item.agentMark = kind
            items.append(item)
        }
        if items.isEmpty {
            items.append(MenuItem(title: InstalledAgents.shared.scanned ? "No agents found" : "Looking for agents\u{2026}", isEnabled: false))
        }
        if let anchor {
            // Up from a button low on the screen, down from one higher up.
            let below = anchor.maxY < Float(clientHeight) * 0.6
            openMenu(items, x: anchor.x, y: below ? anchor.maxY + 4 * scale : anchor.y - 4 * scale, above: !below)
        } else {
            let area = self.area(for: from)
            openMenu(items, x: area.x + 16 * scale, y: area.y + area.height / 3, above: false)
        }
        // While a chat is highlighted, its tab is marked, in whichever window it's in, as on the Mac.
        var marked: TerminalWindow?
        menu?.onHighlight = { i in
            let target = i.flatMap { targets[$0] }
            if let was = marked, was !== target?.window {
                was.sendTargetPane = nil
                was.invalidate()
            }
            marked = target?.window
            target?.window.sendTargetPane = target?.pane
            target?.window.invalidate()
        }
    }

    /// The tab (by its pane's id) the Send to Chat menu's highlighted chat is in, marked in the tab strip.
    var sendTargetPane: UInt?

    /// Asks the Claude Code in `pane` `question` (see TerminalPane.sendToClaude). With none running, one's started in its terminal, or, when that's busy, in a new tab.
    func askClaude(_ question: String, in pane: TerminalPane) {
        if let agent = pane.agentShown, agent.kind == .claude, agent.status != .failed {
            return pane.sendToClaude(question)
        }
        if !pane.showsTerminal, !pane.editors.isEmpty { toggleTerminal(in: pane) }
        guard pane.sshArguments == nil, pane.atPrompt, pane.typeCommand("claude") else { return startChat(.claude, text: question, from: pane, send: true) }
        pane.pasteWhenAgentReady(question, send: true)
    }

    /// A new tab running the agent, in the sending tab's folder (when it's on this PC); the text follows once it's ready.
    private func startChat(_ kind: AgentKind, text: String, from pane: TerminalPane, send: Bool = false) {
        let cwd = pane.sshArguments == nil ? pane.terminal.cwd : nil
        guard addPane(cwd: cwd, column: pane.column) else { return fileProblem() }
        let chat = activePane
        chat.pendingCommand = kind.command
        chat.pasteWhenAgentReady(text, send: send)
        invalidate()
    }

    // MARK: - Text size, full screen, Command History and snippets

    /// Ctrl+= and Ctrl+- a point bigger or smaller, Ctrl+0 back to the default: kept in Settings, for every window.
    func adjustTextSize(_ d: Int) {
        let now = AppSettings.shared.fontSize
        let next = d == 0 ? 11 : min(max((now + Double(d)).rounded(), 6), 40)
        guard next != now else { return }
        AppSettings.shared.set("font-size", next == next.rounded() ? String(Int(next)) : String(next))
    }

    /// The minute Keep Awake's time left was last drawn at, to draw it again as it counts down.
    private var keepAwakeShown: String?

    /// Where the window was before full screen, to go back to.
    private var fullScreenRestore: WINDOWPLACEMENT?

    /// F11: the window over the whole display, the taskbar too; again, back as it was.
    func toggleFullScreen() {
        if var placement = fullScreenRestore {
            fullScreenRestore = nil
            SetWindowPlacement(hwnd, &placement)
            SetWindowPos(hwnd, nil, 0, 0, 0, 0, UINT(SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED))
            invalidate()
            return
        }
        var placement = WINDOWPLACEMENT()
        placement.length = UINT(MemoryLayout<WINDOWPLACEMENT>.size)
        guard GetWindowPlacement(hwnd, &placement) else { return }
        var info = MONITORINFO()
        info.cbSize = DWORD(MemoryLayout<MONITORINFO>.size)
        guard GetMonitorInfoW(MonitorFromWindow(hwnd, DWORD(MONITOR_DEFAULTTONEAREST)), &info) else { return }
        fullScreenRestore = placement
        // Not maximized: Windows' maximized state keeps the taskbar showing.
        if IsZoomed(hwnd) { ShowWindow(hwnd, Win.SW_RESTORE) }
        let r = info.rcMonitor
        SetWindowPos(hwnd, nil, r.left, r.top, r.right - r.left, r.bottom - r.top, UINT(SWP_FRAMECHANGED | SWP_NOOWNERZORDER))
        invalidate()
    }

    var isFullScreen: Bool { fullScreenRestore != nil }

    /// The palette is showing Command History.
    private var paletteIsHistory = false

    /// Ctrl+Shift+H, as the Mac's Control-H: past commands, searched as typed. Enter puts one at the prompt to edit,
    /// Ctrl+Enter runs it.
    func showCommandHistory() {
        guard !panes.isEmpty else { return }
        let pane = activePane
        guard pane.canTakeCommand else { return fileProblem() }
        // What's been run in Solanum's tabs, oldest first, for shells whose history file isn't written as they go.
        let session = panes.flatMap { $0.terminal.blocks.filter { $0.state == .finished || $0.state == .running }.map(\.command) }
        pane.commandHistory(also: session) { [weak self, weak pane] entries in
            guard let self, let pane, self.activePane === pane else { return }
            let items = entries.map { command -> PaletteItem in
                var item = PaletteItem(title: command.replacingOccurrences(of: "\n", with: " \u{23CE} ")) { [weak self] in
                    self?.putCommand(command, run: false)
                }
                item.alternate = { [weak self] in self?.putCommand(command, run: true) }
                return item
            }
            let place = pane.sshHost.map { "on \($0)" } ?? "history"
            self.palette = PaletteModel(items: items, placeholder: "Search \(place): Enter to edit, Ctrl+Enter to run", icon: 0xE81C,
                                        emptyMessage: entries.isEmpty ? "No history yet" : "No matching commands")
            self.paletteIsHistory = true
            self.activePane.setFocused(false)
            self.invalidate()
        }
    }

    private func putCommand(_ command: String, run: Bool) {
        guard !panes.isEmpty else { return }
        focusTerminal()
        if !activePane.putCommand(command, run: run) { fileProblem() }
        invalidate()
    }

    /// The picked (or last) command, saved under a name typed in the palette.
    private func saveCommandAsSnippet() {
        guard !panes.isEmpty, let command = activePane.commandForSnippet else { return fileProblem() }
        askForText(placeholder: "A name for \u{201C}\(command.prefix(60))\u{201D}", action: "Save Snippet") { name in
            SnippetStore.shared.load()
            SnippetStore.shared.add(Snippet(name: name, command: command))
        }
    }

    // MARK: - A line of text, asked for in the palette

    /// The palette as a one-line question (a log marker's text): Enter takes what's typed.
    private func askForText(placeholder: String, action: String, _ done: @escaping (String) -> Void) {
        palette = PaletteModel(query: "", placeholder: placeholder, icon: 0xE790, emptyMessage: "Type it, then press Enter") { typed in
            let text = typed.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return [] }
            return [PaletteItem(title: "\(action): \u{201C}\(text)\u{201D}") { done(text) }]
        }
        activePane.setFocused(false)
        invalidate()
    }

    /// Windows' Open dialog for one file; nil when cancelled, and always in tests.
    private func pickOneFile(title: String) -> String? {
        guard !isTesting else { return nil }
        var buffer = [UInt16](repeating: 0, count: 4096)
        var titleText = wide(title)
        let picked = buffer.withUnsafeMutableBufferPointer { file -> Bool in
            titleText.withUnsafeMutableBufferPointer { t -> Bool in
                var info = OPENFILENAMEW()
                info.lStructSize = DWORD(MemoryLayout<OPENFILENAMEW>.size)
                info.hwndOwner = hwnd
                info.lpstrFile = file.baseAddress
                info.nMaxFile = DWORD(file.count)
                info.lpstrTitle = UnsafePointer(t.baseAddress)
                info.Flags = DWORD(OFN_EXPLORER | OFN_FILEMUSTEXIST | OFN_NOCHANGEDIR)
                return GetOpenFileNameW(&info)
            }
        }
        guard picked, let end = buffer.firstIndex(of: 0), end > 0 else { return nil }
        return String(decoding: buffer[..<end], as: UTF16.self)
    }

    // MARK: - Links

    /// A web link goes to the browser, a file to the app it opens in. Tests look without opening.
    var onOpenURL: (String) -> Void = { url in
        _ = wide(url).withUnsafeBufferPointer { ShellExecuteW(nil, nil, $0.baseAddress, nil, nil, 1) }
    }

    func openLink(_ target: String, isURL: Bool) {
        if isURL { onOpenURL(target) } else { onOpenFile(target) }
    }

    // MARK: - Files in the sidebars

    /// Files cut or copied on an ssh host, which Windows' clipboard can't carry; this PC's go on that clipboard, so
    /// Explorer can paste them too. They count while the clipboard hasn't changed since.
    private var hostClipboard: (paths: [String], cut: Bool, remote: RemoteConnection, sequence: DWORD)?
    /// A press on a sidebar's row, which may turn into dragging it.
    private var rowPress: (sidebar: FileSidebar, entry: FileEntry, x: Float, y: Float, dragging: Bool)?
    /// The page a click on a sidebar's file last opened (its tab and the page), and when: a double click right after moves
    /// the file to a tab of its own instead.
    private var clickOpened: (pane: UInt, panel: ObjectIdentifier, path: String, at: Date)?

    private var editingSidebar: FileSidebar? { left.tree.editing != nil ? left : right.tree.editing != nil ? right : nil }

    /// The sidebar's connection to the host it shows, when that's an ssh host's.
    private func remote(for sidebar: FileSidebar) -> RemoteConnection? {
        guard sidebar.tree.root.map(AnyPath.isUnix) == true, !panes.isEmpty else { return nil }
        return pane(for: sidebar).remote.flatMap { $0.state == .ready ? $0 : nil }
    }

    /// Where new and pasted things go: the folder clicked, the clicked file's folder, or the root.
    private func targetFolder(_ entry: FileEntry?, in sidebar: FileSidebar) -> String? {
        guard let entry else { return sidebar.tree.root }
        return entry.isDirectory ? entry.path : AnyPath.parent(entry.path)
    }

    private func relist(_ folder: String?, in sidebar: FileSidebar) {
        if let folder { listInBackground(folder, for: sidebar) }
        invalidate()
    }

    /// Runs a script on the sidebar's host; `done` on the window's thread with whether it worked.
    private func onHost(_ sidebar: FileSidebar, _ script: String, timeout: TimeInterval = 60, _ done: @escaping (Bool, String) -> Void) {
        guard let remote = remote(for: sidebar) else { MessageBeep(UINT(0xFFFF_FFFF)); return }
        remote.run(script, timeout: timeout) { [weak self] text, code in
            self?.runOnWindowThread { done(code == 0, text ?? "") }
        }
    }

    /// Something went wrong with a file: a sound, as Explorer makes.
    private func fileProblem() { _ = MessageBeep(UINT(0x30)) }

    private func showSidebarMenu(_ sidebar: FileSidebar, entry: FileEntry?, x: Float, y: Float) {
        let onHost = sidebar.tree.root.map(AnyPath.isUnix) ?? false
        var items: [MenuItem] = []
        func item(_ title: String, _ keys: String = "", enabled: Bool = true, _ run: @escaping () -> Void) {
            var m = MenuItem(title: title, isEnabled: enabled, run: run)
            m.shortcut = keys
            items.append(m)
        }
        if let entry {
            if entry.isDirectory {
                item("Open in Solanum") { [weak self] in self?.openInTerminal(entry.path, sidebar) }
                if !onHost { item("Open in New Tab") { [weak self] in self?.openInNewTab(entry.path, sidebar) } }
                item("Pin as Sidebar Root") { [weak self] in self?.pin(sidebar, to: entry.path) }
                if sidebar.hasRepos(entry.path) {
                    item("Show Git Changes") { [weak self] in
                        guard let self else { return }
                        self.showGitChanges(in: self.pane(for: sidebar), place: GitPlace(dir: entry.path, remote: self.remoteIfUnix(entry.path, sidebar)))
                    }
                }
            } else {
                item("Open", "Space") { [weak self] in self?.showFile(entry.path, in: self!.pane(for: sidebar), remote: self?.remoteIfUnix(entry.path, sidebar)) }
                if MarkdownDoc.isMarkdown(path: entry.path) {
                    item("Open Preview") { [weak self] in
                        guard let self else { return }
                        self.showPreview(entry.path, in: self.pane(for: sidebar), remote: self.remoteIfUnix(entry.path, sidebar))
                    }
                }
                if !onHost {
                    item("Open in Default App") { [weak self] in self?.onOpenFile(entry.path) }
                    item("Open With…") { [weak self] in
                        guard let self else { return }
                        // After this menu has closed: the apps' menu opens where it was.
                        self.runOnWindowThread { self.openMenu(OpenWith.items(for: entry.path, hwnd: self.hwnd), x: x, y: y, above: false) }
                    }
                }
            }
            items.append(.separator)
        }
        let folder = targetFolder(entry, in: sidebar)
        item("New File…") { [weak self] in folder.map { self?.beginNew(folder: false, in: $0, sidebar) } }
        item("New Folder…", "Ctrl+Shift+N") { [weak self] in folder.map { self?.beginNew(folder: true, in: $0, sidebar) } }
        items.append(.separator)
        if let entry {
            item("Cut", "Ctrl+X") { [weak self] in self?.copyFiles([entry.path], cut: true, sidebar) }
            item("Copy", "Ctrl+C") { [weak self] in self?.copyFiles([entry.path], cut: false, sidebar) }
        }
        item("Paste", "Ctrl+V", enabled: canPaste) { [weak self] in folder.map { self?.pasteFiles(into: $0, sidebar) } }
        if let entry {
            item("Duplicate") { [weak self] in self?.duplicate(entry, sidebar) }
            items.append(.separator)
            item("Copy Path", "Ctrl+Shift+C") { [weak self] in self?.activePane.setClipboard(entry.path) }
            item("Rename…", "F2") { [weak self] in self?.beginRename(entry, sidebar) }
            item(onHost ? "Delete…" : "Delete", "Del") { [weak self] in self?.deleteFiles([entry], sidebar, x: x, y: y) }
        }
        items.append(.separator)
        if onHost {
            if let entry { item("Download to Downloads") { [weak self] in self?.download([entry.path], into: FileOps.downloadsFolder, sidebar) } }
            item("Upload Files Here…") { [weak self] in folder.map { self?.pickAndUpload(into: $0, sidebar) } }
        } else {
            item(entry == nil ? "Open in Explorer" : "Show in Explorer") {
                if let entry { FileOps.onReveal(entry.path) } else if let root = sidebar.tree.root { FileOps.onReveal(root) }
            }
        }
        item("Refresh") { sidebar.tree.refresh() }
        openMenu(items, x: x, y: y, above: false)
    }

    private func openInTerminal(_ folder: String, _ sidebar: FileSidebar) {
        pane(for: sidebar).changeDirectory(to: folder)
        focusTerminal()
    }

    private func openInNewTab(_ folder: String, _ sidebar: FileSidebar) {
        addPane(cwd: folder, column: sidebar === right && isSplit ? 1 : 0)
    }

    private func pin(_ sidebar: FileSidebar, to folder: String) {
        if sidebar === left { return pinLeft(to: folder) }
        sidebar.pinned = folder
        dropPick(sidebar)
        sidebar.tree.setRoot(folder)
        invalidate()
    }

    // Naming new items, and renaming

    private func beginNew(folder: Bool, in parent: String, _ sidebar: FileSidebar) {
        finishSidebarEdit(commit: true)
        focus(sidebar)
        sidebar.tree.beginNew(folder: folder, in: parent)
        if let i = sidebar.tree.editingRow { sidebar.tree.selection = sidebar.tree.rows[i].entry.path }
        sidebar.tree.keepSelectionVisible(rowsShowing: sidebarLayout(sidebar).rowsShowing)
        invalidate()
    }

    private func beginRename(_ entry: FileEntry, _ sidebar: FileSidebar) {
        finishSidebarEdit(commit: true)
        focus(sidebar)
        sidebar.tree.beginRename(entry)
        invalidate()
    }

    /// Keys while a name's typed in a sidebar. Characters come as WM_CHAR.
    private func sidebarEditKey(_ key: Int32, shift: Bool, ctrl: Bool) -> Bool {
        guard let sidebar = editingSidebar else { return false }
        switch key {
        case Win.VK_RETURN: finishSidebarEdit(commit: true)
        case Win.VK_ESCAPE: finishSidebarEdit(commit: false)
        default:
            // The keys of any text field; characters come as WM_CHAR, and other Ctrl keys are kept from the app meanwhile.
            let pane = activePane
            var result = FieldKeyResult.pass
            sidebar.tree.updateEditing { result = $0.key(key, shift: shift, ctrl: ctrl, paste: { pane.clipboardText() }, copy: { pane.setClipboard($0) }) }
            if result == .pass { return ctrl }
        }
        invalidate()
        return true
    }

    /// Makes the file or folder, or renames it. A name that can't be (taken, or with characters it can't have) keeps the
    /// field open with a sound.
    private func finishSidebarEdit(commit: Bool) {
        guard let sidebar = editingSidebar, let e = sidebar.tree.endEditing() else { return }
        invalidate()
        guard commit else { return }
        let name = e.field.text.trimmingCharacters(in: .whitespaces)
        // A file named to be hidden (.env) while hidden files are off would seem never to have been made: they're shown.
        if name.hasPrefix("."), name != ".", name != "..", !sidebar.tree.showHidden { toggleHidden(sidebar) }
        func again() {
            fileProblem()
            switch e.kind {
            case .newFile(let parent): sidebar.tree.beginNew(folder: false, in: parent)
            case .newFolder(let parent): sidebar.tree.beginNew(folder: true, in: parent)
            case .rename(let entry): sidebar.tree.beginRename(entry)
            }
            sidebar.tree.updateEditing { $0 = TextFieldState(name) }
            invalidate()
        }
        switch e.kind {
        case .newFile(let parent), .newFolder(let parent):
            guard !name.isEmpty else { return }
            let isFolder: Bool = { if case .newFolder = e.kind { return true }; return false }()
            let unix = AnyPath.isUnix(parent)
            guard FileOps.isValidName(name, unix: unix), !sidebar.tree.contains(name, in: parent) else { return again() }
            let path = AnyPath.join(parent, name)
            if unix {
                onHost(sidebar, FileOps.remoteCreate(path, folder: isFolder)) { [weak self] ok, _ in
                    if ok { sidebar.tree.selection = path; self?.relist(parent, in: sidebar) } else { again() }
                }
            } else if isFolder ? FileOps.createFolder(path) : FileOps.createFile(path) {
                sidebar.tree.selection = path
                relist(parent, in: sidebar)
            } else {
                again()
            }
        case .rename(let entry):
            guard name != entry.name, let parent = AnyPath.parent(entry.path) else { return }
            let unix = AnyPath.isUnix(parent)
            guard FileOps.isValidName(name, unix: unix) else { return again() }
            if unix {
                let target = AnyPath.join(parent, name)
                onHost(sidebar, FileOps.remoteRename(entry.path, to: target)) { [weak self] ok, _ in
                    if ok { sidebar.tree.selection = target; self?.relist(parent, in: sidebar) } else { again() }
                }
            } else if let target = FileOps.rename(entry.path, to: name) {
                sidebar.tree.selection = target
                relist(parent, in: sidebar)
            } else {
                again()
            }
        }
    }

    // Copying, cutting and pasting

    private func copyFiles(_ paths: [String], cut: Bool, _ sidebar: FileSidebar) {
        guard !paths.isEmpty else { return }
        [left, right].forEach { $0.tree.cutPaths = [] }
        if AnyPath.isUnix(paths[0]) {
            guard let remote = remote(for: sidebar) else { return fileProblem() }
            hostClipboard = (paths, cut, remote, GetClipboardSequenceNumber())
        } else {
            hostClipboard = nil
            FileOps.putOnClipboard(paths, cut: cut, owner: hwnd)
        }
        if cut { sidebar.tree.cutPaths = Set(paths) }
        invalidate()
    }

    private var canPaste: Bool {
        if let h = hostClipboard, h.sequence == GetClipboardSequenceNumber() { return true }
        return IsClipboardFormatAvailable(UINT(15))
    }

    /// What's been cut or copied, here or in Explorer, into `folder`: moved if it was cut.
    private func pasteFiles(into folder: String, _ sidebar: FileSidebar) {
        let toHost = AnyPath.isUnix(folder)
        if let h = hostClipboard, h.sequence == GetClipboardSequenceNumber() {
            if toHost {
                guard let remote = remote(for: sidebar), remote === h.remote else { return fileProblem() }
                var taken = sidebar.tree.names(in: folder)
                let pairs = h.paths.compactMap { path -> (from: String, to: String)? in
                    if h.cut && AnyPath.parent(path) == folder { return nil }
                    let name = FileOps.uniqueName(AnyPath.name(path), taken: taken, copy: AnyPath.parent(path) == folder, caseSensitive: true)
                    taken.insert(name)
                    return (path, AnyPath.join(folder, name))
                }
                guard !pairs.isEmpty else { return }
                onHost(sidebar, FileOps.remoteTransfer(pairs, move: h.cut), timeout: 600) { [weak self] ok, _ in
                    if !ok { self?.fileProblem() }
                    self?.afterPaste(cut: h.cut, folders: [folder] + h.paths.compactMap(AnyPath.parent))
                }
            } else {
                download(h.paths, into: folder, sidebar, from: h.remote)
                if h.cut { hostClipboard = nil }
            }
            return
        }
        guard let files = FileOps.clipboardFiles(owner: hwnd) else { return fileProblem() }
        if toHost {
            upload(files.paths, into: folder, sidebar)
            return
        }
        sidebar.transfer = files.cut ? "Moving…" : "Copying…"
        invalidate()
        startThread { [weak self] in
            let done = FileOps.transfer(files.paths, into: folder, move: files.cut)
            self?.runOnWindowThread {
                guard let self else { return }
                sidebar.transfer = nil
                if done.count < files.paths.count { self.fileProblem() }
                if let first = done.first { sidebar.tree.selection = first }
                self.afterPaste(cut: files.cut, folders: [folder] + files.paths.compactMap(WindowsPath.parent))
            }
        }
    }

    /// A cut's been pasted: nothing's waiting to move any more, and the folders on both sides are listed again.
    private func afterPaste(cut: Bool, folders: [String]) {
        if cut {
            [left, right].forEach { $0.tree.cutPaths = [] }
            hostClipboard = nil
        }
        for sidebar in [left, right] { Set(folders).forEach { relist($0, in: sidebar) } }
    }

    private func duplicate(_ entry: FileEntry, _ sidebar: FileSidebar) {
        guard let parent = AnyPath.parent(entry.path) else { return }
        if AnyPath.isUnix(parent) {
            let name = FileOps.uniqueName(entry.name, taken: sidebar.tree.names(in: parent), copy: true, caseSensitive: true)
            onHost(sidebar, FileOps.remoteTransfer([(entry.path, AnyPath.join(parent, name))], move: false), timeout: 600) { [weak self] ok, _ in
                if !ok { self?.fileProblem() }
                self?.relist(parent, in: sidebar)
            }
        } else {
            if let copy = FileOps.transfer([entry.path], into: parent, move: false).first { sidebar.tree.selection = copy } else { fileProblem() }
            relist(parent, in: sidebar)
        }
    }

    /// This PC's go to the Recycle Bin; a host's are gone for good, so it asks first.
    private func deleteFiles(_ entries: [FileEntry], _ sidebar: FileSidebar, x: Float, y: Float) {
        guard let first = entries.first else { return }
        let parents = Set(entries.compactMap { AnyPath.parent($0.path) })
        if AnyPath.isUnix(first.path) {
            let what = entries.count == 1 ? "“\(first.name)”" : "\(entries.count) items"
            openMenu([
                MenuItem(title: "Delete \(what) for good", isEnabled: false),
                .separator,
                MenuItem(title: "Delete") { [weak self] in
                    self?.onHost(sidebar, FileOps.remoteDelete(entries.map(\.path)), timeout: 600) { ok, _ in
                        if !ok { self?.fileProblem() }
                        parents.forEach { self?.relist($0, in: sidebar) }
                    }
                },
                MenuItem(title: "Cancel") {},
            ], x: x, y: y, above: false)
            return
        }
        if !FileOps.recycle(entries.map(\.path)) { fileProblem() }
        if entries.contains(where: { $0.path == sidebar.tree.selection }) { sidebar.tree.selection = nil }
        parents.forEach { relist($0, in: sidebar) }
    }

    // Between this PC and an ssh host

    private func upload(_ paths: [String], into folder: String, _ sidebar: FileSidebar, then: (() -> Void)? = nil) {
        guard let remote = remote(for: sidebar) else { return fileProblem() }
        var taken = sidebar.tree.names(in: folder)
        let jobs = paths.map { path -> (path: String, name: String) in
            let name = FileOps.uniqueName(WindowsPath.name(path), taken: taken, caseSensitive: true)
            taken.insert(name)
            return (path, name)
        }
        sidebar.transfer = "Uploading \(paths.count == 1 ? WindowsPath.name(paths[0]) : "\(paths.count) items")…"
        invalidate()
        startThread { [weak self] in
            var failed = false
            for job in jobs {
                guard let data = FileOps.pack(job.path) else { failed = true; continue }
                let sent = DispatchSemaphore(value: 0)
                remote.run(FileOps.remoteUnpack(data, item: WindowsPath.name(job.path), into: folder, as: job.name), timeout: 600) { _, code in
                    if code != 0 { failed = true }
                    sent.signal()
                }
                sent.wait()
            }
            self?.runOnWindowThread {
                sidebar.transfer = nil
                if failed { self?.fileProblem() }
                self?.relist(folder, in: sidebar)
                then?()
            }
        }
    }

    private func download(_ paths: [String], into folder: String, _ sidebar: FileSidebar, from source: RemoteConnection? = nil) {
        guard let remote = source ?? remote(for: sidebar) else { return fileProblem() }
        sidebar.transfer = "Downloading \(paths.count == 1 ? AnyPath.name(paths[0]) : "\(paths.count) items")…"
        invalidate()
        startThread { [weak self] in
            var failed = false, landed: [String] = []
            for path in paths {
                let got = DispatchSemaphore(value: 0)
                var text: String?
                remote.run(FileOps.remotePack(path), timeout: 600) { out, code in
                    text = code == 0 ? out : nil
                    got.signal()
                }
                got.wait()
                if let text, let at = FileOps.unpack(text, item: AnyPath.name(path), into: folder) { landed.append(at) } else { failed = true }
            }
            self?.runOnWindowThread {
                guard let self else { return }
                sidebar.transfer = nil
                if failed { self.fileProblem() }
                for s in [self.left, self.right] { self.relist(folder, in: s) }
                if let first = landed.first, folder == FileOps.downloadsFolder, !self.isTesting { FileOps.onReveal(first) }
            }
        }
    }

    /// Windows' Open dialog, for files to upload to the host.
    private func pickAndUpload(into folder: String, _ sidebar: FileSidebar) {
        var buffer = [UInt16](repeating: 0, count: 65536)
        var title = wide("Upload to \(AnyPath.name(folder))")
        let picked = buffer.withUnsafeMutableBufferPointer { file -> Bool in
            title.withUnsafeMutableBufferPointer { titleText -> Bool in
                var info = OPENFILENAMEW()
                info.lStructSize = DWORD(MemoryLayout<OPENFILENAMEW>.size)
                info.hwndOwner = hwnd
                info.lpstrFile = file.baseAddress
                info.nMaxFile = DWORD(file.count)
                info.lpstrTitle = UnsafePointer(titleText.baseAddress)
                info.Flags = DWORD(OFN_ALLOWMULTISELECT | OFN_EXPLORER | OFN_FILEMUSTEXIST | OFN_NOCHANGEDIR)
                return GetOpenFileNameW(&info)
            }
        }
        guard picked else { return }
        // One file is its whole path; several are the folder, then each name, NUL between and two at the end.
        var parts: [String] = [], start = 0
        for i in buffer.indices where buffer[i] == 0 {
            if i == start { break }
            parts.append(String(decoding: buffer[start..<i], as: UTF16.self))
            start = i + 1
        }
        let paths = parts.count == 1 ? parts : parts.dropFirst().map { WindowsPath.join(parts[0], $0) }
        upload(paths, into: folder, sidebar)
    }

    /// For tests: what the Open dialog would have handed over.
    func uploadForTest(_ paths: [String], into folder: String) { upload(paths, into: folder, left) }
    func downloadForTest(_ paths: [String], into folder: String) { download(paths, into: folder, left) }

    private var isTesting: Bool { CommandLine.arguments.contains("--window-test") }

    // Dragging and dropping

    /// Where a drag over a point would drop: a sidebar and its folder there, or a terminal.
    private enum DropSpot { case folder(FileSidebar, String), terminal(TerminalPane), tabBar(column: Int, at: Int) }

    /// Over a column's tab strip: the column, and the tab a drop would go in front of (the column's end, past the last).
    private func tabBarSpot(atX x: Float, y: Float) -> (column: Int, at: Int)? {
        let l = layout
        guard !panes.isEmpty, y < l.tabBarHeight else { return nil }
        let column = l.isSplit && x >= l.divider ? 1 : 0, v = l.tabViewport(column: column)
        guard x >= v.x && x <= v.maxX else { return nil }
        let range = l.tabRange(column: column)
        return (column, range.first { l.tab($0).x + l.tab($0).width / 2 > x } ?? range.upperBound)
    }

    /// Where a file dragged over the tab strip would get its tab: a bar there, as for a tab dragged.
    private func tabBarMarker(_ spot: (column: Int, at: Int)) -> (x: Float, color: UInt32) {
        let l = layout, range = l.tabRange(column: spot.column), gap = 3 * scale
        let x = spot.at < range.upperBound ? l.tab(spot.at).x - gap / 2 : (range.isEmpty ? l.tabViewport(column: spot.column).x : l.tab(range.upperBound - 1).maxX + gap / 2)
        return (x, TerminalPalette.accent)
    }

    /// While a sidebar's file or a page's sub-tab is dragged: where the pointer is, for the marker on the tab strip.
    private var fileDragPoint: (x: Float, y: Float)?

    private func dropSpot(atX x: Float, y: Float) -> DropSpot? {
        if let spot = tabBarSpot(atX: x, y: y) { return .tabBar(column: spot.column, at: spot.at) }
        switch layout.part(atX: x, y: y) {
        case .leftSidebar, .rightSidebar:
            let sidebar = layout.part(atX: x, y: y) == .leftSidebar ? left : right
            let l = sidebarLayout(sidebar)
            let row = l.visibleRow(atY: y).map { $0 + sidebar.tree.scrollTop }.flatMap { sidebar.tree.rows.indices.contains($0) ? sidebar.tree.rows[$0] : nil }
            return targetFolder(row?.entry, in: sidebar).map { .folder(sidebar, $0) }
        case .terminal:
            return .terminal(pane(atX: x))
        default:
            return nil
        }
    }

    /// A path as the shell in a tab would read it: in quotes when it has spaces or the like.
    private func shellWord(_ path: String) -> String {
        if AnyPath.isUnix(path) { return path.contains(where: { " '\"$`\\()&;|<>*?![]{}".contains($0) }) ? RemoteConnection.quote(path) : path }
        return path.contains(where: { " '`$&()[]{};,@#".contains($0) }) ? "'" + path.replacingOccurrences(of: "'", with: "''") + "'" : path
    }

    /// Files dropped somewhere: into a folder (copied or moved, uploaded or downloaded) or into a terminal, as their paths.
    private func drop(_ paths: [String], at spot: DropSpot, from source: FileSidebar?, copy: Bool) {
        switch spot {
        case .tabBar(let column, let at):
            // Each file in a file tab of its own, in order from where it was let go; a folder on this PC in a terminal tab
            // there, as on the Mac.
            var at = at
            for path in paths {
                let isUnix = AnyPath.isUnix(path)
                var isFolder: ObjCBool = false
                let folder = isUnix ? source?.tree.rows.first(where: { $0.entry.path == path })?.entry.isDirectory ?? false
                    : FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
                if folder {
                    guard !isUnix, addPane(at: at, cwd: path, column: column) else { continue }
                } else {
                    let before = panes.count
                    openFileTab(path, remote: isUnix ? source.flatMap { remote(for: $0) } : nil, column: column, at: at)
                    guard panes.count > before else { continue }
                }
                at += 1
            }
        case .terminal(let pane):
            if pane !== activePane, let i = panes.firstIndex(where: { $0 === pane }) { activate(i) }
            focusTerminal()
            // Files from this PC dropped on an ssh shell at its prompt go to the host, into the shell's folder, copied
            // there by the shell itself, so also into a folder of a `sudo -i -u` shell's user (see SudoHandoff).
            // Otherwise (a program has the terminal, or it's this PC's shell) their paths are typed.
            if !paths.contains(where: AnyPath.isUnix), pane.canSendToHost {
                sendToHost(paths, through: pane, into: nil)
                return
            }
            pane.pasteText(paths.map(shellWord).joined(separator: " ") + " ")
        case .folder(let sidebar, let folder):
            let fromHost = paths.first.map(AnyPath.isUnix) ?? false, toHost = AnyPath.isUnix(folder)
            switch (fromHost, toHost) {
            case (false, false):
                startThread { [weak self] in
                    let done = FileOps.transfer(paths, into: folder, move: !copy)
                    self?.runOnWindowThread {
                        if done.isEmpty { self?.fileProblem() }
                        self?.afterPaste(cut: false, folders: [folder] + paths.compactMap(WindowsPath.parent))
                    }
                }
            case (false, true):
                // While a shell from sudo -i -u on that host has the keyboard, through it: its user's folders aren't the
                // login's to write (see SudoHandoff).
                if !panes.isEmpty, activePane.borrowedUser != nil, activePane.canSendToHost, activePane.remote === remote(for: sidebar) {
                    sendToHost(paths, through: activePane, into: folder)
                } else {
                    upload(paths, into: folder, sidebar)
                }
            case (true, false):
                download(paths, into: folder, sidebar, from: source.flatMap { remote(for: $0) })
            case (true, true):
                guard let source, let from = remote(for: source), from === remote(for: sidebar) else { return fileProblem() }
                var taken = sidebar.tree.names(in: folder)
                let pairs = paths.compactMap { path -> (from: String, to: String)? in
                    if !copy && AnyPath.parent(path) == folder { return nil }
                    if folder == path || folder.hasPrefix(path + "/") { return nil }
                    let name = FileOps.uniqueName(AnyPath.name(path), taken: taken, copy: AnyPath.parent(path) == folder, caseSensitive: true)
                    taken.insert(name)
                    return (path, AnyPath.join(folder, name))
                }
                guard !pairs.isEmpty else { return }
                onHost(sidebar, FileOps.remoteTransfer(pairs, move: !copy), timeout: 600) { [weak self] ok, _ in
                    if !ok { self?.fileProblem() }
                    self?.afterPaste(cut: false, folders: [folder] + paths.compactMap(AnyPath.parent))
                }
            }
        }
    }

    /// Sends files from this PC to the host, into `dest` (or the shell's folder), through `pane`'s shell; the sidebars
    /// showing that host say so meanwhile, and a corner card if it couldn't.
    private func sendToHost(_ paths: [String], through pane: TerminalPane, into dest: String?) {
        let what = paths.count == 1 ? "“\(WindowsPath.name(paths[0]))”" : "\(paths.count) items"
        let who = pane.borrowedUser.map { " for \($0)" } ?? ""
        let showing = [left, right].filter { $0.isVisible && !panes.isEmpty && remote(for: $0) === pane.remote }
        for s in showing { s.transfer = "Sending \(what)\(who)…" }
        invalidate()
        SudoHandoff.send(paths, through: pane, into: dest, post: { [weak self] work in self?.runOnWindowThread(work) }) { [weak self, weak pane] problem in
            guard let self else { return }
            for s in showing {
                s.transfer = nil
                self.relist(dest ?? s.tree.root, in: s)
            }
            self.invalidate()
            guard let problem, let pane else { return }
            TerminalWindow.postNotice(NoticeRules.Card(title: "Couldn't send \(what)", mark: .failed, lines: [problem]), about: pane)
        }
    }

    /// Files dropped from Explorer.
    private func droppedFromExplorer(_ wParam: WPARAM) {
        guard let raw = UnsafeMutableRawPointer(bitPattern: UInt(wParam)) else { return }
        let handle = HDROP(OpaquePointer(raw))
        var point = POINT()
        _ = DragQueryPoint(handle, &point)
        let paths = FileOps.paths(in: handle)
        DragFinish(handle)
        // Over a web page the drop is the page's (an upload), never Solanum's.
        guard !WebPagesPanel.covers(Float(point.x), Float(point.y), in: panes) else { return }
        guard !paths.isEmpty, let spot = dropSpot(atX: Float(point.x), y: Float(point.y)) else { return }
        // From Explorer, a drop copies, as it does between drives there.
        drop(paths, at: spot, from: nil, copy: true)
        invalidate()
    }

    /// For tests: files dropped from Explorer at a point, as Explorer hands them over.
    func dropFilesForTest(_ paths: [String], atX x: Float, y: Float) {
        guard let list = FileOps.dropList(paths), let raw = GlobalLock(list) else { return }
        raw.storeBytes(of: Int32(x), toByteOffset: 4, as: Int32.self)
        raw.storeBytes(of: Int32(y), toByteOffset: 8, as: Int32.self)
        GlobalUnlock(list)
        _ = SendMessageW(hwnd, Win.WM_DROPFILES, WPARAM(UInt(bitPattern: list)), 0)
    }

    // MARK: - Menus

    var isMenuOpen: Bool { menu != nil }
    var tabCount: Int { panes.count }

    /// As they show: with Alt held, the alternates.
    var menuTitles: [String] { menu.map { m in m.items.indices.map { m.title($0) } } ?? [] }

    /// For tests: picks the open dropdown's item of that name.
    func pickMenuForTest(_ title: String) {
        if let i = menuTitles.firstIndex(of: title) { pickMenuItem(i) }
    }

    /// The keys each item shows at its right.
    var menuShortcuts: [String: String] {
        guard let menu else { return [:] }
        return Dictionary(menu.items.indices.map { (menu.title($0), menu.items[$0].shortcut) }, uniquingKeysWith: { a, _ in a })
    }

    /// For tests: types into the window as the keyboard would (key downs, which Windows makes into characters), so it
    /// goes the way real typing does. Lowercase letters, digits, space, "." and "-" (posted keys can't hold Shift).
    func typeKeys(_ text: String) {
        for ch in text {
            let vk: Int32
            switch ch {
            case " ": vk = 0x20
            case ".": vk = 0xBE
            case "-": vk = 0xBD
            default: vk = Int32(String(ch).uppercased().unicodeScalars.first!.value)
            }
            let scan = LPARAM(MapVirtualKeyW(UINT(vk), 0)) << 16
            PostMessageW(hwnd, Win.WM_KEYDOWN, WPARAM(vk), scan | 1)
            PostMessageW(hwnd, Win.WM_KEYUP, WPARAM(vk), scan | 1 | (LPARAM(3) << 30))
        }
    }

    /// For tests: what's typed in the open dropdown's search box; nil without one.
    var menuSearchText: String? { menu?.search?.text }

    /// For tests: a tab's sub-tab strip, and how far it's scrolled.
    func subTabStrip(for pane: TerminalPane) -> (rect: UIRect, scroll: Float, maxScroll: Float)? {
        editorStrip(for: pane).map { ($0.strip, pane.stripScroll, $0.maxScroll) }
    }

    func menuRow(_ title: String) -> UIRect? {
        guard let menu, let i = menu.items.indices.first(where: { menu.title($0) == title }) else { return nil }
        return menu.rect(i)
    }

    /// Opens a dropdown at (x, y), down from there or up for `above`. `search`: a search box at the top saying that while
    /// empty, typing into which narrows the list; nil for none. `minWidth`: at least this wide (a button it opens under).
    private func openMenu(_ items: [MenuItem], x: Float, y: Float, above: Bool, search: String? = nil, minWidth: Float = 0) {
        menu = MenuModel(items: items, anchorX: x, anchorY: y, above: above, width: MenuView.width(for: items, canvas: canvas, scale: scale, minWidth: minWidth),
                         window: UIRect(x: 0, y: 0, width: Float(clientWidth), height: Float(clientHeight)), scale: scale, searchPlaceholder: search)
        menu?.showsAlternates = GetKeyState(Win.VK_MENU) < 0
        // A menu opened by a press keeps nothing held, so Windows asks what pointer to show over it: the arrow.
        if GetCapture() == hwnd { ReleaseCapture() }
        invalidate()
    }

    /// Alt pressed or let go while a menu is open: its items with an alternate switch to it, and back.
    func menuAltChanged(_ down: Bool) {
        guard let menu, menu.showsAlternates != down else { return }
        menu.showsAlternates = down
        invalidate()
    }

    private func closeMenu() {
        menu?.onHighlight?(nil)
        menu?.onClose?()
        menu = nil
        invalidate()
    }

    private func menuMouse(_ message: UINT, x: Float, y: Float) {
        guard let menu else { return }
        let row = menu.item(atX: x, y: y)
        switch message {
        case Win.WM_MOUSEMOVE:
            // The arrow over it, whatever's under it, as a menu has.
            let onFooter = menu.footerRect?.contains(x, y) ?? false
            if menu.frame.contains(x, y) {
                SetCursor(LoadCursorW(nil, onFooter ? Win.handCursor : menu.search != nil && menu.searchBox.contains(x, y) ? Win.ibeamCursor : Win.arrowCursor))
            }
            if row != menu.highlighted {
                menu.highlight(row)
                invalidate()
            }
            if onFooter != menu.footerHot {
                menu.footerHot = onFooter
                invalidate()
            }
        case Win.WM_LBUTTONDOWN, Win.WM_RBUTTONDOWN:
            // Outside it dismisses. The click stops there.
            if !menu.frame.contains(x, y) { closeMenu() }
        case Win.WM_LBUTTONUP:
            if let footer = menu.footer, menu.footerRect?.contains(x, y) == true {
                closeMenu()
                footer.run()
            } else if let row, menu.items[row].isEnabled {
                // Ctrl-click: the row's other way (open here, the Mac's ⌘-click), where it has one.
                if isDown(Win.VK_CONTROL), let run = menu.items[row].ctrlRun {
                    closeMenu()
                    run()
                } else {
                    pickMenuItem(row)
                }
            }
        case Win.WM_RBUTTONUP:
            // A right-click on a row that has one (pin or unpin): done, the menu staying open with its rows made again.
            if let row, let run = menu.items[row].secondaryRun {
                run()
                menu.reload()
                invalidate()
            }
        default: break
        }
    }

    /// Runs a dropdown's row and closes it; a row that fills the search box ("New Connection…") puts its text there
    /// instead, and it stays open.
    private func pickMenuItem(_ i: Int) {
        guard let menu, menu.items.indices.contains(i) else { return }
        if let fill = menu.items[i].fill, menu.search != nil {
            menu.fillSearch(fill)
            invalidate()
            return
        }
        let run = menu.action(i)
        closeMenu()
        run()
    }

    private func menuKey(_ key: Int32) -> Bool {
        guard let menu else { return false }
        switch key {
        case Win.VK_ESCAPE: closeMenu()
        case Win.VK_UP: menu.moveHighlight(by: -1)
        case Win.VK_DOWN: menu.moveHighlight(by: 1)
        case Win.VK_RETURN:
            if let i = menu.highlighted { pickMenuItem(i) }
        case Win.VK_F4: return false
        default:
            // The search box's keys, as any text field's; what's typed comes as WM_CHAR.
            guard menu.search != nil else { break }
            let ctrl = isDown(Win.VK_CONTROL), pane = activePane
            var result = FieldKeyResult.pass
            menu.editSearch { result = $0.key(key, shift: isDown(Win.VK_SHIFT), ctrl: ctrl, paste: { pane.clipboardText() }, copy: { pane.setClipboard($0) }) }
            // Other keys go on to become characters (WM_CHAR), which are typed into it.
            if result == .pass && !ctrl { return false }
        }
        invalidate()
        return true
    }

    // MARK: - The folder in the status bar

    private func goTo(folder: String) {
        if AnyPath.isUnix(folder) {
            activePane.changeDirectory(to: folder)
            focusTerminal()
        } else if activePane.atPrompt {
            activePane.changeDirectory(to: folder)
        } else {
            // What's running keeps its place, as on the Mac.
            addPane(cwd: folder)
        }
    }

    /// The folders in one of the path's parts, with what else there is to do with it.
    private func showCrumbMenu(_ crumb: (label: String, path: String, rect: UIRect, hit: UIRect), copyOnly: Bool) {
        let unix = AnyPath.isUnix(crumb.path)
        let current = unix ? activePane.remoteTerminalFolder : activePane.terminal.cwd
        // The path's: whose files were picked, else the terminal's.
        let shown = unix ? current : activePane.pickedFolder ?? current
        let copy = MenuItem(title: "Copy Path") { [weak self] in self?.activePane.setClipboard(crumb.path) }
        let pin = pinItem(crumb.path, current: shown)
        guard !copyOnly else {
            openMenu([pin, copy], x: crumb.rect.x, y: crumb.rect.y - 2 * scale, above: true)
            return
        }
        var goTo = MenuItem(title: "Go to Folder…") { [weak self] in self?.showGoToFolder() }
        goTo.shortcut = "Ctrl+Shift+O"
        // Unix paths are case-sensitive; Windows ones aren't.
        func same(_ a: String) -> String { unix ? a : a.lowercased() }
        let show: ([FileEntry]?) -> Void = { [weak self] entries in
            self?.runOnWindowThread {
                guard let self else { return }
                let sorted = FileTree.sortedForDisplay((entries ?? []).filter { $0.isDirectory && !$0.isHidden }).prefix(400)
                var items = [goTo, pin, copy, MenuItem.separator]
                if same(crumb.path) != current.map(same) {
                    items.append(MenuItem(title: "Go to \(crumb.label)") { [weak self] in self?.goTo(folder: crumb.path) })
                    items.append(.separator)
                }
                let separator = unix ? "/" : "\\"
                for folder in sorted {
                    let onPath = shown.map { same($0) == same(folder.path) || same($0).hasPrefix(same(folder.path) + separator) } ?? false
                    items.append(MenuItem(title: folder.name, isChecked: onPath) { [weak self] in self?.goTo(folder: folder.path) })
                }
                if sorted.isEmpty { items.append(MenuItem(title: entries == nil ? "Couldn't read this folder" : "No folders inside", isEnabled: false)) }
                self.openMenu(items, x: crumb.rect.x, y: crumb.rect.y - 2 * self.scale, above: true)
            }
        }
        if unix {
            // On the host, through the sidebar's connection.
            guard let remote = activePane.remote else { return show(nil) }
            remote.list(crumb.path) { show($0) }
        } else {
            startThread { show(FileSidebar.list(crumb.path)) }
        }
    }

    /// Keeps the left sidebar on a folder from the path while the terminal goes elsewhere, or, when it's already pinned
    /// there, lets it follow the terminal again. Ctrl+Shift+B shows beside it when that does the same.
    private func pinItem(_ folder: String, current: String?) -> MenuItem {
        let unix = AnyPath.isUnix(folder)
        func same(_ a: String?, _ b: String?) -> Bool { unix ? a == b : a?.lowercased() == b?.lowercased() }
        let unpins = same(left.pinned, folder)
        var item = MenuItem(title: unpins ? "Unpin Sidebar" : "Pin in Sidebar") { [weak self] in self?.pinLeft(to: unpins ? nil : folder) }
        item.icon = unpins ? 0xE77A : 0xE718
        if unpins || (left.pinned == nil && same(folder, current)) { item.shortcut = "Ctrl+Shift+B" }
        return item
    }

    /// Pins the left sidebar to `folder`, opening it if it's closed; nil unpins it.
    private func pinLeft(to folder: String?) {
        if let folder {
            if !left.isVisible { toggleSidebar(left) }
            left.pinned = folder
            dropPick(left)
            left.tree.setRoot(folder)
        } else {
            return unpin(left)
        }
        invalidate()
        autosave()
    }

    /// The status bar's folder parts under the pointer. True if it dealt with the mouse.
    private func statusBarMouse(_ message: UINT, x: Float, y: Float) -> Bool {
        let bar = chrome(on: canvas, layout: layout)
        // While split, the right column's half follows the left one's.
        let leftSpots = bar.crumbSpots(), spots = leftSpots + (isSplit ? bar.crumbSpots(column: 1) : [])
        let hit = spots.firstIndex { $0.hit.contains(x, y) }
        let onTheme = bar.themeSpot().contains(x, y), onExtensions = bar.extensionsSpot().contains(x, y)
        let tile = bar.tileSpots().tiles.first { $0.rect.contains(x, y) }
        if message == Win.WM_MOUSEMOVE, tile?.tile.id != tileHovered {
            tileHovered = tile?.tile.id
            invalidate()
        }
        if let tile {
            // A click opens its page in a new tab (Ctrl-click: here), a right-click shows its menu.
            if message == Win.WM_LBUTTONUP { openTile(tile.tile.id, here: GetKeyState(Win.VK_CONTROL) < 0) }
            if message == Win.WM_RBUTTONUP, let items = ExtensionTiles.menu(tile.tile.id, in: self, unpin: "Unpin") {
                openMenu(items, x: tile.rect.x, y: tile.rect.y - 4 * scale, above: true, minWidth: 220 * scale)
            }
            return message != Win.WM_MOUSEMOVE
        }
        var git: (column: Int, part: GitPart, rect: UIRect)?
        for column in isSplit ? [0, 1] : [0] {
            if let g = bar.gitSpots(column: column).first(where: { $0.rect.contains(x, y) }) { git = (column, g.part, g.rect) }
        }
        if message == Win.WM_MOUSEMOVE, git?.column != hoveredGit?.column || git?.part != hoveredGit?.part {
            hoveredGit = git.map { (column: $0.column, part: $0.part) }
            invalidate()
        }
        if let git, message == Win.WM_LBUTTONUP {
            let owner = git.column == 0 ? leftActivePane : rightActivePane ?? activePane
            if owner !== activePane, let i = panes.firstIndex(where: { $0 === owner }) { activate(i) }
            gitClick(git.part, at: git.rect)
            return true
        }
        if git != nil { return message != Win.WM_MOUSEMOVE }
        switch message {
        case Win.WM_MOUSEMOVE:
            if hit != hoveredCrumb || onTheme != themeHovered || onExtensions != extensionsHovered {
                hoveredCrumb = hit
                themeHovered = onTheme
                extensionsHovered = onExtensions
                invalidate()
            }
            return false
        case Win.WM_LBUTTONUP where onExtensions:
            extensionsClicked(bar.extensionsSpot())
            return true
        case Win.WM_LBUTTONUP where onTheme:
            showThemeMenu(above: bar.themeSpot())
            return true
        case Win.WM_LBUTTONUP, Win.WM_RBUTTONUP:
            guard let hit else { return false }
            // The column whose folder it is gets the keyboard, so what the menu does happens there.
            let owner = hit < leftSpots.count ? leftActivePane : rightActivePane ?? activePane
            if owner !== activePane, let i = panes.firstIndex(where: { $0 === owner }) { activate(i) }
            showCrumbMenu(spots[hit], copyOnly: message == Win.WM_RBUTTONUP)
            return true
        default:
            return hit != nil
        }
    }

    /// The rectangle of a part of the path in the status bar, for clicking it.
    func crumbRect(_ label: String, column: Int = 0) -> UIRect? {
        chrome(on: canvas, layout: layout).crumbSpots(column: column).first { $0.label == label }?.rect
    }

    /// The folder icon at the start of the path.
    var folderIconRect: UIRect? {
        guard let first = chrome(on: canvas, layout: layout).crumbSpots().first else { return nil }
        return UIRect(x: first.hit.x + 2, y: first.hit.y, width: 8 * scale, height: first.hit.height)
    }

    // MARK: - ssh

    /// A question from ssh in one of this window's tabs: that tab shows it, coming to the front if it isn't already.
    private func answerAskpass(_ request: Askpass.Request, _ reply: @escaping (String?) -> Void) {
        if let pane = panes.first(where: { $0.remote?.token == request.token }) {
            pane.answerForRemote(request.prompt, reply: reply)
            invalidate()
            return
        }
        guard let i = panes.firstIndex(where: { $0.askpassToken == request.token }) else { return reply(nil) }
        if i != activeIndex { selectTab(i) }
        panes[i].answerForTerminal(request.prompt, reply: reply)
        invalidate()
    }

    /// The pane's "Lost connection" bar takes the clicks over it, not the terminal underneath.
    private func lostBarMouse(_ message: UINT, x: Float, y: Float) -> Bool {
        let pane = self.pane(atX: x)
        let button = pane.lostBarButton(atX: x, y: y)
        if pane.hoveredLostButton != button {
            pane.hoveredLostButton = button
            invalidate()
        }
        guard pane.lostBarContains(x: x, y: y) else { return false }
        if message == Win.WM_MOUSEMOVE { setHovered(.terminal, nonClient: false) }
        if message == Win.WM_LBUTTONUP, let button {
            switch button {
            case .reconnect:
                pane.reconnect()
                focusTerminal()
            case .close:
                pane.dismissLost()
                if let i = panes.firstIndex(where: { $0 === pane }) { closeTab(i) }
            }
        }
        return true
    }

    /// Hosts from ~/.ssh/config and known_hosts, as on the Mac. A new tab connects; with Alt held, this one does.
    /// The status bar's ssh hosts, as the Mac's dropdown: New Connection… (which types "ssh " to put a host after),
    /// the ones typed before under Recent, those in ~\.ssh\config, the known ones, and Edit SSH Config…. Typing narrows
    /// them, and "ssh user@host" (or just user@host) that isn't listed becomes a row to connect to it. A new tab, or
    /// with Alt held, this pane.
    private func showHostsMenu() {
        let folder = (ProcessInfo.processInfo.environment["USERPROFILE"] ?? "") + "\\.ssh"
        let (configured, known) = SSHHostList.load(sshFolder: folder)
        func connect(_ target: String, here: Bool, remember: Bool) {
            if remember { SSHRecent.remember(target) }
            // In this pane only when its shell is at a prompt to take it; otherwise a new tab, rather than typing into
            // whatever's running.
            if !(here && activePane.atPrompt) { newTab() }
            activePane.pendingCommand = "ssh " + target
        }
        // Hold Alt to connect in this pane instead of a new tab, as Option does on the Mac.
        func item(_ target: String, title: String, detail: String?, icon: UInt16, remember: Bool = false) -> MenuItem {
            var item = MenuItem(title: title, icon: icon, detail: detail) { connect(target, here: false, remember: remember) }
            item.alternate = ("\(title) \u{2014} in This Pane", { connect(target, here: true, remember: remember) })
            return item
        }
        let server: UInt16 = 0xE774, clock: UInt16 = 0xE81C
        var items = [MenuItem(title: "New Connection\u{2026}", icon: 0xE710, fill: "ssh "), .separator]
        let recent = SSHRecent.list
        if !recent.isEmpty {
            items += [.header("Recent")] + recent.map { item($0, title: $0, detail: nil, icon: clock, remember: true) } + [.separator]
        }
        items.append(.header(configured.isEmpty ? "No hosts in ~\\.ssh\\config" : "SSH Config"))
        items += configured.map { item($0.target, title: $0.title, detail: $0.detail, icon: server) }
        if !known.isEmpty {
            items += [.separator, .header("Known Hosts")]
            items += known.prefix(200).map { item($0.target, title: $0.title, detail: nil, icon: server) }
        }
        items += [.separator, MenuItem(title: "Edit SSH Config\u{2026}", icon: 0xE70F) {
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let config = folder + "\\config"
            if !FileManager.default.fileExists(atPath: config) { _ = FileManager.default.createFile(atPath: config, contents: Data()) }
            _ = wide(config).withUnsafeBufferPointer { ShellExecuteW(nil, nil, $0.baseAddress, nil, nil, 1) }
        }]
        let listed = Set((configured + known).flatMap { [$0.title.lowercased(), $0.target.lowercased()] } + recent.map { $0.lowercased() })
        let anchor = layout.hostsButton
        openMenu(items, x: anchor.x, y: anchor.y - 2 * scale, above: true, search: "Connect to a host (Alt: this pane)", minWidth: 320 * scale)
        menu?.prefix = "ssh "
        menu?.extra = { typed in
            // "ssh user@host" that isn't listed: a row to connect to it, kept under Recent after.
            guard let target = SSHTarget.newTarget(typed), !listed.contains(target.lowercased()) else { return [] }
            return [item(target, title: "ssh " + target, detail: "new connection", icon: 0xE72A, remember: true)]
        }
    }

    var hostsButtonRect: UIRect { layout.hostsButton }

    // MARK: - Themes

    private func useTheme(_ name: String) { AppSettings.shared.set("theme", name) }

    /// Every theme, Solanum's first, with the current one checked.
    private func showThemeMenu(above spot: UIRect) {
        let settings = AppSettings.shared, current = settings.themeName
        func items(_ specs: [ThemeSpec]) -> [MenuItem] {
            specs.map { spec in MenuItem(title: spec.name, isChecked: spec.name == current) { [weak self] in self?.useTheme(spec.name) } }
        }
        var all = items([ThemeSpecs.solanumDefault] + ThemeSpecs.outerWilds)
        if !settings.customThemes.isEmpty { all += [.separator] + items(settings.customThemes) }
        all += [.separator] + items(ThemeSpecs.vsCode)
        // As on the Mac: Settings' Appearance page, for your own themes and the rest.
        all += [.separator, MenuItem(title: "Open Theme Settings") { SettingsWindow.shared.show(.appearance) }]
        let width = MenuView.width(for: all, canvas: canvas, scale: scale)
        openMenu(all, x: spot.maxX - width, y: spot.y - 2 * scale, above: true)
    }

    var themeSpotRect: UIRect { chrome(on: canvas, layout: layout).themeSpot() }
    var extensionsSpotRect: UIRect { chrome(on: canvas, layout: layout).extensionsSpot() }
    /// For tests: a click on the status bar's Extensions button.
    func clickExtensionsForTest() { extensionsClicked(extensionsSpotRect) }
    /// The icons in the status bar left of its Extensions button (Web Pages' own, then the pinned sites'), for tests.
    var siteTileRects: [(id: String, rect: UIRect)] {
        chrome(on: canvas, layout: layout).tileSpots().tiles.map { ($0.tile.id, $0.rect) }
    }
    var keepAwakeButtonRect: UIRect { layout.keepAwakeButton }

    // MARK: - Dragging tabs

    /// While a tab is dragged: a group's chip it's over (it would join that group), the column it would move to when it's
    /// over the terminals (shown with an overlay, as on the Mac), and whether it's past its group's end (it would leave).
    private var tabDropChip: TabGroup?
    private var tabSplitTarget: Int?
    /// While split, the other column's strip a dragged tab is over: that column, and the tab it would go in front of.
    private var tabStripTarget: (column: Int, at: Int)?
    private var tabLeavesGroup = false
    /// The group a dragged tab started in: it leaves it as soon as it's away from that group's tabs, and is back in it
    /// when it returns among them, so it never shows as a group of its own.
    private var tabHomeGroup: TabGroup?

    /// After a dragged tab has moved: in its group while it's beside one of the group's tabs, otherwise in none. Done
    /// to the tabs as they're being changed, before `reorder` gathers each group's tabs together: a tab still in its group
    /// when it had moved away was pulled back to it, and the tab it had passed was put in the group in its place.
    private static func regroupDragged(_ i: Int, home: TabGroup?, in tabs: [TerminalPane]) {
        guard let home, tabs.indices.contains(i) else { return }
        let column = tabs[i].column
        func member(_ k: Int) -> Bool { tabs.indices.contains(k) && k != i && tabs[k].group === home && tabs[k].column == column }
        tabs[i].group = member(i - 1) || member(i + 1) ? home : nil
    }

    /// A press, move or release while a tab is held. True if it dealt with the mouse.
    private func tabDragMouse(_ message: UINT, x: Float, y: Float) -> Bool {
        guard var press = tabPress else { return false }
        switch message {
        case Win.WM_MOUSEMOVE:
            if !press.dragging {
                guard abs(x - press.startX) > 4 * scale else { return true }
                press.dragging = true
                SetCapture(hwnd)
            }
            let l = layout, pane = panes[press.index], column = l.column(ofTab: press.index), v = l.tabViewport(column: column), w = l.tabWidth(column: column)
            let range = l.tabRange(column: column)
            draggedX = min(max(x - press.grab, v.x), max(v.maxX - w, v.x))
            tabDropChip = nil
            tabSplitTarget = nil
            tabStripTarget = nil
            tabLeavesGroup = false
            let overColumn = l.isSplit && x >= l.divider ? 1 : 0
            if y > l.tabBarHeight + 6 * scale && y < l.statusBar.y {
                // Down over the terminals. Split, the other column's (or, its last tab leaving, the whole window, one
                // column again); not split yet, the half it's over, which it would take, left or right.
                if l.isSplit {
                    if overColumn != pane.column { tabSplitTarget = overColumn }
                } else if panes.count > 1 {
                    tabSplitTarget = x < terminalArea.x + terminalArea.width / 2 ? 0 : 1
                }
            } else if l.isSplit && y <= l.tabBarHeight && overColumn != pane.column,
                      case .chip(let first) = l.part(atX: x, y: min(y, l.tabBarHeight - 2)), let g = panes[first].group,
                      l.column(ofTab: first) == overColumn {
                // Over a group's chip in the other column: it would go over there and join that group.
                tabDropChip = g
            } else if l.isSplit && y <= l.tabBarHeight && overColumn != pane.column {
                // Over the other column's strip: it would go in there, where the bar shows.
                let target = l.tabRange(column: overColumn)
                tabStripTarget = (overColumn, target.first { l.tab($0).x + l.tab($0).width / 2 > x } ?? target.upperBound)
            } else if case .chip(let first) = l.part(atX: x, y: min(y, l.tabBarHeight - 2)), let g = panes[first].group, g !== pane.group,
                      l.column(ofTab: first) == column {
                // Over another group's chip: it would join that group.
                tabDropChip = g
            } else {
                // It trades places with a neighbor as it passes halfway over it, as on the Mac: a tab of its own group (or
                // one with none) by itself, another group as a whole, so it never lands inside one.
                if tabHomeGroup == nil { tabHomeGroup = pane.group }
                var moved = true, guardCount = 0
                while moved && guardCount < 64 {
                    moved = false
                    guardCount += 1
                    let floating = UIRect(x: draggedX, y: 0, width: w, height: 1), l = layout
                    func span(_ i: Int) -> ClosedRange<Int> {
                        panes[i].group == nil || panes[i].group === tabHomeGroup ? i...i : unitSpan(at: i)
                    }
                    if press.index + 1 < range.upperBound {
                        let next = span(press.index + 1), e = stripExtent(next, l)
                        if floating.maxX > (e.x + e.maxX) / 2 {
                            let home = tabHomeGroup
                            reorder { tabs in
                                tabs.insert(tabs.remove(at: press.index), at: next.upperBound)
                                Self.regroupDragged(next.upperBound, home: home, in: tabs)
                            }
                            press.index = panes.firstIndex { $0 === pane } ?? next.upperBound
                            moved = true
                            continue
                        }
                    }
                    if press.index > range.lowerBound {
                        let before = span(press.index - 1), e = stripExtent(before, l)
                        if floating.x < (e.x + e.maxX) / 2 {
                            let home = tabHomeGroup
                            reorder { tabs in
                                tabs.insert(tabs.remove(at: press.index), at: before.lowerBound)
                                Self.regroupDragged(before.lowerBound, home: home, in: tabs)
                            }
                            press.index = panes.firstIndex { $0 === pane } ?? before.lowerBound
                            moved = true
                        }
                    }
                }
                // Past the end of its group (with nothing there to trade with): it would leave the group.
                if let g = pane.group, panes.filter({ $0.group === g }).count > 1 {
                    let slot = layout.tab(press.index), center = x - press.grab + w / 2
                    let isLast = press.index + 1 >= range.upperBound || panes[press.index + 1].group !== g
                    let isFirst = press.index == range.lowerBound || panes[press.index - 1].group !== g
                    if isLast && center > slot.maxX + w * 0.25 { tabLeavesGroup = true }
                    if isFirst && center < (layout.chip(press.index)?.x ?? slot.x) - w * 0.25 { tabLeavesGroup = true }
                }
            }
            // Away from its own strip, the tab lifts out of it and comes with the pointer, so it's plain what's held.
            dragGhost = ghostOffBar(y) || tabStripTarget != nil
                ? DragGhost(title: pane.tabTitle, glyph: nil, x: x, y: y, grabX: press.grab, grabY: 14 * scale, color: pane.group?.color.rgb) : nil
            tabPress = press
            invalidate()
            return true
        case Win.WM_LBUTTONUP:
            dragGhost = nil
            tabStripTarget = nil
            if press.dragging {
                ReleaseCapture()
                let pane = panes[press.index], l = layout
                let over = l.isSplit && y <= l.tabBarHeight ? (x >= l.divider ? 1 : 0) : pane.column
                let (chip, split, leaves) = (tabDropChip, tabSplitTarget, tabLeavesGroup)
                tabHomeGroup = nil
                tabPress = nil
                tabDropChip = nil
                tabSplitTarget = nil
                tabLeavesGroup = false
                if let split {
                    // Dropped on the terminals: into the other column; or, splitting the window, the half it was let go over.
                    if !isSplit && split == 0 { splitToLeft(pane) } else { moveToOtherColumn(pane) }
                } else if let chip {
                    add([pane], to: chip)
                } else if over != pane.column {
                    // Dropped on the other column's strip: into it, where it was let go.
                    let target = l.tabRange(column: over)
                    let at = target.first { l.tab($0).x + l.tab($0).width / 2 > x } ?? target.upperBound
                    moveToOtherColumn(pane, at: at > press.index ? at - 1 : at)
                } else if leaves {
                    pane.group = nil
                } else {
                    TabGroupOps.settle(pane, in: panes)
                }
            }
            tabPress = nil
            tabHomeGroup = nil
            invalidate()
            return press.dragging
        default:
            return false
        }
    }

    /// Where a dragged tab would land: a bar at its place (in its group's color while it's in one), past its group's end
    /// when it would leave it. None while it's over a chip or the terminals, which show it their own way.
    private var tabDropMarker: (x: Float, color: UInt32)? {
        guard let press = tabPress, press.dragging, tabDropChip == nil, tabSplitTarget == nil, panes.indices.contains(press.index) else { return nil }
        let l = layout, slot = l.tab(press.index), pane = panes[press.index], gap = 3 * scale
        guard tabLeavesGroup, let g = pane.group else {
            return (slot.x - gap / 2, pane.group?.color.rgb ?? TerminalPalette.accent)
        }
        let isFirst = press.index == 0 || panes[press.index - 1].group !== g || panes[press.index - 1].column != pane.column
        let first = panes.firstIndex { $0.group === g } ?? press.index
        return (isFirst && (l.chip(first).map { draggedX < $0.x } ?? false) ? (l.chip(press.index)?.x ?? slot.x) - gap * 2 : slot.maxX + gap * 2, TerminalPalette.accent)
    }

    /// Over the terminals while a tab is dragged (or a page's sub-tab, over the other column): where it would go, as on
    /// the Mac. The other column; the whole window, when the tab is the last in its column and the split would close;
    /// or, not split yet, the half it would take.
    private func drawSplitDrop(on target: Canvas) {
        guard let column = tabSplitTarget ?? editorDropColumn else { return }
        let l = layout
        var r = isSplit ? (column == 1 ? rightTerminalArea : terminalArea) : terminalArea
        let closesSplit = tabSplitTarget != nil && isSplit && tabPress.map { p in panes.indices.contains(p.index) && panes.filter { $0.column == panes[p.index].column }.count == 1 } == true
        if closesSplit {
            r = UIRect(x: terminalArea.x, y: terminalArea.y, width: rightTerminalArea.maxX - terminalArea.x, height: terminalArea.height)
        } else if !isSplit {
            let half = (r.width / 2).rounded()
            r = UIRect(x: column == 1 ? r.x + half : r.x, y: r.y, width: column == 1 ? r.width - half : half, height: r.height)
        }
        let inset = 8 * scale
        r = UIRect(x: r.x + inset, y: r.y + inset, width: max(r.width - inset * 2, 0), height: max(min(r.height, l.statusBar.y - r.y) - inset * 2, 0))
        sol_canvas_fill_rounded(target.raw, r.x, r.y, r.width, r.height, 10 * scale, TerminalPalette.accent, 0.16)
        sol_canvas_stroke_rounded(target.raw, r.x + 1, r.y + 1, r.width - 2, r.height - 2, 10 * scale, TerminalPalette.accent, 0.85, 2 * scale)
    }

    // MARK: - Dragging group chips

    /// A press on a group's chip, which may turn into dragging the group (chip and tabs) along the strip: it follows the
    /// pointer, a bar shows where it would land, and it moves there when let go, as on the Mac.
    private var chipPress: (group: TabGroup, grab: Float, startX: Float, dragging: Bool)?
    private var chipDragX: Float = 0
    /// The tab the dragged group would land in front of (the column's end index for the end).
    private var chipInsertBefore: Int?

    /// A press, move or release while a chip is held. True if it dealt with the mouse; a press let go without moving is
    /// still a click, which collapses or expands the group.
    private func chipDragMouse(_ message: UINT, x: Float, y: Float) -> Bool {
        guard var press = chipPress else { return false }
        switch message {
        case Win.WM_MOUSEMOVE:
            if !press.dragging {
                guard abs(x - press.startX) > 4 * scale else { return true }
                press.dragging = true
                chipPress = press
                SetCapture(hwnd)
            }
            chipDragX = x
            chipInsertBefore = groupInsertion(press.group, blockX: x - press.grab)
            dragGhost = ghostOffBar(y) ? DragGhost(title: groupGhostTitle(press.group), glyph: nil, x: x, y: y, grabX: press.grab, grabY: 14 * scale,
                                                   color: press.group.color.rgb) : nil
            invalidate()
            return true
        case Win.WM_LBUTTONUP:
            chipPress = nil
            guard press.dragging else { return false }
            ReleaseCapture()
            pressed = nil
            dragGhost = nil
            if let at = chipInsertBefore { moveGroup(press.group, before: at) }
            chipInsertBefore = nil
            invalidate()
            return true
        default:
            return false
        }
    }

    /// Whether the pointer's gone far enough above or below the tab bar that what's dragged along it should follow it there.
    private func ghostOffBar(_ y: Float) -> Bool { y > layout.tabBarHeight + 4 * scale || y < 0 }

    private func groupGhostTitle(_ g: TabGroup) -> String {
        let n = panes.filter { $0.group === g }.count
        let tabs = n == 1 ? "1 tab" : "\(n) tabs"
        return g.name.isEmpty ? tabs : g.name + "  ·  " + tabs
    }

    /// The tabs a tab moves with: its group's, or just itself.
    private func unitSpan(at i: Int) -> ClosedRange<Int> {
        guard let g = panes[i].group else { return i...i }
        let column = panes[i].column
        var a = i, b = i
        while a > 0, panes[a - 1].group === g, panes[a - 1].column == column { a -= 1 }
        while b + 1 < panes.count, panes[b + 1].group === g, panes[b + 1].column == column { b += 1 }
        return a...b
    }

    /// Where a run of tabs is in the strip, chip and all.
    private func stripExtent(_ r: ClosedRange<Int>, _ l: WindowLayout) -> (x: Float, maxX: Float) {
        let last = l.tab(r.upperBound)
        return (l.chip(r.lowerBound)?.x ?? l.tab(r.lowerBound).x, last.x + last.width)
    }

    /// The group's tabs, and the other runs (a tab, or a whole group) in its column, in order.
    private func columnUnits(of g: TabGroup) -> (me: ClosedRange<Int>, others: [ClosedRange<Int>], end: Int)? {
        guard let f = panes.firstIndex(where: { $0.group === g }) else { return nil }
        let me = unitSpan(at: f), range = layout.tabRange(column: panes[f].column)
        var others: [ClosedRange<Int>] = []
        var i = range.lowerBound
        while i < range.upperBound {
            let u = unitSpan(at: i)
            if u != me { others.append(u) }
            i = u.upperBound + 1
        }
        return (me, others, range.upperBound)
    }

    /// The tab the group, its left edge dragged to `blockX`, would land in front of: the first run whose middle is past it.
    private func groupInsertion(_ g: TabGroup, blockX: Float) -> Int? {
        guard let units = columnUnits(of: g) else { return nil }
        let l = layout
        for u in units.others {
            let e = stripExtent(u, l)
            if blockX < (e.x + e.maxX) / 2 { return u.lowerBound }
        }
        return units.end
    }

    /// Moves a group's tabs in front of tab `at` (or to the end of their column).
    private func moveGroup(_ g: TabGroup, before at: Int) {
        guard let units = columnUnits(of: g) else { return }
        let me = units.me
        guard at != me.lowerBound, at != me.upperBound + 1 else { return }
        reorder { tabs in
            let block = Array(tabs[me])
            tabs.removeSubrange(me)
            tabs.insert(contentsOf: block, at: at > me.upperBound ? at - me.count : at)
        }
    }

    /// The dragged group as drawn, and the bar where it would land.
    private var chipDragShape: (lifted: (first: Int, last: Int, dx: Float), marker: (x: Float, color: UInt32)?)? {
        guard let press = chipPress, press.dragging, let units = columnUnits(of: press.group) else { return nil }
        let l = layout, dx = chipDragX - press.startX, gap = 3 * scale
        var marker: (x: Float, color: UInt32)?
        if let at = chipInsertBefore, at != units.me.lowerBound, at != units.me.upperBound + 1 {
            let x = at < units.end ? stripExtent(unitSpan(at: at), l).x - gap : (units.others.last.map { stripExtent($0, l).maxX } ?? 0) + gap
            marker = (x, press.group.color.rgb)
        }
        return ((units.me.lowerBound, units.me.upperBound, dx), marker)
    }

    /// Presses a tab and drags it to a point anywhere in the window (onto a chip, or down over the terminals), as the mouse
    /// would. `check` runs while it's held there, before it's let go.
    func dragTab(_ i: Int, toX x: Float, y: Float, check: (() -> Void)? = nil) {
        let r = layout.tab(i)
        func at(_ px: Float, _ py: Float) -> LPARAM { LPARAM(Int(px) & 0xFFFF) | (LPARAM(Int(py) & 0xFFFF) << 16) }
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDOWN, 1, at(r.x + 20, r.midY))
        _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, 1, at(x, r.midY))
        _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, 1, at(x, y))
        check?()
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, at(x, y))
    }

    /// Presses a tab and drags it along the bar to `x` in small steps, as a hand on a mouse does. For tests.
    func dragTabSmoothly(_ i: Int, toX x: Float, steps: Int = 30) {
        let r = layout.tab(i), y = r.midY, from = r.x + 20
        func at(_ px: Float) -> LPARAM { LPARAM(Int(px) & 0xFFFF) | (LPARAM(Int(y) & 0xFFFF) << 16) }
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDOWN, 1, at(from))
        for k in 1...steps { _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, 1, at(from + (x - from) * Float(k) / Float(steps))) }
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, at(x))
    }

    /// For tests: taken for the window in front (as the taskbar's click makes it), without taking the keyboard.
    var inFrontForTest = false
    /// For tests: what Windows tells the window as a taskbar click brings it to the front while minimized.
    func activatedWhileMinimizedForTest() {
        inFrontForTest = true
        _ = SendMessageW(hwnd, 0x0006, WPARAM(1 | (1 << 16)), 0)
    }

    /// For tests: the window as shown, saved as a BMP.
    func saveCapturedForTest(to path: String) {
        let shot = capturedForTest(full: false)
        guard shot.width > 0 else { return }
        var data = Data()
        func put32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func put16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let size = UInt32(shot.width * shot.height * 4)
        data.append(contentsOf: [0x42, 0x4D]); put32(54 + size); put32(0); put32(54)
        put32(40); put32(UInt32(shot.width)); put32(UInt32(bitPattern: Int32(-shot.height))); put16(1); put16(32)
        put32(0); put32(size); put32(2835); put32(2835); put32(0); put32(0)
        shot.pixels.withUnsafeBytes { data.append(contentsOf: $0) }
        try? data.write(to: URL(fileURLWithPath: path))
    }

    /// For tests: the window drawn now.
    func redrawNowForTest() { invalidate(); UpdateWindow(hwnd) }

    /// For tests: a click on one of the caption buttons (minimize, maximize).
    func pressCaptionButtonForTest(_ part: WindowPart) { pressCaptionButton(part) }
    var isMinimizedForTest: Bool { IsIconic(hwnd) }
    var isMaximizedForTest: Bool { IsZoomed(hwnd) }
    /// Shown again as it was, without taking the keyboard.
    func showWithoutActivatingForTest() { ShowWindow(hwnd, Win.SW_SHOWNOACTIVATE) }

    /// For tests: asks for a redraw of the status bar alone, as a GIF's frame or the steam does, and draws it now.
    func repaintStatusBarForTest() {
        var rect = RECT(left: 0, top: LONG(max(currentLayout.statusBar.y, 0)), right: LONG(clientWidth), bottom: LONG(clientHeight))
        InvalidateRect(hwnd, &rect, false)
        UpdateWindow(hwnd)
    }

    /// For tests: the whole window drawn now, then the window's pixels as shown (32-bit, top row first), and its width.
    func capturedForTest(full: Bool) -> (pixels: [UInt32], width: Int, height: Int) {
        if full { invalidate(); UpdateWindow(hwnd) }
        let w = clientWidth, h = clientHeight
        guard w > 0, h > 0, let screen = GetDC(hwnd), let dc = CreateCompatibleDC(screen),
              let bitmap = CreateCompatibleBitmap(screen, Int32(w), Int32(h)) else { return ([], 0, 0) }
        defer { DeleteObject(bitmap); DeleteDC(dc); ReleaseDC(hwnd, screen) }
        let old = SelectObject(dc, bitmap)
        // PW_CLIENTONLY (1) | PW_RENDERFULLCONTENT (2): what Direct2D drew, as shown.
        _ = PrintWindow(hwnd, dc, 3)
        SelectObject(dc, old)
        var info = BITMAPINFO()
        info.bmiHeader.biSize = DWORD(MemoryLayout<BITMAPINFOHEADER>.size)
        info.bmiHeader.biWidth = LONG(w)
        info.bmiHeader.biHeight = -LONG(h)
        info.bmiHeader.biPlanes = 1
        info.bmiHeader.biBitCount = 32
        var pixels = [UInt32](repeating: 0, count: w * h)
        _ = GetDIBits(dc, bitmap, 0, UINT(h), &pixels, &info, UINT(0))
        return (pixels, w, h)
    }

    /// The strip as a line, for tests: each tab's title, with its group's name ("a [web: b c] d").
    var stripForTest: String {
        var out: [String] = [], open: TabGroup?
        for p in panes {
            if p.group !== open {
                if open != nil { out[out.count - 1] += "]" }
                if let g = p.group { out.append("[" + (g.name.isEmpty ? "g" : g.name) + ":") }
                open = p.group
            }
            out.append(p.tabTitle)
        }
        if open != nil { out[out.count - 1] += "]" }
        return out.joined(separator: " ")
    }

    /// What a drag shows while it's held: the overlay's column, a chip lit up, and the landing bar. For tests.
    var dragShows: (split: Int?, chip: Bool, marker: Bool) {
        (tabSplitTarget, tabDropChip != nil, tabDropMarker != nil || chipDragShape?.marker != nil)
    }

    /// Presses a group's chip and drags it to a position, as the mouse would.
    func dragChip(_ first: Int, toX x: Float) {
        guard let r = layout.chip(first) else { return }
        let y = Int(r.midY)
        func at(_ px: Int) -> LPARAM { LPARAM(px & 0xFFFF) | (LPARAM(y & 0xFFFF) << 16) }
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDOWN, 1, at(Int(r.x + 5)))
        _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, 1, at(Int(x)))
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, at(Int(x)))
    }

    private func moveTab(from: Int, to: Int) {
        let active = panes[activeIndex]
        let pane = panes.remove(at: from)
        panes.insert(pane, at: to)
        activeIndex = panes.firstIndex { $0 === active } ?? activeIndex
    }

    /// Presses a tab and drags it to a position, as the mouse would.
    func dragTab(_ i: Int, toX x: Float) {
        let r = layout.tab(i), y = Int(r.midY)
        func at(_ px: Int) -> LPARAM { LPARAM(px & 0xFFFF) | (LPARAM(y & 0xFFFF) << 16) }
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDOWN, 1, at(Int(r.x + 20)))
        _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, 1, at(Int(x)))
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, at(Int(x)))
    }

    /// Keys while a sidebar has the focus. False hands the key on, and typing goes back to the terminal.
    private func sidebarKey(_ key: Int32, _ sidebar: FileSidebar, shift: Bool, ctrl: Bool, alt: Bool) -> Bool {
        let tree = sidebar.tree
        // A deleted file's row can't be renamed, deleted, copied or opened.
        let selected = tree.selectedIndex.map { tree.rows[$0].entry }.flatMap { $0.isDeleted ? nil : $0 }
        // Explorer's keys for files, and the Mac's: Enter renames as Return does there (F2 too), Ctrl+Down opens as
        // Command-Down does, and Space opens.
        switch key {
        case Win.VK_F2 where !ctrl && !alt, Win.VK_RETURN where !ctrl && !alt && !shift:
            if let selected { beginRename(selected, sidebar) }
            return true
        case Win.VK_DOWN where ctrl && !alt:
            if let i = tree.selectedIndex { activate(tree.rows[i].entry, in: sidebar) }
            invalidate()
            return true
        case Win.VK_DELETE where !ctrl && !alt:
            if let selected, let i = tree.selectedIndex {
                let r = sidebarLayout(sidebar).row(i - tree.scrollTop)
                deleteFiles([selected], sidebar, x: r.x + 24 * scale, y: r.maxY)
            }
            return true
        case 0x43 where ctrl && shift && !alt:
            if let selected { activePane.setClipboard(selected.path) }
            return true
        case 0x43 where ctrl && !alt, 0x58 where ctrl && !alt:
            if let selected { copyFiles([selected.path], cut: key == 0x58, sidebar) }
            return true
        case 0x56 where ctrl && !alt:
            if let folder = targetFolder(selected, in: sidebar) { pasteFiles(into: folder, sidebar) }
            return true
        case 0x4E where ctrl && shift && !alt:
            if let folder = targetFolder(selected, in: sidebar) { beginNew(folder: true, in: folder, sidebar) }
            return true
        default: break
        }
        switch key {
        case Win.VK_UP: tree.moveSelection(by: -1)
        case Win.VK_DOWN: tree.moveSelection(by: 1)
        case Win.VK_PRIOR: tree.moveSelection(by: -max(sidebarLayout(sidebar).rowsShowing - 1, 1))
        case Win.VK_NEXT: tree.moveSelection(by: max(sidebarLayout(sidebar).rowsShowing - 1, 1))
        case Win.VK_RIGHT: tree.stepIn()
        case Win.VK_LEFT: tree.stepOut()
        case Win.VK_RETURN, Win.VK_SPACE:
            // Space, or Enter with Ctrl or Shift.
            if let i = tree.selectedIndex { activate(tree.rows[i].entry, in: sidebar) }
        case Win.VK_ESCAPE:
            focusTerminal()
        default:
            focusTerminal()
            return false
        }
        tree.keepSelectionVisible(rowsShowing: sidebarLayout(sidebar).rowsShowing)
        invalidate()
        return true
    }

    // Sidebars' shape is kept between launches. Tests start with them hidden, and leave a person's settings alone.
    private struct SidebarSettings {
        var leftVisible = true, rightVisible = false, showHidden = false
        var leftWidth: Float = 240, rightWidth: Float = 240
    }

    private static var sidebarSettingsFile: URL? {
        guard !CommandLine.arguments.contains("--window-test"), let appData = ProcessInfo.processInfo.environment["APPDATA"] else { return nil }
        return URL(fileURLWithPath: appData).appendingPathComponent("Solanum").appendingPathComponent("sidebars.txt")
    }

    private static func loadSidebarSettings() -> SidebarSettings {
        guard !CommandLine.arguments.contains("--window-test") else { return SidebarSettings(leftVisible: false) }
        var settings = SidebarSettings()
        guard let file = sidebarSettingsFile, let text = try? String(contentsOf: file, encoding: .utf8) else { return settings }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "left": settings.leftVisible = parts[1] == "1"
            case "right": settings.rightVisible = parts[1] == "1"
            case "hidden": settings.showHidden = parts[1] == "1"
            case "leftWidth": settings.leftWidth = Float(parts[1]) ?? 240
            case "rightWidth": settings.rightWidth = Float(parts[1]) ?? 240
            default: break
            }
        }
        return settings
    }

    private func saveSidebarSettings() {
        guard let file = Self.sidebarSettingsFile else { return }
        let text = "left=\(left.chosen ? 1 : 0)\nright=\(right.isVisible ? 1 : 0)\nhidden=\(left.tree.showHidden ? 1 : 0)\nleftWidth=\(left.width)\nrightWidth=\(right.width)\n"
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: file, atomically: true, encoding: .utf8)
    }

    // MARK: - Tab groups

    /// Each group by the index of its first tab.
    private func groupStarts() -> [(Int, TabGroup)] {
        panes.indices.compactMap { i in
            guard let g = panes[i].group, i == 0 || panes[i - 1].group !== g || panes[i - 1].column != panes[i].column else { return nil }
            return (i, g)
        }
    }

    private var hiddenTabs: Set<Int> { Set(panes.indices.filter { panes[$0].group?.collapsed == true && tucksAway(panes[$0]) }) }

    /// Whether a tab goes out of sight in its group collapsed. A project's keeps its Lead out to click into, and the tab
    /// you're in (a worker's, gone into from the Lead) out beside it, rather than opening the group again, as on the Mac.
    private func tucksAway(_ pane: TerminalPane) -> Bool {
        guard let p = ProjectBook.project(for: pane.group) else { return true }
        return p.lead !== pane && !visiblePanes.contains { $0 === pane }
    }

    /// How wide each chip is: its label, or a dot for a group with no name, or room for the name being typed.
    private func chipWidths() -> [Int: Float] {
        guard canvas != nil else { return [:] }
        var out: [Int: Float] = [:]
        func measure(_ text: String) -> Float {
            let units = Array(text.utf16)
            return sol_canvas_measure_label(canvas.raw, units, Int32(units.count), 11.5 * scale, 1)
        }
        for (first, g) in groupStarts() {
            if case .group(let named)? = naming?.target, named === g {
                let text = naming!.field.text.isEmpty ? naming!.placeholder : naming!.field.text
                out[first] = min(max(measure(text) + 26 * scale, 90 * scale), 200 * scale).rounded()
                continue
            }
            let label = g.chipLabel(count: panes.filter { $0.group === g }.count)
            out[first] = label.isEmpty ? (20 * scale).rounded() : min(measure(label) + 18 * scale, 160 * scale).rounded()
        }
        return out
    }

    private var pickedPanes: [TerminalPane] { panes.filter { pickedTabs.contains($0.id) } }

    private func clearPicked() {
        guard !pickedTabs.isEmpty else { return }
        pickedTabs = []
        invalidate()
    }

    /// Ctrl adds or takes out one tab; Shift picks everything between the active tab and this one.
    private func pick(_ i: Int, range: Bool) {
        if range {
            let a = min(activeIndex, i), b = max(activeIndex, i)
            pickedTabs = Set((a...b).filter { !hiddenTabs.contains($0) }.map { panes[$0].id })
        } else {
            if pickedTabs.isEmpty { pickedTabs.insert(activePane.id) }
            if pickedTabs.remove(panes[i].id) == nil { pickedTabs.insert(panes[i].id) }
        }
        invalidate()
    }

    private func reorder(_ change: (inout [TerminalPane]) -> Void) {
        let active = panes.isEmpty ? nil : activePane
        change(&panes)
        if let active, let i = panes.firstIndex(where: { $0 === active }) { activeIndex = i }
        let wasSplit = isSplit
        normalizeColumns()
        if isSplit != wasSplit { layoutChanged() }
        settleTabScroll()
        invalidate()
    }

    /// A group is in one column: tabs going into it go there too.
    private func bring(_ list: [TerminalPane], toColumn column: Int) {
        guard list.contains(where: { $0.column != column }) else { return }
        list.forEach { $0.column = column }
        let wasSplit = isSplit
        normalizeColumns()
        if isSplit != wasSplit { layoutChanged() } else { resizePanes() }
    }

    func addToNewGroup(_ list: [TerminalPane]) {
        if let first = list.first { bring(list, toColumn: first.column) }
        var created: TabGroup?
        reorder { created = TabGroupOps.addToNewGroup(&$0, picked: list) }
        pickedTabs = []
        // Named straight away, as on the Mac.
        if let created { beginNaming(.group(created), text: "") }
    }

    private func add(_ list: [TerminalPane], to group: TabGroup) {
        if let member = panes.first(where: { $0.group === group }) { bring(list, toColumn: member.column) }
        reorder { tabs in list.forEach { TabGroupOps.add($0, to: group, in: &tabs) } }
        pickedTabs = []
    }

    private func removeFromGroup(_ list: [TerminalPane]) {
        reorder { tabs in list.forEach { TabGroupOps.remove($0, in: &tabs) } }
        pickedTabs = []
    }

    private func ungroup(_ group: TabGroup) {
        group.collapsed = false
        // A project with no workers is only its group: it ends with it.
        if let p = ProjectBook.project(for: group), p.workers.isEmpty { Projects.dissolve(p) }
        panes.filter { $0.group === group }.forEach { $0.group = nil }
        settleTabScroll()
        invalidate()
    }

    /// Collapsing the group the active tab is in moves to the nearest tab still showing, or a new one if there's none.
    func setCollapsed(_ group: TabGroup, _ collapsed: Bool) {
        guard group.collapsed != collapsed else { return }
        group.collapsed = collapsed
        tabMotions = [:]
        // Its tabs slide into the chip, or out of it, unless Windows has animations off.
        if animatesSidebars {
            groupMotion = GroupMotion(group: group, opening: !collapsed)
            _ = SetTimer(hwnd, Self.groupTimer, 10, nil)
        }
        if collapsed, activePane.group === group, hiddenTabs.contains(activeIndex) {
            let order = panes.indices.filter { panes[$0].column == activePane.column }.sorted { abs($0 - activeIndex) < abs($1 - activeIndex) }
            if let i = order.first(where: { !hiddenTabs.contains($0) }) { selectTab(i) } else { addPane() }
        }
        settleTabScroll()
        invalidate()
    }

    /// A new tab at the end of the active tab's group, in its folder.
    func newTabInGroup() {
        guard let group = activePane.group else { return newTab() }
        let folder = activePane.terminal.cwd
        let at = (panes.lastIndex { $0.group === group } ?? activeIndex) + 1
        guard addPane(at: at, cwd: folder) else { return }
        activePane.group = group
        invalidate()
    }

    private func closeTabs(_ list: [TerminalPane]) {
        list.compactMap { pane in panes.firstIndex { $0 === pane } }.sorted(by: >).forEach { closeTab($0) }
        pickedTabs = []
    }

    /// Whether a point is on the sidebar heading where the tab's name is being typed.
    private func isOnSidebarTitleField(x: Float, y: Float) -> Bool {
        guard case .sidebarTab(_, let isLeft)? = naming?.target else { return false }
        return sidebarLayout(isLeft ? left : right).title.contains(x, y)
    }

    /// The tab whose name a sidebar's heading shows (and a click there renames), as on the Mac.
    private func headingName(_ sidebar: FileSidebar) -> (pane: TerminalPane, fallback: String)? {
        guard !panes.isEmpty else { return nil }
        let pane = self.pane(for: sidebar), home = ProcessInfo.processInfo.environment["USERPROFILE"]
        let root = sidebar.tree.root
        let fallback = root.map { WindowText.crumbs($0, home: AnyPath.isUnix($0) ? pane.remote?.home : home).last ?? $0 } ?? "Files"
        return (pane, fallback)
    }

    /// Whether a part of the window is the tab or chip whose name is being typed.
    private func isOnNameField(_ part: WindowPart) -> Bool {
        guard let naming else { return false }
        switch (naming.target, part) {
        case (.tab(let id), .tab(let i)): return panes.indices.contains(i) && panes[i].id == id
        case (.group(let g), .chip(let first)): return panes.indices.contains(first) && panes[first].group === g
        default: return false
        }
    }

    private func beginNaming(_ target: NameTarget, text: String) {
        var placeholder = ""
        if case .group = target { placeholder = nextProjectName() }
        naming = (target, TextFieldState(text), placeholder)
        invalidate()
    }

    /// The suggestion a group's empty name field shows: the first "Project N" no group has, as on the Mac.
    private func nextProjectName() -> String {
        let names = Set(TabGroupOps.groups(in: panes).map(\.name))
        var n = 1
        while names.contains("Project \(n)") { n += 1 }
        return "Project \(n)"
    }

    private func finishNaming(commit: Bool) {
        guard let current = naming else { return }
        naming = nil
        if commit {
            let text = current.field.text.trimmingCharacters(in: .whitespaces)
            switch current.target {
            case .tab(let id), .sidebarTab(let id, _): panes.first { $0.id == id }?.customTitle = text.isEmpty ? nil : text
            // Enter on a new group's empty field keeps the suggestion. Clearing a name leaves it unnamed.
            case .group(let g): g.name = text.isEmpty && g.name.isEmpty ? current.placeholder : text
            }
        }
        detailsChanged()
    }

    /// A key while a name is being typed. Characters come through as WM_CHAR.
    private func namingKey(_ key: Int32, shift: Bool, ctrl: Bool) -> Bool {
        guard var current = naming else { return false }
        switch key {
        case Win.VK_RETURN, Win.VK_TAB: finishNaming(commit: true); return true
        case Win.VK_ESCAPE: finishNaming(commit: false); return true
        default:
            // The keys of any text field. Everything else goes on to become a character (WM_CHAR), which is what's
            // typed; other Ctrl keys are kept from the app while a name's being typed.
            let pane = activePane
            if current.field.key(key, shift: shift, ctrl: ctrl, paste: { pane.clipboardText() }, copy: { pane.setClipboard($0) }) == .pass {
                return ctrl
            }
        }
        naming = current
        invalidate()
        return true
    }

    private func groupItems(for list: [TerminalPane], verb: String) -> [MenuItem] {
        TabGroupOps.groups(in: panes).filter { g in !list.allSatisfy { $0.group === g } }.map { g in
            MenuItem(title: "\(verb) “\(g.displayName)”", swatch: g.color.rgb) { [weak self] in self?.add(list, to: g) }
        }
    }

    private func showTabMenu(_ i: Int, at x: Float, y: Float) {
        let pane = panes[i]
        let picked = pickedPanes
        if picked.count > 1 && picked.contains(where: { $0 === pane }) {
            let n = picked.count
            var items = [MenuItem(title: "Add \(n) Tabs to New Group") { [weak self] in self?.addToNewGroup(picked) }]
            items += groupItems(for: picked, verb: "Add \(n) Tabs to")
            if picked.contains(where: { $0.group != nil }) { items.append(MenuItem(title: "Remove from Group") { [weak self] in self?.removeFromGroup(picked) }) }
            items += [.separator, MenuItem(title: "Close \(n) Tabs") { [weak self] in self?.closeTabs(picked) }]
            openMenu(items, x: x, y: y, above: false)
            return
        }
        clearPicked()
        var items = [MenuItem(title: "Rename Tab…") { [weak self] in self?.beginNaming(.tab(pane.id), text: pane.customTitle ?? "") }]
        if pane.customTitle != nil { items.append(MenuItem(title: "Reset Tab Name") { [weak self] in pane.customTitle = nil; self?.detailsChanged() }) }
        // Linking it to a project without starting anything again (see ProjectsAdoptWindows).
        let link = Projects.linkItems(for: pane, in: self)
        if !link.isEmpty { items += [.separator] + link }
        items += [.separator, MenuItem(title: "Add Tab to New Group") { [weak self] in self?.addToNewGroup([pane]) }]
        items += groupItems(for: [pane], verb: "Add Tab to")
        if pane.group != nil { items.append(MenuItem(title: "Remove from Group") { [weak self] in self?.removeFromGroup([pane]) }) }
        if isSplit || panes.count > 1 {
            var move = MenuItem(title: isSplit ? "Move to Other Split" : "Move to New Split") { [weak self] in self?.moveToOtherColumn(pane) }
            move.shortcut = "Ctrl+Shift+D"
            items += [.separator, move]
        }
        if isSplit { items.append(MenuItem(title: "Close Split") { [weak self] in self?.closeSplit() }) }
        items += [.separator, MenuItem(title: "Close Tab") { [weak self] in self?.closeTabs([pane]) }]
        if panes.count > 1 { items.append(MenuItem(title: "Close Other Tabs") { [weak self] in self.map { $0.closeTabs($0.panes.filter { $0 !== pane }) } }) }
        if i < panes.count - 1 {
            items.append(MenuItem(title: "Close Tabs to the Right") { [weak self] in
                guard let self, let at = self.panes.firstIndex(where: { $0 === pane }) else { return }
                self.closeTabs(Array(self.panes[(at + 1)...]))
            })
        }
        openMenu(items, x: x, y: y, above: false)
    }

    private func showGroupMenu(_ group: TabGroup, at x: Float, y: Float) {
        var items: [MenuItem] = []
        if let p = ProjectBook.project(for: group) {
            // The project's tabs, Lead first, each with what its agent is doing (a ring's color for one still waiting):
            // picking one shows it.
            items.append(.header("Project \(p.name)"))
            let tabs = panes.filter { $0.group === group }
            for t in tabs.filter({ $0 === p.lead }) + tabs.filter({ $0 !== p.lead }) {
                let worker = p.workers.first { $0.pane === t }
                let role = t === p.lead ? "Lead" : worker?.name ?? t.tabTitle
                let hold = t.hold
                let state = hold?.label ?? t.agentShown?.status.label ?? "No agent running"
                let mins = worker.map { Int(Date().timeIntervalSince($0.started) / 60) }
                let detail = state + (mins.map { $0 > 0 ? " · \($0)m" : "" } ?? "")
                var item = MenuItem(title: role, swatch: hold?.rgb ?? t.agentShown?.status.rgb ?? 0x8E8E93, detail: detail) { [weak self, weak t] in
                    guard let self, let t, let i = self.panes.firstIndex(where: { $0 === t }) else { return }
                    self.selectTab(i)
                }
                if t === p.lead { item.icon = 0xE734 }
                items.append(item)
            }
            items += [.separator, MenuItem(title: "Stop Project…") { [weak self] in if let self { Projects.stopProject(p, in: self) } }, .separator]
        }
        items += [MenuItem(title: "Rename Group…") { [weak self] in self?.beginNaming(.group(group), text: group.name) }, .separator]
        for color in TabGroupColor.allCases {
            items.append(MenuItem(title: color.title, isChecked: group.color == color, swatch: color.rgb) { [weak self] in
                group.color = color
                self?.invalidate()
            })
        }
        items += [.separator,
                  MenuItem(title: "New Tab in Group") { [weak self] in
                      guard let self, let last = self.panes.lastIndex(where: { $0.group === group }) else { return }
                      if group.collapsed { group.collapsed = false }
                      self.selectTab(last)
                      self.newTabInGroup()
                  },
                  MenuItem(title: group.collapsed ? "Expand Group" : "Collapse Group") { [weak self] in self?.setCollapsed(group, !group.collapsed) },
                  MenuItem(title: "Ungroup") { [weak self] in self?.ungroup(group) },
                  MenuItem(title: "Close Group") { [weak self] in self.map { $0.closeTabs($0.panes.filter { $0.group === group }) } }]
        openMenu(items, x: x, y: y, above: false)
    }

    // MARK: - Go to Folder

    /// Folder listings for Go to Folder, by path, while it's open: nil inside while an ssh host's is on its way.
    private var goToListings: [String: [FileEntry]?] = [:]

    /// Where Go to Folder looks: this PC, or the host of an ssh tab once the sidebar's connection is up.
    private func goToPlace() -> (paths: GoToPaths, remote: RemoteConnection?)? {
        guard !panes.isEmpty else { return nil }
        let pane = activePane
        if pane.sshArguments != nil {
            guard let remote = pane.remote, remote.state == .ready, let home = remote.home else { return nil }
            return (GoToPaths(unix: true, base: pane.remoteFolder ?? home, home: home), remote)
        }
        let environment = ProcessInfo.processInfo.environment, home = environment["USERPROFILE"] ?? #"C:\"#
        var paths = GoToPaths(unix: false, base: pane.terminal.cwd ?? home, home: home)
        paths.variables = environment
        return (paths, nil)
    }

    /// Ctrl+Shift+O: a palette whose field is just a path, starting at the terminal's folder. Ctrl+Backspace clears it
    /// for typing one afresh. Enter goes there in this tab (or a new one, with Ctrl), Tab goes into the folder picked.
    func showGoToFolder(path: String? = nil) {
        goToListings = [:]
        let place = goToPlace()
        let start = path ?? place.map { $0.paths.field($0.paths.base) } ?? ""
        let waiting = activePane.sshArguments != nil && place == nil
        palette = PaletteModel(query: start, placeholder: "Go to folder: a path, ~\\…, or a folder in this one", icon: 0xE8B7,
                               emptyMessage: waiting ? "Waiting for the ssh connection…" : "No folders") { [weak self] typed in
            self?.goToItems(typed) ?? []
        }
        hoveredPaletteRow = nil
        activePane.setFocused(false)
        invalidate()
    }

    /// The folders in `dir`, or nil while an ssh host's are on their way (the rows are worked out again when they come).
    private func goToFolders(in dir: String, remote: RemoteConnection?) -> [FileEntry]? {
        if let listed = goToListings[dir] { return listed }
        guard let remote else {
            let entries = (FileSidebar.list(dir) ?? []).filter(\.isDirectory)
            goToListings[dir] = entries
            return entries
        }
        goToListings[dir] = .some(nil)
        remote.list(dir) { [weak self] entries in
            self?.runOnWindowThread {
                guard let self, let palette = self.palette, palette.isLive else { return }
                self.goToListings[dir] = (entries ?? []).filter(\.isDirectory)
                palette.refresh()
                self.invalidate()
            }
        }
        return nil
    }

    /// Whether `path` is a folder; nil while that's not known yet.
    private func isGoToFolder(_ path: String, _ paths: GoToPaths, remote: RemoteConnection?) -> Bool? {
        guard remote != nil else {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        guard let up = paths.parent(path) else { return true }
        return goToFolders(in: up, remote: remote)?.contains { $0.name == AnyPath.name(path) }
    }

    /// Go to Folder's rows for what's typed: opening that folder, then the folders that start with its last part (or,
    /// when it ends at a folder, the ones inside), as on the Mac.
    private func goToItems(_ raw: String) -> [PaletteItem] {
        guard let place = goToPlace() else { return [] }
        let paths = place.paths, remote = place.remote
        let typed = paths.cleaned(raw)
        let target = paths.resolve(typed.isEmpty ? "." : typed)
        // Here is a cd typed at the prompt; over ssh, whenever the session isn't in a full-screen program.
        let here = remote == nil ? activePane.atPrompt : activePane.canChangeRemoteFolder
        let newTab: ((String) -> Void)? = remote == nil ? { [weak self] dir in _ = self?.addPane(cwd: dir) } : nil
        let open: (String) -> Void = { [weak self] dir in
            guard let self else { return }
            if here { self.activePane.changeDirectory(to: dir); self.focusTerminal() } else { newTab?(dir) }
        }
        func shown(_ p: String) -> String { paths.shown(p) }
        var out: [PaletteItem] = []
        let isFolder = isGoToFolder(target, paths, remote: remote)
        if isFolder == true {
            if here {
                var item = PaletteItem(title: "Open \(shown(target)) Here", category: "cd in this tab", shortcut: "Enter") { open(target) }
                item.alternate = newTab.map { f in { f(target) } }
                out.append(item)
                if let newTab { out.append(PaletteItem(title: "Open \(shown(target)) in a New Tab", shortcut: "Ctrl+Enter") { newTab(target) }) }
            } else if let newTab {
                out.append(PaletteItem(title: "Open \(shown(target)) in a New Tab", category: "a program is running here", shortcut: "Enter") { newTab(target) })
            } else {
                out.append(.header("A program is running here: go once it's done"))
            }
        } else if remote == nil, !typed.isEmpty, !paths.endsInSeparator(typed), FileManager.default.fileExists(atPath: target) {
            // A file: opened above this tab's terminal, as a click in the sidebar opens it; Ctrl+Enter, in a tab of its own.
            let column = activePane.column
            var item = PaletteItem(title: "Open \(shown(target))", category: "File", shortcut: "Enter") { [weak self] in
                guard let self else { return }
                self.showFile(target, in: self.activePane, focus: true)
            }
            item.alternate = { [weak self] in self?.openFileTab(target, column: column) }
            out.append(item)
            out.append(PaletteItem(title: "Open \(shown(target)) in a New Tab", shortcut: "Ctrl+Enter") { [weak self] in self?.openFileTab(target, column: column) })
        }
        let inside = typed.isEmpty || paths.endsInSeparator(typed) || (isFolder == true && typed.hasSuffix("."))
        let parent = inside ? target : paths.parent(target) ?? target
        let stem = inside ? "" : paths.lastPart(typed).lowercased()
        let typedParent = paths.typedParent(typed)
        guard let listed = goToFolders(in: parent, remote: remote) else {
            out.append(.header("Loading \(shown(parent))…"))
            return out
        }
        let names = FileTree.sortedForDisplay(listed.filter {
            let name = $0.name.lowercased()
            return name.hasPrefix(stem) && (!$0.isHidden || stem.hasPrefix(".")) && (inside || name != stem)
        }).prefix(30)
        if inside { out.append(.header("In \(shown(parent))")) } else if !names.isEmpty { out.append(.header("Folders")) }
        if inside, let up = paths.parent(parent) {
            var item = PaletteItem(title: "..", category: "Parent folder", shortcut: "Tab") { [weak self] in self?.showGoToFolder(path: paths.field(up)) }
            item.completion = paths.field(up)
            out.append(item)
        }
        for entry in names {
            let dir = AnyPath.join(parent, entry.name)
            var item = PaletteItem(title: entry.name, category: shown(parent), shortcut: "Tab") { open(dir) }
            item.alternate = newTab.map { f in { f(dir) } }
            item.completion = typedParent + entry.name + paths.separator
            out.append(item)
        }
        if out.allSatisfy(\.isHeader) && !(inside && out.count == 1) { out.append(.header("No folder at \(shown(target))")) }
        return out
    }

    // MARK: - Shortcuts

    /// Every shortcut, as Settings › Shortcuts lists them. Ctrl stands in for the Mac's Command.
    static let shortcutGroups: [(title: String, items: [(title: String, keys: String)])] = [
        ("Solanum", [("Settings…", "Ctrl+,"), ("Command Palette…", "Ctrl+Shift+P"), ("Restart, bringing everything back", "Ctrl+Shift+R"),
                     ("Restart Fresh", "Ctrl+Alt+Shift+R")]),
        ("Shell", [("New Tab", "Ctrl+T"), ("New Tab in Group", "Ctrl+Alt+T"), ("Reopen Closed Tab", "Ctrl+Shift+T"), ("Go to Folder…", "Ctrl+Shift+O"),
                   ("Split Right", "Ctrl+Alt+D"), ("Move Tab to Other Split", "Ctrl+Shift+D"), ("Close Split", "Ctrl+Alt+W"), ("Close Tab", "Ctrl+W"),
                   ("Close Tab (also)", "Ctrl+Shift+W"), ("Rename Tab…", "Ctrl+Shift+I"), ("Add Tab to New Group", "Ctrl+Alt+G")]),
        ("Tabs", [("Pick another tab", "Ctrl+Click"), ("Pick the tabs between", "Shift+Click"), ("Collapse or expand a group", "Click its chip"),
                  ("Move a group", "Drag its chip")]),
        ("Commands", [("Previous Command or Prompt", "Ctrl+Up"), ("Next Command or Prompt", "Ctrl+Down"), ("Jump to Prompt…", "Ctrl+J"),
                      ("Copy Command (nothing selected)", "Ctrl+Shift+C"), ("Copy Command and Output", "Ctrl+Alt+C"), ("Run Command Again", "Ctrl+Alt+R"),
                      ("Redraw Terminal (a garbled screen)", "Ctrl+Shift+L")]),
        ("Edit", [("Copy (with something selected)", "Ctrl+C"), ("Stop the program (with nothing selected)", "Ctrl+C"), ("Cut (in the line being typed)", "Ctrl+X"),
                  ("Paste", "Ctrl+V"), ("Paste (also)", "Shift+Insert"), ("Undo (PowerShell and Claude Code)", "Ctrl+Z")]),
        ("Prompts", [("New Line (shells and Claude Code)", "Shift+Enter"), ("Paste an Image (Claude Code)", "Ctrl+V"), ("Jump to Prompt…", "Ctrl+J")]),
        ("Find and Git", [("Search in Project Folder…", "Ctrl+Shift+F"), ("Show Git Graph", "Ctrl+Shift+G"), ("Extensions", "Ctrl+Shift+X"), ("Show Git Changes", "Ctrl+Shift+S"),
                          ("Open a Link", "Ctrl+Click")]),
        ("Pages", [("Close the page with the keyboard", "Ctrl+W"), ("Back to the terminal", "Click it"),
                   ("Next sub-tab", "Alt+Right"), ("Previous sub-tab", "Alt+Left")]),
        ("View", [("Toggle File Sidebar", "Ctrl+B"), ("Next in Project", "Ctrl+`"), ("Previous in Project", "Ctrl+Shift+`"), ("Toggle Right Sidebar (split)", "Ctrl+Alt+B"), ("Pin Sidebar Folder", "Ctrl+Shift+B"), ("Scroll Back a Page", "Shift+PageUp"), ("Scroll Forward a Page", "Shift+PageDown")]),
        ("Window", [("Next Tab", "Ctrl+Tab"), ("Previous Tab", "Ctrl+Shift+Tab"), ("Go to Tab 1 to 9", "Ctrl+1"), ("Close Window", "Alt+F4")]),
    ]

    // MARK: - Command palette

    var isPaletteOpen: Bool { palette != nil }
    var paletteRows: [PaletteItem] { palette?.rows ?? [] }
    /// Enter in the palette, for tests.
    func pressPaletteEnterForTest() { _ = paletteKey(Win.VK_RETURN, ctrl: false) }
    var paletteSelection: PaletteItem? { palette?.selectedItem }
    var paletteQuery: String? { palette?.query }
    var paletteReplacement: String? { palette?.find == nil ? nil : palette?.replacement }
    var paletteFindOptions: SearchOptions? { palette?.find?.options }

    private var paletteLayout: PaletteLayout {
        PaletteLayout(windowWidth: Float(clientWidth), windowHeight: Float(clientHeight), scale: scale, rowCount: palette?.visibleRowCount ?? 0,
                      find: palette?.find != nil, replaceShown: palette?.find?.replaceShown == true)
    }

    private func drawPalette(on target: Canvas) {
        guard let palette else { return }
        PaletteView(canvas: target, model: palette, layout: paletteLayout, hoveredRow: hoveredPaletteRow, hoveredPart: hoveredPalettePart).draw()
    }

    /// Everything the app can do. On Windows this stands in for the Mac's menu bar, which is where its palette reads them.
    private func paletteItems() -> [PaletteItem] {
        var items = [
            PaletteItem(title: "New Tab", category: "Shell", shortcut: "Ctrl+T") { [weak self] in self?.newTab() },
            PaletteItem(title: "Change Default Shell\u{2026}", category: "Shell") { [weak self] in self?.showDefaultShellMenu() },
            PaletteItem(title: "Reopen Closed Tab", category: "Shell", shortcut: "Ctrl+Shift+T") { [weak self] in self?.reopenClosedTab() },
            PaletteItem(title: "Go to Folder…", category: "Shell", shortcut: "Ctrl+Shift+O") { [weak self] in self?.showGoToFolder() },
            PaletteItem(title: "Split Right", category: "Shell", shortcut: "Ctrl+Alt+D") { [weak self] in self?.splitRight() },
            PaletteItem(title: "Search in Project Folder…", category: "Find", shortcut: "Ctrl+Shift+F") { [weak self] in self?.showSearch() },
            PaletteItem(title: "Show Git Changes", category: "Git", shortcut: "Ctrl+Shift+S") { [weak self] in self?.showGitChanges() },
            PaletteItem(title: "Show Git Graph", category: "Git", shortcut: "Ctrl+Shift+G") { [weak self] in self?.showGitGraph() },
            PaletteItem(title: "Extensions", category: "View", shortcut: "Ctrl+Shift+X") { [weak self] in self?.showExtensions() },
            PaletteItem(title: "Switch Branch…", category: "Git") { [weak self] in self.map { $0.showBranches(for: $0.activePane) } },
            PaletteItem(title: isSplit ? "Move Tab to Other Split" : "Move Tab to New Split", category: "Shell", shortcut: "Ctrl+Shift+D") { [weak self] in
                self.map { $0.moveToOtherColumn($0.activePane) }
            },
            PaletteItem(title: "Close Tab", category: "Shell", shortcut: "Ctrl+W") { [weak self] in self.map { $0.closeTab($0.activeIndex) } },
            PaletteItem(title: "Next Tab", category: "Window", shortcut: "Ctrl+Tab") { [weak self] in self?.stepTab(1) },
            PaletteItem(title: "Previous Tab", category: "Window", shortcut: "Ctrl+Shift+Tab") { [weak self] in
                self?.stepTab(-1)
            },
            PaletteItem(title: "Paste", category: "Edit", shortcut: "Ctrl+V") { [weak self] in self?.activePane.paste() },
            PaletteItem(title: "Rename Tab…", category: "Shell", shortcut: "Ctrl+Shift+I") { [weak self] in self.map { $0.beginNaming(.tab($0.activePane.id), text: $0.activePane.customTitle ?? "") } },
            PaletteItem(title: "New Tab in Group", category: "Shell", shortcut: "Ctrl+Alt+T") { [weak self] in self?.newTabInGroup() },
            PaletteItem(title: "Add Tab to New Group", category: "Shell", shortcut: "Ctrl+Alt+G") { [weak self] in self.map { $0.addToNewGroup([$0.activePane]) } },
            PaletteItem(title: "Remove Tab from Group", category: "Shell") { [weak self] in self.map { $0.removeFromGroup([$0.activePane]) } },
            PaletteItem(title: "Toggle File Sidebar", category: "View", shortcut: "Ctrl+B") { [weak self] in self.map { $0.toggleSidebar($0.left) } },
            PaletteItem(title: left.mode == .agents ? "Show Files in Sidebar" : "Show Agents in Sidebar", category: "View") { [weak self] in
                self.map { $0.setSidebarMode($0.left.mode == .agents && $0.left.isVisible ? .files : .agents) }
            },
            PaletteItem(title: "Next in Project", category: "View", shortcut: "Ctrl+`") { [weak self] in self?.stepInProject(1) },
            PaletteItem(title: "Previous in Project", category: "View", shortcut: "Ctrl+Shift+`") { [weak self] in self?.stepInProject(-1) },
            PaletteItem(title: "Pin Sidebar Folder", category: "View", shortcut: "Ctrl+Shift+B") { [weak self] in self.map { $0.togglePin($0.left) } },
            PaletteItem(title: "Show Hidden Files", category: "View") { [weak self] in self.map { $0.toggleHidden($0.left) } },
            PaletteItem(title: "Collapse All Folders", category: "View") { [weak self] in
                self?.left.tree.collapseAll()
                self?.right.tree.collapseAll()
                self?.invalidate()
            },
            PaletteItem(title: "Jump to Prompt…", category: "Commands", shortcut: "Ctrl+J") { [weak self] in self?.showSentPrompts() },
            PaletteItem(title: "Previous Command or Prompt", category: "Commands", shortcut: "Ctrl+Up") { [weak self] in self?.activePane.selectPreviousStop() },
            PaletteItem(title: "Next Command or Prompt", category: "Commands", shortcut: "Ctrl+Down") { [weak self] in self?.activePane.selectNextStop() },
            PaletteItem(title: "Copy Command", category: "Commands", shortcut: "Ctrl+Shift+C") { [weak self] in self?.activePane.copyStopCommand() },
            PaletteItem(title: "Copy Command and Output", category: "Commands", shortcut: "Ctrl+Alt+C") { [weak self] in self?.activePane.copyStopWithOutput() },
            PaletteItem(title: "Run Command Again", category: "Commands", shortcut: "Ctrl+Alt+R") { [weak self] in self?.activePane.rerunStop() },
            PaletteItem(title: "Clear Buffer", category: "Commands", shortcut: "Ctrl+Shift+K") { [weak self] in
                guard let self, !self.panes.isEmpty else { return }
                if !self.activePane.clearBuffer() { self.fileProblem() }
            },
            PaletteItem(title: "Redraw Terminal", category: "Commands", shortcut: "Ctrl+Shift+L") { [weak self] in self?.redrawTerminal() },
            PaletteItem(title: "Command History\u{2026}", category: "Commands", shortcut: "Ctrl+Shift+H") { [weak self] in self?.showCommandHistory() },
            PaletteItem(title: "Send to Chat\u{2026}", category: "Commands", shortcut: "Ctrl+Alt+S") { [weak self] in self?.showSendToChat() },
            { () -> PaletteItem in
                var item = PaletteItem(title: "Claude Code: Switch Between Chat and Terminal", category: "Two views of the Claude Code session in the focused tab") { [weak self] in
                    self?.switchChatView()
                }
                item.keywords = "chat terminal view conversation claude toggle"
                return item
            }(),
            PaletteItem(title: "Collapse / Expand Output", category: "Commands", shortcut: "Ctrl+Shift+E") { [weak self] in
                guard let self, !self.panes.isEmpty else { return }
                if !self.activePane.toggleCollapse() { self.fileProblem() }
            },
            PaletteItem(title: "Collapse All Outputs", category: "Commands") { [weak self] in self?.activePane.setAllCollapsed(true) },
            PaletteItem(title: "Expand All Outputs", category: "Commands") { [weak self] in self?.activePane.setAllCollapsed(false) },
            PaletteItem(title: "Save Command as Snippet\u{2026}", category: "Commands") { [weak self] in self?.saveCommandAsSnippet() },
            PaletteItem(title: "Edit Snippets", category: "Snippets") { [weak self] in
                guard let self, !self.panes.isEmpty else { return }
                SnippetStore.shared.load()
                self.showFile(SnippetStore.shared.fileURL.path, in: self.activePane)
            },
            PaletteItem(title: "Refresh Tab", category: "View") { [weak self] in self?.activePane.refreshDisplay() },
            PaletteItem(title: "Follow This Shell's Folder (ssh, after sudo)", category: "Shell") { [weak self] in
                if self?.activePane.followShellFolder() != true { _ = MessageBeep(UINT(0x30)) }
            },
            PaletteItem(title: KeepAwake.secondsLeft.map { "Stop Keeping Awake (\(KeepAwake.shortDuration($0)) left)" }
                            ?? "Keep Awake (\(KeepAwake.shortDuration(AppSettings.shared.keepAwakeSeconds)))",
                        category: "Solanum", shortcut: "Ctrl+Shift+A") { KeepAwake.toggle() },
            PaletteItem(title: "Bigger Text", category: "View", shortcut: "Ctrl+=") { [weak self] in self?.adjustTextSize(1) },
            PaletteItem(title: "Smaller Text", category: "View", shortcut: "Ctrl+-") { [weak self] in self?.adjustTextSize(-1) },
            PaletteItem(title: "Default Text Size", category: "View", shortcut: "Ctrl+0") { [weak self] in self?.adjustTextSize(0) },
            PaletteItem(title: fullScreenRestore == nil ? "Enter Full Screen" : "Exit Full Screen", category: "Window", shortcut: "F11") { [weak self] in
                self?.toggleFullScreen()
            },
            PaletteItem(title: "Scroll to Top", category: "View") { [weak self] in self?.activePane.scrollToTop() },
            PaletteItem(title: "Scroll to Bottom", category: "View") { [weak self] in self?.activePane.scrollToBottom() },
            PaletteItem(title: "Settings…", category: "Solanum", shortcut: "Ctrl+,") { SettingsWindow.shared.show() },
            PaletteItem(title: "Open Config File", category: "Solanum") {
                guard let url = AppSettings.fileURL else { return }
                _ = wide(url.path).withUnsafeBufferPointer { ShellExecuteW(nil, nil, $0.baseAddress, nil, nil, 1) }
            },
            PaletteItem(title: "Reload Config", category: "Solanum") { AppSettings.shared.reloadIfChanged() },
            PaletteItem(title: "Restart Solanum", category: "Solanum", shortcut: "Ctrl+Shift+R") { [weak self] in self?.confirmRestart(fresh: false) },
            PaletteItem(title: "Restart Fresh", category: "Solanum", shortcut: "Ctrl+Alt+Shift+R") { [weak self] in self?.confirmRestart(fresh: true) },
            Diagnostics.enabled
                ? PaletteItem(title: "Turn Off Diagnostics", category: Diagnostics.until.map { "on until \(DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short))" } ?? "Solanum") { Diagnostics.turnOn(hours: 0) }
                : PaletteItem(title: "Turn On Diagnostics for a Day", category: "a log for chasing a problem") { Diagnostics.turnOn(hours: 24) },
            PaletteItem(title: "Show Diagnostics Logs", category: "Solanum") {
                try? FileManager.default.createDirectory(atPath: Diagnostics.folder, withIntermediateDirectories: true)
                _ = wide(Diagnostics.folder).withUnsafeBufferPointer { ShellExecuteW(nil, nil, $0.baseAddress, nil, nil, 1) }
            },
                        PaletteItem(title: "Minimize", category: "Window") { [weak self] in self?.pressCaptionButton(.minimize) },
            PaletteItem(title: IsZoomed(hwnd) ? "Restore" : "Maximize", category: "Window") { [weak self] in self?.pressCaptionButton(.maximize) },
            PaletteItem(title: "Close Window", category: "Window", shortcut: "Alt+F4") { [weak self] in self?.pressCaptionButton(.close) },
        ]
        items += Projects.paletteItems(for: self)
        items += ProjectReview.paletteItems(for: self)
        if isSplit {
            items.append(PaletteItem(title: "Close Split", category: "Shell", shortcut: "Ctrl+Alt+W") { [weak self] in self?.closeSplit() })
            items.append(PaletteItem(title: "Focus Other Split", category: "Window") { [weak self] in self?.focusOtherColumn() })
            items.append(PaletteItem(title: "Toggle Right Sidebar", category: "View", shortcut: "Ctrl+Alt+B") { [weak self] in self.map { $0.toggleSidebar($0.right) } })
        }
        // Snippets: each put at the prompt to edit, or with Ctrl+Enter run.
        SnippetStore.shared.load()
        for snippet in SnippetStore.shared.snippets {
            var item = PaletteItem(title: snippet.name, category: "Snippets") { [weak self] in self?.putCommand(snippet.command, run: false) }
            item.alternate = { [weak self] in self?.putCommand(snippet.command, run: true) }
            items.append(item)
        }
        // Each shell here: a new tab with it, or this tab started again in it.
        let current = panes.isEmpty ? nil : activePane.shell
        for shell in Shells.available {
            items.append(PaletteItem(title: "New Tab: \(shell.name)", category: "Shell") { [weak self] in self?.newTab(shell: shell) })
        }
        for shell in Shells.available where shell != current {
            items.append(PaletteItem(title: "Switch Tab to \(shell.name)", category: "Shell") { [weak self] in
                guard let self, !self.panes.isEmpty else { return }
                self.switchShell(of: self.activePane, to: shell)
            })
        }
        for spec in AppSettings.shared.allThemes {
            items.append(PaletteItem(title: "Theme: \(spec.name)", category: "Appearance") { [weak self] in self?.useTheme(spec.name) })
        }
        for (i, pane) in panes.enumerated() {
            items.append(PaletteItem(title: "Go to Tab: \(pane.tabTitle)", category: "Tabs", shortcut: i < 9 ? "Ctrl+\(i + 1)" : "") { [weak self] in self?.selectTab(i) })
        }
        items.append(PaletteItem(title: "Check for Updates\u{2026}", category: "Solanum") { Updater.shared.check(manual: true) })
        // Every setting, as on the Mac: by its title, page and section, or words in what it says of itself (and its
        // config key); Enter opens Settings there. Only once something's typed.
        for s in SettingsWindow.shared.searchEntries() {
            var item = PaletteItem(title: s.title, category: s.path) { SettingsWindow.shared.reveal(s) }
            item.keywords = s.keywords
            item.searchOnly = true
            items.append(item)
        }
        items += webPagesPaletteItems()
        return items
    }

    func togglePalette() {
        if palette != nil {
            closePalette()
        } else {
            palette = PaletteModel(items: paletteItems(), recents: paletteRecents)
            activePane.setFocused(false)
            invalidate()
        }
    }

    private func closePalette() {
        palette = nil
        paletteIsHistory = false
        hoveredPaletteRow = nil
        activePane.setFocused(isFocused)
        invalidate()
    }

    private func runPalette(_ item: PaletteItem? = nil) {
        guard let palette, let item = item ?? palette.selectedItem else { return }
        if !palette.isLive {
            palette.noteRun(item)
            paletteRecents = palette.recents
            Self.savePaletteRecents(paletteRecents)
        }
        closePalette()
        item.run()
    }

    private func paletteTyped(_ unit: UInt16) {
        guard let palette, unit >= 0x20, unit != 0x7F else { return }
        // Surrogate pairs come in two messages, and the first can't be shown alone.
        if UTF16.isLeadSurrogate(unit) {
            palettePendingSurrogate = unit
            return
        }
        var units = [unit]
        if let lead = palettePendingSurrogate, UTF16.isTrailSurrogate(unit) { units = [lead, unit] }
        palettePendingSurrogate = nil
        palette.insert(String(decoding: units, as: UTF16.self))
        invalidate()
    }

    /// A key while the palette is open. Everything stays with it, so nothing typed lands in the shell behind.
    private func paletteKey(_ key: Int32, ctrl: Bool, shift: Bool = false, alt: Bool = false) -> Bool {
        guard let palette else { return false }
        if let find = palette.find {
            // Search in Project Folder's find bar, VS Code's keys: Alt+C, Alt+W, Alt+R for its toggles, Ctrl+Shift+H for
            // the replace field, Ctrl+Shift+Enter (or Enter in that field) to replace all; Ctrl+Enter and Alt+Enter on a
            // result replace in its file and on its line; Tab goes between the fields.
            var used = true
            switch key {
            case 0x43 where alt && !ctrl: palette.toggleOption(\.matchCase)
            case 0x57 where alt && !ctrl: palette.toggleOption(\.wholeWord)
            case 0x52 where alt && !ctrl: palette.toggleOption(\.regex)
            case 0x48 where ctrl && shift: palette.toggleReplace()
            case Win.VK_RETURN where find.replaceShown && ctrl && shift: find.onReplaceAll?(palette.replacement)
            case Win.VK_RETURN where find.replaceShown && palette.editingReplace && !ctrl && !alt: find.onReplaceAll?(palette.replacement)
            case Win.VK_RETURN where find.replaceShown && ctrl: palette.selectedItem?.alternate?()
            case Win.VK_RETURN where find.replaceShown && alt: palette.selectedItem?.optionAlternate?()
            case Win.VK_TAB where find.replaceShown: palette.switchField()
            default: used = false
            }
            if used {
                invalidate()
                return true
            }
        }
        switch key {
        case Win.VK_ESCAPE: closePalette()
        case Win.VK_RETURN:
            // Ctrl+Enter: Go to Folder's new tab.
            if ctrl, let alternate = palette.selectedItem?.alternate {
                closePalette()
                alternate()
                return true
            }
            runPalette()
        case Win.VK_TAB:
            if let completion = palette.selectedItem?.completion { palette.setQuery(completion) }
        case Win.VK_UP: palette.moveSelection(by: -1)
        case Win.VK_DOWN: palette.moveSelection(by: 1)
        case Win.VK_PRIOR: palette.moveSelection(by: -PaletteModel.maxRows)
        case Win.VK_NEXT: palette.moveSelection(by: PaletteModel.maxRows)
        // Shift selects as the caret goes; Ctrl goes a word at a time.
        case Win.VK_LEFT where ctrl: palette.moveCaret(to: palette.wordBoundary(from: palette.caret, forward: false), extend: shift)
        case Win.VK_RIGHT where ctrl: palette.moveCaret(to: palette.wordBoundary(from: palette.caret, forward: true), extend: shift)
        case Win.VK_LEFT: palette.moveCaret(by: -1, extend: shift)
        case Win.VK_RIGHT: palette.moveCaret(by: 1, extend: shift)
        case Win.VK_HOME: palette.moveCaret(to: 0, extend: shift)
        case Win.VK_END: palette.moveCaret(to: palette.fieldText.count, extend: shift)
        case 0x41 where ctrl: palette.selectAll()
        case 0x43 where ctrl: paletteCopy(cut: false)
        case 0x58 where ctrl: paletteCopy(cut: true)
        // In a path, Ctrl+Backspace clears the field for typing one afresh, as ⌘⌫ does on the Mac.
        case Win.VK_BACK where ctrl && palette.isLive: palette.deleteToStart()
        case Win.VK_BACK: palette.deleteBackward(word: ctrl)
        case Win.VK_DELETE: palette.deleteForward(word: ctrl)
        case 0x56 where ctrl:
            if let text = activePane.clipboardText() { palette.insert(text) }
        // Undo and redo in the field, as any text field's.
        case 0x5A where ctrl && !shift: palette.undo()
        case 0x59 where ctrl, 0x5A where ctrl && shift: palette.redo()
        case Win.VK_F4: return false
        default:
            // Characters come through as WM_CHAR. With Ctrl they'd be control codes, which have no place in the field.
            if ctrl { return true }
            return false
        }
        invalidate()
        return true
    }

    /// Copies what's selected in the palette's field; `cut` takes it out too.
    private func paletteCopy(cut: Bool) {
        guard let palette, let text = palette.selectedText else { return }
        activePane.setClipboard(text)
        if cut { palette.deleteSelection() }
        invalidate()
    }

    /// Whether a drag in the palette's field is selecting text.
    private var paletteSelecting = false

    /// The character in the palette's field nearest a point: where a click puts the caret.
    private func paletteIndex(atX x: Float) -> Int {
        guard let palette else { return 0 }
        let f = palette.find?.replaceShown == true && palette.editingReplace ? paletteLayout.replaceField : paletteLayout.field
        let pixels = PaletteView.fieldPixels(palette, scale: scale), chars = Array(palette.fieldText)
        func width(_ n: Int) -> Float {
            let units = Array(String(chars[..<n]).utf16)
            return sol_canvas_measure_label(canvas.raw, units, Int32(units.count), pixels, 0)
        }
        // The text slides left with a long query, as PaletteView draws it.
        let shift = max(width(palette.caret) - f.width + 4 * scale, 0).rounded()
        let target = x - f.x + shift
        var best = 0, bestDistance = Float.greatestFiniteMagnitude
        for n in 0...chars.count {
            let d = abs(width(n) - target)
            if d < bestDistance { best = n; bestDistance = d }
        }
        return best
    }

    /// Right-click in the field: Cut, Copy, Paste, Delete and Select All, as Windows' fields have.
    private func paletteFieldMenu(x: Float, y: Float) {
        guard let palette else { return }
        let has = palette.selection != nil
        openMenu([
            MenuItem(title: "Cut", isEnabled: has, shortcut: "Ctrl+X") { [weak self] in self?.paletteCopy(cut: true) },
            MenuItem(title: "Copy", isEnabled: has, shortcut: "Ctrl+C") { [weak self] in self?.paletteCopy(cut: false) },
            MenuItem(title: "Paste", isEnabled: activePane.clipboardText() != nil, shortcut: "Ctrl+V") { [weak self] in
                guard let self, let text = self.activePane.clipboardText() else { return }
                self.palette?.insert(text)
                self.invalidate()
            },
            MenuItem(title: "Delete", isEnabled: has, shortcut: "Del") { [weak self] in self?.palette?.deleteSelection(); self?.invalidate() },
            .separator,
            MenuItem(title: "Select All", isEnabled: !palette.fieldText.isEmpty, shortcut: "Ctrl+A") { [weak self] in self?.palette?.selectAll(); self?.invalidate() },
        ], x: x, y: y, above: false)
    }

    private func paletteMouse(_ message: UINT, x: Float, y: Float) {
        guard let palette else { return }
        let l = paletteLayout
        // Search in Project Folder's find bar: the chevron, the toggles, Replace All, and a click into the other field.
        if let find = palette.find, message == Win.WM_LBUTTONDOWN {
            var used = true
            if l.icon.contains(x, y) { palette.toggleReplace() }
            else if l.toggle(0).contains(x, y) { palette.toggleOption(\.matchCase) }
            else if l.toggle(1).contains(x, y) { palette.toggleOption(\.wholeWord) }
            else if l.toggle(2).contains(x, y) { palette.toggleOption(\.regex) }
            else if find.replaceShown, l.replaceAllButton.contains(x, y) { find.onReplaceAll?(palette.replacement) }
            else if find.replaceShown, l.replaceField.contains(x, y) != palette.editingReplace,
                    l.replaceField.contains(x, y) || l.field.contains(x, y) { palette.switchField(); used = false }
            else { used = false }
            if used {
                invalidate()
                return
            }
        }
        let row = l.visibleRow(atX: x, y: y).map { $0 + palette.scrollTop }
        // In the field: click to place the caret, drag or Shift+click to select, double-click for a word.
        let typed = palette.find?.replaceShown == true && palette.editingReplace ? l.replaceField : l.field
        let inField = UIRect(x: typed.x - 4 * scale, y: typed.y, width: typed.width + 8 * scale, height: typed.height).contains(x, y)
        switch message {
        case Win.WM_LBUTTONDOWN where inField:
            palette.moveCaret(to: paletteIndex(atX: x), extend: isDown(Win.VK_SHIFT))
            paletteSelecting = true
            SetCapture(hwnd)
            invalidate()
            return
        case Win.WM_LBUTTONDBLCLK where inField:
            palette.selectWord(at: max(paletteIndex(atX: x) - (paletteIndex(atX: x) == palette.fieldText.count ? 1 : 0), 0))
            paletteSelecting = false
            invalidate()
            return
        case Win.WM_MOUSEMOVE where paletteSelecting:
            palette.moveCaret(to: paletteIndex(atX: x), extend: true)
            invalidate()
            return
        case Win.WM_LBUTTONUP where paletteSelecting:
            paletteSelecting = false
            ReleaseCapture()
            return
        case Win.WM_RBUTTONDOWN where inField:
            return
        case Win.WM_RBUTTONUP where inField:
            paletteFieldMenu(x: x, y: y)
            return
        default:
            break
        }
        switch message {
        case Win.WM_MOUSEMOVE:
            let visible = l.visibleRow(atX: x, y: y), part = paletteFindPart(atX: x, y: y)
            if visible != hoveredPaletteRow || part != hoveredPalettePart {
                hoveredPaletteRow = visible
                hoveredPalettePart = part
                invalidate()
            }
        case Win.WM_LBUTTONDOWN, Win.WM_RBUTTONDOWN:
            // Outside it dismisses, as on the Mac.
            if !l.panel.contains(x, y) { closePalette() }
        case Win.WM_LBUTTONUP:
            if let row, palette.rows.indices.contains(row), !palette.rows[row].isHeader { runPalette(palette.rows[row]) }
        default: break
        }
    }

    // Kept between launches, as on the Mac. Tests leave a person's list alone.
    private static var paletteRecentsFile: URL? {
        guard !CommandLine.arguments.contains("--window-test"), let appData = ProcessInfo.processInfo.environment["APPDATA"] else { return nil }
        return URL(fileURLWithPath: appData).appendingPathComponent("Solanum").appendingPathComponent("palette-recents.txt")
    }

    private static func loadPaletteRecents() -> [String] {
        guard let file = paletteRecentsFile, let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    private static func savePaletteRecents(_ recents: [String]) {
        guard let file = paletteRecentsFile else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? recents.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    // MARK: - Keyboard

    private func isDown(_ key: Int32) -> Bool { GetKeyState(key) < 0 }

    /// The window's own keys, ahead of the pane's.
    private func keyDown(_ key: Int32) -> Bool {
        keyDown(key, shift: isDown(Win.VK_SHIFT), ctrl: isDown(Win.VK_CONTROL), alt: isDown(Win.VK_MENU))
    }

    func keyDown(_ key: Int32, shift: Bool, ctrl: Bool, alt: Bool) -> Bool {
        // Any key holds the carets steady for a moment, as in any editor.
        if ![Win.VK_SHIFT, Win.VK_CONTROL, Win.VK_MENU].contains(key) { restartBlink() }
        if dialog != nil { return dialogKey(key) }
        if menu != nil { return menuKey(key) }
        if let sheet { return sheet.key(key, shift: shift, ctrl: ctrl, alt: alt) }
        if agentsPill.expanded, palette == nil {
            if agentsPill.key(key) { return true }
            if ![Win.VK_SHIFT, Win.VK_CONTROL, Win.VK_MENU].contains(key) { agentsPill.collapse() }
        }
        if promptPanel.expanded, palette == nil {
            if promptPanel.key(key, ctrl: ctrl, copy: { [weak self] text in self?.activePane.setClipboard(text) }) { return true }
            // A review comment being written: what's typed is its (as WM_CHAR).
            if promptPanel.takesCharacters { return false }
            // Typing anything else goes to the terminal, and the panel folds.
            if ![Win.VK_SHIFT, Win.VK_CONTROL, Win.VK_MENU].contains(key) { promptPanel.collapse() }
        }
        if notices.hasFocusedField {
            let used = notices.key(key, ctrl: ctrl)
            invalidate()
            if used { return true }
        }
        if !panes.isEmpty, activePane.hasQuestion { return activePane.questionKey(key, ctrl: ctrl) }
        if naming != nil { return namingKey(key, shift: shift, ctrl: ctrl) }
        // Find's toggles, as VS Code's (Alt+C case, Alt+W whole words, Alt+R regular expressions), in whichever bar is open
        // where the keyboard is: the terminal's, or the Markdown preview's (the file editor's is below).
        // Alt+← and Alt+→: the tab's previous and next sub-tab, round from either end. With fewer than two, they're the
        // program's (some take Alt+arrows to jump a word).
        if alt && !ctrl && !shift && (key == Win.VK_LEFT || key == Win.VK_RIGHT) && palette == nil && naming == nil
            && editingSidebar == nil && !panes.isEmpty && activePane.editors.count >= 2 {
            let pane = activePane, count = pane.editors.count
            pane.activeEditor = (pane.activeEditor + (key == Win.VK_RIGHT ? 1 : -1) + count) % count
            revealActiveSubTab(pane)
            invalidate()
            return true
        }
        if alt && !ctrl && !shift && palette == nil && !panes.isEmpty && editingSidebar == nil {
            if let preview = activePane.focusedPanel as? MarkdownPreviewPanel, preview.findAltKey(key) { return true }
            if !activePane.editorFocused, activePane.findAltKey(key) { return true }
        }
        // The terminal's find bar, while it has the keyboard; the app's own Ctrl keys still work.
        if palette == nil, editingSidebar == nil, !panes.isEmpty, activePane.findFocused, !activePane.editorFocused,
           let used = activePane.findKey(key, shift: shift, ctrl: ctrl) { return used }
        // Ctrl+F, as the Mac's ⌘F: find in the file that has the keyboard, else in the terminal. From a sidebar, in the
        // file it's showing, if there is one.
        if ctrl && !alt && !shift && key == 0x46 && palette == nil && !panes.isEmpty && editingSidebar == nil {
            if let file = activePane.focusedPanel as? FileEditorPanel {
                file.showFind(replace: false)
            } else if let preview = activePane.focusedPanel as? MarkdownPreviewPanel {
                preview.showFind()
            } else if focusedSidebar != nil, activePane.panel is FileEditorPanel || activePane.panel is MarkdownPreviewPanel {
                left.isFocused = false
                right.isFocused = false
                setEditorFocus(true, in: activePane)
                if let file = activePane.panel as? FileEditorPanel { file.showFind(replace: false) }
                if let preview = activePane.panel as? MarkdownPreviewPanel { preview.showFind() }
            } else if activePane.focusedPanel == nil {
                focusTerminal()
                activePane.showFind()
            } else {
                return true
            }
            invalidate()
            return true
        }
        if editingSidebar != nil { return sidebarEditKey(key, shift: shift, ctrl: ctrl) }
        // Ctrl+Alt+T and Ctrl+Alt+G, as the Mac's Command-Option-T and G: a new tab in this group, and a new group.
        if ctrl && alt && !shift && key == 0x54 { newTabInGroup(); return true }
        if ctrl && alt && !shift && key == 0x47 { addToNewGroup(pickedPanes.isEmpty ? [activePane] : pickedPanes); return true }
        if ctrl && shift && !alt && key == 0x49 { beginNaming(.tab(activePane.id), text: activePane.customTitle ?? ""); return true }
        if ctrl && !shift && !alt && key == 0xBC {
            SettingsWindow.shared.show()
            return true
        }
        if ctrl && shift && !alt && key == 0x50 {
            togglePalette()
            return true
        }
        if ctrl && shift && !alt && key == 0x4F {
            if palette?.isLive == true { closePalette() } else { showGoToFolder() }
            return true
        }
        // Text size, as Windows Terminal and the Mac's Command-plus, minus and zero: Ctrl+=, Ctrl+- and Ctrl+0.
        if ctrl && !alt && palette == nil && (key == 0xBB || key == 0x6B) { adjustTextSize(1); return true }
        if ctrl && !alt && palette == nil && (key == 0xBD || key == 0x6D) { adjustTextSize(-1); return true }
        if ctrl && !alt && !shift && palette == nil && (key == 0x30 || key == 0x60) { adjustTextSize(0); return true }
        // F11: full screen, as Windows' own apps have it (the Mac's Control-Command-F).
        if key == 0x7A && !ctrl && !alt && !shift { toggleFullScreen(); return true }
        // Collapse / Expand Output: Ctrl+Shift+E, as the Mac's Shift-Command-E.
        if ctrl && shift && !alt && key == 0x45 && palette == nil && !panes.isEmpty && !activePane.editorFocused {
            if !activePane.toggleCollapse() { fileProblem() }
            invalidate()
            return true
        }
        // Send to Chat: Ctrl+Alt+S, as the Mac's Option-Command-S.
        if ctrl && alt && !shift && key == 0x53 && palette == nil && !panes.isEmpty {
            showSendToChat()
            return true
        }
        // Keep Awake: Ctrl+Shift+A, as the Mac's Shift-Command-A; again ends it.
        if ctrl && shift && !alt && key == 0x41 && palette == nil {
            KeepAwake.toggle()
            return true
        }
        // Clear Buffer (Ctrl+Shift+K, the Mac's Command-K) and Command History (Ctrl+Shift+H, its Control-H): programs keep
        // Ctrl+K and Ctrl+H themselves.
        if ctrl && shift && !alt && key == 0x4B && palette == nil && !panes.isEmpty {
            if !activePane.clearBuffer() { fileProblem() }
            invalidate()
            return true
        }
        // Redraw Terminal: the program repaints its screen, as after a resize.
        if ctrl && shift && !alt && key == 0x4C && palette == nil && !panes.isEmpty {
            redrawTerminal()
            return true
        }
        // In Search in Project Folder, Ctrl+Shift+H is VS Code's Replace (the palette's own), not Command History.
        if ctrl && shift && !alt && key == 0x48 && !panes.isEmpty && palette?.find == nil {
            if palette?.isLive == false && paletteIsHistory { closePalette() } else { showCommandHistory() }
            return true
        }
        // Search in Project Folder, as the Mac's Shift-Command-F.
        if ctrl && shift && !alt && key == 0x46 {
            if palette?.isLive == true { closePalette() } else { showSearch() }
            return true
        }
        // Restart, and Restart Fresh, as the Mac's Shift-Command-R and Option-Shift-Command-R.
        if ctrl && shift && key == 0x52 {
            confirmRestart(fresh: alt)
            return true
        }
        // Jump to Prompt: Ctrl+J, as the Mac's Command-J (Shift+Enter makes the new line Ctrl+J used to), and Ctrl+Shift+J
        // as before.
        if ctrl && !alt && key == 0x4A {
            if palette?.isLive == true { closePalette() } else { showSentPrompts() }
            return true
        }
        // Git Graph and Git Changes, as the Mac's Control-Command-G and S; again with the page in front closes it.
        // Programs keep Ctrl+G and Ctrl+S: a terminal sends Ctrl+Shift+S as Ctrl+S, which only the app can tell apart.
        if ctrl && shift && !alt && (key == 0x47 || key == 0x53) {
            let graph = key == 0x47
            if activePane.editorFocused, let panel = activePane.panel, graph ? panel is GitGraphPanel : panel is GitChangesPanel {
                closeEditor(panel, in: activePane)
            } else if graph {
                showGitGraph()
            } else {
                showGitChanges()
            }
            return true
        }
        // Extensions, as the Mac's Shift-Command-X; again with the page in front closes it. With text selected in the
        // terminal it's still Cut.
        if ctrl && shift && !alt && key == 0x58 && palette == nil && !(activePane.hasSelection && !activePane.editorFocused) {
            if activePane.editorFocused, let panel = activePane.panel, panel is ExtensionsPanel { closeEditor(panel, in: activePane) } else { showExtensions() }
            return true
        }
        if palette != nil { return paletteKey(key, ctrl: ctrl, shift: shift, alt: alt) }
        // Ctrl+` (Ctrl+Shift+` back): through the project the tab you're in belongs to, its Lead then each worker in turn,
        // as the Mac's ⌃` (VK_OEM_3: the key left of 1 on a US keyboard). Outside a project it beeps.
        if ctrl && !alt && key == 0xC0 {
            stepInProject(shift ? -1 : 1)
            return true
        }
        // Ctrl+B and Ctrl+Alt+B show and hide the sidebars, and Ctrl+Shift+B pins the left one to its folder.
        if ctrl && key == 0x42 {
            if alt {
                if isSplit { toggleSidebar(right) }
            } else if shift {
                togglePin(left)
            } else {
                toggleSidebar(left)
            }
            return true
        }
        // Splits, as the Mac's ⌘D, ⇧⌘D and ⌃⌘W: Ctrl+D itself stays the shell's (end of input).
        if ctrl && alt && !shift && key == 0x44 { splitRight(); return true }
        if ctrl && shift && !alt && key == 0x44 { moveToOtherColumn(activePane); return true }
        if ctrl && alt && !shift && key == 0x57 { closeSplit(); return true }
        if let sidebar = focusedSidebar, sidebarKey(key, sidebar, shift: shift, ctrl: ctrl, alt: alt) { return true }
        // Windows' Ctrl stands in for the Mac's Command, and Shift is Shift: keys the app claims are the app's, whatever's
        // running (see WINDOWS.md).
        if ctrl && !alt {
            switch key {
            case 0x54:
                if shift { reopenClosedTab() } else { newTab() }
                return true
            case 0x57:
                // As the Mac's Command-W: the page with the keyboard, or else the tab.
                if activePane.editorFocused, let panel = activePane.panel { closeEditor(panel, in: activePane) } else { closeTab(activeIndex) }
                return true
            default: break
            }
        }
        // Ctrl+1 to 9 pick a tab, with or without Shift. Shells and programs have no use for them.
        // In the column with the keyboard, while split.
        if ctrl && !alt && (0x31...0x39).contains(key) {
            selectTab(inColumn: Int(key) - 0x31)
            return true
        }
        // A column's only tab leaves Ctrl+Tab to the terminal.
        if ctrl && !alt && key == Win.VK_TAB && panes.filter({ $0.column == activePane.column }).count > 1 {
            stepTab(shift ? -1 : 1)
            return true
        }
        if let editor = activePane.focusedPanel as? FileEditorPanel, alt && !ctrl {
            if key == 0x5A && !shift { editor.toggleWrap(); return true }
            if key == 0x46 && shift { editor.beautify(); return true }
            // Find's toggles, as VS Code's: Alt+C case, Alt+W whole words, Alt+R regular expressions.
            if !shift && editor.findAltKey(key) { return true }
        }
        if let panel = activePane.focusedPanel {
            // Keys the app doesn't claim are the page's, while it has the keyboard.
            if !alt && panel.key(key, shift: shift, ctrl: ctrl) { restartBlink(); return true }
            return ctrl || alt
        }
        return activePane.keyDown(key, shift: shift, ctrl: ctrl, alt: alt)
    }

    /// Runs in the message loop, ahead of TranslateMessage. True if a key is dealt with, and shouldn't become a character.
    static func preprocess(_ message: inout MSG) -> Bool {
        // Alt, while a menu is open, swaps in its items' alternates. Kept from Windows, which would otherwise take a lone
        // Alt as going to the window's own menu.
        if [Win.WM_KEYDOWN, Win.WM_SYSKEYDOWN, Win.WM_KEYUP, Win.WM_SYSKEYUP].contains(message.message),
           Int32(truncatingIfNeeded: message.wParam) == Win.VK_MENU, let hwnd = message.hwnd, let window = windows[hwnd], window.menu != nil {
            window.menuAltChanged(message.message == Win.WM_KEYDOWN || message.message == Win.WM_SYSKEYDOWN)
            return true
        }
        guard message.message == Win.WM_KEYDOWN || message.message == Win.WM_SYSKEYDOWN,
              let hwnd = message.hwnd, let window = windows[hwnd], !window.panes.isEmpty else { return false }
        window.lastInput = Date()
        return window.keyDown(Int32(truncatingIfNeeded: message.wParam))
    }

    // MARK: - For tests

    func resizeWindow(toCols cols: Int, rows: Int) { sizeWindow(toCols: cols, rows: rows) }

    func close() { PostMessageW(hwnd, Win.WM_CLOSE, 0, 0) }

    /// For tests: the left sidebar's heading (the tab's name, which a click renames).
    var leftTitleForTesting: UIRect { sidebarLayout(left).title }

    /// Clicks a part of the tab bar, as the mouse would.
    /// How far the left sidebar can scroll sideways, how far it has, and a swipe across it.
    var leftMaxScrollX: Float { left.maxScrollX }
    var leftRootForTesting: String? { left.tree.root }
    /// The left sidebar shown and pinned to a folder (and, with nil, let go to follow the terminal again).
    func pinLeftForTest(_ folder: String?) {
        if folder != nil && !left.isVisible { toggleSidebar(left); leftShownForTest = true }
        left.pinned = folder
        if let folder { left.tree.setRoot(folder) } else { followTerminalFolder() }
        left.tree.refresh()
        // Shown only for this, it's hidden again after, as it was.
        if folder == nil && leftShownForTest { leftShownForTest = false; toggleSidebar(left) }
        invalidate()
    }
    private var leftShownForTest = false
    var leftScrollX: Float { left.scrollX }
    func swipeLeftSidebarForTest(by pixels: Float) {
        left.scrollSideways(by: pixels)
        invalidate()
    }

    /// Where the name being typed was drawn, and what's selected in it.
    var nameFieldRectForTesting: UIRect? { DrawnFields.named("name", on: canvas)?.rect }
    var nameSelectionForTesting: String? { naming?.field.selectedText }

    func click(_ rect: UIRect) {
        let position = LPARAM(Int(rect.x + rect.width / 2) & 0xFFFF) | (LPARAM(Int(rect.y + rect.height / 2) & 0xFFFF) << 16)
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDOWN, 1, position)
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, position)
    }

    /// Clicks a button on the active tab's "Lost connection" bar.
    func clickLostBar(_ button: TerminalPane.LostBarButton) {
        guard let l = activePane.lostBarLayout() else { return }
        click(button == .reconnect ? l.reconnect : l.close)
    }

    var currentLayout: WindowLayout { layout }
    var fontCellHeight: Float { canvas.metrics.cellHeight }

    var isDraggingTab: Bool { tabPress != nil }
    var groupNames: [String] { TabGroupOps.groups(in: panes).map(\.name) }
    var isNaming: Bool { naming != nil }
    var paneNameField: String? { naming?.field.text }
    var hoveredPart: WindowPart? { hovered }
    var leftShown: Float { left.shown }
    /// The pointer over a rectangle, handled before this returns, so a real pointer elsewhere can't get in first.
    /// Presses at one point, moves to another, and lets go there, for tests.
    func drag(fromX x0: Float, y y0: Float, toX x1: Float, y y1: Float) {
        func at(_ x: Float, _ y: Float) -> LPARAM { LPARAM(Int(x) & 0xFFFF) | (LPARAM(Int(y) & 0xFFFF) << 16) }
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDOWN, 1, at(x0, y0))
        _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, 1, at(x1, y1))
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, at(x1, y1))
    }
    /// Where the active tab's line between its files and terminal meets the left sidebar's edge, for tests.
    var leftJunctionForTesting: (x: Float, y: Float)? {
        guard let band = editorSplit(for: activePane).divider, layout.leftWidth > 0 else { return nil }
        return (layout.leftWidth, band.midY)
    }

    func hover(_ rect: UIRect) {
        let position = LPARAM(Int(rect.x + rect.width / 2) & 0xFFFF) | (LPARAM(Int(rect.y + rect.height / 2) & 0xFFFF) << 16)
        _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, 0, position)
    }
    func pickForTest(_ i: Int, range: Bool) { pick(i, range: range) }
    func chipRect(_ first: Int) -> UIRect? { layout.chip(first) }
    func rightClick(_ rect: UIRect) {
        let position = LPARAM(Int(rect.x + rect.width / 2) & 0xFFFF) | (LPARAM(Int(rect.y + rect.height / 2) & 0xFFFF) << 16)
        _ = SendMessageW(hwnd, Win.WM_RBUTTONDOWN, 2, position)
        _ = SendMessageW(hwnd, Win.WM_RBUTTONUP, 0, position)
    }
    func typeIntoWindow(_ text: String) { for unit in text.utf16 { PostMessageW(hwnd, Win.WM_CHAR, WPARAM(unit), 0) } }
    var leftTree: FileTree { left.tree }
    var rightTree: FileTree { right.tree }
    var activeGit: GitInfo? { activePane.git }
    var activeGitBusy: String? { activePane.shownGit.busy }
    var activePanel: ColumnPanel? { activePane.panel }
    func gitSpot(_ part: GitPart) -> UIRect? { chrome(on: canvas, layout: layout).gitSpots().first { $0.part == part }?.rect }
    func refreshGitForTest() { refreshGit(activePane, now: true) }
    /// For tests: the status bar's git part as drawn, and the repositories inside looked for again now.
    var activeGitBadge: GitBadge? { gitBadge(activePane) }
    func rescanReposForTest() {
        if let place = folderPlace(for: activePane) { RepoScanner.forget(place) }
        if let root = left.tree.root { RepoScanner.forget(GitPlace(dir: root, remote: nil)) }
        left.reposCheckedAt = .distantPast
        refreshSidebarRepos(left)
        refreshGit(activePane, now: true)
    }
    /// The left sidebar's repository badge on a folder of that name.
    func leftRepoBadge(named name: String) -> String? {
        guard let e = leftEntry(named: name) else { return nil }
        return left.repoBadge(e.path, expanded: left.tree.isExpanded(e.path))?.text
    }
    var splitColumnCounts: [Int] { isSplit ? [panes.filter { $0.column == 0 }.count, panes.filter { $0.column == 1 }.count] : [panes.count] }
    var focusedColumn: Int { activePane.column }
    var shownPaneIDs: [UInt] { visiblePanes.map(\.id) }
    func paneArea(_ pane: TerminalPane) -> UIRect { area(for: pane) }
    func toggleRightSidebarForTest() { toggleSidebar(right) }
    var rightIsVisible: Bool { rightIsShowing }
    var leftIsVisible: Bool { left.isVisible }
    var leftPinned: String? { left.pinned }
    var leftPicked: String? { left.picked }
    var leftFiles: FilesTabs { left.tabs }
    var leftTabsRect: UIRect { sidebarLayout(left).tabs }
    var leftListRect: UIRect { sidebarLayout(left).list }
    /// For tests: the folder path and the branch in the status bar (the left column's).
    var statusFolderForTest: String? { chrome(on: canvas, layout: layout).folder }
    var statusBranchForTest: String? { panes.isEmpty ? nil : leftActivePane.shownGit.info?.branch }
    /// For tests: the session as it would be saved, and a saved one brought back in this window.
    var sessionForTest: SavedSession { currentSession() }
    func restoreForTest(_ session: SavedSession) { restore(session) }
    var leftHasFocus: Bool { left.isFocused }
    var leftWidthNow: Float { layout.leftWidth }

    /// The rectangle of a row of the left sidebar, for clicking it.
    /// For tests: the left sidebar's row of that name, and git's change for it.
    func leftEntry(named name: String) -> FileEntry? { left.tree.rows.first { $0.entry.name == name }?.entry }
    func leftGitCode(named name: String) -> Character? {
        guard let e = leftEntry(named: name), left.gitRoot == left.tree.root else { return nil }
        return left.git?.code(for: e.path, isDirectory: e.isDirectory)
    }
    func refreshSidebarGitForTest() { left.tree.refresh(); refreshSidebarGit(left, now: true) }

    func leftRow(named name: String) -> UIRect? {
        guard let i = left.tree.rows.firstIndex(where: { $0.entry.name == name }) else { return nil }
        return sidebarLayout(left).row(i - left.tree.scrollTop)
    }

    func leftButton(_ button: SidebarButton) -> UIRect { sidebarLayout(left).button(button.rawValue) }
    /// Below the left sidebar's rows, where its menu is the folder's own.
    var leftListEmptySpot: UIRect {
        let l = sidebarLayout(left).list
        return UIRect(x: l.x + 20, y: l.maxY - 30, width: 4, height: 4)
    }
    var leftEditingText: String? { left.tree.editing?.field.text }

    /// Presses a row of the left sidebar and lets go over another's, as dragging it there would.
    func dragLeftRow(_ from: String, onto to: String) {
        guard let a = leftRow(named: from), let b = leftRow(named: to) else { return }
        func at(_ r: UIRect, _ dx: Float = 0) -> LPARAM { LPARAM(Int(r.x + 30 + dx) & 0xFFFF) | (LPARAM(Int(r.midY) & 0xFFFF) << 16) }
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDOWN, 1, at(a))
        _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, 1, at(a, 12))
        _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, 1, at(b))
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, at(b))
    }

    func doubleClick(_ rect: UIRect) {
        let position = LPARAM(Int(rect.x + rect.width / 2) & 0xFFFF) | (LPARAM(Int(rect.y + rect.height / 2) & 0xFFFF) << 16)
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDOWN, 1, position)
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, position)
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDBLCLK, 1, position)
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, position)
    }

    /// Drags the border of the left sidebar to a position.
    func dragLeftEdge(to x: Float) {
        let y = Int(layout.terminal.midY)
        func at(_ px: Int) -> LPARAM { LPARAM(px & 0xFFFF) | (LPARAM(y & 0xFFFF) << 16) }
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDOWN, 1, at(Int(layout.leftWidth)))
        _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, 1, at(Int(x)))
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, at(Int(x)))
    }

    /// Drags the band between the columns so its middle is at `x`.
    func dragColumnBand(to x: Float) {
        guard let band = layout.columnBand else { return }
        let y = Int(band.midY)
        func at(_ px: Int) -> LPARAM { LPARAM(px & 0xFFFF) | (LPARAM(y & 0xFFFF) << 16) }
        _ = SendMessageW(hwnd, Win.WM_LBUTTONDOWN, 1, at(Int(band.x + band.width / 2)))
        _ = SendMessageW(hwnd, Win.WM_MOUSEMOVE, 1, at(Int(x)))
        _ = SendMessageW(hwnd, Win.WM_LBUTTONUP, 0, at(Int(x)))
    }

    /// For tests: closes every page open in a tab, unsaved changes and all.
    func closeAllEditors(in pane: TerminalPane) {
        while !pane.editors.isEmpty { closeEditor(at: pane.editors.count - 1, in: pane, force: true) }
    }

    /// A sideways swipe over a spot, as a touchpad sends it.
    func swipe(at r: UIRect, delta: Int) {
        var point = POINT(x: LONG(r.x + r.width / 2), y: LONG(r.midY))
        ClientToScreen(hwnd, &point)
        PostMessageW(hwnd, Win.WM_MOUSEHWHEEL, WPARAM(UInt16(truncatingIfNeeded: delta)) << 16, LPARAM(Int(point.x) & 0xFFFF) | (LPARAM(Int(point.y) & 0xFFFF) << 16))
    }

    /// A sideways swipe over the tab bar, as a touchpad sends it.
    func swipeTabs(delta: Int) {
        var point = POINT(x: LONG(clientWidth / 2), y: LONG(layout.tabBarHeight / 2))
        ClientToScreen(hwnd, &point)
        let position = LPARAM(Int(point.x) & 0xFFFF) | (LPARAM(Int(point.y) & 0xFFFF) << 16)
        PostMessageW(hwnd, Win.WM_MOUSEHWHEEL, WPARAM(UInt16(truncatingIfNeeded: delta)) << 16, position)
    }

    // MARK: - The app

    static func runLoop() {
        var message = MSG()
        while GetMessageW(&message, nil, 0, 0) {
            if preprocess(&message) { continue }
            TranslateMessage(&message)
            DispatchMessageW(&message)
        }
    }

    static func prepare() -> Bool {
        sol_enable_dpi_awareness()
        return registerClass()
    }

    /// The app itself: one window with the default shell, until it's closed.
    static func runApp() -> Int32 {
        var failure = "Couldn't register the window class."
        var window: TerminalWindow?
        let settings = AppSettings.shared
        Diagnostics.refresh()
        if prepare() {
            window = TerminalWindow(commandLine: settings.shellCommandLine, cols: settings.windowColumns, rows: settings.windowRows,
                                    session: AppRestart.sessionToRestore(), failure: &failure)
        }
        // Watches main for updates, as on the Mac.
        if window != nil { Updater.shared.start() }
        guard window != nil else {
            _ = wide(failure).withUnsafeBufferPointer { text in
                wide("Solanum").withUnsafeBufferPointer { title in
                    MessageBoxW(nil, text.baseAddress, title.baseAddress, Win.MB_ICONERROR)
                }
            }
            return 1
        }
        runLoop()
        Diagnostics.quitting()
        return 0
    }
}
