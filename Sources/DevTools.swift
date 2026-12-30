import AppKit
import WebKit

/// Emulator self-tests: `Solanum.app/Contents/MacOS/Solanum --selftest`
enum SelfTest {
    private typealias Sink = CoreSelfTest.Sink
    private static func feed(_ t: Terminal, _ s: String) { CoreSelfTest.feed(t, s) }
    private static func row(_ t: Terminal, _ r: Int) -> String { CoreSelfTest.row(t, r) }
    private static func make(_ c: Int = 20, _ r: Int = 5) -> (Terminal, Sink) { CoreSelfTest.make(c, r) }

    static func run() -> Bool {
        let results = CoreSelfTest.Results()
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") {
            results.check(name, cond, detail())
        }
        do {
            // Readable text: enough contrast afterwards, the hue kept, and what's already fine or hidden left alone.
            let light = CGColor(srgbRed: 0.78, green: 0.79, blue: 0.81, alpha: 1), yellow = CGColor(srgbRed: 0.82, green: 0.76, blue: 0.25, alpha: 1)
            let dark = CGColor(srgbRed: 0.14, green: 0.15, blue: 0.17, alpha: 1)
            let fixed = RenderPalette.adjusted(yellow, over: light, minimum: 4.5, dim: false)
            check("faint text gains contrast", RenderPalette.contrast(fixed, light) >= 4.5 && RenderPalette.contrast(fixed, light) < 4.7)
            if let f = RenderPalette.rgb(fixed) { check("its hue stays", f.r > f.b && f.g > f.b) }
            check("readable text is left alone", RenderPalette.adjusted(dark, over: light, minimum: 4.5, dim: false) === dark)
            check("hidden text stays hidden", RenderPalette.adjusted(light, over: light, minimum: 4.5, dim: false) === light)
            let lifted = RenderPalette.adjusted(dark, over: dark.copy(alpha: 1)!.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)!, minimum: 4.5, dim: false)
            check("same color is hidden on dark too", lifted === dark)
            let onDark = RenderPalette.adjusted(CGColor(srgbRed: 0.25, green: 0.25, blue: 0.3, alpha: 1), over: dark, minimum: 4.5, dim: false)
            check("over a dark cell it lightens", RenderPalette.contrast(onDark, dark) >= 4.5)
        }
        do {
            // Extensions pinned to the edge strip: everything installed before pinning existed stays on the strip; after,
            // just what's listed and still installed, in the installed order.
            check("extensions: all pinned when extensions.json has no pinned list",
                  Extensions.pinnedSet(installed: ["atlassian", "sleeper", "web-pages"], stored: nil) == ["atlassian", "sleeper", "web-pages"])
            check("extensions: the pinned list kept, in installed order, without what's gone",
                  Extensions.pinnedSet(installed: ["atlassian", "sleeper", "web-pages"], stored: ["web-pages", "gone", "atlassian"]) == ["atlassian", "web-pages"])
            check("extensions: an empty pinned list pins nothing", Extensions.pinnedSet(installed: ["sleeper"], stored: []).isEmpty)
        }
        do {
            // Workers' colors: given in order, kept by name, saved with the session (one from before they were: given again).
            func project() -> ProjectInfo { ProjectInfo(lead: nil, leadPane: "p", name: "App", folder: "/", ownsGroup: true) }
            let p = project()
            p.giveColor("a", live: [])
            p.giveColor("b", live: ["a"])
            p.giveColor("a", live: ["b"])
            check("worker colors: one each, and a name keeps its own", p.colors == ["a": 0, "b": 1])
            var st = ProjectState(name: "App", folder: "/", ownsGroup: true, leadTab: 0, leadPane: 0)
            st.colors = p.colors
            let back = (try? JSONEncoder().encode(st)).flatMap { try? JSONDecoder().decode(ProjectState.self, from: $0) }
            let q = project()
            q.restoreColors(back?.colors, workers: ["b"])
            q.giveColor("c", live: ["b"])
            check("worker colors: saved and restored, gone workers' too", back?.colors == p.colors && q.colors == ["a": 0, "b": 1, "c": 2], "\(q.colors)")
            let old = try? JSONDecoder().decode(ProjectState.self, from: Data(#"{"name":"App","folder":"/","ownsGroup":true,"leadTab":0,"leadPane":0}"#.utf8))
            let r = project()
            r.restoreColors(old?.colors, workers: ["x", "y"])
            check("worker colors: an older session's workers get theirs in order", old != nil && r.colors == ["x": 0, "y": 1])
        }
        do {
            // The Lead's chat: names colored in drawn text, the chip a block opens with (and what's copied of it), and whose
            // a list item's own second line is.
            var read = ChatWorkerReader.Result()
            read.colors = ["fix-login": 0, "csv-export": 1]
            read.names = WorkerNames(["fix-login", "csv-export"])
            let look = ChatThreadLook(read, Config.shared.theme)
            let font = NSFont.systemFont(ofSize: 14)
            func inline(_ s: String) -> NSAttributedString { MarkdownLite.inline(s, font: font, color: .white) }
            let t = ChatThreadText("", turn: "csv-export", isMessage: true, look: look)
            let a = t.next(.paragraph, inline("**fix-login**: Should it? `csv-export` too.")), plain = t.next(.paragraph, inline("Nothing named."))
            let s = a.text?.string ?? ""
            check("chat threads: a block that opens with a worker's name gets its chip", a.worker == "fix-login" && a.tagged && s == "\u{00A0}fix-login Should it? csv-export too.", s)
            check("chat threads: other names are colored", a.text.map { $0.attribute(.foregroundColor, at: ($0.string as NSString).range(of: "csv-export").location, effectiveRange: nil) as? NSColor } == look.colors["csv-export"]?.text)
            check("chat threads: a block that names nobody, after another worker's, is nobody's (not its turn's)", plain.worker == nil && !plain.tagged && plain.text?.string == "Nothing named.")
            t.start()
            check("chat threads: gone through once, and kept", t.next(.paragraph, nil).text === a.text)
            if let x = a.text {
                let all = NSRange(location: 0, length: x.length)
                check("chat threads: a chip is copied as its name and a colon", ChatThreadText.plain(x, all) == "fix-login: Should it? csv-export too."
                      && ChatThreadText.plain(x, NSRange(location: 0, length: 5)) == "fix-" && ChatThreadText.plain(x, NSRange(location: 11, length: 10)) == "Should it?",
                      ChatThreadText.plain(x, all))
            }
            let card = ChatThreadText("", turn: "fix-login", isMessage: false, look: look).next(.paragraph, inline("fix-login: done."))
            // Only one worker's parts drawn: as many as Core says, with no room left for the rest.
            let canvas = ChatCanvas(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
            canvas.threads = read
            let reply = "Four questions:\n\n1. fix-login: Keep it?\n2. csv-export: A row?\n   or a column\n3. fix-login: Delete it?\n\n---\n\n| csv-export | 1 |\n| --- | --- |\n| a | b |\n\n```\nx\n```\n\nThat's all."
            func laid(_ text: String, _ only: String?) -> (h: CGFloat, t: ChatThreadText?) {
                let t = canvas.threadText(text, text, turn: nil, isMessage: true)
                return (MarkdownLite.draw(text, in: canvas, x: 0, y: 0, width: 500, measuring: true, thread: t, only: only), t)
            }
            let one = laid(reply, "fix-login"), both = laid("1. fix-login: Keep it?\n3. fix-login: Delete it?", nil)
            check("chat focus: a reply's parts about one worker, as if the rest weren't there", one.t?.shown == 2 && one.h == both.h && one.t.map { $0.left > 4 } == true, "\(one.h) \(both.h) \(one.t?.left ?? -1)")
            check("chat focus: all of it again after", laid(reply, nil).t?.left == 0 && laid(reply, nil).h > one.h)
            check("chat threads: no chip in a card's own words", !card.tagged && card.text?.string == "fix-login: done.")

            // "Needs you": a stopped worker once, not when the Lead's asking it already.
            func ask(_ item: String, _ text: String) -> ChatWorkers.Ask { .init(id: item + "?0", kind: .question, item: item, worker: "csv-export", text: text) }
            let told = ChatItem(id: "s", kind: .solanum("[Solanum] \"csv-export\" is asking something and is stopped until it's answered:\n  Which format?\nAnswer it with answer_worker (x)."))
            let said = ChatItem(id: "a", kind: .assistant("ISO, or the user's own?"))
            let stopped = [(name: "csv-export", text: "Which format should dates be in?")]
            check("needs you: a stopped worker is added", ChatNeedsYou.adding(stopped, to: [], items: []).map(\.kind) == [.worker])
            check("needs you: not when the Lead's asked it since it was told", ChatNeedsYou.adding(stopped, to: [ask("a", "ISO, or the user's own?")], items: [told, said]).count == 1)
            check("needs you: but with an older question about it", ChatNeedsYou.adding(stopped, to: [ask("a", "ISO, or the user's own?")], items: [said, told]).count == 2)
            check("needs you: not when it's the same words", ChatNeedsYou.adding(stopped, to: [ask("a", "Which format should dates be in?")], items: [said]).count == 1)
        }
        do {
            // The page tools (AgentPages.swift): the scripts put in agents' pages parse, and what an agent may open is what
            // Web Pages' own policy allows.
            let bad = AgentPageScripts.syntaxProblems()
            check("page tools: the scripts put in pages parse", bad.isEmpty, bad.joined(separator: "; "))
            let asked = ["http://127.0.0.1:41010/", "localhost:3000", "https://example.com/a", "http://example.com", "http://10.0.0.2", "file:///etc/hosts", "data:text/html,x", "ws://localhost"]
            let opened = asked.compactMap { a -> String? in if case .success(let u) = PageTools.address(a) { return u.absoluteString }; return nil }
            check("page tools: agents open what Web Pages allows, and nothing else", opened == ["http://127.0.0.1:41010/", "http://localhost:3000", "https://example.com/a", "http://10.0.0.2"]
                  && opened.allSatisfy { WebPagesView.policy(URL(string: $0)!) == .allow } && WebPagesView.policy(URL(string: "http://example.com")!) == .insecure, "\(opened)")
        }
        do {
            // Sleeper: points under a league's own scoring, with projections' kicking buckets matched to the league's.
            let scoring: [String: Double] = ["rec": 0.5, "rec_yd": 0.1, "rush_att": 0.2, "fgm_50_59": 5, "fgmiss": -1]
            check("sleeper scoring", Sleeper.points(["rec": 4, "rec_yd": 50, "rush_att": 10, "pass_yd": 300], scoring) == 9)
            check("sleeper kicking buckets", Sleeper.points(["fgm_50p": 1, "fgmiss_40_49": 0.5, "fgmiss_50p": 0.5], scoring) == 4)
            check("sleeper number format", Sleeper.format(12) == "12" && Sleeper.format(12.5) == "12.5" && Sleeper.format(19.489999) == "19.49")
            let r = SleeperRoster(["roster_id": 3, "players": ["a", "b", "c", "d"], "starters": ["a"], "reserve": ["d"],
                                   "settings": ["wins": 5, "losses": 3, "fpts": 900, "fpts_decimal": 45]])
            check("sleeper roster", r?.bench == ["b", "c"] && r?.pointsFor == 900.45 && r?.recordText == "5-3")
            check("sleeper advice: the week it's for, kept or from its title",
                  Sleeper.Advice(["summary": "x", "title": "Week 9: Antonio Williams start/sit"])?.week == 9
                  && Sleeper.Advice(["summary": "x", "week": 11, "title": "Week 9 lineup"])?.week == 11
                  && Sleeper.Advice(["summary": "x", "title": "Waiver targets"])?.week == nil)
            check("sleeper slot names", SleeperLeagueSnapshot.slotName("SUPER_FLEX") == "SF" && SleeperLeagueSnapshot.slotName("WRRB_FLEX") == "W/R")
            // The MCP server: handshake, tool list, and an unknown tool refused (all offline).
            let tools = SleeperTools()
            let ini = MCPServer.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]], tools)
            check("mcp initialize", (ini?["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")
            check("mcp notification unanswered", MCPServer.handle(["jsonrpc": "2.0", "method": "notifications/initialized"], tools) == nil)
            let list = (MCPServer.handle(["jsonrpc": "2.0", "id": 2, "method": "tools/list"], tools)?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
            check("mcp tools listed", (list?.count ?? 0) >= 15 && list?.allSatisfy { $0["inputSchema"] != nil } == true)
            let bad = MCPServer.handle(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "nope"]], tools)
            check("mcp unknown tool refused", (bad?["error"] as? [String: Any])?["code"] as? Int == -32602)
            let relay = ProjectRelay()
            let pList = (MCPServer.handle(["jsonrpc": "2.0", "id": 4, "method": "tools/list"], relay)?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
            let pIni = (MCPServer.handle(["jsonrpc": "2.0", "id": 5, "method": "initialize", "params": [:]], relay)?["result"] as? [String: Any])
            check("projects mcp: its tools and instructions", pList?.count == ProjectTools.definitions.count && (pList?.count ?? 0) >= 22 && (pIni?["instructions"] as? String)?.contains("Most requests should not be split") == true
                  && (pIni?["serverInfo"] as? [String: Any])?["name"] as? String == "solanum")
        }
        do {
            // A worker's worktree, made in a real repository: its branch and folder (a second one of the same name gets -2),
            // git told to ignore them, what git doesn't carry brought over, and the Lead's Claude Code memory shared.
            let fm = FileManager.default
            let base = fm.temporaryDirectory.appendingPathComponent("solanum-wt-\(getpid())").resolvingSymlinksInPath().path
            defer { try? fm.removeItem(atPath: base) }
            let repo = base + "/repo", home = base + "/home"
            try? fm.createDirectory(atPath: repo + "/app/node_modules/pkg", withIntermediateDirectories: true)
            try? fm.createDirectory(atPath: ProjectWorktrees.claudeProjectFolder(for: repo + "/app", home: home) + "/memory", withIntermediateDirectories: true)
            fm.createFile(atPath: repo + "/app/node_modules/pkg/index.js", contents: Data("x".utf8))
            fm.createFile(atPath: repo + "/.env", contents: Data("KEY=1".utf8))
            fm.createFile(atPath: repo + "/app/main.js", contents: Data("y".utf8))
            fm.createFile(atPath: repo + "/.gitignore", contents: Data("node_modules\n.env\n".utf8))
            let made = Projects.sh("git init -q && git add -A && git -c user.name=t -c user.email=t@t commit -qm init", in: repo)
            let checkout = ProjectWorktrees.parseCheckout(Projects.sh(ProjectWorktrees.checkoutScript, in: repo + "/app").out)
            check("worktrees: the Lead's checkout, live", made.ok && checkout?.top.hasSuffix("/solanum-wt-\(getpid())/repo") == true && checkout?.prefix == "app/" && checkout?.head.count ?? 0 >= 7 && checkout?.changes == 0, "\(made.err) \(String(describing: checkout))")
            let first = ProjectWorktrees.parseAdded(Projects.sh(ProjectWorktrees.addScript(top: repo, name: "docs"), in: repo).out)
            let again = Projects.sh(ProjectWorktrees.addScript(top: repo, name: "docs"), in: repo)
            let second = ProjectWorktrees.parseAdded(again.out)
            check("worktrees: made, a second one beside it", first?.branch == "solanum/docs" && first?.folder == repo + "/.claude/worktrees/docs"
                  && second?.branch == "solanum/docs-2" && fm.fileExists(atPath: repo + "/.claude/worktrees/docs-2/app/main.js"), "\(String(describing: first)) \(String(describing: second)) \(again.err)")
            check("worktrees: git ignores them", Projects.sh("git status --porcelain", in: repo).out.isEmpty
                  && (try? String(contentsOfFile: repo + "/.git/info/exclude", encoding: .utf8))?.components(separatedBy: "/.claude/worktrees/").count == 2)
            if let f = first {
                let brought = Projects.bringOver(ProjectWorktrees.carryOver(in: repo), from: repo, to: f.folder)
                check("worktrees: packages cloned, .env copied", Set(brought) == ["app/node_modules", ".env"] && fm.fileExists(atPath: f.folder + "/app/node_modules/pkg/index.js")
                      && (try? String(contentsOfFile: f.folder + "/.env", encoding: .utf8)) == "KEY=1", "\(brought)")
                check("worktrees: nothing brought twice", Projects.bringOver(ProjectWorktrees.carryOver(in: repo), from: repo, to: f.folder).isEmpty)
                let shared = ProjectWorktrees.shareMemory(lead: repo + "/app", worker: f.folder + "/app", home: home)
                let link = try? fm.destinationOfSymbolicLink(atPath: ProjectWorktrees.claudeProjectFolder(for: f.folder + "/app", home: home) + "/memory")
                check("worktrees: memory shared", shared && link == ProjectWorktrees.claudeProjectFolder(for: repo + "/app", home: home) + "/memory"
                      && !ProjectWorktrees.shareMemory(lead: repo + "/app", worker: f.folder + "/app", home: home))
                fm.createFile(atPath: f.folder + "/app/new.js", contents: Data("z".utf8))
                _ = Projects.sh("git add -A && git -c user.name=t -c user.email=t@t commit -qm work && echo more >> app/main.js", in: f.folder)
                let progress = ProjectWorktrees.parseProgress(Projects.sh(ProjectWorktrees.progressScript(base: checkout?.head ?? "HEAD"), in: f.folder).out)
                check("worktrees: a worker's progress, live", progress?.commits == 1 && progress?.uncommitted == 1 && progress?.committedFiles == 1, "\(String(describing: progress))")
                // Its report's facts, a merge check against the Lead, the merge, and throwing a worker away.
                var facts = ProjectReports.Facts(name: "docs", branch: f.branch)
                ProjectReports.parseFacts(Projects.sh(ProjectReports.factsScript(base: checkout?.head ?? "HEAD"), in: f.folder).out, into: &facts)
                check("reports: facts, live", facts.commits == 1 && facts.uncommitted == 1 && facts.shortstat.contains("2 files changed"), "\(facts)")
                let cleanCheck = ProjectReports.parseMergeCheck(Projects.sh(ProjectReports.mergeCheckScript(branch: f.branch), in: repo + "/app").out)
                _ = Projects.sh("git checkout -q -- . && git clean -qfd", in: f.folder)
                if let s = second {
                    _ = Projects.sh("echo other > app/new.js && git add -A && git -c user.name=t -c user.email=t@t commit -qm clash", in: s.folder)
                }
                let merged = Projects.sh(ProjectReports.mergeScript(branch: f.branch), in: repo + "/app")
                let clashCheck = ProjectReports.parseMergeCheck(Projects.sh(ProjectReports.mergeCheckScript(branch: second?.branch ?? ""), in: repo).out)
                check("reports: merge check, live", cleanCheck.into == "master" || cleanCheck.into == "main", "\(cleanCheck)")
                check("reports: clean, then a conflict", cleanCheck.merge == .clean && (clashCheck.merge == .conflicts(["app/new.js"]) || clashCheck.merge == .unknown), "\(clashCheck)")
                check("reports: merged", merged.ok && fm.fileExists(atPath: repo + "/app/new.js") && !merged.out.isEmpty, merged.err)
                let failed = Projects.sh(ProjectReports.mergeScript(branch: second?.branch ?? ""), in: repo)
                // A file the branch changes, edited and left uncommitted in the Lead's checkout: git would refuse the merge.
                if let s2 = second {
                    try? "mine".write(toFile: repo + "/app/new.js", atomically: true, encoding: .utf8)
                    let dirty = ProjectReports.parseMergeCheck(Projects.sh(ProjectReports.mergeCheckScript(branch: s2.branch), in: repo).out)
                    check("reports: uncommitted changes in the way", dirty.merge == .uncommitted(["app/new.js"]) || dirty.merge == .conflicts(["app/new.js"]), "\(dirty)")
                    _ = Projects.sh("git checkout -q -- .", in: repo)
                }
                check("reports: a merge that stops is undone", !failed.ok && Projects.sh("git status --porcelain", in: repo).out.isEmpty
                      && !fm.fileExists(atPath: repo + "/.git/MERGE_HEAD"), failed.err)
                // A worktree that Solanum didn't make, and its branch, stay whatever asks.
                let theirs = repo + "-theirs"
                _ = Projects.sh("git worktree add -q -b theirs '\(theirs)'", in: repo)
                let refused = Projects.sh(ProjectReports.discardScript(branch: "theirs"), in: repo)
                check("reports: a checkout of the user's is never removed", !refused.ok && fm.fileExists(atPath: theirs + "/app")
                      && Projects.sh("git branch", in: repo).out.contains("theirs"), refused.err)
                _ = Projects.sh("git worktree remove --force '\(theirs)'", in: repo)
                let gone = Projects.sh(ProjectReports.discardScript(branch: second?.branch ?? ""), in: repo)
                check("reports: discarded, its commit said", gone.ok && gone.out.count >= 7 && !fm.fileExists(atPath: second?.folder ?? "/")
                      && !Projects.sh("git branch", in: repo).out.contains("docs-2"), gone.err)
            }
        }
        do {
            // Git Status: a file both staged and changed again is in both groups, renames keep their old name.
            let out = "/repo\n# branch.oid abcdef1234\0# branch.head main\0# branch.upstream origin/main\0# branch.ab +2 -1\0"
                + "1 MM N... 100644 100644 100644 a b both.txt\0"
                + "2 R. N... 100644 100644 100644 a b R100 new name.txt\0old name.txt\0"
                + "1 .D N... 100644 100644 100644 a b gone.txt\0"
                + "u UU N... 100644 100644 100644 100644 a b c fight.txt\0"
                + "? fresh.txt\0\u{1E}"
                + "3\t1\tboth.txt\00\t0\t\0old name.txt\0new name.txt\0\u{1E}"
                + "2\t0\tboth.txt\00\t4\tgone.txt\0-\t-\tpic.png\0\u{1E}"
                + "Fix it\0" + "2 hours ago\n"
            if let r = GitStatusReport(output: Data(out.utf8)) {
                check("status: branch and upstream", r.branch == "main" && r.upstream == "origin/main" && r.ahead == 2 && r.behind == 1)
                check("status: a file in both groups", r.staged.first?.path == "both.txt" && r.staged.first?.added == 3 && r.changed.first?.path == "both.txt" && r.changed.first?.added == 2)
                check("status: rename", r.staged.last?.path == "new name.txt" && r.staged.last?.oldPath == "old name.txt" && r.staged.last?.code == "R")
                check("status: deleted, conflict, untracked", r.changed.last?.code == "D" && r.changed.last?.removed == 4 && r.conflicts.first?.path == "fight.txt" && r.untracked.first?.path == "fresh.txt")
                check("status: last commit", r.lastCommit == "Fix it" && r.lastCommitDate == "2 hours ago")
            } else {
                check("status: parses", false)
            }
            check("status: not a repository", GitStatusReport(output: Data()) == nil)
            let diff = "diff --git a/x b/x\nindex 1..2 100644\n--- a/x\n+++ b/x\n@@ -3,3 +3,3 @@ func\n keep\n-old\n+new\n\\ No newline at end of file\n"
            let lines = GitDiffLine.parse(Data(diff.utf8))
            check("diff: hunk and numbers", lines.map(\.kind) == [.hunk, .context, .removed, .added] && lines[1].old == 3 && lines[1].new == 3 && lines[2].old == 4 && lines[3].new == 4 && lines[3].text == "new")
            check("diff: binary", GitDiffLine.parse(Data("Binary files a/x and b/x differ\n".utf8)).first?.kind == .note)
            let conflict = GitDiffLine.parse(Data("diff --cc x\n@@@ -1,1 -1,1 +1,5 @@@\n++<<<<<<< HEAD\n +ours\n- theirs\n".utf8))
            check("diff: conflict", conflict.map(\.kind) == [.hunk, .added, .added, .removed] && conflict[1].new == nil)
            check("diff: nothing", GitDiffLine.parse(Data()).isEmpty)
            let commit = "/repo\nabc123\u{1F}abc\u{1F}Ada\u{1F}2 days ago\u{1F}Fix: it, really\nparent1\u{1E}"
                + "M\0a.txt\0R100\0old.txt\0new.txt\0A\0b c.txt\0\u{1E}"
                + "3\t1\ta.txt\00\t0\t\0old.txt\0new.txt\0-\t-\tb c.txt\0"
            if let r = GitStatusReport(commitOutput: Data(commit.utf8)), let c = r.commit {
                check("commit: header", c.short == "abc" && c.author == "Ada" && c.subject == "Fix: it, really" && c.base == "parent1")
                check("commit: files", r.changed.map(\.path) == ["a.txt", "new.txt", "b c.txt"] && r.changed[0].added == 3 && r.changed[1].oldPath == "old.txt" && r.changed[1].code == "R" && r.changed[2].added == nil)
            } else {
                check("commit: parses", false)
            }
        }
        do {
            // Search in Project Folder: all three tools' output, odd names, and long lines.
            let rg = WorkspaceMatch.parse(Data("./src/a b.txt\u{0}12:  hello: world\nc.txt\u{0}3:hello\n".utf8))
            check("find: ripgrep and grep", rg == [WorkspaceMatch(path: "src/a b.txt", line: 12, text: "  hello: world"), WorkspaceMatch(path: "c.txt", line: 3, text: "hello")])
            let gitGrep = WorkspaceMatch.parse(Data("src/x:y.txt\u{0}7\u{0}hello\nz.txt\u{0}8:hello\n".utf8))
            check("find: git grep", gitGrep.map(\.path) == ["src/x:y.txt", "z.txt"] && gitGrep[0].line == 7 && gitGrep[0].text == "hello")
            check("find: not a match line", WorkspaceMatch.parse(Data("Binary file x matches\n".utf8)).isEmpty)
            let long = String(repeating: "x", count: 100) + "needle"
            check("find: long line starts near the match", WorkspaceMatch.excerpt(long, query: "NEEDLE").hasPrefix("…") && WorkspaceMatch.excerpt(long, query: "NEEDLE").contains("needle"))
            check("find: trims indentation", WorkspaceMatch.excerpt("    let a = 1", query: "a") == "let a = 1")
        }
        do {
            // Reconnecting keeps just how to reach the host, whatever the session ran there.
            let c = RemoteSession.connectionArgs
            check("ssh args: plain", c("myhost") == "myhost" && c("-p 2222 me@host") == "-p 2222 me@host" && c("-p2222 -i ~/k host") == "-p2222 -i ~/k host")
            check("ssh args: a reconnect's command dropped", c("-t mb1.example.com cd\\ \\'/mnt\\'\\ 2\\>/dev/null\\;\\ exec\\ \\\"\\$SHELL\\\"\\ -l") == "mb1.example.com")
            check("ssh args: quoted command dropped", c("-t -o 'ProxyJump bastion' host 'cd /x; exec $SHELL -l'") == "-o 'ProxyJump bastion' host")
            check("ssh args: flags kept, -t dropped", c("-A -tt -v host ls") == "-A -v host" && c("-o") == nil && c("") == nil)
        }
        do {
            // Closing a pane stops what's running in it, also jobs a script put in process groups of their own (`set -m`),
            // which the shell doesn't know about. Jobs the user kept (nohup, disown) keep running.
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("solanum-hangup-\(getpid())").path
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let script = """
            #!/bin/bash
            set -m
            echo $$ > '\(dir)/script'
            sleep 300 & echo $! > '\(dir)/nested'
            nohup sleep 300 >/dev/null 2>&1 & echo $! > '\(dir)/nohup'
            wait
            """
            try? script.write(toFile: dir + "/run.sh", atomically: true, encoding: .utf8)
            func pid(_ name: String) -> pid_t? {
                (try? String(contentsOfFile: dir + "/" + name, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
            func alive(_ p: pid_t?) -> Bool { p.map { kill($0, 0) == 0 } ?? false }
            func waitUntil(_ cond: () -> Bool) { for _ in 0..<100 where !cond() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) } }
            let pty = PTYProcess(executable: "/bin/bash", args: ["bash", "--noprofile", "--norc", "-i"], env: ["TERM": "dumb", "PATH": "/usr/bin:/bin"], cwd: dir, cols: 80, rows: 24)
            pty?.start()
            pty?.write(Array("sleep 300 & echo $! > disowned; disown; /bin/bash run.sh\n".utf8))
            waitUntil { pid("disowned") != nil && pid("script") != nil && pid("nested") != nil && pid("nohup") != nil }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            check("hangup: all started", alive(pid("disowned")) && alive(pid("script")) && alive(pid("nested")) && alive(pid("nohup")))
            pty?.terminate()
            waitUntil { !alive(pid("script")) && !alive(pid("nested")) }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            check("hangup: the script stops", !alive(pid("script")))
            check("hangup: its job in a process group of its own stops too", !alive(pid("nested")))
            check("hangup: nohup keeps running", alive(pid("nohup")))
            check("hangup: disowned keeps running", alive(pid("disowned")))
            for name in ["script", "nested", "nohup", "disowned"] { if let p = pid(name) { kill(p, SIGKILL) } }
        }
        CoreSelfTest.run(results)
        do {
            // The Atlassian tokens' file: only its owner can read it (or its folder), and it's rewritten whole.
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("solanum-tokens-\(getpid())/atlassian")
            let f = dir.appendingPathComponent("tokens.json")
            AtlassianTokens.write(["jira": "a"], to: f)
            AtlassianTokens.write(["jira": "b", "bitbucket": "c"], to: f)
            let mode = { (p: String) in ((try? FileManager.default.attributesOfItem(atPath: p))?[.posixPermissions] as? NSNumber)?.intValue ?? -1 }
            let ok = AtlassianTokens.read(f) == ["jira": "b", "bitbucket": "c"] && mode(f.path) == 0o600 && mode(dir.path) == 0o700
                && (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) == ["tokens.json"]
            AtlassianTokens.write([:], to: f)
            results.check("jira: tokens kept in a file only you can read", ok && !FileManager.default.fileExists(atPath: f.path),
                          "mode \(String(mode(f.path), radix: 8)) dir \(String(mode(dir.path), radix: 8))")
            try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
        }
        do {
            check("OSC 8 link schemes", TerminalView.hyperlinkURL("https://a.com/x")?.absoluteString == "https://a.com/x"
                  && TerminalView.hyperlinkURL("file://localhost/tmp/a%20b")?.path == "/tmp/a b"
                  && TerminalView.hyperlinkURL("file://some-other-host.example/tmp/a") == nil
                  && TerminalView.hyperlinkURL("x-apple.systempreferences:foo") == nil)
        }
        do {
            check("hex round-trip", NSColor(hex: "#1A2B3C").hexString == "#1A2B3C" && NSColor(hex: "#11223380").hexString == "#11223380")
            let t = ThemeLibrary.builtIn[1]
            let j = t.json
            let back = Theme(name: j["name"] as! String, bg: j["background"] as! String, bg2: j["background2"] as? String, fg: j["foreground"] as! String,
                             cursor: j["cursor"] as? String, selection: j["selection"] as? String, accent: j["accent"] as! String,
                             chrome: j["chrome"] as? String, ansi: j["ansi"] as! [String])
            check("theme JSON round-trip", back.json as NSDictionary == j as NSDictionary)
        }
        do {
            func urls(_ s: String) -> [String] { TerminalView.links(in: s).map(\.url.absoluteString) }
            check("links: trailing punctuation", urls("It's up at http://127.0.0.1:3007.") == ["http://127.0.0.1:3007"])
            check("links: bare localhost gets http", urls("ready on localhost:5173/app, go") == ["http://localhost:5173/app"])
            check("links: 0.0.0.0 opens as localhost", urls("listening on http://0.0.0.0:8000") == ["http://localhost:8000"])
            check("links: no port, no link", urls("ssh localhost and 127.0.0.1") == [])
            check("links: inside a scheme link once", urls("(see https://localhost:3000/x)") == ["https://localhost:3000/x"])
            func named(_ s: String) -> [String] { FileLinks.mentions(in: s).map { $0.path + ($0.line.map { ":\($0)" } ?? "") } }
            check("file links: with a line", named("at Sources/AgentStatus.swift:52.") == ["at", "Sources/AgentStatus.swift:52"])
            check("file links: line and column", named("x.swift:7:3: error") == ["x.swift:7", "error"])
            check("file links: in quotes and brackets", named("(`~/a.md`) \"b/c\",") == ["~/a.md", "b/c"])
            check("file links: no line 0", FileLinks.mentions(in: "a.txt:0").first?.line == nil)
            check("file links: quoted, with spaces", named("open \"My Notes/a.md\" now").first == "My Notes/a.md")
            check("file links: quoted, line inside or after", named("'a b.txt:4'").first == "a b.txt:4" && named("`a b.txt`:9").first == "a b.txt:9")
            check("file links: quoted, other characters", named("\"report (1).pdf\"").first == "report (1).pdf")
            check("file links: quoted, words inside still count", named("\"see a/b.txt:3 now\"") == ["see a/b.txt:3 now", "see", "a/b.txt:3", "now"])
            check("file links: apostrophes aren't quotes", named("it's dogs' a.txt") == ["it", "s", "dogs", "a.txt"])
            check("file links: backslashed", named(#"cat My\ Notes/a.md:7 x"#) == ["cat", "My Notes/a.md:7", "x"])
            check("file links: unquoted spaces stay apart", named("My Notes/a.md") == ["My", "Notes/a.md"])
            let folders = ["/proj/sub", "/pin"]
            check("file links: relative, nearest first", FileLinks.locations(of: "a/b.txt", in: folders, home: "/h") == ["/proj/sub/a/b.txt", "/pin/a/b.txt"])
            check("file links: dots", FileLinks.locations(of: "../c.txt", in: ["/proj/sub"], home: nil) == ["/proj/c.txt"])
            check("file links: home and absolute", FileLinks.locations(of: "~/n.md", in: folders, home: "/h") == ["/h/n.md"]
                  && FileLinks.locations(of: "/etc/hosts", in: folders, home: "/h") == ["/etc/hosts"])
            check("file links: inside a folder", FileLinks.isInside("/a/b/c", "/a") && FileLinks.isInside("/a/b", "/a/b") && FileLinks.isInside("/a", "/")
                  && !FileLinks.isInside("/ab/c", "/a"))
            check("file links: worth a look over ssh", FileLinks.looksLikePath("a/b") && FileLinks.looksLikePath("a.txt")
                  && !FileLinks.looksLikePath("word") && !FileLinks.looksLikePath("/") && !FileLinks.looksLikePath("..") && !FileLinks.looksLikePath("dir/"))
            do {
                // A shell from sudo -i -u reporting its user (Follow This Shell's Folder), and the line that has it do so.
                let (t, _) = make(20, 80)
                feed(t, "\u{1b}]1337;SolanumUser=svc:/home/svc\u{07}")
                check("sudo shell: no user outside ssh", t.remoteUser == nil)
                feed(t, "\u{1b}]1337;SolanumSSH=/tmp/x\u{07}\u{1b}]7;file://host/opt/app\u{07}\u{1b}]1337;SolanumUser=svc:/home/svc\u{07}")
                check("sudo shell: its folder and user", t.remoteCwd == "/opt/app" && t.remoteUser?.name == "svc" && t.remoteUser?.home == "/home/svc")
                feed(t, "\u{1b}]1337;SolanumSSH=\u{07}")
                check("sudo shell: forgotten when ssh ends", t.remoteUser == nil && t.remoteCwd == nil)
                check("sudo shell: commands that switch user", ["sudo -i -u pipelineservice", "sudo -iu svc", "sudo su - svc", "sudo -s",
                    "su - svc", "su", "sudo -u svc bash", "x$ sudo -i"].allSatisfy(TerminalView.switchesUser)
                      && !["sudo ls", "sudo -u svc ls /tmp", "sudo systemctl restart x", "summary", "ls -s", "sudo cat -s x"].contains(where: TerminalView.switchesUser))
                let follow = TerminalView.followCommand(promptWidth: 30, columns: 80)
                check("sudo shell: erases the lines it took", follow.hasSuffix("printf '\\033[\((30 + follow.count - 1) / 80 + 1)A\\033[J'"), follow)
                let (p, _) = make(40, 5)
                feed(p, "\u{1b}]1337;SolanumSSH=/tmp/x\u{07}[sudo] password for sjain: ")
                check("sudo shell: not at a password question", !p.atEmptyHostPrompt())
                feed(p, "\r\n[svc@host ~]$ ")
                check("sudo shell: at the new shell's prompt", p.atEmptyHostPrompt())
                feed(p, "ls")
                check("sudo shell: not with something typed", !p.atEmptyHostPrompt())
                check("sudo shell: the follow line", TerminalView.followLine.hasPrefix(" PROMPT_COMMAND=")
                      && TerminalView.followLine.contains("SolanumUser=%s:%s") && TerminalView.followLine.contains("${PROMPT_COMMAND:+;$PROMPT_COMMAND}"))
            }
            do {
                // A new terminal on an ssh host shares the open connection (no password again); logs in afresh once it's gone.
                let sock = NSTemporaryDirectory() + "solanum-selftest-sock-\(getpid())"
                FileManager.default.createFile(atPath: sock, contents: Data())
                let r = RemoteSession(controlPath: sock, sshArgs: "lanode11")
                let shared = r.newTerminalCommand(in: "/srv/app") ?? ""
                check("ssh: new terminals share the connection", shared.hasPrefix("SOLANUM_SSH_ARGS='bGFub2RlMTEg' ssh -t -S ")
                      && shared.contains("-o ControlMaster=no solanum-remote") && shared.contains("cd '\\''/srv/app'\\''"), shared)
                try? FileManager.default.removeItem(atPath: sock)
                check("ssh: and log in again once it's gone", r.newTerminalCommand(in: "/srv/app")?.hasPrefix("ssh -t lanode11 ") == true,
                      r.newTerminalCommand(in: "/srv/app") ?? "nil")
            }
            do {
                // Only the selection keeps an alpha: the window's transparency is the Background opacity setting.
                let t = Theme(name: "t", bg: "#11223344", bg2: "#00000080", fg: "#EEEEEE80", selection: "#8ED8FF4D", accent: "#8ED8FF80",
                              ansi: ["#11111180"])
                check("themes: only the selection is see-through", t.background.hexString == "#112233" && t.background2?.hexString == "#000000"
                      && t.foreground.hexString == "#EEEEEE" && t.accent.hexString == "#8ED8FF" && t.ansi[0].hexString == "#111111"
                      && t.selection.hexString == "#8ED8FF4D", t.background.hexString)
            }
            do {
                // The agents pill says what they're doing, not just how many.
                let l: ([AgentStatus]) -> String = AgentsRunning.label
                check("agents pill: what they're doing", l([.working] + Array(repeating: .done, count: 7)) == "1 working · 7 done"
                      && l([.working]) == "1 agent working" && l([.done, .done]) == "2 agents done" && l([.waiting]) == "1 agent asks"
                      && l([.waiting, .waiting, .working]) == "1 working · 2 ask", l([.waiting, .waiting, .working]))
                let h = AgentsRunning.label(_:holds:)
                check("agents pill: stopped but still waiting is working",
                      h([.working, .done, .done, .done], [nil, .command("npm test", since: Date()), .workers(["a"]), nil]) == "3 working · 1 done"
                      && h([.done], [.workers([])]) == "1 agent working",
                      h([.working, .done, .done, .done], [nil, .command("npm test", since: Date()), .workers(["a"]), nil]))
                // The edge strip's dots: in tab order, a project's (or group's) together where its first tab is, whichever
                // tab you're on.
                check("edge strip: tab order, groups together", AgentsRunning.tabOrder(["p", nil, "p", "g", nil, "g"]) == [0, 2, 1, 3, 5, 4]
                      && AgentsRunning.tabOrder([nil, "p", nil]) == [0, 1, 2], "\(AgentsRunning.tabOrder(["p", nil, "p", "g", nil, "g"]))")
            }
            do {
                // A prompt sent before Solanum was watching (after a restart) is measured with git from the commit checked
                // out when it was sent: what's committed since and what's uncommitted, however it was changed.
                var scan = PromptChanges.Scan()
                PromptChanges.scan(Data(#"{"type":"user","promptId":"p1","timestamp":"2026-12-14T18:45:57.000Z","message":{"content":"[From the Lead] go"}}"#.utf8 + [10]), into: &scan)
                check("prompt changes: a prompt's time from the transcript", scan.latest?.time == Date(timeIntervalSince1970: 1_797_273_957), "\(String(describing: scan.latest?.time))")
                let dir = NSTemporaryDirectory() + "solanum-history-" + UUID().uuidString
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(atPath: dir) }
                let me = ["-c", "user.name=t", "-c", "user.email=t@t"]
                let old = ["GIT_AUTHOR_DATE": "1700000000 +0000", "GIT_COMMITTER_DATE": "1700000000 +0000"]
                _ = LocalGit.runNow(dir, ["init", "-q"])
                try? "one\ntwo\nthree\n".write(toFile: dir + "/x.txt", atomically: true, encoding: .utf8)
                _ = LocalGit.runNow(dir, ["add", "-A"])
                _ = LocalGit.runNow(dir, me + ["commit", "-qm", "base"], env: old)
                try? "1\n2\n".write(toFile: dir + "/y.txt", atomically: true, encoding: .utf8)
                _ = LocalGit.runNow(dir, ["add", "-A"])
                _ = LocalGit.runNow(dir, me + ["commit", "-qm", "after"])
                try? "one\n".write(toFile: dir + "/x.txt", atomically: true, encoding: .utf8)
                let from = PromptChangesTracker.snapshot(dir, before: Date(timeIntervalSince1970: 1_700_000_100), else: nil)
                let files = from.flatMap { f in PromptChangesTracker.snapshot(dir).flatMap { PromptChangesTracker.changes(dir, f, $0) } } ?? []
                check("prompt changes: from the commit checked out when it was sent", files.map { "\($0.path) +\($0.added) -\($0.removed)" }.sorted() == ["x.txt +0 -2", "y.txt +2 -0"],
                      "\(files)")
                check("prompt changes: none before the first commit, unless a base is given",
                      PromptChangesTracker.snapshot(dir, before: Date(timeIntervalSince1970: 1_000_000_000), else: nil) == nil)
            }
            do {
                // Background tasks: the command in Claude Code's wrapper shell, quoting and all; other processes aren't.
                let wrapper = #"source /Users/me/.claude/shell-snapshots/snapshot-bash-1-x.sh 2>/dev/null || true && \builtin shopt -u extglob 2>/dev/null || true && eval 'ps -o command= -p $$ | tr '"'"'&'"'"' '"'"'\n'"'"' | grep -n "eval"' < /dev/null && pwd -P >| /tmp/claude-22db-cwd"#
                let cmd = AgentTasks.command(fromWrapper: ["/bin/bash", "-c", wrapper])
                check("agent tasks: the command in the wrapper", cmd == #"ps -o command= -p $$ | tr '&' '\n' | grep -n "eval""#, cmd ?? "nil")
                check("agent tasks: not an MCP server or other child", AgentTasks.command(fromWrapper: ["node", "/x/dist/index.js"]) == nil
                      && AgentTasks.command(fromWrapper: ["/bin/bash", "-c", "eval 'ls'"]) == nil)
                check("agent tasks: shown on one line", AgentTask(pid: 1, command: "cat <<EOF\n  a  b\nEOF", started: Date()).shown == "cat <<EOF")
                check("agent tasks: a word's pieces joined", AgentTasks.shellWord(#"'a b'"c\"d"e\ f g"#) == #"a bc"de f"#)
            }
            do {
                // Cursor rects that never overlap (where they did, the pointer flickered between a hand and an arrow).
                let r = NSRect(x: 0, y: 0, width: 100, height: 30)
                // A view's tracking stays on it, though nothing clips it (its visible rect is then its whole superview).
                let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)), bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 400, height: 20))
                root.addSubview(bar)
                bar.updateTrackingAreas()
                bar.updateTrackingAreas()
                let areas = bar.trackingAreas.filter { $0.owner === bar }
                check("cursor: the bottom bar is asked for the pointer, over itself only",
                      areas.count == 1 && areas[0].rect == bar.bounds && areas[0].options.contains(.cursorUpdate) && !areas[0].options.contains(.inVisibleRect), "\(areas)")
                let icons = [NSRect(x: 10, y: 0, width: 22, height: 15), NSRect(x: 34, y: 0, width: 22, height: 15), .zero]
                check("bottom bar: no gap between two icons, none far from them",
                      StatusBarView.nearest(33, in: icons) != nil && StatusBarView.nearest(32.5, in: icons) == 0 && StatusBarView.nearest(33.5, in: icons) == 1
                          && StatusBarView.nearest(3, in: icons) == 0 && StatusBarView.nearest(70, in: icons) == nil && StatusBarView.nearest(5, in: []) == nil)
                var spots = CursorSpots()
                let first = spots.changed([r], in: bar), again = spots.changed([r], in: bar), other = spots.changed([], in: bar)
                bar.setFrameOrigin(NSPoint(x: 0, y: 40))
                check("cursor rects: worked out again only when they change or move", first && !again && other && spots.changed([], in: bar) && !spots.changed([], in: bar))
                check("cursor rects: a spot over all of it leaves nothing", PageCanvas.subtract([r], from: r).isEmpty)
                let cut = NSRect(x: 20, y: 5, width: 30, height: 10)
                let pieces = PageCanvas.subtract([cut], from: r)
                let area = pieces.reduce(0) { $0 + $1.width * $1.height }
                let overlaps = pieces.enumerated().contains { i, a in pieces.dropFirst(i + 1).contains { !a.intersection($0).isEmpty } || !a.intersection(cut).isEmpty }
                check("cursor rects: the rest, around a spot, in pieces that don't overlap", area == 3000 - 300 && !overlaps, "\(pieces)")
            }
            do {
                // Files changed this prompt: a branch switched since the snapshot isn't taken for the agent's changes; its
                // commits are.
                let fm = FileManager.default
                let repo = NSTemporaryDirectory() + "solanum-selftest-repo-\(getpid())"
                try? fm.removeItem(atPath: repo)
                try? fm.createDirectory(atPath: repo, withIntermediateDirectories: true)
                defer { try? fm.removeItem(atPath: repo) }
                func git(_ a: String...) { _ = LocalGit.runNow(repo, ["-c", "user.name=t", "-c", "user.email=t@t"] + a) }
                func write(_ f: String, _ s: String) { try? s.write(toFile: repo + "/" + f, atomically: true, encoding: .utf8) }
                func paths(_ a: PromptChangesTracker.Snapshot?, _ b: PromptChangesTracker.Snapshot?) -> [String] {
                    guard let a, let b else { return ["nil"] }
                    return (PromptChangesTracker.changes(repo, a, b) ?? []).map(\.path).sorted()
                }
                git("init", "-q", "-b", "main")
                write("a.txt", "1\n2\n"); write("b.txt", "x\n"); git("add", "-A"); git("commit", "-qm", "one")
                git("checkout", "-qb", "other"); write("a.txt", "1\n2\n3\n"); write("c.txt", "c\n"); git("add", "-A"); git("commit", "-qm", "two")
                git("checkout", "-q", "main")
                write("b.txt", "x\ny\n"); write("u.txt", "u\n")
                // Commits a second older than the prompt, as another branch's would be.
                Thread.sleep(forTimeInterval: 1.1)
                let snap = PromptChangesTracker.snapshot(repo)
                git("checkout", "-q", "other")
                check("prompt changes: a branch switch isn't a change", paths(snap, PromptChangesTracker.snapshot(repo)) == [], paths(snap, PromptChangesTracker.snapshot(repo)).joined(separator: ","))
                write("a.txt", "1\n2\n3\n4\n")
                check("prompt changes: an edit after it is", paths(snap, PromptChangesTracker.snapshot(repo)) == ["a.txt"], paths(snap, PromptChangesTracker.snapshot(repo)).joined(separator: ","))
                let snap2 = PromptChangesTracker.snapshot(repo)
                write("d.txt", "d\n"); git("add", "d.txt"); git("commit", "-qm", "three")
                check("prompt changes: a commit made is a change", paths(snap2, PromptChangesTracker.snapshot(repo)) == ["d.txt"], paths(snap2, PromptChangesTracker.snapshot(repo)).joined(separator: ","))
            }
            do {
                // Worktrees, against a real repository: one added beside it, a commit and a change made there.
                let fm = FileManager.default
                let base = NSTemporaryDirectory() + "solanum-selftest-wt-\(getpid())"
                try? fm.removeItem(atPath: base)
                try? fm.createDirectory(atPath: base + "/app", withIntermediateDirectories: true)
                defer { try? fm.removeItem(atPath: base) }
                // Real paths: /var is a link to /private/var, and git reports the resolved one.
                let repo = (realpath(base + "/app", nil).map { p in defer { free(p) }; return String(cString: p) }) ?? base + "/app"
                func sh(_ dir: String, _ script: String) -> (Int32, Data, String) {
                    let p = Process(), out = Pipe(), err = Pipe()
                    p.executableURL = URL(fileURLWithPath: "/bin/sh")
                    p.arguments = ["-c", "cd \(shellQuote(dir)) || exit 1\nexport GIT_OPTIONAL_LOCKS=0 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t\n" + script]
                    p.standardOutput = out
                    p.standardError = err
                    try? p.run()
                    let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    return (p.terminationStatus, o, String(decoding: e, as: UTF8.self))
                }
                _ = sh(repo, "git init -q -b main && echo a > a.txt && git add -A && git commit -qm one")
                let one = GitWorktree.parse(sh(repo, GitWorktree.script).1)
                check("worktrees (git): just the repository", one.count == 1 && one[0].isMain && one[0].branch == "main" && one[0].changes == nil, String(describing: one))
                let wtPath = GitWorktree.suggestedPath(repository: repo, branch: "solanum/fix")
                let added = sh(repo, GitWorktree.addScript(path: wtPath, branch: "solanum/fix"))
                _ = sh(wtPath, "echo b > b.txt && git add -A && git commit -qm two && echo c > c.txt")
                _ = sh(repo, "echo d >> a.txt")
                let two = GitWorktree.parse(sh(repo, GitWorktree.script).1)
                check("worktrees (git): one added beside it", added.0 == 0 && two.map(\.path) == [repo, wtPath] && two[1].branch == "solanum/fix"
                      && two[1].ahead == 1 && two[1].behind == 0 && two[1].changes == 1 && two[0].changes == 1 && two[1].lastCommitTime != nil,
                      "\(added.2) \(two)")
                let fromInside = GitWorktree.parse(sh(wtPath, GitWorktree.script).1)
                check("worktrees (git): read from inside one", fromInside.map(\.path) == [repo, wtPath] && fromInside[0].isMain, String(describing: fromInside))
                check("worktrees (git): the sidebar watches where git keeps a worktree", FileSidebarView.gitDirs(outside: wtPath) == [repo + "/.git"]
                      && FileSidebarView.gitDirs(outside: repo).isEmpty && FileSidebarView.gitDirs(outside: base).isEmpty,
                      "\(FileSidebarView.gitDirs(outside: wtPath))")
                let refused = sh(repo, GitWorktree.removeScript(path: wtPath, force: false))
                check("worktrees (git): one with changes isn't removed unforced", refused.0 != 0 && GitWorktree.needsForce(refused.2) && fm.fileExists(atPath: wtPath), refused.2)
                let forced = sh(repo, GitWorktree.removeScript(path: wtPath, force: true))
                let after = GitWorktree.parse(sh(repo, GitWorktree.script).1)
                check("worktrees (git): removed, its branch kept", forced.0 == 0 && after.count == 1 && !fm.fileExists(atPath: wtPath)
                      && sh(repo, "git show-ref -q --verify refs/heads/solanum/fix").0 == 0, forced.2)
                // Repositories inside a folder: found a few folders down; not in node_modules, hidden folders, deeper, or
                // (from a home folder) the folders macOS guards.
                let top = (realpath(base, nil).map { p in defer { free(p) }; return String(cString: p) } ?? base) + "/projects"
                for d in ["one", "group/two", "a/b/three", "node_modules/pkg", ".hidden/r", "a/b/c/deep", "Documents/kept-out"] {
                    try? fm.createDirectory(atPath: top + "/" + d, withIntermediateDirectories: true)
                    _ = sh(top + "/" + d, "git init -q -b main && echo x > f && git add -A && git commit -qm init")
                }
                _ = sh(top + "/one", "echo y >> f")
                let scan = GitRepoScan.parse(sh(top, GitRepoScan.script(root: top, home: top)).1, root: top)
                check("repositories inside: found, a few folders down", scan.map { $0.relativePath(from: top) } == ["a/b/three", "group/two", "one"]
                      && scan.first { $0.name == "one" }?.changes == 1 && scan.allSatisfy { $0.branch == "main" && $0.ahead == nil }
                      && GitRepoScan.inside(top + "/a", scan) == 1 && GitRepoScan.inside(top + "/one", scan) == 0,
                      scan.map { "\($0.relativePath(from: top)) \($0.branch) \($0.changes ?? -1)" }.joined(separator: ", "))
                let fromHere = GitRepoScan.parse(sh(top, GitRepoScan.script(root: top, home: nil)).1, root: top)
                check("repositories inside: a guarded folder is looked in when not scanning home", fromHere.contains { $0.name == "kept-out" })
            }
            do {
                // The Git Graph's filters, as git log arguments, and the commits as laid out.
                var f = GraphFilter()
                check("graph filter: all branches", f.script().contains("git log --all --parents") && !f.script().contains("--grep"))
                f.text = "fix"; f.user = "Ben Guo"; f.days = 7; f.path = "Sources/a b.swift"; f.branch = "origin/main"
                let sc = f.script()
                check("graph filter: everything", sc.contains("git log 'origin/main' --parents") && sc.contains("--author='^Ben Guo <'")
                      && sc.contains("--since='7 days ago'") && sc.contains("--grep='fix' -E -i") && sc.contains("-- 'Sources/a b.swift'\n") && sc.hasSuffix("git log 'origin/main' --topo-order -n 50000 --format='%H %P'"), sc)
                f = GraphFilter(); f.text = "f607a7e"; f.regex = true; f.matchCase = true
                check("graph filter: a hash too", f.script().contains("--grep='f607a7e' -E\n") && f.script().contains("rev-parse -q --verify 'f607a7e^{commit}'"))
                let c = { (h: String, p: [String], t: Double) in GraphCommit(hash: h, parents: p, author: "a", date: Date(timeIntervalSince1970: t), subject: h, refs: []) }
                let arranged = f.arrange([c("b", ["a"], 2), c("c", ["b"], 3), c("b", ["a"], 2)])
                check("graph filter: a search shows a list", arranged.map(\.hash) == ["c", "b"] && arranged[0].parents == ["b"] && arranged[1].parents.isEmpty)
                // Shown: d, b. Hidden: c (d's parent) and a. d connects to b through c; b's parent a isn't shown.
                let topo: [(String, [String])] = [("d", ["c"]), ("c", ["b", "x"]), ("x", ["a"]), ("b", ["a"]), ("a", [])]
                let linked = f.arrange([c("d", ["c"], 4), c("b", ["a"], 2)], topology: topo)
                check("graph filter: a search connects through hidden commits", linked.map(\.parents) == [["b"], []], "\(linked.map(\.parents))")
                let split = GraphFilter.split(Data("h\nrec\u{1e}\u{1d}d c\nc b x\n".utf8))
                check("graph filter: shape read after the commits", split.topology?.map(\.0) == ["d", "c"] && String(decoding: split.log, as: UTF8.self) == "h\nrec\u{1e}")
                check("graph refs", GraphRefs.parse(Data("main\n\u{1e}refs/heads/main\nrefs/remotes/origin/HEAD\nrefs/remotes/origin/main\nrefs/tags/v1\n".utf8)).remotes == ["origin/main"])
            }
            do {
                // Logs: a logback file written with %highlight / %cyan, its config imported, and the built-in coloring.
                let esc = "\u{1B}"
                let line = "2026-07-21 18:09:05.778 [main] \(esc)[34mINFO \(esc)[0;39m \(esc)[36mVipsLogger\(esc)[0;39m - \(esc)[32mVipsLogger initialized: D:\\x\\y.log\(esc)[0m"
                let st = ANSIText.strip(line)
                check("logs: escapes taken out", st.visible == "2026-07-21 18:09:05.778 [main] INFO  VipsLogger - VipsLogger initialized: D:\\x\\y.log", st.visible)
                check("logs: their colors kept", st.colors.map(\.color) == [.palette(4), .palette(6), .palette(2)]
                      && (line as NSString).substring(with: st.colors[0].range) == "INFO ")
                let ns = line as NSString
                let open = ns.range(of: "\(esc)[34m").location
                check("logs: an escape found from inside it", ANSIText.escapeStart(ns, open + 3) == open && ANSIText.escapeStart(ns, open + 4) == open
                      && ANSIText.escapeStart(ns, open + 5) == nil && ANSIText.escapeStart(ns, 0) == nil
                      && ANSIText.escapeRange(ns, around: open + 2) == NSRange(location: open, length: 5))
                check("logs: copying leaves escapes out", ANSIText.removing("a\(esc)[1;31mb\(esc)[0mc") == "abc")
                let xml = """
                <configuration>
                  <appender name="CONSOLE" class="ch.qos.logback.core.ConsoleAppender"><encoder>
                    <!-- <pattern>%msg</pattern> -->
                    <pattern>%d{yyyy-MM-dd HH:mm:ss.SSS} [%thread] %highlight(%-5level) %cyan(%logger{0}) - %msg%n</pattern>
                  </encoder></appender>
                  <appender name="FILE"><file>{PATH_TO_LOGS}/service-output.log</file><encoder>
                    <pattern>%d{yyyy-MM-dd HH:mm:ss.SSS} [%thread] %highlight(%-5level) %cyan(%logger{0}) - %msg%n</pattern></encoder>
                    <rollingPolicy><fileNamePattern>{PATH_TO_LOGS}/service-output-%d{yyyy-MM-dd}.%i.log</fileNamePattern></rollingPolicy>
                  </appender>
                  <appender name="ERROR_FILE"><file>{PATH_TO_LOGS}/nativelogs/service-error.log</file>
                    <encoder><pattern>%d{yyyy-MM-dd HH:mm:ss.SSS} [%thread] %-5level %logger{0} - %msg%n</pattern></encoder>
                  </appender>
                </configuration>
                """
                let j = try? LogFormats.convert(xml, name: "logback.xml", folder: "PathoDaemon")
                check("logs: logback config imported", j?["name"] as? String == "PathoDaemon" && (j?["patterns"] as? [String])?.count == 1
                      && j?["files"] as? [String] == ["service-output.log", "service-output-*.*.log", "service-error.log"], "\(j ?? [:])")
                if let j, let f = try? LogFormat(json: j) {
                    let p = f.paint(line, carried: nil)
                    let painted = { (p: LogLinePaint, text: String) in p.paints.filter { (line as NSString).substring(with: $0.range) == text }.map(\.color) }
                    check("logs: the layout's fields", p.isHeader && p.level == .info && painted(p, "2026-07-21 18:09:05.778") == [.dim]
                          && painted(p, "main") == [.dim] && painted(p, "D:\\x\\y.log") == [.palette(4)], "\(p)")
                    let err = f.paint("2026-07-21 18:09:06.000 [pool-1] ERROR Main - boom java.io.IOException: disk 'D' full at 99%", carried: nil)
                    check("logs: an error line", err.level == .error && err.wash == .palette(1) && err.paints.contains { $0.color == .palette(1) && $0.bold })
                    let frame = f.paint("\tat com.x.Y.z(Y.java:12)", carried: .error)
                    check("logs: its stack trace goes with it", frame.continues && frame.wash == .palette(1) && !frame.isHeader)
                    check("logs: caused by", f.paint("Caused by: java.lang.IllegalStateException: x", carried: .warn).wash == .palette(3))
                    check("logs: a plain line after doesn't", f.paint("plain words", carried: .error).wash == nil)
                    check("logs: the format chosen by its lines", LogFormats.choose(for: "issue.log", sample: [line, line, ""], among: [f]).name == "PathoDaemon"
                          && LogFormats.choose(for: "other.log", sample: ["hello", "world"], among: [f]).name == LogFormat.builtIn.name)
                    check("logs: and by its file names", f.matches(fileName: "service-output-2026-07-21.0.log") && !f.matches(fileName: "issue.log"))
                } else {
                    check("logs: imported format reads", false)
                }
                let generic = LogFormat.builtIn.paint("2026-07-21T18:09:05.120Z [worker-3] WARN  com.acme.Sync - retrying in 500ms (attempt 2)", carried: nil)
                check("logs: built-in time, thread, level", generic.isHeader && generic.level == .warn && generic.wash == .palette(3)
                      && generic.paints.contains { $0.color == .palette(6) } && generic.paints.filter { $0.color == .palette(5) }.count == 2, "\(generic)")
                check("logs: built-in bracketed and level=", LogFormat.builtIn.paint("[error] x", carried: nil).level == .error
                      && LogFormat.builtIn.paint("ts=1 level=debug msg=hi", carried: nil).level == .debug
                      && LogFormat.builtIn.paint("an error occurred", carried: nil).level == nil)
                let py = LogLayout.regex(fromPattern: "%(asctime)s - %(name)s - %(levelname)s - %(message)s")
                check("logs: Python layouts", py.flatMap { try? NSRegularExpression(pattern: $0) }?.firstMatch(in: "2026-07-21 18:09:05,123 - app.db - WARNING - slow", range: NSRange(location: 0, length: 49)) != nil)
                check("logs: date patterns", LogLayout.dateRegex("dd/MMM/yyyy:HH:mm:ss Z") == #"\d{2}/[A-Za-z]{3}/\d{4}:\d{2}:\d{2}:\d{2}\s+(?:Z|[A-Z]{2,5}|[+-]\d{2}:?\d{2})"#)
                check("logs: globs", LogFormats.glob("app-*.log", "APP-1.log") && LogFormats.glob("a?c", "abc") && !LogFormats.glob("*.log", "a.txt"))
                check("logs: color names", LogColor(name: "bright-red") == .palette(9) && LogColor(name: "#ff8800") == .rgb(255, 136, 0) && LogColor(name: "nope") == nil)
                let rules = try? LogFormat(json: ["name": "R", "rules": [["match": "heartbeat", "color": "dim", "line": true], ["match": "slide (\\d+)", "color": "yellow", "bold": true]]])
                let ruled = rules?.paint("INFO heartbeat for slide 42", carried: nil)
                check("logs: rules files", ruled?.wash == .dim && ruled?.paints.last == LogPaint(range: NSRange(location: 25, length: 2), color: .palette(3), bold: true))
                check("logs: bad rules say why", (try? LogFormat(json: ["rules": [["match": "x", "color": "nope"]]])) == nil
                      && (try? LogFormats.convert("<configuration/>", name: "logback.xml", folder: "x")) == nil)
                check("logs: styles in words", LogStyle(text: "bright-red bold tint") == LogStyle(color: .palette(9), bold: true, tint: true)
                      && LogStyle(text: "dim fade")?.text == "dim fade" && LogStyle(text: "#00FF00")?.text == "#00FF00" && LogStyle(text: "loud") == nil)
                if let j, let base = try? LogFormat(json: j),
                   let all = try? LogFormat(json: ["colors": ["time": "yellow", "logger": "red"], "rules": [["text": "[OK]", "style": "green bold"]]], colorsOnly: true),
                   let mine = try? LogFormat(json: ["colors": ["logger": "magenta bold"], "rules": [["text": "Main", "style": "bright-blue tint"], ["text": "noise", "style": "fade"]]]) {
                    var f = base
                    f.styles = mine.styles
                    f.rules = mine.rules
                    f = f.merged(over: all)
                    check("logs: a format's colors over all logs'", f.style(.logger).style.color == .palette(5) && f.style(.time).style.color == .palette(3)
                          && f.style(.thread).chosen == false && f.markerStyle("[OK]")?.bold == true)
                    let p = f.paint(line, carried: nil)
                    let logger = (line as NSString).range(of: "VipsLogger")
                    // Chosen colors go over the file's own (cyan), which go over the defaults.
                    check("logs: chosen colors win over the file's", p.paints.last { NSIntersectionRange($0.range, logger).length > 0 }?.color == .palette(5))
                    let ok = f.paint("2026-07-21 18:11:08.525 [main] INFO  StartupHealthCheck - StartupHealthCheck: [OK]   PLM Auth", carried: nil)
                    check("logs: a marker", ok.paints.last == LogPaint(range: NSRange(location: 78, length: 4), color: .palette(2), bold: true), "\(ok.paints.last.map { "\($0)" } ?? "")")
                    let main = f.paint("2026-07-21 18:09:06.733 [main] INFO  Main - Loaded MainWindow", carried: nil)
                    check("logs: a marker is a whole word, and tints", main.wash == .palette(12) && main.paints.filter { $0.color == .palette(12) }.count == 1)
                    let faded = f.paint("2026-07-21 18:09:06.733 [main] ERROR Main - noise", carried: nil)
                    check("logs: fading a line", faded.paints == [LogPaint(range: NSRange(location: 0, length: 49), color: .faint)] && faded.wash == nil)
                    var spans: [(String, LogStyleKey)] = []
                    let msg = "GET https://x.io/a?b=1, file C:\\data\\a.svs and /var/log/x.log took 4812ms at 10.0.0.1:8080 id 9f3c2a1e-7b44-4c1a-9d2e-0a1b2c3d4e5f 'ai_retry' \"q\" ok=true v1.2.3 pool-2-thread-1 java.io.IOException 3rd"
                    let mu = Array(msg.utf16)
                    LogMessageScanner.scan(mu, in: NSRange(location: 0, length: mu.count)) { r, k in spans.append(((msg as NSString).substring(with: r), k)) }
                    check("logs: message parts", spans.map(\.0) == ["https://x.io/a?b=1", "C:\\data\\a.svs", "/var/log/x.log", "4812ms", "10.0.0.1:8080",
                                                                    "9f3c2a1e-7b44-4c1a-9d2e-0a1b2c3d4e5f", "'ai_retry'", "\"q\"", "true", "java.io.IOException"]
                          && spans.map(\.1) == [.url, .path, .path, .number, .number, .number, .string, .string, .literal, .exception], "\(spans)")
                }
                check("logs: log files", SyntaxLanguage(path: "/a/issue.log") == .log && SyntaxLanguage(path: "/a/app.log.1") == .log && SyntaxLanguage(path: "/a/b.txt") == nil)
            }
            do {
                // A question near the top of a tall screen counts, as it does at the bottom; old menus further up don't.
                let (t, _) = make(40, 50)
                feed(t, "Trust this folder?\r\n❯ 1. Yes\r\n  2. No\r\n\r\nEnter to confirm · Esc to cancel\r\n")
                check("agent status: question at the top of a tall screen", t.agentScreenStatus() == .waiting)
                feed(t, String(repeating: "line\r\n", count: 30))
                check("agent status: an old question far above isn't live", t.agentScreenStatus() == .done)
            }
            do {
                // Claude Code's busy line, however long its turn has run: hours in, its timer has a third part.
                let rule = String(repeating: "─", count: 30)
                func status(_ line: String) -> AgentStatus {
                    let (t, _) = make(80, 12)
                    feed(t, "\(line)\r\n\r\n\(rule)\r\n❯\r\n\(rule)\r\n  auto mode on · 1 shell · esc to interrupt")
                    return t.agentScreenStatus()
                }
                let timers = ["43s", "59m 12s", "1h 0m 5s", "2h 24m 53s", "1d 2h 3m 4s"]
                let said = timers.map { status("· Hashing… (\($0) · ↓ 84.6k tokens)") }
                check("agent status: Claude Code working, for seconds or hours", said.allSatisfy { $0 == .working }, "\(said)")
                check("agent status: Claude Code's finished line isn't work", status("✻ Cooked for 2h 24m 53s") == .done)
            }
            do {
                // Antigravity's screens: working (a braille spinner, "esc to cancel" at its foot), idle, and a menu.
                let rule = String(repeating: "─", count: 30)
                let (w, _) = make(60, 12)
                feed(w, "> write a story\r\n⣟  Constraint check indicates a strict... 1s\r\n\(rule)\r\n>\r\n\(rule)\r\nesc to cancel        auto · Gemini · medium")
                check("agent status: Antigravity working", w.agentScreenStatus() == .working)
                let (d, _) = make(60, 12)
                feed(d, "  had simply found a better view.\r\n\(rule)\r\n>\r\n\(rule)\r\n? for shortcuts        auto · Gemini · medium")
                check("agent status: Antigravity idle", d.agentScreenStatus() == .done)
                let (m, _) = make(60, 12)
                feed(m, "Do you trust the contents of this project?\r\n\r\n> Yes, I trust this folder\r\n  No, exit\r\n\r\n  ↑/↓ Navigate · enter Confirm")
                check("agent status: Antigravity asking", m.agentScreenStatus() == .waiting)
                let (n, _) = make(60, 12)
                feed(n, "❯ 1. read the file\r\n  2. fix the bug\r\n  3. run the tests\r\n\(rule)\r\n? for shortcuts")
                check("agent status: a numbered list in the box isn't a question", n.agentScreenStatus() == .done)
            }
            check("files: a change on disk changes the signature, even at the same size", {
                let f = NSTemporaryDirectory() + "solanum-sig-\(UUID().uuidString).txt"
                defer { try? FileManager.default.removeItem(atPath: f) }
                try? "alpha\n".write(toFile: f, atomically: false, encoding: .utf8)
                let before = LocalFileSystem.signature(f)
                usleep(2000)
                try? "ALPHA\n".write(toFile: f, atomically: false, encoding: .utf8)
                return before != nil && LocalFileSystem.signature(f) != before && LocalFileSystem.signature(f + ".gone") == nil
            }())
            do {
                // The ssh watch, run here with sh: not up at first (no connection yet), it keeps trying, and once it
                // can run it reports the file and then a change to it.
                let f = NSTemporaryDirectory() + "solanum-watch-\(UUID().uuidString).txt"
                defer { try? FileManager.default.removeItem(atPath: f) }
                try? "one\n".write(toFile: f, atomically: false, encoding: .utf8)
                var up = false
                let watch = RemoteFileWatch { script in
                    guard up else { return nil }
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/bin/sh")
                    p.arguments = ["-c", script]
                    return p
                }
                var seen: [String?] = []
                func spin(_ limit: TimeInterval, until cond: () -> Bool) {
                    let end = Date(timeIntervalSinceNow: limit)
                    while !cond(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
                }
                let token = watch.watch(f) { seen.append($0) }
                spin(5) { watch.live == false }
                check("ssh watch: says it isn't updating while it can't run", watch.live == false && seen.isEmpty)
                up = true
                spin(6) { watch.live == true && !seen.isEmpty }
                check("ssh watch: starts once it can, and reports the file", watch.live == true && seen.count == 1 && seen[0] != nil)
                try? "one\ntwo\n".write(toFile: f, atomically: false, encoding: .utf8)
                spin(4) { seen.count >= 2 }
                check("ssh watch: reports a change within a couple of seconds", seen.count == 2 && seen[1] != nil && seen[1] != seen[0])
                withExtendedLifetime(token) {}
            }
            do {
                // A read of a growing file stops at the size its signature says (so the next read carries on from
                // there and the watch agrees nothing else changed), here and through the ssh script (run by sh).
                let f = NSTemporaryDirectory() + "solanum-part-\(UUID().uuidString).log"
                defer { try? FileManager.default.removeItem(atPath: f) }
                try? String(repeating: "0123456789\n", count: 100).write(toFile: f, atomically: false, encoding: .utf8)
                let sock = NSTemporaryDirectory() + "solanum-devssh-socket"
                FileManager.default.createFile(atPath: sock, contents: nil)
                for (name, fs) in [("here", LocalFileSystem.shared as FileSystem), ("over ssh", RemoteSession(devLocal: sock, latency: 0))] {
                    // (They may finish in either order.)
                    var whole: FilePart?, rest: FilePart?
                    fs.readPart(f, from: nil, whole: 1 << 20, tail: 1 << 20) { if case .success(let p) = $0 { whole = p } }
                    fs.readPart(f, from: 1000, whole: 0, tail: 1 << 20) { if case .success(let p) = $0 { rest = p } }
                    let end = Date(timeIntervalSinceNow: 5)
                    while whole == nil || rest == nil, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
                    let got = [whole, rest].compactMap { $0 }
                    let sized = got.allSatisfy { p in p.signature?.split(separator: " ").dropLast().last.flatMap { Int($0) } == p.size }
                    check("files: a read's signature has the size it read up to (\(name))", got.count == 2 && sized
                          && whole?.data.count == 1100 && rest?.data.count == 100)
                    // Lines before a byte (a big file's line numbers): 100 lines of 11 bytes, so 45 before byte 500.
                    var counted: [Int?] = []
                    fs.countLines(f, upTo: 500) { counted.append($0) }
                    fs.countLines(f, upTo: 1100) { counted.append($0) }
                    let until = Date(timeIntervalSinceNow: 5)
                    while counted.count < 2, Date() < until { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
                    check("files: lines counted up to a byte (\(name))", Set(counted.compactMap { $0 }) == [45, 100])
                }
            }
            check("ssh: a typed host to connect to", SSHHosts.newTarget("ssh bob@build9") == "bob@build9"
                  && SSHHosts.newTarget("  bob@build9 ") == "bob@build9" && SSHHosts.newTarget("ssh -p 2222 bob@h.example.com") == "-p 2222 bob@h.example.com"
                  && SSHHosts.newTarget("build") == nil && SSHHosts.newTarget("ssh ") == nil && SSHHosts.newTarget("ssh bob@") == nil
                  && SSHHosts.newTarget("ssh -p") == nil && SSHHosts.newTarget("ssh h; rm x") == nil && SSHHosts.newTarget("ssh $(x)@h") == nil)
            check("chats: commands join oldest first", AgentChats.transcript(["$ a\n1", "$ b\n2"]) == "$ a\n1\n\n$ b\n2")
            check("chats: agents found on PATH", InstalledAgents.parse("noise\nsolanum-agent:codex\nsolanum-agent:claude\nsolanum-agent:nonsense\n").map(\.command) == ["claude", "codex"])
            check("chats: every known agent can start", AgentKind.known.allSatisfy { !$0.command.isEmpty } && AgentKind.known.contains(.other("aider")))
            check("agents: continue commands", AgentKind.claude.defaultContinueCommand == "claude -c" && AgentKind.codex.defaultContinueCommand == "codex resume --last"
                  && AgentKind.antigravity.defaultContinueCommand == "agy -c" && AgentKind.other("amp").defaultContinueCommand.isEmpty)
            check("agents: known by their commands", AgentKind.known.allSatisfy { AgentKind.named($0.command) == $0 } && AgentKind.named("zsh") == nil)
            check("agents: continue goes through an alias", AgentKind.claude.throughAlias("claude -c", alias: "c") == "c -c"
                  && AgentKind.claude.throughAlias("claudette -c", alias: "c") == "claudette -c" && AgentKind.codex.throughAlias("codex resume --last", alias: nil) == "codex resume --last")
            check("session: resume Codex by ID through its alias", {
                let id = "01a2855d-4eb3-7633-aab8-2f0688ab40ad"
                let resume = CodexSessions.resuming("codex resume --last", session: id)
                return AgentKind.codex.throughAlias(resume, alias: "cx") == "cx resume \(id)"
                    && CodexSessions.resuming("codex resume --last", session: "invalid;echo") == "codex resume --last"
                    && CodexSessions.resuming("codex --profile work", session: id) == "codex --profile work"
            }())
            check("session: Claude resumes its own chat, not the folder's newest", {
                let id = "95c88082-9cd8-4ae9-bc0a-c8645ac3bb71"
                return ClaudeSessions.resuming("claude -c", session: id, exists: true) == "claude --resume \(id)"
                    && ClaudeSessions.resuming("claude --continue --model opus", session: id, exists: true) == "claude --resume \(id) --model opus"
                    && ClaudeSessions.resuming("claude -c", session: id, exists: false) == "claude"
                    && ClaudeSessions.resuming("claude --model opus", session: id, exists: true) == "claude --model opus"
                    && ClaudeSessions.resuming("claude -c", session: "x; rm -rf ~", exists: true) == "claude -c"
            }())
            check("session: Claude from an older session still continues", {
                let old = try? JSONDecoder().decode(PaneState.self, from: Data(#"{"claude":true}"#.utf8))
                return old?.claude == true && old?.agent == nil
            }())
            check("agents: Antigravity is found by its command", AgentKind.detect(name: "agy", path: "/usr/local/bin/agy", args: []) == .antigravity && AgentKind.named("agy") == .antigravity)
            check("keep awake: durations read short", Config.shortDuration(28800) == "8h" && Config.shortDuration(5400) == "1h 30m"
                  && Config.shortDuration(90) == "1m 30s" && Config.shortDuration(45) == "45s" && Config.shortDuration(3661) == "1h 1m 1s")
            check("keep awake: defaults to 8 hours", Config.defaultKeepAwakeSeconds == 28800)
            check("keep awake: launch is opt-in", !Config().keepAwakeOnLaunch)
            do {
                // A theme's picture, written and read back as Windows writes it.
                let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("solanum-themes-\(UUID().uuidString)")
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: dir); ThemeLibrary.loadCustomThemes(from: Config.shared.themesDir) }
                var t = Theme(name: "Pictured", bg: "#101010", fg: "#EEEEEE", accent: "#AA88FF", ansi: [])
                t.image = ThemeImage(file: "pictured-background.jpg", blur: 12.5, tint: 0.4)
                if let data = try? JSONSerialization.data(withJSONObject: t.json) { try? data.write(to: dir.appendingPathComponent("pictured.json")) }
                ThemeLibrary.loadCustomThemes(from: dir)
                let back = ThemeLibrary.custom.first { $0.name == "Pictured" }?.image
                check("themes: a background picture saved and read back", back == ThemeImage(file: "pictured-background.jpg", blur: 12.5, tint: 0.4)
                      && (t.json["background-image-tint"] as? Double) == 0.4)
            }
            check("keep awake: time left as the status bar shows it", KeepAwake.shortDuration(28800) == "8h" && KeepAwake.shortDuration(28740) == "7h 59m"
                  && KeepAwake.shortDuration(2700) == "45m" && KeepAwake.shortDuration(30) == "30s" && KeepAwake.shortDuration(3601) == "1h 1m")
            do {
                // In the self-test it's only the state: no caffeinate runs.
                KeepAwake.start(seconds: 7200)
                let started = KeepAwake.isOn && (7190...7200).contains(KeepAwake.secondsLeft ?? 0)
                KeepAwake.extend(by: 3600)
                let added = (10790...10800).contains(KeepAwake.secondsLeft ?? 0)
                KeepAwake.extend(by: -3600)
                let taken = (7190...7200).contains(KeepAwake.secondsLeft ?? 0)
                KeepAwake.extend(by: -7200)
                let endedWhenNoneLeft = !KeepAwake.isOn && KeepAwake.secondsLeft == nil
                KeepAwake.start(seconds: 60)
                KeepAwake.stop()
                check("keep awake: starts, an hour more, an hour less, ends when none's left", started && added && taken && endedWhenNoneLeft && !KeepAwake.isOn)
            }
            check("agents: logo loads", AgentLogos.openAI(.white) != nil)
            check("chats: paste waits", !AgentChats.readyForPaste(bracketed: false, status: .done, quietFor: 9)
                  && !AgentChats.readyForPaste(bracketed: true, status: nil, quietFor: 9)
                  && !AgentChats.readyForPaste(bracketed: true, status: .waiting, quietFor: 9)
                  && !AgentChats.readyForPaste(bracketed: true, status: .done, quietFor: 0.1)
                  && AgentChats.readyForPaste(bracketed: true, status: .done, quietFor: 1)
                  && AgentChats.readyForPaste(bracketed: true, status: .working, quietFor: 1))
            check("links: local or not", TerminalView.isLocal(URL(string: "http://localhost:3000")!)
                  && !TerminalView.isLocal(URL(string: "https://github.com")!))
        }
        do {
            // Background commands over ssh wait their turn rather than go past the server's limit.
            let gate = ChannelGate(limit: 2)
            var started: [Int] = []
            for i in 0..<5 { gate.enter { started.append(i) } }
            check("channels: only so many at once", started == [0, 1])
            gate.leave()
            check("channels: the next goes as one ends", started == [0, 1, 2])
            gate.leave(); gate.leave(); gate.leave(); gate.leave()
            check("channels: all get their turn, in order", started == [0, 1, 2, 3, 4])
            gate.enter { started.append(5) }
            check("channels: room again once they've ended", started.last == 5)
            gate.leave()
        }
        do {
            // The host refusing a channel (a MaxSessions lower than ours, or sessions stuck there): fewer at once,
            // and a pause before anything new, instead of a refusal printed in the terminal every few seconds.
            var clock = Date(timeIntervalSince1970: 1000)
            var wakeups: [(TimeInterval, () -> Void)] = []
            let gate = ChannelGate(limit: 4, now: { clock }, later: { wakeups.append(($0, $1)) })
            var started: [Int] = []
            for i in 0..<3 { gate.enter { started.append(i) } }
            gate.refused()
            gate.leave()
            gate.enter { started.append(3) }
            check("channels: a refusal holds new ones", started == [0, 1, 2] && gate.isHeld && gate.limit == 2 && wakeups.count == 1)
            clock += wakeups[0].0
            wakeups[0].1()
            check("channels: then one fewer than were open", started == [0, 1, 2] && !gate.isHeld)
            gate.leave()
            check("channels: the next goes in under the new limit", started == [0, 1, 2, 3])
            gate.refused()
            check("channels: a refusal again waits longer", gate.limit == 1 && wakeups.count == 2 && wakeups[1].0 > wakeups[0].0)
            clock += 61
            gate.opened()
            check("channels: back up one after a quiet minute", gate.limit == 2)
            check("channels: what ssh says on a refusal",
                  ChannelGate.isRefusal(255, "mux_client_request_session: session request failed: Session open refused by peer")
                  && !ChannelGate.isRefusal(1, "Session open refused by peer") && !ChannelGate.isRefusal(255, "Connection closed"))
        }
        do {
            // Commands on an ssh host, found from Enter at its prompt.
            let t = Terminal(cols: 60, rows: 20, scrollbackLimit: 100)
            feed(t, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}ssh box\r\n\u{1b}]133;C\u{07}\u{1b}]1337;SolanumSSH=/tmp/s\u{07}Welcome!\r\n")
            func type(_ text: String) { t.remoteKeyPressed(); feed(t, text) }
            feed(t, "sacaar@box:~$ ")
            type("ls")
            t.remoteEnterPressed()
            feed(t, "\r\nnotes.txt  logs\r\nsacaar@box:~$ ")
            let quiet = t.remoteOutputQuiet()
            let ls = t.blocks.last
            check("host: Enter at its prompt starts a command", ls?.onHost == true && ls?.command == "ls" && ls?.promptLine == 2 && ls?.outputLine == 3)
            check("host: it finishes when the prompt is back", quiet && ls?.state == .finished && ls?.endLine == 3)
            // Enter before the host has echoed what was typed, as over a slow link.
            t.remoteKeyPressed()
            t.remoteEnterPressed()
            feed(t, "pwd\r\n/home/sacaar\r\nsacaar@box:~$ ")
            check("host: what's typed can echo after Enter", t.remoteOutputQuiet() && t.blocks.last?.command == "pwd" && t.blocks.last?.endLine == 5,
                  t.blocks.map { "\($0.command) \($0.promptLine)-\($0.endLine ?? -1)" }.description)
            type("rm -i notes.txt")
            t.remoteEnterPressed()
            feed(t, "\r\nrm: remove regular file 'notes.txt'? ")
            type("y")
            t.remoteEnterPressed()
            feed(t, "\r\n[other@box ~]$ ")
            let rm = t.blocks.last
            check("host: Enter at a question is input, not a command", rm?.command == "rm -i notes.txt" && t.blocks.filter(\.onHost).count == 3)
            check("host: a sudo -i prompt is a prompt too", t.remoteOutputQuiet() && rm?.state == .finished && rm?.endLine == 7)
            type("whoami")
            t.remoteEnterPressed()
            feed(t, "\r\nother\r\n")
            feed(t, "\u{1b}]1337;SolanumSSH=\u{07}")
            check("host: leaving the host finishes the last one", t.blocks.last?.command == "whoami" && t.blocks.last?.state == .finished && t.blocks.last?.endLine == 9)
            check("host: a password isn't a command", HostPrompt.end(of: "sacaar@box's password: ", noted: "sacaar@box's password: ", heads: [], firstCommand: true) == nil
                  && HostPrompt.end(of: "Continue? [y/N] y", noted: "Continue? [y/N] ", heads: [], firstCommand: false) == nil)
            check("host: a prompt pasted into has its shape", HostPrompt.end(of: "pi@raspberrypi:~/app $ make", noted: nil, heads: [], firstCommand: false) == 23
                  && HostPrompt.end(of: "root@box:/# ls", noted: nil, heads: [], firstCommand: false) == 12)
            do {
                // Two lines pasted at the prompt: the host's shell holds both (bracketed paste) until Enter, one command.
                let p = Terminal(cols: 60, rows: 20, scrollbackLimit: 100)
                feed(p, "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}ssh box\r\n\u{1b}]133;C\u{07}\u{1b}]1337;SolanumSSH=/tmp/s\u{07}")
                feed(p, "\u{1b}[?2004hsacaar@box:~$ ")
                p.remoteKeyPressed()
                feed(p, "for n in a b; do echo $n; done\r\necho done")
                p.remoteEnterPressed()
                feed(p, "\r\n\u{1b}[?2004la\r\nb\r\ndone\r\n\u{1b}[?2004hsacaar@box:~$ ")
                let quiet = p.remoteOutputQuiet()
                let b = p.blocks.last
                check("host: lines pasted at its prompt are one command", quiet && b?.onHost == true && b?.command == "for n in a b; do echo $n; done\necho done"
                      && b?.promptLine == 1 && b?.outputLine == 3 && b?.endLine == 5 && b?.state == .finished,
                      p.blocks.map { "\($0.command) \($0.promptLine) \($0.outputLine ?? -1)-\($0.endLine ?? -1)" }.description)
            }
            check("host: an unusual prompt is learned from the first command", HostPrompt.end(of: "box | git log", noted: "box | ", heads: [], firstCommand: true) == 6
                  && HostPrompt.head("box | ") == "box" && HostPrompt.isPrompt("box ~/x | ", heads: ["box"]))
        }
        do {
            // Claude's quotes: a dim ▎ bar, hard-wrapped. Copy joins each paragraph into one line, without the bar.
            let t = Terminal(cols: 40, rows: 12, scrollbackLimit: 100)
            feed(t, "\u{23FA} Here's the note:\r\n\r\n  \u{1b}[2m\u{258E}\u{1b}[0m \u{1b}[3mOne more from the same\r\n"
                 + "  \u{1b}[2m\u{258E}\u{1b}[0m \u{1b}[3mincident: PO-49142 failed.\r\n  \u{258E}\r\n"
                 + "  \u{258E} - first\r\n  \u{258E} - second\r\n\r\nAfter it.\r\n")
            let boxes = t.snapshot().findBoxes(code: [])
            let q = boxes.first { $0.kind == .quote }
            check("quote: found from its bar", boxes.count == 1 && q?.first == 2 && q?.last == 6 && q?.indent == 4, boxes.map { "\($0.kind) \($0.first)-\($0.last)" }.description)
            check("quote: copies as paragraphs", q?.copyText == "One more from the same incident: PO-49142 failed.\n\n- first\n- second", q?.copyText ?? "-")
            check("quote: every letter maps to the copy", q?.offsets[GridPos(line: 3, col: 4)] == 23)
        }
        do {
            let (t, _) = make(20, 8)
            feed(t, "\u{1b}[1;31mred\u{1b}[0m plain\r\n" + String(repeating: "x", count: 25) + "\r\n\u{1b}[48;2;10;20;30mshaded\u{1b}[0m")
            let (u, _) = make(20, 8)
            feed(u, t.restorableText(maxLines: 100))
            let same = (0..<4).allSatisfy { u.screen[$0].text() == t.screen[$0].text() }
            check("session text round-trip", same && u.screen[0].cells[0].flags.contains(.bold) && u.screen[0].cells[0].fg == t.screen[0].cells[0].fg
                  && u.screen[1].wrapped && u.screen[3].cells[0].bg == TermColor.rgb(10, 20, 30),
                  (0..<4).map { u.screen[$0].text() }.joined(separator: "|"))
        }
        do {
            let bash = CommandHistory.parse("ls\n#1700000000\ngit status\n\n  echo hi  \n")
            check("history: bash + timestamps", bash == ["ls", "git status", "echo hi"], "\(bash)")
            let zsh = CommandHistory.parse(": 1700000000:0;make\n: 1700000001:3;for x in a b; do\\\necho $x\\\ndone\n")
            check("history: zsh extended + multi-line", zsh == ["make", "for x in a b; do\necho $x\ndone"], "\(zsh)")
            check("history: newest first, unique", CommandHistory.newestFirst(["a", "b", "a", "c"]) == ["c", "a", "b"])
        }
        return results.finish()
    }
}

/// Development aid: snapshot runs (SOLANUM_SNAPSHOT) are headless, so a test never shows up over someone's work or
/// takes their keyboard. There's no Dock icon or menu bar, the app never activates (nor hands activation to another
/// app), and every window (sheets, panels, tooltips) is fully transparent and click-through while
/// still laying out and drawing as usual: the snapshot is drawn from the views, not read off the screen. Opening a
/// link or file in another app only prints "headless: open <url>".
/// SOLANUM_SNAPSHOT_VISIBLE=1 shows the windows, to watch a run.
enum Headless {
    static let active: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["SOLANUM_SNAPSHOT"] != nil && env["SOLANUM_SNAPSHOT_VISIBLE"] == nil
    }()

    static func install() {
        guard active else { return }
        swap(NSWindow.self, #selector(NSWindow.order(_:relativeTo:)), #selector(NSWindow.headlessOrder(_:relativeTo:)))
        swap(NSWindow.self, #selector(setter: NSWindow.alphaValue), #selector(NSWindow.headlessSetAlphaValue(_:)))
        swap(NSApplication.self, #selector(NSApplication.activate(ignoringOtherApps:)), #selector(NSApplication.headlessActivate(ignoringOtherApps:)))
        swap(NSApplication.self, #selector(NSApplication.activate as (NSApplication) -> () -> Void),
             #selector(NSApplication.headlessActivate as (NSApplication) -> () -> Void))
        swap(NSRunningApplication.self, #selector(NSRunningApplication.activate(options:)), #selector(NSRunningApplication.headlessActivate(options:)))
        swap(NSWorkspace.self, #selector(NSWorkspace.open(_:)), #selector(NSWorkspace.headlessOpen(_:)))
    }

    private static func swap(_ cls: AnyClass, _ a: Selector, _ b: Selector) {
        guard let m = class_getInstanceMethod(cls, a), let n = class_getInstanceMethod(cls, b) else { return }
        method_exchangeImplementations(m, n)
    }
}

// Swapped in by Headless.install, so each calls the original under its own name.
extension NSWindow {
    @objc fileprivate func headlessOrder(_ place: NSWindow.OrderingMode, relativeTo other: Int) {
        if place != .out { alphaValue = 0; hasShadow = false; ignoresMouseEvents = true }
        headlessOrder(place, relativeTo: other)
    }

    @objc fileprivate func headlessSetAlphaValue(_ value: CGFloat) { headlessSetAlphaValue(0) }
}

extension NSApplication {
    @objc fileprivate func headlessActivate(ignoringOtherApps flag: Bool) {}
    @objc fileprivate func headlessActivate() {}
}

extension NSRunningApplication {
    @objc fileprivate func headlessActivate(options: NSApplication.ActivationOptions) -> Bool { false }
}

extension NSWorkspace {
    @objc fileprivate func headlessOpen(_ url: URL) -> Bool {
        FileHandle.standardError.write("headless: open \(url.absoluteString)\n".data(using: .utf8)!)
        return true
    }
}

/// Development aid: SOLANUM_DEBUG_CURSOR=1 logs every pointer shape set or pushed, to stderr, with the frames of
/// Solanum's own code that asked for it (none: AppKit or WebKit did, on their own), to find what fights a view's
/// pointer. Off unless that's set.
enum CursorDebug {
    static let active = ProcessInfo.processInfo.environment["SOLANUM_DEBUG_CURSOR"] == "1"

    static func install() {
        guard active else { return }
        FileHandle.standardError.write("cursor: logging every pointer shape set\n".data(using: .utf8)!)
        for (a, b) in [(#selector(NSCursor.set), #selector(NSCursor.debugSet)), (#selector(NSCursor.push), #selector(NSCursor.debugPush))] {
            guard let m = class_getInstanceMethod(NSCursor.self, a), let n = class_getInstanceMethod(NSCursor.self, b) else { continue }
            method_exchangeImplementations(m, n)
        }
    }

    static func log(_ verb: String, _ c: NSCursor) {
        let name: String
        switch c {
        case NSCursor.arrow: name = "arrow"
        case NSCursor.iBeam: name = "iBeam"
        case NSCursor.pointingHand: name = "pointingHand"
        case NSCursor.resizeLeftRight: name = "resizeLeftRight"
        case NSCursor.resizeUpDown: name = "resizeUpDown"
        default: name = "other"
        }
        // The frames past this one and the swapped-in method: Solanum's own first, else the first few of anyone's.
        let frames = Thread.callStackSymbols.dropFirst(3).map { line -> String in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 4 else { return line }
            let module = parts[1], symbol = parts[3...].dropLast(2).joined(separator: " ")
            return "\(module):\(demangle(symbol))"
        }
        let own = frames.filter { $0.hasPrefix("Solanum:") }.prefix(4)
        let shown = own.isEmpty ? Array(frames.prefix(4)) : Array(own)
        FileHandle.standardError.write("cursor: \(verb) \(name) \(own.isEmpty ? "(not Solanum) " : "")<- \(shown.joined(separator: " <- "))\n".data(using: .utf8)!)
    }

    private static func demangle(_ s: String) -> String {
        typealias Fn = @convention(c) (UnsafePointer<CChar>, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle") else { return s }
        let f = unsafeBitCast(sym, to: Fn.self)
        guard let out = f(s, s.utf8.count, nil, nil, 0) else { return s }
        defer { free(out) }
        let d = String(cString: out)
        // "Solanum.PageCanvas.pointer(at: __C.CGPoint) -> ()" to "PageCanvas.pointer(at:)".
        return d.replacingOccurrences(of: "Solanum.", with: "").replacingOccurrences(of: #"\(([a-zA-Z_]+:)?[^()]*\)( -> .*)?$"#, with: "(…)", options: .regularExpression)
    }
}

extension NSCursor {
    @objc fileprivate func debugSet() {
        CursorDebug.log("set", self)
        debugSet()
    }

    @objc fileprivate func debugPush() {
        CursorDebug.log("push", self)
        debugPush()
    }
}

/// Development aid: SOLANUM_SNAPSHOT=/path.png renders the first window to a PNG after a delay.
/// SOLANUM_SNAPSHOT_INPUT types text first; SOLANUM_SNAPSHOT_ACTIONS=split,close-pane,check-session-text,clear-buffer,palette,select-block,collapse,jump-prompt,find,term-find:<q>,term-toggle:<case|word|regex>,print-term-find,find-commands,find-output,click:<col>:<row>,keys:<text>,theme:<name>,
/// newtab,rename-tab,new-group,edit:<text>,select-tab:<i>,collapse-group:<i>,split-down,save-session,
/// tabbar-drag:<x1>:<x2>,chip-menu-rename,open-config,git-branches,later-keys:<text>,newtab-run:<command>,pin-sidebar,collapse-sidebar,print-claude-fg,undo,redo,print-input,right-click:<fx>:<fy>,left-click:<fx>:<fy>,preview-find:<q>,preview-find-toggle:<case|word|regex>,preview-find-next,switch-theme:<name>,pretend-claude,pretend-claude-off,pane-up,sleep:<seconds>,screen-boxes,hover-box:<i>,code-box:<code>,move-to:<x>:<y>,print-boxes,print-return-keys,hover-last-block,scrollbar:<y0>:<y1>,print-tabs,cmd-click-tab:<i>,group-picked,name-tabs,chip-drag[-hold]:<x>,print-anim,close-tab:<i>,newtab-group,click-input:<col>,split-columns,print-bars,close-split,move-tab-other,right-sidebar,focus-other,close-right-tabs,print-columns,tab-drop[-hold]:<i>:<fx>:<fy>,open-file-tab:<path>,open-file:<path>,editor-key:<tab|backtab|backspace|start|all>,sleeper:<view>[:<player id>],atlassian:<board|mine|prs>,atlassian-open:<key>,atlassian-drag[-hold]:<key>:<column>:<index>,atlassian-pr:<id>,atlassian-sheet:<start|create|comment|desc|newpr|merge|tokens>,atlassian-set:<field>:<value>,atlassian-submit,atlassian-press:<hit id>,atlassian-print,status-hover:<x>,hover-at:<x>:<y>,pointer-audit:<x>:<y>,pointer-slide:<x1>:<x2>:<y>,junction-drag:<x>:<y>:<dx>:<dy>,click-at:<x>:<y>,open-diff:<path>,open-graph:<path>,open-preview:<path>,format-file,hover-graph:<row>,toggle-terminal,editor-drag-hold:<x>,sidebar-width:<points>,strip-scroll:<points>,strip-activate:<i>,strip-arrow:<-1|1>,print-strip-scroll,restore-prompt,editor-drag-out,select-input:<r0>:<c0>:<r1>:<c1>,drag-input:<r0>:<c0>:<r1>:<c1>:<seconds>,delete-selection,cmd-delete,select-cmd:<from>:<to>,print-selection,print-ssh,close-file,hover-title,print-sidebar,print-pins,sidebar-expand:<name>,sidebar-rename:<name>,sidebar-rename-to:<name>,sidebar-import:<path>,print-rows,status-transfer:<text>,pane-send:<text>,lost-bar:<Reconnect|Close>,print-lost-bar,refresh-sidebar,refresh-tab,glide-bottom,print-scroll,reopen-tab,quantum:<home|flower|folders>,nomai-read,palette-query:<text>,palette-run,print-cwds,sidebar-click:<name>,files-of:<Lead or worker>,files-list,print-files-of,press-return,print-focus,print-editors,print-editor-text,open-slow-file-tab:<path>,open-devssh-file-tab:<path>,print-sidebar-rows,lost-notice:<command>,notice-reconnect,notice-close,print-lost,toggle-group:<i>,notice-secret:<text>,print-notice,editor-insert:<text>,editor-save,editor-conflict:<Compare|Overwrite|Revert|Cancel>,watch-tag:<live|off>,editor-race,freeze:<seconds>,crash-trap,editor-tail,live-scroll,print-window,print-view,wheel-up:<points>,window-jump:<fraction>,editor-scroll-steps:<n>:<dy>,editor-live-steps:<n>:<dy>,print-editor-end,crumb-menu[:<item>],crumb-context[:<label>[:<item>]],drop-files:<index>:<path>|<path>,drop-hover:<x>,press-beautify,print-header,header-press:<tooltip start>,editor-scroll-x:<points>,file-icons:<id>,print-icons,minimum-contrast:<true|false>,icon-popup[:<label>],settings-size:<w>:<h>,settings-bottom,settings-scroll-to:<label>,folder-icon:<path>,open-status:<repo>,status-click:<path>,status-open:<path>,status-all,worktree-<new|show|remove|tab>:<branch or name>,print-worktrees,sidebar-repo:<name>,print-repos,repos-show:<name>,repos-back,git-action:<name>[:<path>],git-message:<text>,git-press:<button>,print-git-box,graph-changes:<row>,find-in-folder:<query>,print-editor-place,arrow-key:<shift+opt+cmd>:<left|right|up|down>,select-all,hover-theme,sidebar-search,find-bar:<q>,find-case,find-word,find-regex,find-step,find-replace:<text>,find-replace-one,find-replace-all,print-find,find-close,find-speed:<q>,find-latency:<q>,find-type:<text>,editor-wrap,tab-arrow:<-1|1>,tabbar-scroll:<points>,print-tab-scroll,press-key:<text>,hover-link:<col>:<row>,cmd-hover-link:<col>:<row>,cmd-click:<col>:<row>,set-pin:<path>,print-tab-files,print-blocks,block-copy,print-clipboard,send-menu,send-menu-run:<title start>,send-menu-mark:<title end>,send-dropdown-mark:<title end>,app-reopen,app-quit,app-new-window,restart-fresh,window-red-button,sheet-press:<title>,send-menu-real[:<path>],settings-page:<title>,settings-press:<title>,settings-page-png:<path>,send-menu-png:<path>,bar-press:<title>,press-send-pill,press-copy-pill,print-agent-tail,print-context-menu:<col>:<row>,log-menu[:<menu>>…>item],graph-type:<text>,graph-press:<Branch|User|Date|Paths>,graph-click:<Branch|User|Date|Paths>,dropdown-type:<text>,hosts-dropdown,keep-awake-start:<seconds>,keep-awake-menu,keep-awake-stop,print-keep-awake,extensions,extensions-menu,prompt-changes:<transcript>,prompt-changes-press:<id>,prompt-changes-print,dropdown-option,chip-dropdown,print-watch-script:<path>|<path>,dropdown-run:<title>,dropdown-png:<path>,graph-menu-run:<title>,graph-branch:<title>,graph-branch-filter:<text>,graph-path:<path>,print-graph,log-marker-text:<text>,log-select:<text>,editor-end,editor-edge-drag:<fraction>:<seconds>,print-deleted,editor-lost-bar:<host>,print-time,hang-watch,display-time,log-import:<path>,print-log-format,theme-edit:<name>,theme-icon:<setting|/path>,theme-background:<hex>,theme-ansi:<i>:<hex>,theme-bar:<Save Changes|Reset>,theme-leave:<page>,print-theme,print-samehost,release-history,release-branch:<name>,pretend-update:<commit>,check-updates,print-update,print-releases,settings-window-png:<path>,settings-sheet-press:<title>,themed-alert[:problem],themed-alert-ok,window-png:<path>,settings-sidebar-png:<path>,project-report:<worker>,print-reports,sidebar-mode:<files|agents>,sidebar-slide:<segment>,chat-transcript:<path>,chat-working,pane-paste:<text>,chat-do:<prev|next|jump|fold|copy-prompt|copy-response|find:<q>|find-next|hover:<fx>:<fy>|click:<fx>:<fy>>,chat-type:<text>,chat-send,chat-open-tools,chat-question,chat-press:<hit id>,chat-pick:<text>,chat-ctrl-r[:box],chat-copy:<n>,chat-needs-hover:<hit id>,print-needs,chat-focus:<worker|off>,chat-filter-scroll:<points|start|middle|end>,chat-name:<worker>,chat-name-drag:<worker>,print-chat-focus,theme-share,theme-sheet-press:<id>,theme-signin-demo,theme-open:<path or link>,theme-paste-link,theme-report:<id>,theme-like:<id>,print-theme-sheet,print-themes-market,print-chat,chat-read-mode,make-project,stop-project,new-project-sheet,add-worker-sheet,sheet-type:<field>:<text>,sheet-submit,chat-attach:<path>,worker-pretend:<name>:<working|waiting|done>[:<added>:<removed>:<commits>:<activity>],print-rail,clean-up-worktrees,project-sheet-press:<hit id>,review-open,review-rail,review-diff:<worker>,review-line:<row>[:shift],review-type:<text>,review-comment,review-press:<hit id>,review-esc,print-review,tool:<name>[:<json arguments>],ctrl-backtick,ctrl-shift-backtick,web-add:<name>|<url>,web-open:<name>,print-web,web-sheet,web-sheet-set:<name|address>=<text>,web-sheet-submit,web-menu:<name>,web-press:<hit id>,web-hover:<hit id>,web-trust,web-retry,web-back,web-reload,web-pick:<path>|<path>,web-click:<css>,web-eval:<js>,web-shot,sheet-choose:<value>,edge-scroll:<points|top|bottom>,edge-press-cmd:<id>,edge-menu:<id>,dropdown-right-click:<title>,window-size:<w>:<h>,editor-zoom:<in|out|fit>,agent-news:<tab index>,chat-strip:<start|end>,ext-page:<id>,print-attention,pill-fold,print-term-frame,print-field-editor,print-holds,chat-usage:<context>|<5h>|<week>[|<reset>],
/// ext-sidebar:<standard|hidden|custom|off>,sidebar-pick:<0|1|2>,print-ext-sidebar
/// (with SOLANUM_SESSION_FILE set, which also makes the run restore from that file).
/// The Git views: worktree-press:<name>:<Graph|Open|Compare|Merge|Remove|Prune>,
/// worktree-hover:<name>, worktree-more:_, worktree-picker:<_ (opens it)|repository>, worktree-back:_ (from Compare),
/// worktree-sheet:<branch> (after git-action:New Worktree…).
/// Dev aid: files on this Mac, served as if from an ssh host whose folder listings take `delay` seconds (DevTools
/// open-slow-file-tab), to see what the sidebar shows while one is on its way.
final class DevSlowFileSystem: FileSystem {
    static let shared = DevSlowFileSystem()
    var delay: TimeInterval = 3
    var isRemote: Bool { true }
    var hostLabel: String? { "slow@test" }
    var home: String? { NSHomeDirectory() }
    func list(_ dir: String, _ done: @escaping (Result<[FileItem], Error>) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { LocalFileSystem.shared.list(dir, done) }
    }
    func read(_ path: String, limit: Int, _ done: @escaping (Result<Data, Error>) -> Void) { LocalFileSystem.shared.read(path, limit: limit, done) }
    /// The next file read takes this long (a slow host), to see what lands while it's on its way.
    var slowNextRead: TimeInterval = 0
    func readPart(_ path: String, from offset: Int?, whole: Int, tail: Int, _ done: @escaping (Result<FilePart, Error>) -> Void) {
        let wait = slowNextRead
        slowNextRead = 0
        LocalFileSystem.shared.readPart(path, from: offset, whole: whole, tail: tail) { r in
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { done(r) }
        }
    }
    func write(_ data: Data, to path: String, _ done: @escaping (Error?) -> Void) { LocalFileSystem.shared.write(data, to: path, done) }
    func countLines(_ path: String, upTo offset: Int, _ done: @escaping (Int?) -> Void) { LocalFileSystem.shared.countLines(path, upTo: offset, done) }
    func perform(_ op: FileOp, _ done: @escaping (Error?) -> Void) { LocalFileSystem.shared.perform(op, done) }
}

enum SnapshotHelper {
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["SOLANUM_SNAPSHOT"] else { return }
        let delay = Double(env["SOLANUM_SNAPSHOT_DELAY"] ?? "") ?? 4
        func wc() -> TerminalWindowController? {
            NSApp.windows.compactMap { $0.windowController as? TerminalWindowController }.first
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if let input = env["SOLANUM_SNAPSHOT_INPUT"], let pane = wc()?.activeTab?.focusedPane {
                pane.send(input.replacingOccurrences(of: "\\r", with: "\r"))
            }
        }
        // SOLANUM_SNAPSHOT_ACTIONS_AT runs the actions earlier, leaving time for async results (e.g. ssh) to land.
        let actionsAt = Double(env["SOLANUM_SNAPSHOT_ACTIONS_AT"] ?? "") ?? delay - 1
        DispatchQueue.main.asyncAfter(deadline: .now() + actionsAt) {
            let actions = (env["SOLANUM_SNAPSHOT_ACTIONS"] ?? "").split(separator: ",").map(String.init)
            // "sleep:<seconds>" pauses before the remaining actions (e.g. to let the shell echo what was typed).
            func run(_ i: Int) {
                guard i < actions.count else { return }
                let action = actions[i]
                if action.hasPrefix("sleep:") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + (Double(action.dropFirst(6)) ?? 0.5)) { run(i + 1) }
                    return
                }
                if action.hasPrefix("tool:"), let pane = wc()?.activeTab?.focusedPane {
                    // A Solanum MCP tool called from the active tab's pane: tool:<name>[:<json arguments>]. On a thread of
                    // its own, as a call from the socket is (a page tool waits on WebKit, which answers on the main
                    // thread); the next action waits for its answer.
                    let rest = action.dropFirst(5)
                    let name = String(rest.prefix { $0 != ":" })
                    // Actions are split at commas, so the JSON's are written as "|".
                    let json = rest.dropFirst(name.count + 1).replacingOccurrences(of: "|", with: ",")
                    let args = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
                    let line = ProjectTools.request(tool: name, args: args, pane: pane.paneID, ancestors: [])
                    Thread.detachNewThread {
                        let reply = ProjectTools.Request(line.dropLast()).flatMap { ProjectTools.parseReply(Projects.handle($0)) }
                        FileHandle.standardError.write("tool \(name)\(reply?.error == true ? " (error)" : ""):\n\(reply?.text ?? "-")\n--\n".data(using: .utf8)!)
                        DispatchQueue.main.async { run(i + 1) }
                    }
                    return
                }
                defer { run(i + 1) }
                // These work with no window open.
                if action == "app-quit" { NSApp.terminate(nil) }
                if action == "app-new-window" { (NSApp.delegate as? AppDelegate)?.newWindow(nil) }
                if action == "app-reopen" { _ = (NSApp.delegate as? AppDelegate)?.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false) }
                if action == "restart-fresh" { (NSApp.delegate as? AppDelegate)?.restartFresh(nil) }
                guard let c = wc(), let pane = c.activeTab?.focusedPane else { return }
                switch action {
                case "split": pane.splitRight(nil)
                case "close-pane": pane.closePane(nil)
                case "check-session-text":
                    let r = SessionStore.devStale((NSApp.delegate as? AppDelegate)?.windows ?? [])
                    FileHandle.standardError.write("session text: \(r.panes) panes, \(r.stale) stale\n".data(using: .utf8)!)
                case "clear-buffer": pane.clearBuffer(nil)
                case "palette": c.showCommandPalette(nil)
                case "select-block": pane.selectPreviousBlock(nil)
                case "collapse": pane.toggleBlockCollapse(nil)
                case "jump-prompt": pane.jumpToPrompt(nil)
                case "find": pane.showFind(nil); pane.searchBar?.field.stringValue = "Solanum"; pane.performSearch("Solanum")
                case "find-commands", "find-output":
                    // Shows the find bar scoped to commands/output, searching SOLANUM_SNAPSHOT_FIND (default "echo").
                    let q = env["SOLANUM_SNAPSHOT_FIND"] ?? "echo"
                    pane.searchScope = action == "find-commands" ? .commands : .output
                    pane.showFind(nil); pane.searchBar?.field.stringValue = q; pane.performSearch(q)
                case let a where a.hasPrefix("term-find:"):
                    let q = String(a.dropFirst(10))
                    pane.showFind(nil); pane.searchBar?.field.stringValue = q; pane.performSearch(q)
                case let a where a.hasPrefix("term-toggle:"):
                    let key: WritableKeyPath<EditorFindOptions, Bool> = a.hasSuffix("case") ? \.matchCase : a.hasSuffix("word") ? \.wholeWord : \.regex
                    pane.searchBar?.flip(key)
                case "print-term-find":
                    FileHandle.standardError.write("term find \"\(pane.searchQuery)\": \(pane.searchBar?.devCount ?? "-") (\(pane.searchMatches.count) matches) options \(EditorFindBar.lastOptions)\n".data(using: .utf8)!)
                case "newtab": c.newTab(nil)
                case "newtab-host": c.newTabOnSameHost(nil)
                case "hosts-dropdown": c.devShowHosts()
                case "extensions": c.showExtensions(nil)
                case "themes-market": Extensions.showMarketplace(in: c, themes: true)
                case let a where a.hasPrefix("themes-install:"):
                    // As a theme card's Install & Apply does.
                    if let e = ThemeMarket.shared.entries.first(where: { $0.id == String(a.dropFirst(15)) }) { ThemeMarket.shared.install(e, apply: true) }
                // Sharing themes (ThemeShareCard.swift, ThemeImport.swift): Share Theme… for the theme in use, a button on
                // the card pressed, the sign-in card with a made-up code, a theme file or link opened, a link "pasted"
                // (SOLANUM_DEV_CLIPBOARD), a marketplace theme reported or liked, and what the card shows.
                case "theme-share": ThemeMarket.share(Config.shared.theme, from: c.window)
                case let a where a.hasPrefix("theme-sheet-press:"): _ = ThemeSheet.current(in: c.window)?.devPressButton(String(a.dropFirst(18)))
                case "theme-signin-demo":
                    ThemeSheet.show(.signIn, in: c.window)
                    ThemeAccount.shared.devShowCode(.init(userCode: "WDJB-MJHT", verificationURL: "https://github.com/login/device", deviceCode: "-", interval: 5, expiresIn: 900))
                case let a where a.hasPrefix("theme-open:"):
                    let what = String(a.dropFirst(11))
                    if what.hasPrefix("solanum:") || what.hasPrefix("http") { ThemeImport.open(link: what, in: c.window) } else { ThemeImport.open(file: URL(fileURLWithPath: what), in: c.window) }
                case "theme-paste-link": ThemeImport.fromClipboard(in: c.window)
                case let a where a.hasPrefix("theme-report:"):
                    if let e = ThemeMarket.shared.entries.first(where: { $0.id == String(a.dropFirst(13)) }) { ThemeSheet.show(.report(e), in: c.window) }
                case let a where a.hasPrefix("theme-like:"):
                    if let e = ThemeMarket.shared.entries.first(where: { $0.id == String(a.dropFirst(11)) }) { ThemeMarket.shared.toggleLike(e, from: c.window) }
                case "print-theme-sheet":
                    FileHandle.standardError.write("theme-sheet: \(ThemeSheet.current(in: c.window)?.devSummary ?? "none")\n".data(using: .utf8)!)
                case "print-themes-market":
                    let m = ThemeMarket.shared
                    FileHandle.standardError.write("themes-market: \(m.state) \(m.entries.map { "\($0.id) likes=\($0.likes) installs=\($0.installs) liked=\($0.liked)" }) installed=\(m.installed.keys.sorted()) messages=\(m.messages.mapValues(\.0))\n".data(using: .utf8)!)
                case "extensions-menu": c.devClickExtensions()
                case let a where a.hasPrefix("prompt-changes:"):
                    c.activeTab?.focusedPane.devFollowPromptChanges(String(a.dropFirst(15)))
                case let a where a.hasPrefix("prompt-changes-press:"):
                    let id = String(a.dropFirst(21))
                    // The open button shows while the pointer's on its row.
                    if id.hasPrefix("openfile.") { c.activeTab?.focusedPane.promptChanges?.devCanvas.hover = "file." + id.dropFirst(9) }
                    if id.hasPrefix("askfile.") { c.activeTab?.focusedPane.promptChanges?.devCanvas.hover = "file." + id.dropFirst(8) }
                    if let pc = c.activeTab?.focusedPane.promptChanges, !pc.devPill.devPress(id), !pc.devCanvas.devPress(id) {
                        FileHandle.standardError.write("prompt-changes: nothing to press called \(id); there are \((pc.devPill.hits + pc.devCanvas.hits).map(\.id))\n".data(using: .utf8)!)
                    }
                case "prompt-changes-click-outside", "prompt-changes-esc":
                    // Through the app, as a real click (on the pane's left, outside the panel) or Esc would come.
                    guard let pane = c.activeTab?.focusedPane, let w = pane.window else { break }
                    let e: NSEvent?
                    if action == "prompt-changes-esc" {
                        e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil,
                                             characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)
                    } else {
                        let p = pane.convert(NSPoint(x: 40, y: pane.bounds.midY), to: nil)
                        e = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                    }
                    if let e { NSApp.sendEvent(e) }
                case let a where a.hasPrefix("prompt-changes-picture:"):
                    c.activeTab?.focusedPane.promptChanges?.devSavePicture(String(a.dropFirst(23)))
                case let a where a.hasPrefix("prompt-changes-move:"):
                    // A mouse-moved event through the app to the middle of the panel's spot `id` (as the pointer would),
                    // then what the panel shows as hovered.
                    guard let pc = c.activeTab?.focusedPane.promptChanges, let w = c.window else { break }
                    let canvas = pc.devCanvas
                    let id = String(a.dropFirst(20))
                    if let h = canvas.hits.first(where: { $0.id == id }) {
                        let p = canvas.convert(NSPoint(x: h.rect.midX, y: h.rect.midY), to: nil)
                        if let e = NSEvent.mouseEvent(with: .mouseMoved, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                      context: nil, eventNumber: 0, clickCount: 0, pressure: 0) { NSApp.sendEvent(e) }
                    }
                    var under = "-"
                    if let h = canvas.hits.first(where: { $0.id == id }), let root = w.contentView?.superview {
                        let p = canvas.convert(NSPoint(x: h.rect.midX, y: h.rect.midY), to: nil)
                        var v = root.hitTest(root.convert(p, from: nil)); var chain: [String] = []
                        while let x = v, chain.count < 6 { chain.append(String(describing: type(of: x))); v = x.superview }
                        under = chain.joined(separator: "<")
                    }
                    FileHandle.standardError.write("prompt-changes: hover=\(canvas.hover ?? "-") tip=\(canvas.toolTip ?? "-") under=\(under) moved=\(w.acceptsMouseMovedEvents)\n".data(using: .utf8)!)
                case "prompt-changes-chip":
                    // Clicks the first chip on a prompt's box (as a click on it would).
                    if let pane = c.activeTab?.focusedPane {
                        pane.display()
                        let t = pane.terminal
                        let bands = PromptBands.find({ t.line(abs: $0) }, from: t.firstAbs, through: t.firstAbs + t.scrollback.count + t.rows - 1)
                        let found = bands.map { b -> String in
                            let typed = (b.first...b.last).compactMap { t.line(abs: $0)?.text() }.joined(separator: " ")
                            let e = pane.promptChanges?.tracker.entry(matching: typed)
                            return "\(typed.prefix(30))→\(e?.prompt.id ?? "-")(\(e?.files.count ?? 0))"
                        }
                        FileHandle.standardError.write("prompt-changes: chips=\(pane.collapseChips.count) bands=\(found) active=\(pane.promptChanges?.active == true) agent=\(pane.agent != nil)\n".data(using: .utf8)!)
                        pane.collapseChips.first?.1()
                    }
                case let a where a.hasPrefix("prompt-changes-drag:"):
                    // prompt-changes-drag:<row>:<col>:<row>:<col> — selects across the panel's diff lines, then copies.
                    let n = a.dropFirst(20).split(separator: ":").compactMap { Int($0) }
                    if n.count == 4, let canvas = c.activeTab?.focusedPane.promptChanges?.devCanvas as? PromptChangesCanvas {
                        FileHandle.standardError.write("prompt-changes: \(canvas.devDrag(n[0], n[1], n[2], n[3]))\n".data(using: .utf8)!)
                        canvas.copy(nil)
                        FileHandle.standardError.write("prompt-changes: clipboard=\(String(reflecting: NSPasteboard.general.string(forType: .string) ?? "-"))\n".data(using: .utf8)!)
                    }
                case "agents-print":
                    FileHandle.standardError.write("agents: \(AgentsRunning.shared.devState) here=\(pane.agentsPill?.shown == true)\n".data(using: .utf8)!)
                    for (i, t) in c.allTabs.enumerated() { for p in t.panes { FileHandle.standardError.write("agents: tab\(i) agent=\(p.agent?.summary ?? "-") pretend=\(p.devPretendingClaude) job=\(p.pty?.hasForegroundJob == true)\n".data(using: .utf8)!) } }
                case "agents-list":
                    // The pill grows into its list, as a click on it does.
                    if let ap = pane.agentsPill, ap.shown, !ap.pill.devPress("agents") { FileHandle.standardError.write("agents: no pill to press\n".data(using: .utf8)!) }
                case let a where a.hasPrefix("agents-announce:"):
                    // agents-announce:<tab>:<done|waiting> — as if that tab's agent had just finished (or asked something).
                    let f = a.dropFirst(16).split(separator: ":")
                    if f.count == 2, let i = Int(f[0]), c.focused.tabs.indices.contains(i) {
                        let p = c.focused.tabs[i].focusedPane
                        let note = AgentsRunning.Note(status: f[1] == "waiting" ? .waiting : .done, prompt: "fix the flaky upload test and rerun it",
                                                      reply: "Fixed: the retry now waits for the socket to close", worked: 263)
                        FileHandle.standardError.write("agents: announced=\(AgentsRunning.shared.announce(note, from: p))\n".data(using: .utf8)!)
                    }
                case let a where a.hasPrefix("agents-fake-task:"):
                    // agents-fake-task:<tab>:<seconds ago>:<command> — as if that tab's agent had left this running.
                    let f = a.dropFirst(17).split(separator: ":", maxSplits: 2).map(String.init)
                    if f.count == 3, let i = Int(f[0]), let ago = Double(f[1]), c.focused.tabs.indices.contains(i) {
                        let p = c.focused.tabs[i].focusedPane
                        // Added to what it has: the same command again shows as one line, "4× …".
                        let had = AgentsRunning.shared.tasks(of: p)
                        AgentsRunning.shared.devSetTasks(had + [AgentTask(pid: 999_000 + pid_t(i * 100 + had.count), command: f[2], started: Date().addingTimeInterval(-ago))], for: p)
                    }
                case let a where a.hasPrefix("agents-scan:"):
                    // agents-scan:<pid> — the wrapper shells under that process (a real agent's), as the list would show them.
                    if let pid = pid_t(a.dropFirst(12)) {
                        let found = AgentTasks.scan([pid])[pid] ?? []
                        FileHandle.standardError.write("agents: tasks=\(found.map { "\($0.pid) \($0.shown)" })\n".data(using: .utf8)!)
                    }
                case let a where a.hasPrefix("agents-drag:"):
                    // agents-drag:<from>:<to> — drags a row of the open list to where another is.
                    let n = a.dropFirst(12).split(separator: ":").compactMap { Int($0) }
                    if n.count == 2, let ap = pane.agentsPill { FileHandle.standardError.write("agents: order=\(ap.list.devDrag(from: n[0], to: n[1]))\n".data(using: .utf8)!) }
                case let a where a.hasPrefix("agents-press:"):
                    // agents-press:<id> — a click on the list's spot (agent.<i>, close).
                    if let ap = pane.agentsPill, !ap.list.devPress(String(a.dropFirst(13))) {
                        FileHandle.standardError.write("agents: nothing called \(a.dropFirst(13)); there are \(ap.list.hits.map(\.id))\n".data(using: .utf8)!)
                    }
                case let a where a.hasPrefix("open-with:"):
                    // open-with:<path>[|<app>] — a file's Open With submenu, printed, and the app called <app> picked.
                    let parts = a.dropFirst(10).split(separator: "|").map(String.init)
                    if let item = OpenWith.item(for: [parts[0]]), let sub = item.submenu {
                        FileHandle.standardError.write("open-with: \(sub.items.map { $0.isSeparatorItem ? "---" : $0.title + ($0.image == nil ? "" : "🖼") })\n".data(using: .utf8)!)
                        if parts.count > 1, let i = sub.items.firstIndex(where: { $0.title.hasPrefix(parts[1]) }) { sub.performActionForItem(at: i) }
                    }
                case let a where a.hasPrefix("prompt-changes-hscroll:"):
                    // prompt-changes-hscroll:<points> — scrolls the first unfolded diff sideways (negative: to see further right).
                    if let canvas = c.activeTab?.focusedPane.promptChanges?.devCanvas as? PromptChangesCanvas, let n = Double(a.dropFirst(23)) {
                        FileHandle.standardError.write("prompt-changes: \(canvas.devScrollSideways(CGFloat(n)))\n".data(using: .utf8)!)
                    }
                case "prompt-changes-shown":
                    if let pc = c.activeTab?.focusedPane.promptChanges { FileHandle.standardError.write("prompt-changes: \(pc.devShown)\n".data(using: .utf8)!) }
                case "prompt-changes-morph":
                    if let pc = c.activeTab?.focusedPane.promptChanges { FileHandle.standardError.write("prompt-changes: morph \(pc.devMorph) expanded=\(pc.expanded) \(pc.devGhost)\n".data(using: .utf8)!) }
                case "prompt-changes-print":
                    if let pc = c.activeTab?.focusedPane.promptChanges {
                        let t = pc.tracker
                        FileHandle.standardError.write(("prompt-changes: root=\(t.root ?? "-") cwd=\(c.activeTab?.focusedPane.currentDirectory ?? "-") prompt=\(t.prompt?.text ?? "-") git=\(t.fromGit) expanded=\(pc.expanded) "
                            + "files=\(t.files.map { "\($0.path)(\($0.change) +\($0.added) -\($0.removed))" }) panel=\(Int(pc.devPanelFrame.minX)),\(Int(pc.devPanelFrame.width))x\(Int(pc.devPanelFrame.height))\n").data(using: .utf8)!)
                    }
                case let a where a.hasPrefix("keep-awake-start:"): KeepAwake.start(seconds: Int(a.dropFirst(17)) ?? 3600)
                case "keep-awake-menu": c.devClickKeepAwake()
                case "keep-awake-stop": KeepAwake.stop()
                case "print-keep-awake":
                    FileHandle.standardError.write("keep awake: \(KeepAwake.isOn ? "on" : "off"), left \(KeepAwake.secondsLeft.map(String.init) ?? "-"), menu \"\(KeepAwake.menuTitle)\", tip \"\(KeepAwake.tip)\"\n".data(using: .utf8)!)
                case "dropdown-option": ThemedDropdown.devHoldOption()
                case "chip-dropdown": c.tabBar.devShowGroupMenu()
                case let a where a.hasPrefix("print-watch-script:"): print(RemoteFileWatch.script(a.dropFirst(19).split(separator: "|").map(String.init)))
                case let a where a.hasPrefix("dropdown-run:"): ThemedDropdown.devRun(String(a.dropFirst(13)))
                case let a where a.hasPrefix("dropdown-png:"): ThemedDropdown.devPNG(String(a.dropFirst(13)))
                case "newtab-group": c.newTabInGroup(nil)
                case "sidebar": c.toggleFileSidebar(nil)
                case let a where a.hasPrefix("sidebar-width:"):
                    // As a drag of the sidebar's edge does each step (not saved).
                    c.rootView.sidebarWidth = CGFloat(Double(a.dropFirst(14)) ?? 240)
                    c.rootView.needsLayout = true
                    c.rootView.layoutSubtreeIfNeeded()
                case "pin-sidebar": c.togglePinnedSidebarFolder(nil)
                case "undo": pane.undo(nil)
                case let a where a.hasPrefix("scrollbar:"):
                    // scrollbar:<y0>:<y1> presses the scrollbar at y0 (0 = top … 1 = bottom), drags to y1 and releases;
                    // prints the scroll position after the press and after the drag. The scrollbar stays hovered.
                    let n = a.dropFirst(10).split(separator: ":").compactMap { Double($0) }
                    if n.count == 2, let w = pane.window {
                        func ev(_ type: NSEvent.EventType, _ f: Double) -> NSEvent? {
                            let pt = pane.convert(NSPoint(x: pane.bounds.width - 6, y: 8 + (pane.bounds.height - 16) * f), to: nil)
                            return NSEvent.mouseEvent(with: type, location: pt, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                      context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                        }
                        pane.scrollbarHover = true
                        if let d = ev(.leftMouseDown, n[0]) { pane.mouseDown(with: d) }
                        let afterPress = pane.scrollOffset
                        if let m = ev(.leftMouseDragged, n[1]) { pane.mouseDragged(with: m) }
                        let afterDrag = pane.scrollOffset
                        if let u = ev(.leftMouseUp, n[1]) { pane.mouseUp(with: u) }
                        pane.scrollbarHover = true
                        FileHandle.standardError.write("scrollbar: max=\(pane.maxScrollOffset) afterPress=\(afterPress) afterDrag=\(afterDrag)\n".data(using: .utf8)!)
                    }
                case "hover-last-block": pane.hoverBlock = pane.terminal.blocks.last { $0.state == .finished }; pane.needsDisplay = true
                case "print-return-keys":
                    // What ↩ and ⇧↩ send to the foreground program right now.
                    for (name, flags) in [("return", NSEvent.ModifierFlags()), ("shift-return", .shift)] {
                        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                                    characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) {
                            FileHandle.standardError.write("\(name)=\(pane.encodeKey(e) ?? [])\n".data(using: .utf8)!)
                        }
                    }
                case let a where a.hasPrefix("hover-box:"):
                    pane.hoverBox = Int(a.dropFirst(10))
                    pane.needsDisplay = true
                case let a where a.hasPrefix("move-to:"):
                    // move-to:<x>:<y> — the pointer moves to that point of the pane (points, from its top left); prints the
                    // code box hovered and where its Copy button is.
                    let f = a.dropFirst(8).split(separator: ":").compactMap { Double($0) }
                    if f.count == 2, let w = pane.window {
                        let at = pane.convert(NSPoint(x: f[0], y: f[1]), to: nil)
                        if let e = NSEvent.mouseEvent(with: .mouseMoved, location: at, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                      context: nil, eventNumber: 0, clickCount: 0, pressure: 0) { pane.mouseMoved(with: e) }
                        pane.display()
                        print("hover box: \(pane.hoverBox.map(String.init) ?? "none") button: \(pane.devCopyButtons)")
                    }
                case let a where a.hasPrefix("code-box:"):
                    // A code block with this code (as Claude's transcript would give it), found on the screen.
                    pane.codeBoxes = pane.terminal.snapshot().findBoxes(code: [String(a.dropFirst(9))])
                    pane.needsDisplay = true
                case "screen-boxes":
                    // The boxes found from the screen alone (tables and quotes), as if Claude were running.
                    pane.codeBoxes = pane.terminal.snapshot().findBoxes(code: [])
                    pane.needsDisplay = true
                case "print-boxes":
                    // Each box, what Copy gives, and what selecting its second line gives (code: a wrapped piece).
                    for b in pane.codeBoxes {
                        var out = "box \(b.kind) lines \(b.first)-\(b.last) indent \(b.indent)\nCOPY<<\(b.copyText)>>\n"
                        if b.kind == .code, b.last > b.first {
                            let s = Selection(mode: .line, aStart: GridPos(line: b.first + 1, col: 0), aEnd: GridPos(line: b.first + 1, col: 0),
                                              hStart: GridPos(line: b.first + 1, col: pane.terminal.cols - 1), hEnd: GridPos(line: b.first + 1, col: pane.terminal.cols - 1))
                            out += "LINE2<<\(pane.textForSelection(s))>>\n"
                        }
                        if b.kind == .table {
                            // What a table copy carries, on a private pasteboard (the real clipboard is left alone).
                            let pb = NSPasteboard(name: .init("solanum.test"))
                            b.copy(to: pb)
                            out += "TYPES \(pb.types?.map(\.rawValue) ?? [])\nHTML<<\(pb.string(forType: .html) ?? "")>>\nRTF bytes \(pb.data(forType: .rtf)?.count ?? 0)\n"
                        }
                        FileHandle.standardError.write(out.data(using: .utf8)!)
                    }
                case "redo": pane.redo(nil)
                case "pane-up": pane.send("\u{1b}[A")
                case "codex-draft-image":
                    // Exercise thumbnails in snapshot tests without reading the clipboard.
                    pane.imageChipState.codexDraft[1] = NSApp.applicationIconImage
                    pane.needsDisplay = true
                case let a where a.hasPrefix("pane-wheel:"):
                    if let lines = Int32(a.dropFirst("pane-wheel:".count)),
                       let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0),
                       let wheel = NSEvent(cgEvent: event) {
                        pane.scrollWheel(with: wheel)
                        pane.computeRowMap()
                        let st = pane.imageChipState
                        FileHandle.standardError.write(Data("wheel offset=\(pane.scrollOffset) top=\(pane.rowMap.first ?? -1) draft=\(st.codexDraft.count) lifts=\(st.lifts.count)\n".utf8))
                    }
                case "pretend-claude": pane.devPretendClaude()
                case "pretend-claude-off": pane.devStopPretending()
                case let a where a.hasPrefix("pretend-claude:"):
                    // pretend-claude:<working|waiting|done>[:<agent, as its command: codex, agy, …>]
                    let f = a.dropFirst(15).split(separator: ":").map(String.init)
                    let s = f.first ?? ""
                    let kind = f.count > 1 ? AgentKind.detect(name: f[1], path: f[1], args: [f[1]]) ?? .other(f[1]) : .claude
                    pane.devPretendClaude(s == "working" ? .working : s == "done" ? .done : .waiting, kind: kind)
                case let a where a.hasPrefix("pane-feed:"):
                    // pane-feed:<text> — the text drawn on the focused pane's screen as if its program printed it (not typed
                    // into it): \e is escape, \r and \n as usual, \c a comma (the actions are split at commas): scripts/parity draws Claude Code's screens.
                    let text = String(a.dropFirst(10)).replacingOccurrences(of: "\\e", with: "\u{1b}").replacingOccurrences(of: "\\r", with: "\r")
                        .replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\c", with: ",")
                    Array(text.utf8).withUnsafeBufferPointer { pane.terminal.feed($0) }
                    pane.needsDisplay = true
                case let a where a.hasPrefix("left-click:"):
                    // left-click:<fx>:<fy> — a click at that spot (fractions of the window).
                    let f = a.dropFirst(11).split(separator: ":").compactMap { Double($0) }
                    if f.count == 2, let w = c.window, let content = w.contentView {
                        let p = NSPoint(x: content.bounds.width * f[0], y: content.bounds.height * (1 - f[1]))
                        if let v = content.hitTest(p) {
                            FileHandle.standardError.write("click on \(type(of: v))\n".data(using: .utf8)!)
                            // A text view tracks the press itself, waiting for the release from the queue: it's queued first.
                            if v is NSTextView, let up = NSEvent.mouseEvent(with: .leftMouseUp, location: p, modifierFlags: [], timestamp: 0,
                                                                            windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0),
                               let down = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0,
                                                             windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                                NSApp.postEvent(up, atStart: false)
                                v.mouseDown(with: down)
                                break
                            }
                            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                                if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                                    if type == .leftMouseDown { v.mouseDown(with: e) } else { v.mouseUp(with: e) }
                                }
                            }
                        }
                    }
                case let a where a.hasPrefix("right-click:"):
                    // right-click:<fx>:<fy> — a right-click at that spot (fractions of the window), on whatever's there.
                    let f = a.dropFirst(12).split(separator: ":").compactMap { Double($0) }
                    if f.count == 2, let w = c.window, let content = w.contentView {
                        let p = NSPoint(x: content.bounds.width * f[0], y: content.bounds.height * (1 - f[1]))
                        if let v = content.hitTest(p), let e = NSEvent.mouseEvent(with: .rightMouseDown, location: p, modifierFlags: [], timestamp: 0,
                                                                                   windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                            FileHandle.standardError.write("right-click on \(type(of: v))\n".data(using: .utf8)!)
                            v.rightMouseDown(with: e)
                        }
                    }
                case let a where a.hasPrefix("preview-find:"):
                    // ⌘F in the Markdown preview showing, typing this; prints the count a moment later.
                    if let ed = c.activeTab?.editor {
                        ed.showFind(nil)
                        ed.devFindBar?.field.stringValue = String(a.dropFirst(13))
                        ed.devFindBar?.onQueryChange?()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            FileHandle.standardError.write("preview find \"\(a.dropFirst(13))\": \(ed.devFindBar?.countText ?? "-")\n".data(using: .utf8)!)
                        }
                    }
                case let a where a.hasPrefix("preview-find-toggle:"):
                    let key: WritableKeyPath<EditorFindOptions, Bool> = a.hasSuffix("case") ? \.matchCase : a.hasSuffix("word") ? \.wholeWord : \.regex
                    if let bar = c.activeTab?.editor?.devFindBar {
                        bar.flip(key)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            FileHandle.standardError.write("preview find after \(a.dropFirst(20)): \(bar.countText)\n".data(using: .utf8)!)
                        }
                    }
                case "preview-find-next":
                    c.activeTab?.editor?.findNext(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        FileHandle.standardError.write("preview find next: \(c.activeTab?.editor?.devFindBar?.countText ?? "-")\n".data(using: .utf8)!)
                    }
                case let a where a.hasPrefix("switch-theme:"):
                    // As the theme menu does; prints whether the window's easing into it, then again once it's done.
                    Config.shared.themeName = String(a.dropFirst(13))
                    Config.shared.commit()
                    FileHandle.standardError.write("theme fade: \(c.rootView.devFading ? "fading" : "none")\n".data(using: .utf8)!)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        FileHandle.standardError.write("theme fade after 0.6 s: \(c.rootView.devFading ? "fading" : "none")\n".data(using: .utf8)!)
                    }
                case "print-input": FileHandle.standardError.write("input=\(String(describing: pane.promptInput)) redo=\(pane.redoStack.count)\n".data(using: .utf8)!)
                case "print-claude-fg":
                    // A beat later, so a command typed in the same batch has started.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { pane.updateAgent(); FileHandle.standardError.write("agent=\(pane.agent?.summary ?? "none") claude-fg=\(pane.pty?.foregroundIsClaudeCode ?? false) name=\(pane.pty?.foregroundProcessName ?? "-") job=\(pane.pty?.hasForegroundJob ?? false)\n".data(using: .utf8)!) }
                case "collapse-sidebar": c.rootView.sidebar.outline.collapseItem(nil, collapseChildren: true)
                case "fullscreen": c.window?.toggleFullScreen(nil)
                case "fullscreen-roundtrip":
                    // Enters full screen, then leaves it 5s later (pair with probe-tabbar, which samples at 0/3/9s).
                    c.window?.toggleFullScreen(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak c] in c?.window?.toggleFullScreen(nil) }
                case "probe-tabbar":
                    // Prints which view a real click at points along the tab bar would hit (titlebar overlays included).
                    let bar = c.tabBar
                    for delay in [0.0, 3.0, 9.0] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        func print(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
                        guard let w = bar.window, let frame = w.contentView?.superview else { return }
                        let fs = w.styleMask.contains(.fullScreen)
                        print("probe: fullScreen=\(fs) toolbar=\(w.toolbar != nil) bar=\(bar.frame)")
                        for x in stride(from: 40.0, to: Double(bar.bounds.width), by: 200) {
                            let p = frame.convert(bar.convert(NSPoint(x: x, y: bar.bounds.midY), to: nil), from: nil)
                            print("probe: x=\(Int(x)) -> \(frame.hitTest(p).map { String(describing: type(of: $0)) } ?? "nil")")
                        }
                        for cw in NSApp.windows where cw !== w && cw.isVisible {
                            let cv = cw.contentView.map { v in "\(v.frame) hidden=\(v.isHidden) alpha=\(v.alphaValue)" } ?? "-"
                            print("probe: other window \(type(of: cw)) frame=\(cw.frame) level=\(cw.level.rawValue) alpha=\(cw.alphaValue) occl=\(cw.occlusionState.contains(.visible)) content=\(cv)")
                        }
                    } }
                case "save-session":
                    SessionStore.save(NSApp.windows.compactMap { $0.windowController as? TerminalWindowController }, sync: true)
                case "split-down": pane.splitDown(nil)
                case "rename-tab": c.renameCurrentTab(nil)
                case "new-group": c.addCurrentTabToNewGroup(nil)
                case "chip-menu-rename":
                    // Right-clicks the first group chip, picks "Rename Group…" from the real menu via posted keys,
                    // then logs the editor/first responder to stderr and types into it.
                    NSApp.activate(ignoringOtherApps: true)
                    c.window?.makeKeyAndOrderFront(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak c] in
                    guard let c else { return }
                    let bar = c.tabBar
                    bar.layoutSubtreeIfNeeded()
                    guard let r = bar.firstChipRect, let w = c.window else { return }
                    func log(_ s: String) { FileHandle.standardError.write(("probe: " + s + "\n").data(using: .utf8)!) }
                    func key(_ chars: String, _ code: UInt16) {
                        for t in [NSEvent.EventType.keyDown, .keyUp] {
                            if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: w.windowNumber, context: nil, characters: chars,
                                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) { NSApp.postEvent(e, atStart: false) }
                        }
                    }
                    let state = {
                        let f = bar.subviews.compactMap { $0 as? NSTextField }.first
                        log("editor=\(f != nil) value=\(f?.stringValue ?? "-") frame=\(f?.frame ?? .zero) fr=\(w.firstResponder.map { String(describing: type(of: $0)) } ?? "nil") key=\(w.isKeyWindow)")
                    }
                    state()
                    key(String(UnicodeScalar(NSDownArrowFunctionKey)!), 125)
                    key("\r", 36)
                    let loc = bar.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
                    if let e = NSEvent.mouseEvent(with: .rightMouseDown, location: loc, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                        bar.rightMouseDown(with: e)
                    }
                    log("menu returned"); state()
                    for d in [0.1, 0.5] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { state() } }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { for ch in "Work" { key(String(ch), 0) } }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { state() }
                    }
                case "settings": SettingsWindowController.shared.present()
                case "settings-text": SettingsWindowController.shared.present(.text)
                case "settings-shortcuts": SettingsWindowController.shared.present(.shortcuts)
                case "settings-aliases": SettingsWindowController.shared.present(.aliases)
                case "settings-preferences": SettingsWindowController.shared.present(.preferences)
                default:
                    if action.hasPrefix("later-keys:") {
                        // Same as keys:, once something async (e.g. the git branch list) has had time to open.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            guard let w = NSApp.keyWindow else { return }
                            for ch in action.dropFirst(11) {
                                let chars = ch == "⏎" ? "\r" : String(ch)
                                if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                            windowNumber: w.windowNumber, context: nil, characters: chars,
                                                            charactersIgnoringModifiers: chars, isARepeat: false, keyCode: ch == "⏎" ? 36 : 0) {
                                    w.sendEvent(e)
                                }
                            }
                        }
                    }
                    if action.hasPrefix("keys:"), let w = NSApp.keyWindow ?? c.window {
                        // Synthesize real key events (exercises keyDown + menu key equivalents).
                        for ch in action.dropFirst(5) {
                            let isReturn = ch == "⏎"
                            let chars = isReturn ? "\r" : String(ch)
                            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                        windowNumber: w.windowNumber, context: nil, characters: chars,
                                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: isReturn ? 36 : 0) {
                                w.sendEvent(e)
                            }
                        }
                    }
                    if action == "cmd-delete", let w = NSApp.keyWindow ?? c.window,
                       let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: w.windowNumber,
                                                context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51) {
                        w.sendEvent(e)   // ⌘⌫
                    }
                    if action.hasPrefix("cmdkey:"), let w = NSApp.keyWindow ?? c.window {
                        let k = String(action.dropFirst(7))
                        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                                                    windowNumber: w.windowNumber, context: nil, characters: k,
                                                    charactersIgnoringModifiers: k, isARepeat: false, keyCode: 2) {
                            NSApp.sendEvent(e)
                        }
                    }
                    if action.hasPrefix("hover-link:") || action.hasPrefix("cmd-hover-link:") {
                        // hover-link:<col>:<row> — the pointer moves onto a screen cell (⌘ held, for cmd-hover-link); prints the link found there.
                        let cmd = action.hasPrefix("cmd-")
                        let n = action.dropFirst(cmd ? 15 : 11).split(separator: ":").compactMap { Double($0) }
                        if n.count == 2 {
                            pane.updateLinkHover(NSPoint(x: pane.padX + (n[0] + 0.5) * pane.fonts.cellW,
                                                         y: pane.padTop + (n[1] + 0.5) * pane.fonts.cellH), cmd: cmd)
                            print("link: \(pane.hoverURL.map { "\($0.url.absoluteString) cols \($0.start)-\($0.end) rows \($0.rows.map { "\($0.start)-\($0.end)" }.joined(separator: ",")) · \($0.opener)" } ?? "none")")
                        }
                    }
                    if action.hasPrefix("click:") || action.hasPrefix("click-input:") || action.hasPrefix("cmd-click:"), let w = c.window {
                        // click:<col>:<row> — a plain single click on a screen cell (cmd-click: with ⌘).
                        // click-input:<col> — the same on the first row of an agent's input box.
                        let flags: NSEvent.ModifierFlags = action.hasPrefix("cmd-click:") ? [.command] : []
                        var n = action.dropFirst(action.hasPrefix("click-input:") ? 12 : flags.isEmpty ? 6 : 10).split(separator: ":").compactMap { Double($0) }
                        if action.hasPrefix("click-input:"), let b = pane.terminal.currentBlock, let rows = pane.terminal.agentInputRows(b) {
                            n.append(Double(rows.lowerBound - pane.terminal.screenTopAbs))
                        }
                        if n.count == 2 {
                            let p = NSPoint(x: pane.padX + (n[0] + 0.5) * pane.fonts.cellW, y: pane.padTop + (n[1] + 0.5) * pane.fonts.cellH)
                            let loc = pane.convert(p, to: nil)
                            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                                if let e = NSEvent.mouseEvent(with: type, location: loc, modifierFlags: flags, timestamp: 0, windowNumber: w.windowNumber,
                                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                                    if type == .leftMouseDown { pane.mouseDown(with: e) } else { pane.mouseUp(with: e) }
                                }
                            }
                        }
                    }
                    if action == "print-blocks" {
                        let list = pane.selectedBlocks.map(\.command)
                        FileHandle.standardError.write("blocks: selected=\(list) bar=\(pane.selectionBar != nil) visible=\(pane.terminal.blocks.filter { $0.state == .finished }.map(\.command))\n".data(using: .utf8)!)
                    }
                    if action == "block-copy" { pane.copyBlockOutput(nil) }
                    if action == "print-clipboard" { FileHandle.standardError.write("clipboard: \(String(reflecting: AgentChats.clipboard.string(forType: .string) ?? ""))\n".data(using: .utf8)!) }
                    if action == "send-menu" || action.hasPrefix("send-menu-run:") {
                        // The send menu for the selected commands: prints its items, or runs the one starting with the given title.
                        let text = pane.selectedBlocks.isEmpty ? pane.targetBlock.map { pane.blockText($0, includeCommand: true) } ?? "" : pane.selectedTranscript
                        let items = AgentChats.menu(sending: text, from: pane).items
                        FileHandle.standardError.write("send-menu: \(items.map { ($0.isSeparatorItem ? "---" : $0.title) + ($0.isEnabled ? "" : " [off]") })\n".data(using: .utf8)!)
                        if action.hasPrefix("send-menu-run:"), let item = items.first(where: { $0.title.hasPrefix(action.dropFirst(14)) }), let a = item.action {
                            NSApp.sendAction(a, to: item.target, from: item)
                        }
                    }
                    if action.hasPrefix("send-dropdown-mark:") {
                        // The send menu as it's really shown (Solanum's dropdown), with the row ending in the given title
                        // highlighted as the pointer would: prints which tab is marked as where the text would go.
                        pane.showSendMenu(for: pane.targetBlock.map { [$0] } ?? [], at: NSPoint(x: 40, y: 40))
                        ThemedDropdown.devHighlight(String(action.dropFirst(19)))
                        let marked = c.columns.compactMap { $0.tabBar.sendTarget?.customTitle }
                        FileHandle.standardError.write("send-dropdown: marked=\(marked)\n".data(using: .utf8)!)
                        ThemedDropdown.dismissCurrent()
                        let after = c.columns.compactMap { $0.tabBar.sendTarget?.customTitle }
                        FileHandle.standardError.write("send-dropdown: after closing marked=\(after)\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("send-menu-mark:") {
                        // As highlighting the send menu's item ending in the given title does.
                        let menu = AgentChats.menu(sending: "", from: pane)
                        pane.devSendMenu = menu
                        AgentChats.devMark(menu, title: String(action.dropFirst(15)))
                    }
                    if action.hasPrefix("send-menu-png:") {
                        // Draws the send menu's item titles, chips and all, to a file (a real menu can't be snapshotted).
                        let items = AgentChats.menu(sending: "", from: pane).items.filter { !$0.isSeparatorItem }
                        let image = NSImage(size: NSSize(width: 420, height: 26 * items.count + 8), flipped: true) { r in
                            NSColor.white.setFill()
                            r.fill()
                            for (i, item) in items.enumerated() {
                                let title = item.attributedTitle ?? NSAttributedString(string: item.title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
                                title.draw(at: NSPoint(x: 30, y: 8 + 26 * i))
                                item.image?.draw(in: NSRect(x: 10, y: 9 + 26 * i, width: 14, height: 14), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                            }
                            return true
                        }
                        // At 2x, as on a Retina screen.
                        if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width) * 2, pixelsHigh: Int(image.size.height) * 2, bitsPerSample: 8,
                                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
                            rep.size = image.size
                            NSGraphicsContext.saveGraphicsState()
                            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                            image.draw(in: NSRect(origin: .zero, size: image.size))
                            NSGraphicsContext.restoreGraphicsState()
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(action.dropFirst(14))))
                        }
                    }
                    if action == "send-menu-real" || action.hasPrefix("send-menu-real:"), let w = pane.window {
                        // The real menu, stepped down with posted keys: prints what's highlighted and marked after each, then closes.
                        // With a path, also writes the menu's window with each of the first two chats highlighted (<path>-<n>.png).
                        let shots = action.hasPrefix("send-menu-real:") ? String(action.dropFirst(15)) : nil
                        for (n, delay) in [0.9, 1.5].enumerated() {
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                                guard let shots else { return }
                                for other in NSApp.windows where other !== w && other.isVisible && String(describing: type(of: other)).contains("Menu") {
                                    guard let v = other.contentView?.superview ?? other.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                                    v.cacheDisplay(in: v.bounds, to: rep)
                                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(shots)-\(n).png"))
                                }
                            }
                        }
                        NSApp.activate(ignoringOtherApps: true)
                        w.makeKeyAndOrderFront(nil)
                        func report() {
                            let marked = c.columns.compactMap { $0.tabBar.sendTarget?.customTitle }
                            FileHandle.standardError.write("send-menu-real: highlighted=\(pane.devSendMenu?.highlightedItem?.title ?? "-") marked=\(marked) unpainted=\(c.columns.contains { $0.tabBar.needsDisplay })\n".data(using: .utf8)!)
                        }
                        for (n, delay) in [0.5, 1.0].enumerated() {
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                                if n == 0 { report() }
                                let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
                                if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                            context: nil, characters: down, charactersIgnoringModifiers: down, isARepeat: false, keyCode: 125) { NSApp.postEvent(e, atStart: false) }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: report)
                            }
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { pane.devSendMenu?.cancelTrackingWithoutAnimation() }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.3, execute: report)
                        // From a timer: a menu opened in a main-queue block would hold the queue, and the reports above, until it closes.
                        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: false) { _ in pane.showSendMenu(for: pane.targetBlock.map { [$0] } ?? [], at: NSPoint(x: 40, y: 80)) }
                    }
                    if action.hasPrefix("print-context-menu:") {
                        // print-context-menu:<col>:<row> — what a right-click on a screen cell offers.
                        let n = action.dropFirst(19).split(separator: ":").compactMap { Double($0) }
                        if n.count == 2, let w = c.window,
                           let e = NSEvent.mouseEvent(with: .rightMouseDown, location: pane.convert(NSPoint(x: pane.padX + (n[0] + 0.5) * pane.fonts.cellW, y: pane.padTop + (n[1] + 0.5) * pane.fonts.cellH), to: nil),
                                                      modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                            let items = pane.contextMenu(for: e)?.items ?? []
                            FileHandle.standardError.write("context-menu: \(items.filter { !$0.isSeparatorItem }.map { $0.title + ($0.submenu.map { " > \($0.items.map(\.title))" } ?? "") })\n".data(using: .utf8)!)
                        }
                    }
                    if action.hasPrefix("bar-press:") { pane.selectionBar?.devPress(String(action.dropFirst(10))) }
                    if action == "press-copy-pill", let button = pane.blockCopyButton, let w = pane.window {
                        // A real press and release on "Copy output".
                        let loc = pane.convert(NSPoint(x: button.rect.midX, y: button.rect.midY), to: nil)
                        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                            if let e = NSEvent.mouseEvent(with: type, location: loc, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                          context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                                if type == .leftMouseDown { pane.mouseDown(with: e) } else { pane.mouseUp(with: e) }
                            }
                        }
                    }
                    if action == "press-send-pill", let button = pane.blockSendButton, let w = pane.window {
                        // A real press on "Send to chat"; its menu reports what it offers, then closes.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            FileHandle.standardError.write("pill-menu: \(pane.devSendMenu?.items.map(\.title) ?? [])\n".data(using: .utf8)!)
                            pane.devSendMenu?.cancelTrackingWithoutAnimation()
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { pane.devSendMenu?.cancelTrackingWithoutAnimation() }
                        let loc = pane.convert(NSPoint(x: button.rect.midX, y: button.rect.midY), to: nil)
                        if let e = NSEvent.mouseEvent(with: .leftMouseDown, location: loc, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                      context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { pane.mouseDown(with: e) }
                    }
                    if action == "print-screen" {
                        let t = pane.terminal
                        let rows = (0..<t.rows).map { t.screen[$0].text() }.enumerated().filter { !$0.element.trimmingCharacters(in: .whitespaces).isEmpty }
                        FileHandle.standardError.write(("screen (cursor row \(t.cursorY), alt \(t.usingAlt)):\n" + rows.map { "\($0.offset): \($0.element)" }.joined(separator: "\n") + "\n").data(using: .utf8)!)
                    }
                    if action == "print-turns" {
                        // The agent turns found, and each bottom line's first cell (its character and background).
                        let t = pane.terminal
                        let turns = t.blocks.flatMap { t.agentTurns(in: $0) }.map { "\($0.index):\($0.promptLine)-\($0.promptEnd)..\($0.end)" }
                        let rows = (max(t.firstAbs, t.lastAbs - 12)...t.lastAbs).map { a -> String in
                            guard let l = t.line(abs: a), let c = l.cells.first else { return "\(a): -" }
                            return "\(a): \(String(Character(Unicode.Scalar(c.ch) ?? " "))) bg=\(c.bg) len=\(l.trimmedLength) \(l.text().prefix(30))"
                        }
                        FileHandle.standardError.write("turns: \(turns) agentBlock=\(t.blocks.last?.isAgentSession ?? false) selected=\(pane.selectedBlock?.command ?? "-") last=\(t.lastAbs) cursor=\(t.cursorAbs) box=\(t.blocks.last.flatMap { t.agentInputBoxTop($0) }.map(String.init) ?? "-")\n\(rows.joined(separator: "\n"))\n".data(using: .utf8)!)
                    }
                    if action == "print-agent-tail" {
                        let tail = (max(pane.terminal.firstAbs, pane.terminal.lastAbs - 30)...pane.terminal.lastAbs).compactMap { pane.terminal.line(abs: $0)?.text() }.filter { !$0.isEmpty }
                        FileHandle.standardError.write("agent=\(pane.agent?.summary ?? "none") paste-waiting=\(pane.chatPaste != nil) bracketed=\(pane.terminal.bracketedPaste)\ntail: \(tail.suffix(12).joined(separator: " | "))\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("set-pin:") { c.activeTab?.pinnedFolder = (pane.fileSystem, String(action.dropFirst(8))) }
                    if action == "print-tab-files" {
                        let tabs = c.allTabs.map { t in
                            "[\(t === c.activeTab ? "*" : "")\(t.showsTerminal ? "term" : "file") \(t.editors.map { $0.displayName + ":\($0.devCaretLine)" }) showing \(t.editor?.displayName ?? "-")]"
                        }
                        FileHandle.standardError.write("tab-files: \(tabs.joined(separator: " "))\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("edit:"), let f = c.tabBar.subviews.compactMap({ $0 as? NSTextField }).first {
                        // Types into the open tab/group name editor and commits it by moving focus away.
                        f.stringValue = String(action.dropFirst(5))
                        c.window?.makeFirstResponder(pane)
                    }
                    if action.hasPrefix("later-edit:") {
                        // Same as edit:, but after a paced tabbar-drag has finished.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak c] in
                            guard let c, let f = c.tabBar.subviews.compactMap({ $0 as? NSTextField }).first else { return }
                            f.stringValue = String(action.dropFirst(11))
                            c.window?.makeFirstResponder(pane)
                        }
                    }
                    if action.hasPrefix("tabbar-drag:") || action.hasPrefix("tabbar-drag-hold:") || action.hasPrefix("chip-drag"), let w = c.window {
                        // tabbar-drag:<x1>:<x2> — press at x1 (points) in the tab bar, drag in steps to x2, release.
                        // tabbar-drag-hold: stops before releasing, to capture the drag in progress.
                        // chip-drag:<x2> / chip-drag-hold:<x2> — the same, starting on the first group chip.
                        let hold = action.hasPrefix("tabbar-drag-hold:") || action.hasPrefix("chip-drag-hold:")
                        var n = action.split(separator: ":").dropFirst().compactMap { Double($0) }
                        if action.hasPrefix("chip-drag"), let chip = c.tabBar.firstChipRect { n.insert(Double(chip.midX), at: 0) }
                        let bar = c.tabBar
                        bar.layoutSubtreeIfNeeded()
                        func send(_ type: NSEvent.EventType, _ x: Double) {
                            let loc = bar.convert(NSPoint(x: x, y: bar.bounds.midY), to: nil)
                            if let e = NSEvent.mouseEvent(with: type, location: loc, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                          context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                                switch type {
                                case .leftMouseDown: bar.mouseDown(with: e)
                                case .leftMouseDragged: bar.mouseDragged(with: e); bar.layoutSubtreeIfNeeded()
                                default: bar.mouseUp(with: e)
                                }
                            }
                        }
                        if n.count == 2 {
                            // One event per run-loop pass, like real input, so work queued by mouseDown (focus) runs first.
                            send(.leftMouseDown, n[0])
                            for i in 1...21 {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02 * Double(i)) {
                                    if i <= 20 { send(.leftMouseDragged, n[0] + (n[1] - n[0]) * Double(i) / 20) } else if !hold { send(.leftMouseUp, n[1]) }
                                }
                            }
                        }
                    }
                    if action.hasPrefix("select-tab:"), let i = Int(action.dropFirst(11)) { c.select(index: i) }
                    if action == "print-agents-dot" {
                        let tabs = c.allTabs.map { t in "\(t === c.activeTab ? "*" : "")\(t.title)\(t.attention == nil ? "" : "(lit)")" }
                        FileHandle.standardError.write("\(c.rootView.sidebar.devAgentsDot) tabs: \(tabs.joined(separator: ", "))\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("open-devssh-file-tab:") {
                        // A file "over ssh" to this Mac (see RemoteSession.init(devLocal:)), with a link this slow.
                        let sock = NSTemporaryDirectory() + "solanum-devssh-socket"
                        FileManager.default.createFile(atPath: sock, contents: nil)
                        let session = RemoteSession(devLocal: sock, latency: 0.15)
                        c.focused.addFileTab(FileEditorView(fs: session, path: String(action.dropFirst(21))))
                    }
                    if action.hasPrefix("open-slow-file-tab:") {
                        c.focused.addFileTab(FileEditorView(fs: DevSlowFileSystem.shared, path: String(action.dropFirst(19))))
                    }
                    if action.hasPrefix("lost-notice:") { pane.devShowLostNotice(host: "sjain@box", command: String(action.dropFirst(12))) }
                    if action == "notice-reconnect" { pane.devLostNotice?.devPressButton() }
                    if action == "notice-close" { pane.devLostNotice?.dismiss() }
                    if action == "print-lost" { FileHandle.standardError.write("lost: \(pane.devLostState)\n".data(using: .utf8)!) }
                    if action.hasPrefix("notice-secret:") { pane.devLostNotice?.devSubmitSecret(String(action.dropFirst(14))) }
                    if action == "print-notice" {
                        let n = pane.devLostNotice
                        FileHandle.standardError.write("notice: \(n.map { "\($0.devTitle.debugDescription) field=\($0.devHasSecretField) shown=\($0.superview != nil)" } ?? "none")\n".data(using: .utf8)!)
                    }
                    if action == "print-sidebar-rows" { FileHandle.standardError.write("sidebar rows: \(c.rootView.sidebar.devRowsState)\n".data(using: .utf8)!) }
                    if action.hasPrefix("tab-drop:") || action.hasPrefix("tab-drop-hold:"), let w = c.window {
                        // tab-drop:<i>:<fx>:<fy> — press on tab i of the focused column's strip, drag to (fx, fy) as
                        // fractions of the window, release. tab-drop-hold: stops before releasing (to see the preview).
                        let hold = action.hasPrefix("tab-drop-hold:")
                        let n = action.split(separator: ":").dropFirst().compactMap { Double($0) }
                        let bar = c.tabBar
                        bar.layoutSubtreeIfNeeded()
                        if n.count == 3, let line = bar.layoutSummary.split(separator: "\n").first(where: { $0.hasPrefix("tab\(Int(n[0])) ") }),
                           let xs = line.split(separator: "=").last?.split(separator: "-").compactMap(Double.init), xs.count == 2 {
                            let start = bar.convert(NSPoint(x: (xs[0] + xs[1]) / 2, y: bar.bounds.midY), to: nil)
                            let root = c.rootView
                            let end = root.convert(NSPoint(x: root.bounds.width * n[1], y: root.bounds.height * n[2]), to: nil)
                            func send(_ type: NSEvent.EventType, _ loc: NSPoint) {
                                guard let e = NSEvent.mouseEvent(with: type, location: loc, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
                                switch type {
                                case .leftMouseDown: bar.mouseDown(with: e)
                                case .leftMouseDragged: bar.mouseDragged(with: e)
                                default: bar.mouseUp(with: e)
                                }
                            }
                            send(.leftMouseDown, start)
                            for k in 1...21 {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02 * Double(k)) {
                                    let t = Double(k) / 20
                                    let pt = NSPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                                    if k <= 20 { send(.leftMouseDragged, pt) } else if !hold { send(.leftMouseUp, end) }
                                }
                            }
                        }
                    }
                    if action.hasPrefix("open-file-tab:") {
                        c.focused.addFileTab(FileEditorView(fs: LocalFileSystem.shared, path: String(action.dropFirst(14))))
                    }
                    if action.hasPrefix("open-diff:") { c.activeTab?.openFile(LocalFileSystem.shared, String(action.dropFirst(10)), mode: .diff) }
                    if action.hasPrefix("hover-at:"), let w = c.window, let content = w.contentView {
                        // hover-at:<x>:<y> — the pointer over that point of the window (points from its top left), as the
                        // view there sees it: entering it, then moving in it. Prints which view that is.
                        let f = action.dropFirst(9).split(separator: ":").compactMap { Double($0) }
                        if f.count == 2 {
                            let p = NSPoint(x: f[0], y: content.bounds.height - f[1])
                            if let v = content.hitTest(p) {
                                FileHandle.standardError.write("hover on \(type(of: v))\n".data(using: .utf8)!)
                                for type in [NSEvent.EventType.mouseEntered, .mouseMoved] {
                                    let e = type == .mouseMoved
                                        ? NSEvent.mouseEvent(with: .mouseMoved, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                             context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
                                        : NSEvent.enterExitEvent(with: .mouseEntered, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                                 context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)
                                    if let e { type == .mouseMoved ? v.mouseMoved(with: e) : v.mouseEntered(with: e) }
                                }
                            }
                        }
                    }
                    if action.hasPrefix("pointer-audit:"), let w = c.window, let content = w.contentView, let root = content.superview ?? Optional(content) {
                        // pointer-audit:<x>:<y> — every view whose tracking areas or cursor rects take in that point of the
                        // window (points from its top left), as AppKit would see them in the key window (a headless run's
                        // window never is, so they never fire by themselves), then sends each the events a pointer moving
                        // there brings (moved, cursor update), and the first responder its mouse-moved: with
                        // SOLANUM_DEBUG_CURSOR=1, any of them setting the pointer is logged.
                        let f = action.dropFirst(14).split(separator: ":").compactMap { Double($0) }
                        if f.count == 2 {
                            let p = NSPoint(x: f[0], y: content.isFlipped ? f[1] : content.bounds.height - f[1])
                            let wp = content.convert(p, to: nil)
                            let top = root.hitTest(root.convert(wp, from: nil))
                            func say(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
                            say("pointer-audit: at \(Int(f[0])),\(Int(f[1])) (window \(Int(wp.x)),\(Int(wp.y)), flipped \(content.isFlipped)) hit \(top.map { String(describing: type(of: $0)) } ?? "-")")
                            var found: [(NSView, NSTrackingArea)] = []
                            func walk(_ v: NSView, hiddenAbove: Bool) {
                                let hidden = hiddenAbove || v.isHidden
                                let vp = v.convert(wp, from: nil)
                                for t in v.trackingAreas {
                                    let r = t.options.contains(.inVisibleRect) ? v.visibleRect : t.rect
                                    if r.contains(vp), !hidden { found.append((v, t)) }
                                }
                                let canvas = (v as? PageCanvas)?.usesCursorRects == true
                                // A canvas's cursor rects stay in its bounds (PageCanvas.resetCursorRects).
                                if !hidden, (canvas ? v.visibleRect.intersection(v.bounds) : v.visibleRect).contains(vp), canvas || v.responds(to: #selector(NSView.resetCursorRects)) && type(of: v).instanceMethod(for: #selector(NSView.resetCursorRects)) != NSView.instanceMethod(for: #selector(NSView.resetCursorRects)), !(v is NSTextView), !(v is NSClipView) {
                                    say("  cursor rects possible: \(type(of: v)) \(canvas ? "(PageCanvas)" : "")")
                                }
                                v.subviews.forEach { walk($0, hiddenAbove: hidden) }
                            }
                            walk(root, hiddenAbove: false)
                            for (v, t) in found {
                                let owner = t.owner.map { String(describing: type(of: $0)) } ?? "-"
                                let r = v.convert(t.options.contains(.inVisibleRect) ? v.visibleRect : t.rect, to: nil)
                                say("  tracking: view \(type(of: v)) owner \(owner) opts \(t.options.rawValue) moved=\(t.options.contains(.mouseMoved)) cursor=\(t.options.contains(.cursorUpdate)) rect=\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))")
                            }
                            let e = NSEvent.mouseEvent(with: .mouseMoved, location: wp, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
                            for (_, t) in found {
                                guard let o = t.owner as? NSResponder, !(o is WKWebView) else { continue }
                                say("  -> \(type(of: o)) moved/cursorUpdate")
                                if t.options.contains(.mouseMoved) { o.mouseMoved(with: e) }
                                if t.options.contains(.cursorUpdate) { o.cursorUpdate(with: e) }
                            }
                            if let fr = w.firstResponder, !(fr is WKWebView) {
                                say("  -> first responder \(type(of: fr)) mouseMoved")
                                fr.mouseMoved(with: e)
                            }
                        }
                    }
                    if action.hasPrefix("pointer-slide:"), let w = c.window, let content = w.contentView {
                        // pointer-slide:<x1>:<x2>:<y> — a pointer moving slowly from x1 to x2, a point at a time, as events through
                        // the application's own queue (so AppKit's tracking areas and monitors see them too). Prints each
                        // place; with SOLANUM_DEBUG_CURSOR=1 every pointer set on the way is logged after it.
                        let f = action.dropFirst(14).split(separator: ":").compactMap { Double($0) }
                        if f.count == 3 {
                            for (i, x) in stride(from: f[0], through: f[1], by: 1).enumerated() {
                                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.04) {
                                    let wp = content.convert(NSPoint(x: x, y: content.isFlipped ? f[2] : content.bounds.height - f[2]), to: nil)
                                    FileHandle.standardError.write("slide \(Int(x)) key=\(w.isKeyWindow)\n".data(using: .utf8)!)
                                    if let e = NSEvent.mouseEvent(with: .mouseMoved, location: wp, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                  windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) {
                                        NSApp.postEvent(e, atStart: false)
                                    }
                                }
                            }
                        }
                    }
                    if action.hasPrefix("junction-drag:") {
                        // junction-drag:<x>:<y>:<dx>:<dy> — the meeting point of dividers nearest that point of the window (points
                        // from its top left) dragged that far.
                        let f = action.dropFirst(14).split(separator: ":").compactMap { Double($0) }
                        if f.count == 4 { c.rootView.devDragJunction(at: NSPoint(x: f[0], y: f[1]), by: NSSize(width: f[2], height: f[3])) }
                    }
                    if action.hasPrefix("click-at:"), let w = c.window, let content = w.contentView {
                        // click-at:<x>:<y> — a press and release at that point of the window (points from its top left).
                        let f = action.dropFirst(9).split(separator: ":").compactMap { Double($0) }
                        if f.count == 2 {
                            let p = NSPoint(x: f[0], y: content.bounds.height - f[1])
                            if let v = content.hitTest(p) {
                                FileHandle.standardError.write("click on \(type(of: v))\n".data(using: .utf8)!)
                                // A button's own press waits for a real release (its tracking loop): clicked as a click is.
                                if let button = v as? NSButton { button.performClick(nil); return }
                                // A web page's click is the application's current event, as a real one is (PageWebView takes
                                // the keyboard only from the user's click), and is handled as a key window handles one: the
                                // view takes the keyboard if it will, then gets the press. (A headless window is never key,
                                // and AppKit's own handling would take the press as the one that only brings it forward.)
                                var inWeb: NSView? = v
                                while let x = inWeb, !(x is WKWebView) { inWeb = x.superview }
                                if inWeb != nil {
                                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                                        guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                         windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
                                        NSApp.postEvent(e, atStart: true)
                                        guard let got = NSApp.nextEvent(matching: type == .leftMouseDown ? .leftMouseDown : .leftMouseUp, until: .distantPast,
                                                                        inMode: .default, dequeue: true) else { continue }
                                        if type == .leftMouseDown {
                                            if w.firstResponder !== v, v.acceptsFirstResponder { w.makeFirstResponder(v) }
                                            v.mouseDown(with: got)
                                        } else { v.mouseUp(with: got) }
                                    }
                                    return
                                }
                                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                                    if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                                  context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                                        type == .leftMouseDown ? v.mouseDown(with: e) : v.mouseUp(with: e)
                                    }
                                }
                            }
                        }
                    }
                    if action.hasPrefix("status-hover:"), let x = Double(action.dropFirst(13)), let w = c.window {
                        // The pointer over the window's first status bar at x (points from its left).
                        let bar = c.rootView.statusBar
                        let at = bar.convert(NSPoint(x: CGFloat(x), y: bar.bounds.midY), to: nil)
                        if let e = NSEvent.mouseEvent(with: .mouseMoved, location: at, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                      context: nil, eventNumber: 0, clickCount: 0, pressure: 0) { bar.mouseMoved(with: e) }
                    }
                    if action.hasPrefix("open-file:") { c.activeTab?.openFile(LocalFileSystem.shared, String(action.dropFirst(10))) }
                    if action.hasPrefix("open-preview:") { c.activeTab?.openFile(LocalFileSystem.shared, String(action.dropFirst(13)), mode: .preview) }
                    if action == "format-file" { c.activeTab?.editor?.formatDocument(nil) }
                    if action == "ctrl-backtick" || action == "ctrl-shift-backtick" {
                        // The menu's key equivalent, as pressing it would find it.
                        let shift = action.contains("shift")
                        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.control, .shift] : [.control],
                                                    timestamp: 0, windowNumber: c.window?.windowNumber ?? 0, context: nil,
                                                    characters: shift ? "~" : "`", charactersIgnoringModifiers: "`", isARepeat: false, keyCode: 50) {
                            let took = NSApp.mainMenu?.performKeyEquivalent(with: e) == true; if c.window?.isKeyWindow != true { shift ? c.previousInProject(nil) : c.nextInProject(nil) }; FileHandle.standardError.write("menu took it: \(took), on tab \(c.focused.activeIndex) \(c.focused.activeTab?.customTitle ?? "-")\n".data(using: .utf8)!)
                        }
                    }
                    if action == "log-menu" || action.hasPrefix("log-menu:") {
                        c.activeTab?.editor?.devLogMenu(run: action.hasPrefix("log-menu:") ? String(action.dropFirst(9)) : nil)
                    }
                    if action.hasPrefix("editor-lost-bar:") {
                        c.activeTab?.editor?.devShowLostBar(host: String(action.dropFirst(16)))
                        c.activeTab?.editor?.layoutSubtreeIfNeeded()
                        let f = c.activeTab?.editor?.devLostBar?.frame ?? .zero
                        FileHandle.standardError.write("lost bar: \(f) in \(c.activeTab?.editor?.bounds ?? .zero)\n".data(using: .utf8)!)
                    }
                    if action == "print-deleted" {
                        FileHandle.standardError.write("deleted: \(c.activeTab?.editor?.devIsDeleted == true) title \(c.activeTab?.title ?? "-")\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("editor-edge-drag:") {
                        let n = action.dropFirst(17).split(separator: ":").compactMap { Double($0) }
                        if n.count == 2 { c.activeTab?.editor?.devEdgeDrag(fraction: CGFloat(n[0]), seconds: n[1]) }
                    }
                    if action == "editor-end" { c.activeTab?.editor?.devScrollToEnd() }
                    if action == "editor-tail" { c.activeTab?.editor?.devToggleTail() }
                    if action.hasPrefix("editor-scroll-steps:") || action.hasPrefix("editor-live-steps:") {
                        let v = action.split(separator: ":").dropFirst().compactMap { Double($0) }
                        if v.count == 2 { c.activeTab?.editor?.devScrollSteps(Int(v[0]), CGFloat(v[1]), live: action.hasPrefix("editor-live")) }
                    }
                    if action == "display-time" {
                        let a = Date()
                        if let v = c.window?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                            v.layoutSubtreeIfNeeded()
                            v.cacheDisplay(in: v.bounds, to: rep)
                        }
                        FileHandle.standardError.write("display: \(Int(Date().timeIntervalSince(a) * 1000)) ms\n".data(using: .utf8)!)
                    }
                    if action == "hang-watch" {
                        // Prints each stall of the main thread past 250 ms, as it ends.
                        var last = Date()
                        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
                            let gap = Date().timeIntervalSince(last)
                            if gap > 0.25 { FileHandle.standardError.write("hang: \(Int(gap * 1000)) ms at \(Date().timeIntervalSince1970)\n".data(using: .utf8)!) }
                            last = Date()
                        }
                    }
                    if action == "print-time" { FileHandle.standardError.write("time: \(Date().timeIntervalSince1970)\n".data(using: .utf8)!) }
                    if action.hasPrefix("log-select:") { c.activeTab?.editor?.devSelect(String(action.dropFirst(11))) }
                    if action.hasPrefix("log-marker-text:") { LogColorMenu.devMarkerText = String(action.dropFirst(16)) }
                    if action.hasPrefix("log-import:") { c.activeTab?.editor?.devImportLogFormat(String(action.dropFirst(11))) }
                    if action == "print-log-format" {
                        FileHandle.standardError.write("log format: \(c.activeTab?.editor?.devLogFormatName ?? "none")\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("open-status:") { c.activeTab?.openFile(LocalFileSystem.shared, String(action.dropFirst(12)), mode: .status) }
                    if action.hasPrefix("status-click:") { c.activeTab?.editor?.devStatusView?.devClick(String(action.dropFirst(13))) }
                    if action.hasPrefix("graph-changes:"), let r = Int(action.dropFirst(14)) { c.activeTab?.editor?.devGraphView?.devViewChanges(r) }
                    if action.hasPrefix("status-open:") { c.activeTab?.editor?.devStatusView?.devOpen(String(action.dropFirst(12))) }
                    if action.hasPrefix("git-action:") {
                        // git-action:<name>[:<path>], as the Git Changes page's buttons and links.
                        let f = action.dropFirst(11).split(separator: ":", maxSplits: 1).map(String.init)
                        c.activeTab?.editor?.devStatusView?.devAction(f[0], f.count > 1 ? f[1] : nil)
                    }
                    if action.hasPrefix("git-message:") { c.activeTab?.editor?.devStatusView?.devCommitBox.text.string = String(action.dropFirst(12)) }
                    if action.hasPrefix("git-press:") { c.activeTab?.editor?.devStatusView?.devCommitBox.devPress(String(action.dropFirst(10))) }
                    if action == "print-git-box" {
                        FileHandle.standardError.write("git box: \(c.activeTab?.editor?.devStatusView?.devCommitBox.devState ?? "-")\n".data(using: .utf8)!)
                    }
                    if action == "status-all" { c.activeTab?.editor?.devStatusView?.devToggleAll() }
                    if action.hasPrefix("worktree-") {
                        // worktree-new:<branch>, worktree-show:<name>, worktree-remove:<name>, worktree-tab:<name>
                        let f = action.dropFirst(9).split(separator: ":", maxSplits: 1).map(String.init)
                        if f.count == 2 { c.activeTab?.editor?.devStatusView?.devWorktree(f[0], f[1]) }
                    }
                    if action == "print-worktrees" {
                        let ed = c.activeTab?.editor
                        FileHandle.standardError.write("worktrees: \(ed?.displayName ?? "-") | \(ed?.devStatusView?.devWorktrees ?? "-") | tabs=\(c.tabs.count)\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("open-graph:") { c.activeTab?.openFile(LocalFileSystem.shared, String(action.dropFirst(11)), mode: .graph) }
                    if action.hasPrefix("hover-graph:"), let row = Int(action.dropFirst(12)) { c.activeTab?.editor?.devHoverGraph(row) }
                    if let g = c.activeTab?.editor?.devGraphView {
                        if action.hasPrefix("graph-type:") { g.devToolbar.devType(String(action.dropFirst(11))) }
                        if action.hasPrefix("graph-press:") { g.devToolbar.devPress(String(action.dropFirst(12))) }
                        if action.hasPrefix("graph-click:") { g.devToolbar.devClick(String(action.dropFirst(12))) }
                        if action.hasPrefix("graph-path:") { g.devToolbar.devPath(String(action.dropFirst(11))) }
                        if action.hasPrefix("graph-menu-run:") { ThemedDropdown.devRun(String(action.dropFirst(15))) }
                        if action.hasPrefix("graph-branch:") { g.devBranchList.devPick(String(action.dropFirst(13))) }
                        if action.hasPrefix("graph-branch-filter:") { g.devBranchList.devFilter(String(action.dropFirst(20))) }
                        if action == "print-graph" {
                            FileHandle.standardError.write("graph: \(g.devRowCount) rows, filters \(g.devToolbar.devButtons), list \(g.devBranchList.devTitles.prefix(12))\n".data(using: .utf8)!)
                        }
                    }
                    if action == "toggle-terminal" { c.activeTab?.toggleTerminal() }
                    if action.hasPrefix("strip-scroll:"), let x = Double(action.dropFirst(13)) { c.activeTab?.editorArea.strip.scroll(by: CGFloat(x)) }
                    if action.hasPrefix("strip-activate:"), let i = Int(action.dropFirst(15)) { c.activeTab?.activateEditor(i) }
                    if action.hasPrefix("strip-arrow:"), let d = Int(action.dropFirst(12)) { c.activeTab?.editorArea.strip.slide(d) }
                    if action == "print-strip-scroll", let st = c.activeTab?.editorArea.strip { print("strip: \(st.devScrollState)") }
                    if action == "restore-prompt" { (NSApp.delegate as? AppDelegate)?.offerRestore(SessionState(windows: [c.sessionState])) }
                    if action == "editor-drag-out", let tab = c.activeTab, let ed = tab.editor {
                        // Drags the active file's sub-tab onto the middle of the focused column's tab strip and drops it.
                        let bar = c.tabBar
                        c.editorDragOver(ed, from: tab, at: bar.convert(NSPoint(x: bar.bounds.midX, y: bar.bounds.midY), to: nil))
                        c.performEditorDrop()
                    }
                    if action.hasPrefix("editor-drag-hold:"), let tab = c.activeTab, let ed = tab.editor, let x = Double(action.dropFirst(17)) {
                        // Holds the active file's sub-tab over the focused column's tab strip at x (points), not dropped.
                        let bar = c.tabBar
                        c.editorDragOver(ed, from: tab, at: bar.convert(NSPoint(x: CGFloat(x), y: bar.bounds.midY), to: nil))
                    }
                    if action.hasPrefix("select-input:"), let b = pane.terminal.currentBlock, let rows = pane.terminal.agentInputRows(b) {
                        // select-input:<row0>:<col0>:<row1>:<col1> — selects text in an agent's input box (rows from its first row).
                        let n = action.dropFirst(13).split(separator: ":").compactMap { Int($0) }
                        if n.count == 4 {
                            let a = GridPos(line: rows.lowerBound + n[0], col: n[1]), z = GridPos(line: rows.lowerBound + n[2], col: n[3])
                            pane.selection = Selection(mode: .char, aStart: a, aEnd: a, hStart: z, hEnd: z)
                        }
                    }
                    if action.hasPrefix("drag-input:"), let b = pane.terminal.currentBlock, let rows = pane.terminal.agentInputRows(b), let w = pane.window {
                        // drag-input:<row0>:<col0>:<row1>:<col1>:<seconds> — a real mouse drag across an agent's input box (rows from
                        // its first row), the button held for <seconds> with the pointer still, then released.
                        let n = action.dropFirst(11).split(separator: ":").compactMap { Double($0) }
                        pane.computeRowMap()
                        func point(_ row: Int, _ col: Int) -> NSPoint? {
                            guard let r = pane.rowMap.firstIndex(of: rows.lowerBound + row) else { return nil }
                            let v = NSPoint(x: pane.padX + (CGFloat(col) + 0.5) * pane.fonts.cellW, y: pane.padTop + (CGFloat(r) + 0.5) * pane.fonts.cellH)
                            return pane.convert(v, to: nil)
                        }
                        if n.count == 5, let p0 = point(Int(n[0]), Int(n[1])), let p1 = point(Int(n[2]), Int(n[3])) {
                            func event(_ t: NSEvent.EventType, _ p: NSPoint) -> NSEvent? {
                                NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                            }
                            event(.leftMouseDown, p0).map(pane.mouseDown)
                            let steps = Int(n[4] / 0.1)
                            for k in 0...steps {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1 * Double(k)) {
                                    event(.leftMouseDragged, p1).map(pane.mouseDragged)
                                    if k == steps { event(.leftMouseUp, p1).map(pane.mouseUp) }
                                }
                            }
                        }
                    }
                    if action.hasPrefix("opt-drag:"), let w = pane.window {
                        // opt-drag:<col0>:<row0>:<col1>:<row1> — an ⌥-drag between two screen cells (a rectangular selection).
                        let n = action.dropFirst(9).split(separator: ":").compactMap { Double($0) }
                        if n.count == 4 {
                            func at(_ col: Double, _ row: Double) -> NSPoint {
                                pane.convert(NSPoint(x: pane.padX + (col + 0.5) * pane.fonts.cellW, y: pane.padTop + (row + 0.5) * pane.fonts.cellH), to: nil)
                            }
                            for (t, p) in [(NSEvent.EventType.leftMouseDown, at(n[0], n[1])), (.leftMouseDragged, at(n[2], n[3])), (.leftMouseUp, at(n[2], n[3]))] {
                                guard let e = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [.option], timestamp: 0, windowNumber: w.windowNumber,
                                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
                                switch t {
                                case .leftMouseDown: pane.mouseDown(with: e)
                                case .leftMouseDragged: pane.mouseDragged(with: e)
                                default: pane.mouseUp(with: e)
                                }
                            }
                        }
                    }
                    if action == "print-selection" {
                        let t = pane.selection.map { pane.textForSelection($0) } ?? "none"
                        FileHandle.standardError.write("selection=\(t) lines=\(pane.selection.map { "\($0.start.line)-\($0.end.line)" } ?? "-")\n".data(using: .utf8)!)
                    }
                    if action == "delete-selection" { FileHandle.standardError.write("deleted=\(pane.deleteSelectedInput())\n".data(using: .utf8)!) }
                    if action == "print-ssh" {
                        // What the shell integration reported for the last ssh, and the command that would reopen it.
                        let args = pane.terminal.sshArgs
                        let r = RemoteSession(controlPath: "/tmp/none", sshArgs: args)
                        FileHandle.standardError.write("sshArgs=\(args ?? "nil")\nreconnect=\(r.reconnectCommand(in: "/home/me/my project") ?? "nil")\n".data(using: .utf8)!)
                    }
                    if action == "close-file" { c.activeTab?.editor?.requestClose() }
                    if action == "hover-title" { c.rootView.sidebar.devHoverTitle() }
                    if action == "print-sidebar" { let r = c.rootView.sidebar.frame; FileHandle.standardError.write("sidebar x=\(Int(r.minX)) w=\(Int(r.width)) hidden=\(c.rootView.sidebar.isHidden) terminals.x=\(Int(c.rootView.columnArea.minX))\n".data(using: .utf8)!) }
                    if action.hasPrefix("sidebar-rename:") { c.rootView.sidebar.devBeginRename(String(action.dropFirst(15))) }
                    if action.hasPrefix("sidebar-rename-to:") { c.rootView.sidebar.devFinishRename(String(action.dropFirst(18))) }
                    if action == "print-files-of" { FileHandle.standardError.write("files-bar: path=\(c.rootView.statusBar.path ?? "-") branch=\(c.rootView.statusBar.git?.branch ?? "-")\n".data(using: .utf8)!) }
                    if action.hasPrefix("files-of:") || action == "files-list" || action == "print-files-of" { c.rootView.sidebar.devFiles(action) }
                    if action.hasPrefix("sidebar-click:") { c.rootView.sidebar.devClick(String(action.dropFirst(14))) }
                    if action.hasPrefix("sidebar-repo:") { c.rootView.sidebar.devClickRepo(String(action.dropFirst(13))) }
                    if action == "print-repos" {
                        let list = c.activeTab?.editor?.devReposView?.devRepos.map { "\($0.name):\($0.branch)" } ?? []
                        FileHandle.standardError.write("repos: sidebar=[\(c.rootView.sidebar.devRepos)] page=\(c.activeTab?.editor?.displayName ?? "-") list=\(list)\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("repos-show:") { c.activeTab?.editor?.devShowRepo(String(action.dropFirst(11))) }
                    if action == "repos-back" { c.activeTab?.editor?.devBack() }
                    if action == "press-cmd-return", let w = c.window,
                       let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: w.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                                isARepeat: false, keyCode: 36) { NSApp.sendEvent(e) }
                    if (action == "press-return" || action == "press-escape"), let w = c.window {
                        let escape = action == "press-escape"
                        let ch = escape ? "\u{1b}" : "\r"
                        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: w.windowNumber, context: nil, characters: ch, charactersIgnoringModifiers: ch,
                                                    isARepeat: false, keyCode: escape ? 53 : 36) { w.sendEvent(e) }
                    }
                    if action.hasPrefix("atlassian") { AtlassianDev.run(action, in: c) }
                    if action.hasPrefix("web-") || action == "print-web" { WebPagesDev.run(action, in: c) }
                    if action.hasPrefix("sleeper:") {
                        // sleeper:<team|matchup|standings|waivers|trending|activity|player>[:<player id>] — the Sleeper page,
                        // above the focused tab's terminal, on that view.
                        let parts = action.dropFirst(8).split(separator: ":").map(String.init)
                        if let ed = Extensions.showPage(SleeperExtension.id, in: c.activeTab), let page = ed.pageView as? SleeperPageView {
                            var info = ["view": parts.first ?? "team"]
                            if parts.count > 1 { info["player_id"] = parts[1] }
                            page.navigate(info)
                        }
                    }
                    if action.hasPrefix("editor-key:") { c.activeTab?.editor?.devKey(String(action.dropFirst(11))) }
                    if action == "print-editor-text" {
                        for ed in c.allTabs.flatMap(\.editors) {
                            FileHandle.standardError.write("editor text: \(ed.displayName): \(ed.devTextState)\n".data(using: .utf8)!)
                        }
                    }
                    if action.hasPrefix("editor-insert:") { c.activeTab?.editor?.devInsert(String(action.dropFirst(14))) }
                    if action == "editor-save" { c.activeTab?.editor?.devSave() }
                    if action.hasPrefix("editor-conflict:") { c.activeTab?.editor?.devConflict(String(action.dropFirst(16))) }
                    if action == "print-editor-end", let ed = c.activeTab?.editor { FileHandle.standardError.write("editor end: \(ed.devTextEnd)\n".data(using: .utf8)!) }
                    if action == "editor-race" { c.activeTab?.editor?.devRefreshRace() }
                    if action.hasPrefix("freeze:"), let s = Double(action.dropFirst(7)) { Thread.sleep(forTimeInterval: s) }
                    if action == "crash-trap" { let a: [Int] = []; _ = a[Int(ProcessInfo.processInfo.processIdentifier) % 1 + 1] }
                    if action == "live-scroll", let ed = c.activeTab?.editor { ed.devLiveScroll() }
                    if action == "print-window", let ed = c.activeTab?.editor {
                        FileHandle.standardError.write("window: \(ed.devWindowState)\ntop line: \(ed.devTopLine)\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("wheel-up:"), let p = Double(action.dropFirst(9)) { c.activeTab?.editor?.devWheelUp(CGFloat(p)) }
                    if action == "print-view", let ed = c.activeTab?.editor { FileHandle.standardError.write("view: \(ed.devView)\n".data(using: .utf8)!) }
                    if action.hasPrefix("window-jump:"), let f = Double(action.dropFirst(12)) { c.activeTab?.editor?.devJump(f) }
                    if action.hasPrefix("watch-tag:") { c.activeTab?.editor?.devWatchTag(String(action.dropFirst(10))) }
                    if action == "print-editors" {
                        let eds = c.allTabs.flatMap { $0.editors.map { "\($0.displayName) @ \($0.path)" } }
                        FileHandle.standardError.write("editors: \(eds)\n".data(using: .utf8)!)
                    }
                    if action == "press-beautify", let w = c.window,
                       let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: w.windowNumber, context: nil, characters: "ƒ", charactersIgnoringModifiers: "f",
                                                isARepeat: false, keyCode: 3) { _ = NSApp.mainMenu?.performKeyEquivalent(with: e) }
                    if action == "print-header" {
                        FileHandle.standardError.write("header: \(c.activeTab?.editor?.displayName ?? "-") \(c.activeTab?.editor?.devHeader.devButtons ?? [])\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("header-press:") { c.activeTab?.editor?.devHeader.devPress(String(action.dropFirst(13))) }
                    if action.hasPrefix("editor-scroll-x:"), let x = Double(action.dropFirst(16)) { c.activeTab?.editor?.devScroll(x: CGFloat(x)) }
                    if action.hasPrefix("minimum-contrast:") {
                        Config.shared.minimumContrast = action.hasSuffix("true")
                        NotificationCenter.default.post(name: .solanumConfigChanged, object: nil)
                    }
                    if action.hasPrefix("file-icons:") {
                        Config.shared.fileIcons = String(action.dropFirst(11))
                        NotificationCenter.default.post(name: .solanumConfigChanged, object: nil)
                    }
                    if action.hasPrefix("window-size:") {
                        // The terminal window at this size (a short one, for the edge strip's scrolling).
                        let n = action.dropFirst(12).split(separator: ":").compactMap { Double($0) }
                        if n.count == 2, let w = c.window { w.setFrame(NSRect(x: 0, y: 0, width: n[0], height: n[1]), display: true) }
                    }
                    if action.hasPrefix("settings-size:") {
                        // A Settings window of any size, past the screen's if need be, to see a whole page at once.
                        let n = action.dropFirst(14).split(separator: ":").compactMap { Double($0) }
                        if n.count == 2, let w = SettingsWindowController.shared.window { w.setFrame(NSRect(x: 0, y: 0, width: n[0], height: n[1]), display: true) }
                    }
                    if action.hasPrefix("folder-icon:") {
                        // The Icon pack row's folder, to a PNG; nil (Solanum's own icons) writes nothing.
                        let img = IconPacks.current?.icon(forName: "folder", directory: true, light: !Config.shared.theme.isDark)
                        FileHandle.standardError.write("folder: \(Config.shared.fileIcons) on \(Config.shared.theme.name) -> \(IconPacks.shownID): \(img == nil ? "none" : "image")\n".data(using: .utf8)!)
                        if let img, let t = img.tiffRepresentation, let png = NSBitmapImageRep(data: t)?.representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: String(action.dropFirst(12))))
                        }
                    }
                    // A real press on the window's red button, and on a button of the sheet it may bring up.
                    if action == "window-red-button" { c.window?.standardWindowButton(.closeButton)?.performClick(nil) }
                    if action.hasPrefix("sheet-press:") {
                        func buttons(_ v: NSView) -> [NSButton] { ((v as? NSButton).map { [$0] } ?? []) + v.subviews.flatMap(buttons) }
                        c.window?.attachedSheet?.contentView.map(buttons)?.first { $0.title == action.dropFirst(12) }?.performClick(nil)
                    }
                    if action.hasPrefix("settings-page:") {
                        // Opens the Settings page with this title.
                        SettingsWindowController.shared.present()
                        if let p = SettingsWindowController.Page.allCases.first(where: { $0.title == action.dropFirst(14) }) { SettingsWindowController.shared.show(p) }
                    }
                    if action.hasPrefix("theme-edit:") {
                        SettingsWindowController.shared.present()
                        if let t = ThemeLibrary.custom.first(where: { $0.name == String(action.dropFirst(11)) }) { SettingsWindowController.shared.edit(t) }
                    }
                    // theme-icon:<setting or /path> — the edited theme's icon: "planet:Quantum Moon", "flower", "none", "auto",
                    // or a picture's full path, copied in as the editor's Picture… does.
                    if action.hasPrefix("theme-icon:"), let model = SettingsWindowController.shared.themeDraft {
                        let v = String(action.dropFirst(11))
                        if v.hasPrefix("/") { ThemeEditor.setIcon(v, model, SettingsWindowController.shared) } else {
                            model.theme.icon = v == "auto" ? nil : v
                            model.changed()
                        }
                    }
                    if action.hasPrefix("theme-background:"), let model = SettingsWindowController.shared.themeDraft {
                        model.theme.background = NSColor(hex: String(action.dropFirst(17)))
                        model.changed()
                    }
                    if action.hasPrefix("theme-ansi:"), let model = SettingsWindowController.shared.themeDraft {
                        let f = action.dropFirst(11).split(separator: ":")
                        if f.count == 2, let i = Int(f[0]) { model.palette?.devSet(i, String(f[1])) }
                        FileHandle.standardError.write("palette: \(model.palette?.devEditing ?? "-")\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("theme-bar:") {
                        (SettingsWindowController.shared.footer as? ThemeSaveBar)?.devPress(String(action.dropFirst(10)))
                    }
                    if action.hasPrefix("theme-leave:") {
                        // Leaves the editor for a page, as the sidebar does (an unsaved-changes sheet shows first).
                        if let p = SettingsWindowController.Page.allCases.first(where: { $0.title == action.dropFirst(12) }) { SettingsWindowController.shared.show(p) }
                    }
                    if action.hasPrefix("settings-window-png:"), let root = SettingsWindowController.shared.window?.contentView,
                       let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) {
                        root.cacheDisplay(in: root.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(action.dropFirst(20))))
                    }
                    if action == "release-history" {
                        SettingsWindowController.shared.present(.system)
                        SettingsWindowController.shared.showReleases(true)
                    }
                    // An update waiting for a restart, a check from there, and what came of it (with the page's height and the room for it).
                    if action.hasPrefix("pretend-update:") { Updater.shared.devPretend(staged: String(action.dropFirst(15))) }
                    if action == "check-updates" { Updater.shared.check(manual: false, force: true) }
                    if action == "print-update" {
                        let page = SettingsWindowController.shared.pageView, clip = page?.enclosingScrollView
                        FileHandle.standardError.write("update: \(Updater.shared.state); staged \(Updater.shared.staged ?? "-"); page \(page?.frame.height ?? 0) of \((clip?.frame.height ?? 0) - (clip?.contentInsets.top ?? 0))\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("release-branch:") {
                        func popups(_ v: NSView) -> [ChoicePopup] { ((v as? ChoicePopup).map { [$0] } ?? []) + v.subviews.flatMap(popups) }
                        let p = SettingsWindowController.shared.pageView.map(popups)?.first
                        FileHandle.standardError.write("release-branch: \(p?.itemTitles ?? [])\n".data(using: .utf8)!)
                        p?.choose(String(action.dropFirst(15)))
                    }
                    if action == "print-releases" {
                        func timelines(_ v: NSView) -> [ReleaseTimelineView] { ((v as? ReleaseTimelineView).map { [$0] } ?? []) + v.subviews.flatMap(timelines) }
                        let t = SettingsWindowController.shared.window?.contentView.map(timelines)?.first
                        FileHandle.standardError.write("releases: \(t?.releases.count ?? -1): \(t?.devSummary ?? "-")\n".data(using: .utf8)!)
                    }
                    if action == "print-samehost" {
                        let r = RemoteSession(awaiting: "sjain@lanode11", sshArgs: "lanode11")
                        let dir = "/tmp/solanum q test/a b'c"
                        let inner = "cd \(shellQuote(dir)) 2>/dev/null; exec \"$SHELL\" -l"
                        FileHandle.standardError.write("samehost-sudo: \(r.reconnectCommand(in: dir, then: "sudo -i -u \(shellQuote("pipelineservice")) sh -c \(shellQuote(inner))")!)\nsamehost: \(r.reconnectCommand(in: dir)!)\n".data(using: .utf8)!)
                    }
                    if action == "print-theme" {
                        let bar = (SettingsWindowController.shared.footer as? ThemeSaveBar)?.devState ?? "no bar"
                        let file = ThemeLibrary.custom.first { $0.file == SettingsWindowController.shared.editingTheme }
                        FileHandle.standardError.write("theme: \(bar); live bg \(Config.shared.theme.background.hexString); saved bg \(file?.background.hexString ?? "-"); sheet \(SettingsWindowController.shared.window?.attachedSheet != nil)\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("settings-sheet-press:") {
                        func buttons(_ v: NSView) -> [NSButton] { ((v as? NSButton).map { [$0] } ?? []) + v.subviews.flatMap(buttons) }
                        SettingsWindowController.shared.window?.attachedSheet?.contentView.map(buttons)?.first { $0.title == action.dropFirst(21) }?.performClick(nil)
                    }
                    if action.hasPrefix("settings-press:") {
                        // A real press on the toggle of the row with this title, on the page showing.
                        func rows(_ v: NSView) -> [SettingRow] { ((v as? SettingRow).map { [$0] } ?? []) + v.subviews.flatMap(rows) }
                        if let root = SettingsWindowController.shared.window?.contentView {
                            let row = rows(root).first { $0.devTitle == action.dropFirst(15) }
                            let at = row.map { $0.convert(NSPoint(x: $0.bounds.midX, y: $0.bounds.midY), to: nil) } ?? .zero
                            let hit = root.superview.flatMap { $0.hitTest(at) } ?? root.hitTest(at)
                            FileHandle.standardError.write("settings-press: \(action.dropFirst(15)) found=\(row != nil) titles=\(rows(root).map(\.devTitle).suffix(3)) at=\(at) window=\(root.frame.size) hit=\(hit.map { String(describing: type(of: $0)) } ?? "nil")\n".data(using: .utf8)!)
                            row?.devPress()
                        }
                    }
                    if action.hasPrefix("settings-page-png:") {
                        // The page showing, all of it however it's scrolled, to a PNG (its background is the window's, so clear).
                        func pages(_ v: NSView) -> [SettingsPageView] { ((v as? SettingsPageView).map { [$0] } ?? []) + v.subviews.flatMap(pages) }
                        if let root = SettingsWindowController.shared.window?.contentView, let page = pages(root).first,
                           let rep = page.bitmapImageRepForCachingDisplay(in: page.bounds) {
                            page.cacheDisplay(in: page.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(action.dropFirst(18))))
                        }
                    }
                    if action == "themed-alert" || action == "themed-alert:problem" {
                        // The updater's alert over Settings (or this window): themed-alert[:problem].
                        let w = SettingsWindowController.shared.window?.isVisible == true ? SettingsWindowController.shared.window : c.window
                        if action.hasSuffix(":problem") {
                            ThemedAlertView.show("Couldn't check for updates", "fatal: unable to access 'https://example.com/solanum.git/': Could not resolve host: example.com",
                                                 symbol: ("exclamationmark", Config.shared.theme.yellow), in: w)
                        } else {
                            ThemedAlertView.show("Solanum is up to date", "This build (6de9362) has everything on main.", in: w)
                        }
                    }
                    if action == "themed-alert-ok" {
                        func alerts(_ v: NSView) -> [ThemedAlertView] { ((v as? ThemedAlertView).map { [$0] } ?? []) + v.subviews.flatMap(alerts) }
                        let w = SettingsWindowController.shared.window?.isVisible == true ? SettingsWindowController.shared.window : c.window
                        let found = w?.contentView.map(alerts) ?? []
                        found.first?.devPress()
                        FileHandle.standardError.write("themed-alert-ok: \(found.count) alert(s), first responder after: \(w?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("window-png:") {
                        // The Settings window (or this one), whole, to a PNG.
                        let w = SettingsWindowController.shared.window?.isVisible == true ? SettingsWindowController.shared.window : c.window
                        if let v = w?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                            v.cacheDisplay(in: v.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(action.dropFirst(11))))
                        }
                    }
                    if action.hasPrefix("settings-sidebar-png:") {
                        // The Settings page list, to a PNG.
                        func bars(_ v: NSView) -> [SettingsSidebar] { ((v as? SettingsSidebar).map { [$0] } ?? []) + v.subviews.flatMap(bars) }
                        if let bar = SettingsWindowController.shared.window?.contentView.map(bars)?.first,
                           let rep = bar.bitmapImageRepForCachingDisplay(in: bar.bounds) {
                            bar.cacheDisplay(in: bar.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(action.dropFirst(21))))
                        }
                    }
                    if action.hasPrefix("settings-scroll-to:") {
                        // Scrolls Settings to the row whose title (or any label) reads this.
                        let want = String(action.dropFirst(19))
                        func labels(_ v: NSView) -> [NSTextField] { ((v as? NSTextField).map { [$0] } ?? []) + v.subviews.flatMap(labels) }
                        if let l = SettingsWindowController.shared.window?.contentView.map(labels)?.first(where: { $0.stringValue == want }) {
                            l.scrollToVisible(l.bounds.insetBy(dx: 0, dy: -160))
                        }
                    }
                    if action == "settings-bottom" {
                        // Settings scrolled to the file icons, which sit under the theme cards.
                        func scrolls(_ v: NSView) -> [NSScrollView] { ((v as? NSScrollView).map { [$0] } ?? []) + v.subviews.flatMap(scrolls) }
                        func popups(_ v: NSView) -> [ChoicePopup] { ((v as? ChoicePopup).map { [$0] } ?? []) + v.subviews.flatMap(popups) }
                        let root = SettingsWindowController.shared.window?.contentView
                        if let p = root.map(popups)?.first(where: { $0.itemTitles.contains("Solanum") }) { p.scrollToVisible(p.bounds.insetBy(dx: 0, dy: -120)) }
                        _ = root.map(scrolls)
                    }
                    if action.hasPrefix("icon-popup") {
                        // The Settings icon pack menu: optionally choosing an item, then what it shows.
                        func popups(_ v: NSView) -> [ChoicePopup] { ((v as? ChoicePopup).map { [$0] } ?? []) + v.subviews.flatMap(popups) }
                        let p = SettingsWindowController.shared.window?.contentView.map(popups)?.first { $0.itemTitles.contains("Solanum") }
                        if action.hasPrefix("icon-popup:"), let p { p.choose(String(action.dropFirst(11))) }
                        let q = SettingsWindowController.shared.window?.contentView.map(popups)?.first { $0.itemTitles.contains("Solanum") }
                        FileHandle.standardError.write("popup: checked=\(q?.titleOfSelectedItem ?? "-") note=\(IconPacks.flavorNote ?? "-") setting=\(Config.shared.fileIcons) on \(Config.shared.theme.name)\n".data(using: .utf8)!)
                    }
                    if action == "print-icons" { FileHandle.standardError.write("icons: \(Config.shared.fileIcons) -> \(IconPacks.shownID) on \(Config.shared.theme.name)\n".data(using: .utf8)!) }
                    if action == "sidebar-search" { c.rootView.sidebar.devPressSearch() }
                    if action.hasPrefix("find-in-folder:") { c.findInFolder(query: String(action.dropFirst(15))) }
                    if action.hasPrefix("find-opt:"), let p = CommandPalette.devCurrent {
                        // find-opt:<case|word|regex|replace>, find-replace-with:<text>, find-replace-all: Search in Project Folder's find bar.
                        switch action.dropFirst(9) {
                        case "case": p.toggleOption(\.matchCase)
                        case "word": p.toggleOption(\.wholeWord)
                        case "regex": p.toggleOption(\.regex)
                        default: p.toggleReplace()
                        }
                    }
                    if action.hasPrefix("find-replace-with:"), let p = CommandPalette.devCurrent { p.replaceField.stringValue = String(action.dropFirst(18)) }
                    if action == "find-replace-all", let p = CommandPalette.devCurrent { p.replaceAllNow() }
                    if action == "print-editor-place", let ed = c.activeTab?.editor {
                        FileHandle.standardError.write("place: \(ed.displayName) line \(ed.devCaretLine) selected '\(ed.devSelection)' focus \(c.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "-")\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("find-bar:"), let ed = c.activeTab?.editor {
                        ed.showFind(nil)
                        ed.devFindBar?.field.stringValue = String(action.dropFirst(9))
                        ed.devFindBar?.onQueryChange?()
                    }
                    if action == "find-close" { c.activeTab?.editor?.devCloseFind() }
                    if action == "find-case" { c.activeTab?.editor?.devFindBar?.flip(\.matchCase) }
                    if action == "find-word" { c.activeTab?.editor?.devFindBar?.flip(\.wholeWord) }
                    if action == "find-regex" { c.activeTab?.editor?.devFindBar?.flip(\.regex) }
                    if action == "find-step" { c.activeTab?.editor?.devStepFind(1) }
                    if action.hasPrefix("find-replace:"), let ed = c.activeTab?.editor {
                        ed.devFindBar?.devShowReplace()
                        ed.devFindBar?.replaceField.stringValue = String(action.dropFirst(13))
                    }
                    if action == "find-replace-one" { c.activeTab?.editor?.devReplace(all: false) }
                    if action == "find-replace-all" { c.activeTab?.editor?.devReplace(all: true) }
                    if action.hasPrefix("tab-arrow:"), let d = Int(action.dropFirst(10)) { c.tabBar.devPressArrow(d) }
                    if action.hasPrefix("tabbar-scroll:"), let d = Double(action.dropFirst(14)) { c.tabBar.devScrollTabs(by: CGFloat(d)) }
                    if action == "print-tab-scroll" { FileHandle.standardError.write("tabs: \(c.tabBar.devScrollState)\n".data(using: .utf8)!) }
                    if action.hasPrefix("arrow-key:"), let w = c.window {
                        // arrow-key:<shift+opt+cmd…>:<left|right|up|down>, a real key event to the focused pane.
                        let parts = action.dropFirst(10).split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                        var flags: NSEvent.ModifierFlags = [.numericPad, .function]
                        for m in (parts.first ?? "").split(separator: "+") {
                            switch m { case "shift": flags.insert(.shift); case "opt": flags.insert(.option); case "cmd": flags.insert(.command); default: break }
                        }
                        let (code, ch): (UInt16, Int) = switch parts.last ?? "" {
                        case "left": (123, NSLeftArrowFunctionKey)
                        case "right": (124, NSRightArrowFunctionKey)
                        case "down": (125, NSDownArrowFunctionKey)
                        default: (126, NSUpArrowFunctionKey)
                        }
                        let text = String(Character(Unicode.Scalar(UInt16(ch))!))
                        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                    context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) { w.sendEvent(e) }
                    }
                    if action == "select-all" { pane.selectAll(nil) }
                    if action.hasPrefix("press-key:"), let w = c.window {
                        // A real key event for each character, sent to the focused pane.
                        for ch in action.dropFirst(10) {
                            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                        context: nil, characters: String(ch), charactersIgnoringModifiers: String(ch), isARepeat: false, keyCode: 0) { w.sendEvent(e) }
                        }
                    }
                    if action == "editor-wrap" { c.activeTab?.editor?.toggleWrap(nil) }
                    if action.hasPrefix("editor-zoom:"), let w = c.window, let ed = c.activeTab?.editor {
                        // ⌘+ ⌘− ⌘0 (in, out, fit), sent up the responder chain from the focused file as the View menu sends them.
                        ed.focus()
                        let sel = ["in": #selector(AppDelegate.increaseFontSize(_:)), "out": #selector(AppDelegate.decreaseFontSize(_:))][String(action.dropFirst(12))]
                            ?? #selector(AppDelegate.resetFontSize(_:))
                        let font = Config.shared.fontSize
                        let took = w.firstResponder?.tryToPerform(sel, with: nil) ?? false
                        FileHandle.standardError.write("editor-zoom: \(took ? "taken" : "not taken"), text size \(font == Config.shared.fontSize ? "kept" : "changed"); \(ed.devHeader.subtitle)\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("find-type:"), let w = c.window, let ed = c.activeTab?.editor {
                        // Real key events, one at a time: how long each holds up the main thread, drawing included.
                        ed.showFind(nil)
                        for (i, ch) in String(action.dropFirst(10)).enumerated() {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3 * Double(i + 1)) {
                                let t0 = CACurrentMediaTime()
                                if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                            context: nil, characters: String(ch), charactersIgnoringModifiers: String(ch), isARepeat: false, keyCode: 0) { w.sendEvent(e) }
                                let t1 = CACurrentMediaTime()
                                w.layoutIfNeeded()
                                let t2 = CACurrentMediaTime()
                                w.displayIfNeeded()
                                let t3 = CACurrentMediaTime()
                                FileHandle.standardError.write(String(format: "key '%@': event=%.1fms layout=%.1fms draw=%.1fms total=%.1fms state: %@\n", String(ch), (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000, (t3 - t0) * 1000, ed.devFindState).data(using: .utf8)!)
                            }
                        }
                    }
                    if action.hasPrefix("find-latency:"), let ed = c.activeTab?.editor {
                        FileHandle.standardError.write("latency: \(ed.devFindLatency(String(action.dropFirst(13))))\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("find-speed:"), let ed = c.activeTab?.editor {
                        FileHandle.standardError.write("speed: \(ed.devFindMillis(String(action.dropFirst(11)), EditorFindOptions()))\n".data(using: .utf8)!)
                    }
                    if action == "print-find", let ed = c.activeTab?.editor {
                        FileHandle.standardError.write("find: \(ed.devFindBar?.field.stringValue ?? "-") \(ed.devFindState)\n".data(using: .utf8)!)
                    }
                    if action == "print-focus" {
                        let sheet = c.window?.attachedSheet.map { String(describing: type(of: $0)) } ?? "none"
                        FileHandle.standardError.write("focus: \(c.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "none") sheet: \(sheet)\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("drop-files:") {
                        // drop-files:<index>:<path>|<path>… — files and folders dropped on the tab strip before tab <index>.
                        let parts = action.dropFirst(11).split(separator: ":", maxSplits: 1).map(String.init)
                        if parts.count == 2, let i = Int(parts[0]) {
                            let paths = parts[1].split(separator: "|").map(String.init)
                            let folders = Set(paths.filter { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &d) && d.boolValue })
                            c.focused.tabBar.openDropped((LocalFileSystem.shared, paths, folders), at: i)
                        }
                    }
                    if action.hasPrefix("drop-hover:") { c.focused.tabBar.devDropHover(x: Double(action.dropFirst(11)).map { CGFloat($0) }) }
                    if action.hasPrefix("crumb-context") {
                        // crumb-context[:<label>[:<item>]]
                        let parts = action.split(separator: ":", maxSplits: 2).dropFirst().map(String.init)
                        c.rootView.statusBar.devContextMenu(label: parts.first.flatMap { $0.isEmpty ? nil : $0 }, run: parts.count > 1 ? parts[1] : nil)
                    }
                    if action == "hover-theme" { c.rootView.statusBar.devHoverTheme() }
                    if action.hasPrefix("crumb-menu") { c.rootView.statusBar.devFolderMenu(run: action.hasPrefix("crumb-menu:") ? String(action.dropFirst(11)) : nil) }
                    if action.hasPrefix("sidebar-expand:") { c.rootView.sidebar.devExpand(String(action.dropFirst(15))) }
                    if action.hasPrefix("sidebar-import:") { c.rootView.sidebar.devImport(String(action.dropFirst(15))) }
                    if action.hasPrefix("status-transfer:") { c.rootView.statusBar.setTransfer(String(action.dropFirst(16)), from: c) }
                    if action == "print-rows" {
                        FileHandle.standardError.write("rows (status: \(c.rootView.statusBar.devTransfer ?? "-")):\n\(c.rootView.sidebar.devRows)\n".data(using: .utf8)!)
                    }
                    if action == "print-pins" {
                        let tabs = c.allTabs.map { $0.pinnedFolder?.path ?? "-" }.joined(separator: ", ")
                        FileHandle.standardError.write("pins tabs=[\(tabs)] active=\(c.activeIndex) sidebarPinned=\(c.rootView.sidebar.isPinned)\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("pane-send:") { pane.send(action.dropFirst(10).replacingOccurrences(of: "\\r", with: "\r")) }
                    // pane-paste:<text> — as a paste (bracketed, when the program asked for it).
                    if action.hasPrefix("pane-paste:") { pane.sendPaste(String(action.dropFirst(11))) }
                    if action.hasPrefix("lost-bar:") { c.activeTab?.panes.compactMap(\.devLostBar).first?.devPress(String(action.dropFirst(9))) }
                    if action == "print-lost-bar" {
                        let frames = c.activeTab?.panes.map { p in p.devLostBar.map { "\(Int($0.frame.minX)),\(Int($0.frame.minY)) \(Int($0.frame.width))x\(Int($0.frame.height)) of \(Int(p.bounds.width))x\(Int(p.bounds.height))" } ?? "none" } ?? []
                        FileHandle.standardError.write("lost-bar panes=\(frames)\n".data(using: .utf8)!)
                    }
                    if action == "refresh-sidebar" { c.rootView.sidebar.refresh(nil) }
                    if action == "refresh-tab" { c.refreshTab(nil) }
                    if action == "glide-bottom" { pane.smoothScroll(to: 0) }
                    // term-bench:<scroll|width|height|redraw|find>:<steps>: that, once per frame, then what each cost the app.
                    if action.hasPrefix("term-bench:") { pane.devBench(action.split(separator: ":").dropFirst().map(String.init)) }
                    if action == "print-scroll" { FileHandle.standardError.write("scroll offset=\(pane.scrollOffset) shift=\(String(format: "%.1f", pane.scrollPixelShift))\n".data(using: .utf8)!) }
                    if action == "reopen-tab" { c.reopenClosedTab(nil) }
                    if action == "split-columns" { c.splitIntoColumns(nil) }
                    if action == "close-split" { c.closeSplit(nil) }
                    if action == "move-tab-other" { c.moveTabToOtherColumn(nil) }
                    if action == "right-sidebar" { c.toggleRightSidebar(nil) }
                    if action == "focus-other" { c.focusOtherColumn(nil) }
                    if action == "close-right-tabs" { c.closeSplitAndTabs() }
                    if action == "print-bars" {
                        // Each column's strip: its tabs' and chips' x ranges in the window's root view, as fractions of its width.
                        let root = c.rootView
                        for (ci, col) in c.columns.enumerated() {
                            let bar = col.tabBar
                            let rows = bar.layoutSummary.split(separator: "\n").compactMap { line -> String? in
                                guard let xs = line.split(separator: "=").last?.split(separator: "-").compactMap(Double.init), xs.count == 2 else { return nil }
                                let a = bar.convert(NSPoint(x: xs[0], y: 0), to: root).x / root.bounds.width, b = bar.convert(NSPoint(x: xs[1], y: 0), to: root).x / root.bounds.width
                                return "\(line.split(separator: " ").first ?? "") \(String(format: "%.3f-%.3f", a, b))"
                            }
                            let y = bar.convert(NSPoint(x: 0, y: bar.bounds.midY), to: root).y / root.bounds.height
                            FileHandle.standardError.write("bar\(ci) y=\(String(format: "%.3f", root.isFlipped ? y : 1 - y)): \(rows.joined(separator: ", "))\n".data(using: .utf8)!)
                        }
                    }
                    if action == "print-columns" {
                        let cols = c.columns.enumerated().map { i, col in
                            "col\(i)\(col === c.focused ? "*" : "") [" + col.tabs.map { t in
                                let files = t.editors.map { ($0.path as NSString).lastPathComponent }
                                let name: String = t.customTitle ?? (t.showsTerminal ? "-" : "file:" + t.title)
                                let fileList: String = files.isEmpty || !t.showsTerminal ? "" : "{" + files.joined(separator: ",") + "}"
                                let group: String = t.group.map { "@" + ($0.name.isEmpty ? $0.color.rawValue : $0.name) } ?? ""
                                return name + fileList + group
                            }.joined(separator: " ") + "] active=\(col.activeIndex) bar.x=\(Int(col.tabBar.frame.minX))-\(Int(col.tabBar.frame.maxX))"
                        }
                        FileHandle.standardError.write("== \(cols.joined(separator: " | ")) drop=\(c.rootView.dropPreview.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "-") pending=\(c.hasPendingTabDrop) ghost=\(c.rootView.devGhostShown)\n".data(using: .utf8)!)
                    }
                    if action == "print-anim" { FileHandle.standardError.write("\(c.tabBar.animSummary)\n".data(using: .utf8)!) }
                    if action.hasPrefix("close-tab:"), let i = Int(action.dropFirst(10)) { c.closeTab(at: i) }
                    if action.hasPrefix("dropdown-type:") { ThemedDropdown.devType(String(action.dropFirst(14))) }
                    // dropdown-right-click:<title>: right-clicks the open dropdown's row (pinning an extension, from the
                    // edge strip's Extensions button), printing the rows after.
                    if action.hasPrefix("dropdown-right-click:") { ThemedDropdown.devSecondary(String(action.dropFirst(21))) }
                    if action.hasPrefix("palette-query:"), let w = c.window {
                        CommandPalette.show(in: w, items: CommandPalette.collectItems(), tracksRecents: true, query: String(action.dropFirst(14)))
                    }
                    if action.hasPrefix("goto-folder") { c.goToFolder(nil) }
                    if action == "palette-run" { CommandPalette.devRunSelected() }
                    if action == "palette-print" { FileHandle.standardError.write("palette: \(CommandPalette.devShown)\n".data(using: .utf8)!) }
                    if action == "settings-index" {
                        let t = Date()
                        let all = SettingsSearch.entries()
                        FileHandle.standardError.write("settings-index: \(all.count) settings in \(Int(Date().timeIntervalSince(t) * 1000)) ms; \(Dictionary(grouping: all, by: \.page.title).mapValues(\.count))\n".data(using: .utf8)!)
                    }
                    if action == "settings-where" {
                        // The page showing, and the rows in view (first and last), as Settings stands.
                        let ctl = SettingsWindowController.shared
                        if let page = ctl.pageView {
                            func rows(_ v: NSView) -> [SettingRow] { ((v as? SettingRow).map { [$0] } ?? []) + v.subviews.flatMap(rows) }
                            let seen = rows(page).filter { page.visibleRect.intersects($0.convert($0.bounds, to: page)) }.map(\.devTitle)
                            FileHandle.standardError.write("settings: page=\(ctl.page.title) scrollY=\(Int(page.visibleRect.minY)) in view=\(seen)\n".data(using: .utf8)!)
                        }
                    }
                    if action == "print-cwds" {
                        let cwds = c.allTabs.map { $0.focusedPane.currentDirectory ?? "-" }
                        FileHandle.standardError.write("cwds: \(cwds) active=\(c.activeIndex)\n".data(using: .utf8)!)
                    }
                    if action == "print-attention" {
                        // Each tab an agent lit (highlight_tab), and the switch's Agents dot.
                        let lit = c.allTabs.filter { $0.attention != nil }.map { "\($0.title): \($0.attention!.note) (by \($0.attention!.byName))" }
                        FileHandle.standardError.write("attention: \(lit.isEmpty ? "none" : lit.joined(separator: "; "))\n".data(using: .utf8)!)
                    }
                    if action == "print-holds" {
                        for t in c.allTabs { FileHandle.standardError.write("hold \(t.customTitle ?? t.title): \(t.agentSummary ?? "-")\n".data(using: .utf8)!) }
                    }
                    // tab-menu:<i>[:<item>]: the right-click menu of the focused column's tab i, and an item of it picked
                    // ("Sub>Item" in a submenu).
                    if action.hasPrefix("tab-menu:") {
                        let f = action.dropFirst(9).split(separator: ":", maxSplits: 1).map(String.init)
                        if let i = Int(f[0]), c.focused.tabs.indices.contains(i) {
                            let items = c.focused.tabBar.devTabMenu(c.focused.tabs[i], pick: f.count > 1 ? f[1] : nil)
                            FileHandle.standardError.write("tab menu \(i): \(items)\n".data(using: .utf8)!)
                        }
                    }
                    if action == "print-tabs" { FileHandle.standardError.write("--\n\(c.tabBar.layoutSummary)\n".data(using: .utf8)!) }
                    if action.hasPrefix("agent-news:"), let i = Int(action.dropFirst(11)), c.focused.tabs.indices.contains(i) {
                        // News from tab i's agent, as if it finished while you were elsewhere (the ring on its dot).
                        c.focused.tabs[i].focusedPane.agentNote = AgentsRunning.Note(status: .done, prompt: nil, reply: nil, worked: 60)
                    }
                    if action.hasPrefix("project-report:"), let t = c.allTabs.first(where: { $0.worker?.name == String(action.dropFirst(15)) }),
                       let w = t.worker, let p = t.group?.project {
                        // A worker's report, as when it finishes its turn.
                        Projects.report(w, pane: t.focusedPane, project: p, worked: 400) { text in FileHandle.standardError.write("report:\n\(text)\n--\n".data(using: .utf8)!) }
                    }
                    if action.hasPrefix("chat-transcript:"), let pane = c.activeTab?.focusedPane {
                        // The focused pane as if Claude Code ran there, its chat showing that transcript.
                        pane.devPretendClaude(.done)
                        pane.updateChat()
                        pane.chat?.devPath = String(action.dropFirst(16))
                        pane.chat?.show(true)
                    }
                    if action.hasPrefix("chat-do:"), let pane = c.activeTab?.focusedPane, let canvas = pane.chat?.view.canvas {
                        // The pane's own menu commands, as the chat takes them (see ChatTurns.swift):
                        // chat-do:<prev|next|jump|fold|fold-all|unfold-all|copy-prompt|copy-response|find:<q>|find-next|find-close|hover:<fx>:<fy>|click:<fx>:<fy>|print>
                        let what = String(action.dropFirst(8))
                        func at(_ f: String) -> NSPoint {
                            let n = f.split(separator: ":").compactMap { Double($0) }, v = canvas.visibleRect
                            return NSPoint(x: v.minX + CGFloat(n[0]) * v.width, y: v.minY + CGFloat(n[1]) * v.height)
                        }
                        switch what {
                        case "prev": pane.selectPreviousBlock(nil)
                        case "next": pane.selectNextBlock(nil)
                        case "jump": pane.jumpToPrompt(nil)
                        case "fold": pane.toggleBlockCollapse(nil)
                        case "fold-all": pane.collapseAllBlocks(nil)
                        case "unfold-all": pane.expandAllBlocks(nil)
                        case "copy-prompt": pane.copyBlockCommand(nil)
                        case "copy-response": pane.copyBlockOutput(nil)
                        case "find-next": pane.findNext(nil)
                        case "return":
                            if let v = pane.chat?.view, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: c.window?.windowNumber ?? 0,
                                                                                    context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) {
                                v.input.keyDown(with: e)
                            }
                        case "esc":
                            if let v = pane.chat?.view, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: c.window?.windowNumber ?? 0,
                                                                                    context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
                                v.input.keyDown(with: e)
                                FileHandle.standardError.write("esc: preview \(v.preview.isHidden ? "closed" : "open")\n".data(using: .utf8)!)
                            }
                        case let f where f.hasPrefix("pick:"): pane.chat?.pickMenuItem(String(f.dropFirst(5)))
                        case "to-terminal": pane.chat?.toggle.onPick?(false)
                        case "to-chat": pane.chat?.toggle.onPick?(true)
                        case "history-up": _ = pane.chat?.view.historyKey(up: true)
                        case "history-down": _ = pane.chat?.view.historyKey(up: false)
                        case "find-close": pane.closeFind()
                        case "undo": pane.chat?.view.input.undoManager?.undo()
                        case let f where f.hasPrefix("find:"):
                            pane.showFind(nil)
                            pane.searchBar?.field.stringValue = String(f.dropFirst(5))
                            pane.performSearch(String(f.dropFirst(5)))
                        case let f where f.hasPrefix("hover:"): canvas.pointerChanged(at(String(f.dropFirst(6))))
                        case let f where f.hasPrefix("click:"):
                            let p = canvas.convert(at(String(f.dropFirst(6))), to: nil)
                            canvas.pointerMoved(to: p)
                            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                                if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: c.window?.windowNumber ?? 0,
                                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                                    type == .leftMouseDown ? canvas.mouseDown(with: e) : canvas.mouseUp(with: e)
                                }
                            }
                        default: break
                        }
                        canvas.display()
                        let picked = canvas.selectedTurnID.flatMap { id in canvas.turnIDs.firstIndex(of: id).map { "\($0 + 1)" } } ?? "-"
                        let menu = NSMenuItem(title: "", action: #selector(TerminalView.selectPreviousBlock(_:)), keyEquivalent: "")
                        FileHandle.standardError.write("""
                            chat-do \(what): busy=\(String(reflecting: canvas.busy)) q=\(canvas.question != nil) sending=\(canvas.sendingNow.count) queued=\(canvas.queuedNow.count) items=\(canvas.items.count) turn=\(picked)/\(canvas.turnIDs.count) folded=\(canvas.collapsedTurns.count) finds=\(canvas.findMatches.count) \
                            bar=\(pane.searchBar.map { _ in "open" } ?? "-") prev-enabled=\(pane.validateMenuItem(menu))

                            """.data(using: .utf8)!)
                    }
                    if action.hasPrefix("chat-usage:"), let ctl = c.activeTab?.focusedPane.chat {
                        // The status line's figures, as if Claude Code showed them: context|5h|week[|reset].
                        let f = action.dropFirst(11).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                        let n = { (i: Int) in i < f.count ? Int(f[i]) : nil }
                        ChatController.devUsage = ChatLog.Usage(context: n(0), fiveHour: n(1), week: n(2), reset: f.count > 3 ? f[3] : nil)
                        ctl.usage = ChatController.devUsage
                        ctl.view.bar.needsDisplay = true
                    }
                    if action == "chat-working", let pane = c.activeTab?.focusedPane, let v = pane.chat?.view {
                        // The chat's Claude as if it were working (its chat staying up).
                        pane.devPretendClaude(.working)
                        pane.chat?.show(true)
                        v.refreshQuestion(pane)
                    }
                    if action.hasPrefix("chat-type:"), let v = c.activeTab?.focusedPane.chat?.view {
                        v.input.string = String(action.dropFirst(10)).replacingOccurrences(of: "\\n", with: "\n")
                        v.textDidChange(Notification(name: NSText.didChangeNotification))
                    }
                    // (cold: with whose each block is worked out again for every message shown, as when the chat opens; worker: as one more
                    // worker starts.)
                    // chat-bench:<scroll|type|redraw|cold|worker|panel>:<n>: that many frames of it, drawn one after another, and the CPU each took.
                    if action.hasPrefix("chat-bench:"), let v = c.activeTab?.focusedPane.chat?.view, let w = v.window, let sv = v.canvas.enclosingScrollView {
                        let what = String(action.split(separator: ":")[1]), n = Int(action.split(separator: ":")[2]) ?? 1
                        let wall = Date(), cpu = clock()
                        for i in 0..<n {
                            switch what {
                            case "worker":
                                var t = v.canvas.threads
                                t.colors["bench-worker-\(i)"] = i
                                t.names = WorkerNames(Array(t.colors.keys))
                                v.canvas.threads = t
                                v.canvas.resize(stickToBottom: true)
                            case "scroll": sv.contentView.scroll(to: NSPoint(x: 0, y: max(0, sv.contentView.bounds.minY - 60))); sv.reflectScrolledClipView(sv.contentView)
                            case "cold": v.canvas.forgetThreads(); v.canvas.resize(stickToBottom: true)
                            case "type": v.input.insertText("a ", replacementRange: v.input.selectedRange())
                            case "panel": c.activeTab?.focusedPane.promptChanges?.devCanvas.needsDisplay = true
                            default: v.canvas.needsDisplay = true
                            }
                            w.displayIfNeeded()
                            CATransaction.flush()
                        }
                        FileHandle.standardError.write(String(format: "chat-bench %@: cpu=%.2fms wall=%.2fms a frame, items=%d shown=%d height=%d\n", what, Double(clock() - cpu) / 1000 / Double(n),
                                                              Date().timeIntervalSince(wall) * 1000 / Double(n), v.canvas.items.count, v.canvas.shownCount, Int(v.canvas.frame.height)).data(using: .utf8)!)
                    }
                    if action == "chat-question", let pane = c.activeTab?.focusedPane, let v = pane.chat?.view {
                        // As if Claude Code were asking what's on the screen now.
                        pane.devPretendClaude(.waiting)
                        v.refreshQuestion(pane)
                    }
                    if action.hasPrefix("chat-press:"), let v = c.activeTab?.focusedPane.chat?.view {
                        // As if that button (by its hit id) in the chat were clicked.
                        let id = String(action.dropFirst(11))
                        if let h = (v.canvas.hits + v.needs.hits + v.header.hits + v.boxPill.hits + v.bar.hits + v.attachments.hits + v.preview.hits).last(where: { $0.id == id }) { h.action() } else {
                            FileHandle.standardError.write("chat: no button \(id) among \(v.canvas.hits.map(\.id))\n".data(using: .utf8)!)
                        }
                    }
                    if action == "stop-project", let tab = c.activeTab, let column = tab.owner as? TabColumn, let g = tab.group, g.project != nil {
                        // As the project chip's Stop Project does (headless, unmerged work is kept).
                        Projects.endProject(g, in: column)
                    }
                    if action == "make-project", let tab = c.activeTab, let column = tab.owner as? TabColumn {
                        // As New Project Here does to a tab, without starting Claude Code.
                        Projects.makeProject(tab, pane: tab.focusedPane, column: column, folder: tab.focusedPane.currentDirectory ?? NSHomeDirectory())
                    }
                    // new-project-sheet, add-worker-sheet, sheet-type:<field>:<text>, sheet-submit: the Projects flow's sheets.
                    if action == "new-project-sheet", let tab = c.activeTab {
                        ProjectSheets.newProject(for: tab, in: c.window) { [weak c] s in Projects.newProjectHere(c, tab: tab, setup: s) }
                    }
                    if action == "add-worker-sheet", let p = c.activeTab?.group?.project, let lead = Projects.allPanes.first(where: { $0.paneID == p.leadPane }) {
                        NotificationCenter.default.post(name: Notification.Name("solanumAddWorker"), object: lead)
                    }
                    if action.hasPrefix("sheet-type:"), let sheet = ProjectSheet.devCurrent(in: c.window) {
                        let f = action.dropFirst(11).split(separator: ":", maxSplits: 1).map(String.init)
                        if f.count == 2, let i = Int(f[0]) { sheet.devType(i, f[1].replacingOccurrences(of: "|", with: ",")) }
                    }
                    if action == "sheet-submit", let sheet = ProjectSheet.devCurrent(in: c.window) { sheet.devSubmit() }
                    // clean-up-worktrees: the Agents side's Clean up sheet; project-sheet-press:<hit id> presses on a sheet
                    // (wt.<name> ticks a worktree, remove, cancel, gitChanges).
                    if action == "clean-up-worktrees" { c.rootView.sidebar.rail.devCleanUp() }
                    // rail-print, rail-click:<id>, rail-menu:<id>[:<item>]: the Agents side's rows, a click on one, its right-click menu.
                    if action == "rail-print" { FileHandle.standardError.write("rail: \(c.rootView.sidebar.rail.devRows)\n".data(using: .utf8)!) }
                    if action.hasPrefix("rail-click:") { c.rootView.sidebar.rail.devClick(String(action.dropFirst(11))) }
                    if action.hasPrefix("rail-menu:") {
                        let f = action.dropFirst(10).split(separator: ":", maxSplits: 1).map(String.init)
                        FileHandle.standardError.write("rail menu: \(c.rootView.sidebar.rail.devMenu(f[0], pick: f.count > 1 ? f[1] : nil))\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("project-sheet-press:"), let sheet = ProjectSheet.devCurrent(in: c.window) {
                        let id = String(action.dropFirst(20))
                        if !sheet.devPress(id) { FileHandle.standardError.write("sheet: nothing to press called \(id); there are \(sheet.devHits)\n".data(using: .utf8)!) }
                    }
                    // sheet-choose:<value>: picks it in a sheet's dropdown (the New worker sheet's Copy from), as its menu would.
                    if action.hasPrefix("sheet-choose:"), let sheet = ProjectSheet.devCurrent(in: c.window) {
                        let v = String(action.dropFirst(13))
                        if !sheet.devPick(v) { FileHandle.standardError.write("sheet: no choice called \(v)\n".data(using: .utf8)!) }
                    }
                    if action.hasPrefix("chat-attach:"), let ctl = c.activeTab?.focusedPane.chat {
                        ctl.add(action.dropFirst(12).split(separator: "|").map { URL(fileURLWithPath: String($0)) })
                    }
                    if action == "chat-read-mode", let pane = c.activeTab?.focusedPane { pane.chat?.readMode(pane) }
                    // chat-strip:<start|end>: the rows of pictures (the box's, and each message's) scrolled to an end.
                    if action.hasPrefix("chat-strip:"), let v = c.activeTab?.focusedPane.chat?.view {
                        let end = action.hasSuffix(":end")
                        let clip = v.attachScroll.contentView
                        clip.scroll(to: NSPoint(x: end ? max(0, v.attachments.frame.width - clip.bounds.width) : 0, y: 0))
                        v.attachScroll.reflectScrolledClipView(clip)
                        v.canvas.devScrollStrips(toEnd: end)
                    }
                    // Exercise capture and restore without running another shell or printing the ID.
                    if action == "check-codex-restore", let tab = c.activeTab,
                       let conversation = CodexSessions.conversation(of: tab.focusedPane) {
                        let saved = tab.savedState(group: nil)
                        let copy = TabSession(restoring: saved)
                        let matches = copy.focusedPane.pendingCommand?.hasSuffix(" resume " + conversation.id) == true
                        FileHandle.standardError.write(Data("codex restore matches=\(matches) chat=\(copy.focusedPane.restoredFrom?.chat == true)\n".utf8))
                    }
                    if action == "print-chat", let ctl = c.activeTab?.focusedPane.chat {
                        FileHandle.standardError.write("chat: plans=\(ctl.planState) workers=\(ctl.workerState) arming=\(ctl.arming ?? "-") input=\(ctl.view.input.string) model=\(ctl.modelLabel) mode=\(ctl.mode)\n".data(using: .utf8)!)
                    }
                    if action == "chat-print", let ctl = c.activeTab?.focusedPane.chat {
                        // What the chat shows: whose it is, each thing in the conversation, and what's under it.
                        let v = ctl.view.canvas
                        var out = "chat-print: \(ctl.agentName) shown=\(ctl.shown) model=\(ctl.modelLabel) usage=\(ctl.usage.map { "\($0)" } ?? "-") busy=\(v.busy ?? "-") box=\(String(reflecting: ctl.view.input.string)) hint=\(ctl.view.placeholder)\n"
                        for i in v.items { out += "  \(String(String(describing: i.kind).replacingOccurrences(of: "\n", with: "⏎").prefix(400)))\(v.sentImages[i.id].map { " [\($0.count) pictures]" } ?? "")\n" }
                        for p in v.sendingNow { out += "  sending: \(p.text)\n" }
                        for p in v.queuedNow { out += "  queued: \(p.text)\n" }
                        if let q = v.question { out += "  asks: \(q)\n" }
                        for a in v.threads.asks { out += "  needs you: \(a.worker ?? "-"): \(a.text)\n" }
                        FileHandle.standardError.write(out.data(using: .utf8)!)
                    }
                    if action == "chat-send", let v = c.activeTab?.focusedPane.chat?.view { v.submit() }
                    // The pane's last rows with anything on them, as the status is read from them.
                    if action.hasPrefix("print-foot:"), let t = c.activeTab?.focusedPane.terminal {
                        let rows = (0..<t.rows).map { t.screen[$0].text() }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                        FileHandle.standardError.write((rows.suffix(Int(action.dropFirst(11)) ?? 8).map { "foot: " + $0.prefix(110) }.joined(separator: "\n") + "\n").data(using: .utf8)!)
                    }
                    // chat-copy:<n>: the pointer over the nth thing with a Copy button (from 0), and a click on it; what was copied.
                    if action.hasPrefix("chat-copy:"), let v = c.activeTab?.focusedPane.chat?.view { v.canvas.devCopy(Int(action.dropFirst(10)) ?? 0) }
                    // chat-ctrl-r[:box]: that key, in the conversation (or the box), as after picking text there.
                    if action.hasPrefix("chat-ctrl-r"), let v = c.activeTab?.focusedPane.chat?.view, let w = c.window,
                       let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                context: nil, characters: "\u{12}", charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15) {
                        (action.hasSuffix(":box") ? v.input : v.canvas).keyDown(with: e)
                        FileHandle.standardError.write("chat-ctrl-r: box=\(v.input.string.debugDescription) selected=\(v.canvas.selectedText ?? "-")\n".data(using: .utf8)!)
                    }
                    if action == "chat-esc" { c.activeTab?.focusedPane.chat?.interrupt() }
                    // What the chat thinks Claude's doing, what waits, what's in its box and Claude Code's, and its last messages.
                    if action == "print-stop", let pane = c.activeTab?.focusedPane, let ctl = pane.chat {
                        let v = ctl.view, t = pane.terminal
                        let last = v.canvas.items.suffix(4).map { item -> String in
                            switch item.kind { case .user(let t): return "you:" + t.prefix(40); case .assistant(let t): return "claude:" + t.prefix(30); case .notice(let t): return "notice:" + t; default: return "other" }
                        }
                        FileHandle.standardError.write(("stop: busy=\(v.canvas.busy ?? "-") status=\(pane.agent.map { "\($0.status)" } ?? "-") waiting=\(v.canvas.waiting.map(\.text)) box=\(v.input.string.debugDescription)"
                            + " claudes=\((ChatLog.promptBox((0..<t.rows).map { t.screen[$0].text() }, cursorRow: t.cursorY) ?? "").debugDescription) side=\(v.canvas.side.map { s in "\(s.exchanges.map { ($0.question ?? "?") + "=" + $0.answer.prefix(30) + ($0.asking ? "…" : "") }) ↑\(s.above) ↓\(s.below) at \(v.canvas.sideShown)\(s.loading ? " loading" : "") lines=\(s.exchanges.map { $0.answer.split(separator: "\n").count })" } ?? "-") last=\(last) title=\((t.title ?? "").debugDescription)\n").data(using: .utf8)!)
                    }
                    if action == "print-chat-fade", let v = c.activeTab?.focusedPane.chat?.view { FileHandle.standardError.write((v.devFade + "\n").data(using: .utf8)!) }
                    // chat-scroll:<points|bottom|top>: the conversation scrolled by that much, or to an end (as a scroll would).
                    if action.hasPrefix("chat-scroll:"), let v = c.activeTab?.focusedPane.chat?.view, let sv = v.canvas.enclosingScrollView {
                        let arg = String(action.dropFirst(12))
                        let maxY = max(0, v.canvas.frame.height - sv.contentSize.height)
                        let y = arg == "bottom" ? maxY : arg == "top" ? 0 : min(maxY, max(0, v.canvas.visibleRect.minY + (Double(arg) ?? 0)))
                        sv.contentView.scroll(to: NSPoint(x: 0, y: y))
                        sv.reflectScrolledClipView(sv.contentView)
                    }
                    // print-edge, edge-hover:<agent.0|files|list|off>, edge-press:<id>: the edge strip (Pills go › Edge strip).
                    // pill-fold: the agents pill's arrow (every project opened out into its Lead and workers, or folded).
                    // print-term-frame: the focused terminal's frame in the window, its grid, and whether its size is held back from
                    // what runs in it (a sidebar sliding).
                    if action == "print-term-frame", let p = c.activeTab?.focusedPane {
                        let f = p.convert(p.bounds, to: nil)
                        FileHandle.standardError.write("term-frame: x=\(Int(f.minX)) w=\(Int(f.width)) cols=\(p.terminal.cols) held=\(TerminalView.holdingPTYSize)\n".data(using: .utf8)!)
                    }
                    // print-field-editor: the text being typed's box (the field editor, its clip, the field) and insets.
                    if action == "print-field-editor", let tv = c.window?.firstResponder as? NSTextView {
                        let clip = tv.superview, field = clip?.superview
                        FileHandle.standardError.write(("field-editor: tv=\(tv.frame) inset=\(tv.textContainerInset) pad=\(tv.textContainer?.lineFragmentPadding ?? -1) "
                            + "clip=\(clip.map { "\($0.frame) \(type(of: $0))" } ?? "-") field=\(field.map { "\($0.bounds) \(type(of: $0))" } ?? "-") "
                            + "bounds.origin=\(clip?.bounds.origin ?? .zero)\n").data(using: .utf8)!)
                    }
                    if action == "pill-fold" { c.rootView.edgeStrip.toggleFold(); AgentsRunning.shared.relayoutPills() }
                    if action == "print-edge" { FileHandle.standardError.write((c.rootView.edgeStrip.devState + "\n").data(using: .utf8)!) }
                    if action.hasPrefix("edge-hover:") { let id = String(action.dropFirst(11)); c.rootView.edgeStrip.hover = id == "off" ? nil : id }
                    // edge-scroll:<points|top|bottom>: scrolls the strip's part above the extensions' icons.
                    if action.hasPrefix("edge-scroll:") { c.rootView.edgeStrip.devScroll(String(action.dropFirst(12))) }
                    // edge-press:<id>, edge-press-cmd:<id> (with ⌘ held), edge-menu:<id> (its right-click menu): an icon at the
                    // bottom is ext.<extension id> or site:<site name>.
                    if action.hasPrefix("edge-press:") || action.hasPrefix("edge-press-cmd:") {
                        let cmd = action.hasPrefix("edge-press-cmd:")
                        if !c.rootView.edgeStrip.devPress(String(action.dropFirst(cmd ? 15 : 11)), command: cmd) {
                            FileHandle.standardError.write("edge: nothing to press\n".data(using: .utf8)!)
                        }
                    }
                    if action.hasPrefix("edge-menu:"), !c.rootView.edgeStrip.devMenu(String(action.dropFirst(10))) {
                        FileHandle.standardError.write("edge: no menu there\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("chat-dump:"), let v = c.activeTab?.focusedPane.chat?.view {
                        // Every item the chat has, one line each (kind and id), to a file.
                        let lines = v.canvas.items.map { item -> String in
                            switch item.kind {
                            case .user(let t): return "user \(item.id) " + t.prefix(60).replacingOccurrences(of: "\n", with: " ")
                            case .assistant(let t): return "claude \(item.id) " + t.prefix(60).replacingOccurrences(of: "\n", with: " ")
                            default: return "other \(item.id)"
                            }
                        }
                        try? lines.joined(separator: "\n").write(toFile: String(action.dropFirst(10)), atomically: true, encoding: .utf8)
                    }
                    if action == "chat-no-return" { ChatController.devNoReturn = true }
                    // As a click on the Chat side of the switch (it stays chosen).
                    if action == "chat-show", let p = c.activeTab?.focusedPane { p.updateChat(); p.chat?.toggle.onPick?(true) }
                    if action.hasPrefix("chat-select:"), let v = c.activeTab?.focusedPane.chat?.view {
                        // chat-select:<x1>:<y1>:<x2>:<y2>, fractions of the conversation in view: a drag selecting text.
                        let f = action.dropFirst(12).split(separator: ":").compactMap { Double($0) }
                        if f.count == 4 {
                            let t = v.canvas.devSelect(from: NSPoint(x: f[0], y: f[1]), to: NSPoint(x: f[2], y: f[3]))
                            FileHandle.standardError.write("chat selected: \(t.map { "[" + $0.replacingOccurrences(of: "\n", with: "⏎") + "]" } ?? "nothing")\n".data(using: .utf8)!)
                        }
                    }
                    // chat-needs-hover:<hit id>: the pointer over that part of "Needs you" (need.<row>, need.reply.<row>, need.close.<row>;
                    // chat-press:need.toggle opens it); print-needs: what's in it.
                    if action.hasPrefix("chat-needs-hover:"), let v = c.activeTab?.focusedPane.chat?.view {
                        v.needs.hover = String(action.dropFirst(17))
                        v.needs.display()
                    }
                    if action == "print-needs", let v = c.activeTab?.focusedPane.chat?.view {
                        let rows = v.needs.asks.map { "\($0.kind) \($0.worker ?? "Lead"): \($0.text)" }
                        FileHandle.standardError.write("needs: \(v.needs.isHidden ? "hidden" : v.needs.open ? "open" : "folded") \(rows) flashed=\(v.canvas.flashedItem?.id ?? "-") y=\(Int(v.canvas.visibleRect.minY))\n".data(using: .utf8)!)
                    }
                    // chat-focus:<name|off>: only what's about that worker, as a click on its name; chat-press:worker.<name> and
                    // filter.everyone, filter.words, filter.menu, filter.left and filter.right are the header's; chat-press:others.<item id>
                    // a line in place of what's left out; chat-press:pill.close the pill's ✕ in the box. chat-filter-scroll:
                    // <points|start|middle|end>: the header's workers scrolled; print-chat-focus: what shows.
                    if action.hasPrefix("chat-focus:"), let v = c.activeTab?.focusedPane.chat?.view {
                        let name = String(action.dropFirst(11)), from = CACurrentMediaTime()
                        v.focus(on: name == "off" ? nil : name)
                        let laid = CACurrentMediaTime()
                        v.window?.displayIfNeeded()
                        CATransaction.flush()
                        FileHandle.standardError.write(String(format: "chat-focus %@: %.1fms, and %.1fms to draw\n", name, (laid - from) * 1000, (CACurrentMediaTime() - laid) * 1000).data(using: .utf8)!)
                    }
                    // chat-name:<name>: a click on the first of that worker's names in view in the conversation's text; chat-name-drag:
                    // <name>: a drag across it (what it picked is printed).
                    if action.hasPrefix("chat-name:") || action.hasPrefix("chat-name-drag:"), let v = c.activeTab?.focusedPane.chat?.view {
                        let name = String(action[action.index(after: action.firstIndex(of: ":")!)...]), drag = action.hasPrefix("chat-name-drag:")
                        v.canvas.display()
                        if let r = v.canvas.devName(name) {
                            let from = v.canvas.convert(NSPoint(x: drag ? r.minX - 3 : r.midX, y: r.midY), to: nil), to = v.canvas.convert(NSPoint(x: drag ? r.maxX + 40 : r.midX, y: r.midY), to: nil)
                            func send(_ type: NSEvent.EventType, _ p: NSPoint, _ act: (NSEvent) -> Void) {
                                NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: c.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1).map(act)
                            }
                            v.canvas.pointerMoved(to: from)
                            send(.leftMouseDown, from, v.canvas.mouseDown)
                            if drag { send(.leftMouseDragged, to, v.canvas.mouseDragged) }
                            send(.leftMouseUp, to, v.canvas.mouseUp)
                            FileHandle.standardError.write("\(action): shows \(v.canvas.focus ?? "everyone"), picked \(v.canvas.selectedText.map { "[\($0)]" } ?? "nothing")\n".data(using: .utf8)!)
                        } else { FileHandle.standardError.write("\(action): not in view\n".data(using: .utf8)!) }
                    }
                    if action.hasPrefix("chat-filter-scroll:"), let v = c.activeTab?.focusedPane.chat?.view { v.header.filter.devScroll(String(action.dropFirst(19))) }
                    if action == "print-chat-focus", let v = c.activeTab?.focusedPane.chat?.view {
                        v.displayIfNeeded()
                        FileHandle.standardError.write((v.devFocus + "\n").data(using: .utf8)!)
                    }
                    // chat-pick:<text>: that text picked in the conversation (then chat-press:reply.selection).
                    if action.hasPrefix("chat-pick:"), let v = c.activeTab?.focusedPane.chat?.view {
                        let found = v.canvas.devPick(String(action.dropFirst(10)))
                        v.canvas.display()
                        FileHandle.standardError.write("chat-pick: \(found ? "[\(v.canvas.selectedText ?? "-")] of \(v.canvas.selectedWorker ?? "nobody")" : "not there")\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("chat-cmd:"), let v = c.activeTab?.focusedPane.chat?.view, let w = c.window {
                        // ⌘<key> in the chat's box, as the window and the menu would take it.
                        w.makeFirstResponder(v.input)
                        let k = String(action.dropFirst(9))
                        let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: w.windowNumber, context: nil,
                                                 characters: k, charactersIgnoringModifiers: k, isARepeat: false, keyCode: k == "v" ? 9 : k == "z" ? 6 : 0)!
                        let sel = k == "v" ? #selector(NSText.paste(_:)) : Selector(("undo:"))
                        FileHandle.standardError.write("target \(k): \(String(describing: NSApp.target(forAction: sel).map { type(of: $0) }))\n".data(using: .utf8)!)
                        if k == "v" {
                            let item = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
                            FileHandle.standardError.write("paste enabled: \(v.input.validateMenuItem(item))\n".data(using: .utf8)!)
                            v.input.paste(nil)
                        }
                        let byWindow = w.performKeyEquivalent(with: e)
                        let byMenu = byWindow ? false : (NSApp.mainMenu?.performKeyEquivalent(with: e) ?? false)
                        FileHandle.standardError.write("chat-cmd \(k): window=\(byWindow) menu=\(byMenu) responder=\(String(describing: w.firstResponder.map { type(of: $0) })) input=\(v.input.string) images=\(v.controller?.images ?? [])\n".data(using: .utf8)!)
                    }
                    if action == "chat-open-tools", let v = c.activeTab?.focusedPane.chat?.view { v.canvas.devOpenAll() }
                    if action.hasPrefix("sidebar-slide:") { c.rootView.sidebar.devSlide(Int(action.dropFirst(14)) ?? 0) }
                    if action.hasPrefix("sidebar-mode:") { c.rootView.sidebar.mode = FileSidebarView.Mode(rawValue: String(action.dropFirst(13))) ?? .files }
                    if action.hasPrefix("ext-page:") { Extensions.showPage(String(action.dropFirst(9)), in: c.activeTab) }
                    if action.hasPrefix("ext-sidebar:") {
                        let wish = String(action.dropFirst(12))
                        DevExtensionSidebar.wish = wish == "off" ? nil : wish
                        if let page = c.activeTab?.editor?.pageView {
                            NotificationCenter.default.post(name: .solanumExtensionSidebarChanged, object: page)
                        }
                    }
                    if action.hasPrefix("sidebar-pick:"), let i = Int(action.dropFirst(13)) { c.rootView.sidebar.devPick(i) }
                    if action == "print-ext-sidebar" {
                        let r = c.rootView
                        let saved = UserDefaults.standard.object(forKey: "solanum.sidebar.visible").map { "\($0)" } ?? "unset"
                        FileHandle.standardError.write(("ext-sidebar: visible(user)=\(r.sidebarVisible) saved=\(saved) stepsAside=\(r.sidebarStepsAside) "
                            + "showing=\(r.sidebarShowing) \(r.sidebar.devExtensionState) sidebar.w=\(Int(r.sidebar.frame.width)) "
                            + "terminals.x=\(Int(r.columnArea.minX))\n").data(using: .utf8)!)
                    }
                    if action.hasPrefix("worker-pretend:") {
                        // A worker as if its Claude Code were in that state, with what it has changed and is doing.
                        let f = action.dropFirst(15).split(separator: ":", maxSplits: 5).map(String.init)
                        if f.count >= 2, let t = c.allTabs.first(where: { $0.worker?.name == f[0] }), let w = t.worker {
                            t.focusedPane.devPretendClaude(f[1] == "working" ? .working : f[1] == "done" ? .done : .waiting)
                            if f.count >= 5 {
                                Projects.devFrozenLive = true
                                w.live = .init(added: Int(f[2]) ?? 0, removed: Int(f[3]) ?? 0, commits: Int(f[4]) ?? 0, uncommitted: 0, activity: f.count > 5 ? f[5] : nil)
                                if w.live.commits > 0 { w.lastMerge = .clean }
                            }
                            NotificationCenter.default.post(name: .solanumProjectsChanged, object: nil)
                        }
                    }
                    if action == "print-rail" {
                        let r = c.rootView.sidebar.rail
                        FileHandle.standardError.write("rail: mode=\(c.rootView.sidebar.mode) hidden=\(r.isHiddenOrHasHiddenAncestor) height=\(Int(r.frame.height)) pill=\(c.agentsPillIfMade?.shown == true) agents=\(AgentsRunning.shared.devState)\n".data(using: .utf8)!)
                    }
                    if action.hasPrefix("review-") || action == "print-review" { ProjectReview.devAction(action, in: c) }
                    if action == "print-reports" {
                        for p in Projects.projectsWaiting() { FileHandle.standardError.write("waiting for \(p.name):\n\(ProjectReports.message(p.pending))\n--\n".data(using: .utf8)!) }
                    }
                    if action == "group-picked" { c.focused.addToNewGroup(c.tabBar.selectedTabs) }
                    if action == "name-tabs" { for (ci, col) in c.columns.enumerated() { for (i, t) in col.tabs.enumerated() { col.renameTab(t, to: "\(ci == 0 ? "T" : "R")\(i)") } } }
                    if action.hasPrefix("cmd-click-tab:"), let i = Int(action.dropFirst(14)), let w = c.window {
                        // A ⌘-click on tab i (picks it for a multi-tab action).
                        let bar = c.tabBar
                        bar.layoutSubtreeIfNeeded()
                        let x = bar.layoutSummary.split(separator: "\n").first { $0.hasPrefix("tab\(i) ") }
                            .flatMap { $0.split(separator: "=").last?.split(separator: "-").compactMap { Double($0) } }
                        if let x, x.count == 2 {
                            let loc = bar.convert(NSPoint(x: (x[0] + x[1]) / 2, y: bar.bounds.midY), to: nil)
                            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                                if let e = NSEvent.mouseEvent(with: type, location: loc, modifierFlags: [.command], timestamp: 0, windowNumber: w.windowNumber,
                                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                                    type == .leftMouseDown ? bar.mouseDown(with: e) : bar.mouseUp(with: e)
                                }
                            }
                        }
                    }
                    if action == "history" { pane.showHistory(nil) }
                    // theme-new copies the current theme into a new custom one and opens it in the editor;
                    // theme-bg:<hex> then recolors the active custom theme's background the way the editor does.
                    if action == "theme-new" { SettingsWindowController.shared.present(); SettingsWindowController.shared.edit(ThemeLibrary.duplicate(Config.shared.theme)) }
                    if action.hasPrefix("theme-bg:") {
                        var t = Config.shared.theme
                        if t.isCustom {
                            t.background = NSColor(hex: String(action.dropFirst(9)))
                            t.background2 = nil
                            ThemeLibrary.save(t)
                            Config.shared.commit()
                        }
                    }
                    if action.hasPrefix("insert-command:") { pane.insertCommand(String(action.dropFirst(15)), run: false) }
                    if action.hasPrefix("history-query:") {
                        let q = String(action.dropFirst(14))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            if let f = c.window?.firstResponder as? NSTextView, let field = f.delegate as? NSTextField {
                                field.stringValue = q
                                NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
                            }
                        }
                    }
                    // select-input:<from>:<to> selects characters from..<to of the command being typed, then deletes them.
                    if action.hasPrefix("select-input:"), let b = pane.terminal.currentBlock, let line = b.commandLine {
                        let n = action.dropFirst(13).split(separator: ":").compactMap { Int($0) }
                        if n.count == 2 {
                            let a = GridPos(line: line, col: b.commandCol + n[0]), z = GridPos(line: line, col: b.commandCol + n[1] - 1)
                            pane.selection = Selection(mode: .char, aStart: a, aEnd: a, hStart: z, hEnd: z)
                            pane.deleteSelectedInput()
                        }
                    }
                    if action.hasPrefix("select-cmd:"), let b = pane.terminal.currentBlock, let line = b.commandLine {
                        // select-cmd:<from>:<to> — selects characters of the command being typed (without deleting them).
                        let n = action.dropFirst(11).split(separator: ":").compactMap { Int($0) }
                        if n.count == 2 {
                            let a = GridPos(line: line, col: b.commandCol + n[0]), z = GridPos(line: line, col: b.commandCol + n[1] - 1)
                            pane.selection = Selection(mode: .char, aStart: a, aEnd: a, hStart: z, hEnd: z)
                        }
                    }
                    if action.hasPrefix("sheet-"), let sv = c.activeTab?.editor?.devSheet {
                        // sheet-sort:<col>:<asc|desc>, sheet-scroll:<y>, sheet-set:<row>:<col>:<value> (in shown rows).
                        let f = action.split(separator: ":", maxSplits: 3).map(String.init)
                        if f[0] == "sheet-sort", f.count == 3, let col = Int(f[1]) { sv.grid.sort(by: col, ascending: f[2] == "asc") }
                        if f[0] == "sheet-scroll", f.count == 2, let y = Double(f[1]) { sv.grid.scroll(NSPoint(x: 0, y: y)) }
                        if f[0] == "sheet-set", f.count == 4, let r = Int(f[1]), let col = Int(f[2]) { sv.grid.devSet(r, col, f[3]) }
                    }
                    if action.hasPrefix("type:") { pane.send(String(action.dropFirst(5)).replacingOccurrences(of: "\\r", with: "\r")) }
                    if action.hasPrefix("newtab-run:") { c.addTab(cwd: nil).focusedPane.pendingCommand = String(action.dropFirst(11)) }
                    if action == "git-branches" { c.git?.showBranches() }
                    if action == "open-config" { (NSApp.delegate as? AppDelegate)?.openConfigFile(nil) }
                    if action.hasPrefix("open-file:"), let fs = c.activeTab?.focusedPane.fileSystem { c.activeTab?.openFile(fs, String(action.dropFirst(10))) }
                    if action.hasPrefix("collapse-group:"), let i = Int(action.dropFirst(15)), c.groups.indices.contains(i) {
                        c.focused.setCollapsed(c.groups[i], true)
                    }
                    // toggle-group:<i> — as clicking that group's chip does: open it if it's closed, close it if it's open.
                    if action.hasPrefix("toggle-group:"), let i = Int(action.dropFirst(13)), c.groups.indices.contains(i) {
                        c.focused.setCollapsed(c.groups[i], !c.groups[i].collapsed)
                    }
                    if action == "nomai-read" {
                        func bars(_ v: NSView) -> [StatusBarView] { (v as? StatusBarView).map { [$0] } ?? v.subviews.flatMap(bars) }
                        c.window?.contentView.map(bars)?.first?.devClickMoon()
                    }
                    if action.hasPrefix("quantum:"), let spot = QuantumMoon.Spot.allCases.first(where: { "\($0)" == action.dropFirst(8) }) {
                        QuantumMoon.move(to: spot)
                    }
                    if action.hasPrefix("theme:") {
                        Config.shared.themeName = String(action.dropFirst(6))
                        FontSet.invalidate()
                        NotificationCenter.default.post(name: .solanumConfigChanged, object: nil)
                    }
                }
            }
            run(0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            let target: NSWindow?
            switch env["SOLANUM_SNAPSHOT_WINDOW"] {
            case "settings": target = SettingsWindowController.shared.window
            default: target = wc()?.window
            }
            guard let w = target, let v = w.contentView,
                  let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(2) }
            // The behind-window blur can't be captured offscreen; hide it so the themed background shows.
            v.subviews.compactMap { $0 as? NSVisualEffectView }.forEach { $0.isHidden = true }
            v.cacheDisplay(in: v.bounds, to: rep)
            // Composite onto the theme background since blur isn't captured.
            let img = NSImage(size: v.bounds.size)
            img.lockFocus()
            Config.shared.theme.background.setFill()
            NSRect(origin: .zero, size: v.bounds.size).fill()
            // Blended over it: a plain draw copies the capture's alpha, leaving see-through holes where the background is
            // translucent (background-opacity) or a view clears behind its text.
            rep.draw(in: NSRect(origin: .zero, size: v.bounds.size), from: .zero, operation: .sourceOver, fraction: 1,
                     respectFlipped: false, hints: nil)
            img.unlockFocus()
            if let tiff = img.tiffRepresentation, let bmp = NSBitmapImageRep(data: tiff),
               let png = bmp.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: out))
            }
            if env["SOLANUM_SNAPSHOT_KEEP"] == nil {
                for c in NSApp.windows.compactMap({ $0.windowController as? TerminalWindowController }) { c.tabs.forEach { $0.terminateAll() } }
                exit(0)
            }
        }
    }
}

