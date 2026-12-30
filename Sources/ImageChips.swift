import AppKit

// Images pasted into Claude Code. "[Image #N]" stays as text where it's typed; the image itself shows where Claude
// Code lists a sent prompt's attachments ("⎿  [Image #8]" under the prompt), and, while a prompt is being written,
// above its input box. Clicking one opens it in a small popup; clicking the popup opens the file. Claude Code keeps
// each image pasted into a session as /tmp/claude-<uid>/<cwd, non-alphanumerics as "-">/<session>/images/<N>.<png,
// jpg, gif or webp>, the session named in ~/.claude/sessions/<pid>.json (a new session has no transcript until its
// first prompt, so the newest transcript in ~/.claude/projects/<same>/ is only a fallback: it's often another
// Claude's). It writes that file just after showing "[Image #N]" (and rewrites it when the prompt is sent), so a
// lookup that misses is retried for a while, redrawing even when nothing else changes. An image pasted here is also
// kept from the clipboard and matched to the next new "[Image #N]", shown until Claude's file is found.

/// Finds the image behind each "[Image #N]".
enum ClaudeImages {
    struct Found {
        let image: NSImage
        /// The file Claude Code saved it as; nil when only the clipboard copy is known.
        let url: URL?
        /// When Claude Code wrote it: a resumed session's new "1.png" replaces the old one under the same name.
        var modified = Date.distantPast
        var displayNumber: Int?
    }

    /// Files found, and when last looked at again (a resumed session reuses numbers, so a found file can be replaced).
    private static var found: [String: (found: Found, checked: Date)] = [:]
    /// Clipboard copies of images pasted here, by "session|N": used until Claude Code's file is there.
    private static var pasted: [String: NSImage] = [:]
    /// Lookups that came up empty: when first and last tried (Claude may still be writing the file).
    private static var missing: [String: (first: Date, last: Date)] = [:]
    /// Each Claude process's session, re-read every couple of seconds (/clear and /resume change it).
    private static var sessions: [pid_t: (id: String?, checked: Date)] = [:]

    static func slug(_ cwd: String) -> String {
        String(String.UnicodeScalarView(cwd.unicodeScalars.map { $0.isASCII && CharacterSet.alphanumerics.contains($0) ? $0 : "-" }))
    }

    /// The session of the Claude running as `pid`: from its session file, else the newest transcript in `cwd`.
    private static func session(_ pid: pid_t, cwd: String) -> String? {
        if let s = sessions[pid], Date().timeIntervalSince(s.checked) < 2 { return s.id }
        let fm = FileManager.default
        var id: String?
        if let data = fm.contents(atPath: NSHomeDirectory() + "/.claude/sessions/\(pid).json"),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            id = json["sessionId"] as? String
        }
        if id == nil {
            let dir = NSHomeDirectory() + "/.claude/projects/" + slug(cwd)
            let newest = ((try? fm.contentsOfDirectory(atPath: dir)) ?? [])
                .filter { $0.hasSuffix(".jsonl") }
                .map { ($0, (try? fm.attributesOfItem(atPath: dir + "/" + $0)[.modificationDate] as? Date) ?? .distantPast) }
                .max { $0.1 < $1.1 }
            id = newest.map { String($0.0.dropLast(6)) }
        }
        sessions[pid] = (id, Date())
        return id
    }

    /// Claude Code's file for image `n`, else the clipboard copy pasted here. `retry` is set while a miss is new
    /// enough that the file may still be on its way (the caller redraws soon to look again).
    static func lookup(_ n: Int, pid: pid_t, cwd: String, retry: inout Bool) -> Found? {
        guard let s = session(pid, cwd: cwd) else { return nil }
        let key = "\(s)|\(n)"
        let now = Date()
        if let f = found[key], now.timeIntervalSince(f.checked) < 1 { return f.found }
        let fallback = pasted[key].map { Found(image: $0, url: nil) }
        if let m = missing[key], now.timeIntervalSince(m.last) < 0.25 {
            if now.timeIntervalSince(m.first) < 10 { retry = true }
            return fallback
        }
        let dir = "/private/tmp/claude-\(getuid())/\(slug(cwd))/\(s)/images/"
        let newest = ImageTokens.newestFile(n, in: dir)
        if let f = found[key], let newest, f.found.url?.path == newest.path, f.found.modified == newest.modified {
            found[key] = (f.found, now)
            return f.found
        }
        guard let file = newest, let image = NSImage(contentsOfFile: file.path) else {
            if let f = found[key] { return f.found }
            let first = missing[key]?.first ?? now
            missing[key] = (first, now)
            if now.timeIntervalSince(first) < 10 { retry = true }
            return fallback
        }
        let f = Found(image: image, url: URL(fileURLWithPath: file.path), modified: file.modified)
        found[key] = (f, now)
        missing[key] = nil
        pasted[key] = nil
        return f
    }

    /// An image pasted here, shown until (or instead of) Claude Code's own copy.
    static func remember(_ image: NSImage, as n: Int, pid: pid_t, cwd: String) {
        guard let s = session(pid, cwd: cwd) else { return }
        pasted["\(s)|\(n)"] = image
    }
}

