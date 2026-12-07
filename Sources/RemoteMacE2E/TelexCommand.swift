import AppKit
import Carbon
import Foundation

/// Vietnamese typing with the macOS built-in Telex input method into Notepad, Edge and
/// PowerShell on the test VPS, verified through the clipboard.
/// Every remote window is the agent's own; the foreground is checked before every batch.
enum TelexCommand {
    static let sampleLines = [
        "Tiếng Việt có dấu: ăn uống, đường phố, người Việt Nam",
        "ư ứ ừ ử ữ ự ơ ớ ờ ở ỡ ợ ă ắ ằ ẳ ẵ ặ â ấ ầ ẩ ẫ ậ ê ế ề ể ễ ệ ô ố ồ ổ ỗ ộ đ Đ Ư Ơ Ă Â Ê Ô",
    ]
    /// Typed with a wrong tone first, then corrected (the IME must replace the tone).
    static let toneCorrections: Set<String> = ["có"]
    static let maxAttempts = 3

    struct CanaryResult: Codable {
        var sourceID: String
        var placement: TelexEncoder.TonePlacement
        var paced: Bool
        var fast8msInfo: Bool?
        var difference: TextVerification.Difference?
    }

    struct CaseResult: Codable {
        var name: String
        var verdict: Verdict
        var attempts: Int
        var difference: TextVerification.Difference?
        var detail: String
    }

    struct Result: Codable {
        var sourceID: String?
        var enabledByHarness: Bool
        var canary: [CanaryResult]
        var cases: [CaseResult]
        var shortcutsWithoutModeSwitch: [String: Bool]
        var abortReason: String?
    }

