import AVFoundation
import Foundation
import Testing
import WharfTelegram
@testable import Wharf

@MainActor
struct MusicHomeTests {
    @Test func shelfFallbackNeverOverwritesTheExplicitChoice() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        func read() -> MusicHomeLayout { MusicHomeLayout(saved: defaults.string(forKey: MusicHomeLayout.key)) }
        #expect(read() == .trackList)
        #expect(MusicHomeLayout(saved: "unknown") == .trackList)
        defaults.set(MusicHomeLayout.recordShelf.rawValue, forKey: MusicHomeLayout.key)
        #expect(!read().usesShelf(width: 320, single: false, accessibility: false, minimumTitle: 94))
        #expect(!read().usesShelf(width: 440, single: true, accessibility: true, minimumTitle: 94))
        #expect(read().usesShelf(width: 402, single: false, accessibility: false, minimumTitle: 94))
        #expect(read() == .recordShelf)
        #expect(MusicHomeLayout.allCases.map(\.symbol) == ["list.bullet", "square.grid.2x2"])
    }

    @Test func oneHistorySequenceDrivesBothLayoutsAndOnlyEligibleSearchResultsCanQueue() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let history = model.mediaHistory
        await history.waitForPersistence()
        await model.localPlaylists.waitForPersistence()
        func page(_ query: String = "") -> MusicHomeContent { MusicHomeContent(model: model, query: query) }
        #expect(page().scope == .empty)
        let playlist = try await model.localPlaylists.create(name: "A local list")
        #expect(page().scope == .playlists)
        #expect(page().playlists.map(\.id) == [playlist])
        for name in ["A", "B", "C"] {
            let file = FileRef(location: .local, directory: "", name: name + ".m4a", size: 3)
            try Data([1, 2, 3]).write(to: model.localRoot.appending(path: file.name))
            let version = try #require(HistoryFile.version(file, root: model.localRoot))
            let session = UUID()
            history.begin(file, id: session)
            history.loaded(id: session, version: version, unprotected: true, title: name,
                           artist: name == "B" ? nil : "Together", duration: 123, seekable: true)
            history.sample(id: session, status: .playing, elapsed: 1)
            history.end(session)
            if name == "A" {
                #expect(page().hasSinglePlay)
                #expect(page().batch == nil)
            }
        }
        let all = page()
        #expect(all.scope == .history)
        #expect(all.songs.map(\.title) == ["C", "B", "A"])
        #expect(all.batch?.map(\.id) == all.songs.map(\.id))
        let visible = [all.songs[2].id, all.songs[1].id]
        #expect(all.anchor(visible: visible, atTop: false) == all.songs[1].id)
        #expect(all.anchor(visible: visible, atTop: true) == nil)
        #expect(page("Together").batch?.map(\.title) == ["C", "A"])
        #expect(page("absent").scope == .noResults)
        history.clear(.music)
        #expect(page().scope == .playlists)
        await history.waitForPersistence()
    }

    @Test func cachedRowsRequireALiveOwnerAndDoNotCreateHistoryOrQueueActions() async throws {
        guard PlayedMusicPolicy.manualAvailable else { return }
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = URL.temporaryDirectory.appending(path: name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let model = AppModel(isolatedRoot: root)
        let store = OfflinePlaybackStore(root: root.appending(path: "Store"), defaults: defaults, capacity: { _ in 1_000 })
        model.offlinePlayback = store
        let connection = Connection(id: UUID(), name: "Example", service: .webdav, address: "", port: nil,
                                    user: "", share: "", startFolder: "", guest: false, usesPrivateKey: false,
                                    hostKey: "", fingerprint: "")
        model.connections = [connection]
        let owner = try #require(model.musicOwner(connection.id, create: true))
        await model.mediaHistory.waitForPersistence()
        await model.localPlaylists.waitForPersistence()
        for title in ["One", "Two"] {
            let file = FileRef(location: .connection(connection.id), directory: "", name: title + ".m4a", size: 4)
            let scope = PlayedMusicPolicy.scope(owner: owner, file: file)
            let ticket = try store.begin(name: file.name, mediaKind: .audio, scope: scope,
                                         revision: String(repeating: "a", count: 64), expectedBytes: 4)
            try Data([1, 2, 3, 4]).write(to: ticket.file)
            _ = try store.finish(ticket.id, verifiedBytes: 4)
        }
        let cache = MusicHomeContent(model: model, query: "")
        #expect(cache.scope == .cache)
        #expect(cache.songs.count == 2)
        #expect(cache.songs.map(\.id) == model.cachedMusicEntries.map(\.id))
        #expect(cache.batch == nil)
        #expect(model.mediaHistory.entries.isEmpty)
        model.connections = []
        #expect(MusicHomeContent(model: model, query: "").songs.isEmpty)
    }

    @Test func automaticTelegramCopiesAreVisibleOnlyInsideCachedMusic() async throws {
        guard PlayedMusicPolicy.manualAvailable else { return }
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = URL.temporaryDirectory.appending(path: name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let model = AppModel(isolatedRoot: root)
        let store = OfflinePlaybackStore(root: root.appending(path: "Store"), defaults: defaults, capacity: { _ in 1_000_000_000 })
        model.offlinePlayback = store
        let account = Connection(id: UUID(), name: "Fixture", service: .telegram, address: "Listener", port: nil,
                                 user: "7001", share: "", startFolder: "", guest: false, usesPrivateKey: false,
                                 hostKey: "", fingerprint: "")
        model.connections = [account]
        let owner = try #require(model.musicOwner(account.id, create: true))
        await model.mediaHistory.waitForPersistence()
        await model.localPlaylists.waitForPersistence()
        func page() -> MusicHomeContent { MusicHomeContent(model: model, query: "") }
        func index(_ message: Int32, title: String, automatic: Bool) throws -> UUID {
            let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 42))
            let media = TelegramMediaID(folder: folder, messageID: message, attachment: "document:\(message)")
            let scope = PlayedMusicPolicy.telegramScope(owner: owner, media: media, revision: "fixture")
            let digest = PlayedMusicPolicy.fingerprint([scope])
            let ticket = try store.begin(name: "Recording.m4a", mediaKind: .audio, scope: scope, revision: digest,
                                         expectedBytes: 4, stageExtension: "m4a", automaticTelegram: automatic)
            defer { store.abort(ticket.id) }
            try Data([1, 2, 3, 4]).write(to: ticket.file)
            let info = CachedMusicInfo(title: title, artist: nil, duration: nil, thumbnail: automatic ? Data([1]) : nil)
            return try store.finish(ticket.id, verifiedBytes: 4, contentDigest: digest, musicInfo: info).id
        }

        let hidden = try index(1, title: "Private recording", automatic: true)
        let duplicate = try index(2, title: "Harbor", automatic: true)
        let empty = page()
        #expect(empty.scope == .empty && empty.songs.isEmpty && empty.playlists.isEmpty)
        #expect(!empty.hasHistory && empty.batch == nil)
        store.setAutomaticallyCacheTelegramMusic(false)
        #expect(page().scope == .empty)
        let direct = CachedMusicTrack.rows(from: model.cachedMusicSnapshot.entries)
        #expect(Set(direct.map(\.id)) == [hidden, duplicate])
        #expect(CachedMusicTrack.matching("private", in: direct).map(\.id) == [hidden])

        // A hidden duplicate must not add a spoken date or copy number to a chosen song.
        let chosen = try index(3, title: "Harbor", automatic: false)
        let fallback = page()
        #expect(fallback.scope == .cache && fallback.songs.map(\.id) == [chosen])
        let song = try #require(fallback.songs.first)
        #expect(song.title == "Harbor" && song.thumbnail == nil && song.spokenDetail.isEmpty)
        #expect(fallback.anchor(visible: [hidden, duplicate], atTop: false) == nil)
        store.remove(chosen)
        #expect(page().scope == .empty)
        let playlist = try await model.localPlaylists.create(name: "Local list")
        #expect(page().scope == .playlists && page().playlists.map(\.id) == [playlist])
        #expect(page().songs.isEmpty && model.cachedMusicEntries.count == 2)

        // Choosing an existing automatic copy makes that exact copy eligible for the fallback.
        try store.promoteTelegramCopy(duplicate)
        let promoted = page()
        #expect(promoted.scope == .cache && promoted.songs.map(\.id) == [duplicate])
    }

    @Test func automaticWriterAlongsidePlaylistJobsDoesNotImplyTheSongIsInAPlaylist() {
        let warning = CachedMusicConfirmation.transferWarning(current: true, queued: true, automaticCurrent: true)
        #expect(warning == String(localized: "This also cancels current and queued cache transfers."))
    }

    @Test func aNewThumbnailIsVisibleWithoutChangingTheRowIdentity() {
        let id = UUID()
        func row(_ data: Data?) -> MusicHomeSong {
            MusicHomeSong(cached: CachedMusicTrack(id: id, filename: "Recording.m4a", insertedAt: .now,
                                                   title: nil, artist: " ", duration: nil, thumbnail: data))
        }
        let bytes = Data([1, 2])
        #expect(row(nil).id == row(bytes).id)
        #expect(row(nil).thumbnail == nil)
        #expect(row(bytes).thumbnail == bytes)
        #expect(row(bytes).title == "Recording")
        #expect(row(bytes).artist == nil)
    }
}
