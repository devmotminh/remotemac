import CoreGraphics
import Foundation
import InputEngine
import IOSurface
import RDPSession
import XCTest

/// End-to-end test against a real RDP host. It connects only when both hold:
/// - the environment opts in explicitly with `REMOTEMAC_LIVE_TESTS=1`, and
/// - `~/.config/remotemac/test-host.json` exists (keys: host, port, username, keychainService).
/// Otherwise it is skipped before anything is read or connected, so a plain `swift test` never
/// touches the network.
///
/// Connecting takes over the logged-in desktop session of that account, so the test sends no
/// keyboard, Unicode, mouse or lock-key input to the host: whatever window is in the foreground
/// there is never typed into. Input plumbing is checked only through a view-only session, which
/// refuses every input event locally and counts it in `droppedInputEvents`.
///
/// The password comes from the Keychain in-process. The host, the user name and the password
/// are never printed: failures and the summary line only carry timings, sizes and codec names.
final class LiveSessionIntegrationTests: XCTestCase {
    /// The explicit opt-in. Nothing else (the config file alone included) enables the test.
    static let optInVariable = "REMOTEMAC_LIVE_TESTS"

    private struct TestHost: Decodable {
        var host: String
        var port: Int
        var username: String
        var keychainService: String
    }

    private final class Recorder: RDPSessionDelegate {
        var states: [SessionState] = []
        var frames = 0
        var surface: IOSurfaceRef?
        var stats: SessionStats?
        var statsTime: TimeInterval = 0
        var trust: CertificateTrust?

        func session(_ s: RDPSessionController, didChangeState state: SessionState) { states.append(state) }

        func session(_ s: RDPSessionController, didUpdateFrame frame: IOSurfaceRef, dirty: CGRect) {
            frames += 1
            surface = frame
        }

        func session(_ s: RDPSessionController, didUpdateCursor image: CGImage?, hotspot: CGPoint) {}

        func session(_ s: RDPSessionController, didUpdateStats stats: SessionStats) {
            self.stats = stats
            statsTime = ProcessInfo.processInfo.systemUptime
        }

        func session(_ s: RDPSessionController, didVerifyCertificate certificate: CertificateInfo, trust: CertificateTrust) {
            self.trust = trust
        }
    }

    /// Byte counter reading taken from the latest stats callback.
    private struct Sample {
        var bytes: UInt64
        var framesDecoded: UInt64
        var time: TimeInterval
    }

    private static let configURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/remotemac/test-host.json")

    private func loadHost() throws -> TestHost {
        guard ProcessInfo.processInfo.environment[Self.optInVariable] == "1" else {
            throw XCTSkip("Live RDP test disabled: it connects only with \(Self.optInVariable)=1 set and a test host configured")
        }
        guard FileManager.default.fileExists(atPath: Self.configURL.path) else {
            throw XCTSkip("No test host configured (~/.config/remotemac/test-host.json)")
        }
        do {
            return try JSONDecoder().decode(TestHost.self, from: Data(contentsOf: Self.configURL))
        } catch {
            // The decoding error could quote values from the file, so it is not printed.
            throw XCTSkip("The test host file could not be read")
        }
    }

    /// Reads the password from the Keychain into this process through a pipe from
    /// `security find-generic-password -w`, so it never appears in argv, the environment or
    /// the test output. SecItemCopyMatching is not used here: the item's access list names
    /// the `security` tool, and any other reader (xctest) gets a blocking SecurityAgent prompt.
    private func password(service: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-w"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()

        // A prompt would block the read forever: give up after 15 s.
        var timedOut = false
        let watchdog = DispatchWorkItem {
            if process.isRunning {
                timedOut = true
                process.terminate()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: watchdog)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        if timedOut {
            throw XCTSkip("Reading the test password from the Keychain timed out")
        }
        guard process.terminationStatus == 0,
              let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines), !value.isEmpty
        else {
            throw XCTSkip("The test password is not in the Keychain (exit \(process.terminationStatus))")
        }
        return value
    }

