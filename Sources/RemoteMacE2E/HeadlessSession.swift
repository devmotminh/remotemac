import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import InputEngine
import IOSurface
import RDPSession

/// Records what one RDPSessionController reports. All callbacks arrive on the main queue.
final class SessionProbe: RDPSessionDelegate {
    let label: String
    let controller: RDPSessionController
    private(set) var states: [(time: Double, state: SessionState)] = []
    private(set) var frames = 0
    private(set) var lastFrameTime: Double = 0
    private(set) var surface: IOSurfaceRef?
    private(set) var stats: SessionStats?
    private(set) var statsTime: Double = 0
    /// Called for each delivered frame with its host time.
    var onFrame: ((IOSurfaceRef, Double) -> Void)?

    init(label: String, configuration: SessionConfiguration, knownHosts: KnownHostsStore) {
        self.label = label
        controller = RDPSessionController(configuration: configuration, knownHosts: knownHosts)
        controller.delegate = self
    }

    var state: SessionState { controller.state }
    var isConnected: Bool { controller.state == .connected }
    var isEnded: Bool {
        switch controller.state {
        case .failed, .disconnected: return true
        default: return false
        }
    }

    func session(_ s: RDPSessionController, didChangeState state: SessionState) {
        states.append((HostClock.nowSeconds(), state))
        Log.info("\(label): \(Self.describe(state))")
    }

    func session(_ s: RDPSessionController, didUpdateFrame frame: IOSurfaceRef, dirty: CGRect) {
        frames += 1
        surface = frame
        lastFrameTime = HostClock.nowSeconds()
        onFrame?(frame, lastFrameTime)
    }

    func session(_ s: RDPSessionController, didUpdateCursor image: CGImage?, hotspot: CGPoint) {}

    func session(_ s: RDPSessionController, didUpdateStats stats: SessionStats) {
        self.stats = stats
        statsTime = HostClock.nowSeconds()
    }

    /// State text safe for logs (SessionErrorMapper messages carry no host or user names).
    static func describe(_ state: SessionState) -> String {
        switch state {
        case .idle: return "idle"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case let .reconnecting(attempt): return "reconnecting(\(attempt))"
        case let .disconnected(reason): return "disconnected(\(reason ?? "-"))"
        case let .failed(message): return "failed(\(message))"
        }
    }

    /// Connects and waits for `connected` or an end state.
    func connectAndWait(timeout: TimeInterval) -> Bool {
        controller.connect()
        spin(timeout) { self.isConnected || self.isEnded }
        return isConnected
    }

    /// Normal RDP disconnect (never log off), then waits for the end state.
    func disconnectAndWait(timeout: TimeInterval = 15) {
        guard !isEnded, controller.state != .idle else { return }
        controller.disconnect()
        spin(timeout) { self.isEnded }
    }

    /// Bytes received and time of the latest stats callback.
    var byteSample: (bytes: UInt64, time: Double) {
        (stats?.bytesReceived ?? 0, statsTime)
    }

    /// Saves the framebuffer as PNG for diagnosing a run. Only for the test VPS: production
    /// desktops are never captured (the load test has no such option).
    func writeSnapshot(to url: URL) {
        guard let surface, IOSurfaceLock(surface, .readOnly, nil) == kIOReturnSuccess else { return }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        guard let context = CGContext(data: IOSurfaceGetBaseAddress(surface), width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let image = context.makeImage() else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }

    /// Fingerprint of the current framebuffer contents.
    func surfaceFingerprint() -> UInt64? {
        guard let surface, IOSurfaceLock(surface, .readOnly, nil) == kIOReturnSuccess else { return nil }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        return PixelChange.fingerprint(base: IOSurfaceGetBaseAddress(surface), width: IOSurfaceGetWidth(surface),
                                       height: IOSurfaceGetHeight(surface), bytesPerRow: IOSurfaceGetBytesPerRow(surface))
    }
}

/// Inbound byte rate between two stats samples.
func byteRate(_ start: (bytes: UInt64, time: Double), _ end: (bytes: UInt64, time: Double)) -> Double {
    guard end.time > start.time, end.bytes >= start.bytes else { return 0 }
    return Double(end.bytes - start.bytes) / (end.time - start.time)
}

/// Remote actions sent through RDPSession directly (headless runs on the test VPS only).
enum RemoteKeys {
    static let winScancode: UInt16 = 0x5B
    static let rScancode: UInt16 = 0x13
    static let enterScancode: UInt16 = 0x1C
    static let escapeScancode: UInt16 = 0x01

