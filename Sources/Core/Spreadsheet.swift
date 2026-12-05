import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// Spreadsheets in the file editor (SpreadsheetView.swift draws them): CSV and TSV read as rows of cells, and an .xlsx
// workbook's sheets read from its XML (the app unzips it). Foundation only: Windows reads it too.

enum Spreadsheet {
    struct Sheet: Equatable {
        var name: String
        var rows: [[String]]
    }

    static let textExtensions: Set<String> = ["csv", "tsv", "tab", "psv"]
    static let workbookExtensions: Set<String> = ["xlsx", "xlsm"]

    static func isSheet(path: String) -> Bool {
        let ext = path.split(separator: ".").last.map { $0.lowercased() } ?? ""
        return textExtensions.contains(ext) || workbookExtensions.contains(ext)
    }

    static func isWorkbook(path: String) -> Bool {
        workbookExtensions.contains(path.split(separator: ".").last.map { $0.lowercased() } ?? "")
    }

    /// The column's letters: 0 → A, 25 → Z, 26 → AA.
    static func columnName(_ i: Int) -> String {
        var n = i + 1, s = ""
        while n > 0 {
            let r = (n - 1) % 26
            s = String(UnicodeScalar(UInt8(65 + r))) + s
            n = (n - 1) / 26
        }
        return s
    }

    /// "C12" → column 2, row 11 (from 0).
    static func cellRef(_ ref: String) -> (col: Int, row: Int)? {
        var col = 0, row = 0, letters = 0
        for u in ref.unicodeScalars {
            if u.value >= 65 && u.value <= 90 { col = col * 26 + Int(u.value - 64); letters += 1 }
            else if u.value >= 48 && u.value <= 57 { row = row * 10 + Int(u.value - 48) }
            else { return nil }
        }
        guard letters > 0, row > 0 else { return nil }
        return (col - 1, row - 1)
    }

    // MARK: CSV

    /// The separator: a tab for .tsv, else whichever of , ; | \t is most common in the first lines (outside quotes).
    static func delimiter(path: String, sample: String) -> Character {
        let ext = path.split(separator: ".").last.map { $0.lowercased() } ?? ""
        if ext == "tsv" || ext == "tab" { return "\t" }
        if ext == "psv" { return "|" }
        var counts: [Character: Int] = [",": 0, ";": 0, "\t": 0, "|": 0]
        var quoted = false, lines = 0
        for ch in sample.prefix(20_000) {
            if ch == "\"" { quoted.toggle() }
            else if !quoted, ch == "\n" { lines += 1; if lines > 20 { break } }
            else if !quoted, counts[ch] != nil { counts[ch]! += 1 }
        }
        return counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key != "," }?.key ?? ","
    }

    /// Rows of cells (RFC 4180: quoted cells hold separators, newlines and "" for a quote), up to `maxRows`.
    static func csv(_ text: String, delimiter: Character, maxRows: Int = 1_000_000) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var cell = ""
        var quoted = false
        var it = text.makeIterator()
        var pending: Character?
        func next() -> Character? {
            if let p = pending { pending = nil; return p }
            return it.next()
        }
        while let ch = next() {
            if quoted {
                if ch == "\"" {
                    if let n = next() {
                        if n == "\"" { cell.append("\"") } else { quoted = false; pending = n }
                    } else { quoted = false }
                } else { cell.append(ch) }
            } else if ch == "\"" && cell.isEmpty {
                quoted = true
            } else if ch == delimiter {
                row.append(cell)
                cell = ""
            } else if ch == "\n" || ch == "\r\n" || ch == "\r" {
                row.append(cell)
                cell = ""
                rows.append(row)
                row = []
                if rows.count >= maxRows { return rows }
            } else {
                cell.append(ch)
            }
        }
        if !cell.isEmpty || !row.isEmpty {
            row.append(cell)
            rows.append(row)
        }
        // A UTF-8 byte-order mark isn't part of the first cell.
        if let first = rows.first?.first, first.hasPrefix("\u{FEFF}") { rows[0][0] = String(first.dropFirst()) }
        return rows
    }

    /// How a CSV file is written: kept from how it was read, so saving changes only the cells changed.
    struct TextFormat: Equatable {
        var delimiter: Character
        var newline: String
        var endsWithNewline: Bool
        var bom: Bool
    }

    /// Rows written as CSV: a cell with the separator, a quote, a line break, or spaces at its ends is quoted (its
    /// quotes doubled).
    static func csvText(_ rows: [[String]], format: TextFormat) -> String {
        let sep = String(format.delimiter)
        func quote(_ s: String) -> String {
            let needs = s.contains(format.delimiter) || s.contains("\"") || s.contains("\n") || s.contains("\r")
                || s.first == " " || s.last == " "
            return needs ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
        }
        let body = rows.map { $0.map(quote).joined(separator: sep) }.joined(separator: format.newline)
        return (format.bom ? "\u{FEFF}" : "") + body + (format.endsWithNewline ? format.newline : "")
    }

    // MARK: xlsx

    /// The workbook's sheets in order: each one's name and its part's path in the archive ("xl/worksheets/sheet1.xml").
    static func sheets(workbook: Data, rels: Data) -> [(name: String, part: String)] {
        let wb = XMLElements(data: workbook, names: ["sheet"])
        let rl = XMLElements(data: rels, names: ["Relationship"])
        var targets: [String: String] = [:]
        for r in rl.found { if let id = r["Id"], let t = r["Target"] { targets[id] = t } }
        return wb.found.compactMap { s in
            guard let name = s["name"], let id = s["r:id"] ?? s.first(where: { $0.key.hasSuffix(":id") })?.value, let t = targets[id] else { return nil }
            let part = t.hasPrefix("/") ? String(t.dropFirst()) : "xl/" + t
            return (name, part)
        }
    }

    /// The shared strings, in order (a rich-text string's runs joined).
    static func sharedStrings(_ data: Data) -> [String] {
        let p = SharedStringsReader()
        let parser = XMLParser(data: data)
        parser.delegate = p
        parser.parse()
        return p.strings
    }

    /// A sheet's cells as rows (gaps filled with empty cells), up to `maxRows`.
    static func rows(sheet data: Data, shared: [String], maxRows: Int = 1_000_000) -> [[String]] {
        let p = SheetReader(shared: shared, maxRows: maxRows)
        let parser = XMLParser(data: data)
        parser.delegate = p
        parser.parse()
        return p.rows
    }

    /// A number as a spreadsheet shows it: whole numbers without ".0", others to 10 significant digits.
    static func number(_ s: String) -> String {
        guard let d = Double(s), d.isFinite else { return s }
        if d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
        var t = String(format: "%.10g", d)
        if t.contains("e") { return t }
        if t.contains(".") { while t.hasSuffix("0") { t.removeLast() }; if t.hasSuffix(".") { t.removeLast() } }
        return t
    }
}

