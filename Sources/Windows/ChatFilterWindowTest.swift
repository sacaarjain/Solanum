import Foundation

/// The window test's "chat filter:" steps (WindowSelfTest runs them after "chat workers:"): the same Lead's chat filtered to one
/// worker from its header, a name or its card, and back where it was; what's sent to it; questions that stay in "Needs you"
/// until they're settled; a quote's Copy button; Ctrl+R; and a compacted conversation.
func chatFilterWindowTest(window: TerminalWindow, pane chatPane: @escaping () -> TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) {
        steps.append(("chat filter: " + name, action, {
            window.redrawNowForTest()
            return done()
        }))
    }
    func snapshot(_ name: String) -> Bool { snapshots.map { window.saveSnapshot(to: $0 + "\\" + name + ".png") } ?? true }
    /// The Lead's tab, the one showing when these start.
    var home: TerminalPane?
    var chat: ChatController { (home ?? chatPane()).chat }
    func hit(_ id: String) -> UIRect? { chat.hits.last { $0.id == id }?.rect }
    func header(_ id: String) -> UIRect? { chat.headerHits.last { $0.id == id }?.rect }
    func click(_ r: UIRect?) { if let r { window.click(r) } }
    func press(_ vk: Int32, ctrl: Bool = false) { _ = window.keyDown(vk, shift: false, ctrl: ctrl, alt: false) }
    /// (At once: `type` posts its characters, which come after an Enter pressed with them.)
    func write(_ text: String) { for unit in text.utf16 { chat.typed(unit) } }
    func placed(_ id: String) -> ChatPlaced? { chat.placedPieces.first { $0.id == id } }
    func shown() -> [String] { chat.placedPieces.map(\.id).filter { $0.hasPrefix("w-") || $0.hasPrefix("f-") || $0.hasPrefix("others.") } }
    /// The words an item's drawn with, its names' chips among them.
    func words(_ id: String) -> String {
        (placed(id)?.ops ?? []).compactMap { op -> String? in
            switch op {
            case let .text(t, _, _, _, _, _), let .mono(t, _, _, _, _, _), let .link(t, _, _, _), let .button(t, _, _, _): return t
            case let .chip(name, _, _, _, _): return "<" + name + "> "
            default: return nil
            }
        }.joined()
    }
    /// Where a message is in the view, as last drawn.
    func top(_ id: String) -> Float? { placed(id).map { chat.contentOrigin.y + $0.y - chat.conversationRect.y } }
    func scroll(to up: Float) {
        chat.fromBottom = up
        chat.scrollTarget = up
        chat.invalidate()
        window.redrawNowForTest()
    }
    var said = ""
    func tell(_ s: String) -> Bool {
        if s != said { said = s; print("    " + s) }
        return true
    }
    let checkout = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = checkout.appendingPathComponent("scripts").appendingPathComponent("parity").appendingPathComponent("chat-workers.jsonl").path
    let file = NSTemporaryDirectory() + "solanum-chat-filter-\(ProcessInfo.processInfo.processIdentifier).jsonl"
    let kept = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("solanum-chat-filter-\(ProcessInfo.processInfo.processIdentifier)")
    var before: String?, project: ProjectInfo?, led: [ProjectInfo] = [], mark: Float = 0, place: (id: String, top: Float)?, folder: URL?, parts: [Float] = []
    func add(_ lines: [[String: Any]]) {
        guard let h = FileHandle(forWritingAtPath: file) else { return }
        h.seekToEndOfFile()
        for l in lines { if let data = try? JSONSerialization.data(withJSONObject: l) { h.write(data + Data("\n".utf8)) } }
        h.closeFile()
        chat.readNow()
        chat.invalidate()
    }
    func yours(_ id: String, _ text: String) -> [String: Any] { ["type": "user", "uuid": id, "message": ["content": text]] }
    func says(_ id: String, _ text: String) -> [String: Any] { ["type": "assistant", "uuid": id, "message": ["model": "claude-opus-5-5", "content": [["type": "text", "text": text]]]] }
    func settles(_ id: String, _ input: [String: Any]) -> [[String: Any]] {
        [["type": "assistant", "uuid": id, "message": ["content": [["type": "tool_use", "id": "c-" + id, "name": "mcp__solanum__settle_questions", "input": input]]]],
         ["type": "user", "uuid": id + "r", "message": ["content": [["type": "tool_result", "tool_use_id": "c-" + id, "content": "Checked off."]]]]]
    }

    // MARK: Going in and out

    step("a Lead's workers in its chat's header, Everyone picked", {
        home = chatPane()
        before = chat.devPath
        led = ProjectBook.projects.filter { $0.lead === home }
        led.forEach(ProjectBook.remove)
        try? FileManager.default.removeItem(atPath: file)
        try? FileManager.default.copyItem(atPath: source, toPath: file)
        let p = ProjectInfo(lead: chatPane(), name: "chat-filter", folder: NSTemporaryDirectory(), group: nil, ownsGroup: false)
        p.workers = ["fix-login", "csv-export", "bump-deps"].map { WorkerInfo(name: $0, task: "Its part.") }
        project = p
        ProjectBook.add(p)
        let rule = String(repeating: "\u{2500}", count: 40)
        (chat.devRows, chat.devCursor, chat.devKeys) = (["\u{25CF} Done.", "", rule, "\u{276F} ", rule], 3, [])
        (chat.devPath, chat.devStatus) = (file, .done)
        chat.readNow()
        scroll(to: 0)
    }, done: {
        tell("header \(chat.headerHits.map(\.id)), waits \(chat.needs.waits.sorted())") && header("filter.everyone") != nil && header("worker.fix-login") != nil && header("worker.csv-export") != nil
            && chat.needs.waits == ["fix-login", "csv-export"] && chat.focus == nil && chat.needs.own == nil && snapshot("chat-filter")
    })
    step("a click on one shows only what's about it, with a line for the rest", { click(header("worker.fix-login")) }, done: {
        tell("shown \(shown())") && chat.focus == "fix-login" && shown().contains("w-u3") && shown().contains("w-a13.0") && !shown().contains("w-u6") && !shown().contains("w-a15.0")
            && shown().contains("others.w-u6") && words("others.w-u6") == "4 messages about others" && words("w-a13.0").hasSuffix("2 more lines about others")
            && !words("w-a13.0").contains("Dates are ISO") && words("w-a13.0").contains("OK") && snapshot("chat-filter-one")
    })
    step("its questions first in Needs you, the others' counted", done: {
        chat.needs.own == 2 && chat.needs.asks.map(\.worker) == ["fix-login", "fix-login", "csv-export"]
    })
    step("the line in a message opens the rest of it there", { click(hit("others.w-a13.0")) }, done: { words("w-a13.0").contains("Dates are ISO") && !shown().contains("others.w-a13.0") && chat.focus == "fix-login" })
    step("and the one for others' messages, those", { click(hit("others.w-u6")) }, done: { shown().contains("w-u6") && shown().contains("w-a8.0") && !shown().contains("others.w-u6") })
    step("a click on it again, and everyone's back at the end", { click(header("worker.fix-login")) }, done: { chat.focus == nil && shown().contains("w-a15.0") && !shown().contains { $0.hasPrefix("others.") } && chat.fromBottom == 0 })
    step("from further up, what's in view stays where it is", {
        scroll(to: 260 * chat.scale)
        mark = chat.fromBottom
        place = ["w-a5.0", "w-u3", "w-a13.0"].compactMap { id in top(id).flatMap { t in t > 0 && t < chat.conversationRect.height ? (id, t) : nil } }.first
        click(header("worker.fix-login"))
    }, done: {
        guard let p = place, let now = top(p.id) else { return false }
        let most = ChatText.maxScroll(content: chat.lastContent, view: chat.lastView)
        return tell("\(p.id) from \(Int(p.top)) to \(Int(now)), scrolled \(Int(chat.fromBottom)) of \(Int(most))") && chat.focus == "fix-login"
            && (abs(now - p.top) < 2 || chat.fromBottom <= 0 || chat.fromBottom >= most - 1)
    })
    step("and with nothing scrolled, back is exactly where it was", { click(header("filter.everyone")) }, done: { chat.focus == nil && abs(chat.fromBottom - mark) < 1 })
    step("a click on a name in the conversation goes to that one", {
        scroll(to: 0)
        click(hit("focus.csv-export"))
    }, done: { chat.focus == "csv-export" && shown().contains("w-u6") && !shown().contains("w-u3") })
    step("from one to another, by its name in a message about both", { click(hit("focus.fix-login")) }, done: { chat.focus == "fix-login" && shown().contains("w-u3") && !shown().contains("w-u6") })
    step("a drag from a name picks text instead", {
        click(header("filter.everyone"))
        window.redrawNowForTest()
        if let r = hit("focus.fix-login") { window.drag(fromX: r.x + 2, y: r.y + r.height / 2, toX: r.x + r.width + 60 * chat.scale, y: r.y + r.height / 2) }
    }, done: { chat.focus == nil && chat.hasConversationSelection })
    step("a report's card has its buttons and Filter to it, on more lines where there's no room", {
        chat.clearConversationSelection()
        scroll(to: .greatestFiniteMagnitude)
    }, done: {
        tell("card: \(words("w-u3").suffix(80))") && words("w-u3").contains("Open worker") && hit("filter.fix-login") != nil && hit("thread.fix-login") != nil && snapshot("chat-filter-card")
    })
    step("which says Show everyone once it's the one shown", { click(hit("filter.fix-login")) }, done: { chat.focus == "fix-login" && words("w-u3").contains("Show everyone") })
    step("a question of another's, gone to from Needs you, brings everyone's", {
        chat.needs.open = true
        chat.invalidate()
        window.redrawNowForTest()
        if let r = hit("need.2") { window.click(UIRect(x: r.x, y: r.y, width: r.width / 2, height: r.height)) }
    }, done: { chat.focus == nil && (top("w-a13.0") ?? -1) > -chat.lastView })

    // MARK: The box

    step("the box is to it, by its pill", {
        chat.needs.open = false
        scroll(to: 0)
        click(header("worker.fix-login"))
        window.redrawNowForTest()
        write("yes show one")
    }, done: { !chat.filter.sliding && chat.pillWorker == "fix-login" && hit("pill.close") != nil && chat.input.text == "yes show one" && snapshot("chat-filter-box") })
    step("sent with its name in front, shown as its pill", {
        chat.devKeys = []
        press(Win.VK_RETURN)
    }, done: { tell("sent \(chat.devKeys), \(words("sending.0"))") && chat.devKeys.first == "fix-login: yes show one" && words("sending.0") == "<fix-login> yes show one" && chat.input.isEmpty })
    step("and it stays, with what's said to it, whoever that's about", {
        add([yours("f-u1", "fix-login: yes show one"), says("f-a2", "The weather's fine.")])
    }, done: { shown().suffix(2) == ["f-u1", "f-a2.0"] && words("f-u1") == "<fix-login> yes show one" && chat.focus == "fix-login" && chat.needs.own == 2 })
    step("\u{2715} sends the next without it, and a command never has it", {
        click(hit("pill.close"))
        write("thanks")
        chat.devKeys = []
        press(Win.VK_RETURN)
        chat.pending = []
    }, done: {
        if chat.devKeys.first == "thanks", chat.pillWorker == "fix-login", !chat.returnPending { write("/compact"); press(Win.VK_ESCAPE); press(Win.VK_RETURN) }
        return chat.devKeys.first == "thanks" && chat.devKeys.contains("/compact") && chat.input.isEmpty
    })
    step("another session: everyone again", {
        chat.opening = nil
        chat.menuCommand = nil
        try? FileManager.default.copyItem(atPath: file, toPath: file + "2")
        chat.devPath = file + "2"
        chat.readNow()
    }, done: { chat.focus == nil && chat.pillWorker == nil })
    step("so does one that leaves the chat's workers", {
        chat.devPath = file
        chat.readNow()
        project?.workers.append(WorkerInfo(name: "docs-site", task: "x"))
        chat.readWorkers()
    }, done: {
        if chat.focus == nil, chat.workers.colors["docs-site"] != nil, project?.workers.count == 4 {
            chat.focus(on: "docs-site")
            project?.workers.removeLast()
            project?.colors["docs-site"] = nil
            chat.readWorkers()
        }
        return project?.workers.count == 3 && chat.workers.colors["docs-site"] == nil && chat.focus == nil
    })

    // MARK: Many workers

    step("more workers than fit: the row scrolls, faded at its edges, the one asking out of view as a dot", {
        project?.workers += ["emails", "receipts", "stock-sync", "docs", "fast-search", "import-tool", "print-labels", "tax-rates"].map { WorkerInfo(name: $0, task: "More.") }
        chat.readWorkers()
        chat.invalidate()
        window.redrawNowForTest()
        if let r = chat.filter.rect { _ = chat.wheelFilter(notches: -1000, x: r.x + 4, y: r.midY) }
    }, done: {
        tell("row \(Int(chat.filter.rect?.width ?? 0)) of \(Int(chat.filter.row.width)), at \(Int(chat.filter.scroll)), hits \(chat.headerHits.map(\.id))") && chat.filter.scroll > 50 && header("worker.tax-rates") != nil
            && header("worker.fix-login") == nil && header("filter.left") != nil && snapshot("chat-filter-many")
    })
    step("a click on the dot slides it into view", { click(header("filter.left")) }, done: { !chat.filter.sliding && chat.filter.slide == nil && header("worker.csv-export") != nil && chat.focus == nil })
    step("going to one brings its pill into view", { chat.focus(on: "tax-rates") }, done: {
        !chat.filter.sliding && chat.focus == "tax-rates" && (header("worker.tax-rates")?.width ?? 0) >= Float(chat.filter.row.pills.last?.width ?? 0) * chat.scale - 2
    })
    step("(only the three again, and everyone)", {
        chat.focus(on: nil)
        project?.workers.removeAll { !["fix-login", "csv-export", "bump-deps"].contains($0.name) }
        for n in project?.colors.keys.map({ $0 }) ?? [] where !["fix-login", "csv-export", "bump-deps"].contains(n) { project?.colors[n] = nil }
        chat.readWorkers()
    }, done: { chat.workers.colors.count == 3 && chat.filter.row.pills.count == 3 })

    // MARK: Needs you

    step("questions stay when you say something else", {
        chat.dismissed = []
        add([yours("f-u3", "what's the weather?"), says("f-a4", "Fine.\n\nShall I push it?")])
        scroll(to: 0)
    }, done: {
        tell("waiting \(chat.needs.lines)") && chat.needs.lines == ["Shall I push it?", "Should an empty name show an error, or just do nothing?", "Do you want a setting for the user's own format?", "It also found an old sign-in screen nobody opens. OK to delete it?"]
    })
    step("it slides open, frames asked for only while it does", {
        parts = []
        chat.needs.open = false
        chat.invalidate()
        window.redrawNowForTest()
        click(hit("need.toggle"))
    }, done: {
        parts.append(chat.needs.rect?.height ?? 0)
        guard chat.needs.slide == nil, chat.needs.open, let h = chat.needs.rect?.height else { return false }
        return tell("heights \(parts.map { Int($0) }) to \(Int(h))") && h > 4.5 * ChatNeeds.headH * chat.scale && hit("need.clear") != nil && chat.fromBottom == 0 && snapshot("chat-needs-slid")
    })
    step("one Claude checks off goes", { add(settles("f-t5", ["questions": ["delete the old sign-in screen"]])) }, done: { chat.needs.asks.count == 3 && !chat.needs.lines.contains { $0.contains("delete") } })
    step("the tool says what's left", {
        said = ""
        Projects.call("settle_questions", ["questions": ["push it"]], for: home ?? chatPane()) { text, _ in said = text }
    }, done: { said.hasPrefix("Checked off 1 question.") && said.contains("Still open for the user:") && said.contains("Do you want a setting") })
    step("Clear all takes off Claude's own, kept by conversation", {
        folder = ChatController.questionsFolder
        ChatController.questionsFolder = kept
        click(hit("need.clear"))
    }, done: {
        let back = FileManager.default.fileExists(atPath: ChatQuestions.Closed.file(in: kept).path) ? ChatQuestions.Closed.read(in: kept) : nil
        return chat.needs.asks.isEmpty && chat.needs.rect == nil && !chat.needs.open && back?.chats["dev"]?.count == 3
    })

    // MARK: Quotes, tables, Ctrl+R

    let draft = "Here's a note you can send:\n\n> Hi all,\n>\n> The **login** fix is in:\n>\n> - names are trimmed\n> - an empty one is `rejected`\n>\n> Thanks\n\nOr in one line:\n\n> The login fix is in,\n> see [the branch](https://x.com/b).\n\n| Part | State |\n|---|---|\n| `signIn` | **done** |\n| export, as fix-login asked | [open](https://x.com/o) |\n| deps | done |"
    step("a quote is one block, and what's in it is drawn as such", {
        add([yours("f-u6", "draft a note"), says("f-a7", draft)])
        scroll(to: 0)
    }, done: {
        let bars = (placed("f-a7.0")?.ops ?? []).filter { if case let .fill(r, _, _, _, _, _) = $0 { return abs(r.width - 3 * chat.scale) < 0.1 && r.height > 30 * chat.scale } else { return false } }
        return tell("bars \(bars.count), copies \(chat.copies.map(\.label)), words \(words("f-a7.0").count)") && bars.count == 2 && words("f-a7.0").contains("\u{2022}") && !words("f-a7.0").contains("**")
            && (placed("f-a7.0")?.threads ?? []).allSatisfy { $0.worker == nil } && chat.copies.filter { $0.what.kind == .quote }.count == 2 && chat.copies.filter { $0.what.kind == .table }.count == 1
    })
    step("the pointer on it shows Copy", {
        // (Its message from the top, in a window too short for all of it.)
        if let p = placed("f-a7.0") { scroll(to: max(0, chat.lastContent - chat.lastView - p.y + 30 * chat.scale)) }
        if let c = chat.copies.first(where: { $0.what.kind == .quote }) { window.hover(UIRect(x: c.rect.x + 40 * chat.scale, y: c.rect.y, width: 60, height: c.rect.height)) }
    }, done: { chat.hits.contains { $0.id.hasPrefix("copy.") } && snapshot("chat-quote") })
    step("which copies it as it reads, and formatted for what takes that", { click(chat.hits.last { $0.id.hasPrefix("copy.") }?.rect) }, done: {
        let t = home?.clipboardText() ?? "", html = chat.copies.first { $0.what.kind == .quote }?.what.markdown.map(MarkdownHTML.render) ?? ""
        return tell("copied \(t.debugDescription)") && t == "Hi all,\n\nThe login fix is in:\n\n- names are trimmed\n- an empty one is rejected\n\nThanks" && html.contains("<strong>login</strong>") && html.contains("<li>") && chat.copied != nil
    })
    step("Ctrl+R with text picked replies to it", {
        chat.input = ChatInputText()
        if let p = placed("f-a7.0") {
            let y = chat.contentOrigin.y + p.y + 10 * chat.scale, x = chat.contentOrigin.x + 28 * chat.scale
            window.drag(fromX: x, y: y, toX: x + 90 * chat.scale, y: y)
        }
        window.redrawNowForTest()
        press(0x52, ctrl: true)
    }, done: { chat.input.text.hasPrefix("> ") && chat.input.text.hasSuffix("\n") && !chat.hasConversationSelection })
    step("and with nothing picked does nothing", {
        chat.input = ChatInputText()
        press(0x52, ctrl: true)
    }, done: { chat.input.isEmpty && chat.focus == nil })

    // MARK: Compacted

    step("/compact, then its card, and the reply before it once", {
        add([["type": "system", "subtype": "compact_boundary", "uuid": "f-cb", "compactMetadata": ["trigger": "manual"]],
             ["type": "user", "uuid": "f-cs", "isCompactSummary": true, "message": ["content": "Summary:\n1. Primary Request: fix the login."]],
             says("f-a7", draft),
             yours("f-c0", "<command-name>/compact</command-name>\n<command-args></command-args>"),
             yours("f-u8", "go on")])
        scroll(to: 0)
    }, done: { tell("\(shown().suffix(5))") && shown().suffix(4) == ["f-a7.0", "f-c0", "f-cb", "f-u8"] && words("f-cb").contains("Show summary") && snapshot("chat-compacted") })

    step("(the project and its chat gone)", {
        ChatController.questionsFolder = folder
        if let p = project { ProjectBook.remove(p) }
        led.forEach(ProjectBook.add)
        (chat.devStatus, chat.devRows, chat.devPath) = (nil, nil, before)
        chat.pending = []
        chat.dismissed = []
        chat.input = ChatInputText()
        chat.readNow()
        chat.invalidate()
        for f in [file, file + "2", kept.path] { try? FileManager.default.removeItem(atPath: f) }
    }, done: { !chat.items.contains { $0.id == "w-a13.0" } && chat.focus == nil })
    return steps
}
