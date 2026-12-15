import Foundation

/// What a theme's background picture's numbers mean (ThemeImage's blur and tint), the same on the Mac and Windows, so a
/// theme moved or shared between them looks the same. The Mac's meaning is the definition; Windows draws to it.
enum ThemeBackdrop {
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
