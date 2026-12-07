import Foundation

public enum ConnectionStoreError: Error, LocalizedError, Equatable {
    case nodeNotFound(UUID)
    case folderNotFound(UUID)
    case duplicateID(UUID)
    case cannotMoveIntoDescendant

    public var errorDescription: String? {
        switch self {
        case .nodeNotFound(let id): return "No connection or folder with id \(id)."
        case .folderNotFound(let id): return "No folder with id \(id)."
        case .duplicateID(let id): return "An item with id \(id) already exists."
        case .cannotMoveIntoDescendant: return "A folder cannot be moved into itself or one of its subfolders."
        }
    }
}

/// A connection together with the names of its enclosing folders, outermost first.
public struct ConnectionEntry: Equatable, Sendable {
    public let connection: Connection
    public let folderPath: [String]
    public var pathString: String { folderPath.joined(separator: " / ") }
}

/// Holds the connection tree and persists it as JSON. Not thread-safe: use it from one queue (normally main).
public final class ConnectionStore {
    public static let didChange = Notification.Name("ConnectionStore.didChange")

    public let fileURL: URL
    public let credentials: CredentialStore
    public private(set) var root: [TreeNode] = []

    private struct FileModel: Codable {
        var version: Int
        var root: [TreeNode]
    }
    private static let fileVersion = 1

    public init(fileURL: URL, credentials: CredentialStore) {
        self.fileURL = fileURL
        self.credentials = credentials
    }

    // MARK: Persistence

