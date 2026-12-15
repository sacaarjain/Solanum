import Foundation
import WinSDK
import CCanvas

/// The window test's "theme picture:" steps (WindowSelfTest runs them after the dialogs'): a theme's background picture
/// drawn as the Mac draws it (ThemeBackdrop). A theme with ThemeBackdrop's test picture, the background #32080E fading
/// to #000000, and a snapshot of the window for each blur and tint below, to set beside the Mac's of the same (its
/// headless snapshot, same theme, its window the same size in points).
func themeBackgroundWindowTest(window: TerminalWindow, pane main: TerminalPane, snapshots: String?) -> [(name: String, action: () -> Void, done: () -> Bool)] {
    var steps: [(name: String, action: () -> Void, done: () -> Bool)] = []
    func step(_ name: String, _ action: @escaping () -> Void = {}, done: @escaping () -> Bool) { steps.append(("theme picture: " + name, action, done)) }
    let settings = AppSettings.shared
    let picture = WindowsPath.join(NSTemporaryDirectory(), "solanum-theme-picture-\(GetCurrentProcessId()).bmp")

    step("the test picture", {
        FileManager.default.createFile(atPath: picture, contents: ThemeBackdrop.testPicture())
    }, done: {
        var r = RECT()
        GetClientRect(window.hwnd, &r)
        // The window as it is (resizing it would reflow the terminal the steps after these use): the Mac's snapshot is
        // taken at this size, in points.
        print("    client \(r.right - r.left) × \(r.bottom - r.top) pixels at \(GetDpiForWindow(window.hwnd)) dpi")
        return FileManager.default.fileExists(atPath: picture)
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

    // Settings' rows for it, as the Mac's (drawn by a Settings of its own, so the open one is left as it is), and the
    // icon font's candidates for the Mac's icons beside them.
    step("Settings' rows for it, and their icons", {}, done: {
        guard let dir = snapshots else { return true }
        let codes: [UInt16] = [0xEB9F, 0xEB42, 0xE790, 0xE7A1, 0xE793, 0xEF1F, 0xF08C, 0xE9E9, 0xEA39, 0xE711, 0xEB90, 0xE894, 0xE7BA, 0xE74D]
        let cell: Float = 120
        guard let grid = Canvas(width: Int(cell) * codes.count, height: Int(cell), fontPixels: 26),
              sol_canvas_begin(grid.raw, TerminalPalette.background) >= 0 else { return false }
        for (i, code) in codes.enumerated() {
            sol_canvas_draw_icon(grid.raw, Float(i) * cell, 6, cell, cell - 36, code, 44, TerminalPalette.foreground, 1)
            let label = Array(String(code, radix: 16, uppercase: true).utf16)
            sol_canvas_draw_label(grid.raw, Float(i) * cell + 8, cell - 32, cell - 16, 24, label, Int32(label.count), 18, 0, TerminalPalette.foreground, 0.5)
        }
        guard sol_canvas_end(grid.raw) >= 0, grid.savePNG(to: dir + "\\theme-bg-icons.png") else { return false }
        return SettingsWindow().drawEditorForTesting(picking: "none", picture: picture, to: dir + "\\theme-bg-settings.png")
    })

    step("back to the theme it had", {
        settings.setThemeDraft(nil)
        try? FileManager.default.removeItem(atPath: picture)
    }, done: { settings.themeDraft == nil })
    return steps
}
