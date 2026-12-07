import InputEngine
import RDPSession
import XCTest

/// A view-only session refuses every input event locally and counts it. No connection is made:
/// the session is never connected, and the refusal happens before anything is queued for a
/// transport.
final class ViewOnlySessionTests: XCTestCase {
    private func configuration(viewOnly: Bool) -> SessionConfiguration {
        // A reserved documentation address: nothing here ever connects.
        SessionConfiguration(host: "192.0.2.1", username: "nobody", password: "unused", width: 1280, height: 800,
                             clipboard: false, audio: false, viewOnly: viewOnly)
    }

    func testViewOnlySessionCountsEveryRefusedInputEvent() {
        let session = RDPSessionController(configuration: configuration(viewOnly: true),
                                           knownHosts: KnownHostsStore(fileURL: temporaryStoreURL()))
        session.send([
            .key(.scancode(0x1E, extended: false), down: true),
            .key(.scancode(0x1E, extended: false), down: false),
            .unicode(0x0041, down: true),
        ])
        XCTAssertEqual(session.droppedInputEvents, 3)
        session.sendMouse(MouseEvent(kind: .move, x: 1, y: 1))
        session.syncLockKeys(capsLock: true, numLock: false)
        XCTAssertEqual(session.droppedInputEvents, 5)
        session.send([])
        XCTAssertEqual(session.droppedInputEvents, 5, "An empty batch is not an event")
        XCTAssertEqual(session.state, .idle)
    }

    func testInteractiveSessionDoesNotCountInputAsDropped() {
        // Not connected, so the input goes nowhere; it is simply not refused as view-only.
        let session = RDPSessionController(configuration: configuration(viewOnly: false),
                                           knownHosts: KnownHostsStore(fileURL: temporaryStoreURL()))
        session.send([.unicode(0x0041, down: true)])
        session.sendMouse(MouseEvent(kind: .move, x: 1, y: 1))
        XCTAssertEqual(session.droppedInputEvents, 0)
    }

    private func temporaryStoreURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("remotemac-viewonly-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("known_hosts.json")
    }
}
