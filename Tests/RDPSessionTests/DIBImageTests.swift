import CoreGraphics
@testable import RDPSession
import XCTest

final class DIBImageTests: XCTestCase {
    /// Premultiplied BGRA pixel.
    private typealias Pixel = (b: UInt8, g: UInt8, r: UInt8, a: UInt8)

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let premultipliedBGRA = CGBitmapInfo(
        rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)

    /// A 2x2 image: opaque red, opaque green / half-transparent blue, fully transparent.
    private static let sample: [UInt8] = [
        0, 0, 255, 255, 0, 255, 0, 255,
        128, 0, 0, 128, 0, 0, 0, 0,
    ]

    private func makeImage(_ bgra: [UInt8], width: Int, height: Int) -> CGImage {
        let provider = CGDataProvider(data: Data(bgra) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: Self.sRGB, bitmapInfo: Self.premultipliedBGRA, provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)!
    }

    /// Renders an image to premultiplied BGRA, top row first.
    private func pixels(_ image: CGImage) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: image.width * image.height * 4)
        out.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                    bytesPerRow: image.width * 4, space: Self.sRGB,
                                    bitmapInfo: Self.premultipliedBGRA.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return out
    }

    private func assertClose(_ actual: [UInt8], _ expected: [UInt8], tolerance: Int = 2,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.count, expected.count, file: file, line: line)
        for (index, (a, e)) in zip(actual, expected).enumerated() where abs(Int(a) - Int(e)) > tolerance {
            XCTFail("byte \(index): \(a) != \(e)", file: file, line: line)
            return
        }
    }

    private func uint32(_ data: Data, _ offset: Int) -> UInt32 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian
    }

    func testDIBV5KeepsAlpha() throws {
        let data = try DIBImage.encodeDIBV5(makeImage(Self.sample, width: 2, height: 2))
        XCTAssertEqual(uint32(data, 0), 124) // BITMAPV5HEADER
        XCTAssertEqual(uint32(data, 16), 3) // BI_BITFIELDS
        XCTAssertEqual(uint32(data, 52), 0xFF00_0000) // alpha mask
        let decoded = try DIBImage.decode(data)
        XCTAssertEqual(decoded.width, 2)
        XCTAssertEqual(decoded.height, 2)
        assertClose(pixels(decoded), Self.sample)
    }

    func testDIBIsOpaqueOverWhite() throws {
        let data = try DIBImage.encodeDIB(makeImage(Self.sample, width: 2, height: 2))
        XCTAssertEqual(uint32(data, 0), 40)
        XCTAssertEqual(data.count, 40 + 2 * 2 * 4)
        // Bottom-up: the first pixel row in the data is the image's bottom row, whose second
        // pixel is fully transparent and therefore white.
        XCTAssertEqual([UInt8](data[(40 + 4)..<(40 + 8)]).prefix(3), [255, 255, 255])

        let decoded = try DIBImage.decode(data)
        let expected: [UInt8] = [
            0, 0, 255, 255, 0, 255, 0, 255,
            255, 127, 127, 255, 255, 255, 255, 255,
        ]
        assertClose(pixels(decoded), expected)
    }

    func testDIBToPNGAndBack() throws {
        let decoded = try DIBImage.decode(DIBImage.encodeDIBV5(makeImage(Self.sample, width: 2, height: 2)))
        let png = try XCTUnwrap(DIBImage.png(decoded))
        XCTAssertEqual([UInt8](png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        let fromPNG = try XCTUnwrap(DIBImage.decodeImage(png))
        assertClose(pixels(fromPNG), Self.sample)

        // PNG -> DIBV5 -> image keeps the pixels as well.
        let back = try DIBImage.decode(DIBImage.encodeDIBV5(fromPNG))
        assertClose(pixels(back), Self.sample)

        let tiff = try XCTUnwrap(DIBImage.tiff(decoded))
        assertClose(pixels(try XCTUnwrap(DIBImage.decodeImage(tiff))), Self.sample)
    }

    func testPNGDataPassesPNGThroughAndConvertsTIFF() throws {
        let image = makeImage(Self.sample, width: 2, height: 2)
        let png = try XCTUnwrap(DIBImage.png(image))
        XCTAssertTrue(DIBImage.isPNG(png))
        XCTAssertEqual(DIBImage.pngData(from: png), png, "PNG from the pasteboard is sent as it is")

        let tiff = try XCTUnwrap(DIBImage.tiff(image))
        XCTAssertFalse(DIBImage.isPNG(tiff))
        let converted = try XCTUnwrap(DIBImage.pngData(from: tiff))
        XCTAssertTrue(DIBImage.isPNG(converted))
        assertClose(pixels(try XCTUnwrap(DIBImage.decodeImage(converted))), Self.sample)

        XCTAssertNil(DIBImage.pngData(from: Data([0x89, 0x50, 0x4E])))
        XCTAssertNil(DIBImage.pngData(from: Data("not an image".utf8)))
    }

    /// A screenshot-sized image: PNG stays far smaller than the bitmap formats the server would
    /// otherwise have to pull over the link.
    func testScreenshotSizedPNGIsMuchSmallerThanDIB() throws {
        let width = 2560, height = 1080
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: Self.sRGB, bitmapInfo: Self.premultipliedBGRA.rawValue))
        context.setFillColor(red: 0.95, green: 0.95, blue: 0.97, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.1, green: 0.3, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 200, y: 200, width: 600, height: 80))
        let image = try XCTUnwrap(context.makeImage())

        let png = try XCTUnwrap(DIBImage.pngData(from: try XCTUnwrap(DIBImage.tiff(image))))
        // CF_DIB is a 40-byte header plus 4 bytes a pixel (encoding it is slow in debug builds).
        let dibSize = 40 + width * height * 4
        XCTAssertLessThan(png.count * 20, dibSize)
        let back = try XCTUnwrap(DIBImage.decodeImage(png))
        XCTAssertEqual(back.width, width)
        XCTAssertEqual(back.height, height)
    }

    func testDecodes24BitTopDown() throws {
        // 3x2, rows padded to 12 bytes, negative height = top-down.
        var data = Data()
        for value: UInt32 in [40, 3, UInt32(bitPattern: -2)] { data.append(contentsOf: withUnsafeBytes(of: value.littleEndian, Array.init)) }
        data.append(contentsOf: [1, 0, 24, 0]) // planes, bit count
        data.append(contentsOf: [UInt8](repeating: 0, count: 24)) // compression ... important colours
        data.append(contentsOf: [255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0]) // blue, green, red + 3 padding
        data.append(contentsOf: [10, 20, 30, 40, 50, 60, 70, 80, 90, 0, 0, 0])
        let image = try DIBImage.decode(data)
        XCTAssertEqual(image.width, 3)
        XCTAssertEqual(image.height, 2)
        XCTAssertEqual(pixels(image), [
            255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255,
            10, 20, 30, 255, 40, 50, 60, 255, 70, 80, 90, 255,
        ])
    }

    func testDecodesBitfieldsAfterInfoHeaderAndTreatsZeroAlphaAsOpaque() throws {
        // 1x1, 32 bpp BI_BITFIELDS with the masks after a 40-byte header, alpha byte zero.
        var data = Data()
        for value: UInt32 in [40, 1, 1] { data.append(contentsOf: withUnsafeBytes(of: value.littleEndian, Array.init)) }
        data.append(contentsOf: [1, 0, 32, 0])
        data.append(contentsOf: withUnsafeBytes(of: UInt32(3).littleEndian, Array.init))
        data.append(contentsOf: [UInt8](repeating: 0, count: 20))
        for mask: UInt32 in [0x00FF_0000, 0x0000_FF00, 0x0000_00FF] {
            data.append(contentsOf: withUnsafeBytes(of: mask.littleEndian, Array.init))
        }
        data.append(contentsOf: [0x11, 0x22, 0x33, 0x00]) // B G R X
        XCTAssertEqual(pixels(try DIBImage.decode(data)), [0x11, 0x22, 0x33, 255])
    }

    func testRejectsMalformedInput() throws {
        XCTAssertThrowsError(try DIBImage.decode(Data(count: 10))) { XCTAssertEqual($0 as? DIBImage.DIBError, .truncated) }

        var header = Data()
        for value: UInt32 in [12, 1, 1] { header.append(contentsOf: withUnsafeBytes(of: value.littleEndian, Array.init)) }
        header.append(Data(count: 28))
        XCTAssertThrowsError(try DIBImage.decode(header)) {
            XCTAssertEqual($0 as? DIBImage.DIBError, .unsupportedHeader(12))
        }

        // A valid header announcing more pixels than the data holds.
        let full = try DIBImage.encodeDIB(makeImage(Self.sample, width: 2, height: 2))
        XCTAssertThrowsError(try DIBImage.decode(full.prefix(full.count - 1))) {
            XCTAssertEqual($0 as? DIBImage.DIBError, .truncated)
        }
    }

    // MARK: Hostile headers (clipboard data comes from the server)

    /// A 32 bpp BI_BITFIELDS DIB with the masks after a 40-byte header.
    private func bitfieldsDIB(width: UInt32 = 1, height: UInt32 = 1, masks: [UInt32], pixels: [UInt8]? = nil) -> Data {
        var data = Data()
        for value: UInt32 in [40, width, height] { data.append(contentsOf: withUnsafeBytes(of: value.littleEndian, Array.init)) }
        data.append(contentsOf: [1, 0, 32, 0])
        data.append(contentsOf: withUnsafeBytes(of: UInt32(3).littleEndian, Array.init))
        data.append(contentsOf: [UInt8](repeating: 0, count: 20))
        for mask in masks { data.append(contentsOf: withUnsafeBytes(of: mask.littleEndian, Array.init)) }
        data.append(contentsOf: pixels ?? [0xFF, 0xFF, 0xFF, 0xFF])
        return data
    }

    /// A BITMAPV5HEADER DIB with the given masks and compression and one pixel.
    private func v5DIB(compression: UInt32, masks: [UInt32], pixel: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF]) -> Data {
        var data = Data()
        for value: UInt32 in [124, 1, 1] { data.append(contentsOf: withUnsafeBytes(of: value.littleEndian, Array.init)) }
        data.append(contentsOf: [1, 0, 32, 0])
        data.append(contentsOf: withUnsafeBytes(of: compression.littleEndian, Array.init))
        data.append(contentsOf: [UInt8](repeating: 0, count: 20))
        for mask in masks { data.append(contentsOf: withUnsafeBytes(of: mask.littleEndian, Array.init)) }
        data.append(contentsOf: [UInt8](repeating: 0, count: 124 - data.count))
        data.append(contentsOf: pixel)
        return data
    }

    private func assertRejected(_ data: Data, _ expected: DIBImage.DIBError, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try DIBImage.decode(data), file: file, line: line) {
            XCTAssertEqual($0 as? DIBImage.DIBError, expected, file: file, line: line)
        }
    }

    func testRejectsMasksWiderThan24Bits() {
        assertRejected(bitfieldsDIB(masks: [0xFFFF_FFFF, 0x0000_FF00, 0x0000_00FF]), .invalidMasks)
        assertRejected(bitfieldsDIB(masks: [0x01FF_FFFF, 0, 0]), .invalidMasks)
        assertRejected(v5DIB(compression: 3, masks: [0x00FF_0000, 0x0000_FF00, 0x0000_00FF, 0xFFFF_FFFF]), .invalidMasks)
    }

    func testRejectsZeroNonContiguousAndOverlappingMasks() {
        assertRejected(bitfieldsDIB(masks: [0, 0, 0]), .invalidMasks)
        assertRejected(bitfieldsDIB(masks: [0x00FF_0000, 0, 0x0000_00FF]), .invalidMasks)
        assertRejected(bitfieldsDIB(masks: [0x00F0_F000, 0x0000_0F00, 0x0000_00FF]), .invalidMasks)
        assertRejected(bitfieldsDIB(masks: [0x00FF_FF00, 0x0000_FF00, 0x0000_00FF]), .invalidMasks)
    }

    func testAccepts24BitMasksWithoutOverflow() throws {
        // A 24-bit wide channel: the largest accepted, scaled with 64-bit arithmetic.
        XCTAssertEqual(DIBImage.channel(0x00FF_FFFF, 0x00FF_FFFF, 0), 255)
        XCTAssertEqual(DIBImage.channel(0xFFFF_FFFF, 0xFFFF_FFFF, 0), 255) // even an invalid mask does not trap
        XCTAssertEqual(DIBImage.channel(0x8000_0000, 0x8000_0000, 31), 255)
        XCTAssertTrue(DIBImage.isValidMask(0x00FF_FFFF))
        XCTAssertFalse(DIBImage.isValidMask(0xFFFF_FFFF))
        XCTAssertFalse(DIBImage.isValidMask(0x0000_0101))
        // 5-6-5 style masks in a 32-bit pixel decode normally.
        let image = try DIBImage.decode(bitfieldsDIB(masks: [0x0000_F800, 0x0000_07E0, 0x0000_001F], pixels: [0xFF, 0xFF, 0, 0]))
        XCTAssertEqual(pixels(image), [255, 255, 255, 255])
    }

    func testMalformedAlphaMaskIsIgnoredForBIRGB() throws {
        let image = try DIBImage.decode(v5DIB(compression: 0, masks: [0, 0, 0, 0xFFFF_FFFF], pixel: [0x11, 0x22, 0x33, 0x00]))
        XCTAssertEqual(pixels(image), [0x11, 0x22, 0x33, 255])
    }

    func testRejectsSizesThatOverflowOrExceedTheData() {
        // Maximum dimensions with a tiny buffer: the size check must not overflow or allocate.
        assertRejected(bitfieldsDIB(width: 32768, height: 32768, masks: [0x00FF_0000, 0x0000_FF00, 0x0000_00FF]), .truncated)
        assertRejected(bitfieldsDIB(width: 0xFFFF_FFFF, height: 1, masks: [0x00FF_0000, 0x0000_FF00, 0x0000_00FF]), .invalidSize)
        assertRejected(bitfieldsDIB(width: 1, height: 0x8000_0000, masks: [0x00FF_0000, 0x0000_FF00, 0x0000_00FF]), .invalidSize)
        assertRejected(bitfieldsDIB(width: 32769, height: 1, masks: [0x00FF_0000, 0x0000_FF00, 0x0000_00FF]), .invalidSize)
        // colorsUsed = 0xFFFFFFFF pushes the pixel offset past the data.
        var huge = bitfieldsDIB(masks: [0x00FF_0000, 0x0000_FF00, 0x0000_00FF])
        huge.replaceSubrange(32..<36, with: [0xFF, 0xFF, 0xFF, 0xFF])
        assertRejected(huge, .truncated)
    }

    func testTruncatedDataNeverTraps() throws {
        let valid = bitfieldsDIB(masks: [0x00FF_0000, 0x0000_FF00, 0x0000_00FF])
        XCTAssertNoThrow(try DIBImage.decode(valid))
        for length in 0..<valid.count {
            XCTAssertThrowsError(try DIBImage.decode(valid.prefix(length)), "length \(length)")
        }
        let v5 = try DIBImage.encodeDIBV5(makeImage(Self.sample, width: 2, height: 2))
        for length in [0, 39, 40, 52, 107, 123, 124, v5.count - 1] {
            XCTAssertThrowsError(try DIBImage.decode(v5.prefix(length)), "length \(length)")
        }
    }

    func testRandomHeadersNeverTrap() {
        var generator = SystemRandomNumberGenerator()
        let base = bitfieldsDIB(masks: [0x00FF_0000, 0x0000_FF00, 0x0000_00FF], pixels: [UInt8](repeating: 0x7F, count: 64))
        for _ in 0..<2000 {
            var data = base
            for _ in 0..<4 {
                let offset = Int.random(in: 0..<56, using: &generator)
                data[offset] = UInt8.random(in: 0...255, using: &generator)
            }
            _ = try? DIBImage.decode(data)
        }
    }
}
