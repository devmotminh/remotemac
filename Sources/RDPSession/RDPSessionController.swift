import CFreeRDP
import CoreGraphics
import Foundation
import InputEngine
import IOSurface

/// One RDP session: a FreeRDP client instance with its own thread running the event loop.
///
/// Call `connect()` once, then `disconnect()` when done: the session thread keeps the
/// controller alive until it has disconnected. Delegate callbacks arrive on the main queue.
public final class RDPSessionController {
    public let configuration: SessionConfiguration
    public weak var delegate: RDPSessionDelegate?
    /// The latest state, updated on the main queue just before the delegate hears about it.
    public private(set) var state: SessionState = .idle
    /// The certificate seen on the latest connection, once checked.
    public private(set) var certificate: CertificateInfo?
    public private(set) var certificateTrust: CertificateTrust?

    /// Input events refused because the session is view-only.
    public var droppedInputEvents: Int {
        inputLock.lock()
        defer { inputLock.unlock() }
        return droppedInputs
    }

    private let knownHosts: KnownHostsStore
    private let clipboard: ClipboardChannel?
    private let stats = StatsCollector()

    // Session thread control. `context` is created and freed on the session thread; other
    // threads only read it under `contextLock` (to abort a connect).
    private let contextLock = NSLock()
    private var context: UnsafeMutablePointer<rdpContext>?
    private var running = false
    private var stopRequested = false
    private let wakeEvent: HANDLE?
    private let commandLock = NSLock()
    private var commands: [() -> Void] = []

    // Input is sent from its own queue; `inputReady` is cleared before the transport goes
    // away, under `inputLock`, so no send can be in flight while it does.
    private let inputQueue = DispatchQueue(label: "RemoteMac.RDPSession.input", qos: .userInteractive)
    private let inputLock = NSLock()
    private var inputReady = false
    private var droppedInputs = 0

    // Framebuffer, written on the session thread, delivered on the main queue.
    private let frameLock = NSLock()
    private var frameBuffer: FrameBuffer?
    private var pendingDirty: CGRect?
    private var deliveryScheduled = false
    private var framesDelivered = 0
    private var visible = true
    /// Main queue only: the surface the delegate saw last.
    private var deliveredSurface: IOSurfaceRef?

    /// Display Control state, shared with FreeRDP's drdynvc thread (locked inside).
    private let display = DisplayControlState<UnsafeMutablePointer<DispClientContext>>()

    // Session thread only.
    private var output = OutputSuppression()
    private var certificateRejected = false
    private var lastStatsTime: TimeInterval = 0

    /// TRUE while `freerdp_reconnect` runs: a channel disconnecting then is not the end of the
    /// session. Under `contextLock`.
    private var reconnectInProgress = false

    // Main queue only.
    private var resizeWorkItem: DispatchWorkItem?
    static let resizeDebounce: TimeInterval = 0.2

    private typealias DisplayLayout = DisplayControlState<UnsafeMutablePointer<DispClientContext>>.Layout

    public convenience init(configuration: SessionConfiguration) {
        self.init(configuration: configuration, knownHosts: .shared)
    }

    public init(configuration: SessionConfiguration, knownHosts: KnownHostsStore) {
        self.configuration = configuration
        self.knownHosts = knownHosts
        clipboard = (configuration.clipboard && !configuration.viewOnly) ? ClipboardChannel() : nil
        wakeEvent = CreateEventA(nil, false, false, nil)
        FreeRDPLog.configure()
    }

    deinit {
        if let wakeEvent { _ = CloseHandle(wakeEvent) }
    }

    // MARK: Public API

