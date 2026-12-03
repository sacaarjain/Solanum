import Foundation

extension CoreSelfTest {
    /// Snippets and history files, pasted chunks, indentation (Snippets.swift, PasteChunks.swift, Indentation.swift).
    static func snippetsAndPaste(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }

        // MARK: Snippets file

        // The snippets file in a folder of the test's own (never the user's), read and written by fresh stores.
        do {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("solanum-snippets-\(ProcessInfo.processInfo.processIdentifier)")
            let was = LogFormatStore.configFolder
            LogFormatStore.configFolder = dir.appendingPathComponent("not/made/yet")
            defer {
                LogFormatStore.configFolder = was
                try? fm.removeItem(at: dir)
            }
            let file = SnippetStore().fileURL
            let decoded = { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Snippet].self, from: $0) } }

            // No file yet: the starters, written out (making the folders) so there's a file to edit.
            let first = SnippetStore()
            first.load()
            check("snippets: none saved yet gives the starters, and writes them", first.snippets == SnippetStore.starters && decoded() == SnippetStore.starters,
                  "\(first.snippets.count) loaded, file: \(decoded()?.count ?? -1)")
            let starters = SnippetStore.starters
            check("snippets: the starters have names of their own and commands", !starters.isEmpty && Set(starters.map(\.name)).count == starters.count
                  && starters.allSatisfy { !$0.name.isEmpty && !$0.command.isEmpty })

            // Added ones come back whole from a fresh load: quotes, backslashes, newlines, tabs, emoji.
            let odd = Snippet(name: "Déploiement 🚀 \"prod\"", command: "printf '%s\\n' \"$HOME\" | sed 's/\\\\/\\//g'\n\techo done ✓")
            first.add(odd)
            let second = SnippetStore()
            second.load()
            check("snippets: an added one survives saving and loading, every character", second.snippets == starters + [odd],
                  "\(second.snippets.last.map { "\($0)" } ?? "none")")
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            check("snippets: saved readable, keys sorted", text.contains("\n") && (text.range(of: "\"command\"")?.lowerBound ?? text.endIndex) < (text.range(of: "\"name\"")?.lowerBound ?? text.startIndex))

            // The user's own edits: keys in any order and extra keys are fine; an empty list stays empty.
            try? Data(#"[{"command":"ls","name":"List","note":"mine"},{"name":"B","command":"b"}]"#.utf8).write(to: file)
            second.load()
            check("snippets: a hand-edited file, extra keys ignored", second.snippets == [Snippet(name: "List", command: "ls"), Snippet(name: "B", command: "b")], "\(second.snippets)")
            try? Data("[]".utf8).write(to: file)
            second.load()
            check("snippets: all deleted stays deleted, no starters back", second.snippets.isEmpty && decoded() == [])

            // A file that doesn't parse (a typo while editing it) is left alone, and the snippets already read are kept.
            second.add(odd)
            let broken = "[{\"name\": \"Mine\" \"command\": \"make\"}]\n"
            try? Data(broken.utf8).write(to: file)
            second.load()
            check("snippets: a file that doesn't parse isn't overwritten", (try? String(contentsOf: file, encoding: .utf8)) == broken && second.snippets == [odd],
                  "\(second.snippets) / " + ((try? String(contentsOf: file, encoding: .utf8)) ?? "gone"))
            try? Data(#"[{"name":"no command"}]"#.utf8).write(to: file)
            let third = SnippetStore()
            third.load()
            check("snippets: one missing its command spoils the file, still kept", third.snippets.isEmpty && decoded() == nil)
        }

        // MARK: History files

        // Nothing in, nothing out, whatever the line endings.
        check("history: empty and blank files give nothing", HistoryFile.parse("").isEmpty && HistoryFile.parse("\n\r\n\r  \t\n").isEmpty
              && HistoryFile.parsePowerShell("").isEmpty && HistoryFile.parsePowerShell("\r\n   \r\n").isEmpty && HistoryFile.newestFirst([]).isEmpty)

        // Windows' CRLF and old Macs' lone CR end lines as "\n" does, timestamps included.
        let endings = HistoryFile.parse("#1700000000\r\nls -la\r\n: 1700000001:0;make\rgit status\n")
        check("history: CRLF and CR line endings", endings == ["ls -la", "make", "git status"], "\(endings)")

        // zsh: a command over several lines (backslash-newline), its time taken off only the first line; a continued
        // line that looks like a time or a timestamp is part of the command.
        let zsh = HistoryFile.parse(": 1700000000:0;for f in *; do\\\r\n#1700000001\\\n: 1:0;echo $f\\\ndone\n: 1700000002:3;pwd\n")
        check("history: zsh's multi-line command, kept whole", zsh == ["for f in *; do\n#1700000001\n: 1:0;echo $f\ndone", "pwd"], "\(zsh)")

        // A command with semicolons of its own loses only the time before the first.
        check("history: zsh's command keeps its own semicolons", HistoryFile.parse(": 1700000000:0;cd /tmp; ls; echo ';'\n") == ["cd /tmp; ls; echo ';'"])

        // Two backslashes at the end are an escaped backslash, not a continuation; three aren't either (zsh reads its
        // file the same way: only the last two characters are looked at).
        let slashes = HistoryFile.parse("echo a\\\\\necho b\\\\\\\necho c\n")
        check("history: an escaped backslash at the end doesn't continue", slashes == ["echo a\\\\", "echo b\\\\\\", "echo c"], "\(slashes)")

        // Lines that only look like times are commands: a lone "#", "#12a", ": text;x"; a time with no command goes.
        let odd = HistoryFile.parse("#\n#12a\n# comment\n: notatime;x\n: 1700000000:0;\n: 1700000001:0;   \n#1700000002\n")
        check("history: malformed time lines kept as commands, empty ones dropped", odd == ["#", "#12a", "# comment", ": notatime;x"], "\(odd)")

        // Spaces and tabs around a command go; inside it, and non-ASCII text, stay.
        check("history: trimmed at the ends only, emoji and accents kept", HistoryFile.parse("  \tgit commit -m 'café 🌱  done'\t \n") == ["git commit -m 'café 🌱  done'"])

        // As things are: a continuation at the very end of a file (cut off mid-write) is dropped without a newline after
        // it, and keeps a trailing "\n" with one; a Windows path ending in a backslash (Git Bash) joins the next line.
        check("history: a continuation at the end of the file (as it is now)", HistoryFile.parse("ls\necho a\\") == ["ls"] && HistoryFile.parse("echo a\\\n") == ["echo a\n"])
        check("history: a path ending in a backslash continues (as it is now)", HistoryFile.parse("cd C:\\\nls\n") == ["cd C:\nls"])

        // PowerShell: a command over three lines; zsh's and bash's markers mean nothing there; a trailing backtick at
        // the very end is dropped, as zsh's backslash is.
        let ps = HistoryFile.parsePowerShell("Get-Process |`\r\n  Where CPU -gt 1 |`\r\n  Sort CPU\r\n#1700000000\r\n: 1:0;x\r\nWrite-Host 'é ✓'\r\nunfinished `")
        check("history: PowerShell's three-line command, other shells' markers kept as typed", ps == ["Get-Process |\n  Where CPU -gt 1 |\n  Sort CPU", "#1700000000", ": 1:0;x", "Write-Host 'é ✓'"], "\(ps)")

        // Newest first stops at the limit, keeps each command where it was last run, and skips empty ones.
        let many = (0..<(HistoryFile.limit + 50)).map { "cmd \($0)" }
        let newest = HistoryFile.newestFirst(many)
        check("history: at most the limit, the newest kept", newest.count == HistoryFile.limit && newest.first == "cmd \(HistoryFile.limit + 49)" && newest.last == "cmd 50")
        check("history: a repeat counts where it was last run", HistoryFile.newestFirst(["a", "b", "", "a", "c", "b", ""]) == ["b", "c", "a"])

        // MARK: Pasting in pieces

        func whole(_ pieces: [[UInt8]], _ bytes: [UInt8]) -> Bool {
            pieces.flatMap { $0 } == bytes && pieces.allSatisfy { !$0.isEmpty }
        }
        func validUTF8(_ p: [UInt8]) -> Bool { Array(String(decoding: p, as: UTF8.self).utf8) == p }

        // Nothing to send is no pieces; up to the size is one; a byte more is two.
        let k = [UInt8](repeating: 0x61, count: 512)
        check("paste: empty is no pieces, up to the size one, past it more", PasteChunks.split([]).isEmpty && PasteChunks.split(k) == [k]
              && PasteChunks.split(k + [0x62]).count == 2 && whole(PasteChunks.split(k + [0x62]), k + [0x62]))

        // Plain ASCII never goes over the size.
        let ascii = Array(String(repeating: "echo hello world\r", count: 200).utf8)
        let asciiPieces = PasteChunks.split(ascii, size: 100)
        check("paste: ASCII pieces at most the size", whole(asciiPieces, ascii) && asciiPieces.allSatisfy { $0.count <= 100 } && asciiPieces.count >= 34,
              "\(asciiPieces.map(\.count))")

        // Emoji (4 bytes), CJK (3), accents (2) and ASCII mixed, at every small size, even ones that line up with no
        // character: every piece is whole UTF-8.
        let mixed = Array("a🌱é中b👩‍💻\u{301}x🇫🇷✦".utf8)
        let allSizes = (1...16).allSatisfy { size in
            let pieces = PasteChunks.split(mixed, size: size)
            return whole(pieces, mixed) && pieces.allSatisfy(validUTF8)
        }
        check("paste: multi-byte characters never cut, at any size", allSizes)
        let emoji = Array(String(repeating: "🌱", count: 50).utf8)
        check("paste: all emoji at an odd size, every piece starts a character", PasteChunks.split(emoji, size: 7).allSatisfy { $0.count == 4 }
              && PasteChunks.split(emoji, size: 9).allSatisfy { $0.count == 8 })

        // A sequence longer than the size goes whole in a piece of its own rather than cut; an Alt key (ESC x) too.
        let marker = Array("\u{1b}[200~".utf8)
        let markers = Array([[UInt8]](repeating: marker, count: 10).joined())
        check("paste: a sequence longer than the size is never cut", PasteChunks.split(markers, size: 3) == [[UInt8]](repeating: marker, count: 10))
        let alt = Array(String(repeating: "\u{1b}x", count: 20).utf8)
        check("paste: ESC and the key after it stay together", PasteChunks.split(alt, size: 1).allSatisfy { $0 == [0x1B, 0x78] })

        // Malformed UTF-8 (only continuation bytes) has nowhere to cut: it goes as one piece, unchanged.
        let stray = [UInt8](repeating: 0x80, count: 600)
        check("paste: stray continuation bytes go as one piece", PasteChunks.split(stray, size: 100) == [stray])

        // As things are: an OSC (ESC ]) counts as ending at its first letter, as a CSI would, not at BEL or ESC \, so
        // a long title can be cut inside; an SS3 key (ESC O A) can be cut before its last byte; and CRLF can be split.
        let osc = Array("\u{1b}]0;title here\u{07}".utf8)
        let oscCut = PasteChunks.split(osc, size: 4)
        check("paste: an OSC body can be cut after its first letter (as it is now)", whole(oscCut, osc) && oscCut.first == Array("\u{1b}]0;t".utf8), "\(oscCut)")
        let ss3 = Array("\u{1b}OA\u{1b}OA".utf8)
        check("paste: an SS3 key can be cut before its last byte (as it is now)", PasteChunks.split(ss3, size: 2).first == [0x1B, 0x4F])
        let crlf = Array("a\r\nb\r\n".utf8)
        check("paste: a cut can fall between CR and LF (as it is now)", PasteChunks.split(crlf, size: 2) == [[0x61], [0x0D], [0x0A], [0x62], [0x0D], [0x0A]],
              "\(PasteChunks.split(crlf, size: 2))")

        // MARK: Indentation

        // Tabs or spaces by which more lines start with; a tie goes to spaces. A tab then spaces is tabbed, spaces
        // then a tab spaced.
        check("indentation: the majority wins, a tie goes to spaces",
              Indentation.detect("a\n\tb\n\tc\n    d\n", spaces: true, size: 4).tabs
              && !Indentation.detect("a\n\tb\n    c\n", spaces: true, size: 4).tabs
              && Indentation.detect("a\n\t  b\n\t  c\n  \td\n", spaces: true, size: 4).tabs
              && !Indentation.detect("a\n  \tb\n  \tc\n\td\n", spaces: true, size: 4).tabs)

        // Blank and whitespace-only lines say nothing.
        check("indentation: whitespace-only lines don't count", Indentation.detect("a\n\t\t\n\t\n    \nb\n", spaces: true, size: 2) == Indentation(tabs: false, size: 2)
              && Indentation.detect("a\n\t\t\n  b\n", spaces: false, size: 4) == Indentation(tabs: false, size: 2))

        // The step: 8 is one; a tie between 2 and 4 goes to 2; 3 or 6 aren't steps, so the setting stays.
        check("indentation: steps of 8, ties to the smaller, odd steps ignored",
              Indentation.detect("a\n        b\n", spaces: true, size: 4) == Indentation(tabs: false, size: 8)
              && Indentation.detect("a\n    b\n      c\n", spaces: true, size: 8) == Indentation(tabs: false, size: 2)
              && Indentation.detect("a\n   b\n      c\n", spaces: true, size: 4) == Indentation(tabs: false, size: 4)
              && Indentation.detect("a\n      b\n", spaces: true, size: 2) == Indentation(tabs: false, size: 2))

        // One space isn't indentation: such a file falls back to the settings (tabs, here).
        check("indentation: one-space lines fall back to the settings", Indentation.detect("a\n b\n c\n", spaces: false, size: 4) == Indentation(tabs: true, size: 4))

        // A Makefile that's indented with spaces anyway keeps them; tabbed lines between spaced ones don't break a step.
        check("indentation: the file beats tabs by default", Indentation.detect("x:\n    a\n    b\n", spaces: true, size: 2, tabsByDefault: true) == Indentation(tabs: false, size: 4)
              && Indentation.detect("a\n    b\n\tc\n    d\n        e\n", spaces: true, size: 2) == Indentation(tabs: false, size: 4))

        // Only the first 5000 lines are looked at.
        let flat = String(repeating: "x\n", count: 5000)
        check("indentation: only the first 5000 lines", Indentation.detect(flat + "\ty\n\tz\n", spaces: true, size: 4) == Indentation(tabs: false, size: 4)
              && Indentation.detect(String(repeating: "x\n", count: 4998) + "\ty\n", spaces: true, size: 4).tabs)

        // As things are: CRLF text isn't split into lines ("\r\n" is one Character), so only the first line counts.
        // Both editors make CRLF into LF before detecting, so it doesn't matter there.
        check("indentation: CRLF text reads as one line (as it is now; callers pass LF)",
              Indentation.detect("def f():\r\n    x = 1\r\n    y = 2\r\n", spaces: true, size: 2) == Indentation(tabs: false, size: 2))

        // Tab, Backspace and columns at the edges: at a stop Tab inserts a whole level; Backspace with no spaces takes
        // one character, and never more spaces than there are; columns count UTF-16 units, so an emoji is two.
        let two = Indentation(tabs: false, size: 2), eight = Indentation(tabs: true, size: 8)
        check("indentation: Tab at and between stops", two.spaces(at: 4) == "  " && two.spaces(at: 3) == " " && eight.spaces(at: 0).count == 8 && eight.spaces(at: 13).count == 3)
        let four = Indentation(tabs: false, size: 4)
        check("indentation: Backspace with few or no spaces", four.backspace(at: 5, spacesBefore: 0) == 1 && four.backspace(at: 8, spacesBefore: 3) == 3
              && two.backspace(at: 4, spacesBefore: 4) == 2 && four.backspace(at: 7, spacesBefore: 7) == 3)
        check("indentation: columns with tabs, emoji and past the end",
              four.column(of: "a\tb"[...].utf16, upTo: 2) == 4 && four.column(of: "🌱\tx"[...].utf16, upTo: 3) == 4
              && four.column(of: "\t\t"[...].utf16, upTo: 99) == 8 && four.column(of: "abc"[...].utf16, upTo: 0) == 0
              && eight.column(of: "ab\tc"[...].utf16, upTo: 4) == 9)
    }
}
