import AppKit
import ConnectionKit
import RDPSession

/// Thin grey bar under the session: state, endpoint, latency, fps, codec, resolution, keyboard mode.
/// Latency turns amber above 60 ms and red above 150 ms; everything else stays grey.
final class StatusBarView: NSView {
    static let height: CGFloat = 22

    private let dot = StatusDotView(diameter: 7)
    private let stateLabel = StatusBarView.item()
    private let endpointLabel = StatusBarView.item()
    private let latencyLabel = StatusBarView.item()
    private let fpsLabel = StatusBarView.item()
    private let codecLabel = StatusBarView.item()
    private let resolutionLabel = StatusBarView.item()
    private let keyboardIcon = NSImageView()
    private let keyboardLabel = StatusBarView.item()
    private let liveStack = NSStackView()

    private static func item() -> NSTextField {
        let label = NSTextField.label(size: 11, color: .secondaryLabelColor)
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        return label
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)
        NSLayoutConstraint.activate([
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.topAnchor.constraint(equalTo: topAnchor),
        ])
        keyboardIcon.image = NSImage.symbol("keyboard", size: 10)
        keyboardIcon.contentTintColor = .secondaryLabelColor
        latencyLabel.toolTip = "Round-trip latency"
        fpsLabel.toolTip = "Frames per second"
        codecLabel.toolTip = "Graphics codec"
        keyboardLabel.toolTip = "Keyboard mode"

        let left = NSStackView(views: [dot, stateLabel, endpointLabel])
        left.spacing = 6
        left.setCustomSpacing(14, after: stateLabel)
        liveStack.setViews([latencyLabel, fpsLabel, codecLabel, resolutionLabel], in: .leading)
        liveStack.spacing = 14
        let keyboard = NSStackView(views: [keyboardIcon, keyboardLabel])
        keyboard.spacing = 4
        let right = NSStackView(views: [liveStack, keyboard])
        right.spacing = 14
        for stack in [left, right] {
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
        }
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            left.centerYAnchor.constraint(equalTo: centerYAnchor),
            right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            right.centerYAnchor.constraint(equalTo: centerYAnchor),
            right.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor, constant: 12),
        ])
        update(info: nil, state: nil, stats: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }

    func update(info: SessionInfo?, state: SessionState?, stats: SessionStats?) {
        guard let info, let state else {
            dot.isHidden = true
            stateLabel.stringValue = "No session"
            endpointLabel.stringValue = ""
            liveStack.isHidden = true
            keyboardIcon.isHidden = true
            keyboardLabel.stringValue = ""
            return
        }
        dot.isHidden = false
        dot.style = StatusDotStyle(state)
        stateLabel.stringValue = Self.label(for: state)
        endpointLabel.stringValue = "\(info.host):\(info.port)"
        keyboardIcon.isHidden = false
        keyboardLabel.stringValue = info.inputMode.shortName

        guard state == .connected, let stats else {
            liveStack.isHidden = true
            return
        }
        liveStack.isHidden = false
        if let rtt = stats.rttMilliseconds {
            latencyLabel.stringValue = "\(rtt) ms"
            latencyLabel.textColor = rtt > 150 ? .systemRed : rtt > 60 ? .systemOrange : .secondaryLabelColor
            latencyLabel.isHidden = false
        } else {
            latencyLabel.isHidden = true
        }
        fpsLabel.stringValue = "\(Int(stats.framesPerSecond.rounded())) fps"
        codecLabel.stringValue = [stats.codec, stats.transport.rawValue].compactMap { $0 }.joined(separator: " · ")
        codecLabel.toolTip = "Graphics codec and transport"
        resolutionLabel.stringValue = "\(stats.desktopWidth)×\(stats.desktopHeight) · \(info.dynamicResolution ? "Fit" : "Fixed")"
        resolutionLabel.toolTip = info.dynamicResolution ? "Fit window — dynamic resolution" : "Fixed resolution"
    }

    static func label(for state: SessionState) -> String {
        switch state {
        case .idle, .connecting: return "Connecting"
        case .connected: return "Connected"
        case .reconnecting(let attempt): return "Reconnecting (attempt \(attempt))"
        case .disconnected: return "Disconnected"
        case .failed: return "Error"
        }
    }
}
