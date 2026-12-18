import AppKit

// `Solanum --mcp <name>`: an extension's MCP server for Claude Code, on stdin/stdout, with no app around it.
if let i = CommandLine.arguments.firstIndex(of: "--mcp") {
    exit(MCPServer.run(i + 1 < CommandLine.arguments.count ? CommandLine.arguments[i + 1] : ""))
}

// `Solanum --claim-check`: Projects' hook, run by Claude Code before a sharing worker's edit (ProjectClaims).
if CommandLine.arguments.contains("--claim-check") {
    exit(Projects.runClaimHook())
}

// `Solanum --open-questions`: the hook run by Claude Code as you send it a message, telling it what's still open in "Needs you".
if CommandLine.arguments.contains(QuestionsHook.flag) {
    exit(Projects.runQuestionsHook())
}

if CommandLine.arguments.contains("--selftest") {
    exit(SelfTest.run() ? 0 : 1)
}

PendingInstall.installAtLaunch()

StartupTrace.mark("main")
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(Headless.active ? .accessory : .regular)
Headless.install()
CursorDebug.install()
app.run()
