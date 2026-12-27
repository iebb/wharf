#if DEBUG
import AVKit
import Foundation
import os
import Testing
import UIKit
@testable import Wharf

/// Drive AVKit's callbacks directly. No system PiP support, external media or
/// broadcast interruption (which would pause other test players) is required.
@Suite(.serialized, .timeLimit(.minutes(1)))
@MainActor
struct VideoRecoveryTests {
    @Test(arguments: [false, true])
    func failureKeepsRetryOnTheOwnedVideoSurface(restoring: Bool) async throws {
        try await withVideo { playback, viewer, presentation in
            playback.pause()
            let original = try #require(playback.current)
            let window = try startTransition(presentation)
            defer { window.isHidden = true }
            try #require(presentation.pictureInPicture.phase == .starting)
            let completions = OSAllocatedUnfairLock(initialState: [Bool]())
            if restoring {
                presentation.playerViewControllerDidStartPictureInPicture(presentation.controller)
                try #require(viewer.surface == nil)
                presentation.playerViewController(presentation.controller,
                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { result in
                        completions.withLock { $0.append(result) }
                    })
                try #require(presentation.pictureInPicture.phase == .restoring)
            }
            try #require(viewer.surface == .video)
            try await failCurrentItem(playback)
            try #require(playback.phase == .failed(.read(code: "other")))
            #expect(playback.itemID == presentation.itemID && playback.current == original)
            #expect(playback.hasNext && viewer.surface == .video)
            #expect(presentation.controller.player == nil)
            let results = completions.withLock { $0 }
            #expect(results == (restoring ? [false] : []))

            playback.retry()
            try await wait { playback.phase == .ready }
            presentation.playerViewControllerDidStopPictureInPicture(presentation.controller)
            #expect(playback.current == original && playback.itemID != presentation.itemID)
            #expect(viewer.surface == .video && playback.player.timeControlStatus == .paused)
        }
    }

    @Test func floatingFailureClosesAndLateRestoreCannotReopenVideo() async throws {
        try await withVideo { playback, viewer, presentation in
            playback.pause()
            let window = try startTransition(presentation)
            defer { window.isHidden = true }
            presentation.playerViewControllerDidStartPictureInPicture(presentation.controller)
            try #require(presentation.pictureInPicture.phase == .floating && viewer.surface == nil)
            try await failCurrentItem(playback)
            #expect(playback.phase == .idle && playback.queue.isEmpty)
            let restored = await withCheckedContinuation { continuation in
                presentation.playerViewController(presentation.controller,
                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { continuation.resume(returning: $0) })
            }
            #expect(!restored && viewer.surface == nil)
        }
    }

    @Test func manualNextFollowsNativePlayAfterInterruptionButNotNativePause() async throws {
        try await withVideo { playback, _, presentation in
            let player = try #require(presentation.controller.player)
            try await wait { player.timeControlStatus == .playing }
            playback.pause() // The interruption-began handler calls this directly.
            try await wait { player.timeControlStatus == .paused }
            player.play() // Native controls bypass PlaybackController.play().
            try await wait { player.timeControlStatus == .playing && player.rate > 0 }
            playback.next()
            try #require(playback.index == 1)
            try await wait { playback.phase == .ready && player.timeControlStatus == .playing }
            #expect(!playback.backgroundAudioEnabled)

            player.pause()
            try await wait { player.timeControlStatus == .paused }
            playback.next()
            try #require(playback.index == 2)
            try await wait { playback.phase == .ready && player.currentItem?.status == .readyToPlay }
            #expect(player.timeControlStatus == .paused && player.rate == 0)
        }
    }

    @Test func retryExplainsAnActualResetButCannotCarryConsentForward() async throws {
        try await withVideo { playback, _, presentation in
            playback.pause()
            playback.setBackgroundAudioEnabled(true, for: presentation.itemID)
            try #require(playback.backgroundAudioEnabled)
            try await failCurrentItem(playback)
            try #require(playback.phase == .failed(.read(code: "other")))
            #expect(playback.backgroundAudioResetForRetry && !playback.backgroundAudioEnabled)
            playback.retry()
            try await wait { playback.phase == .ready }
            try #require(playback.itemID != presentation.itemID)
            playback.setBackgroundAudioEnabled(true, for: presentation.itemID)
            #expect(!playback.backgroundAudioResetForRetry && !playback.backgroundAudioEnabled)
            playback.updateScenePhase(.background)
            #expect(!playback.performRemoteCommand(.play, for: playback.itemID))
            #expect(playback.player.audiovisualBackgroundPlaybackPolicy == .pauses)
            try await failCurrentItem(playback)
            #expect(playback.phase == .failed(.read(code: "other")))
            #expect(!playback.backgroundAudioResetForRetry)
        }
    }

    /// Use a separate non-key window behind the host app for AVKit's source
    /// window check. Detach so a requested restoration stays pending.
    private func startTransition(_ presentation: VideoPlaybackPresentation) throws -> UIWindow {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = UIWindow(windowScene: try #require(scenes.first))
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue - 1)
        let host = VideoPlayerHost()
        window.rootViewController = host
        window.isHidden = false
        presentation.attach(to: host)
        presentation.playerViewControllerWillStartPictureInPicture(presentation.controller)
        presentation.detach(from: host)
        return window
    }

    private func failCurrentItem(_ playback: PlaybackController) async throws {
        let item = try #require(playback.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        try await wait { playback.phase != .ready }
    }

    private func withVideo(_ body: @MainActor (PlaybackController, ViewerCenter, VideoPlaybackPresentation) async throws -> Void) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        await DebugMediaFixtures.make(in: model.localRoot)
        let playback = PlaybackController(model: model)
        defer { if playback.phase != .idle { playback.close() } }
        let viewer = ViewerCenter(model: model, playback: playback)
        playback.player.isMuted = true
        let queue = (0..<3).map { _ in FileRef(location: .local, directory: "", name: "Harbour Walk.mp4", size: nil) }
        try #require(playback.start(queue, at: 0))
        viewer.surface = .video
        try await wait { playback.phase != .loading }
        try #require(playback.phase == .ready && playback.hasVideo)
        let presentation = try #require(playback.videoPresentation)
        presentation.viewer = viewer
        try await body(playback, viewer, presentation)
        if playback.phase != .idle { playback.close() }
        await model.mediaHistory.waitForPersistence()
    }

    private func wait(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        try #require(condition())
    }
}
#endif
