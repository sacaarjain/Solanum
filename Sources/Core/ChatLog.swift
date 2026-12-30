import Foundation

// The chat view of a Claude Code session (ChatView.swift draws it): its transcript (~/.claude/projects/<folder>/
// <session>.jsonl) read as a conversation. Your prompts; Claude's messages; its tool calls between them gathered into one
// line ("Read 3 files, edited 2, ran a command"), each call with what it was on and how it went; a worker's brief and
// Solanum's reports to a Lead set apart. Fed the file's lines as they're written, so it follows the session live.
// Codex's (~/.codex/sessions/…/rollout-….jsonl) is read too, by CodexReader, into the same conversation.
// Foundation only: Windows reads it too.

struct ChatTool: Equatable {
    let id: String
    let name: String
    /// What it was on, in a few words ("Edit Core/a.swift", "Bash: Run the tests").
    let summary: String
    /// Lines added and removed, for an edit.
    var added = 0
    var removed = 0
    /// Its result (cut short), once it's back.
    var result: String?
    var failed = false
    /// The workers it was on, for Solanum's tools about one (tell_worker…), and start_workers.
    var workers: [String] = []
    /// What it did to them ("Told"), before their names.
    var verb = ""
    /// settle_questions: a few words of each question it checks off, nil for all; none for any other tool.
    var settles: [String]? = []

    static func workers(_ name: String, _ input: [String: Any]) -> [String] {
        guard let tool = ClaudeTranscript.solanumTool(name), ClaudeTranscript.workerVerbs[tool] != nil else { return [] }
        if tool == "start_workers" { return (input["workers"] as? [[String: Any]] ?? []).compactMap { ($0["name"] as? String).flatMap(ProjectTools.cleanName) } }
        guard let n = input["name"] as? String, !n.isEmpty, n.lowercased() != "lead" else { return [] }
        return [n]
    }
}

/// A Lead's proposed split (propose_plan), shown as a card to start with a click.
struct ChatPlan: Equatable {
    struct Worker: Equatable {
        let name: String
        let task: String
        let files: [String]
        /// Why it's a worker of its own, in a few words (else the task's first sentence).
        var why = ""
        /// What the Lead knows of its part, and the code it should read first (start_workers' context, read_first).
        var context = ""
        var readFirst: [ReadFirst] = []
        /// Its own worktree (true) or the Lead's folder (false), over the plan's `worktrees`; nil, as the plan says.
        var worktree: Bool?
        /// A folder that's there already, which it works in (ProjectFolders).
        var folder = ""
    }
    struct ReadFirst: Equatable {
        let path: String
        var lines = ""
        var why = ""
    }
    /// Its tool call's id.
    let id: String
    let summary: String
    let workers: [Worker]
    let keep: String
    /// What the Lead hands every worker (see ProjectTools.handoffProperty).
    let handoff: String
    let worktrees: Bool
    /// You've answered since (in words, or with its buttons): no buttons any more.
    var answered = false

