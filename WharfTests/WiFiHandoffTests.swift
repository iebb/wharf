#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import CryptoKit
import Foundation
import Testing
@testable import Wharf

/// One queue and one player. Observe capture lifetime; never drive the worker or its store.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["WHARF_REPLAY_WIFI_HANDOFF"] == "1" &&
                   ProcessInfo.processInfo.environment["WHARF_REPLAY_PHASE"] == "handoff"), .timeLimit(.minutes(1)))
@MainActor
struct WiFiHandoffTests {
    private enum Failure: String, Error {
        case environment, storage, credentials, listing, player, clock, counters, entry, digest, operation
    }

    private struct Mark: Encodable {
        let item: Int
        let name: String
        let ms: Int
    }

    @MainActor private final class Trace {
        private let start = ProcessInfo.processInfo.systemUptime
        var marks: [Mark] = []
        var claimWall = 0.0
        var skipPosition = 0.0
        var switched = false

        func record(_ item: Int, _ name: String) {
            guard ["start", "playing", "next", "ended", "reserved", "reserveBusy", "reserveMissed", "reserveFailed",
                   "attached", "attachFailed", "interrupted", "claimed", "claimFailed", "cancelled", "stopped", "bridgeEnd", "released",
                   "wireFailed", "stored", "noProof", "noVersion", "rejected", "duplicate", "inspectFailed",
                   "digestFailed", "commitFailed", "storeFailed"].contains(name), marks.count < 64 else { return }
            marks.append(Mark(item: item, name: name, ms: Int((ProcessInfo.processInfo.systemUptime - start) * 1000)))
        }
    }

    private struct Counters: Encodable {
        let requests: Int64
        let ranged: Int64
        let bytes: Int64
    }

    private struct Report: Encodable {
        let marks: [Mark]
        let claimWall: Double
        let firstMS: Int
        let secondMS: Int
        let first: Counters
        let second: Counters
    }

    @Test func handoff() async throws {
        let trace = Trace()
        do { try await play(trace) }
        catch {
            for mark in trace.marks { print("WHARF_HANDOFF \(mark.item) \(mark.name) \(mark.ms)") }
            let failure = (error as? Failure) ?? .operation
            print("WHARF_HANDOFF_FAILURE \(failure.rawValue)")
            throw failure
        }
    }

