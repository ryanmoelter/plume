import Foundation
import Synchronization
@testable import Plume

/// A Keychain that refuses everything while `isLocked`.
final class LockableSecretStore: SecretStore {
    let isLocked = Mutex(false)
    let inner = InMemorySecretStore()
    func load(account: String) throws -> String? { try check(); return try inner.load(account: account) }
    func write(_ secret: String, account: String) throws { try check(); try inner.write(secret, account: account) }
    func delete(account: String) throws { try check(); try inner.delete(account: account) }
    private func check() throws { if isLocked.withLock({ $0 }) { throw KeychainError(status: errSecInteractionNotAllowed) } }
}
