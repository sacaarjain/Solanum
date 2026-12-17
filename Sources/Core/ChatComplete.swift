import Foundation

// The chat's "/" and "@" lists (ChatView.swift draws them over the box to type in), as Claude Code shows them in its
// terminal: a slash command at the start of the message (Claude Code's own, the user's and the project's commands, and
// skills), or a file anywhere after "@" (the folder's files, fuzzy matched). Foundation only: Windows reads it too.

enum ChatComplete {
    struct Suggestion: Equatable {
        /// What replaces the word being typed ("/compact", "@Sources/App.swift").
        let insert: String
        /// Shown in the list.
        let label: String
        let detail: String
    }

    /// The word being completed at `cursor` (a UTF-16 offset): "/" and what follows it at the start of the message, or
    /// "@" and what follows it after a space or the start; its range in UTF-16 offsets.
    static func token(_ text: String, cursor: Int) -> (kind: Character, query: String, start: Int, end: Int)? {
        let units = Array(text.utf16)
        guard cursor <= units.count else { return nil }
        var i = cursor
        while i > 0 {
            let u = units[i - 1]
            if u == 32 || u == 10 || u == 9 { break }
            i -= 1
        }
        guard i < cursor, units[i] == 47 || units[i] == 64 else { return nil }
        // To the word's end (past the cursor, if it's in the middle of it).
        var end = cursor
        while end < units.count, units[end] != 32, units[end] != 10, units[end] != 9 { end += 1 }
        let kind: Character = units[i] == 47 ? "/" : "@"
        // A command only as the message's first word.
        if kind == "/", units[..<i].contains(where: { $0 != 32 && $0 != 10 && $0 != 9 }) { return nil }
        let query = String(decoding: units[(i + 1)..<cursor], as: UTF16.self)
        return (kind, query, i, end)
    }

    /// Codex's own commands, those of use from the chat (the rest arrange its terminal).
    static let codex: [Suggestion] = [
        ("agents", "Open the agent command center"), ("approve", "Let a command that was turned down be tried again"), ("archive", "Archive this session"),
        ("compact", "Summarize the conversation to free up room"), ("config", "Open the settings"), ("diff", "Show the changes so far"), ("exit", "Quit Codex"),
        ("experimental", "Turn experimental features on or off"), ("export", "Export the conversation"), ("fork", "Carry on in a copy of this conversation"),
        ("goal", "Set or see the goal of a long task"), ("hooks", "See and manage hooks"), ("init", "Write an AGENTS.md for the project"), ("mcp", "See MCP servers and their tools"),
        ("memories", "Set how it remembers things"), ("model", "Choose the model and how hard it thinks"), ("new", "Start a new conversation"),
        ("permissions", "Choose what Codex may do by itself"), ("plan", "Plan before changing anything"), ("plugins", "Browse plugins"), ("presets", "Use or save prompts"),
        ("rename", "Name this conversation"), ("resume", "Go back to an earlier conversation"), ("review", "Review the changes and find problems"),
        ("side", "Start a side conversation"), ("skills", "Use skills"), ("status", "Show the session's settings and usage"), ("worktree", "Carry on in a new worktree"),
    ].map { Suggestion(insert: "/" + $0.0, label: "/" + $0.0, detail: $0.1) }

    /// Antigravity's own commands, those of use from the chat.
    static let agy: [Suggestion] = [
        ("add-dir", "Add a folder to the workspace"), ("agents", "List its custom agents"), ("btw", "Ask a side question"), ("clear", "Start a new conversation"),
        ("compact", "Summarize the conversation to free up room"), ("config", "Open the settings"), ("context", "Show what's using the context"),
        ("diff", "See the changes, turn by turn"), ("effort", "Set how hard it thinks"), ("exit", "Quit Antigravity"), ("fork", "Carry on in a copy of this conversation"),
        ("goal", "Work until a goal is met"), ("hooks", "Manage hooks"), ("mcp", "Manage MCP servers"), ("model", "Choose the model"),
        ("permissions", "Manage what it may do"), ("plugin", "Manage plugins"), ("rename", "Name this conversation"), ("resume", "Go back to an earlier conversation"),
        ("rewind", "Go back to an earlier message"), ("schedule", "Run something on a schedule"), ("skills", "List its skills"), ("tasks", "See what's running in the background"),
        ("usage", "See how much of your quota is used"),
    ].map { Suggestion(insert: "/" + $0.0, label: "/" + $0.0, detail: $0.1) }

