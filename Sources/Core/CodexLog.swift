import Foundation

// Codex's conversations, for the chat view: what Codex writes of one as it goes (~/.codex/sessions/<y>/<m>/<d>/
// rollout-<when>-<id>.jsonl, a record a line: {"type", "payload", …}), read into what ChatLog keeps. Two records tell of
// most things: what went to the model or came from it ("response_item": a call the moment it's made, with only the model's
// own words for it), and what Codex made of it ("event_msg" › "item_completed": the command as it ran, with its output;
// the files changed, with their diffs). A call shows from the first, and is filled in by the second.
// Foundation only: Windows reads it too.

struct CodexReader {
    enum Event: Equatable {
        case user(id: String, text: String, pictures: [Picture])
        case assistant(id: String, text: String)
        /// A call just made.
        case call(ChatTool)
        /// A call that's done, as it turned out: in place of `replacing` (the call as first shown), or as one of its own.
        case done(ChatTool, replacing: String)
        /// What came back of a call Codex said no more of.
        case result(id: String, text: String, failed: Bool)
        case interrupted(id: String)
        case compacted(id: String)
        /// The latest turns taken back (Esc Esc, to an earlier message).
        case rewound(turns: Int)
        case model(String)
        case usage(ChatLog.Usage)
    }

    enum Picture: Equatable {
        case file(String)
        case data(Data)
    }

    /// Whether a transcript's record is one of Codex's.
    static func isRecord(_ r: [String: Any]) -> Bool { r["payload"] is [String: Any] && r["type"] is String }

    /// The folder it works in, which paths are shown from.
    private var cwd = ""
    /// Older Codexes (before "paginated" history) write your messages and its own as events of their own, and no items.
    private var itemized = true
    private var count = 0
    /// Calls shown as made that nothing's come of yet, and the script among them whose calls show in its place.
    private var open = Set<String>()
    private var script: String?

