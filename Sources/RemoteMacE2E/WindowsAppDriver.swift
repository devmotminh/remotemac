import AppKit
import Foundation

/// Drives Microsoft Windows App for the latency baseline: opens a temporary
/// .rdp for the test VPS, types the password only into Windows App's own secure field, and
/// closes only the window it opened.
final class WindowsAppDriver {
    static let bundleID = "com.microsoft.rdc.macos"
    static let appName = "Windows App"
    static let connectionName = "remotemac-latency"

    private var rdpURL: URL?
    private var preexisting: [AXUIElement] = []
    private(set) var window: AXUIElement?
    private var passwordTyped = false

    var pid: pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first?.processIdentifier
    }

    static var isInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    /// The .rdp text; it holds the host and user name, so it only ever lives in a 0600 temp file.
    static func rdpContents(host: String, port: Int, username: String, width: Int, height: Int) -> String {
        [
            "full address:s:\(host):\(port)",
            "username:s:\(username)",
            "screen mode id:i:1",
            "desktopwidth:i:\(width)",
            "desktopheight:i:\(height)",
            "dynamic resolution:i:1",
            "use multimon:i:0",
            "redirectclipboard:i:1", // the harness agent answers through the clipboard
            "audiomode:i:2",
            "prompt for credentials on client:i:0",
            "authentication level:i:2",
        ].joined(separator: "\r\n") + "\r\n"
    }

    /// Starts a new logical connection: the password may be typed once more. Call once before
    /// the attempts of one connection, never between them, so a Windows App that shows an error
    /// instead of a new prompt does not get the password again on a retry (lockout risk).
    func beginConnection() {
        passwordTyped = false
    }

    func connect(_ context: TestHostContext, frame: CGRect, timeout: TimeInterval = 90) throws {
        guard Self.isInstalled else { throw PendingUser("Windows App is not installed") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remotemac-e2e-rdp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        Cleanup.shared.add("remove temporary .rdp") { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(Self.connectionName + ".rdp")
        let text = Self.rdpContents(host: context.config.host, port: context.config.port, username: context.config.username,
                                    width: Int(frame.width), height: Int(frame.height))
        FileManager.default.createFile(atPath: url.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600])
        rdpURL = url

        preexisting = pid.map { AX.windows(of: $0) } ?? []
        // `passwordTyped` is not reset here: retries of one connection share it (see
        // beginConnection), so the password is typed at most once per connection.
        let opened = try runTool("/usr/bin/open", ["-a", Self.appName, url.path])
        guard opened.status == 0 else { throw HarnessError("open -a \"Windows App\" failed (\(opened.status))") }
        Cleanup.shared.add("close the Windows App session window") { [weak self] in self?.disconnect() }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            spin(0.5)
            guard let pid else { continue }
            try handlePrompts(pid: pid, password: context.password)
            if let session = sessionWindow(pid: pid) {
                window = session
                AX.setFrame(session, frame)
                spin(6) // the desktop paints and the dynamic resolution settles
                AX.setFrame(session, frame)
                Frontmost.activate(pid)
                return
            }
        }
        throw HarnessError("Windows App did not open a session window within \(Int(timeout)) s")
    }

    private func isNew(_ window: AXUIElement) -> Bool {
        !preexisting.contains { CFEqual($0, window) }
    }

    /// The new window titled after the .rdp file, large enough to be a desktop.
    private func sessionWindow(pid: pid_t) -> AXUIElement? {
        AX.windows(of: pid).first { window in
            guard isNew(window), let title = AX.title(window), title.contains(Self.connectionName),
                  let frame = AX.frame(window), frame.width >= 600, frame.height >= 400 else { return false }
            return AX.find(in: window, maxDepth: 6) { AX.subrole($0) == (kAXSecureTextFieldSubrole as String) } == nil
        }
    }

    /// Credential prompt: types the password once, and only when the focused element is a
    /// secure text field owned by Windows App. Certificate prompt for this host: Continue.
    private func handlePrompts(pid: pid_t, password: String) throws {
        if let field = AX.focusedSecureField(of: pid) {
            guard !passwordTyped else {
                throw PendingUser("Windows App asked for the password again; not retrying (lockout risk). Connect it by hand and rerun with --client windowsapp --attach.")
            }
            guard Frontmost.activate(pid), AX.focusedSecureField(of: pid) != nil else { return }
            guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, password as CFString) == .success else {
                throw PendingUser("Windows App's password field refused input; connect it by hand and rerun with --client windowsapp --attach.")
            }
            passwordTyped = true
            spin(0.3)
            // Never tick "remember"; confirm with the default button or Return.
            let root = AX.app(pid)
            if let button = AX.button(titled: ["Continue", "Connect", "OK", "Sign In", "Submit"], in: root) {
                _ = AX.press(button)
            } else if Frontmost.pid() == pid {
                KeyInjector.press(VirtualKey.returnKey)
            }
            return
        }
        for window in AX.windows(of: pid) where isNew(window) {
            let mentionsCertificate = AX.find(in: window, maxDepth: 6) { element in
                let value: String? = AX.attribute(element, kAXValueAttribute)
                return (value ?? AX.title(element) ?? "").localizedCaseInsensitiveContains("certificate")
            } != nil
            if mentionsCertificate, let button = AX.button(titled: ["Continue"], in: window) {
                _ = AX.press(button)
                Log.info("Windows App: accepted the certificate prompt for the test VPS")
            }
        }
    }

    /// Takes the frontmost Windows App session window the user connected by hand.
    func attach(frame: CGRect) throws {
        guard let pid, let session = AX.windows(of: pid).first(where: { (AX.frame($0)?.width ?? 0) >= 600 }) else {
            throw PendingUser("No Windows App session window found; connect to the test VPS in Windows App first.")
        }
        window = session
        preexisting = []
        AX.setFrame(session, frame)
        spin(4)
        Frontmost.activate(pid)
    }

    /// Closes only the window this driver opened; Windows App itself keeps running.
    func disconnect() {
        guard let window, let pid else { return }
        self.window = nil
        guard AX.close(window) else { return }
        spin(10) {
            if let sheetButton = AX.button(titled: ["Disconnect"], in: AX.app(pid)) { _ = AX.press(sheetButton) }
            return !AX.windows(of: pid).contains { CFEqual($0, window) }
        }
    }
}
