import AppKit
import RDPSession

/// Right-hand side of the main window: tab bar, the session area, and the status bar. Every open session's
/// view stays attached (hidden when inactive) so switching tabs re-shows an existing layer instead of
/// rebuilding it; hidden sessions do not present frames.
final class ContentViewController: NSViewController {
    private let sessions: SessionManager
    private let tabBar = TabBarView()
    private let statusBar = StatusBarView()
    private let container = NSView()
    private let emptyState = NSStackView()
    private var shownTab: SessionViewController?
    private var lastActiveState: SessionState?

    var onOpenQuickSwitch: (() -> Void)?
    var onCloseTab: ((UUID) -> Void)?

    init(sessions: SessionManager) {
        self.sessions = sessions
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        buildEmptyState()

        root.addSubview(tabBar)
        root.addSubview(container)
        root.addSubview(statusBar)
        container.addSubview(emptyState)
        NSLayoutConstraint.activate([
            tabBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabBar.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            tabBar.heightAnchor.constraint(equalToConstant: TabBarView.height),
            container.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            container.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: StatusBarView.height),
            emptyState.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        view = root

        tabBar.onSelect = { [weak self] id in self?.sessions.select(id) }
        tabBar.onClose = { [weak self] id in self?.onCloseTab?(id) }
        tabBar.onNew = { [weak self] in self?.onOpenQuickSwitch?() }
        NotificationCenter.default.addObserver(self, selector: #selector(sessionsChanged),
                                               name: SessionManager.didChange, object: sessions)
        refresh()
    }

    private func buildEmptyState() {
        let icon = NSImageView(image: NSImage.symbol("display.2", size: 40, weight: .light) ?? NSImage())
        icon.contentTintColor = .tertiaryLabelColor
        let title = NSTextField.label("No open sessions", size: 17, weight: .semibold, color: .secondaryLabelColor)
        let hint = NSTextField.label("Pick a connection in the sidebar or press ⌘K.", size: 12, color: .tertiaryLabelColor)
        emptyState.setViews([icon, title, hint], in: .center)
        emptyState.orientation = .vertical
        emptyState.spacing = 8
        emptyState.translatesAutoresizingMaskIntoConstraints = false
    }

    var showsShortcutHints: Bool {
        get { tabBar.showsShortcutHints }
        set { tabBar.showsShortcutHints = newValue }
    }

    @objc private func sessionsChanged() {
        refresh()
    }

    private func refresh() {
        detachClosedTabs()
        tabBar.update(tabs: sessions.tabs.map { tab in
            TabDescriptor(id: tab.info.connectionID, title: tab.info.name, environmentTag: tab.info.environmentTag,
                          state: tab.state, tooltip: tab.info.subtitle)
        }, activeID: sessions.activeID)

        let active = sessions.active
        if active !== shownTab {
            show(active)
            lastActiveState = active?.state
        } else if let active, active.state != lastActiveState {
            lastActiveState = active.state
            if active.state == .connected { active.focusSessionView() }
        }
        statusBar.update(info: active?.info, state: active?.state, stats: active?.stats)
    }

    private func show(_ tab: SessionViewController?) {
        shownTab?.view.isHidden = true
        shownTab = tab
        emptyState.isHidden = tab != nil
        guard let tab else { return }
        if tab.parent !== self {
            addChild(tab)
            tab.view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(tab.view)
            NSLayoutConstraint.activate([
                tab.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                tab.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                tab.view.topAnchor.constraint(equalTo: container.topAnchor),
                tab.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
            container.layoutSubtreeIfNeeded()
        }
        tab.view.isHidden = false
        tab.startIfNeeded()
        tab.focusSessionView()
    }

    /// Removes the views of tabs that are no longer open.
    private func detachClosedTabs() {
        let open = Set(sessions.tabs.map(ObjectIdentifier.init))
        for case let child as SessionViewController in children where !open.contains(ObjectIdentifier(child)) {
            if child === shownTab { shownTab = nil }
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
    }
}