/// Dev aid (ext-sidebar:<standard|hidden|custom>): makes the extension page showing ask for that sidebar, to try what
/// the window does with each (`ExtensionSidebar`) without an extension that wants it. Set only by snapshot runs.
enum DevExtensionSidebar {
    static var wish: String?
    private static weak var samplePage: AnyObject?
    private static var sample: DevSampleSidebarView?

    static func forced(for page: AnyObject) -> ExtensionSidebar? {
        switch wish {
        case "standard": return .standard
        case "hidden": return .hidden
        case "custom":
            if sample == nil || samplePage !== page {
                sample = DevSampleSidebarView()
                samplePage = page
            }
            return .custom(sample!)
        default: return nil
        }
    }
}

/// The sample extension sidebar for `DevExtensionSidebar`: a few rows drawn in the theme's colors.
final class DevSampleSidebarView: NSView, ExtensionSidebarView {
    var title: String { "Sample Sidebar" }
    var subtitle: String? { "From the page · 3 items" }
    override var isFlipped: Bool { true }
    func applyTheme() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let th = Config.shared.theme
        let font = NSFont.systemFont(ofSize: 12)
        for (i, name) in ["First item", "Second item", "Third item"].enumerated() {
            let r = NSRect(x: 8, y: 8 + CGFloat(i) * 26, width: bounds.width - 16, height: 22)
            if i == 0 {
                th.accent.withAlphaComponent(0.25).setFill()
                NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
            }
            (name as NSString).draw(at: NSPoint(x: r.minX + 8, y: r.minY + 3), withAttributes: [.font: font, .foregroundColor: th.foreground])
        }
    }
}

