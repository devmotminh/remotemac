import Foundation

/// Asks the person at the terminal to confirm that the remote machines are idle before any RDP
/// connection is made. Connecting with the same account takes over the logged-in console session,
/// and disconnecting leaves it disconnected, which breaks unattended automation running there
/// (browser profiles, agents). Typed input could also land in a foreground window the harness
/// did not open. There is deliberately no flag or environment variable that skips this: only an
/// operator typing on the controlling terminal can confirm.
enum OperatorConfirmation {
    static let phrase = "idle"

    /// True only for the exact confirmation phrase (surrounding whitespace ignored).
    static func accepts(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespacesAndNewlines) == phrase
    }

    /// The prompt text; `machines` uses aliases only, never host names.
    static func prompt(machines: String, actions: String) -> String {
        """

        ==> Operator confirmation required
        This run connects to: \(machines).
        It will: \(actions).
        Connecting takes over the logged-in desktop session of that account; disconnecting leaves it
        disconnected. Unattended automation on those machines (browser profiles, agents, scheduled
        GUI jobs) can break, and keystrokes could reach a window that is not the harness's own.
        Continue only if nothing unattended is running there and nobody is using them.
        Type "\(phrase)" to confirm, anything else to abort:\u{20}
        """
    }

    /// Prompts on /dev/tty and throws unless the operator types the phrase. Refuses when there is
    /// no controlling terminal (an unattended run cannot confirm).
    static func require(machines: String, actions: String) throws {
        guard let tty = FileHandle(forUpdatingAtPath: "/dev/tty") else {
            throw PendingUser("No terminal to confirm that the remote machines are idle; run this from an interactive shell.")
        }
        defer { try? tty.close() }
        // The terminal only: names the configured test VPS so the operator can check it.
        if let config = try? TestHostConfig.load() {
            tty.write(Data("\nTest VPS (test-vps): \(config.label ?? "unnamed") at \(config.host):\(config.port), from \(TestHostConfig.fileURL.path)".utf8))
        }
        tty.write(Data(prompt(machines: machines, actions: actions).utf8))
        var line = Data()
        while true {
            guard let chunk = try? tty.read(upToCount: 1), let byte = chunk.first else { break }
            if byte == UInt8(ascii: "\n") { break }
            line.append(byte)
            if line.count > 256 { break }
        }
        guard accepts(String(decoding: line, as: UTF8.self)) else {
            throw PendingUser("The operator did not confirm that the remote machines are idle; nothing was connected.")
        }
        Log.info("operator confirmed the remote machines are idle")
    }
}
