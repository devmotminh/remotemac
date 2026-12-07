import CryptoKit
import Foundation

public enum RemoteMacExportError: Error, LocalizedError, Equatable {
    case notAnExportFile
    case unsupportedVersion(Int)
    case unsupportedParameters
    case passphraseRequired
    case wrongPassphrase
    case corrupt

    public var errorDescription: String? {
        switch self {
        case .notAnExportFile: return "This is not a RemoteMac export file."
        case .unsupportedVersion(let v): return "Unsupported RemoteMac export version \(v)."
        case .unsupportedParameters: return "The export file uses unsupported encryption parameters."
        case .passphraseRequired: return "This export is encrypted. Enter its passphrase."
        case .wrongPassphrase: return "The passphrase is incorrect, or the file was modified."
        case .corrupt: return "The export file is damaged."
        }
    }
}

/// `.remotemac` export: a JSON envelope `{format, version, kdf, cipher, payload}`.
/// With a passphrase, `payload` is base64(nonce(12) | ciphertext | tag(16)) of the JSON body, sealed with
/// AES-256-GCM (key from PBKDF2-SHA256, 600k iterations, 16-byte salt used as AAD).
/// Without one, `payload` is the JSON body itself (cipher "none", no kdf) and contains no passwords.
public enum RemoteMacExporter {
    public static let formatName = "remotemac-export"
    public static let version = 1
    public static let iterations = 600_000
    private static let maxIterations = 10_000_000

    struct KDF: Codable {
        var name: String
        var iterations: Int
        var salt: String
    }

    struct Body: Codable {
        var nodes: [TreeNode]
        var passwords: [String: String]?
    }

    private struct Envelope<Payload: Codable>: Codable {
        var format: String
        var version: Int
        var kdf: KDF?
        var cipher: String
        var payload: Payload
    }

    public static func export(_ nodes: [TreeNode], passwords: [UUID: String]?, passphrase: String?) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let passphrase, !passphrase.isEmpty else {
            let env = Envelope(format: formatName, version: version, kdf: nil, cipher: "none",
                               payload: Body(nodes: nodes, passwords: nil))
            return try encoder.encode(env)
        }

        // Mac (screenSharing) entries never carry a password.
        var rdpIDs = Set<UUID>()
        collectRDPIDs(nodes, into: &rdpIDs)
        let kept = passwords.map { all in
            Dictionary(uniqueKeysWithValues: all.filter { rdpIDs.contains($0.key) }.map { ($0.key.uuidString, $0.value) })
        }
        let plain = try encoder.encode(Body(nodes: nodes, passwords: kept))

        var salt = Data(count: 16)
        let rc = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard rc == errSecSuccess else { throw RemoteMacExportError.corrupt }
        guard let key = KeyDerivation.pbkdf2(.sha256, password: passphrase, salt: salt, iterations: iterations, keyLength: 32) else {
            throw RemoteMacExportError.unsupportedParameters
        }
        let box = try AES.GCM.seal(plain, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(), authenticating: salt)
        guard let combined = box.combined else { throw RemoteMacExportError.corrupt }
        let env = Envelope(format: formatName, version: version,
                           kdf: KDF(name: "PBKDF2-SHA256", iterations: iterations, salt: salt.base64EncodedString()),
                           cipher: "AES-256-GCM", payload: combined.base64EncodedString())
        return try encoder.encode(env)
    }

    public static func load(_ data: Data, passphrase: String?) throws -> ImportResult {
        struct Header: Codable { var format: String; var version: Int; var cipher: String }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data), header.format == formatName else {
            throw RemoteMacExportError.notAnExportFile
        }
        guard header.version == version else { throw RemoteMacExportError.unsupportedVersion(header.version) }

        let body: Body
        switch header.cipher {
        case "none":
            guard let env = try? decoder.decode(Envelope<Body>.self, from: data) else { throw RemoteMacExportError.corrupt }
            body = env.payload
        case "AES-256-GCM":
            guard let env = try? decoder.decode(Envelope<String>.self, from: data), let kdf = env.kdf,
                  kdf.name == "PBKDF2-SHA256", (1...maxIterations).contains(kdf.iterations),
                  let salt = Data(base64Encoded: kdf.salt), salt.count == 16,
                  let combined = Data(base64Encoded: env.payload), combined.count >= 28 else {
                throw RemoteMacExportError.corrupt
            }
            guard let passphrase, !passphrase.isEmpty else { throw RemoteMacExportError.passphraseRequired }
            guard let keyData = KeyDerivation.pbkdf2(.sha256, password: passphrase, salt: salt, iterations: kdf.iterations, keyLength: 32),
                  let box = try? AES.GCM.SealedBox(combined: combined),
                  let plain = try? AES.GCM.open(box, using: SymmetricKey(data: keyData), authenticating: salt) else {
                throw RemoteMacExportError.wrongPassphrase
            }
            guard let decoded = try? decoder.decode(Body.self, from: plain) else { throw RemoteMacExportError.corrupt }
            body = decoded
        default:
            throw RemoteMacExportError.unsupportedParameters
        }

        var passwords: [UUID: String] = [:]
        for (key, value) in body.passwords ?? [:] {
            if let id = UUID(uuidString: key) { passwords[id] = value }
        }
        return ImportResult(nodes: body.nodes, passwords: passwords)
    }

    private static func collectRDPIDs(_ nodes: [TreeNode], into ids: inout Set<UUID>) {
        for node in nodes {
            switch node {
            case .connection(let c) where c.kind == .rdp: ids.insert(c.id)
            case .folder(_, let children): collectRDPIDs(children, into: &ids)
            default: break
            }
        }
    }
}
