import Foundation

extension CoreSelfTest {
    /// The emulator's shortcuts against the plain way of doing the same: runs of text printed in one go against one
    /// character at a time, a resize that keeps lines as they are against wrapping every one again, and finding in
    /// plain lines against making a string of each. Screen, scrollback, cursor and blocks have to come out the same.
    static func terminalPaths(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }

        /// Everything the emulator holds, a line each.
        func dump(_ t: Terminal) -> [String] {
            var out = ["\(t.cols)x\(t.rows) at \(t.cursorX),\(t.cursorY) wrap \(t.pendingWrap) alt \(t.usingAlt) lines \(t.firstAbs)-\(t.lastAbs)",
                       t.blocks.map { "\($0.promptLine),\($0.outputLine ?? -1),\($0.endLine ?? -1)" }.joined(separator: " ")]
            for a in t.firstAbs...t.lastAbs {
                guard let l = t.line(abs: a) else { out.append("none"); continue }
                var s = l.wrapped ? "w" : "-"
                for c in l.cells { s += " \(c.ch),\(c.fg),\(c.bg),\(c.flags.rawValue),\(c.width)" }
                for (x, e) in (l.extras ?? [:]).sorted(by: { $0.key < $1.key }) { s += " +\(x)\(e)" }
                for (x, u) in (l.links ?? [:]).sorted(by: { $0.key < $1.key }) { s += " @\(x)\(u)" }
                out.append(s)
            }
            return out
        }
        func firstDifference(_ a: [String], _ b: [String]) -> String {
            let i = zip(a, b).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(a.count, b.count)
            return "line \(i): \(i < a.count ? a[i] : "-") | \(i < b.count ? b[i] : "-")".prefix(400).description
        }
        func make(_ cols: Int, _ rows: Int) -> Terminal { Terminal(cols: cols, rows: rows, scrollbackLimit: 120) }
        /// In pieces cut at `cuts` (a run of text is only printed in one go within a piece), or a byte at a time.
        func feed(_ t: Terminal, _ bytes: [UInt8], cuts: [Int]) {
            var from = 0
            for c in cuts.sorted() + [bytes.count] where c > from && c <= bytes.count {
                bytes[from..<c].withUnsafeBufferPointer { t.feed($0) }
                from = c
            }
        }
        func feedPlainly(_ t: Terminal, _ bytes: [UInt8]) { feed(t, bytes, cuts: Array(0..<bytes.count)) }

        // Each awkward case at a 10-column screen, whole and cut in two at every byte (mid-escape, mid-UTF-8…).
        let e = "\u{1b}["
        let cases: [(String, String)] = [
            ("wrapping", "abcdefghij" + "klmnopqrstuvwxyz\r\nab\r\n" + String(repeating: "0123456789", count: 5) + "\r\nend"),
            ("exactly a row, then a newline", "0123456789\r\nabc\r\n0123456789\u{8}X"),
            ("no autowrap", "\(e)?7labcdefghijklmnop\r\nxyz\(e)?7h"),
            ("a wide character at the right edge", "abcdefghi日本語xyz\r\nabcdefgh日x"),
            ("over wide characters", "日本語日本\rabc\(e)1;2Hxyz\(e)1;8Hpq\(e)1;9Hrstuv"),
            ("over half a wide character left behind", "日本語日本\(e)1;2H\(e)Pabcdef\(e)1;4H\(e)Pabc\rxxxxxxxx"),
            ("combining marks at the edge", "abcdefghie\u{301}xyz\u{308}\r\nabcdefghij\u{301}k\rabcd"),
            ("over combining marks", "e\u{301}a\u{308}o\u{302}\rabcdef"),
            ("insert mode", "abcdef\r\(e)4hxyz日q\(e)4lEND"),
            ("links, and text over them", "\u{1b}]8;;https://e.com\u{7}linked text\u{1b}]8;;\u{7} after\(e)1;3Hover"),
            ("line drawing", "\u{1b}(0lqqk\u{1b}(Blqqk\u{0e}abc\u{0f}def"),
            ("a scroll region", "1\r\n2\r\n3\r\n4\(e)2;3r\(e)3;1Habcdefghijklmnopqrstuvwxyz\r\nmore\(e)r"),
            ("the alternate screen", "main text\(e)?1049h\(e)Halternate screen text that wraps\(e)?1049lback again here"),
            ("colors and repeats", "\(e)31;1mred text\(e)48;5;20m on blue, wrapped\(e)3b\(e)0m\(e)K plain"),
            ("a broken character", "abc\u{7f}def"),
        ]
        for (name, text) in cases {
            var bytes = Array(text.utf8)
            if name == "a broken character" { bytes += [0xE6, 0x97, 0x61, 0x62, 0x63, 0xFF, 0x64, 0x65] }
            let plain = make(10, 4)
            feedPlainly(plain, bytes)
            let want = dump(plain)
            var wrong = ""
            for cut in 0...bytes.count where wrong.isEmpty {
                let t = make(10, 4)
                feed(t, bytes, cuts: [cut])
                let got = dump(t)
                if got != want { wrong = "cut at \(cut), \(firstDifference(got, want))" }
            }
            check("text printed in runs: \(name)", wrong.isEmpty, wrong)
        }