    /// Claude Code's own commands.
    static let builtins: [(String, String)] = [
        ("add-dir", "Add a working directory"), ("agents", "Manage agents"), ("btw", "Ask a side question, apart from the conversation"), ("bug", "Report a bug"),
        ("clear", "Clear the conversation and start fresh"), ("compact", "Summarize the conversation to free up context"),
        ("config", "Open the settings"), ("context", "Show what's using the context"), ("cost", "Show this session's cost and time"),
        ("doctor", "Check the installation"), ("exit", "Quit Claude Code"), ("export", "Export the conversation"),
        ("help", "Show help"), ("hooks", "Manage hooks"), ("ide", "Connect to an IDE"), ("init", "Write a CLAUDE.md for this project"),
        ("login", "Sign in"), ("logout", "Sign out"), ("mcp", "Manage MCP servers"), ("memory", "Edit memory files"),
        ("model", "Choose the model"), ("output-style", "Choose the output style"), ("permissions", "Manage tool permissions"),
        ("plugin", "Manage plugins"), ("pr-comments", "Show a pull request's comments"), ("release-notes", "What's new"),
        ("resume", "Resume an earlier conversation"), ("review", "Review a pull request"), ("rewind", "Go back to an earlier point"),
        ("status", "Show the version, model and account"), ("statusline", "Set up the status line"),
        ("terminal-setup", "Set up the terminal's keys"), ("todos", "Show the to-do list"), ("usage", "Show your plan's usage limits"),
        ("vim", "Toggle vim editing"),
    ]

    /// Markdown commands under each folder (a "commands" folder: "frontend/test.md" is /frontend:test), and skills
    /// (a "skills" folder: each folder with a SKILL.md is /<its name>); each one's description from its front matter,
    /// else its first line.
    static func custom(commands: [(folder: String, scope: String)], skills: [(folder: String, scope: String)]) -> [Suggestion] {
        let fm = FileManager.default
        var out: [Suggestion] = []
        var seen = Set<String>()
        for (folder, scope) in commands {
            guard let e = fm.enumerator(atPath: folder) else { continue }
            while let rel = e.nextObject() as? String {
                guard rel.hasSuffix(".md") else { continue }
                let name = String(rel.dropLast(3)).replacingOccurrences(of: "/", with: ":")
                guard seen.insert(name).inserted else { continue }
                let path = folder.hasSuffix("/") ? folder + rel : folder + "/" + rel
                out.append(Suggestion(insert: "/" + name, label: "/" + name, detail: describe(path) + " (" + scope + ")"))
            }
        }
        for (folder, scope) in skills {
            guard let names = try? fm.contentsOfDirectory(atPath: folder) else { continue }
            for n in names.sorted() {
                let path = (folder.hasSuffix("/") ? folder : folder + "/") + n + "/SKILL.md"
                guard fm.fileExists(atPath: path), seen.insert(n).inserted else { continue }
                out.append(Suggestion(insert: "/" + n, label: "/" + n, detail: describe(path) + " (" + scope + " skill)"))
            }
        }
        return out
    }

    /// Installed plugins (~/.claude/plugins/installed_plugins.json): each one's name ("atlassian" of
    /// "atlassian@claude-plugins-official") and folder.
    static func installedPlugins(_ json: Data) -> [(name: String, folder: String)] {
        guard let j = try? JSONSerialization.jsonObject(with: json) as? [String: Any], let plugins = j["plugins"] as? [String: Any] else { return [] }
        return plugins.keys.sorted().compactMap { key in
            guard let path = ((plugins[key] as? [[String: Any]])?.last)?["installPath"] as? String else { return nil }
            return (String(key.split(separator: "@").first ?? Substring(key)), path)
        }
    }

