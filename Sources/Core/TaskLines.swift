import Foundation

// What an agent has left running, as the agents list shows it (one line each): a long path cut to its last part
// ("…/full1.txt", which says what it is, where "/private/tmp/claude-…" is cut off before it), and the same command
// started several times one line, "4× until grep …", with how long the first has run. Foundation only.

enum TaskLines {
    /// `command` with each long absolute path ("/private/tmp/a/b/full1.txt") cut to "…/full1.txt"; short ones ("/tmp/x",
    /// "~/p") stay.
    static func compact(_ command: String) -> String {
        guard let re = try? NSRegularExpression(pattern: #"(?<![\w.~])/(?:[^\s"'`;|&<>()/]+/){2,}([^\s"'`;|&<>()/]+)"#) else { return command }
        let ns = command as NSString
        var out = "", at = 0
        for m in re.matches(in: command, range: NSRange(location: 0, length: ns.length)) where m.range.length > 24 {
            out += ns.substring(with: NSRange(location: at, length: m.range.location - at)) + "…/" + ns.substring(with: m.range(at: 1))
            at = m.range.location + m.range.length
        }
        return out + ns.substring(from: at)
    }

    struct Line: Equatable {
        let text: String
        /// When the first of them started.
        let started: Date
        let count: Int

        /// "▸ 4× until grep … · 26m": how long, in whole minutes (the list redraws as they turn).
        func shown(now: Date = Date(), long: Bool = false) -> String {
            let s = max(0, Int(now.timeIntervalSince(started)))
            let ran = s < 60 ? (long ? "under a minute" : "<1m") : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h \(s % 3600 / 60)m"
            return "▸ " + (count > 1 ? "\(count)× " : "") + text + " · " + ran
        }
    }

    /// The commands (one line each) as lines: paths cut, the same one several times once, in the order first seen.
    static func group(_ tasks: [(command: String, started: Date)]) -> [Line] {
        var order: [String] = []
        var seen: [String: (started: Date, count: Int)] = [:]
        for t in tasks {
            let text = compact(t.command)
            if let s = seen[text] {
                seen[text] = (min(s.started, t.started), s.count + 1)
            } else {
                order.append(text)
                seen[text] = (t.started, 1)
            }
        }
        return order.map { Line(text: $0, started: seen[$0]!.started, count: seen[$0]!.count) }
    }
}
