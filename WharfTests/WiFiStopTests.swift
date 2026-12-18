#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import Foundation
import Testing
@testable import Wharf

/// Only wifi-stops.py supplies this device and origin. Observe the real writer;
/// never start, cancel, or supply bytes to a capture from the test.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["WHARF_REPLAY_WIFI_STOPS"] == "1" &&
                   ProcessInfo.processInfo.environment["WHARF_REPLAY_PHASE"] == "stops"), .timeLimit(.minutes(4)))
@MainActor
struct WiFiStopTests {
    private enum Failure: String, Error {
        case environment, storage, credentials, listing, player, clock, counters, interruption, partial, terminal, operation
    }

    private enum Control: String, CaseIterable {
        case rapid, skip, pause, clear, changed, restricted, off // Off must be last.
        var skips: Bool { self == .rapid || self == .skip }
        var rejected: Bool { self == .changed || self == .restricted }
    }

    private struct Track {
        let file: FileRef
        let seconds: Double
        let size: Int64
    }

    private struct Sample: Encodable {
        let playing: Double
        let advance: Double
        let requests: Int64
        let ranged: Int64
        let bytes: Int64
        let partial: Int64
    }

    private struct Result: Encodable {
        let before: Sample
        let action: Double
        let after: Sample
    }

    private struct Report: Encodable {
        let stops: [String: Result]
        let clean: Sample
    }

    // The controller copies this observer into each capture. Keep the outgoing
    // item's late worker callback separate from the next item's observations.
    @MainActor private final class Events {
        var values: [String] = []
        var aborted: Bool {
            values.count == 4 && values.starts(with: ["interrupted", "claimed"]) &&
            Set(values.suffix(2)) == ["wireFailed", "stopped"]
        }
    }

    @Test func stops() async throws {
        do { try await exercise() }
        catch {
            let failure = (error as? Failure) ?? .operation
            print("WHARF_STOP_FAILURE \(failure.rawValue)")
            throw failure
        }
    }

    private func exercise() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let device = env["SIMULATOR_UDID"], UUID(uuidString: device) != nil,
              device.uppercased() == env["WHARF_REPLAY_DEVICE"]?.uppercased(),
              let run = env["WHARF_REPLAY_RUN"], let id = UUID(uuidString: run),
              let port = UInt16(env["WHARF_REPLAY_PORT"] ?? ""), port > 1024,
              PlayedMusicPolicy.available, !LyricsPreferences.shared.lookUpOnline else { throw Failure.environment }
        let model = AppModel()
        let store = model.offlinePlayback
        guard model.connections.isEmpty, store.limitBytes == OfflinePlaybackStore.defaultLimit else { throw Failure.storage }
        try requireEmpty(model)
        let connection = Connection(id: id, name: "Synthetic", service: .webdav,
                                    address: "https://127.0.0.1:\(port)/", port: nil, user: "fixture",
                                    share: "", startFolder: "", guest: false, usesPrivateKey: false,
                                    hostKey: "", fingerprint: "")
        guard let path = env["WHARF_REPLAY_AUTH_FILE"], let password = try? String(contentsOfFile: path, encoding: .utf8),
              password.count == 32, password.allSatisfy(\.isHexDigit) else { throw Failure.credentials }
        try model.upsert(connection, password: password, keyPEM: nil, passphrase: nil)
        let location = LocationRef.connection(id)
        let items = try await model.list(location: location, path: "East")
        guard items.count == Control.allCases.count + 3 else { throw Failure.listing }
        @MainActor func track(_ name: String) throws -> Track {
            let key = "WHARF_REPLAY_" + name.uppercased()
            guard let size = Int64(env[key + "_SIZE"] ?? ""), let seconds = Double(env[key + "_SECONDS"] ?? ""),
                  (name == "clean" ? (1..<32768).contains(size) && seconds == 4 :
                      (65537...1048576).contains(size) && (15...40).contains(seconds)),
                  let item = items.first(where: { $0.name == name + ".m4a" }) else { throw Failure.listing }
            let file = FileRef(item, location: location, directory: "East")
            guard file.size == size else { throw Failure.listing }
            return Track(file: file, seconds: seconds, size: size)
        }

