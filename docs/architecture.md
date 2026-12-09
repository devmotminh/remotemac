# RemoteMac architecture

RemoteMac is a native macOS RDP client: Swift/AppKit, FreeRDP 3.x as static libraries, and Metal rendering. It requires macOS 14+ on Apple Silicon. It has one window, with a sidebar connection tree and one tab per open RDP session. Mac targets open in Apple Screen Sharing via `vnc://user@host`.

## Modules (SwiftPM, `Package.swift`)

| Module | Kind | Depends on | Owns |
|---|---|---|---|
| `InputEngine` | library, pure Swift (Foundation only) | — | Mac→Windows key mapping, scancode tables, and the hybrid scancode/Unicode decision |
| `ConnectionKit` | library (Foundation, CryptoKit, CommonCrypto, Security) | — | Connection model, folder tree with inheritance, JSON persistence, Keychain, mRemoteNG and `.rdp` import, encrypted export and import |
| `CFreeRDP` | C target | FreeRDP static libs | Umbrella header and small C helpers for callbacks |
| `RDPSession` | library | `CFreeRDP`, `InputEngine` | One FreeRDP client instance per session: connect, graphics, input, clipboard, audio, resize, suppress output, reconnect |
| `RemoteMac` | executable (AppKit) | all | Window, sidebar, tabs, Metal session view, sheets, settings, quick switcher, Screen Sharing launch |

The rule is that `InputEngine` and `ConnectionKit` never import AppKit or FreeRDP, so they unit-test fast. Only `RDPSession` talks to FreeRDP. Only `RemoteMac` talks to AppKit.

## Public API contracts

These are the seams between modules. Signatures may gain parameters, but the shapes below are what consumers code against.

### InputEngine

```swift
public enum WindowsKey: Equatable, Hashable {     // what to send to the remote
    case scancode(UInt16, extended: Bool)          // RDP scancode (set 1), extended flag for E0 keys
}

public struct MacModifiers: OptionSet { leftCommand, rightCommand, leftOption, rightOption,
    leftControl, rightControl, leftShift, rightShift, capsLock, function }

public enum KeyboardInputMode: String, Codable, CaseIterable { case auto, scancode, unicode }

/// One physical key event from AppKit, reduced to plain data (no NSEvent).
public struct MacKeyEvent { keyCode: UInt16; isDown: Bool; modifiers: MacModifiers;
    characters: String?; charactersIgnoringModifiers: String?; isRepeat: Bool }

/// What the session must send, in order.
public enum RemoteInput: Equatable {
    case key(WindowsKey, down: Bool)
    case unicode(UInt16, down: Bool)               // UTF-16 code unit (TS_UNICODE_KEYBOARD_EVENT)
}

/// What the app must do locally instead of forwarding (⌘Q, ⌘H, ⌘M, ⌘⇧W, ⌘K, ⌘1–9, ⌃Tab).
public enum LocalAction: Equatable { case quit, hide, minimize, closeTab, quickSwitch,
    selectTab(Int), nextTab, previousTab, toggleFullScreen }

public enum KeyDecision: Equatable { case forward([RemoteInput]), local(LocalAction), ignore }

public final class KeyTranslator {
    public init(mode: KeyboardInputMode)
    /// Physical key path: modifiers, shortcuts, and non-printable keys.
    public func translate(_ event: MacKeyEvent) -> KeyDecision
    /// Text path, from NSTextInputClient.insertText (committed text, e.g. a composed Vietnamese word).
    public func commitText(_ text: String, replacing previousMarkedText: String) -> [RemoteInput]
    /// Marked-text path, from NSTextInputClient.setMarkedText (in-progress composition).
    public func updateMarkedText(_ text: String, previous: String) -> [RemoteInput]
    /// Releases every key the translator believes is held (focus loss, tab switch).
    public func releaseAll() -> [RemoteInput]
}
```

The hybrid rule in `auto` mode is decided per event:
- Any event carrying ⌘, ⌃ or ⌥ goes on the scancode path, after ⌘→Ctrl remapping.
- Non-printable keys (arrows, F-keys, Return, Tab, Esc, Backspace, Delete, Home/End, PageUp/Down) also go as scancodes.
- Printable text goes through the IME, and the committed or marked text is sent as Unicode. Characters that map 1:1 to a US-layout key may go as scancodes.
- Marked-text updates are synced by sending Backspace × (common-prefix diff) and then the new suffix as Unicode. This makes macOS Telex corrections ("tieengs" → "tiếng") land correctly.

Key map: ⌘(left)→Ctrl, ⌘(right)→Win, ⌥→Alt, ⌃→Ctrl, ⌘⇧Z→Ctrl+Y. Local-only shortcuts are ⌘Q, ⌘H, ⌘M, ⌘⇧W, ⌘K, ⌘1–9, ⌃Tab/⌃⇧Tab and ⌃⌘F. Every other ⌘+key goes to the remote as Ctrl+key.

