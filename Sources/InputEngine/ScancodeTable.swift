/// Named RDP set-1 scancodes used by the translator's own logic.
extension WindowsKey {
    static let escape = WindowsKey.scancode(0x01, extended: false)
    static let backspace = WindowsKey.scancode(0x0E, extended: false)
    static let tab = WindowsKey.scancode(0x0F, extended: false)
    static let y = WindowsKey.scancode(0x15, extended: false)
    static let returnKey = WindowsKey.scancode(0x1C, extended: false)
    static let leftControl = WindowsKey.scancode(0x1D, extended: false)
    static let leftShift = WindowsKey.scancode(0x2A, extended: false)
    static let rightShift = WindowsKey.scancode(0x36, extended: false)
    static let leftAlt = WindowsKey.scancode(0x38, extended: false)
    static let capsLock = WindowsKey.scancode(0x3A, extended: false)
    static let rightControl = WindowsKey.scancode(0x1D, extended: true)
    static let rightAlt = WindowsKey.scancode(0x38, extended: true)
    static let leftWin = WindowsKey.scancode(0x5B, extended: true)
    static let rightWin = WindowsKey.scancode(0x5C, extended: true)
}

/// Positional mapping from Mac key codes (US ANSI) to RDP set-1 scancodes, plus the
/// characters each key types on a US layout. The remote is assumed to use a US layout.
enum ScancodeTable {
    private static func key(_ code: UInt16, extended: Bool = false) -> WindowsKey {
        .scancode(code, extended: extended)
    }

    /// Physical position mapping. Modifier keys map to the PC key in the same position
    /// (⌘ → Win); the ⌘ → Ctrl remap happens in `KeyTranslator`, not here.
    static let entries: [UInt16: WindowsKey] = {
        typealias K = MacKeyCode
        return [
            // Letters
            K.a: key(0x1E), K.b: key(0x30), K.c: key(0x2E), K.d: key(0x20), K.e: key(0x12),
            K.f: key(0x21), K.g: key(0x22), K.h: key(0x23), K.i: key(0x17), K.j: key(0x24),
            K.k: key(0x25), K.l: key(0x26), K.m: key(0x32), K.n: key(0x31), K.o: key(0x18),
            K.p: key(0x19), K.q: key(0x10), K.r: key(0x13), K.s: key(0x1F), K.t: key(0x14),
            K.u: key(0x16), K.v: key(0x2F), K.w: key(0x11), K.x: key(0x2D), K.y: key(0x15),
            K.z: key(0x2C),
            // Digit row
            K.one: key(0x02), K.two: key(0x03), K.three: key(0x04), K.four: key(0x05),
            K.five: key(0x06), K.six: key(0x07), K.seven: key(0x08), K.eight: key(0x09),
            K.nine: key(0x0A), K.zero: key(0x0B),
            // Punctuation
            K.minus: key(0x0C), K.equal: key(0x0D), K.leftBracket: key(0x1A), K.rightBracket: key(0x1B),
            K.semicolon: key(0x27), K.quote: key(0x28), K.grave: key(0x29), K.backslash: key(0x2B),
            K.comma: key(0x33), K.period: key(0x34), K.slash: key(0x35),
            // Editing and whitespace
            K.returnKey: key(0x1C), K.tab: key(0x0F), K.space: key(0x39), K.delete: key(0x0E),
            K.escape: key(0x01),
            // Function keys
            K.f1: key(0x3B), K.f2: key(0x3C), K.f3: key(0x3D), K.f4: key(0x3E), K.f5: key(0x3F),
            K.f6: key(0x40), K.f7: key(0x41), K.f8: key(0x42), K.f9: key(0x43), K.f10: key(0x44),
            K.f11: key(0x57), K.f12: key(0x58), K.f13: key(0x64), K.f14: key(0x65), K.f15: key(0x66),
            K.f16: key(0x67), K.f17: key(0x68), K.f18: key(0x69), K.f19: key(0x6A), K.f20: key(0x6B),
            // Navigation (E0-extended). The old Mac Help key sits where Insert is.
            K.help: key(0x52, extended: true), K.forwardDelete: key(0x53, extended: true),
            K.home: key(0x47, extended: true), K.end: key(0x4F, extended: true),
            K.pageUp: key(0x49, extended: true), K.pageDown: key(0x51, extended: true),
            K.leftArrow: key(0x4B, extended: true), K.rightArrow: key(0x4D, extended: true),
            K.upArrow: key(0x48, extended: true), K.downArrow: key(0x50, extended: true),
            K.contextualMenu: key(0x5D, extended: true),
            // Keypad. The Mac Clear key sits where Num Lock is.
            K.keypad0: key(0x52), K.keypad1: key(0x4F), K.keypad2: key(0x50), K.keypad3: key(0x51),
            K.keypad4: key(0x4B), K.keypad5: key(0x4C), K.keypad6: key(0x4D), K.keypad7: key(0x47),
            K.keypad8: key(0x48), K.keypad9: key(0x49), K.keypadDecimal: key(0x53),
            K.keypadMultiply: key(0x37), K.keypadPlus: key(0x4E), K.keypadMinus: key(0x4A),
            K.keypadDivide: key(0x35, extended: true), K.keypadEnter: key(0x1C, extended: true),
            K.keypadEquals: key(0x59), K.keypadClear: key(0x45),
            // Modifiers, by position
            K.control: key(0x1D), K.rightControl: key(0x1D, extended: true),
            K.shift: key(0x2A), K.rightShift: key(0x36),
            K.option: key(0x38), K.rightOption: key(0x38, extended: true),
            K.command: key(0x5B, extended: true), K.rightCommand: key(0x5C, extended: true),
            K.capsLock: key(0x3A),
            // ISO and JIS extras. Eisu/Kana map to the Japanese NonConvert/Convert keys.
            K.isoSection: key(0x56), K.jisYen: key(0x7D), K.jisUnderscore: key(0x73),
            K.jisKeypadComma: key(0x7E), K.jisEisu: key(0x7B), K.jisKana: key(0x79),
        ]
    }()

