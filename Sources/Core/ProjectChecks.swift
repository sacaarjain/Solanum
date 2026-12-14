import Foundation

// Checked merges: a project can have a checks command (start_workers' or propose_plan's checks, remembered in the
// project), which Solanum runs in a worker's folder each time the worker finishes a turn, one worker at a time per
// project, before its report goes to the Lead. The report says how they went as a fact ("Checks passed ✓ (2 min)", or
// how they failed and the end of their output), and merge_worker won't merge a branch whose checks failed, are still
// running, or ran on an older commit, unless forced. Foundation only: Windows reads it too.

enum ProjectChecks {
    /// How a worker's checks went, the last time they ran.
    enum State: Equatable {
        case queued
        case running(since: Date)
        /// `commit`: the worker's HEAD when they ran.
        case passed(seconds: TimeInterval, commit: String, log: String)
        case failed(seconds: TimeInterval, commit: String, exit: Int32, tail: String, log: String)

        var finished: Bool {
            switch self {
            case .passed, .failed: return true
            default: return false
            }
        }

        var commit: String? {
            switch self {
            case .passed(_, let c, _), .failed(_, let c, _, _, _): return c
            default: return nil
            }
        }
    }

    /// The longest checks are let run before they're stopped and counted as failed.
    static let timeout: TimeInterval = 30 * 60

    /// "38 s", "2 min", "1 h 5 min".
    static func short(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        if s < 60 { return "\(s) s" }
        let m = s / 60
        return m < 60 ? "\(m) min" : "\(m / 60) h \(m % 60) min"
    }

    /// The end of a command's output, for Claude: colour codes and carriage-return redraws taken out, blank lines at the
    /// end dropped, at most `lines` lines of at most 300 characters.
    static func tail(_ output: String, lines: Int = 25) -> String {
        var clean = ""
        var esc = false, csi = false
        for ch in output {
            if esc {
                esc = false
                if ch == "[" { csi = true }
                continue
            }
            if csi {
                if let a = ch.asciiValue, a >= 0x40, a <= 0x7E { csi = false }
                continue
            }
            if ch == "\u{1B}" { esc = true; continue }
            clean.append(ch)
        }
        var kept = Self.lines(clean, redraws: true).map { line -> String in
            // Spaces at a line's end go.
            var l = Substring(line)
            while let c = l.last, c == " " || c == "\t" { l = l.dropLast() }
            return l.count > 300 ? String(l.prefix(300)) + "…" : String(l)
        }
        while let l = kept.last, l.trimmingCharacters(in: .whitespaces).isEmpty { kept.removeLast() }
        let shown = kept.suffix(lines).joined(separator: "\n")
        return kept.count > lines ? "[…]\n" + shown : shown
    }

    /// A few words for project_status.
    static func brief(_ s: State) -> String {
        switch s {
        case .queued: return "checks waiting their turn"
        case .running(let since): return "checks running (\(short(Date().timeIntervalSince(since))) so far)"
        case .passed(_, let c, _): return "checks passed ✓ on \(c)"
        case .failed(_, let c, let exit, _, _): return "checks FAILED ✗ on \(c) (exit \(exit))"
        }
    }

    /// `text`'s lines, split by Unicode scalars (to Swift \r\n is one Character, which a split on "\n" misses, and
    /// Foundation's splitting differs between systems), \r\n or \n ending one. `redraws`: a lone \r starts its line
    /// again, as a terminal draws progress; otherwise it's kept.
    static func lines(_ text: String, redraws: Bool = false) -> [String] {
        let sc = Array(text.unicodeScalars)
        var out: [String] = []
        var cur = String.UnicodeScalarView()
        for (i, c) in sc.enumerated() {
            if c == "\n" {
                out.append(String(cur))
                cur = String.UnicodeScalarView()
            } else if c == "\r", i + 1 < sc.count, sc[i + 1] == "\n" {
                continue
            } else if c == "\r", redraws {
                if i + 1 < sc.count { cur = String.UnicodeScalarView() }
            } else {
                cur.append(c)
            }
        }
        out.append(String(cur))
        return out
    }

    /// The line in a worker's report, as a fact.
    static func reportLine(_ s: State, command: String) -> String {
        switch s {
        case .queued: return "Checks (\(command)): waiting for another worker's to finish."
        case .running(let since): return "Checks (\(command)): still running (\(short(Date().timeIntervalSince(since))) so far)."
        case .passed(let t, let c, _): return "Checks passed ✓ (\(short(t)), on \(c)): \(command)"
        case .failed(let t, let c, let exit, let tail, let log):
            let why = exit == 124 ? "stopped after \(short(timeout))" : "exit \(exit)"
            var out = "Checks FAILED ✗ (\(why), \(short(t)), on \(c)): \(command)"
            if !tail.isEmpty { out += "\nThe end of their output:\n" + tail.split(separator: "\n", omittingEmptySubsequences: false).map { "    " + $0 }.joined(separator: "\n") }
            out += "\n(All of it: \(log))"
            return out
        }
    }

    /// What merge_worker makes of a worker's checks: nil when it may merge, else why not.
    enum Gate: Equatable {
        case running
        case failed
        /// They ran on another commit than the branch is at now (they're being run again).
        case stale(String)
        /// None have run (the project got its checks after this worker's last turn).
        case notRun
    }

    static func gate(_ s: State?, head: String) -> Gate? {
        guard let s else { return .notRun }
        switch s {
        case .queued, .running: return .running
        case .passed(_, let c, _): return c == head ? nil : .stale(c)
        case .failed(_, let c, _, _, _): return c == head ? .failed : .stale(c)
        }
    }

    /// The checks command run in a worker's folder: its environment exported first, as its Claude Code had it, and stopped
    /// after `timeout` (exit 124).
    static func script(_ command: String, name: String, index: Int, env: [String: String], timeout: TimeInterval = timeout) -> String {
        let run = ProjectTools.launch("( " + command + " )", name: name, index: index, env: env, setup: "")
        // A watchdog stops the whole group if it runs too long. The shell's own messages about its jobs ("[1] Done …")
        // go nowhere; the command's go where this script's output goes.
        return "set -m; exec 3>&2 2>/dev/null; ( \(run) ) 2>&3 & pid=$!; ( sleep \(Int(timeout)); kill -TERM -$pid 2>/dev/null; sleep 5; kill -KILL -$pid 2>/dev/null ) >/dev/null 2>&1 & dog=$!; "
            + "wait $pid; s=$?; kill $dog 2>/dev/null; [ $s -eq 143 ] || [ $s -eq 137 ] && s=124; exit $s"
    }
}
