// Derived from Telisten, Copyright (c) 2026 Kitta Ltd, BSD-3-Clause.
// See LICENSE-Telisten. Session values never leave the device Keychain.
import Foundation
import Security
import NIOMTProtoEncryption

final class SessionKeychain: @unchecked Sendable {
    struct Snapshot: Codable {
        var primaryDC: Int32 = 2
        var account: TelegramAccount?
    }
    private struct Session: Codable {
        var authKey: Data
        var serverSalt: Int64
        var expiresAt: Int32
    }
    let config: TelegramSessionStore
    private let lock = NSLock()
    private var generation: UInt64 = 0
    init(_ config: TelegramSessionStore) { self.config = config }

    func epoch() -> UInt64 { lock.withLock { generation } }
    func query(_ key: String) -> [String: Any] {
        var value: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: config.keychainService,
            kSecAttrAccount as String: "\(config.connectionID).\(key)",
            kSecAttrSynchronizable as String: false
        ]
        if let group = config.accessGroup { value[kSecAttrAccessGroup as String] = group }
        return value
    }
    private func load<T: Decodable>(_ key: String, as: T.Type) -> T? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    private func save<T: Encodable>(_ value: T, key: String) throws {
        let data = try JSONEncoder().encode(value)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let q = query(key)
        let status = SecItemUpdate(q as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = q
            item.merge(attributes) { _, new in new }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw TelegramError.sessionPersistenceFailed }
        } else if status != errSecSuccess { throw TelegramError.sessionPersistenceFailed }
    }
    func snapshot() -> Snapshot { lock.withLock { load("state", as: Snapshot.self) ?? Snapshot() } }
    func saveSnapshot(_ state: Snapshot) throws { try lock.withLock { try save(state, key: "state") } }
    func session(_ dc: Int32) -> MTProtoStoredSession? {
        lock.withLock {
            guard let v = load("dc.\(dc)", as: Session.self), v.authKey.count == 256 else { return nil }
            return MTProtoStoredSession(authKey: v.authKey, serverSalt: v.serverSalt, expiresAt: v.expiresAt)
        }
    }
    func saveSession(_ keys: MTProtoSessionKeys, dc: Int32, epoch: UInt64) {
        lock.withLock {
            guard epoch == generation else { return }
            try? save(Session(authKey: keys.authKey, serverSalt: keys.serverSalt, expiresAt: keys.expiresAt), key: "dc.\(dc)")
        }
    }
    /// Invalidates callbacks BEFORE removing keys, so an in-flight handshake
    /// cannot recreate a signed-out session.
    func clear() throws {
        try lock.withLock {
            generation &+= 1
            for key in ["state"] + (-5...5).map({ "dc.\($0)" }) {
                let status = SecItemDelete(query(key) as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else { throw TelegramError.sessionPersistenceFailed }
            }
        }
    }
}
