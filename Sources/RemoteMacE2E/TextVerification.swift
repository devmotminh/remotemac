import Foundation

/// Compares text copied back from the remote with the text that was typed.
enum TextVerification {
    /// CRLF and CR become LF, trailing whitespace and newlines are trimmed (the payload ends
    /// with a space or Return to commit the last word), and the result is in NFC.
    static func normalize(_ text: String) -> String {
        var value = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        while let last = value.unicodeScalars.last, CharacterSet.whitespacesAndNewlines.contains(last) {
            value.unicodeScalars.removeLast()
        }
        return value.precomposedStringWithCanonicalMapping
    }

    static func matches(expected: String, actual: String) -> Bool {
        normalize(expected) == normalize(actual)
    }

    /// The first differing Unicode scalar after normalization, for a readable failure message.
    struct Difference: Codable, Equatable {
        var scalarIndex: Int
        var expected: String
        var actual: String
    }

    static func firstDifference(expected: String, actual: String) -> Difference? {
        let e = Array(normalize(expected).unicodeScalars)
        let a = Array(normalize(actual).unicodeScalars)
        for index in 0..<max(e.count, a.count) {
            let es = index < e.count ? e[index] : nil
            let ac = index < a.count ? a[index] : nil
            if es != ac {
                return Difference(scalarIndex: index, expected: es.map(describe) ?? "<end>", actual: ac.map(describe) ?? "<end>")
            }
        }
        return nil
    }

    private static func describe(_ scalar: Unicode.Scalar) -> String {
        String(format: "U+%04X '%@'", scalar.value, String(scalar))
    }

    /// A random marker written to the pasteboard before a copy, so a stale clipboard can
    /// never pass as the copied text.
    static func makeSentinel() -> String {
        "remotemac-e2e-sentinel-" + UUID().uuidString
    }
}
