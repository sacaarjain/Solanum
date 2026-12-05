import Foundation

/// One row of the command palette.
struct PaletteItem {
    let title: String
    /// What it belongs to, shown dim on the right.
    var category = ""
    var shortcut = ""
    var isHeader = false
    /// A header shown as written (a file's path), rather than in capitals.
    var keepsCase = false
    /// Go to Folder: what Tab puts in the field, to go into this folder rather than open it.
    var completion: String?
    var run: () -> Void = {}
    /// What Ctrl+Enter runs instead (Go to Folder: a new tab; Search in Project Folder with Replace open: replace in its file).
    var alternate: (() -> Void)?
    /// What Alt+Enter runs instead (Search in Project Folder with Replace open: replace on its line).
    var optionAlternate: (() -> Void)?
    /// More it's found by, as words in it (not fuzzily, as the title is): a setting's description and config key.
    var keywords: String?
    /// Listed only once something's typed (the settings), so the list with nothing typed stays the commands.
    var searchOnly = false

    // Written out, so a trailing closure is always `run`: the memberwise one would give it to `alternate`.
    init(title: String, category: String = "", shortcut: String = "", isHeader: Bool = false, run: @escaping () -> Void = {}) {
        self.title = title
        self.category = category
        self.shortcut = shortcut
        self.isHeader = isHeader
        self.run = run
    }

    static func header(_ title: String) -> PaletteItem { PaletteItem(title: title, isHeader: true) }

    /// Tells a command from others of the same name, for remembering what was run.
    var recentKey: String { category + " › " + title }
}

/// What the palette knows, with nothing about drawing: the commands, what's typed, and what that leaves.
final class PaletteModel {
    static let maxRows = 10
    static let maxRecents = 5

    let items: [PaletteItem]
    /// Go to Folder: rows worked out from what's typed, instead of `items` filtered.
    private let live: ((String) -> [PaletteItem])?
    /// Shown in the empty field.
    let placeholder: String
    /// The field's glyph (Segoe Fluent Icons).
    let icon: UInt16
    /// Shown when there are no rows.
    let emptyMessage: String
    private(set) var recents: [String]
    /// The field, as every field in the app: selecting, by word, and its own undo.
    private(set) var field = TextFieldState("")
    /// The search, also while the replace field's being typed in (then `field` is that one, and this the other).
    var query: String { editingReplace ? other.text : field.text }
    /// What's typed in the field being typed in: the search, or the replacement.
    var fieldText: String { field.text }

    /// Search in Project Folder's find bar, as on the Mac: VS Code's toggles and its replace field. Nil elsewhere.
    final class Find {
        var options = SearchOptions()
        var replaceShown = false
        /// The options changed: search again.
        var onChange: (() -> Void)?
        /// Replace All (Enter in the replace field, its button, or Ctrl+Shift+Enter), with the replacement.
        var onReplaceAll: ((String) -> Void)?
    }
    var find: Find?
    /// Typing goes to the replace field (Tab switches).
    private(set) var editingReplace = false
    /// The field not being typed in.
    private var other = TextFieldState("")
    var replacement: String { editingReplace ? field.text : other.text }

    /// Tab: between the search and the replace field.
    func switchField() {
        guard find?.replaceShown == true || editingReplace else { return }
        swap(&field, &other)
        editingReplace.toggle()
    }

    /// Ctrl+Shift+H, or the chevron: the replace field shown (and typed in) or hidden.
    func toggleReplace() {
        guard let f = find else { return }
        f.replaceShown.toggle()
        if f.replaceShown != editingReplace {
            swap(&field, &other)
            editingReplace.toggle()
        }
    }

    func toggleOption(_ key: WritableKeyPath<SearchOptions, Bool>) {
        guard let f = find else { return }
        f.options[keyPath: key].toggle()
        f.onChange?()
    }

    /// What was just done ("Replaced 5 in 2 files"), shown with the count until the search changes.
    private(set) var note: String?
    func setNote(_ s: String?) { note = s }

    /// Puts `text` in the replace field (opened again after replacing).
    func setReplacement(_ text: String) {
        if editingReplace { field.setText(text) } else { other.setText(text) }
    }
    /// In characters.
    var caret: Int { field.caret }
    /// Where a selection in the field started; the caret is its other end. Nil when nothing's selected.
    var anchor: Int? { field.anchor }
    private(set) var rows: [PaletteItem] = []
    private(set) var selected = 0
    private(set) var scrollTop = 0

    init(items: [PaletteItem], recents: [String] = [], placeholder: String = "Type a command…", icon: UInt16 = 0xE721,
         emptyMessage: String = "No matching commands") {
        self.items = items
        self.recents = recents
        live = nil
        self.placeholder = placeholder
        self.icon = icon
        self.emptyMessage = emptyMessage
        refilter()
    }

