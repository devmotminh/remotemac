import Foundation

/// Shortcuts typed into the frontmost client window with real key events. RemoteMac maps ⌘+key
/// to Ctrl+key. Callers check the remote foreground with the agent before each batch.
enum RemoteGUI {
    /// ⌘+key, which the remote receives as Ctrl+key.
    static func command(_ key: UInt16) {
        KeyInjector.press(key, modifiers: .command)
        spin(0.25)
    }

    static func selectAllAndDelete() {
        command(VirtualKey.a)
        KeyInjector.press(VirtualKey.delete)
        spin(0.3)
    }
}

/// The remote agent plus a RemoteMac window on the test VPS: the setup every GUI subcommand
/// shares. The agent is started through a short headless Run-dialog session, then RemoteMac
/// connects (clipboard on) and delivers the agent script.
final class AgentSession {
    let agent = RemoteAgent()
    let client: RemoteMacClientSession
    let frame: CGRect

    init(appURL: URL, frame: CGRect) {
        client = RemoteMacClientSession(appURL: appURL)
        self.frame = frame
    }

    var pid: pid_t? { client.pid }

    func start(_ host: TestHostContext) throws {
        try agent.startLoader(host)
        try client.open(host, frame: frame, clipboard: true)
        if let pid { Frontmost.activate(pid) }
        try agent.awaitReady()
    }

    /// Quits the agent (it closes its own windows and restores the original foreground window),
    /// then quits RemoteMac.
    func finish() {
        if client.isOpen { _ = try? agent.call("quit", timeout: 30) }
        client.close()
    }

    var foregroundNote: String {
        "Remote foreground window before the run: title hash \(agent.originalForegroundHash ?? "unknown"); restored by the agent at the end."
    }
}

/// Converts a safety stop into a report instead of a crash.
enum SafetyStop {
    static func reason(_ error: Error) -> String? {
        switch error {
        case let error as ForegroundMismatch: return error.description
        case let error as AgentUnreachable: return "Remote agent unreachable: \(error.description); nothing was typed"
        case let error as PendingUser: return error.description
        default: return nil
        }
    }
}
