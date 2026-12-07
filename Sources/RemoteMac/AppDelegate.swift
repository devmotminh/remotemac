import AppKit
import ConnectionKit

/// Delivers key-up events that AppKit drops while ⌘ is held, so the remote never keeps a key pressed.
@objc(RemoteMacApplication)
final class RemoteMacApplication: NSApplication {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyUp, event.modifierFlags.contains(.command),
           let view = keyWindow?.firstResponder as? SessionView, view.acceptsInput {
            view.keyUp(with: event)
            return
        }
        super.sendEvent(event)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var store: ConnectionStore!
    private let sessions = SessionManager()
    private var mainWindow: MainWindowController!
    private var settings: SettingsWindowController?
    private var pendingOpenURLs: [URL] = []
    /// Present only when launched with `--e2e` by the end-to-end harness.
    private var e2e: E2EHarness?
    private var skipQuitConfirmation = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        e2e = E2EHarness.fromProcessArguments()
        Preferences.registerDefaults()
        NSApp.mainMenu = MainMenu.build(target: self)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let e2eStore = e2e?.prepareStore()
        let url = e2eStore?.storeURL ?? Preferences.storeURL
        store = ConnectionStore(fileURL: url, credentials: e2eStore?.credentials
                                ?? KeychainCredentialStore(service: Preferences.keychainService))
        do {
            try store.load()
        } catch {
            appLog.error("Loading the connections file failed: \(error.localizedDescription, privacy: .public)")
            presentLoadFailure(error, url: url)
        }
        mainWindow = MainWindowController(store: store, sessions: sessions, knownHosts: e2eStore?.knownHosts ?? .shared)
        mainWindow.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        e2e?.attach(to: mainWindow) { [weak self] in
            self?.skipQuitConfirmation = true
            NSApp.terminate(nil)
        }
        if !pendingOpenURLs.isEmpty {
            mainWindow.showImport(urls: pendingOpenURLs)
            pendingOpenURLs = []
        }
    }

    /// A damaged file is never overwritten silently: it is moved aside before starting empty.
    private func presentLoadFailure(_ error: Error, url: URL) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "RemoteMac couldn't read its connections file"
        alert.informativeText = "\(error.localizedDescription)\n\nThe file will be renamed with a “.damaged” suffix and RemoteMac will start with an empty list."
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Quit")
        guard alert.runModal() == .alertFirstButtonReturn else { exit(1) }
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = url.deletingLastPathComponent().appendingPathComponent("connections.\(stamp).damaged.json")
        do { try FileManager.default.moveItem(at: url, to: backup) } catch {
            appLog.error("Moving the damaged file aside failed: \(error.localizedDescription, privacy: .public)")
            exit(1)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { mainWindow?.showWindow(nil) }
        return true
    }

    /// How long quitting waits for the sessions to disconnect.
    static let quitDisconnectTimeout: TimeInterval = 3

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let count = sessions.tabs.count
        guard count > 0 else { return .terminateNow }
        let needsConfirmation = Preferences.confirmQuitWithOpenSessions && !skipQuitConfirmation
        if needsConfirmation && !confirmQuit(sessionCount: count) { return .terminateCancel }
        return disconnectThenTerminate()
    }

    /// Quitting while sessions run: disconnect them all (never a log-off) and let the app exit only once
    /// they are down or the timeout passed. Exiting under live session threads would tear OpenSSL down
    /// beneath them, and the servers would see a dropped network instead of a disconnect.
    private func disconnectThenTerminate() -> NSApplication.TerminateReply {
        sessions.closeAll(waitingUpTo: Self.quitDisconnectTimeout) {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func confirmQuit(sessionCount count: Int) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Quit RemoteMac?"
        alert.informativeText = count == 1
            ? "1 session is open. Quitting disconnects it; the Windows session keeps running on the server."
            : "\(count) sessions are open. Quitting disconnects all of them; Windows sessions keep running on the servers."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        let response = alert.runModal()
        if alert.suppressionButton?.state == .on && response == .alertFirstButtonReturn {
            Preferences.confirmQuitWithOpenSessions = false
        }
        return response == .alertFirstButtonReturn
    }

    func applicationWillTerminate(_ notification: Notification) {
        sessions.closeAll()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let mainWindow else { pendingOpenURLs += urls; return }
        mainWindow.showImport(urls: urls)
    }

    // MARK: Menu actions

    @objc func showSettings(_ sender: Any?) { settingsController.show(tab: 0) }

    private var settingsController: SettingsWindowController {
        if let settings { return settings }
        let controller = SettingsWindowController(storeURL: store.fileURL)
        settings = controller
        return controller
    }

    @objc func newConnection(_ sender: Any?) { showMain(); mainWindow.sidebarNewConnection(in: mainWindow.selectedFolderID) }
    @objc func newFolder(_ sender: Any?) { showMain(); mainWindow.sidebarNewFolder(in: mainWindow.selectedFolderID) }
    @objc func importConnections(_ sender: Any?) { showMain(); mainWindow.showImport() }
    @objc func exportConnections(_ sender: Any?) { showMain(); mainWindow.showExport(folderID: mainWindow.selectedFolderID) }
    @objc func quickSwitch(_ sender: Any?) { showMain(); mainWindow.toggleQuickSwitch() }
    @objc func closeTab(_ sender: Any?) { mainWindow.closeActiveTab() }
    @objc func connectSelected(_ sender: Any?) { if let id = mainWindow.selectedNodeID { mainWindow.openConnection(id) } }
    @objc func editSelected(_ sender: Any?) { if let id = mainWindow.selectedNodeID { mainWindow.sidebarEdit(id) } }
    @objc func duplicateSelected(_ sender: Any?) { if let id = mainWindow.selectedNodeID { mainWindow.sidebarDuplicate(id) } }
    @objc func deleteSelected(_ sender: Any?) { if let id = mainWindow.selectedNodeID { mainWindow.sidebarDelete(id) } }
    @objc func filterConnections(_ sender: Any?) { showMain(); mainWindow.focusFilter() }
    @objc func toggleConnectionsSidebar(_ sender: Any?) { mainWindow.toggleSidebar() }
    @objc func selectNextTab(_ sender: Any?) { sessions.selectNext() }
    @objc func selectPreviousTab(_ sender: Any?) { sessions.selectPrevious() }
    @objc func selectTabByNumber(_ sender: NSMenuItem) { sessions.selectTab(number: sender.tag) }
    @objc func showMainWindow(_ sender: Any?) { showMain() }

    private func showMain() {
        mainWindow.showWindow(nil)
        mainWindow.window?.makeKeyAndOrderFront(nil)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(closeTab(_:)), #selector(selectNextTab(_:)), #selector(selectPreviousTab(_:)):
            return !sessions.tabs.isEmpty
        case #selector(selectTabByNumber(_:)):
            return item.tag <= sessions.tabs.count
        case #selector(connectSelected(_:)):
            guard let id = mainWindow?.selectedNodeID, let c = store.connection(id) else { return false }
            item.title = c.kind == .screenSharing ? "Open in Screen Sharing" : "Connect"
            return true
        case #selector(editSelected(_:)), #selector(duplicateSelected(_:)), #selector(deleteSelected(_:)):
            return mainWindow?.selectedNodeID != nil
        case #selector(exportConnections(_:)):
            return !(store?.root.isEmpty ?? true)
        default:
            return true
        }
    }
}
