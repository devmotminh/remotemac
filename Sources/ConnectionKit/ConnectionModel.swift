import Foundation

public enum ConnectionKind: String, Codable, Equatable, Sendable {
    case rdp
    case screenSharing
}

/// Keyboard input mode, string-coded so ConnectionKit does not depend on InputEngine.
public enum KeyboardInputModeSetting: String, Codable, CaseIterable, Equatable, Sendable {
    case auto
    case scancode
    case unicode
}

/// Every field is optional: nil means "inherit from the parent folder".
public struct ConnectionSettings: Codable, Equatable, Sendable {
    public var username: String?
    public var domain: String?
    public var port: Int?
    public var inputMode: KeyboardInputModeSetting?
    public var clipboard: Bool?
    public var audio: Bool?
    public var dynamicResolution: Bool?
    public var udp: Bool?

    public init(
        username: String? = nil, domain: String? = nil, port: Int? = nil,
        inputMode: KeyboardInputModeSetting? = nil, clipboard: Bool? = nil, audio: Bool? = nil,
        dynamicResolution: Bool? = nil, udp: Bool? = nil
    ) {
        self.username = username
        self.domain = domain
        self.port = port
        self.inputMode = inputMode
        self.clipboard = clipboard
        self.audio = audio
        self.dynamicResolution = dynamicResolution
        self.udp = udp
    }
}

public struct Folder: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var settings: ConnectionSettings
    public var isExpanded: Bool

    public init(id: UUID = UUID(), name: String, settings: ConnectionSettings = ConnectionSettings(), isExpanded: Bool = true) {
        self.id = id
        self.name = name
        self.settings = settings
        self.isExpanded = isExpanded
    }
}

public struct Connection: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: ConnectionKind
    public var host: String
    public var settings: ConnectionSettings
    /// Short label such as "PROD" or "TEST", shown on session tabs.
    public var environmentTag: String?
    /// Free-form description (mRemoteNG `Descr`).
    public var notes: String?

    public init(
        id: UUID = UUID(), name: String, kind: ConnectionKind = .rdp, host: String,
        settings: ConnectionSettings = ConnectionSettings(), environmentTag: String? = nil, notes: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.host = host
        self.settings = settings
        self.environmentTag = environmentTag
        self.notes = notes
    }
}

public indirect enum TreeNode: Identifiable, Equatable, Sendable {
    case folder(Folder, children: [TreeNode])
    case connection(Connection)

    public var id: UUID {
        switch self {
        case .folder(let folder, _): return folder.id
        case .connection(let connection): return connection.id
        }
    }

    public var name: String {
        switch self {
        case .folder(let folder, _): return folder.name
        case .connection(let connection): return connection.name
        }
    }
}

extension TreeNode: Codable {
    private enum CodingKeys: String, CodingKey { case type, folder, connection, children }
    private enum NodeType: String, Codable { case folder, connection }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(NodeType.self, forKey: .type) {
        case .folder:
            self = .folder(try c.decode(Folder.self, forKey: .folder),
                           children: try c.decodeIfPresent([TreeNode].self, forKey: .children) ?? [])
        case .connection:
            self = .connection(try c.decode(Connection.self, forKey: .connection))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .folder(let folder, let children):
            try c.encode(NodeType.folder, forKey: .type)
            try c.encode(folder, forKey: .folder)
            try c.encode(children, forKey: .children)
        case .connection(let connection):
            try c.encode(NodeType.connection, forKey: .type)
            try c.encode(connection, forKey: .connection)
        }
    }
}

/// Effective settings after walking the ancestors, with defaults applied.
public struct ResolvedConnection: Equatable, Sendable {
    public static let defaultPort = 3389

    public let connection: Connection
    public let username: String
    public let domain: String?
    public let port: Int
    public let inputMode: String
    public let clipboard: Bool
    public let audio: Bool
    public let dynamicResolution: Bool
    public let udp: Bool
    /// Names of the fields whose value came from an ancestor folder (not the connection, not the defaults).
    public let inheritedFields: Set<String>

    /// `folders` is ordered from the outermost ancestor to the closest parent; the closest folder wins.
    public init(connection: Connection, folders: [Folder]) {
        var inherited = Set<String>()

        func pick<T>(_ name: String, _ keyPath: KeyPath<ConnectionSettings, T?>) -> T? {
            if let own = connection.settings[keyPath: keyPath] { return own }
            for folder in folders.reversed() {
                if let value = folder.settings[keyPath: keyPath] {
                    inherited.insert(name)
                    return value
                }
            }
            return nil
        }

        self.connection = connection
        self.username = pick("username", \.username) ?? ""
        self.domain = pick("domain", \.domain)
        self.port = pick("port", \.port) ?? Self.defaultPort
        self.inputMode = (pick("inputMode", \.inputMode) ?? .auto).rawValue
        self.clipboard = pick("clipboard", \.clipboard) ?? true
        self.audio = pick("audio", \.audio) ?? true
        self.dynamicResolution = pick("dynamicResolution", \.dynamicResolution) ?? true
        self.udp = pick("udp", \.udp) ?? false
        self.inheritedFields = inherited
    }
}

/// Result of importing a file: nodes to add, passwords keyed by connection id, and non-fatal warnings.
public struct ImportResult: Equatable, Sendable {
    public var nodes: [TreeNode]
    public var passwords: [UUID: String]
    public var warnings: [String]
    public var usedDefaultMasterPassword: Bool

    public init(nodes: [TreeNode], passwords: [UUID: String] = [:], warnings: [String] = [],
                usedDefaultMasterPassword: Bool = false) {
        self.nodes = nodes
        self.passwords = passwords
        self.warnings = warnings
        self.usedDefaultMasterPassword = usedDefaultMasterPassword
    }
}
