import CryptoKit
import Foundation
import Testing
@testable import Wharf

@MainActor
struct OfflinePlaybackRefreshTests {
    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite: String
        let defaults: UserDefaults
        var now = Date(timeIntervalSince1970: 1_000)

        init() throws {
            let suite = "wharf.refresh.\(UUID())"
            self.suite = suite
            defaults = try #require(UserDefaults(suiteName: suite))
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        func store() -> OfflinePlaybackStore {
            OfflinePlaybackStore(root: root, defaults: defaults, clock: { self.now }, capacity: { _ in 100 })
        }

        func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        func stage(_ store: OfflinePlaybackStore, _ scope: String, _ data: Data) throws -> OfflinePlaybackReservation {
            let ticket = try store.begin(name: "Track.mp3", mediaKind: .audio, scope: scope,
                                         revision: digest(data), expectedBytes: Int64(data.count), stageExtension: "mp3")
            try data.write(to: ticket.file)
            return ticket
        }

        func save(_ store: OfflinePlaybackStore, _ scope: String, _ data: Data) throws -> OfflinePlaybackEntry {
            let ticket = try stage(store, scope, data)
            now += 1
            return try store.finish(ticket.id, verifiedBytes: Int64(data.count), contentDigest: digest(data))
        }
    }

    @Test func userChangesFencePendingReservationsAndOnlyMatchingActiveCaptures() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        let original = store.captureGeneration
        store.clear()
        let cleared = store.captureGeneration
        #expect(cleared != original)
        store.setLimit(12)
        let reduced = store.captureGeneration
        #expect(reduced != cleared)
        store.setLimit(0)
        let disabled = store.captureGeneration
        #expect(disabled != reduced)
        store.setLimit(12)
        store.setLimit(12)
        let data = Data([1, 2, 3, 4])
        let old = try f.save(store, "track", data)
        let other = try f.save(store, "other", data)
        let refresh = try f.stage(store, "track", data)
        #expect(store.captureGeneration == disabled)
        store.remove(other.id)
        let removed = store.captureGeneration
        #expect(removed != disabled)
        #expect(store.isAdmitted(refresh.id))
        store.remove(old.id)
        #expect(store.captureGeneration != removed)
        #expect(!store.isAdmitted(refresh.id))
        #expect(FileManager.default.fileExists(atPath: refresh.file.path))
        #expect(throws: OfflinePlaybackStoreError.cancelled) {
            try store.finish(refresh.id, verifiedBytes: 4, contentDigest: old.revision)
        }
        #expect(f.store().entries.isEmpty)
    }

    @Test func sameDigestRepairsCorruptionBeforeEvictingUnrelatedLRU() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(8)
        let data = Data([1, 2, 3, 4])
        let other = try f.save(store, "other", data)
        let old = try f.save(store, "track", data)
        let lease = try store.acquire(old.id)
        let writer = try FileHandle(forWritingTo: lease.url)
        try writer.write(contentsOf: Data([0, 0, 0, 0]))
        try writer.close()
        #expect(throws: OfflinePlaybackStoreError.notCached) { try lease.validatedURL() }
        lease.release()
        let failed = try f.stage(store, "track", data)
        try Data([1]).write(to: failed.file)
        #expect(throws: OfflinePlaybackStoreError.invalidPayload) {
            try store.finish(failed.id, verifiedBytes: 4, contentDigest: old.revision)
        }
        #expect(store.entries == [old, other])
        let generation = store.captureGeneration
        let repaired = try f.save(store, "track", data)
        #expect(repaired.id != old.id)
        #expect(repaired.revision == old.revision)
        #expect(store.captureGeneration == generation)
        #expect(store.entries == [repaired, other])
        #expect(store.usedBytes == 8)
        let reopened = f.store()
        #expect(reopened.entries == [repaired, other])
        let fresh = try reopened.acquire(repaired.id)
        defer { fresh.release() }
        #expect(try Data(contentsOf: fresh.validatedURL()) == data)
    }

    @Test func crashBeforeOldIndexUnlinkCannotReviveOldCopyEvenWithClockRollback() throws {
        for bytes in [Data([1, 2, 3, 4]), Data([4, 3, 2, 1])] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let store = f.store()
            let old = try f.save(store, "track", Data([1, 2, 3, 4]))
            let directory = f.root.appendingPathComponent("entries").appendingPathComponent(old.id.uuidString)
            let backup = f.root.appendingPathComponent("before")
            try FileManager.default.copyItem(at: directory, to: backup)
            f.now -= 100
            let replacement = try f.save(store, "track", bytes)
            #expect(store.entries == [replacement])
            // Reconstruct exactly the published directories immediately after rename.
            try FileManager.default.moveItem(at: backup, to: directory)
            let cold = f.store()
            #expect(cold.entries == [replacement])
            #expect(cold.usedBytes == 4)
            #expect(!FileManager.default.fileExists(atPath: directory.path))
            cold.remove(replacement.id)
            #expect(f.store().entries.isEmpty)
        }
    }

    @Test func latePinCannotFundRefreshAndRemainsReadableUntilRelease() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(4)
        let first = Data([1, 2, 3, 4])
        let second = Data([4, 3, 2, 1])
        let old = try f.save(store, "track", first)
        let ticket = try f.stage(store, "track", second)
        let lease = try store.acquire(old.id)
        #expect(throws: OfflinePlaybackStoreError.insufficientRoom) {
            try store.finish(ticket.id, verifiedBytes: 4, contentDigest: f.digest(second))
        }
        #expect(store.entries == [old])
        store.setLimit(8)
        let replacement = try f.save(store, "track", second)
        #expect(store.entries == [replacement])
        #expect(store.usedBytes == 8)
        #expect(store.pendingRemoval)
        #expect(throws: OfflinePlaybackStoreError.notCached) { try store.acquire(old.id) }
        #expect(try Data(contentsOf: lease.validatedURL()) == first)
        lease.release()
        #expect(store.usedBytes == 4)
        #expect(!store.pendingRemoval)
        #expect(f.store().entries == [replacement])
    }

    @Test func pilotStillUsesRevisionKeysAndIndependentRemoval() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        func pilot(_ byte: UInt8) throws -> OfflinePlaybackReservation {
            let data = Data([byte])
            let ticket = try store.begin(name: "Test.mp3", mediaKind: .audio, scope: "fixture",
                                         revision: f.digest(data), expectedBytes: 1)
            try data.write(to: ticket.file)
            return ticket
        }
        let first = try store.finish(pilot(1).id, verifiedBytes: 1)
        #expect(throws: OfflinePlaybackStoreError.duplicate) { try pilot(1) }
        let second = try store.finish(pilot(2).id, verifiedBytes: 1)
        #expect(store.entries.count == 2)
        let third = try pilot(3)
        store.remove(first.id)
        #expect(store.isAdmitted(third.id))
        let result = try store.finish(third.id, verifiedBytes: 1)
        #expect(Set(f.store().entries.map(\.id)) == [second.id, result.id])
    }
}
