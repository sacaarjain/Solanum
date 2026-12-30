import AppKit

extension TerminalView {
    // MARK: - Keyboard

    /// While the chat shows, the box to type in, given the focus: keys and the Edit menu's commands that reach the
    /// pane (it has the focus behind the chat) go there rather than to the terminal underneath.
    var chatBox: ChatInputView? {
        guard chatShown, let box = chat?.view.input else { return nil }
        if window?.firstResponder !== box { window?.makeFirstResponder(box) }
        return box
    }

    override func keyDown(with event: NSEvent) {
        if let box = chatBox { return box.keyDown(with: event) }
        lastKeyAt = Date()
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let plainMods = mods.intersection([.command, .control, .option, .shift])
        let escape = event.keyCode == 53
        if agent?.kind == .codex, plainMods.isEmpty, !hasMarkedText(),
           escape || event.keyCode == 36 || event.keyCode == 76,
           terminal.codexTranscriptMode != nil {
            // The advertised key belongs to Codex even with a local selection.
            // Keep a fling from immediately scrolling it away again.
            scrollAccum = 0
            ignoreScrollMomentum = true
            selection = nil
        } else if escape && mods.isEmpty {
            if selectedBlock != nil || selectedTurnLine != nil || selection != nil {
                selectedBlock = nil
                selectedTurnLine = nil
                selection = nil
                needsDisplay = true
                return
            }
        }
        // The arrows in the text being typed, as in a document: ⇧ selects (⌥ a word, ⌘ to the end), and with text
        // selected ← and → go to its start or end.
        if (123...126).contains(event.keyCode), !plainMods.contains(.control) {
            if plainMods.contains(.shift), selectInput(key: event.keyCode, word: plainMods.contains(.option), toEnd: plainMods.contains(.command)) {
                return
            }
            if plainMods.isEmpty, selection != nil, collapseInputSelection(key: event.keyCode) { return }
            // At the start of the composer Codex turns Left into a second session browser.
            // Leave the full width to the conversation. Selection and IME handling take priority.
            if event.keyCode == 123, plainMods.isEmpty, !hasMarkedText(),
               terminal.atCodexPromptStart, pty?.foregroundAgent == .codex { return }
        }
        // Delete / forward delete with text selected in the line being edited removes the selection, with ⌘ or ⌥
        // too (as in a text field), rather than the line or word they delete otherwise.
        if (event.keyCode == 51 || event.keyCode == 117) && plainMods.subtracting([.command, .option]).isEmpty
            && selection != nil && deleteSelectedInput() { return }
        // ⌃V is Claude Code's own image paste (it reads the clipboard itself): keep a copy for the thumbnail, as ⌘V does.
        if event.keyCode == 9 && plainMods == .control && (pty?.foregroundIsClaudeCode == true || pty?.foregroundAgent == .codex)
            && NSPasteboard.general.availableType(from: [.png, .tiff, .fileURL]) != nil {
            notePastedImage(.general)
        }
        // ⌃H opens searchable command history at a shell prompt (full-screen programs still get ⌃H).
        if event.keyCode == 4 && plainMods == .control && canShowHistory {
            showHistory(nil)
            return
        }
        // Shift+PageUp/PageDown/Home/End scroll the view instead of going to the shell.
        if mods == .shift && !terminal.usingAlt {
            switch event.keyCode {
            case 116: smoothScroll(to: scrollOffset + terminal.rows - 1); return
            case 121: smoothScroll(to: scrollOffset - (terminal.rows - 1)); return
            case 115: computeRowMap(); smoothScroll(to: maxScrollOffset); return
            case 119: smoothScroll(to: 0); return
            default: break
            }
        }
        // Text goes through the input method, so Chinese, Japanese and Korean input and dead keys (⌥E E → é) compose:
        // what it types comes back through insertText, and keys it doesn't use through doCommand.
        // Not a held key's repeats, unless composing: the input method makes holding a letter offer accents instead of
        // repeating it, and holding j in vim or less has to repeat.
        if hasMarkedText() || (typesText(event) && !event.isARepeat) {
            keyEventForInput = event
            interpretKeyEvents([event])
            keyEventForInput = nil
            return
        }
        guard let bytes = encodeKey(event) else {
            super.keyDown(with: event)
            return
        }
        typed(bytes, prints: plainMods.subtracting([.shift, .option]).isEmpty)
    }

    /// Bytes from a key: replaces text selected in the line being edited when it's printable, then goes to the program.
    func typed(_ bytes: [UInt8], prints printable: Bool) {
        guard !bytes.isEmpty else { return }
        // Not while a selection's being removed: its cursor move is the pending one, and what's typed waits for it.
        if afterSelectionDeleted == nil { cancelPendingClick() }
        // Typing over text selected in the line being edited replaces it, as in a text field: anything that prints,
        // space included. Control characters, arrows and the like (they start below a space) go through as usual.
        let prints = printable && bytes[0] >= 0x20 && bytes[0] != 0x7F
        if let waiting = afterSelectionDeleted {
            // Keys typed while a selection is still going follow it, in order.
            afterSelectionDeleted = waiting + [{ [weak self] in self?.send(bytes) }]
        } else if prints, selection != nil, deleteSelectedInput(then: { [weak self] in self?.send(bytes) }) {
            // Sent once the selection has gone.
        } else {
            send(bytes)
        }
        if scrollOffset != 0 { scrollOffset = 0 }
        selectedBlock = nil
        selectedTurnLine = nil
        NSCursor.setHiddenUntilMouseMoves(true)
        resetBlink()
        redrawChanges()
    }

    /// Keys that type text rather than move, delete or control: no ⌘ or ⌃, not a function key, and not ⌥ acting as Meta.
    private func typesText(_ e: NSEvent) -> Bool {
        let m = e.modifierFlags
        guard !m.contains(.command), !m.contains(.control), !Self.functionKeyCodes.contains(e.keyCode) else { return false }
        return !optionIsMeta(e)
    }

    /// Arrows, Home/End, Page Up/Down, delete, return, enter, tab, escape and F1–F12.
    private static let functionKeyCodes: Set<UInt16> = [123, 124, 125, 126, 115, 119, 116, 121, 117, 51, 36, 76, 48, 53,
                                                        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]

    /// Whether ⌥ in this key acts as Meta (sends Esc first): it's a ⌥ key set to (Settings › Shortcuts), and the
    /// layout doesn't put a plain ASCII character there. German, French and other layouts type @ [ ] { } | ~ with ⌥,
    /// and those are typed; US ⌥ characters (å ∫ ç…) and dead keys aren't ASCII, so they stay Meta.
    func optionIsMeta(_ e: NSEvent) -> Bool {
        let m = e.modifierFlags
        guard m.contains(.option) else { return false }
        let left = m.rawValue & 0x20 != 0, right = m.rawValue & 0x40 != 0  // NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK
        switch Config.shared.optionAsMeta {
        case "off": return false
        case "left": if !left { return false }
        case "right": if !right { return false }
        default: break
        }
        if !m.contains(.control), let v = e.characters?.unicodeScalars.first?.value, e.characters?.unicodeScalars.count == 1,
           v > 0x20, v < 0x7F { return false }
        return true
    }

