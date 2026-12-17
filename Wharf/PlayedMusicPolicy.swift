import Foundation
import CryptoKit
import Darwin

/// The real stream path can be exercised in a development build without the
/// manual fixture account. Keep it out of distribution until the offline
/// relaunch, replacement, storage and playback cost checks have passed.
enum PlayedMusicPolicy {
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
        let owner = fingerprint([connection.id.uuidString, generation.uuidString, connection.address,
                                 connection.user, connection.startFolder, connection.port.map(String.init) ?? ""])
        return scopePrefix + String(owner.prefix(48)) + "-"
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
    private var known: [UUID: UUID] = [:]

    init(parent: URL = .cachesDirectory) { self.parent = parent }

    private func tokenURL(_ id: UUID) -> URL {
        parent.appendingPathComponent("wharf-music-owner-" + id.uuidString)
    }

    func generation(_ id: UUID, create: Bool = false, refresh: Bool = false) -> UUID? {
        if !refresh, let saved = known[id] { return saved }
        let file = tokenURL(id)
        known[id] = nil
        var info = stat()
        if lstat(file.path, &info) == 0 {
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1,
                  info.st_size == 36, let data = try? Data(contentsOf: file),
                  let value = UUID(uuidString: String(decoding: data, as: UTF8.self)) else { return nil }
            known[id] = value
            return value
        }
        guard errno == ENOENT, create else { return nil }
        let value = UUID()
        do {
            try Data(value.uuidString.utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            known[id] = value
            return value
        } catch { return nil }
    }

    func revoke(_ id: UUID) throws {
        known[id] = nil
        guard unlink(tokenURL(id).path) == 0 || errno == ENOENT else {
            throw OfflinePlaybackStoreError.storageUnavailable
        }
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
        guard let connection = connections.first(where: { $0.id == id && $0.service == .webdav }),
              let generation = musicOwners.generation(id, create: create, refresh: refresh) else { return nil }
        return PlayedMusicPolicy.ownerPrefix(connection: connection, generation: generation)
    }

    var cachedMusicEntries: [OfflinePlaybackEntry] {
        guard PlayedMusicPolicy.available, offlinePlayback.limitBytes > 0 else { return [] }
        let owners = Set(connections.compactMap { musicOwner($0.id) })
        return offlinePlayback.entries.filter { entry in
            entry.mediaKind == .audio && owners.contains(where: { entry.scope.hasPrefix($0) })
        }
    }

    func hasCachedMusic(for id: UUID) -> Bool {
        guard PlayedMusicPolicy.available, let owner = musicOwner(id) else { return false }
        return offlinePlayback.entries.contains { $0.scope.hasPrefix(owner) }
    }

    func reconcileCachedMusic() {
        guard PlayedMusicPolicy.available else { return }
        refreshPlaybackStoreIfLoaded()
        let owners = Set(connections.compactMap { musicOwner($0.id, refresh: true) })
        musicViewer?.checkMusicAuthorization(owners)
        musicCapture?.checkAuthorization(owners)
        let retired = offlinePlayback.entries.filter { entry in
            entry.scope.hasPrefix(PlayedMusicPolicy.scopePrefix) && !owners.contains(where: { entry.scope.hasPrefix($0) })
        }
        offlinePlayback.removeEntries(Set(retired.map(\.id)))
    }

    func invalidateCachedMusic(_ id: UUID) throws {
        let owner = musicOwner(id, refresh: true)
        if musicCapture?.connection == id { musicCapture?.stop() }
        try musicOwners.revoke(id)
        musicViewer?.revokeMusicOwner(id)
        guard let owner else { return }
        offlinePlayback.removeEntries(Set(offlinePlayback.entries.filter { $0.scope.hasPrefix(owner) }.map(\.id)))
    }
}
