import CCanvas
import Foundation

// What a stopped agent is still waiting on, as the Mac shows it (AgentHold.swift there; the enum, its words and the
// logic are Core's AgentWaits.swift): a command it started that will end (orange ring, "Waiting on npx playwright test ·
// 2m"), or, as a project's Lead, its busy workers or their reports still to come (teal ring, "Waiting on w1 and w2").
// Its tab's dot, the Agents side, the group chip's menu and the agents pill all show it.

enum AgentHolds {
    /// The tabs an agent opened (open_tab), for the commands running there; until then an agent waits only on its
    /// background tasks.
    /// TODO(win-projects merge): `{ ProjectBook.opened(by: $0).compactMap(\.tab) }`, and list them under their agent
    /// on the Agents side, as the Mac's openedRows do.
    static var opened: (TerminalPane) -> [TerminalPane] = { _ in [] }
}

extension TerminalPane {
    /// The coding agent its tab shows: the one running here, or (in tests) the one it's taken to be running.
    var agentShown: AgentInfo? { agent ?? agentForTest }

    /// What this pane's agent, stopped, is still waiting on.
    var hold: AgentHold? {
        guard agentShown?.status == .done else { return nil }
        let lead = ProjectBook.led(by: self).map { p -> (workers: [(name: String, busy: Bool)], pending: Int) in
            let workers = p.workers.compactMap { w -> (name: String, busy: Bool)? in
                guard let wp = w.pane, let s = wp.agentShown?.status else { return nil }
                return (w.name, s == .working || s == .waiting || wp.waitedCommand != nil)
            }
            return (workers, p.pending.count)
        }
        return AgentHold.of(status: .done, commands: waitedCommands, lead: lead)
    }

    /// The oldest command this pane's agent started that's still running and will end.
    var waitedCommand: (command: String, since: Date)? { AgentHold.waited(waitedCommands) }

    /// What this pane's agent started that's still running: its background tasks, and what runs in tabs it opened.
    private var waitedCommands: [(command: String, since: Date)] {
        var found: [(command: String, since: Date)] = AgentsRunning.shared.tasks(of: self).map { ($0.command, $0.started) }
        for t in AgentHolds.opened(self) {
            if let c = t.pendingCommand, !c.hasPrefix("\u{15}") {
                found.append((c, Date()))
            } else if let b = t.terminal.currentBlock, b.state == .running, !b.command.isEmpty {
                found.append((b.command, Date().addingTimeInterval(-(b.duration ?? 0))))
            }
        }
        return found
    }

    /// The tab's agent and its state in words, for its tooltip: "Claude Code — Waiting on w1 and w2".
    var agentSummary: String? {
        guard let a = agentShown else { return nil }
        return hold.map { "\(a.kind.name) — \($0.label)" } ?? a.summary
    }
}

extension AgentHold {
    /// A ring in its color where the filled dot would be, centered on (`x`, `y`), `d` across: 1.5 wide, as the Mac's.
    func drawRing(on canvas: Canvas, x: Float, y: Float, d: Float, scale: Float) {
        let w = 1.5 * scale, side = d - w
        sol_canvas_stroke_rounded(canvas.raw, x - side / 2, y - side / 2, side, side, side / 2, rgb, 1, w)
    }
}
