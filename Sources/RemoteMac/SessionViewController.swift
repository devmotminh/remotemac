import AppKit
import ConnectionKit
import InputEngine
import RDPSession

/// What the tab bar, status bar and window title show about one session.
struct SessionInfo: Equatable {
    var connectionID: UUID
    var name: String
    var host: String
    var port: Int
    var folderPath: [String]
    var environmentTag: String?
    var inputMode: KeyboardInputMode
    var dynamicResolution: Bool

    var subtitle: String {
        let path = TreeQueries.displayPath(folderPath)
        return path.isEmpty ? host : "\(path) · \(host)"
    }
}

/// Credentials and options captured when a tab is opened; kept in memory for Retry.
struct SessionLaunch {
    var resolved: ResolvedConnection
    var username: String
    var password: String
    /// Watch only: no input, clipboard or audio.
    var viewOnly = false
    /// Fail instead of connecting when there is no password (the e2e harness, which has no prompt):
    /// an empty-password logon is a failed logon that counts towards the account lockout.
    var requiresPassword = false

    static let missingPasswordMessage = "No password was supplied for this connection, so RemoteMac did not try to log on."
}

/// One tab: owns the backend, the key translator and the session view with its state overlay.
final class SessionViewController: NSViewController, SessionBackendDelegate, SessionViewDelegate {
    private(set) var info: SessionInfo
    private var launch: SessionLaunch
    private var backend: SessionBackend?
    private var translator: KeyTranslator
    private(set) var state: SessionState = .idle
    private(set) var stats: SessionStats?

    private let sessionView = SessionView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    private let overlay = SessionOverlayView()
    private var isActive = false
    private var windowVisible = true
    private var started = false
    /// A Display Control resize that arrived while the tab was hidden; sent when it is shown again.
    private var deferredResize: (width: Int, height: Int, scale: Double)?
    private let makeBackend: @MainActor (SessionConfiguration) -> SessionBackend

    /// State or stats changed (tab badge, status bar, sidebar dot).
    var onChange: ((SessionViewController) -> Void)?
    var onLocalAction: ((LocalAction) -> Void)?
    var onEditConnection: ((UUID) -> Void)?
    var onCloseRequested: ((UUID) -> Void)?
    /// The server certificate was checked: a new host was remembered, or a changed certificate was refused.
    var onCertificate: ((SessionViewController, CertificateInfo, CertificateTrust) -> Void)?
    /// Each stats tick of the session (status bar updates go through `onChange`).
    var onStats: ((SessionViewController, SessionStats) -> Void)?
    /// A frame of this tab reached the display, with its host time in seconds. Setting it enables timing.
    var onFramePresented: ((SessionViewController, CFTimeInterval) -> Void)? {
        didSet {
            sessionView.onPresented = onFramePresented.map { handler in
                { [weak self] time in if let self { handler(self, time) } }
            }
        }
    }

