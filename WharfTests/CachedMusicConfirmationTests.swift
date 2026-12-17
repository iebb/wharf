import Foundation
import Testing
@testable import Wharf

@MainActor
struct CachedMusicConfirmationTests {
    @Test func askingAboutAChangeNeverFencesAWriterOrRetiresATrack() throws {
        let suite = "wharf.cached-music-confirmation.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = OfflinePlaybackStore(root: root, defaults: defaults, capacity: { _ in 1_000 })
        store.setLimit(10)
        func change(_ bytes: Int64) -> CachedMusicConfirmation? {
            CachedMusicConfirmation.changingLimit(to: bytes, in: store)
        }
        #expect(change(0) == nil)
        let revision = String(repeating: "a", count: 64)
        let first = try store.begin(name: "Same.m4a", mediaKind: .audio, scope: "a", revision: revision, expectedBytes: 4)
        #expect(change(0) == .turnOff) // Even a zero-byte writer must be confirmed.
        #expect(store.isAdmitted(first.id))
        try Data([1, 2, 3, 4]).write(to: first.file)
        let copy = try store.finish(first.id, verifiedBytes: 4)
        #expect(change(0) == .turnOff)
        #expect(change(3) == .reduce(3))
        #expect(change(4) == nil)
        #expect(change(11) == nil)
        let second = try store.begin(name: "Same.m4a", mediaKind: .audio, scope: "b", revision: revision, expectedBytes: 4)
        store.reportWritten(4, for: second.id)
        #expect(store.usedBytes == 8)
        #expect(change(4) == nil) // Incomplete bytes aren't eviction candidates.
        #expect(store.limitBytes == 10)
        #expect(store.entries == [copy])
        #expect(store.isAdmitted(second.id))
        store.abort(second.id)
        let lease = try store.acquire(copy.id)
        store.remove(copy.id)
        #expect(store.pendingRemoval && !store.canClear)
        #expect(change(0) == .turnOff)
        #expect(change(3) == nil) // Already retired, still measured while leased.
        #expect(try lease.validatedURL() == lease.url)
        lease.release()
        #expect(change(0) == nil)
    }
}