        // The same pieces and more in any order, cut anywhere, resized between (the same random numbers every time).
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func random(_ n: Int) -> Int {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            return Int(seed >> 33) % n
        }
        let pieces = ["session", "the Quick ", "x", "foo/bar.txt", "      ", "a-long-word-that-goes-on-and-on", "日本語", "🙂", "e\u{301}", "│─┐", "\t", "\u{212A}elvin",
                      "\r\n", "\r\n", "\r\n", "\r", "\(e)0m", "\(e)7m", "\(e)9m", "\(e)44m", "\(e)K", "\(e)1K", "\(e)J", "\(e)3P", "\(e)2@", "\(e)4X", "\(e)L", "\(e)M", "\(e)2S",
                      "\(e)2;3H", "\(e)3;9H", "\(e)4h", "\(e)4l", "\(e)?7l", "\(e)?7h", "\(e)?1049h", "\(e)?1049l", "\(e)?1049l", "\u{1b}]8;;https://e.com\u{7}a link\u{1b}]8;;\u{7}",
                      "\u{1b}]133;A\u{7}$ \u{1b}]133;B\u{7}ls\r\n\u{1b}]133;C\u{7}", "\u{1b}]133;D;0\u{7}"]
        var printing = "", wrapping = "", finding = ""
        for round in 0..<60 {
            let cols = 8 + random(40), rows = 3 + random(8)
            let fast = make(cols, rows), plain = make(cols, rows)
            plain.wrapsEveryLine = true
            for _ in 0..<5 {
                let bytes = Array((0..<random(120)).map { _ in pieces[random(pieces.count)] }.joined().utf8)
                feed(fast, bytes, cuts: (0..<3).map { _ in random(bytes.count + 1) })
                feedPlainly(plain, bytes)
                var got = dump(fast), want = dump(plain)
                if printing.isEmpty, got != want { printing = "round \(round), \(firstDifference(got, want))" }
                let width = random(3) == 0 ? fast.cols : 6 + random(50), height = 2 + random(12)
                fast.resize(cols: width, rows: height)
                plain.resize(cols: width, rows: height)
                got = dump(fast)
                want = dump(plain)
                if wrapping.isEmpty, got != want { wrapping = "round \(round) to \(width)x\(height), \(firstDifference(got, want))" }
                for q in ["session", "S", "Q", "k", "o-o", "t t", "x ", "  ", "日", "e"] {
                    // As a regular expression, every line is made a string of.
                    let matchCase = random(2) == 0, pattern = NSRegularExpression.escapedPattern(for: q)
                    let want = try? TerminalSearch.matches(pattern, in: fast, scope: .all, options: EditorFindOptions(matchCase: matchCase, regex: true))
                    let got = try? TerminalSearch.matches(q, in: fast, scope: .all, options: EditorFindOptions(matchCase: matchCase))
                    if finding.isEmpty, got == nil || got != want { finding = "round \(round), \"\(q)\": \(got?.count ?? -1), not \(want?.count ?? -1)" }
                }
            }
        }
        check("text printed in runs: anything, in any order", printing.isEmpty, printing)
        check("a resize that keeps lines: the same as wrapping each again", wrapping.isEmpty, wrapping)
        check("finding in plain lines: the same as in their strings", finding.isEmpty, finding)

        // Lines at the edge of coming out as they went in, in the scrollback, to a width each way and to another height.
        let kept: [(String, String)] = [
            ("rows that fill the width", "0123456789\r\n01234567890123456789abc\r\n"),
            ("a row running on into one since erased", "0123456789a\(e)1K\r\n0123456789ab\(e)1K\r\nx\r\n"),
            ("wide characters at the edge", "abcdefgh日本\r\nabcdefghi日本\r\n日本語日本語\r\n"),
            ("blanks with a color, a strike or a line under them", "ab\(e)44m   \(e)0m\r\nab\(e)9m   \(e)0m\r\nab\(e)4m   \(e)0m\r\nab   \r\n"),
            ("marks and links", "e\u{301}abcdefghijk\r\n\u{1b}]8;;https://e.com\u{7}a link that wraps\u{1b}]8;;\u{7}\r\n"),
            ("empty lines", "\r\n\r\na\r\n\r\n"),
        ]
        for (name, text) in kept {
            var wrong = ""
            for (cols, rows) in [(10, 6), (10, 2), (9, 3), (11, 3), (5, 3), (20, 3), (10, 12)] where wrong.isEmpty {
                let fast = make(10, 3), plain = make(10, 3)
                plain.wrapsEveryLine = true
                for t in [fast, plain] {
                    feedPlainly(t, Array((text + "1\r\n2\r\n3\r\n4").utf8))
                    t.resize(cols: cols, rows: rows)
                }
                let got = dump(fast), want = dump(plain)
                if got != want { wrong = "to \(cols)x\(rows), \(firstDifference(got, want))" }
            }
            check("a resize that keeps lines: \(name)", wrong.isEmpty, wrong)
        }

        // A line pulled back onto the screen is written to there, while a scan may be reading it on another thread.
        let t = make(10, 3)
        feedPlainly(t, Array("one\r\ntwo\r\nthree\r\nfour\r\nfive".utf8))
        let before = t.snapshot().lines[0]
        t.resize(cols: 10, rows: 5)
        feedPlainly(t, Array("\(e)HXYZ".utf8))
        check("a resize leaves a scan's lines alone", before.text() == "one" && row(t, 0) == "XYZ", "\(before.text()) \(row(t, 0))")
    }
}
