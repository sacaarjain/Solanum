import AppKit

// An agent that has finished its turn isn't necessarily done. It may be waiting on a command it started (tests in the
// background, or in a tab it opened) or, as a project's Lead, on its workers. Its dot then shows that it's still
// waiting (a ring rather than a filled dot), and its status says what it's waiting on. Commands that keep running until
// they're stopped (dev servers, watchers, see CommandKind) don't count: nothing waits for them to end.

// The enum itself, its words and the logic are Core's (AgentWaits.swift), shared with Windows; here, its colors.
extension AgentHold {
    var color: NSColor {
        switch self {
        case .command: return .systemOrange
        case .workers: return .systemTeal
        }
    }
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

    /// The oldest command this pane's agent started that's still running and will end: one of its background tasks,
    /// or what runs in a tab it opened.
    var waitedCommand: (command: String, since: Date)? {
        var found: [(command: String, since: Date)] = AgentsRunning.shared.tasks(of: self).map { ($0.command, $0.started) }
        for t in Projects.opened(by: self) {
            let p = t.focusedPane
            guard !p.exited else { continue }
            if let c = p.pendingCommand, !c.hasPrefix("\u{15}"), !CommandKind.keepsRunning(c) {
                found.append((c, t.opener?.opened ?? Date()))
            } else if let b = p.terminal.currentBlock, b.state == .running, !b.command.isEmpty, !CommandKind.keepsRunning(b.command) {
                found.append((b.command, Date().addingTimeInterval(-(b.duration ?? 0))))
            }
        }
        return AgentHold.waited(found)
    }
}

extension TabSession {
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
    /// As `draw(at:midY:height:)`, its dot a ring in the hold's color while it waits on something.
    @discardableResult
    func draw(at x: CGFloat, midY: CGFloat, hold: AgentHold?) -> CGFloat {
        guard let hold else { return draw(at: x, midY: midY) }
        let height = Self.markSide
        kind.drawMark(in: NSRect(x: x, y: midY - height / 2, width: height, height: height))
        let d: CGFloat = 6
        let ring = NSBezierPath(ovalIn: NSRect(x: x + height + 3, y: midY - d / 2, width: d, height: d).insetBy(dx: 0.75, dy: 0.75))
        ring.lineWidth = 1.5
        hold.color.setStroke()
        ring.stroke()
        return height + 3 + d
    }
}
