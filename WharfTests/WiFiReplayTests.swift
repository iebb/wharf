#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import CryptoKit
import Foundation
import os
import Testing
@testable import Wharf

/// Only wifi-replay.py sets up this disposable, authenticated origin. No seeks,
/// capture controls, extra reads of the live route or synthetic player clocks.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["WHARF_REPLAY_WIFI"] == "1"), .timeLimit(.minutes(4)))
@MainActor
struct WiFiReplayTests {
    private enum Failure: String, Error, Encodable {
        case environment, policy, storage, credentials, listing, stream, player, clock, counters, commit, identity, local, pair, operation
    }

    private enum CaptureEvent: String {
        case reserved, reserveBusy, reserveMissed, reserveFailed, attached, attachFailed
        case interrupted, claimed, claimFailed, cancelled, stopped, bridgeEnd, released
        case wireFailed, stored, noProof, noVersion, rejected, duplicate
        case inspectFailed, digestFailed, commitFailed, storeFailed
    }

    private struct Song: Sendable {
        let folder: String
        let seconds: Double
        let digest: String
        let size: Int64

        @concurrent func verifiedCount(_ url: URL) async throws -> Int64 {
            let bytes = try Data(contentsOf: url)
            let actual = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard bytes.count == Int(size), actual == digest else { throw Failure.local }
            return Int64(bytes.count)
        }
    }

    private struct Observation: Encodable {
        let start = Date().timeIntervalSince1970
        var playing = 0.0
        var until = 0.0
        var progress = 0.0
        var end = 0.0
        var duration = 0.0
        var gapMS = 0
        var requests: Int64 = 0
        var ranged: Int64 = 0
        var bytes: Int64 = 0
        var interrupted = false
        var hashVerified = false
        var id: UUID?
    }

    private struct Diagnostics: Encodable {
        let songs: [String: WiFiReplayEvidence.Summary]
        let assertions: [String: Failure]
    }

    private struct Report: Encodable {
        let phase: String
        let pid = ProcessInfo.processInfo.processIdentifier
        var songs: [String: Observation] = [:]
    }

    @Test func play() async throws {
        do { try await replay() }
        catch {
            let failure = (error as? Failure) ?? .operation
            print("WHARF_WIFI_FAILURE \(failure.rawValue)")
            throw failure
        }
    }

