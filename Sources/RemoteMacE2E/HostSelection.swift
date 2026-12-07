import ConnectionKit
import Foundation

/// One production host chosen for the load test. Only `alias` may appear in any output.
struct LoadCandidate: Equatable {
    var host: String
    var port: Int
    var username: String
    var domain: String?
    var password: String

    /// Never includes the host, the user name or the password.
    var redactedDescription: String { "LoadCandidate(<redacted>)" }
}

extension LoadCandidate: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { redactedDescription }
    var debugDescription: String { redactedDescription }
}

enum HostSelection {
    /// Alias for the n-th production slot (1-based): vps-01 … vps-09.
    static func alias(_ slot: Int) -> String {
        String(format: "vps-%02d", slot)
    }

    /// RDP connections with a password in file order, distinct by host (case-insensitive),
    /// excluding `excludedHost`. The caller takes the first `count` as primaries and the
    /// next ones as substitutes for primaries that fail.
    static func candidates(from result: ImportResult, excludingHost excludedHost: String) -> [LoadCandidate] {
        var seen: Set<String> = [normalizedHost(excludedHost)]
        var output: [LoadCandidate] = []

        func walk(_ nodes: [TreeNode], folders: [Folder]) {
            for node in nodes {
                switch node {
                case let .folder(folder, children):
                    walk(children, folders: folders + [folder])
                case let .connection(connection):
                    guard connection.kind == .rdp,
                          let password = result.passwords[connection.id], !password.isEmpty else { continue }
                    let key = normalizedHost(connection.host)
                    guard !key.isEmpty, !seen.contains(key) else { continue }
                    let resolved = ResolvedConnection(connection: connection, folders: folders)
                    guard !resolved.username.isEmpty else { continue }
                    seen.insert(key)
                    output.append(LoadCandidate(host: connection.host.trimmingCharacters(in: .whitespaces),
                                                port: resolved.port, username: resolved.username,
                                                domain: resolved.domain, password: password))
                }
            }
        }
        walk(result.nodes, folders: [])
        return output
    }

    static func normalizedHost(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// Removes secrets from report text before it is written. Hosts and passwords are removed
/// wherever they occur; user names only as whole tokens, so a short name such as "user"
/// does not mangle ordinary words.
struct SecretGuard {
    private var substrings: [String] = []
    private var tokens: [String] = []

    mutating func addSubstring(_ value: String?) {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), value.count >= 3 else { return }
        substrings.append(value)
    }

    mutating func addToken(_ value: String?) {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), value.count >= 2 else { return }
        tokens.append(value)
    }

    var isEmpty: Bool { substrings.isEmpty && tokens.isEmpty }

    /// The scrubbed text and the number of replacements made.
    func scrub(_ text: String) -> (text: String, redactions: Int) {
        var value = text
        var count = 0
        // Longest first, so a host that contains another value is removed whole.
        for secret in substrings.sorted(by: { $0.count > $1.count }) {
            let parts = value.components(separatedBy: secret)
            count += parts.count - 1
            value = parts.joined(separator: "[redacted]")
        }
        for token in tokens.sorted(by: { $0.count > $1.count }) {
            let escaped = NSRegularExpression.escapedPattern(for: token)
            guard let regex = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9._-])\(escaped)(?![A-Za-z0-9._-])") else { continue }
            let range = NSRange(value.startIndex..., in: value)
            let matches = regex.numberOfMatches(in: value, range: range)
            guard matches > 0 else { continue }
            count += matches
            value = regex.stringByReplacingMatches(in: value, range: range, withTemplate: "[redacted]")
        }
        return (value, count)
    }
}