/// The attributes of each element with one of `names`.
private final class XMLElements: NSObject, XMLParserDelegate {
    let names: Set<String>
    var found: [[String: String]] = []
    init(data: Data, names: Set<String>) {
        self.names = names
        super.init()
        let p = XMLParser(data: data)
        p.delegate = self
        p.parse()
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        if names.contains(name) { found.append(attributes) }
    }
}

private final class SharedStringsReader: NSObject, XMLParserDelegate {
    var strings: [String] = []
    private var current = ""
    private var inText = false
    private var inPhonetic = false
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        switch name {
        case "si": current = ""
        case "t": inText = !inPhonetic
        case "rPh": inPhonetic = true
        default: break
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { if inText { current += string } }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "si": strings.append(current)
        case "t": inText = false
        case "rPh": inPhonetic = false
        default: break
        }
    }
}

private final class SheetReader: NSObject, XMLParserDelegate {
    let shared: [String]
    let maxRows: Int
    var rows: [[String]] = []
    private var col = 0, row = 0
    private var type = ""
    private var value = ""
    private var reading = false
    init(shared: [String], maxRows: Int) {
        self.shared = shared
        self.maxRows = maxRows
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        switch name {
        case "row":
            if let r = attributes["r"].flatMap(Int.init) { row = r - 1 } else { row = rows.count }
            col = 0
            if row >= maxRows { parser.abortParsing() }
        case "c":
            if let ref = attributes["r"], let at = Spreadsheet.cellRef(ref) { col = at.col; row = at.row }
            type = attributes["t"] ?? ""
            value = ""
        case "v", "t": reading = true
        default: break
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { if reading { value += string } }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "v", "t": reading = false
        case "c":
            let shown: String
            switch type {
            case "s": shown = Int(value).flatMap { shared.indices.contains($0) ? shared[$0] : nil } ?? ""
            case "b": shown = value == "1" ? "TRUE" : "FALSE"
            case "str", "inlineStr", "e": shown = value
            default: shown = value.isEmpty ? "" : Spreadsheet.number(value)
            }
            if !shown.isEmpty {
                while rows.count <= row { rows.append([]) }
                while rows[row].count <= col { rows[row].append("") }
                rows[row][col] = shown
            }
            col += 1
        default: break
        }
    }
}
