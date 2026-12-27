#if DEBUG
import Foundation
import Testing
import WharfTelegram
@testable import Wharf

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct PlaylistQueueProofTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let connection = UUID()

    private func fixture() -> AppModel {
        let model = AppModel(isolatedRoot: root)
        model.connections = [Connection(id: connection, name: "Fixture", service: .telegram, address: "", port: nil,
                                        user: "77", share: "", startFolder: "", guest: false, usesPrivateKey: false,
                                        hostKey: "", fingerprint: "")]
        return model
    }

    private func local(_ folder: String, in model: AppModel) throws -> LocalPlaylistTrack {
        let directory = model.localRoot.appending(path: folder, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "01.mp3")
        try Data(repeating: 1, count: 64).write(to: url)
        let version = try #require(DownloadDestination.version(at: url))
        let file = FileRef(location: .local, directory: folder, name: "01.mp3", size: version.size)
        return try #require(LocalPlaylistTrack(id: file.id, local: file, version: version,
                                               title: "\(folder) Lights", artist: "\(folder) Trio", duration: 31))
    }

    private func remote(in model: AppModel) throws -> LocalPlaylistTrack {
        let location = LocationRef.connection(connection)
        let login = try #require(model.telegramBrowseSession(location))
        let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 62))
        let directory = try TelegramRoute.folder(folder).component()
        let media = TelegramMediaID(folder: folder, messageID: 19, attachment: "document:432")
        let handle = try TelegramRoute.media(media).component()
        let binding = TelegramMusicBinding(session: login, directory: directory, handle: handle,
                                           revision: "v1", token: UUID(), isCurrent: { true })
        let audio = EngineAudioMetadata(title: "Buoy", artist: "Jetty", duration: 37, artworkKey: nil,
                                        revisionKey: "v1", binding: binding, allowsPlaylist: true)
        // An opened rendition without listing metadata cannot initiate an export.
        let file = FileRef(location: location, directory: directory, name: "01.mp3", size: 64, handle: handle)
        let draft = try #require(LocalPlaylistTrack(id: file.id, telegram: file, audio: audio, model: model))
        #expect(draft.cacheRequest(in: model) == nil)
        return draft
    }

    @Test func queueLabelsFollowExactSavedOccurrencesAndMaskChanges() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = fixture()
        let store = model.localPlaylists
        let id = try await store.create(name: "Night", adding: local("Intro", in: model))
        try await store.add(local("North", in: model), to: id)
        try await store.add(local("South", in: model), to: id)
        try await store.add(remote(in: model), to: id)
        let list = try #require(store.playlists.first)
        let plan = try await store.selection(list, startingAt: nil)
        try #require(plan.entries.count == 4)
        let north = plan.entries[1].file, south = plan.entries[2].file, message = plan.entries[3]
        #expect(north.modTime == nil && south.modTime == nil && message.file.audio == nil)
        try await store.move(in: list, from: IndexSet(integer: 2), to: 1)

        // Inspect the snapshot and close on the same actor turn, before loading audio.
        let lyrics = LyricsCoordinator(provider: LRCLIBProvider(startRequest: { _, finish in
            Issue.record("Queue labels requested lyrics")
            finish(.failure(CancellationError()))
            return {}
        }))
        let player = PlaybackController(model: model, lyrics: lyrics, telegramNetwork: .metered, telegramCoverFetch: { _, _, _, _, _ in
            Issue.record("Queue labels requested provider artwork")
            throw CancellationError()
        }, telegramOpen: { _, _, _, _ in
            Issue.record("Queue labels opened a provider")
            throw CancellationError()
        })
        defer { player.close() }
        try #require(player.startPlaylist(plan.entries, at: 0))
        player.addToQueue(north)
        player.moveUpNext(from: IndexSet(integer: 1), to: 0)
        #expect(player.upNext == [south, north, message.file, north])
        let labels = player.upNext.compactMap { player.playlistQueueLabel(for: $0) }
        #expect(labels.map(\.title) == ["South Lights", "North Lights", "Buoy", "North Lights"])
        #expect(labels.compactMap(\.artist) == ["South Trio", "North Trio", "Jetty", "North Trio"])
        #expect(labels.compactMap(\.duration) == [31, 31, 37, 31])
        let samePath = FileRef(location: .local, directory: "North", name: "01.mp3", size: 64)
        #expect(player.playlistQueueLabel(for: samePath) == nil)
        let reusedID = FileRef(location: .local, directory: "South", name: "01.mp3", size: 64, id: north.id)
        #expect(player.playlistQueueLabel(for: reusedID) == .unavailable)

        try Data(repeating: 2, count: 64).write(to: model.localRoot.appending(path: north.path), options: .atomic)
        #expect(player.playlistQueueLabel(for: north) == .unavailable)
        #expect(player.playlistQueueLabel(for: south)?.title == "South Lights")
        model.setIsolatedOffline(true)
        #expect(player.playlistQueueLabel(for: message.file) == .unavailable)
        model.setIsolatedOffline(false)
        #expect(player.playlistQueueLabel(for: message.file)?.artist == "Jetty")
        store.hide(message, session: false)
        #expect(player.playlistQueueLabel(for: message.file) == .unavailable)
        #expect(player.upNext == [south, north, message.file, north])
    }

    @Test func partialPlayCountsPlayableEntriesNotOfflineCopiesAndKeepsTheRequestedStart() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = fixture()
        let store = model.localPlaylists
        let id = try await store.create(name: "Mixed", adding: local("Pier", in: model))
        try await store.add(remote(in: model), to: id)
        let list = try #require(store.playlists.first)
        let online = await store.availability(in: list)
        let full = PlaylistPlaybackSummary(list, available: online, model: model)
        #expect(!full.isPartial && full.playable == 2 && full.readyOffline == 1)
        model.setIsolatedOffline(true)
        let offline = await store.availability(in: list)
        let partial = PlaylistPlaybackSummary(list, available: offline, model: model)
        #expect(partial.isPartial && partial.playable == 1 && partial.firstID == list.tracks.first?.id)
        let selected = try await store.selection(list, startingAt: partial.firstID)
        #expect(selected.entries.map(\.track.id) == [list.tracks[0].id])

        try await store.move(in: list, from: IndexSet(integer: 1), to: 0)
        let moved = try #require(store.playlists.first)
        let available = await store.availability(in: moved)
        let reversed = PlaylistPlaybackSummary(moved, available: available, model: model)
        #expect(reversed.isPartial && reversed.firstID == partial.firstID)
        let reversePlan = try await store.selection(moved, startingAt: reversed.firstID)
        #expect(reversePlan.index == 0 && reversePlan.entries.count == 1)
        await #expect(throws: LocalPlaylistError.offline) { try await store.selection(moved, startingAt: nil) }
        try Data(repeating: 2, count: 64).write(to: model.localRoot.appending(path: "Pier/01.mp3"), options: .atomic)
        let none = await store.availability(in: moved)
        #expect(PlaylistPlaybackSummary(moved, available: none, model: model).firstID == nil)
        await #expect(throws: LocalPlaylistError.changed) { try await store.selection(moved, startingAt: reversed.firstID) }
    }
}
#endif
