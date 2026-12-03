import Foundation

// Projects: Claude Code in a tab (the Lead) hands pieces of a request to workers, other Claude Code sessions Solanum
// starts in tabs beside it, grouped with it as a project. The Lead reaches Solanum through MCP (`Solanum --mcp solanum`,
// a small process Claude Code runs that passes each call to the app over a local socket); this is what both sides share:
// the tools as Claude sees them, the rules for when to split, the brief a worker starts with, and the messages on the
// socket. Foundation only: Windows reads it too.

enum ProjectTools {
    static let serverName = "solanum"

    /// The most workers a project has at once.
    static let maxWorkers = 6

    /// What Claude Code shows the Lead about the server: when to split, and how.
    static let instructions = """
    Solanum is the terminal you're running in. These tools let you hand pieces of the user's request to workers: other \
    Claude Code sessions that Solanum starts in tabs beside yours, grouped with your tab as a project. You stay the one \
    the user talks to; workers are separate, full sessions, not subagents, and can't see this conversation.

    Split only when the request has two or more pieces that are each substantial (minutes of work, several files), \
    independent (none needs another's result, and they don't edit the same files) and checkable on their own (tests, a \
    build, a clear result). Keep the work yourself when it's small, sequential, touches the same files, is exploratory, \
    or needs back-and-forth with the user. Most requests should not be split. Keep any piece that depends on the \
    others, and do it after they finish.

    Before calling start_workers, show the user the plan (each worker's name and task, and what you'll keep) and wait \
    for their OK, unless they've already asked for the work to run in parallel.

    Each task must stand on its own: what to change and where, how to check it, and what not to touch. In a git \
    repository each worker gets its own worktree: a checkout of its own on a branch named solanum/<name>, made from \
    your current commit, so workers can't step on each other's files or yours. Uncommitted changes in your checkout \
    aren't in theirs: commit first if a task needs them. Workers commit their work on their branch; when one is done, \
    look at what it did and merge its branch (git merge solanum/<name>). Outside a repository, or with worktrees: \
    false, workers share your folder, so then give each different files, and say which. Then carry on with your own \
    part. Use project_status to see how they're doing when the user asks or when your part is done; don't poll in a \
    loop.
    """

