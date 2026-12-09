import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Converts between Windows device-independent bitmaps (CF_DIB / CF_DIBV5 clipboard data)
/// and CoreGraphics images, and encodes images as PNG or TIFF for NSPasteboard.
enum DIBImage {
    enum DIBError: Error, Equatable {
        case truncated
        case unsupportedHeader(UInt32)
        case unsupportedFormat(bitCount: UInt16, compression: UInt32)
        case invalidSize
        /// A channel mask that is empty where a colour is required, wider than 24 bits, not one
        /// contiguous run of bits, or overlapping another channel.
        case invalidMasks
        case imageCreationFailed
    }

    private static let biRGB: UInt32 = 0
    private static let biBitfields: UInt32 = 3
    private static let lcsSRGB: UInt32 = 0x7352_4742 // 'sRGB'
    private static let lcsGMImages: UInt32 = 4
    /// Larger bitmaps are rejected rather than allocated (32768 x 32768 is far beyond any
    /// real clipboard image).
    private static let maximumSide = 32768
    /// Wider channels are not real colour depths and would overflow the scaling arithmetic.
    private static let maximumMaskBits = 24

    // MARK: DIB -> CGImage

    /// Decodes CF_DIB or CF_DIBV5 data (BITMAPINFOHEADER, BITMAPV4HEADER or BITMAPV5HEADER
    /// followed by optional masks/palette and the pixels). Supports 24 and 32 bits per pixel
    /// with BI_RGB or BI_BITFIELDS, bottom-up and top-down.
    static func decode(_ data: Data) throws -> CGImage {
        let bytes = [UInt8](data)
        guard bytes.count >= 40 else { throw DIBError.truncated }

        let headerSize = readUInt32(bytes, 0)
        guard headerSize == 40 || headerSize == 108 || headerSize == 124 else {
            throw DIBError.unsupportedHeader(headerSize)
        }
        guard bytes.count >= Int(headerSize) else { throw DIBError.truncated }

        let width = Int(Int32(bitPattern: readUInt32(bytes, 4)))
        let rawHeight = Int(Int32(bitPattern: readUInt32(bytes, 8)))
        let bitCount = readUInt16(bytes, 14)
        let compression = readUInt32(bytes, 16)
        let colorsUsed = Int(readUInt32(bytes, 32))

        let topDown = rawHeight < 0
        let height = abs(rawHeight)
        guard width > 0, height > 0, width <= maximumSide, height <= maximumSide else {
            throw DIBError.invalidSize
        }
        guard (bitCount == 24 || bitCount == 32), compression == biRGB || (compression == biBitfields && bitCount == 32) else {
            throw DIBError.unsupportedFormat(bitCount: bitCount, compression: compression)
        }

        // Channel masks: in the header for V4/V5, after a 40-byte header for BI_BITFIELDS.
        var masks: (r: UInt32, g: UInt32, b: UInt32, a: UInt32) = (0x00FF_0000, 0x0000_FF00, 0x0000_00FF, 0)
        var pixelOffset = Int(headerSize)
        if compression == biBitfields {
            if headerSize == 40 {
                guard bytes.count >= 52 else { throw DIBError.truncated }
                masks = (readUInt32(bytes, 40), readUInt32(bytes, 44), readUInt32(bytes, 48), 0)
                pixelOffset += 12
            } else {
                masks = (readUInt32(bytes, 40), readUInt32(bytes, 44), readUInt32(bytes, 48), readUInt32(bytes, 52))
            }
        } else if headerSize > 40 && bitCount == 32 {
            // V4/V5 with BI_RGB: the alpha mask field may still announce alpha.
            masks.a = readUInt32(bytes, 52)
        }
        if compression == biBitfields {
            guard validMasks(masks, requireColour: true) else { throw DIBError.invalidMasks }
        } else if !validMasks(masks, requireColour: false) {
            // BI_RGB fixes the colour layout; a malformed alpha mask is only a hint, so drop it.
            masks.a = 0
        }
        // A palette is optional for 24/32 bpp. 64-bit Int: at most 2^32 * 4, no overflow.
        pixelOffset += colorsUsed * 4

        // width, height <= 32768 and bitCount <= 32: these products stay far below Int.max.
        let rowStride = ((width * Int(bitCount) + 31) / 32) * 4
        let (pixelBytes, overflow) = rowStride.multipliedReportingOverflow(by: height)
        let (end, overflowEnd) = pixelOffset.addingReportingOverflow(pixelBytes)
        guard !overflow, !overflowEnd, bytes.count >= end else { throw DIBError.truncated }

        // Unpack into straight-alpha BGRA, top-down.
        var output = [UInt8](repeating: 0, count: width * height * 4)
        var anyAlpha = false
        let shifts = (r: shift(of: masks.r), g: shift(of: masks.g), b: shift(of: masks.b), a: shift(of: masks.a))
        for row in 0..<height {
            let sourceRow = topDown ? row : height - 1 - row
            let src = pixelOffset + sourceRow * rowStride
            let dst = row * width * 4
            for column in 0..<width {
                let o = dst + column * 4
                if bitCount == 24 {
                    let s = src + column * 3
                    output[o] = bytes[s]
                    output[o + 1] = bytes[s + 1]
                    output[o + 2] = bytes[s + 2]
                    output[o + 3] = 255
                } else {
                    let pixel = readUInt32(bytes, src + column * 4)
                    output[o] = channel(pixel, masks.b, shifts.b)
                    output[o + 1] = channel(pixel, masks.g, shifts.g)
                    output[o + 2] = channel(pixel, masks.r, shifts.r)
                    let alpha = masks.a != 0 ? channel(pixel, masks.a, shifts.a) : UInt8(pixel >> 24)
                    output[o + 3] = alpha
                    if alpha != 0 { anyAlpha = true }
                }
            }
        }

        // 32-bit DIBs without real alpha leave the byte at zero: show them opaque.
        let hasAlpha = bitCount == 32 && anyAlpha && (masks.a != 0 || compression == biRGB)
        if !hasAlpha {
            for index in stride(from: 3, to: output.count, by: 4) { output[index] = 255 }
        }

        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue
            | (hasAlpha ? CGImageAlphaInfo.first.rawValue : CGImageAlphaInfo.noneSkipFirst.rawValue)
        guard let provider = CGDataProvider(data: Data(output) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw DIBError.imageCreationFailed }
        return image
    }

