import AppKit

// File access for the sidebar, editor and status bar: either this Mac, or the host at the other end of an
// ssh session started in a pane. Remote commands ride the session's multiplexing socket (see
// ShellIntegration.sshWrapper), so they reuse its authentication and never prompt.

struct FileItem {
    let name: String
    let path: String
    let isDirectory: Bool
    /// A file git still tracks but that's gone from disk: listed (greyed out) so the change shows.
    var isDeleted = false
    var isHidden: Bool { name.hasPrefix(".") }
}

enum FileOp {
    case delete([String])
    case move(String, to: String)
    case copy(String, to: String)
    case makeDirectory(String)
    case makeFile(String)
}

struct FileError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

protocol FileSystem: AnyObject {
    var isRemote: Bool { get }
    /// Shown in place of local paths, e.g. "me@host".
    var hostLabel: String? { get }
    var home: String? { get }
    func list(_ dir: String, _ done: @escaping (Result<[FileItem], Error>) -> Void)
    /// Fails with "too large" past `limit` bytes.
    func read(_ path: String, limit: Int, _ done: @escaping (Result<Data, Error>) -> Void)
    /// Part of a file, and its size: from `offset` to the end (at most `tail` bytes), or with no offset, all of it
    /// when it's at most `whole` bytes and otherwise its last `tail` bytes. For big files, and for following one as
    /// it grows without reading it all again.
    func readPart(_ path: String, from offset: Int?, whole: Int, tail: Int, _ done: @escaping (Result<FilePart, Error>) -> Void)
    func write(_ data: Data, to path: String, _ done: @escaping (Error?) -> Void)
    func perform(_ op: FileOp, _ done: @escaping (Error?) -> Void)
    /// How many lines the file has before byte `offset` (its newlines), in the background; nil if it can't be told.
    func countLines(_ path: String, upTo offset: Int, _ done: @escaping (Int?) -> Void)
}

extension FileSystem {
    func read(_ path: String, _ done: @escaping (Result<Data, Error>) -> Void) {
        read(path, limit: maxEditableFileSize, done)
    }
}

/// Files larger than this open read-only (see `FileEditorView`).
let maxEditableFileSize = 50 * 1024 * 1024
/// Up to this size a read-only file still opens in full (a day's log, say); past it only its end shows.
let maxReadableFileSize = 512 * 1024 * 1024
/// How much of the end of a file past `maxReadableFileSize` shows.
let fileTailSize = 10 * 1024 * 1024

/// Past this a file is shown as `less` shows one (see `FileEditorView`, "Big files"): read-only, and only a
/// window of it held at a time, fetched in pieces of `windowChunk` as it's scrolled through. A log, past
/// `windowedLogSize` (a log isn't edited, and its mix of short and very long lines is what makes a long text jump as
/// it's laid out).
let windowedFileSize = 16 * 1024 * 1024
let windowedLogSize = 1024 * 1024
/// Small enough that adding one above the view, laid out in full (so nothing on screen moves), takes ~25 ms.
let windowChunk = 64 * 1024
/// The most a window holds before the far end of it is let go.
let windowMax = 6 * windowChunk

/// Tells editors showing files from an ssh host when those files change there. One command runs on the host for
/// all of them, for as long as any is showing: once a second it stats each, and it prints only what changed (and a
/// heartbeat every few seconds, so it ends soon after the connection does). A new command for each look would open
/// a session on the host every time (which many servers write to their auth log) and queue behind the sidebar's
/// listings; this is one session, with a stat a second. It holds its own channel, beside `ChannelGate`'s.
final class RemoteFileWatch {
    final class Token {
        fileprivate let id = UUID()
        let path: String
        fileprivate weak var watch: RemoteFileWatch?
        fileprivate init(path: String, watch: RemoteFileWatch) {
            self.path = path
            self.watch = watch
        }
        deinit {
            let id = id, w = watch
            DispatchQueue.main.async { w?.remove(id) }
        }
        func belongs(to w: RemoteFileWatch) -> Bool { watch === w }
    }

    /// Posted (object: the watch) when `live` changes.
    static let liveChanged = Notification.Name("solanumRemoteWatchLive")

    /// Whether the host is reporting: true once it's heard from (it says something at least every 5 seconds), false
    /// when it can't run or went quiet (the connection's down or hung), nil while it's starting the first time.
    private(set) var live: Bool? {
        didSet { if live != oldValue { NotificationCenter.default.post(name: Self.liveChanged, object: self) } }
    }

    /// The watch script running on the host, or nil when it can't be started (not connected).
    private let launch: (String) -> Process?
    private var entries: [UUID: (path: String, call: (String?) -> Void)] = [:]
    private var process: Process?
    private var paths: [String] = []
    private var restartQueued = false
    private var lastHeard = Date.distantPast
    /// While anything's watched: starts the watch again when it isn't running (it ended, or the connection wasn't
    /// up yet) or has gone quiet.
    private var health: Timer?
    /// The connection's background channels (see `ChannelGate`): told when the host refuses this one, and waited out.
    private let gate: ChannelGate?
    /// After the host refused it: not started again before this (longer each time in a row).
    private var retryAt = Date.distantPast
    private var backoff: TimeInterval = 0

    fileprivate convenience init(session: RemoteSession) {
        self.init(gate: ChannelGate.shared(for: session.controlPath)) { [weak session] script in
            guard let session, session.isConnected else { return nil }
            return session.sshProcess(script)
        }
    }

    /// `launch`: a process running the script (`sh -c`, over ssh for a host), or nil when it can't now.
    init(gate: ChannelGate? = nil, launch: @escaping (String) -> Process?) {
        self.gate = gate
        self.launch = launch
    }

