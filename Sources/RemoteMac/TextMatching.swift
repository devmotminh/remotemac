import Foundation

/// Case- and diacritic-insensitive matching (Vietnamese "đ" included) for the filter field and the palette.
enum TextMatching {
    static func fold(_ text: String) -> String {
        text.replacingOccurrences(of: "đ", with: "d").replacingOccurrences(of: "Đ", with: "d")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    static func terms(_ query: String) -> [String] {
        fold(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    /// Fuzzy score of an entry for a query, or nil when any term fails to match. Higher is better.
    /// Each term must match the name, host or folder path: as a prefix, a substring, or (name and host only)
    /// a subsequence.
    static func score(query: String, name: String, host: String, path: String) -> Int? {
        let queryTerms = terms(query)
        guard !queryTerms.isEmpty else { return 0 }
        let fName = fold(name), fHost = fold(host), fPath = fold(path)
        var total = 0
        for term in queryTerms {
            var best: Int?
            func consider(_ value: Int?) { if let value, value > (best ?? Int.min) { best = value } }
            consider(substringScore(term, in: fName, prefix: 100, wordPrefix: 80, inner: 60))
            consider(substringScore(term, in: fHost, prefix: 55, wordPrefix: 45, inner: 40))
            consider(substringScore(term, in: fPath, prefix: 35, wordPrefix: 30, inner: 25))
            consider(subsequenceScore(term, in: fName).map { 10 + $0 })
            consider(subsequenceScore(term, in: fHost).map { 5 + $0 / 2 })
            guard let termScore = best else { return nil }
            total += termScore
        }
        return total
    }

    private static func substringScore(_ term: String, in text: String, prefix: Int, wordPrefix: Int, inner: Int) -> Int? {
        guard let range = text.range(of: term) else { return nil }
        if range.lowerBound == text.startIndex { return prefix }
        let before = text[text.index(before: range.lowerBound)]
        if !before.isLetter && !before.isNumber { return wordPrefix }
        return inner
    }

    /// 0…20 for a subsequence match, more when the matched characters sit close together.
    private static func subsequenceScore(_ term: String, in text: String) -> Int? {
        var index = text.startIndex
        var first: String.Index?
        var last = text.startIndex
        for ch in term {
            guard let found = text[index...].firstIndex(of: ch) else { return nil }
            if first == nil { first = found }
            last = found
            index = text.index(after: found)
        }
        guard let first else { return 0 }
        let span = text.distance(from: first, to: last) + 1
        let gaps = span - term.count
        return max(0, 20 - gaps * 2)
    }

    /// Ranges of `text` matched by the query terms (for highlighting), diacritic-insensitive.
    static func highlightRanges(of query: String, in text: String) -> [NSRange] {
        let ns = text as NSString
        var result: [NSRange] = []
        for term in query.split(whereSeparator: { $0.isWhitespace }) {
            let range = ns.range(of: String(term), options: [.caseInsensitive, .diacriticInsensitive])
            if range.location != NSNotFound { result.append(range) }
        }
        return result
    }
}

/// Rough strength estimate for an export passphrase.
enum PassphraseStrength: Int, Comparable {
    case empty, weak, fair, strong

    static let minimumLength = 12

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var label: String {
        switch self {
        case .empty: return ""
        case .weak: return "Weak"
        case .fair: return "Fair"
        case .strong: return "Strong"
        }
    }

    /// Strength is good enough to export with.
    var isAcceptable: Bool { self >= .fair }

    static func evaluate(_ passphrase: String) -> PassphraseStrength {
        if passphrase.isEmpty { return .empty }
        let bits = estimatedBits(passphrase)
        if passphrase.count < minimumLength || bits < 50 { return .weak }
        return bits < 72 ? .fair : .strong
    }

    /// Character-pool entropy, halved when most characters repeat.
    static func estimatedBits(_ passphrase: String) -> Double {
        var pool = 0
        let scalars = passphrase.unicodeScalars
        if scalars.contains(where: { CharacterSet.lowercaseLetters.contains($0) && $0.isASCII }) { pool += 26 }
        if scalars.contains(where: { CharacterSet.uppercaseLetters.contains($0) && $0.isASCII }) { pool += 26 }
        if scalars.contains(where: { CharacterSet.decimalDigits.contains($0) && $0.isASCII }) { pool += 10 }
        if scalars.contains(where: { $0.isASCII && !CharacterSet.alphanumerics.contains($0) }) { pool += 33 }
        if scalars.contains(where: { !$0.isASCII }) { pool += 100 }
        guard pool > 0 else { return 0 }
        let length = Double(passphrase.count)
        var bits = length * log2(Double(pool))
        if Set(passphrase).count * 2 < passphrase.count { bits /= 2 }
        return bits
    }
}
