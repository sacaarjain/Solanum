import Foundation

// The Web Pages extension's sites: what the user saved (a name and an address each), kept as JSON in the config
// folder's extensions/web-pages/sites.json, and the rules both apps hold every page to. An address must start with
// http:// or https://; plain http is only for addresses on the user's own network (`allowsInsecure`); and an https
// certificate the system doesn't trust is only accepted when the user has trusted that exact certificate (its
// SHA-256) for that site's host and port (`WebSite.trusts`). Foundation only, so the Mac and Windows share it.

/// A saved site.
struct WebSite: Codable, Equatable {
    /// Stays the same through renames.
    var id: String
    var name: String
    /// The address it opens at, as `WebSites.validate` gave it back.
    var url: String
    /// Certificates the user trusted, by "host:port" (`WebSites.origin`), each the SHA-256 of the server's own
    /// certificate as 64 lowercase hex digits.
    var pins: [String: String]
    /// Saved as an extension shortcut: its own icon beside the installed extensions' (the Mac's edge strip), opening the
    /// page straight on it. Sites saved before there were shortcuts read as not pinned.
    var pinned: Bool

    init(id: String = UUID().uuidString, name: String, url: String, pins: [String: String] = [:], pinned: Bool = false) {
        self.id = id
        self.name = name
        self.url = url
        self.pins = pins
        self.pinned = pinned
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        name = try c.decode(String.self, forKey: .name)
        url = try c.decode(String.self, forKey: .url)
        pins = (try? c.decode([String: String].self, forKey: .pins)) ?? [:]
        pinned = (try? c.decode(Bool.self, forKey: .pinned)) ?? false
    }

    var address: URL? { URL(string: url) }

    /// Whether the certificate with this SHA-256 is the one the user trusted for this host and port.
    func trusts(_ fingerprint: String, host: String, port: Int) -> Bool {
        guard let pinned = pins[WebSites.origin(host: host, port: port)] else { return false }
        return pinned == WebSites.normalizedFingerprint(fingerprint)
    }

    /// Trusts this certificate for this host and port only, replacing one trusted there before.
    mutating func trust(_ fingerprint: String, host: String, port: Int) {
        pins[WebSites.origin(host: host, port: port)] = WebSites.normalizedFingerprint(fingerprint)
    }
}

/// Why a name or an address can't be saved, in words for the user.
struct WebSiteProblem: Error, Equatable, CustomStringConvertible {
    let message: String
    var description: String { message }
}

enum WebSites {
    // MARK: The file

    /// `<config folder>/extensions/web-pages/sites.json`.
    static func file(in configDir: URL) -> URL {
        configDir.appendingPathComponent("extensions").appendingPathComponent("web-pages").appendingPathComponent("sites.json")
    }

    private struct Saved: Codable { var sites: [WebSite] }

