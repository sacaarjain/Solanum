import Foundation

/// What a theme's background picture's numbers mean (ThemeImage's blur and tint), the same on the Mac and Windows, so a
/// theme moved or shared between them looks the same. The Mac's meaning is the definition; Windows draws to it.
enum ThemeBackdrop {
    /// The theme file's key saying what its picture's numbers mean: `version`, this meaning. Written by both apps with
    /// the picture. A theme Windows saved before it has none, and was drawn Windows' old way (`fromWindows1`): Windows
    /// converts those once, as it reads them, and writes the key (ThemeFiles); the Mac writes it into its own, numbers
    /// unchanged, so moved to Windows they're left alone. Shared themes (files, links, the marketplace) have the
    /// Mac's meaning, and get the key as they're installed.
    static let versionKey = "background-image-version"
    static let version = 2

    /// The blur's spread, in points (Windows' device-independent pixels): the standard deviation of a Gaussian blur,
    /// half the number. Done in linear light (as Core Image works): averaging light, not sRGB's numbers.
    static func sigma(blur: Double) -> Double { max(0, blur) / 2 }

    /// The same in pixels of a picture drawn `zoom` times its size, on a display of `scale` pixels to the point.
    static func sigma(blur: Double, scale: Double, zoom: Double) -> Double { zoom > 0 ? sigma(blur: blur) * scale / zoom : 0 }

    /// The tint: the theme's background colour (or its gradient) laid over the blurred picture at this opacity, in
    /// sRGB, as any colour is drawn over another.
    static func tintAlpha(_ tint: Double) -> Double { min(max(tint, 0), 1) }

    /// A theme's picture saved by Windows before `version`, in today's numbers, so it looks as it did there. Windows
    /// used to blur in a picture's own pixels (made a quarter or half its size first, in whole-pixel boxes, averaging
    /// sRGB's numbers rather than light), so its blur came out smaller for the same number, more so on a big picture
    /// or a small window; and, with less of the picture's light spread around, it took more tint to look as calm. Set
    /// by the user's two that looked the same (Hyperlight Drifter: 17 and 50% on Windows, 41 pt and 30% on the Mac):
    /// the blur 41 / 17 times as much, the tint to the power ln 0.3 / ln 0.5 (0 and 0.95 stay about where they were:
    /// none, and the picture all but hidden).
    static func fromWindows1(_ image: ThemeImage) -> ThemeImage {
        var out = image
        out.blur = min(100, (max(0, image.blur) * 41 / 17 * 10).rounded() / 10)
        out.tint = min(0.95, (pow(min(max(image.tint, 0), 1), log(0.3) / log(0.5)) * 100).rounded() / 100)
        return out
    }

    /// A theme file's JSON read on Windows: if its picture's numbers are Windows' old ones, converted and marked (to
    /// be written back, so it's done once); nil if it's as it should be.
    static func upgradedWindowsJSON(_ j: [String: Any]) -> [String: Any]? {
        guard j[versionKey] == nil, let file = j["background-image"] as? String, !file.isEmpty else { return nil }
        var image = ThemeImage(file: file)
        if let blur = (j["background-image-blur"] as? NSNumber)?.doubleValue { image.blur = min(max(blur, 0), 100) }
        if let tint = (j["background-image-tint"] as? NSNumber)?.doubleValue { image.tint = min(max(tint, 0), 0.95) }
        let now = fromWindows1(image)
        var out = j
        out["background-image-blur"] = now.blur
        out["background-image-tint"] = now.tint
        out[versionKey] = version
        return out
    }

    /// A theme's JSON with the key, if it has a picture (one the Mac saved, or one being installed).
    static func marked(_ j: [String: Any]) -> [String: Any] {
        guard j["background-image"] != nil, j[versionKey] == nil else { return j }
        var out = j
        out[versionKey] = version
        return out
    }

    /// A test picture, the same on both (the window tests and the Mac's snapshot): 1920 × 1080, a 16-pixel black and
    /// white checkerboard on the left half (what a blur makes of fine detail, and in what colour space it averages) and
    /// four flat stripes on the right, white, black, red and blue (their edges show how wide the blur is, their middles
    /// how the tint and gradient are laid over the picture). As a 24-bit BMP, which both read.
    static func testPicture(width: Int = 1920, height: Int = 1080) -> Data {
        let row = (width * 3 + 3) / 4 * 4
        var bytes = [UInt8](repeating: 0, count: 54 + row * height)
        func put32(_ v: Int, at i: Int) { for k in 0..<4 { bytes[i + k] = UInt8((v >> (8 * k)) & 0xFF) } }
        bytes[0] = 0x42; bytes[1] = 0x4D
        put32(bytes.count, at: 2); put32(54, at: 10); put32(40, at: 14)
        put32(width, at: 18); put32(height, at: 22)
        bytes[26] = 1; bytes[28] = 24
        put32(row * height, at: 34); put32(2835, at: 38); put32(2835, at: 42)
        let stripes: [(UInt8, UInt8, UInt8)] = [(255, 255, 255), (0, 0, 0), (224, 64, 64), (32, 64, 192)]
        let half = width / 2, stripe = max(1, (width - half) / stripes.count)
        for y in 0..<height {
            // BMP rows go bottom up.
            let base = 54 + (height - 1 - y) * row
            for x in 0..<width {
                let c: (UInt8, UInt8, UInt8)
                if x < half {
                    c = (x / 16 + y / 16) % 2 == 0 ? (255, 255, 255) : (0, 0, 0)
                } else {
                    c = stripes[min(stripes.count - 1, (x - half) / stripe)]
                }
                bytes[base + x * 3] = c.2
                bytes[base + x * 3 + 1] = c.1
                bytes[base + x * 3 + 2] = c.0
            }
        }
        return Data(bytes)
    }
}
