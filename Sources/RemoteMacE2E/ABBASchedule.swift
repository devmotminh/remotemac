import Foundation

/// The two clients compared by the latency test.
enum ClientID: String, Codable, CaseIterable {
    case remotemac
    case windowsapp

    var displayName: String {
        switch self {
        case .remotemac: return "RemoteMac"
        case .windowsapp: return "Windows App"
        }
    }
}

/// One block of consecutive trials on one client.
struct ABBABlock: Codable, Equatable {
    var index: Int
    var client: ClientID
    /// Trials run first and discarded.
    var warmups: Int
    /// Trials that count.
    var trials: Int
}

/// ABBA ordering (A, B, B, A) so drift over time affects both clients equally.
enum ABBASchedule {
    static let defaultTrialsPerBlock = 25
    static let defaultWarmups = 5

    static func blocks(first: ClientID, second: ClientID, trialsPerBlock: Int = defaultTrialsPerBlock,
                       warmups: Int = defaultWarmups) -> [ABBABlock] {
        [first, second, second, first].enumerated().map { index, client in
            ABBABlock(index: index, client: client, warmups: warmups, trials: trialsPerBlock)
        }
    }

    /// Measured trials per client over the whole schedule.
    static func trialsPerClient(_ blocks: [ABBABlock]) -> [ClientID: Int] {
        blocks.reduce(into: [:]) { $0[$1.client, default: 0] += $1.trials }
    }

    /// Random pause between trials, 300–700 ms by default, from a seeded generator.
    static func jitterMilliseconds(count: Int, seed: UInt64, range: ClosedRange<Int> = 300...700) -> [Int] {
        var generator = SeededGenerator(seed: seed)
        return (0..<count).map { _ in Int.random(in: range, using: &generator) }
    }
}
