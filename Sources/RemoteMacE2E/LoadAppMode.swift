import AppKit
import Foundation

/// The load test driven through the real app: tabs, Metal presentation and the app's own
/// main thread. Production tabs are view-only; the harness types only into the focused
/// test-VPS tab and parks the mouse outside the window whenever a production tab is focused.
/// Only the machines `LoadPlan` lists get a tab: a dry run has the test-VPS tab alone, and the
/// app is never given a production credential then.
enum LoadAppMode {
    static func run(_ plan: LoadPlan, args: Arguments) throws {
        precondition(plan.mode == .app)
        let hostCount = plan.hostCount
        let soakSeconds = plan.soakSeconds
        let switchCount = plan.switchCount
        let stagger = plan.stagger

        let host = try TestHostContext.load()
        var secrets = SecretGuard()
        host.addSecrets(to: &secrets)
        try Preflight.requireGUI(needsCapture: false)
        Caffeinate.start()
        Pasteboard.saveAndRestoreOnExit()
        let pool = try LoadCommand.productionPool(for: plan, host: host, secrets: &secrets)
        var notes = ["Driven through RemoteMac.app; switch timings and frame rates come from the app's --e2e-events instrumentation."]

        // Tabs: test-vps, vps-01…, then substitutes vps-sub1… (names are the only labels that leave the app).
        // The test-VPS tab keeps its clipboard: the harness agent answers through it.
        var tabs = [RemoteMacAppDriver.Tab.testHost(host, clipboard: true)]
        let primaries = Array(pool.prefix(plan.productionSlots))
        let spares = Array(pool.dropFirst(plan.productionSlots).prefix(plan.maxSubstitutes))
        func productionTab(_ candidate: LoadCandidate, alias: String) -> RemoteMacAppDriver.Tab {
            .init(alias: alias, host: candidate.host, port: candidate.port, username: candidate.username, domain: candidate.domain,
                  password: candidate.password, clipboard: false, audio: false, dynamicResolution: false, viewOnly: true)
        }
        tabs += zip(plan.productionAliases, primaries).map { productionTab($1, alias: $0) }
        let spareTabs = zip(plan.substituteAliases, spares).map { productionTab($1, alias: $0) }
        // The labels the app is given must be a subset of what the operator confirmed.
        guard Set((tabs + spareTabs).map(\.alias)).isSubset(of: Set(plan.plannedConnections)) else {
            throw HarnessError("Internal error: a tab is not in the confirmed connection plan; nothing was connected")
        }
        var productionLimit = ProductionTimeLimit()
        func productionMayContinue() -> Bool { productionLimit.allowsProductionWork(at: HostClock.nowSeconds()) }

        let driver = RemoteMacAppDriver(appURL: plan.appPath.map { URL(fileURLWithPath: $0) } ?? RemoteMacAppDriver.defaultAppURL())
        let agent = RemoteAgent()
        try agent.startLoader(host)
        try driver.launchOpeningFirst(tabs: tabs + spareTabs)
        guard let pid = driver.pid, let window = driver.mainWindow() else { throw HarnessError("RemoteMac showed no window") }
        let frame = LatencyCommand.windowFrame()
        AX.setFrame(window, frame)
        let parking = CGPoint(x: frame.maxX + 40 < (NSScreen.main?.frame.maxX ?? frame.maxX) ? frame.maxX + 40 : 2, y: 2)
        guard driver.waitForConnections(["test-vps"], timeout: 60).contains("test-vps") else {
            throw HarnessError("RemoteMac did not connect to the test VPS")
        }
        Frontmost.activate(pid)
        try agent.awaitReady()
        notes.append("Remote foreground window before the run: title hash \(agent.originalForegroundHash ?? "unknown"); restored by the agent at the end.")

        func fps(of alias: String, seconds: Double) -> Double? {
            let start = HostClock.nowSeconds()
            spin(seconds) { driver.pollEvents(); return false }
            let values = driver.events.filter { $0.tab == alias && $0.t >= start && $0.fps != nil }.compactMap(\.fps)
            return Statistics.mean(values)
        }
        func workloadFps() throws -> Double? {
            KeyInjector.moveMouse(to: parking)
            Frontmost.activate(pid)
            // The agent launches its own self-closing PowerShell window: nothing is typed.
            _ = try agent.call("workload 30", timeout: 15)
            spin(5)
            let value = fps(of: "test-vps", seconds: 15)
            spin(12)
            return value
        }

        let singleFps = try workloadFps()
        let threadsBaseline = ProcessMetrics.sample(pid: pid)?.threads

        // Staggered connect through the control channel; one attempt per host.
        let staggerStart = HostClock.nowSeconds()
        var openOrder = ["test-vps"]
        for tab in tabs.dropFirst() {
            spin(stagger) { driver.pollEvents(); return false }
            productionLimit.productionStarted(at: HostClock.nowSeconds())
            try driver.send("open \(tab.id.uuidString)")
            openOrder.append(tab.alias)
        }
        var connected = driver.waitForConnections(openOrder, timeout: max(5, 60 - (HostClock.nowSeconds() - staggerStart)))
        var substitutesUsed = 0
        var activeAliases = openOrder
        for (index, alias) in openOrder.enumerated() where !connected.contains(alias) && alias != "test-vps" {
            guard substitutesUsed < spareTabs.count else { break }
            let spare = spareTabs[substitutesUsed]
            substitutesUsed += 1
            notes.append("\(alias) did not connect (\(driver.latestState(of: alias) ?? "no state")); substituted by \(spare.alias).")
            productionLimit.productionStarted(at: HostClock.nowSeconds())
            try driver.send("open \(spare.id.uuidString)")
            connected.formUnion(driver.waitForConnections([spare.alias], timeout: 30))
            activeAliases[index] = spare.alias
            spin(stagger)
        }
        let connectedAliases = activeAliases.filter { connected.contains($0) }
        let connectAll: Double? = connectedAliases.count == hostCount
            ? connectedAliases.compactMap { alias in driver.events.first { $0.tab == alias && $0.state == "connected" }?.t }.max().map { $0 - staggerStart }
            : nil

        // Tab order in the app equals the open order, failed tabs included.
        let allOpened = openOrder + spareTabs.prefix(substitutesUsed).map(\.alias)
        let tabIndex = Dictionary(uniqueKeysWithValues: allOpened.enumerated().map { ($1, $0 + 1) })
        KeyInjector.moveMouse(to: parking)
        try driver.send("select-tab 1")
        spin(1)

        let soakStart = HostClock.nowSeconds()
        let footprintStart = ProcessMetrics.sample(pid: pid)
        var peak = footprintStart?.footprintBytes ?? 0
        func trackPeak() { if let s = ProcessMetrics.sample(pid: pid) { peak = max(peak, s.footprintBytes) } }
        let cpuStart = ProcessMetrics.sample(pid: pid)
        spin(60) { driver.pollEvents(); return false }
        let cpuEnd = ProcessMetrics.sample(pid: pid)
        let idleCpu = cpuStart.flatMap { s in cpuEnd.flatMap { ProcessMetrics.cpuPercent(from: s, to: $0) } }
        trackPeak()
        let focusedFps = try workloadFps()
        trackPeak()

        var switches: [LoadCommand.SwitchSample] = []
        let rotation = connectedAliases
        if rotation.count >= 2 {
            KeyInjector.moveMouse(to: parking)
            var current = "test-vps"
            for index in 1...switchCount {
                guard productionMayContinue() else {
                    notes.append("Tab switching stopped early to stay under the 15-minute production limit.")
                    break
                }
                let target = rotation[index % rotation.count]
                guard target != current, let n = tabIndex[target] else { continue }
                let sent = HostClock.nowSeconds()
                try driver.send("select-tab \(n)")
                var event: RemoteMacAppDriver.Event?
                spin(1.5) {
                    driver.pollEvents()
                    event = driver.events.last { $0.event == "switch" && $0.to == target && $0.t >= sent - 0.5 && $0.firstPresentAt != nil }
                    return event != nil
                }
                spin(0.3)
                let firstFrame = event.flatMap { e in e.firstPresentAt.flatMap { p in e.commandAt.map { (p - $0) * 1000 } } }
                switches.append(.init(to: target, stallMs: event?.mainStallMaxMs ?? 0, firstFrameMs: firstFrame))
                if event == nil { notes.append("No switch event for \(target).") }
                current = target
            }
            try driver.send("select-tab 1")
        }

        func soakTimeLeft() -> Double { soakSeconds - (HostClock.nowSeconds() - soakStart) }
        while soakTimeLeft() > 0, productionMayContinue() {
            spin(min(10, soakTimeLeft())) { driver.pollEvents(); return false }
            trackPeak()
        }
        if soakTimeLeft() > 1 {
            notes.append(String(format: "Soak cut to %.0f s to respect the 15-minute production limit.", soakSeconds - soakTimeLeft()))
        }
        let footprintEnd = ProcessMetrics.sample(pid: pid)
        driver.pollEvents()
        let soakEnd = HostClock.nowSeconds()

        var outcomes: [LoadCommand.SessionOutcome] = []
        var unexpected = 0
        var dropped = 0
        for alias in allOpened {
            let tabEvents = driver.events.filter { $0.tab == alias }
            let connectedAt = tabEvents.first { $0.state == "connected" }?.t
            let lost = connectedAt.flatMap { start in
                tabEvents.first { $0.t > start && $0.t <= soakEnd && ($0.state?.hasPrefix("disconnected") == true || $0.state?.hasPrefix("failed") == true || $0.state?.hasPrefix("reconnecting") == true) }
            }
            let replaced = lost?.state?.contains("another connection") ?? false
            if lost != nil, !replaced { unexpected += 1 }
            let droppedHere = tabEvents.compactMap(\.droppedInputEvents).max() ?? 0
            if alias != "test-vps" { dropped += droppedHere }
            outcomes.append(.init(alias: alias, connected: connectedAt != nil, connectSeconds: nil,
                                  finalState: driver.latestState(of: alias) ?? "none", droppedInputEvents: droppedHere,
                                  unexpectedDisconnect: lost != nil && !replaced, replacedByOtherConnection: replaced,
                                  substitute: alias.hasPrefix("vps-sub")))
        }

        // Close production tabs from the right (normal disconnect) first, so they go inside the
        // production limit, then quit the agent and measure threads.
        try? driver.send("select-tab 1")
        spin(1)
        let productionIndexes = tabIndex.filter { $0.key != LoadPlan.testHostAlias }.map(\.value).sorted(by: >)
        for n in productionIndexes {
            try driver.send("close-tab \(n)")
            spin(0.5)
        }
        let productionSeconds = productionLimit.elapsed(at: HostClock.nowSeconds())
        _ = try? agent.call("quit", timeout: 30)
        spin(10) { driver.pollEvents(); return false }
        let threadsAfter = ProcessMetrics.sample(pid: pid)?.threads
        driver.quit()

        let growth: Double? = {
            guard let s = footprintStart?.footprintBytes, let e = footprintEnd?.footprintBytes, s > 0 else { return nil }
            return (Double(e) - Double(s)) / Double(s) * 100
        }()
        let stalls = switches.map(\.stallMs)
        let firstFrames = switches.compactMap(\.firstFrameMs)
        let measurements = LoadMeasurements(
            sessionsTarget: hostCount, sessionsConnected: connectedAliases.count, connectAllSeconds: connectAll,
            unexpectedDisconnects: unexpected, switchStallP95Ms: Statistics.percentile(stalls, 95), switchStallMaxMs: stalls.max(),
            switchFirstFrameP95Ms: firstFrames.count == switches.count ? Statistics.percentile(firstFrames, 95) : nil,
            switchFirstFrameMaxMs: firstFrames.count == switches.count ? firstFrames.max() : nil,
            singleSessionFps: singleFps, focusedFpsWithAll: focusedFps, idleCpuPercentOfCore: idleCpu,
            peakFootprintBytes: peak > 0 ? peak : nil, soakFootprintGrowthPercent: growth,
            threadsBaseline: threadsBaseline, threadsAfterDisconnect: threadsAfter,
            productionDroppedInputEvents: dropped, productionInputAttempts: 0)
        try LoadCommand.writeReport(args: args, secrets: secrets, dryRun: plan.dryRun, mode: "GUI (RemoteMac.app)", measurements: measurements,
                                    sessions: outcomes, switches: switches, soakSeconds: soakEnd - soakStart,
                                    productionSeconds: productionSeconds, substitutesUsed: substitutesUsed, notes: notes)
    }
}

extension RemoteMacAppDriver {
    /// Launches with every tab in the store but opens only the first; the rest are opened one
    /// by one with the `open <uuid>` control command to keep the 2 s stagger.
    func launchOpeningFirst(tabs: [Tab]) throws {
        try launch(tabs: tabs, openCount: 1)
    }
}
