import Foundation
import WinSDK

// The Projects flow's sheets on Windows, as the Mac's (ProjectSheets.swift), on Sheet:
// - New project (New Project Here on the Agents side, or the palette's): its folder and name, a first message for the
//   Lead, what the workers may do without asking, whether they start from the last commit or with your uncommitted
//   changes, and how many may run at once. Its answers start the project (Projects.newProjectHere with them).
// - New worker ("+ New worker" on a project's Agents side): its name and task, the context it starts with (none, a copy
//   of the Lead's or a worker's, words of your own, or the Lead's to decide), whether it gets a worktree of its own and
//   whether it reports to the Lead. Started through start_workers, as the Lead would start it, and the Lead is told (or,
//   when it's the Lead's to decide, asked to start it).
// - Clean up old worktrees (the Agents side's "N old worktrees · Clean up…"): the repository's worktrees no one's in,
//   each with what removing it loses, and a button that removes the ticked ones.
// What they ask and say is Core's (ProjectSetup, NewWorkerForm, GitWorktree), the Mac's words.

enum ProjectSheetsWindows {
    /// For tests: what Start project would start (no Claude Code is started in a test).
    nonisolated(unsafe) static var startProjectForTest: ((ProjectSetup) -> Void)?
    /// For tests: start_workers' answer for the New worker sheet's arguments, instead of starting one.
    nonisolated(unsafe) static var startWorkerForTest: (([String: Any]) -> (String, Bool))?

    private static func expand(_ typed: String) -> String {
        let raw = typed.trimmingCharacters(in: .whitespaces)
        let full = raw == "~" ? Projects.home : raw.hasPrefix("~/") || raw.hasPrefix("~\\") ? Projects.home + "\\" + raw.dropFirst(2) : raw
        return Projects.windowsPath(full)
    }

    private static func isFolder(_ path: String) -> Bool {
        var dir: ObjCBool = false
        return !path.isEmpty && FileManager.default.fileExists(atPath: path, isDirectory: &dir) && dir.boolValue
    }

    /// A folder's last part, for the project's name.
    private static func lastPart(_ path: String) -> String {
        ProjectPaths.normalize(path).split(separator: "/").last.map(String.init) ?? ""
    }

    // MARK: New project

