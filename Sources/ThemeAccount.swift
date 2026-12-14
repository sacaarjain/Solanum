import AppKit
import Security

// Signing in to the themes service (Core/ThemeService.swift) with GitHub's device flow: the service names its GitHub
// app, GitHub hands out a short code, the person types it on github.com/login/device, and Solanum asks GitHub every
// few seconds until they have. The GitHub token is traded at once for the service's own session, which is kept in the
// Keychain; the token isn't kept at all. No gh, no fork, no pull request.

enum ThemeHTTP {
    /// Sends it; `done` gets the body and status on the main thread (status 0 when nothing came back).
    static func send(_ r: ThemeService.Request, timeout: TimeInterval = 30, done: @escaping (Data?, Int) -> Void) {
        guard let url = URL(string: r.url) else { return done(nil, 0) }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        req.httpMethod = r.method
        req.httpBody = r.body
        for (k, v) in r.headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("Solanum", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async { done(data, status) }
        }.resume()
    }
}

final class ThemeAccount {
    static let shared = ThemeAccount()

    /// The service's session, and who it's for.
    private(set) var session: String?
    private(set) var login: String?
    var signedIn: Bool { session != nil }

    /// Where the sign-in is: the code to type while waiting for it.
    enum Progress: Equatable {
        case idle
        case starting
        case code(ThemeService.DeviceCode)
        case finishing
        case failed(String)
    }
    private(set) var progress = Progress.idle { didSet { onChange?() } }
    var onChange: (() -> Void)?
    private var attempt = 0

    private static let keychainService = "app.solanum.themes"

    private init() {
        // A test run never touches the Keychain (a build signed differently would make macOS ask).
        if Headless.active {
            session = ProcessInfo.processInfo.environment["SOLANUM_DEV_THEME_SESSION"]
            login = session == nil ? nil : "you"
            return
        }
        if let data = Self.keychain(), let j = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            session = j["token"]
            login = j["login"]
        }
    }

    // MARK: Signing in

    /// Starts signing in; `done` once signed in (true) or not.
    func signIn(done: @escaping (Bool) -> Void) {
        attempt += 1
        let mine = attempt
        progress = .starting
        guard let info = ThemeService.info() else { return fail("No themes service is set up.", done) }
        ThemeHTTP.send(info) { [weak self] data, status in
            guard let self, mine == self.attempt else { return }
            guard status == 200, let client = data.flatMap(ThemeService.parseClientID) else {
                return self.fail(status == 200 ? "The themes service hasn't set up signing in with GitHub yet." : ThemeService.message(data, status: status), done)
            }
            ThemeHTTP.send(ThemeService.deviceCode(clientID: client)) { data, status in
                guard mine == self.attempt else { return }
                guard status == 200, let code = data.flatMap(ThemeService.parseDeviceCode) else { return self.fail("GitHub didn't give a sign-in code (\(status)).", done) }
                self.progress = .code(code)
                self.poll(client: client, code: code, every: code.interval, until: Date().addingTimeInterval(TimeInterval(code.expiresIn)), attempt: mine, done: done)
            }
        }
    }

    private func poll(client: String, code: ThemeService.DeviceCode, every: Int, until: Date, attempt mine: Int, done: @escaping (Bool) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(every)) { [weak self] in
            guard let self, mine == self.attempt else { return }
            guard Date() < until else { return self.fail("The code ran out before it was entered. Try again.", done) }
            ThemeHTTP.send(ThemeService.pollToken(clientID: client, deviceCode: code.deviceCode)) { data, _ in
                guard mine == self.attempt else { return }
                switch ThemeService.parsePoll(data) {
                case .pending(let slow): self.poll(client: client, code: code, every: slow ? every + 5 : every, until: until, attempt: mine, done: done)
                case .failed(let why): self.fail(why, done)
                case .token(let token): self.finish(githubToken: token, attempt: mine, done: done)
                }
            }
        }
    }

    private func finish(githubToken: String, attempt mine: Int, done: @escaping (Bool) -> Void) {
        progress = .finishing
        guard let r = ThemeService.session(githubToken: githubToken) else { return fail("No themes service is set up.", done) }
        ThemeHTTP.send(r) { [weak self] data, status in
            guard let self, mine == self.attempt else { return }
            guard status == 200, let s = data.flatMap(ThemeService.parseSession) else { return self.fail(ThemeService.message(data, status: status), done) }
            self.keep(token: s.token, login: s.login)
            self.progress = .idle
            done(true)
        }
    }

    private func fail(_ why: String, _ done: (Bool) -> Void) {
        progress = .failed(why)
        done(false)
    }

    func cancel() {
        attempt += 1
        progress = .idle
    }

    func signOut() {
        session = nil
        login = nil
        if !Headless.active { Self.keychain(set: nil) }
        onChange?()
    }

    /// The service said the session is no good any more (401): it's forgotten, so the next try signs in again.
    func expired() { signOut() }

    private func keep(token: String, login: String) {
        session = token
        self.login = login
        if !Headless.active { Self.keychain(set: try? JSONSerialization.data(withJSONObject: ["token": token, "login": login])) }
    }

    /// Dev aid (DevTools): how the card looks while waiting for a code to be typed, without asking GitHub.
    func devShowCode(_ code: ThemeService.DeviceCode) {
        attempt += 1
        progress = .code(code)
    }

    // MARK: The Keychain

    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService, kSecAttrAccount as String: "session"]
    }

    private static func keychain() -> Data? {
        var q = query()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    private static func keychain(set data: Data?) {
        SecItemDelete(query() as CFDictionary)
        guard let data else { return }
        var q = query()
        q[kSecValueData as String] = data
        q[kSecAttrLabel as String] = "Solanum themes sign-in"
        SecItemAdd(q as CFDictionary, nil)
    }
}
