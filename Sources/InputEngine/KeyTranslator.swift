/// Turns Mac key events and IME text into the RDP keyboard input a session must send.
///
/// Key map: left ⌘ → Ctrl, right ⌘ → Win, ⌥ → Alt, ⌃ → Ctrl, ⌘⇧Z → Ctrl+Y; every other
/// ⌘+key goes out as Ctrl+key. Modifiers are forwarded as soon as they are pressed (so
/// Ctrl-click and Shift-click work on the remote) and every remapped combo restores the
/// remote modifier state afterwards, so the remote never keeps a modifier the user released.
///
/// The translator is not thread-safe. Use one instance per session from one thread (the main thread).
public final class KeyTranslator {
    private let mode: KeyboardInputMode

    /// Modifier keys the remote currently has down because this translator pressed them.
    private var remoteModifiers: Set<WindowsKey> = []
    /// Non-modifier keys sent down, by Mac key code, so key-up releases exactly what key-down pressed.
    private var heldKeys: [UInt16: WindowsKey] = [:]
    /// Modifier flags of the most recent event.
    private var lastModifiers: MacModifiers = []
    /// The last key-down handed to the text input system, used to send its text as a scancode
    /// when the text is exactly what that key types on a US layout.
    private var textCandidate: (keyCode: UInt16, modifiers: MacModifiers)?
    /// True while the IME shows marked (in-progress) text.
    private var markedTextActive = false
    /// Set when a local action fires while Win is held: Windows opens the Start menu when Win
    /// is released with no other key in between, so the release gets a masking Ctrl tap.
    private var suppressWinTap = false

    public init(mode: KeyboardInputMode) {
        self.mode = mode
    }

    // MARK: - Physical key path

    /// Physical key path: modifiers, shortcuts, and non-printable keys.
    public func translate(_ event: MacKeyEvent) -> KeyDecision {
        if let flag = Self.modifierFlagsByKeyCode[event.keyCode] {
            return translateModifier(event, flag: flag)
        }
        lastModifiers = event.modifiers
        return event.isDown ? translateKeyDown(event) : translateKeyUp(event)
    }

    private func translateModifier(_ event: MacKeyEvent, flag: MacModifiers) -> KeyDecision {
        var modifiers = event.modifiers
        if flag == .capsLock {
            // Each Caps Lock event is one toggle; forward it as a tap so the remote toggles too.
            lastModifiers = modifiers
            return .forward(Self.tap(.capsLock))
        }
        if event.isDown {
            modifiers.insert(flag)
        } else {
            modifiers.remove(flag)
        }
        lastModifiers = modifiers
        let inputs = syncModifiers(to: Self.remoteModifiers(for: modifiers))
        return inputs.isEmpty ? .ignore : .forward(inputs)
    }

    private func translateKeyDown(_ event: MacKeyEvent) -> KeyDecision {
        let classes = ModifierClasses(event.modifiers)

        // Right ⌘ is the Windows key, so right-⌘ shortcuts reach the remote (Win+1…9, Win+M, …).
        // ⌘Q stays local on either side so quitting is never sent to Windows by accident.
        if let action = Self.localAction(keyCode: event.keyCode, classes: classes),
           action == .quit || !Self.isRightCommandOnly(event.modifiers) {
            textCandidate = nil
            if event.isRepeat && action != .nextTab && action != .previousTab {
                return .ignore
            }
            if remoteModifiers.contains(.leftWin) || remoteModifiers.contains(.rightWin) {
                suppressWinTap = true
            }
            return .local(action)
        }

        if event.isRepeat, let held = heldKeys[event.keyCode] {
            return .forward([.key(held, down: true)])
        }

        let scancode = ScancodeTable.key(forMacKeyCode: event.keyCode)
        let isShortcut = !classes.isDisjoint(with: [.command, .control, .option])
        if mode != .scancode && !isShortcut {
            let isText = scancode == nil || !ScancodeTable.nonPrintableKeyCodes.contains(event.keyCode)
            if isText {
                textCandidate = (event.keyCode, event.modifiers)
                return .ignore
            }
            if markedTextActive && Self.compositionKeyCodes.contains(event.keyCode) {
                // Let the IME edit, commit or cancel its marked text first.
                textCandidate = nil
                return .ignore
            }
        }
        textCandidate = nil

        guard var key = scancode else { return .ignore }
        var target = Self.remoteModifiers(for: event.modifiers)
        if event.keyCode == MacKeyCode.z, event.modifiers.contains(.leftCommand), classes == [.command, .shift] {
            // Redo: ⌘⇧Z becomes Ctrl+Y, so Shift is lifted for the duration of the key.
            key = .y
            target.subtract([.leftShift, .rightShift])
        }
        var inputs: [RemoteInput] = []
        if let previous = heldKeys[event.keyCode], previous != key {
            // A fresh key-down for a key still held under another mapping: release the old one.
            inputs.append(.key(previous, down: false))
        }
        inputs += syncModifiers(to: target)
        inputs.append(.key(key, down: true))
        heldKeys[event.keyCode] = key
        return .forward(inputs)
    }

