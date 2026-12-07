import AppKit
import ConnectionKit
import Foundation
import QuartzCore
import RDPSession

/// Test-only launch contract for the end-to-end harness. Nothing here is active unless both `--e2e` and
/// `--e2e-store <dir>` are on the command line: without them every `--e2e…` option is ignored (with one
/// warning), so the harness can never run against the real connections file and Keychain.
///
/// - `--e2e-store <dir>`: connections.json, known_hosts.json and settings.plist live in `<dir>`;
///   passwords are held in memory only.
/// - `--e2e-credentials-stdin`: read one JSON line `{"<connection-uuid>":"<password>"}` from stdin into that
///   in-memory store. The only way passwords enter: never argv or the environment.
/// - `--e2e-open <uuid>` (repeatable): open these connections as tabs at launch, in order; the first is focused.
///   A connection without a password in the store fails at once instead of prompting; it never tries an
///   empty password.
/// - `--e2e-view-only <uuid>` (repeatable): open those tabs watch-only, with clipboard and audio off.
/// - `--e2e-control <fifo>`: line commands `open <uuid>` (new tab at the right end, as `--e2e-open`),
///   `select-tab <n>`, `close-tab <n>` (1-based, in tab-bar order; a normal disconnect, never a log-off)
///   and `quit`.
/// - `--e2e-events <file>`: JSON lines, one per session per stats tick and one per tab switch. `t`,
///   `commandAt` and `firstPresentAt` are host-clock seconds (`mach_absolute_time` in seconds); tabs are
///   named by connection name only, never host or user.
///
/// There is deliberately no flag to accept certificates: trust on first use runs as for users, against the
/// known-hosts file in the store directory.
struct E2ELaunchOptions: Equatable {
    var storeDirectory: URL?
    var credentialsFromStdin = false
    var openIDs: [UUID] = []
    var viewOnlyIDs: Set<UUID> = []
    var controlPath: String?
    var eventsPath: String?

    enum ParseError: Error, Equatable, CustomStringConvertible {
        case missingValue(String)
        case invalidUUID(option: String, value: String)
        case unknownOption(String)

        var description: String {
            switch self {
            case .missingValue(let option): return "\(option) needs a value"
            case .invalidUUID(let option, let value): return "\(option): '\(value)' is not a UUID"
            case .unknownOption(let option): return "unknown option \(option)"
            }
        }
    }

    /// The options in `arguments` (without the executable), or nil unless both `--e2e` and
    /// `--e2e-store <dir>` are present. Arguments that are not `--e2e…` (AppKit's `-Key value` defaults, for
    /// example) are left alone.
    static func parse(_ arguments: [String]) throws -> E2ELaunchOptions? {
        guard isEnabled(arguments) else { return nil }
        var options = E2ELaunchOptions()
        var index = 0
        func value(for option: String) throws -> String {
            index += 1
            guard index < arguments.count, !arguments[index].hasPrefix("--") else { throw ParseError.missingValue(option) }
            return arguments[index]
        }
        func uuid(for option: String) throws -> UUID {
            let raw = try value(for: option)
            guard let id = UUID(uuidString: raw) else { throw ParseError.invalidUUID(option: option, value: raw) }
            return id
        }
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--e2e": break
            case "--e2e-store":
                options.storeDirectory = URL(fileURLWithPath: (try value(for: argument) as NSString).expandingTildeInPath,
                                             isDirectory: true)
            case "--e2e-credentials-stdin": options.credentialsFromStdin = true
            case "--e2e-open":
                let id = try uuid(for: argument)
                if !options.openIDs.contains(id) { options.openIDs.append(id) }
            case "--e2e-view-only": options.viewOnlyIDs.insert(try uuid(for: argument))
            case "--e2e-control": options.controlPath = try value(for: argument)
            case "--e2e-events": options.eventsPath = try value(for: argument)
            default:
                if argument.hasPrefix("--e2e") { throw ParseError.unknownOption(argument) }
            }
            index += 1
        }
        return options
    }

    /// Both `--e2e` and `--e2e-store` with a value.
    private static func isEnabled(_ arguments: [String]) -> Bool {
        guard arguments.contains("--e2e"), let store = arguments.firstIndex(of: "--e2e-store") else { return false }
        return store + 1 < arguments.count && !arguments[store + 1].hasPrefix("--")
    }

    /// The warning to log when `--e2e…` options are present but ignored, or nil.
    static func ignoredOptionsWarning(_ arguments: [String]) -> String? {
        guard !isEnabled(arguments), arguments.contains(where: { $0.hasPrefix("--e2e") }) else { return nil }
        return "ignoring all --e2e options: they need both --e2e and --e2e-store <dir>"
    }

    /// Parses the stdin credentials line: a JSON object from connection UUID to password.
    static func parseCredentials(_ line: Data) throws -> [UUID: String] {
        struct Invalid: Error, CustomStringConvertible {
            let description: String
        }
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw Invalid(description: "credentials line is not a JSON object")
        }
        var result: [UUID: String] = [:]
        for (key, value) in object {
            guard let id = UUID(uuidString: key) else { throw Invalid(description: "credentials key '\(key)' is not a UUID") }
            guard let password = value as? String else { throw Invalid(description: "credentials value for \(key) is not a string") }
            result[id] = password
        }
        return result
    }
}

