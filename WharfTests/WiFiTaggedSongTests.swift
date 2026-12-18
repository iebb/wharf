#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import CryptoKit
import Foundation
import os
import Testing
@testable import Wharf

/// Separate opt-in after the ordinary pair. Never seek, open another live
/// asset, drive the capture, or substitute a passive copy for a refill.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["WHARF_REPLAY_WIFI_TAGGED"] == "1"), .timeLimit(.minutes(3)))
@MainActor
struct WiFiTaggedSongTests {
    private let title = "Solar Arch"
    private let artist = "Glass Bay"
    private let seconds = 104.0

    private enum Failure: String, Error {
        case environment, storage, credentials, listing, stream, clock, refill, identity, local, operation
    }

    private struct Diagnostics: Encodable {
        let songs: [String: WiFiReplayEvidence.Summary]
        let assertions: [String: String] = [:]
    }

    private struct Report: Encodable {
        let phase: String
        let pid = ProcessInfo.processInfo.processIdentifier
        let start = Date().timeIntervalSince1970
        var playing = 0.0
        var until = 0.0
        var progress = 0.0
        var end = 0.0
        var gapMS = 0
        var requests: Int64 = 0
        var ranged: Int64 = 0
        var bytes: Int64 = 0
        var id: UUID?
        var source = "offline"
    }

    @Test func play() async throws {
        do { try await run() }
        catch {
            let failure = (error as? Failure) ?? Failure.operation
            print("WHARF_TAGGED_FAILURE \(failure.rawValue)")
            throw failure
        }
    }

