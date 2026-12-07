import ConnectionKit
import Foundation
import RDPSession

/// The 10-session load test: the test VPS focused plus 9 production hosts
/// that are view-only, hidden, connected once and only ever disconnected.
enum LoadCommand {
    struct SwitchSample: Encodable {
        var to: String
        var stallMs: Double
        var firstFrameMs: Double?
    }

    struct SessionOutcome: Encodable {
        var alias: String
        var connected: Bool
        var connectSeconds: Double?
        var finalState: String
        var droppedInputEvents: Int
        var unexpectedDisconnect: Bool
        var replacedByOtherConnection: Bool
        var substitute: Bool
    }

    struct Result: Encodable {
        var measurements: LoadMeasurements
        var checks: [LoadCheck]
        var sessions: [SessionOutcome]
        var switches: [SwitchSample]
        var soakSeconds: Double
        var productionConnectedSeconds: Double?
        var substitutesUsed: Int
    }

    static let maxSubstitutes = 3

    static func run(_ args: Arguments) throws {
        // The plan is resolved first: the confirmation names exactly the machines it lists, and
        // both modes connect only those.
        let plan = try LoadPlan.resolve(args)
        try OperatorConfirmation.require(machines: plan.confirmationMachines, actions: plan.confirmationActions)
        switch plan.mode {
        case .app:
            try LoadAppMode.run(plan, args: args)
        case .headless:
            try runHeadless(plan, args: args)
        }
    }

