import CryptoKit
import Foundation

public enum MRemoteNGImportError: Error, LocalizedError, Equatable {
    case invalidXML(String)
    case masterPasswordRequired
    case wrongMasterPassword
    case unsupportedEngine(String)
    case unsupportedCipherMode(String)
    case corruptData(String)

    public var errorDescription: String? {
        switch self {
        case .invalidXML(let detail): return "The file is not a valid mRemoteNG connections file: \(detail)"
        case .masterPasswordRequired: return "This mRemoteNG file is protected with a custom master password. Enter it to import."
        case .wrongMasterPassword: return "The master password is incorrect."
        case .unsupportedEngine(let name): return "Unsupported mRemoteNG encryption engine '\(name)'. Only AES is supported."
        case .unsupportedCipherMode(let name): return "Unsupported mRemoteNG block cipher mode '\(name)'. Only GCM and the legacy CBC format are supported."
        case .corruptData(let detail): return "The mRemoteNG file contains damaged data: \(detail)"
        }
    }
}

/// Imports `confCons.xml` (schema 2.6 to 2.9) from the documented format.
public enum MRemoteNGImporter {
    public static let defaultMasterPassword = "mR3m"

    public static func load(_ data: Data, masterPassword: String?) throws -> ImportResult {
        let doc = try ParsedDocument(data: data)
        let cipher = try Cipher(rootAttributes: doc.rootAttributes)
        let given = (masterPassword?.isEmpty == false) ? masterPassword : nil
        let master = given ?? defaultMasterPassword
        let usedDefault = master == defaultMasterPassword

        func failure() -> MRemoteNGImportError { given == nil ? .masterPasswordRequired : .wrongMasterPassword }

        // Verify the master password against the Protected marker when present.
        if let marker = doc.rootAttributes["Protected"], !marker.isEmpty {
            guard let text = cipher.decrypt(marker, master: master),
                  text == "ThisIsNotProtected" || text == "ThisIsProtected" else { throw failure() }
        }

        var nodes = doc.nodes
        if isTrue(doc.rootAttributes["FullFileEncryption"]) {
            let blob = doc.rootText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !blob.isEmpty else { throw MRemoteNGImportError.corruptData("encrypted body is empty") }
            guard let body = cipher.decrypt(blob, master: master) else { throw failure() }
            nodes = try ParsedDocument(wrapping: body).nodes
        }

        var builder = Builder(cipher: cipher, master: master, failure: failure)
        let tree = try builder.build(nodes, parentPassword: nil)
        return ImportResult(nodes: tree, passwords: builder.passwords, warnings: builder.warnings,
                            usedDefaultMasterPassword: usedDefault)
    }

    private static func isTrue(_ value: String?) -> Bool { value?.lowercased() == "true" }

    // MARK: Cipher

    private struct Cipher {
        enum Mode { case gcm(iterations: Int), legacyCBC }
        let mode: Mode

        init(rootAttributes a: [String: String]) throws {
            if let engine = a["EncryptionEngine"], !engine.isEmpty, engine.uppercased() != "AES" {
                throw MRemoteNGImportError.unsupportedEngine(engine)
            }
            guard let cipherMode = a["BlockCipherMode"], !cipherMode.isEmpty else {
                mode = .legacyCBC
                return
            }
            guard cipherMode.uppercased() == "GCM" else { throw MRemoteNGImportError.unsupportedCipherMode(cipherMode) }
            let iterations = a["KdfIterations"].flatMap { Int($0) } ?? 1000
            guard (1...10_000_000).contains(iterations) else {
                throw MRemoteNGImportError.corruptData("invalid KdfIterations")
            }
            mode = .gcm(iterations: iterations)
        }

