import AppKit
import CFreeRDP
@testable import RDPSession
import XCTest

final class DisplayControlStateTests: XCTestCase {
    private typealias State = DisplayControlState<Int>
    private let initial = State.Layout(width: 1024, height: 768, desktopScale: 100)
    private let l1 = State.Layout(width: 1920, height: 1080, desktopScale: 100)
    private let l2 = State.Layout(width: 2560, height: 1440, desktopScale: 200)

    func testLayoutWaitsForCapsAndTheNewestOneWins() {
        let state = State()
        state.reset(current: initial, pending: l1)
        state.channelConnected(7)
        // A resize while the channel is not ready replaces the older pending layout.
        XCTAssertNil(state.beginSend(l2))
        XCTAssertEqual(state.pendingLayout, l2)
        // The caps (drdynvc thread) only report that something is waiting; the session thread sends
        // the newest layout, never the one seen when the resize raced the caps.
        XCTAssertTrue(state.capsReceived())
        XCTAssertEqual(state.pendingLayout, l2)
        XCTAssertEqual(state.beginSend(l2), 7)
        state.finishSend(l2, succeeded: true)
        XCTAssertNil(state.pendingLayout)
        XCTAssertNil(state.beginSend(l2), "the desktop already has this layout")
    }

    func testSendingANewLayoutDropsAnOlderPendingOne() {
        let state = State()
        state.reset(current: initial, pending: l1)
        state.channelConnected(1)
        XCTAssertTrue(state.capsReceived())
        XCTAssertEqual(state.beginSend(l2), 1)
        state.finishSend(l2, succeeded: true)
        XCTAssertNil(state.pendingLayout, "l1 must not be sent after the newer l2")
    }

    func testFailedSendIsRetriedAndClosedChannelStopsSends() {
        let state = State()
        state.reset(current: initial, pending: nil)
        state.channelConnected(3)
        XCTAssertFalse(state.capsReceived())
        XCTAssertEqual(state.beginSend(l1), 3)
        state.finishSend(l1, succeeded: false)
        XCTAssertEqual(state.pendingLayout, l1)

        state.channelClosed()
        XCTAssertNil(state.beginSend(l1))
        XCTAssertFalse(state.capsReceived(), "caps without a channel do not make it ready")
        state.channelConnected(4)
        XCTAssertTrue(state.capsReceived())
        XCTAssertEqual(state.beginSend(l1), 4)
    }

    func testServerResizeUpdatesTheCurrentLayout() {
        let state = State()
        state.reset(current: initial, pending: nil)
        state.channelConnected(1)
        _ = state.capsReceived()
        state.desktopResized(width: 1920, height: 1080)
        XCTAssertNil(state.beginSend(l1), "the server already switched to l1")
    }

    func testConcurrentChannelThreadAndSessionThreadKeepTheNewestLayout() {
        let state = State()
        state.reset(current: initial, pending: nil)
        let layouts = (0..<500).map { State.Layout(width: 800 + 2 * $0, height: 600, desktopScale: 100) }
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            for index in 0..<500 {
                if index % 3 == 0 { state.channelClosed() }
                state.channelConnected(index)
                _ = state.capsReceived()
                state.desktopResized(width: 640, height: 480)
            }
        }
        DispatchQueue.global().async(group: group) {
            for layout in layouts {
                if state.beginSend(layout) != nil { state.finishSend(layout, succeeded: true) }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        // Whatever interleaving happened, the final layout was either sent or is still waiting.
        state.channelConnected(1)
        _ = state.capsReceived()
        let last = layouts[layouts.count - 1]
        if let pending = state.pendingLayout {
            XCTAssertEqual(pending, last)
        }
    }
}

final class OutputSuppressionTests: XCTestCase {
    func testHiddenSessionSuppressesAgainAfterEveryConnect() {
        var output = OutputSuppression()
        output.setVisible(false)              // tab hidden before the connect finished
        XCTAssertNil(output.takeUpdate(), "nothing can be sent without a connection")
        output.connectionEstablished()
        XCTAssertEqual(output.takeUpdate(), false)
        XCTAssertNil(output.takeUpdate(), "sent once")

        output.connectionLost()               // reconnect: the new connection starts with updates on
        XCTAssertNil(output.takeUpdate())
        output.connectionEstablished()
        XCTAssertEqual(output.takeUpdate(), false)
    }

