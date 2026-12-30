import Foundation
import Observation
import SwiftUI

enum LocalPlaylistError: LocalizedError, Equatable {
    case invalidName, duplicateName, duplicateTrack, playlistUnavailable, unavailable, changed, offline, saveFailed, loadFailed

    var errorDescription: String? {
        switch self {
        case .invalidName: String(localized: "Enter a playlist name.")
        case .duplicateName: String(localized: "A playlist with this name already exists. Choose a different name.")
        case .duplicateTrack: String(localized: "Already Added")
        case .playlistUnavailable: String(localized: "Choose another playlist or create a new one.")
        case .unavailable: String(localized: "Try again later or choose another track.")
        case .changed: String(localized: "Open the current version from its folder.")
        case .offline: String(localized: "Connect to the internet and try again.")
        case .saveFailed: String(localized: "Try again.")
        case .loadFailed: String(localized: "Couldn’t Load Playlists")
        }
    }
}

@MainActor @Observable
final class LocalPlaylistStore {
    private(set) var playlists: [LocalPlaylist] = []
    private(set) var isRestoring = true
    private(set) var isSaving = false
    private(set) var loadFailed = false
    let musicCache: PlaylistMusicCache

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var restore: Task<Void, Never>?
    @ObservationIgnored private var retirements: [UUID: UUID] = [:]
    // Never trust a saved display connection as proof of a live owner. A
    // fresh login and the device session are the only positive proofs.
    private var unverified = Set<UUID>()
    private var pendingPurge = Set<UUID>()
    private var hiddenLogins = Set<TelegramBrowseSession>()
    private var hiddenSongs: [TelegramBrowseSession: Set<String>] = [:]
    private let disk: PlaylistDisk
    private let io = DispatchQueue(label: "ad.neko.wharf.playlists", qos: .userInitiated)

    init(model: AppModel, support: URL) {
        self.model = model
        musicCache = PlaylistMusicCache(model: model)
        disk = PlaylistDisk(directory: support.appending(path: "LocalPlaylists", directoryHint: .isDirectory))
        model.offlinePlayback.playlistEntryIDs = { [weak self] store in self?.cachedEntryIDs(in: store) }
        load()
    }

    /// The playlist can be durable even if promotion of its cache index failed
    /// or never ran. Use the same exact recording proof as offline playback.
    private func cachedEntryIDs(in store: OfflinePlaybackStore) -> Set<UUID>? {
        guard let model, model.offlinePlayback === store, !model.musicOwnerRestoreDeferred,
              !isRestoring, !isSaving, !loadFailed, pendingPurge.isEmpty else { return nil }
        // Planning follows a fresh file reconciliation. Group by message, not
        // title, and check only that message's 24-byte rendition suffixes.
        let candidates = Dictionary(grouping: store.entries.filter(\.isAutomaticTelegram)) { String($0.scope.dropLast(24)) }
        var ids = Set<UUID>()
        for list in playlists {
            for track in list.tracks where track.isTelegram {
                guard let identity = track.cacheIdentity(in: model) else { return nil }
                for entry in candidates[identity.prefix] ?? [] where identity.matches(entry) { ids.insert(entry.id) }
            }
        }
        return ids
    }

    func retry() {
        if loadFailed && !isRestoring {
            for id in pendingPurge { retireTelegram(id) }
            if pendingPurge.isEmpty { load() }
        }
    }

    private func owner(_ connection: Connection, in model: AppModel) async -> Int64? {
        #if DEBUG
        if let checked = model.isolatedPlaylistOwner { return checked(connection) }
        #endif
        // authorizationState reads the offline session, not restoreSession.
        return await model.telegramAccount(connection)?.userID
    }

