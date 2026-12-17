import Foundation

/// Claude Code stood in for in a chat's window test: its screen, its queue and its transcript, changed by the keys the chat
/// types as the real one's are (2.1.351). An Esc stops what it's on and, with messages queued, goes straight on with those;
/// ↑ takes them all into its box; a message stopped before it's answered goes back there; /btw opens a panel over it.
final class PretendClaude {
    let chat: ChatController
    let file: String
    var working = false
    /// Something of its own is waiting too (a background task's notice): it goes on with it after the next Esc.
    var stubborn = false
    /// It's begun to answer the message it's on.
    var answered = false
    var queue: [String] = []
    var box = ""
    /// Its side question's panel: what's been asked and answered, and how many of its lines are above what it shows.
    var side: [(question: String, answer: String?)]?
    var sideAbove = 0
    /// The panel doesn't move when it's paged.
    var sideStuck = false
    /// What it answers the next side question with; nil, it's still answering.
    var sideAnswer: String?
    private(set) var escs = 0
    /// Escs while it was stopped: the real one opens its rewind menu.
    private(set) var rewinds = 0
    private(set) var sent: [String] = []
    private var seen = 0, ids = 0, pictures = 0, last: (id: String, text: String)?
    static let panelLines = 8

    init(_ chat: ChatController, file: String) {
        self.chat = chat
        self.file = file
        try? "".write(toFile: file, atomically: true, encoding: .utf8)
        show()
    }

    func add(_ line: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: line), let h = FileHandle(forWritingAtPath: file) else { return }
        h.seekToEndOfFile()
        h.write(data + Data("\n".utf8))
        h.closeFile()
    }

    func said(_ text: String) {
        ids += 1
        answered = true
        add(["type": "assistant", "uuid": "st-a\(ids)", "message": ["model": "claude-opus-5-5", "content": [["type": "text", "text": text]]]])
    }

    /// What's on now taken as a message of yours, and worked on.
    func take(_ text: String) {
        ids += 1
        last = ("st-u\(ids)", text)
        sent.append(text)
        add(["type": "user", "uuid": "st-u\(ids)", "parentUuid": "st-p\(ids)", "message": ["content": text]])
        (working, answered) = (true, false)
    }

    /// The side questions' answers in the transcript in full, as it writes them when its turn ends.
    func keepSide() {
        let list = (side ?? []).map { ["question": $0.question, "answer": $0.answer ?? ""] }
        add(["type": "system", "subtype": "informational", "uuid": "st-s", "pluginRow": ["plugin": "cc-plugin-btw", "name": "state:kept", "data": ["value": list]]])
    }

    /// The keys typed since last time, and its screen after them.
    func step() {
        while seen < chat.devKeys.count {
            key(chat.devKeys[seen])
            seen += 1
        }
        show()
    }

    private func key(_ k: String) {
        if side != nil {
            switch k {
            case "\u{1b}", "\u{18}x": side = nil
            case "\u{1b}[5~": if !sideStuck { sideAbove = max(0, sideAbove - Self.panelLines) }
            case "\u{1b}[6~": if !sideStuck { sideAbove = min(sideAbove + Self.panelLines, max(0, sideLines.count - Self.panelLines)) }
            case "\r":
                let before = sideLines.count
                side?.append((box, sideAnswer))
                // It shows the new one from its question.
                (box, sideAbove) = ("", min(before + 1, max(0, sideLines.count - Self.panelLines)))
            default: box += k
            }
            return
        }
        switch k {
        case "\u{1b}":
            escs += 1
            guard working else { return rewinds += 1 }
            if stubborn { return stubborn = false }
            if !queue.isEmpty {
                let all = queue
                queue = []
                for q in all {
                    add(["type": "queue-operation", "operation": "dequeue"])
                    take(q)
                }
                return
            }
            working = false
            if let last, !answered {
                box = last.text
                add(["type": "user", "uuid": last.id + "x", "parentUuid": last.id, "message": ["content": "[Request interrupted by user]"]])
            }
        case "\u{1b}[A":
            guard !queue.isEmpty else { return }
            box = queue.joined(separator: "\n")
            queue = []
            add(["type": "queue-operation", "operation": "popAll"])
        case "\r":
            defer { box = "" }
            if box.hasPrefix("/btw ") {
                side = [(String(box.dropFirst(5)), sideAnswer)]
                sideAbove = 0
            } else if working {
                queue.append(box)
                add(["type": "queue-operation", "operation": "enqueue", "content": box])
            } else {
                take(box)
            }
        default:
            if k.allSatisfy({ $0 == "\u{15}" }) { box = "" }
            else if k.hasSuffix(".png") {
                // Its own number for a picture, whatever the chat's was.
                pictures += 1
                box += "[Image #\(pictures + 6)]"
            } else { box += k }
        }
    }

    /// All the panel has, its questions and answers.
    private var sideLines: [String] {
        (side ?? []).enumerated().flatMap { i, e -> [String] in
            (i > 0 ? [""] : []) + [" \u{276F} " + e.question, ""]
                + (e.answer.map { $0.components(separatedBy: "\n").enumerated().map { ($0.offset == 0 ? " \u{23FA} " : "   ") + $0.element } } ?? [" \u{2736} Answering\u{2026}"])
        }
    }

    private func show() {
        let rule = String(repeating: "\u{2500}", count: 60)
        var rows = ["\u{25CF} Looking at it.", ""]
        // (No busy line while it writes its answer, as the real one's: only its title still turns.)
        if working, !answered { rows += ["\u{273B} Sketching\u{2026} (9s \u{00B7} esc to interrupt)", ""] }
        if let side {
            var lines = sideLines
            if lines.count > Self.panelLines {
                let above = min(sideAbove, lines.count - Self.panelLines), below = lines.count - above - Self.panelLines
                lines = Array(lines[above..<(above + Self.panelLines)])
                lines.append(" " + (above > 0 && below > 0 ? "\u{2191} \(above) \u{00B7} \u{2193} \(below) more" : above > 0 ? "\u{2191} \(above) more" : "\u{2193} \(below) more"))
            }
            lines += [" " + rule, " \u{276F} " + box, "   " + (side.last?.answer == nil ? "esc to stop" : "esc to go back \u{00B7} ctrl+x c/f/s to copy/fork/send") + " \u{00B7} ctrl+x x to close"]
            rows += ["\u{256D}" + rule + "\u{2715}\u{2500}\u{256E}"] + lines.map { "\u{2502}" + $0 + "  \u{2502}" }
            chat.devCursor = rows.count - 2
            rows.append("\u{2570}" + rule + "\u{2500}\u{2500}\u{256F}")
        } else {
            rows.append(rule)
            rows += box.components(separatedBy: "\n").enumerated().map { ($0.offset == 0 ? "\u{276F} " : "  ") + $0.element }
            chat.devCursor = rows.count - 1
            rows += [rule, "  \u{23F5}\u{23F5} auto mode on (shift+tab to cycle)"]
        }
        chat.devRows = rows
        chat.devStatus = working ? .working : .done
    }
}