    init(id: String, input: [String: Any]) {
        self.id = id
        summary = input["summary"] as? String ?? ""
        workers = (input["workers"] as? [[String: Any]] ?? []).compactMap { w in
            guard let name = w["name"] as? String else { return nil }
            let reads = (w["read_first"] as? [[String: Any]] ?? []).compactMap { r -> ReadFirst? in
                guard let p = r["path"] as? String else { return nil }
                return ReadFirst(path: p, lines: r["lines"] as? String ?? (r["lines"] as? NSNumber)?.stringValue ?? "", why: r["why"] as? String ?? "")
            }
            return Worker(name: ProjectTools.cleanName(name) ?? name, task: w["task"] as? String ?? "", files: w["files"] as? [String] ?? [],
                          why: (w["why"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                          context: (w["context"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines), readFirst: reads,
                          worktree: w["worktree"] as? Bool,
                          folder: (w["folder"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
        keep = (input["keep"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        handoff = (input["handoff"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        worktrees = input["worktrees"] as? Bool ?? true
    }

    /// Whether `w` gets a worktree of its own: its own say, else the plan's.
    func ownWorktree(_ w: Worker) -> Bool { w.worktree ?? worktrees }

    /// start_workers' arguments for it.
    var startArguments: [String: Any] {
        ["worktrees": worktrees, "handoff": handoff, "workers": workers.map { w -> [String: Any] in
            var d: [String: Any] = ["name": w.name, "task": w.task]
            if !w.files.isEmpty { d["files"] = w.files }
            if let own = w.worktree { d["worktree"] = own }
            if !w.folder.isEmpty { d["folder"] = w.folder }
            if !w.context.isEmpty { d["context"] = w.context }
            if !w.readFirst.isEmpty {
                d["read_first"] = w.readFirst.map { r -> [String: Any] in
                    var o: [String: Any] = ["path": r.path]
                    if !r.lines.isEmpty { o["lines"] = r.lines }
                    if !r.why.isEmpty { o["why"] = r.why }
                    return o
                }
            }
            return d
        }]
    }
}

struct ChatItem: Equatable {
    enum Kind: Equatable {
        case user(String)
        case assistant(String)
        case tools([ChatTool])
        /// A worker's first prompt: its task, from the Lead.
        case brief(String)
        /// Solanum's reports to a Lead ("[Solanum] …"), or a message from the Lead to a worker ("[From the Lead] …").
        case solanum(String)
        /// "Interrupted", "Conversation compacted".
        case notice(String)
        /// What a command run in Claude Code printed ("Reconnected to solanum."), under it.
        case output(String)
        case plan(ChatPlan)
        /// The user started a plan from its card: its workers.
        case started([String])
    }
    let id: String
    var kind: Kind
}

final class ChatLog {
    private(set) var items: [ChatItem] = []
    /// Bumped whenever items change, for the view to know.
    private(set) var version = 0
    /// Where each tool call is (item, call), to put its result in.
    private var toolAt: [String: (Int, Int)] = [:]
    /// A line cut off at the end of what was read, finished by the next read.
    private var partial = Data()
    private var sawPrompt = false
    /// The session is a worker's: its first prompt is its brief.
    var isWorker = false
    /// The model Claude's latest message came from ("claude-opus-5-5").
    private(set) var model: String?
    /// The record being read's parent, and each of your messages' (by item id): a message with the same parent as an
    /// earlier one of yours was sent in its place (Esc and sent again, or rewound to), which goes, with what came after it.
    private var recordParent: String?
    private var userParent: [String: String] = [:]
    /// Every parent one of your messages has had, and whether a plan's unanswered: without one, a prompt has no need to
    /// go through every item (which, for each prompt, adds up in a long session).
    private var parentsSeen = Set<String>()
    private var planWaiting = false
    /// The records read, by a hash of their id: compacting, Claude Code can write the latest of them again after its summary.
    private var seen = Set<Int>()
    /// The notice of a compaction you asked for, until the /compact that did, which is written after it.
    private var askedCompact: String?

    /// Everything from item `i` on taken out (a branch of the conversation left behind).
    private func truncate(at i: Int) {
        guard items.indices.contains(i) else { return }
        for item in items[i...] { userParent[item.id] = nil; images[item.id] = nil; summaries[item.id] = nil; withdrawn.remove(item.id) }
        items.removeSubrange(i...)
        if let q = questionsFrom, q > i { questionsFrom = i }
        toolAt = toolAt.filter { $0.value.0 < i }
    }

    /// Your messages Claude Code put back in its box (stopped before it answered), by item id.
    private(set) var withdrawn = Set<String>()
    /// The pictures sent with your messages (by item id), as their files' bytes (PNG, JPEG…), in order.
    private(set) var images: [String: [Data]] = [:]
    /// What Claude Code kept of the conversation when it compacted it, by the "Conversation compacted" notice's id: the
    /// summary it carries on with, sent as a message of yours but not one (the chat shows it as a card that opens).
    private(set) var summaries: [String: String] = [:]
    /// Messages you've sent while Claude works that it hasn't taken yet (Claude Code's queue, oldest first).
    private(set) var queued: [String] = []
    /// The side questions (/btw) of the thread last written, and their answers (they're no part of the conversation).
    private(set) var sideAnswers: [(question: String, answer: String)] = []

    /// Since when a question stays until it's settled (ChatQuestions.Closed.since), and the first item from then: records
    /// with no time count as after it. And only once Claude's been told of the tool that settles them: without Solanum's
    /// server it can't say one's answered, so your next message is the end of them.
    private let questionsSince: String?
    private var settlesQuestions = false
    private(set) var questionsFrom: Int?

    init(isWorker: Bool = false, questionsSince: String? = nil) {
        self.isWorker = isWorker
        self.questionsSince = questionsSince
    }

    /// More of the file, as it's written.
    func feed(_ data: Data) {
        // Process complete chunks in place and grow a split record without
        // copying its entire prefix for each read of a large attachment.
        var buf: Data
        if partial.isEmpty {
            buf = data
        } else {
            partial.append(data)
            guard data.contains(10) else { return }
            buf = partial
            partial = Data()
        }
        if let lastNewline = buf.lastIndex(of: 10) {
            // Copied: a slice, even an empty one, keeps all that was read (a whole transcript) in memory with it.
            partial = Data(buf[(lastNewline + 1)...])
            buf = buf[..<lastNewline]
        } else {
            partial = buf
            return
        }
        var changed = false
        for raw in buf.split(separator: 10) where !raw.isEmpty {
            guard let record = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any] else { continue }
            if take(record) { changed = true }
        }
        if changed { version += 1 }
    }

    /// The conversation is Codex's, and what reads it.
    private var codex: CodexReader?
    /// The conversation is Antigravity's, and what reads it.
    private var agy: AgyReader?
    /// The conversation's room used and the plan's limits, where its records say (Codex's do).
    private(set) var recordedUsage: Usage?

    /// What one of Codex's records said, into the conversation. Whether it changed it.
    private func apply(_ e: CodexReader.Event) -> Bool {
        switch e {
        case .user(let id, let text, let pictures):
            let data = pictures.compactMap { p -> Data? in
                switch p {
                case .data(let d): return d
                case .file(let path): return FileManager.default.contents(atPath: path)
                }
            }
            if !data.isEmpty { images[id] = data }
            // A message of pictures alone has no words to show, but is one all the same.
            return prompt(text.isEmpty && !data.isEmpty ? "[Image #1]" : text, id: id, meta: false)
        case .assistant(let id, let text):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            items.append(ChatItem(id: id, kind: .assistant(text)))
        case .call(let tool):
            add(tool, item: tool.id)
        case .done(let tool, let replacing):
            guard let (i, j) = toolAt[replacing], case .tools(var calls) = items[i].kind else {
                add(tool, item: tool.id)
                return true
            }
            var tool = tool
            tool.result = tool.result.map(Self.cut)
            calls[j] = tool
            items[i].kind = .tools(calls)
            toolAt[replacing] = nil
            toolAt[tool.id] = (i, j)
        case .result(let id, let text, let failed):
            guard let (i, j) = toolAt[id], case .tools(var calls) = items[i].kind else { return false }
            calls[j].result = Self.cut(text)
            calls[j].failed = failed
            items[i].kind = .tools(calls)
        case .interrupted(let id):
            // What it was on when it was stopped isn't going on any more.
            for i in items.indices.suffix(8) {
                guard case .tools(var calls) = items[i].kind, calls.contains(where: { $0.result == nil }) else { continue }
                for j in calls.indices where calls[j].result == nil { calls[j].result = "" }
                items[i].kind = .tools(calls)
            }
            items.append(ChatItem(id: id, kind: .notice("Interrupted")))
        case .compacted(let id):
            items.append(ChatItem(id: id, kind: .notice("Conversation compacted")))
        case .rewound(let turns):
            let yours = items.indices.filter { if case .user = items[$0].kind { return true } else { return false } }
            guard turns > 0, let from = yours.suffix(turns).first else { return false }
            truncate(at: from)
        case .model(let m):
            guard m != model else { return false }
            model = m
        case .usage(var u):
            // Context-only updates and rate-limit notifications arrive separately.
            if let last = recordedUsage {
                if u.context == nil { u.context = last.context }
                if u.fiveHour == nil && u.week == nil && u.month == nil {
                    u.fiveHour = last.fiveHour
                    u.week = last.week
                    u.month = last.month
                }
            }
            guard u != recordedUsage else { return false }
            recordedUsage = u
        }
        return true
    }

    /// A call, with those just before it when nothing's been said since.
    private func add(_ call: ChatTool, item id: String) {
        var call = call
        call.result = call.result.map(Self.cut)
        if case .tools(var calls)? = items.last?.kind {
            calls.append(call)
            items[items.count - 1].kind = .tools(calls)
            toolAt[call.id] = (items.count - 1, calls.count - 1)
        } else {
            items.append(ChatItem(id: id, kind: .tools([call])))
            toolAt[call.id] = (items.count - 1, 0)
        }
    }

    private func take(_ r: [String: Any]) -> Bool {
        if agy != nil || AgyReader.isRecord(r) {
            var reader = agy ?? AgyReader()
            let events = reader.read(r)
            agy = reader
            return events.reduce(false) { apply($1) || $0 }
        }
        if codex != nil || CodexReader.isRecord(r) {
            var reader = codex ?? CodexReader()
            let events = reader.read(r)
            codex = reader
            return events.reduce(false) { apply($1) || $0 }
        }
        guard r["isSidechain"] as? Bool != true else { return false }
        if let u = r["uuid"] as? String, !seen.insert(u.hashValue).inserted { return false }
        let id = r["uuid"] as? String ?? UUID().uuidString
        recordParent = r["parentUuid"] as? String
        if !settlesQuestions { settlesQuestions = ChatQuestions.told(r) }
        if questionsFrom == nil, settlesQuestions, (r["timestamp"] as? String).map({ $0 >= questionsSince ?? "" }) ?? true { questionsFrom = items.count }
        switch r["type"] as? String {
        case "user":
            guard let message = r["message"] as? [String: Any] else { return false }
            if r["isCompactSummary"] as? Bool == true { return compacted(Self.promptText(message["content"]) ?? "", id: id) }
            // A turn of its own: Claude Code sends all it had queued when one ends, so nothing's left waiting.
            if let s = message["content"] as? String {
                guard prompt(s, id: id, meta: r["isMeta"] as? Bool == true) else { return false }
                queued = []
                return true
            }
            guard let parts = message["content"] as? [[String: Any]] else { return false }
            var changed = false
            defer { if changed { keepImages(parts, id: id) } }
            for p in parts {
                switch p["type"] as? String {
                case "text": if let t = p["text"] as? String, prompt(t, id: id, meta: r["isMeta"] as? Bool == true) { changed = true; queued = [] }
                case "tool_result":
                    guard let tid = p["tool_use_id"] as? String, let (i, j) = toolAt[tid], case .tools(var calls) = items[i].kind else { continue }
                    // Reports a Lead picked up by asking how its project's doing: shown as those pasted in to it are, rather
                    // than left in the call's result.
                    let split = calls[j].name.hasSuffix("__project_status") ? ProjectReports.reports(inStatus: Self.wholeText(p["content"])) : nil
                    calls[j].result = split.map { Self.cut($0.rest) } ?? Self.resultText(p["content"])
                    calls[j].failed = p["is_error"] as? Bool == true
                    items[i].kind = .tools(calls)
                    if let split { items.append(ChatItem(id: tid + ".reports", kind: .solanum(split.reports))) }
                    changed = true
                default: continue
                }
            }
            return changed
        case "assistant":
            guard let message = r["message"] as? [String: Any], let parts = message["content"] as? [[String: Any]] else { return false }
            var changed = false
            if let m = message["model"] as? String, m.hasPrefix("claude"), m != model {
                model = m
                changed = true
            }
            for (n, p) in parts.enumerated() {
                switch p["type"] as? String {
                case "text":
                    guard let t = p["text"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    items.append(ChatItem(id: id + ".\(n)", kind: .assistant(t)))
                    changed = true
                case "thinking":
                    // What Claude says between its tool calls can come as a narration (a thinking block so marked, its
                    // text a summary of what it said), which the terminal shows as Claude's words; its thinking stays out.
                    guard let t = p["thinking"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          Self.isNarration(p["signature"] as? String) else { continue }
                    items.append(ChatItem(id: id + ".\(n)", kind: .assistant(t)))
                    changed = true
                case "tool_use":
                    let input = p["input"] as? [String: Any] ?? [:]
                    let name = p["name"] as? String ?? "tool"
                    if name.hasSuffix("__propose_plan") {
                        planWaiting = true
                        items.append(ChatItem(id: id + ".\(n)", kind: .plan(ChatPlan(id: p["id"] as? String ?? id, input: input))))
                        changed = true
                        continue
                    }
                    var call = ChatTool(id: p["id"] as? String ?? id, name: name, summary: ClaudeTranscript.toolSummary(name, input))
                    (call.added, call.removed) = Self.editLines(name, input)
                    call.workers = ChatTool.workers(name, input)
                    call.verb = ClaudeTranscript.workerVerb(name, input) ?? ""
                    if ClaudeTranscript.solanumTool(name) == ChatQuestions.tool { call.settles = ChatQuestions.settles(input) }
                    add(call, item: id + ".\(n)")
                    changed = true
                default: continue
                }
            }
            return changed
        case "queue-operation":
            return queueOperation(r)
        case "attachment":
            // A message you sent while Claude worked, taken in mid-turn rather than as a turn of its own.
            guard let a = r["attachment"] as? [String: Any], a["type"] as? String == "queued_command",
                  a["isMeta"] as? Bool != true, (a["origin"] as? [String: Any])?["kind"] as? String == "human",
                  let text = Self.promptText(a["prompt"]) else { return false }
            guard prompt(text, id: id, meta: false) else { return false }
            if let parts = a["prompt"] as? [[String: Any]] { keepImages(parts, id: id) }
            return true
        case "system":
            if r["subtype"] as? String == "compact_boundary" {
                items.append(ChatItem(id: id, kind: .notice("Conversation compacted")))
                askedCompact = (r["compactMetadata"] as? [String: Any])?["trigger"] as? String == "manual" ? id : nil
                return true
            }
            if let row = r["pluginRow"] as? [String: Any], row["plugin"] as? String == "cc-plugin-btw", let data = row["data"] as? [String: Any],
               let list = data["value"] as? [[String: Any]] {
                sideAnswers = list.compactMap { q in (q["question"] as? String).map { ($0, q["answer"] as? String ?? "") } }
                return true
            }
            return false
        default:
            return false
        }
    }

    /// The summary a compacted conversation goes on from: on the notice just before it (or one of its own), not a message.
    private func compacted(_ text: String, id: String) -> Bool {
        let summary = Self.compactSummary(text)
        guard !summary.isEmpty else { return false }
        if let last = items.last, case .notice("Conversation compacted") = last.kind, summaries[last.id] == nil {
            summaries[last.id] = summary
        } else {
            items.append(ChatItem(id: id, kind: .notice("Conversation compacted")))
            summaries[id] = summary
        }
        return true
    }

    /// A compaction's summary without what's for Claude alone: the opening line, reminders, and the closing instructions.
    static func compactSummary(_ text: String) -> String {
        var t = text.replacingOccurrences(of: #"<system-reminder>[\s\S]*?</system-reminder>"#, with: "", options: .regularExpression)
        if let r = t.range(of: "Summary:") { t = String(t[r.upperBound...]) }
        else if let r = t.range(of: "The summary below covers the earlier portion of the conversation.") { t = String(t[r.upperBound...]) }
        for tail in ["\nIf you need specific details from before compaction", "\nPlease continue the conversation from where we left off",
                     "\nContinue the conversation from where it left off"] {
            if let r = t.range(of: tail) { t = String(t[..<r.lowerBound]) }
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Claude Code's queue: a message added ("enqueue", with its text), taken ("remove", "dequeue"), or anything else
    /// done to it (all taken back to edit): only what you typed (not its own notes, which start with a tag) is kept.
    private func queueOperation(_ r: [String: Any]) -> Bool {
        let before = queued
        // (A paste in the wrapping Claude Code gives it was taken for a note of its own, and its message never left the queue.)
        let text = Self.promptText(r["content"]).map { Self.unwrapPastes($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        switch r["operation"] as? String {
        case "enqueue":
            if let text, !text.isEmpty, !Self.ownNote(text) { queued.append(text) }
        case "remove", "dequeue":
            if let text {
                if let i = queued.firstIndex(of: text) { queued.remove(at: i) }
            } else if !queued.isEmpty {
                queued.removeFirst()
            }
        default:
            queued = []
        }
        return queued != before
    }

    /// The pictures among a message's parts, kept for the message just added from them (yours).
    private func keepImages(_ parts: [[String: Any]], id: String) {
        guard let last = items.last, last.id == id, case .user = last.kind else { return }
        let data = parts.compactMap { p -> Data? in
            guard p["type"] as? String == "image", let src = p["source"] as? [String: Any], src["type"] as? String == "base64",
                  let b64 = src["data"] as? String else { return nil }
            return Data(base64Encoded: b64)
        }
        if !data.isEmpty { images[id] = data }
    }

    /// Two messages the same but for their pictures' numbers ("[Image #1]" here is "[Image #4]" in Claude Code's
    /// session) and spacing: a message sent from the chat, and Claude Code's copy of it in its queue.
    static func sameMessage(_ a: String, _ b: String) -> Bool {
        func plain(_ s: String) -> String {
            s.replacingOccurrences(of: #"\[Image #\d+\]"#, with: " ", options: .regularExpression)
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
        return plain(a) == plain(b)
    }

    static func unwrapPastes(_ s: String) -> String {
        guard s.contains("<pasted_content"),
              let re = try? NSRegularExpression(pattern: #"<pasted_content[^>]*>\n?([\s\S]*?)\n?</pasted_content[^>]*>"#) else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "$1")
    }

    /// A thinking block that's a narration: its signature's opening says so (it's base64, "…narration…" near its start).
    static func isNarration(_ signature: String?) -> Bool {
        guard let s = signature, s.count >= 8 else { return false }
        let head = String(s.prefix(min(s.count, 64) / 4 * 4))
        guard let d = Data(base64Encoded: head) else { return false }
        return d.range(of: Data("narration".utf8)) != nil
    }

    /// Claude Code's own notes, which it queues too (and doesn't always take off).
    private static func ownNote(_ t: String) -> Bool {
        t.hasPrefix("<") || t.hasPrefix("[Cross-session") || t.hasPrefix("Your claude.ai usage limit has reset")
    }

    /// A prompt's text: a string, or the text parts of a list (with its pictures).
    private static func promptText(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        guard let parts = v as? [[String: Any]] else { return nil }
        let texts = parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }

    /// Something typed (or pasted, or sent by Solanum) as a prompt; not the harness's own additions.
    private func prompt(_ text: String, id: String, meta: Bool) -> Bool {
        guard !meta else { return false }
        // Pasted text, which Claude Code wraps in <pasted_content id=…>…</pasted_content>: as it was pasted.
        var t = Self.unwrapPastes(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        if t.hasPrefix("[Request interrupted") {
            // Stopped before Claude answered: Claude Code puts the message back in its box, so it wasn't sent. It stays
            // where it was, taken back (the chat greys it while it's edited, and the next message takes its place).
            if case .user? = items.last?.kind, let last = items.last {
                withdrawn.insert(last.id)
                return true
            }
            items.append(ChatItem(id: id, kind: .notice("Interrupted")))
            return true
        }
        if t.hasPrefix("<"), let out = Self.tag("local-command-stdout", in: t) ?? Self.tag("local-command-stderr", in: t) {
            // What a command printed, under it (its escape codes left out).
            let clean = out.replacingOccurrences(of: "\u{1b}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean != "(no content)" else { return false }
            // (The notice says it, and opens the summary; ctrl+o is the terminal's.)
            if clean.hasPrefix("Compacted"), !clean.contains("\n"), case .notice("Conversation compacted")? = items.last?.kind { return false }
            items.append(ChatItem(id: id, kind: .output(clean)))
            return true
        }
        if t.hasPrefix("<") {
            // A slash command shows as typed; the harness's other tags (command output, reminders) don't show.
            guard let name = Self.tag("command-name", in: t) else { return false }
            let args = Self.tag("command-args", in: t) ?? ""
            t = args.isEmpty ? name : name + " " + args
        }
        defer { sawPrompt = true }
        // Out of the queue now it's sent.
        if let i = queued.firstIndex(of: t) { queued.remove(at: i) }
        // Any answer settles the plans before it.
        if planWaiting { for i in items.indices { if case .plan(var plan) = items[i].kind, !plan.answered { plan.answered = true; items[i].kind = .plan(plan) } } }
        planWaiting = false
        if t.hasPrefix("[Solanum] The user started your plan from its card.") {
            // The plan it started names its workers.
            let plan = items.reversed().lazy.compactMap { item -> ChatPlan? in if case .plan(let p) = item.kind { return p } else { return nil } }.first
            items.append(ChatItem(id: id, kind: .started(plan?.workers.map(\.name) ?? [])))
        } else if t.hasPrefix("[Solanum]") || t.hasPrefix("[From the Lead]") {
            items.append(ChatItem(id: id, kind: .solanum(t)))
        } else if let b = ChatCards.brief(t), !sawPrompt || isWorker {
            items.append(ChatItem(id: id, kind: .brief(b.task)))
        } else if isWorker && !sawPrompt {
            items.append(ChatItem(id: id, kind: .brief(t)))
        } else {
            // Sent in place of an earlier message (the same parent): that one, and what followed it, go.
            if let p = recordParent, parentsSeen.contains(p), let i = items.lastIndex(where: { userParent[$0.id] == p }) { truncate(at: i) }
            // What you asked goes over what came of it.
            let compacts = (t == "/compact" || t.hasPrefix("/compact ")) && items.last.map { $0.id == askedCompact } ?? false
            items.insert(ChatItem(id: id, kind: .user(t)), at: compacts ? items.count - 1 : items.count)
            askedCompact = nil
            if let p = recordParent { userParent[id] = p; parentsSeen.insert(p) }
        }
        return true
    }

    private static func tag(_ name: String, in s: String) -> String? {
        guard let a = s.range(of: "<\(name)>"), let b = s.range(of: "</\(name)>", range: a.upperBound..<s.endIndex) else { return nil }
        return String(s[a.upperBound..<b.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func resultText(_ content: Any?) -> String { cut(wholeText(content)) }

    private static func wholeText(_ content: Any?) -> String {
        if let s = content as? String { return s }
        guard let parts = content as? [[String: Any]] else { return "" }
        return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    private static func cut(_ s: String) -> String {
        // No more characters than UTF-16 units, which are quick to count: counting characters through every result was
        // most of the time a long session took to open.
        guard s.utf16.count > 4000 else { return s }
        var s = s
        s.makeContiguousUTF8()
        guard let end = s.index(s.startIndex, offsetBy: 4000, limitedBy: s.endIndex), end < s.endIndex else { return s }
        return String(s[..<end]) + "\n…"
    }

    /// An edit's lines: added and removed (a new file's all added).
    static func editLines(_ name: String, _ input: [String: Any]) -> (Int, Int) {
        func lines(_ s: Any?) -> Int { (s as? String).map { $0.isEmpty ? 0 : $0.split(separator: "\n", omittingEmptySubsequences: false).count } ?? 0 }
        switch name {
        case "Edit": return (lines(input["new_string"]), lines(input["old_string"]))
        case "MultiEdit":
            let edits = input["edits"] as? [[String: Any]] ?? []
            return edits.reduce((0, 0)) { ($0.0 + lines($1["new_string"]), $0.1 + lines($1["old_string"])) }
        case "Write": return (lines(input["content"]), 0)
        default: return (0, 0)
        }
    }

    /// A group of tool calls in one line: "Read 3 files, edited 2, ran a command".
    static func groupSummary(_ calls: [ChatTool]) -> String {
        var counts: [(String, Int)] = [], about: [String: [String]] = [:]
        func add(_ key: String) {
            if let i = counts.firstIndex(where: { $0.0 == key }) { counts[i].1 += 1 } else { counts.append((key, 1)) }
        }
        for c in calls {
            switch c.name {
            case "Read", "NotebookRead": add("read")
            case "Edit", "MultiEdit", "NotebookEdit": add("edit")
            case "Write": add("write")
            case "Bash", "BashOutput", "KillShell", "KillBash": add("bash")
            case "Grep", "Glob", "LS": add("search")
            case "Task", "Agent": add("agent")
            case "WebFetch", "WebSearch": add("web")
            case "TodoWrite": add("todo")
            case "mcp__solanum__" + ChatQuestions.tool: add("settle")
            default:
                // Solanum's tools about workers say which: "told fix-login and docs".
                let verb = c.workers.isEmpty ? nil : c.verb.isEmpty ? ClaudeTranscript.workerVerb(c.name, [:]) : c.verb
                guard let verb else { add("other:" + c.name); continue }
                add("worker:" + verb)
                for w in c.workers where !(about[verb] ?? []).contains(w) { about[verb, default: []].append(w) }
            }
        }
        func n(_ k: Int, _ one: String, _ many: String) -> String { k == 1 ? one : "\(k) \(many)" }
        var parts: [String] = []
        for (key, k) in counts {
            switch key {
            case "read": parts.append("read " + n(k, "a file", "files"))
            case "edit": parts.append("edited " + n(k, "a file", "files"))
            case "write": parts.append("wrote " + n(k, "a file", "files"))
            case "bash": parts.append("ran " + n(k, "a command", "commands"))
            case "search": parts.append("searched " + n(k, "once", "times"))
            case "agent": parts.append("ran " + n(k, "an agent", "agents"))
            case "web": parts.append("looked " + (k == 1 ? "something" : "\(k) things") + " up")
            case "todo": parts.append("updated the to-do list")
            case "settle": parts.append("checked off questions")
            case _ where key.hasPrefix("worker:"):
                let verb = String(key.dropFirst(7))
                parts.append(verb.prefix(1).lowercased() + verb.dropFirst() + " " + ClaudeTranscript.joined(about[verb] ?? []))
            default:
                let name = ClaudeTranscript.toolName(String(key.dropFirst(6)))
                parts.append("used " + name + (k > 1 ? " ×\(k)" : ""))
            }
        }
        let s = parts.joined(separator: ", ")
        return s.prefix(1).uppercased() + s.dropFirst()
    }

    // MARK: The input bar

    /// A model's id as people say it: "claude-opus-5-5" → "Opus 5.5", "claude-sonnet-4-5-20250929" → "Sonnet 4.5".
    static func modelName(_ id: String) -> String {
        var parts = id.split(separator: "-").map(String.init)
        if parts.first?.lowercased() == "gemini", parts.count > 1 {
            // "gemini-4-hydrogen-medium" → "Gemini 4 Hydrogen" (how hard it thinks is its own setting).
            let efforts: Set<String> = ["none", "low", "medium", "high", "xhigh", "max"]
            return parts.filter { !efforts.contains($0.lowercased()) }.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }
        if parts.first?.lowercased() == "gpt", parts.count > 1 {
            // "gpt-5.5-codex" → "GPT-5.5 Codex".
            return (["GPT-" + parts[1]] + parts.dropFirst(2).map { $0.prefix(1).uppercased() + $0.dropFirst() }).joined(separator: " ")
        }
        if parts.first == "claude" { parts.removeFirst() }
        // An older id puts the version first ("claude-3-5-sonnet").
        if let i = parts.firstIndex(where: { Int($0) == nil }), i > 0 {
            let family = parts.remove(at: i)
            parts.insert(family, at: 0)
        }
        guard let family = parts.first else { return id }
        let version = parts.dropFirst().prefix { $0.count <= 2 && Int($0) != nil }.joined(separator: ".")
        let name = family.prefix(1).uppercased() + family.dropFirst()
        return version.isEmpty ? name : name + " " + version
    }

    /// A line across Claude Code's screen, with something set in it or not (a conversation's title can take most of it:
    /// "──── Fix the login (Branch) ─").
    private static func isRule(_ r: String) -> Bool {
        if r.filter({ $0 == "─" }).count > 10 { return true }
        let t = r.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix("──") && t.hasSuffix("─")
    }

    /// Claude Code's prompt is on its screen: "❯" (or ">", "!" for a shell command) right under a line across, with another
    /// below it, or in an older one's box. A command's pages (/mcp, /config…) take its place.
    static func hasPrompt(_ rows: [String]) -> Bool {
        let marks: Set<Character> = ["❯", ">", "!"]
        for i in rows.indices.dropFirst().reversed() where isRule(rows[i - 1]) {
            let t = rows[i].drop { $0 == " " || $0 == "│" || $0 == "\u{a0}" }
            if let c = t.first, marks.contains(c), rows[(i + 1)...].contains(where: isRule) { return true }
        }
        return false
    }

    /// The rows of the page a command opened in the prompt's place: from the line across at its top (the first one after
    /// what was typed, "❯ /mcp", else the last) to the last with anything on it. nil with the prompt there, or nothing.
    static func pageRows(_ rows: [String]) -> Range<Int>? {
        guard !hasPrompt(rows), let end = rows.lastIndex(where: { r in r.contains { $0 != " " && $0 != "\u{a0}" } }) else { return nil }
        let typed = rows[...end].lastIndex { r in
            let t = r.replacingOccurrences(of: "\u{a0}", with: " ")
            return t.hasPrefix("❯ /") || t.hasPrefix("> /")
        }
        if let typed, let top = rows[typed...end].firstIndex(where: isRule) { return top..<(end + 1) }
        if let top = rows[...end].lastIndex(where: isRule), top < end { return top..<(end + 1) }
        return (typed.map { min($0 + 1, end) } ?? max(0, end - 24))..<(end + 1)
    }

    /// A menu Claude Code shows on its screen (/mcp, /agents, /config…): its title, its items (the one its ❯ is on,
    /// and section labels, which can't be picked), and its keys' hint ("↑/↓ to navigate · Enter to view · Esc to
    /// close"). nil when there's none.
    struct ScreenMenu: Equatable {
        struct Item: Equatable {
            let text: String
            /// What's beside it, in its own column ("18 tools", "needs sign-in").
            var detail = ""
            var selected = false
            var header = false
        }
        var title: [String]
        var items: [Item]
        var hint: String
    }

    static func screenMenu(_ screen: [String]) -> ScreenMenu? {
        // With its prompt on screen there's no menu, whatever the conversation above it says.
        guard !hasPrompt(screen) else { return nil }
        let rows = screen.map { $0.replacingOccurrences(of: "\u{a0}", with: " ") }
        // Its keys' hint, in either case: "Enter to view · Esc to close", and since 2.1 "enter to confirm · esc to cancel".
        guard let f = rows.lastIndex(where: { r in
            let l = r.lowercased()
            return (l.contains("to navigate") || l.contains("enter to")) && l.contains("esc to")
        }) else { return nil }
        let isRule: (String) -> Bool = { r in let t = r.trimmingCharacters(in: .whitespaces); return t.count > 10 && t.allSatisfy { $0 == "─" } }
        let start = (rows[..<f].lastIndex(where: isRule) ?? -1) + 1
        func indent(_ r: String) -> Int { r.prefix { $0 == " " }.count }
        let body = rows[start..<f].filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let base = body.map(indent).min() else { return nil }
        var title: [String] = [], items: [ScreenMenu.Item] = []
        for r in body {
            let t = r.trimmingCharacters(in: .whitespaces)
            let pointed = t.hasPrefix("❯ ")
            // "↓ 3 more": where the list scrolls, not an item.
            if (t.hasPrefix("↓ ") || t.hasPrefix("↑ ")) && t.dropFirst(2).first?.isNumber == true { continue }
            if !pointed, indent(r) <= base {
                if items.isEmpty { title.append(t) }
                continue
            }
            let text = pointed ? String(t.dropFirst(2)) : t
            // Its own columns: the name, then what's beside it after a wide gap.
            let cols = text.components(separatedBy: "   ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            items.append(.init(text: cols.first ?? text, detail: cols.dropFirst().joined(separator: "  "), selected: pointed))
        }
        guard items.contains(where: \.selected) else { return nil }
        // Where most items start with a mark (✔ ⚠ →), the rest are section labels.
        let marked = items.filter { $0.text.first.map { !$0.isLetter && !$0.isNumber } ?? false }
        if marked.count * 2 > items.count {
            for i in items.indices where !(items[i].text.first.map { !$0.isLetter && !$0.isNumber } ?? false) && !items[i].selected { items[i].header = true }
        }
        return ScreenMenu(title: Array(title.prefix(2)), items: items, hint: rows[f].trimmingCharacters(in: .whitespaces))
    }

    /// Claude Code's permission mode, from its status line at the bottom of the screen: "default", "acceptEdits",
    /// "plan" or "bypassPermissions".
    static func permissionMode(_ rows: [String]) -> String {
        for row in rows.reversed() {
            let l = row.lowercased()
            if l.contains("accept edits on") { return "acceptEdits" }
            if l.contains("plan mode on") { return "plan" }
            if l.contains("bypass permissions on") { return "bypassPermissions" }
            if l.contains("auto mode on") || l.contains("auto-accept") && l.contains("auto mode") { return "auto" }
        }
        return "default"
    }

    /// Usage, from a status line on Claude Code's screen that shows it (as a statusLine script can): the session's
    /// context, and the 5-hour and weekly limits, in percent; and when the 5-hour one resets, if it says.
    struct Usage: Equatable {
        var context: Int?
        var fiveHour: Int?
        var week: Int?
        var reset: String?
        /// The month's, on a plan that has one instead (Codex's free one).
        var month: Int?
    }

    static func usage(_ rows: [String]) -> Usage? {
        func match(_ pattern: String, _ s: String) -> (Int, Range<String.Index>)? {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let r = Range(m.range(at: 1), in: s),
                  let whole = Range(m.range, in: s), let n = Int(s[r]) else { return nil }
            return (n, whole)
        }
        for row in rows.reversed() where row.contains("%") {
            let five = match(#"(?<![A-Za-z0-9])5h[^0-9%]{0,40}?(\d{1,3})%"#, row)
            let week = match(#"(?<![A-Za-z0-9])(?:wk|7d|week|weekly)[^0-9%]{0,40}?(\d{1,3})%"#, row)
            guard five != nil || week != nil else { continue }
            var u = Usage(fiveHour: five?.0, week: week?.0)
            if let f = five {
                let after = row[f.1.upperBound...]
                if let open = after.firstIndex(of: "("), after.distance(from: after.startIndex, to: open) < 6, let close = after[open...].firstIndex(of: ")") {
                    u.reset = String(after[after.index(after: open)..<close])
                }
            }
            if let c = match(#"(?:ctx|context)[^0-9%]{0,40}?(\d{1,3})%"#, row) {
                u.context = c.0
            } else {
                // Unlabelled: the first percentage before the limits.
                let end = [five?.1.lowerBound, week?.1.lowerBound].compactMap { $0 }.min() ?? row.endIndex
                u.context = match(#"(?<![0-9])(\d{1,3})%"#, String(row[..<end]))?.0
            }
            return u
        }
        return nil
    }

    /// The context's percent from a status line that shows no limits ("ez581-wt | ▓▓▓ 86% | $100.15"): the first
    /// percentage on a row split into parts (│ or |), or one labelled ctx/context. Give it only the rows under Claude
    /// Code's input box, where its status line is, so a "50% done" in the output isn't taken for it.
    static func statusContext(_ rows: [String]) -> Int? {
        func first(_ pattern: String, _ s: String) -> Int? {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            let ns = s as NSString
            guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
            return Int(ns.substring(with: m.range(at: 1))).flatMap { $0 <= 100 ? $0 : nil }
        }
        for row in rows where row.contains("%") {
            if let n = first(#"(?:ctx|context)[^0-9%]{0,40}?(\d{1,3})%"#, row) { return n }
            if row.contains("│") || row.contains("|"), let n = first(#"(?<![0-9.])(\d{1,3})%"#, row) { return n }
        }
        return nil
    }

    /// How many background shells Claude Code's footer says it has ("auto mode on · 1 shell · ↓ to manage"), from the
    /// rows under its input box; 0 when it says none.
    static func backgroundShells(_ rows: [String]) -> Int {
        guard let re = try? NSRegularExpression(pattern: #"(?:^|[·•|]\s*)(\d{1,3}) (?:background )?(?:bash )?shells?\b"#) else { return 0 }
        for row in rows {
            let ns = row as NSString
            if let m = re.firstMatch(in: row, range: NSRange(location: 0, length: ns.length)), let n = Int(ns.substring(with: m.range(at: 1))) { return n }
        }
        return 0
    }

    /// What's in Claude Code's input box, from its screen: the rows from its "❯ " (or "> ") down to the cursor's row,
    /// box drawing taken off. nil when it's empty.
    static func promptBox(_ rows: [String], cursorRow: Int) -> String? {
        guard rows.indices.contains(cursorRow) else { return nil }
        func clean(_ r: String) -> String {
            var t = r
            for ch in ["│", "┃"] { t = t.replacingOccurrences(of: ch, with: " ") }
            return t.trimmingCharacters(in: .whitespaces)
        }
        guard let start = (max(0, cursorRow - 12)...cursorRow).reversed().first(where: { let t = clean(rows[$0]); return t.hasPrefix("❯") || t.hasPrefix(">") }) else { return nil }
        var lines = rows[start...cursorRow].map(clean)
        lines[0] = String(lines[0].dropFirst()).trimmingCharacters(in: .whitespaces)
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    static func modeName(_ mode: String) -> String {
        switch mode {
        case "acceptEdits": return "Accept edits"
        case "plan": return "Plan mode"
        case "auto": return "Auto mode"
        case "bypassPermissions": return "Bypass permissions"
        default: return "Ask before edits"
        }
    }

    // MARK: A question on the terminal

    static func agentQuestion(_ rows: [String], kind: AgentKind?) -> (text: [String], options: [(key: String, label: String, selected: Bool)])? {
        guard kind == .codex else { return question(rows) }
        guard let q = CodexScreen.question(rows) else { return nil }
        return (q.text, q.options.map { ($0.key, $0.detail.isEmpty ? $0.label : $0.label + "  " + $0.detail, $0.selected) })
    }

    /// A question Claude Code is asking in its terminal (a permission, a choice): what it says, and its numbered options,
    /// from the screen's last rows (box drawing taken off). nil when there's no menu on screen.
    static func question(_ rows: [String]) -> (text: [String], options: [(key: String, label: String, selected: Bool)])? {
        let clean = rows.map { row -> String in
            var s = row
            for ch in ["│", "╭", "╮", "╰", "╯", "─", "┃"] { s = s.replacingOccurrences(of: ch, with: " ") }
            return s.trimmingCharacters(in: .whitespaces)
        }
        guard let re = try? NSRegularExpression(pattern: #"^([❯›●▶>]\s*)?(\d+)[.)]\s+(.+)$"#) else { return nil }
        func consecutive(_ previous: String, _ next: String) -> Bool {
            guard let n = Int(previous), n < Int.max else { return false }
            return Int(next) == n + 1
        }
        var options: [(String, String, Bool)] = []
        var first: Int?
        for (i, line) in clean.enumerated() {
            guard let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let k = Range(m.range(at: 2), in: line), let l = Range(m.range(at: 3), in: line) else {
                // An unnumbered Codex selection supersedes any list in the transcript.
                if line.hasPrefix("› ") { options.removeAll(); first = nil }
                continue
            }
            // Options run together; a later menu starts over.
            if let last = options.last, !consecutive(last.0, String(line[k])) { options = []; first = nil }
            if first == nil { first = i }
            options.append((String(line[k]), String(line[l]), m.range(at: 1).location != NSNotFound))
        }
        if options.count < 2, let menu = unnumberedMenu(rows) {
            options = menu.options
            first = menu.start
        }
        guard let start = first, options.count >= 2 else { return nil }
        // What's above the options: the question, and what it's about (the command, the file), up to a second gap.
        var text: [String] = []
        var gaps = 0
        var i = start - 1
        while i >= 0, text.count < 10 {
            let l = clean[i]
            if l.isEmpty {
                if !text.isEmpty, text.first != "" { gaps += 1; if gaps > 1 { break }; text.insert("", at: 0) }
            } else {
                text.insert(l, at: 0)
            }
            i -= 1
        }
        // A permission prompt's header ("Bash command") can be a gap further up.
        if !text.isEmpty, ChatCards.actions[text[0]] == nil,
           let h = (max(0, i - 3)...max(0, i)).reversed().first(where: { $0 < start && ChatCards.actions[clean[$0]] != nil }) {
            text = Array(clean[h..<start])
            while text.last == "" { text.removeLast() }
        }
        while text.first == "" { text.removeFirst() }
        return (text, options)
    }

    /// A menu without numbers: the chosen option marked ❯, the others lined up under its text. Each option's key says
    /// how to pick it: "nav:<from>:<to>", moving the selection with the arrow keys.
    private static func unnumberedMenu(_ rows: [String]) -> (start: Int, options: [(String, String, Bool)])? {
        let raw = rows.map { row -> [Character] in
            var s = row
            for ch in ["│", "╭", "╮", "╰", "╯", "┃"] { s = s.replacingOccurrences(of: ch, with: " ") }
            return Array(s)
        }
        // The last line with the marker, and where its option's text starts.
        guard let sel = raw.lastIndex(where: { line in
            guard let i = line.firstIndex(where: { $0 != " " }) else { return false }
            return (line[i] == "❯" || line[i] == "›") && i + 2 < line.count && line[i + 1] == " " && line[i + 2] != " "
        }), let mark = raw[sel].firstIndex(where: { $0 != " " }) else { return nil }
        let col = mark + 2
        func isOption(_ line: [Character]) -> Bool {
            guard let i = line.firstIndex(where: { $0 != " " }) else { return false }
            return i == col || (i == mark && (line[i] == "❯" || line[i] == "›"))
        }
        var lo = sel, hi = sel
        while lo > 0, isOption(raw[lo - 1]), sel - lo < 8 { lo -= 1 }
        while hi + 1 < raw.count, isOption(raw[hi + 1]), hi - sel < 8 { hi += 1 }
        guard hi > lo else { return nil }
        let picked = sel - lo
        let options = (lo...hi).enumerated().map { (n, r) -> (String, String, Bool) in
            let text = String(raw[r].dropFirst(col)).trimmingCharacters(in: .whitespaces)
            return ("nav:\(picked):\(n)", text, n == picked)
        }
        return (lo, options)
    }
}
