import ConnectionKit
import Foundation

/// Unit checks of the harness's pure logic, run with `RemoteMacE2E selftest`. They live in the
/// executable because the package has no test target for it; they need no network and no GUI.
enum SelfTest {
    private struct Checker {
        var passed = 0
        var failures: [String] = []

        mutating func expect(_ condition: @autoclosure () throws -> Bool, _ name: String, line: Int = #line) {
            do {
                if try condition() {
                    passed += 1
                } else {
                    failures.append("\(name) (SelfTest.swift:\(line))")
                }
            } catch {
                failures.append("\(name) threw \(error) (SelfTest.swift:\(line))")
            }
        }

        mutating func near(_ value: Double?, _ expected: Double, _ name: String, tolerance: Double = 1e-6, line: Int = #line) {
            expect(value.map { abs($0 - expected) <= tolerance } ?? false, "\(name): got \(value.map { "\($0)" } ?? "nil"), want \(expected)", line: line)
        }
    }

    static func run() -> Int32 {
        var c = Checker()
        statistics(&c)
        schedule(&c)
        pixels(&c)
        text(&c)
        telex(&c)
        layout(&c)
        hosts(&c)
        secrets(&c)
        verdicts(&c)
        clipboard(&c)
        arguments(&c)
        loadPlan(&c)
        agent(&c)
        for failure in c.failures { print("FAIL \(failure)") }
        print("selftest: \(c.passed) passed, \(c.failures.count) failed")
        return c.failures.isEmpty ? 0 : 1
    }

    private static func statistics(_ c: inout Checker) {
        c.near(Statistics.median([3, 1, 2]), 2, "median odd")
        c.near(Statistics.median([4, 1, 3, 2]), 2.5, "median even")
        c.near(Statistics.percentile((1...20).map(Double.init), 95), 19.05, "p95 R-7 on 1…20")
        c.near(Statistics.percentile([5], 95), 5, "p95 of one value")
        c.expect(Statistics.percentile([], 50) == nil, "percentile of empty is nil")
        c.near(Statistics.standardDeviation([2, 4, 4, 4, 5, 5, 7, 9]), 2.138089935299395, "sample standard deviation")
        c.expect(Statistics.standardDeviation([1]) == nil, "stddev needs two values")
        let s = Statistics.summarize([10, 20, 30, 40], timeouts: 2)
        c.expect(s.count == 4 && s.timeouts == 2 && s.minMs == 10 && s.maxMs == 40, "summary counts and extremes")
        c.near(s.medianMs, 25, "summary median")
    }

    private static func schedule(_ c: inout Checker) {
        let blocks = ABBASchedule.blocks(first: .remotemac, second: .windowsapp)
        c.expect(blocks.map(\.client) == [.remotemac, .windowsapp, .windowsapp, .remotemac], "ABBA order")
        c.expect(blocks.allSatisfy { $0.trials == 25 && $0.warmups == 5 }, "25 trials and 5 warm-ups per block")
        let perClient = ABBASchedule.trialsPerClient(blocks)
        c.expect(perClient[.remotemac] == 50 && perClient[.windowsapp] == 50, "50 measured trials per client")
        let a = ABBASchedule.jitterMilliseconds(count: 200, seed: 42)
        let b = ABBASchedule.jitterMilliseconds(count: 200, seed: 42)
        c.expect(a == b, "jitter is reproducible from its seed")
        c.expect(a.allSatisfy { (300...700).contains($0) }, "jitter within 300–700 ms")
        c.expect(Set(a).count > 50, "jitter varies")
        c.expect(ABBASchedule.jitterMilliseconds(count: 20, seed: 43) != Array(a.prefix(20)), "different seeds differ")
    }

    private static func frame(width: Int, height: Int, fill: UInt8) -> PixelFrame {
        PixelFrame(width: width, height: height, bytesPerRow: width * 4, data: [UInt8](repeating: fill, count: width * height * 4))
    }

