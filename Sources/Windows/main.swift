import CCanvas
import Foundation
import WinSDK

// Solanum on Windows. build.ps1 links this twice: Solanum.exe, a windowed app with no console, and Solanum-test.exe, a
// console program that can print test results and that PowerShell waits for.
_ = SetConsoleOutputCP(65001)

// Started by ssh to ask for a password (see Askpass): ask the running Solanum, and print the answer for ssh.
if ProcessInfo.processInfo.environment["SOLANUM_ASKPASS"] == "1" {
    exit(Askpass.runHelper(prompt: CommandLine.arguments.dropFirst().joined(separator: " ")))
}

// Claude Code's MCP server for Solanum's projects: each tool call relayed to the running Solanum (ProjectsRelay).
if let flag = CommandLine.arguments.firstIndex(of: "--mcp"), CommandLine.arguments.indices.contains(flag + 1) {
    exit(MCPServer.run(CommandLine.arguments[flag + 1]))
}

// The hook a project's worker sharing its Lead's folder runs before each edit: allowed, or refused (exit 2).
if CommandLine.arguments.contains("--claim-check") {
    exit(Projects.runClaimHook())
}

// The hook Claude Code runs as you send it a message, telling it what's still open in "Needs you" (Core's QuestionsHook).
if CommandLine.arguments.contains(QuestionsHook.flag) {
    exit(Projects.runQuestionsHook())
}

if CommandLine.arguments.contains("--selftest") {
    let results = CoreSelfTest.Results()
    CoreSelfTest.run(results)
    WindowSelfTest.runDrawing(results)
    WindowSelfTest.runChrome(results)
    ConPTYSelfTest.run(results)
    exit(results.finish() ? 0 : 1)
}

// Draws the agents' marks with each status's dot, at 100% and 200%, into a PNG, with no window: for checking them by eye.
// Claude Code's screen with pasted images, drawn as their thumbnails, one shown larger: --draw-image-chips <png> <session> <folder>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-image-chips"), CommandLine.arguments.indices.contains(flag + 3) {
    let args = CommandLine.arguments
    ClaudeImages.testing = (args[flag + 2], args[flag + 3])
    guard let canvas = Canvas(width: 900, height: 520, fontPixels: 15) else { exit(1) }
    canvas.terminalArea = UIRect(x: 0, y: 0, width: 900, height: 520)
    canvas.padding = 10
    let m = canvas.metrics
    let terminal = Terminal(cols: Int((900 - 20) / m.cellWidth), rows: Int((520 - 20) / m.cellHeight), scrollbackLimit: 100)
    let rule = String(repeating: "\u{2500}", count: terminal.cols)
    let screen = "\u{1b}]133;A\u{07}PS> \u{1b}]133;B\u{07}claude\r\n\u{1b}]133;C\u{07}"
        + "\r\n\u{276F} what's wrong with these tabs? [Image #1] [Image #2]\r\n  \u{23BF}  [Image #1]\r\n  \u{23BF}  [Image #2]\r\n\r\n\r\n\r\n"
        + "\u{25CF} The second tab's close button overlaps its title.\r\n\r\n\r\n\r\n\r\n"
        + rule + "\u{276F} and this one [Image #3]\r\n" + rule + "\r\n  ? for shortcuts"
    let typing = ProcessInfo.processInfo.environment["SOLANUM_CHIPS_TYPING"] != nil
    let lines = (1...10).map { "  line \($0) of what came before" }.joined(separator: "\r\n")
    let busy = "\u{1b}]133;A\u{07}PS> \u{1b}]133;B\u{07}claude\r\n\u{1b}]133;C\u{07}" + lines + "\r\n\r\n  PowerShell(build)\r\n  \u{23BF}  Running\u{2026}\r\n\r\n\u{273B} Jitterbugging\u{2026}\r\n\r\n"
        + rule + "\u{276F} look [Image #1] [Image #2] [Image #3] [Image #4] [Image #5] [Image #6]\r\n" + rule + "\r\n  ? for shortcuts"
    Array((typing ? busy : screen).utf8).withUnsafeBufferPointer { terminal.feed($0) }
    let chips = ImageChips()
    // SOLANUM_CHIPS_TYPING: Claude working, one blank row above the box, a picture in the prompt being written; the
    // strips grown fully (as over a few frames), the text above them moved up as a tab draws it.
    for _ in 0..<(typing ? 40 : 1) { chips.layout(terminal: terminal, top: terminal.screenTopAbs, canvas: canvas, shell: 1, scale: 1) }
    if !typing { chips.popup = 2 }
    guard sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    var renderer = TerminalRenderer(canvas: canvas, terminal: terminal)
    renderer.hiddenText = chips.hidden
    if chips.lifts.isEmpty { renderer.drawContents() } else {
        let base = canvas.terminalArea!
        for seg in ImageTokens.segments(chips.lifts) {
            let shift = Float(seg.shift), top = seg.from.isFinite ? Float(seg.from) : -100_000, bottom = seg.to.isFinite ? Float(seg.to) : 100_000
            sol_canvas_push_clip(canvas.raw, -100_000, top - shift, 200_000, bottom - top)
            canvas.terminalArea = UIRect(x: base.x, y: base.y - shift, width: base.width, height: base.height)
            renderer.drawContents()
            canvas.terminalArea = base
            sol_canvas_pop_clip(canvas.raw)
        }
    }
    chips.draw(on: canvas, scale: 1)
    print("lifts: \(chips.lifts)")
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    print("thumbnails: \(chips.chips.map(\.n))")
    exit(canvas.savePNG(to: args[flag + 1]) ? 0 : 1)
}