    static func run(_ args: Arguments) throws {
        try args.rejectUnknown(["skip-remote", "app"])
        if !args.flag("skip-remote") {
            try OperatorConfirmation.require(machines: "the test VPS (test-vps)",
                                             actions: "type into the test VPS through the Run dialog and a PowerShell agent confined to windows it opens, and type Vietnamese text into its own Notepad, Edge and PowerShell windows")
        }
        let host = try TestHostContext.load()
        var secrets = SecretGuard()
        host.addSecrets(to: &secrets)
        let writer = args.reportWriter(secrets: secrets)
        do {
            try Preflight.requireGUI(needsCapture: false)
        } catch let pending as PendingUser {
            struct Empty: Encodable {}
            try writer.write(subcommand: "telex", verdict: .pendingUser, summary: pending.description, mode: "GUI", notes: [],
                             result: Empty(), markdownBody: "Rerun `scripts/e2e-telex.sh` once fixed.\n")
            return
        }
        Caffeinate.start()
        InputSources.saveAndRestoreOnExit()
        Pasteboard.saveAndRestoreOnExit()
        var notes: [String] = []

        guard let abc = InputSources.abcID() else { throw HarnessError("Neither the ABC nor the US keyboard layout is available") }
        let candidates = [InputSources.simpleTelex, InputSources.telex].filter { InputSources.find($0, includeAllInstalled: true) != nil }
        guard !candidates.isEmpty else { throw HarnessError("No macOS Vietnamese Telex input source is installed") }
        let wasEnabled = Set(candidates.filter(InputSources.isEnabled))

        // Canary: prove the IME composes in a local text view before touching the remote.
        AppKitPump.start()
        let canaryWindow = CanaryWindow()
        var canaries: [CanaryResult] = []
        var chosen: (source: String, placement: TelexEncoder.TonePlacement)?
        for source in candidates where chosen == nil {
            guard InputSources.ensureEnabled(source) else { continue }
            for placement in TelexEncoder.TonePlacement.allCases {
                let result = try canaryWindow.check(source: source, abc: abc, placement: placement, pacingMs: 30...50)
                canaries.append(result)
                if result.difference == nil {
                    chosen = (source, placement)
                    // Information only: the same text paced at 8 ms.
                    var fast = try canaryWindow.check(source: source, abc: abc, placement: placement, pacingMs: 8...8)
                    fast.fast8msInfo = fast.difference == nil
                    canaries.append(fast)
                    break
                }
            }
        }
        canaryWindow.close()
        _ = InputSources.select(abc)

        guard let chosen else {
            let result = Result(sourceID: nil, enabledByHarness: false, canary: canaries, cases: [], shortcutsWithoutModeSwitch: [:], abortReason: nil)
            try writer.write(subcommand: "telex", verdict: .partial, summary: "The local Telex canary failed: harness fault, the remote was not tested",
                             mode: "GUI", notes: ["A canary failure is a harness fault, not an app failure."],
                             result: result, markdownBody: canaryTable(canaries))
            return
        }
        if !wasEnabled.contains(chosen.source) { notes.append("The harness enabled \(chosen.source) for the run and disabled it afterwards.") }

        var cases: [CaseResult] = []
        var shortcuts: [String: Bool] = [:]
        var abortReason: String?
        if !args.flag("skip-remote") {
            let appURL = args.string("app").map { URL(fileURLWithPath: $0) } ?? RemoteMacAppDriver.defaultAppURL()
            let session = AgentSession(appURL: appURL, frame: LatencyCommand.windowFrame())
            do {
                try session.start(host)
                notes.append(session.foregroundNote)
                guard let pid = session.pid else { throw HarnessError("RemoteMac is not running") }
                let typer = TelexTyper(telex: chosen.source, abc: abc, placement: chosen.placement, appPID: pid, agent: session.agent)
                cases.append(try runCase("notepad", pid: pid) { try notepadCase(typer, shortcuts: &shortcuts) })
                cases.append(try runCase("edge-textarea", pid: pid) { try edgeTextareaCase(typer) })
                cases.append(try runCase("edge-address-bar", pid: pid) { try edgeAddressCase(typer) })
                cases.append(try runCase("powershell", pid: pid) { try powershellCase(typer) })
            } catch {
                guard let reason = SafetyStop.reason(error) else {
                    session.finish()
                    throw error
                }
                abortReason = reason
                notes.append(reason)
            }
            _ = InputSources.select(abc)
            session.finish()
        } else {
            notes.append("Remote cases skipped (--skip-remote).")
        }

        let result = Result(sourceID: chosen.source, enabledByHarness: !wasEnabled.contains(chosen.source), canary: canaries,
                            cases: cases, shortcutsWithoutModeSwitch: shortcuts, abortReason: abortReason)
        var verdicts = cases.map(\.verdict)
        if cases.count < 4 || abortReason != nil { verdicts.append(.partial) }
        if shortcuts.values.contains(false) { verdicts.append(.fail) }
        let verdict = Verdict.combine(verdicts)
        var body = "Source: `\(chosen.source)`, tone placement: \(chosen.placement.rawValue), pacing 30–50 ms, virtual keycodes only.\n\n"
        body += "Sample:\n\n```\n" + sampleLines.joined(separator: "\n") + "\n```\n\n"
        body += canaryTable(canaries)
        body += "## Remote cases (test VPS)\n\n" + Markdown.table(["Case", "Verdict", "Attempts", "Detail"],
                                                                  cases.map { [$0.name, $0.verdict.rawValue, "\($0.attempts)", $0.detail] })
        body += "## ⌘C / ⌘V / ⌘Z while Telex stays selected\n\n" + Markdown.table(["Shortcut", "Works"],
                                                                                 shortcuts.sorted { $0.key < $1.key }.map { [$0.key, $0.value ? "yes" : "no"] })
        notes.append("EVKey and OpenKey are not covered by this run.")
        let skipped = args.flag("skip-remote")
        let summary = abortReason ?? (skipped
            ? "Local Telex canary composed the sample correctly; remote cases not run (--skip-remote)"
            : cases.map { "\($0.name): \($0.verdict.rawValue)" }.joined(separator: ", "))
        try writer.write(subcommand: "telex", verdict: verdict, summary: summary,
                         mode: skipped ? "GUI, local canary only (no RDP connection)" : "GUI (RemoteMac.app)", notes: notes,
                         result: result, markdownBody: body)
    }

    private static func canaryTable(_ canaries: [CanaryResult]) -> String {
        "## Local canary\n\n" + Markdown.table(["Source", "Placement", "Pacing", "Result"], canaries.map {
            [$0.sourceID, $0.placement.rawValue, $0.paced ? "30–50 ms" : "8 ms (info)",
             $0.difference.map { "mismatch at scalar \($0.scalarIndex): expected \($0.expected), got \($0.actual)" } ?? "composed correctly"]
        })
    }

