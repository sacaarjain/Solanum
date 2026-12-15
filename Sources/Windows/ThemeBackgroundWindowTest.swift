import Foundation
import WinSDK

/// The window test's "theme picture:" steps (WindowSelfTest runs them after the dialogs'): a theme's background picture
/// drawn as the Mac draws it (ThemeBackdrop). The window at 1200 × 760 (in the Mac's points: pixels times the display's
/// scale), a theme with ThemeBackdrop's test picture, the background #32080E fading to #000000, and a snapshot for each
/// blur and tint below, to set beside the Mac's of the same (the Mac's headless snapshot, same theme, same size).
func themeBackgroundWindowTest(window: TerminalWindow, pane main: TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("theme picture: " + name, action, done)) }
    let settings = AppSettings.shared
    let picture = WindowsPath.join(NSTemporaryDirectory(), "solanum-theme-picture-\(GetCurrentProcessId()).bmp")
    var wasFrame = RECT(), wanted = (w: Int32(0), h: Int32(0))
    func client() -> (w: Int32, h: Int32) {
        var r = RECT()
        GetClientRect(window.hwnd, &r)
        return (r.right - r.left, r.bottom - r.top)
    }

    step("the test picture, and the window at 1200 × 760", {
        FileManager.default.createFile(atPath: picture, contents: ThemeBackdrop.testPicture())
        GetWindowRect(window.hwnd, &wasFrame)
        let scale = Float(GetDpiForWindow(window.hwnd)) / 96
        wanted = (Int32((1200 * scale).rounded()), Int32((760 * scale).rounded()))
        // The frame's size around that client area, as the window sizes itself (its title bar is its own).
        let now = client()
        SetWindowPos(window.hwnd, nil, 0, 0, wasFrame.right - wasFrame.left + wanted.w - now.w, wasFrame.bottom - wasFrame.top + wanted.h - now.h,
                     UINT(SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE))
    }, done: {
        let now = client()
        if now != wanted { print("    client \(now.w) × \(now.h), wanted \(wanted.w) × \(wanted.h)") }
        return FileManager.default.fileExists(atPath: picture) && abs(now.w - wanted.w) <= 2 && abs(now.h - wanted.h) <= 2
    })

    // Blur in points and tint as a fraction: each drawn and saved as theme-bg-<blur>-<tint %>.png.
    for (blur, tint) in [(0.0, 0.0), (41, 0), (17, 0), (0, 0.3), (41, 0.3), (17, 0.5), (24, 0.7)] {
        let name = "theme-bg-\(Int(blur))-\(Int((tint * 100).rounded())).png"
        step("blur \(Int(blur)), tint \(Int((tint * 100).rounded()))%", {
            var theme = settings.theme.with(background: "#32080E", background2: .some("#000000"))
            theme.image = ThemeImage(file: picture, blur: blur, tint: tint)
            settings.setThemeDraft((settings.themeName, theme))
        }, done: {
            window.redrawNowForTest()
            return snapshots.map { window.saveSnapshot(to: $0 + "\\" + name) } ?? true
        })
    }

    step("back to the theme and size it had", {
        settings.setThemeDraft(nil)
        SetWindowPos(window.hwnd, nil, 0, 0, wasFrame.right - wasFrame.left, wasFrame.bottom - wasFrame.top, UINT(SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE))
        try? FileManager.default.removeItem(atPath: picture)
    }, done: { settings.themeDraft == nil })
    return steps
}
