// Puts a Mac snapshot and the Windows snapshot of the same scene side by side, the Mac on the left, each drawn at
// 935 x 631 (the Mac's 2x PNG scaled down to 1x), with a caption over each. AppKit only, no ffmpeg.
//
//   swift scripts/parity/sidebyside.swift <out folder> <scene> <mac.png> <windows.png> [<scene> <mac.png> <windows.png> …]
//
// A missing PNG leaves its side blank, saying so. Writes <out folder>/<scene>.png for each scene.
import AppKit

let size = NSSize(width: 935, height: 631)
let gap: CGFloat = 12, caption: CGFloat = 26

func load(_ path: String) -> NSImage? {
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    return NSImage(contentsOfFile: path)
}

func compose(scene: String, mac: String, windows: String, to out: String) -> Bool {
    let w = Int(size.width * 2 + gap), h = Int(size.height + caption)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return false }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high
    NSColor(white: 0.12, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: w, height: h).fill()
    let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    for (i, (label, path)) in [("Mac", mac), ("Windows", windows)].enumerated() {
        let x = CGFloat(i) * (size.width + gap)
        let frame = NSRect(x: x, y: 0, width: size.width, height: size.height)
        let title = "\(scene) · \(label)"
        (title as NSString).draw(at: NSPoint(x: x + 8, y: size.height + 5), withAttributes: [.font: font, .foregroundColor: NSColor(white: 0.85, alpha: 1)])
        if let img = load(path) {
            img.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1)
        } else {
            NSColor(white: 0.2, alpha: 1).setFill()
            frame.fill()
            ("no snapshot: " + (path as NSString).lastPathComponent as NSString).draw(at: NSPoint(x: x + 20, y: size.height / 2),
                                                                                       withAttributes: [.font: font, .foregroundColor: NSColor.systemRed])
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    return FileManager.default.createFile(atPath: out, contents: png)
}

var args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 4, (args.count - 1) % 3 == 0 else {
    FileHandle.standardError.write("usage: sidebyside.swift <out folder> <scene> <mac.png> <windows.png> […]\n".data(using: .utf8)!)
    exit(2)
}
let outDir = args.removeFirst()
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
var failed = false
while args.count >= 3 {
    let scene = args[0], mac = args[1], win = args[2]
    args.removeFirst(3)
    let out = (outDir as NSString).appendingPathComponent(scene + ".png")
    if compose(scene: scene, mac: mac, windows: win, to: out) { print(out) } else { failed = true; FileHandle.standardError.write("failed: \(scene)\n".data(using: .utf8)!) }
}
exit(failed ? 1 : 0)
