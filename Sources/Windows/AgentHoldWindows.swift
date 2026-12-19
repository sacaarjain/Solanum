import CCanvas
import Foundation

// What a stopped agent is still waiting on, as the Mac shows it (AgentHold.swift there; the enum, its words and the
// logic are Core's AgentWaits.swift): a command it started that will end ("Waiting on npx playwright test · 2m"), or, as
// a project's Lead, its busy workers or their reports still to come ("Waiting on w1 and w2"). Core's AgentShown makes it
// a working agent, a full orange dot, on the Agents side, the agents pill and its list and the edge strip. Commands that
// keep running (a server, a watcher) aren't waited on: they show as the right half of the agent's dot (AgentDot).

enum AgentHolds {
    /// The tabs an agent opened (open_tab), for the commands running there.
    static var opened: (TerminalPane) -> [TerminalPane] = { ProjectBook.opened(by: $0) }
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

    /// A project's Lead whose worker is stopped on a question.
    var leadsAskingWorker: Bool {
        ProjectBook.led(by: self)?.workers.contains { $0.pane?.agentShown?.status == .waiting } ?? false
    }

    /// The state this pane's agent shows everywhere (the Agents side, the pill and its list, the edge strip): Core's one
    /// rule (AgentShown), as on the Mac. Stopped but still waiting on something it started (a command that will end, its
    /// workers) is working, a full orange dot; a Lead whose worker asks, asks.
    var shownStatus: AgentStatus? {
        guard let a = agentShown else { return nil }
        return AgentShown.status(a.status, hold: hold, workerAsks: a.status == .done && leadsAskingWorker)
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
                let started = Date().addingTimeInterval(-(b.duration ?? 0))
                found.append((AgentHold.tabCommand(screen: b.command, started: started, sent: t.sentCommand), started))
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

/// An agent's dot as every agents surface draws it (the Mac's Entry.drawDot): filled in the color of the state it shows;
/// stopped otherwise but with background tasks running (a server, a watcher: nothing waits on those), its right half in
/// the working color. `r` is its radius.
enum AgentDot {
    static func draw(on canvas: Canvas, x: Float, y: Float, r: Float, status: AgentStatus, tasks: Bool) {
        let c = canvas.raw
        sol_canvas_fill_ellipse(c, x, y, r, r, status.rgb, 1)
        guard tasks, status != .working else { return }
        sol_canvas_push_clip(c, x, y - r - 1, r + 1, r * 2 + 2)
        sol_canvas_fill_ellipse(c, x, y, r, r, AgentStatus.working.rgb, 1)
        sol_canvas_pop_clip(c)
    }
}

extension AgentHold {
    /// A ring in its color where the filled dot would be, centered on (`x`, `y`), `d` across: 1.5 wide, as the Mac's.
    func drawRing(on canvas: Canvas, x: Float, y: Float, d: Float, scale: Float) {
        let w = 1.5 * scale, side = d - w
        sol_canvas_stroke_rounded(canvas.raw, x - side / 2, y - side / 2, side, side, side / 2, rgb, 1, w)
    }
}