    private func translateKeyUp(_ event: MacKeyEvent) -> KeyDecision {
        guard let held = heldKeys.removeValue(forKey: event.keyCode) else { return .ignore }
        var inputs: [RemoteInput] = [.key(held, down: false)]
        inputs += syncModifiers(to: Self.remoteModifiers(for: event.modifiers))
        return .forward(inputs)
    }

    // MARK: - Text path

    /// Text path, from NSTextInputClient.insertText (committed text, e.g. a composed Vietnamese word).
    ///
    /// `previousMarkedText` is the marked text the remote currently shows (already sent by
    /// `updateMarkedText`), or "" when nothing was marked.
    public func commitText(_ text: String, replacing previousMarkedText: String) -> [RemoteInput] {
        markedTextActive = false
        if previousMarkedText.isEmpty, mode == .auto, let inputs = scancodeForCandidate(text) {
            return inputs
        }
        return syncText(from: previousMarkedText, to: text)
    }

    /// Marked-text path, from NSTextInputClient.setMarkedText (in-progress composition).
    ///
    /// The remote shows marked text live: it is synced by Backspace × (Unicode scalars after
    /// the common prefix of `previous` and `text`), then the rest of `text` as Unicode.
    public func updateMarkedText(_ text: String, previous: String) -> [RemoteInput] {
        markedTextActive = !text.isEmpty
        textCandidate = nil
        return syncText(from: previous, to: text)
    }

    /// Sends a committed single character as the scancode of the key that produced it when the
    /// character is exactly what that key types on a US layout (Caps Lock makes letters differ).
    private func scancodeForCandidate(_ text: String) -> [RemoteInput]? {
        guard let candidate = textCandidate,
              text.count == 1, let character = text.first,
              !candidate.modifiers.contains(.capsLock) || !Self.isASCIILetter(character),
              let expected = ScancodeTable.usCharacter(
                  forMacKeyCode: candidate.keyCode,
                  shifted: !candidate.modifiers.isDisjoint(with: [.leftShift, .rightShift])
              ),
              expected == character,
              let key = ScancodeTable.key(forMacKeyCode: candidate.keyCode)
        else { return nil }
        textCandidate = nil
        return syncModifiers(to: Self.remoteModifiers(for: candidate.modifiers)) + Self.tap(key)
    }

    private func syncText(from old: String, to new: String) -> [RemoteInput] {
        let oldScalars = Array(old.unicodeScalars)
        let newScalars = Array(new.unicodeScalars)
        var prefix = 0
        while prefix < oldScalars.count, prefix < newScalars.count, oldScalars[prefix] == newScalars[prefix] {
            prefix += 1
        }
        var inputs: [RemoteInput] = []
        for _ in prefix..<oldScalars.count {
            inputs += Self.tap(.backspace)
        }
        inputs += encode(newScalars[prefix...])
        return inputs
    }

