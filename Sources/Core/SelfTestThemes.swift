import Foundation

extension CoreSelfTest {
    /// Sharing themes: deflate and zip (Deflate.swift, ZipArchive.swift), theme files and links (ThemePackFile.swift)
    /// and the themes service's requests and answers (ThemeService.swift).
    static func themeSharing(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        func b64(_ s: String) -> [UInt8] { [UInt8](Data(base64Encoded: s) ?? Data()) }

        // Deflate: what zlib made (dynamic codes, and a stored block) reads back, and what it makes reads back.
        let text = [UInt8](String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 3).utf8) + (0...255).map { UInt8($0) }
            + [UInt8](String(repeating: "Solanum themes ", count: 20).utf8)
        let zlibMade = "C8lIVSgszUzOVkgqyi/PU0jLr1DIKs0tKFbIL0stUigBSuckVlUqpOSn6ymE0EwxAyMTMwsrGzsHJxc3Dy8fv4CgkLCIqJi4hKSUtIysnLyCopKyiqqauoamlraOrp6+gaGRsYmpmbmFpZW1ja2dvYOjk7OLq5u7h6eXt4+vn39AYFBwSGhYeERkVHRMbFx8QmJSckpqWnpGZlZ2Tm5efkFhUXFJaVl5RWVVdU1tXX1DY1NzS2tbe0dnV3dPb1//hImTJk+ZOm36jJmzZs+ZO2/+goWLFi9Zumz5ipWrVq9Zu279ho2bNm/Zum37jp27du/Zu2//gYOHDh85euz4iZOnTp85e+78hYuXLl+5eu36jZu3bt+5e+/+g4ePHj95+uz5i5evXr95++79h4+fPn/5+u37j5+/fv/5++9/cH5OYl5pLihUclOLFUa5eLgA"
        check("deflate: reads zlib's dynamic codes", Deflate.inflate(b64(zlibMade), limit: 10_000) == text)
        check("deflate: reads a stored block", Deflate.inflate(b64("AQwA8/9zdG9yZWQgYnl0ZXM="), limit: 100) == [UInt8]("stored bytes".utf8))
        var lcg: UInt32 = 7
        let noise = (0..<3000).map { _ -> UInt8 in lcg = lcg &* 1_103_515_245 &+ 12345; return UInt8(lcg >> 24) }
        let samples: [[UInt8]] = [[], [42], text, noise, [UInt8](repeating: 0, count: 100_000), [UInt8](String(repeating: "abcabcabd", count: 500).utf8)]
        check("deflate: what it packs unpacks the same", samples.allSatisfy { Deflate.inflate(Deflate.compress($0), limit: 200_000) == $0 })
        let zeros = Deflate.compress([UInt8](repeating: 0, count: 100_000))
        check("deflate: packs repeats small, and stops at the limit", zeros.count < 1000 && Deflate.inflate(zeros, limit: 99_999) == nil,
              "\(zeros.count)")
        check("deflate: crc32 and base64url", Deflate.crc32([UInt8]("123456789".utf8)) == 0xCBF4_3926
              && Deflate.base64url([0xFB, 0xFF, 0xFE]) == "-__-" && Deflate.fromBase64url("-__-") == [0xFB, 0xFF, 0xFE]
              && Deflate.fromBase64url("YQ") == [0x61])

