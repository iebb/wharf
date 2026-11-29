import Foundation
import Security

/// App-only IMAP credentials. Do not read or migrate these through KeychainStore.
enum EmailCredentials {
    enum Failure: Error {
        case privateGroupUnavailable
        case keychain(OSStatus)
    }

    private static let service = "ad.neko.wharf.email-attachments"

    private static func query(for id: UUID) -> [String: Any]? {
        let bundle = Bundle.main
        guard let bundleID = bundle.bundleIdentifier,
              let group = bundle.object(forInfoDictionaryKey: "WharfPrivateKeychainGroup") as? String,
              !group.contains("$("), group.hasSuffix(".\(bundleID)"),
              group != (bundle.object(forInfoDictionaryKey: "WharfAppGroup") as? String),
              group != (bundle.object(forInfoDictionaryKey: "WharfKeychainGroup") as? String) else { return nil }
        // Apple's group ordering permits a shared Keychain group to become the
        // default. Always address the app ID explicitly; never retry unscoped.
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
            kSecAttrAccessGroup as String: group,
            kSecAttrSynchronizable as String: false,
        ]
    }

    static func password(for id: UUID) -> String? {
        guard var query = query(for: id) else { return nil }
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ password: String, for id: UUID) throws(Failure) {
        guard let query = query(for: id) else { throw .privateGroupUnavailable }
        let values: [String: Any] = [
            kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        // Update in place so a failed edit does not remove the old credential.
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let item = query.merging(values) { _, value in value }
            status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
            }
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    @discardableResult
    static func delete(_ id: UUID) -> Result<Void, Failure> {
        guard let query = query(for: id) else { return .failure(.privateGroupUnavailable) }
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound ? .success(()) : .failure(.keychain(status))
    }
}