    /// A palette whose rows come from what's typed, starting with `query` in the field.
    init(query: String, placeholder: String, icon: UInt16, emptyMessage: String, live: @escaping (String) -> [PaletteItem]) {
        items = []
        recents = []
        self.live = live
        self.placeholder = placeholder
        self.icon = icon
        self.emptyMessage = emptyMessage
        field = TextFieldState(query)
        refilter()
    }

    var isLive: Bool { live != nil }

    /// Puts `text` in the field, the caret at its end.
    func setQuery(_ text: String) {
        field.setText(text)
        refilter()
    }

    // MARK: Selecting

    /// The characters selected in the field, if any.
    var selection: Range<Int>? { field.selection }
    var selectedText: String? { field.selectedText }
    func selectAll() { field.selectAll() }

    /// The word around a character (a double-click), or the run of spaces there.
    func selectWord(at index: Int) { field.selectWord(at: index) }

    /// Takes out what's selected. False if nothing was.
    @discardableResult
    func deleteSelection() -> Bool {
        guard field.deleteSelection() else { return false }
        refilter()
        return true
    }

    /// The start of the word before the caret, or the end of the one after it (Ctrl+Left and Ctrl+Right).
    func wordBoundary(from position: Int, forward: Bool) -> Int { field.wordBoundary(from: position, forward: forward) }

    /// Ctrl+Z and Ctrl+Y (or Ctrl+Shift+Z) in the field.
    func undo() { if field.undo() { refilter() } }
    func redo() { if field.redo() { refilter() } }

    /// Works the rows out again for the same query (a folder's listing has come), keeping the selection where it can.
    func refresh() {
        let was = selected
        refilter()
        if rows.indices.contains(was), !rows[was].isHeader { select(was) }
    }

    var selectedItem: PaletteItem? { rows.indices.contains(selected) && !rows[selected].isHeader ? rows[selected] : nil }
    var visibleRowCount: Int { min(rows.count, Self.maxRows) }

    // MARK: Typing

    /// Typing over a selection replaces it.
    func insert(_ text: String) {
        field.insert(text)
        refilter()
    }

    func deleteBackward(word: Bool = false) {
        let before = query
        field.deleteBackward(word: word)
        if query != before { refilter() }
    }

    /// Everything before the caret, as ⌘⌫ does on the Mac.
    func deleteToStart() {
        let before = query
        field.deleteToStart()
        if query != before { refilter() }
    }

    func deleteForward(word: Bool = false) {
        let before = query
        field.deleteForward(word: word)
        if query != before { refilter() }
    }

    /// With `extend` (Shift held), the selection grows or shrinks from where it started; without, a selection collapses
    /// to its start or end, as text fields do, and the caret moves from there.
    func moveCaret(by delta: Int, extend: Bool = false) { field.move(by: delta, extend: extend) }
    func moveCaret(to position: Int, extend: Bool = false) { field.move(to: position, extend: extend) }
    var textBeforeCaret: String { field.beforeCaret }

    // MARK: Moving through the list

    /// Steps over headers, and stays put past either end.
    func moveSelection(by delta: Int) {
        var next = selected + delta
        let step = delta < 0 ? -1 : 1
        while rows.indices.contains(next), rows[next].isHeader { next += step }
        guard rows.indices.contains(next) else {
            // A page past the end lands on the last or first row there is, rather than nowhere; one step past either end
            // goes round to the other.
            if abs(delta) > 1 { select(delta < 0 ? firstSelectable : lastSelectable) } else { select(delta < 0 ? lastSelectable : firstSelectable) }
            return
        }
        select(next)
    }

    func select(_ row: Int) {
        guard rows.indices.contains(row), !rows[row].isHeader else { return }
        selected = row
        if selected < scrollTop { scrollTop = selected }
        if selected >= scrollTop + Self.maxRows { scrollTop = selected - Self.maxRows + 1 }
        // A header just above the first row is worth showing with it.
        if scrollTop > 0, selected == scrollTop, rows[scrollTop - 1].isHeader { scrollTop -= 1 }
    }

    func scroll(by delta: Int) {
        scrollTop = min(max(scrollTop + delta, 0), max(rows.count - Self.maxRows, 0))
    }

    private var firstSelectable: Int { rows.firstIndex { !$0.isHeader } ?? 0 }
    private var lastSelectable: Int { rows.lastIndex { !$0.isHeader } ?? 0 }

    /// Records the selected command as the most recent. The list to keep is `recents`.
    func noteRun(_ item: PaletteItem) {
        recents.removeAll { $0 == item.recentKey }
        recents.insert(item.recentKey, at: 0)
        if recents.count > Self.maxRecents { recents.removeLast(recents.count - Self.maxRecents) }
    }

    // MARK: Filtering

