#if DEBUG
import AVFoundation
import CryptoKit
import Foundation
import Testing
import UIKit
@testable import Wharf
@testable import WharfTelegram

/// No registry, credential, preview, network or real session. The service
/// receives the very same pinned arguments as the release transport.
actor MusicExportProbe: TelegramMusicExportService {
    enum Change { case none, chat, message, topic, voice, absentToken, truncated, interrupted, restrictedRead, lateChat, lateItem, lateOwner, lateToken, lateRevision }
    let chatValue: TelegramChat
    let track: TelegramMediaItem
    let bytes: Data
    let change: Change
    private let onRead: (@MainActor @Sendable () -> Void)?
    private(set) var chats = 0
    private(set) var lookups = 0
    private(set) var offsets: [Int64] = []

    init(_ track: TelegramMediaItem, chat: TelegramChat, bytes: Data, change: Change = .none,
         onRead: (@MainActor @Sendable () -> Void)? = nil) {
        self.onRead = onRead
        self.track = track
        self.chatValue = chat
        self.bytes = bytes
        self.change = change
    }

    func authorizationState() async -> TelegramAuthorizationState {
        let owner: Int64 = change == .lateOwner && !offsets.isEmpty ? 202 : 101
        return .signedIn(TelegramAccount(userID: owner, displayName: "Fixture"))
    }

    func chat(_ peer: TelegramPeer, expectedAccountID: Int64) async throws -> TelegramChat {
        #expect(peer == track.id.folder.peer && expectedAccountID == 101)
        chats += 1
        var value = chatValue
        value.isProtected = change == .chat || (change == .lateChat && chats > 1)
        return value
    }

    func musicExportItem(_ id: TelegramMediaID, expectedAccountID: Int64, expectedAudioRevision: String,
                         renditionID: UUID) async throws -> TelegramMediaItem {
        #expect(id == track.id && expectedAccountID == 101)
        #expect(expectedAudioRevision == track.audio?.revisionKey && renditionID == track.audio?.rendition?.id)
        lookups += 1
        var result = track
        switch change {
        case .message: result.isProtected = true
        case .topic: result.id.folder.topicID = 99
        case .voice: result.kind = .voice
        case .absentToken: result.audio?.rendition = nil
        case .lateItem where lookups > 1: result.id.messageID += 1
        case .lateRevision where lookups > 1: result.audio?.revisionKey = "new edition"
        case .lateToken where lookups > 1:
            result.audio?.rendition = TelegramAudioRendition(accountID: 101, generation: 2, revision: expectedAudioRevision)
        default: break
        }
        return result
    }

    func read(_ id: TelegramMediaID, offset: Int64, length: Int, purpose: TelegramReadPurpose,
              expectedAccountID: Int64?, expectedAudioRevision: String?, rendition: TelegramAudioRendition?) async throws -> Data {
        #expect(id == track.id && purpose == .export && expectedAccountID == 101)
        #expect(expectedAudioRevision == track.audio?.revisionKey && rendition === track.audio?.rendition)
        #expect(rendition?.isCurrent == true && lookups == 1)
        #expect(length > 0 && length <= TelegramRangeServer.chunkSize)
        offsets.append(offset)
        await onRead?()
        if change == .interrupted && offset > 0 { throw TelegramError.network }
        if change == .restrictedRead { throw TelegramError.protectedContent }
        let count = change == .truncated ? length - 1 : length
        return bytes.subdata(in: Int(offset)..<(Int(offset) + count))
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct TelegramMusicCacheTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let id = UUID()
    private var cache: URL { root.appending(path: "Private") }
    private let chat = TelegramChat(peer: TelegramPeer(kind: .channel, id: 71622001, accessHash: 528910071),
                                    kind: .supergroup, title: "Fictional room", isArchived: false, isForum: true,
                                    isProtected: false, canSendMedia: false)

    private func clean() {
        UserDefaults.standard.removePersistentDomain(forName: id.uuidString)
        try? FileManager.default.removeItem(at: root)
    }

    private func model(free: Int64 = 1_000_000_000, onCapacityCheck: @escaping @MainActor () -> Void = {}) throws -> AppModel {
        let model = AppModel(isolatedRoot: root)
        let defaults = try #require(UserDefaults(suiteName: id.uuidString))
        model.offlinePlayback = OfflinePlaybackStore(root: cache, defaults: defaults, capacity: { _ in
            onCapacityCheck()
            return free
        })
        model.connections = [Connection(id: id, name: "Fixture", service: .telegram, address: "Test listener", port: nil,
                                        user: "101", share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
        model.rememberTelegramChat(chat, connection: id)
        return model
    }

    private func song(seconds: Int = 2) async throws -> Data {
        let file = root.appending(path: "Generated.m4a")
        defer { try? FileManager.default.removeItem(at: file) }
        try await DebugMediaFixtures.writeAudio(to: file, seconds: seconds, frequency: 330, tags: [])
        return try Data(contentsOf: file)
    }

    private func track(_ count: Int, message: Int32 = 82159002, topic: Int32? = 11) -> TelegramMediaItem {
        let folder = TelegramFolder(peer: chat.peer, topicID: topic)
        let media = TelegramMediaID(folder: folder, messageID: message, attachment: "document:71293002")
        let revision = "fixture first revision"
        var audio = TelegramAudioMetadata(title: "Westward", artist: "Test Tones", revisionKey: revision)
        audio.rendition = TelegramAudioRendition(accountID: 101, generation: 1, revision: revision)
        return TelegramMediaItem(id: media, kind: .audio, fileName: "Same.m4a", originalName: "Same.m4a",
                                 size: Int64(count), mimeType: "audio/mp4", date: Date(timeIntervalSince1970: 100),
                                 hasThumbnail: false, isProtected: false, audio: audio)
    }

    private func file(_ item: TelegramMediaItem, in model: AppModel) throws -> FileRef {
        let path = try TelegramRoute.folder(item.id.folder).component()
        let location = LocationRef.connection(id)
        let row = try TelegramEngineAdapter.engineItem(item, root: path, session: model.telegramBrowseSession(location))
        return FileRef(row, location: location, directory: path)
    }

    private func request(_ item: TelegramMediaItem, in model: AppModel) throws -> TelegramMusicSave {
        let listed = try file(item, in: model)
        return try #require(TelegramMusicSave(file: listed, in: model))
    }

    @Test func onlyPlaylistAddsRequestAdmissionNotPlaybackOrUnplayedQueueEntries() async throws {
        defer { clean() }
        // Count even aborted reservations. Zero capacity stops any regression before service lookup.
        var capacityChecks = 0
        let model = try model(free: 0) { capacityChecks += 1 }
        model.transferStart = { _ in Issue.record("Unexpected transfer"); throw CancellationError() }
        let store = model.offlinePlayback

        let url = root.appending(path: "Synthetic.m4a")
        try await DebugMediaFixtures.writeAudio(to: url, seconds: 9, frequency: 330, tags: [])
        let size = try #require(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        try #require(!model.offline)
        try #require(!store.loadFailed)
        try #require(store.limitBytes >= Int64(size))
        @MainActor func listed(_ message: Int32) throws -> FileRef {
            var item = track(size, message: message)
            item.id.attachment = "document:\(message)"
            return try request(item, in: model).file
        }
        let played = try listed(21), queued = try listed(22), later = try listed(23)

        actor Opens {
            private(set) var handles: [String] = []
            func record(_ handle: String) { handles.append(handle) }
        }
        let opens = Opens()
        let login = try #require(model.telegramBrowseSession(played.location))
        let audio = try #require(played.audio)
        let open: PlaybackController.TelegramOpen = { spec, handle, session, expected in
            await opens.record(handle)
            try #require(spec.kind == "telegram")
            try #require(session == login)
            try #require(spec.user == login.connection.uuidString)
            try #require(audio.matches(session: session, directory: spec.root, handle: handle))
            try #require(expected == audio)
            return StreamSession(id: "telegram-stream-" + UUID().uuidString, url: url, size: Int64(size),
                                 seekable: true, openedAudio: audio)
        }
        let playback = PlaybackController(model: model, telegramNetwork: .unmetered,
                                          telegramCoverFetch: { _, _, _, _, _ in nil }, telegramOpen: open)
        defer { playback.close() }
        playback.player.isMuted = true
        try #require(playback.start([played, queued], at: 0))
        playback.addToQueue(later)

        // Opening and validating the song precedes AVPlayerItem preparation. Give
        // playback its own deadline and require progress on the original item.
        let loadDeadline = ContinuousClock.now + .seconds(8)
        while playback.phase == .loading, ContinuousClock.now < loadDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(playback.phase != .loading)
        try #require(model.telegramBrowseSession(played.location) == login)
        try #require(await opens.handles == [played.openPath])
        try #require(playback.phase == .ready)
        try #require(playback.current == played)
        let player = playback.player
        let item = try #require(player.currentItem)
        // A cold simulator can still be preparing an AVPlayerItem after the
        // controller has installed it. Stop immediately for either kind of error.
        let playDeadline = ContinuousClock.now + .seconds(30)
        while playback.phase == .ready, player.currentItem === item, ContinuousClock.now < playDeadline {
            if item.status == .failed || player.status == .failed || item.error != nil || player.error != nil { break }
            if item.status == .readyToPlay, player.timeControlStatus == .playing, player.currentTime().seconds > 0.1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        // Keep each checkpoint distinct: only these line numbers, never a URL
        // or an error description, are returned by the simulator check.
        try #require(item.status != .failed)
        try #require(player.status != .failed)
        try #require(item.error == nil)
        try #require(player.error == nil)
        try #require(playback.phase == .ready)
        try #require(player.currentItem === item)
        try #require(player.timeControlStatus != .waitingToPlayAtSpecifiedRate)
        try #require(item.status == .readyToPlay)
        try #require(player.timeControlStatus == .playing)
        try #require(player.currentTime().seconds > 0.1)

        #expect(capacityChecks == 0)
        #expect(model.musicOwners.generation(id, refresh: true) == nil)
        #expect(model.transfers.isEmpty && model.offlineCacheJob == nil && model.musicCapture == nil)
        #expect(model.telegramMusicStage == nil && !store.hasAdmittedWriter && store.entries.isEmpty)

        let playlists = model.localPlaylists
        let selected = try #require(playback.playlistTrack)
        let waiting = try #require(playlists.track(for: queued))
        let list = try await playlists.create(name: "Test Tones", adding: selected)
        try await playlists.add(waiting, to: list)
        await playlists.waitForPersistence()
        let saved = try #require(playlists.playlists.first)
        #expect(saved.tracks.map(\.recordingKey) == [selected.recordingKey, waiting.recordingKey])
        #expect(playback.current == played)
        #expect(playback.queue == [played, queued, later])
        #expect(await opens.handles == [played.openPath])

        // Both explicit membership saves attempted admission. Zero capacity
        // rejects them before export, without disturbing playback or the queue.
        await playlists.musicCache.waitForIdle()
        #expect(capacityChecks == 2)
        #expect(saved.tracks.allSatisfy { playlists.musicCache.status(for: $0) == .failed })
        #expect(model.transfers.isEmpty)
        #expect(model.offlineCacheJob == nil)
        #expect(model.telegramMusicStage == nil)
        #expect(model.musicCapture == nil)
        #expect(model.musicOwner(id, refresh: true) != nil)
        #expect(!store.hasAdmittedWriter)
        #expect(!store.pendingRemoval)
        #expect(store.entries.isEmpty)
        #expect(store.usedBytes == 0)
        for directory in [".staging", "entries"] {
            #expect(try FileManager.default.contentsOfDirectory(atPath: cache.appending(path: directory).path).isEmpty)
        }
    }

    @Test func exactPlayerMetadataSurvivesAColdReplay() async throws { try await checkCapture(lyricsFirst: true) }
    @Test func delayedPlayerMetadataSurvivesAColdReplay() async throws { try await checkCapture(lyricsFirst: false) }
    @Test func addImmediatelyFollowedByNextRetainsOnlyTheSelectedSong() async throws {
        try await checkCapture(lyricsFirst: true, advance: true)
    }

    private func checkCapture(lyricsFirst: Bool, advance: Bool = false) async throws {
        defer { clean() }
        let first = try model()
        let bytes = try await song(seconds: 12)
        var source = track(bytes.count)
        source.audio?.artworkKey = "image"
        source.duration = 12
        let selected = try request(source, in: first)
        let file = selected.file
        let unrelated = try request(track(bytes.count, message: 337), in: first)
        let otherFile = unrelated.file
        let audio = try #require(file.audio)
        let binding = try #require(audio.binding)
        let url = root.appending(path: "Fixture.m4a")
        try bytes.write(to: url)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 310, height: 240)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 310, height: 240))
        }
        let key = TelegramMusicCoverID(session: selected.session, handle: file.openPath, artworkKey: binding.artworkKey)
        first.telegramCache.musicCovers[key] = (binding, try #require(file.telegramSource), image)
        let player = PlaybackController(model: first, telegramNetwork: .unmetered, telegramCoverFetch: { _, _, _, _, _ in
            Issue.record("Covered synthetic song must not request a second cover"); return nil
        }, telegramOpen: { _, handle, login, expected in
            let opening = try #require(handle == binding.handle ? audio : otherFile.audio)
            try #require(login == binding.session && expected == opening)
            return StreamSession(id: "local-" + UUID().uuidString, url: url, size: Int64(bytes.count), seekable: true, openedAudio: opening)
        })
        defer { player.close() }
        player.player.isMuted = true
        try #require(player.start(advance ? [file, otherFile] : [file], at: 0))
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(12)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            try #require(condition())
        }
        try await waitFor { player.phase == .ready }
        player.pause()
        let text = "[00:00.20]列車（ルビ：れっしゃ）です。\n[00:04.22]Platform 3."
        let words = TrackLyrics(contents: text, source: lyricsFirst ? "Lyrics file" : "Lyrics server")
        func acceptWords() async throws {
            // Enter through the real coordinator's successful-load callback,
            // with no adapter, online provider, account or sidecar search.
            player.lyrics.start(asset: AVURLAsset(url: url), spec: EngineSpec(kind: "telegram"), name: file.name,
                                metadata: .init(title: "", artist: "", album: "", duration: 12), offline: true,
                                cached: { words })
            try await waitFor { player.originalForCache(file) == words.original }
        }
        if lyricsFirst { try await acceptWords() }
        let saved: OfflinePlaybackEntry
        if advance {
            // Hold the only writer. The request must still know what was on
            // screen before the playlist write, not what is playing at export.
            let store = first.offlinePlayback
            let writer = try store.begin(name: "Busy.m4a", mediaKind: .audio, scope: "occupied", revision: String(repeating: "a", count: 64), expectedBytes: 500)
            defer { store.abort(writer.id) }
            let playlist = first.localPlaylists
            let provider = MusicExportProbe(source, chat: chat, bytes: bytes)
            playlist.musicCache.exportService = provider
            let draft = try #require(player.playlistTrack)
            _ = try await playlist.create(name: "Before Next", adding: draft)
            player.next()
            try await waitFor { player.index == 1 && player.phase == .ready }
            player.pause()
            let otherWords = TrackLyrics(contents: "[00:00.1]Other marker", source: "Lyrics file")
            player.lyrics.start(asset: AVURLAsset(url: url), spec: EngineSpec(kind: "telegram"), name: otherFile.name,
                                metadata: .init(title: "", artist: "", album: "", duration: 12), offline: true, cached: { otherWords })
            try await waitFor { player.originalForCache(otherFile) == otherWords.original }
            #expect(player.originalForCache(file) == nil)
            first.telegramCache.musicCovers[key] = nil
            #expect(await provider.offsets.isEmpty)
            store.abort(writer.id)
            await playlist.musicCache.waitForIdle()
            saved = try #require(selected.existingRecording(in: first))
            #expect(!((await provider.offsets).isEmpty))
        } else {
            let provider = MusicExportProbe(source, chat: chat, bytes: bytes)
            saved = try await selected.save(in: first, resolve: { provider }) { _,_ in }
        }
        try #require(saved.musicInfo?.thumbnail != nil)
        if !lyricsFirst { try await acceptWords() }
        let store = first.offlinePlayback
        let pin = try store.acquire(saved.id)
        var result = await store.companion(for: pin)
        let deadline = ContinuousClock.now + .seconds(4)
        while result?.lyrics == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
            result = await store.companion(for: pin)
        }
        pin.release()
        #expect(result?.cover != nil && result?.lyrics == text && result?.source == words.original.source)
        #expect(unrelated.existingRecording(in: first) == nil)
        if !advance { #expect(player.originalForCache(unrelated.file) == nil) }
        player.close()
        try FileManager.default.removeItem(at: url)
        let cold = try model()
        let replay = PlaybackController(model: cold, telegramCoverFetch: { _,_,_,_,_ in
            Issue.record("Offline replay queried artwork"); return nil
        }, telegramOpen: { _,_,_,_ in
            Issue.record("Offline replay opened a stream"); throw CancellationError()
        })
        defer { replay.close() }
        replay.player.isMuted = true
        let viewer = ViewerCenter(model: cold, playback: replay) { _ in
            Issue.record("Offline replay requested a connection"); throw CancellationError()
        }
        try await viewer.openCachedMusic(saved.id)
        try await waitFor { replay.offlineLyrics != nil && replay.artwork != nil }
        #expect(replay.offlineLyrics == words && replay.offlineLyrics?.isSynced == true)
        #expect(replay.lyrics.state == .idle && replay.session == nil)
        #expect((replay.artwork?.cgImage?.width ?? 0) > 160)
        cold.offlinePlayback.clear()
        try await waitFor { replay.offlineLyrics == nil && replay.artwork == nil }
        #expect(replay.isActive && cold.cachedMusicEntries.isEmpty)
    }

    @Test func exactExportVerifiedReadbackAndDuplicateAcrossProjections() async throws {
        defer { clean() }
        let model = try model()
        let bytes = try await song(seconds: 45)
        try #require(bytes.count > TelegramRangeServer.chunkSize)
        var item = track(bytes.count)
        item.duration = 45
        item.fileName = "Same - \(item.id.messageID).m4a" // the listing disambiguated a duplicate label
        let action = try request(item, in: model)
        let provider = MusicExportProbe(item, chat: chat, bytes: bytes)
        var progress: [Int64] = []
        let saved = try await action.save(in: model, resolve: { provider }) { written, total in
            #expect(!action.isCached(in: model) && total == Int64(bytes.count))
            progress.append(written)
        }
        let offsets = stride(from: 0, to: bytes.count, by: TelegramRangeServer.chunkSize).map { Int64($0) }
        #expect(await provider.offsets == offsets)
        #expect(await provider.chats == 2)
        #expect(await provider.lookups == 2)
        #expect(progress == offsets + [Int64(bytes.count)])
        #expect(saved.revision == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        #expect(saved.musicInfo?.title == "Westward" && saved.musicInfo?.artist == "Test Tones")
        #expect(action.isCached(in: model))
        let encoded = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        for forbidden in ["tg1-", "71622001", "528910071", "82159002", "document:", "71293002", "fixture first revision", chat.title] {
            #expect(!encoded.contains(forbidden))
        }
        let cold = try self.model()
        #expect(cold.cachedMusicEntries.map(\.id) == [saved.id])
        let lease = try cold.offlinePlayback.acquire(saved.id)
        let url = try lease.validatedURL()
        #expect(try Data(contentsOf: url) == bytes)
        let decoded = try AVAudioFile(forReading: url)
        decoded.framePosition = decoded.length / 2
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: decoded.processingFormat, frameCapacity: 1024))
        try decoded.read(into: buffer)
        #expect(buffer.frameLength > 0)
        decoded.close()
        lease.release()
        let same = try request(track(bytes.count, topic: nil), in: cold)
        #expect(same.isCached(in: cold))
        await #expect(throws: OfflinePlaybackStoreError.duplicate) {
            _ = try await same.save(in: cold, resolve: { Issue.record("Duplicate opened the service"); return provider }) { _, _ in }
        }
        let otherItem = track(bytes.count, message: 33)
        let other = try request(otherItem, in: cold)
        #expect(!other.isCached(in: cold))
        let second = MusicExportProbe(otherItem, chat: chat, bytes: bytes)
        let distinct = try await other.save(in: cold, resolve: { second }) { _, _ in }
        #expect(distinct.scope != saved.scope && cold.cachedMusicEntries.count == 2)
        try FileManager.default.removeItem(at: url)
        #expect(!same.isCached(in: cold) && other.isCached(in: cold))
        #expect(await provider.offsets == offsets)
    }

    @Test func listingNeedsPositiveChatAndMessagePermissionAndCurrentBinding() throws {
        defer { clean() }
        let model = try model()
        var item = track(4096)
        let listed = try file(item, in: model)
        let action = try #require(TelegramMusicSave(file: listed, in: model))
        model.telegramCache.chats.removeAll()
        #expect(TelegramMusicSave(file: listed, in: model) == nil)
        #expect(!action.isCurrent(in: model))
        model.rememberTelegramChat(chat, connection: id)
        item.isProtected = true
        let denied = try file(item, in: model)
        #expect(TelegramMusicSave(file: denied, in: model) == nil)
        let nameOnly = FileRef(location: listed.location, directory: listed.directory, name: listed.name, size: listed.size)
        #expect(TelegramMusicSave(file: nameOnly, in: model) == nil)
        item.audio?.rendition?.invalidate(notify: false)
        #expect(!action.isCurrent(in: model) && TelegramMusicSave(file: listed, in: model) == nil)
    }

    @Test func admissionRejectsBeforeOpeningService() async throws {
        defer { clean() }
        let low = try model(free: PlayedMusicPolicy.headroom)
        let item = track(100)
        let probe = MusicExportProbe(item, chat: chat, bytes: Data(count: 100))
        func rejected(_ model: AppModel, _ reason: OfflinePlaybackStoreError, clear: Bool = false) async throws {
            let action = try request(item, in: model)
            if clear { model.offlinePlayback.clear() }
            await #expect(throws: reason) {
                _ = try await action.save(in: model, resolve: { Issue.record("Failed admission opened the service"); return probe }) { _, _ in }
            }
        }
        try await rejected(low, .insufficientSpace)
        low.offlinePlayback.setLimit(0)
        try await rejected(low, .disabled)
        #expect(low.offlinePlayback.limitBytes == 0)
        low.offlinePlayback.setLimit(1_000_000_000)
        let active = try low.offlinePlayback.begin(name: "Busy.m4a", mediaKind: .audio, scope: "busy",
                                                   revision: String(repeating: "a", count: 64), expectedBytes: 1)
        try await rejected(low, .busy)
        low.offlinePlayback.abort(active.id)
        try await rejected(low, .cancelled, clear: true)
        #expect(await probe.chats == 0)
    }

    @Test func refusedMissingOrChangedReleaseNeverPublishes() async throws {
        defer { clean() }
        let model = try model()
        let data = try await song()
        for change in [MusicExportProbe.Change.chat, .message, .voice, .topic, .absentToken, .truncated,
                       .lateChat, .lateItem, .lateToken, .lateRevision, .lateOwner] {
            model.rememberTelegramChat(chat, connection: id)
            let item = track(data.count)
            let action = try request(item, in: model)
            let probe = MusicExportProbe(item, chat: chat, bytes: data, change: change)
            do {
                _ = try await action.save(in: model, resolve: { probe }) { _, _ in }
                Issue.record("A rejected export was published")
            } catch {
                switch change {
                case .chat, .message, .lateChat: #expect(error as? TelegramError == .protectedContent)
                case .truncated: #expect(error as? OfflinePlaybackStoreError == .invalidPayload)
                case .lateOwner: #expect(error as? TelegramError == .notSignedIn)
                default: #expect(error as? TelegramError == .mediaUnavailable)
                }
            }
            let preflight = [.chat, .message, .voice, .topic, .absentToken] as [MusicExportProbe.Change]
            #expect(await probe.offsets.isEmpty == preflight.contains(change))
            #expect(model.offlinePlayback.entries.isEmpty && model.offlinePlayback.usedBytes == 0)
        }
    }

    @Test func newlyRestrictedReadRetiresPreviousRendition() async throws {
        defer { clean() }
        let model = try model()
        let bytes = try await song()
        let original = track(bytes.count)
        let first = try request(original, in: model)
        let allowed = MusicExportProbe(original, chat: chat, bytes: bytes)
        let saved = try await first.save(in: model, resolve: { allowed }) { _, _ in }
        #expect(first.isCached(in: model))

        var edited = original
        edited.audio?.revisionKey = "second edition"
        edited.audio?.rendition = TelegramAudioRendition(accountID: 101, generation: 1, revision: "second edition")
        let next = try request(edited, in: model)
        // Cancel a permitted replacement after writing to its private stage.
        // No positive restriction: the previously verified copy must survive.
        let permitted = MusicExportProbe(edited, chat: chat, bytes: bytes)
        let replacement = Task { @MainActor in
            try await next.save(in: model, resolve: { permitted }) { written, _ in
                if written > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { _ = try await replacement.value }
        #expect(await permitted.offsets == [0])
        #expect(model.telegramMusicStage == nil && !model.offlinePlayback.hasAdmittedWriter)
        #expect(first.isCached(in: model) && !next.isCached(in: model))
        let cold = try self.model()
        try #require(cold.cachedMusicEntries.map(\.id) == [saved.id])
        let lease = try cold.offlinePlayback.acquire(saved.id)
        let url = try lease.validatedURL()
        #expect(try Data(contentsOf: url) == bytes)
        let decoder = try AVAudioFile(forReading: url)
        let samples = try #require(AVAudioPCMBuffer(pcmFormat: decoder.processingFormat, frameCapacity: 1024))
        try decoder.read(into: samples)
        #expect(samples.frameLength > 0)
        decoder.close()
        lease.release()

        // The same item with a confirmed restriction must retire the old copy.
        let restricted = MusicExportProbe(edited, chat: chat, bytes: bytes, change: .restrictedRead)
        await #expect(throws: TelegramError.protectedContent) {
            _ = try await next.save(in: model, resolve: { restricted }) { _, _ in }
        }
        #expect(!first.isCached(in: model) && model.offlinePlayback.entries.isEmpty)
        #expect(model.telegramMusicStage == nil)
    }

    @Test func completeButShorterRecordingNeverPublishes() async throws {
        defer { clean() }
        let model = try model()
        let bytes = try await song(seconds: 2)
        var item = track(bytes.count)
        item.duration = 45
        let action = try request(item, in: model)
        let probe = MusicExportProbe(item, chat: chat, bytes: bytes)
        await #expect(throws: OfflinePlaybackStoreError.invalidPayload) {
            _ = try await action.save(in: model, resolve: { probe }) { _, _ in }
        }
        #expect(await probe.offsets == [0])
        #expect(!model.offlinePlayback.hasAdmittedWriter && model.offlinePlayback.entries.isEmpty)
    }

    @Test func invalidAudioAndSameLengthStageCorruptionNeverPublish() async throws {
        defer { clean() }
        let model = try model()
        let valid = try await song()
        let item = track(valid.count)
        let action = try request(item, in: model)
        let invalid = MusicExportProbe(item, chat: chat, bytes: Data(count: valid.count))
        await #expect(throws: OfflinePlaybackStoreError.invalidPayload) {
            _ = try await action.save(in: model, resolve: { invalid }) { _, _ in }
        }
        let probe = MusicExportProbe(item, chat: chat, bytes: valid)
        var changed = false
        await #expect(throws: OfflinePlaybackStoreError.invalidPayload) {
            _ = try await action.save(in: model, resolve: { probe }) { written, total in
                guard written == total else { return }
                do {
                    let dirs = try FileManager.default.contentsOfDirectory(at: self.cache.appending(path: ".staging"), includingPropertiesForKeys: nil)
                    let stage = try #require(dirs.first)
                    var replacement = valid
                    replacement[replacement.count - 1] ^= 1
                    try replacement.write(to: stage.appending(path: "payload.m4a"))
                    changed = true
                } catch { Issue.record(error) }
            }
        }
        #expect(changed && model.offlinePlayback.entries.isEmpty && !action.isCached(in: model))
    }

    @Test func interruptedCancelledClearedAndRevokedWritersCloseTheirStage() async throws {
        defer { clean() }
        let model = try model()
        let data = Data(count: TelegramRangeServer.chunkSize + 1)
        enum Stop { case interrupted, cancel, clear, message, owner, session }
        for stop in [Stop.interrupted, .cancel, .clear, .message, .owner, .session] {
            let item = track(data.count)
            let action = try request(item, in: model)
            let probe = MusicExportProbe(item, chat: chat, bytes: data, change: stop == .interrupted ? .interrupted : .none)
            let task = Task { @MainActor in
                try await action.save(in: model, resolve: { probe }) { written, _ in
                    guard written > 0 else { return }
                    switch stop {
                    case .interrupted: break
                    case .cancel: withUnsafeCurrentTask { $0?.cancel() }
                    case .clear: model.offlinePlayback.clear()
                    case .message: model.revokeTelegramMessage(self.id, media: item.id)
                    case .owner: try? model.invalidateCachedMusic(self.id)
                    case .session: model.telegramCache.invalidateBrowseSession(self.id)
                    }
                }
            }
            do {
                _ = try await task.value
                Issue.record("An interrupted export was published")
            } catch {
                switch stop {
                case .interrupted: #expect(error as? TelegramError == .network)
                case .cancel: #expect(error is CancellationError)
                case .clear, .message: #expect(error as? OfflinePlaybackStoreError == .cancelled)
                case .owner, .session: #expect(error as? TelegramError == .mediaUnavailable)
                }
            }
            #expect(!model.offlinePlayback.hasAdmittedWriter && model.offlinePlayback.entries.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: cache.appending(path: ".staging").path).isEmpty)
        }
    }
}
#endif