    public func connect() {
        contextLock.lock()
        defer { contextLock.unlock() }
        guard !running, wakeEvent != nil else { return }
        running = true
        stopRequested = false
        let thread = Thread { [self] in run() }
        thread.name = "RemoteMac.RDPSession"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Ends the session with a normal RDP disconnect (the remote session stays logged on).
    /// A disconnect before or during the connect, or during a reconnect wait, cancels that
    /// attempt before any credentials are sent.
    public func disconnect() {
        contextLock.lock()
        stopRequested = true
        if let context {
            _ = freerdp_abort_connect_context(context)
        }
        contextLock.unlock()
        wake()
    }

    public func send(_ inputs: [RemoteInput]) {
        guard !inputs.isEmpty else { return }
        if configuration.viewOnly {
            countDropped(inputs.count)
            return
        }
        inputQueue.async { [self] in
            withInput { input in
                for item in inputs {
                    switch item {
                    case let .key(.scancode(code, extended), down):
                        let scancode = UInt32(code & 0xFF) | (extended ? UInt32(KBDEXT) : 0)
                        _ = freerdp_input_send_keyboard_event_ex(input, down, false, scancode)
                    case let .unicode(unit, down):
                        _ = freerdp_input_send_unicode_keyboard_event(input, down ? 0 : UInt16(KBD_FLAGS_RELEASE), unit)
                    }
                }
            }
        }
    }

    public func sendMouse(_ event: MouseEvent) {
        if configuration.viewOnly {
            countDropped(1)
            return
        }
        inputQueue.async { [self] in
            withInput { input in
                guard let settings = input.pointee.context?.pointee.settings else { return }
                let width = Int(freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth))
                let height = Int(freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight))
                for pdu in PointerEncoder.encode(event, desktopWidth: width, desktopHeight: height) {
                    if pdu.extended {
                        _ = freerdp_input_send_extended_mouse_event(input, pdu.flags, pdu.x, pdu.y)
                    } else {
                        _ = freerdp_input_send_mouse_event(input, pdu.flags, pdu.x, pdu.y)
                    }
                }
            }
        }
    }

    /// Aligns the remote Caps Lock and Num Lock with the Mac (call when the session gains focus).
    public func syncLockKeys(capsLock: Bool, numLock: Bool) {
        if configuration.viewOnly {
            countDropped(1)
            return
        }
        var flags: UInt32 = 0
        if capsLock { flags |= KBD_SYNC_CAPS_LOCK.rawValue }
        if numLock { flags |= KBD_SYNC_NUM_LOCK.rawValue }
        inputQueue.async { [self] in
            withInput { input in
                _ = freerdp_input_send_synchronize_event(input, flags)
            }
        }
    }

    /// Asks the server for a new desktop size through the Display Control channel, debounced.
    /// Ignored for view-only sessions and when dynamic resolution is off.
    public func resize(width: Int, height: Int, scaleFactor: Double) {
        guard configuration.dynamicResolution, !configuration.viewOnly else { return }
        let layoutSize = DisplayGeometry.layoutSize(width: width, height: height)
        let layout = DisplayLayout(width: layoutSize.width, height: layoutSize.height,
                                   desktopScale: DisplayGeometry.desktopScaleFactor(for: scaleFactor))
        let work = DispatchWorkItem { [weak self] in
            self?.enqueue { $0.requestLayout(layout) }
        }
        DispatchQueue.main.async { [self] in
            resizeWorkItem?.cancel()
            resizeWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.resizeDebounce, execute: work)
        }
    }

    /// Hidden sessions ask the server to stop sending graphics (Suppress Output PDU), mute
    /// audio and stop delivering frames. Showing re-enables updates for the whole desktop and
    /// requests a repaint.
    public func setVisible(_ visible: Bool) {
        enqueue { $0.applyVisibility(visible) }
    }

    /// Only the focused session syncs the clipboard.
    public func setClipboardActive(_ active: Bool) {
        clipboard?.setActive(active)
    }

    // MARK: Session thread

    private func run() {
        var finalState: SessionState = .disconnected(reason: nil)
        defer {
            contextLock.lock()
            running = false
            contextLock.unlock()
            clipboard?.shutdown()
            setState(finalState)
        }
        guard !isStopRequested else { return }

        var callbacks = Self.makeCallbacks()
        guard let ctx = rm_client_context_new(&callbacks, Unmanaged.passUnretained(self).toOpaque()) else {
            finalState = .failed("The remote desktop client could not be created.")
            return
        }
        contextLock.lock()
        context = ctx
        let cancelled = stopRequested
        contextLock.unlock()
        defer {
            contextLock.lock()
            context = nil
            contextLock.unlock()
            freerdp_client_context_free(ctx)
        }
        guard !cancelled else { return }
        guard applySettings(ctx.pointee.settings) else {
            finalState = .failed("The connection settings are invalid.")
            return
        }
        guard let instance = ctx.pointee.instance else {
            finalState = .failed("The remote desktop client could not be created.")
            return
        }

        setState(.connecting)
        // FreeRDP clears the abort event when it starts connecting, so a disconnect() that
        // arrives just before is caught by the PreConnect and certificate callbacks instead.
        let connected = freerdp_connect(instance)
        defer { _ = freerdp_disconnect(instance) }
        guard connected, !isStopRequested else {
            if isStopRequested {
                finalState = .disconnected(reason: nil)
            } else {
                finalState = .failed(SessionErrorMapper.connectFailureMessage(
                    lastError: freerdp_get_last_error(ctx), errorInfo: freerdp_error_info(instance),
                    certificateRejected: certificateRejected))
            }
            return
        }

        sessionDidConnect(ctx)
        while true {
            pump(ctx)
            connectionLost()
            if isStopRequested { break }

            let errorInfo = freerdp_error_info(instance)
            let lastError = freerdp_get_last_error(ctx)
            guard !configuration.viewOnly, ReconnectPolicy.isReconnectable(errorInfo: errorInfo, lastError: lastError) else {
                finalState = .disconnected(reason: SessionErrorMapper.disconnectReason(errorInfo: errorInfo))
                break
            }
            switch reconnect(instance) {
            case .connected:
                sessionDidConnect(ctx)
                continue
            case .stopped:
                break
            case let .failed(message):
                finalState = .failed(message)
            case .exhausted:
                finalState = .disconnected(reason: "The connection was lost and could not be restored.")
            }
            break
        }
    }

    private func sessionDidConnect(_ ctx: UnsafeMutablePointer<rdpContext>) {
        stats.reset(context: ctx)
        lastStatsTime = ProcessInfo.processInfo.systemUptime
        setInputReady(true)
        // Every connection starts with display updates on: a hidden session says so again now
        // that PDUs can be sent. (The clipboard channel re-announces on its own MonitorReady.)
        output.connectionEstablished()
        rm_client_set_audio_muted(ctx, !output.visible)
        flushOutputSuppression(ctx)
        setState(.connected)
    }

    /// The connection went away; input, Suppress Output and Display Control wait for the next
    /// one. Display Control is closed now, not when the reconnect starts: a resize during the
    /// reconnect wait must stay pending instead of being written to the dead channel, which
    /// queues the PDU, reports success and so marks the layout as already sent.
    private func connectionLost() {
        setInputReady(false)
        output.connectionLost()
        display.channelClosed()
    }

    /// Runs the event loop until the connection ends or a stop is requested.
    private func pump(_ ctx: UnsafeMutablePointer<rdpContext>) {
        var handles = [HANDLE?](repeating: nil, count: Int(MAXIMUM_WAIT_OBJECTS))
        while !isStopRequested {
            let count = handles.withUnsafeMutableBufferPointer { buffer in
                freerdp_get_event_handles(ctx, buffer.baseAddress, DWORD(buffer.count - 1))
            }
            guard count > 0 else { return }
            handles[Int(count)] = wakeEvent
            let status = WaitForMultipleObjects(count + 1, handles, false, 250)
            if status == WAIT_FAILED { return }
            drainCommands()
            if freerdp_shall_disconnect_context(ctx) { return }
            if !freerdp_check_event_handles(ctx) { return }
            emitStatsIfDue(ctx)
        }
    }

    private enum ReconnectOutcome {
        case connected, stopped, exhausted
        case failed(String)
    }

    private func reconnect(_ instance: UnsafeMutablePointer<freerdp>) -> ReconnectOutcome {
        for attempt in 1...ReconnectPolicy.maximumAttempts {
            setState(.reconnecting(attempt: attempt))
            if sleepUnlessStopped(ReconnectPolicy.delay(forAttempt: attempt)) { return .stopped }
            // Closed in connectionLost() already; closed again in case a failed attempt got as far
            // as announcing a DISP channel. Display Control waits for the new connection's one.
            display.channelClosed()
            setReconnectInProgress(true)
            let reconnected = freerdp_reconnect(instance)
            setReconnectInProgress(false)
            // A disconnect() during the attempt wins, even when the attempt got through.
            if isStopRequested { return .stopped }
            if reconnected { return .connected }
            let lastError = freerdp_get_last_error(instance.pointee.context)
            if SessionErrorMapper.isCredentialError(lastError) || certificateRejected {
                return .failed(SessionErrorMapper.connectFailureMessage(
                    lastError: lastError, errorInfo: freerdp_error_info(instance), certificateRejected: certificateRejected))
            }
        }
        return .exhausted
    }

    /// Waits `seconds` while still running commands; TRUE when a stop was requested.
    private func sleepUnlessStopped(_ seconds: TimeInterval) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !isStopRequested {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return false }
            _ = WaitForSingleObject(wakeEvent, DWORD(min(remaining, 1) * 1000))
            drainCommands()
        }
        return true
    }

    private func emitStatsIfDue(_ ctx: UnsafeMutablePointer<rdpContext>) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastStatsTime >= 1 else { return }
        lastStatsTime = now
        frameLock.lock()
        let delivered = framesDelivered
        framesDelivered = 0
        frameLock.unlock()
        let settings = ctx.pointee.settings
        let sample = stats.sample(context: ctx, framesDelivered: delivered,
                                  desktopWidth: Int(freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth)),
                                  desktopHeight: Int(freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight)),
                                  droppedInputEvents: droppedInputEvents)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            delegate?.session(self, didUpdateStats: sample)
        }
    }

    private func applySettings(_ settings: UnsafeMutablePointer<rdpSettings>?) -> Bool {
        let c = configuration
        let size = DisplayGeometry.initialSize(width: c.width, height: c.height)
        let desktopScale = DisplayGeometry.desktopScaleFactor(for: c.scaleFactor)
        let full = DisplayGeometry.layoutSize(width: c.width, height: c.height)
        var grow: DisplayLayout?
        if c.dynamicResolution && !c.viewOnly && (full.width != size.width || full.height != size.height) {
            // Larger than the connect-time limit: grow through Display Control once it is up.
            grow = DisplayLayout(width: full.width, height: full.height, desktopScale: desktopScale)
        }
        display.reset(current: DisplayLayout(width: size.width, height: size.height, desktopScale: desktopScale),
                      pending: grow)

        let interactive = !c.viewOnly
        let strings: [(FreeRDP_Settings_Keys_String, String?)] = [
            (FreeRDP_ServerHostname, c.host),
            (FreeRDP_Username, c.username),
            (FreeRDP_Password, c.password),
            (FreeRDP_Domain, c.domain),
        ]
        let numbers: [(FreeRDP_Settings_Keys_UInt32, UInt32)] = [
            (FreeRDP_ServerPort, UInt32(clamping: c.port)),
            (FreeRDP_DesktopWidth, UInt32(size.width)),
            (FreeRDP_DesktopHeight, UInt32(size.height)),
            (FreeRDP_DesktopScaleFactor, desktopScale),
            (FreeRDP_DeviceScaleFactor, DisplayGeometry.deviceScaleFactor(forDesktopScale: desktopScale)),
            (FreeRDP_ColorDepth, 32),
            (FreeRDP_KeyboardLayout, 0x0000_0409), // US: scancodes map 1:1, other text goes as Unicode
            // OpenSSL's default level refuses the SHA-1 handshake signature that older Windows
            // Server releases still use, so the TLS handshake fails before NLA. Windows App and
            // mstsc accept those servers; the host is pinned by the certificate check instead.
            (FreeRDP_TlsSecLevel, 0),
        ]
        let flags: [(FreeRDP_Settings_Keys_Bool, Bool)] = [
            (FreeRDP_NlaSecurity, true),
            (FreeRDP_TlsSecurity, true),
            (FreeRDP_RdpSecurity, false),
            (FreeRDP_ExternalCertificateManagement, true),
            (FreeRDP_SupportGraphicsPipeline, true),
            (FreeRDP_GfxH264, true),
            (FreeRDP_GfxAVC444, true),
            (FreeRDP_GfxAVC444v2, true),
            (FreeRDP_GfxProgressive, true),
            (FreeRDP_GfxProgressiveV2, true),
            (FreeRDP_RemoteFxCodec, true),
            (FreeRDP_GfxSuspendFrameAck, false),
            (FreeRDP_AllowFontSmoothing, true),
            (FreeRDP_AllowDesktopComposition, true),
            (FreeRDP_SuppressOutput, true),
            (FreeRDP_SupportDisplayControl, c.dynamicResolution && interactive),
            (FreeRDP_DynamicResolutionUpdate, c.dynamicResolution && interactive),
            (FreeRDP_RedirectClipboard, c.clipboard && interactive),
            (FreeRDP_AudioPlayback, c.audio && interactive),
            (FreeRDP_AudioCapture, false),
            (FreeRDP_RemoteConsoleAudio, false),
            (FreeRDP_RedirectDrives, false),
            (FreeRDP_RedirectHomeDrive, false),
            (FreeRDP_RedirectPrinters, false),
            (FreeRDP_RedirectSmartCards, false),
            (FreeRDP_RedirectSerialPorts, false),
            (FreeRDP_RedirectParallelPorts, false),
            (FreeRDP_SupportMultitransport, c.udp),
            (FreeRDP_SupportMultitransportUdp, c.udp),
            // Advertised so the server sends an auto-reconnect cookie.
            (FreeRDP_AutoReconnectionEnabled, interactive),
            (FreeRDP_NetworkAutoDetect, true),
            (FreeRDP_SupportHeartbeatPdu, true),
        ]
        for (key, value) in strings where !freerdp_settings_set_string(settings, key, value) { return false }
        for (key, value) in numbers where !freerdp_settings_set_uint32(settings, key, value) { return false }
        for (key, value) in flags where !freerdp_settings_set_bool(settings, key, value) { return false }
        return freerdp_settings_set_uint32(settings, FreeRDP_AutoReconnectMaxRetries, 0)
    }

    // MARK: Commands

    private func enqueue(_ command: @escaping (RDPSessionController) -> Void) {
        commandLock.lock()
        commands.append { [unowned self] in command(self) }
        commandLock.unlock()
        wake()
    }

    private func wake() {
        if let wakeEvent { _ = SetEvent(wakeEvent) }
    }

    private func drainCommands() {
        commandLock.lock()
        let pendingCommands = commands
        commands = []
        commandLock.unlock()
        pendingCommands.forEach { $0() }
    }

    private var isStopRequested: Bool {
        contextLock.lock()
        defer { contextLock.unlock() }
        return stopRequested
    }

    private func setReconnectInProgress(_ value: Bool) {
        contextLock.lock()
        reconnectInProgress = value
        contextLock.unlock()
    }

    private var isReconnectInProgress: Bool {
        contextLock.lock()
        defer { contextLock.unlock() }
        return reconnectInProgress
    }

    /// Session thread. The DISP interface stays valid until FreeRDP frees its channels, which
    /// also happens on this thread, so it can be used after `beginSend` released the lock.
    private func requestLayout(_ layout: DisplayLayout) {
        guard let disp = display.beginSend(layout) else { return }
        guard let send = disp.pointee.SendMonitorLayout else {
            display.finishSend(layout, succeeded: false)
            return
        }
        var monitor = DISPLAY_CONTROL_MONITOR_LAYOUT()
        monitor.Flags = UInt32(DISPLAY_CONTROL_MONITOR_PRIMARY)
        monitor.Width = UInt32(layout.width)
        monitor.Height = UInt32(layout.height)
        monitor.Orientation = UInt32(ORIENTATION_LANDSCAPE.rawValue)
        monitor.DesktopScaleFactor = layout.desktopScale
        monitor.DeviceScaleFactor = DisplayGeometry.deviceScaleFactor(forDesktopScale: layout.desktopScale)
        display.finishSend(layout, succeeded: send(disp, 1, &monitor) == CHANNEL_RC_OK)
    }

    /// Sends the layout that waited for Display Control (session thread).
    private func flushPendingLayout() {
        if let layout = display.pendingLayout { requestLayout(layout) }
    }

    private func applyVisibility(_ newValue: Bool) {
        output.setVisible(newValue)
        frameLock.lock()
        let changed = visible != newValue
        visible = newValue
        frameLock.unlock()
        guard changed else { return }

        contextLock.lock()
        let ctx = context
        contextLock.unlock()
        guard let ctx else { return }
        rm_client_set_audio_muted(ctx, !newValue)
        flushOutputSuppression(ctx)
    }

    /// Tells the server what the session's visibility needs, when the connection can send.
    private func flushOutputSuppression(_ ctx: UnsafeMutablePointer<rdpContext>) {
        guard isInputReady, let gdi = ctx.pointee.gdi, let allow = output.takeUpdate() else { return }
        _ = gdi_send_suppress_output(gdi, !allow)
        if allow {
            let settings = ctx.pointee.settings
            if freerdp_settings_get_bool(settings, FreeRDP_RefreshRect),
               let refresh = ctx.pointee.update?.pointee.RefreshRect {
                var area = RECTANGLE_16(left: 0, top: 0,
                                        right: UInt16(clamping: freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth)),
                                        bottom: UInt16(clamping: freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight)))
                _ = refresh(ctx, 1, &area)
            }
            scheduleFullFrame()
        }
    }

    // MARK: Input

    private func withInput(_ body: (UnsafeMutablePointer<rdpInput>) -> Void) {
        inputLock.lock()
        defer { inputLock.unlock() }
        guard inputReady, let input = context?.pointee.input else { return }
        body(input)
    }

    private func setInputReady(_ ready: Bool) {
        inputLock.lock()
        inputReady = ready
        inputLock.unlock()
    }

    private var isInputReady: Bool {
        inputLock.lock()
        defer { inputLock.unlock() }
        return inputReady
    }

    private func countDropped(_ count: Int) {
        inputLock.lock()
        droppedInputs += count
        inputLock.unlock()
    }

    // MARK: State and frames

    private func setState(_ newState: SessionState) {
        DispatchQueue.main.async { [self] in
            guard state != newState else { return }
            state = newState
            delegate?.session(self, didChangeState: newState)
        }
    }

    private func scheduleFullFrame() {
        frameLock.lock()
        if let buffer = frameBuffer {
            pendingDirty = CGRect(x: 0, y: 0, width: buffer.width, height: buffer.height)
        }
        frameLock.unlock()
        scheduleDelivery()
    }

    /// Hands the accumulated dirty area to the delegate once per main-queue turn.
    private func scheduleDelivery() {
        frameLock.lock()
        guard visible, !deliveryScheduled, pendingDirty != nil else {
            frameLock.unlock()
            return
        }
        deliveryScheduled = true
        frameLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            frameLock.lock()
            deliveryScheduled = false
            let dirty = pendingDirty
            pendingDirty = nil
            let buffer = frameBuffer
            let show = visible
            if show, dirty != nil, buffer != nil { framesDelivered += 1 }
            frameLock.unlock()
            guard show, var rect = dirty, let buffer else { return }
            if deliveredSurface !== buffer.surface {
                deliveredSurface = buffer.surface
                rect = CGRect(x: 0, y: 0, width: buffer.width, height: buffer.height)
            }
            delegate?.session(self, didUpdateFrame: buffer.surface, dirty: rect)
        }
    }

    // MARK: FreeRDP callbacks (session thread)

    private static func controller(_ owner: UnsafeMutableRawPointer?) -> RDPSessionController? {
        owner.map { Unmanaged<RDPSessionController>.fromOpaque($0).takeUnretainedValue() }
    }

    private static func makeCallbacks() -> RMCallbacks {
        var callbacks = RMCallbacks()
        callbacks.post_connect = { owner, instance in
            RDPSessionController.controller(owner)?.handlePostConnect(instance) ?? false
        }
        callbacks.post_disconnect = { owner in
            RDPSessionController.controller(owner)?.handlePostDisconnect()
        }
        callbacks.should_abort = { owner in
            RDPSessionController.controller(owner)?.isStopRequested ?? true
        }
        callbacks.verify_certificate = { owner, pem, length, host, port, _ in
            guard let pem, let host else { return 0 }
            return RDPSessionController.controller(owner)?.verifyCertificate(pem: Data(bytes: pem, count: length),
                                                        host: String(cString: host), port: Int(port)) ?? 0
        }
        callbacks.begin_paint = { owner in
            guard let self = RDPSessionController.controller(owner) else { return }
            self.frameLock.lock()
            let buffer = self.frameBuffer
            self.frameLock.unlock()
            buffer?.beginWriting()
        }
        callbacks.end_paint = { owner, dirty, x, y, width, height in
            RDPSessionController.controller(owner)?.handleEndPaint(dirty: dirty, rect: CGRect(x: Int(x), y: Int(y), width: Int(width), height: Int(height)))
        }
        callbacks.desktop_resize = { owner, context in
            RDPSessionController.controller(owner)?.handleDesktopResize(context) ?? false
        }
        callbacks.pointer_set = { owner, bgra, width, height, hotspotX, hotspotY in
            guard let bgra else { return }
            RDPSessionController.controller(owner)?.handlePointer(bgra: bgra, width: Int(width), height: Int(height),
                                             hotspot: CGPoint(x: Int(hotspotX), y: Int(hotspotY)))
        }
        callbacks.pointer_system = { owner, hidden in
            RDPSessionController.controller(owner)?.handleSystemPointer(hidden: hidden)
        }
        callbacks.channel_connected = { owner, name, iface in
            guard let name else { return }
            RDPSessionController.controller(owner)?.handleChannel(String(cString: name), iface: iface, connected: true)
        }
        callbacks.channel_disconnected = { owner, name, iface in
            guard let name else { return }
            RDPSessionController.controller(owner)?.handleChannel(String(cString: name), iface: iface, connected: false)
        }
        callbacks.channel_terminated = { owner, name, _ in
            guard let name else { return }
            RDPSessionController.controller(owner)?.handleChannelTerminated(String(cString: name))
        }
        return callbacks
    }

    private func handlePostConnect(_ instance: UnsafeMutablePointer<freerdp>?) -> Bool {
        guard let instance, let settings = instance.pointee.context?.pointee.settings else { return false }
        let width = Int(freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth))
        let height = Int(freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight))
        guard let buffer = FrameBuffer(width: width, height: height) else { return false }
        guard gdi_init_ex(instance, rm_pixel_format_bgra32(), UInt32(buffer.bytesPerRow),
                          buffer.baseAddress.assumingMemoryBound(to: BYTE.self), nil)
        else { return false }
        frameLock.lock()
        frameBuffer = buffer
        frameLock.unlock()
        return true
    }

    /// The final disconnect, before FreeRDP frees the channels.
    private func handlePostDisconnect() {
        frameLock.lock()
        frameBuffer?.finishWriting()
        frameLock.unlock()
        display.channelClosed()
        clipboard?.finishSession()
    }

    private func verifyCertificate(pem: Data, host: String, port: Int) -> Int32 {
        // The last point before credentials go out on a connect or reconnect: a disconnect()
        // that FreeRDP's abort-event reset swallowed still stops the logon here.
        if isStopRequested { return 0 }
        guard let info = CertificateInfo(pem: pem) else { return 0 }
        let trust: CertificateTrust
        switch configuration.certificatePolicy {
        case .acceptWithoutStoring:
            trust = .acceptedForSession
        case .trustOnFirstUse:
            trust = knownHosts.evaluate(info, host: host, port: port)
        }
        let accepted: Bool
        switch trust {
        case .trusted, .trustedOnFirstUse, .acceptedForSession:
            accepted = true
        case .rejectedChanged, .rejectedStoreUnavailable:
            accepted = false
        }
        certificateRejected = !accepted
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            certificate = info
            certificateTrust = trust
            delegate?.session(self, didVerifyCertificate: info, trust: trust)
        }
        return accepted ? 1 : 0
    }

    private func handleEndPaint(dirty: Bool, rect: CGRect) {
        frameLock.lock()
        frameBuffer?.endWriting()
        if dirty {
            pendingDirty = pendingDirty.map { $0.union(rect) } ?? rect
        }
        frameLock.unlock()
        if dirty { scheduleDelivery() }
    }

    private func handleDesktopResize(_ context: UnsafeMutablePointer<rdpContext>?) -> Bool {
        guard let context, let gdi = context.pointee.gdi else { return false }
        let settings = context.pointee.settings
        let width = Int(freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth))
        let height = Int(freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight))

        frameLock.lock()
        let current = frameBuffer
        frameLock.unlock()
        if let current, current.width == width, current.height == height { return true }

        guard let buffer = FrameBuffer(width: width, height: height) else { return false }
        // Ends a paint still open on the old buffer before GDI switches to the new one.
        guard gdi_resize_ex(gdi, UInt32(width), UInt32(height), UInt32(buffer.bytesPerRow), rm_pixel_format_bgra32(),
                            buffer.baseAddress.assumingMemoryBound(to: BYTE.self), nil)
        else { return false }
        frameLock.lock()
        current?.finishWriting()
        frameBuffer = buffer
        pendingDirty = CGRect(x: 0, y: 0, width: width, height: height)
        frameLock.unlock()
        display.desktopResized(width: width, height: height)
        scheduleDelivery()
        return true
    }

    private func handlePointer(bgra: UnsafePointer<BYTE>, width: Int, height: Int, hotspot: CGPoint) {
        let image = CursorImage.make(bgra: bgra, width: width, height: height)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            delegate?.session(self, didUpdateCursor: image, hotspot: hotspot)
        }
    }

    private func handleSystemPointer(hidden: Bool) {
        let image = hidden ? CursorImage.transparent : nil
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            delegate?.session(self, didUpdateCursor: image, hotspot: .zero)
        }
    }

    /// Runs on the session thread for static channels and on FreeRDP's drdynvc thread for
    /// dynamic ones (DISP): shared state goes through `display`, sends through `enqueue`.
    private func handleChannel(_ name: String, iface: UnsafeMutableRawPointer?, connected: Bool) {
        switch name {
        case DISP_DVC_CHANNEL_NAME:
            guard connected, let iface else {
                display.channelClosed()
                return
            }
            let context = iface.assumingMemoryBound(to: DispClientContext.self)
            context.pointee.custom = Unmanaged.passUnretained(self).toOpaque()
            context.pointee.DisplayControlCaps = { disp, _, _, _ in
                guard let owner = disp?.pointee.custom else { return UINT(CHANNEL_RC_OK) }
                let controller = Unmanaged<RDPSessionController>.fromOpaque(owner).takeUnretainedValue()
                if controller.display.capsReceived() {
                    controller.enqueue { $0.flushPendingLayout() }
                }
                return UINT(CHANNEL_RC_OK)
            }
            display.channelConnected(context)
        case CLIPRDR_SVC_CHANNEL_NAME:
            guard let iface else { return }
            let context = iface.assumingMemoryBound(to: CliprdrClientContext.self)
            if connected {
                clipboard?.attach(context)
            } else {
                clipboard?.detach(context, final: !isReconnectInProgress)
            }
        default:
            break
        }
    }

    /// A channel object was freed. FreeRDP raises this when it closes its static channels inside
    /// a reconnect through an RDS broker or a server redirection (session thread), and also
    /// for every dynamic channel it frees (drdynvc thread), such as the audio channel a server
    /// closes and reopens during logon. Only the channel that was freed is released: dropping
    /// the clipboard for an unrelated dynamic channel fails its MonitorReady, which FreeRDP
    /// treats as a fatal channel error that ends the connection.
    private func handleChannelTerminated(_ name: String) {
        switch name {
        case CLIPRDR_SVC_CHANNEL_NAME:
            clipboard?.channelsTerminated()
        case DISP_DVC_CHANNEL_NAME, DRDYNVC_SVC_CHANNEL_NAME:
            // The DISP plugin goes with its own DVC or with the drdynvc channel carrying it.
            display.channelClosed()
        default:
            break
        }
    }
}
