import AppKit
import InputEngine
import QuartzCore
import RDPSession

@MainActor
protocol SessionViewDelegate: AnyObject {
    func sessionView(_ view: SessionView, send inputs: [RemoteInput])
    func sessionView(_ view: SessionView, perform action: LocalAction)
    func sessionView(_ view: SessionView, mouse event: MouseEvent)
    /// The view's pixel size changed (the backend debounces resize requests).
    func sessionView(_ view: SessionView, didResizeToPixelSize width: Int, height: Int, scale: Double)
    /// The view became the focused input target (sync lock keys here).
    func sessionViewDidGainFocus(_ view: SessionView)
}

/// Displays the remote framebuffer and turns every key, text and pointer event into remote input.
/// Key handling follows InputEngine's contract: `translate` first; `.ignore` on key-down goes through the
/// text input system, whose committed and marked text come back through NSTextInputClient.
final class SessionView: NSView, NSTextInputClient {
    weak var delegate: SessionViewDelegate?
    var translator: KeyTranslator?
    /// Input reaches the remote only while connected; otherwise keys fall through to the app's menus.
    var acceptsInput = false {
        didSet { if !acceptsInput && oldValue { releaseKeys() } }
    }
    /// Pointer events go to the session (true while connected, also for view-only sessions).
    var acceptsPointer = false
    /// Watch-only session: the keyboard stays with the Mac and only real pointer events over the view are
    /// sent, never moves synthesised while the pointer is elsewhere.
    var viewOnly = false {
        didSet { if viewOnly { acceptsInput = false } }
    }

