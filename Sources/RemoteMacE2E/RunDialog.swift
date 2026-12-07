import CoreGraphics
import Foundation
import IOSurface

/// Pixel evidence that the Windows Run dialog, and nothing else, reacted to Win+R and to the
/// typed command. Remote keystrokes are only sent when every check passes, because the test VPS
/// may have a foreign window in the foreground (a live browser session, another tool's terminal).
enum RunDialog {
    /// Changed pixels with their bounding box, in the coordinates of the compared frames.
    struct Change: Equatable {
        var count: Int
        var bounds: CGRect?
    }

    /// Pixels that changed between `a` and `b` (any of B, G, R moved by more than `tolerance`),
    /// skipping pixels set in `ignore` (row-major, `a.width * a.height`). Nil on a size mismatch.
    static func change(_ a: PixelFrame, _ b: PixelFrame, tolerance: Int = 8, ignore: [Bool]? = nil) -> Change? {
        guard a.width == b.width, a.height == b.height else { return nil }
        if let ignore, ignore.count != a.width * a.height { return nil }
        var count = 0
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        a.data.withUnsafeBufferPointer { pa in
            b.data.withUnsafeBufferPointer { pb in
                for row in 0..<a.height {
                    for column in 0..<a.width {
                        if let ignore, ignore[row * a.width + column] { continue }
                        let ia = row * a.bytesPerRow + column * 4
                        let ib = row * b.bytesPerRow + column * 4
                        guard abs(Int(pa[ia]) - Int(pb[ib])) > tolerance
                            || abs(Int(pa[ia + 1]) - Int(pb[ib + 1])) > tolerance
                            || abs(Int(pa[ia + 2]) - Int(pb[ib + 2])) > tolerance else { continue }
                        count += 1
                        minX = min(minX, column); maxX = max(maxX, column)
                        minY = min(minY, row); maxY = max(maxY, row)
                    }
                }
            }
        }
        let bounds = count > 0 ? CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1) : nil
        return Change(count: count, bounds: bounds)
    }

    /// Marks every pixel that differs between consecutive frames (clocks, spinners, a terminal
    /// that keeps printing), so ongoing activity is not mistaken for the dialog.
    static func activityMask(_ frames: [PixelFrame], tolerance: Int = 8) -> [Bool]? {
        guard let first = frames.first else { return nil }
        var mask = [Bool](repeating: false, count: first.width * first.height)
        for (a, b) in zip(frames, frames.dropFirst()) {
            guard a.width == b.width, a.height == b.height else { return nil }
            for row in 0..<a.height {
                for column in 0..<a.width {
                    let ia = row * a.bytesPerRow + column * 4
                    let ib = row * b.bytesPerRow + column * 4
                    if abs(Int(a.data[ia]) - Int(b.data[ib])) > tolerance
                        || abs(Int(a.data[ia + 1]) - Int(b.data[ib + 1])) > tolerance
                        || abs(Int(a.data[ia + 2]) - Int(b.data[ib + 2])) > tolerance {
                        mask[row * a.width + column] = true
                    }
                }
            }
        }
        return mask
    }

    /// Where the Windows 11 Run dialog opens (bottom-left, above the taskbar), in remote pixels.
    /// The bottom 44 rows (the taskbar) are left out.
    static func searchRegion(width: Int, height: Int) -> CGRect {
        let top = max(0, height - 460)
        return CGRect(x: 0, y: top, width: min(640, width), height: max(0, height - 44 - top))
    }

    /// Run dialog geometry at 100% scaling: about 400 x 210 px, flush with the left edge and just
    /// above the taskbar. `bounds` is in search-region coordinates. Deliberately strict: a miss
    /// only means nothing is typed.
    static func looksLikeRunDialog(_ change: Change, region: CGRect, screenHeight: Int) -> Bool {
        guard let bounds = change.bounds else { return false }
        let screen = bounds.offsetBy(dx: region.minX, dy: region.minY)
        let fill = Double(change.count) / Double(bounds.width * bounds.height)
        return (300...600).contains(bounds.width) && (140...320).contains(bounds.height)
            && screen.minX <= 48
            && screen.maxY >= CGFloat(screenHeight - 44 - 120) && screen.maxY <= CGFloat(screenHeight - 20)
            && fill >= 0.2
    }

    /// The typed command must change pixels inside the dialog only (its text box), and enough of
    /// them to be text.
    static func typedInsideDialog(_ change: Change, dialog: CGRect, minimum: Int = 40) -> Bool {
        guard let bounds = change.bounds, change.count >= minimum else { return false }
        return dialog.insetBy(dx: -4, dy: -4).contains(bounds)
    }
}

extension RemoteKeys {
    /// Outcome of one Run-dialog attempt, for logs and the diagnostic subcommand.
    enum RunOutcome: Equatable {
        case started
        case desktopNotPainted
        case screenBusy
        case dialogNotConfirmed(String)
        case typingNotConfirmed(String)
    }

