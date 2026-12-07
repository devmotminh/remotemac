import Foundation

/// One physical key press on the ANSI keyboard (macOS virtual keycode), optionally with Shift.
struct KeyStroke: Codable, Equatable {
    var keyCode: UInt16
    var shift: Bool

    init(_ keyCode: UInt16, shift: Bool = false) {
        self.keyCode = keyCode
        self.shift = shift
    }
}

/// macOS virtual keycodes for the ANSI layout (HIToolbox `kVK_*`), used with the ABC input source.
enum VirtualKey {
    static let returnKey: UInt16 = 36
    static let tab: UInt16 = 48
    static let space: UInt16 = 49
    static let delete: UInt16 = 51
    static let escape: UInt16 = 53
    static let rightCommand: UInt16 = 54
    static let command: UInt16 = 55
    static let shift: UInt16 = 56
    static let option: UInt16 = 58
    static let control: UInt16 = 59
    static let f4: UInt16 = 118
    static let leftArrow: UInt16 = 123
    static let rightArrow: UInt16 = 124
    static let downArrow: UInt16 = 125
    static let upArrow: UInt16 = 126
    static let a: UInt16 = 0
    static let c: UInt16 = 8
    static let v: UInt16 = 9
    static let r: UInt16 = 15
    static let w: UInt16 = 13
    static let z: UInt16 = 6
    static let l: UInt16 = 37
    static let n: UInt16 = 45
    static let m: UInt16 = 46
    static let equal: UInt16 = 24
}

enum KeyboardLayoutError: Error, CustomStringConvertible, Equatable {
    case unmappable(Character)

    var description: String {
        switch self {
        case let .unmappable(character):
            let scalars = character.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " ")
            return "No ABC key produces \(scalars)"
        }
    }
}

/// Characters reachable on the ABC (US ANSI) layout.
enum ABCLayout {
    private static let unshifted: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
        "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
        "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
        "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
        ".": 47, "`": 50, " ": 49, "\n": 36, "\t": 48,
    ]

    private static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".",
        "?": "/", "~": "`",
    ]

    static func stroke(for character: Character) -> KeyStroke? {
        if let code = unshifted[character] { return KeyStroke(code) }
        if let base = shifted[character], let code = unshifted[base] { return KeyStroke(code, shift: true) }
        if character.isUppercase, character.isASCII, let lower = character.lowercased().first,
           let code = unshifted[lower] {
            return KeyStroke(code, shift: true)
        }
        return nil
    }

    static func strokes(for text: String) throws -> [KeyStroke] {
        try text.map { character in
            guard let stroke = stroke(for: character) else { throw KeyboardLayoutError.unmappable(character) }
            return stroke
        }
    }
}

/// Turns Vietnamese text into the ASCII keys a Telex user types, to be posted as virtual
/// keycodes while the macOS Telex input source is active (never as Unicode strings, which
/// would bypass the input method).
enum TelexEncoder {
    /// Where the tone key goes inside a syllable. Both are standard Telex typing habits;
    /// the harness falls back from one to the other if the local canary rejects the first.
    enum TonePlacement: String, Codable, CaseIterable {
        /// Right after the vowel that carries the tone (`Tieesng`).
        case afterVowel
        /// At the end of the word (`Tieengs`).
        case endOfWord
    }

    private static let toneKeys: [Unicode.Scalar: Character] = [
        "\u{0301}": "s", // sắc
        "\u{0300}": "f", // huyền
        "\u{0309}": "r", // hỏi
        "\u{0303}": "x", // ngã
        "\u{0323}": "j", // nặng
    ]
    private static let breve: Unicode.Scalar = "\u{0306}"
    private static let circumflex: Unicode.Scalar = "\u{0302}"
    private static let horn: Unicode.Scalar = "\u{031B}"

    /// The Telex key sequence for `text`. Words listed in `toneCorrections` are typed with a
    /// wrong tone first and then the right one, which exercises the IME's tone replacement.
    static func keys(for text: String, placement: TonePlacement = .afterVowel,
                     toneCorrections: Set<String> = []) throws -> String {
        var output = ""
        var word = ""
        func flush() throws {
            guard !word.isEmpty else { return }
            output += try encodeWord(word, placement: placement, correctTone: toneCorrections.contains(word))
            word = ""
        }
        for character in text {
            if character.isLetter {
                word.append(character)
            } else {
                try flush()
                output.append(character)
            }
        }
        try flush()
        return output
    }

    private static func encodeWord(_ word: String, placement: TonePlacement, correctTone: Bool) throws -> String {
        var body = ""
        var tone: Character?
        var toneOffset: Int?
        for character in word {
            let (keys, characterTone) = try encodeLetter(character)
            body += keys
            if let characterTone {
                tone = characterTone
                toneOffset = body.count
            }
        }
        guard let tone else { return body }
        var toneKeys = String(tone)
        if correctTone {
            toneKeys = String(tone == "s" ? "f" : "s") + toneKeys
        }
        switch placement {
        case .endOfWord:
            return body + toneKeys
        case .afterVowel:
            let index = body.index(body.startIndex, offsetBy: toneOffset ?? body.count)
            return String(body[..<index]) + toneKeys + String(body[index...])
        }
    }

    /// Keys for one letter plus the tone key it carries, if any.
    private static func encodeLetter(_ character: Character) throws -> (String, Character?) {
        if character == "đ" { return ("dd", nil) }
        if character == "Đ" { return ("DD", nil) }
        let scalars = Array(String(character).decomposedStringWithCanonicalMapping.unicodeScalars)
        guard let base = scalars.first, base.isASCII, CharacterSet.letters.contains(base) else {
            throw KeyboardLayoutError.unmappable(character)
        }
        let letter = String(base)
        var keys = letter
        var tone: Character?
        for mark in scalars.dropFirst() {
            if let key = toneKeys[mark] {
                tone = key
            } else if mark == breve {
                keys += "w"
            } else if mark == circumflex {
                keys += letter
            } else if mark == horn {
                keys += "w"
            } else {
                throw KeyboardLayoutError.unmappable(character)
            }
        }
        return (keys, tone)
    }
}
