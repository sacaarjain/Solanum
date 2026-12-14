import Foundation

// Zip files, as far as theme files (.solanumtheme) need them: a few files in one folder, stored or deflated. Reading is
// strict, as a theme file can come from anyone: no folders, no hidden or repeated names, no encryption or zip64, every
// size and checksum checked, and nothing unpacked past the limits given (so a zip bomb stops at the limit).

enum ZipArchive {
    struct Problem: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    struct Entry {
        let name: String
        let data: Data
        /// Deflated (for text); stored as it is otherwise (pictures are compressed already).
        var compress = false
    }

    // MARK: Writing

    static func write(_ entries: [Entry]) -> Data {
        var out = [UInt8](), central = [UInt8]()
        func u16(_ v: Int, _ to: inout [UInt8]) { to += [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        func u32(_ v: UInt32, _ to: inout [UInt8]) { to += [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)] }
        for e in entries {
            let raw = [UInt8](e.data), name = [UInt8](e.name.utf8)
            let packed = e.compress ? Deflate.compress(raw) : raw
            let crc = Deflate.crc32(raw), method = e.compress ? 8 : 0, offset = UInt32(out.count)
            // Version 2.0, UTF-8 names, 1 January 1980 (a file's date says nothing here).
            func common(_ to: inout [UInt8]) {
                u16(20, &to); u16(0x0800, &to); u16(method, &to); u16(0, &to); u16(0x21, &to)
                u32(crc, &to); u32(UInt32(packed.count), &to); u32(UInt32(raw.count), &to); u16(name.count, &to); u16(0, &to)
            }
            u32(0x0403_4B50, &out); common(&out); out += name; out += packed
            u32(0x0201_4B50, &central); u16(20, &central); common(&central)
            u16(0, &central); u16(0, &central); u16(0, &central); u32(0, &central); u32(offset, &central); central += name
        }
        let cdOffset = UInt32(out.count)
        out += central
        u32(0x0605_4B50, &out); u16(0, &out); u16(0, &out); u16(entries.count, &out); u16(entries.count, &out)
        u32(UInt32(central.count), &out); u32(cdOffset, &out); u16(0, &out)
        return Data(out)
    }

    // MARK: Reading

    /// Its files, in order. Throws a Problem saying what's wrong, in words for the person who opened it.
    static func read(_ data: Data, maxEntries: Int, maxTotal: Int) throws -> [Entry] {
        let b = [UInt8](data)
        func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        let bad = Problem("It isn't a theme file Solanum can read (the zip is damaged).")
        guard b.count >= 22 else { throw bad }
        // The end record, found from the end (past a comment of up to 64 KB).
        var end = -1
        var i = b.count - 22
        while i >= max(0, b.count - 22 - 65535) {
            if b[i] == 0x50, b[i + 1] == 0x4B, b[i + 2] == 5, b[i + 3] == 6 { end = i; break }
            i -= 1
        }
        guard end >= 0 else { throw bad }
        let count = u16(end + 10), cdSize = u32(end + 12), cdOffset = u32(end + 16)
        guard u16(end + 4) == 0, u16(end + 6) == 0, count == u16(end + 8), cdOffset + cdSize <= end else { throw bad }
        guard count <= maxEntries else { throw Problem("It holds more files than a theme can (\(count)).") }
        var entries: [Entry] = [], names = Set<String>(), total = 0
        var p = cdOffset
        for _ in 0..<count {
            guard p + 46 <= end, u32(p) == 0x0201_4B50 else { throw bad }
            let flags = u16(p + 8), method = u16(p + 10), crc = UInt32(u32(p + 16))
            let csize = u32(p + 20), usize = u32(p + 24), nlen = u16(p + 28), elen = u16(p + 30), clen = u16(p + 32)
            let local = u32(p + 42)
            guard p + 46 + nlen <= end else { throw bad }
            let name = String(decoding: b[p + 46..<p + 46 + nlen], as: UTF8.self)
            p += 46 + nlen + elen + clen
            guard flags & 1 == 0 else { throw Problem("It's encrypted.") }
            guard method == 0 || method == 8 else { throw Problem("It's packed in a way Solanum doesn't read.") }
            guard csize != 0xFFFF_FFFF, usize != 0xFFFF_FFFF else { throw bad }
            guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), !name.hasPrefix("."), !name.contains(":"),
                  name.count <= 100, !names.contains(name.lowercased()) else {
                throw Problem("It holds something besides a theme (\(name.prefix(60))).")
            }
            names.insert(name.lowercased())
            total += usize
            guard total <= maxTotal else { throw Problem("It's bigger than a theme can be.") }
            guard local + 30 <= cdOffset, u32(local) == 0x0403_4B50 else { throw bad }
            let start = local + 30 + u16(local + 26) + u16(local + 28)
            guard start + csize <= cdOffset else { throw bad }
            let packed = [UInt8](b[start..<start + csize])
            let raw: [UInt8]
            if method == 0 {
                guard csize == usize else { throw bad }
                raw = packed
            } else {
                guard let r = Deflate.inflate(packed, limit: usize + 1), r.count == usize else { throw bad }
                raw = r
            }
            guard Deflate.crc32(raw) == crc else { throw bad }
            entries.append(Entry(name: name, data: Data(raw), compress: method == 8))
        }
        return entries
    }
}