    private static func paint(_ frame: inout PixelFrame, x: Int, y: Int, width: Int, height: Int, value: UInt8) {
        for row in y..<(y + height) {
            for column in x..<(x + width) {
                let i = row * frame.bytesPerRow + column * 4
                frame.data[i] = value; frame.data[i + 1] = value; frame.data[i + 2] = value
            }
        }
    }

    private static func pixels(_ c: inout Checker) {
        let base = frame(width: 400, height: 200, fill: 255)
        var caret = base
        paint(&caret, x: 100, y: 50, width: 2, height: 40, value: 0) // a 2×40 caret
        c.expect(PixelChange.changedPixels(base, caret) == 80, "caret changes 80 pixels")
        c.expect(!PixelChange.exceedsThreshold(base, caret), "caret blink stays under the threshold")
        var glyph = base
        paint(&glyph, x: 10, y: 10, width: 50, height: 40, value: 20) // a 2000-pixel glyph
        c.expect(PixelChange.exceedsThreshold(base, glyph), "a large glyph crosses the threshold")
        var exact = base
        paint(&exact, x: 0, y: 0, width: 50, height: 30, value: 0) // exactly 1500 pixels
        c.expect(!PixelChange.exceedsThreshold(base, exact), "exactly 1500 pixels is not more than the threshold")
        var noisy = base
        for i in stride(from: 0, to: noisy.data.count, by: 4) { noisy.data[i] = 255 - UInt8(i % 25) } // codec-like noise ≤ 24
        c.expect(PixelChange.changedPixels(base, noisy) == 0, "noise under the channel tolerance is ignored")
        c.expect(PixelChange.changedPixels(base, frame(width: 10, height: 10, fill: 0)) == nil, "size mismatch is nil")
        c.expect(PixelChange.changedPixels(base, glyph, stopAt: 10) == 10, "counting stops early")
        // Padded rows (bytesPerRow > width * 4) are handled.
        var padded = PixelFrame(width: 4, height: 2, bytesPerRow: 32, data: [UInt8](repeating: 255, count: 64))
        let tight = PixelFrame(width: 4, height: 2, bytesPerRow: 16, data: [UInt8](repeating: 255, count: 32))
        padded.data[20] = 0 // padding byte of row 0: ignored
        c.expect(PixelChange.changedPixels(tight, padded) == 0, "row padding is ignored")
        padded.data[32] = 0 // first pixel of row 1
        c.expect(PixelChange.changedPixels(tight, padded) == 1, "row stride respected")
        var bytes = base.data
        let f1 = bytes.withUnsafeBytes { PixelChange.fingerprint(base: $0.baseAddress!, width: 400, height: 200, bytesPerRow: 1600) }
        bytes[0] = 7
        let f2 = bytes.withUnsafeBytes { PixelChange.fingerprint(base: $0.baseAddress!, width: 400, height: 200, bytesPerRow: 1600) }
        c.expect(f1 != f2, "fingerprint changes with content")
    }

    private static func text(_ c: inout Checker) {
        let nfc = "Tiếng Việt"
        let nfd = nfc.decomposedStringWithCanonicalMapping
        c.expect(nfc.unicodeScalars.count != nfd.unicodeScalars.count, "fixture really differs in form")
        c.expect(TextVerification.matches(expected: nfc, actual: nfd), "NFD matches NFC")
        c.expect(TextVerification.matches(expected: "a\nb", actual: "a\r\nb\r\n"), "CRLF and a trailing newline normalised")
        c.expect(TextVerification.matches(expected: "đường phố", actual: "đường phố "), "trailing space trimmed")
        c.expect(!TextVerification.matches(expected: "có", actual: "cò"), "a wrong tone fails")
        let d = TextVerification.firstDifference(expected: "abc", actual: "abd")
        c.expect(d?.scalarIndex == 2 && d?.expected.hasPrefix("U+0063") == true, "first difference located")
        c.expect(TextVerification.firstDifference(expected: "ab", actual: "abc")?.expected == "<end>", "extra text reported")
        c.expect(TextVerification.makeSentinel() != TextVerification.makeSentinel(), "sentinels are unique")
    }

