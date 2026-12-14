import Foundation
import WinSDK

// Sharing themes, as on the Mac (ThemeShareCard.swift, ThemeImport.swift, ThemeAccount.swift there), with Core's
// ThemePack and ThemeService doing the work: Share Theme… saves a theme file (Name.solanumtheme), copies a link that
// carries the theme (solanum://theme/…, for one without pictures), or publishes it to the themes service after signing
// in with GitHub's device flow; the service's session is kept in Windows' Credential Manager. A theme file
// double-clicked, or a theme link clicked, starts `Solanum.exe --open-theme <file or link>` (registered for the user at
// startup), which asks before installing it into the themes folder; a Solanum already running sees the new theme there.

enum ThemeMarketShare {
    // MARK: Web requests

    /// Sends it with curl.exe (part of Windows 10 and 11), waiting for the answer: call it off the window's thread.
    /// The headers go in a file, so a session never shows in a process list.
    static func send(_ r: ThemeService.Request, timeout: Int = 30) -> (data: Data?, status: Int) {
        let temp = Projects.tempFolder, id = UUID().uuidString
        let out = WindowsPath.join(temp, "solanum-web-\(id).out"), body = WindowsPath.join(temp, "solanum-web-\(id).in")
        let headers = WindowsPath.join(temp, "solanum-web-\(id).h")
        defer { for f in [out, body, headers] { try? FileManager.default.removeItem(atPath: f) } }
        var args = ["-sS", "-X", r.method, "--max-time", String(timeout), "-o", out, "-w", "%{http_code}", "-A", "Solanum"]
        let lines = r.headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n")
        if !lines.isEmpty, (try? Data(lines.utf8).write(to: URL(fileURLWithPath: headers))) != nil { args += ["-H", "@" + headers] }
        if let data = r.body, (try? data.write(to: URL(fileURLWithPath: body))) != nil { args += ["--data-binary", "@" + body] }
        args.append(r.url)
        let curl = WindowsPath.join(ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows", "System32\\curl.exe")
        let exited = DispatchSemaphore(value: 0), lock = NSLock()
        var printed = Data()
        guard let child = HiddenProcess(executable: curl, arguments: args, extraEnvironment: [:]) else { return (nil, 0) }
        child.onOutput = { d in lock.lock(); printed.append(d); lock.unlock() }
        child.onExit = { _ in exited.signal() }
        if exited.wait(timeout: .now() + .seconds(timeout + 10)) == .timedOut {
            child.terminate()
            return (nil, 0)
        }
        lock.lock()
        let status = Int(String(decoding: printed, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        lock.unlock()
        return (FileManager.default.contents(atPath: out), status)
    }

    // MARK: The session, in Credential Manager

    private static let credential = "Solanum themes service"

    static func storedSession() -> (token: String, login: String)? {
        var found: PCREDENTIALW?
        let ok = wide(credential).withUnsafeBufferPointer { CredReadW($0.baseAddress, DWORD(CRED_TYPE_GENERIC), 0, &found) }
        guard ok, let c = found?.pointee, let blob = c.CredentialBlob else { return nil }
        defer { CredFree(found) }
        let data = Data(bytes: blob, count: Int(c.CredentialBlobSize))
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: String], let t = j["token"] else { return nil }
        return (t, j["login"] ?? "")
    }

    static func store(token: String, login: String) {
        guard var blob = try? JSONSerialization.data(withJSONObject: ["token": token, "login": login]).map({ $0 }) else { return }
        var target = wide(credential), user = wide(login.isEmpty ? "GitHub" : login)
        blob.withUnsafeMutableBufferPointer { b in
            target.withUnsafeMutableBufferPointer { t in
                user.withUnsafeMutableBufferPointer { u in
                    var c = CREDENTIALW()
                    c.`Type` = DWORD(CRED_TYPE_GENERIC)
                    c.TargetName = t.baseAddress
                    c.UserName = u.baseAddress
                    c.CredentialBlob = b.baseAddress
                    c.CredentialBlobSize = DWORD(b.count)
                    c.Persist = DWORD(CRED_PERSIST_LOCAL_MACHINE)
                    _ = CredWriteW(&c, 0)
                }
            }
        }
    }

    static func forgetSession() {
        _ = wide(credential).withUnsafeBufferPointer { CredDeleteW($0.baseAddress, DWORD(CRED_TYPE_GENERIC), 0) }
    }

    // MARK: Sharing

    /// A theme of yours ready to share: its file read (or made, from a Windows Terminal or VS Code one) and its pictures.
    static func prepare(_ spec: ThemeSpec, file: URL, author: String) throws -> ThemePack.Contents {
        guard let data = ThemeShare.solanumJSON(spec, file: file) else { throw ThemePack.Problem("Its file can't be read.") }
        return try ThemePack.prepare(data, author: author) { name in
            ThemeFiles.imageURL(ThemeImage(file: name)).flatMap { FileManager.default.contents(atPath: $0.path) }
        }
    }

    /// Save Theme File…: where to put it, asked; nil if not saved.
    static func saveFile(_ c: ThemePack.Contents, owner: HWND?) -> String? {
        var buffer = [UInt16](repeating: 0, count: 4096)
        let name = Array(ThemePack.fileName(c).utf16)
        buffer.replaceSubrange(0..<min(name.count, 4000), with: name.prefix(4000))
        var filter = Array("Solanum theme\u{0}*.\(ThemePack.fileExtension)\u{0}\u{0}".utf16)
        var title = wide("Save Theme File"), ext = wide(ThemePack.fileExtension)
        let picked = buffer.withUnsafeMutableBufferPointer { file -> Bool in
            filter.withUnsafeMutableBufferPointer { f -> Bool in
                title.withUnsafeMutableBufferPointer { t -> Bool in
                    ext.withUnsafeMutableBufferPointer { e -> Bool in
                        var info = OPENFILENAMEW()
                        info.lStructSize = DWORD(MemoryLayout<OPENFILENAMEW>.size)
                        info.hwndOwner = owner
                        info.lpstrFile = file.baseAddress
                        info.nMaxFile = DWORD(file.count)
                        info.lpstrFilter = UnsafePointer(f.baseAddress)
                        info.lpstrTitle = UnsafePointer(t.baseAddress)
                        info.lpstrDefExt = UnsafePointer(e.baseAddress)
                        info.Flags = DWORD(OFN_EXPLORER | OFN_OVERWRITEPROMPT | OFN_NOCHANGEDIR)
                        return GetSaveFileNameW(&info)
                    }
                }
            }
        }
        guard picked, let end = buffer.firstIndex(of: 0), end > 0 else { return nil }
        let path = String(decoding: buffer[..<end], as: UTF16.self)
        return (try? ThemePack.file(c).write(to: URL(fileURLWithPath: path))) != nil ? path : nil
    }

    /// Copy Link: the web form when there's a themes service (clickable anywhere), else solanum://theme/….
    static func copyLink(_ c: ThemePack.Contents) throws -> String {
        let app = try ThemePack.link(c)
        let link = ThemePack.webLink(app) ?? app
        FieldClipboard.set(link)
        return link
    }

    /// Sends it for review; the service's words, and whether it took it. Off the window's thread.
    static func publish(_ c: ThemePack.Contents, session: String) -> (ok: Bool, message: String) {
        guard let r = ThemeService.upload(ThemePack.file(c), session: session) else { return (false, "No themes service is set up.") }
        let (data, status) = send(r, timeout: 120)
        if status == 401 { forgetSession() }
        let said = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })?["message"] as? String
        return status == 200 || status == 202 ? (true, said ?? "It appears in the marketplace once it's approved.") : (false, ThemeService.message(data, status: status))
    }