    private static func runHeadless(_ plan: LoadPlan, args: Arguments) throws {
        let dryRun = plan.dryRun
        let hostCount = plan.hostCount
        let soakSeconds = plan.soakSeconds
        let switchCount = plan.switchCount
        let stagger = plan.stagger

        let host = try TestHostContext.load()
        var secrets = SecretGuard()
        host.addSecrets(to: &secrets)
        let pool = try productionPool(for: plan, host: host, secrets: &secrets)
        let knownHosts = try temporaryKnownHosts()
        let monitor = MainThreadStallMonitor()
        monitor.start()
        defer { monitor.stop() }
        var notes = ["Headless measurement through RDPSession: \"presented\" means delivered to the session delegate; there is no Metal view or tab bar in this mode."]

        // Phase A: one session, same workload, for the single-session frame rate.
        Log.info("phase A: single-session frame rate")
        let single = SessionProbe(label: "test-vps", configuration: testHostConfiguration(host), knownHosts: knownHosts)
        let singleToken = Cleanup.shared.add("disconnect test-vps (single)") { single.disconnectAndWait() }
        guard single.connectAndWait(timeout: 45), spin(20, until: { single.surface != nil }) else {
            throw HarnessError("The test VPS did not connect: \(SessionProbe.describe(single.state))")
        }
        let singleFps = measureWorkloadFps(on: single)
        try HiddenCommand.requireConnected(single, during: "the single-session frame-rate phase")
        Cleanup.shared.run(singleToken)
        spin(3)
        let threadsBaseline = ProcessMetrics.sample()?.threads

        // Phase B: staggered connect of all sessions.
        Log.info("phase B: staggered connect of \(hostCount) session(s)")
        var probes: [SessionProbe] = []
        var aliases: [ObjectIdentifier: String] = [:]
        var substitutes: Set<ObjectIdentifier> = []
        var connectStart: [ObjectIdentifier: Double] = [:]
        var disconnectRequested: [ObjectIdentifier: Double] = [:]
        var productionLimit = ProductionTimeLimit()
        var remaining = pool[...]

        func makeProduction(_ candidate: LoadCandidate, alias: String) -> SessionProbe {
            let configuration = SessionConfiguration(
                host: candidate.host, port: candidate.port, username: candidate.username, domain: candidate.domain,
                password: candidate.password, width: 1280, height: 800, scaleFactor: 1, clipboard: false, audio: false,
                dynamicResolution: false, udp: false, viewOnly: true, certificatePolicy: .acceptWithoutStoring)
            let probe = SessionProbe(label: alias, configuration: configuration, knownHosts: knownHosts)
            // Hidden as soon as it can be: production desktops are never shown or captured.
            probe.controller.setVisible(false)
            return probe
        }

        func start(_ probe: SessionProbe, alias: String, production: Bool) {
            probes.append(probe)
            aliases[ObjectIdentifier(probe)] = alias
            connectStart[ObjectIdentifier(probe)] = HostClock.nowSeconds()
            if production { productionLimit.productionStarted(at: HostClock.nowSeconds()) }
            Cleanup.shared.add("disconnect \(alias)") {
                if disconnectRequested[ObjectIdentifier(probe)] == nil {
                    disconnectRequested[ObjectIdentifier(probe)] = HostClock.nowSeconds()
                }
                probe.disconnectAndWait()
            }
            probe.controller.connect()
        }

        let focused = SessionProbe(label: "test-vps", configuration: testHostConfiguration(host), knownHosts: knownHosts)
        let staggerStart = HostClock.nowSeconds()
        start(focused, alias: "test-vps", production: false)
        for slot in 1..<hostCount {
            spin(stagger)
            guard let candidate = remaining.popFirst() else { break }
            start(makeProduction(candidate, alias: HostSelection.alias(slot)), alias: HostSelection.alias(slot), production: true)
        }
        spin(max(0, 60 - (HostClock.nowSeconds() - staggerStart))) { probes.allSatisfy { $0.isConnected || $0.isEnded } }

        // One connect attempt per host: a failed production slot gets the next host in file order.
        var substitutesUsed = 0
        for probe in probes where probe !== focused && !probe.isConnected {
            guard substitutesUsed < maxSubstitutes, let candidate = remaining.popFirst() else { continue }
            substitutesUsed += 1
            let alias = aliases[ObjectIdentifier(probe)] ?? "vps-??"
            Log.info("\(alias): \(SessionProbe.describe(probe.state)); trying substitute \(substitutesUsed)")
            let substitute = makeProduction(candidate, alias: alias)
            substitutes.insert(ObjectIdentifier(substitute))
            start(substitute, alias: alias, production: true)
            spin(30) { substitute.isConnected || substitute.isEnded }
            spin(stagger)
        }
        let active = activeSessions(probes, focused: focused, aliases: aliases)
        let connectTimes = active.compactMap { probe -> Double? in
            probe.states.first { $0.state == .connected }.map { $0.time }
        }
        let connectedCount = active.filter(\.isConnected).count
        let connectAll: Double? = connectedCount == hostCount ? connectTimes.max().map { $0 - staggerStart } : nil
        Log.info("connected \(connectedCount)/\(hostCount)" + (connectAll.map { String(format: " in %.1f s", $0) } ?? ""))
        guard focused.isConnected else { throw HarnessError("The test VPS did not connect in the load phase") }
        spin(10) { focused.surface != nil }

        // Soak.
        let soakStart = HostClock.nowSeconds()
        func productionMayContinue() -> Bool { productionLimit.allowsProductionWork(at: HostClock.nowSeconds()) }
        func soakTimeLeft() -> Double { soakSeconds - (HostClock.nowSeconds() - soakStart) }
        spin(5)
        let footprintStart = ProcessMetrics.sample()
        var peakFootprint = footprintStart?.footprintBytes ?? 0
        func trackPeak() {
            if let sample = ProcessMetrics.sample() { peakFootprint = max(peakFootprint, sample.footprintBytes) }
        }

        Log.info("soak: idle CPU over 60 s")
        let cpuStart = ProcessMetrics.sample()
        spin(60)
        let cpuEnd = ProcessMetrics.sample()
        let idleCpu = cpuStart.flatMap { start in cpuEnd.flatMap { ProcessMetrics.cpuPercent(from: start, to: $0) } }
        trackPeak()

        Log.info("soak: focused frame rate with \(connectedCount) session(s)")
        let focusedFps = measureWorkloadFps(on: focused)
        trackPeak()

        var switches: [SwitchSample] = []
        let connectedTabs = active.filter(\.isConnected)
        if connectedTabs.count >= 2 {
            Log.info("soak: \(switchCount) tab switches")
            var current = focused
            for index in 1...switchCount {
                guard productionMayContinue() else {
                    notes.append("Tab switching stopped early to stay under the 15-minute production limit.")
                    break
                }
                let target = connectedTabs[index % connectedTabs.count]
                guard target !== current, target.isConnected else { continue }
                switches.append(measureSwitch(from: current, to: target, alias: aliases[ObjectIdentifier(target)] ?? "?", monitor: monitor))
                current = target
            }
            if current !== focused {
                current.controller.setVisible(false)
                focused.controller.setVisible(true)
            }
        } else {
            notes.append("Tab switching needs at least two connected sessions; not measured.")
        }

        while soakTimeLeft() > 0, productionMayContinue() {
            spin(min(10, soakTimeLeft()))
            trackPeak()
        }
        if soakTimeLeft() > 1 { notes.append(String(format: "Soak cut to %.0f s to respect the 15-minute production limit.", soakSeconds - soakTimeLeft())) }
        let footprintEnd = ProcessMetrics.sample()
        let soakDuration = HostClock.nowSeconds() - soakStart
        let growth: Double? = {
            guard let start = footprintStart?.footprintBytes, let end = footprintEnd?.footprintBytes, start > 0 else { return nil }
            return (Double(end) - Double(start)) / Double(start) * 100
        }()

        // Outcomes are read before disconnecting, so a disconnect we request is never counted.
        let soakEnd = HostClock.nowSeconds()
        var outcomes: [SessionOutcome] = []
        var unexpected = 0
        var productionDropped = 0
        for probe in probes {
            let id = ObjectIdentifier(probe)
            let alias = aliases[id] ?? "?"
            let connectedAt = probe.states.first { $0.state == .connected }?.time
            let lost = connectedAt.flatMap { start in
                probe.states.first { $0.time > start && $0.time <= soakEnd && isLoss($0.state) }
            }
            let replaced = lost.map { isReplaced($0.state) } ?? false
            if lost != nil, !replaced { unexpected += 1 }
            if probe !== focused { productionDropped += probe.controller.droppedInputEvents }
            outcomes.append(SessionOutcome(alias: alias, connected: connectedAt != nil,
                                           connectSeconds: connectedAt.map { $0 - (connectStart[id] ?? $0) },
                                           finalState: SessionProbe.describe(probe.state),
                                           droppedInputEvents: probe.controller.droppedInputEvents,
                                           unexpectedDisconnect: lost != nil && !replaced, replacedByOtherConnection: replaced,
                                           substitute: substitutes.contains(id)))
        }

        Log.info("disconnecting all")
        for probe in probes {
            disconnectRequested[ObjectIdentifier(probe)] = HostClock.nowSeconds()
            probe.controller.disconnect()
        }
        spin(20) { probes.allSatisfy { $0.isEnded || $0.state == .idle } }
        let productionSeconds = productionLimit.elapsed(at: HostClock.nowSeconds())
        Cleanup.shared.runAll() // nothing left connected; also clears the queued disconnect actions
        spin(5)
        let threadsAfter = ProcessMetrics.sample()?.threads

        let stalls = switches.map(\.stallMs)
        let firstFrames = switches.compactMap(\.firstFrameMs)
        let measurements = LoadMeasurements(
            sessionsTarget: hostCount, sessionsConnected: connectedCount, connectAllSeconds: connectAll,
            unexpectedDisconnects: unexpected,
            switchStallP95Ms: Statistics.percentile(stalls, 95), switchStallMaxMs: stalls.max(),
            switchFirstFrameP95Ms: firstFrames.count == switches.count ? Statistics.percentile(firstFrames, 95) : nil,
            switchFirstFrameMaxMs: firstFrames.count == switches.count ? firstFrames.max() : nil,
            singleSessionFps: singleFps, focusedFpsWithAll: focusedFps, idleCpuPercentOfCore: idleCpu,
            peakFootprintBytes: peakFootprint > 0 ? peakFootprint : nil, soakFootprintGrowthPercent: growth,
            threadsBaseline: threadsBaseline, threadsAfterDisconnect: threadsAfter,
            productionDroppedInputEvents: productionDropped, productionInputAttempts: 0)
        if switches.count != firstFrames.count {
            notes.append("\(switches.count - firstFrames.count) switch(es) delivered no frame within 1 s.")
        }
        try writeReport(args: args, secrets: secrets, dryRun: dryRun, mode: "headless (RDPSession)", measurements: measurements,
                        sessions: outcomes, switches: switches, soakSeconds: soakDuration,
                        productionSeconds: productionSeconds, substitutesUsed: substitutesUsed, notes: notes)
    }