    mutating func read(_ r: [String: Any], codeOnly: Bool = false) -> [Event] {
        guard let p = r["payload"] as? [String: Any] else { return [] }
        count += 1
        let kind = p["type"] as? String
        switch r["type"] as? String {
        case "session_meta":
            cwd = p["cwd"] as? String ?? cwd
            itemized = (p["history_mode"] as? String).map { $0 != "legacy" } ?? false
            return []
        case "turn_context":
            if let c = p["cwd"] as? String { cwd = c }
            return (p["model"] as? String).map { [.model($0)] } ?? []
        case "compacted":
            return itemized ? [] : [.compacted(id: "codex.\(count)")]
        case "response_item":
            return response(kind, p)
        case "event_msg":
            switch kind {
            case "item_completed":
                itemized = true
                guard let i = p["item"] as? [String: Any] else { return [] }
                if codeOnly {
                    switch i["type"] as? String {
                    case "UserMessage":
                        let text = (i["content"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                        return [.user(id: "", text: text.joined(separator: "\n"), pictures: [])]
                    case "AgentMessage", "Plan": break
                    default: return []
                    }
                }
                return item(i)
            case "token_count": return Self.usage(p).map { [.usage($0)] } ?? []
            case "turn_aborted": return p["reason"] as? String == "interrupted" ? [.interrupted(id: "codex.\(count)")] : []
            case "thread_rolled_back": return (p["num_turns"] as? Int).map { [.rewound(turns: $0)] } ?? []
            case "user_message" where !itemized:
                if codeOnly { return [.user(id: "", text: p["message"] as? String ?? "", pictures: [])] }
                let pictures = (p["local_images"] as? [String] ?? []).map(Picture.file) + (p["images"] as? [String] ?? []).compactMap(Self.picture)
                return [.user(id: "codex.\(count)", text: p["message"] as? String ?? "", pictures: pictures)]
            case "agent_message" where !itemized:
                return (p["message"] as? String).map { [.assistant(id: "codex.\(count)", text: $0)] } ?? []
            default: return []
            }
        default: return []
        }
    }

    // MARK: Calls as they're made

    private mutating func response(_ kind: String?, _ p: [String: Any]) -> [Event] {
        guard let id = p["call_id"] as? String else { return [] }
        switch kind {
        case "function_call", "custom_tool_call", "local_shell_call":
            let name = p["name"] as? String ?? "shell"
            let text = p["input"] as? String ?? p["arguments"] as? String ?? ""
            let args = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? p["action"] as? [String: Any] ?? [:]
            guard let tool = made(name, space: p["namespace"] as? String, text, args, id: id) else { return [] }
            open.insert(id)
            if kind == "custom_tool_call", name == "exec" { script = id }
            return [.call(tool)]
        case "function_call_output", "custom_tool_call_output", "local_shell_call_output":
            defer { open.remove(id); if script == id { script = nil } }
            guard open.contains(id) else { return [] }
            let text = Self.text(p["output"])
            return [.result(id: id, text: Self.withoutPreamble(text), failed: Self.failed(text))]
        default: return []
        }
    }

    /// A call from the model's own words for it, until Codex says what it did.
    private func made(_ name: String, space: String?, _ text: String, _ args: [String: Any], id: String) -> ChatTool? {
        if let space, space.hasPrefix("mcp__") { return tool(space + "__" + name, args, id: id) }
        switch name {
        case "exec_command", "shell_command", "shell", "local_shell":
            return tool("Bash", ["command": Self.command(args["cmd"] ?? args["command"])], id: id)
        case "exec":
            // A script of its own, which calls the rest: the command in it, when there's one to see.
            return tool("Bash", ["command": Self.commandIn(script: text) ?? "a script"], id: id)
        case "apply_patch":
            let files = Self.files(inPatch: args["input"] as? String ?? args["patch"] as? String ?? text)
            var t = tool("Edit", ["file_path": files.first.map(short) ?? "files"], id: id)
            if files.count > 1 { t = ChatTool(id: id, name: "Edit", summary: "Edit \(files.count) files") }
            return t
        case "update_plan", "create_goal", "update_goal": return tool("TodoWrite", args, id: id)
        case "web_search": return tool("WebSearch", args, id: id)
        case "view_image": return tool("Read", ["file_path": (args["path"] as? String).map(short) ?? "a picture"], id: id)
        // Looking in on a command that's still going, or waiting, isn't something it did; nor is asking you (its question shows).
        case "write_stdin" where (args["chars"] as? String ?? "").isEmpty: return nil
        case "write_stdin": return ChatTool(id: id, name: "BashOutput", summary: "Typed into a running command")
        case "wait", "sleep", "get_goal", "tool_search", "request_user_input": return nil
        case "spawn_agent": return tool("Agent", ["description": args["task_name"] as? String ?? args["message"] as? String ?? ""], id: id)
        default: return tool(name, args, id: id)
        }
    }

    // MARK: What became of them

    private mutating func item(_ i: [String: Any]) -> [Event] {
        let id = i["id"] as? String ?? "codex.\(count)"
        switch i["type"] as? String {
        case "UserMessage":
            var text: [String] = [], pictures: [Picture] = []
            for c in i["content"] as? [[String: Any]] ?? [] {
                switch c["type"] as? String {
                case "text": if let t = c["text"] as? String { text.append(t) }
                case "local_image": if let p = c["path"] as? String { pictures.append(.file(p)) }
                case "image": if let u = c["image_url"] as? String ?? c["url"] as? String, let p = Self.picture(u) { pictures.append(p) }
                default: continue
                }
            }
            return [.user(id: id, text: text.joined(separator: "\n"), pictures: pictures)]
        case "AgentMessage":
            let t = (i["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined()
            return [.assistant(id: id, text: t)]
        case "Plan":
            return (i["text"] as? String).map { [.assistant(id: id, text: $0)] } ?? []
        case "CommandExecution":
            var t = ran(i, id: id)
            t.failed = ["failed", "declined"].contains(i["status"] as? String)
            t.result = i["status"] as? String == "declined" ? "You said no." : i["aggregated_output"] as? String ?? ""
            return finish([t], id: id)
        case "FileChange":
            let changes = (i["changes"] as? [String: [String: Any]] ?? [:]).sorted { $0.key < $1.key }
            let failed = ["failed", "declined"].contains(i["status"] as? String)
            let calls = changes.enumerated().map { n, c -> ChatTool in
                var t = changed(c.key, c.value, id: n == 0 ? id : id + "#\(n)")
                t.failed = failed
                if i["status"] as? String == "declined" { t.result = "You said no." }
                else if failed, let e = i["stderr"] as? String, !e.isEmpty { t.result = e }
                return t
            }
            return finish(calls, id: id)
        case "McpToolCall":
            var t = tool("mcp__\(i["server"] as? String ?? "")__\(i["tool"] as? String ?? "tool")", i["arguments"] as? [String: Any] ?? [:], id: id)
            let result = i["result"] as? [String: Any]
            let error = (i["error"] as? [String: Any])?["message"] as? String ?? i["error"] as? String
            t.failed = i["status"] as? String == "failed" || error != nil || result?["isError"] as? Bool == true || result?["is_error"] as? Bool == true
            t.result = error ?? Self.text(result?["content"])
            return finish([t], id: id)
        case "WebSearch", "Extension":
            guard i["type"] as? String == "WebSearch" || i["kind"] as? String == "web.search" else { return [] }
            let action = i["action"] as? [String: Any]
            var t: ChatTool
            if let url = action?["url"] as? String { t = tool("WebFetch", ["url": url], id: id) }
            else { t = tool("WebSearch", ["query": (action?["queries"] as? [String])?.first ?? i["query"] as? String ?? ""], id: id) }
            t.result = (i["results"] as? [[String: Any]] ?? []).compactMap { r in
                (r["title"] as? String).map { $0 + ((r["url"] as? String).map { "\n" + $0 } ?? "") }
            }.joined(separator: "\n\n")
            return finish([t], id: id)
        case "ImageView":
            var t = tool("Read", ["file_path": (i["path"] as? String).map(short) ?? "a picture"], id: id)
            t.result = ""
            return finish([t], id: id)
        case "ContextCompaction":
            return [.compacted(id: id)]
        default:
            return []
        }
    }

    /// Calls that are done: in place of the one shown as it was made, by the same id, or the script that made them.
    private mutating func finish(_ calls: [ChatTool], id: String) -> [Event] {
        guard let first = calls.first else { return [] }
        var replacing = id
        if !open.contains(id), let s = script, open.contains(s) { replacing = s }
        open.remove(replacing)
        return [.done(first, replacing: replacing)] + calls.dropFirst().map { .done($0, replacing: $0.id) }
    }

    /// A command as it ran: reading or searching files when that's all it was, by Codex's own account of it.
    private func ran(_ i: [String: Any], id: String) -> ChatTool {
        let command = Self.command(i["command"])
        let parts = i["parsed_cmd"] as? [[String: Any]] ?? []
        let kinds = Set(parts.compactMap { $0["type"] as? String })
        if kinds == ["read"] {
            var names: [String] = []
            for p in parts { if let n = (p["path"] as? String).map(short) ?? p["name"] as? String, !names.contains(n) { names.append(n) } }
            if !names.isEmpty { return ChatTool(id: id, name: "Read", summary: "Read " + ClaudeTranscript.joined(names)) }
        }
        if !kinds.isEmpty, kinds.isSubset(of: ["search", "list_files"]) {
            // (Looking in a folder is only said when that's all it did.)
            let found = parts.filter { $0["type"] as? String == "search" }
            guard let s = found.first else {
                let path = parts.compactMap { $0["path"] as? String }.first
                return ChatTool(id: id, name: "LS", summary: "Look in " + (path.map(short) ?? "the folder"))
            }
            if let q = s["query"] as? String, !q.isEmpty {
                return ChatTool(id: id, name: "Grep", summary: "Search for " + q + ((s["path"] as? String).map { " in " + short($0) } ?? ""))
            }
        }
        return tool("Bash", ["command": command], id: id)
    }

    /// A file it changed, with the lines added and taken out.
    private func changed(_ path: String, _ c: [String: Any], id: String) -> ChatTool {
        func lines(_ s: String) -> Int { s.isEmpty ? 0 : s.split(separator: "\n", omittingEmptySubsequences: false).count - (s.hasSuffix("\n") ? 1 : 0) }
        let p = short(path)
        var t: ChatTool
        switch c["type"] as? String {
        case "add":
            t = ChatTool(id: id, name: "Write", summary: "Write " + p)
            t.added = lines(c["content"] as? String ?? "")
            t.result = c["content"] as? String ?? ""
        case "delete":
            t = ChatTool(id: id, name: "Edit", summary: "Delete " + p)
            t.removed = lines(c["content"] as? String ?? "")
            t.result = ""
        default:
            let diff = c["unified_diff"] as? String ?? ""
            t = ChatTool(id: id, name: "Edit", summary: "Edit " + p + ((c["move_path"] as? String).map { " → " + short($0) } ?? ""))
            for l in diff.split(separator: "\n") {
                if l.hasPrefix("+") { t.added += 1 } else if l.hasPrefix("-") { t.removed += 1 }
            }
            t.result = diff
        }
        return t
    }

    // MARK: Pieces

    private func tool(_ name: String, _ input: [String: Any], id: String) -> ChatTool {
        var t = ChatTool(id: id, name: name, summary: ClaudeTranscript.toolSummary(name, input))
        t.workers = ChatTool.workers(name, input)
        t.verb = ClaudeTranscript.workerVerb(name, input) ?? ""
        if ClaudeTranscript.solanumTool(name) == ChatQuestions.tool { t.settles = ChatQuestions.settles(input) }
        return t
    }

    /// A path from the folder it works in, when it's in there.
    private func short(_ path: String) -> String {
        var p = path
        if p.hasPrefix("file://") {
            p = String(p.dropFirst(7))
            p = p.removingPercentEncoding ?? p
            // "file:///C:/work" is C:/work.
            if p.hasPrefix("/"), FilePlaces.isWindows(String(p.dropFirst())) { p.removeFirst() }
        }
        guard !cwd.isEmpty, let inside = FilePlaces.inside(p, cwd), !inside.isEmpty else { return p }
        return inside
    }

    /// The command itself, out of the shell it was run through (["/bin/zsh", "-lc", "ls"], or PowerShell with its own
    /// switches before "-Command", → "ls").
    static func command(_ v: Any?) -> String {
        if let s = v as? String { return s }
        guard let a = v as? [String], !a.isEmpty else { return "a command" }
        if a.count >= 3 {
            let flag = a[a.count - 2].lowercased()
            if a.count == 3 && flag.hasPrefix("-") && flag.hasSuffix("c") || flag == "-command" || flag == "/c" { return a[a.count - 1] }
        }
        return a.joined(separator: " ")
    }

    /// The first command a script runs (`tools.exec_command({cmd:"ls", …})`), or that it edits files.
    static func commandIn(script: String) -> String? {
        if let re = try? NSRegularExpression(pattern: #"["']?cmd["']?\s*:\s*("(?:[^"\\]|\\.)*")"#),
           let m = re.firstMatch(in: script, range: NSRange(script.startIndex..., in: script)), let r = Range(m.range(at: 1), in: script) {
            let quoted = String(script[r])
            if let s = (try? JSONSerialization.jsonObject(with: Data("[\(quoted)]".utf8))) as? [String], let c = s.first { return c }
        }
        return nil
    }

    static func files(inPatch patch: String) -> [String] {
        patch.split(separator: "\n").compactMap { l in
            for head in ["*** Update File: ", "*** Add File: ", "*** Delete File: "] where l.hasPrefix(head) { return String(l.dropFirst(head.count)) }
            return nil
        }
    }

    /// Text in any of the shapes it comes in: a string, or a list of parts.
    static func text(_ v: Any?) -> String {
        if let s = v as? String { return s }
        return (v as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    /// A result without what Codex tells the model of it first ("Wall time: …", "Process exited with code 0", "Output:").
    static func withoutPreamble(_ s: String) -> String {
        let head = ["Chunk ID:", "Wall time", "Process exited", "Process running", "Original token count:", "Exit code:", "Script completed", "Script failed", "Total output lines:"]
        var rest = Substring(s)
        while let line = rest.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t == "Output:" || head.contains(where: { t.hasPrefix($0) }) else { break }
            rest = rest.dropFirst(line.count).dropFirst()
            if t == "Output:" { break }
        }
        return String(rest)
    }

    private static func failed(_ s: String) -> Bool {
        let first = s.prefix(300)
        if first.contains("aborted by user") { return true }
        for head in ["Process exited with code ", "Exit code: "] {
            if let r = first.range(of: head) { return !first[r.upperBound...].hasPrefix("0") }
        }
        return first.hasPrefix("Script failed")
    }

    static func picture(_ url: String) -> Picture? {
        guard url.hasPrefix("data:"), let comma = url.firstIndex(of: ","), url[..<comma].hasSuffix(";base64"),
              let d = Data(base64Encoded: String(url[url.index(after: comma)...])) else { return nil }
        return .data(d)
    }

    /// The conversation's room used, and the plan's limits, as Codex keeps count of them.
    static func usage(_ p: [String: Any]) -> ChatLog.Usage? {
        var u = ChatLog.Usage()
        if let info = p["info"] as? [String: Any], let last = info["last_token_usage"] as? [String: Any],
           let used = (last["total_tokens"] as? NSNumber)?.doubleValue, let window = (info["model_context_window"] as? NSNumber)?.doubleValue, window > 12_000 {
            // As Codex reckons it: what its own instructions take isn't counted as used.
            u.context = Int(min(100, max(0, used - 12_000) / (window - 12_000) * 100).rounded())
        }
        if let limits = p["rate_limits"] as? [String: Any], (limits["limit_id"] as? String ?? "codex") == "codex" {
            for key in ["primary", "secondary"] {
                guard let l = limits[key] as? [String: Any], let pct = (l["used_percent"] as? NSNumber)?.doubleValue else { continue }
                let minutes = (l["window_minutes"] as? NSNumber)?.intValue ?? 0
                guard pct.isFinite, minutes > 0 else { continue }
                let used = Int(min(100, max(0, pct)).rounded())
                if minutes <= 24 * 60 { u.fiveHour = used }
                else if minutes <= 8 * 24 * 60 { u.week = used }
                else { u.month = used }
            }
        }
        return u == ChatLog.Usage() ? nil : u
    }
}
