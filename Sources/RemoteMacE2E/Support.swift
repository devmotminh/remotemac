import AppKit
import Foundation

/// Harness failure. Messages never carry hosts, user names or passwords.
struct HarnessError: Error, CustomStringConvertible {
    var description: String

    init(_ description: String) {
        self.description = description
    }
}

/// Console output. Only ever given aliases, timings and sizes.
enum Log {
    static func info(_ message: String) {
        FileHandle.standardError.write(Data("[e2e] \(message)\n".utf8))
    }
}

/// Runs the main run loop (where RDPSession delegate callbacks and AppKit events arrive)
/// until `condition` holds or `timeout` passes. Returns the final value of `condition`.
@discardableResult
func spin(_ timeout: TimeInterval, until condition: () -> Bool = { false }) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        let step = min(deadline, Date().addingTimeInterval(0.005))
        if AppKitPump.enabled {
            // nextEvent also runs the run loop (timers, the main queue) until `step`.
            if let event = NSApp.nextEvent(matching: .any, until: step, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        } else {
            RunLoop.main.run(mode: .default, before: step)
        }
    }
    return condition()
}

/// Set once this process shows its own window (the Telex canary), so `spin` dispatches
/// AppKit events instead of only running the run loop.
enum AppKitPump {
    static var enabled = false

    static func start() {
        guard !enabled else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        enabled = true
    }
}

/// Runs async work while keeping the main run loop turning, and returns its result.
func runAsync<T>(timeout: TimeInterval, _ operation: @escaping () async throws -> T) throws -> T {
    let box = ResultBox<T>()
    Task.detached {
        do { box.set(.success(try await operation())) } catch { box.set(.failure(error)) }
    }
    guard spin(timeout, until: { box.value != nil }), let outcome = box.value else {
        throw HarnessError("An asynchronous step timed out after \(Int(timeout)) s")
    }
    return try outcome.get()
}

/// A result written once from another thread and polled from the main thread.
final class ResultBox<T> {
    private let lock = NSLock()
    private var stored: Result<T, Error>?

    func set(_ result: Result<T, Error>) {
        lock.lock()
        defer { lock.unlock() }
        stored = result
    }

    var value: Result<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// Host time in seconds (the clock of `mach_absolute_time`, CGEvent timestamps and
/// ScreenCaptureKit presentation times).
enum HostClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func now() -> UInt64 { mach_absolute_time() }

    static func seconds(_ ticks: UInt64) -> Double {
        Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }

    static func nanoseconds(fromTicks ticks: UInt64) -> UInt64 {
        ticks * UInt64(timebase.numer) / UInt64(timebase.denom)
    }

    static func nowSeconds() -> Double { seconds(now()) }
}

/// Restore actions run once, in reverse order, on normal exit and on SIGINT/SIGTERM/SIGHUP.
final class Cleanup {
    static let shared = Cleanup()

    private let lock = NSLock()
    private var actions: [(id: Int, name: String, run: () -> Void)] = []
    private var nextID = 0
    private var signalSources: [DispatchSourceSignal] = []
    private let signalQueue = DispatchQueue(label: "RemoteMacE2E.signals")

    /// Registers an action; returns a token to run it early with `run(_:)`.
    @discardableResult
    func add(_ name: String, _ action: @escaping () -> Void) -> Int {
        lock.lock()
        defer { lock.unlock() }
        nextID += 1
        actions.append((nextID, name, action))
        return nextID
    }

    /// Runs one action now and forgets it.
    func run(_ token: Int) {
        lock.lock()
        let index = actions.firstIndex { $0.id == token }
        let action = index.map { actions.remove(at: $0) }
        lock.unlock()
        action?.run()
    }

    func runAll() {
        while true {
            lock.lock()
            let action = actions.popLast()
            lock.unlock()
            guard let action else { return }
            Log.info("cleanup: \(action.name)")
            action.run()
        }
    }

    /// How long a signal waits for the main thread before cleaning up from the signal queue.
    static let signalMainThreadGrace: TimeInterval = 10

    /// Set by the first signal; later signals are ignored while it cleans up. Under `lock`.
    private var signalReceived = false
    /// Set by whichever path runs the signal cleanup first. Under `lock`.
    private var signalCleanupClaimed = false

    func installSignalHandlers() {
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
            source.setEventHandler { [weak self] in
                guard let self else { exit(128 + sig) }
                lock.lock()
                let first = !signalReceived
                signalReceived = true
                lock.unlock()
                guard first else { return }
                Log.info("signal \(sig): restoring state and exiting")
                // The actions drive the main run loop and AppKit, restore the pasteboard and input
                // sources and touch the commands' main-thread state, so they run on the main
                // thread: it services the main queue whenever it spins, which it does while it
                // waits for anything. Only a main thread stuck in a blocking call falls back to
                // the signal queue, after a grace period.
                // Scheduled as a run-loop block, not a main-queue block: the cleanup spins the run
                // loop while sessions disconnect, and their state callbacks arrive on the main queue,
                // which GCD will not drain while a main-queue block is still executing.
                let mainLoop = CFRunLoopGetMain()
                CFRunLoopPerformBlock(mainLoop, CFRunLoopMode.commonModes.rawValue) {
                    self.runSignalCleanup(sig, onMainThread: true)
                }
                CFRunLoopWakeUp(mainLoop)
                signalQueue.asyncAfter(deadline: .now() + Self.signalMainThreadGrace) {
                    self.runSignalCleanup(sig, onMainThread: false)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func runSignalCleanup(_ sig: Int32, onMainThread: Bool) {
        lock.lock()
        let claimed = !signalCleanupClaimed
        signalCleanupClaimed = true
        lock.unlock()
        guard claimed else { return }
        if !onMainThread {
            Log.info("the main thread is blocked: cleaning up from the signal handler")
        }
        runAll()
        exit(128 + sig)
    }
}

/// Keeps the display and system awake for a GUI run. `caffeinate -w`
/// exits by itself when this process ends, even after a crash.
enum Caffeinate {
    static func start() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        process.arguments = ["-dimsu", "-w", String(getpid())]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            Cleanup.shared.add("stop caffeinate") { if process.isRunning { process.terminate() } }
        } catch {
            Log.info("caffeinate could not start: \(error.localizedDescription)")
        }
    }
}

/// Runs a tool and returns its standard output (for tools that print no secrets).
@discardableResult
func runTool(_ path: String, _ arguments: [String], timeout: TimeInterval = 30) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    watchdog.cancel()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}
