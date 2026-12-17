import Foundation

// Core checks for a Lead's chat showing only what's about one worker (ChatFocus.swift).

extension ChatFocus {
    static func selfTest(_ report: (String, Bool, String) -> Void) {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { report(name, ok, detail) }
        let list = ["fix-login", "csv-export", "fast-search"], names = WorkerNames(list)
        func item(_ id: String, _ k: ChatItem.Kind) -> ChatItem { ChatItem(id: id, kind: k) }
        func call(_ id: String, _ who: [String] = []) -> ChatTool { ChatTool(id: id, name: "x", summary: "", workers: who) }
        func read(_ items: [ChatItem]) -> ChatWorkerReader.Result { ChatWorkerReader().read(items, given: ["fix-login": 0, "csv-export": 1, "fast-search": 2], busy: false) }

        // Parts of a reply.
        func parts(_ text: String, on w: String, turn: String? = nil) -> String {
            var b = WorkerBlocks(names: names, turn: turn)
            let blocks = MarkdownDoc.parse(text), r = ChatFocus.parts(blocks, whose: blocks.map { b.next($0) }, on: w)
            return r.shows.map { $0 ? "x" : "-" }.joined() + " \(r.left)"
        }
        let five = "Five questions:\n\n1. fix-login: Keep it at 5?\n2. csv-export: A row?\n   - or a column\n3. fix-login: Delete it?\n\n---\n\nThat's all."
        check("focus: a reply's parts about one worker", parts(five, on: "fix-login") == "-x--x-- 4" && parts(five, on: "csv-export") == "--xx--- 4", "\(parts(five, on: "fix-login")) \(parts(five, on: "csv-export"))")
        check("focus: a part naming several shows for each", parts("fix-login and csv-export are in:\n\n- both merged\n- fast-search isn't\n\nfix-login: as csv-export does", on: "csv-export") == "xx-x 1",
              parts("fix-login and csv-export are in:\n\n- both merged\n- fast-search isn't\n\nfix-login: as csv-export does", on: "csv-export"))
        check("focus: under a heading, with its code", parts("## fix-login\n\nRun:\n\n```\nx\n```\n\n## csv-export\n\nNo.", on: "fix-login") == "xxx-- 2")
        check("focus: a reply to its report is about it", parts("Done.\n\ncsv-export waits.", on: "fix-login", turn: "fix-login") == "x- 1")
        let marks = MarkdownDoc.parse(five).compactMap { b -> String? in if case .listItem(_, let m, _, _) = b { return m } else { return nil } }
        check("focus: numbers stay as written", marks.first == "1." && marks.last == "3.")

        // Which messages.
        let done = { (n: String) in ChatItem.Kind.solanum("[Solanum] A worker finished:\n\n\(n) finished its turn (6 min).\nIts last message:\n> In.") }
        let chat = [item("u1", .user("split it")), item("t1", .tools([call("a", list)])), item("a1", .assistant("All running.")),
                    item("s1", done("fix-login")), item("t2", .tools([call("b")])), item("a2", .assistant("Sign-in is fixed.")),
                    item("s2", done("csv-export")), item("t3", .tools([call("c", ["csv-export"]), call("d")])), item("a3", .assistant("Export works.")),
                    item("u2", .user("where are we?")), item("a4", .assistant(five)),
                    item("u3", .user("what's the weather?")), item("o3", .output("rain")), item("a5", .assistant("Rain.")),
                    item("u4", .user("fix-login: keep it at 5")), item("a6", .assistant("Done, it's 5.")),
                    item("s3", .solanum("[Solanum] 2 worker reports:\n\nfix-login finished its turn (1 min).\n\ncsv-export finished its turn (2 min)."))]
        func rows(_ items: [ChatItem], _ w: String, opened: Set<String> = [], sent: Set<String> = []) -> [String] {
            ChatFocus.rows(items, read(items), on: w, opened: opened, sent: sent).map {
                switch $0 {
                case .item(let i, let whole): return items[i].id + (whole ? "!" : "")
                case .others(let o): return o.text
                }
            }
        }
        check("focus: only its messages, and yours the reply to which has something about it",
              rows(chat, "fix-login") == ["u1", "t1", "1 message about others", "s1", "t2", "a2", "2 messages about others", "u2", "a4", "2 messages about others", "u4", "a6", "s3"], "\(rows(chat, "fix-login"))")
        check("focus: another's", rows(chat, "csv-export") == ["u1", "t1", "3 messages about others", "s2", "t3", "a3", "u2", "a4", "4 messages about others", "s3"], "\(rows(chat, "csv-export"))")
        check("focus: those left out shown on asking, whole", rows(chat, "fast-search", opened: ["u3", "o3", "a5"]) == ["u1", "t1", "7 messages about others", "u3!", "o3!", "a5!", "3 messages about others"],
              "\(rows(chat, "fast-search", opened: ["u3", "o3", "a5"]))")
        check("focus: what's sent while it's on stays, with its reply", rows(chat, "fast-search", sent: ["u3"]).contains("u3!") && rows(chat, "fast-search", sent: ["u3"]).contains("a5!")
              && !rows(chat, "fast-search", sent: ["u3"]).contains("u4"))
        check("focus: two of yours sent one after another", rows([item("a", .user("one")), item("b", .user("two")), item("c", .assistant("fix-login: both."))], "fix-login") == ["a", "b", "c"])
        check("focus: what a command printed goes with it", rows([item("a", .user("/x fix-login")), item("b", .output("ok"))], "fix-login") == ["a", "b"]
              && rows([item("a", .user("/x")), item("b", .output("ok"))], "fix-login") == ["1 message about others"])
        check("focus: only tool calls left out", rows([item("t", .tools([call("a"), call("b")])), item("s", done("fix-login"))], "fix-login").first == "2 tool calls about others")
        check("focus: hidden ones aren't counted", ChatFocus.rows(chat, read(chat), on: "fix-login") { $0.id == "a1" }.count == 12)
        let long = (0..<2500).map { i -> ChatItem in i % 5 == 0 ? item("s\(i)", done(list[(i / 5) % 3])) : i % 5 == 1 ? item("u\(i)", .user("and now?")) : item("a\(i)", .assistant("Step \(i) of csv-export is in.\n\nNext.")) }
        let found = read(long), start = Date()
        let n = ChatFocus.rows(long, found, on: "fix-login").count
        check("focus: quick in a long chat", n > 300 && Date().timeIntervalSince(start) < 0.1, "\(n) rows in \(Date().timeIntervalSince(start))s")
        let reader = ChatWorkerReader(), given = ["fix-login": 0, "csv-export": 1, "fast-search": 2]
        _ = reader.read(Array(chat.prefix(9)), given: given, busy: false)
        check("focus: followed as the chat grows", reader.read(chat, given: given, busy: false) == read(chat))
        check("focus: unfocused, turns are as they were", read(chat).turns == ChatWorkers.turns(chat, names: names) && read(chat).turns[15] == nil && read(chat).spoken[15] == "fix-login")

        // What waits.
        let asking = [item("s", done("fix-login")), item("a", .assistant("OK to merge it?\n\ncsv-export: A row?\n\nShould fix-login and fast-search go first?"))]
        let r = read(asking), own = ChatFocus.asks(r.asks, on: "fix-login", items: asking, r)
        check("focus: its questions, then the others'", own.own.map(\.text) == ["OK to merge it?", "Should fix-login and fast-search go first?"] && own.others.map(\.text) == ["A row?"], "\(own)")
        let told = [item("u", .user("fix-login: go on")), item("a", .assistant("Keep it at 5?"))], t = read(told)
        check("focus: a question in the answer to a message to it", t.asks.first?.worker == nil && ChatFocus.who(t.asks[0], items: told, t) == ["fix-login"])
        check("focus: how many wait", needs(5, own: nil) == ("5 need you", nil) && needs(5, own: 2) == ("2 need you", "+3 from others") && needs(1, own: 1) == ("1 needs you", nil)
              && needs(3, own: 0) == ("Nothing here needs you", "+3 from others"))
        check("focus: lines' words", lines(1) == "1 more line about others" && lines(6) == "6 more lines about others" && reports(2) == "2 more reports about others")

        // What's sent.
        func sent(_ m: String) -> String { addressed(m, to: "fix-login", names: names) }
        check("focus: the name goes in front", sent("keep it at 5") == "fix-login: keep it at 5" && sent("one\ntwo") == "fix-login: one\ntwo" && sent("csv-export too") == "fix-login: csv-export too")
        check("focus: not to a command, or where it's there", ["/compact", "!ls", "fix-login: yes", "fix-login yes", "**fix-login** yes", "  ", ""].allSatisfy { sent($0) == $0 }
              && sent("fix-logins are odd") == "fix-login: fix-logins are odd")
        let q = ChatQuotes.adding("Keep it at 5?", worker: "fix-login", to: "") + "yes", other = ChatQuotes.adding("A row?", worker: "csv-export", to: "") + "as this one"
        check("focus: not to a quote of it; after a quote of another", sent(q) == q && sent(other) == "> csv-export: A row?\nfix-login: as this one" && sent("> x\n") == "> x\n", sent(other))
        check("focus: one that's been sent keeps the name it went with", sent("csv-export: keep it") == "csv-export: keep it" && sent(sent(other)) == sent(other))
        check("focus: a sent message's pill", address("fix-login: keep it", names: names)?.rest == "keep it" && address("fix-login:\nx", names: names) == nil && address("so fix-login: x", names: names) == nil)
        check("focus: who a message is to", ["fix-login: not csv-export", "is fix-login in?", "fix-login and csv-export", "go"].map { ChatFocus.told($0, names: names) ?? "-" } == ["fix-login", "fix-login", "-", "-"])

        // A message to one worker answers only that one's questions.
        let both = [item("s1", done("fix-login")), item("a1", .assistant("Keep it at 5?")), item("s2", done("csv-export")), item("a2", .assistant("A row of its own?\n\nShall I tell both?"))]
        func left(_ m: String, _ chat: [ChatItem]? = nil) -> [String] { read((chat ?? both) + [item("u", .user(m))]).asks.map(\.text) }
        check("needs you: one to a worker answers its questions alone", read(both).asks.count == 3 && left("fix-login: yes") == ["A row of its own?", "Shall I tell both?"]
              && left("csv-export: yes") == ["Keep it at 5?", "A row of its own?", "Shall I tell both?"] && left("csv-export: yes to both") == ["Keep it at 5?"] && left("yes to all") == [], "\(left("fix-login: yes")) \(left("csv-export: yes"))")
        check("needs you: only a worker's name, at the very start, with its colon", left("fix-login yes").count == 3 && left("so fix-login: yes").count == 3 && left("other: yes").count == 3 && left("fast-search: yes").count == 3)
        check("needs you: one that quotes too answers what it quotes", left("fix-login: both\n> csv-export: A row of its own?\nyes") == ["Keep it at 5?", "Shall I tell both?"],
              "\(left("fix-login: both\n> csv-export: A row of its own?\nyes"))")
        let after = both + [item("u", .user("fix-login: go on")), item("a3", .assistant("Delete it as well?"))]
        check("needs you: nor does one to it answer the others' after more from it", left("fix-login: yes", after) == ["Keep it at 5?", "A row of its own?", "Shall I tell both?"] && left("fix-login: yes to both", after) == ["A row of its own?", "Shall I tell both?"] && read(after).asks.count == 4, "\(read(after).asks)")
        check("focus: a card's words", filterTo("fix-login", shown: false, short: false) == "Filter to fix-login" && filterTo("fix-login", shown: true, short: true) == "Show everyone"
              && filterTo("fix-login", shown: false, short: true) == filter)

        // The header.
        let row = ChatFilterRow(pills: (0..<8).map { ("w\($0)", 100) })
        func fit(_ room: Double, _ r: ChatFilterRow) -> ChatFilterRow.Fit { r.fit(room: room, branch: 60, words: 70, fixed: 90) }
        let two = ChatFilterRow(pills: Array(row.pills.prefix(2)))
        check("filter: all of it, or scrolling, with the words", fit(600, two) == .init(words: true, branch: 60, row: 203) && fit(600, row) == .init(words: true, branch: 60, row: 380))
        check("filter: narrower, the words go, then the branch is cut", fit(500, row) == .init(words: false, branch: 60, row: 350) && fit(250, row) == .init(words: false, branch: 60, row: 100)
              && fit(220, row) == .init(words: false, branch: 30, row: 100) && fit(189, row).menu)
        check("filter: a picked one comes wholly into view", row.revealing(5, from: 0, shown: 250, fade: 20) == 385 && row.revealing(1, from: 385, shown: 250, fade: 20) == 83
              && row.revealing(2, from: 190, shown: 250, fade: 10) == 190 && row.revealing(7, from: 0, shown: 250, fade: 20) == 571 && row.revealing(0, from: 99, shown: 100, fade: 20) == 0)
        let past = row.waitingPast(["w0", "w1", "w6", "w7"], scroll: 300, shown: 250, dot: 12)
        check("filter: one asking past an edge", past.left == 1 && past.right == 6 && row.waitingPast(["w4"], scroll: 300, shown: 250, dot: 12) == (nil, nil))
        let fewer = ChatFilterRow(pills: row.pills.filter { $0.name != "w0" && $0.name != "w3" })
        check("filter: the place kept as workers come and go", fewer.keeping(240, of: row) == 137 && row.keeping(137, of: fewer) == 240 && fewer.keeping(320, of: row) == 114, "\(fewer.keeping(320, of: row))")
    }
}