    private func load() {
        isRestoring = true
        loadFailed = false
        restore = Task { [weak self, retirements] in
            guard let self else { return }
            defer { self.isRestoring = false; self.restore = nil }
            do {
                let rows = try await self.perform { try $0.read() }
                // A missing owner is not proof of removal. Keep that row
                // masked; only an explicit owner change retires its records.
                if let model = self.model {
                    let changed = rows.flatMap(\.tracks).compactMap { $0.ownerChanged(in: model) ? $0.connection : nil }
                    for connection in Set(changed) { self.retireTelegram(connection) }
                }
                if let model = self.model {
                    let ids = Set(rows.flatMap { $0.tracks.compactMap(\.connection) })
                    for id in ids {
                        self.unverified.insert(id)
                        guard let connection = model.connections.first(where: { $0.id == id && $0.service == .telegram }),
                              let login = model.telegramBrowseSession(.connection(id)),
                              let owner = await self.owner(connection, in: model),
                              model.telegramBrowseSession(.connection(id)) == login,
                              login.ownerID == owner else { continue }
                        self.unverified.remove(id)
                    }
                }
                self.playlists = self.allowed(rows, since: retirements)
            } catch { self.loadFailed = true }
        }
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable (PlaylistDisk) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            io.async { [disk] in continuation.resume(with: Result { try operation(disk) }) }
        }
    }

    func waitForPersistence() async {
        await restore?.value
        await withCheckedContinuation { continuation in io.async { continuation.resume() } }
    }

    func hasTracks(from connection: UUID) -> Bool {
        playlists.contains { $0.tracks.contains { $0.connection == connection } }
    }

    /// A rejected login or attachment must not reveal its saved metadata.
    /// Do not infer account removal from a read failure or connectivity loss.
    func hide(_ entry: PlaylistQueueEntry, session: Bool) {
        guard let login = entry.login else { return }
        if session {
            hiddenLogins.insert(login)
            musicCache.revoke(login.connection)
        } else if let key = entry.track.recordingKey {
            hiddenSongs[login, default: []].insert(key)
            musicCache.forget(entry.track)
        }
    }

    func didSignIn(_ connection: UUID) { unverified.remove(connection) }

    func isHidden(_ track: LocalPlaylistTrack, login: TelegramBrowseSession) -> Bool {
        if unverified.contains(login.connection) || pendingPurge.contains(login.connection) || hiddenLogins.contains(login) { return true }
        guard let denied = hiddenSongs[login], let key = track.recordingKey else { return false }
        return denied.contains(key)
    }

    /// Suppress synchronously even during restore or Save. The disk operation
    /// runs after any already submitted write, including a first-track create.
    func retireTelegram(_ connection: UUID) {
        musicCache.revoke(connection)
        retirements[connection] = UUID()
        hiddenLogins = hiddenLogins.filter { $0.connection != connection }
        hiddenSongs = hiddenSongs.filter { $0.key.connection != connection }
        playlists = playlists.removingTelegram(connection)
        let revision = retirements[connection]
        pendingPurge.insert(connection)
        io.async { [self, disk] in
            let durable = disk.retireTelegram(connection)
            Task { @MainActor in
                guard self.retirements[connection] == revision else { return }
                if durable {
                    self.pendingPurge.remove(connection)
                    if self.loadFailed && self.pendingPurge.isEmpty && !self.isRestoring { self.load() }
                } else {
                    self.loadFailed = true
                }
            }
        }
    }

    private func allowed(_ rows: [LocalPlaylist], since stamp: [UUID: UUID]) -> [LocalPlaylist] {
        var result = rows
        for (id, revision) in retirements where stamp[id] != revision { result = result.removingTelegram(id) }
        return result
    }

    private func name(_ value: String, excluding id: UUID? = nil) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PlaylistDisk.validName(trimmed) else { throw LocalPlaylistError.invalidName }
        guard !playlists.contains(where: { $0.id != id && PlaylistDisk.key($0.name) == PlaylistDisk.key(trimmed) }) else {
            throw LocalPlaylistError.duplicateName
        }
        return trimmed
    }

    /// No optimistic publication. A failed edit leaves the draft and the
    /// last durable version intact. Only an account retirement may interrupt.
    private func update(adding track: LocalPlaylistTrack? = nil, _ change: (inout [LocalPlaylist], AppModel) throws -> Void) async throws {
        // Bind visible words and art to the selected rendition before the first
        // suspension. Do not reserve or transfer anything until the edit commits.
        let intent = track.flatMap { musicCache.prepare($0) }
        await restore?.value
        try Task.checkCancellation()
        guard let model, !loadFailed, pendingPurge.isEmpty else { throw LocalPlaylistError.loadFailed }
        guard !isSaving else { throw LocalPlaylistError.saveFailed }
        var draft = playlists
        try change(&draft, model)
        let rows = draft, stamp = retirements
        isSaving = true
        defer { isSaving = false }
        do { try await perform { try $0.write(rows) } }
        catch { throw LocalPlaylistError.saveFailed }
        playlists = allowed(rows, since: stamp)
        if rows != playlists { throw LocalPlaylistError.unavailable }
        if let intent, track?.isCurrent(in: model) == true { musicCache.enqueue(intent) }
    }

    @discardableResult
    func create(name value: String, adding track: LocalPlaylistTrack? = nil) async throws -> UUID {
        let id = UUID()
        try await update(adding: track) { rows, model in
            let name = try self.name(value)
            let tracks = try track.map { [try $0.saved(in: model)] } ?? []
            rows.insert(LocalPlaylist(id: id, name: name, tracks: tracks), at: 0)
        }
        return id
    }

    private func edit(_ id: UUID, adding track: LocalPlaylistTrack? = nil,
                      _ action: (inout LocalPlaylist, AppModel) throws -> Void) async throws {
        try await update(adding: track) { rows, model in
            guard let index = rows.firstIndex(where: { $0.id == id }) else { throw LocalPlaylistError.playlistUnavailable }
            try action(&rows[index], model)
        }
    }

    func add(_ track: LocalPlaylistTrack, to playlistID: UUID) async throws {
        try await edit(playlistID, adding: track) { list, model in
            let saved = try track.saved(in: model)
            guard !list.tracks.contains(where: { $0.hasSameSource(as: saved) }) else { throw LocalPlaylistError.duplicateTrack }
            list.tracks.append(saved)
        }
    }

    func rename(_ playlistID: UUID, to value: String) async throws {
        try await edit(playlistID) { list, _ in list.name = try self.name(value, excluding: playlistID) }
    }

    func remove(_ trackID: UUID, from playlistID: UUID) async throws {
        try await edit(playlistID) { list, _ in
            guard let index = list.tracks.firstIndex(where: { $0.id == trackID }) else { throw LocalPlaylistError.unavailable }
            list.tracks.remove(at: index)
        }
        musicCache.retainMemberships(in: playlists)
    }

    func move(in playlist: LocalPlaylist, from source: IndexSet, to destination: Int) async throws {
        try await edit(playlist.id) { list, _ in
            guard list == playlist, !source.isEmpty, source.allSatisfy(list.tracks.indices.contains),
                  (0...list.tracks.count).contains(destination) else { throw LocalPlaylistError.playlistUnavailable }
            list.tracks.move(fromOffsets: source, toOffset: destination)
        }
    }

    func delete(_ playlistID: UUID) async throws {
        try await update { rows, _ in
            guard let index = rows.firstIndex(where: { $0.id == playlistID }) else { throw LocalPlaylistError.playlistUnavailable }
            rows.remove(at: index)
        }
        musicCache.retainMemberships(in: playlists)
    }

    // MARK: Listing commands

    func canAdd(_ file: FileRef, version: LocalTransferVersion? = nil) -> Bool {
        guard let model else { return false }
        if let audio = file.audio {
            return LocalPlaylistTrack(id: file.id, telegram: file, audio: audio, model: model) != nil
        }
        guard let version, version.size > 0, version.size == file.size, let stamp = file.modTime,
              let listed = try? Date(stamp, strategy: .iso8601),
              listed.timeIntervalSince1970 == Double(version.modifiedSeconds) else { return false }
        return HistoryFile.kind(file) == .music && file.musicScope == nil
    }

    /// Check the version that supplied the row metadata, not just its label.
    func track(for file: FileRef, version: LocalTransferVersion? = nil, title: String? = nil,
               artist: String? = nil, duration: Double? = nil) -> LocalPlaylistTrack? {
        guard let model else { return nil }
        if let audio = file.audio {
            return LocalPlaylistTrack(id: file.id, telegram: file, audio: audio, model: model)
        }
        guard let version, canAdd(file, version: version),
              HistoryFile.version(file, root: model.localRoot) == version else { return nil }
        return LocalPlaylistTrack(id: file.id, local: file, version: version, title: title, artist: artist, duration: duration)
    }

    func cover(for track: LocalPlaylistTrack, playback: PlaybackController) async -> UIImage? {
        guard let model, track.isCurrent(in: model) else { return nil }
        if playback.playlistTrack?.hasSameSource(as: track) == true, let image = playback.artwork { return image }
        if track.isTelegram {
            if let thumbnail = track.cachedEntry(in: model)?.musicInfo?.thumbnail,
               let image = UIImage(data: thumbnail) { return image }
            guard let entry = track.resolve(in: model) else { return nil }
            return model.telegramCache.musicCovers.first { key, cached in
                key.session == entry.login && key.handle == entry.file.openPath && cached.binding.isCurrent()
                    && track.matchesRevision(cached.binding.revision)
            }?.value.image
        }
        guard let row = model.mediaHistory.entries.first(where: { LocalPlaylistTrack(history: $0)?.hasSameSource(as: track) == true }) else { return nil }
        let preview = await MediaLibraryArtwork.preview(for: row, featured: false)
        guard !Task.isCancelled, model.mediaHistory.entries.contains(where: { $0.id == row.id }) else { return nil }
        return preview.image
    }

    // MARK: Playback

    func availability(in playlist: LocalPlaylist) async -> Set<UUID> {
        guard let model, playlists.contains(playlist) else { return [] }
        let issues = await PlaylistDisk.localIssues(in: playlist, root: model.localRoot)
        guard !Task.isCancelled, playlists.contains(playlist) else { return [] }
        return Set(playlist.tracks.filter { issues[$0.id] == nil && $0.resolve(in: model) != nil }.map(\.id))
    }

    func selection(_ playlist: LocalPlaylist, startingAt trackID: UUID?) async throws -> (entries: [PlaylistQueueEntry], index: Int) {
        guard let model, !isSaving, playlists.contains(playlist) else { throw LocalPlaylistError.playlistUnavailable }
        // Resolve from the store, not a FileRef supplied by a view. Hold the
        // exact login through the asynchronous filesystem checks below.
        guard let saved = playlists.first(where: { $0.id == playlist.id }) else { throw LocalPlaylistError.playlistUnavailable }
        let candidates = saved.tracks.compactMap { $0.resolve(in: model) }
        let issues = await PlaylistDisk.localIssues(in: saved, root: model.localRoot)
        try Task.checkCancellation()
        guard !isSaving, playlists.contains(saved) else { throw LocalPlaylistError.playlistUnavailable }
        let entries = candidates.filter { issues[$0.track.id] == nil && ($0.login == nil || $0.available(in: model)) }
        let target = trackID ?? saved.tracks.first?.id
        guard let index = entries.firstIndex(where: { $0.track.id == target }) else {
            if let id = trackID ?? saved.tracks.first?.id, let issue = issues[id] { throw issue }
            if model.offline, saved.tracks.contains(where: { $0.isTelegram && target == $0.id && $0.isCurrent(in: model) }) {
                throw LocalPlaylistError.offline
            }
            throw LocalPlaylistError.unavailable
        }
        return (entries, index)
    }
}