    /// The production machines `plan` may connect, in order: its slots, then its spares. Empty
    /// for a plan without production (a dry run), in which case the source is not even read.
    static func productionPool(for plan: LoadPlan, host: TestHostContext, secrets: inout SecretGuard) throws -> [LoadCandidate] {
        guard plan.contactsProduction else { return [] }
        let pool = try productionPool(host: host, secrets: &secrets)
        guard pool.count >= plan.productionSlots else {
            throw HarnessError("Only \(pool.count) eligible production hosts in the load-test source, need \(plan.productionSlots)")
        }
        return Array(pool.prefix(plan.productionSlots + plan.maxSubstitutes))
    }

    /// The production pool from the mRemoteNG file named by `loadTestSource`, never the test VPS.
    private static func productionPool(host: TestHostContext, secrets: inout SecretGuard) throws -> [LoadCandidate] {
        guard let source = host.config.loadTestSource, !source.isEmpty else {
            throw HarnessError("test-host.json has no loadTestSource")
        }
        let path = (source as NSString).expandingTildeInPath
        let data: Data
        do { data = try Data(contentsOf: URL(fileURLWithPath: path)) } catch {
            throw HarnessError("The load-test source file could not be read")
        }
        let result: ImportResult
        do { result = try MRemoteNGImporter.load(data, masterPassword: nil) } catch {
            throw HarnessError("The load-test source could not be imported: \(error.localizedDescription)")
        }
        let pool = HostSelection.candidates(from: result, excludingHost: host.config.host)
        // Every host, user and password in the file is kept out of reports, used or not.
        for candidate in HostSelection.candidates(from: result, excludingHost: "") {
            secrets.addSubstring(candidate.host)
            secrets.addSubstring(candidate.password)
            secrets.addToken(candidate.username)
        }
        return pool
    }

