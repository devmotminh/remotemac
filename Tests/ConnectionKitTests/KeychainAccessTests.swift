import XCTest
@testable import ConnectionKit

final class KeychainAccessTests: XCTestCase {
    private let service = "com.remotemac.connection.tests.\(UUID().uuidString)"
    private var store: KeychainCredentialStore!
    private var used: [UUID] = []

    override func setUp() {
        store = KeychainCredentialStore(service: service)
    }

    override func tearDown() {
        for id in used { try? store.setPassword(nil, for: id) }
        used.removeAll()
    }

    private func newID() -> UUID {
        let id = UUID()
        used.append(id)
        return id
    }

    func testDefaultService() {
        XCTAssertEqual(KeychainCredentialStore().service, "com.remotemac.connection")
    }

    func testSetGetUpdateDelete() throws {
        let id = newID()
        XCTAssertNil(try store.password(for: id))
        try store.setPassword("first", for: id)
        XCTAssertEqual(try store.password(for: id), "first")
        try store.setPassword("second ✓", for: id)
        XCTAssertEqual(try store.password(for: id), "second ✓")
        try store.setPassword(nil, for: id)
        XCTAssertNil(try store.password(for: id))
        XCTAssertNoThrow(try store.setPassword(nil, for: id), "deleting a missing item is not an error")
    }

    func testServicesAreIsolated() throws {
        let id = newID()
        let other = KeychainCredentialStore(service: service + ".other")
        try store.setPassword("a", for: id)
        XCTAssertNil(try other.password(for: id))
    }

    func testInMemoryStore() throws {
        let mem = InMemoryCredentialStore()
        let id = UUID()
        try mem.setPassword("x", for: id)
        XCTAssertEqual(try mem.password(for: id), "x")
        try mem.setPassword(nil, for: id)
        XCTAssertNil(try mem.password(for: id))
    }
}
