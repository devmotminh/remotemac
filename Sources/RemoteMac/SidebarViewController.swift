import AppKit
import ConnectionKit

/// Actions the sidebar asks the window to perform.
@MainActor
protocol SidebarDelegate: AnyObject {
    func sidebarOpen(_ connectionID: UUID)
    func sidebarEdit(_ nodeID: UUID)
    func sidebarDuplicate(_ nodeID: UUID)
    func sidebarDelete(_ nodeID: UUID)
    func sidebarNewConnection(in folderID: UUID?)
    func sidebarNewFolder(in folderID: UUID?)
    func sidebarExport(folderID: UUID?)
    func sidebarMove(_ nodeID: UUID, to parent: UUID?, at index: Int?)
    func sidebarSetExpanded(_ folderID: UUID, expanded: Bool)
}

/// Reference wrapper so NSOutlineView can track tree nodes by identity.
final class SidebarItem {
    let node: TreeNode
    let children: [SidebarItem]
    weak var parent: SidebarItem?
    let folderPath: [String]

    init(node: TreeNode, folderPath: [String], children: [SidebarItem]) {
        self.node = node
        self.folderPath = folderPath
        self.children = children
        children.forEach { $0.parent = self }
    }

    var id: UUID { node.id }
    var isFolder: Bool { if case .folder = node { return true } else { return false } }
    var connection: Connection? { if case .connection(let c) = node { return c } else { return nil } }
    var folder: Folder? { if case .folder(let f, _) = node { return f } else { return nil } }
}