### ConnectionKit

```swift
public enum ConnectionKind: String, Codable { case rdp, screenSharing }

/// Every field is optional: nil means "inherit from the parent folder".
public struct ConnectionSettings: Codable, Equatable {
    var username: String?; var domain: String?; var port: Int?
    var inputMode: KeyboardInputModeSetting?   // mirrors InputEngine.KeyboardInputMode (string-coded)
    var clipboard: Bool?; var audio: Bool?; var dynamicResolution: Bool?; var udp: Bool?
}

public struct Folder: Codable, Identifiable { id: UUID; name: String; settings: ConnectionSettings; isExpanded: Bool }
public struct Connection: Codable, Identifiable { id: UUID; name: String; kind: ConnectionKind; host: String;
    settings: ConnectionSettings; environmentTag: String? }   // "PROD"/"TEST" etc. shown on tabs

public indirect enum TreeNode: Codable, Identifiable { case folder(Folder, children: [TreeNode]); case connection(Connection) }

/// Effective settings after walking the ancestors, with defaults applied
/// (port 3389, inputMode auto, clipboard on, audio on, dynamicResolution on, udp off).
public struct ResolvedConnection { connection: Connection; username: String; domain: String?; port: Int;
    inputMode: String; clipboard: Bool; audio: Bool; dynamicResolution: Bool; udp: Bool;
    inheritedFields: Set<String> }   // which fields came from a folder (for the "Inherited" UI)

public final class ConnectionStore {           // observable via NotificationCenter or Combine
    public init(fileURL: URL, credentials: CredentialStore)
    public private(set) var root: [TreeNode]
    public func resolve(_ id: UUID) -> ResolvedConnection?
    public func add / update / move / delete ...
    public func save() throws
}

public protocol CredentialStore { func password(for id: UUID) throws -> String?
    func setPassword(_ p: String?, for id: UUID) throws }
public final class KeychainCredentialStore: CredentialStore   // service "com.remotemac.connection", account = UUID

public enum MRemoteNGImporter { static func load(_ data: Data, masterPassword: String?) throws -> ImportResult }
public enum RDPFileImporter   { static func load(_ data: Data, name: String) throws -> ImportResult }
public struct ImportResult { nodes: [TreeNode]; passwords: [UUID: String]; warnings: [String];
    usedDefaultMasterPassword: Bool }
public enum RemoteMacExporter {
    static func export(_ nodes: [TreeNode], passwords: [UUID: String]?, passphrase: String?) throws -> Data
    static func load(_ data: Data, passphrase: String?) throws -> ImportResult
}

public enum ScreenSharingURL { static func make(host: String, username: String?) -> URL }  // vnc://user@host, never a password
```

The export file format (`.remotemac`) is JSON with `{format: "remotemac-export", version: 1, kdf: {name: "PBKDF2-SHA256", iterations, salt}, cipher: "AES-256-GCM", payload}`. The payload is plaintext JSON when there is no passphrase and no passwords. Passwords are only written when a passphrase is set. In that case the whole tree is encrypted, with a random 16-byte salt, 600k iterations, and a random 12-byte nonce.

mRemoteNG import works from the documented format only. Modern files use AES-256-GCM with a PBKDF2-HMAC-SHA1 key: salt 16, nonce 16, tag 16, the salt as associated data, and the iteration count from `KdfIterations`. Legacy files (no `BlockCipherMode`) use AES-128-CBC with an MD5(master) key. The default master password is `mR3m`. `FullFileEncryption` is supported, and inheritance attributes (`Inherit*`) map to nil settings. VNC nodes become `screenSharing`; SSH/Telnet/HTTP nodes are skipped with a warning.

### RDPSession

```swift
public enum SessionState: Equatable { case idle, connecting, connected, reconnecting(attempt: Int),
    disconnected(reason: String?), failed(String) }

public struct SessionConfiguration {
    host: String; port: Int; username: String; domain: String?; password: String
    width: Int; height: Int; scaleFactor: Double     // pixel size of the view, and backingScaleFactor
    clipboard: Bool; audio: Bool; dynamicResolution: Bool; udp: Bool
    inputMode: KeyboardInputMode
}

public protocol RDPSessionDelegate: AnyObject {        // called on the main queue
    func session(_ s: RDPSessionController, didChangeState state: SessionState)
    func session(_ s: RDPSessionController, didUpdateFrame frame: IOSurfaceRef, dirty: CGRect)
    func session(_ s: RDPSessionController, didUpdateCursor image: CGImage?, hotspot: CGPoint)
    func session(_ s: RDPSessionController, didUpdateStats stats: SessionStats)  // rtt ms, fps, codec, size
}

public final class RDPSessionController {
    public init(configuration: SessionConfiguration)
    public weak var delegate: RDPSessionDelegate?
    public var state: SessionState { get }
    public func connect()
    public func disconnect()
    public func send(_ inputs: [RemoteInput])                  // from InputEngine
    public func sendMouse(_ event: MouseEvent)                 // move, buttons, wheel (vertical, horizontal)
    public func resize(width: Int, height: Int, scaleFactor: Double)   // Display Control channel
    public func setVisible(_ visible: Bool)                    // Suppress Output PDU + audio mute when hidden
    public func setClipboardActive(_ active: Bool)             // only the focused session syncs the clipboard
}
```

