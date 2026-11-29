import Foundation
import Testing
@testable import Wharf

@MainActor
struct OfflinePlaybackStoreTests {
    @MainActor
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite: String
        let defaults: UserDefaults
        let revision = String(repeating: "a", count: 64)
        var now = Date(timeIntervalSince1970: 1_000)
        var free: Int64? = 1_000
        var root: URL { directory.appendingPathComponent("OfflinePlayback", isDirectory: true) }

        init() throws {
            let suite = "wharf.offline.tests.\(UUID())"
            self.suite = suite
            defaults = try #require(UserDefaults(suiteName: suite))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        func store() -> OfflinePlaybackStore {
            OfflinePlaybackStore(root: root, defaults: defaults, clock: { self.now }, capacity: { _ in self.free })
        }

        func begin(_ store: OfflinePlaybackStore, _ scope: String, _ bytes: Int64?, name: String = "same.m4a") throws -> OfflinePlaybackReservation {
            try store.begin(name: name, mediaKind: .audio, scope: scope, revision: revision, expectedBytes: bytes)
        }

        func save(_ store: OfflinePlaybackStore, _ scope: String, _ count: Int, name: String = "same.m4a") throws -> OfflinePlaybackEntry {
            now += 1
            let reservation = try begin(store, scope, Int64(count), name: name)
            try Data(repeating: 23, count: count).write(to: reservation.file)
            store.reportWritten(Int64(count), for: reservation.id)
            return try store.finish(reservation.id, verifiedBytes: Int64(count))
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @Test func exactKnownFitUsageAndReload() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        #expect(store.limitBytes == 4_000_000_000)
        #expect(store.usedBytes == 0)
        #expect(!store.canClear)
        store.setLimit(.max)
        #expect(store.limitBytes == 8_000_000_000)
        store.setLimit(10)
        let a = try f.save(store, "sourceA", 4)
        let r = try f.begin(store, "sourceB", 6)
        #expect(r.allowance == 6)
        #expect(r.directory.deletingLastPathComponent().lastPathComponent == ".staging")
        #expect(r.file.lastPathComponent == "payload")
        #expect(store.usedBytes == 4)
        #expect(!store.contains(scope: "sourceB", revision: f.revision))
        #expect(throws: OfflinePlaybackStoreError.busy) { try f.begin(store, "also", 1) }
        try Data(repeating: 37, count: 2).write(to: r.file)
        store.reportWritten(2, for: r.id)
        store.reportWritten(1, for: r.id) // A stale callback must not roll back usage.
        store.reconcile()
        #expect(store.usedBytes == 6)
        #expect(FileManager.default.fileExists(atPath: r.file.path))
        let original = Data(repeating: 37, count: 6)
        try original.write(to: r.file)
        store.reportWritten(6, for: r.id)
        #expect(store.usedBytes == 10)
        let b = try store.finish(r.id, verifiedBytes: 6)
        #expect(!FileManager.default.fileExists(atPath: r.directory.path))
        #expect(store.usedBytes == 10)
        #expect(throws: OfflinePlaybackStoreError.duplicate) { try f.begin(store, "sourceB", 6) }
        #expect(Set(store.entries.map(\.id)) == [a.id, b.id]) // Duplicate display names are allowed.
        let reopened = f.store()
        #expect(reopened.limitBytes == 10)
        #expect(reopened.usedBytes == 10)
        let lease = try reopened.acquire(b.id)
        #expect(lease.id == b.id)
        #expect(lease.url.pathExtension == "m4a")
        #expect(try Data(contentsOf: lease.url) == original)
        lease.release()
    }