/// A line read from the control FIFO.
enum E2EControlCommand: Equatable {
    case open(UUID)
    case selectTab(Int)
    case closeTab(Int)
    case quit

    init?(line: String) {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        switch (parts.first, parts.count) {
        case ("quit"?, 1): self = .quit
        case ("open"?, 2):
            guard let id = UUID(uuidString: String(parts[1])) else { return nil }
            self = .open(id)
        case ("select-tab"?, 2):
            guard let n = Int(parts[1]), n >= 1 else { return nil }
            self = .selectTab(n)
        case ("close-tab"?, 2):
            guard let n = Int(parts[1]), n >= 1 else { return nil }
            self = .closeTab(n)
        default: return nil
        }
    }
}

extension SessionState {
    /// State as written to the events file: `connected`, `connecting`, `reconnecting(<n>)`,
    /// `disconnected(<reason>)` or `failed(<message>)`. Reasons and messages are SessionErrorMapper's fixed
    /// texts, which never contain the host or user. A tab that has not started yet counts as connecting.
    var e2eName: String {
        switch self {
        case .idle, .connecting: return "connecting"
        case .connected: return "connected"
        case .reconnecting(let attempt): return "reconnecting(\(attempt))"
        case .disconnected(let reason): return "disconnected(\(reason ?? ""))"
        case .failed(let message): return "failed(\(message))"
        }
    }
}

/// Host-clock seconds: `mach_absolute_time` converted with the timebase. Same clock as `CACurrentMediaTime`
/// and `CAMetalDrawable.presentedTime`.
enum HostClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func now() -> CFTimeInterval {
        Double(mach_absolute_time()) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }
}

/// Runs the harness side of the contract inside the app: opens tabs, follows control commands and writes
/// events.
@MainActor
final class E2EHarness {
    let options: E2ELaunchOptions
    private var events: E2EEventWriter?
    private weak var mainWindow: MainWindowController?
    private var sessions: SessionManager?
    private var terminate: (() -> Void)?

    private var lastActiveID: UUID?
    private var pendingCommandAt: CFTimeInterval?
    private var pendingSwitch: (to: UUID, name: String, commandAt: CFTimeInterval, monitor: MainStallMonitor)?
    private var switchGeneration = 0
    private static let switchTimeout: TimeInterval = 5

    /// Parses the process arguments. Exits with status 64 on a malformed `--e2e` command line, since a
    /// harness run with half-applied options would measure the wrong thing.
    static func fromProcessArguments() -> E2EHarness? {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if let warning = E2ELaunchOptions.ignoredOptionsWarning(arguments) {
            warn(warning)
            appLog.warning("\(warning, privacy: .public)")
            return nil
        }
        do {
            guard let options = try E2ELaunchOptions.parse(arguments) else { return nil }
            return E2EHarness(options: options)
        } catch {
            fail("\(error)")
        }
    }

    private init(options: E2ELaunchOptions) {
        self.options = options
    }

