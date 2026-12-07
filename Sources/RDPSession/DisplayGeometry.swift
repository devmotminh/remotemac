import Foundation

/// Desktop size and scale rules from [MS-RDPEDISP] 2.2.2.2.1 and [MS-RDPBCGR] 2.2.1.3.2.
enum DisplayGeometry {
    /// Display Control limits for one monitor.
    static let minimumSide = 200
    static let maximumSide = 8192
    /// The connect-time desktop size is limited by the core data; the Display Control channel
    /// raises it afterwards.
    static let maximumInitialWidth = 4096
    static let maximumInitialHeight = 2048

    /// Desktop scale factors offered to the server, in percent.
    static let desktopScaleFactors: [UInt32] = [100, 125, 150, 200]

    /// The Windows desktop scale for a Mac backing scale factor (1.0 → 100, 2.0 → 200),
    /// picking the nearest supported value.
    static func desktopScaleFactor(for scaleFactor: Double) -> UInt32 {
        guard scaleFactor.isFinite, scaleFactor > 0 else { return 100 }
        let percent = scaleFactor * 100
        return desktopScaleFactors.min { abs(Double($0) - percent) < abs(Double($1) - percent) } ?? 100
    }

    /// The device scale factor that goes with a desktop scale factor (valid values 100, 140
    /// and 180).
    static func deviceScaleFactor(forDesktopScale desktop: UInt32) -> UInt32 {
        switch desktop {
        case ..<125: return 100
        case ..<200: return 140
        default: return 180
        }
    }

    /// A size the Display Control channel accepts: each side within 200...8192 and an even
    /// width.
    static func layoutSize(width: Int, height: Int) -> (width: Int, height: Int) {
        var w = min(max(width, minimumSide), maximumSide)
        let h = min(max(height, minimumSide), maximumSide)
        if w % 2 != 0 { w -= 1 }
        return (w, h)
    }

    /// The size requested at connect time: the layout size, capped to what the core data can
    /// carry.
    static func initialSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let layout = layoutSize(width: width, height: height)
        var w = min(layout.width, maximumInitialWidth)
        if w % 2 != 0 { w -= 1 }
        return (w, min(layout.height, maximumInitialHeight))
    }
}