    private static func telex(_ c: inout Checker) {
        func keys(_ s: String, _ p: TelexEncoder.TonePlacement = .afterVowel, _ fix: Set<String> = []) -> String {
            (try? TelexEncoder.keys(for: s, placement: p, toneCorrections: fix)) ?? "<error>"
        }
        c.expect(keys("Tiếng") == "Tieesng", "Tiếng after vowel")
        c.expect(keys("Tiếng", .endOfWord) == "Tieengs", "Tiếng end of word")
        c.expect(keys("Việt") == "Vieejt", "Việt")
        c.expect(keys("đường") == "dduwowfng", "đường (ươ cluster)")
        c.expect(keys("người") == "nguwowfi", "người")
        c.expect(keys("ăn uống,") == "awn uoosng,", "ăn uống and punctuation")
        c.expect(keys("có", .afterVowel, ["có"]) == "cofs", "tone correction types a wrong tone first")
        c.expect(keys("Đ Ư Ơ Ă Â Ê Ô") == "DD Uw Ow Aw AA EE OO", "upper-case modified letters")
        c.expect(keys("ứ ừ ử ữ ự") == "uws uwf uwr uwx uwj", "all five tones on ư")
        c.expect(keys("dấu:") == "daasu:", "dấu")
        c.expect(keys("Nam") == "Nam", "plain word unchanged")
        let all = TelexCommand.sampleLines.joined(separator: "\n")
        c.expect((try? TelexEncoder.keys(for: all)) != nil, "the full sample encodes")
        c.expect((try? ABCLayout.strokes(for: TelexEncoder.keys(for: all, toneCorrections: TelexCommand.toneCorrections))) != nil,
                 "the Telex keys are all ABC keys")
        c.expect((try? TelexEncoder.keys(for: "日本")) == nil, "non-Vietnamese letters are rejected")
        // Required coverage: all tones, the modified vowels, upper case, ươ.
        let scalars = Set(all.unicodeScalars.map(\.value))
        let tones: [UInt32] = [0x301, 0x300, 0x309, 0x303, 0x323]
        let untoned = String(String.UnicodeScalarView(all.decomposedStringWithCanonicalMapping.unicodeScalars.filter {
            !tones.contains($0.value)
        })).precomposedStringWithCanonicalMapping
        for required in ["ư", "ơ", "ă", "â", "ê", "ô", "đ", "Đ", "ươ"] {
            c.expect(untoned.contains(required), "sample contains \(required)")
        }
        let decomposed = Set(all.decomposedStringWithCanonicalMapping.unicodeScalars.map(\.value))
        c.expect(tones.allSatisfy(decomposed.contains), "sample covers all five tone marks")
        c.expect(scalars.contains(0x54), "sample has upper case")
    }

    private static func layout(_ c: inout Checker) {
        c.expect((try? ABCLayout.strokes(for: "$s = Read-Host")) != nil, "PowerShell command maps")
        c.expect(ABCLayout.stroke(for: "<") == KeyStroke(43, shift: true), "< is Shift+comma")
        c.expect(ABCLayout.stroke(for: "R") == KeyStroke(15, shift: true), "R is Shift+r")
        c.expect(ABCLayout.stroke(for: "\n") == KeyStroke(36), "newline is Return")
        c.expect((try? ABCLayout.strokes(for: "ế")) == nil, "Vietnamese characters are not ABC keys")
        c.expect((try? ABCLayout.strokes(for: "msedge --new-window \"data:text/html,<textarea autofocus cols=90 rows=8></textarea>\"")) != nil,
                 "the Edge command maps")
        c.expect((try? ABCLayout.strokes(for: "Set-Clipboard -Value ($a + [char]10 + $b)")) != nil, "Set-Clipboard maps")
    }

