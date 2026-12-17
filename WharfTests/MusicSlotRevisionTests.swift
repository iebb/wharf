import Foundation
import MediaPlayer
import Testing
import UIKit
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct MusicSlotRevisionTests {
    private func track(_ name: String = "Take.mp3", version: String = "2026-10-01T00:00:00Z") -> EngineItem {
        EngineItem(name: name, path: name, isDir: false, size: 4096, hasSize: true, modTime: version)
    }

    // Only the UUID-scoped details file for this test. Never clear the app's
    // shared directory or insert into its eviction index.
    @MainActor private func seed(_ item: EngineItem, in store: MediaFolderStore) throws -> URL {
        let key = store.key(for: item, kind: .music)
        let url = MediaDetailsCache.shared.directory.appendingPathComponent(key + ".json")
        try JSONEncoder().encode(MediaDetails(title: item.name)).write(to: url, options: .withoutOverwriting)
        return url
    }

    @Test @MainActor func refreshRetiresOnlyChangedAndRemovedMusic() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let state = FolderMediaState()
        let store = state.store
        state.begin(model: model, location: .local, path: root.lastPathComponent, initial: .music)
        let old = track(), kept = track("Kept.mp3"), gone = track("Gone.mp3")
        let replacement = track(version: "2026-10-02T00:00:00Z")
        var seeds: [URL] = []
        defer { for url in seeds { try? FileManager.default.removeItem(at: url) } }
        for item in [old, kept, gone] { seeds.append(try seed(item, in: store)) }
        await state.listed([old, kept, gone], fallback: .list)
        let original = store.slot(for: old), stable = store.slot(for: kept), removed = store.slot(for: gone)
        let cover = UIImage()
        for slot in [original, stable, removed] {
            slot.thumbnail = cover
            slot.finished = true
        }
        #expect(store.known.count == 3)
        await state.listed([kept, replacement], fallback: .list)
        let fresh = store.slot(for: replacement)
        #expect(fresh !== original)
        #expect(!fresh.finished && fresh.details == nil && fresh.thumbnail == nil)
        #expect(original.thumbnail == nil && removed.thumbnail == nil)
        #expect(store.known.count == 1 && store.known[kept.path]?.title == kept.name)
        #expect(store.slot(for: kept) === stable)
        #expect(stable.thumbnail === cover && stable.finished)
        // A stale row/fill starting late must not even open the source.
        await store.load(old, kind: .music)
        await store.load(gone, kind: .music)
        await store.load(kept, kind: .music)
        #expect(store.meter.snapshot.loads == 0)
        #expect(store.slot(for: replacement) === fresh)
        #expect(store.revision == 0)
    }

    @Test @MainActor func inFlightRowCannotLandAfterReplacementOrFolderSwitch() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let state = FolderMediaState()
        let store = state.store
        state.begin(model: model, location: .local, path: root.lastPathComponent, initial: .music)
        let old = track()
        await state.listed([old], fallback: .list)
        let seedURL = try seed(old, in: store)
        defer { try? FileManager.default.removeItem(at: seedURL) }
        let slot = store.slot(for: old)
        // Start on MainActor through the first suspension; don't rely on disk timing.
        let pending = Task.immediate { @MainActor in await store.load(old, kind: .music) }
        #expect(slot.loading)
        var replacement = old
        replacement.size += 1
        await state.listed([replacement], fallback: .list)
        await pending.value
        #expect(store.known[old.path] == nil && slot.details == nil)
        #expect(store.slot(for: replacement) !== slot)

        await state.listed([old], fallback: .list)
        let next = store.slot(for: old)
        let leaving = Task.immediate { @MainActor in await store.load(old, kind: .music) }
        #expect(next.loading)
        state.begin(model: model, location: .local, path: UUID().uuidString, initial: .music)
        await leaving.value
        #expect(store.known.isEmpty && next.details == nil)
    }

    @Test @MainActor func queuedFillSkipsRetiredRowsAndKeepsTheUnchangedRead() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let state = FolderMediaState()
        let store = state.store
        state.begin(model: model, location: .local, path: root.lastPathComponent, initial: .music)
        let old = track(), kept = track("Kept.mp3")
        await state.listed([old, kept], fallback: .list)
        let first = try seed(old, in: store)
        defer { try? FileManager.default.removeItem(at: first) }
        let second = try seed(kept, in: store)
        defer { try? FileManager.default.removeItem(at: second) }
        store.fill([old, kept], kind: .music)
        // Relist before the fill's queued children can run on MainActor.
        await state.listed([kept], fallback: .list)
        let deadline = ContinuousClock.now + .seconds(5)
        while store.revision == 0, ContinuousClock.now < deadline { await Task.yield() }
        #expect(store.revision == 1)
        #expect(store.known.count == 1 && store.known[kept.path]?.title == kept.name)
        #expect(store.meter.snapshot.loads == 1 && store.meter.snapshot.cacheHits == 1)
    }

    private struct InterruptingSource: ByteRangeSource {
        let interrupt: @Sendable () -> Void

        func read(offset: Int64, length: Int) async throws -> RangeChunk {
            interrupt() // Simulate a successful bridge response despite cancellation or Clear.
            return RangeChunk(bytes: [0], fileSize: 1)
        }
    }

    @Test @MainActor func credentialOnlyEditRetiresSlotsAndDelayedQueueActions() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let place = Connection(id: UUID(), name: "Fixture", service: .s3Compatible, address: "https://storage.invalid",
                               port: nil, user: "", share: "", startFolder: "", guest: false, usesPrivateKey: false,
                               hostKey: "", fingerprint: "", bucket: "sample", region: "test")
        model.connections = [place]
        defer { model.remove(place) }
        let location = LocationRef.connection(place.id)
        let scope = try #require(model.musicScope(for: location))
        model.connections[0].name = "Renamed"
        #expect(model.musicScope(for: location) === scope)
        var old = track()
        old.musicScope = scope
        let file = FileRef(old, location: location, directory: "Music")
        let decoded = try JSONDecoder().decode(EngineItem.self, from: JSONEncoder().encode(old))
        #expect(decoded.musicScope == nil)
        #expect(PlayerQueueLookup(file: FileRef(decoded, location: location, directory: "Music"), model: model) == nil)
        let store = MediaFolderStore()
        store.begin(model: model, location: location, path: "Music")
        #expect(store.key(for: old, kind: .music) == file.musicCacheKey)
        let seedURL = try seed(old, in: store)
        defer { try? FileManager.default.removeItem(at: seedURL) }
        await store.prepare([old], kind: .music)
        let slot = store.slot(for: old)
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { _ in }
        slot.thumbnail = cover
        let delayed = PlaybackController.nowPlayingArtwork(cover, scope: scope)
        let lookup = try #require(PlayerQueueLookup(file: file, model: model))
        #expect(await lookup.diskPeek(in: model)?.title == old.name)
        let pending = Task.immediate { @MainActor in await lookup.diskPeek(in: model) }
        let player = PlaybackController(model: model)
        defer { player.close() }
        // The load task can't open a stream before this MainActor turn ends.
        player.start([file], at: 0)
        try #require(player.current == file)
        try model.upsert(place, password: nil, keyPEM: nil, passphrase: nil, accessKey: "fixture-b")
        #expect(!scope.isCurrent && store.known.isEmpty && slot.details == nil && slot.thumbnail == nil)
        #expect(delayed.image(at: cover.size)?.cgImage == nil)
        #expect(player.queue.isEmpty && player.artwork == nil)
        #expect(await pending.value == nil)
        #expect(PlayerQueueLookup(file: file, model: model) == nil)

        var fresh = decoded
        fresh.musicScope = try #require(model.musicScope(for: location))
        let replacement = FileRef(fresh, location: location, directory: "Music")
        #expect(!file.matchesMusicItem(replacement) && file.musicCacheKey != replacement.musicCacheKey)
        store.begin(model: model, location: location, path: "Music")
        await store.prepare([fresh], kind: .music)
        await store.load(old, kind: .music)
        #expect(store.known.isEmpty && store.meter.snapshot.loads == 0)
        let current = try #require(PlayerQueueLookup(file: replacement, model: model))
        #expect(await current.diskPeek(in: model) == nil)
        let viewer = ViewerCenter(model: model, playback: player)
        viewer.open(old, location: location, directory: "Music", siblings: [fresh])
        viewer.playFolder([old], location: location, directory: "Music")
        player.addToQueue(file)
        player.playNext(file)
        #expect(player.queue.isEmpty && viewer.surface == nil)
        model.connections[0].startFolder = "different-root"
        #expect(fresh.musicScope?.isCurrent == false)
    }

    @Test @MainActor func relinkRemovalAndRelaunchNeverReuseAPickedFolderScope() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let folder = PickedFolder(id: UUID(), name: "Fixture", bookmark: Data([1]))
        let location = LocationRef.folder(folder.id)
        model.pickedFolders = [folder]
        let first = try #require(model.musicScope(for: location))
        let file = FileRef(location: location, directory: "", name: "A.mp3", size: 1, musicScope: first)
        let kept = FileRef(location: .local, directory: "", name: "A.mp3", size: 1)
        let player = PlaybackController(model: model)
        defer { player.close() }
        player.start([file, kept, file, kept, file], at: 3)
        model.pickedFolders[0].bookmark = Data([2])
        #expect(!first.isCurrent && player.queue == [kept, kept] && player.index == 1)
        let second = try #require(model.musicScope(for: location))
        model.removeFolder(folder)
        model.pickedFolders = [folder]
        let third = try #require(model.musicScope(for: location))
        #expect(!second.isCurrent && third !== first)
        model.saveFolders()
        let relaunched = AppModel(isolatedRoot: root)
        let fourth = try #require(relaunched.musicScope(for: location))
        #expect(fourth !== third && !relaunched.acceptsMusicScope(third, at: location))
        #expect(relaunched.musicScope(for: .local) == nil)
    }

    @Test func retiredScopeCannotCompleteOrWriteEvenWhenTheBridgeReturnsBytes() async {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MediaDetailsCache(directory: root, capacity: 1 << 20)
        let scope = MusicScope()
        let source = InterruptingSource { scope.retire() }
        let result = await MediaLoader.load(kind: .music, source: .range(source), key: "old", cache: cache, musicScope: scope)
        #expect(!scope.isCurrent && result == nil)
        #expect(cache.record(for: "old") == nil)
    }

    @Test func clearingDuringReadCannotRepopulateOrOverwriteAFreshEntry() async {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MediaDetailsCache(directory: root, capacity: 1 << 20)
        let source = InterruptingSource {
            cache.clear()
            cache.store(MediaRecord(details: MediaDetails(title: "Fresh")), for: "key")
        }
        let result = await MediaLoader.load(kind: .music, source: .range(source), key: "key", cache: cache)
        #expect(result == nil)
        #expect(cache.record(for: "key", touch: false)?.details.title == "Fresh")

        let cancelled = InterruptingSource { withUnsafeCurrentTask { $0?.cancel() } }
        let task = Task { await MediaLoader.load(kind: .music, source: .range(cancelled), key: "cancelled", cache: cache) }
        #expect(await task.value == nil)
        #expect(cache.record(for: "cancelled") == nil)
    }

    @Test func recordMayPeekWithoutChangingLRU() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MediaDetailsCache(directory: root, capacity: 1 << 20)
        let record = MediaRecord(details: MediaDetails(title: "Peek"), thumbnail: Data([42]))
        cache.store(record, for: "key")
        let path = root.appending(path: "key.json").path
        let then = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: then], ofItemAtPath: path)
        func modified() throws -> Date? { try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date }
        #expect(cache.record(for: "key", touch: false)?.thumbnail == record.thumbnail)
        #expect(try modified() == then)
        #expect(cache.record(for: "key")?.thumbnail == record.thumbnail)
        #expect(try modified() != then)
    }
}
