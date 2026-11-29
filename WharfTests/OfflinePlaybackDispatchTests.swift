#if DEBUG && targetEnvironment(simulator)
import Foundation
import Testing
@testable import Wharf

/// Run on an owned Builder simulator with one independently pinned loopback fixture
/// lane per process. The listener counts actual GETs and stalls after a partial write.
@MainActor
@Suite(.disabled(if: ProcessInfo.processInfo.environment["WHARF_4186_LANE"] == nil), .serialized)
struct OfflinePlaybackDispatchTests {
    private enum Invalidation: CaseIterable {
        case cancel, clear, background

        @MainActor func apply(to model: AppModel) {
            switch self {
            case .cancel, .background: model.suspendOfflineFill() // Same synchronous entry as scene background and Transfers.
            case .clear: model.offlinePlayback.clear()
            }
        }
    }

    @MainActor
    private struct Fixture {
        let model = AppModel()
        let fixture: OfflinePlaybackPilot.Fixture
        let file: FileRef?
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let original: URL
        let download: URL
        let originalInode: UInt64
        let downloadInode: UInt64
        let defaults = UserDefaults.standard
        let retained: OfflinePlaybackEntry
        let existing = Data("already playable fixture".utf8)

        @MainActor init() throws {
            let lane = try #require(ProcessInfo.processInfo.environment["WHARF_4186_LANE"])
            if lane == "http" {
                let manifest = try #require(OfflinePlaybackPilot.manifest)
                fixture = try #require(manifest.files.first)
                let id = UUID()
                model.connections = [Connection(id: id, name: "Owned sample", service: .webdav, address: manifest.origin,
                                                user: "", share: "", startFolder: "", guest: true, usesPrivateKey: false,
                                                hostKey: "", fingerprint: "")]
                file = FileRef(location: .connection(id), directory: (fixture.path as NSString).deletingLastPathComponent,
                               name: (fixture.path as NSString).lastPathComponent, size: fixture.bytes)
            } else {
                #if WHARF_OFFLINE_HTTPS_QA
                #expect(lane == "https")
                let catalog = try #require(OfflinePlaybackHTTPSFixture.catalog)
                fixture = try #require(catalog.files.first)
                let input = try #require(ProcessInfo.processInfo.environment["WHARF_4186_SECRET_FILE"])
                try OfflinePlaybackHTTPSCredential.set(String(contentsOfFile: input, encoding: .utf8))
                file = nil
                #else
                throw CocoaError(.featureUnsupported)
                #endif
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            original = directory.appendingPathComponent("Source.m4a")
            download = directory.appendingPathComponent("Download.m4a")
            try existing.write(to: original)
            try existing.write(to: download)
            originalInode = try Self.inode(original)
            downloadInode = try Self.inode(download)
            #expect(originalInode != downloadInode)
            let store = model.offlinePlayback
            store.clear()
            // The new fill would have to evict this older copy on publication.
            store.setLimit(fixture.bytes)
            let prior = try store.begin(name: "Retained.m4a", mediaKind: .audio, scope: "prior", revision: fixture.sha256,
                                        expectedBytes: Int64(existing.count))
            try existing.write(to: prior.file)
            retained = try store.finish(prior.id, verifiedBytes: Int64(existing.count))
        }

        @MainActor func start() throws -> UUID {
            if let file { model.cacheForOffline(file) }
            else {
                #if WHARF_OFFLINE_HTTPS_QA
                model.cacheHTTPSFixtureForOffline(path: fixture.path)
                #endif
            }
            let job = try #require(model.offlineCacheJob)
            #expect(job.active)
            return job.id
        }

        @MainActor func verifyDisk(cleared: Bool) throws {
            if cleared { #expect(model.offlinePlayback.entries.isEmpty) }
            else { #expect(model.offlinePlayback.entries == [retained]) }
            let stages = URL.cachesDirectory.appendingPathComponent("Wharf/OfflinePlayback/.staging", isDirectory: true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: stages.path).isEmpty)
            let reopened = OfflinePlaybackStore()
            if cleared { #expect(reopened.entries.isEmpty) }
            else {
                #expect(reopened.entries == [retained])
                let lease = try reopened.acquire(retained.id)
                #expect(try Data(contentsOf: lease.validatedURL()) == existing)
                lease.release()
            }
            #expect(try Data(contentsOf: original) == existing)
            #expect(try Data(contentsOf: download) == existing)
            #expect(try Self.inode(original) == originalInode)
            #expect(try Self.inode(download) == downloadInode)
        }

        @MainActor func cleanUp() {
            #if WHARF_OFFLINE_HTTPS_QA
            if file == nil { try? OfflinePlaybackHTTPSCredential.remove() }
            #endif
            model.offlinePlayback.clear()
            model.offlinePlayback.setLimit(OfflinePlaybackStore.defaultLimit)
            try? FileManager.default.removeItem(at: directory)
        }

        static func inode(_ url: URL) throws -> UInt64 {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return try #require(attributes[.systemFileNumber] as? NSNumber).uint64Value
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(8)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition())
    }

    @Test func queuedCancelClearAndBackgroundNeverReachEngine() async throws {
        for invalidation in Invalidation.allCases {
            let f = try Fixture()
            defer { f.cleanUp() }
            let id: UUID
            do {
                let queue = EngineClient.offlineCacheQueue
                queue.suspend()
                defer { queue.resume() }
                id = try f.start() // The call enqueues synchronously; the actual bridge is held.
                invalidation.apply(to: f.model)
                #expect(!f.model.offlinePlayback.isAdmitted(id))
                #expect(f.model.offlineCacheJob?.state == .canceled)
                let stage = URL.cachesDirectory.appendingPathComponent("Wharf/OfflinePlayback/.staging/\(id.uuidString)")
                #expect(!FileManager.default.fileExists(atPath: stage.path))
            }
            try await waitUntil { f.model.offlineCacheJob?.active == false }
            #expect(f.model.offlineCacheJob?.state == .canceled)
            #expect(f.model.offlineCacheJob?.copied == 0)
            do {
                _ = try await EngineClient.callGo(EngineRequest(op: "cacheStatus", id: id.uuidString))
                Issue.record("A fenced queued start registered a Go worker")
            } catch let error as EngineFailure { #expect(error.code == "notfound") }
            try f.verifyDisk(cleared: invalidation == .clear)
        }
    }

    @Test func startedPartialCancelAndClearStopEngineAndCleanStage() async throws {
        for invalidation in [Invalidation.cancel, .clear] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let id = try f.start()
            try await waitUntil { (f.model.offlineCacheJob?.copied ?? 0) > 0 }
            let stage = URL.cachesDirectory.appendingPathComponent("Wharf/OfflinePlayback/.staging/\(id.uuidString)/payload")
            #expect(FileManager.default.fileExists(atPath: stage.path))
            #expect(f.model.offlineCacheJob?.state == .copying)
            invalidation.apply(to: f.model)
            invalidation.apply(to: f.model) // Idempotent while the same writer drains.
            #expect(!f.model.offlinePlayback.isAdmitted(id))
            try await waitUntil { f.model.offlineCacheJob?.active == false }
            #expect(f.model.offlineCacheJob?.state == .canceled)
            let terminal = try await EngineClient.callGo(EngineRequest(op: "cacheStatus", id: id.uuidString)).data
            #expect(terminal?.state == "canceled")
            #expect(terminal?.sha256 == nil)
            #expect((terminal?.bytes ?? 0) > 0 && (terminal?.bytes ?? 0) < f.fixture.bytes)
            try f.verifyDisk(cleared: invalidation == .clear)
        }
    }
}
#endif
