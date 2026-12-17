#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import CryptoKit
import Foundation
import Testing
@testable import Wharf

/// One phase per test-host process, on the disposable simulator in replay.sh.
/// No cache writer, manual fixture route, player seek or extra content read online.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["WHARF_REPLAY_PHASE"] != nil),
       .timeLimit(ProcessInfo.processInfo.environment["WHARF_REPLAY_TAGGED"] == "1" ? .minutes(2) : .minutes(1)))
@MainActor
struct WebDAVReplayTests {
    private enum Failure: Error {
        case environment, policy, initialState, credentials, listing, stream, player, progress, commit, identity, replay
    }

    private struct Live: Codable {
        let end: Double
        let gapMS: Int
    }

    private struct Observation: Codable {
        let id: UUID?
        let progress: Double
        let requests: Int64?
        let ranged: Int64?
        let bytes: Int64?
        var live: Live?
    }

    private struct Report: Codable {
        let phase: String
        let pid: Int32
        var songs: [String: Observation] = [:]
    }

    @Test func play() async throws {
        print("WHARF_REPLAY_STEP environment")
        let env = ProcessInfo.processInfo.environment
        let tagged = env["WHARF_REPLAY_TAGGED"] == "1"
        let shortControl = env["WHARF_REPLAY_SHORT_CONTROL"] == "1"
        guard !(tagged && shortControl) else { throw Failure.environment }
        let filename = tagged ? "Track.flac" : "Track.m4a"
        guard let phase = env["WHARF_REPLAY_PHASE"], ["capture", "offline"].contains(phase) || (tagged && phase == "baseline"),
              let device = env["SIMULATOR_UDID"], device.uppercased() == env["WHARF_REPLAY_DEVICE"]?.uppercased(),
              let run = env["WHARF_REPLAY_RUN"], let id = UUID(uuidString: run),
              let port = UInt16(env["WHARF_REPLAY_PORT"] ?? ""), port > 1024 else { throw Failure.environment }
        guard PlayedMusicPolicy.available, !LyricsPreferences.shared.lookUpOnline else { throw Failure.policy }
        print("WHARF_REPLAY_STEP storage")
        let model = AppModel()
        guard !model.offlinePlayback.loadFailed,
              model.offlinePlayback.limitBytes == OfflinePlaybackStore.defaultLimit else { throw Failure.initialState }
        let playback = PlaybackController(model: model)
        playback.player.isMuted = true
        defer { playback.close() }
        let connection = Connection(id: id, name: "Synthetic", service: .webdav,
                                    address: "https://127.0.0.1:\(port)/", port: nil, user: "fixture",
                                    share: "", startFolder: "", guest: false, usesPrivateKey: false,
                                    hostKey: "", fingerprint: "")
        var report = Report(phase: phase, pid: ProcessInfo.processInfo.processIdentifier)
        let location = LocationRef.connection(id)
        let baseline = phase == "baseline"
        if phase != "offline" {
            guard model.connections.isEmpty, model.offlinePlayback.entries.isEmpty else { throw Failure.initialState }
            if baseline {
                // The same Off control as Settings, on its own cold install.
                model.offlinePlayback.setLimit(0)
                guard model.offlinePlayback.limitBytes == 0 else { throw Failure.policy }
            }
            // The only password is a single-use synthetic fixture value. Never put it in a test assertion.
            print("WHARF_REPLAY_STEP credentials")
            guard let path = env["WHARF_REPLAY_AUTH_FILE"],
                  let password = try? String(contentsOfFile: path, encoding: .utf8),
                  password.count == 32, password.allSatisfy(\.isHexDigit) else { throw Failure.credentials }
            try model.upsert(connection, password: password, keyPEM: nil, passphrase: nil)
        } else {
            guard model.connections == [connection], model.cachedMusicEntries.count == 2 else { throw Failure.initialState }
            let rows = CachedMusicTrack.rows(from: model.cachedMusicEntries)
            guard Set(rows.map(\.spokenIdentity)).count == 2 else { throw Failure.identity }
        }

        // A rejected passive copy is not a playback error. Finish both tagged
        // observations, but never write a successful report for a partial pair.
        var taggedRejection: Failure?
        for folder in ["East", "West"] {
            if tagged { print(folder == "East" ? "WHARF_REPLAY_STEP east" : "WHARF_REPLAY_STEP west") }
            guard let digest = env["WHARF_REPLAY_" + folder.uppercased()], digest.count == 64 else { throw Failure.environment }
            if phase != "offline" {
                print("WHARF_REPLAY_STEP listing")
                let items = try await model.list(location: location, path: folder)
                guard items.count == 1, let item = items.first, item.name == filename else { throw Failure.listing }
                let file = FileRef(item, location: location, directory: folder)
                if tagged, (file.size ?? 0) <= 1 << 20 { throw Failure.listing }
                print("WHARF_REPLAY_STEP streaming")
                guard playback.start([file], at: 0) else { throw Failure.stream }
                let (advance, live) = try await progress(playback, throughEnd: tagged)
                guard let stream = playback.session, playback.current == file, !playback.isOfflinePlayback,
                      (playback.player.currentItem?.asset as? AVURLAsset)?.url == stream.url else { throw Failure.stream }
                if !baseline {
                    print("WHARF_REPLAY_STEP commit")
                    let deadline = ContinuousClock.now + .seconds(10)
                    while !model.cachedMusicEntries.contains(where: { $0.revision == digest }),
                          model.musicCapture != nil, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(50))
                    }
                }
                let stats = await stream.stats()
                if let requests = stats?.requests, let ranged = stats?.ranged, let bytes = stats?.bytes {
                    print("WHARF_REPLAY_COUNTS \(requests) \(ranged) \(bytes)")
                }
                var entryID: UUID?
                if baseline {
                    guard model.musicCapture == nil, model.offlinePlayback.limitBytes == 0,
                          model.offlinePlayback.entries.isEmpty else { throw Failure.policy }
                } else if let entry = model.cachedMusicEntries.first(where: { $0.revision == digest }) {
                    print("WHARF_REPLAY_STEP ownership")
                    guard let owner = model.musicOwner(id), entry.scope == PlayedMusicPolicy.scope(owner: owner, file: file),
                          entry.name == file.name, entry.byteCount == file.size else { throw Failure.commit }
                    entryID = entry.id
                } else {
                    if model.musicCapture != nil { print("WHARF_REPLAY_STEP pending") }
                    else if model.cachedMusicEntries.isEmpty { print("WHARF_REPLAY_STEP absent") }
                    else { print("WHARF_REPLAY_STEP missingdigest") }
                    guard tagged else { throw Failure.commit }
                    taggedRejection = .commit
                }
                print("WHARF_REPLAY_STEP counters")
                if let stats, let requests = stats.requests, let ranged = stats.ranged,
                   let size = file.size, let bytes = stats.bytes, bytes >= size, requests >= ranged, ranged > 0,
                   !tagged || (stream.size == size && stats.code?.isEmpty != false) {
                    report.songs[folder] = Observation(id: entryID, progress: advance, requests: requests, ranged: ranged, bytes: bytes, live: live)
                } else {
                    guard tagged else { throw Failure.stream }
                    print("WHARF_REPLAY_STEP badcounters")
                    taggedRejection = .stream
                }
            } else {
                // Pick by persisted tags (same filename AND duration) or, for
                // the small untagged case, by duration. Never use list order.
                print("WHARF_REPLAY_STEP identity")
                let seconds: Double
                if tagged { seconds = 24 }
                else if shortControl { seconds = folder == "East" ? 2 : 3 }
                else { seconds = folder == "East" ? 12 : 17 }
                let title = folder == "East" ? "First Light" : "Last Ferry"
                let artist = folder == "East" ? "Reed Trio" : "Cove Duo"
                let rows = CachedMusicTrack.rows(from: model.cachedMusicEntries)
                guard let row = rows.first(where: { $0.seconds == seconds && (!tagged || ($0.title == title && $0.artist == artist)) }),
                      let entry = model.cachedMusicEntries.first(where: { $0.id == row.id }),
                      entry.name == filename, entry.revision == digest else { throw Failure.identity }
                if tagged, entry.musicInfo?.title != title || entry.musicInfo?.artist != artist { throw Failure.identity }
                print("WHARF_REPLAY_STEP opening")
                let viewer = ViewerCenter(model: model, playback: playback)
                try await viewer.openCachedMusic(row.id)
                let (advance, _) = try await progress(playback)
                print("WHARF_REPLAY_STEP verifying")
                if tagged, playback.artist != artist || playback.duration?.rounded() != seconds { throw Failure.identity }
                guard playback.isActive, playback.offlineEntryID == row.id, playback.title == row.title,
                      playback.session == nil, playback.current == nil, playback.lyrics.state == .idle,
                      let asset = playback.player.currentItem?.asset as? AVURLAsset, asset.url.isFileURL,
                      asset.url.deletingLastPathComponent().lastPathComponent == entry.id.uuidString else { throw Failure.replay }
                // Independently verify the exact file in AVPlayer, not just the cache index.
                let bytes = try Data(contentsOf: asset.url)
                let actual = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                guard bytes.count == Int(entry.byteCount), actual == digest else { throw Failure.replay }
                report.songs[folder] = Observation(id: row.id, progress: advance, requests: nil, ranged: nil, bytes: nil)
            }
            playback.close()
        }
        guard !LyricsPreferences.shared.lookUpOnline else { throw Failure.policy }
        if let taggedRejection {
            if baseline {
                guard model.offlinePlayback.entries.isEmpty else { throw Failure.policy }
                print("WHARF_REPLAY_STEP baselinecounters")
            } else { print("WHARF_REPLAY_STEP pairrejected") }
            throw taggedRejection
        }
        guard model.cachedMusicEntries.count == (baseline ? 0 : 2) else { throw Failure.policy }
        if tagged, !baseline {
            let ids = Set(report.songs.values.compactMap(\.id))
            guard ids.count == 2, ids == Set(model.cachedMusicEntries.map(\.id)) else { throw Failure.identity }
        }
        let url = URL.cachesDirectory.appending(path: "Replay-\(run)-\(phase).json")
        try JSONEncoder().encode(report).write(to: url, options: .withoutOverwriting)
    }

    private func progress(_ playback: PlaybackController, throughEnd: Bool = false) async throws -> (Double, Live?) {
        var deadline = ContinuousClock.now + .seconds(13)
        var first: Double?
        var advanced = false
        var last: (time: Double, uptime: Double)?
        var maxGap = 0.0
        let id = playback.itemID
        while ContinuousClock.now < deadline {
            if case .failed = playback.phase { throw Failure.player }
            guard id == playback.itemID else { throw Failure.player }
            let player = playback.player
            let time = player.currentTime().seconds
            if playback.phase == .ready, player.timeControlStatus == .playing, player.rate > 0,
               player.currentItem?.status == .readyToPlay, time.isFinite, time >= 0 {
                if let first, time - first >= 0.75, !advanced {
                    if !throughEnd { return (time - first, nil) }
                    advanced = true
                    deadline = ContinuousClock.now + .seconds(32)
                }
                if first == nil { first = time }
            }
            if throughEnd, let first, time.isFinite {
                // Longest wall interval between advancing AV samples includes
                // scheduler noise. No seeks, synthetic clock or early close.
                let now = ProcessInfo.processInfo.systemUptime
                if let last { maxGap = max(maxGap, now - last.uptime) }
                if time > (last?.time ?? -1) { last = (time, now) }
                // Single-item, seek-free playback: the controller sets this
                // flag in didPlayToEndTimeNotification, not on a mere pause.
                if advanced, playback.lyricsAtEnd, player.timeControlStatus == .paused, player.rate == 0 {
                    guard playback.phase == .ready, player.currentItem?.status == .readyToPlay,
                          first < 1, abs(time - 24) < 0.05, playback.duration?.rounded() == 24 else { throw Failure.progress }
                    let live = Live(end: time, gapMS: Int((maxGap * 1000).rounded()))
                    print("WHARF_REPLAY_CLOCK \(Int(time * 1000)) \(live.gapMS)")
                    return (time - first, live)
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure.progress
    }
}
#endif