        /// Returns nil when the blob is malformed or the key is wrong.
        func decrypt(_ base64: String, master: String) -> String? {
            guard let blob = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            switch mode {
            case .gcm(let iterations):
                guard blob.count >= 48 else { return nil }
                let salt = blob.prefix(16)
                let nonceData = blob.dropFirst(16).prefix(16)
                let rest = blob.dropFirst(32)
                let ciphertext = rest.dropLast(16)
                let tag = rest.suffix(16)
                guard let key = KeyDerivation.pbkdf2(.sha1, password: master, salt: Data(salt), iterations: iterations, keyLength: 32),
                      let nonce = try? AES.GCM.Nonce(data: nonceData),
                      let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag),
                      let plain = try? AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: Data(salt))
                else { return nil }
                return String(data: plain, encoding: .utf8)
            case .legacyCBC:
                guard blob.count >= 32 else { return nil }
                let key = Data(Insecure.MD5.hash(data: Data(master.utf8)))
                guard let plain = KeyDerivation.aesCBCDecrypt(Data(blob.dropFirst(16)), key: key, iv: Data(blob.prefix(16)))
                else { return nil }
                return String(data: plain, encoding: .utf8)
            }
        }
    }

    // MARK: Tree building

    private struct Builder {
        let cipher: Cipher
        let master: String
        let failure: () -> MRemoteNGImportError
        var passwords: [UUID: String] = [:]
        var warnings: [String] = []

        init(cipher: Cipher, master: String, failure: @escaping () -> MRemoteNGImportError) {
            self.cipher = cipher
            self.master = master
            self.failure = failure
        }

        /// `parentPassword` is the effective password of the enclosing folder, used when a child inherits it.
        mutating func build(_ raws: [RawNode], parentPassword: String?) throws -> [TreeNode] {
            var result: [TreeNode] = []
            for raw in raws {
                let a = raw.attributes
                // mRemoteNG keeps line breaks typed into a name (&#xA;); the tree, tabs and window title
                // show one line.
                let name = (a["Name"] ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let inheritPassword = MRemoteNGImporter.isTrue(a["InheritPassword"])
                var password = inheritPassword ? parentPassword : nil
                if !inheritPassword, let blob = a["Password"], !blob.isEmpty {
                    guard let text = cipher.decrypt(blob, master: master) else { throw failure() }
                    password = text
                }

                let id = a["Id"].flatMap { UUID(uuidString: $0) } ?? UUID()
                var settings = ConnectionSettings()
                if !MRemoteNGImporter.isTrue(a["InheritUsername"]), let u = a["Username"], !u.isEmpty { settings.username = u }
                if !MRemoteNGImporter.isTrue(a["InheritDomain"]), let d = a["Domain"], !d.isEmpty { settings.domain = d }
                if !MRemoteNGImporter.isTrue(a["InheritPort"]), let p = a["Port"].flatMap({ Int($0) }), (1...65535).contains(p) {
                    settings.port = p
                }

                switch (a["Type"] ?? "").lowercased() {
                case "container":
                    let folder = Folder(id: id, name: name, settings: settings, isExpanded: MRemoteNGImporter.isTrue(a["Expanded"]))
                    let children = try build(raw.children, parentPassword: password)
                    result.append(.folder(folder, children: children))
                case "connection":
                    let kind: ConnectionKind
                    switch (a["Protocol"] ?? "").uppercased() {
                    case "RDP": kind = .rdp
                    case "VNC": kind = .screenSharing
                    default:
                        warnings.append("Skipped '\(name)': unsupported protocol '\(a["Protocol"] ?? "")'.")
                        continue
                    }
                    let notes = (a["Descr"]?.isEmpty == false) ? a["Descr"] : nil
                    let connection = Connection(id: id, name: name, kind: kind, host: a["Hostname"] ?? "",
                                                settings: settings, notes: notes)
                    if kind == .rdp, let password, !password.isEmpty { passwords[id] = password }
                    result.append(.connection(connection))
                default:
                    warnings.append("Skipped '\(name)': unknown node type '\(a["Type"] ?? "")'.")
                }
            }
            return result
        }
    }

    // MARK: XML

    private final class RawNode {
        let attributes: [String: String]
        var children: [RawNode] = []
        init(attributes: [String: String]) { self.attributes = attributes }
    }

    private final class ParsedDocument: NSObject, XMLParserDelegate {
        var rootAttributes: [String: String] = [:]
        var rootText = ""
        var nodes: [RawNode] = []
        private var stack: [RawNode] = []
        private var depth = 0

        convenience init(data: Data) throws {
            self.init()
            try parse(data)
        }

        /// Parses a decrypted body that has no root element of its own.
        convenience init(wrapping body: String) throws {
            self.init()
            var text = body
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
            if text.hasPrefix("<?"), let end = text.range(of: "?>") { text.removeSubrange(text.startIndex..<end.upperBound) }
            try parse(Data(("<Connections>" + text + "</Connections>").utf8))
        }

        private func parse(_ data: Data) throws {
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.shouldResolveExternalEntities = false
            guard parser.parse() else {
                throw MRemoteNGImportError.invalidXML(parser.parserError?.localizedDescription ?? "parse error")
            }
            guard depth == 0, !rootAttributes.isEmpty || !nodes.isEmpty || !rootText.isEmpty else {
                throw MRemoteNGImportError.invalidXML("no connections found")
            }
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            depth += 1
            if depth == 1 {
                rootAttributes = attributeDict
            } else if elementName == "Node" {
                let node = RawNode(attributes: attributeDict)
                if let parent = stack.last { parent.children.append(node) } else { nodes.append(node) }
                stack.append(node)
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if depth > 1, elementName == "Node" { stack.removeLast() }
            depth -= 1
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if depth == 1 { rootText += string }
        }
    }
}