    /// `call` gets the file's signature (see `RemoteSession.statCommand`) when watching starts and whenever it
    /// changes; nil when it's gone. While the token's kept.
    func watch(_ path: String, _ call: @escaping (String?) -> Void) -> Token {
        let t = Token(path: path, watch: self)
        entries[t.id] = (path, call)
        queueRestart()
        if health == nil {
            let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in self?.checkHealth() }
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            health = timer
        }
        return t
    }

    fileprivate func remove(_ id: UUID) {
        guard entries.removeValue(forKey: id) != nil else { return }
        queueRestart()
    }

    private func queueRestart() {
        guard !restartQueued else { return }
        restartQueued = true
        DispatchQueue.main.async { [self] in
            restartQueued = false
            restart()
        }
    }

    private func checkHealth() {
        guard !entries.isEmpty else {
            health?.invalidate()
            health = nil
            return
        }
        if process?.isRunning != true {
            // Turned down by the host lately: no asking again every 3 s (each refusal prints a line in the terminal).
            guard Date() >= retryAt, gate?.isHeld != true else { return }
            paths = []
            restart()
            if process == nil { live = false }
        } else if Date().timeIntervalSince(lastHeard) > 12 {
            Diagnostics.log("watch: nothing from the host for 12 s: starting it again")
            // Running but silent: the connection hung. Start over (on a new channel once it's back).
            live = false
            paths = []
            restart()
        }
    }

    private func restart() {
        let wanted = Array(Set(entries.values.map(\.path))).sorted()
        if wanted == paths, process?.isRunning == true { return }
        if let p = process { process = nil; p.terminate() }
        paths = wanted
        guard !wanted.isEmpty, let p = launch(Self.script(wanted)) else { return }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        let shown = wanted
        var pending = Data()
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil; return }
            pending.append(chunk)
            var lines: [String] = []
            while let nl = pending.firstIndex(of: 0x0A) {
                lines.append(String(decoding: pending[pending.startIndex..<nl], as: UTF8.self))
                pending.removeSubrange(pending.startIndex...nl)
            }
            guard !lines.isEmpty else { return }
            DispatchQueue.main.async { self?.received(lines, paths: shown) }
        }
        p.terminationHandler = { [weak self] ended in
            let errText = String(decoding: (try? err.fileHandleForReading.readToEnd()) ?? Data(), as: UTF8.self)
            DispatchQueue.main.async {
                guard let self, self.process === ended else { return }
                if ChannelGate.isRefusal(ended.terminationStatus, errText) {
                    self.backoff = min(60, max(3, self.backoff * 2))
                    self.retryAt = Date().addingTimeInterval(self.backoff)
                    self.gate?.refused()
                }
                // Ended on its own (the connection dropped, say): `checkHealth` starts it again while anything's
                // still watched and the connection's up.
                self.process = nil
                self.paths = []
                self.live = false
                Diagnostics.log("watch: ended by itself (exit \(ended.terminationStatus))")
            }
        }
        Diagnostics.log("watch: following \(wanted.count) file(s) over ssh: \(wanted.map { ($0 as NSString).lastPathComponent })")
        do {
            try p.run()
            process = p
            // It reports every file straight away; give it a while (a slow login shell) before calling it quiet.
            lastHeard = Date()
        } catch {
            paths = []
        }
    }

    /// What runs on the host for `paths`: "<index from 1>\t<signature or ->" for each that changed, "." now and then.
    static func script(_ paths: [String]) -> String {
        """
        set -- \(paths.map(shellQuote).joined(separator: " "))
        n=0
        while :; do
          i=0
          for f in "$@"; do
            i=$((i+1))
            # Opened first: on a network mount (NFS) that makes the client ask the server, where a bare stat can
            # keep answering from its cache for up to a minute while another machine writes the file.
            [ -f "$f" ] && { : < "$f"; } 2>/dev/null
            g=$(\(RemoteSession.statCommand))
            [ -n "$g" ] || g=-
            eval "p=\\${s_$i-}"
            if [ "$g" != "$p" ]; then printf '%s\\t%s\\n' "$i" "$g" || exit 0; eval "s_$i=\\$g"; fi
          done
          n=$((n+1))
          if [ "$n" -ge 5 ]; then printf '.\\n' || exit 0; n=0; fi
          sleep 1
        done
        """
    }

    private func received(_ lines: [String], paths shown: [String]) {
        guard shown == paths else { return }
        lastHeard = Date()
        backoff = 0
        live = true
        for line in lines {
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2, let i = Int(parts[0]), shown.indices.contains(i - 1) else { continue }
            let path = shown[i - 1], sig = parts[1] == "-" ? nil : parts[1]
            for e in entries.values where e.path == path { e.call(sig) }
        }
    }

    deinit {
        health?.invalidate()
        process?.terminate()
    }
}

/// Bytes read from a file (see `FileSystem.readPart`), and the file's whole size then.
struct FilePart {
    let size: Int
    let data: Data
    /// The file's signature, taken just before it was read (see `LocalFileSystem.signature`): should it change while
    /// it's read, the next look sees a difference.
    var signature: String? = nil
}

enum FilePaths {
    static func join(_ dir: String, _ name: String) -> String {
        dir == "/" ? "/" + name : dir + "/" + name
    }

    static func parent(_ path: String) -> String {
        let p = (path as NSString).deletingLastPathComponent
        return p.isEmpty ? "/" : p
    }

