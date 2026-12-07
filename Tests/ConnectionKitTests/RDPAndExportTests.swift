import XCTest
@testable import ConnectionKit

final class RDPFileImporterTests: XCTestCase {
    private func connection(_ result: ImportResult) throws -> Connection {
        guard case .connection(let c)? = result.nodes.first else { throw XCTSkip("no connection") }
        return c
    }

    private let sample = """
    full address:s:10.0.0.8:3390
    username:s:CORP\\jdoe
    audiomode:i:2
    redirectclipboard:i:0
    dynamic resolution:i:1
    password 51:b:0102030405
    """

    func testUTF8() throws {
        let r = try RDPFileImporter.load(Data(sample.utf8), name: "Box")
        XCTAssertTrue(r.passwords.isEmpty)
        let c = try connection(r)
        XCTAssertEqual(c.name, "Box")
        XCTAssertEqual(c.host, "10.0.0.8")
        XCTAssertEqual(c.settings.port, 3390)
        XCTAssertEqual(c.settings.domain, "CORP")
        XCTAssertEqual(c.settings.username, "jdoe")
        XCTAssertEqual(c.settings.audio, false)
        XCTAssertEqual(c.settings.clipboard, false)
        XCTAssertEqual(c.settings.dynamicResolution, true)
    }

    func testUTF16WithBOM() throws {
        let text = "full address:s:10.0.0.9\r\nusername:s:Nguyễn@example.test\r\nserver port:i:4000\r\naudiomode:i:0\r\n"
        var le = Data([0xFF, 0xFE]); le.append(text.data(using: .utf16LittleEndian)!)
        var be = Data([0xFE, 0xFF]); be.append(text.data(using: .utf16BigEndian)!)
        for data in [le, be] {
            let c = try connection(RDPFileImporter.load(data, name: "U"))
            XCTAssertEqual(c.host, "10.0.0.9")
            XCTAssertEqual(c.settings.port, 4000)
            XCTAssertEqual(c.settings.username, "Nguyễn@example.test")
            XCTAssertNil(c.settings.domain)
            XCTAssertEqual(c.settings.audio, true)
        }
    }

    func testIPv6AddressAndMissingHost() throws {
        let c = try connection(RDPFileImporter.load(Data("full address:s:[fd00::1]:3391".utf8), name: "v6"))
        XCTAssertEqual(c.host, "fd00::1")
        XCTAssertEqual(c.settings.port, 3391)
        XCTAssertThrowsError(try RDPFileImporter.load(Data("username:s:x".utf8), name: "n")) {
            XCTAssertEqual($0 as? RDPFileError, .missingHost)
        }
    }
}

final class RemoteMacExporterTests: XCTestCase {
    private let rdp = Connection(name: "Win", host: "10.0.0.1", settings: .init(username: "u"), environmentTag: "PROD")
    private let mac = Connection(name: "Mac", kind: .screenSharing, host: "10.0.0.2")

    private lazy var nodes: [TreeNode] = [.folder(Folder(name: "F"), children: [.connection(rdp)]), .connection(mac)]

    func testPlaintextExportHasNoPasswords() throws {
        let data = try RemoteMacExporter.export(nodes, passwords: [rdp.id: "secret-pw"], passphrase: nil)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("secret-pw"))
        let r = try RemoteMacExporter.load(data, passphrase: nil)
        XCTAssertEqual(r.nodes, nodes)
        XCTAssertTrue(r.passwords.isEmpty)
    }

    func testEnvelopeFormat() throws {
        let data = try RemoteMacExporter.export(nodes, passwords: [rdp.id: "pw"], passphrase: "pass")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["format"] as? String, "remotemac-export")
        XCTAssertEqual(json["version"] as? Int, 1)
        XCTAssertEqual(json["cipher"] as? String, "AES-256-GCM")
        let kdf = try XCTUnwrap(json["kdf"] as? [String: Any])
        XCTAssertEqual(kdf["name"] as? String, "PBKDF2-SHA256")
        XCTAssertEqual(kdf["iterations"] as? Int, 600_000)
        XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(kdf["salt"] as? String))?.count, 16)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Win"), "tree is encrypted")
    }

    func testEncryptedRoundTripWithPasswords() throws {
        let data = try RemoteMacExporter.export(nodes, passwords: [rdp.id: "pw-1", mac.id: "must-not-leak"], passphrase: "pass phrase")
        let r = try RemoteMacExporter.load(data, passphrase: "pass phrase")
        XCTAssertEqual(r.nodes, nodes)
        XCTAssertEqual(r.passwords, [rdp.id: "pw-1"], "screenSharing entry never carries a password")
    }

    func testWrongAndMissingPassphrase() throws {
        let data = try RemoteMacExporter.export(nodes, passwords: [rdp.id: "pw"], passphrase: "right")
        XCTAssertThrowsError(try RemoteMacExporter.load(data, passphrase: "wrong")) {
            XCTAssertEqual($0 as? RemoteMacExportError, .wrongPassphrase)
        }
        XCTAssertThrowsError(try RemoteMacExporter.load(data, passphrase: nil)) {
            XCTAssertEqual($0 as? RemoteMacExportError, .passphraseRequired)
        }
    }

    func testRejectsForeignFiles() {
        XCTAssertThrowsError(try RemoteMacExporter.load(Data("{}".utf8), passphrase: nil)) {
            XCTAssertEqual($0 as? RemoteMacExportError, .notAnExportFile)
        }
    }
}

final class ScreenSharingURLTests: XCTestCase {
    func testBasic() {
        XCTAssertEqual(ScreenSharingURL.make(host: "mac.local", username: "admin").absoluteString, "vnc://admin@mac.local")
        XCTAssertEqual(ScreenSharingURL.make(host: "mac.local", username: nil).absoluteString, "vnc://mac.local")
        XCTAssertEqual(ScreenSharingURL.make(host: "mac.local", username: "").absoluteString, "vnc://mac.local")
    }

    func testUsernameEncoding() {
        XCTAssertEqual(ScreenSharingURL.make(host: "h", username: "a b").absoluteString, "vnc://a%20b@h")
        XCTAssertEqual(ScreenSharingURL.make(host: "h", username: "me@corp").absoluteString, "vnc://me%40corp@h")
        let vn = ScreenSharingURL.make(host: "h", username: "Nguyễn")
        XCTAssertEqual(vn.absoluteString, "vnc://Nguy%E1%BB%85n@h")
        XCTAssertEqual(vn.user(percentEncoded: false), "Nguyễn")
        XCTAssertNil(vn.password())
    }

    func testIPv6AndPort() {
        XCTAssertEqual(ScreenSharingURL.make(host: "fe80::1", username: "u").absoluteString, "vnc://u@[fe80::1]")
        XCTAssertEqual(ScreenSharingURL.make(host: "[fe80::1]:5901", username: "u").absoluteString, "vnc://u@[fe80::1]:5901")
        XCTAssertEqual(ScreenSharingURL.make(host: "10.0.0.2:5901", username: "u").absoluteString, "vnc://u@10.0.0.2:5901")
    }
}
