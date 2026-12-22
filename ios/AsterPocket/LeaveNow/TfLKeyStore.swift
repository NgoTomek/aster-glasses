// Wave 2 leave-now L13 (docs/wave2/leave-now-design.md §6.11, §13 item 5; plan L13 and its Keychain correction;
// memory-import-m5 SPEC §2.6): the optional free TfL key. App-only (Security).
//
// Anonymous TfL allows 50 requests a minute; a free key from the TfL API portal allows 500. Leave-now stays anonymous
// unless the founder pastes a key into Developer › Leave-now (L11's secure field; founder decision LN-7, default "not now").
// It is one Keychain item: service `app.aster.pocket.tfl`, `AfterFirstUnlockThisDeviceOnly` (TfL is asked with the phone
// locked in a pocket), never synchronizable, pinned to the app-only access group like the memory and inbox keys, because
// the full build also carries the inbox App Group (M5EntitlementsTests; TfLKeyStoreTests pins this file the same way).
// TfLClient reads it for each request and TfLWire puts it in the URL as app_key; it is never logged, printed or sent
// anywhere else. Nothing here is hardware-verified.

import Foundation
import Security

final class TfLKeyStore: @unchecked Sendable {
    static let service = "app.aster.pocket.tfl"
    private static let account = "tfl.app-key.v1"

    init() {}

    /// The key, checked as TfLWire sends it, or nil: none saved, before the first unlock since boot, or a Keychain error
    /// (TfL is then asked anonymously).
    func load() -> String? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return TfLWire.appKey(String(decoding: data, as: UTF8.self))
    }

    /// Saves the key as pasted, trimmed; a blank one removes it. False when it is malformed (nothing changes) or the
    /// Keychain refused it.
    @discardableResult
    func save(_ raw: String) -> Bool {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return clear() }
        guard let key = TfLWire.appKey(raw) else { return false }
        clear()
        var query = baseQuery()
        query[kSecValueData as String] = Data(key.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    /// Removes the key: TfL is anonymous again. True when no key is left.
    @discardableResult
    func clear() -> Bool {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private func baseQuery() -> [String: Any] {
        KeychainGroupRule.pinned([kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: Self.service,
                                  kSecAttrAccount as String: Self.account,
                                  kSecAttrSynchronizable as String: kCFBooleanFalse as Any],
                                 group: KeychainAccessGroup.appOnly())
    }
}