    // MARK: CGImage -> DIB

    /// CF_DIB: BITMAPINFOHEADER, 32 bpp BI_RGB, bottom-up, composited over white so
    /// applications that ignore the alpha byte still show the image correctly.
    static func encodeDIB(_ image: CGImage) throws -> Data {
        let (pixels, width, height) = try straightBGRA(image)
        var out = Data(capacity: 40 + pixels.count)
        appendInfoHeader(&out, size: 40, width: width, height: height, compression: biRGB, imageSize: pixels.count)
        var opaque = pixels
        for index in stride(from: 0, to: opaque.count, by: 4) {
            let alpha = Int(opaque[index + 3])
            for c in 0..<3 {
                opaque[index + c] = UInt8((Int(opaque[index + c]) * alpha + 255 * (255 - alpha) + 127) / 255)
            }
            opaque[index + 3] = 255
        }
        appendBottomUp(&out, pixels: opaque, width: width, height: height)
        return out
    }

    /// CF_DIBV5: BITMAPV5HEADER, 32 bpp BI_BITFIELDS with an alpha mask, straight alpha,
    /// sRGB, bottom-up.
    static func encodeDIBV5(_ image: CGImage) throws -> Data {
        let (pixels, width, height) = try straightBGRA(image)
        var out = Data(capacity: 124 + pixels.count)
        appendInfoHeader(&out, size: 124, width: width, height: height, compression: biBitfields, imageSize: pixels.count)
        appendUInt32(&out, 0x00FF_0000) // red mask
        appendUInt32(&out, 0x0000_FF00) // green mask
        appendUInt32(&out, 0x0000_00FF) // blue mask
        appendUInt32(&out, 0xFF00_0000) // alpha mask
        appendUInt32(&out, lcsSRGB) // bV5CSType
        out.append(Data(count: 36)) // bV5Endpoints (unused for sRGB)
        appendUInt32(&out, 0) // gamma red
        appendUInt32(&out, 0) // gamma green
        appendUInt32(&out, 0) // gamma blue
        appendUInt32(&out, lcsGMImages) // bV5Intent
        appendUInt32(&out, 0) // bV5ProfileData
        appendUInt32(&out, 0) // bV5ProfileSize
        appendUInt32(&out, 0) // bV5Reserved
        appendBottomUp(&out, pixels: pixels, width: width, height: height)
        return out
    }