    /// Store file and credentials for this run: in the store directory with in-memory passwords. Nil only
    /// if no store directory was given, which `parse` never allows.
    func prepareStore() -> (storeURL: URL, credentials: CredentialStore, knownHosts: KnownHostsStore)? {
        guard let directory = options.storeDirectory else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            Self.fail("cannot create store directory: \(error.localizedDescription)")
        }
        Preferences.useSettingsFile(directory.appendingPathComponent("settings.plist"))
        let credentials = InMemoryCredentialStore()
        if options.credentialsFromStdin {
            guard let line = FileHandle.standardInput.readLine() else { Self.fail("no credentials line on stdin") }
            do {
                for (id, password) in try E2ELaunchOptions.parseCredentials(line) {
                    try credentials.setPassword(password, for: id)
                }
            } catch {
                Self.fail("\(error)")
            }
        }
        return (directory.appendingPathComponent("connections.json"), credentials,
                KnownHostsStore(fileURL: directory.appendingPathComponent("known_hosts.json")))
    }

    /// Hooks into the main window, opens the requested tabs and starts listening for commands.
    /// `terminate` must quit without the quit confirmation.
    func attach(to mainWindow: MainWindowController, terminate: @escaping () -> Void) {
        self.mainWindow = mainWindow
        self.sessions = mainWindow.sessions
        self.terminate = terminate
        mainWindow.viewOnlyConnectionIDs = options.viewOnlyIDs
        mainWindow.promptsForMissingCredentials = false
        if let path = options.eventsPath {
            do { events = try E2EEventWriter(path: path) } catch { Self.fail("cannot open events file: \(error.localizedDescription)") }
        }
        mainWindow.onSessionCreated = { [weak self] tab in self?.observe(tab) }

        for id in options.openIDs {
            guard mainWindow.store.connection(id) != nil else {
                Self.warn("--e2e-open \(id.uuidString): no such connection")
                continue
            }
            mainWindow.openConnection(id)
        }
        if let first = options.openIDs.first { mainWindow.sessions.select(first) }
        lastActiveID = mainWindow.sessions.activeID

        NotificationCenter.default.addObserver(self, selector: #selector(sessionsChanged),
                                               name: SessionManager.didChange, object: mainWindow.sessions)
        if let path = options.controlPath { startControlReader(path: path) }
    }

    // MARK: Events

    private func observe(_ tab: SessionViewController) {
        tab.onStats = { [weak self] tab, stats in
            self?.events?.write([
                "t": HostClock.now(),
                "tab": tab.info.name,
                "state": tab.state.e2eName,
                "fps": stats.framesPerSecond,
                "inboundBps": stats.inboundBytesPerSecond,
                "droppedInputEvents": stats.droppedInputEvents,
                "codec": stats.codec ?? NSNull(),
            ])
        }
        tab.onFramePresented = { [weak self] tab, time in self?.framePresented(tab, at: time) }
    }

    @objc private func sessionsChanged() {
        guard let sessions else { return }
        let active = sessions.activeID
        defer { lastActiveID = active }
        guard active != lastActiveID, let active, let tab = sessions.tab(for: active) else { return }
        let commandAt = pendingCommandAt ?? HostClock.now()
        pendingCommandAt = nil
        finishSwitch(firstPresentAt: nil)
        let monitor = MainStallMonitor()
        monitor.record(delay: max(0, HostClock.now() - commandAt))   // the command's own wait for the main queue
        monitor.start()
        pendingSwitch = (active, tab.info.name, commandAt, monitor)
        switchGeneration += 1
        let generation = switchGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.switchTimeout) { [weak self] in
            guard let self, self.switchGeneration == generation else { return }
            self.finishSwitch(firstPresentAt: nil)
        }
    }

    private func framePresented(_ tab: SessionViewController, at time: CFTimeInterval) {
        guard let pending = pendingSwitch, pending.to == tab.info.connectionID, time >= pending.commandAt else { return }
        finishSwitch(firstPresentAt: time)
    }

    private func finishSwitch(firstPresentAt: CFTimeInterval?) {
        guard let pending = pendingSwitch else { return }
        pendingSwitch = nil
        let stallMs = pending.monitor.stop() * 1000
        events?.write([
            "t": HostClock.now(),
            "event": "switch",
            "to": pending.name,
            "commandAt": pending.commandAt,
            "firstPresentAt": firstPresentAt.map { $0 as Any } ?? NSNull(),
            "mainStallMaxMs": stallMs,
        ])
    }

    // MARK: Control

    private func startControlReader(path: String) {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFIFO else { Self.fail("--e2e-control \(path) is not a FIFO") }
        let thread = Thread { [weak self] in
            // Each writer may open, write and close; keep reopening until the app quits.
            while true {
                guard let file = fopen(path, "r") else {
                    E2EHarness.warn("control FIFO could not be opened; commands stop")
                    return
                }
                var buffer: UnsafeMutablePointer<CChar>?
                var capacity = 0
                while getline(&buffer, &capacity, file) > 0, let buffer {
                    let readAt = HostClock.now()
                    let line = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !line.isEmpty else { continue }
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated { self?.handle(line: line, readAt: readAt) }
                    }
                }
                free(buffer)
                fclose(file)
            }
        }
        thread.name = "RemoteMac E2E control"
        thread.start()
    }

    private func handle(line: String, readAt: CFTimeInterval) {
        guard let command = E2EControlCommand(line: line), let sessions else {
            Self.warn("ignored control command: \(line)")
            return
        }
        switch command {
        case .open(let id):
            guard let mainWindow, mainWindow.store.connection(id) != nil else {
                Self.warn("open \(id.uuidString): no such connection")
                return
            }
            pendingCommandAt = readAt
            mainWindow.openConnection(id)
            pendingCommandAt = nil
        case .selectTab(let n):
            guard n <= sessions.tabs.count else { Self.warn("select-tab \(n): only \(sessions.tabs.count) tabs"); return }
            pendingCommandAt = readAt
            sessions.selectTab(number: n)
            pendingCommandAt = nil
        case .closeTab(let n):
            guard n <= sessions.tabs.count else { Self.warn("close-tab \(n): only \(sessions.tabs.count) tabs"); return }
            pendingCommandAt = readAt
            sessions.close(sessions.tabs[n - 1].info.connectionID)
            pendingCommandAt = nil
        case .quit:
            quit()
        }
    }

    /// Disconnects every session (a disconnect, never a log-off), waits briefly for them to finish, then quits.
    private func quit() {
        finishSwitch(firstPresentAt: nil)
        guard let sessions else { terminate?(); return }
        let closing = sessions.tabs
        sessions.closeAll()
        let deadline = Date().addingTimeInterval(3)
        func waitThenQuit() {
            let busy = closing.contains { tab in
                switch tab.state {
                case .connecting, .connected, .reconnecting: return true
                case .idle, .disconnected, .failed: return false
                }
            }
            if busy && Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { waitThenQuit() } }
            } else {
                events?.close()
                terminate?()
            }
        }
        waitThenQuit()
    }

    // MARK: Diagnostics

    nonisolated private static func warn(_ message: String) {
        FileHandle.standardError.write(Data("RemoteMac e2e: \(message)\n".utf8))
    }

    nonisolated private static func fail(_ message: String) -> Never {
        warn(message)
        exit(64)
    }
}

