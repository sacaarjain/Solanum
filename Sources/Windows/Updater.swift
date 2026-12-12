import Foundation
import WinSDK

// Solanum updates itself from the repository it was built from, as on the Mac (Updater there). It runs from
// <repository>\build\windows, where build.ps1 records the commit and branch it built (built-commit.txt,
// built-branch.txt). Once a day, and from Check for Updates (the palette, Settings › System), it fetches that branch
// from origin there (main when origin hasn't got it, or the build doesn't say); when it has commits this build doesn't,
// a corner card lists them with an Update button. Updating builds that branch in a git worktree of that
// repository kept in %LOCALAPPDATA%\Solanum\update, so the checkout you work in (its branch, its uncommitted changes,
// commits not pushed) is never touched, then puts the new Solanum.exe beside this one, the running one moved aside as
// build.ps1 does. Solanum only restarts into it when asked: Restart Now on the "ready" card or in Settings, or a restart
// of your own (Ctrl+Shift+R). The build's output goes to %LOCALAPPDATA%\Solanum\Logs\update.log.

/// Settings › System › Release History, as on the Mac (ReleaseHistory.swift there): every push to main, newest first.
/// Each is a commit on main's own line (a merge is one release, not each commit it brought in), with the version
/// build.sh gives it (0.1.<commits>), its message, who and when.
struct ReleaseEntry: Equatable {
    let hash: String
    let version: Int
    let author: String
    let date: Date
    let subject: String
    /// The message's first paragraph after the subject (attribution lines left out).
    let summary: String

    /// The Mac's script, run by Git for Windows' sh: main's line newest first, then each one's commit count, then the remote.
    static func script(limit: Int = 150) -> String {
        """
        git fetch --quiet origin main 2>/dev/null
        ref=origin/main; git rev-parse -q --verify origin/main >/dev/null || ref=HEAD
        git log --first-parent -n \(limit) --format='%H%x1f%an%x1f%at%x1f%s%x1f%b%x1e' "$ref"
        printf '\\035'
        for h in $(git log --first-parent -n \(limit) --format=%H "$ref"); do printf '%s %s\\n' "$h" "$(git rev-list --count "$h")"; done
        printf '\\035'
        git remote get-url origin 2>/dev/null
        """
    }

    static func parse(_ out: Data) -> (releases: [ReleaseEntry], web: String?) {
        let parts = String(decoding: out, as: UTF8.self).components(separatedBy: "\u{1d}")
        var counts: [String: Int] = [:]
        if parts.count > 1 {
            for line in parts[1].split(whereSeparator: \.isNewline) {
                let f = line.split(separator: " ")
                if f.count == 2, let n = Int(f[1]) { counts[String(f[0])] = n }
            }
        }
        var releases: [ReleaseEntry] = []
        for record in parts[0].components(separatedBy: "\u{1e}") {
            let f = record.trimmingCharacters(in: .newlines).components(separatedBy: "\u{1f}")
            guard f.count == 5 else { continue }
            releases.append(ReleaseEntry(hash: f[0], version: counts[f[0]] ?? 0, author: f[1],
                                         date: Date(timeIntervalSince1970: TimeInterval(f[2]) ?? 0), subject: f[3], summary: summary(f[4])))
        }
        let remote = parts.count > 2 ? parts[2].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return (releases, webURL(remote))
    }

    /// The body's first paragraph, joined onto one line; attribution trailers (Co-Authored-By:, Signed-off-by:) dropped.
    static func summary(_ body: String) -> String {
        let paragraphs = body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n").map { p in
            p.split(separator: "\n").filter { line in
                let l = line.lowercased()
                return !l.hasPrefix("co-authored-by:") && !l.hasPrefix("signed-off-by:") && !l.hasPrefix("claude-session:")
            }.joined(separator: " ")
        }
        return (paragraphs.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "").trimmingCharacters(in: .whitespaces)
    }

    /// A GitHub (or similar) page for the repository, from its remote: https://host/owner/repo.
    static func webURL(_ remote: String) -> String? {
        var r = remote.trimmingCharacters(in: .whitespaces)
        guard !r.isEmpty else { return nil }
        if r.hasSuffix(".git") { r.removeLast(4) }
        if r.hasPrefix("git@"), let colon = r.firstIndex(of: ":") {
            return "https://" + r[r.index(r.startIndex, offsetBy: 4)..<colon] + "/" + r[r.index(after: colon)...]
        }
        if r.hasPrefix("https://") || r.hasPrefix("http://") {
            // Credentials in the URL aren't for showing.
            if let at = r.firstIndex(of: "@"), let scheme = r.range(of: "://"), at > scheme.upperBound {
                return String(r[..<scheme.upperBound]) + r[r.index(after: at)...]
            }
            return r
        }
        return nil
    }
}

