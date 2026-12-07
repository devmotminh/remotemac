import CFreeRDP
@testable import RDPSession
import XCTest

final class PointerEncoderTests: XCTestCase {
    private func encode(_ kind: MouseEvent.Kind, x: Int = 10, y: Int = 20) -> [PointerPDU] {
        PointerEncoder.encode(MouseEvent(kind: kind, x: x, y: y), desktopWidth: 1920, desktopHeight: 1080)
    }

    func testMoveUsesMoveFlag() {
        XCTAssertEqual(encode(.move), [PointerPDU(extended: false, flags: 0x0800, x: 10, y: 20)])
    }

    func testStandardButtons() {
        XCTAssertEqual(encode(.button(.left, down: true)).first?.flags, 0x9000)
        XCTAssertEqual(encode(.button(.left, down: false)).first?.flags, 0x1000)
        XCTAssertEqual(encode(.button(.right, down: true)).first?.flags, 0xA000)
        XCTAssertEqual(encode(.button(.middle, down: true)).first?.flags, 0xC000)
        XCTAssertEqual(encode(.button(.middle, down: false)).first?.flags, 0x4000)
        XCTAssertEqual(encode(.button(.right, down: false)).first?.extended, false)
    }

    func testExtraButtonsUseExtendedEvent() {
        XCTAssertEqual(encode(.button(.x1, down: true)), [PointerPDU(extended: true, flags: 0x8001, x: 10, y: 20)])
        XCTAssertEqual(encode(.button(.x1, down: false)), [PointerPDU(extended: true, flags: 0x0001, x: 10, y: 20)])
        XCTAssertEqual(encode(.button(.x2, down: true)), [PointerPDU(extended: true, flags: 0x8002, x: 10, y: 20)])
    }

    func testVerticalWheelSignAndSteps() {
        // One notch up: rotation +120 (0x78).
        XCTAssertEqual(encode(.wheel(delta: 120)).map(\.flags), [0x0200 | 0x0078])
        // One notch down: -120 as 9-bit two's complement is 0x188, which sets the sign bit 0x100.
        XCTAssertEqual(encode(.wheel(delta: -120)).map(\.flags), [0x0200 | 0x0188])
        // Larger deltas are split into 120-unit steps plus the remainder.
        XCTAssertEqual(encode(.wheel(delta: 250)).map(\.flags), [0x0278, 0x0278, 0x020A])
        XCTAssertEqual(encode(.wheel(delta: -130)).map(\.flags), [0x0388, 0x03F6])
        XCTAssertTrue(encode(.wheel(delta: 0)).isEmpty)
    }

    func testHorizontalWheel() {
        XCTAssertEqual(encode(.horizontalWheel(delta: 120)).map(\.flags), [0x0400 | 0x0078])
        XCTAssertEqual(encode(.horizontalWheel(delta: -60)).map(\.flags), [0x0400 | 0x01C4])
    }

    func testRotationBitsMatchFreeRDPDecoding() {
        for value in [-256, -120, -1, 1, 119, 120, 255] {
            let bits = PointerEncoder.rotationBits(value)
            // The decoding FreeRDP itself uses (client/common/client.c).
            var decoded = Int(bits & 0xFF)
            if bits & UInt16(PTR_FLAGS_WHEEL_NEGATIVE) != 0 { decoded = -(0x100 - decoded) }
            XCTAssertEqual(decoded, value)
        }
    }

    func testCoordinatesAreClampedToDesktop() {
        XCTAssertEqual(encode(.move, x: -5, y: 5000).first.map { [$0.x, $0.y] }, [0, 1079])
        XCTAssertEqual(encode(.move, x: 1920, y: 0).first?.x, 1919)
    }
}

final class WheelAccumulatorTests: XCTestCase {
    func testLineScrollsAreWholeNotches() {
        var accumulator = WheelAccumulator()
        let result = accumulator.add(deltaX: 0, deltaY: 1, precise: false)
        XCTAssertEqual(result.vertical, 120)
        XCTAssertEqual(result.horizontal, 0)
        XCTAssertEqual(accumulator.add(deltaX: 0, deltaY: -2, precise: false).vertical, -240)
    }

    func testPreciseScrollsKeepTheRemainder() {
        var accumulator = WheelAccumulator()
        XCTAssertEqual(accumulator.add(deltaX: 0, deltaY: 0.1, precise: true).vertical, 0)
        XCTAssertEqual(accumulator.add(deltaX: 0, deltaY: 0.2, precise: true).vertical, 1) // 1.2 units in total
        XCTAssertEqual(accumulator.add(deltaX: 0, deltaY: 10, precise: true).vertical, 40)
    }