/// Per terminal: the thumbnails drawn this frame, the one hovered, and the one open in a popup.
final class ImageChipState {
    var chips: [(rect: CGRect, n: Int, found: ClaudeImages.Found)] = []
    /// This frame's groups of images and the space each may use (`bottom`: kept to the bottom of it).
    var strips: [(images: [(n: Int, found: ClaudeImages.Found)], area: CGRect, bottom: Bool)] = []
    /// "[Image #N]" text under a thumbnail, by line: left undrawn.
    var hidden: [Int: [Range<Int>]] = [:]
    var hover: Int?
    /// The image shown in a popup (clicked), and where that popup was drawn.
    var popup: Int?
    var popupRect: CGRect = .null
    /// Images pasted here, oldest first (several files at once, in order), each waiting for its "[Image #N]" to appear.
    var pending: [(image: NSImage, at: Date)] = []
    /// Numbers already on screen, so a new one can be matched to `pending`.
    var seen: Set<Int> = []
    var codexDraft: [Int: NSImage] = [:]
    var codexSent: [String: (n: Int, found: ClaudeImages.Found)] = [:]
    var nextSentID = -1
    /// A redraw is coming to look again for images not found yet.
    var retryScheduled = false
    /// The room each strip's been given above it so far (it grows into it, the text above moving up), by strip, and
    /// this frame's lifts (ImageTokens.Lift) for drawing the text.
    var grown: [String: CGFloat] = [:]
    var lifts: [ImageTokens.Lift] = []
    var growing: Timer?
}

extension TerminalView {
    /// Remembers the clipboard's image as it's pasted into Claude Code.
    func notePastedImage(_ pb: NSPasteboard) {
        // Files (copied in Finder): each image file's contents. NSImage(pasteboard:) would give the file's icon.
        let images: [NSImage]
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            images = urls.filter { ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"].contains($0.pathExtension.lowercased()) }
                .compactMap { NSImage(contentsOf: $0) }
        } else {
            images = NSImage(pasteboard: pb).map { [$0] } ?? []
        }
        let now = Date()
        imageChipState.pending += images.map { ($0, now) }
    }

    /// "[Image #N]" runs on a line: (start column, length, N).
    private func imageTokens(_ line: Line) -> [(Int, Int, Int)] {
        let c = line.cells
        let word = Array("Image #".unicodeScalars.map(\.value))
        var out: [(Int, Int, Int)] = []
        var i = 0
        while i < c.count {
            guard c[i].ch == 0x5B, i + 1 + word.count < c.count else { i += 1; continue }
            var ok = true
            // Claude Code skips over cells that are already blank, so its "space" can be an empty cell.
            for (k, w) in word.enumerated() where w == 0x20 ? !Self.isSpace(c[i + 1 + k].ch) : c[i + 1 + k].ch != w {
                ok = false; break
            }
            var j = i + 1 + word.count
            var n = 0
            while ok, j < c.count, c[j].ch >= 0x30, c[j].ch <= 0x39, n < 100_000 { n = n * 10 + Int(c[j].ch - 0x30); j += 1 }
            if ok, j > i + 1 + word.count, j < c.count, c[j].ch == 0x5D {
                out.append((i, j - i + 1, n))
                i = j + 1
            } else {
                i += 1
            }
        }
        return out
    }

