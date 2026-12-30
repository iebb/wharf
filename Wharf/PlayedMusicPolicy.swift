import Foundation
import CryptoKit
import Darwin
import Security
import UIKit
import WharfTelegram

enum PlayedMusicPolicy {
    /// The fixture pilot has its own library. Production Telegram saves
    /// share a separate, permission-checked exporter, not the WebDAV pilot.
    static var manualAvailable: Bool { !OfflinePlaybackPilot.enabled }

    /// Experimental WebDAV stream capture only. Keep out of distribution.
    static var available: Bool {
        #if DEBUG || WHARF_VERIFY_PLAYED_MUSIC
        !OfflinePlaybackPilot.enabled
        #else
        false
        #endif
    }

    static let headroom: Int64 = 256_000_000
    static let scopePrefix = "music1-"

    static func accepts(_ file: FileRef, _ spec: EngineSpec) -> Bool {
        guard case .connection = file.location, file.handle == nil,
              spec.kind == "webdav", !spec.guest, !spec.user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let url = URLComponents(string: spec.url),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              let size = file.size, size > 0, size <= 8_000_000_000,
              ["flac", "m4a", "mp3"].contains((file.name as NSString).pathExtension.lowercased()),
              !file.name.contains("/"), !file.name.contains("\\"), !file.name.isEmpty else { return false }
        return !file.directory.split(separator: "/").contains { $0 == ".." || $0 == "." }
    }

