import Foundation

// An MCP server for Claude Code: `Solanum --mcp <name>` speaks MCP (JSON-RPC 2.0, one message per line) on stdin and
// stdout. Each system says which servers it has (`MCPServer.run`, in its own folder): the Mac the Sleeper extension's
// and the projects relay, Windows the projects relay. Foundation only: Windows runs it too, from its windowed
// Solanum.exe, whose standard handles are the pipes Claude Code started it with, so stdin is read through FileHandle
// rather than C's stdio.

/// What a server offers: its name and instructions for Claude, its tools, and running one.
protocol MCPTools {
    var mcpServerInfo: [String: Any] { get }
    var mcpInstructions: String { get }
    var mcpDefinitions: [[String: Any]] { get }
    /// Tools whose calls can take long (wait_for): answered on a thread of their own, so the session's other calls go on.
    var mcpLongTools: Set<String> { get }
    func call(_ name: String, _ args: [String: Any]) throws -> Any
}

extension MCPTools {
    var mcpLongTools: Set<String> { [] }
}

enum MCPServer {
    /// Answers messages until stdin closes; the process's exit status.
    static func serve(_ tools: MCPTools) -> Int32 {
        let input = FileHandle.standardInput
        var pending = Data()
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { break }
            pending.append(chunk)
            while let nl = pending.firstIndex(of: 10) {
                let line = Data(pending[pending.startIndex..<nl])
                pending = Data(pending[(nl + 1)...])
                serveLine(line, tools)
            }
        }
        if !pending.isEmpty { serveLine(pending, tools) }
        return 0
    }

    private static func serveLine(_ raw: Data, _ tools: MCPTools) {
        let trimmed = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let data = trimmed.data(using: .utf8), let msg = try? JSONSerialization.jsonObject(with: data) else {
            write(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
            return
        }
        // A batch is answered as one, too.
        if let batch = msg as? [[String: Any]] {
            let replies = batch.compactMap { handle($0, tools) }
            if !replies.isEmpty { writeAny(replies) }
        } else if let m = msg as? [String: Any] {
            if m["method"] as? String == "tools/call", let name = (m["params"] as? [String: Any])?["name"] as? String, tools.mcpLongTools.contains(name) {
                Thread.detachNewThread { if let reply = handle(m, tools) { write(reply) } }
            } else if let reply = handle(m, tools) {
                write(reply)
            }
        }
    }

    static func handle(_ m: [String: Any], _ tools: MCPTools) -> [String: Any]? {
        let id = m["id"]
        guard let method = m["method"] as? String else { return nil }
        // Notifications (no id) get no answer.
        func reply(_ result: [String: Any]) -> [String: Any]? { id == nil ? nil : ["jsonrpc": "2.0", "id": id!, "result": result] }
        func fail(_ code: Int, _ message: String) -> [String: Any]? {
            id == nil ? nil : ["jsonrpc": "2.0", "id": id!, "error": ["code": code, "message": message]]
        }
        let params = m["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String
            let known = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
            return reply([
                "protocolVersion": asked.flatMap { known.contains($0) ? $0 : nil } ?? "2025-06-18",
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": tools.mcpServerInfo,
                "instructions": tools.mcpInstructions,
            ])
        case "ping": return reply([:])
        case "tools/list": return reply(["tools": tools.mcpDefinitions])
        case "tools/call":
            guard let name = params["name"] as? String else { return fail(-32602, "Missing tool name") }
            let args = params["arguments"] as? [String: Any] ?? [:]
            guard tools.mcpDefinitions.contains(where: { $0["name"] as? String == name }) else {
                return fail(-32602, "Unknown tool: \(name)")
            }
            do {
                let out = try tools.call(name, args)
                return reply(["content": [["type": "text", "text": text(out)]], "isError": false])
            } catch {
                return reply(["content": [["type": "text", "text": error.localizedDescription]], "isError": true])
            }
        case "resources/list": return reply(["resources": []])
        case "prompts/list": return reply(["prompts": []])
        default:
            if method.hasPrefix("notifications/") { return nil }
            return fail(-32601, "Method not found: \(method)")
        }
    }

    /// A tool's result as text: JSON (compact, keys sorted so it reads the same each time), or a plain string.
    static func text(_ v: Any) -> String {
        if let s = v as? String { return s }
        guard JSONSerialization.isValidJSONObject(v),
              let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "\(v)" }
        return String(decoding: d, as: UTF8.self)
    }

    private static func write(_ obj: [String: Any]) { writeAny(obj) }

    /// One message at a time on stdout: long calls answer from threads of their own.
    private static let writing = NSLock()

    private static func writeAny(_ obj: Any) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else { return }
        writing.lock()
        FileHandle.standardOutput.write(d + Data("\n".utf8))
        writing.unlock()
    }
}
