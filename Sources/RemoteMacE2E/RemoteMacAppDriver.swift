import AppKit
import ConnectionKit
import Foundation

/// Drives the real RemoteMac app through its test-only launch contract:
///
///     --e2e --e2e-store <dir> --e2e-credentials-stdin --e2e-open <uuid>… --e2e-view-only <uuid>…
///     --e2e-control <fifo> --e2e-events <file>
///
/// Connections live in `<dir>/connections.json`, written here with ConnectionKit; passwords go
/// over stdin as one JSON line into the app's in-memory credential store (never argv or env).
/// Certificates use the app's real trust-on-first-use flow inside `<dir>`, which starts empty.
/// `<dir>` and everything in it are deleted when the run ends.
final class RemoteMacAppDriver {
    struct Tab {
        var id = UUID()
        /// The connection name the app shows and reports: an alias such as test-vps or vps-01.
        var alias: String
        var host: String
        var port: Int
        var username: String
        var domain: String?
        var password: String
        var clipboard: Bool
        var audio: Bool
        var dynamicResolution: Bool
        var viewOnly: Bool
    }

    /// One line of the app's `--e2e-events` file.
    struct Event: Decodable {
        var t: Double
        var event: String?
        var tab: String?
        var state: String?
        var fps: Double?
        var inboundBps: Double?
        var droppedInputEvents: Int?
        var codec: String?
        var to: String?
        var commandAt: Double?
        var firstPresentAt: Double?
        var mainStallMaxMs: Double?
    }

    let appURL: URL
    /// The most recently launched app, for diagnostics that have no driver at hand.
    private(set) static weak var current: RemoteMacAppDriver?
    private(set) var process: Process?
    private var directory: URL?
    private var controlHandle: FileHandle?
    private var eventsURL: URL?
    private var eventsOffset: UInt64 = 0
    private(set) var events: [Event] = []

    init(appURL: URL) {
        self.appURL = appURL
    }

    /// `out/RemoteMac.app` under the package root, as built by scripts/build-app.sh.
    static func defaultAppURL() -> URL {
        ReportWriter.defaultDirectory().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("out/RemoteMac.app")
    }

    var pid: pid_t? { process.map(\.processIdentifier) }

