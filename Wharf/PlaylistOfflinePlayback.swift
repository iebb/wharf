import Foundation
import Observation

/// The index is only a candidate. Both Cached Music and playlist playback
/// must verify the leased bytes and the device owner before opening an asset.
@MainActor
struct VerifiedMusicLease {
    let connection: UUID
    let lease: OfflinePlaybackLease
    private let store: OfflinePlaybackStore

    var scope: String { lease.entry.scope }
    var retired: Bool { !store.entries.contains { $0.id == lease.id } }

    // A play may update lastPlayedAt mid-verification. Pin immutable identity,
    // not index metadata, and refuse to bless a new digest at the same ID.
    private static func samePayload(_ a: OfflinePlaybackEntry, _ b: OfflinePlaybackEntry) -> Bool {
        a.id == b.id && a.scope == b.scope && a.revision == b.revision && a.byteCount == b.byteCount
            && a.name == b.name && a.mediaKind == b.mediaKind && a.musicInfo?.sourceVersion == b.musicInfo?.sourceVersion
    }

    func matches(_ entry: OfflinePlaybackEntry?) -> Bool {
        guard let entry else { return false }
        return Self.samePayload(entry, lease.entry)
    }

    static func acquire(_ id: UUID, in model: AppModel, matching candidate: OfflinePlaybackEntry? = nil,
                        whileCurrent: @MainActor () -> Bool) async throws -> Self {
        try Task.checkCancellation()
        model.reconcileCachedMusic()
        guard whileCurrent() else { throw OfflinePlaybackStoreError.cancelled }
        guard let entry = model.cachedMusicEntries.first(where: { $0.id == id }),
              candidate.map({ samePayload($0, entry) }) ?? true else {
            throw OfflinePlaybackStoreError.notCached
        }
        let store = model.offlinePlayback
        let lease = try store.acquire(id)
        guard lease.entry == entry else { throw OfflinePlaybackStoreError.notCached }
        let url = try lease.validatedURL()
        let valid = await MusicPayload.matches(url: url, size: entry.byteCount, digest: entry.revision)
        try Task.checkCancellation()
        guard whileCurrent() else { throw OfflinePlaybackStoreError.cancelled }
        model.reconcileCachedMusic()
        guard whileCurrent(), model.offlinePlayback === store,
              let owner = model.musicConnection(for: entry.scope),
              model.cachedMusicEntries.contains(where: { samePayload($0, entry) }) else {
            throw OfflinePlaybackStoreError.notCached
        }
        guard valid else {
            store.remove(id)
            throw OfflinePlaybackStoreError.notCached
        }
        _ = try lease.validatedURL()
        return Self(connection: owner, lease: lease, store: store)
    }

    /// Clear/Off can retire the index while this play is pinned. Unlike a
    /// fresh open, resuming it needs the original authorization, not the row.
    func permits(_ song: PlaylistQueueEntry, in model: AppModel) -> Bool {
        guard let login = song.login, login.connection == connection,
              login == model.telegramBrowseSession(song.file.location), song.track.isCurrent(in: model),
              model.offlinePlayback === store, let owner = model.musicOwner(connection) else { return false }
        return scope.hasPrefix(owner)
    }
}

extension PlaybackController {
    /// A removal *after* the player reached EOF or failed must also drop the
    /// pin. A stale observation cannot close the next occurrence of this song.
    func watchMusicRemoval(for id: UUID) {
        guard itemID == id, let cachedMusic else { return }
        let retired = withObservationTracking {
            cachedMusic.retired
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.watchMusicRemoval(for: id) }
        }
        guard retired else { return }
        retireCachedMetadata(for: cachedMusic.lease.id)
        if lyricsAtEnd { close() }
        else if case .failed = phase { close() }
    }
}
