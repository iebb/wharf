import AVKit
import Foundation
import Testing
@testable import Wharf

struct VideoPlaybackTests {
    @Test func audioContinuationRequiresAnOptedInAdvancingVideo() {
        #expect(policy() == .pauses)
        #expect(policy(optedIn: true) == .continuesIfPossible)
        #expect(policy(optedIn: true, status: .paused, buffering: true) == .pauses)
        #expect(policy(optedIn: true, status: .waitingToPlayAtSpecifiedRate) == .pauses)
        #expect(policy(optedIn: true, status: .waitingToPlayAtSpecifiedRate, buffering: true) == .continuesIfPossible)
        #expect(policy(pip: true) == .automatic)
        #expect(policy(isVideo: false, optedIn: true) == .automatic)
    }

    @Test func lateVideoLoadCannotAutoplayOutsideAnActiveScene() {
        #expect(VideoBackgroundPlayback.mayStart(isVideo: true, scene: .active))
        #expect(!VideoBackgroundPlayback.mayStart(isVideo: true, scene: .inactive))
        #expect(!VideoBackgroundPlayback.mayStart(isVideo: true, scene: .background))
        #expect(VideoBackgroundPlayback.mayStart(isVideo: true, scene: .background, pictureInPicture: true))
        #expect(VideoBackgroundPlayback.mayStart(isVideo: false, scene: .background))
    }

    @Test func onlyExplicitRemotePlayCanResumeAnOptedInVideoOutsidePiP() {
        #expect(!VideoBackgroundPlayback.mayStart(isVideo: true, scene: .background, optedIn: true))
        #expect(!VideoBackgroundPlayback.mayStart(isVideo: true, scene: .background, request: .remoteControl))
        #expect(VideoBackgroundPlayback.mayStart(isVideo: true, scene: .background, optedIn: true, request: .remoteControl))
        #expect(!VideoBackgroundPlayback.allowsRemoteResume(scene: .active, optedIn: true, request: .remoteControl))
        #expect(!VideoBackgroundPlayback.allowsRemoteResume(scene: .background, optedIn: true, request: .ordinary))
        #expect(VideoBackgroundPlayback.mayStart(isVideo: false, scene: .background, request: .remoteControl))
    }

    @Test func pipStopClosesUnlessTheOriginalInterfaceWasActuallyRestored() {
        var pip = VideoPictureInPicture()
        #expect(pip.didStop(ownsVideoSurface: true) == .ignore)
        pip.willStart()
        let floated = pip.didStart()
        #expect(floated)
        #expect(pip.isContinuing)
        let requested = pip.beginRestore()
        #expect(requested)
        let interrupted = pip.didStop(ownsVideoSurface: true)
        #expect(interrupted == .closePlayback)
        #expect(!pip.isContinuing)

        pip.willStart()
        _ = pip.didStart()
        _ = pip.beginRestore()
        pip.didRestore()
        let restored = pip.didStop(ownsVideoSurface: true)
        #expect(restored == .keepPlayback)
        #expect(!pip.isContinuing)
        #expect(pip.didStop(ownsVideoSurface: true) == .ignore)
    }

    @Test func restoringDoesNotKeepPlaybackAfterAnotherSurfaceReplacesVideo() {
        var pip = VideoPictureInPicture()
        pip.willStart()
        _ = pip.didStart()
        _ = pip.beginRestore()
        pip.didRestore()
        let replaced = pip.didStop(ownsVideoSurface: false)
        #expect(replaced == .closePlayback)
    }

    @Test func aFailedStartLeavesTheInlineVideoAlone() {
        var pip = VideoPictureInPicture()
        pip.willStart()
        #expect(pip.isContinuing)
        pip.failedToStart()
        let floated = pip.didStart()
        #expect(!floated)
        #expect(!pip.isContinuing)
        #expect(pip.didStop(ownsVideoSurface: true) == .ignore)
    }

    @Test @MainActor func restoreDoesNotReplaceAnEditorOrQuickLook() {
        let model = AppModel()
        let playback = PlaybackController(model: model)
        let viewer = ViewerCenter(model: model, playback: playback)
        #expect(viewer.canRestorePictureInPicture)
        viewer.surface = .editor
        #expect(!viewer.canRestorePictureInPicture)
        viewer.surface = .images
        #expect(!viewer.canRestorePictureInPicture)
        viewer.surface = nil
        viewer.quickLookURL = URL(fileURLWithPath: "/synthetic.pdf")
        #expect(!viewer.canRestorePictureInPicture)
    }

