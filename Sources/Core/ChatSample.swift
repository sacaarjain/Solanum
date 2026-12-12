import Foundation

// A small Claude Code transcript (JSON lines, as ~/.claude/projects/<folder>/<session>.jsonl has them), for checking the
// chat view without Claude Code: your prompt, Claude's markdown (a heading, a list, code, a table), tool calls with their
// results, a worker's report, and a plan card waiting for its answer. Windows' window test shows it (the "chat view:" steps), and the Mac's
// headless snapshot shows the same file (`chat-transcript:<path>`), to compare the two.
// Foundation only: Windows reads it too.

enum ChatSample {
    static let lines: [String] = [
        ###"{"type":"user","uuid":"s-u1","message":{"content":"Split the login fix from the docs, and tell me what the table looks like."}}"###,
        ###"{"type":"assistant","uuid":"s-a1","message":{"model":"claude-opus-5-5","content":[{"type":"text","text":"## What I found\n\nThe login bug is in **`auth/session.swift`**: the token's expiry is read *before* it's refreshed. Two pieces:\n\n- Fix the refresh order in `Session.renew()`\n- Rewrite the setup guide in `docs/`\n\n| Piece | Files | Why separate |\n|---|---|---|\n| Login fix | `auth/session.swift`, `auth/token.swift` | Needs the tests run against a live server, which takes a while |\n| Docs | `docs/setup.md` | Independent of the code |\n\n```swift\nfunc renew() async throws {\n    try await refresh()\n    expiry = token.expiry\n}\n```"}]}}"###,
        ###"{"type":"assistant","uuid":"s-a2","message":{"content":[{"type":"tool_use","id":"s-t1","name":"Read","input":{"file_path":"/repo/auth/session.swift"}},{"type":"tool_use","id":"s-t2","name":"Bash","input":{"command":"swift test --filter SessionTests","description":"Run the session tests"}},{"type":"tool_use","id":"s-t3","name":"Edit","input":{"file_path":"/repo/auth/session.swift","old_string":"expiry = token.expiry\ntry await refresh()","new_string":"try await refresh()\nexpiry = token.expiry\nlog(\"renewed\")"}}]}}"###,
        ###"{"type":"user","uuid":"s-r1","message":{"content":[{"type":"tool_result","tool_use_id":"s-t1","content":"1 import Foundation\n2 final class Session {"},{"type":"tool_result","tool_use_id":"s-t2","content":"Test Suite 'SessionTests' passed.\nExecuted 12 tests, with 0 failures"},{"type":"tool_result","tool_use_id":"s-t3","content":"The file was updated."}]}}"###,
        ###"{"type":"user","uuid":"s-u2","message":{"content":"[Solanum] A worker finished:\n\ndocs finished its turn (4 min).\nBranch solanum/docs: 1 commit; 1 file changed, 42 insertions(+), 7 deletions(-).\nIts commits merge cleanly into your main.\nTokens: 38k written\nIts last message:\n> Rewrote docs/setup.md for the new login flow, with the refresh step explained.\n\n(Look with worker_diff before merging.)"}}"###,
        ###"{"type":"assistant","uuid":"s-a3","message":{"content":[{"type":"tool_use","id":"s-p1","name":"mcp__solanum__propose_plan","input":{"summary":"Two independent pieces: the fix and the docs.","workers":[{"name":"login-fix","task":"Fix the refresh order in Session.renew(). Run SessionTests.","why":"needs a live server for its tests","files":["auth/**"]},{"name":"docs","task":"Rewrite docs/setup.md for the new login.","files":["docs/**"]}],"keep":"The changelog entry.","worktrees":true}}]}}"###,
        ###"{"type":"user","uuid":"s-r2","message":{"content":[{"type":"tool_result","tool_use_id":"s-p1","content":"Shown to the user as a card."}]}}"###,
    ]

    /// All of it, as a file holds it.
    static var transcript: String { lines.joined(separator: "\n") + "\n" }
}