        let playback = PlaybackController(model: model)
        playback.player.isMuted = true
        playback.musicTestLoopbackPort = port
        var report: [String: Result] = [:]
        for control in Control.allCases {
            let name = control.rawValue
            print("WHARF_STOP_STEP \(name)")
            defer { playback.close() }
            let song = try track(name)
            let next = control.skips ? try track(name + "Next") : song
            let events = Events()
            playback.musicTestEvent = { events.values.append($0) }
            guard store.limitBytes == OfflinePlaybackStore.defaultLimit,
                  playback.start(control.skips ? [song.file, next.file] : [song.file], at: 0) else { throw Failure.player }
            let original = playback.itemID
            let before = try await observe(song, playback, model, until: control, events: events)
            guard let owner = model.musicOwner(id, refresh: true), let session = playback.session else { throw Failure.credentials }
            let action = Date().timeIntervalSince1970
            switch control {
            case .rapid, .skip:
                playback.musicTestEvent = nil
                playback.next()
                guard playback.itemID != original, playback.index == 1, playback.current == next.file else { throw Failure.player }
            case .pause:
                playback.pause()
                try await Task.sleep(for: .milliseconds(500))
                guard playback.player.timeControlStatus == .paused, playback.player.rate == 0,
                      events.values.contains("stopped") else { throw Failure.player }
                playback.play()
            case .clear: store.clear()
            case .off: store.setLimit(0)
            case .changed, .restricted: break // Provider rejected the transfer, not a user action.
            }

            // Continue for more than another grace period without closing the player.
            let after = try await observe(next, playback, model, until: nil, events: events)
            guard let live = playback.session, (live.id != session.id) == control.skips,
                  (playback.itemID != original) == control.skips else { throw Failure.player }
            if control == .rapid {
                guard events.values == ["interrupted", "stopped"], action - before.playing < 2 else { throw Failure.interruption }
            } else if !events.aborted { throw Failure.terminal }
            guard model.connections == [connection], model.musicOwner(id, refresh: true) == owner,
                  store.limitBytes == (control == .off ? 0 : OfflinePlaybackStore.defaultLimit),
                  !LyricsPreferences.shared.lookUpOnline else { throw Failure.storage }
            try requireEmpty(model)
            report[name] = Result(before: before, action: action, after: after)
        }
        print("WHARF_STOP_STEP clean")
        store.setLimit(OfflinePlaybackStore.defaultLimit)
        try requireEmpty(model)
        guard let digest = env["WHARF_REPLAY_CLEAN_DIGEST"], digest.count == 64 else { throw Failure.environment }
        let clean = try await passive(track("clean"), playback, model, id: id, digest: digest)
        store.clear()
        try requireEmpty(model)
        let url = URL.cachesDirectory.appending(path: "Replay-\(run)-stops.json")
        try JSONEncoder().encode(Report(stops: report, clean: clean)).write(to: url, options: .withoutOverwriting)
    }

    private func passive(_ song: Track, _ playback: PlaybackController, _ model: AppModel,
                         id: UUID, digest: String) async throws -> Sample {
        let events = Events()
        playback.musicTestEvent = { events.values.append($0) }
        let store = model.offlinePlayback
        guard store.limitBytes == OfflinePlaybackStore.defaultLimit, playback.start([song.file], at: 0) else { throw Failure.player }
        defer { playback.close() }
        let item = playback.itemID
        let player = playback.player
        let deadline = ContinuousClock.now + .seconds(20)
        var first: (wall: Double, media: Double)?
        while ContinuousClock.now < deadline {
            if case .failed = playback.phase { throw Failure.player }
            guard playback.itemID == item, playback.current == song.file, !playback.isOfflinePlayback else { throw Failure.player }
            if first == nil, playback.phase == .ready, player.currentItem?.status == .readyToPlay,
               player.timeControlStatus == .playing, player.rate == 1 {
                first = (Date().timeIntervalSince1970, player.currentTime().seconds)
            }
            if playback.lyricsAtEnd, model.musicCapture == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let end = player.currentTime().seconds
        guard let first, first.media >= 0, end - first.media >= 3.5, abs(end - song.seconds) < 0.1,
              playback.lyricsAtEnd, player.timeControlStatus == .paused, player.rate == 0,
              let stream = playback.session, stream.size == song.size,
              (player.currentItem?.asset as? AVURLAsset)?.url == stream.url else { throw Failure.clock }
        guard let stats = await stream.stats(), let requests = stats.requests, let ranged = stats.ranged,
              let bytes = stats.bytes, bytes >= song.size, requests >= ranged, ranged > 0,
              stats.code?.isEmpty != false else { throw Failure.counters }
        guard events.values == ["stored", "stopped"], model.musicCapture == nil, !store.hasAdmittedWriter,
              !store.pendingRemoval, !store.loadFailed, store.entries.count == 1, store.usedBytes == song.size,
              let entry = model.cachedMusicEntries.first, let owner = model.musicOwner(id, refresh: true),
              entry.scope == PlayedMusicPolicy.scope(owner: owner, file: song.file), entry.revision == digest,
              entry.byteCount == song.size, !LyricsPreferences.shared.lookUpOnline else { throw Failure.storage }
        try requireEmptyFolders([".staging"]) // acquire() reconciles; check for leftovers first.
        let lease = try store.acquire(entry.id)
        defer { lease.release() }
        guard await MusicPayload.matches(url: try lease.validatedURL(), size: song.size, digest: digest) else { throw Failure.storage }
        return Sample(playing: first.wall, advance: end - first.media, requests: requests, ranged: ranged, bytes: bytes, partial: 0)
    }

    private func requireEmpty(_ model: AppModel) throws {
        let store = model.offlinePlayback
        guard !store.loadFailed, store.entries.isEmpty, model.cachedMusicEntries.isEmpty, store.usedBytes == 0,
              model.musicCapture == nil, !store.hasAdmittedWriter, !store.pendingRemoval else { throw Failure.storage }
        try requireEmptyFolders([".staging", "entries"])
    }

    private func requireEmptyFolders(_ folders: [String]) throws {
        let root = URL.cachesDirectory.appending(path: "Wharf/OfflinePlayback")
        for folder in folders {
            let url = root.appending(path: folder)
            guard (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.isEmpty == true else { throw Failure.storage }
        }
    }

    private func observe(_ song: Track, _ playback: PlaybackController, _ model: AppModel,
                         until control: Control?, events: Events) async throws -> Sample {
        let id = playback.itemID
        let store = model.offlinePlayback
        let player = playback.player
        let deadline = ContinuousClock.now + .seconds(20)
        var first: (wall: Double, media: Double)?
        var firstWrite: Int64?
        var previous = Date().timeIntervalSince1970
        @MainActor func playing() -> Bool {
            playback.itemID == id && playback.current == song.file && playback.phase == .ready &&
            playback.isPlaying && !playback.isBuffering && !playback.isOfflinePlayback &&
            player.currentItem?.status == .readyToPlay && player.timeControlStatus == .playing && player.rate == 1
        }
        while ContinuousClock.now < deadline {
            if case .failed = playback.phase { throw Failure.player }
            guard playback.itemID == id, playback.current == song.file else { throw Failure.player }
            guard !store.loadFailed, store.entries.isEmpty, !events.values.contains("stored") else { throw Failure.storage }
            let now = Date().timeIntervalSince1970
            let time = player.currentTime().seconds
            if playing(), time.isFinite, (0..<song.seconds).contains(time) {
                if first == nil {
                    // Bound an unsampled play onset by one poll, as in the ordinary proof.
                    first = (control == nil ? now : max(previous, now - min(time, 0.02)), time)
                }
                if let first {
                    let advance = time - first.media
                    let notes = events.values
                    var partial: Int64 = 0
                    let ready: Bool
                    if let control {
                        if control == .rapid {
                            guard time < 2, notes.isEmpty || notes == ["interrupted"] else { throw Failure.interruption }
                            ready = notes == ["interrupted"] && advance >= 0.6 && store.hasAdmittedWriter
                        } else if control.rejected {
                            ready = events.aborted && advance >= 3
                        } else {
                            guard !notes.contains("stopped") else { throw Failure.partial }
                            // The replacement ticket starts at zero before 'claimed'.
                            // Require two growing reports from its real pwrite loop.
                            if notes == ["interrupted", "claimed"], let written = store.usedBytes, written > 0 {
                                if firstWrite == nil { firstWrite = written }
                                partial = written
                            }
                            ready = advance >= 3 && partial > (firstWrite ?? 0) && partial < song.size
                        }
                    } else { ready = advance >= 3.5 && now - first.wall >= 3.4 }
                    if ready {
                        guard let stream = playback.session, let stats = await stream.stats(),
                              let requests = stats.requests, let ranged = stats.ranged, let bytes = stats.bytes,
                              requests >= ranged, ranged > 0, bytes > 0, stats.code?.isEmpty != false,
                              playing(), playback.session?.id == stream.id, stream.size == song.size,
                              (player.currentItem?.asset as? AVURLAsset)?.url == stream.url,
                              playback.duration?.rounded() == song.seconds else { throw Failure.counters }
                        if let control, !control.rejected {
                            guard model.musicCapture != nil, store.hasAdmittedWriter, events.values == notes,
                                  (control == .rapid ? player.currentTime().seconds < 2 : (store.usedBytes ?? song.size) < song.size)
                            else { throw Failure.partial }
                        }
                        return Sample(playing: first.wall, advance: advance, requests: requests, ranged: ranged,
                                      bytes: bytes, partial: partial)
                    }
                }
            } else { first = nil }
            previous = now
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure.clock
    }
}
#endif
