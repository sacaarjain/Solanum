import Foundation
import WinSDK

/// The window test's "caret:" steps: a form's own caret blinks as slowly as any other, and the system's, which is only there
/// to place an IME's window, never shows over it. Windows draws that one itself, so no picture of the window has it: its
/// state is asked of Windows (GetGUIThreadInfo) at every tick.
func caretWindowTest(window: TerminalWindow) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("caret: " + name, action, done)) }
    /// Whether the window has the system caret, and whether it shows (GUI_CARETBLINKING).
    func system() -> (made: Bool, shows: Bool) {
        var info = GUITHREADINFO()
        info.cbSize = DWORD(MemoryLayout<GUITHREADINFO>.size)
        guard GetGUIThreadInfo(GetCurrentThreadId(), &info) else { return (false, false) }
        return (info.hwndCaret != nil, info.flags & 1 != 0)
    }
    var since = Date(), blinks = 0, looks = 0, made = 0, shows = 0, frames = 0, result: Bool?

    // Why it showed: what Windows does with one made between BeginPaint and EndPaint, and with one made after. Only said.
    step("(how Windows treats one made within a frame)", {
        window.focusForTest()
        var said: [String] = []
        for within in [true, false] {
            InvalidateRect(window.hwnd, nil, false)
            var ps = PAINTSTRUCT()
            _ = BeginPaint(window.hwnd, &ps)
            if within { _ = CreateCaret(window.hwnd, nil, 1, 20) }
            EndPaint(window.hwnd, &ps)
            if !within { _ = CreateCaret(window.hwnd, nil, 1, 20) }
            said.append("made \(within ? "within" : "after") a frame: " + (system().shows ? "shows" : "hidden"))
            DestroyCaret()
        }
        print("    " + said.joined(separator: "; "))
        window.agentsChanged()
    }, done: { true })
    for (name, field) in [("New project", 0), ("New project, its message", 2)] {
        step("\(name): one caret, blinking slowly", {
            if window.sheet == nil { ProjectSheetsWindows.newProject(for: window.activePane, in: window) { _ in } }
            if let s = window.sheet { s.focus(s.fields[field]) }
            window.redrawNowForTest()
            (since, blinks, looks, made, shows, frames, result) = (Date(), window.caretBlinks, 0, 0, 0, window.paints, nil)
        }, done: {
            if let result { return result }
            let now = system()
            looks += 1
            if now.made { made += 1 }
            if now.shows { shows += 1 }
            guard Date().timeIntervalSince(since) >= 3 else { return false }
            let n = window.caretBlinks - blinks
            print("    \(name), 3 s: came or went \(n) times in \(window.paints - frames) frames; the system's was there \(made) of \(looks) looks, and showed in \(shows)")
            result = n <= 8 && made > 0 && shows == 0
            return result!
        })
    }
    step("(the form closed, the system's gone)", { if let s = window.sheet { window.closeSheet(s) } }, done: { window.sheet == nil && !system().made })
    return steps
}
