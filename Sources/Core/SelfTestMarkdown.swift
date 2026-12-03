import Foundation

extension CoreSelfTest {
    /// Markdown documents and links in text (MarkdownDoc.swift, TextLinks.swift).
    static func markdownDocs(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        _ = check
    }
}
