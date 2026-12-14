import AppKit

// The Projects flow's sheets and toast, drawn in Solanum's own colors inside the window (as ThemedAlertView is):
// - New project (New Project Here, the rail's button, the palette): its folder and name, a first message for the Lead,
//   what the workers may do without asking, whether they start from the last commit or with your uncommitted changes,
//   and how many may run at once. The choices reach the Lead with its introduction, and are kept (ProjectSetup) for
//   the engine to hold workers to.
// - New worker ("+ New worker" in the rail, New Worker… on the project chip, or anything posting solanumAddWorker with
//   the Lead's pane): its name and task, and whether it gets a worktree of its own; started as the Lead would start
//   it (start_workers), and the Lead is told.
// - "This tab is now a project · Undo", for a few seconds after a tab becomes a project.

/// What the New project sheet asked for.
struct ProjectSetup {
    var folder: String
    var name: String
    var firstMessage: String
    /// The workers' Claude Code permission mode (ProjectTools.workerModes).
    var mode: String
    /// Start them with the Lead's uncommitted changes rather than from its last commit.
    var includeChanges: Bool
    var uncommitted: Int
    var atMost: Int

    /// Each project's choices, by its Lead's pane, for the engine to hold its workers to.
    static var chosen: [String: ProjectSetup] = [:]

    /// What the Lead is told of them, after its introduction.
    var note: String {
        var s = "[Solanum] The user's choices for this project's workers: start them in permission mode \(mode) (pass mode: \"\(mode)\" to start_workers), and at most \(atMost) at once."
        if includeChanges, uncommitted > 0 {
            s += " They'd like the workers to start with their \(uncommitted) uncommitted change\(uncommitted == 1 ? "" : "s"), which worktrees don't carry: before you start workers, ask them whether to commit those files first."
        } else {
            s += " They start from the last commit."
        }
        return s
    }
}

/// A field to type in, drawn by the sheet behind it (its box, its focus ring): one line, or several.
private final class SheetField: NSTextField {
    override var acceptsFirstResponder: Bool { true }
    init(_ value: String, placeholder: String, mono: Bool = false, lines: Int = 1) {
        super.init(frame: .zero)
        stringValue = value
        placeholderString = placeholder
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        font = mono ? .monospacedSystemFont(ofSize: 12.5, weight: .regular) : .systemFont(ofSize: 13)
        textColor = Config.shared.theme.foreground
        if lines > 1 {
            usesSingleLineMode = false
            cell?.wraps = true
            cell?.isScrollable = false
            maximumNumberOfLines = lines
            lineBreakMode = .byWordWrapping
        } else {
            cell?.isScrollable = true
            lineBreakMode = .byClipping
        }
        placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .font: font!, .foregroundColor: Config.shared.theme.dimText.withAlphaComponent(0.45)])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// The card's drawing: labels, segmented choices, checkboxes and buttons, with the fields' boxes under the fields.
private final class ProjectFormCanvas: PageCanvas {
    var paint: ((ProjectFormCanvas) -> CGFloat)?
    override func render() -> CGFloat { paint?(self) ?? 0 }

    // The kit the sheets draw with (PageCanvas's own are protected by their names only).
    static let labelFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    static let hintFont = NSFont.systemFont(ofSize: 11.5)
    static let segFont = NSFont.systemFont(ofSize: 12, weight: .medium)

    func fieldLabel(_ s: String, extra: String? = nil, x: CGFloat, y: CGFloat, width: CGFloat) {
        let w = text(s, Self.labelFont, th.foreground.withAlphaComponent(0.9), x: x, y: y, width: width)
        if let extra { text(extra, Self.hintFont, th.dimText, x: x + w + 4, y: y + 0.5, width: width - w - 4) }
    }

    func hint(_ s: String, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        paragraph(s, Self.hintFont, th.dimText, x: x, y: y, width: width)
    }

    /// A field's box: dark under it, a border, the accent's ring while it's being typed in.
    func box(_ r: NSRect, focused: Bool) {
        fill(r, th.isDark ? NSColor.black.withAlphaComponent(0.28) : NSColor.black.withAlphaComponent(0.04), radius: 8)
        stroke(r, focused ? th.accent.withAlphaComponent(0.8) : th.foreground.withAlphaComponent(th.isDark ? 0.14 : 0.18), radius: 8, width: focused ? 1.5 : 1)
    }

