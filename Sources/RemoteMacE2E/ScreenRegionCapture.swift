import AppKit
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Captures a display region at the display refresh rate and detects the first frame that
/// differs from a baseline by more than the pixel threshold.
final class ScreenRegionCapture: NSObject, SCStreamOutput {
    /// Region in global display points (top-left origin).
    let region: CGRect
    let threshold: Int
    let refreshRate: Double

    private var stream: SCStream?
    private let queue = DispatchQueue(label: "RemoteMacE2E.capture", qos: .userInteractive)
    private let lock = NSLock()
    private var latest: (frame: PixelFrame, time: Double)?
    private var lastChangeTime: Double = 0
    private var armed: (baseline: PixelFrame, t0: Double)?
    private var detection: Double?
    private(set) var framesSeen = 0

    init(region: CGRect, threshold: Int = PixelChange.defaultThreshold) {
        self.region = region
        self.threshold = threshold
        refreshRate = Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
        super.init()
    }

    var frameIntervalMs: Double { 1000 / refreshRate }

    func start() throws {
        let content = try runAsync(timeout: 10) { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        guard let display = content.displays.first(where: { $0.frame.intersects(self.region) }) ?? content.displays.first else {
            throw HarnessError("No display to capture")
        }
        let scale = NSScreen.screens.first { $0.frame.width == display.frame.width }?.backingScaleFactor ?? 2
        let configuration = SCStreamConfiguration()
        // sourceRect is in the display's own point space.
        let local = region.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        configuration.sourceRect = local
        configuration.width = Int(local.width * scale)
        configuration.height = Int(local.height * scale)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(refreshRate.rounded()))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.queueDepth = 6
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try runAsync(timeout: 10) { try await stream.startCapture() }
        self.stream = stream
        Cleanup.shared.add("stop screen capture") { [weak self] in self?.stopQuietly() }
        guard spin(3, until: { self.lockedRead { self.latest != nil } }) else { throw HarnessError("Screen capture delivered no frame") }
    }

    func stop() {
        guard let stream else { return }
        self.stream = nil
        _ = try? runAsync(timeout: 5) { try await stream.stopCapture() }
    }

    private func stopQuietly() {
        guard let stream else { return }
        self.stream = nil
        stream.stopCapture { _ in }
    }

    private func lockedRead<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, Self.isComplete(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let frame = PixelFrame(copying: base, width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer),
                               bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer))

        lock.lock()
        let previous = latest?.frame
        let pending = armed
        lock.unlock()

        let changedFromPrevious = previous.map { PixelChange.exceedsThreshold($0, frame, threshold: threshold) } ?? false
        var hit: Double?
        if let pending, time > pending.t0, PixelChange.exceedsThreshold(pending.baseline, frame, threshold: threshold) {
            hit = time
        }

        lock.lock()
        latest = (frame, time)
        framesSeen += 1
        if changedFromPrevious { lastChangeTime = time }
        if let hit, armed != nil, detection == nil {
            detection = hit
            armed = nil
        }
        lock.unlock()
    }

    private static func isComplete(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }

    // MARK: Trials

    /// Host time in seconds on the ScreenCaptureKit presentation clock.
    static func hostSeconds(_ ticks: UInt64) -> Double {
        CMTimeGetSeconds(CMClockMakeHostTimeFromSystemUnits(ticks))
    }

    /// Waits until no frame-to-frame change above the threshold for `quiet` seconds.
    @discardableResult
    func waitForStable(quiet: TimeInterval = 0.25, timeout: TimeInterval = 2) -> Bool {
        spin(timeout) {
            let now = Self.hostSeconds(HostClock.now())
            return self.lockedRead { now - self.lastChangeTime >= quiet && self.latest != nil }
        }
    }

    /// Runs one trial: arms detection against the latest frame, calls `inject` (which returns
    /// the host ticks of the injected event), and waits up to `timeout` for the change.
    /// Returns the latency in milliseconds, or nil on timeout.
    func trial(timeout: TimeInterval = 1.0, inject: () -> UInt64) -> Double? {
        lock.lock()
        guard let baseline = latest?.frame else {
            lock.unlock()
            return nil
        }
        detection = nil
        // t0 is set after injection; until then a far-future t0 keeps detection off.
        armed = (baseline, .greatestFiniteMagnitude)
        lock.unlock()

        let t0 = Self.hostSeconds(inject())
        lock.lock()
        if armed != nil { armed = (baseline, t0) }
        lock.unlock()

        let found = spin(timeout + 0.05) { self.lockedRead { self.detection != nil } }
        lock.lock()
        let hit = detection
        armed = nil
        detection = nil
        lock.unlock()
        guard found, let hit else { return nil }
        let latency = (hit - t0) * 1000
        return latency <= timeout * 1000 ? latency : nil
    }
}