    /// Writes the store and launches; only the first `openCount` tabs (all by default) open at launch.
    func launch(tabs: [Tab], openCount: Int? = nil) throws {
        guard let executable = Bundle(url: appURL)?.executableURL, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw PendingUser("RemoteMac.app is not built at out/RemoteMac.app (run scripts/build-app.sh)")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remotemac-e2e-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        self.directory = directory
        Cleanup.shared.add("remove temporary app store") { try? FileManager.default.removeItem(at: directory) }

        // Connections, without passwords.
        let store = ConnectionStore(fileURL: directory.appendingPathComponent("connections.json"), credentials: InMemoryCredentialStore())
        for tab in tabs {
            let settings = ConnectionSettings(username: tab.username, domain: tab.domain, port: tab.port, clipboard: tab.clipboard,
                                              audio: tab.audio, dynamicResolution: tab.dynamicResolution, udp: false)
            try store.add(.connection(Connection(id: tab.id, name: tab.alias, host: tab.host, settings: settings)))
        }
        try store.save()

        let fifo = directory.appendingPathComponent("control")
        guard mkfifo(fifo.path, 0o600) == 0 else { throw HarnessError("Could not create the control FIFO (errno \(errno))") }
        let events = directory.appendingPathComponent("events.jsonl")
        FileManager.default.createFile(atPath: events.path, contents: nil, attributes: [.posixPermissions: 0o600])
        eventsURL = events

        var arguments = ["--e2e", "--e2e-store", directory.path, "--e2e-credentials-stdin",
                         "--e2e-control", fifo.path, "--e2e-events", events.path]
        for tab in tabs.prefix(openCount ?? tabs.count) { arguments += ["--e2e-open", tab.id.uuidString] }
        for tab in tabs where tab.viewOnly { arguments += ["--e2e-view-only", tab.id.uuidString] }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let stdin = Pipe()
        process.standardInput = stdin
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
        Self.current = self
        Cleanup.shared.add("quit RemoteMac") { [weak self] in self?.quit() }

        let credentials = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id.uuidString, $0.password) })
        var line = try JSONSerialization.data(withJSONObject: credentials)
        line.append(0x0A)
        try stdin.fileHandleForWriting.write(contentsOf: line)
        try stdin.fileHandleForWriting.close()

        controlHandle = try openControl(fifo, timeout: 20)
    }

    /// Opening a FIFO for writing fails with ENXIO until the app has opened it for reading.
    private func openControl(_ fifo: URL, timeout: TimeInterval) throws -> FileHandle {
        var descriptor: Int32 = -1
        let ok = spin(timeout) {
            descriptor = open(fifo.path, O_WRONLY | O_NONBLOCK)
            return descriptor >= 0 || self.process?.isRunning == false
        }
        guard ok, descriptor >= 0 else {
            throw HarnessError("RemoteMac did not open its control channel (does the build support --e2e?)")
        }
        // Back to blocking writes; lines are short.
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) & ~O_NONBLOCK)
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func send(_ command: String) throws {
        guard let controlHandle else { throw HarnessError("RemoteMac is not running") }
        try controlHandle.write(contentsOf: Data((command + "\n").utf8))
    }

    /// Reads events appended since the last call.
    @discardableResult
    func pollEvents() -> [Event] {
        guard let eventsURL, let handle = try? FileHandle(forReadingFrom: eventsURL) else { return [] }
        defer { try? handle.close() }
        try? handle.seek(toOffset: eventsOffset)
        let data = handle.readDataToEndOfFile()
        guard let lastNewline = data.lastIndex(of: 0x0A) else { return [] }
        let complete = data[data.startIndex...lastNewline]
        eventsOffset += UInt64(complete.count)
        let decoder = JSONDecoder()
        let fresh = complete.split(separator: 0x0A).compactMap { try? decoder.decode(Event.self, from: Data($0)) }
        events += fresh
        return fresh
    }

    func latestState(of tab: String) -> String? {
        events.last { $0.tab == tab && $0.state != nil }?.state
    }

    /// The session states the app reported after `events[mark]`, for a failure message.
    func stateNote(since mark: Int) -> String {
        guard process?.isRunning == true else { return "RemoteMac is not running" }
        pollEvents()
        let changes = events.dropFirst(mark).compactMap { event in event.state.map { "\(event.tab ?? "-") \($0)" } }
        guard changes.isEmpty else { return "RemoteMac session states during the wait: \(changes.joined(separator: " -> "))" }
        let latest = events.last { $0.state != nil }.map { "\($0.tab ?? "-") \($0.state ?? "-")" } ?? "none reported"
        return "RemoteMac session state unchanged during the wait (\(latest))"
    }

    /// Waits until every tab reports `connected` or an end state; returns the connected aliases.
    func waitForConnections(_ aliases: [String], timeout: TimeInterval) -> Set<String> {
        spin(timeout) {
            self.pollEvents()
            return aliases.allSatisfy { alias in
                guard let state = self.latestState(of: alias) else { return false }
                return state == "connected" || state.hasPrefix("failed") || state.hasPrefix("disconnected")
            } || self.process?.isRunning == false
        }
        return Set(aliases.filter { latestState(of: $0) == "connected" })
    }

    /// The app's main window, once it exists.
    func mainWindow(timeout: TimeInterval = 15) -> AXUIElement? {
        guard let pid else { return nil }
        var window: AXUIElement?
        spin(timeout) {
            window = AX.windows(of: pid).first { AX.subrole($0) == (kAXStandardWindowSubrole as String) }
            return window != nil
        }
        return window
    }

    /// Quits through the control channel (disconnect, never log off), then terminates if needed.
    func quit() {
        guard let process, process.isRunning else { return }
        try? send("quit")
        if !spin(20, until: { !process.isRunning }) {
            process.terminate()
            spin(5) { !process.isRunning }
        }
        try? controlHandle?.close()
        controlHandle = nil
        self.process = nil
    }
}

/// Streams RemoteMac's clipboard diagnostics while the harness waits on the clipboard, so a
/// failure can say how far the exchange got. RemoteMac logs format IDs, sizes and timings only,
/// never clipboard contents (`ClipboardChannel`, category "clipboard").
final class AppClipboardLog {
    /// What RemoteMac reported for CF_UNICODETEXT (format 13) during the capture.
    struct Summary {
        var announcedText = 0
        var textRequests = 0
        var textAnswerBytes: [Int] = []
        var textAnswerFailures = 0
    }

    private let process = Process()
    private let lock = NSLock()
    private var output = Data()
    private var cleanupToken: Int?

