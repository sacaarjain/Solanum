import Foundation

extension CoreSelfTest {
    /// Markdown documents and links in text (MarkdownDoc.swift, TextLinks.swift).
    static func markdownDocs(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        typealias Span = MarkdownDoc.Span
        func parse(_ s: String) -> [MarkdownDoc.Block] { MarkdownDoc.parse(s) }
        func plain(_ s: String) -> [Span] { [Span(text: s, style: .plain)] }
        /// Inline runs as "style:text", which reads well when a check fails.
        func runs(_ s: String) -> [String] {
            MarkdownDoc.inline(s).map { span in
                switch span.style {
                case .link(let to): return "link(\(to)):\(span.text)"
                default: return "\(span.style):\(span.text)"
                }
            }
        }

        // Fences: a longer fence holds a shorter one (Markdown showing Markdown), ~~~ holds ```, and a fence that
        // never closes runs to the end, keeping its lines' indentation.
        let nested = parse("````md\n```\ninner\n```\n````\nafter")
        check("markdown: a longer fence holds a shorter one",
              nested == [.code(language: "md", lines: ["```", "inner", "```"]), .paragraph(plain("after"))], String(describing: nested))
        check("markdown: ~~~ fences and unclosed fences",
              parse("~~~\n```\n~~~") == [.code(language: "", lines: ["```"])]
              && parse("```py\n  x\n\ty") == [.code(language: "py", lines: ["  x", "    y"])],
              String(describing: parse("```py\n  x\n\ty")))

        // Headings: "#" needs a space after it and goes to six; closing #s go only when they stand apart.
        check("markdown: what makes a # heading",
              parse("#nospace") == [.paragraph(plain("#nospace"))] && parse("####### seven") == [.paragraph(plain("####### seven"))]
              && parse("###### six") == [.heading(level: 6, spans: plain("six"))] && parse("#") == [.heading(level: 1, spans: [])])
        check("markdown: closing #s, but # C# keeps its #",
              parse("# C#") == [.heading(level: 1, spans: plain("C#"))]
              && parse("# F# and C# #") == [.heading(level: 1, spans: plain("F# and C#"))]
              && parse("## Closed ##") == [.heading(level: 2, spans: plain("Closed"))] && parse("# ###") == [.heading(level: 1, spans: [])],
              String(describing: parse("# C#")))
        // Underlined headings take the whole paragraph above; a single "-" doesn't underline, and *** is a rule.
        check("markdown: underlined headings",
              parse("Two\nlines\n===") == [.heading(level: 1, spans: plain("Two lines"))] && parse("Sub\n---") == [.heading(level: 2, spans: plain("Sub"))]
              && parse("para\n-") == [.paragraph(plain("para -"))]
              && parse("a\n***\nb") == [.paragraph(plain("a")), .rule, .paragraph(plain("b"))])
        check("markdown: rules with spaces aren't list items", parse("* * *\n- - -\n_ _ _") == [.rule, .rule, .rule])

        // Indented code: blank lines inside stay, those at the end go; a tab counts as four spaces; an indented line
        // that continues a paragraph is just text.
        check("markdown: indented code",
              parse("    one\n\n    two\n\n\nafter") == [.code(language: "", lines: ["one", "", "two"]), .paragraph(plain("after"))]
              && parse("\tx") == [.code(language: "", lines: ["x"])] && parse("para\n    more") == [.paragraph(plain("para more"))],
              String(describing: parse("    one\n\n    two\n\n\nafter")))
        check("markdown: Windows line endings and blank input",
              parse("a\r\nb\r\n\r\n- c\r\n") == [.paragraph(plain("a b")), .listItem(depth: 0, marker: "•", checked: nil, spans: plain("c"))]
              && parse("").isEmpty && parse("\n \n\t\n").isEmpty)

        // A block can follow a paragraph line directly, with no blank line between.
        check("markdown: blocks break a paragraph",
              parse("text\n- item") == [.paragraph(plain("text")), .listItem(depth: 0, marker: "•", checked: nil, spans: plain("item"))]
              && parse("text\n> q") == [.paragraph(plain("text")), .quote(plain("q"))]
              && parse("text\n```\nx\n```") == [.paragraph(plain("text")), .code(language: "", lines: ["x"])]
              && parse("text\n# H") == [.paragraph(plain("text")), .heading(level: 1, spans: plain("H"))])
        // Quotes join their lines, but a line without ">" ends one (no lazy continuation), and what's inside is text.
        check("markdown: quotes",
              parse("> a\n>b\ncontinued") == [.quote(plain("a b")), .paragraph(plain("continued"))]
              && parse("> # not a heading") == [.quote(plain("# not a heading"))])
        var quoted: [[String]] = []
        _ = MarkdownDoc.parse("> Hi **all**,\n>\n> - one\n>   more\n\ntext\n\n> # Last `x`", quotes: &quoted)
        check("markdown: a quote's own lines", quoted == [["Hi **all**,", "", "- one", "  more"], ["# Last `x`"]] && !MarkdownDoc.isPlain(quoted[0]) && !MarkdownDoc.isPlain(quoted[1]) && MarkdownDoc.isPlain(["a", "b *c*"]), "\(quoted)")
        check("markdown: a quote as plain text", MarkdownDoc.plainText(quoted[0]) == "Hi all,\n\n- one\n  more" && MarkdownDoc.plainText(quoted[1]) == "Last x", MarkdownDoc.plainText(quoted[0]).debugDescription)
        let html = MarkdownHTML.render(quoted[0].joined(separator: "\n"))
        check("markdown: and as HTML", html.contains("<strong>all</strong>") && html.contains("<li>one") && MarkdownHTML.isMarkdown(path: "/a/b.MD") && !MarkdownHTML.isMarkdown(path: "/a.md/b") && !MarkdownHTML.isMarkdown(path: ".md"), html)
        // Text that starts past something on its first line (the chip in the chat's box).
        func lines(_ t: String, _ first: Float) -> [String] { ChatText.wrap(t, width: 10, first: first) { Float($0.count) }.map { String(Array(t)[$0.start..<$0.end]) } }
        check("wrap: a first line partly taken", lines("ab cd efgh ij", 6) == ["ab ", "cd efgh ij"] && lines("ab cd efgh ij", 0) == ["ab cd efgh ", "ij"] && lines("", 6) == [""]
              && lines("abcdefghijklmn", 6) == ["abcd", "efghijklmn"] && lines("ab\nabcdefghij", 6) == ["ab", "abcdefghij"], "\(lines("ab cd efgh ij", 6)) \(lines("abcdefghijklmn", 6))")

        // Tables: outer pipes are optional, the alignment row is dropped, rows keep the cells they have (ragged rows
        // aren't padded), cells are styled, an escaped \| stays in its cell, and a line with no pipe ends the table.
        let table = parse("| a | b |\n|:-|-:|\n| 1 |\n| 1 | 2 | 3 |")
        if case .table(let header, let rows)? = table.first {
            check("markdown: table rows as written", table.count == 1 && header.count == 2 && rows.map(\.count) == [1, 3], String(describing: table))
        } else {
            check("markdown: table rows as written", false, String(describing: table))
        }
        check("markdown: tables without outer pipes, styled and escaped cells",
              parse("a|b\n-|-\nx \\| y|**2**\nafter")
              == [.table(header: [plain("a"), plain("b")], rows: [[plain("x | y"), [Span(text: "2", style: .bold)]]]), .paragraph(plain("after"))],
              String(describing: parse("a|b\n-|-\nx \\| y|**2**\nafter")))
        // As it is now: any line with a pipe over a line of dashes is a table, even when the dashes don't match its
        // cells (GitHub would make "a | b" an underlined heading).
        check("markdown: a pipe over dashes is a table", parse("a | b\n---") == [.table(header: [plain("a"), plain("b")], rows: [])])

        // List markers: -, * or + and a space, or up to nine digits then . or ) and a space.
        let marker = MarkdownDoc.listMarker("  12) x")
        check("markdown: list markers",
              marker?.ordered == true && marker?.number == 12 && marker?.content == 6 && MarkdownDoc.listMarker("+ x")?.content == 2
              && MarkdownDoc.listMarker("- ") != nil && MarkdownDoc.listMarker("-") == nil && MarkdownDoc.listMarker("-x") == nil
              && MarkdownDoc.listMarker("1.x") == nil && MarkdownDoc.listMarker("123456789. x")?.number == 123456789
              && MarkdownDoc.listMarker("1234567890. x") == nil)
        check("markdown: numbered items keep their numbers, ) shows as .",
              parse("1. one\n2) two\n10. ten").map { if case .listItem(_, let m, _, _) = $0 { return m }; return "?" } == ["1.", "2.", "10."])
        // Nesting goes by two spaces a level, and the bullet cycles. As it is now, four-space nesting skips a level.
        let depths = parse("- a\n  - b\n    - c\n      - d").map { b -> String in
            if case .listItem(let d, let m, _, _) = b { return "\(d)\(m)" }; return "?"
        }
        check("markdown: nested bullets", depths == ["0•", "1◦", "2▪", "3•"]
              && parse("- a\n    - b").last == .listItem(depth: 2, marker: "▪", checked: nil, spans: plain("b")), depths.description)
        check("markdown: task boxes need a space after them",
              parse("- [ ] todo\n- [X] Done\n- [x]tight\n- []\n- ")
              == [.listItem(depth: 0, marker: "•", checked: false, spans: plain("todo")), .listItem(depth: 0, marker: "•", checked: true, spans: plain("Done")),
                  .listItem(depth: 0, marker: "•", checked: nil, spans: plain("[x]tight")), .listItem(depth: 0, marker: "•", checked: nil, spans: plain("[]")),
                  .listItem(depth: 0, marker: "•", checked: nil, spans: [])])
        // An item takes the unindented lines after it until a block starts; after a blank line, text is its own paragraph.
        check("markdown: list item continuation",
              parse("- item\ncontinued\n# H\n- b\n\n  after")
              == [.listItem(depth: 0, marker: "•", checked: nil, spans: plain("item continued")), .heading(level: 1, spans: plain("H")),
                  .listItem(depth: 0, marker: "•", checked: nil, spans: plain("b")), .paragraph(plain("after"))])

        // Emphasis nests both ways: italic around bold, bold around italic, and both closing at once.
        check("markdown: italic around bold and bold around italic",
              runs("*it **bold** it*") == ["italic:it ", "boldItalic:bold", "italic: it"]
              && runs("**a *b***") == ["bold:a ", "boldItalic:b"] && runs("*a **b***") == ["italic:a ", "boldItalic:b"]
              && runs("_a __b__ c_") == ["italic:a ", "boldItalic:b", "italic: c"] && runs("***bi***") == ["boldItalic:bi"],
              runs("*it **bold** it*").description)
        // Marks that don't open (a space after) or never close stay as typed.
        check("markdown: marks that don't open or close stay as text",
              ["**unclosed", "* not italic*", "a * b * c", "~single~", "*", "**", "`unclosed", "~~a"].allSatisfy { runs($0) == ["plain:\($0)"] },
              ["**unclosed", "* not italic*", "a * b * c", "~single~", "*", "**", "`unclosed", "~~a"].map(runs).description)
        // Underscores inside a word don't emphasize; asterisks do.
        check("markdown: emphasis inside words", runs("x__y__") == ["plain:x__y__"] && runs("2*3*4") == ["plain:2", "italic:3", "plain:4"]
              && runs("~~a~~ ~~b") == ["strike:a", "plain: ~~b"], runs("x__y__").description)
        check("markdown: code spans",
              runs("``a ` b``") == ["code:a ` b"] && runs("` spaced `") == ["code:spaced"] && runs("`*not* [x](y)`") == ["code:*not* [x](y)"])
        check("markdown: backslash escapes",
              runs(#"\*not\* \_x\_ \[y\]"#) == ["plain:*not* _x_ [y]"] && runs(#"\q"#) == [#"plain:\q"#] && runs(#"end\"#) == [#"plain:end\"#])

        // Links: brackets and parentheses balance, so text in brackets before a link stays text, and a target may
        // hold parentheses (Wikipedia). A space between ] and ( makes no link; titles are dropped; images show their
        // description, or "image".
        check("markdown: link brackets balance",
              runs("[WIP] see [docs](u)") == ["plain:[WIP] see ", "link(u):docs"] && runs("[[x]](y)") == ["link(y):[x]"]
              && runs("[a [b](c)") == ["plain:[a ", "link(c):b"] && runs(#"[a\]](u)"#) == ["link(u):a]"]
              && runs("[Swift](w/Swift_(language)).") == ["link(w/Swift_(language)):Swift", "plain:."],
              runs("[WIP] see [docs](u)").description + runs("[Swift](w/Swift_(language)).").description)
        check("markdown: what isn't a link, titles and images",
              runs("[a] (b)") == ["plain:[a] (b)"] && runs("[no close](x") == ["plain:[no close](x"]
              && runs(#"[x](http://x "title")"#) == ["link(http://x):x"] && runs("![](i.png) ![alt](j.png)") == ["link(i.png):image", "plain: ", "link(j.png):alt"])
        // As it is now: a span has one style, so styled text inside a link shows its style and loses the link.
        check("markdown: styled text inside a link",
              runs("[a **b** `c`](u)") == ["link(u):a ", "bold:b", "link(u): ", "code:c"], runs("[a **b** `c`](u)").description)
        check("markdown: <autolinks> only for web addresses",
              runs("<https://a.b/c> <b>x</b>") == ["link(https://a.b/c):https://a.b/c", "plain: <b>x</b>"] && runs("emoji 🎉 *é*") == ["plain:emoji 🎉 ", "italic:é"])
        check("markdown: which files",
              ["A.MD", "x.mdx", "x.markdown", "x.mdown", "x.mkd"].allSatisfy(MarkdownDoc.isMarkdown)
              && !["md", "x.md.bak", "notes.txt", "mdx"].contains(where: MarkdownDoc.isMarkdown))

        // Web addresses: other schemes, ranges in UTF-16 (what NSRange counts), bold or quotes around a link left
        // off, a query and fragment kept, a scheme alone or a port of one digit no link.
        func urls(_ s: String) -> [String] { TextLinks.urls(in: s).map(\.url.absoluteString) }
        check("links: ftp and file", urls("ftp://h/f and file:///tmp/a") == ["ftp://h/f", "file:///tmp/a"])
        let emoji = TextLinks.urls(in: "emoji 🎉 https://e.x")
        check("links: ranges count UTF-16", emoji.first?.range == NSRange(location: 9, length: 11), String(describing: emoji.first?.range))
        check("links: around and inside a link",
              urls("\"https://q.com/a\" <https://a.b> **https://a.b/x**") == ["https://q.com/a", "https://a.b", "https://a.b/x"]
              && urls("https://ex.com/a?x=1&y=2#frag") == ["https://ex.com/a?x=1&y=2#frag"])
        check("links: bare addresses",
              urls("0.0.0.0:8080/x") == ["http://localhost:8080/x"] && urls("xlocalhost:3000").isEmpty && urls("localhost:1").isEmpty && urls("http://").isEmpty)
        // As it is now: a closing parenthesis is trimmed even when the link opened it, and a port runs to five digits.
        check("links: parentheses and long ports",
              urls("(http://a.b/x_(y))") == ["http://a.b/x_(y"] && urls("localhost:123456") == ["http://localhost:12345"])

        // Words that could name a file: ranges in UTF-16, a line number too big for Int dropped, a trailing dot left
        // off but a trailing slash kept, a line after the quotes winning over one inside, and empty or open quotes
        // giving no quoted path.
        func named(_ s: String) -> [String] { TextLinks.mentions(in: s).map { $0.path + ($0.line.map { ":\($0)" } ?? "") } }
        let txt = TextLinks.mentions(in: "emoji 🎉 a.txt").last
        check("links: mention ranges count UTF-16", txt?.path == "a.txt" && txt?.range == NSRange(location: 9, length: 5), String(describing: txt))
        let huge = TextLinks.mentions(in: "x.txt:99999999999999999999")
        check("links: a line number too big", huge.count == 1 && huge[0].path == "x.txt" && huge[0].line == nil && huge[0].range.length == 26)
        check("links: mentions' edges",
              named("a.b.") == ["a.b"] && named("~/x/") == ["~/x/"] && named("\"a:4\":5").first == "a:5"
              && named("\"\"").isEmpty && named("`open") == ["open"] && named("./run.sh --flag") == ["./run.sh", "--flag"],
              [named("a.b."), named("\"a:4\":5"), named("`open")].description)
        // As it is now: a backslash escapes the next character, so a Windows path splits apart.
        check("links: Windows paths with backslashes", named(#"C:\x\y.txt"#) == ["C", "xy.txt"], named(#"C:\x\y.txt"#).description)
        // A dotfile has no extension (to NSString) and isn't offered; a version number is.
        check("links: what's worth a look", !TextLinks.looksLikePath(".gitignore") && TextLinks.looksLikePath("v1.2")
              && !TextLinks.looksLikePath("a.") && !TextLinks.looksLikePath("...") && TextLinks.looksLikePath("ü/x"))
    }
}