    // Length-prefix the exact UTF-8 fields (no case, path or Unicode folding).
    static func fingerprint(_ values: [String]) -> String {
        var h = SHA256()
        for value in values {
            h.update(data: Data("\(value.utf8.count):".utf8))
            h.update(data: Data(value.utf8))
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func ownerPrefix(connection: Connection, generation: UUID) -> String {
        // Preserve the original WebDAV namespace on upgrade. A Telegram
        // login is identified by its account, not its public display names.
        let owner = connection.service == .telegram
            ? fingerprint(["telegram", connection.id.uuidString, generation.uuidString, connection.user])
            : fingerprint([connection.id.uuidString, generation.uuidString, connection.address,
                           connection.user, connection.startFolder, connection.port.map(String.init) ?? ""])
        return scopePrefix + String(owner.prefix(48)) + "-"
    }

    /// A locally learned no-forwards flag applies to every topic in just
    /// this peer, even after relaunch. Neither ID nor access hash is stored.
    static func telegramPeerPrefix(owner: String, peer: TelegramPeer) -> String {
        owner + String(fingerprint(["peer", owner, peer.kind.rawValue, String(peer.id)]).prefix(24)) + "-"
    }

    static func telegramScope(owner: String, peer: TelegramPeer, recording: String) -> String {
        let prefix = telegramPeerPrefix(owner: owner, peer: peer)
        return prefix + String(fingerprint([prefix, recording]).prefix(40))
    }

    // A topic and its parent can list the same message. Protection covers
    // every document and rendition, even after the message has been edited.
    static func telegramMessagePrefix(owner: String, media: TelegramMediaID) -> String {
        let prefix = telegramPeerPrefix(owner: owner, peer: media.folder.peer)
        return prefix + String(fingerprint(["message", prefix, String(media.messageID)]).prefix(22)) + "-"
    }

    static func telegramScope(owner: String, media: TelegramMediaID, revision: String) -> String {
        // 56 owner + 25 peer + 23 message + 24 rendition = 128 ASCII bytes.
        let prefix = telegramMessagePrefix(owner: owner, media: media)
        return prefix + String(fingerprint([prefix, media.attachment, revision]).prefix(24))
    }

    static func scope(owner: String, file: FileRef) -> String {
        owner + fingerprint([file.directory, file.openPath])
    }
}

/// Cache-local authorization generation, not a credential. A missing token
/// means old snapshots belong to nobody. Remove it *before* replacing a
/// credential, including edits where the connection's UUID does not change.
@MainActor
final class MusicCacheOwners {
    private let parent: URL
    private var known: [UUID: (token: UUID, telegramUser: String?)] = [:]
    private let revocations: URL
    private var blocked: Set<UUID> = []
    private(set) var unavailable: Set<UUID> = []
    private let telegramOwner: @MainActor (Connection) throws -> Int64?

    init(parent: URL = .cachesDirectory, revocations: URL? = nil,
         telegramOwner: @escaping @MainActor (Connection) throws -> Int64? = MusicCacheOwners.deviceOwner) {
        self.parent = parent
        self.revocations = revocations ?? parent
        self.telegramOwner = telegramOwner
    }

    /// Read only the account ID from WharfTelegram's local SessionKeychain
    /// snapshot. Never construct a provider, fetch credentials or read a DC
    /// key. A missing, unreadable or changed snapshot cannot authorize a
    /// disconnected replay, even if the app quit before a revocation callback.
    private static func deviceOwner(_ connection: Connection) throws -> Int64? {
        struct Snapshot: Decodable {
            struct Account: Decodable { let userID: Int64 }
            let account: Account
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ad.neko.wharf.telegram",
            kSecAttrAccount as String: connection.id.uuidString + ".state",
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound, UIApplication.shared.isProtectedDataAvailable { return nil }
        // Protected data may not yet be available at process startup. Mask
        // the owner until a later foreground reconciliation; do not purge.
        guard status == errSecSuccess, let data = result as? Data else {
            throw OfflinePlaybackStoreError.storageUnavailable
        }
        return try? JSONDecoder().decode(Snapshot.self, from: data).account.userID
    }

    private func tokenURL(_ id: UUID) -> URL {
        parent.appendingPathComponent("wharf-music-owner-" + id.uuidString)
    }

    // If unlink fails, record the withdrawal separately from purgeable
    // caches. Even a readable old token cannot authorize a later launch.
    private func revocationURL(_ id: UUID) -> URL {
        revocations.appendingPathComponent("wharf-music-revoked-" + id.uuidString)
    }

    func generation(_ id: UUID, create: Bool = false, refresh: Bool = false, telegram: Connection? = nil) -> UUID? {
        unavailable.remove(id)
        guard !blocked.contains(id) else { return nil }
        if !refresh, !create, let saved = known[id], saved.telegramUser == telegram?.user { return saved.token }
        let file = tokenURL(id)
        known[id] = nil
        var info = stat()
        let exists = lstat(file.path, &info) == 0
        if !exists, errno != ENOENT { unavailable.insert(id); return nil }
        guard exists || create else { return nil }
        var marker = stat()
        guard lstat(revocationURL(id).path, &marker) != 0 else { return nil }
        guard errno == ENOENT else { unavailable.insert(id); return nil }
        if let telegram {
            let owner: Int64?
            do { owner = try telegramOwner(telegram) }
            catch { unavailable.insert(id); return nil }
            guard let owner, owner > 0, String(owner) == telegram.user else {
                try? revoke(id)
                return nil
            }
        }
        let token: UUID
        if exists {
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1,
                  info.st_size == 36 else { return nil }
            guard let data = try? Data(contentsOf: file) else { unavailable.insert(id); return nil }
            guard let value = UUID(uuidString: String(decoding: data, as: UTF8.self)) else { return nil }
            token = value
        } else {
            token = UUID()
            do {
                try Data(token.uuidString.utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch { return nil }
        }
        known[id] = (token, telegram?.user)
        return token
    }

    func revoke(_ id: UUID) throws {
        known[id] = nil
        unavailable.remove(id)
        let marker = revocationURL(id)
        guard unlink(tokenURL(id).path) == 0 || errno == ENOENT else {
            blocked.insert(id)
            try Data().write(to: marker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            throw OfflinePlaybackStoreError.storageUnavailable
        }
        guard unlink(marker.path) == 0 || errno == ENOENT else {
            blocked.insert(id)
            throw OfflinePlaybackStoreError.storageUnavailable
        }
        blocked.remove(id)
    }
}

extension AppModel {
    func musicConnection(for scope: String) -> UUID? {
        connections.first { connection in
            guard let prefix = musicOwner(connection.id) else { return false }
            return scope.hasPrefix(prefix)
        }?.id
    }

    func musicOwner(_ id: UUID, create: Bool = false, refresh: Bool = false) -> String? {
        let matches = connections.filter { $0.id == id }
        guard matches.count == 1, let connection = matches.first else { return nil }
        switch connection.service {
        case .telegram:
            guard PlayedMusicPolicy.manualAvailable, !connection.guest,
                  telegramBrowseSession(.connection(id))?.ownerID != nil else { return nil }
        case .webdav: break
        default: return nil
        }
        guard let generation = musicOwners.generation(id, create: create, refresh: refresh,
            telegram: connection.service == .telegram ? connection : nil) else {
            if create || refresh { musicViewer?.revokeMusicOwner(id) }
            return nil
        }
        return PlayedMusicPolicy.ownerPrefix(connection: connection, generation: generation)
    }

    var cachedMusicEntries: [OfflinePlaybackEntry] { cachedMusicSnapshot.entries }

    /// Changing a login resets the search, but removing its last track must
    /// not erase a filter while other authorized copies are still visible.
    var cachedMusicSnapshot: (owners: Set<String>, entries: [OfflinePlaybackEntry]) {
        guard PlayedMusicPolicy.manualAvailable, offlinePlayback.limitBytes > 0 else { return ([], []) }
        let owners = Set(connections.compactMap { musicOwner($0.id) })
        let entries = offlinePlayback.entries.filter { entry in
            entry.mediaKind == .audio && owners.contains(where: { entry.scope.hasPrefix($0) })
        }
        return (owners, entries)
    }

    func hasCachedMusic(for id: UUID) -> Bool {
        guard PlayedMusicPolicy.manualAvailable, let owner = musicOwner(id) else { return false }
        return offlinePlayback.entries.contains { $0.scope.hasPrefix(owner) }
    }

    func reconcileCachedMusic() {
        reconcileCachedMusic(afterLoginRevocation: false)
    }

    private func reconcileCachedMusic(afterLoginRevocation: Bool) {
        guard PlayedMusicPolicy.manualAvailable else { return }
        refreshPlaybackStoreIfLoaded()
        let owners = Set(connections.compactMap { musicOwner($0.id, refresh: true) })
        musicViewer?.checkMusicAuthorization(owners)
        musicCapture?.checkAuthorization(owners)
        // Without an owner token we cannot distinguish this owner's rows
        // from genuine orphans. Hide them, retry pruning after unlock.
        guard !musicOwnerRestoreDeferred, musicOwners.unavailable.isDisjoint(with: connections.map(\.id)) else { return }
        let retired = offlinePlayback.entries.filter { entry in
            entry.scope.hasPrefix(PlayedMusicPolicy.scopePrefix) && !owners.contains(where: { entry.scope.hasPrefix($0) })
        }
        offlinePlayback.removeEntries(Set(retired.map(\.id)), afterLoginRevocation: afterLoginRevocation)
    }

    func revokeTelegramMusic(_ id: UUID, peer: TelegramPeer) {
        guard let owner = musicOwner(id) else { return }
        revokeTelegramMusic(id, matching: PlayedMusicPolicy.telegramPeerPrefix(owner: owner, peer: peer))
    }

    func revokeTelegramMessage(_ id: UUID, media: TelegramMediaID) {
        guard let owner = musicOwner(id) else { return }
        revokeTelegramMusic(id, matching: PlayedMusicPolicy.telegramMessagePrefix(owner: owner, media: media))
    }

    private func revokeTelegramMusic(_ id: UUID, matching prefix: String) {
        automaticTelegramWriter?.revoke(id, matching: prefix)
        localPlaylists.musicCache.revoke(id, matching: prefix)
        if let stage = telegramMusicStage, stage.scope.hasPrefix(prefix) {
            offlinePlayback.cancel(stage.id)
        }
        musicViewer?.revokeMusicOwner(id, matching: prefix)
        let retired = offlinePlayback.entries.filter { $0.scope.hasPrefix(prefix) }
        offlinePlayback.removeEntries(Set(retired.map(\.id)))
    }

    func invalidateCachedMusic(_ id: UUID) throws {
        // The connection may already have changed or be masked. Revoke by
        // ID, then prune unowned scopes rather than resolving the new login.
        automaticTelegramWriter?.revoke(id)
        localPlaylists.musicCache.revoke(id)
        if musicCapture?.connection == id { musicCapture?.stop() }
        musicViewer?.revokeMusicOwner(id)
        let hadToken = musicOwners.generation(id, refresh: true) != nil
        defer { if hadToken { reconcileCachedMusic(afterLoginRevocation: telegramCache.closing.contains(id)) } }
        try musicOwners.revoke(id)
    }
}
