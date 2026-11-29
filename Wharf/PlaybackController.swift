import AVFoundation
import AVKit
import MediaPlayer
import os
import SwiftUI

enum PlaybackFailure: Equatable {
    /// AVFoundation verified it can't play this file's format.
    case unsupported
    /// The app-private snapshot disappeared before or during the read.
    case cacheMissing
    /// Reading the file failed; the code is the engine's mapped cause.
    case read(code: String)
}

enum PlaybackText {
    static func readMessage(code: String) -> String {
        switch code {
        case "auth", "email_auth": String(localized: "Check the sign-in details for this connection.")
        case "offline", "email_offline": String(localized: "Connect to a network, then try again.")
        case "timeout": String(localized: "The server didn't respond. Check that you can reach it from this network.")
        case "notfound", "email_gone": String(localized: "It may have been moved or deleted.")
        case "denied": String(localized: "You don't have permission to open this file.")
        default: String(localized: "Check the connection and try again.")
        }
    }

    static func cachedReadMessage() -> String {
        String(localized: "Wharf couldn’t read this cached file.")
    }

    static func time(_ seconds: Double) -> String {
        let value = seconds.isFinite ? max(0, seconds) : 0
        return Duration.seconds(value).formatted(.time(pattern: value >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    /// Format failures AVFoundation reports for containers or codecs it can't play.
    static func isFormatError(_ error: Error) -> Bool {
        let error = error as NSError
        let avCodes: Set<Int> = [
            AVError.Code.fileFormatNotRecognized.rawValue,
            AVError.Code.failedToParse.rawValue,
            AVError.Code.decoderNotFound.rawValue,
            AVError.Code.decodeFailed.rawValue,
            AVError.Code.operationNotSupportedForAsset.rawValue,
            AVError.Code.incompatibleAsset.rawValue,
        ]
        if error.domain == AVFoundationErrorDomain, avCodes.contains(error.code) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? Error { return isFormatError(underlying) }
        return false
    }

    /// What a failed load or playback shows. `streamCode` is the remote read's
    /// own cause, if it reported one. Only a file that is really gone is
    /// "notfound"; network and format failures say what actually happened.
    static func failure(for error: Error, streamCode: String?) -> PlaybackFailure {
        if let engine = error as? EngineFailure { return .read(code: engine.code) }
        // The remote read failed: that's the cause, not the file's format.
        if let streamCode, !streamCode.isEmpty { return .read(code: streamCode) }
        if isFormatError(error) { return .unsupported }
        return .read(code: readCode(error) ?? "other")
    }

    private static func readCode(_ error: Error) -> String? {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet), (NSURLErrorDomain, NSURLErrorNetworkConnectionLost),
             (NSURLErrorDomain, NSURLErrorDataNotAllowed), (NSURLErrorDomain, NSURLErrorInternationalRoamingOff):
            return "offline"
        case (NSURLErrorDomain, NSURLErrorTimedOut), (NSURLErrorDomain, NSURLErrorCannotConnectToHost):
            return "timeout"
        case (NSURLErrorDomain, NSURLErrorFileDoesNotExist), (NSCocoaErrorDomain, NSFileNoSuchFileError),
             (NSCocoaErrorDomain, NSFileReadNoSuchFileError), (NSPOSIXErrorDomain, Int(ENOENT)):
            return "notfound"
        default:
            return (error.userInfo[NSUnderlyingErrorKey] as? Error).flatMap(readCode)
        }
    }
}

/// Video uses the existing playback audio session and audio background mode.
/// Never opt music into a new policy, or use `.continuesIfPossible` to start a video.
enum VideoBackgroundPlayback {
    enum StartRequest { case ordinary, remoteControl }

