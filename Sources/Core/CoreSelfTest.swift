import Foundation

/// Emulator self-tests that need nothing but the emulator, so they run on every system:
/// `Solanum --selftest` (with the app's own checks on the Mac; see `SelfTest` in DevTools.swift).
enum CoreSelfTest {
    /// Counts checks and prints each one.
    final class Results {
        private var failures = 0
        private var count = 0

        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") {
            count += 1
            if cond { print("  ✓ \(name)") } else {
                failures += 1
                let d = detail()
                print("  ✗ \(name) \(d)")
                Self.annotate("error", name + (d.isEmpty ? "" : ": " + d))
            }
        }

        /// On GitHub's machines, a line its log turns into an annotation: those can be read without signing in, where the
        /// log itself can't. Nothing elsewhere.
        static func annotate(_ level: String, _ text: String) {
            guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { return }
            let clipped = String(text.suffix(900))
            let escaped = clipped.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "\r", with: "%0D").replacingOccurrences(of: "\n", with: "%0A")
            print("::\(level)::\(escaped)")
        }

        /// Prints the total; true when everything passed.
        func finish() -> Bool {
            print(failures == 0 ? "All \(count) checks passed." : "\(failures) of \(count) checks FAILED.")
            return failures == 0
        }
    }

    final class Sink: TerminalDelegate {
        var sent: [UInt8] = []
        func terminalSend(_ bytes: [UInt8]) { sent += bytes }
        func terminalTitleChanged(_ t: Terminal) {}
        func terminalCwdChanged(_ t: Terminal) {}
        func terminalBell(_ t: Terminal) {}
        func terminalBlockFinished(_ t: Terminal, block: Block) {}
        func terminalClipboardWrite(_ t: Terminal, text: String) {}
        func terminalScreenSwitched(_ t: Terminal) {}
        func terminalSyncEnded(_ t: Terminal) {}
        func terminalColor(_ t: Terminal, code: Int) -> (UInt8, UInt8, UInt8) { (0, 0, 0) }
        func terminalPixelSize(_ t: Terminal) -> (width: Int, height: Int) { (800, 600) }
        /// What the terminal still knew when the ssh session ended: (status, control socket, remote folder).
        var sshExit: (Int, String?, String?)?
        func terminalSSHExited(_ t: Terminal, status: Int) { sshExit = (status, t.sshControlPath, t.remoteCwd) }
    }


    static func feed(_ t: Terminal, _ s: String) {
        Array(s.utf8).withUnsafeBufferPointer { t.feed($0) }
    }

    static func row(_ t: Terminal, _ r: Int) -> String { t.screen[r].text() }

    static func make(_ c: Int = 20, _ r: Int = 5) -> (Terminal, Sink) {
        let t = Terminal(cols: c, rows: r, scrollbackLimit: 1000)
        let s = Sink()
        t.delegate = s
        return (t, s)
    }

    static func run(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") {
            results.check(name, cond, detail())
        }
        do {
            // A prompt sent to Claude Code, painted grey across the width: found, so it can be drawn in the theme's colors.
            let (t, _) = make(30, 8)
            feed(t, "recap\r\n\u{1b}[48;2;55;55;55m\u{276F} explain Ax = B\u{1b}[K\r\n  and update it\u{1b}[K\u{1b}[0m\r\n  1 skill\r\n")
            feed(t, "\u{1b}[48;2;55;55;55m> next\u{1b}[K\u{1b}[0m\r\n")
            let bands = PromptBands.find({ t.line(abs: $0) }, from: 0, through: 7)
            check("prompt bands: a prompt's rows, and one after it on its own", bands.count == 2 && bands[0].first == 1 && bands[0].last == 2
                  && bands[1].first == 4 && bands[1].last == 4, "\(bands)")
        }
        do {
            let (t, _) = make(30, 8)
            feed(t, "header\r\n\u{1b}[48;2;40;40;40m\u{1b}[K\r\n› hello\u{1b}[K\r\n  world\u{1b}[K\r\n\u{1b}[K\u{1b}[0m\r\nstatus")
            let bands = PromptBands.find({ t.line(abs: $0) }, from: 0, through: 7, codex: true)
            check("Codex composer includes padding and excludes status", bands.count == 1 && bands[0].first == 1 && bands[0].last == 4, "\(bands)")
        }
        do {
            let (history, _) = make(80, 8)
            feed(history, "\u{1b}[?1049h\u{1b}[?1003h\u{1b}[?1006h\u{1b}[H› 1. one\r\n  2. two\r\n• reply\r\n› draft")
            for (hint, mode) in [("enter/esc latest · ? for shortcuts", CodexScreen.TranscriptMode.latest),
                                 ("⌃c copy · enter copy & follow · esc clear", .copying),
                                 ("Browsing transcript · ↑↓/jk scroll · ↵ rewind · esc back", .browsing)] {
                feed(history, "\u{1b}[8;1H\u{1b}[K  \(hint)\u{1b}[4;8H")
                let rows = history.screen.map { $0.text() }
                check("Codex transcript controls: \(hint)", history.codexTranscriptMode == mode && history.codexChatInput == .transcript(mode) && history.codexMenuRow() == nil
                      && history.agentScreenStatus() == .done && CodexScreen.question(rows) == nil
                      && CodexScreen.promptBox(rows, cursorRow: 3) == (mode == .latest ? "draft" : nil))
            }
            feed(history, "\u{1b}[8;1H\u{1b}[K  enter select · esc back")
            check("Codex real menu after transcript controls", history.codexTranscriptMode == nil && history.agentScreenStatus() == .waiting)
        }
        do {
            let (edit, _) = make(40, 10)
            let shade = "\u{1b}[48;2;48;48;48m", fill = "\u{1b}[K", plain = "\u{1b}[0m"
            feed(edit, "\(shade)› earlier \u{1b}[7mword\u{1b}[27m\(fill)\(plain)\r\n\r\n")
            feed(edit, "\(shade)\(fill)\r\n› \u{1b}[7mreview [Image #1]\u{1b}[27m\(fill)\r\n  \u{1b}[7mand update it\u{1b}[27m\(fill)\r\n\(fill)\(plain)\r\n")
            let bands = edit.promptBands(from: 0, through: 9, codex: true)
            check("Codex edit highlights the whole wrapped prompt and preserves inline reverse video",
                  bands.map { $0.selectedForEdit(edit.line(abs:)) } == [false, true], "\(bands)")
            feed(edit, "\u{1b}[4;3H\(shade)review [Image #1]\(plain)")
            check("Codex edit highlight clears when the selection moves", !bands.contains { $0.selectedForEdit(edit.line(abs:)) })
        }
        do {
            let (t, _) = make(40, 14)
            feed(t, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}codex\r\n\u{1b}]133;C\u{07}")
            let shade = "\u{1b}[48;2;48;48;48m", fill = "\u{1b}[K", plain = "\u{1b}[0m"
            feed(t, "\(shade)\(fill)\r\n› first\(fill)\r\n  second\(fill)\r\n\(fill)\(plain)\r\n• answer\r\n\r\n")
            feed(t, "\(shade)\(fill)\r\n› draft\(fill)\r\n  more\(fill)\r\n\(fill)\(plain)\r\nstatus\u{1b}[10;7H")
            let turns = t.blocks.last.map { t.agentTurns(in: $0) } ?? []
            check("Codex turns exclude the editor and padding", turns.count == 1 && turns[0].end == 5
                  && t.agentPromptText(turns[0]) == "first\nsecond", "\(turns)")
            check("Codex editing skips the footer and background fill", t.currentBlock.flatMap { t.agentInputRows($0) } == 8...9
                  && t.agentTextEnd(8) == 7 && t.agentTextEnd(9) == 6)
            feed(t, "\u{1b}[?1049h\u{1b}[H\(shade)\(fill)\r\n› sent\(fill)\r\n\(fill)\(plain)\r\n• reply\r\n\(shade)\(fill)\r\n› draft\(fill)\r\n\(fill)\(plain)\u{1b}[6;8H")
            check("Codex alternate screen uses visible turns", t.agentTurn(containing: 3)?.promptLine == 1 && t.codexInputRows() == 5...5)
            check("Codex Left still edits the draft", !t.atCodexPromptStart)
            feed(t, "\u{1b}[6;3H")
            check("Codex Left stops at the prompt", t.atCodexPromptStart)
            let (ruled, _) = make(40, 6)
            feed(ruled, String(repeating: "─", count: 40) + "\r\n› ")
            check("Codex Left stops at an unshaded prompt", ruled.atCodexPromptStart)
            feed(ruled, "\r\n› ")
            check("Left still works on a menu row", !ruled.atCodexPromptStart)
            feed(t, "\u{1b}[?1049l")
            for selected in 0..<3 {
                let (menu, _) = make(40, 14)
                feed(menu, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}codex\r\n\u{1b}]133;C\u{07}")
                feed(menu, "\(shade)› 1. review\(fill)\r\n  2. commit\(fill)\(plain)\r\n• reply\r\n\(shade)  Task is still running\(fill)\r\n")
                for (i, label) in ["Cancel task", "Run in background", "Exit"].enumerated() {
                    let prefix = i == selected ? "\u{1b}[30;46m› " : "\(shade)  "
                    feed(menu, "\(prefix)\(i + 1). \(label)\(fill)\(plain)\r\n")
                }
                check("Codex choice \(selected + 1) before the footer arrives", menu.codexMenuRow() == 5 + selected
                      && menu.promptBands(from: 0, through: 13, codex: true).map(\.first) == [1])
                feed(menu, "  enter select · esc back")
                let found = PromptBands.find({ menu.line(abs: $0) }, from: 0, through: 13, codex: true)
                check("Codex menu choice \(selected + 1) keeps its own highlight", found.map(\.first) == [1]
                      && menu.isAgentPromptLine(1) && !menu.isAgentPromptLine(5 + selected), "\(found)")
            }
            for label in ["Plan", "1. A long choice"] {
                let (menu, _) = make(40, 14)
                feed(menu, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}codex\r\n\u{1b}]133;C\u{07}")
                feed(menu, "\(shade)› 1. real prompt\(fill)\(plain)\r\n  2. reply\r\n\(shade)\(fill)\r\n› \(label)\(fill)\r\n     details\(fill)\r\n\(fill)\(plain)\r\n\r\n")
                feed(menu, "  2. Other\r\n  enter select ·\r\n  esc back\u{1b}[5;5H")
                let bands = menu.promptBands(from: 0, through: 5, codex: true)
                check("Codex clipped menu keeps its highlight: \(label)", bands.map(\.first) == [1]
                      && menu.isAgentPromptLine(1) && !menu.isAgentPromptLine(4) && menu.agentScreenStatus() == .waiting, "\(bands)")
                check("Codex padded choice isn't input: \(label)", menu.codexInputRows() == nil && menu.codexExtraPadding().isEmpty)
            }
            let (editor, _) = make(40, 10)
            let rule = String(repeating: "─", count: 40)
            for (top, bottom) in [(rule, rule), (shade + fill, fill + plain)] {
                feed(editor, "\u{1b}[H\u{1b}[2J\(top)\r\n› first\(fill)\r\n  second\(fill)\r\n    third\(fill)\r\n\(bottom)\r\n  footer\u{1b}[3;4H")
                check("Codex draft blocks an unrelated Chat paste", editor.codexChatInput == .draft)
                check("Codex draft includes text after and below the cursor", editor.codexDraftText == "first\nsecond\n  third" && editor.codexInputRows() == 1...3)
                feed(editor, "\u{1b}[?25l")
                check("Codex hidden cursor leaves the draft alone", editor.codexDraftText == nil)
                check("Codex Chat waits for a visible input", editor.codexChatInput == .unavailable)
                feed(editor, "\u{1b}[?25h")
                for hint in [CodexScreen.placeholder, "Try \"explain this code\""] {
                    feed(editor, "\u{1b}[H\u{1b}[2J\(top)\r\n› \(hint)\(fill)\r\n\(bottom)\r\n  footer\u{1b}[2;3H")
                    check("Codex Chat accepts an empty composer with a hint", editor.codexChatInput == .ready)
                    feed(editor, "\u{1b}[2;10H")
                    check("Codex Chat preserves typed hint text", editor.codexChatInput == .draft)
                }
            }
            let (draft, _) = make(40, 8)
            feed(draft, "reply\r\n\(shade)\(fill)\r\n› see below\(fill)\r\n  [Image #1] [Image #2]\(fill)\r\n\(fill)\(plain)\u{1b}[3;5H")
            check("Codex draft keeps images below the visible first line",
                  draft.codexInputRows().map { draft.imageNumbers(in: $0) } == Set([1, 2]))
            feed(draft, "\u{1b}[4;3H\(shade)[Image #1]\(fill)\(plain)")
            check("Codex draft releases deleted images", draft.codexInputRows().map { draft.imageNumbers(in: $0) } == Set([1]))
            let (spacing, _) = make(40, 14)
            feed(spacing, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}codex\r\n\u{1b}]133;C\u{07}")
            for message in ["text", "[Image #1] photo"] {
                feed(spacing, "\(shade)\(fill)\r\n› \(message)\(fill)\r\n\(fill)\(plain)\r\n\r\n• reply\r\n")
            }
            check("Codex removes only duplicate padding and keeps image space", spacing.codexExtraPadding() == [3...3])
            var scan = PromptChanges.Scan()
            for item in [#"{"type":"UserMessage","id":"p","content":[{"type":"text","text":"hello"},{"type":"image","image_url":"data:image/png;base64,iVBORw0K"}]}"#,
                         #"{"type":"AgentMessage","content":[{"text":"~~~swift\nlet i = 2\n~~~"}]}"#,
                         #"{"type":"FileChange","status":"completed","changes":{"a":{"type":"update","unified_diff":"@@ -1 +1 @@\n-old\n+new\n"}}}"#] {
                PromptChanges.scan(Data(#"{"type":"event_msg","payload":{"type":"item_completed","item":\#(item)}}"#.utf8), into: &scan)
            }
            check("Codex prompt changes", scan.latest?.text == "hello" && scan.edits["p"]?.first?.added == 1)
            check("Codex sent pictures stay with their prompt", scan.picturesByPrompt["p"]?.count == 1)
        }
        do {
            // A pasted line starting ">" inside a prompt (npm's "> client@0.1.0 dev") is part of it, not a prompt of its own.
            let (t, _) = make(30, 8)
            feed(t, "\u{1b}[48;2;55;55;55m\u{276F} this seems off:\u{1b}[K\r\n  npm run dev\u{1b}[K\r\n  > client@0.1.0 dev\u{1b}[K\r\n  > vite\u{1b}[K\r\n  done\u{1b}[K\u{1b}[0m\r\n")
            let bands = PromptBands.find({ t.line(abs: $0) }, from: 0, through: 7)
            check("prompt bands: an indented \">\" line stays in its prompt", bands == [PromptBands.Band(first: 0, last: 4, bg: bands.first?.bg ?? 0)],
                  "\(bands)")
        }
        do {
            // Dropdowns, on both platforms: what typing leaves, where the highlight starts, and the arrows.
            struct Row: DropdownRow {
                var dropdownKind = DropdownRowKind.item
                var title = ""
                var detail: String?
                var isChecked = false
                var isEnabled = true
            }
            let rows = [Row(title: "All Branches"), Row(dropdownKind: .separator), Row(dropdownKind: .header, title: "Local"),
                        Row(title: "main", isChecked: true), Row(title: "feature/login", detail: "origin"), Row(title: "old", isEnabled: false)]
            check("dropdown: typing keeps matching items only, by title or detail, ignoring case",
                  Dropdown.filter(rows, query: "LOG").map(\.title) == ["feature/login"] && Dropdown.filter(rows, query: "orig").count == 1
                  && Dropdown.filter(rows, query: " ").count == rows.count)
            check("dropdown: opens on what's checked, else the first item",
                  Dropdown.initialHighlight(rows) == 3 && Dropdown.initialHighlight(Array(rows.prefix(3))) == 0)
            struct Host: DropdownRow {
                var dropdownKind = DropdownRowKind.item
                var title = ""
                var detail: String?
                var isChecked = false
                var isEnabled = true
                var fillsSearch = false
            }
            let hosts = [Host(title: "New Connection…", fillsSearch: true), Host(dropdownKind: .separator), Host(title: "pi"), Host(title: "build")]
            let made = [Host(title: "ssh me@box")]
            let onlySSH = Dropdown.shown(hosts, typed: "ssh ", prefix: "ssh ", separator: Host(dropdownKind: .separator))
            let typedHost = Dropdown.shown(hosts, typed: "ssh bu", prefix: "ssh ", made: made, separator: Host(dropdownKind: .separator))
            check("dropdown: the prefix alone shows every host, without New Connection, nothing highlighted",
                  onlySSH.rows.map(\.title) == ["pi", "build"] && onlySSH.highlight == nil)
            check("dropdown: past the prefix it searches, then what's typed as a row", typedHost.rows.map(\.title) == ["build", "ssh me@box"] && typedHost.highlight == 0)
            check("ssh: a typed target", SSHTarget.newTarget("ssh -p 2222 me@box") == "-p 2222 me@box" && SSHTarget.newTarget("me@box") == "me@box"
                  && SSHTarget.newTarget("box") == nil && SSHTarget.newTarget("ssh box; rm x") == nil)
            check("dropdown: arrows skip headers, lines and what's off, and stop at the ends",
                  Dropdown.step(rows, from: 0, by: 1) == 3 && Dropdown.step(rows, from: 4, by: 1) == 4 && Dropdown.step(rows, from: 3, by: -1) == 0
                  && Dropdown.step(rows, from: nil, by: -1) == 4)
        }
        do {
            // A finished command's buttons and badge, and what several picked ones copy or send.
            let (t, _) = make(40, 8)
            feed(t, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}ls\r\n\u{1b}]133;C\u{07}a.txt\r\n\u{1b}]133;D;0\u{07}")
            feed(t, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}false\r\n\u{1b}]133;C\u{07}\u{1b}]133;D;1\u{07}")
            let done = t.blocks.filter { $0.state == .finished }
            check("blocks: a command that printed something gets the buttons; one that printed nothing doesn't",
                  done.count == 2 && BlockActions.offersButtons(done[0]) && !BlockActions.offersButtons(done[1]))
            check("blocks: a failed one always shows its badge, the rest when picked or pointed at",
                  BlockActions.badge(done[1], shown: false)?.kind == .failed && BlockActions.badge(done[0], shown: false) == nil
                  && BlockActions.badge(done[0], shown: true)?.kind == .succeeded)
            check("blocks: picked in and out, in the order picked", BlockActions.toggle(3, in: BlockActions.toggle(5, in: [])) == [5, 3]
                  && BlockActions.toggle(5, in: [5, 3]) == [3])
            check("blocks: several, oldest first, as they're copied", BlockActions.transcript(BlockActions.chronological([done[1], done[0]]).map {
                BlockActions.entry(command: $0.command, output: $0.command == "ls" ? "a.txt" : "")
            }) == "$ ls\na.txt\n\n$ false" && BlockActions.selectionLabel(2) == "2 commands selected")
        }
        do {
            // Git Graph's filters: git does the filtering, from the whole history.
            var f = GraphFilter()
            check("graph filter: none is every branch", f.isEmpty && f.script().contains("--all") && !f.script().contains("--author"))
            f.user = "Jo O'Neil"; f.days = 7; f.path = "src/a b"; f.branch = "main"
            let s = f.script()
            check("graph filter: user, date, path and branch go to git log", s.contains("git log 'main'") && s.contains("--author='^Jo O'\\''Neil <'")
                  && s.contains("--since='7 days ago'") && s.contains("-- 'src/a b'\n") && f.keepsAncestry == false)
            f = GraphFilter(); f.text = "fix"
            check("graph filter: text searches messages, ignoring case", f.script().contains("--grep='fix' -F -i") && f.script().contains("--topo-order"))
        }
        do {
            // Which agent a command started, for continuing it with the command Settings has for it.
            check("agents: a command's agent, through npx or a full path", AgentResume.agent(typed: "claude --model x") == "claude"
                  && AgentResume.agent(typed: "npx codex") == "codex" && AgentResume.agent(typed: #"& 'C:\tools\agy.exe' -c"#) == "agy"
                  && AgentResume.agent(typed: "git status") == nil && AgentResume.command(continuing: "npx codex") == "codex resume --last")
        }
        do {
            // Command History: PowerShell's file (a backtick ends each line of a command but its last), bash's, newest first.
            let ps = HistoryFile.parsePowerShell("cd C:\\x\r\nGet-ChildItem |`\r\n  Select Name\r\ngit status\r\ncd C:\\x\r\n")
            check("history: PowerShell's file, a command over two lines kept whole", ps == ["cd C:\\x", "Get-ChildItem |\n  Select Name", "git status", "cd C:\\x"], "\(ps)")
            check("history: newest first, each once", HistoryFile.newestFirst(ps) == ["cd C:\\x", "git status", "Get-ChildItem |\n  Select Name"])
            check("history: bash's, its times left out", HistoryFile.parse("#1700000000\nls -la\n: 1700000001:0;make\n") == ["ls -la", "make"])
            // Clearing only the scrollback leaves the screen as it is.
            let (t, _) = make(10, 3)
            feed(t, "1\r\n2\r\n3\r\n4\r\n5")
            t.clearScrollback()
            check("clear: the scrollback alone goes, the screen stays", t.scrollback.count == 0 && row(t, 0) == "3" && row(t, 2) == "5" && t.cursorY == 2)
        }
        do {
            // A line that runs off the end of a row goes on onto the next; a row cleared and printed over isn't its rest.
            let (t, _) = make(10, 5)
            feed(t, "0123456789abcde")
            check("wrapping: a long line runs on onto the next row", t.screen[0].wrapped)
            feed(t, "\u{1b}[2;1H\u{1b}[Kfinal")
            check("wrapping: a row cleared from its start and printed over isn't the line above's rest",
                  !t.screen[0].wrapped && row(t, 1) == "final")
            feed(t, "\u{1b}[1;1H0123456789xyz")
            check("wrapping: running off the end again joins them again", t.screen[0].wrapped)
            // A shell redrawing a long command: back to where it starts, cleared from there, printed again.
            feed(t, "\u{1b}[1;4H\u{1b}[J3456789ABC")
            check("wrapping: a redraw from the middle of a row keeps the line whole", t.screen[0].wrapped && row(t, 1) == "ABC")
            feed(t, "\u{1b}[2;1H\u{1b}[L")
            check("wrapping: a line put in under a row ends its run", !t.screen[0].wrapped && row(t, 1) == "")
            feed(t, "\u{1b}[1;1H0123456789xyz\u{1b}[2;1H\u{1b}[2K")
            check("wrapping: clearing the whole next row ends it too", !t.screen[0].wrapped)
        }
        do {
            // Find in a file: the three toggles, separately and together.
            let text = "Cat cat concat\ncat.dog (cat)\nline three\n"
            func count(_ q: String, _ o: EditorFindOptions) -> Int? {
                (try? EditorFind.expression(q, o)).map { EditorFind.matches(of: $0, in: text).ranges.count }
            }
            check("find in file: ignores case by default", count("cat", EditorFindOptions()) == 5)
            check("find in file: match case", count("Cat", EditorFindOptions(matchCase: true)) == 1)
            check("find in file: whole word", count("cat", EditorFindOptions(wholeWord: true)) == 4)
            check("find in file: both", count("cat", EditorFindOptions(matchCase: true, wholeWord: true)) == 3)
            check("find in file: text isn't a pattern", count("cat.dog", EditorFindOptions()) == 1 && count(".", EditorFindOptions()) == 1 && count("(cat)", EditorFindOptions()) == 1)
            check("find in file: regex", count("c.t", EditorFindOptions(regex: true)) == 5 && count("^cat", EditorFindOptions(regex: true)) == 2)
            check("find in file: bad regex", count("(", EditorFindOptions(regex: true)) == nil)
            check("find in file: empty matches don't count", count("x*", EditorFindOptions(regex: true)) == 0)
            // Plain search has to find exactly what the regex engine does, on awkward text and on random text.
            func same(_ q: String, _ t: String, _ o: EditorFindOptions) -> Bool {
                guard let e = try? EditorFind.expression(q, o) else { return false }
                return FindBuffer(t).matches(of: q, o).ranges == EditorFind.matches(of: e, in: t).ranges
            }
            let combos = [EditorFindOptions(), EditorFindOptions(matchCase: true), EditorFindOptions(wholeWord: true), EditorFindOptions(matchCase: true, wholeWord: true)]
            let awkward = [("aa", "aaaaa"), ("cat", "cat"), ("cat", "ca"), ("a", "a a_a a-a 1a"), ("ab", "abab ab"), (".", "a.b."), ("(x", "(x (x)"), ("-a", "b-a -a"), ("é", "é cé é"), ("x", "😀x😀 x"), ("cat", "“cat” cat’s")]
            check("find in file: plain matches regex on awkward text", awkward.allSatisfy { q, t in combos.allSatisfy { same(q, t, $0) } })
            var seed: UInt64 = 42
            func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
            let alphabet = Array("abAB_ 1.-\n")
            var agree = true
            for _ in 0..<400 {
                let t = String((0..<next(60)).map { _ in alphabet[next(alphabet.count)] })
                let q = String((0..<(1 + next(4))).map { _ in alphabet[next(alphabet.count)] })
                if !combos.allSatisfy({ same(q, t, $0) }) { agree = false }
            }
            check("find in file: plain matches regex on random text", agree)
            check("find in file: plain search used when it can be", FindBuffer.canSearch("cat", EditorFindOptions()) && !FindBuffer.canSearch("cat", EditorFindOptions(regex: true)) && !FindBuffer.canSearch("é", EditorFindOptions()) && FindBuffer.canSearch("é", EditorFindOptions(matchCase: true)))
            let ranges = [NSRange(location: 5, length: 1), NSRange(location: 10, length: 1)]
            check("find in file: starts at or after the caret, then wraps", EditorFind.index(of: ranges, from: 0) == 0 && EditorFind.index(of: ranges, from: 6) == 1 && EditorFind.index(of: ranges, from: 11) == 0 && EditorFind.index(of: [], from: 0) == nil)
            check("find in file: a plain search from lines as UTF-16", FindBuffer(units: Array("ab\nAB".utf16)).matches(of: "ab", EditorFindOptions()).ranges
                  == [NSRange(location: 0, length: 2), NSRange(location: 3, length: 2)])
            let e = try? EditorFind.expression("(\\w+)@(\\w+)", EditorFindOptions(regex: true))
            let mail = "me@host"
            let m = e.flatMap { $0.firstMatch(in: mail, range: NSRange(location: 0, length: mail.utf16.count)) }
            check("find in file: a regex's replacement fills in its groups", m.map { EditorFind.replacement("$2/$1", for: $0, in: mail, e!, regex: true) } == "host/me"
                  && m.map { EditorFind.replacement("$2", for: $0, in: mail, e!, regex: false) } == "$2")
        }
        do {
            // Find in the terminal with VS Code's toggles (Windows' bar), through the file editor's matching.
            let (t, _) = make(40, 5)
            feed(t, "Cat cat concat\r\ncat.dog (cat)\r\n")
            func count(_ q: String, _ o: EditorFindOptions) -> Int? { (try? TerminalSearch.matches(q, in: t, scope: .all, options: o))?.count }
            check("terminal find: ignores case, as the toggle's off", count("cat", EditorFindOptions()) == 5)
            check("terminal find: match case", count("Cat", EditorFindOptions(matchCase: true)) == 1)
            check("terminal find: whole word", count("cat", EditorFindOptions(wholeWord: true)) == 4)
            check("terminal find: a regular expression, and its columns", count("c.t$", EditorFindOptions(regex: true)) == 1
                  && (try? TerminalSearch.matches("^cat", in: t, scope: .all, options: EditorFindOptions(regex: true)))?.contains(SearchMatch(line: t.firstAbs + 1, start: 0, end: 2)) == true)
            check("terminal find: a regular expression that doesn't parse throws", count("(", EditorFindOptions(regex: true)) == nil)
            check("terminal find: the Mac's way, case only with a capital", TerminalSearch.matches("cat", in: t, scope: .all).count == 5
                  && TerminalSearch.matches("Cat", in: t, scope: .all).count == 1)
        }
        do {
            // Logs, line by line as an editor draws them (Windows): a stack trace takes its exception's level, from wherever
            // the drawing starts.
            let log = ["2026-11-08 10:00:00 INFO  app.Main - started",
                       "2026-11-08 10:00:01 ERROR app.Db - query failed",
                       "java.lang.IllegalStateException: closed",
                       "    at app.Db.run(Db.java:42)",
                       "    at app.Main.main(Main.java:7)",
                       "2026-11-08 10:00:02 INFO  app.Main - [OK] retried"]
            let cache = LogPaintCache(format: .builtIn)
            let fromBelow = cache.paint(4, in: log)
            check("logs: a stack trace's line takes its entry's level, drawn first", fromBelow.continues && fromBelow.level == .error && fromBelow.wash == .palette(1))
            check("logs: lines after it don't", cache.paint(5, in: log).level == .info && cache.paint(5, in: log).wash == nil, "\(cache.paint(5, in: log))")
            check("logs: the error line tints", cache.paint(1, in: log).wash == .palette(1) && cache.paint(0, in: log).wash == nil)
            // Markers chosen in one app are a rules file both read: kept in the folder for log formats.
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("solanum-logformats-\(ProcessInfo.processInfo.processIdentifier)")
            let was = LogFormatStore.configFolder
            LogFormatStore.configFolder = dir
            defer {
                LogFormatStore.configFolder = was
                try? FileManager.default.removeItem(at: dir)
            }
            if ProcessInfo.processInfo.environment["SOLANUM_LOG_FORMATS_DIR"] == nil {
                LogFormatStore.setMarker("[OK]", LogStyle(color: .palette(2), bold: true), in: LogFormatStore.allLogsFile)
                let format = LogFormatStore.builtIn
                check("logs: a marker is saved and read back", format.markerStyle("[OK]") == LogStyle(color: .palette(2), bold: true))
                cache.reset(format: format)
                let ok = cache.paint(5, in: log)
                let at = NSString(string: log[5]).range(of: "[OK]")
                check("logs: a marker colors its text", ok.paints.last == LogPaint(range: at, color: .palette(2), bold: true), "\(ok.paints.last.map { "\($0)" } ?? "none")")
                LogFormatStore.setMarker("[OK]", nil, in: LogFormatStore.allLogsFile)
                check("logs: and taken out again", LogFormatStore.builtIn.markerStyle("[OK]") == nil)
            }
        }
        do {
            // Under ConPTY: nothing comes back from scrollback, rows move only to keep the cursor on screen.
            let (t, _) = make(20, 5)
            t.repaintedByConsole = true
            feed(t, "1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7")
            check("console resize: starts with scrollback", t.scrollback.count == 2 && t.cursorY == 4)
            t.resize(cols: 20, rows: 8)
            check("console resize: growing leaves scrollback and rows alone", t.scrollback.count == 2 && t.cursorY == 4
                  && row(t, 0) == "3" && row(t, 4) == "7" && t.screen.count == 8 && row(t, 7) == "",
                  "\(t.scrollback.count) \(t.cursorY)")
            t.resize(cols: 20, rows: 3)
            check("console resize: shrinking keeps the cursor on screen", t.scrollback.count == 4 && t.cursorY == 2
                  && row(t, 2) == "7" && t.scrollback[3].text() == "4" && t.screen.count == 3,
                  "\(t.scrollback.count) \(t.cursorY)")
            t.resize(cols: 10, rows: 3)
            check("console resize: width fits every row", t.screen.allSatisfy { $0.cells.count == 10 } && t.scrollback.count == 4)
        }
        do {
            let (t, _) = make(40, 30)
            let shade = "\u{1b}[48;2;55;55;55m", plain = "\u{1b}[49m", rule = String(repeating: "─", count: 40)
            feed(t, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}claude\r\n\u{1b}]133;C\u{07}")
            feed(t, "\(shade)❯ first question\u{1b}[K\(plain)\r\n\(shade)  second line\u{1b}[K\(plain)\r\n\r\n⏺ answer one\r\n  more\r\n\r\n")
            feed(t, "\(shade)❯ next\(plain)\r\n\r\n⏺ answer two\r\n\r\n\(rule)❯ typing\r\n\(rule)")
            let turns = t.blocks.last.map { t.agentTurns(in: $0) } ?? []
            check("agent turns", turns.count == 2 && turns[0].promptLine == 1 && turns[0].promptEnd == 2 && turns[0].end == 5
                  && t.agentPromptText(turns[0]) == "first question\nsecond line" && turns[1].end == 9,
                  turns.map { "\($0.promptLine)-\($0.promptEnd)-\($0.end)" }.joined(separator: " "))
            // Its input box's top rule with something at its right end ("[Image #8] HUH") is still its top.
            let (t2, _) = make(40, 30)
            feed(t2, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}claude\r\n\u{1b}]133;C\u{07}")
            feed(t2, "\(shade)❯ hi\(plain)\r\n\r\n⏺ hello\r\n\r\n" + String(repeating: "─", count: 24) + " [Image #8] HUH\r\n❯ typing\r\n\(rule)\r\n  status line")
            let turns2 = t2.blocks.last.map { t2.agentTurns(in: $0) } ?? []
            check("agent turns: a rule with a note at its end", turns2.count == 1 && turns2[0].end == 3, turns2.map { "\($0.promptLine)-\($0.end)" }.joined(separator: " "))
            // Nor does a conversation's title, however much of it that takes; its foot's plain. Without one it's only text.
            for (foot, end) in [(rule, 3), ("  text", 8)] {
                let (t3, _) = make(40, 30)
                feed(t3, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}claude\r\n\u{1b}]133;C\u{07}")
                feed(t3, "\(shade)❯ hi\(plain)\r\n\r\n⏺ hello\r\n\r\n───── Make it so that if a t (Branch) ─\r\n❯ typing\r\n  more\r\n\(foot)")
                let turns3 = t3.blocks.last.map { t3.agentTurns(in: $0) } ?? []
                check("agent turns: a title across the box's top" + (end == 3 ? "" : ", with no foot"), turns3.count == 1 && turns3[0].end == end
                      && (end != 3 || t3.currentBlock.flatMap { t3.agentInputRows($0) }?.count == 2), turns3.map { "\($0.promptLine)-\($0.end)" }.joined(separator: " "))
            }
            check("chat: the prompt under a title", ChatLog.hasPrompt(["  hi", "──── A long title that takes the line (Branch) ─", "❯ ", String(repeating: "─", count: 46), "  status"]))
            feed(t, "\u{1b}[2J\u{1b}[H")
            check("ED 2 keeps running block", t.currentBlock?.state == .running && t.currentBlock?.command == "claude")
        }
        do {
            // Claude Code's finished edits: the diff under "⎿ Added …" is what's hidden; the header and summary stay, and
            // an edit still asking for approval (no "⎿") keeps its diff.
            let (t, _) = make(60, 40)
            let rule = String(repeating: "─", count: 60)
            feed(t, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}claude\r\n\u{1b}]133;C\u{07}")
            feed(t, "⏺ Update(README.md)\r\n  ⎿  Added 2 lines\r\n       7\r\n       8 +(Demo line)\r\n       9 +\r\n      10  ## Features\r\n\r\n")
            feed(t, "⏺ Write(a/Example.swift)\r\n  ⎿  Wrote 3 lines to a/Example.swift\r\n       1 struct A {}\r\n       2 \r\n       … +1 line (ctrl+o to expand)\r\n\r\n")
            feed(t, "⏺ Done, both edited.\r\n\r\n⏺ Update(b.swift)\r\n\r\n Do you want to make this edit to b.swift?\r\n       1 -x\r\n       1 +y\r\n\r\n")
            // A shell command's output, then what it changed (the diff folds), then one whose output says "Added" (it stays).
            feed(t, "⏺ Bash(python3 edit.py)\r\n  ⎿  ✓ Built\r\n     ✓ tests\r\n  ⎿  Updated a.swift +1 -1\r\n      141 let a = 1\r\n      142 -old\r\n      142 +new\r\n\r\n")
            feed(t, "⏺ Bash(git add .)\r\n  ⎿  Added 3 files\r\n     done\r\n\r\n")
            feed(t, "⏺ Bash(rm one.swift)\r\n  ⎿  Deleted one.swift -2\r\n       1 -struct One {\r\n       2 -}\r\n  ⎿  Allowed by auto mode\r\n\r\n")
            feed(t, "\(rule)\r\n❯ \r\n\(rule)")
            let hidden = t.blocks.last.map { t.agentEditDiffRanges(in: $0) } ?? []
            check("agent edits: the diffs under finished edits and under a command's changes", hidden == [3...6, 10...12, 26...28, 36...37],
                  hidden.map { "\($0)" }.joined(separator: " "))
        }
        do {
            // The text being typed, a stop at a time from the keyboard (⇧ and the arrows).
            let (t, _) = make(20, 6)
            feed(t, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}echo hello world and")
            let b = t.currentBlock!
            let run = t.commandRun(line: b.commandLine!, col: b.commandCol)
            let text = t.commandText(start: run.start, col: run.col, last: run.last)
            let end = text.stops.count - 1
            check("keys: a stop between every character of a wrapped command", end == 20 && text.index(of: GridPos(line: t.cursorAbs, col: t.cursorX)) == end,
                  "\(end) \(text.stops)")
            check("keys: ⌥← to the word before, ⌥→ to the word's end", text.wordLeft(end) == 17 && text.wordLeft(17) == 11 && text.wordRight(5) == 10)
            check("keys: ⌘ goes to the ends of the whole command", text.lineStart(15) == 0 && text.lineEnd(3) == end)
            if let (lo, hi) = text.cells(5, 10) {
                check("keys: a selection's cells", lo.line == hi.line && t.line(abs: lo.line)?.text(from: lo.col, to: hi.col, trim: false) == "hello")
            } else { check("keys: a selection's cells", false) }
            check("keys: nothing selected between a stop and itself", text.cells(4, 4) == nil)
            // Claude Code's box: ⌘ goes to its row's ends; a row break is a stop of its own.
            let (a, _) = make(30, 8)
            feed(a, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}claude\r\n\u{1b}]133;C\u{07}")
            let rule = String(repeating: "─", count: 30)
            feed(a, "\(rule)❯ one two\r\n  three\r\n\(rule)\u{1b}[3;6H")
            if let rows = a.agentInputRows(a.currentBlock!) {
                let box = a.agentInputText(rows)
                let row2 = box.index(of: GridPos(line: rows.lowerBound + 1, col: 2))
                check("keys: Claude Code's rows", box.stops.count == 14 && row2 == 8 && box.lineEnd(2) == 7 && box.lineStart(10) == 8
                      && box.vertical(3, by: 1) == 11 && box.vertical(11, by: -1) == 3 && box.vertical(3, by: -1) == 0,
                      "\(box.stops)")
            } else { check("keys: Claude Code's rows", false) }
            // An ssh host's prompt has no marks: what's typed after it is found from its shape.
            let (h, _) = make(40, 6)
            feed(h, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}ssh box\r\n\u{1b}]133;C\u{07}\u{1b}]1337;SolanumSSH=/tmp/s\u{07}Welcome!\r\n")
            feed(h, "[me@box ~]$ ")
            h.remoteKeyPressed()
            feed(h, "kubectl get pods")
            let host = h.hostCommandRun()
            check("keys: an ssh host's command starts after its prompt", host?.start == h.cursorAbs && host?.col == 12
                  && host.map { h.commandText(start: $0.start, col: $0.col, last: $0.last).stops.count } == 17, "\(String(describing: host?.col))")
            h.remoteEnterPressed()
            feed(h, "\r\nNAME READY\r\n")
            h.remoteKeyPressed()
            check("keys: nothing to edit while it runs", h.hostCommandRun() == nil)
        }
        do {
            // Clicks in the line being typed.
            let (t, _) = make(20, 6)
            feed(t, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}hello world and more")
            let b = t.currentBlock!
            check("click: in the command", t.shellCursorArrows(b, line: t.cursorAbs - 1, col: 3) == -19,
                  "\(String(describing: t.shellCursorArrows(b, line: t.cursorAbs - 1, col: 3)))")
            check("click: past its end stays at the end", t.shellCursorArrows(b, line: t.cursorAbs, col: 15) == 0)
            check("click: above the command is no place", t.shellCursorArrows(b, line: t.cursorAbs + 3, col: 1) == nil)
            let picked = t.shellSelection(b, start: (t.cursorAbs - 1, 8), end: (t.cursorAbs - 1, 13))
            check("selection: offsets in the command", picked?.from == 6 && picked?.to == 11 && picked?.cursor == 20, "\(String(describing: picked))")
            let clipped = t.shellSelection(b, start: (t.cursorAbs - 1, 16), end: (t.cursorAbs + 2, 0))
            check("selection: clipped to the command", clipped?.from == 14 && clipped?.to == 20, "\(String(describing: clipped))")
            check("selection: outside the command", t.shellSelection(b, start: (t.cursorAbs + 1, 0), end: (t.cursorAbs + 2, 3)) == nil)
            let (a, _) = make(30, 8)
            feed(a, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}claude\r\n\u{1b}]133;C\u{07}")
            let rule = String(repeating: "─", count: 30)
            feed(a, "\(rule)❯ typing here\r\n\(rule)\u{1b}[3;14H")
            let rows = a.agentInputRows(a.currentBlock!)
            check("click: finds Claude Code's input box", rows == (a.screenTopAbs + 2)...(a.screenTopAbs + 2), "\(String(describing: rows)) \(a.cursorAbs)")
            check("click: left in the input box", a.agentCursorArrows(toCol: 4) == -9, "\(a.agentCursorArrows(toCol: 4)) \(a.cursorX)")
            check("click: not past its text", a.agentCursorArrows(toCol: 25) == 0)
            check("click: not into the gutter", a.agentCursorArrows(toCol: 0) == -11)
            check("selection: offsets in Claude Code's input", rows.map { a.agentInputOffset($0, line: $0.lowerBound, col: 8) } == 6)

            // Corner cards: when they're due and what they say.
            check("notices: durations as the Mac writes them", NoticeRules.formatDuration(0.85) == "850ms" && NoticeRules.formatDuration(12.44) == "12.4s"
                  && NoticeRules.formatDuration(185) == "3m 5s" && NoticeRules.formatDuration(4320) == "1h 12m")
            check("notices: a quick command gets none", NoticeRules.commandFinished(command: "ls", duration: 2, exitCode: 0, threshold: 10, place: "t") == nil
                  && NoticeRules.commandFinished(command: "make", duration: 60, exitCode: 0, threshold: 0, place: "t") == nil)
            let failed = NoticeRules.commandFinished(command: "make", duration: 75, exitCode: 2, threshold: 10, place: "Build \u{203A} api")
            check("notices: a long failed command", failed == NoticeRules.Card(title: "Command failed", mark: .failed,
                                                                               lines: ["Build \u{203A} api", "make", "Took 1m 15s \u{00B7} exit 2"]), "\(String(describing: failed))")
            let waiting = NoticeRules.agentStopped(agent: "Claude", waiting: true, worked: 42, prompt: "fix the\ntests", place: "api")
            check("notices: an agent waiting", waiting.title == "Claude needs your input" && waiting.lines == ["api", "\u{276F} fix the tests", "Worked 42.0s"])
            var watch = AgentStopWatch()
            let t0 = Date()
            watch.update(working: true, now: t0)
            watch.update(working: false, now: t0.addingTimeInterval(30))
            let early = watch.settled(now: t0.addingTimeInterval(31), stillStopped: true)
            watch.update(working: true, now: t0.addingTimeInterval(31.5))
            watch.update(working: false, now: t0.addingTimeInterval(50))
            let worked = watch.settled(now: t0.addingTimeInterval(53), stillStopped: true)
            check("notices: an agent's pause isn't a stop; a stop counts from when it began working", early == nil && worked == 50, "\(String(describing: worked))")

            // Open files keeping up with the disk.
            check("file sync: what a signature on disk means", FileSync.action(known: "1 5", now: "1 5", hasUnsavedEdits: false) == .nothing
                  && FileSync.action(known: "1 5", now: "2 9", hasUnsavedEdits: false) == .reload
                  && FileSync.action(known: "1 5", now: "2 9", hasUnsavedEdits: true) == .changedUnderEdits
                  && FileSync.action(known: "1 5", now: nil, hasUnsavedEdits: true) == .deleted)
            let stats = FileSync.parseStats("1\t2026-11-07 10:00:00.1 120 77\n2\t-\nnoise\n", paths: ["/a b", "/c"])
            check("file sync: a host's stats, gone files included", stats["/a b"] == .some("2026-11-07 10:00:00.1 120 77") && stats["/c"] == .some(nil) && stats.count == 2)
            check("file sync: the stat script quotes paths", FileSync.statScript(["/it's"]).contains(#"'/it'\''s'"#))
            let diff = TextDiff.rows(old: ["a", "b", "c", "d"], new: ["a", "B", "c", "d", "e"])
            check("compare: the same lines line up, a change pairs off, an addition stands alone",
                  diff.map(\.kind) == [.same, .changed, .same, .same, .added] && diff[1].left?.text == "b" && diff[1].right?.text == "B"
                  && diff[4].left == nil && diff[4].right?.number == 5, "\(diff.map(\.kind))")

            // Claude's code boxes: code matched from its transcript, tables and quotes from the screen.
            let (cb, _) = make(48, 20)
            feed(cb, "\u{23FA} Run this:\r\n\r\n  git log --oneline --graph --decorate\r\n    --all\r\n\r\n"
                 + "  \u{250C}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{252C}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2510}\r\n"
                 + "  \u{2502} Key \u{2502} Use \u{2502}\r\n"
                 + "  \u{251C}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{253C}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2524}\r\n"
                 + "  \u{2502} J   \u{2502} jump\u{2502}\r\n"
                 + "  \u{2514}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2534}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2518}\r\n\r\n"
                 + "  \u{258E} One more from the same\r\n  \u{258E} incident.\r\n\r\nDone.\r\n")
            let found = cb.snapshot().findBoxes(code: ["git log --oneline --graph --decorate --all"])
            let code = found.first { $0.kind == .code }, table = found.first { $0.kind == .table }, quote = found.first { $0.kind == .quote }
            check("code boxes: a code block, a table and a quote", found.count == 3, found.map { "\($0.kind) \($0.first)-\($0.last)" }.description)
            check("code boxes: code copies as the original, unwrapped", code?.copyText == "git log --oneline --graph --decorate --all" && code?.first == 2 && code?.last == 3)
            check("code boxes: part of the code selected copies as the original",
                  code?.sourceText(from: GridPos(line: 2, col: 10), to: GridPos(line: 3, col: 8), columns: 48) == "--oneline --graph --decorate --all",
                  code?.sourceText(from: GridPos(line: 2, col: 10), to: GridPos(line: 3, col: 8), columns: 48) ?? "-")
            check("code boxes: a table copies as markdown, and HTML", table?.copyText == "| Key | Use |\n|---|---|\n| J | jump |"
                  && table?.html?.contains("<th style") == true, table?.copyText ?? "-")
            check("code boxes: a quote copies without its bar", quote?.copyText == "One more from the same incident.")
            check("code boxes: Claude's folder for a Windows path", ClaudeTranscript.projectFolder(cwd: "C:\\nowhere at all", home: "C:\\nope") == nil)

            // Big pastes in pieces, none cutting a character or a sequence.
            var pasteBytes: [UInt8] = []
            for i in 0..<300 { pasteBytes += Array("\u{1b}[0;0;233;1;0;1_\u{1b}[0;0;233;0;0;1_ line \(i) é ✦ 🌱 \u{1b}[200~x\u{1b}[201~\r".utf8) }
            let pieces = PasteChunks.split(pasteBytes, size: 512)
            let rejoined = pieces.flatMap { $0 }
            let cleanCuts = pieces.dropFirst().allSatisfy { p in
                guard let first = p.first else { return false }
                return first & 0xC0 != 0x80
            } && pieces.allSatisfy { p in
                // Every escape sequence a piece starts, it finishes.
                var esc = false, body = false
                for b in p {
                    if esc { if body { if b >= 0x40 && b <= 0x7E { esc = false; body = false } } else if b == 0x5B { body = true } else { esc = false } }
                    else if b == 0x1B { esc = true }
                }
                return !esc
            }
            check("paste: pieces join up to the paste", rejoined == pasteBytes && pieces.count > 10)
            check("paste: no piece cuts a character or an escape sequence", cleanCuts)
            check("paste: pieces stay near the size", pieces.allSatisfy { $0.count <= 512 + 40 })
            check("paste: small ones go as they are", PasteChunks.split(Array("hi".utf8)) == [Array("hi".utf8)])

            // Icon packs.
            check("icon packs: icons one folder up from the manifest, never outside the extension",
                  IconThemeManifest.inside("C:/p/ext/dist", "./../icons/git.svg", within: "C:/p/ext") == "C:/p/ext/icons/git.svg"
                  && IconThemeManifest.inside("C:/p/ext/dist", "../../evil.svg", within: "C:/p/ext") == nil
                  && IconThemeManifest.inside("C:/p/ext", "icons/a.svg") == "C:/p/ext/icons/a.svg")
            check("icon packs: Catppuccin follows light and dark", IconPackCatalog.shownID(setting: "catppuccin-frappe", isDark: false) == "catppuccin-latte"
                  && IconPackCatalog.shownID(setting: "catppuccin-latte", isDark: true) == "catppuccin-mocha"
                  && IconPackCatalog.shownID(setting: "catppuccin-frappe", isDark: true) == "catppuccin-frappe"
                  && IconPackCatalog.shownID(setting: "material-icon-theme", isDark: false) == "material-icon-theme")
            check("icon packs: font icons' glyphs and colors", IconThemeManifest.glyph("\\E001") == "\u{E001}"
                  && IconThemeManifest.color("#519aba")?.rgb == 0x519ABA && IconThemeManifest.color("#fff8")?.alpha == Float(0x88) / 255)
            check("icon packs: a pack's folder name stays in the packs folder",
                  IconPackCatalog.folderName(packageJSON: Data(#"{"publisher":"pub","name":"a/../b"}"#.utf8)) == "pub.a-..-b"
                  && IconPackCatalog.folderName(packageJSON: Data(#"{"publisher":"../x","name":"b"}"#.utf8)) == nil
                  && IconPackCatalog.folderName(packageJSON: nil) == nil)

            // Pasted images, as Claude Code shows them.
            let (im, _) = make(40, 6)
            feed(im, "\u{276F} look at [Image #3] please\r\n  \u{23BF}  [Image #3] [Image #12]\r\n  \u{23BF}  see [Image #4]\r\n")
            let first = im.line(abs: im.screenTopAbs).map(ImageTokens.tokens) ?? []
            check("images: \"[Image #N]\" in a prompt", first == [ImageTokens.Token(start: 10, length: 10, number: 3)], "\(first)")
            let listed = im.line(abs: im.screenTopAbs + 1).flatMap(ImageTokens.attachments)
            check("images: a sent prompt's attachments", listed?.map(\.number) == [3, 12], "\(String(describing: listed))")
            check("images: an image mentioned in a line isn't an attachment", im.line(abs: im.screenTopAbs).flatMap(ImageTokens.attachments) == nil
                  && im.line(abs: im.screenTopAbs + 2).flatMap(ImageTokens.attachments) == nil)
            // A resumed session numbers from 1 again in the same folder: its new "1.jpg" beside the old "1.png" wins.
            let imageDir = NSTemporaryDirectory() + "solanum-images-\(UUID().uuidString)/"
            try? FileManager.default.createDirectory(atPath: imageDir, withIntermediateDirectories: true)
            _ = FileManager.default.createFile(atPath: imageDir + "1.png", contents: Data([1]),
                                               attributes: [.modificationDate: Date(timeIntervalSinceNow: -3600)])
            _ = FileManager.default.createFile(atPath: imageDir + "1.jpg", contents: Data([2]))
            let newest = ImageTokens.newestFile(1, in: imageDir)?.path
            check("images: a resumed session's new image beats the old one with its number", newest?.hasSuffix("1.jpg") == true
                  && ImageTokens.newestFile(2, in: imageDir) == nil, "\(String(describing: newest))")
            try? FileManager.default.removeItem(atPath: imageDir)

            // NumPy files: a .npy's header and values, Fortran order, a .npz (zip64, as np.savez writes it), deflate.
            func npy(_ descr: String, _ shape: String, fortran: Bool = false, _ values: [UInt8]) -> [UInt8] {
                var h = "{'descr': '\(descr)', 'fortran_order': \(fortran ? "True" : "False"), 'shape': \(shape), }"
                h += String(repeating: " ", count: (64 - (11 + h.utf8.count) % 64) % 64) + "\n"
                return [0x93] + Array("NUMPY".utf8) + [1, 0, UInt8(h.utf8.count & 0xFF), UInt8(h.utf8.count >> 8)] + Array(h.utf8) + values
            }
            func le32(_ v: Int32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> ($0 * 8)) } }
            // 2 × 3 int32, stored column by column: [[0, 1, 2], [10, 11, 12]].
            let fortranBytes = npy("<i4", "(2, 3)", fortran: true, [0, 10, 1, 11, 2, 12].flatMap { le32($0) })
            let fortranFile = NumpyFile(fortranBytes, name: "f.npy")
            check("numpy: a Fortran-order array's rows as NumPy shows them",
                  fortranFile.lines == ["int32  \u{00B7}  shape (2, 3)  \u{00B7}  6 values  \u{00B7}  Fortran order", "",
                                        "     0    1    2", "0    0    1    2", "1   10   11   12"], "\(fortranFile.lines)")
            check("numpy: a 2-D array makes a heatmap", fortranFile.picture?.caption == "2 × 3  \u{00B7}  0 (dark) to 12 (light)"
                  && fortranFile.picture?.bitmap.prefix(2) == [0x42, 0x4D], "\(String(describing: fortranFile.picture?.caption))")
            check("numpy: pickled objects are never read",
                  NumpyFile(npy("|O", "(2,)", [0x80, 4, 0x4E, 0x2E]), name: "o.npy").lines.first?.hasPrefix("Holds Python objects") == true)
            // A stored zip entry with its sizes in a zip64 field.
            let inner = npy("<f8", "(2,)", [0.5, -2].flatMap { d -> [UInt8] in (0..<8).map { UInt8(truncatingIfNeeded: d.bitPattern >> ($0 * 8)) } })
            func le(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> ($0 * 8)) } }
            let zip64 = le(1, 2) + le(16, 2) + le(inner.count, 8) + le(inner.count, 8)
            let entry = le(0x04034B50, 4) + le(45, 2) + le(0, 2) + le(0, 2) + le(0, 4) + le(0, 4) + le(0xFFFF_FFFF, 4) + le(0xFFFF_FFFF, 4)
                + le(5, 2) + le(zip64.count, 2) + Array("x.npy".utf8) + zip64 + inner
            let archive = NumpyFile(entry, name: "d.npz")
            check("numpy: a .npz's arrays, by name", archive.lines.prefix(2) == ["1 array", "  x   float64   (2,)"]
                  && archive.lines.suffix(2) == ["0    0.5", "1   -2.0"], "\(archive.lines)")
            // zlib's raw deflate of 'numpy numpy numpy! ' × 40 then every byte.
            let packed = "cb2bcd2da854c843908ac89c51a151a1e129c4c0c8c4ccc2cac6cec1c9c5cdc3cbc72f2028242c222a262e2129252d232b27afa0a8a4aca2aaa6aea1a9a5ada3aba76f6068646c626a666e6169656d636b67efe0e8e4ece2eae6eee1e9e5ede3ebe71f1018141c121a161e1119151d131b179f9098949c929a969e9199959d939b975f5058545c525a565e5159555d535b57dfd0d8d4dcd2dad6ded1d9d5ddd3dbd73f61e2a4c953a64e9b3e63e6acd973e6ce9bbf60e1a2c54b962e5bbe62e5aad56bd6ae5bbf61e3a6cd5bb66edbbe63e7aedd7bf6eedb7fe0e0a1c3478e1e3b7ee2e4a9d367ce9e3b7fe1e2a5cb57ae5ebb7ee3e6addb77eedebbffe0e1a3c74f9e3e7bfee2e5abd76fdebe7bffe1e3a7cf5fbe7efbfee3e7afdf7ffefefb0f00"
            let packedBytes = stride(from: 0, to: packed.count, by: 2).map { i -> UInt8 in
                let s = packed.index(packed.startIndex, offsetBy: i)
                return UInt8(packed[s..<packed.index(s, offsetBy: 2)], radix: 16) ?? 0
            }
            // The viewer's summary, contrast and axes.
            if case .success(let grid)? = fortranFile.arrays.first?.array, let st = NumpyStats(grid) {
                check("numpy: an array's summary", st.min == 0 && st.max == 12 && st.mean == 6 && st.nan == 0 && st.autoRange == (0, 12),
                      "\(st.min) \(st.max) \(st.mean) \(st.autoRange)")
            } else { check("numpy: an array's summary", false) }
            check("numpy: an axis's ticks are round numbers", NumpyRender.ticks(0, 3, count: 10) == [0, 0.2, 0.4, 0.6, 0.8, 1, 1.2, 1.4, 1.6, 1.8, 2, 2.2, 2.4, 2.6, 2.8, 3]
                  && NumpyRender.ticks(0, 3, count: 10, whole: true) == [0, 1, 2, 3] && NumpyRender.ticks(-7, 103, count: 4) == [0, 20, 40, 60, 80, 100],
                  "\(NumpyRender.ticks(0, 3, count: 10)) \(NumpyRender.ticks(-7, 103, count: 4))")
            let unpacked = Inflate.inflate(packedBytes[...])
            check("numpy: deflate unpacks as zlib packed it",
                  unpacked == Array(String(repeating: "numpy numpy numpy! ", count: 40).utf8) + (0...255).map { UInt8($0) }, "\(unpacked.count) bytes")
            let lifts = [ImageTokens.Lift(top: 300, by: 100), ImageTokens.Lift(top: 100, by: 50)]
            let segs = ImageTokens.segments(lifts)
            check("images: room made above a growing strip", segs.count == 3 && segs[0].from == 300 && segs[0].shift == 0 && segs[1].from == 100 && segs[1].to == 300
                  && segs[1].shift == 100 && segs[2].shift == 150 && ImageTokens.stripShift(top: 100, lifts) == 100 && ImageTokens.stripShift(top: 300, lifts) == 0
                  && ImageTokens.unlift(310, lifts) == 310 && ImageTokens.unlift(150, lifts) == 250 && ImageTokens.unlift(250, lifts) == nil
                  && ImageTokens.unlift(0, lifts) == 100, "\(segs)")
            check("images: how tall a strip grows", ImageTokens.grownHeight(available: 45, cell: 17, tallest: 900, view: 800) == 135
                  && ImageTokens.grownHeight(available: 11, cell: 17, tallest: 900, view: 800) == 130 && ImageTokens.grownHeight(available: 45, cell: 17, tallest: 60, view: 800) == 60
                  && ImageTokens.grownHeight(available: 45, cell: 17, tallest: 30, view: 800) == 45)
            let laid = ImageTokens.wrap([(1600, 900), (400, 400)], in: ImageTokens.Rect(x: 10, y: 0, width: 300, height: 40), bottom: false, minHeight: 12)
            check("images: thumbnails share a row, one height, in order", laid.count == 2 && laid[0].height == laid[1].height
                  && laid[0].x == 10 && laid[1].x > laid[0].maxX && laid[1].maxX <= 310, "\(laid)")
        }
        do {
            check("agent session: by name, also a path or an .exe", Block.namesAgentSession("claude --resume")
                  && Block.namesAgentSession("/opt/bin/claude") && Block.namesAgentSession(#"C:\tools\claude.exe -c"#)
                  && !Block.namesAgentSession("claudette") && !Block.namesAgentSession("cat claude.txt"))
        }
        print("Solanum emulator self-test")
        do {
            let (t, _) = make()
            feed(t, "hello\r\nworld")
            check("print + CRLF", row(t, 0) == "hello" && row(t, 1) == "world" && t.cursorX == 5 && t.cursorY == 1)
        }
        do {
            let (t, _) = make(10, 3)
            feed(t, "0123456789AB")
            check("autowrap", row(t, 0) == "0123456789" && row(t, 1) == "AB" && t.screen[0].wrapped)
        }
        do {
            let (t, _) = make(10, 3)
            feed(t, "a\r\nb\r\nc\r\nd")
            check("scroll into scrollback", t.scrollback.count == 1 && t.scrollback[0].text() == "a" && row(t, 2) == "d")
        }
        do {
            let (t, _) = make()
            feed(t, "abcdef\u{1b}[1;3H\u{1b}[K")
            check("CUP + EL", row(t, 0) == "ab")
            feed(t, "\u{1b}[2J\u{1b}[H")
            check("ED 2", row(t, 0) == "" && t.cursorX == 0)
        }
        do {
            let (t, _) = make()
            feed(t, "\u{1b}[1;31mR\u{1b}[38;5;200mP\u{1b}[38;2;1;2;3mT\u{1b}[0mN")
            let c = t.screen[0].cells
            check("SGR colors", c[0].fg == TermColor.indexed(1) && c[0].flags.contains(.bold)
                  && c[1].fg == TermColor.indexed(200) && c[2].fg == TermColor.rgb(1, 2, 3) && c[3].fg == 0 && c[3].flags.isEmpty)
            feed(t, "\u{1b}[38:2::9:8:7mX\u{1b}[4:3mY")
            check("SGR colon forms", t.screen[0].cells[4].fg == TermColor.rgb(9, 8, 7) && t.screen[0].cells[5].flags.contains(.curlyUnderline))
        }
        do {
            let (t, _) = make()
            feed(t, "main\u{1b}[?1049h")
            check("alt screen enter", t.usingAlt && row(t, 0) == "")
            feed(t, "alt\u{1b}[?1049l")
            check("alt screen exit restores", !t.usingAlt && row(t, 0) == "main" && t.cursorX == 4)
        }
        do {
            let (t, _) = make(10, 5)
            feed(t, "1\r\n2\r\n3\r\n4\r\n5\u{1b}[2;4r\u{1b}[4;1H\n")
            check("scroll region", row(t, 0) == "1" && row(t, 1) == "3" && row(t, 2) == "4" && row(t, 3) == "" && row(t, 4) == "5")
        }
        do {
            let (t, _) = make(10, 3)
            feed(t, "日本x")
            check("wide chars", t.screen[0].cells[0].width == 2 && t.screen[0].cells[1].width == 0 && t.screen[0].cells[4].ch == 0x78 && t.cursorX == 5)
        }
        do {
            let (t, _) = make(10, 4)
            feed(t, "abcdefghijklmno\r\nxyz")
            t.resize(cols: 20, rows: 4)
            check("reflow wider", row(t, 0) == "abcdefghijklmno" && row(t, 1) == "xyz" && t.cursorY == 1 && t.cursorX == 3)
            t.resize(cols: 5, rows: 4)
            let all = (0..<t.scrollback.count).map { t.scrollback[$0].text() } + (0..<4).map { row(t, $0) }
            check("reflow narrower", all.joined(separator: "|").hasPrefix("abcde|fghij|klmno|xyz"), all.joined(separator: "|"))
        }
        do {
            let (t, s) = make()
            feed(t, "\u{1b}[6n\u{1b}[c")
            check("DSR/DA responses", String(decoding: s.sent, as: UTF8.self) == "\u{1b}[1;1R\u{1b}[?62;22c")
        }
        do {
            // The exit status comes while the session is still known, so a lost connection can be reopened where it was.
            let (t, s) = make()
            feed(t, "\u{1b}]1337;SolanumSSH=/tmp/sock\u{07}\u{1b}]7;file://host/srv/app\u{07}"
                 + "\u{1b}]1337;SolanumSSHExit=255\u{07}\u{1b}]1337;SolanumSSH=\u{07}")
            let e = s.sshExit
            check("ssh exit reported before the session clears", e?.0 == 255 && e?.1 == "/tmp/sock" && e?.2 == "/srv/app"
                  && t.sshControlPath == nil, "\(String(describing: e))")
        }
        do {
            // A connection that drops under tmux (or vim, less…) leaves the screen and modes as the remote set them;
            // the session ending puts them back for the shell here, so it isn't stuck on tmux's screen.
            let (t, _) = make()
            feed(t, "main\u{1b}]1337;SolanumSSH=/tmp/sock\u{07}\u{1b}[?1049h\u{1b}[?1000h\u{1b}[?1006h\u{1b}[?1h\u{1b}[?25l\u{1b}[2;3rtmux"
                 + "\u{1b}]1337;SolanumSSHExit=255\u{07}\u{1b}]1337;SolanumSSH=\u{07}")
            check("ssh end restores the screen and modes", !t.usingAlt && t.mouseMode == .none && !t.mouseSGR && !t.appCursorKeys
                  && t.cursorVisible && t.screen[0].text().hasPrefix("main"), "alt=\(t.usingAlt) mouse=\(t.mouseMode)")
        }
        do {
            let (t, _) = make(30, 6)
            feed(t, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}ls -la\r\n\u{1b}]133;C\u{07}file1\r\nfile2\r\n\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}$ ")
            let b = t.blocks.first
            check("OSC 133 blocks", t.blocks.count == 2 && b?.command == "ls -la" && b?.outputLine == 1 && b?.endLine == 2 && b?.exitCode == 0,
                  "\(t.blocks.count) \(b?.command ?? "") \(String(describing: b?.outputLine)) \(String(describing: b?.endLine))")
        }
        do {
            // A command over several lines: the continuation prompt ("> ") marks where it goes on, and isn't part of it.
            let (t, _) = make(40, 12)
            let a = "\u{1b}]133;A\u{07}", b = "\u{1b}]133;B\u{07}", c = "\u{1b}]133;C\u{07}"
            feed(t, a + "$ " + b + "for i in 1 2; do\r\n> " + b + "  echo $i\r\n> " + b + "done\r\n" + c + "1\r\n2\r\n\u{1b}]133;D;0\u{07}")
            feed(t, a + "$ " + b + "npx vite\r\n" + c + "ready on :5173\r\n\r\n")
            let first = t.blocks.first, server = t.blocks.last
            check("multi-line command, without its continuation prompts", first?.command == "for i in 1 2; do\n  echo $i\ndone"
                  && first?.outputLine == 3 && first?.endLine == 4, first?.command ?? "-")
            check("a running command's output ends at its last line so far", server?.state == .running && server.map(t.outputEnd) == 6
                  && server.map(BlockActions.pickable) == true && server.map { BlockActions.offersButtons($0, outputEnd: t.outputEnd(of: $0)) } == true
                  && server.map { BlockActions.offersButtons($0) } == false)
            // Saved and restored (narrower), they're commands again: the same commands, exits and times, not run now.
            let (u, _) = make(30, 12)
            feed(u, t.restorableText(maxLines: 100))
            let r = u.blocks
            check("restored text keeps its commands", r.count == 2 && r[0].command == first?.command && r[0].exitCode == 0 && r[0].restored
                  && r[0].state == .finished && r[1].command == "npx vite" && r[1].state == .finished && r[1].exitCode == nil
                  && u.line(abs: r[0].outputLine ?? 0)?.text() == "1" && u.line(abs: r[1].outputLine ?? 0)?.text() == "ready on :5173"
                  && r[0].continuationCols.count == 2, r.map { "\($0.command)|\($0.state)|\(String(describing: $0.exitCode))" }.description)
            check("a restored command's badge: how long it ran; unknown exit shows no tick",
                  BlockActions.badge(r[1], shown: true)?.kind == .plain && BlockActions.badge(r[0], shown: true)?.kind == .succeeded)
        }
        do {
            let (t, _) = make()
            feed(t, "\u{1b}(0lqk\u{1b}(B")
            check("DEC line drawing", t.screen[0].cells[0].ch == 0x250C && t.screen[0].cells[1].ch == 0x2500)
        }
        do {
            let (t, _) = make()
            feed(t, "e\u{301}x")
            check("combining marks", t.screen[0].extras?[0] == "\u{301}" && t.screen[0].cells[1].ch == 0x78)
        }
        do {
            let (t, _) = make(20, 8)
            feed(t, "see \u{1b}]8;id=1;https://example.com/a\u{1b}\\docs\u{1b}]8;;\u{1b}\\ now")
            let l = t.screen[0]
            check("OSC 8 links", (4...7).allSatisfy { l.links?[$0] == "https://example.com/a" } && l.links?[3] == nil && l.links?[8] == nil)
            feed(t, "\r\u{1b}[K")
            check("OSC 8 erased", t.screen[0].links?.isEmpty ?? true)
            feed(t, String(repeating: "x", count: 18) + "\u{1b}]8;;file:///tmp/f\u{7}abcd\u{1b}]8;;\u{7}")
            t.resize(cols: 10, rows: 8)
            let linked = (0..<4).flatMap { a in (0..<10).filter { t.screen[a].links?[$0] == "file:///tmp/f" }.map { "\(a):\($0)" } }
            check("OSC 8 links reflow", linked == ["1:8", "1:9", "2:0", "2:1"], linked.joined(separator: " "))
        }
        do {
            // Scrolling reuses lines and their cells: what comes back in must be blank, all the way across.
            let t = Terminal(cols: 20, rows: 3, scrollbackLimit: 100)
            feed(t, "long line here!!\r\na\r\nbb\r\nccc\r\n")
            check("scroll: scrollback keeps text", t.scrollback.count == 2 && t.scrollback[0].text() == "long line here!!"
                  && t.scrollback[1].text() == "a", t.scrollback.toArray().map { $0.text() }.description)
            check("scroll: scrollback lines trimmed", t.scrollback[1].cells.count == 1)
            check("scroll: new lines blank and full width", (0..<3).map { row(t, $0) } == ["bb", "ccc", ""]
                  && t.screen.allSatisfy { $0.cells.count == 20 } && t.screen[2].cells.allSatisfy { $0 == Cell() })
            feed(t, "\u{1b}[44m\r\n\r\n")
            check("scroll: erase color fills reused lines", t.screen[2].cells.allSatisfy { $0.bg == TermColor.indexed(4) })
            feed(t, "\u{1b}[0mx\r\n\r\n\r\n")
            check("scroll: plain lines after colored ones", t.screen.allSatisfy { $0.cells.allSatisfy { $0 == Cell() } || $0.text() == "x" })
            let r = Terminal(cols: 10, rows: 4, scrollbackLimit: 100)
            feed(r, "top\r\n\u{1b}[2;4r\u{1b}[2;1Hone\r\ntwo\r\nthree\r\nfour")
            check("scroll: region reuses its line blank", (0..<4).map { row(r, $0) } == ["top", "two", "three", "four"]
                  && r.scrollback.count == 0, (0..<4).map { row(r, $0) }.description)
            feed(r, "\u{1b}[2;1H\u{1b}M")
            check("scroll: reverse index in a region", (0..<4).map { row(r, $0) } == ["top", "", "two", "three"]
                  && r.screen[1].cells.count == 10, (0..<4).map { row(r, $0) }.description)
        }
        do {
            // git, read on either system.
            let status = "C:/Users/me/repo\n# branch.oid 1234567890\0# branch.head main\0# branch.upstream origin/main\0# branch.ab +2 -1\0"
                + "1 M. N... 100644 100644 100644 a b src/app.swift\0" + "1 .M N... 100644 100644 100644 a b README.md\0" + "? notes.txt\0"
            let info = GitInfo(statusOutput: Data(status.utf8))
            check("git: status from Windows' git", info?.root == "C:/Users/me/repo" && info?.branch == "main" && info?.ahead == 2 && info?.behind == 1
                  && info?.changes.count == 3)
            check("git: staged apart from not", info?.changes[0].staged == "M" && info?.changes[0].unstaged == "." && info?.changes[1].staged == "."
                  && info?.changes[1].unstaged == "M" && info?.changes[2].unstaged == "?")
            let refs = "refs/heads/main\0main\03 days ago\nrefs/heads/fix\0fix\01 hour ago\nrefs/remotes/origin/main\0origin/main\03 days ago\n"
                + "refs/remotes/origin/HEAD\0origin/HEAD\03 days ago\nrefs/remotes/origin/wip\0origin/wip\0a week ago\n"
            check("git: branches, with remote twins left out", GitBranch.parse(Data(refs.utf8)).map(\.name) == ["main", "fix", "origin/wip"])
            let log = "c3\n" + ["c3\u{1f}c2 b1\u{1f}Ann\u{1f}100\u{1f}Merge\u{1f}HEAD -> main", "b1\u{1f}c1\u{1f}Ann\u{1f}90\u{1f}Side\u{1f}fix",
                                  "c2\u{1f}c1\u{1f}Ann\u{1f}80\u{1f}Two\u{1f}", "c1\u{1f}\u{1f}Ann\u{1f}70\u{1f}One\u{1f}tag: v1"].joined(separator: "\u{1e}\n")
            let graph = GraphCommit.parse(Data(log.utf8))
            let rows = GraphLayout.rows(graph.commits)
            check("graph: commits and lanes", graph.head == "c3" && rows.count == 4 && rows[0].lane == 0 && rows[1].lane == 1 && rows[2].lane == 0 && rows[3].lane == 0
                  && rows.map(\.width).max() == 2, rows.map { "\($0.lane)/\($0.width)" }.description)
            check("graph: labels, current branch first", GraphLabel.labels(["origin/main", "HEAD -> main", "tag: v1"]).map(\.name) == ["main", "v1"])
            check("diff: kinds of line", [GitDiffKind.of("@@ -1 +1 @@"), .of("+added"), .of("-gone"), .of("--- a/x"), .of(" same")] == [.hunk, .added, .removed, .header, .context])
            let found = WorkspaceMatch.parse(Data("./src/a.swift\012:let x = 1\nREADME.md\03\0see x\n".utf8))
            check("search: matches from grep and git grep", found == [WorkspaceMatch(path: "src/a.swift", line: 12, text: "let x = 1"), WorkspaceMatch(path: "README.md", line: 3, text: "see x")])
            let urls = TextLinks.urls(in: "see https://example.com/a?b=1, or localhost:3000.")
            check("links: web addresses, punctuation left off", urls.map(\.url.absoluteString) == ["https://example.com/a?b=1", "http://localhost:3000"])
            check("agents: what continues them after a restart",
                  AgentResume.command(continuing: "claude") == "claude -c" && AgentResume.command(continuing: "npx codex --model x") == "codex resume --last"
                  && AgentResume.command(continuing: #"C:\Users\me\.local\bin\claude.exe --verbose"#) == "claude -c"
                  && AgentResume.command(continuing: "git commit -m claude") == nil && AgentResume.command(continuing: "npm test") == nil)
            check("beautify: JSON", (try? Prettifier.format(#"{"a":1,"b":[1,2],"c":{}}"#, as: .json)) == "{\n  \"a\": 1,\n  \"b\": [\n    1,\n    2\n  ],\n  \"c\": {}\n}\n")
            check("beautify: YAML", Prettifier.yaml("a:    1\nb:\n    c:  2\n\n\n\nd: 3  \n") == "a: 1\nb:\n  c: 2\n\nd: 3\n")
            let xml = try? Prettifier.indentXML("<?xml version=\"1.0\"?><root><a x=\"1\">hi</a><b><c/></b><!-- note --></root>")
            check("beautify: XML", xml == "<?xml version=\"1.0\"?>\n<root>\n  <a x=\"1\">hi</a>\n  <b>\n    <c/>\n  </b>\n  <!-- note -->\n</root>\n", xml ?? "failed")
            check("beautify: XML left open is reported", (try? Prettifier.indentXML("<a><b></a>")) == nil)
            check("beautify: which files", SyntaxLanguage(path: #"C:\x\app.config"#) == .xml && SyntaxLanguage(path: "/a/b.yml") == .yaml
                  && SyntaxLanguage(path: "notes.txt") == nil)
            let md = MarkdownDoc.parse("# Title\n\nSome **bold** and *it*, `code` and [a link](https://x.y).\n\n- one\n  more\n- [x] done\n\n```swift\nlet a = 1\n```\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n---\n> quoted\n")
            check("markdown: blocks", md.count == 8, String(describing: md))
            if md.count == 8, case .paragraph(let spans) = md[1], case .listItem(_, _, let checked, _) = md[3] {
                check("markdown: inline styles", spans.map(\.style) == [.plain, .bold, .plain, .italic, .plain, .code, .plain, .link("https://x.y"), .plain] && checked == true,
                      String(describing: spans))
            }
            let jsonTokens = SyntaxScanner.tokens(in: #"{"a": 1, "b": true} // note"#, as: .json).map(\.token)
            check("syntax: JSON keys, numbers, literals, comments", jsonTokens == [.key, .number, .key, .literal, .comment], String(describing: jsonTokens))
            let yamlTokens = SyntaxScanner.tokens(in: "name: \"x\" # c\nlist:\n  - true\n", as: .yaml).map(\.token)
            check("syntax: YAML", yamlTokens == [.key, .string, .comment, .key, .literal], String(describing: yamlTokens))
            let xmlTokens = SyntaxScanner.tokens(in: #"<a x="1">&amp;</a>"#, as: .xml).map(\.token)
            check("syntax: XML", xmlTokens == [.punctuation, .tag, .punctuation, .attribute, .punctuation, .string, .entity, .punctuation, .tag, .punctuation],
                  String(describing: xmlTokens))
            let jsonl = [
                #"{"type":"user","message":{"content":"first question"}}"#,
                #"{"type":"assistant","message":{"content":[{"type":"text","text":"First answer"}]}}"#,
                #"{"type":"user","message":{"content":[{"type":"image"},{"type":"text","text":"[Image #2] latest question"}]}}"#,
                #"{"type":"user","isMeta":true,"message":{"content":[{"type":"text","text":"[Image: source: /tmp/x.png]"}]}}"#,
                #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash"}]}}"#,
                #"{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}"#,
                #"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"a subagent"}]}}"#,
                ###"{"type":"assistant","message":{"content":[{"type":"text","text":"## Done\n- **Fixed** the `card`."}]}}"###,
            ].joined(separator: "\n")
            let exchange = ClaudeTranscript.lastExchange(Data(jsonl.utf8))
            check("agent card: the latest prompt and Claude's answer, from its transcript",
                  exchange.prompt == "[Image #2] latest question" && exchange.reply.map { ClaudeTranscript.summary($0) } == "Done",
                  String(describing: exchange))
            check("indentation: a file's own way wins, else the settings",
                  Indentation.detect("def f():\n    x = 1\n    if x:\n        y()\n", spaces: true, size: 2) == Indentation(tabs: false, size: 4)
                  && Indentation.detect("a:\n  b:\n    c: 1\n  d: 2\n", spaces: true, size: 4) == Indentation(tabs: false, size: 2)
                  && Indentation.detect("all:\n\tcc a.c\n\tcc b.c\n", spaces: true, size: 4) == Indentation(tabs: true, size: 4)
                  && Indentation.detect("no indent here\n", spaces: true, size: 4) == Indentation(tabs: false, size: 4)
                  && Indentation.detect("", spaces: true, size: 4, tabsByDefault: true).tabs
                  && Indentation.detect("/*\n * doc\n */\nint x;\n", spaces: true, size: 4) == Indentation(tabs: false, size: 4))
            let four = Indentation(tabs: false, size: 4)
            check("indentation: Tab to the next stop, Backspace back to the one before",
                  four.spaces(at: 0) == "    " && four.spaces(at: 2) == "  " && four.spaces(at: 5) == "   "
                  && four.backspace(at: 8, spacesBefore: 8) == 4 && four.backspace(at: 6, spacesBefore: 6) == 2
                  && four.column(of: "\tab"[...].utf16, upTo: 2) == 5)
            check("syntax: every code grammar compiles", CodeLanguage.allCases.allSatisfy { $0.grammar.regex.pattern != "(?!)" && $0.grammar.kinds.count == $0.grammar.regex.numberOfCaptureGroups })
            check("syntax: languages by name, extension and #! line",
                  SyntaxLanguage(path: "/a/run.sh") == .code(.shell) && SyntaxLanguage(path: ".zshrc") == .code(.shell)
                  && SyntaxLanguage(path: "Dockerfile") == .code(.dockerfile) && SyntaxLanguage(path: "x.d.ts") == .code(.javascript)
                  && SyntaxLanguage(path: "a.py") == .code(.python) && SyntaxLanguage(path: "README.md") == .code(.markdown)
                  && SyntaxLanguage(path: "tsconfig.json") == .json && SyntaxLanguage(firstLine: "#!/usr/bin/env python3") == .code(.python)
                  && SyntaxLanguage(firstLine: "#!/bin/bash -e") == .code(.shell) && SyntaxLanguage(firstLine: "hello") == nil
                  && SyntaxLanguage(path: "a.py")?.canFormat == false)
            let pyTokens = SyntaxScanner.tokens(in: "def f(self, x=1):  # c\n    return 'a#b' if obj.default else None\n", as: .code(.python)).map(\.token)
            check("syntax: Python", pyTokens == [.keyword, .function, .variable, .number, .comment, .keyword, .string, .keyword, .keyword, .literal],
                  String(describing: pyTokens))
            // An ini / .properties value is one string: digits inside a password or URL aren't numbers; a whole-value
            // number or boolean is, and placeholders and continuations inside a value are picked out.
            let props = "# c\nTOKEN=6QlAD9z-west-2\nserver.port = 8080\nssl: true\nurl=jdbc:x://h:5432/?a=b\nuser=${DB_USER:admin}\nmulti=one \\\n  two\n[section]\n"
            let propTokens = SyntaxScanner.tokens(in: props, as: .code(.ini))
            let propText = { (t: SyntaxToken) in propTokens.filter { $0.token == t }.map { (props as NSString).substring(with: $0.range) } }
            check("syntax: properties values", propText(.comment) == ["# c"] && propText(.number) == ["8080"] && propText(.literal) == ["true"]
                  && propText(.key) == ["TOKEN", "server.port", "ssl", "url", "user", "multi"] && propText(.variable) == ["${DB_USER:admin}"]
                  && propText(.string).contains("one \\\n  two") && propText(.string).contains("jdbc:x://h:5432/?a=b") && propText(.type) == ["[section]"]
                  && propText(.punctuation).filter { $0 == "\\" }.count == 1)
            let shTokens = SyntaxScanner.tokens(in: "echo \"$HOME\" ${x} -n # c\nformat=1\n", as: .code(.shell)).map(\.token)
            check("syntax: shell", shTokens == [.function, .string, .variable, .attribute, .comment, .number], String(describing: shTokens))
            check("file kinds", FileKind(name: "a.PNG") == .image && FileKind(name: #"C:\x\run.ps1"#) == .code && FileKind(name: ".bashrc") == .other
                  && VSCodeLanguages.id(forFileName: "Dockerfile") == "dockerfile" && VSCodeLanguages.id(forFileName: "x.d.ts") == "typescript")
            check("markdown: snake_case isn't italic", MarkdownDoc.inline("a snake_case_name").count == 1)
            // A commit's page: its files (one renamed) with their line counts, from a Windows repository's top folder.
            let commitOut = "C:/Users/me/repo\nabc123\u{1f}abc1\u{1f}Ann\u{1f}2 days ago\u{1f}Fix it\nparent1\u{1e}"
                + "M\0src/a.swift\0R100\0old.txt\0new.txt\0\u{1e}" + "3\t1\tsrc/a.swift\0" + "0\t0\t\0old.txt\0new.txt\0"
            let commit = GitCommitReport(output: Data(commitOut.utf8))
            check("commit: its files and line counts", commit?.root == "C:/Users/me/repo" && commit?.subject == "Fix it" && commit?.base == "parent1"
                  && commit?.files.map(\.path) == ["src/a.swift", "new.txt"] && commit?.files[1].oldPath == "old.txt" && commit?.added == 3 && commit?.removed == 1,
                  String(describing: commit?.files))
            let diff = GitPageLine.parse(Data("diff --git a/x b/x\n@@ -4,2 +4,3 @@ func\r\n same\n-gone\n+new\n+more\n\\ No newline at end of file\n".utf8))
            check("commit: a file's lines, numbered", diff.map(\.kind) == [.hunk, .context, .removed, .added, .added] && diff[1].old == 4 && diff[1].new == 4
                  && diff[2].old == 5 && diff[3].new == 5 && diff[4].new == 6 && diff[0].text == "@@ -4,2 +4,3 @@ func", diff.description)
            // Worktrees: the list as git 2.36+ writes it (NULs) and as older gits do (lines), then each one's details.
            let wtList = "worktree /r/app\0HEAD aaa111\0branch refs/heads/main\0\0worktree /r/app.worktrees/fix\0HEAD bbb222\0branch refs/heads/solanum/fix\0\0"
                + "worktree /r/old\0HEAD ccc333\0detached\0prunable gitdir file points to non-existent location\0\0"
            let wtDetails = "/r/app\u{1f}0\t0\u{1f}3\u{1f}2 hours ago\u{1f}1700000000\u{1e}/r/app.worktrees/fix\u{1f}1\t4\u{1f}0\u{1f}12 days ago\u{1f}1699000000\n\u{1e}"
            let wts = GitWorktree.parse(Data((wtList + "\u{1d}" + wtDetails).utf8))
            check("worktrees: listed, the main one first", wts.map(\.name) == ["app", "fix", "old"] && wts.map(\.isMain) == [true, false, false]
                  && wts[1].branch == "solanum/fix" && wts[2].branch == nil && wts[2].shownBranch == "ccc333" && wts[2].prunable, String(describing: wts))
            check("worktrees: against the main one", wts[0].ahead == nil && wts[0].changes == 3 && wts[1].behind == 1 && wts[1].ahead == 4
                  && wts[1].changes == 0 && wts[1].lastCommit == "12 days ago" && wts[1].lastCommitTime == 1699000000 && wts[2].changes == nil, String(describing: wts))
            check("worktrees: a forgotten one", wts[1].isStale(now: 1699000000 + 8 * 86400) && !wts[1].isStale(now: 1699000000 + 86400) && !wts[0].isStale(now: 1800000000))
            let oldGit = GitWorktree.parse(Data("worktree /r/app\nHEAD aaa\nbranch refs/heads/main\n\nworktree /r/b\nHEAD bbb\nbranch refs/heads/b\nlocked\n\n\u{1d}".utf8))
            check("worktrees: an older git's lines", oldGit.map(\.path) == ["/r/app", "/r/b"] && oldGit[1].locked && oldGit[1].branch == "b", String(describing: oldGit))
            check("worktrees: where a new one goes", GitWorktree.suggestedPath(repository: "/r/app/", branch: "solanum/fix") == "/r/app.worktrees/solanum-fix")
            // Each worktree's lines since it parted from the main one's commit; a worker's worktree; where each one is.
            let wtLines = "/r/app\u{1f}0\t0\u{1f}3\u{1f}now\u{1f}1700000000\u{1f} 2 files changed, 5 insertions(+)\u{1e}"
                + "/r/app/.claude/worktrees/fix-login\u{1f}0\t2\u{1f}0\u{1f}now\u{1f}1700000000\u{1f} 3 files changed, 42 insertions(+), 7 deletions(-)\u{1e}"
                + "/r/app.worktrees/b\u{1f}0\t0\u{1f}0\u{1f}now\u{1f}1700000000\u{1f}\u{1e}"
            let wtLinesList = "worktree /r/app\0HEAD a\0branch refs/heads/main\0\0worktree /r/app/.claude/worktrees/fix-login\0HEAD b\0branch refs/heads/solanum/fix-login\0\0"
                + "worktree /r/app.worktrees/b\0HEAD c\0branch refs/heads/b\0\0worktree /home/me/metal\0HEAD d\0branch refs/heads/metal\0\0"
            let lined = GitWorktree.parse(Data((wtLinesList + "\u{1d}" + wtLines).utf8))
            check("worktrees: lines of work against the main one", lined.count == 4 && lined[0].added == 5 && lined[0].removed == 0 && lined[1].added == 42
                  && lined[1].removed == 7 && lined[2].added == 0 && lined[2].removed == 0 && lined[3].added == nil, String(describing: lined.map { ($0.added, $0.removed) }))
            check("worktrees: shortstat read", GitWorktree.parseShortstat(" 1 file changed, 1 deletion(-)")! == (0, 1)
                  && GitWorktree.parseShortstat("fatal: bad revision") == nil && GitWorktree.parseShortstat("")! == (0, 0))
            check("worktrees: a Solanum worker's", lined[1].solanumWorker == "fix-login" && lined[0].solanumWorker == nil && lined[2].solanumWorker == nil
                  && GitWorktree(path: "C:\\r\\app\\.claude\\worktrees\\x").solanumWorker == "x")
            check("worktrees: where each one is, as the table says", lined[0].shownFolder(main: "/r/app", home: "/r") == "~/app"
                  && lined[1].shownFolder(main: "/r/app/", home: nil) == ".claude/worktrees/fix-login"
                  && lined[2].shownFolder(main: "/r/app", home: nil) == "…/app.worktrees/b" && lined[3].shownFolder(main: "/r/app", home: "/home/me") == "~/metal",
                  [lined[0].shownFolder(main: "/r/app", home: "/r"), lined[1].shownFolder(main: "/r/app/", home: nil), lined[2].shownFolder(main: "/r/app", home: nil)].joined(separator: " "))
            var sortable = lined
            sortable[2].lastCommitTime = 1700000500
            sortable[3].lastCommitTime = 1600000000
            sortable[3].changes = 0
            sortable.append(GitWorktree(path: "/r/gone", prunable: true))
            check("worktrees: in the order they're listed", GitWorktree.sortedForDisplay(sortable.reversed(), now: 1700000600).map(\.name) == ["app", "fix-login", "b", "metal", "gone"],
                  GitWorktree.sortedForDisplay(sortable.reversed(), now: 1700000600).map(\.name).joined(separator: " "))
            check("worktrees: Solanum's worktrees folder isn't a change", GitWorktree.script.contains("status --porcelain -- ':/' ':(top,exclude).claude/worktrees'")
                  && GitRepoScan.script(root: "/p", home: nil).contains(":(top,exclude).claude/worktrees"))
            // The Clean up sheet: what removing each old worktree loses, whether it starts ticked, and how it goes.
            var dirty = GitWorktree(path: "/r/it's dirty", branch: "d", ahead: 2, changes: 3)
            let cleanWt = GitWorktree(path: "/r/clean", branch: "c", ahead: 0, changes: 0)
            let question = GitWorktree.question([cleanWt, dirty], main: "/r", home: nil)
            check("worktrees: what Claude's asked of them", question.contains("- \(cleanWt.path) (") && question.contains("): clean") && question.contains("3 uncommitted") && question.hasSuffix("Don't remove anything yet."), question)
            check("worktrees: what cleaning up loses", wts[2].lossText == "folder gone" && wts[1].lossText == "↑4 not merged" && cleanWt.lossText == "clean"
                  && dirty.lossText == "3 uncommitted · ↑2 not merged" && GitWorktree(path: "/r/x", changes: nil).lossText == "couldn't look inside",
                  [wts[2], wts[1], cleanWt, dirty].map(\.lossText).joined(separator: " | "))
            check("worktrees: ticked when nothing's lost", wts[2].removedByDefault && cleanWt.removedByDefault && !wts[1].removedByDefault && !dirty.removedByDefault)
            check("worktrees: removed as they need", wts[2].cleanupScript == "git worktree prune" && cleanWt.cleanupScript == "git worktree remove '/r/clean'"
                  && wts[1].cleanupScript == "git worktree remove '/r/app.worktrees/fix'" && dirty.cleanupScript == "git worktree remove --force '/r/it'\\''s dirty'",
                  [wts[2], wts[1], cleanWt, dirty].map(\.cleanupScript).joined(separator: " | "))
            dirty.locked = true
            check("worktrees: a locked one isn't ticked", dirty.lossText == "locked" && !dirty.removedByDefault)
            // Local branches: the one checked out, against their upstreams (one gone, one with none).
            let branches = GitLocalBranch.parse(Data(("*\u{1f}main\u{1f}origin/main\u{1f}[ahead 2, behind 1]\u{1f}1700000000\n"
                + " \u{1f}solanum/fix\u{1f}\u{1f}\u{1f}1690000000\n \u{1f}old\u{1f}origin/old\u{1f}[gone]\u{1f}1600000000\n \u{1f}rel\u{1f}origin/rel\u{1f}\u{1f}1500000000\n").utf8))
            check("branches: listed with their upstreams", branches.map(\.name) == ["main", "solanum/fix", "old", "rel"] && branches[0].isHead && !branches[1].isHead
                  && branches[0].ahead == 2 && branches[0].behind == 1 && branches[1].upstream == nil && branches[1].ahead == nil && branches[2].ahead == nil
                  && branches[3].ahead == 0 && branches[3].behind == 0 && branches[3].lastCommitTime == 1500000000, String(describing: branches))
            // Repositories inside a folder: a dirty one ahead of its upstream, a detached one, a worktree; the folder itself isn't listed.
            let repoOut = "./b/api\u{1f}\u{1f}develop\u{1f}3\u{1f}1\t2\u{1f}2 days ago\u{1f}1700000000\u{1f}Retry slide conversion\u{1e}./a\u{1f}\u{1f}@abc1234\u{1f}0\u{1f}\u{1f}\u{1f}\u{1e}"
                + "./a-feature\u{1f}L\u{1f}feature\u{1f}0\u{1f}0\t0\u{1f}now\u{1f}1700000001\u{1e}"
            let inRepos = GitRepoScan.parse(Data(repoOut.utf8), root: "/p/")
            check("repositories inside: in words, with the last commit's subject", inRepos[2].stateWords.map(\.text) == ["3 changed", "↑2 to push", "↓1 to pull"]
                  && inRepos[2].lastCommitLine == "Last commit 2 days ago · Retry slide conversion" && inRepos[0].lastCommitLine == nil
                  && inRepos[1].stateWords.map(\.text) == ["clean"] && GitRepoScan.title(shownRoot: "~/Projects") == "~/Projects isn't a repository"
                  && GitRepoScan.subtitle(found: 5).hasPrefix("5 repositories inside it · looked 3 levels down"), String(describing: inRepos.map(\.stateWords)))
            check("repositories inside: parsed", inRepos.map(\.path) == ["/p/a", "/p/a-feature", "/p/b/api"] && inRepos[0].detached && inRepos[0].branch == "abc1234"
                  && inRepos[0].ahead == nil && inRepos[1].linked && inRepos[2].changes == 3 && inRepos[2].behind == 1 && inRepos[2].ahead == 2
                  && inRepos[2].relativePath(from: "/p") == "b/api" && GitRepoScan.inside("/p/b", inRepos) == 1, String(describing: inRepos))
            // A worktree of a repository found too is folded into it; one of a repository elsewhere stays.
            let wtOut = "./a\u{1f}\u{1f}main\u{1f}0\u{1f}\u{1f}\u{1f}\u{1e}./a.worktrees/x\u{1f}L/p/a/.git\u{1f}x\u{1f}0\u{1f}\u{1f}\u{1f}\u{1e}"
                + "./other/y\u{1f}L/q/z/.git\u{1f}y\u{1f}0\u{1f}\u{1f}\u{1f}\u{1e}./sub\u{1f}L/p/a/.git/modules/sub\u{1f}main\u{1f}0\u{1f}\u{1f}\u{1f}\u{1e}"
            let withWorktrees = GitRepoScan.parse(Data(wtOut.utf8), root: "/p")
            let folded = GitRepoScan.folded(withWorktrees)
            check("repositories inside: worktrees counted with their repository", withWorktrees[1].mainRepo == "/p/a" && withWorktrees[3].mainRepo == nil
                  && folded.map(\.path) == ["/p/a", "/p/other/y", "/p/sub"] && folded[0].worktrees == 1, String(describing: folded.map { ($0.path, $0.worktrees) }))
            check("repositories inside: not the whole disk", !GitRepoScan.shouldScan("/") && !GitRepoScan.shouldScan("/Volumes/") && GitRepoScan.shouldScan("/private/tmp/x") && !GitRepoScan.shouldScan("C:/")
                  && GitRepoScan.shouldScan("/Users/me/Projects") && GitRepoScan.shouldScan("C:/Users/me"))
            let homeScript = GitRepoScan.script(root: "/Users/me", home: "/Users/me")
            check("repositories inside: a home folder's guarded folders are left out", homeScript.contains("-path './Documents'")
                  && !GitRepoScan.script(root: "/Users/me/Documents", home: "/Users/me").contains("-path './Documents'")
                  && GitRepoScan.script(root: "/Users", home: "/Users/me").contains("-path './me/Library'"))
            // Projects: workers asked for, checked; the brief; a call and its answer on the socket.
            check("projects: names made usable", ProjectTools.cleanName("Fix Login!") == "fix-login" && ProjectTools.cleanName("  --  ") == nil
                  && ProjectTools.cleanName("csv_export 2") == "csv-export-2")
            let okWorkers = ProjectTools.validate([["name": "Fix login", "task": "Trim the name."], ["name": "docs", "task": "Write it."]], existing: [], room: 6)
            if case .success(let w) = okWorkers { check("projects: workers checked", w.map(\.name) == ["fix-login", "docs"]) } else { check("projects: workers checked", false) }
            func refusal(_ r: Result<[(name: String, task: String)], ProjectTools.ProjectError>) -> String { if case .failure(let e) = r { return e.message } else { return "" } }
            check("projects: a name taken, a missing task, too many", refusal(ProjectTools.validate([["name": "docs", "task": "x"]], existing: ["docs"], room: 6)).contains("already")
                  && refusal(ProjectTools.validate([["name": "a", "task": " "]], existing: [], room: 6)).contains("no task")
                  && refusal(ProjectTools.validate([["name": "a", "task": "x"], ["name": "b", "task": "x"]], existing: [], room: 1)).contains("so 1 more can start"))
            check("projects: a worker's brief", ProjectTools.brief(name: "docs", task: "Write the export docs.", project: "Solanum").contains("You're \"docs\", a worker in the Solanum project \"Solanum\"")
                  && ProjectTools.brief(name: "docs", task: "Write the export docs.", project: "Solanum").contains("Your task:\nWrite the export docs."))
            let req = ProjectTools.Request(ProjectTools.request(tool: "start_workers", args: ["workers": [["name": "a"]]], pane: "P1", ancestors: [12, 3]).dropLast())
            check("projects: a call on the socket", req?.tool == "start_workers" && req?.pane == "P1" && req?.ancestors == [12, 3]
                  && (req?.args["workers"] as? [[String: Any]])?.first?["name"] as? String == "a")
            let rep = ProjectTools.parseReply(ProjectTools.reply("No.", error: true))
            check("projects: its answer", rep?.text == "No." && rep?.error == true)
            // close_tab: the caller's own tabs, and for a Lead any in its project.
            let open: [ProjectTabs.Tab] = [
                .init(id: nil, title: "Lead"), .init(id: "tab-1", title: "dev", mine: true, inProject: true),
                .init(id: "tab-2", title: "backend", inProject: true), .init(id: "tab-3", title: "dev", inProject: true),
                .init(id: nil, title: "api", worker: "api", inProject: true, needsDiscard: true),
                .init(id: nil, title: "iPad fixes", worker: "ipad", inProject: true), .init(id: nil, title: "notes", inProject: true),
                .init(id: "tab-4", title: "elsewhere"), .init(id: "tab-5", title: "twin", inProject: true), .init(id: "tab-6", title: "twin", inProject: true)]
            func closing(_ k: String, leads: Bool = true, use: ProjectTabs.Use = .close) -> Int? { if case .success(let i) = ProjectTabs.find(k, in: open, leads: leads, to: use) { return i }; return nil }
            func whyNot(_ k: String, leads: Bool = true, use: ProjectTabs.Use = .close) -> String { if case .failure(let e) = ProjectTabs.find(k, in: open, leads: leads, to: use) { return e.message }; return "" }
            check("projects: a Lead closes any tab in its project", closing("tab-2") == 2 && closing("Backend") == 2 && closing("tab-3") == 3
                  && closing("ipad") == 5 && closing("ipad fixes") == 5 && closing("notes") == 6)
            check("projects: its own tab comes first by name", closing("dev") == 1)
            check("projects: not itself, nor a tab elsewhere", whyNot("Lead").contains("isn't in your project") && whyNot("tab-4").contains("isn't in your project"))
            check("projects: a worker it started is discarded, not closed", whyNot("api").contains("discard_worker api"))
            check("projects: two of one name are told apart by id", whyNot("twin").contains("tab-5, tab-6") && closing("tab-6") == 9)
            check("projects: anyone else closes only its own", closing("tab-1", leads: false) == 1 && closing("tab-2", leads: false) == nil
                  && whyNot("notes", leads: false).contains("isn't a tab you opened") && !whyNot("gone", leads: false).contains("backend"))
            check("projects: a Lead reads any tab in its project, its workers' own too", closing("api", use: .read) == 4 && closing("backend", use: .read) == 2
                  && closing("tab-4", use: .read) == nil && whyNot("tab-4", use: .read).contains("you can read the tabs you opened")
                  && closing("tab-2", leads: false, use: .read) == nil && whyNot("gone", use: .read).contains("You can read: tab-1 (dev), tab-2 (backend)"))
            // A worker in a folder that's there already: which it may be, and which files it may change.
            let home = ProjectFolders.Place(top: "/r/app", branch: "main", common: "/r/app/.git", base: "abc", changes: 0)
            let auth = ProjectFolders.parse("/r/app-auth\u{1F}auth\u{1F}/r/app/.git\u{1F}abc\n\u{1F}2")
            func wrong(_ p: ProjectFolders.Place?, taken: [(name: String, folder: String)] = []) -> String { ProjectFolders.problem("w", folder: "/f", place: p, lead: home, taken: taken) ?? "" }
            check("folders: another checkout of the repository will do", auth?.branch == "auth" && auth?.changes == 2 && wrong(auth).isEmpty)
            check("folders: not the Lead's, another repository's, one on no branch or one taken", wrong(home).contains("your own checkout") && wrong(nil).contains("isn't in a git repository")
                  && wrong(.init(top: "/x", branch: "main", common: "/x/.git", base: "", changes: 0)).contains("another repository")
                  && wrong(.init(top: "/r/b", branch: "HEAD", common: "/r/app/.git", base: "abc", changes: 0)).contains("isn't on a branch")
                  && wrong(auth, taken: [("api", "/r/app-auth")]).contains("api already works"))
            func may(_ path: String, own: String = "/r/app-auth") -> Bool {
                ProjectFolders.decide(path: path, own: own, lead: "/r/app", others: [("docs", "/r/app/.claude/worktrees/docs")]) == .allow
            }
            check("folders: its own files and files elsewhere, not the Lead's or another worker's", may("/r/app-auth/a.swift") && may("/tmp/x") && !may("/r/app/a.swift")
                  && !may("/r/app/.claude/worktrees/docs/a") && may("/r/app/.claude/worktrees/mine/a", own: "/r/app/.claude/worktrees/mine") && !may("/r/app/a", own: "/r/app/.claude/worktrees/mine"))
            let foldered = ChatPlan(id: "f", input: ["summary": "s", "workers": [["name": "auth", "task": "t", "folder": "../app-auth"]]])
            check("folders: kept from the plan card to its start", ChatText.planChip(foldered.workers[0], in: foldered).text == "in app-auth"
                  && (foldered.startArguments["workers"] as? [[String: Any]])?.first?["folder"] as? String == "../app-auth")
            // A worker's question: the Lead's answer picks an option by number or words, or goes where it takes words.
            let opts: [(key: String, label: String)] = [("1", "Yes"), ("2", "Yes, and don't ask again for git commands"), ("3", "No, and tell Claude what to do differently (esc)")]
            check("projects: answer by number", ProjectTools.pick("2", from: opts)?.index == 1 && ProjectTools.pick("1.", from: opts)?.index == 0)
            check("projects: answer by words", ProjectTools.pick("yes", from: opts)?.index == 0 && ProjectTools.pick("don't ask again", from: opts)?.index == 1)
            let typed = ProjectTools.pick("use the staging bucket instead", from: opts)
            check("projects: own words go where they're taken", typed?.index == 2 && typed?.typeIn == "use the staging bucket instead")
            check("projects: no option, nowhere to type", ProjectTools.pick("maybe", from: [("1", "Red"), ("2", "Blue")]) == nil)
            let told = ProjectReports.question(worker: "api", text: ["Which database?"], options: [("1", "Postgres"), ("2", "SQLite")])
            check("projects: the Lead's told the question", told.contains("\"api\" is asking") && told.contains("Which database?") && told.contains("2. SQLite") && told.contains("answer_worker"))
            let acted = Data(("""
            {"type":"user","message":{"content":"run the tests"}}
            {"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{}}]}}
            {"type":"user","message":{"content":"[Solanum] tab-2 (qa runs) finished: npm test exited 0"}}
            {"type":"assistant","message":{"content":[{"type":"text","text":"Already reported."}]}}
            """ + "\n").utf8)
            check("projects: a turn that only answered a notice didn't act", !ClaudeTranscript.lastTurnActed(acted)
                  && ClaudeTranscript.lastTurnActed(Data(acted.split(separator: UInt8(ascii: "\n")).prefix(2).joined(separator: [UInt8(ascii: "\n")]))))
            check("projects: the server's instructions fit what Claude Code keeps (\(ProjectTools.instructions.count) of \(ProjectTools.instructionsLimit))",
                  ProjectTools.instructions.count <= ProjectTools.instructionsLimit && ProjectTools.instructions.contains("Most requests should not be split")
                  && ProjectTools.instructions.contains(ProjectTools.namedMessages))
            check("projects: the tools", ProjectTools.definitions.map { $0["name"] as? String ?? "" } == ["propose_plan", "start_workers", "project_status", "worker_diff", "merge_worker", "discard_worker", "answer_worker", "tell_worker", "join_project", "adopt_worker", "leave_project", "tell_lead", "claim_files", "list_agents", "open_tab", "run_in_tab", "read_tab", "rename_tab", "close_tab"]
                  + ProjectTools.engineDefinitions.map { $0["name"] as? String ?? "" })
            #if !os(Windows)
            // Agents lighting tabs up for the user (highlight_tab): Mac only, as is open_tab's highlight.
            func toolProps(_ name: String) -> [String: Any] {
                ((ProjectTools.definitions.first { $0["name"] as? String == name }?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
            }
            check("highlight: the tool and its options", ProjectTools.engineDefinitions.contains { $0["name"] as? String == "highlight_tab" }
                  && Set(toolProps("highlight_tab").keys) == ["tab", "note", "clear"] && toolProps("open_tab")["highlight"] != nil && toolProps("open_file")["highlight"] != nil)
            #endif
            do {
                typealias A = TabAttention
                check("highlight: a note, cleaned to one line", (try? A.ask(note: "  look at\n the   previews ", clear: nil).get()) == .set("look at the previews"))
                check("highlight: clear wins over a note", (try? A.ask(note: "x", clear: true).get()) == .clear)
                check("highlight: clear: false still needs a note", (try? A.ask(note: nil, clear: false).get()) == nil)
                check("highlight: no note is an error that says what to give", { if case .failure(let e) = A.ask(note: "  ", clear: nil) { return e.message.contains("note") && e.message.contains("clear: true") }; return false }())
                check("highlight: wrong types refused", (try? A.ask(note: 3, clear: nil).get()) == nil && (try? A.ask(note: "x", clear: "yes").get()) == nil)
                let long = A.clean(String(repeating: "word ", count: 60))
                check("highlight: a long note is cut", long.count == A.maxNote && long.hasSuffix("…"))
                let t0 = Date(timeIntervalSince1970: 1000)
                let lit = A.apply(.set("previews"), to: nil, showing: false, by: "p1", byName: "Lead", at: t0)
                check("highlight: lights a tab", lit == .lit(A(note: "previews", by: "p1", byName: "Lead", at: t0)))
                let had = A(note: "old", by: "p1", byName: "Lead", at: t0)
                check("highlight: a new note on a lit tab", { if case .relit(let a) = A.apply(.set("new"), to: had, showing: false, by: "p2", byName: "api") { return a.note == "new" && a.byName == "api" }; return false }())
                check("highlight: not on the tab the user's looking at", A.apply(.set("x"), to: nil, showing: true, by: "p", byName: "L") == .showing
                      && A.apply(.set("x"), to: had, showing: true, by: "p", byName: "L") == .showing)
                check("highlight: cleared, or wasn't lit", A.apply(.clear, to: had, showing: false, by: "p", byName: "L") == .cleared
                      && A.apply(.clear, to: nil, showing: true, by: "p", byName: "L") == .notLit)
                check("highlight: beats softly at first, then rests", had.pulse(at: t0) == 0 && (had.pulse(at: t0.addingTimeInterval(0.6)) ?? 0) > 0.9
                      && had.pulse(at: t0.addingTimeInterval(A.pulse + 0.1)) == nil && had.pulse(at: t0.addingTimeInterval(-1)) == nil)
            }
            // Workers' worktrees.
            let wtBrief = ProjectTools.brief(name: "docs", task: "x", project: "S", worktree: .init(branch: "solanum/docs", folder: "/r/.claude/worktrees/docs", base: "abc1234"))
            check("projects: a worktree worker's brief", wtBrief.contains("on the branch solanum/docs, made from the Lead's commit abc1234") && wtBrief.contains("Commit your work on your branch")
                  && !ProjectTools.brief(name: "docs", task: "x", project: "S").contains("Commit your work"))
            check("worktrees: the Lead's checkout", ProjectWorktrees.parseCheckout("/r\u{1F}app/\u{1F}abc1234\u{1F}3") == .init(top: "/r", prefix: "app/", head: "abc1234", changes: 3)
                  && ProjectWorktrees.parseCheckout("/r\u{1F}\u{1F}\u{1F}0")?.head == "" && ProjectWorktrees.parseCheckout("") == nil)
            check("worktrees: where one goes", ProjectWorktrees.folder(repository: "/r/", name: "docs") == "/r/.claude/worktrees/docs" && ProjectWorktrees.branch("docs") == "solanum/docs"
                  && ProjectWorktrees.parseAdded("solanum/docs-2\u{1F}/r/.claude/worktrees/docs-2")! == ("solanum/docs-2", "/r/.claude/worktrees/docs-2") && ProjectWorktrees.parseAdded("") == nil)
            check("worktrees: files carried", ProjectWorktrees.isCarriedFile(".env") && ProjectWorktrees.isCarriedFile("web/.env.local") && ProjectWorktrees.isCarriedFile("CLAUDE.local.md")
                  && ProjectWorktrees.isCarriedFile(".claude/settings.local.json") && !ProjectWorktrees.isCarriedFile(".claude/settings.json") && !ProjectWorktrees.isCarriedFile("env.txt"))
            check("worktrees: .worktreeinclude", ProjectWorktrees.parseIncluded("secrets/\0config/dev.json\0.claude/worktrees/a/x\0") == .init(folders: ["secrets"], files: ["config/dev.json"]))
            check("worktrees: Claude Code's folder for a path", ProjectWorktrees.claudeProjectFolder(for: "/Users/a/Pro_j/x.worktrees/b/", home: "/Users/a") == "/Users/a/.claude/projects/-Users-a-Pro-j-x-worktrees-b")
            check("worktrees: a worker's progress", ProjectWorktrees.parseProgress("2\u{1F}1\u{1F}5\n").map { ProjectWorktrees.describeProgress(commits: $0.commits, uncommitted: $0.uncommitted, committedFiles: $0.committedFiles) }
                  == "2 commits (5 files), 1 file with uncommitted changes" && ProjectWorktrees.describeProgress(commits: 0, uncommitted: 0, committedFiles: 0) == "no commits yet")
            do {
                let fm = FileManager.default
                let root = fm.temporaryDirectory.appendingPathComponent("solanum-carry-\(ProcessInfo.processInfo.processIdentifier)").path
                defer { try? fm.removeItem(atPath: root) }
                for d in ["node_modules/x", "packages/web/node_modules/y", "packages/web/src", ".claude/worktrees/old/node_modules", ".git/objects", ".cache/node_modules", "a/b/c/d/node_modules"] {
                    try? fm.createDirectory(atPath: root + "/" + d, withIntermediateDirectories: true)
                }
                for f in [".env", "packages/web/.env.local", ".claude/settings.local.json", "CLAUDE.local.md", "README.md", ".claude/worktrees/old/.env"] {
                    fm.createFile(atPath: root + "/" + f, contents: Data("x".utf8))
                }
                let carry = ProjectWorktrees.carryOver(in: root)
                check("worktrees: what's brought over", carry.folders == ["node_modules", "packages/web/node_modules"]
                      && Set(carry.files) == [".env", "packages/web/.env.local", ".claude/settings.local.json", "CLAUDE.local.md"], "\(carry)")
            }
            // Workers' reports.
            var facts = ProjectReports.Facts(name: "docs", worked: 400, branch: "solanum/docs")
            ProjectReports.parseFacts("2\n\u{1E}1\n\u{1E} 3 files changed, 40 insertions(+), 2 deletions(-)\n\u{1E} a.md | 30 +++\n b.md | 12 ++-\n\u{1E}notes.txt\n", into: &facts)
            check("reports: a worktree's facts", facts.commits == 2 && facts.uncommitted == 1 && facts.shortstat.hasPrefix("3 files changed")
                  && facts.files == ["a.md | 30 +++", "b.md | 12 ++-", "notes.txt (new, not added)"], "\(facts)")
            let clean = ProjectReports.parseMergeCheck("main\n\u{1E}clean\n"), clash = ProjectReports.parseMergeCheck("main\n\u{1E}conflicts\nb.md\na.md\nb.md\n")
            check("reports: merging", clean.into == "main" && clean.merge == .clean && clash.merge == .conflicts(["a.md", "b.md"])
                  && ProjectReports.parseMergeCheck("x\u{1E}unknown").merge == .unknown
                  && ProjectReports.parseMergeCheck("main\u{1E}clean\n\u{1E}README.md\na.swift\n\u{1E}README.md\nold -> b.swift\n").merge == .uncommitted(["README.md"])
                  && ProjectReports.parseMergeCheck("main\u{1E}clean\n\u{1E}a.swift\n\u{1E}README.md\n").merge == .clean)
            facts.merge = .conflicts(["a.md"]); facts.into = "main"; facts.outputTokens = 12400; facts.context = 81000; facts.summary = "Wrote the docs.\nRan the build."
            let rtext = ProjectReports.text(facts)
            check("reports: what the Lead's told", rtext.hasPrefix("docs finished its turn (6 min).\nBranch solanum/docs: 2 commits; 3 files changed")
                  && rtext.contains("1 file still uncommitted") && rtext.contains("would conflict into your main in: a.md.")
                  && rtext.contains("Tokens: 12k written, 81k of context.") && rtext.hasSuffix("Its last message:\n> Wrote the docs.\n> Ran the build."), rtext)
            check("reports: what the user did goes first, apart", ProjectReports.message(["[Solanum] The user merged x.", "r1"]) .hasPrefix("[Solanum] The user merged x.\n\nA worker finished:\n\nr1")
                  && ProjectReports.message(["[Solanum] Kept."]) == "[Solanum] Kept.")
            let twice = ["esc finished its turn (8 min).\nBranch b: 2 commits.\nIts last message:\n> Fixed.\n> Two lines.", "docs finished its turn (1 min).\nIts last message:\n> Docs.",
                         "esc finished its turn (under a minute).\nBranch b: 3 commits.\nIts last message:\n> Understood."]
            let once = ProjectReports.message(twice), cards = ChatCards.report(String(once.dropFirst(10))).workers
            check("reports: a worker that finished twice, once", once.hasPrefix("[Solanum] 2 worker reports:\n\ndocs finished its turn (1 min).")
                  && once.contains("\n\nesc finished its turn (8 min).\nBranch b: 3 commits.\nIts last 2 messages, oldest first:\n> Fixed.\n> Two lines.\n>\n> ---\n>\n> Understood.")
                  && cards.map(\.name) == ["docs", "esc"] && cards.last?.commits == 3 && cards.last?.summary == "Fixed.\nTwo lines.\n\n---\n\nUnderstood.", once)
            let before = ChatCards.report("2 worker reports:\n\n" + twice[0] + "\n\n" + twice[2]).workers
            check("reports: and one reported twice before that, too", before.count == 1 && before[0].summary == "Fixed.\nTwo lines.\n\n---\n\nUnderstood." && before[0].worked == "8 min" && before[0].commits == 3, "\(before)")
            check("reports: batched", ProjectReports.message(["a", "b"]).hasPrefix("[Solanum] 2 worker reports:\n\na\n\nb\n\n(") && ProjectReports.message(["a"]).hasPrefix("[Solanum] A worker finished:"))
            let t0 = Date(timeIntervalSince1970: 1000)
            check("reports: pasted only into an idle Lead nobody's typing to",
                  ProjectReports.canDeliver(leadDone: true, bracketed: true, quietFor: 3, lastKey: t0, stoppedAt: t0.addingTimeInterval(5))
                  && !ProjectReports.canDeliver(leadDone: true, bracketed: true, quietFor: 3, lastKey: t0.addingTimeInterval(6), stoppedAt: t0.addingTimeInterval(5))
                  && !ProjectReports.canDeliver(leadDone: false, bracketed: true, quietFor: 3, lastKey: t0, stoppedAt: t0.addingTimeInterval(5))
                  && !ProjectReports.canDeliver(leadDone: true, bracketed: true, quietFor: 0.5, lastKey: t0, stoppedAt: t0.addingTimeInterval(5))
                  && !ProjectReports.canDeliver(leadDone: true, bracketed: true, quietFor: 3, lastKey: t0, stoppedAt: nil)
                  && !ProjectReports.canDeliver(leadDone: true, bracketed: true, quietFor: 3, lastKey: t0, stoppedAt: t0.addingTimeInterval(5), aside: true))
            let usageLog = """
            {"type":"assistant","message":{"id":"m1","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":50}}}
            {"type":"assistant","message":{"id":"m1","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":50}}}
            {"type":"assistant","isSidechain":true,"message":{"id":"s","usage":{"output_tokens":999}}}
            {"type":"assistant","message":{"id":"m2","usage":{"input_tokens":5,"cache_creation_input_tokens":200,"cache_read_input_tokens":1100,"output_tokens":70}}}
            """
            let used = ClaudeTranscript.usage(Data(usageLog.utf8))
            check("reports: tokens from the transcript", used?.output == 120 && used?.input == 2315 && used?.context == 1375 && ClaudeTranscript.usage(Data()) == nil, "\(String(describing: used))")
            let activityLog = """
            {"type":"assistant","timestamp":"2026-12-02T10:00:00.000Z","message":{"content":[{"type":"tool_use","name":"TodoWrite","input":{"todos":[{"content":"Read","status":"completed","activeForm":"Reading"},{"content":"Write tests","status":"in_progress","activeForm":"Writing tests"},{"content":"Check","status":"pending"}]}}]}}
            {"type":"assistant","timestamp":"2026-12-02T10:00:05.000Z","message":{"content":[{"type":"text","text":"x"},{"type":"tool_use","name":"Edit","input":{"file_path":"/r/Sources/Core/a.swift"}}]}}
            {"type":"assistant","isSidechain":true,"message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/elsewhere"}}]}}
            """
            let act = ClaudeTranscript.activity(Data(activityLog.utf8))
            check("projects: a worker's activity", act.lastTool == "Edit Core/a.swift" && act.todo == "Writing tests" && act.todosDone == 1 && act.todosTotal == 3 && act.lastToolAt != nil, "\(act)")
            check("projects: tool calls in a few words", ClaudeTranscript.toolSummary("Bash", ["command": "swiftc -typecheck x\nmore", "description": "Typecheck Core"]) == "Bash: Typecheck Core"
                  && ClaudeTranscript.toolSummary("Grep", ["pattern": "foo"]) == "Grep foo" && ClaudeTranscript.toolSummary("Think", [:]) == "Think")
            let line = ProjectReports.progressLine(act, usage: (28_000, 1_200_000, 90_000), now: act.lastToolAt!.addingTimeInterval(20))
            check("projects: a worker's progress line", line == "now: Edit Core/a.swift (20 s ago); to-do 1/3: Writing tests; tokens 28k written, 1.2M read", line)
            // Claims, for workers sharing a folder.
            let m = ProjectClaims.matches
            check("claims: files and folders", m("src/a.swift", "src/a.swift") && m("src/api/x.ts", "src/api/") && m("src/api/x.ts", "./src/api")
                  && !m("src/apix/y.ts", "src/api") && !m("src/b.swift", "src/a.swift"))
            check("claims: globs", m("src/a.swift", "src/*.swift") && !m("src/core/a.swift", "src/*.swift") && m("src/core/deep/a.ts", "src/**/*.ts")
                  && m("a.ts", "**/*.ts") && m("src/api/v1/x", "src/api/**") && m("docs/a.md", "docs/?.md") && !m("docs/ab.md", "docs/?.md") && m("test/x/y", "test/*"))
            check("claims: overlaps", ProjectClaims.overlap("src/api", "src/api/x.ts") && !ProjectClaims.overlap("src/api", "src/ui")
                  && ProjectClaims.overlap("src/**/*.ts", "src/api/x.ts") && !ProjectClaims.overlap("src/*.swift", "src/core/a.swift")
                  && ProjectClaims.overlap("src/*", "src/**/*.ts") && !ProjectClaims.overlap("docs/*.md", "src/*.swift"))
            let claimed = ["alpha": ["src/api"], "beta": ["src/ui/**", "README.md"]]
            func denied(_ d: ProjectClaims.Decision) -> String { if case .deny(let w) = d { return w } else { return "" } }
            check("claims: what a worker may change", ProjectClaims.decide(path: "src/api/x.ts", worker: "alpha", claims: claimed) == .allow
                  && denied(ProjectClaims.decide(path: "README.md", worker: "alpha", claims: claimed)).hasPrefix("README.md belongs to the worker \"beta\"")
                  && denied(ProjectClaims.decide(path: "src/db.ts", worker: "alpha", claims: claimed)).contains("isn't one of your files (src/api)")
                  && ProjectClaims.decide(path: "src/db.ts", worker: "gamma", claims: claimed) == .allow
                  && ProjectClaims.decide(path: nil, worker: "alpha", claims: claimed) == .allow)
            check("claims: clashes", ProjectClaims.clashes([("a", ["src"]), ("b", ["src/x.ts"])], existing: [:]) == ["b's src/x.ts overlaps a's src"]
                  && ProjectClaims.clashes([("c", ["docs"])], existing: claimed).isEmpty && ProjectClaims.clashes([("c", ["src/ui/x"])], existing: claimed).count == 1)
            let hookJSON = ProjectClaims.hookSettings(executable: "/Apps/So lanum's/Solanum")
            let hookCommand = ((((try? JSONSerialization.jsonObject(with: Data(hookJSON.utf8))) as? [String: Any])?["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])?.first
            check("claims: the hook's settings", hookCommand?["matcher"] as? String == "Edit|Write|MultiEdit|NotebookEdit"
                  && ((hookCommand?["hooks"] as? [[String: Any]])?.first?["command"] as? String) == "'/Apps/So lanum'\\''s/Solanum' --claim-check", hookJSON)
            let hookIn = ProjectClaims.hookInput(Data(#"{"cwd":"/r","tool_name":"Edit","tool_input":{"file_path":"/r/src/a.ts","old_string":"x"}}"#.utf8))
            check("claims: what the hook is given", hookIn?.file == "/r/src/a.ts" && hookIn?.cwd == "/r" && ProjectClaims.hookInput(Data(#"{"tool_input":{"command":"ls"}}"#.utf8)) == nil)
            check("claims: in a sharing worker's brief", ProjectTools.brief(name: "a", task: "x", project: "p", files: ["src/api"]).contains("Yours: src/api. Solanum refuses your edits to other files"))
            // The chat view's reading of a transcript.
            let chatLines = [
                #"{"type":"user","uuid":"u0","isMeta":true,"message":{"role":"user","content":"Caveat: ignore"}}"#,
                #"{"type":"user","uuid":"u1","message":{"role":"user","content":"Fix the login."}}"#,
                #"{"type":"assistant","uuid":"a1","message":{"content":[{"type":"thinking","thinking":"hm"},{"type":"text","text":"Looking."}]}}"#,
                #"{"type":"assistant","uuid":"a2","message":{"content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/r/a.swift"}}]}}"#,
                #"{"type":"user","uuid":"u2","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"1 import x"}]}}"#,
                #"{"type":"assistant","uuid":"a3","message":{"content":[{"type":"tool_use","id":"t2","name":"Edit","input":{"file_path":"/r/a.swift","old_string":"a\nb","new_string":"a\nb\nc"}}]}}"#,
                #"{"type":"assistant","uuid":"a4","isSidechain":true,"message":{"content":[{"type":"text","text":"sub"}]}}"#,
                #"{"type":"user","uuid":"u3","message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":"failed","is_error":true}]}}"#,
                #"{"type":"assistant","uuid":"a5","message":{"content":[{"type":"text","text":"Done."}]}}"#,
                #"{"type":"user","uuid":"u4","message":{"content":"<command-name>/clear</command-name>\n<command-args></command-args>"}}"#,
                #"{"type":"user","uuid":"u5","message":{"content":"<local-command-stdout>x</local-command-stdout>"}}"#,
                #"{"type":"user","uuid":"u6","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#,
                #"{"type":"user","uuid":"u7","message":{"content":"[Solanum] A worker finished:\n\nx"}}"#,
            ].joined(separator: "\n") + "\n"
            let chatLog = ChatLog()
            let bytes = Data(chatLines.utf8)
            chatLog.feed(bytes.prefix(300))
            chatLog.feed(bytes.dropFirst(300))
            let kinds = chatLog.items.map { item -> String in
                switch item.kind {
                case .user(let t): return "user:" + t
                case .assistant(let t): return "claude:" + t
                case .tools(let c): return "tools:" + c.map { "\($0.summary)+\($0.added)-\($0.removed)\($0.failed ? "!" : "")" }.joined(separator: ",")
                case .brief(let t): return "brief:" + t
                case .solanum(let t): return "solanum:" + t.prefix(9)
                case .notice(let t): return "notice:" + t
                case .output(let t): return "output:" + t
                case .plan(let p): return "plan:" + p.workers.map(\.name).joined(separator: ",")
                case .started(let n): return "started:" + n.joined(separator: ",")
                }
            }
            check("chat: a transcript as a conversation", kinds == ["user:Fix the login.", "claude:Looking.", "tools:Read r/a.swift+0-0,Edit r/a.swift+3-2!", "claude:Done.",
                                                                  "user:/clear", "output:x", "notice:Interrupted", "solanum:[Solanum]"], "\(kinds)")
            if case .tools(let calls)? = chatLog.items.dropFirst(2).first?.kind { check("chat: a tool's result", calls.first?.result == "1 import x") }
            // What an agent left running: long paths cut, the same command once with how many.
            let waitCmd = #"until grep -q "^RESULT" /private/tmp/claude-501/s/5614/scratchpad/full1.txt; do sleep 5; done"#
            let taskT0 = Date(timeIntervalSince1970: 1000)
            let taskLines = TaskLines.group([(waitCmd, taskT0.addingTimeInterval(60)), ("npm run dev", taskT0), (waitCmd, taskT0), (waitCmd, taskT0.addingTimeInterval(600))])
            check("tasks: the same one once, paths cut", taskLines.map { $0.shown(now: taskT0.addingTimeInterval(26 * 60)) }
                  == [#"▸ 3× until grep -q "^RESULT" …/full1.txt; do sleep 5; done · 26m"#, "▸ npm run dev · 26m"]
                  && TaskLines.compact("cat /tmp/x ~/a/b/c/d.txt ./a/b/c/d/e.txt") == "cat /tmp/x ~/a/b/c/d.txt ./a/b/c/d/e.txt",
                  "\(taskLines.map { $0.shown(now: taskT0.addingTimeInterval(26 * 60)) }) \(TaskLines.compact("cat /tmp/x ~/a/b/c/d.txt ./a/b/c/d/e.txt"))")
            // What a stopped agent still waits on, and the words for it (AgentWaits).
            AgentHold.selfTest { check($0, $1, $2) }
            // Messages sent while Claude works: queued (not its own notes), one taken mid-turn shows as yours, the
            // rest go when a turn of their own starts.
            let queueLog = ChatLog()
            func q(_ op: String, _ text: String?) -> String {
                #"{"type":"queue-operation","operation":""# + op + "\"" + (text.map { #","content":""# + $0 + "\"" } ?? "") + "}\n"
            }
            queueLog.feed(Data((q("enqueue", "wym failure?") + q("enqueue", "<task-notification>x</task-notification>") + q("enqueue", "also this")
                                + q("enqueue", "Your claude.ai usage limit has reset. Continue.")).utf8))
            check("chat: queued messages", queueLog.queued == ["wym failure?", "also this"], "\(queueLog.queued)")
            queueLog.feed(Data((q("remove", "<task-notification>x</task-notification>") + q("remove", "wym failure?")
                                + #"{"type":"attachment","uuid":"a1","attachment":{"type":"queued_command","prompt":"wym failure?","commandMode":"prompt","origin":{"kind":"human"}}}"# + "\n"
                                + #"{"type":"attachment","uuid":"a2","attachment":{"type":"queued_command","prompt":"<task-notification>y</task-notification>","origin":{"kind":"task-notification"}}}"# + "\n").utf8))
            check("chat: a queued message taken mid-turn", queueLog.queued == ["also this"] && queueLog.items.map(\.kind) == [.user("wym failure?")],
                  "\(queueLog.queued) \(queueLog.items.map(\.kind))")
            queueLog.feed(Data((#"{"type":"user","uuid":"u","message":{"content":"also this"}}"# + "\n" + q("enqueue", "later") + q("dequeue", nil)).utf8))
            // A compacted conversation: the summary Claude Code goes on from isn't a message of yours, but what the
            // "Conversation compacted" notice opens, without the opening line, reminders or closing instructions.
            let compactLog = ChatLog()
            // In pieces: as one expression, Swift on Windows gives up type-checking it.
            let compactStart: String = #"{"type":"user","uuid":"u0","message":{"content":"hello"}}"# + "\n"
            let compactBoundary: String = #"{"type":"system","subtype":"compact_boundary","uuid":"cb","content":"Conversation compacted"}"# + "\n"
            let compactSummary: String = #"{"type":"user","uuid":"cs","isCompactSummary":true,"isVisibleInTranscriptOnly":true,"message":{"role":"user","content":"This session is being continued from a previous conversation that ran out of context. The summary below covers the earlier portion of the conversation.\n\n<system-reminder>\nnotes\n</system-reminder>\nSummary:\n1. Primary Request: fix the chat.\n\nIf you need specific details from before compaction, read the transcript."}}"# + "\n"
            compactLog.feed(Data((compactStart + compactBoundary + compactSummary).utf8))
            let compactKinds: [ChatItem.Kind] = [.user("hello"), .notice("Conversation compacted")]
            let compactKept = compactLog.summaries["cb"] == "1. Primary Request: fix the chat."
            check("chat: a compaction's summary opens from its notice, not a message of yours", compactLog.items.map(\.kind) == compactKinds && compactKept,
                  "\(compactLog.items.map(\.kind)) \(compactLog.summaries)")
            // One you asked for: Claude Code writes its last reply again after the summary, and your /compact only then.
            let askedLog = ChatLog()
            let askedReply: String = #"{"type":"assistant","uuid":"a0","parentUuid":"u0","message":{"content":[{"type":"text","text":"hi"}]}}"# + "\n"
            let askedBoundary: String = #"{"type":"system","subtype":"compact_boundary","uuid":"cb","compactMetadata":{"trigger":"manual"}}"# + "\n"
            let askedCommand: String = #"{"type":"user","uuid":"c0","parentUuid":"a0","message":{"content":"<command-name>/compact</command-name>\n<command-args></command-args>"}}"# + "\n"
            let askedOutput: String = #"{"type":"user","uuid":"c1","parentUuid":"c0","message":{"content":"<local-command-stdout>\u001b[2mCompacted (ctrl+o to see full summary)\u001b[22m</local-command-stdout>"}}"# + "\n"
            askedLog.feed(Data((compactStart + askedReply + askedBoundary + compactSummary + askedReply).utf8))
            askedLog.feed(Data((askedCommand + askedOutput + #"{"type":"user","uuid":"u1","message":{"content":"next"}}"# + "\n").utf8))
            let askedKinds: [ChatItem.Kind] = [.user("hello"), .assistant("hi"), .user("/compact"), .notice("Conversation compacted"), .user("next")]
            check("chat: /compact is over what came of it, and the reply before it shows once", askedLog.items.map(\.kind) == askedKinds && askedLog.summaries["cb"] != nil,
                  "\(askedLog.items.map(\.kind))")
            // Reports picked up by project_status: on their own, as ones pasted in are.
            let statusLog = ChatLog()
            let picked = ProjectReports.message(["docs finished its turn (6 min).\nAll done."])
            func recordLine(_ o: [String: Any]) -> Data { ((try? JSONSerialization.data(withJSONObject: o)) ?? Data()) + Data("\n".utf8) }
            func askStatus(_ id: String, _ text: String) {
                statusLog.feed(recordLine(["type": "assistant", "uuid": "a" + id, "message": ["content": [["type": "tool_use", "id": id, "name": "mcp__solanum__project_status", "input": [String: Any]()]]]]))
                statusLog.feed(recordLine(["type": "user", "uuid": "r" + id, "message": ["content": [["type": "tool_result", "tool_use_id": id, "content": [["type": "text", "text": text]]]]]]))
            }
            let plainStatus = "Project \"p\" (you're its Lead):\n- docs: done"
            askStatus("t1", picked + "\n\n" + plainStatus)
            askStatus("t2", plainStatus)
            check("chat: reports picked up by project_status", statusLog.items.count == 3 && statusLog.items[1].kind == .solanum(picked)
                  && [0, 2].allSatisfy { i in if case .tools(let c) = statusLog.items[i].kind { return c.first?.result == plainStatus } else { return false } },
                  "\(statusLog.items.map(\.kind))")
            check("chat: a new turn takes the queue", queueLog.queued.isEmpty && queueLog.items.count == 2, "\(queueLog.queued)")
            // Solanum's notices about tabs an agent opened, pasted (Claude Code wraps a paste in <pasted_content>).
            let noticeLog = ChatLog()
            let pasted = "\n\n<pasted_content id=\"5b47\">\n[Solanum] tab-8 (qa runs) finished: npx playwright test -g \"B17\" exited 0 after 23.1s. Its last lines:\n    RESULT 3 passed\n(read_tab tab-8 for more; file: true saves all of it.)\n\ntab-9 (dev): its shell ended. close_tab it, or open another.\n</pasted_content>"
            noticeLog.feed(Data((String(data: try! JSONSerialization.data(withJSONObject: ["type": "user", "uuid": "n1", "message": ["content": pasted]]), encoding: .utf8)! + "\n").utf8))
            let noticeBody: String = { if case .solanum(let t)? = noticeLog.items.first?.kind { return t.dropFirst(9).trimmingCharacters(in: .whitespacesAndNewlines) } else { return "" } }()
            let notices = ChatCards.tabNotices(noticeBody)
            check("chat: tab notices, pasted", notices.map { "\($0.title)|\($0.command ?? "-")|\($0.outcome)" } == [#"qa runs|npx playwright test -g "B17"|exited 0 after 23.1s"#, "dev|-|its shell ended"]
                  && ChatCards.tabNotices("A worker finished:\n\nx").isEmpty, "\(noticeLog.items.map(\.kind)) \(notices)")
            // Installed plugins' commands are named for the plugin; descriptions stay whole (the list's tooltip shows them).
            let installed = ChatComplete.installedPlugins(Data(#"{"version":2,"plugins":{"atlassian@claude-plugins-official":[{"installPath":"/p/atlassian/1"}]}}"#.utf8))
            let longText = "---\ndescription: " + String(repeating: "word ", count: 40) + "\n---\nbody"
            check("chat: plugins and whole descriptions", installed.count == 1 && installed[0].name == "atlassian" && installed[0].folder == "/p/atlassian/1"
                  && ChatComplete.describe(text: longText).count > 150
                  && ChatComplete.describe(text: "---\nname: x\ndescription: >-\n  Create a dashboard\n  from Jira.\nother: y\n---\n") == "Create a dashboard from Jira." && ChatComplete.commands("", all: (0..<30).map { ChatComplete.Suggestion(insert: "/c\($0)", label: "", detail: "") }).count == 30)
            // One sent from the chat and Claude Code's queued copy of it: the same, though its pictures are numbered its own way.
            check("chat: a sent message and its queued copy", ChatLog.sameMessage("[Image #1] this looks off", "[Image #12]  this looks off")
                  && !ChatLog.sameMessage("this looks off", "this looks fine"))
            // Esc and sent again (or rewound to): Claude Code writes the message again with the same parent; it takes the
            // first one's place, and what came after that goes.
            let again = ChatLog()
            again.feed(Data([#"{"type":"user","uuid":"m1","parentUuid":"p0","message":{"content":"first try"}}"#,
                             #"{"type":"assistant","uuid":"x1","parentUuid":"m1","message":{"content":[{"type":"text","text":"Half an answer"}]}}"#,
                             #"{"type":"user","uuid":"m2","parentUuid":"p0","message":{"content":"second try"}}"#,
                             #"{"type":"user","uuid":"m3","parentUuid":"m2","message":{"content":"and more"}}"#].joined(separator: "\n").utf8 + Data("\n".utf8)))
            check("chat: a message sent again takes the first's place", again.items.map(\.kind) == [.user("second try"), .user("and more")], "\(again.items.map(\.kind))")
            // What a command printed, under it.
            let outLog = ChatLog()
            outLog.feed(Data((#"{"type":"user","uuid":"c1","message":{"content":"<command-name>/mcp</command-name>\n<command-message>mcp</command-message>\n<command-args></command-args>"}}"# + "\n"
                              + #"{"type":"user","uuid":"c2","message":{"content":"<local-command-stdout>Reconnected to solanum.</local-command-stdout>"}}"# + "\n").utf8))
            check("chat: a command's output", outLog.items.map(\.kind) == [.user("/mcp"), .output("Reconnected to solanum.")], "\(outLog.items.map(\.kind))")
            // A menu on Claude Code's screen (/mcp), read for the chat's box.
            let mcp = ChatLog.screenMenu(["❯ /mcp", "", "────────────────────", "  MCP servers", "  21 servers", "", "    User MCPs (/Users/me/.claude.json)",
                                          "  ❯ ✔ eziopath-mcp                 18 tools", "    ✔ sleeper                      16 tools", "", "    claude.ai",
                                          "    ⚠ claude.ai Gmail              needs sign-in", "    → Show unused connectors       4 hidden", "", "    ↓ 3 more",
                                          "  Learn more: https://x", "", "  ↑/↓ to navigate · Enter to view · Esc to close"])
            check("chat: a menu on Claude Code's screen", mcp?.title == ["MCP servers", "21 servers"]
                  && mcp?.items.map { "\($0.header ? "#" : "")\($0.selected ? ">" : "")\($0.text)|\($0.detail)" }
                  == ["#User MCPs (/Users/me/.claude.json)|", ">✔ eziopath-mcp|18 tools", "✔ sleeper|16 tools", "#claude.ai|", "⚠ claude.ai Gmail|needs sign-in", "→ Show unused connectors|4 hidden"]
                  && ChatLog.screenMenu(["  eziopath-mcp", "  Status:           ✔ connected", "  ❯ View tools", "    Reconnect", "    Back", "  ↑/↓ to navigate · Enter to select · Esc to go back"])?.items.map(\.text) == ["View tools", "Reconnect", "Back"]
                  && ChatLog.screenMenu(["❯ hello", "nothing here"]) == nil, "\(String(describing: mcp))")
            // Since 2.1 its hints are in lowercase; and its prompt, which a command's page takes the place of.
            let rule = String(repeating: "─", count: 30)
            let page = ["❯ /mcp", "", rule, "  Manage MCP servers", "", "  ❯ docs · ✔ connected", "    mail · ⚠ needs sign-in", "", "  ↑↓ to navigate · enter to confirm · esc to cancel", ""]
            let prompt = ["  enter to confirm · esc to cancel", "", rule, "❯\u{a0}", rule, "  ⏵⏵ auto mode on"]
            check("chat: a menu with its hints in lowercase", ChatLog.screenMenu(page)?.items.map(\.text) == ["docs · ✔ connected", "mail · ⚠ needs sign-in"])
            check("chat: Claude Code's prompt, or a page in its place", ChatLog.hasPrompt(prompt) && !ChatLog.hasPrompt(page) && ChatLog.screenMenu(prompt) == nil
                  && ChatLog.pageRows(page) == 2..<9 && ChatLog.pageRows(prompt) == nil, "\(String(describing: ChatLog.pageRows(page)))")
            // Claude's words between tool calls as a narration (a thinking block marked so) show; its thinking doesn't.
            let narr = ChatLog()
            narr.feed(Data((#"{"type":"assistant","uuid":"n1","message":{"content":[{"type":"thinking","thinking":"secret reasoning","signature":"CAQSvRUKEAgUGAI4AUIIdGhpbmtpbmcSDC6TH8"},{"type":"thinking","thinking":"Checking the transcript next.","signature":"CAQS7gkKEQgUGAI4AUIJbmFycmF0aW9uEgw0rAt83VcQsJ80"}]}}"# + "\n").utf8))
            check("chat: Claude's narration shows, its thinking doesn't", narr.items.map(\.kind) == [.assistant("Checking the transcript next.")], "\(narr.items.map(\.kind))")
            // A long paste's closing tag carries its id too ("</pasted_content id=…>").
            check("chat: a long paste is your message", ChatLog.unwrapPastes("\n\n<pasted_content id=\"66cc\">\nline one\nline two\n</pasted_content id=\"66cc\">\n") .trimmingCharacters(in: .whitespacesAndNewlines) == "line one\nline two")
            // A picture sent with a message is kept for it (its bytes, from the transcript's base64).
            let picLog = ChatLog()
            picLog.feed(Data((#"{"type":"user","uuid":"p1","message":{"content":[{"type":"text","text":"look [Image #1]"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0K"}}]}}"# + "\n").utf8))
            check("chat: a message's pictures", picLog.items.map(\.kind) == [.user("look [Image #1]")] && picLog.images["p1"]?.first?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true,
                  "\(picLog.images)")
            let worker = ChatLog(isWorker: true)
            worker.feed(Data((#"{"type":"user","uuid":"b","message":{"content":"You're \"docs\"…"}}"# + "\n" + #"{"type":"user","uuid":"c","message":{"content":"More."}}"# + "\n").utf8))
            check("chat: a worker's brief", worker.items.map(\.kind) == [.brief("You're \"docs\"…"), .user("More.")])
            // A message of yours that's a numbered list, with the agent at work on it or done: not a menu to answer.
            do {
                func state(_ rows: [String]) -> AgentStatus {
                    let (t, _) = make(100, 30)
                    feed(t, rows.joined(separator: "\r\n"))
                    return t.agentScreenStatus()
                }
                let across = String(repeating: "─", count: 60), replied = ["❯ 1. Yes", "  2. yes", "  3. yes", ""]
                let claudeBox = [across, "❯ ", across, "  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt"]
                check("agent status: your numbered reply isn't a menu", state(replied + ["✻ Thinking… (5s · esc to interrupt)", ""] + claudeBox) == .working
                      && state(replied + ["⏺ Done.", ""] + claudeBox) == .done && state(["❯ 1. press esc", "  2. enter to send", ""] + [across, "❯ ", across, "  ? for shortcuts"]) == .done
                      && state(["› 1. Yes", "  2. yes", "", "• Working (3s • esc to interrupt)", "", "› Ask Codex to do anything", "", "  gpt-5.5-codex default"]) == .working
                  && state(["> 1. Yes", "  2. yes", "", "⣾  Generating...", across, ">", across, "esc to cancel                    auto · Gemini 4 Hydrogen · medium"]) == .working,
                      "\(state(replied + ["✻ Thinking… (5s · esc to interrupt)", ""] + claudeBox)) \(state(replied + ["⏺ Done.", ""] + claudeBox))")
                check("agent status: a menu after one is", state(replied + [across, " Bash command", "", "   git push", "", " Do you want to proceed?", " ❯ 1. Yes", "   2. No", "", " Esc to cancel"]) == .waiting
                      && state(["› 1. Yes", "  2. yes", "", "  Would you like to run the following command?", "", "› 1. Yes, proceed (y)", "  2. No (esc)", "", "  Press enter to confirm or esc to cancel"]) == .waiting
                      && state([across, " ☐ Color", "", "Which color?", "", "❯ 1. Blue", "  2. Green", "", "Enter to select · ↑/↓ to navigate · Esc to cancel"]) == .waiting
                  && state(["Switch Model", "", "> Gemini 4 Hydrogen (current)", "  Gemini 4 Carbon", "", "Keyboard: ↑/↓ Navigate  ←/→ Effort  enter Select  esc Go Back"]) == .waiting
                  && state([across, "> /", across, "> /add-dir   Add a directory", "  /agents   List agents", "", "  ↑/↓ Navigate · enter Select · tab Complete"]) == .done, "")
            }
            ChatText.selfTest { check($0, $1, $2) }
            ChatWorkers.selfTest { check($0, $1, $2) }
            ChatFocus.selfTest { check($0, $1, $2) }
            ChatPictures.selfTest { check($0, $1, $2) }
            CodexReader.selfTest { check($0, $1, $2) }
            AgyReader.selfTest { check($0, $1, $2) }
            QuestionsHook.selfTest { check($0, $1, $2) }
            let planLog = ChatLog()
            planLog.feed(Data(([#"{"type":"assistant","uuid":"p","message":{"content":[{"type":"tool_use","id":"tp","name":"mcp__solanum__propose_plan","input":{"summary":"Two independent pieces.","workers":[{"name":"Fix Login","task":"Fix it."},{"name":"docs","task":"Write.","files":["docs/**"]}],"keep":"The changelog.","worktrees":false}}]}}"#,
                                #"{"type":"user","uuid":"pr","message":{"content":[{"type":"tool_result","tool_use_id":"tp","content":"Shown."}]}}"#].joined(separator: "\n") + "\n").utf8))
            if case .plan(let plan)? = planLog.items.first?.kind {
                check("chat: a plan as a card", planLog.items.count == 1 && plan.workers.map(\.name) == ["fix-login", "docs"] && plan.keep == "The changelog."
                      && !plan.worktrees && !plan.answered && (plan.startArguments["workers"] as? [[String: Any]])?.last?["files"] as? [String] == ["docs/**"])
            } else {
                check("chat: a plan as a card", false, "\(planLog.items)")
            }
            planLog.feed(Data((#"{"type":"user","uuid":"go","message":{"content":"go"}}"# + "\n").utf8))
            if case .plan(let plan)? = planLog.items.first?.kind { check("chat: an answered plan", plan.answered) }
            check("reports: the workers a report is about", ProjectReports.workerNames(inReport: "[Solanum] 2 worker reports:\n\nfix-login finished its turn (6 min).\nx\n\ndocs finished its turn (1 min).") == ["fix-login", "docs"])
            check("chat: model names", ChatLog.modelName("claude-opus-5-5") == "Opus 5.5" && ChatLog.modelName("claude-sonnet-4-5-20250929") == "Sonnet 4.5"
                  && ChatLog.modelName("claude-3-5-haiku-20241022") == "Haiku 3.5" && ChatLog.modelName("claude-fable-5-2") == "Fable 5.2", ChatLog.modelName("claude-3-5-haiku-20241022"))
            check("chat: the permission mode on screen", ChatLog.permissionMode(["> ", "  ⏵⏵ accept edits on (shift+tab to cycle)"]) == "acceptEdits"
                  && ChatLog.permissionMode(["  ⏸ plan mode on (shift+tab to cycle)"]) == "plan" && ChatLog.permissionMode(["> hi", "  ? for shortcuts"]) == "default")
            let modelLog = ChatLog()
            modelLog.feed(Data((#"{"type":"assistant","uuid":"m","message":{"model":"claude-opus-5-5","content":[{"type":"text","text":"hi"}]}}"# + "\n").utf8))
            check("chat: the session's model", modelLog.model == "claude-opus-5-5")
            check("chat: tool groups in a line", ChatLog.groupSummary([ChatTool(id: "1", name: "Read", summary: ""), ChatTool(id: "2", name: "Read", summary: ""),
                                                                       ChatTool(id: "3", name: "Edit", summary: ""), ChatTool(id: "4", name: "Bash", summary: ""),
                                                                       ChatTool(id: "5", name: "mcp__solanum__start_workers", summary: "")])
                  == "Read 2 files, edited a file, ran a command, used Solanum: start workers")
            let screen = ["", " Bash command", "   npm install --save-exact", "   Install it", "", " Do you want to proceed?", " ❯ 1. Yes",
                          "   2. Yes, and don't ask again for npm install commands in /r", "   3. No, and tell Claude what to do differently (esc)", ""]
            let q = ChatLog.question(screen)
            let plainMenu = ChatLog.question(["", " Allow Claude to fetch example.com?", "", "  ❯ Yes", "    Yes, and don't ask again for this domain", "    No, and tell Claude what to do (esc)", ""])
            check("chat: a menu without numbers", plainMenu?.text == ["Allow Claude to fetch example.com?"] && plainMenu?.options.map(\.label) == ["Yes", "Yes, and don't ask again for this domain", "No, and tell Claude what to do (esc)"]
                  && plainMenu?.options.map(\.key) == ["nav:0:0", "nav:0:1", "nav:0:2"], "\(String(describing: plainMenu))")
            check("chat: a question on the terminal", q?.text == ["Bash command", "npm install --save-exact", "Install it", "", "Do you want to proceed?"] && q?.options.map(\.key) == ["1", "2", "3"]
                  && q?.options.first?.selected == true && q?.options.last?.label.hasPrefix("No, and tell Claude") == true && ChatLog.question(["❯ hello", "1. only"]) == nil, "\(String(describing: q))")
            let fx = ProjectReports.Facts(name: "fix-login", worked: 400, branch: "solanum/fix-login", commits: 2, uncommitted: 0,
                                          shortstat: "3 files changed, 42 insertions(+), 7 deletions(-)", files: ["a.swift | 3 ++-"], merge: .clean, into: "main",
                                          outputTokens: 38_000, context: 90_000, summary: "signIn trims the name.\n\nAlso added a test.")
            var shared = ProjectReports.Facts(name: "csv-export", worked: 30)
            shared.shared = true
            shared.shortstat = "4 files changed, 88 insertions(+), 3 deletions(-)"
            var conflict = ProjectReports.Facts(name: "bump", worked: 60, branch: "solanum/bump", commits: 1)
            conflict.merge = .uncommitted(["package.json"])
            conflict.into = "main"
            let msg = ProjectReports.message(["[Solanum] The user merged docs.", ProjectReports.text(fx), ProjectReports.text(shared), ProjectReports.text(conflict)])
            let report1 = ChatCards.report(String(msg.dropFirst(9)))
            check("chat: a report's workers", report1.notes == "The user merged docs." && report1.workers.map(\.name) == ["fix-login", "csv-export", "bump"]
                  && report1.workers[0].branch == "solanum/fix-login" && report1.workers[0].commits == 2 && report1.workers[0].added == 42 && report1.workers[0].removed == 7
                  && report1.workers[0].mergeable && report1.workers[0].into == "main" && report1.workers[0].tokens == "38k" && report1.workers[0].summary == "signIn trims the name.\n\nAlso added a test."
                  && report1.workers[1].shared && report1.workers[1].files == 4 && report1.workers[1].added == 88 && report1.workers[1].branch == nil
                  && !report1.workers[2].mergeable && report1.workers[2].merge == "commit or stash package.json first", "\(report1)")
            check("chat: a report's facts line", ChatCards.factsLine(report1.workers[0]) == "3 files · 2 commits · merges cleanly into main · 38k tokens · 6 min", ChatCards.factsLine(report1.workers[0]))
            check("chat: a shared worker's files in its facts", ChatCards.factsLine(report1.workers[1], claims: ["Sources/Export/**"]).hasPrefix("4 files, all in Sources/Export/** · already in your checkout")
                  && ChatCards.factsLine(report1.workers[0], claims: ["x/**"]).hasPrefix("3 files · ")
                  && ChatCards.stillRunning(["bump-deps"]) == "bump-deps still running" && ChatCards.stillRunning(["a", "b"]) == "2 still running" && ChatCards.stillRunning([]) == nil,
                  ChatCards.factsLine(report1.workers[1], claims: ["Sources/Export/**"]))
            let mixed = ChatPlan(id: "p", input: ["summary": "s", "worktrees": true, "workers": [
                ["name": "fix-login", "task": "a"], ["name": "csv-export", "task": "b", "worktree": false, "files": ["Sources/Export/**"]]]])
            let allShared = ChatPlan(id: "q", input: ["summary": "s", "worktrees": false, "workers": [["name": "a", "task": "a"], ["name": "b", "task": "b", "worktree": true]]])
            let startArgs = mixed.startArguments["workers"] as? [[String: Any]] ?? []
            check("chat: a plan's workers each say where they work", mixed.ownWorktree(mixed.workers[0]) && !mixed.ownWorktree(mixed.workers[1])
                  && !allShared.ownWorktree(allShared.workers[0]) && allShared.ownWorktree(allShared.workers[1])
                  && ChatText.planChip(mixed.workers[0], in: mixed).text == "own worktree · solanum/fix-login"
                  && ChatText.planChip(mixed.workers[1], in: mixed).text == "Lead's folder · Sources/Export/**"
                  && ChatText.planChip(allShared.workers[0], in: allShared).text == "Lead's folder"
                  && startArgs.first?["worktree"] == nil && startArgs.last?["worktree"] as? Bool == false, "\(startArgs)")
            let perWorker = ["propose_plan", "start_workers"].map { name -> Bool in
                let t = ProjectTools.definitions.first { $0["name"] as? String == name }
                let props = ((t?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])?["workers"] as? [String: Any]
                return ((props?["items"] as? [String: Any])?["properties"] as? [String: Any])?["worktree"] != nil
            }
            check("projects: each worker can have its own worktree or not", perWorker == [true, true], "\(perWorker)")
            let fullBrief = ProjectTools.brief(name: "bump-deps", task: "Bump every dependency.\nKeep majors.", project: "p", worktree: .init(branch: "solanum/bump-deps", folder: "/x", base: "abc"))
            let handed = ProjectTools.brief(name: "a", task: "Do x.", project: "p", handoff: "Key file: Sources/X.swift (the parser).")
            check("projects: the handoff goes in the brief", handed.contains("What the Lead already knows") && handed.contains("Sources/X.swift")
                  && ChatCards.brief(handed)?.task == "Do x." && !ProjectTools.brief(name: "a", task: "Do x.", project: "p").contains("What the Lead already knows"))
            check("chat: the word for \"/\" and \"@\"", ChatComplete.token("/com", cursor: 4).map { "\($0.kind)\($0.query)" } == "/com"
                  && ChatComplete.token("look at @Sou", cursor: 12).map { "\($0.kind)\($0.query)|\($0.start)" } == "@Sou|8"
                  && ChatComplete.token("hi /com", cursor: 7) == nil && ChatComplete.token("a@b", cursor: 3) == nil && ChatComplete.token("@", cursor: 1)?.query == "")
            check("chat: files matched fuzzily", ChatComplete.files("chv", in: ["Sources/Core/ChatLog.swift", "Sources/ChatView.swift", "README.md"]).first == "Sources/ChatView.swift"
                  && ChatComplete.files("zzz", in: ["a.swift"]).isEmpty)
            let cmds = ChatComplete.builtins.map { ChatComplete.Suggestion(insert: "/" + $0.0, label: "/" + $0.0, detail: $0.1) }
            check("chat: commands matched", ChatComplete.commands("com", all: cmds).first?.insert == "/compact" && ChatComplete.describe(text: "---\nname: x\ndescription: Does a thing\n---\nbody") == "Does a thing"
                  && ChatComplete.describe(text: "# Review the PR\nmore") == "Review the PR")
            let rampLines = [
                #"{"type":"user","timestamp":"2026-12-03T10:00:00.000Z","message":{"content":"go"}}"#,
                #"{"type":"assistant","timestamp":"2026-12-03T10:05:00.000Z","message":{"id":"m1","usage":{"input_tokens":10,"cache_read_input_tokens":290},"content":[{"type":"tool_use","name":"Read","input":{}}]}}"#,
                #"{"type":"assistant","timestamp":"2026-12-03T10:12:00.000Z","message":{"id":"m2","usage":{"input_tokens":100},"content":[{"type":"tool_use","name":"Edit","input":{}}]}}"#,
                #"{"type":"assistant","timestamp":"2026-12-03T10:16:00.000Z","message":{"id":"m3","usage":{"input_tokens":0},"content":[{"type":"text","text":"done"}]}}"#,
            ].joined(separator: "\n")
            let ramp = ClaudeTranscript.rampUp(Data(rampLines.utf8))
            check("reports: what catching up cost", ramp == .init(before: 300, total: 400, minutesBefore: 12, minutes: 16, edited: true)
                  && ramp.map(ProjectReports.rampUpLine) == "Catching up: 300 of 400 tokens read (75%) and 12 of 16 min, before its first edit.", "\(String(describing: ramp))")
            let launch = ProjectTools.launch("claude 'x'", name: "fix-login", index: 2, env: ["PORT": "$SOLANUM_PORT", "bad key": "x"], setup: "npm ci")
            check("projects: a worker's ports and setup", launch == "export SOLANUM_WORKER=\"fix-login\" SOLANUM_WORKER_INDEX=2 SOLANUM_PORT=41020; export PORT=\"$SOLANUM_PORT\"; ( npm ci ); claude 'x'"
                  && ProjectTools.brief(name: "a", task: "t", project: "p", index: 1).contains("Your own ports: 41010 to 41019"), launch)
            check("chat: a brief's task", ChatCards.brief(fullBrief).map { $0.name + "|" + $0.task } == "bump-deps|Bump every dependency.\nKeep majors." && ChatCards.brief("hello") == nil)
            let perm = ChatCards.permission(["Bash command", "npm install --save-exact", "Install it", "", "Do you want to proceed?"])
            check("chat: a permission prompt", perm == .init(action: "run a command", code: ["npm install --save-exact"], context: "Install it · Do you want to proceed?")
                  && ChatCards.permission(["Do you want to proceed?"]) == nil
                  && ["Yes", "Yes, and don't ask again for npm install commands in /r", "No, and tell Claude what to do differently (esc)"].map(ChatCards.shortLabel)
                  == ["Allow once", "Allow for this project", "Deny"], "\(String(describing: perm))")
            let gapped = ChatLog.question(["", " Bash command", "", "   npm install", "   Install it", "", " Do you want to proceed?", " ❯ 1. Yes", "   2. No (esc)"])
            check("chat: a permission prompt's header a gap up", gapped.flatMap { ChatCards.permission($0.text) }?.code == ["npm install"], "\(String(describing: gapped))")
            // Claude's questions are cards in the conversation; a menu a "/" command opened stays over the box.
            let across = String(repeating: "─", count: 40)
            let bashAsk = ["● I'll build it first.", "", across, " Bash command", "", "   swift build -c release", "   Build the app in release mode", "",
                           " Do you want to proceed?", " ❯ 1. Yes", "   2. Yes, and don't ask again for swift build commands in /Users/me/app",
                           "   3. No, and tell Claude what to do differently (esc)", "", " Esc to cancel · Tab to amend"]
            let editAsk = ["● Now the store.", "", across, " Edit file", " Sources/Auth/AuthStore.swift", " ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌", "  12 -  let token = cache[id]",
                           "  12 +  let token = try cache.load(id)", " ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌", " Do you want to make this edit to AuthStore.swift?", " ❯ 1. Yes",
                           "   2. Yes, allow all edits during this session (shift+tab)", "   3. No, and tell Claude what to do differently (esc)", "", " Esc to cancel"]
            let choiceAsk = ["❯ /review", "", "● A question before I start.", "", across, " ☐ Sign-in", "", " Which sign-in should the app use?", "",
                             " ❯ 1. OAuth", "      Sign in through the provider's page", "   2. API key", "      A key kept in the settings file",
                             "   3. Magic link", "      A one-time link sent by email", "   4. Type something.", "", " Enter to select · ↑/↓ to navigate · Esc to cancel"]
            let modelMenu = ["● Done.", "", "❯ /model", "", across, " Select model", " Switch between Claude models. Applies to this session and future ones.", "",
                             " ❯ 1. Default (recommended) ✔  Opus 5.5 · Most capable for complex work", "   2. Sonnet                    Sonnet 5.5 · Best for everyday tasks",
                             "   3. Haiku                     Haiku 5.5 · Fastest for quick answers", "", " Enter to confirm · Esc to exit"]
            func asked(_ s: ChatAsk.Shown?) -> ChatAsk.Question? { if case .question(let q)? = s { return q } else { return nil } }
            let bash = asked(ChatAsk.read(bashAsk, waiting: true, fromCommand: true))
            check("chat ask: a Bash permission prompt", bash?.kind == .permission && bash?.action == "run a command" && bash?.code == ["swift build -c release"]
                  && bash?.context == "Build the app in release mode" && bash?.options.map { $0.key } == ["1", "2", "3"]
                  && bash.map { $0.options.map { ChatCards.shortLabel($0.label) } } == ["Allow once", "Allow for this project", "Deny"] && bash?.takesWords == true,
                  "\(String(describing: bash))")
            let edit = asked(ChatAsk.read(editAsk, waiting: true, fromCommand: false))
            check("chat ask: an Edit permission prompt", edit?.kind == .permission && edit?.action == "edit AuthStore.swift" && edit?.code == ["Sources/Auth/AuthStore.swift"]
                  && edit?.options.count == 3, "\(String(describing: edit))")
            // Read as not waiting (its keys too far under its first option), it's still Claude's question.
            let choice = asked(ChatAsk.read(choiceAsk, waiting: false, fromCommand: false))
            check("chat ask: an AskUserQuestion with three options", choice?.kind == .choice && choice?.title == "Which sign-in should the app use?" && choice?.header == "Sign-in"
                  && choice?.options.map { $0.label + "|" + $0.detail } == ["OAuth|Sign in through the provider's page", "API key|A key kept in the settings file",
                                                                             "Magic link|A one-time link sent by email", "Type something.|"]
                  && choice?.options.first?.selected == true && choice?.takesWords == true, "\(String(describing: choice))")
            let model = ChatAsk.read(modelMenu, waiting: true, fromCommand: false)
            let modelSent = ChatAsk.read(Array(modelMenu.dropFirst(4)), waiting: true, fromCommand: true)
            if case .menu(let m)? = model, case .menu? = modelSent {
                check("chat ask: /model's menu stays over the box", m.title.first == "Select model" && m.items.count == 3 && m.items.first?.selected == true, "\(m)")
            } else {
                check("chat ask: /model's menu stays over the box", false, "\(String(describing: model)) / \(String(describing: modelSent))")
            }
            check("chat ask: nothing with the prompt back", ChatAsk.read(prompt, waiting: false, fromCommand: true) == nil
                  && ChatAsk.read(["● 1. one", "  2. two", "", across, "❯ ", across], waiting: false, fromCommand: false) == nil)
            let usage = ChatLog.usage(["> hi", "✓ │ Solanum │ ███░░░░ 34% │ $1.20 │ 🤖 Opus 5.5 │ 5h █████████░ 96% 🚨(2h 10m) │ wk ████░░░ 61%"])
            check("chat: context from a status line without limits",
                  ChatLog.statusContext(["● │ ez581-wt │ ████████ 86% 🔥 │ $100.15 │ +591"]) == 86
                  && ChatLog.statusContext(["ctx 41% · opus"]) == 41
                  && ChatLog.statusContext(["50% done"]) == nil && ChatLog.statusContext(["no percent | here"]) == nil)
            check("chat: background shells from Claude Code's footer",
                  ChatLog.backgroundShells(["❯ ", "", "▶▶ auto mode on · 1 shell · ↓ to manage"]) == 1
                  && ChatLog.backgroundShells(["  ⏵⏵ accept edits on · 3 shells · ↓ to manage"]) == 2 + 1
                  && ChatLog.backgroundShells(["2 shells"]) == 2
                  && ChatLog.backgroundShells(["▶▶ auto mode on (shift+tab to cycle)", "the shell script"]) == 0)
            check("chat: usage from the status line", usage == .init(context: 34, fiveHour: 96, week: 61, reset: "2h 10m") && ChatLog.usage(["50% done"]) == nil, "\(String(describing: usage))")
            check("chat: Claude Code's input box", ChatLog.promptBox(["⏺ Hi", "──────", "❯ fix the login", "  and the tests", "──────"], cursorRow: 3) == "fix the login\nand the tests"
                  && ChatLog.promptBox(["╭────╮", "│ >  │", "╰────╯"], cursorRow: 1) == nil)
            check("chat: the busy line", ChatCards.busy("✻ Drafting the Export section… (20s · ↓ 1.2k tokens · esc to interrupt)") == "Drafting the Export section… 20s"
                  && ChatCards.busy("· Thinking… (esc to interrupt)") == "Thinking…", ChatCards.busy("✻ Drafting the Export section… (20s · ↓ 1.2k tokens · esc to interrupt)"))
            let startedLog = ChatLog()
            startedLog.feed(Data(([#"{"type":"assistant","uuid":"p","message":{"content":[{"type":"tool_use","id":"tp","name":"mcp__solanum__propose_plan","input":{"summary":"s","workers":[{"name":"a","task":"x","why":"risky"},{"name":"b","task":"y"}]}}]}}"#,
                                   #"{"type":"user","uuid":"s","message":{"content":"[Solanum] The user started your plan from its card. Started 2 workers."}}"#].joined(separator: "\n") + "\n").utf8))
            check("chat: a plan started from its card", startedLog.items.last?.kind == .started(["a", "b"])
                  && { if case .plan(let p)? = startedLog.items.first?.kind { return p.workers.first?.why == "risky" && p.answered }; return false }())
            check("projects: the brief says what it broke elsewhere", ProjectTools.brief(name: "a", task: "x", project: "p").contains("don't edit it: name it and say what it needs"))
            check("reports: line counts", ProjectReports.lineCounts(" 3 files changed, 40 insertions(+), 2 deletions(-)") == (3, 40, 2)
                  && ProjectReports.lineCounts(" 1 file changed, 1 deletion(-)") == (1, 0, 1) && ProjectReports.lineCounts("") == (0, 0, 0))
            check("reports: token counts", ProjectReports.tokens(950) == "950" && ProjectReports.tokens(12_400) == "12k" && ProjectReports.tokens(1_250_000) == "1.2M")
            let wordOpts = SearchOptions(matchCase: true, wholeWord: true, regex: false)
            check("search: occurrences with the options", WorkspaceMatch.occurrences(of: "cat", in: "cat Cat concat cat", options: .init()) == 4
                  && WorkspaceMatch.occurrences(of: "cat", in: "cat Cat concat cat", options: wordOpts) == 2
                  && WorkspaceMatch.occurrences(of: "c.t", in: "cat cut c.t", options: .init(regex: true)) == 3
                  && WorkspaceMatch.occurrences(of: "c.t", in: "cat cut c.t", options: .init()) == 1)
            let swapped = WorkspaceMatch.replacing("(\\w+)@(\\w+)", with: "$2 at $1", in: "a@b\nc@d", options: .init(regex: true))
            check("search: replacing", WorkspaceMatch.replacing("cat", with: "dog", in: "cat Cat\nconcat cat", options: .init(wholeWord: true)) == ("dog dog\nconcat dog", 3)
                  && WorkspaceMatch.replacing("cat", with: "$1", in: "cat\ncat\ncat", options: .init(), lines: [2]) == ("cat\n$1\ncat", 1)
                  && swapped == ("b at a\nd at c", 2), "\(swapped)")
            check("search: the tools' flags", WorkspaceMatch.localScript(query: "x", dir: "/d", options: .init(matchCase: true, wholeWord: true, regex: true)).contains("rg --null -n -s -w")
                  && WorkspaceMatch.localScript(query: "x", dir: "/d").contains("rg --null -n -i -F"))
            let indexJSON = ##"{"version":1,"themes":[{"id":"hyper-light","name":"Hyper Light","author":"a","dark":true,"background":"#101010","foreground":"#EEEEEE","ansi":["#000000"],"image":"background.jpg","files":["hyper-light/background.jpg","hyper-light/theme.json"]},{"id":"broken","name":"x","background":"#000000","foreground":"#FFFFFF","files":[]}]}"##
            let market = ThemeMarketplace.parseIndex(Data(indexJSON.utf8))
            check("themes: the marketplace's index", market.map(\.id) == ["hyper-light"] && market.first?.image == "background.jpg")
            if let e = market.first {
                let names = ThemeMarketplace.installNames(e).map { "\($0.remote)>\($0.local)" }
                let installed = ThemeMarketplace.installedJSON(Data(#"{"name":"Hyper Light","background-image":"background.jpg","icon":"planet:ash-twin"}"#.utf8), entry: e)
                let j = installed.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                check("themes: installing one", names == ["hyper-light/background.jpg>hyper-light-background.jpg", "hyper-light/theme.json>hyper-light.json"]
                      && j?["background-image"] as? String == "hyper-light-background.jpg" && j?["icon"] as? String == "planet:ash-twin"
                      && installed.flatMap(ThemeMarketplace.marketplaceID) == "hyper-light", "\(names) \(String(describing: j))")
            }
            let packed = ThemeMarketplace.package(Data(#"{"name":"Quantum Moon 2!","background-image":"quantum-moon-2-background.JPG","icon":"flower","marketplace":"x"}"#.utf8), author: "sacaarjain")
            let pj = packed.flatMap { try? JSONSerialization.jsonObject(with: $0.json) as? [String: Any] }
            check("themes: sharing one", packed?.id == "quantum-moon-2" && packed?.files.map { "\($0.from)>\($0.as)" } == ["quantum-moon-2-background.JPG>background.jpg"]
                  && pj?["background-image"] as? String == "background.jpg" && pj?["icon"] as? String == "flower" && pj?["marketplace"] == nil && pj?["author"] as? String == "sacaarjain"
                  && ThemeMarketplace.shareScript(packed: "/t/p", id: "quantum-moon-2", name: "Quantum Moon 2").contains("gh pr create --repo sacaarjain/solanum-themes")
                  && ThemeMarketplace.rgb("#0F2336") == 0x0F2336 && ThemeMarketplace.rgb("#8ED8FF4D") == 0x8ED8FF && ThemeMarketplace.rgb("x") == nil)
            // A regular expression's $ also before a \r (Windows line endings): ripgrep's --crlf; for git grep and grep an
            // optional \r, made by the shell, before each $ that's an anchor (not an escaped one, nor one in brackets).
            check("search: $ ends a line before a carriage return too", WorkspaceMatch.crlfTolerant("a$|b\\$[$]c$") == "a\r?$|b\\$[$]c\r?$"
                  && WorkspaceMatch.crlfTolerant("[]$]x$") == "[]$]x\r?$" && WorkspaceMatch.crlfTolerant("plain") == "plain"
                  && WorkspaceMatch.localScript(query: "x$", dir: "/d", options: .init(regex: true)).contains("--crlf")
                  && WorkspaceMatch.localScript(query: "x$", dir: "/d", options: .init(regex: true)).contains("-e 'x'\"$cr\"'?$'")
                  && !WorkspaceMatch.localScript(query: "x$", dir: "/d").contains("--crlf")
                  && !WorkspaceMatch.localScript(query: "x$", dir: "/d", options: .init(regex: true)).contains("\r"))
            atlassian(results)
            promptChanges(results)
            markdownDocs(results)
            gitPages(results)
            projectReview(results)
            reviewState(results)
            themeSharing(results)
            terminalPaths(results)
            snippetsAndPaste(results)
            spreadsheets(results)
            windowsProjects(results)
            projectEngine(results)
            webSites(results)
            pageTools(results)
        }
    }

    /// The Web Pages extension's saved sites and the rules its pages follow (WebSites.swift).
    static func webSites(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        func valid(_ s: String) -> String? { if case .success(let u) = WebSites.validate(s) { return u.absoluteString }; return nil }
        func problem(_ s: String) -> String { if case .failure(let p) = WebSites.validate(s) { return p.message }; return "" }
        check("web: SHA-256", WebSites.fingerprint([]) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
              && WebSites.fingerprint(Array("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
              && WebSites.fingerprint(Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)) == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
              && WebSites.fingerprint([UInt8](repeating: 0x61, count: 1000)) == "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3",
              WebSites.fingerprint(Array("abc".utf8)))
        check("web: addresses that can be saved", valid("  http://192.168.1.20:8080/ ") == "http://192.168.1.20:8080/" && valid("https://example.com") == "https://example.com"
              && valid("HTTPS://nas.local:8443/drop") == "HTTPS://nas.local:8443/drop" && valid("http://[fe80::1]:8000") != nil && valid("https://203.0.113.9:8443") != nil,
              String(describing: [valid("http://192.168.1.20:8080/"), valid("http://[fe80::1]:8000")]))
        check("web: addresses that can't, and why", problem("192.168.1.20:8080").hasPrefix("Start the address with http://") && problem("").hasPrefix("Enter")
              && problem("ftp://x.local").hasPrefix("Only http://") && problem("http://example.com").hasPrefix("Plain http://")
              && problem("http://") == "That isn't an address that can be opened." && problem("javascript:alert(1)").hasPrefix("Start"), problem("http://"))
        let local = ["localhost", "foo.localhost", "127.0.0.1", "127.9.9.9", "10.0.0.5", "172.16.0.1", "172.31.255.255", "192.168.0.1", "169.254.3.4",
                     "nas.local", "::1", "fd12:3456::1", "fc00::", "fe80::1", "febf::1", "::ffff:192.168.1.1"]
        let public_ = ["example.com", "8.8.8.8", "172.15.0.1", "172.32.0.1", "192.169.0.1", "11.0.0.1", "2001:db8::1", "fec0::1", "::", "127.1",
                       "192.168.1.300", "localhost.example.com", "local", "::ffff:8.8.8.8", "1.2.3.4.5"]
        check("web: local addresses for plain http", local.allSatisfy { WebSites.isLocal(host: $0) }, local.filter { !WebSites.isLocal(host: $0) }.description)
        check("web: everything else needs https", public_.allSatisfy { !WebSites.isLocal(host: $0) }, public_.filter { WebSites.isLocal(host: $0) }.description)
        check("web: allowsInsecure looks at the scheme and the host", WebSites.allowsInsecure(URL(string: "http://[fe80::1%25en0]:80/")!)
              && WebSites.allowsInsecure(URL(string: "http://NAS.Local./x")!) && !WebSites.allowsInsecure(URL(string: "https://192.168.1.2")!)
              && !WebSites.allowsInsecure(URL(string: "http://example.com")!) && !WebSites.allowsInsecure(URL(string: "file:///etc/hosts")!))
        check("web: ports", WebSites.port(of: URL(string: "https://a.local")!) == 443 && WebSites.port(of: URL(string: "http://a.local")!) == 80
              && WebSites.port(of: URL(string: "https://a.local:8443")!) == 8443)
        var site = WebSite(name: "Drop", url: "https://192.168.1.20:8443/")
        let fp = String(repeating: "ab", count: 32)
        site.trust(WebSites.displayFingerprint(fp), host: "192.168.1.20", port: 8443)
        check("web: a trusted certificate is trusted only there", site.trusts(fp, host: "192.168.1.20", port: 8443) && site.trusts(fp.uppercased(), host: "192.168.1.20", port: 8443)
              && !site.trusts(fp, host: "192.168.1.20", port: 8444) && !site.trusts(fp, host: "192.168.1.21", port: 8443)
              && !site.trusts(String(repeating: "cd", count: 32), host: "192.168.1.20", port: 8443)
              && !WebSite(name: "Other", url: "https://192.168.1.20:8443/").trusts(fp, host: "192.168.1.20", port: 8443), site.pins.description)
        site.trust(String(repeating: "cd", count: 32), host: "192.168.1.20", port: 8443)
        check("web: trusting a new certificate replaces the old one", site.pins.count == 1 && !site.trusts(fp, host: "192.168.1.20", port: 8443))
        check("web: fingerprints shown in pairs", WebSites.displayFingerprint("0aff10") == "0A:FF:10" && WebSites.origin(host: "fe80::1", port: 80) == "[fe80::1]:80")
        let other = WebSite(id: "2", name: "Router", url: "http://10.0.0.1/")
        let saved = WebSites.decode(WebSites.encode([site, other]))
        check("web: sites saved and read back", saved == [site, other] && WebSites.decode(Data(#"{"sites":[{"name":"A","url":"http://a.local/"}]}"#.utf8)).first?.pins == [:]
              && WebSites.decode(Data("not json".utf8)).isEmpty, String(describing: saved))
        var pinnedSite = other
        pinnedSite.pinned = true
        let older = WebSites.decode(Data(#"{"sites":[{"id":"9","name":"Old","url":"http://a.local/","pins":{}}]}"#.utf8))
        check("web: a site's shortcut is saved, and older sites read as not pinned",
              WebSites.decode(WebSites.encode([pinnedSite, site])).map(\.pinned) == [true, false]
              && older.count == 1 && older.first?.pinned == false && !WebSite(name: "N", url: "https://n.local/").pinned,
              String(describing: older))
        check("web: the sites file", WebSites.file(in: URL(fileURLWithPath: "/c")).path == "/c/extensions/web-pages/sites.json")
        let names: (String) -> Result<String, WebSiteProblem> = { WebSites.checkName($0, among: [site, other]) }
        check("web: names", (try? names("  Printer ").get()) == "Printer" && (try? names("router").get()) == nil && (try? names(" ").get()) == nil
              && (try? WebSites.checkName("Router", among: [site, other], except: "2").get()) == "Router")
        let taken: Set<String> = ["a.pdf", "a (2).pdf", "notes", "Download"]
        check("web: download names", WebSites.downloadName("a.pdf", exists: taken.contains) == "a (3).pdf" && WebSites.downloadName("../../x/b.txt", exists: taken.contains) == "b.txt"
              && WebSites.downloadName("notes", exists: taken.contains) == "notes (2)" && WebSites.downloadName(".hidden", exists: taken.contains) == "hidden"
              && WebSites.downloadName("", exists: taken.contains) == "Download (2)" && WebSites.downloadName("a:b?.txt", exists: taken.contains) == "b.txt",
              WebSites.downloadName("a:b?.txt", exists: taken.contains))
        // Extension shortcuts (SiteShortcuts.swift): one file layout and one order for both apps.
        let cfg = URL(fileURLWithPath: "/c")
        check("shortcuts: the pinned sites, in the sites' order", SiteShortcuts.pinned([site, pinnedSite, other]).map(\.id) == ["2"])
        check("shortcuts: favicons kept by the site's data id",
              SiteShortcuts.iconFile("0F7A2C3E-1111-2222-3333-444455556666", in: cfg).path == "/c/extensions/web-pages/icons/0F7A2C3E-1111-2222-3333-444455556666.icon"
              && SiteShortcuts.noneFile("parity-docs", in: cfg).lastPathComponent == "3E64E1B4-ED0E-EF9E-043B-9442758836C2.none",
              SiteShortcuts.noneFile("parity-docs", in: cfg).lastPathComponent)
        check("shortcuts: what's a picture", SiteShortcuts.pictureKind(Data([0x89, 0x50, 0x4E, 0x47, 0x0D])) == "png"
              && SiteShortcuts.pictureKind(Data([0, 0, 1, 0, 1, 0])) == "ico" && SiteShortcuts.pictureKind(Data("<?xml?><svg>".utf8)) == "svg"
              && SiteShortcuts.pictureKind(Data("<!doctype html><p>404".utf8)) == nil)
        check("shortcuts: pinned extensions", ExtensionPins.pinned(installed: ["a", "b"], stored: nil) == ["a", "b"]
              && ExtensionPins.pinned(installed: ["a", "b", "c"], stored: ["c", "gone", "a"]) == ["a", "c"]
              && ExtensionPins.setting("b", true, pinned: ["c"], installed: ["a", "b", "c"]) == ["b", "c"]
              && ExtensionPins.setting("c", false, pinned: ["b", "c"], installed: ["a", "b", "c"]) == ["b"])
    }

    /// CSV and .xlsx files read as spreadsheets (Spreadsheet.swift).
    static func spreadsheets(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        check("sheets: CSV", Spreadsheet.csv("a,b\n\"x, y\",\"say \"\"hi\"\"\"\n\"two\nlines\",3\n", delimiter: ",") == [["a", "b"], ["x, y", "say \"hi\""], ["two\nlines", "3"]]
              && Spreadsheet.csv("\u{FEFF}h1;h2\r\n1;2", delimiter: ";") == [["h1", "h2"], ["1", "2"]])
        let fmt = Spreadsheet.TextFormat(delimiter: ",", newline: "\n", endsWithNewline: true, bom: false)
        let original = "a,b\n\"x, y\",\"say \"\"hi\"\"\"\n\"two\nlines\",3\n"
        check("sheets: CSV written back", Spreadsheet.csvText(Spreadsheet.csv(original, delimiter: ","), format: fmt) == original
              && Spreadsheet.csvText([["1", " pad"]], format: .init(delimiter: ";", newline: "\r\n", endsWithNewline: false, bom: true)) == "\u{FEFF}1;\" pad\"")
        check("sheets: the separator", Spreadsheet.delimiter(path: "a.csv", sample: "a;b;c\n1;2;3") == ";" && Spreadsheet.delimiter(path: "a.tsv", sample: "a,b") == "\t"
              && Spreadsheet.delimiter(path: "a.csv", sample: "a,b\n1,2") == ",")
        check("sheets: columns and cells", Spreadsheet.columnName(0) == "A" && Spreadsheet.columnName(26) == "AA" && Spreadsheet.columnName(701) == "ZZ"
              && Spreadsheet.cellRef("C12").map { "\($0.col),\($0.row)" } == "2,11" && Spreadsheet.number("3.0") == "3" && Spreadsheet.number("0.1000000000000001") == "0.1")
        let wbXML = Data(#"<workbook xmlns:r="x"><sheets><sheet name="Data" sheetId="1" r:id="rId1"/></sheets></workbook>"#.utf8)
        let relsXML = Data(#"<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>"#.utf8)
        let sharedXML = Data(#"<sst><si><t>Name</t></si><si><r><t>Ada </t></r><r><t>L</t></r></si></sst>"#.utf8)
        let sheetXML = Data(#"<worksheet><sheetData><row r="1"><c r="A1" t="s"><v>0</v></c><c r="C1"><v>2.50</v></c></row><row r="3"><c r="B3" t="s"><v>1</v></c><c r="C3" t="b"><v>1</v></c></row></sheetData></worksheet>"#.utf8)
        let parts = Spreadsheet.sheets(workbook: wbXML, rels: relsXML)
        check("sheets: an xlsx workbook", parts.map { "\($0.name)|\($0.part)" } == ["Data|xl/worksheets/sheet1.xml"]
              && Spreadsheet.rows(sheet: sheetXML, shared: Spreadsheet.sharedStrings(sharedXML)) == [["Name", "", "2.5"], [], ["", "Ada L", "TRUE"]])
    }

    /// Jira and Bitbucket records, rich text, branch names and pull request diffs (Atlassian.swift).
    static func promptChanges(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        let lines = [
            #"{"type":"user","promptId":"p1","message":{"role":"user","content":"fix the drawer"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit"}]}}"#,
            #"{"type":"user","promptId":"p1","message":{"content":[{"type":"tool_result"}]},"toolUseResult":{"filePath":"/r/a.swift","structuredPatch":[{"oldStart":3,"oldLines":2,"newStart":3,"newLines":3,"lines":[" keep","-old","+new","+more"]}]}}"#,
            #"{"type":"user","promptId":"p1","message":{"content":[{"type":"tool_result"}]},"toolUseResult":{"filePath":"/r/a.swift","structuredPatch":[{"oldStart":20,"oldLines":1,"newStart":21,"newLines":1,"lines":["-x","+y"]}]}}"#,
            #"{"type":"user","promptId":"p1","message":{"content":[{"type":"tool_result"}]},"toolUseResult":{"type":"create","filePath":"/r/new.md","content":"one\ntwo\n","structuredPatch":[]}}"#,
            #"{"type":"user","isMeta":true,"promptId":"m","message":{"content":"<local-command-caveat>"}}"#,
            #"{"type":"user","promptId":"p2","message":{"content":[{"type":"text","text":"<command-name>/clear</command-name>"}]}}"#,
            #"{"type":"user","promptId":"p3","message":{"content":[{"type":"text","text":"now the tests"},{"type":"image"}]}}"#,
        ]
        var scan = PromptChanges.Scan()
        PromptChanges.scan(Data(lines.joined(separator: "\n").utf8), into: &scan)
        let a = scan.edits["p1"]?.first
        check("prompt changes: prompts from a transcript, not tool results, notes or commands", scan.prompts.map(\.text) == ["fix the drawer", "now the tests"]
              && scan.latest?.id == "p3", scan.prompts.map(\.text).joined(separator: " | "))
        check("prompt changes: a prompt's edits, a file's together, and a file written whole",
              scan.edits["p1"]?.map(\.path) == ["/r/a.swift", "/r/new.md"] && a?.added == 3 && a?.removed == 2
              && a?.lines.filter { $0.kind == .hunk }.count == 2 && a?.lines.first { $0.kind == .added }?.new == 4
              && scan.edits["p1"]?.last?.added == 2 && scan.edits["p1"]?.last?.oldPath == nil && scan.edits["p3"] == nil, "")
        let files = PromptChanges.files(raw: ":100644 100644 aaa bbb M\0Sources/a b.swift\0:000000 100644 000 ccc A\0new.md\0:100644 000000 ddd 000 D\0gone.txt\0",
                                        numstat: "3\t1\tSources/a b.swift\0" + "2\t0\tnew.md\0" + "-\t-\tgone.txt\0")
        check("prompt changes: git's files and counts", files == [
            ChangedFile(path: "Sources/a b.swift", change: .modified, added: 3, removed: 1),
            ChangedFile(path: "new.md", change: .added, added: 2, removed: 0),
            ChangedFile(path: "gone.txt", change: .deleted, added: 0, removed: 0, binary: true)], String(describing: files))
        let tail = DiffFile.parse("diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1,2 @@\n hi\n+two\n")
        check("diff: the output's last line break isn't a line", tail.first?.lines.count == 3, String(describing: tail.first?.lines))
        let one = DiffFile.parse("diff --git a/a.swift b/a.swift\n--- a/a.swift\n+++ b/a.swift\n@@ -1,2 +1,2 @@\n keep\n-old\n+new\n").first
        let asked = PromptChanges.ask(about: [(ChangedFile(path: "a.swift", added: 1, removed: 1), one)])
        check("prompt changes: asking about one change, by where it is", asked == "About your change to a.swift (line 2, +1 −1): ", asked)
        let spread = DiffFile.parse("diff --git a/b b/b\n--- a/b\n+++ b/b\n@@ -1,3 +1,4 @@\n x\n+a\n+b\n y\n@@ -20,2 +21,3 @@\n z\n+c\n w\n@@ -40 +42 @@\n-q\n+r\n@@ -60 +62 @@\n-s\n+t\n").first
        let gone = DiffFile.parse("diff --git a/c b/c\n--- a/c\n+++ b/c\n@@ -5,2 +4,0 @@\n-one\n-two\n").first
        let many = PromptChanges.ask(about: [(ChangedFile(path: "src/a.swift", added: 1, removed: 1), one),
                                             (ChangedFile(path: "b.png", change: .added, added: 0, removed: 0, binary: true), nil),
                                             (ChangedFile(path: "b", added: 5, removed: 2), spread),
                                             (ChangedFile(path: "c", added: 0, removed: 2), gone)])
        check("prompt changes: asking about them all, in a line", many == "About the changes you made for my last prompt (a.swift: line 2, +1 −1; "
              + "b.png: new file, +0; b: lines 2–3, 22, 42 and more, +5 −2; c: removed at lines 5–6, +0 −2): ", many)
        check("prompt changes: paths from the repository's top", PromptChanges.relative("/r/x/a.swift", to: "/r") == "x/a.swift"
              && PromptChanges.relative("/elsewhere/a", to: "/r") == "/elsewhere/a", "")
    }

    static func atlassian(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        func json(_ s: String) -> Any? { try? JSONSerialization.jsonObject(with: Data(s.utf8)) }
        check("jira: branch name from a ticket", BranchNames.forIssue(key: "EZ-569", summary: "Add login page (OAuth) — v2!") == "EZ-569-add-login-page-oauth-v2"
              && BranchNames.forIssue(key: "EZ-1", summary: "Fix it", prefix: "feature/") == "feature/EZ-1-fix-it"
              && BranchNames.forIssue(key: "EZ-2", summary: String(repeating: "word ", count: 30)).count <= 60, "")
        check("jira: a team's branch prefix from its branches", BranchNames.prefix(usedIn: ["EZ-1-a", "EZ-2-b", "QA", "remotes/origin/EZ-3-c"]) == nil
              && BranchNames.prefix(usedIn: ["feature/EZ-1-a", "feature/EZ-2-b", "bugfix/EZ-3"]) == "feature", "")
        let dev = JiraBranch.parse(devStatus: json(#"{"detail":[{"branches":[{"name":"EZ-5-a","url":"https://bitbucket.org/ws/repo/branch/EZ-5-a","repository":{"name":"repo","url":"https://bitbucket.org/ws/repo"}},{"name":"EZ-5-b","repository":{"name":"Other"}}]}]}"#))
        let linked = JiraBranch.merged(dev, key: "EZ-5", local: ["main", "EZ-5-a", "origin/EZ-5-c", "origin/EZ-50-x", "ez-5-d"], repo: "ws/repo")
        check("jira: a ticket's branches, from Jira and the repository", dev.map(\.repository) == ["ws/repo", "Other"]
              && linked.map(\.name) == ["EZ-5-a", "EZ-5-c", "ez-5-d", "EZ-5-b"] && linked.map(\.inRepo) == [true, true, true, false],
              linked.map { "\($0.name)@\($0.repository ?? "-")\($0.inRepo)" }.joined(separator: " "))
        let byID = JiraBranch.parse(devStatus: json(#"{"detail":[{"branches":[{"name":"EZ-7-x","repository":{"name":"Web App","url":"https://bitbucket.org/{}/{e945b092-acfe}"}},{"name":"EZ-7-y","repository":{"name":"other","url":"https://bitbucket.org/{}/{aa}"}}]}]}"#))
        let once = JiraBranch.merged(byID, key: "EZ-7", local: ["origin/EZ-7-x"], repo: "ws/web-app")
        check("jira: a branch Jira knows by its repository's id isn't listed twice, nor labeled with the id",
              byID.map(\.repository) == ["Web App", "other"] && once.map(\.name) == ["EZ-7-x", "EZ-7-y"] && once.map(\.inRepo) == [true, false],
              once.map { "\($0.name)@\($0.repository ?? "-")\($0.inRepo)" }.joined(separator: " "))
        let types = BranchType.parse(model: json(#"{"branch_types":[{"kind":"feature","prefix":"feature/","enabled":true},{"kind":"bugfix","prefix":"bugfix/","enabled":true},{"kind":"release","prefix":"release/","enabled":false}]}"#))
        check("jira: a repository's branch types, and a ticket's by default", types.map(\.prefix) == ["feature/", "bugfix/"]
              && BranchType.suggested(for: "Bug", from: types)?.kind == "bugfix" && BranchType.suggested(for: "Story", from: types)?.kind == "feature"
              && BranchType.suggested(for: "Task", from: []) == nil, "")
        let named = JiraBoard(json(#"{"id":466,"name":"ABC board","type":"simple","location":{"projectKey":"ABC","projectName":"Acme Web "}}"#))
        let own = JiraBoard(json(#"{"id":7,"name":"Release train","type":"scrum","location":{"projectKey":"ABC","projectName":"Acme Web"}}"#))
        check("jira: a board Jira named for its project's key goes by the project's name", named?.title == "Acme Web" && own?.title == "Release train", "")
        check("jira: branch names git takes", BranchNames.isValid("EZ-1-a/b") && !BranchNames.isValid("a..b") && !BranchNames.isValid("a b")
              && !BranchNames.isValid("x.lock") && !BranchNames.isValid("-x"), "")
        check("jira: issue keys in text", IssueKeys.all(in: "EZ-569-login and ez-12, not AB-x or 1EZ-3 or EZ-4a") == ["EZ-569", "EZ-12"]
              && IssueKeys.first(in: "feature/PATH2-77-x") == "PATH2-77", String(describing: IssueKeys.all(in: "EZ-569-login and ez-12, not AB-x or 1EZ-3 or EZ-4a")))
        do {
            // A person's avatar color: a fixed hash (FNV-1a's published values), so the same every launch, and from their
            // account, so the same in Jira and Bitbucket; a crowd spreads over the palette.
            let people = (0..<64).map { "5b10ac8d82e05b22cc7d4ef\($0)" }
            let used = Set(people.map(AvatarColor.index(for:)))
            let ann = JiraUser(accountId: "a1", displayName: "Ann"), nameless = JiraUser(accountId: "", displayName: "Bo Li")
            let bb = BitbucketUser(json(#"{"uuid":"{u1}","display_name":"Ann B","account_id":"a1"}"#))
            check("jira: each person keeps one avatar color", AvatarColor.hash("") == 0x811C9DC5 && AvatarColor.hash("a") == 0xE40C292C
                  && used.count == AvatarColor.palette.count && ann.colorKey == "a1" && nameless.colorKey == "Bo Li"
                  && bb?.colorKey == "a1" && AvatarColor.rgb(for: ann.colorKey) == AvatarColor.palette[AvatarColor.index(for: "a1")],
                  "\(used.count) of \(AvatarColor.palette.count) colors used; hash(a) \(String(AvatarColor.hash("a"), radix: 16))")
        }
        let issue = JiraIssue(json(#"{"id":"1","key":"EZ-5","fields":{"summary":"S","status":{"id":"11023","name":"In Progress","statusCategory":{"key":"indeterminate"}},"issuetype":{"name":"Improvement ","subtask":false},"priority":{"name":"High"},"assignee":{"accountId":"a1","displayName":"Ann","avatarUrls":{"48x48":"https://x/a.png"}},"parent":{"key":"EZ-1","fields":{"summary":"Epic"}},"customfield_10704":3,"updated":"2026-11-12T17:14:03.123-0800","description":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Hi "},{"type":"mention","attrs":{"text":"@Bo"}}]},{"type":"bulletList","content":[{"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"one"}]},{"type":"bulletList","content":[{"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"deep"}]}]}]}]}]},{"type":"codeBlock","content":[{"type":"text","text":"x = 1"}]}]}}}"#),
                              storyPointsField: "customfield_10704")
        check("jira: an issue from the API", issue?.type == "Improvement" && issue?.status.category == "indeterminate" && issue?.assignee?.avatarURL == "https://x/a.png"
              && issue?.parentSummary == "Epic" && issue?.storyPoints == 3 && issue?.updated != nil && issue?.projectKey == "EZ", String(describing: issue))
        check("jira: rich text as blocks", issue?.description == [DocBlock(kind: .paragraph, text: "Hi @Bo"), DocBlock(kind: .item(depth: 0, number: nil), text: "one"),
                                                                   DocBlock(kind: .item(depth: 1, number: nil), text: "deep"), DocBlock(kind: .code, text: "x = 1")],
              String(describing: issue?.description))
        let typed = "First line\nsecond\n\n- a\n- b\n\n1. x\n\n```\ncode\n```"
        let round = ADF.blocks(ADF.document(typed))
        check("jira: typed text to rich text and back", round.map(\.kind) == [.paragraph, .item(depth: 0, number: nil), .item(depth: 0, number: nil), .item(depth: 0, number: 1), .code]
              && round[0].text == "First line\nsecond" && ADF.plainText(round) == "First line\nsecond\n\n- a\n- b\n\n1. x\n\n```\ncode\n```", ADF.plainText(round))
        let config = JiraBoardConfig(json(#"{"columnConfig":{"columns":[{"name":"Backlog","statuses":[]},{"name":"To Do","statuses":[{"id":"1"}]},{"name":"Doing","statuses":[{"id":"2"},{"id":"3"}]}]},"estimation":{"field":{"fieldId":"customfield_9"}}}"#))
        check("jira: a board's columns (empty ones left out)", config?.columns.map(\.name) == ["To Do", "Doing"] && config?.storyPointsField == "customfield_9"
              && config?.column(of: JiraStatus(id: "3", name: "", category: "")) == 1, String(describing: config))
        let ts = [JiraTransition(id: "21", name: "Start", to: JiraStatus(id: "3", name: "Review", category: "indeterminate")),
                  JiraTransition(id: "31", name: "Done", to: JiraStatus(id: "9", name: "Done", category: "done"))]
        check("jira: the transition into a column", JiraTransition.into(["2", "3"], from: ts)?.id == "21" && JiraTransition.into(["7"], from: ts) == nil, "")
        check("bitbucket: a repository from its remote", BitbucketRepo(remote: "git@bitbucket.org:acme/web-app.git")?.path == "acme/web-app"
              && BitbucketRepo(remote: "https://me@bitbucket.org/ws/repo-x")?.slug == "repo-x" && BitbucketRepo(remote: "ssh://git@bitbucket.org/ws/r.git/")?.slug == "r"
              && BitbucketRepo(remote: "git@github.com:a/b.git") == nil, "")
        let pr = BitbucketPullRequest(json(#"{"id":7,"title":"EZ-9: Thing","state":"OPEN","source":{"branch":{"name":"EZ-9-thing"},"commit":{"hash":"abc"}},"destination":{"branch":{"name":"QA"},"repository":{"full_name":"ws/r"}},"participants":[{"user":{"uuid":"{u1}","display_name":"Ann"},"role":"REVIEWER","approved":true,"state":"approved"},{"user":{"uuid":"{u2}","display_name":"Bo"},"role":"PARTICIPANT","approved":false,"state":"changes_requested"}],"comment_count":2,"links":{"html":{"href":"https://bitbucket.org/ws/r/pull-requests/7"}}}"#))
        check("bitbucket: a pull request", pr?.issueKey == "EZ-9" && pr?.approvals == 1 && pr?.changesRequested == true && pr?.approved(by: "{u1}") == true
              && pr?.repo?.path == "ws/r" && pr?.destination == "QA", String(describing: pr))
        let files = DiffFile.parse("diff --git a/a.txt b/a.txt\nindex 1..2 100644\n--- a/a.txt\n+++ b/a.txt\n@@ -1,2 +1,2 @@\n keep\n-old\n+new\n"
                                   + "diff --git a/new.bin b/new.bin\nnew file mode 100644\nBinary files /dev/null and b/new.bin differ\n"
                                   + "diff --git a/x.txt b/x.txt\ndeleted file mode 100644\n--- a/x.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone\n")
        check("bitbucket: a pull request's diff, file by file", files.count == 3 && files[0].added == 1 && files[0].removed == 1 && files[0].lines[1].old == 1
              && files[0].lines[3].new == 2 && files[1].isBinary && files[2].newPath == nil && files[2].path == "x.txt" && files[2].removed == 1, String(describing: files))
        let lasting = ["npx vite --host 127.0.0.1", "./start-local.sh", "npm run dev", "vitest --watch", "tail -f log.txt", "docker compose up", "./gradlew bootRun"]
        let ending = ["npx playwright test e2e", "swift build", "npm test", "npx vitest run", "pytest -x", "sleep 20", "./build.sh --no-install"]
        check("commands: servers and watchers keep running, tests and builds end",
              lasting.allSatisfy(CommandKind.keepsRunning) && !ending.contains(where: CommandKind.keepsRunning),
              (lasting.filter { !CommandKind.keepsRunning($0) } + ending.filter(CommandKind.keepsRunning)).joined(separator: "; "))
    }
}
