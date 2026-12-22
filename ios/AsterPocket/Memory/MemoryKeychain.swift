// KeychainMemoryKeyStore: the memory master key (MEMORY_SPEC §3.2-§3.3, D1). App-only (Security).
// Device item: `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. Synced copy (iCloud Keychain
// backup, D1 founder 1 Oct: preselected): a second item with `kSecAttrSynchronizable` and
// `kSecAttrAccessibleAfterFirstUnlock` [I/M: Apple's rules for synchronizable items and Advanced
// Data Protection must be checked before the copy is written]. The key is never logged or sent.
// Signatures: coordinator. Body: M1.
//
// Not verified on a device: whether the synced item reaches a second iPhone, and how long it
// takes, depend on the wearer's iCloud Keychain settings [M]. No copy may promise a restore.
//
// Patch M5 P1 (SPEC §2.6): every query pins `kSecAttrAccessGroup` to the app's own identifier group
// (`KeychainAccessGroup.appOnly`, team prefix read once from a probe item), so adding the App Group, or a later
// shared Keychain group, can never move the master key. `accessGroupReport()` reads the group back for Diagnostics.

import Foundation
import Security

final class KeychainMemoryKeyStore: MemoryKeyStore, @unchecked Sendable {
    static let service = "app.aster.pocket.memory"
    private static let deviceAccount = "mk.device.v1"
    private static let syncedAccount = "mk.synced.v1"

    init() {}

    func loadOrCreateMasterKey() throws -> Data {
        if let key = try read(account: Self.deviceAccount, synced: false) { return key }
        // A new phone on the same Apple ID: take the iCloud Keychain copy before minting a key.
        if try adoptSyncedCopyIfPresent(), let key = try read(account: Self.deviceAccount, synced: false) { return key }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw MemoryVaultError.storeUnavailable
        }
        let key = Data(bytes)
        try add(key, account: Self.deviceAccount, synced: false)
        return key
    }

    func hasSyncedCopy() -> Bool {
        (try? read(account: Self.syncedAccount, synced: true)) != nil
    }

    func setSyncedCopy(_ enabled: Bool) throws {
        delete(account: Self.syncedAccount, synced: true)
        guard enabled else { return }
        guard let key = try read(account: Self.deviceAccount, synced: false) else { throw MemoryVaultError.storeUnavailable }
        try add(key, account: Self.syncedAccount, synced: true)
    }

    func adoptSyncedCopyIfPresent() throws -> Bool {
        guard let key = try read(account: Self.syncedAccount, synced: true) else { return false }
        delete(account: Self.deviceAccount, synced: false)
        try add(key, account: Self.deviceAccount, synced: false)
        return true
    }

    func destroy() throws {
        delete(account: Self.deviceAccount, synced: false)
        delete(account: Self.syncedAccount, synced: true)
        if (try? read(account: Self.deviceAccount, synced: false)) != nil { throw MemoryVaultError.storeUnavailable }
    }

    /// Patch M5 (SPEC §2.6; owner P1, Step 0 stub): the master key item's `kSecAttrAccessGroup`, read back for
    /// Diagnostics › Memory ("Key: app only" or a problem line, P2). nil = not read (stub, no item, or locked).
    func accessGroupReport() -> String? {
        var query = baseQuery(account: Self.deviceAccount, synced: false)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let attributes = result as? [String: Any] else { return nil }
        return attributes[kSecAttrAccessGroup as String] as? String
    }

    // MARK: Keychain calls

    private func baseQuery(account: String, synced: Bool) -> [String: Any] {
        KeychainGroupRule.pinned([kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: Self.service,
                                  kSecAttrAccount as String: account,
                                  kSecAttrSynchronizable as String: synced ? kCFBooleanTrue as Any : kCFBooleanFalse as Any],
                                 group: KeychainAccessGroup.appOnly())
    }

    private func read(account: String, synced: Bool) throws -> Data? {
        var query = baseQuery(account: account, synced: synced)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, data.count == 32 else { throw MemoryVaultError.storeUnavailable }
            return data
        case errSecItemNotFound:
            return nil
        case errSecInteractionNotAllowed:
            // Before the first unlock since boot (§3.2: `memory_locked`).
            throw MemoryVaultError.locked
        default:
            throw MemoryVaultError.storeUnavailable
        }
    }

    private func add(_ key: Data, account: String, synced: Bool) throws {
        var query = baseQuery(account: account, synced: synced)
        query[kSecValueData as String] = key
        query[kSecAttrAccessible as String] = synced ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecInteractionNotAllowed { throw MemoryVaultError.locked }
        guard status == errSecSuccess else { throw MemoryVaultError.storeUnavailable }
    }

    private func delete(account: String, synced: Bool) {
        SecItemDelete(baseQuery(account: account, synced: synced) as CFDictionary)
    }
}

/// Patch M5 P1 (SPEC §2.6): the app's own Keychain access group (`<team>.app.aster.pocket`), read once from a probe
/// item that lands in the default group, then cached. nil until it can be read (before the first unlock since boot,
/// or a Keychain error); callers then leave the group unpinned for that call, which is today's default group.
enum KeychainAccessGroup {
    private static let probeService = "app.aster.pocket.keychain-probe"
    private static let probeAccount = "probe.v1"
    private static let cache = Cache()

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var group: String?
    }

    static func appOnly() -> String? {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        if let group = cache.group { return group }
        guard let probe = readProbeGroup(), let group = KeychainGroupRule.appGroup(fromProbeGroup: probe) else { return nil }
        cache.group = group
        return group
    }

    private static func readProbeGroup() -> String? {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: probeService,
                                   kSecAttrAccount as String: probeAccount,
                                   kSecAttrSynchronizable as String: kCFBooleanFalse as Any]
        var query = base
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = Data("p".utf8)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecReturnAttributes as String] = true
            status = SecItemAdd(add as CFDictionary, &result)
        }
        guard status == errSecSuccess, let attributes = result as? [String: Any] else { return nil }
        return attributes[kSecAttrAccessGroup as String] as? String
    }
}
