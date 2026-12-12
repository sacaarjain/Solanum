import Foundation

// What's typed in the chat's box (Windows' ChatBox.swift draws it): several lines, the caret and a selection, typing,
// deleting by character or word, moving by line as the box wraps it, and undo. Shift+Enter puts in a new line; Enter
// sends. Foundation only: Windows reads it too.

struct ChatInputText: Equatable {
    private(set) var text = ""
    /// In characters.
    private(set) var caret = 0
    /// Where a selection started; the caret is its other end. Nil when nothing's selected.
    private(set) var anchor: Int?
    /// Where ↑ and ↓ aim, across lines, as far along as the caret was when they started (in characters).
    private var goal: Int?

    private struct Snapshot: Equatable { var text: String; var caret: Int }
    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    /// Typing carries on one step to undo until something else is done.
    private var typing = false

    init(_ text: String = "") {
        self.text = text
        caret = text.count
    }

    var isEmpty: Bool { text.isEmpty }
    var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var selection: Range<Int>? {
        guard let anchor, anchor != caret else { return nil }
        return min(anchor, caret)..<max(anchor, caret)
    }

    var selectedText: String? { selection.map { String(Array(text)[$0]) } }

    /// The caret as a UTF-16 offset (ChatComplete counts those), and a UTF-16 offset as characters.
    var caretUTF16: Int { String(text.prefix(caret)).utf16.count }
    func characters(utf16 n: Int) -> Int {
        var units = 0, count = 0
        for ch in text {
            if units >= n { break }
            units += ch.utf16.count
            count += 1
        }
        return count
    }

    // MARK: Editing

    /// Typed or pasted at the caret, over the selection ("\r\n" and "\r" as new lines).
    mutating func insert(_ s: String) {
        let clean = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard !clean.isEmpty || selection != nil else { return }
        let one = clean.count == 1 && selection == nil && clean != " " && clean != "\n"
        if !(one && typing) { record() }
        replace(selection ?? caret..<caret, with: clean)
        typing = one
    }

    mutating func deleteBackward(word: Bool = false) {
        if let r = selection { record(); return replace(r, with: "") }
        guard caret > 0 else { return }
        record()
        replace((word ? boundary(from: caret, forward: false) : caret - 1)..<caret, with: "")
    }

    mutating func deleteForward(word: Bool = false) {
        if let r = selection { record(); return replace(r, with: "") }
        guard caret < text.count else { return }
        record()
        replace(caret..<(word ? boundary(from: caret, forward: true) : caret + 1), with: "")
    }

    /// The whole text replaced (a message given back to edit, a pick from the "/" list), as one step to undo; the caret
    /// at `caret`, else the end.
    mutating func set(_ s: String, caret at: Int? = nil) {
        guard s != text || at != nil else { return }
        record()
        text = s
        caret = min(max(at ?? s.count, 0), s.count)
        anchor = nil
        goal = nil
    }

    /// Characters `range` replaced by `s` (a "/" or "@" word by the pick), the caret after it.
    mutating func replace(range: Range<Int>, with s: String) {
        record()
        replace(min(range.lowerBound, text.count)..<min(range.upperBound, text.count), with: s)
    }

    private mutating func replace(_ r: Range<Int>, with s: String) {
        var chars = Array(text)
        chars.replaceSubrange(r, with: Array(s))
        text = String(chars)
        caret = r.lowerBound + s.count
        anchor = nil
        goal = nil
    }

    // MARK: Moving

    mutating func move(to position: Int, extend: Bool = false) {
        if extend { if anchor == nil { anchor = caret } } else { anchor = nil }
        caret = min(max(position, 0), text.count)
        if anchor == caret { anchor = nil }
        goal = nil
        typing = false
    }

    /// ← and → (by words with Ctrl); without Shift a selection collapses to its start or end first.
    mutating func move(by delta: Int, extend: Bool = false, word: Bool = false) {
        if !extend, !word, let r = selection { return move(to: delta < 0 ? r.lowerBound : r.upperBound) }
        move(to: word ? boundary(from: caret, forward: delta > 0) : caret + delta, extend: extend)
    }

    mutating func selectAll() {
        anchor = 0
        caret = text.count
        if text.isEmpty { anchor = nil }
    }

    /// ↑ (-1) and ↓ (1) across the lines the box shows. False at the first line going up, or the last going down (the
    /// chat takes those: history, the queue).
    mutating func moveLine(_ d: Int, lines: [ChatText.Line], extend: Bool = false) -> Bool {
        let k = ChatText.line(of: caret, in: lines), to = k + d
        guard lines.indices.contains(to) else { return false }
        let column = goal ?? (caret - lines[k].start)
        let target = lines[to].start + min(column, lines[to].end - lines[to].start)
        move(to: target, extend: extend)
        goal = column
        return true
    }

    /// Home and End: the start or end of the line the caret's on, as the box wraps it.
    mutating func moveToLineEdge(end: Bool, lines: [ChatText.Line], extend: Bool = false) {
        let l = lines[ChatText.line(of: caret, in: lines)]
        move(to: end ? l.end : l.start, extend: extend)
    }

    /// The caret is on the first (or last) line the box shows.
    func onEdgeLine(last: Bool, lines: [ChatText.Line]) -> Bool {
        let k = ChatText.line(of: caret, in: lines)
        return last ? k == lines.count - 1 : k == 0
    }

    /// A press at a character (with Shift, the selection grown to it); a double-click takes the word.
    mutating func press(at index: Int, extend: Bool, clicks: Int = 1) {
        guard clicks == 2 else { return move(to: index, extend: extend) }
        let chars = Array(text)
        guard !chars.isEmpty else { return }
        let i = min(max(index, 0), chars.count - 1)
        let k = Self.kind(chars[i])
        var a = i, b = i + 1
        while a > 0, Self.kind(chars[a - 1]) == k { a -= 1 }
        while b < chars.count, Self.kind(chars[b]) == k { b += 1 }
        anchor = a
        caret = b
    }

    // MARK: Undo

    private mutating func record() {
        undoStack.append(Snapshot(text: text, caret: caret))
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
        typing = false
    }

    @discardableResult
    mutating func undo() -> Bool {
        guard let last = undoStack.popLast() else { return false }
        redoStack.append(Snapshot(text: text, caret: caret))
        (text, caret, anchor, typing) = (last.text, last.caret, nil, false)
        return true
    }

    @discardableResult
    mutating func redo() -> Bool {
        guard let next = redoStack.popLast() else { return false }
        undoStack.append(Snapshot(text: text, caret: caret))
        (text, caret, anchor, typing) = (next.text, next.caret, nil, false)
        return true
    }

    // MARK: Words

    private static func kind(_ c: Character) -> Int { c.isLetter || c.isNumber || c == "_" ? 0 : c.isWhitespace ? 1 : 2 }

    /// The start of the word before `position`, or the end of the one after it (Ctrl+← and Ctrl+→).
    func boundary(from position: Int, forward: Bool) -> Int {
        let chars = Array(text)
        var i = min(max(position, 0), chars.count)
        if forward {
            while i < chars.count, chars[i].isWhitespace { i += 1 }
            guard i < chars.count else { return i }
            let k = Self.kind(chars[i])
            while i < chars.count, Self.kind(chars[i]) == k { i += 1 }
        } else {
            while i > 0, chars[i - 1].isWhitespace { i -= 1 }
            guard i > 0 else { return i }
            let k = Self.kind(chars[i - 1])
            while i > 0, Self.kind(chars[i - 1]) == k { i -= 1 }
        }
        return i
    }
}