    func testHorizontalSignFollowsWindows() {
        var accumulator = WheelAccumulator()
        // AppKit's positive X moves content right, which is a scroll to the left on Windows.
        XCTAssertEqual(accumulator.add(deltaX: 1, deltaY: 0, precise: false).horizontal, -120)
    }
}

final class DisplayGeometryTests: XCTestCase {
    func testDesktopScaleFactorMapping() {
        XCTAssertEqual(DisplayGeometry.desktopScaleFactor(for: 1.0), 100)
        XCTAssertEqual(DisplayGeometry.desktopScaleFactor(for: 1.25), 125)
        XCTAssertEqual(DisplayGeometry.desktopScaleFactor(for: 1.5), 150)
        XCTAssertEqual(DisplayGeometry.desktopScaleFactor(for: 2.0), 200)
        XCTAssertEqual(DisplayGeometry.desktopScaleFactor(for: 1.1), 100)
        XCTAssertEqual(DisplayGeometry.desktopScaleFactor(for: 1.8), 200)
        XCTAssertEqual(DisplayGeometry.desktopScaleFactor(for: 3.0), 200)
        XCTAssertEqual(DisplayGeometry.desktopScaleFactor(for: 0), 100)
        XCTAssertEqual(DisplayGeometry.desktopScaleFactor(for: .nan), 100)
    }

    func testDeviceScaleFactor() {
        XCTAssertEqual(DisplayGeometry.deviceScaleFactor(forDesktopScale: 100), 100)
        XCTAssertEqual(DisplayGeometry.deviceScaleFactor(forDesktopScale: 125), 140)
        XCTAssertEqual(DisplayGeometry.deviceScaleFactor(forDesktopScale: 150), 140)
        XCTAssertEqual(DisplayGeometry.deviceScaleFactor(forDesktopScale: 200), 180)
    }

    func testLayoutSizeIsEvenAndInRange() {
        XCTAssertTrue(DisplayGeometry.layoutSize(width: 1281, height: 801) == (1280, 801))
        XCTAssertTrue(DisplayGeometry.layoutSize(width: 50, height: 9000) == (200, 8192))
        XCTAssertTrue(DisplayGeometry.layoutSize(width: 9999, height: 100) == (8192, 200))
    }

    func testInitialSizeIsCapped() {
        XCTAssertTrue(DisplayGeometry.initialSize(width: 5120, height: 2880) == (4096, 2048))
        XCTAssertTrue(DisplayGeometry.initialSize(width: 2880, height: 1800) == (2880, 1800))
    }
}

final class ReconnectPolicyTests: XCTestCase {
    func testBackoffSchedule() {
        XCTAssertEqual(ReconnectPolicy.schedule, [1, 2, 4, 8, 16, 30, 30, 30, 30, 30])
        XCTAssertEqual(ReconnectPolicy.maximumAttempts, 10)
    }

    func testOnlyNetworkDropsReconnect() {
        let none = UInt32(ERRINFO_SUCCESS)
        XCTAssertTrue(ReconnectPolicy.isReconnectable(errorInfo: none, lastError: 0))
        XCTAssertTrue(ReconnectPolicy.isReconnectable(errorInfo: none, lastError: UInt32(RM_ERROR_CONNECT_TRANSPORT_FAILED)))
        XCTAssertFalse(ReconnectPolicy.isReconnectable(errorInfo: UInt32(ERRINFO_DISCONNECTED_BY_OTHER_CONNECTION), lastError: 0))
        XCTAssertFalse(ReconnectPolicy.isReconnectable(errorInfo: UInt32(ERRINFO_LOGOFF_BY_USER), lastError: 0))
        XCTAssertFalse(ReconnectPolicy.isReconnectable(errorInfo: UInt32(ERRINFO_RPC_INITIATED_LOGOFF), lastError: 0))
        XCTAssertFalse(ReconnectPolicy.isReconnectable(errorInfo: UInt32(ERRINFO_RPC_INITIATED_DISCONNECT), lastError: 0))
        XCTAssertFalse(ReconnectPolicy.isReconnectable(errorInfo: UInt32(ERRINFO_RPC_INITIATED_DISCONNECT_BY_USER), lastError: 0))
        XCTAssertFalse(ReconnectPolicy.isReconnectable(errorInfo: none, lastError: UInt32(RM_ERROR_CONNECT_LOGON_FAILURE)))
        XCTAssertFalse(ReconnectPolicy.isReconnectable(errorInfo: none, lastError: UInt32(RM_ERROR_CONNECT_CANCELLED)))
    }
}