    func encodeKey(_ e: NSEvent) -> [UInt8]? {
        let m = e.modifierFlags
        let shift = m.contains(.shift), ctrl = m.contains(.control), opt = m.contains(.option), cmd = m.contains(.command)
        let mod = 1 + (shift ? 1 : 0) + (opt ? 2 : 0) + (ctrl ? 4 : 0)
        let appCursor = terminal.appCursorKeys
        func csi(_ s: String) -> [UInt8] { Array(("\u{1b}[" + s).utf8) }
        func ss3(_ s: String) -> [UInt8] { Array(("\u{1b}O" + s).utf8) }

        func arrow(_ c: String) -> [UInt8]? {
            if cmd {
                if c == "D" { return [0x01] }   // ⌘← start of line
                if c == "C" { return [0x05] }   // ⌘→ end of line
                return nil
            }
            if opt && !shift && !ctrl {
                if c == "D" { return [0x1B, 0x62] } // ⌥← word back
                if c == "C" { return [0x1B, 0x66] } // ⌥→ word forward
            }
            if mod > 1 { return csi("1;\(mod)\(c)") }
            return appCursor ? ss3(c) : csi(c)
        }
        func tilde(_ n: Int) -> [UInt8] { mod > 1 ? csi("\(n);\(mod)~") : csi("\(n)~") }
        func fkey(_ c: String) -> [UInt8] { mod > 1 ? csi("1;\(mod)\(c)") : ss3(c) }

        switch e.keyCode {
        case 123: return arrow("D")
        case 124: return arrow("C")
        case 125: return arrow("B")
        case 126: return arrow("A")
        case 115: return cmd ? nil : (mod > 1 ? csi("1;\(mod)H") : (appCursor ? ss3("H") : csi("H")))
        case 119: return cmd ? nil : (mod > 1 ? csi("1;\(mod)F") : (appCursor ? ss3("F") : csi("F")))
        case 116: return tilde(5)
        case 121: return tilde(6)
        case 117: return cmd ? [0x0B] : tilde(3)         // forward delete; ⌘⌦ kills to end of line
        case 51:                                          // backspace
            if cmd { return [0x15] }
            if opt { return [0x1B, 0x7F] }
            if ctrl { return [0x08] }
            return [0x7F]
        case 36, 76:                                      // return / enter
            if cmd { return nil }
            // Both editors accept Ctrl-J for a newline. Plain Return submits.
            if shift && !opt && !ctrl && (agent?.kind == .claude || pty?.foregroundIsClaudeCode == true || pty?.foregroundAgent == .codex) { return [0x0A] }
            return opt ? [0x1B, 0x0D] : [0x0D]
        case 48:                                          // tab
            if cmd || ctrl { return nil }
            return shift ? csi("Z") : [0x09]
        case 53: return [0x1B]
        case 122: return fkey("P")
        case 120: return fkey("Q")
        case 99: return fkey("R")
        case 118: return fkey("S")
        case 96: return tilde(15)
        case 97: return tilde(17)
        case 98: return tilde(18)
        case 100: return tilde(19)
        case 101: return tilde(20)
        case 109: return tilde(21)
        case 103: return tilde(23)
        case 111: return tilde(24)
        default: break
        }
        if cmd { return nil }

        if ctrl, let ign = e.charactersIgnoringModifiers?.lowercased().unicodeScalars.first?.value {
            var out: [UInt8]?
            switch ign {
            case 0x61...0x7A: out = [UInt8(ign - 0x60)]
            case 0x20, 0x32, 0x40: out = [0x00]
            case 0x5B, 0x33: out = [0x1B]
            case 0x5C, 0x34: out = [0x1C]
            case 0x5D, 0x35: out = [0x1D]
            case 0x5E, 0x36: out = [0x1E]
            case 0x5F, 0x2D, 0x2F, 0x37: out = [0x1F]
            case 0x38: out = [0x7F]
            default: break
            }
            if var o = out {
                if opt && optionIsMeta(e) { o.insert(0x1B, at: 0) }
                return o
            }
        }
        if opt && optionIsMeta(e) {
            let base = e.characters(byApplyingModifiers: shift ? .shift : []) ?? e.charactersIgnoringModifiers ?? ""
            if !base.isEmpty { return [0x1B] + Array(base.utf8) }
        }
        guard let text = e.characters, !text.isEmpty else { return [] }
        return Array(text.utf8)
    }

    // MARK: - Clipboard