    /// "~/x" for paths under `home`.
    static func abbreviate(_ path: String, home: String?) -> String {
        guard let home, !home.isEmpty, home != "/" else { return path }
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// A name in `dir` that doesn't collide with `taken`: "a.txt" → "a copy.txt", "a copy 2.txt", …
    static func uniqueName(_ name: String, taken: Set<String>) -> String {
        guard taken.contains(name) else { return name }
        let ext = (name as NSString).pathExtension
        var stem = (name as NSString).deletingPathExtension
        if ext.isEmpty || stem.isEmpty { stem = name }
        let suffix = stem == name ? "" : "." + ext
        var n = 1
        while true {
            let candidate = stem + (n == 1 ? " copy" : " copy \(n)") + suffix
            if !taken.contains(candidate) { return candidate }
            n += 1
        }
    }

    static func sortedForDisplay(_ items: [FileItem]) -> [FileItem] {
        // Folders first; dotfiles after the rest so they don't crowd the top of e.g. a home folder.
        items.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            if $0.isHidden != $1.isHidden { return !$0.isHidden }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

// shellQuote is Core's (GitGraphFilter.swift).

// MARK: - Local

final class LocalFileSystem: FileSystem {
    static let shared = LocalFileSystem()
    private let queue = DispatchQueue(label: "solanum.files.local", qos: .userInitiated)

    var isRemote: Bool { false }
    var hostLabel: String? { nil }
    var home: String? { NSHomeDirectory() }

    private func async<T>(_ work: @escaping () throws -> T, _ done: @escaping (Result<T, Error>) -> Void) {
        queue.async {
            let r = Result { try work() }
            DispatchQueue.main.async { done(r) }
        }
    }

    func list(_ dir: String, _ done: @escaping (Result<[FileItem], Error>) -> Void) {
        async({
            let fm = FileManager.default
            return try fm.contentsOfDirectory(atPath: dir).map { name in
                let path = FilePaths.join(dir, name)
                var isDir: ObjCBool = false
                _ = fm.fileExists(atPath: path, isDirectory: &isDir)
                return FileItem(name: name, path: path, isDirectory: isDir.boolValue)
            }
        }, done)
    }

    func read(_ path: String, limit: Int, _ done: @escaping (Result<Data, Error>) -> Void) {
        async({
            let size = (try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
            guard size <= limit else { throw FileError(message: "This file is too large to open (\(size / 1_048_576) MB).") }
            return try Data(contentsOf: URL(fileURLWithPath: path))
        }, done)
    }

    func readPart(_ path: String, from offset: Int?, whole: Int, tail: Int, _ done: @escaping (Result<FilePart, Error>) -> Void) {
        async({
            let h = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? h.close() }
            // The size and signature of what's open, and only that much read (it may be growing): the next read
            // carries on from there, and the signature matches what a stat says until it changes again.
            var st = stat()
            let opened = fstat(h.fileDescriptor, &st) == 0
            let size = opened ? Int(st.st_size) : Int(try h.seekToEnd())
            let signature = opened && st.st_mode & S_IFMT == S_IFREG
                ? "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec) \(st.st_size) \(st.st_ino)" : nil
            let start = offset.map { min($0, size) } ?? (size <= whole ? 0 : size - tail)
            try h.seek(toOffset: UInt64(start))
            let count = min(offset == nil && size <= whole ? size : tail, size - start)
            return FilePart(size: size, data: count > 0 ? try h.read(upToCount: count) ?? Data() : Data(), signature: signature)
        }, done)
    }

    /// Not atomic, so the file keeps its permissions (e.g. an executable script stays executable).
    func write(_ data: Data, to path: String, _ done: @escaping (Error?) -> Void) {
        async({ try data.write(to: URL(fileURLWithPath: path)) }) { done($0.error) }
    }

    func countLines(_ path: String, upTo offset: Int, _ done: @escaping (Int?) -> Void) {
        async({ () -> Int in
            let h = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? h.close() }
            var left = offset, n = 0
            while left > 0, let block = try h.read(upToCount: min(left, 4 << 20)), !block.isEmpty {
                n += block.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    let end = base + raw.count
                    var p = base, c = 0
                    while p < end, let hit = memchr(p, 0x0A, end - p) {
                        c += 1
                        p = UnsafeRawPointer(hit) + 1
                    }
                    return c
                }
                left -= block.count
            }
            return n
        }) { done(try? $0.get()) }
    }

    /// Something that changes whenever the file does (its modified time, size and inode), to tell an open file it
    /// changed on disk (an agent edited it, say) without reading it. Nil when it isn't a file there. A stat:
    /// microseconds, so it's checked often.
    static func signature(_ path: String) -> String? {
        var st = stat()
        guard stat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
        return "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec) \(st.st_size) \(st.st_ino)"
    }

    func perform(_ op: FileOp, _ done: @escaping (Error?) -> Void) {
        async({
            let fm = FileManager.default
            switch op {
            case .delete(let paths):
                for p in paths { try fm.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: nil) }
            case .move(let from, let to):
                try fm.moveItem(atPath: from, toPath: to)
            case .copy(let from, let to):
                try fm.copyItem(atPath: from, toPath: to)
            case .makeDirectory(let p):
                try fm.createDirectory(atPath: p, withIntermediateDirectories: false)
            case .makeFile(let p):
                guard !fm.fileExists(atPath: p) else { throw FileError(message: "“\((p as NSString).lastPathComponent)” already exists.") }
                guard fm.createFile(atPath: p, contents: Data()) else { throw FileError(message: "Couldn't create “\((p as NSString).lastPathComponent)”.") }
            }
        }) { done($0.error) }
    }
}

private extension Result {
    var error: Failure? {
        if case .failure(let e) = self { return e }
        return nil
    }
}

// MARK: - Remote (ssh)

/// How many background commands run at once over one ssh connection. They share the user's own login as channels,
/// and sshd allows only so many per connection (MaxSessions, 10 by default, the login and the file watch included; a
/// host can set it lower, and a command stuck on the host, on a hung network mount say, keeps its session after it's
/// given up on here). Past that it refuses them, and the user's ssh prints "channel N: open failed: connect failed:
/// open failed" into their terminal. So the rest wait in line, and a refusal teaches it: one fewer at once from then
/// on, and nothing new for a while (longer each time it happens again), creeping back up a minute after the last.
final class ChannelGate {
    private static let lock = NSLock()
    private static var gates: [String: ChannelGate] = [:]

    static func shared(for controlPath: String) -> ChannelGate {
        lock.lock()
        defer { lock.unlock() }
        if let g = gates[controlPath] { return g }
        let g = ChannelGate()
        gates[controlPath] = g
        return g
    }