    init(info: SessionInfo, launch: SessionLaunch,
         makeBackend: @escaping @MainActor (SessionConfiguration) -> SessionBackend) {
        self.info = info
        self.launch = launch
        self.makeBackend = makeBackend
        self.translator = KeyTranslator(mode: info.inputMode)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        sessionView.translatesAutoresizingMaskIntoConstraints = false
        sessionView.delegate = self
        sessionView.translator = translator
        sessionView.viewOnly = launch.viewOnly
        container.addSubview(sessionView)
        container.addSubview(overlay)
        NSLayoutConstraint.activate([
            sessionView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            sessionView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            sessionView.topAnchor.constraint(equalTo: container.topAnchor),
            sessionView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: container.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        view = container
        updateOverlay()
    }

    // MARK: Lifecycle

    /// Opens the session at the view's current pixel size. Call once the view is in the window and laid out.
    func startIfNeeded() {
        guard !started else { return }
        started = true
        connectNewBackend()
    }

    /// Drops the current backend and connects a fresh one (Retry / Reconnect).
    func retry() {
        backend?.delegate = nil
        backend?.disconnect()
        if let backend { DrainingBackends.add(backend) }
        backend = nil
        translator = KeyTranslator(mode: info.inputMode)
        sessionView.translator = translator
        sessionView.clearFrame()
        connectNewBackend()
    }

    func disconnect() {
        sessionView.acceptsInput = false
        sessionView.acceptsPointer = false
        backend?.disconnect()
        if let backend { DrainingBackends.add(backend) }
    }

    /// TRUE when no session thread is running for this tab: it never started, or it reached its final
    /// state (every session ends in `disconnected` or `failed`).
    var hasFinished: Bool {
        guard started, backend != nil else { return true }
        switch state {
        case .disconnected, .failed: return true
        case .idle, .connecting, .connected, .reconnecting: return false
        }
    }

    /// Updates labels after the connection was edited. Live settings apply on the next connect.
    func update(info newInfo: SessionInfo, resolved: ResolvedConnection?) {
        let modeChanged = newInfo.inputMode != info.inputMode
        info = newInfo
        if let resolved { launch.resolved = resolved }
        if modeChanged && state != .connected {
            translator = KeyTranslator(mode: info.inputMode)
            sessionView.translator = translator
        }
        updateOverlay()
        onChange?(self)
    }

    private func connectNewBackend() {
        if launch.requiresPassword && launch.password.isEmpty {
            state = .failed(SessionLaunch.missingPasswordMessage)
            updateOverlay()
            onChange?(self)
            return
        }
        view.layoutSubtreeIfNeeded()
        let size = sessionView.desktopPixelSize
        let scale = Double(view.window?.backingScaleFactor ?? 2)
        let r = launch.resolved
        let configuration = SessionConfiguration(
            host: r.connection.host, port: r.port, username: launch.username, domain: r.domain,
            password: launch.password, width: size.width, height: size.height, scaleFactor: scale,
            clipboard: r.clipboard && !launch.viewOnly, audio: r.audio && !launch.viewOnly,
            dynamicResolution: r.dynamicResolution, udp: r.udp,
            inputMode: info.inputMode, viewOnly: launch.viewOnly, certificatePolicy: .trustOnFirstUse)
        sessionView.noteConnectedSize(width: size.width, height: size.height)
        let backend = makeBackend(configuration)
        backend.delegate = self
        self.backend = backend
        applyVisibility()
        backend.connect()
    }

    // MARK: Visibility

    /// The focused tab is visible and owns the clipboard; every other tab is hidden and does neither.
    func setActive(_ active: Bool, windowVisible: Bool) {
        let wasActive = isActive
        isActive = active
        self.windowVisible = windowVisible
        if wasActive && !active { sessionView.releaseKeys() }
        applyVisibility()
        if active && !wasActive, let resize = deferredResize, info.dynamicResolution, state == .connected {
            deferredResize = nil
            backend?.resize(width: resize.width, height: resize.height, scaleFactor: resize.scale)
        }
    }

    func focusSessionView() {
        view.window?.makeFirstResponder(sessionView)
    }

    private func applyVisibility() {
        let visible = isActive && windowVisible
        sessionView.setPresenting(visible)
        backend?.setVisible(visible)
        backend?.setClipboardActive(isActive)
    }

    // MARK: SessionBackendDelegate

    func backend(_ backend: SessionBackend, didChangeState state: SessionState) {
        guard backend === self.backend else { return }
        self.state = state
        // A view-only session leaves the keyboard to the Mac, so app shortcuts keep working over it.
        sessionView.acceptsInput = state == .connected && !launch.viewOnly
        sessionView.acceptsPointer = state == .connected
        if state != .connected { stats = nil }
        updateOverlay()
        onChange?(self)
    }

    func backend(_ backend: SessionBackend, didUpdateFrame frame: IOSurfaceRef, dirty: CGRect) {
        guard backend === self.backend else { return }
        sessionView.display(frame: frame, dirty: dirty)
    }

    func backend(_ backend: SessionBackend, didUpdateCursor image: CGImage?, hotspot: CGPoint) {
        guard backend === self.backend else { return }
        sessionView.updateCursor(image: image, hotspot: hotspot)
    }

    func backend(_ backend: SessionBackend, didUpdateStats stats: SessionStats) {
        guard backend === self.backend else { return }
        self.stats = stats
        onChange?(self)
        onStats?(self, stats)
    }

    func backend(_ backend: SessionBackend, didVerifyCertificate certificate: CertificateInfo, trust: CertificateTrust) {
        guard backend === self.backend else { return }
        onCertificate?(self, certificate, trust)
    }

    /// Host and port the session connects to, for the known-hosts store.
    var endpointForTrust: (host: String, port: Int) { (launch.resolved.connection.host, launch.resolved.port) }

    // MARK: SessionViewDelegate

    func sessionView(_ view: SessionView, send inputs: [RemoteInput]) {
        backend?.send(inputs)
    }

    func sessionView(_ view: SessionView, perform action: LocalAction) {
        onLocalAction?(action)
    }

    func sessionView(_ view: SessionView, mouse event: MouseEvent) {
        backend?.sendMouse(event)
    }

    func sessionView(_ view: SessionView, didResizeToPixelSize width: Int, height: Int, scale: Double) {
        guard info.dynamicResolution, state == .connected else { return }
        // Hidden tabs stay laid out in the window: resizing every one of them on a window resize would
        // make each server change resolution and repaint. The latest size is sent on activation.
        guard isActive else {
            deferredResize = (width, height, scale)
            return
        }
        deferredResize = nil
        backend?.resize(width: width, height: height, scaleFactor: scale)
    }

    func sessionViewDidGainFocus(_ view: SessionView) {
        guard state == .connected else { return }
        // Mac keyboards have no Num Lock: the keypad always types digits, so the remote's Num Lock stays on.
        backend?.syncLockKeys(capsLock: NSEvent.modifierFlags.contains(.capsLock), numLock: true)
    }

    // MARK: Overlay

    private var endpoint: String {
        info.port == ResolvedConnection.defaultPort ? info.host : "\(info.host):\(info.port)"
    }

    private func updateOverlay() {
        guard isViewLoaded else { return }
        let id = info.connectionID
        let close = SessionOverlayView.Action(title: "Close Tab", isPrimary: false) { [weak self] in
            self?.onCloseRequested?(id)
        }
        switch state {
        case .connected:
            overlay.isHidden = true
            return
        case .idle, .connecting:
            overlay.configure(showsSpinner: true, isError: false, dimsFrame: false,
                              title: "Connecting to \(info.name)",
                              message: "\(endpoint) · Negotiating TLS and network-level authentication…",
                              actions: [SessionOverlayView.Action(title: "Cancel", isPrimary: false) { [weak self] in
                                  self?.onCloseRequested?(id)
                              }])
        case .reconnecting(let attempt):
            overlay.configure(showsSpinner: true, isError: false, dimsFrame: true,
                              title: "Connection lost — reconnecting",
                              message: "Attempt \(attempt). Your Windows session keeps running on the server.",
                              actions: [close])
        case .failed(let message):
            overlay.configure(showsSpinner: false, isError: true, dimsFrame: false,
                              title: "Couldn't connect to \(info.name)", message: message,
                              actions: [
                                  SessionOverlayView.Action(title: "Edit Connection…", isPrimary: false) { [weak self] in
                                      self?.onEditConnection?(id)
                                  },
                                  SessionOverlayView.Action(title: "Try Again", isPrimary: true) { [weak self] in
                                      self?.retry()
                                  },
                              ])
        case .disconnected(let reason):
            overlay.configure(showsSpinner: false, isError: false, dimsFrame: sessionView.remoteSize != .zero,
                              title: "Disconnected from \(info.name)",
                              message: reason ?? "The session ended. Your Windows session may still be running on the server.",
                              actions: [close, SessionOverlayView.Action(title: "Reconnect", isPrimary: true) { [weak self] in
                                  self?.retry()
                              }])
        }
        overlay.isHidden = false
    }
}