    /// The scancode at the same position as the Mac key, or nil for keys with no PC equivalent.
    static func key(forMacKeyCode code: UInt16) -> WindowsKey? {
        entries[code]
    }

    /// Keys that never produce text: they always use the scancode path (except the
    /// composition keys while marked text is active, see `KeyTranslator`).
    static let nonPrintableKeyCodes: Set<UInt16> = {
        typealias K = MacKeyCode
        return [
            K.returnKey, K.tab, K.delete, K.escape, K.forwardDelete, K.help,
            K.home, K.end, K.pageUp, K.pageDown, K.leftArrow, K.rightArrow, K.upArrow, K.downArrow,
            K.contextualMenu, K.keypadEnter, K.keypadClear, K.jisEisu, K.jisKana,
            K.f1, K.f2, K.f3, K.f4, K.f5, K.f6, K.f7, K.f8, K.f9, K.f10,
            K.f11, K.f12, K.f13, K.f14, K.f15, K.f16, K.f17, K.f18, K.f19, K.f20,
        ]
    }()

    /// Characters typed on a US layout, unshifted and shifted, by Mac key code.
    /// Keys whose US output differs from the Mac output (for example ISO §) are left out.
    private static let usCharacters: [UInt16: (plain: Character, shifted: Character)] = {
        typealias K = MacKeyCode
        var table: [UInt16: (plain: Character, shifted: Character)] = [
            K.one: ("1", "!"), K.two: ("2", "@"), K.three: ("3", "#"), K.four: ("4", "$"),
            K.five: ("5", "%"), K.six: ("6", "^"), K.seven: ("7", "&"), K.eight: ("8", "*"),
            K.nine: ("9", "("), K.zero: ("0", ")"),
            K.minus: ("-", "_"), K.equal: ("=", "+"), K.leftBracket: ("[", "{"), K.rightBracket: ("]", "}"),
            K.semicolon: (";", ":"), K.quote: ("'", "\""), K.grave: ("`", "~"), K.backslash: ("\\", "|"),
            K.comma: (",", "<"), K.period: (".", ">"), K.slash: ("/", "?"),
            K.space: (" ", " "),
            K.keypad0: ("0", "0"), K.keypad1: ("1", "1"), K.keypad2: ("2", "2"), K.keypad3: ("3", "3"),
            K.keypad4: ("4", "4"), K.keypad5: ("5", "5"), K.keypad6: ("6", "6"), K.keypad7: ("7", "7"),
            K.keypad8: ("8", "8"), K.keypad9: ("9", "9"), K.keypadDecimal: (".", "."),
            K.keypadMultiply: ("*", "*"), K.keypadPlus: ("+", "+"), K.keypadMinus: ("-", "-"),
            K.keypadDivide: ("/", "/"),
        ]
        let letters: [(UInt16, String)] = [
            (K.a, "a"), (K.b, "b"), (K.c, "c"), (K.d, "d"), (K.e, "e"), (K.f, "f"), (K.g, "g"),
            (K.h, "h"), (K.i, "i"), (K.j, "j"), (K.k, "k"), (K.l, "l"), (K.m, "m"), (K.n, "n"),
            (K.o, "o"), (K.p, "p"), (K.q, "q"), (K.r, "r"), (K.s, "s"), (K.t, "t"), (K.u, "u"),
            (K.v, "v"), (K.w, "w"), (K.x, "x"), (K.y, "y"), (K.z, "z"),
        ]
        for (code, letter) in letters {
            table[code] = (Character(letter), Character(letter.uppercased()))
        }
        return table
    }()

    /// What the key types on a US layout with the given Shift state (Caps Lock not applied).
    static func usCharacter(forMacKeyCode code: UInt16, shifted: Bool) -> Character? {
        guard let pair = usCharacters[code] else { return nil }
        return shifted ? pair.shifted : pair.plain
    }

    /// Reverse US mapping: the main-block key (never the keypad) and Shift state that type the scalar.
    private static let usKeysByScalar: [Unicode.Scalar: (macKeyCode: UInt16, shifted: Bool)] = {
        var reverse: [Unicode.Scalar: (macKeyCode: UInt16, shifted: Bool)] = [:]
        let keypad: Set<UInt16> = [
            MacKeyCode.keypad0, MacKeyCode.keypad1, MacKeyCode.keypad2, MacKeyCode.keypad3,
            MacKeyCode.keypad4, MacKeyCode.keypad5, MacKeyCode.keypad6, MacKeyCode.keypad7,
            MacKeyCode.keypad8, MacKeyCode.keypad9, MacKeyCode.keypadDecimal, MacKeyCode.keypadMultiply,
            MacKeyCode.keypadPlus, MacKeyCode.keypadMinus, MacKeyCode.keypadDivide,
        ]
        for (code, pair) in usCharacters where !keypad.contains(code) {
            for (character, shifted) in [(pair.plain, false), (pair.shifted, true)] {
                guard let scalar = character.unicodeScalars.first, reverse[scalar] == nil || !shifted else {
                    continue
                }
                reverse[scalar] = (code, shifted)
            }
        }
        return reverse
    }()

    /// The US-layout key and Shift state that type `scalar`, or nil when no single key does.
    static func usKey(for scalar: Unicode.Scalar) -> (macKeyCode: UInt16, shifted: Bool)? {
        usKeysByScalar[scalar]
    }
}
