import Foundation

// Antigravity's (agy's) conversations, for the chat view. It keeps each one's log as it goes, a step a line
// (~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript_full.jsonl): your message (USER_INPUT, its words in
// <USER_REQUEST>), what the model said and the tools it called (PLANNER_RESPONSE), and each call's result after it, in the
// order they were called (GENERIC). Read into what ChatLog keeps, as Codex's are (CodexReader's events).
// Foundation only: Windows reads it too.

struct AgyReader {
    /// Whether a log's line is one of Antigravity's steps.
    static func isRecord(_ r: [String: Any]) -> Bool { r["step_index"] != nil && r["source"] is String }

    private var count = 0
    /// Calls made that nothing's come back for yet, oldest first.
    private var open: [String] = []

    mutating func read(_ r: [String: Any]) -> [CodexReader.Event] {
        count += 1
        let id = "agy.\(r["step_index"] as? Int ?? count).\(count)"
        let status = r["status"] as? String ?? ""
        switch r["type"] as? String {
        case "USER_INPUT":
            guard r["source"] as? String == "USER_EXPLICIT", let text = Self.request(r["content"] as? String ?? "") else { return [] }
            return [.user(id: id, text: text, pictures: [])]
        case "PLANNER_RESPONSE":
            var out: [CodexReader.Event] = []
            if let m = r["model"] as? String { out.append(.model(m)) }
            if let t = r["content"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append(.assistant(id: id, text: t)) }
            for (n, c) in (r["tool_calls"] as? [[String: Any]] ?? []).enumerated() {
                let callID = id + "#\(n)"
                open.append(callID)
                out.append(.call(Self.tool(c["name"] as? String ?? "tool", c["args"] as? [String: Any] ?? [:], id: callID)))
            }
            return out
        case "GENERIC":
            // A call's result: the oldest still open.
            guard !open.isEmpty else { return status == "CANCELED" ? [.interrupted(id: id)] : [] }
            let call = open.removeFirst()
            let text = Self.result(r["content"] as? String ?? r["error"] as? String ?? "")
            if status == "CANCELED" {
                let rest = open
                open = []
                return [.result(id: call, text: "Stopped.", failed: true)] + rest.map { .result(id: $0, text: "", failed: true) } + [.interrupted(id: id)]
            }
            let failed = status == "ERROR" || (r["exit_code"] as? Int).map { $0 != 0 } == true
            return [.result(id: call, text: status == "ERROR" ? Self.result(r["error"] as? String ?? text) : text, failed: failed)]
        case "CHECKPOINT":
            return [.compacted(id: id)]
        default:
            return []
        }
    }

    /// What you wrote, out of what's sent with it (the time, a setting changed).
    static func request(_ content: String) -> String? {
        guard let a = content.range(of: "<USER_REQUEST>") else {
            let t = content.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty || t.hasPrefix("<") ? nil : t
        }
        let rest = content[a.upperBound...]
        let end = rest.range(of: "</USER_REQUEST>")?.lowerBound ?? rest.endIndex
        let t = rest[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// A result without the times it began and ended, and the line saying how a command ended (its failing shows).
    static func result(_ s: String) -> String {
        var lines = s.components(separatedBy: "\n")
        while let f = lines.first, f.hasPrefix("Created At:") || f.hasPrefix("Completed At:") || f.hasPrefix("Command exited with code") || f.isEmpty || f == "Command output:" {
            lines.removeFirst()
        }
        return lines.joined(separator: "\n").replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// Its tools, as the chat shows Claude Code's.
    private static func tool(_ name: String, _ a: [String: Any], id: String) -> ChatTool {
        func s(_ k: String) -> String? { a[k] as? String }
        func lines(_ t: String?) -> Int { t.map { $0.isEmpty ? 0 : $0.split(separator: "\n", omittingEmptySubsequences: false).count } ?? 0 }
        var t: ChatTool
        switch name {
        case "run_command":
            t = ChatTool(id: id, name: "Bash", summary: ClaudeTranscript.toolSummary("Bash", ["command": s("CommandLine") ?? "", "description": s("toolSummary") ?? s("CommandLine") ?? ""]))
        case "read_file", "view_file": t = ChatTool(id: id, name: "Read", summary: ClaudeTranscript.toolSummary("Read", ["file_path": s("Path") ?? s("AbsolutePath") ?? ""]))
        case "write_file", "write_to_file":
            t = ChatTool(id: id, name: "Write", summary: ClaudeTranscript.toolSummary("Write", ["file_path": s("Path") ?? s("TargetFile") ?? ""]))
            t.added = lines(s("Content") ?? s("CodeContent"))
        case "edit_file", "replace_file_content", "multi_replace_file_content":
            t = ChatTool(id: id, name: "Edit", summary: ClaudeTranscript.toolSummary("Edit", ["file_path": s("Path") ?? s("TargetFile") ?? ""]))
            for e in a["Edits"] as? [[String: Any]] ?? a["ReplacementChunks"] as? [[String: Any]] ?? [] {
                t.added += lines(e["Replacement"] as? String ?? e["ReplacementContent"] as? String)
                t.removed += lines(e["Target"] as? String ?? e["TargetContent"] as? String)
            }
        case "list_dir", "list_directory": t = ChatTool(id: id, name: "LS", summary: "Look in " + (s("Path") ?? s("DirectoryPath") ?? "a folder"))
        case "grep_search", "find_by_name", "codebase_search":
            t = ChatTool(id: id, name: "Grep", summary: "Search for " + (s("Query") ?? s("Pattern") ?? s("SearchPath") ?? "it"))
        case "search_web": t = ChatTool(id: id, name: "WebSearch", summary: ClaudeTranscript.toolSummary("WebSearch", ["query": s("query") ?? s("Query") ?? ""]))
        case "read_url_content", "read_url": t = ChatTool(id: id, name: "WebFetch", summary: ClaudeTranscript.toolSummary("WebFetch", ["url": s("Url") ?? s("url") ?? ""]))
        default:
            // A tool of an MCP server's ("mcp_solanum_open_page"), as Claude Code's are named.
            var n = name
            if n.hasPrefix("mcp_"), let r = n.dropFirst(4).range(of: "_") { n = "mcp__" + n.dropFirst(4)[..<r.lowerBound] + "__" + n.dropFirst(4)[r.upperBound...] }
            t = ChatTool(id: id, name: n, summary: ClaudeTranscript.toolSummary(n, a))
            t.workers = ChatTool.workers(n, a)
            t.verb = ClaudeTranscript.workerVerb(n, a) ?? ""
        }
        return t
    }
}