    func testVisibleSessionSendsNothingAfterConnectAndShowsAgain() {
        var output = OutputSuppression()
        output.connectionEstablished()
        XCTAssertNil(output.takeUpdate())
        output.setVisible(false)
        XCTAssertEqual(output.takeUpdate(), false)
        output.setVisible(true)
        XCTAssertEqual(output.takeUpdate(), true)
        // Shown again during a reconnect: the new connection already sends updates.
        output.setVisible(false)
        output.connectionLost()
        output.setVisible(true)
        output.connectionEstablished()
        XCTAssertNil(output.takeUpdate())
    }
}

final class PasteboardBridgeTests: XCTestCase {
    private final class CountingProvider: NSObject, NSPasteboardItemDataProvider {
        var requests: [NSPasteboard.PasteboardType] = []
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            requests.append(type)
            if type == .string { item.setString("remote text", forType: type) }
        }
    }

    private var pasteboard: NSPasteboard!

    override func setUp() {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("RemoteMacTests-\(UUID().uuidString)"))
    }

    override func tearDown() {
        pasteboard.releaseGlobally()
    }

    func testSnapshotReadsTypesWithoutRunningLazyProviders() {
        // Another session's lazy offer: its provider downloads from that session's server.
        let provider = CountingProvider()
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setDataProvider(provider, forTypes: [.string, .png, .tiff]))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))

        let bridge = PasteboardBridge(pasteboard: pasteboard)
        var askedForFiles = false
        let snapshot = bridge.snapshot { askedForFiles = true; return nil }
        XCTAssertTrue(snapshot.hasText)
        XCTAssertTrue(snapshot.hasImage)
        XCTAssertNil(snapshot.uriList)
        XCTAssertFalse(askedForFiles, "no file URLs on the pasteboard")
        XCTAssertEqual(snapshot.changeCount, pasteboard.changeCount)
        XCTAssertEqual(provider.requests, [], "announcing must not fetch any data")

        // The data is read only when asked for, and only for the announced contents.
        XCTAssertEqual(bridge.text(changeCount: snapshot.changeCount), "remote text")
        XCTAssertEqual(provider.requests, [.string])
        pasteboard.clearContents()
        XCTAssertNil(bridge.text(changeCount: snapshot.changeCount))
        XCTAssertNil(bridge.imageData(changeCount: snapshot.changeCount))
    }

    func testFileCopyAnnouncesFilesButNotTheIcon() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("remotemac-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([url as NSURL]))
        pasteboard.addTypes([.tiff], owner: nil)

        let snapshot = PasteboardBridge(pasteboard: pasteboard).snapshot { "file:///x\r\n" }
        XCTAssertEqual(snapshot.uriList, "file:///x\r\n")
        XCTAssertFalse(snapshot.hasImage)
    }

    func testOwnerRegistryMatchesOnlyTheWrittenContentsAndLiveOwners() {
        final class Owner {}
        let registry = PasteboardOwnerRegistry<Owner>()
        var owner: Owner? = Owner()
        registry.record(owner: owner!, generation: 4, changeCount: 10)
        XCTAssertTrue(registry.owner(forChangeCount: 10)?.owner === owner)
        XCTAssertEqual(registry.owner(forChangeCount: 10)?.generation, 4)
        XCTAssertNil(registry.owner(forChangeCount: 11), "another application wrote the pasteboard since")
        owner = nil
        XCTAssertNil(registry.owner(forChangeCount: 10), "a closed session is not used")
    }
}

/// NLA (NTLM) needs MD4 and RC4 from OpenSSL's legacy provider. The app links OpenSSL statically, so the
/// provider must be built in: there is no module directory on a Mac without Homebrew.
final class BundledOpenSSLTests: XCTestCase {
    func testLegacyDigestsUsedByNTLMAreAvailable() {
        XCTAssertTrue(winpr_InitializeSSL(DWORD(WINPR_SSL_INIT_DEFAULT)))
        let input = Array("abc".utf8)
        var digest = [UInt8](repeating: 0, count: 16)
        XCTAssertTrue(winpr_Digest(WINPR_MD_MD4, input, input.count, &digest, digest.count))
        // RFC 1320 test vector.
        XCTAssertEqual(digest.map { String(format: "%02x", $0) }.joined(), "a448017aaf21d8525fc10ae87aa6729d")
    }
}
