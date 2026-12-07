import Foundation

/// `~/.config/remotemac/test-host.json`: the primary test VPS (alias `test-vps` in prompts and
/// reports) and the load-test source. `label` is the operator's own name for the test VPS, shown
/// only in the confirmation prompt on the terminal so the operator can check which machine it is.
struct TestHostConfig: Decodable {
    var host: String
    var port: Int
    var username: String
    var keychainService: String
    var label: String?
    var loadTestSource: String?
    var loadTestCount: Int?

    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/remotemac/test-host.json")

    static func load() throws -> TestHostConfig {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw HarnessError("No test host configured (~/.config/remotemac/test-host.json)")
        }
        do {
            return try JSONDecoder().decode(TestHostConfig.self, from: Data(contentsOf: fileURL))
        } catch {
            // The decoding error could quote values from the file, so it is not shown.
            throw HarnessError("The test host file could not be read")
        }
    }
}

/// Reads a password into this process through a pipe from
/// `/usr/bin/security find-generic-password -s <service> -w`, so it never appears in argv,
/// the environment or a log. The item's access list names the `security` tool, so any other
/// reader would get a blocking SecurityAgent prompt.
enum KeychainPassword {
    static func read(service: String, timeout: TimeInterval = 15) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-w"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()

        let timedOut = TimeoutFlag()
        let watchdog = DispatchWorkItem {
            if process.isRunning {
                timedOut.set()
                process.terminate()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        if timedOut.value {
            throw HarnessError("Reading the test password from the Keychain timed out")
        }
        guard process.terminationStatus == 0,
              let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines), !value.isEmpty
        else {
            throw HarnessError("The test password is not in the Keychain (exit \(process.terminationStatus))")
        }
        return value
    }

    private final class TimeoutFlag {
        private let lock = NSLock()
        private var flag = false
        func set() { lock.lock(); flag = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    }
}

/// The primary test host with its password loaded, plus the guard that keeps both out of reports.
struct TestHostContext {
    var config: TestHostConfig
    var password: String

    static func load() throws -> TestHostContext {
        let config = try TestHostConfig.load()
        let password = try KeychainPassword.read(service: config.keychainService)
        return TestHostContext(config: config, password: password)
    }

    func addSecrets(to guardian: inout SecretGuard) {
        guardian.addSubstring(config.host)
        guardian.addSubstring(password)
        guardian.addToken(config.username)
    }
}