    /// The New project sheet for `pane` (its folder and name filled in); `start` gets what was chosen.
    static func newProject(for pane: TerminalPane, in window: TerminalWindow, start: @escaping (ProjectSetup) -> Void) {
        let folder = Projects.folder(of: pane) ?? Projects.home
        let sheet = Sheet(width: 560)
        let folderField = sheet.field(ProjectPaths.abbreviate(folder, home: Projects.home), placeholder: "~/Projects/…")
        let nameField = sheet.field(lastPart(folder), placeholder: "Name")
        let messageField = sheet.field("", placeholder: ProjectSetup.messagePlaceholder, lines: 4)
        let atMostField = sheet.field("\(ProjectSetup.defaultAtMost)", placeholder: "\(ProjectSetup.defaultAtMost)")
        atMostField.centred = true
        var mode = ProjectSetup.defaultMode, include = 0
        // The folder's git state, read in the background (again when another folder is typed): "git repo · on main · 2
        // uncommitted files".
        var facts: ProjectSetup.Facts?
        var factsOf = ""
        func readFacts(_ dir: String) {
            guard dir != factsOf else { return }
            factsOf = dir
            facts = nil
            startThread {
                let r = Projects.sh(ProjectSetup.factsScript, in: dir, timeout: 5)
                TerminalWindow.onAnyWindowThread {
                    guard factsOf == dir else { return }
                    facts = ProjectSetup.parseFacts(ok: r.ok, output: r.out)
                    sheet.redraw()
                }
            }
        }
        readFacts(folder)
        // Whether what's typed is a folder, looked at again only when it changes.
        var checked = (typed: "", dir: "", exists: false)
        func folderNow() -> (dir: String, exists: Bool) {
            if checked.typed != folderField.text || checked.dir.isEmpty {
                let dir = expand(folderField.text)
                checked = (folderField.text, dir, isFolder(dir))
                if checked.exists { readFacts(dir) }
            }
            return (checked.dir, checked.exists)
        }
        let submit: () -> Void = {
            let (dir, exists) = folderNow()
            guard exists else { _ = MessageBeep(UINT(0x30)); return sheet.redraw() }
            let name = nameField.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let setup = ProjectSetup(folder: dir, name: name.isEmpty ? lastPart(dir) : name,
                                     firstMessage: messageField.text.trimmingCharacters(in: .whitespacesAndNewlines),
                                     mode: ProjectSetup.modes[mode].mode, includeChanges: include == 1, uncommitted: facts?.uncommitted ?? 0,
                                     atMost: ProjectSetup.atMost(atMostField.text))
            sheet.close()
            if let test = startProjectForTest { test(setup) } else { start(setup) }
        }
        sheet.onSubmit = submit
        sheet.content = { p in
            let pad: Float = 26, inner = p.width - pad * 2
            var y: Float = 24
            p.title("New project", glyph: 0xE734, x: pad, y: y, width: inner)
            y += 40
            // Folder and name, side by side.
            let nameW: Float = 200, folderW = inner - nameW - 14
            p.fieldLabel("Folder", x: pad, y: y, width: folderW)
            p.fieldLabel("Name", x: pad + folderW + 14, y: y, width: nameW)
            y += 22
            p.place(folderField, x: pad, y: y, width: folderW, height: 36)
            p.place(nameField, x: pad + folderW + 14, y: y, width: nameW, height: 36)
            y += 42
            // Said as it's typed: no folder there.
            let (dir, exists) = folderNow()
            if !exists {
                y += p.error(dir.isEmpty ? "Type the project's folder." : "There's no folder at \(dir).", x: pad, y: y, width: inner) + 16
            } else {
                y += p.hint(ProjectSetup.factsLine(facts), x: pad, y: y, width: inner) + 16
            }
            p.fieldLabel("First message to the Lead", extra: "(optional)", x: pad, y: y, width: inner)
            y += 22
            p.place(messageField, x: pad, y: y, width: inner, height: 92)
            y += 92 + 22
            p.line(y, from: pad, to: pad + inner)
            y += 18
            p.text("WORKERS", x: pad, y: y, width: inner, pixels: 11, semibold: true, alpha: 0.55)
            y += 28
            p.fieldLabel("What they may do without asking", x: pad, y: y, width: inner)
            y += 24
            p.segments(ProjectSetup.modes.map(\.title), picked: mode, id: "mode", x: pad, y: y, width: inner) { mode = $0; sheet.redraw() }
            y += 40
            y += p.hint(ProjectSetup.modes[mode].hint, x: pad, y: y, width: inner) + 18
            // A choice only when there's one to make: with uncommitted changes, whether the workers get them too.
            let n = facts?.uncommitted ?? 0
            if n > 0 {
                p.fieldLabel("Start them from", x: pad, y: y, width: inner)
                y += 24
                p.segments(ProjectSetup.startFromChoices(n), picked: include, id: "from", x: pad, y: y, width: inner) { include = $0; sheet.redraw() }
                y += 48
            } else {
                y += p.hint(ProjectSetup.noChangesHint, x: pad, y: y, width: inner) + 18
            }
            p.fieldLabel("At most", x: pad, y: y + 9, width: 80)
            p.place(atMostField, x: pad + 70, y: y, width: 60, height: 36)
            p.text(ProjectSetup.atMostWords, x: pad + 144, y: y + 9, width: inner - 144, pixels: 12.5, alpha: 0.75)
            y += 36 + 22
            // The buttons, on the card's strip.
            p.footer(y)
            y += 18
            p.text("Or Ctrl+Shift+P › Projects: New Project Here", x: pad, y: y + 8, width: inner - 250, pixels: 11.5, alpha: 0.55)
            let w = p.button("Start project", id: "start", right: pad + inner, y: y, primary: true) { submit() }
            p.button("Cancel", id: "cancel", right: pad + inner - w - 8, y: y, primary: false) { sheet.close() }
            return y + 32 + 18
        }
        window.showSheet(sheet)
    }

    // MARK: New worker