/// The connection tree: filter field, outline with status dots, drag and drop, context menu.
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate,
    NSMenuDelegate, NSSearchFieldDelegate {
    private static let dragType = NSPasteboard.PasteboardType("com.remotemac.tree-node")

    weak var delegate: SidebarDelegate?
    private let store: ConnectionStore
    private let sessions: SessionManager
    private let outline = SidebarOutlineView()
    private let filterField = NSSearchField()
    private let emptyLabel = NSTextField.label("", size: 12, color: .secondaryLabelColor)
    private var roots: [SidebarItem] = []
    private var itemsByID: [UUID: SidebarItem] = [:]
    private var query = ""
    private var isApplyingExpansion = false

    init(store: ConnectionStore, sessions: SessionManager) {
        self.store = store
        self.sessions = sessions
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))

        filterField.placeholderString = "Filter by name or IP"
        filterField.delegate = self
        filterField.sendsSearchStringImmediately = true
        filterField.target = self
        filterField.action = #selector(filterChanged)
        filterField.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .custom
        outline.rowHeight = 26
        outline.indentationPerLevel = 14
        outline.autoresizesOutlineColumn = false
        outline.allowsMultipleSelection = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(rowClicked)
        outline.doubleAction = #selector(rowDoubleClicked)
        outline.registerForDraggedTypes([Self.dragType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.onActivate = { [weak self] in self?.openSelected() }
        outline.onDelete = { [weak self] in
            guard let self, let item = self.selectedItem else { return }
            self.delegate?.sidebarDelete(item.id)
        }
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.alignment = .center
        emptyLabel.lineBreakMode = .byWordWrapping
        emptyLabel.maximumNumberOfLines = 0

        root.addSubview(filterField)
        root.addSubview(scroll)
        root.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            filterField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            filterField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            filterField.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: filterField.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            emptyLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            emptyLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            emptyLabel.topAnchor.constraint(equalTo: filterField.bottomAnchor, constant: 40),
        ])
        view = root

        NotificationCenter.default.addObserver(self, selector: #selector(storeChanged),
                                               name: ConnectionStore.didChange, object: store)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionsChanged),
                                               name: SessionManager.didChange, object: sessions)
        reload()
    }

    // MARK: Data

    @objc private func storeChanged() {
        guard !isApplyingExpansion else { return }
        reload()
    }

    @objc private func sessionsChanged() {
        let rows = IndexSet(integersIn: 0..<outline.numberOfRows)
        outline.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
        if let id = sessions.activeID { select(id) }
    }

    @objc private func filterChanged() {
        query = filterField.stringValue.trimmingCharacters(in: .whitespaces)
        reload()
    }

    func focusFilter() {
        view.window?.makeFirstResponder(filterField)
    }

    private func reload() {
        let selected = selectedItem?.id
        itemsByID.removeAll()
        let matches: Set<UUID>? = query.isEmpty ? nil : Set(store.search(query).map(\.connection.id))
        roots = build(store.root, path: [], matches: matches)
        outline.reloadData()
        isApplyingExpansion = true
        expandItems(roots, all: matches != nil)
        isApplyingExpansion = false
        if let selected { select(selected) }
        if store.root.isEmpty {
            emptyLabel.stringValue = "No connections yet.\nUse File ▸ New Connection… or File ▸ Import…"
        } else if roots.isEmpty {
            emptyLabel.stringValue = "No connection matches “\(query)”."
        } else {
            emptyLabel.stringValue = ""
        }
        emptyLabel.isHidden = emptyLabel.stringValue.isEmpty
    }

    private func build(_ nodes: [TreeNode], path: [String], matches: Set<UUID>?) -> [SidebarItem] {
        nodes.compactMap { node in
            let item: SidebarItem
            switch node {
            case .connection(let c):
                if let matches, !matches.contains(c.id) { return nil }
                item = SidebarItem(node: node, folderPath: path, children: [])
            case .folder(let f, let children):
                let kids = build(children, path: path + [f.name], matches: matches)
                if matches != nil && kids.isEmpty { return nil }
                item = SidebarItem(node: node, folderPath: path, children: kids)
            }
            itemsByID[item.id] = item
            return item
        }
    }

    private func expandItems(_ items: [SidebarItem], all: Bool) {
        for item in items {
            guard let folder = item.folder else { continue }
            if all || folder.isExpanded {
                outline.expandItem(item)
                expandItems(item.children, all: all)
            }
        }
    }

    private var selectedItem: SidebarItem? {
        outline.selectedRow >= 0 ? outline.item(atRow: outline.selectedRow) as? SidebarItem : nil
    }

    /// The folder for "new item here": the selected folder, or the selected connection's folder.
    var selectedFolderID: UUID? {
        guard let item = selectedItem else { return nil }
        return item.isFolder ? item.id : item.parent?.id
    }

    var selectedNodeID: UUID? { selectedItem?.id }

    /// Selects and reveals a node (tab ↔ tree sync).
    func select(_ id: UUID) {
        guard let item = itemsByID[id] else { return }
        var ancestors: [SidebarItem] = []
        var cursor = item.parent
        while let p = cursor { ancestors.insert(p, at: 0); cursor = p.parent }
        isApplyingExpansion = true
        ancestors.forEach { outline.expandItem($0) }
        isApplyingExpansion = false
        let row = outline.row(forItem: item)
        guard row >= 0 else { return }
        if outline.selectedRow != row { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        outline.scrollRowToVisible(row)
    }

    // MARK: Actions

    @objc private func rowClicked() {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? SidebarItem, item.connection != nil else { return }
        delegate?.sidebarOpen(item.id)
    }

    @objc private func rowDoubleClicked() {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? SidebarItem, item.isFolder else { return }
        if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
    }

    private func openSelected() {
        guard let item = selectedItem else { return }
        if item.connection != nil {
            delegate?.sidebarOpen(item.id)
        } else if outline.isItemExpanded(item) {
            outline.collapseItem(item)
        } else {
            outline.expandItem(item)
        }
    }

    // MARK: NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? SidebarItem)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? SidebarItem)?.children[index] ?? roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? SidebarItem)?.isFolder ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard query.isEmpty, let item = item as? SidebarItem else { return nil }
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(item.id.uuidString, forType: Self.dragType)
        return pasteboardItem
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        guard query.isEmpty, let dragged = draggedID(info) else { return [] }
        var target = item as? SidebarItem
        var childIndex = index
        if let t = target, !t.isFolder {
            // Dropping onto a connection means "next to it".
            let parent = t.parent
            childIndex = (parent?.children ?? roots).firstIndex { $0 === t }.map { $0 + 1 } ?? NSOutlineViewDropOnItemIndex
            target = parent
            outlineView.setDropItem(parent, dropChildIndex: childIndex)
        }
        if let t = target, TreeQueries.isSelfOrDescendant(t.id, of: dragged, in: store.root) { return [] }
        return .move
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let dragged = draggedID(info), let from = TreeQueries.location(of: dragged, in: store.root) else { return false }
        let parent = (item as? SidebarItem)?.id
        var destination: Int? = index == NSOutlineViewDropOnItemIndex ? nil : index
        if let d = destination, from.parent == parent, from.index < d { destination = d - 1 }
        delegate?.sidebarMove(dragged, to: parent, at: destination)
        return true
    }

    private func draggedID(_ info: NSDraggingInfo) -> UUID? {
        info.draggingPasteboard.string(forType: Self.dragType).flatMap(UUID.init(uuidString:))
    }

    // MARK: NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? SidebarItem else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("SidebarCell")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? SidebarCellView ?? {
            let new = SidebarCellView()
            new.identifier = identifier
            return new
        }()
        switch item.node {
        case .folder(let folder, _):
            cell.configureFolder(name: folder.name, count: TreeQueries.connectionCount(in: item.node), query: query)
        case .connection(let c):
            if c.kind == .screenSharing {
                let username = store.resolve(c.id)?.username
                let url = ScreenSharingURL.make(host: c.host, username: username)
                cell.configureMac(name: c.name, url: url.absoluteString, query: query)
            } else {
                let index = sessions.index(of: c.id)
                cell.configureRDP(name: c.name, host: c.host, state: sessions.state(for: c.id),
                                  tabNumber: index.flatMap { $0 < 9 ? $0 + 1 : nil }, query: query)
            }
        }
        return cell
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        persistExpansion(notification, expanded: true)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        persistExpansion(notification, expanded: false)
    }

    private func persistExpansion(_ notification: Notification, expanded: Bool) {
        guard !isApplyingExpansion, query.isEmpty,
              let item = notification.userInfo?["NSObject"] as? SidebarItem, let folder = item.folder,
              folder.isExpanded != expanded else { return }
        isApplyingExpansion = true
        delegate?.sidebarSetExpanded(folder.id, expanded: expanded)
        isApplyingExpansion = false
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        let item = row >= 0 ? outline.item(atRow: row) as? SidebarItem : nil
        func add(_ title: String, _ action: @escaping () -> Void) {
            menu.addItem(ClosureMenuItem(title: title, handler: action))
        }
        guard let item else {
            add("New Connection…") { [weak self] in self?.delegate?.sidebarNewConnection(in: nil) }
            add("New Folder…") { [weak self] in self?.delegate?.sidebarNewFolder(in: nil) }
            return
        }
        let id = item.id
        if let connection = item.connection {
            if connection.kind == .screenSharing {
                add("Open in Screen Sharing") { [weak self] in self?.delegate?.sidebarOpen(id) }
            } else {
                add(sessions.tab(for: id) == nil ? "Connect" : "Show Session") { [weak self] in self?.delegate?.sidebarOpen(id) }
            }
            menu.addItem(.separator())
            add("Edit…") { [weak self] in self?.delegate?.sidebarEdit(id) }
            add("Duplicate") { [weak self] in self?.delegate?.sidebarDuplicate(id) }
            menu.addItem(.separator())
            let parent = item.parent?.id
            add("New Connection…") { [weak self] in self?.delegate?.sidebarNewConnection(in: parent) }
            add("New Folder…") { [weak self] in self?.delegate?.sidebarNewFolder(in: parent) }
        } else {
            add("Edit Folder Defaults…") { [weak self] in self?.delegate?.sidebarEdit(id) }
            add("Duplicate") { [weak self] in self?.delegate?.sidebarDuplicate(id) }
            menu.addItem(.separator())
            add("New Connection in Folder…") { [weak self] in self?.delegate?.sidebarNewConnection(in: id) }
            add("New Folder…") { [weak self] in self?.delegate?.sidebarNewFolder(in: id) }
            add("Export Folder…") { [weak self] in self?.delegate?.sidebarExport(folderID: id) }
        }
        menu.addItem(.separator())
        add("Delete…") { [weak self] in self?.delegate?.sidebarDelete(id) }
    }
}

/// Outline view that opens on Return and deletes on ⌫.
final class SidebarOutlineView: NSOutlineView {
    var onActivate: (() -> Void)?
    var onDelete: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: onActivate?()           // Return, keypad Enter
        case 51, 117: onDelete?()            // Delete, Forward Delete
        default: super.keyDown(with: event)
        }
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String = "", handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: keyEquivalent)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { handler() }
}
