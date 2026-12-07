@testable import RDPSession
import XCTest

final class KnownHostsStoreTests: XCTestCase {
    /// A throwaway self-signed certificate (CN=remotemac-test.example), not used anywhere else.
    static let pem = """
    -----BEGIN CERTIFICATE-----
    MIIDAjCCAeqgAwIBAgIUNXAS5aOkferJr7NQdSgoYZ4dbEIwDQYJKoZIhvcNAQEL
    BQAwITEfMB0GA1UEAwwWcmVtb3RlbWFjLXRlc3QuZXhhbXBsZTAeFw0yNjEyMDYx
    OTAxNThaFw0zNjEyMDMxOTAxNThaMCExHzAdBgNVBAMMFnJlbW90ZW1hYy10ZXN0
    LmV4YW1wbGUwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQCh1nS94X9G
    7vZXmNyotYBKYGiQIoC3twXyx5SzseLwm3lgCUL7V1LLYzwI6BNFlv5u+jLKIKLk
    IoY1eMa1QcYb/0Pw3vXikmAQc7f+p67eDAutvEKAhIvk7zlF0D/+Ouvvbm7qhqKR
    OYjUOThhKeFlgNZPwkfZ0s74qF0Z1z2IwXECzZK1g7jcUIgTssWksF3ujbWXdVhd
    PNRDBMpd/UQWyaMb6V39yqDIU/GQcrvbro/eO3vwBHURSjmyaFg67iDOeQysDXTX
    rspWbHDmEI+mqQ5s4PbLxNp5Nesm3699M9m9Pu2kBhd2sNZmu0lJOrC7qtD6NVgc
    qw2twOQzHF/HAgMBAAGjMjAwMB0GA1UdDgQWBBQKMqwMkRL8fRyHm2CKa/M6lejl
    bDAPBgNVHRMBAf8EBTADAQH/MA0GCSqGSIb3DQEBCwUAA4IBAQAAD36Pg+u7p6Al
    GKxXSM+t9PBIqgY0K3bGb8ojx8P2MxBPvIcURfEnlJB/WSeGO/xWflTar8CSTT5Y
    0GCR7EsJWcS38zHkFLYNJlU/l1tru1Vz5RGZZ9Mc2+Mnnlu/O4FL0Eh+sWhPKFUY
    uchYKycqyxyMyN+i6QQaRu+zSsvkMzU9rVbh2PObDUmMRej/sJCpwnz0xcZ8IncK
    l/F8tTAHdeAM9c+yqJV+7gVXsZmd0Y93tAxqxQXTVvFYdh/zlKyMXjeleTkNOiNN
    YtG2wJe84eE6hW75XUdA1ooLkPAOcNGWJICUgQwqdgJwoYW2qdJYmoz2t4HXUU3V
    jAZV3tlT
    -----END CERTIFICATE-----
    """

    static let fingerprint =
        "C1:4D:5E:6A:0C:7A:09:F6:0E:CE:3A:B2:47:20:22:A2:86:EB:D3:A5:E6:EE:AF:3A:2F:8F:31:E1:BD:14:38:0F"

    private var directory: URL!
    private var store: KnownHostsStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("remotemac-known-hosts-\(UUID().uuidString)", isDirectory: true)
        store = KnownHostsStore(fileURL: directory.appendingPathComponent("known_hosts.json"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func certificate(_ fingerprint: String) -> CertificateInfo {
        CertificateInfo(fingerprint: fingerprint, subject: "test")
    }

    func testFingerprintAndSubjectFromPEM() throws {
        let info = try XCTUnwrap(CertificateInfo(pem: Data(Self.pem.utf8)))
        XCTAssertEqual(info.fingerprint, Self.fingerprint)
        XCTAssertEqual(info.subject, "remotemac-test.example")
    }

    func testInvalidPEMIsRejected() {
        XCTAssertNil(CertificateInfo(pem: Data("not a certificate".utf8)))
        XCTAssertNil(CertificateInfo(pem: Data("-----BEGIN CERTIFICATE-----\n@@@\n-----END CERTIFICATE-----".utf8)))
    }

    func testFirstUseThenTrusted() throws {
        let cert = certificate("AA:BB")
        XCTAssertEqual(store.evaluate(cert, host: "Host.Example", port: 3389), .trustedOnFirstUse)
        XCTAssertEqual(store.evaluate(cert, host: "host.example", port: 3389), .trusted)
        XCTAssertEqual(try store.entry(host: "host.example", port: 3389)?.fingerprint, "AA:BB")

        // A store reopened from disk remembers the host.
        let reopened = KnownHostsStore(fileURL: store.fileURL)
        XCTAssertEqual(reopened.evaluate(cert, host: "host.example", port: 3389), .trusted)
    }

    func testPortsAreSeparateHosts() {
        XCTAssertEqual(store.evaluate(certificate("AA"), host: "h", port: 3389), .trustedOnFirstUse)
        XCTAssertEqual(store.evaluate(certificate("BB"), host: "h", port: 3390), .trustedOnFirstUse)
    }

    func testChangedCertificateIsRejectedUntilTrusted() throws {
        XCTAssertEqual(store.evaluate(certificate("AA"), host: "h", port: 3389), .trustedOnFirstUse)
        XCTAssertEqual(store.evaluate(certificate("CC"), host: "h", port: 3389), .rejectedChanged(previousFingerprint: "AA"))
        // A rejection must not overwrite the remembered fingerprint.
        XCTAssertEqual(try store.entry(host: "h", port: 3389)?.fingerprint, "AA")

        try store.trust(certificate("CC"), host: "h", port: 3389)
        XCTAssertEqual(store.evaluate(certificate("CC"), host: "h", port: 3389), .trusted)
    }

    func testRemoveForgetsHost() throws {
        XCTAssertEqual(store.evaluate(certificate("AA"), host: "h", port: 3389), .trustedOnFirstUse)
        try store.remove(host: "h", port: 3389)
        XCTAssertNil(try store.entry(host: "h", port: 3389))
        XCTAssertEqual(store.evaluate(certificate("DD"), host: "h", port: 3389), .trustedOnFirstUse)
    }

    func testCorruptFileFailsClosed() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: store.fileURL)
        XCTAssertEqual(store.evaluate(certificate("AA"), host: "h", port: 3389), .rejectedStoreUnavailable)
        XCTAssertThrowsError(try store.entry(host: "h", port: 3389))
        // The corrupt file is left for the user to inspect, not replaced.
        XCTAssertEqual(try Data(contentsOf: store.fileURL), Data("{ not json".utf8))
    }

    func testFileIsPrivate() throws {
        _ = store.evaluate(certificate("AA"), host: "h", port: 3389)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
    }
}
