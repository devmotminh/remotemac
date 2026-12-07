import ConnectionKit
import Foundation

/// Decides how an `ImportResult` lands in the existing tree: which nodes to drop, where to put the rest,
/// how to treat duplicates, and which passwords go to the Keychain. Pure, so it is unit-testable.
enum ImportPlanner {
    enum Destination: Equatable {
        /// Everything goes into one new top-level folder with this name.
        case newFolder(String)
        /// Top-level nodes go to the top level; folders merge into existing folders with the same name.
        case topLevel
    }

    enum DuplicatePolicy: String, CaseIterable, Equatable {
        /// Skip an imported connection when one with the same host and username exists.
        case skip
        /// Delete the existing connection and import the new one.
        case replace
        /// Import it anyway.
        case keepBoth
    }

    struct Options: Equatable {
        var destination: Destination
        var duplicates: DuplicatePolicy
        /// Nodes the user unticked in the review step (a folder excludes its subtree).
        var excluded: Set<UUID> = []
    }

    struct Addition: Equatable {
        var node: TreeNode
        var parent: UUID?
    }

    struct Plan: Equatable {
        /// Existing connections to delete first (duplicate policy `replace`).
        var deletions: [UUID] = []
        var additions: [Addition] = []
        /// Passwords keyed by the new connection ids.
        var passwords: [UUID: String] = [:]
        var importedConnections = 0
        var skippedDuplicates = 0
    }

    static func plan(_ result: ImportResult, existing: [TreeNode], options: Options) -> Plan {
        var plan = Plan()

        // 1. Drop unticked nodes, then give every imported node a fresh id so re-imports never collide.
        var mapping: [UUID: UUID] = [:]
        let nodes = exclude(result.nodes, options.excluded).map { TreeQueries.reassigningIDs($0, mapping: &mapping) }
        var passwords: [UUID: String] = [:]
        for (old, password) in result.passwords {
            if let new = mapping[old] { passwords[new] = password }
        }

        // 2. Duplicates by host + effective username.
        let existingKeys = duplicateKeys(existing)
        var kept = nodes
        switch options.duplicates {
        case .keepBoth:
            break
        case .skip:
            kept = removeDuplicates(nodes, ancestors: [], against: Set(existingKeys.keys), skipped: &plan.skippedDuplicates)
        case .replace:
            let importedKeys = Set(duplicateKeys(nodes).keys)
            plan.deletions = existingKeys.filter { importedKeys.contains($0.key) }.flatMap(\.value)
        }

        // 3. Placement.
        switch options.destination {
        case .newFolder(let name):
            if !kept.isEmpty {
                plan.additions = [Addition(node: .folder(Folder(name: name), children: kept), parent: nil)]
            }
        case .topLevel:
            plan.additions = merge(kept, into: nil, existingChildren: removing(plan.deletions, from: existing))
        }

        let keptConnections = Set(kept.flatMap { TreeQueries.connectionIDs(in: $0) })
        plan.passwords = passwords.filter { keptConnections.contains($0.key) }
        plan.importedConnections = keptConnections.count
        return plan
    }

    static func defaultFolderName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d"
        return "Imported \(formatter.string(from: date))"
    }

    // MARK: Internals

    private static func exclude(_ nodes: [TreeNode], _ excluded: Set<UUID>) -> [TreeNode] {
        nodes.compactMap { node in
            if excluded.contains(node.id) { return nil }
            if case .folder(let f, let children) = node { return .folder(f, children: exclude(children, excluded)) }
            return node
        }
    }

    private static func key(_ connection: Connection, ancestors: [Folder]) -> String {
        let resolved = ResolvedConnection(connection: connection, folders: ancestors)
        return connection.kind.rawValue + "|" + connection.host.lowercased() + "|" + resolved.username.lowercased()
    }

    /// Duplicate key → ids of connections with that key.
    private static func duplicateKeys(_ nodes: [TreeNode], ancestors: [Folder] = []) -> [String: [UUID]] {
        var result: [String: [UUID]] = [:]
        for node in nodes {
            switch node {
            case .connection(let c): result[key(c, ancestors: ancestors), default: []].append(c.id)
            case .folder(let f, let children):
                result.merge(duplicateKeys(children, ancestors: ancestors + [f])) { $0 + $1 }
            }
        }
        return result
    }

    /// Removes duplicate connections, and folders that only became empty because of that.
    private static func removeDuplicates(_ nodes: [TreeNode], ancestors: [Folder], against keys: Set<String>,
                                         skipped: inout Int) -> [TreeNode] {
        nodes.compactMap { node in
            switch node {
            case .connection(let c):
                if keys.contains(key(c, ancestors: ancestors)) { skipped += 1; return nil }
                return node
            case .folder(let f, let children):
                let filtered = removeDuplicates(children, ancestors: ancestors + [f], against: keys, skipped: &skipped)
                if filtered.isEmpty && !children.isEmpty { return nil }
                return .folder(f, children: filtered)
            }
        }
    }

    private static func removing(_ ids: [UUID], from nodes: [TreeNode]) -> [TreeNode] {
        let set = Set(ids)
        return nodes.compactMap { node in
            if set.contains(node.id) { return nil }
            if case .folder(let f, let children) = node { return .folder(f, children: removing(ids, from: children)) }
            return node
        }
    }

    /// Imported folders whose name matches an existing sibling folder merge into it, recursively.
    private static func merge(_ nodes: [TreeNode], into parent: UUID?, existingChildren: [TreeNode]) -> [Addition] {
        var additions: [Addition] = []
        for node in nodes {
            if case .folder(let folder, let children) = node,
               case .folder(let target, let targetChildren)? = existingChildren.first(where: {
                   if case .folder(let f, _) = $0 { return f.name.caseInsensitiveCompare(folder.name) == .orderedSame }
                   return false
               }) {
                additions += merge(children, into: target.id, existingChildren: targetChildren)
            } else {
                additions.append(Addition(node: node, parent: parent))
            }
        }
        return additions
    }
}
