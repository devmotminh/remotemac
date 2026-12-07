import AppKit
import RDPSession

/// One sidebar row: folder (icon, name, count), Windows connection (status dot, icon, name, ⌘n when open)
/// or Mac entry (purple Mac icon, name, ↗, "Screen Sharing ↗" on hover).
final class SidebarCellView: NSTableCellView {
    private let dot = StatusDotView(diameter: 8)
    private let dotSpacer = NSView()
    private let icon = NSImageView()
    private let name = NSTextField.label(size: 13)
    private let trailing = NSTextField.label(size: 11, color: .secondaryLabelColor)
    private var isMac = false
    private var macHint = ""

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 26))
        icon.translatesAutoresizingMaskIntoConstraints = false
        dotSpacer.translatesAutoresizingMaskIntoConstraints = false
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // The name takes all spare width, so counts and ⌘n hints sit at the trailing edge.
        name.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        trailing.setContentHuggingPriority(.required, for: .horizontal)
        trailing.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailing.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        textField = name
        imageView = icon

        let row = NSStackView(views: [dot, dotSpacer, icon, name, trailing])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 5
        row.distribution = .fill
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 17),
            dotSpacer.widthAnchor.constraint(equalToConstant: 8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configureFolder(name text: String, count: Int, query: String) {
        isMac = false
        dot.isHidden = true
        dotSpacer.isHidden = true
        icon.image = NSImage.symbol("folder", size: 13)
        icon.contentTintColor = .controlAccentColor
        name.attributedStringValue = highlighted(text, query: query, font: .systemFont(ofSize: 13))
        trailing.stringValue = "\(count)"
        trailing.textColor = .tertiaryLabelColor
        toolTip = nil
        setAccessibilityLabel("Folder \(text), \(count) connections")
    }

    func configureRDP(name text: String, host: String, state: SessionState?, tabNumber: Int?, query: String) {
        isMac = false
        dot.isHidden = false
        dotSpacer.isHidden = true
        dot.style = StatusDotStyle(state)
        icon.image = NSImage.symbol("pc", size: 13)
        icon.contentTintColor = .secondaryLabelColor
        name.attributedStringValue = highlighted(text, query: query, font: .systemFont(ofSize: 13))
        trailing.stringValue = tabNumber.map { "⌘\($0)" } ?? ""
        trailing.textColor = .secondaryLabelColor
        toolTip = host
        setAccessibilityLabel("\(text), \(StatusDotStyle(state).accessibilityLabel)")
    }

    func configureMac(name text: String, url: String, query: String) {
        isMac = true
        dot.isHidden = true
        dotSpacer.isHidden = false
        icon.image = NSImage.symbol("macmini", size: 13)
        icon.contentTintColor = .systemPurple
        name.attributedStringValue = highlighted(text, query: query, font: .systemFont(ofSize: 13))
        macHint = "Screen Sharing ↗"
        trailing.stringValue = "↗"
        trailing.textColor = .systemPurple
        toolTip = "Opens in Screen Sharing (\(url))"
        setAccessibilityLabel("\(text), Mac, opens in Screen Sharing")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        if isMac { trailing.stringValue = macHint }
    }

    override func mouseExited(with event: NSEvent) {
        if isMac { trailing.stringValue = "↗" }
    }
}
