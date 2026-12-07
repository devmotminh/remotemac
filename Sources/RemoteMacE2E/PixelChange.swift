import Foundation

/// A 32-bit BGRA image copied out of a capture buffer or an IOSurface.
struct PixelFrame: Equatable {
    var width: Int
    var height: Int
    var bytesPerRow: Int
    var data: [UInt8]

    init(width: Int, height: Int, bytesPerRow: Int, data: [UInt8]) {
        precondition(width >= 0 && height >= 0 && bytesPerRow >= width * 4 && data.count >= bytesPerRow * height,
                     "PixelFrame dimensions do not match its buffer")
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.data = data
    }

    /// Copies `height` rows of `width` BGRA pixels from a locked buffer.
    init(copying base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) {
        let tight = width * 4
        var bytes = [UInt8](repeating: 0, count: tight * height)
        bytes.withUnsafeMutableBytes { destination in
            guard let out = destination.baseAddress else { return }
            for row in 0..<height {
                memcpy(out + row * tight, base + row * bytesPerRow, tight)
            }
        }
        self.init(width: width, height: height, bytesPerRow: tight, data: bytes)
    }
}

/// Counts pixels that changed between two frames, ignoring small codec noise.
enum PixelChange {
    /// Larger than a text caret, so caret blink can never count as the response.
    static let defaultThreshold = 1_500
    /// Per-channel difference below which a pixel counts as unchanged (H.264 and scaling noise).
    static let defaultChannelTolerance = 32

    /// Number of pixels whose B, G or R channel moved by more than `tolerance`. Stops counting
    /// once `stopAt` is reached, since the caller only needs to know the threshold was crossed.
    /// Returns nil when the frames differ in size.
    static func changedPixels(_ a: PixelFrame, _ b: PixelFrame, tolerance: Int = defaultChannelTolerance,
                              stopAt: Int = .max) -> Int? {
        guard a.width == b.width, a.height == b.height else { return nil }
        var changed = 0
        a.data.withUnsafeBufferPointer { pa in
            b.data.withUnsafeBufferPointer { pb in
                rows: for row in 0..<a.height {
                    let ra = row * a.bytesPerRow
                    let rb = row * b.bytesPerRow
                    for column in 0..<a.width {
                        let ia = ra + column * 4
                        let ib = rb + column * 4
                        if abs(Int(pa[ia]) - Int(pb[ib])) > tolerance
                            || abs(Int(pa[ia + 1]) - Int(pb[ib + 1])) > tolerance
                            || abs(Int(pa[ia + 2]) - Int(pb[ib + 2])) > tolerance {
                            changed += 1
                            if changed >= stopAt { break rows }
                        }
                    }
                }
            }
        }
        return changed
    }

    /// True when more than `threshold` pixels changed.
    static func exceedsThreshold(_ before: PixelFrame, _ after: PixelFrame, threshold: Int = defaultThreshold,
                                 tolerance: Int = defaultChannelTolerance) -> Bool {
        guard let count = changedPixels(before, after, tolerance: tolerance, stopAt: threshold + 1) else { return false }
        return count > threshold
    }

    /// Cheap content fingerprint (FNV-1a over every `rowStride`-th row) to tell a fresh frame
    /// from a re-delivered stale one.
    static func fingerprint(base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, rowStride: Int = 4) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        for row in stride(from: 0, to: height, by: max(rowStride, 1)) {
            let line = bytes + row * bytesPerRow
            for index in 0..<(width * 4) {
                hash = (hash ^ UInt64(line[index])) &* 0x0000_0100_0000_01B3
            }
        }
        return hash
    }
}
