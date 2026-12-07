import Foundation

/// Summary of one client's latency samples for one test (milliseconds).
struct LatencySummary: Codable, Equatable {
    var count: Int
    var timeouts: Int
    var medianMs: Double?
    var p95Ms: Double?
    var minMs: Double?
    var maxMs: Double?
    var stddevMs: Double?
}

/// Descriptive statistics used by every subcommand.
enum Statistics {
    static func median(_ values: [Double]) -> Double? {
        percentile(values, 50)
    }

    /// Percentile by linear interpolation between closest ranks (the "R-7" / spreadsheet
    /// definition): rank = p/100 * (n - 1) on the sorted values.
    static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty, (0...100).contains(p) else { return nil }
        let sorted = values.sorted()
        let rank = p / 100 * Double(sorted.count - 1)
        let lower = Int(rank.rounded(.down))
        let upper = Int(rank.rounded(.up))
        let fraction = rank - Double(lower)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * fraction
    }

    static func mean(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    /// Sample standard deviation (n - 1 denominator); nil for fewer than two values.
    static func standardDeviation(_ values: [Double]) -> Double? {
        guard values.count >= 2, let mean = mean(values) else { return nil }
        let squares = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) }
        return (squares / Double(values.count - 1)).squareRoot()
    }

    static func summarize(_ samples: [Double], timeouts: Int) -> LatencySummary {
        LatencySummary(count: samples.count, timeouts: timeouts, medianMs: median(samples),
                       p95Ms: percentile(samples, 95), minMs: samples.min(), maxMs: samples.max(),
                       stddevMs: standardDeviation(samples))
    }
}

/// Deterministic pseudo-random numbers (SplitMix64), so a schedule can be reproduced from its seed.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
