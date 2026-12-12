import Foundation

// Projects on Windows, what isn't Win32: how a worker's Claude Code is started in a tab whose shell may be PowerShell,
// Command Prompt or a POSIX shell (Git Bash, WSL), and paths written either way (C:\a\b, C:/a/b, /c/a/b) compared
// without regard to case. The Mac types ProjectTools.launch into its shell; Windows gives a worker's environment to
// its shell when the tab starts (ConPTY), and types only the setup and the agent.

enum WorkerLaunch {
    enum Shell { case powerShell, cmd, posix }

    /// A worker's environment: who it is, its place and ports, and the Lead's env (start_workers' env), whose values may
    /// name those ($SOLANUM_PORT, ${SOLANUM_PORT} or %SOLANUM_PORT%), as the Mac's shell would expand them.
    static func environment(name: String, index: Int, env: [String: String]) -> [String: String] {
        var out = ["SOLANUM_WORKER": name, "SOLANUM_WORKER_INDEX": "\(index)", "SOLANUM_PORT": "\(ProjectTools.port(index: index))"]
        let own = out
        for (k, v) in env where !k.isEmpty && k.allSatisfy({ $0 == "_" || $0.isLetter || $0.isNumber }) && !(k.first?.isNumber ?? true) {
            out[k] = expand(v, with: own)
        }
        return out
    }

    /// `value` with $NAME, ${NAME} and %NAME% replaced for the names in `vars` (others left as they are).
    static func expand(_ value: String, with vars: [String: String]) -> String {
        var s = value
        for (k, v) in vars.sorted(by: { $0.key.count > $1.key.count }) {
            s = s.replacingOccurrences(of: "${\(k)}", with: v).replacingOccurrences(of: "%\(k)%", with: v)
            // $NAME only where the name ends there ($SOLANUM_PORT, not $SOLANUM_PORTS).
            var out = "", rest = Substring(s)
            while let r = rest.range(of: "$" + k) {
                out += rest[..<r.lowerBound]
                let after = rest[r.upperBound...]
                if let c = after.first, c == "_" || c.isLetter || c.isNumber { out += rest[r]; rest = after; continue }
                out += v
                rest = after
            }
            s = out + rest
        }
        return s
    }

    /// What a worker's agent is first told: where its brief is. (The brief itself would have to pass, quotes, new lines
    /// and all, through PowerShell or cmd and a .cmd shim into the agent's argument, which mangles it.)
    static func briefPrompt(file: String) -> String {
        "Your brief from the project's Lead is in the file \(file). Read all of it first: it's who you are, your task and how to finish. Then do the task."
    }

    /// `s` as one word of `shell`'s command line.
    static func quote(_ s: String, for shell: Shell) -> String {
        switch shell {
        case .powerShell: return "'" + s.replacingOccurrences(of: "'", with: "''") + "'"
        case .cmd: return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        case .posix: return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
    }

    /// The line typed into a worker's shell: the project's setup (through Git for Windows' sh, `sh`, when there is one
    /// and the shell isn't POSIX already: the Lead writes it as its own shell commands are written), then `agent`
    /// (already quoted for the shell) with its first prompt.
    static func command(agent: String, prompt: String?, setup: String, sh: String?, shell: Shell) -> String {
        var parts: [String] = []
        let s = setup.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty {
            switch shell {
            case .posix: parts.append("( " + s + " )")
            case .powerShell: parts.append(sh.map { "& " + quote($0, for: .powerShell) + " -c " + quote(s, for: .powerShell) } ?? s)
            case .cmd: parts.append(sh.map { quote($0, for: .cmd) + " -c " + quote(s, for: .cmd) } ?? s)
            }
        }
        parts.append(agent + (prompt.map { " " + quote($0, for: shell) } ?? ""))
        return parts.joined(separator: shell == .cmd ? " & " : "; ")
    }
}

/// Paths as Windows and Git for Windows write them, for comparing and for claims.
enum ProjectPaths {
    /// Forward slashes, a drive letter in capitals (and Git Bash's /c/… as C:/…), . and .. taken out, no slash at the end.
    static func normalize(_ path: String) -> String {
        var p = path.replacingOccurrences(of: "\\", with: "/")
        let chars = Array(p)
        if chars.count >= 2, chars[0] == "/", chars[1].isLetter, chars.count == 2 || chars[2] == "/" {
            p = chars[1].uppercased() + ":" + String(chars.dropFirst(2))
        }
        var prefix = ""
        if p.count >= 2, Array(p)[1] == ":" {
            prefix = Array(p)[0].uppercased() + ":"
            p = String(p.dropFirst(2))
        } else if p.hasPrefix("//") {
            prefix = "/"
            p = String(p.dropFirst(1))
        }
        let absolute = p.hasPrefix("/")
        var parts: [Substring] = []
        for c in p.split(separator: "/") {
            if c == "." { continue }
            if c == "..", let last = parts.last, last != ".." { parts.removeLast(); continue }
            if c == "..", absolute { continue }
            parts.append(c)
        }
        let body = parts.joined(separator: "/")
        return prefix + (absolute ? "/" : "") + body
    }