    // MARK: PNG / TIFF

    static func decodeImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    static func png(_ image: CGImage) -> Data? {
        encode(image, type: .png)
    }

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    static func isPNG(_ data: Data) -> Bool {
        data.count >= pngSignature.count && data.prefix(pngSignature.count).elementsEqual(pngSignature)
    }

    /// PNG bytes for image data from the pasteboard: PNG as it is (a screenshot is already
    /// compressed, and re-encoding would only cost time), anything else decoded and re-encoded.
    static func pngData(from data: Data) -> Data? {
        if isPNG(data) { return data }
        return decodeImage(data).flatMap(png)
    }

    static func tiff(_ image: CGImage) -> Data? {
        encode(image, type: .tiff)
    }

    private static func encode(_ image: CGImage, type: UTType) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    // MARK: Helpers

    /// Renders an image into top-down BGRA with straight (non-premultiplied) alpha.
    private static func straightBGRA(_ image: CGImage) throws -> ([UInt8], Int, Int) {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, width <= maximumSide, height <= maximumSide else { throw DIBError.invalidSize }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: info)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw DIBError.imageCreationFailed }
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Int(pixels[index + 3])
            guard alpha != 0, alpha != 255 else { continue }
            for c in 0..<3 {
                pixels[index + c] = UInt8(min(255, (Int(pixels[index + c]) * 255 + alpha / 2) / alpha))
            }
        }
        return (pixels, width, height)
    }

    private static func appendInfoHeader(_ out: inout Data, size: UInt32, width: Int, height: Int,
                                         compression: UInt32, imageSize: Int) {
        appendUInt32(&out, size)
        appendUInt32(&out, UInt32(truncatingIfNeeded: width))
        appendUInt32(&out, UInt32(truncatingIfNeeded: height)) // positive: bottom-up
        appendUInt16(&out, 1) // planes
        appendUInt16(&out, 32) // bit count
        appendUInt32(&out, compression)
        appendUInt32(&out, UInt32(truncatingIfNeeded: imageSize))
        appendUInt32(&out, 2835) // 72 dpi in pixels per metre
        appendUInt32(&out, 2835)
        appendUInt32(&out, 0) // colors used
        appendUInt32(&out, 0) // colors important
    }

    private static func appendBottomUp(_ out: inout Data, pixels: [UInt8], width: Int, height: Int) {
        let rowBytes = width * 4
        for row in stride(from: height - 1, through: 0, by: -1) {
            out.append(contentsOf: pixels[(row * rowBytes)..<((row + 1) * rowBytes)])
        }
    }

    private static func shift(of mask: UInt32) -> UInt32 {
        mask == 0 ? 0 : UInt32(mask.trailingZeroBitCount)
    }

    /// One contiguous run of at most 24 bits (or zero, meaning "no such channel").
    static func isValidMask(_ mask: UInt32) -> Bool {
        guard mask != 0 else { return true }
        let run = mask >> mask.trailingZeroBitCount
        return run & (run &+ 1) == 0 && run.nonzeroBitCount <= maximumMaskBits
    }

    /// Masks from untrusted data: each valid, colour masks present for BI_BITFIELDS, no overlap.
    private static func validMasks(_ masks: (r: UInt32, g: UInt32, b: UInt32, a: UInt32), requireColour: Bool) -> Bool {
        let all = [masks.r, masks.g, masks.b, masks.a]
        guard all.allSatisfy(isValidMask) else { return false }
        if requireColour, masks.r == 0 || masks.g == 0 || masks.b == 0 { return false }
        var seen: UInt32 = 0
        for mask in all {
            guard seen & mask == 0 else { return false }
            seen |= mask
        }
        return true
    }

    /// Scales the masked bits to 0...255. 64-bit arithmetic, so no mask can overflow it.
    static func channel(_ pixel: UInt32, _ mask: UInt32, _ shift: UInt32) -> UInt8 {
        guard mask != 0 else { return 0 }
        let value = UInt64((pixel & mask) >> shift)
        let maximum = UInt64(mask >> shift)
        return UInt8(clamping: (value * 255 + maximum / 2) / maximum)
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    private static func readUInt16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func appendUInt32(_ out: inout Data, _ value: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
    }

    private static func appendUInt16(_ out: inout Data, _ value: UInt16) {
        withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
    }
}
