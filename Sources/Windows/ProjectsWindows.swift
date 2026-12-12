import Foundation

// The projects engine on Windows (the Mac's Projects.swift and AgentTabs.swift): the named pipe Claude Code's
// `Solanum.exe --mcp solanum` relays its tool calls over, and each tool (start_workers, merge_worker, open_tab, …).
// ProjectModel.swift has what it keeps.

enum Projects {
    /// Runs one of Solanum's tools as if `pane`'s agent had called it (the chat's cards and the Agents side's buttons
    /// use this), then hands back its reply and whether it failed, on the window's thread.
    static func call(_ tool: String, _ args: [String: Any], for pane: TerminalPane, done: @escaping (String, Bool) -> Void) {
        done("Projects aren't on Windows yet.", true)
    }
}
