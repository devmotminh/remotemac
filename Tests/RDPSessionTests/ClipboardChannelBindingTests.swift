@testable import RDPSession
import XCTest

/// The cliprdr attach/detach state machine, driven through the event sequences FreeRDP 3.x
/// produces. Channel objects are plain integers standing in for `CliprdrClientContext*`; a
/// `.uninit(x)` is the only release that dereferences `x`, so it must only ever name a channel
/// that is still alive.
final class ClipboardChannelBindingTests: XCTestCase {
    private typealias Binding = ClipboardChannelBinding<Int>

    func testFirstConnectAndFinalDisconnectReleaseTheLiveChannel() {
        var binding = Binding()
        XCTAssertEqual(binding.attach(1), .none)
        XCTAssertEqual(binding.attached, 1)
        // Final disconnect: the channel is still alive when it disconnects.
        XCTAssertEqual(binding.detach(1, final: true), .uninit(1))
        XCTAssertNil(binding.attached)
        XCTAssertNil(binding.parked)
        // PostDisconnect: nothing left to release; the close that follows frees the channel.
        XCTAssertEqual(binding.finish(), .none)
    }

    func testNormalReconnectKeepsTheSameChannelBound() {
        var binding = Binding()
        _ = binding.attach(1)
        // freerdp_reconnect keeps the static channel objects: disconnect, then the same object
        // connects again. Another session's file offer must survive, so no uninit.
        XCTAssertEqual(binding.detach(1, final: false), .invalidateOwnOffer)
        XCTAssertNil(binding.attached)
        XCTAssertEqual(binding.parked, 1)
        XCTAssertEqual(binding.attach(1), .none)
        XCTAssertEqual(binding.attached, 1)
        XCTAssertNil(binding.parked)
    }

    func testReconnectThatNeverComesBackReleasesTheParkedChannelAtTheEnd() {
        var binding = Binding()
        _ = binding.attach(1)
        _ = binding.detach(1, final: false)
        // Every attempt failed; PostDisconnect runs before FreeRDP closes the channels, so the
        // parked channel is still alive.
        XCTAssertEqual(binding.finish(), .uninit(1))
        XCTAssertNil(binding.parked)
        XCTAssertEqual(binding.finish(), .none)
    }

    func testReconnectDisconnectOfAChannelThatNeverAttachedReleasesNothing() {
        var binding = Binding()
        // The channel set is connected but cliprdr's connect was never announced; the
        // reconnect's disconnect still reports it. The file context is unbound, so FreeRDP
        // would assert on a file-offer reset.
        XCTAssertEqual(binding.detach(1, final: false), .none)
        XCTAssertNil(binding.parked)
        XCTAssertEqual(binding.detach(1, final: true), .none)
        XCTAssertEqual(binding.finish(), .none)
    }

    func testRepeatedReconnectDisconnectOfTheParkedChannelStillInvalidates() {
        var binding = Binding()
        _ = binding.attach(1)
        XCTAssertEqual(binding.detach(1, final: false), .invalidateOwnOffer)
        // A failed attempt got its channel set connected again without cliprdr reconnecting.
        XCTAssertEqual(binding.detach(1, final: false), .invalidateOwnOffer)
        XCTAssertEqual(binding.parked, 1)
        XCTAssertEqual(binding.finish(), .uninit(1))
    }

    func testDisconnectOfAnUnknownChannelLeavesTheBoundOneAlone() {
        var binding = Binding()
        _ = binding.attach(1)
        XCTAssertEqual(binding.detach(2, final: true), .none)
        XCTAssertEqual(binding.attached, 1)
    }

    func testBrokerReconnectNeverTouchesTheFreedChannel() {
        var binding = Binding()
        _ = binding.attach(1)
        XCTAssertEqual(binding.detach(1, final: false), .invalidateOwnOffer)
        // rdp_client_reconnect_via_broker / rdp_client_redirect: freerdp_channels_close frees
        // channel 1, then ChannelTerminated arrives.
        XCTAssertEqual(binding.channelsTerminated(), .uninitFileContextOnly)
        XCTAssertNil(binding.parked)
        // utils_reload_channels created channel 2, which connects.
        XCTAssertEqual(binding.attach(2), .none)
        XCTAssertEqual(binding.attached, 2)
        XCTAssertEqual(binding.detach(2, final: true), .uninit(2))
    }

