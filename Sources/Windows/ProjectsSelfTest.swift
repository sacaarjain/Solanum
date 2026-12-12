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
                probe.ask("start_workers", ["workers": [["name": "w1", "task": "Say hello."]], "worktrees": false], for: lead)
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
            }, { probe.says("From \"w1\": halfway there") && probe.says("- w1:") && probe.says("(you're its Lead)") }),
            ("projects: list_agents answers", {
                probe.ask("list_agents", [:], for: lead)
            }, { probe.reply?.error == false }),
            ("projects: close_tab closes the tab it opened", {
                probe.ask("close_tab", ["tab": "probe"], for: lead)
            }, { probe.says("Closed tab-") && window.panes.count == tabsBefore + 1 && ProjectBook.openers.isEmpty }),
            ("projects: discard_worker closes its tab, and the project ends with it", {
                probe.ask("discard_worker", ["name": "w1"], for: lead)
            }, {
                guard let lead, probe.says("Closed w1's tab") else { return false }
                return window.panes.count == tabsBefore && ProjectBook.led(by: lead) == nil && lead.group == nil && worker.map { w in !window.panes.contains { $0 === w } } == true
            }),
            ("projects: a worker's tool from a tab that isn't one says so", {
                probe.ask("tell_lead", ["message": "x"], for: lead)
            }, {
                Projects.devWorkerCommand = nil
                return probe.says("You're not a worker in a project", error: true)
            }),
        ]
    }
}
