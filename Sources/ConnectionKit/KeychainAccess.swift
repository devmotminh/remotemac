import Foundation
import Security

/// Stores connection passwords outside the connection file.
public protocol CredentialStore: AnyObject {
    func password(for id: UUID) throws -> String?
    /// Passing nil removes the stored password.
    func setPassword(_ password: String?, for id: UUID) throws
}

public enum KeychainError: Error, Equatable, LocalizedError {
    case unexpectedStatus(OSStatus)
    case invalidData

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "Keychain error: \(message)"
        case .invalidData:
            return "Keychain item does not contain a UTF-8 password."
        }
    }
}

/// Generic-password Keychain items: service = `service`, account = connection UUID string.
public final class KeychainCredentialStore: CredentialStore {
    public static let defaultService = "com.remotemac.connection"
    public let service: String

    public init(service: String = KeychainCredentialStore.defaultService) {
        self.service = service
    }

    private func baseQuery(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
    }

    public func password(for id: UUID) throws -> String? {
        var query = baseQuery(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
                throw KeychainError.invalidData
            }
            return value
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func setPassword(_ password: String?, for id: UUID) throws {
        guard let password else {
            let status = SecItemDelete(baseQuery(id) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainError.unexpectedStatus(status)
            }
            return
        }
        let data = Data(password.utf8)
        let update = [kSecValueData as String: data] as CFDictionary
        let status = SecItemUpdate(baseQuery(id) as CFDictionary, update)
        if status == errSecItemNotFound {
            var add = baseQuery(id)
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "RemoteMac connection"
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError.unexpectedStatus(addStatus) }
        } else if status != errSecSuccess {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

/// Process-local store, for tests and for holding imported passwords before they are saved.
public final class InMemoryCredentialStore: CredentialStore {
    private var values: [UUID: String] = [:]
    private let lock = NSLock()

    public init(_ initial: [UUID: String] = [:]) {
        values = initial
    }

    public func password(for id: UUID) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[id]
    }

    public func setPassword(_ password: String?, for id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        values[id] = password
    }
}