    /// Choices side by side, the picked one lit; a click picks.
    func segments(_ titles: [String], picked: Int, id: String, x: CGFloat, y: CGFloat, width: CGFloat, pick: @escaping (Int) -> Void) {
        let r = NSRect(x: x, y: y, width: width, height: 32)
        fill(r, th.isDark ? NSColor.black.withAlphaComponent(0.25) : NSColor.black.withAlphaComponent(0.04), radius: 8)
        stroke(r, th.foreground.withAlphaComponent(th.isDark ? 0.10 : 0.14), radius: 8)
        let w = (width - 4 - CGFloat(titles.count - 1) * 2) / CGFloat(titles.count)
        for (i, t) in titles.enumerated() {
            let s = NSRect(x: x + 2 + CGFloat(i) * (w + 2), y: y + 2, width: w, height: 28)
            let on = i == picked
            if on { fill(s, th.accent.withAlphaComponent(th.isDark ? 0.35 : 0.22), radius: 6) } else if hover == "\(id).\(i)" { fill(s, th.foreground.withAlphaComponent(0.05), radius: 6) }
            let f = on ? NSFont.systemFont(ofSize: 12, weight: .semibold) : Self.segFont
            text(t, f, on ? th.foreground : th.foreground.withAlphaComponent(0.7), x: s.minX + 4, y: s.minY + 6, width: s.width - 8, align: .center)
            hit(s, "\(id).\(i)") { pick(i) }
        }
    }

    /// A checkbox with its title and, under it, a dim line.
    func checkbox(_ title: String, detail: String?, on: Bool, id: String, x: CGFloat, y: CGFloat, width: CGFloat, mono: Bool = false, toggle: @escaping () -> Void) -> CGFloat {
        let b = NSRect(x: x, y: y + 1, width: 16, height: 16)
        if on {
            fill(b, th.accent, radius: 4)
            symbol("checkmark", b, th.accent.luminance > 0.55 ? .black : .white, size: 9.5, weight: .heavy)
        } else {
            stroke(b, th.foreground.withAlphaComponent(0.35), radius: 4, width: 1.2)
        }
        text(title, .systemFont(ofSize: 13), th.foreground, x: x + 26, y: y, width: width - 26)
        var h: CGFloat = 18
        if let detail {
            text(detail, mono ? .monospacedSystemFont(ofSize: 11.5, weight: .regular) : Self.hintFont, th.dimText, x: x + 26, y: y + 19, width: width - 26)
            h += 17
        }
        hit(NSRect(x: x, y: y - 2, width: width, height: h + 4), id, toggle)
        return h
    }

    /// A button of its own width ending at `right`: the accent's, or bordered.
    @discardableResult
    func sheetButton(_ title: String, id: String, right: CGFloat, y: CGFloat, primary: Bool, enabled: Bool = true, action: @escaping () -> Void) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let w = PageCanvas.textWidth(title, font) + 32
        let r = NSRect(x: right - w, y: y, width: w, height: 32)
        let hot = hover == id && enabled, down = isPressed(id)
        if primary {
            fill(r, th.accent.withAlphaComponent(!enabled ? 0.4 : down ? 0.75 : hot ? 0.9 : 1), radius: 8)
            text(title, font, th.accent.luminance > 0.55 ? NSColor.black.withAlphaComponent(0.85) : .white, x: r.minX, y: r.minY + 7, width: w, align: .center)
        } else {
            fill(r, th.foreground.withAlphaComponent(down ? 0.16 : hot ? 0.12 : 0.08), radius: 8)
            stroke(r, th.foreground.withAlphaComponent(th.isDark ? 0.14 : 0.2), radius: 8)
            text(title, font, th.foreground, x: r.minX, y: r.minY + 7, width: w, align: .center)
        }
        if enabled { hit(r, id, action) }
        return w
    }
}

