import ConnectionKit
import Foundation
import InputEngine

/// A setting that either inherits from the folder chain or holds its own value.
struct Inheritable<Value: Equatable>: Equatable {
    var isCustom: Bool
    var value: Value
}

/// Where an inherited value comes from, for the "from Prod" hint.
struct InheritedValue<Value> {
    var value: Value
    /// Folder name, or nil when the app default applies.
    var source: String?
}

/// Backing model of the connection / folder editor sheet.
@MainActor
final class ConnectionEditorModel: ObservableObject {
    enum Mode: Equatable {
        case newConnection(parent: UUID?)
        case editConnection(UUID)
        case newFolder(parent: UUID?)
        case editFolder(UUID)
    }

    let mode: Mode
    private let store: ConnectionStore
    private let original: TreeNode?

    @Published var kind: ConnectionKind = .rdp
    @Published var name = ""
    @Published var host = ""
    @Published var parentID: UUID?
    @Published var port = Inheritable(isCustom: false, value: "")
    @Published var username = Inheritable(isCustom: false, value: "")
    @Published var domain = Inheritable(isCustom: false, value: "")
    @Published var inputMode = Inheritable(isCustom: false, value: KeyboardInputModeSetting.auto)
    @Published var clipboard = Inheritable(isCustom: false, value: true)
    @Published var audio = Inheritable(isCustom: false, value: true)
    @Published var dynamicResolution = Inheritable(isCustom: false, value: true)
    @Published var udp = Inheritable(isCustom: false, value: false)
    @Published var environmentTag = ""
    @Published var notes = ""
    @Published var password = ""
    @Published private(set) var passwordEdited = false
    @Published var removeStoredPassword = false
    private(set) var hasStoredPassword = false

    /// Folders the item can live in (excluding a folder's own subtree when editing a folder).
    let folderChoices: [(id: UUID, path: String)]

    var isFolder: Bool {
        switch mode {
        case .newFolder, .editFolder: return true
        default: return false
        }
    }

    var isNew: Bool {
        switch mode {
        case .newConnection, .newFolder: return true
        default: return false
        }
    }

    var title: String {
        switch mode {
        case .newConnection: return "New Connection"
        case .editConnection: return "Edit Connection"
        case .newFolder: return "New Folder"
        case .editFolder: return "Folder Defaults"
        }
    }

    init(mode: Mode, store: ConnectionStore) {
        self.mode = mode
        self.store = store
        var excluded: UUID?
        var stored = false
        switch mode {
        case .newConnection(let parent), .newFolder(let parent):
            original = nil
            parentID = parent
        case .editConnection(let id), .editFolder(let id):
            original = store.node(id)
            parentID = TreeQueries.location(of: id, in: store.root)?.parent
            if case .editFolder = mode { excluded = id }
        }
        let root = store.root
        folderChoices = TreeQueries.folderPaths(in: root)
            .filter { entry in excluded.map { !TreeQueries.isSelfOrDescendant(entry.folder.id, of: $0, in: root) } ?? true }
            .map { ($0.folder.id, TreeQueries.displayPath($0.path)) }

        switch original {
        case .connection(let c)?:
            kind = c.kind
            name = c.name
            host = c.host
            environmentTag = c.environmentTag ?? ""
            notes = c.notes ?? ""
            load(c.settings)
            stored = (try? store.credentials.password(for: c.id)) != nil
        case .folder(let f, _)?:
            name = f.name
            load(f.settings)
        case nil:
            break
        }
        hasStoredPassword = stored
        seedInheritedValues()
    }

    func passwordDidChange() { passwordEdited = true }

    // MARK: Inheritance

    /// The folder chain values would be inherited from, outermost first.
    private var chain: [Folder] { TreeQueries.folderChain(to: parentID, in: store.root) }

    private var inheritedResolution: ResolvedConnection {
        ResolvedConnection(connection: Connection(name: "", host: ""), folders: chain)
    }

    private func source<T>(_ keyPath: KeyPath<ConnectionSettings, T?>) -> String? {
        chain.last { $0.settings[keyPath: keyPath] != nil }?.name
    }

    var inheritedPort: InheritedValue<String> { .init(value: "\(inheritedResolution.port)", source: source(\.port)) }
    var inheritedUsername: InheritedValue<String> { .init(value: inheritedResolution.username, source: source(\.username)) }
    var inheritedDomain: InheritedValue<String> { .init(value: inheritedResolution.domain ?? "", source: source(\.domain)) }
    var inheritedClipboard: InheritedValue<Bool> { .init(value: inheritedResolution.clipboard, source: source(\.clipboard)) }
    var inheritedAudio: InheritedValue<Bool> { .init(value: inheritedResolution.audio, source: source(\.audio)) }
    var inheritedDynamicResolution: InheritedValue<Bool> {
        .init(value: inheritedResolution.dynamicResolution, source: source(\.dynamicResolution))
    }
    var inheritedUDP: InheritedValue<Bool> { .init(value: inheritedResolution.udp, source: source(\.udp)) }

    var inheritedInputMode: InheritedValue<KeyboardInputModeSetting> {
        if let src = source(\.inputMode), let mode = KeyboardInputModeSetting(rawValue: inheritedResolution.inputMode) {
            return .init(value: mode, source: src)
        }
        let appDefault = KeyboardInputModeSetting(rawValue: Preferences.defaultKeyboardMode.rawValue) ?? .auto
        return .init(value: appDefault, source: nil)
    }

