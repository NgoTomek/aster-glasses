// Patch M5 share inbox key pair (docs/memory-import-m5/SPEC.md rev 2 §2.6, §3.1). Owner P1. App-only (Security).
//
// The private key is a P256 key-agreement key in the Keychain: service `app.aster.pocket.inbox`,
// `AfterFirstUnlockThisDeviceOnly`, pinned to the app-only access group (never shared, never synced). The public
// key is written to the App Group as `inbox-key.pub` (X9.63), the only thing the extension ever reads. Made at the
// first ready memory unlock; "Forget everything" deletes both, and the next ready unlock makes a new pair.
// The key is never logged or sent.

import CryptoKit
import Foundation
import Security

final class InboxKeyStore: @unchecked Sendable {
    static let service = "app.aster.pocket.inbox"
    private static let account = "inbox.key.v1"

    init() {}

    /// The private key, or nil when none exists yet. Throws `MemoryVaultError.locked` before the first unlock.
    func load() throws -> P256.KeyAgreement.PrivateKey? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data,
                  let key = try? P256.KeyAgreement.PrivateKey(rawRepresentation: data) else {
                throw MemoryVaultError.storeUnavailable
            }
            return key
        case errSecItemNotFound:
            return nil
        case errSecInteractionNotAllowed:
            throw MemoryVaultError.locked
        default:
            throw MemoryVaultError.storeUnavailable
        }
    }

    func loadOrCreate() throws -> P256.KeyAgreement.PrivateKey {
        if let key = try load() { return key }
        let key = P256.KeyAgreement.PrivateKey()
        var query = baseQuery()
        query[kSecValueData as String] = key.rawRepresentation
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecInteractionNotAllowed { throw MemoryVaultError.locked }
        guard status == errSecSuccess else { throw MemoryVaultError.storeUnavailable }
        return key
    }

    func destroy() {
        SecItemDelete(baseQuery() as CFDictionary)
    }

    private func baseQuery() -> [String: Any] {
        KeychainGroupRule.pinned([kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: Self.service,
                                  kSecAttrAccount as String: Self.account,
                                  kSecAttrSynchronizable as String: kCFBooleanFalse as Any],
                                 group: KeychainAccessGroup.appOnly())
    }
}
