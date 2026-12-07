import AppKit
import ConnectionKit
import InputEngine
import RDPSession
import SwiftUI

/// The single main window: sidebar tree + tabbed session area. Coordinates opening sessions, Screen Sharing,
/// sheets, the quick switcher and local shortcuts.
final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, SidebarDelegate {
    let store: ConnectionStore
    let sessions: SessionManager
    /// Remembered server certificates (trust on first use).
    let knownHosts: KnownHostsStore
    /// Connections opened watch-only (no input, clipboard or audio). Empty in normal use.
    var viewOnlyConnectionIDs: Set<UUID> = []
    /// False in unattended runs: a connection without a saved password then connects with what is stored
    /// (possibly nothing) and the server's answer shows in the tab, instead of a modal prompt.
    var promptsForMissingCredentials = true
    /// Called for every new tab before it starts, so observers can attach.
    var onSessionCreated: ((SessionViewController) -> Void)?
    private let sidebar: SidebarViewController
    private let content: ContentViewController
    private let split = NSSplitViewController()
    private var palette: QuickSwitchView?
    private var toast: ToastView?
    private var flagsMonitor: Any?

    private static let quickSwitchItem = NSToolbarItem.Identifier("quickSwitch")
    private static let newItem = NSToolbarItem.Identifier("newConnection")

    init(store: ConnectionStore, sessions: SessionManager, knownHosts: KnownHostsStore = .shared) {
        self.store = store
        self.sessions = sessions
        self.knownHosts = knownHosts
        sidebar = SidebarViewController(store: store, sessions: sessions)
        content = ContentViewController(sessions: sessions)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.minSize = NSSize(width: 720, height: 460)
        window.title = "RemoteMac"
        window.titlebarSeparatorStyle = .automatic
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.tabbingMode = .disallowed
        super.init(window: window)

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 200
        sidebarItem.maximumThickness = 400
        sidebarItem.canCollapse = true
        let contentItem = NSSplitViewItem(viewController: content)
        contentItem.minimumThickness = 420
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(contentItem)
        split.splitView.autosaveName = "MainSplit"
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1280, height: 800))
        window.delegate = self

        let toolbar = NSToolbar(identifier: "MainToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        sidebar.delegate = self
        content.onOpenQuickSwitch = { [weak self] in self?.toggleQuickSwitch() }
        content.onCloseTab = { [weak self] id in self?.closeTab(id) }

        if !window.setFrameUsingName("MainWindow") { window.center() }
        window.setFrameAutosaveName("MainWindow")

        NotificationCenter.default.addObserver(self, selector: #selector(sessionsChanged),
                                               name: SessionManager.didChange, object: sessions)
        NotificationCenter.default.addObserver(self, selector: #selector(storeChanged),
                                               name: ConnectionStore.didChange, object: store)
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window else { return }
                self.content.showsShortcutHints = KeyEventMapping.isLeftCommandOnly(rawFlags: event.modifierFlags.rawValue)
            }
            return event
        }
        updateTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, Self.newItem, .sidebarTrackingSeparator, .flexibleSpace, Self.quickSwitchItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case Self.quickSwitchItem:
            let item = NSToolbarItem(itemIdentifier: id)
            let button = NSButton(title: "Go to connection…   ⌘K", image: NSImage.symbol("magnifyingglass", size: 12) ?? NSImage(),
                                  target: self, action: #selector(quickSwitchPressed))
            button.imagePosition = .imageLeading
            button.bezelStyle = .texturedRounded
            button.contentTintColor = .secondaryLabelColor
            item.view = button
            item.label = "Go to Connection"
            item.toolTip = "Go to connection… (⌘K)"
            return item
        case Self.newItem:
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Connection")
            item.label = "New Connection"
            item.toolTip = "New Connection (⌘N)"
            item.target = self
            item.action = #selector(newConnectionPressed)
            item.isBordered = true
            return item
        default:
            return nil
        }
    }

    @objc private func quickSwitchPressed() { toggleQuickSwitch() }
    @objc private func newConnectionPressed() { sidebarNewConnection(in: sidebar.selectedFolderID) }

    // MARK: Window

    @objc private func sessionsChanged() { updateTitle() }

    @objc private func storeChanged() {
        // Keep tab labels in step with edits (renames, moves, tags).
        let entries = Dictionary(store.allConnections.map { ($0.connection.id, $0) }, uniquingKeysWith: { a, _ in a })
        for tab in sessions.tabs {
            guard let entry = entries[tab.info.connectionID], let resolved = store.resolve(tab.info.connectionID) else { continue }
            tab.update(info: Self.info(for: resolved, path: entry.folderPath), resolved: resolved)
        }
        updateTitle()
    }

    private func updateTitle() {
        guard let window else { return }
        if let active = sessions.active {
            window.title = active.info.name
            window.subtitle = active.info.subtitle
        } else {
            window.title = "RemoteMac"
            window.subtitle = store.root.isEmpty ? "" : "\(store.allConnections.count) connections"
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        sessions.setWindowVisible(window.occlusionState.contains(.visible) && !window.isMiniaturized)
    }

    func windowDidResignKey(_ notification: Notification) {
        content.showsShortcutHints = false
    }

    /// Closing the main window hides it; sessions keep running and the Dock icon brings it back.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        sessions.setWindowVisible(false)
        return false
    }

    // MARK: Opening

    static func info(for resolved: ResolvedConnection, path: [String]) -> SessionInfo {
        let c = resolved.connection
        return SessionInfo(connectionID: c.id, name: c.name, host: c.host, port: resolved.port, folderPath: path,
                           environmentTag: c.environmentTag, inputMode: Preferences.effectiveKeyboardMode(for: resolved),
                           dynamicResolution: resolved.dynamicResolution)
    }

    /// Opens a connection: Mac entries go to Screen Sharing, an open RDP connection gets focus, a new one
    /// gets a tab (asking for a password first when the Keychain has none).
    func openConnection(_ id: UUID) {
        guard let resolved = store.resolve(id) else { return }
        if resolved.connection.kind == .screenSharing {
            openInScreenSharing(resolved)
            return
        }
        if sessions.tab(for: id) != nil {
            sessions.select(id)
            return
        }
        let stored: String?
        do {
            stored = try store.credentials.password(for: id)
        } catch {
            Alerts.showError(error, title: "Couldn't read the saved password", in: window)
            return
        }
        if let stored, !resolved.username.isEmpty {
            startSession(resolved, username: resolved.username, password: stored)
        } else if !promptsForMissingCredentials {
            // No prompt (e2e harness): a missing password fails the tab instead of trying an empty one.
            startSession(resolved, username: resolved.username, password: stored ?? "", requiresPassword: true)
        } else {
            promptForCredentials(resolved, storedPassword: stored)
        }
    }

    private func startSession(_ resolved: ResolvedConnection, username: String, password: String,
                              requiresPassword: Bool = false) {
        let path = TreeQueries.ancestors(of: resolved.connection.id, in: store.root)?.map(\.name) ?? []
        let launch = SessionLaunch(resolved: resolved, username: username, password: password,
                                   viewOnly: viewOnlyConnectionIDs.contains(resolved.connection.id),
                                   requiresPassword: requiresPassword)
        let knownHosts = self.knownHosts
        let tab = SessionViewController(info: Self.info(for: resolved, path: path), launch: launch,
                                        makeBackend: { RDPSessionBackend(configuration: $0, knownHosts: knownHosts) })
        tab.onLocalAction = { [weak self] action in self?.perform(action) }
        tab.onCloseRequested = { [weak self] id in self?.closeTab(id) }
        tab.onEditConnection = { [weak self] id in self?.sidebarEdit(id) }
        tab.onCertificate = { [weak self] tab, certificate, trust in
            self?.handleCertificate(certificate, trust: trust, for: tab)
        }
        onSessionCreated?(tab)
        sessions.add(tab)
    }

    /// A first connection shows a short notice with the remembered fingerprint. A changed certificate was
    /// refused by the session; the user decides whether to trust the new one and reconnect.
    private func handleCertificate(_ certificate: CertificateInfo, trust: CertificateTrust, for tab: SessionViewController) {
        switch trust {
        case .trusted, .acceptedForSession:
            break
        case .trustedOnFirstUse:
            showToast(title: "New server certificate remembered for \(tab.info.name)",
                      detail: "SHA-256 " + certificate.fingerprint.prefix(23) + "…", symbol: "lock.shield", tint: .systemGreen)
        case .rejectedStoreUnavailable:
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Couldn't check the server certificate"
            alert.informativeText = "RemoteMac could not read its list of known server certificates, "
                + "so it refused to connect to \(tab.info.name)."
            if let window { alert.beginSheetModal(for: window) }
        case .rejectedChanged(let previous):
            guard let window else { return }
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "The certificate of \(tab.info.name) has changed"
            alert.informativeText = "The server presented a different certificate than the one remembered, so RemoteMac "
                + "did not connect. This happens after a server is reinstalled or its certificate is renewed, but it can "
                + "also mean someone is intercepting the connection. Only continue if you expected this change.\n\n"
                + "Remembered: \(previous)\nPresented: \(certificate.fingerprint)"
            alert.addButton(withTitle: "Don't Connect")
            alert.addButton(withTitle: "Trust New Certificate")
            alert.beginSheetModal(for: window) { [weak self, weak tab] response in
                guard let self, let tab, response == .alertSecondButtonReturn else { return }
                let endpoint = tab.endpointForTrust
                do {
                    try self.knownHosts.trust(certificate, host: endpoint.host, port: endpoint.port)
                    tab.retry()
                } catch {
                    Alerts.showError(error, title: "Couldn't remember the new certificate", in: self.window)
                }
            }
        }
    }

    private func promptForCredentials(_ resolved: ResolvedConnection, storedPassword: String?) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Connect to \(resolved.connection.name)"
        alert.informativeText = "Enter the credentials for \(resolved.connection.host)."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")

        let usernameField = NSTextField(string: resolved.username)
        usernameField.placeholderString = "Username"
        let passwordField = NSSecureTextField(string: storedPassword ?? "")
        passwordField.placeholderString = "Password"
        let save = NSButton(checkboxWithTitle: "Save password in macOS Keychain", target: nil, action: nil)
        save.state = .on
        let stack = NSStackView(views: [usernameField, passwordField, save])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: 84)
        usernameField.widthAnchor.constraint(equalToConstant: 260).isActive = true
        passwordField.widthAnchor.constraint(equalToConstant: 260).isActive = true
        alert.accessoryView = stack
        alert.window.initialFirstResponder = resolved.username.isEmpty ? usernameField : passwordField

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let username = usernameField.stringValue.trimmingCharacters(in: .whitespaces)
            let password = passwordField.stringValue
            if save.state == .on && !password.isEmpty {
                do { try self.store.credentials.setPassword(password, for: resolved.connection.id) } catch {
                    Alerts.showError(error, title: "Couldn't save the password in the Keychain", in: self.window)
                }
            }
            self.startSession(resolved, username: username, password: password)
        }
    }

    private func openInScreenSharing(_ resolved: ResolvedConnection) {
        let username = resolved.username.isEmpty ? nil : resolved.username
        let url = ScreenSharingURL.make(host: resolved.connection.host, username: username)
        guard NSWorkspace.shared.open(url) else {
            let alert = NSAlert()
            alert.messageText = "Couldn't open Screen Sharing"
            alert.informativeText = "macOS could not open \(url.absoluteString)."
            if let window { alert.beginSheetModal(for: window) }
            return
        }
        appLog.info("Opened Screen Sharing for a Mac entry")
        showToast(title: "Opened in Screen Sharing", detail: "\(url.absoluteString) · its own window")
    }

    func closeTab(_ id: UUID) {
        sessions.close(id)
    }

    func closeActiveTab() {
        if let id = sessions.activeID { closeTab(id) }
    }

    // MARK: Local actions

    func perform(_ action: LocalAction) {
        switch action {
        case .quit: NSApp.terminate(nil)
        case .hide: NSApp.hide(nil)
        case .minimize: window?.miniaturize(nil)
        case .closeTab: closeActiveTab()
        case .quickSwitch: toggleQuickSwitch()
        case .selectTab(let number): sessions.selectTab(number: number)
        case .nextTab: sessions.selectNext()
        case .previousTab: sessions.selectPrevious()
        case .toggleFullScreen: window?.toggleFullScreen(nil)
        }
    }

    // MARK: Quick switch

    var isQuickSwitchVisible: Bool { palette != nil }

    func toggleQuickSwitch() {
        if palette != nil { dismissQuickSwitch(); return }
        guard let window, let host = window.contentView else { return }
        window.makeKeyAndOrderFront(nil)
        let view = QuickSwitchView()
        view.provider = { [weak self] in
            guard let self else { return [] }
            return self.store.allConnections.map { entry in
                let index = self.sessions.index(of: entry.connection.id)
                return QuickSwitchEntry(entry: entry, state: self.sessions.state(for: entry.connection.id),
                                        tabNumber: index.map { $0 + 1 }, isOpen: index != nil)
            }
        }
        view.onDismiss = { [weak self] in self?.dismissQuickSwitch() }
        view.onChoose = { [weak self] id in
            self?.dismissQuickSwitch()
            self?.openConnection(id)
        }
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.topAnchor.constraint(equalTo: host.topAnchor),
            view.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        palette = view
        view.present()
    }

    func dismissQuickSwitch() {
        palette?.removeFromSuperview()
        palette = nil
        sessions.active?.focusSessionView()
    }

    // MARK: Toast

    private func showToast(title: String, detail: String, symbol: String = "arrow.up.forward.app", tint: NSColor = .systemPurple) {
        guard let host = window?.contentView else { return }
        toast?.removeFromSuperview()
        let view = ToastView(title: title, detail: detail, symbol: symbol, tint: tint)
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: content.view.centerXAnchor),
            view.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -48),
        ])
        toast = view
        view.show(for: 3.8)
    }

    // MARK: Sheets

    private func presentSheet<V: View>(_ root: V) -> NSViewController {
        let controller = NSHostingController(rootView: root)
        split.presentAsSheet(controller)
        return controller
    }

    private func dismissSheet(_ controller: NSViewController?) {
        guard let controller else { return }
        split.dismiss(controller)
    }

    func showEditor(_ mode: ConnectionEditorModel.Mode) {
        dismissQuickSwitch()
        let model = ConnectionEditorModel(mode: mode, store: store)
        weak var sheet: NSViewController?
        sheet = presentSheet(ConnectionEditorView(model: model) { [weak self] savedID in
            self?.dismissSheet(sheet)
            if let savedID { self?.sidebar.select(savedID) }
        })
    }

    func showImport(urls: [URL] = []) {
        dismissQuickSwitch()
        window?.makeKeyAndOrderFront(nil)
        let model = ImportModel()
        weak var sheet: NSViewController?
        let view = ImportView(model: model, existingRoot: { [weak self] in self?.store.root ?? [] },
                              window: { [weak self] in self?.window }) { [weak self] result in
            guard let self else { return }
            guard let result else { self.dismissSheet(sheet); return }
            do {
                let outcome = try result.apply(to: self.store) { ids in ids.forEach { self.sessions.close($0) } }
                self.dismissSheet(sheet)
                let detail = outcome.passwordFailures > 0
                    ? "\(outcome.passwordFailures) password\(outcome.passwordFailures == 1 ? "" : "s") could not be saved to or removed from the Keychain"
                    : (outcome.passwordsSaved > 0 ? "\(outcome.passwordsSaved) password\(outcome.passwordsSaved == 1 ? "" : "s") saved in your Keychain" : "No passwords saved")
                self.showToast(title: "Imported \(outcome.imported) connection\(outcome.imported == 1 ? "" : "s")", detail: detail)
            } catch {
                Alerts.showError(error, title: "Import failed", in: sheet?.view.window ?? self.window)
            }
        }
        sheet = presentSheet(view)
        if !urls.isEmpty { model.load(urls) }
    }

    func showExport(folderID: UUID?) {
        dismissQuickSwitch()
        let model = ExportModel(store: store, preselectedFolder: folderID)
        weak var sheet: NSViewController?
        sheet = presentSheet(ExportView(model: model) { [weak self] url in
            self?.dismissSheet(sheet)
            if let url { self?.showToast(title: "Exported connections", detail: url.lastPathComponent) }
        })
    }

    // MARK: Store helpers

    private func mutate(_ title: String, _ change: () throws -> Void) {
        do {
            try change()
            try store.save()
        } catch {
            Alerts.showError(error, title: title, in: window)
        }
    }

    // MARK: Menu-facing commands

    var selectedNodeID: UUID? { sidebar.selectedNodeID }
    var selectedFolderID: UUID? { sidebar.selectedFolderID }

    func focusFilter() { sidebar.focusFilter() }

    func toggleSidebar() { split.toggleSidebar(nil) }

    // MARK: SidebarDelegate

    func sidebarOpen(_ connectionID: UUID) { openConnection(connectionID) }

    func sidebarEdit(_ nodeID: UUID) {
        switch store.node(nodeID) {
        case .connection?: showEditor(.editConnection(nodeID))
        case .folder?: showEditor(.editFolder(nodeID))
        case nil: break
        }
    }

    func sidebarDuplicate(_ nodeID: UUID) {
        guard let node = store.node(nodeID), let location = TreeQueries.location(of: nodeID, in: store.root) else { return }
        var mapping: [UUID: UUID] = [:]
        var copy = TreeQueries.reassigningIDs(node, mapping: &mapping)
        switch copy {
        case .connection(var c): c.name += " copy"; copy = .connection(c)
        case .folder(var f, let children): f.name += " copy"; copy = .folder(f, children: children)
        }
        mutate("Couldn't duplicate") {
            try store.add(copy, to: location.parent, at: location.index + 1)
            for (old, new) in mapping {
                if let password = try store.credentials.password(for: old) {
                    try store.credentials.setPassword(password, for: new)
                }
            }
        }
        sidebar.select(copy.id)
    }

    func sidebarDelete(_ nodeID: UUID) {
        guard let node = store.node(nodeID), let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete “\(node.name)”?"
        let ids = TreeQueries.connectionIDs(in: node)
        if case .folder = node {
            alert.informativeText = ids.isEmpty
                ? "The folder is empty."
                : "This also deletes the \(ids.count) connection\(ids.count == 1 ? "" : "s") inside and their saved passwords."
        } else {
            alert.informativeText = "Its saved password is removed from the Keychain."
        }
        let open = ids.filter { sessions.tab(for: $0) != nil }
        if !open.isEmpty { alert.informativeText += " \(open.count) open session\(open.count == 1 ? " is" : "s are") closed." }
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            open.forEach { self.sessions.close($0) }
            self.mutate("Couldn't delete") { try self.store.delete(nodeID) }
        }
    }

    func sidebarNewConnection(in folderID: UUID?) { showEditor(.newConnection(parent: folderID)) }
    func sidebarNewFolder(in folderID: UUID?) { showEditor(.newFolder(parent: folderID)) }
    func sidebarExport(folderID: UUID?) { showExport(folderID: folderID) }

    func sidebarMove(_ nodeID: UUID, to parent: UUID?, at index: Int?) {
        mutate("Couldn't move") { try store.move(nodeID, to: parent, at: index) }
    }

    func sidebarSetExpanded(_ folderID: UUID, expanded: Bool) {
        guard var folder = store.folder(folderID) else { return }
        folder.isExpanded = expanded
        mutate("Couldn't save the folder state") { try store.update(folder) }
    }
}

/// "Opened in Screen Sharing"-style transient notice.
final class ToastView: NSVisualEffectView {
    init(title: String, detail: String, symbol: String, tint: NSColor) {
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: NSImage.symbol(symbol, size: 16) ?? NSImage())
        icon.contentTintColor = tint
        let titleLabel = NSTextField.label(title, size: 13, weight: .semibold)
        let detailLabel = NSTextField.label(detail, size: 11, color: .secondaryLabelColor)
        let texts = NSStackView(views: [titleLabel, detailLabel])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        let row = NSStackView(views: [icon, texts])
        row.spacing = 10
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(title). \(detail)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(for seconds: TimeInterval) {
        alphaValue = 0
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; animator().alphaValue = 1 }
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: accessibilityLabel() ?? "", .priority: NSAccessibilityPriorityLevel.high.rawValue])
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; self.animator().alphaValue = 0 }) {
                self.removeFromSuperview()
            }
        }
    }
}
