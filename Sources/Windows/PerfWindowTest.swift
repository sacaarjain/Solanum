import CCanvas
import Foundation
import WinSDK

/// The window test's "perf:" steps (WindowSelfTest runs them last): what the window costs at rest with several tabs, what
/// heavy output and a long chat cost, and whether what's opened and closed many times over is let go. The numbers are
/// printed as "PERF" lines, to set beside another run's: a CI machine's times vary, so only what can't vary is checked.
func perfWindowTest(window: TerminalWindow) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("perf: " + name, action, done)) }
    func say(_ what: String, _ numbers: String) { print("    PERF \(what): \(numbers)") }
    func f(_ v: Double, _ digits: Int = 2) -> String { String(format: "%.\(digits)f", v) }
    func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
    /// Runs `body` `n` times: milliseconds each, on the clock and of this thread's own work.
    func time(_ n: Int, _ body: () -> Void) -> String {
        let t = now(), u = sol_usage().threadMs
        for _ in 0..<n { body() }
        let wall = (now() - t) / Double(n), cpu = (sol_usage().threadMs - u) / Double(n)
        return "\(f(wall, 3)) ms each, \(f(cpu, 3)) of its thread's"
    }
    /// A whole frame's pieces, over `n` of them: each piece's milliseconds on the clock and of this thread's own work, what
    /// it asked Direct2D for drawn before the next began. (Far more on the clock is waiting for the last frame.)
    func pieces(_ name: String, _ n: Int) {
        FrameTimes.start()
        for _ in 0..<n { window.redrawNowForTest() }
        FrameTimes.on = false
        say("pieces of \(name)", FrameTimes.pieces.map { "\($0.name) \(f($0.ms / Double(n), 3)) (\(f($0.cpu / Double(n), 3)))" }.joined(separator: "; "))
    }
    func feed(_ p: TerminalPane?, _ text: String) { if let p { Array(text.utf8).withUnsafeBufferPointer { p.terminal.feed($0) } } }
    func select(_ p: TerminalPane?) { if let p, let i = window.panes.firstIndex(where: { $0 === p }) { window.selectTab(i) } }

    let folder = NSTemporaryDirectory() + "solanum-perf-\(GetCurrentProcessId())"
    let tabs = 8
    var home: TerminalPane?, extra: [TerminalPane] = []

    // MARK: At rest

    var start = now(), usage = sol_usage(), paints = 0, terminalPaints = 0, spins = 0, programs = 0
    func mark() {
        start = now()
        usage = sol_usage()
        paints = window.paints + window.spinnerPaints + window.statusBarPaints
        terminalPaints = window.terminalPaints
        spins = window.spinnerPaints
        programs = HiddenProcess.started
    }
    /// `seconds` since `mark` with nothing done to the window, and what it did meanwhile.
    func rest(_ name: String, seconds: Double) -> Bool {
        let t = (now() - start) / 1000
        guard t >= seconds else { return false }
        let u = sol_usage()
        say("rest, \(name)", "\(f(Double(window.paints + window.spinnerPaints + window.statusBarPaints - paints) / t)) paints/s; window thread "
            + "\(f((u.threadMs - usage.threadMs) / t)) ms/s; process \(f((u.processMs - usage.processMs) / t)) ms/s; "
            + "\(HiddenProcess.started - programs) programs started in \(f(t, 1)) s")
        return true
    }
    /// The window told it has the keyboard, or hasn't, without taking it: its cursor blinks.
    func focus(_ on: Bool) { _ = SendMessageW(window.hwnd, on ? Win.WM_SETFOCUS : Win.WM_KILLFOCUS, 0, 0) }

    step("\(tabs) tabs", {
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        home = window.activePane
        while window.panes.count < tabs {
            window.newTab()
            extra.append(window.activePane)
        }
        window.showLeftSidebarForTest(true)
    }, done: { window.panes.allSatisfy { $0.atPrompt } })
    step("at rest, behind other windows", {
        focus(false)
        mark()
    }, done: { rest("\(tabs) tabs", seconds: 8) })
    step("at rest, with the keyboard", {
        focus(true)
        mark()
    }, done: { rest("\(tabs) tabs, the keyboard", seconds: 8) })
    step("at rest, four agents working or done", {
        focus(false)
        for (i, p) in extra.prefix(4).enumerated() { p.agentForTest = AgentInfo(kind: .claude, status: i % 2 == 0 ? .working : .done) }
        mark()
    }, done: { rest("four agents", seconds: 6) })
    step("minimized", {
        extra.forEach { $0.agentForTest = nil }
        window.pressCaptionButtonForTest(.minimize)
        mark()
    }, done: { window.isMinimizedForTest && rest("minimized", seconds: 10) })
    step("shown again", { window.showWithoutActivatingForTest() }, done: { !window.isMinimizedForTest })
    step("the timer's tick", {
        // (The tick tells the test too, which mustn't go round again from in here.)
        let tell = window.onTick
        window.onTick = nil
        say("tick, \(tabs) tabs", time(100) { _ = SendMessageW(window.hwnd, Win.WM_TIMER, 1, 0) })
        say("agents looked over", time(100) { AgentsRunning.shared.refresh() })
        window.onTick = tell
    }, done: { true })

    // MARK: Output

    /// A screen of text in many colors, as a compiler or `ls` prints.
    let colored = (0..<120).map { i in
        (0..<12).map { k in "\u{1b}[\(k % 3 == 0 ? "1;" : "")\(31 + (i + k) % 7)mword\(i * k % 97)\u{1b}[0m some" }.joined(separator: " ")
    }.joined(separator: "\r\n")
    step("a frame drawn", {
        select(home)
        window.redrawNowForTest()
        say("frame, a prompt", time(60) { window.redrawNowForTest() })
        feed(home, "\u{1b}[2J\u{1b}[H" + colored)
        say("frame, full of colors", time(60) { window.redrawNowForTest() })
        pieces("a frame, full of colors", 40)
        // The same terminal in frames of it alone, as output and the cursor's blink have it.
        func alone(_ name: String, _ change: () -> Void) {
            let frames = window.paints, parts = window.terminalPaints
            say("frame, \(name)", time(60) {
                change()
                UpdateWindow(window.hwnd)
            } + "; \(window.terminalPaints - parts) of \(window.paints - frames) drew the terminal alone")
        }
        alone("a line of output") { home?.feedForTest("\u{1b}[12;3H\u{1b}[1;32moutput\u{1b}[0m \(window.paints)") }
        alone("the cursor's blink") { window.blinkForTest() }
        // As the steam and a GIF in it have it, 12 to 20 times a second.
        say("frame, the status bar alone", time(60) { window.repaintStatusBarForTest() })
        if let t = home?.terminal, let canvas = Canvas(width: 1200, height: 900, fontPixels: 15) {
            let renderer = TerminalRenderer(canvas: canvas, terminal: t)
            var ended = 0.0
            let all = time(60) {
                _ = sol_canvas_begin(canvas.raw, TerminalPalette.background)
                renderer.drawContents()
                let t = now()
                _ = sol_canvas_end(canvas.raw)
                ended += now() - t
            }
            say("terminal alone, \(t.cols)x\(t.rows), on a bitmap", all + "; \(f(ended / 60, 3)) of it Direct2D's end")
        }
    }, done: { true })
    step("the emulator alone", {
        // 4 MB fed to a terminal of its own, with no window or shell, in pieces as the reading thread hands them over: as
        // it is, and a character at a time, as before runs of plain text went in in one go (Terminal.printASCII). The
        // line-drawing character set turns those off and changes nothing below "_", so the text is in capitals. The two
        // take turns, so how fast this machine is doesn't matter.
        func bytes(_ block: String) -> [UInt8] {
            let b = Array((block + "\r\n").utf8)
            return Array(repeating: b, count: 4 * 1_048_576 / b.count).flatMap { $0 }
        }
        func feeding(_ all: [UInt8], runs: Bool) -> Double {
            let t = Terminal(cols: 120, rows: 30, scrollbackLimit: 10_000)
            Array((runs ? "\u{1b}(B" : "\u{1b}(0").utf8).withUnsafeBufferPointer { t.feed($0) }
            let start = now()
            all.withUnsafeBufferPointer { b in
                var i = 0
                while i < b.count {
                    let end = min(i + 16_384, b.count)
                    t.feed(UnsafeBufferPointer(rebasing: b[i..<end]))
                    i = end
                }
            }
            return now() - start
        }
        let plain = (0..<120).map { i in (0..<12).map { "WORD\(i * $0 % 97) SOME" }.joined(separator: " ") }.joined(separator: "\r\n")
        let inColor = (0..<120).map { i in
            (0..<12).map { k in "\u{1b}[\(k % 3 == 0 ? "1;" : "")\(31 + (i + k) % 7)mWORD\(i * k % 97)\u{1b}[0m SOME" }.joined(separator: " ")
        }.joined(separator: "\r\n")
        for (name, text) in [("in colors", bytes(inColor)), ("plain", bytes(plain))] {
            var with: [Double] = [], without: [Double] = []
            for round in 0..<6 {
                let a = feeding(text, runs: round % 2 == 0), b = feeding(text, runs: round % 2 != 0)
                with.append(round % 2 == 0 ? a : b)
                without.append(round % 2 == 0 ? b : a)
            }
            func list(_ v: [Double]) -> String { "\(f(v.sorted()[v.count / 2], 0)) ms (\(f(v.min() ?? 0, 0)) to \(f(v.max() ?? 0, 0)))" }
            say("emulator alone, 4 MB \(name)", "\(list(with)) with runs of plain text in one go; \(list(without)) a character at a time")
        }
    }, done: { true })
    let big = folder + "\\big.txt"
    var megabytes = 0.0
    step("4 MB printed", {
        let block = colored.replacingOccurrences(of: "\r\n", with: "\n") + "\n"
        let text = String(repeating: block, count: 4 * 1_048_576 / block.utf8.count)
        megabytes = Double(text.utf8.count) / 1_048_576
        try? text.write(toFile: big, atomically: true, encoding: .utf8)
        home?.pressEnter()
        home?.type("cmd /c type \"\(big)\"; echo perf-printed")
        home?.pressEnter()
        mark()
    }, done: {
        guard let home, home.atPrompt, ("\n" + home.logicalText).contains("\nperf-printed") else { return false }
        let t = now() - start, u = sol_usage()
        say("output", "\(f(megabytes, 1)) MB in \(f(t / 1000)) s; window thread \(f(u.threadMs - usage.threadMs, 0)) ms, process \(f(u.processMs - usage.processMs, 0)) ms, "
            + "\(window.paints - paints + window.spinnerPaints + window.statusBarPaints) frames, \(window.terminalPaints - terminalPaints) of them the terminal alone")
        return true
    })

    // MARK: A long chat

    let transcript = folder + "\\chat.jsonl"
    var chat: ChatController? { home?.chat }
    step("a long conversation shown as a chat", {
        var lines: [String] = []
        for i in 0..<600 {
            let code = (0..<12).map { "let value\($0) = compute(\(i), \($0))" }.joined(separator: "\\n")
            lines.append(###"{"type":"user","uuid":"p-u\###(i)","message":{"content":"Message \###(i): look at the parser again, and say what changed since the last time you read it."}}"###)
            lines.append(###"{"type":"assistant","uuid":"p-a\###(i)","message":{"model":"claude-opus-5-5","content":[{"type":"text","text":"## Part \###(i)\n\nThe **parser** reads `token \###(i)` before it has the length, so a short read gives *nothing at all* and the caller waits for more than will come.\n\n- First the length, then the bytes\n- Then the checksum, number \###(i), over both\n- Nothing else moves\n\n```swift\n\###(code)\n```\n\nThat leaves the rest as it was, \###(i) lines of it, and the tests pass."}]}}"###)
            lines.append(###"{"type":"assistant","uuid":"p-t\###(i)","message":{"content":[{"type":"tool_use","id":"p-c\###(i)","name":"Bash","input":{"command":"swift test --filter Part\###(i)","description":"Run the tests"}}]}}"###)
            lines.append(###"{"type":"user","uuid":"p-r\###(i)","message":{"content":[{"type":"tool_result","tool_use_id":"p-c\###(i)","content":"Executed \###(i) tests, with 0 failures"}]}}"###)
        }
        try? (lines.joined(separator: "\n") + "\n").write(toFile: transcript, atomically: true, encoding: .utf8)
        guard let chat else { return }
        chat.devPath = transcript
        chat.chosen = true
        chat.update()
        say("chat, transcript read", time(1) { chat.readNow() })
    }, done: { chat?.shown == true && (chat?.items.count ?? 0) > 1000 })
    // The same length of a Lead's chat with three workers: each reply about one or two of them, in their colors.
    step("a Lead's long conversation with its workers", {
        guard let chat else { return }
        let names = ["fix-login", "csv-export", "bump-deps"]
        var lines: [String] = []
        for i in 0..<600 {
            let a = names[i % 3], b = names[(i + 1) % 3]
            lines.append(###"{"type":"user","uuid":"l-u\###(i)","message":{"content":"[Solanum] A worker finished:\n\n\###(a) finished its turn (6 min).\nBranch solanum/\###(a): 2 commits; 3 files changed, 42 insertions(+), 7 deletions(-).\nIts commits merge cleanly into your main.\nIts last message:\n> Part \###(i) is done, as \###(b) needed."}}"###)
            lines.append(###"{"type":"assistant","uuid":"l-a\###(i)","message":{"model":"claude-opus-5-5","content":[{"type":"text","text":"Part \###(i) is in, and two things need your answer:\n\n1. **\###(a):** Should an empty name \###(i) show an error, or just do nothing? It shows an error now.\n2. **\###(b):** Do you want a setting for the user's own format?\n\n\###(a) and \###(b) both changed `Session\###(i).swift`, so I'll merge them one after the other."}]}}"###)
            lines.append(###"{"type":"assistant","uuid":"l-t\###(i)","message":{"content":[{"type":"tool_use","id":"l-c\###(i)","name":"mcp__solanum__worker_diff","input":{"name":"\###(a)"}}]}}"###)
            lines.append(###"{"type":"user","uuid":"l-r\###(i)","message":{"content":[{"type":"tool_result","tool_use_id":"l-c\###(i)","content":"\###(i) lines"}]}}"###)
        }
        let file = folder + "\\lead.jsonl"
        try? (lines.joined(separator: "\n") + "\n").write(toFile: file, atomically: true, encoding: .utf8)
        chat.devPath = file
        say("workers' chat, transcript read", time(1) { chat.readNow() })
        chat.layouts = [:]
        chat.shownCount = 100_000
        say("workers' chat, all laid out", time(1) { window.redrawNowForTest() })
        say("workers' chat, a frame with all", time(20) { window.redrawNowForTest() })
        say("workers' chat, a frame scrolled", time(20) {
            chat.fromBottom += 400
            chat.scrollTarget = chat.fromBottom
            window.redrawNowForTest()
        })
        chat.fromBottom = 0
        chat.scrollTarget = 0
        chat.shownCount = 150
        chat.devPath = transcript
        chat.readNow()
    }, done: { chat?.workers.colors.isEmpty == true && (chat?.items.count ?? 0) > 1000 })
    step("the chat drawn", {
        guard let chat else { return }
        chat.layouts = [:]
        say("chat, its latest \(chat.shownCount) of \(chat.items.count) laid out", time(1) { window.redrawNowForTest() })
        say("chat, a frame", time(40) { window.redrawNowForTest() })
        pieces("a frame, the chat", 20)
        chat.shownCount = 100_000
        say("chat, all laid out", time(1) { window.redrawNowForTest() })
        say("chat, a frame with all", time(20) { window.redrawNowForTest() })
        chat.layouts = [:]
        say("chat, all laid out again (another width)", time(1) { window.redrawNowForTest() })
        say("chat, a frame scrolled", time(20) {
            chat.fromBottom += 400
            chat.scrollTarget = chat.fromBottom
            window.redrawNowForTest()
        })
        chat.fromBottom = 0
        chat.scrollTarget = 0
        chat.shownCount = 150
        chat.devStatus = .working
    }, done: { chat?.busy != nil })
    // Its flower keeps turning all the while (about 20 times a second here; a slower machine's leave is wide).
    for on in [false, true] {
        step("the chat while Claude works, \(on ? "with" : "without") the keyboard", {
            focus(on)
            mark()
        }, done: { rest("a chat working\(on ? ", the keyboard" : "")", seconds: 6) && window.spinnerPaints - spins >= 30 })
    }

    // MARK: What's let go

    /// What's held, to set beside the same later.
    var held = sol_usage()
    func images() -> Double { Double(sol_canvas_image_bytes(window.canvas.raw)) / 1_048_576 }
    var heldImages = 0.0
    func hold() {
        window.redrawNowForTest()
        held = sol_usage()
        heldImages = images()
    }
    func grew(_ what: String) {
        window.redrawNowForTest()
        let u = sol_usage()
        say("kept after \(what)", "handles \(Int(u.handles) - Int(held.handles)), GDI \(Int(u.gdi) - Int(held.gdi)), USER \(Int(u.user) - Int(held.user)), private "
            + "\(f((Double(u.privateBytes) - Double(held.privateBytes)) / 1_048_576, 1)) MB, pictures \(f(images() - heldImages, 1)) MB")
    }
    /// Time for what was closed to be gone.
    func settled(_ seconds: Double = 1.5) -> Bool { now() - start >= seconds * 1000 }

    let pictures = 24
    step("pictures made", {
        chat?.devStatus = nil
        for i in 1...pictures {
            guard let canvas = Canvas(width: 1600, height: 1000, fontPixels: 15), sol_canvas_begin(canvas.raw, 0x203040) >= 0 else { return }
            sol_canvas_fill_rect(canvas.raw, Float(i * 30), 100, 400, 300, 0xFF8040, 1)
            _ = sol_canvas_end(canvas.raw)
            _ = canvas.savePNG(to: folder + "\\\(i).png")
        }
        mark()
    }, done: { settled(1) })
    step("\(pictures) pictures in the chat's box, and gone", {
        guard let chat else { return }
        hold()
        for i in 1...pictures {
            chat.addPicture(folder + "\\\(i).png")
            window.redrawNowForTest()
            chat.removePicture(0)
        }
        mark()
    }, done: {
        guard settled(), chat?.pictures.isEmpty == true else { return false }
        grew("\(pictures) pictures in the chat's box")
        return true
    })
    step("the chat put away", {
        chat?.chosen = false
        chat?.devPath = nil
        chat?.update()
    }, done: { chat?.shown == false })
    step("\(pictures) pictures in Claude Code's screen, one after another", {
        hold()
        ClaudeImages.testing = ("perf-session", folder)
        home?.agentForTest = AgentInfo(kind: .claude, status: .done)
        for i in 1...pictures {
            feed(home, "\u{1b}[2J\u{1b}[H\u{1b}]133;A\u{07}PS> \u{1b}]133;B\u{07}claude\r\n\u{1b}]133;C\u{07}\r\n\u{276F} uh what [Image #\(i)]\r\n  \u{23BF}  [Image #\(i)]\r\n\r\n\r\n\r\n\u{25CF} Seen\r\n")
            window.redrawNowForTest()
        }
        say("pictures drawn in the last screen", "\(home?.pictureRectsForTest.count ?? 0)")
        home?.agentForTest = nil
        ClaudeImages.testing = nil
        feed(home, "\u{1b}[2J\u{1b}[H")
        mark()
    }, done: {
        guard settled(3) else { return false }
        grew("\(pictures) pictures in Claude Code's screen")
        return true
    })

    struct Weak { weak var pane: TerminalPane? }
    var closed: [Weak] = [], opened: [TerminalPane] = []
    for round in 0...3 {
        // The first round only warms up: what's made once and kept comes with it.
        step("five tabs opened (\(round))", {
            if round == 1 { hold() }
            for _ in 0..<5 {
                window.newTab()
                opened.append(window.activePane)
            }
        }, done: { opened.allSatisfy { $0.atPrompt } })
        step("and closed (\(round))", {
            closed += opened.map { Weak(pane: $0) }
            let ids = opened.map(\.id)
            opened = []
            for id in ids { if let i = window.panes.firstIndex(where: { $0.id == id }) { window.closeTab(i) } }
        }, done: { window.panes.count == tabs })
    }
    step("the tabs gone", { mark() }, done: {
        guard settled(3) else { return false }
        grew("15 tabs")
        let left = closed.filter { $0.pane != nil }.count
        say("tabs closed and still in memory", "\(left) of \(closed.count)")
        return left == 0
    })

    let server = WebPagesTestServer(replies: ["/": .init(type: "text/html; charset=utf-8", body: "<!doctype html><title>Perf</title><h1>Perf</h1>")])
    var sites: [WebSite] = []
    var web: WebPagesPanel? { home?.editors.lazy.compactMap { $0.panel as? WebPagesPanel }.first }
    step("a site for the pages", {
        select(home)
        WindowsExtensions.install(WindowsExtensions.webPages.id)
        sites = WebPagesStore.sites
        _ = WebPagesStore.update { $0 = [WebSite(id: "perf-site", name: "Perf", url: server?.url ?? "")] }
    }, done: { server != nil })
    if WebPagesView.runtimeVersion != nil {
        for round in 0...5 {
            step("a web page opened (\(round))", {
                // Another page stays open, so the browser's processes stay too and only each page's own is counted.
                if round == 1 { window.showWebPages(site: "perf-site", in: extra.last, focus: false) }
                if let home { window.showWebPages(site: "perf-site", in: home, focus: false) }
            }, done: { web?.isReady == true })
            step("and closed (\(round))", {
                if let home, let web { window.closeEditor(web, in: home) }
                mark()
            }, done: {
                guard web == nil, settled(1) else { return false }
                if round == 1 { hold() }
                if round == 5 { grew("4 web pages") }
                return true
            })
        }
        step("the other page closed", {
            if let tab = extra.last, let other = tab.editors.first(where: { $0.panel is WebPagesPanel })?.panel { window.closeEditor(other, in: tab) }
        }, done: { extra.last?.editors.isEmpty == true })
    }

    weak var file: FileEditorPanel?
    step("files, sheets, menus and the palette, many times over", {
        _ = WebPagesStore.update { $0 = sites }
        try? colored.write(toFile: folder + "\\notes.txt", atomically: true, encoding: .utf8)
        for round in 0...1 {
            for _ in 0..<(round == 0 ? 3 : 30) {
                guard let home else { return }
                window.showFile(folder + "\\notes.txt", in: home)
                window.redrawNowForTest()
                if let panel = home.editors.last?.panel {
                    file = panel as? FileEditorPanel
                    window.closeEditor(panel, in: home)
                }
                ProjectSheetsWindows.newProject(for: home, in: window) { _ in }
                window.redrawNowForTest()
                if let s = window.sheet { window.closeSheet(s) }
                window.openExtensionsPopover(beside: window.currentLayout.statusBar)
                window.redrawNowForTest()
                _ = window.keyDown(Win.VK_ESCAPE, shift: false, ctrl: false, alt: false)
                window.togglePalette()
                window.redrawNowForTest()
                window.togglePalette()
                window.redrawNowForTest()
            }
            if round == 0 { hold() }
        }
        mark()
    }, done: {
        guard settled(3) else { return false }
        grew("30 files, sheets, menus and palettes")
        return file == nil && window.sheet == nil && !window.isPaletteOpen
    })

    for round in 0...5 {
        step("Settings opened (\(round))", {
            if round == 2 { hold() }
            SettingsWindow.shared.show(.appearance, activate: false)
        }, done: { SettingsWindow.shared.isOpen })
        step("and closed (\(round))", {
            SettingsWindow.shared.close()
            mark()
        }, done: {
            guard !SettingsWindow.shared.isOpen, settled(0.5) else { return false }
            if round == 5 { grew("opening Settings 4 times") }
            return true
        })
    }

    step("(done)", {
        extra.forEach { window.closePane($0) }
        extra = []
        server?.stop()
        try? FileManager.default.removeItem(atPath: folder)
    }, done: { window.panes.count < tabs })
    return steps
}