// Corner cards over a window's top right, as each kind shows: --draw-notices <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-notices"), CommandLine.arguments.indices.contains(flag + 1) {
    guard let canvas = Canvas(width: 760, height: 560, fontPixels: 13), sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    sol_canvas_fill_rect(canvas.raw, 0, 0, 760, 38, TerminalPalette.chrome, 1)
    let stack = CornerNoticeStack()
    let lost = CornerNotice(NoticeRules.lostConnection(host: "pi@raspberrypi", place: "Servers \u{203A} pi", folder: "/home/pi/projects/weather-station"),
                            button: ("Reconnect", {}), keepsOpen: true, lifetime: 600)
    stack.show(CornerNotice(NoticeRules.commandFinished(command: "cargo build --release --target x86_64-pc-windows-msvc", duration: 312, exitCode: 0,
                                                        threshold: 10, place: "api")!))
    stack.show(CornerNotice(NoticeRules.commandFinished(command: "npm test", duration: 48.2, exitCode: 1, threshold: 10, place: "Web \u{203A} frontend")!))
    stack.show(CornerNotice(NoticeRules.agentStopped(agent: "Claude", waiting: false, worked: 734, prompt: "make the sidebar remember its width", place: "Solanum")))
    stack.show(CornerNotice(NoticeRules.agentStopped(agent: "Codex", waiting: true, worked: 95, prompt: "migrate the tests", place: "api")))
    stack.show(lost)
    lost.hideButton()
    lost.setTitle("Log in to pi@raspberrypi")
    lost.askSecret("pi@raspberrypi's password:") { _ in }
    _ = stack.tick()
    stack.draw(on: canvas, windowWidth: 760, top: 38, scale: 1)
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// The status bar's git marks at 200%, for comparing with the Mac's by eye: up to date, then 1 ahead. --draw-git-bar <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-git-bar"), CommandLine.arguments.indices.contains(flag + 1) {
    // The bar up to date, and below it each mark large.
    let width: Float = 1300, height: Float = 260
    guard let canvas = Canvas(width: Int(width), height: Int(height), fontPixels: 26), sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    var info = GitInfo(root: "C:\\repo", branch: "EZ-578-vsi-support", upstream: "origin/EZ-578-vsi-support")
    info.changes = (0..<4).map { GitChange(code: "M", path: "f\($0)") }
    var barLayout = WindowLayout(width: width, height: 120, scale: 2, tabCount: 1)
    barLayout.hasShellButton = true
    var chrome = WindowChrome(canvas: canvas, layout: barLayout, tabs: ["~"], activeTab: 0)
    // Keep Awake on, with the pointer on its cup.
    chrome.hovered = .keepAwake
    chrome.git = GitBadge(info, busy: nil)
    chrome.folder = #"C:\Users\dev\Projects\Solanum"#
    chrome.keepAwakeLeft = "7h 59m"
    chrome.draw()
    chrome.drawKeepAwakeTip()
    for (i, kind) in [GitIcons.Kind.branch, .sync, .publish, .changes].enumerated() {
        GitIcons.draw(kind, in: UIRect(x: 40 + Float(i) * 140, y: 130, width: 120, height: 120), on: canvas, scale: 7, color: TerminalPalette.foreground, alpha: 0.8)
    }
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// The card hovering the theme's name at 200%, with a picture as its icon (a GIF: its frames at 0, 0.4 and 0.9 s, along
// the bottom). --draw-theme-icon <picture> <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-theme-icon"), CommandLine.arguments.indices.contains(flag + 2) {
    let width: Float = 900, height: Float = 420, picture = CommandLine.arguments[flag + 1]
    guard let canvas = Canvas(width: Int(width), height: Int(height), fontPixels: 26), sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    var chrome = WindowChrome(canvas: canvas, layout: WindowLayout(width: width, height: 300, scale: 2, tabCount: 1), tabs: ["~"], activeTab: 0)
    chrome.themeIcon = .picture(picture)
    chrome.themeTitle = "My Theme"
    chrome.themeName = "MY THEME"
    chrome.themeHovered = true
    chrome.draw()
    chrome.drawThemeHoverCard()
    for (k, t) in [0, 0.4, 0.9].enumerated() {
        canvas.drawThemeIcon(.picture(picture), UIRect(x: 40 + Float(k) * 120, y: 310, width: 96, height: 96), scale: 2, time: t)
    }
    canvas.drawThemeIcon(.planet(.quantumMoon), UIRect(x: 420, y: 310, width: 96, height: 96), scale: 2)
    canvas.drawThemeIcon(.flower, UIRect(x: 540, y: 310, width: 96, height: 96), scale: 2)
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 2]) ? 0 : 1)
}

// The tab strip parted for a sub-tab held over it, at 200%. --draw-drop-gap <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-drop-gap"), CommandLine.arguments.indices.contains(flag + 1) {
    let width: Float = 1400, height: Float = 160
    guard let canvas = Canvas(width: Int(width), height: Int(height), fontPixels: 26), sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    var layout = WindowLayout(width: width, height: height, scale: 2, tabCount: 3)
    layout.dropGap = (0, 1)
    var chrome = WindowChrome(canvas: canvas, layout: layout, tabs: ["~", "api", "web"], activeTab: 0)
    chrome.dropGhost = ("notes.md", 0xE8A5)
    chrome.draw()
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// Keep Awake's cup large: off, then five moments of its steam rising, and at 100% and 200%. --draw-cup <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-cup"), CommandLine.arguments.indices.contains(flag + 1) {
    guard let canvas = Canvas(width: 1100, height: 260, fontPixels: 26), sol_canvas_begin(canvas.raw, TerminalPalette.chrome) >= 0 else { exit(1) }
    WindowChrome.drawCup(on: canvas, in: UIRect(x: 10, y: 10, width: 160, height: 160), scale: 8, color: TerminalPalette.foreground, alpha: 0.45, steam: nil)
    for i in 0..<5 {
        WindowChrome.drawCup(on: canvas, in: UIRect(x: 190 + Float(i) * 180, y: 10, width: 160, height: 160), scale: 8, color: TerminalPalette.accent,
                             alpha: 1, steam: Double(i) * 0.4)
    }
    WindowChrome.drawCup(on: canvas, in: UIRect(x: 20, y: 200, width: 22, height: 22), scale: 1, color: TerminalPalette.accent, alpha: 1, steam: 0)
    WindowChrome.drawCup(on: canvas, in: UIRect(x: 60, y: 190, width: 44, height: 44), scale: 2, color: TerminalPalette.accent, alpha: 1, steam: 0)
    WindowChrome.drawCup(on: canvas, in: UIRect(x: 120, y: 190, width: 44, height: 44), scale: 2, color: TerminalPalette.foreground, alpha: 0.45, steam: nil)
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// A PDF, video or song in the file panel (see MediaViewer), once it's loaded and its first page drawn: --draw-media <file> <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-media"), CommandLine.arguments.indices.contains(flag + 2) {
    let path = CommandLine.arguments[flag + 1], width: Float = 900, height: Float = 1000
    guard let canvas = Canvas(width: Int(width), height: Int(height), fontPixels: 13) else { exit(1) }
    let name = path.split(separator: "\\").last.map(String.init) ?? path
    let file = FileEditorPanel(path: path, name: name, folder: WindowsPath.parent(path) ?? "C:\\", isLocal: true,
                               read: { _, done in done(FileManager.default.contents(atPath: path), false) }, write: { _, done in done(nil) })
    let lock = NSLock()
    var pending: [() -> Void] = []
    file.post = { work in lock.lock(); pending.append(work); lock.unlock() }
    file.cellSize = (canvas.metrics.cellWidth, canvas.metrics.cellHeight)
    file.reload()
    for round in 0..<80 {
        lock.lock(); let work = pending; pending = []; lock.unlock()
        work.forEach { $0() }
        guard sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
        file.draw(on: canvas, in: UIRect(x: 0, y: 0, width: width, height: height), scale: 1)
        guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
        let viewer = file.mediaViewer
        let done = viewer.map { $0.kind == .pdf ? $0.firstPageDrawn : round > 10 } ?? (file.sheetViewer != nil)
        // A spreadsheet: a cell selected, so the bar under it shows one, and (with a fourth argument) sorted by column B.
        if file.sheetViewer?.selectedCell == nil, let sheet = file.sheetViewer {
            sheet.selectForTesting(2, 1)
            if CommandLine.arguments.indices.contains(flag + 3) { sheet.sort(by: 1, ascending: false) }
        }
        if done && round > 3 { break }
        Sleep(100)
    }
    print("pages: \(file.mediaViewer?.pageCount ?? -1)" + (file.sheetViewer.map { " sheets: \($0.sheets.count) rows: \($0.rows.count)" } ?? ""))
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 2]) ? 0 : 1)
}

