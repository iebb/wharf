import AVFoundation
import Foundation
import Testing
import UIKit
@testable import Wharf

@MainActor
struct MediaLibraryHistoryTests {
    /// Use the production recording gate rather than giving history a test-only
    /// initializer that could also create unverified rows.
    private func history() async throws -> [MediaHistoryEntry] {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MediaHistoryStore(localRoot: root, support: root.appending(path: "Support"))
        @MainActor func record(_ name: String, in directory: String, title: String, elapsed: Double = 1) throws {
            let folder = root.appending(path: directory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: folder.appending(path: name))
            let file = FileRef(location: .local, directory: directory, name: name, size: 3)
            let version = try #require(HistoryFile.version(file, root: root))
            let session = UUID()
            store.begin(file, id: session)
            store.loaded(id: session, version: version, unprotected: true, title: title,
                         artist: nil, duration: 100, seekable: true)
            store.sample(id: session, status: .playing, elapsed: elapsed)
            store.end(session)
        }
        try record("Track.flac", in: "East/Album", title: "Ferry")
        try record("Track.flac", in: "West/Album", title: "Ferry")
        for index in 0..<(MediaHistoryStore.limit - 3) {
            try record("Song \(index).mp3", in: "Music", title: "Song \(index)")
        }
        try record("Night.m4a", in: "Music", title: "Night")
        try record("Film.mp4", in: "East", title: "First", elapsed: 50)
        try record("Film.mp4", in: "West", title: "Second", elapsed: 75)
        try record("Ending.mov", in: "West", title: "Finished", elapsed: 95)
        try record("Start.mov", in: "West", title: "Start", elapsed: 9)
        await store.waitForPersistence()
        return store.entries
    }

    @Test func onlyAnExplicitCompatibleDisplayedMusicSetCanBecomeABatch() async throws {
        let entries = try await history()
        func music(_ query: String = "", active: Bool = false) -> MediaLibrarySections {
            MediaLibrarySections(library: .music, entries: entries, query: query, playerActive: active)
        }
        let all = music()
        let hero = try #require(all.lastPlayed)
        #expect(hero.title == "Night")
        #expect(all.recent.count == MediaHistoryStore.limit - 1)
        #expect(!all.recent.contains(hero))
        #expect(all.batch == all.recent)
        let active = music(active: true)
        #expect(active.lastPlayed == nil)
        #expect(active.recent.first == hero)
        #expect(active.batch?.count == MediaHistoryStore.limit)

        let filtered = music("ferry")
        #expect(filtered.lastPlayed == nil)
        #expect(filtered.batch?.count == 2)
        #expect(filtered.batch == filtered.recent)
        #expect(filtered.recent.map { filtered.source(for: $0, device: "Device") } == ["West", "East"])
        #expect(music("Night").batch == nil)
        #expect(music("Night", active: true).batch == nil)
        #expect(music("absent").isEmpty)
        let movie = try #require(entries.first { $0.kind == .videos })
        #expect(!MediaLibrarySections.canQueue([hero, hero]))
        #expect(!MediaLibrarySections.canQueue(filtered.recent + [movie]))
    }

    @Test func sameNameSleevesUseTheExactPlayAndCannotReturnAfterClear() async throws {
        let all = try await history()
        let twins = all.filter { $0.file.name == "Track.flac" }
        try #require(twins.count == 2)
        #expect(twins[0].sleeveKey != twins[1].sleeveKey)
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MediaDetailsCache(directory: root, capacity: 2 << 20)
        let generation = try #require(cache.musicGeneration)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 600, height: 600)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let encoded = await MediaLibraryArtwork.encodeSleeve(image)
        let data = try #require(encoded)
        await MediaLibraryArtwork.saveSleeve(data, key: twins[0].sleeveKey, generation: generation, cache: cache)
        let first = await MediaLibraryArtwork.preview(for: twins[0], featured: true, cache: cache)
        let second = await MediaLibraryArtwork.preview(for: twins[1], featured: true, cache: cache)
        #expect(first.image?.cgImage?.width == 516)
        #expect(second.image == nil)
        cache.clear()
        await MediaLibraryArtwork.saveSleeve(data, key: twins[0].sleeveKey, generation: generation, cache: cache)
        #expect(cache.record(for: twins[0].sleeveKey, touch: false) == nil)
    }

    @Test func firstResumableMovieLeadsWithoutRepeatingOrQueuingOthers() async throws {
        let entries = try await history()
        let videos = MediaLibrarySections(library: .videos, entries: entries, query: "", playerActive: false)
        #expect(videos.lastPlayed == nil)
        #expect(videos.continuing.map(\.elapsed) == [75, 50])
        #expect(videos.continuing.map { videos.source(for: $0, device: "Device") } == ["West", "East"])
        #expect(videos.recent.map(\.elapsed) == [9, 95])
        #expect(videos.batch == nil)
        let filtered = MediaLibrarySections(library: .videos, entries: entries, query: "First", playerActive: false)
        #expect(filtered.continuing.first?.elapsed == 50)
        #expect(filtered.recent.isEmpty)
    }

    @Test func noEmptyFlashDuringRestoreOrOverCurrentAndCachedMusic() {
        let page = MediaLibrarySections(library: .music, entries: [], query: "", playerActive: false)
        #expect(!page.showsEmptyState(restoring: true, searching: false, playerActive: false, hasCopies: false))
        #expect(!page.showsEmptyState(restoring: false, searching: false, playerActive: true, hasCopies: false))
        #expect(!page.showsEmptyState(restoring: false, searching: false, playerActive: false, hasCopies: true))
        #expect(page.showsEmptyState(restoring: false, searching: false, playerActive: false, hasCopies: false))
        #expect(page.showsEmptyState(restoring: false, searching: true, playerActive: false, hasCopies: true))
    }

    @Test func posterRequiresRoomAndNativePixelsInBothDimensions() {
        let phone = MediaLibraryLayout(size: CGSize(width: 400, height: 780))
        #expect(phone.sleeve == 138)
        #expect(!phone.fitsPoster(pixels: CGSize(width: 512, height: 288), scale: 3))
        #expect(!phone.fitsPoster(pixels: CGSize(width: 1200, height: 674), scale: 3))
        #expect(phone.fitsPoster(pixels: CGSize(width: 1200, height: 675), scale: 3))
        let tablet = MediaLibraryLayout(size: CGSize(width: 730, height: 950))
        #expect(tablet.sleeve == 172)
        #expect(tablet.posterWidth == 682)
        #expect(tablet.fitsPoster(pixels: CGSize(width: 1364, height: 768), scale: 2))
        let short = MediaLibraryLayout(size: CGSize(width: 730, height: 390))
        #expect(!short.fitsPoster(pixels: CGSize(width: 1920, height: 1080), scale: 2))
    }
}