/// A sheet over the window: the window dims, and a card in the middle holds the form. Esc or Cancel closes it.
final class ProjectSheet: NSView, NSTextFieldDelegate {
    private let canvas = ProjectFormCanvas()
    private var fields: [SheetField] = []
    /// Where each field goes on the card (set as the card draws), by its index.
    private var slots: [Int: NSRect] = [:]
    private var card = NSRect.zero
    private let width: CGFloat
    private weak var previousResponder: NSResponder?
    /// Pressed by Return in a one-line field.
    fileprivate var onSubmit: (() -> Void)?
    fileprivate var layoutCard: ((ProjectSheet, ProjectFormCanvas, NSRect) -> CGFloat)?
    private var cardHeight: CGFloat = 300

    fileprivate init(width: CGFloat) {
        self.width = width
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(canvas)
        canvas.paint = { [weak self] c in
            guard let self, let lay = self.layoutCard else { return 0 }
            let h = lay(self, c, NSRect(x: 0, y: 0, width: c.bounds.width, height: c.bounds.height))
            return h
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    fileprivate func field(_ value: String, placeholder: String, mono: Bool = false, lines: Int = 1) -> SheetField {
        let f = SheetField(value, placeholder: placeholder, mono: mono, lines: lines)
        f.delegate = self
        f.target = self
        f.action = #selector(submitted(_:))
        fields.append(f)
        addSubview(f)
        if fields.count > 1 { fields[fields.count - 2].nextKeyView = f }
        f.nextKeyView = fields.first
        return f
    }

    @objc private func submitted(_ f: NSTextField) {
        // Return in a field of several lines is a new line there; in one of a single line, the sheet's primary button.
        if (f as? SheetField)?.maximumNumberOfLines ?? 1 > 1 { return }
        onSubmit?()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.cancelOperation(_:)) { close(); return true }
        if sel == #selector(NSResponder.insertNewline(_:)), (control as? SheetField)?.maximumNumberOfLines ?? 1 > 1 {
            textView.insertNewlineIgnoringFieldEditor(nil)
            return true
        }
        return false
    }

    func controlTextDidChange(_ obj: Notification) { canvas.needsDisplay = true }
    func controlTextDidBeginEditing(_ obj: Notification) { canvas.needsDisplay = true }
    func controlTextDidEndEditing(_ obj: Notification) { canvas.needsDisplay = true }

    /// Places field `i` in `r` (in the card's terms), its box drawn under it.
    fileprivate func place(_ f: SheetField, in r: NSRect, on c: ProjectFormCanvas) {
        let focused = (window?.firstResponder as? NSTextView)?.delegate === f
        c.box(r, focused: focused)
        let lines = f.maximumNumberOfLines
        let inner = lines > 1 ? r.insetBy(dx: 10, dy: 8) : NSRect(x: r.minX + 10, y: r.midY - 9, width: r.width - 20, height: 18)
        slots[fields.firstIndex { $0 === f } ?? 0] = inner
    }

    func redraw() { needsLayout = true; canvas.needsDisplay = true }