    /// Encodes text: as Unicode code units, except line breaks and tabs (always their keys) and,
    /// in scancode mode, every character a single US key types (with Shift synthesized).
    /// Characters no US key types fall back to Unicode even in scancode mode.
    private func encode(_ scalars: ArraySlice<Unicode.Scalar>) -> [RemoteInput] {
        var inputs: [RemoteInput] = []
        var touchedModifiers = false
        var previous: Unicode.Scalar?
        for scalar in scalars {
            defer { previous = scalar }
            if scalar == "\n" && previous == "\r" { continue }
            if let match = scancodeKey(for: scalar) {
                var target = Self.remoteModifiers(for: lastModifiers)
                target.subtract([.leftShift, .rightShift])
                if match.shifted { target.insert(.leftShift) }
                inputs += syncModifiers(to: target)
                inputs += Self.tap(match.key)
                touchedModifiers = true
                continue
            }
            for unit in String(scalar).utf16 {
                inputs.append(.unicode(unit, down: true))
                inputs.append(.unicode(unit, down: false))
            }
        }
        if touchedModifiers {
            inputs += syncModifiers(to: Self.remoteModifiers(for: lastModifiers))
        }
        return inputs
    }

    private func scancodeKey(for scalar: Unicode.Scalar) -> (key: WindowsKey, shifted: Bool)? {
        switch scalar {
        case "\r", "\n": return (.returnKey, false)
        case "\t": return (.tab, false)
        default: break
        }
        guard mode == .scancode,
              let usKey = ScancodeTable.usKey(for: scalar),
              let key = ScancodeTable.key(forMacKeyCode: usKey.macKeyCode)
        else { return nil }
        // Assumes the remote Caps Lock state matches the local one (the session syncs it).
        let capsInverts = lastModifiers.contains(.capsLock) && Self.isASCIILetter(Character(scalar))
        return (key, usKey.shifted != capsInverts)
    }

    // MARK: - Release

    /// Releases every key the translator believes is held (focus loss, tab switch).
    public func releaseAll() -> [RemoteInput] {
        var inputs: [RemoteInput] = []
        var released: Set<WindowsKey> = []
        for (_, key) in heldKeys.sorted(by: { $0.key < $1.key }) where released.insert(key).inserted {
            inputs.append(.key(key, down: false))
        }
        heldKeys.removeAll()
        if remoteModifiers.contains(.leftWin) || remoteModifiers.contains(.rightWin) {
            suppressWinTap = true
        }
        inputs += syncModifiers(to: [])
        suppressWinTap = false
        textCandidate = nil
        markedTextActive = false
        lastModifiers = lastModifiers.intersection(.capsLock)
        return inputs
    }

    // MARK: - Modifier synchronisation

    /// Brings the remote modifier keys to exactly `target`: releases first, then presses.
    private func syncModifiers(to target: Set<WindowsKey>) -> [RemoteInput] {
        var inputs: [RemoteInput] = []
        for key in Self.modifierOrder.reversed() where remoteModifiers.contains(key) && !target.contains(key) {
            if (key == .leftWin || key == .rightWin) && suppressWinTap {
                inputs += startMenuMask()
                suppressWinTap = false
            }
            inputs.append(.key(key, down: false))
            remoteModifiers.remove(key)
        }
        for key in Self.modifierOrder where target.contains(key) && !remoteModifiers.contains(key) {
            inputs.append(.key(key, down: true))
            remoteModifiers.insert(key)
        }
        return inputs
    }

    /// A Ctrl tap between Win down and Win up stops Windows from opening the Start menu.
    private func startMenuMask() -> [RemoteInput] {
        if !remoteModifiers.contains(.leftControl) { return Self.tap(.leftControl) }
        if !remoteModifiers.contains(.rightControl) { return Self.tap(.rightControl) }
        return []
    }

    // MARK: - Static tables

    private static let modifierFlagsByKeyCode: [UInt16: MacModifiers] = [
        MacKeyCode.command: .leftCommand,
        MacKeyCode.rightCommand: .rightCommand,
        MacKeyCode.option: .leftOption,
        MacKeyCode.rightOption: .rightOption,
        MacKeyCode.control: .leftControl,
        MacKeyCode.rightControl: .rightControl,
        MacKeyCode.shift: .leftShift,
        MacKeyCode.rightShift: .rightShift,
        MacKeyCode.capsLock: .capsLock,
        MacKeyCode.function: .function,
    ]