    // MARK: Signing in

    /// GitHub's device flow, off the window's thread: `code` is called (on the window's thread) with the code to type;
    /// `wanted` (asked on the window's thread) says whether to keep waiting; `done` gets the session, or why not.
    static func signIn(code: @escaping (ThemeService.DeviceCode) -> Void, wanted: @escaping () -> Bool,
                       done: @escaping (Result<(token: String, login: String), ThemePack.Problem>) -> Void) {
        func finish(_ r: Result<(token: String, login: String), ThemePack.Problem>) { TerminalWindow.onAnyWindowThread { done(r) } }
        startThread {
            guard let info = ThemeService.info() else { return finish(.failure(.init("No themes service is set up."))) }
            let (d, s) = send(info)
            guard s == 200, let client = d.flatMap(ThemeService.parseClientID) else {
                return finish(.failure(.init(s == 200 ? "The themes service hasn't set up signing in with GitHub yet." : ThemeService.message(d, status: s))))
            }
            let (cd, cs) = send(ThemeService.deviceCode(clientID: client))
            guard cs == 200, let device = cd.flatMap(ThemeService.parseDeviceCode) else { return finish(.failure(.init("GitHub didn't give a sign-in code (\(cs))."))) }
            TerminalWindow.onAnyWindowThread { code(device) }
            let until = Date().addingTimeInterval(TimeInterval(device.expiresIn))
            var every = device.interval
            while Date() < until {
                Thread.sleep(forTimeInterval: TimeInterval(every))
                let ask = DispatchSemaphore(value: 0)
                var keepGoing = true
                TerminalWindow.onAnyWindowThread { keepGoing = wanted(); ask.signal() }
                ask.wait()
                guard keepGoing else { return }
                let (pd, _) = send(ThemeService.pollToken(clientID: client, deviceCode: device.deviceCode))
                switch ThemeService.parsePoll(pd) {
                case .pending(let slow): if slow { every += 5 }
                case .failed(let why): return finish(.failure(.init(why)))
                case .token(let token):
                    guard let r = ThemeService.session(githubToken: token) else { return finish(.failure(.init("No themes service is set up."))) }
                    let (sd, ss) = send(r)
                    guard ss == 200, let session = sd.flatMap(ThemeService.parseSession) else { return finish(.failure(.init(ThemeService.message(sd, status: ss)))) }
                    store(token: session.token, login: session.login)
                    return finish(.success(session))
                }
            }
            finish(.failure(.init("The code ran out before it was entered. Try again.")))
        }
    }

