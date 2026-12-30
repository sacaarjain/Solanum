import Foundation
import Darwin

/// A child process (normally the user's shell) attached to a pseudo-terminal.
final class PTYProcess {
    let fd: Int32
    let pid: pid_t
    let shellName: String
    var onData: ((Data) -> Void)?
    var onExit: (() -> Void)?

    private let ioQueue = DispatchQueue(label: "solanum.pty.read")
    private let writeQueue = DispatchQueue(label: "solanum.pty.write")
    private var readSource: DispatchSourceRead?
    private var procSource: DispatchSourceProcess?
    private var buffer = [UInt8](repeating: 0, count: 256 * 1024)
    /// Read but not yet taken by the main thread, under `pendingLock`.
    private var pending = Data()
    private var handingOver = false, readingPaused = false
    private let pendingLock = NSLock()
    /// The emulator gets through this much in a few milliseconds, well within a frame.
    private static let maxPending = 256 * 1024
    private var finished = false
    private var closed = false

    private static let TIOCSWINSZ: UInt = 0x8008_7467

    init?(executable: String, args: [String], env: [String: String], cwd: String?, cols: Int, rows: Int) {
        shellName = (executable as NSString).lastPathComponent

        var ws = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
        var t = PTYProcess.defaultTermios()

        // Prepare every C string before forking: the child may only call async-signal-safe functions.
        let cExe = strdup(executable)
        let argv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: args.count + 1)
        for (i, a) in args.enumerated() { argv[i] = strdup(a) }
        argv[args.count] = nil
        let envList = env.map { "\($0.key)=\($0.value)" }
        let envp = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: envList.count + 1)
        for (i, e) in envList.enumerated() { envp[i] = strdup(e) }
        envp[envList.count] = nil
        let cDir = strdup(cwd ?? NSHomeDirectory())
        let cHome = strdup(NSHomeDirectory())

        // Everything Solanum has open is closed in the child, or the shell would hold on to it: a git command running
        // just then has its pipes in there, and whoever reads them would wait for the shell to exit, not just for git.
        let descriptors = min(getdtablesize(), 4096)

        var master: Int32 = -1
        let child = forkpty(&master, nil, &t, &ws)
        if child == 0 {
            var d: Int32 = 3
            while d < descriptors { close(d); d += 1 }
            if chdir(cDir) != 0 { _ = chdir(cHome) }
            execve(cExe, argv, envp)
            _exit(127)
        }

        free(cExe); free(cDir); free(cHome)
        for i in 0..<args.count { free(argv[i]) }
        argv.deallocate()
        for i in 0..<envList.count { free(envp[i]) }
        envp.deallocate()

        guard child > 0 else { return nil }
        fd = master
        pid = child
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    private static func defaultTermios() -> termios {
        var t = termios()
        t.c_iflag = tcflag_t(ICRNL | IXON | IXANY | IMAXBEL | BRKINT | IUTF8)
        t.c_oflag = tcflag_t(OPOST | ONLCR)
        t.c_cflag = tcflag_t(CREAD | CS8 | HUPCL)
        t.c_lflag = tcflag_t(ICANON | ISIG | IEXTEN | ECHO | ECHOE | ECHOK | ECHOKE | ECHOCTL)
        withUnsafeMutableBytes(of: &t.c_cc) { raw in
            let cc = raw.bindMemory(to: cc_t.self)
            cc[Int(VEOF)] = 4
            cc[Int(VEOL)] = 255
            cc[Int(VEOL2)] = 255
            cc[Int(VERASE)] = 0x7F
            cc[Int(VWERASE)] = 0x17
            cc[Int(VKILL)] = 0x15
            cc[Int(VREPRINT)] = 0x12
            cc[Int(VINTR)] = 0x03
            cc[Int(VQUIT)] = 0x1C
            cc[Int(VSUSP)] = 0x1A
            cc[Int(VDSUSP)] = 0x19
            cc[Int(VSTART)] = 0x11
            cc[Int(VSTOP)] = 0x13
            cc[Int(VLNEXT)] = 0x16
            cc[Int(VDISCARD)] = 0x0F
            cc[Int(VMIN)] = 1
            cc[Int(VTIME)] = 0
            cc[Int(VSTATUS)] = 0x14
        }
        t.c_ispeed = speed_t(B38400)
        t.c_ospeed = speed_t(B38400)
        return t
    }

    func start() {
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let n = self.buffer.withUnsafeMutableBytes { read(self.fd, $0.baseAddress, $0.count) }
            if n > 0 {
                // A read brings about 1 KB at most, so while the main thread is busy what's read next joins what it
                // hasn't taken yet: one trip to it for each read made a long cat spend most of its time waiting.
                self.pendingLock.lock()
                self.buffer.withUnsafeBytes { self.pending.append($0.baseAddress!.assumingMemoryBound(to: UInt8.self), count: n) }
                let handOver = !self.handingOver
                self.handingOver = true
                // Reading pauses at this much until the main thread catches up (back-pressure keeps the UI responsive).
                if self.pending.count >= PTYProcess.maxPending { self.readingPaused = true; src.suspend() }
                self.pendingLock.unlock()
                if handOver { DispatchQueue.main.async { self.takePending(src) } }
            } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                src.cancel()
                DispatchQueue.main.async { self.handleExit() }
            }
        }
        let fdToClose = fd
        src.setCancelHandler { close(fdToClose) }
        src.resume()
        readSource = src

        let ps = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: ioQueue)
        ps.setEventHandler { [weak self] in
            guard let self else { return }
            var status: Int32 = 0
            waitpid(self.pid, &status, WNOHANG)
            // Give the reader a moment to drain any final output.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.handleExit() }
        }
        ps.resume()
        procSource = ps
    }

    /// Main thread: everything read since the last time, in one piece.
    private func takePending(_ src: DispatchSourceRead) {
        pendingLock.lock()
        let data = pending
        pending = Data()
        handingOver = false
        let paused = readingPaused
        readingPaused = false
        pendingLock.unlock()
        onData?(data)
        if paused { src.resume() }
    }

    private func handleExit() {
        guard !finished else { return }
        finished = true
        onExit?()
    }

    func write(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        let fd = self.fd
        writeQueue.async { [weak self] in
            guard let self, !self.closed else { return }
            var off = 0
            var spins = 0
            while off < bytes.count {
                let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + off, bytes.count - off) }
                if n > 0 {
                    off += n
                } else if n < 0 && (errno == EAGAIN || errno == EINTR) && spins < 1000 {
                    spins += 1
                    usleep(1000)
                } else {
                    break
                }
            }
        }
    }

    func resize(cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) {
        var ws = winsize(ws_row: UInt16(max(rows, 1)), ws_col: UInt16(max(cols, 1)),
                         ws_xpixel: UInt16(clamping: pixelWidth), ws_ypixel: UInt16(clamping: pixelHeight))
        _ = ioctl(fd, PTYProcess.TIOCSWINSZ, &ws)
    }

    /// Hangs up the child (if still running) and releases the PTY. Safe to call more than once.
    func terminate() {
        if !finished {
            finished = true
            // Listed first: once the shell and its jobs are gone, what they started no longer traces back to this pane.
            let nested = nestedJobGroups()
            if PTYProcess.quitting { PTYProcess.hungUp.formUnion(sessionGroups()) }
            kill(pid, SIGHUP)
            nested.forEach { killpg($0, SIGHUP) }
        }
        guard !closed else { return }
        closed = true
        // The read source's cancel handler closes the descriptor.
        readSource?.cancel()
        procSource?.cancel()
        let pid = self.pid
        writeQueue.async {
            var status: Int32 = 0
            // Reap without blocking forever.
            for _ in 0..<20 {
                if waitpid(pid, &status, WNOHANG) != 0 { return }
                usleep(50_000)
            }
            kill(pid, SIGKILL)
            waitpid(pid, &status, 0)
        }
    }

    /// Solanum is quitting: the panes hung up now are remembered (see `sweepStopped`). Only then, so a group long
    /// gone whose number came back for something else is never touched.
    static var quitting = false
    private static var hungUp = Set<pid_t>()

    /// Every process group in this shell's session: its own and its jobs'.
    private func sessionGroups() -> Set<pid_t> {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var groups: Set<pid_t> = [pid]
        for p in pids.prefix(Int(max(count, 0))) where getsid(p) == pid {
            let g = getpgid(p)
            if g > 0 { groups.insert(g) }
        }
        return groups
    }

    /// As Solanum quits: a few seconds on, whatever of the panes' sessions is left stopped is ended. A job caught
    /// restoring the terminal as the shell hung up (ssh) can stop itself for good, with nothing left to continue it; 22
    /// such ssh sessions, and their shells, had piled up over weeks of restarts. Only stopped ones: anything still
    /// running was meant to (a `nohup`, a disowned job) or is finishing.
    static func sweepStopped() {
        let groups = hungUp.filter { $0 > 1 }
        guard !groups.isEmpty else { return }
        let list = groups.map(String.init).joined(separator: ",")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 3; for p in $(/usr/bin/pgrep -g \(list)); do case $(/bin/ps -o stat= -p $p) in T*) kill -KILL $p ;; esac; done"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    /// Process groups started by the shell's jobs rather than by the shell (a script with `set -m` gives each of its
    /// background jobs one). The shell hangs up its own jobs, unless they were disowned, but knows nothing of these, so
    /// they'd outlive the pane. What left the session (a daemon) or outlived its parent (already detached) isn't included.
    private func nestedJobGroups() -> Set<pid_t> {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var children: [pid_t: [(pid: pid_t, group: pid_t)]] = [:]
        for p in pids.prefix(Int(max(count, 0))) where p != pid && getsid(p) == pid {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(p, PROC_PIDTBSDINFO, 0, &info, size) == size else { continue }
            children[pid_t(info.pbi_ppid), default: []].append((p, pid_t(info.pbi_pgid)))
        }
        var stack = children[pid] ?? []
        var groups = Set<pid_t>()
        let shellGroups = Set(stack.map(\.group)).union([pid])
        while let p = stack.popLast() {
            groups.insert(p.group)
            stack += children[p.pid] ?? []
        }
        return groups.subtracting(shellGroups)
    }

    /// Name of the process currently in the foreground of this terminal (e.g. "vim").
    var foregroundProcessName: String? {
        let pg = tcgetpgrp(fd)
        guard pg > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: 1024)
        let n = proc_name(pg, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(cString: buf)
    }

    var hasForegroundJob: Bool {
        let pg = tcgetpgrp(fd)
        return pg > 0 && pg != pid
    }

    /// The coding agent (Claude Code, Codex, Antigravity, …) running in the foreground, if any. Asked every second for
    /// every pane (and on keys), so what a foreground process is gets remembered: looked up again when another one's
    /// in front, or after a few seconds (it may have exec'd something else).
    var foregroundAgent: AgentKind? {
        let pg = tcgetpgrp(fd)
        guard pg > 0, pg != pid else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        agentLock.lock()
        let known = agentSeen
        agentLock.unlock()
        if let known, known.pg == pg, now - known.at < 5 { return known.kind }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let exe = proc_pidpath(pg, &path, UInt32(path.count)) > 0 ? String(cString: path) : ""
        var name = [CChar](repeating: 0, count: 1024)
        let named = proc_name(pg, &name, UInt32(name.count)) > 0 ? String(cString: name) : ""
        let kind = AgentKind.detect(name: named, path: exe, args: PTYProcess.arguments(of: pg))
        agentLock.lock()
        agentSeen = (pg, kind, now)
        agentLock.unlock()
        return kind
    }
    private var agentSeen: (pg: pid_t, kind: AgentKind?, at: TimeInterval)?
    private let agentLock = NSLock()

    var foregroundIsClaudeCode: Bool { foregroundAgent == .claude }

    /// A process's argv, from KERN_PROCARGS2 (argc, the exec path, padding, then the arguments).
    static func arguments(of pid: pid_t) -> [String] { launched(pid).arguments }

    /// A variable of a process's environment, as it was started with (nil for another user's, or one that hides it).
    static func environment(_ name: String, of pid: pid_t) -> String? {
        launched(pid, variable: name + "=").variable.map { String($0.dropFirst(name.count + 1)) }
    }

    /// (The rest of its environment, which can hold secrets, is passed over.)
    private static func launched(_ pid: pid_t, variable: String? = nil) -> (arguments: [String], variable: String?) {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return ([], nil) }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return ([], nil) }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size && buf[i] != 0 { i += 1 }
        while i < size && buf[i] == 0 { i += 1 }
        var args: [String] = []
        while i < size, args.count < argc || variable != nil {
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            // The environment follows the arguments, up to an empty one.
            if args.count >= argc, i == start { break }
            if args.count < argc {
                args.append(String(decoding: buf[start..<i], as: UTF8.self))
            } else if let variable, buf[start..<i].starts(with: variable.utf8) {
                return (args, String(decoding: buf[start..<i], as: UTF8.self))
            }
            i += 1
        }
        return (args, nil)
    }

    /// The shell's current working directory (works without shell integration).
    var currentDirectory: String? { PTYProcess.directory(of: pid) }

    /// The foreground program's process (group leader), when one is running.
    var foregroundPID: pid_t? {
        let pg = tcgetpgrp(fd)
        return pg > 0 && pg != pid ? pg : nil
    }

    static func directory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: info.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }
}

