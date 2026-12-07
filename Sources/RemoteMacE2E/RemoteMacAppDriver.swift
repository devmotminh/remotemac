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
