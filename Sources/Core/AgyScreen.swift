import Foundation

// What Antigravity (agy) shows on its screen, read for the chat: its busy line, what's queued, its questions as cards, its
// mode and model; and where it keeps its conversations (AgyFiles). Its box is as Claude Code's ("> " between two lines
// across), so ChatLog.promptBox reads it. Foundation only: Windows reads it too.

enum AgyScreen {
    /// Its busy line: a turning braille glyph, then what it's doing ("⣾  Running command... 4s" → "Running command… 4s").
    static func busy(_ rows: [String]) -> String? {
        rows.last { r in
            let t = r.drop { $0 == " " }
            guard let c = t.unicodeScalars.first, (0x2801...0x28FF).contains(c.value) else { return false }
            return t.dropFirst().first == " "
        }.map { r in
            String(r.drop { $0 == " " }.dropFirst()).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "...", with: "…")
        }
    }

    /// What's waiting for it to finish, as it lists them over its box ("▸ also say hi (alt+m to send immediately)").
    static func queued(_ rows: [String]) -> [String] {
        rows.compactMap { r in
            guard r.hasPrefix("▸ "), let tail = r.range(of: " (alt+m to send immediately)", options: .backwards) else { return nil }
            return String(r[r.index(r.startIndex, offsetBy: 2)..<tail.lowerBound])
        }
    }

    /// Its footer, under its box: "accept-edits · Gemini 4 Hydrogen · medium" → its mode ("acceptEdits", as Claude Code's are
    /// named: "auto", "plan", "default") and its model.
    static func footer(_ rows: [String]) -> (mode: String, model: String)? {
        for r in rows.reversed() {
            let parts = r.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2, let first = parts.first?.split(separator: " ").last.map(String.init) else { continue }
            let modes = ["accept-edits": "acceptEdits", "auto": "auto", "plan": "plan", "default": "default", "ask": "default"]
            guard let mode = modes[first] else { continue }
            return (mode, parts[1])
        }
        return nil
    }

    /// Its question for a card: a permission it asks for ("Requesting permission for: git push / Run this command?"), or a
    /// menu of its own (/model's "Switch Model").
    static func question(_ rows: [String]) -> ChatAsk.Question? {
        // (A menu without numbers marks its choice with ">", where Claude Code's has "❯".)
        let rows = ChatLog.question(rows) != nil ? rows : rows.map { $0.hasPrefix("> ") && $0.count > 2 ? "❯" + $0.dropFirst() : $0 }
        guard let read = ChatAsk.question(rows) else { return nil }
        var q = read.question
        var lines: [String] = [], blank = 0
        for r in rows[..<read.start].reversed() {
            let t = r.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { blank += 1; continue }
            // (A line across ends it; a short one is its search field's.)
            if t.allSatisfy({ $0 == "─" }) { if t.count >= 40 { break } else { continue } }
            if !lines.isEmpty && blank > 1 { break }
            if !lines.isEmpty, blank == 1 { lines.insert("", at: 0) }
            lines.insert(t, at: 0)
            blank = 0
        }
        q.text = lines.filter { !$0.isEmpty }
        if let ask = lines.firstIndex(of: "Requesting permission for:") {
            q.kind = .permission
            let title = lines.last { $0.hasSuffix("?") } ?? ""
            q.title = title
            q.action = title.lowercased().contains("command") ? "run a command" : title.lowercased().contains("edit") ? "edit a file" : nil
            q.code = [lines[(ask + 1)...].prefix { !$0.isEmpty && $0 != title }.joined(separator: " ")].filter { !$0.isEmpty }
            if q.action == nil, !title.isEmpty { q.action = String(title.dropLast()).prefix(1).lowercased() + String(title.dropLast()).dropFirst() }
        } else if q.title.isEmpty, let first = lines.first {
            q.kind = .choice
            q.title = first
        }
        return q
    }

    /// The conversation's title in its window's: "⚑ 1 needs you · Antigravity CLI · Git Log Command" → "Git Log Command".
    static func name(inTitle title: String?) -> String? {
        guard let t = title, let r = t.range(of: "Antigravity CLI · ") else { return nil }
        let n = t[r.upperBound...].trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? nil : n
    }
}

/// Where Antigravity keeps its conversations, under its folder (~/.gemini/antigravity-cli).
struct AgyFiles {
    let home: String

    static func isID(_ s: String) -> Bool { s.utf8.count == 36 && s.allSatisfy { $0.isHexDigit || $0 == "-" } }

    /// A conversation's log (there once something's been said in it).
    func log(_ id: String) -> String { home + "/brain/" + id + "/.system_generated/logs/transcript_full.jsonl" }

    /// The conversation a folder last had, as Antigravity keeps it (to continue with -c).
    func latest(in folder: String) -> String? {
        guard let d = FileManager.default.contents(atPath: home + "/cache/last_conversations.json"),
              let all = (try? JSONSerialization.jsonObject(with: d)) as? [String: String] else { return nil }
        let key = FilePlaces.key(folder)
        return all.first { FilePlaces.key($0.key) == key }?.value
    }

    /// Each conversation's title, as its window's title shows it.
    func titles() -> [String: String] {
        guard let d = FileManager.default.contents(atPath: home + "/cache/conversation_metadata.json"),
              let all = ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["conversations"] as? [String: [String: Any]] else { return [:] }
        var out: [String: String] = [:]
        for (id, c) in all { if let t = (c["summary"] as? [String: Any])?["Title"] as? String { out[id] = t } }
        return out
    }

    /// The one a running Antigravity is on: the conversation it has open (`open`, where that can be seen: none open is a new
    /// one, nothing said in it yet), else the one its title names, else its folder's latest.
    func pick(open: [String]?, title: String?, folder: String) -> String? {
        let mine = (open ?? []).filter(Self.isID)
        if mine.count == 1 { return mine[0] }
        if open != nil, mine.isEmpty { return nil }
        if let name = AgyScreen.name(inTitle: title) {
            let named = titles().filter { $0.value == name }.map(\.key)
            if let id = named.first(where: { mine.isEmpty || mine.contains($0) }) { return id }
        }
        if let latest = latest(in: folder), mine.isEmpty || mine.contains(latest) { return latest }
        return mine.max()
    }
}