    /// A plugin's commands and skills, as Claude Code names them: "/atlassian:triage-issue".
    static func pluginCommands(_ plugins: [(name: String, folder: String)]) -> [Suggestion] {
        let fm = FileManager.default
        var out: [Suggestion] = []
        for p in plugins {
            let base = p.folder.hasSuffix("/") ? p.folder : p.folder + "/"
            if let e = fm.enumerator(atPath: base + "commands") {
                while let rel = e.nextObject() as? String {
                    guard rel.hasSuffix(".md") else { continue }
                    let name = p.name + ":" + String(rel.dropLast(3)).replacingOccurrences(of: "/", with: ":")
                    out.append(Suggestion(insert: "/" + name, label: "/" + name, detail: describe(base + "commands/" + rel) + " (" + p.name + ")"))
                }
            }
            for n in ((try? fm.contentsOfDirectory(atPath: base + "skills")) ?? []).sorted() {
                let path = base + "skills/" + n + "/SKILL.md"
                guard fm.fileExists(atPath: path) else { continue }
                out.append(Suggestion(insert: "/" + p.name + ":" + n, label: "/" + p.name + ":" + n, detail: describe(path) + " (" + p.name + " skill)"))
            }
        }
        return out
    }

    /// A command's or skill's description: its front matter's, else its first line of text.
    static func describe(_ path: String) -> String {
        guard let data = FileManager.default.contents(atPath: path), let s = String(data: data.prefix(4000), encoding: .utf8) else { return "" }
        return describe(text: s)
    }

    static func describe(text s: String) -> String {
        var lines = s.components(separatedBy: "\n")[...]
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---" {
            lines = lines.dropFirst()
            while let l = lines.first, l.trimmingCharacters(in: .whitespaces) != "---" {
                if l.hasPrefix("description:") {
                    let v = String(l.dropFirst(12)).trimmingCharacters(in: .whitespaces)
                    // YAML's block forms (">-", "|"): the indented lines under it, as one line.
                    if let c = v.first, c == ">" || c == "|", v.dropFirst().allSatisfy({ "+-0123456789".contains($0) }) {
                        let block = lines.dropFirst().prefix { $0.hasPrefix(" ") || $0.hasPrefix("\t") || $0.trimmingCharacters(in: .whitespaces).isEmpty }
                        return block.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
                    }
                    return v.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                }
                lines = lines.dropFirst()
            }
            lines = lines.dropFirst()
        }
        let first = lines.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        // Whole: the list cuts it to fit, and its tooltip shows all of it.
        return first.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespaces))
    }

    /// The commands matching what's typed after "/": those starting with it first, then those containing it.
    static func commands(_ query: String, all: [Suggestion], limit: Int = 500) -> [Suggestion] {
        let q = query.lowercased()
        if q.isEmpty { return Array(all.prefix(limit)) }
        let names = all.map { String($0.insert.dropFirst()).lowercased() }
        let starts = all.indices.filter { names[$0].hasPrefix(q) || names[$0].split(separator: ":").contains { $0.hasPrefix(q) } }
        let contains = all.indices.filter { !starts.contains($0) && names[$0].contains(q) }
        return (starts + contains).prefix(limit).map { all[$0] }
    }

    /// Files matching what's typed after "@", fuzzily (its letters in order): a match in the file's name, at the start of
    /// a word, or in a run ranks higher; shorter paths first among equals.
    static func files(_ query: String, in paths: [String], limit: Int = 8) -> [String] {
        let q = Array(query.lowercased())
        if q.isEmpty { return Array(paths.sorted { $0.count < $1.count }.prefix(limit)) }
        var scored: [(Int, String)] = []
        for p in paths {
            guard let s = score(q, Array(p.lowercased()), nameStart: p.lastIndex(of: "/").map { p.distance(from: p.startIndex, to: $0) + 1 } ?? 0) else { continue }
            scored.append((s, p))
        }
        return scored.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1.count < $1.1.count }.prefix(limit).map(\.1)
    }

    private static func score(_ q: [Character], _ s: [Character], nameStart: Int) -> Int? {
        var qi = 0, total = 0, last = -2
        for (i, c) in s.enumerated() where qi < q.count && c == q[qi] {
            var points = 1
            if i == last + 1 { points += 3 }
            if i == 0 || "/._- ".contains(s[i - 1]) { points += 4 }
            if i >= nameStart { points += 2 }
            total += points
            last = i
            qi += 1
        }
        return qi == q.count ? total : nil
    }
}
