import Foundation

// Search in Project Folder, without drawing: the script that searches (ripgrep, git grep or grep, wherever the folder
// is) and what it prints. Shared by the Mac and Windows, where Git for Windows' sh runs it.

/// How Search in Project Folder matches, as VS Code's toggles: Aa (case), ab (whole words), .* (a regular expression).
struct SearchOptions: Equatable {
    var matchCase = false
    var wholeWord = false
    var regex = false
}

struct WorkspaceMatch: Equatable {
    /// Relative to the folder searched.
    let path: String
    let line: Int
    let text: String

    /// A word for sh.
    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Matches to show; more than that and the search is too broad to read anyway.
    static let limit = 500

    /// The tool to use. `lead` goes before it: "exec" here, so stopping the shell stops the search.
    private static func command(query: String, options o: SearchOptions, lead: String) -> String {
        let q = Self.quote(query)
        // The carriage returns crlfTolerant puts in are made by the shell (its script is passed as an argument, where
        // Windows drops one), between quoted pieces of the expression.
        let qg = o.regex ? crlfTolerant(query).split(separator: "\r", omittingEmptySubsequences: false).map { Self.quote(String($0)) }.joined(separator: "\"$cr\"")
            : Self.quote(query)
        let skip = ["node_modules", ".git", ".cache", ".npm", ".nvm", ".gradle", "Library"].map { "--exclude-dir=\($0)" }.joined(separator: " ")
        // Case, whole words and regular expressions, in each tool's flags (grep and git grep read extended ones).
        // A regular expression's $ ends a line before its \r too, as in VS Code, so files with Windows line endings match:
        // ripgrep's --crlf, and for git grep and grep, which read the \r as part of the line, an optional one before it.
        let rg = [o.matchCase ? "-s" : "-i", o.regex ? "" : "-F", o.wholeWord ? "-w" : "", o.regex ? "--crlf" : ""].filter { !$0.isEmpty }.joined(separator: " ")
        let gg = [o.matchCase ? "" : "-i", o.regex ? "-E" : "-F", o.wholeWord ? "-w" : ""].filter { !$0.isEmpty }.joined(separator: " ")
        return """
        cr=$(printf '\\r')
        if command -v rg >/dev/null 2>&1; then \(lead) rg --null -n \(rg) --no-heading --color=never -e \(q) .
        elif git rev-parse --git-dir >/dev/null 2>&1; then \(lead) git grep -z -n -I \(gg) --untracked -e \(qg)
        else \(lead) grep -rnI \(gg) --null \(skip) -e \(qg) .
        fi
        """
    }

    /// A regular expression whose end-of-line anchors ($) also match before a carriage return, for git grep and grep: an
    /// optional \r (the character itself, which an extended expression has no escape for) goes before each. A $ escaped
    /// or in a bracket expression is a dollar sign, and stays.
    static func crlfTolerant(_ pattern: String) -> String {
        var out = "", escaped = false, inBracket = false
        var chars = Array(pattern)[...]
        while let c = chars.popFirst() {
            if escaped { out.append(c); escaped = false; continue }
            switch c {
            case "\\": escaped = true; out.append(c)
            case "[" where !inBracket:
                inBracket = true
                out.append(c)
                // A ] first in the brackets (after an optional ^) is one of its characters, not their end.
                if chars.first == "^" { out.append(chars.removeFirst()) }
                if chars.first == "]" { out.append(chars.removeFirst()) }
            case "]" where inBracket: inBracket = false; out.append(c)
            case "$" where !inBracket: out += "\r?$"
            default: out.append(c)
            }
        }
        return out
    }

    /// On an ssh host it can't be stopped from here, so it's given a time limit and a limit on what it prints.
    static func remoteScript(query: String, options: SearchOptions = .init()) -> String {
        "t=; command -v timeout >/dev/null 2>&1 && t='timeout 20'\n{ \(command(query: query, options: options, lead: "$t")); } 2>/dev/null | head -n \(limit + 1)"
    }

    static func localScript(query: String, dir: String, options: SearchOptions = .init()) -> String {
        "cd \(Self.quote(dir)) || exit 1\nexport GIT_OPTIONAL_LOCKS=0\n" + command(query: query, options: options, lead: "exec")
    }