    /// Win+R, then the command and Return, each step gated on pixel evidence:
    /// 1. the desktop has painted and the bottom-left area is quiet (ongoing activity is masked),
    /// 2. a dialog-shaped change appears where the Run dialog opens,
    /// 3. typing the command changes pixels inside that dialog only.
    /// When step 2 fails nothing is typed; when step 3 fails Return is not pressed.
    static func runChecked(_ command: String, on probe: SessionProbe, snapshots: URL? = nil) -> RunOutcome {
        guard probe.waitForPaintedDesktop() else { return .desktopNotPainted }
        guard let surface = probe.surface else { return .desktopNotPainted }
        let width = IOSurfaceGetWidth(surface), height = IOSurfaceGetHeight(surface)
        let region = RunDialog.searchRegion(width: width, height: height)

        // Quiet period: 6 samples over 3 s; whatever moves in that time is masked out.
        var samples: [PixelFrame] = []
        for _ in 0..<6 {
            if let frame = probe.crop(region) { samples.append(frame) }
            spin(0.5)
        }
        guard samples.count == 6, let mask = RunDialog.activityMask(samples),
              let before = samples.last else { return .desktopNotPainted }
        let busy = Double(mask.filter { $0 }.count) / Double(mask.count)
        guard busy < 0.15 else { return .screenBusy }
        if let snapshots { probe.writeSnapshot(to: snapshots.appendingPathComponent("run-0-before.png")) }

        let session = probe.controller
        var dialog: CGRect?
        var lastChange: RunDialog.Change?
        var opened: PixelFrame?
        func openDialog(from base: PixelFrame) {
            session.send([.key(.scancode(winScancode, extended: true), down: true)] + press(rScancode)
                + [.key(.scancode(winScancode, extended: true), down: false)])
            spin(3) {
                guard let after = probe.crop(region), let change = RunDialog.change(base, after, ignore: mask) else { return false }
                lastChange = change
                guard RunDialog.looksLikeRunDialog(change, region: region, screenHeight: height), let bounds = change.bounds else { return false }
                dialog = bounds
                opened = after
                return true
            }
        }
        openDialog(from: before)
        if dialog == nil, lastChange?.count == 0 {
            // Nothing moved: a Run dialog left open (an earlier run stopped after Win+R) only
            // comes back to the front. Escape closes it; the retry goes ahead only when what
            // vanished has the Run dialog's shape and place.
            session.send(press(escapeScancode))
            var closed: PixelFrame?
            spin(2) {
                guard let after = probe.crop(region), let change = RunDialog.change(before, after, ignore: mask),
                      RunDialog.looksLikeRunDialog(change, region: region, screenHeight: height) else { return false }
                closed = after
                return true
            }
            if let closed {
                spin(0.5)
                openDialog(from: probe.crop(region) ?? closed)
            }
        }
        if let snapshots { probe.writeSnapshot(to: snapshots.appendingPathComponent("run-1-win-r.png")) }
        guard let dialog, let opened else {
            let detail = lastChange.map { "\($0.count) px in \($0.bounds.map { NSStringFromRect($0) } ?? "-")" } ?? "no frame"
            return .dialogNotConfirmed(detail)
        }
        spin(0.4) // the dialog settles (fade-in) before the comparison base is taken
        let settled = probe.crop(region) ?? opened

        session.send(unicode(command))
        spin(0.8)
        if let snapshots { probe.writeSnapshot(to: snapshots.appendingPathComponent("run-2-typed.png")) }
        guard let typed = probe.crop(region), let change = RunDialog.change(settled, typed, ignore: mask),
              RunDialog.typedInsideDialog(change, dialog: dialog) else {
            // The dialog opened in answer to Win+R, so it has focus: Escape closes it instead of
            // leaving it open, where it would hide the next run's Win+R (no visible change).
            session.send(press(escapeScancode))
            return .typingNotConfirmed("text did not appear inside the dialog")
        }
        session.send(press(enterScancode))
        return .started
    }

    /// `runChecked` with a log line; true when the command was started.
    static func run(_ command: String, on probe: SessionProbe, snapshots: URL? = nil) -> Bool {
        let outcome = runChecked(command, on: probe, snapshots: snapshots)
        switch outcome {
        case .started: return true
        case .desktopNotPainted: Log.info("remote desktop did not paint; nothing typed")
        case .screenBusy: Log.info("the remote screen kept changing; nothing typed")
        case .dialogNotConfirmed(let detail): Log.info("the Run dialog was not confirmed (\(detail)); nothing typed")
        case .typingNotConfirmed(let detail): Log.info("typing was not confirmed (\(detail)); Return not pressed")
        }
        return false
    }
}