    private func run() async throws {
        print("WHARF_REPLAY_STEP environment")
        let env = ProcessInfo.processInfo.environment
        guard let phase = env["WHARF_REPLAY_PHASE"], ["capture", "offline"].contains(phase),
              let device = env["SIMULATOR_UDID"], UUID(uuidString: device) != nil,
              device.uppercased() == env["WHARF_REPLAY_DEVICE"]?.uppercased(),
              let run = env["WHARF_REPLAY_RUN"], let id = UUID(uuidString: run),
              let port = UInt16(env["WHARF_REPLAY_PORT"] ?? ""), port > 1024,
              let digest = env["WHARF_REPLAY_EAST"], digest.count == 64, digest.allSatisfy(\.isHexDigit),
              let size = Int64(env["WHARF_REPLAY_EAST_SIZE"] ?? ""), (1048577...2097152).contains(size),
              PlayedMusicPolicy.available, !LyricsPreferences.shared.lookUpOnline else { throw Failure.environment }
        let model = AppModel()
        let store = model.offlinePlayback
        guard !store.loadFailed, store.limitBytes == OfflinePlaybackStore.defaultLimit else { throw Failure.storage }
        let playback = PlaybackController(model: model)
        playback.player.isMuted = true
        defer { playback.close() }
        let connection = Connection(id: id, name: "Synthetic", service: .webdav,
                                    address: "https://127.0.0.1:\(port)/", port: nil, user: "fixture",
                                    share: "", startFolder: "", guest: false, usesPrivateKey: false,
                                    hostKey: "", fingerprint: "")
        var report = Report(phase: phase)
        let live = phase == "capture"
        if live {
            guard model.connections.isEmpty, store.entries.isEmpty else { throw Failure.storage }
            print("WHARF_REPLAY_STEP credentials")
            guard let path = env["WHARF_REPLAY_AUTH_FILE"], path.hasPrefix("/"),
                  URL(fileURLWithPath: path).lastPathComponent == "auth",
                  URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent.hasPrefix("wharf-replay-"),
                  let password = try? String(contentsOfFile: path, encoding: .utf8),
                  password.count == 32, password.allSatisfy(\.isHexDigit) else { throw Failure.credentials }
            try model.upsert(connection, password: password, keyPEM: nil, passphrase: nil)
            playback.musicTestLoopbackPort = port
            let evidence = WiFiReplayEvidence(start: report.start)
            defer {
                let url = URL.cachesDirectory.appending(path: "Replay-\(run)-eligibility.json")
                let data = Diagnostics(songs: ["onEast": evidence.summary])
                try? JSONEncoder().encode(data).write(to: url, options: .atomic)
            }
            print("WHARF_WIFI_START onEast \(Int64(report.start * 1000))")
            let events = OSAllocatedUnfairLock(initialState: [String]())
            playback.musicTestEvent = { event in
                if ["interrupted", "claimed", "stored", "noProof", "rejected", "wireFailed", "claimFailed",
                    "inspectFailed", "digestFailed", "commitFailed", "storeFailed"].contains(event) {
                    print("WHARF_WIFI_NOTE onEast \(event) \(Int64(Date().timeIntervalSince1970 * 1000))")
                    events.withLock { $0.append(event) }
                }
            }
            print("WHARF_REPLAY_STEP listing")
            let location = LocationRef.connection(id)
            let items = try await model.list(location: location, path: "East")
            guard items.count == 1, let item = items.first, item.name == "Track.m4a" else { throw Failure.listing }
            let file = FileRef(item, location: location, directory: "East")
            print("WHARF_REPLAY_STEP streaming")
            guard file.size == size else { throw Failure.listing }
            let opened = WiFiReplayEvidence.$active.withValue(evidence) { playback.start([file], at: 0) }
            guard opened else { throw Failure.stream }
            try await observe(playback, live: true, report: &report)
            guard let stream = playback.session, stream.size == size, playback.current == file, !playback.isOfflinePlayback,
                  (playback.player.currentItem?.asset as? AVURLAsset)?.url == stream.url,
                  let stats = await stream.stats(), let requests = stats.requests, let ranged = stats.ranged,
                  let bytes = stats.bytes, requests >= ranged, ranged > 0, bytes > 0, stats.code?.isEmpty != false else { throw Failure.stream }
            report.requests = requests
            report.ranged = ranged
            report.bytes = bytes
            print("WHARF_REPLAY_COUNTS \(requests) \(ranged) \(bytes)")
            print("WHARF_REPLAY_STEP commit")
            // The original writer alone may finish a clean passive save after
            // playback ends. This never extends a cancelled download permit.
            let end = ContinuousClock.now + .seconds(5)
            while model.musicCapture != nil, ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(50))
            }
            switch events.withLock({ $0 }) {
            case ["interrupted", "claimed", "stored"]: report.source = "refill"
            case ["stored"]: report.source = "passive"
            default: throw Failure.refill
            }
            guard !store.hasAdmittedWriter, !store.pendingRemoval, model.musicCapture == nil,
                  let owner = model.musicOwner(id),
                  model.cachedMusicEntries.first?.scope == PlayedMusicPolicy.scope(owner: owner, file: file) else { throw Failure.refill }
        } else {
            guard env["WHARF_REPLAY_AUTH_FILE"] == nil, model.connections == [connection] else { throw Failure.storage }
        }

        print("WHARF_REPLAY_STEP identity")
        let entries = model.cachedMusicEntries
        let tagHash = Self.sha256(Data("\"\(digest)\"".utf8))
        guard store.entries.count == 1, entries.count == 1, let entry = entries.first,
              entry.name == "Track.m4a", entry.byteCount == size, entry.revision == digest,
              entry.musicInfo?.sourceVersion == PlayedMusicPolicy.fingerprint([entry.scope, String(size), tagHash]),
              entry.musicInfo?.title == title, entry.musicInfo?.artist == artist,
              let row = CachedMusicTrack.rows(from: entries).first, row.id == entry.id,
              row.title == title, row.artist == artist, row.seconds == seconds else { throw Failure.identity }
        report.id = row.id
        if !live {
            print("WHARF_REPLAY_STEP opening")
            let viewer = ViewerCenter(model: model, playback: playback)
            try await viewer.openCachedMusic(row.id)
            try await observe(playback, live: false, report: &report)
            print("WHARF_REPLAY_STEP verifying")
            guard playback.isActive, playback.isOfflinePlayback, playback.offlineEntryID == row.id,
                  playback.session == nil, playback.current == nil, playback.lyrics.state == .idle,
                  let asset = playback.player.currentItem?.asset as? AVURLAsset, asset.url.isFileURL,
                  asset.url.deletingLastPathComponent().lastPathComponent == row.id.uuidString else { throw Failure.local }
            let bytes = try Data(contentsOf: asset.url, options: .mappedIfSafe)
            guard bytes.count == Int(size), Self.sha256(bytes) == digest else { throw Failure.local }
            report.bytes = size
        }
        guard playback.title == title, playback.artist == artist, playback.duration?.rounded() == seconds,
              !LyricsPreferences.shared.lookUpOnline else { throw Failure.identity }
        let url = URL.cachesDirectory.appending(path: "Replay-\(run)-\(phase).json")
        try JSONEncoder().encode(report).write(to: url, options: .withoutOverwriting)
    }

    private static func sha256(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func observe(_ playback: PlaybackController, live: Bool, report: inout Report) async throws {
        let id = playback.itemID
        let player = playback.player
        let deadline = ContinuousClock.now + .seconds(live ? 145 : 15)
        var first: Double?
        var finishing = false
        var last: (uptime: Double, media: Double)?
        var previous = Date().timeIntervalSince1970
        while ContinuousClock.now < deadline {
            if case .failed = playback.phase { throw Failure.stream }
            guard playback.itemID == id else { throw Failure.stream }
            let now = Date().timeIntervalSince1970
            let time = player.currentTime().seconds
            let ready = playback.phase == .ready && player.currentItem?.status == .readyToPlay
            let playing = ready && playback.isPlaying && !playback.isBuffering && player.timeControlStatus == .playing && player.rate > 0
            if first == nil, playing, time.isFinite, (0...seconds + 1).contains(time) {
                first = time
                report.playing = max(previous, now - min(time, 0.02))
            }
            if let first {
                // One continuous trial from the first playing sample. The final
                // pause may precede delivery of the natural EOF notification.
                let ending = live && ready && player.timeControlStatus == .paused && player.rate == 0 && abs(time - seconds) < 0.1
                guard time.isFinite, (0...seconds + 1).contains(time), !playback.isBuffering,
                      ending || (playing && !finishing) else { throw Failure.clock }
                finishing = ending
                let uptime = ProcessInfo.processInfo.systemUptime
                if let last {
                    let gap = uptime - last.uptime
                    guard (0...1).contains(gap), time >= last.media else { throw Failure.clock }
                    report.gapMS = max(report.gapMS, Int(gap * 1000))
                }
                if time > (last?.media ?? -1) { last = (uptime, time) }
                report.progress = time - first
                report.end = time
                if playing, report.progress >= 3, now - report.playing >= 3 { report.until = now }
                if !live, playing, report.progress >= 0.75 { return }
                if ending, playback.lyricsAtEnd {
                    print("WHARF_REPLAY_CLOCK \(Int(time * 1000)) \(report.gapMS)")
                    guard first < 1, report.until > 0 else { throw Failure.clock }
                    return
                }
            }
            previous = now
            try await Task.sleep(for: .milliseconds(report.until == 0 ? 10 : 50))
        }
        throw Failure.clock
    }
}
#endif