        // Zip: Python's zipfile's reads; ours reads back; the strict rules.
        let pyZip = Data(base64Encoded: "UEsDBBQAAAAIACinjV2jhnyRdwAAAOoAAAAKAAAAdGhlbWUuanNvbkXOsQ6CQBCE4Vcxey0FiCLQCULHC0goTjgMIRwEQmV4d2+m0G+bP1PtR6yejKTyHJZTpTsjnrx0O77Xebed21Xg49zcz6v5zwW5WdttkLQW5ZNbVECoM6FCQl0IdSVURKgboWJCJYS6EyojVE6oB6F+36mSpDm+UEsBAhQDFAAAAAgAKKeNXaOGfJF3AAAA6gAAAAoAAAAAAAAAAAAAAIABAAAAAHRoZW1lLmpzb25QSwUGAAAAAAEAAQA4AAAAnwAAAAAA")!
        let pyEntries = try? ZipArchive.read(pyZip, maxEntries: 4, maxTotal: 10_000)
        check("zip: reads one zipfile made", pyEntries?.map(\.name) == ["theme.json"] && String(decoding: pyEntries?.first?.data ?? Data(), as: UTF8.self).contains("Zip Made"))
        let ours = ZipArchive.write([.init(name: "a.txt", data: Data(text), compress: true), .init(name: "b.bin", data: Data(noise))])
        let back = try? ZipArchive.read(ours, maxEntries: 4, maxTotal: 10_000)
        check("zip: what it writes reads back", back?.map(\.name) == ["a.txt", "b.bin"] && back?[0].data == Data(text) && back?[1].data == Data(noise))
        func zipProblem(_ entries: [ZipArchive.Entry], maxEntries: Int = 4, maxTotal: Int = 10_000) -> String? {
            do { _ = try ZipArchive.read(ZipArchive.write(entries), maxEntries: maxEntries, maxTotal: maxTotal); return nil } catch { return (error as? ZipArchive.Problem)?.message ?? "?" }
        }
        let one = ZipArchive.Entry(name: "a", data: Data("x".utf8))
        check("zip: folders, hidden and repeated names, too many or too big are refused",
              zipProblem([.init(name: "../evil", data: Data())]) != nil && zipProblem([.init(name: ".hidden", data: Data())]) != nil
              && zipProblem([.init(name: "dir/x", data: Data())]) != nil && zipProblem([one, .init(name: "A", data: Data())]) != nil
              && zipProblem([one, one, one], maxEntries: 2) != nil && zipProblem([.init(name: "z", data: Data(count: 20_000), compress: true)]) != nil
              && zipProblem([one]) == nil)
        var flipped = [UInt8](ours)
        flipped[40] ^= 0xFF
        check("zip: a damaged one is refused", (try? ZipArchive.read(Data(flipped), maxEntries: 4, maxTotal: 10_000)) == nil
              && (try? ZipArchive.read(Data("not a zip".utf8), maxEntries: 4, maxTotal: 10_000)) == nil)