/// Writes shell-integration scripts and builds the launch command for the user's shell.
enum ShellIntegration {
    static var dir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Solanum/shell")
    }

    /// Each pane's own shell history (see `PaneState.history`), kept across restarts.
    /// (SOLANUM_HISTORY_DIR for a dev run, so a test's shells keep out of the user's.)
    static var historyDir: URL {
        if let d = ProcessInfo.processInfo.environment["SOLANUM_HISTORY_DIR"] { return URL(fileURLWithPath: d) }
        return dir.deletingLastPathComponent().appendingPathComponent("history")
    }

    static func historyFile(_ id: String) -> String { historyDir.appendingPathComponent(id).path }

    static func install() {
        let fm = FileManager.default
        // Panes' histories nobody's used for 60 days (their tabs were closed long ago).
        let history = historyDir, shell = dir
        try? fm.createDirectory(at: history, withIntermediateDirectories: true)
        DispatchQueue.global(qos: .utility).async {
            let old = Date().addingTimeInterval(-60 * 86400)
            for name in (try? fm.contentsOfDirectory(atPath: history.path)) ?? [] {
                let p = history.appendingPathComponent(name).path
                if let d = (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date, d < old { try? fm.removeItem(atPath: p) }
            }
        }
        try? fm.createDirectory(at: shell.appendingPathComponent("zsh"), withIntermediateDirectories: true)
        // Shells need the scripts before the first pane starts. Reuse matching files.
        func installScript(_ text: String, _ name: String) {
            let url = shell.appendingPathComponent(name)
            let data = Data(text.utf8)
            if (try? Data(contentsOf: url)) != data { try? data.write(to: url, options: .atomic) }
        }
        let shared = sshWrapper + extras + QuestionsHook.shellFunction
        installScript(bashScript + shared, "solanum.bash")
        installScript(zshScript + shared, "solanum.zsh")
        installScript(zshEnv, "zsh/.zshenv")
    }

    static func userShell() -> String {
        let configured = Config.shared.shell.trimmingCharacters(in: .whitespaces)
        if !configured.isEmpty { return configured }
        if let pw = getpwuid(getuid()), let sh = pw.pointee.pw_shell {
            let s = String(cString: sh)
            if !s.isEmpty { return s }
        }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    static func launchCommand() -> (exe: String, args: [String], env: [String: String]) {
        let shell = userShell()
        let name = (shell as NSString).lastPathComponent
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Solanum"
        env["TERM_PROGRAM_VERSION"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["SOLANUM_INTEGRATION_DIR"] = dir.path
        // Claude Code with its classic renderer: its full-screen one ("flicker-free", the alt screen) takes the whole
        // screen and scrolls itself, so nothing Solanum adds for it works there (prompts, turns, pictures, the chat).
        // The shell integration sets it again after the user's profile, in case that sets otherwise.
        env["CLAUDE_CODE_NO_FLICKER"] = "0"
        // Silence macOS bash's "default shell is now zsh" notice on every new tab.
        env["BASH_SILENCE_DEPRECATION_WARNING"] = "1"
        for k in ["TERM_SESSION_ID", "ITERM_SESSION_ID", "INSIDE_EMACS", "__CFBundleIdentifier", "XPC_SERVICE_NAME", "SOLANUM_BASH_LOGIN"] {
            env.removeValue(forKey: k)
        }
        guard Config.shared.shellIntegration else {
            return (shell, ["-" + name], env)
        }
        switch name {
        case "bash":
            env["SOLANUM_BASH_LOGIN"] = "1"
            return (shell, ["bash", "--init-file", dir.appendingPathComponent("solanum.bash").path, "-i"], env)
        case "zsh":
            if let z = env["ZDOTDIR"] { env["SOLANUM_ZDOTDIR"] = z }
            env["ZDOTDIR"] = dir.appendingPathComponent("zsh").path
            return (shell, ["-zsh"], env)
        default:
            return (shell, ["-" + name], env)
        }
    }

    /// Shared by bash and zsh. ssh runs as a multiplexing master on a private socket, announced to the
    /// terminal over OSC 1337, so the file sidebar can reuse the already-authenticated connection.
    /// Skipped when the user has their own ssh alias or function. Unless the user's config sets keepalives, ssh
    /// probes the server every 15 s, so a dead connection ends within 45 s instead of hanging the pane (and the
    /// sidebar's commands) until TCP gives up. The exit status is reported too (255: the connection was lost).
    /// What ssh itself prints goes through `__solanum_ssh_err`: the host turning down one of the sidebar's channels
    /// ("channel N: open failed", when it allows fewer sessions than are open) goes to ~/Library/Logs/Solanum/ssh.log
    /// instead of into the middle of what's being typed; everything else (a login banner, errors) shows as usual.
    static let sshWrapper = #"""
    if ! alias ssh >/dev/null 2>&1 && ! typeset -f ssh >/dev/null 2>&1; then
    __solanum_ssh_err() {
        local __solanum_l __solanum_log="$HOME/Library/Logs/Solanum/ssh.log"
        while IFS= read -r __solanum_l || [ -n "$__solanum_l" ]; do
            case "$__solanum_l" in
            "channel "[0-9]*": open failed"*)
                mkdir -p "${__solanum_log%/*}" 2>/dev/null
                printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${__solanum_l%$'\r'}" >> "$__solanum_log" 2>/dev/null ;;
            *) printf '%s\n' "$__solanum_l" >&2 ;;
            esac
        done
    }
    function ssh {
        if [ ! -t 0 ] || [ ! -t 1 ]; then command ssh "$@"; return; fi
        # A session over a connection that's already open (-S its socket, from a new terminal Solanum opened beside
        # one): that socket is this pane's too, and how the first was started is what logging in again uses.
        local __solanum_mux="" __solanum_prev="" __solanum_a
        for __solanum_a in "$@"; do [ "$__solanum_prev" = "-S" ] && __solanum_mux="$__solanum_a"; __solanum_prev="$__solanum_a"; done
        if [ -n "$__solanum_mux" ]; then
            printf '\033]1337;SolanumSSHArgs=%s\007' "${SOLANUM_SSH_ARGS:-$(printf '%q ' "$@" | base64 | tr -d '\n')}" > /dev/tty
            printf '\033]1337;SolanumSSH=%s\007' "$__solanum_mux" > /dev/tty
            command ssh "$@"
            local __solanum_r=$?
            printf '\033]1337;SolanumSSHExit=%s\007' "$__solanum_r" > /dev/tty
            printf '\033]1337;SolanumSSH=\007' > /dev/tty
            return $__solanum_r
        fi
        local __solanum_d="$HOME/.config/solanum/ssh"
        mkdir -p "$__solanum_d" 2>/dev/null && chmod 700 "$__solanum_d" 2>/dev/null
        local __solanum_s="$__solanum_d/$$-$RANDOM$RANDOM"
        local __solanum_alive=() __solanum_g __solanum_ret=0
        __solanum_g=$(command ssh -G "$@" 2>/dev/null)
        if printf '%s\n' "$__solanum_g" | grep -qi '^serveraliveinterval 0$'; then
            __solanum_alive=(-o ServerAliveInterval=15 -o ServerAliveCountMax=3)
        fi
        printf '\033]1337;SolanumSSHArgs=%s\007' "$(printf '%q ' "$@" | base64 | tr -d '\n')" > /dev/tty
        printf '\033]1337;SolanumSSH=%s\007' "$__solanum_s" > /dev/tty
        if printf '%s\n' "$__solanum_g" | grep -qi '^forkafterauthentication yes$'; then
            # -f: it keeps running after this returns, so its messages can't go through a filter that's waited for.
            command ssh -o ControlMaster=auto -o "ControlPath=$__solanum_s" -o ControlPersist=no "${__solanum_alive[@]}" "$@"
            __solanum_ret=$?
        else
            # Its stderr through the filter, its stdout and stdin still the terminal; the status is ssh's.
            { { command ssh -o ControlMaster=auto -o "ControlPath=$__solanum_s" -o ControlPersist=no "${__solanum_alive[@]}" "$@" 2>&1 1>&3 3>&-; } | __solanum_ssh_err
              __solanum_ret=${PIPESTATUS[0]-${pipestatus[1]}}; } 3>&1
        fi
        printf '\033]1337;SolanumSSHExit=%s\007' "$__solanum_ret" > /dev/tty
        printf '\033]1337;SolanumSSH=\007' > /dev/tty
        rm -f "$__solanum_s" 2>/dev/null
        return $__solanum_ret
    }
    fi

    """#

    /// Shared by bash and zsh: Settings › Aliases (re-read before each prompt, so edits apply to open tabs) and a
    /// `settings` command that opens the Settings window.
    static let extras = #"""
    __solanum_load_aliases() {
        # zsh doesn't word-split $vars; eval keeps the zsh-only syntax away from bash's parser.
        if [ -n "$ZSH_VERSION" ]; then eval 'set -- ${=__solanum_alias_names}'; else set -- $__solanum_alias_names; fi
        local __solanum_n
        for __solanum_n in "$@"; do unalias "$__solanum_n" 2>/dev/null; done
        [ -r "$SOLANUM_INTEGRATION_DIR/aliases.sh" ] && . "$SOLANUM_INTEGRATION_DIR/aliases.sh"
    }
    if ! type settings >/dev/null 2>&1; then
    function settings { printf '\033]1337;SolanumOpenSettings\007' > /dev/tty; }
    fi

    """#

    static let bashScript = #"""
    # Solanum shell integration for bash (loaded via --init-file).
    # Emulates a login shell, then adds hooks that mark prompts/commands with OSC 133.
    if [ -n "$SOLANUM_BASH_LOGIN" ]; then
        unset SOLANUM_BASH_LOGIN
        [ -r /etc/profile ] && . /etc/profile
        if [ -r "$HOME/.bash_profile" ]; then . "$HOME/.bash_profile"
        elif [ -r "$HOME/.bash_login" ]; then . "$HOME/.bash_login"
        elif [ -r "$HOME/.profile" ]; then . "$HOME/.profile"
        fi
    fi

    if [ -z "$__solanum_hooked" ] && [ -n "$PS1" ]; then
        __solanum_hooked=1
        # Append to the history file instead of overwriting it, so tabs don't erase each other's history.
        shopt -s histappend
        __solanum_running=0
        __solanum_ready=0

        __solanum_precmd() {
            local ret=$?
            if [ "$__solanum_running" = 1 ]; then
                printf '\033]133;D;%s\007' "$ret"
            fi
            __solanum_running=0
            printf '\033]7;file://%s%s\007' "${HOSTNAME:-localhost}" "$PWD"
            # Save each command as it runs so ⌃H history includes other tabs' commands.
            builtin history -a 2>/dev/null
            __solanum_pane_history
            __solanum_load_aliases
            return $ret
        }

        # This pane's own history ($SOLANUM_HISTFILE, kept across restarts): ↑ goes through what was run in this tab,
        # newest first, and nothing else. At the first prompt the shared file's lines (bash reads $HISTFILE only once
        # this init file is done) make way for it; ⌃H still searches them all. Each command goes into both files as it
        # starts, so one still running when the tab closes (a dev server, at a restart) is kept. histappend (above)
        # means bash only ever adds to the shared file, never rewrites it with this tab's lines.
        __solanum_histcmd=
        # The newest history entry, as "<number> <command>" ($HISTCMD and `fc -ln -1` don't give it from PROMPT_COMMAND
        # in macOS's bash 3.2: the first is 1, the second the entry before).
        __solanum_lasthist() {
            local h
            h=$(HISTTIMEFORMAT= builtin history 1 2>/dev/null)
            h="${h#"${h%%[![:space:]]*}"}"
            __solanum_lastnum="${h%%[!0-9]*}"
            h="${h#"$__solanum_lastnum"}"
            __solanum_lasttext="${h#"${h%%[![:space:]]*}"}"
        }
        __solanum_pane_history() {
            [ -n "$SOLANUM_HISTFILE" ] || return 0
            __solanum_lasthist
            if [ -z "$__solanum_histcmd" ]; then
                builtin history -c
                if [ -r "$SOLANUM_HISTFILE" ]; then
                    local n
                    n=$(wc -l < "$SOLANUM_HISTFILE" 2>/dev/null)
                    if [ "${n:-0}" -gt 2000 ]; then
                        tail -n 1000 "$SOLANUM_HISTFILE" > "$SOLANUM_HISTFILE.tmp" 2>/dev/null && mv -f "$SOLANUM_HISTFILE.tmp" "$SOLANUM_HISTFILE"
                    fi
                    builtin history -r "$SOLANUM_HISTFILE"
                fi
                # Numbered afresh after the clear: what's newest now, so this tab's first command counts as new.
                __solanum_lasthist
                __solanum_histcmd=${__solanum_lastnum:-0}
                return 0
            fi
            # A new history entry since the last prompt (none for a blank line, or one HISTCONTROL left out).
            [ "${__solanum_lastnum:-0}" = "$__solanum_histcmd" ] && return 0
            __solanum_histcmd=${__solanum_lastnum:-0}
            [ -n "$__solanum_lasttext" ] && builtin printf '%s\n' "$__solanum_lasttext" >> "$SOLANUM_HISTFILE"
            return 0
        }

        __solanum_postcmd() {
            case "$PS1" in *'133;A'*) ;; *) PS1='\[\033]133;A\007\]'"$PS1" ;; esac
            case "$PS1" in *'133;B'*) ;; *) PS1="$PS1"'\[\033]133;B\007\]' ;; esac
            # The continuation prompt ("> " after "for …; do" or a trailing "&&") marks where the command goes on.
            case "$PS2" in *'133;B'*) ;; *) PS2="$PS2"'\[\033]133;B\007\]' ;; esac
            # Claude Code with its classic renderer, once, after the profile (which may set otherwise): its full-screen
            # one takes the screen, so none of what Solanum adds for it (prompts, turns, pictures, the chat) works.
            [ -n "$__solanum_classic" ] || { export CLAUDE_CODE_NO_FLICKER=0; __solanum_classic=1; }
            __solanum_ready=1
        }

        __solanum_preexec() {
            case "$BASH_COMMAND" in __solanum_precmd*) __solanum_ready=0; return ;; esac
            [ -n "$COMP_LINE" ] && return
            if [ "$__solanum_ready" = 1 ]; then
                __solanum_ready=0
                __solanum_running=1
                printf '\033]133;C\007'
                # Into the history files now, not at the next prompt, which a long-running command may never reach.
                builtin history -a 2>/dev/null
                __solanum_pane_history
            fi
        }

        if [ -n "$PROMPT_COMMAND" ]; then
            PROMPT_COMMAND="__solanum_precmd; ${PROMPT_COMMAND%;}; __solanum_postcmd"
        else
            PROMPT_COMMAND="__solanum_precmd; __solanum_postcmd"
        fi
        if [ -z "$(trap -p DEBUG)" ]; then
            trap '__solanum_preexec' DEBUG
        fi
    fi

    """#

    static let zshEnv = #"""
    # Solanum: restore the user's ZDOTDIR, load their .zshenv, then install integration.
    if [[ -n "${SOLANUM_ZDOTDIR-}" ]]; then
        ZDOTDIR="$SOLANUM_ZDOTDIR"
        unset SOLANUM_ZDOTDIR
    else
        unset ZDOTDIR
    fi
    [[ -r "${ZDOTDIR:-$HOME}/.zshenv" ]] && source "${ZDOTDIR:-$HOME}/.zshenv"
    if [[ -o interactive && -r "$SOLANUM_INTEGRATION_DIR/solanum.zsh" ]]; then
        source "$SOLANUM_INTEGRATION_DIR/solanum.zsh"
    fi

    """#

    static let zshScript = #"""
    # Solanum shell integration for zsh.
    typeset -gi _solanum_running=0
    _solanum_precmd() {
        local ret=$?
        (( _solanum_running )) && print -n "\e]133;D;${ret}\a"
        _solanum_running=0
        print -n "\e]7;file://${HOST}${PWD}\a"
        _solanum_pane_history
        __solanum_load_aliases
        precmd_functions=(${precmd_functions:#_solanum_post} _solanum_post)
        return $ret
    }
    # This pane's own history ($SOLANUM_HISTFILE, kept across restarts): read in at the first prompt, after the shared
    # file, so ↑ in a restored tab starts with what was run in it; each command then goes into it too.
    typeset -g _solanum_histcmd=
    _solanum_pane_history() {
        [[ -n "$SOLANUM_HISTFILE" ]] || return 0
        if [[ -z "$_solanum_histcmd" ]]; then
            if [[ -r "$SOLANUM_HISTFILE" ]]; then
                local n=$(wc -l < "$SOLANUM_HISTFILE" 2>/dev/null)
                if (( ${n:-0} > 2000 )); then
                    tail -n 1000 "$SOLANUM_HISTFILE" > "$SOLANUM_HISTFILE.tmp" 2>/dev/null && mv -f "$SOLANUM_HISTFILE.tmp" "$SOLANUM_HISTFILE"
                fi
                fc -RI "$SOLANUM_HISTFILE"
            fi
            _solanum_histcmd=$HISTCMD
            return 0
        fi
        [[ "$HISTCMD" == "$_solanum_histcmd" ]] && return 0
        _solanum_histcmd=$HISTCMD
        local c="$(fc -ln -1 2>/dev/null)"
        [[ -n "$c" ]] && print -r -- "$c" >> "$SOLANUM_HISTFILE"
        return 0
    }
    _solanum_post() {
        [[ "$PS1" == *'133;A'* ]] || PS1=$'%{\e]133;A\a%}'"$PS1"
        [[ "$PS1" == *'133;B'* ]] || PS1="$PS1"$'%{\e]133;B\a%}'
        [[ "$PS2" == *'133;B'* ]] || PS2="$PS2"$'%{\e]133;B\a%}'
        # Claude Code with its classic renderer, once, after .zshrc (see the bash integration's __solanum_postcmd).
        [[ -n "$_solanum_classic" ]] || { export CLAUDE_CODE_NO_FLICKER=0; typeset -g _solanum_classic=1; }
    }
    _solanum_preexec() {
        _solanum_running=1
        print -n "\e]133;C\a"
        # Into this pane's file now, not at the next prompt, which a long-running command may never reach.
        _solanum_pane_history
    }
    autoload -Uz add-zsh-hook
    add-zsh-hook precmd _solanum_precmd
    add-zsh-hook preexec _solanum_preexec
    # _solanum_precmd moves _solanum_post to the end for the next prompt; zsh has already listed this prompt's hooks
    # by then, so it's added now too, or the first prompt has no marks (and a restored `claude -c` waits for a key).
    add-zsh-hook precmd _solanum_post

    """#
}
