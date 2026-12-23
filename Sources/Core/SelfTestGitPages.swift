import Foundation

extension CoreSelfTest {
    /// Git pages: a commit's report, diff lines, and the graph's filters (GitStatusReport.swift, GitGraphFilter.swift).
    static func gitPages(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        let US = "\u{1f}", RS = "\u{1e}"
        // GitCommitReport.script's output: top folder, the log line and the base, then name-status -z, then numstat -z.
        func report(root: String = "/home/me/repo", subject: String = "Do it", base: String = "p1", nl: String = "\n",
                    names: String, counts: String) -> GitCommitReport? {
            let head = root + nl + "c0ffee11" + US + "c0ffee1" + US + "Zoë Ñ" + US + "3 days ago" + US + subject + nl + base
            return GitCommitReport(output: Data((head + RS + names + RS + counts).utf8))
        }
        func lines(_ s: String) -> [GitPageLine] { GitPageLine.parse(Data(s.utf8)) }

        do {
            // A repository's first commit: compared with the empty tree, every file added, the counts summed.
            let empty = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
            let r = report(base: empty, names: "A\0README.md\0A\0src/main.c\0", counts: "2\t0\tREADME.md\0" + "10\t0\tsrc/main.c\0")
            check("git page: a first commit, against the empty tree", r?.base == empty && r?.files.map(\.code) == ["A", "A"]
                  && r?.files.map(\.path) == ["README.md", "src/main.c"] && r?.added == 12 && r?.removed == 0 && r?.author == "Zoë Ñ"
                  && r?.hash == "c0ffee11" && r?.short == "c0ffee1" && r?.date == "3 days ago", String(describing: r))

            // Binary files: git counts no lines ("-"), so theirs are nil and left out of the totals; a binary rename too.
            let b = report(names: "M\0logo.png\0R087\0icons/a.png\0icons/b.png\0M\0x.txt\0",
                           counts: "-\t-\tlogo.png\0" + "-\t-\t\0icons/a.png\0icons/b.png\0" + "4\t2\tx.txt\0")
            check("git page: binary files have no line counts", b?.files.count == 3 && b?.files[0].added == nil && b?.files[0].removed == nil
                  && b?.files[1].added == nil && b?.files[1].oldPath == "icons/a.png" && b?.files[1].path == "icons/b.png"
                  && b?.files[2].added == 4 && b?.added == 4 && b?.removed == 2, String(describing: b?.files))

            // Renames with an edit, a copy, a type change and a deletion, in git's order; a rename's counts go with its new name.
            let m = report(names: "R075\0lib/old.swift\0lib/new.swift\0C100\0a.cfg\0b.cfg\0T\0link\0D\0gone.txt\0",
                           counts: "3\t1\t\0lib/old.swift\0lib/new.swift\0" + "0\t0\t\0a.cfg\0b.cfg\0" + "1\t1\tlink\0" + "0\t7\tgone.txt\0")
            check("git page: renames, copies, type changes and deletions", m?.files.map(\.code) == ["R", "C", "T", "D"]
                  && m?.files.map(\.path) == ["lib/new.swift", "b.cfg", "link", "gone.txt"] && m?.files.map(\.oldPath) == ["lib/old.swift", "a.cfg", nil, nil]
                  && m?.files[0].added == 3 && m?.files[0].removed == 1 && m?.files[3].removed == 7 && m?.added == 4 && m?.removed == 9,
                  String(describing: m?.files))

            // With -z git doesn't quote names: tabs, newlines, spaces and accents in a path come through as they are.
            let odd = "dir with space/tab\there\nnewline é.txt"
            let o = report(names: "M\0" + odd + "\0R100\0a\tb\0c\td\0", counts: "5\t6\t" + odd + "\0" + "0\t0\t\0a\tb\0c\td\0")
            check("git page: paths with tabs, newlines and accents", o?.files.map(\.path) == [odd, "c\td"] && o?.files[0].added == 5
                  && o?.files[0].removed == 6 && o?.files[1].oldPath == "a\tb" && o?.files[1].added == 0, String(describing: o?.files))

            // A merge is compared with its first parent; one that changed nothing against it (or an empty commit) has no files.
            let merge = report(subject: "Merge branch 'feature' into main", base: "firstparent", names: "", counts: "")
            check("git page: a merge with nothing against its first parent", merge != nil && merge?.files.isEmpty == true && merge?.base == "firstparent"
                  && merge?.added == 0 && merge?.subject == "Merge branch 'feature' into main", String(describing: merge))

            // Windows: the top folder as C:/…, and "\r\n" after each of the first lines, which isn't kept in the fields.
            let w = report(root: "C:/Users/me/repo", subject: "Fix: a | b", nl: "\r\n", names: "M\0a.txt\0", counts: "1\t1\ta.txt\0")
            check("git page: Windows line endings in the first lines", w?.root == "C:/Users/me/repo" && w?.subject == "Fix: a | b" && w?.base == "p1"
                  && w?.files.first?.added == 1, String(describing: w))

            // Not a report: nothing at all, git log failing after the top folder, a top folder that isn't absolute, a log
            // line missing a field, or a path holding the record separator (a fourth part).
            let broken = [GitCommitReport(output: Data()), GitCommitReport(output: Data("/r\n".utf8)),
                          report(root: "repo", names: "", counts: ""),
                          GitCommitReport(output: Data(("/r\nh" + US + "s" + US + "a" + US + "now\np" + RS + RS).utf8)),
                          report(names: "M\0a" + RS + "b\0", counts: "")]
            check("git page: output that isn't a report", broken.allSatisfy { $0 == nil }, String(describing: broken))

            // Cut short: a rename without its new name, or a code without its path, ends the list there; extra numstat
            // lines (or ones naming no listed file) change nothing.
            let cut = report(names: "M\0a\0R100\0old", counts: "1\t0\ta\0" + "9\t9\tnot-listed\0" + "junk\0")
            check("git page: a list cut short keeps what came before", cut?.files.map(\.path) == ["a"] && cut?.added == 1, String(describing: cut?.files))
            check("git page: numstat on its own", GitCommitReport.lineCounts("2\t3\ta\0-\t-\tbin\0" + "0\t0\t\0x\0y\0").mapValues { "\($0.0 ?? -1),\($0.1 ?? -1)" }
                  == ["a": "2,3", "bin": "-1,-1", "y": "0,0"])
        }
        do {
            // The scripts: a hash or path git is given is one sh word, a pathspec taken literally, both a rename's names.
            check("git page: the commit's script quotes its hash", GitCommitReport.script(commit: "x'; rm -rf /").hasPrefix("h='x'\\''; rm -rf /';"))
            let e = GitCommitReport.Entry(path: "it's [a]*.txt", oldPath: "old name.txt", code: "R", added: 1, removed: 0)
            let s = GitPageLine.script(for: e, hash: "abc", base: "def")
            check("git page: a file's script", s == "git diff --no-color --no-ext-diff -M 'def' 'abc' -- ':(literal)it'\\''s [a]*.txt' ':(literal)old name.txt' | head -n 3020", s)
        }
        do {
            // A new file's hunk starts at old 0 and a deleted file's at new 0; "@@ -3 +3 @@" (no count) is a one-line hunk;
            // the headers before the first hunk (rename, mode, index, ---/+++) aren't lines.
            let added = lines("diff --git a/n b/n\nnew file mode 100644\nindex 0000000..e69de29\n--- /dev/null\n+++ b/n\n@@ -0,0 +1,2 @@\n+one\n+two\n")
            check("git page: a new file's lines", added.map(\.kind) == [.hunk, .added, .added] && added.map(\.new) == [nil, 1, 2]
                  && added.allSatisfy { $0.old == nil } && added[2].text == "two", added.description)
            let gone = lines("diff --git a/g b/g\ndeleted file mode 100644\n--- a/g\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-one\n-two\n")
            check("git page: a deleted file's lines", gone.map(\.kind) == [.hunk, .removed, .removed] && gone.map(\.old) == [nil, 1, 2] && gone.allSatisfy { $0.new == nil }, gone.description)
            let one = lines("diff --git a/a b/b\nsimilarity index 90%\nrename from a\nrename to b\nold mode 100644\nnew mode 100755\n--- a/a\n+++ b/b\n@@ -3 +3 @@\n-x\n+y\n")
            check("git page: a renamed file's one-line hunk", one.map(\.kind) == [.hunk, .removed, .added] && one[1].old == 3 && one[2].new == 3, one.description)
            check("git page: a mode change alone has no lines", lines("diff --git a/s b/s\nold mode 100644\nnew mode 100755\n").isEmpty && lines("").isEmpty)
        }
        do {
            // Each hunk numbers from its own header; a removed "-- x" or added "++ y" (lines that look like headers) and an
            // empty context line (" ") are ordinary lines; "\ No newline" is skipped without taking a number.
            let d = lines("--- a/f\n+++ b/f\n@@ -1,3 +1,3 @@ fn a() {\n---- x\n++++ y\n \n\\ No newline at end of file\n same\n@@ -40,2 +41,2 @@ @@ odd\n-p\n+q\n")
            check("git page: hunks, and lines that look like headers", d.map(\.kind) == [.hunk, .removed, .added, .context, .context, .hunk, .removed, .added]
                  && d[1].text == "--- x" && d[2].text == "+++ y" && d[3].text == "" && d[3].old == 2 && d[4].old == 3 && d[4].new == 3
                  && d[6].old == 40 && d[7].new == 41 && d[5].text == "@@ -40,2 +41,2 @@ @@ odd", d.description)

            // A file with Windows line endings: "\r\n" ends the line and isn't kept in it.
            let crlf = lines("diff --git a/w b/w\r\n--- a/w\r\n+++ b/w\r\n@@ -1,2 +1,2 @@\r\n keep\r\n-old\r\n+new\r\n")
            check("git page: Windows line endings", crlf.map(\.text) == ["@@ -1,2 +1,2 @@", "keep", "old", "new"] && crlf[3].new == 2, crlf.description)

            // A form feed or a lone "\r" (an old Mac file, which git takes as one line) is in a line, not the end of one,
            // so the lines after keep their numbers. (These used to split the line, giving extra lines and wrong numbers.)
            let cr = lines("@@ -1,2 +1,2 @@\n+a\rb\rc\n x\u{0C}y\n+z\u{2028}w\n after\n")
            check("git page: a form feed or lone CR stays in its line", cr.map(\.kind) == [.hunk, .added, .context, .added, .context]
                  && cr[1].text == "a\rb\rc" && cr[2].text == "x\u{0C}y" && cr[3].text == "z\u{2028}w" && cr[4].old == 2 && cr[4].new == 4, cr.description)
        }
        do {
            // Binary files: a single note, whether git says "Binary files … differ" or gives a binary patch.
            let note = [GitPageLine(kind: .note, text: "Binary file: no text changes to show.")]
            check("git page: a binary file is a note", lines("diff --git a/i.png b/i.png\nindex 1..2 100644\nBinary files a/i.png and b/i.png differ\n") == note
                  && lines("diff --git a/i b/i\nGIT binary patch\nliteral 5\nMcmZ\n") == note)

            // A conflict's combined diff: two columns, each line added if either has "+", removed if either has "-",
            // and no single old or new number.
            let cc = lines("diff --cc f\n@@@ -1,2 -1,2 +1,3 @@@\n  both\n+ ours\n +theirs\n++merged\n- gone\n -lost\n")
            check("git page: a conflict's combined diff", cc.map(\.kind) == [.hunk, .context, .added, .added, .added, .removed, .removed]
                  && cc.map(\.text) == ["@@@ -1,2 -1,2 +1,3 @@@", "both", "ours", "theirs", "merged", "gone", "lost"]
                  && cc.allSatisfy { $0.old == nil && $0.new == nil }, cc.description)

            // A long diff stops at the limit, with a note saying so (the hunk header counts toward it).
            let long = lines("@@ -1,4000 +1,4000 @@\n" + String(repeating: " x\n", count: 4000))
            check("git page: a long diff is cut at the limit", long.count == GitPageLine.limit + 1 && long.last?.kind == .note
                  && long.last?.text == "Showing the first \(GitPageLine.limit) lines." && long[GitPageLine.limit - 1].new == GitPageLine.limit - 1, "\(long.count)")
        }
        do {
            // A user with the text search: git's -F and -E apply to --author too, so a plain-text search (-F) would take
            // "^Ben Guo <" literally and find nothing. With a user both are extended regexes, the plain text escaped.
            var f = GraphFilter()
            f.user = "Ben Guo"; f.text = "fix (a.b)"
            let s = f.script()
            check("graph filter: a user with plain text, both as extended regexes", s.contains("--author='^Ben Guo <'")
                  && s.contains("--grep='fix \\(a\\.b\\)' -E -i") && !s.contains(" -F"), s)
            f.regex = true; f.matchCase = true; f.text = "fix|feat"
            check("graph filter: a user with a regex search", f.script().contains("--grep='fix|feat' -E") && !f.script().contains("-i"), f.script())
            // A user alone: escaped for an extended regex, which git takes only with -E ("\(" groups in a basic one).
            f = GraphFilter(); f.user = "Jo (Work) O'Neil"
            check("graph filter: a user with brackets and a quote", f.script().contains("--author='^Jo \\(Work\\) O'\\''Neil <' -E")
                  && !f.script().contains("--grep") && !f.keepsAncestry, f.script())
        }
        do {
            // Text is trimmed, quoted for sh, and matched case-sensitively only when asked; a path alone keeps ancestry.
            var f = GraphFilter(); f.text = "  it's done  "; f.matchCase = true
            check("graph filter: text trimmed and quoted", f.script().contains("--grep='it'\\''s done' -F\n") && !f.script().contains("-i"), f.script())
            f = GraphFilter(); f.path = "docs/it's"; f.days = 30
            let p = f.script()
            check("graph filter: a path and a date keep ancestry", f.keepsAncestry && !f.isEmpty && p.hasSuffix("--since='30 days ago' -- 'docs/it'\\''s'")
                  && !p.contains("--topo-order") && !p.contains("-E") && !p.contains("-F"), p)
            check("graph filter: the commit limit", GraphFilter().script(limit: 500).contains("--all --parents --date-order -n 500 "))
            // Text of only spaces searches for nothing (no --grep) but still counts as a filter and reads the history's
            // shape: how it behaves today.
            f = GraphFilter(); f.text = "   "
            check("graph filter: text of only spaces", !f.isEmpty && !f.keepsAncestry && !f.script().contains("--grep") && f.script().contains("--topo-order"), f.script())
        }
        do {
            // What counts as a hash: 4 to 40 hex digits, after trimming, in either case; looked up besides the message search.
            func looksUp(_ t: String) -> Bool { var f = GraphFilter(); f.text = t; return f.script().contains("rev-parse -q --verify") }
            check("graph filter: which searches look up a hash", looksUp("abcd") && looksUp(" DEADBEEF ") && looksUp(String(repeating: "a", count: 40))
                  && !looksUp("abc") && !looksUp(String(repeating: "a", count: 41)) && !looksUp("abc-1234") && !looksUp("fix bug"))
            var f = GraphFilter(); f.text = "c0ffee"; f.branch = "release/1.0"
            let s = f.script()
            check("graph filter: a hash on a branch", s.contains("--verify 'c0ffee^{commit}'") && s.contains("git log 'release/1.0' --parents")
                  && s.hasSuffix("git log 'release/1.0' --topo-order -n \(GraphFilter.topologyLimit) --format='%H %P'"), s)
        }
        do {
            // The script's output split at the mark: none means no shape was read; an empty shape is still read; a root
            // commit has no parents.
            let none = GraphFilter.split(Data("h\nrec\u{1e}".utf8))
            check("graph filter: no shape without the mark", none.topology == nil && none.log == Data("h\nrec\u{1e}".utf8))
            let emptyShape = GraphFilter.split(Data("h\n\u{1d}".utf8))
            check("graph filter: an empty shape", emptyShape.topology?.isEmpty == true && emptyShape.log == Data("h\n".utf8))
            let merge = GraphFilter.split(Data("h\n\u{1d}m a b\na\nb a\n".utf8)).topology ?? []
            check("graph filter: a merge's and a root's parents", merge.map(\.0) == ["m", "a", "b"] && merge.map(\.1) == [["a", "b"], [], ["a"]])
        }
        do {
            // Arranging: what each filter does to the commits' order and parents.
            let c = { (h: String, p: [String], t: Double) in GraphCommit(hash: h, parents: p, author: "a", date: Date(timeIntervalSince1970: t), subject: h, refs: []) }
            // A branch, date or path filter: git already rewrote the parents, so they're kept, even ones not loaded,
            // and git's order stands.
            var f = GraphFilter(); f.branch = "main"
            let kept = f.arrange([c("b", ["a", "z"], 1), c("a", [], 2)])
            check("graph filter: a branch keeps git's order and parents", kept.map(\.hash) == ["b", "a"] && kept[0].parents == ["a", "z"])
            // A user search: no reordering unless something came twice; a shown merge keeps both shown parents in order.
            f = GraphFilter(); f.user = "a"
            let users = f.arrange([c("m", ["p2", "p1"], 1), c("p1", [], 3), c("p2", [], 2)], topology: [("m", ["p2", "p1"]), ("p1", []), ("p2", [])])
            check("graph filter: a user search keeps git's order and a merge's parents", users.map(\.hash) == ["m", "p1", "p2"]
                  && users[0].parents == ["p2", "p1"], "\(users.map(\.parents))")
            // A hidden merge leads to two shown commits: both become parents, each once even when reached twice.
            // d -> m (hidden) -> b, x (hidden) -> b, c.
            let topo: [(String, [String])] = [("d", ["m"]), ("m", ["b", "x"]), ("x", ["b", "c"]), ("c", []), ("b", [])]
            let through = f.arrange([c("d", ["m"], 5), c("c", [], 2), c("b", [], 1)], topology: topo)
            check("graph filter: through a hidden merge, each ancestor once", through[0].parents == ["b", "c"], "\(through.map(\.parents))")
            // At most three: a hidden octopus merge of five shown branches connects to its first three.
            let octo: [(String, [String])] = [("t", ["o"]), ("o", ["p1", "p2", "p3", "p4", "p5"])] + (1...5).map { ("p\($0)", []) }
            let o = f.arrange([c("t", ["o"], 9)] + (1...5).map { c("p\($0)", [], Double($0)) }, topology: octo)
            check("graph filter: at most three ancestors", o[0].parents == ["p1", "p2", "p3"], "\(o[0].parents)")
            // A commit past the shape read (beyond topologyLimit) keeps just its parents that are shown.
            let past = f.arrange([c("n", ["s", "h"], 2), c("s", [], 1)], topology: [("q", [])])
            check("graph filter: a commit outside the shape", past[0].parents == ["s"], "\(past[0].parents)")
        }
        do {
            // Branches and tags: names with slashes kept whole, every remote's HEAD left out (but not a local branch
            // ending in /HEAD), and the current branch with its newline trimmed.
            let r = GraphRefs.parse(Data(("feature/x\n" + RS + "refs/heads/feature/x\nrefs/heads/fix/HEAD\nrefs/heads/main\nrefs/remotes/origin/HEAD\n"
                + "refs/remotes/origin/feature/x\nrefs/remotes/upstream/HEAD\nrefs/remotes/upstream/main\nrefs/tags/release/1.0\nrefs/tags/v2\n").utf8))
            check("graph refs: names with slashes, remotes' HEADs left out", r.current == "feature/x" && r.locals == ["feature/x", "fix/HEAD", "main"]
                  && r.remotes == ["origin/feature/x", "upstream/main"] && r.tags == ["release/1.0", "v2"], String(describing: r))
            // A detached HEAD has no current branch; nothing at all (git failed) is no refs, without a crash.
            let detached = GraphRefs.parse(Data((RS + "refs/heads/main\n").utf8)), nothing = GraphRefs.parse(Data())
            check("graph refs: detached, and no output", detached.current == nil && detached.locals == ["main"]
                  && nothing.current == nil && nothing.locals.isEmpty && nothing.remotes.isEmpty && nothing.tags.isEmpty)
            // A new repository: HEAD names a branch with no commits yet, which isn't in the list (how it is today).
            let unborn = GraphRefs.parse(Data(("main\n" + RS).utf8))
            check("graph refs: a branch with no commits yet", unborn.current == "main" && unborn.locals.isEmpty)
        }

        do {
            // Release History: a line e-d-b-a with a merge (d brought in c, off a), and the branches main hasn't all of.
            let log = "e" + US + "Zoë" + US + "100" + US + "Fifth" + US + "Why it changed,\nin full.\n\nMore.\n" + RS + "\nd" + US + "Al" + US + "90" + US
                + "Merge c" + US + "Co-Authored-By: X <x@y>\n" + RS + "\n"
            let GS = "\u{1d}"
            let h = ReleaseHistory(output: Data((log + GS + "e d\nd b c\nc a\nb a\na\n" + GS + "git@github.com:o/r.git\n" + GS
                + "refs/remotes/origin/HEAD\nrefs/remotes/origin/fix/x\n").utf8))
            check("releases: versions count what a merge brought in", h.releases.map(\.version) == [5, 4]
                  && ReleaseHistory.versions("d b c\nc a\nb a\na\n") == ["a": 1, "b": 2, "d": 4], String(describing: h.releases))
            check("releases: messages, branches and site", h.releases.map(\.summary) == ["Why it changed, in full.", ""]
                  && h.branches == ["main", "fix/x"] && h.web == "https://github.com/o/r", String(describing: h))
            check("releases: the line over them", h.status(branch: "fix/x", built: "d") == "2 releases · running 0.1.4 (d) · 1 newer"
                  && ReleaseHistory(output: Data()).status(branch: "fix/x", built: nil) == "Nothing on fix/x that main hasn't got.")
        }
    }
}
