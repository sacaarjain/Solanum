import Foundation

// The themes service (server/themes, a Cloudflare Worker): the marketplace's list, its theme files, likes, installs,
// reports and uploads, which wait for review before anyone sees them. People sign in with GitHub's device flow (a code
// typed on github.com, no client secret in the app); the service checks the GitHub token once and hands back its own
// session, which the app keeps (the Mac's Keychain, Windows' Credential Manager). Here are the requests and what
// comes back; each app sends them its own way. Until a service is set up (no address below, in the settings or in
// SOLANUM_THEMES_SERVICE), the marketplace reads the GitHub repository as before (ThemeMarketplace).

enum ThemeService {
    /// The service's address once it's deployed (e.g. "https://themes.solanum.app"); empty leaves it off.
    static let defaultURL = ""
    /// The settings' "themes-service", which each app sets as it reads them.
    static var configured: String?

    static var baseURL: String? {
        let raw = ProcessInfo.processInfo.environment["SOLANUM_THEMES_SERVICE"] ?? configured ?? defaultURL
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s.hasPrefix("https://") || s.hasPrefix("http://") ? s : nil
    }
    static var enabled: Bool { baseURL != nil }

    struct Request: Equatable {
        let method: String
        let url: String
        var headers: [String: String] = [:]
        var body: Data?
    }

    private static func api(_ method: String, _ path: String, session: String? = nil, json: [String: Any]? = nil) -> Request? {
        guard let base = baseURL else { return nil }
        var r = Request(method: method, url: base + path, headers: ["Accept": "application/json"])
        if let session { r.headers["Authorization"] = "Bearer " + session }
        if let json {
            r.headers["Content-Type"] = "application/json"
            r.body = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        }
        return r
    }

    private static func pathPart(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? s
    }

    /// The approved themes, most liked first (or those matching `query`); with a session, which of them you liked.
    static func list(query: String = "", session: String? = nil) -> Request? {
        let q = query.trimmingCharacters(in: .whitespaces)
        return api("GET", "/api/themes" + (q.isEmpty ? "" : "?q=" + pathPart(q)), session: session)
    }
    /// Its theme file; the service counts an install (once a day for each address).
    static func download(_ id: String) -> Request? { api("GET", "/api/themes/\(pathPart(id))/file") }
    static func preview(_ id: String) -> String? { baseURL.map { $0 + "/api/themes/\(pathPart(id))/preview" } }
    static func like(_ id: String, on: Bool, session: String) -> Request? { api(on ? "POST" : "DELETE", "/api/themes/\(pathPart(id))/like", session: session) }
    static func report(_ id: String, reason: String, session: String?) -> Request? {
        api("POST", "/api/themes/\(pathPart(id))/report", session: session, json: ["reason": String(reason.prefix(500))])
    }
    /// A theme file sent for review.
    static func upload(_ file: Data, session: String) -> Request? {
        guard var r = api("POST", "/api/themes", session: session) else { return nil }
        r.headers["Content-Type"] = "application/vnd.solanum.theme"
        r.body = file
        return r
    }
    /// The GitHub client id the service signs in with (public; GitHub's device flow needs no secret).
    static func info() -> Request? { api("GET", "/api/config") }
    /// A GitHub token traded for the service's own session (the token isn't kept).
    static func session(githubToken: String) -> Request? { api("POST", "/api/session", json: ["github_token": githubToken]) }

    // MARK: What comes back

    private static func object(_ data: Data?) -> [String: Any]? { data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }

    /// The list as marketplace entries: each one's files named as installing its theme file writes them.
    static func parseList(_ data: Data) -> [ThemeMarketplace.Entry] {
        guard let list = object(data)?["themes"] as? [[String: Any]] else { return [] }
        return list.compactMap { t in
            guard let id = t["id"] as? String, !id.isEmpty, !id.contains("/"), let name = t["name"] as? String,
                  let bg = t["background"] as? String, let fg = t["foreground"] as? String else { return nil }
            let pictures = (t["files"] as? [String] ?? []).filter { ThemePack.isPictureName($0, "background") || ThemePack.isPictureName($0, "icon") }
            var e = ThemeMarketplace.Entry(id: id, name: name, author: t["author"] as? String ?? "", description: t["description"] as? String ?? "",
                                           dark: t["dark"] as? Bool ?? true, background: bg, background2: t["background2"] as? String, foreground: fg,
                                           accent: t["accent"] as? String, ansi: t["ansi"] as? [String] ?? [], image: t["image"] as? String,
                                           files: [id + "/theme.json"] + pictures.map { id + "/" + $0 })
            e.likes = t["likes"] as? Int ?? 0
            e.installs = t["installs"] as? Int ?? 0
            e.liked = t["liked"] as? Bool ?? false
            e.fromService = true
            return e
        }
    }

    static func parseClientID(_ data: Data) -> String? { (object(data)?["github_client_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } }

    static func parseSession(_ data: Data) -> (token: String, login: String)? {
        guard let j = object(data), let t = j["token"] as? String, !t.isEmpty else { return nil }
        return (t, j["login"] as? String ?? "")
    }

    /// What went wrong, in the service's words when it gave some.
    static func message(_ data: Data?, status: Int) -> String {
        if let m = object(data)?["error"] as? String, !m.isEmpty { return String(m.prefix(300)) }
        switch status {
        case 0: return "The themes service couldn't be reached."
        case 401: return "Your sign-in has run out. Sign in again."
        case 429: return "That's too many for now. Try again later."
        default: return "The themes service said no (\(status))."
        }
    }

    // MARK: Signing in with GitHub (the device flow)

    static func deviceCode(clientID: String) -> Request {
        Request(method: "POST", url: "https://github.com/login/device/code", headers: ["Accept": "application/json", "Content-Type": "application/x-www-form-urlencoded"],
                body: Data("client_id=\(pathPart(clientID))&scope=".utf8))
    }

    struct DeviceCode: Equatable {
        let userCode: String
        let verificationURL: String
        let deviceCode: String
        let interval: Int
        let expiresIn: Int
    }

    static func parseDeviceCode(_ data: Data) -> DeviceCode? {
        guard let j = object(data), let user = j["user_code"] as? String, let device = j["device_code"] as? String,
              let url = j["verification_uri"] as? String, url.hasPrefix("https://github.com/") else { return nil }
        return DeviceCode(userCode: user, verificationURL: url, deviceCode: device, interval: max(5, j["interval"] as? Int ?? 5),
                          expiresIn: j["expires_in"] as? Int ?? 900)
    }

    static func pollToken(clientID: String, deviceCode: String) -> Request {
        Request(method: "POST", url: "https://github.com/login/oauth/access_token",
                headers: ["Accept": "application/json", "Content-Type": "application/x-www-form-urlencoded"],
                body: Data("client_id=\(pathPart(clientID))&device_code=\(pathPart(deviceCode))&grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code".utf8))
    }

    enum Poll: Equatable {
        case token(String)
        /// Not yet; ask again after the interval (longer, when GitHub says so).
        case pending(slowDown: Bool)
        case failed(String)
    }

    static func parsePoll(_ data: Data?) -> Poll {
        guard let j = object(data) else { return .pending(slowDown: false) }
        if let t = j["access_token"] as? String, !t.isEmpty { return .token(t) }
        switch j["error"] as? String ?? "" {
        case "authorization_pending": return .pending(slowDown: false)
        case "slow_down": return .pending(slowDown: true)
        case "expired_token": return .failed("The code ran out before it was entered. Try again.")
        case "access_denied": return .failed("Signing in was cancelled on GitHub.")
        case "device_flow_disabled": return .failed("The themes service's GitHub app doesn't allow signing in this way yet.")
        case let e: return .failed("GitHub said no (\(e.isEmpty ? "no answer" : e)).")
        }
    }
}