    private static func hosts(_ c: inout Checker) {
        let a = Connection(name: "A", host: "host-a.example", settings: ConnectionSettings(port: 3390))
        let excluded = Connection(name: "T", host: "TEST-HOST.example ")
        let duplicate = Connection(name: "A2", host: "HOST-A.example")
        let noPassword = Connection(name: "N", host: "host-n.example")
        let vnc = Connection(name: "M", kind: .screenSharing, host: "mac.example")
        let b = Connection(name: "B", host: "host-b.example", settings: ConnectionSettings(username: "own"))
        let folder = Folder(name: "F", settings: ConnectionSettings(username: "inherited", domain: "dom"))
        let tree: [TreeNode] = [
            .folder(folder, children: [.connection(a), .connection(excluded), .connection(duplicate), .connection(noPassword), .connection(vnc)]),
            .connection(b),
        ]
        let passwords = [a.id: "p1", excluded.id: "p2", duplicate.id: "p3", vnc.id: "p4", b.id: "p5"]
        let result = ImportResult(nodes: tree, passwords: passwords)
        let picked = HostSelection.candidates(from: result, excludingHost: "test-host.example")
        c.expect(picked.map { $0.host } == ["host-a.example", "host-b.example"], "first distinct RDP hosts with a password, test host excluded")
        c.expect(picked.first?.username == "inherited" && picked.first?.domain == "dom" && picked.first?.port == 3390, "folder inheritance applied")
        c.expect(picked.last?.username == "own" && picked.last?.port == 3389, "own settings and default port")
        c.expect(HostSelection.alias(1) == "vps-01" && HostSelection.alias(9) == "vps-09", "aliases vps-01…vps-09")
        c.expect(!"\(picked[0])".contains("host-a") && !"\(picked[0])".contains("p1"), "candidates never print their values")
    }

    private static func secrets(_ c: inout Checker) {
        var g = SecretGuard()
        g.addSubstring("10.1.2.3")
        g.addSubstring("s3cret!")
        g.addToken("admin")
        let (text, count) = g.scrub("rdp 10.1.2.3:3389 as admin with s3cret!, superadmin stays, PENDING-USER stays")
        c.expect(!text.contains("10.1.2.3") && !text.contains("s3cret!"), "hosts and passwords removed")
        c.expect(!text.contains(" admin ") && text.contains("superadmin"), "user names removed only as whole tokens")
        c.expect(count == 3, "three redactions counted")
        var short = SecretGuard()
        short.addSubstring("ab")
        c.expect(short.isEmpty, "values under three characters are ignored as substrings")
    }

