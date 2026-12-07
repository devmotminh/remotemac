import XCTest
@testable import ConnectionKit

final class ConnectionStoreTests: XCTestCase {
    private var dir: URL!
    private var creds: InMemoryCredentialStore!
    private var store: ConnectionStore!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ck-\(UUID().uuidString)")
        creds = InMemoryCredentialStore()
        store = ConnectionStore(fileURL: dir.appendingPathComponent("tree.json"), credentials: creds)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func conn(_ name: String, host: String = "10.0.0.1", settings: ConnectionSettings = .init()) -> Connection {
        Connection(name: name, host: host, settings: settings)
    }

    func testResolveDefaults() throws {
        let c = conn("a")
        try store.add(.connection(c))
        let r = try XCTUnwrap(store.resolve(c.id))
        XCTAssertEqual(r.port, 3389)
        XCTAssertEqual(r.inputMode, "auto")
        XCTAssertTrue(r.clipboard && r.audio && r.dynamicResolution)
        XCTAssertFalse(r.udp)
        XCTAssertEqual(r.username, "")
        XCTAssertNil(r.domain)
        XCTAssertTrue(r.inheritedFields.isEmpty)
    }

    func testClosestFolderWinsAndInheritedFields() throws {
        let outer = Folder(name: "Outer", settings: .init(username: "outer", domain: "D", port: 1111, clipboard: false, udp: true))
        let inner = Folder(name: "Inner", settings: .init(username: "inner", port: 2222))
        let c = conn("c", settings: .init(port: 3333))
        try store.add(.folder(outer, children: [.folder(inner, children: [.connection(c)])]))
        let r = try XCTUnwrap(store.resolve(c.id))
        XCTAssertEqual(r.username, "inner")
        XCTAssertEqual(r.domain, "D")
        XCTAssertEqual(r.port, 3333)
        XCTAssertFalse(r.clipboard)
        XCTAssertTrue(r.udp)
        XCTAssertEqual(r.inheritedFields, ["username", "domain", "clipboard", "udp"])
    }

    func testAddUpdateMoveReorderDelete() throws {
        let f1 = Folder(name: "F1"), f2 = Folder(name: "F2")
        let a = conn("a"), b = conn("b"), c = conn("c")
        try store.add(.folder(f1, children: []))
        try store.add(.folder(f2, children: []))
        try store.add(.connection(a), to: f1.id)
        try store.add(.connection(b), to: f1.id)
        try store.add(.connection(c), to: f1.id, at: 0)
        XCTAssertEqual(store.allConnections.map(\.connection.name), ["c", "a", "b"])

        try store.move(c.id, to: f1.id, at: 2)      // reorder within the folder
        XCTAssertEqual(store.allConnections.map(\.connection.name), ["a", "b", "c"])
        try store.move(a.id, to: f2.id)             // between folders
        XCTAssertEqual(store.allConnections.map(\.pathString), ["F1", "F1", "F2"])
        try store.move(b.id, to: nil, at: 0)        // to top level
        XCTAssertEqual(store.root.first?.id, b.id)

        var updated = try XCTUnwrap(store.connection(c.id))
        updated.name = "c2"
        updated.environmentTag = "PROD"
        try store.update(updated)
        XCTAssertEqual(store.connection(c.id)?.environmentTag, "PROD")

        var folder = try XCTUnwrap(store.folder(f1.id))
        folder.name = "F1b"
        try store.update(folder)
        XCTAssertEqual(store.connection(c.id).map { _ in store.allConnections.first { $0.connection.id == c.id }?.pathString }, "F1b")

        try store.delete(f2.id)
        XCTAssertNil(store.connection(a.id))
    }

    func testMoveFolderIntoItsDescendantFails() throws {
        let inner = Folder(name: "inner")
        let outer = Folder(name: "outer")
        try store.add(.folder(outer, children: [.folder(inner, children: [])]))
        XCTAssertThrowsError(try store.move(outer.id, to: inner.id)) {
            XCTAssertEqual($0 as? ConnectionStoreError, .cannotMoveIntoDescendant)
        }
        XCTAssertThrowsError(try store.move(outer.id, to: outer.id))
        XCTAssertEqual(store.root.count, 1)
    }

    func testErrors() throws {
        let c = conn("c")
        try store.add(.connection(c))
        XCTAssertThrowsError(try store.add(.connection(c))) { XCTAssertEqual($0 as? ConnectionStoreError, .duplicateID(c.id)) }
        let missing = UUID()
        XCTAssertThrowsError(try store.add(.connection(conn("x")), to: missing))
        XCTAssertThrowsError(try store.delete(missing))
        XCTAssertNil(store.resolve(missing))
    }

    func testDeleteRemovesPasswordsOfWholeSubtree() throws {
        let a = conn("a"), b = conn("b"), keep = conn("keep")
        try store.add(.folder(Folder(name: "F"), children: [.connection(a), .connection(b)]))
        try store.add(.connection(keep))
        for id in [a.id, b.id, keep.id] { try creds.setPassword("pw", for: id) }
        let folderID = store.root[0].id
        try store.delete(folderID)
        XCTAssertNil(try creds.password(for: a.id))
        XCTAssertNil(try creds.password(for: b.id))
        XCTAssertEqual(try creds.password(for: keep.id), "pw")
    }

    func testPersistenceRoundTrip() throws {
        let c = Connection(name: "Máy chủ", kind: .screenSharing, host: "mac.local", settings: .init(username: "u", udp: true),
                           environmentTag: "TEST", notes: "n")
        let f = Folder(name: "F", settings: .init(port: 4000), isExpanded: false)
        try store.add(.folder(f, children: [.connection(c)]))
        try store.save()

        let reloaded = ConnectionStore(fileURL: store.fileURL, credentials: creds)
        try reloaded.load()
        XCTAssertEqual(reloaded.root, store.root)
        XCTAssertEqual(reloaded.folder(f.id)?.isExpanded, false)
    }

    func testLoadMissingFileIsEmptyAndCorruptFileThrows() throws {
        try store.load()
        XCTAssertTrue(store.root.isEmpty)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{bad".utf8).write(to: store.fileURL)
        XCTAssertThrowsError(try store.load())
    }

    func testChangeNotification() throws {
        let exp = expectation(description: "didChange")
        exp.assertForOverFulfill = false
        let token = NotificationCenter.default.addObserver(forName: ConnectionStore.didChange, object: store, queue: nil) { _ in exp.fulfill() }
        defer { NotificationCenter.default.removeObserver(token) }
        try store.add(.connection(conn("a")))
        wait(for: [exp], timeout: 1)
    }

    func testSearchIsCaseAndDiacriticInsensitive() throws {
        try store.add(.folder(Folder(name: "Sản xuất"), children: [
            .connection(conn("Máy chủ Đà Nẵng", host: "10.0.0.7")),
            .connection(conn("Other", host: "db.example.test")),
        ]))
        XCTAssertEqual(store.search("may chu da nang").map(\.connection.name), ["Máy chủ Đà Nẵng"])
        XCTAssertEqual(store.search("DB.EXAMPLE").map(\.connection.name), ["Other"])
        XCTAssertEqual(store.search("san xuat").count, 2)
        XCTAssertEqual(store.search("san xuat 10.0.0.7").count, 1)
        XCTAssertEqual(store.search("").count, 2)
        XCTAssertTrue(store.search("zzz").isEmpty)
    }
}
