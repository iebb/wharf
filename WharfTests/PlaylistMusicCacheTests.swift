#if DEBUG
import AVFoundation
import CryptoKit
import Foundation
import Testing
@testable import Wharf
@testable import WharfTelegram

/// Real playlist persistence and export verification, but only a synthetic
/// login, a generated tone and the same pinned transport probe as manual Save.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct PlaylistMusicCacheTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let id = UUID()
    private let chat = TelegramChat(peer: TelegramPeer(kind: .channel, id: 71622001, accessHash: 528910071),
                                    kind: .supergroup, title: "Fixture room", isArchived: false, isForum: true,
                                    isProtected: false, canSendMedia: false)
    private var archive: URL { root.appending(path: "Support/LocalPlaylists/playlists-v1.json") }

    private func clean() {
        UserDefaults.standard.removePersistentDomain(forName: id.uuidString)
        try? FileManager.default.removeItem(at: root)
    }

    private func library(knownChat: Bool = true) throws -> AppModel {
        let model = AppModel(isolatedRoot: root)
        let defaults = try #require(UserDefaults(suiteName: id.uuidString))
        model.offlinePlayback = OfflinePlaybackStore(root: root.appending(path: "Private"), defaults: defaults,
                                                     capacity: { _ in 1_000_000_000 })
        model.connections = [Connection(id: id, name: "Fixture", service: .telegram, address: "Test listener", port: nil,
                                        user: "101", share: "", startFolder: "", guest: false, usesPrivateKey: false,
                                        hostKey: "", fingerprint: "")]
        if knownChat { model.rememberTelegramChat(chat, connection: id) }
        return model
    }

    private func tone() async throws -> Data {
        let file = root.appending(path: "Generated.m4a")
        try await DebugMediaFixtures.writeAudio(to: file, seconds: 2, frequency: 330, tags: [])
        return try Data(contentsOf: file)
    }

    private func item(_ count: Int, revision: String = "fixture original revision", document: Int64 = 71293002,
                      message: Int32 = 82159002) -> TelegramMediaItem {
        let folder = TelegramFolder(peer: chat.peer, topicID: 11)
        let media = TelegramMediaID(folder: folder, messageID: message, attachment: "document:\(document)")
        var audio = TelegramAudioMetadata(title: "Westward", artist: "Test Tones", revisionKey: revision)
        audio.rendition = TelegramAudioRendition(accountID: 101, generation: 1, revision: revision)
        return TelegramMediaItem(id: media, kind: .audio, fileName: "Same.m4a", originalName: "Same.m4a",
                                 size: Int64(count), mimeType: "audio/mp4", date: Date(timeIntervalSince1970: 100),
                                 hasThumbnail: false, isProtected: false, audio: audio)
    }

    private func draft(_ item: TelegramMediaItem, in model: AppModel) throws -> LocalPlaylistTrack {
        let path = try TelegramRoute.folder(item.id.folder).component()
        let location = LocationRef.connection(id)
        let row = try TelegramEngineAdapter.engineItem(item, root: path, session: model.telegramBrowseSession(location))
        let file = FileRef(row, location: location, directory: path)
        return try #require(model.localPlaylists.track(for: file))
    }

    private func occupyWriter(_ store: OfflinePlaybackStore) throws -> UUID {
        try store.begin(name: "Busy.m4a", mediaKind: .audio, scope: "busy",
                        revision: String(repeating: "a", count: 64), expectedBytes: 1).id
    }

    @Test func createAddAndDuplicateShareOneExportAndRestoreWithoutChatOrService() async throws {
        defer { clean() }
        let model = try library(), playlists = model.localPlaylists, cache = playlists.musicCache
        let data = try await tone(), original = item(data.count)
        let probe = MusicExportProbe(original, chat: chat, bytes: data)
        cache.exportService = probe
        let source = try draft(original, in: model)
        let existing = try await playlists.create(name: "Existing")
        let busy = try occupyWriter(model.offlinePlayback)
        try await playlists.create(name: "New", adding: source)
        try await playlists.add(source, to: existing)
        let waiting = playlists.playlists.flatMap(\.tracks)
        #expect(waiting.count == 2 && waiting[0].id != waiting[1].id)
        #expect(waiting.allSatisfy { cache.status(for: $0) == .waiting && $0.cacheRequest(in: model) == nil })
        #expect(await probe.chats == 0)
        model.offlinePlayback.abort(busy)
        await cache.waitForIdle()
        let saved = try #require(model.cachedMusicEntries.first)
        #expect(saved.musicInfo?.sourceVersion != nil)
        #expect(waiting.allSatisfy { $0.cachedEntry(in: model) == saved && cache.status(for: $0) == .ready })
        try await playlists.create(name: "Already cached", adding: source)
        await cache.waitForIdle()
        #expect(await probe.offsets == [0])
        #expect(await probe.lookups == 2)
        #expect(model.offlinePlayback.usedBytes == Int64(data.count) && model.offlinePlayback.entries.count == 1)
        let json = String(decoding: try Data(contentsOf: archive), as: UTF8.self)
        let token = try #require(original.audio?.rendition?.id.uuidString)
        for secret in [token, saved.scope, chat.title, "tg1-", "accessHash", "528910071", "fixture original revision",
                       "Test listener", "draftSource", "draftBinding", root.path] {
            #expect(!json.contains(secret))
        }

        let cold = try library(knownChat: false)
        await cold.localPlaylists.waitForPersistence()
        let list = try #require(cold.localPlaylists.playlists.first)
        let selection = try await cold.localPlaylists.selection(list, startingAt: nil)
        let entry = try #require(selection.entries.first)
        #expect(entry.file.location == .connection(id) && entry.file.telegramSource == nil)
        #expect(entry.login != nil && entry.available(in: cold) && !entry.track.needsSourceChat(in: cold))
        #expect(entry.track.cachedEntry(in: cold) == saved)
        #expect(!cold.localPlaylists.musicCache.hasPendingWork && !cold.localPlaylists.musicCache.canRetry(entry.track))
        cold.revokeTelegramMessage(id, media: original.id)
        #expect(!entry.available(in: cold) && entry.track.cachedEntry(in: cold) == nil)
        #expect(cold.localPlaylists.playlists.count == 3)
    }

    @Test func manualSaveFindsOldPlaylistButNotNeighborOrChangedRendition() async throws {
        defer { clean() }
        let model = try library(), playlists = model.localPlaylists
        let data = try await tone(), original = item(data.count)
        let source = try draft(original, in: model)
        model.offlinePlayback.setLimit(0)
        try await playlists.create(name: "Original", adding: source)
        let saved = try #require(playlists.playlists.first?.tracks.first)
        #expect(playlists.musicCache.status(for: saved) == .off && !playlists.musicCache.canRetry(saved))
        #expect(model.musicOwner(id) == nil && !playlists.musicCache.hasPendingWork)
        let originalData = try Data(contentsOf: archive)
        model.offlinePlayback.setLimit(1_000_000_000)
        #expect(!playlists.musicCache.hasPendingWork && model.offlinePlayback.entries.isEmpty)
        let action = try #require(source.cacheRequest(in: model))
        let probe = MusicExportProbe(original, chat: chat, bytes: data)
        let entry = try await action.save(in: model, resolve: { probe }) { _, _ in }
        #expect(saved.cachedEntry(in: model) == entry)
        #expect(try Data(contentsOf: archive) == originalData)
        for other in [item(data.count, revision: "edited"), item(data.count, document: 7),
                      item(data.count, message: 3), item(data.count + 1)] {
            let different = try draft(other, in: model).saved(in: model)
            #expect(different.cachedEntry(in: model) == nil)
        }
        let cold = try library(knownChat: false)
        await cold.localPlaylists.waitForPersistence()
        #expect(cold.localPlaylists.playlists.first?.tracks.first?.cachedEntry(in: cold) == entry)
        cold.telegramCache.invalidateBrowseSession(id)
        #expect(saved.cachedEntry(in: cold) == nil)
        await cold.localPlaylists.waitForPersistence()
    }

    @Test func olderManualExportNeedsExactLiveProofBeforeColdReuse() async throws {
        defer { clean() }
        let model = try library(), store = model.offlinePlayback
        let data = try await tone(), original = item(data.count)
        let source = try draft(original, in: model)
        let unlinked = try source.saved(in: model)
        let owner = try #require(model.musicOwner(id, create: true))
        let revision = try #require(original.audio?.revisionKey)
        let scope = PlayedMusicPolicy.telegramScope(owner: owner, media: original.id, revision: revision)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let ticket = try store.begin(name: original.fileName, mediaKind: .audio, scope: scope, revision: digest,
                                     expectedBytes: original.size, stageExtension: "m4a")
        defer { store.abort(ticket.id) }
        try data.write(to: ticket.file)
        let info = CachedMusicInfo(title: "Westward", artist: nil, duration: 2, thumbnail: nil)
        let prior = try store.finish(ticket.id, verifiedBytes: original.size, contentDigest: digest, musicInfo: info)
        #expect(unlinked.cachedEntry(in: model) == nil)
        #expect(source.cachedEntry(in: model) == prior)
        try await model.localPlaylists.create(name: "Already saved", adding: source)
        #expect(!model.localPlaylists.musicCache.hasPendingWork)
        let cold = try library(knownChat: false)
        await cold.localPlaylists.waitForPersistence()
        #expect(cold.localPlaylists.playlists.first?.tracks.first?.cachedEntry(in: cold) == prior)
    }

    @Test func interruptedExportKeepsRowAndExplicitRetryDoesNotAddAgain() async throws {
        defer { clean() }
        let model = try library(), lists = model.localPlaylists, cache = lists.musicCache
        let data = try await tone(), original = item(data.count)
        let broken = MusicExportProbe(original, chat: chat, bytes: data, change: .truncated)
        cache.exportService = broken
        let playlist = try await lists.create(name: "Existing")
        try await lists.add(draft(original, in: model), to: playlist)
        await cache.waitForIdle()
        let row = try #require(lists.playlists.first?.tracks.first)
        #expect(await broken.offsets == [0])
        #expect(cache.status(for: row) == .failed && cache.canRetry(row) && row.cachedEntry(in: model) == nil)
        #expect(!model.offlinePlayback.hasAdmittedWriter && model.offlinePlayback.entries.isEmpty)
        let archiveBeforeRetry = try Data(contentsOf: archive)
        let good = MusicExportProbe(original, chat: chat, bytes: data)
        cache.exportService = good
        cache.retry(row)
        cache.retry(row)
        await cache.waitForIdle()
        #expect(await good.offsets == [0])
        #expect(cache.status(for: row) == .ready && !cache.canRetry(row))
        #expect(lists.playlists.first?.tracks == [row])
        #expect(try Data(contentsOf: archive) == archiveBeforeRetry)
    }

    @Test func joiningAnExistingManualSaveDoesNotRestartItAfterCancellation() async throws {
        defer { clean() }
        let model = try library(), store = model.offlinePlayback, lists = model.localPlaylists
        let original = item(400), source = try draft(original, in: model)
        let probe = MusicExportProbe(original, chat: chat, bytes: Data(count: 400))
        lists.musicCache.exportService = probe
        let owner = try #require(model.musicOwner(id, create: true))
        let revision = try #require(original.audio?.revisionKey)
        let scope = PlayedMusicPolicy.telegramScope(owner: owner, media: original.id, revision: revision)
        let ticket = try store.begin(name: original.fileName, mediaKind: .audio, scope: scope,
                                     revision: PlayedMusicPolicy.fingerprint([scope]), expectedBytes: 400, stageExtension: "m4a")
        model.telegramMusicStage = (ticket.id, scope)
        try await lists.create(name: "Shared export", adding: source)
        let row = try #require(lists.playlists.first?.tracks.first)
        #expect(lists.musicCache.status(for: row) == .waiting)
        model.telegramMusicStage = nil
        store.abort(ticket.id)
        await lists.musicCache.waitForIdle()
        #expect(await probe.chats == 0)
        #expect(lists.musicCache.status(for: row) == .failed && lists.musicCache.canRetry(row))
    }

    @Test func cacheLimitAndActiveCancelPreserveMembershipAndReleaseTheWriter() async throws {
        defer { clean() }
        let model = try library(), lists = model.localPlaylists, cache = lists.musicCache
        let original = item(400), source = try draft(original, in: model)
        let probe = MusicExportProbe(original, chat: chat, bytes: Data(count: 400)) { [weak model] in
            guard let model else { return }
            let cache = model.localPlaylists.musicCache
            #expect(cache.status(for: source) == .caching(0))
            #expect(model.offlinePlayback.hasAdmittedWriter)
            cache.cancel(source)
            #expect(!model.offlinePlayback.hasAdmittedWriter)
        }
        cache.exportService = probe
        model.offlinePlayback.setLimit(399)
        try await lists.create(name: "Over limit", adding: source)
        await cache.waitForIdle()
        let row = try #require(lists.playlists.first?.tracks.first)
        #expect(await probe.chats == 0)
        #expect(cache.status(for: row) == .failed)
        model.offlinePlayback.setLimit(400)
        cache.retry(row)
        await cache.waitForIdle()
        #expect(await probe.offsets == [0])
        #expect(cache.canRetry(row) && cache.status(for: row) == nil)
        #expect(model.telegramMusicStage == nil && model.offlinePlayback.usedBytes == 0)
        #expect(lists.playlists.first?.tracks == [row])
    }

    @Test func freshPermissionDenialNeverExportsOrOffersStaleRetry() async throws {
        defer { clean() }
        let model = try library(), playlists = model.localPlaylists, cache = playlists.musicCache
        let original = item(400)
        let denied = MusicExportProbe(original, chat: chat, bytes: Data(count: 400), change: .message)
        cache.exportService = denied
        try await playlists.create(name: "Keep", adding: draft(original, in: model))
        await cache.waitForIdle()
        let row = try #require(playlists.playlists.first?.tracks.first)
        cache.retry(row)
        await cache.waitForIdle()
        #expect(await denied.lookups == 1)
        #expect(await denied.offsets.isEmpty)
        #expect(!cache.canRetry(row) && cache.status(for: row) == .failed && row.cachedEntry(in: model) == nil)
        #expect(!model.offlinePlayback.hasAdmittedWriter && model.offlinePlayback.entries.isEmpty)
    }

    @Test(arguments: ["cancel", "clear", "off", "revoke", "retire", "delete", "remove", "session"])
    func waitingCannotOutliveItsAuthorizationOrLastMembership(_ event: String) async throws {
        defer { clean() }
        let model = try library(), playlists = model.localPlaylists, cache = playlists.musicCache
        let original = item(400), store = model.offlinePlayback
        let probe = MusicExportProbe(original, chat: chat, bytes: Data(count: 400))
        cache.exportService = probe
        let busy = try occupyWriter(store)
        let playlist = try await playlists.create(name: "Waiting", adding: draft(original, in: model))
        let row = try #require(playlists.playlists.first?.tracks.first)
        #expect(cache.status(for: row) == .waiting && cache.hasPendingWork)
        switch event {
        case "cancel": cache.cancel(row)
        case "clear": store.clear()
        case "off": store.setLimit(0); store.setLimit(1_000_000_000)
        case "revoke": model.revokeTelegramMessage(id, media: original.id)
        case "retire": playlists.retireTelegram(id)
        case "delete": try await playlists.delete(playlist)
        case "remove": try await playlists.remove(row.id, from: playlist)
        default: model.telegramCache.invalidateBrowseSession(id)
        }
        store.abort(busy)
        await cache.waitForIdle()
        await playlists.waitForPersistence()
        #expect(await probe.chats == 0)
        #expect(!cache.hasPendingWork && store.entries.isEmpty && model.telegramMusicStage == nil)
        #expect(cache.canRetry(row) == (event == "cancel"))
        if !["delete", "remove", "retire"].contains(event) { #expect(playlists.playlists.first?.tracks == [row]) }
    }

    @Test func localMembershipAndFailedPlaylistWriteNeverAdmitAnExport() async throws {
        defer { clean() }
        let model = try library(), playlists = model.localPlaylists
        let local = model.localRoot.appending(path: "Tone.m4a")
        let bytes = Data(repeating: 9, count: 100)
        try bytes.write(to: local)
        let version = try #require(DownloadDestination.version(at: local))
        let file = FileRef(location: .local, directory: "", name: local.lastPathComponent, size: version.size)
        let track = try #require(LocalPlaylistTrack(id: file.id, local: file, version: version, title: nil, artist: nil))
        let list = try await playlists.create(name: "On device", adding: track)
        #expect(try Data(contentsOf: local) == bytes)
        #expect(playlists.musicCache.status(for: track) == nil)
        let original = item(400)
        let probe = MusicExportProbe(original, chat: chat, bytes: Data(count: 400))
        playlists.musicCache.exportService = probe
        let source = try draft(original, in: model)
        try FileManager.default.removeItem(at: archive)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
        await #expect(throws: LocalPlaylistError.saveFailed) { try await playlists.add(source, to: list) }
        await #expect(throws: LocalPlaylistError.saveFailed) { try await playlists.create(name: "Not written", adding: source) }
        await playlists.musicCache.waitForIdle()
        #expect(await probe.chats == 0)
        #expect(model.musicOwner(id) == nil && model.offlinePlayback.entries.isEmpty)
        #expect(playlists.playlists.count == 1 && playlists.playlists.first?.tracks.count == 1)
    }
}
#endif
