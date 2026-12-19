import AppKit

// An agent that has finished its turn isn't necessarily done. It may be waiting on a command it started (tests in the
// background, or in a tab it opened) or, as a project's Lead, on its workers. It's then shown working (an orange dot,
// everywhere: see Core's AgentShown), and its status says what it's waiting on. Commands that keep running until
// they're stopped (dev servers, watchers, see CommandKind) don't count: nothing waits for them to end.

// The enum itself, its words and the logic are Core's (AgentWaits.swift), shared with Windows; here, its colors.
extension AgentHold {
    /// The working orange: it's still at work on your behalf.
    var color: NSColor { AgentStatus.working.color }
}

extension TerminalView {
    /// What this pane's agent, stopped, is still waiting on.
    var hold: AgentHold? {
        guard let a = agent, a.status == .done, !exited else { return nil }
        if let c = waitedCommand { return .command(c.command, since: c.since) }
        guard let tab, let g = tab.group, let p = g.project, p.leadPane == paneID, let column = tab.owner as? TabColumn else { return nil }
        let workers = column.tabs(in: g).compactMap { t -> (name: String, busy: Bool)? in
            guard let w = t.worker, !t.focusedPane.exited, let s = t.focusedPane.agent?.status else { return nil }
            return (w.name, s == .working || s == .waiting || t.focusedPane.waitedCommand != nil)
        }
        return AgentHold.lead(workers: workers, pending: p.pending.count)
    }

    /// A project's Lead whose worker is stopped on a question.
    var leadsAskingWorker: Bool {
        guard let tab, let g = tab.group, let p = g.project, p.leadPane == paneID, let column = tab.owner as? TabColumn else { return false }
        return column.tabs(in: g).contains { t in
            t.worker != nil && !t.focusedPane.exited && t.focusedPane.agent?.status == .waiting
        }
    }

    /// The state this pane's agent shows everywhere (its tab's dot, the rail, the pill, the edge strip): Core's one rule
    /// (AgentShown), so they never disagree.
    var shownStatus: AgentStatus? {
        guard let a = agent else { return nil }
        return AgentShown.status(a.status, hold: hold, workerAsks: a.status == .done && leadsAskingWorker)
    }

    /// The oldest command this pane's agent started that's still running and will end: one of its background tasks,
    /// or what runs in a tab it opened.
    var waitedCommand: (command: String, since: Date)? {
        var found: [(command: String, since: Date)] = AgentsRunning.shared.tasks(of: self).map { ($0.command, $0.started) }
        for t in Projects.opened(by: self) {
            let p = t.focusedPane
            guard !p.exited else { continue }
            if let c = p.pendingCommand, !c.hasPrefix("\u{15}"), !CommandKind.keepsRunning(c) {
                found.append((c, t.opener?.opened ?? Date()))
            } else if let b = p.terminal.currentBlock, b.state == .running, !b.command.isEmpty {
                let started = Date().addingTimeInterval(-(b.duration ?? 0))
                let c = AgentHold.tabCommand(screen: b.command, started: started, sent: p.sentCommand)
                if !CommandKind.keepsRunning(c) { found.append((c, started)) }
            }
        }
        return AgentHold.waited(found)
    }
}

extension TabSession {
    /// The state the tab's dot shows: the most pressing of its agents' (as AgentShown has it).
    var shownStatus: AgentStatus? {
        guard let a = agent else { return nil }
        let all = panes.compactMap { $0.agent == nil ? nil : $0.shownStatus }
        return all.min { AgentSummary.order($0) < AgentSummary.order($1) } ?? a.status
    }

    /// What the tab's agent (the one its dot shows) is waiting on, stopped.
    var agentHold: AgentHold? {
        guard let a = agent, a.status == .done else { return nil }
        return panes.lazy.filter { $0.agent?.status == .done }.compactMap(\.hold).first
    }

    /// The tab's agent and its state in words, for its tooltip.
    var agentSummary: String? {
        guard let a = agent else { return nil }
        return agentHold.map { "\(a.kind.name) — \($0.label)" } ?? a.summary
    }
}

extension AgentInfo {
    /// As `draw(at:midY:height:)`, its dot in the state it shows (TerminalView.shownStatus), not the one it's in.
    @discardableResult
    func draw(at x: CGFloat, midY: CGFloat, shown: AgentStatus?) -> CGFloat {
        AgentInfo(kind: kind, status: shown ?? status).draw(at: x, midY: midY)
    }
}
