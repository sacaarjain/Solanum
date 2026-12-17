import Foundation

// Pictures in the chat's box (Windows' ChatPictures.swift shows and sends them), as the Mac's: each one has an
// "[Image #N]" where it goes in the text, and the message is sent a piece at a time, each picture's path pasted on its
// own there, which Claude Code turns into a picture of its own ("[Image #N]" in its box), as it does a file dropped on
// it. And a picture copied in Windows (the clipboard's device-independent bitmap) read into pixels, to save as a file
// Claude Code can read. Foundation only: Windows reads it too.

enum ChatPictures {
    /// A message's pieces, in order: text, or a picture's file.
    enum Part: Equatable {
        case text(String)
        case image(String)
    }

    static func token(_ n: Int) -> String { "[Image #\(n)]" }

    /// The numbers of the "[Image #N]" in a message, in order: Claude Code's own numbers for its pictures, so each
    /// picture drawn under the message can be tagged with the one in its text.
    static func numbers(in text: String) -> [Int] {
        var out: [Int] = []
        var rest = text[...]
        while let r = rest.range(of: "[Image #") {
            let digits = rest[r.upperBound...].prefix { $0.isASCII && $0.isNumber }
            let end = digits.endIndex
            if !digits.isEmpty, end < rest.endIndex, rest[end] == "]", let n = Int(digits) { out.append(n) }
            rest = rest[r.upperBound...]
        }
        return out
    }

    /// The next picture's number: one more than any in the box.
    static func nextNumber(_ pictures: [(path: String, n: Int)]) -> Int { (pictures.map(\.n).max() ?? 0) + 1 }

    /// Messages to go in one box, the numbers of their pictures made to differ: an earlier one's stay.
    static func numbered(_ parts: [(text: String, pictures: [(path: String, n: Int)])]) -> [(text: String, pictures: [(path: String, n: Int)])] {
        var used = Set<Int>(), last = parts.flatMap { numbers(in: $0.text) + $0.pictures.map(\.n) }.max() ?? 0
        return parts.map { part in
            var text = part.text
            let pictures = part.pictures.map { p -> (path: String, n: Int) in
                guard used.contains(p.n) else { return p }
                last += 1
                text = text.replacingOccurrences(of: token(p.n), with: token(last))
                return (p.path, last)
            }
            used.formUnion(numbers(in: text) + pictures.map(\.n))
            return (text, pictures)
        }
    }

