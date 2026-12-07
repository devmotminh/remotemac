import InputEngine

/// Independent set-1 scancode constants for assertions (not taken from the module under test).
enum SC {
    static let escape = WindowsKey.scancode(0x01, extended: false)
    static let backspace = WindowsKey.scancode(0x0E, extended: false)
    static let tab = WindowsKey.scancode(0x0F, extended: false)
    static let returnKey = WindowsKey.scancode(0x1C, extended: false)
    static let space = WindowsKey.scancode(0x39, extended: false)
    static let capsLock = WindowsKey.scancode(0x3A, extended: false)
    static let lctrl = WindowsKey.scancode(0x1D, extended: false)
    static let rctrl = WindowsKey.scancode(0x1D, extended: true)
    static let lshift = WindowsKey.scancode(0x2A, extended: false)
    static let rshift = WindowsKey.scancode(0x36, extended: false)
    static let lalt = WindowsKey.scancode(0x38, extended: false)
    static let ralt = WindowsKey.scancode(0x38, extended: true)
    static let lwin = WindowsKey.scancode(0x5B, extended: true)
    static let rwin = WindowsKey.scancode(0x5C, extended: true)
    static let left = WindowsKey.scancode(0x4B, extended: true)
    static let right = WindowsKey.scancode(0x4D, extended: true)
    static let f5 = WindowsKey.scancode(0x3F, extended: false)
    static let a = WindowsKey.scancode(0x1E, extended: false)
    static let c = WindowsKey.scancode(0x2E, extended: false)
    static let e = WindowsKey.scancode(0x12, extended: false)
    static let q = WindowsKey.scancode(0x10, extended: false)
    static let r = WindowsKey.scancode(0x13, extended: false)
    static let v = WindowsKey.scancode(0x2F, extended: false)
    static let w = WindowsKey.scancode(0x11, extended: false)
    static let y = WindowsKey.scancode(0x15, extended: false)
    static let z = WindowsKey.scancode(0x2C, extended: false)
    static let zero = WindowsKey.scancode(0x0B, extended: false)

    static let modifiers: Set<WindowsKey> = [lctrl, rctrl, lshift, rshift, lalt, ralt, lwin, rwin]

    static func tap(_ key: WindowsKey) -> [RemoteInput] {
        [.key(key, down: true), .key(key, down: false)]
    }
}

/// Mac key codes used by the tests, written out from Carbon's Events.h.
enum VK {
    static let a: UInt16 = 0x00, d: UInt16 = 0x02, f: UInt16 = 0x03, h: UInt16 = 0x04, z: UInt16 = 0x06
    static let c: UInt16 = 0x08, q: UInt16 = 0x0C, w: UInt16 = 0x0D, e: UInt16 = 0x0E, r: UInt16 = 0x0F
    static let t: UInt16 = 0x11, i: UInt16 = 0x22, n: UInt16 = 0x2D, g: UInt16 = 0x05, s: UInt16 = 0x01
    static let k: UInt16 = 0x28, m: UInt16 = 0x2E, v: UInt16 = 0x09
    static let one: UInt16 = 0x12, zero: UInt16 = 0x1D
    static let digits: [UInt16] = [0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19]  // 1…9
    static let returnKey: UInt16 = 0x24, tab: UInt16 = 0x30, space: UInt16 = 0x31
    static let delete: UInt16 = 0x33, escape: UInt16 = 0x35, keypadEnter: UInt16 = 0x4C
    static let forwardDelete: UInt16 = 0x75, home: UInt16 = 0x73, f5: UInt16 = 0x60
    static let leftArrow: UInt16 = 0x7B, rightArrow: UInt16 = 0x7C
    static let command: UInt16 = 0x37, rightCommand: UInt16 = 0x36
    static let shift: UInt16 = 0x38, rightShift: UInt16 = 0x3C
    static let option: UInt16 = 0x3A, rightOption: UInt16 = 0x3D
    static let control: UInt16 = 0x3B, rightControl: UInt16 = 0x3E
    static let capsLock: UInt16 = 0x39, function: UInt16 = 0x3F
}

