import Foundation

extension CoreSelfTest {
    /// Snippets and history files, pasted chunks, indentation (Snippets.swift, PasteChunks.swift, Indentation.swift).
    static func snippetsAndPaste(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        _ = check
    }
}
