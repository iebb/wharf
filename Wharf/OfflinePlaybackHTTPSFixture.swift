#if DEBUG && targetEnvironment(simulator) && WHARF_OFFLINE_HTTPS_QA && !WHARF_SHARE_EXTENSION
import Foundation
import Security

/// App-only launch input, independent of the fixture host and ordinary connections.
enum OfflinePlaybackHTTPSFixture {
    struct Catalog: Decodable, Sendable {
        let origin: String
        let files: [OfflinePlaybackPilot.Fixture]

        static func parse(_ raw: String?) -> Self? {
            guard let raw, raw.utf8.count <= 8_192,
                  let catalog = try? JSONDecoder().decode(Self.self, from: Data(raw.utf8)),
                  OfflinePlaybackHTTPSFixture.isExactOrigin(catalog.origin), catalog.files.count == 2,
                  Set(catalog.files.map(\.sha256)).count == 2,
                  catalog.files.filter({ OfflinePlaybackPilot.mediaKind($0.path) == .audio }).count == 1,
                  catalog.files.filter({ OfflinePlaybackPilot.mediaKind($0.path) == .video }).count == 1,
                  catalog.files.allSatisfy({
                      OfflinePlaybackPilot.safePath($0.path) && (1...8_000_000_000).contains($0.bytes) &&
                      $0.sha256.utf8.count == 64 && $0.sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                  }) else { return nil }
            return catalog
        }
    }

    static let fillLaunch = OfflinePlaybackPilot.enabled && ProcessInfo.processInfo.environment["WHARF_OFFLINE_PLAYBACK_HTTPS"] == "1"
    static let catalog = fillLaunch ? Catalog.parse(ProcessInfo.processInfo.environment["WHARF_OFFLINE_PLAYBACK_HTTPS_CATALOG"]) : nil

    private static func isExactOrigin(_ raw: String) -> Bool {
        let prefix = "https://127.0.0.1:"
        guard raw.hasPrefix(prefix), raw.utf8.count <= prefix.utf8.count + 5,
              let port = UInt16(raw.dropFirst(prefix.count)), port != 0 else { return false }
        return raw == "\(prefix)\(port)"
    }
}

/// QA setup uses these functions in the app process. Default app access group,
/// no shared-group selection, no synchronizing account or Connection record.
enum OfflinePlaybackHTTPSCredential {
    private static let service = "ad.neko.wharf.qa.offline-https"
    private static let account = "wharf-fixture"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    static func valid(_ password: String) -> Bool {
        (1...128).contains(password.utf8.count) && password.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func set(_ password: String) throws {
        guard OfflinePlaybackHTTPSFixture.catalog != nil, valid(password) else {
            throw KeychainError(status: errSecParam)
        }
        try remove()
        var item = query
        item[kSecValueData as String] = Data(password.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    /// Presence-only cutoff proof for the fill-process harness. No secret is returned.
    static func isPresent() throws -> Bool {
        guard OfflinePlaybackHTTPSFixture.catalog != nil else { throw KeychainError(status: errSecParam) }
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        switch status {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: throw KeychainError(status: status)
        }
    }

    /// The fill caller may perform one lookup after reservation.
    static func read() -> String? {
        guard OfflinePlaybackHTTPSFixture.catalog != nil else { return nil }
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let password = String(data: data, encoding: .utf8), valid(password) else { return nil }
        return password
    }
}
#endif