    /// What ssh says when the host turned the channel down.
    static func isRefusal(_ status: Int32, _ err: String) -> Bool {
        status == 255 && err.range(of: "refused by peer", options: .caseInsensitive) != nil
    }

    private let lock = NSLock()
    private let most: Int
    private(set) var limit: Int
    private var active = 0
    private var waiting: [() -> Void] = []
    private var heldUntil = Date.distantPast
    private var backoff: TimeInterval = 0
    private var lastRefused = Date.distantPast
    private let now: () -> Date
    /// Runs `drain` again once a hold is up (the main queue's clock; a test passes its own).
    private let later: (TimeInterval, @escaping () -> Void) -> Void

    init(limit: Int = 4, now: @escaping () -> Date = Date.init,
         later: @escaping (TimeInterval, @escaping () -> Void) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }) {
        most = limit
        self.limit = limit
        self.now = now
        self.later = later
    }

    /// Whether new channels are waiting out a refusal.
    var isHeld: Bool {
        lock.lock()
        defer { lock.unlock() }
        return heldUntil > now()
    }

    /// Runs `work` now or when there's room. It must call `leave` once it's done with its channel.
    func enter(_ work: @escaping () -> Void) {
        lock.lock()
        waiting.append(work)
        lock.unlock()
        drain()
    }

    func leave() {
        lock.lock()
        active -= 1
        lock.unlock()
        drain()
    }

    /// The host turned a channel down (one of these: call before its `leave`), or the file watch's: one fewer than
    /// were open, to leave room for it.
    func refused() {
        lock.lock()
        let t = now()
        limit = max(1, min(limit, active - 1))
        backoff = min(60, max(2, backoff * 2))
        heldUntil = t.addingTimeInterval(backoff)
        lastRefused = t
        let wait = backoff
        lock.unlock()
        Diagnostics.log("[bg] ssh: the host refused a channel: \(limit) at once from now on, nothing new for \(Int(wait)) s")
        later(wait) { [weak self] in self?.drain() }
    }

    /// A channel opened and ran: the host's fine with this many, and maybe one more after a quiet minute.
    func opened() {
        lock.lock()
        backoff = 0
        if limit < most, now().timeIntervalSince(lastRefused) > 60 {
            limit += 1
            lastRefused = now()
        }
        lock.unlock()
    }

    private func drain() {
        var go: [() -> Void] = []
        lock.lock()
        while active < limit, heldUntil <= now(), !waiting.isEmpty {
            go.append(waiting.removeFirst())
            active += 1
        }
        lock.unlock()
        for work in go { work() }
    }
}

/// The remote end of an ssh session running in a pane. Created as soon as the wrapper announces the
/// control socket; the socket only appears once ssh has authenticated, so `start` waits for it.
final class RemoteSession: FileSystem {
    let controlPath: String
    private(set) var hostLabel: String?
    private(set) var home: String?
    /// The interactive remote shell's folder, when it could be found (Linux hosts, via /proc).
    private(set) var cwd: String?
    /// Whether the login shell has the terminal (false while a program, or a shell from `sudo -i -u`, runs in front
    /// of it); nil when it couldn't be told.
    private(set) var loginShellInForeground: Bool?
    var onChange: (() -> Void)?
    private var readyTimer: Timer?
    private var probing = false
    private var probeAgain = false

    var isRemote: Bool { true }
    var isReady: Bool { hostLabel != nil }
    var isConnected: Bool { FileManager.default.fileExists(atPath: controlPath) }

    /// How the session was opened (`ssh` arguments, shell-quoted), when the shell integration reported them.
    let sshArgs: String?

    /// Not a connection yet: files restored from a saved session wait on one to their host (see
    /// `FileEditorView.follow`), and logging in again uses `sshArgs`.
    let awaitingLogin: Bool

    init(controlPath: String, sshArgs: String? = nil) {
        self.controlPath = controlPath
        self.sshArgs = sshArgs
        awaitingLogin = false
        // Dev aid, in snapshot runs: a shell that says its ssh socket is a "solanum-devssh-…" file in the temporary
        // folder gets a session on this Mac (see `init(devLocal:latency:)`), so losing one can be tried without a server.
        if Headless.active, (controlPath as NSString).lastPathComponent.hasPrefix("solanum-devssh-"),
           controlPath.hasPrefix(NSTemporaryDirectory()) {
            devLatency = 0
        }
    }

    /// Dev aid: an "ssh host" that's this Mac, its commands run by a local sh after `latency` seconds (a slow link),
    /// so the remote code paths (reads, the watch) can be tried without a server. `controlPath` must exist.
    private var devLatency: TimeInterval?
    init(devLocal controlPath: String, latency: TimeInterval) {
        self.controlPath = controlPath
        sshArgs = nil
        awaitingLogin = false
        hostLabel = "dev@local"
        home = NSHomeDirectory()
        devLatency = latency
    }

    /// For files restored from a saved session that were open on `host`, reached with `sshArgs`.
    init(awaiting host: String, sshArgs: String) {
        controlPath = ""
        self.sshArgs = sshArgs
        hostLabel = host
        awaitingLogin = true
    }