/// One non-modifier key press seen by the remote, with the modifiers held at that moment.
struct RemoteCombo: Equatable, CustomStringConvertible {
    let modifiers: Set<WindowsKey>
    let key: WindowsKey

    var description: String { "\(modifiers.map { "\($0)" }.sorted()) + \(key)" }
}

/// Simulates the remote Windows session: key state, a US-layout text buffer, and protocol checks.
///
/// Backspace deletes one Unicode scalar, as Windows edit controls do for precomposed and
/// supplementary characters. Unicode events are reassembled from UTF-16 code units.
struct RemoteSimulator {
    private(set) var buffer: [Unicode.Scalar]
    private(set) var keysDown: Set<WindowsKey> = []
    private(set) var combos: [RemoteCombo] = []
    private(set) var protocolErrors: [String] = []
    private(set) var capsLock = false
    private var pendingHighSurrogate: UInt16?
    private var unicodeAwaitingUp: UInt16?

    init(text: String = "") {
        buffer = Array(text.unicodeScalars)
    }

    var text: String {
        var string = ""
        string.unicodeScalars.append(contentsOf: buffer)
        return string
    }

    var heldModifiers: Set<WindowsKey> { keysDown.intersection(SC.modifiers) }

    mutating func apply(_ inputs: [RemoteInput]) {
        for input in inputs {
            switch input {
            case let .key(key, down):
                down ? keyDown(key) : keyUp(key)
            case let .unicode(unit, down):
                down ? unicodeDown(unit) : unicodeUp(unit)
            }
        }
    }

    private mutating func keyDown(_ key: WindowsKey) {
        if unicodeAwaitingUp != nil { protocolErrors.append("key \(key) inside an open Unicode event") }
        keysDown.insert(key)
        if SC.modifiers.contains(key) { return }
        if key == SC.capsLock {
            capsLock.toggle()
            return
        }
        let held = heldModifiers
        combos.append(RemoteCombo(modifiers: held, key: key))
        let shortcut = !held.isDisjoint(with: [SC.lctrl, SC.rctrl, SC.lalt, SC.ralt, SC.lwin, SC.rwin])
        if shortcut { return }
        if key == SC.backspace {
            if !buffer.isEmpty { buffer.removeLast() }
            return
        }
        guard case let .scancode(code, extended) = key, !extended, let pair = Self.usText[code] else { return }
        var shifted = !held.isDisjoint(with: [SC.lshift, SC.rshift])
        if capsLock && pair.0.properties.isAlphabetic { shifted.toggle() }
        buffer.append(shifted ? pair.1 : pair.0)
    }

    private mutating func keyUp(_ key: WindowsKey) {
        if keysDown.remove(key) == nil { protocolErrors.append("release of \(key), which is not down") }
    }

    private mutating func unicodeDown(_ unit: UInt16) {
        if let open = unicodeAwaitingUp { protocolErrors.append("Unicode \(unit) down before \(open) up") }
        unicodeAwaitingUp = unit
        if UTF16.isLeadSurrogate(unit) {
            if pendingHighSurrogate != nil { protocolErrors.append("two high surrogates in a row") }
            pendingHighSurrogate = unit
            return
        }
        if UTF16.isTrailSurrogate(unit) {
            guard let high = pendingHighSurrogate else {
                protocolErrors.append("low surrogate without high surrogate")
                return
            }
            pendingHighSurrogate = nil
            let value = 0x10000 + ((UInt32(high) - 0xD800) << 10) + (UInt32(unit) - 0xDC00)
            if let scalar = Unicode.Scalar(value) { buffer.append(scalar) }
            return
        }
        if pendingHighSurrogate != nil { protocolErrors.append("high surrogate not followed by low surrogate") }
        if let scalar = Unicode.Scalar(unit) { buffer.append(scalar) }
    }

