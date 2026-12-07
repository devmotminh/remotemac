import AppKit
import RDPSession

/// Connection status as a dot whose shape and colour both differ, so it reads without colour vision:
/// filled green (connected), spinning amber arc (connecting / reconnecting), hollow grey ring (off),
/// red disc with "!" (error).
enum StatusDotStyle: Equatable {
    case connected, connecting, off, error

    init(_ state: SessionState?) {
        switch state {
        case .connected?: self = .connected
        case .connecting?, .reconnecting?: self = .connecting
        case .failed?: self = .error
        case .idle?, .disconnected?, nil: self = .off
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .connected: return "Connected"
        case .connecting: return "Connecting"
        case .off: return "Disconnected"
        case .error: return "Error"
        }
    }
}

final class StatusDotView: NSView {
    var style: StatusDotStyle = .off {
        didSet { if style != oldValue { updateLayers() } }
    }

    private let shape = CAShapeLayer()
    private let mark = CAShapeLayer()
    private let diameter: CGFloat

    init(diameter: CGFloat = 9) {
        self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        layer?.addSublayer(shape)
        layer?.addSublayer(mark)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: diameter),
            heightAnchor.constraint(equalToConstant: diameter),
        ])
        setAccessibilityRole(.image)
        updateLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize { NSSize(width: diameter, height: diameter) }

    override func layout() {
        super.layout()
        updateLayers()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLayers()
    }

    private func updateLayers() {
        let bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        shape.frame = bounds
        mark.frame = bounds
        setAccessibilityLabel(style.accessibilityLabel)
        toolTip = style.accessibilityLabel
        shape.removeAnimation(forKey: "spin")
        mark.path = nil

        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch style {
            case .connected:
                shape.path = CGPath(ellipseIn: bounds.insetBy(dx: 0.5, dy: 0.5), transform: nil)
                shape.fillColor = NSColor.systemGreen.cgColor
                shape.strokeColor = nil
                shape.lineWidth = 0
            case .off:
                shape.path = CGPath(ellipseIn: bounds.insetBy(dx: 1.25, dy: 1.25), transform: nil)
                shape.fillColor = nil
                shape.strokeColor = NSColor.secondaryLabelColor.cgColor
                shape.lineWidth = 1.5
            case .connecting:
                let path = CGMutablePath()
                path.addArc(center: CGPoint(x: bounds.midX, y: bounds.midY), radius: diameter / 2 - 1.25,
                            startAngle: 0, endAngle: .pi * 1.5, clockwise: false)
                shape.path = path
                shape.fillColor = nil
                shape.strokeColor = NSColor.systemOrange.cgColor
                shape.lineWidth = 1.75
                shape.lineCap = .round
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0
                spin.toValue = -2 * Double.pi
                spin.duration = 0.9
                spin.repeatCount = .infinity
                spin.isRemovedOnCompletion = false
                shape.add(spin, forKey: "spin")
            case .error:
                shape.path = CGPath(ellipseIn: bounds, transform: nil)
                shape.fillColor = NSColor.systemRed.cgColor
                shape.strokeColor = nil
                shape.lineWidth = 0
                let w = max(1.2, diameter * 0.14)
                let markPath = CGMutablePath()
                markPath.addRect(CGRect(x: bounds.midX - w / 2, y: diameter * 0.42, width: w, height: diameter * 0.36))
                markPath.addRect(CGRect(x: bounds.midX - w / 2, y: diameter * 0.2, width: w, height: w))
                mark.path = markPath
                mark.fillColor = NSColor.white.cgColor
            }
        }
    }
}