    private func play(_ trace: Trace) async throws {
        let env = ProcessInfo.processInfo.environment
        guard let device = env["SIMULATOR_UDID"], UUID(uuidString: device) != nil,
              device.uppercased() == env["WHARF_REPLAY_DEVICE"]?.uppercased(),
              let run = env["WHARF_REPLAY_RUN"], let id = UUID(uuidString: run),
              let port = UInt16(env["WHARF_REPLAY_PORT"] ?? ""), port > 1024,
              let large = Int64(env["WHARF_REPLAY_EAST_SIZE"] ?? ""), (65537...1048576).contains(large),
              let small = Int64(env["WHARF_REPLAY_WEST_SIZE"] ?? ""), (1..<32768).contains(small),
              let digest = env["WHARF_REPLAY_WEST"], digest.count == 64, digest.allSatisfy(\.isHexDigit),
              PlayedMusicPolicy.available, !LyricsPreferences.shared.lookUpOnline else { throw Failure.environment }
        let model = AppModel()
        let store = model.offlinePlayback
        guard model.connections.isEmpty, store.entries.isEmpty, store.usedBytes == 0, !store.loadFailed,
              store.limitBytes == OfflinePlaybackStore.defaultLimit else { throw Failure.storage }
        let connection = Connection(id: id, name: "Synthetic", service: .webdav,
                                    address: "https://127.0.0.1:\(port)/", port: nil, user: "fixture",
                                    share: "", startFolder: "", guest: false, usesPrivateKey: false,
                                    hostKey: "", fingerprint: "")
        guard let path = env["WHARF_REPLAY_AUTH_FILE"], URL(fileURLWithPath: path).lastPathComponent == "auth",
              URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent.hasPrefix("wharf-replay-"),
              let password = try? String(contentsOfFile: path, encoding: .utf8),
              password.count == 32, password.allSatisfy(\.isHexDigit) else { throw Failure.credentials }
        try model.upsert(connection, password: password, keyPEM: nil, passphrase: nil)
        let location = LocationRef.connection(id)
        var queue: [FileRef] = []
        for folder in ["East", "West"] {
            let items = try await model.list(location: location, path: folder)
            guard items.count == 1, let item = items.first, item.name == "Track.m4a" else { throw Failure.listing }
            let file = FileRef(item, location: location, directory: folder)
            guard file.size == (folder == "East" ? large : small) else { throw Failure.listing }
            queue.append(file)
        }

        let playback = PlaybackController(model: model)
        let player = playback.player
        player.isMuted = true
        playback.musicTestLoopbackPort = port
        defer {
            print("WHARF_HANDOFF_STORE \(store.entries.count) \(store.hasAdmittedWriter ? 1 : 0) \(store.pendingRemoval ? 1 : 0)")
            playback.close()
        }
        // Each capture retains its own observer, including late events after the switch.
        playback.musicTestEvent = { [weak playback] event in
            trace.record(1, event)
            guard event == "claimed", trace.claimWall == 0 else { return }
            trace.claimWall = Date().timeIntervalSince1970
            // First actor turn after claim: allow receive to start, never await its cleanup.
            Task { @MainActor [weak playback] in
                guard let playback, playback.index == 0, playback.player.timeControlStatus == .playing else { return }
                playback.musicTestEvent = { trace.record(2, $0) }
                trace.skipPosition = playback.player.currentTime().seconds
                trace.record(1, "next")
                playback.next()
                trace.switched = playback.index == 1
            }
        }
        trace.record(1, "start")
        guard playback.start(queue, at: 0) else { throw Failure.player }
        let original = playback.itemID
        let deadline = ContinuousClock.now + .seconds(25)
        var starts = [Double?](repeating: nil, count: 2)
        var first: Counters?
        while ContinuousClock.now < deadline {
            if case .failed = playback.phase { throw Failure.player }
            let index = trace.switched ? 1 : 0
            guard playback.index == index, playback.current == queue[index], !playback.isOfflinePlayback,
                  (playback.itemID != original) == trace.switched else { throw Failure.player }
            let time = player.currentTime().seconds
            if playback.phase == .ready, player.currentItem?.status == .readyToPlay, playback.isPlaying,
               !playback.isBuffering, player.timeControlStatus == .playing, player.rate == 1, time.isFinite, time >= 0 {
                guard let stream = playback.session, stream.size == queue[index].size,
                      (player.currentItem?.asset as? AVURLAsset)?.url == stream.url,
                      playback.duration?.rounded() == (index == 0 ? 12 : 4) else { throw Failure.player }
                if starts[index] == nil {
                    starts[index] = time
                    trace.record(index + 1, "playing")
                }
                // Sample the first live bridge well before claim, not in the handoff.
                if index == 0, first == nil, time >= 1 { first = try await counters(stream) }
            }
            if trace.switched, playback.lyricsAtEnd, model.musicCapture == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let end = player.currentTime().seconds
        guard let first, let start = starts[0], let next = starts[1], (3..<12).contains(trace.skipPosition),
              trace.skipPosition - start >= 2.9, playback.lyricsAtEnd, player.timeControlStatus == .paused,
              player.rate == 0, abs(end - 4) < 0.1, end - next >= 3.5, playback.current == queue[1],
              let stream = playback.session, (player.currentItem?.asset as? AVURLAsset)?.url == stream.url else { throw Failure.clock }
        trace.record(2, "ended")
        let second = try await counters(stream)
        guard !store.loadFailed, store.entries.count == 1, store.usedBytes == small, !store.hasAdmittedWriter,
              !store.pendingRemoval, model.musicCapture == nil, model.connections == [connection],
              let entry = model.cachedMusicEntries.first, let owner = model.musicOwner(id, refresh: true),
              entry.scope == PlayedMusicPolicy.scope(owner: owner, file: queue[1]), entry.byteCount == small,
              entry.revision == digest, entry.musicInfo?.duration?.rounded() == 4,
              !LyricsPreferences.shared.lookUpOnline else { throw Failure.entry }
        // Check before acquire() can reconcile and sweep a leaked stage.
        let root = URL.cachesDirectory.appending(path: "Wharf/OfflinePlayback")
        guard try FileManager.default.contentsOfDirectory(atPath: root.appending(path: ".staging").path).isEmpty,
              try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "entries").path) == [entry.id.uuidString]
        else { throw Failure.storage }
        let lease = try store.acquire(entry.id)
        defer { lease.release() }
        let bytes = try Data(contentsOf: lease.validatedURL())
        let actual = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard bytes.count == Int(small), actual == digest else { throw Failure.digest }
        let report = Report(marks: trace.marks, claimWall: trace.claimWall, firstMS: Int((trace.skipPosition - start) * 1000),
                            secondMS: Int((end - next) * 1000), first: first, second: second)
        let url = URL.cachesDirectory.appending(path: "Replay-\(run)-handoff.json")
        try JSONEncoder().encode(report).write(to: url, options: .withoutOverwriting)
    }

    private func counters(_ stream: StreamSession) async throws -> Counters {
        guard let stats = await stream.stats(), stats.code?.isEmpty != false, let requests = stats.requests,
              let ranged = stats.ranged, let bytes = stats.bytes, requests >= ranged, ranged > 0, bytes > 0 else { throw Failure.counters }
        return Counters(requests: requests, ranged: ranged, bytes: bytes)
    }
}
#endif