    static func open(_ url: String) {
        _ = wide(url).withUnsafeBufferPointer { ShellExecuteW(nil, nil, $0.baseAddress, nil, nil, 1) }
    }

    // MARK: Taking one in

    /// Writes it into `dir` (replacing your theme of the same name), then (unless `reload` is off, for tests) reads the
    /// themes again and, with `apply`, switches to it. Its name there, or why it couldn't.
    /// A marketplace theme (`marketplace`, its id) goes under its id, as ThemeMarketplace.installNames names its files.
    static func install(_ c: ThemePack.Contents, into dir: URL, apply: Bool, reload: Bool = true, marketplace: String? = nil) -> Result<String, ThemePack.Problem> {
        let settings = AppSettings.shared
        var c = c
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let base: String
        if let id = marketplace {
            base = id
        } else if let old = settings.customThemeFiles.first(where: { $0.key.caseInsensitiveCompare(c.name) == .orderedSame }) {
            base = old.value.deletingPathExtension().lastPathComponent
            c.json["name"] = old.key
        } else {
            let builtIn = ([ThemeSpecs.solanumDefault] + ThemeSpecs.outerWilds + ThemeSpecs.vsCode).map(\.name)
            if builtIn.contains(where: { $0.caseInsensitiveCompare(c.name) == .orderedSame }) { c.json["name"] = ThemeFiles.uniqueName(c.name) }
            let slug = ThemeMarketplace.slug(c.name)
            var b = slug, n = 2
            while FileManager.default.fileExists(atPath: dir.appendingPathComponent(b + ".json").path) { b = "\(slug)-\(n)"; n += 1 }
            base = b
        }
        do {
            for f in ThemePack.installFiles(c, base: base, marketplace: marketplace) { try f.data.write(to: dir.appendingPathComponent(f.name)) }
        } catch {
            return .failure(.init("Couldn't write it to the themes folder: \(error.localizedDescription)"))
        }
        let name = c.json["name"] as? String ?? c.name
        if reload {
            settings.reloadThemes()
            if apply { settings.set("theme", name) }
        }
        return .success(name)
    }