    /// Runs a case up to 3 times. A foreground mismatch is not retried: it aborts the run.
    private static func runCase(_ name: String, pid: pid_t, _ body: () throws -> (TextVerification.Difference?, String)) throws -> CaseResult {
        var last: (TextVerification.Difference?, String) = (nil, "not run")
        for attempt in 1...maxAttempts {
            guard Frontmost.pid() == pid || Frontmost.activate(pid) else {
                last = (nil, "RemoteMac could not be brought to the front")
                continue
            }
            if IsSecureEventInputEnabled() {
                return CaseResult(name: name, verdict: .pendingUser, attempts: attempt, difference: nil, detail: "Secure Event Input became active")
            }
            Log.info("telex: \(name), attempt \(attempt)")
            do {
                last = try body()
            } catch let error where error is ForegroundMismatch || error is AgentUnreachable {
                throw error
            } catch {
                last = (nil, "attempt failed: \(error)")
                continue
            }
            if last.0 == nil, !last.1.hasPrefix("no text"), !last.1.hasPrefix("attempt failed") {
                return CaseResult(name: name, verdict: .pass, attempts: attempt, difference: nil, detail: last.1)
            }
        }
        return CaseResult(name: name, verdict: .fail, attempts: maxAttempts, difference: last.0, detail: last.1)
    }

    private static func compare(_ expected: String, _ actual: String?) -> (TextVerification.Difference?, String) {
        guard let actual else { return (nil, "no text came back through the clipboard") }
        if let difference = TextVerification.firstDifference(expected: expected, actual: actual) {
            return (difference, "mismatch at scalar \(difference.scalarIndex): expected \(difference.expected), got \(difference.actual)")
        }
        return (nil, "NFC match (\(TextVerification.normalize(actual).unicodeScalars.count) scalars)")
    }

    private static func copyAll() -> String? {
        Pasteboard.copyBack { RemoteGUI.command(VirtualKey.a); RemoteGUI.command(VirtualKey.c) }
    }

    // MARK: Cases

    private static func notepadCase(_ typer: TelexTyper, shortcuts: inout [String: Bool]) throws -> (TextVerification.Difference?, String) {
        let target = "notepad"
        try typer.agent.open("open-notepad telex 0", target: target)
        defer { _ = try? typer.agent.call("close-notepad", timeout: 15) }
        let expected = sampleLines.joined(separator: "\n")
        try typer.telex(target) { try typer.typePayload(sampleLines, terminator: .space) }
        // Telex stays selected for the copy, the paste and the undo.
        let copied = try typer.telex(target) { copyAll() }
        let outcome = compare(expected, copied)
        shortcuts["⌘C"] = copied != nil && outcome.0 == nil

        let pasteText = "dán-thử-" + UUID().uuidString.prefix(8)
        Pasteboard.setString(pasteText)
        spin(1)
        try typer.telex(target) {
            RemoteGUI.command(VirtualKey.a)
            RemoteGUI.command(VirtualKey.v)
            spin(0.6)
        }
        let afterPaste = try typer.telex(target) { copyAll() }
        shortcuts["⌘V"] = afterPaste.map { TextVerification.matches(expected: pasteText, actual: $0) } ?? false

        try typer.telex(target) { RemoteGUI.command(VirtualKey.z); spin(0.5) }
        let afterUndo = try typer.telex(target) { copyAll() }
        shortcuts["⌘Z"] = afterUndo.map { TextVerification.matches(expected: expected, actual: $0) } ?? false

        try typer.abc(target) { RemoteGUI.selectAllAndDelete() }
        return outcome
    }

    private static func edgeTextareaCase(_ typer: TelexTyper) throws -> (TextVerification.Difference?, String) {
        try typer.agent.open("open-edge", target: "edge", timeout: 45)
        defer { _ = try? typer.agent.call("close-edge", timeout: 15) }
        try typer.telex("edge") { try typer.typePayload(sampleLines, terminator: .space) }
        let copied = try typer.telex("edge") { copyAll() }
        return compare(sampleLines.joined(separator: "\n"), copied)
    }

    private static func edgeAddressCase(_ typer: TelexTyper) throws -> (TextVerification.Difference?, String) {
        try typer.agent.open("open-edge", target: "edge", timeout: 45)
        defer { _ = try? typer.agent.call("close-edge", timeout: 15) }
        try typer.abc("edge") { RemoteGUI.command(VirtualKey.l); spin(0.5) }
        let line = sampleLines[0]
        try typer.telex("edge") { try typer.typePayload([line], terminator: .space) }
        let copied = try typer.telex("edge") { copyAll() }
        try typer.abc("edge") {
            KeyInjector.press(VirtualKey.escape)
            KeyInjector.press(VirtualKey.escape)
        }
        return compare(line, copied)
    }

