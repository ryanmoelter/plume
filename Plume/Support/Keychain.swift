import Foundation
import Security
import Synchronization

nonisolated protocol SecretStore: Sendable {
    /// Nil when nothing is saved; throws when the store can't be read.
    func load(account: String) throws -> String?
    func write(_ secret: String, account: String) throws
    func delete(account: String) throws
}

nonisolated extension SecretStore {
    func read(account: String) -> String? {
        (try? load(account: account)) ?? nil
    }
}

nonisolated struct KeychainError: LocalizedError, Equatable {
    let status: OSStatus

    var errorDescription: String? {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
        return "Keychain error: \(message)"
    }
}

nonisolated struct KeychainSecretStore: SecretStore {
    /// Debug builds keep their own keys, so a Debug run never prompts for
    /// the installed app's key or deletes it.
#if DEBUG
    static let linearService = "com.ryanmoelter.Plume.linear.debug"
    static let webCookiesService = "com.ryanmoelter.Plume.web-cookies.debug"
#else
    static let linearService = "com.ryanmoelter.Plume.linear"
    static let webCookiesService = "com.ryanmoelter.Plume.web-cookies"
#endif

    let service: String

    init(service: String = KeychainSecretStore.linearService) {
        self.service = service
    }

    private func identity(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func load(account: String) throws -> String? {
        var query = identity(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        guard let secret = String(data: data, encoding: .utf8) else { throw KeychainError(status: errSecDecode) }
        return secret
    }

    func write(_ secret: String, account: String) throws {
        let data = Data(secret.utf8)
        let query = identity(account: account)
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        switch update {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var attributes = query
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let status = SecItemAdd(attributes as CFDictionary, nil)
            guard status == errSecSuccess else { throw KeychainError(status: status) }
        default:
            throw KeychainError(status: update)
        }
    }

    func delete(account: String) throws {
        let status = SecItemDelete(identity(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }
}

nonisolated final class InMemorySecretStore: SecretStore {
    private let secrets = Mutex<[String: String]>([:])

    init() {}

    func load(account: String) throws -> String? {
        secrets.withLock { $0[account] }
    }

    func write(_ secret: String, account: String) throws {
        secrets.withLock { $0[account] = secret }
    }

    func delete(account: String) throws {
        secrets.withLock { _ = $0.removeValue(forKey: account) }
    }
}
