import Foundation
import WinSDK

/// The window test's "projects:" steps (WindowSelfTest runs them): Claude Code's side through the real `--mcp` relay
/// and the pipe, then the tools as Claude would call them, with a stand-in for a worker's Claude Code
/// (`Projects.devWorkerCommand`), so no real Claude Code is needed.
enum ProjectsSelfTest {
    /// A tool called as the Lead's Claude Code would, and its answer once it's come.
    final class Probe {
        var reply: (text: String, error: Bool)?
        var asking = false
        /// Each call's number: an answer to one asked before the latest is dropped.
        private var asked = 0

        func ask(_ tool: String, _ args: [String: Any], for pane: TerminalPane?) {
            guard let pane else { return }
            asked += 1
            let n = asked
            asking = true
            reply = nil
            Projects.call(tool, args, for: pane) { [weak self] text, error in
                guard let self, n == self.asked else { return }
                self.reply = (text, error)
                self.asking = false
            }
        }

        /// Asked again until its answer has `text` in it (read_tab, waiting for output).
        func until(_ text: String, _ tool: String, _ args: [String: Any], for pane: TerminalPane?) -> Bool {
            if let r = reply, r.text.contains(text) { return true }
            if !asking { ask(tool, args, for: pane) }
            return false
        }

        func says(_ text: String, error: Bool = false) -> Bool { reply.map { $0.text.contains(text) && $0.error == error } ?? false }
    }

