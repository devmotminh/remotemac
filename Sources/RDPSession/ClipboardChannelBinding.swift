import Foundation

/// Which cliprdr channel object the clipboard (and its FreeRDP file context) is bound to,
/// across connects, reconnects and FreeRDP channel reloads. Pure state: the owner holds its
/// lock around every call and then performs the returned `Release`. Generic over the channel
/// pointer so it is unit-testable without FreeRDP.
///
/// Lifecycle facts from FreeRDP 3.x it encodes:
/// - A normal reconnect keeps the static channel objects. The channel disconnects
///   (ChannelDisconnected), then the same object connects again. In between it stays bound
///   ("parked") so another session's process-wide file offer is not cancelled.
/// - A reconnect through an RDS broker and a server redirection close every static channel
///   instead. `freerdp_channels_close` frees the cliprdr context (CHANNEL_EVENT_TERMINATED),
///   then raises ChannelTerminated, and a new object connects later. A parked channel is gone
///   at that point: it must be released without being touched.
/// - On the final disconnect the channel disconnects while still alive, PostDisconnect runs,
///   and only then are the channels closed and freed.
struct ClipboardChannelBinding<Channel: Equatable> {
    /// What the owner must do with the file context after a transition.
    enum Release: Equatable {
        case none
        /// Uninitialise the file context against `Channel`, which is still alive.
        case uninit(Channel)
        /// Uninitialise the file context alone: the old channel object is freed (or of unknown
        /// state) and must not be dereferenced.
        case uninitFileContextOnly
        /// Keep the file context bound to the parked channel; only invalidate this session's
        /// own file offer, whose server clipboard went away with the connection.
        case invalidateOwnOffer
    }

    /// The channel that is connected now.
    private(set) var attached: Channel?
    /// A channel detached for a reconnect, still alive and still bound to the file context.
    private(set) var parked: Channel?

    /// A cliprdr channel connected.
    mutating func attach(_ channel: Channel) -> Release {
        let previous = parked
        attached = channel
        parked = nil
        // The same object again after a normal reconnect: nothing to release. A different one
        // means the old object was replaced without a termination being reported; its memory
        // may be freed, so only the file side is released.
        guard let previous, previous != channel else { return .none }
        return .uninitFileContextOnly
    }

    /// A cliprdr channel disconnected while still alive. `final` is false during a reconnect.
    mutating func detach(_ channel: Channel, final: Bool) -> Release {
        let isBound = attached == channel || parked == channel
        if attached == channel { attached = nil }
        // FreeRDP reports a disconnect for every loaded channel once its channel set is
        // connected, including one whose connect was never announced. The file context was
        // never bound to such a channel, so there is nothing to release or invalidate.
        guard isBound else { return .none }
        if final {
            if parked == channel { parked = nil }
            return .uninit(channel)
        }
        parked = channel
        return .invalidateOwnOffer
    }

    /// FreeRDP closed its static channels (ChannelTerminated). Every channel of the closed set
    /// is freed, or is freed later in the same close loop, so every reference is dropped
    /// without touching the objects.
    mutating func channelsTerminated() -> Release {
        let wasBound = attached != nil || parked != nil
        attached = nil
        parked = nil
        return wasBound ? .uninitFileContextOnly : .none
    }

    /// The session ends (PostDisconnect, before FreeRDP closes and frees the channels): a
    /// parked channel is still alive and is released properly.
    mutating func finish() -> Release {
        guard let channel = parked else { return .none }
        parked = nil
        return .uninit(channel)
    }
}

/// Replies still owed by the server for data requests that timed out. A late reply carries no
/// request ID, so the first reply that arrives while one is owed is dropped instead of being
/// taken for the answer to the next request. An owed reply expires after `lifetime`: a server
/// that never answers one request must not make every later reply look stale.
struct StaleReplyLedger {
    let lifetime: TimeInterval
    private var owedSince: [TimeInterval] = []

    init(lifetime: TimeInterval) {
        self.lifetime = lifetime
    }

    /// A request timed out at `now`; its reply may still arrive.
    mutating func owe(at now: TimeInterval) {
        owedSince.append(now)
    }

    /// A reply arrived at `now`: TRUE when it settles an owed (stale) reply and must be dropped.
    mutating func consumeReply(at now: TimeInterval) -> Bool {
        owedSince.removeAll { now - $0 >= lifetime }
        guard !owedSince.isEmpty else { return false }
        owedSince.removeFirst()
        return true
    }

    /// The channel went away: nothing is owed on the next one.
    mutating func reset() {
        owedSince.removeAll()
    }
}