    /// The New worker sheet for the project whose Lead runs in `lead`.
    static func addWorker(to lead: TerminalPane, in window: TerminalWindow) {
        guard let project = ProjectBook.led(by: lead) else { return }
        let live = Projects.liveWorkers(project).map(\.name)
        let suggested = NewWorkerForm.suggestedName(taken: Set(project.workers.map(\.name)))
        let sheet = Sheet(width: 520)
        let nameField = sheet.field("", placeholder: suggested)
        let taskField = sheet.field("", placeholder: NewWorkerForm.taskPlaceholder, lines: 4)
        let filesField = sheet.field("", placeholder: NewWorkerForm.filesPlaceholder)
        let contextField = sheet.field("", placeholder: NewWorkerForm.contextPlaceholder, lines: 4)
        var own = true, reports = true
        var problem: String?
        var starting = false, sent = false
        var context = NewWorkerForm.Context.nothing
        let members = ["lead"] + live
        var from = "lead"
        var whole = false
        // Each member's context size, for Whole conversation's cost (nil inside: no session to read it from).
        var sizes: [String: Int?] = [:]
        func measure(_ m: String) {
            guard sizes[m] == nil, case .success(let src) = Projects.contextSource(m, lead: lead) else { return }
            startThread {
                let n = src.session.flatMap(Projects.context(of:))
                TerminalWindow.onAnyWindowThread {
                    sizes[m] = .some(n)
                    sheet.redraw()
                }
            }
        }
        let submit: () -> Void = {
            guard !starting, !sent else { return }
            let name = NewWorkerForm.name(typed: nameField.text, suggested: suggested)
            let task = taskField.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let written = contextField.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let why = NewWorkerForm.problem(task: task, context: context == .leadDecides ? .nothing : context, written: written) {
                problem = why
                return sheet.redraw()
            }
            if context == .leadDecides {
                // The Lead's to decide: nothing starts here; the Lead is asked to start it.
                Projects.tell(lead, NewWorkerForm.askLead(name: name, task: task))
                sent = true
                problem = nil
                sheet.redraw()
                Projects.later(1.2) { sheet.close() }
                return
            }
            let args = NewWorkerForm.arguments(name: name, task: task, context: context, from: from, whole: whole, written: written,
                                               own: own, reports: reports, files: filesField.text, mode: ProjectSetup.chosen[lead.paneID]?.mode)
            starting = true
            problem = nil
            sheet.redraw()
            let done: (String, Bool) -> Void = { reply, failed in
                starting = false
                if failed {
                    problem = reply
                    return sheet.redraw()
                }
                sheet.close()
                Projects.tell(lead, NewWorkerForm.started(name: name, task: task, context: context, from: from, whole: whole, reports: reports))
            }
            if let test = startWorkerForTest {
                let (reply, failed) = test(args)
                done(reply, failed)
            } else {
                Projects.call("start_workers", args, for: lead, done: done)
            }
        }
        sheet.onSubmit = submit
        sheet.content = { p in
            let pad: Float = 26, inner = p.width - pad * 2
            var y: Float = 24
            p.text("New worker", x: pad, y: y, width: inner - 160, pixels: 18, semibold: true)
            p.text(project.name, x: pad + inner - 160, y: y + 4, width: 160, pixels: 11.5, alpha: 0.55, align: .right)
            y += 38
            p.fieldLabel("Name", x: pad, y: y, width: inner)
            y += 22
            p.place(nameField, x: pad, y: y, width: inner, height: 36)
            y += 36 + 16
            p.fieldLabel("Task", x: pad, y: y, width: inner)
            y += 22
            p.place(taskField, x: pad, y: y, width: inner, height: 92)
            y += 92 + 16
            // Its context.
            p.fieldLabel("Context", x: pad, y: y, width: inner)
            y += 22
            p.segments(NewWorkerForm.contextTitles, picked: context.rawValue, id: "context", x: pad, y: y, width: inner) { i in
                context = NewWorkerForm.Context(rawValue: i) ?? .nothing
                problem = nil
                if context == .copy { measure(from) }
                // Write it: the keyboard goes to the box it's written in.
                if context == .write { sheet.focus(contextField) }
                sheet.redraw()
            }
            y += 40
            switch context {
            case .copy:
                // Whose: a dropdown of the Lead and the workers; and how much: a summary, or the whole conversation.
                let dw: Float = 170
                p.dropdown(NewWorkerForm.title(from), id: "from", x: pad, y: y, width: dw) {
                    members.map { m in
                        MenuItem(title: NewWorkerForm.title(m), isChecked: m == from) {
                            from = m
                            measure(m)
                            sheet.redraw()
                        }
                    }
                }
                p.segments(NewWorkerForm.depthTitles, picked: whole ? 1 : 0, id: "depth", x: pad + dw + 10, y: y, width: inner - dw - 10) { i in
                    whole = i == 1
                    if whole { measure(from) }
                    sheet.redraw()
                }
                y += 40
                y += p.hint(NewWorkerForm.contextHint(.copy, whole: whole, size: sizes[from]), x: pad, y: y, width: inner) + 16
            case .write:
                p.place(contextField, x: pad, y: y, width: inner, height: 92)
                y += 92 + 8
                y += p.hint(NewWorkerForm.contextHint(.write, whole: false, size: nil), x: pad, y: y, width: inner) + 16
            default:
                y += p.hint(NewWorkerForm.contextHint(context, whole: false, size: nil), x: pad, y: y, width: inner) + 16
            }
            let name = NewWorkerForm.name(typed: nameField.text, suggested: suggested)
            if context == .leadDecides {
                if let problem { y += p.error(problem, x: pad, y: y, width: inner) + 12 }
                p.footer(y)
                y += 18
                if sent {
                    p.text("\u{2713}  Sent to the Lead", x: pad, y: y + 7, width: inner, semibold: true)
                } else {
                    let w = p.button("Send to the Lead", id: "start", right: pad + inner, y: y, primary: true) { submit() }
                    p.button("Cancel", id: "cancel", right: pad + inner - w - 8, y: y, primary: false) { sheet.close() }
                }
                return y + 32 + 18
            }
            y += p.checkbox("Own worktree", detail: own ? "solanum/\(name)" : "Works in the Lead's folder, on the files below", on: own, id: "own",
                            x: pad, y: y, width: inner, monoDetail: own) { own.toggle(); sheet.redraw() } + 14
            if !own {
                p.fieldLabel("Its files", extra: "(paths or globs; others' edits there are refused)", x: pad, y: y, width: inner)
                y += 22
                p.place(filesField, x: pad, y: y, width: inner, height: 36)
                y += 36 + 14
            }
            y += p.checkbox("Reports to the Lead", detail: reports ? "Its result and questions go to the Lead's chat" : "Yours: its result and questions stay in its own tab",
                            on: reports, id: "reports", x: pad, y: y, width: inner) { reports.toggle(); sheet.redraw() } + 18
            if let problem { y += p.error(problem, x: pad, y: y, width: inner) + 12 }
            p.footer(y)
            y += 18
            p.text(NewWorkerForm.footNote(starting: starting, own: own), x: pad, y: y + 8, width: inner - 230, pixels: 11.5, alpha: 0.55)
            let w = p.button("Start worker", id: "start", right: pad + inner, y: y, primary: true, enabled: !starting) { submit() }
            p.button("Cancel", id: "cancel", right: pad + inner - w - 8, y: y, primary: false) { sheet.close() }
            return y + 32 + 18
        }
        window.showSheet(sheet)
    }

