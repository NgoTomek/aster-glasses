// DeviceTokenStore: Keychain storage for the aster-api device token. Owner: G3.
//
// Contract (INTERFACES.md "Aster"):
// - One generic-password item, service "app.aster.pocket.device", account
//   "default", accessibility kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
//   (readable while the phone is locked after first unlock; never synced).
// - The token is never logged. ProbeLog may record only `deviceId` and expiry.
// - Persistent pairing (BIG_ROUND_PLAN D5, requirement 5; owner G this round): the phone
//   stores NO expiry. A pairing is valid until it is revoked (web companion Disconnect, or this
//   phone's Forget pairing / a new pairing, which call the device-scoped `POST /api/device/unpair`
//   best effort; offline, the server copy lives on until the web companion disconnects it or it
//   is unused for 30 days) or unused for 30 days (the server's rolling inactivity expiry). Only a server
//   `401 device_disconnected` (AsterAPIError.requiresRepair) makes the phone say "Pair again".
//   Items written by older builds (24 h pairing) decode unchanged: no expiry was ever stored,
//   it was computed from `pairedAt`, and that computation is gone.

import Foundation
import Security

struct StoredDevice: Codable, Sendable, Equatable {
    let deviceToken: String
    let deviceId: String
    let sessionId: String
    let assistant: Bool
    let pairedAt: Date
    /// Base URL the token was issued by (tokens are not valid on another server).
    let baseURL: String

    /// Always false: the phone keeps no expiry (D5). Kept so existing callers compile; the
    /// server is the only authority on whether a pairing still works.
    func isExpired(now: Date = Date()) -> Bool { false }
}

enum DeviceTokenStoreError: Error, Sendable {
    case keychain(OSStatus)
    case encoding
}

final class DeviceTokenStore: Sendable {
    let service: String
    let account: String

    init(service: String = "app.aster.pocket.device", account: String = "default") {
        self.service = service
        self.account = account
    }

    /// Returns the stored device, or nil if none / unreadable.
    func load() -> StoredDevice? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(StoredDevice.self, from: data)
    }

    /// Replaces the stored device.
    func save(_ device: StoredDevice) throws {
        guard let data = try? JSONEncoder().encode(device) else { throw DeviceTokenStoreError.encoding }
        SecItemDelete(baseQuery() as CFDictionary)
        var attributes = baseQuery()
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw DeviceTokenStoreError.keychain(status) }
    }

    /// Deletes the stored device (logout / server said 401 device expired).
    func clear() {
        SecItemDelete(baseQuery() as CFDictionary)
    }

    private func baseQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
}
