import CCanvas
import Foundation
import WinSDK

/// A picture on the clipboard, for the chat's box: as a PNG file in the temporary folder, which Claude Code reads when
/// its path is pasted. Windows keeps a copied picture as a "PNG" (browsers, the Snipping Tool) or as a bitmap (CF_DIBV5,
/// CF_DIB), which Core's ChatPictures reads into pixels and a canvas saves as a PNG.
enum ChatClipboard {
    private static var pngFormat: UINT { wide("PNG").withUnsafeBufferPointer { RegisterClipboardFormatW($0.baseAddress) } }

    static var hasPicture: Bool { IsClipboardFormatAvailable(8) || IsClipboardFormatAvailable(17) || IsClipboardFormatAvailable(pngFormat) }
    static var hasText: Bool { IsClipboardFormatAvailable(13) }

    private static func open() -> Bool {
        for _ in 0..<5 {
            if OpenClipboard(nil) { return true }
            Sleep(10)
        }
        return false
    }

    private static func data(_ format: UINT) -> Data? {
        guard IsClipboardFormatAvailable(format), let h = GetClipboardData(format), let p = GlobalLock(h) else { return nil }
        defer { GlobalUnlock(h) }
        return Data(bytes: p, count: Int(GlobalSize(h)))
    }

    private static var temp: String {
        let env = ProcessInfo.processInfo.environment
        let t = env["TEMP"] ?? env["TMP"] ?? NSTemporaryDirectory()
        return t.hasSuffix("\\") ? String(t.dropLast()) : t
    }

    /// The clipboard's picture saved as a PNG; nil when there's none or it can't be read.
    static func savePicture() -> String? {
        guard open() else { return nil }
        let png = data(pngFormat)
        let dib = png == nil ? data(8) ?? data(17) : nil
        CloseClipboard()
        let path = temp + "\\solanum-chat-\(UUID().uuidString.prefix(8)).png"
        if let png { return (try? png.write(to: URL(fileURLWithPath: path))) != nil ? path : nil }
        guard let dib, let img = ChatPictures.rgba(fromDIB: dib), let c = Canvas(width: img.width, height: img.height, fontPixels: 12),
              sol_canvas_begin(c.raw, 0xFFFFFF) >= 0 else { return nil }
        let id = img.pixels.withUnsafeBufferPointer { sol_canvas_load_rgba(c.raw, $0.baseAddress, Int32(img.width), Int32(img.height), 0xFFFF_FFFF) }
        sol_canvas_draw_image(c.raw, id, 0, 0, Float(img.width), Float(img.height), 1)
        _ = sol_canvas_end(c.raw)
        return c.savePNG(to: path) ? path : nil
    }

    /// For tests: a bitmap put on the clipboard, as a program copying a picture does.
    static func putBitmapForTest(_ dib: Data) -> Bool {
        guard open() else { return false }
        defer { CloseClipboard() }
        EmptyClipboard()
        guard let h = GlobalAlloc(Win.GMEM_MOVEABLE, SIZE_T(dib.count)), let p = GlobalLock(h) else { return false }
        dib.withUnsafeBytes { p.copyMemory(from: $0.baseAddress!, byteCount: dib.count) }
        GlobalUnlock(h)
        return SetClipboardData(8, h) != nil
    }
}
