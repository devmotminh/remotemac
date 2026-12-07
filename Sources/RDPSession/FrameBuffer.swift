import CoreVideo
import Foundation
import IOSurface

/// An IOSurface that FreeRDP's GDI renders into directly (32-bit BGRA, top-down).
final class FrameBuffer {
    let surface: IOSurfaceRef
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let baseAddress: UnsafeMutableRawPointer
    private var lockDepth = 0

    /// Allocates a surface, or returns nil when the system refuses the size.
    init?(width: Int, height: Int) {
        guard width > 0, height > 0 else { return nil }
        let properties: [CFString: Any] = [
            kIOSurfaceWidth: width,
            kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: 4,
            kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
            kIOSurfaceBytesPerRow: IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4),
        ]
        guard let surface = IOSurfaceCreate(properties as CFDictionary) else { return nil }
        self.surface = surface
        self.width = width
        self.height = height
        bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        baseAddress = IOSurfaceGetBaseAddress(surface)
        memset(baseAddress, 0, bytesPerRow * height)
    }

    /// CPU access begins (balanced with `endWriting`). Only the session thread writes.
    func beginWriting() {
        if lockDepth == 0 {
            IOSurfaceLock(surface, [], nil)
        }
        lockDepth += 1
    }

    func endWriting() {
        guard lockDepth > 0 else { return }
        lockDepth -= 1
        if lockDepth == 0 {
            IOSurfaceUnlock(surface, [], nil)
        }
    }

    /// Ends any CPU access still open (before the surface is replaced).
    func finishWriting() {
        if lockDepth > 0 {
            lockDepth = 0
            IOSurfaceUnlock(surface, [], nil)
        }
    }
}
