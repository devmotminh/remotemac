import AppKit
import ConnectionKit
import os

let appLog = Logger(subsystem: "com.remotemac.app", category: "app")

extension NSTextField {
    /// A non-editable, non-selectable single-line label.
    static func label(_ text: String = "", size: CGFloat = NSFont.systemFontSize, weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }
}

extension NSImage {
    static func symbol(_ name: String, size: CGFloat = 13, weight: NSFont.Weight = .regular) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }
}

/// Text with the parts matched by a query drawn bold on a soft highlight.
func highlighted(_ text: String, query: String, font: NSFont, color: NSColor = .labelColor) -> NSAttributedString {
    let result = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
    for range in TextMatching.highlightRanges(of: query, in: text) {
        result.addAttributes([.font: bold, .backgroundColor: NSColor.findHighlightColor.withAlphaComponent(0.35)],
                             range: range)
    }
    return result
}

enum Alerts {
    /// Shows an error as a sheet on `window`, or app-modal when there is none.
    @MainActor
    static func showError(_ error: Error, title: String, in window: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }
}

/// Environment tag colours: production stands out in red, everything else is a calm blue.
enum EnvironmentTagStyle {
    static func color(for tag: String) -> NSColor {
        let upper = tag.uppercased()
        if upper.hasPrefix("PROD") || upper == "LIVE" { return .systemRed }
        if upper.hasPrefix("STAG") || upper == "UAT" { return .systemOrange }
        return .systemBlue
    }
}

/// A small rounded label such as PROD / TEST, or a state badge.
final class PillLabel: NSView {
    private let label = NSTextField.label(size: 9, weight: .bold)

    init(text: String, color: NSColor, filled: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 3
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
        update(text: text, color: color, filled: filled)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var color: NSColor = .systemBlue
    private var filled = false

    func update(text: String, color: NSColor, filled: Bool = false) {
        label.stringValue = text
        self.color = color
        self.filled = filled
        needsDisplay = true
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (filled ? color : color.withAlphaComponent(0.16)).cgColor
        }
        label.textColor = filled ? .white : color
    }
}
