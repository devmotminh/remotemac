import CommonCrypto
import CryptoKit
import Foundation

/// Test-time encryption that follows the documented mRemoteNG format, written independently of ConnectionKit.
struct MRemoteNGFixtureBuilder {
    enum Mode { case gcm(iterations: Int), legacy }
    var mode: Mode
    var master: String

    func encrypt(_ text: String) -> String {
        switch mode {
        case .gcm(let iterations):
            let salt = Self.random(16)
            let nonce = Self.random(16)
            let key = Self.pbkdf2SHA1(master, salt, iterations)
            let box = try! AES.GCM.seal(Data(text.utf8), using: SymmetricKey(data: key),
                                        nonce: AES.GCM.Nonce(data: nonce), authenticating: salt)
            return (salt + nonce + box.ciphertext + box.tag).base64EncodedString()
        case .legacy:
            let iv = Self.random(16)
            let key = Data(Insecure.MD5.hash(data: Data(master.utf8)))
            return (iv + Self.cbcEncrypt(Data(text.utf8), key: key, iv: iv)).base64EncodedString()
        }
    }

    var rootAttributes: String {
        switch mode {
        case .gcm(let iterations):
            return "EncryptionEngine=\"AES\" BlockCipherMode=\"GCM\" KdfIterations=\"\(iterations)\""
        case .legacy:
            return ""
        }
    }

    var protectedMarker: String { encrypt("ThisIsNotProtected") }

    func node(name: String, type: String = "Connection", id: UUID = UUID(), host: String = "10.0.0.1",
              user: String = "", domain: String = "", port: Int = 3389, password: String = "",
              proto: String = "RDP", inheritUser: Bool = false, inheritDomain: Bool = false,
              inheritPort: Bool = false, inheritPassword: Bool = false, descr: String = "",
              children: String = "") -> String {
        let pwd = password.isEmpty ? "" : encrypt(password)
        let open = "<Node Name=\"\(name)\" Type=\"\(type)\" Descr=\"\(descr)\" Expanded=\"true\" Id=\"\(id.uuidString)\" "
            + "Username=\"\(user)\" Domain=\"\(domain)\" Password=\"\(pwd)\" Hostname=\"\(host)\" Protocol=\"\(proto)\" Port=\"\(port)\" "
            + "InheritUsername=\"\(inheritUser)\" InheritDomain=\"\(inheritDomain)\" InheritPort=\"\(inheritPort)\" "
            + "InheritPassword=\"\(inheritPassword)\""
        return children.isEmpty ? open + " />" : open + ">\(children)</Node>"
    }

    func document(nodes: String, fullFileEncryption: Bool = false, extraRootAttributes: String? = nil) -> Data {
        let attrs = extraRootAttributes ?? rootAttributes
        let protectedAttr = "Protected=\"\(protectedMarker)\""
        let body = fullFileEncryption ? encrypt(nodes) : nodes
        let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
            + "<mrng:Connections xmlns:mrng=\"http://mremoteng.org\" Name=\"Connections\" \(attrs) "
            + "FullFileEncryption=\"\(fullFileEncryption)\" \(protectedAttr) ConfVersion=\"2.6\">\(body)</mrng:Connections>"
        return Data(xml.utf8)
    }

    // MARK: primitives

    static func random(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    static func pbkdf2SHA1(_ password: String, _ salt: Data, _ iterations: Int) -> Data {
        var out = [UInt8](repeating: 0, count: 32)
        let pwd = Array(password.utf8).map { Int8(bitPattern: $0) }
        let saltBytes = [UInt8](salt)
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pwd, pwd.count, saltBytes, saltBytes.count,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), UInt32(iterations), &out, 32)
        precondition(status == kCCSuccess)
        return Data(out)
    }

    static func cbcEncrypt(_ plain: Data, key: Data, iv: Data) -> Data {
        var out = [UInt8](repeating: 0, count: plain.count + 16)
        var written = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                             [UInt8](key), key.count, [UInt8](iv), [UInt8](plain), plain.count, &out, out.count, &written)
        precondition(status == kCCSuccess)
        return Data(out.prefix(written))
    }
}