    static func activeSessions(_ probes: [SessionProbe], focused: SessionProbe, aliases: [ObjectIdentifier: String]) -> [SessionProbe] {
        // For each alias keep the latest attempt (a substitute replaces a failed slot).
        var latest: [String: SessionProbe] = [:]
        var order: [String] = []
        for probe in probes {
            let alias = aliases[ObjectIdentifier(probe)] ?? "?"
            if latest[alias] == nil { order.append(alias) }
            if latest[alias] == nil || probe.isConnected || !(latest[alias]!.isConnected) { latest[alias] = probe }
        }
        return order.compactMap { latest[$0] }
    }

    static func isLoss(_ state: SessionState) -> Bool {
        switch state {
        case .disconnected, .failed, .reconnecting: return true
        default: return false
        }
    }

    static func isReplaced(_ state: SessionState) -> Bool {
        if case let .disconnected(reason) = state { return reason?.contains("another connection") ?? false }
        return false
    }

    /// Delivered frames per second under the scrolling workload, over 15 s.
    static func measureWorkloadFps(on probe: SessionProbe) -> Double? {
        guard RemoteKeys.startScrollingWorkload(seconds: 30, on: probe) else { return nil }
        spin(5)
        let startFrames = probe.frames
        let start = HostClock.nowSeconds()
        spin(15)
        let elapsed = HostClock.nowSeconds() - start
        spin(12) // let the workload window close itself before the next phase
        guard elapsed > 0, probe.isConnected else { return nil }
        let fps = Double(probe.frames - startFrames) / elapsed
        Log.info(String(format: "%@ fps under workload: %.1f", probe.label, fps))
        return fps
    }

