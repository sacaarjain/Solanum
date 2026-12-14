import Foundation

// Deflate (RFC 1951) in plain Swift, for theme files (.solanumtheme, a zip) and theme links (a theme's JSON deflated
// into a URL). Foundation's own compression isn't on Windows, and both apps must read and write the same bytes.
// Unpacking is NumpyFile.swift's Inflate, which stops at a limit (so a small file can't unpack into a huge one); what
// it can't tell apart from a damaged stream, the zip's sizes and checksums and the JSON parser catch. Compressing uses
// fixed codes and a simple LZ77 search: enough for JSON, which is all it's given.

enum Deflate {
    private static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
                                   4097, 6145, 8193, 12289, 16385, 24577]
    private static let distExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]

    /// Raw deflate data unpacked (NumpyFile.swift's Inflate); nil if it's damaged, or comes to `limit` bytes or more
    /// (so a caller that knows the size passes one more than it).
    static func inflate(_ input: [UInt8], limit: Int) -> [UInt8]? {
        let out = Inflate.inflate(input[...], limit: limit)
        return out.count < limit ? out : nil
    }

    // MARK: Compressing

    private struct BitWriter {
        var out: [UInt8] = []
        var buf: UInt32 = 0
        var count = 0

        mutating func put(_ value: Int, _ n: Int) {
            buf |= UInt32(value) << UInt32(count)
            count += n
            while count >= 8 {
                out.append(UInt8(buf & 0xFF))
                buf >>= 8
                count -= 8
            }
        }

        /// A Huffman code, which goes most significant bit first.
        mutating func code(_ value: Int, _ n: Int) {
            var r = 0
            for i in 0..<n where value & (1 << i) != 0 { r |= 1 << (n - 1 - i) }
            put(r, n)
        }

        mutating func flush() {
            if count > 0 { out.append(UInt8(buf & 0xFF)) }
            buf = 0
            count = 0
        }
    }

    private static func literal(_ w: inout BitWriter, _ v: Int) {
        switch v {
        case 0..<144: w.code(0x30 + v, 8)
        case 144..<256: w.code(0x190 + v - 144, 9)
        case 256..<280: w.code(v - 256, 7)
        default: w.code(0xC0 + v - 280, 8)
        }
    }

    /// `input` as raw deflate data, in one block with the fixed codes.
    static func compress(_ input: [UInt8]) -> [UInt8] {
        var w = BitWriter()
        w.put(1, 1)
        w.put(1, 2)
        let n = input.count
        let hashSize = 1 << 14
        var head = [Int](repeating: -1, count: hashSize)
        var prev = [Int](repeating: -1, count: n)
        func hash(_ i: Int) -> Int { (Int(input[i]) << 10 ^ Int(input[i + 1]) << 5 ^ Int(input[i + 2])) & (hashSize - 1) }
        func insert(_ i: Int) {
            guard i + 2 < n else { return }
            let h = hash(i)
            prev[i] = head[h]
            head[h] = i
        }
        var i = 0
        while i < n {
            var bestLen = 0, bestDist = 0
            if i + 2 < n {
                var cand = head[hash(i)], tries = 0
                while cand >= 0, i - cand <= 32768, tries < 64 {
                    var l = 0
                    while l < 258, i + l < n, input[cand + l] == input[i + l] { l += 1 }
                    if l > bestLen { bestLen = l; bestDist = i - cand }
                    if l == 258 { break }
                    cand = prev[cand]
                    tries += 1
                }
            }
            if bestLen >= 3 {
                var li = 28
                while lengthBase[li] > bestLen { li -= 1 }
                literal(&w, 257 + li)
                w.put(bestLen - lengthBase[li], lengthExtra[li])
                var di = 29
                while distBase[di] > bestDist { di -= 1 }
                w.code(di, 5)
                w.put(bestDist - distBase[di], distExtra[di])
                for k in i..<i + bestLen { insert(k) }
                i += bestLen
            } else {
                literal(&w, Int(input[i]))
                insert(i)
                i += 1
            }
        }
        literal(&w, 256)
        w.flush()
        return w.out
    }

    // MARK: Checksums and text

    private static let crcTable: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }

    /// Base64 that a URL carries as it is: - and _ for + and /, and no padding.
    static func base64url(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func fromBase64url(_ s: String) -> [UInt8]? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t).map { [UInt8]($0) }
    }
}