    private static func verdicts(_ c: inout Checker) {
        func summary(_ median: Double, _ p95: Double, timeouts: Int = 0) -> LatencySummary {
            LatencySummary(count: 50, timeouts: timeouts, medianMs: median, p95Ms: p95, minMs: median / 2, maxMs: p95 * 1.2, stddevMs: 3)
        }
        // At 120 Hz the frame terms (8.3 / 16.7 ms) dominate small baselines.
        let pass = LatencyComparison(remotemac: summary(48, 70), windowsApp: summary(40, 60), frameIntervalMs: 8.33)
        c.expect(pass.verdict == .pass, "within one frame of the median and two of the p95")
        c.near(pass.medianBoundMs, 48.33, "median bound uses the frame interval", tolerance: 0.01)
        c.near(pass.p95BoundMs, 76.66, "p95 bound uses two frame intervals", tolerance: 0.01)
        let percent = LatencyComparison(remotemac: summary(109, 160), windowsApp: summary(100, 140), frameIntervalMs: 8.33)
        c.expect(percent.verdict == .pass, "10% / 15% terms dominate large baselines")
        c.expect(LatencyComparison(remotemac: summary(111, 150), windowsApp: summary(100, 140), frameIntervalMs: 8.33).verdict == .fail,
                 "median over the bound fails")
        c.expect(LatencyComparison(remotemac: summary(40, 60, timeouts: 3), windowsApp: summary(40, 60), frameIntervalMs: 8.33).verdict == .fail,
                 "more than two RemoteMac timeouts fails")
        c.expect(LatencyComparison(remotemac: summary(40, 60), windowsApp: summary(40, 60, timeouts: 3), frameIntervalMs: 8.33).verdict == .partial,
                 "an invalid baseline is partial")

        c.expect(HiddenEvaluation(visibleBytesPerSecond: 800_000, hiddenBytesPerSecond: 5_000, firstFreshFrameMs: 120).verdict == .pass, "hidden pass")
        c.expect(HiddenEvaluation(visibleBytesPerSecond: 800_000, hiddenBytesPerSecond: 25_000, firstFreshFrameMs: 120).verdict == .fail, "hidden over 20 kB/s fails")
        c.expect(HiddenEvaluation(visibleBytesPerSecond: 300_000, hiddenBytesPerSecond: 18_000, firstFreshFrameMs: 120).verdict == .fail, "hidden over 5% fails")
        c.expect(HiddenEvaluation(visibleBytesPerSecond: 800_000, hiddenBytesPerSecond: 1_000, firstFreshFrameMs: 400).verdict == .fail, "slow fresh frame fails")
        c.expect(HiddenEvaluation(visibleBytesPerSecond: 800_000, hiddenBytesPerSecond: 1_000, firstFreshFrameMs: nil).verdict == .fail, "no fresh frame fails")
        c.expect(HiddenEvaluation(visibleBytesPerSecond: 10_000, hiddenBytesPerSecond: 0, firstFreshFrameMs: 50).verdict == .partial, "no workload is partial")

        let good = LoadMeasurements(sessionsTarget: 10, sessionsConnected: 10, connectAllSeconds: 31, unexpectedDisconnects: 0,
                                    switchStallP95Ms: 20, switchStallMaxMs: 60, switchFirstFrameP95Ms: 70, switchFirstFrameMaxMs: 180,
                                    singleSessionFps: 50, focusedFpsWithAll: 47, idleCpuPercentOfCore: 12, peakFootprintBytes: 900_000_000,
                                    soakFootprintGrowthPercent: 2, threadsBaseline: 40, threadsAfterDisconnect: 43,
                                    productionDroppedInputEvents: 0, productionInputAttempts: 0)
        c.expect(Verdict.combine(LoadEvaluation.checks(good).map(\.verdict)) == .pass, "load: all within thresholds")
        var slow = good
        slow.focusedFpsWithAll = 44 // 88%
        c.expect(Verdict.combine(LoadEvaluation.checks(slow).map(\.verdict)) == .fail, "load: fps under 90% fails")
        var leak = good
        leak.threadsAfterDisconnect = 46
        c.expect(Verdict.combine(LoadEvaluation.checks(leak).map(\.verdict)) == .fail, "load: thread leak fails")
        var unmeasured = good
        unmeasured.switchStallP95Ms = nil
        c.expect(Verdict.combine(LoadEvaluation.checks(unmeasured).map(\.verdict)) == .partial, "load: unmeasured is partial")
        var input = good
        input.productionDroppedInputEvents = 1
        c.expect(Verdict.combine(LoadEvaluation.checks(input).map(\.verdict)) == .fail, "load: any production input attempt fails")
        c.expect(Verdict.combine([.pass, .pendingUser]) == .pendingUser && Verdict.combine([.partial, .fail]) == .fail, "verdict ordering")
    }

