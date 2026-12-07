import AppKit
import InputEngine

/// Reduces AppKit key events to InputEngine's plain `MacKeyEvent`.
enum KeyEventMapping {
    // Device-dependent modifier bits (IOKit `NX_DEVICE*KEYMASK`), which tell left and right keys apart.
    private static let deviceLeftControl: UInt = 0x0000_0001
    private static let deviceLeftShift: UInt = 0x0000_0002
    private static let deviceRightShift: UInt = 0x0000_0004
    private static let deviceLeftCommand: UInt = 0x0000_0008
    private static let deviceRightCommand: UInt = 0x0000_0010
    private static let deviceLeftOption: UInt = 0x0000_0020
    private static let deviceRightOption: UInt = 0x0000_0040
    private static let deviceRightControl: UInt = 0x0000_2000

    /// Virtual key codes of the modifier keys (`kVK_*`), and the flag each one owns.
    static let modifierKeyCodes: [UInt16: MacModifiers] = [
        0x37: .leftCommand, 0x36: .rightCommand,
        0x3A: .leftOption, 0x3D: .rightOption,
        0x3B: .leftControl, 0x3E: .rightControl,
        0x38: .leftShift, 0x3C: .rightShift,
        0x39: .capsLock, 0x3F: .function,
    ]

    /// Converts raw `NSEvent.modifierFlags` bits into side-aware modifiers.
    /// Synthetic events sometimes carry only the device-independent bit; those count as the left key.
    static func modifiers(rawFlags raw: UInt) -> MacModifiers {
        let flags = NSEvent.ModifierFlags(rawValue: raw)
        var result: MacModifiers = []
        func side(_ generic: NSEvent.ModifierFlags, left: UInt, right: UInt, _ l: MacModifiers, _ r: MacModifiers) {
            guard flags.contains(generic) else { return }
            let hasLeft = raw & left != 0, hasRight = raw & right != 0
            if hasLeft || !hasRight { result.insert(l) }
            if hasRight { result.insert(r) }
        }
        side(.command, left: deviceLeftCommand, right: deviceRightCommand, .leftCommand, .rightCommand)
        side(.option, left: deviceLeftOption, right: deviceRightOption, .leftOption, .rightOption)
        side(.control, left: deviceLeftControl, right: deviceRightControl, .leftControl, .rightControl)
        side(.shift, left: deviceLeftShift, right: deviceRightShift, .leftShift, .rightShift)
        if flags.contains(.capsLock) { result.insert(.capsLock) }
        if flags.contains(.function) { result.insert(.function) }
        return result
    }

    /// Builds the translator input for a keyDown, keyUp or flagsChanged event; nil for anything else.
    static func keyEvent(from event: NSEvent) -> MacKeyEvent? {
        let modifiers = modifiers(rawFlags: event.modifierFlags.rawValue)
        switch event.type {
        case .keyDown, .keyUp:
            return MacKeyEvent(
                keyCode: event.keyCode, isDown: event.type == .keyDown, modifiers: modifiers,
                characters: event.characters, charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                isRepeat: event.isARepeat)
        case .flagsChanged:
            // Reading `characters` on a flagsChanged event raises, so only the key code and flags are used.
            return flagsChangedEvent(keyCode: event.keyCode, modifiers: modifiers)
        default:
            return nil
        }
    }

    /// For a modifier key event, `isDown` is whether that key's flag is now set. Caps Lock events are one
    /// physical press each, so they always count as a press.
    static func flagsChangedEvent(keyCode: UInt16, modifiers: MacModifiers) -> MacKeyEvent? {
        guard let flag = modifierKeyCodes[keyCode] else { return nil }
        let isDown = flag == .capsLock ? true : modifiers.contains(flag)
        return MacKeyEvent(keyCode: keyCode, isDown: isDown, modifiers: modifiers)
    }

    /// True when only the left Command key is held (the key that triggers local shortcuts).
    static func isLeftCommandOnly(rawFlags raw: UInt) -> Bool {
        let mods = modifiers(rawFlags: raw).subtracting([.capsLock, .function])
        return mods == [.leftCommand]
    }
}