    static func tool(_ name: String, _ title: String, _ description: String, _ props: [String: Any] = [:], required: [String] = [],
                     readOnly: Bool) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": props]
        if !required.isEmpty { schema["required"] = required }
        return ["name": name, "title": title, "description": description, "inputSchema": schema,
                "annotations": ["readOnlyHint": readOnly, "openWorldHint": false, "title": title]]
    }

    static let definitions: [[String: Any]] = [
        tool("start_workers", "Start workers",
             "Start workers: Claude Code sessions in new tabs beside yours, each on one independent piece of the work. Your tab becomes the project's Lead. Show the user the plan first.",
             ["workers": ["type": "array", "minItems": 1, "maxItems": maxWorkers,
                          "items": ["type": "object", "required": ["name", "task"], "properties": [
                            "name": ["type": "string", "description": "Short, lowercase, words joined by dashes: fix-login, csv-export."],
                            "task": ["type": "string", "description": "The whole task, standing on its own: what to change and where, how to check it, which files are its own and what not to touch."],
                          ]]],
              "worktrees": ["type": "boolean", "description": "Give each worker its own git worktree and branch (the default, in a git repository). false: they work in your folder, on your uncommitted changes, so their files must not overlap."]],
             required: ["workers"], readOnly: false),
        tool("project_status", "Project status",
             "This project's workers: each one's state (working, waiting for an answer, done, ended), how long it's been going, and its branch, folder and commits.",
             readOnly: true),
        tool("list_agents", "Agents in Solanum",
             "Every coding agent running in Solanum, in any tab or window, with its state and folder.",
             readOnly: true),
    ]

    /// A worker's name as given, made usable: lowercase letters, digits and dashes. nil when nothing's left.
    static func cleanName(_ s: String) -> String? {
        var out = ""
        for ch in s.lowercased() {
            if ch.isASCII, ch.isLetter || ch.isNumber { out.append(ch) } else if !out.hasSuffix("-") { out.append("-") }
        }
        while out.hasPrefix("-") { out.removeFirst() }
        while out.hasSuffix("-") { out.removeLast() }
        if out.count > 32 { out = String(out.prefix(32)) }
        return out.isEmpty ? nil : out
    }

    /// The workers asked for, checked: each needs a usable name, unique in the project, and a task. The reason when
    /// they can't start.
    static func validate(_ workers: [[String: Any]], existing: [String], room: Int) -> Result<[(name: String, task: String)], ProjectError> {
        guard !workers.isEmpty else { return .failure(.init("Give at least one worker.")) }
        guard workers.count <= room else {
            return .failure(.init(room == 0 ? "This project already has \(maxWorkers) workers; wait for some to finish."
                                            : "Only \(room) more worker\(room == 1 ? "" : "s") can start (at most \(maxWorkers) at once)."))
        }
        var out: [(name: String, task: String)] = []
        for w in workers {
            guard let raw = w["name"] as? String, let name = cleanName(raw) else { return .failure(.init("Each worker needs a name.")) }
            let task = (w["task"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !task.isEmpty else { return .failure(.init("\(name) has no task.")) }
            guard !existing.contains(name), !out.contains(where: { $0.name == name }) else {
                return .failure(.init("There's already a worker named \(name)."))
            }
            out.append((name, task))
        }
        return .success(out)
    }

    /// Where a worker works, when it has a worktree of its own.
    struct Worktree {
        let branch: String
        let folder: String
        /// The Lead's commit it was made from.
        let base: String
    }

    /// What a worker's session starts with: who it is, its task, where it works, and how to finish.
    static func brief(name: String, task: String, project: String, worktree: Worktree? = nil) -> String {
        let place = worktree.map {
            "You work in a git worktree of your own (this folder), on the branch \($0.branch), made from the Lead's commit \($0.base); nobody else works here."
        } ?? "Other workers may be working in this folder at the same time, so change only what your task covers."
        let finish = worktree == nil
            ? "Don't commit unless the task says to."
            : "Commit your work on your branch (the Lead merges it); leave nothing uncommitted that should go in."
        return """
        You're "\(name)", a worker in the Solanum project "\(project)". Another Claude Code session, the Lead, started \
        you for this one task; the user talks to the Lead. \(place)

        Your task:
        \(task)

        When you're done, check your work as the task says. \(finish) Then end with a short summary: what you changed \
        (files), how you checked it, and anything left undone or uncertain.
        """
    }

    struct ProjectError: Error, LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    // MARK: The socket

    /// A call from the MCP process to the app: the tool, its arguments, and who's calling: the pane named in the
    /// session's environment (SOLANUM_PANE_ID), if Claude Code passed it on, and the processes above the MCP process
    /// (Claude Code, then the shell in the tab), which find the pane when it didn't.
    static func request(tool: String, args: [String: Any], pane: String?, ancestors: [Int32]) -> Data {
        var r: [String: Any] = ["tool": tool, "args": args, "ancestors": ancestors.map(Int.init)]
        if let pane { r["pane"] = pane }
        return ((try? JSONSerialization.data(withJSONObject: r)) ?? Data()) + Data("\n".utf8)
    }

    struct Request {
        let tool: String
        let args: [String: Any]
        let pane: String?
        let ancestors: [Int32]

        init?(_ line: Data) {
            guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let tool = j["tool"] as? String else { return nil }
            self.tool = tool
            args = j["args"] as? [String: Any] ?? [:]
            pane = j["pane"] as? String
            ancestors = (j["ancestors"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.int32Value }
        }
    }

    /// The app's answer: text for Claude, and whether it's an error.
    static func reply(_ text: String, error: Bool = false) -> Data {
        ((try? JSONSerialization.data(withJSONObject: ["text": text, "error": error])) ?? Data()) + Data("\n".utf8)
    }

    static func parseReply(_ data: Data) -> (text: String, error: Bool)? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let t = j["text"] as? String else { return nil }
        return (t, j["error"] as? Bool ?? false)
    }
}
