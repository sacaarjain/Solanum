import Foundation

/// The window test's "chat codex:" steps: a tab's chat on Codex, its records and its screens as the real one's are (0.175),
/// stood in for.
func chatCodexWindowTest(window: TerminalWindow, pane chatPane: @escaping () -> TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    var home: TerminalPane?
    var chat: ChatController { (home ?? chatPane()).chat }
    let file = NSTemporaryDirectory() + "solanum-chat-codex-\(ProcessInfo.processInfo.processIdentifier).jsonl"
    var before: (path: String?, model: String?, usage: ChatLog.Usage?, mode: String), since = Date()
    before = (nil, nil, nil, "default")
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) {
        steps.append(("chat codex: " + name, { since = Date(); action() }, {
            chat.refreshScreen()
            window.redrawNowForTest()
            return done()
        }))
    }
    func snapshot(_ name: String) -> Bool { snapshots.map { window.saveSnapshot(to: $0 + "\\" + name + ".png") } ?? true }
    func hit(_ id: String) -> UIRect? { chat.hits.last { $0.id == id }?.rect }
    func click(_ id: String) { if let r = hit(id) { window.click(r) } }
    func words(_ id: String) -> [String] {
        (chat.placedPieces.first { $0.id == id }?.ops ?? []).compactMap { op in
            switch op {
            case let .text(t, _, _, _, _, _), let .link(t, _, _, _), let .button(t, _, _, _): return t
            default: return nil
            }
        }
    }
    func add(_ payload: [String: Any], _ type: String = "event_msg") {
        guard let data = try? JSONSerialization.data(withJSONObject: ["type": type, "payload": payload]), let h = FileHandle(forWritingAtPath: file) else { return }
        h.seekToEndOfFile()
        h.write(data + Data("\n".utf8))
        h.closeFile()
        chat.readNow()
    }
    func item(_ i: [String: Any]) { add(["type": "item_completed", "item": i]) }
    func yours(_ id: String, _ text: String) { item(["type": "UserMessage", "id": id, "content": [["type": "text", "text": text]]]) }
    func says(_ id: String, _ text: String) { item(["type": "AgentMessage", "id": id, "content": [["type": "Text", "text": text]]]) }
    func screen(_ rows: [String], cursor: Int, _ status: AgentStatus) { (chat.devRows, chat.devCursor, chat.devStatus) = (rows, cursor, status) }
    let foot = ["", "  gpt-5.5-codex default · C:\\work\\shop", "  ← for agents · ? for shortcuts"]
    func idle(_ box: String = "Ask Codex to do anything") { screen(["• It's done.", "", "› " + box] + foot, cursor: 2, .done) }
    func working() { screen(["    ▸ Running swift test", "", "• Working (4s • esc to interrupt) · 1 background terminal running", "", "", "› Ask Codex to do anything"] + foot, cursor: 5, .working) }

    step("its conversation, from its own records", {
        home = chatPane()
        before = (chat.devPath, chat.model, chat.usage, chat.mode)
        try? "".write(toFile: file, atomically: true, encoding: .utf8)
        (chat.devKeys, chat.pending, chat.lastSent, chat.model, chat.usage) = ([], [], nil, nil, nil)
        chat.devAgent = .codex
        chat.devPath = file
        add(["id": "t", "cwd": "C:\\work\\shop", "history_mode": "paginated"], "session_meta")
        add(["cwd": "C:\\work\\shop", "model": "gpt-5.5-codex"], "turn_context")
        yours("cx-u1", "Trim the name before signing in")
        says("cx-a1", "I'll look at how it signs in first.")
        item(["type": "CommandExecution", "id": "cx-c1", "command": ["pwsh.exe", "-Command", "Get-Content src\\SignIn.swift"], "parsed_cmd": [["type": "read", "cmd": "", "name": "SignIn.swift", "path": "src\\SignIn.swift"]],
              "status": "completed", "aggregated_output": "func signIn()"])
        item(["type": "FileChange", "id": "cx-e1", "changes": ["C:\\work\\shop\\src\\SignIn.swift": ["type": "update", "unified_diff": "@@ -1 +1,2 @@\n-a\n+b\n+c\n"]], "status": "completed"])
        says("cx-a2", "Done: the name is **trimmed** before signing in.")
        add(["type": "token_count", "info": ["last_token_usage": ["total_tokens": 61_280], "model_context_window": 258_400], "rate_limits": ["primary": ["used_percent": 12, "window_minutes": 300], "secondary": ["used_percent": 40, "window_minutes": 10_080]]])
        idle()
        (chat.fromBottom, chat.scrollTarget) = (0, 0)
    }, done: {
        guard case .tools(let calls)? = chat.items.dropFirst(2).first?.kind, calls.map(\.summary) == ["Read src\\SignIn.swift", "Edit src/SignIn.swift"], calls.last?.added == 2 else { return false }
        return chat.items.count == 4 && chat.modelLabel == "GPT-5.5 Codex" && chat.usage == ChatLog.Usage(context: 20, fiveHour: 12, week: 40) && chat.question == nil && chat.busy == nil
    })
    step("under its own mark and name, with no permission mode to pick", done: {
        let marked = chat.placedPieces.contains { $0.ops.contains { if case .mark(.codex, _, _) = $0 { return true } else { return false } } }
        return marked && chat.agentName == "Codex" && hit("model") != nil && hit("mode") == nil && snapshot("chat-codex")
    })
    step("its commands", done: { chat.commandList.contains { $0.insert == "/permissions" } && !chat.commandList.contains { $0.insert == "/btw" } })
    step("an approval as a card", {
        screen(["› Trim it", "", "    ▸ Running git push", "", "", "  Would you like to run the following command?", "", "  Reason: It sends the branch to GitHub.", "", "  $ git push origin main", "", "",
                "› 1. Yes, proceed (y)", "  2. Yes, and don't ask again for commands that start with `git push` (p)", "  3. No, and tell Codex what to do differently (esc)", "", "  Press enter to confirm or esc to cancel"],
               cursor: 16, .waiting)
    }, done: {
        chat.question?.action == "run a command" && chat.question?.code == ["git push origin main"] && words("tail").contains("Codex wants to run a command")
            && ["Allow once", "Always allow ones like it", "Deny"].allSatisfy(words("tail").contains) && snapshot("chat-codex-approval")
    })
    step("Allow once presses its number", { chat.devKeys = []; click("answer.1") }, done: { chat.devKeys == ["1"] })
    step("its busy line, and what's queued with no way to take it back", {
        working()
        chat.pending = [ChatOnItsWay(text: "and the tests", at: Date(), queued: true), ChatOnItsWay(text: "on both", at: Date(), queued: true)]
    }, done: {
        chat.busy == "Working 4s" && hit("queue.now") != nil && hit("queue.edit") == nil && chat.onTheirWay.waiting.count == 2 && snapshot("chat-codex-queue")
    })
    step("↑ doesn't reach for them", { chat.devKeys = []; _ = window.keyDown(Win.VK_UP, shift: false, ctrl: false, alt: false) }, done: {
        chat.devKeys.isEmpty && chat.onTheirWay.waiting.count == 2
    })
    step("they go in as one", { chat.input = ChatInputText(); yours("cx-u2", "and the tests\non both") }, done: { chat.pending.isEmpty && chat.items.count == 5 })
    step("Esc stops it, once", {
        chat.devKeys = []
        _ = window.keyDown(Win.VK_ESCAPE, shift: false, ctrl: false, alt: false)
    }, done: {
        if chat.devKeys == ["\u{1b}"], chat.devStatus == .working {
            add(["type": "turn_aborted", "reason": "interrupted"])
            idle()
        }
        return chat.devKeys == ["\u{1b}"] && chat.stopping == nil && chat.busy == nil && chat.input.isEmpty && chat.items.last?.kind == .notice("Interrupted") && Date().timeIntervalSince(since) > 1
    })
    step("its menu of models as a card", {
        screen(["  Select Model and Effort", "", "", "› 1. GPT-6.2-Sol    Fast, go-to model.", "  2. GPT-6.2-Astra  Most capable.", "  enter select · esc back"], cursor: 5, .waiting)
    }, done: {
        chat.question?.title == "Select Model and Effort" && chat.question?.options.map(\.label) == ["GPT-6.2-Sol", "GPT-6.2-Astra"] && hit("answer.2") != nil && snapshot("chat-codex-models")
    })
    step("(its chat gone)", {
        (chat.devAgent, chat.devPath, chat.devStatus, chat.devRows, chat.devKeys) = (nil, before.path, nil, nil, [])
        (chat.model, chat.usage, chat.mode) = (before.model, before.usage, before.mode)
        (chat.question, chat.busy, chat.pending, chat.stopping, chat.lastSent, chat.settled, chat.answering) = (nil, nil, [], nil, nil, [], nil)
        chat.readNow()
        chat.invalidate()
        try? FileManager.default.removeItem(atPath: file)
    }, done: { !chat.isCodex && !chat.items.contains { $0.id == "cx-a2" } })
    return steps
}

