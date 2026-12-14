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
            ("projects: a tab the Lead didn't open isn't its to read", {
                probe.ask("read_tab", ["tab": "w1"], for: lead)
            }, { probe.says("isn't a tab you opened", error: true) || probe.says("There's no tab w1", error: true) }),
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
            ("projects: close_tab closes the tab it opened", {
                probe.ask("close_tab", ["tab": "probe"], for: lead)
            }, { probe.says("Closed tab-") && window.panes.count == tabsBefore + 1 && ProjectBook.openers.isEmpty }),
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
            ("projects: two more workers start in the same project", {
                probe.ask("start_workers", ["workers": [["name": "idle", "task": "Nothing."], ["name": "busy", "task": "Something."]]], for: repoLead)
            }, { repoLead.flatMap { ProjectBook.led(by: $0) }?.workers.filter { $0.pane != nil && $0.worktree != nil }.count == 2 }),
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
                repoLead?.chat.devPath = nil
                if let l = repoLead { window.closePane(l) }
                try? FileManager.default.removeItem(atPath: chatFile)
            }, { repoLead.map { l in !window.panes.contains { $0 === l } } ?? true }),
        ]
    }
}