extension TerminalView {
    /// Scrolls, resizes, repaints or searches this pane step by step and prints the app's CPU time and instructions
    /// for each (instructions barely move when the Mac is busy with something else).
    func devBench(_ args: [String]) {
        guard let what = args.first, let w = window, let steps = args.dropFirst().first.flatMap({ Int($0) }) else { return }
        func used() -> (ms: Double, instructions: Double) {
            var i = rusage_info_v4(), tb = mach_timebase_info_data_t()
            mach_timebase_info(&tb)
            withUnsafeMutablePointer(to: &i) { p in p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
            return (Double(i.ri_user_time + i.ri_system_time) * Double(tb.numer) / Double(tb.denom) / 1e6, Double(i.ri_instructions) / 1e6)
        }
        let start = used(), size = w.frame.size
        var slowest = 0.0
        func step(_ n: Int) {
            guard n < steps else {
                w.setFrame(NSRect(origin: w.frame.origin, size: size), display: true)
                let end = used()
                FileHandle.standardError.write(String(format: "bench %@: %.2f ms, %.1f Minstr a step (slowest %.1f ms), %d lines\n", what, (end.ms - start.ms) / Double(steps),
                                                      (end.instructions - start.instructions) / Double(steps), slowest, terminal.scrollback.count).data(using: .utf8)!)
                return
            }
            let t = CACurrentMediaTime(), d = CGFloat(n % 40 < 20 ? n % 40 : 40 - n % 40) * 8
            switch what {
            case "scroll": scrollOffset = min(3 * n, maxScrollOffset); needsDisplay = true
            case "width": w.setFrame(NSRect(x: 0, y: 0, width: size.width - d, height: size.height), display: true)
            case "height": w.setFrame(NSRect(x: 0, y: 0, width: size.width, height: size.height - d), display: true)
            case "find": performSearch(["s", "se", "ses", "sess"][n % 4])
            default: needsDisplay = true
            }
            w.displayIfNeeded()
            CATransaction.flush()
            slowest = max(slowest, (CACurrentMediaTime() - t) * 1000)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { step(n + 1) }
        }
        step(0)
    }
}