    // MARK: Occurrences and replacing

    /// The query as a regular expression, with the options: escaped unless it's one already, between word boundaries
    /// for whole words, ignoring case unless asked not to. nil when it isn't a valid expression.
    static func expression(_ query: String, options o: SearchOptions) -> NSRegularExpression? {
        guard !query.isEmpty else { return nil }
        var pattern = o.regex ? query : NSRegularExpression.escapedPattern(for: query)
        if o.wholeWord { pattern = "\\b(?:" + pattern + ")\\b" }
        return try? NSRegularExpression(pattern: pattern, options: o.matchCase ? [] : [.caseInsensitive])
    }

    /// How many times the query occurs in a line (at least once for a line the tool matched, in case its regular
    /// expressions read the query a little differently).
    static func occurrences(of query: String, in text: String, options: SearchOptions) -> Int {
        guard let re = expression(query, options: options) else { return 1 }
        let n = re.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
        return max(1, n)
    }

    /// The text with every occurrence replaced (or only those on `lines`, counted from 1), and how many were. A
    /// regular expression's replacement can use $1 and the like; otherwise it's put in as written.
    static func replacing(_ query: String, with replacement: String, in text: String, options: SearchOptions, lines: Set<Int>? = nil) -> (text: String, count: Int) {
        guard let re = expression(query, options: options) else { return (text, 0) }
        let template = options.regex ? replacement : NSRegularExpression.escapedTemplate(for: replacement)
        let ns = text as NSString
        var matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        if let lines {
            // Each match's line, from the line breaks before it.
            var lineStarts = [0]
            var i = 0
            while i < ns.length {
                let r = ns.range(of: "\n", range: NSRange(location: i, length: ns.length - i))
                if r.location == NSNotFound { break }
                lineStarts.append(r.location + 1)
                i = r.location + 1
            }
            func line(of loc: Int) -> Int {
                var lo = 0, hi = lineStarts.count - 1
                while lo < hi { let mid = (lo + hi + 1) / 2; if lineStarts[mid] <= loc { lo = mid } else { hi = mid - 1 } }
                return lo + 1
            }
            matches = matches.filter { lines.contains(line(of: $0.range.location)) }
        }
        guard !matches.isEmpty else { return (text, 0) }
        let out = NSMutableString(string: text)
        for m in matches.reversed() {
            let piece = re.replacementString(for: m, in: text, offset: 0, template: template)
            out.replaceCharacters(in: m.range, with: piece)
        }
        return (out as String, matches.count)
    }

    /// "path<NUL>line:text" per line; a NUL also after the number where git puts one.
    static func parse(_ output: Data) -> [WorkspaceMatch] {
        var out: [WorkspaceMatch] = []
        for raw in String(decoding: output, as: UTF8.self).split(separator: "\n") {
            guard let nul = raw.firstIndex(of: "\0") else { continue }
            var path = raw[..<nul]
            if path.hasPrefix("./") { path = path.dropFirst(2) }
            let rest = raw[raw.index(after: nul)...]
            let digits = rest.prefix { $0.isNumber }
            guard let line = Int(digits), let sep = rest.dropFirst(digits.count).first, sep == ":" || sep == "\0" else { continue }
            out.append(WorkspaceMatch(path: String(path), line: line, text: String(rest.dropFirst(digits.count + 1))))
        }
        return out
    }

    /// The line as a row shows it: no indentation, and a long one starting near the match so that's in view.
    static func excerpt(_ text: String, query: String, options: SearchOptions = .init()) -> String {
        let t = text.trimmingCharacters(in: .whitespaces)
        let found: Range<String.Index>? = {
            guard options.regex || options.wholeWord || options.matchCase, let re = expression(query, options: options),
                  let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) else { return t.range(of: query, options: .caseInsensitive) }
            return Range(m.range, in: t)
        }()
        guard let r = found else { return String(t.prefix(300)) }
        let before = t.distance(from: t.startIndex, to: r.lowerBound)
        guard before > 40 else { return String(t.prefix(300)) }
        return "…" + t[t.index(r.lowerBound, offsetBy: -24)...].prefix(300)
    }
}