    static func isAbsolute(_ path: String) -> Bool {
        let p = path.replacingOccurrences(of: "\\", with: "/")
        return p.hasPrefix("/") || (p.count >= 2 && Array(p)[1] == ":")
    }

    /// `path`, relative to `base` when it isn't absolute.
    static func resolve(_ path: String, in base: String) -> String {
        normalize(isAbsolute(path) ? path : base + "/" + path)
    }

    static func same(_ a: String, _ b: String) -> Bool { normalize(a).lowercased() == normalize(b).lowercased() }

    /// `path` (absolute, or relative to `cwd`) relative to `root`, in forward slashes; "" for the root itself, nil outside.
    static func relative(_ path: String, cwd: String?, root: String) -> String? {
        let abs = resolve(path, in: cwd ?? root), r = normalize(root)
        if abs.lowercased() == r.lowercased() { return "" }
        let withSlash = r.hasSuffix("/") ? r : r + "/"
        guard abs.lowercased().hasPrefix(withSlash.lowercased()) else { return nil }
        return String(abs.dropFirst(withSlash.count))
    }

    /// `path` with the home folder as ~, for Claude (in forward slashes, as it reads them anywhere).
    static func abbreviate(_ path: String, home: String?) -> String {
        let p = normalize(path)
        guard let home, !home.isEmpty, let rel = relative(p, cwd: nil, root: home) else { return path }
        return rel.isEmpty ? "~" : "~/" + rel
    }
}

extension CoreSelfTest {
    static func windowsProjects(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        let env = WorkerLaunch.environment(name: "api", index: 2, env: ["DB": "postgres://localhost:${SOLANUM_PORT}/x", "P": "$SOLANUM_PORT", "Q": "%SOLANUM_PORT%",
                                                                         "R": "$SOLANUM_PORTS", "1bad": "x", "": "y"])
        check("windows projects: a worker's environment, the Lead's env expanded", env["SOLANUM_WORKER"] == "api" && env["SOLANUM_PORT"] == "41020"
              && env["DB"] == "postgres://localhost:41020/x" && env["P"] == "41020" && env["Q"] == "41020" && env["R"] == "$SOLANUM_PORTS" && env["1bad"] == nil
              && env.count == 7, "\(env)")
        let ps = WorkerLaunch.command(agent: "claude --permission-mode auto", prompt: "it's here", setup: "npm ci", sh: #"C:\Git\bin\sh.exe"#, shell: .powerShell)
        check("windows projects: a worker's command in PowerShell", ps == #"& 'C:\Git\bin\sh.exe' -c 'npm ci'; claude --permission-mode auto 'it''s here'"#, ps)
        let cmd = WorkerLaunch.command(agent: "claude", prompt: "say \"hi\"", setup: "", sh: nil, shell: .cmd)
        let posix = WorkerLaunch.command(agent: "claude", prompt: "it's", setup: "make", sh: nil, shell: .posix)
        check("windows projects: in cmd and a POSIX shell", cmd == #"claude "say ""hi""""# && posix == #"( make ); claude 'it'\''s'"#, cmd + " | " + posix)
        check("windows projects: paths normalized", ProjectPaths.normalize(#"c:\Users\me\.\a\..\b\"#) == "C:/Users/me/b" && ProjectPaths.normalize("/c/Users/me") == "C:/Users/me"
              && ProjectPaths.normalize("rel/./x/../y") == "rel/y", ProjectPaths.normalize(#"c:\Users\me\.\a\..\b\"#))
        check("windows projects: paths relative to a project's folder, case aside",
              ProjectPaths.relative(#"C:\Repo\src\a.swift"#, cwd: nil, root: "c:/repo") == "src/a.swift"
              && ProjectPaths.relative("src/b.swift", cwd: #"C:\Repo"#, root: #"C:\Repo\"#) == "src/b.swift"
              && ProjectPaths.relative(#"C:\Repo"#, cwd: nil, root: "C:/Repo") == ""
              && ProjectPaths.relative(#"C:\Repository\x"#, cwd: nil, root: "C:/Repo") == nil
              && ProjectPaths.relative(#"..\other\x"#, cwd: #"C:\Repo"#, root: "C:/Repo") == nil)
        check("windows projects: ~ for the home folder", ProjectPaths.abbreviate(#"C:\Users\me\Projects\x"#, home: #"C:\Users\me"#) == "~/Projects/x"
              && ProjectPaths.abbreviate(#"D:\x"#, home: #"C:\Users\me"#) == #"D:\x"#)
    }
}
