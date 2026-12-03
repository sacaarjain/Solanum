import Foundation

// Claims: workers that share the Lead's folder (worktrees: false, or outside a git repository) each say which files are
// theirs, and Solanum holds them to it. Each such worker's Claude Code starts with a PreToolUse hook (`Solanum
// --claim-check`, passed in with --settings) that asks the app, before every Edit, Write, MultiEdit or NotebookEdit,
// whether the file is the worker's: one another worker claimed is refused, and so is one outside the worker's own
// claims, if it made any, with the reason told to Claude. A worker can claim more files no one has (claim_files).
// Changes made through the shell aren't seen; the brief asks workers not to. Foundation only: Windows reads it too.

enum ProjectClaims {
    /// The tools that change files, which the hook is run for.
    static let editTools = "Edit|Write|MultiEdit|NotebookEdit"

    // MARK: Matching

    /// A claim as given, tidied: no "./" in front, no "/" at the end, no empty parts.
    static func normalize(_ claim: String) -> String {
        var parts = claim.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." }
        if parts.first == "~" { parts.removeFirst() }
        return parts.joined(separator: "/")
    }

    static func isGlob(_ s: String) -> Bool { s.contains("*") || s.contains("?") || s.contains("[") }

    /// Whether `path` (relative to the project's folder) falls under `claim`: the file itself, anything in the folder it
    /// names, or what its glob matches (* within a folder, ** across folders, ? one character).
    static func matches(_ path: String, _ claim: String) -> Bool {
        let p = normalize(path), c = normalize(claim)
        guard !c.isEmpty else { return false }
        guard isGlob(c) else { return p == c || p.hasPrefix(c + "/") }
        var re = "^"
        let chars = Array(c)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "*" {
                if i + 1 < chars.count, chars[i + 1] == "*" {
                    if i + 2 < chars.count, chars[i + 2] == "/" { re += "(?:.*/)?"; i += 3 } else { re += ".*"; i += 2 }
                    continue
                }
                re += "[^/]*"
            } else if ch == "?" {
                re += "[^/]"
            } else if ch == "[" {
                if let end = chars[(i + 1)...].firstIndex(of: "]") {
                    re += "[" + String(chars[(i + 1)..<end]).replacingOccurrences(of: "\\", with: "\\\\") + "]"
                    i = end + 1
                    continue
                }
                re += "\\["
            } else {
                re += NSRegularExpression.escapedPattern(for: String(ch))
            }
            i += 1
        }
        // A glob naming folders covers what's in them too.
        re += "(?:/.*)?$"
        guard let rx = try? NSRegularExpression(pattern: re) else { return false }
        return rx.firstMatch(in: p, range: NSRange(p.startIndex..., in: p)) != nil
    }

    /// Whether two claims could cover the same file. For two globs it's judged by the plain folders they start with,
    /// erring towards yes.
    static func overlap(_ a: String, _ b: String) -> Bool {
        let x = normalize(a), y = normalize(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if !isGlob(x) && !isGlob(y) { return x == y || x.hasPrefix(y + "/") || y.hasPrefix(x + "/") }
        if !isGlob(x) { return matches(x, y) || matches(literalPrefix(y), x) }
        if !isGlob(y) { return matches(y, x) || matches(literalPrefix(x), y) }
        let px = literalPrefix(x), py = literalPrefix(y)
        return px.isEmpty || py.isEmpty || px == py || px.hasPrefix(py + "/") || py.hasPrefix(px + "/")
    }

    /// The plain folders a glob starts with: "Sources/Core" for "Sources/Core/*.swift".
    static func literalPrefix(_ claim: String) -> String {
        let parts = normalize(claim).split(separator: "/")
        return parts.prefix { !isGlob(String($0)) }.joined(separator: "/")
    }

    // MARK: Deciding

    enum Decision: Equatable {
        case allow
        case deny(String)
    }

    /// Whether `worker` may change `path` (relative to the project's folder; nil when it's outside it, which claims
    /// don't cover), given every worker's claims.
    static func decide(path: String?, worker: String, claims: [String: [String]]) -> Decision {
        guard let path, !path.isEmpty else { return .allow }
        for (other, theirs) in claims where other != worker {
            if let c = theirs.first(where: { matches(path, $0) }) {
                return .deny("\(path) belongs to the worker \"\(other)\" (it claimed \(c)), which is working in this folder too. Leave it alone: finish what you can without it, and say in your summary what it needs.")
            }
        }
        let mine = claims[worker] ?? []
        if !mine.isEmpty, !mine.contains(where: { matches(path, $0) }) {
            return .deny("\(path) isn't one of your files (\(mine.joined(separator: ", "))). If your task needs it, claim it first with the claim_files tool (it's yours if no other worker has it); otherwise leave it and say in your summary what it needs.")
        }
        return .allow
    }

    /// Claims asked for that clash: with each other, or with what other workers have. The clashes, in words.
    static func clashes(_ asked: [(name: String, files: [String])], existing: [String: [String]]) -> [String] {
        var out: [String] = []
        var all = existing.map { (name: $0.key, files: $0.value) }.sorted { $0.name < $1.name }
        for w in asked {
            for other in all where other.name != w.name {
                for a in w.files {
                    if let b = other.files.first(where: { overlap(a, $0) }) { out.append("\(w.name)'s \(a) overlaps \(other.name)'s \(b)") }
                }
            }
            all.append(w)
        }
        return out
    }

    // MARK: The hook

    /// The settings a sharing worker's Claude Code starts with (claude --settings <file>): the hook, run before each edit.
    static func hookSettings(executable: String) -> String {
        let command = "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "' --claim-check"
        let settings: [String: Any] = ["hooks": ["PreToolUse": [["matcher": editTools, "hooks": [["type": "command", "command": command, "timeout": 10]]]]]]
        let data = (try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// From what Claude Code gives a PreToolUse hook on stdin: the file the tool would change, and the session's folder.
    static func hookInput(_ data: Data) -> (file: String, cwd: String?)? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let input = j["tool_input"] as? [String: Any],
              let file = input["file_path"] as? String ?? input["notebook_path"] as? String, !file.isEmpty else { return nil }
        return (file, j["cwd"] as? String)
    }
}