    /// The saved sites, in the user's order; none when the file is missing or unreadable.
    static func load(from file: URL) -> [WebSite] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return decode(data)
    }

    static func decode(_ data: Data) -> [WebSite] {
        (try? JSONDecoder().decode(Saved.self, from: data))?.sites ?? []
    }

    static func encode(_ sites: [WebSite]) -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? e.encode(Saved(sites: sites))) ?? Data()
    }

    /// Writes them whole, making the folder if need be.
    static func save(_ sites: [WebSite], to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encode(sites).write(to: file, options: .atomic)
    }

    // MARK: Checking what the user typed

    /// A name for a new site (`except` nil) or a renamed one: not empty and not another site's.
    static func checkName(_ name: String, among sites: [WebSite], except id: String? = nil) -> Result<String, WebSiteProblem> {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { return .failure(WebSiteProblem(message: "Give the site a name.")) }
        if sites.contains(where: { $0.id != id && $0.name.lowercased() == n.lowercased() }) {
            return .failure(WebSiteProblem(message: "There's already a site named “\(n)”."))
        }
        return .success(n)
    }

    /// An address the page may open: http:// or https:// with a host, trimmed; plain http only to a local address.
    static func validate(_ text: String) -> Result<URL, WebSiteProblem> {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return .failure(WebSiteProblem(message: "Enter the site's address, starting with http:// or https://.")) }
        let lower = t.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
            if lower.contains("://") { return .failure(WebSiteProblem(message: "Only http:// and https:// addresses can be opened.")) }
            return .failure(WebSiteProblem(message: "Start the address with http:// or https:// (for example http://\(t))."))
        }
        guard let url = URL(string: t), let host = host(of: url), !host.isEmpty, !t.contains(" ") else {
            return .failure(WebSiteProblem(message: "That isn't an address that can be opened."))
        }
        if url.scheme?.lowercased() == "http" && !allowsInsecure(url) {
            return .failure(WebSiteProblem(message: "Plain http:// is only for addresses on your own network (like 192.168.x.x or name.local). Use https:// for \(host)."))
        }
        return .success(url)
    }

    // MARK: Plain http

    /// Whether this address may be loaded without encryption: http (or ws) to this computer or the local network
    /// (localhost, 127/8, 10/8, 172.16/12, 192.168/16, 169.254/16, a .local name, IPv6 ::1, fc00::/7, fe80::/10).
    static func allowsInsecure(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "ws", let host = host(of: url) else { return false }
        return isLocal(host: host)
    }

    /// The host as a plain name or address: lowercased, without an IPv6 address's brackets or zone, or a trailing dot.
    static func host(of url: URL) -> String? {
        guard var h = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host ?? url.host else { return nil }
        h = h.removingPercentEncoding ?? h
        if h.hasPrefix("[") && h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if let zone = h.firstIndex(of: "%") { h = String(h[..<zone]) }
        if h.hasSuffix(".") { h = String(h.dropLast()) }
        return h.lowercased()
    }

    /// The port the address connects to: its own, else 80 for http and 443 for https.
    static func port(of url: URL) -> Int {
        if let p = url.port { return p }
        switch url.scheme?.lowercased() {
        case "https", "wss": return 443
        default: return 80
        }
    }

    static func isLocal(host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".local") { return true }
        if let v4 = ipv4(h) { return isLocal(v4) }
        if h.contains(":") {
            guard let words = ipv6(h) else { return false }
            if words == [0, 0, 0, 0, 0, 0, 0, 1] { return true }
            if words[0] & 0xfe00 == 0xfc00 || words[0] & 0xffc0 == 0xfe80 { return true }
            // An IPv4 address written as IPv6 (::ffff:a.b.c.d).
            if words[0..<5].allSatisfy({ $0 == 0 }) && words[5] == 0xffff {
                return isLocal([UInt8(words[6] >> 8), UInt8(words[6] & 0xff), UInt8(words[7] >> 8), UInt8(words[7] & 0xff)])
            }
        }
        return false
    }

    private static func isLocal(_ a: [UInt8]) -> Bool {
        a[0] == 127 || a[0] == 10 || (a[0] == 172 && (16...31).contains(a[1])) || (a[0] == 192 && a[1] == 168) || (a[0] == 169 && a[1] == 254)
    }

    /// Four decimal numbers 0–255; anything else (names, shorthand like 127.1) isn't one.
    static func ipv4(_ s: String) -> [UInt8]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [UInt8] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 3, p.allSatisfy({ $0.isASCII && $0.isNumber }), let v = Int(p), v <= 255 else { return nil }
            out.append(UInt8(v))
        }
        return out
    }

    /// The eight 16-bit words of an IPv6 address (with :: and a trailing IPv4 part), or nil.
    static func ipv6(_ s: String) -> [UInt16]? {
        func words(_ part: Substring) -> [UInt16]? {
            if part.isEmpty { return [] }
            var out: [UInt16] = []
            let groups = part.split(separator: ":", omittingEmptySubsequences: false)
            for (i, g) in groups.enumerated() {
                if i == groups.count - 1, g.contains("."), let v4 = ipv4(String(g)) {
                    out.append(UInt16(v4[0]) << 8 | UInt16(v4[1]))
                    out.append(UInt16(v4[2]) << 8 | UInt16(v4[3]))
                    continue
                }
                guard !g.isEmpty, g.count <= 4, let v = UInt16(g, radix: 16) else { return nil }
                out.append(v)
            }
            return out
        }
        let halves = s.components(separatedBy: "::")
        if halves.count == 1 {
            guard let w = words(Substring(s)), w.count == 8 else { return nil }
            return w
        }
        guard halves.count == 2, let a = words(Substring(halves[0])), let b = words(Substring(halves[1])), a.count + b.count < 8 else { return nil }
        return a + Array(repeating: 0, count: 8 - a.count - b.count) + b
    }

    // MARK: Certificates

    /// How a pin is keyed: "host:port", an IPv6 host in brackets.
    static func origin(host: String, port: Int) -> String {
        let h = host.lowercased()
        return (h.contains(":") ? "[\(h)]" : h) + ":\(port)"
    }

    /// 64 lowercase hex digits, from any case, with or without colons or spaces.
    static func normalizedFingerprint(_ s: String) -> String {
        String(s.lowercased().filter { $0.isHexDigit })
    }

    /// "AB:CD:…", as the trust page shows it.
    static func displayFingerprint(_ s: String) -> String {
        let hex = Array(normalizedFingerprint(s).uppercased())
        return stride(from: 0, to: hex.count, by: 2).map { String(hex[$0..<min($0 + 2, hex.count)]) }.joined(separator: ":")
    }

    /// The SHA-256 of a certificate's DER bytes (or anything), as 64 lowercase hex digits.
    static func fingerprint(_ der: [UInt8]) -> String {
        SHA256Hash.hash(der).map { byte in
            let s = String(byte, radix: 16)
            return s.count == 1 ? "0" + s : s
        }.joined()
    }

    // MARK: Downloads

    /// A file name for a download that's safe to save (no folders, nothing hidden) and not yet taken: "report.pdf",
    /// then "report (2).pdf", and so on.
    static func downloadName(_ suggested: String, exists: (String) -> Bool) -> String {
        var base = suggested.components(separatedBy: CharacterSet(charactersIn: "/\\:")).last ?? ""
        base = base.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        base = String(base.unicodeScalars.filter { $0.value >= 0x20 && !"<>\"|?*".unicodeScalars.contains($0) })
        if base.isEmpty { base = "Download" }
        if !exists(base) { return base }
        let dot = base.lastIndex(of: ".")
        let ext = dot.map { String(base[base.index(after: $0)...]) } ?? ""
        let stem = dot.map { String(base[..<$0]) } ?? base
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            if !exists(candidate) { return candidate }
            n += 1
        }
    }
}

/// SHA-256 (FIPS 180-4), in Swift so both apps compute fingerprints the same way without a platform library.
enum SHA256Hash {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    static func hash(_ data: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var msg = data
        let bits = UInt64(data.count) * 8
        msg.append(0x80)
        while msg.count % 64 != 56 { msg.append(0) }
        for i in (0..<8).reversed() { msg.append(UInt8(truncatingIfNeeded: bits >> (UInt64(i) * 8))) }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        var w = [UInt32](repeating: 0, count: 64)
        for chunk in stride(from: 0, to: msg.count, by: 64) {
            for i in 0..<16 {
                let j = chunk + i * 4
                w[i] = UInt32(msg[j]) << 24 | UInt32(msg[j + 1]) << 16 | UInt32(msg[j + 2]) << 8 | UInt32(msg[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
        return h.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - UInt32($0) * 8)) } }
    }
}