extension ChatText {
    /// Core checks for the chat's text rules and its box (CoreSelfTest runs them).
    static func selfTest(_ report: (String, Bool, String) -> Void) {
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { report(name, ok, detail) }
        // One character is 1 wide, so lines are easy to reason about.
        let w = { (s: String) -> Float in Float(s.count) }
        let lines = wrap("one two three\nfour", width: 8, measure: w)
        check("chat view: wrapping at words and newlines", lines == [Line(start: 0, end: 8), Line(start: 8, end: 13), Line(start: 14, end: 18)], "\(lines)")
        let long = wrap("abcdefghij k", width: 4, measure: w)
        check("chat view: a word too long for a line, broken", long.map(\.start) == [0, 4, 8] && long.last?.end == 12, "\(long)")
        check("chat view: an empty box is one line", wrap("", width: 10, measure: w) == [Line(start: 0, end: 0)])
        check("chat view: words keep their spaces", words("a  b c") == ["a  ", "b ", "c"])
        let cols = columnWidths(natural: [50, 400, 300], floors: [40, 80, 60], room: 400)
        check("chat view: a wide table's columns share the room", cols[0] == 50 && cols.reduce(0, +) <= 400 && cols[1] > cols[2] && cols[2] >= 60, "\(cols)")
        check("chat view: a narrow table keeps its widths", columnWidths(natural: [50, 60], floors: [10, 10], room: 400) == [50, 60])
        check("chat view: a short conversation sits at the bottom", top(content: 100, view: 400, fromBottom: 50) == 300
              && top(content: 1000, view: 400, fromBottom: 0) == -600 && top(content: 1000, view: 400, fromBottom: 9999) == 0)
        check("chat view: a list scrolls to its pick", reveal(9, top: 0, rows: 8, count: 20) == 2 && reveal(1, top: 5, rows: 8, count: 20) == 1)

        var box = ChatInputText()
        box.insert("hello")
        box.insert(" ")
        box.insert("world")
        box.insert("\n")
        box.insert("again")
        check("chat view: typing in the box", box.text == "hello world\nagain" && box.caret == 17)
        let boxLines = wrap(box.text, width: 40, measure: w)
        _ = box.moveLine(-1, lines: boxLines)
        check("chat view: ↑ to the line above, as far along", box.caret == 5, "\(box.caret)")
        check("chat view: ↑ on the first line is the chat's", !box.moveLine(-1, lines: boxLines))
        box.moveToLineEdge(end: true, lines: boxLines)
        box.deleteBackward(word: true)
        check("chat view: Ctrl+Backspace takes a word", box.text == "hello \nagain", box.text)
        box.undo()
        check("chat view: undo in the box", box.text == "hello world\nagain", box.text)
        box.selectAll()
        box.insert("x")
        check("chat view: typing over a selection", box.text == "x")

        let turnItems = [ChatItem(id: "u1", kind: .user("one")), ChatItem(id: "a1", kind: .assistant("A")), ChatItem(id: "t1", kind: .tools([])),
                         ChatItem(id: "a2", kind: .assistant("B")), ChatItem(id: "u2", kind: .user("two")), ChatItem(id: "a3", kind: .assistant("C"))]
        let ids = turnIDs(turnItems)
        check("chat view: turns, and what each holds", ids == ["u1", "u2"] && followers(of: "u1", in: turnItems) == 3 && response(after: "u1", in: turnItems) == "A\n\nB"
              && prompt("u2", in: turnItems) == "two" && foldedLabel(1) == "⋯ 1 message hidden")
        check("chat view: Ctrl+↑ and Ctrl+↓ between turns", step(ids, from: nil, by: -1) == "u2" && step(ids, from: "u2", by: -1) == "u1"
              && step(ids, from: "u1", by: -1) == "u1" && step(ids, from: "u2", by: 1) == nil && step(ids, from: nil, by: 1) == nil)

        let log = ChatLog()
        log.feed(Data(ChatSample.transcript.utf8))
        let kinds = log.items.map { item -> String in
            switch item.kind {
            case .user: return "user"
            case .assistant: return "claude"
            case .tools(let c): return "tools\(c.count)"
            case .plan(let p): return "plan\(p.workers.count)"
            case .solanum: return "solanum"
            default: return "other"
            }
        }
        check("chat view: the sample transcript", kinds == ["user", "claude", "tools3", "solanum", "plan2"], "\(kinds)")
        if case .solanum(let t)? = log.items.dropLast().last?.kind {
            let r = ChatCards.report(String(t.dropFirst("[Solanum]".count)))
            check("chat view: the sample's report", r.workers.first?.name == "docs" && r.workers.first?.mergeable == true && r.workers.first?.added == 42, "\(r)")
        }
        if case .plan(let p)? = log.items.last?.kind {
            check("chat view: the plan card's words", planSubtitle(p) == "2 workers, 1 kept here" && why(p.workers[0]) == "needs a live server for its tests"
                  && why(p.workers[1]) == "Rewrite docs/setup.md for the new login.", planSubtitle(p))
        }
    }
}
