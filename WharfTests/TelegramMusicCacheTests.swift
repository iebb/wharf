#if DEBUG
import AVFoundation
import CryptoKit
import Foundation
import os
import Testing
import UIKit
@testable import Wharf
@testable import WharfTelegram

/// No registry, credential, preview, network or real session. The service
/// receives the very same pinned arguments as the release transport.
actor MusicExportProbe: TelegramMusicExportService {
    enum Change {
        case none, chat, unknownProtection, message, topic, voice, absentToken, truncated, interrupted, restrictedRead
        case lateChat, lateItem, lateOwner, lateToken, lateRevision, lateWireClose
    }
    let chatValue: TelegramChat
    let track: TelegramMediaItem
    let bytes: Data
    let change: Change
    private let requireWiFi: Bool
    private let onRead: (@MainActor @Sendable () async -> Void)?
    private(set) var authorizations = 0
    private(set) var bytesRead = 0
    private(set) var chats = 0
    private(set) var lookups = 0
    private(set) var offsets: [Int64] = []

    init(_ track: TelegramMediaItem, chat: TelegramChat, bytes: Data, change: Change = .none,
         requireWiFi: Bool = false, onRead: (@MainActor @Sendable () async -> Void)? = nil) {
        self.requireWiFi = requireWiFi
        self.onRead = onRead
        self.track = track
        self.chatValue = chat
        self.bytes = bytes
        self.change = change
    }

    func authorizationState() async -> TelegramAuthorizationState {
        if requireWiFi { #expect(TelegramMusicWiFi.isActive) }
        authorizations += 1
        if change == .lateWireClose, lookups == 2 {
            // The final owner reply is valid, but its own wire has already closed.
            #expect(bytesRead == bytes.count)
            #expect(TelegramMusicWiFi.current?.active == true)
            TelegramMusicWiFi.current?.cancel()
            #expect(TelegramMusicWiFi.current?.active == false)
        }
        let owner: Int64 = change == .lateOwner && !offsets.isEmpty ? 202 : 101
        return .signedIn(TelegramAccount(userID: owner, displayName: "Fixture"))
    }

    func chat(_ peer: TelegramPeer, expectedAccountID: Int64) async throws -> TelegramChat {
        if requireWiFi { #expect(TelegramMusicWiFi.isActive) }
        #expect(peer == track.id.folder.peer && expectedAccountID == 101)
        chats += 1
        var value = chatValue
        value.isProtected = change == .chat || (change == .lateChat && chats > 1)
        if change == .unknownProtection { value.protectionKnown = false }
        return value
    }

    func musicExportItem(_ id: TelegramMediaID, expectedAccountID: Int64, expectedAudioRevision: String,
                         renditionID: UUID) async throws -> TelegramMediaItem {
        if requireWiFi { #expect(TelegramMusicWiFi.isActive) }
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
        if requireWiFi { #expect(TelegramMusicWiFi.isActive) }
        #expect(id == track.id && purpose == .export && expectedAccountID == 101)
        #expect(expectedAudioRevision == track.audio?.revisionKey && rendition === track.audio?.rendition)
        #expect(rendition?.isCurrent == true && lookups == 1)
        #expect(length > 0 && length <= TelegramRangeServer.chunkSize)
        offsets.append(offset)
        await onRead?()
        if change == .interrupted && offset > 0 { throw TelegramError.network }
        if change == .restrictedRead { throw TelegramError.protectedContent }
        let count = change == .truncated ? length - 1 : length
        bytesRead += count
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

    private actor Opens {
        private(set) var handles: [String] = []
        func record(_ handle: String) { handles.append(handle) }
    }

    private func mutedPlayer(_ played: FileRef, in model: AppModel, bytes: Data,
                             network: MediaNetwork = .unmetered, opens: Opens = Opens()) throws -> PlaybackController {
        let url = root.appending(path: "Synthetic.m4a")
        try bytes.write(to: url)
        let size = bytes.count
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
        let playback = PlaybackController(model: model, telegramNetwork: network,
                                          telegramCoverFetch: { _, _, _, _, _ in nil }, telegramOpen: open)
        playback.player.isMuted = true
        return playback
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try #require(condition())
    }

    private func waitForProgress(_ playback: PlaybackController, on played: FileRef?, past seconds: Double = 4.5) async throws {
        // Opening and validating the song precedes AVPlayerItem preparation. Give
        // playback its own deadline and require progress on the original item.
        let loadDeadline = ContinuousClock.now + .seconds(8)
        while playback.phase == .loading, ContinuousClock.now < loadDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(playback.phase != .loading)
        try #require(playback.phase == .ready)
        try #require(playback.current == played)
        let player = playback.player
        let item = try #require(player.currentItem)
        // A cold simulator can still be preparing an AVPlayerItem after the
        // controller has installed it. Stop immediately for either kind of error.
        let playDeadline = ContinuousClock.now + .seconds(30)
        while playback.phase == .ready, player.currentItem === item, ContinuousClock.now < playDeadline {
            if item.status == .failed || player.status == .failed || item.error != nil || player.error != nil { break }
            if item.status == .readyToPlay, player.timeControlStatus == .playing, playback.elapsed >= seconds { break }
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
        try #require(player.currentTime().seconds >= seconds)
        try #require(playback.elapsed >= seconds)
    }

    private func expectEmptyCache(in model: AppModel) throws {
        let store = model.offlinePlayback
        #expect(!model.localPlaylists.musicCache.hasPendingWork)
        #expect(model.telegramMusicStage == nil && !store.hasAdmittedWriter && !store.pendingRemoval)
        #expect(store.entries.isEmpty && store.usedBytes == 0)
        for directory in [".staging", "entries"] {
            #expect(try FileManager.default.contentsOfDirectory(atPath: cache.appending(path: directory).path).isEmpty)
        }
    }

    @Test func wifiPlayCachesOnlyTheHeardSongAfterThreeContinuousSecondsAndSeeksOffline() async throws {
        defer { clean() }
        var admissions: [ContinuousClock.Instant] = []
        let model = try model { admissions.append(.now) }
        model.transferStart = { _ in Issue.record("Unexpected transfer"); throw CancellationError() }
        let store = model.offlinePlayback
        try #require(store.automaticallyCacheTelegramMusic && store.limitBytes == 4_000_000_000)
        let bytes = try await song(seconds: 12), source = track(bytes.count)
        let probe = MusicExportProbe(source, chat: chat, bytes: bytes, requireWiFi: true)
        model.localPlaylists.musicCache.exportService = probe
        let selected = try request(source, in: model)
        let queued = try request(track(bytes.count, message: 33), in: model)
        let opens = Opens()
        let playback = try mutedPlayer(selected.file, in: model, bytes: bytes, opens: opens)
        defer { if playback.phase != .idle { playback.close() } }
        try #require(playback.start([selected.file], at: 0))
        playback.addToQueue(queued.file)
        #expect(playback.phase == .loading && admissions.isEmpty)
        try await waitForProgress(playback, on: selected.file, past: 1)
        let item = try #require(playback.player.currentItem)
        playback.pause()
        try await waitFor { !playback.isPlaying && playback.player.timeControlStatus == .paused }
        try expectEmptyCache(in: model)
        #expect(admissions.isEmpty && model.musicOwner(id, refresh: true) == nil)
        #expect(await probe.authorizations == 0)

        // A short listen before Pause must not count towards the next uninterrupted interval.
        let resumed = ContinuousClock.now
        playback.play()
        try await waitFor { !store.entries.isEmpty }
        await model.localPlaylists.musicCache.waitForIdle()
        let admitted = try #require(admissions.first)
        #expect(admitted - resumed >= .seconds(3))
        #expect(playback.player.currentItem === item && playback.player.timeControlStatus == .playing)
        #expect(playback.current == selected.file && playback.upNext == [queued.file])
        #expect(await opens.handles == [selected.file.openPath])
        let saved = try #require(selected.existingRecording(in: model))
        #expect(model.cachedMusicEntries.map(\.id) == [saved.id] && !queued.isCached(in: model))
        #expect(saved.isAutomaticTelegram && saved.byteCount == Int64(bytes.count))
        #expect(await probe.bytesRead == bytes.count)
        #expect(await probe.lookups == 2)
        playback.close()
        await model.localPlaylists.waitForPersistence()
        await model.mediaHistory.waitForPersistence()
        #expect(model.transfers.isEmpty && model.offlineCacheJob == nil && model.musicCapture == nil)
        #expect(model.localPlaylists.playlists.isEmpty && model.mediaHistory.entries.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path).isEmpty)
        try FileManager.default.removeItem(at: root.appending(path: "Synthetic.m4a"))

        // Only the private export survives. The cold library has no chat, stream or network.
        let cold = try self.model()
        cold.telegramCache.chats.removeAll()
        cold.setIsolatedOffline(true)
        let unavailable = MusicExportProbe(source, chat: chat, bytes: bytes, change: .chat)
        cold.localPlaylists.musicCache.exportService = unavailable
        try #require(cold.cachedMusicEntries.map(\.id) == [saved.id])
        let replay = PlaybackController(model: cold, telegramCoverFetch: { _, _, _, _, _ in
            Issue.record("Offline playback requested a cover"); return nil
        }, telegramOpen: { _, _, _, _ in
            Issue.record("Offline playback opened Telegram"); throw CancellationError()
        })
        defer { replay.close() }
        replay.player.isMuted = true
        let viewer = ViewerCenter(model: cold, playback: replay) { _ in
            Issue.record("Offline playback requested a connection"); throw CancellationError()
        }
        try await viewer.openCachedMusic(saved.id)
        try await waitForProgress(replay, on: nil, past: 0.3)
        try #require(replay.offlineEntryID == saved.id && replay.session == nil && replay.canSeek)
        let url = try #require((replay.player.currentItem?.asset as? AVURLAsset)?.url)
        try #require(url.isFileURL)
        #expect(try Data(contentsOf: url) == bytes)
        replay.pause()
        replay.seek(to: 6, exact: true)
        try await waitFor { abs(replay.player.currentTime().seconds - 6) < 0.1 }
        replay.play()
        try await waitForProgress(replay, on: nil, past: 6.5)
        #expect(await unavailable.authorizations == 0)
        #expect(await unavailable.offsets.isEmpty)
        await cold.mediaHistory.waitForPersistence()
        #expect(cold.mediaHistory.entries.isEmpty && cold.transfers.isEmpty)
    }

    @Test func disablingPlayCachingPreservesCopiesAndRemovalDuringPlaybackDoesNotRefill() async throws {
        defer { clean() }
        let first = try model()
        let bytes = try await song(seconds: 12), source = track(bytes.count)
        let original = try request(source, in: first)
        let seed = MusicExportProbe(source, chat: chat, bytes: bytes)
        let saved = try await original.save(in: first, resolve: { seed }) { _, _ in }
        first.offlinePlayback.setAutomaticallyCacheTelegramMusic(false)
        #expect(original.isCached(in: first))

        var admissions = 0
        let cold = try model { admissions += 1 }
        let store = cold.offlinePlayback
        try #require(!store.automaticallyCacheTelegramMusic && cold.cachedMusicEntries.map(\.id) == [saved.id])
        store.setAutomaticallyCacheTelegramMusic(true)
        let probe = MusicExportProbe(source, chat: chat, bytes: bytes)
        cold.localPlaylists.musicCache.exportService = probe
        let played = try file(source, in: cold)
        let playback = try mutedPlayer(played, in: cold, bytes: bytes)
        defer { playback.close() }
        try #require(playback.start([played], at: 0))
        try await waitForProgress(playback, on: played)
        #expect(cold.cachedMusicEntries.map(\.id) == [saved.id])
        store.remove(saved.id)
        try await waitForProgress(playback, on: played, past: playback.elapsed + 4)
        await cold.localPlaylists.musicCache.waitForIdle()
        #expect(admissions == 0)
        #expect(await probe.authorizations == 0)
        try expectEmptyCache(in: cold)
    }

    @Test(arguments: ["metered", "unknown", "protected", "missingChat", "unknownProtection", "off", "noSpace"])
    func deniedPlayCachingDoesNotWriteOrInterruptPlayback(_ reason: String) async throws {
        defer { clean() }
        if reason == "off" { try model().offlinePlayback.setLimit(0) }
        var checks = 0
        let model = try model(free: reason == "noSpace" ? 0 : 1_000_000_000) { checks += 1 }
        if reason == "off" {
            let store = model.offlinePlayback
            try #require(store.limitBytes == 0)
            store.setAutomaticallyCacheTelegramMusic(false)
            store.setAutomaticallyCacheTelegramMusic(true)
            #expect(store.limitBytes == 0)
        }
        let bytes = try await song(seconds: 12)
        var source = track(bytes.count)
        source.isProtected = reason == "protected"
        if reason == "missingChat" { model.telegramCache.chats.removeAll() }
        if reason == "unknownProtection" {
            var partial = chat
            partial.protectionKnown = false
            model.rememberTelegramChat(partial, connection: id)
        }
        let played = try file(source, in: model)
        let probe = MusicExportProbe(source, chat: chat, bytes: bytes)
        model.localPlaylists.musicCache.exportService = probe
        let network: MediaNetwork = switch reason {
        case "metered": .metered
        case "unknown": MediaNetwork { nil }
        default: .unmetered
        }
        let playback = try mutedPlayer(played, in: model, bytes: bytes, network: network)
        defer { playback.close() }
        try #require(playback.start([played], at: 0))
        try await waitForProgress(playback, on: played)
        if reason == "noSpace" { try await waitFor { checks > 0 } }
        #expect(checks == (reason == "noSpace" ? 1 : 0))
        if reason != "noSpace" { #expect(model.musicOwner(id, refresh: true) == nil) }
        #expect(await probe.authorizations == 0)
        #expect(await probe.offsets.isEmpty)
        #expect(model.transfers.isEmpty && model.offlineCacheJob == nil)
        try expectEmptyCache(in: model)
    }

    @Test(arguments: [MusicExportProbe.Change.unknownProtection, .lateWireClose])
    func unknownFreshChatProtectionOrClosedExportWirePreventsPublication(_ change: MusicExportProbe.Change) async throws {
        defer { clean() }
        var admissions = 0
        let model = try model { admissions += 1 }
        let bytes = try await song(seconds: 12), source = track(bytes.count)
        let selected = try request(source, in: model)
        let probe = MusicExportProbe(source, chat: chat, bytes: bytes, change: change, requireWiFi: true)
        model.localPlaylists.musicCache.exportService = probe
        // The simulated default route stays on Wi-Fi even if the export wire dies.
        let playback = try mutedPlayer(selected.file, in: model, bytes: bytes, network: .unmetered)
        defer { playback.close() }
        try #require(playback.start([selected.file], at: 0))
        try await waitForProgress(playback, on: selected.file, past: 0.3)
        let item = try #require(playback.player.currentItem)
        try await waitFor { admissions > 0 && model.telegramMusicStage == nil }
        try expectEmptyCache(in: model)
        try await waitForProgress(playback, on: selected.file, past: playback.elapsed + 4)
        #expect(playback.player.currentItem === item && playback.reconnection == nil && !model.offline)
        #expect(admissions == 1)
        if change == .unknownProtection {
            #expect(await probe.chats == 1)
            #expect(await probe.lookups == 0)
            #expect(await probe.offsets.isEmpty)
        } else {
            #expect(await probe.bytesRead == bytes.count)
            #expect(await probe.lookups == 2)
            #expect(await probe.authorizations == 4)
        }
        try expectEmptyCache(in: model)
    }

    // Let an already dispatched export return real bytes even after cancellation.
    // The test, not a scheduler delay, picks the point of interruption or claim.
    @MainActor private final class HeldRead {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        var waiting: Bool { continuation != nil }
        func hold() async {
            guard !released else { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    @Test func leavingActiveFencesAutomaticExportWithoutPausingOrRestartingOnReturn() async throws {
        defer { clean() }
        var admissions = 0
        let model = try model { admissions += 1 }
        let store = model.offlinePlayback
        let bytes = try await song(seconds: 16), source = track(bytes.count)
        let played = try file(source, in: model)
        let gate = HeldRead(), opens = Opens()
        let probe = MusicExportProbe(source, chat: chat, bytes: bytes, requireWiFi: true) { await gate.hold() }
        model.localPlaylists.musicCache.exportService = probe
        let playback = try mutedPlayer(played, in: model, bytes: bytes, opens: opens)
        defer { gate.release(); playback.close() }
        try #require(playback.start([played], at: 0))
        try await waitForProgress(playback, on: played, past: 0.3)
        let player = playback.player
        let item = try #require(player.currentItem)
        try await waitFor { gate.waiting }
        let ticket = try #require(model.telegramMusicStage?.id)
        try #require(store.isAdmitted(ticket) && model.automaticTelegramWriter?.claimed == false)
        let paused = OSAllocatedUnfairLock(initialState: false)
        let observation = player.observe(\.timeControlStatus, options: [.new]) { _, change in
            if change.newValue == .paused { paused.withLock { $0 = true } }
        }
        defer { observation.invalidate() }

        // Fence on the first transition, before the outstanding read can return.
        playback.updateScenePhase(.inactive)
        #expect(!store.isAdmitted(ticket) && !store.hasAdmittedWriter && gate.waiting)
        #expect(player.currentItem === item && player.timeControlStatus == .playing)
        playback.updateScenePhase(.background)
        let backgroundStart = player.currentTime().seconds
        gate.release()
        try await waitFor { model.telegramMusicStage == nil }
        try await waitForProgress(playback, on: played, past: backgroundStart + 1)
        #expect(player.currentItem === item && model.automaticTelegramWriter == nil)
        #expect(await probe.bytesRead == bytes.count)
        try expectEmptyCache(in: model)

        playback.updateScenePhase(.active)
        try await waitForProgress(playback, on: played, past: player.currentTime().seconds + 4)
        let didPause = paused.withLock { $0 }
        #expect(!didPause && player.currentItem === item && playback.reconnection == nil)
        #expect(await opens.handles == [played.openPath])
        #expect(admissions == 1 && model.automaticTelegramWriter == nil)
        #expect(await probe.authorizations == 2)
        #expect(await probe.lookups == 1)
        #expect(await probe.offsets == [0])
        try expectEmptyCache(in: model)
    }

    enum Interruption: CaseIterable { case pause, next, clear, optOut, metered, reconnect }

    @Test(arguments: Interruption.allCases)
    func interruptedAutomaticExportDiscardsLateBytesAndNeverRetriesThisPlay(_ event: Interruption) async throws {
        defer { clean() }
        let model = try model(), store = model.offlinePlayback
        let bytes = try await song(seconds: 12), source = track(bytes.count)
        let played = try file(source, in: model)
        let gate = HeldRead()
        let probe = MusicExportProbe(source, chat: chat, bytes: bytes, requireWiFi: true) { await gate.hold() }
        model.localPlaylists.musicCache.exportService = probe
        let wifi = OSAllocatedUnfairLock(initialState: true)
        let network = MediaNetwork { wifi.withLock { $0 } }
        let playback = try mutedPlayer(played, in: model, bytes: bytes, network: network)
        defer { gate.release(); playback.close() }
        // A skip to another occurrence of the very same file must still fence the first.
        try #require(playback.start([played, played], at: 0))
        try await waitForProgress(playback, on: played, past: 0.3)
        try await waitFor { gate.waiting }
        try #require(store.hasAdmittedWriter && store.entries.isEmpty && model.telegramMusicStage != nil)
        let elapsed = playback.player.currentTime().seconds
        switch event {
        case .pause: playback.pause()
        case .next: playback.next()
        case .clear: store.clear()
        case .optOut: store.setAutomaticallyCacheTelegramMusic(false)
        case .metered: wifi.withLock { $0 = false }
        case .reconnect:
            let item = try #require(playback.player.currentItem)
            let error = EngineFailure(code: "offline", message: "", data: nil)
            NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item,
                                            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: error])
            try await waitFor { playback.player.currentItem !== item }
        }
        gate.release()
        try await waitFor { model.telegramMusicStage == nil }
        try expectEmptyCache(in: model)
        if event == .next {
            #expect(playback.index == 1)
        } else {
            if event == .pause { playback.play() }
            if event == .metered { wifi.withLock { $0 = true } }
            if event == .optOut { store.setAutomaticallyCacheTelegramMusic(true) }
            try await waitForProgress(playback, on: played, past: elapsed + 4)
            #expect(playback.index == 0 && playback.reconnection == nil)
            try expectEmptyCache(in: model)
        }
        #expect(await probe.offsets == [0])
        #expect(await probe.lookups == 1)
    }

    @Test func explicitCacheAfterPauseDrainsLatePlayReadAndStartsFreshWriter() async throws {
        defer { clean() }
        let model = try model(), store = model.offlinePlayback
        let bytes = try await song(seconds: 12), source = track(bytes.count)
        let selected = try request(source, in: model)
        let gate = HeldRead()
        let automatic = MusicExportProbe(source, chat: chat, bytes: bytes, requireWiFi: true) { await gate.hold() }
        model.localPlaylists.musicCache.exportService = automatic
        let playback = try mutedPlayer(selected.file, in: model, bytes: bytes)
        defer { gate.release(); playback.close() }
        try #require(playback.start([selected.file], at: 0))
        try await waitForProgress(playback, on: selected.file, past: 0.3)
        try await waitFor { gate.waiting }
        let cancelled = try #require(model.telegramMusicStage?.id)
        playback.pause()
        try #require(!store.isAdmitted(cancelled))

        let fresh = MusicExportProbe(source, chat: chat, bytes: bytes)
        var requested = false, finished = false
        let manual = Task { @MainActor in
            requested = true
            defer { finished = true }
            return try await selected.save(in: model, resolve: {
                let writer = try #require(model.telegramMusicStage?.id)
                #expect(writer != cancelled && store.isAdmitted(writer))
                #expect(model.automaticTelegramWriter == nil && !TelegramMusicWiFi.isActive)
                #expect(await automatic.bytesRead == bytes.count)
                return fresh
            }) { _, _ in }
        }
        defer { manual.cancel() }
        try await waitFor { requested }
        #expect(!finished && model.telegramMusicStage?.id == cancelled && store.entries.isEmpty)
        #expect(model.automaticTelegramWriter?.claimed == false)
        #expect(await fresh.authorizations == 0)
        gate.release()
        let saved = try await manual.value
        #expect(saved.id != cancelled && !saved.isAutomaticTelegram)
        #expect(await automatic.lookups == 1)
        #expect(await fresh.lookups == 2)
        #expect(await fresh.bytesRead == bytes.count)
        #expect(model.cachedMusicEntries.map(\.id) == [saved.id] && selected.isCached(in: model))
        #expect(model.telegramMusicStage == nil && !store.hasAdmittedWriter && !store.pendingRemoval)
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.appending(path: ".staging").path).isEmpty)
        let lease = try store.acquire(saved.id)
        defer { lease.release() }
        #expect(try Data(contentsOf: lease.validatedURL()) == bytes)
    }

    @Test(arguments: [true, false])
    func explicitSaveClaimsOneInFlightPlayExportDespiteNextAndOptOut(playlist: Bool) async throws {
        defer { clean() }
        let model = try model(), lists = model.localPlaylists
        let bytes = try await song(seconds: 12), source = track(bytes.count)
        let selected = try request(source, in: model)
        let gate = HeldRead()
        let probe = MusicExportProbe(source, chat: chat, bytes: bytes, requireWiFi: true) { await gate.hold() }
        lists.musicCache.exportService = probe
        let playback = try mutedPlayer(selected.file, in: model, bytes: bytes)
        defer { gate.release(); playback.close() }
        try #require(playback.start([selected.file, selected.file], at: 0))
        try await waitForProgress(playback, on: selected.file, past: 0.3)
        try await waitFor { gate.waiting }
        let stage = try #require(model.telegramMusicStage?.id)
        var manual: Task<OfflinePlaybackEntry, Error>?
        defer { manual?.cancel() }
        if playlist {
            let track = try #require(playback.playlistTrack)
            try await lists.create(name: "Keep", adding: track)
        } else {
            manual = Task { @MainActor in
                try await selected.save(in: model, resolve: {
                    Issue.record("A shared save should not start a second export"); return probe
                }) { _, _ in }
            }
        }
        try await waitFor { model.automaticTelegramWriter?.claimed == true }
        playback.next()
        model.offlinePlayback.setAutomaticallyCacheTelegramMusic(false)
        #expect(playback.index == 1 && model.offlinePlayback.isAdmitted(stage))
        gate.release()
        let result = try await manual?.value
        await lists.musicCache.waitForIdle()
        try await waitFor { model.telegramMusicStage == nil }
        let saved = try #require(selected.existingRecording(in: model))
        #expect(!saved.isAutomaticTelegram && model.cachedMusicEntries.count == 1)
        if playlist { #expect(lists.playlists.first?.tracks.first?.cachedEntry(in: model)?.id == saved.id) }
        else { #expect(result?.id == saved.id) }
        #expect(await probe.offsets == [0])
        #expect(await probe.bytesRead == bytes.count)
        #expect(await probe.lookups == 2)
    }

    @Test func optingOutOfPlayCachingStillAllowsExplicitPlaylistAdds() async throws {
        defer { clean() }
        // Count even aborted reservations. Zero capacity stops any regression before service lookup.
        var capacityChecks = 0
        let model = try model(free: 0) { capacityChecks += 1 }
        model.transferStart = { _ in Issue.record("Unexpected transfer"); throw CancellationError() }
        let store = model.offlinePlayback
        store.setAutomaticallyCacheTelegramMusic(false)
        let bytes = try await song(seconds: 12)
        try #require(!model.offline)
        try #require(!store.loadFailed)
        try #require(store.limitBytes >= Int64(bytes.count))
        @MainActor func listed(_ message: Int32) throws -> FileRef {
            var item = track(bytes.count, message: message)
            item.id.attachment = "document:\(message)"
            return try request(item, in: model).file
        }
        let played = try listed(21), queued = try listed(22), later = try listed(23)
        let opens = Opens()
        let login = try #require(model.telegramBrowseSession(played.location))
        let playback = try mutedPlayer(played, in: model, bytes: bytes, opens: opens)
        defer { playback.close() }
        try #require(playback.start([played, queued], at: 0))
        playback.addToQueue(later)
        try await waitForProgress(playback, on: played)
        try #require(model.telegramBrowseSession(played.location) == login)
        try #require(await opens.handles == [played.openPath])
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
        try expectEmptyCache(in: model)
    }

    @Test func exactPlayerMetadataSurvivesAColdReplay() async throws { try await checkCapture(lyricsFirst: true) }
    @Test func delayedPlayerMetadataSurvivesAColdReplay() async throws { try await checkCapture(lyricsFirst: false) }
    @Test func addImmediatelyFollowedByNextRetainsOnlyTheSelectedSong() async throws {
        try await checkCapture(lyricsFirst: true, advance: true)
    }

    private func checkCapture(lyricsFirst: Bool, advance: Bool = false) async throws {
        defer { clean() }
        let first = try model()
        first.offlinePlayback.setAutomaticallyCacheTelegramMusic(false)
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