private extension Array where Element == LocalPlaylist {
    func removingTelegram(_ connection: UUID) -> Self {
        map { list in
            var result = list
            result.tracks.removeAll { $0.connection == connection }
            return result
        }
    }
}

private struct PlaylistDisk: Sendable {
    let directory: URL
    private var index: URL { directory.appending(path: "playlists-v1.json") }
    private let limit = 8 * 1024 * 1024
    private let retirementPrefix = "retired-"

    @concurrent static func localIssues(in playlist: LocalPlaylist, root: URL) async -> [UUID: LocalPlaylistError] {
        var issues: [UUID: LocalPlaylistError] = [:]
        for track in playlist.tracks where !track.isTelegram {
            if Task.isCancelled { break }
            issues[track.id] = track.localIssue(root: root)
        }
        return issues
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 80 && name.utf8.count <= 1024 && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func key(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    private func validate(_ lists: [LocalPlaylist]) throws {
        var ids = Set<UUID>(), names = Set<String>()
        for list in lists {
            guard ids.insert(list.id).inserted, Self.validName(list.name), names.insert(Self.key(list.name)).inserted,
                  list.tracks.allSatisfy({ $0.valid && ids.insert($0.id).inserted }) else { throw LocalPlaylistError.loadFailed }
        }
    }

    private func checkDirectory() throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else { throw LocalPlaylistError.loadFailed }
    }

    func read(retiring connection: UUID? = nil) throws -> [LocalPlaylist] {
        do {
            try checkDirectory()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            guard !DownloadDestination.entryExists(directory) else { throw error }
            return []
        }

        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        var lists: [LocalPlaylist] = []
        if names.contains(index.lastPathComponent) || DownloadDestination.entryExists(index) {
            guard let file = DownloadDestination.version(at: index), file.size > 0, file.size <= limit else {
                throw LocalPlaylistError.loadFailed
            }
            lists = try JSONDecoder().decode([LocalPlaylist].self, from: Data(contentsOf: index))
            try validate(lists)
        }

        // A previous purge may have committed the archive but not removed its
        // marker. Find markers independently, even when the index is absent.
        var markers: [URL] = []
        var retired = Set<UUID>()
        if let connection { retired.insert(connection) }
        for name in names where name.hasPrefix(retirementPrefix) {
            guard let id = UUID(uuidString: String(name.dropFirst(retirementPrefix.count))) else { continue }
            let marker = directory.appending(path: name, directoryHint: .notDirectory)
            guard DownloadDestination.version(at: marker)?.size == 0 else { throw LocalPlaylistError.loadFailed }
            markers.append(marker)
            retired.insert(id)
        }
        var kept = lists
        for id in retired { kept = kept.removingTelegram(id) }
        if kept != lists { try write(kept) }
        for marker in markers { try FileManager.default.removeItem(at: marker) }
        return kept
    }

    func write(_ lists: [LocalPlaylist]) throws {
        try validate(lists)
        let data = try JSONEncoder().encode(lists)
        guard data.count <= limit else { throw LocalPlaylistError.saveFailed }
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try checkDirectory()
        if DownloadDestination.entryExists(index), DownloadDestination.version(at: index) == nil {
            throw LocalPlaylistError.saveFailed
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try data.write(to: index, options: [.atomic, .completeFileProtection])
    }

    func retireTelegram(_ connection: UUID) -> Bool {
        do {
            _ = try read(retiring: connection)
            return true
        } catch {
            // Record the revocation for the next restore, but a marker alone
            // cannot authorize edits: it would also purge a new login's songs.
            let marker = directory.appending(path: retirementPrefix + connection.uuidString, directoryHint: .notDirectory)
            if (try? checkDirectory()) != nil, !DownloadDestination.entryExists(marker) {
                try? Data().write(to: marker, options: [.atomic, .completeFileProtection])
            }
            return false
        }
    }
}
