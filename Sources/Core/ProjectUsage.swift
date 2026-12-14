import Foundation

// Usage: the tokens each worker's Claude Code session has used, counted from its transcript as it grows (each message
// once, though Claude Code logs a message's parts on lines of their own), and a project's optional budget: Solanum
// tells the Lead when its workers have used 80% of it, and at 100% tells each one still working to commit what it has
// and stop, then interrupts those that don't. Foundation only: Windows reads it too.

enum ProjectUsage {
    struct Tokens: Equatable {
        /// Input not from the cache, input written to the cache, input read from it, and output.
        var input = 0
        var cacheWrite = 0
        var cacheRead = 0
        var output = 0

        /// All the input read (each turn reads the conversation again, mostly from the cache).
        var read: Int { input + cacheWrite + cacheRead }
        /// Read and written: what a budget counts, as project_status shows it.
        var total: Int { read + output }

        static func + (a: Tokens, b: Tokens) -> Tokens {
            Tokens(input: a.input + b.input, cacheWrite: a.cacheWrite + b.cacheWrite, cacheRead: a.cacheRead + b.cacheRead, output: a.output + b.output)
        }

        static func - (a: Tokens, b: Tokens) -> Tokens {
            Tokens(input: a.input - b.input, cacheWrite: a.cacheWrite - b.cacheWrite, cacheRead: a.cacheRead - b.cacheRead, output: a.output - b.output)
        }
    }

    /// Counts a transcript's tokens as it's appended to: feed it the bytes after `offset` each time.
    struct Counter {
        /// How far into the transcript it has read.
        var offset: UInt64 = 0
        private(set) var sum = Tokens()
        /// The context the last message had.
        private(set) var context = 0
        private var partial = Data()
        private var byID: [String: Tokens] = [:]
        private var n = 0

        init() {}

        mutating func feed(_ data: Data) {
            offset += UInt64(data.count)
            var bytes = partial + data
            // A line not finished yet waits for the rest.
            if let nl = bytes.lastIndex(of: 10) {
                partial = Data(bytes[(nl + 1)...])
                bytes = Data(bytes[bytes.startIndex...nl])
            } else {
                partial = bytes
                return
            }
            for raw in bytes.split(separator: 10) {
                guard raw.count > 20, raw.contains(UInt8(ascii: "u")),
                      let record = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any],
                      record["type"] as? String == "assistant", record["isSidechain"] as? Bool != true,
                      let message = record["message"] as? [String: Any], let u = message["usage"] as? [String: Any] else { continue }
                func int(_ k: String) -> Int { (u[k] as? NSNumber)?.intValue ?? 0 }
                n += 1
                let id = message["id"] as? String ?? "#\(n)"
                let t = Tokens(input: int("input_tokens"), cacheWrite: int("cache_creation_input_tokens"), cacheRead: int("cache_read_input_tokens"), output: int("output_tokens"))
                sum = sum - (byID[id] ?? Tokens()) + t
                byID[id] = t
                context = t.read + t.output
            }
        }

        /// The transcript was replaced (a shorter file): counting starts again.
        mutating func reset() { self = Counter() }
    }

    /// Where a project stands against its budget.
    enum Level: Int, Comparable {
        case under = 0, warned, spent
        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    static let warnAt = 0.8

    static func level(used: Int, budget: Int) -> Level {
        guard budget > 0 else { return .under }
        let f = Double(used) / Double(budget)
        return f >= 1 ? .spent : f >= warnAt ? .warned : .under
    }

    /// What the Lead's told as the workers pass 80% of the budget.
    static func warning(used: Int, budget: Int, top: [(name: String, tokens: Int)]) -> String {
        let pct = Int((Double(used) / Double(max(1, budget)) * 100).rounded())
        var s = "[Solanum] Your workers have used \(ProjectReports.tokens(used)) of the project's \(ProjectReports.tokens(budget))-token budget (\(pct)%)"
        if !top.isEmpty { s += ": " + top.map { "\($0.name) \(ProjectReports.tokens($0.tokens))" }.joined(separator: ", ") }
        return s + ". At 100% Solanum tells those still working to commit and stop, then interrupts them. To give them more, project_settings with a higher budget_tokens."
    }

    /// What the Lead's told when it's spent.
    static func spentNote(used: Int, budget: Int, stopping: [String]) -> String {
        var s = "[Solanum] Your workers have used the project's whole budget: \(ProjectReports.tokens(used)) of \(ProjectReports.tokens(budget)) tokens."
        if stopping.isEmpty { s += " None was working." } else {
            s += " Told \(stopping.joined(separator: ", ")) to commit what \(stopping.count == 1 ? "it has" : "they have") and stop; \(stopping.count == 1 ? "it's" : "they're") interrupted in \(Int(graceSeconds / 60)) min if still working."
        }
        return s + " New workers won't start until it is raised (project_settings' budget_tokens)."
    }

    /// What a worker still working is told when the budget's spent.
    static let stopMessage = "[Solanum] The project's token budget is spent. Stop now: commit what you have that works (with a message saying what's done and what isn't), then end your turn with a short summary. The Lead decides what's next."

    /// How long workers told to stop have before they're interrupted.
    static let graceSeconds: TimeInterval = 120

    /// "1.2M tokens (900k read, 300k written)".
    static func describe(_ t: Tokens) -> String {
        "\(ProjectReports.tokens(t.total)) tokens (\(ProjectReports.tokens(t.read)) read, \(ProjectReports.tokens(t.output)) written)"
    }
}