    private func replay() async throws {
        print("WHARF_REPLAY_STEP environment")
        let env = ProcessInfo.processInfo.environment
        guard let phase = env["WHARF_REPLAY_PHASE"], ["capture", "offline"].contains(phase),
              env["WHARF_REPLAY_TAGGED"] == nil, env["WHARF_REPLAY_SHORT_CONTROL"] == nil,
              let device = env["SIMULATOR_UDID"], UUID(uuidString: device) != nil,
              device.uppercased() == env["WHARF_REPLAY_DEVICE"]?.uppercased(),
              let run = env["WHARF_REPLAY_RUN"], let id = UUID(uuidString: run),
              let port = UInt16(env["WHARF_REPLAY_PORT"] ?? ""), port > 1024,
              PlayedMusicPolicy.available, !LyricsPreferences.shared.lookUpOnline else { throw Failure.environment }
        let songs = try ["East", "West"].map { folder in
            let key = "WHARF_REPLAY_" + folder.uppercased()
            guard let digest = env[key], digest.count == 64, digest.allSatisfy(\.isHexDigit),
                  let size = Int64(env[key + "_SIZE"] ?? ""), (65537...1048576).contains(size) else { throw Failure.environment }
            return Song(folder: folder, seconds: folder == "East" ? 12 : 17, digest: digest, size: size)
        }
        print("WHARF_REPLAY_STEP storage")
        let model = AppModel()
        let store = model.offlinePlayback
        guard !store.loadFailed, store.limitBytes == OfflinePlaybackStore.defaultLimit else { throw Failure.storage }
        let playback = PlaybackController(model: model)
        playback.player.isMuted = true
        let connection = Connection(id: id, name: "Synthetic", service: .webdav,
                                    address: "https://127.0.0.1:\(port)/", port: nil, user: "fixture",
                                    share: "", startFolder: "", guest: false, usesPrivateKey: false,
                                    hostKey: "", fingerprint: "")
        let online = phase == "capture"
        if online {
            guard model.connections.isEmpty, store.entries.isEmpty else { throw Failure.storage }
            print("WHARF_REPLAY_STEP credentials")
            guard let path = env["WHARF_REPLAY_AUTH_FILE"], URL(fileURLWithPath: path).lastPathComponent == "auth",
                  URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent.hasPrefix("wharf-replay-"),
                  let password = try? String(contentsOfFile: path, encoding: .utf8),
                  password.count == 32, password.allSatisfy(\.isHexDigit) else { throw Failure.credentials }
            try model.upsert(connection, password: password, keyPEM: nil, passphrase: nil)
            playback.musicTestLoopbackPort = port
        } else {
            guard env["WHARF_REPLAY_AUTH_FILE"] == nil, model.connections == [connection] else { throw Failure.storage }
        }

        // Separate, best-effort diagnostics: never satisfy the success report
        // or weaken the pair requirement. Flush closed plays even on failure,
        // then include late callbacks from earlier captures on the final pass.
        var traces: [String: WiFiReplayEvidence] = [:]
        var assertions: [String: Failure] = [:]
        @MainActor func checkpoint() {
            guard !traces.isEmpty else { return }
            let diagnostics = Diagnostics(songs: traces.mapValues { $0.summary }, assertions: assertions)
            let url = URL.cachesDirectory.appending(path: "Replay-\(run)-eligibility.json")
            try? JSONEncoder().encode(diagnostics).write(to: url, options: .atomic)
        }
        defer { checkpoint() }
        var report = Report(phase: phase)
        var failed = false
        for leg in (online ? ["off", "on", "repeat"] : ["offline"]) {
            if leg == "repeat", report.songs["onEast"] == nil || report.songs["onWest"] == nil { break }
            if leg == "off" { store.setLimit(0) }
            if leg == "on" {
                guard store.entries.isEmpty else { throw Failure.policy }
                store.setLimit(OfflinePlaybackStore.defaultLimit)
            }
            for song in songs where leg != "repeat" || song.folder == "East" {
                let label = leg + song.folder
                var sample = Observation()
                if online { traces[label] = WiFiReplayEvidence(start: sample.start) }
                print("WHARF_WIFI_START \(label) \(Int64(sample.start * 1000))")
                defer {
                    playback.close()
                    // Observations survive a later assertion; only the complete pair earns a report.
                    let closed = Int64(Date().timeIntervalSince1970 * 1000)
                    print("WHARF_WIFI_OBS", label, Int(sample.progress * 1000), sample.gapMS,
                          sample.requests, sample.ranged, sample.bytes, model.cachedMusicEntries.count,
                          Int(sample.duration * 1000), Int(sample.end * 1000),
                          Int64(sample.playing * 1000), Int64(sample.until * 1000), closed)
                    traces[label]?.mark("closed")
                    checkpoint()
                }
                do {
                    if online {
                        let signal = OSAllocatedUnfairLock(initialState: false)
                        // The capture retains this label even if its bridge releases after close().
                        playback.musicTestEvent = { name in
                            guard let event = CaptureEvent(rawValue: name) else { return }
                            if event == .interrupted { signal.withLock { $0 = true } }
                            print("WHARF_WIFI_NOTE \(label) \(event.rawValue) \(Int64(Date().timeIntervalSince1970 * 1000))")
                        }
                        try await WiFiReplayEvidence.$active.withValue(traces[label]) {
                            try await live(song, off: leg == "off", model: model, id: id, playback: playback, sample: &sample)
                        }
                        sample.interrupted = signal.withLock { $0 }
                    } else {
                        try await local(song, model: model, playback: playback, sample: &sample)
                    }
                    report.songs[label] = sample
                } catch {
                    try Task.checkCancellation()
                    let failure = (error as? Failure) ?? .operation
                    assertions[label] = failure
                    print("WHARF_WIFI_ASSERT \(label) \(failure.rawValue) \(Int64(Date().timeIntervalSince1970 * 1000))")
                    if sample.requests == 0, let stats = await playback.session?.stats() {
                        sample.requests = stats.requests ?? 0
                        sample.ranged = stats.ranged ?? 0
                        sample.bytes = stats.bytes ?? 0
                    }
                    failed = true // Still measure the other recording. Never accept a partial pair.
                }
            }
        }
        let rows = CachedMusicTrack.rows(from: model.cachedMusicEntries)
        // A clean passive recapture on repeat may legitimately replace the ID.
        // Verify the final pair; the origin separately checks for zero extra reads.
        let latest = online ? ["repeatEast", "onWest"] : ["offlineEast", "offlineWest"]
        let ids = Set(latest.compactMap { report.songs[$0]?.id })
        guard !failed, !LyricsPreferences.shared.lookUpOnline, store.entries.count == 2, rows.count == 2,
              ids.count == 2, ids == Set(rows.map(\.id)), Set(rows.map(\.spokenIdentity)).count == 2 else { throw Failure.pair }
        let url = URL.cachesDirectory.appending(path: "Replay-\(run)-\(phase).json")
        try JSONEncoder().encode(report).write(to: url, options: .withoutOverwriting)
    }

