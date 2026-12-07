import Foundation

/// Display Control (dynamic resolution) state of one session.
///
/// FreeRDP announces the DISP channel, its Caps PDU and GFX desktop resets on its drdynvc
/// thread, while layout requests are sent from the session thread. Every field is behind one
/// lock; the PDU itself is sent by the caller outside the lock, on the session thread only, so
/// FreeRDP's own channel locks are never taken while this lock is held.
///
/// `Channel` is the DISP client interface (generic so the state machine is unit-testable).
final class DisplayControlState<Channel> {
    struct Layout: Equatable {
        var width: Int
        var height: Int
        var desktopScale: UInt32
    }

    private let lock = NSLock()
    private var channel: Channel?
    private var ready = false
    private var pending: Layout?
    private var last: Layout?

    /// Before a connect: the size the connection starts with, and a larger one to request once
    /// Display Control is up.
    func reset(current: Layout, pending: Layout?) {
        lock.lock()
        last = current
        self.pending = pending
        lock.unlock()
    }

    /// The DISP channel was created; it can send once the server's caps arrive.
    func channelConnected(_ channel: Channel) {
        lock.lock()
        self.channel = channel
        ready = false
        lock.unlock()
    }

    /// The DISP channel closed, or the connection is going away (reconnect or end).
    func channelClosed() {
        lock.lock()
        channel = nil
        ready = false
        lock.unlock()
    }

    /// The server's Display Control caps arrived. Returns TRUE when a layout is waiting to be
    /// sent; the caller then asks the session thread to flush it.
    func capsReceived() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        ready = channel != nil
        return ready && pending != nil
    }

    /// The layout still waiting for Display Control, if any.
    var pendingLayout: Layout? {
        lock.lock()
        defer { lock.unlock() }
        return pending
    }

    /// Session thread: the channel to send `layout` on, or nil when there is nothing to send
    /// now (the desktop already has that layout, or Display Control is not up yet, in which
    /// case the layout waits as the pending one). After sending, call `finishSend`.
    func beginSend(_ layout: Layout) -> Channel? {
        lock.lock()
        defer { lock.unlock() }
        guard layout != last else {
            pending = nil
            return nil
        }
        guard ready, let channel else {
            pending = layout
            return nil
        }
        // The newest layout supersedes any older pending one.
        pending = nil
        return channel
    }

    func finishSend(_ layout: Layout, succeeded: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if succeeded {
            last = layout
        } else if pending == nil {
            // Retried on the next caps or resize, unless a newer layout is already waiting.
            pending = layout
        }
    }

    /// The server changed the desktop size (GFX reset or a desktop resize PDU).
    func desktopResized(width: Int, height: Int) {
        lock.lock()
        defer { lock.unlock() }
        if let current = last {
            last = Layout(width: width, height: height, desktopScale: current.desktopScale)
        }
    }
}

/// What the server has been told about sending graphics (Suppress Output PDU). Session thread
/// only. Every new connection starts with updates on, so a hidden session must say so again
/// after each connect and reconnect, once the connection can send PDUs.
struct OutputSuppression {
    /// Whether the session is shown.
    private(set) var visible = true
    /// What the server currently believes; nil while there is no connection to tell.
    private var serverShowing: Bool?

    mutating func setVisible(_ visible: Bool) {
        self.visible = visible
    }

    /// A connection is up and can send PDUs.
    mutating func connectionEstablished() {
        serverShowing = true
    }

    /// The connection went away (before a reconnect or at the end).
    mutating func connectionLost() {
        serverShowing = nil
    }

    /// The Suppress Output state to send now (TRUE allows display updates), or nil when the
    /// server already agrees or cannot be told. Marks it as told.
    mutating func takeUpdate() -> Bool? {
        guard let showing = serverShowing, showing != visible else { return nil }
        serverShowing = visible
        return visible
    }
}
