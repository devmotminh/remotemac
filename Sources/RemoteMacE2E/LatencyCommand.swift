import AppKit
import Foundation

/// Keystroke-to-photon and scroll-to-photon latency, RemoteMac against Windows App on the test
/// VPS. The two clients share one Windows session, so they are never
/// connected at the same time.
enum LatencyCommand {
    enum TestKind: String, Codable, CaseIterable {
        case typing
        case scroll
    }

    struct TestResult: Codable {
        var test: TestKind
        var samples: [String: [Double]]
        var timeouts: [String: Int]
        var summaries: [String: LatencySummary]
        var comparison: LatencyComparison?
        var verdict: Verdict
        var reason: String
    }

    struct Result: Codable {
        var refreshRateHz: Double
        var frameIntervalMs: Double
        var threshold: Int
        var windowFramePoints: [Double]
        var schedule: [ABBABlock]
        var seed: UInt64
        var tests: [TestResult]
        var windowsAppMode: String
    }

    private struct Envelope: Decodable {
        var result: Result
    }

    static let windowsAppAttempts = 3

    static func run(_ args: Arguments) throws {
        try args.rejectUnknown(["client", "test", "trials", "warmups", "threshold", "seed", "attach", "compare", "skip-setup", "app"])
        let clientArg = (args.string("client") ?? "both").replacingOccurrences(of: "windows-app", with: "windowsapp")
        guard ["both", "remotemac", "windowsapp"].contains(clientArg) else { throw HarnessError("--client must be remotemac, windowsapp or both") }
        let testArg = args.string("test") ?? "both"
        let tests: [TestKind] = testArg == "both" ? TestKind.allCases : [TestKind(rawValue: testArg)].compactMap { $0 }
        guard !tests.isEmpty else { throw HarnessError("--test must be typing, scroll or both") }
        let trials = try args.int("trials", default: ABBASchedule.defaultTrialsPerBlock)
        let warmups = try args.int("warmups", default: ABBASchedule.defaultWarmups)
        let threshold = try args.int("threshold", default: PixelChange.defaultThreshold)
        let seed = UInt64(try args.int("seed", default: Int(Date().timeIntervalSince1970)))
        try OperatorConfirmation.require(machines: "the test VPS (test-vps), through RemoteMac and Windows App in turn",
                                         actions: "type into the test VPS through the Run dialog and a PowerShell agent confined to windows it opens, and send about 200 keystrokes and scroll steps to its own Notepad")
        let attach = args.flag("attach")
        let appURL = args.string("app").map { URL(fileURLWithPath: $0) } ?? RemoteMacAppDriver.defaultAppURL()

        let host = try TestHostContext.load()
        var secrets = SecretGuard()
        host.addSecrets(to: &secrets)
        let writer = args.reportWriter(secrets: secrets)

        do {
            try Preflight.requireGUI(needsCapture: true)
        } catch let pending as PendingUser {
            try writePending(writer, reason: pending.description)
            return
        }
        Caffeinate.start()
        Pasteboard.saveAndRestoreOnExit()

        let frame = windowFrame()
        let schedule: [ABBABlock]
        switch clientArg {
        case "remotemac": schedule = ABBASchedule.blocks(first: .remotemac, second: .remotemac, trialsPerBlock: trials, warmups: warmups).prefix(2).map { $0 }
        case "windowsapp": schedule = ABBASchedule.blocks(first: .windowsapp, second: .windowsapp, trialsPerBlock: trials, warmups: warmups).prefix(2).map { $0 }
        default: schedule = ABBASchedule.blocks(first: .remotemac, second: .windowsapp, trialsPerBlock: trials, warmups: warmups)
        }

        var notes: [String] = []
        var samples: [TestKind: [ClientID: [Double]]] = [:]
        var timeouts: [TestKind: [ClientID: Int]] = [:]
        var windowsAppMode = clientArg == "remotemac" ? "not run" : (attach ? "attached (connected by the user)" : "driven")
        var windowsAppUsable = clientArg != "remotemac"
        var refreshRate = Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
        var setupDone = Set<TestKind>()
        var abortReason: String?
        let remoteMac = RemoteMacClientSession(appURL: appURL)
        let windowsApp = WindowsAppDriver()
        let agent = RemoteAgent()
        var loaderStarted = false
        var agentReady = false
        let region = CGRect(x: frame.minX + frame.width * 0.02, y: frame.minY + frame.height * 0.14,
                            width: frame.width * 0.5, height: frame.height * 0.4)
        let centre = CGPoint(x: region.midX, y: region.midY)

        /// The agent is started once, before the first client connects, and answers through
        /// whichever client is connected (both redirect the clipboard).
        func startLoaderOnce() throws {
            guard !loaderStarted else { return }
            try agent.startLoader(host)
            loaderStarted = true
        }
        func agentReadyOnce(_ pid: pid_t) throws {
            guard !agentReady else { return }
            Frontmost.activate(pid)
            try agent.awaitReady()
            agentReady = true
            notes.append("Remote foreground window before the run: title hash \(agent.originalForegroundHash ?? "unknown"); restored by the agent at the end.")
        }

        do {
            for (testIndex, test) in tests.enumerated() {
                let jitter = ABBASchedule.jitterMilliseconds(count: schedule.reduce(0) { $0 + $1.trials + $1.warmups }, seed: seed &+ UInt64(testIndex))
                var jitterIndex = 0
                for block in schedule {
                    // Connect exactly one client.
                    let pid: pid_t
                    switch block.client {
                    case .remotemac:
                        windowsApp.disconnect()
                        try startLoaderOnce()
                        try remoteMac.open(host, frame: frame)
                        guard let p = remoteMac.pid else { throw HarnessError("RemoteMac is not running") }
                        pid = p
                    case .windowsapp:
                        guard windowsAppUsable else { continue }
                        remoteMac.close()
                        spin(2)
                        try startLoaderOnce()
                        if let p = connectWindowsApp(windowsApp, host: host, frame: frame, attach: attach, notes: &notes) {
                            pid = p
                        } else {
                            windowsAppUsable = false
                            windowsAppMode = "PENDING-USER (could not be driven)"
                            continue
                        }
                    }
                    do {
                        try agentReadyOnce(pid)
                        if !setupDone.contains(test), !args.flag("skip-setup") {
                            try setUpNotepad(for: test, agent: agent, pid: pid)
                            setupDone.insert(test)
                        }

                        Log.info("\(test.rawValue) block \(block.index + 1)/\(schedule.count): \(block.client.displayName)")
                        let capture = ScreenRegionCapture(region: region, threshold: threshold)
                        refreshRate = capture.refreshRate
                        try capture.start()
                        defer { capture.stop() }
                        Frontmost.activate(pid)
                        try agent.requireForeground("notepad")
                        if test == .scroll { KeyInjector.moveMouse(to: centre) }
                        capture.waitForStable(quiet: 0.5, timeout: 4)

                        // Notepad opens at the top of the file, so scrolling starts downwards.
                        var direction: Int32 = -1
                        for index in 0..<(block.warmups + block.trials) {
                            if Frontmost.pid() != pid, !Frontmost.activate(pid) {
                                throw HarnessError("\(block.client.displayName) lost focus and could not be re-activated")
                            }
                            // Every keystroke batch goes only to the harness's own Notepad.
                            try agent.requireForeground("notepad")
                            spin(Double(jitter[jitterIndex % jitter.count]) / 1000)
                            jitterIndex += 1
                            capture.waitForStable()
                            let latency: Double?
                            switch test {
                            case .typing:
                                latency = capture.trial { KeyInjector.press(VirtualKey.m) }
                                spin(0.15)
                                KeyInjector.press(VirtualKey.delete)
                            case .scroll:
                                let lines = 3 * direction
                                latency = capture.trial { KeyInjector.scroll(lines: lines, at: centre) }
                                direction = -direction
                            }
                            capture.waitForStable(quiet: 0.25, timeout: 2)
                            guard index >= block.warmups else { continue }
                            if let latency {
                                samples[test, default: [:]][block.client, default: []].append(latency)
                            } else {
                                timeouts[test, default: [:]][block.client, default: 0] += 1
                            }
                        }
                    } catch let unreachable as AgentUnreachable where block.client == .windowsapp {
                        // Without the agent the foreground cannot be checked, so nothing more is typed through Windows App.
                        notes.append("Windows App: \(unreachable.description); its half is PENDING-USER.")
                        windowsAppUsable = false
                        windowsAppMode = "PENDING-USER (foreground could not be verified through its clipboard)"
                    }
                    if block.client == .windowsapp, !attach { windowsApp.disconnect() }
                }
            }
        } catch {
            guard let reason = SafetyStop.reason(error) else {
                windowsApp.disconnect()
                if agentReady, remoteMac.isOpen { _ = try? agent.call("quit", timeout: 30) }
                remoteMac.close()
                throw error
            }
            abortReason = reason
            notes.append(reason)
        }
        // The agent closes its Notepad, deletes its temp files and restores the original foreground.
        if agentReady {
            if !remoteMac.isOpen, windowsApp.window == nil, clientArg != "windowsapp" { try? remoteMac.open(host, frame: frame) }
            if let pid = remoteMac.isOpen ? remoteMac.pid : windowsApp.pid { Frontmost.activate(pid) }
            _ = try? agent.call("quit", timeout: 30)
        }
        windowsApp.disconnect()
        remoteMac.close()

        // Optional comparison against an earlier run (the user-run Windows App half, or vice versa).
        var earlier: Result?
        if let path = args.string("compare") {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            earlier = try JSONDecoder().decode(Envelope.self, from: data).result
            notes.append("Compared with an earlier run (\(URL(fileURLWithPath: path).lastPathComponent)); the two halves were not interleaved ABBA.")
        }

        let frameInterval = 1000 / refreshRate
        var results: [TestResult] = []
        for test in tests {
            var bySample: [ClientID: [Double]] = samples[test] ?? [:]
            var byTimeout: [ClientID: Int] = timeouts[test] ?? [:]
            if let previous = earlier?.tests.first(where: { $0.test == test }) {
                for client in ClientID.allCases where bySample[client] == nil {
                    if let values = previous.samples[client.rawValue] { bySample[client] = values }
                    if let count = previous.timeouts[client.rawValue] { byTimeout[client] = count }
                }
            }
            var summaries: [String: LatencySummary] = [:]
            for client in ClientID.allCases where bySample[client] != nil || byTimeout[client] != nil {
                summaries[client.rawValue] = Statistics.summarize(bySample[client] ?? [], timeouts: byTimeout[client] ?? 0)
            }
            var comparison: LatencyComparison?
            let verdict: Verdict
            let reason: String
            if let a = summaries[ClientID.remotemac.rawValue], let b = summaries[ClientID.windowsapp.rawValue] {
                let c = LatencyComparison(remotemac: a, windowsApp: b, frameIntervalMs: frameInterval)
                comparison = c
                verdict = c.verdict
                reason = c.reason
            } else {
                verdict = .pendingUser
                reason = summaries[ClientID.remotemac.rawValue] == nil
                    ? "RemoteMac half missing"
                    : "Windows App half missing: run scripts/e2e-latency.sh --client windowsapp --attach --compare <this report's JSON>"
            }
            results.append(TestResult(test: test, samples: Dictionary(uniqueKeysWithValues: bySample.map { ($0.key.rawValue, $0.value) }),
                                      timeouts: Dictionary(uniqueKeysWithValues: byTimeout.map { ($0.key.rawValue, $0.value) }),
                                      summaries: summaries, comparison: comparison, verdict: verdict, reason: reason))
        }
        notes.append("RemoteMac's internal breakdown (input→send, receive→decode, decode→present) is not exposed by the app's e2e events; not logged.")

        let result = Result(refreshRateHz: refreshRate, frameIntervalMs: frameInterval, threshold: threshold,
                            windowFramePoints: [frame.minX, frame.minY, frame.width, frame.height], schedule: schedule, seed: seed,
                            tests: results, windowsAppMode: windowsAppMode)
        var verdicts = results.map(\.verdict)
        if abortReason != nil { verdicts.append(.partial) }
        let verdict = Verdict.combine(verdicts)
        var body = String(format: "Display %.0f Hz (frame interval %.1f ms). Threshold %d changed pixels. Window %.0f×%.0f pt.\n\n",
                          refreshRate, frameInterval, threshold, frame.width, frame.height)
        for test in results {
            body += "## \(test.test.rawValue)\n\n"
            body += Markdown.table(["Client", "n", "Timeouts", "Median ms", "p95 ms", "Min ms", "Std dev ms"],
                                   ClientID.allCases.compactMap { client in
                                       test.summaries[client.rawValue].map { s in
                                           [client.displayName, "\(s.count)", "\(s.timeouts)", Markdown.ms(s.medianMs), Markdown.ms(s.p95Ms),
                                            Markdown.ms(s.minMs), Markdown.ms(s.stddevMs)]
                                       }
                                   })
            if let c = test.comparison {
                body += "Bounds: median ≤ \(Markdown.ms(c.medianBoundMs)) ms, p95 ≤ \(Markdown.ms(c.p95BoundMs)) ms. "
            }
            body += "**\(test.verdict.rawValue)**: \(test.reason)\n\n"
        }
        body += "Method: CGEvent (HID tap) → ScreenCaptureKit region at the display rate; t1 = first complete frame with > \(threshold) changed pixels against the pre-injection frame. ABBA blocks of \(trials) after \(warmups) warm-ups; 300–700 ms jitter; > 1000 ms is a timeout.\n"
        try writer.write(subcommand: "latency", verdict: verdict, summary: abortReason ?? results.map { "\($0.test.rawValue): \($0.verdict.rawValue)" }.joined(separator: ", "),
                         mode: "GUI (RemoteMac.app + Windows App: \(windowsAppMode))", notes: notes, result: result, markdownBody: body)
    }

