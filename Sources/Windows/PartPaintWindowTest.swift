import CCanvas
import Foundation
import WinSDK

/// The window test's "part:" steps: a change inside a terminal draws only that terminal's card, over the last frame, and
/// what's then on the window is, pixel for pixel, what drawing all of it leaves. (Read back from the window's own target:
/// that's where frames of only part are drawn, a bitmap having no last frame to draw over.)
func partPaintWindowTest(window: TerminalWindow) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("part: " + name, action, done)) }
    let settings = AppSettings.shared, folder = NSTemporaryDirectory() + "solanum-part-\(GetCurrentProcessId())"
    let keys = ["background-opacity", "see-through", "pill-placement"]
    var was: [String?] = [], home: TerminalPane?, other: TerminalPane?, leftWas = false

    /// Makes `change`, which must draw a terminal alone, and compares that with the whole window drawn after it. What's
    /// wrong, or nil.
    func compare(_ change: () -> Void) -> String? {
        ScrollBars.timeForTest = Date()
        defer { ScrollBars.timeForTest = nil }
        window.redrawNowForTest()
        guard let before = window.pixelsForTest() else { return "the window can't be read" }
        let parts = window.terminalPaints, all = window.paints
        change()
        UpdateWindow(window.hwnd)
        guard window.terminalPaints > parts, window.paints - all == window.terminalPaints - parts else {
            return "drew \(window.paints - all) frames, \(window.terminalPaints - parts) of them a terminal alone (\(window.wholeFrameReasonForTest))"
        }
        guard let part = window.pixelsForTest() else { return "the part can't be read" }
        window.redrawNowForTest()
        guard let whole = window.pixelsForTest() else { return "the whole can't be read" }
        if part == before { return "nothing changed" }
        guard let first = part.indices.first(where: { part[$0] != whole[$0] }) else { return nil }
        let w = window.widthForTest, off = part.indices.filter { part[$0] != whole[$0] }
        let xs = off.map { $0 % w }
        return "\(off.count) pixels differ, in x \(xs.min() ?? 0)...\(xs.max() ?? 0), y \(first / w)...\((off.last ?? 0) / w); the first is "
            + "\(String(part[first], radix: 16)) drawn alone, \(String(whole[first], radix: 16)) in a whole frame"
    }
    /// A step that's right once every one of `cases` is, at once (something still moving from before is waited out).
    func same(_ name: String, _ cases: @escaping () -> [(String, String?)]) {
        var said = ""
        step(name, done: {
            let wrong = cases().compactMap { c in c.1.map { "\(c.0): \($0)" } }.joined(separator: "; ")
            if !wrong.isEmpty, wrong != said { print("    \(wrong)") }
            said = wrong
            return wrong.isEmpty
        })
    }
    /// Output: text in colors, over what's there.
    var lines = 0
    func output(_ p: TerminalPane?) {
        lines += 1
        p?.feedForTest("\u{1b}[\(3 + lines % 9);4H\u{1b}[1;3\(1 + lines % 7)mpart \(lines)\u{1b}[0m and \u{1b}[4\(1 + lines % 6)m the rest \u{1b}[0m jumps")
    }
    func all(_ p: TerminalPane?) -> [(String, String?)] {
        [("output", compare { output(p) }), ("the cursor gone", compare { window.blinkForTest() }), ("the cursor back", compare { window.blinkForTest() })]
    }

    step("a terminal with text in it", {
        was = keys.map { settings.file[$0] }
        leftWas = window.currentLayout.leftWidth > 0
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        window.newTab()
        home = window.activePane
        window.showLeftSidebarForTest(true)
        _ = SendMessageW(window.hwnd, Win.WM_SETFOCUS, 0, 0)
    }, done: { home?.atPrompt == true && !ScrollBars.isAnimating && window.notices.isEmpty })
    step("filled", {
        home?.feedForTest("\u{1b}[2J\u{1b}[H" + (0..<20).map { "line \($0) \u{1b}[3\($0 % 8)mof some text\u{1b}[0m" }.joined(separator: "\r\n"))
    }, done: { true })
    same("output and the cursor") { all(home) }
    same("a selection") {
        var wrong: String? = "no drag"
        home?.drag(fromCol: 2, fromRow: 2, toCol: 16, toRow: 6) { move in wrong = compare(move) }
        return [("selecting", wrong)]
    }
    same("output that scrolls, with its scrollbar showing") {
        [("scrolled", compare { home?.feedForTest("\u{1b}[99;1H" + (0..<60).map { "more \($0)" }.joined(separator: "\r\n")) })]
    }
    step("an agent there", {
        home?.agentForTest = AgentInfo(kind: .claude, status: .working)
        AgentsRunning.shared.refresh()
        window.redrawNowForTest()
    }, done: { window.showsAgentsPill && !PromptChangesPanel.frosted.isEmpty })
    same("its pill over the terminal, frosted") { all(home) }
    same("the edge strip beside it") {
        settings.set("pill-placement", "edge")
        defer { settings.remove("pill-placement") }
        return all(home)
    }
    step("the agent gone", {
        home?.agentForTest = nil
        AgentsRunning.shared.refresh()
        window.redrawNowForTest()
    }, done: { PromptChangesPanel.frosted.isEmpty })

    let notes = folder + "\\notes.txt"
    step("a file above the terminal", {
        try? (0..<40).map { "a line of the file, \($0)" }.joined(separator: "\n").write(toFile: notes, atomically: true, encoding: .utf8)
        if let home { window.showFile(notes, in: home, focus: false) }
    }, done: { home?.editors.isEmpty == false && home?.editorFocused == false })
    same("output and the cursor under it") { all(home) }
    step("the file closed", {
        if let home, let panel = home.editors.last?.panel { window.closeEditor(panel, in: home) }
    }, done: { home?.editors.isEmpty == true })

    step("split in two", {
        // (Two columns beside a sidebar are narrow here; too narrow a terminal is never drawn alone.)
        window.showLeftSidebarForTest(false)
        window.splitRight()
        other = window.activePane
    }, done: { window.isSplit && other?.atPrompt == true && other !== home && !ScrollBars.isAnimating })
    same("split: each column, and both at once") {
        all(other) + [("the other column", compare { output(home) }), ("both", compare { output(home); output(other) })]
    }

    let picture = folder + "\\behind.png"
    step("a picture for the theme", {
        guard let canvas = Canvas(width: 640, height: 400, fontPixels: 15), sol_canvas_begin(canvas.raw, 0x203040) >= 0 else { return }
        let colors: [UInt32] = [0xFF8040, 0x40C0FF, 0x90E060]
        for i in 0..<12 {
            let x = Float(i * 55), y = Float(40 + i * 29 % 340)
            sol_canvas_fill_ellipse(canvas.raw, x, y, 46, 46, colors[i % 3], 1)
        }
        _ = sol_canvas_end(canvas.raw)
        _ = canvas.savePNG(to: picture)
    }, done: { FileManager.default.fileExists(atPath: picture) })
    same("over a theme's picture and gradient, the wallpaper and other windows") {
        var out: [(String, String?)] = []
        func each(_ name: String) {
            for (what, wrong) in all(home) { out.append(("\(name), \(what)", wrong)) }
            out.append(("\(name), the other column", compare { output(other) }))
        }
        var theme = settings.theme.with(background: "#32080E", background2: .some("#000000"))
        theme.image = ThemeImage(file: picture, blur: 17, tint: 0.5)
        settings.setThemeDraft((settings.themeName, theme))
        each("the picture")
        settings.setThemeDraft(nil)
        for (name, through) in [("the wallpaper", "wallpaper"), ("other windows", "windows")] {
            settings.set("background-opacity", "0.9")
            settings.set("see-through", through)
            each(name)
        }
        for key in ["background-opacity", "see-through"] { settings.remove(key) }
        return out
    }

    step("(done)", {
        for (key, value) in zip(keys, was) { if let value { settings.set(key, value) } else { settings.remove(key) } }
        _ = SendMessageW(window.hwnd, Win.WM_KILLFOCUS, 0, 0)
        window.showLeftSidebarForTest(leftWas)
        for p in [other, home] { if let p { window.closePane(p) } }
        (home, other) = (nil, nil)
        try? FileManager.default.removeItem(atPath: folder)
    }, done: { !window.isSplit })
    return steps
}
