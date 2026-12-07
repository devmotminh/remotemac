import ConnectionKit
import Foundation

/// Read-only helpers over a connection tree that the app needs beyond `ConnectionStore`'s API.
enum TreeQueries {
    /// Where a node sits: its parent folder (nil = top level) and its index among the siblings.
    struct Location: Equatable {
        var parent: UUID?
        var index: Int
    }

    static func location(of id: UUID, in nodes: [TreeNode], parent: UUID? = nil) -> Location? {
        for (index, node) in nodes.enumerated() {
            if node.id == id { return Location(parent: parent, index: index) }
            if case .folder(let folder, let children) = node,
               let found = location(of: id, in: children, parent: folder.id) {
                return found
            }
        }
        return nil
    }

    /// The folders enclosing `id`, outermost first; nil when `id` is not in the tree.
    static func ancestors(of id: UUID, in nodes: [TreeNode]) -> [Folder]? {
        for node in nodes {
            if node.id == id { return [] }
            if case .folder(let folder, let children) = node, let found = ancestors(of: id, in: children) {
                return [folder] + found
            }
        }
        return nil
    }

    /// The folder chain from the top level down to and including `folderID` (empty for nil = top level).
    static func folderChain(to folderID: UUID?, in nodes: [TreeNode]) -> [Folder] {
        guard let folderID, let above = ancestors(of: folderID, in: nodes) else { return [] }
        guard let node = find(folderID, in: nodes), case .folder(let folder, _) = node else { return above }
        return above + [folder]
    }

    static func find(_ id: UUID, in nodes: [TreeNode]) -> TreeNode? {
        for node in nodes {
            if node.id == id { return node }
            if case .folder(_, let children) = node, let found = find(id, in: children) { return found }
        }
        return nil
    }

    /// Every folder with its display path ("Prod ▸ Web"), in tree order.
    static func folderPaths(in nodes: [TreeNode], prefix: [String] = []) -> [(folder: Folder, path: [String])] {
        var result: [(Folder, [String])] = []
        for node in nodes {
            if case .folder(let folder, let children) = node {
                let path = prefix + [folder.name]
                result.append((folder, path))
                result += folderPaths(in: children, prefix: path)
            }
        }
        return result
    }

    static func connectionCount(in node: TreeNode) -> Int {
        switch node {
        case .connection: return 1
        case .folder(_, let children): return children.reduce(0) { $0 + connectionCount(in: $1) }
        }
    }

    static func connectionIDs(in node: TreeNode) -> Set<UUID> {
        switch node {
        case .connection(let c): return [c.id]
        case .folder(_, let children): return children.reduce(into: Set<UUID>()) { $0.formUnion(connectionIDs(in: $1)) }
        }
    }

    static func connections(in nodes: [TreeNode]) -> [Connection] {
        nodes.flatMap { node -> [Connection] in
            switch node {
            case .connection(let c): return [c]
            case .folder(_, let children): return connections(in: children)
            }
        }
    }

    /// True when `candidate` is `id` itself or lies inside the subtree of `id`.
    static func isSelfOrDescendant(_ candidate: UUID, of id: UUID, in nodes: [TreeNode]) -> Bool {
        guard let node = find(id, in: nodes) else { return false }
        return find(candidate, in: [node]) != nil
    }

    /// A copy of `node` with fresh ids everywhere; `mapping` receives old id → new id.
    static func reassigningIDs(_ node: TreeNode, mapping: inout [UUID: UUID]) -> TreeNode {
        switch node {
        case .connection(var c):
            let new = UUID()
            mapping[c.id] = new
            c.id = new
            return .connection(c)
        case .folder(var f, let children):
            let new = UUID()
            mapping[f.id] = new
            f.id = new
            return .folder(f, children: children.map { reassigningIDs($0, mapping: &mapping) })
        }
    }

    /// Display path of a folder chain, e.g. "Prod ▸ Web".
    static func displayPath(_ names: [String]) -> String { names.joined(separator: " ▸ ") }
}