    /// The key map for held modifiers.
    private static let remoteModifierMap: [(MacModifiers, WindowsKey)] = [
        (.leftCommand, .leftControl),
        (.rightCommand, .leftWin),
        (.leftControl, .leftControl),
        (.rightControl, .rightControl),
        (.leftOption, .leftAlt),
        (.rightOption, .rightAlt),
        (.leftShift, .leftShift),
        (.rightShift, .rightShift),
    ]

    /// Press order for remote modifiers; releases use the reverse order.
    private static let modifierOrder: [WindowsKey] = [
        .leftControl, .rightControl, .leftShift, .rightShift, .leftAlt, .rightAlt, .leftWin, .rightWin,
    ]

    /// Keys the IME sees first while marked text is active.
    private static let compositionKeyCodes: Set<UInt16> = [
        MacKeyCode.delete, MacKeyCode.returnKey, MacKeyCode.keypadEnter, MacKeyCode.escape,
    ]

    private static func remoteModifiers(for modifiers: MacModifiers) -> Set<WindowsKey> {
        Set(remoteModifierMap.compactMap { modifiers.contains($0.0) ? $0.1 : nil })
    }

    private static func tap(_ key: WindowsKey) -> [RemoteInput] {
        [.key(key, down: true), .key(key, down: false)]
    }

    private static func isASCIILetter(_ character: Character) -> Bool {
        character.isASCII && character.isLetter
    }

    private static let tabNumberKeyCodes: [UInt16: Int] = [
        MacKeyCode.one: 1, MacKeyCode.two: 2, MacKeyCode.three: 3, MacKeyCode.four: 4, MacKeyCode.five: 5,
        MacKeyCode.six: 6, MacKeyCode.seven: 7, MacKeyCode.eight: 8, MacKeyCode.nine: 9,
    ]

    private static func isRightCommandOnly(_ modifiers: MacModifiers) -> Bool {
        modifiers.contains(.rightCommand) && !modifiers.contains(.leftCommand)
    }

    /// Local shortcuts, matched on the exact set of held modifier classes (either ⌘ or ⌃ side).
    private static func localAction(keyCode: UInt16, classes: ModifierClasses) -> LocalAction? {
        switch classes {
        case [.command]:
            switch keyCode {
            case MacKeyCode.q: return .quit
            case MacKeyCode.h: return .hide
            case MacKeyCode.m: return .minimize
            case MacKeyCode.k: return .quickSwitch
            default: return tabNumberKeyCodes[keyCode].map(LocalAction.selectTab)
            }
        case [.command, .shift]:
            return keyCode == MacKeyCode.w ? .closeTab : nil
        case [.control]:
            return keyCode == MacKeyCode.tab ? .nextTab : nil
        case [.control, .shift]:
            return keyCode == MacKeyCode.tab ? .previousTab : nil
        case [.control, .command]:
            return keyCode == MacKeyCode.f ? .toggleFullScreen : nil
        default:
            return nil
        }
    }
}

/// Which kinds of modifier are held, ignoring side, Caps Lock and Fn.
private struct ModifierClasses: OptionSet {
    let rawValue: UInt8

    static let command = ModifierClasses(rawValue: 1 << 0)
    static let control = ModifierClasses(rawValue: 1 << 1)
    static let option = ModifierClasses(rawValue: 1 << 2)
    static let shift = ModifierClasses(rawValue: 1 << 3)

    init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    init(_ modifiers: MacModifiers) {
        var classes: ModifierClasses = []
        if !modifiers.isDisjoint(with: [.leftCommand, .rightCommand]) { classes.insert(.command) }
        if !modifiers.isDisjoint(with: [.leftControl, .rightControl]) { classes.insert(.control) }
        if !modifiers.isDisjoint(with: [.leftOption, .rightOption]) { classes.insert(.option) }
        if !modifiers.isDisjoint(with: [.leftShift, .rightShift]) { classes.insert(.shift) }
        self = classes
    }
}
