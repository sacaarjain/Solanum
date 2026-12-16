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
    /// wrong, or nil. Where a picture or other windows show through, Direct2D rounds what it blends a little differently with
    /// part of the window clipped: `by` is how far (of 255) a color may be off there. Everywhere else it's exact.
    var worst = (off: 0, pixels: 0, x: 0...0, y: 0...0)
    func compare(by most: Int = 0, _ change: () -> Void) -> String? {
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
        func distance(_ a: UInt32, _ b: UInt32) -> Int {
            [0, 8, 16, 24].map { abs(Int((a >> UInt32($0)) & 0xFF) - Int((b >> UInt32($0)) & 0xFF)) }.max() ?? 0
        }
        let off = part.indices.filter { part[$0] != whole[$0] }, far = off.map { distance(part[$0], whole[$0]) }.max() ?? 0
        if far > worst.off || (far == worst.off && off.count > worst.pixels), let a = off.first, let b = off.last {
            let w = window.widthForTest, xs = off.map { $0 % w }
            worst = (far, off.count, (xs.min() ?? 0)...(xs.max() ?? 0), (a / w)...(b / w))
        }
        guard far > most, let first = off.first(where: { distance(part[$0], whole[$0]) > most }) else { return nil }
        let w = window.widthForTest
        let xs = off.map { $0 % w }
        return "\(off.count) pixels differ, by up to \(far), in x \(xs.min() ?? 0)...\(xs.max() ?? 0), y \(first / w)...\((off.last ?? 0) / w); the first is "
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
    func all(_ p: TerminalPane?, by most: Int = 0) -> [(String, String?)] {
        [("output", compare(by: most) { output(p) }), ("the cursor gone", compare(by: most) { window.blinkForTest() }),
         ("the cursor back", compare(by: most) { window.blinkForTest() })]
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

    // What moves or counts by itself goes on, with frames of only part between the whole ones: a worker's seconds on the
    // Agents side, and the dot of a command in a tab that isn't showing. With the keyboard (whose cursor blinks) and without.
    var project: ProjectInfo?, worker: WorkerInfo?, side: TerminalPane?, seen: [String] = [], late = 0, began = Date(), behind: Date?
    step("a worker just started, on the Agents side", {
        guard let home, let i = window.panes.firstIndex(where: { $0 === home }) else { return }
        window.newTab()
        side = window.activePane
        window.selectTab(i)
        let g = TabGroup(color: .blue)
        g.name = "Part"
        home.group = g
        side?.group = g
        home.agentForTest = AgentInfo(kind: .claude, status: .done)
        side?.agentForTest = AgentInfo(kind: .claude, status: .working)
        Projects.devFrozenLive = true
        let p = ProjectInfo(lead: home, name: "Part", folder: folder, group: g, ownsGroup: true)
        worker = WorkerInfo(name: "w1", task: "Count", pane: side)
        p.workers = [worker].compactMap { $0 }
        project = p
        ProjectBook.add(p)
        window.setSidebarMode(.agents)
        window.agentsChanged()
    }, done: { side?.atPrompt == true && window.activePane === home && !window.agentRail.drawnCounts.isEmpty })
    for on in [true, false] {
        let how = on ? "with the keyboard" : "without the keyboard"
        step("a worker's seconds count, \(how)", {
            _ = SendMessageW(window.hwnd, on ? Win.WM_SETFOCUS : Win.WM_KILLFOCUS, 0, 0)
            (seen, late, began) = ([], 0, Date())
        }, done: {
            // Looked at as each tick ends: what's drawn may be a second behind, no more.
            guard let worker else { return false }
            let now = AgentRailStatus.elapsed(worker.started), before = AgentRailStatus.elapsed(worker.started, now: Date().addingTimeInterval(-1))
            let drawn = window.agentRail.drawnCounts.first ?? "nothing"
            if seen.last != drawn { seen.append(drawn) }
            if drawn != now, drawn != before { late += 1 }
            guard Date().timeIntervalSince(began) >= 4 else { return false }
            if late > 0 || seen.count < 4 { print("    drew \(seen), \(late) times more than a second late"); (seen, late, began) = ([], 0, Date()); return false }
            return true
        })
        step("a command's dot in a tab not showing, \(how)", {
            // (A plain terminal's tab has the dot; one with an agent shows the agent's state.)
            side?.agentForTest = nil
            window.redrawNowForTest()
            side?.feedForTest("\u{1b}]133;A\u{07}PS> \u{1b}]133;B\u{07}build\r\n\u{1b}]133;C\u{07}\r\n")
            behind = window.showsTabsAsTheyAreForTest ? nil : Date()
        }, done: {
            guard behind != nil, window.showsTabsAsTheyAreForTest else { return false }
            side?.feedForTest("\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}PS> \u{1b}]133;B\u{07}")
            side?.agentForTest = AgentInfo(kind: .claude, status: .working)
            return true
        })
    }
    step("the worker gone", {
        Projects.devFrozenLive = false
        for p in [home, side] { p?.agentForTest = nil }
        if let project { ProjectBook.remove(project) }
        (project, worker) = (nil, nil)
        home?.group = nil
        if let side { window.closePane(side) }
        side = nil
        window.setSidebarMode(.files)
        window.agentsChanged()
        _ = SendMessageW(window.hwnd, Win.WM_SETFOCUS, 0, 0)
    }, done: { window.sidebarMode == .files && window.activePane === home })

    // A Lead's chat: what the pointer lights in it (a row of "Needs you", a message's Reply) is drawn with its card alone.
    let chatSource = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("scripts").appendingPathComponent("parity").appendingPathComponent("chat-workers.jsonl").path
    step("a Lead's chat with questions waiting", {
        guard let home else { return }
        home.chat.devPath = chatSource
        home.chat.devStatus = .done
        home.chat.chosen = true
        home.chat.update()
        home.chat.readNow()
        home.chat.needs.open = true
        window.redrawNowForTest()
        if let r = home.chat.hits.last(where: { $0.id == "need.0" })?.rect { window.hover(r) }
    }, done: {
        window.redrawNowForTest()
        return home?.chat.thumb == 0 && home?.chat.hover == "need.0" && !window.agentsPill.isAnimating
    })
    same("the pointer over its questions and its messages") {
        guard let chat = home?.chat else { return [("the chat", "isn't there")] }
        func over(_ r: UIRect?) -> String? { r.map { r in compare { window.hover(r) } } ?? "nowhere to point" }
        let row = chat.hits.last { $0.id == "need.1" }?.rect
        let message = chat.placedPieces.last { $0.worker == "bump-deps" && $0.id.hasPrefix("w-a") }.map { p in
            UIRect(x: chat.contentOrigin.x + 40, y: chat.contentOrigin.y + p.y, width: 60, height: p.h)
        }
        return [("a row", over(row)), ("a message", over(message)), ("the first row", over(chat.hits.last { $0.id == "need.0" }?.rect))]
    }
    step("the chat put away", {
        guard let chat = home?.chat else { return }
        chat.needs.open = false
        (chat.devPath, chat.devStatus, chat.chosen) = (nil, nil, false)
        chat.update()
    }, done: {
        // (Its header goes once its Claude Code has been gone a moment.)
        home?.chat.update()
        return home?.chat.shown == false && home?.chat.running == false
    })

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

    // Output drawn at its own pace (TerminalWindow.panePrinted). Handed over as the reading thread does, from another one.
    var rounds: [Double] = [], sent: Date?, round = 0
    func pour(_ p: TerminalPane?, last: String, seconds: Double) {
        sent = nil
        guard let p else { return }
        let window = window
        DispatchQueue.global().async {
            let start = Date()
            var n = 0
            while Date().timeIntervalSince(start) < seconds {
                n += 1
                p.receiveForTest("\u{1b}[3\(n % 7 + 1)mpouring \(n)\u{1b}[0m out of a program that doesn't stop\r\n")
                Thread.sleep(forTimeInterval: 0.001)
            }
            let at = Date()
            p.receiveForTest(last + "\r\n")
            window.runOnWindowThreadPublic { sent = at }
        }
    }
    func pourRound() {
        round += 1
        home?.awaitedForTest = ("the last line \(round)", nil)
        pour(home, last: "the last line \(round)", seconds: 0.4)
    }
    for full in [false, true] {
        step("the last line of a lot of output shows promptly, without the keyboard\(full ? ", in a full-screen program" : "")", {
            if full { home?.feedForTest("\u{1b}[?1049h\u{1b}[H") }
            _ = SendMessageW(window.hwnd, Win.WM_KILLFOCUS, 0, 0)
            rounds = []
            pourRound()
        }, done: {
            guard let at = sent, let drawn = home?.awaitedForTest?.drawn else { return false }
            rounds.append(drawn.timeIntervalSince(at) * 1000)
            guard rounds.count >= 7 else { pourRound(); return false }
            home?.awaitedForTest = nil
            if full { home?.feedForTest("\u{1b}[?1049l") }
            print("    on screen after " + rounds.map { String(format: "%.0f", $0) }.joined(separator: ", ") + " ms")
            // (The middle one: this machine stalls now and then.)
            return rounds.sorted()[rounds.count / 2] <= 50
        })
    }
    var ticks = 0, kept = 0, fed: Date?, frames = 0
    step("another terminal, and the window's timers, while one prints", {
        (ticks, kept, fed, frames) = (0, 0, nil, window.paints)
        pour(other, last: "done pouring", seconds: 1.5)
    }, done: {
        guard sent == nil else {
            print("    \(ticks) ticks, \(kept) of them with the other's last output drawn; \(window.paints - frames) frames")
            _ = SendMessageW(window.hwnd, Win.WM_SETFOCUS, 0, 0)
            return ticks >= 8 && kept >= ticks - 2
        }
        ticks += 1
        if let fed, let home, home.drawnForTest >= fed { kept += 1 }
        fed = Date()
        output(home)
        return false
    })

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
            for (what, wrong) in all(home, by: 2) { out.append(("\(name), \(what)", wrong)) }
            out.append(("\(name), the other column", compare(by: 2) { output(other) }))
            func say(_ what: String) {
                print("    over \(name), \(what): off by \(worst.off) of 255 at most, \(worst.pixels) pixels in x \(worst.x), y \(worst.y)")
                worst = (0, 0, 0...0, 0...0)
            }
            say("one frame alone")
            // A run of them doesn't get further from the whole one: each is drawn from nothing.
            out.append(("\(name), 20 in a row", compare(by: 2) {
                for k in 0..<20 {
                    if k % 2 == 0 { output(home) } else { output(other) }
                    UpdateWindow(window.hwnd)
                }
            }))
            say("after 20 in a row")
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
