import Foundation

// Where Codex keeps its conversations: ~/.codex/sessions/<y>/<m>/<d>/rollout-<when>-<id>.jsonl. Going back to an earlier
// message (Esc Esc) starts another file for the same one ("…-<id>_<its own id>.jsonl"), and /fork one for a new one: each
// says which file it goes on from, and how far into it ("history_base").
// Foundation only: Windows reads it too.

final class CodexFiles {
    /// Codex's folder (CODEX_HOME, else ~/.codex).
    let home: String
    private let fm = FileManager.default, lock = NSLock()
    /// The file each conversation's latest part is in, and what each is. (Asked for on several queues.)
    private var latest: [String: String] = [:], known: [String: (folder: String, forkedFrom: String?)] = [:]

    init(home: String) { self.home = home }

    private static var all: [String: CodexFiles] = [:]
    private static let allLock = NSLock()
    static func at(_ home: String) -> CodexFiles {
        allLock.lock()
        defer { allLock.unlock() }
        if let f = all[home] { return f }
        let f = CodexFiles(home: home)
        all[home] = f
        return f
    }

    /// When something was made, from its id (a UUID that starts with the time); nil for anything that isn't one.
    static func began(_ id: String) -> Date? {
        guard id.utf8.count == 36, id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        let hex = id.filter { $0 != "-" }.prefix(12)
        guard hex.count == 12, let ms = UInt64(hex, radix: 16) else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    /// A file's conversation, and its own id (the same, for its first), from its name.
    static func ids(file: String) -> (thread: String, part: String)? {
        guard file.hasPrefix("rollout-"), file.hasSuffix(".jsonl") else { return nil }
        // "rollout-2026-12-17T10-56-54-" first.
        let ids = file.dropFirst(28).dropLast(6).split(separator: "_").map(String.init)
        guard let thread = ids.first, let part = ids.last, ids.count <= 2, began(thread) != nil, began(part) != nil else { return nil }
        return (thread, part)
    }

    /// The days' folders, latest first, from `since` on.
    private func days(since: Date? = nil) -> [String] {
        func numbered(_ dir: String) -> [String] { ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { !$0.isEmpty && $0.allSatisfy(\.isNumber) }.sorted(by: >) }
        var first = ""
        if let since {
            // (A day early: whose midnight it goes by doesn't matter then.)
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy/MM/dd"
            first = f.string(from: since.addingTimeInterval(-86_400))
        }
        var found: [String] = []
        for y in numbered(home + "/sessions") where first.isEmpty || y >= first.prefix(4) {
            for m in numbered(home + "/sessions/" + y) where first.isEmpty || y + "/" + m >= first.prefix(7) {
                for d in numbered(home + "/sessions/" + y + "/" + m) where first.isEmpty || y + "/" + m + "/" + d >= first {
                    found.append(home + "/sessions/" + y + "/" + m + "/" + d)
                }
                // Lately is all that's asked for with no start.
                if since == nil, found.count >= 3 { return Array(found.prefix(3)) }
            }
        }
        return found
    }

    private func files(in day: String, matching id: String? = nil) -> [(thread: String, part: String, path: String)] {
        ((try? fm.contentsOfDirectory(atPath: day)) ?? []).compactMap { n in
            // Most files belong to unrelated chats. Avoid parsing their UUIDs on each poll.
            if let id, !n.contains(id) { return nil }
            return Self.ids(file: n).map { ($0.thread, $0.part, day + "/" + n) }
        }
    }

    /// The file a conversation's latest part is in: looked for since it was begun, then (asked again) only lately.
    func path(_ thread: String) -> String? {
        guard let began = Self.began(thread) else { return nil }
        lock.lock()
        let cached = latest[thread]
        lock.unlock()
        let had = cached.flatMap { fm.fileExists(atPath: $0) ? $0 : nil }
        // (A part's id starts with when it was made, so the greatest is the latest; the first is the conversation's own.)
        let found = days(since: had == nil ? began : nil).flatMap { files(in: $0, matching: thread) }.filter { $0.thread == thread }.max { $0.part < $1.part }?.path
        let best = [had, found].compactMap { $0 }.max { (Self.part($0)) < (Self.part($1)) }
        lock.lock()
        if cached != best { known[thread] = nil }
        latest[thread] = best
        lock.unlock()
        return best
    }

    private static func part(_ path: String) -> String { ids(file: String(path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last ?? ""))?.part ?? "" }

    /// What to read for the conversation in `path`, oldest first: the files it goes on from, each up to where it left it,
    /// then itself, as far as it goes (nil).
    func parts(_ path: String) -> [(path: String, upTo: UInt64?)] {
        var parts: [(path: String, upTo: UInt64?)] = [(path, nil)], at = path
        while parts.count < 200, let base = meta(at)?["history_base"] as? [String: Any], let id = base["thread_id"] as? String,
              let end = (base["end_byte_offset"] as? NSNumber)?.uint64Value, let began = Self.began(id),
              let from = days(since: began).flatMap({ files(in: $0, matching: id) }).first(where: { $0.part == id })?.path, !parts.contains(where: { $0.path == from }) {
            parts.insert((from, end), at: 0)
            at = from
        }
        return parts
    }

    /// A file's first record: what the conversation is.
    private func meta(_ path: String) -> [String: Any]? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        // (It holds the whole of Codex's instructions too.)
        var head = Data()
        while head.count < 1 << 22, let more = try? h.read(upToCount: 1 << 17), !more.isEmpty {
            head.append(more)
            if more.contains(10) { break }
        }
        return (try? JSONSerialization.jsonObject(with: Data(head.prefix { $0 != 10 }))).flatMap { ($0 as? [String: Any])?["payload"] as? [String: Any] }
    }