/// The window test's "chat stop:" steps: stopping Claude from its chat, what's queued sent now or taken back, and side
/// questions, with Claude Code stood in for (PretendClaude).
func chatStopWindowTest(window: TerminalWindow, pane chatPane: @escaping () -> TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    var home: TerminalPane?
    var chat: ChatController { (home ?? chatPane()).chat }
    var claude: PretendClaude!
    let file = NSTemporaryDirectory() + "solanum-chat-stop-\(ProcessInfo.processInfo.processIdentifier).jsonl"
    let checkout = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let picture = checkout.appendingPathComponent("Support").appendingPathComponent("QuantumMoon.png").path
    var before: String?, stoppingShown = false, mark = 0, mark2 = 0, since = Date(), said = ""
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) {
        steps.append(("chat stop: " + name, {
            since = Date()
            claude?.step()
            action()
        }, {
            // Claude Code's turn, and the chat's look at its screen and transcript after it.
            claude?.step()
            if claude != nil { chat.refreshScreen() }
            window.redrawNowForTest()
            if let claude {
                let now = "box \(chat.input.text.debugDescription), its box \(claude.box.debugDescription), waiting \(chat.onTheirWay.waiting.map(\.text)), busy \(chat.busy ?? "-"), escs \(claude.escs), rewinds \(claude.rewinds)"
                    + (chat.side.map { s in ", side \(s.exchanges.map { ($0.question ?? "?") + " = " + $0.answer.prefix(24).debugDescription + ($0.asking ? "\u{2026}" : "") }) \u{2191}\(s.above) \u{2193}\(s.below)" } ?? "")
                if now != said { said = now; print("    " + now) }
            }
            return done()
        }))
    }
    func snapshot(_ name: String) -> Bool { snapshots.map { window.saveSnapshot(to: $0 + "\\" + name + ".png") } ?? true }
    func hit(_ id: String) -> UIRect? { chat.hits.last { $0.id == id }?.rect }
    func click(_ id: String) { if let r = hit(id) { window.click(r) } }
    func press(_ vk: Int32) { _ = window.keyDown(vk, shift: false, ctrl: false, alt: false) }
    /// (At once: `type` posts its characters, which come after an Enter pressed with them.)
    func write(_ text: String) { for unit in text.utf16 { chat.typed(unit) } }
    func send(_ text: String) {
        write(text)
        press(Win.VK_RETURN)
    }
    func emptyBox() {
        chat.pictures = []
        chat.input = ChatInputText()
        chat.updateSuggestions()
    }
    /// What a piece of the conversation says, a run at a time.
    func words(_ id: String) -> [String] {
        (chat.placedPieces.first { $0.id == id }?.ops ?? []).compactMap { op in
            switch op {
            case let .text(t, _, _, _, _, _), let .link(t, _, _, _), let .button(t, _, _, _): return t
            default: return nil
            }
        }
    }
    func has(_ text: String) -> Bool { chat.items.contains { if case .user(let t) = $0.kind { return t == text } else { return false } } }
    let notes = "Write the release notes", tests = "And run the tests\non both platforms", log = "then update the changelog", draft = "mention the new sidebar"

    step("a message Claude's working on", {
        home = chatPane()
        before = chat.devPath
        try? FileManager.default.removeItem(atPath: file)
        (chat.devKeys, chat.pending, chat.lastSent) = ([], [], nil)
        claude = PretendClaude(chat, file: file)
        claude.take("What changed since 3.1?")
        claude.said("Two things: the chat can be stopped for good, and side questions have a card.")
        claude.working = false
        chat.devPath = file
        chat.readNow()
        (chat.fromBottom, chat.scrollTarget) = (0, 0)
        emptyBox()
        claude.step()
        send(notes)
    }, done: { claude.working && has(notes) && chat.busy?.hasPrefix("Sketching") == true && chat.pending.isEmpty && chat.input.isEmpty })

    // MARK: The queue

    step("what's queued has Send now and Edit, once, under the last", {
        chat.input.set(tests)
        press(Win.VK_RETURN)
    }, done: {
        if claude.queue == [tests], chat.lastSent?.text == tests, !chat.returnPending { send(log) }
        guard claude.queue == [tests, log], chat.queued.count == 2, Date().timeIntervalSince(chat.pending.last?.at ?? Date()) > 0.5 else { return false }
        let now = hit("queue.now"), edit = hit("queue.edit")
        return words("waiting.0").last == "Queued" && words("waiting.1").last != "Queued"
            && words("queue") == ["Edit", "\u{00B7}", "Send now", "\u{00B7}", "Queued \u{00B7} sends when Claude finishes"] && (now?.maxX ?? 0) < (edit?.x ?? 0) && snapshot("chat-queue")
    })
    step("the pointer on Edit", { if let r = hit("queue.edit") { window.hover(r) } }, done: { chat.hover == "queue.edit" })
    step("Edit brings them back to the box, over what's being written, and Claude goes on", {
        write(draft)
        window.redrawNowForTest()
        click("queue.edit")
    }, done: {
        chat.input.text == [tests, log, draft].joined(separator: "\n\n") && claude.box.isEmpty && claude.queue.isEmpty && claude.escs == 0 && claude.working
            && chat.onTheirWay.waiting.isEmpty && hit("queue.edit") == nil && chat.queued.isEmpty && Date().timeIntervalSince(since) > 1.2
    })
    step("\u{2191} in an empty box does the same", {
        emptyBox()
        send(log)
    }, done: {
        if claude.queue == [log], chat.queued == [log], chat.input.isEmpty { press(Win.VK_UP) }
        return chat.input.text == log && claude.box.isEmpty && claude.queue.isEmpty && claude.escs == 0 && claude.working && chat.onTheirWay.waiting.isEmpty
    })
    step("and again, though Claude had taken it just before: it's in the conversation, not the box", {
        mark = 0
        press(Win.VK_RETURN)
    }, done: {
        if mark == 0, claude.queue == [log], chat.queued == [log], chat.input.isEmpty {
            mark = 1
            claude.queue = []
            claude.add(["type": "queue-operation", "operation": "dequeue"])
            claude.take(log)
            press(Win.VK_UP)
        }
        return mark == 1 && has(log) && chat.input.isEmpty && claude.escs == 0 && chat.onTheirWay.waiting.isEmpty
    })
    step("Send now: Claude takes it at once", { send("in French too") }, done: {
        if claude.queue == ["in French too"], hit("queue.now") != nil, claude.escs == 0 { click("queue.now") }
        return claude.escs == 1 && claude.working && has("in French too") && chat.onTheirWay.waiting.isEmpty && chat.pending.isEmpty && chat.input.isEmpty
    })

    step("Edit with pictures in both: each keeps its own, numbered apart", {
        chat.addPicture(picture)
        send("like this")
    }, done: {
        if claude.queue == ["[Image #7] like this"], chat.queued.count == 1, chat.input.isEmpty, chat.pictures.isEmpty, hit("queue.edit") != nil {
            chat.addPicture(picture)
            write("not this")
            click("queue.edit")
        }
        return chat.input.text == "[Image #1] like this\n\n[Image #2] not this" && chat.pictures.map(\.n) == [1, 2] && claude.box.isEmpty && claude.queue.isEmpty
            && chat.onTheirWay.waiting.isEmpty && Date().timeIntervalSince(since) > 1.5
    })

    // MARK: Stopping

    step("Esc with messages queued and one being written", {
        emptyBox()
        chat.input.set(tests)
        press(Win.VK_RETURN)
    }, done: {
        if claude.queue == [tests], chat.lastSent?.text == tests, !chat.returnPending { send(log) }
        guard claude.queue == [tests, log], chat.queued.count == 2 else { return false }
        write(draft)
        // (It'll go on after the first Esc with something of its own.)
        claude.stubborn = true
        mark = claude.escs
        stoppingShown = false
        press(Win.VK_ESCAPE)
        return true
    })
    step("says it's stopping, and presses Esc again while Claude goes on", done: {
        if chat.stopping != nil, chat.busy == "Stopping\u{2026}", !stoppingShown { stoppingShown = words("tail").contains("Stopping\u{2026}") && snapshot("chat-stopping") }
        return stoppingShown && chat.stopping == nil && !claude.working && chat.busy == nil && claude.escs == mark + 2
    })
    step("all of it back in the box: what it was on, what was queued, what was being written", done: {
        chat.input.text == ["in French too", tests, log, draft].joined(separator: "\n\n") && claude.box.isEmpty && claude.queue.isEmpty && !claude.working && claude.rewinds == 0
            && chat.editingID != nil && chat.onTheirWay.waiting.isEmpty && Date().timeIntervalSince(since) > 1 && snapshot("chat-stopped")
    })
    step("Esc with nothing to stop goes no further", {
        mark = claude.escs
        press(Win.VK_ESCAPE)
    }, done: { Date().timeIntervalSince(since) > 0.5 && claude.escs == mark && chat.stopping == nil })
    step("a message with a picture, Claude at work on it", {
        emptyBox()
        chat.addPicture(picture)
        send("what's this?")
    }, done: { claude.working && has("[Image #8] what's this?") && chat.input.isEmpty && chat.busy != nil && hit("stop") != nil })
    step("Stop before it's answered: it's back in the box, with its picture", { click("stop") }, done: {
        chat.stopping == nil && !claude.working && chat.input.text == "[Image #1] what's this?" && chat.pictures.map(\.path) == [picture] && claude.box.isEmpty && claude.rewinds == 0
    })
    step("one Claude's answering, with no busy line", {
        emptyBox()
        send("Count to a hundred")
    }, done: {
        if claude.working, !claude.answered, has("Count to a hundred") { claude.said("one, two, three, four") }
        return claude.answered && chat.busy == "Working\u{2026}" && chat.items.last.map { if case .assistant = $0.kind { return true } else { return false } } == true
    })
    step("Esc stops it all the same, what's written stays, and nothing comes back", {
        write(draft)
        mark = claude.escs
        press(Win.VK_ESCAPE)
    }, done: {
        chat.stopping == nil && !claude.working && claude.escs == mark + 1 && chat.input.text == draft && claude.rewinds == 0 && Date().timeIntervalSince(since) > 1.5
    })

    // MARK: Side questions

    step("a side question while Claude works: a card at the end, still answering", {
        emptyBox()
        send(notes)
    }, done: {
        if claude.working, claude.side == nil, chat.input.isEmpty, chat.lastSent?.text == notes, !chat.returnPending {
            mark = claude.escs
            claude.sideAnswer = nil
            send("/btw what does `AgentStop` do?")
        }
        return chat.side?.exchanges == [ChatSide.Exchange(question: "what does `AgentStop` do?", asking: true)] && hit("side.prev") == nil && hit("side.next") == nil && words("side").contains("Answering\u{2026}")
            && chat.opening == nil && chat.question == nil && chat.page == nil && chat.screenMenu == nil && hit("side.close") != nil && chat.pending.isEmpty
    })
    step("its answer", { claude.side?[0].answer = "It says when to press Esc, and when Claude has stopped." }, done: {
        chat.side?.exchanges.first?.answer == "It says when to press Esc, and when Claude has stopped." && hit("side.up") == nil && hit("side.down") == nil && snapshot("chat-btw")
    })
    step("what's typed asks it another, longer than its panel: it's read whole, without a button", {
        claude.sideAnswer = (1...20).map { "- step \($0) of it" }.joined(separator: "\n")
        send("and each step?")
    }, done: {
        chat.side?.exchanges.last?.question == "and each step?" && chat.side?.loading == false && chat.side?.above == 0 && chat.side?.below == 0 && chat.input.isEmpty && chat.pending.isEmpty
            && !has("and each step?") && words("side").contains { $0.contains("20") } && !words("side").contains { $0.contains("more line") || $0 == "Earlier" } && words("side").contains("2 of 2")
            && hit("side.down") == nil && hit("side.up") == nil && hit("side.prev") != nil && hit("side.next") == nil && snapshot("chat-btw-long")
    })
    step("its arrow goes to the question before", { click("side.prev") }, done: {
        chat.sideShown == 0 && words("side").contains("1 of 2") && words("side").contains { $0.hasPrefix("when ") } && hit("side.prev") == nil && hit("side.next") != nil && snapshot("chat-btw-before")
    })
    step("and \u{2192} in the empty box to the one after", { press(0x27) }, done: { chat.sideShown == 1 && words("side").contains("2 of 2") && chat.input.isEmpty })
    step("all of it once the transcript has it", {
        claude.side?[1].answer = (1...20).map { "- step \($0) of it" }.joined(separator: "\n")
        claude.keepSide()
    }, done: {
        chat.side?.exchanges.last?.whole == true && chat.side?.below == 0 && chat.side?.exchanges.count == 2 && words("side").contains { $0.contains("20") } && hit("side.down") == nil
    })
    step("one that can't be read through has arrows, not words", {
        claude.sideStuck = true
        claude.sideAnswer = (1...30).map { "- part \($0) of it" }.joined(separator: "\n")
        send("and in parts?")
    }, done: {
        chat.side?.loading == false && (chat.side?.above ?? 0) > 0 && (chat.side?.below ?? 0) > 0 && hit("side.up") != nil && hit("side.down") != nil
            && !words("side").contains { $0.contains("more line") || $0 == "Earlier" } && snapshot("chat-btw-stuck")
    })
    step("which go through it", {
        claude.sideStuck = false
        mark2 = chat.side?.above ?? 0
        click("side.down")
    }, done: { (chat.side?.above ?? 0) > mark2 || chat.side?.loading == true || chat.side?.above == 0 })
    step("Esc closes it, and Claude goes on", { press(Win.VK_ESCAPE) }, done: {
        chat.side == nil && claude.side == nil && claude.escs == mark && claude.working && chat.stopping == nil && Date().timeIntervalSince(since) > 0.6 && chat.busy != nil
    })
    step("so does Close", {
        claude.sideAnswer = "Yes."
        send("/btw is it on Windows?")
    }, done: {
        if chat.side?.exchanges.first?.answer == "Yes." { click("side.close") }
        return claude.side == nil && chat.side == nil && chat.opening == nil && chat.lastSent?.text.hasPrefix("/btw is it") == true && claude.escs == mark && claude.working
            && Date().timeIntervalSince(since) > 0.8
    })
    step("Stop with one up puts it away and stops Claude", {
        stoppingShown = false
        send("/btw and on the Mac?")
    }, done: {
        if chat.side != nil, !stoppingShown, hit("stop") != nil {
            stoppingShown = true
            click("stop")
        }
        return claude.side == nil && chat.side == nil && chat.stopping == nil && claude.escs == mark + 1 && !claude.working && claude.rewinds == 0
            && chat.input.text == notes && claude.box.isEmpty
    })

    step("(its chat gone)", {
        claude = nil
        emptyBox()
        (chat.devPath, chat.devStatus, chat.devRows, chat.devKeys) = (before, nil, nil, [])
        (chat.side, chat.stopping, chat.pending, chat.lastSent, chat.busy, chat.opening) = (nil, nil, [], nil, nil, nil)
        chat.takenBack = []
        chat.readNow()
        chat.invalidate()
        try? FileManager.default.removeItem(atPath: file)
    }, done: { !has(notes) && chat.side == nil })
    return steps
}