    /// Runs the main run loop (where delegate callbacks arrive) until `condition` holds.
    @discardableResult
    private func spin(timeout: TimeInterval, until condition: () -> Bool = { false }) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.05)))
        }
        return condition()
    }

    private func isEndState(_ state: SessionState?) -> Bool {
        switch state {
        case .failed, .disconnected: return true
        default: return false
        }
    }

    private func sample(_ recorder: Recorder) -> Sample {
        Sample(bytes: recorder.stats?.bytesReceived ?? 0, framesDecoded: recorder.stats?.framesDecoded ?? 0,
               time: recorder.statsTime)
    }

    private func rate(_ start: Sample, _ end: Sample) -> Double {
        guard end.time > start.time, end.bytes >= start.bytes else { return 0 }
        return Double(end.bytes - start.bytes) / (end.time - start.time)
    }

    /// True when the surface holds at least one non-black pixel.
    private func hasContent(_ surface: IOSurfaceRef) -> Bool {
        guard IOSurfaceLock(surface, .readOnly, nil) == kIOReturnSuccess else { return false }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        let rowBytes = IOSurfaceGetBytesPerRow(surface)
        let width = IOSurfaceGetWidth(surface)
        for row in stride(from: 0, to: IOSurfaceGetHeight(surface), by: 7) {
            let line = base + row * rowBytes
            for column in stride(from: 0, to: width * 4, by: 4) where line[column] | line[column + 1] | line[column + 2] != 0 {
                return true
            }
        }
        return false
    }

    func testLiveSession() throws {
        let host = try loadHost()
        let secret = try password(service: host.keychainService)

        let storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("remotemac-live-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        // A private store: the real trust-on-first-use path, without touching the user's file.
        let store = KnownHostsStore(fileURL: storeDirectory.appendingPathComponent("known_hosts.json"))

        let configuration = SessionConfiguration(host: host.host, port: host.port, username: host.username,
                                                 password: secret, width: 1280, height: 800, scaleFactor: 1)
        let session = RDPSessionController(configuration: configuration, knownHosts: store)
        let recorder = Recorder()
        session.delegate = recorder
        var summary: [String] = []
        defer {
            if !isEndState(session.state) {
                session.disconnect()
                spin(timeout: 10) { self.isEndState(session.state) }
            }
            print("[RDPSession live] " + summary.joined(separator: " "))
        }

        // Connect.
        let connectStart = Date()
        session.connect()
        let connected = spin(timeout: 45) { session.state == .connected || self.isEndState(session.state) }
        guard connected, session.state == .connected else {
            XCTFail("Not connected: \(session.state)")
            return
        }
        summary.append(String(format: "connect=%.0fms", Date().timeIntervalSince(connectStart) * 1000))
        XCTAssertEqual(recorder.trust, .trustedOnFirstUse)

        XCTAssertTrue(spin(timeout: 20) { recorder.surface != nil }, "No frame after connecting")
        summary.append(String(format: "firstFrame=%.0fms", Date().timeIntervalSince(connectStart) * 1000))
        let surface = try XCTUnwrap(recorder.surface)
        XCTAssertGreaterThan(IOSurfaceGetWidth(surface), 0)
        XCTAssertGreaterThan(IOSurfaceGetHeight(surface), 0)
        XCTAssertTrue(spin(timeout: 10) { self.hasContent(recorder.surface ?? surface) }, "The frame is empty")
        summary.append("desktop=\(IOSurfaceGetWidth(surface))x\(IOSurfaceGetHeight(surface))")

        XCTAssertTrue(spin(timeout: 10) { recorder.stats?.codec != nil }, "No codec reported")
        let stats = try XCTUnwrap(recorder.stats)
        summary.append("codec=\(stats.codec ?? "none") transport=\(stats.transport.rawValue)")
        summary.append("rtt=\(stats.rttMilliseconds.map(String.init) ?? "n/a")ms(\(stats.rttSource?.rawValue ?? "-"))")

        // Hidden: no frames delivered, and the server should stop sending graphics.
        session.setVisible(false)
        spin(timeout: 1.2) // let in-flight updates drain and a stats sample land
        let hiddenFrames = recorder.frames
        let hiddenStart = sample(recorder)
        spin(timeout: 3.2)
        let hiddenEnd = sample(recorder)
        let hiddenDelivered = recorder.frames - hiddenFrames
        XCTAssertEqual(hiddenDelivered, 0, "Frames were delivered while hidden")

        // Visible again: frames resume after the full refresh.
        let visibleFrames = recorder.frames
        session.setVisible(true)
        let visibleStart = sample(recorder)
        XCTAssertTrue(spin(timeout: 5) { recorder.frames > visibleFrames }, "Frames did not resume")
        spin(timeout: 3.2)
        let visibleEnd = sample(recorder)

        let hiddenRate = rate(hiddenStart, hiddenEnd)
        let visibleRate = rate(visibleStart, visibleEnd)
        let hiddenDecoded = hiddenEnd.framesDecoded &- hiddenStart.framesDecoded
        let honoured = hiddenRate <= 20_000 && (visibleRate == 0 || hiddenRate <= visibleRate * 0.05)
        summary.append(String(format: "hiddenInbound=%.0fB/s visibleInbound=%.0fB/s hiddenGfxFrames=%llu hiddenDelivered=%d",
                              hiddenRate, visibleRate, hiddenDecoded, hiddenDelivered))
        summary.append("suppressOutput=\(honoured ? "honoured" : "NOT-honoured")")

        // Resize through the Display Control channel.
        session.resize(width: 1024, height: 768, scaleFactor: 1)
        let resized = spin(timeout: 15) {
            guard let surface = recorder.surface else { return false }
            return IOSurfaceGetWidth(surface) == 1024 && IOSurfaceGetHeight(surface) == 768
        }
        XCTAssertTrue(resized, "The desktop was not resized")
        spin(timeout: 1.5) { recorder.stats?.desktopWidth == 1024 }
        summary.append("resize=\(resized ? "1024x768" : "failed") statsDesktop=\(recorder.stats?.desktopWidth ?? 0)x\(recorder.stats?.desktopHeight ?? 0)")
        XCTAssertEqual(session.state, .connected)

        // Clean disconnect.
        session.disconnect()
        XCTAssertTrue(spin(timeout: 15) { self.isEndState(session.state) }, "Disconnect did not finish")
        XCTAssertEqual(session.state, .disconnected(reason: nil))
        XCTAssertFalse(recorder.states.contains { if case .reconnecting = $0 { return true } else { return false } })
        summary.append("states=\(recorder.states.count)")

        // Input plumbing, through a view-only session: every event is refused locally and
        // counted, nothing reaches the host, and the count shows in the session's stats.
        let viewOnlyConfiguration = SessionConfiguration(host: host.host, port: host.port, username: host.username,
                                                         password: secret, width: 1280, height: 800, scaleFactor: 1,
                                                         clipboard: false, audio: false, dynamicResolution: false,
                                                         viewOnly: true)
        let viewOnly = RDPSessionController(configuration: viewOnlyConfiguration, knownHosts: store)
        let viewOnlyRecorder = Recorder()
        viewOnly.delegate = viewOnlyRecorder
        defer {
            if !isEndState(viewOnly.state) {
                viewOnly.disconnect()
                spin(timeout: 10) { self.isEndState(viewOnly.state) }
            }
        }
        viewOnly.connect()
        let viewOnlyConnected = spin(timeout: 45) { viewOnly.state == .connected || self.isEndState(viewOnly.state) }
        guard viewOnlyConnected, viewOnly.state == .connected else {
            XCTFail("The view-only session did not connect: \(viewOnly.state)")
            return
        }
        XCTAssertEqual(viewOnlyRecorder.trust, .trusted, "The certificate stored on first use was not recognised")
        let refused = Self.sendEveryInputKind(to: viewOnly)
        XCTAssertEqual(viewOnly.droppedInputEvents, refused, "A view-only session let input through")
        XCTAssertTrue(spin(timeout: 5) { viewOnlyRecorder.stats?.droppedInputEvents == refused },
                      "The dropped input count did not reach the session stats")
        XCTAssertEqual(viewOnly.state, .connected)
        summary.append("viewOnlyDropped=\(viewOnly.droppedInputEvents)/\(refused)")

        viewOnly.disconnect()
        XCTAssertTrue(spin(timeout: 15) { self.isEndState(viewOnly.state) }, "The view-only disconnect did not finish")
        XCTAssertEqual(viewOnly.state, .disconnected(reason: nil))
    }

    /// Calls every input entry point once and returns how many events a view-only session must
    /// refuse. Refuses to run on any other session: this test never sends input to the host.
    private static func sendEveryInputKind(to session: RDPSessionController) -> Int {
        precondition(session.configuration.viewOnly, "The live test only ever sends input to a view-only session")
        let keys: [RemoteInput] = [
            .key(.scancode(0x1E, extended: false), down: true),
            .key(.scancode(0x1E, extended: false), down: false),
            .unicode(0x0041, down: true),
            .unicode(0x0041, down: false),
        ]
        session.send(keys)
        session.sendMouse(MouseEvent(kind: .move, x: 10, y: 10))
        session.syncLockKeys(capsLock: false, numLock: false)
        return keys.count + 2
    }
}
