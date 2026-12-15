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
            return .failure(.init(ContextDigest.noMember(name, workers: workers.map(\.info.name))))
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
        ContextDigest.text(src.member, transcript: src.session.flatMap(transcriptPath), gitFolder: src.gitFolder, base: src.base, depth: depth, sh: shell)
    }

    /// read_context: another member's context, for the Lead or a worker of the same project.
    static func readContext(_ req: ProjectTools.Request) -> Data {
        let name = (req.args["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let depth = (req.args["depth"] as? String)?.lowercased() ?? "summary"
        if let why = ContextDigest.readRefusal(name: name, depth: depth) { return ProjectTools.reply(why, error: true) }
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
