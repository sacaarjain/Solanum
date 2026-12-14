import Foundation

// Deflate (RFC 1951) in plain Swift, for theme files (.solanumtheme, a zip) and theme links (a theme's JSON deflated
// into a URL). Foundation's own compression isn't on Windows, and both apps must read and write the same bytes.
// Inflating is complete (stored, fixed and dynamic blocks) and stops at a limit, so a small file can't unpack into a
// huge one. Compressing uses fixed codes and a simple LZ77 search: enough for JSON, which is all it's given.

enum Deflate {
    // MARK: Inflating

    private struct Bits {
        let data: [UInt8]
        var pos = 0
        var buf: UInt32 = 0
        var count = 0

        init(_ data: [UInt8]) { self.data = data }

        mutating func take(_ n: Int) -> Int? {
            var v = buf
            while count < n {
                guard pos < data.count else { return nil }
                v |= UInt32(data[pos]) << UInt32(count)
                pos += 1
                count += 8
            }
            buf = n == 32 ? 0 : v >> UInt32(n)
            count -= n
            return Int(v & (n == 32 ? 0xFFFF_FFFF : (UInt32(1) << UInt32(n)) - 1))
        }
    }

    /// A canonical Huffman code: how many codes of each length, and the symbols in code order.
    private struct Huffman {
        var counts = [Int](repeating: 0, count: 16)
        var symbols: [Int]

        init?(_ lengths: ArraySlice<Int>) {
            for l in lengths { counts[l] += 1 }
            var left = 1
            for len in 1...15 {
                left = (left << 1) - counts[len]
                if left < 0 { return nil }
            }
            var offsets = [Int](repeating: 0, count: 16)
            for len in 1..<15 { offsets[len + 1] = offsets[len] + counts[len] }
            symbols = [Int](repeating: 0, count: lengths.count)
            for (i, l) in lengths.enumerated() where l != 0 {
                symbols[offsets[l]] = i
                offsets[l] += 1
            }
        }

        func decode(_ s: inout Bits) -> Int? {
            var code = 0, first = 0, index = 0
            for len in 1...15 {
                guard let b = s.take(1) else { return nil }
                code |= b
                let n = counts[len]
                if code - n < first { return symbols[index + code - first] }
                index += n
                first = (first + n) << 1
                code <<= 1
            }
            return nil
        }
    }

    private static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
                                   4097, 6145, 8193, 12289, 16385, 24577]
    private static let distExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
    private static let fixedLengths: Huffman = {
        var l = [Int](repeating: 8, count: 288)
        for i in 144..<256 { l[i] = 9 }
        for i in 256..<280 { l[i] = 7 }
        return Huffman(l[...])!
    }()
    private static let fixedDistances = Huffman([Int](repeating: 5, count: 30)[...])!

    /// Raw deflate data unpacked; nil if it's damaged or would come to more than `limit` bytes.
    static func inflate(_ input: [UInt8], limit: Int) -> [UInt8]? {
        var s = Bits(input)
        var out: [UInt8] = []
        var last = 0
        repeat {
            guard let final = s.take(1), let type = s.take(2) else { return nil }
            last = final
            switch type {
            case 0:
                // Stored: from the next whole byte, its length, the length's complement, then the bytes.
                s.buf = 0
                s.count = 0
                guard s.pos + 4 <= input.count else { return nil }
                let len = Int(input[s.pos]) | Int(input[s.pos + 1]) << 8
                let nlen = Int(input[s.pos + 2]) | Int(input[s.pos + 3]) << 8
                s.pos += 4
                guard len == ~nlen & 0xFFFF, s.pos + len <= input.count, out.count + len <= limit else { return nil }
                out += input[s.pos..<s.pos + len]
                s.pos += len
            case 1:
                guard codes(&s, &out, fixedLengths, fixedDistances, limit: limit) else { return nil }
            case 2:
                guard let (lens, dists) = dynamicCodes(&s), codes(&s, &out, lens, dists, limit: limit) else { return nil }
            default:
                return nil
            }
        } while last == 0
        return out
    }

    private static func codes(_ s: inout Bits, _ out: inout [UInt8], _ lens: Huffman, _ dists: Huffman, limit: Int) -> Bool {
        while true {
            guard var sym = lens.decode(&s) else { return false }
            if sym < 256 {
                guard out.count < limit else { return false }
                out.append(UInt8(sym))
            } else if sym == 256 {
                return true
            } else {
                sym -= 257
                guard sym < 29, let le = s.take(lengthExtra[sym]), let d = dists.decode(&s), d < 30, let de = s.take(distExtra[d]) else { return false }
                let len = lengthBase[sym] + le, dist = distBase[d] + de
                guard dist <= out.count, out.count + len <= limit else { return false }
                let from = out.count - dist
                for i in 0..<len { out.append(out[from + i]) }
            }
        }
    }

    private static func dynamicCodes(_ s: inout Bits) -> (Huffman, Huffman)? {
        guard let hl = s.take(5), let hd = s.take(5), let hc = s.take(4) else { return nil }
        let nlen = hl + 257, ndist = hd + 1, ncode = hc + 4
        guard nlen <= 286, ndist <= 30 else { return nil }
        let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
        var cl = [Int](repeating: 0, count: 19)
        for i in 0..<ncode {
            guard let v = s.take(3) else { return nil }
            cl[order[i]] = v
        }
        guard let lencode = Huffman(cl[...]) else { return nil }
        var lengths = [Int](repeating: 0, count: nlen + ndist)
        var i = 0
        while i < nlen + ndist {
            guard let sym = lencode.decode(&s) else { return nil }
            if sym < 16 {
                lengths[i] = sym
                i += 1
                continue
            }
            var value = 0, repeats = 0
            switch sym {
            case 16:
                guard i > 0, let r = s.take(2) else { return nil }
                value = lengths[i - 1]
                repeats = 3 + r
            case 17:
                guard let r = s.take(3) else { return nil }
                repeats = 3 + r
            default:
                guard let r = s.take(7) else { return nil }
                repeats = 11 + r
            }
            guard i + repeats <= nlen + ndist else { return nil }
            for _ in 0..<repeats { lengths[i] = value; i += 1 }
        }
        guard lengths[256] != 0, let l = Huffman(lengths[0..<nlen]), let d = Huffman(lengths[nlen...]) else { return nil }
        return (l, d)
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
