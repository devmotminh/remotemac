import CoreGraphics
import Foundation

/// Builds cursor images from FreeRDP's pointer data.
enum CursorImage {
    /// A 1x1 fully transparent image: the remote hid the cursor.
    static let transparent: CGImage? = make(pixels: [0, 0, 0, 0], width: 1, height: 1)

    /// `bgra` is 32-bit BGRA with straight alpha, `width * 4` bytes per row, top-down.
    static func make(bgra: UnsafePointer<UInt8>, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        var pixels = Array(UnsafeBufferPointer(start: bgra, count: width * height * 4))
        // CoreGraphics wants premultiplied alpha.
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = UInt16(pixels[index + 3])
            guard alpha != 255 else { continue }
            for c in 0..<3 {
                pixels[index + c] = UInt8((UInt16(pixels[index + c]) * alpha + 127) / 255)
            }
        }
        return make(pixels: pixels, width: width, height: height)
    }

    private static func make(pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }
}
