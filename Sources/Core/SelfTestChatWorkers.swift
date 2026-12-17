import Foundation

// Core checks for whose each part of a Lead's chat is, quoting replies, and what waits for the user (ChatWorkers.swift).

extension ChatWorkers {
    static func selfTest(_ report: (String, Bool, String) -> Void) {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { report(name, ok, detail) }
        let names = WorkerNames(["fix-login", "csv-export", "perf", "perf-windows", "docs"])
        func named(_ s: String) -> [String] { names.named(in: s) }

        // Names.
        check("workers: names, whole ones only", named("perf-windows and fix-login are done") == ["perf-windows", "fix-login"]
              && named("the fix-logins, my-fix-login, fix-login.swift, a/fix-login/b") == [] && named("On solanum/fix-login. Then fix-login.") == ["fix-login"])
        check("workers: an everyday word only where it's meant", named("I updated the docs and perf is fine") == [] && named("docs is done") == ["docs"]
              && named("See docs/setup.md") == [] && named("merge \"docs\" now") == ["docs"]
              && names.mentions(in: [.init(text: "merge "), .init(text: "docs", strong: true)]).map(\.name) == ["docs"])
        check("workers: none to look for", WorkerNames([]).named(in: "fix-login") == [])

        // One reply's blocks.
        func whose(_ text: String, turn: String? = nil) -> [String] {
            var b = WorkerBlocks(names: names, turn: turn)
            return MarkdownDoc.parse(text).map { b.next($0).worker ?? "-" }
        }
        let mixed = "Two finished. Three things need your answer:\n\n1. **fix-login:** Should an empty name show an error?\n2. csv-export: Do you want a setting for dates?\n3. fix-login: OK to delete the old screen?\n\nfix-login and csv-export both changed `Session.swift`."
        check("workers: three questions from two workers", whose(mixed) == ["-", "fix-login", "csv-export", "fix-login", "-"], "\(whose(mixed))")
        check("workers: a reply to one worker's report is about it", whose("It's done.\n\nReady to merge.", turn: "fix-login") == ["fix-login", "fix-login"]
              && whose("It's done.\n\ncsv-export is still going.\n\nBoth fix-login and csv-export are.", turn: "fix-login") == ["fix-login", "csv-export", "-"])
        check("workers: under a heading", whose("## fix-login\n\nDone.\n\n- a\n- b\n\n## csv-export\n\nGoing.\n\n## Next\n\nWait.") ==
              ["fix-login", "fix-login", "fix-login", "fix-login", "csv-export", "csv-export", "-", "-"])
        check("workers: under an item, or a line that leads into a list", whose("- fix-login:\n  - one\n  - two\n- other") == ["fix-login", "fix-login", "fix-login", "-"]
              && whose("fix-login needs two answers:\n\n1. This?\n2. That?\n\nThanks.") == ["fix-login", "fix-login", "fix-login", "-"],
              "\(whose("- fix-login:\n  - one\n  - two\n- other")) \(whose("fix-login needs two answers:\n\n1. This?\n2. That?\n\nThanks."))")
        let titled = "Two are at it.\n\n**`fix-login`: the sign-in**\n- one\n- two\n\n**What csv-export does**\n\n- three\n- four\n\n**How it's checked:** both run.\n- five\n\nMerged fix-login today.\n\n- six"
        check("workers: a list under a worker's title, with or without a colon at its end, and not under a passing mention",
              whose(titled) == ["-", "fix-login", "fix-login", "fix-login", "csv-export", "csv-export", "csv-export", "-", "-", "fix-login", "-"], "\(whose(titled))")
        check("workers: code goes with what's above it, and isn't read for names", whose("fix-login: ran this\n\n```\ncsv-export\n```") == ["fix-login", "fix-login"])
        func tag(_ text: String) -> String? {
            var b = WorkerBlocks(names: names, turn: nil)
            guard let block = MarkdownDoc.parse(text).first, case .paragraph(let spans) = block, let t = b.next(block).tag else { return nil }
            return t.name + "|" + spans[t.piece...].enumerated().map { $0 == 0 ? String($1.text[t.rest...]) : $1.text }.joined()
        }
        check("workers: a point's tag", tag("**fix-login:** Should it?") == "fix-login|Should it?" && tag("**fix-login**: Should it?") == "fix-login|Should it?"
              && tag("fix-login — should it?") == "fix-login|should it?" && tag("[fix-login] should it?") == "fix-login|should it?"
              && tag("`docs` - go") == "docs|go" && tag("fix-login is done") == nil && tag("Merge fix-login: now") == nil && tag("**fix-login**") == nil,
              "\([tag("**fix-login:** Should it?"), tag("**fix-login**: Should it?"), tag("fix-login — should it?"), tag("[fix-login] should it?"), tag("`docs` - go")])")

        // A chat's items.
        func item(_ id: String, _ k: ChatItem.Kind) -> ChatItem { ChatItem(id: id, kind: k) }
        let asksText = "[Solanum] \"csv-export\" is asking something and is stopped until it's answered:\nWhich?\n  1. A\nAnswer it with answer_worker (name \"csv-export\")."
        let chat = [item("u1", .user("go")), item("a0", .assistant("All running.")),
                    item("s1", .solanum("[Solanum] A worker finished:\n\nfix-login finished its turn (6 min).\nIts last message:\n> Like csv-export.")),
                    item("t1", .tools([ChatTool(id: "x", name: "mcp__solanum__worker_diff", summary: "", workers: ["fix-login"])])), item("a1", .assistant("Good. Want me to merge it?")),
                    item("s2", .solanum("[Solanum] From \"csv-export\": Should dates be ISO?")), item("a2", .assistant("I said ISO.")),
                    item("s3", .solanum(asksText)), item("a3", .assistant("Which of the two?\n\nfix-login: OK to delete the old screen?")),
                    item("s4", .solanum("[Solanum] 2 worker reports:\n\nfix-login finished its turn (1 min).\n\ncsv-export finished its turn (2 min).")), item("a4", .assistant("Both in."))]
        let turns = turns(chat, names: names)
        check("workers: a chat's turns", turns.map { $0 ?? "-" } == ["-", "-", "fix-login", "fix-login", "fix-login", "csv-export", "csv-export", "csv-export", "csv-export", "-", "-"], "\(turns)")
        check("workers: the chat's names", Self.names(in: chat) == ["fix-login", "csv-export"])
        check("workers: a worker's note", note("From \"csv-export\": Dates are ISO.") == Note(name: "csv-export", kind: .says, text: "Dates are ISO.")
              && note(String(asksText.dropFirst(10))) == Note(name: "csv-export", kind: .asks, text: "Which?\n  1. A") && note("A worker finished:") == nil)

        // Waiting for you.
        func waits(_ items: [ChatItem], busy: Bool = false, dismissed: Set<String> = []) -> [String] {
            waiting(items, names: names, turns: Self.turns(items, names: names), busy: busy, dismissed: dismissed).map { ($0.worker ?? "-") + "|" + $0.text }
        }
        let all = ["fix-login|Good. Want me to merge it?", "csv-export|Which of the two?", "fix-login|OK to delete the old screen?"]
        check("needs you: what's been asked since your last message", waits(chat) == all, "\(waits(chat))")
        func after(_ m: String, _ more: [ChatItem] = []) -> [String] { waits(chat + [item("u2", .user(m))] + more) }
        func settle(_ s: [String]?) -> ChatItem { var c = ChatTool(id: "t", name: "mcp__solanum__settle_questions", summary: ""); c.settles = s; return item("t9", .tools([c])) }
        check("questions: yes to all of them answers them", after("yes to all") == [] && after("Both, please. Yes") == all && after("ok, do both") == [])
        func one(_ m: String) -> Int { waits([item("a", .assistant("Shall I merge the login fix?")), item("s", .solanum("[Solanum] x")), item("b", .assistant("OK to delete the old screen?")), item("u", .user(m))]).count }
        check("questions: a plain yes or no is to the one just asked", one("yes") == 1 && one("No.") == 1 && one("go ahead") == 1 && one("ok, but keep the old screen's tests, since we delete those in the next release and not before") == 1
              && one("why?") == 2 && after("yes") == all, "\(one("yes")) \(one("go ahead"))")
        check("questions: something else leaves them all", after("what's the weather") == all && after("how are you handling questions btw?") == all
              && after("Ok, now something else entirely: can you look at why the build is so slow on the other machine today") == all)
        check("questions: Claude checks them off, by a few words or in others", after("sure thing", [settle(["merge it"])]) == Array(all.dropFirst()) && after("hm", [settle(["deleting that old screen"])]) == Array(all.prefix(2))
              && after("hm", [settle(nil)]) == [] && after("hm", [settle(["the weather"])]) == all && after("hm", [settle([])]) == all, "\(after("hm", [settle(["deleting that old screen"])]))")
        check("questions: checking them off isn't going on", waits([item("a", .assistant("Shall I go on?")), settle(["something else"])]) == ["-|Shall I go on?"]
              && waits([item("a", .assistant("Shall I go on?")), item("t", .tools([ChatTool(id: "b", name: "Bash", summary: "")]))]) == [])
        check("questions: the latest answered, so are those it stood for", waits([item("a", .assistant("Shall I go on?")), item("u", .user("wait")), item("b", .assistant("Shall I go on?")), item("v", .user("yes"))]) == [])
        func old(_ stay: Int) -> Int { waiting(chat + [item("u2", .user("something else"))], names: names, turns: Self.turns(chat, names: names), busy: false, stay: stay).count }
        check("questions: before they stayed, your next message was the end of them", old(chat.count + 1) == 0 && old(chat.count) == 3)
        let open = waiting(chat, names: names, turns: Self.turns(chat, names: names), busy: false)
        check("questions: the newest at the top, one message's in their order", newestFirst(open).map(\.text) == ["Which of the two?", "OK to delete the old screen?", "Good. Want me to merge it?"] && newestFirst([]).isEmpty, "\(newestFirst(open).map(\.text))")
        check("questions: what the tool answers", ChatQuestions.reply(["merge it", "the weather"], open) == "Checked off 1 question. None of the open ones is: \"the weather\".\nStill open for the user:\n- Which of the two?\n- OK to delete the old screen?"
              && ChatQuestions.reply(nil, open) == "Checked off 3 questions. None are open now." && ChatQuestions.reply([], nil) == "Noted.", ChatQuestions.reply(["merge it", "the weather"], open))
        check("questions: what it's called with", ChatQuestions.settles(["all": true]) == nil && ChatQuestions.settles(["questions": ["a", " "]]) == ["a"] && ChatQuestions.settles(["questions": "a"]) == ["a"] && ChatQuestions.settles([:]) == [])
        let plain = ChatWorkerReader()
        check("questions: an ordinary chat's too", plain.read([item("a", .assistant("Done. Want me to push it?"))], given: [:], busy: false).asks.map(\.text) == ["Done. Want me to push it?"])
        let log = ChatLog(questionsSince: "2026-12-17T00:00:00.000Z")
        func line(_ t: String, _ type: String, _ at: String, _ id: String) -> String { "{\"type\":\"\(type)\",\"uuid\":\"\(id)\",\"timestamp\":\"\(at)\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"\(t)\"}]}}\n" }
        let told = #"{"type":"attachment","uuid":"m","timestamp":"2026-12-16T08:00:00.000Z","attachment":{"type":"mcp_instructions_delta","addedNames":["solanum"],"addedBlocks":["Solanum: call settle_questions first thing."]}}"# + "\n"
        let dated = line("Old one?", "assistant", "2026-12-16T09:00:00.000Z", "1") + line("New one?", "assistant", "2026-12-17T09:00:00.000Z", "2")
        log.feed(Data((told + dated).utf8))
        check("questions: from when they stay, in a transcript", log.questionsFrom == 1, "\(log.questionsFrom ?? -1)")
        let untold = ChatLog(questionsSince: "2026-12-17T00:00:00.000Z")
        untold.feed(Data((dated + told.replacingOccurrences(of: "settle_questions", with: "wait_for")).utf8))
        let before = untold.questionsFrom
        untold.feed(Data((#"{"type":"attachment","uuid":"d","attachment":{"type":"deferred_tools_delta","addedNames":["mcp__solanum__settle_questions"]}}"# + "\n" + line("And now?", "assistant", "2026-12-17T10:00:00.000Z", "3")).utf8))
        check("questions: they don't stay with a Claude that has no way to check them off, until it has", before == nil && untold.questionsFrom == 2, "\(before ?? -1) \(untold.questionsFrom ?? -1)")
        let choice = [item("a", .assistant("I'll look.\n\nWas it the mouse pointer flickering, or the blinking line in the text box?")), item("s", .solanum("[Solanum] x")), item("b", .assistant("Shall I push the branch to GitHub?"))]
        func said(_ t: String) -> Int { waits(choice + [item("u", .user(t))]).count }
        check("questions: answered in its own words", said("blinking line in text box") == 1 && said("the mouse pointer") == 1 && said("push the branch") == 1)
        check("questions: not by what only touches on it", said("make the text box taller") == 2 && said("which line in the text box?") == 2 && said("pointer") == 2 && said("what about the windows build") == 2
              && said("the text box in the settings page has a blinking line that looks off to me, fix that too please") == 2)
        var closed = ChatQuestions.Closed(since: "x")
        for i in 0..<305 { closed.set(["q\(i)"], for: "c\(i)") }
        closed.set([], for: "c304")
        check("questions: those closed by hand, kept for the latest chats", closed.chats.count == 299 && closed.chats["c4"] == nil && closed.chats["c5"] == ["q5"] && closed.chats["c304"] == nil)
        let quoted = ChatQuotes.adding("OK to delete the old screen?", worker: "fix-login", to: "") + "yes"
        check("needs you: one that quotes a question answers that one", waits(chat + [item("u2", .user(quoted))]) == Array(all.prefix(2)), "\(waits(chat + [item("u2", .user(quoted))]))")
        let part = [item("q", .assistant("fix-login: It also found an old sign-in screen nobody opens. OK to delete it?")), item("r", .assistant("csv-export: Shall I go on?"))]
        check("needs you: so does one that quotes part of it", waits([part[0], item("s", .solanum("[Solanum] x")), part[1], item("u", .user(ChatQuotes.adding("OK to delete it?", worker: "fix-login", to: "") + "yes"))])
              == ["csv-export|Shall I go on?"])
        check("needs you: closed by hand", waits(chat, dismissed: ["a1?0"]) == Array(all.dropFirst()))
        func again(_ a: String, _ b: String) -> Int { waits([item("a", .assistant(a)), item("s", .solanum("[Solanum] x")), item("b", .assistant(b))]).count }
        check("needs you: asked again in much the same words, once",
              again("Want me to let chat-win push its own branch, `solanum/chat-win`, to GitHub for those tests when it's ready?",
                    "Want me to let it push its own branch, `solanum/chat-win`, so they can run?") == 1
              && again("Shall I go on?", "Shall I go on?") == 1 && again("OK to delete the old screen?", "OK to delete the old branch?") == 2
              && again("fix-login: Shall I merge its branch into main now?", "csv-export: Shall I merge its branch into main now?") == 2)
        // A reply that goes through several workers, then asks with no name: by its words, not whoever reported last; and asked
        // again after another's report, it's still the one question.
        let zoom = "fix-login: the zoom fix holds in every run.\n\ncsv-export: the menu is waiting for its tests.\n\n**Is it OK to commit the zoom fix, without pushing, "
        let report = { (n: String) in ChatItem.Kind.solanum("[Solanum] A worker finished:\n\n\(n) finished its turn (6 min).\nIts last message:\n> Done.") }
        let askedOnce = [item("s", report("csv-export")), item("a", .assistant(zoom + "once those failures are explained?**"))]
        check("needs you: whose a question naming nobody is", waits(askedOnce) == ["fix-login|Is it OK to commit the zoom fix, without pushing, once those failures are explained?"], "\(waits(askedOnce))")
        let silent = "csv-export: no change.\n\nfix-login: still running.\n\n**Is it OK to commit the zoom fix, without pushing, if these runs are clean?**"
        check("needs you: asked again after another's report, once", waits(askedOnce + [item("t", report("csv-export")), item("b", .assistant(silent))]) == ["fix-login|Is it OK to commit the zoom fix, without pushing, if these runs are clean?"],
              "\(waits(askedOnce + [item("t", report("csv-export")), item("b", .assistant(silent))]))")
        // Asked word for word again in a reply to another's report: once, and still the first's.
        let release = "**Is it OK to go through this release branch instead of staging, leaving staging as it is for now?**"
        let twice = [item("s1", report("fix-login")), item("a1", .assistant("fix-login: the release is ready.\n\n" + release)), item("s2", report("csv-export")),
                     item("a2", .assistant("csv-export: nothing new.\n\nMy question is still open:\n\n" + release))]
        check("needs you: the same question after another's report, once, still the first's", waits(twice) == ["fix-login|Is it OK to go through this release branch instead of staging, leaving staging as it is for now?"], "\(waits(twice))")
        let short = [item("s1", report("fix-login")), item("a1", .assistant("It's done. Ready to merge?")), item("s2", report("csv-export")), item("a2", .assistant("It's done too. Ready to merge?"))]
        check("needs you: a short one after each report is each's", waits(short) == ["fix-login|It's done. Ready to merge?", "csv-export|It's done too. Ready to merge?"], "\(waits(short))")
        let mid = [item("u", .user("go")), item("a", .assistant("Is it the parser? Let me look.")), item("t", .tools([])), item("b", .assistant("Shall I fix it?"))]
        check("needs you: not what it says on its way, nor before it stops", waits(mid, busy: true) == [] && waits(mid) == ["-|Shall I fix it?"], "\(waits(mid))")
        let asks = waiting(chat, names: names, turns: turns, busy: false)
        check("needs you: a question that's all of the last paragraph, in bold, with code in it",
              waits([item("a", .assistant("fix-login is idle.\n\n**Can fix-login fix this and commit it to `EZ-584`, without pushing?**"))])
              == ["fix-login|Can fix-login fix this and commit it to EZ-584, without pushing?"])
        check("needs you: a question's sentence", lastQuestion("It's on now. Should an empty name show an error? It does today.") == "It's on now. Should an empty name show an error?"
              || lastQuestion("It's on now. Should an empty name show an error? It does today.") == "Should an empty name show an error?")
        check("needs you: an address isn't a question", lastQuestion("See http://x.com/?a=1 for it.") == nil && lastQuestion("Done.") == nil
              && lastQuestion("Ask it \"what does this do?\" and it answers.") == nil)
        let reader = ChatWorkerReader()
        let first = reader.read(Array(chat.prefix(5)), given: ["docs": 3], busy: false), then = reader.read(chat, given: ["docs": 3], busy: false)
        check("workers: a chat followed as it grows", first.asks.map(\.text) == ["Good. Want me to merge it?"] && then.asks.map(\.text) == asks.map(\.text)
              && then.turns == turns && then.colors == ["docs": 3, "fix-login": 0, "csv-export": 1],
              "\(first) \(then)")
        func call(_ id: String, _ tool: String, _ who: [String], _ result: String?) -> ChatItem {
            var c = ChatTool(id: id, name: "mcp__solanum__" + tool, summary: "", workers: who)
            c.result = result
            return item(id, .tools([c]))
        }
        let start = call("c1", "start_workers", ["fix-login", "csv-export", "docs"], "Started 3 workers")
        let mergedOne = call("c2", "merge_worker", ["fix-login"], "Merged solanum/fix-login (2 commits)"), refused = call("c3", "merge_worker", ["docs"], "It's still working.")
        func gone(_ items: [ChatItem], _ live: Set<String>?) -> [String: WorkerGone] { ChatWorkerReader().read(items, given: ["fix-login": 0], live: live, busy: false).gone }
        check("workers: those that have gone", gone([start, mergedOne, refused], ["docs"]) == ["fix-login": .merged, "csv-export": .removed]
              && gone([start, mergedOne], nil) == ["fix-login": .merged] && gone([start], ["fix-login", "csv-export", "docs"]).isEmpty, "\(gone([start, mergedOne, refused], ["docs"]))")
        let byHand = item("s", .solanum("[Solanum] The user pressed Merge on csv-export's report. Merged solanum/csv-export (1 commit)"))
        check("workers: merged by hand, and one started again", gone([start, byHand], ["docs", "fix-login"]) == ["csv-export": .merged]
              && gone([start, mergedOne, call("c4", "start_workers", ["fix-login"], "Started")], ["docs", "fix-login", "csv-export"]).isEmpty
              && gone([start, mergedOne, call("c4", "start_workers", ["fix-login"], "Started")], ["docs", "csv-export"]) == ["fix-login": .removed])
        let planned = item("p", .plan(ChatPlan(id: "p", input: ["workers": [["name": "new-one", "task": "x"]]])))
        check("workers: one only planned hasn't gone", gone([start, planned], ["fix-login", "csv-export", "docs"]).isEmpty)
        check("workers: a chat without any", { $0.names.isEmpty && $0.turns.isEmpty && $0.colors.isEmpty && $0.asks.count == 1 }(reader.read([item("a", .assistant("Shall I?"))], given: [:], busy: false)))

        // Tables.
        func table(_ md: String) -> String {
            var w = WorkerBlocks(names: names, turn: nil)
            return MarkdownDoc.parse(md).map { w.next($0) }.last.map { ($0.worker ?? "-") + "|" + $0.about.joined(separator: ",") } ?? ""
        }
        let rows = "| Folder | For |\n|---|---|\n| a | the page |\n| b | the sign-in |\n| c | fix-login is open there |"
        check("workers: a table that names one in passing isn't its", table(rows) == "-|fix-login", table(rows))
        check("workers: one about it is", table("| fix-login | For |\n|---|---|\n| a | b |") == "fix-login|fix-login" && table("| A | B |\n|---|---|\n| fix-login | 1 |\n| x | fix-login 2 |\n| y | 3 |") == "fix-login|fix-login"
              && table("| A | B |\n|---|---|\n| fix-login | 1 |\n| csv-export | 2 |") == "-|fix-login,csv-export")

        // Quoting.
        let box = ChatQuotes.adding("Do you want a setting?\n\nIt's easy.", worker: "csv-export", to: "Hi \n")
        check("quote: into the box", box == "Hi\n\n> csv-export: Do you want a setting?\n>\n> It's easy.\n", box)
        let sent = box + "No.\n\n" + ChatQuotes.quote("fix-login: OK?", worker: "fix-login") + "\nYes."
        let parts = ChatQuotes.parts(sent, names: names)
        check("quote: a message's quotes and your words", parts.map { ($0.quoted ? "q" : "t") + ":" + ($0.worker ?? "-") } == ["t:-", "q:csv-export", "t:csv-export", "q:fix-login", "t:fix-login"], "\(parts)")
        check("quote: a message without one", ChatQuotes.parts("a > b", names: names) == [.init(text: "a > b", quoted: false)] && ChatQuotes.quotedLines("x").isEmpty)
        check("quote: its lines in the box", ChatQuotes.quotedLines(box).map { String(box[$0]) } == ["> csv-export: Do you want a setting?", ">", "> It's easy."])
        check("quote: a long one's cut", ChatQuotes.quote(String(repeating: "a", count: 2000), worker: nil).count == ChatQuotes.maxLength + 3)

        // Colors.
        var given: [String: Int] = [:]
        for n in ["a", "b", "c"] { given[n] = WorkerColors.pick(n, given: given, live: Set(given.keys)) }
        check("colors: each worker its own", given == ["a": 0, "b": 1, "c": 2] && WorkerColors.pick("b", given: given, live: []) == 1)
        check("colors: one that's gone frees its color last", WorkerColors.pick("d", given: given, live: ["b", "c"]) == 3
              && WorkerColors.pick("g", given: ["a": 0, "b": 1, "c": 2, "d": 3, "e": 4, "f": 5], live: ["b", "c", "d", "e", "f"]) == 0)
        check("colors: an old chat's", WorkerColors.fill(["x", "a", "y"], given: ["a": 1]) == ["x": 0, "a": 1, "y": 2], "\(WorkerColors.fill(["x", "a", "y"], given: ["a": 1]))")

        // Stopping.
        check("stop: nothing to stop, no Esc (a second would open its rewind menu)", AgentStop.step(working: false, pressed: 0, sincePress: 99) == .stopped
              && AgentStop.step(working: false, pressed: 1, sincePress: 0.2) == .wait && AgentStop.step(working: false, pressed: 1, sincePress: 1) == .stopped)
        check("stop: again while it goes on with its queue, then no more", AgentStop.step(working: true, pressed: 0, sincePress: 99) == .press
              && AgentStop.step(working: true, pressed: 1, sincePress: 0.3) == .wait && AgentStop.step(working: true, pressed: 1, sincePress: 0.8) == .press
              && AgentStop.step(working: true, pressed: AgentStop.presses, sincePress: 0.8) == .wait && AgentStop.step(working: true, pressed: AgentStop.presses, sincePress: 2) == .gaveUp)
        // While it writes its answer Claude Code shows no busy line, but its title turns.
        func status(_ title: String, _ foot: String) -> AgentStatus {
            let t = Terminal(cols: 80, rows: 12, scrollbackLimit: 100)
            let rule = String(repeating: "─", count: 80)
            let screen = "\u{1b}]0;\(title)\u{07}  one hundred two\r\n  one hundred three\r\n\(rule)\r\n❯ \r\n\(rule)\r\n  \(foot)"
            Array(screen.utf8).withUnsafeBufferPointer { t.feed($0) }
            return t.agentScreenStatus()
        }
        let idle = "⏵⏵ auto mode on (shift+tab to cycle)"
        check("status: working while it writes", status("◑ Counting", idle) == .working && status("✳ Counting", idle) == .done && AgentKind.fromTitle("◐ Counting") == .claude && !AgentKind.spins("◐"),
              "\(status("◑ Counting", idle)) \(status("✳ Counting", idle))")
        let pastedQueue = ChatLog()
        func queueLine(_ op: String, _ text: String) -> String {
            let o: [String: Any] = ["type": "queue-operation", "operation": op, "content": text]
            return (String(data: (try? JSONSerialization.data(withJSONObject: o)) ?? Data(), encoding: .utf8) ?? "") + "\n"
        }
        pastedQueue.feed(Data(queueLine("enqueue", "\n\n<pasted_content id=\"5b\">\nline one\nline two\n</pasted_content id=\"5b\">").utf8))
        check("chat: a paste waits in the queue as it was pasted", pastedQueue.queued == ["line one\nline two"], "\(pastedQueue.queued)")

        // Side questions.
        let wide = String(repeating: "─", count: 40)
        func panel(_ lines: [String], foot: String = "esc to go back · ctrl+x c/f/s to copy/fork/send · ctrl+x x to close") -> [String] {
            ["  Claude's text", "╭" + wide + "✕─╮"] + (lines + [" " + wide, " ❯ Ask a side question ⏎", "   " + foot]).map { "│" + $0 + "  │" } + ["╰" + wide + "──╯", wide, "❯ ", wide, "  status"]
        }
        let one = ChatSide.read(panel([" ❯ what is 2+2?", "", " ⏺ 4"]))
        check("side question: read off the screen", one == ChatSide(exchanges: [.init(question: "what is 2+2?", answer: "4")]), "\(String(describing: one))")
        let asking = ChatSide.read(panel([" ❯ list the files in a", "   folder?", "", " ✶ Answering…"], foot: "esc to stop · ctrl+x x to close"))
        check("side question: still answering", asking?.exchanges == [.init(question: "list the files in a folder?", asking: true)], "\(String(describing: asking))")
        let long = ChatSide.read(panel(["   Vietnam", "   Ghana", " ❯ and 2 planets?", "", " ⏺ Mars", "   Venus", "", "   - one", " ↑ 56 more"]))
        check("side question: scrolled, with what it answered before", long?.exchanges == [.init(question: nil, answer: "Vietnam\nGhana"), .init(question: "and 2 planets?", answer: "Mars\nVenus\n\n- one")]
              && long?.above == 56 && long?.below == 0, "\(String(describing: long))")
        let kept = [(question: "what is 2+2?", answer: "**4**"), (question: "and 2 planets?", answer: "Mars\n\nVenus")]
        let full = long?.filled(from: kept)
        check("side question: whole, once the transcript has it", one?.filled(from: kept).exchanges.first?.answer == "**4**" && full?.exchanges.map(\.answer) == ["**4**", "Mars\n\nVenus"] && full?.above == 0)
        // Put together as it's scrolled: 40 lines of it, 10 at a time.
        do {
            let all = ["❯ list them", "", "⏺ 1. one"] + (2...30).map { "  \($0). n" } + ["", "❯ and one more?", "", "⏺ yes", "  it is"]
            func shows(_ at: Int, _ n: Int = 10) -> ChatSide.Shown { .init(lines: Array(all[at..<min(all.count, at + n)]), above: at, below: max(0, all.count - at - n), width: 80) }
            var whole = ChatSidePanel(), ways: [ChatSidePanel.Scroll?] = []
            for at in [27, 17, 7, 0] { whole.add(shows(at)); ways.append(whole.next) }
            let put = whole.side
            check("side question: read whole as it's scrolled", ways == [.up, .up, .up, nil] && put.above == 0 && put.exchanges.map(\.question) == ["list them", "and one more?"]
                  && put.exchanges.first?.answer.split(separator: "\n").count == 30 && put.exchanges.last?.answer == "yes\nit is", "\(ways) \(put)")
            var down = ChatSidePanel()
            down.add(shows(0)); let way = down.next
            down.add(shows(10)); down.add(shows(20)); down.add(shows(27))
            check("side question: scrolled down for the rest", way == .down && down.next == nil && down.side.exchanges == put.exchanges)
            // Another question under it: what was read before it stays, and it's only its answer that's waited for.
            let more = all + ["", "❯ third?", "", "✶ Answering…"]
            whole.add(.init(lines: Array(more.suffix(10)), above: more.count - 10, below: 0, width: 80))
            check("side question: another asked", whole.next == nil && whole.side.exchanges.count == 3 && whole.side.exchanges.last?.asking == true && whole.side.exchanges[0] == put.exchanges[0], "\(whole.side)")
            whole.add(.init(lines: Array(all[0..<10]), above: 0, below: all.count - 10, width: 60))
            check("side question: wrapped anew, read again", whole.next == .down && whole.side.below > 0)
        }
        let broken = ChatSide.exchanges(["❯ q", "", "⏺ 1. Nile: it flows north through", "  northeastern Africa.", "  2. Short", "  3. Another one that is as long as", "  - this", "  let x = 1", "", "  The end."], width: 42)
        check("side question: lines broken to fit, whole again", broken.first?.answer == "1. Nile: it flows north through northeastern Africa.\n2. Short\n3. Another one that is as long as\n- this\nlet x = 1\n\nThe end.", "\(broken)")
        check("side question: whether its panel's up", ChatSide.isUp(panel([" ❯ q", "", " ⏺ a"])) && !ChatSide.isUp(["│ esc to go back", "❯ "]) && !ChatSide.isUp([]))
        check("side question: in a narrow pane, its keys cut short", ChatSide.read(panel([" ❯ q", "", " ⏺ a"], foot: "esc to go back · ctrl+x c/f/s to copy/fork/send"))?.exchanges.first?.answer == "a")
        check("side question: none on an ordinary screen", ChatSide.read(["  hi", wide, "❯ ", wide, "  status"]) == nil)
        let sideLog = ChatLog()
        sideLog.feed(Data((#"{"type":"system","subtype":"informational","uuid":"x","pluginRow":{"plugin":"cc-plugin-btw","name":"state:kept","data":{"key":"chat","id":"btw-1","value":[{"question":"q","answer":"a","calls":[]}]}}}"# + "\n").utf8))
        check("side question: in the transcript", sideLog.sideAnswers.first?.answer == "a" && sideLog.items.isEmpty)

        // Tool calls.
        check("workers: tool calls in words", ClaudeTranscript.toolSummary("mcp__solanum__tell_worker", ["name": "fix-login", "message": "x"]) == "Told fix-login"
              && ClaudeTranscript.toolSummary("mcp__solanum__tell_worker", ["name": "fix-login", "interrupt": true]) == "Interrupted fix-login"
              && ClaudeTranscript.toolSummary("mcp__solanum__open_page", ["url": "http://a"]) == "Solanum: open page http://a"
              && ClaudeTranscript.toolSummary("mcp__solanum__start_workers", ["workers": [["name": "a"], ["name": "b"], ["name": "c"]]]) == "Start a, b and c")
        let calls = ["a", "b", "a"].map { ChatTool(id: $0, name: "mcp__solanum__tell_worker", summary: "", workers: [$0]) }
            + [ChatTool(id: "z", name: "mcp__solanum__open_page", summary: "")]
        check("workers: a group of them", ChatLog.groupSummary(calls) == "Told a and b, used Solanum: open page", ChatLog.groupSummary(calls))
        let facts = ChatCards.factsLine(ChatCards.report("fix-login finished its turn (6 min).\nTokens: 1.2M in all (1.1M read, 28k written), 84k of context now.").workers[0])
        check("reports: tokens in the facts line", facts == "1.2M tokens · 6 min", facts)
    }
}
