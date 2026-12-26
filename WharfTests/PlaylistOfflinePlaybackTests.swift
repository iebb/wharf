#if DEBUG
import AVFoundation
import Foundation
import Testing
@testable import Wharf
@testable import WharfTelegram

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct PlaylistOfflinePlaybackTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let connection = UUID()
    private let room = TelegramChat(peer: TelegramPeer(kind: .channel, id: 17, accessHash: 555), kind: .supergroup,
                                    title: "Fixture", isArchived: false, isForum: true, isProtected: false, canSendMedia: false)
    private var message: TelegramMediaID {
        TelegramMediaID(folder: TelegramFolder(peer: room.peer, topicID: 4), messageID: 12, attachment: "document:60")
    }
    private let name = "Same.m4a"

    private func clean() {
        UserDefaults.standard.removePersistentDomain(forName: connection.uuidString)
        try? FileManager.default.removeItem(at: root)
    }

    private func installation() throws -> AppModel {
        let model = AppModel(isolatedRoot: root)
        let defaults = try #require(UserDefaults(suiteName: connection.uuidString))
        model.offlinePlayback = OfflinePlaybackStore(root: root.appending(path: "Private"), defaults: defaults,
                                                    capacity: { _ in 1_000_000_000 })
        return model
    }

    private func seed(embedded: Bool = true) async throws -> (playlist: UUID, cached: OfflinePlaybackEntry) {
        let model = try installation()
        model.connections = [Connection(id: connection, name: "Fixture", service: .telegram, address: "", port: nil,
                                        user: "101", share: "", startFolder: "", guest: false, usesPrivateKey: false,
                                        hostKey: "", fingerprint: "")]
        model.saveConnections()
        model.rememberTelegramChat(room, connection: connection)
        let login = try #require(model.telegramBrowseSession(.connection(connection)))
        let url = root.appending(path: name)
        let words = AVMutableMetadataItem()
        words.identifier = .iTunesMetadataLyrics
        words.value = "[00:00.00]First marker\n[00:03.50]Second marker" as NSString
        let art = AVMutableMetadataItem()
        art.identifier = .iTunesMetadataCoverArt
        art.dataType = kCMMetadataBaseDataType_JPEG as String
        art.value = DebugMediaFixtures.albumArt(title: "Channel", hue: 0.65) as NSData
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = "Channel" as NSString
        // Companion proof: pass embedded: false for no embedded art or words.
        try await DebugMediaFixtures.writeAudio(to: url, seconds: 9, frequency: 440,
                                               tags: embedded ? [title, words, art] : [title])
        let bytes = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        let revision = "edition one"
        var audio = TelegramAudioMetadata(title: "Channel", artist: "Test Tones", revisionKey: revision)
        audio.rendition = TelegramAudioRendition(accountID: 101, generation: login.generation, revision: revision)
        let item = TelegramMediaItem(id: message, kind: .audio, fileName: name, size: Int64(bytes.count), mimeType: "audio/mp4",
                                     date: Date(timeIntervalSince1970: 100), duration: 9, hasThumbnail: false,
                                     isProtected: false, audio: audio)
        let directory = try TelegramRoute.folder(message.folder).component()
        let row = try TelegramEngineAdapter.engineItem(item, root: directory, session: login)
        let file = FileRef(row, location: .connection(connection), directory: directory)
        let store = model.localPlaylists
        let export = MusicExportProbe(item, chat: room, bytes: bytes)
        store.musicCache.exportService = export
        let track = try #require(store.track(for: file))
        let id = try await store.create(name: "Mixed", adding: track)
        try await store.create(name: "Shared", adding: track)
        await store.musicCache.waitForIdle()
        #expect(await export.offsets == [0])
        #expect(await export.lookups == 2)
        try #require(model.cachedMusicEntries.count == 1)
        let entry = try #require(model.cachedMusicEntries.first)
        #expect(store.playlists.allSatisfy { $0.tracks.first?.cachedEntry(in: model)?.id == entry.id })
        // Companion proof: attach late artwork and nonembedded words to this
        // exact entry before releasing the installation and its live binding.
        let local = model.localRoot.appending(path: name)
        try await DebugMediaFixtures.writeAudio(to: local, seconds: 12, frequency: 220, tags: [])
        let version = try #require(DownloadDestination.version(at: local))
        let localFile = FileRef(location: .local, directory: "", name: name, size: version.size)
        let localTrack = try #require(LocalPlaylistTrack(id: UUID(), local: localFile, version: version, title: "Local", artist: nil))
        try await store.add(localTrack, to: id)
        await store.waitForPersistence()
        return (id, entry)
    }

    private func viewer(in model: AppModel) throws -> ViewerCenter {
        let defaults = try #require(UserDefaults(suiteName: connection.uuidString))
        let preferences = LyricsPreferences(defaults: defaults)
        preferences.confirmEnable(preferences.snapshot)
        let provider = LRCLIBProvider(startRequest: { _, finish in
            Issue.record("Playlist playback requested an online lyrics lookup")
            finish(.failure(CancellationError()))
            return {}
        })
        let lyrics = LyricsCoordinator(preferences: preferences, provider: provider)
        let player = PlaybackController(model: model, lyrics: lyrics, telegramCoverFetch: { _, _, _, _, _ in
            Issue.record("Cached playback requested provider artwork")
            throw CancellationError()
        }, telegramOpen: { _, _, _, _ in
            Issue.record("Cached playback opened Telegram")
            throw CancellationError()
        })
        player.player.isMuted = true
        return ViewerCenter(model: model, playback: player) { _ in
            Issue.record("Cached playback requested an engine fetch")
            throw CancellationError()
        }
    }

    private func until(_ ready: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(10)
        while !ready(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(25)) }
        try #require(ready())
    }

    @Test func coldPlaylistPlaysCachedSongAndLocalNeighborWithOrdinaryControls() async throws {
        defer { clean() }
        let saved = try await seed()
        let model = try installation()
        model.setIsolatedOffline(true)
        try #require(model.offline)
        let store = model.localPlaylists
        await store.waitForPersistence()
        let list = try #require(store.playlists.first { $0.id == saved.playlist })
        try #require(model.telegramCache.chats.isEmpty && list.tracks.count == 2)
        let song = list.tracks[0]
        #expect(await store.availability(in: list) == Set(list.tracks.map(\.id)))
        let center = try viewer(in: model)
        let player = center.playback
        defer { player.close() }
        try await center.openPlaylist(list)
        try await until { player.elapsed > 0.1 && player.artwork != nil && player.timedLyrics != nil }
        try #require(player.phase == .ready && player.queue.count == 2 && player.index == 0)
        #expect(player.current?.location == .connection(connection) && player.current?.telegramSource == nil)
        #expect(player.upNext.first?.location == .local && player.session == nil && player.fileForActions == nil)
        #expect(player.offlineEntryID == saved.cached.id && !player.isOfflinePlayback)
        #expect(player.playingPlaylistTrack?.hasSameSource(as: song) == true && player.playlistTrack == nil)
        #expect(player.title == "Channel" && player.artist == "Test Tones" && player.seekable)
        #expect(player.timedLyrics?.activeLine(at: 3.5)?.text == "Second marker")
        #expect(!player.canShowLiveLyrics && player.offlineLyrics == nil)
        #expect(model.offlinePlayback.entries.first?.lastPlayedAt != nil && model.mediaHistory.entries.isEmpty)
        #expect((player.player.currentItem?.asset as? AVURLAsset)?.url.isFileURL == true)
        #expect(player.nowPlayingStatus.sections(video: false, email: false, offline: player.isOfflinePlayback,
                                                 hasOfflineLyrics: false) == [.cover, .lyrics, .queue])

        let queue = player.queue
        player.pause()
        try #require(player.performRemoteCommand(.next, for: player.itemID))
        try await until { player.phase == .ready && player.index == 1 }
        #expect(player.current?.location == .local && player.offlineEntryID == nil && player.player.rate == 0)
        try #require(player.performRemoteCommand(.previous, for: player.itemID))
        try await until { player.phase == .ready && player.index == 0 }
        #expect(player.offlineEntryID == saved.cached.id && player.player.rate == 0)
        player.retry()
        try await until { player.phase == .ready }
        #expect(player.queue == queue && player.index == 0 && player.offlineEntryID == saved.cached.id)
        player.play()
        try await until { player.player.timeControlStatus == .playing }
        player.seek(to: 8.4, exact: true)
        try await until { player.phase == .ready && player.index == 1 && player.elapsed > 0.1 }
        #expect(player.current?.location == .local && player.offlineEntryID == nil && player.queue == queue)
        #expect(model.transfers.isEmpty && !store.musicCache.hasPendingWork)
        player.close()
        await model.mediaHistory.waitForPersistence()
    }

    @Test(arguments: ["end", "message", "peer", "logout"])
    func clearedPinAllowsOnlyThisPlayAndOnlyWhileAuthorized(_ event: String) async throws {
        defer { clean() }
        let saved = try await seed()
        let model = try installation()
        // Even with a trusted online route, a cache hit must win.
        model.rememberTelegramChat(room, connection: connection)
        await model.localPlaylists.waitForPersistence()
        let list = try #require(model.localPlaylists.playlists.first { $0.id == saved.playlist })
        let center = try viewer(in: model)
        let player = center.playback
        defer { player.close() }
        try await center.openPlaylist(list, startingAt: list.tracks[0].id)
        try await until { player.elapsed > 0.1 && player.artwork != nil }
        try #require(player.current?.telegramSource != nil && player.offlineEntryID == saved.cached.id)
        player.pause()
        let item = try #require(player.player.currentItem)
        model.offlinePlayback.clear()
        model.reconcileCachedMusic()
        #expect(model.localPlaylists.playlists.contains(list) && list.tracks[0].cachedEntry(in: model) == nil)
        #expect(player.player.currentItem === item && model.offlinePlayback.usedBytes == saved.cached.byteCount)
        var other = message
        other.messageID += 1
        model.revokeTelegramMessage(connection, media: other)
        #expect(player.player.currentItem === item)
        switch event {
        case "message": model.revokeTelegramMessage(connection, media: message)
        case "peer":
            var denied = room
            denied.isProtected = true
            model.rememberTelegramChat(denied, connection: connection)
        case "logout": model.telegramCache.closing.insert(connection)
        default:
            player.play()
            try await until { player.player.timeControlStatus == .playing }
            player.seek(to: 8.4, exact: true)
            try await until { player.phase == .ready && player.current?.location == .local }
            #expect(player.index == 1 && player.offlineEntryID == nil)
            player.close()
            await model.mediaHistory.waitForPersistence()
        }
        #expect(!player.isActive && player.offlineEntryID == nil && player.artwork == nil)
        try await until { model.offlinePlayback.usedBytes == 0 }
    }

    @Test(arguments: [false, true])
    func nextValidatesTheExactQueuedBytesAndSkipsACorruptCopy(corrupt: Bool) async throws {
        defer { clean() }
        let saved = try await seed(embedded: false)
        let model = try installation()
        model.setIsolatedOffline(true)
        try #require(model.offline)
        let store = model.localPlaylists
        await store.waitForPersistence()
        let original = try #require(store.playlists.first { $0.id == saved.playlist })
        try await store.move(in: original, from: IndexSet(integer: 1), to: 0)
        let list = try #require(store.playlists.first { $0.id == saved.playlist })
        let center = try viewer(in: model)
        let player = center.playback
        defer { player.close() }
        try await center.openPlaylist(list)
        player.pause()
        try await until { player.phase == .ready }
        try #require(player.current?.location == .local && player.upNext.count == 1)
        let neighbor = try #require(player.current)
        player.addToQueue(neighbor)
        if corrupt { try replacePayload(saved.cached, in: model) }
        player.next()
        try await until { player.phase == .ready && player.index == 1 }
        #expect(player.player.rate == 0 && !player.isOfflinePlayback)
        if corrupt {
            #expect(player.current == neighbor && player.queue.count == 2)
            #expect(player.offlineEntryID == nil && model.cachedMusicEntries.isEmpty)
        } else {
            try await until { player.lyrics.state == .unavailable }
            #expect(player.offlineEntryID == saved.cached.id && player.upNext == [neighbor])
            #expect(player.current?.location == .connection(connection) && player.session == nil)
            player.removeUpNext(at: IndexSet(integer: 0))
            let first = player.itemID
            player.play()
            try await until { player.elapsed > 0.1 }
            player.seek(to: 8.4, exact: true)
            try await until { player.lyricsAtEnd && player.player.rate == 0 }
            player.play()
            try await until { player.itemID != first && player.phase == .ready && player.elapsed > 0.1 }
            #expect(player.offlineEntryID == saved.cached.id && player.index == 1 && player.queue.count == 2)
            model.offlinePlayback.clear()
            player.retry()
            #expect(!player.isActive && player.offlineEntryID == nil)
        }
        player.close()
        await model.mediaHistory.waitForPersistence()
    }

    private func replacePayload(_ entry: OfflinePlaybackEntry, in model: AppModel) throws {
        let lease = try model.offlinePlayback.acquire(entry.id)
        let url = try lease.validatedURL()
        lease.release()
        try Data(repeating: 1, count: Int(entry.byteCount)).write(to: url, options: .atomic)
    }

    @Test func sameSizedCorruptionRejectsTapWithoutReplacingThePlayerOrOpeningTelegram() async throws {
        defer { clean() }
        let saved = try await seed()
        let model = try installation()
        model.rememberTelegramChat(room, connection: connection)
        await model.localPlaylists.waitForPersistence()
        let list = try #require(model.localPlaylists.playlists.first { $0.id == saved.playlist })
        let center = try viewer(in: model)
        let player = center.playback
        defer { player.close() }
        try await center.openPlaylist(list, startingAt: list.tracks[1].id)
        player.pause()
        try await until { player.phase == .ready }
        let prior = player.itemID
        center.surface = nil
        try replacePayload(saved.cached, in: model)
        try #require(list.tracks[0].cachedEntry(in: model) != nil)
        await #expect(throws: LocalPlaylistError.unavailable) { try await center.openPlaylist(list, startingAt: list.tracks[0].id) }
        #expect(center.surface == nil && player.itemID == prior && player.current?.location == .local)
        #expect(model.cachedMusicEntries.isEmpty && model.localPlaylists.playlists.contains(list))
        player.close()
        await model.mediaHistory.waitForPersistence()
    }
}
#endif