/// The window test's "chat agy:" steps: the same chat on Antigravity, its log and its screens as the real one's are (1.5.27).
func chatAgyWindowTest(window: TerminalWindow, pane chatPane: @escaping () -> TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    var home: TerminalPane?
    var chat: ChatController { (home ?? chatPane()).chat }
    let file = NSTemporaryDirectory() + "solanum-chat-agy-\(ProcessInfo.processInfo.processIdentifier).jsonl"
    var before: (path: String?, model: String?, mode: String) = (nil, nil, "default")
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) {
        steps.append(("chat agy: " + name, action, {
            chat.refreshScreen()
            chat.readMode()
            window.redrawNowForTest()
            return done()
        }))
    }
    func snapshot(_ name: String) -> Bool { snapshots.map { window.saveSnapshot(to: $0 + "\\" + name + ".png") } ?? true }
    func hit(_ id: String) -> UIRect? { chat.hits.last { $0.id == id }?.rect }
    func click(_ id: String) { if let r = hit(id) { window.click(r) } }
    func add(_ step: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: step), let h = FileHandle(forWritingAtPath: file) else { return }
        h.seekToEndOfFile()
        h.write(data + Data("\n".utf8))
        h.closeFile()
        chat.readNow()
    }
    let across = String(repeating: "─", count: 60), foot = "esc to cancel                         accept-edits · Gemini 4 Hydrogen · medium"
    func screen(_ rows: [String], _ status: AgentStatus) { (chat.devRows, chat.devCursor, chat.devStatus) = (rows + [across, "> ", across, foot], rows.count + 1, status) }

    step("its conversation, from its log", {
        home = chatPane()
        before = (chat.devPath, chat.model, chat.mode)
        try? "".write(toFile: file, atomically: true, encoding: .utf8)
        (chat.devKeys, chat.pending, chat.lastSent, chat.model) = ([], [], nil, nil)
        chat.devAgent = .antigravity
        chat.devPath = file
        add(["step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "content": "<USER_REQUEST>\nWhat's in this folder?\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe time.\n</ADDITIONAL_METADATA>"])
        add(["step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "model": "gemini-4-hydrogen-medium", "tool_calls": [["name": "run_command", "args": ["CommandLine": "dir", "toolSummary": "List the folder"]]]])
        add(["step_index": 2, "source": "MODEL", "type": "GENERIC", "status": "DONE", "exit_code": 0, "content": "Created At: a\nCompleted At: b\nCommand exited with code 0.\n\nCommand output:\nREADME.md\r\n"])
        add(["step_index": 3, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Just a **README**."])
        screen(["> What's in this folder?", "", "● Ran (dir)", "", "  Just a README.", ""], .done)
    }, done: {
        guard case .tools(let calls)? = chat.items.dropFirst().first?.kind, calls.first?.summary == "Bash: List the folder", calls.first?.result == "README.md\n" else { return false }
        return chat.items.count == 3 && chat.agentName == "Antigravity" && chat.modelLabel == "Gemini 4 Hydrogen" && chat.mode == "acceptEdits" && hit("mode") != nil && snapshot("chat-agy")
    })
    step("its permission as a card", {
        let ask = ["Requesting permission for:", "   git push", "", "Run this command?", "> 1. Yes, run command", "  2. Yes, and always allow in this conversation for commands that start with 'git push'", "  3. No, cancel", "",
                   "  ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command", foot]
        (chat.devRows, chat.devCursor, chat.devStatus) = (["> Push it", "", "Command", across, ""] + ask, 14, .waiting)
    }, done: { chat.question?.kind == .permission && chat.question?.code == ["git push"] && hit("answer.1") != nil && snapshot("chat-agy-ask") })
    step("its busy line, and what's queued, read off its screen", {
        screen(["> Run the tests", "", "○ Running (swift test)", "⢿  Running command... 3s", "▸ and the docs (alt+m to send immediately)"], .working)
    }, done: { chat.busy == "Running command… 3s" && chat.queued == ["and the docs"] && chat.onTheirWay.waiting.map(\.text) == ["and the docs"] })
    step("Send now is its Alt+M", { chat.devKeys = []; click("queue.now") }, done: { chat.devKeys == ["\u{1b}m"] })
    step("(its chat gone)", {
        (chat.devAgent, chat.devPath, chat.devStatus, chat.devRows, chat.devKeys) = (nil, before.path, nil, nil, [])
        (chat.model, chat.mode, chat.agyModel, chat.queued) = (before.model, before.mode, nil, [])
        (chat.question, chat.busy, chat.pending, chat.stopping, chat.lastSent) = (nil, nil, [], nil, nil)
        chat.readNow()
        chat.invalidate()
        try? FileManager.default.removeItem(atPath: file)
    }, done: { !chat.isAgy && chat.agentName == "Claude" })
    return steps
}
