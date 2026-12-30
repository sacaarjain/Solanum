import Foundation

// Codex in the chat view: its records as it writes them (0.175), its screens, and which of its conversations is which.
// (CoreSelfTest runs these, on the Mac and on Windows.)

extension CodexReader {
    static func selfTest(_ check: (String, Bool, String) -> Void) {
        func log(_ lines: [String]) -> ChatLog {
            let l = ChatLog()
            l.feed(Data((lines.joined(separator: "\n") + "\n").utf8))
            return l
        }
        func item(_ json: String) -> String { #"{"timestamp":"2026-12-17T18:57:00.056Z","type":"event_msg","payload":{"type":"item_completed","item":\#(json)}}"# }
        func sent(_ json: String) -> String { #"{"timestamp":"2026-12-17T18:57:00.056Z","type":"response_item","payload":\#(json)}"# }
        func tools(_ l: ChatLog) -> [ChatTool] { l.items.flatMap { i -> [ChatTool] in if case .tools(let c) = i.kind { return c } else { return [] } } }
        let meta = #"{"type":"session_meta","payload":{"id":"t","cwd":"/w/shop","history_mode":"paginated"}}"#
        let context = #"{"type":"turn_context","payload":{"cwd":"/w/shop","model":"gpt-5.5-codex"}}"#
        // What the harness adds for the model isn't yours; your message and what it says show once, though each is written twice.
        let talk = log([meta, context, sent(##"{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>…"}]}"##),
                        sent(#"{"type":"message","role":"user","content":[{"type":"input_text","text":"look around"}]}"#), item(#"{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"look around"}]}"#),
                        item(#"{"type":"Reasoning","id":"r1","summary_text":["**Looking**"]}"#), item(#"{"type":"AgentMessage","id":"a1","content":[{"type":"Text","text":"I'll look."}],"phase":"commentary"}"#),
                        sent(#"{"type":"message","role":"assistant","content":[{"type":"output_text","text":"I'll look."}]}"#)])
        check("codex: a message and its reply, once each", talk.items.map(\.kind) == [.user("look around"), .assistant("I'll look.")] && talk.model.map(ChatLog.modelName) == "GPT-5.5 Codex", "\(talk.items) \(talk.model ?? "-")")
        // A command shows as it's made, and is filled in when it's done: reading and searching told apart by Codex's own word.
        let made = [meta, sent(#"{"type":"function_call","name":"exec_command","arguments":"{\"cmd\": \"cat README.md\"}","call_id":"c1"}"#),
                    sent(#"{"type":"function_call","name":"exec_command","arguments":"{\"cmd\": \"ls /nope\"}","call_id":"c2"}"#)]
        let going = tools(log(made))
        check("codex: a command shows as it's made", going.map(\.summary) == ["Bash: cat README.md", "Bash: ls /nope"] && going.allSatisfy { $0.result == nil }, "\(going)")
        let ran = log(made + [
            item(##"{"type":"CommandExecution","id":"c1","command":["/bin/bash","-lc","cat README.md"],"parsed_cmd":[{"type":"read","cmd":"cat README.md","name":"README.md","path":"README.md"}],"status":"completed","aggregated_output":"# Shop\n","exit_code":0}"##),
            sent(#"{"type":"function_call_output","call_id":"c1","output":"Chunk ID: 1\nWall time: 0.0 seconds\nProcess exited with code 0\nOutput:\n# Shop\n"}"#),
            item(#"{"type":"CommandExecution","id":"c2","command":["/bin/bash","-lc","ls /nope"],"parsed_cmd":[{"type":"list_files","cmd":"ls /nope","path":"nope"}],"status":"failed","aggregated_output":"No such file","exit_code":1}"#),
            item(#"{"type":"CommandExecution","id":"c3","command":["/bin/bash","-lc","grep -rn signIn Sources"],"parsed_cmd":[{"type":"search","cmd":"grep","query":"signIn","path":"Sources"}],"status":"completed","aggregated_output":"","exit_code":0}"#)])
        check("codex: and is filled in when it's done", tools(ran).map(\.summary) == ["Read README.md", "Look in nope", "Search for signIn in Sources"]
              && tools(ran).map(\.failed) == [false, true, false] && tools(ran).first?.result == "# Shop\n" && ran.items.count == 1, "\(tools(ran))")
        // A model that works by scripts: its commands take the script's place.
        let script = log([meta, sent(#"{"type":"custom_tool_call","name":"exec","call_id":"s1","input":"const r = await tools.exec_command({cmd:\"git diff --stat\",\"workdir\":\"/w/shop\"});\ntext(r.output);"}"#)])
        check("codex: a script's command", tools(script).map(\.summary) == ["Bash: git diff --stat"], "\(tools(script))")
        script.feed(Data(([item(#"{"type":"CommandExecution","id":"exec-1","command":["/bin/zsh","-lc","git diff --stat"],"parsed_cmd":[{"type":"unknown","cmd":"git diff --stat"}],"status":"completed","aggregated_output":"1 file"}"#),
                                item(#"{"type":"CommandExecution","id":"exec-2","command":["/bin/zsh","-lc","swift test"],"parsed_cmd":[{"type":"unknown","cmd":"swift test"}],"status":"completed","aggregated_output":"ok"}"#),
                                sent(#"{"type":"custom_tool_call_output","call_id":"s1","output":[{"type":"input_text","text":"Script completed\nOutput:\n"}]}"#)].joined(separator: "\n") + "\n").utf8))
        check("codex: a script's commands take its place", tools(script).map(\.summary) == ["Bash: git diff --stat", "Bash: swift test"] && tools(script).map(\.result) == ["1 file", "ok"], "\(tools(script))")
        // Files changed, each with its lines; one turned down; a tool of a server's; a search.
        let edits = log([meta, sent(#"{"type":"custom_tool_call","name":"apply_patch","call_id":"e1","input":"*** Begin Patch\n*** Update File: A.swift\n@@\n-a\n+b\n*** Add File: B.swift\n+c\n*** End Patch"}"#),
                         item(#"{"type":"FileChange","id":"e1","changes":{"/w/shop/B.swift":{"type":"add","content":"c\nd\n"},"/w/shop/A.swift":{"type":"update","unified_diff":"@@ -1 +1,2 @@\n x\n-a\n+b\n+b2\n","move_path":null}},"status":"completed","stdout":"","stderr":""}"#),
                         item(#"{"type":"CommandExecution","id":"n1","command":["/bin/bash","-lc","rm -r x"],"parsed_cmd":[],"status":"declined","aggregated_output":""}"#),
                         item(#"{"type":"McpToolCall","id":"m1","server":"shop","tool":"find_order","arguments":{"id":"42"},"status":"completed","result":{"content":[{"type":"text","text":"3 items"}]}}"#),
                         item(#"{"type":"Extension","kind":"web.search","id":"w1","query":"a b","action":{"type":"search","queries":["a b"]},"results":[{"title":"T","url":"https://x.test"}]}"#)])
        check("codex: files changed, with their lines", tools(edits).prefix(2).map { "\($0.summary) +\($0.added) -\($0.removed)" } == ["Edit A.swift +2 -1", "Write B.swift +2 -0"], "\(tools(edits))")
        check("codex: turned down, a server's tool, a search", tools(edits).dropFirst(2).map(\.summary) == ["Bash: rm -r x", "Shop: find order", "WebSearch a b"]
              && tools(edits).dropFirst(2).map(\.failed) == [true, false, false] && tools(edits)[3].result == "3 items", "\(tools(edits).dropFirst(2))")
        // On Windows: PowerShell's own switches, and paths from the folder it works in, however they're written.
        let win = log([#"{"type":"session_meta","payload":{"id":"t","cwd":"C:\\w\\Shop","history_mode":"paginated"}}"#,
                       item(#"{"type":"CommandExecution","id":"p1","command":["C:\\Program Files\\PowerShell\\7\\pwsh.exe","-NoProfile","-Command","git status"],"parsed_cmd":[{"type":"unknown","cmd":"git status"}],"status":"completed","aggregated_output":""}"#),
                       item(#"{"type":"FileChange","id":"p2","changes":{"c:\\w\\shop\\src\\A.swift":{"type":"add","content":"a\n"}},"status":"completed"}"#),
                       item(#"{"type":"ImageView","id":"p3","path":"file:///C:/w/Shop/a%20b.png"}"#)])
        check("codex: on Windows", tools(win).map(\.summary) == ["Bash: git status", "Write src/A.swift", "Read a b.png"], "\(tools(win).map(\.summary))")
        // Stopped (nothing's left going), compacted, taken back.
        let stopped = log([meta, item(#"{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"one"}]}"#), sent(#"{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"sleep 9\"}","call_id":"z"}"#),
                           #"{"type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#, item(#"{"type":"ContextCompaction","id":"k"}"#), #"{"type":"compacted","payload":{"message":""}}"#])
        check("codex: stopped and compacted", stopped.items.map(\.kind).suffix(2) == [.notice("Interrupted"), .notice("Conversation compacted")] && stopped.items.count == 4 && tools(stopped).first?.result != nil, "\(stopped.items)")
        stopped.feed(Data((#"{"type":"event_msg","payload":{"type":"thread_rolled_back","num_turns":1}}"# + "\n").utf8))
        check("codex: turns taken back", stopped.items.isEmpty, "\(stopped.items)")
        // An older Codex's records.
        let old = log([#"{"type":"session_meta","payload":{"id":"t","cwd":"/w/shop"}}"#, #"{"type":"event_msg","payload":{"type":"user_message","message":"hi"}}"#, #"{"type":"event_msg","payload":{"type":"agent_message","message":"Hello."}}"#,
                       sent(#"{"type":"function_call","name":"shell","arguments":"{\"command\":[\"bash\",\"-lc\",\"ls\"]}","call_id":"o"}"#), sent(#"{"type":"function_call_output","call_id":"o","output":"Exit code: 1\nWall time: 0 seconds\nOutput:\nno"}"#)])
        check("codex: an older one's records", old.items.prefix(2).map(\.kind) == [.user("hi"), .assistant("Hello.")] && tools(old).map(\.summary) == ["Bash: ls"] && tools(old).first?.result == "no" && tools(old).first?.failed == true, "\(old.items)")
        // A picture of yours, and how much is used.
        let pic = log([meta, item(#"{"type":"UserMessage","id":"p","content":[{"type":"image","image_url":"data:image/png;base64,iVBORw0K"},{"type":"text","text":"see [Image #1]"}]}"#),
                       #"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":135200},"model_context_window":258400},"rate_limits":{"primary":{"used_percent":12.4,"window_minutes":300},"secondary":{"used_percent":40,"window_minutes":10080}}}}"#])
        check("codex: a picture", pic.items.map(\.kind) == [.user("see [Image #1]")] && pic.images["p"]?.first?.starts(with: [0x89, 0x50]) == true, "\(pic.images)")
        check("codex: what's used", pic.recordedUsage == ChatLog.Usage(context: 50, fiveHour: 12, week: 40), "\(String(describing: pic.recordedUsage))")
        pic.feed(Data((#"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":73600},"model_context_window":258400},"rate_limits":null}}"# + "\n").utf8))
        check("codex: context updates preserve plan limits", pic.recordedUsage == ChatLog.Usage(context: 25, fiveHour: 12, week: 40), "\(String(describing: pic.recordedUsage))")
        pic.feed(Data((#"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"window_minutes":300,"used_percent":41}}}}"# + "\n").utf8))
        check("codex: limits updates preserve context", pic.recordedUsage?.context == 25 && pic.recordedUsage?.fiveHour == 41, "")
        check("codex: other products don't replace the Codex limits", usage(["rate_limits": ["limit_id": "other", "primary": ["window_minutes": 300, "used_percent": 85]]]) == nil, "")
        CodexScreen.selfTest(check)
    }
}

extension CodexScreen {
    static func selfTest(_ check: (String, Bool, String) -> Void) {
        let approval = ["› please approve this", "", "    ▸ Running touch /tmp/x", "", "", "  Would you like to run the following command?", "", "  Environment: local", "", "  Reason: Make a file outside the project?", "",
                        "  $ touch /tmp/x &&", "    echo done", "", "", "› 1. Yes, proceed (y)", "  2. Yes, and don't ask again for commands that start with `touch", "     /tmp/x` (p)", "  3. No, and tell Codex what to do differently (esc)", "",
                        "  Press enter to confirm or esc to cancel"]
        let pageRows = ["› earlier", "  >_ Session status   v0.180.0", "   Overview   Configuration   Session", "  Model: GPT-6", "  ←/→ tabs · c copy all · esc close"]
        check("codex: status page excludes history", page(pageRows)?.text == ["Overview   Configuration   Session", "Model: GPT-6"]
              && !hasPrompt(pageRows, cursorRow: 3) && question(pageRows) == nil, "")
        check("codex: actual model and effort from default status line", modelLabel(["  GPT-6.3 Astra medium · ~/shop"]) == "GPT-6.3 Astra medium"
              && modelLabel(["  ~/shop · main"]) == nil, "")
        check("codex: no stale approval from a numbered transcript", question(["1. previous", "2. previous", "  enter select · esc back"]) == nil, "")
        check("codex: keep folded pastes and attachments intact", hasAttachment("[Pasted Content 3000 chars]") && hasAttachment("test [Image #1]") && !hasAttachment("test"), "")
        check("codex: answer numbers can't overflow", ProjectTools.pick(String(Int.min), from: [("1", "yes")]) == nil, "")
        let q = question(approval)
        check("codex: an approval as a card", q?.kind == .permission && q?.action == "run a command" && q?.code == ["touch /tmp/x && echo done"] && q?.context == "Make a file outside the project?"
              && q?.options.map(\.label) == ["Yes, proceed", "Yes, and don't ask again for commands that start with `touch /tmp/x`", "No, and tell Codex what to do differently"] && q?.takesWords == true
              && q?.options.map { ChatCards.shortLabel($0.label) } == ["Allow once", "Always allow ones like it", "Deny"], "\(String(describing: q))")
        let model = ["  >_ OpenAI Codex (v0.175.0)", "     ~/shop", "", "", "", "  Select Model and Effort", "", "", "› 1. GPT-6.2-Sol    Fast, go-to model.", "  2. GPT-6.2-Astra  Most capable.", "  enter select · esc back"]
        let m = question(model)
        let effort = ["  Select Reasoning Level for Model", "› 1. Low", "  2. Medium", "  enter default · s session · esc back"]
        let advanced = ["  Advanced Reasoning", "  ⚠ Consumes usage limits faster", "  1. Max", "› 2. Ultra", "  enter select · esc back"]
        check("codex: identify model and reasoning screens", modelStep(model, question: m) == .model
              && modelStep(effort, question: question(effort)) == .effort
              && modelStep(advanced, question: question(advanced)) == .advanced, "")
        let other = model + ["  Proceed?", "› 1. Yes", "  2. No", "  enter select · esc back"]
        check("codex: never back out of approvals or unrelated questions to send", modelStep(approval, question: q) == nil
              && modelStep(other, question: question(other)) == nil, "")
        check("codex: a menu of its own", m?.kind == .choice && m?.options.map(\.label) == ["GPT-6.2-Sol", "GPT-6.2-Astra"] && m?.options.first?.detail == "Fast, go-to model." && m?.title == "Select Model and Effort", "\(String(describing: m))")
        let picker = ["› 1. plan", "  2. implement", "", "  Select mode", "", "  Default", "› Plan", "  enter select ·", "  esc back", ""]
        let choice = question(picker)
        var moved = picker
        moved[5] = "› Default"
        moved[6] = "  Plan"
        var changed = moved
        changed[3] = "  Select another mode"
        check("codex: only confirm the requested live option", choice.map {
            canConfirm($0, at: 0, rows: moved) && !canConfirm($0, at: 0, rows: picker)
                && !canConfirm($0, at: 0, rows: changed)
        } == true, "")
        check("codex: delayed paste stops at a menu or page", blocksSubmission(picker) && blocksSubmission(["esc close"]) && !blocksSubmission(["› draft"]), "")
        check("codex: worker sees only live options", ChatLog.agentQuestion(picker, kind: .codex)?.options.map(\.label) == ["Default", "Plan"]
              && ChatLog.agentQuestion(Array(picker.prefix(2)), kind: .codex) == nil, "")
        check("codex: a wrapped footer and earlier list stay out of keyboard navigation",
              choice?.options.map(\.label) == ["Default", "Plan"] && choice?.options.map(\.key) == ["nav:1:0", "nav:1:1"],
              "\(String(describing: choice))")
        check("codex: menus never become drafts", promptBox(picker, cursorRow: 6) == nil
              && promptBox(approval, cursorRow: 15) == nil && !hasPrompt(picker, cursorRow: 6), "")
        check("codex: ordinary draft words are not key hints", promptBox(["› center description"], cursorRow: 0) == "center description"
              && promptBox(["› compare enter and esc"], cursorRow: 0) == "compare enter and esc", "")
        let huge = ["\(Int.max). output", "› 1. Yes", "  2. No", "  enter select · esc back"]
        check("codex: a large number before a menu", question(huge)?.options.map(\.label) == ["Yes", "No"], "")
        let idle = ["• It's done.", "", "› Ask Codex to do anything", "", "  gpt-5.5-codex default · ~/shop", "  ← for agents · ? for shortcuts"], typed = ["› two lines", "  of it", "", "  gpt-5.5-codex default"]
        check("codex: its box", promptBox(idle, cursorRow: 2) == nil && promptBox(typed, cursorRow: 1) == "two lines\nof it" && hasPrompt(idle, cursorRow: 2) && question(idle) == nil && !hasPrompt(model, cursorRow: 8), "")
        check("codex: its busy line", busy(["• Working (1m 3s • esc to interrupt) · 1 background terminal running"]) == "Working 1m 3s" && busy(idle) == nil, busy(["• Working (1m 3s • esc to interrupt)"]) ?? "nil")
        check("codex: the conversation's name in its title", name(inTitle: "⠙ Fix it | shop") == "Fix it" && name(inTitle: "[ ! ] Action Required | Fix it | shop") == "Fix it" && name(inTitle: "shop") == nil && name(inTitle: "a | b | shop") == "a | b", "")
        // Which one it's on, when only its title says: the latest of that name in its folder, not one another Codex is on.
        let a = "01a2855d-4eb3-7633-aab8-2f0688ab40ad", b = "01a2855d-b708-7543-a24e-d90cbd1ac001", c = "01a2857b-df84-7111-a442-0dd73336c50b"
        let index = threads(index: Data(#"{"id":"\#(a)","thread_name":"Fix it"}"#.utf8) + Data("\n".utf8) + Data(#"{"id":"\#(b)","thread_name":"Fix it"}"#.utf8) + Data("\n".utf8) + Data(#"{"id":"\#(c)","thread_name":"please approve this and here is a very long first message t…"}"#.utf8))
        func on(_ title: String?, _ set: (inout Seen) -> Void = { _ in }, forked: [String: String] = [:]) -> String? {
            var seen = Seen(title: title, began: .distantFuture, cwd: "/w/shop")
            set(&seen)
            return pick(seen, threads: index, recent: { [c, b, a] }, folder: { [a, b, c].contains($0) ? "/w/shop" : nil }, forked: { forked[$0] })
        }
        check("codex: which conversation, by its title", on("Fix it | shop") == b && on("Fix it | shop", { $0.taken = [b] }) == a && on("⠙ please approve this and here is a very long f... | shop") == c
              && on("shop") == nil && on("shop", { $0.resumed = a }) == a && on("shop", { $0.began = CodexFiles.began(c)!.addingTimeInterval(-1) }) == c, "\(on("Fix it | shop") ?? "-")")
        check("codex: two of one name keep to their own, but for a fork", on("Fix it | shop", { $0.current = a }) == a && on("Fix it | shop", { $0.current = a }, forked: [b: a]) == b
              && on("Fix it | shop", { $0.current = a; $0.taken = [b] }, forked: [b: a]) == a, "")
        check("codex: restored panes keep their IDs even with matching titles", on("Fix it | shop", { $0.resumed = a }) == a
              && on("Fix it | shop", { $0.resumed = b }) == b, "")
        check("codex: a title alone cannot borrow another folder or pane's session",
              on("Fix it | shop", { $0.cwd = "/other/shop" }) == nil && on("Fix it | shop", { $0.taken = [a, b] }) == nil, "")
        let renamed = threads(index: Data("{\"id\":\"x\",\"thread_name\":\"old\"}\n{\"id\":\"y\",\"thread_name\":\"other\"}\n{\"id\":\"x\",\"thread_name\":\"new\"}\n".utf8))
        check("codex: session rename keeps most recent name and order", renamed.map(\.name) == ["new", "other"], "")
        let new = "01a2857f-0000-7111-a442-0dd73336c50b"
        check("codex: a new conversation after another", on("shop", { $0.held = [a] }) == a && on("shop", { $0.held = [a, new]; $0.current = a; $0.named = true }) == new
              && on("Fix it | shop", { $0.held = [a, new] }) == a && on("shop", { $0.current = a; $0.named = true; $0.began = .distantPast }) == nil, "")
        CodexFiles.selfTest(check)
    }
}

extension CodexFiles {
    static func selfTest(_ check: (String, Bool, String) -> Void) {
        let a = "01a2857b-df84-7111-a442-0dd73336c50b", a2 = "01a2857c-260e-77a1-ad85-453d51ad9894", f = "01a2857c-4384-7340-8da2-362e17573af4"
        check("codex: a file's conversation, from its name", ids(file: "rollout-2026-12-17T11-30-17-\(a).jsonl")! == (a, a) && ids(file: "rollout-2026-12-17T11-30-35-\(a)_\(a2).jsonl")! == (a, a2) && ids(file: "notes.jsonl") == nil
              && began("not-an-id") == nil && began(a).map { Int($0.timeIntervalSince1970) } == 1_797_535_817, "\(String(describing: began(a)))")
        // Gone back to an earlier message, then forked: each file goes on from part of the one before.
        let home = NSTemporaryDirectory() + "solanum-codex-\(UUID().uuidString.prefix(8))", day = home + "/sessions/2026/12/17"
        defer { try? FileManager.default.removeItem(atPath: home) }
        try? FileManager.default.createDirectory(atPath: day, withIntermediateDirectories: true)
        func said(_ id: String, _ t: String) -> String { #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","id":"\#(id)","content":[{"type":"text","text":"\#(t)"}]}}}"# + "\n" }
        func meta(_ id: String, _ base: String = "") -> String { #"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"/w/shop","history_mode":"paginated"\#(base)}}"# + "\n" }
        func base(_ id: String, _ end: Int) -> String { #","history_base":{"thread_id":"\#(id)","end_ordinal_exclusive":2,"end_byte_offset":\#(end)}"# }
        let first = meta(a) + said("1", "one"), second = meta(a, base(a, first.utf8.count)) + said("3", "three")
        try? (first + said("2", "two")).write(toFile: day + "/rollout-2026-12-17T11-30-17-\(a).jsonl", atomically: true, encoding: .utf8)
        let files = CodexFiles(home: home), had = files.path(a)
        try? second.write(toFile: day + "/rollout-2026-12-17T11-30-35-\(a)_\(a2).jsonl", atomically: true, encoding: .utf8)
        try? (meta(f, base(a2, second.utf8.count)) + said("4", "four")).write(toFile: day + "/rollout-2026-12-17T11-30-43-\(f).jsonl", atomically: true, encoding: .utf8)
        let log = ChatLog(), parts = files.path(f).map(files.parts) ?? []
        for p in parts { log.feed((FileManager.default.contents(atPath: p.path) ?? Data()).prefix(p.upTo.map(Int.init) ?? .max)) }
        check("codex: a conversation over several files", had?.hasSuffix("17-\(a).jsonl") == true && files.path(a)?.hasSuffix("_\(a2).jsonl") == true && parts.count == 3
              && log.items.map(\.kind) == [.user("one"), .user("three"), .user("four")] && files.folder(f) == "/w/shop" && files.recent() == [f, a], "\(parts.map(\.path)) \(log.items)")
        if let newest = files.path(a) {
            try? FileManager.default.moveItem(atPath: newest, toPath: newest + ".archived")
            check("codex: a moved continuation invalidates its cached path", files.path(a) == had, "")
        }
        // Reopen a long session with a code example in its inherited history.
        if let original = had, let current = parts.last?.path {
            func reply(_ body: String) -> String {
                #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","content":[{"text":"~~~python\n\#(body)\n~~~"}]}}}"# + "\n"
            }
            let code = "def hello():\\n    print('🌸')\\n\\nhello()"
            let history = first + reply(code)
            try? (history + reply("discarded()")).write(toFile: original, atomically: true, encoding: .utf8)
            let start = meta(f, base(a, history.utf8.count)) + String(repeating: said("5", "later"), count: 55)
                + #"{"type":"response_item","payload":{"text":""# + String(repeating: "x", count: 4 << 20) + "\"}}\n"
            try? start.write(toFile: current, atomically: true, encoding: .utf8)
            var index = CodexCodeIndex()
            index.update(files, path: current)
            check("codex: no stale reply in the next notification", index.lastExchange?.prompt == "later" && index.lastExchange?.reply == nil, "")
            let (t, _) = CoreSelfTest.make(60, 8)
            CoreSelfTest.feed(t, "  def hello():\r\n      print('🌸')\r\n\r\n  hello()\r\n")
            let boxes = t.snapshot().findBoxes(code: index.blocks)
            check("codex: restored old code has a copy target", index.blocks.count == 1 && boxes.count == 1
                  && boxes.first?.copyText == "def hello():\n    print('🌸')\n\nhello()", "\(index.blocks)")
            let limits = #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":62,"window_minutes":300,"resets_at":1798519159},"secondary":{"used_percent":10,"window_minutes":10080}}}}"# + "\n"
            let contextOnly = #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":null}}"# + "\n"
            try? (start + reply("later()") + limits + contextOnly).write(toFile: current, atomically: true, encoding: .utf8)
            index.update(files, path: current)
            index.update(files, path: current)
            check("codex: terminal keeps remaining limits across context updates", index.limits == [
                CodexLimit(label: "5h", remaining: 38, reset: Date(timeIntervalSince1970: 1798519159)),
                CodexLimit(label: "Week", remaining: 90, reset: nil)], "\(index.limits)")
            check("codex: new notification follows the latest turn", index.lastExchange?.prompt == "later" && index.lastExchange?.reply?.contains("later()") == true, "")
            check("codex: new code keeps earlier copy targets", index.blocks.count == 2 && index.blocks.last == "later()", "\(index.blocks)")
            let rewind = #"{"type":"event_msg","payload":{"type":"thread_rolled_back","num_turns":55}}"# + "\n"
            try? (start + reply("later()") + limits + contextOnly + rewind).write(toFile: current, atomically: true, encoding: .utf8)
            index.update(files, path: current)
            check("codex: rewind restores the inherited notification", index.lastExchange?.prompt == "one" && index.lastExchange?.reply != nil && index.blocks.count == 1, "")
            let legacy = meta(a) + #"{"type":"event_msg","payload":{"type":"user_message","message":"legacy prompt"}}"# + "\n"
                + #"{"type":"event_msg","payload":{"type":"agent_message","message":"**legacy reply**"}}"# + "\n"
            try? legacy.replacingOccurrences(of: "paginated", with: "legacy").write(toFile: original, atomically: true, encoding: .utf8)
            index.update(files, path: original)
            check("codex: older sessions have notification previews", index.lastExchange?.prompt == "legacy prompt" && index.lastExchange?.reply == "legacy reply", "")
            let large = #"{"type":"response_item","payload":{"text":""# + String(repeating: "y", count: 2 << 20)
            try? (legacy.replacingOccurrences(of: "paginated", with: "legacy") + large).write(toFile: original, atomically: true, encoding: .utf8)
            index.update(files, path: original)
            if let h = FileHandle(forWritingAtPath: original) {
                defer { try? h.close() }
                h.seekToEndOfFile()
                h.write(Data(("\"}}\n" + said("6", "split")).utf8))
                index.update(files, path: original)
                check("codex: resume indexing after an unfinished multi-chunk tool record", index.lastExchange?.prompt == "split", "")
            }
        }
    }
}

extension AgyReader {
    /// Antigravity in the chat view: its log as it writes it (1.5.27), and its screens.
    static func selfTest(_ check: (String, Bool, String) -> Void) {
        func log(_ lines: [String]) -> ChatLog {
            let l = ChatLog()
            l.feed(Data((lines.joined(separator: "\n") + "\n").utf8))
            return l
        }
        func tools(_ l: ChatLog) -> [ChatTool] { l.items.flatMap { i -> [ChatTool] in if case .tools(let c) = i.kind { return c } else { return [] } } }
        let talk = log([#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nRun ls here\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: now.\n</ADDITIONAL_METADATA>"}"#,
                        #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-hydrogen-medium","thinking":"secret","tool_calls":[{"name":"run_command","args":{"CommandLine":"ls","toolSummary":"List the files"}},{"name":"read_file","args":{"Path":"/w/shop/README.md"}}]}"#,
                        #"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":0,"content":"Created At: a\nCompleted At: b\nCommand exited with code 0.\n\nCommand output:\na.swift\r\nREADME.md\r\n"}"#,
                        #"{"step_index":3,"source":"MODEL","type":"GENERIC","status":"ERROR","error":"permission check failed: user denied permission"}"#,
                        #"{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"There are **two** files."}"#,
                        #"{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"edit_file","args":{"Path":"/w/a.swift","Edits":[{"Target":"a","Replacement":"b\nc"}]}},{"name":"mcp_solanum_open_page","args":{"url":"http://127.0.0.1:3000"}}]}"#,
                        #"{"step_index":6,"source":"MODEL","type":"GENERIC","status":"CANCELED","content":"Step was canceled"}"#])
        let calls = tools(talk)
        check("agy: your message, its words, its calls and their results", talk.items.first?.kind == .user("Run ls here") && talk.items.contains { $0.kind == .assistant("There are **two** files.") }
              && calls.map(\.summary) == ["Bash: List the files", "Read shop/README.md", "Edit w/a.swift", "Solanum: open page http://127.0.0.1:3000"] && calls[0].result == "a.swift\nREADME.md\n"
              && calls[1].failed && calls[2].added == 2 && calls[2].removed == 1 && calls[2].failed && calls[3].result != nil
              && talk.items.last?.kind == .notice("Interrupted") && talk.model.map(ChatLog.modelName) == "Gemini 4 Hydrogen", "\(talk.items.map(\.kind))")
        let ask = ["> Run the command: git log --oneline -1", "", "● Ran (git log --oneline -1) (ctrl+o to expand)", "", "Command", String(repeating: "─", count: 40), "",
                   "Requesting permission for:", "   git log --oneline -1", "", "Run this command?", "> 1. Yes, run command", "  2. Yes, and always allow in this conversation for commands that start with 'git log'",
                   "  3. No, cancel", "", "  ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command", "esc to cancel                         accept-edits · Gemini 4 Hydrogen · medium · ⚑ 1 needs you"]
        let q = AgyScreen.question(ask)
        check("agy: its permission as a card", q?.kind == .permission && q?.action == "run a command" && q?.code == ["git log --oneline -1"] && q?.options.map(\.key) == ["1", "2", "3"], "\(String(describing: q))")
        let model = ["> ", String(repeating: "─", count: 40), "Switch Model", "", "  Search:", "          ────────────────────", "", "> Gemini 4 Hydrogen (current)", "  Gemini 4 Carbon", "  Claude Opus 5.5", "",
                     "  Effort  ◂ ●━━◉── ▸", "", "Keyboard: ↑/↓ Navigate  ←/→ Effort  enter Select  esc Go Back"]
        let m = AgyScreen.question(model)
        check("agy: a menu of its own", m?.title == "Switch Model" && m?.options.map(\.label) == ["Gemini 4 Hydrogen (current)", "Gemini 4 Carbon", "Claude Opus 5.5"] && m?.options.first?.key == "nav:0:0", "\(String(describing: m))")
        let working = ["> Run the command sleep 20", "", "○ Running (sleep 20) (ctrl+o to expand)", "⢿  Running command... 1s", "▸ also say hi (alt+m to send immediately)", String(repeating: "─", count: 40), ">", String(repeating: "─", count: 40),
                       "  Press up to edit queued messages                                   accept-edits · Gemini 4 Hydrogen · medium"]
        check("agy: busy, what's queued, its mode and model", AgyScreen.busy(working) == "Running command… 1s" && AgyScreen.queued(working) == ["also say hi"]
              && AgyScreen.footer(working).map { "\($0.mode) \($0.model)" } == "acceptEdits Gemini 4 Hydrogen" && AgyScreen.busy(model) == nil, "")
        check("agy: which conversation", AgyScreen.name(inTitle: "⚑ 1 needs you · Antigravity CLI · Git Log Command") == "Git Log Command" && AgyScreen.name(inTitle: "zsh") == nil
              && AgyFiles(home: "/nowhere").pick(open: ["f411c491-6b8d-458b-a694-3a7df6e06cdd", "x.db"], title: nil, folder: "/w") == "f411c491-6b8d-458b-a694-3a7df6e06cdd"
              && AgyFiles(home: "/nowhere").pick(open: [], title: "Antigravity CLI · Old one", folder: "/w") == nil, "")
    }
}
