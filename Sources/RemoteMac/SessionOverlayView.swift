import AppKit

/// Covers the session view while it is not connected: connecting, reconnecting n, failed (Retry) or
/// disconnected. While reconnecting it dims the last frame instead of hiding it.
final class SessionOverlayView: NSView {
    struct Action {
        let title: String
        let isPrimary: Bool
        let handler: () -> Void
    }

    private let spinner = NSProgressIndicator()
    private let errorIcon = NSImageView()
    private let titleLabel = NSTextField.label(size: 17, weight: .semibold, color: .white)
    private let messageLabel = NSTextField.label(size: 12, color: NSColor.white.withAlphaComponent(0.75))
    private let buttons = NSStackView()
    private var handlers: [() -> Void] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.appearance = NSAppearance(named: .darkAqua)
        errorIcon.image = NSImage.symbol("exclamationmark.circle.fill", size: 34, weight: .medium)
        errorIcon.contentTintColor = .systemRed

        titleLabel.alignment = .center
        messageLabel.alignment = .center
        messageLabel.lineBreakMode = .byWordWrapping
        messageLabel.maximumNumberOfLines = 4
        messageLabel.preferredMaxLayoutWidth = 440
        buttons.orientation = .horizontal
        buttons.spacing = 10

        let stack = NSStackView(views: [spinner, errorIcon, titleLabel, messageLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.setCustomSpacing(16, after: messageLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
            messageLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
        ])
        appearance = NSAppearance(named: .darkAqua)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Overlays swallow clicks so nothing reaches the session underneath.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) ?? (isHidden ? nil : self)
    }

    func configure(showsSpinner: Bool, isError: Bool, dimsFrame: Bool, title: String, message: String, actions: [Action]) {
        spinner.isHidden = !showsSpinner
        if showsSpinner { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        errorIcon.isHidden = !isError
        titleLabel.stringValue = title
        messageLabel.stringValue = message
        messageLabel.isHidden = message.isEmpty
        layer?.backgroundColor = NSColor(white: 0.07, alpha: dimsFrame ? 0.72 : 1).cgColor

        buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        handlers = actions.map(\.handler)
        for (index, action) in actions.enumerated() {
            let button = NSButton(title: action.title, target: self, action: #selector(buttonPressed(_:)))
            button.tag = index
            button.bezelStyle = .rounded
            button.controlSize = .large
            if action.isPrimary {
                button.keyEquivalent = "\r"
                button.bezelColor = .controlAccentColor
            }
            buttons.addArrangedSubview(button)
        }
        buttons.isHidden = actions.isEmpty
    }

    @objc private func buttonPressed(_ sender: NSButton) {
        guard handlers.indices.contains(sender.tag) else { return }
        handlers[sender.tag]()
    }
}