    override func layout() {
        super.layout()
        canvas.frame.size.width = width
        cardHeight = canvas.measure()
        let was = card
        card = NSRect(x: round((bounds.width - width) / 2), y: max(20, round((bounds.height - cardHeight) / 2.4)), width: width, height: cardHeight)
        // The card behind the form is drawn here: grown or moved (a row shown, like Its files), it's drawn again, or the
        // form would hang out of the old one.
        if card != was { needsDisplay = true }
        canvas.frame = card
        canvas.needsDisplay = true
        for (i, f) in fields.enumerated() {
            guard let r = slots[i] else { continue }
            f.frame = r.offsetBy(dx: card.minX, dy: card.minY)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let th = Config.shared.theme
        NSColor.black.withAlphaComponent(th.isDark ? 0.45 : 0.22).setFill()
        bounds.fill()
        let path = NSBezierPath(roundedRect: card.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.shadowBlurRadius = 30
        shadow.shadowOffset = NSSize(width: 0, height: -10)
        shadow.set()
        th.background.mix(th.isDark ? .white : .black, th.isDark ? 0.07 : 0.02).withAlphaComponent(1).setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        th.foreground.withAlphaComponent(th.isDark ? 0.14 : 0.16).setStroke()
        path.stroke()
    }

    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
    override func cancelOperation(_ sender: Any?) { close() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { close() } else if event.keyCode == 36 { onSubmit?() } else { super.keyDown(with: event) }
    }

    /// Over `window` (the key one when nil), focused on its first field.
    fileprivate func show(in window: NSWindow?) {
        guard let w = window ?? NSApp.keyWindow ?? NSApp.mainWindow, let content = w.contentView else { return }
        content.subviews.compactMap { $0 as? ProjectSheet }.forEach { $0.close() }
        frame = content.bounds
        autoresizingMask = [.width, .height]
        alphaValue = 0
        content.addSubview(self, positioned: .above, relativeTo: nil)
        previousResponder = w.firstResponder
        layoutSubtreeIfNeeded()
        w.makeFirstResponder(fields.first ?? self)
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; animator().alphaValue = 1 }
    }

    func close() {
        let w = window, back = previousResponder
        removeFromSuperview()
        if let back { w?.makeFirstResponder(back) }
    }

    /// Dev aid: the sheet over the active window, if one's up.
    static func devCurrent(in window: NSWindow?) -> ProjectSheet? { window?.contentView?.subviews.compactMap { $0 as? ProjectSheet }.last }
    /// Dev aid: presses its primary button (Start project, Start worker).
    func devSubmit() { onSubmit?() }
    /// Dev aid: types `text` into field `i`.
    func devType(_ i: Int, _ text: String) {
        guard fields.indices.contains(i) else { return }
        fields[i].stringValue = text
        redraw()
    }
}

enum ProjectSheets {
    // MARK: New project

