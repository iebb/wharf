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

    @Test @MainActor func closingAnAdvancingVideoReleasesPlayback() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        await DebugMediaFixtures.make(in: model.localRoot)
        let files = try await model.list(location: .local, path: "")
        let movie = try #require(files.first { $0.name == "Harbour Walk.mp4" })
        let song = try #require(files.first { $0.name == "Morning Tide.m4a" })
        let playback = PlaybackController(model: model)
        defer { if playback.phase != .idle { playback.close() } }
        let player = playback.player
        player.isMuted = true
        let viewer = ViewerCenter(model: model, playback: playback)
        viewer.playFolder([movie, song], location: .local, directory: "")
        let id = playback.itemID
        await waitForLoad(playback)
        try #require(playback.phase == .ready)
        try #require(playback.hasVideo && playback.isRoutedVideo)
        try #require(playback.current?.name == movie.name)
        try #require(playback.upNext.first?.name == song.name)
        let presentation = try #require(playback.videoPresentation)
        presentation.viewer = viewer
        let item = try #require(player.currentItem)
        let asset = try #require(item.asset as? AVURLAsset)
        try #require(asset.url.isFileURL && asset.url.lastPathComponent == movie.name)

        // A positive requested rate alone can mean the player is still waiting.
        let deadline = ContinuousClock.now + .seconds(8)
        var firstPlayingTime: Double?
        while ContinuousClock.now < deadline, player.currentItem === item, viewer.surface == .video {
            let time = player.currentTime().seconds
            if item.status == .readyToPlay, player.timeControlStatus == .playing, player.rate > 0, time.isFinite {
                if let firstPlayingTime, time - firstPlayingTime >= 0.1 { break }
                if firstPlayingTime == nil { firstPlayingTime = time }
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let start = try #require(firstPlayingTime)
        let progress = player.currentTime().seconds - start
        try #require(progress.isFinite && progress >= 0.1)
        try #require(item.status == .readyToPlay)
        try #require(player.timeControlStatus == .playing && player.rate > 0)
        try #require(playback.isPlaying)
        try #require(player.currentItem === item)
        try #require(presentation.controller.player === player)
        try #require(playback.itemID == id && playback.ownsVideoPresentation(presentation))
        try #require(viewer.surface == .video)
        try #require(playback.remoteCommandIsEnabled(.play, for: id))

        @MainActor func expectClosed() {
            #expect(viewer.surface == nil)
            #expect(playback.phase == .idle && !playback.isActive)
            #expect(playback.current == nil && playback.index == nil)
            #expect(playback.queue.isEmpty)
            #expect(playback.videoPresentation == nil)
            #expect(presentation.controller.player == nil)
            #expect(player.currentItem == nil)
            #expect(player.timeControlStatus == .paused)
            #expect(player.rate == 0)
            #expect(!playback.isPlaying && !playback.isBuffering)
            #expect(model.musicCapture == nil)
        }

        viewer.closeVideo(for: id)
        expectClosed()
        #expect(playback.itemID != id)
        for command in [PlaybackController.RemoteCommand.play, .toggle, .next] {
            #expect(!playback.remoteCommandIsEnabled(command, for: id))
            #expect(!playback.performRemoteCommand(command, for: id))
            #expect(!playback.performRemoteCommand(command, for: playback.itemID))
        }
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        let restored = await withCheckedContinuation { continuation in
            presentation.playerViewController(presentation.controller,
                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { continuation.resume(returning: $0) })
        }
        #expect(!restored)
        await model.mediaHistory.waitForPersistence()
        expectClosed()
        #expect(model.mediaHistory.entries.map(\.kind) == [.videos])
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
