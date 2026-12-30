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
        var onCapacityCheck: (@MainActor () -> Void)?
        var root: URL { directory.appendingPathComponent("OfflinePlayback", isDirectory: true) }

        init() throws {
            let suite = "wharf.offline.tests.\(UUID())"
            self.suite = suite
            defaults = try #require(UserDefaults(suiteName: suite))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        func store() -> OfflinePlaybackStore {
            let store = OfflinePlaybackStore(root: root, defaults: defaults, clock: { self.now }, capacity: { _ in
                self.onCapacityCheck?()
                return self.free
            })
            store.playlistEntryIDs = { _ in [] } // This fixture has an empty library.
            return store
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

        func telegramStage(_ store: OfflinePlaybackStore, _ scope: String, _ bytes: Int64 = 4,
                           automatic: Bool = true) throws -> OfflinePlaybackReservation {
            try store.begin(name: "Song.m4a", mediaKind: .audio, scope: PlayedMusicPolicy.scopePrefix + scope,
                            revision: String(repeating: "b", count: 64), expectedBytes: bytes,
                            stageExtension: "m4a", automaticTelegram: automatic)
        }

        func publish(_ store: OfflinePlaybackStore, _ stage: OfflinePlaybackReservation) throws -> OfflinePlaybackEntry {
            now += 1
            try Data(repeating: 31, count: Int(stage.allowance)).write(to: stage.file)
            return try store.finish(stage.id, verifiedBytes: stage.allowance, contentDigest: revision)
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @Test func automaticPreferencePersistsIndependentlyOfExistingLimitAndSavedCopies() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.defaults.set(0, forKey: "offlinePlaybackCacheLimitBytes") // Upgrade with the whole cache Off.
        let store = f.store()
        #expect(store.limitBytes == 0)
        #expect(store.automaticallyCacheTelegramMusic)
        let initial = store.automaticGeneration
        let captures = store.captureGeneration
        store.setAutomaticallyCacheTelegramMusic(true)
        #expect(store.automaticGeneration == initial)
        store.setAutomaticallyCacheTelegramMusic(false)
        let disabled = store.automaticGeneration
        #expect(disabled != initial)
        #expect(store.captureGeneration == captures)
        let reopened = f.store()
        #expect(!reopened.automaticallyCacheTelegramMusic)
        reopened.setAutomaticallyCacheTelegramMusic(true)
        #expect(reopened.limitBytes == 0)
        #expect(throws: OfflinePlaybackStoreError.disabled) { try f.telegramStage(reopened, "off") }
        reopened.setLimit(12)
        let saved = try f.publish(reopened, f.telegramStage(reopened, "saved"))
        let manual = try f.telegramStage(reopened, "manual", automatic: false)
        reopened.setAutomaticallyCacheTelegramMusic(false)
        #expect(reopened.isAdmitted(manual.id))
        let explicit = try f.publish(reopened, manual)
        #expect(!explicit.isAutomaticTelegram)
        #expect(throws: OfflinePlaybackStoreError.disabled) { try f.telegramStage(reopened, "blocked") }
        let cold = f.store()
        #expect(!cold.automaticallyCacheTelegramMusic)
        #expect(cold.limitBytes == 12)
        #expect(cold.entries == [explicit, saved])
        #expect(cold.entries.last?.isAutomaticTelegram == true)
    }

    @Test func clearDuringAutomaticCapacityCheckFencesThePendingReservation() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        f.onCapacityCheck = { [weak store] in store?.clear() }
        #expect(throws: OfflinePlaybackStoreError.cancelled) { try f.telegramStage(store, "stale") }
        #expect(!store.hasAdmittedWriter && !store.pendingRemoval)
    }

    @Test func automaticAdmissionProtectsLegacyDeliberateAndPinnedCopies() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let original = f.store()
        original.setLimit(12)
        let legacy = try f.publish(original, f.telegramStage(original, "legacy"))
        let index = f.root.appending(path: "entries/\(legacy.id.uuidString)/entry.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: index))
        var fields = try #require(json as? [String: Any])
        let marker = fields.removeValue(forKey: "automaticTelegram") as? Bool
        #expect(marker == true)
        try JSONSerialization.data(withJSONObject: fields).write(to: index)
        let store = f.store()
        let restored = try #require(store.entries.first)
        #expect(restored.id == legacy.id && !restored.isAutomaticTelegram)
        let manual = try f.publish(store, f.telegramStage(store, "manual", automatic: false))
        // Provisional capture revisions must not supersede an intentional save even below the cap.
        #expect(throws: OfflinePlaybackStoreError.duplicate) { try f.telegramStage(store, "manual") }
        let auto = try f.publish(store, f.telegramStage(store, "auto"))
        #expect(throws: OfflinePlaybackStoreError.insufficientRoom) { try f.telegramStage(store, "large", 5) }
        let lease = try store.acquire(auto.id)
        #expect(throws: OfflinePlaybackStoreError.insufficientRoom) { try f.telegramStage(store, "pinned") }
        #expect(!store.hasAdmittedWriter)
        #expect(store.entries == [auto, manual, restored])
        #expect(try Data(contentsOf: lease.validatedURL()).count == 4)
        lease.release()
        let replacement = try f.publish(store, f.telegramStage(store, "replacement"))
        #expect(f.store().entries == [replacement, manual, restored])
    }

    @Test func unavailablePlaylistsBlockOnlyDestructiveAutomaticReplacement() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(4)
        var checks = 0
        store.playlistEntryIDs = { _ in checks += 1; return nil }
        let saved = try f.publish(store, f.telegramStage(store, "saved"))
        #expect(checks == 0)
        #expect(throws: OfflinePlaybackStoreError.insufficientRoom) { try f.telegramStage(store, "blocked") }
        #expect(checks == 1 && store.entries == [saved])
        store.playlistEntryIDs = { _ in [] }
        let pending = try f.telegramStage(store, "pending")
        store.playlistEntryIDs = { _ in checks += 1; return nil }
        store.reportWritten(4, for: pending.id)
        #expect(checks == 1)
        #expect(throws: OfflinePlaybackStoreError.insufficientRoom) { try f.publish(store, pending) }
        #expect(checks == 2 && store.entries == [saved] && !store.hasAdmittedWriter && !store.loadFailed)
        let manual = try f.publish(store, f.telegramStage(store, "manual", automatic: false))
        #expect(store.entries == [manual] && checks == 2)
    }

    @Test func publicationReplansAutomaticLRUAndNormalTrimsPreferAutomaticCopies() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(12)
        let old = try f.save(store, "deliberate", 4)
        let first = try f.publish(store, f.telegramStage(store, "first"))
        let second = try f.publish(store, f.telegramStage(store, "second"))
        let incoming = try f.telegramStage(store, "third")
        f.now += 1
        store.markPlayed(first.id)
        #expect(store.entries.map(\.id) == [first.id, second.id, old.id])
        let third = try f.publish(store, incoming)
        #expect(store.entries.map(\.id) == [third.id, first.id, old.id])
        let deliberate = try f.save(store, "another", 4)
        #expect(store.entries == [deliberate, third, old])
        store.setLimit(8)
        #expect(f.store().entries == [deliberate, old])
    }

    @Test func latePinOrPromotionDeniesAutomaticPublicationWithoutPartialEviction() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(12)
        let saved = try f.save(store, "saved", 4)
        let auto = try f.publish(store, f.telegramStage(store, "auto"))
        let other = try f.publish(store, f.telegramStage(store, "other"))
        let first = try f.telegramStage(store, "first", 8)
        let lease = try store.acquire(auto.id)
        #expect(throws: OfflinePlaybackStoreError.insufficientRoom) { try f.publish(store, first) }
        #expect(store.entries == [other, auto, saved])
        #expect(!FileManager.default.fileExists(atPath: first.directory.path))
        lease.release()
        let second = try f.telegramStage(store, "second", 8)
        let playing = try store.acquire(auto.id)
        try store.promoteTelegramCopy(auto.id)
        try store.promoteTelegramCopy(auto.id)
        #expect(try playing.validatedURL() == playing.url)
        playing.release() // The promotion alone must now protect the entry.
        let promoted = try #require(store.entries.first { $0.id == auto.id })
        #expect(!promoted.isAutomaticTelegram && promoted.hasSamePayload(as: auto))
        #expect(throws: OfflinePlaybackStoreError.insufficientRoom) { try f.publish(store, second) }
        #expect(store.usedBytes == 12)
        #expect(!store.pendingRemoval && !store.loadFailed)
        let cold = f.store()
        #expect(cold.entries == [other, promoted, saved])
        #expect(throws: OfflinePlaybackStoreError.insufficientRoom) { try f.telegramStage(cold, "large", 5) }
        cold.remove(auto.id)
        #expect(throws: OfflinePlaybackStoreError.notCached) { try cold.promoteTelegramCopy(auto.id) }
    }

    @Test func deliberateClaimKeepsTheWriterAndPublishesWithoutTheAutomaticFlag() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        let ticket = try f.telegramStage(store, "shared")
        let dispatched = ticket.dispatch.claimDispatch(cancel: {})
        #expect(dispatched)
        try Data([1, 2, 3, 4]).write(to: ticket.file)
        store.reportWritten(4, for: ticket.id)
        #expect(throws: OfflinePlaybackStoreError.cancelled) { try store.claimTelegramWriter(UUID()) }
        try store.claimTelegramWriter(ticket.id)
        #expect(throws: OfflinePlaybackStoreError.cancelled) { try store.claimTelegramWriter(ticket.id) }
        store.setAutomaticallyCacheTelegramMusic(false)
        #expect(store.isAdmitted(ticket.id))
        #expect(ticket.dispatch.allowsWorkerDispatch)
        let result = try store.finish(ticket.id, verifiedBytes: 4, contentDigest: f.revision)
        #expect(!result.isAutomaticTelegram)
        #expect(f.store().entries == [result])
    }

    enum AutomaticFence: CaseIterable, Sendable { case preference, clear, shrink, remove, disable }

    @Test(arguments: AutomaticFence.allCases)
    func staleAutomaticWorkCannotBeClaimedOrPublished(_ fence: AutomaticFence) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(12)
        let existing = try f.publish(store, f.telegramStage(store, "existing"))
        let lease = try store.acquire(existing.id)
        let generation = store.automaticGeneration
        let ticket = try f.telegramStage(store, "pending")
        let cancels = DispatchSemaphore(value: 0)
        #expect(ticket.dispatch.claimDispatch { cancels.signal() })
        switch fence {
        case .preference:
            store.setAutomaticallyCacheTelegramMusic(false)
            store.setAutomaticallyCacheTelegramMusic(true)
            #expect(store.automaticGeneration != generation)
        case .clear: store.clear()
        case .shrink: store.setLimit(10)
        case .remove: store.remove(existing.id)
        case .disable: store.setLimit(0)
        }
        store.setLimit(12)
        if fence != .preference { #expect(store.automaticGeneration == generation) }
        #expect(cancels.wait(timeout: .now()) == .success)
        #expect(!store.isAdmitted(ticket.id))
        #expect(throws: OfflinePlaybackStoreError.cancelled) { try store.claimTelegramWriter(ticket.id) }
        #expect(throws: OfflinePlaybackStoreError.cancelled) { try f.publish(store, ticket) }
        #expect(!FileManager.default.fileExists(atPath: ticket.directory.path))
        #expect(try Data(contentsOf: lease.validatedURL()).count == 4)
        let retained = fence == .preference || fence == .shrink
        #expect(store.usedBytes == 4)
        lease.release()
        #expect(store.usedBytes == (retained ? 4 : 0))
        #expect(f.store().entries == (retained ? [existing] : []))
    }

    @Test func clearFencesDispatchAndRejectsLateVerifiedPayload() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        _ = try f.save(store, "retained", 4)
        let reservation = try f.begin(store, "new", 4)
        let cancels = DispatchSemaphore(value: 0)
        #expect(reservation.dispatch.claimDispatch { cancels.signal() })
        store.clear()
        store.clear()
        #expect(cancels.wait(timeout: .now()) == .success)
        #expect(cancels.wait(timeout: .now()) == .timedOut)
        try Data(repeating: 91, count: 4).write(to: reservation.file)
        #expect(throws: OfflinePlaybackStoreError.cancelled) { try store.finish(reservation.id, verifiedBytes: 4) }
        #expect(!FileManager.default.fileExists(atPath: reservation.directory.path))
        #expect(store.entries.isEmpty)
        #expect(f.store().entries.isEmpty)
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

    @Test func failedAndCanceledKnownFillsKeepFullCachePlayable() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(8)
        let old = try f.save(store, "old", 4)
        let recent = try f.save(store, "recent", 4)
        let oldBytes = Data(repeating: 23, count: 4)

        let failed = try f.begin(store, "workerFailure", 4)
        try Data([1, 2]).write(to: failed.file)
        store.reportWritten(2, for: failed.id)
        store.reconcile()
        #expect(store.entries == [recent, old])
        #expect(store.usedBytes == 10)
        #expect(store.isAdmitted(failed.id))
        #expect(throws: OfflinePlaybackStoreError.busy) { try f.begin(store, "overlap", 1) }
        store.abort(failed.id) // The worker reported terminal failure, not a verified receipt.
        #expect(!FileManager.default.fileExists(atPath: failed.directory.path))
        #expect(store.usedBytes == 8)

        let short = try f.begin(store, "badPayload", 4)
        try Data([3, 4, 5]).write(to: short.file)
        #expect(throws: OfflinePlaybackStoreError.invalidPayload) { try store.finish(short.id, verifiedBytes: 4) }
        #expect(!FileManager.default.fileExists(atPath: short.directory.path))

        let canceled = try store.begin(name: old.name, mediaKind: old.mediaKind, scope: old.scope,
                                       revision: String(repeating: "b", count: 64), expectedBytes: 4)
        store.cancel(canceled.id)
        try Data([7, 8, 9, 10]).write(to: canceled.file)
        store.reportWritten(4, for: canceled.id)
        #expect(store.usedBytes == 12)
        #expect(throws: OfflinePlaybackStoreError.busy) { try f.begin(store, "stillFenced", 1) }
        #expect(throws: OfflinePlaybackStoreError.cancelled) { try store.finish(canceled.id, verifiedBytes: 4) }
        #expect(!FileManager.default.fileExists(atPath: canceled.directory.path))
        #expect(store.usedBytes == 8)
        let reopened = f.store()
        #expect(reopened.entries == [recent, old])
        let lease = try reopened.acquire(old.id)
        #expect(try Data(contentsOf: lease.validatedURL()) == oldBytes)
        lease.release()
    }

    @Test func publishReplansLRUAndPreservesPinnedOriginalAndDownload() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(12)
        let pinnedOldest = try f.save(store, "oldest", 4)
        let playedDuringFill = try f.save(store, "middle", 4)
        let victim = try f.save(store, "newest", 4)
        let original = f.directory.appendingPathComponent("SyntheticOriginal.m4a")
        let download = f.directory.appendingPathComponent("SeparateDownload.m4a")
        let incoming = Data([1, 2, 3, 4])
        try incoming.write(to: original)
        try incoming.write(to: download)

        let r = try f.begin(store, "replacement", 4)
        // Both changes occur after admission. A plan kept from begin would evict the wrong file.
        let pin = try store.acquire(pinnedOldest.id)
        f.now += 1
        store.markPlayed(playedDuringFill.id)
        #expect(store.entries.map(\.id) == [playedDuringFill.id, victim.id, pinnedOldest.id])
        try Data(contentsOf: original).write(to: r.file)
        store.reportWritten(4, for: r.id)
        #expect(store.usedBytes == 16)
        f.now += 1
        let replacement = try store.finish(r.id, verifiedBytes: 4)
        #expect(store.entries.map(\.id) == [replacement.id, playedDuringFill.id, pinnedOldest.id])
        #expect(store.usedBytes == 12)
        #expect(throws: OfflinePlaybackStoreError.notCached) { try store.acquire(victim.id) }
        #expect(try Data(contentsOf: pin.validatedURL()) == Data(repeating: 23, count: 4))
        let new = try store.acquire(replacement.id)
        #expect(try Data(contentsOf: new.validatedURL()) == incoming)
        #expect(Set([new.url, original, download]).count == 3)
        #expect(try Data(contentsOf: original) == incoming)
        #expect(try Data(contentsOf: download) == incoming)
        pin.release()
        new.release()
        #expect(f.store().entries.map(\.id) == [replacement.id, playedDuringFill.id, pinnedOldest.id])
    }

    @Test func newlyPinnedAndRetiredBytesCanBlockPublishWithoutEvictingOthers() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(8)
        let a = try f.save(store, "a", 4)
        let b = try f.save(store, "b", 4)
        let r = try f.begin(store, "needsBoth", 6)
        let lease = try store.acquire(a.id)
        store.remove(a.id)
        try Data(repeating: 3, count: 6).write(to: r.file)
        #expect(throws: OfflinePlaybackStoreError.insufficientRoom) { try store.finish(r.id, verifiedBytes: 6) }
        #expect(store.entries == [b])
        #expect(store.usedBytes == 8)
        #expect(store.pendingRemoval)
        #expect(try Data(contentsOf: lease.validatedURL()).count == 4)
        lease.release()
        #expect(!store.pendingRemoval)
        #expect(store.usedBytes == 4)
    }

    @Test func shrinkingThenIncreasingOrClearingCannotResurrectAStage() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(8)
        let old = try f.save(store, "old", 4)
        let recent = try f.save(store, "recent", 4)
        let r = try f.begin(store, "replacement", 4)
        try Data([1, 2, 3, 4]).write(to: r.file)
        store.reportWritten(4, for: r.id)
        store.setLimit(7)
        store.setLimit(8)
        #expect(store.entries == [recent])
        #expect(!store.contains(scope: old.scope, revision: old.revision)) // Limit change, not the fill.
        #expect(throws: OfflinePlaybackStoreError.cancelled) { try store.finish(r.id, verifiedBytes: 4) }
        let next = try f.begin(store, "afterLowering", 8)
        try Data(repeating: 3, count: 8).write(to: next.file)
        store.clear()
        #expect(store.entries.isEmpty)
        #expect(FileManager.default.fileExists(atPath: next.file.path))
        #expect(throws: OfflinePlaybackStoreError.cancelled) { try store.finish(next.id, verifiedBytes: 8) }
        #expect(store.usedBytes == 0)
    }

    @Test func failedLimitTrimCannotFundASecondStageOrMakeAbortEvictMore() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(12)
        let a = try f.save(store, "a", 4)
        let b = try f.save(store, "b", 4)
        let c = try f.save(store, "c", 4)
        let r = try f.begin(store, "willBeFenced", 4)
        try Data([1, 2]).write(to: r.file)
        let blocked = f.root.appendingPathComponent("entries").appendingPathComponent(a.id.uuidString)
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blocked.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
        store.setLimit(4)
        #expect(store.loadFailed)
        #expect(!store.isAdmitted(r.id))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
        store.abort(r.id)
        #expect(store.entries == [c, b]) // Only the already pending removal is retried.
        #expect(store.usedBytes == 8)
        #expect(throws: OfflinePlaybackStoreError.insufficientRoom) { try f.begin(store, "overCap", 4) }
        #expect(store.entries == [c, b])
        store.reconcile()
        #expect(store.entries == [c])
        #expect(store.usedBytes == 4)
    }

    @Test func clearRemainsAvailableForLiveWriterWhenOnlyRetiredPinnedBytesRemain() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(8)
        let entry = try f.save(store, "last", 4)
        let lease = try store.acquire(entry.id)
        store.remove(entry.id)
        #expect(store.entries.isEmpty)
        #expect(store.pendingRemoval)
        #expect(!store.canClear)
        let r = try f.begin(store, "live", 4)
        try Data([1, 2, 3, 4]).write(to: r.file)
        #expect(store.hasAdmittedWriter)
        #expect(store.canClear)
        store.clear()
        #expect(!store.hasAdmittedWriter)
        #expect(!store.canClear)
        #expect(throws: OfflinePlaybackStoreError.cancelled) { try store.finish(r.id, verifiedBytes: 4) }
        #expect(try Data(contentsOf: lease.validatedURL()).count == 4)
        lease.release()
        #expect(store.usedBytes == 0)
    }

    @Test func postCommitCleanupFailureDoesNotFailVerifiedFillAndBlocksAnotherWriter() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(4)
        let old = try f.save(store, "old", 4)
        let r = try f.begin(store, "replacement", 4)
        try Data([1, 2, 3, 4]).write(to: r.file)
        let victimDirectory = f.root.appendingPathComponent("entries").appendingPathComponent(old.id.uuidString)
        let files = FileManager.default
        // Readable for publish-time reconciliation, but unlinking the index must fail.
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: victimDirectory.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: victimDirectory.path) }
        f.now += 1
        let replacement = try store.finish(r.id, verifiedBytes: 4)
        #expect(store.entries == [replacement])
        #expect(store.loadFailed)
        #expect(store.pendingRemoval)
        #expect(store.usedBytes == nil)
        #expect(throws: OfflinePlaybackStoreError.storageUnavailable) { try f.begin(store, "blocked", 1) }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: victimDirectory.path)
        store.reconcile()
        #expect(store.entries == [replacement])
        #expect(store.usedBytes == 4)
        #expect(!store.loadFailed)
        #expect(!store.pendingRemoval)
        #expect(!files.fileExists(atPath: victimDirectory.path))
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

        store.setLimit(4)
        let old = try f.save(store, "old", 4)
        let collision = try f.begin(store, "collision", 4)
        try Data([1, 2, 3, 4]).write(to: collision.file)
        let final = f.root.appendingPathComponent("entries").appendingPathComponent(collision.id.uuidString)
        try FileManager.default.createDirectory(at: final, withIntermediateDirectories: false)
        let sentinel = final.appendingPathComponent("sentinel")
        try Data([74]).write(to: sentinel)
        #expect(throws: OfflinePlaybackStoreError.storageUnavailable) { try store.finish(collision.id, verifiedBytes: 4) }
        #expect(try Data(contentsOf: sentinel) == Data([74]))
        #expect(store.entries == [old])
        #expect(store.contains(scope: old.scope, revision: old.revision))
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
