import CommonCrypto
import CryptoKit
import Foundation

enum KeyDerivation {
    enum PRF { case sha1, sha256 }

    /// PBKDF2 via CommonCrypto. Returns nil only if the parameters are rejected.
    static func pbkdf2(_ prf: PRF, password: String, salt: Data, iterations: Int, keyLength: Int) -> Data? {
        guard iterations > 0, keyLength > 0 else { return nil }
        let algorithm = prf == .sha1 ? CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1) : CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
        var derived = Data(count: keyLength)
        let passwordBytes = Array(password.utf8)
        let status = derived.withUnsafeMutableBytes { out in
            salt.withUnsafeBytes { saltPtr in
                passwordBytes.withUnsafeBufferPointer { pwd in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        UnsafeRawPointer(pwd.baseAddress)?.assumingMemoryBound(to: Int8.self), passwordBytes.count,
                        saltPtr.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        algorithm, UInt32(iterations),
                        out.bindMemory(to: UInt8.self).baseAddress, keyLength)
                }
            }
        }
        return status == kCCSuccess ? derived : nil
    }

    /// AES-128-CBC decrypt with PKCS7 padding. Returns nil on bad padding or sizes.
    static func aesCBCDecrypt(_ ciphertext: Data, key: Data, iv: Data) -> Data? {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128, !ciphertext.isEmpty else { return nil }
        var out = Data(count: ciphertext.count + kCCBlockSizeAES128)
        var written = 0
        let outCount = out.count
        let status = out.withUnsafeMutableBytes { outPtr in
            ciphertext.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, key.count, ivPtr.baseAddress,
                                inPtr.baseAddress, ciphertext.count, outPtr.baseAddress, outCount, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return out.prefix(written)
    }
}
