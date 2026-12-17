import Foundation

/// The window test's "chat workers:" steps (WindowSelfTest runs them after the "chat view:" ones that have a project): a
/// Lead's chat with three workers (scripts/parity/chat-workers.jsonl, which the parity scenes show too), each in its own
/// color with its line, then replying to a part of it, and the bar of what still needs an answer.
func chatWorkersWindowTest(window: TerminalWindow, pane chatPane: @escaping () -> TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("chat workers: " + name, action, done)) }
    func snapshot(_ name: String) -> Bool {
        window.redrawNowForTest()
        return snapshots.map { window.saveSnapshot(to: $0 + "\\" + name + ".png") } ?? true
    }
    /// The Lead's tab, the one showing when these start.
    var home: TerminalPane?
    var chat: ChatController { (home ?? chatPane()).chat }
    func hit(_ id: String) -> UIRect? { chat.hits.last { $0.id == id }?.rect }
    func placed(_ id: String) -> ChatPlaced? { chat.placedPieces.first { $0.id == id } }
    /// The name chips of an item as laid out.
    func chips(_ id: String) -> [String] {
        (placed(id)?.ops ?? []).compactMap { op in if case let .chip(name, _, _, _, _) = op { return name } else { return nil } }
    }
    /// Those of them drawn as a worker's that's left the project.
    func faded(_ id: String) -> [String] {
        (placed(id)?.ops ?? []).compactMap { op in if case let .chip(name, _, _, _, true) = op { return name } else { return nil } }
    }
    /// Whether an item says a word as a piece of its own (a card's state).
    func says(_ id: String, _ word: String) -> Bool {
        (placed(id)?.ops ?? []).contains { op in if case let .text(t, _, _, _, _, _) = op { return t == word } else { return false } }
    }
    /// Puts a call to one of Solanum's tools, and its result, at the transcript's end, and reads it.
    func called(_ id: String, _ tool: String, _ input: [String: Any], _ result: String) {
        let use: [String: Any] = ["type": "tool_use", "id": "c-" + id, "name": "mcp__solanum__" + tool, "input": input]
        let back: [String: Any] = ["type": "tool_result", "tool_use_id": "c-" + id, "content": result]
        let lines: [[String: Any]] = [["type": "assistant", "uuid": id, "message": ["content": [use]]], ["type": "user", "uuid": id + "r", "message": ["content": [back]]]]
        guard let h = FileHandle(forWritingAtPath: file) else { return }
        h.seekToEndOfFile()
        for l in lines { if let data = try? JSONSerialization.data(withJSONObject: l) { h.write(data + Data("\n".utf8)) } }
        h.closeFile()
        chat.readNow()
        chat.invalidate()
    }
    /// What's changed in what's checked, printed once each time it does.
    var said = ""
    func tell(_ s: String) -> Bool {
        if s != said { said = s; print("    " + s) }
        return true
    }
    let checkout = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = checkout.appendingPathComponent("scripts").appendingPathComponent("parity").appendingPathComponent("chat-workers.jsonl").path
    let file = NSTemporaryDirectory() + "solanum-chat-workers-\(ProcessInfo.processInfo.processIdentifier).jsonl"
    var before: String?, project: ProjectInfo?, stopped: TerminalPane?
    /// Projects this tab led already: the "chat view:" steps start a plan for real, and a Lead stays one once its workers
    /// are gone. Put aside meanwhile, or the chat would show that one's.
    var led: [ProjectInfo] = []

    // MARK: Colored threads

    step("a Lead with three workers", {
        home = chatPane()
        before = chat.devPath
        led = ProjectBook.projects.filter { $0.lead === home }
        led.forEach(ProjectBook.remove)
        try? FileManager.default.removeItem(atPath: file)
        try? FileManager.default.copyItem(atPath: source, toPath: file)
        let p = ProjectInfo(lead: chatPane(), name: "chat-workers", folder: NSTemporaryDirectory(), group: nil, ownsGroup: false)
        p.workers = ["fix-login", "csv-export", "bump-deps"].map { WorkerInfo(name: $0, task: "Its part.") }
        project = p
        ProjectBook.add(p)
        chat.devPath = file
        chat.devStatus = .done
        chat.readNow()
        chat.fromBottom = 0
        chat.scrollTarget = 0
        chat.invalidate()
    }, done: {
        window.redrawNowForTest()
        let w = chat.workers
        return tell("items=\(chat.items.count) colors=\(w.colors) turns=\(w.turns.map { $0 ?? "-" }) asks=\(w.asks.map { ($0.worker ?? "Lead") + ": " + $0.text })")
            && chat.items.count == 15 && w.colors == ["fix-login": 0, "csv-export": 1, "bump-deps": 2] && w.asks.count == 3
    })
    step("one reply's three questions, each in its worker's color with its line", done: {
        window.redrawNowForTest()
        let threads = placed("w-a13.0")?.threads.map { $0.worker ?? "-" } ?? []
        let lines = chat.threadLines.map(\.worker)
        return tell("threads=\(threads) chips=\(chips("w-a13.0")) lines=\(lines)")
            && threads == ["-", "fix-login", "csv-export", "fix-login", "-"] && chips("w-a13.0") == ["fix-login", "csv-export", "fix-login"]
            && lines.suffix(4) == ["fix-login", "csv-export", "fix-login", "bump-deps"] && snapshot("chat-workers")
    })
    step("a worker's report, the call about it and the Lead's reply on one unbroken line", {
        // From the top: what's in view is the first of it.
        chat.fromBottom = .greatestFiniteMagnitude
        chat.scrollTarget = chat.fromBottom
        chat.invalidate()
    }, done: {
        window.redrawNowForTest()
        guard let top = placed("w-u3"), let end = placed("w-a5.0"), let line = chat.threadLines.first(where: { $0.worker == "fix-login" }) else { return false }
        let long = end.y + end.h - top.y
        return tell("line \(Int(line.rect.height)) of \(Int(long)), chips \(chips("w-u3")) \(chips("w-u6"))")
            && abs(line.rect.height - long) < 8 * chat.scale && chips("w-u3") == ["fix-login"] && chips("w-u6") == ["csv-export"] && snapshot("chat-workers-threads")
    })
    step("another worker joins: only what names it is laid out again", {
        // (A mark on an item that doesn't name it, gone if it's laid out again.)
        if let l = chat.layouts["w-a5.0"] {
            chat.layouts["w-a5.0"] = ChatLaidOut(kind: l.kind, key: l.key, look: l.look, turn: l.turn, ops: l.ops + [.hit("kept", UIRect(x: 0, y: 0, width: 1, height: 1))],
                                               height: l.height, threads: l.threads)
        }
        project?.workers.append(WorkerInfo(name: "new-one", task: "More."))
        chat.readWorkers()
    }, done: {
        window.redrawNowForTest()
        guard chat.workers.colors["new-one"] == 3 else { return false }
        return chat.layouts["w-a5.0"]?.ops.contains { if case .hit("kept", _) = $0 { return true } else { return false } } == true
    })
    step("(it leaves, and the chat's at its end)", {
        project?.workers.removeAll { $0.name == "new-one" }
        project?.colors["new-one"] = nil
        chat.readWorkers()
        chat.layouts = [:]
        chat.fromBottom = 0
        chat.scrollTarget = 0
    }, done: {
        window.redrawNowForTest()
        return chat.fromBottom == 0 && chat.workers.gone.isEmpty && chat.workers.colors.count == 3
    })

    // MARK: Needs you

    /// Where a run of words in an item was drawn, first to last.
    func words(_ text: String, in id: String) -> (from: UIRect, to: UIRect)? {
        guard let p = placed(id) else { return nil }
        let runs = p.ops.compactMap { op -> (String, UIRect)? in if case let .text(t, r, _, _, _, _) = op { return (t, r) } else { return nil } }
        for i in runs.indices {
            var said = "", k = i
            while k < runs.count, said.count < text.count { said += runs[k].0; k += 1 }
            guard said.trimmingCharacters(in: .whitespaces) == text else { continue }
            func at(_ r: UIRect) -> UIRect { UIRect(x: chat.contentOrigin.x + r.x, y: chat.contentOrigin.y + p.y + r.y, width: r.width, height: r.height) }
            return (at(runs[i].1), at(runs[k - 1].1))
        }
        return nil
    }
    step("what still needs an answer, in one line over the box, the conversation ending over it", {
        chat.refreshNeeds()
    }, done: {
        window.redrawNowForTest()
        guard let bar = chat.needs.rect else { return false }
        return tell("bar \(Int(bar.height)) high over \(Int(chat.boxRect.y - bar.maxY)), \(chat.needs.lines)")
            && chat.needs.asks.map(\.worker) == ["fix-login", "csv-export", "fix-login"] && !chat.needs.open
            && chat.conversationRect.maxY < bar.y && bar.maxY < chat.boxRect.y && hit("need.0") == nil && snapshot("chat-needs-folded")
    })
    step("a click opens it, a row each", {
        if let r = hit("need.toggle") { window.click(r) }
    }, done: {
        window.redrawNowForTest()
        return chat.needs.open && ["need.0", "need.1", "need.2"].allSatisfy { hit($0) != nil } && hit("need.3") == nil
            && chat.conversationRect.maxY < (chat.needs.rect?.y ?? 0)
    })
    step("the pointer on a row shows its Reply and \u{2715}", {
        if let r = hit("need.1") { window.hover(r) }
    }, done: {
        window.redrawNowForTest()
        return hit("need.reply.1") != nil && hit("need.close.1") != nil && hit("need.close.0") == nil && snapshot("chat-needs-open")
    })
    step("(scrolled to the top)", {
        chat.fromBottom = .greatestFiniteMagnitude
        chat.scrollTarget = chat.fromBottom
        chat.invalidate()
    }, done: {
        window.redrawNowForTest()
        return chat.fromBottom > 0
    })
    step("a click on a row goes to its message, lit", {
        if let r = hit("need.0") { window.click(UIRect(x: r.x, y: r.y, width: r.width / 2, height: r.height)) }
    }, done: {
        window.redrawNowForTest()
        guard let p = placed("w-a13.0") else { return false }
        let top = chat.contentOrigin.y + p.y, v = chat.conversationRect
        return tell("message at \(Int(top)) to \(Int(top + p.h)), view \(Int(v.y)) to \(Int(v.maxY)), from its end \(Int(chat.fromBottom))")
            && top >= v.y && top < v.maxY && (chat.flashedItem?.item == "w-a13.0" || chat.needs.open) && snapshot("chat-needs-gone-to")
    })
    step("one closed with its \u{2715} doesn't come back", {
        if let r = hit("need.2") { window.hover(r) }
        window.redrawNowForTest()
        if let r = hit("need.close.2") { window.click(r) }
        chat.readWorkers()
    }, done: {
        window.redrawNowForTest()
        return chat.dismissed == ["w-a13.0?2"] && chat.needs.asks.map(\.worker) == ["fix-login", "csv-export"] && hit("need.2") == nil
    })
    step("it gives way to the list over the box", {
        chat.dismissed = []
        chat.refreshNeeds()
        home?.type("/m")
    }, done: {
        window.redrawNowForTest()
        return chat.listRect != nil && chat.needs.rect == nil && hit("need.toggle") == nil && chat.needs.asks.count == 3
    })
    step("(and is back)", {
        _ = window.keyDown(Win.VK_ESCAPE, shift: false, ctrl: false, alt: false)
        _ = window.keyDown(0x41, shift: false, ctrl: true, alt: false)
        _ = window.keyDown(Win.VK_BACK, shift: false, ctrl: false, alt: false)
    }, done: {
        window.redrawNowForTest()
        return chat.input.isEmpty && chat.needs.rect != nil && chat.needs.open
    })
    step("a tab for a worker", {
        stopped = window.openProjectTab(cwd: NSTemporaryDirectory(), at: nil, column: 0, group: nil, select: false)
    }, done: { stopped?.atPrompt == true })
    step("a worker stopped on a question on its own screen is in it, once", {
        let rows = ["\u{25CF} One thing first.", "", " Which registry should the packages come from?", "", " \u{276F} 1. The public one", "   2. Our mirror", "",
                    " Enter to select \u{00B7} \u{2191}/\u{2193} to navigate \u{00B7} Esc to cancel"]
        stopped?.feedForTest("\u{1b}[2J\u{1b}[H" + rows.joined(separator: "\r\n"))
        stopped?.agentForTest = AgentInfo(kind: .claude, status: .waiting)
        project?.workers.first { $0.name == "bump-deps" }?.pane = stopped
        chat.refreshNeeds()
    }, done: {
        window.redrawNowForTest()
        // (The newest at the top.)
        let last = chat.needs.asks.first
        return tell("\(chat.needs.asks.count) waiting, the first \(last.map { "\($0.kind) \($0.worker ?? "-"): \($0.text)" } ?? "-")")
            && chat.needs.asks.count == 4 && last?.kind == .worker && last?.worker == "bump-deps" && last?.text == "Which registry should the packages come from?"
    })
    step("a click on its row goes to its tab", { if let r = hit("need.0") { window.click(UIRect(x: r.x, y: r.y, width: r.width / 2, height: r.height)) } },
         done: { stopped != nil && window.activePane === stopped })
    step("(back to the Lead's, the worker's closed)", {
        project?.workers.first { $0.name == "bump-deps" }?.pane = nil
        if let i = window.panes.firstIndex(where: { $0 === stopped }) { window.closeTab(i) }
        stopped = nil
        if let i = window.panes.firstIndex(where: { $0 === home }) { window.selectTab(i) }
        chat.refreshNeeds()
    }, done: {
        window.redrawNowForTest()
        return window.activePane === home && chat.needs.asks.count == 3 && chat.needs.rect != nil
    })
    step("a click on its first line folds it", { if let r = hit("need.toggle") { window.click(r) } }, done: {
        window.redrawNowForTest()
        return !chat.needs.open && hit("need.0") == nil
    })

    // MARK: Reply

    step("text picked shows Reply over its end", {
        chat.fromBottom = 0
        chat.scrollTarget = 0
        window.redrawNowForTest()
        if let w = words("OK to delete it?", in: "w-a13.0") { window.drag(fromX: w.from.x + 1, y: w.from.y + w.from.height / 2, toX: w.to.maxX - 1, y: w.to.y + w.to.height / 2) }
    }, done: {
        window.redrawNowForTest()
        guard let r = hit("reply.selection"), let w = words("OK to delete it?", in: "w-a13.0") else { return false }
        return tell("picked \(chat.selectedConversationText ?? "-") of \(chat.selectedConversationWorker ?? "nobody"), Reply \(Int(w.to.y - r.maxY)) over it")
            && chat.selectedConversationText == "OK to delete it?" && chat.selectedConversationWorker == "fix-login" && r.maxY <= w.to.y && snapshot("chat-picked")
    })
    step("Reply puts it in the box as that worker's quote, the caret under it", {
        if let r = hit("reply.selection") { window.click(r) }
        home?.type("yes delete it")
    }, done: {
        window.redrawNowForTest()
        return chat.input.text == "> fix-login: OK to delete it?\nyes delete it" && !chat.hasConversationSelection && hit("reply.selection") == nil
            && chat.quotesInBox.bars.map(\.rgb) == [0x5B8DEF] && chat.quotesInBox.names.count == 1
    })
    step("a second quote goes under it", {
        chat.needs.open = true
        chat.invalidate()
        window.redrawNowForTest()
        if let r = hit("need.1") { window.hover(r) }
        window.redrawNowForTest()
        if let r = hit("need.reply.1") { window.click(r) }
        home?.type("no, ISO only")
    }, done: {
        window.redrawNowForTest()
        let want = "> fix-login: OK to delete it?\nyes delete it\n\n> csv-export: Do you want a setting for the user's own format?\nno, ISO only"
        return tell("box \(chat.input.text.debugDescription)") && chat.input.text == want && chat.quotesInBox.bars.map(\.rgb) == [0x5B8DEF, 0xE36FA8] && snapshot("chat-reply")
    })
    step("the Lead's message under the pointer has Reply, for all of it", {
        chat.needs.open = false
        chat.invalidate()
        window.redrawNowForTest()
        if let p = placed("w-a15.0") { window.hover(UIRect(x: chat.contentOrigin.x + 60 * chat.scale, y: chat.contentOrigin.y + p.y, width: 80, height: p.h)) }
    }, done: {
        window.redrawNowForTest()
        guard let p = placed("w-u14") else { return false }
        // (And a worker's card, with a right-click.)
        let card = chat.replySpot(x: chat.contentOrigin.x + 80 * chat.scale, y: chat.contentOrigin.y + p.y + p.h / 2)
        return chat.hoveredReply == "w-a15.0" && hit("reply.message") != nil && card?.worker == "bump-deps" && card?.text == "The lock file is in too." && snapshot("chat-reply-hover")
    })
    step("Enter sends it, its quotes drawn as quotes", {
        // (Claude Code's screen stood in for: what's sent to it is kept, not typed into the shell.)
        let rule = String(repeating: "\u{2500}", count: 40)
        (chat.devRows, chat.devCursor, chat.devKeys) = (["\u{25CF} Done.", "", rule, "\u{276F} ", rule], 3, [])
        _ = window.keyDown(Win.VK_RETURN, shift: false, ctrl: false, alt: false)
    }, done: {
        window.redrawNowForTest()
        guard let p = placed("sending.0") else { return false }
        let bars = p.ops.compactMap { op -> UInt32? in if case let .fill(r, c, _, _, _, _) = op, r.width <= 3 * chat.scale { return c } else { return nil } }
        return chat.input.isEmpty && chat.devKeys.first?.hasPrefix("> fix-login: OK to delete it?\nyes delete it\n\n> csv-export:") == true && bars == [0x5B8DEF, 0xE36FA8]
    })
    step("the questions it quotes are answered, and the other still waits", {
        let sent = "> fix-login: OK to delete it?\nyes delete it\n\n> csv-export: Do you want a setting for the user's own format?\nno, ISO only"
        let line: [String: Any] = ["type": "user", "uuid": "w-u16", "message": ["content": sent]]
        if let data = try? JSONSerialization.data(withJSONObject: line), let h = FileHandle(forWritingAtPath: file) {
            h.seekToEndOfFile()
            h.write(data + Data("\n".utf8))
            h.closeFile()
        }
        chat.readNow()
        chat.invalidate()
    }, done: {
        window.redrawNowForTest()
        return tell("\(chat.items.suffix(2).map(\.id)), waiting \(chat.needs.lines), solid \(chat.solidness("w-u16"))") && placed("w-u16") != nil && chat.needs.lines == ["Should an empty name show an error, or just do nothing?"] && chat.solidness("w-u16") == 1 && snapshot("chat-reply-sent")
    })

    // MARK: Workers that have left

    step("a worker removed: its chips gray, and only what names it laid out again", {
        if let l = chat.layouts["w-a5.0"] {
            chat.layouts["w-a5.0"] = ChatLaidOut(kind: l.kind, key: l.key, look: l.look, turn: l.turn, ops: l.ops + [.hit("kept", UIRect(x: 0, y: 0, width: 1, height: 1))],
                                                 height: l.height, threads: l.threads)
        }
        project?.workers.removeAll { $0.name == "csv-export" }
        chat.readWorkers()
    }, done: {
        window.redrawNowForTest()
        guard chat.workers.gone == ["csv-export": .removed] else { return false }
        let kept = chat.layouts["w-a5.0"]?.ops.contains { if case .hit("kept", _) = $0 { return true } else { return false } } == true
        return tell("faded \(faded("w-u6")) \(faded("w-a13.0")), kept \(kept)") && kept && faded("w-u6") == ["csv-export"] && faded("w-a13.0") == ["csv-export"]
            && faded("w-u3").isEmpty && chat.workers.colors["csv-export"] == 1
    })
    step("one merged: its report says so", {
        project?.workers.removeAll { $0.name == "bump-deps" }
        called("w-m1", "merge_worker", ["name": "bump-deps"], "Merged solanum/bump-deps (2 commits) into main.")
    }, done: {
        window.redrawNowForTest()
        return tell("gone \(chat.workers.gone)") && chat.workers.gone == ["csv-export": .removed, "bump-deps": .merged] && faded("w-u9") == ["bump-deps"]
            && says("w-u9", "Merged") && !says("w-u9", "Finished") && says("w-u3", "Finished")
    })
    step("(both seen)", {
        chat.fromBottom = .greatestFiniteMagnitude
        chat.scrollTarget = chat.fromBottom
    }, done: { snapshot("chat-workers-gone") })
    step("one started again is back", {
        chat.fromBottom = 0
        chat.scrollTarget = 0
        project?.workers.append(WorkerInfo(name: "bump-deps", task: "More of it."))
        called("w-m2", "start_workers", ["workers": [["name": "bump-deps", "task": "More of it."]]], "Started bump-deps.")
    }, done: {
        window.redrawNowForTest()
        return chat.workers.gone == ["csv-export": .removed] && faded("w-u9").isEmpty && says("w-u9", "Finished") && chat.workers.colors["bump-deps"] == 2
    })

    step("(the project and its chat gone)", {
        if let p = project { ProjectBook.remove(p) }
        led.forEach(ProjectBook.add)
        stopped = nil
        chat.devPath = before
        (chat.devStatus, chat.devRows) = (nil, nil)
        chat.pending = []
        chat.dismissed = []
        chat.readNow()
        chat.invalidate()
        try? FileManager.default.removeItem(atPath: file)
    }, done: { stopped == nil && !chat.items.contains { $0.id == "w-a13.0" } })
    return steps
}