    /// The same window frame for both clients, inside the main screen's visible area.
    static func windowFrame() -> CGRect {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return CGRect(x: 60, y: 60, width: 1280, height: 800) }
        let visible = screen.visibleFrame
        let full = screen.frame
        let width = min(1280, visible.width - 40)
        let height = min(800, visible.height - 40)
        // AX uses a top-left origin: convert from AppKit's bottom-left.
        let top = full.maxY - visible.maxY + 20
        return CGRect(x: visible.minX + 20, y: top, width: width.rounded(), height: height.rounded())
    }

    private static func connectWindowsApp(_ driver: WindowsAppDriver, host: TestHostContext, frame: CGRect, attach: Bool,
                                          notes: inout [String]) -> pid_t? {
        // One password entry for all attempts: a retry after an error never types it again.
        driver.beginConnection()
        for attempt in 1...windowsAppAttempts {
            do {
                if attach { try driver.attach(frame: frame) } else { try driver.connect(host, frame: frame) }
                return driver.pid
            } catch let pending as PendingUser {
                notes.append("Windows App: \(pending.description)")
                return nil
            } catch {
                notes.append("Windows App attempt \(attempt): \(error)")
                driver.disconnect()
                spin(3)
            }
        }
        return nil
    }

    /// The agent's own Notepad on the test VPS, maximised, then zoomed with Ctrl+= (Control is
    /// Ctrl in both clients); for scrolling it opens a file of 500 numbered lines.
    private static func setUpNotepad(for test: TestKind, agent: RemoteAgent, pid: pid_t) throws {
        Frontmost.activate(pid)
        _ = try agent.call("close-notepad", timeout: 15)
        try agent.open(test == .typing ? "open-notepad typing 0" : "open-notepad scroll 500", target: "notepad")
        try agent.requireForeground("notepad")
        KeyInjector.press(29, modifiers: .control) // Ctrl+0: reset zoom
        spin(0.2)
        for _ in 0..<40 {
            KeyInjector.press(VirtualKey.equal, modifiers: .control) // Ctrl+= zooms in 10%
            spin(0.05)
        }
        spin(1)
    }

    private static func writePending(_ writer: ReportWriter, reason: String) throws {
        struct Empty: Encodable {}
        try writer.write(subcommand: "latency", verdict: .pendingUser, summary: reason, mode: "GUI", notes: [], result: Empty(),
                         markdownBody: "Rerun `scripts/e2e-latency.sh` once the condition above is fixed.\n")
    }
}