    /// Starts `log stream` for the app process `pid` and waits until it is attached; nil when it
    /// cannot run.
    static func start(pid: Int32) -> AppClipboardLog? {
        let capture = AppClipboardLog()
        let pipe = Pipe()
        capture.process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        capture.process.arguments = ["stream", "--style", "compact", "--level", "debug", "--predicate",
                                     "subsystem == \"com.remotemac.app\" AND category == \"clipboard\" AND processIdentifier == \(pid)"]
        capture.process.standardOutput = pipe
        capture.process.standardError = pipe
        capture.process.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak capture] handle in
            let data = handle.availableData
            guard let capture, !data.isEmpty else { return }
            capture.lock.lock()
            capture.output.append(data)
            capture.lock.unlock()
        }
        do {
            try capture.process.run()
        } catch {
            Log.info("RemoteMac clipboard log unavailable: \(error.localizedDescription)")
            pipe.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        let process = capture.process
        capture.cleanupToken = Cleanup.shared.add("stop the RemoteMac clipboard log") { if process.isRunning { process.terminate() } }
        // `log stream` prints its filter line once it is attached.
        spin(3) { !capture.text.isEmpty || !process.isRunning }
        return capture
    }

    private var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: output, as: UTF8.self)
    }

    /// Lines RemoteMac logged (the `log` header excluded).
    var lines: [String] {
        text.split(separator: "\n").map(String.init).filter { $0.contains("[com.remotemac.app:") }
    }

    /// Why the capture has nothing to show, or nil while it runs normally.
    var unavailableReason: String? {
        guard !process.isRunning else { return nil }
        let first = text.split(separator: "\n").first.map(String.init) ?? "no output"
        return "log stream exited with status \(process.terminationStatus): \(first.prefix(120))"
    }

    func stop() {
        if let cleanupToken { Cleanup.shared.run(cleanupToken) }
        cleanupToken = nil
        spin(2) { !self.process.isRunning }
    }

    func summary() -> Summary {
        var result = Summary()
        for line in lines {
            if let range = line.range(of: "announced ") {
                let ids = line[range.upperBound...].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if ids.contains("13") { result.announcedText += 1 }
            } else if line.contains("server requested format 13 ") {
                result.textRequests += 1
            } else if let range = line.range(of: "answered format 13: ") {
                let rest = line[range.upperBound...]
                if rest.hasPrefix("failure") {
                    result.textAnswerFailures += 1
                } else if let bytes = Int(rest.prefix { $0.isNumber }) {
                    result.textAnswerBytes.append(bytes)
                }
            }
        }
        return result
    }
}

extension RemoteMacAppDriver.Tab {
    /// The test VPS, with clipboard on (it is where every input and clipboard check runs).
    static func testHost(_ context: TestHostContext, clipboard: Bool = true) -> Self {
        Self(alias: "test-vps", host: context.config.host, port: context.config.port, username: context.config.username,
             domain: nil, password: context.password, clipboard: clipboard, audio: false, dynamicResolution: true, viewOnly: false)
    }
}

/// Opens RemoteMac with the test VPS, sizes its window and waits for the session.
final class RemoteMacClientSession {
    let driver: RemoteMacAppDriver
    private(set) var window: AXUIElement?

    init(appURL: URL = RemoteMacAppDriver.defaultAppURL()) {
        driver = RemoteMacAppDriver(appURL: appURL)
    }

    var pid: pid_t? { driver.pid }

    var isOpen: Bool { driver.process?.isRunning == true }

    /// Launches and connects, or just re-activates when already open.
    func open(_ context: TestHostContext, frame: CGRect, clipboard: Bool = true) throws {
        if isOpen, let pid {
            Frontmost.activate(pid)
            return
        }
        try driver.launch(tabs: [.testHost(context, clipboard: clipboard)])
        guard let window = driver.mainWindow() else { throw HarnessError("RemoteMac showed no window") }
        self.window = window
        AX.setFrame(window, frame)
        guard driver.waitForConnections(["test-vps"], timeout: 60).contains("test-vps") else {
            throw HarnessError("RemoteMac did not connect to the test VPS (state: \(driver.latestState(of: "test-vps") ?? "none"))")
        }
        spin(3) // first frames and the dynamic resize settle
        if let pid { Frontmost.activate(pid) }
    }

    func close() {
        driver.quit()
    }
}
