import Foundation

/// An agent asking the user to look at a tab, or act in it (highlight_tab, or open_file's and open_tab's `highlight`):
/// why, which agent asked, and when. The tab is lit on the tab bar and the Agents side until the user goes to it, or the
/// agent clears it. Not kept in the saved session: it's for now, and the agent that asked is gone after a restart.
struct TabAttention: Equatable {
    /// Why to look, or what to do there, in a few words (one line).
    let note: String
    /// The asking agent's pane, and its name as the user knows it (a worker's, "Lead", its tab's).
    let by: String
    let byName: String
    let at: Date

    /// The longest note kept; past it, it's cut (with "…").
    static let maxNote = 140
    /// How long a new highlight pulses on the tab bar.
    static let pulse: TimeInterval = 3.6

    init(note: String, by: String, byName: String, at: Date = Date()) {
        self.note = Self.clean(note)
        self.by = by
        self.byName = byName
        self.at = at
    }

    /// Pulsing at `now`: how far through a pulse (0 to 1 and back), or nil once it's done.
    func pulse(at now: Date) -> Double? {
        let t = now.timeIntervalSince(at)
        guard t >= 0, t < Self.pulse else { return nil }
        // Three soft beats.
        return 0.5 - 0.5 * cos(t / Self.pulse * 3 * 2 * .pi)
    }

    /// A note made to fit: one line, its spaces collapsed, at most `maxNote` characters.
    static func clean(_ s: String) -> String {
        let one = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return one.count > maxNote ? String(one.prefix(maxNote - 1)).trimmingCharacters(in: .whitespaces) + "…" : one
    }

    /// What an agent asked for: a note to show, or the highlight taken away.
    enum Ask: Equatable {
        case set(String)
        case clear
    }

    /// highlight_tab's `note` and `clear`, checked.
    static func ask(note: Any?, clear: Any?) -> Result<Ask, ProjectTools.ProjectError> {
        if let c = clear, !(c is Bool) { return .failure(.init("clear is true or false.")) }
        if let n = note, !(n is String) { return .failure(.init("note is a short text: why the user should look, or what to do there.")) }
        if clear as? Bool == true { return .success(.clear) }
        let n = clean(note as? String ?? "")
        guard !n.isEmpty else {
            return .failure(.init("Say why the user should look at it, or what to do there (note), or take a highlight away with clear: true."))
        }
        return .success(.set(n))
    }

    /// What asking does to a tab that has `current`: `showing` when it's the tab the key window shows (the user's
    /// looking at it already, so it isn't lit).
    enum Outcome: Equatable {
        case lit(TabAttention)
        case relit(TabAttention)
        case showing
        case cleared
        case notLit
    }

    static func apply(_ ask: Ask, to current: TabAttention?, showing: Bool, by: String, byName: String, at: Date = Date()) -> Outcome {
        switch ask {
        case .clear:
            return current == nil ? .notLit : .cleared
        case .set(let note):
            if showing { return .showing }
            let a = TabAttention(note: note, by: by, byName: byName, at: at)
            return current == nil ? .lit(a) : .relit(a)
        }
    }
}