    /// `Solanum.exe --open-theme <file or link>`: the theme read and checked, then "Install it?", and installed.
    static func openFromCommandLine(_ what: String) -> Int32 {
        func say(_ text: String, _ flags: UINT) -> Int32 {
            wide(text).withUnsafeBufferPointer { t in wide("Solanum").withUnsafeBufferPointer { MessageBoxW(nil, t.baseAddress, $0.baseAddress, flags) } }
        }
        let contents: ThemePack.Contents
        do {
            if ThemePack.payload(in: what) != nil {
                contents = try ThemePack.read(link: what)
            } else {
                guard let data = FileManager.default.contents(atPath: what) else { throw ThemePack.Problem("It couldn't be read.") }
                contents = try ThemePack.read(data)
            }
        } catch {
            _ = say("Couldn't open the theme. " + ((error as? ThemePack.Problem)?.message ?? ""), Win.MB_ICONERROR)
            return 1
        }
        let by = contents.author.isEmpty ? "" : " by \(contents.author)"
        let replaces = AppSettings.shared.customThemeFiles.keys.contains { $0.caseInsensitiveCompare(contents.name) == .orderedSame }
            ? "\n\nIt replaces your theme of the same name." : ""
        let answer = say("Install the theme \u{201C}\(contents.name)\u{201D}\(by)?\(replaces)\n\nYes installs it and switches to it; No only installs it.",
                         UINT(MB_YESNOCANCEL) | UINT(MB_ICONQUESTION))
        // Yes (6) installs and applies it, No (7) only installs it.
        guard answer == 6 || answer == 7 else { return 0 }
        guard let dir = ThemeFiles.folder else { return 1 }
        if case .failure(let p) = install(contents, into: dir, apply: answer == 6) {
            _ = say(p.message, Win.MB_ICONERROR)
            return 1
        }
        return 0
    }

    // MARK: Windows knowing about them

    /// HKEY_CURRENT_USER, which the SDK defines with a cast Swift can't import.
    private static let currentUser = HKEY(bitPattern: UInt(bitPattern: Int(Int32(bitPattern: 0x8000_0001))))

    /// Theme files and theme links open with this Solanum (for this user only, no administrator needed), each time it
    /// starts, so they follow it when it moves. Nothing is written when they already do.
    static func registerFileTypes() {
        ThemeService.configured = AppSettings.shared.file["themes-service"].flatMap { $0.isEmpty ? nil : $0 }
        let exe = Projects.executable, command = "\"\(exe)\" --open-theme \"%1\""
        func value(_ key: String, _ name: String?) -> String? {
            var size: DWORD = 0
            let k = wide(key), n = name.map(wide)
            let found = k.withUnsafeBufferPointer { kp in
                (n ?? [0]).withUnsafeBufferPointer { np in
                    RegGetValueW(currentUser, kp.baseAddress, name == nil ? nil : np.baseAddress, DWORD(RRF_RT_REG_SZ), nil, nil, &size)
                }
            }
            guard found == 0, size > 0 else { return nil }
            var buffer = [UInt16](repeating: 0, count: Int(size) / 2 + 1)
            _ = k.withUnsafeBufferPointer { kp in
                (n ?? [0]).withUnsafeBufferPointer { np in
                    RegGetValueW(currentUser, kp.baseAddress, name == nil ? nil : np.baseAddress, DWORD(RRF_RT_REG_SZ), nil, &buffer, &size)
                }
            }
            return String(decoding: buffer.prefix { $0 != 0 }, as: UTF16.self)
        }
        func set(_ key: String, _ name: String?, _ text: String) {
            let k = wide(key), n = name.map(wide), data = wide(text)
            _ = k.withUnsafeBufferPointer { kp in
                (n ?? [0]).withUnsafeBufferPointer { np in
                    data.withUnsafeBytes { d in
                        RegSetKeyValueW(currentUser, kp.baseAddress, name == nil ? nil : np.baseAddress, DWORD(REG_SZ), d.baseAddress, DWORD(d.count))
                    }
                }
            }
        }
        let classes = "Software\\Classes\\"
        guard value(classes + "Solanum.Theme\\shell\\open\\command", nil) != command || value(classes + "solanum\\shell\\open\\command", nil) != command else { return }
        set(classes + "." + ThemePack.fileExtension, nil, "Solanum.Theme")
        set(classes + "." + ThemePack.fileExtension, "Content Type", "application/vnd.solanum.theme")
        set(classes + "Solanum.Theme", nil, "Solanum Theme")
        set(classes + "Solanum.Theme\\DefaultIcon", nil, "\"\(exe)\",0")
        set(classes + "Solanum.Theme\\shell\\open\\command", nil, command)
        set(classes + "solanum", nil, "URL:Solanum Theme Link")
        set(classes + "solanum", "URL Protocol", "")
        set(classes + "solanum\\shell\\open\\command", nil, command)
    }
}
