import Foundation
import WinSDK

/// The window test's "parity:" steps (WindowSelfTest runs them after the dialogs'): each scene scripts/parity/run.sh
/// takes on the Mac, set up the same way here and saved as parity-<scene>.png, for the two to be put side by side. The
/// same tabs (the window test's own two, "alpha" and "shell", then a project's Lead, w1 in a worktree of its own, w2 and w3 in the Lead's folder,
/// and "notes"), the same worker states and lines changed, the same screen rows (Claude Code's status line, its question,
/// its footer), the same pinned site, pictures and theme. Change a scene here, change it there.
func parityWindowTest(window: TerminalWindow, pane main: TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("parity: " + name, action, done)) }
    func snapshot(_ scene: String) -> Bool {
        window.redrawNowForTest()
        return snapshots.map { window.saveSnapshot(to: $0 + "\\parity-" + scene + ".png") } ?? true
    }
    func index(_ p: TerminalPane?) -> Int? { p.flatMap { p in window.panes.firstIndex { $0 === p } } }
    func select(_ p: TerminalPane?) { if let i = index(p) { window.selectTab(i) } }
    func key(_ k: Int32, ctrl: Bool = false, shift: Bool = false) { _ = window.keyDown(k, shift: shift, ctrl: ctrl, alt: false) }
    func feed(_ p: TerminalPane?, _ text: String) { if let p { Array(text.utf8).withUnsafeBufferPointer { p.terminal.feed($0) } } }
    var replies: [String] = []
    func call(_ tool: String, _ args: [String: Any], for p: TerminalPane?) {
        guard let p else { return }
        Projects.call(tool, args, for: p) { reply, failed in replies.append((failed ? "failed: " : "") + reply) }
    }
    /// What's changed in what's checked, printed once each time it does.
    var said = ""
    func tell(_ s: String) -> Bool {
        if s != said { said = s; print("    " + s) }
        return true
    }

    // The repository checked out where the test runs: scripts/parity's picture and theme, and Support's picture.
    let checkout = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let parityFiles = checkout.appendingPathComponent("scripts").appendingPathComponent("parity")
    let scratch = WindowsPath.join(NSTemporaryDirectory(), "solanum-parity-\(GetCurrentProcessId())")
    let repo = WindowsPath.join(scratch, "Solanum"), wt1 = WindowsPath.join(scratch, "Solanum-w1")
    var base = "", made = false
    var wasShown = false, hadWebPages = false, mainTitle: String?, placement: String?
    let siteID = "parity-docs"
    var otherSites: [WebSite] = []

    // Claude Code's screens, as run.sh feeds the Mac's.
    let rule30 = String(repeating: "\u{2500}", count: 30), rule40 = String(repeating: "\u{2500}", count: 40)
    let contextScreen = "\u{1b}[2J\u{1b}[H> \r\n\(rule30)\r\n  Opus | ctx 72% | $1.20\u{1b}[1;3H"
    let askRows = ["\u{25CF} A question before I start.", "", rule40, " \u{2610} Sign-in", "", " Which sign-in should the app use?", "",
                   " \u{276F} 1. OAuth", "      Sign in through the provider's page", "   2. API key", "      A key kept in the settings file",
                   "   3. Magic link", "      A one-time link sent by email", "   4. Type something.", "",
                   " Enter to select \u{00B7} \u{2191}/\u{2193} to navigate \u{00B7} Esc to cancel"]
    let statusRows = ["\u{25CF} The dev server's running.", "", rule40, "\u{276F} ", rule40,
                      "  \u{2713} \u{2502} Solanum \u{2502} \u{2588}\u{2588}\u{2588}\u{2591}\u{2591}\u{2591}\u{2591} 34% \u{2502} $1.20 \u{2502} 5h \u{2588}\u{2588}\u{2588}\u{2588}\u{2588}\u{2588}\u{2588}\u{2588}\u{2588}\u{2591} 76% (2h 10m) \u{2502} wk \u{2588}\u{2588}\u{2588}\u{2588}\u{2591}\u{2591}\u{2591} 93%",
                      "  \u{23F5}\u{23F5} accept edits on \u{00B7} 2 shells \u{00B7} \u{2193} to manage"]

    step("a repository like the Mac's: main, an old worktree, and w1's with a commit", {
        wasShown = window.leftSidebarVisible
        mainTitle = main.customTitle
        placement = AppSettings.shared.file["pill-placement"]
        hadWebPages = WindowsExtensions.isInstalled(WindowsExtensions.webPages.id)
        main.customTitle = "shell"
        window.showLeftSidebarForTest(true)
        AppSettings.shared.set("pill-placement", "edge")
        WindowsExtensions.install(WindowsExtensions.webPages.id)
        // The Mac's one site alone: the earlier steps' put aside until the end.
        otherSites = WebPagesStore.sites.filter { $0.id != siteID }
        _ = WebPagesStore.update { sites in sites = [WebSite(id: siteID, name: "Docs", url: "http://127.0.0.1:9/", pinned: true)] }
        try? FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        startThread {
            let set = Projects.sh("git init -q -b main && git config user.email parity@example.com && git config user.name Parity"
                                  + " && printf 'one\\ntwo\\nthree\\nfour\\n' > notes.txt && git add . && git commit -qm base"
                                  + " && git worktree add -q -b old-one ../Solanum-old && git worktree add -q -b solanum/w1 ../Solanum-w1 && git rev-parse HEAD", in: repo)
            let work = Projects.sh("printf 'one\\n2\\nthree\\nfour\\nfive\\n' > notes.txt && printf 'func login() {}\\n' > Login.swift && git add . && git commit -qm work", in: wt1)
            TerminalWindow.onAnyWindowThread {
                base = set.out.split(separator: "\n").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                made = set.ok && work.ok
                if !made { print("    git: \(set.err) \(work.err)") }
            }
        }
    }, done: { made })

    // A plain tab in it: the Agents side's offer, the old worktrees' line, New project and Clean up.
    var lead: TerminalPane?
    step("agents-empty: a tab in it, the Agents side showing", {
        lead = window.openProjectTab(cwd: repo, at: nil, column: 0, group: nil, select: true)
        window.setSidebarMode(.agents)
    }, done: {
        window.redrawNowForTest()
        guard let lead, lead.atPrompt, window.activePane === lead else { return false }
        return tell("tabs \(window.panes.map(\.tabTitle)) old=\(window.agentRail.statuses["oldWorktrees"] ?? "-")")
            && window.agentRail.statuses["oldWorktrees"] != nil && snapshot("agents-empty")
    })
    step("palette: the command palette", { key(0x50, ctrl: true, shift: true) }, done: { window.isPaletteOpen && snapshot("palette") })
    step("(Esc)", { key(Win.VK_ESCAPE) }, done: { !window.isPaletteOpen })
    step("new-project: its sheet", {
        ProjectSheetsWindows.startProjectForTest = { _ in }
        if let r = window.agentRail.testRect("new") { window.click(r) }
        window.agentRail.leave()
    }, done: { window.sheet != nil && snapshot("new-project") })
    step("(Esc)", { key(Win.VK_ESCAPE) }, done: { window.sheet == nil })
    step("clean-up: its sheet", {
        ProjectSheetsWindows.startProjectForTest = nil
        if let r = window.agentRail.testRect("oldWorktrees") { window.click(r) }
        window.agentRail.leave()
    }, done: { window.sheet?.testHits.contains { $0.hasPrefix("wt.") } == true && snapshot("clean-up") })
    step("(Esc)", { key(Win.VK_ESCAPE) }, done: { window.sheet == nil })

    // The project: its Lead done, w1 working in its worktree, w2 ready to review, w3 asking, and a tab of notes.
    var tabs: [TerminalPane] = [], project: ProjectInfo?
    let leadFile = WindowsPath.join(scratch, "lead.jsonl")
    step("(tabs for the workers and notes)", {
        tabs = []
        for cwd in [wt1, repo, repo, repo] {
            if let t = window.openProjectTab(cwd: cwd, at: nil, column: 0, group: nil, select: false) { tabs.append(t) }
        }
    }, done: { tabs.count == 4 && tabs.allSatisfy(\.atPrompt) })
    step("agents-project: the Lead, its workers in their states, + New worker", {
        guard let lead else { return }
        let g = TabGroup(color: .blue)
        g.name = "Solanum"
        lead.group = g
        lead.customTitle = "Lead"
        for (t, name) in zip(tabs, ["w1", "w2", "w3", "notes"]) {
            t.group = g
            t.customTitle = name
        }
        lead.agentForTest = AgentInfo(kind: .claude, status: .done)
        tabs[0].agentForTest = AgentInfo(kind: .claude, status: .working)
        tabs[1].agentForTest = AgentInfo(kind: .claude, status: .done)
        tabs[2].agentForTest = AgentInfo(kind: .claude, status: .waiting)
        let p = ProjectInfo(lead: lead, name: "Solanum", folder: repo, group: g, ownsGroup: true)
        let w1 = WorkerInfo(name: "w1", task: "Fix the login page", worktree: ProjectTools.Worktree(branch: "solanum/w1", folder: wt1, base: base), pane: tabs[0])
        let w2 = WorkerInfo(name: "w2", task: "Add the CSV export", pane: tabs[1])
        let w3 = WorkerInfo(name: "w3", task: "Write the docs", pane: tabs[2])
        // As the Mac's worker-pretend: what it has changed, kept as it is.
        Projects.devFrozenLive = true
        w1.live = WorkerInfo.Live(added: 120, removed: 14, commits: 0, uncommitted: 0, activity: "Edit Sources/Login.swift", files: 2)
        w2.live = WorkerInfo.Live(added: 48, removed: 6, commits: 2, uncommitted: 0, activity: nil, files: 1)
        w2.lastMerge = .clean
        w3.live = WorkerInfo.Live(added: 5, removed: 1, commits: 0, uncommitted: 0, activity: nil, files: 0)
        p.workers = [w1, w2, w3]
        project = p
        ProjectBook.add(p)
        // Its header over the terminal (the Terminal side picked), as the Mac's stand-in Claude Code has it.
        try? "".write(toFile: leadFile, atomically: true, encoding: .utf8)
        lead.chat.devPath = leadFile
        lead.chat.chosen = false
        lead.chat.update()
        select(lead)
        window.agentsChanged()
    }, done: {
        window.redrawNowForTest()
        let st = window.agentRail.statuses
        return tell("lead=\(st["lead"] ?? "-") w1=\(st["worker.w1"] ?? "-") w2=\(st["worker.w2"] ?? "-") w3=\(st["worker.w3"] ?? "-")")
            && st["worker.w3"] != nil && snapshot("agents-project")
    })
    step("new-worker: its sheet", {
        ProjectSheetsWindows.startWorkerForTest = { _ in ("", false) }
        // (As its "+ New worker" does: the rows push it below the rail's foot here, as on the Mac.)
        if let lead { ProjectSheetsWindows.addWorker(to: lead, in: window) }
    }, done: { window.sheet != nil && snapshot("new-worker") })
    step("(Esc)", {
        key(Win.VK_ESCAPE)
        ProjectSheetsWindows.startWorkerForTest = nil
    }, done: { window.sheet == nil })

    // Whose files: the Lead's folder, which w2 and w3 share, then w1's worktree picked.
    var files: FilesTabs { window.leftFiles }
    step("files-tabs: a tab for the Lead and one for w1", { window.setSidebarMode(.files) }, done: {
        window.redrawNowForTest()
        return tell("files \(files.places.map(\.name)) of \(files.current ?? -1) \(files.places.first?.about ?? "-")")
            && files.places.map(\.name).prefix(2) == ["Lead", "w1"] && files.places[0].shares.count == 2 && files.current == 0 && window.sidebarSideForTest(after: 0) == 0
            && window.leftEntry(named: "notes.txt") != nil && snapshot("files-tabs")
    })
    step("files-picked: w1's, with the folder path and the branch", { if let r = files.testRect("place.1") { window.click(r) } }, done: {
        window.redrawNowForTest()
        return files.current == 1 && !files.isGliding && window.statusBranchForTest == "solanum/w1" && window.leftEntry(named: "Login.swift") != nil && snapshot("files-picked")
    })
    step("(back to the Lead's, on Agents)", {
        if let r = files.testRect("place.0") { window.click(r) }
        window.setSidebarMode(.agents)
    }, done: { window.leftPicked == nil && files.current == 0 })

    // Its rows: w1's context from its status line, a tab the Lead opened and lit, and a page it opened.
    // (On w1's own screen once it's shown and sized, as the Mac's pane-feed puts it.)
    step("(w1's tab)", { select(tabs.first) }, done: { window.activePane === tabs.first && tabs.first?.atPrompt == true })
    step("(its status line)", {
        feed(tabs.first, contextScreen)
        select(lead)
    }, done: { window.activePane === lead })
    step("(the Lead opens a tab)", { call("open_tab", ["title": "previews"], for: lead) }, done: { replies.last?.contains("Opened") == true })
    step("(and lights it)", { call("highlight_tab", ["tab": "previews", "note": "3 design previews to pick from"], for: lead) },
         done: { replies.last?.contains("lit for the user") == true })
    step("(and opens a page)", { call("open_page", ["url": "http://127.0.0.1:9/", "wait": false], for: lead) }, done: { replies.count >= 3 })
    step("agents-rows: context, a lit row, a page's row", {}, done: {
        window.redrawNowForTest()
        let st = window.agentRail.statuses
        return tell("replies \(replies) ctx=\(st["worker.w1.ctx"] ?? "-") lit=\(window.agentRail.litNotes.count)")
            && (st["worker.w1.ctx"] ?? "").hasPrefix("72%") && !window.agentRail.litNotes.isEmpty && window.activePane === lead && snapshot("agents-rows")
    })
    step("(what it opened closes, and w1's screen clears)", {
        if let lead { for t in ProjectBook.opened(by: lead) { if let i = index(t) { window.closeTab(i) } } }
        feed(tabs.first, "\u{1b}[2J\u{1b}[H")
        select(lead)
    }, done: { lead.map { ProjectBook.opened(by: $0).isEmpty } ?? false && window.activePane === lead })

    // The pills: down the edge, and over the terminal (the files side showing).
    step("edge-folded: the edge strip, the project folded into its Lead", {
        window.setSidebarMode(.files)
        EdgeStrip.allOpen = false
        window.agentsChanged()
    }, done: { window.showsEdgeStrip && !window.edgeStrip.tick() && snapshot("edge-folded") })
    step("edge-open: its chevron opens the project out", { if let r = window.edgeStrip.testRect("fold") { window.click(r) } },
         done: { EdgeStrip.allOpen && !window.edgeStrip.tick() && snapshot("edge-open") })
    step("pill-folded: the pills over the terminal, the site in the status bar", {
        if let r = window.edgeStrip.testRect("fold") { window.click(r) }
        AppSettings.shared.set("pill-placement", "over")
        window.agentsChanged()
    }, done: {
        window.redrawNowForTest()
        return !EdgeStrip.allOpen && !window.showsEdgeStrip && window.showsAgentsPill && !window.agentsPill.isAnimating && snapshot("pill-folded")
    })
    step("pill-open: its arrow opens the project out", { if let r = window.agentsPill.testRect("fold") { window.click(r) } }, done: {
        window.redrawNowForTest()
        return EdgeStrip.allOpen && !window.agentsPill.isAnimating && snapshot("pill-open")
    })
    step("review: the files-changed pill opens the workers' changes", {
        if let r = window.agentsPill.testRect("fold") { window.click(r) }
        if let r = window.promptPanel.testRect("pill") { window.click(r) }
    }, done: {
        window.redrawNowForTest()
        let panel = window.promptPanel
        return tell("review expanded=\(panel.expanded) reviewing=\(panel.reviewing) hits=\(panel.testHits)")
            && panel.expanded && panel.reviewing && !panel.isAnimating && snapshot("review")
    })
    step("(it closes)", { window.promptPanel.collapse(animated: false) }, done: { !window.promptPanel.expanded })

    // Split, the right sidebar and the edge strip.
    var right: TerminalPane?
    step("split: two columns, the right sidebar, the edge strip", {
        AppSettings.shared.set("pill-placement", "edge")
        select(lead)
        window.splitRight()
    }, done: {
        guard window.isSplit, window.activePane.atPrompt else { return false }
        right = window.activePane
        if window.currentLayout.rightWidth == 0 { window.toggleRightSidebarForTest() }
        let l = window.currentLayout
        return l.rightWidth > 0 && l.edgeWidth > 0 && snapshot("split")
    })
    step("(the split closes, and the project goes)", {
        window.toggleRightSidebarForTest()
        if let i = index(right), right !== lead { window.closeTab(i) }
        Projects.devFrozenLive = false
        lead?.chat.devPath = nil
        lead?.chat.chosen = nil
        lead?.chat.update()
        (tabs + [lead].compactMap { $0 }).forEach { $0.agentForTest = nil }
        if let p = project { ProjectBook.remove(p) }
        for t in tabs { if let i = index(t) { window.closeTab(i) } }
        lead?.group = nil
        lead?.customTitle = nil
    }, done: {
        // (Its header goes once its Claude Code has been gone a moment.)
        lead?.chat.update()
        return !window.isSplit && ProjectBook.projects.isEmpty && tabs.allSatisfy { index($0) == nil } && lead?.chat.running == false
    })

    // Web Pages, on the pinned site, and its Add Site dialog.
    var web: WebPagesPanel? { lead?.editors.first { $0.panel is WebPagesPanel }?.panel as? WebPagesPanel }
    step("web: Web Pages above the tab's terminal, on the site", {
        select(lead)
        window.showWebPages(site: siteID, in: lead, focus: false)
    }, done: {
        window.redrawNowForTest()
        return web != nil && snapshot("web")
    })
    step("web-add: its Add Site dialog", { web?.addSite() }, done: { web?.siteSheetForTest != nil && snapshot("web-add") })
    step("(Esc, and the page closes)", {
        key(Win.VK_ESCAPE)
        if let lead, let e = lead.editors.first(where: { $0.panel is WebPagesPanel }) { window.closeEditor(e.panel, in: lead) }
    }, done: { window.sheet == nil && web == nil })

    // A page an agent opened, the first of its three.
    var agentPages: [TerminalPane] { lead.map { l in Projects.pages(of: l).map(\.tab) } ?? [] }
    step("web-agent: an agent's page, with its other two beside it", {
        replies = []
        for page in ["orders", "login", "reports"] { call("open_page", ["url": "http://127.0.0.1:41029/" + page, "wait": false], for: lead) }
    }, done: {
        guard replies.count == 3, agentPages.count == 3 else { return false }
        if window.activePane !== agentPages[0] { select(agentPages[0]) }
        // (Its shell is in its folder by then, and the sidebar with it.)
        guard agentPages[0].atPrompt, agentPages[0].git != nil, window.leftEntry(named: "notes.txt") != nil else { return false }
        window.redrawNowForTest()
        let page = Projects.webPanel(in: agentPages[0])
        return tell("page \(page.map { "\($0.state)" } ?? "-") parts \(page?.parts.map(\.id) ?? [])") && page?.state == .unreachable
            && page?.parts.contains { $0.id == "agent:2" } == true && snapshot("web-agent")
    })
    step("(they close)", {
        for t in agentPages { if let i = index(t) { window.closeTab(i) } }
        select(lead)
    }, done: { agentPages.isEmpty && window.activePane === lead })

    // The chat: Core's sample transcript, Claude Code's status line and footer, a picture in the box; its question; and
    // over a theme's picture.
    let chatFile = WindowsPath.join(scratch, "chat.jsonl")
    var chat: ChatController? { lead?.chat }
    step("chat: the transcript, its usage and shells, a picture in the box", {
        try? ChatSample.transcript.write(toFile: chatFile, atomically: true, encoding: .utf8)
        guard let chat else { return }
        chat.devPath = chatFile
        chat.chosen = true
        chat.update()
        chat.readNow()
        (chat.devRows, chat.devCursor) = (statusRows, 3)
        chat.readMode()
        chat.addPicture(checkout.appendingPathComponent("Support").appendingPathComponent("QuantumMoon.png").path)
        lead?.type("see this")
        chat.invalidate()
    }, done: {
        guard let chat else { return false }
        chat.readMode()
        window.redrawNowForTest()
        return tell("chat shown=\(chat.shown) items=\(chat.items.count) usage=\(String(describing: chat.usage)) input=\(chat.input.text)")
            && chat.shown && chat.items.count == 5 && chat.usage?.context == 34 && chat.input.text.hasSuffix("see this") && snapshot("chat")
    })
    step("chat-question: Claude Code's question, as a card", {
        guard let chat else { return }
        if !chat.pictures.isEmpty { chat.removePicture(0) }
        key(0x41, ctrl: true)
        key(Win.VK_BACK)
        chat.devStatus = .waiting
        (chat.devRows, chat.devCursor) = (askRows, askRows.count - 1)
        chat.refreshScreen()
        chat.readMode()
    }, done: {
        window.redrawNowForTest()
        guard let chat else { return false }
        return tell("question=\(chat.question.map { "\($0.kind)" } ?? "-") input=\(chat.input.text)") && chat.question != nil && chat.input.isEmpty
            && snapshot("chat-question")
    })
    var themeShown = false
    step("chat-picture: the same chat over the theme's picture", {
        guard let chat else { return }
        chat.devStatus = .done
        (chat.devRows, chat.devCursor) = (statusRows, 3)
        chat.refreshScreen()
        chat.readMode()
        let file = parityFiles.appendingPathComponent("theme.json")
        if let data = FileManager.default.contents(atPath: file.path), var spec = ThemeFiles.parse(data, fallbackName: "Parity Picture") {
            spec.image?.file = parityFiles.appendingPathComponent("background.jpg").path
            AppSettings.shared.setThemeDraft((AppSettings.shared.themeName, spec))
            themeShown = true
        }
    }, done: {
        window.redrawNowForTest()
        guard let chat else { return false }
        return tell("theme=\(themeShown) question=\(chat.question != nil)") && themeShown && chat.question == nil && snapshot("chat-picture")
    })
    // A Lead's chat with its workers in their colors: its end, its top, a question picked to reply to, quotes in the box, and
    // "Needs you" open (scripts/parity/chat-workers.jsonl; no project, so the colors are given in the order it names them).
    step("chat-workers: one reply about two workers, and the bar folded", {
        AppSettings.shared.setThemeDraft(nil)
        guard let chat else { return }
        chat.devPath = parityFiles.appendingPathComponent("chat-workers.jsonl").path
        chat.devRows = nil
        chat.readNow()
        (chat.usage, chat.footerShells, chat.mode) = (nil, 0, "default")
        chat.refreshNeeds()
    }, done: {
        window.redrawNowForTest()
        guard let chat else { return false }
        return tell("workers=\(chat.workers.colors) needs=\(chat.needs.lines)") && chat.needs.asks.count == 3 && chat.needs.rect != nil && snapshot("chat-workers")
    })
    step("chat-workers-top: each worker's report, calls and replies on its line", {
        chat?.fromBottom = .greatestFiniteMagnitude
        chat?.scrollTarget = .greatestFiniteMagnitude
    }, done: {
        window.redrawNowForTest()
        return chat?.threadLines.first?.worker == "fix-login" && snapshot("chat-workers-top")
    })
    step("chat-needs: the bar open, the pointer on a row", {
        chat?.fromBottom = 0
        chat?.scrollTarget = 0
        chat?.needs.open = true
        window.redrawNowForTest()
        if let r = chat?.hits.last(where: { $0.id == "need.1" })?.rect { window.hover(r) }
    }, done: {
        window.redrawNowForTest()
        return chat?.hits.contains { $0.id == "need.reply.1" } == true && snapshot("chat-needs")
    })
    step("chat-reply: two quotes in the box, words under each", {
        guard let chat else { return }
        chat.needs.open = false
        chat.hover = nil
        chat.reply("OK to delete it?", worker: "fix-login")
        chat.input.insert("yes delete it")
        chat.reply("Do you want a setting for the user's own format?", worker: "csv-export")
        chat.input.insert("no")
        chat.invalidate()
    }, done: {
        window.redrawNowForTest()
        return chat?.quotesInBox.bars.count == 2 && chat?.input.text.contains("\nyes delete it\n\n>") == true && chat?.input.text.hasSuffix("\nno") == true && snapshot("chat-reply")
    })
    // The filter in a Lead's chat header: everyone, one worker (by a click on its name in the chat) with what's being written
    // to it, "Needs you" open on one, eight of them scrolled to the middle, and a narrow window. Its workers are tabs in its folder.
    var helpers: [TerminalPane] = [], crew: ProjectInfo?, sizeBefore: (cols: Int, rows: Int)?
    let names = ["fix-login", "csv-export", "bump-deps", "emails", "receipts", "stock-sync", "docs", "fast-search"]
    func openHelpers(_ n: Int) {
        while helpers.count < n, let t = window.openProjectTab(cwd: repo, at: nil, column: 0, group: nil, select: false) { helpers.append(t) }
    }
    /// The first `n` of them in the Lead's project, in its group.
    func crewed(_ n: Int) {
        guard let lead, let g = lead.group else { return }
        for (t, name) in zip(helpers, names) {
            t.group = g
            t.customTitle = name
        }
        crew?.workers = zip(helpers, names).prefix(n).map { WorkerInfo(name: $1, task: "Work on it", pane: $0) }
        lead.chat.readWorkers()
        select(lead)
        window.setSidebarMode(.files)
        window.agentsChanged()
    }
    /// The window as wide and tall as puts the Lead's chat in so much room, in points.
    func room(_ w: Float, _ h: Float) {
        guard let lead, let m = window.canvas?.metrics else { return }
        let s = lead.chat.scale
        window.resizeWindow(toCols: Int(w * s / m.cellWidth), rows: Int(h * s / m.cellHeight))
    }
    step("(three workers' tabs)", {
        chat?.input = ChatInputText()
        // (Claude Code's empty prompt stood in for: the shell's own would show over the box, as a command's page does.)
        chat?.devRows = ["\u{25CF} Done.", "", rule40, "\u{276F} ", rule40]
        chat?.devCursor = 3
        openHelpers(3)
    }, done: { helpers.count == 3 && helpers.allSatisfy(\.atPrompt) })
    step("chat-filter: the workers in the chat's header, everyone shown", {
        guard let lead, let chat else { return }
        let g = TabGroup(color: .blue)
        g.name = "Solanum"
        lead.group = g
        lead.customTitle = "Lead"
        let p = ProjectInfo(lead: lead, name: "Solanum", folder: repo, group: g, ownsGroup: true)
        crew = p
        ProjectBook.add(p)
        crewed(3)
        chat.readNow()
        chat.refreshNeeds()
    }, done: {
        window.redrawNowForTest()
        guard let chat else { return false }
        return tell("filter=\(chat.headerHits.map(\.id)) waits=\(chat.needs.waits.sorted())") && chat.headerHits.contains { $0.id == "worker.fix-login" } && chat.workers.colors.count == 3
            && chat.needs.waits.count == 2 && snapshot("chat-filter")
    })
    step("chat-filter-one: only what's about one, and a message to it", {
        if let r = chat?.hits.last(where: { $0.id == "focus.fix-login" })?.rect { window.click(r) }
        window.redrawNowForTest()
        chat?.input.insert("yes show one")
        chat?.hover = nil
        chat?.invalidate()
    }, done: {
        window.redrawNowForTest()
        return chat?.page == nil && chat?.focus == "fix-login" && chat?.pillWorker == "fix-login" && chat?.needs.own == 2 && chat?.filter.sliding == false && snapshot("chat-filter-one")
    })
    step("chat-filter-needs: Needs you open on one, its own first", {
        chat?.input = ChatInputText()
        chat?.needs.open = true
        chat?.invalidate()
    }, done: {
        window.redrawNowForTest()
        return chat?.hits.contains { $0.id == "need.2" } == true && chat?.needs.asks.map(\.worker) == ["fix-login", "fix-login", "csv-export"] && snapshot("chat-filter-needs")
    })
    step("(eight workers' tabs)", {
        chat?.needs.open = false
        chat?.focus(on: nil)
        openHelpers(8)
    }, done: { helpers.count == 8 && helpers.allSatisfy(\.atPrompt) })
    step("chat-filter-many: eight of them, scrolled to the middle", { crewed(8) }, done: {
        window.redrawNowForTest()
        guard let chat, chat.workers.colors.count == 8, let r = chat.filter.rect else { return false }
        chat.filter.scroll = chat.filter.row.most(Double(r.width / chat.scale)) / 2
        return tell("row \(Int(r.width)) of \(Int(chat.filter.row.width)) at \(Int(chat.filter.scroll))") && chat.filter.row.pills.count == 8 && snapshot("chat-filter-many")
    })
    step("chat-filter-narrow: a narrow window, who's shown in a menu", {
        if let lead, let m = window.canvas?.metrics {
            let a = window.area(for: lead)
            sizeBefore = (Int(a.width / m.cellWidth), Int(a.height / m.cellHeight))
            room(305, a.height / lead.chat.scale)
        }
        chat?.focus(on: "csv-export")
    }, done: {
        window.redrawNowForTest()
        guard let chat, let lead else { return false }
        return tell("chat \(Int(window.area(for: lead).width)) wide, header \(chat.headerHits.map(\.id))") && chat.focus == "csv-export" && chat.headerHits.contains { $0.id == "filter.menu" }
            && snapshot("chat-filter-narrow")
    })
    step("(the size it was, and their tabs go)", {
        if let b = sizeBefore { window.resizeWindow(toCols: b.cols, rows: b.rows) }
        chat?.focus(on: nil)
        if let p = crew { ProjectBook.remove(p) }
        for t in helpers { if let i = index(t) { window.closeTab(i) } }
        lead?.group = nil
        lead?.customTitle = nil
        select(lead)
    }, done: { helpers.allSatisfy { index($0) == nil } && chat?.focus == nil && ProjectBook.projects.isEmpty })
    step("(the theme, the chat and the scene's things go)", {
        chat?.input = ChatInputText()
        AppSettings.shared.setThemeDraft(nil)
        chat?.devRows = nil
        chat?.devStatus = nil
        chat?.devPath = nil
        chat?.chosen = nil
        chat?.update()
        if let i = index(lead) { window.closeTab(i) }
        _ = WebPagesStore.update { sites in sites = otherSites }
        if !hadWebPages { WindowsExtensions.uninstall(WindowsExtensions.webPages.id) }
        if let placement { AppSettings.shared.set("pill-placement", placement) } else { AppSettings.shared.remove("pill-placement") }
        main.customTitle = mainTitle
        window.setSidebarMode(.files)
        window.showLeftSidebarForTest(wasShown)
        select(main)
        try? FileManager.default.removeItem(atPath: scratch)
    }, done: { index(lead) == nil && window.activePane === main && window.sheet == nil })
    return steps
}
