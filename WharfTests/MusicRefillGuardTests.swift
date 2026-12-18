import AVFoundation
import CryptoKit
import Foundation
import Testing
@testable import Wharf

@MainActor
struct MusicRefillGuardTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let suite = "wharf.refill.\(UUID())"
    private let bytes = Data("test".utf8)
    private var count: Int64 { Int64(bytes.count) }
    private var digest: String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }

    private func reserve(_ store: OfflinePlaybackStore, scope: String) throws -> OfflinePlaybackReservation {
        try store.begin(name: "Track.mp3", mediaKind: .audio, scope: scope,
                        revision: PlayedMusicPolicy.fingerprint([UUID().uuidString]),
                        expectedBytes: count, stageExtension: "mp3")
    }

    private func open(_ store: OfflinePlaybackStore, _ ticket: OfflinePlaybackReservation) throws -> FileHandle {
        FileHandle(fileDescriptor: try store.openCaptureFile(ticket), closeOnDealloc: true)
    }

    #if DEBUG
    @Test func retryAfterPlaybackFailurePreservesPlayingAndPausedIntent() async throws {
        @MainActor func until(_ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            try #require(ready())
        }

        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let file = FileRef(location: .local, directory: "", name: "Track.m4a", size: nil)
        try await DebugMediaFixtures.writeAudio(to: model.localRoot.appending(path: file.name), seconds: 9,
                                                frequency: 440, tags: [])
        let playback = PlaybackController(model: model)
        playback.player.isMuted = true
        do {
            defer { playback.close() }
            try #require(playback.start([file], at: 0))
            try await until { playback.player.timeControlStatus == .playing && playback.elapsed > 0.1 }
            for paused in [false, true] {
                if paused { playback.pause() }
                let item = try #require(playback.player.currentItem)
                let id = playback.itemID
                NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
                try await until { playback.phase == .failed(.read(code: "other")) }
                let position = playback.elapsed
                playback.retry()
                try await until { playback.phase == .ready && playback.player.currentItem?.status == .readyToPlay }
                #expect(playback.itemID != id && playback.current == file)
                #expect(playback.player.currentItem !== item)
                if paused {
                    #expect(playback.player.timeControlStatus == .paused)
                    #expect(abs(playback.player.currentTime().seconds - position) < 0.05)
                } else {
                    try await until { playback.player.timeControlStatus == .playing && playback.elapsed > position + 0.1 }
                }
            }
        }
        await model.mediaHistory.waitForPersistence()
    }
    #endif

    enum Fence: CaseIterable, Sendable {
        case pauseOrSkip, clear, disable, reduce, removeSameTrack, invalidateOwner
    }

    @Test(arguments: Fence.allCases)
    func claimedRefillCannotPublishAfterFence(_ fence: Fence) async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let id = UUID()
        model.connections = [Connection(id: id, name: "Archive", service: .webdav, address: "https://music.invalid/",
                                        port: nil, user: "test", share: "", startFolder: "", guest: false,
                                        usesPrivateKey: false, hostKey: "", fingerprint: "")]
        let cache = root.appending(path: "Store", directoryHint: .isDirectory)
        let store = OfflinePlaybackStore(root: cache, defaults: defaults, capacity: { _ in 1024 })
        model.offlinePlayback = store
        store.setLimit(32)
        let owner = try #require(model.musicOwner(id, create: true))
        let track = FileRef(location: .connection(id), directory: "Album", name: "Track.mp3", size: count)
        let scope = PlayedMusicPolicy.scope(owner: owner, file: track)

        // A real published snapshot makes removal and owner invalidation target this exact scope.
        let seed = try reserve(store, scope: scope)
        let seedFile = try open(store, seed)
        try seedFile.write(contentsOf: bytes)
        try seedFile.close()
        let saved = try store.finish(seed.id, verifiedBytes: count, contentDigest: digest)
        try #require(model.musicConnection(for: saved.scope) == id)

        let generation = store.captureGeneration
        let capture = try reserve(store, scope: scope)
        let original = try open(store, capture)
        #expect(throws: OfflinePlaybackStoreError.busy) { try reserve(store, scope: scope) }
        try original.close()
        store.abort(capture.id)
        let reclaimed = capture.dispatch.claimDispatch(cancel: {})
        #expect(!reclaimed)
        #expect(store.captureGeneration == generation)

        let writer = try reserve(store, scope: scope)
        let output = try open(store, writer)
        // Keep the terminal callback queued on this actor until after the synchronous fence.
        let worker = Task { @MainActor in
            try output.close()
            return Task.isCancelled
        }
        defer { worker.cancel() }
        // Resolve the escaping @Sendable callback before expanding any test macro.
        let accepted = writer.dispatch.claimDispatch(cancel: { worker.cancel() })
        try #require(accepted)
        let duplicated = writer.dispatch.claimDispatch(cancel: {})
        #expect(!duplicated)
        #expect(throws: OfflinePlaybackStoreError.cancelled) {
            try store.finish(capture.id, verifiedBytes: count, contentDigest: digest)
        }
        #expect(store.isAdmitted(writer.id))
        #expect(writer.dispatch.allowsWorkerDispatch)
        #expect(!worker.isCancelled)
        try output.write(contentsOf: bytes)
        store.reportWritten(count, for: writer.id)

        switch fence {
        case .pauseOrSkip: store.cancel(writer.id)
        case .clear: store.clear()
        case .disable: store.setLimit(0)
        case .reduce: store.setLimit(16) // Still enough room for both files.
        case .removeSameTrack: store.remove(saved.id)
        case .invalidateOwner:
            try model.invalidateCachedMusic(id)
            #expect(model.musicOwner(id) == nil)
            #expect(model.musicOwners.generation(id, refresh: true) == nil)
            #expect(model.musicConnection(for: scope) == nil)
        }
        if fence != .pauseOrSkip { #expect(store.captureGeneration != generation) }
        #expect(worker.isCancelled)
        #expect(!writer.dispatch.allowsWorkerDispatch)
        let revived = writer.dispatch.claimDispatch(cancel: {})
        #expect(!revived)
        #expect(!store.isAdmitted(writer.id))
        #expect(store.pendingRemoval)
        #expect(FileManager.default.fileExists(atPath: writer.file.path))
        #expect(throws: OfflinePlaybackStoreError.busy) { try reserve(store, scope: scope) }

        let sawCancellation = try await worker.value
        #expect(sawCancellation)
        #expect(throws: OfflinePlaybackStoreError.cancelled) {
            try store.finish(writer.id, verifiedBytes: count, contentDigest: digest)
        }
        #expect(!store.pendingRemoval)
        #expect(!FileManager.default.fileExists(atPath: writer.directory.path))
        let expected = fence == .pauseOrSkip || fence == .reduce ? [saved] : []
        #expect(store.entries == expected)
        let reopened = OfflinePlaybackStore(root: cache, defaults: defaults)
        #expect(!reopened.loadFailed)
        #expect(reopened.entries == expected)
    }

    @Test(arguments: [false, true])
    func limitReductionInvalidatesPendingHandoff(alreadyReserved: Bool) throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = OfflinePlaybackStore(root: root, defaults: defaults, capacity: { _ in 1024 })
        store.setLimit(32)
        let generation = store.captureGeneration
        let capture = try reserve(store, scope: "music1-track")
        let file = try open(store, capture)
        try file.close()
        store.abort(capture.id)
        #expect(store.captureGeneration == generation)
        #expect(!store.hasAdmittedWriter)
        let pending = alreadyReserved ? try reserve(store, scope: "music1-track") : nil
        store.setLimit(16)
        #expect(store.captureGeneration != generation)
        store.setLimit(32)
        #expect(store.captureGeneration != generation)
        if let pending {
            let revived = pending.dispatch.claimDispatch(cancel: {})
            #expect(!revived)
            #expect(throws: OfflinePlaybackStoreError.cancelled) { try open(store, pending).close() }
            store.abort(pending.id)
        }
        let reclaimed = capture.dispatch.claimDispatch(cancel: {})
        #expect(!reclaimed)
        #expect(throws: OfflinePlaybackStoreError.cancelled) {
            try store.finish(capture.id, verifiedBytes: count, contentDigest: digest)
        }
        #expect(store.entries.isEmpty)
    }

    // Twelve observations span only eleven quarter-second intervals.
    private func expectNotReady(_ clock: inout MusicRefillClock, uptime: Double = 10,
                                elapsed: Double = 20, rate: Double = 1) {
        for tick in 0..<12 {
            let delta = Double(tick) * 0.25
            let ready = clock.sample(uptime: uptime + delta, elapsed: elapsed + rate * delta, rate: rate)
            #expect(!ready, "Unexpected refill at uptime \(uptime + delta), elapsed \(elapsed + rate * delta)")
        }
    }

    @Test(arguments: [1.0, 2.0])
    func needsThreeWallSecondsEvenAtDoubleSpeed(_ rate: Double) {
        var clock = MusicRefillClock()
        expectNotReady(&clock, rate: rate)
        var almost = clock
        let early = almost.sample(uptime: 12.99, elapsed: 20 + 2.99 * rate, rate: rate)
        #expect(!early)
        let eligible = clock.sample(uptime: 13, elapsed: 20 + 3 * rate, rate: rate)
        #expect(eligible)
    }

    @Test(arguments: [0.5, 1.0, 2.0])
    func unevenPositionReportsEarnThreeSecondsOnlyTogether(_ rate: Double) {
        var clock = MusicRefillClock()
        // 250 ms polls reporting alternating 200/300 ms of listening.
        for tick in 0...12 {
            let wall = Double(tick) * 0.25
            let position = (wall - (tick.isMultiple(of: 2) ? 0 : 0.05)) * rate
            let ready = clock.sample(uptime: wall, elapsed: position, rate: rate)
            #expect(ready == (tick == 12))
        }
        #expect(clock.creditedSeconds == 3)
        #expect(clock.mediaSeconds == 3)
    }

    @Test func smallRepeatedShortfallsNeverAccrueListeningTime() {
        var clock = MusicRefillClock()
        // At 3 seconds the position is only 2.544; even a whole song of
        // 38 ms deficits must not add up to a continuous eligible span.
        for tick in 0...48 {
            let ready = clock.sample(uptime: Double(tick) * 0.25, elapsed: Double(tick) * 0.212, rate: 1)
            #expect(!ready)
        }
    }

    @Test func requiresBothClocksDespiteSmallBoundedError() {
        for lead in [-0.05, 0.05] {
            var clock = MusicRefillClock()
            expectNotReady(&clock)
            let wall = lead < 0 ? 3.0 : 2.95
            let tooEarly = clock.sample(uptime: 10 + wall, elapsed: 20 + wall + lead, rate: 1)
            #expect(!tooEarly)
            let eligible = clock.sample(uptime: 13.25, elapsed: 23.25 + lead, rate: 1)
            #expect(eligible)
        }
    }

    @Test func aStaleReadingCannotAnchorTheNewWindow() {
        var clock = MusicRefillClock()
        expectNotReady(&clock)
        let stale = clock.sample(uptime: 12.5, elapsed: 22.5, rate: 1)
        #expect(!stale)
        for tick in 1...12 {
            let delta = Double(tick) * 0.25
            let early = clock.sample(uptime: 12.5 + delta, elapsed: 22.5 + delta, rate: 1)
            #expect(!early)
        }
        let ready = clock.sample(uptime: 15.75, elapsed: 25.75, rate: 1)
        #expect(ready)
    }

    @Test func driftAndSpeedChangeStartNewSpans() {
        for (elapsed, rate) in [(23.12, 1.0), (23.25, 2.0)] {
            var clock = MusicRefillClock()
            expectNotReady(&clock)
            let reset = clock.sample(uptime: 13, elapsed: elapsed, rate: rate)
            #expect(!reset)
            #expect(clock.creditedSeconds == 0)
            for tick in 1...12 {
                let delta = Double(tick) * 0.25
                let ready = clock.sample(uptime: 13 + delta, elapsed: elapsed + rate * delta, rate: rate)
                #expect(ready == (tick == 12))
            }
        }
    }

    @Test func pauseResetDiscardsProgressEvenWhenSamplesLineUp() {
        var clock = MusicRefillClock()
        expectNotReady(&clock)
        clock.reset()
        expectNotReady(&clock, uptime: 13, elapsed: 23)
        let eligible = clock.sample(uptime: 16, elapsed: 26, rate: 1)
        #expect(eligible)
    }

    @Test func seekStallOrClockDiscontinuityBreaksTheWindow() {
        // Last good sample: uptime 12.75, elapsed 22.75.
        for (uptime, elapsed) in [(13.0, 90.0), (13.0, 22.5), (13.0, 22.75),
                                  (12.5, 23.0), (13.76, 23.76)] {
            var clock = MusicRefillClock()
            expectNotReady(&clock)
            expectNotReady(&clock, uptime: uptime, elapsed: elapsed)
        }
    }

    @Test func invalidSamplesCannotCompleteOrBridgeTheWindow() {
        let invalid: [(Double, Double, Double)] = [
            (.nan, 23, 1), (.infinity, 23, 1), (-1, 23, 1),
            (13, .nan, 1), (13, .infinity, 1), (13, -1, 1),
            (13, 23, .nan), (13, 23, .infinity), (13, 23, -1), (13, 23, 0)
        ]
        for (uptime, elapsed, rate) in invalid {
            var clock = MusicRefillClock()
            expectNotReady(&clock)
            let bad = clock.sample(uptime: uptime, elapsed: elapsed, rate: rate)
            #expect(!bad, "Accepted \(uptime), \(elapsed), \(rate)")
            let next = clock.sample(uptime: 13.25, elapsed: 23.25, rate: 1)
            #expect(!next, "Retained credit across \(uptime), \(elapsed), \(rate)")
        }
    }

    @Test func briefStallBetweenPlayingPollsPermanentlyRetiresTheEpoch() {
        let epoch = MusicPlaybackEpoch()
        let original = epoch.current
        var pollsOnly = MusicRefillClock()
        expectNotReady(&pollsOnly)
        #expect(epoch.current == original)

        // A wait and recovery both happen before the next .playing poll. Position and
        // rate alone would credit the full three seconds to the original writer.
        epoch.interrupt()
        let recovered = epoch.current
        let appearsContinuous = pollsOnly.sample(uptime: 13, elapsed: 23, rate: 1)
        #expect(appearsContinuous)
        #expect(recovered != original)
        #expect(epoch.current == recovered)

        epoch.interrupt()
        #expect(epoch.current != recovered)
        #expect(epoch.current != original)
    }

    private func roundTrip(_ info: CachedMusicInfo) throws -> CachedMusicInfo {
        let data = try JSONEncoder().encode(info)
        return try JSONDecoder().decode(CachedMusicInfo.self, from: data)
    }

    @Test func legacyAndVersionedMusicInfoRoundTrip() throws {
        let json = Data(#"{"title":"Track","artist":"Archive","duration":60}"#.utf8)
        let legacy = try JSONDecoder().decode(CachedMusicInfo.self, from: json)
        var info = CachedMusicInfo(title: "Track", artist: "Archive", duration: 60, thumbnail: nil)
        #expect(legacy == info)
        #expect(legacy.sourceVersion == nil)
        #expect(legacy.isValid)
        let restored = try roundTrip(legacy)
        #expect(restored == legacy)

        let version = String(repeating: "0123456789abcdef", count: 4)
        info.sourceVersion = version
        let versioned = try roundTrip(info)
        #expect(versioned.sourceVersion == version)
        #expect(versioned.isValid)
    }

    @Test func malformedSourceVersionsInvalidateMusicInfo() throws {
        var info = CachedMusicInfo(title: "Track", artist: nil, duration: 60, thumbnail: nil)
        let short = String(repeating: "a", count: 63)
        // Exercise both 64 characters with extra UTF-8 bytes and 64 bytes of non-ASCII text.
        for version in ["", short, short + "00", short + "A", short + "g", short + " ",
                        short + "\n", short + "０", String(repeating: "é", count: 32)] {
            info.sourceVersion = version
            let restored = try roundTrip(info)
            #expect(restored.sourceVersion == version)
            #expect(!restored.isValid, "Accepted malformed version: \(version)")
        }
    }
}
