import CoreGraphics
import Foundation
import InputEngine
import IOSurface
import RDPSession

/// The slice of `RDPSessionController` a session tab uses. `RDPSessionBackend` adapts the real controller;
/// tests substitute a recording double to check visibility, clipboard and input routing.
@MainActor
protocol SessionBackend: AnyObject {
    var delegate: SessionBackendDelegate? { get set }
    var state: SessionState { get }
    func connect()
    func disconnect()
    func send(_ inputs: [RemoteInput])
    func sendMouse(_ event: MouseEvent)
    func resize(width: Int, height: Int, scaleFactor: Double)
    /// Hidden sessions stop receiving graphics (Suppress Output) and mute audio.
    func setVisible(_ visible: Bool)
    /// Only the focused session announces and receives clipboard formats.
    func setClipboardActive(_ active: Bool)
    /// Brings the remote Caps Lock and Num Lock in line with the Mac, on session focus.
    func syncLockKeys(capsLock: Bool, numLock: Bool)
}

/// Session events, delivered on the main queue.
@MainActor
protocol SessionBackendDelegate: AnyObject {
    func backend(_ backend: SessionBackend, didChangeState state: SessionState)
    func backend(_ backend: SessionBackend, didUpdateFrame frame: IOSurfaceRef, dirty: CGRect)
    func backend(_ backend: SessionBackend, didUpdateCursor image: CGImage?, hotspot: CGPoint)
    func backend(_ backend: SessionBackend, didUpdateStats stats: SessionStats)
    func backend(_ backend: SessionBackend, didVerifyCertificate certificate: CertificateInfo, trust: CertificateTrust)
}

/// Thin adapter from `RDPSessionController` to `SessionBackend`.
@MainActor
final class RDPSessionBackend: SessionBackend, RDPSessionDelegate {
    private let controller: RDPSessionController
    weak var delegate: SessionBackendDelegate?

    init(configuration: SessionConfiguration, knownHosts: KnownHostsStore = .shared) {
        controller = RDPSessionController(configuration: configuration, knownHosts: knownHosts)
        controller.delegate = self
    }

    var state: SessionState { controller.state }
    func connect() { controller.connect() }
    func disconnect() { controller.disconnect() }
    func send(_ inputs: [RemoteInput]) { controller.send(inputs) }
    func sendMouse(_ event: MouseEvent) { controller.sendMouse(event) }
    func resize(width: Int, height: Int, scaleFactor: Double) { controller.resize(width: width, height: height, scaleFactor: scaleFactor) }
    func setVisible(_ visible: Bool) { controller.setVisible(visible) }
    func setClipboardActive(_ active: Bool) { controller.setClipboardActive(active) }
    func syncLockKeys(capsLock: Bool, numLock: Bool) { controller.syncLockKeys(capsLock: capsLock, numLock: numLock) }

    // RDPSessionDelegate calls arrive on the main queue (documented contract of RDPSession).

    nonisolated func session(_ s: RDPSessionController, didChangeState state: SessionState) {
        MainActor.assumeIsolated { delegate?.backend(self, didChangeState: state) }
    }

    nonisolated func session(_ s: RDPSessionController, didUpdateFrame frame: IOSurfaceRef, dirty: CGRect) {
        MainActor.assumeIsolated { delegate?.backend(self, didUpdateFrame: frame, dirty: dirty) }
    }

    nonisolated func session(_ s: RDPSessionController, didUpdateCursor image: CGImage?, hotspot: CGPoint) {
        MainActor.assumeIsolated { delegate?.backend(self, didUpdateCursor: image, hotspot: hotspot) }
    }

    nonisolated func session(_ s: RDPSessionController, didUpdateStats stats: SessionStats) {
        MainActor.assumeIsolated { delegate?.backend(self, didUpdateStats: stats) }
    }

    nonisolated func session(_ s: RDPSessionController, didVerifyCertificate certificate: CertificateInfo, trust: CertificateTrust) {
        MainActor.assumeIsolated { delegate?.backend(self, didVerifyCertificate: certificate, trust: trust) }
    }
}

/// Backends that were dropped while their session thread may still be running (a closed tab or a Retry).
/// Quit waits for these too, so no session thread is left tearing down TLS while the process exits.
@MainActor
enum DrainingBackends {
    private static var backends: [SessionBackend] = []

    static func add(_ backend: SessionBackend) {
        prune()
        backends.append(backend)
    }

    static var allFinished: Bool {
        prune()
        return backends.isEmpty
    }

    private static func prune() {
        backends.removeAll { backend in
            switch backend.state {
            case .disconnected, .failed, .idle: return true
            case .connecting, .connected, .reconnecting: return false
            }
        }
    }
}
