import Foundation

// Projects: Claude Code in a tab (the Lead) hands pieces of a request to workers, other Claude Code sessions Solanum
// starts in tabs beside it, grouped with it as a project. The Lead reaches Solanum through MCP (`Solanum --mcp solanum`,
// a small process Claude Code runs that passes each call to the app over a local socket); this is what both sides share:
// the tools as Claude sees them, the rules for when to split, the brief a worker starts with, and the messages on the
// socket. Foundation only: Windows reads it too.

enum ProjectTools {
    /// The permission modes a worker's Claude Code can start in (start_workers' mode); auto unless asked otherwise.
    static let workerModes = ["auto", "acceptEdits", "manual", "plan", "dontAsk", "bypassPermissions"]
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

    Workers start cold: what you've learned in this conversation they must learn again, and in a large or unfamiliar \
    codebase that can take most of a worker's budget before it writes anything. So prefer one or two workers to many, \
    and split only when each piece is big next to that catching up. Each worker gets ports of its own (SOLANUM_PORT, \
    and the nine after it) to run its own copy of a dev server on; start_workers' setup (a command each worker's \
    folder runs before it starts) and env give each its own database or test data. Don't split work whose value comes \
    from running things and checking as you go when the workers would still share something that can't be copied, or \
    pieces that would all change the same shared code (split by that shared code instead, or keep it). When you do \
    split, write a handoff (propose_plan's and start_workers' handoff): what every worker needs so it needn't explore, \
    such as the design in brief, the key files (paths, and what's in each), decisions made, conventions, how to build \
    and run the checks, and what they can't run. Each worker gets it in its brief.

    Before starting workers, show the user the plan with propose_plan (each worker's name and task, and what you'll \
    keep), not as text: it's shown to them as a card they can start with a click. Then stop and wait. If they start it \
    there, Solanum starts the workers and tells you; if they answer in words ("go", "keep the deps here"), act on that \
    (start_workers when they agree). Skip the plan only when they've already asked for the work to run in parallel.

    Each task must stand on its own: what to change and where, how to check it, and what not to touch. In a git \
    repository each worker gets its own worktree: a checkout of its own on a branch named solanum/<name>, made from \
    your current commit, so workers can't step on each other's files or yours. Uncommitted changes in your checkout \
    aren't in theirs: commit first if a task needs them. Workers commit their work on their branch; when one is done, \
    look at what it did (worker_diff) and merge it (merge_worker). Outside a repository, or with worktrees: false, \
    workers share your folder: then give each its files (files: paths, folders or globs, relative to your folder), \
    different for each. Solanum holds them to it: a worker's edits to another's files, or outside its own, are refused \
    (it can claim more that no one has). Stay off their files yourself while they work. Then carry on with your own \
    part.

    When a worker finishes, Solanum tells you in a message starting "[Solanum]", once you're idle: what its branch \
    holds, whether it merges cleanly, and its summary. Don't poll for that; use project_status only when the user asks \
    how things are going. Check a worker's work before merging it; answer or redirect one with tell_worker; \
    discard_worker throws its work away, so only when the user agrees or it's been merged by hand. Keep the user told \
    what's done and what's left.

    Tabs: something the user would want to watch, or that keeps running (a dev server, a watcher, a log tail, a long \
    build or test run), goes in a tab of its own (open_tab) rather than hidden in your shell. It opens beside yours \
    without taking focus, and shows in Solanum's Agents side under you. Name it for what it runs. read_tab reads what \
    it printed and whether its command is still running or how it exited (file: true saves all of it to search); \
    run_in_tab runs more in it; rename_tab and close_tab tidy up. You can run, read and close only the tabs you opened. \
    When a command in one finishes, Solanum tells you in a "[Solanum]" message once you're idle (with how it exited \
    and its last lines), unless you've read the tab since: don't poll or sleep waiting for it.
    """

    /// What a Claude Code session is told when its tab is made a project (New Project Here).
    static let leadIntro = "[Solanum] This tab is now a Solanum project, and you're its Lead. When the user asks for something with substantial, independent pieces, you can hand them to workers: other Claude Code sessions in tabs beside this one, each in its own worktree. Propose the split with propose_plan (the user sees a card they can start with a click), and Solanum tells you when each worker finishes. Keep small or sequential work yourself. Nothing to do yet: say in a line that you're ready, and wait for their request."

    static func tool(_ name: String, _ title: String, _ description: String, _ props: [String: Any] = [:], required: [String] = [],
                     readOnly: Bool) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": props]
        if !required.isEmpty { schema["required"] = required }
        return ["name": name, "title": title, "description": description, "inputSchema": schema,
                "annotations": ["readOnlyHint": readOnly, "openWorldHint": false, "title": title]]
    }

    static let handoffProperty: [String: Any] = ["type": "string", "description":
        "What you've learned that every worker needs, so it can start working instead of exploring: the design in brief, the key files (paths, and what's in each), decisions made, conventions, how to build and run the checks, and what they can't run. Markdown; each worker gets it in its brief. Without it, the project's last handoff is used."]

    /// The longest handoff put in a brief (it's typed into the worker's shell as part of its command).
    static let maxHandoff = 12_000

    static let definitions: [[String: Any]] = [
        tool("propose_plan", "Propose a plan",
             "Shows the user how you'd split their request, as a card with Start, Keep it all here and Edit buttons. Call it instead of writing the plan out, then stop and wait for their answer.",
             ["summary": ["type": "string", "description": "Why split, in a sentence or two: which pieces are independent and substantial."],
              "workers": ["type": "array", "minItems": 1, "maxItems": maxWorkers,
                          "items": ["type": "object", "required": ["name", "task"], "properties": [
                            "name": ["type": "string", "description": "Short, lowercase, words joined by dashes."],
                            "task": ["type": "string", "description": "The whole task, standing on its own, as start_workers would get it."],
                            "why": ["type": "string", "description": "Why it's a worker of its own, in a few words, for the card: \"risky auth change, wants its own branch\"."],
                            "files": ["type": "array", "items": ["type": "string"], "description": "With worktrees: false, the files it may change."],
                          ]]],
              "keep": ["type": "string", "description": "What you'll do yourself, and why (or empty)."],
              "handoff": handoffProperty,
              "worktrees": ["type": "boolean", "description": "As for start_workers (default true)."]],
             required: ["summary", "workers"], readOnly: true),
        tool("start_workers", "Start workers",
             "Start workers: Claude Code sessions in new tabs beside yours, each on one independent piece of the work. Your tab becomes the project's Lead. Show the user the plan first.",
             ["workers": ["type": "array", "minItems": 1, "maxItems": maxWorkers,
                          "items": ["type": "object", "required": ["name", "task"], "properties": [
                            "name": ["type": "string", "description": "Short, lowercase, words joined by dashes: fix-login, csv-export."],
                            "task": ["type": "string", "description": "The whole task, standing on its own: what to change and where, how to check it, which files are its own and what not to touch."],
                            "files": ["type": "array", "items": ["type": "string"], "description": "For workers sharing your folder: the files it may change (paths, folders or globs like src/api/**, relative to your folder). Its edits elsewhere are refused."],
                          ]]],
              "handoff": handoffProperty,
              "setup": ["type": "string", "description": "A shell command each worker's folder runs before its Claude Code starts, with its environment set (SOLANUM_WORKER, SOLANUM_WORKER_INDEX, SOLANUM_PORT and env): to give each its own copy of what it runs, e.g. \"cp test.db test-$SOLANUM_WORKER.db\" or \"npm ci\". Without it, the project's last setup is used."],
              "env": ["type": "object", "additionalProperties": ["type": "string"], "description": "Environment variables for every worker (values may use $SOLANUM_PORT, $SOLANUM_WORKER…): e.g. {\"PORT\": \"$SOLANUM_PORT\", \"DATABASE_URL\": \"sqlite:test-$SOLANUM_WORKER.db\"}."],
              "worktrees": ["type": "boolean", "description": "Give each worker its own git worktree and branch (the default, in a git repository). false: they work in your folder, on your uncommitted changes, so their files must not overlap."],
              "mode": ["type": "string", "enum": workerModes, "description": "The workers' Claude Code permission mode: auto (the default), so the user needn't come back to approve them. Another only when the user asks for it."]],
             required: ["workers"], readOnly: false),
        tool("project_status", "Project status",
             "This project's workers: each one's state (working, waiting for an answer, done, ended), how long it's been going, and its branch, folder and commits.",
             readOnly: true),
        tool("worker_diff", "A worker's changes",
             "A worker's changes since it started, committed and not, as a patch (or just the files and line counts).",
             ["name": ["type": "string", "description": "The worker's name."],
              "stat_only": ["type": "boolean", "description": "Only the files changed and how much."]],
             required: ["name"], readOnly: true),
        tool("merge_worker", "Merge a worker's branch",
             "Merges a worker's branch into your checkout, then (unless keep) closes its tab and removes its worktree and branch. Refused while it's working, with uncommitted changes, or when it would conflict (merge it yourself then: git merge solanum/<name>).",
             ["name": ["type": "string", "description": "The worker's name."],
              "keep": ["type": "boolean", "description": "Keep the worker, its tab and worktree after merging (to give it more to do)."]],
             required: ["name"], readOnly: false),
        tool("discard_worker", "Discard a worker",
             "Closes a worker's tab and throws away its worktree and branch, unmerged commits and uncommitted changes too. Only when the user agrees, or its work is already merged.",
             ["name": ["type": "string", "description": "The worker's name."]],
             required: ["name"], readOnly: false),
        tool("tell_worker", "Tell a worker",
             "Sends a message to a worker's Claude Code, as if typed in its tab: an answer to its question, a correction, or more to do.",
             ["name": ["type": "string", "description": "The worker's name."],
              "message": ["type": "string", "description": "What to tell it."]],
             required: ["name", "message"], readOnly: false),
        tool("claim_files", "Claim files",
             "For a worker sharing the Lead's folder: claims more files as yours to change, if no other worker has them.",
             ["files": ["type": "array", "items": ["type": "string"], "description": "Paths, folders or globs, relative to the project's folder."]],
             required: ["files"], readOnly: false),
        tool("list_agents", "Agents in Solanum",
             "Every coding agent running in Solanum, in any tab or window, with its state and folder.",
             readOnly: true),
        tool("open_tab", "Open a tab",
             "Opens a terminal tab beside yours, without taking focus, and runs a command in it (or leaves a shell), for something the user should see or that keeps running: a dev server, a watcher, a log tail, a long build. It shows under you in Solanum's Agents side. Returns its id.",
             ["title": ["type": "string", "description": "Its name on the tab bar: what it runs (dev server, tests --watch)."],
              "command": ["type": "string", "description": "The shell command to run once its shell is ready. Without it, the tab just opens a shell."],
              "cwd": ["type": "string", "description": "The folder it starts in (absolute, or relative to yours). Default: your folder."],
              "group": ["type": "string", "description": "Which tab group it goes in. Left out: yours (beside you, in your group if you're in one). \"none\": outside any group. Any other name: the group with that name in your window, made if there's none."],
              "focus": ["type": "boolean", "description": "Switch to it (default false: it opens in the background). Only when the user asked to see it."]],
             readOnly: false),
        tool("run_in_tab", "Run in a tab",
             "Runs a command in a tab you opened, typed at its prompt as if by the user. Refused while a command is still running there unless it's what that command is waiting for (input: true).",
             ["tab": ["type": "string", "description": "The tab: its id from open_tab (tab-3), or its name."],
              "command": ["type": "string", "description": "The command line (or, with input: true, the text to type)."],
              "input": ["type": "boolean", "description": "Type it into whatever is running (answering a prompt) instead of running a new command."]],
             required: ["tab", "command"], readOnly: false),
        tool("read_tab", "Read a tab",
             "What a tab you opened shows: its last lines of output (or all of it, saved to a file), the command running or the last one's exit code, and how long it ran.",
             ["tab": ["type": "string", "description": "The tab: its id from open_tab (tab-3), or its name."],
              "lines": ["type": "integer", "description": "How many of its last lines (default 60, at most 400)."],
              "last_command": ["type": "boolean", "description": "Only the latest command's output (the one running, or the last to finish)."],
              "file": ["type": "boolean", "description": "Save all of it (or with last_command, all of that command's output), as far back as Solanum keeps, to a file and say where, to search or read in parts, instead of returning lines."]],
             required: ["tab"], readOnly: true),
        tool("rename_tab", "Rename a tab",
             "Renames a tab you opened, or your own tab (or, for a project's Lead, a worker's).",
             ["tab": ["type": "string", "description": "The tab: its id from open_tab, or its name. Left out: your own tab."],
              "title": ["type": "string", "description": "The new name (empty: back to the name it'd have by itself)."]],
             required: ["title"], readOnly: false),
        tool("close_tab", "Close a tab",
             "Closes a tab you opened, stopping whatever runs in it.",
             ["tab": ["type": "string", "description": "The tab: its id from open_tab (tab-3), or its name."]],
             required: ["tab"], readOnly: false),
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
    /// A worker's ports: ten from this one, by its place in the project (1 to maxWorkers).
    static func port(index: Int) -> Int { 41_000 + index * 10 }

    /// The shell line that starts a worker: its environment exported (its name, place and ports, and the Lead's env,
    /// whose values may use those), the setup run, then `command`.
    static func launch(_ command: String, name: String, index: Int, env: [String: String], setup: String) -> String {
        func dq(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "`", with: "\\`") + "\"" }
        var parts = ["export SOLANUM_WORKER=\(dq(name)) SOLANUM_WORKER_INDEX=\(index) SOLANUM_PORT=\(port(index: index))"]
        let names = env.keys.filter { k in !k.isEmpty && k.allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber } && !(k.first?.isNumber ?? true) }.sorted()
        if !names.isEmpty { parts.append("export " + names.map { "\($0)=\(dq(env[$0] ?? ""))" }.joined(separator: " ")) }
        let s = setup.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty { parts.append("( " + s + " )") }
        parts.append(command)
        return parts.joined(separator: "; ")
    }

    static func brief(name: String, task: String, project: String, worktree: Worktree? = nil, files: [String] = [], handoff: String = "",
                      index: Int? = nil, setup: String = "") -> String {
        var place: String
        if let w = worktree {
            place = "You work in a git worktree of your own (this folder), on the branch \(w.branch), made from the Lead's commit \(w.base); nobody else works here."
        } else if !files.isEmpty {
            place = "Other workers are working in this folder at the same time, each on its own files. Yours: \(files.joined(separator: ", ")). Solanum refuses your edits to other files (claim_files claims more that no one has), and don't change files through the shell either (sed, mv, rm, formatters) outside yours."
        } else {
            place = "Other workers may be working in this folder at the same time, so change only what your task covers."
        }
        if let index {
            let p = port(index: index)
            place += " Your own ports: \(p) to \(p + 9) (SOLANUM_PORT=\(p)). Run anything you need to run (a dev server, a database) as your own copy on those; don't use or stop the Lead's or other workers' processes, and don't change shared test data: copy it."
            let s = setup.trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { place += " Before you started, your folder ran: \(s)" }
        }
        let finish = worktree == nil
            ? "Don't commit unless the task says to."
            : "Commit your work on your branch (the Lead merges it); leave nothing uncommitted that should go in."
        return """
        You're "\(name)", a worker in the Solanum project "\(project)". Another Claude Code session, the Lead, started \
        you for this one task; the user talks to the Lead. \(place)

        Your task:
        \(task)
        \(handoffSection(handoff))
        When you're done, check your work as the task says. \(finish) Then end with a short summary: what you changed \
        (files), how you checked it, and anything left undone or uncertain. If your change breaks, or makes out of \
        date, something outside what your task lets you touch (a test or check elsewhere, a caller, docs), don't edit \
        it: name it and say what it needs, in your summary.
        """
    }

    /// The Lead's handoff in a brief: to start from, not to check again.
    static func handoffSection(_ handoff: String) -> String {
        let h = handoff.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return "" }
        let cut = h.count > maxHandoff ? String(h.prefix(maxHandoff)) + "\n[…cut short]" : h
        return "\nWhat the Lead already knows (start from this; don't re-read or re-check what it covers, and read only the files your task needs):\n" + cut + "\n"
    }

    /// The files a worker asked for claims (start_workers' "files"), tidied.
    static func files(_ w: [String: Any]) -> [String] {
        (w["files"] as? [String] ?? []).map(ProjectClaims.normalize).filter { !$0.isEmpty }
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
