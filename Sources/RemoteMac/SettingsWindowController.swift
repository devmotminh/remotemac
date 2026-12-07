import AppKit
import InputEngine
import SwiftUI

/// Settings (⌘,): General and Keyboard tabs in a toolbar-style preferences window.
final class SettingsWindowController: NSWindowController {
    convenience init(storeURL: URL) {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        let general = NSHostingController(rootView: GeneralSettingsView(storeURL: storeURL))
        general.title = "General"
        let keyboard = NSHostingController(rootView: KeyboardSettingsView())
        keyboard.title = "Keyboard"
        // Each tab sizes the window to its SwiftUI content.
        general.sizingOptions = [.preferredContentSize]
        keyboard.sizingOptions = [.preferredContentSize]
        for (controller, symbol) in [(general as NSViewController, "gearshape"), (keyboard, "keyboard")] {
            let item = NSTabViewItem(viewController: controller)
            item.label = controller.title ?? ""
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: controller.title)
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.title = "Settings"
        window.toolbarStyle = .preference
        self.init(window: window)
        window.center()
        window.setFrameAutosaveName("SettingsWindow")
    }

    /// Opens the window on a given tab: 0 General, 1 Keyboard.
    func show(tab: Int) {
        (window?.contentViewController as? NSTabViewController)?.selectedTabViewItemIndex = tab
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// Observable wrapper so SwiftUI settings views stay in sync with `Preferences`.
@MainActor
final class PreferencesModel: ObservableObject {
    @Published var confirmQuit: Bool {
        didSet { if confirmQuit != Preferences.confirmQuitWithOpenSessions { Preferences.confirmQuitWithOpenSessions = confirmQuit } }
    }
    @Published var defaultMode: KeyboardInputMode {
        didSet { if defaultMode != Preferences.defaultKeyboardMode { Preferences.defaultKeyboardMode = defaultMode } }
    }
    private var observer: NSObjectProtocol?

    init() {
        confirmQuit = Preferences.confirmQuitWithOpenSessions
        defaultMode = Preferences.defaultKeyboardMode
        observer = NotificationCenter.default.addObserver(forName: Preferences.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.confirmQuit != Preferences.confirmQuitWithOpenSessions { self.confirmQuit = Preferences.confirmQuitWithOpenSessions }
                if self.defaultMode != Preferences.defaultKeyboardMode { self.defaultMode = Preferences.defaultKeyboardMode }
            }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

struct GeneralSettingsView: View {
    let storeURL: URL
    @StateObject private var prefs = PreferencesModel()

    var body: some View {
        Form {
            Section {
                Toggle("Ask before quitting while sessions are open", isOn: $prefs.confirmQuit)
                Text("Quitting disconnects every session; Windows sessions keep running on the servers.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Connections file") {
                HStack {
                    Text(storeURL.path).font(.caption.monospaced()).textSelection(.enabled).lineLimit(2)
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([storeURL]) }
                }
                Text("Passwords are kept in the macOS Keychain, never in this file.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 260)
    }
}

struct KeyboardSettingsView: View {
    @StateObject private var prefs = PreferencesModel()

    private struct Mapping: Identifiable {
        let id = UUID()
        let mac: String
        let windows: String
        let note: String
    }

    private let sent: [Mapping] = [
        .init(mac: "⌘ C", windows: "Ctrl C", note: "Copy"),
        .init(mac: "⌘ V", windows: "Ctrl V", note: "Paste"),
        .init(mac: "⌘ X", windows: "Ctrl X", note: "Cut"),
        .init(mac: "⌘ Z", windows: "Ctrl Z", note: "Undo"),
        .init(mac: "⌘ ⇧ Z", windows: "Ctrl Y", note: "Redo (Windows style)"),
        .init(mac: "⌘ A", windows: "Ctrl A", note: "Select all"),
        .init(mac: "⌘ S", windows: "Ctrl S", note: "Save"),
        .init(mac: "⌘ F", windows: "Ctrl F", note: "Find"),
        .init(mac: "⌘ W", windows: "Ctrl W", note: "Close remote tab / document"),
        .init(mac: "⌥ Option", windows: "Alt", note: "Menus, Alt+F4, accelerators"),
        .init(mac: "⌥ Tab", windows: "Alt Tab", note: "Switch Windows apps"),
        .init(mac: "Right ⌘", windows: "⊞ Win", note: "Start menu, Win+R, Win+E"),
        .init(mac: "Other ⌘ + key", windows: "Ctrl + key", note: "e.g. ⌘T, ⌘N, ⌘R"),
    ]

    private let local: [Mapping] = [
        .init(mac: "⌘ Q", windows: "local", note: "Quit RemoteMac — asks first when sessions are open"),
        .init(mac: "⌘ H", windows: "local", note: "Hide RemoteMac"),
        .init(mac: "⌘ M", windows: "local", note: "Minimize window"),
    ]

    private let app: [Mapping] = [
        .init(mac: "⌘ 1 … 9", windows: "local", note: "Jump to session tab 1–9"),
        .init(mac: "⌃ Tab", windows: "local", note: "Next tab (⌃⇧Tab previous)"),
        .init(mac: "⌘ K", windows: "local", note: "Quick switch"),
        .init(mac: "⌘ ⇧ W", windows: "local", note: "Close session tab"),
        .init(mac: "⌃ ⌘ F", windows: "local", note: "Enter or exit full screen"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Default keyboard mode").font(.headline)
                    Picker("Default keyboard mode", selection: $prefs.defaultMode) {
                        ForEach(KeyboardInputMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 360)
                    Text(prefs.defaultMode.explanation + " Each connection or folder can override this.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }

                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "star.fill").foregroundStyle(.yellow)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Vietnamese typing").font(.headline)
                        Text("Auto mode sends composed Vietnamese text (Telex or VNI through the macOS input sources) as Unicode while shortcuts stay scancodes — no mode switch needed.")
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Example: typing vieejt arrives as việt (Unicode) · ⌘C arrives as Ctrl C (scancode)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.08)))

                mappingGroup("Sent to Windows", sent)
                mappingGroup("Stays on this Mac", local)
                Toggle("Ask before quitting with ⌘Q while sessions are open", isOn: $prefs.confirmQuit)
                    .padding(.leading, 4)
                mappingGroup("App shortcuts (not sent)", app)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Keys macOS keeps").font(.headline)
                    Text("⌘Tab, ⌘Space and Mission Control keys always go to macOS. Use ⌥Tab for Alt+Tab inside Windows, and Right ⌘ for the Windows key.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Mac connections").font(.headline)
                    Text("These settings apply to Windows (RDP) sessions only. Mac connections open in Screen Sharing, which handles its own keyboard.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)
        }
        .frame(width: 600, height: 620)
    }

    private func mappingGroup(_ title: String, _ rows: [Mapping]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                ForEach(rows) { row in
                    GridRow {
                        Text(row.mac).font(.body.monospaced()).frame(minWidth: 120, alignment: .leading)
                        if row.windows == "local" {
                            Text("local").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        } else {
                            Text("→ \(row.windows)").font(.body.monospaced()).foregroundStyle(Color.accentColor)
                        }
                        Text(row.note).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        }
    }
}
