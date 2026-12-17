#if DEBUG
import AVFoundation
import CryptoKit
import Foundation
import Testing
@testable import Wharf

/// Exercise the integrated public player paths. No provider, fixture manifest,
/// real account, connection write or test-only switch in the app is required.
@Suite(.serialized, .timeLimit(.minutes(1)))
@MainActor
struct MediaPlayerIntegrationTests {
    @Test func rapidPausedSkipsDoNotPlayRecordOrSeek() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let playback = PlaybackController(model: model)
        playback.player.isMuted = true
        defer { playback.close() }
        var tracks: [FileRef] = []
        for n in 1...3 {
            let name = "Song-\(n).m4a"
            try await DebugMediaFixtures.writeAudio(to: model.localRoot.appending(path: name), seconds: 9,
                                                     frequency: 220 * Double(n), tags: [])
            tracks.append(FileRef(location: .local, directory: "", name: name, size: nil))
        }
        playback.start(tracks, at: 0)
        try await until { playback.player.currentTime().seconds > 0.1 && model.mediaHistory.entries.count == 1 }
        playback.pause()
        playback.next()
        playback.next()
        playback.previous()
        try await until { playback.phase == .ready }
        #expect(playback.current == tracks[1])
        #expect(playback.player.timeControlStatus == .paused)
        #expect(playback.elapsed == 0)
        #expect(model.mediaHistory.entries.map(\.file.name) == [tracks[0].name])
        #expect(model.musicCapture == nil)
        playback.setRate(1.25)
        playback.retry()
        try await until { playback.phase == .ready }
        #expect(playback.player.timeControlStatus == .paused && playback.current == tracks[1])
        #expect(model.mediaHistory.entries.count == 1)
        playback.jumpUpNext(at: 0)
        try await until { playback.player.currentTime().seconds > 0.1 && model.mediaHistory.entries.count == 2 }
        playback.close()
        await model.mediaHistory.waitForPersistence()
        let next = AppModel(isolatedRoot: root)
        await next.mediaHistory.waitForPersistence()
        #expect(next.mediaHistory.entries.map(\.file.name) == [tracks[2].name, tracks[0].name])
    }

    @Test func historyRemovedWhileMinimizedCannotReplaceTheCurrentSong() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let store = model.mediaHistory
        await store.waitForPersistence()
        try FileManager.default.createDirectory(at: model.localRoot, withIntermediateDirectories: true)
        for n in 1...3 {
            let name = "Song-\(n).m4a"
            let file = FileRef(location: .local, directory: "", name: name, size: nil)
            try await DebugMediaFixtures.writeAudio(to: model.localRoot.appending(path: name), seconds: 9,
                                                     frequency: 220 * Double(n), tags: [])
            let version = try #require(HistoryFile.version(file, root: model.localRoot))
            let id = UUID()
            store.begin(file, id: id)
            store.loaded(id: id, version: version, unprotected: true, title: name, artist: nil, duration: 9, seekable: true)
            store.sample(id: id, status: .playing, elapsed: 1)
            store.end(id)
        }
        let rows = store.entries
        try #require(rows.count == 3)
        let player = PlaybackController(model: model)
        player.player.isMuted = true
        defer { player.close() }
        let viewer = ViewerCenter(model: model, playback: player)
        try await viewer.openHistory(rows, at: 0)
        try await until { player.player.currentTime().seconds > 0.1 }
        viewer.surface = nil
        player.pause()
        store.remove(rows[1].id)
        let current = player.itemID
        await #expect(throws: MediaHistoryError.unavailable) { try await viewer.openHistory(rows, at: 0) }
        #expect(current == player.itemID && viewer.surface == nil)
        player.next()
        #expect(player.current?.id == rows[2].id)
        #expect(!player.queue.contains(where: { $0.id == rows[1].id }))
        try await until { player.phase == .ready }
        #expect(player.player.timeControlStatus == .paused)
        #expect(store.entries.map(\.id) == [rows[0].id, rows[2].id])
        player.close()
        await store.waitForPersistence()
    }

    @Test(arguments: [true, false])
    func anExplicitSavedCopyDoesNotOpenItsOriginOrSurviveOwnerLoss(explicitRemoval: Bool) async throws {
        guard PlayedMusicPolicy.available else { return } // Never use the old pilot flag.
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let cache = root.appending(path: "Store", directoryHint: .isDirectory)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let connection = Connection(id: id, name: "Archive", service: .webdav, address: "https://music.invalid/",
                                    port: nil, user: "test", share: "", startFolder: "", guest: false,
                                    usesPrivateKey: false, hostKey: "", fingerprint: "")
        func restored() -> AppModel {
            let model = AppModel(isolatedRoot: root)
            model.connections = [connection]
            model.offlinePlayback = OfflinePlaybackStore(root: cache, defaults: defaults, capacity: { _ in 1_000_000_000 })
            return model
        }
        let first = restored()
        let owner = try #require(first.musicOwner(id, create: true))
        let audio = root.appending(path: "Synthetic.m4a")
        try await DebugMediaFixtures.writeAudio(to: audio, seconds: 8, frequency: 440, tags: [])
        let bytes = try Data(contentsOf: audio)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let file = FileRef(location: .connection(id), directory: "East", name: "Track.m4a", size: Int64(bytes.count))
        let store = first.offlinePlayback
        let stage = try store.begin(name: file.name, mediaKind: .audio, scope: PlayedMusicPolicy.scope(owner: owner, file: file),
                                    revision: hash, expectedBytes: Int64(bytes.count), stageExtension: "m4a")
        try FileManager.default.moveItem(at: audio, to: stage.file)
        let observed = SongMetadata(title: "Morning Ferry", artist: "Sessions")
        let inspection = await MusicPayload.inspectAudio(at: stage.file, observed: observed)
        let info = try #require(inspection)
        let entry = try store.finish(stage.id, verifiedBytes: Int64(bytes.count), contentDigest: hash, musicInfo: info)
        let model = restored()
        let playback = PlaybackController(model: model)
        playback.player.isMuted = true
        defer { playback.close() }
        let viewer = ViewerCenter(model: model, playback: playback) { _ in
            Issue.record("Offline route must not ask the provider for anything.")
            throw CancellationError()
        }
        #expect(model.cachedMusicEntries.first?.musicInfo?.title == "Morning Ferry")
        #expect(throws: OfflinePlaybackStoreError.notCached) { try viewer.openOffline(entry.id) }
        try await viewer.openCachedMusic(entry.id)
        try await until { playback.player.currentTime().seconds > 0.1 }
        #expect(playback.current == nil && playback.session == nil)
        #expect(playback.title == "Morning Ferry")
        #expect((playback.player.currentItem?.asset as? AVURLAsset)?.url.isFileURL == true)
        #expect(model.mediaHistory.entries.isEmpty && playback.lyrics.state == .idle)
        playback.pause()
        viewer.surface = nil
        model.offlinePlayback.clear()
        #expect(playback.isActive && playback.offlineEntryID == entry.id && model.cachedMusicEntries.isEmpty)
        #expect(model.offlinePlayback.usedBytes == entry.byteCount)
        model.reconcileCachedMusic()
        #expect(playback.isActive)
        if explicitRemoval {
            try model.invalidateCachedMusic(id)
        } else {
            // A purge/rotation of the cache owner between foreground events.
            try first.musicOwners.revoke(id)
            _ = try #require(first.musicOwner(id, create: true))
            model.reconcileCachedMusic()
        }
        #expect(!playback.isActive && playback.offlineEntryID == nil)
        try await until { model.offlinePlayback.usedBytes == 0 }
        #expect(restored().cachedMusicEntries.isEmpty)
    }

    private func until(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try #require(ready())
    }
}
#endif