    @objc func copy(_ sender: Any?) {
        if let box = chatBox { box.copy(sender); return }
        var text: String?
        if let s = selection { text = textForSelection(s) }
        else if let t = selectedTurn {
            let marker = agent?.kind == .codex ? "›" : "❯"
            text = "\(marker) \(terminal.agentPromptText(t))\n\n\(agentResponseText(t))"
        }
        else if !selectedBlocks.isEmpty { text = selectedTranscript }
        guard let t = text, !t.isEmpty else { NSSound.beep(); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(t, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        if let box = chatBox { box.paste(sender); return }
        let pb = NSPasteboard.general
        // Files copied in Finder: their paths, as dropping them would (Claude Code attaches images given by path).
        // Without this the clipboard's plain text is just the file name.
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            if pty?.foregroundIsClaudeCode == true { notePastedImage(pb) }
            sendPaste(urls.map { Self.shellEscaped($0.path) }.joined(separator: " ") + " ")
            return
        }
        if let s = pb.string(forType: .string) {
            // Over text selected in the line being edited, as typing does.
            if selection != nil, deleteSelectedInput(then: { [weak self] in self?.sendPaste(s) }) { return }
            return sendPaste(s)
        }
        guard pb.availableType(from: [.png, .tiff]) != nil else { return NSSound.beep() }
        // Local Codex reads the image directly from the clipboard on Ctrl-V.
        if remote == nil, pty?.foregroundAgent == .codex {
            notePastedImage(pb)
            send("\u{16}")
            scrollOffset = 0
            return
        }
        if pty?.foregroundIsClaudeCode == true {
            notePastedImage(pb)
            send("\u{16}")
            scrollOffset = 0
            return
        }
        // Anywhere else on this Mac: save it to a file and paste the path.
        guard remote == nil, let path = Self.savePastedImage(pb) else { return NSSound.beep() }
        sendPaste(Self.shellEscaped(path) + " ")
    }

    /// Writes the clipboard's image as a PNG in a temporary folder; returns its path.
    static func savePastedImage(_ pb: NSPasteboard) -> String? {
        var data = pb.data(forType: .png)
        if data == nil, let tiff = pb.data(forType: .tiff), let bmp = NSBitmapImageRep(data: tiff) {
            data = bmp.representation(using: .png, properties: [:])
        }
        guard let data else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("solanum-pasted-images")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let url = dir.appendingPathComponent("pasted-image-\(f.string(from: Date())).png")
        return (try? data.write(to: url)) != nil ? url.path : nil
    }

    static func shellEscaped(_ path: String) -> String {
        let special = Set(" '\"\\()&;|<>$`!*?[]{}#~")
        return String(path.flatMap { special.contains($0) ? ["\\", $0] : [$0] })
    }

    func sendPaste(_ s: String) {
        var text = s.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        if terminal.bracketedPaste {
            text = text.replacingOccurrences(of: "\u{1b}", with: "")
            send("\u{1b}[200~" + text + "\u{1b}[201~")
        } else {
            send(text)
        }
        scrollOffset = 0
        needsDisplay = true
    }

    @objc override func selectAll(_ sender: Any?) {
        if let box = chatBox { box.selectAll(sender); return }
        // ⌘A in Claude Code's input box selects just what's typed there, as in a text field, and never the whole
        // conversation, even with nothing typed yet. At a shell's prompt it selects the whole terminal, as usual.
        if inAgentInput {
            if let text = editableInput(), !text.isEmpty { showInputSelection(text, anchor: 0, head: text.stops.count - 1) }
            return
        }
        let first = terminal.firstAbs
        var last = terminal.lastAbs
        while last > first, let l = terminal.line(abs: last), l.isBlank { last -= 1 }
        let a = GridPos(line: first, col: 0), b = GridPos(line: last, col: terminal.cols - 1)
        selection = Selection(mode: .line, aStart: a, aEnd: a, hStart: b, hEnd: b)
        needsDisplay = true
    }

    func textForSelection(_ s: Selection) -> String {
        if s.rect {
            return (s.start.line...s.end.line).compactMap { a -> String? in
                guard !hiddenRanges.contains(where: { $0.contains(a) }) else { return nil }
                return terminal.line(abs: a)?.text(from: s.cols.lowerBound, to: s.cols.upperBound, trim: true) ?? ""
            }.joined(separator: "\n")
        }
        return codeText(from: s.start, to: s.end) ?? textForRange(from: s.start, to: s.end)
    }

    /// A selection inside one of Claude's code blocks copies that stretch of the original code: no indentation,
    /// and no line breaks where the screen wrapped a long line. Inside a quote, the same for its text, without the bar.
    private func codeText(from st: GridPos, to en: GridPos) -> String? {
        guard let box = codeBoxes.first(where: { $0.kind != .table && $0.contains(line: st.line) && $0.contains(line: en.line) }) else { return nil }
        var lo = Int.max, hi = Int.min
        for a in st.line...en.line {
            let from = a == st.line ? st.col : 0
            let to = a == en.line ? en.col : terminal.cols - 1
            guard from <= to else { continue }
            for x in from...to {
                if let o = box.offsets[GridPos(line: a, col: x)] { lo = min(lo, o); hi = max(hi, o) }
            }
        }
        guard lo <= hi else { return nil }
        let scalars = Array(box.copyText.unicodeScalars)
        return String(String.UnicodeScalarView(scalars[lo...hi]))
    }

    func textForRange(from st: GridPos, to en: GridPos) -> String {
        var out = ""
        var a = st.line
        while a <= en.line {
            guard let l = terminal.line(abs: a) else { a += 1; continue }
            if hiddenRanges.contains(where: { $0.contains(a) }) { a += 1; continue }
            let lo = a == st.line ? st.col : 0
            let hi = a == en.line ? en.col : terminal.cols - 1
            out += l.text(from: lo, to: hi, trim: !l.wrapped || a == en.line)
            if a != en.line && !l.wrapped { out += "\n" }
            a += 1
        }
        return out
    }

    // MARK: - Mouse helpers

    func gridPos(at p: NSPoint) -> GridPos {
        computeRowMap()
        let row = Int(floor((unliftedY(p.y) - padTop) / fonts.cellH))
        let col = Int(floor((p.x - padX) / fonts.cellW))
        let r = max(0, min(row, terminal.rows - 1))
        var line = rowMap.isEmpty ? 0 : rowMap[r]
        if line < 0 {
            line = rowMap.last(where: { $0 >= 0 }) ?? 0
        }
        return GridPos(line: line, col: max(0, min(col, terminal.cols - 1)))
    }

    private func screenCell(at p: NSPoint) -> (col: Int, row: Int) {
        let row = Int(floor((unliftedY(p.y) - padTop) / fonts.cellH))
        let col = Int(floor((p.x - padX) / fonts.cellW))
        return (max(0, min(col, terminal.cols - 1)), max(0, min(row, terminal.rows - 1)))
    }

    private func isWordChar(_ v: UInt32) -> Bool {
        if v == 0 || v == 32 { return false }
        if let s = Unicode.Scalar(v) {
            if s.properties.isAlphabetic || ("0"..."9").contains(Character(s)) { return true }
            return "-_.~/:@+%#?&=$".unicodeScalars.contains(s)
        }
        return false
    }

    func wordRange(at pos: GridPos) -> (GridPos, GridPos) {
        guard let l = terminal.line(abs: pos.line) else { return (pos, pos) }
        let cols = max(l.cells.count, terminal.cols)
        var c = min(pos.col, cols - 1)
        if l.cell(c).width == 0 && c > 0 { c -= 1 }
        let target = isWordChar(l.cell(c).ch)
        var lo = c, hi = c
        func same(_ x: Int) -> Bool {
            let cell = l.cell(x)
            if cell.width == 0 { return true }
            return target ? isWordChar(cell.ch) : (!isWordChar(cell.ch) && cell.ch == l.cell(c).ch)
        }
        while lo > 0 && same(lo - 1) { lo -= 1 }
        while hi < cols - 1 && same(hi + 1) { hi += 1 }
        return (GridPos(line: pos.line, col: lo), GridPos(line: pos.line, col: hi))
    }

    func lineRange(at pos: GridPos) -> (GridPos, GridPos) {
        var a = pos.line
        while let prev = terminal.line(abs: a - 1), prev.wrapped { a -= 1 }
        var b = pos.line
        while let l = terminal.line(abs: b), l.wrapped { b += 1 }
        return (GridPos(line: a, col: 0), GridPos(line: b, col: terminal.cols - 1))
    }

    private func shouldReportMouse(_ e: NSEvent) -> Bool {
        terminal.mouseMode != .none && !e.modifierFlags.contains(.shift)
    }

    private func reportMouse(button: Int, _ e: NSEvent, press: Bool, motion: Bool = false) {
        let p = convert(e.locationInWindow, from: nil)
        let (col, row) = screenCell(at: p)
        if motion, let last = lastReportedCell, last == (col, row) { return }
        lastReportedCell = (col, row)
        var cb = button
        if motion { cb += 32 }
        let m = e.modifierFlags
        if m.contains(.shift) { cb += 4 }
        if m.contains(.option) { cb += 8 }
        if m.contains(.control) { cb += 16 }
        if terminal.mouseSGR {
            send("\u{1b}[<\(cb);\(col + 1);\(row + 1)\(press ? "M" : "m")")
        } else {
            if !press { cb = 3 + (cb & ~3 & ~64) }
            send([0x1B, 0x5B, 0x4D, UInt8(min(255, 32 + cb)), UInt8(min(255, 33 + col)), UInt8(min(255, 33 + row))])
        }
    }

    // MARK: - Mouse events

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(e.locationInWindow, from: nil)
        pressTaken = false
        if jumpPillRect.contains(p) {
            smoothScroll(to: 0)
            hoverJumpPill = false
            updateCursor()
            needsDisplay = true
            return
        }
        // Scrollbar: grab the thumb where it was pressed, or jump the thumb's middle to a click on the track.
        if inScrollbarZone(p), let g = scrollbarGeometry() {
            scrollbarGrab = g.thumb.insetBy(dx: -6, dy: 0).contains(p) ? (p.y - g.thumb.minY) / g.thumb.height : 0.5
            dragScrollbar(to: p.y)
            needsDisplay = true
            return
        }
        if handleImageClick(at: p) { return }
        if let h = hoverURL, linkCardRect.contains(p) {
            pressTaken = true
            if let file = h.file { openFileLink(file) } else { openLink(h.url) }
            return
        }
        if let button = blockCopyButton, button.rect.contains(p) {
            pressTaken = true
            copyOutput(of: button.block)
            return
        }
        if let button = blockSendButton, button.rect.contains(p) {
            pressTaken = true
            showSendMenu(for: [button.block], at: NSPoint(x: button.rect.minX, y: button.rect.maxY + 2))
            return
        }
        if let button = codeCopyButtons.first(where: { $0.0.contains(p) }) {
            copyBox(button.1)
            return
        }
        if let chip = collapseChips.first(where: { $0.0.contains(p) }) {
            chip.1()
            return
        }
        if e.modifierFlags.contains(.command), let url = urlAt(p)?.url {
            pressTaken = true
            openLink(url)
            return
        }
        if e.modifierFlags.contains(.command), let file = fileLinkAt(p)?.link {
            pressTaken = true
            openFileLink(file)
            return
        }
        if shouldReportMouse(e) {
            reportingMouse = true
            reportMouse(button: 0, e, press: true)
            return
        }
        reportingMouse = false
        let pos = gridPos(at: p)
        didDrag = false
        switch e.clickCount {
        case 2:
            let (a, b) = wordRange(at: pos)
            selection = Selection(mode: .word, aStart: a, aEnd: b, hStart: a, hEnd: b)
        case 3:
            let (a, b) = lineRange(at: pos)
            selection = Selection(mode: .line, aStart: a, aEnd: b, hStart: a, hEnd: b)
        default:
            selection = nil
            mouseAnchor = pos
            mouseAnchorBoxTop = inputBoxAnchor(pos, pos)
        }
        lastDragCell = screenCell(at: p)
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        if scrollbarGrab != nil {
            dragScrollbar(to: convert(e.locationInWindow, from: nil).y)
            return
        }
        if reportingMouse {
            if terminal.mouseMode == .button || terminal.mouseMode == .any { reportMouse(button: 0, e, press: true, motion: true) }
            return
        }
        let p = convert(e.locationInWindow, from: nil)
        if p.y < 0 { scrollBy(lines: 1) } else if p.y > bounds.height { scrollBy(lines: -1) }
        // Text moving under a pointer that stays on the same cell (Claude Code redrawing its input box lower down)
        // doesn't change the selection; only moving the pointer does.
        let cell = screenCell(at: p)
        if let last = lastDragCell, last == cell, p.y >= 0, p.y <= bounds.height { return }
        lastDragCell = cell
        let pos = gridPos(at: p)
        // Jitter within the clicked cell (common on trackpads) is still a click, not a drag.
        if selection == nil, pos == mouseAnchor { return }
        didDrag = true
        if var s = selection {
            switch s.mode {
            case .char:
                s.hStart = pos; s.hEnd = pos
            case .word:
                let (a, b) = wordRange(at: pos)
                s.hStart = a; s.hEnd = b
            case .line:
                let (a, b) = lineRange(at: pos)
                s.hStart = a; s.hEnd = b
            }
            selection = s
        } else if let a = mouseAnchor, a != pos {
            selection = Selection(mode: .char, aStart: a, aEnd: a, hStart: pos, hEnd: pos, rect: e.modifierFlags.contains(.option))
        }
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        mouseAnchorBoxTop = nil
        if pressTaken {
            pressTaken = false
            return
        }
        if scrollbarGrab != nil {
            scrollbarGrab = nil
            scrollbarHover = inScrollbarZone(convert(e.locationInWindow, from: nil))
            updateCursor()
            needsDisplay = true
            return
        }
        if reportingMouse {
            reportMouse(button: 0, e, press: false)
            reportingMouse = false
            return
        }
        let p = convert(e.locationInWindow, from: nil)
        if !didDrag && e.clickCount == 1 {
            let pos = gridPos(at: p)
            let mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
            if mods.isEmpty, let u = urlAt(p), plainClickOpensLinks(on: u.line) {
                mouseAnchor = nil
                openLink(u.url)
                return
            }
            let cmd = e.modifierFlags.contains(.command)
            // ⌥-click moves the cursor there, as a plain click does in the line being typed; in a full-screen program
            // that doesn't read the mouse (vim, nano, less) it sends the arrow keys that get there.
            if mods == .option {
                mouseAnchor = nil
                whenCursorSettled { [weak self] in
                    guard let self else { return }
                    if self.placeCursor(at: pos) { self.needsDisplay = true } else { self.arrowCursor(to: pos) }
                }
                return
            }
            whenCursorSettled { [weak self] in self?.handleClick(at: pos, plain: mods.isEmpty, cmd: cmd) }
        } else if Config.shared.copyOnSelect, let s = selection {
            let t = textForSelection(s)
            if !t.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(t, forType: .string)
            }
        }
        mouseAnchor = nil
    }

    private func handleClick(at pos: GridPos, plain: Bool, cmd: Bool) {
        // A plain click inside the line being edited moves the text cursor there.
        if plain, placeCursor(at: pos) {
            selectedBlock = nil
            selectedTurnLine = nil
            needsDisplay = true
            return
        }
        // Otherwise it selects (or deselects) the agent turn or command block under the pointer.
        if terminal.showsAgentTurns, let t = terminal.agentTurn(containing: pos.line) {
            selectTurn(selectedTurnLine == t.promptLine ? nil : t)
        } else if let b = blockAt(abs: pos.line), BlockActions.pickable(b), !terminal.usingAlt {
            selectedTurnLine = nil
            // ⌘-click adds to the selection or takes out of it; a plain click selects just this one.
            if cmd {
                if isSelected(b) { selectedBlocks.removeAll { $0 === b } } else { selectedBlocks.append(b) }
            } else {
                selectedBlock = selectedBlock === b ? nil : b
            }
        } else if !cmd {
            selectedBlock = nil
            selectedTurnLine = nil
        }
        needsDisplay = true
    }

    // MARK: - Click to place cursor

    /// Runs `work` once the screen is settled: the program has finished redrawing (Claude Code hides the
    /// cursor and parks it below its UI mid-frame, then moves it back into the input box and shows it) and
    /// has echoed arrow keys sent for an earlier click. Reading the cursor mid-frame is what made clicks
    /// miss. Waits at most a short while, then runs anyway; a newer request replaces an older one.
    func whenCursorSettled(timeout: TimeInterval = 0.3, _ work: @escaping () -> Void) {
        pendingClick = work
        pendingClickDeadline = Date().addingTimeInterval(timeout)
        runPendingClick()
        guard pendingClick != nil, pendingClickTimer == nil else { return }
        pendingClickTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in self?.runPendingClick() }
    }

    /// Called after each chunk of output and by the fallback timer.
    func runPendingClick() {
        guard let work = pendingClick else { return cancelPendingClick() }
        let settled = terminal.usingAlt || terminal.mouseMode != .none || (terminal.cursorVisible && !awaitingCursorEcho)
        guard settled || Date() >= pendingClickDeadline else { return }
        cancelPendingClick()
        awaitingCursorEcho = false
        work()
    }

    func cancelPendingClick() {
        pendingClick = nil
        pendingClickTimer?.invalidate()
        pendingClickTimer = nil
    }

    /// Moves the shell's or Claude Code's text cursor to a clicked cell by sending arrow keys, since neither
    /// handles mouse clicks itself. Returns false when the click isn't inside the input being edited.
    private func placeCursor(at pos: GridPos) -> Bool {
        guard terminal.showsAgentTurns, terminal.mouseMode == .none, let b = terminal.currentBlock else { return false }
        if b.state == .running, let rows = terminal.agentInputRows(b), rows.contains(terminal.cursorAbs) {
            guard rows.contains(pos.line) else { return false }
            placeAgentCursor(row: pos.line - rows.lowerBound, col: pos.col, sentVertical: false)
            return true
        }
        // A shell's command line: this Mac's, or (with ssh running) the host's.
        return placeShellCursor(b, at: pos)
    }

    /// Up or down to a cell's row, then left or right to its column (Terminal's ⌥-click).
    private func arrowCursor(to pos: GridPos) {
        guard terminal.usingAlt, terminal.mouseMode == .none else { return }
        sendArrows(pos.line - terminal.cursorAbs, back: "A", forward: "B")
        sendArrows(pos.col - terminal.cursorX, back: "D", forward: "C")
    }

    private func arrowKey(_ c: String) -> String { terminal.appCursorKeys ? "\u{1b}O" + c : "\u{1b}[" + c }

    private func sendArrows(_ n: Int, back: String, forward: String) {
        guard n != 0 else { return }
        send(String(repeating: arrowKey(n < 0 ? back : forward), count: abs(n)))
        awaitingCursorEcho = true
        scrollOffset = 0
    }

    /// A shell's input, if a shell is what's waiting for it: this Mac's, or one on an ssh host (at its prompt, with
    /// nothing running there).
    private func shellInput(_ b: Block) -> (start: Int, col: Int, last: Int, index: (Int, Int) -> Int)? {
        if pty?.hasForegroundJob == false {
            guard b.state == .prompt, let start = b.commandLine else { return nil }
            return terminal.commandRun(line: start, col: b.commandCol)
        }
        // Claude Code's box (here or on the host) isn't a shell's command line, though its ❯ looks like a prompt.
        if inAgentInput { return nil }
        return terminal.hostCommandRun()
    }

    private func placeShellCursor(_ b: Block, at pos: GridPos) -> Bool {
        guard let input = shellInput(b), pos.line >= input.start, pos.line <= input.last else { return false }
        let cursor = input.index(terminal.cursorAbs, terminal.cursorX)
        let textEnd = input.index(input.last, terminal.line(abs: input.last)?.trimmedLength ?? 0)
        sendArrows(min(input.index(pos.line, pos.col), max(textEnd, cursor)) - cursor, back: "D", forward: "C")
        return true
    }

    /// Whether the cursor is in Claude Code's input box.
    var inAgentInput: Bool {
        guard terminal.showsAgentTurns, let b = terminal.currentBlock, b.state == .running, let rows = terminal.agentInputRows(b) else { return false }
        return rows.contains(terminal.cursorAbs)
    }

    // MARK: - Selecting what's being typed from the keyboard

    /// The text being typed, wherever the cursor is in it: Claude Code's input box, or a shell's command line (here or
    /// on an ssh host). Nil in a full-screen program, one that takes the mouse, or output.
    func editableInput() -> InputText? {
        guard terminal.showsAgentTurns, terminal.mouseMode == .none, let b = terminal.currentBlock else { return nil }
        if b.state == .running, let rows = terminal.agentInputRows(b), rows.contains(terminal.cursorAbs) {
            return terminal.agentInputText(rows)
        }
        guard let run = shellInput(b) else { return nil }
        return terminal.commandText(start: run.start, col: run.col, last: run.last)
    }

    /// ⇧ and an arrow: starts a selection at the cursor or moves the end of the one going. False when the cursor isn't
    /// in text being typed (the key goes to the program then).
    private func selectInput(key: UInt16, word: Bool, toEnd: Bool) -> Bool {
        guard let text = editableInput(), !text.isEmpty else { return false }
        var anchor = text.index(of: GridPos(line: terminal.cursorAbs, col: terminal.cursorX)), head = anchor
        if let k = keySelection, let made = k.made, made == selection, k.anchor < text.stops.count, k.head < text.stops.count {
            anchor = k.anchor
            head = k.head
        } else if let s = selection, !s.rect, s.start >= text.stops[0], s.end < text.stops[text.stops.count - 1] {
            // One made with the mouse in the text: carried on from its end.
            anchor = text.index(of: s.start)
            head = min(text.stops.count - 1, text.index(of: s.end) + 1)
        }
        switch key {
        case 123: head = toEnd ? text.lineStart(head) : word ? text.wordLeft(head) : text.left(head)
        case 124: head = toEnd ? text.lineEnd(head) : word ? text.wordRight(head) : text.right(head)
        case 126: head = toEnd ? 0 : text.vertical(head, by: -1)
        default: head = toEnd ? text.stops.count - 1 : text.vertical(head, by: 1)
        }
        showInputSelection(text, anchor: anchor, head: head)
        return true
    }

    private func showInputSelection(_ text: InputText, anchor: Int, head: Int) {
        if let (a, b) = text.cells(anchor, head) {
            selection = Selection(mode: .char, aStart: a, aEnd: a, hStart: b, hEnd: b)
        } else {
            selection = nil
        }
        keySelection = (anchor, head, selection)
        selectedBlock = nil
        selectedTurnLine = nil
        scrollOffset = 0
        resetBlink()
        needsDisplay = true
    }

    /// ← or → with text selected in what's being typed: the cursor goes to the selection's start or end, and it's let
    /// go, as in a text field. False when the selection isn't in the text being typed.
    private func collapseInputSelection(key: UInt16) -> Bool {
        guard let s = selection, !s.rect, let text = editableInput(), !text.isEmpty,
              s.start >= text.stops[0], s.end < text.stops[text.stops.count - 1] else { return false }
        selection = nil
        keySelection = nil
        needsDisplay = true
        // ↑ and ↓ just let it go, and go on to the program.
        guard key == 123 || key == 124 else { return false }
        let lo = text.index(of: s.start), hi = min(text.stops.count - 1, text.index(of: s.end) + 1)
        _ = placeCursor(at: text.stops[key == 123 ? lo : hi])
        return true
    }

    // MARK: - Deleting selected input

    /// Removes the selected part of the command being typed: moves the cursor to the end of the selection
    /// and backspaces over it. Works at a shell prompt (any number of rows) and in Claude Code's input box
    /// (within one row, since it word-wraps itself). Returns false when the selection isn't in the input.
    /// `then` runs once it's gone (only if this returned true), for what replaces it.
    @discardableResult
    func deleteSelectedInput(then: (() -> Void)? = nil) -> Bool {
        guard let s = selection, !s.rect, terminal.showsAgentTurns, terminal.mouseMode == .none, let b = terminal.currentBlock else { return false }
        let st = s.start, en = s.end
        if let input = shellInput(b) {
            guard en.line >= input.start, st.line <= input.last else { return false }
            let textEnd = input.index(input.last, terminal.line(abs: input.last)?.trimmedLength ?? 0)
            let from = min(input.index(st.line, st.col), textEnd)
            let to = en.line > input.last ? textEnd : min(input.index(en.line, en.col + 1), textEnd)
            guard to > from else { return false }
            let cursor = input.index(terminal.cursorAbs, terminal.cursorX)
            sendArrows(to - cursor, back: "D", forward: "C")
            send(String(repeating: "\u{7f}", count: to - from))
            then?()
        } else if b.state == .running, let rows = terminal.agentInputRows(b), rows.contains(terminal.cursorAbs),
                  en.line >= rows.lowerBound, st.line <= rows.upperBound {
            // Any number of rows of Claude Code's input box (the selection is clipped to the box's text).
            let first = max(st.line, rows.lowerBound), last = min(en.line, rows.upperBound)
            let startCol = first == st.line ? max(2, min(st.col, terminal.agentTextEnd(first))) : 2
            let endCol = last == en.line ? min(en.col + 1, terminal.agentTextEnd(last)) : terminal.agentTextEnd(last)
            let target = GridPos(line: first, col: startCol)
            guard GridPos(line: last, col: endCol) > target else { return false }
            let targetOffset = agentInputOffset(rows, target)
            // Keys are worked through in order, so arrows, backspaces and whatever replaces the text can all go at
            // once. Within a row the count is exact. Across rows it re-wraps as characters go and the breaks between
            // rows may or may not be characters, so those are counted and topped up after it's redrawn.
            let selected = (first...last).reduce(0) { n, a in
                n + terminal.charCount(a, from: a == first ? startCol : 2, to: a == last ? endCol : terminal.agentTextEnd(a))
            }
            let oneRow = first == last
            // In the queue from the start, so it goes even if the cursor can't be placed.
            beginDeletingSelection(then)
            placeAgentCursor(row: last - rows.lowerBound, col: endCol, sentVertical: false) { [weak self] in
                guard let self else { return }
                self.send(String(repeating: "\u{7f}", count: selected))
                if oneRow {
                    self.endDeletingSelection()
                } else {
                    self.whenOutputQuiet(0.06) {
                        self.backspaceAgentInput(toOffset: targetOffset, rounds: 0) { self.endDeletingSelection() }
                    }
                }
            }
        } else {
            return false
        }
        selection = nil
        selectedBlock = nil
        needsDisplay = true
        return true
    }

    /// Keys typed while Claude Code's selection is still being removed (nil when none is).
    private func beginDeletingSelection(_ first: (() -> Void)?) {
        afterSelectionDeleted = first.map { [$0] } ?? []
        // Should the cursor never get there (the box closed, say), what's waiting still goes.
        selectionDeleteGeneration += 1
        let generation = selectionDeleteGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            if self?.selectionDeleteGeneration == generation { self?.endDeletingSelection() }
        }
    }

    private func endDeletingSelection() {
        guard let waiting = afterSelectionDeleted else { return }
        afterSelectionDeleted = nil
        waiting.forEach { $0() }
    }

    /// Characters from the start of Claude Code's input text to `p`: each row's text plus one per row break (the
    /// space a word-wrap swallowed, or a typed line break; only a word too long for a row breaks without one).
    private func agentInputOffset(_ rows: ClosedRange<Int>, _ p: GridPos) -> Int {
        var n = 0
        for a in rows.lowerBound..<p.line { n += terminal.charCount(a, from: 2, to: terminal.agentTextEnd(a)) + 1 }
        return n + terminal.charCount(p.line, from: 2, to: p.col)
    }

    /// Backspaces from the cursor back to `target` characters into Claude Code's input. It re-wraps its text as
    /// characters go, so the gap is measured again after each redraw (text before the target never moves) and
    /// topped up until the cursor gets there.
    private func backspaceAgentInput(toOffset target: Int, rounds: Int, done: @escaping () -> Void) {
        guard rounds < 12, let b = terminal.currentBlock, let rows = terminal.agentInputRows(b), rows.contains(terminal.cursorAbs) else { return done() }
        let n = agentInputOffset(rows, GridPos(line: terminal.cursorAbs, col: terminal.cursorX)) - target
        guard n > 0 else { return done() }
        send(String(repeating: "\u{7f}", count: n))
        whenOutputQuiet(0.06) { [weak self] in self?.backspaceAgentInput(toOffset: target, rounds: rounds + 1, done: done) }
    }

    /// Runs `work` once the program has stopped drawing for a moment (it may take several frames to work through
    /// a burst of keys, so the first redraw isn't the last). Gives up waiting after `timeout`.
    func whenOutputQuiet(_ quiet: TimeInterval = 0.12, timeout: TimeInterval = 2, _ work: @escaping () -> Void) {
        let start = Date()
        Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] t in
            guard let self else { return t.invalidate() }
            let idle = Date().timeIntervalSince(max(self.lastOutputAt, start)) >= quiet
            guard (idle && self.terminal.cursorVisible) || Date().timeIntervalSince(start) > timeout else { return }
            t.invalidate()
            work()
        }
    }

    /// ⌘X copies the selection and, when it's part of the command being typed, deletes it.
    @objc func cut(_ sender: Any?) {
        if let box = chatBox { box.cut(sender); return }
        guard let s = selection else { return NSSound.beep() }
        let text = textForSelection(s)
        guard deleteSelectedInput() else { return NSSound.beep() }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Claude Code word-wraps its input box itself, so cells don't map linearly to text. Move to the
    /// target row with up/down first (it moves by visual row), wait for the redraw, then fix the column.
    private func placeAgentCursor(row: Int, col: Int, sentVertical: Bool, giveUpAt: Date = .distantFuture, then: (() -> Void)? = nil) {
        guard let b = terminal.currentBlock, b.state == .running else { return }
        guard let rows = terminal.agentInputRows(b), rows.contains(terminal.cursorAbs) else {
            // Caught partway through a redraw after our arrows, with the box not all there: look again in a moment.
            guard sentVertical, Date() < giveUpAt else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                self?.placeAgentCursor(row: row, col: col, sentVertical: true, giveUpAt: giveUpAt, then: then)
            }
            return
        }
        let target = rows.lowerBound + row
        guard rows.contains(target) else { return }
        let cursorLine = terminal.cursorAbs
        if cursorLine == target {
            sendArrows(terminal.agentCursorArrows(toCol: col), back: "D", forward: "C")
            then?()
            return
        }
        if sentVertical {
            // An unrelated redraw (e.g. the spinner) can land before the echo of our arrows: wait for the next one.
            guard Date() < giveUpAt else { return }
            awaitingCursorEcho = true
            whenCursorSettled { [weak self] in self?.placeAgentCursor(row: row, col: col, sentVertical: true, giveUpAt: giveUpAt, then: then) }
            return
        }
        sendArrows(target - cursorLine, back: "A", forward: "B")
        let giveUp = Date().addingTimeInterval(0.5)
        whenCursorSettled { [weak self] in self?.placeAgentCursor(row: row, col: col, sentVertical: true, giveUpAt: giveUp, then: then) }
    }

    override func rightMouseDown(with e: NSEvent) {
        if shouldReportMouse(e) {
            reportMouse(button: 2, e, press: true)
            return
        }
        super.rightMouseDown(with: e)
    }

    override func rightMouseUp(with e: NSEvent) {
        if shouldReportMouse(e) { reportMouse(button: 2, e, press: false); return }
        super.rightMouseUp(with: e)
    }

    override func otherMouseDown(with e: NSEvent) {
        if shouldReportMouse(e) { reportMouse(button: 1, e, press: true) }
    }

    override func otherMouseUp(with e: NSEvent) {
        if shouldReportMouse(e) { reportMouse(button: 1, e, press: false) }
    }

    override func mouseMoved(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if terminal.mouseMode == .any && !e.modifierFlags.contains(.shift) {
            reportMouse(button: 3, e, press: true, motion: true)
        }
        var newHover: Block?
        if !terminal.usingAlt && bounds.contains(p) {
            let pos = gridPos(at: p)
            if let b = blockAt(abs: pos.line), b.state != .prompt { newHover = b }
        }
        if newHover !== hoverBlock {
            hoverBlock = newHover
            needsDisplay = true
        }
        let chipHover = imageChip(at: p)?.n
        if chipHover != imageChipState.hover {
            imageChipState.hover = chipHover
            needsDisplay = true
        }
        // A hand over an open popup (clicking it opens the image).
        if !imageChipState.popupRect.isNull { updateCursor() }
        let copyHover = codeCopyButtons.first { $0.0.contains(p) }?.1
        // Over a box, or on the way to its Copy button: that box's button shows. The button sits in the empty line just
        // above the box, a few points clear of it, so that line counts as the box's, and so does a margin around the
        // button while it shows (or it would go as the pointer left the box to reach it).
        var boxHover = copyHover
        if boxHover == nil, let h = hoverBox, codeCopyButtons.contains(where: { $0.1 == h && $0.0.insetBy(dx: -12, dy: -8).contains(p) }) {
            boxHover = h
        }
        if boxHover == nil, (terminal.showsAgentTurns || agent?.kind == .codex), bounds.contains(p) {
            let line = gridPos(at: p).line
            boxHover = codeBoxes.firstIndex { $0.contains(line: line) }
                ?? codeBoxes.firstIndex { $0.kind != .table && line == $0.first - 1 && terminal.line(abs: line)?.isBlank == true }
        }
        if boxHover != hoverBox {
            hoverBox = boxHover
            needsDisplay = true
        }
        let blockHover = blockCopyButton?.rect.contains(p) ?? false
        let pillHover = jumpPillRect.contains(p)
        let barHover = inScrollbarZone(p)
        let sendHover = blockSendButton?.rect.contains(p) ?? false
        if copyHover != hoverCopyButton || blockHover != hoverBlockCopy || sendHover != hoverBlockSend || pillHover != hoverJumpPill || barHover != scrollbarHover {
            hoverCopyButton = copyHover
            hoverBlockCopy = blockHover
            hoverBlockSend = sendHover
            hoverJumpPill = pillHover
            scrollbarHover = barHover
            needsDisplay = true
        }
        updateLinkHover(p, cmd: e.modifierFlags.contains(.command))
        updateCursor()
    }

    override func flagsChanged(with e: NSEvent) {
        super.flagsChanged(with: e)
        guard let w = window else { return }
        let p = convert(w.mouseLocationOutsideOfEventStream, from: nil)
        updateLinkHover(p, cmd: e.modifierFlags.contains(.command))
    }

    /// Pointing hand over things you click (Copy buttons, links), I-beam over text.
    func updateCursor() {
        // Over something drawn on top of the terminal (the find bar, a corner notice), that view picks the cursor.
        // Off the window altogether, nobody's here to pick one.
        if let w = window, let content = w.contentView,
           content.hitTest(content.superview?.convert(w.mouseLocationOutsideOfEventStream, from: nil) ?? .zero) !== self {
            return
        }
        // Normal arrow over the scrollbar and the jump-to-bottom button; a hand over copy buttons and links.
        if scrollbarHover || scrollbarGrab != nil || hoverJumpPill { return NSCursor.arrow.set() }
        let mouse = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }
        let overPopup = mouse.map { imageChipState.popupRect.contains($0) } ?? false
        // The chips drawn on the terminal ("⋯ 12 lines hidden", a prompt's "✎ 3 files changed") take a click.
        let overChip = mouse.map { m in collapseChips.contains { $0.0.contains(m) } } ?? false
        (hoverCopyButton != nil || hoverBlockCopy || hoverBlockSend || hoverURL != nil || imageChipState.hover != nil || overPopup || overChip
            ? NSCursor.pointingHand : NSCursor.iBeam).set()
    }

    override func mouseExited(with e: NSEvent) {
        if imageChipState.hover != nil {
            imageChipState.hover = nil
            needsDisplay = true
        }
        if hoverBox != nil {
            hoverBox = nil
            needsDisplay = true
        }
        if hoverBlock != nil || hoverURL != nil || hoverCopyButton != nil || hoverBlockCopy || hoverBlockSend || hoverJumpPill || scrollbarHover {
            hoverBlock = nil
            hoverURL = nil
            hoverLinkCard = false
            hoverCopyButton = nil
            hoverBlockCopy = false
            hoverBlockSend = false
            hoverJumpPill = false
            scrollbarHover = scrollbarGrab != nil
            needsDisplay = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate], owner: self))
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor()
    }

    override func scrollWheel(with e: NSEvent) {
        if ignoreScrollMomentum {
            if !e.momentumPhase.isEmpty { return }
            if e.phase.contains(.ended) || e.phase.contains(.cancelled) { return }
            ignoreScrollMomentum = false
        }
        let delta = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * fonts.cellH
        scrollAccum += delta
        let lines = Int(scrollAccum / fonts.cellH)
        guard lines != 0 else { return }
        scrollAccum -= CGFloat(lines) * fonts.cellH

        if terminal.mouseMode != .none && !e.modifierFlags.contains(.shift) {
            for _ in 0..<min(abs(lines), 10) { reportMouse(button: lines > 0 ? 64 : 65, e, press: true) }
            return
        }
        if terminal.usingAlt {
            if terminal.altScroll {
                let seq: [UInt8] = terminal.appCursorKeys ? (lines > 0 ? [0x1B, 0x4F, 0x41] : [0x1B, 0x4F, 0x42])
                                                            : (lines > 0 ? [0x1B, 0x5B, 0x41] : [0x1B, 0x5B, 0x42])
                for _ in 0..<min(abs(lines), 10) { send(seq) }
            }
            return
        }
        scrollBy(lines: lines)
    }

    func scrollBy(lines: Int) {
        let before = scrollOffset
        computeRowMap()
        scrollOffset = max(0, min(scrollOffset + lines, maxScrollOffset))
        lastScrollTime = Date()
        if scrollOffset != before || lines != 0 { needsDisplay = true }
    }

    // MARK: - Drag & drop files

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty else { return false }
        window?.makeFirstResponder(self)
        // Files from this Mac dropped on an ssh shell at its prompt go to the host, into the shell's folder, copied there
        // by the shell itself, so also into a folder of a `sudo -i -u` shell's user (see SudoHandoff). Otherwise
        // (a program has the terminal, or it's this Mac's shell) their paths are typed.
        if urls.allSatisfy(\.isFileURL), SudoHandoff.canSend(through: self) {
            sendToHost(urls.map(\.path), into: nil)
            return true
        }
        send(urls.map { Self.shellEscaped($0.path) }.joined(separator: " ") + " ")
        return true
    }

    /// Sends files from this Mac to the host, into `dest` (or the shell's folder), through this shell; the status bar
    /// says so meanwhile, and a corner card if it couldn't.
    func sendToHost(_ paths: [String], into dest: String?, done: (() -> Void)? = nil) {
        let what = paths.count == 1 ? "“\((paths[0] as NSString).lastPathComponent)”" : "\(paths.count) items"
        let who = borrowedUser.map { " for \($0)" } ?? ""
        let bar = (window?.windowController as? TerminalWindowController)?.rootView.statusBar
        bar?.setTransfer("Sending \(what) to \(remote?.hostLabel ?? "the host")\(who)…", from: self)
        let remote = self.remote
        SudoHandoff.send(paths, through: self, into: dest) { [weak self] error in
            bar?.setTransfer(nil, from: self ?? NSObject())
            done?()
            if let remote { NotificationCenter.default.post(name: .solanumFilesChanged, object: remote, userInfo: ["dirs": [dest ?? self?.browseDirectory ?? "/"]]) }
            guard let self, let error, let tab = self.tab else { return }
            _ = self.showCornerNotice(title: "Couldn't send \(what)", symbol: ("exclamationmark.triangle.fill", .systemRed),
                                      lines: [error.localizedDescription], in: tab)
        }
    }

    // MARK: - Focus

    override func becomeFirstResponder() -> Bool {
        // Showing its chat: typing goes to the chat's box.
        if chatShown { DispatchQueue.main.async { [weak self] in self?.chat?.focusInput() } }
        if terminal.focusEvents { send("\u{1b}[I") }
        blinkOn = true
        startBlinking()
        needsDisplay = true
        tab?.paneDidFocus(self)
        return true
    }

    override func resignFirstResponder() -> Bool {
        if terminal.focusEvents { send("\u{1b}[O") }
        if hasMarkedText() {
            inputContext?.discardMarkedText()
            markedText = ""
        }
        needsDisplay = true
        return true
    }

    // MARK: - Context menu

    /// Right-click: shown as Solanum's dropdown (see `contextMenu(for:)`).
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let m = contextMenu(for: event) else { return nil }
        ThemedDropdown.show(m, at: convert(event.locationInWindow, from: nil), in: self, minWidth: 220)
        return nil
    }

    func contextMenu(for event: NSEvent) -> NSMenu? {
        let p = convert(event.locationInWindow, from: nil)
        let menu = NSMenu()
        if let u = urlAt(p) {
            let open = NSMenuItem(title: "Open Link", action: #selector(openLinkFromMenu(_:)), keyEquivalent: "")
            open.representedObject = u.url
            open.target = self
            menu.addItem(open)
            let copyLink = NSMenuItem(title: "Copy Link", action: #selector(copyLinkFromMenu(_:)), keyEquivalent: "")
            copyLink.representedObject = u.url
            copyLink.target = self
            menu.addItem(copyLink)
            // A file on this Mac: in another app.
            if u.url.isFileURL, remote == nil, FileManager.default.fileExists(atPath: u.url.path), let with = OpenWith.item(for: [u.url.path]) {
                menu.addItem(with)
            }
            menu.addItem(.separator())
        }
        let pos = gridPos(at: p)
        if terminal.showsAgentTurns, let t = terminal.agentTurn(containing: pos.line) {
            selectTurn(t)
            menu.addItem(withTitle: "Copy Prompt", action: #selector(copyBlockCommand(_:)), keyEquivalent: "")
            menu.addItem(withTitle: "Copy Response", action: #selector(copyBlockOutput(_:)), keyEquivalent: "")
            menu.addItem(withTitle: collapsedTurns.contains(t.promptLine) ? "Expand Response" : "Collapse Response",
                         action: #selector(toggleBlockCollapse(_:)), keyEquivalent: "")
            menu.addItem(withTitle: "Jump to Prompt…", action: #selector(jumpToPrompt(_:)), keyEquivalent: "")
            menu.addItem(.separator())
        } else if !terminal.usingAlt, let b = blockAt(abs: pos.line), BlockActions.pickable(b) {
            selectedTurnLine = nil
            // Right-clicking one of several selected commands acts on them all.
            if selectedBlocks.count > 1, isSelected(b) {
                let n = selectedBlocks.count
                menu.addItem(ActionMenuItem("Copy \(n) Commands and Outputs") { [weak self] in self?.copySelectedBlocks() })
                let send = NSMenuItem(title: "Send \(n) to Chat", action: nil, keyEquivalent: "")
                send.submenu = AgentChats.menu(sending: selectedTranscript, from: self)
                menu.addItem(send)
                menu.addItem(.separator())
                menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
                menu.addItem(withTitle: "Paste", action: #selector(paste(_:)), keyEquivalent: "")
                return menu
            }
            selectedBlock = b
            needsDisplay = true
            menu.addItem(withTitle: "Copy Command", action: #selector(copyBlockCommand(_:)), keyEquivalent: "")
            menu.addItem(withTitle: "Copy Output", action: #selector(copyBlockOutput(_:)), keyEquivalent: "")
            let send = NSMenuItem(title: "Send to Chat", action: nil, keyEquivalent: "")
            send.submenu = AgentChats.menu(sending: blockText(b, includeCommand: true), from: self)
            menu.addItem(send)
            // One still running (a dev server) can be copied but not run again or folded yet.
            if b.state == .finished {
                menu.addItem(withTitle: "Re-run Command", action: #selector(rerunBlockCommand(_:)), keyEquivalent: "")
                menu.addItem(withTitle: b.collapsed ? "Expand Output" : "Collapse Output", action: #selector(toggleBlockCollapse(_:)), keyEquivalent: "")
            }
            menu.addItem(withTitle: "Save Command as Snippet…", action: #selector(saveCommandAsSnippet(_:)), keyEquivalent: "")
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Paste", action: #selector(paste(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Split Right", action: #selector(TerminalWindowController.splitIntoColumns(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Clear Buffer", action: #selector(clearBuffer(_:)), keyEquivalent: "")
        return menu
    }

    @objc func openLinkFromMenu(_ sender: NSMenuItem) {
        if let u = sender.representedObject as? URL { openLink(u) }
    }

    @objc func copyLinkFromMenu(_ sender: NSMenuItem) {
        if let u = sender.representedObject as? URL {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(u.absoluteString, forType: .string)
        }
    }
}

// MARK: - Text input client

/// Typed text comes through here from the input method (see keyDown): plain keys, dead keys and what Chinese,
/// Japanese and Korean input compose. Text still being composed is marked text, drawn at the cursor until it's
/// committed. The Character Viewer (⌃⌘Space / fn-E emoji picker) and dictation type here too.
extension TerminalView: NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        let s = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let composed = hasMarkedText()
        markedText = ""
        if composed { needsDisplay = true }
        guard !s.isEmpty else { return }
        if keyEventForInput != nil {
            typed(Array(s.utf8), prints: true)
            return
        }
        // Several characters at once (dictation) is a paste; a single emoji is typed.
        if s.count > 1 || s.contains(where: \.isNewline) { sendPaste(s) } else { send(s) }
        if scrollOffset != 0 { scrollOffset = 0 }
        selectedBlock = nil
        selectedTurnLine = nil
        resetBlink()
        needsDisplay = true
    }

    /// A key the input method passed on (return, arrows, delete…): what it sends without one.
    override func doCommand(by selector: Selector) {
        guard let e = keyEventForInput, let bytes = encodeKey(e) else { return }
        typed(bytes, prints: e.modifierFlags.intersection([.command, .control]).isEmpty)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedText = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        markedSelection = selectedRange
        if scrollOffset != 0 { scrollOffset = 0 }
        needsDisplay = true
    }

    /// Accepts the text being composed as it stands.
    func unmarkText() {
        let s = markedText
        markedText = ""
        needsDisplay = true
        if !s.isEmpty { send(s) }
    }

    func selectedRange() -> NSRange { hasMarkedText() ? markedSelection : NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange { hasMarkedText() ? NSRange(location: 0, length: markedText.utf16.count) : NSRange(location: NSNotFound, length: 0) }
    func hasMarkedText() -> Bool { !markedText.isEmpty }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    /// The cursor cell in screen coordinates, so the picker opens beside it.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        let r = rowMap.firstIndex(of: terminal.cursorAbs) ?? max(0, rowMap.count - 1)
        let local = NSRect(x: padX + CGFloat(terminal.cursorX) * fonts.cellW, y: rowY(r), width: fonts.cellW, height: fonts.cellH)
        return window.convertToScreen(convert(local, to: nil))
    }
}