    private static func clipboard(_ c: inout Checker) {
        let p = ClipboardCommand.patternPixel(x: 70, y: 60)
        c.expect(p.0 == 24 && p.1 == 44 && p.2 == 134, "pattern wraps modulo 256")
        let same = ClipboardCommand.comparePattern(width: 64, height: 48) { ClipboardCommand.patternPixel(x: $0, y: $1) }
        c.expect(same.mismatches == 0 && same.maxDelta == 0, "pattern compares equal to itself")
        let off = ClipboardCommand.comparePattern(width: 64, height: 48) { x, y in
            let v = ClipboardCommand.patternPixel(x: x, y: y)
            return x == 0 && y == 0 ? (v.0 &+ 3, v.1, v.2) : v
        }
        c.expect(off.mismatches == 1 && off.maxDelta == 3, "one changed pixel detected")
        let reply = #"manifest:[{"path":"Tiếng.txt","sha256":"ABC","size":3}]"#
        let parsed = ClipboardCommand.parseManifest(reply)
        c.expect(parsed == [ClipboardCommand.ManifestEntry(path: "Tiếng.txt", sha256: "abc", size: 3)], "manifest normalised to NFC and lower-case hashes")
        c.expect(ClipboardCommand.parseManifest("manifest:not json") == nil, "bad manifest rejected")
        c.expect(ClipboardCommand.sha256Hex(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256 hex")
        let rdp = WindowsAppDriver.rdpContents(host: "h.example", port: 3389, username: "u", width: 1280, height: 800)
        c.expect(rdp.contains("full address:s:h.example:3389") && !rdp.lowercased().contains("password"), ".rdp carries no password")
    }

    private static func arguments(_ c: inout Checker) {
        let a = try? Arguments(["latency", "--client", "both", "--attach", "--trials", "10"])
        c.expect(a?.subcommand == "latency" && a?.string("client") == "both" && a?.flag("attach") == true, "arguments parse")
        c.expect((try? a?.int("trials", default: 25)) == 10, "integer option")
        c.expect((try? Arguments(["x", "stray"])) == nil, "stray positional rejected")
        c.expect((try? a?.rejectUnknown(["client", "trials"])) == nil, "unknown option rejected")
    }

    /// The machines a `load` run may connect, for every combination of its connection flags,
    /// and the confirmation built from them.
    private static func loadPlan(_ c: inout Checker) {
        let appVariants: [(name: String, args: [String], path: String?)] = [
            ("headless", [], nil), ("--app", ["--app"], nil), ("--app <path>", ["--app", "/tmp/RemoteMac.app"], "/tmp/RemoteMac.app"),
        ]
        let hostVariants: [String?] = [nil, "0", "1", "2", "5", "9", "10", "11"]
        for app in appVariants {
            for dryRun in [false, true] {
                for hosts in hostVariants {
                    // Both orders of the flags must resolve alike.
                    let tail = (hosts.map { ["--hosts", $0] } ?? []) + (dryRun ? ["--dry-run"] : [])
                    for argv in [["load"] + app.args + tail, ["load"] + tail + app.args] {
                        let label = argv.dropFirst().joined(separator: " ")
                        let plan = (try? Arguments(argv)).flatMap { try? LoadPlan.resolve($0) }
                        let mode: LoadPlan.Mode = app.args.isEmpty ? .headless : .app
                        let hostCount = Int(hosts ?? "10") ?? 0
                        let valid = dryRun ? hosts == nil : (mode == .headless ? (1...10) : (2...10)).contains(hostCount)
                        guard valid else {
                            c.expect(plan == nil, "load \(label): rejected")
                            continue
                        }
                        guard let plan else {
                            c.expect(false, "load \(label): resolves")
                            continue
                        }
                        let slots = dryRun ? 0 : hostCount - 1
                        let production = slots > 0 ? (1...slots).map { String(format: "vps-%02d", $0) } : []
                        let spares = slots > 0 ? ["vps-sub1", "vps-sub2", "vps-sub3"] : []
                        let expected = ["test-vps"] + production + spares
                        c.expect(plan.plannedConnections == expected,
                                 "load \(label): connects \(expected.joined(separator: ",")), plan says \(plan.plannedConnections.joined(separator: ","))")
                        c.expect(plan.mode == mode && plan.dryRun == dryRun && plan.appPath == app.path, "load \(label): mode and app path")
                        c.expect(plan.soakSeconds == (dryRun ? 90 : 600), "load \(label): default soak")
                        let machines = plan.confirmationMachines
                        let actions = plan.confirmationActions
                        if slots == 0 {
                            c.expect(machines.contains("test-vps") && machines.contains("no production machine") && !machines.contains("vps-")
                                     && !actions.contains("production"),
                                     "load \(label): the prompt names the test VPS only")
                        } else {
                            let range = slots == 1 ? "(vps-01)" : "(vps-01…\(production[slots - 1]))"
                            c.expect(machines.contains("test-vps") && machines.contains(range) && machines.contains("\(slots) production")
                                     && machines.contains("(vps-sub1…vps-sub3)") && machines.contains("at most \(expected.count) machines")
                                     && actions.contains("view-only") && actions.contains("at most 15 minutes"),
                                     "load \(label): the prompt names every planned machine with the counts")
                        }
                    }
                }
            }
        }
        c.expect((try? LoadPlan.resolve(Arguments(["load", "--dry-run", "/tmp/x"]))) == nil, "load: --dry-run with a value is rejected")
        c.expect((try? LoadPlan.resolve(Arguments(["load", "--switches", "0"]))) == nil, "load: --switches 0 is rejected")
        c.expect((try? LoadPlan.resolve(Arguments(["load", "--soak-seconds", "-5"]))) == nil, "load: a negative soak is rejected")
        c.expect((try? LoadPlan.resolve(Arguments(["load", "--host", "3"]))) == nil, "load: an unknown option is rejected")

        var limit = ProductionTimeLimit()
        c.expect(limit.allowsProductionWork(at: 5_000) && limit.elapsed(at: 5_000) == nil, "production limit: open before any production connect")
        limit.productionStarted(at: 100)
        limit.productionStarted(at: 200)
        c.expect(limit.elapsed(at: 400) == 300, "production limit: the clock starts at the first production connect")
        c.expect(limit.allowsProductionWork(at: 100 + 839), "production limit: work allowed before 14 minutes")
        c.expect(!limit.allowsProductionWork(at: 100 + 840), "production limit: work stops at 14 minutes")
        c.expect(ProductionTimeLimit.overrunNote(productionSeconds: 900) == nil
                 && ProductionTimeLimit.overrunNote(productionSeconds: 901) != nil
                 && ProductionTimeLimit.overrunNote(productionSeconds: nil) == nil, "production limit: overrun reported past 15 minutes")
    }

    private static func agent(_ c: inout Checker) {
        let agent = RemoteAgent()
        let script = agent.script
        c.expect(!script.contains("__NONCE__") && script.contains("$N = '\(agent.nonce)'"), "agent script carries its nonce")
        let marker = RemoteAgent.loaderMarker(nonce: agent.nonce)
        let loader = RemoteAgent.loaderCommand(nonce: agent.nonce)
        c.expect(script.hasPrefix(marker + "\n"), "agent script starts with this run's loader marker")
        c.expect(loader.count < 260, "the loader fits the Run dialog (\(loader.count) chars)")
        c.expect(loader.contains(".StartsWith('\(marker)')"), "the loader only runs this run's agent script")
        let other = RemoteAgent()
        c.expect(!loader.contains(other.nonce) && !other.script.hasPrefix(marker), "another run's agent script does not match this loader")
        let verbs = ["ping", "fg", "focus", "open-notepad", "close-notepad", "open-edge", "close-edge", "open-console", "close-console",
                     "workload", "arm-text", "arm-image", "arm-files", "set-text", "set-image", "make-files", "copy-files", "quit"]
        for verb in verbs {
            c.expect(script.contains("'\(verb)' {"), "agent dispatches \(verb)")
        }
        c.expect(script.contains("default { 'error:unknown-verb' }"), "unknown verbs are refused")
        c.expect(script.contains("TotalMinutes -ge 20"), "agent exits after 20 idle minutes")
        c.expect(!script.contains("Alt") && !script.contains("0x12"), "agent never sends Alt (no keystrokes into other windows)")
        c.expect(RemoteAgent().nonce != agent.nonce && agent.nonce.count == 10, "nonces are unique")
        runDialog(&c)
        operatorGate(&c)
    }

    private static func runDialog(_ c: inout Checker) {
        let region = RunDialog.searchRegion(width: 1280, height: 800)
        c.expect(region.minX == 0 && region.maxX <= 640 && region.maxY == 756 && region.minY >= 0, "Run dialog search region is bottom-left, above the taskbar")
        func frame(_ w: Int, _ h: Int, _ paint: (Int, Int) -> UInt8) -> PixelFrame {
            var data = [UInt8](repeating: 0, count: w * h * 4)
            for y in 0..<h { for x in 0..<w { let v = paint(x, y); data[(y * w + x) * 4] = v; data[(y * w + x) * 4 + 1] = v; data[(y * w + x) * 4 + 2] = v; data[(y * w + x) * 4 + 3] = 255 } }
            return PixelFrame(width: w, height: h, bytesPerRow: w * 4, data: data)
        }
        let w = Int(region.width), h = Int(region.height)
        let before = frame(w, h) { _, _ in 30 }
        // A 410 x 210 dialog at x 12, bottom 12 px above the taskbar.
        let dialogRect = CGRect(x: 12, y: h - 12 - 210, width: 410, height: 210)
        let opened = frame(w, h) { x, y in dialogRect.contains(CGPoint(x: x, y: y)) ? 240 : 30 }
        let change = RunDialog.change(before, opened)
        c.expect(change?.count == 410 * 210 && change?.bounds == dialogRect, "change bounds match the painted rectangle")
        c.expect(change.map { RunDialog.looksLikeRunDialog($0, region: region, screenHeight: 800) } == true, "a Run-sized box above the taskbar counts as the dialog")
        let browser = frame(w, h) { x, y in y < 300 ? 240 : 30 }
        c.expect(RunDialog.change(before, browser).map { RunDialog.looksLikeRunDialog($0, region: region, screenHeight: 800) } == false, "a page repaint across the region does not count")
        let small = frame(w, h) { x, y in (x < 40 && y > h - 40) ? 240 : 30 }
        c.expect(RunDialog.change(before, small).map { RunDialog.looksLikeRunDialog($0, region: region, screenHeight: 800) } == false, "a small change does not count")
        // Activity seen before Win+R is masked out of the comparison.
        let spinnerA = frame(w, h) { x, y in (x > 500 && y < 20) ? 200 : 30 }
        let mask = RunDialog.activityMask([before, spinnerA, before])
        let both = frame(w, h) { x, y in dialogRect.contains(CGPoint(x: x, y: y)) || (x > 500 && y < 20) ? 240 : 30 }
        c.expect(RunDialog.change(before, both, ignore: mask)?.bounds == dialogRect, "masked activity does not widen the dialog bounds")
        c.expect(RunDialog.change(before, both).map { RunDialog.looksLikeRunDialog($0, region: region, screenHeight: 800) } == false, "unmasked activity elsewhere defeats the dialog check")
        let textIn = RunDialog.Change(count: 400, bounds: CGRect(x: 80, y: h - 100, width: 200, height: 14))
        let textOut = RunDialog.Change(count: 400, bounds: CGRect(x: 80, y: 10, width: 200, height: 14))
        c.expect(RunDialog.typedInsideDialog(textIn, dialog: dialogRect), "typed text inside the dialog is accepted")
        c.expect(!RunDialog.typedInsideDialog(textOut, dialog: dialogRect), "typed text outside the dialog is refused")
        c.expect(!RunDialog.typedInsideDialog(RunDialog.Change(count: 5, bounds: textIn.bounds), dialog: dialogRect), "too little change is not text")
    }

    private static func operatorGate(_ c: inout Checker) {
        c.expect(OperatorConfirmation.accepts("idle") && OperatorConfirmation.accepts("  idle\n"), "the exact phrase confirms")
        c.expect(!OperatorConfirmation.accepts("") && !OperatorConfirmation.accepts("y") && !OperatorConfirmation.accepts("yes")
                 && !OperatorConfirmation.accepts("IDLE") && !OperatorConfirmation.accepts("idle?"), "anything else aborts")
        let prompt = OperatorConfirmation.prompt(machines: "the test VPS (test-vps)", actions: "x")
        c.expect(prompt.contains("takes over the logged-in desktop session") && prompt.contains("\"idle\""), "the prompt explains the takeover and the phrase")
    }
}