    static func press(_ code: UInt16, extended: Bool = false) -> [RemoteInput] {
        [.key(.scancode(code, extended: extended), down: true), .key(.scancode(code, extended: extended), down: false)]
    }

    static func unicode(_ text: String) -> [RemoteInput] {
        text.utf16.flatMap { [RemoteInput.unicode($0, down: true), .unicode($0, down: false)] }
    }

    /// A self-terminating PowerShell window that keeps printing, so the remote screen changes
    /// continuously for `seconds` and then the window closes on its own. False if not started.
    @discardableResult
    static func startScrollingWorkload(seconds: Int, on probe: SessionProbe, snapshots: URL? = nil) -> Bool {
        run("powershell -NoP -C \"$e=(Get-Date).AddSeconds(\(seconds));while((Get-Date) -lt $e){Get-Random;Start-Sleep -m 15}\"",
            on: probe, snapshots: snapshots)
    }
}

extension SessionProbe {
    /// Copies a rectangle of the framebuffer (remote pixels).
    func crop(_ rect: CGRect) -> PixelFrame? {
        guard let surface, IOSurfaceLock(surface, .readOnly, nil) == kIOReturnSuccess else { return nil }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        let r = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard r.width > 0, r.height > 0 else { return nil }
        let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        let origin = IOSurfaceGetBaseAddress(surface) + Int(r.minY) * bytesPerRow + Int(r.minX) * 4
        return PixelFrame(copying: UnsafeRawPointer(origin), width: Int(r.width), height: Int(r.height), bytesPerRow: bytesPerRow)
    }

    /// Share of sampled pixels that are not black.
    func paintedFraction() -> Double {
        guard let surface, IOSurfaceLock(surface, .readOnly, nil) == kIOReturnSuccess else { return 0 }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        var total = 0
        var painted = 0
        for row in stride(from: 0, to: IOSurfaceGetHeight(surface), by: 8) {
            for column in stride(from: 0, to: IOSurfaceGetWidth(surface), by: 8) {
                let p = base + row * bytesPerRow + column * 4
                total += 1
                if Int(p[0]) + Int(p[1]) + Int(p[2]) > 24 { painted += 1 }
            }
        }
        return total > 0 ? Double(painted) / Double(total) : 0
    }

    /// The first frames after a (re)connect are black: waits until at least a third of the
    /// desktop is painted and has stayed so for `hold` seconds.
    func waitForPaintedDesktop(timeout: TimeInterval = 30, hold: TimeInterval = 2) -> Bool {
        var paintedSince: Double?
        return spin(timeout) {
            guard self.isConnected else { return false }
            let now = HostClock.nowSeconds()
            if self.paintedFraction() >= 0.33 {
                if paintedSince == nil { paintedSince = now }
                return now - (paintedSince ?? now) >= hold
            }
            paintedSince = nil
            return false
        }
    }
}

/// Builds the test-VPS session configuration.
func testHostConfiguration(_ context: TestHostContext, width: Int = 1280, height: Int = 800) -> SessionConfiguration {
    SessionConfiguration(host: context.config.host, port: context.config.port, username: context.config.username,
                         password: context.password, width: width, height: height, scaleFactor: 1,
                         clipboard: false, audio: false, dynamicResolution: false, udp: false)
}

/// A private, empty known-hosts store: the real trust-on-first-use path without touching the
/// user's file. Deleted on exit.
func temporaryKnownHosts() throws -> KnownHostsStore {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("remotemac-e2e-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    Cleanup.shared.add("remove temporary known-hosts store") { try? FileManager.default.removeItem(at: directory) }
    return KnownHostsStore(fileURL: directory.appendingPathComponent("known_hosts.json"))
}