    static func measureSwitch(from old: SessionProbe, to new: SessionProbe, alias: String,
                              monitor: MainThreadStallMonitor) -> SwitchSample {
        var firstFrame: Double?
        let start = HostClock.nowSeconds()
        new.onFrame = { _, time in if firstFrame == nil { firstFrame = time } }
        old.controller.setVisible(false)
        new.controller.setVisible(true)
        spin(1.0) { firstFrame != nil }
        spin(max(0, 1.2 - (HostClock.nowSeconds() - start)))
        new.onFrame = nil
        let end = HostClock.nowSeconds()
        return SwitchSample(to: alias, stallMs: monitor.maxStallMs(from: start, to: end),
                            firstFrameMs: firstFrame.map { ($0 - start) * 1000 })
    }

    static func writeReport(args: Arguments, secrets: SecretGuard, dryRun: Bool, mode: String, measurements: LoadMeasurements,
                            sessions: [SessionOutcome], switches: [SwitchSample], soakSeconds: Double,
                            productionSeconds: Double?, substitutesUsed: Int, notes: [String]) throws {
        let checks = LoadEvaluation.checks(measurements)
        var verdict = Verdict.combine(checks.map(\.verdict))
        var allNotes = notes
        if let overrun = ProductionTimeLimit.overrunNote(productionSeconds: productionSeconds) { allNotes.append(overrun) }
        if dryRun {
            allNotes.insert("Dry run with the test VPS only: production hosts were not contacted. Not a load-test result.", at: 0)
            if verdict == .pass { verdict = .partial }
        }
        let failing = checks.filter { $0.verdict != .pass }.map(\.name)
        let summary = failing.isEmpty ? "All load checks passed" : "Not passing: " + failing.joined(separator: ", ")
        let result = Result(measurements: measurements, checks: checks, sessions: sessions, switches: switches,
                            soakSeconds: soakSeconds, productionConnectedSeconds: productionSeconds, substitutesUsed: substitutesUsed)
        var body = "## Checks\n\n" + Markdown.table(["Check", "Value", "Threshold", "Verdict"],
                                                     checks.map { [$0.name, $0.value, $0.threshold, $0.verdict.rawValue] })
        body += "## Sessions\n\n" + Markdown.table(
            ["Session", "Connected", "Connect time", "Final state", "Dropped input", "Unexpected drop", "Substitute"],
            sessions.map { [$0.alias, $0.connected ? "yes" : "no", $0.connectSeconds.map { String(format: "%.1f s", $0) } ?? "–",
                            $0.finalState, "\($0.droppedInputEvents)",
                            $0.unexpectedDisconnect ? "yes" : ($0.replacedByOtherConnection ? "replaced (excluded)" : "no"),
                            $0.substitute ? "yes" : "no"] })
        body += String(format: "Soak: %.0f s. Production connected time: %@. Substitutes used: %d.\n",
                       soakSeconds, productionSeconds.map { String(format: "%.0f s", $0) } ?? "none", substitutesUsed)
        body += "Production sessions: view-only, clipboard and audio off, fixed 1280×800, one connect attempt, normal disconnect, hidden, never captured.\n"
        try args.reportWriter(secrets: secrets).write(subcommand: dryRun ? "load-dryrun" : "load", verdict: verdict, summary: summary,
                                                       mode: mode, notes: allNotes, result: result, markdownBody: body)
    }
}
