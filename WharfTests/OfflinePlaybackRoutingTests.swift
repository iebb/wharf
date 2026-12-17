import AVFoundation
import Foundation
import Testing
@testable import Wharf

@MainActor
struct OfflinePlaybackRoutingTests {
    @Test func cachedAudioUsesTheLeasedFileAndPinsThroughMinimization() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let entry = try fixture.publish(name: "Track.wav", kind: .audio, bytes: Self.wave())
        let probe = try fixture.store.acquire(entry.id)
        let localURL = try probe.validatedURL()
        probe.release()

        try fixture.viewer.openOffline(entry.id)
        let playback = fixture.playback
        #expect(fixture.viewer.surface == .nowPlaying)
        #expect(fixture.viewer.openFolder == nil)
        #expect(playback.offlineEntryID == entry.id)
        #expect(playback.current == nil)
        #expect(playback.isActive)
        #expect(fixture.store.entries.first?.lastPlayedAt == nil)
        let remote = FileRef(location: .connection(UUID()), directory: "", name: "Remote.mp3", size: nil)
        playback.playNext(remote)
        playback.addToQueue(remote)
        #expect(playback.queue.isEmpty)
        #expect(!playback.remoteCommandIsEnabled(.next, for: playback.itemID))

        await wait { playback.phase != .loading }
        try #require(playback.phase == .ready)
        #expect(playback.session == nil)
        #expect(playback.seekable)
        #expect((playback.player.currentItem?.asset as? AVURLAsset)?.url == localURL)
        #expect(playback.lyrics.state == .idle)
        await wait { fixture.store.entries.first?.lastPlayedAt != nil }
        #expect(fixture.store.entries.first?.lastPlayedAt != nil)
        playback.pause()

