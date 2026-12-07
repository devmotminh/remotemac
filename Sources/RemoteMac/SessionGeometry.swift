import CoreGraphics
import Foundation

/// Pure geometry shared by the session view's renderer and its pointer mapping.
enum SessionGeometry {
    /// The largest rect with `content`'s aspect ratio, centred in `bounds`.
    static func fitRect(content: CGSize, in bounds: CGRect) -> CGRect {
        guard content.width > 0, content.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / content.width, bounds.height / content.height)
        let size = CGSize(width: content.width * scale, height: content.height * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    /// Maps a point in view coordinates (origin bottom-left, as AppKit reports it) to a remote pixel,
    /// clamped to the desktop. `remote` is the desktop size in pixels.
    static func remotePoint(viewPoint p: CGPoint, viewBounds: CGRect, remote: CGSize) -> (x: Int, y: Int)? {
        guard remote.width >= 1, remote.height >= 1 else { return nil }
        let fit = fitRect(content: remote, in: viewBounds)
        guard fit.width > 0, fit.height > 0 else { return nil }
        let u = (p.x - fit.minX) / fit.width
        let v = 1 - (p.y - fit.minY) / fit.height
        let x = Int((u * remote.width).rounded(.down))
        let y = Int((v * remote.height).rounded(.down))
        return (min(max(x, 0), Int(remote.width) - 1), min(max(y, 0), Int(remote.height) - 1))
    }

    /// The pixel size to request from the server for a view: even, at least 200, at most 8192 per side.
    static func desktopPixelSize(points: CGSize, scale: CGFloat) -> (width: Int, height: Int) {
        func even(_ value: CGFloat) -> Int {
            let pixels = Int((value * max(scale, 1)).rounded(.down))
            return min(max(pixels - pixels % 2, 200), 8192)
        }
        return (even(points.width), even(points.height))
    }
}