    static func steps(window: TerminalWindow) -> [(String, () -> Void, () -> Bool)] {
        var lead: TerminalPane?
        var worker: TerminalPane?
        var tabsBefore = 0
        let probe = Probe()
        // A second caller, for a call that waits (wait_for) while the first makes another.
        let waiting = Probe()
        var jobID = ""
        var budgetSaid: [String] = []
        var reportText = ""
        var collided = false
        let devHome = NSTemporaryDirectory() + "solanum-claude-home-\(GetCurrentProcessId())"
        let leadSession = "0f0e0d0c-1111-2222-3333-444455556666"
        var forkCopy = ""
        func project(_ pane: TerminalPane?) -> ProjectInfo? { pane.flatMap { ProjectBook.led(by: $0) } }
        func info(_ name: String, of pane: TerminalPane?) -> WorkerInfo? { project(pane)?.workers.first { $0.name == name } }
        // The relay: Solanum-test --mcp solanum, as Claude Code runs it, its answers as they come.
        var relay: HiddenProcess?
        let lock = NSLock()
        var relayOut = Data()
        func relayLines() -> [[String: Any]] {
            lock.lock()
            defer { lock.unlock() }
            return relayOut.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        }
        let repo = NSTemporaryDirectory() + "solanum-projects-\(GetCurrentProcessId())"
        let chatFile = NSTemporaryDirectory() + "solanum-plan-\(GetCurrentProcessId()).jsonl"
        var repoReady = false, committed = false
        // A pretend worker for tell_worker's interrupt: a program whose title turns as Claude Code's does while it works, and
        // that writes down each Esc and line it's given. It goes on after the first Esc, as with a message in its queue.
        let pretendScript = NSTemporaryDirectory() + "solanum-pretend-\(GetCurrentProcessId()).ps1"
        let pretendLog = NSTemporaryDirectory() + "solanum-pretend-\(GetCurrentProcessId()).log"
        func pretended() -> [String] {
            let text = FileManager.default.contents(atPath: pretendLog).map { String(decoding: $0, as: UTF8.self) } ?? ""
            return text.split(whereSeparator: \.isNewline).map(String.init)
        }
        func pretendEscs() -> Int { pretended().filter { $0 == "esc" }.count }
        let pretend = """
        $log = '\(pretendLog)'
        function Note($text) { [IO.File]::AppendAllText($log, $text + "`r`n") }
        function Title($mark) { $Host.UI.RawUI.WindowTitle = [string][char]$mark + ' Its part' }
        $goesOn = $true; $working = $true; $line = ''
        Title 0x25D0
        Note 'started'
        $end = (Get-Date).AddMinutes(4)
        while ((Get-Date) -lt $end) {
            if (-not [Console]::KeyAvailable) { Start-Sleep -Milliseconds 20; continue }
            $key = [Console]::ReadKey($true)
            if ($key.Key -eq 'Escape') {
                Start-Sleep -Milliseconds 20
                if ([Console]::KeyAvailable) {
                    # A paste's brackets (Esc [200~), not the key.
                    do { $key = [Console]::ReadKey($true) } while ($key.KeyChar -ne '~' -and [Console]::KeyAvailable)
                    continue
                }
                Note 'esc'
                if (-not $working) { Note 'rewind' } elseif ($goesOn) { $goesOn = $false } else { $working = $false; Title 0x2733 }
            } elseif ($key.Key -eq 'Enter') {
                Note ('line ' + $line)
                $line = ''; $working = $true
                Title 0x25D0
            } else { $line += $key.KeyChar }
        }
        """
        var repoLead: TerminalPane?
        var hookExit: [Int32?] = [nil, nil]
        var hookErr = [Data(), Data()]
        func result(_ id: Int) -> [String: Any]? { relayLines().first { ($0["id"] as? Int) == id }?["result"] as? [String: Any] }

        return [
            ("projects: a tab at its prompt to be the Lead", {
                window.newTab()
                tabsBefore = window.panes.count
            }, {
                guard window.activePane.atPrompt else { return false }
                lead = window.activePane
                return Projects.pipeName.hasPrefix(#"\\.\pipe\solanum-"#)
            }),
            ("projects: --mcp lists the tools and calls one through the pipe", {
                guard let lead else { return }
                relay = HiddenProcess(executable: Projects.executable, arguments: ["--mcp", "solanum"],
                                      extraEnvironment: ["SOLANUM_SOCKET": Projects.pipeName, "SOLANUM_PANE_ID": lead.paneID])
                relay?.onOutput = { d in lock.lock(); relayOut.append(d); lock.unlock() }
                let messages: [[String: Any]] = [
                    ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]],
                    ["jsonrpc": "2.0", "method": "notifications/initialized"],
                    ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
                    ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "project_status", "arguments": [:]]],
                ]
                for m in messages { relay?.write((try! JSONSerialization.data(withJSONObject: m)) + Data("\n".utf8)) }
            }, {
                guard let tools = result(2)?["tools"] as? [[String: Any]], let call = result(3),
                      let text = (call["content"] as? [[String: Any]])?.first?["text"] as? String else { return false }
                relay?.terminate()
                return tools.count == ProjectTools.definitions.count && (result(1)?["instructions"] as? String)?.contains("Most requests should not be split") == true
                    && text.contains("This tab isn't in a project yet") && call["isError"] as? Bool == false
            }),
            ("projects: start_workers makes a group with a worker tab, in the background", {
                Projects.devWorkerCommand = "echo worker-started"
                probe.ask("start_workers", ["workers": [["name": "w1", "task": "Say hello.", "files": ["mine/**"]]], "worktrees": false], for: lead)
            }, {
                guard let lead, probe.says("This tab is now the Lead of the project"), let p = ProjectBook.led(by: lead), let g = p.group,
                      let w = p.workers.first?.pane else { return false }
                worker = w
                return window.panes.count == tabsBefore + 1 && w.group === g && lead.group === g && window.activePane === lead && w.tabTitle == "w1"
            }),
            ("projects: the worker's command runs in its tab, its brief in a file", {}, {
                guard let worker else { return false }
                return worker.logicalText.contains("worker-started") && worker.logicalText.contains("solanum-briefs")
            }),
            ("projects: --claim-check, through the pipe, refuses a sharing worker's edit outside its files and allows one inside", {
                guard let worker, let folder = lead?.terminal.cwd else { return }
                for (n, file) in ["other\\x.txt", "mine\\a.txt"].enumerated() {
                    let input = NSTemporaryDirectory() + "solanum-hook-\(GetCurrentProcessId())-\(n).json"
                    let call: [String: Any] = ["tool_name": "Edit", "tool_input": ["file_path": folder + "\\" + file], "cwd": folder]
                    try? JSONSerialization.data(withJSONObject: call).write(to: URL(fileURLWithPath: input))
                    let cmd = ProcessInfo.processInfo.environment["ComSpec"] ?? #"C:\Windows\System32\cmd.exe"#
                    let hook = HiddenProcess(executable: cmd, arguments: ["/d", "/c", Projects.executable, "--claim-check", "<", input],
                                             extraEnvironment: ["SOLANUM_SOCKET": Projects.pipeName, "SOLANUM_PANE_ID": worker.paneID])
                    hook?.onError = { d in lock.lock(); hookErr[n].append(d); lock.unlock() }
                    hook?.onExit = { code in lock.lock(); hookExit[n] = code; lock.unlock() }
                }
            }, {
                lock.lock()
                defer { lock.unlock() }
                return hookExit[0] == 2 && String(decoding: hookErr[0], as: UTF8.self).contains("isn't one of your files") && hookExit[1] == 0
            }),
            ("projects: the saved session keeps the project, its Lead and its worker", {}, {
                guard let lead, let worker, let data = try? JSONEncoder().encode(window.savedSessionForTest()),
                      let saved = try? JSONDecoder().decode(SavedSession.self, from: data) else { return false }
                let w = saved.tabs.first { $0.id == worker.paneID }
                let project = saved.groups.compactMap(\.project).first
                return w?.worker?.name == "w1" && w?.worker?.claims == ["mine/**"] && project.map { saved.tabs.indices.contains($0.leadTab) && saved.tabs[$0.leadTab].id == lead.paneID } == true
            }),
            ("projects: open_tab opens a tab beside the Lead, running its command", {
                probe.ask("open_tab", ["title": "probe", "command": "echo opened-ok"], for: lead)
            }, {
                probe.says("Opened tab-") && window.panes.count == tabsBefore + 2 && window.activePane === lead
            }),
            ("projects: read_tab reads what it printed", {
                probe.reply = nil
            }, {
                // Its output on a line of its own (the header names the command while it's still to run).
                probe.until("\nopened-ok", "read_tab", ["tab": "probe"], for: lead)
            }),
            ("projects: run_in_tab runs more in it", {
                probe.reply = nil
            }, { probe.until("Running in tab-", "run_in_tab", ["tab": "probe", "command": "echo again-ok"], for: lead) }),
            ("projects: and read_tab sees that too", {
                probe.reply = nil
            }, {
                probe.until("\nagain-ok", "read_tab", ["tab": "probe", "last_command": true], for: lead)
            }),
            ("projects: the Lead reads its worker's tab", {
                probe.ask("read_tab", ["tab": "w1"], for: lead)
            }, { probe.says("w1 (") && probe.says("worker-started") }),
            ("projects: but can't run commands in it", {
                probe.ask("run_in_tab", ["tab": "w1", "command": "echo no"], for: lead)
            }, { probe.says("There's no tab w1", error: true) }),
            ("projects: a worker can't read its Lead's tab", {
                probe.ask("read_tab", ["tab": "probe"], for: worker)
            }, { probe.says("isn't a tab you opened", error: true) }),
            ("projects: tell_lead from the worker waits for the Lead", {
                probe.ask("tell_lead", ["message": "halfway there"], for: worker)
            }, {
                guard let lead, probe.says("Sent: the Lead gets it once it's free") else { return false }
                return ProjectBook.led(by: lead)?.pending.contains("[Solanum] From \"w1\": halfway there") == true
            }),
            ("projects: project_status lists the worker, with what was waiting", {
                probe.ask("project_status", [:], for: lead)
            }, { probe.says("From \"w1\": halfway there") && probe.says("- w1 (files: mine/**):") && probe.says("(you're its Lead)") }),
            ("projects: list_agents answers", {
                probe.ask("list_agents", [:], for: lead)
            }, { probe.reply?.error == false }),

            // The coordination engine: notes, settings, the budget, wait_for, messages between members, context.
            ("projects: post_note from the Lead goes to the worker's unread notes", {
                probe.ask("post_note", ["text": "The API returns ISO dates now."], for: lead)
            }, { probe.says("Posted. It goes to w1") && info("w1", of: lead)?.unreadNotes.count == 1 && project(lead)?.notes.count == 1 }),
            ("projects: read_notes from the worker shows the board, and it's seen", {
                probe.ask("read_notes", [:], for: worker)
            }, { probe.says("- the Lead (just now): The API returns ISO dates now.") && info("w1", of: lead)?.unreadNotes.isEmpty == true }),
            ("projects: a worker's note goes to the Lead too", {
                probe.ask("post_note", ["text": "Renamed load to restore."], for: worker)
            }, { probe.says("Posted. It goes to no other workers yet and the Lead") && project(lead)?.pending.contains("[Solanum] Note from \"w1\" on the project's board: Renamed load to restore.") == true }),
            ("projects: project_settings sets the checks and the budget, and says so", {
                probe.ask("project_settings", ["checks": "echo checked", "budget_tokens": 1_000_000], for: lead)
            }, {
                probe.says("- Checks: echo checked, run in each worker's folder") && probe.says("- Budget: 1.0M tokens")
                    && project(lead)?.checks == "echo checked" && project(lead)?.budgetTokens == 1_000_000
            }),
            ("projects: project_settings is only the Lead's", {
                probe.ask("project_settings", [:], for: worker)
            }, { probe.says("Only a project's Lead has its settings", error: true) }),
            ("projects: the budget warns the Lead at 80%, and at 100% says it's spent", {
                guard let p = project(lead), let w = info("w1", of: lead) else { return }
                p.budgetTokens = 1000
                p.budgetLevel = .under
                func used(_ id: String, _ n: Int) {
                    w.usage.feed(Data("{\"type\":\"assistant\",\"message\":{\"id\":\"\(id)\",\"usage\":{\"input_tokens\":\(n),\"output_tokens\":0}}}\n".utf8))
                    Projects.keepBudget(p)
                }
                let before = p.pending.count
                used("m1", 850)
                used("m2", 200)
                budgetSaid = Array(p.pending.dropFirst(before))
            }, {
                budgetSaid.count == 2 && budgetSaid[0].contains("Your workers have used 850 of the project's 1k-token budget (85%): w1 850")
                    && budgetSaid[1].contains("whole budget") && budgetSaid[1].contains("None was working") && project(lead)?.budgetLevel == .spent
            }),
            ("projects: with the budget spent, start_workers starts none", {
                probe.ask("start_workers", ["workers": [["name": "w9", "task": "More."]], "worktrees": false], for: lead)
            }, { probe.says("The project's token budget is spent", error: true) && info("w9", of: lead) == nil }),
            ("projects: project_settings takes the budget off", {
                probe.ask("project_settings", ["budget_tokens": 0, "checks": ""], for: lead)
            }, { probe.says("- Budget: none") && probe.says("- Checks: none") && project(lead)?.budgetLevel == .under }),
            ("projects: wait_for runs a command and says how it ended", {
                probe.ask("wait_for", ["command": "echo waited-ok", "timeout_seconds": 60], for: lead)
            }, { probe.says("`echo waited-ok` succeeded (exit 0)") && probe.says("waited-ok\n(All of its output:") }),
            ("projects: a command still running at the timeout keeps running as a job", {
                probe.ask("wait_for", ["command": "sleep 8; echo late-ok; exit 4", "timeout_seconds": 5], for: lead)
            }, {
                guard probe.says("keeps running: wait_for job"), let text = probe.reply?.text,
                      let r = text.range(of: #"job-\d+"#, options: .regularExpression) else { return false }
                jobID = String(text[r])
                return true
            }),
            ("projects: wait_for job waits on it to the end", {
                probe.ask("wait_for", ["job": jobID], for: lead)
            }, { probe.says("failed (exit 4)") && probe.says("late-ok") && probe.says("(\(jobID))") }),
            ("projects: wait_for a path returns when it appears", {
                guard let folder = lead?.terminal.cwd else { return }
                let file = WindowsPath.join(folder, "solanum-waited-\(GetCurrentProcessId()).txt")
                probe.ask("wait_for", ["path": "solanum-waited-\(GetCurrentProcessId()).txt", "timeout_seconds": 30], for: lead)
                Projects.later(2.5) { FileManager.default.createFile(atPath: file, contents: Data("x".utf8)) }
                Projects.later(8) { try? FileManager.default.removeItem(atPath: file) }
            }, { probe.says("solanum-waited-\(GetCurrentProcessId()).txt appeared.") }),
            ("projects: tell_lead from the worker, for the Lead to wait for", {
                probe.ask("tell_lead", ["message": "ready for review"], for: worker)
            }, { probe.says("Sent: the Lead gets it once it's free") }),
            ("projects: wait_for worker returns what it sent, at once", {
                probe.ask("wait_for", ["worker": "w1", "timeout_seconds": 30], for: lead)
            }, { probe.says("From \"w1\": ready for review") && project(lead)?.pending.contains { $0.contains("ready for review") } == false }),
            ("projects: a worker waits for messages", {
                waiting.ask("wait_for", ["messages": true, "timeout_seconds": 60], for: worker)
            }, { worker.map { Projects.waiters[$0.paneID] != nil } == true }),
            ("projects: and the Lead's tell_worker comes back in its wait_for", {
                probe.ask("tell_worker", ["name": "w1", "message": "use the v2 API"], for: lead)
            }, { probe.says("which was waiting for messages (wait_for) and has it now") && waiting.says("[From the Lead] use the v2 API") }),
            ("projects: read_context reads a worker's context for the Lead", {
                probe.ask("read_context", ["name": "w1"], for: lead)
            }, { probe.says("<<< context of worker \"w1\"") && probe.says("Its task:\nSay hello.") }),
            ("projects: a worker's own name in read_context is itself", {
                probe.ask("read_context", ["name": "w1"], for: worker)
            }, { probe.says("That's you", error: true) }),
            ("projects: workers start warm (a fork of the Lead) and with a member's context", {
                guard let folder = lead?.terminal.cwd else { return }
                let projects = WindowsPath.join(WindowsPath.join(WindowsPath.join(devHome, ".claude"), "projects"), "lead-folder")
                try? FileManager.default.createDirectory(atPath: projects, withIntermediateDirectories: true)
                let line = #"{"type":"user","message":{"role":"user","content":"Split the docs."}}"# + "\n"
                try? line.write(toFile: WindowsPath.join(projects, leadSession + ".jsonl"), atomically: true, encoding: .utf8)
                Projects.devClaudeHome = devHome
                Projects.devLeadSession = leadSession
                forkCopy = ProjectWorktrees.claudeProjectFolder(for: ProjectPaths.normalize(folder), home: ProjectPaths.normalize(devHome)) + "/" + leadSession + ".jsonl"
                probe.ask("start_workers", ["workers": [["name": "w2", "task": "Second.", "files": ["two/**"], "context_from": "w1"],
                                                        ["name": "w3", "task": "Third.", "files": ["three/**"], "warm": true]], "worktrees": false], for: lead)
            }, {
                guard probe.says("Warm (forks of your conversation): w3.") && probe.says("w2 starts with a digest of w1's context."),
                      let w3 = info("w3", of: lead), let p = project(lead) else { return false }
                let brief = WindowsPath.join(WindowsPath.join(Projects.tempFolder, "solanum-briefs"), "\(ProjectTools.cleanName(p.name) ?? "project")-w2.md")
                let text = (try? String(contentsOfFile: brief, encoding: .utf8)) ?? ""
                return w3.forkedFrom == leadSession && FileManager.default.fileExists(atPath: forkCopy)
                    && w3.pane?.logicalText.contains("--resume \(leadSession) --fork-session") == true
                    && text.contains("Context from another member of the project") && text.contains("worker \"w1\"")
            }),
            ("projects: a worker waits for messages from another", {
                waiting.ask("wait_for", ["messages": true, "timeout_seconds": 60], for: info("w2", of: lead)?.pane)
            }, { info("w2", of: lead)?.pane.map { Projects.waiters[$0.paneID] != nil } == true }),
            ("projects: a worker tells another, and the Lead gets a copy", {
                probe.ask("tell_worker", ["name": "w2", "message": "the schema is in two/schema.json"], for: worker)
            }, {
                probe.says("Sent to w2, which was waiting for messages and has it now. The Lead gets a copy.")
                    && waiting.says("[From w1, another worker in the project] the schema is in two/schema.json")
                    && project(lead)?.pending.contains("[Solanum] \"w1\" told \"w2\": the schema is in two/schema.json") == true
            }),
            ("projects: discarding them closes their tabs, the fork's copied transcript too", {
                probe.ask("discard_worker", ["name": "w2"], for: lead)
            }, { probe.says("Closed w2's tab") }),
            ("projects: (the warm one)", {
                probe.ask("discard_worker", ["name": "w3"], for: lead)
            }, {
                guard probe.says("Closed w3's tab") else { return false }
                Projects.devClaudeHome = nil
                Projects.devLeadSession = nil
                return !FileManager.default.fileExists(atPath: forkCopy)
            }),
            ("projects: a worker opens a tab of its own", {
                probe.ask("open_tab", ["title": "worker server"], for: worker)
            }, { probe.says("Opened tab-") && window.panes.count == tabsBefore + 3 }),
            ("projects: which the worker's Lead can close", {
                probe.ask("close_tab", ["tab": "worker server"], for: lead)
            }, { probe.says("Closed tab-") && window.panes.count == tabsBefore + 2 }),
            ("projects: a worker can't close its Lead's tab", {
                probe.ask("close_tab", ["tab": "probe"], for: worker)
            }, { probe.says("isn't a tab you opened", error: true) && window.panes.count == tabsBefore + 2 }),
            ("projects: a worker the Lead started is discard_worker's to close", {
                probe.ask("close_tab", ["tab": "w1"], for: lead)
            }, { probe.says("discard_worker w1 closes it", error: true) && window.panes.count == tabsBefore + 2 }),
            ("projects: close_tab closes the tab it opened", {
                probe.ask("close_tab", ["tab": "probe"], for: lead)
            }, { probe.says("Closed tab-") && window.panes.count == tabsBefore + 1 && ProjectBook.openers.isEmpty }),
            ("projects: a pretend worker at work", {
                try? pretend.write(toFile: pretendScript, atomically: true, encoding: .utf8)
                Projects.devWorkerCommand = "powershell -NoProfile -ExecutionPolicy Bypass -File \"\(pretendScript)\""
                probe.ask("start_workers", ["workers": [["name": "w5", "task": "Its part.", "files": ["five/**"]]], "worktrees": false], for: lead)
            }, { probe.reply?.error == false && pretended() == ["started"] && info("w5", of: lead)?.pane?.agent == AgentInfo(kind: .claude, status: .working) }),
            ("projects: tell_worker's interrupt stops it, again while it goes on, then gives it the message", {
                Projects.devWorkerCommand = "echo worker-started"
                probe.ask("tell_worker", ["name": "w5", "message": "do the docs first", "interrupt": true], for: lead)
            }, {
                probe.says("Interrupted w5, and gave it your message.") && pretendEscs() == 2 && !pretended().contains("rewind")
                    && pretended().last?.hasPrefix("line ") == true && pretended().last?.contains("[From the Lead] do the docs first") == true
            }),
            ("projects: (it's at work on that)", {}, { info("w5", of: lead)?.pane?.agent?.status == .working }),
            ("projects: interrupt without a message stops it, and it waits", {
                probe.ask("tell_worker", ["name": "w5", "interrupt": true], for: lead)
            }, {
                probe.says("Interrupted w5: it's stopped and waits for you") && pretendEscs() == 3 && !pretended().contains("rewind")
                    && info("w5", of: lead)?.pane?.agent?.status == .done
            }),
            ("projects: and once it's stopped, presses nothing", {
                probe.ask("tell_worker", ["name": "w5", "interrupt": true], for: lead)
            }, { probe.says("w5 wasn't working; it waits for you.") && pretendEscs() == 3 }),
            ("projects: (the pretend worker gone)", {
                probe.ask("discard_worker", ["name": "w5"], for: lead)
            }, {
                guard probe.says("Closed w5's tab") else { return false }
                for f in [pretendScript, pretendLog] { try? FileManager.default.removeItem(atPath: f) }
                return window.panes.count == tabsBefore + 1
            }),
            ("projects: discard_worker closes its tab, and the Lead stays one", {
                probe.ask("discard_worker", ["name": "w1"], for: lead)
            }, {
                guard let lead, probe.says("Closed w1's tab") else { return false }
                return window.panes.count == tabsBefore && ProjectBook.led(by: lead)?.workers.isEmpty == true && lead.group != nil
                    && worker.map { w in !window.panes.contains { $0 === w } } == true
            }),
            ("projects: the saved session keeps a project with no workers", {}, {
                guard let lead else { return false }
                let saved = window.savedSessionForTest()
                return saved.groups.compactMap(\.project).contains { saved.tabs.indices.contains($0.leadTab) && saved.tabs[$0.leadTab].id == lead.paneID }
            }),
            ("projects: Stop Project ends it, the Lead a plain tab again", {
                if let lead, let p = ProjectBook.led(by: lead) { Projects.stopProject(p, in: window) }
            }, { lead.map { ProjectBook.led(by: $0) == nil && $0.group == nil } == true }),
            ("projects: a worker's tool from a tab that isn't one says so", {
                probe.ask("tell_lead", ["message": "x"], for: lead)
            }, { probe.says("You're not a worker in a project", error: true) }),

            // The chat's plan card, in a git repository: Start makes workers in worktrees of their own, which the Lead
            // then looks at, merges and throws away.
            ("projects: a repository for worktrees, and a Lead's tab in it", {
                try? FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
                startThread {
                    let r = Projects.sh("git init -q && git config user.email test@example.com && git config user.name Test && echo base > base.txt && git add . && git commit -qm base", in: repo)
                    TerminalWindow.onAnyWindowThread {
                        repoReady = r.ok
                        repoLead = window.openProjectTab(cwd: repo, at: nil, column: 0, group: nil, select: true)
                    }
                }
            }, { repoReady && repoLead?.atPrompt == true && repoLead?.terminal.cwd != nil }),
            ("projects: the chat's plan card Start makes worker tabs in worktrees", {
                guard let l = repoLead else { return }
                try? ChatSample.transcript.write(toFile: chatFile, atomically: true, encoding: .utf8)
                l.chat.devPath = chatFile
                l.chat.chosen = true
                l.chat.update()
                l.chat.readNow()
                let plan = l.chat.items.lazy.compactMap { item -> ChatPlan? in if case .plan(let p) = item.kind { return p } else { return nil } }.first
                if let plan { l.chat.startPlan(plan) }
            }, {
                guard let l = repoLead, l.chat.planState["s-p1"] == "Started", let p = ProjectBook.led(by: l), let g = p.group else { return false }
                return p.workers.count == 2 && p.workers.allSatisfy { $0.worktree != nil && $0.pane?.group === g } && window.activePane === l
            }),
            ("projects: a worker's commit, for worker_diff", {
                guard let l = repoLead, let wt = ProjectBook.led(by: l)?.workers.first(where: { $0.name == "login-fix" })?.worktree else { return }
                startThread {
                    let r = Projects.sh("echo fixed > fix.txt && git add fix.txt && git commit -qm fix", in: wt.folder)
                    TerminalWindow.onAnyWindowThread { committed = r.ok }
                }
            }, { committed }),
            ("projects: worker_diff shows it", {
                probe.ask("worker_diff", ["name": "login-fix"], for: repoLead)
            }, { probe.says("login-fix, branch solanum/login-fix") && probe.says("fix.txt") }),
            ("projects: the project gets checks", {
                probe.ask("project_settings", ["checks": "echo checking in $SOLANUM_WORKER; exit 3"], for: repoLead)
            }, { probe.says("- Checks: echo checking in $SOLANUM_WORKER; exit 3") }),
            ("projects: a worker's report runs them, and says they failed", {
                reportText = ""
                guard let p = project(repoLead), let w = info("login-fix", of: repoLead), let pane = w.pane else { return }
                Projects.report(w, pane: pane, project: p, worked: 1) { reportText = $0 }
            }, {
                reportText.contains("Checks FAILED ✗ (exit 3") && reportText.contains("checking in login-fix")
                    && { if case .failed? = info("login-fix", of: repoLead)?.check { return true } else { return false } }()
            }),
            ("projects: merge_worker refuses a branch whose checks failed", {
                probe.ask("merge_worker", ["name": "login-fix"], for: repoLead)
            }, { probe.says("login-fix's checks failed on", error: true) && probe.says("merge anyway with force: true", error: true) }),
            ("projects: fixed checks pass on its next report", {
                reportText = ""
                probe.ask("project_settings", ["checks": "echo checks-ok"], for: repoLead)
                guard let p = project(repoLead), let w = info("login-fix", of: repoLead), let pane = w.pane else { return }
                p.checks = "echo checks-ok"
                Projects.report(w, pane: pane, project: p, worked: 1) { reportText = $0 }
            }, { reportText.contains("Checks passed ✓") && reportText.contains("echo checks-ok") }),
            ("projects: merge_worker merges it, closing its tab and removing its worktree", {
                probe.ask("merge_worker", ["name": "login-fix"], for: repoLead)
            }, {
                guard probe.says("Merged solanum/login-fix"), probe.says("removed its worktree and branch") else { return false }
                return FileManager.default.fileExists(atPath: repo + "\\fix.txt") && !FileManager.default.fileExists(atPath: repo + "\\.claude\\worktrees\\login-fix")
                    && ProjectBook.led(by: repoLead!)?.workers.count == 1
            }),
            ("projects: discard_worker throws the other away, and the Lead stays one", {
                probe.ask("discard_worker", ["name": "docs"], for: repoLead)
            }, {
                guard let l = repoLead, probe.says("removed its worktree and branch solanum/docs") else { return false }
                return ProjectBook.led(by: l)?.workers.isEmpty == true && l.group != nil && !FileManager.default.fileExists(atPath: repo + "\\.claude\\worktrees\\docs")
            }),
            ("projects: three more start in the same project, one in the Lead's folder on its own files", {
                probe.ask("start_workers", ["workers": [["name": "idle", "task": "Nothing."], ["name": "busy", "task": "Something."],
                                                        ["name": "notes", "task": "Notes.", "worktree": false, "files": ["notes/**"]]]], for: repoLead)
            }, {
                guard probe.says("those with worktrees of their own"), probe.says("- notes: in your folder, on notes/**") else { return false }
                return repoLead.flatMap { ProjectBook.led(by: $0) }?.workers.filter { $0.pane != nil && $0.worktree != nil }.count == 2
                    && info("notes", of: repoLead).map { $0.worktree == nil && $0.claims == ["notes/**"] } == true
            }),
            ("projects: two workers changing the same file, the Lead's told", {
                collided = false
                guard let p = project(repoLead), let a = info("idle", of: repoLead)?.worktree, let b = info("busy", of: repoLead)?.worktree else { return }
                let lead = repoLead.flatMap(Projects.folder(of:))
                startThread {
                    _ = Projects.sh("echo one > same.txt", in: a.folder)
                    _ = Projects.sh("echo two > same.txt", in: b.folder)
                    let r = ProjectCollisions.compare(workers: [("idle", a.folder, a.base), ("busy", b.folder, b.base)], lead: lead, sh: Projects.shell)
                    _ = Projects.sh("rm -f same.txt", in: a.folder)
                    _ = Projects.sh("rm -f same.txt", in: b.folder)
                    TerminalWindow.onAnyWindowThread {
                        if let c = r.collisions { Projects.noteCollisions(c, in: p) }
                        collided = true
                    }
                }
            }, {
                collided && project(repoLead)?.pending.contains("[Solanum] busy and idle both changed same.txt (line 1 overlap). Merging the second will stop there: tell one to leave that part to the other (tell_worker), or plan to resolve it when you merge.") == true
            }),
            ("projects: Stop Project says what isn't merged", {
                guard let l = repoLead, let p = ProjectBook.led(by: l), let wt = p.workers.first(where: { $0.name == "busy" })?.worktree else { return }
                startThread {
                    _ = Projects.sh("echo more > more.txt && git add more.txt && git commit -qm more", in: wt.folder)
                    TerminalWindow.onAnyWindowThread { Projects.stopProject(p, in: window) }
                }
            }, { window.dialogTitle == "busy has work that isn't merged" }),
            ("projects: kept, its branch and worktree stay, the other's go, and the project ends", {
                _ = window.keyDown(Win.VK_RETURN, shift: false, ctrl: false, alt: false)
            }, {
                guard let l = repoLead else { return false }
                let trees = repo + "\\.claude\\worktrees\\"
                return ProjectBook.led(by: l) == nil && l.group == nil && window.panes.contains { $0 === l }
                    && FileManager.default.fileExists(atPath: trees + "busy\\more.txt") && !FileManager.default.fileExists(atPath: trees + "idle")
            }),
            ("projects: (done)", {
                Projects.devWorkerCommand = nil
                Projects.devClaudeHome = nil
                Projects.devLeadSession = nil
                try? FileManager.default.removeItem(atPath: devHome)
                repoLead?.chat.devPath = nil
                if let l = repoLead { window.closePane(l) }
                try? FileManager.default.removeItem(atPath: chatFile)
            }, { repoLead.map { l in !window.panes.contains { $0 === l } } ?? true }),
        ]
    }
}
