import XCTest
@testable import ConnectionKit

final class MRemoteNGImporterTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "xml", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    private func connections(_ nodes: [TreeNode]) -> [Connection] {
        nodes.flatMap { node -> [Connection] in
            switch node {
            case .connection(let c): return [c]
            case .folder(_, let children): return connections(children)
            }
        }
    }

    // MARK: known-answer vectors (produced independently with node's crypto module)

    func testKnownAnswerModernGCMWithDefaultKey() throws {
        let result = try MRemoteNGImporter.load(fixture("kat-modern"), masterPassword: nil)
        XCTAssertTrue(result.usedDefaultMasterPassword)
        XCTAssertTrue(result.warnings.isEmpty)
        guard case .folder(let folder, let children) = result.nodes[0] else { return XCTFail("expected folder") }
        XCTAssertEqual(folder.name, "Lab")
        XCTAssertEqual(folder.settings.username, "labuser")
        XCTAssertEqual(folder.settings.domain, "LAB")
        XCTAssertEqual(folder.settings.port, 3390)
        guard case .connection(let c) = children[0] else { return XCTFail("expected connection") }
        XCTAssertEqual(c.host, "10.0.0.5")
        XCTAssertEqual(c.notes, "synthetic host")
        XCTAssertEqual(c.settings, ConnectionSettings())
        XCTAssertEqual(result.passwords[c.id], "Sup3rSecret!")
    }

    func testLineBreaksInANameBecomeOneLine() throws {
        let b = MRemoteNGFixtureBuilder(mode: .gcm(iterations: 1000), master: "mR3m")
        let data = b.document(nodes: b.node(name: " Approved site.com&#xA;Mirror&#xD;&#xA;10.0.0.9 "))
        let result = try MRemoteNGImporter.load(data, masterPassword: nil)
        XCTAssertEqual(connections(result.nodes).first?.name, "Approved site.com Mirror 10.0.0.9")
    }

    func testKnownAnswerLegacyCBC() throws {
        let result = try MRemoteNGImporter.load(fixture("kat-legacy"), masterPassword: nil)
        let c = try XCTUnwrap(connections(result.nodes).first)
        XCTAssertEqual(c.settings.username, "legacyuser")
        XCTAssertNil(c.settings.domain)
        XCTAssertEqual(result.passwords[c.id], "LegacyPass1")
        XCTAssertTrue(result.usedDefaultMasterPassword)
    }

    // MARK: generated fixtures

    func testCustomMasterPassword() throws {
        let b = MRemoteNGFixtureBuilder(mode: .gcm(iterations: 2000), master: "correct horse")
        let id = UUID()
        let data = b.document(nodes: b.node(name: "A", id: id, password: "pw-1"))

        XCTAssertThrowsError(try MRemoteNGImporter.load(data, masterPassword: nil)) {
            XCTAssertEqual($0 as? MRemoteNGImportError, .masterPasswordRequired)
        }
        XCTAssertThrowsError(try MRemoteNGImporter.load(data, masterPassword: "nope")) {
            XCTAssertEqual($0 as? MRemoteNGImportError, .wrongMasterPassword)
        }
        let result = try MRemoteNGImporter.load(data, masterPassword: "correct horse")
        XCTAssertEqual(result.passwords[id], "pw-1")
        XCTAssertFalse(result.usedDefaultMasterPassword)
    }

    func testLegacyCustomMasterWrongPasswordThrows() throws {
        let b = MRemoteNGFixtureBuilder(mode: .legacy, master: "legacy-master")
        let data = b.document(nodes: b.node(name: "A", password: "pw"))
        XCTAssertThrowsError(try MRemoteNGImporter.load(data, masterPassword: nil)) {
            XCTAssertEqual($0 as? MRemoteNGImportError, .masterPasswordRequired)
        }
        XCTAssertNoThrow(try MRemoteNGImporter.load(data, masterPassword: "legacy-master"))
    }

    func testFullFileEncryption() throws {
        let b = MRemoteNGFixtureBuilder(mode: .gcm(iterations: 1000), master: "mR3m")
        let id = UUID()
        let nodes = b.node(name: "Folder", type: "Container", children: b.node(name: "Inner", id: id, host: "10.0.0.9", password: "x1"))
        let result = try MRemoteNGImporter.load(b.document(nodes: nodes, fullFileEncryption: true), masterPassword: nil)
        XCTAssertEqual(connections(result.nodes).map(\.host), ["10.0.0.9"])
        XCTAssertEqual(result.passwords[id], "x1")
    }

    func testFullFileEncryptionWrongMaster() {
        let b = MRemoteNGFixtureBuilder(mode: .gcm(iterations: 1000), master: "secret")
        let data = b.document(nodes: b.node(name: "A"), fullFileEncryption: true)
        XCTAssertThrowsError(try MRemoteNGImporter.load(data, masterPassword: "other")) {
            XCTAssertEqual($0 as? MRemoteNGImportError, .wrongMasterPassword)
        }
    }

    func testNestedFoldersAndInheritance() throws {
        let b = MRemoteNGFixtureBuilder(mode: .gcm(iterations: 1000), master: "mR3m")
        let folderID = UUID(), childID = UUID(), inheritedPwdID = UUID(), explicitID = UUID()
        let inner = b.node(name: "Sub", type: "Container", user: "svc", domain: "CORP", port: 3390, password: "folder-pw",
                           children:
                            b.node(name: "Inherits", id: inheritedPwdID, host: "10.0.0.2", inheritUser: true, inheritDomain: true,
                                   inheritPort: true, inheritPassword: true)
                            + b.node(name: "Explicit", id: explicitID, host: "10.0.0.3", user: "admin", domain: "X", port: 4000,
                                     password: "own"))
        let outer = b.node(name: "Top", type: "Container", id: folderID, children: inner + b.node(name: "Root child", id: childID))
        let result = try MRemoteNGImporter.load(b.document(nodes: outer), masterPassword: nil)

        guard case .folder(let top, let topChildren) = result.nodes[0], case .folder(let sub, let subChildren) = topChildren[0] else {
            return XCTFail("expected nested folders")
        }
        XCTAssertEqual(top.id, folderID)
        XCTAssertEqual(sub.settings.username, "svc")
        XCTAssertEqual(sub.settings.port, 3390)
        guard case .connection(let inherits) = subChildren[0], case .connection(let explicit) = subChildren[1] else {
            return XCTFail("expected connections")
        }
        XCTAssertEqual(inherits.settings, ConnectionSettings())
        XCTAssertEqual(explicit.settings.username, "admin")
        XCTAssertEqual(explicit.settings.port, 4000)
        XCTAssertEqual(result.passwords[inheritedPwdID], "folder-pw")
        XCTAssertEqual(result.passwords[explicitID], "own")

        // Resolving through the folders reproduces the inherited values.
        let resolved = ResolvedConnection(connection: inherits, folders: [top, sub])
        XCTAssertEqual(resolved.username, "svc")
        XCTAssertEqual(resolved.domain, "CORP")
        XCTAssertEqual(resolved.port, 3390)
    }

    func testProtocolMapping() throws {
        let b = MRemoteNGFixtureBuilder(mode: .gcm(iterations: 1000), master: "mR3m")
        let vncID = UUID()
        let nodes = b.node(name: "rdp", host: "10.0.0.1") + b.node(name: "vnc", id: vncID, host: "10.0.0.2", password: "vnc-pw", proto: "VNC")
            + b.node(name: "shell", host: "10.0.0.3", proto: "SSH2")
        let result = try MRemoteNGImporter.load(b.document(nodes: nodes), masterPassword: nil)
        XCTAssertEqual(connections(result.nodes).map(\.kind), [.rdp, .screenSharing])
        XCTAssertEqual(result.warnings.count, 1)
        XCTAssertNil(result.passwords[vncID], "screenSharing entries never carry a password")
    }

    func testUnsupportedEngineAndMode() {
        let b = MRemoteNGFixtureBuilder(mode: .gcm(iterations: 1000), master: "mR3m")
        let twofish = b.document(nodes: b.node(name: "A"), extraRootAttributes: "EncryptionEngine=\"Twofish\" BlockCipherMode=\"GCM\"")
        XCTAssertThrowsError(try MRemoteNGImporter.load(twofish, masterPassword: nil)) {
            XCTAssertEqual($0 as? MRemoteNGImportError, .unsupportedEngine("Twofish"))
        }
        let eax = b.document(nodes: b.node(name: "A"), extraRootAttributes: "EncryptionEngine=\"AES\" BlockCipherMode=\"EAX\"")
        XCTAssertThrowsError(try MRemoteNGImporter.load(eax, masterPassword: nil)) {
            XCTAssertEqual($0 as? MRemoteNGImportError, .unsupportedCipherMode("EAX"))
        }
    }

    func testInvalidXML() {
        XCTAssertThrowsError(try MRemoteNGImporter.load(Data("not xml".utf8), masterPassword: nil))
    }

    // MARK: opt-in real file (counts only; nothing from the file is printed or asserted besides numbers)

    func testRealFileCountsOnlyWhenPresent() throws {
        guard let path = ProcessInfo.processInfo.environment["REMOTEMAC_MRNG_FIXTURE"],
              FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("set REMOTEMAC_MRNG_FIXTURE to a local mRemoteNG file to run this check")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let result = try MRemoteNGImporter.load(data, masterPassword: nil)

        func count(_ nodes: [TreeNode]) -> (nodes: Int, connections: Int) {
            nodes.reduce((0, 0)) { acc, node in
                switch node {
                case .connection: return (acc.0 + 1, acc.1 + 1)
                case .folder(_, let children):
                    let inner = count(children)
                    return (acc.0 + 1 + inner.nodes, acc.1 + inner.connections)
                }
            }
        }
        let totals = count(result.nodes)
        XCTAssertEqual(totals.nodes, 40)
        XCTAssertEqual(result.passwords.count, totals.connections, "every connection has a decrypted password")
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertTrue(result.usedDefaultMasterPassword)
        // Counts only, by design.
        print("real-file counts: nodes=\(totals.nodes) connections=\(totals.connections) passwords=\(result.passwords.count) warnings=\(result.warnings.count)")
    }
}
