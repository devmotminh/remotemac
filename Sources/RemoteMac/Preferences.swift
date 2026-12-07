import ConnectionKit
import Foundation
import InputEngine

/// App-wide settings stored in UserDefaults, plus launch-argument overrides used for testing.
enum Preferences {
    static let didChange = Notification.Name("Preferences.didChange")

    private enum Key {
        static let confirmQuit = "ConfirmQuitWithOpenSessions"
        static let defaultKeyboardMode = "DefaultKeyboardMode"
        /// Launch argument `-RemoteMacStorePath <path>`: use another connections file (UI tests, demos).
        static let storePath = "RemoteMacStorePath"
        /// Launch argument `-RemoteMacKeychainService <name>`: use another Keychain service.
        static let keychainService = "RemoteMacKeychainService"
    }

    private static var defaults: UserDefaults { .standard }

    /// When set (end-to-end test runs), settings live in this property list instead of the user's defaults.
    private static var settingsFile: URL?
    private static var fileValues: [String: Any] = [:]

    static func registerDefaults() {
        defaults.register(defaults: [
            Key.confirmQuit: true,
            Key.defaultKeyboardMode: KeyboardInputMode.auto.rawValue,
        ])
    }

    /// Keeps settings in `url` (a property list, created on first change) instead of UserDefaults;
    /// nil goes back to UserDefaults.
    static func useSettingsFile(_ url: URL?) {
        settingsFile = url
        fileValues = url.flatMap { NSDictionary(contentsOf: $0) as? [String: Any] } ?? [:]
    }

    /// Ask before quitting while sessions are open.
    static var confirmQuitWithOpenSessions: Bool {
        get { (value(forKey: Key.confirmQuit) as? Bool) ?? true }
        set { setValue(newValue, forKey: Key.confirmQuit) }
    }

    /// Keyboard mode used when neither the connection nor any of its folders sets one.
    static var defaultKeyboardMode: KeyboardInputMode {
        get { (value(forKey: Key.defaultKeyboardMode) as? String).flatMap(KeyboardInputMode.init(rawValue:)) ?? .auto }
        set { setValue(newValue.rawValue, forKey: Key.defaultKeyboardMode) }
    }

    private static func value(forKey key: String) -> Any? {
        settingsFile == nil ? defaults.object(forKey: key) : fileValues[key]
    }

    private static func setValue(_ value: Any, forKey key: String) {
        if let settingsFile {
            fileValues[key] = value
            do {
                let data = try PropertyListSerialization.data(fromPropertyList: fileValues, format: .xml, options: 0)
                try data.write(to: settingsFile, options: .atomic)
            } catch {
                appLog.error("Saving settings failed: \(error.localizedDescription, privacy: .public)")
            }
        } else {
            defaults.set(value, forKey: key)
        }
        notify()
    }

    static var storeURL: URL {
        if let path = defaults.string(forKey: Key.storePath), !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("RemoteMac", isDirectory: true).appendingPathComponent("connections.json")
    }

    static var keychainService: String {
        if let service = defaults.string(forKey: Key.keychainService), !service.isEmpty { return service }
        return KeychainCredentialStore.defaultService
    }

    /// The keyboard mode a session uses: the connection's or a folder's setting, else the app default.
    static func effectiveKeyboardMode(for resolved: ResolvedConnection) -> KeyboardInputMode {
        let explicit = resolved.connection.settings.inputMode != nil || resolved.inheritedFields.contains("inputMode")
        if explicit, let mode = KeyboardInputMode(rawValue: resolved.inputMode) { return mode }
        return defaultKeyboardMode
    }

    private static func notify() {
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}

extension KeyboardInputMode {
    var displayName: String {
        switch self {
        case .auto: return "Auto (hybrid)"
        case .scancode: return "Scancode"
        case .unicode: return "Unicode"
        }
    }

    var shortName: String {
        switch self {
        case .auto: return "Auto"
        case .scancode: return "Scancode"
        case .unicode: return "Unicode"
        }
    }

    var explanation: String {
        switch self {
        case .auto:
            return "Shortcuts and plain keys go as scancodes; composed text (Vietnamese, accents) goes as Unicode. Decided per keystroke."
        case .scancode:
            return "Every key goes as a physical scancode and the Mac input method is bypassed. Use for games or apps that read raw keys."
        case .unicode:
            return "Printable text always goes as Unicode characters; shortcuts and non-printable keys still go as scancodes."
        }
    }
}
