// Renders the app icon (an SF Symbol on a gradient squircle) into an .iconset folder.
// Usage: swift Resources/make-icon.swift <output.iconset>
import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write("usage: make-icon.swift <output.iconset>\n".data(using: .utf8)!)
    exit(2)
}
let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
do {
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
} catch {
    FileHandle.standardError.write("cannot create \(output.path): \(error)\n".data(using: .utf8)!)
    exit(1)
}

func render(pixels: Int) -> Data? {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let size = CGFloat(pixels)
    // Apple's icon grid: the body is ~80% of the canvas with a continuous-corner radius of ~22%.
    let inset = size * 0.1
    let body = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
    let path = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)
    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.20, green: 0.42, blue: 0.95, alpha: 1),
        NSColor(calibratedRed: 0.47, green: 0.31, blue: 0.86, alpha: 1),
    ])
    gradient?.draw(in: path, angle: -60)

    let config = NSImage.SymbolConfiguration(pointSize: body.width * 0.5, weight: .medium)
        .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
    if let symbol = NSImage(systemSymbolName: "display.2", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
        let s = symbol.size
        let rect = NSRect(x: body.midX - s.width / 2, y: body.midY - s.height / 2, width: s.width, height: s.height)
        symbol.draw(in: rect)
    }
    return rep.representation(using: .png, properties: [:])
}

let sizes: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, pixels) in sizes {
    guard let data = render(pixels: pixels) else {
        FileHandle.standardError.write("rendering \(name) failed\n".data(using: .utf8)!)
        exit(1)
    }
    do {
        try data.write(to: output.appendingPathComponent("\(name).png"))
    } catch {
        FileHandle.standardError.write("writing \(name) failed: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
}