    #if DEBUG
    @Test @MainActor func remoteNextRecoversFromAudioThatFailedBeforeReady() async {
        let playback = PlaybackController(model: AppModel())
        defer { playback.close() }
        let directory = "Missing-" + UUID().uuidString
        let first = FileRef(location: .local, directory: directory, name: "missing-first.m4a", size: nil)
        let next = FileRef(location: .local, directory: directory, name: "missing-next.m4a", size: nil)
        playback.updateScenePhase(.background)
        playback.start([first, next], at: 0)
        let failedID = playback.itemID
        await waitForLoad(playback)
        guard case .failed = playback.phase else { Issue.record("Missing audio did not fail"); return }
        #expect(playback.remoteCommandIsEnabled(.next, for: failedID))
        #expect(!playback.remoteCommandIsEnabled(.play, for: failedID))
        #expect(!playback.performRemoteCommand(.play, for: failedID))
        #expect(playback.performRemoteCommand(.next, for: failedID))
        #expect(playback.current == next)
        #expect(!playback.performRemoteCommand(.next, for: failedID))
        #expect(!playback.remoteCommandIsEnabled(.next, for: failedID))
    }

    @Test @MainActor func sharedPlayerSurvivesRehostingAndRejectsAnOldItemClose() async throws {
        let model = AppModel()
        let directory = "VideoPlaybackTests-" + UUID().uuidString
        let root = model.localRoot.appending(path: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        await DebugMediaFixtures.make(in: root)
        let first = FileRef(location: .local, directory: directory, name: "Harbour Walk.mp4", size: nil)
        let replacement = FileRef(location: .local, directory: directory, name: first.name, size: nil)
        let playback = PlaybackController(model: model)
        let viewer = ViewerCenter(model: model, playback: playback)
        defer { playback.close() }
        playback.updateScenePhase(.background)
        playback.start([first, replacement], at: 0)
        viewer.surface = .video
        await waitForLoad(playback)
        #expect(playback.phase == .ready)
        #expect(playback.player.timeControlStatus == .paused)
        #expect(!playback.backgroundAudioEnabled)
        #expect(!playback.remoteCommandIsEnabled(.play, for: playback.itemID))
        #expect(!playback.remoteCommandIsEnabled(.next, for: playback.itemID))
        #expect(!playback.performRemoteCommand(.next, for: playback.itemID))
        let presentation = try #require(playback.videoPresentation)
        let item = try #require(playback.player.currentItem)
        #expect(presentation.controller.player === playback.player)
        let originalHost = VideoPlayerHost()
        let replacementHost = VideoPlayerHost()
        presentation.attach(to: originalHost)
        presentation.attach(to: replacementHost)
        presentation.detach(from: originalHost)
        #expect(presentation.controller.parent === replacementHost)
        #expect(playback.player.currentItem === item)
        #expect(playback.player.timeControlStatus == .paused)

        playback.updateScenePhase(.active)
        playback.setBackgroundAudioEnabled(true, for: presentation.itemID)
        #expect(playback.backgroundAudioEnabled)
        #expect(playback.player.timeControlStatus == .paused)
        #expect(playback.player.audiovisualBackgroundPlaybackPolicy == .pauses)
        playback.updateScenePhase(.background)
        #expect(playback.remoteCommandIsEnabled(.play, for: playback.itemID))
        #expect(!playback.remoteCommandIsEnabled(.next, for: playback.itemID))
        playback.start([replacement], at: 0)
        #expect(!playback.performRemoteCommand(.play, for: presentation.itemID))
        #expect(!playback.ownsVideoPresentation(presentation))
        #expect(presentation.controller.player == nil)
        #expect(!playback.backgroundAudioEnabled)
        presentation.playerViewControllerDidStopPictureInPicture(presentation.controller)
        let staleRestore = await withCheckedContinuation { continuation in
            presentation.playerViewController(presentation.controller,
                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { continuation.resume(returning: $0) })
        }
        #expect(!staleRestore)
        viewer.closeVideo(for: presentation.itemID)
        #expect(playback.current == replacement)
        #expect(viewer.surface == .video)
        await waitForLoad(playback)
        #expect(playback.phase == .ready)
        #expect(playback.player.currentItem !== item)
        #expect(playback.player.timeControlStatus == .paused)
        viewer.closeVideo(for: playback.itemID)
        #expect(playback.phase == .idle)
        #expect(playback.player.currentItem == nil)
        #expect(playback.videoPresentation == nil)
        #expect(playback.queue.isEmpty)
        #expect(viewer.surface == nil)
    }

    @MainActor private func waitForLoad(_ playback: PlaybackController) async {
        let deadline = ContinuousClock.now + .seconds(8)
        while playback.phase == .loading, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
    #endif

    private func policy(
        isVideo: Bool = true, optedIn: Bool = false, status: AVPlayer.TimeControlStatus = .playing,
        buffering: Bool = false, pip: Bool = false
    ) -> AVPlayerAudiovisualBackgroundPlaybackPolicy {
        VideoBackgroundPlayback.policy(isVideo: isVideo, optedIn: optedIn, status: status,
                                       continuingThroughBuffering: buffering, pictureInPicture: pip)
    }
}
