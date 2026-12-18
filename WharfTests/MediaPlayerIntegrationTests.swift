#if DEBUG
import AVFoundation
import CryptoKit
import Foundation
#if targetEnvironment(simulator)
import Combine
import MediaPlayer
import os
import UIKit
#endif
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

    #if targetEnvironment(simulator)
    @Test func clockAdvancesWhileArtworkIsHeld() async throws {
        let gate = ArtworkGate()
        try await playArtworkTracks(heldBy: gate) { playback, tracks in
            let update = try #require(playback.pendingArtworkUpdate)
            try expectSong(playback, tracks[0], title: "Lantern Row", artist: "The Moorings", artwork: false)
            try await release(gate, awaiting: update, during: playback, readout: "WHARF_ART_CLOCK")
            try expectSong(playback, tracks[0], title: "Lantern Row", artist: "The Moorings", artwork: true)
        }
    }

    @Test func lateArtworkCannotFollowSkip() async throws {
        let gate = ArtworkGate()
        try await playArtworkTracks(heldBy: gate, includeNext: true) { playback, tracks in
            let stale = try #require(playback.pendingArtworkUpdate)
            let first = try #require(playback.player.currentItem)
            playback.next()
            try await until { playback.current == tracks[1] && playing(playback) }
            try #require(playback.player.currentItem !== first)
            #expect(stale.isCancelled)
            await playback.pendingArtworkUpdate?.value
            try expectSong(playback, tracks[1], title: "Heron", artist: "Saltmarsh", artwork: false)
            let observation = playback.$artwork.sink { image in #expect(image == nil) }
            defer { observation.cancel() }
            try await release(gate, awaiting: stale, during: playback, readout: "WHARF_ART_SKIP")
            try expectSong(playback, tracks[1], title: "Heron", artist: "Saltmarsh", artwork: false)
        }
    }

    @Test func ordinaryEmbeddedArtworkPlays() async throws {
        try await playArtworkTracks { playback, tracks in
            try await until { playback.artwork != nil && playing(playback) }
            let start = playback.player.currentTime().seconds
            try await until { playback.player.currentTime().seconds > start + 0.3 }
            try expectSong(playback, tracks[0], title: "Lantern Row", artist: "The Moorings", artwork: true)
            print("WHARF_ART_ORDINARY", milliseconds(start), milliseconds(playback.player.currentTime().seconds))
        }
    }

    // Cancellation on skip must not unblock the read. Only the test (or its cleanup) can do that.
    @MainActor private final class ArtworkGate {
        private(set) var calls = 0
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        var held: Bool { continuation != nil }

        func hold() async {
            calls += 1
            guard calls == 1, !released else { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private func playing(_ playback: PlaybackController) -> Bool {
        let player = playback.player
        return playback.phase == .ready && playback.isPlaying && !playback.isBuffering && player.currentItem?.status == .readyToPlay
            && player.timeControlStatus == .playing && player.rate > 0 && player.currentTime().seconds > 0.1
    }

    private func milliseconds(_ time: Double) -> Int { Int(exactly: (time * 1000).rounded()) ?? -1 }

    private func release(_ gate: ArtworkGate, awaiting update: Task<Void, Never>, during playback: PlaybackController,
                         readout: String) async throws {
        let player = playback.player
        let item = try #require(player.currentItem)
        let id = playback.itemID
        // Sampled endpoints alone could miss a pause/resume or seek during publication.
        let interrupted = OSAllocatedUnfairLock(initialState: false)
        let status = player.observe(\.timeControlStatus, options: [.new]) { @Sendable _, change in
            if change.newValue != .playing { interrupted.withLock { $0 = true } }
        }
        let jump = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: item, queue: nil) { _ in
            interrupted.withLock { $0 = true }
        }
        defer { status.invalidate(); NotificationCenter.default.removeObserver(jump) }
        let held = player.currentTime().seconds
        try await until { player.currentTime().seconds > held + 0.3 }
        try #require(gate.held && playing(playback))
        #expect(playback.artwork == nil)
        let released = player.currentTime().seconds
        gate.release()
        await update.value
        let settled = player.currentTime().seconds
        #expect(settled >= released)
        try await until { player.currentTime().seconds > settled + 0.2 }
        #expect(player.currentItem === item && playback.itemID == id)
        #expect(!interrupted.withLock { $0 })
        #expect(gate.calls == 1)
        print(readout, milliseconds(held), milliseconds(released), milliseconds(player.currentTime().seconds))
    }

    private let pictureSize = CGSize(width: 317, height: 241)

    private func expectSong(_ playback: PlaybackController, _ file: FileRef, title: String, artist: String, artwork: Bool) throws {
        #expect(playing(playback) && playback.current == file)
        #expect(playback.title == title && playback.embeddedTitle == title && playback.artist == artist)
        let info = try #require(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        #expect(info[MPMediaItemPropertyTitle] as? String == title)
        #expect(info[MPMediaItemPropertyArtist] as? String == artist)
        #expect(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1)
        if artwork {
            let cover = try #require(info[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
            #expect(playback.artwork?.size == pictureSize)
            #expect(cover.image(at: pictureSize)?.size == pictureSize)
        } else {
            #expect(playback.artwork == nil)
            #expect(info[MPMediaItemPropertyArtwork] == nil)
        }
    }

    // Construct and consume the mutable tags off the main actor. Only
    // immutable PNG bytes cross from the renderer to the fixture writer.
    nonisolated private static func writeTrack(to url: URL, number n: Int, picture: Data?) async throws {
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = (n == 1 ? "Lantern Row" : "Heron") as NSString
        let artist = AVMutableMetadataItem()
        artist.identifier = .commonIdentifierArtist
        artist.value = (n == 1 ? "The Moorings" : "Saltmarsh") as NSString
        var tags: [AVMetadataItem] = [title, artist]
        if let picture {
            let art = AVMutableMetadataItem()
            art.identifier = .iTunesMetadataCoverArt
            art.dataType = kCMMetadataBaseDataType_PNG as String
            art.value = picture as NSData
            tags.append(art)
        }
        try await DebugMediaFixtures.writeAudio(to: url, seconds: 9, frequency: 220 * Double(n), tags: tags)
    }

    private func playArtworkTracks(heldBy gate: ArtworkGate? = nil, includeNext: Bool = false,
                                   check: @MainActor (PlaybackController, [FileRef]) async throws -> Void) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var tracks: [FileRef] = []
        for n in 1...(includeNext ? 2 : 1) {
            let name = "Song-\(n).m4a"
            let url = model.localRoot.appending(path: name)
            var picture: Data?
            if n == 1 {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                picture = UIGraphicsImageRenderer(size: pictureSize, format: format).pngData { context in
                    UIColor.orange.setFill()
                    context.fill(CGRect(origin: .zero, size: pictureSize))
                }
            }
            try await Self.writeTrack(to: url, number: n, picture: picture)
            // Resolve lyrics locally even if online lookup is enabled.
            try Data("[00:01]Invented line".utf8).write(to: url.deletingPathExtension().appendingPathExtension("lrc"))
            tracks.append(FileRef(location: .local, directory: "", name: name, size: nil))
        }
        let playback = PlaybackController(model: model)
        playback.player.isMuted = true
        do {
            defer { gate?.release(); playback.close() }
            if let gate {
                // For Skip hold real data after extraction, not just a task
                // that could exit on cancellation without ever reading it.
                if includeNext { playback.holdEmbeddedArtworkResult = { await gate.hold() } }
                else { playback.beforeEmbeddedArtworkRead = { await gate.hold() } }
            }
            playback.start(tracks, at: 0)
            try await until { (gate?.held ?? true) && playing(playback) }
            try await check(playback, tracks)
        }
        await model.mediaHistory.waitForPersistence()
    }
    #endif

    private func until(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try #require(ready())
    }
}
#endif
