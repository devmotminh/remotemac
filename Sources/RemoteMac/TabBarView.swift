import AppKit
import RDPSession

/// What one tab shows.
struct TabDescriptor: Equatable {
    var id: UUID
    var title: String
    var environmentTag: String?
    var state: SessionState
    var tooltip: String
}

/// The session tab bar: status dot, PROD/TEST tag, name, state badge, ⌘n hint (while ⌘ is held) and a
/// close button per tab, plus a "+" button that opens the quick switcher.
final class TabBarView: NSView {
    static let height: CGFloat = 34

    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onNew: (() -> Void)?

    var showsShortcutHints = false {
        didSet { if showsShortcutHints != oldValue { items.forEach { $0.showsHint = showsShortcutHints } } }
    }

    private let stack = NSStackView()
    private let newButton = NSButton()
    private var items: [TabItemView] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        stack.orientation = .horizontal
        stack.spacing = 1
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false

        newButton.image = NSImage.symbol("plus", size: 12, weight: .medium)
        newButton.isBordered = false
        newButton.bezelStyle = .regularSquare
        newButton.target = self
        newButton.action = #selector(newPressed)
        newButton.toolTip = "Go to connection… (⌘K)"
        newButton.setAccessibilityLabel("Open a connection")
        newButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)
        addSubview(newButton)
        let maxWidth = stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -44)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            maxWidth,
            newButton.leadingAnchor.constraint(equalTo: stack.trailingAnchor, constant: 6),
            newButton.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            newButton.widthAnchor.constraint(equalToConstant: 24),
            newButton.heightAnchor.constraint(equalToConstant: 22),
        ])
        setAccessibilityRole(.tabGroup)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.blended(withFraction: 0.04, of: .black)?.cgColor
    }

    override var wantsUpdateLayer: Bool { true }

    func update(tabs: [TabDescriptor], activeID: UUID?) {
        while items.count > tabs.count { items.removeLast().removeFromSuperview() }
        while items.count < tabs.count {
            let item = TabItemView()
            item.onSelect = { [weak self] id in self?.onSelect?(id) }
            item.onClose = { [weak self] id in self?.onClose?(id) }
            items.append(item)
            stack.addArrangedSubview(item)
        }
        for (index, (item, tab)) in zip(items, tabs).enumerated() {
            item.configure(tab, number: index < 9 ? index + 1 : nil, isActive: tab.id == activeID)
            item.showsHint = showsShortcutHints
        }
    }

    @objc private func newPressed() { onNew?() }
}

private final class TabItemView: NSView {
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var showsHint = false { didSet { hint.isHidden = !(showsHint && number != nil) } }

    private var id: UUID?
    private var number: Int?
    private var isActive = false
    private var isHovered = false
    private let dot = StatusDotView(diameter: 8)
    private let envTag = PillLabel(text: "", color: .systemBlue)
    private let title = NSTextField.label(size: 12)
    private let badge = PillLabel(text: "", color: .systemOrange, filled: true)
    private let hint = NSTextField.label(size: 11, weight: .medium, color: .secondaryLabelColor)
    private let closeButton = NSButton()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        translatesAutoresizingMaskIntoConstraints = false

        closeButton.image = NSImage.symbol("xmark", size: 9, weight: .bold)
        closeButton.isBordered = false
        closeButton.bezelStyle = .regularSquare
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        hint.isHidden = true
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [dot, envTag, title, badge, hint, closeButton])
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        row.setHuggingPriority(.defaultLow, for: .horizontal)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
            closeButton.heightAnchor.constraint(equalToConstant: 16),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 110),
            widthAnchor.constraint(lessThanOrEqualToConstant: 230),
        ])
        setAccessibilityRole(.radioButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ tab: TabDescriptor, number: Int?, isActive: Bool) {
        id = tab.id
        self.number = number
        self.isActive = isActive
        dot.style = StatusDotStyle(tab.state)
        if let env = tab.environmentTag, !env.isEmpty {
            envTag.update(text: env.uppercased(), color: EnvironmentTagStyle.color(for: env))
            envTag.isHidden = false
        } else {
            envTag.isHidden = true
        }
        title.stringValue = tab.title
        title.font = .systemFont(ofSize: 12, weight: isActive ? .semibold : .regular)
        switch tab.state {
        case .reconnecting:
            badge.update(text: "Reconnecting", color: .systemOrange, filled: true)
            badge.isHidden = false
        case .failed:
            badge.update(text: "Error", color: .systemRed, filled: true)
            badge.isHidden = false
        default:
            badge.isHidden = true
        }
        hint.stringValue = number.map { "⌘\($0)" } ?? ""
        hint.isHidden = !(showsHint && number != nil)
        toolTip = tab.tooltip
        closeButton.toolTip = "Close \(tab.title) (⌘⇧W)"
        closeButton.setAccessibilityLabel("Close \(tab.title)")
        setAccessibilityLabel(tab.title)
        setAccessibilityValue(isActive)
        updateAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; updateAppearance() }
    override func mouseExited(with event: NSEvent) { isHovered = false; updateAppearance() }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1, let id { onSelect?(id) }
    }

    override func otherMouseUp(with event: NSEvent) {
        // Middle-click closes, as in browsers.
        if event.buttonNumber == 2, let id { onClose?(id) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        closeButton.alphaValue = (isActive || isHovered) ? 1 : 0
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color: NSColor
            if isActive { color = .controlBackgroundColor }
            else if isHovered { color = NSColor.labelColor.withAlphaComponent(0.06) }
            else { color = .clear }
            layer?.backgroundColor = color.cgColor
        }
        title.textColor = isActive ? .labelColor : .secondaryLabelColor
    }

    @objc private func closePressed() {
        if let id { onClose?(id) }
    }
}