    /// Blank in Claude Code's output, which lays out with no-break spaces.
    private static func isSpace(_ ch: UInt32) -> Bool { ch == 0 || ch == 0x20 || ch == 0xA0 }

    /// "⎿  [Image #8] [Image #9]": a sent prompt's attachments, as Claude Code lists them under it. Nil for any
    /// other line (inline mentions stay text).
    private func attachmentTokens(_ line: Line) -> [(Int, Int, Int)]? {
        let c = line.cells
        guard let mark = c.firstIndex(where: { !Self.isSpace($0.ch) }), c[mark].ch == 0x23BF else { return nil }
        let tokens = imageTokens(line)
        guard !tokens.isEmpty else { return nil }
        var covered = Set<Int>()
        for (start, len, _) in tokens { covered.formUnion(start..<(start + len)) }
        for x in (mark + 1)..<max(mark + 1, line.trimmedLength) where !covered.contains(x) && !Self.isSpace(c[x].ch) {
            return nil
        }
        return tokens
    }

    /// Blank screen rows next to row `r` (below when `down`, else above), at most `limit`: room for a taller thumbnail.
    private func blankRows(from r: Int, down: Bool, limit: Int) -> Int {
        var k = 0
        while k < limit {
            let i = down ? r + 1 + k : r - 1 - k
            guard rowMap.indices.contains(i), rowMap[i] >= 0 else { break }
            if let l = terminal.line(abs: rowMap[i]), l.cells.contains(where: { !Self.isSpace($0.ch) || $0.bg != 0 }) { break }
            k += 1
        }
        return k
    }

    /// Sent Codex messages keep the labels inline. Put the thumbnails on
    /// the blank foot below the message, without covering adjacent text.
    private func layoutCodexPictures() {
        let st = imageChipState
        guard let tracker = promptChanges?.tracker, let top = rowMap.first(where: { $0 >= 0 }),
              let bottom = rowMap.last(where: { $0 >= 0 }) else { return }
        let bands = terminal.promptBands(from: top, through: bottom, codex: true)
        let draft = terminal.codexInputRows()
        var visible = Set<String>()
        for b in bands {
            guard b.first != draft.map({ $0.lowerBound - 1 }), b.first < b.last,
                  let r = rowMap.firstIndex(of: b.last), terminal.line(abs: b.last)?.text().isEmpty == true else { continue }
            let rows = b.first..<b.last
            let numbers = rows.flatMap { a in terminal.line(abs: a).map { ImageTokens.tokens($0).map(\.number) } ?? [] }
            guard !numbers.isEmpty else { continue }
            let text = rows.compactMap { terminal.line(abs: $0)?.text(from: 2) }.joined()
            guard let (id, pictures) = tracker.codexPictures(for: text) else { continue }
            var images: [(n: Int, found: ClaudeImages.Found)] = []
            for n in Set(numbers).sorted() where n > 0 && n <= pictures.count {
                let key = "\(id)/\(n)"
                visible.insert(key)
                if st.codexSent[key] == nil {
                    let image: NSImage?
                    switch pictures[n - 1] {
                    case .data(let data): image = NSImage(data: data)
                    case .file(let path): image = NSImage(contentsOfFile: path)
                    }
                    guard let image else { continue }
                    // Popup IDs must stay distinct even when two prompts both say #1.
                    st.codexSent[key] = (st.nextSentID, ClaudeImages.Found(image: image, url: nil, displayNumber: n))
                    st.nextSentID -= 1
                }
                if let item = st.codexSent[key] { images.append(item) }
            }
            guard !images.isEmpty else { continue }
            let x = padX + 2 * fonts.cellW
            let height = CGFloat(1 + blankRows(from: r, down: true, limit: 1)) * fonts.cellH - 6
            st.strips.append((images, CGRect(x: x, y: rowY(r) + 3, width: bounds.width - x - padX, height: height), false))
        }
        st.codexSent = st.codexSent.filter { visible.contains($0.key) }
    }