final class Updater {
    static let shared = Updater()

    enum State: Equatable {
        case idle
        /// main is ahead: its new commits ("abc1234<TAB>subject"), newest first; empty when unknown.
        case available([String])
        case building
        /// Beside this one, waiting for a restart.
        case ready
        case failed
    }

    private(set) var state = State.idle {
        didSet {
            guard state != oldValue else { return }
            SettingsWindow.shared.refresh()
            // The flower's badge.
            TerminalWindow.allWindows.forEach { InvalidateRect($0.hwnd, nil, false) }
        }
    }

    /// Something to act on: the flower shows a badge.
    var needsAttention: Bool {
        switch state {
        case .available, .ready: return true
        default: return false
        }
    }
    /// Commits this build has that main doesn't (work not pushed): an update leaves them out, and the card says so.
    private(set) var unpushed = 0
    private(set) var checking = false

    /// Where this Solanum.exe is (build\windows of its repository).
    let folder: String = {
        var buffer = [WCHAR](repeating: 0, count: 4096)
        let n = Int(GetModuleFileNameW(nil, &buffer, DWORD(buffer.count)))
        return WindowsPath.parent(String(decoding: buffer[..<n], as: UTF16.self)) ?? "."
    }()

    /// The repository it was built in: two folders up from build\windows, with a .git there.
    lazy var repo: String? = {
        guard let build = WindowsPath.parent(folder), let root = WindowsPath.parent(build),
              FileManager.default.fileExists(atPath: WindowsPath.join(root, ".git")),
              FileManager.default.fileExists(atPath: WindowsPath.join(root, "build.ps1")) else { return nil }
        return root
    }()

    /// The commit this build was made from, as build.ps1 recorded it when Solanum started.
    lazy var built: String? = Self.readCommit(in: folder)

