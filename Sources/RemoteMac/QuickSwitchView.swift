import AppKit
import ConnectionKit
import RDPSession

/// One palette candidate.
struct QuickSwitchEntry {
    var entry: ConnectionEntry
    var state: SessionState?
    /// 1-based tab number when the connection is open.
    var tabNumber: Int?
    var isOpen: Bool
}

/// ⌘K palette: fuzzy, diacritic-insensitive search over name, host and folder path. Open sessions come
/// first (in tab order), then the rest by score and name. ↑↓ move, ↩ opens or jumps, esc closes.
final class QuickSwitchView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private enum Row {
        case header(String)
        case item(QuickSwitchEntry)
    }

    var onChoose: ((UUID) -> Void)?
    var onDismiss: (() -> Void)?
    /// Supplies fresh candidates each time the palette opens.
    var provider: (() -> [QuickSwitchEntry])?

    private let card = NSVisualEffectView()
    private let field = NSTextField()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var candidates: [QuickSwitchEntry] = []
    private var rows: [Row] = []
    private var scrollHeight: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.18).cgColor
        translatesAutoresizingMaskIntoConstraints = false

        card.material = .popover
        card.blendingMode = .withinWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 12
        card.layer?.masksToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false

        let searchIcon = NSImageView(image: NSImage.symbol("magnifyingglass", size: 15) ?? NSImage())
        searchIcon.contentTintColor = .secondaryLabelColor
        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        field.placeholderString = "Go to connection…"
        field.font = .systemFont(ofSize: 18)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.rowSizeStyle = .custom
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        let footer = NSTextField.label("↑ ↓ navigate   ↩ open / jump   esc close   ·   Open sessions first, then by name",
                                       size: 11, color: .tertiaryLabelColor)

        addSubview(card)
        [searchIcon, field, separator, scroll, footer].forEach(card.addSubview)
        let height = scroll.heightAnchor.constraint(equalToConstant: 300)
        scrollHeight = height
        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.topAnchor.constraint(equalTo: topAnchor, constant: 70),
            card.widthAnchor.constraint(equalToConstant: 560),
            searchIcon.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            searchIcon.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 10),
            field.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            field.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            separator.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            separator.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -6),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 4),
            height,
            footer.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            footer.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 6),
            footer.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
        ])
        setAccessibilityRole(.popover)
        setAccessibilityLabel("Quick switch")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // Clicking the scrim (outside the card) dismisses.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !card.frame.contains(point) { onDismiss?() }
    }

    func present() {
        candidates = provider?() ?? []
        field.stringValue = ""
        rebuild()
        window?.makeFirstResponder(field)
    }

    private func rebuild() {
        let query = field.stringValue
        let scored = candidates.compactMap { c -> (QuickSwitchEntry, Int)? in
            guard let score = TextMatching.score(query: query, name: c.entry.connection.name,
                                                 host: c.entry.connection.host, path: c.entry.pathString) else { return nil }
            return (c, score)
        }
        let open = scored.filter { $0.0.isOpen }.sorted { ($0.0.tabNumber ?? .max) < ($1.0.tabNumber ?? .max) }
        let rest = scored.filter { !$0.0.isOpen }.sorted {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            return $0.0.entry.connection.name.localizedStandardCompare($1.0.entry.connection.name) == .orderedAscending
        }
        rows = []
        if !open.isEmpty { rows.append(.header("Open sessions")); rows += open.map { .item($0.0) } }
        if !rest.isEmpty { rows.append(.header("Connections")); rows += rest.map { .item($0.0) } }
        if rows.isEmpty { rows = [.header(candidates.isEmpty ? "No connections yet" : "No connection matches “\(query)”")] }
        table.reloadData()
        let contentHeight = rows.reduce(CGFloat(0)) { $0 + rowHeight(for: $1) }
        scrollHeight?.constant = min(max(contentHeight, 40), 360)
        if let first = rows.firstIndex(where: { if case .item = $0 { return true } else { return false } }) {
            table.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)
            table.scrollRowToVisible(first)
        }
    }

    private func rowHeight(for row: Row) -> CGFloat {
        if case .header = row { return 24 }
        return 38
    }

    private func moveSelection(by step: Int) {
        var index = table.selectedRow
        repeat {
            index += step
            guard rows.indices.contains(index) else { return }
        } while isHeader(index)
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        table.scrollRowToVisible(index)
    }

    private func isHeader(_ index: Int) -> Bool {
        if case .header = rows[index] { return true }
        return false
    }

    private func chooseSelected() {
        let index = table.selectedRow
        guard rows.indices.contains(index), case .item(let item) = rows[index] else { return }
        onChoose?(item.entry.connection.id)
    }

    @objc private func rowClicked() {
        guard table.clickedRow >= 0 else { return }
        table.selectRowIndexes(IndexSet(integer: table.clickedRow), byExtendingSelection: false)
        chooseSelected()
    }

    // MARK: NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        rebuild()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): moveSelection(by: 1)
        case #selector(NSResponder.moveUp(_:)): moveSelection(by: -1)
        case #selector(NSResponder.insertNewline(_:)): chooseSelected()
        case #selector(NSResponder.cancelOperation(_:)): onDismiss?()
        default: return false
        }
        return true
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { rowHeight(for: rows[row]) }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .item = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let text):
            let label = NSTextField.label(text.uppercased(), size: 10, weight: .semibold, color: .tertiaryLabelColor)
            let view = NSView()
            view.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
                label.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4),
            ])
            return view
        case .item(let item):
            return QuickSwitchRowView(item: item, query: field.stringValue)
        }
    }
}

private final class QuickSwitchRowView: NSView {
    init(item: QuickSwitchEntry, query: String) {
        super.init(frame: .zero)
        let c = item.entry.connection
        let leading: NSView
        let action: String
        if c.kind == .screenSharing {
            let icon = NSImageView(image: NSImage.symbol("macmini", size: 13) ?? NSImage())
            icon.contentTintColor = .systemPurple
            leading = icon
            action = "Screen Sharing ↗"
        } else {
            let dot = StatusDotView(diameter: 8)
            dot.style = StatusDotStyle(item.state)
            leading = dot
            if item.isOpen {
                action = item.tabNumber.map { $0 <= 9 ? "Jump · ⌘\($0)" : "Jump" } ?? "Jump"
            } else {
                action = "Open ↩"
            }
        }
        leading.translatesAutoresizingMaskIntoConstraints = false
        let name = NSTextField.label()
        name.attributedStringValue = highlighted(c.name, query: query, font: .systemFont(ofSize: 13, weight: .medium))
        let pathText = [TreeQueries.displayPath(item.entry.folderPath), c.host].filter { !$0.isEmpty }.joined(separator: " · ")
        let detail = NSTextField.label()
        detail.attributedStringValue = highlighted(pathText, query: query, font: .systemFont(ofSize: 11),
                                                   color: .secondaryLabelColor)
        let actionLabel = NSTextField.label(action, size: 11, color: .tertiaryLabelColor)
        actionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let texts = NSStackView(views: [name, detail])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 1
        // The texts take the spare width so the action hint sits at the trailing edge.
        texts.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        actionLabel.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [leading, texts, actionLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            leading.widthAnchor.constraint(equalToConstant: 16),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityLabel("\(c.name), \(pathText), \(action)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