    /// Before the text is drawn: which images show where, and which "[Image #N]" text they replace (left undrawn,
    /// see `drawCells`). An attachment line's images, and those of the lines right after it (Claude Code lists each
    /// image on its own "⎿" line), share the run's rows and the blank rows below; the prompt being written shows its
    /// images in the blank rows above its input box.
    func layoutImageChips() {
        let st = imageChipState
        st.strips = []
        st.hidden = [:]
        st.lifts = []
        guard remote == nil, let pid = pty?.foregroundPID, let cwd = PTYProcess.directory(of: pid) else { return }
        if agent?.kind == .codex { layoutCodexPictures() }
        else { st.codexSent.removeAll() }
        var onScreen: Set<Int> = []
        // Pastes still waiting after 10 s never got a number of their own.
        st.pending.removeAll { Date().timeIntervalSince($0.at) > 10 }
        var retry = false
        defer {
            if retry && !st.retryScheduled {
                st.retryScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.imageChipState.retryScheduled = false
                    self?.needsDisplay = true
                }
            }
        }
        /// `pasted`: a number in the prompt being written, where a new paste's number appears.
        func image(_ n: Int, pasted: Bool = false) -> ClaudeImages.Found? {
            if agent?.kind == .codex {
                guard pasted else { return nil }
                if st.codexDraft[n] == nil, !st.pending.isEmpty { st.codexDraft[n] = st.pending.removeFirst().image }
                return st.codexDraft[n].map { ClaudeImages.Found(image: $0, url: nil) }
            }
            // A number not seen before, after a paste here: the oldest pasted image still waiting.
            if pasted, !st.seen.contains(n), !st.pending.isEmpty {
                ClaudeImages.remember(st.pending.removeFirst().image, as: n, pid: pid, cwd: cwd)
                st.seen.insert(n)
            }
            return ClaudeImages.lookup(n, pid: pid, cwd: cwd, retry: &retry)
        }
        let block = terminal.currentBlock
        let boxRows = block.flatMap { terminal.agentInputRows($0) }
        let boxTop = block.flatMap { terminal.agentInputBoxTop($0) }
        var inBox: [Int] = []
        var run: (row: Int, x: CGFloat, images: [(n: Int, found: ClaudeImages.Found)], rows: Int)?
        func endRun() {
            guard let g = run else { return }
            run = nil
            let rows = g.rows + blankRows(from: g.row + g.rows - 1, down: true, limit: 3)
            st.strips.append((g.images, CGRect(x: g.x, y: rowY(g.row) + 2, width: bounds.width - g.x - padX,
                                               height: CGFloat(rows) * fonts.cellH - 6), false))
        }
        for (r, abs) in rowMap.enumerated() {
            guard abs >= 0, let line = terminal.line(abs: abs) else { endRun(); continue }
            let tokens = imageTokens(line)
            tokens.forEach { onScreen.insert($0.2) }
            if let rows = boxRows, rows.contains(abs) {
                endRun()
                for t in tokens where !inBox.contains(t.2) { inBox.append(t.2) }
                continue
            }
            guard let attached = attachmentTokens(line) else { endRun(); continue }
            let found = attached.compactMap { t in image(t.2).map { (t, $0) } }
            guard let first = found.first else { endRun(); continue }
            for (t, _) in found { st.hidden[abs, default: []].append(t.0..<(t.0 + t.1)) }
            let x = padX + CGFloat(first.0.0) * fonts.cellW
            if var g = run, g.row + g.rows == r {
                g.images += found.map { ($0.0.2, $0.1) }.filter { new in !g.images.contains { $0.n == new.0 } }
                g.rows += 1
                run = g
            } else {
                endRun()
                run = (r, x, found.map { ($0.0.2, $0.1) }, 1)
            }
        }
        endRun()
        if let top = boxTop, let r = rowMap.firstIndex(of: top) {
            let images = inBox.compactMap { n in image(n, pasted: true).map { (n, $0) } }
            if !images.isEmpty {
                let blank = blankRows(from: r, down: false, limit: 3)
                let rows = agent?.kind == .codex ? blank : max(1, blank)
                if rows > 0 {
                    let height = CGFloat(rows) * fonts.cellH - 6
                    let x = padX + fonts.cellW * 2
                    st.strips.append((images, CGRect(x: x, y: rowY(r) - height - 3, width: bounds.width - x - padX, height: height), true))
                }
            }
        }
        if !st.codexDraft.isEmpty, let boxRows {
            // Scrolling can clip the line containing the image while the
            // first line of the draft is still visible. Keep it until deleted.
            let attached = terminal.imageNumbers(in: boxRows)
            st.codexDraft = st.codexDraft.filter { attached.contains($0.key) }
        }
        st.seen.formUnion(onScreen)
        // Codex scrolls its own viewport. Growing a strip pushes rows off the
        // top that the program still considers visible, and moves the text
        // again as the strip enters or leaves. Keep previews in reserved rows.
        if agent?.kind == .codex { st.grown.removeAll() }
        else { growStrips() }
    }

    /// Each strip grows to about three times the room the blank rows give it (ImageTokens.grownHeight), the text above
    /// it moving up to make room, easing there over a few frames.
    private func growStrips() {
        let st = imageChipState
        var lifts: [ImageTokens.Lift] = []
        var keys = Set<String>()
        var moving = false
        for strip in st.strips {
            guard let first = strip.images.first else { lifts.append(.init(top: Double(strip.area.minY), by: 0)); continue }
            let key = (strip.bottom ? "box." : "sent.") + String(first.n)
            keys.insert(key)
            let tallest = strip.images.map { $0.found.image.size.height }.max() ?? strip.area.height
            let target = CGFloat(ImageTokens.grownHeight(available: Double(strip.area.height), cell: Double(fonts.cellH),
                                                         tallest: Double(tallest), view: Double(bounds.height))) - strip.area.height
            var shown = st.grown[key] ?? 0
            if abs(target - shown) < 1 { shown = target } else { shown += (target - shown) * 0.3; moving = true }
            st.grown[key] = shown
            lifts.append(.init(top: Double(strip.area.minY), by: Double(shown)))
        }
        st.grown = st.grown.filter { keys.contains($0.key) }
        st.lifts = lifts.filter { $0.by > 0.5 }
        // Each strip moved up by the strips below it, and taller by its own growth.
        st.strips = st.strips.enumerated().map { i, strip in
            let by = CGFloat(lifts[i].by), shift = CGFloat(ImageTokens.stripShift(top: lifts[i].top, st.lifts))
            var a = strip.area
            a.origin.y -= by + shift
            a.size.height += by
            return (strip.images, a, strip.bottom)
        }
        if moving, st.growing == nil {
            st.growing = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: false) { [weak self] _ in
                self?.imageChipState.growing = nil
                self?.needsDisplay = true
            }
        }
    }

    /// Where a point drawn at `y` is among the terminal's rows, the text above a grown strip having moved up.
    func unliftedY(_ y: CGFloat) -> CGFloat {
        let st = imageChipState
        guard !st.lifts.isEmpty else { return y }
        return ImageTokens.unlift(Double(y), st.lifts).map { CGFloat($0) } ?? y
    }

    /// The thumbnails laid out by `layoutImageChips`, drawn over the text.
    func drawImageChips(_ ctx: CGContext) {
        let st = imageChipState
        st.chips = []
        let th = palette.theme
        for strip in st.strips {
            for (rect, n, f) in Self.wrap(strip.images, in: strip.area, bottom: strip.bottom, minHeight: fonts.cellH - 6) {
                drawThumb(rect, n: f.displayNumber ?? n, image: f.image, hovered: st.hover == n, open: st.popup == n, th: th, ctx)
                st.chips.append((rect, n, f))
            }
        }
        if let n = st.popup, !st.chips.contains(where: { $0.n == n }) { st.popup = nil }
    }

    /// Thumbnails in rows across `area`: all one height, as tall as fits (wrapping onto more rows when there are many)
    /// but no taller than the largest image, each keeping its shape within limits. A smaller image sits at its own
    /// size in its tile (see `drawThumb`). At the top of the area, or the bottom.
    private static func wrap(_ images: [(n: Int, found: ClaudeImages.Found)], in area: CGRect, bottom: Bool,
                             minHeight: CGFloat) -> [(CGRect, Int, ClaudeImages.Found)] {
        guard !images.isEmpty, area.width > 20 else { return [] }
        let gap: CGFloat = 6
        let shapes = images.map { item -> (size: CGSize, natural: CGFloat) in
            let s = item.found.image.size
            return (s, s.width > 0 && s.height > 0 ? s.height : area.height)
        }
        let tallest = shapes.map { max($0.natural, minHeight) }.max() ?? area.height
        /// Rows of (index, size) at height `h`.
        func lines(_ h: CGFloat) -> [[(Int, CGSize)]] {
            var out: [[(Int, CGSize)]] = [[]]
            var x: CGFloat = 0
            let ih = min(h, tallest)
            for (i, shape) in shapes.enumerated() {
                let size = CGSize(width: ImageTokens.thumbnailWidth(shape.size.width, shape.size.height, at: ih), height: ih)
                if x > 0, x + size.width > area.width { out.append([]); x = 0 }
                out[out.count - 1].append((i, size))
                x += size.width + gap
            }
            return out
        }
        var h = area.height
        var rows = lines(h)
        while h > minHeight, CGFloat(rows.count) * h + CGFloat(rows.count - 1) * gap > area.height {
            h = max(minHeight, h - 2)
            rows = lines(h)
        }
        let total = rows.reduce(CGFloat(0)) { $0 + ($1.map(\.1.height).max() ?? 0) } + CGFloat(rows.count - 1) * gap
        var y = bottom ? area.maxY - total : area.minY
        var out: [(CGRect, Int, ClaudeImages.Found)] = []
        for row in rows {
            var x = area.minX
            let rowH = row.map(\.1.height).max() ?? 0
            for (i, size) in row {
                let rect = CGRect(x: x, y: bottom ? y + rowH - size.height : y, width: size.width, height: size.height)
                out.append((rect, images[i].n, images[i].found))
                x = rect.maxX + gap
            }
            y += rowH + gap
        }
        return out
    }

    /// A thumbnail with rounded corners, a hairline border (the accent while hovered or open) and its number.
    private func drawThumb(_ rect: CGRect, n: Int, image: NSImage, hovered: Bool, open: Bool, th: Theme, _ ctx: CGContext) {
        let rect = ctx.pixelAligned(rect)
        let path = CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.saveGState()
        ctx.setFillColor(th.background.mix(th.foreground, 0.06).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.clip()
        let s = image.size
        if s.width > 0, s.height > 0 {
            // Filling the tile, unless that would enlarge it: then whole, at most its own size, centered.
            let fill = max(rect.width / s.width, rect.height / s.height)
            let scale = fill <= 1 ? fill : min(1, rect.width / s.width, rect.height / s.height)
            let w = s.width * scale, h = s.height * scale
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            image.draw(in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h), from: .zero, operation: .sourceOver,
                       fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            NSGraphicsContext.restoreGraphicsState()
        }
        // "#N" in the corner, when there's room.
        if rect.height >= 18 {
            let label = NSAttributedString(string: "#\(n)", attributes: [.font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
                                                                        .foregroundColor: NSColor.white])
            let ls = label.size()
            let tag = CGRect(x: rect.minX + 3, y: rect.maxY - ls.height - 4, width: ls.width + 8, height: ls.height + 1)
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.55).cgColor)
            ctx.addPath(CGPath(roundedRect: tag, cornerWidth: 3, cornerHeight: 3, transform: nil))
            ctx.fillPath()
            drawLabel(label, at: CGPoint(x: tag.minX + 4, y: tag.minY + 0.5), ctx)
        }
        ctx.restoreGState()
        ctx.setStrokeColor((hovered || open ? th.accent : th.foreground.withAlphaComponent(0.25)).cgColor)
        ctx.strokeInside(rect, radius: 4, width: hovered || open ? 1.5 : 1)
    }

    /// The clicked image, larger, in a card above its thumbnail (below when there's no room).
    func drawImagePreview(_ ctx: CGContext) {
        let st = imageChipState
        st.popupRect = .null
        guard let n = st.popup, let chip = st.chips.first(where: { $0.n == n }) else { return }
        let th = palette.theme
        let s = chip.found.image.size
        guard s.width > 0, s.height > 0 else { return }
        let maxW = min(420, bounds.width - 24), maxH = min(300, bounds.height * 0.55)
        let scale = min(maxW / s.width, maxH / s.height, 2)
        let iw = (s.width * scale).rounded(), ih = (s.height * scale).rounded()
        let pad: CGFloat = 6, caption: CGFloat = 18
        // The caption sets a minimum width, so a tall, narrow image doesn't leave it hanging off the card.
        let px = chip.found.image.representations.first.map { "\($0.pixelsWide) × \($0.pixelsHigh)" } ?? ""
        let label = NSAttributedString(string: "Image #\(chip.found.displayNumber ?? n)" + (px.isEmpty ? "" : "  ·  \(px)") + "  ·  click to open",
                                       attributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium), .foregroundColor: th.dimText])
        let w = max(iw, ceil(label.size().width) + 2) + pad * 2, h = ih + pad * 2 + caption
        var y = chip.rect.minY - h - 6
        if y < 4 { y = chip.rect.maxY + 6 }
        let x = max(8, min(chip.rect.minX, bounds.width - w - 8))
        let card = ctx.pixelAligned(CGRect(x: x, y: y, width: w, height: h))
        st.popupRect = card
        let path = CGPath(roundedRect: card, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 4), blur: 14, color: NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.setFillColor(th.background.mix(th.foreground, th.isDark ? 0.07 : 0.03).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.setStrokeColor(th.border.cgColor)
        ctx.strokeInside(card, radius: 8)
        let imageRect = ctx.pixelAligned(CGRect(x: card.midX - iw / 2, y: card.minY + pad, width: iw, height: ih))
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: imageRect, cornerWidth: 5, cornerHeight: 5, transform: nil))
        ctx.clip()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        chip.found.image.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                              hints: [.interpolation: NSImageInterpolation.high.rawValue])
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
        drawLabel(label, at: CGPoint(x: card.minX + pad + 1, y: imageRect.maxY + 3), ctx)
    }

    func imageChip(at p: NSPoint) -> (rect: CGRect, n: Int, found: ClaudeImages.Found)? {
        imageChipState.chips.first { $0.rect.contains(p) }
    }

    /// A click on a thumbnail opens (or closes) its popup; on the popup, opens the image; anywhere else, closes the
    /// popup. Returns whether the click was used up.
    func handleImageClick(at p: NSPoint) -> Bool {
        let st = imageChipState
        if st.popupRect.contains(p), let n = st.popup, let chip = st.chips.first(where: { $0.n == n }) {
            openImageChip(chip)
            return true
        }
        if let chip = imageChip(at: p) {
            st.popup = st.popup == chip.n ? nil : chip.n
            needsDisplay = true
            return true
        }
        if st.popup != nil {
            st.popup = nil
            needsDisplay = true
        }
        return false
    }

    /// Opens an image in the default viewer (Claude Code's saved copy, or the pasted one written out).
    func openImageChip(_ chip: (rect: CGRect, n: Int, found: ClaudeImages.Found)) {
        if let url = chip.found.url { NSWorkspace.shared.open(url); return }
        guard let tiff = chip.found.image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("solanum-image-\(chip.n)-\(UUID().uuidString.prefix(6)).png")
        if (try? png.write(to: url)) != nil { NSWorkspace.shared.open(url) }
    }
}