    func testBrokerReconnectThatFailsLeavesNothingToReleaseAtTheEnd() {
        var binding = Binding()
        _ = binding.attach(1)
        _ = binding.detach(1, final: false)
        XCTAssertEqual(binding.channelsTerminated(), .uninitFileContextOnly)
        // The redirected attempt failed: the final PostDisconnect must not name channel 1.
        XCTAssertEqual(binding.finish(), .none)
    }

    func testNewChannelAtTheSameAddressAfterTerminationIsTreatedAsNew() {
        var binding = Binding()
        _ = binding.attach(1)
        _ = binding.detach(1, final: false)
        _ = binding.channelsTerminated()
        // The allocator may hand the new channel the freed one's address.
        XCTAssertEqual(binding.attach(1), .none)
        XCTAssertEqual(binding.attached, 1)
        XCTAssertNil(binding.parked)
    }

    func testReplacementWithoutReportedTerminationOnlyReleasesTheFileSide() {
        var binding = Binding()
        _ = binding.attach(1)
        _ = binding.detach(1, final: false)
        // A different object connects while 1 is still parked: 1 may be freed, so it is never
        // named in the release.
        XCTAssertEqual(binding.attach(2), .uninitFileContextOnly)
        XCTAssertEqual(binding.attached, 2)
        XCTAssertNil(binding.parked)
        XCTAssertEqual(binding.finish(), .none)
    }

    func testRedirectionWhileConnectedReleasesTheLiveChannelThenTheNewOneAttaches() {
        var binding = Binding()
        _ = binding.attach(1)
        // A redirection PDU mid-session: the channels disconnect outside a reconnect (final),
        // then are closed and reloaded.
        XCTAssertEqual(binding.detach(1, final: true), .uninit(1))
        XCTAssertEqual(binding.channelsTerminated(), .none)
        XCTAssertEqual(binding.attach(2), .none)
        XCTAssertEqual(binding.attached, 2)
    }

    func testTerminationBeforeAnyChannelConnectedIsANoOp() {
        var binding = Binding()
        // A redirection during the first connect closes channels that never connected.
        XCTAssertEqual(binding.channelsTerminated(), .none)
        XCTAssertEqual(binding.finish(), .none)
        XCTAssertEqual(binding.attach(1), .none)
    }

    func testTerminationWhileStillAttachedDropsTheChannel() {
        var binding = Binding()
        _ = binding.attach(1)
        XCTAssertEqual(binding.channelsTerminated(), .uninitFileContextOnly)
        XCTAssertNil(binding.attached)
        XCTAssertEqual(binding.finish(), .none)
    }
}

final class StaleReplyLedgerTests: XCTestCase {
    func testALateReplyIsDroppedOnce() {
        var ledger = StaleReplyLedger(lifetime: 27)
        XCTAssertFalse(ledger.consumeReply(at: 0), "Nothing is owed: the reply is the answer")
        ledger.owe(at: 10)
        XCTAssertTrue(ledger.consumeReply(at: 12), "The late reply to the timed-out request is dropped")
        XCTAssertFalse(ledger.consumeReply(at: 13), "The next reply is an answer again")
    }

    func testAReplyThatNeverCameExpires() {
        var ledger = StaleReplyLedger(lifetime: 27)
        ledger.owe(at: 10)
        // The server never answered that request. Long after, replies are answers again
        // instead of every one being swallowed as stale.
        XCTAssertFalse(ledger.consumeReply(at: 37))
        XCTAssertFalse(ledger.consumeReply(at: 50))
    }

    func testSeveralOwedRepliesAreDroppedInOrderAndExpireIndividually() {
        var ledger = StaleReplyLedger(lifetime: 27)
        ledger.owe(at: 0)
        ledger.owe(at: 20)
        // The first owed reply has expired by 30; the second is still expected.
        XCTAssertTrue(ledger.consumeReply(at: 30))
        XCTAssertFalse(ledger.consumeReply(at: 31))
    }

    func testResetForgetsOwedReplies() {
        var ledger = StaleReplyLedger(lifetime: 27)
        ledger.owe(at: 0)
        ledger.reset()
        XCTAssertFalse(ledger.consumeReply(at: 1))
    }
}
