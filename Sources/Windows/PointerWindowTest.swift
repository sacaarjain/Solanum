import Foundation
import WinSDK

/// What the mouse pointer is, looked at every few milliseconds off the window's thread: each time it's another one.
private final class PointerWatch {
    private let lock = NSLock()
    private var on = true, last: UInt?, seen: [String] = []
    private static let known: [(UInt, String)] = [(32512, "arrow"), (32513, "I-beam"), (32514, "wait"), (32649, "hand"), (32650, "busy arrow")].map { id, name in
        (UInt(bitPattern: LoadCursorW(nil, UnsafePointer<WCHAR>(bitPattern: UInt(id)))), name)
    }

    init() {
        _ = Self.known
        startThread { [self] in
            while true {
                lock.lock()
                let go = on
                lock.unlock()
                guard go else { return }
                var info = CURSORINFO()
                info.cbSize = DWORD(MemoryLayout<CURSORINFO>.size)
                if GetCursorInfo(&info) {
                    let now = info.flags == 0 ? 0 : UInt(bitPattern: info.hCursor)
                    lock.lock()
                    if now != last { last = now; seen.append(now == 0 ? "hidden" : Self.known.first { $0.0 == now }?.1 ?? "another") }
                    lock.unlock()
                }
                Sleep(2)
            }
        }
    }

    /// Every one it's been, in order.
    func stop() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        on = false
        return seen
    }
}

/// The window test's "pointer:" steps: with a form open and the pointer left over it, what the pointer is and how often the
/// caret comes and goes over a few seconds, with and without programs started behind it (git is, all the time).
func pointerWindowTest(window: TerminalWindow) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("pointer: " + name, action, done)) }
    var watch: PointerWatch?, since = Date(), blinks = 0, restarts = 0, paints = 0, began = 0, programs: [HiddenProcess] = [], was = POINT()
    let length = 4.0
    /// The pointers the window itself asked for meanwhile, over the same spot (a machine with no mouse shows none).
    var asked: [UInt] = []

    /// Over the form's field `i`, or the card beside its fields.
    func point(atField i: Int?) {
        guard let sheet = window.sheet else { return }
        let r = i.flatMap { sheet.fields[$0].rect } ?? UIRect(x: sheet.card.x, y: sheet.card.y, width: 20, height: 20)
        window.movePointerForTest(x: r.x + r.width / 2, y: r.y + r.height / 2)
    }
    func begin() {
        (since, blinks, restarts, paints, began) = (Date(), window.caretBlinks, window.blinkRestarts, window.paints, HiddenProcess.started)
        asked = []
        watch = PointerWatch()
    }
    func ask() {
        _ = SendMessageW(window.hwnd, Win.WM_SETCURSOR, WPARAM(UInt(bitPattern: window.hwnd)), LPARAM(Win.HTCLIENT) | LPARAM(Win.WM_MOUSEMOVE) << 16)
        let now = UInt(bitPattern: GetCursor())
        if asked.last != now { asked.append(now) }
    }
    /// What went on, said in the log, once the time's up.
    func told(_ what: String) -> (pointers: [String], blinks: Int)? {
        ask()
        guard Date().timeIntervalSince(since) >= length, let w = watch else { return nil }
        watch = nil
        let seen = w.stop(), n = window.caretBlinks - blinks
        print("    \(what), \(length) s: pointer \(seen == ["hidden"] ? "not shown (no mouse here)" : seen.joined(separator: ", ")), the window asked for \(asked.count); the caret came or went \(n) times, its blink began again \(window.blinkRestarts - restarts); "
              + "\(window.paints - paints) frames; \(HiddenProcess.started - began) programs started")
        return (seen, n)
    }
    func start(_ quiet: Bool) {
        HiddenProcess.quietsPointer = quiet
        let shell = (ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows") + "\\System32\\cmd.exe"
        for i in 0..<8 {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3 + Double(i) * 0.4) {
                let p = HiddenProcess(executable: shell, arguments: ["/c", "exit"], extraEnvironment: [:])
                window.runOnWindowThreadPublic { if let p { programs.append(p) } }
            }
        }
    }
    var result: (pointers: [String], blinks: Int)?

    step("a form open, the pointer over a field", {
        GetCursorPos(&was)
        result = nil
        window.focusForTest()
        ProjectSheetsWindows.newProject(for: window.activePane, in: window) { _ in }
        window.redrawNowForTest()
        point(atField: 1)
    }, done: { window.sheet != nil })
    step("it stays one pointer, and the caret blinks as slowly as anywhere", { result = nil; begin() }, done: {
        result = result ?? told("over a field")
        return result.map { $0.pointers.count <= 2 && asked.count == 1 && $0.blinks <= 10 } ?? false
    })
    step("beside the fields too", { result = nil; point(atField: nil); begin() }, done: {
        result = result ?? told("beside them")
        return result.map { $0.pointers.count <= 2 && asked.count == 1 && $0.blinks <= 10 } ?? false
    })
    // Only said: what Windows does with the pointer when nothing's asked of it.
    step("(programs started behind it, Windows' way)", { result = nil; start(false); begin() }, done: {
        result = result ?? told("programs started, Windows' way")
        return result != nil
    })
    step("programs started behind it leave the pointer alone", { result = nil; start(true); begin() }, done: {
        result = result ?? told("programs started, as Solanum does")
        return result.map { $0.pointers.count <= 2 } ?? false
    })
    step("(the form closed)", {
        HiddenProcess.quietsPointer = true
        programs = []
        if let s = window.sheet { window.closeSheet(s) }
        SetCursorPos(was.x, was.y)
    }, done: { window.sheet == nil })
    return steps
}