    private let renderer = MetalFrameRenderer()
    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }
    private var renderScheduled = false
    private var isPresenting = true
    /// After the view is shown again (tab switch), the window server drops the first presents into the
    /// re-attached layer. Until one reaches the display the view redraws on its own, a bounded number of
    /// times, instead of waiting for the server's next update (which never comes on a still desktop).
    private var redrawsUntilVisible = 0
    private static let maxRedrawsUntilVisible = 12
    /// Called with the host time each frame reaches the display. Only set when presentation timing is measured.
    var onPresented: (@MainActor (CFTimeInterval) -> Void)?

    private var markedText = ""
    /// The key-down currently being interpreted by the text input system.
    private var interpretingEvent: NSEvent?
    private var wheel = WheelAccumulator()
    private var remoteCursor: NSCursor = .arrow
    private var lastReportedSize: (Int, Int)?
    private var windowObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        setAccessibilityRole(.group)
        setAccessibilityLabel("Remote desktop")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = MetalFrameRenderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.backgroundColor = NSColor.black.cgColor
        layer.needsDisplayOnBoundsChange = false
        return layer
    }

    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    // MARK: Frames

    /// Remote desktop size in pixels (the framebuffer's size), zero before the first frame.
    var remoteSize: CGSize { renderer.surfaceSize }

    /// The engine writes dirty regions into the shared surface in place; a new surface means a resize.
    func display(frame: IOSurfaceRef, dirty: CGRect) {
        let surfaceChanged = renderer.setSurface(frame)
        guard surfaceChanged || !dirty.isEmpty else { return }
        scheduleRender()
    }

    func clearFrame() {
        renderer.clear()
    }

    /// Hidden views skip presenting entirely.
    func setPresenting(_ presenting: Bool) {
        if presenting && !isPresenting { redrawsUntilVisible = Self.maxRedrawsUntilVisible }
        isPresenting = presenting
        if presenting { scheduleRender() }
    }

    /// `nil` means the system arrow; a fully transparent image (the remote hid its cursor) simply draws nothing.
    func updateCursor(image: CGImage?, hotspot: CGPoint) {
        if let image {
            let scale = window?.backingScaleFactor ?? 2
            let size = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
            let nsImage = NSImage(cgImage: image, size: size)
            remoteCursor = NSCursor(image: nsImage, hotSpot: NSPoint(x: hotspot.x / scale, y: hotspot.y / scale))
        } else {
            remoteCursor = .arrow
        }
        window?.invalidateCursorRects(for: self)
        if let window, window.isKeyWindow, bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
            remoteCursor.set()
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: remoteCursor)
    }

    private func framePresented(at time: CFTimeInterval) {
        guard time > 0 else {
            if redrawsUntilVisible > 0 {
                redrawsUntilVisible -= 1
                scheduleRender()
            }
            return
        }
        redrawsUntilVisible = 0
        onPresented?(time)
    }

    private func scheduleRender() {
        guard isPresenting, !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.renderScheduled = false
            guard self.isPresenting, let layer = self.metalLayer, self.window != nil else { return }
            var handler: (@MainActor (CFTimeInterval) -> Void)?
            if self.redrawsUntilVisible > 0 || self.onPresented != nil {
                handler = { [weak self] time in self?.framePresented(at: time) }
            }
            self.renderer.draw(in: layer, onPresented: handler)
        }
    }

    // MARK: Size

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
        reportSizeIfChanged()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        reportSizeIfChanged()
    }

    private func updateDrawableSize() {
        guard let layer = metalLayer else { return }
        let scale = window?.backingScaleFactor ?? 2
        layer.contentsScale = scale
        layer.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        scheduleRender()
    }

    /// Current pixel size to request from the server.
    var desktopPixelSize: (width: Int, height: Int) {
        SessionGeometry.desktopPixelSize(points: bounds.size, scale: window?.backingScaleFactor ?? 2)
    }

    /// Reports every new pixel size during live resize; `RDPSessionController.resize` debounces the
    /// Display Control requests itself, so the view does not add a second delay.
    private func reportSizeIfChanged() {
        guard window != nil, bounds.width > 0, bounds.height > 0 else { return }
        let size = desktopPixelSize
        if let last = lastReportedSize, last == (size.width, size.height) { return }
        lastReportedSize = (size.width, size.height)
        delegate?.sessionView(self, didResizeToPixelSize: size.width, height: size.height,
                              scale: Double(window?.backingScaleFactor ?? 2))
    }

    /// Marks the size the session was opened with, so attaching the view does not trigger a resize.
    func noteConnectedSize(width: Int, height: Int) {
        lastReportedSize = (width, height)
    }

    // MARK: Focus

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers.removeAll()
        if window != nil { releaseKeys() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        updateDrawableSize()
        let center = NotificationCenter.default
        windowObservers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window,
                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseKeys() }
        })
        windowObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window,
                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.window?.firstResponder === self else { return }
                self.delegate?.sessionViewDidGainFocus(self)
            }
        })
    }

    override func becomeFirstResponder() -> Bool {
        delegate?.sessionViewDidGainFocus(self)
        return true
    }

    override func resignFirstResponder() -> Bool {
        releaseKeys()
        return true
    }

    /// Releases every key the remote believes is held and drops any IME composition.
    func releaseKeys() {
        if !markedText.isEmpty {
            inputContext?.discardMarkedText()
            markedText = ""
        }
        guard let translator else { return }
        send(translator.releaseAll())
    }

    private var isFocused: Bool { window?.firstResponder === self }

    // MARK: Keyboard

    /// While the session has focus, every key equivalent belongs to it: the translator decides what stays
    /// local, so the menu bar never swallows a shortcut meant for Windows.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isFocused, acceptsInput, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        handleKeyDown(event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard acceptsInput else { return super.keyDown(with: event) }
        handleKeyDown(event)
    }

    override func keyUp(with event: NSEvent) {
        guard acceptsInput, let translator, let key = KeyEventMapping.keyEvent(from: event) else { return }
        if case .forward(let inputs) = translator.translate(key) { send(inputs) }
    }

    override func flagsChanged(with event: NSEvent) {
        guard acceptsInput else { return super.flagsChanged(with: event) }
        guard let translator, let key = KeyEventMapping.keyEvent(from: event) else { return }
        if case .forward(let inputs) = translator.translate(key) { send(inputs) }
    }

    private func handleKeyDown(_ event: NSEvent) {
        guard let translator, let key = KeyEventMapping.keyEvent(from: event) else { return }
        switch translator.translate(key) {
        case .forward(let inputs):
            send(inputs)
        case .local(let action):
            send(translator.releaseAll())
            delegate?.sessionView(self, perform: action)
        case .ignore:
            interpretingEvent = event
            interpretKeyEvents([event])
            interpretingEvent = nil
        }
    }

    private func send(_ inputs: [RemoteInput]) {
        guard !inputs.isEmpty else { return }
        delegate?.sessionView(self, send: inputs)
    }

    // MARK: NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard let translator else { return }
        let text = Self.plainString(string)
        let previous = markedText
        markedText = ""
        send(translator.commitText(text, replacing: previous))
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard let translator else { return }
        let text = Self.plainString(string)
        let previous = markedText
        markedText = text
        send(translator.updateMarkedText(text, previous: previous))
    }

    func unmarkText() {
        // The remote already shows the marked text as typed; committing it locally needs no extra input.
        guard let translator, !markedText.isEmpty else { return }
        let text = markedText
        markedText = ""
        send(translator.commitText(text, replacing: text))
    }

    /// The text system did not consume an ignored key (for example Return after a composition was committed):
    /// translate the physical key again, now outside the composition, and forward it.
    override func doCommand(by selector: Selector) {
        guard let translator, let event = interpretingEvent, let key = KeyEventMapping.keyEvent(from: event) else { return }
        if case .forward(let inputs) = translator.translate(key) { send(inputs) }
    }

    func selectedRange() -> NSRange { NSRange(location: (markedText as NSString).length, length: 0) }

    func markedRange() -> NSRange {
        markedText.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: (markedText as NSString).length)
    }

    func hasMarkedText() -> Bool { !markedText.isEmpty }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    /// The remote caret position is unknown, so candidate windows sit near the pointer, else bottom-left.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        var point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if !bounds.contains(point) { point = NSPoint(x: bounds.minX + 20, y: bounds.minY + 40) }
        let local = NSRect(x: point.x, y: point.y - 20, width: 1, height: 18)
        return window.convertToScreen(convert(local, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    private static func plainString(_ value: Any) -> String {
        if let attributed = value as? NSAttributedString { return attributed.string }
        return value as? String ?? ""
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    /// The remote pixel for a pointer event, or nil when the event must not be sent.
    private func remotePoint(_ event: NSEvent) -> (x: Int, y: Int)? {
        guard acceptsPointer else { return nil }
        let viewPoint = convert(event.locationInWindow, from: nil)
        if viewOnly {
            guard event.window === window, bounds.contains(viewPoint) else { return nil }
        }
        return SessionGeometry.remotePoint(viewPoint: viewPoint, viewBounds: bounds, remote: remoteSize)
    }

    private func sendButton(_ button: MouseEvent.Button, down: Bool, _ event: NSEvent) {
        guard let p = remotePoint(event) else { return }
        delegate?.sessionView(self, mouse: MouseEvent(kind: .button(button, down: down), x: p.x, y: p.y))
    }

    private func sendMove(_ event: NSEvent) {
        guard let p = remotePoint(event) else { return }
        delegate?.sessionView(self, mouse: MouseEvent(kind: .move, x: p.x, y: p.y))
    }

    override func mouseDown(with event: NSEvent) {
        if !isFocused { window?.makeFirstResponder(self) }
        sendButton(.left, down: true, event)
    }

    override func mouseUp(with event: NSEvent) { sendButton(.left, down: false, event) }

    override func rightMouseDown(with event: NSEvent) {
        if !isFocused { window?.makeFirstResponder(self) }
        sendButton(.right, down: true, event)
    }

    override func rightMouseUp(with event: NSEvent) { sendButton(.right, down: false, event) }

    override func otherMouseDown(with event: NSEvent) {
        if let button = Self.otherButton(event.buttonNumber) { sendButton(button, down: true, event) }
    }

    override func otherMouseUp(with event: NSEvent) {
        if let button = Self.otherButton(event.buttonNumber) { sendButton(button, down: false, event) }
    }

    private static func otherButton(_ number: Int) -> MouseEvent.Button? {
        switch number {
        case 2: return .middle
        case 3: return .x1
        case 4: return .x2
        default: return nil
        }
    }

    override func mouseMoved(with event: NSEvent) { sendMove(event) }
    override func mouseDragged(with event: NSEvent) { sendMove(event) }
    override func rightMouseDragged(with event: NSEvent) { sendMove(event) }
    override func otherMouseDragged(with event: NSEvent) { sendMove(event) }

    override func scrollWheel(with event: NSEvent) {
        if event.phase == .began { wheel.reset() }
        let amount = wheel.add(deltaX: Double(event.scrollingDeltaX), deltaY: Double(event.scrollingDeltaY),
                               precise: event.hasPreciseScrollingDeltas)
        guard let p = remotePoint(event) else { return }
        if amount.vertical != 0 {
            delegate?.sessionView(self, mouse: MouseEvent(kind: .wheel(delta: amount.vertical), x: p.x, y: p.y))
        }
        if amount.horizontal != 0 {
            delegate?.sessionView(self, mouse: MouseEvent(kind: .horizontalWheel(delta: amount.horizontal), x: p.x, y: p.y))
        }
    }
}