    /// A command that opens another shell on the same host, in `dir` (running `command` there first): the
    /// original ssh arguments again, or, if those weren't reported, a session over the original connection
    /// while it's still open.
    /// Just how to reach the host from a session's `ssh` arguments (as the shell quoted them): its options and
    /// destination, without a command to run there or a `-t`/`-T`. The session may itself have been a reconnect,
    /// whose command would otherwise be run again ahead of the new one. Nil without a destination.
    static func connectionArgs(_ args: String) -> String? {
        // Words as the shell splits them, each as written (to put back as is) and as it reads (to look at).
        var words: [(raw: Substring, value: String)] = []
        var i = args.startIndex
        while i < args.endIndex {
            while i < args.endIndex, args[i] == " " || args[i] == "\t" { i = args.index(after: i) }
            guard i < args.endIndex else { break }
            let start = i
            var value = ""
            var quote: Character?
            while i < args.endIndex {
                let c = args[i]
                if quote == nil, c == " " || c == "\t" { break }
                if c == "\\", quote != "'", args.index(after: i) < args.endIndex {
                    i = args.index(after: i)
                    value.append(args[i])
                } else if quote == nil, c == "'" || c == "\"" {
                    quote = c
                } else if c == quote {
                    quote = nil
                } else {
                    value.append(c)
                }
                i = args.index(after: i)
            }
            words.append((args[start..<i], value))
        }
        // Options of ssh's that take a value (as the next word, or joined on: -p22).
        let valued = Set("BbcDEeFIiJLlmOoPpQRSWw")
        var kept: [Substring] = []
        var k = 0
        while k < words.count {
            let w = words[k].value
            guard w.hasPrefix("-"), w.count > 1 else {
                // The destination; anything after it is a command for the host.
                kept.append(words[k].raw)
                return kept.joined(separator: " ")
            }
            if w == "--" { k += 1; continue }
            let flags = w.dropFirst()
            if let at = flags.firstIndex(where: { valued.contains($0) }) {
                let joined = flags[flags.index(after: at)...]
                kept.append(words[k].raw)
                if joined.isEmpty, k + 1 < words.count {
                    k += 1
                    kept.append(words[k].raw)
                }
            } else if !flags.allSatisfy({ $0 == "t" || $0 == "T" }) {
                // Other flags (-A, -v, -4…) stay; -t and -T are the reconnect's own business.
                kept.append(words[k].raw)
            }
            k += 1
        }
        return nil
    }

    func reconnectCommand(in dir: String?, then command: String? = nil) -> String? {
        let first = command.map { $0 + "; " } ?? ""
        // A folder that's gone (since a session was saved, say) leaves the login in the home folder rather than ending it.
        let remote = dir.map { " " + shellQuote("cd " + shellQuote($0) + " 2>/dev/null; " + first + "exec \"$SHELL\" -l") } ?? ""
        if let sshArgs, let connect = Self.connectionArgs(sshArgs) { return "ssh -t " + connect + remote }
        guard isConnected else { return nil }
        return "ssh -t -S " + shellQuote(controlPath) + " -o ControlMaster=no solanum-remote" + remote
    }

    /// A command for another terminal on this host, in `dir`: over this connection while it's open (no password asked
    /// again, as VS Code's terminals share theirs), else logging in again as `reconnectCommand` does. The ssh wrapper
    /// takes the shared socket as that terminal's, and `SOLANUM_SSH_ARGS` as how to log in again should it drop.
    func newTerminalCommand(in dir: String?, then command: String? = nil) -> String? {
        guard isConnected else { return reconnectCommand(in: dir, then: command) }
        let first = command.map { $0 + "; " } ?? ""
        let remote = " " + shellQuote((dir.map { "cd " + shellQuote($0) + " 2>/dev/null; " } ?? "") + first + "exec \"$SHELL\" -l")
        let args = sshArgs.flatMap { $0.isEmpty ? nil : "SOLANUM_SSH_ARGS=" + shellQuote(Data(($0 + " ").utf8).base64EncodedString()) + " " } ?? ""
        return args + "ssh -t -S " + shellQuote(controlPath) + " -o ControlMaster=no solanum-remote" + remote
    }

    deinit { readyTimer?.invalidate() }