// Every icon Solanum draws from the system's icon font, numbered, at 200%: run with SOLANUM_ICON_FONT=mdl2 to see Windows
// 10's. --draw-icon-grid <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-icon-grid"), CommandLine.arguments.indices.contains(flag + 1) {
    let codes: [UInt16] = [0xE706, 0xE70D, 0xE70E, 0xE70F, 0xE710, 0xE711, 0xE712, 0xE713, 0xE714, 0xE718, 0xE719, 0xE721, 0xE727, 0xE72A, 0xE72B,
                           0xE72C, 0xE72D, 0xE72E, 0xE738, 0xE73E, 0xE74A, 0xE74D, 0xE74E, 0xE751, 0xE756, 0xE75D, 0xE765, 0xE767, 0xE768, 0xE769,
                           0xE76B, 0xE76C, 0xE771, 0xE774, 0xE77A, 0xE77B, 0xE790, 0xE793, 0xE7A7, 0xE7B3, 0xE7B8, 0xE7BA, 0xE7C3, 0xE7F4, 0xE7FD,
                           0xE80F, 0xE81C, 0xE895, 0xE897, 0xE8A1, 0xE8A5, 0xE8A7, 0xE8AB, 0xE8AC, 0xE8B3, 0xE8B7, 0xE8BB, 0xE8C4, 0xE8C8, 0xE8D2,
                           0xE8D6, 0xE8DD, 0xE8E4, 0xE8E9, 0xE8F1, 0xE8FD, 0xE90C, 0xE90D, 0xE91B, 0xE91F, 0xE921, 0xE922, 0xE923, 0xE943, 0xE946,
                           0xE962, 0xE968, 0xE99A, 0xE9D2, 0xE9D5, 0xEA86, 0xEA8F, 0xEA90, 0xEB9F, 0xEC32, 0xECCD, 0xF003, 0xF0E2]
    let columns = 10, cell: Float = 120
    let rows = (codes.count + columns - 1) / columns
    guard let canvas = Canvas(width: Int(cell) * columns, height: Int(cell) * rows, fontPixels: 26),
          sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    for (i, code) in codes.enumerated() {
        let x = Float(i % columns) * cell, y = Float(i / columns) * cell
        sol_canvas_draw_icon(canvas.raw, x, y + 6, cell, cell - 36, code, 44, TerminalPalette.foreground, 1)
        let label = Array(String(code, radix: 16, uppercase: true).utf16)
        sol_canvas_draw_label(canvas.raw, x + 8, y + cell - 32, cell - 16, 24, label, Int32(label.count), 18, 0, TerminalPalette.foreground, 0.5)
    }
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// Ctrl+F's two bars at 200%, for comparing with the Mac's by eye: a file's (Replace showing) above the terminal's.
// --draw-find <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-find"), CommandLine.arguments.indices.contains(flag + 1) {
    let width: Float = 1400, height: Float = 1300, s: Float = 2
    guard let canvas = Canvas(width: Int(width), height: Int(height), fontPixels: 26), sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    let text = "{\n  \"name\": \"solanum\",\n  \"cat\": \"Cat cat concat\",\n  \"more\": [\"cat\", \"dog\"]\n}\n"
    let file = FileEditorPanel(path: "C:\\demo.json", name: "demo.json", folder: "C:\\", isLocal: true, read: { _, done in done(Data(text.utf8), false) },
                               write: { _, done in done(nil) })
    file.cellSize = (canvas.metrics.cellWidth, canvas.metrics.cellHeight)
    file.reload()
    _ = file.key(0x48, shift: false, ctrl: true)
    "cat".forEach { file.typed(String($0)) }
    file.draw(on: canvas, in: UIRect(x: 0, y: 0, width: width, height: 420), scale: s)
    // The terminal's, over a transcript.
    canvas.terminalArea = UIRect(x: 0, y: 440, width: width, height: 460)
    let grid = TerminalRenderer.grid(width: Int(width), height: 460, canvas: canvas)
    let terminal = Terminal(cols: grid.cols, rows: grid.rows, scrollbackLimit: 100)
    Array("PS C:\\demo> cat notes.txt\r\nthe cat sat\r\nconcatenate\r\nPS C:\\demo> ".utf8).withUnsafeBufferPointer { terminal.feed($0) }
    let find = TerminalFindBar()
    find.bar.type("cat")
    FindBar.options = EditorFindOptions(wholeWord: true)
    find.search(terminal, bottomLine: terminal.lastAbs)
    var renderer = TerminalRenderer(canvas: canvas, terminal: terminal)
    renderer.findMatches = find.cells
    renderer.drawContents()
    find.bar.draw(on: canvas, in: canvas.terminalArea!, scale: s)
    FindBar.options = EditorFindOptions()
    // A README's preview, its bar open.
    let readme = "# Solanum\n\nA terminal for **agents**: find in the terminal, in files and in previews.\n\n- terminal tabs\n- a sidebar\n"
    let preview = MarkdownPreviewPanel(path: "C:\\README.md", name: "README.md") { _, done in done(Data(readme.utf8), false) }
    preview.cellSize = (canvas.metrics.cellWidth, canvas.metrics.cellHeight)
    preview.reload()
    let pageArea = UIRect(x: 0, y: 910, width: width, height: 390)
    preview.draw(on: canvas, in: pageArea, scale: s)
    _ = preview.key(0x46, shift: false, ctrl: true)
    "terminal".forEach { preview.typed(String($0)) }
    preview.draw(on: canvas, in: pageArea, scale: s)
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// A NumPy file as the editor shows it: its text on stdout, and, with a PNG, its viewer drawn there (in Values with
// "values"; "lines" turns stacked lines on or off; "hover" points at the middle of the plot).
// --numpy <file.npy|.npz> [png] [values] [lines] [hover]
if let flag = CommandLine.arguments.firstIndex(of: "--numpy"), CommandLine.arguments.indices.contains(flag + 1) {
    let args = CommandLine.arguments
    guard let data = FileManager.default.contents(atPath: args[flag + 1]) else { exit(1) }
    let name = WindowsPath.name(args[flag + 1])
    print(NumpyFile([UInt8](data), name: name).lines.joined(separator: "\n"))
    guard args.indices.contains(flag + 2) else { exit(0) }
    let width = 1100, height = 760
    guard let canvas = Canvas(width: width, height: height, fontPixels: 15) else { exit(1) }
    let panel = FileEditorPanel(path: args[flag + 1], name: name, folder: "", isLocal: true, read: { _, done in done(data, false) }, write: { _, done in done(nil) })
    panel.cellSize = (canvas.metrics.cellWidth, canvas.metrics.cellHeight)
    panel.reload()
    let area = UIRect(x: 0, y: 0, width: Float(width), height: Float(height))
    func frame() -> Bool {
        guard sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { return false }
        panel.draw(on: canvas, in: area, scale: 1)
        return sol_canvas_end(canvas.raw) >= 0
    }
    guard frame() else { exit(1) }
    if args.contains("values") { panel.numpyViewer?.pressForTesting(mode: .values); _ = frame() }
    if args.contains("lines") { panel.numpyViewer?.toggleLinesForTesting(); _ = frame() }
    if args.contains("hover") { panel.numpyViewer?.pointForTesting(); _ = frame() }
    guard frame() else { exit(1) }
    exit(canvas.savePNG(to: args[flag + 2]) ? 0 : 1)
}

