import AVFoundation
import Foundation
import Synchronization
import Testing
import WharfTelegram
@testable import Wharf

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct LocalPlaylistTests {
    private struct Library {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let connection = UUID()
        var directory: URL { root.appending(path: "Support/LocalPlaylists") }
        var index: URL { directory.appending(path: "playlists-v1.json") }
        var local: URL { root.appending(path: "Files/Lantern Row.m4a") }
        var remote: URL { root.appending(path: "Synthetic.m4a") }
        func clean() { try? FileManager.default.removeItem(at: root) }

        @MainActor func model() -> AppModel {
            let model = AppModel(isolatedRoot: root)
            model.connections = [Connection(id: connection, name: "Fictional", service: .telegram, address: "Sample account",
                port: nil, user: "71050007", share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
            return model
        }

        @MainActor func localTrack(in model: AppModel) throws -> LocalPlaylistTrack {
            let version = try #require(DownloadDestination.version(at: local))
            let stamp = Date(timeIntervalSince1970: Double(version.modifiedSeconds)).ISO8601Format()
            let file = FileRef(location: .local, directory: "", name: local.lastPathComponent, size: version.size, modTime: stamp)
            #expect(!model.localPlaylists.canAdd(file))
            return try #require(model.localPlaylists.track(for: file, version: version, title: "Lantern Row", artist: "Quay Lines"))
        }

        @MainActor func message(in model: AppModel, document: String = "document:304", allowsPlaylist: Bool = true,
                                peer: TelegramPeer = TelegramPeer(kind: .basicGroup, id: 17)) throws -> FileRef {
            let location = LocationRef.connection(connection)
            let login = try #require(model.telegramBrowseSession(location))
            let folder = TelegramFolder(peer: peer)
            let directory = try TelegramRoute.folder(folder).component()
            let media = TelegramMediaID(folder: folder, messageID: 14, attachment: document)
            let handle = try TelegramRoute.media(media).component()
            var audio = Self.metadata(directory: directory, handle: handle, login: login)
            audio.allowsPlaylist = allowsPlaylist
            return FileRef(location: location, directory: directory, name: local.lastPathComponent,
                           size: 456, handle: handle, audio: audio)
        }

        static func metadata(directory: String, handle: String, login: TelegramBrowseSession,
                             revision: String = "first edition") -> EngineAudioMetadata {
            let binding = TelegramMusicBinding(session: login, directory: directory, handle: handle,
                                               revision: revision, token: UUID(), isCurrent: { true })
            return EngineAudioMetadata(title: "Lantern Row", artist: "Quay Lines", duration: 9, artworkKey: nil,
                                       revisionKey: revision, binding: binding, allowsPlaylist: true)
        }
    }

    @Test func savedMessagesAndDirectAndGroupReferencesStayDistinctAcrossRestore() async throws {
        let library = Library()
        defer { library.clean() }
        let model = library.model()
        let peers = [TelegramPeer(kind: .user, id: 71050007), TelegramPeer(kind: .user, id: 17),
                     TelegramPeer(kind: .basicGroup, id: 17)]
        let id = try await model.localPlaylists.create(name: "Three places")
        for peer in peers {
            let file = try library.message(in: model, peer: peer)
            let track = try #require(model.localPlaylists.track(for: file))
            try await model.localPlaylists.add(track, to: id)
        }
        let archive = String(decoding: try Data(contentsOf: library.index), as: UTF8.self)
        #expect(!archive.contains("71050007") && !archive.contains("accessHash"))
        let restored = library.model()
        await restored.localPlaylists.waitForPersistence()
        let playlist = try #require(restored.localPlaylists.playlists.first)
        let selection = try await restored.localPlaylists.selection(playlist, startingAt: nil)
        let resolved = try selection.entries.map { try TelegramRoute.decode($0.file.openPath)?.media?.folder.peer }
        #expect(resolved.compactMap { $0 } == peers)
        restored.connections[0].user = "18"
        #expect(playlist.tracks.allSatisfy { $0.resolve(in: restored) == nil })
        await restored.localPlaylists.waitForPersistence()
    }

    @Test func staleLocalCacheProofRejectsSameSizeReplacement() throws {
        let library = Library()
        defer { library.clean() }
        let model = library.model()
        try Data(repeating: 1, count: 64).write(to: library.local)
        let file = FileRef(location: .local, directory: "", name: library.local.lastPathComponent, size: 64)
        var details = MediaDetails(title: "Lantern Row")
        #expect(!details.matchesLocalSong(file, root: model.localRoot))
        details.playlistVersion = try #require(HistoryFile.version(file, root: model.localRoot))
        #expect(details.matchesLocalSong(file, root: model.localRoot))
        try Data(repeating: 2, count: 64).write(to: library.local, options: .atomic)
        #expect(!details.matchesLocalSong(file, root: model.localRoot))
    }

    @Test func nameRulesOrderingAndStorageFailure() async throws {
        let library = Library()
        defer { library.clean() }
        let model = library.model()
        let store = model.localPlaylists
        await store.waitForPersistence()
        #expect(!store.loadFailed && !FileManager.default.fileExists(atPath: library.index.path))
        await #expect(throws: LocalPlaylistError.invalidName) { try await store.create(name: " \n ") }
        let first = try await store.create(name: "  Café / 夏\n")
        await #expect(throws: LocalPlaylistError.duplicateName) { try await store.create(name: "CAFE\u{301} / 夏") }
        let second = try await store.create(name: "Cafe / 夏")
        await #expect(throws: LocalPlaylistError.duplicateName) { try await store.rename(first, to: "Cafe / 夏") }
        try await store.rename(first, to: "CAFÉ / 夏")
        #expect(store.playlists.map(\.id) == [second, first])
        #expect(store.playlists.last?.name == "CAFÉ / 夏")
        #expect(try library.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let saved = try Data(contentsOf: library.index)
        try FileManager.default.removeItem(at: library.index)
        try FileManager.default.createDirectory(at: library.index, withIntermediateDirectories: false)
        await #expect(throws: LocalPlaylistError.saveFailed) { try await store.delete(second) }
        #expect(store.playlists.count == 2)
        let relaunched = library.model()
        await relaunched.localPlaylists.waitForPersistence()
        #expect(relaunched.localPlaylists.loadFailed)
        await #expect(throws: LocalPlaylistError.loadFailed) { try await relaunched.localPlaylists.create(name: "New") }
        try FileManager.default.removeItem(at: library.index)
        try saved.write(to: library.index)
        relaunched.localPlaylists.retry()
        await relaunched.localPlaylists.waitForPersistence()
        #expect(relaunched.localPlaylists.playlists == store.playlists)
    }

    @Test func localReplacementDoesNotRetargetQueueOrDisplaceCurrentPlayback() async throws {
        let library = Library()
        defer { library.clean() }
        let model = library.model()
        try Data(repeating: 1, count: 64).write(to: library.local)
        let original = try library.localTrack(in: model)
        let store = model.localPlaylists
        let id = try await store.create(name: "Night Ferry", adding: original)
        let song = try library.message(in: model)
        let remote = try #require(store.track(for: song))
        try await store.add(remote, to: id)
        let list = try #require(store.playlists.first)
        let plan = try await store.selection(list, startingAt: nil)
        let playback = PlaybackController(model: model, telegramNetwork: .metered, telegramCoverFetch: { _, _, _, _, _ in nil }, telegramOpen: { _, _, _, _ in
            Issue.record("A changed selection must not open its neighbor")
            throw CancellationError()
        })
        defer { playback.close() }
        let viewer = ViewerCenter(model: model, playback: playback)
        let prior = playback.itemID
        try Data(repeating: 2, count: 64).write(to: library.local, options: .atomic)
        #expect(!playback.startPlaylist(plan.entries, at: 0))
        await #expect(throws: LocalPlaylistError.changed) { try await viewer.openPlaylist(list, startingAt: list.tracks[0].id) }
        await #expect(throws: LocalPlaylistError.unavailable) { try await store.create(name: "Again", adding: original) }
        #expect(playback.itemID == prior && viewer.surface == nil)
        #expect(await store.availability(in: list) == [list.tracks[1].id])
        let other = try await store.selection(list, startingAt: list.tracks[1].id)
        #expect(other.entries.count == 1 && other.entries.first?.track.isTelegram == true)
        #expect(store.playlists.first == list)
        try FileManager.default.removeItem(at: library.local)
        try FileManager.default.createSymbolicLink(at: library.local, withDestinationURL: library.index)
        #expect(original.localIssue(root: model.localRoot) == .unavailable)
    }

    @Test func onlyOwnedNonprotectedPinnedRenditionsCanPlayOrSurviveRemoval() async throws {
        let library = Library()
        defer { library.clean() }
        let model = library.model()
        let store = model.localPlaylists
        let protected = try library.message(in: model, allowsPlaylist: false)
        let unpinned = try library.message(in: model, document: "media")
        #expect(!store.canAdd(protected) && !store.canAdd(unpinned))
        #expect(!store.canAdd(FileRef(location: .shareInbox, directory: "", name: "Demo.mp3", size: 4)))
        #expect(!store.canAdd(FileRef(location: .local, directory: "../Music", name: "Demo.mp3", size: 4)))
        let file = try library.message(in: model)
        let track = try #require(store.track(for: file))
        let id = try await store.create(name: "Night Ferry", adding: track)
        let list = try #require(store.playlists.first)
        let selection = try await store.selection(list, startingAt: nil)
        let entry = try #require(selection.entries.first)
        let login = try #require(entry.login)
        func accepts(_ audio: EngineAudioMetadata?) -> Bool {
            entry.accepts(StreamSession(id: "test", url: library.remote, size: file.size, seekable: true, openedAudio: audio))
        }
        #expect(accepts(file.audio))
        #expect(!accepts(nil) && !accepts(protected.audio))
        #expect(!accepts(Library.metadata(directory: file.directory, handle: file.openPath, login: login, revision: "edited")))
        #expect(!accepts(Library.metadata(directory: file.directory, handle: file.openPath,
                                          login: TelegramBrowseSession(connection: library.connection, account: "19", generation: login.generation))))
        let json = String(decoding: try Data(contentsOf: library.index), as: UTF8.self)
        for forbidden in ["tg1-", "Sample account", "first edition", "71050007", "accessHash", "binding", "token", library.root.path] {
            #expect(!json.contains(forbidden))
        }
        model.telegramCache.invalidateBrowseSession(library.connection)
        #expect(!entry.available(in: model) && !track.isCurrent(in: model))
        await #expect(throws: LocalPlaylistError.unavailable) { try await store.create(name: "Stale", adding: track) }
        #expect(store.hasTracks(from: library.connection))
        model.connections[0].user = "19"
        #expect(!store.hasTracks(from: library.connection))
        await store.waitForPersistence()
        let relaunched = library.model()
        await relaunched.localPlaylists.waitForPersistence()
        #expect(relaunched.localPlaylists.playlists.first?.id == id)
        #expect(relaunched.localPlaylists.playlists.first?.tracks.isEmpty == true)
    }

    @Test func failedRetirementCannotPurgeSongsAddedAfterSignIn() async throws {
        let library = Library()
        defer { library.clean() }
        let model = library.model()
        let store = model.localPlaylists
        let id = try await store.create(name: "Night Ferry")
        let saved = try Data(contentsOf: library.index)
        let marker = library.directory.appending(path: "retired-" + library.connection.uuidString)

        // Force the fallback, then recover an archive with no matching tracks.
        try Data().write(to: library.index, options: .atomic)
        store.retireTelegram(library.connection)
        await store.waitForPersistence()
        #expect(FileManager.default.fileExists(atPath: marker.path))
        try saved.write(to: library.index, options: .atomic)
        store.didSignIn(library.connection)
        await #expect(throws: LocalPlaylistError.loadFailed) { try await store.rename(id, to: "Pier") }

        let next = library.model()
        await next.localPlaylists.waitForPersistence()
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(try Data(contentsOf: library.index) == saved)
        let file = try library.message(in: next)
        let song = try #require(next.localPlaylists.track(for: file))
        try await next.localPlaylists.add(song, to: id)
        let restored = library.model()
        await restored.localPlaylists.waitForPersistence()
        #expect(restored.localPlaylists.playlists == next.localPlaylists.playlists)
    }

    @Test func missingOwnerDoesNotDeleteAndSignOutDoesNotRemoveLocalSongs() async throws {
        let library = Library()
        defer { library.clean() }
        let model = library.model()
        try Data(repeating: 4, count: 64).write(to: library.local)
        let local = try library.localTrack(in: model)
        let file = try library.message(in: model)
        let message = try #require(model.localPlaylists.track(for: file))
        let id = try await model.localPlaylists.create(name: "Two recordings", adding: message)
        try await model.localPlaylists.add(local, to: id)
        let unknown = AppModel(isolatedRoot: library.root)
        await unknown.localPlaylists.waitForPersistence()
        let mixed = try #require(unknown.localPlaylists.playlists.first)
        #expect(mixed.tracks.count == 2)
        #expect(!mixed.tracks[0].isCurrent(in: unknown))
        #expect(await unknown.localPlaylists.availability(in: mixed) == [mixed.tracks[1].id])
        await #expect(throws: LocalPlaylistError.unavailable) { try await unknown.localPlaylists.selection(mixed, startingAt: nil) }
        unknown.connections = model.connections
        #expect(!mixed.tracks[0].isCurrent(in: unknown))
        unknown.localPlaylists.didSignIn(library.connection)
        #expect(mixed.tracks[0].isCurrent(in: unknown))
        unknown.telegramCache.closing.insert(library.connection)
        unknown.localPlaylists.retireTelegram(library.connection)
        unknown.telegramCache.invalidateBrowseSession(library.connection)
        await unknown.localPlaylists.waitForPersistence()
        #expect(!message.isCurrent(in: unknown))
        let restored = library.model()
        await restored.localPlaylists.waitForPersistence()
        #expect(restored.localPlaylists.playlists.first?.tracks == [mixed.tracks[1]])
        #expect(try Data(contentsOf: library.local) == Data(repeating: 4, count: 64))
    }

    #if DEBUG && targetEnvironment(simulator)
    private final class OpenCount: Sendable { let calls = Mutex(0) }

    @Test func setupErrorsNeverRetireSongsButRevokedPlaybackDoes() async throws {
        let library = Library()
        defer { library.clean() }
        let model = library.model()
        let location = LocationRef.connection(library.connection)
        let original = try #require(model.telegramBrowseSession(location))
        let owner = try #require(original.ownerID)
        let source = try library.message(in: model)
        let song = try #require(model.localPlaylists.track(for: source))
        let store = model.localPlaylists
        try await store.create(name: "Night Ferry", adding: song)
        for error in [TelegramError.invalidCredentials, .notConfigured] {
            let engine = TelegramEngineAdapter.failure(error)
            #expect(TelegramProblem.from(error).kind == .notConfigured)
            #expect(TelegramProblem.from(engine).kind == .notConfigured)
            model.retireTelegramDirectoryOnAuthFailure(error, session: original)
            model.retireTelegramDirectoryOnAuthFailure(engine, session: original)
        }
        #expect(store.hasTracks(from: library.connection) && song.isCurrent(in: model))
        await model.confirmTelegramRevocation(connection: library.connection, owner: owner + 1) { true }
        await model.confirmTelegramRevocation(connection: library.connection, owner: owner) { false }
        await model.confirmTelegramRevocation(connection: library.connection, owner: owner) {
            model.telegramCache.invalidateBrowseSession(library.connection)
            return true
        }
        #expect(store.hasTracks(from: library.connection))
        let login = try #require(model.telegramBrowseSession(location))
        let file = try library.message(in: model)
        let playback = PlaybackController(model: model, telegramNetwork: .metered,
            telegramCoverFetch: { _, _, _, _, _ in nil }, telegramOpen: { _, _, _, _ in throw CancellationError() })
        defer { playback.close() }
        try #require(playback.start([file], at: 0))
        #expect(!playback.queue.isEmpty && !playback.isPlaylistEntry(file))
        await model.confirmTelegramRevocation(connection: library.connection, owner: owner) {
            model.retireTelegramDirectoryOnAuthFailure(TelegramError.notSignedIn, session: login)
            return true
        }
        await store.waitForPersistence()
        #expect(playback.queue.isEmpty && !store.hasTracks(from: library.connection))
        #expect(!song.isCurrent(in: model) && model.telegramBrowseSession(location) == nil)
        let restored = library.model()
        await restored.localPlaylists.waitForPersistence()
        #expect(restored.localPlaylists.playlists.first?.tracks.isEmpty == true)
    }

    @Test func missingMessageMasksOnlyThatRecording() async throws {
        let library = Library()
        defer { library.clean() }
        let model = library.model()
        let store = model.localPlaylists
        let file = try library.message(in: model)
        let otherFile = try library.message(in: model, document: "document:806")
        let song = try #require(store.track(for: file))
        let other = try #require(store.track(for: otherFile))
        let list = try await store.create(name: "Night Ferry", adding: song)
        try await store.add(other, to: list)
        let saved = try #require(store.playlists.first)
        let player = PlaybackController(model: model, telegramNetwork: .metered,
            telegramCoverFetch: { _, _, _, _, _ in nil }, telegramOpen: { _, _, _, _ in
                throw EngineFailure(code: "notfound", message: "", data: nil)
            })
        defer { player.close() }
        let viewer = ViewerCenter(model: model, playback: player)
        try await viewer.openPlaylist(saved)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while player.phase == .loading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(30)) }
        #expect(!saved.tracks[0].isCurrent(in: model))
        #expect(saved.tracks[1].isCurrent(in: model))
        #expect(player.current == nil && player.hasNext)
        #expect(store.playlists == [saved])
    }

    @Test func savedConnectionAloneDoesNotRestorePrivateLabels() async throws {
        let library = Library()
        defer { library.clean() }
        let model = library.model()
        let file = try library.message(in: model)
        let song = try #require(model.localPlaylists.track(for: file))
        try await model.localPlaylists.create(name: "Pier", adding: song)
        for result: Int64? in [nil, 555] {
            let next = library.model()
            next.isolatedPlaylistOwner = { _ in result }
            await next.localPlaylists.waitForPersistence()
            let list = try #require(next.localPlaylists.playlists.first)
            let track = try #require(list.tracks.first)
            #expect(!track.isCurrent(in: next))
            #expect(track.resolve(in: next) == nil)
            #expect(await next.localPlaylists.availability(in: list).isEmpty)
        }
    }

    @Test func menuPermissionFollowsTheOpenedRecording() async throws {
        // Exercise the exact generated recordings used by the UI, independently
        // of how the native menu exposes its actions to accessibility.
        let sample = DebugPlaylistSample.isolatedPlayer()
        defer { sample.discard() }
        let model = sample.model()
        let playback = sample.playback(model: model)
        defer { playback.close() }
        let viewer = ViewerCenter(model: model, playback: playback)
        try await sample.open(viewer: viewer)
        try await ready(playback)
        try #require(playback.queue.count == 3)
        let selected = try #require(playback.playlistTrack)
        #expect(selected.isTelegram && selected.title == "Lantern Row")
        playback.next()
        try await ready(playback)
        #expect(playback.title == "Crosswind")
        #expect(playback.playlistTrack == nil)
        #expect(selected.isCurrent(in: model))
        playback.next()
        try await ready(playback)
        playback.pause()
        let local = try #require(playback.playlistTrack)
        #expect(!local.isTelegram && local.title == selected.title)
        #expect(!selected.hasSameSource(as: local))
        await model.localPlaylists.waitForPersistence()
        await model.mediaHistory.waitForPersistence()
    }

    @Test func mixedPlaybackSnapshotSurvivesAdvanceEditsAndColdRestore() async throws {
        let library = Library()
        defer { library.clean() }
        let model = library.model()
        try await DebugMediaFixtures.writeAudio(to: library.local, seconds: 9, frequency: 220, tags: [])
        try await DebugMediaFixtures.writeAudio(to: library.remote, seconds: 9, frequency: 440, tags: [])
        let opens = OpenCount()
        let open: PlaybackController.TelegramOpen = { spec, handle, login, expected in
            opens.calls.withLock { $0 += 1 }
            let audio = expected ?? Library.metadata(directory: spec.root, handle: handle, login: login)
            return StreamSession(id: "telegram-stream-" + UUID().uuidString, url: library.remote, size: 456, seekable: true, openedAudio: audio)
        }
        let playback = PlaybackController(model: model, telegramNetwork: .metered, telegramCoverFetch: { _, _, _, _, _ in nil }, telegramOpen: open)
        defer { playback.close() }
        let store = model.localPlaylists
        let remote = try library.message(in: model)
        let local = FileRef(location: .local, directory: "", name: library.local.lastPathComponent, size: nil)
        try #require(playback.start([remote, local], at: 0))
        try await ready(playback)
        let chosen = try #require(playback.playlistTrack)
        let finished = try #require(playback.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: finished)
        let advancedBy = ContinuousClock.now.advanced(by: .seconds(4))
        while playback.player.currentItem === finished && ContinuousClock.now < advancedBy {
            try await Task.sleep(for: .milliseconds(30))
        }
        try await ready(playback)
        #expect(playback.current?.location == .local)
        playback.pause()
        let playing = playback.itemID, queue = playback.queue
        let paused = try #require(playback.playlistTrack)
        let id = try await store.create(name: "Night Ferry", adding: chosen)
        let second = try library.localTrack(in: model)
        #expect(paused.hasSameSource(as: second))
        try await store.add(second, to: id)
        await #expect(throws: LocalPlaylistError.duplicateTrack) { try await store.add(chosen, to: id) }
        let original = try #require(store.playlists.first)
        #expect(original.tracks.map(\.title) == ["Lantern Row", "Lantern Row"])
        try await store.move(in: original, from: IndexSet(integer: 1), to: 0)
        await #expect(throws: LocalPlaylistError.playlistUnavailable) { try await store.move(in: original, from: IndexSet(integer: 1), to: 0) }
        #expect(playback.itemID == playing && playback.queue == queue && playback.player.rate == 0)
        #expect(opens.calls.withLock { $0 } == 1)
        playback.close()
        model.mediaHistory.clear(.music)
        await model.mediaHistory.waitForPersistence()

        let next = library.model()
        await next.localPlaylists.waitForPersistence()
        let saved = try #require(next.localPlaylists.playlists.first)
        #expect(saved.tracks.map(\.isTelegram) == [false, true])
        let player = PlaybackController(model: next, telegramNetwork: .metered, telegramCoverFetch: { _, _, _, _, _ in nil }, telegramOpen: open)
        defer { player.close() }
        let viewer = ViewerCenter(model: next, playback: player)
        try await viewer.openPlaylist(saved)
        try await ready(player)
        #expect(player.current?.location == .local && viewer.surface == .nowPlaying)
        #expect(opens.calls.withLock { $0 } == 1)
        let playingQueue = player.queue
        try await next.localPlaylists.remove(saved.tracks[0].id, from: id)
        try await next.localPlaylists.delete(id)
        #expect(player.queue == playingQueue)
        player.next()
        try await ready(player)
        #expect(player.current?.location == remote.location && player.playlistTrack?.hasSameSource(as: chosen) == true)
        #expect(opens.calls.withLock { $0 } == 2)
        #expect(FileManager.default.fileExists(atPath: library.local.path))
        #expect(FileManager.default.fileExists(atPath: library.remote.path))
        next.connections.removeAll()
        #expect(player.queue.isEmpty && player.playlistTrack == nil)
        await next.localPlaylists.waitForPersistence()
        await next.mediaHistory.waitForPersistence()
    }

    private func ready(_ playback: PlaybackController) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while playback.phase == .loading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try #require(playback.phase == .ready)
    }
    #endif
}