    /// "this connection → Prod ▸ Web → Prod → app defaults"
    var resolutionOrder: String {
        let own = isFolder ? "this folder" : "this connection"
        let folders = chain.reversed().enumerated().map { index, _ in
            TreeQueries.displayPath(chain.prefix(chain.count - index).map(\.name))
        }
        return ([own] + folders + ["app defaults"]).joined(separator: " → ")
    }

    /// Fields set to Inherited show the inherited value, so switching to Custom starts from it.
    func seedInheritedValues() {
        if !port.isCustom { port.value = inheritedPort.value }
        if !username.isCustom { username.value = inheritedUsername.value }
        if !domain.isCustom { domain.value = inheritedDomain.value }
        if !inputMode.isCustom { inputMode.value = inheritedInputMode.value }
        if !clipboard.isCustom { clipboard.value = inheritedClipboard.value }
        if !audio.isCustom { audio.value = inheritedAudio.value }
        if !dynamicResolution.isCustom { dynamicResolution.value = inheritedDynamicResolution.value }
        if !udp.isCustom { udp.value = inheritedUDP.value }
    }

    private func load(_ s: ConnectionSettings) {
        if let v = s.port { port = Inheritable(isCustom: true, value: "\(v)") }
        if let v = s.username { username = Inheritable(isCustom: true, value: v) }
        if let v = s.domain { domain = Inheritable(isCustom: true, value: v) }
        if let v = s.inputMode { inputMode = Inheritable(isCustom: true, value: v) }
        if let v = s.clipboard { clipboard = Inheritable(isCustom: true, value: v) }
        if let v = s.audio { audio = Inheritable(isCustom: true, value: v) }
        if let v = s.dynamicResolution { dynamicResolution = Inheritable(isCustom: true, value: v) }
        if let v = s.udp { udp = Inheritable(isCustom: true, value: v) }
    }

    // MARK: Validation and saving

    var validationError: String? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty { return "Enter a name." }
        guard !isFolder else { return portError }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHost.isEmpty { return "Enter a host name or IP address." }
        if trimmedHost.contains(where: { $0.isWhitespace }) { return "The host cannot contain spaces." }
        if trimmedHost.contains("://") { return "Enter only the host, without a scheme such as rdp:// or vnc://." }
        // FreeRDP takes the host name as is, so "host:3390" would fail to resolve. One colon means a port;
        // an IPv6 address has at least two.
        if kind == .rdp, trimmedHost.filter({ $0 == ":" }).count == 1 {
            return "Enter the port in the Port field, not after the host."
        }
        return kind == .rdp ? portError : nil
    }

    private var portError: String? {
        guard port.isCustom else { return nil }
        guard let value = Int(port.value.trimmingCharacters(in: .whitespaces)), (1...65535).contains(value) else {
            return "The port must be a number from 1 to 65535."
        }
        return nil
    }

    private func settings() -> ConnectionSettings {
        func text(_ field: Inheritable<String>) -> String? {
            guard field.isCustom else { return nil }
            let trimmed = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return ConnectionSettings(
            username: text(username), domain: text(domain),
            port: port.isCustom ? Int(port.value.trimmingCharacters(in: .whitespaces)) : nil,
            inputMode: inputMode.isCustom ? inputMode.value : nil,
            clipboard: clipboard.isCustom ? clipboard.value : nil,
            audio: audio.isCustom ? audio.value : nil,
            dynamicResolution: dynamicResolution.isCustom ? dynamicResolution.value : nil,
            udp: udp.isCustom ? udp.value : nil)
    }

    /// Writes the change to the store and the Keychain. Returns the saved node's id.
    @discardableResult
    func save() throws -> UUID {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let tag = environmentTag.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let id: UUID
        switch mode {
        case .newConnection(_), .editConnection(_):
            var connection: Connection
            if case .connection(let existing)? = original { connection = existing } else {
                connection = Connection(name: trimmedName, host: "")
            }
            connection.name = trimmedName
            connection.kind = kind
            connection.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
            connection.settings = settings()
            connection.environmentTag = tag.isEmpty ? nil : tag.uppercased()
            connection.notes = note.isEmpty ? nil : note
            id = connection.id
            if original == nil {
                try store.add(.connection(connection), to: parentID)
            } else {
                try store.update(connection)
                try moveIfNeeded(id)
            }
            if kind == .rdp && passwordEdited && !password.isEmpty {
                try store.credentials.setPassword(password, for: id)
            } else if removeStoredPassword || kind == .screenSharing {
                try store.credentials.setPassword(nil, for: id)
            }
        case .newFolder(_), .editFolder(_):
            var folder: Folder
            if case .folder(let existing, _)? = original { folder = existing } else { folder = Folder(name: trimmedName) }
            folder.name = trimmedName
            folder.settings = settings()
            id = folder.id
            if original == nil {
                try store.add(.folder(folder, children: []), to: parentID)
            } else {
                try store.update(folder)
                try moveIfNeeded(id)
            }
        }
        try store.save()
        return id
    }

    private func moveIfNeeded(_ id: UUID) throws {
        let current = TreeQueries.location(of: id, in: store.root)?.parent
        if current != parentID { try store.move(id, to: parentID) }
    }
}