/// Appends JSON lines to the events file off the main thread.
private final class E2EEventWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "com.remotemac.e2e.events")

    init(path: String) throws {
        let url = URL(fileURLWithPath: path)
        try Data().write(to: url)
        handle = try FileHandle(forWritingTo: url)
    }

    func write(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        queue.async { [handle] in
            do {
                try handle.write(contentsOf: data + Data("\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("RemoteMac e2e: writing events failed\n".utf8))
            }
        }
    }

    func close() {
        queue.sync { try? handle.synchronize(); try? handle.close() }
    }
}

/// Measures how long the main queue takes to run a block posted from another thread, sampled every 2 ms.
/// The maximum is the longest main-thread stall seen while running.
final class MainStallMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var maxDelay: CFTimeInterval = 0
    private var outstanding = false
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.remotemac.e2e.stall", qos: .userInteractive)

    func record(delay: CFTimeInterval) {
        lock.lock(); defer { lock.unlock() }
        maxDelay = max(maxDelay, delay)
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .microseconds(200))
        timer.setEventHandler { [weak self] in self?.ping() }
        lock.lock(); self.timer = timer; lock.unlock()
        timer.resume()
    }

    /// Stops sampling and returns the largest delay in seconds.
    func stop() -> CFTimeInterval {
        lock.lock(); defer { lock.unlock() }
        timer?.cancel()
        timer = nil
        return maxDelay
    }

    private func ping() {
        lock.lock()
        guard !outstanding, timer != nil else { lock.unlock(); return }
        outstanding = true
        lock.unlock()
        let sent = HostClock.now()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let delay = HostClock.now() - sent
            self.lock.lock()
            self.outstanding = false
            self.maxDelay = max(self.maxDelay, delay)
            self.lock.unlock()
        }
    }
}

private extension FileHandle {
    /// Reads bytes up to the first newline (or end of input). Nil when nothing was read.
    func readLine() -> Data? {
        var line = Data()
        while true {
            guard let byte = try? read(upToCount: 1), let first = byte.first else { break }
            if first == UInt8(ascii: "\n") { break }
            line.append(first)
        }
        return line.isEmpty ? nil : line
    }
}
