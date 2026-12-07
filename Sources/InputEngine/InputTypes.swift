// Public value types of the InputEngine module. See docs/architecture.md ("InputEngine").

/// A key as the remote Windows session understands it.
public enum WindowsKey: Equatable, Hashable, Sendable {
    /// RDP scancode (set 1) and the extended flag for E0-prefixed keys.
    case scancode(UInt16, extended: Bool)
}

/// Modifier state of one Mac key event, with left and right keys kept apart.
public struct MacModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let leftCommand = MacModifiers(rawValue: 1 << 0)
    public static let rightCommand = MacModifiers(rawValue: 1 << 1)
    public static let leftOption = MacModifiers(rawValue: 1 << 2)
    public static let rightOption = MacModifiers(rawValue: 1 << 3)
    public static let leftControl = MacModifiers(rawValue: 1 << 4)
    public static let rightControl = MacModifiers(rawValue: 1 << 5)
    public static let leftShift = MacModifiers(rawValue: 1 << 6)
    public static let rightShift = MacModifiers(rawValue: 1 << 7)
    public static let capsLock = MacModifiers(rawValue: 1 << 8)
    public static let function = MacModifiers(rawValue: 1 << 9)
}

/// Per-connection keyboard mode.
public enum KeyboardInputMode: String, Codable, CaseIterable, Sendable {
    /// Shortcuts and non-printable keys as scancodes; IME text as Unicode
    /// (or as a scancode when it is exactly what the pressed US-layout key types).
    case auto
    /// Everything as scancodes. The Mac IME is bypassed.
    case scancode
    /// Printable text as Unicode; shortcuts and non-printable keys still as scancodes.
    case unicode
}

/// One physical key event from AppKit, reduced to plain data (no NSEvent).
///
/// Modifier keys arrive as `flagsChanged` events: `keyCode` is the modifier's key code,
/// `isDown` says whether that modifier is now pressed, and `modifiers` is the state after the change.
/// For Caps Lock, each event is one physical press (one toggle).
public struct MacKeyEvent: Equatable, Hashable, Sendable {
    public var keyCode: UInt16
    public var isDown: Bool
    public var modifiers: MacModifiers
    public var characters: String?
    public var charactersIgnoringModifiers: String?
    public var isRepeat: Bool

    public init(
        keyCode: UInt16,
        isDown: Bool,
        modifiers: MacModifiers = [],
        characters: String? = nil,
        charactersIgnoringModifiers: String? = nil,
        isRepeat: Bool = false
    ) {
        self.keyCode = keyCode
        self.isDown = isDown
        self.modifiers = modifiers
        self.characters = characters
        self.charactersIgnoringModifiers = charactersIgnoringModifiers
        self.isRepeat = isRepeat
    }
}

/// What the session must send, in order.
public enum RemoteInput: Equatable, Hashable, Sendable {
    case key(WindowsKey, down: Bool)
    /// One UTF-16 code unit (TS_UNICODE_KEYBOARD_EVENT).
    case unicode(UInt16, down: Bool)
}

/// What the app must do locally instead of forwarding the key to the remote.
public enum LocalAction: Equatable, Hashable, Sendable {
    case quit
    case hide
    case minimize
    case closeTab
    case quickSwitch
    /// 1-based tab index (⌘1 … ⌘9).
    case selectTab(Int)
    case nextTab
    case previousTab
    case toggleFullScreen
}

/// The translator's answer for one physical key event.
public enum KeyDecision: Equatable, Sendable {
    /// Send these inputs to the remote, in order.
    case forward([RemoteInput])
    /// Perform this action locally; nothing goes to the remote.
    case local(LocalAction)
    /// Nothing to send for this event. On a key-down, pass the event to the text input
    /// system (`interpretKeyEvents`): its text then arrives through `commitText` / `updateMarkedText`.
    case ignore
}
