import Foundation
import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct FolderMediaPresentationTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private var route: FolderRoute { FolderRoute(location: .local, path: root.lastPathComponent) }

    private func file(_ name: String) -> EngineItem {
        EngineItem(name: name, path: name, isDir: false, size: 10, hasSize: true)
    }

    @Test func groupedHeaderAndRowUseFilteredDiscOrderForUpNext() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let player = PlaybackController(model: model)
        defer { player.close() }
        let viewer = ViewerCenter(model: model, playback: player)
        let a = file("a.mp3"), b = file("b.mp3"), c = file("c.mp3"), excluded = file("x.m4a")
        let tags = [
            a.path: MediaDetails(album: "Live", track: 2, disc: 1),
            b.path: MediaDetails(album: "Live", track: 1, disc: 2),
            c.path: MediaDetails(album: "Live", track: 1, disc: 1),
            excluded.path: MediaDetails(album: "Before")
        ]
        let visible = FolderVisibleCache().rows(route: route, items: [b, a, excluded, c], lyricsLinks: nil,
                                                query: "mp3", key: .name, direction: .ascending)
        #expect(visible == [a, b, c])
        let sort = MediaSortState(groupByAlbum: true)
        let order = MediaOrdering.music(visible, sort: sort, known: tags, keepsIncomingOrder: false)
        let groups = try #require(order.groups)
        #expect(order.tracks == groups.flatMap(\.tracks))
        #expect(order.tracks == [c, a, b])
        // Synchronous queue assertions, before any asynchronous player load.
        let header = MusicHeader(tracks: order.tracks, countKnown: true, selecting: false) {
            viewer.playFolder($0, location: .local, directory: self.route.path)
        }
        header.playAll()
        #expect(player.current?.name == c.name)
        #expect(player.upNext.map(\.name) == [a.name, b.name])
        viewer.open(a, location: .local, directory: route.path, siblings: order.tracks)
        #expect(player.queue.map(\.name) == [c.name, a.name, b.name])
        #expect(player.upNext.map(\.name) == [b.name])

        let before = player.queue
        let selecting = MusicHeader(tracks: order.tracks, countKnown: true, selecting: true, play: header.play)
        selecting.playAll()
        selecting.playAll(shuffled: true)
        #expect(player.queue == before)
        #expect(player.current?.name == a.name)
        header.playAll(shuffled: true)
        #expect(player.queue.map(\.name).sorted() == [a.name, b.name, c.name])

        let incoming = MediaOrdering.music([b, a, c], sort: sort, known: tags, keepsIncomingOrder: true)
        #expect(incoming.groups == nil)
        #expect(incoming.tracks == [b, a, c])
        let flat = MediaOrdering.music(visible, sort: MediaSortState(musicDirection: .descending),
                                       known: tags, keepsIncomingOrder: false)
        #expect(flat.groups == nil)
        #expect(flat.tracks == [c, b, a])
    }

    @Test func photosUseFilteredCaptureDateNeighborsNotFilesOrder() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let viewer = ViewerCenter(model: model, playback: PlaybackController(model: model))
        let a = file("trip-a.jpg"), b = file("trip-b.jpg"), c = file("trip-c.jpg"), other = file("home.jpg")
        let visible = FolderVisibleCache().rows(route: route, items: [b, other, c, a], lyricsLinks: nil,
                                                query: "trip", key: .name, direction: .ascending)
        #expect(visible == [a, b, c])
        let tags = [a.path: MediaDetails(date: Date(timeIntervalSince1970: 0)),
                    b.path: MediaDetails(date: Date(timeIntervalSince1970: 5_000_000)),
                    c.path: MediaDetails(date: Date(timeIntervalSince1970: 10_000_000))]
        let siblings = MediaOrdering.photos(visible, sort: MediaSortState(), known: tags).flatMap(\.items)
        viewer.open(b, location: .local, directory: route.path, siblings: siblings)
        let gallery = try #require(viewer.gallery)
        #expect(gallery.index == 1)
        #expect(gallery.files.map(\.name) == [c.name, b.name, a.name])
    }

    @Test func albumIdentityUsesExplicitAlbumArtistButNeverTrackArtist() throws {
        let items = (1...7).map { file("\($0).mp3") }
        let tags = [
            "1.mp3": MediaDetails(artist: "Solo", album: "Live", albumArtist: " Alpha ", track: 2),
            "2.mp3": MediaDetails(artist: "Guest", album: "live", albumArtist: "ALPHA", track: 1),
            "3.mp3": MediaDetails(artist: "Solo", album: "Live", albumArtist: "Beta"),
            "4.mp3": MediaDetails(artist: "One", album: "Mix"),
            "5.mp3": MediaDetails(artist: "Two", album: "Mix", albumArtist: "  "),
            "6.mp3": MediaDetails(albumArtist: "Alpha", year: 2020),
            "7.mp3": MediaDetails(album: "  ", albumArtist: "Beta")
        ]
        let groups = MediaOrdering.albums(items, sort: MediaSortState(groupByAlbum: true), known: tags)
        try #require(groups.count == 4)
        #expect(Set(groups.map(\.id)).count == 4)
        #expect(groups[0].artist == "Alpha")
        #expect(groups[0].tracks.map(\.name) == ["2.mp3", "1.mp3"])
        #expect(groups[1].artist == "Beta")
        #expect(groups[1].tracks.map(\.name) == ["3.mp3"])
        #expect(groups[2].artist == nil && groups[2].tracks.count == 2)
        #expect(groups[3].album == nil && groups[3].artist == nil && groups[3].year == nil)
        #expect(groups[3].tracks.count == 2)
    }

    // UUID-scoped cache-only fixtures, as in MusicSlotRevisionTests. Never
    // overwrite a pre-existing record, clear the cache or run its eviction.
    private func seed(_ tags: MediaDetails, for item: EngineItem, in store: MediaFolderStore) throws -> URL {
        let key = store.key(for: item, kind: .music)
        let url = MediaDetailsCache.shared.directory.appendingPathComponent(key + ".json")
        try JSONEncoder().encode(tags).write(to: url, options: .withoutOverwriting)
        return url
    }

    @Test func musicSearchFollowsKnownTagsWithoutStartingReadsOrRevealingLyrics() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let store = MediaFolderStore()
        store.begin(model: model, location: .local, path: route.path)
        let song = file("01.mp3"), other = file("02.mp3"), sidecar = file("01.lrc"), notes = file("notes.txt")
        let items = [notes, other, song, sidecar]
        let links = MusicLyricsLinks(listing: items)
        store.reconcileMusic(items, active: true)
        let cache = FolderVisibleCache()
        func search(_ query: String, music: Bool = true) -> [EngineItem] {
            cache.rows(route: route, items: items, lyricsLinks: music ? links : nil, query: query,
                       key: .name, direction: .ascending, music: music ? store : nil)
        }
        #expect(search("solo").isEmpty)
        let tags = MediaDetails(title: "First Light", artist: "Solo", album: "Sunrise", albumArtist: "Ensemble")
        let url = try seed(tags, for: song, in: store)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(search("solo").isEmpty) // On disk, not known to the folder yet.
        #expect(cache.computations == 1)
        await store.load(song, kind: .music)
        #expect(search("solo") == [song])
        #expect(cache.computations == 2)
        #expect(search("solo", music: false).isEmpty)
        #expect(search("Light") == [song])
        #expect(search("rise") == [song])
        #expect(search("Ensemble") == [song])
        #expect(search("01.mp3") == [song])
        #expect(search("02") == [other])
        #expect(search("notes") == [notes])
        #expect(search("lrc").isEmpty)
        #expect(search("") == [song, other, notes])
        #expect(search("solo") == [song])
        store.reconcileMusic([], active: true)
        #expect(search("solo").isEmpty)
        try JSONEncoder().encode(MediaDetails(artist: "Duet")).write(to: url, options: .atomic)
        #expect(search("Duet").isEmpty)
        await store.prepare(items, kind: .music)
        #expect(search("Duet") == [song])
        #expect(search("solo").isEmpty)
        #expect(store.meter.snapshot.loads == 1 && store.meter.snapshot.cacheHits == 1)
        #expect(store.meter.snapshot.requests == 0)
    }

    @Test func clearingSearchDuringLocalTagFillDrainsOnlyMissingRows() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let store = MediaFolderStore()
        store.begin(model: model, location: .local, path: route.path)
        let items = (1...32).map { file("\($0).mp3") }
        store.reconcileMusic(items, active: true)
        var urls: [URL] = []
        defer { for url in urls { try? FileManager.default.removeItem(at: url) } }
        for item in items {
            urls.append(try seed(MediaDetails(title: item.name, album: "Live"), for: item, in: store))
        }
        let sort = MediaSortState(groupByAlbum: true)
        func eligible(_ rows: [EngineItem]) -> [EngineItem] {
            sort.localTagFill(rows, kind: .music, location: .local, keepsIncomingOrder: false)
        }
        // No actor suspension: expand while the first fill is still queued.
        store.fillLocalMusic(eligible([items[0]]))
        store.fillLocalMusic(eligible(items))
        store.fillLocalMusic(eligible(items))
        let deadline = ContinuousClock.now + .seconds(5)
        while store.revision < 2, ContinuousClock.now < deadline { await Task.yield() }
        #expect(store.revision == 2)
        #expect(items.allSatisfy { store.known[$0.path]?.title == $0.name })
        store.fillLocalMusic(eligible(items))
        #expect(store.meter.snapshot.loads == items.count)
        #expect(store.meter.snapshot.cacheHits == items.count && store.meter.snapshot.requests == 0)
    }

    @Test func searchExpansionNeverSchedulesTagReadsOutsideAppLocalTagOrder() {
        let rows = [file("01.mp3")]
        let sort = MediaSortState(musicKey: .artist)
        #expect(sort.localTagFill(rows, kind: .music, location: .local, keepsIncomingOrder: false) == rows)
        for source in [LocationRef.connection(UUID()), .folder(UUID()), .shareInbox] {
            #expect(sort.localTagFill(rows, kind: .music, location: source, keepsIncomingOrder: false).isEmpty)
        }
        #expect(sort.localTagFill(rows, kind: .photos, location: .local, keepsIncomingOrder: false).isEmpty)
        #expect(sort.localTagFill(rows, kind: .music, location: .local, keepsIncomingOrder: true).isEmpty)
        #expect(MediaSortState().localTagFill(rows, kind: .music, location: .local, keepsIncomingOrder: false).isEmpty)
    }
}
