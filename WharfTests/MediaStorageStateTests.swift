import Foundation
import Testing
@testable import Wharf

@MainActor
struct MediaStorageStateTests {
    private func makeCache() -> MediaDetailsCache {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ThumbnailClear-\(UUID())")
        let cache = MediaDetailsCache(directory: directory, capacity: 4096)
        cache.store(MediaRecord(details: MediaDetails(title: "Fixture"), thumbnail: Data([1, 2, 3])), for: "example")
        return cache
    }

    @Test func repeatedTapsAreIgnoredUntilRemeasuredAndStaleReadsCannotWin() async throws {
        let cache = makeCache()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let (reads, signal) = AsyncStream<CheckedContinuation<Int64, Never>>.makeStream()
        defer { signal.finish() }
        var iterator = reads.makeAsyncIterator()
        let storage = MediaStorageState(cache: cache) { _ in
            await withCheckedContinuation { reply in signal.yield(reply) }
        }
        let oldSize = cache.totalBytes
        #expect(oldSize > 0)
        let refresh = Task { await storage.refresh() }
        let firstRead = await iterator.next()
        let stale = try #require(firstRead)
        var invalidations = 0
        let started = storage.clear { invalidations += 1 }
        let removal = try #require(started)
        #expect(storage.isClearing)
        let duringRemoval = storage.clear { invalidations += 1 }
        #expect(duringRemoval == nil)

        let nextRead = await iterator.next()
        let remeasurement = try #require(nextRead)
        #expect(cache.record(for: "example") == nil)
        #expect(storage.isClearing)
        let duringMeasurement = storage.clear { invalidations += 1 }
        #expect(duringMeasurement == nil)
        #expect(invalidations == 1)
        // A new record may appear before the size read completes; don't assume zero.
        cache.store(MediaRecord(details: MediaDetails(), thumbnail: Data(repeating: 1, count: 512)), for: "new")
        let newSize = cache.totalBytes
        #expect(newSize > oldSize)
        remeasurement.resume(returning: newSize)
        await removal.value
        #expect(!storage.isClearing)
        #expect(storage.size == newSize)
        stale.resume(returning: oldSize)
        await refresh.value
        #expect(storage.size == newSize)
    }

    @Test func refreshAndNextClearUseOnlyTheInjectedCache() async throws {
        let cache = makeCache()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let storage = MediaStorageState(cache: cache)
        await storage.refresh()
        #expect(storage.size == cache.totalBytes)
        for _ in 0..<2 {
            let started = storage.clear { }
            let removal = try #require(started)
            await removal.value
            #expect(storage.size == 0)
            #expect(!storage.isClearing)
            cache.store(MediaRecord(details: MediaDetails(title: "New"), thumbnail: nil), for: "new")
            await storage.refresh()
            #expect(storage.size == cache.totalBytes)
            #expect(cache.totalBytes > 0)
        }
    }
}