    private func live(_ song: Song, off: Bool, model: AppModel, id: UUID, playback: PlaybackController,
                      sample: inout Observation) async throws {
        let store = model.offlinePlayback
        guard store.limitBytes == (off ? 0 : OfflinePlaybackStore.defaultLimit) else { throw Failure.policy }
        let location = LocationRef.connection(id)
        let items = try await model.list(location: location, path: song.folder)
        guard items.count == 1, let item = items.first, item.name == "Track.m4a" else { throw Failure.listing }
        let file = FileRef(item, location: location, directory: song.folder)
        guard file.size == song.size, playback.start([file], at: 0) else { throw Failure.stream }
        try await observe(playback, seconds: song.seconds, live: true, sample: &sample)
        guard let stream = playback.session, stream.size == song.size, playback.current == file, !playback.isOfflinePlayback,
              (playback.player.currentItem?.asset as? AVURLAsset)?.url == stream.url else { throw Failure.stream }
        guard let stats = await stream.stats(), let requests = stats.requests, let ranged = stats.ranged,
              let bytes = stats.bytes else { throw Failure.counters }
        sample.requests = requests
        sample.ranged = ranged
        sample.bytes = bytes
        guard requests >= ranged, ranged > 0, bytes > 0, stats.code?.isEmpty != false else { throw Failure.counters }
        if off {
            guard model.musicCapture == nil, store.limitBytes == 0, store.entries.isEmpty else { throw Failure.policy }
            return
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !model.cachedMusicEntries.contains(where: { $0.revision == song.digest }),
              model.musicCapture != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let owner = model.musicOwner(id), let entry = model.cachedMusicEntries.first(where: { $0.revision == song.digest }),
              entry.scope == PlayedMusicPolicy.scope(owner: owner, file: file), entry.name == file.name,
              entry.byteCount == song.size, entry.musicInfo?.duration?.rounded() == song.seconds else { throw Failure.commit }
        sample.id = entry.id
    }

    private func local(_ song: Song, model: AppModel, playback: PlaybackController, sample: inout Observation) async throws {
        let rows = CachedMusicTrack.rows(from: model.cachedMusicEntries)
        guard let row = rows.first(where: { $0.seconds == song.seconds }),
              let entry = model.cachedMusicEntries.first(where: { $0.id == row.id }),
              entry.name == "Track.m4a", entry.revision == song.digest, entry.byteCount == song.size else { throw Failure.identity }
        let viewer = ViewerCenter(model: model, playback: playback)
        try await viewer.openCachedMusic(row.id)
        try await observe(playback, seconds: song.seconds, live: false, sample: &sample)
        guard playback.isActive, playback.isOfflinePlayback, playback.offlineEntryID == row.id, playback.title == row.title,
              playback.session == nil, playback.current == nil, playback.lyrics.state == .idle,
              let asset = playback.player.currentItem?.asset as? AVURLAsset, asset.url.isFileURL,
              asset.url.deletingLastPathComponent().lastPathComponent == row.id.uuidString else { throw Failure.local }
        // Hash the actual AV file independently of both the index and the app's verification.
        sample.bytes = try await song.verifiedCount(asset.url)
        sample.hashVerified = true
        sample.id = row.id
    }

    private func observe(_ playback: PlaybackController, seconds: Double, live: Bool, sample: inout Observation) async throws {
        let id = playback.itemID
        let player = playback.player
        let deadline = ContinuousClock.now + .seconds(live ? 36 : 14)
        var first: Double?
        var segment: (wall: Double, media: Double)?
        var last: (wall: Double, media: Double)?
        var previous = Date().timeIntervalSince1970
        while ContinuousClock.now < deadline {
            if case .failed = playback.phase { throw Failure.player }
            guard id == playback.itemID else { throw Failure.player }
            let now = Date().timeIntervalSince1970
            let time = player.currentTime().seconds
            let ready = playback.phase == .ready && player.currentItem?.status == .readyToPlay
            let playing = ready && playback.isPlaying && !playback.isBuffering && player.timeControlStatus == .playing && player.rate > 0
            if playing, time.isFinite, (0...seconds + 1).contains(time) {
                if first == nil { first = time }
                // The native clock and the runner's request timestamps share the
                // host wall clock. Bound the unsampled start by one short poll.
                if segment == nil { segment = (max(previous, now - min(time, 0.02)), time) }
                if let segment, time - segment.media >= 3, now - segment.wall >= 3 {
                    sample.playing = segment.wall
                    sample.until = now
                }
            } else { segment = nil }
            if let first, time.isFinite, (0...seconds + 1).contains(time) {
                if let last { sample.gapMS = max(sample.gapMS, Int((now - last.wall) * 1000)) }
                if time > (last?.media ?? -1) { last = (now, time) }
                sample.progress = time - first
                sample.end = time
                if !live, playing, sample.progress >= 0.75, let duration = playback.duration, duration.rounded() == seconds {
                    sample.duration = duration
                    return
                }
                if live, playback.lyricsAtEnd, player.timeControlStatus == .paused, player.rate == 0 {
                    guard ready, first < 1, sample.playing > 0, abs(time - seconds) < 0.1,
                          let duration = playback.duration, duration.rounded() == seconds else { throw Failure.clock }
                    sample.duration = duration
                    return
                }
            }
            previous = now
            try await Task.sleep(for: .milliseconds(sample.playing == 0 ? 10 : 50))
        }
        throw Failure.clock
    }
}
#endif
