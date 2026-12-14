import AppKit

// A project member's context, for another: read_context (any member reads the Lead's or a worker's), and start_workers'
// context_from (a new worker starts with a member's digest, or as a fork of its conversation). The digest itself is
// ContextDigest's (Core); this finds the member, its transcript and its branch's facts.

extension Projects {
    /// A member as found on the main thread, with what's needed to read its context off it.
    struct ContextSource {
        var member: ContextDigest.Member
        /// Its Claude Code session, when one's known.
        var session: String?
        /// Where git runs for its commits and files, and the commit it started from (a worker in a worktree).
        var gitFolder: String?
        var base: String?
    }

    /// The member of the Lead's project named `name` ("lead", or a worker's name), on the main thread. `lead` is the
    /// Lead's pane (its project may not be made yet, before its first workers). The reason when there's none.
    static func contextSource(_ name: String, lead: TerminalView) -> Result<ContextSource, ProjectTools.ProjectError> {
        let p = lead.tab?.group?.project
        if ContextDigest.isLead(name) {
            let folder = lead.currentDirectory ?? p?.folder
            let m = ContextDigest.Member(name: "the Lead", isLead: true, handoff: p?.handoff, folder: folder)
            return .success(ContextSource(member: m, session: leadSession(lead), gitFolder: folder))
        }
        let workers = p.map(projectWorkers) ?? []
        guard let clean = ProjectTools.cleanName(name), let w = workers.first(where: { $0.info.name == clean }) else {
            let names = workers.map(\.info.name)
            return .failure(.init("There's no member named \"\(name)\" in this project: \"lead\" for the Lead" + (names.isEmpty ? " (it has no workers yet)." : ", or a worker: " + names.joined(separator: ", ") + ".")))
        }
        let info = w.info
        let folder = info.cwd ?? info.worktree?.folder
        let m = ContextDigest.Member(name: info.name, isLead: false, task: info.task, branch: info.worktree?.branch, folder: info.worktree?.folder ?? folder)
        let session = session(of: w.tab.focusedPane) ?? info.session ?? devSession(info.name)
        return .success(ContextSource(member: m, session: session, gitFolder: info.worktree?.folder, base: info.worktree?.base))
    }

    /// Its context at `depth` (summary or recent), labelled as another session's: its transcript read and its branch's
    /// commits and files asked of git. Off the main thread.
    static func contextText(_ src: ContextSource, depth: String) -> String {
        var m = src.member
        if let dir = src.gitFolder, FileManager.default.fileExists(atPath: dir) {
            let script: String
            if let base = src.base {
                let b = shellQuote(base)
                script = "git log --oneline -n 10 \(b)..HEAD 2>/dev/null; printf '\\036'; git diff --name-only \(b) 2>/dev/null | head -n 40; git ls-files --others --exclude-standard | head -n 20"
            } else {
                script = "git log --oneline -n 6 2>/dev/null; printf '\\036'; git status --porcelain 2>/dev/null | cut -c4- | head -n 40"
            }
            let r = sh(script, in: dir, timeout: 15)
            let parts = r.out.components(separatedBy: "\u{1E}")
            func lines(_ i: Int) -> [String] {
                parts.indices.contains(i) ? parts[i].split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } : []
            }
            m.commits = lines(0)
            var seen = Set<String>()
            m.changed = lines(1).filter { seen.insert($0).inserted }
            if m.isLead, m.branch == nil {
                let b = sh("git rev-parse --abbrev-ref HEAD", in: dir, timeout: 5).out.trimmingCharacters(in: .whitespacesAndNewlines)
                if !b.isEmpty { m.branch = b }
            }
        }
        var session = ContextDigest.Session()
        if let id = src.session, let path = transcriptPath(id) {
            let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
            let limit = 8 << 20
            if let data = ClaudeTranscript.tail(of: path, bytes: limit) {
                // A worker's first prompt is its brief, when the transcript's read from its start.
                session = ContextDigest.read(data, worker: !m.isLead && size <= limit, folder: m.folder)
            }
        }
        let body = depth == "recent" ? ContextDigest.recent(session, of: m) : ContextDigest.summary(session, of: m)
        return ContextDigest.labelled(body, of: m, depth: depth)
    }

    /// read_context: another member's context, for the Lead or a worker of the same project.
    static func readContext(_ req: ProjectTools.Request) -> Data {
        let name = (req.args["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return ProjectTools.reply("Say whose context (name): \"lead\", or a worker's name.", error: true) }
        let depth = (req.args["depth"] as? String)?.lowercased() ?? "summary"
        guard ContextDigest.readDepths.contains(depth) else { return ProjectTools.reply("depth is summary or recent.", error: true) }
        let found: Result<ContextSource, ProjectTools.ProjectError> = onMain {
            guard let pane = caller(req) else { return .failure(.init(notInSolanumText)) }
            guard let tab = pane.tab, let p = tab.group?.project, tab.worker != nil || pane.paneID == p.leadPane,
                  let lead = allPanes.first(where: { $0.paneID == p.leadPane }) else {
                return .failure(.init("You're not in a project, so there's no one's context to read."))
            }
            if let me = tab.worker?.name, ProjectTools.cleanName(name) == me { return .failure(.init("That's you: read_context reads another member's context.")) }
            if tab.worker == nil, ContextDigest.isLead(name) { return .failure(.init("That's you: read_context reads another member's context.")) }
            return contextSource(name, lead: lead)
        }
        switch found {
        case .failure(let e): return ProjectTools.reply(e.message, error: true)
        case .success(let src): return ProjectTools.reply(contextText(src, depth: depth))
        }
    }

    /// How big a member's context is now, for the New worker sheet's cost line (off the main thread).
    static func contextSize(_ src: ContextSource) -> Int? { src.session.flatMap(context(of:)) }
}