    /// The folder a conversation works in; nil when it has no file (nothing's been said in it).
    func folder(_ thread: String) -> String? { about(thread)?.folder }

    /// The conversation it's a fork of, if it is one.
    func forked(_ thread: String) -> String? { about(thread)?.forkedFrom }

    private func about(_ thread: String) -> (folder: String, forkedFrom: String?)? {
        lock.lock()
        let had = known[thread]
        lock.unlock()
        if let had { return had }
        guard let m = path(thread).flatMap(meta), let cwd = m["cwd"] as? String else { return nil }
        let a = (folder: cwd, forkedFrom: m["forked_from_id"] as? String)
        lock.lock()
        known[thread] = a
        lock.unlock()
        return a
    }

    /// The conversations of the last few days, latest first.
    func recent() -> [String] {
        var seen = Set<String>()
        return days().flatMap { files(in: $0) }.map(\.thread).filter { seen.insert($0).inserted }.sorted(by: >)
    }

    /// The conversations that have names, latest first, as Codex keeps them (session_index.jsonl: a line each time one's named).
    func named() -> [CodexScreen.Thread] { CodexScreen.threads(index: fm.contents(atPath: home + "/session_index.jsonl") ?? Data()) }
}

/// Codex reports percent used. Its terminal warnings show the complement.
struct CodexLimit: Equatable {
    let label: String
    let remaining: Int
    let reset: Date?