    /// The New project sheet for `tab` (its folder and name filled in); `start` gets what was chosen.
    static func newProject(for tab: TabSession, in window: NSWindow?, start: @escaping (ProjectSetup) -> Void) {
        let pane = tab.focusedPane
        let folder = pane.currentDirectory ?? NSHomeDirectory()
        let home = NSHomeDirectory()
        let sheet = ProjectSheet(width: 560)
        let folderField = sheet.field(FilePaths.abbreviate(folder, home: home), placeholder: "~/Projects/…")
        let nameField = sheet.field((folder as NSString).lastPathComponent, placeholder: "Name")
        let messageField = sheet.field("", placeholder: "What should the Lead work on? (You can tell it later, too.)", mono: true, lines: 4)
        let atMostField = sheet.field("4", placeholder: "4")
        atMostField.alignment = .center
        var mode = 2, include = 0
        // The folder's git state, read once it's known: "git repo · on main · 2 uncommitted files".
        var facts: (repo: Bool, branch: String?, uncommitted: Int)?
        func readFacts(_ dir: String) {
            DispatchQueue.global(qos: .userInitiated).async {
                let r = Projects.sh("git rev-parse --abbrev-ref HEAD && git status --porcelain | wc -l", in: dir, timeout: 5)
                let lines = r.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                DispatchQueue.main.async {
                    facts = r.ok && lines.count >= 2 ? (true, lines[0], Int(lines[1]) ?? 0) : (false, nil, 0)
                    sheet.redraw()
                }
            }
        }
        readFacts(folder)
        let modes: [(title: String, mode: String, hint: String)] = [
            ("Ask first", "manual", "Each one stops to ask before it edits a file or runs a command: you answer in its tab."),
            ("Edit files", "acceptEdits", "Each edits files without asking, and asks before it runs a command."),
            ("Edit and run", "auto", "Each edits and runs what it needs without stopping to ask; in its own worktree, its edits can't touch your checkout."),
        ]
        let submit = {
            let raw = folderField.stringValue.trimmingCharacters(in: .whitespaces)
            let dir = (raw.hasPrefix("~") ? home + raw.dropFirst() : raw)
            var isDir: ObjCBool = false
            guard !dir.isEmpty, FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return NSSound.beep() }
            let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let n = min(ProjectTools.maxWorkers, max(1, Int(atMostField.stringValue.trimmingCharacters(in: .whitespaces)) ?? 4))
            let setup = ProjectSetup(folder: dir, name: name.isEmpty ? (dir as NSString).lastPathComponent : name,
                                     firstMessage: messageField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                                     mode: modes[mode].mode, includeChanges: include == 1, uncommitted: facts?.uncommitted ?? 0, atMost: n)
            sheet.close()
            start(setup)
        }
        sheet.onSubmit = submit
        sheet.layoutCard = { s, c, r in
            let th = c.th, pad: CGFloat = 26, inner = r.width - pad * 2
            var y: CGFloat = 24
            c.symbol("star", NSRect(x: pad, y: y + 2, width: 16, height: 20), th.accent, size: 14, weight: .semibold)
            c.text("New project", .systemFont(ofSize: 18, weight: .bold), th.foreground, x: pad + 26, y: y, width: inner - 140)
            y += 40
            // Folder and name, side by side.
            let nameW: CGFloat = 200, folderW = inner - nameW - 14
            c.fieldLabel("Folder", x: pad, y: y, width: folderW)
            c.fieldLabel("Name", x: pad + folderW + 14, y: y, width: nameW)
            y += 22
            s.place(folderField, in: NSRect(x: pad, y: y, width: folderW, height: 36), on: c)
            s.place(nameField, in: NSRect(x: pad + folderW + 14, y: y, width: nameW, height: 36), on: c)
            y += 42
            let said: String
            if let f = facts {
                said = f.repo ? "git repo · on \(f.branch ?? "?") · \(f.uncommitted == 0 ? "nothing uncommitted" : "\(f.uncommitted) uncommitted file\(f.uncommitted == 1 ? "" : "s")")"
                    : "Not a git repository: workers share the folder, each keeping to its own files."
            } else {
                said = "Looking at the folder…"
            }
            y += c.hint(said, x: pad, y: y, width: inner) + 16
            c.fieldLabel("First message to the Lead", extra: "(optional)", x: pad, y: y, width: inner)
            y += 22
            s.place(messageField, in: NSRect(x: pad, y: y, width: inner, height: 92), on: c)
            y += 92 + 22
            c.line(y, from: pad, to: pad + inner, th.foreground.withAlphaComponent(th.isDark ? 0.10 : 0.12))
            y += 18
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: th.dimText, .kern: 11.5 * 0.07]
            if c.visible(NSRect(x: pad, y: y, width: inner, height: 16)) { ("WORKERS" as NSString).draw(at: NSPoint(x: pad, y: y), withAttributes: attrs) }
            y += 28
            c.fieldLabel("What they may do without asking", x: pad, y: y, width: inner)
            y += 24
            c.segments(modes.map(\.title), picked: mode, id: "mode", x: pad, y: y, width: inner) { mode = $0; s.redraw() }
            y += 40
            y += c.hint(modes[mode].hint, x: pad, y: y, width: inner) + 18
            c.fieldLabel("Start them from", x: pad, y: y, width: inner)
            y += 24
            let n = facts?.uncommitted ?? 0
            if n > 0 {
                c.segments(["Last commit", "Include my \(n) change\(n == 1 ? "" : "s")"], picked: include, id: "from", x: pad, y: y, width: inner) { include = $0; s.redraw() }
            } else {
                c.segments(["Last commit"], picked: 0, id: "from", x: pad, y: y, width: inner) { _ in }
            }
            y += 48
            c.fieldLabel("At most", x: pad, y: y + 9, width: 80)
            s.place(atMostField, in: NSRect(x: pad + 70, y: y, width: 60, height: 36), on: c)
            c.text("workers at once (each one costs its own tokens)", .systemFont(ofSize: 12.5), th.foreground.withAlphaComponent(0.75), x: pad + 144, y: y + 9, width: inner - 144)
            y += 36 + 26
            c.text("Or right-click any tab › New Project Here", ProjectFormCanvas.hintFont, th.dimText, x: pad, y: y + 8, width: inner - 230)
            let w = c.sheetButton("Start project", id: "start", right: pad + inner, y: y, primary: true) { submit() }
            c.sheetButton("Cancel", id: "cancel", right: pad + inner - w - 10, y: y, primary: false) { s.close() }
            return y + 32 + 24
        }
        sheet.show(in: window)
    }

    // MARK: New worker

    /// Watches for "+ New worker" (solanumAddWorker, with the Lead's pane) wherever it's pressed.
    static func observe() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: Notification.Name("solanumAddWorker"), object: nil, queue: .main) { n in
            guard let lead = n.object as? TerminalView else { return }
            addWorker(to: lead)
        }
    }
    private static var observer: NSObjectProtocol?

    /// The New worker sheet for the project whose Lead runs in `lead`.
    static func addWorker(to lead: TerminalView) {
        guard let tab = lead.tab, let g = tab.group, let p = g.project, let column = tab.owner as? TabColumn else { return }
        let taken = Set(column.tabs(in: g).compactMap { $0.worker?.name })
        let suggested = (1...20).map { "worker-\($0)" }.first { !taken.contains($0) } ?? "worker"
        let sheet = ProjectSheet(width: 520)
        let nameField = sheet.field("", placeholder: suggested)
        let taskField = sheet.field("", placeholder: "What it should do, and how to check it", mono: true, lines: 4)
        let filesField = sheet.field("", placeholder: "Sources/Export/**, docs/export.md", mono: true)
        var own = true
        var problem: String?
        var starting = false
        let submit = {
            guard !starting else { return }
            let name = ProjectTools.cleanName(nameField.stringValue.isEmpty ? suggested : nameField.stringValue) ?? suggested
            let task = taskField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !task.isEmpty else { problem = "Give it a task."; return sheet.redraw() }
            var worker: [String: Any] = ["name": name, "task": task, "worktree": own]
            let files = filesField.stringValue.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if !own, !files.isEmpty { worker["files"] = files }
            var args: [String: Any] = ["workers": [worker], "worktrees": own]
            if let mode = ProjectSetup.chosen[p.leadPane]?.mode { args["mode"] = mode }
            starting = true
            problem = nil
            sheet.redraw()
            Projects.call("start_workers", args, for: lead) { reply, error in
                starting = false
                if error {
                    problem = reply
                    return sheet.redraw()
                }
                sheet.close()
                Projects.tell(lead, "[Solanum] The user started a worker of their own, \(name), with this task: \"\(task)\". It reports to you when it's done, like the others.")
            }
        }
        sheet.onSubmit = submit
        sheet.layoutCard = { s, c, r in
            let th = c.th, pad: CGFloat = 26, inner = r.width - pad * 2
            var y: CGFloat = 24
            c.text("New worker", .systemFont(ofSize: 18, weight: .bold), th.foreground, x: pad, y: y, width: inner)
            c.text(p.name, ProjectFormCanvas.hintFont, th.dimText, x: pad, y: y + 3, width: inner, align: .right)
            y += 38
            c.fieldLabel("Name", x: pad, y: y, width: inner)
            y += 22
            s.place(nameField, in: NSRect(x: pad, y: y, width: inner, height: 36), on: c)
            y += 36 + 16
            c.fieldLabel("Task", x: pad, y: y, width: inner)
            y += 22
            s.place(taskField, in: NSRect(x: pad, y: y, width: inner, height: 92), on: c)
            y += 92 + 18
            let name = ProjectTools.cleanName(nameField.stringValue.isEmpty ? suggested : nameField.stringValue) ?? suggested
            y += c.checkbox("Own worktree", detail: own ? "solanum/\(name)" : "Works in the Lead's folder, on the files below", on: own, id: "own",
                            x: pad, y: y, width: inner, mono: own) { own.toggle(); s.redraw() } + 14
            if !own {
                c.fieldLabel("Its files", extra: "(paths or globs; others' edits there are refused)", x: pad, y: y, width: inner)
                y += 22
                s.place(filesField, in: NSRect(x: pad, y: y, width: inner, height: 36), on: c)
                y += 36 + 14
                filesField.isHidden = false
            } else {
                filesField.isHidden = true
            }
            y += c.checkbox("Reports to the Lead", detail: "Its result and questions go to the Lead's chat", on: true, id: "reports",
                            x: pad, y: y, width: inner) {} + 18
            if let problem {
                y += c.paragraph(problem, ProjectFormCanvas.hintFont, th.red, x: pad, y: y, width: inner) + 12
            }
            c.text(starting ? "Starting…" : own ? "Starts from the Lead's last commit" : "Works in the Lead's folder as it is", ProjectFormCanvas.hintFont, th.dimText, x: pad, y: y + 8, width: inner - 230)
            let w = c.sheetButton("Start worker", id: "start", right: pad + inner, y: y, primary: true, enabled: !starting) { submit() }
            c.sheetButton("Cancel", id: "cancel", right: pad + inner - w - 10, y: y, primary: false) { s.close() }
            return y + 32 + 24
        }
        sheet.show(in: lead.window)
    }

    // MARK: The toast

    /// "This tab is now a project · Undo" at the top right of the window (under the agents pill), for a few seconds.
    static func promoted(_ g: TabGroup, in column: TabColumn, undo: @escaping () -> Void) {
        guard let content = column.owner?.window?.contentView else { return }
        content.subviews.compactMap { $0 as? ProjectToast }.forEach { $0.removeFromSuperview() }
        let t = ProjectToast(group: g, undo: undo)
        let size = t.fitting
        t.frame = NSRect(x: content.bounds.maxX - size.width - 16, y: content.isFlipped ? 140 : content.bounds.maxY - 140 - size.height,
                         width: size.width, height: size.height)
        t.autoresizingMask = content.isFlipped ? [.minXMargin, .maxYMargin] : [.minXMargin, .minYMargin]
        content.addSubview(t, positioned: .above, relativeTo: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak t] in
            guard let t else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; t.animator().alphaValue = 0 }, completionHandler: { t.removeFromSuperview() })
        }
    }
}

