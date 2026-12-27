#if DEBUG
import Foundation
import Testing
@testable import Wharf
@testable import WharfTelegram

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct MusicCacheReviewTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let a = UUID(), b = UUID()
    private let chat = TelegramChat(peer: TelegramPeer(kind: .channel, id: 15, accessHash: 123), kind: .supergroup,
                                    title: "Fixture", isArchived: false, isForum: false, isProtected: false, canSendMedia: false)
    private let revision = String(repeating: "a", count: 64)

    private func clean() {
        UserDefaults.standard.removePersistentDomain(forName: b.uuidString)
        try? FileManager.default.removeItem(at: root)
    }

    private func library(knownChat: Bool = true, capacity: Int64 = 20_000_000_000) throws -> AppModel {
        let model = AppModel(isolatedRoot: root)
        let defaults = try #require(UserDefaults(suiteName: b.uuidString))
        model.offlinePlayback = OfflinePlaybackStore(root: root.appending(path: "Private"), defaults: defaults,
                                                     capacity: { _ in capacity })
        model.connections = [a, b].map { id in
            Connection(id: id, name: "Fixture", service: .telegram, address: "Test", port: nil, user: id == b ? "101" : "202",
                       share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")
        }
        if knownChat {
            for id in [a, b] { model.rememberTelegramChat(chat, connection: id) }
        }
        return model
    }

    private func seed(_ model: AppModel) throws -> OfflinePlaybackEntry {
        let owner = try #require(model.musicOwner(a, create: true))
        let scope = PlayedMusicPolicy.telegramScope(owner: owner, peer: chat.peer, recording: "cached")
        let store = model.offlinePlayback
        let ticket = try store.begin(name: "Old.m4a", mediaKind: .audio, scope: scope, revision: revision, expectedBytes: 6)
        defer { store.abort(ticket.id) }
        try Data(count: 6).write(to: ticket.file)
        return try store.finish(ticket.id, verifiedBytes: 6)
    }

    private func draft(_ message: Int32, on id: UUID, in model: AppModel, name: String = "Same.m4a") throws
        -> (track: LocalPlaylistTrack, item: TelegramMediaItem) {
        let location = LocationRef.connection(id)
        let login = try #require(model.telegramBrowseSession(location))
        let owner = try #require(login.ownerID)
        let folder = TelegramFolder(peer: chat.peer)
        let media = TelegramMediaID(folder: folder, messageID: message, attachment: "document:900")
        var audio = TelegramAudioMetadata(title: "Fixture", artist: "Test", revisionKey: revision)
        audio.rendition = TelegramAudioRendition(accountID: owner, generation: login.generation, revision: revision)
        let item = TelegramMediaItem(id: media, kind: .audio, fileName: name, size: 8, mimeType: "audio/mp4",
                                     date: Date(timeIntervalSince1970: 100), hasThumbnail: false, isProtected: false, audio: audio)
        let path = try TelegramRoute.folder(folder).component()
        let row = try TelegramEngineAdapter.engineItem(item, root: path, session: login)
        let file = FileRef(row, location: location, directory: path)
        let track = try #require(model.localPlaylists.track(for: file))
        return (track, item)
    }

    @Test func cachePressureAndDevicePressureOfferDifferentRemedies() throws {
        defer { clean() }
        // Scale the 600 + 500 > 1000 case down to six and five bytes.
        let model = try library(capacity: PlayedMusicPolicy.headroom + 4)
        let store = model.offlinePlayback
        store.setLimit(10)
        let entry = try seed(model)
        let lease = try store.acquire(entry.id)
        defer { lease.release() }
        func refusal(_ size: Int64, expecting reason: OfflinePlaybackStoreError, headroom: Int64 = 0) throws -> (message: String, offerStorage: Bool) {
            do {
                let ticket = try store.begin(name: "New.m4a", mediaKind: .audio, scope: "incoming", revision: revision,
                                             expectedBytes: size, diskHeadroom: headroom)
                store.abort(ticket.id)
                Issue.record("Expected admission to fail")
                return ("", false)
            } catch let error as OfflinePlaybackStoreError {
                #expect(error == reason)
                return TelegramCacheAction.spaceRecovery(error, store: store, bytes: size)
            }
        }
        let pinned = try refusal(5, expecting: .insufficientRoom)
        #expect(pinned.message == String(localized: "Not enough room in Music Cache. Close the player or increase the cache limit in Settings, then try again."))
        #expect(pinned.offerStorage)
        store.setLimit(8_000_000_000)
        let maximum = try refusal(7_999_999_995, expecting: .insufficientRoom)
        #expect(maximum.message == String(localized: "Not enough room in Music Cache. Close the player, then try again."))
        #expect(!maximum.offerStorage)
        let disk = try refusal(5, expecting: .insufficientSpace, headroom: PlayedMusicPolicy.headroom)
        #expect(disk.message == String(localized: "Free up space on this device, then try again."))
        #expect(!disk.offerStorage && store.entries == [entry])
    }

    @Test func foregroundResetDropsTheRequestAndWarningNamesNoContent() async throws {
        defer { clean() }
        let model = try library()
        await model.localPlaylists.waitForPersistence()
        // Also make admission impossible, even if cancellation regresses.
        model.offlinePlayback.setLimit(1)
        let track = try draft(1, on: b, in: model).track
        let request = try #require(track.cacheRequest(in: model))
        let action = TelegramCacheAction()
        action.start(request, in: model) { Issue.record("No export should be attempted") }
        #expect(action.busy && action.file != nil)
        let warning = TelegramCacheAction.foregroundWarning
        #expect(warning == String(localized: "Leaving this chat, switching apps, refreshing or searching cancels caching."))
        #expect(!warning.contains(chat.title) && !warning.contains(request.file.name))
        action.reset()
        #expect(!action.busy && action.file == nil && action.problem == nil)
        #expect(!model.offlinePlayback.hasAdmittedWriter && model.offlinePlayback.entries.isEmpty)
    }

    enum Choice: CaseIterable, Sendable { case cancelQueued, clear, remove, reduce, turnOff, signOutA }

    @Test(arguments: Choice.allCases)
    func activeAndWaitingJobsRespectTheSelectedScope(_ choice: Choice) async throws {
        defer { clean() }
        let model = try library(), lists = model.localPlaylists, store = model.offlinePlayback
        let cache = lists.musicCache
        let entry = try seed(model)
        let blocker = try store.begin(name: "Busy.m4a", mediaKind: .audio, scope: "busy", revision: revision, expectedBytes: 1)
        defer { store.abort(blocker.id) }
        let first = try draft(1, on: b, in: model)
        let list = try await lists.create(name: "Test", adding: first.track)
        try await lists.add(draft(2, on: b, in: model).track, to: list)
        if choice == .signOutA {
            try await lists.add(draft(3, on: b, in: model).track, to: list)
            try await lists.add(draft(4, on: a, in: model).track, to: list)
        }
        let rows = try #require(lists.playlists.first?.tracks)
        try #require(rows.count == (choice == .signOutA ? 4 : 2))
        let running = rows[0], waiting = rows[1]
        if choice == .signOutA {
            cache.cancel(rows[2])
            #expect(PlaylistSongStatus(track: rows[2], playable: true, model: model).action == .cache)
        }
        // The deterministic read callback suspends the sole writer. Truncation
        // ends the fake export before any media decoding if not canceled.
        let closing = a
        let probe = MusicExportProbe(first.item, chat: chat, bytes: Data(count: 8), change: .truncated) { [weak model] in
            guard let model else { Issue.record("Library was released"); return }
            let cache = model.localPlaylists.musicCache, store = model.offlinePlayback
            let active = PlaylistSongStatus(track: running, playable: true, model: model)
            let queued = PlaylistSongStatus(track: waiting, playable: true, model: model)
            #expect(active.title == String(localized: "Caching…") && active.action == .cancel)
            #expect(queued.spoken == String(localized: "Queued") && queued.action == .cancel && queued.progress == nil)
            let warning = String(localized: "This also cancels current and queued cache transfers. The tracks will stay in your playlists.")
            #expect(CachedMusicConfirmation.transferWarning(current: store.hasAdmittedWriter, queued: store.hasQueuedTransfers) == warning)
            for prompt in [CachedMusicConfirmation.clear, .turnOff, .reduce(1), .stopTransfer(100)] {
                #expect(prompt.message(playing: false, stopsTransfer: store.hasAdmittedWriter, queued: store.hasQueuedTransfers).hasSuffix(warning))
            }
            // Dismissing a confirmation applies nothing, including to the queue.
            #expect(cache.status(for: running) == .caching(0) && cache.status(for: waiting) == .waiting)
            switch choice {
            case .clear: store.clear()
            case .remove: store.remove(entry.id)
            case .reduce: store.setLimit(100)
            case .turnOff: store.setLimit(0)
            case .signOutA, .cancelQueued:
                if choice == .signOutA {
                    // This is signOutTelegram's synchronous local withdrawal,
                    // without invoking the registry, logOut or a real account.
                    model.telegramCache.closing.insert(closing)
                    #expect(!store.entries.contains(entry))
                    #expect(cache.status(for: rows[3]) == nil && !cache.canRetry(rows[3]))
                    #expect(cache.status(for: waiting) == .waiting)
                    #expect(PlaylistSongStatus(track: rows[2], playable: true, model: model).action == .cache)
                }
                cache.cancel(waiting)
                #expect(cache.canRetry(waiting) && cache.status(for: waiting) == nil)
                #expect(store.isAdmitted(model.telegramMusicStage?.id ?? entry.id) && cache.status(for: running) == .caching(0))
            }
            #expect(!store.hasQueuedTransfers)
        }
        cache.exportService = probe
        store.abort(blocker.id)
        // Before yielding to the first job there is only queued work.
        #expect(!store.hasAdmittedWriter && store.hasQueuedTransfers)
        let prompt = CachedMusicConfirmation.changingLimit(to: 100, in: store, stopsTransfer: store.hasQueuedTransfers)
        #expect(prompt == .stopTransfer(100))
        #expect(prompt?.message(playing: false, stopsTransfer: false, queued: true).hasSuffix(
            String(localized: "This also cancels queued cache transfers. The tracks will stay in your playlists.")) == true)
        await cache.waitForIdle()
        #expect(await probe.offsets == [0])
        #expect(lists.playlists.first?.tracks == rows)
        #expect(!cache.hasPendingWork && !store.hasAdmittedWriter)
        if choice == .cancelQueued || choice == .signOutA {
            #expect(cache.canRetry(waiting) && cache.status(for: running) == .failed)
        } else {
            #expect(!cache.canRetry(waiting) && !cache.canRetry(running))
        }
    }

    @Test func clearPreservesDownloadsAndSavedTimingAndShowsOnlyApplicableSourceGuidance() async throws {
        defer { clean() }
        let model = try library(), lists = model.localPlaylists, store = model.offlinePlayback
        let file = model.localRoot.appending(path: "Same.m4a")
        let bytes = Data(repeating: 7, count: 8)
        try bytes.write(to: file)
        let sync = SyncedLyricsStore(applicationSupport: root.appending(path: "Support"))
        let version = SyncedLyricsStore.Version.complete(size: 8, sha256: Data(count: 32))
        let recording = SyncedLyricsStore.Recording(scope: "fixture", id: "track", version: version, currentVersion: { version })
        let original = SyncedLyricsStore.Original(source: .embedded, text: "Test", lines: [.init(sequence: 0, text: "Test", time: nil)])
        let saved = try await sync.synchronize(recording, original: original, producer: .init(modelVersion: "test", algorithmVersion: 1),
                                               currentOriginal: { original }) {
            .init(duration: 2, lines: [.init(start: 0, end: 1, words: [.init(location: 0, length: 4, start: 0, end: 1)])])
        }
        store.setLimit(0)
        let list = try await lists.create(name: "Test", adding: draft(1, on: b, in: model).track)
        try await lists.add(draft(2, on: b, in: model, name: "Unsupported.wav").track, to: list)
        let row = try #require(lists.playlists.first?.tracks.first)
        let unsupported = try #require(lists.playlists.first?.tracks.last)
        store.setLimit(1_000_000_000)
        _ = try seed(model)
        #expect(lists.musicCache.canRetry(row))
        store.clear()
        #expect(!lists.musicCache.canRetry(row) && !lists.musicCache.hasPendingWork && store.entries.isEmpty)
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try await sync.load(recording) == saved)
        let hint = String(localized: "In the original chat, open the track’s menu and choose Cache for Offline Playback if available.")
        #expect(PlaylistSongStatus(track: row, playable: true, model: model).detail == hint)
        let cold = try library(knownChat: false)
        await cold.localPlaylists.waitForPersistence()
        let restored = try #require(cold.localPlaylists.playlists.first)
        #expect(restored.tracks == [row, unsupported])
        #expect(row.needsSourceChat(in: cold))
        #expect(PlaylistSongStatus(track: row, playable: true, model: cold).detail == nil)
        cold.rememberTelegramChat(chat, connection: b)
        let available = await cold.localPlaylists.availability(in: restored)
        let status = PlaylistSongStatus(track: row, playable: available.contains(row.id), model: cold)
        #expect(status.spoken.contains(hint) && status.action == nil)
        #expect(PlaylistSongStatus(track: unsupported, playable: true, model: cold).detail == nil)
        #expect(PlaylistSongStatus(track: row, playable: nil, model: cold).detail == nil)
        #expect(PlaylistSongStatus(track: row, playable: false, model: cold).detail == nil)
        cold.setIsolatedOffline(true)
        #expect(PlaylistSongStatus(track: row, playable: true, model: cold).detail == nil)
        cold.setIsolatedOffline(false)
        cold.telegramCache.closing.insert(b)
        #expect(PlaylistSongStatus(track: row, playable: true, model: cold).detail == nil)
        #expect(!cold.localPlaylists.musicCache.hasPendingWork)
    }

    @Test func selectingOnePageDoesNotSelectALaterFile() {
        let rows = (1...101).map { number in
            TelegramRow(item: EngineItem(name: "Same.jpg", path: "message-\(number)", isDir: false, size: 8, hasSize: true), kind: .file)
        }
        let first = Array(rows.prefix(100))
        let select = TelegramFileSelection.command(allSelected: false, morePages: true)
        #expect(select.label == String(localized: "Select All Loaded Files"))
        #expect(select.hint == String(localized: "Scroll to load more files, then select again."))
        let selection = TelegramFileSelection.ids(in: first)
        let deselect = TelegramFileSelection.command(allSelected: true, morePages: true)
        #expect(deselect.label == String(localized: "Deselect All") && deselect.hint.isEmpty)
        #expect(TelegramFileSelection.targets(selection, in: rows) == first)
        let all = TelegramFileSelection.ids(in: rows)
        let last = TelegramFileSelection.command(allSelected: selection == all, morePages: false)
        #expect(last.label == String(localized: "Select All") && last.hint.isEmpty)
        #expect(TelegramFileSelection.targets(all, in: rows).count == 101)
    }
}
#endif