    static func policy(
        isVideo: Bool, optedIn: Bool, status: AVPlayer.TimeControlStatus,
        continuingThroughBuffering: Bool, pictureInPicture: Bool
    ) -> AVPlayerAudiovisualBackgroundPlaybackPolicy {
        guard isVideo else { return .automatic }
        if optedIn && (status == .playing || (status == .waitingToPlayAtSpecifiedRate && continuingThroughBuffering)) {
            return .continuesIfPossible
        }
        // Let AVKit arbitrate an actual PiP transition. Other video, including
        // a waiting or paused item, must not begin advancing in the background.
        return pictureInPicture ? .automatic : .pauses
    }

    static func mayStart(
        isVideo: Bool, scene: ScenePhase, pictureInPicture: Bool = false,
        optedIn: Bool = false, request: StartRequest = .ordinary
    ) -> Bool {
        !isVideo || scene == .active || pictureInPicture ||
            allowsRemoteResume(scene: scene, optedIn: optedIn, request: request)
    }

    static func allowsRemoteResume(scene: ScenePhase, optedIn: Bool, request: StartRequest) -> Bool {
        scene == .background && optedIn && request == .remoteControl
    }
}

/// One player for the app: a queue built from a folder, Now Playing and
/// remote commands, and the audio session while something is playing.
@MainActor
final class PlaybackController: ObservableObject {
    enum Phase: Equatable { case idle, loading, ready, failed(PlaybackFailure) }

    enum RemoteCommand: CaseIterable, Hashable, Sendable {
        case play, pause, toggle, stop, next, previous, skipForward, skipBackward, position

        @MainActor func systemCommand(in center: MPRemoteCommandCenter) -> MPRemoteCommand {
            switch self {
            case .play: center.playCommand
            case .pause: center.pauseCommand
            case .toggle: center.togglePlayPauseCommand
            case .stop: center.stopCommand
            case .next: center.nextTrackCommand
            case .previous: center.previousTrackCommand
            case .skipForward: center.skipForwardCommand
            case .skipBackward: center.skipBackwardCommand
            case .position: center.changePlaybackPositionCommand
            }
        }
    }

    @Published private(set) var queue: [FileRef] = []
    @Published private(set) var index: Int?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var isPlaying = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var duration: Double?
    @Published private(set) var seekable = false
    @Published private(set) var embeddedTitle: String?
    @Published private(set) var artist: String?
    @Published private(set) var artwork: UIImage?
    @Published private(set) var hasVideo = false
    @Published private(set) var multipleRoutes = false
    @Published private(set) var rate: Float = 1

    @Published private(set) var backgroundAudioEnabled = false
    @Published private(set) var offlineLyrics: TrackLyrics?

    private enum Source {
        case file(FileRef)
        case offline(OfflinePlaybackLease)
    }

    // The player owns the pin, not the viewer. Offline Playback is a single-item
    // pilot: the browser queue is never reachable while an offline lease is active.
    private var offlineLease: OfflinePlaybackLease?
    private var recordedOfflineStart = false

    let player = AVPlayer()
    /// Lyrics for the current audio track; cancelled whenever the track changes.
    let lyrics = LyricsCoordinator()
    private let model: AppModel
    private(set) var session: StreamSession?
    private(set) var itemID = UUID()
    private(set) var videoPresentation: VideoPlaybackPresentation?
    private var scenePhase: ScenePhase = .active
    private var continuingThroughBuffering = false
    private var loadTask: Task<Void, Never>?
    private var enrichmentTask: Task<Void, Never>?
    private var stagedEmail: (fileID: UUID, preview: EmailPreviewFile)?
    var isPlayingEmail: Bool { stagedEmail != nil }

    func emailPreview(for file: FileRef) -> EmailPreviewFile? {
        stagedEmail?.fileID == file.id ? stagedEmail?.preview : nil
    }
    private var timeObserver: Any?
    private var playerObservation: NSKeyValueObservation?
    private var itemObservation: NSKeyValueObservation?
    private var itemTokens: [NSObjectProtocol] = []
    private var tokens: [NSObjectProtocol] = []
    private var commandTargets: [(MPRemoteCommand, Any)] = []
    private let remoteAdmission = OSAllocatedUnfairLock(initialState: (id: UUID?.none, commands: Set<RemoteCommand>()))
    private let routeDetector = AVRouteDetector()