    /// Loads the tree from disk. A missing file yields an empty tree.
    public func load() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            root = []
            notify()
            return
        }
        let data = try Data(contentsOf: fileURL)
        root = try JSONDecoder().decode(FileModel.self, from: data).root
        notify()
    }

    public func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(FileModel(version: Self.fileVersion, root: root))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }

    // MARK: Lookup

    public func node(_ id: UUID) -> TreeNode? {
        Self.find(id, in: root)
    }

    public func connection(_ id: UUID) -> Connection? {
        if case .connection(let c)? = node(id) { return c }
        return nil
    }

    public func folder(_ id: UUID) -> Folder? {
        if case .folder(let f, _)? = node(id) { return f }
        return nil
    }

    public func resolve(_ id: UUID) -> ResolvedConnection? {
        guard let (connection, folders) = Self.findConnection(id, in: root, ancestors: []) else { return nil }
        return ResolvedConnection(connection: connection, folders: folders)
    }

    public var allConnections: [ConnectionEntry] {
        var result: [ConnectionEntry] = []
        func walk(_ nodes: [TreeNode], path: [String]) {
            for node in nodes {
                switch node {
                case .connection(let c): result.append(ConnectionEntry(connection: c, folderPath: path))
                case .folder(let f, let children): walk(children, path: path + [f.name])
                }
            }
        }
        walk(root, path: [])
        return result
    }

    /// Whitespace-separated terms; every term must appear in the name, host or folder path.
    /// Case- and diacritic-insensitive (including the Vietnamese "đ").
    public func search(_ query: String) -> [ConnectionEntry] {
        let terms = Self.fold(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !terms.isEmpty else { return allConnections }
        return allConnections.filter { entry in
            let haystack = Self.fold([entry.connection.name, entry.connection.host, entry.pathString].joined(separator: "\n"))
            return terms.allSatisfy { haystack.contains($0) }
        }
    }

    // MARK: Mutation

    /// Adds `node` (and its subtree) to `parent` (nil = top level) at `index` (nil = end).
    public func add(_ node: TreeNode, to parent: UUID? = nil, at index: Int? = nil) throws {
        var ids = Set<UUID>()
        Self.collectIDs(node, into: &ids)
        for id in ids where Self.find(id, in: root) != nil { throw ConnectionStoreError.duplicateID(id) }
        try insert(node, into: parent, at: index)
        notify()
    }

    public func update(_ connection: Connection) throws {
        guard replace(connection.id, in: &root, transform: { node in
            if case .connection = node { return .connection(connection) }
            return nil
        }) else { throw ConnectionStoreError.nodeNotFound(connection.id) }
        notify()
    }

    /// Updates a folder's own fields; its children are kept.
    public func update(_ folder: Folder) throws {
        guard replace(folder.id, in: &root, transform: { node in
            if case .folder(_, let children) = node { return .folder(folder, children: children) }
            return nil
        }) else { throw ConnectionStoreError.nodeNotFound(folder.id) }
        notify()
    }

    /// Moves a node into `parent` (nil = top level). `index` is the position among the destination's
    /// children after the node has been removed from its old place; nil appends.
    public func move(_ id: UUID, to parent: UUID?, at index: Int? = nil) throws {
        guard let node = node(id) else { throw ConnectionStoreError.nodeNotFound(id) }
        if let parent {
            guard folder(parent) != nil else { throw ConnectionStoreError.folderNotFound(parent) }
            var subtree = Set<UUID>()
            Self.collectIDs(node, into: &subtree)
            if subtree.contains(parent) { throw ConnectionStoreError.cannotMoveIntoDescendant }
        }
        let snapshot = root
        _ = Self.remove(id, from: &root)
        do { try insert(node, into: parent, at: index) } catch { root = snapshot; throw error }
        notify()
    }

    /// Deletes a node and its subtree, plus the stored passwords of every deleted connection.
    /// The tree is changed even if a password removal fails; the first such error is rethrown afterwards.
    public func delete(_ id: UUID) throws {
        guard let removed = Self.remove(id, from: &root) else { throw ConnectionStoreError.nodeNotFound(id) }
        var ids = Set<UUID>()
        Self.collectConnectionIDs(removed, into: &ids)
        notify()
        var firstError: Error?
        for connectionID in ids {
            do { try credentials.setPassword(nil, for: connectionID) } catch { firstError = firstError ?? error }
        }
        if let firstError { throw firstError }
    }

    // MARK: Internals

    private func notify() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private func insert(_ node: TreeNode, into parent: UUID?, at index: Int?) throws {
        func clamp(_ count: Int) -> Int { min(max(index ?? count, 0), count) }
        guard let parent else {
            root.insert(node, at: clamp(root.count))
            return
        }
        guard replace(parent, in: &root, transform: { target in
            if case .folder(let f, var children) = target {
                children.insert(node, at: clamp(children.count))
                return .folder(f, children: children)
            }
            return nil
        }) else { throw ConnectionStoreError.folderNotFound(parent) }
    }

    /// Replaces the node with `id` by `transform(node)`; returns false when not found or transform returned nil.
    private func replace(_ id: UUID, in nodes: inout [TreeNode], transform: (TreeNode) -> TreeNode?) -> Bool {
        for i in nodes.indices {
            if nodes[i].id == id {
                guard let new = transform(nodes[i]) else { return false }
                nodes[i] = new
                return true
            }
            if case .folder(let f, var children) = nodes[i] {
                if replace(id, in: &children, transform: transform) {
                    nodes[i] = .folder(f, children: children)
                    return true
                }
            }
        }
        return false
    }

    private static func remove(_ id: UUID, from nodes: inout [TreeNode]) -> TreeNode? {
        for i in nodes.indices {
            if nodes[i].id == id { return nodes.remove(at: i) }
            if case .folder(let f, var children) = nodes[i], let removed = remove(id, from: &children) {
                nodes[i] = .folder(f, children: children)
                return removed
            }
        }
        return nil
    }

    private static func find(_ id: UUID, in nodes: [TreeNode]) -> TreeNode? {
        for node in nodes {
            if node.id == id { return node }
            if case .folder(_, let children) = node, let found = find(id, in: children) { return found }
        }
        return nil
    }

    private static func findConnection(_ id: UUID, in nodes: [TreeNode], ancestors: [Folder]) -> (Connection, [Folder])? {
        for node in nodes {
            switch node {
            case .connection(let c) where c.id == id: return (c, ancestors)
            case .folder(let f, let children):
                if let found = findConnection(id, in: children, ancestors: ancestors + [f]) { return found }
            default: break
            }
        }
        return nil
    }

    static func collectIDs(_ node: TreeNode, into ids: inout Set<UUID>) {
        ids.insert(node.id)
        if case .folder(_, let children) = node { children.forEach { collectIDs($0, into: &ids) } }
    }

    private static func collectConnectionIDs(_ node: TreeNode, into ids: inout Set<UUID>) {
        switch node {
        case .connection(let c): ids.insert(c.id)
        case .folder(_, let children): children.forEach { collectConnectionIDs($0, into: &ids) }
        }
    }

    private static func fold(_ text: String) -> String {
        text.replacingOccurrences(of: "đ", with: "d").replacingOccurrences(of: "Đ", with: "d")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
