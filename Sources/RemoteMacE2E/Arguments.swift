import Foundation

/// `RemoteMacE2E <subcommand> [--name value] [--flag]`.
struct Arguments {
    var subcommand: String?
    private var values: [String: String] = [:]
    private var flags: Set<String> = []

    init(_ argv: [String]) throws {
        var rest = argv[...]
        if let first = rest.first, !first.hasPrefix("--") {
            subcommand = first
            rest = rest.dropFirst()
        }
        while let item = rest.first {
            rest = rest.dropFirst()
            guard item.hasPrefix("--"), item.count > 2 else { throw HarnessError("Unexpected argument: \(item)") }
            let name = String(item.dropFirst(2))
            if let next = rest.first, !next.hasPrefix("--") {
                values[name] = next
                rest = rest.dropFirst()
            } else {
                flags.insert(name)
            }
        }
    }

    func string(_ name: String) -> String? { values[name] }

    func flag(_ name: String) -> Bool { flags.contains(name) }

    func int(_ name: String, default fallback: Int) throws -> Int {
        guard let raw = values[name] else { return fallback }
        guard let value = Int(raw) else { throw HarnessError("--\(name) needs an integer") }
        return value
    }

    func double(_ name: String, default fallback: Double) throws -> Double {
        guard let raw = values[name] else { return fallback }
        guard let value = Double(raw) else { throw HarnessError("--\(name) needs a number") }
        return value
    }

    /// Every option name given, for rejecting typos.
    var allNames: Set<String> { flags.union(values.keys) }

    func rejectUnknown(_ allowed: Set<String>) throws {
        let unknown = allNames.subtracting(allowed.union(["report-dir"]))
        if let name = unknown.sorted().first { throw HarnessError("Unknown option --\(name)") }
    }

    func reportWriter(secrets: SecretGuard) -> ReportWriter {
        let directory = string("report-dir").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? ReportWriter.defaultDirectory()
        return ReportWriter(directory: directory, secrets: secrets)
    }
}