    private mutating func unicodeUp(_ unit: UInt16) {
        if unicodeAwaitingUp != unit { protocolErrors.append("Unicode \(unit) up without matching down") }
        unicodeAwaitingUp = nil
    }

    /// US layout text for unextended set-1 scancodes: (plain, shifted).
    private static let usText: [UInt16: (Unicode.Scalar, Unicode.Scalar)] = {
        var table: [UInt16: (Unicode.Scalar, Unicode.Scalar)] = [:]
        func row(_ start: UInt16, _ plain: String, _ shifted: String) {
            for (offset, pair) in zip(plain.unicodeScalars, shifted.unicodeScalars).enumerated() {
                table[start + UInt16(offset)] = pair
            }
        }
        row(0x02, "1234567890-=", "!@#$%^&*()_+")
        row(0x10, "qwertyuiop[]", "QWERTYUIOP{}")
        row(0x1E, "asdfghjkl;'`", "ASDFGHJKL:\"~")
        row(0x2B, "\\zxcvbnm,./", "|ZXCVBNM<>?")
        table[0x39] = (" ", " ")
        table[0x1C] = ("\n", "\n")
        table[0x0F] = ("\t", "\t")
        return table
    }()
}

/// Drives a translator with key events and feeds forwarded inputs into a simulated remote.
final class Harness {
    let translator: KeyTranslator
    var remote: RemoteSimulator
    private(set) var localActions: [LocalAction] = []
    /// Modifier flags currently held, maintained from the modifier events sent so far.
    private(set) var modifiers: MacModifiers = []

    init(mode: KeyboardInputMode = .auto, remoteText: String = "") {
        translator = KeyTranslator(mode: mode)
        remote = RemoteSimulator(text: remoteText)
    }

    private static let flagByKeyCode: [UInt16: MacModifiers] = [
        VK.command: .leftCommand, VK.rightCommand: .rightCommand,
        VK.option: .leftOption, VK.rightOption: .rightOption,
        VK.control: .leftControl, VK.rightControl: .rightControl,
        VK.shift: .leftShift, VK.rightShift: .rightShift, VK.function: .function,
    ]

    /// Sends a modifier press or release (a flagsChanged event) and returns the decision.
    @discardableResult
    func modifier(_ keyCode: UInt16, down: Bool) -> KeyDecision {
        let flag = Self.flagByKeyCode[keyCode]!
        if down { modifiers.insert(flag) } else { modifiers.remove(flag) }
        return send(MacKeyEvent(keyCode: keyCode, isDown: down, modifiers: modifiers))
    }

    @discardableResult
    func key(_ keyCode: UInt16, down: Bool, isRepeat: Bool = false) -> KeyDecision {
        send(MacKeyEvent(keyCode: keyCode, isDown: down, modifiers: modifiers, isRepeat: isRepeat))
    }

    /// Key down then key up; returns the key-down decision.
    @discardableResult
    func press(_ keyCode: UInt16) -> KeyDecision {
        let decision = key(keyCode, down: true)
        key(keyCode, down: false)
        return decision
    }

    /// Holds the modifiers, presses the key, then releases the modifiers in reverse order.
    @discardableResult
    func chord(_ modifierKeys: [UInt16], _ keyCode: UInt16) -> KeyDecision {
        for code in modifierKeys { modifier(code, down: true) }
        let decision = press(keyCode)
        for code in modifierKeys.reversed() { modifier(code, down: false) }
        return decision
    }

    @discardableResult
    func send(_ event: MacKeyEvent) -> KeyDecision {
        let decision = translator.translate(event)
        switch decision {
        case let .forward(inputs): remote.apply(inputs)
        case let .local(action): localActions.append(action)
        case .ignore: break
        }
        return decision
    }

    func commit(_ text: String, replacing previous: String = "") {
        remote.apply(translator.commitText(text, replacing: previous))
    }

    func mark(_ text: String, previous: String) {
        remote.apply(translator.updateMarkedText(text, previous: previous))
    }

    func releaseAll() {
        modifiers = []
        remote.apply(translator.releaseAll())
    }
}