    /// The text with its pictures as pieces to paste: each picture where its "[Image #N]" is (those without one first),
    /// the text between them. Empty text pieces are left out.
    static func pieces(_ text: String, pictures: [(path: String, n: Int)]) -> [Part] {
        var parts: [Part] = []
        var placed: [(range: Range<String.Index>, path: String)] = []
        for p in pictures {
            if let r = text.range(of: token(p.n)) { placed.append((r, p.path)) } else { parts.append(.image(p.path)) }
        }
        var at = text.startIndex
        for (r, p) in placed.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            if at < r.lowerBound { parts.append(.text(String(text[at..<r.lowerBound]))) }
            parts.append(.image(p))
            at = r.upperBound
        }
        if at < text.endIndex { parts.append(.text(String(text[at...]))) }
        return parts.filter { if case .text(let t) = $0 { return !t.isEmpty } else { return true } }
    }

    /// The pictures whose "[Image #N]" is still in the text (one taken out of the text goes from the message too).
    static func kept(_ pictures: [(path: String, n: Int)], in text: String) -> [(path: String, n: Int)] {
        pictures.filter { text.contains(token($0.n)) }
    }

    /// How a path is pasted for Claude Code to take it as a file: as it is, or in quotes when it has spaces.
    static func pastedPath(_ path: String) -> String { path.contains(" ") ? "\"\(path)\"" : path }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp"]

    static func isImage(_ path: String) -> Bool {
        imageExtensions.contains((path.split(separator: ".").last.map(String.init) ?? "").lowercased())
    }

    /// A device-independent bitmap (Windows' CF_DIB or CF_DIBV5: a BITMAPINFOHEADER or larger, then the pixels, bottom
    /// row first unless its height is negative) as premultiplied RGBA, top row first. 24 and 32 bits a pixel; a 32-bit
    /// one whose alpha is all 0 is taken as opaque. Nil for anything else.
    static func rgba(fromDIB d: Data) -> (pixels: [UInt8], width: Int, height: Int)? {
        let b = [UInt8](d)
        func u32(_ o: Int) -> UInt32 { o + 4 <= b.count ? UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 : 0 }
        func u16(_ o: Int) -> Int { o + 2 <= b.count ? Int(b[o]) | Int(b[o + 1]) << 8 : 0 }
        let header = Int(u32(0))
        guard header >= 40, b.count > header else { return nil }
        let width = Int(Int32(bitPattern: u32(4))), rawHeight = Int(Int32(bitPattern: u32(8)))
        let bits = u16(14), compression = u32(16)
        let height = abs(rawHeight), topDown = rawHeight < 0
        guard width > 0, height > 0, width * height < 64_000_000, bits == 24 || bits == 32, compression == 0 || compression == 3 else { return nil }
        // With BI_BITFIELDS and a plain 40-byte header, its three masks come after it.
        let start = header + (compression == 3 && header == 40 ? 12 : 0)
        let stride = (width * bits / 8 + 3) / 4 * 4
        guard b.count >= start + stride * height else { return nil }
        let bpp = bits / 8
        var alphaSeen = false
        if bits == 32 {
            outer: for y in 0..<height {
                let row = start + y * stride
                for x in 0..<width where b[row + x * 4 + 3] != 0 { alphaSeen = true; break outer }
            }
        }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let row = start + (topDown ? y : height - 1 - y) * stride
            for x in 0..<width {
                let i = row + x * bpp, o = (y * width + x) * 4
                let a = bits == 32 && alphaSeen ? Int(b[i + 3]) : 255
                // BGR(A) in, RGBA premultiplied out (a 32-bit one with real alpha is premultiplied already, as Windows
                // keeps them).
                let pre = bits == 32 && alphaSeen
                out[o] = pre ? b[i + 2] : UInt8(Int(b[i + 2]) * a / 255)
                out[o + 1] = pre ? b[i + 1] : UInt8(Int(b[i + 1]) * a / 255)
                out[o + 2] = pre ? b[i] : UInt8(Int(b[i]) * a / 255)
                out[o + 3] = UInt8(a)
            }
        }
        return (out, width, height)
    }

    /// Core checks (CoreSelfTest runs them).
    static func selfTest(_ report: (String, Bool, String) -> Void) {
        let pics = [(path: "C:\\a.png", n: 1), (path: "C:\\b c.png", n: 2), (path: "C:\\loose.png", n: 3)]
        let parts = pieces("look [Image #1] and [Image #2]", pictures: pics)
        report("chat view: a message's pictures where their tokens are", parts == [.image("C:\\loose.png"), .text("look "), .image("C:\\a.png"), .text(" and "), .image("C:\\b c.png")], "\(parts)")
        report("chat view: a picture whose token's gone goes too", kept(pics, in: "only [Image #2] here").map(\.n) == [2] && nextNumber(pics) == 4, "")
        report("chat view: the pictures' numbers in a message, in order", numbers(in: "[Image #64] and [Image #65], not [Image #x] or [Image #7") == [64, 65]
               && numbers(in: "none") == [], "\(numbers(in: "[Image #64] and [Image #65]"))")
        let two = numbered([("see [Image #1]", [(path: "a", n: 1)]), ("and [Image #1] [Image #2]", [(path: "b", n: 1), (path: "c", n: 2)])])
        report("chat view: two messages in one box, their pictures' numbers apart", two.map(\.text) == ["see [Image #1]", "and [Image #3] [Image #2]"]
               && two[1].pictures.map(\.n) == [3, 2] && two[1].pictures.map(\.path) == ["b", "c"], "\(two)")
        report("chat view: a path with spaces pasted in quotes", pastedPath("C:\\b c.png") == "\"C:\\b c.png\"" && pastedPath("C:\\a.png") == "C:\\a.png"
               && isImage("x.JPG") && !isImage("x.swift"), "")
        // A 2x2 24-bit bitmap, bottom row first: blue, green / red, white.
        var dib = Data()
        func le32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { dib.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { dib.append(contentsOf: $0) } }
        le32(40); le32(2); le32(2); le16(1); le16(24); le32(0); le32(0); le32(0); le32(0); le32(0); le32(0)
        dib.append(contentsOf: [255, 0, 0, 0, 255, 0, 0, 0])      // bottom row: blue, green, padding
        dib.append(contentsOf: [0, 0, 255, 255, 255, 255, 0, 0])  // top row: red, white, padding
        let rgba = rgba(fromDIB: dib)
        report("chat view: a copied picture's pixels, top row first", rgba?.width == 2 && rgba?.height == 2
               && Array(rgba?.pixels.prefix(8) ?? []) == [255, 0, 0, 255, 255, 255, 255, 255] && Array(rgba?.pixels.suffix(8) ?? []) == [0, 0, 255, 255, 0, 255, 0, 255],
               "\(rgba.map { Array($0.pixels) } ?? [])")
    }
}
