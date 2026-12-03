import Foundation

extension CoreSelfTest {
    /// Git pages: a commit's report, diff lines, and the graph's filters (GitStatusReport.swift, GitGraphFilter.swift).
    static func gitPages(_ results: Results) {
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") { results.check(name, cond, detail()) }
        _ = check
    }
}
