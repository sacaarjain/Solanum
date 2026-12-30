import Foundation
import WinSDK

// The Lead's and workers' tools on Windows (the Mac's Projects.swift): start_workers, join_project, leave_project,
// tell_lead, worker_diff, merge_worker, discard_worker, answer_worker, tell_worker, claims, project_status,
// list_agents, propose_plan and debug_pane; and starting a project from the palette.

extension Projects {
    // MARK: Starting workers

    /// A worker made ready: its worktree, the folder it starts in, and what was brought over from the Lead's checkout.
    struct Prepared {
        let worktree: ProjectTools.Worktree
        let cwd: String
        let brought: [String]
        let memory: Bool
    }

    static func startWorkers(_ req: ProjectTools.Request) -> Data {
        let asked = req.args["workers"] as? [[String: Any]] ?? []
        // Their permission mode: auto unless the Lead asked for another (the user wanting one).
        let mode = (req.args["mode"] as? String).flatMap { ProjectTools.workerModes.contains($0) ? $0 : nil } ?? "auto"
        typealias Ask = (pane: String, folder: String, workers: [(name: String, task: String)], root: String, claims: [String: [String]],
                         session: String?, settings: [String: Any])
        // Whose context each worker starts with (context_from), by its name: found with the app's tabs.
        var sources: [String: ContextSource] = [:]
        let checked: Result<Ask, ProjectTools.ProjectError> = onMain {
            guard let pane = caller(req) else { return .failure(.init(notInSolanumText)) }
            guard pane.host != nil, pane.sshArguments == nil else { return .failure(.init("This tab can't start workers.")) }
            if ProjectBook.worker(pane) != nil {
                return .failure(.init("You're a worker: only the project's Lead starts workers. Finish your task and summarize it instead."))
            }
            let project = ProjectBook.led(by: pane)
            // The plan's warm, checks and budget (propose_plan), unless this call says otherwise.
            var settings = planSettings[pane.paneID] ?? [:]
            for k in ProjectSettings.keys { if let v = req.args[k] { settings[k] = v } }
            if let p = project, p.budgetLevel == .spent,
               let why = ProjectSettings.spentRefusal(used: usage(of: p).total, budget: p.budgetTokens, args: settings) { return .failure(.init(why)) }
            let existing = project?.workers.filter { $0.pane != nil }.map(\.name) ?? []
            let folder = folder(of: pane) ?? home
            var claims: [String: [String]] = [:]
            for w in project?.workers ?? [] where !w.claims.isEmpty { claims[w.name] = w.claims }
            for w in asked {
                guard let from = (w["context_from"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !from.isEmpty,
                      let name = (w["name"] as? String).flatMap(ProjectTools.cleanName) else { continue }
                if let d = w["context_depth"] as? String, !ContextDigest.depths.contains(d) {
                    return .failure(.init("\(name)'s context_depth is summary or full. Nothing was started."))
                }
                switch contextSource(from, lead: pane) {
                case .success(let src): sources[name] = src
                case .failure(let e): return .failure(.init("\(name)'s context_from: " + e.message + " Nothing was started."))
                }
            }
            return ProjectTools.validate(asked, existing: existing, room: ProjectTools.maxWorkers - existing.count).map {
                (pane.paneID, folder, $0, project?.folder ?? folder, claims, leadSession(pane), settings)
            }
        }
        let ask: Ask
        switch checked {
        case .failure(let e): return ProjectTools.reply(e.message, error: true)
        case .success(let a): ask = a
        }

        // Their worktrees (git, here): each worker's own say (its worktree), else the plan's (worktrees).
        let planOwn = req.args["worktrees"] as? Bool ?? true
        var ownSay: [String: Bool] = [:]
        for w in asked { if let n = (w["name"] as? String).flatMap(ProjectTools.cleanName), let o = w["worktree"] as? Bool { ownSay[n] = o } }
        var notes: [String] = []
        var prepared: [String: Prepared] = [:]
        var failed: [String] = []
        var checkout: ProjectWorktrees.Checkout?
        if ask.workers.contains(where: { ownSay[$0.name] ?? planOwn }) {
            let r = sh(ProjectWorktrees.checkoutScript, in: ask.folder)
            checkout = r.ok ? ProjectWorktrees.parseCheckout(r.out) : nil
            if checkout == nil {
                notes.append("This folder isn't in a git repository, so the workers share it: each must keep to its own files.")
            } else if checkout?.head.isEmpty == true {
                notes.append("This repository has no commits yet, so the workers share your folder: each must keep to its own files.")
                checkout = nil
            }
        }
        /// It works in the Lead's folder: no repository to make it a worktree in, or it (or the plan) said so.
        func shares(_ name: String) -> Bool { checkout == nil || !(ownSay[name] ?? planOwn) }

        // Sharing the folder: the files each such worker asked for, relative to the project's folder, clashing with no
        // one's (before any worktree is made, so a clash starts nothing).
        var claimed: [String: [String]] = [:]
        if ask.workers.contains(where: { shares($0.name) }) {
            let rel = ProjectPaths.relative(ask.folder, cwd: nil, root: ask.root)
            let prefix = rel.map { $0.isEmpty ? "" : $0 + "/" }
            for w in asked {
                guard let name = (w["name"] as? String).flatMap(ProjectTools.cleanName), shares(name) else { continue }
                let files = ProjectTools.files(w)
                guard !files.isEmpty else { continue }
                guard let prefix else {
                    return ProjectTools.reply("Workers' files are relative to the project's folder, \(ask.root), and you're outside it now: start them from there.", error: true)
                }
                claimed[name] = files.map { prefix + $0 }
            }
            let clashes = ProjectClaims.clashes(ask.workers.compactMap { w in claimed[w.name].map { (w.name, $0) } }, existing: ask.claims)
            if !clashes.isEmpty {
                return ProjectTools.reply("Workers sharing a folder need files of their own, and these overlap: " + clashes.joined(separator: "; ") + ". Nothing was started.", error: true)
            }
        }

        if let c = checkout {
            var carry = ProjectWorktrees.carryOver(in: c.top)
            let included = ProjectWorktrees.parseIncluded(sh(ProjectWorktrees.includeScript, in: c.top).out)
            carry.folders += included.folders.filter { !carry.folders.contains($0) }
            carry.files += included.files.filter { !carry.files.contains($0) }
            for w in ask.workers where !shares(w.name) {
                let r = sh(ProjectWorktrees.addScript(top: c.top, name: w.name), in: c.top)
                guard r.ok, let added = ProjectWorktrees.parseAdded(r.out) else {
                    let why = r.err.split(separator: "\n").first.map(String.init) ?? "git failed"
                    failed.append("\(w.name) didn't start: its worktree couldn't be made (\(why)).")
                    continue
                }
                let brought = bringOver(carry, from: c.top, to: added.folder)
                let inside = c.prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                var cwd = inside.isEmpty ? added.folder : added.folder + "/" + inside
                if !FileManager.default.fileExists(atPath: cwd) { cwd = added.folder }
                let memory = shareMemory(lead: ask.folder, worker: cwd)
                prepared[w.name] = Prepared(worktree: .init(branch: added.branch, folder: added.folder, base: c.head), cwd: windowsPath(cwd), brought: brought, memory: memory)
            }
            if c.changes > 0, !prepared.isEmpty {
                notes.append("Your checkout has \(c.changes) file\(c.changes == 1 ? "" : "s") with uncommitted changes; they aren't in the workers' worktrees.")
            }
        }

        // Warm or cold (WarmStart): a fork of the Lead's conversation, its transcript put where each worker's Claude Code
        // will look for it.
        var warm: [String: [String]] = [:]
        var warmNotes: [String] = []
        // Started with another member's context (context_from): the session each forks (a worker's, or the Lead's), and
        // whose that is when it isn't the Lead's; or the member's digest, for its brief.
        var forkOf: [String: String] = [:]
        var forkName: [String: String] = [:]
        var borrowed: [String: (from: String, text: String)] = [:]
        let leadContext = ask.session.flatMap(context(of:))
        for w in ask.workers where shares(w.name) || prepared[w.name] != nil {
            let raw = asked.first { ($0["name"] as? String).flatMap(ProjectTools.cleanName) == w.name } ?? [:]
            let cwd = prepared[w.name]?.cwd ?? ask.folder
            if let src = sources[w.name] {
                let label = src.member.isLead ? "your" : "\(src.member.name)'s"
                if raw["context_depth"] as? String == "full" {
                    if let id = src.session, let copies = placeForFork(id, cwd: cwd) {
                        warm[w.name] = copies
                        forkOf[w.name] = id
                        if !src.member.isLead { forkName[w.name] = src.member.name }
                        if let c = context(of: id) {
                            warmNotes.append("\(w.name) is a fork of \(label) conversation, which reads ~\(ProjectReports.tokens(c)) tokens of context every turn.")
                        }
                        continue
                    }
                    warmNotes.append("\(w.name) got a digest of \(label) context instead of a fork: " + (src.session == nil ? "its Claude Code session couldn't be found." : "its transcript couldn't be found or copied."))
                }
                borrowed[w.name] = (src.member.isLead ? "you" : src.member.name, contextText(src, depth: "summary"))
                continue
            }
            let choice = WarmStart.decide(asked: raw["warm"] as? Bool ?? ask.settings["warm"] as? Bool, session: ask.session, context: leadContext)
            if let n = choice.note, !warmNotes.contains(n) { warmNotes.append(n) }
            guard choice.warm, let id = ask.session else { continue }
            if let copies = placeForFork(id, cwd: cwd) {
                warm[w.name] = copies
                forkOf[w.name] = id
            } else {
                warmNotes.append("\(w.name) started cold: your conversation's transcript couldn't be found or copied for it to fork.")
            }
        }

        // Their tabs (the window's thread again).
        return onMain {
            guard let pane = pane(ask.pane), let window = pane.host else {
                warm.values.joined().forEach { try? FileManager.default.removeItem(atPath: $0) }
                return ProjectTools.reply("Your tab closed before the workers could start.", error: true)
            }
            let starting = ask.workers.filter { shares($0.name) || prepared[$0.name] != nil }
            guard !starting.isEmpty else { return ProjectTools.reply((failed + notes).joined(separator: "\n"), error: true) }
            let wasProject = ProjectBook.led(by: pane) != nil
            let hadWorkers = ProjectBook.led(by: pane).map { !liveWorkers($0).isEmpty } ?? false
            let project = promote(pane, folder: ask.folder)
            // The Lead's handoff, kept for workers it adds later without one.
            if let h = (req.args["handoff"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty { project.handoff = h }
            if let s = (req.args["setup"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { project.setup = s }
            if let e = req.args["env"] as? [String: Any] { project.env = e.compactMapValues { $0 as? String ?? ($0 as? NSNumber)?.stringValue } }
            applySettings(ask.settings, to: project)
            planSettings[pane.paneID] = nil
            // Where this conversation is, for workers to search for what their brief leaves out.
            let leadTranscript = session(of: pane).flatMap(PromptChangesTracker.transcript)
            // Each worker's place in the project, for its ports: the lowest not taken.
            var taken = Set(project.workers.filter { $0.pane != nil }.map(\.index))
            guard let g = project.group else { return ProjectTools.reply("Couldn't make the project.", error: true) }
            var lines: [String] = []
            var started: [String] = []
            for w in starting {
                let ready = prepared[w.name]
                let index = (1...ProjectTools.maxWorkers + 4).first { !taken.contains($0) } ?? 1
                taken.insert(index)
                let end = (window.panes.lastIndex { $0.group === g } ?? window.panes.count - 1) + 1
                guard let tab = window.openProjectTab(cwd: ready?.cwd ?? ask.folder, at: end, column: pane.column, group: g, select: false,
                                                      environment: WorkerLaunch.environment(name: w.name, index: index, env: project.env)) else {
                    failed.append("\(w.name) didn't start: its tab couldn't be opened.")
                    warm[w.name]?.forEach { try? FileManager.default.removeItem(atPath: $0) }
                    continue
                }
                started.append(w.name)
                tab.customTitle = w.name
                let info = WorkerInfo(name: w.name, task: w.task, worktree: ready?.worktree, pane: tab)
                info.claims = claimed[w.name] ?? []
                info.index = index
                info.cwd = ready?.cwd ?? ask.folder
                let fork = warm[w.name] != nil ? forkOf[w.name] : nil
                if let id = fork {
                    info.forkedFrom = id
                    info.forkCopies = warm[w.name] ?? []
                }
                project.workers.append(info)
                // What the Lead knows of its part, and the code it points to, read from the Lead's folder as it is now.
                let raw = asked.first { ($0["name"] as? String).flatMap(ProjectTools.cleanName) == w.name } ?? [:]
                if raw["reports"] as? Bool == false { info.reports = false }
                let excerpts = ProjectTools.excerpts(raw["read_first"] as? [[String: Any]] ?? []) { path in
                    let full = ProjectPaths.resolve(path, in: ask.folder)
                    return (try? String(contentsOfFile: full, encoding: .utf8)) ?? (try? String(contentsOfFile: full, encoding: .isoLatin1))
                }
                let brief = ProjectTools.brief(name: w.name, task: w.task, project: project.name, worktree: ready?.worktree, files: claimed[w.name] ?? [],
                                               handoff: project.handoff, index: index, setup: project.setup, context: raw["context"] as? String ?? "",
                                               excerpts: excerpts, leadTranscript: leadTranscript, forked: fork != nil, forkedFrom: forkName[w.name],
                                               contextByUser: raw["context_by"] as? String == "user", borrowed: borrowed[w.name]?.text ?? "")
                tab.pendingCommand = workerCommand(brief: brief, project: project, worker: w.name, mode: mode, sharing: ready == nil, shell: tab.shell, fork: fork)
                if let r = ready {
                    var line = "- \(w.name): branch \(r.worktree.branch), in \(abbreviate(r.cwd))"
                    var extras: [String] = []
                    if fork != nil { extras.append("warm: a fork of \(forkName[w.name].map { "\($0)'s" } ?? "your") conversation") }
                    if let b = borrowed[w.name] { extras.append("with a digest of \(b.from == "you" ? "your" : b.from + "'s") context") }
                    if !r.brought.isEmpty { extras.append("brought over " + r.brought.joined(separator: ", ")) }
                    if r.memory { extras.append("your Claude Code memory shared") }
                    if !extras.isEmpty { line += " (" + extras.joined(separator: "; ") + ")" }
                    lines.append(line)
                } else if checkout != nil {
                    let files = claimed[w.name] ?? []
                    lines.append("- \(w.name): in your folder, " + (files.isEmpty ? "with no files of its own" : "on " + files.joined(separator: ", ")))
                }
            }
            changed()
            startEngine()
            guard !started.isEmpty else { return ProjectTools.reply((failed + notes).joined(separator: "\n"), error: true) }
            let one = started.count == 1
            var text: String
            if let c = checkout, started.contains(where: { prepared[$0] == nil }) {
                text = "Started \(ProjectTools.plural(started.count, "worker")): those with worktrees of their own made from your commit \(c.head), the rest in your folder on their own files:\n" + lines.joined(separator: "\n")
            } else if let c = checkout {
                text = "Started \(ProjectTools.plural(started.count, "worker")) in \(one ? "a worktree of its own" : "worktrees of their own"), made from your commit \(c.head):\n" + lines.joined(separator: "\n")
            } else {
                text = "Started \(ProjectTools.plural(started.count, "worker")): \(started.joined(separator: ", ")), \(one ? "in a tab" : "each in a tab") beside yours, in \(abbreviate(ask.folder))."
                let forks = started.filter { warm[$0] != nil && forkName[$0] == nil }
                if !forks.isEmpty { text += " Warm (forks of your conversation): " + forks.joined(separator: ", ") + "." }
                for n in started {
                    if let f = forkName[n] { text += " \(n) is a fork of \(f)'s conversation." }
                    if let b = borrowed[n] { text += " \(n) starts with a digest of \(b.from == "you" ? "your" : b.from + "'s") context." }
                }
            }
            for n in failed + notes + warmNotes { text += "\n" + n }
            let they = one ? "It" : "They"
            text += "\n" + (!wasProject ? "This tab is now the Lead of the project \"\(project.name)\"."
                            : hadWorkers ? "\(they) joined your project \"\(project.name)\"." : "\(they) \(one ? "is" : "are") the first worker\(one ? "" : "s") of your project \"\(project.name)\".")
            if !project.checks.isEmpty { text += " Checks (\(project.checks)) run in each worker's folder when it reports; its report says how they went." }
            if project.budgetTokens > 0 { text += " The workers' budget: \(ProjectReports.tokens(project.budgetTokens)) tokens." }
            text += " Carry on with your own part; their reports come to you (wait_for waits for one)."
            if project.handoff.isEmpty, warm.count + borrowed.count < started.count { text += " (No handoff given: a worker started cold begins from its task alone, and explores what it needs.)" }
            if checkout != nil { text += " When one is done, look at its branch and merge it." }
            text += "\n" + ProjectTools.namedMessages
            return ProjectTools.reply(text)
        }
    }

    /// settle_questions: the call itself, in the transcript, is what takes them off "Needs you" (ChatWorkers.waiting); this
    /// says what's left.
    static func settleQuestions(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            return ProjectTools.reply(ChatQuestions.reply(ChatQuestions.settles(req.args), pane.chat.shown ? pane.chat.workers.asks : nil))
        }
    }

    /// What test runs start in a worker's tab in place of Claude Code (as SOLANUM_DEV_WORKER_COMMAND does).
    static var devWorkerCommand: String?

    /// The line typed into a worker's shell: its setup, then Claude Code (in auto mode, or the mode asked for; checked
    /// against the claims when sharing the folder) pointed at its brief, kept in a file in %TEMP%\solanum-briefs.
    static func workerCommand(brief: String, project: ProjectInfo, worker: String, mode: String, sharing: Bool, shell: ShellOption?, fork: String? = nil) -> String {
        let kind: WorkerLaunch.Shell = shell?.isPowerShell != false ? .powerShell : shell?.id == "cmd" ? .cmd : .posix
        // Test runs start something other than Claude Code (no sessions, no tokens).
        let dev = devWorkerCommand ?? (CommandLine.arguments.contains("--window-test") ? ProcessInfo.processInfo.environment["SOLANUM_DEV_WORKER_COMMAND"] ?? "echo claude" : nil)
        var agent = dev ?? "claude"
        // Warm: a fork of the Lead's session (or another member's), its brief the first message.
        if let id = fork { agent = WarmStart.command(agent, session: id) }
        if dev == nil {
            agent += " --permission-mode " + mode
            if sharing, let hook = claimHookSettings() { agent += " --settings " + WorkerLaunch.quote(kind == .posix ? hook.replacingOccurrences(of: "\\", with: "/") : hook, for: kind) }
        }
        let file = briefFile(brief, project: project.name, worker: worker)
        let prompt = file.map { WorkerLaunch.briefPrompt(file: kind == .posix ? $0.replacingOccurrences(of: "\\", with: "/") : $0) }
        return WorkerLaunch.command(agent: agent, prompt: prompt ?? brief, setup: project.setup, sh: GitShell.sh, shell: kind)
    }

    /// Writes a worker's brief to %TEMP%\solanum-briefs; its path.
    static func briefFile(_ brief: String, project: String, worker: String) -> String? {
        let dir = WindowsPath.join(tempFolder, "solanum-briefs")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = WindowsPath.join(dir, "\(ProjectTools.cleanName(project) ?? "project")-\(worker).md")
        return (try? brief.write(toFile: file, atomically: true, encoding: .utf8)) != nil ? file : nil
    }

    /// Brings what git doesn't carry from the Lead's checkout into a new worktree: files copied (.env files, local
    /// settings, what .worktreeinclude names), none the worktree already has. Folders of packages and build output
    /// aren't: Windows can't clone them as APFS does, and a copy of node_modules takes minutes (the setup reinstalls
    /// them). What came.
    static func bringOver(_ carry: ProjectWorktrees.CarryOver, from top: String, to worktree: String) -> [String] {
        let fm = FileManager.default
        var brought: [String] = []
        for rel in carry.files {
            let src = top + "/" + rel, dst = worktree + "/" + rel
            guard fm.fileExists(atPath: src), !fm.fileExists(atPath: dst) else { continue }
            try? fm.createDirectory(atPath: ProjectPaths.normalize(dst + "/.."), withIntermediateDirectories: true)
            if (try? fm.copyItem(atPath: src, toPath: dst)) != nil { brought.append(rel) }
        }
        return brought
    }

    /// Shares the memory Claude Code keeps for the Lead's folder with the worker's (Core's shareMemory, as a link, and
    /// failing that, without the privilege links need, a directory junction). Whether it did.
    static func shareMemory(lead: String, worker: String) -> Bool {
        let h = ProjectPaths.normalize(home)
        if ProjectWorktrees.shareMemory(lead: ProjectPaths.normalize(lead), worker: ProjectPaths.normalize(worker), home: h) { return true }
        let from = windowsPath(ProjectWorktrees.claudeProjectFolder(for: ProjectPaths.normalize(lead), home: h) + "/memory")
        let toFolder = windowsPath(ProjectWorktrees.claudeProjectFolder(for: ProjectPaths.normalize(worker), home: h))
        let to = toFolder + "\\memory"
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: from, isDirectory: &isDir), isDir.boolValue, !FileManager.default.fileExists(atPath: to),
              let cmd = ProcessInfo.processInfo.environment["ComSpec"] else { return false }
        try? FileManager.default.createDirectory(atPath: toFolder, withIntermediateDirectories: true)
        let exited = DispatchSemaphore(value: 0)
        var status: Int32 = -1
        guard let p = HiddenProcess(executable: cmd, arguments: ["/c", "mklink", "/J", to, from], extraEnvironment: [:]) else { return false }
        p.onExit = { status = $0; exited.signal() }
        _ = exited.wait(timeout: .now() + 10)
        return status == 0 && FileManager.default.fileExists(atPath: to)
    }

    /// Diagnostics (not one of Claude's tools; asked over the pipe by hand): the calling pane's blocks, Claude Code
    /// turns and input box as Solanum reads them, and its last lines' first cell and length.
    static func debugPane(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            let t = pane.terminal
            var out: [String] = []
            out.append("lastAbs=\(t.lastAbs) cursorAbs=\(t.cursorAbs) cols=\(t.cols) rows=\(t.rows) alt=\(t.usingAlt) agent=\(pane.agent.map { "\($0.kind.name) \($0.status)" } ?? "-")")
            for b in t.blocks.suffix(3) {
                let turns = t.agentTurns(in: b)
                out.append("block \(b.command.prefix(40)) state=\(b.state) agent=\(b.isAgentSession) prompt=\(b.promptLine) out=\(b.outputLine.map(String.init) ?? "-") end=\(b.endLine.map(String.init) ?? "-") restored=\(b.restored) box=\(t.agentInputBoxTop(b).map(String.init) ?? "-") turns=\(turns.suffix(3).map { "\($0.promptLine)-\($0.promptEnd)..\($0.end)" })")
            }
            for a in max(t.firstAbs, t.lastAbs - 16)...t.lastAbs {
                guard let l = t.line(abs: a), let c = l.cells.first else { out.append("\(a): -"); continue }
                let ch = String(Character(Unicode.Scalar(c.ch) ?? " "))
                let run = l.cells.prefix { $0.ch == 0x2500 }.count
                out.append("\(a): \(ch) bg=\(c.bg) len=\(l.trimmedLength) rule=\(run) \(l.text().prefix(50))")
            }
            return ProjectTools.reply(out.joined(separator: "\n"))
        }
    }

    // MARK: Joining, leaving, telling the Lead

    /// join_project: a Claude Code session in another tab becomes a worker in a project: its tab moves into the
    /// project's group, and the Lead's told what it's doing. Its folder and branch stay.
    static func joinProject(_ req: ProjectTools.Request) -> Data {
        let summary = (req.args["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return ProjectTools.reply("Say what you're working on and what you've found (summary): it's the Lead's context for you.", error: true) }
        typealias Ask = (pane: TerminalPane, project: ProjectInfo, here: String, leadFolder: String)
        let checked: Result<Ask, ProjectTools.ProjectError> = onMain {
            guard let pane = caller(req) else { return .failure(.init(notInSolanumText)) }
            guard let window = pane.host else { return .failure(.init("This tab can't join a project.")) }
            if let found = ProjectBook.worker(pane) { return .failure(.init("You're already \"\(found.worker.name)\", a worker in \"\(found.project.name)\".")) }
            if let p = ProjectBook.led(by: pane) { return .failure(.init("You're the Lead of \"\(p.name)\"; a Lead can't join another project.")) }
            let want = (req.args["lead"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // A tab named for the Lead that runs Claude Code but isn't a project yet (one this session just opened for
            // it, say) becomes a project's Lead now, as New Project Here makes one.
            if !want.isEmpty, let lead = newLead(named: want, for: pane, in: window) {
                ProjectBook.removeOpener(of: lead)
                makeProject(lead, folder: folder(of: lead) ?? folder(of: pane) ?? home)
            }
            let projects = ProjectBook.projects.filter { $0.lead != nil }
            guard !projects.isEmpty else { return .failure(.init("There's no project in Solanum to join: a project starts when a Claude Code session starts its first worker, or from New Project Here. Or open a tab running Claude Code to be the Lead (open_tab) and join it by its name (lead).")) }
            let picked: ProjectInfo?
            if want.isEmpty {
                picked = projects.count == 1 ? projects[0] : nil
            } else {
                picked = projects.first { $0.name.lowercased() == want }
                    ?? projects.first { p in p.lead.map { title($0).lowercased().contains(want) } ?? false }
                    ?? projects.first { $0.name.lowercased().contains(want) }
            }
            guard let p = picked else {
                let names = projects.map { p in "\"\(p.name)\" (Lead: \(p.lead.map(title) ?? "?"))" }.joined(separator: ", ")
                return .failure(.init((want.isEmpty ? "There's more than one project; say which (lead): " : "No project matches \"\(want)\"; there's ") + names + "."))
            }
            guard let lead = p.lead, lead.host === window else {
                return .failure(.init("\"\(p.name)\"'s Lead is in another window. Move this tab into its window, then join."))
            }
            return .success((pane, p, folder(of: pane) ?? home, folder(of: lead) ?? p.folder))
        }
        let ask: Ask
        switch checked {
        case .failure(let e): return ProjectTools.reply(e.message, error: true)
        case .success(let a): ask = a
        }
        // A checkout of its own on another branch (its own worktree, or another clone): the Lead can see and merge it.
        var worktree: ProjectTools.Worktree?
        let mine = sh("git rev-parse --show-toplevel && git rev-parse --abbrev-ref HEAD", in: ask.here, timeout: 10)
        let leads = sh("git rev-parse --show-toplevel && git rev-parse HEAD", in: ask.leadFolder, timeout: 10)
        let m = mine.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let l = leads.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if mine.ok, leads.ok, m.count == 2, l.count == 2, !ProjectPaths.same(m[0], l[0]), m[1] != "HEAD" {
            let base = sh("git merge-base HEAD '\(l[1])' 2>/dev/null", in: ask.here, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
            if !base.isEmpty { worktree = ProjectTools.Worktree(branch: m[1], folder: m[0], base: base) }
        }
        return onMain {
            let p = ask.project, pane = ask.pane
            guard let lead = p.lead, let g = p.group, let window = lead.host, pane.host === window else {
                return ProjectTools.reply("The project ended before you could join it.", error: true)
            }
            let others = p.workers.filter { $0.pane != nil }.map(\.name)
            var name = (req.args["name"] as? String).flatMap(ProjectTools.cleanName) ?? ProjectTools.cleanName(title(pane)) ?? "worker"
            if others.contains(name) { name = (2...99).map { "\(name)-\($0)" }.first { !others.contains($0) } ?? name }
            // Into the project's group, after its last tab; the tabs it opened (a dev server, a test run) come along.
            window.regroupForProject(pane, into: g)
            for opened in ProjectBook.opened(by: pane) where ProjectBook.project(for: opened.group) == nil && opened.host === window {
                window.regroupForProject(opened, into: g)
            }
            let info = WorkerInfo(name: name, task: summary, worktree: worktree, pane: pane)
            info.joined = true
            let taken = Set(p.workers.filter { $0.pane != nil }.map(\.index))
            info.index = (1...ProjectTools.maxWorkers + 4).first { !taken.contains($0) } ?? 1
            info.session = session(of: pane)
            p.workers.append(info)
            changed()
            let place = worktree.map { "on its own branch \($0.branch), in \(abbreviate($0.folder)) (worker_diff and merge_worker work on it)" }
                ?? "in \(abbreviate(ask.here))" + (ProjectPaths.same(ask.here, ask.leadFolder) ? ", your folder" : "")
            p.pending.append("[Solanum] \"\(name)\" joined your project as a worker, \(place). What it says it's doing:\n\(summary)\n(It keeps its own conversation. tell_worker messages it; its report comes each time it finishes a turn. Merging or discarding it lets it go, leaving its tab, folder and branch; discard_worker with close: true also ends its session and closes its tab.)")
            deliverSoon()
            return ProjectTools.reply("You're now \"\(name)\", a worker in the project \"\(p.name)\"; the Lead (\(title(lead))) has been told what you're doing. Each time you finish a turn, Solanum sends it a report with your last message as the summary, so end turns with a short one: what you changed, how you checked it, what's left. Messages from it start with \"[From the Lead]\". tell_lead sends it something sooner; leave_project leaves.")
        }
    }

    /// The tab `want` names (its open_tab id, or its name) in `pane`'s window that could be made a Lead for it: running
    /// Claude Code, not `pane`'s own, not a worker or in a project already. Tabs `pane` opened first.
    private static func newLead(named want: String, for pane: TerminalPane, in window: TerminalWindow) -> TerminalPane? {
        let tabs = window.panes.filter { t in
            t !== pane && ProjectBook.project(of: t) == nil && ProjectBook.project(for: t.group) == nil && t.agent?.kind == .claude
        }
        let mine = tabs.filter { ProjectBook.opener(of: $0)?.pane == pane.paneID }
        for list in [mine, tabs] {
            if let t = list.first(where: { ProjectBook.opener(of: $0)?.id.lowercased() == want || title($0).lowercased() == want }) { return t }
        }
        for list in [mine, tabs] {
            if let t = list.first(where: { title($0).lowercased().contains(want) }) { return t }
        }
        return nil
    }

    /// leave_project: a worker that joined goes back to being a tab of its own; the Lead's told.
    static func leaveProject(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let found = ProjectBook.worker(pane) else { return ProjectTools.reply("You're not a worker in a project.", error: true) }
            let (p, w) = (found.project, found.worker)
            guard w.joined else { return ProjectTools.reply("The Lead started you for a task: finish it (or say in your summary why you can't), and the Lead lets you go.", error: true) }
            release(w, from: p)
            p.pending.append("[Solanum] \"\(w.name)\" left your project; its tab is a tab of its own again.")
            deliverSoon()
            return ProjectTools.reply("You've left \"\(p.name)\"; the Lead's been told.")
        }
    }

    /// A worker that joined, let go: out of the group, a plain tab again.
    static func release(_ w: WorkerInfo, from p: ProjectInfo) {
        p.workers.removeAll { $0 === w }
        if let pane = w.pane { pane.host?.regroupForProject(pane, into: nil) }
        changed()
    }

    /// tell_lead: a worker's message, put in the Lead's Claude Code once it's free (as reports are).
    static func tellLead(_ req: ProjectTools.Request) -> Data {
        let message = (req.args["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return ProjectTools.reply("Say what to tell the Lead.", error: true) }
        return onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let found = ProjectBook.worker(pane) else {
                return ProjectTools.reply("You're not a worker in a project, so there's no Lead to tell.", error: true)
            }
            found.project.pending.append("[Solanum] From \"\(found.worker.name)\": \(message)")
            deliverSoon()
            return ProjectTools.reply("Sent: the Lead gets it once it's free (it may be in the middle of something). Carry on unless you can't without its answer.")
        }
    }

    // MARK: Claims

    /// What a Lead's Claude Code starts with, typed after `claude` in its shell: the hook telling it what's open in "Needs
    /// you" (questionsHookFile). "" without it.
    static func questionsHookArgument(_ shell: ShellOption?) -> String {
        guard let path = questionsHookFile() else { return "" }
        let kind: WorkerLaunch.Shell = shell?.isPowerShell != false ? .powerShell : shell?.id == "cmd" ? .cmd : .posix
        return " --settings " + WorkerLaunch.quote(kind == .posix ? path.replacingOccurrences(of: "\\", with: "/") : path, for: kind)
    }

    /// The settings file with the hook, for a Lead's --settings and (QuestionsHook.settingsVariable) `claude` typed in a
    /// tab: while Settings › "Remind Claude of open questions" is on, and the user's own Claude Code settings don't have it
    /// already (an earlier Solanum put it there). Written once a launch. As on the Mac.
    static func questionsHookFile() -> String? {
        guard AppSettings.shared.remindOpenQuestions, !ClaudeSettings.hasQuestionsHook else { return nil }
        if let written = questionsHookWritten, FileManager.default.fileExists(atPath: written) { return written }
        let path = WindowsPath.join(tempFolder, "solanum-questions-hook.json")
        let settings: [String: Any] = ["hooks": ["UserPromptSubmit": [QuestionsHook.entry(QuestionsHook.command(executable: executable))]]]
        guard let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted]), (try? data.write(to: URL(fileURLWithPath: path))) != nil else { return nil }
        questionsHookWritten = path
        return path
    }
    private static var questionsHookWritten: String?

    /// The settings file sharing workers' Claude Code starts with: the hook that checks each edit against the claims.
    static func claimHookSettings() -> String? {
        let path = WindowsPath.join(tempFolder, "solanum-claims-hook.json")
        do { try ProjectClaims.hookSettings(executable: executable).write(toFile: path, atomically: true, encoding: .utf8) } catch { return nil }
        return path
    }

    /// From the hook in a sharing worker's Claude Code, before an edit: allowed, or why not (as an error). Anyone else
    /// (not a worker, or one with a worktree) is allowed.
    static func checkClaim(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req), let found = ProjectBook.worker(pane), found.worker.worktree == nil,
                  let file = req.args["file"] as? String else { return ProjectTools.reply("allow") }
            var claims: [String: [String]] = [:]
            for o in found.project.workers where !o.claims.isEmpty { claims[o.name] = o.claims }
            let rel = ProjectPaths.relative(file, cwd: req.args["cwd"] as? String, root: found.project.folder)
            switch ProjectClaims.decide(path: rel, worker: found.worker.name, claims: claims) {
            case .allow: return ProjectTools.reply("allow")
            case .deny(let why): return ProjectTools.reply(why, error: true)
            }
        }
    }

    /// claim_files, from a sharing worker: more files of its own, if no other worker has them.
    static func claimFiles(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard let found = ProjectBook.worker(pane) else { return ProjectTools.reply("Only a worker can claim files.", error: true) }
            let (p, w) = (found.project, found.worker)
            if let wt = w.worktree {
                return ProjectTools.reply("You work in a worktree of your own (\(wt.folder)), so every file there is yours already.")
            }
            // Relative to where the worker is, as it sees them; kept relative to the project's folder.
            let here = folder(of: pane) ?? p.folder
            let wanted = (req.args["files"] as? [String] ?? []).compactMap { f -> String? in
                let n = ProjectClaims.normalize(f.replacingOccurrences(of: "\\", with: "/"))
                guard !n.isEmpty else { return nil }
                if ProjectClaims.isGlob(n) {
                    let base = ProjectPaths.relative(here, cwd: nil, root: p.folder) ?? ""
                    return base.isEmpty ? n : base + "/" + n
                }
                return ProjectPaths.relative(f, cwd: here, root: p.folder)
            }
            guard !wanted.isEmpty else { return ProjectTools.reply("Name files inside the project's folder, \(p.folder).", error: true) }
            var others: [String: [String]] = [:]
            for o in p.workers where o !== w && !o.claims.isEmpty { others[o.name] = o.claims }
            let clashes = ProjectClaims.clashes([(w.name, wanted)], existing: others)
            if !clashes.isEmpty { return ProjectTools.reply("Not claimed: " + clashes.joined(separator: "; ") + ". Leave those and say in your summary what they need.", error: true) }
            w.claims += wanted.filter { !w.claims.contains($0) }
            changed()
            return ProjectTools.reply("Yours now: " + w.claims.joined(separator: ", ") + ".")
        }
    }

    // MARK: The Lead's tools for its workers

    /// The caller's project and its worker named in the call (on the window's thread).
    struct Found {
        let project: ProjectInfo
        let pane: TerminalPane
        let worker: WorkerInfo
        let leadFolder: String?
    }

    static func findWorker(_ req: ProjectTools.Request) -> Result<Found, ProjectTools.ProjectError> {
        onMain {
            guard let pane = caller(req) else { return .failure(.init(notInSolanumText)) }
            guard let p = ProjectBook.led(by: pane) else {
                return .failure(.init("Only a project's Lead can do that, and this tab isn't one."))
            }
            let name = (req.args["name"] as? String).flatMap(ProjectTools.cleanName) ?? ""
            let workers = p.workers.filter { $0.pane != nil }
            guard let w = workers.first(where: { $0.name == name }), let wp = w.pane else {
                let names = workers.map(\.name)
                return .failure(.init("There's no worker named \"\(name)\" in this project" + (names.isEmpty ? "." : "; its workers: " + names.joined(separator: ", ") + ".")))
            }
            return .success(Found(project: p, pane: wp, worker: w, leadFolder: folder(of: pane)))
        }
    }

    static func workerDiff(_ req: ProjectTools.Request) -> Data {
        let found: Found
        switch findWorker(req) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let f): found = f }
        let statOnly = req.args["stat_only"] as? Bool ?? false
        guard let wt = found.worker.worktree else {
            guard let dir = found.leadFolder else { return ProjectTools.reply("Couldn't tell where it works.", error: true) }
            let r = sh(statOnly ? "git diff --stat HEAD" : "git diff HEAD | head -c 120000", in: dir, timeout: 20)
            return ProjectTools.reply("\(found.worker.name) works in your folder, so this is everything uncommitted there, yours too:\n" + (r.out.isEmpty ? "(nothing)" : r.out))
        }
        let r = sh(ProjectReports.diffScript(base: wt.base, statOnly: statOnly), in: wt.folder, timeout: 20)
        let body = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = "\(found.worker.name), branch \(wt.branch), since \(wt.base):\n" + (body.isEmpty ? "(no changes)" : body)
        if r.out.utf8.count >= 120000 { text += "\n[cut at 120 KB: ask for stat_only, or read the files in \(wt.folder)]" }
        return ProjectTools.reply(text)
    }

    static func mergeWorker(_ req: ProjectTools.Request) -> Data {
        let found: Found
        switch findWorker(req) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let f): found = f }
        let name = found.worker.name
        guard let wt = found.worker.worktree else {
            return ProjectTools.reply("\(name) works in your folder, so its changes are already in your checkout: there's no branch to merge.", error: true)
        }
        guard let lead = found.leadFolder else { return ProjectTools.reply("Couldn't tell where your checkout is.", error: true) }
        let working: Bool = onMain {
            found.pane.refreshAgent()
            return found.pane.agent?.status == .working
        }
        if working { return ProjectTools.reply("\(name) is still working. Wait for its report.", error: true) }
        var f = ProjectReports.Facts(name: name)
        ProjectReports.parseFacts(sh(ProjectReports.factsScript(base: wt.base), in: wt.folder, timeout: 15).out, into: &f)
        if f.uncommitted > 0 {
            return ProjectTools.reply("\(name) has \(f.uncommitted) file\(f.uncommitted == 1 ? "" : "s") with uncommitted changes in \(wt.folder). Ask it to commit them (tell_worker), or commit them there yourself, then merge.", error: true)
        }
        if f.commits == 0 { return ProjectTools.reply("\(name)'s branch \(wt.branch) has no commits to merge.", error: true) }
        // Its checks (ProjectChecks), on the commit it's at now.
        let force = req.args["force"] as? Bool ?? false
        var forced = ""
        let (checksCommand, checkState) = onMain { (found.project.checks, found.worker.check) }
        if !checksCommand.isEmpty {
            let head = sh("git rev-parse --short HEAD", in: wt.folder, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
            if let gate = ProjectChecks.gate(checkState, head: head) {
                let r = ProjectChecks.refusal(gate, name: name, head: head, state: checkState, command: checksCommand, force: force)
                if r.recheck { onMain { recheck(found.worker, project: found.project) } }
                if !force { return ProjectTools.reply(r.why, error: true) }
                forced = r.why
            }
        }
        let check = ProjectReports.parseMergeCheck(sh(ProjectReports.mergeCheckScript(branch: wt.branch), in: lead, timeout: 20).out)
        if case .uncommitted(let files) = check.merge {
            return ProjectTools.reply("\(wt.branch) changes files you have uncommitted changes in: \(files.joined(separator: ", ")). git won't merge over them: commit them (or set them aside with git stash) first, then merge again. Nothing was changed.", error: true)
        }
        if case .conflicts(let files) = check.merge {
            return ProjectTools.reply("\(wt.branch) would conflict with your checkout in: \(files.joined(separator: ", ")). Merge it yourself (git merge \(wt.branch)) and resolve them; then discard_worker \(name) to clean up.", error: true)
        }
        let merged = sh(ProjectReports.mergeScript(branch: wt.branch), in: lead, timeout: 60)
        guard merged.ok else {
            let why = merged.err.trimmingCharacters(in: .whitespacesAndNewlines)
            return ProjectTools.reply("Couldn't merge \(wt.branch) (nothing was changed): \(why.isEmpty ? "git failed" : why)", error: true)
        }
        let keep = req.args["keep"] as? Bool ?? false
        var text = "Merged \(wt.branch) (\(f.commits) commit\(f.commits == 1 ? "" : "s"); \(f.shortstat)) into your checkout\(check.into.isEmpty ? "" : ", on \(check.into)"), now at \(merged.out.trimmingCharacters(in: .whitespacesAndNewlines))." + forced
        if found.worker.joined {
            text += " \(name) joined on its own, so it keeps its tab, folder and branch" + (keep ? "; it's still in the project." : "; it's no longer in the project.")
            if !keep { onMain { release(found.worker, from: found.project) } }
        } else if keep {
            text += " \(name) keeps its tab and worktree; its branch now matches what you merged, so give it more with tell_worker."
        } else {
            text += " " + cleanUp(found, branch: wt.branch, lead: lead, merged: true)
        }
        return ProjectTools.reply(text)
    }

    static func discardWorker(_ req: ProjectTools.Request) -> Data {
        let found: Found
        switch findWorker(req) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let f): found = f }
        // What it opened stays open: the Lead's told, and can close those.
        let left: String = onMain { ProjectTabs.leftOpen(ProjectBook.opened(by: found.pane).map(closeName)) }
        if found.worker.joined {
            // It came on its own: let go, its tab, folder and branch left as they are.
            let close = req.args["close"] as? Bool ?? false
            return onMain {
                found.project.letGo[found.pane.paneID] = found.worker.name
                release(found.worker, from: found.project)
                if close {
                    found.pane.host?.closePane(found.pane)
                    return ProjectTools.reply("Closed \(found.worker.name)'s tab and ended its session. It joined on its own, so its folder and branch stay as they are." + left)
                }
                return ProjectTools.reply("Let \(found.worker.name) go: it joined on its own, so its tab, folder and branch stay as they are (nothing was thrown away). To end its session and close its tab too, close_tab \(found.worker.name)." + left)
            }
        }
        guard let wt = found.worker.worktree, let lead = found.leadFolder else {
            closeWorker(found)
            return ProjectTools.reply("Closed \(found.worker.name)'s tab. It worked in your folder, so whatever it changed there stays." + left)
        }
        return ProjectTools.reply(cleanUp(found, branch: wt.branch, lead: lead, merged: false) + left)
    }

    /// Work of a worker's that its Lead's checkout doesn't have, in words; nil when there's none. (Off the window's thread.)
    private static func unmergedWork(_ w: WorkerInfo, lead: String) -> String? {
        guard let wt = w.worktree, FileManager.default.fileExists(atPath: wt.folder) else { return nil }
        let ahead = sh("git rev-list --count HEAD..\(RemoteConnection.quote(wt.branch))", in: lead, timeout: 15)
        let status = sh("git status --porcelain", in: wt.folder, timeout: 15)
        guard ahead.ok, status.ok, let commits = Int(ahead.out.trimmingCharacters(in: .whitespacesAndNewlines)) else { return "work that couldn't be checked" }
        let files = status.out.split(separator: "\n").count
        var parts: [String] = []
        if commits > 0 { parts.append("\(commits) unmerged commit\(commits == 1 ? "" : "s")") }
        if files > 0 { parts.append("\(files) uncommitted file\(files == 1 ? "" : "s")") }
        return parts.isEmpty ? nil : parts.joined(separator: " and ")
    }

    /// Stop Project, from its chip's menu: its workers' tabs close, after asking, and the project ends, its Lead a plain tab
    /// again. Work that isn't merged is kept on its branch, its worktree left, or thrown away, as the user says. A worker that
    /// joined on its own is only let go.
    static func stopProject(_ p: ProjectInfo, in window: TerminalWindow) {
        let workers = p.workers.compactMap { w in w.pane.map { (pane: $0, info: w) } }
        guard !workers.isEmpty else { return dissolve(p) }
        let lead = p.lead.flatMap(folder(of:)) ?? p.folder
        func finish(discard: Bool) {
            startThread {
                for w in workers {
                    let found = Found(project: p, pane: w.pane, worker: w.info, leadFolder: lead)
                    if w.info.joined {
                        onMain { release(w.info, from: p) }
                        continue
                    }
                    closeWorker(found)
                    // Looked at again now it's stopped: it may have gone on working while this asked.
                    if let wt = w.info.worktree, discard || unmergedWork(w.info, lead: lead) == nil { _ = cleanUp(found, branch: wt.branch, lead: lead, merged: false) }
                }
                onMain { dissolve(p) }
            }
        }
        startThread {
            let unmerged = workers.compactMap { w in unmergedWork(w.info, lead: lead).map { (name: w.info.name, what: $0) } }
            onMain {
                let n = workers.count, tabs = n == 1 ? "\(workers[0].info.name)'s tab closes" : "Its \(n) workers' tabs close"
                guard !unmerged.isEmpty else {
                    return window.ask(DialogModel(title: "Stop the project \u{201C}\(p.name)\u{201D}?",
                                                  message: "\(tabs), and the Lead is an ordinary tab again. Nothing of theirs is unmerged.", primary: "Stop Project") { finish(discard: false) })
                }
                window.ask(DialogModel(title: unmerged.count == 1 ? "\(unmerged[0].name) has work that isn't merged" : "\(unmerged.count) workers have work that isn't merged",
                                       message: unmerged.map { "\($0.name): \($0.what)" }.joined(separator: "\n") + "\n\(tabs). Keep that work on its branch, to merge later, or throw it away?",
                                       primary: "Keep Their Work", other: ("Discard It", { finish(discard: true) })) { finish(discard: false) })
            }
        }
    }

    /// Closes a worker's tab and removes its worktree and branch; what was done, for the Lead.
    static func cleanUp(_ found: Found, branch: String, lead: String, merged: Bool) -> String {
        closeWorker(found)
        // Windows won't remove a folder a process is still in: give the tab's shell and agent a moment to go.
        var r = sh(ProjectReports.discardScript(branch: branch), in: lead, timeout: 60)
        for _ in 0..<3 where !r.ok {
            Thread.sleep(forTimeInterval: 1.5)
            r = sh(ProjectReports.discardScript(branch: branch), in: lead, timeout: 60)
        }
        let last = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard r.ok else {
            return "Closed \(found.worker.name)'s tab, but its worktree couldn't be removed: \(r.err.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        if merged { return "Closed \(found.worker.name)'s tab and removed its worktree and branch." }
        return "Closed \(found.worker.name)'s tab and removed its worktree and branch \(branch)" + (last.isEmpty ? "." : " (it was at \(last); git branch \(branch) \(last) brings it back).")
    }

    /// Closes a worker's tab and waits (a few seconds at most) for its shell to have gone.
    static func closeWorker(_ found: Found) {
        onMain { found.pane.host?.closePane(found.pane) }
        for _ in 0..<50 {
            if onMain({ found.pane.host?.panes.contains { $0 === found.pane } != true }) { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        Thread.sleep(forTimeInterval: 0.3)
    }

    /// answer_worker: what a worker's asking on its screen, answered: its option picked (its number pressed, or the arrow
    /// keys to it and Return), or the Lead's own words typed where the question takes them.
    static func answerWorker(_ req: ProjectTools.Request) -> Data {
        let found: Found
        switch findWorker(req) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let f): found = f }
        let answer = (req.args["answer"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else { return ProjectTools.reply("Say the answer: an option's number or words, or your own.", error: true) }
        return onMain {
            let p = found.pane
            p.refreshAgent()
            let name = found.worker.name
            guard p.host != nil, runsAgent(p) else {
                return ProjectTools.reply("Claude Code isn't running in \(name)'s tab any more.", error: true)
            }
            guard p.agent?.status == .waiting, let q = ChatLog.agentQuestion((0..<p.terminal.rows).map { p.terminal.screen[$0].text() }, kind: p.agent?.kind) else {
                return ProjectTools.reply("\(name) isn't asking anything on its screen now (it may have been answered already). tell_worker sends it a message.", error: true)
            }
            let options = q.options.map { ($0.key, $0.label) }
            guard let picked = ProjectTools.pick(answer, from: options) else {
                let list = q.options.enumerated().map { "\($0.offset + 1). \($0.element.label)" }.joined(separator: "; ")
                return ProjectTools.reply("\"\(answer)\" matches none of \(name)'s options, and none takes your own words: \(list).", error: true)
            }
            press(q.options[picked.index].key, in: p)
            if let words = picked.typeIn {
                // The option that takes your own words opens a line for them: they go in once it's up.
                later(0.6) { [weak p] in
                    guard let p else { return }
                    p.sendPaste(words)
                    later(0.3) { [weak p] in p?.sendKeys("\r") }
                }
            }
            found.worker.askedAbout = nil
            let what = picked.typeIn.map { "\"\(q.options[picked.index].label)\", with your words: \($0)" } ?? "\"\(q.options[picked.index].label)\""
            return ProjectTools.reply("Answered \(name)'s question: \(what). It carries on; its report comes when it finishes its turn.")
        }
    }

    /// An option of a question on `pane`'s screen pressed: its number, or the arrow keys to it ("nav:from:to") and Return.
    private static func press(_ key: String, in pane: TerminalPane) {
        let parts = key.split(separator: ":")
        guard parts.count == 3, parts[0] == "nav", let from = Int(parts[1]), let to = Int(parts[2]) else { return pane.sendKeys(key) }
        pane.sendKeys(String(repeating: to > from ? "\u{1b}[B" : "\u{1b}[A", count: abs(to - from)))
        later(0.15) { [weak pane] in pane?.sendKeys("\r") }
    }

    static func tellWorker(_ req: ProjectTools.Request) -> Data {
        let message = (req.args["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // A worker telling another in its project (the Lead gets a copy).
        let fromWorker: Data? = onMain {
            guard let pane = caller(req), let mine = ProjectBook.worker(pane) else { return nil }
            let (p, me) = (mine.project, mine.worker)
            guard !message.isEmpty else { return ProjectTools.reply("Say what to tell it.", error: true) }
            let name = (req.args["name"] as? String).flatMap(ProjectTools.cleanName) ?? ""
            let others = liveWorkers(p).filter { $0 !== me }
            guard let w = others.first(where: { $0.name == name }), let target = w.pane else {
                if name == me.name { return ProjectTools.reply("That's you.", error: true) }
                let names = others.map(\.name)
                return ProjectTools.reply("There's no other worker named \"\(name)\" in this project" + (names.isEmpty ? "." : "; the others: " + names.joined(separator: ", ") + ".") + " tell_lead reaches the Lead.", error: true)
            }
            let waiting = waiters[target.paneID] != nil
            if let why = send(withNotes("[From \(me.name), another worker in the project] " + message, for: w), to: target) {
                return ProjectTools.reply("Couldn't tell \(name): \(why)", error: true)
            }
            p.pending.append("[Solanum] \"\(me.name)\" told \"\(name)\": \(message)")
            deliverSoon()
            target.refreshAgent()
            return ProjectTools.reply("Sent to \(name)" + (waiting ? ", which was waiting for messages and has it now" : target.agent?.status == .working ? "; it reads it when it can" : "") + ". The Lead gets a copy.")
        }
        if let fromWorker { return fromWorker }
        let found: Found
        switch findWorker(req) { case .failure(let e): return ProjectTools.reply(e.message, error: true); case .success(let f): found = f }
        let interrupt = req.args["interrupt"] as? Bool ?? false
        guard !message.isEmpty || interrupt else { return ProjectTools.reply("Say what to tell it.", error: true) }
        // Stopped first, when asked: Esc until it's stayed stopped (AgentStop), then the message.
        var stopped = false
        if interrupt {
            switch stop(found.worker, found.pane, silently: message.isEmpty) {
            case .failure(let e): return ProjectTools.reply(e.message, error: true)
            case .success(let was): stopped = was
            }
            if message.isEmpty {
                return ProjectTools.reply(stopped ? "Interrupted \(found.worker.name): it's stopped and waits for you (tell_worker). Anything it runs in the background goes on."
                                          : "\(found.worker.name) wasn't working; it waits for you.")
            }
        }
        return onMain {
            let p = found.pane
            let name = found.worker.name
            // Waiting for messages (wait_for): it gets it there.
            if waiters[p.paneID] != nil {
                waiters[p.paneID, default: []].append(withNotes("[From the Lead] " + message, for: found.worker))
                return ProjectTools.reply("Sent to \(name), which was waiting for messages (wait_for) and has it now.")
            }
            p.refreshAgent()
            guard p.host != nil, runsAgent(p), let a = p.agent else {
                return ProjectTools.reply("Claude Code isn't running in \(name)'s tab any more.", error: true)
            }
            if a.status == .waiting {
                return ProjectTools.reply("\(name) is waiting on a question in its tab (a permission or a choice): answer it with answer_worker; a message now would be taken as the answer.", error: true)
            }
            p.sendPaste(withNotes("[From the Lead] " + message, for: found.worker))
            later(0.4) { [weak p] in p?.sendKeys("\r") }
            return ProjectTools.reply(stopped ? "Interrupted \(name), and gave it your message." : a.status == .working ? "Sent; \(name) is working and will read it when it can." : "Sent to \(name).")
        }
    }

    /// Stops what a worker's doing, keeping all it has: Esc, pressed again while it goes on with what was in its queue. Off
    /// the window's thread. Whether it was working; `silently`: no report of the turn it's cut short (the Lead did it).
    private static func stop(_ w: WorkerInfo, _ pane: TerminalPane, silently: Bool) -> Result<Bool, ProjectTools.ProjectError> {
        var pressed = 0, at = Date.distantPast
        while true {
            let step: AgentStop.Step? = onMain {
                pane.refreshAgent(now: true)
                guard pane.host != nil, runsAgent(pane), let a = pane.agent else { return nil }
                let s = AgentStop.step(working: a.status == .working || a.status == .waiting, pressed: pressed, sincePress: Date().timeIntervalSince(at))
                if s == .press {
                    if pressed == 0, silently { w.stoppedByLead = Date() }
                    pane.sendKeys("\u{1b}")
                }
                return s
            }
            switch step {
            case nil: return .failure(.init("Claude Code isn't running in \(w.name)'s tab any more."))
            case .stopped?: return .success(pressed > 0)
            case .gaveUp?: return .failure(.init("\(w.name) is still working after \(pressed) tries to stop it; nothing was sent. Look at its tab (read_tab), or ask the user to."))
            case .press?:
                pressed += 1
                at = Date()
            case .wait?: break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    // MARK: Status

    /// What a pane's agent is doing, in words for Claude.
    static func state(_ p: TerminalPane) -> String {
        if p.host == nil { return "its tab's shell has ended" }
        if p.pendingCommand != nil || p.terminal.currentBlock == nil { return "starting" }
        p.refreshAgent()
        guard let a = p.agent else { return "not running: Claude Code ended in its tab" }
        switch a.status {
        case .working: return "working"
        case .waiting: return "waiting for an answer in its tab (a permission or a question)"
        case .done: return "done: finished its turn"
        case .failed: return "stopped with an error"
        }
    }

    /// project_status: who's in the caller's project and how each is doing, with each worktree's commits (read here).
    static func projectStatus(_ req: ProjectTools.Request) -> Data {
        typealias Row = (name: String, state: String, started: Date, worktree: ProjectTools.Worktree?, session: String?, usage: ProjectUsage.Tokens?, check: ProjectChecks.State?)
        typealias Extra = (usage: ProjectUsage.Tokens, settings: String, collisions: [ProjectCollisions.Collision], notes: Int)
        let gathered: Result<(header: String, rows: [Row], lead: String?, extra: Extra?), ProjectTools.ProjectError> = onMain {
            guard let pane = caller(req) else { return .failure(.init(notInSolanumText)) }
            guard let p = ProjectBook.project(of: pane) else {
                return .success(("This tab isn't in a project yet: it becomes one when you start workers (start_workers).", [], nil, nil))
            }
            let me = ProjectBook.worker(pane)?.worker
            var header = "Project \"\(p.name)\"" + (p.lead === pane ? " (you're its Lead)" : me.map { " (you're its worker \"\($0.name)\")" } ?? "") + ":"
            // Reports not pasted in yet come with it, and so aren't pasted later.
            if p.lead === pane, !p.pending.isEmpty {
                header = ProjectReports.message(p.pending) + "\n\n" + header
                p.pending = []
            }
            if let lead = p.lead, let id = session(of: lead) { p.leadSession = id }
            let rows: [Row] = p.workers.compactMap { info in
                guard let w = info.pane else { return nil }
                if let id = session(of: w) { info.session = id }
                return (info.claims.isEmpty ? info.name : "\(info.name) (files: \(info.claims.joined(separator: ", ")))", state(w), info.started, info.worktree, info.session,
                        usage(of: info), info.check)
            }
            let settings = ProjectSettings.brief(project: p.name, checks: p.checks, budget: p.budgetTokens, used: usage(of: p).total, spent: p.budgetLevel == .spent)
            return .success((header, rows, p.leadSession, (usage(of: p), settings, p.collisions, p.notes.count)))
        }
        switch gathered {
        case .failure(let e): return ProjectTools.reply(e.message, error: true)
        case .success(let s):
            var lines = [s.header]
            if s.rows.isEmpty, s.header.hasPrefix("Project") { lines.append("No workers running.") }
            let now = Date()
            var written = 0, read = 0
            for r in s.rows {
                let mins = Int(now.timeIntervalSince(r.started) / 60)
                var line = "- \(r.name): \(r.state), started \(mins == 0 ? "under a minute" : "\(mins) min") ago"
                let t = transcript(r.session)
                // Tokens from the running count (all of the transcript), else from its end.
                let counted = r.usage.map { (output: $0.output, input: $0.read, context: t.usage?.context ?? 0) } ?? t.usage
                let progress = ProjectReports.progressLine(t.activity, usage: counted, now: now)
                if !progress.isEmpty { line += "; " + progress }
                if let c = r.check { line += "; " + ProjectChecks.brief(c) }
                written += counted?.output ?? 0
                read += counted?.input ?? 0
                if let wt = r.worktree {
                    line += "; branch \(wt.branch) in \(abbreviate(wt.folder))"
                    if !FileManager.default.fileExists(atPath: wt.folder) {
                        line += ", whose folder is gone"
                    } else if let p = ProjectWorktrees.parseProgress(sh(ProjectWorktrees.progressScript(base: wt.base), in: wt.folder, timeout: 10).out) {
                        line += ": " + ProjectWorktrees.describeProgress(commits: p.commits, uncommitted: p.uncommitted, committedFiles: p.committedFiles)
                    }
                }
                lines.append(line)
            }
            if let x = s.extra {
                // Workers gone from the project still count.
                let past = x.usage.total - (written + read)
                if past > 0, x.usage.total > 0 { written = x.usage.output; read = x.usage.read }
                if !x.settings.isEmpty { lines.append(x.settings) }
                for c in x.collisions { lines.append("Both changed: " + ProjectCollisions.message(c).replacingOccurrences(of: "[Solanum] ", with: "")) }
                if x.notes > 0 { lines.append("The notes board has \(ProjectTools.plural(x.notes, "note")) (read_notes).") }
            }
            if !s.rows.isEmpty || (s.extra?.usage.total ?? 0) > 0 {
                let lead = transcript(s.lead).usage
                var total = "Tokens so far: workers \(ProjectReports.tokens(written)) written, \(ProjectReports.tokens(read)) read"
                if let lead {
                    total += "; the Lead \(ProjectReports.tokens(lead.output)) written, \(ProjectReports.tokens(lead.input)) read"
                    total += "; together \(ProjectReports.tokens(written + lead.output)) written, \(ProjectReports.tokens(read + lead.input)) read"
                }
                lines.append(total + ".")
            }
            return ProjectTools.reply(lines.joined(separator: "\n"))
        }
    }

    /// A session's activity and tokens, from its transcript (off the window's thread).
    static func transcript(_ id: String?) -> (activity: ClaudeTranscript.Activity?, usage: (output: Int, input: Int, context: Int)?) {
        guard let id, let path = PromptChangesTracker.transcript(id), let data = ClaudeTranscript.tail(of: path, bytes: 64 << 20) else { return (nil, nil) }
        return (ClaudeTranscript.activity(data), ClaudeTranscript.usage(data))
    }

    static func listAgents() -> String {
        var lines: [String] = []
        for p in allPanes {
            p.refreshAgent()
            guard let a = p.agent, runsAgent(p) else { continue }
            let name = String(title(p).drop { !$0.isLetter && !$0.isNumber })
            var role = ""
            if let proj = ProjectBook.led(by: p) { role = ", Lead of \"\(proj.name)\"" } else if let w = ProjectBook.worker(p) { role = ", worker in \"\(w.project.name)\"" }
            let dir = folder(of: p).map(abbreviate) ?? "?"
            lines.append("- \(name) (\(a.kind.name)\(role)): \(state(p)), in \(dir)")
        }
        return lines.isEmpty ? "No agents are running in Solanum." : lines.joined(separator: "\n")
    }

    // MARK: The chat's cards

    /// Whether `pane` shows a plan's card (its chat, once it has one, sets this); without it the Lead writes the plan out.
    static var showsPlanCard: (TerminalPane) -> Bool = { $0.chat.shown }

    /// propose_plan: checked as start_workers would check it, and kept for the chat's card.
    static func proposePlan(_ req: ProjectTools.Request) -> Data {
        onMain {
            guard let pane = caller(req) else { return notInSolanum }
            guard pane.host != nil else { return ProjectTools.reply("This tab can't start workers.", error: true) }
            if ProjectBook.worker(pane) != nil { return ProjectTools.reply("You're a worker: only the project's Lead starts workers.", error: true) }
            let existing = ProjectBook.led(by: pane)?.workers.filter { $0.pane != nil }.map(\.name) ?? []
            if case .failure(let e) = ProjectTools.validate(req.args["workers"] as? [[String: Any]] ?? [], existing: existing, room: ProjectTools.maxWorkers - existing.count) {
                return ProjectTools.reply(e.message, error: true)
            }
            ProjectBook.plans[pane.paneID] = (req.args, Date())
            // Its warm, checks and budget go with the workers when they start (the card's Start passes the workers only).
            var settings: [String: Any] = [:]
            for k in ProjectSettings.keys { if let v = req.args[k] { settings[k] = v } }
            planSettings[pane.paneID] = settings.isEmpty ? nil : settings
            changed()
            if showsPlanCard(pane) {
                return ProjectTools.reply("The plan is in front of the user, as a card in the chat with Start, Keep it all here and Edit buttons. Stop here and wait for their answer. If they start it from the card, Solanum starts the workers and tells you in a \"[Solanum]\" message; if they answer in words, act on that.")
            }
            return ProjectTools.reply("Solanum has the plan, but this tab shows no card for it yet: write it out for the user in a few lines (each worker's name and task, and what you'll keep), then stop and wait for their answer. If they agree, start_workers with it; if they answer otherwise, act on that.")
        }
    }

    // MARK: Starting a project

    /// New Project Here: the tab becomes a project at once, with Claude Code in it as the Lead, told so. Claude Code
    /// already running there is used: as it is, when it has Solanum's tools; else restarted in place with --continue (it
    /// keeps the conversation), since a session only loads the tools it had when it started. A tab at a shell prompt
    /// starts Claude Code; only a tab busy with something else gets a new tab beside it. Solanum's MCP server is
    /// registered with Claude Code first, if it isn't.
    static func newProjectHere(_ window: TerminalWindow, pane picked: TerminalPane? = nil, setup: ProjectSetup? = nil) {
        guard !window.panes.isEmpty else { return }
        let pane = picked ?? window.activePane
        guard pane.sshArguments == nil else {
            TerminalWindow.postNotice(NoticeRules.Card(title: "Projects", mark: .failed, lines: ["Projects run Claude Code on this PC; this tab is on an ssh host."]), about: pane)
            return
        }
        if ProjectBook.project(of: pane) != nil { _ = MessageBeep(UINT(0x30)); return }
        // The New project sheet comes first (folder, name, a first message, the workers' settings), as on the Mac.
        guard let setup else {
            return ProjectSheetsWindows.newProject(for: pane, in: window) { [weak window, weak pane] chosen in
                guard let window, let pane else { return }
                newProjectHere(window, pane: pane, setup: chosen)
            }
        }
        // The Lead's introduction, then the user's choices for its workers, then their first message, as each can go in.
        let introduce: (TerminalPane, TimeInterval) -> Void = { lead, after in
            ProjectSetup.chosen[lead.paneID] = setup
            tellWhenReady(lead, ProjectTools.leadIntro + "\n\n" + setup.note, after: after)
            if !setup.firstMessage.isEmpty { tellWhenReady(lead, setup.firstMessage, after: after + 6) }
        }
        let go = { [weak window, weak pane] in
            guard let window, let pane else { return }
            pane.refreshAgent()
            let here = folder(of: pane) ?? home
            let elsewhere = ProjectPaths.normalize(setup.folder).lowercased() != ProjectPaths.normalize(here).lowercased()
            if !elsewhere, runsClaude(pane) {
                makeProject(pane, folder: setup.folder, name: setup.name)
                if sessionHasTools(pane) {
                    introduce(pane, 0)
                } else {
                    // Restarted where it is, keeping its conversation, so it loads the tools.
                    pane.sendKeys("/exit")
                    later(0.3) { [weak pane] in pane?.sendKeys("\r") }
                    pane.pendingCommand = "claude --continue" + questionsHookArgument(pane.shell)
                    introduce(pane, 2)
                }
            } else if !elsewhere, pane.atPrompt, pane.typeCommand("claude" + questionsHookArgument(pane.shell)) {
                makeProject(pane, folder: setup.folder, name: setup.name)
                introduce(pane, 1)
            } else {
                // Busy with something else, or another folder: Claude Code in a tab of its own beside it.
                guard let t = window.openProjectTab(cwd: setup.folder, at: (window.panes.firstIndex { $0 === pane } ?? window.panes.count - 1) + 1,
                                                    column: pane.column, group: nil, select: true) else { return }
                t.pendingCommand = "claude" + questionsHookArgument(t.shell)
                makeProject(t, folder: setup.folder, name: setup.name)
                introduce(t, 1)
            }
        }
        ClaudeMCP.status(ProjectTools.serverName) { status in
            if status == .registered { return go() }
            ClaudeMCP.register(ProjectTools.serverName) { outcome in
                switch outcome {
                case .ok, .skipped: go()
                case .failed(let why):
                    TerminalWindow.postNotice(NoticeRules.Card(title: "Couldn't start a project", mark: .failed,
                                                               lines: ["Solanum's MCP server couldn't be registered with Claude Code: \(why)"]), about: pane)
                }
            }
        }
    }

    /// The tab made a project's Lead now, before it has workers.
    static func makeProject(_ pane: TerminalPane, folder: String, name: String? = nil) {
        let p = promote(pane, folder: folder, name: name)
        // Idle at its prompt already: messages for it (a worker joining, a question) can go in now, not only after its
        // first turn.
        pane.refreshAgent()
        if pane.agent?.status == .done, p.leadStoppedAt == nil { p.leadStoppedAt = Date() }
        changed()
    }

    /// Whether the Claude Code session in `pane` loaded Solanum's MCP server: a Solanum among the processes under it.
    static func sessionHasTools(_ pane: TerminalPane) -> Bool {
        ProcessTree.descendantNames(of: pane.shellProcessID).contains { $0 == "solanum" || $0 == "solanum-test" }
    }

    /// Types `text` into Claude Code in `pane` and sends it, once it's running there and ready for input (waiting
    /// `after` seconds first, for one that's starting).
    static func tellWhenReady(_ pane: TerminalPane, _ text: String, after: TimeInterval = 0) {
        let deadline = Date().addingTimeInterval(after + 60)
        func look() {
            guard pane.host != nil, Date() < deadline else { return }
            pane.refreshAgent()
            guard runsClaude(pane), AgentChats.readyForPaste(status: pane.agent?.status, quietFor: Date().timeIntervalSince(pane.lastOutputAt)) else {
                return later(0.3, look)
            }
            pane.sendPaste(text)
            later(0.3) { [weak pane] in pane?.sendKeys("\r") }
        }
        later(after, look)
    }

    // MARK: The palette

    static func paletteItems(for window: TerminalWindow) -> [PaletteItem] {
        var items = [PaletteItem(title: "Projects: Let Claude Code Start Workers", category: "registers Solanum's MCP server with Claude Code") { [weak window] in
            connectClaude(about: window?.activePane)
        }]
        // Not offered in a tab that's already a project's.
        if !window.panes.isEmpty, ProjectBook.project(of: window.activePane) == nil {
            items.append(PaletteItem(title: "Projects: New Project Here", category: "Claude Code in this tab, able to start workers") { [weak window] in
                if let window { newProjectHere(window) }
            })
        }
        return items
    }

    /// Registers the MCP server with Claude Code for every project (`claude mcp add --scope user solanum …`).
    static func connectClaude(about pane: TerminalPane?) {
        ClaudeMCP.register(ProjectTools.serverName) { outcome in
            let text: String
            var ok = false
            switch outcome {
            case .ok:
                text = "Claude Code can now start workers: in a Claude Code session started in a Solanum tab (start a new one), ask for work to be split, or say \"in parallel\"."
                ok = true
            case .skipped: text = "Skipped (test run)."
            case .failed(let why): text = "Couldn't register the Solanum MCP server with Claude Code: \(why)"
            }
            let card = NoticeRules.Card(title: ok ? "Projects are on" : "Projects", mark: ok ? .finished : .failed, lines: [text])
            if let pane { TerminalWindow.postNotice(card, about: pane) } else { TerminalWindow.postAppNotice(card) }
        }
    }
}