    private func refilter() {
        if let live {
            rows = live(query)
            scrollTop = 0
            selected = firstSelectable
            select(selected)
            return
        }
        let needle = Array(query.lowercased().filter { $0 != " " })
        if needle.isEmpty {
            // The last few run go on top, then everything.
            let listed = items.filter { !$0.searchOnly }
            let known = recents.compactMap { key in listed.first { $0.recentKey == key } }
            rows = known.isEmpty ? listed : [.header("Recently used")] + known + [.header("All commands")] + listed
        } else {
            let words = query.lowercased().split(separator: " ").map(String.init)
            let scored = items.enumerated().compactMap { index, item -> (item: PaletteItem, score: Int, index: Int)? in
                let inTitle = Self.score(needle, item.title)
                let inBoth = Self.score(needle, item.category + " " + item.title)
                guard let best = [inTitle.map { $0 + 8 }, inBoth].compactMap({ $0 }).max() else {
                    // Every word typed in its description: listed below what matched by name.
                    if let k = item.keywords?.lowercased(), !words.isEmpty, words.allSatisfy({ k.contains($0) }) { return (item, Int.min / 2, index) }
                    return nil
                }
                return (item, best, index)
            }
            rows = scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }.map(\.item)
        }
        scrollTop = 0
        selected = firstSelectable
        select(selected)
    }

    /// Fuzzy matching, as on the Mac: the query's characters in order, with points for runs of them and for word starts.
    static func score(_ query: [Character], _ text: String) -> Int? {
        let t = Array(text.lowercased())
        var ti = 0, total = 0, prev = -2
        for qc in query {
            var found = false
            while ti < t.count {
                if t[ti] == qc {
                    var s = 1
                    if ti == prev + 1 { s += 6 }
                    if ti == 0 || " ›:-/".contains(t[ti - 1]) { s += 8 }
                    total += s
                    prev = ti
                    ti += 1
                    found = true
                    break
                }
                ti += 1
            }
            if !found { return nil }
        }
        return total * 4 - t.count
    }
}

/// Where the palette goes in a window: centered at its full height, and staying there as it shrinks while typing, so the
/// field doesn't move.
struct PaletteLayout {
    let windowWidth: Float, windowHeight: Float, scale: Float, rowCount: Int
    /// Search in Project Folder: room for its toggles beside the field, and its replace row under it when shown.
    var find = false
    var replaceShown = false

    var rowHeight: Float { (34 * scale).rounded() }
    private var fieldHeight: Float { (52 * scale).rounded() }
    private var replaceHeight: Float { replaceShown ? (40 * scale).rounded() : 0 }
    private var head: Float { fieldHeight + replaceHeight }
    private var bottom: Float { (12 * scale).rounded() }

    var panel: UIRect {
        let width = min(((find ? 700 : 620) * scale).rounded(), windowWidth - 24 * scale)
        let full = head + Float(PaletteModel.maxRows) * rowHeight + bottom
        let top = max(12 * scale, ((windowHeight - full) / 2).rounded())
        let height = head + Float(min(max(rowCount, 1), PaletteModel.maxRows)) * rowHeight + bottom
        return UIRect(x: ((windowWidth - width) / 2).rounded(), y: top, width: width, height: height)
    }

    var field: UIRect {
        let p = panel, inset = (42 * scale).rounded()
        return UIRect(x: p.x + inset, y: p.y, width: p.width - inset - 16 * scale - (find ? togglesWidth + 10 * scale : 0), height: fieldHeight)
    }
    var icon: UIRect { UIRect(x: panel.x + 14 * scale, y: panel.y, width: 20 * scale, height: fieldHeight) }
    var dividerY: Float { panel.y + head - 1 }

    // Search in Project Folder's find bar.
    private var togglesWidth: Float { (3 * 28 + 2 * 4) * scale }
    /// Aa, ab and .*, at the right of the field.
    func toggle(_ i: Int) -> UIRect {
        let size = 28 * scale, h = 24 * scale
        let x0 = panel.maxX - 16 * scale - togglesWidth
        return UIRect(x: (x0 + Float(i) * (size + 4 * scale)).rounded(), y: (panel.y + (fieldHeight - h) / 2).rounded(), width: size, height: h)
    }
    var replaceAllButton: UIRect {
        let w = 104 * scale, h = 28 * scale
        return UIRect(x: panel.maxX - 16 * scale - w, y: (panel.y + fieldHeight + (replaceHeight - h) / 2 - 4 * scale).rounded(), width: w, height: h)
    }
    var replaceField: UIRect {
        let inset = (42 * scale).rounded()
        return UIRect(x: panel.x + inset, y: panel.y + fieldHeight - 8 * scale, width: replaceAllButton.x - panel.x - inset - 10 * scale, height: replaceHeight)
    }

    /// A row on screen, counted from the first one showing.
    func row(_ visible: Int) -> UIRect {
        let inset = (6 * scale).rounded()
        return UIRect(x: panel.x + inset, y: panel.y + head + (4 * scale).rounded() + Float(visible) * rowHeight,
                      width: panel.width - inset * 2, height: rowHeight)
    }

    /// The row at a point, counted from the first one showing.
    func visibleRow(atX x: Float, y: Float) -> Int? {
        for i in 0..<min(rowCount, PaletteModel.maxRows) where row(i).contains(x, y) { return i }
        return nil
    }
}