    static func readCommit(in folder: String) -> String? {
        let text = (try? String(contentsOfFile: WindowsPath.join(folder, "built-commit.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.count >= 7 ? text : nil
    }

    /// The branch it was built from (built-branch.txt): updates come from that branch on origin, or main when origin
    /// hasn't got it, so a build of a branch isn't offered main in its place.
    lazy var branch: String = Self.readBranch(in: folder) ?? "main"
    /// The branch updates come from, as the last check found (`branch`, or main).
    private(set) var source = "main"

    static func readBranch(in folder: String) -> String? {
        let text = (try? String(contentsOfFile: WindowsPath.join(folder, "built-branch.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty || text == "HEAD" ? nil : text
    }

    /// On a background thread: `branch` if origin has it, else main.
    static func pickSource(_ repo: String, _ branch: String) -> String {
        guard branch != "main" else { return "main" }
        return LocalGit.runNow(repo, ["ls-remote", "--exit-code", "--heads", "origin", branch], timeout: 60).ok ? branch : "main"
    }

    /// This build knows where it came from (build.ps1 in a clone of the repository).
    var canUpdate: Bool { repo != nil && built != nil && LocalGit.exe != nil }

    static var worktree: String {
        let base = ProcessInfo.processInfo.environment["LOCALAPPDATA"] ?? NSTemporaryDirectory()
        return WindowsPath.join(WindowsPath.join(base, "Solanum"), "update")
    }

    static var log: String {
        let base = ProcessInfo.processInfo.environment["LOCALAPPDATA"] ?? NSTemporaryDirectory()
        return WindowsPath.join(WindowsPath.join(WindowsPath.join(base, "Solanum"), "Logs"), "update.log")
    }

    private weak var card: CornerNotice?

    // MARK: Remembered between runs

    /// lastCheck (seconds since 1970), offered (the main a card was last shown for), pending (one was available when
    /// Solanum last ran: check again soon after launch, so Settings shows it again).
    private var memory: [String: String] = [:]
    private static var memoryFile: String? {
        ProcessInfo.processInfo.environment["APPDATA"].map { WindowsPath.join(WindowsPath.join($0, "Solanum"), "update-state.txt") }
    }

    private func loadMemory() {
        guard let file = Self.memoryFile, let text = try? String(contentsOfFile: file, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            if parts.count == 2 { memory[parts[0]] = parts[1] }
        }
    }

    private func remember(_ key: String, _ value: String?) {
        memory[key] = value
        guard let file = Self.memoryFile else { return }
        let text = memory.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n") + "\n"
        try? text.write(toFile: file, atomically: true, encoding: .utf8)
    }

    // MARK: Checking

    /// The daily check: a minute after launch (sooner if one was waiting), then whenever a day has passed since the last
    /// (looked at hourly, so a PC that was asleep catches up).
    func start() {
        guard canUpdate else { return }
        loadMemory()
        let soon = memory["pending"] == "1"
        startThread { [weak self] in
            Sleep(DWORD((soon ? 15 : 60) * 1000))
            self?.onWindowThread { self?.checkIfDue(force: soon) }
            while true {
                Sleep(3600 * 1000)
                self?.onWindowThread { self?.checkIfDue(force: false) }
            }
        }
    }

    private func checkIfDue(force: Bool) {
        guard force || AppSettings.shared.file.bool("check-for-updates", true) else { return }
        let last = Double(memory["lastCheck"] ?? "") ?? 0
        if force || Date().timeIntervalSince1970 - last >= 24 * 3600 { check(manual: false) }
    }

    /// Runs `work` on the thread with the message loop.
    private func onWindowThread(_ work: @escaping () -> Void) {
        TerminalWindow.allWindows.first?.runOnWindowThreadPublic(work)
    }

    /// Fetches the branch updates come from and offers it if this build doesn't have it. `manual` (the palette, Settings) says "up to
    /// date" and why a check failed, and shows the card again.
    func check(manual: Bool) {
        guard let repo, let built else {
            if manual {
                post("Updates need a build made with build.ps1", mark: .failed,
                     ["This copy doesn't know the repository it came from.", "Build it with .\\build.ps1 in a clone of it."])
            }
            return
        }
        guard !checking, state != .building else { return }
        if state == .ready {
            if manual { showReadyCard() }
            return
        }
        checking = true
        SettingsWindow.shared.refresh()
        let branch = self.branch
        startThread { [weak self] in
            let b = Self.pickSource(repo, branch)
            let fetch = LocalGit.runNow(repo, ["fetch", "--quiet", "origin", b], timeout: 120)
            let head = LocalGit.runNow(repo, ["rev-parse", "origin/" + b]).out.trimmingCharacters(in: .whitespacesAndNewlines)
            let known = LocalGit.runNow(repo, ["cat-file", "-e", built + "^{commit}"]).ok
            let log = known ? LocalGit.runNow(repo, ["log", "--format=%h%x09%s", built + "..origin/" + b]).out : ""
            let ahead = known ? Int(LocalGit.runNow(repo, ["rev-list", "--count", "origin/" + b + ".." + built]).out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 : 0
            self?.onWindowThread {
                guard let self else { return }
                self.checking = false
                self.source = b
                SettingsWindow.shared.refresh()
                guard fetch.ok, !head.isEmpty else {
                    if manual { self.post("Couldn't check for updates", mark: .failed, ["git fetch from origin failed."]) }
                    return
                }
                self.remember("lastCheck", "\(Int(Date().timeIntervalSince1970))")
                let commits = log.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
                self.unpushed = ahead
                guard head != built, !known || !commits.isEmpty else {
                    self.state = .idle
                    self.remember("pending", nil)
                    if manual { self.post("Solanum is up to date", mark: .finished, ["This build (\(built.prefix(7))) has everything on \(self.source)."]) }
                    return
                }
                self.state = .available(commits)
                self.remember("pending", "1")
                // Each new main gets a card once from the daily check; after that Settings carries it.
                if manual || self.memory["offered"] != head {
                    self.remember("offered", head)
                    self.showAvailableCard(commits)
                }
            }
        }
    }

    // MARK: Cards

    private func showAvailableCard(_ commits: [String]) {
        let n = commits.count
        var lines = [n == 0 ? "\(source) has moved on" : "\(n) new commit\(n == 1 ? "" : "s") on \(source)"]
        lines += commits.prefix(3).map(Self.subject)
        if n > 3 { lines.append("and \(n - 3) more") }
        if unpushed > 0 { lines.append("Leaves out \(unpushed) commit\(unpushed == 1 ? "" : "s") of this build not on \(source)") }
        post("Solanum update", mark: .finished, lines, button: ("Update", { [weak self] in self?.update() }), lifetime: 6 * 3600)
    }

    /// Stays until acted on: Restart Now, or ✕ (Settings keeps the offer).
    private func showReadyCard() {
        post("Solanum update ready", mark: .finished, ["Restart to use it; your tabs come back"],
             button: ("Restart Now", { [weak self] in self?.restartNow() }), lifetime: 7 * 24 * 3600)
    }

    static func subject(_ line: String) -> String { line.split(separator: "\t", maxSplits: 1).last.map(String.init) ?? line }

    private func post(_ title: String, mark: NoticeRules.Mark, _ lines: [String], button: (title: String, action: () -> Void)? = nil,
                      lifetime: TimeInterval = 30) {
        card?.dismiss()
        card = TerminalWindow.postAppNotice(NoticeRules.Card(title: title, mark: mark, lines: lines), button: button, lifetime: lifetime)
    }

    // MARK: Updating

    /// Builds the branch updates come from in the worktree (made the first time) and puts it beside this Solanum.exe; a restart opens it.
    func update() {
        guard let repo, state != .building else { return }
        card?.dismiss()
        state = .building
        post("Updating Solanum\u{2026}", mark: .finished, ["Building the latest \(source), a few minutes the first time"], lifetime: 3600)
        let folder = self.folder, branch = self.branch
        startThread { [weak self] in
            let result = Self.build(repo: repo, branch: branch, into: folder)
            self?.onWindowThread {
                guard let self else { return }
                self.card?.dismiss()
                guard let commit = result else {
                    self.state = .failed
                    self.post("Solanum update failed", mark: .failed, ["Nothing was changed; see the log."],
                              button: ("Show Log", { Self.open(Self.log) }), lifetime: 3600)
                    return
                }
                self.remember("pending", nil)
                self.remember("ready", commit)
                self.state = .ready
                self.showReadyCard()
            }
        }
    }

    /// On a background thread: the worktree on the branch updates come from (`branch` if origin has it, else main), built, and its Solanum.exe put in `folder`. The commit it
    /// built, or nil (the log says why).
    private static func build(repo: String, branch: String, into folder: String) -> String? {
        let logPath = log
        try? FileManager.default.createDirectory(atPath: WindowsPath.parent(logPath) ?? ".", withIntermediateDirectories: true)
        var text = "Solanum update, \(Date())\r\n"
        func note(_ line: String) {
            text += line.hasSuffix("\n") ? line : line + "\r\n"
            try? text.write(toFile: logPath, atomically: true, encoding: .utf8)
        }
        func git(_ dir: String, _ args: [String], timeout: TimeInterval = 300) -> Bool {
            let r = LocalGit.runNow(dir, args, timeout: timeout)
            note("> git \(args.joined(separator: " "))\r\n\(r.out)")
            return r.ok
        }
        let wt = worktree
        let b = pickSource(repo, branch)
        guard git(repo, ["fetch", "origin", b]) else { return nil }
        _ = git(repo, ["worktree", "prune"])
        if FileManager.default.fileExists(atPath: WindowsPath.join(wt, ".git")) {
            // Ignored files (the build's objects) stay, so the next build is quicker.
            guard git(wt, ["checkout", "--quiet", "--detach", "--force", "origin/" + b]), git(wt, ["clean", "-fdq"]) else { return nil }
        } else {
            try? FileManager.default.createDirectory(atPath: WindowsPath.parent(wt) ?? ".", withIntermediateDirectories: true)
            guard git(repo, ["worktree", "add", "--detach", wt, "origin/" + b]) else { return nil }
        }
        let commit = LocalGit.runNow(wt, ["rev-parse", "HEAD"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !commit.isEmpty else { return nil }

        // build.ps1, as you'd run it.
        let system = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
        let powershell = WindowsPath.join(system, "System32\\WindowsPowerShell\\v1.0\\powershell.exe")
        note("> build.ps1")
        guard let child = HiddenProcess(executable: powershell, arguments: ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", WindowsPath.join(wt, "build.ps1")],
                                        extraEnvironment: ["SOLANUM_BRANCH": b]) else { note("Couldn't start PowerShell."); return nil }
        let lock = NSLock(), done = DispatchSemaphore(value: 0)
        var output = Data(), status: Int32 = -1
        child.onOutput = { d in lock.lock(); output.append(d); lock.unlock() }
        child.onExit = { code in status = code; done.signal() }
        if done.wait(timeout: .now() + 1800) == .timedOut {
            child.terminate()
            note("The build took over 30 minutes and was stopped.")
            return nil
        }
        lock.lock()
        note(String(decoding: output, as: UTF8.self))
        lock.unlock()
        let made = WindowsPath.join(wt, "build\\windows\\Solanum.exe")
        guard status == 0, FileManager.default.fileExists(atPath: made) else { note("The build failed (exit \(status))."); return nil }

        // Into place beside this one: the running Solanum.exe can't be overwritten, but it can be renamed (as build.ps1
        // does), and the new one takes its name, which is what a restart starts.
        let fm = FileManager.default
        let here = WindowsPath.join(folder, "Solanum.exe")
        let stamp = Int(Date().timeIntervalSince1970)
        let aside = WindowsPath.join(folder, "Solanum.old-update-\(stamp).exe")
        if fm.fileExists(atPath: here) {
            do { try fm.moveItem(atPath: here, toPath: aside) } catch { note("Couldn't move Solanum.exe aside: \(error)"); return nil }
        }
        do {
            try fm.copyItem(atPath: made, toPath: here)
        } catch {
            note("Couldn't put the new Solanum.exe in place: \(error)")
            try? fm.moveItem(atPath: aside, toPath: here)
            return nil
        }
        // The test program too, when it isn't running.
        let test = WindowsPath.join(folder, "Solanum-test.exe")
        try? fm.removeItem(atPath: test)
        try? fm.copyItem(atPath: WindowsPath.join(wt, "build\\windows\\Solanum-test.exe"), toPath: test)
        try? (commit + "\n").write(toFile: WindowsPath.join(folder, "built-commit.txt"), atomically: true, encoding: .utf8)
        try? (b + "\n").write(toFile: WindowsPath.join(folder, "built-branch.txt"), atomically: true, encoding: .utf8)
        // A build of the checkout's own afterwards links again rather than finding this one "up to date".
        try? "update\n".write(toFile: WindowsPath.join(folder, "last-build.txt"), atomically: true, encoding: .utf8)
        note("Installed \(commit.prefix(7)) at \(here).")
        return commit
    }

    func restartNow() {
        let front = TerminalWindow.allWindows.first { $0.hwnd == GetForegroundWindow() } ?? TerminalWindow.allWindows.first
        front?.restart(fresh: false)
    }

    static func open(_ path: String) {
        _ = wide(path).withUnsafeBufferPointer { ShellExecuteW(nil, nil, $0.baseAddress, nil, nil, 1) }
    }

    // MARK: Settings

    /// Settings › System's line about updates, and its button.
    var summary: (detail: String, button: String?) {
        if !canUpdate { return ("Updates need a build made with build.ps1 in a clone of the repository.", nil) }
        if checking { return ("Checking\u{2026}", nil) }
        switch state {
        case .idle:
            let last = Double(memory["lastCheck"] ?? "").map { Date(timeIntervalSince1970: $0) }
            let when = last.map { "Last checked \(Self.ago($0))." } ?? "Not checked yet."
            return ("This build is \(built.map { String($0.prefix(7)) } ?? "?"). \(when)", "Check Now")
        case .available(let commits):
            let n = commits.count
            return (n == 0 ? "\(source) has moved on." : "\(n) new commit\(n == 1 ? "" : "s") on \(source): \(commits.first.map(Self.subject) ?? "")", "Update")
        case .building:
            return ("Building the latest \(source)\u{2026}", nil)
        case .ready:
            return ("An update is ready: restart to use it, your tabs come back.", "Restart Now")
        case .failed:
            return ("The last update failed; nothing was changed. The log is in %LOCALAPPDATA%\\Solanum\\Logs\\update.log.", "Try Again")
        }
    }

    /// What Settings' button does.
    func act() {
        switch state {
        case .available, .failed: update()
        case .ready: restartNow()
        default: check(manual: true)
        }
    }

    private static func ago(_ date: Date) -> String {
        let s = Date().timeIntervalSince(date)
        if s < 90 { return "just now" }
        if s < 3600 { return "\(Int(s / 60)) minutes ago" }
        if s < 48 * 3600 { return "\(Int(s / 3600)) hours ago" }
        return "\(Int(s / 86400)) days ago"
    }
}
