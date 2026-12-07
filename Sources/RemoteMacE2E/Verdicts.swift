import Foundation

/// Outcome of one check.
enum Verdict: String, Codable {
    case pass = "PASS"
    case fail = "FAIL"
    case partial = "PARTIAL"
    case pendingUser = "PENDING-USER"

    /// The worst of several verdicts: FAIL > PARTIAL > PENDING-USER > PASS.
    static func combine(_ verdicts: [Verdict]) -> Verdict {
        if verdicts.contains(.fail) { return .fail }
        if verdicts.contains(.partial) { return .partial }
        if verdicts.contains(.pendingUser) { return .pendingUser }
        return verdicts.isEmpty ? .partial : .pass
    }
}

/// Latency parity rule.
struct LatencyComparison: Codable, Equatable {
    static let maxTimeoutsPerClient = 2

    var remotemac: LatencySummary
    var windowsApp: LatencySummary
    var frameIntervalMs: Double
    var medianBoundMs: Double?
    var p95BoundMs: Double?
    var verdict: Verdict
    var reason: String

    init(remotemac: LatencySummary, windowsApp: LatencySummary, frameIntervalMs: Double) {
        self.remotemac = remotemac
        self.windowsApp = windowsApp
        self.frameIntervalMs = frameIntervalMs
        guard let baseMedian = windowsApp.medianMs, let baseP95 = windowsApp.p95Ms,
              let median = remotemac.medianMs, let p95 = remotemac.p95Ms else {
            verdict = .partial
            reason = "Not enough samples to compare"
            return
        }
        let medianBound = baseMedian + max(baseMedian * 0.10, frameIntervalMs)
        let p95Bound = baseP95 + max(baseP95 * 0.15, 2 * frameIntervalMs)
        medianBoundMs = medianBound
        p95BoundMs = p95Bound
        if remotemac.timeouts > Self.maxTimeoutsPerClient {
            verdict = .fail
            reason = "RemoteMac had \(remotemac.timeouts) timeouts (max \(Self.maxTimeoutsPerClient))"
        } else if windowsApp.timeouts > Self.maxTimeoutsPerClient {
            verdict = .partial
            reason = "The Windows App baseline had \(windowsApp.timeouts) timeouts (max \(Self.maxTimeoutsPerClient)); comparison not valid"
        } else if median <= medianBound && p95 <= p95Bound {
            verdict = .pass
            reason = String(format: "median %.1f ≤ %.1f ms and p95 %.1f ≤ %.1f ms", median, medianBound, p95, p95Bound)
        } else {
            verdict = .fail
            reason = String(format: "median %.1f (bound %.1f) ms, p95 %.1f (bound %.1f) ms", median, medianBound, p95, p95Bound)
        }
    }
}

/// Hidden-tab rule.
struct HiddenEvaluation: Codable, Equatable {
    static let maxHiddenRatio = 0.05
    static let maxHiddenBytesPerSecond = 20_000.0
    static let maxFirstFreshFrameMs = 300.0

    var visibleBytesPerSecond: Double
    var hiddenBytesPerSecond: Double
    var hiddenRatio: Double?
    var firstFreshFrameMs: Double?
    var verdict: Verdict
    var reason: String

    init(visibleBytesPerSecond: Double, hiddenBytesPerSecond: Double, firstFreshFrameMs: Double?) {
        self.visibleBytesPerSecond = visibleBytesPerSecond
        self.hiddenBytesPerSecond = hiddenBytesPerSecond
        self.firstFreshFrameMs = firstFreshFrameMs
        hiddenRatio = visibleBytesPerSecond > 0 ? hiddenBytesPerSecond / visibleBytesPerSecond : nil
        var failures: [String] = []
        if visibleBytesPerSecond <= Self.maxHiddenBytesPerSecond {
            verdict = .partial
            reason = String(format: "The visible workload was too small to compare (%.0f B/s)", visibleBytesPerSecond)
            return
        }
        if let ratio = hiddenRatio, ratio > Self.maxHiddenRatio {
            failures.append(String(format: "hidden/visible %.1f%% > 5%%", ratio * 100))
        }
        if hiddenBytesPerSecond > Self.maxHiddenBytesPerSecond {
            failures.append(String(format: "hidden %.0f B/s > 20000 B/s", hiddenBytesPerSecond))
        }
        if let fresh = firstFreshFrameMs {
            if fresh > Self.maxFirstFreshFrameMs { failures.append(String(format: "first fresh frame %.0f ms > 300 ms", fresh)) }
        } else {
            failures.append("no fresh frame after showing again")
        }
        verdict = failures.isEmpty ? .pass : .fail
        reason = failures.isEmpty
            ? String(format: "hidden %.0f B/s (%.2f%% of visible), first fresh frame %.0f ms",
                     hiddenBytesPerSecond, (hiddenRatio ?? 0) * 100, firstFreshFrameMs ?? 0)
            : failures.joined(separator: "; ")
    }
}

