import Foundation
import RDPSession

/// A hidden session stops receiving graphics, measured by the inbound byte counter.
/// Headless through RDPSession, on the test VPS only.
enum HiddenCommand {
    struct Result: Encodable {
        var codec: String?
        var transport: String?
        var visibleWindowSeconds: Double
        var hiddenWindowSeconds: Double
        var hiddenFramesDelivered: Int
        var hiddenGfxFramesDecoded: UInt64
        var firstFrameAfterShowMs: Double?
        var evaluation: HiddenEvaluation
    }

    /// A takeover by another client (the test VPS is shared) invalidates the measurement.
    static func requireConnected(_ probe: SessionProbe, during phase: String) throws {
        guard probe.isConnected else {
            throw HarnessError("The test VPS session ended during \(phase): \(SessionProbe.describe(probe.state)); no report written")
        }
    }

    static func run(_ args: Arguments) throws {
        try args.rejectUnknown(["visible-seconds", "hidden-seconds", "snapshot-dir"])
        let snapshots = args.string("snapshot-dir").map { URL(fileURLWithPath: $0, isDirectory: true) }
        let visibleSeconds = try args.double("visible-seconds", default: 20)
        let hiddenSeconds = try args.double("hidden-seconds", default: 30)
        try OperatorConfirmation.require(machines: "the test VPS (test-vps)",
                                         actions: "start a self-closing PowerShell workload through the Run dialog, then measure traffic with the session visible and hidden")

        let host = try TestHostContext.load()
        var secrets = SecretGuard()
        host.addSecrets(to: &secrets)

        let probe = SessionProbe(label: "test-vps", configuration: testHostConfiguration(host), knownHosts: try temporaryKnownHosts())
        let disconnectToken = Cleanup.shared.add("disconnect test-vps") { probe.disconnectAndWait() }
        guard probe.connectAndWait(timeout: 45) else {
            throw HarnessError("The test VPS did not connect: \(SessionProbe.describe(probe.state))")
        }
        guard spin(20, until: { probe.surface != nil }) else { throw HarnessError("No frame after connecting") }

        // Continuous remote change for the whole measurement.
        let workloadSeconds = Int(visibleSeconds + hiddenSeconds + 25)
        if let snapshots { probe.writeSnapshot(to: snapshots.appendingPathComponent("hidden-0-connected.png")) }
        let workloadStarted = RemoteKeys.startScrollingWorkload(seconds: workloadSeconds, on: probe, snapshots: snapshots)
        spin(4)
        if let snapshots { probe.writeSnapshot(to: snapshots.appendingPathComponent("hidden-1-workload.png")) }

        // Visible baseline, measured between two stats callbacks.
        spin(1.5) { probe.stats != nil }
        let visibleStart = probe.byteSample
        spin(visibleSeconds)
        let visibleEnd = probe.byteSample
        try requireConnected(probe, during: "the visible window")
        let visibleRate = byteRate(visibleStart, visibleEnd)
        Log.info(String(format: "visible inbound %.0f B/s, codec %@", visibleRate, probe.stats?.codec ?? "-"))

        // Hide, let in-flight updates drain for 2 s, then measure.
        probe.controller.setVisible(false)
        spin(2)
        let framesAtHide = probe.frames
        let decodedAtHide = probe.stats?.framesDecoded ?? 0
        let hiddenStart = probe.byteSample
        spin(hiddenSeconds)
        let hiddenEnd = probe.byteSample
        try requireConnected(probe, during: "the hidden window")
        let hiddenRate = byteRate(hiddenStart, hiddenEnd)
        let hiddenDelivered = probe.frames - framesAtHide
        let hiddenDecoded = (probe.stats?.framesDecoded ?? 0) &- decodedAtHide
        Log.info(String(format: "hidden inbound %.0f B/s, delivered %d, decoded %llu", hiddenRate, hiddenDelivered, hiddenDecoded))

        // Show again. The first delivered frame is the client's copy of the last decoded picture,
        // so a fresh frame is the first one whose contents differ from that first delivery. With
        // the workload changing every ~15 ms this is an upper bound on the server's reaction.
        var firstFrameMs: Double?
        var firstFreshMs: Double?
        var firstFingerprint: UInt64?
        let showTime = HostClock.nowSeconds()
        probe.onFrame = { _, time in
            let fingerprint = probe.surfaceFingerprint()
            if firstFrameMs == nil {
                firstFrameMs = (time - showTime) * 1000
                firstFingerprint = fingerprint
            } else if firstFreshMs == nil, let fingerprint, fingerprint != firstFingerprint {
                firstFreshMs = (time - showTime) * 1000
            }
        }
        probe.controller.setVisible(true)
        spin(3) { firstFreshMs != nil }
        probe.onFrame = nil
        try requireConnected(probe, during: "the re-show")
        Log.info("first frame after show \(Markdown.ms(firstFrameMs)) ms, first fresh \(Markdown.ms(firstFreshMs)) ms")

        let codec = probe.stats?.codec
        let transport = probe.stats?.transport.rawValue
        Cleanup.shared.run(disconnectToken)

        let evaluation = HiddenEvaluation(visibleBytesPerSecond: visibleRate, hiddenBytesPerSecond: hiddenRate,
                                          firstFreshFrameMs: firstFreshMs)
        let result = Result(codec: codec, transport: transport, visibleWindowSeconds: visibleEnd.time - visibleStart.time,
                            hiddenWindowSeconds: hiddenEnd.time - hiddenStart.time, hiddenFramesDelivered: hiddenDelivered,
                            hiddenGfxFramesDecoded: hiddenDecoded, firstFrameAfterShowMs: firstFrameMs, evaluation: evaluation)

        var body = Markdown.table(["Measure", "Value", "Threshold"], [
            ["Visible inbound", String(format: "%.0f B/s", visibleRate), "workload > 20000 B/s"],
            ["Hidden inbound", String(format: "%.0f B/s", hiddenRate), "≤ 20000 B/s"],
            ["Hidden / visible", evaluation.hiddenRatio.map { String(format: "%.2f%%", $0 * 100) } ?? "–", "≤ 5%"],
            ["Frames delivered while hidden", "\(hiddenDelivered)", "0 (no present work)"],
            ["GFX frames decoded while hidden", "\(hiddenDecoded)", "info"],
            ["First frame after show", Markdown.ms(firstFrameMs) + " ms", "info (may be the stale buffer)"],
            ["First fresh frame after show", Markdown.ms(firstFreshMs) + " ms", "≤ 300 ms"],
            ["Codec / transport", "\(codec ?? "-") / \(transport ?? "-")", "info"],
        ])
        body += "Method: RDPSession headless on the test VPS with a self-terminating PowerShell loop printing continuously; "
        body += "hide = `setVisible(false)` (Suppress Output PDU), 2 s drain, then the byte counter over the hidden window.\n"
        var notes = ["Headless measurement through RDPSession (no app window)."]
        if hiddenDelivered > 0 { notes.append("Frames were delivered to the delegate while hidden.") }
        var verdict = evaluation.verdict
        if !workloadStarted {
            notes.append("The PowerShell workload could not be started safely (Run dialog not confirmed), so the visible rate is whatever the desktop produced on its own.")
            if verdict == .pass { verdict = .partial }
        }
        try args.reportWriter(secrets: secrets).write(subcommand: "hidden", verdict: verdict, summary: evaluation.reason,
                                                       mode: "headless (RDPSession)", notes: notes, result: result, markdownBody: body)
    }
}
