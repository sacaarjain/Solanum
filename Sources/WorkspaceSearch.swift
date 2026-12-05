import AppKit

// Search in Project Folder (⇧⌘F, or the sidebar's magnifying glass): searches the text of the files under the folder the sidebar is on, from the palette. It runs
// where the folder is (over the ssh session for a remote one), with ripgrep if that's there, else `git grep` in a
// repository, else `grep`: the first two leave out what .gitignore does.

/// One search at a time, reporting what it's found as it goes. Starting another, or letting go of this, stops the last:
/// a broad search over a big folder shouldn't keep running behind each key typed.
final class WorkspaceSearcher {
    private static let timeLimit: TimeInterval = 20
    /// What's running, for stopping it when Solanum quits (a child process would otherwise carry on by itself).
    private static var running: Process?
    private static let stopAtExit: Void = { atexit { WorkspaceSearcher.running?.terminate() } }()
    private let dir: String
    private let remote: RemoteSession?
    private var generation = 0
    private var process: Process?

    init(dir: String, remote: RemoteSession?) {
        self.dir = dir
        self.remote = remote
    }

    deinit { process?.terminate() }

    func cancel() {
        generation += 1
        process?.terminate()
        process = nil
    }

    /// `update` gets the matches so far on the main queue, last with `done` true; `stopped` if it hit the time limit.
    func start(_ query: String, options: SearchOptions = .init(), update: @escaping (_ matches: [WorkspaceMatch], _ done: Bool, _ stopped: Bool) -> Void) {
        cancel()
        let mine = generation
        if let remote {
            GitRunner(dir: dir, remote: remote).run(WorkspaceMatch.remoteScript(query: query, options: options), timeout: Self.timeLimit + 5) { [weak self] _, out, _ in
                guard let self, self.generation == mine else { return }
                update(WorkspaceMatch.parse(out), true, false)
            }
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", WorkspaceMatch.localScript(query: query, dir: dir, options: options)]
        // Apps started from the Dock get a bare PATH, as for git (see GitRunner).
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return update([], true, false) }
        process = p
        _ = Self.stopAtExit
        Self.running = p
        // Up to here on the main queue; the reading isn't, and goes back there to report.
        let report: ([WorkspaceMatch], Bool, Bool) -> Void = { [weak self] m, done, stopped in
            DispatchQueue.main.async {
                guard let self, self.generation == mine else { return }
                update(m, done, stopped)
            }
        }
        var timedOut = false
        let limiter = DispatchWorkItem { [weak p] in
            timedOut = true
            p?.terminate()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.timeLimit, execute: limiter)
        DispatchQueue.global(qos: .userInitiated).async {
            let handle = pipe.fileHandleForReading
            var buffer = Data()
            var matches: [WorkspaceMatch] = []
            var lastReport = Date()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                // Whole lines only; the rest waits for the next chunk.
                if let end = buffer.lastIndex(of: 0x0A) {
                    matches += WorkspaceMatch.parse(buffer[...end])
                    buffer.removeSubrange(...end)
                }
                if matches.count > WorkspaceMatch.limit {
                    p.terminate()
                    break
                }
                if Date().timeIntervalSince(lastReport) > 0.2 {
                    lastReport = Date()
                    report(matches, false, false)
                }
            }
            limiter.cancel()
            report(matches, true, timedOut)
        }
    }
}