        // Theme files.
        func png(_ w: Int, _ h: Int) -> Data {
            Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52,
                  UInt8(w >> 24), UInt8(w >> 16 & 0xFF), UInt8(w >> 8 & 0xFF), UInt8(w & 0xFF), UInt8(h >> 24), UInt8(h >> 16 & 0xFF), UInt8(h >> 8 & 0xFF), UInt8(h & 0xFF),
                  8, 6, 0, 0, 0, 0, 0, 0, 0])
        }
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 0, 0, 0xFF, 0xC0, 0, 11, 8, 0x01, 0x2C, 0x02, 0x58, 3, 1, 0x22, 0, 0, 0xFF, 0xD9])
        check("theme file: pictures known by their bytes", ThemePack.picture(png(640, 400))! == ("png", 640, 400)
              && ThemePack.picture(jpeg)! == ("jpg", 600, 300) && ThemePack.picture(Data("GIF89a......".utf8)) == nil
              && ThemePack.picture(png(9000, 10)) == nil && ThemePack.picture(png(0, 10)) == nil)
        let ansi = (0..<16).map { String(format: "\"#%02X%02X%02X\"", $0 * 16, $0 * 8, 255 - $0 * 16) }.joined(separator: ",")
        let themeJSON = ##"{"name":"Hyper Light","background":"#101010","foreground":"#EEEEEE","accent":"#FF00AA","ansi":[\##(ansi)],"##
            + ##""background-image":"hyper-light-background.JPG","background-image-blur":12,"icon":"planet:ash twin","marketplace":"x","extra":"dropped"}"##
        let read: (String) -> Data? = { $0 == "hyper-light-background.JPG" ? png(64, 32) : nil }
        let prepared = try? ThemePack.prepare(Data(themeJSON.utf8), author: "zoe", picture: read)
        check("theme file: packing a theme", prepared?.json["background-image"] as? String == "background.png" && prepared?.json["extra"] == nil
              && prepared?.json["marketplace"] == nil && prepared?.author == "zoe" && prepared?.pictures["background.png"] == png(64, 32),
              "\(String(describing: prepared?.json))")
        if let prepared {
            let file = ThemePack.file(prepared)
            let unpacked = try? ThemePack.read(file)
            check("theme file: reads back what it packed", unpacked?.name == "Hyper Light" && unpacked?.pictures == prepared.pictures
                  && unpacked?.json["format"] == nil && (unpacked?.json["background-image-blur"] as? NSNumber)?.intValue == 12
                  && ThemePack.fileName(prepared) == "Hyper Light.solanumtheme")
            let installed = unpacked.map { ThemePack.installFiles($0, base: "hyper-light", marketplace: "hyper-light") } ?? []
            let ij = installed.last.flatMap { try? JSONSerialization.jsonObject(with: $0.data) as? [String: Any] }
            check("theme file: installing it", installed.map(\.name) == ["hyper-light-background.png", "hyper-light.json"]
                  && ij?["background-image"] as? String == "hyper-light-background.png" && ij?["marketplace"] as? String == "hyper-light"
                  && ij?[ThemeBackdrop.versionKey] as? Int == ThemeBackdrop.version)
            do { _ = try ThemePack.link(prepared); check("theme link: none for a theme with a picture", false) } catch {
                check("theme link: none for a theme with a picture", (error as? ThemePack.Problem)?.message.contains("Share its file") == true)
            }
        }
        // A picture's numbers mean the same on both (ThemeBackdrop): the key that says so is never shared, is tolerated
        // when read, and a Windows theme saved before it is converted once (the user's Hyperlight Drifter: 17 and 50%
        // on Windows looked as 41 and 30% on the Mac).
        let marked = Data((themeJSON.dropLast() + ",\"\(ThemeBackdrop.versionKey)\":2}").utf8)
        let markedPack = try? ThemePack.prepare(marked, author: "zoe", picture: read)
        check("theme picture: the meaning's key isn't shared, and is tolerated", markedPack != nil && markedPack?.json[ThemeBackdrop.versionKey] == nil
              && ThemeMarketplace.package(marked, author: "zoe").flatMap { try? JSONSerialization.jsonObject(with: $0.json) as? [String: Any] }?[ThemeBackdrop.versionKey] == nil
              && ThemePack.problem(["name": "x", "background": "#000000", "foreground": "#FFFFFF", "ansi": Array(repeating: "#000000", count: 16),
                                    ThemeBackdrop.versionKey: 2]) == nil)
        let old: [String: Any] = ["name": "Hyperlight Drifter", "background-image": "hd-background.png", "background-image-blur": 17, "background-image-tint": 0.5]
        let upgraded = ThemeBackdrop.upgradedWindowsJSON(old)
        let drifter = ThemeBackdrop.fromWindows1(ThemeImage(file: "hd.png", blur: 17, tint: 0.5))
        check("theme picture: Windows' old numbers converted once", upgraded?[ThemeBackdrop.versionKey] as? Int == 2
              && abs(drifter.blur - 41) <= 1.5 && abs(drifter.tint - 0.3) <= 0.03
              && (upgraded?["background-image-blur"] as? Double) == drifter.blur && (upgraded?["background-image-tint"] as? Double) == drifter.tint
              && upgraded.flatMap(ThemeBackdrop.upgradedWindowsJSON) == nil && ThemeBackdrop.upgradedWindowsJSON(["name": "no picture"]) == nil
              && ThemeBackdrop.fromWindows1(ThemeImage(file: "x", blur: 0, tint: 0)) == ThemeImage(file: "x", blur: 0, tint: 0)
              && ThemeBackdrop.fromWindows1(ThemeImage(file: "x", blur: 100, tint: 0.95)).blur <= 100
              && ThemeBackdrop.fromWindows1(ThemeImage(file: "x", blur: 100, tint: 0.95)).tint <= 0.95,
              "\(drifter)")
        check("theme picture: its blur's spread", ThemeBackdrop.sigma(blur: 41) == 20.5 && ThemeBackdrop.sigma(blur: 41, scale: 1.5, zoom: 0.75) == 41
              && ThemeBackdrop.marked(["background-image": "a.png"])[ThemeBackdrop.versionKey] as? Int == 2 && ThemeBackdrop.marked(["name": "x"]).count == 1)
        func fileProblem(_ entries: [ZipArchive.Entry]) -> String? {
            do { _ = try ThemePack.read(ZipArchive.write(entries)); return nil } catch { return (error as? ThemePack.Problem)?.message ?? "?" }
        }
        let plainJSON = Data(##"{"name":"Plain","background":"#000","foreground":"#FFFFFF","ansi":[\##(ansi)]}"##.utf8)
        let withPicture = Data(##"{"name":"P","background":"#000","foreground":"#FFFFFF","ansi":[\##(ansi)],"background-image":"background.png"}"##.utf8)
        check("theme file: extra files, false pictures, missing pictures and newer formats are refused",
              fileProblem([.init(name: "theme.json", data: plainJSON), .init(name: "run.sh", data: Data("x".utf8))])?.contains("doesn't use") == true
              && fileProblem([.init(name: "theme.json", data: withPicture), .init(name: "background.png", data: jpeg)])?.contains("isn't the PNG") == true
              && fileProblem([.init(name: "theme.json", data: withPicture)])?.contains("missing") == true
              && fileProblem([.init(name: "theme.json", data: Data(#"{"name":"P","format":2}"#.utf8))]) != nil
              && fileProblem([.init(name: "notes.txt", data: plainJSON)])?.contains("no theme.json") == true
              && fileProblem([.init(name: "theme.json", data: plainJSON)]) == nil)
        let base: [String: Any] = ["name": "N", "background": "#000000", "foreground": "#FFFFFF",
                                   "ansi": (0..<16).map { String(format: "#%02X0000", $0 * 16) }]
        func rules(_ change: [String: Any]) -> String? { ThemePack.problem(base.merging(change) { $1 }) }
        check("theme rules: unknown keys, bad colors, long names, odd icons", rules(["script": "x"]) != nil && rules(["cursor": "red"]) != nil
              && rules(["name": String(repeating: "n", count: 61)]) != nil && rules(["icon": "../../x.png"]) != nil
              && rules(["background-image-tint": 2]) != nil && rules(["description": "a\u{7}b"]) != nil && rules(["ansi": ["#000000"]]) != nil
              && rules(["icon": "planet:Timber Hearth", "chrome": "#11223344", "background-image-blur": 0]) == nil && rules([:]) == nil)

        // Links.
        let plain = try? ThemePack.prepare(plainJSON, author: "", picture: { _ in nil })
        let link = plain.flatMap { try? ThemePack.link($0) }
        let fromLink = link.flatMap { try? ThemePack.read(link: "Try my theme: " + $0 + " !") }
        check("theme link: round trip, short enough to paste", link?.hasPrefix("solanum://theme/") == true && (link?.count ?? 9999) < 400
              && fromLink?.name == "Plain" && fromLink?.json["ansi"] as? [String] == plain?.json["ansi"] as? [String], link ?? "-")
        ThemeService.configured = "https://themes.example.com/"
        let web = link.flatMap(ThemePack.webLink)
        check("theme link: the web form, read back too", web?.hasPrefix("https://themes.example.com/t#") == true
              && web.flatMap { try? ThemePack.read(link: $0) }?.name == "Plain")
        var damaged = link ?? ""
        damaged.removeLast(6)
        check("theme link: damaged or foreign ones are refused", (try? ThemePack.read(link: damaged)) == nil
              && (try? ThemePack.read(link: "https://example.com/page")) == nil && ThemePack.payload(in: "solanum://theme/") == nil)

        // The service.
        let list = ThemeService.list(query: "hyper light", session: "s1")
        check("service: requests", list?.url == "https://themes.example.com/api/themes?q=hyper%20light" && list?.headers["Authorization"] == "Bearer s1"
              && ThemeService.like("a b", on: false, session: "s")?.method == "DELETE" && ThemeService.like("a b", on: false, session: "s")?.url.hasSuffix("/api/themes/a%20b/like") == true
              && ThemeService.upload(Data([1]), session: "s")?.headers["Content-Type"] == "application/vnd.solanum.theme"
              && ThemeService.preview("x") == "https://themes.example.com/api/themes/x/preview")
        let served = ThemeService.parseList(Data(##"{"themes":[{"id":"hyper-light","name":"Hyper Light","author":"zoe","background":"#101010","foreground":"#EEEEEE","ansi":[],"image":"background.png","files":["background.png","run.sh"],"likes":4,"installs":20,"liked":true},{"id":"../x","name":"bad","background":"#0","foreground":"#F"}]}"##.utf8))
        check("service: the list", served.count == 1 && served[0].likes == 4 && served[0].installs == 20 && served[0].liked && served[0].fromService
              && served[0].files == ["hyper-light/theme.json", "hyper-light/background.png"]
              && ThemeMarketplace.previewURL(served[0]) == "https://themes.example.com/api/themes/hyper-light/preview"
              && ThemeMarketplace.installNames(served[0]).map(\.local) == ["hyper-light.json", "hyper-light-background.png"])
        ThemeService.configured = nil
        check("service: off without an address", ThemeService.baseURL == nil || ProcessInfo.processInfo.environment["SOLANUM_THEMES_SERVICE"] != nil)
        let code = ThemeService.parseDeviceCode(Data(#"{"device_code":"d","user_code":"WDJB-MJHT","verification_uri":"https://github.com/login/device","expires_in":899,"interval":5}"#.utf8))
        check("service: GitHub's device flow", code?.userCode == "WDJB-MJHT" && code?.interval == 5
              && ThemeService.parseDeviceCode(Data(#"{"device_code":"d","user_code":"x","verification_uri":"https://evil.example/"}"#.utf8)) == nil
              && ThemeService.parsePoll(Data(#"{"error":"authorization_pending"}"#.utf8)) == .pending(slowDown: false)
              && ThemeService.parsePoll(Data(#"{"error":"slow_down","interval":10}"#.utf8)) == .pending(slowDown: true)
              && ThemeService.parsePoll(Data(#"{"access_token":"gho_x","token_type":"bearer"}"#.utf8)) == .token("gho_x")
              && { if case .failed = ThemeService.parsePoll(Data(#"{"error":"access_denied"}"#.utf8)) { return true }; return false }()
              && String(decoding: ThemeService.pollToken(clientID: "Iv1.abc", deviceCode: "d").body ?? Data(), as: UTF8.self).contains("grant-type%3Adevice_code")
              && ThemeService.message(Data(#"{"error":"Too many uploads today."}"#.utf8), status: 429) == "Too many uploads today.")
    }
}