final class SessionErrorMapperTests: XCTestCase {
    func testWrongCredentials() {
        for code in [RM_ERROR_CONNECT_LOGON_FAILURE, RM_ERROR_CONNECT_WRONG_PASSWORD, RM_ERROR_AUTHENTICATION_FAILED] {
            XCTAssertEqual(SessionErrorMapper.connectFailureMessage(lastError: UInt32(code), errorInfo: 0, certificateRejected: false),
                           "The user name or password is incorrect.")
            XCTAssertTrue(SessionErrorMapper.isCredentialError(UInt32(code)))
        }
    }

    func testUnreachableHost() {
        for code in [RM_ERROR_CONNECT_TRANSPORT_FAILED, RM_ERROR_CONNECT_FAILED] {
            let message = SessionErrorMapper.connectFailureMessage(lastError: UInt32(code), errorInfo: 0, certificateRejected: false)
            XCTAssertTrue(message.hasPrefix("The host is unreachable"))
            XCTAssertFalse(SessionErrorMapper.isCredentialError(UInt32(code)))
        }
    }

    func testCertificateChangedTakesPrecedence() {
        XCTAssertEqual(SessionErrorMapper.connectFailureMessage(lastError: UInt32(RM_ERROR_TLS_CONNECT_FAILED), errorInfo: 0,
                                                                certificateRejected: true),
                       SessionErrorMapper.certificateChangedMessage)
    }

    func testDisconnectReasons() {
        XCTAssertNil(SessionErrorMapper.disconnectReason(errorInfo: 0))
        XCTAssertEqual(SessionErrorMapper.disconnectReason(errorInfo: UInt32(ERRINFO_DISCONNECTED_BY_OTHER_CONNECTION)),
                       "The session was taken over by another connection.")
        XCTAssertEqual(SessionErrorMapper.disconnectReason(errorInfo: UInt32(ERRINFO_LOGOFF_BY_USER)), "The session was logged off.")
    }

    func testConfigurationDescriptionHidesSecrets() {
        let configuration = SessionConfiguration(host: "secret-host.example", username: "alice", password: "hunter2",
                                                 width: 800, height: 600)
        for text in [configuration.description, configuration.debugDescription, "\(configuration)"] {
            XCTAssertFalse(text.contains("secret-host"))
            XCTAssertFalse(text.contains("alice"))
            XCTAssertFalse(text.contains("hunter2"))
        }
    }
}

final class CodecLabelTests: XCTestCase {
    func testLabels() {
        XCTAssertEqual(CodecLabel.label(forCodecID: Int(RDPGFX_CODECID_AVC444.rawValue)), "AVC444")
        XCTAssertEqual(CodecLabel.label(forCodecID: Int(RDPGFX_CODECID_AVC420.rawValue)), "AVC420")
        XCTAssertEqual(CodecLabel.label(forCodecID: Int(RDPGFX_CODECID_CAVIDEO.rawValue)), "RemoteFX")
        XCTAssertEqual(CodecLabel.label(forCodecID: Int(RDPGFX_CODECID_PLANAR.rawValue)), "Planar")
    }

    func testDominantCodec() {
        XCTAssertEqual(CodecLabel.dominantCodec(previous: [0, 0, 5], current: [1, 0, 9]), 2)
        XCTAssertNil(CodecLabel.dominantCodec(previous: [3, 3], current: [3, 3]))
        XCTAssertEqual(CodecLabel.dominantCodec(previous: [], current: [0, 2]), 1)
    }
}

final class ClipboardTextTests: XCTestCase {
    func testEncodeUsesCRLFAndTerminator() {
        XCTAssertEqual([UInt8](ClipboardText.encodeUnicodeText("a\nb")), [0x61, 0, 0x0D, 0, 0x0A, 0, 0x62, 0, 0, 0])
        XCTAssertEqual(ClipboardText.encodeUnicodeText("x\r\ny"), ClipboardText.encodeUnicodeText("x\ny"))
    }

    func testRoundTripVietnamese() {
        let text = "Tiếng Việt có dấu: ă â ê ô ơ ư đ\nDòng hai"
        XCTAssertEqual(ClipboardText.decodeUnicodeText(ClipboardText.encodeUnicodeText(text)), text)
    }

    func testDecodeStopsAtTerminator() {
        XCTAssertEqual(ClipboardText.decodeUnicodeText(Data([0x68, 0, 0x69, 0, 0, 0, 0x7A, 0])), "hi")
    }
}