/// Measured load-test values; nil means not measured.
struct LoadMeasurements: Codable, Equatable {
    var sessionsTarget: Int
    var sessionsConnected: Int
    var connectAllSeconds: Double?
    var unexpectedDisconnects: Int
    var switchStallP95Ms: Double?
    var switchStallMaxMs: Double?
    var switchFirstFrameP95Ms: Double?
    var switchFirstFrameMaxMs: Double?
    var singleSessionFps: Double?
    var focusedFpsWithAll: Double?
    var idleCpuPercentOfCore: Double?
    var peakFootprintBytes: UInt64?
    var soakFootprintGrowthPercent: Double?
    var threadsBaseline: Int?
    var threadsAfterDisconnect: Int?
    var productionDroppedInputEvents: Int
    var productionInputAttempts: Int
}

struct LoadCheck: Codable, Equatable {
    var name: String
    var value: String
    var threshold: String
    var verdict: Verdict
}

enum LoadEvaluation {
    static let connectAllLimitSeconds = 60.0
    static let stallP95LimitMs = 50.0
    static let stallMaxLimitMs = 100.0
    static let firstFrameP95LimitMs = 100.0
    static let firstFrameMaxLimitMs = 250.0
    static let fpsRatioMin = 0.90
    static let idleCpuLimitPercent = 25.0
    static let footprintLimitBytes: UInt64 = 2_000_000_000
    static let footprintGrowthLimitPercent = 5.0
    static let threadTolerance = 5

    static func checks(_ m: LoadMeasurements) -> [LoadCheck] {
        func numeric(_ name: String, _ value: Double?, _ format: String, limit: String, ok: (Double) -> Bool) -> LoadCheck {
            guard let value else { return LoadCheck(name: name, value: "not measured", threshold: limit, verdict: .partial) }
            return LoadCheck(name: name, value: String(format: format, value), threshold: limit, verdict: ok(value) ? .pass : .fail)
        }
        var checks: [LoadCheck] = []
        let allConnected = m.sessionsConnected >= m.sessionsTarget
        checks.append(LoadCheck(name: "sessions connected", value: "\(m.sessionsConnected)/\(m.sessionsTarget)",
                                threshold: "all", verdict: allConnected ? .pass : .fail))
        checks.append(numeric("connect-all time", m.connectAllSeconds, "%.1f s", limit: "≤ 60 s") { $0 <= connectAllLimitSeconds })
        checks.append(LoadCheck(name: "unexpected disconnects in soak", value: "\(m.unexpectedDisconnects)", threshold: "0",
                                verdict: m.unexpectedDisconnects == 0 ? .pass : .fail))
        checks.append(numeric("switch main-thread stall p95", m.switchStallP95Ms, "%.1f ms", limit: "≤ 50 ms") { $0 <= stallP95LimitMs })
        checks.append(numeric("switch main-thread stall max", m.switchStallMaxMs, "%.1f ms", limit: "≤ 100 ms") { $0 <= stallMaxLimitMs })
        checks.append(numeric("switch → first frame p95", m.switchFirstFrameP95Ms, "%.1f ms", limit: "≤ 100 ms") { $0 <= firstFrameP95LimitMs })
        checks.append(numeric("switch → first frame max", m.switchFirstFrameMaxMs, "%.1f ms", limit: "≤ 250 ms") { $0 <= firstFrameMaxLimitMs })
        let ratio: Double? = {
            guard let single = m.singleSessionFps, single > 0, let focused = m.focusedFpsWithAll else { return nil }
            return focused / single
        }()
        checks.append(numeric("focused fps / single-session fps", ratio.map { $0 * 100 }, "%.1f%%", limit: "≥ 90%") { $0 >= fpsRatioMin * 100 })
        checks.append(numeric("idle CPU (60 s, % of one core)", m.idleCpuPercentOfCore, "%.1f%%", limit: "≤ 25%") { $0 <= idleCpuLimitPercent })
        checks.append(numeric("peak physical footprint", m.peakFootprintBytes.map { Double($0) / 1_000_000 }, "%.0f MB",
                              limit: "≤ 2000 MB") { $0 * 1_000_000 <= Double(footprintLimitBytes) })
        checks.append(numeric("footprint growth over soak", m.soakFootprintGrowthPercent, "%.1f%%", limit: "≤ 5%") { $0 <= footprintGrowthLimitPercent })
        if let base = m.threadsBaseline, let after = m.threadsAfterDisconnect {
            checks.append(LoadCheck(name: "threads after disconnect", value: "\(after) (baseline \(base))", threshold: "baseline ± 5",
                                    verdict: abs(after - base) <= threadTolerance ? .pass : .fail))
        } else {
            checks.append(LoadCheck(name: "threads after disconnect", value: "not measured", threshold: "baseline ± 5", verdict: .partial))
        }
        checks.append(LoadCheck(name: "production input dropped == attempts",
                                value: "\(m.productionDroppedInputEvents) dropped / \(m.productionInputAttempts) attempts",
                                threshold: "equal (0 sent)",
                                verdict: m.productionDroppedInputEvents == m.productionInputAttempts ? .pass : .fail))
        return checks
    }
}
