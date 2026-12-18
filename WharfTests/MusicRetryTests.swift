#if DEBUG
import AVFoundation
import Foundation
import Testing
@testable import Wharf

/// Independent local player trials. Sharing a host is fine; sharing a player,
/// audio file or test assertion between the two intents is not. The separate
/// authenticated WebDAV trial checks the transfer limit, not this suite.
@Suite(.serialized, .timeLimit(.minutes(1)))
@MainActor
struct MusicRetryTests {
    @Test func retryWhilePlaying() async throws { try await exercise(paused: false) }
    @Test func retryWhilePaused() async throws { try await exercise(paused: true) }

    private enum Failure: Error { case check }

    /// Only a fixed stage, built-in states and bounded timing values leave the host.
    /// The runner reports this even when Swift Testing fails; it is not a pass signal.
    private struct Record: Encodable {
        var stage = "fixture"
        var phase = "idle"
        var state = "paused"
        var beforeMS = -1
        var targetMS = -1
        var afterMS = -1
        var finalMS = -1
        var changed = false
        var sameFile = false
        var line = 0
    }

    private func ms(_ seconds: Double) -> Int {
        (0...60).contains(seconds) && seconds.isFinite ? Int((seconds * 1000).rounded()) : -1
    }

    private func wait(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw Failure.check
    }

    private func exercise(paused: Bool) async throws {
        let label = paused ? "paused" : "playing"
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let file = FileRef(location: .local, directory: "", name: "\(label).m4a", size: nil)
        let url = model.localRoot.appending(path: file.name)
        let playback = PlaybackController(model: model)
        let player = playback.player
        player.isMuted = true
        var result = Record()
        do {
            try await trial(playback, model: model, file: file, url: url, paused: paused, result: &result)
            result.stage = "finished"
            result.line = 0
            try record(result, label: label, playback: playback)
        } catch {
            try? record(result, label: label, playback: playback)
            playback.close()
            await model.mediaHistory.waitForPersistence()
            throw Failure.check
        }
        playback.close()
        await model.mediaHistory.waitForPersistence()
    }

    private func record(_ result: Record, label: String, playback: PlaybackController) throws {
        #if targetEnvironment(simulator)
        var snapshot = result
        switch playback.phase {
        case .idle: snapshot.phase = "idle"
        case .loading: snapshot.phase = "loading"
        case .failed: snapshot.phase = "failed"
        case .ready: snapshot.phase = "ready"
        }
        switch playback.player.timeControlStatus {
        case .playing: snapshot.state = "playing"
        case .waitingToPlayAtSpecifiedRate: snapshot.state = "waiting"
        case .paused: snapshot.state = "paused"
        @unknown default: snapshot.state = "other"
        }
        snapshot.finalMS = ms(playback.player.currentTime().seconds)
        let path = URL.cachesDirectory.appending(path: "MusicRetry-\(label).json")
        try JSONEncoder().encode(snapshot).write(to: path, options: .atomic)
        #endif
    }

    private func trial(_ playback: PlaybackController, model: AppModel, file: FileRef, url: URL,
                       paused: Bool, result: inout Record) async throws {
        let player = playback.player
        result.line = #line
        try await DebugMediaFixtures.writeAudio(to: url, seconds: 9, frequency: paused ? 550 : 440, tags: [])
        result.line = #line
        guard let version = HistoryFile.version(file, root: model.localRoot) else { throw Failure.check }
        result.stage = "start"; result.line = #line
        guard playback.start([file], at: 0) else { throw Failure.check }
        result.stage = "initial"; result.line = #line
        try await wait {
            playback.phase == .ready && player.currentItem?.status == .readyToPlay &&
            player.timeControlStatus == .playing && player.currentTime().seconds >= 1.5 && playback.elapsed >= 1.0
        }
        guard let original = player.currentItem else { throw Failure.check }
        let id = playback.itemID
        if paused {
            result.stage = "pause"; result.line = #line
            playback.pause()
            try await wait { player.timeControlStatus == .paused && player.rate == 0 && !playback.isPlaying }
        }
        let before = player.currentTime().seconds
        result.beforeMS = ms(before)
        result.stage = "failed"; result.line = #line
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: original)
        try await wait { playback.phase == .failed(.read(code: "other")) && player.timeControlStatus == .paused }
        let target = playback.elapsed
        result.targetMS = ms(target)
        result.line = #line
        guard (1...7).contains(target), player.currentItem === original, playback.itemID == id,
              HistoryFile.version(file, root: model.localRoot) == version else { throw Failure.check }
        result.stage = "reload"; result.line = #line
        playback.retry()
        guard playback.itemID != id, playback.current == file else { throw Failure.check }
        result.stage = "ready"; result.line = #line
        try await wait { playback.phase == .ready && player.currentItem?.status == .readyToPlay }
        let after = player.currentTime().seconds
        result.afterMS = ms(after)
        result.stage = "identity"; result.line = #line
        result.changed = player.currentItem !== original && playback.itemID != id
        result.sameFile = playback.current == file && HistoryFile.version(file, root: model.localRoot) == version
        guard result.changed, result.sameFile, playback.session == nil, !playback.isOfflinePlayback else { throw Failure.check }
        // A nonzero starting position distinguishes a real resume from a restart
        // that eventually crosses the old position. Paused playback must not drift.
        result.stage = "position"; result.line = #line
        guard after.isFinite, after >= target - 0.05, after <= target + (paused ? 0.05 : 0.25) else { throw Failure.check }
        // A playing item's displayed position is sampled every half second.
        // A retry must follow the position of the song, not an arbitrary target.
        result.line = #line
        guard target <= before + 0.05, target >= before - (paused ? 0.05 : 0.55) else { throw Failure.check }
        if paused {
            guard abs(before - target) < 0.05 else { throw Failure.check }
            result.stage = "intent"; result.line = #line
            let deadline = ContinuousClock.now + .milliseconds(650)
            repeat {
                guard player.timeControlStatus == .paused, player.rate == 0, playback.phase == .ready,
                      abs(player.currentTime().seconds - before) < 0.05 else { throw Failure.check }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
        } else {
            result.stage = "intent"; result.line = #line
            try await wait { player.timeControlStatus == .playing && player.rate == 1 }
            result.stage = "advance"; result.line = #line
            try await wait {
                playback.phase == .ready && player.timeControlStatus == .playing &&
                player.currentTime().seconds > after + 0.65 && playback.elapsed > target + 0.1
            }
        }
    }
}
#endif