extension CommandPalette {
    /// Opens over `folder`: searches as it's typed (with VS Code's toggles: match case, whole word, regular expression),
    /// counting each occurrence, overall and in each file's header. Choosing a result calls `open` with its full path, line
    /// and the query. With the replace field open (⇧⌘H, or the chevron), ⏎ there replaces every occurrence in the files
    /// found, ⌘⏎ on a result those in its file, ⌥⏎ those on its line.
    static func findInFolder(in window: NSWindow, fs: FileSystem, folder: String, query: String = "",
                             open: @escaping (String, Int, String) -> Void) {
        let searcher = WorkspaceSearcher(dir: folder, remote: fs as? RemoteSession)
        let shown = FilePaths.abbreviate(folder, home: fs.home)
        let find = Find()
        var pending: DispatchWorkItem?
        /// The last search's matches, for replacing.
        var found: (query: String, matches: [WorkspaceMatch]) = ("", [])
        weak var current: CommandPalette?
        func replace(_ paths: [String], lines: [String: Set<Int>]?, confirm: Bool) {
            guard let palette = current, !found.query.isEmpty, !paths.isEmpty else { return NSSound.beep() }
            let q = found.query, options = find.options, replacement = find.replacement
            let shownMatches = found.matches.filter { paths.contains($0.path) && (lines?[$0.path]?.contains($0.line) ?? true) }
            let n = shownMatches.reduce(0) { $0 + WorkspaceMatch.occurrences(of: q, in: $1.text, options: options) }
            let go = {
                palette.setResults([], scope: "Replacing…", message: "Replacing…")
                WorkspaceReplace.run(fs: fs, folder: folder, paths: paths, lines: lines, query: q, replacement: replacement, options: options) { [weak palette] count, files, failed in
                    guard let palette else { return }
                    palette.requery()
                    var note = "Replaced \(count) in \(files) file\(files == 1 ? "" : "s")"
                    if !failed.isEmpty { note += " · couldn't write \(failed.joined(separator: ", "))" }
                    palette.noteAfterNextResults(note)
                }
            }
            guard confirm, !Headless.active else { return go() }
            let alert = NSAlert()
            alert.messageText = "Replace \(n) occurrence\(n == 1 ? "" : "s") in \(paths.count) file\(paths.count == 1 ? "" : "s") with “\(replacement)”?"
            alert.informativeText = found.matches.count >= WorkspaceMatch.limit ? "Only the files listed (the first \(WorkspaceMatch.limit) results) are changed." : "Files open in Solanum are read again."
            alert.addButton(withTitle: "Replace")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { r in if r == .alertFirstButtonReturn { go() } }
        }
        find.onReplaceAll = { _ in replace(Array(Set(found.matches.map(\.path))).sorted(), lines: nil, confirm: true) }
        showLive(in: window, placeholder: "Search in files…", scope: "in \(shown)", message: "Type to search this folder.", query: query, find: find) { palette, typed in
            current = palette
            pending?.cancel()
            searcher.cancel()
            let q = typed
            guard q.count >= 2 || (find.options.regex && !q.isEmpty) else {
                found = ("", [])
                palette.setResults([], scope: "in \(shown)", message: q.isEmpty ? "Type to search this folder." : "Keep typing…")
                return
            }
            if find.options.regex, WorkspaceMatch.expression(q, options: find.options) == nil {
                palette.setResults([], scope: "in \(shown)", message: "Not a valid regular expression.")
                return
            }
            palette.setSearching()
            let options = find.options
            let work = DispatchWorkItem { [weak palette] in
                searcher.start(q, options: options) { [weak palette] all, done, stopped in
                    guard let palette else { return }
                    let matches = Array(all.prefix(WorkspaceMatch.limit))
                    found = (q, matches)
                    // Occurrences, per line and per file (a line can hold several).
                    var perFile: [String: Int] = [:]
                    var perLine: [Int] = []
                    for m in matches {
                        let k = WorkspaceMatch.occurrences(of: q, in: m.text, options: options)
                        perLine.append(k)
                        perFile[m.path, default: 0] += k
                    }
                    var items: [Item] = []
                    var last: String?
                    for (i, m) in matches.enumerated() {
                        if m.path != last {
                            let k = perFile[m.path] ?? 0
                            var header = Item.header("\(m.path)  ·  \(k) match\(k == 1 ? "" : "es")")
                            header.keepsCase = true
                            items.append(header)
                            last = m.path
                        }
                        let full = FilePaths.join(folder, m.path)
                        var item = Item(title: WorkspaceMatch.excerpt(m.text, query: q, options: options),
                                        path: perLine[i] > 1 ? "line \(m.line) · \(perLine[i])×" : "line \(m.line)", shortcut: "") {
                            open(full, m.line, q)
                        }
                        // Picked out as typed (the whole-word and regular-expression matches aren't plain substrings).
                        item.highlight = options.regex || options.wholeWord ? nil : q
                        // With the replace field open: ⌘⏎ replaces in this file, ⌥⏎ on this line.
                        item.alternate = { if find.replaceShown { replace([m.path], lines: nil, confirm: false) } else { open(full, m.line, q) } }
                        item.optionAlternate = { if find.replaceShown { replace([m.path], lines: [m.path: [m.line]], confirm: false) } else { open(full, m.line, q) } }
                        items.append(item)
                    }
                    let total = perLine.reduce(0, +)
                    let files = perFile.count
                    let count = all.count > matches.count ? "\(total)+ results (the first \(matches.count) lines)"
                        : !done ? "\(total)…" : stopped ? "\(total), stopped after 20s"
                        : "\(total) result\(total == 1 ? "" : "s")"
                    let scope = matches.isEmpty ? (done && stopped ? "stopped after 20s · \(shown)" : "in \(shown)") : "\(count) in \(files) file\(files == 1 ? "" : "s") · \(shown)"
                    palette.setResults(items, scope: scope, message: !done ? "Searching…" : stopped ? "Nothing found before the 20 second limit." : "No results in \(shown).",
                                       keepSelection: true)
                }
            }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
        }
        find.onChange = { current?.requery() }
    }
}

/// Replacing in the files found: each read, its occurrences replaced (all of them, or only on some lines), and written
/// back where something changed. Over an ssh session too.
enum WorkspaceReplace {
    static func run(fs: FileSystem, folder: String, paths: [String], lines: [String: Set<Int>]?, query: String, replacement: String,
                    options: SearchOptions, done: @escaping (_ count: Int, _ files: Int, _ failed: [String]) -> Void) {
        var count = 0, files = 0
        var failed: [String] = []
        let group = DispatchGroup()
        for rel in paths {
            let path = FilePaths.join(folder, rel)
            group.enter()
            fs.read(path) { result in
                guard case .success(let data) = result, let text = String(data: data, encoding: .utf8) else {
                    DispatchQueue.main.async { failed.append(rel); group.leave() }
                    return
                }
                let r = WorkspaceMatch.replacing(query, with: replacement, in: text, options: options, lines: lines?[rel])
                guard r.count > 0 else { DispatchQueue.main.async { group.leave() }; return }
                fs.write(Data(r.text.utf8), to: path) { error in
                    DispatchQueue.main.async {
                        if error == nil { count += r.count; files += 1 } else { failed.append(rel) }
                        group.leave()
                    }
                }
            }
        }
        group.notify(queue: .main) { done(count, files, failed) }
    }
}
