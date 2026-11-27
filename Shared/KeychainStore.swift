import Foundation
import Security

/// Connection secrets. New items go to the keychain group Wharf shares with
/// Save to Wharf; reads search every group this process can use, so items
/// saved before the group existed are still found (and moved by `share`).
enum KeychainStore {
    private static let service = "ad.neko.wharf"

    /// "$(AppIdentifierPrefix)ad.neko.wharf.shared" from Info.plist; nil when
    /// the build has no keychain group (then the default group is used).
    static var sharedGroup: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "WharfKeychainGroup") as? String,
              !value.isEmpty, !value.contains("$(") else { return nil }
        return value
    }

    static func set(_ value: String, account: String) throws {
        if value.isEmpty { delete(account: account); return }
        // One copy only: drop it from every group, then add it to the shared one.
        delete(account: account)
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if let sharedGroup {
            item[kSecAttrAccessGroup as String] = sharedGroup
            let status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecSuccess { return }
            // A build without the group entitlement keeps the default group.
            guard status == errSecMissingEntitlement else { throw KeychainError(status: status) }
            item.removeValue(forKey: kSecAttrAccessGroup as String)
        }
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Whether the item is in the shared group, where Save to Wharf reads it.
    static func isShared(account: String) -> Bool {
        guard let sharedGroup else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: sharedGroup,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    /// Moves an item saved before the shared group existed into it. Returns
    /// whether Save to Wharf can now read it.
    @discardableResult
    static func share(account: String) -> Bool {
        if isShared(account: account) { return true }
        guard let value = get(account: account) else { return false }
        try? set(value, account: account)
        return isShared(account: account)
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func accessKeyAccount(_ id: UUID) -> String { "access-key.\(id.uuidString)" }
    static func passwordAccount(_ id: UUID) -> String { "password.\(id.uuidString)" }
    static func keyAccount(_ id: UUID) -> String { "key.\(id.uuidString)" }
    static func passphraseAccount(_ id: UUID) -> String { "passphrase.\(id.uuidString)" }

    static func accounts(_ id: UUID) -> [String] {
        [accessKeyAccount(id), passwordAccount(id), keyAccount(id), passphraseAccount(id)]
    }
}

struct KeychainError: Error {
    var status: OSStatus
}