    init(model: AppModel) {
        self.model = model
        player.automaticallyWaitsToMinimizeStalling = true
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.phase == .ready else { return }
                // A callback queued before a track switch must not carry its old time.
                let time = self.player.currentTime()
                if time.isNumeric { self.elapsed = time.seconds }
            }
        }
        playerObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                // Read the current status, not a notification from a prior item.
                let status = self.player.timeControlStatus
                if status == .playing, self.phase == .ready, let id = self.offlineEntryID, !self.recordedOfflineStart {
                    self.recordedOfflineStart = true
                    self.model.offlinePlayback.markPlayed(id)
                }
                let playing = self.phase == .ready && status != .paused
                self.updateVideoBackgroundPolicy()
                guard self.isPlaying != playing else { return }
                self.isPlaying = playing
                self.publishNowPlaying()
            }
        }
        let center = NotificationCenter.default
        tokens.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
            // Pause on a call or alarm. Never resume by ourselves afterwards:
            // the person presses Play when they want it back.
            MainActor.assumeIsolated { if began { self?.pause() } }
        })
        tokens.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated {
                if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { self?.pause() }
            }
        })
        tokens.append(center.addObserver(forName: .AVRouteDetectorMultipleRoutesDetectedDidChange, object: routeDetector, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.multipleRoutes = self.routeDetector.multipleRoutesDetected
            }
        })
    }

    var current: FileRef? { index.flatMap { queue.indices.contains($0) ? queue[$0] : nil } }
    var offlineEntryID: UUID? { offlineLease?.entry.id }
    var isOfflinePlayback: Bool { offlineLease != nil }
    var currentName: String? { offlineLease?.entry.name ?? current?.name }
    var upNext: [FileRef] { index.map { Array(queue.dropFirst($0 + 1)) } ?? [] }
    var hasNext: Bool { index.map { $0 + 1 < queue.count } ?? false }
    var title: String {
        guard let name = currentName else { return "" }
        return hasVideo || (isOfflinePlayback && isRoutedVideo)
            ? embeddedTitle ?? name
            : MusicTitle.display(metadata: embeddedTitle, filename: name)
    }
    var isActive: Bool { phase != .idle && currentName != nil }

    // MARK: Video continuation

    /// The same route that owns the video viewer (including UTType movie
    /// fallbacks). An audio file with visual metadata must keep music behavior.
    var isRoutedVideo: Bool {
        if let offlineLease { return offlineLease.entry.mediaKind == .video }
        return current.map { ViewerRouter.route(for: $0.name) == .video } ?? false
    }

    private var isContinuingInPiP: Bool { videoPresentation?.pictureInPicture.isContinuing == true }
    private var mayAdvanceQueue: Bool { !isRoutedVideo || (scenePhase == .active && !isContinuingInPiP) }
    private var canGoNext: Bool { hasNext && mayAdvanceQueue }
    private var previousPosition: Int? { index.flatMap { $0 > 0 ? $0 - 1 : nil } }
    private var canGoPrevious: Bool { mayAdvanceQueue && (canSeek || previousPosition != nil) }
    private var canSeek: Bool { seekable && phase == .ready }
    private var canPause: Bool { phase == .ready && player.timeControlStatus != .paused }
    private var optedInToVideoAudio: Bool { isRoutedVideo && hasVideo && backgroundAudioEnabled }

    private func canStartPlayback(request: VideoBackgroundPlayback.StartRequest) -> Bool {
        phase == .ready && VideoBackgroundPlayback.mayStart(
            isVideo: isRoutedVideo, scene: scenePhase, pictureInPicture: isContinuingInPiP,
            optedIn: optedInToVideoAudio, request: request
        )
    }

    func ownsVideoPresentation(_ presentation: VideoPlaybackPresentation) -> Bool {
        videoPresentation === presentation && presentation.itemID == itemID && phase == .ready
    }

    func updateScenePhase(_ phase: ScenePhase) {
        if phase == .background && scenePhase != .background {
            continuingThroughBuffering = backgroundAudioEnabled && player.timeControlStatus == .playing
        } else if phase == .active {
            continuingThroughBuffering = false
        }
        scenePhase = phase
        updateVideoBackgroundPolicy()
        if isRoutedVideo && !hasVideo && phase == .background { pause() }
    }

    func setBackgroundAudioEnabled(_ enabled: Bool, for id: UUID) {
        guard id == itemID, isRoutedVideo, hasVideo, phase == .ready, scenePhase == .active else { return }
        backgroundAudioEnabled = enabled
        if !enabled { continuingThroughBuffering = false }
        updateVideoBackgroundPolicy()
    }

    func updateVideoBackgroundPolicy() {
        let status = player.timeControlStatus
        if status == .paused { continuingThroughBuffering = false }
        let policy = VideoBackgroundPlayback.policy(
            isVideo: isRoutedVideo && hasVideo,
            optedIn: phase == .ready && backgroundAudioEnabled,
            status: status, continuingThroughBuffering: continuingThroughBuffering,
            pictureInPicture: isContinuingInPiP
        )
        if player.audiovisualBackgroundPlaybackPolicy != policy { player.audiovisualBackgroundPlaybackPolicy = policy }
        updateCommands()
    }

    // MARK: Queue

    func start(_ files: [FileRef], at start: Int) {
        guard !files.isEmpty, !files.contains(where: { model.isEmail($0.location) }) else { return }
        // Take the old AVPlayerItem down before releasing its staged file.
        if stagedEmail != nil { close() }
        queue = files
        load(min(max(0, start), files.count - 1))
    }

    func startOffline(_ lease: OfflinePlaybackLease) {
        if stagedEmail != nil { close() }
        queue = []
        recordedOfflineStart = false
        load(.offline(lease), at: nil)
    }

    func startEmail(_ file: FileRef, preview: EmailPreviewFile) {
        close()
        stagedEmail = (file.id, preview)
        queue = [file]
        load(0)
    }

    func playNext(_ file: FileRef) {
        guard !isOfflinePlayback, stagedEmail == nil, !model.isEmail(file.location) else { return }
        guard let index else { start([file], at: 0); return }
        queue.insert(file, at: index + 1)
        updateCommands()
    }

    func addToQueue(_ file: FileRef) {
        guard !isOfflinePlayback, stagedEmail == nil, !model.isEmail(file.location) else { return }
        guard index != nil else { start([file], at: 0); return }
        queue.append(file)
        updateCommands()
    }

    func jump(to file: FileRef) {
        guard mayAdvanceQueue, let position = queue.firstIndex(of: file) else { return }
        load(position)
    }

    func removeUpNext(at offsets: IndexSet) {
        guard let index else { return }
        let absolute = IndexSet(offsets.map { $0 + index + 1 })
        queue.remove(atOffsets: absolute)
        updateCommands()
    }

    func moveUpNext(from source: IndexSet, to destination: Int) {
        guard let index else { return }
        queue.move(fromOffsets: IndexSet(source.map { $0 + index + 1 }), toOffset: destination + index + 1)
        updateCommands()
    }

    func next() {
        guard canGoNext, let index else { return }
        load(index + 1)
    }

    func previous() {
        guard canGoPrevious else { return }
        if canSeek && (elapsed > 3 || previousPosition == nil) { seek(to: 0) }
        else if let previousPosition { load(previousPosition) }
    }

    func retry() {
        if let offlineLease {
            load(.offline(offlineLease), at: nil, resumeAt: elapsed)
        } else if let index {
            load(index, resumeAt: elapsed)
        }
    }

    // MARK: Transport

    func play() { startPlayback(request: .ordinary) }

    private func startPlayback(request: VideoBackgroundPlayback.StartRequest) {
        guard canStartPlayback(request: request) else { return }
        activateSession()
        // A paused video leaves the policy at `.pauses`. An explicit Lock
        // Screen Play can re-arm the opted-in item before asking AVPlayer to
        // advance. A load, restore, or ordinary Play cannot use this path.
        if VideoBackgroundPlayback.allowsRemoteResume(scene: scenePhase, optedIn: optedInToVideoAudio, request: request) {
            continuingThroughBuffering = true
            player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        }
        // A track that has played to the end starts again from the beginning.
        if isAtEnd { seek(to: 0) }
        player.playImmediately(atRate: rate)
    }

    func pause() {
        player.pause()
        updateVideoBackgroundPolicy()
    }

    private var isAtEnd: Bool {
        guard let item = player.currentItem, item.duration.isNumeric, item.duration.seconds > 0 else { return false }
        return player.currentTime().seconds >= item.duration.seconds - 0.25
    }

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    func seek(to seconds: Double, exact: Bool = false) {
        guard canSeek, seconds.isFinite else { return }
        let target = max(0, min(seconds, duration ?? seconds))
        elapsed = target
        let time = CMTime(seconds: target, preferredTimescale: 600)
        let completion: @Sendable (Bool) -> Void = { [weak self] _ in
            Task { @MainActor in self?.publishNowPlaying() }
        }
        if exact { player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: completion) }
        else { player.seek(to: time, completionHandler: completion) }
    }

    func skip(by seconds: Double) {
        seek(to: elapsed + seconds)
    }

    func setRate(_ value: Float) {
        rate = value
        player.defaultRate = value
        if isPlaying { player.rate = value }
        publishNowPlaying()
    }

    func close() {
        itemID = UUID()
        lyrics.cancel()
        teardownItem()
        offlineLease = nil
        stagedEmail = nil
        queue = []
        index = nil
        phase = .idle
        isPlaying = false
        updateVideoBackgroundPolicy()
        routeDetector.isRouteDetectionEnabled = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Loading

    private func load(_ position: Int, resumeAt: Double = 0) {
        guard queue.indices.contains(position) else { return }
        load(.file(queue[position]), at: position, resumeAt: resumeAt)
    }

    private func load(_ source: Source, at position: Int?, resumeAt: Double = 0) {
        let id = UUID()
        itemID = id
        lyrics.cancel()
        teardownItem()
        switch source {
        case .offline(let lease): offlineLease = lease
        case .file: offlineLease = nil
        }
        index = position
        let email = current.flatMap { emailPreview(for: $0) }
        phase = .loading
        isPlaying = false
        elapsed = resumeAt
        duration = nil
        embeddedTitle = nil
        artist = nil
        seekable = false
        hasVideo = isRoutedVideo
        installCommands(for: id)
        updateVideoBackgroundPolicy()
        publishNowPlaying()
        loadTask = Task {
            do {
                guard id == itemID, !Task.isCancelled else { return }
                let url: URL
                let options: [String: Any]?
                let folderSource: (file: FileRef, spec: EngineSpec)?
                var opened: StreamSession?
                switch source {
                case .offline(let lease):
                    // No FileRef or provider context exists for this route. Even a
                    // file-backed container must not pull in referenced assets.
                    url = try lease.validatedURL()
                    options = [AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)]
                    folderSource = nil
                case .file(let file):
                    if let email {
                        url = email.url
                        options = [AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)]
                        folderSource = (file, EngineSpec(kind: "email"))
                        break
                    }
                    let spec = try model.spec(for: file.location, directory: file.directory)
                    guard spec.kind != "email" else { throw EngineFailure(code: "denied", message: "", data: nil) }
                    folderSource = (file, spec)
                    options = nil
                    if spec.kind == "local" {
                        url = URL(fileURLWithPath: spec.root, isDirectory: true).appendingPathComponent(file.name)
                    } else {
                        let stream = try await StreamSession.open(spec: spec, path: file.openPath)
                        opened = stream
                        url = stream.url
                    }
                }
                guard id == itemID, !Task.isCancelled else { await opened?.close(); return }
                session = opened
                seekable = opened?.seekable ?? true
                // An AirPlay receiver can't reach this device's loopback bridge,
                // so remote video plays here and only its audio may be routed.
                player.allowsExternalPlayback = opened == nil && email == nil
                let asset = AVURLAsset(url: url, options: options)
                let protected: Bool
                if case .offline = source { protected = try await asset.load(.hasProtectedContent) }
                else { protected = false }
                let (playable, time) = try await asset.load(.isPlayable, .duration)
                guard id == itemID, !Task.isCancelled else { return }
                guard playable && !protected else {
                    // AVFoundation can return false instead of throwing when a remote read failed.
                    await fail(NSError(domain: AVFoundationErrorDomain, code: AVError.Code.fileFormatNotRecognized.rawValue), id: id)
                    return
                }
                let visual = (try? await asset.loadTracks(withMediaCharacteristic: .visual)) ?? []
                let metadata = await SongMetadata.load(from: asset)
                guard id == itemID, !Task.isCancelled else { return }
                // AV property loading suspended above. Recheck the same lease
                // before installing the item and letting AVPlayer reopen it.
                if case .offline(let lease) = source { _ = try lease.validatedURL() }
                hasVideo = !visual.isEmpty
                if time.isNumeric, time.seconds > 0 { duration = time.seconds }
                embeddedTitle = metadata.title
                artist = metadata.artist
                let item = AVPlayerItem(asset: asset)
                observe(item, id: id)
                player.replaceCurrentItem(with: item)
                if resumeAt > 0, seekable {
                    player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600), completionHandler: { _ in })
                }
                if isRoutedVideo {
                    videoPresentation = VideoPlaybackPresentation(playback: self, itemID: id,
                        supportsPiP: hasVideo && AVPictureInPictureController.isPictureInPictureSupported())
                }
                phase = .ready
                updateVideoBackgroundPolicy()
                routeDetector.isRouteDetectionEnabled = true
                multipleRoutes = routeDetector.multipleRoutesDetected
                play()
                publishNowPlaying()
                guard let (file, spec) = folderSource else {
                    if case .offline(let lease) = source {
                        enrichOffline(asset: asset, metadata: metadata, lease: lease, id: id)
                    }
                    return
                }
                let isVideo = hasVideo
                // Decode off the playback startup path. The remote fallback
                // is only for this opened track, not other files in its folder.
                if !hasVideo || metadata.artwork != nil {
                    let webDAVFLAC = isVideo ? nil : opened.flatMap {
                        MusicArtwork.WebDAVFLAC.forPlayback(spec: spec, file: file, size: $0.size)
                    }
                    // The listing key may describe an older file than the one we opened.
                    let sizeChanged = webDAVFLAC != nil && file.size != nil && file.size != opened?.size
                    let cacheKey = isVideo || email != nil || spec.kind == "telegram" || sizeChanged ? nil : file.musicCacheKey
                    let remoteOnline: @MainActor @Sendable () -> Bool = { [weak model = self.model] in model?.offline == false }
                    enrichmentTask = Task { [weak self] in
                        let cover = await MusicArtwork.forPlayback(embedded: metadata.artwork, from: url, cacheKey: cacheKey,
                                                                  allowHeaderFallback: !isVideo && email == nil, webDAVFLAC: webDAVFLAC,
                                                                  remoteOnline: remoteOnline)
                        guard let self, !Task.isCancelled, id == self.itemID, self.phase == .ready else { return }
                        self.artwork = cover
                        self.publishNowPlaying()
                    }
                }
                // Audio only and from the open asset, never from a listed file.
                if !hasVideo && email == nil {
                    lyrics.start(asset: asset, spec: spec, name: file.name,
                                 metadata: metadata.lyricsMetadata(duration: duration), offline: model.offline)
                }
            } catch {
                await fail(error, id: id)
            }
        }
    }

    private func enrichOffline(asset: AVURLAsset, metadata: SongMetadata, lease: OfflinePlaybackLease, id: UUID) {
        let readLyrics = !isRoutedVideo && !hasVideo
        enrichmentTask = Task { [weak self] in
            // Keep the pin until in-flight reads of this asset finish, including after cancellation.
            defer { withExtendedLifetime(lease) {} }
            let cover = await MusicArtwork.forPlayback(embedded: metadata.artwork, from: asset.url, cacheKey: nil,
                                                       allowHeaderFallback: false)
            guard let self, !Task.isCancelled, id == self.itemID, self.phase == .ready else { return }
            self.artwork = cover
            self.publishNowPlaying()
            guard readLyrics else { return }
            do {
                _ = try lease.validatedURL()
            } catch {
                await self.fail(error, id: id)
                return
            }
            guard let text = await EmbeddedLyricsReader.read(from: asset),
                  !Task.isCancelled, id == self.itemID, self.phase == .ready else { return }
            self.offlineLyrics = TrackLyrics(contents: text, source: String(localized: "Song file"))
        }
    }

    private func fail(_ error: Error, id: UUID) async {
        guard id == itemID else { return }
        let failure: PlaybackFailure
        if let offlineLease {
            // A decoder/read error alone doesn't mean the snapshot is gone.
            // Let the store distinguish a missing/replaced payload from I/O errors.
            if let validationError = error as? OfflinePlaybackStoreError {
                failure = validationError == .notCached ? .cacheMissing : .read(code: "other")
            } else {
                do {
                    _ = try offlineLease.validatedURL()
                    failure = PlaybackText.failure(for: error, streamCode: nil)
                } catch {
                    failure = (error as? OfflinePlaybackStoreError) == .notCached ? .cacheMissing : .read(code: "other")
                }
            }
            if failure == .cacheMissing {
                // Retire the stale row without dropping this lease. A fresh
                // acquire must not bless a same-sized replacement at its path.
                model.offlinePlayback.remove(offlineLease.entry.id)
            }
        } else {
            var streamCode: String?
            if !(error is EngineFailure) { streamCode = await session?.stats()?.code }
            guard id == itemID else { return }
            failure = PlaybackText.failure(for: error, streamCode: streamCode)
        }
        lyrics.cancel()
        clearEnrichment()
        let wasInPiP = isContinuingInPiP
        releaseVideoPresentation()
        player.pause()
        phase = .failed(failure)
        updateVideoBackgroundPolicy()
        // There is no viewer to show a failure when the video is floating.
        if wasInPiP { close() } else { publishNowPlaying() }
    }

    private func observe(_ item: AVPlayerItem, id: UUID) {
        itemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let error = item.error ?? EngineFailure(code: "other", message: "", data: nil)
            Task { @MainActor in await self?.fail(error, id: id) }
        }
        let center = NotificationCenter.default
        itemTokens.append(center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, id == self.itemID else { return }
                // A retained video ends on this item. Don't unexpectedly play
                // another file while floating, locked or in another app.
                if self.canGoNext {
                    self.next()
                } else { self.pause() }
            }
        })
        itemTokens.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] note in
            let error = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error) ?? EngineFailure(code: "other", message: "", data: nil)
            Task { @MainActor in await self?.fail(error, id: id) }
        })
    }

    private func clearEnrichment() {
        enrichmentTask?.cancel()
        enrichmentTask = nil
        artwork = nil
        offlineLyrics = nil
    }

    private func releaseVideoPresentation() {
        let previous = videoPresentation
        videoPresentation = nil
        previous?.invalidate()
        backgroundAudioEnabled = false
        continuingThroughBuffering = false
    }

    private func teardownItem() {
        loadTask?.cancel()
        loadTask = nil
        removeCommands()
        releaseVideoPresentation()
        clearEnrichment()
        player.pause()
        player.replaceCurrentItem(with: nil)
        itemObservation = nil
        for token in itemTokens { NotificationCenter.default.removeObserver(token) }
        itemTokens = []
        if let session {
            self.session = nil
            Task { await session.close() }
        }
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: hasVideo ? .moviePlayback : .default)
        try? session.setActive(true)
    }

    // MARK: Now Playing and remote commands

    private func publishNowPlaying() {
        guard currentName != nil else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            // The file or embedded title only: never a server address or path.
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: (hasVideo ? MPNowPlayingInfoMediaType.video : .audio).rawValue,
            MPNowPlayingInfoPropertyPlaybackQueueCount: isOfflinePlayback ? 1 : queue.count,
        ]
        if let position = isOfflinePlayback ? 0 : index { info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = position }
        if let artist { info[MPMediaItemPropertyArtist] = artist }
        if let duration { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let artwork { info[MPMediaItemPropertyArtwork] = Self.nowPlayingArtwork(artwork) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// MediaPlayer asks for the image off the main thread; a handler made in
    /// this main-actor class would trap there, so it's made outside it.
    nonisolated static func nowPlayingArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }

    private func removeCommands() {
        remoteAdmission.withLock { $0 = (nil, []) }
        for (command, target) in commandTargets {
            command.isEnabled = false
            command.removeTarget(target)
        }
        commandTargets = []
    }

    private func canRunRemoteCommand(_ command: RemoteCommand) -> Bool {
        switch command {
        case .play: canStartPlayback(request: .remoteControl)
        case .pause: canPause
        case .toggle: canPause || canStartPlayback(request: .remoteControl)
        case .stop: isRoutedVideo && isActive
        case .next: canGoNext
        case .previous: canGoPrevious
        case .skipForward, .skipBackward: canSeek
        case .position: canSeek && duration != nil
        }
    }

    func remoteCommandIsEnabled(_ command: RemoteCommand, for id: UUID) -> Bool {
        remoteAdmission.withLock { $0.id == id && $0.commands.contains(command) }
    }

    private func installCommands(for id: UUID) {
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.preferredIntervals = [15]
        let admission = remoteAdmission
        for command in RemoteCommand.allCases where command != .stop || isRoutedVideo {
            let system = command.systemCommand(in: center)
            let target = system.addTarget { [weak self] event in
                let position: Double?
                if command == .position {
                    guard let time = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime, time.isFinite else {
                        return .commandFailed
                    }
                    position = time
                } else { position = nil }
                // MediaPlayer may ask off-main. Report acceptance against the
                // last published eligibility without synchronously hopping to
                // main, then revalidate on main before touching the player.
                guard admission.withLock({ $0.id == id && $0.commands.contains(command) }) else { return .commandFailed }
                Task { @MainActor in
                    _ = self?.performRemoteCommand(command, for: id, position: position)
                }
                return .success
            }
            commandTargets.append((system, target))
        }
    }

    @discardableResult
    func performRemoteCommand(_ command: RemoteCommand, for id: UUID, position: Double? = nil) -> Bool {
        guard id == itemID, canRunRemoteCommand(command) else { return false }
        switch command {
        case .play: startPlayback(request: .remoteControl)
        case .pause: pause()
        case .toggle:
            if canPause { pause() } else { startPlayback(request: .remoteControl) }
        case .stop: close()
        case .next: next()
        case .previous: previous()
        case .skipForward: skip(by: 15)
        case .skipBackward: skip(by: -15)
        case .position:
            guard let position, position.isFinite else { return false }
            seek(to: position)
        }
        return true
    }

    private func updateCommands() {
        // Queue navigation is valid even while waiting for the item or after
        // a failure; playback/seek still require a ready item.
        guard !commandTargets.isEmpty else { return }
        let enabled = Set(RemoteCommand.allCases.filter { canRunRemoteCommand($0) })
        let id = itemID
        remoteAdmission.withLock { $0 = (id, enabled) }
        let center = MPRemoteCommandCenter.shared()
        for command in RemoteCommand.allCases where command != .stop || isRoutedVideo {
            command.systemCommand(in: center).isEnabled = enabled.contains(command)
        }
    }
}
