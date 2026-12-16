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
    var chat: ChatController { chatPane().chat }
    func hit(_ id: String) -> UIRect? { chat.hits.last { $0.id == id }?.rect }
    func placed(_ id: String) -> ChatPlaced? { chat.placedPieces.first { $0.id == id } }
    /// The name chips of an item as laid out.
    func chips(_ id: String) -> [String] {
        (placed(id)?.ops ?? []).compactMap { op in if case let .chip(name, _, _, _) = op { return name } else { return nil } }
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
    var before: String?, project: ProjectInfo?, csv: TerminalPane?

    // MARK: Colored threads

    step("a Lead with three workers", {
        before = chat.devPath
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
        chat.layouts = [:]
        chat.fromBottom = 0
        chat.scrollTarget = 0
    }, done: {
        window.redrawNowForTest()
        return chat.fromBottom == 0
    })
    // (reply and needs-you steps)

    step("(the project and its chat gone)", {
        if let p = project { ProjectBook.remove(p) }
        csv = nil
        chat.devPath = before
        chat.devStatus = nil
        chat.readNow()
        chat.invalidate()
        try? FileManager.default.removeItem(atPath: file)
    }, done: { csv == nil && !chat.items.contains { $0.id == "w-a13.0" } })
    return steps
}