    func start() {
        readyTimer?.invalidate()
        readyTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            guard self.isConnected else { return }
            t.invalidate()
            self.readyTimer = nil
            self.refresh()
        }
    }

    /// Re-reads user@host, home and the remote shell's folder; calls `onChange` when any of them changed.
    func refresh() {
        guard isConnected else { return }
        if probing { probeAgain = true; return }
        probing = true
        run(Self.probeScript) { [weak self] status, out, _ in
            guard let self else { return }
            self.probing = false
            if status == 0 {
                let lines = String(decoding: out, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                let label = lines.first.flatMap { $0.isEmpty ? nil : $0 }
                let home = lines.count > 1 && !lines[1].isEmpty ? lines[1] : nil
                let cwd = lines.count > 2 && lines[2].hasPrefix("/") ? lines[2] : nil
                let fg: Bool? = lines.count > 3 ? (lines[3] == "fg" ? true : lines[3] == "bg" ? false : nil) : nil
                if label != self.hostLabel || home != self.home || (cwd != nil && cwd != self.cwd) || fg != self.loginShellInForeground {
                    self.hostLabel = label
                    self.home = home
                    self.loginShellInForeground = fg
                    if let cwd { self.cwd = cwd }
                    self.onChange?()
                }
            }
            if self.probeAgain {
                self.probeAgain = false
                self.refresh()
            }
        }
    }

    /// Prints user@host, $HOME, then the folder of the session's interactive shell (walk up from this command to the
    /// per-connection sshd, then take its child whose stdin is a pty), and "fg" or "bg": whether that shell has the
    /// terminal (its process group is the terminal's foreground one).
    private static let probeScript = #"""
    h=$(hostname 2>/dev/null || uname -n)
    printf '%s@%s\n%s\n' "$(id -un 2>/dev/null)" "${h%%.*}" "$HOME"
    p=$$
    while [ "$p" -gt 1 ] 2>/dev/null; do
      case $(cat /proc/$p/comm 2>/dev/null) in sshd*) break ;; '') p=0; break ;; esac
      p=$(sed 's/.*) [A-Za-z] \([0-9]*\).*/\1/' /proc/$p/stat 2>/dev/null)
    done
    if [ "$p" -gt 1 ] 2>/dev/null; then
      kids=$(cat /proc/$p/task/*/children 2>/dev/null)
      [ -n "$kids" ] || kids=$(pgrep -P "$p" 2>/dev/null)
      for k in $kids; do
        case $(readlink /proc/$k/fd/0 2>/dev/null) in /dev/pts/*)
          printf '%s\n' "$(readlink /proc/$k/cwd 2>/dev/null)"
          set -- $(sed 's/.*) //' /proc/$k/stat 2>/dev/null)
          if [ -n "$6" ]; then if [ "$3" = "$6" ]; then echo fg; else echo bg; fi; fi
          break ;; esac
      done
    fi
    """#

    // MARK: Running commands

    fileprivate func sshProcess(_ script: String) -> Process {
        let p = Process()
        if let lag = devLatency {
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "sleep \(lag)\n" + script]
            return p
        }
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // The host name is a placeholder: with -S the command goes straight to the existing master.
        p.arguments = ["-S", controlPath, "-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "LogLevel=ERROR",
                       "-o", "RemoteCommand=none", "-T", "solanum-remote", "sh -c " + shellQuote(script)]
        return p
    }

    /// Why nothing can be done through it: it ended, or (restored) it hasn't started.
    var endedMessage: String {
        awaitingLogin ? "Not connected to \(hostLabel ?? "the host") yet." : "The ssh session has ended."
    }

    /// Runs a POSIX sh script on the host; `done` gets (exit status, stdout, stderr) on the main queue.
    func run(_ script: String, input: Data? = nil, timeout: TimeInterval = 60, tries: Int = 3,
             _ done: @escaping (Int32, Data, String) -> Void) {
        guard isConnected else {
            done(255, Data(), endedMessage)
            return
        }
        // Waits its turn: each of these is a channel on the user's own ssh connection (see `ChannelGate`).
        let gate = ChannelGate.shared(for: controlPath)
        let asked = Date()
        let what = Diagnostics.enabled ? Self.diagLabel(script) : ""
        let report: (Int32, Data, String) -> Void = { status, out, err in
            let took = Diagnostics.ms(asked)
            if took > 1000 || status != 0 { Diagnostics.log("ssh \(self.hostLabel ?? "?"): \(what) took \(took) ms, exit \(status), \(out.count) bytes") }
            done(status, out, err)
        }
        gate.enter { [self] in
            if Diagnostics.enabled, Date().timeIntervalSince(asked) > 0.5 {
                Diagnostics.log("[bg] ssh \(hostLabel ?? "?"): \(what) waited \(Diagnostics.ms(asked)) ms for a free channel")
            }
            let p = sshProcess(script)
            let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = errPipe
            p.standardInput = inPipe
            DispatchQueue.global(qos: .userInitiated).async {
                do { try p.run() } catch {
                    gate.leave()
                    DispatchQueue.main.async { report(255, Data(), error.localizedDescription) }
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak p] in if let p, p.isRunning { p.terminate() } }
                let group = DispatchGroup()
                var out = Data(), err = Data()
                group.enter()
                DispatchQueue.global().async { out = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                group.enter()
                DispatchQueue.global().async { err = errPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                if let input { try? inPipe.fileHandleForWriting.write(contentsOf: input) }
                try? inPipe.fileHandleForWriting.close()
                // Past the limit, given up on rather than waited for (something on the host can hold the pipes open).
                guard group.wait(timeout: .now() + timeout + 3) == .success else {
                    if p.isRunning { p.terminate() }
                    gate.leave()
                    DispatchQueue.main.async { report(124, Data(), "Timed out.") }
                    return
                }
                p.waitUntilExit()
                let status = p.terminationStatus
                let errText = String(decoding: err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                // Turned down by the host (too many sessions): it waits a while and tries again, a couple of times.
                if ChannelGate.isRefusal(status, errText) {
                    gate.refused()
                    gate.leave()
                    DispatchQueue.main.async {
                        guard tries > 1 else { return report(status, out, "The host is refusing more sessions on this connection (its MaxSessions).") }
                        self.run(script, input: input, timeout: timeout, tries: tries - 1, done)
                    }
                    return
                }
                if status != 255 { gate.opened() }
                gate.leave()
                DispatchQueue.main.async { report(status, out, errText) }
            }
        }
    }

    /// What a script does, for the diagnostics log: its first line that isn't just setting the file.
    private static func diagLabel(_ script: String) -> String {
        let lines = script.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let line = lines.first { !$0.isEmpty && !$0.hasPrefix("f=") && !$0.hasPrefix("[ -f") && !$0.hasPrefix("#") } ?? lines.first ?? ""
        return "\"" + String(line.prefix(70)) + "\""
    }

    private func check(_ status: Int32, _ err: String, _ fallback: String) -> Error? {
        guard status != 0 else { return nil }
        return FileError(message: err.isEmpty ? fallback : err)
    }

    func list(_ dir: String, _ done: @escaping (Result<[FileItem], Error>) -> Void) {
        let script = """
        cd \(shellQuote(dir)) || exit 1
        for f in * .[!.]* ..?*; do
          [ -e "$f" ] || [ -L "$f" ] || continue
          if [ -d "$f" ]; then printf 'd/%s\\0' "$f"; else printf 'f/%s\\0' "$f"; fi
        done
        """
        run(script) { [weak self] status, out, err in
            if let e = self?.check(status, err, "Couldn't list \(dir).") { return done(.failure(e)) }
            let items = out.split(separator: 0).compactMap { raw -> FileItem? in
                let s = String(decoding: raw, as: UTF8.self)
                guard s.count > 2 else { return nil }
                let name = String(s.dropFirst(2))
                return FileItem(name: name, path: FilePaths.join(dir, name), isDirectory: s.hasPrefix("d"))
            }
            done(.success(items))
        }
    }

    func read(_ path: String, limit: Int, _ done: @escaping (Result<Data, Error>) -> Void) {
        let script = """
        f=\(shellQuote(path))
        [ -f "$f" ] || { echo "Not a regular file." >&2; exit 1; }
        s=$(wc -c < "$f" | tr -d ' ')
        [ "$s" -le \(limit) ] || { echo "This file is too large to open ($((s / 1048576)) MB)." >&2; exit 1; }
        cat -- "$f"
        """
        run(script) { [weak self] status, out, err in
            if let e = self?.check(status, err, "Couldn't read \(path).") { return done(.failure(e)) }
            done(.success(out))
        }
    }

    /// The size on the first line, then the bytes; only the part asked for crosses the connection.
    func readPart(_ path: String, from offset: Int?, whole: Int, tail: Int, _ done: @escaping (Result<FilePart, Error>) -> Void) {
        // Only up to the size its signature has, though the file may have grown since: the next read carries on
        // from there, and the watch (which reports that same signature) doesn't see a change that isn't one.
        let part = offset.map { """
            n=$(($s - \($0))); [ "$n" -gt \(tail) ] && n=\(tail)
            if [ "$n" -gt 0 ]; then tail -c +\($0 + 1) -- "$f" | head -c "$n"; fi
            """ } ?? """
            if [ "$s" -le \(whole) ]; then head -c "$s" -- "$f"; else tail -c +$(($s - \(tail) + 1)) -- "$f" | head -c \(tail); fi
            """
        let script = """
        f=\(shellQuote(path))
        [ -f "$f" ] || { echo "Not a regular file." >&2; exit 1; }
        # Opened first: on a network mount that makes the client ask the server (as the watch does).
        { : < "$f"; } 2>/dev/null
        g=$(\(Self.statCommand))
        s=$(printf '%s\\n' "$g" | awk '{print $(NF-1)}')
        case "$s" in ''|*[!0-9]*) s=$(wc -c < "$f" | tr -d ' ') ;; esac
        printf '%s\\t%s\\n' "$s" "$g"
        \(part)
        """
        run(script, timeout: 600) { [weak self] status, out, err in
            if let e = self?.check(status, err, "Couldn't read \(path).") { return done(.failure(e)) }
            // "<size>\t<signature>", then the bytes.
            let head = out.firstIndex(of: 0x0A).map { String(decoding: out[..<$0], as: UTF8.self).components(separatedBy: "\t") } ?? []
            guard let nl = out.firstIndex(of: 0x0A), let size = head.first.flatMap({ Int($0) }) else {
                return done(.failure(FileError(message: "Couldn't read \(path).")))
            }
            let sig = head.count > 1 && !head[1].isEmpty ? head[1] : nil
            done(.success(FilePart(size: size, data: Data(out[out.index(after: nl)...]), signature: sig)))
        }
    }

    /// A file's signature on the host, as `LocalFileSystem.signature` is here (its modified time, size and inode), for
    /// the file in `$f`: GNU stat (Linux, to the nanosecond), else BSD's. Empty when it isn't there.
    static let statCommand = #"stat -c '%y %s %i' -- "$f" 2>/dev/null || stat -f '%Fm %z %i' -- "$f" 2>/dev/null"#

    func countLines(_ path: String, upTo offset: Int, _ done: @escaping (Int?) -> Void) {
        run("head -c \(max(0, offset)) -- \(shellQuote(path)) | wc -l", timeout: 120) { status, out, _ in
            done(status == 0 ? Int(String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) : nil)
        }
    }

    /// The signature now (one command; `fileWatch` follows files that are showing without one each time).
    func signature(_ path: String, _ done: @escaping (String?) -> Void) {
        run("f=\(shellQuote(path)); [ -f \"$f\" ] || exit 1; \(Self.statCommand)", timeout: 15) { status, out, _ in
            let sig = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            done(status == 0 && !sig.isEmpty ? sig : nil)
        }
    }

    /// Follows the files showing from this host (see `RemoteFileWatch`).
    private(set) lazy var fileWatch = RemoteFileWatch(session: self)

    /// The bytes land in a temporary file first and only replace the file's contents once they've all arrived, so a
    /// connection lost mid-save leaves the file as it was. `cat >` then rewrites it in place, keeping its
    /// permissions and owner.
    func write(_ data: Data, to path: String, _ done: @escaping (Error?) -> Void) {
        let script = """
        f=\(shellQuote(path))
        t=$(mktemp "${f%/*}/.solanum-save-XXXXXX" 2>/dev/null || mktemp "${TMPDIR:-/tmp}/solanum-save-XXXXXX") || exit 1
        cat > "$t" || { rm -f "$t"; exit 1; }
        [ "$(wc -c < "$t" | tr -d ' ')" -eq \(data.count) ] || { rm -f "$t"; echo "The connection was lost while saving; the file wasn't changed." >&2; exit 1; }
        cat "$t" > "$f"; s=$?
        rm -f "$t"
        exit $s
        """
        run(script, input: data) { [weak self] status, _, err in
            done(self?.check(status, err, "Couldn't save \(path)."))
        }
    }

    func perform(_ op: FileOp, _ done: @escaping (Error?) -> Void) {
        let noClobber: (String) -> String = { "[ -e \(shellQuote($0)) ] && { echo \(shellQuote("“\(($0 as NSString).lastPathComponent)” already exists.")) >&2; exit 1; }\n" }
        let script: String
        switch op {
        case .delete(let paths): script = "rm -rf -- " + paths.map(shellQuote).joined(separator: " ")
        case .move(let from, let to): script = noClobber(to) + "mv -- \(shellQuote(from)) \(shellQuote(to))"
        case .copy(let from, let to): script = noClobber(to) + "cp -Rp -- \(shellQuote(from)) \(shellQuote(to))"
        case .makeDirectory(let p): script = "mkdir -- \(shellQuote(p))"
        case .makeFile(let p): script = noClobber(p) + ": > \(shellQuote(p))"
        }
        run(script) { [weak self] status, _, err in
            done(self?.check(status, err, "The operation failed."))
        }
    }

}

// MARK: - Transfers between file systems

/// Copies between two file systems (this Mac and an ssh host, or two hosts) by streaming tar, so whole
/// folders go in one go. Between two hosts the files are staged on this Mac (see `relay`). The copy is unpacked in a hidden temporary folder next to its
/// destination and only then renamed into place, so a failed transfer never leaves a partial file under the
/// real name, and an existing item is never overwritten.
enum FileTransfer {
    static func copy(_ path: String, from src: FileSystem, into dir: String, as name: String, on dst: FileSystem,
                     _ done: @escaping (Error?) -> Void) {
        if src is RemoteSession, dst is RemoteSession { return relay(path, from: src, into: dir, as: name, on: dst, done) }
        let parent = FilePaths.parent(path), base = (path as NSString).lastPathComponent
        let target = FilePaths.join(dir, name)
        let unpack = """
        [ -e \(shellQuote(target)) ] && { echo \(shellQuote("“\(name)” already exists.")) >&2; exit 1; }
        t=$(mktemp -d \(shellQuote(FilePaths.join(dir, ".solanum-XXXXXX")))) || exit 1
        if tar -xf - -C "$t" && mv -- "$t/"\(shellQuote(base)) \(shellQuote(target)); then rmdir "$t"; else rm -rf "$t"; exit 1; fi
        """
        let reader: Process, writer: Process
        switch src {
        case let remote as RemoteSession:
            guard remote.isConnected else { return done(FileError(message: remote.endedMessage)) }
            reader = remote.sshProcess("tar -C \(shellQuote(parent)) -cf - \(shellQuote(base))")
        default:
            reader = tarProcess(["-cf", "-", "-C", parent, base])
        }
        switch dst {
        case let remote as RemoteSession:
            guard remote.isConnected else { return done(FileError(message: remote.endedMessage)) }
            writer = remote.sshProcess(unpack)
        default:
            writer = Process()
            writer.executableURL = URL(fileURLWithPath: "/bin/sh")
            writer.arguments = ["-c", unpack]
        }
        pipe(reader, writer, done)
    }

    /// Host to host: down into a fresh folder under the staging folder (Settings › Preferences), back up
    /// from there, then the staged copy is deleted whether or not the upload worked.
    private static func relay(_ path: String, from src: FileSystem, into dir: String, as name: String, on dst: FileSystem,
                              _ done: @escaping (Error?) -> Void) {
        let stage = Config.shared.transferStagingDir.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        } catch {
            return done(FileError(message: "Couldn't create the staging folder \(stage.deletingLastPathComponent().path): \(error.localizedDescription)"))
        }
        let base = (path as NSString).lastPathComponent
        let local = LocalFileSystem.shared
        func finish(_ error: Error?) {
            try? FileManager.default.removeItem(at: stage)
            done(error)
        }
        copy(path, from: src, into: stage.path, as: base, on: local) { error in
            if let error { return finish(error) }
            copy(FilePaths.join(stage.path, base), from: local, into: dir, as: name, on: dst, finish)
        }
    }

    /// Mac tar without the AppleDouble (._*) files and extended attributes other systems trip over.
    private static func tarProcess(_ args: [String]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["--no-mac-metadata", "--no-xattrs"] + args
        var env = ProcessInfo.processInfo.environment
        env["COPYFILE_DISABLE"] = "1"
        p.environment = env
        return p
    }

    private static func text(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
            .split(separator: "\n").filter { !$0.contains("Error exit delayed") }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func pipe(_ from: Process, _ to: Process, _ done: @escaping (Error?) -> Void) {
        let link = Pipe(), errFrom = Pipe(), errTo = Pipe()
        from.standardOutput = link
        to.standardInput = link
        from.standardError = errFrom
        to.standardError = errTo
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try to.run()
                try from.run()
            } catch {
                if to.isRunning { to.terminate() }
                DispatchQueue.main.async { done(error) }
                return
            }
            // Both stderrs are drained as the transfer goes: one that filled its pipe would stall its process.
            let group = DispatchGroup()
            var fromErr = Data(), toErr = Data()
            group.enter()
            DispatchQueue.global().async { fromErr = errFrom.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            group.enter()
            DispatchQueue.global().async { toErr = errTo.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            from.waitUntilExit()
            to.waitUntilExit()
            group.wait()
            let (readErr, writeErr) = (text(fromErr), text(toErr))
            // Whichever end failed first: if the reader just lost its pipe, the writer gave up (e.g. the name
            // was taken); otherwise the writer's complaint (an empty archive) is only a consequence.
            let readerBroke = readErr.isEmpty || readErr.contains("Write error") || readErr.contains("Broken pipe")
            let err = from.terminationStatus != 0 && !readerBroke ? readErr : writeErr.isEmpty ? readErr : writeErr
            let failed = from.terminationStatus != 0 || to.terminationStatus != 0
            DispatchQueue.main.async { done(failed ? FileError(message: err.isEmpty ? "The transfer failed." : err) : nil) }
        }
    }
}

extension Notification.Name {
    /// Posted with a `FileSystem` as the object after items were added to or removed from it outside the
    /// sidebar doing the work; sidebars showing that file system refresh.
    static let solanumFilesChanged = Notification.Name("SolanumFilesChanged")
    /// A file or folder was renamed in place: `object` is its file system, `userInfo["old"]` and `["new"]` its paths.
    /// Open editors of it, or of anything inside it, move along.
    static let solanumFileRenamed = Notification.Name("SolanumFileRenamed")
    /// A sidebar saw `git status` change: `object` is its file system. Open editors check their own file again.
    static let solanumGitStatusChanged = Notification.Name("SolanumGitStatusChanged")
    /// An editor saved a file: `object` is its file system, `userInfo["path"]` its path.
    static let solanumFileSaved = Notification.Name("SolanumFileSaved")
    /// An ssh session (`object`, a `RemoteSession`) is logged in and knows its host: files and tabs still on a
    /// lost session to that host move to it.
    static let solanumRemoteReady = Notification.Name("SolanumRemoteReady")
}