        // Simulates Done/swiping down on Now Playing. The paused mini-player
        // must still own both the AV item and the cache pin.
        fixture.viewer.surface = nil
        fixture.store.remove(entry.id)
        #expect(throws: OfflinePlaybackStoreError.notCached) { try fixture.viewer.openOffline(entry.id) }
        #expect(fixture.viewer.surface == nil)
        #expect(playback.offlineEntryID == entry.id)
        #expect(playback.isActive)
        #expect(FileManager.default.fileExists(atPath: localURL.path))
        playback.close()
        #expect(playback.player.currentItem == nil)
        await wait { !FileManager.default.fileExists(atPath: localURL.path) }
        #expect(!FileManager.default.fileExists(atPath: localURL.path))
    }

    @Test func openingOfflineRetiresPendingEmailPreviewButStaleCacheDoesNot() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let entry = try fixture.publish(name: "Track.wav", kind: .audio, bytes: Self.wave())
        let connectionID = UUID()
        fixture.viewer.model.connections = [Connection(id: connectionID, name: "Fixture", service: .email,
            address: "127.0.0.1", port: 993, user: "sample", share: "", startFolder: "", guest: false,
            usesPrivateKey: false, hostKey: "", fingerprint: UUID().uuidString)]
        let attachment = FileRef(location: .connection(connectionID), directory: "", name: "note.txt",
                                 size: nil, handle: "\(UUID().uuidString).opaque")
        // Test pending work, not whether the separate email pilot is enabled.
        // This task can't run until this synchronous MainActor test returns.
        if !EmailEngine.enabled {
            fixture.viewer.openEmail(attachment, mimeType: "text/plain")
            #expect(fixture.viewer.fetching == nil)
        }
        let task = Task { @MainActor in }
        let id = UUID().uuidString
        fixture.viewer.beginEmailFetch(for: attachment, id: id, task: task)
        try #require(fixture.viewer.fetching?.id == id)
        #expect(throws: OfflinePlaybackStoreError.notCached) { try fixture.viewer.openOffline(UUID()) }
        #expect(fixture.viewer.fetching?.id == id)
        #expect(!task.isCancelled)
        try fixture.viewer.openOffline(entry.id)
        #expect(task.isCancelled)
        #expect(fixture.viewer.fetching == nil)
        #expect(fixture.viewer.emailDocument == nil)
        #expect(fixture.playback.offlineEntryID == entry.id)
        #expect(fixture.viewer.surface == .nowPlaying)
    }

    @Test func typedVideoFailureDoesNotMarkPlayedOrOpenAFileRoute() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        // The snapshot media kind, not the suffix, chooses the video surface.
        let entry = try fixture.publish(name: "Invalid.wav", kind: .video, bytes: Data(repeating: 0, count: 32))
        try fixture.viewer.openOffline(entry.id)
        let playback = fixture.playback
        #expect(fixture.viewer.surface == .video)
        #expect(playback.isRoutedVideo)
        #expect(!playback.backgroundAudioEnabled)
        await wait { playback.phase != .loading }
        guard case .failed(let failure) = playback.phase else { Issue.record("Expected decoder failure"); return }
        #expect(failure != .cacheMissing)
        #expect(playback.session == nil)
        #expect(playback.current == nil)
        #expect(fixture.store.entries.first?.lastPlayedAt == nil)
    }

    @Test func purgedPayloadAfterAcquireNeverFallsBack() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let entry = try fixture.publish(name: "Track.wav", kind: .audio, bytes: Self.wave())
        let probe = try fixture.store.acquire(entry.id)
        let localURL = try probe.validatedURL()
        try fixture.viewer.openOffline(entry.id)
        // All the above work runs on MainActor without suspension; the load
        // task has not yet opened the payload. Model purge independently of pins.
        try FileManager.default.removeItem(at: localURL)
        probe.release()

        await wait { fixture.playback.phase != .loading }
        #expect(fixture.playback.phase == .failed(.cacheMissing))
        #expect(fixture.playback.player.currentItem == nil)
        #expect(fixture.playback.session == nil)
        #expect(fixture.store.entries.isEmpty)
    }

    @Test func sameSizeReplacementBeforePlaybackIsRejected() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let wave = Self.wave()
        let entry = try fixture.publish(name: "Track.wav", kind: .audio, bytes: wave)
        let probe = try fixture.store.acquire(entry.id)
        let localURL = try probe.validatedURL()
        probe.release()
        try fixture.viewer.openOffline(entry.id)

        // Keep the path and length unchanged, and use valid WAV data so the
        // decoder cannot hide a failure to check the identity of the lease.
        var replacement = wave
        replacement[replacement.count - 1] = 1
        try replacement.write(to: localURL, options: .atomic)

        await wait { fixture.playback.phase != .loading }
        #expect(fixture.playback.phase == .failed(.cacheMissing))
        #expect(fixture.playback.player.currentItem == nil)
        #expect(fixture.playback.session == nil)
        #expect(fixture.playback.offlineEntryID == entry.id)
        #expect(fixture.store.entries.isEmpty)
        #expect(throws: OfflinePlaybackStoreError.notCached) { try fixture.store.acquire(entry.id) }
        #expect(FileManager.default.fileExists(atPath: localURL.path)) // The stale lease is still pinned.
    }

    @Test func retryRevalidatesTheExistingLease() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let wave = Self.wave()
        let entry = try fixture.publish(name: "Track.wav", kind: .audio, bytes: Data(repeating: 0, count: wave.count))
        let probe = try fixture.store.acquire(entry.id)
        let localURL = try probe.validatedURL()
        probe.release()
        try fixture.viewer.openOffline(entry.id)
        let playback = fixture.playback
        await wait { playback.phase != .loading }
        guard case .failed(let failure) = playback.phase else { Issue.record("Expected decoder failure"); return }
        #expect(failure != .cacheMissing)

        try wave.write(to: localURL, options: .atomic)
        playback.retry()
        await wait { playback.phase != .loading }
        #expect(playback.phase == .failed(.cacheMissing))
        #expect(playback.player.currentItem == nil)
        #expect(playback.session == nil)
        #expect(playback.offlineEntryID == entry.id)
        #expect(fixture.store.entries.isEmpty)
    }

    private func wait(until condition: @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    private static func wave() -> Data {
        let frames: UInt32 = 16_000 * 3
        let length = frames * 2
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(length + 36)
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1)) // PCM
        append(UInt16(1)) // mono
        append(UInt32(16_000))
        append(UInt32(32_000))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(length)
        data.append(Data(repeating: 0, count: Int(length)))
        return data
    }

    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suiteName = "wharf.offline.routing.\(UUID())"
        let defaults: UserDefaults
        let store: OfflinePlaybackStore
        let playback: PlaybackController
        let viewer: ViewerCenter

        init() throws {
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            self.defaults = defaults
            store = OfflinePlaybackStore(root: root, defaults: defaults, capacity: { _ in 1_000_000 })
            let model = AppModel()
            model.offlinePlayback = store
            playback = PlaybackController(model: model)
            viewer = ViewerCenter(model: model, playback: playback)
        }

        func publish(name: String, kind: OfflinePlaybackMediaKind, bytes: Data) throws -> OfflinePlaybackEntry {
            let count = Int64(bytes.count)
            let reservation = try store.begin(name: name, mediaKind: kind, scope: "fixture",
                                              revision: String(repeating: "a", count: 64), expectedBytes: count)
            try bytes.write(to: reservation.file)
            return try store.finish(reservation.id, verifiedBytes: count)
        }

        func cleanUp() {
            playback.close()
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