The threading model gives each session its own FreeRDP thread running the event loop. Graphics are composited by the GDI/GFX pipeline into an IOSurface-backed buffer, and the view displays that buffer with Metal (`CAMetalLayer`). H.264/AVC444 decoding uses VideoToolbox through FreeRDP's `WITH_APPLE_VIDEOTOOLBOX`. Reconnect uses exponential backoff (1, 2, 4 … 30 s), capped at 10 attempts.

Clipboard sync goes through the cliprdr channel:

- Text uses CF_UNICODETEXT.
- Images move as DIB/DIBV5 ↔ PNG/TIFF through NSPasteboard. Mac→Windows also offers the registered "PNG" format with the pasteboard PNG as it is, so a screenshot stays tens of kilobytes for applications that read PNG (browsers, Office) instead of a multi-megabyte bitmap. Malformed DIB headers are rejected rather than trusted.
- Files go both ways through FreeRDP's Apple pasteboard file path (`CliprdrFileContext`). Windows→Mac files download lazily when Finder reads the placeholder.

Only the session whose `setClipboardActive(true)` was called announces or receives formats. Activating a tab announces the pasteboard's types without reading any data. The data is read only when the remote actually pastes, and it is never fetched from another session's server on the main thread.

Clipboard diagnostics go to the unified log (subsystem `com.remotemac.app`, category `clipboard`): the format IDs announced, each format the server requests, and the size and time of each answer, never the contents. Watch them with `log stream --predicate 'subsystem == "com.remotemac.app" AND category == "clipboard"'`.

FreeRDP keeps the Windows→Mac file offer process-wide. When a session ends, any file paste still pending from another session is cancelled; a reconnect does not cancel it.

When a hidden session reconnects, its visibility and Suppress Output state are re-applied. Quitting the app disconnects every session (never logging off) and waits up to 3 s.

The `RDPSessionController` also exposes `syncLockKeys(capsLock:numLock:)`, a `viewOnly` mode that drops all input and loads no clipboard or audio, and trust-on-first-use certificates stored in `~/Library/Application Support/RemoteMac/known_hosts.json`.

## Build

```bash
scripts/build-freerdp.sh          # once: OpenSSL 3.5 (macOS 14 target) into third_party/openssl, then static FreeRDP into third_party/freerdp
swift build                       # libraries + app executable
swift test                        # unit tests; the live integration test skips unless REMOTEMAC_LIVE_TESTS=1 is set
scripts/build-app.sh              # bundles out/RemoteMac.app, signed (see below)
```

`build-app.sh` signs with the first `Apple Development` identity in the login keychain, or with `CODESIGN_IDENTITY` when set, and ad-hoc when there is none. macOS binds each saved password's Keychain item to the signing team, so a build with a team ID reads them without asking, across rebuilds and updates. A Keychain item made by a build without a team ID (ad-hoc or self-signed) is bound to that build's hash, so macOS asks for it again after every rebuild. Such items must be deleted and saved again from a team-signed build. A free Apple ID added in Xcode → Settings → Accounts provides a Personal Team and its Apple Development certificate.

The app binary targets macOS 14.0 (`minos 14.0`) and links only system libraries. OpenSSL and FreeRDP are compiled in statically. When building in a git worktree, set `FREERDP_PREFIX` and `OPENSSL_ROOT` to the main checkout's `third_party/freerdp` and `third_party/openssl`.

## End-to-end harness

`RemoteMacE2E` (`scripts/e2e-*.sh`) measures:

- latency against Windows App
- Vietnamese Telex typing
- clipboard and file round trips
- hidden-tab traffic
- the 10-session load

Every subcommand that connects asks the operator to type `idle` first, and there is no bypass. Typing only goes into windows the harness opened and verified. Production hosts are view-only. Run instructions are in [`e2e-testing.md`](e2e-testing.md); reports are written to `plans/reports/e2e/`, which git ignores. `RemoteMacE2E selftest` runs the harness's own unit checks.

The live integration test (`LiveSessionIntegrationTests`) connects only when the environment sets `REMOTEMAC_LIVE_TESTS=1` and the test host file exists; a plain `swift test` skips it and connects nothing. It sends no keyboard, mouse or lock-key input to the host and checks input only through a view-only session, which drops every event locally. Integration tests read the test host from `~/.config/remotemac/test-host.json` (host, port, username, keychainService, loadTestSource, loadTestCount) and the password from the Keychain service `remotemac-test-vps`. They never print the password.