    @Test func unknownUsesOnlyFreeHeadroomAndEnforcesItsBound() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(10)
        let a = try f.save(store, "sourceA", 6)
        f.free = 2
        let r = try f.begin(store, "unknown", nil, name: "unknown.mp4")
        #expect(r.allowance == 2)
        #expect(store.usedBytes == 6)
        try Data(repeating: 34, count: 3).write(to: r.file)
        #expect(throws: OfflinePlaybackStoreError.invalidPayload) { try store.finish(r.id, verifiedBytes: 3) }
        #expect(!FileManager.default.fileExists(atPath: r.directory.path))
        #expect(store.entries == [a])
        f.free = 100
        let second = try f.begin(store, "unknown", nil)
        #expect(second.allowance == 4)
        try Data(repeating: 34, count: 3).write(to: second.file)
        #expect(try store.finish(second.id, verifiedBytes: 3).byteCount == 3)
        #expect(store.usedBytes == 9)
        _ = try f.save(store, "last", 1)
        #expect(throws: OfflinePlaybackStoreError.insufficientRoom) { try f.begin(store, "noHeadroom", nil) }
        #expect(store.entries.count == 3)
    }

    @Test func overAllowanceReportFencesAndNeverClaimsAnAccurateTotal() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(2)
        let r = try f.begin(store, "unknown", nil)
        try Data([1, 2, 3]).write(to: r.file)
        store.reportWritten(3, for: r.id)
        #expect(!store.isAdmitted(r.id))
        #expect(store.usedBytes == nil)
        #expect(store.pendingRemoval)
        #expect(FileManager.default.fileExists(atPath: r.file.path))
        store.abort(r.id)
        #expect(store.usedBytes == 0)
    }

    @Test func predictableRejectionsDoNotEvict() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(10)
        let a = try f.save(store, "a", 7)
        let b = try f.save(store, "b", 3)
        f.free = 5
        #expect(throws: OfflinePlaybackStoreError.insufficientSpace) { try f.begin(store, "disk", 6) }
        f.free = nil
        #expect(throws: OfflinePlaybackStoreError.insufficientSpace) { try f.begin(store, "noDiskReading", 6) }
        #expect(throws: OfflinePlaybackStoreError.exceedsLimit) { try f.begin(store, "tooBig", 11) }
        #expect(throws: OfflinePlaybackStoreError.invalidRequest) { try f.begin(store, "invalid", 0) }
        f.free = 100
        let pin = try store.acquire(a.id)
        #expect(throws: OfflinePlaybackStoreError.insufficientRoom) { try f.begin(store, "partlyPinned", 4) }
        #expect(store.entries == [b, a])
        #expect(store.usedBytes == 10)
        pin.release()
    }

    @Test func cancellationClearLowerAndOffFenceWithoutTouchingActiveStage() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(10)
        let r = try f.begin(store, "first", 4)
        try Data(repeating: 9, count: 4).write(to: r.file)
        store.cancel(r.id)
        store.reportWritten(4, for: r.id)
        store.reconcile()
        #expect(!store.isAdmitted(r.id))
        #expect(store.pendingRemoval)
        #expect(store.usedBytes == 4)
        #expect(FileManager.default.fileExists(atPath: r.file.path))
        #expect(throws: OfflinePlaybackStoreError.busy) { try f.begin(store, "busy", 1) }
        #expect(throws: OfflinePlaybackStoreError.cancelled) { try store.finish(r.id, verifiedBytes: 4) }
        #expect(!FileManager.default.fileExists(atPath: r.directory.path))
        #expect(!store.pendingRemoval)

        let a = try f.save(store, "a", 2)
        let next = try f.begin(store, "next", 4)
        store.setLimit(9) // Even a reduction that could accommodate the reservation fences it.
        #expect(!store.isAdmitted(next.id))
        #expect(store.entries == [a])
        store.clear()
        store.setLimit(0)
        #expect(store.entries.isEmpty)
        #expect(store.pendingRemoval)
        #expect(FileManager.default.fileExists(atPath: next.directory.path))
        store.abort(next.id)
        #expect(!store.pendingRemoval)
        #expect(!store.canClear)
        #expect(throws: OfflinePlaybackStoreError.disabled) { try f.begin(store, "off", 1) }
    }

    @Test func persistedRecencyAndPinsWithDeferredDeletion() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let original = f.store()
        original.setLimit(12)
        let a = try f.save(original, "a", 4)
        let b = try f.save(original, "b", 4)
        let c = try f.save(original, "c", 4)
        f.now += 1
        original.markPlayed(a.id)
        let store = f.store()
        #expect(store.entries.first?.id == a.id)
        let p = try store.acquire(b.id)
        let p2 = try store.acquire(b.id)
        let d = try f.save(store, "d", 4)
        #expect(Set(store.entries.map(\.id)) == [a.id, b.id, d.id])
        #expect(throws: OfflinePlaybackStoreError.notCached) { try store.acquire(c.id) }
        store.remove(b.id)
        #expect(!store.contains(scope: b.scope, revision: b.revision))
        #expect(throws: OfflinePlaybackStoreError.notCached) { try store.acquire(b.id) }
        #expect(store.usedBytes == 12)
        #expect(store.pendingRemoval)
        p.release()
        p.release() // Explicit releases and the eventual deinit release are idempotent.
        #expect(FileManager.default.fileExists(atPath: p.url.path))
        p2.release()
        #expect(!FileManager.default.fileExists(atPath: p.url.path))
        #expect(store.usedBytes == 8)
        #expect(!store.pendingRemoval)

        let pinned = try store.acquire(d.id)
        store.setLimit(3)
        #expect(store.entries.isEmpty)
        #expect(store.pendingRemoval)
        #expect(store.usedBytes == 4)
        #expect(FileManager.default.fileExists(atPath: pinned.url.path))
        pinned.release()
        #expect(store.usedBytes == 0)
    }

    @Test func clearWithLeaseKeepsBytesUntilReleaseAndLeavesDurableDownloadUntouched() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let durable = f.directory.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: durable, withIntermediateDirectories: false)
        let saved = durable.appendingPathComponent("same.m4a")
        let bytes = Data([7, 6, 5, 4])
        try bytes.write(to: saved)
        let store = f.store()
        store.setLimit(5)
        _ = try f.save(store, "evicted", 4)
        let entry = try f.save(store, "playing", 4)
        let lease = try store.acquire(entry.id)
        store.clear()
        #expect(store.entries.isEmpty)
        #expect(store.pendingRemoval)
        #expect(store.usedBytes == 4)
        #expect(try Data(contentsOf: saved) == bytes)
        lease.release()
        #expect(store.usedBytes == 0)
        #expect(try Data(contentsOf: saved) == bytes)
    }

    @Test func purgePartialAndSymlinkTreeAreReconciled() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        let a = try f.save(store, "a", 4)
        let lease = try store.acquire(a.id)
        lease.release()
        try FileManager.default.removeItem(at: lease.url)
        #expect(!store.contains(scope: a.scope, revision: a.revision))
        #expect(throws: OfflinePlaybackStoreError.notCached) { try store.acquire(a.id) }
        let r = try f.begin(store, "partial", 4)
        try Data([1, 2]).write(to: r.file)
        let published = f.root.appendingPathComponent("entries", isDirectory: true)
        let linked = published.appendingPathComponent(UUID().uuidString)
        let survivor = f.directory.appendingPathComponent("control")
        try Data([43]).write(to: survivor)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: f.directory)
        // Simulate a cold launch: the earlier instance is no longer used by a worker.
        let cold = f.store()
        #expect(!FileManager.default.fileExists(atPath: r.directory.path))
        #expect(!FileManager.default.fileExists(atPath: linked.path))
        #expect(try Data(contentsOf: survivor) == Data([43]))
        #expect(cold.usedBytes == 0)
        _ = try f.save(cold, "afterPurge", 1)
        try FileManager.default.removeItem(at: f.root)
        cold.reconcile()
        #expect(cold.entries.isEmpty)
        #expect(cold.usedBytes == 0)
        #expect(!cold.loadFailed)
    }

    @Test func finishRejectsWrongLengthSymlinkAndDestinationCollision() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        let wrong = try f.begin(store, "wrong", 4)
        try Data([1, 2, 3]).write(to: wrong.file)
        #expect(throws: OfflinePlaybackStoreError.invalidPayload) { try store.finish(wrong.id, verifiedBytes: 4) }
        let target = f.directory.appendingPathComponent("outside.m4a")
        try Data([1, 2, 3, 4]).write(to: target)
        let linked = try f.begin(store, "symlink", 4)
        try FileManager.default.createSymbolicLink(at: linked.file, withDestinationURL: target)
        #expect(throws: OfflinePlaybackStoreError.invalidPayload) { try store.finish(linked.id, verifiedBytes: 4) }
        #expect(try Data(contentsOf: target) == Data([1, 2, 3, 4]))

        let collision = try f.begin(store, "collision", 4)
        try Data([1, 2, 3, 4]).write(to: collision.file)
        let final = f.root.appendingPathComponent("entries").appendingPathComponent(collision.id.uuidString)
        try FileManager.default.createDirectory(at: final, withIntermediateDirectories: false)
        let sentinel = final.appendingPathComponent("sentinel")
        try Data([74]).write(to: sentinel)
        #expect(throws: OfflinePlaybackStoreError.storageUnavailable) { try store.finish(collision.id, verifiedBytes: 4) }
        #expect(try Data(contentsOf: sentinel) == Data([74]))
        #expect(store.entries.isEmpty)
        #expect(store.loadFailed)
        #expect(store.usedBytes == nil)
        #expect(!FileManager.default.fileExists(atPath: collision.directory.path))
    }

    @Test func rootCollisionFailsClosedAndCanRecover() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let outside = f.directory.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: f.root, withDestinationURL: outside)
        let store = f.store()
        #expect(store.loadFailed)
        #expect(store.usedBytes == nil)
        #expect(throws: OfflinePlaybackStoreError.storageUnavailable) { try f.begin(store, "blocked", 1) }
        store.clear()
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        try FileManager.default.removeItem(at: f.root)
        store.reconcile()
        #expect(!store.loadFailed)
        #expect(store.usedBytes == 0)
    }
}