/// The toast's card: the project's chip, what happened, and Undo.
private final class ProjectToast: PageCanvas {
    private weak var group: TabGroup?
    private let name: String
    private let color: NSColor
    private let undo: () -> Void
    private static let chipFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let font = NSFont.systemFont(ofSize: 12.5)
    private static let said = "This tab is now a project"

    init(group: TabGroup, undo: @escaping () -> Void) {
        self.group = group
        name = group.displayName
        color = group.color.color
        self.undo = undo
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    var fitting: NSSize {
        NSSize(width: 14 + PageCanvas.textWidth(name, Self.chipFont) + 18 + 10 + PageCanvas.textWidth(Self.said, Self.font) + 10
                   + PageCanvas.textWidth("Undo", Self.font) + 22 + 12, height: 44)
    }

    override func render() -> CGFloat {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        fill(r, th.background.mix(th.isDark ? .white : .black, th.isDark ? 0.08 : 0.03).withAlphaComponent(0.97), radius: 12)
        stroke(r, th.foreground.withAlphaComponent(th.isDark ? 0.14 : 0.16), radius: 12)
        var x: CGFloat = 14
        let cw = PageCanvas.textWidth(name, Self.chipFont) + 18
        let chip = NSRect(x: x, y: (r.midY - 12).rounded(), width: cw, height: 24)
        fill(chip, color.withAlphaComponent(0.92), radius: 6)
        text(name, Self.chipFont, color.luminance > 0.6 ? NSColor(white: 0.1, alpha: 1) : .white, x: chip.minX, y: chip.minY + 4, width: cw, align: .center)
        x = chip.maxX + 10
        x += text(Self.said, Self.font, th.foreground, x: x, y: r.midY - 8, width: 400) + 10
        let bw = PageCanvas.textWidth("Undo", Self.font) + 22
        let b = NSRect(x: x, y: (r.midY - 12).rounded(), width: bw, height: 24)
        fill(b, th.foreground.withAlphaComponent(hover == "undo" ? 0.14 : 0.08), radius: 6)
        stroke(b, th.foreground.withAlphaComponent(th.isDark ? 0.14 : 0.2), radius: 6)
        text("Undo", Self.font, th.foreground, x: b.minX, y: b.minY + 4, width: bw, align: .center)
        hit(b, "undo") { [weak self] in
            self?.undo()
            self?.removeFromSuperview()
        }
        return bounds.height
    }
}