    // MARK: Clean up old worktrees

    /// The Agents side's "N old worktrees · Clean up…": a row for each of the repository's worktrees no one's in, with
    /// what removing it loses, ticked when that's nothing. Remove takes away the ticked ones (their branches stay) and
    /// closes; one git refuses keeps the sheet open with git's words under its row. `main` is the repository's main
    /// checkout, which the commands run in and "Open Git Changes" opens; the worktrees' paths are git's (C:/…).
    static func cleanUpWorktrees(_ old: [GitWorktree], main: String, in window: TerminalWindow, removed: @escaping () -> Void,
                                 ask: @escaping (String) -> Void, openGitChanges: @escaping (String) -> Void) {
        var rows = GitWorktree.sortedForDisplay(old, now: Int(Date().timeIntervalSince1970))
        var ticked = Set(rows.filter(\.removedByDefault).map(\.path))
        var errors: [String: String] = [:]
        var running = false
        let repoName = lastPart(main)
        let sheet = Sheet(width: 640)

        func finish(_ gone: Set<String>) {
            running = false
            if !gone.isEmpty {
                rows.removeAll { gone.contains($0.path) }
                ticked.subtract(gone)
                // The Agents side's line reads the worktrees again.
                removed()
            }
            if errors.isEmpty { sheet.close() } else { sheet.redraw() }
        }
        func remove() {
            let chosen = rows.filter { ticked.contains($0.path) }
            guard !running, !chosen.isEmpty else { return }
            running = true
            errors = [:]
            sheet.redraw()
            // Each one removed in turn; those whose folder is gone forgotten together, last (git prunes them all at once).
            var steps = chosen.filter { !$0.prunable }.map { (paths: [$0.path], script: $0.cleanupScript) }
            let gone = chosen.filter(\.prunable).map(\.path)
            if !gone.isEmpty { steps.append((gone, GitWorktree.pruneScript)) }
            let place = GitPlace(dir: main, remote: nil)
            var done = Set<String>()
            func step(_ i: Int) {
                guard i < steps.count else { return finish(done) }
                place.run(steps[i].script, timeout: 60) { status, _, err in
                    TerminalWindow.onAnyWindowThread {
                        if status == 0 {
                            done.formUnion(steps[i].paths)
                        } else {
                            let said = err.trimmingCharacters(in: .whitespacesAndNewlines)
                            for p in steps[i].paths { errors[p] = said.isEmpty ? "git stopped with status \(status)." : said }
                        }
                        step(i + 1)
                    }
                }
            }
            step(0)
        }
        sheet.onSubmit = remove

        sheet.content = { p in
            let pad: Float = 26, inner = p.width - pad * 2
            var y: Float = 24
            p.title("Clean up old worktrees", branch: true, x: pad, y: y, width: inner - 200)
            p.text(repoName, x: pad + inner - 180, y: y + 5, width: 180, pixels: 11.5, alpha: 0.55, align: .right)
            y += 36
            y += p.hint("Worktrees of this repository no one's in: no worker has one and no tab's shell is in it.", x: pad, y: y, width: inner) + 14
            p.line(y, from: pad, to: pad + inner)
            for w in rows {
                let top = y + 10
                let on = ticked.contains(w.path)
                let id = "wt.\(w.solanumWorker ?? w.name)"
                if !p.measuring, p.hover == id { p.canvasFill(p.rect(pad - 8, y + 2, inner + 16, 46), p.fg, 0.04, radius: 7) }
                p.checkMark(p.rect(pad, top + 2, 16, 16), on: on)
                // What removing it loses, at the right: red for uncommitted changes, which go for good.
                let loss = w.lossText
                let (color, alpha): (UInt32, Float) = {
                    switch w.loss {
                    case .uncommitted: return (TerminalPalette.ansi[1], 1)
                    case .notMerged: return (TerminalPalette.ansi[2], 1)
                    case .folderGone, .locked, .unknown: return (p.fg, 0.75)
                    case .clean: return (p.fg, 0.55)
                    }
                }()
                let lossW = min(220, p.measure(loss, pixels: 11.5, mono: true) + 2)
                p.text(loss, x: pad + inner - lossW, y: top + 1, width: lossW, pixels: 11.5, color: color, alpha: alpha, align: .right, mono: true)
                // Its name and branch on the first line, its folder under them.
                let x0 = pad + 28, room = inner - 28 - lossW - 16
                let nw = p.text(w.solanumWorker ?? w.name, x: x0, y: top, width: room, semibold: true)
                p.text(w.shownBranch, x: x0 + nw + 10, y: top + 1, width: max(0, room - nw - 10), pixels: 11.5, color: TerminalPalette.ansi[3], mono: true)
                p.text(w.shownFolder(main: main, home: Projects.home), x: x0, y: top + 20, width: room, pixels: 11.5, alpha: 0.55, mono: true)
                y = top + 40
                p.hit(p.rect(pad - 8, top - 8, inner + 16, 46), id) {
                    guard !running else { return }
                    let now = !on
                    // Those whose folder is gone are forgotten together (git prunes them all at once): one tick for all.
                    for o in rows where o.path == w.path || (w.prunable && o.prunable) {
                        if now { ticked.insert(o.path) } else { ticked.remove(o.path) }
                    }
                    sheet.redraw()
                }
                if let e = errors[w.path] { y += p.error(e, x: x0, y: y - 2, width: inner - 28) + 6 }
                p.line(y, from: pad, to: pad + inner, alpha: 0.06)
            }
            y += 14
            y += p.hint("Their branches stay; delete them from Git Changes if you're done with them.", x: pad, y: y, width: inner) + 20
            p.footer(y)
            y += 18
            // "Open Git Changes", small, at the left; Cancel and Remove at the right.
            let n = rows.filter { ticked.contains($0.path) }.count
            let title = running ? "Removing…" : "Remove \(n) worktree\(n == 1 ? "" : "s")"
            let bw = p.button(title, id: "remove", right: pad + inner, y: y, primary: true, enabled: n > 0 && !running) { remove() }
            let cw = p.button("Cancel", id: "cancel", right: pad + inner - bw - 8, y: y, primary: false) { sheet.close() }
            // Not sure which can go: Claude looks, in the tab this was opened from.
            p.button("Ask Claude", id: "ask", right: pad + inner - bw - cw - 16, y: y, primary: false, enabled: !running) {
                let question = GitWorktree.question(rows, main: main, home: Projects.home)
                sheet.close()
                ask(question)
            }
            p.link("Open Git Changes", id: "gitChanges", x: pad, y: y + 8) {
                sheet.close()
                openGitChanges(main)
            }
            return y + 32 + 18
        }
        window.showSheet(sheet)
    }
}