    static func read(_ payload: [String: Any]) -> [CodexLimit] {
        guard let limits = payload["rate_limits"] as? [String: Any],
              (limits["limit_id"] as? String ?? "codex") == "codex" else { return [] }
        return ["primary", "secondary"].compactMap { key in
            guard let window = limits[key] as? [String: Any],
                  let minutes = (window["window_minutes"] as? NSNumber)?.intValue, minutes > 0,
                  let used = (window["used_percent"] as? NSNumber)?.doubleValue, used.isFinite else { return nil }
            let label: String
            switch minutes {
            case 10080: label = "Week"
            case 40320, 43200, 44640: label = "Month"
            case _ where minutes % 1440 == 0: label = "\(minutes / 1440)d"
            case _ where minutes % 60 == 0: label = "\(minutes / 60)h"
            default: label = "\(minutes)m"
            }
            let reset = (window["resets_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            return CodexLimit(label: label, remaining: 100 - Int(min(100, max(0, used)).rounded()), reset: reset)
        }
    }
}

/// Code panels need earlier replies even after a restart or a fork. Keep just
/// the fenced snippets and the start of each turn for rollback, off the UI queue.
struct CodexCodeIndex {
    private(set) var path = ""
    private var offset: UInt64 = 0
    private var partial = Data()
    private var skipping = false
    private static let eventTag = Data(#""event_msg""#.utf8)
    private static let metaTag = Data(#""session_meta""#.utf8)

    private static func needed(_ line: Data) -> Bool {
        let head = line.prefix(512)
        return head.range(of: eventTag) != nil || head.range(of: metaTag) != nil
    }
    private var reader = CodexReader()
    private struct Turn {
        let blockStart: Int
        let prompt: String
        var reply: String?
    }
    private var turns: [Turn] = []
    var lastExchange: (prompt: String?, reply: String?)? {
        guard let last = turns.last else { return nil }
        return (last.prompt.isEmpty ? nil : last.prompt, last.reply)
    }
    private(set) var blocks: [String] = []
    private(set) var limits: [CodexLimit] = []
    private var revision = UUID()
    var signature: String { revision.uuidString }

    mutating func update(_ files: CodexFiles, path next: String) {
        guard let h = FileHandle(forReadingAtPath: next) else { return }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd() else { return }
        if path != next || size < offset {
            self = CodexCodeIndex()
            for part in files.parts(next).dropLast() {
                guard let base = FileHandle(forReadingAtPath: part.path), let end = part.upTo else { return }
                defer { try? base.close() }
                guard consume(base, bytes: end) == end else { return }
            }
            path = next
        }
        guard size > offset, (try? h.seek(toOffset: offset)) != nil else { return }
        let count = consume(h, bytes: size - offset)
        offset += count
    }

    private mutating func consume(_ h: FileHandle, bytes: UInt64) -> UInt64 {
        var left = bytes
        while left > 0, let data = try? h.read(upToCount: Int(min(left, 1 << 20))), !data.isEmpty {
            left -= UInt64(data.count)
            var start = data.startIndex
            while let end = data[start...].firstIndex(of: 10) {
                let chunk = data[start..<end]
                start = end + 1
                if skipping { skipping = false; continue }
                let line: Data
                if partial.isEmpty {
                    line = chunk
                } else {
                    partial.append(chunk)
                    line = partial
                    partial = Data()
                }
                guard Self.needed(line), let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                if let payload = record["payload"] as? [String: Any], payload["type"] as? String == "token_count" {
                    let latest = CodexLimit.read(payload)
                    if !latest.isEmpty { limits = latest }
                    continue
                }
                for event in reader.read(record, codeOnly: true) {
                    switch event {
                    case .user(_, let text, _):
                        turns.append(Turn(blockStart: blocks.count, prompt: ClaudeTranscript.summary(text, limit: 80)))
                    case .assistant(_, let text):
                        if !turns.isEmpty { turns[turns.count - 1].reply = ClaudeTranscript.summary(text) }
                        let code = ClaudeTranscript.fencedCode(text)
                        if !code.isEmpty { blocks += code; revision = UUID() }
                    case .rewound(let n):
                        revision = UUID()
                        for _ in 0..<min(max(0, n), turns.count) { blocks.removeSubrange(turns.removeLast().blockStart...) }
                    default: break
                    }
                }
            }
            // The next read scans only new bytes. Discard even an unfinished
            // tool result or image once its record type is known.
            if !skipping && start < data.endIndex {
                partial.append(data[start...])
                if partial.count >= 512 && !Self.needed(partial) {
                    partial = Data()
                    skipping = true
                }
            }
        }
        return bytes - left
    }
}
