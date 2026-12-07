import CryptoKit
import Foundation
import Security

/// A server certificate as the session saw it.
public struct CertificateInfo: Equatable, Codable {
    /// SHA-256 of the DER certificate, uppercase hex pairs separated by colons.
    public var fingerprint: String
    /// The certificate's subject summary (usually the host's common name), if readable.
    public var subject: String?

    public init(fingerprint: String, subject: String?) {
        self.fingerprint = fingerprint
        self.subject = subject
    }

    /// Reads the first certificate of a PEM document.
    public init?(pem: Data) {
        guard let der = Self.derFromPEM(pem) else { return nil }
        self.init(der: der)
    }

    public init(der: Data) {
        fingerprint = Self.fingerprint(of: der)
        if let certificate = SecCertificateCreateWithData(nil, der as CFData) {
            subject = SecCertificateCopySubjectSummary(certificate) as String?
        } else {
            subject = nil
        }
    }

    static func fingerprint(of der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    static func derFromPEM(_ pem: Data) -> Data? {
        guard let text = String(data: pem, encoding: .utf8) ?? String(data: pem, encoding: .ascii) else {
            return nil
        }
        let begin = "-----BEGIN CERTIFICATE-----"
        let end = "-----END CERTIFICATE-----"
        guard let start = text.range(of: begin), let stop = text.range(of: end, range: start.upperBound..<text.endIndex) else {
            return nil
        }
        let body = text[start.upperBound..<stop.lowerBound].filter { !$0.isWhitespace }
        return Data(base64Encoded: String(body))
    }
}

/// How the session treated the server certificate.
public enum CertificateTrust: Equatable {
    /// The fingerprint matches the one remembered for this host.
    case trusted
    /// First connection to this host: the certificate was remembered.
    case trustedOnFirstUse
    /// Accepted for this session only, without remembering it (test configurations).
    case acceptedForSession
    /// The fingerprint differs from the remembered one; the connection was refused.
    case rejectedChanged(previousFingerprint: String)
    /// The known-hosts file could not be read, so the certificate could not be checked.
    case rejectedStoreUnavailable
}

/// Trust-on-first-use store of server certificate fingerprints, kept as JSON
/// (`~/Library/Application Support/RemoteMac/known_hosts.json` by default). Thread-safe.
public final class KnownHostsStore {
    public struct Entry: Codable, Equatable {
        public var fingerprint: String
        public var subject: String?
        public var firstSeen: Date
    }

    private struct FileContents: Codable {
        var version: Int
        var hosts: [String: Entry]
    }

    public enum StoreError: Error, Equatable {
        case unreadable(String)
    }

    public let fileURL: URL
    private let lock = NSLock()

    /// The app's shared store in Application Support.
    public static let shared = KnownHostsStore(fileURL: defaultURL)

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("RemoteMac", isDirectory: true).appendingPathComponent("known_hosts.json")
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// The remembered entry for a host, if any.
    public func entry(host: String, port: Int) throws -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return try load().hosts[Self.key(host: host, port: port)]
    }

    /// Checks a certificate and remembers it on first use.
    public func evaluate(_ certificate: CertificateInfo, host: String, port: Int) -> CertificateTrust {
        lock.lock()
        defer { lock.unlock() }
        do {
            var contents = try load()
            let key = Self.key(host: host, port: port)
            if let known = contents.hosts[key] {
                return known.fingerprint == certificate.fingerprint
                    ? .trusted
                    : .rejectedChanged(previousFingerprint: known.fingerprint)
            }
            contents.hosts[key] = Entry(fingerprint: certificate.fingerprint, subject: certificate.subject, firstSeen: Date())
            try save(contents)
            return .trustedOnFirstUse
        } catch {
            return .rejectedStoreUnavailable
        }
    }

    /// Replaces the remembered certificate of a host (after the user confirmed a change).
    public func trust(_ certificate: CertificateInfo, host: String, port: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        var contents = try load()
        contents.hosts[Self.key(host: host, port: port)] =
            Entry(fingerprint: certificate.fingerprint, subject: certificate.subject, firstSeen: Date())
        try save(contents)
    }

    /// Forgets a host, so the next connection trusts its certificate on first use again.
    public func remove(host: String, port: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        var contents = try load()
        contents.hosts.removeValue(forKey: Self.key(host: host, port: port))
        try save(contents)
    }

    static func key(host: String, port: Int) -> String {
        "\(host.lowercased()):\(port)"
    }

    private func load() throws -> FileContents {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return FileContents(version: 1, hosts: [:])
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(FileContents.self, from: data)
        } catch {
            // Fail closed: an unreadable store must not turn every host into a first use.
            throw StoreError.unreadable(error.localizedDescription)
        }
    }

    private func save(_ contents: FileContents) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(contents)
        try data.write(to: fileURL, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
