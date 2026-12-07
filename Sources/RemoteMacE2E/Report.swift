import Foundation

/// Envelope written as `<stamp>-<subcommand>.json` next to a Markdown summary.
struct ReportEnvelope<Payload: Encodable>: Encodable {
    var subcommand: String
    var generatedAt: String
    var verdict: Verdict
    var summary: String
    var mode: String
    var notes: [String]
    var result: Payload
}

/// Writes reports into `plans/reports/e2e/` after scrubbing every known secret.
struct ReportWriter {
    var directory: URL
    var secrets: SecretGuard

    static let timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh") ?? .current

    static func stamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyMMdd-HHmm"
        return formatter.string(from: date)
    }

    static func isoTimestamp(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// `plans/reports/e2e` under the package root found by walking up from the working directory.
    static func defaultDirectory() -> URL {
        var url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for _ in 0..<8 {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("Package.swift").path) {
                return url.appendingPathComponent("plans/reports/e2e", isDirectory: true)
            }
            url.deleteLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("plans/reports/e2e", isDirectory: true)
    }

    /// Writes both files and returns the JSON path.
    @discardableResult
    func write<Payload: Encodable>(subcommand: String, verdict: Verdict, summary: String, mode: String,
                                   notes: [String], result: Payload, markdownBody: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let envelope = ReportEnvelope(subcommand: subcommand, generatedAt: Self.isoTimestamp(), verdict: verdict,
                                      summary: summary, mode: mode, notes: notes, result: result)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let json = String(decoding: try encoder.encode(envelope), as: UTF8.self)

        var markdown = "# E2E \(subcommand): \(verdict.rawValue)\n\n"
        markdown += "Generated \(envelope.generatedAt) (Asia/Saigon). Mode: \(mode).\n\n"
        markdown += "**Summary:** \(summary)\n\n"
        markdown += markdownBody
        if !notes.isEmpty {
            markdown += "\n## Notes\n\n" + notes.map { "- \($0)" }.joined(separator: "\n") + "\n"
        }

        let scrubbedJSON = secrets.scrub(json)
        let scrubbedMarkdown = secrets.scrub(markdown)
        if scrubbedJSON.redactions + scrubbedMarkdown.redactions > 0 {
            Log.info("report: \(scrubbedJSON.redactions + scrubbedMarkdown.redactions) secret occurrence(s) redacted before writing")
        }
        let base = "\(Self.stamp())-\(subcommand)"
        let jsonURL = directory.appendingPathComponent(base + ".json")
        try Data(scrubbedJSON.text.utf8).write(to: jsonURL, options: .atomic)
        try Data(scrubbedMarkdown.text.utf8).write(to: directory.appendingPathComponent(base + ".md"), options: .atomic)
        Log.info("report: \(jsonURL.lastPathComponent) [\(verdict.rawValue)]")
        return jsonURL
    }
}

/// Small Markdown helpers.
enum Markdown {
    static func table(_ header: [String], _ rows: [[String]]) -> String {
        var text = "| " + header.joined(separator: " | ") + " |\n"
        text += "|" + header.map { _ in "---" }.joined(separator: "|") + "|\n"
        for row in rows {
            text += "| " + row.map { $0.replacingOccurrences(of: "|", with: "\\|") }.joined(separator: " | ") + " |\n"
        }
        return text + "\n"
    }

    static func ms(_ value: Double?) -> String {
        value.map { String(format: "%.1f", $0) } ?? "–"
    }
}