// The files-changed pill and panel off screen, from a sample transcript: --prompt-changes <pill.png> <panel.png> [<earlier.png>]
// (the panel with its file unfolded; then the prompt before, with new files).
if let flag = CommandLine.arguments.firstIndex(of: "--prompt-changes"), CommandLine.arguments.indices.contains(flag + 2) {
    let args = CommandLine.arguments
    let folder = #"C:\work\site"#, file = folder + #"\qa\lib\behaviors\outside-changes.js"#
    func line(_ j: [String: Any]) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: j), as: UTF8.self) }
    let patch: [[String: Any]] = [["oldStart": 7, "oldLines": 8, "newStart": 7, "newLines": 11, "lines": [
        " async function expectPlaces(ctx, { cover, slide }) {", "   const { page, params, state, problem } = ctx;", "   for (const place of state.places) {",
        "-    await expect.poll(() => params.covered(page, place), { message: `${place} never covered`, timeout: 4000 }).toBe(true);",
        "-      problem(`${place}: ${cover ? \"no RESCANNING cover\" : \"a cover\"}`);",
        "+    try {", "+      await expect.poll(() => params.covered(page, place), { message: `${place} never covered`, timeout: 4000 }).toBe(true);",
        "+    } catch {", "+      problem(`${place}: ${cover ? \"no RESCANNING cover\" : \"a cover\"}`);", "+    }",
        "     if (slide) {", "       const now = await params.slideIn(page, place);", "       if (now !== slide) problem(`${place} shows ${now}, wanted ${slide}`);"]]]
    let transcript = [
        line(["type": "user", "promptId": "p1", "message": ["content": "yes"]]),
        line(["type": "user", "promptId": "p1", "toolUseResult": ["type": "create", "filePath": folder + #"\.claude\skills\bug-to-check\SKILL.md"#, "content": String(repeating: "a line\n", count: 23)]]),
        line(["type": "user", "promptId": "p1", "toolUseResult": ["type": "create", "filePath": folder + #"\.claude\skills\verify-ui\SKILL.md"#, "content": String(repeating: "a line\n", count: 22)]]),
        line(["type": "user", "promptId": "p2", "message": ["content": "let's answer as we reach them. continue w 1 and 2"]]),
        line(["type": "user", "promptId": "p2", "toolUseResult": ["filePath": file, "structuredPatch": patch]]),
    ].joined(separator: "\n") + "\n"
    let path = WindowsPath.join(NSTemporaryDirectory(), "solanum-prompt-changes-\(ProcessInfo.processInfo.processIdentifier).jsonl")
    try? transcript.write(toFile: path, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(atPath: path) }
    let tracker = PromptChangesTracker()
    tracker.follow(transcript: path, cwd: folder)
    for _ in 0..<100 where tracker.entries.count < 2 { Thread.sleep(forTimeInterval: 0.02) }
    let scale: Float = 1.5
    func draw(_ png: String, width: Int, height: Int, expand: Bool, open: [String], step: Int = 0) -> Bool {
        guard let canvas = Canvas(width: width, height: height, fontPixels: 15 * scale) else { return false }
        let panel = PromptChangesPanel()
        panel.testTracker = tracker
        if step != 0 {
            guard sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { return false }
            panel.drawForTest(area: UIRect(x: 0, y: 0, width: Float(width), height: Float(height)), canvas: canvas, scale: scale, expand: true)
            _ = sol_canvas_end(canvas.raw)
            panel.step(step)
        }
        for _ in 0..<2 {
            guard sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { return false }
            panel.drawForTest(area: UIRect(x: 0, y: 0, width: Float(width), height: Float(height)), canvas: canvas, scale: scale, expand: expand, open: open)
            guard sol_canvas_end(canvas.raw) >= 0 else { return false }
        }
        return canvas.savePNG(to: png)
    }
    var ok = draw(args[flag + 1], width: 420, height: 90, expand: false, open: [])
    ok = draw(args[flag + 2], width: 1100, height: 760, expand: true, open: ["qa/lib/behaviors/outside-changes.js"]) && ok
    if args.indices.contains(flag + 3) { ok = draw(args[flag + 3], width: 1100, height: 480, expand: true, open: [], step: -1) && ok }
    // The pointer on a file's row, then on its Ask button: the button (not the row) is what's under it, with its tip.
    if args.indices.contains(flag + 4), let canvas = Canvas(width: 1100, height: 480, fontPixels: 15 * scale) {
        let panel = PromptChangesPanel()
        panel.testTracker = tracker
        let area = UIRect(x: 0, y: 0, width: 1100, height: 480)
        func frame() {
            guard sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { return }
            panel.drawForTest(area: area, canvas: canvas, scale: scale, expand: true)
            _ = sol_canvas_end(canvas.raw)
        }
        frame()
        let file = "qa/lib/behaviors/outside-changes.js"
        if let row = panel.testRect("file." + file) { _ = panel.mouse(Win.WM_MOUSEMOVE, x: row.x + 40, y: row.y + row.height / 2) }
        frame()
        if let ask = panel.testRect("askfile." + file) { _ = panel.mouse(Win.WM_MOUSEMOVE, x: ask.x + ask.width / 2, y: ask.y + ask.height / 2) }
        frame()
        print("hover: \(panel.hover ?? "none")")
        ok = panel.hover == "askfile." + file && canvas.savePNG(to: args[flag + 4]) && ok
    }
    exit(ok ? 0 : 1)
}

// What the coding agent under a shell has running, as the agents pill finds it: --agent-tasks <shell pid>
if let flag = CommandLine.arguments.firstIndex(of: "--agent-tasks"), CommandLine.arguments.indices.contains(flag + 1), let shell = DWORD(CommandLine.arguments[flag + 1]) {
    let key = ObjectIdentifier(NSObject())
    for t in AgentTasks.scan([key: shell])[key] ?? [] { print("\(t.pid) \(Int(-t.started.timeIntervalSinceNow))s \(t.shown)") }
    exit(0)
}

// A Markdown file's preview, as its page shows it: --draw-markdown <file.md> <png> [width]
if let flag = CommandLine.arguments.firstIndex(of: "--draw-markdown"), CommandLine.arguments.indices.contains(flag + 2) {
    let args = CommandLine.arguments, width = args.indices.contains(flag + 3) ? Int(args[flag + 3]) ?? 900 : 900, height = 700
    guard let text = FileManager.default.contents(atPath: args[flag + 1]), let canvas = Canvas(width: width, height: height, fontPixels: 15) else { exit(1) }
    let preview = MarkdownPreviewPanel(path: args[flag + 1], name: WindowsPath.name(args[flag + 1])) { _, done in done(text, false) }
    preview.cellSize = (canvas.metrics.cellWidth, canvas.metrics.cellHeight)
    preview.reload()
    guard sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    preview.draw(on: canvas, in: UIRect(x: 0, y: 0, width: Float(width), height: Float(height)), scale: 1)
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: args[flag + 2]) ? 0 : 1)
}

// Git Graph with its filters, on the repository in the folder given, at 200%: --draw-graph <png> <folder>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-graph"), CommandLine.arguments.indices.contains(flag + 2) {
    let width: Float = 1500, height: Float = 640, s: Float = 2
    let panel = GitGraphPanel(place: GitPlace(dir: CommandLine.arguments[flag + 2], remote: nil))
    panel.reload()
    let until = Date().addingTimeInterval(20)
    while !panel.loaded && Date() < until { Thread.sleep(forTimeInterval: 0.1) }
    panel.setFilterForTesting { $0.days = 30; $0.branch = "windows-compat" }
    while !panel.loaded && Date() < until { Thread.sleep(forTimeInterval: 0.1) }
    guard let canvas = Canvas(width: Int(width), height: Int(height), fontPixels: 26), sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    panel.draw(on: canvas, in: UIRect(x: 0, y: 0, width: width, height: height), scale: s)
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// A finished command's badge and buttons, and the bar over picked ones, at 200%: --draw-block-buttons <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-block-buttons"), CommandLine.arguments.indices.contains(flag + 1) {
    let width: Float = 1500, height: Float = 640, s: Float = 2
    guard let canvas = Canvas(width: Int(width), height: Int(height), fontPixels: 26), sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    canvas.terminalArea = UIRect(x: 0, y: 0, width: width, height: height)
    canvas.padding = 16
    let grid = TerminalRenderer.grid(width: Int(width), height: Int(height), canvas: canvas)
    let terminal = Terminal(cols: grid.cols, rows: grid.rows, scrollbackLimit: 100)
    let esc = "\u{1b}", st = "\u{07}"
    func run(_ command: String, _ output: [String], exit code: Int) -> String {
        "\(esc)]133;A\(st)PS C:\\demo> \(esc)]133;B\(st)\(command)\r\n\(esc)]133;C\(st)" + output.map { $0 + "\r\n" }.joined() + "\(esc)]133;D;\(code)\(st)"
    }
    let text = run("git status", ["On branch main", "nothing to commit, working tree clean"], exit: 0)
        + run("npm test", ["> solanum@1.0.0 test", "1 failing"], exit: 1)
        + run("Get-ChildItem", ["Mode   LastWriteTime   Name", "d----  11/9/2026     Sources"], exit: 0)
        + "\(esc)]133;A\(st)PS C:\\demo> \(esc)]133;B\(st)"
    Array(text.utf8).withUnsafeBufferPointer { terminal.feed($0) }
    TerminalRenderer(canvas: canvas, terminal: terminal).drawContents()
    let blocks = terminal.blocks.filter { $0.state == .finished }
    let top = terminal.screenTopAbs
    // The pointer over the last command; the first two picked.
    let view = BlockButtonsView(canvas: canvas, terminal: terminal, scale: s, row: { $0 - top },
                                picked: Set(blocks.prefix(2).map(\.id)), outlined: nil, hovered: blocks.last?.id, hoveredButton: nil, copied: nil)
    _ = view.draw()
    _ = BlockButtonsView.drawSelectionBar(count: 2, hovered: nil, canvas: canvas, area: canvas.terminalArea!, scale: s)
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// A prompt sent to Claude Code, which paints it grey: drawn in the theme's colors instead, at 200%. --draw-prompt <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-prompt"), CommandLine.arguments.indices.contains(flag + 1) {
    let width: Float = 1500, height: Float = 400
    guard let canvas = Canvas(width: Int(width), height: Int(height), fontPixels: 26), sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    canvas.terminalArea = UIRect(x: 0, y: 0, width: width, height: height)
    canvas.padding = 16
    let grid = TerminalRenderer.grid(width: Int(width), height: Int(height), canvas: canvas)
    let terminal = Terminal(cols: grid.cols, rows: grid.rows, scrollbackLimit: 100)
    let text = "\u{203B} recap: you're preparing a presentation for November 20.\r\n\r\n"
        + "\u{1b}[48;2;55;55;55m\u{276F} Ok, regarding something I saw in lesson 3 regarding the footprint. Can you explain\u{1b}[K\r\n"
        + "  what the calculation could be referring to here?\u{1b}[K\u{1b}[0m\r\n  \u{2514} 1 skill available\r\n\r\n\u{1b}[38;2;217;120;87m\u{273B} Garnishing\u{2026}\u{1b}[0m (3s)\r\n"
    Array(text.utf8).withUnsafeBufferPointer { terminal.feed($0) }
    var renderer = TerminalRenderer(canvas: canvas, terminal: terminal)
    renderer.plainBackgrounds = CodeBoxView(canvas: canvas, terminal: terminal, boxes: [], top: terminal.screenTopAbs, scale: 2).drawPromptBands()
    renderer.drawContents()
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// The Send to Chat menu, as the Mac's: chats with their agents' marks and groups' chips, then new ones, at 200%:
// --draw-send-menu <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-send-menu"), CommandLine.arguments.indices.contains(flag + 1) {
    let width: Float = 1000, height: Float = 1300, s: Float = 2
    guard let canvas = Canvas(width: Int(width), height: Int(height), fontPixels: 26), sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    // Some text behind, for the frosted glass to blur.
    for row in 0..<60 {
        let units = Array("PS C:\\demo> git log --oneline --graph --all  # row \(row) of what's behind".utf16)
        sol_canvas_draw_label(canvas.raw, 10, Float(row) * 22, width, 22, units, Int32(units.count), 26, 0, TerminalPalette.foreground, 0.8)
    }
    func chat(_ title: String, _ kind: AgentKind, chip: (String, UInt32)? = nil, dot: UInt32? = nil, enabled: Bool = true) -> MenuItem {
        var item = MenuItem(title: title, isEnabled: enabled)
        item.agentMark = kind
        item.chip = chip
        item.swatch = dot
        return item
    }
    var header = MenuItem(title: "Active Chats", isEnabled: false)
    header.isHeader = true
    let items = [header, chat("Load Balancer", .claude), chat("Germline samples HID runbook", .claude, chip: ("Support", 0xE8853D)),
                 chat("Viewer", .claude, chip: ("Viewer", 0xE7C04B)), chat("Eziopath system health (this tab)", .codex, dot: 0x4D8CF7),
                 chat("Uploader branch SVS · waiting for you", .claude, chip: ("Uploader", 0xD9578C), enabled: false), .separator,
                 chat("New Claude Code Chat", .claude), chat("New Codex Chat", .codex), chat("New Antigravity Chat", .antigravity)]
    let menu = MenuModel(items: items, anchorX: 40, anchorY: 40, above: false, width: MenuView.width(for: items, canvas: canvas, scale: s),
                         window: UIRect(x: 0, y: 0, width: width, height: height), scale: s)
    menu.highlight(2)
    MenuView(canvas: canvas, menu: menu).draw()
    // Git Graph's Branch dropdown, with its search box, "lo" typed.
    var branches = [MenuItem(title: "All Branches"), MenuItem(title: "HEAD (main)"), .separator, .header("Local"),
                    MenuItem(title: "main", isChecked: true), MenuItem(title: "feature/login", detail: "2 ahead"), MenuItem(title: "release/1.4")]
    branches += [.separator, .header("Remote"), MenuItem(title: "origin/main"), MenuItem(title: "origin/feature/login")]
    let picker = MenuModel(items: branches, anchorX: 40, anchorY: 560, above: false, width: MenuView.width(for: branches, canvas: canvas, scale: s, minWidth: 480),
                           window: UIRect(x: 0, y: 0, width: width, height: height), scale: s, searchPlaceholder: "Branch or tag")
    MenuView(canvas: canvas, menu: picker).draw()
    let typed = MenuModel(items: branches, anchorX: 540, anchorY: 560, above: false, width: MenuView.width(for: branches, canvas: canvas, scale: s, minWidth: 420),
                          window: UIRect(x: 0, y: 0, width: width, height: height), scale: s, searchPlaceholder: "Branch or tag")
    typed.type("log")
    MenuView(canvas: canvas, menu: typed).draw()
    // The hosts dropdown's rows, as it opens.
    let hosts = [MenuItem(title: "New Connection\u{2026}", icon: 0xE710, fill: "ssh "), .separator, .header("Recent"),
                 MenuItem(title: "me@box", icon: 0xE81C), .separator, .header("SSH Config"), MenuItem(title: "pi", icon: 0xE968, detail: "pi@raspberry.local"),
                 MenuItem(title: "ssh me@new", icon: 0xE72A, detail: "new connection"), .separator, MenuItem(title: "Edit SSH Config\u{2026}", icon: 0xE70F)]
    MenuView(canvas: canvas, menu: MenuModel(items: hosts, anchorX: 540, anchorY: 860, above: false, width: 420, window: UIRect(x: 0, y: 0, width: width, height: height),
                                              scale: s, searchPlaceholder: "Connect to a host\u{2026} (Alt for this pane)")).draw()
    print("frost: \(MenuView.lastFrost)")
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// A file changed on disk under unsaved edits, saved: its header, the conflict bar, and Compare when asked:
// --draw-file-conflict <png> [compare]
if let flag = CommandLine.arguments.firstIndex(of: "--draw-file-conflict"), CommandLine.arguments.indices.contains(flag + 1) {
    var disk = Data("{\n  \"name\": \"solanum\",\n  \"version\": \"1.4.0\",\n  \"private\": true\n}\n".utf8), stamp = 1
    let panel = FileEditorPanel(path: "C:\\work\\package.json", name: "package.json", folder: "C:\\work", isLocal: true, read: { _, done in done(disk, false) },
                                write: { data, done in disk = data; stamp += 1; done(nil) }, signature: { done in done(true, "\(stamp)") })
    panel.reload()
    panel.typeForTesting("// mine\n")
    disk = Data("{\n  \"name\": \"solanum\",\n  \"version\": \"1.5.0\",\n  \"private\": true,\n  \"type\": \"module\"\n}\n".utf8); stamp += 1
    panel.syncNowForTesting()
    panel.save()
    if CommandLine.arguments.indices.contains(flag + 2) { panel.pressConflict("Compare") }
    panel.press(button: .tail)
    guard let canvas = Canvas(width: 900, height: 420, fontPixels: 14), sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    panel.cellSize = (canvas.metrics.cellWidth, canvas.metrics.cellHeight)
    panel.draw(on: canvas, in: UIRect(x: 0, y: 0, width: 900, height: 420), scale: 1)
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// Claude's reply with a code block, a table and a quote, boxed with their Copy buttons: --draw-code-boxes <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-code-boxes"), CommandLine.arguments.indices.contains(flag + 1) {
    guard let canvas = Canvas(width: 900, height: 470, fontPixels: 15) else { exit(1) }
    canvas.terminalArea = UIRect(x: 0, y: 0, width: 900, height: 470)
    canvas.padding = 10
    let m = canvas.metrics
    let terminal = Terminal(cols: Int((900 - 20) / m.cellWidth), rows: Int((470 - 20) / m.cellHeight), scrollbackLimit: 100)
    let h = "\u{2500}"
    let screen = "\u{23FA} Here's how to see every branch at once:\r\n\r\n"
        + "  \u{1b}[36mgit\u{1b}[0m log --oneline --graph --decorate --all --simplify-by-decoration\r\n"
        + "    --date=relative\r\n\r\n"
        + "  The flags, briefly:\r\n\r\n"
        + "  \u{250C}" + String(repeating: h, count: 22) + "\u{252C}" + String(repeating: h, count: 34) + "\u{2510}\r\n"
        + "  \u{2502} Flag                 \u{2502} What it does                     \u{2502}\r\n"
        + "  \u{251C}" + String(repeating: h, count: 22) + "\u{253C}" + String(repeating: h, count: 34) + "\u{2524}\r\n"
        + "  \u{2502} --graph              \u{2502} Draws the branches beside commits \u{2502}\r\n"
        + "  \u{2502} --decorate           \u{2502} Names branches and tags          \u{2502}\r\n"
        + "  \u{2514}" + String(repeating: h, count: 22) + "\u{2534}" + String(repeating: h, count: 34) + "\u{2518}\r\n\r\n"
        + "  \u{1b}[2m\u{258E}\u{1b}[0m \u{1b}[3mTip: alias it, so it's one word away next time.\u{1b}[0m\r\n"
        + "  \u{1b}[2m\u{258E}\u{1b}[0m \u{1b}[3mgit config --global alias.tree '...'\u{1b}[0m\r\n"
    Array(screen.utf8).withUnsafeBufferPointer { terminal.feed($0) }
    let boxes = terminal.snapshot().findBoxes(code: ["git log --oneline --graph --decorate --all --simplify-by-decoration --date=relative"])
    print("boxes: \(boxes.map { "\($0.kind)" })")
    guard sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    let view = CodeBoxView(canvas: canvas, terminal: terminal, boxes: boxes, top: terminal.screenTopAbs, scale: 1)
    view.drawPanels()
    var renderer = TerminalRenderer(canvas: canvas, terminal: terminal)
    renderer.cursorShown = false
    renderer.drawContents()
    view.drawButtons(hover: 0, copied: 2)
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// Every catalog pack downloaded into a folder (unless it's there already), and a row of icons from each theme:
// --draw-icon-packs <png> <packs folder>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-icon-packs"), CommandLine.arguments.indices.contains(flag + 2) {
    IconPacks.folderOverride = CommandLine.arguments[flag + 2].replacingOccurrences(of: "\\", with: "/")
    if IconPacks.installed.isEmpty {
        for pack in IconPackCatalog.packs {
            do { print("\(pack.label): \(try IconPacks.fetchAndInstall(pack.source).map(\.id))") } catch { print("\(pack.label): \(error)") }
        }
        IconPacks.reload()
    }
    let names: [(String, Bool, Bool)] = [("src", true, false), ("src", true, true), ("node_modules", true, false), ("package.json", false, false),
        ("README.md", false, false), ("main.swift", false, false), ("index.ts", false, false), ("app.py", false, false), ("Dockerfile", false, false),
        (".gitignore", false, false), ("style.css", false, false), ("logo.png", false, false), ("notes.txt", false, false), ("Cargo.toml", false, false)]
    // Icons at 28 pixels, as a display scaled to 175% draws them, so a pack that only draws at its own size shows it.
    let rowH: Float = 40, labelW: Float = 220
    guard let canvas = Canvas(width: Int(labelW) + names.count * 40 + 20, height: Int(rowH) * (IconPacks.installed.count + 1) + 20, fontPixels: 13),
          sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    for (k, entry) in ([IconPackEntry(id: "solanum", label: "Solanum", manifest: "", root: "")] + IconPacks.installed).enumerated() {
        AppSettings.shared.setForTesting("file-icons", entry.id)
        let y = 10 + Float(k) * rowH
        let units = Array(entry.label.utf16)
        sol_canvas_draw_label(canvas.raw, 10, y, labelW - 20, rowH, units, Int32(units.count), 13, 0, TerminalPalette.foreground, 0.8)
        for (i, n) in names.enumerated() {
            let x = labelW + Float(i) * 40
            if !FileIcons.draw(name: n.0, directory: n.1, expanded: n.2, x: x, y: y + 6, size: 28, on: canvas) {
                sol_canvas_draw_icon(canvas.raw, x, y, 16, rowH, n.1 ? 0xE8B7 : FileKind(name: n.0).glyph, 13, TerminalPalette.foreground, 0.65)
            }
        }
    }
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// The status bar's left end at 175%, with guides through the middle of each icon: --draw-status-bar <png>
if let flag = CommandLine.arguments.firstIndex(of: "--draw-status-bar"), CommandLine.arguments.indices.contains(flag + 1) {
    let scale: Float = Float(CommandLine.arguments.indices.contains(flag + 2) ? CommandLine.arguments[flag + 2] : "1.75") ?? 1.75
    var layout = WindowLayout(width: 700 * scale, height: 120 * scale, scale: scale, tabCount: 1)
    layout.hasShellButton = true
    guard let canvas = Canvas(width: Int(700 * scale), height: Int(120 * scale), fontPixels: 13 * scale), sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    var chrome = WindowChrome(canvas: canvas, layout: layout, tabs: ["PowerShell"], activeTab: 0)
    chrome.shell = Shells.defaultShell
    // Git on a branch with work to push and pull, and changes; a second bar below with a branch not yet published.
    var info = GitInfo(root: "C:/work")
    info.branch = "windows-compat"
    info.upstream = "origin/windows-compat"
    info.ahead = 2
    info.behind = 1
    info.changes = Array(repeating: GitChange(code: "M", path: "a"), count: 13)
    chrome.git = GitBadge(info, busy: nil)
    // SOLANUM_GIT_FOLDER: as when following a repository inside the folder ("repo · main"), with nothing to sync.
    if let followed = ProcessInfo.processInfo.environment["SOLANUM_GIT_FOLDER"] {
        info.branch = "main"
        info.ahead = 0
        info.behind = 0
        info.changes = []
        info.upstream = nil
        chrome.git = GitBadge(info, busy: nil)
        chrome.git?.folder = followed
    }
    chrome.folder = "C:/work"
    chrome.draw()
    // A line through the bar's middle, to see each icon against.
    sol_canvas_fill_rect(canvas.raw, 0, layout.toggleLeft.midY, 100 * scale, 1, 0xFF0000, 0.8)
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

if let flag = CommandLine.arguments.firstIndex(of: "--draw-agent-marks"), CommandLine.arguments.indices.contains(flag + 1) {
    let kinds: [AgentKind] = [.claude, .codex, .antigravity, .other("aider")]
    let statuses: [AgentStatus] = [.working, .waiting, .done, .failed]
    guard let canvas = Canvas(width: 520, height: 260, fontPixels: 13), sol_canvas_begin(canvas.raw, TerminalPalette.chrome) >= 0 else { exit(1) }
    // 100% on the left, 200% beside it: a row for each agent, a column for each status.
    for (scale, left) in [(Float(1), Float(0)), (2, 140)] {
        for (k, kind) in kinds.enumerated() {
            for (j, status) in statuses.enumerated() {
                WindowChrome.drawAgent(AgentInfo(kind: kind, status: status), on: canvas, atX: left + Float(12 + j * 30) * scale,
                                       midY: Float(14 + k * 22) * scale, scale: scale)
            }
        }
    }
    _ = sol_canvas_end(canvas.raw)
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// Draws every theme's planet, at the status bar's size at 100% and 200% and large, into a PNG, with no window.
if let flag = CommandLine.arguments.firstIndex(of: "--draw-planets"), CommandLine.arguments.indices.contains(flag + 1) {
    let planets = PlanetArt.Planet.allCases
    guard let canvas = Canvas(width: 24 + planets.count * 104, height: 190, fontPixels: 13), sol_canvas_begin(canvas.raw, TerminalPalette.chrome) >= 0 else { exit(1) }
    for (i, planet) in planets.enumerated() {
        let x = Float(12 + i * 104)
        canvas.drawPlanet(planet, UIRect(x: x, y: 10, width: 18, height: 18))
        canvas.drawPlanet(planet, UIRect(x: x + 30, y: 6, width: 36, height: 36))
        canvas.drawPlanet(planet, UIRect(x: x, y: 60, width: 96, height: 96))
        let units = Array(planet.rawValue.utf16)
        sol_canvas_draw_label(canvas.raw, x, 160, 100, 20, units, Int32(units.count), 11, 0, TerminalPalette.foreground, 0.8)
    }
    _ = sol_canvas_end(canvas.raw)
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// Draws the Quantum Moon's reading at a few moments (Solanum's mid-read, then typed out; Bells' typed out) into a PNG,
// with no window.
if let flag = CommandLine.arguments.firstIndex(of: "--draw-quantum-moon"), CommandLine.arguments.indices.contains(flag + 1) {
    guard let canvas = Canvas(width: 1500, height: 520, fontPixels: 13), sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    for (i, (bells, elapsed)) in [(false, 1.6), (false, 9.0), (true, 6.0)].enumerated() {
        guard let reading = NomaiReading.forTesting(bells: bells) else { exit(2) }
        reading.pretend(elapsed: elapsed)
        let moon = UIRect(x: Float(30 + i * 500), y: 480, width: 22, height: 26)
        canvas.drawPlanet(.quantumMoon, UIRect(x: moon.x + 2, y: moon.y + 4, width: 18, height: 18))
        reading.place(moon: moon, width: Float(500 + i * 500), scale: 1, canvas: canvas)
        reading.draw(on: canvas)
    }
    _ = sol_canvas_end(canvas.raw)
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

// Draws a page of Settings (by its name, as `appearance`) into a PNG, with no window.
// The wallpaper as a see-through window would show it, at 80%, with the tab bar's color over its top: --draw-wallpaper <png> [blur]
if let flag = CommandLine.arguments.firstIndex(of: "--draw-wallpaper"), CommandLine.arguments.indices.contains(flag + 1) {
    guard let canvas = Canvas(width: 900, height: 520, fontPixels: 13) else { exit(1) }
    var path = [UInt16](repeating: 0, count: 2048), area = [Int32](repeating: 0, count: 4), position: Int32 = 4, color: UInt32 = 0
    guard sol_wallpaper_at(100, 100, &path, 2048, &area, &position, &color) >= 0 else { exit(3) }
    let file = String(decoding: path.prefix { $0 != 0 }, as: UTF16.self)
    print("wallpaper: \(file.isEmpty ? "(none)" : file), area \(area), position \(position), color \(String(color, radix: 16))")
    let blur: Float = CommandLine.arguments.indices.contains(flag + 2) ? Float(CommandLine.arguments[flag + 2]) ?? 48 : 48
    let made = file.isEmpty ? sol_canvas_set_wallpaper(canvas.raw, nil, area[2], area[3], position, color, blur)
        : wide(file).withUnsafeBufferPointer { sol_canvas_set_wallpaper(canvas.raw, $0.baseAddress, area[2], area[3], position, color, blur) }
    print("made: \(made)")
    sol_canvas_set_opacity(canvas.raw, 0.8)
    sol_canvas_set_wallpaper_origin(canvas.raw, -200, -150)
    guard sol_canvas_begin(canvas.raw, TerminalPalette.background) >= 0 else { exit(1) }
    sol_canvas_backdrop_rect(canvas.raw, 0, 0, 900, 40, TerminalPalette.chrome)
    let text = Array("PS > the wallpaper shows through".utf16)
    sol_canvas_draw_label(canvas.raw, 20, 60, 600, 24, text, Int32(text.count), 16, 0, TerminalPalette.foreground, 1)
    guard sol_canvas_end(canvas.raw) >= 0 else { exit(1) }
    exit(canvas.savePNG(to: CommandLine.arguments[flag + 1]) ? 0 : 1)
}

if let flag = CommandLine.arguments.firstIndex(of: "--draw-settings"), CommandLine.arguments.indices.contains(flag + 2) {
    let name = CommandLine.arguments[flag + 1].lowercased()
    // The theme editor, with the picker open on the selection (which has opacity) or on red.
    // With a picture (the desktop's), the editor scrolled to show it and the card.
    if name == "theme-editor-picture" {
        var path = [UInt16](repeating: 0, count: 2048), area = [Int32](repeating: 0, count: 4), position: Int32 = 0, color: UInt32 = 0
        _ = sol_wallpaper_at(100, 100, &path, 2048, &area, &position, &color)
        let file = String(decoding: path.prefix { $0 != 0 }, as: UTF16.self)
        exit(SettingsWindow.shared.drawEditorForTesting(picking: "none", picture: file, to: CommandLine.arguments[flag + 2]) ? 0 : 1)
    }
    if name == "theme-editor" || name == "theme-editor-red" {
        exit(SettingsWindow.shared.drawEditorForTesting(picking: name == "theme-editor" ? "selection" : "ansi-1", to: CommandLine.arguments[flag + 2]) ? 0 : 1)
    }
    if name == "releases" { exit(SettingsWindow.shared.drawReleasesForTesting(to: CommandLine.arguments[flag + 2]) ? 0 : 1) }
    guard let page = SettingsWindow.Page.allCases.first(where: { "\($0)" == name }) else { exit(2) }
    exit(SettingsWindow.shared.drawPage(page, width: 900, height: 1500, to: CommandLine.arguments[flag + 2]) ? 0 : 1)
}

if let flag = CommandLine.arguments.firstIndex(of: "--fake-agent") {
    FakeAgent.run(text: CommandLine.arguments[(flag + 1)...].joined(separator: " "))
    exit(0)
}

// How fast the emulator takes output, for comparing builds: colored lines and plain ones, as a busy program prints them.
if CommandLine.arguments.contains("--bench") {
    var chunk = ""
    for i in 0..<2000 {
        chunk += i % 3 == 0 ? "\u{1b}[38;5;\(i % 200)mline \(i)\u{1b}[0m some ordinary output text that runs on for a while, plus more\r\n"
            : "  \(i): let value = compute(input, with: options) // a comment that is long enough to matter\r\n"
    }
    let bytes = Array(chunk.utf8), rounds = 120
    let terminal = Terminal(cols: 120, rows: 40, scrollbackLimit: 10000)
    let start = Date()
    for _ in 0..<rounds { bytes.withUnsafeBufferPointer { terminal.feed($0) } }
    let seconds = Date().timeIntervalSince(start), mb = Double(bytes.count * rounds) / 1_048_576
    print(String(format: "%.0f MB in %.2f s: %.0f MB/s", mb, seconds, mb / seconds))
    exit(0)
}

if CommandLine.arguments.contains("--input-probe") {
    ConPTYSelfTest.probeInput()
    exit(0)
}

if CommandLine.arguments.contains("--resize-probe") {
    ConPTYSelfTest.probeResize()
    exit(0)
}

if CommandLine.arguments.contains("--window-test") {
    // Unbuffered, so that whatever happens the log shows how far it got.
    setvbuf(stdout, nil, _IONBF, 0)
    Projects.startServer()
    exit(WindowSelfTest.runWindow())
}

// Diagnostics turned on (SOLANUM_DIAGNOSTICS=1), a line written and an address placed, the log's path printed:
// --diagnostics-probe
if CommandLine.arguments.contains("--diagnostics-probe") {
    Diagnostics.refresh()
    Diagnostics.log("probe: \(Diagnostics.place(of: unsafeBitCast(GetCurrentProcessId as @convention(c) () -> DWORD, to: UnsafeMutableRawPointer.self)))")
    print(Diagnostics.enabled ? Diagnostics.path : "off")
    Diagnostics.quitting()
    exit(0)
}

if CommandLine.arguments.contains("--restart-running") {
    exit(AppRestart.askRunningToRestart())
}

// A theme file double-clicked or a theme link clicked (registered by ThemeMarketShare): "Install it?", then installed.
if let flag = CommandLine.arguments.firstIndex(of: "--open-theme"), CommandLine.arguments.indices.contains(flag + 1) {
    exit(ThemeMarketShare.openFromCommandLine(CommandLine.arguments[flag + 1]))
}

ThemeMarketShare.registerFileTypes()
// Claude Code in a tab reaches Solanum's projects through this (each tab's shell is told its name).
Projects.startServer()
exit(TerminalWindow.runApp())