    /// The agent's console runs `$a = Read-Host; $b = Read-Host; Set-Clipboard ('RMRH:<nonce>:' + $a + LF + $b)`.
    private static func powershellCase(_ typer: TelexTyper) throws -> (TextVerification.Difference?, String) {
        try typer.agent.open("open-console", target: "console")
        defer { _ = try? typer.agent.call("close-console", timeout: 15) }
        let prefix = "RMRH:\(typer.agent.nonce):"
        try typer.telex("console") { try typer.typePayload([sampleLines[0]], terminator: .returnKey) }
        let count = Pasteboard.general.changeCount
        try typer.telex("console") { try typer.typePayload([sampleLines[1]], terminator: .returnKey) }
        var reply: String?
        _ = Pasteboard.waitForChange(after: count, timeout: 8) {
            guard let text = Pasteboard.string(), text.hasPrefix(prefix) else { return false }
            reply = String(text.dropFirst(prefix.count))
            return true
        }
        return compare(sampleLines.joined(separator: "\n"), reply)
    }
}

/// Switches between ABC (shortcuts) and Telex (the Vietnamese payload only). Every batch first
/// confirms through the agent that the remote foreground is the harness's own target window.
struct TelexTyper {
    enum Terminator {
        case space
        case returnKey
    }

    var telex: String
    var abc: String
    var placement: TelexEncoder.TonePlacement
    var appPID: pid_t
    var agent: RemoteAgent

    private func prepare(_ source: String, target: String) throws {
        guard Frontmost.pid() == appPID || Frontmost.activate(appPID) else {
            throw HarnessError("RemoteMac did not become frontmost; no keys were sent")
        }
        try agent.requireForeground(target)
        guard InputSources.select(source) else { throw HarnessError("Input source \(source) did not become current") }
        // Final focus check right before the batch: the keys must reach RemoteMac, never a
        // local Mac app that took focus while the agent was asked.
        guard Frontmost.pid() == appPID else {
            throw HarnessError("RemoteMac lost focus before typing; no keys were sent")
        }
    }

    func abc<T>(_ target: String, _ body: () throws -> T) throws -> T {
        try prepare(abc, target: target)
        return try body()
    }

    func telex<T>(_ target: String, _ body: () throws -> T) throws -> T {
        try prepare(telex, target: target)
        return try body()
    }

    /// Types the lines as Telex keys, Return between lines, then the terminator (which
    /// commits the last word).
    func typePayload(_ lines: [String], terminator: Terminator) throws {
        for (index, line) in lines.enumerated() {
            let keys = try TelexEncoder.keys(for: line, placement: placement, toneCorrections: TelexCommand.toneCorrections)
            KeyInjector.type(try ABCLayout.strokes(for: keys), pacingMs: 30...50)
            if index < lines.count - 1 {
                KeyInjector.press(VirtualKey.returnKey)
                spin(0.1)
            }
        }
        KeyInjector.press(terminator == .space ? VirtualKey.space : VirtualKey.returnKey)
        spin(0.5)
    }
}

/// The harness's own window with a text view, used to prove the IME composes.
final class CanaryWindow {
    private let window: NSWindow
    private let textView: NSTextView

    init() {
        window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 720, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "RemoteMac E2E Telex canary"
        let scroll = NSScrollView(frame: window.contentView?.bounds ?? .zero)
        scroll.autoresizingMask = [.width, .height]
        textView = NSTextView(frame: scroll.bounds)
        textView.isRichText = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = NSFont.systemFont(ofSize: 15)
        scroll.documentView = textView
        window.contentView = scroll
        window.isReleasedWhenClosed = false
    }

    func check(source: String, abc: String, placement: TelexEncoder.TonePlacement, pacingMs: ClosedRange<Int>) throws -> TelexCommand.CanaryResult {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
        guard spin(3, until: { Frontmost.pid() == getpid() && self.window.isKeyWindow }) else {
            throw HarnessError("The canary window could not take keyboard focus")
        }
        textView.string = ""
        guard InputSources.select(source) else { throw HarnessError("Input source \(source) did not become current") }
        for (index, line) in TelexCommand.sampleLines.enumerated() {
            let keys = try TelexEncoder.keys(for: line, placement: placement, toneCorrections: TelexCommand.toneCorrections)
            KeyInjector.type(try ABCLayout.strokes(for: keys), pacingMs: pacingMs)
            KeyInjector.press(index < TelexCommand.sampleLines.count - 1 ? VirtualKey.returnKey : VirtualKey.space)
            spin(0.1)
        }
        spin(0.5)
        _ = InputSources.select(abc)
        let typed = textView.string
        let difference = TextVerification.firstDifference(expected: TelexCommand.sampleLines.joined(separator: "\n"), actual: typed)
        return TelexCommand.CanaryResult(sourceID: source, placement: placement, paced: pacingMs.lowerBound >= 30, fast8msInfo: nil,
                                         difference: difference)
    }

    func close() {
        window.orderOut(nil)
    }
}
