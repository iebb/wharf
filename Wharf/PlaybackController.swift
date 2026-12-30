import AVFoundation
import AVKit
import Combine
import MediaPlayer
import os
import SwiftUI
import WharfTelegram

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
        case "playlist_changed": String(localized: "Open the current version from its folder.")
        case "playlist_unavailable": String(localized: "Try again later or choose another track.")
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
        if let streamCode, !streamCode.isEmpty, streamCode != "other" { return .read(code: streamCode) }
        // AVFoundation can wrap a transport failure as a parse error after a
        // truncated response. Only use specific causes, never guess from Wi-Fi.
        if let code = readCode(error) { return .read(code: code) }
        if streamCode == "other" { return .read(code: "other") }
        return isFormatError(error) ? .unsupported : .read(code: "other")
    }

    /// Some iOS policy denials use the same offline copy as a temporarily
    /// lost stream. Keep their existing action, even inside an AV error or
    /// when the provider also reports a network fault.
    static func permitsReopen(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let failure = error as? EngineFailure {
            return failure.code == "offline" || failure.code == "timeout"
        }
        let cause = error as NSError
        if cause.domain == NSURLErrorDomain,
           [NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff, NSURLErrorCancelled,
            NSURLErrorUserCancelledAuthentication, NSURLErrorUserAuthenticationRequired,
            NSURLErrorNoPermissionsToReadFile, NSURLErrorFileDoesNotExist].contains(cause.code) { return false }
        guard let nested = cause.userInfo[NSUnderlyingErrorKey] as? Error else { return true }
        return permitsReopen(nested)
    }

    private static func readCode(_ error: Error) -> String? {
        if let engine = error as? EngineFailure { return engine.code }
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
    @Published private(set) var isBuffering = false
    // A tick updates only views that actually displayed this position. In
    // particular, don't invalidate the whole player and the covered lyrics
    // document at every original line boundary. Poster uses AV time directly.
    @MainActor @Observable fileprivate final class Progress {
        var position: Double = 0
    }
    private let progress = Progress()
    private(set) var elapsed: Double {
        get { progress.position }
        set { progress.position = newValue }
    }
    @Published private(set) var duration: Double?
    @Published private(set) var seekable = false
    @Published private(set) var embeddedTitle: String?
    @Published private(set) var artist: String?
    private var nowPlayingArtworkScope: MusicScope?
    @Published private(set) var artwork: UIImage? {
        didSet {
            nowPlayingArtworkScope?.retire()
            nowPlayingArtworkScope = nil
            preparePosterCover()
        }
    }
    @Published private(set) var hasVideo = false
    @Published private(set) var multipleRoutes = false
    // A rapid switch away and back can be coalesced into one view update.
    private(set) var posterRateEpoch: UInt64 = 0
    @Published private(set) var rate: Float = 1

    @Published private(set) var backgroundAudioEnabled = false
    // Failure copy only, never permission. Cleared on retry, replacement or close.
    private(set) var backgroundAudioResetForRetry = false
    @Published private(set) var offlineLyrics: TrackLyrics?

    private enum Source {
        case file(FileRef)
        case offline(OfflinePlaybackLease)
        case music(VerifiedMusicLease)
    }

    // The player owns a single pin. A playlist item still has a normal queue
    // occurrence and transport; only the standalone routes exclude Up Next.
    private var activeSource: Source?
    var cachedMusic: VerifiedMusicLease? {
        guard case .music(let music) = activeSource else { return nil }
        return music
    }
    private var offlineLease: OfflinePlaybackLease? {
        if case .offline(let lease) = activeSource { return lease }
        return cachedMusic?.lease
    }
    private var recordedOfflineStart = false

    // Keep replay authorization attached to each queue entry across edits,
    // skips and retries. Other sources never acquire a history session.
    private var historyQueue: [UUID: MediaHistoryEntry] = [:]
    private var playlistQueue: [UUID: PlaylistQueueEntry] = [:]
    private var verifiedPlaylistTrack: LocalPlaylistTrack?
    // A rejected song leaves a gap, not a FileRef that can be inspected or reopened.
    private var rejectedPosition: Int?
    private var upNextStart: Int? { index.map { $0 + 1 } ?? rejectedPosition }

    func isPlaylistEntry(_ file: FileRef) -> Bool { playlistQueue[file.id] != nil }

    /// Only the saved occurrence owns these labels. A revoked or changed
    /// occurrence must not fall through to the generic filename or artwork.
    func playlistQueueLabel(for file: FileRef) -> PlaylistQueueLabel? {
        guard let entry = playlistQueue[file.id] else { return nil }
        guard entry.file == file, entry.file.matchesMusicItem(file), entry.available(in: model) else {
            return .unavailable
        }
        return PlaylistQueueLabel(title: entry.track.title, artist: entry.track.artist, duration: entry.track.duration)
    }

    /// Playlist authorization covers playback, not another read by path.
    var fileForActions: FileRef? { current.flatMap { isPlaylistEntry($0) ? nil : $0 } }

    var playlistTrack: LocalPlaylistTrack? {
        guard phase == .ready, !hasVideo, let verifiedPlaylistTrack, verifiedPlaylistTrack.isCurrent(in: model) else { return nil }
        return verifiedPlaylistTrack
    }

    /// A verified cached reference can light up its playlist row, not grant
    /// the live rendition binding required for a new Add to Playlist draft.
    var playingPlaylistTrack: LocalPlaylistTrack? {
        guard let cachedMusic, let current, let song = playlistQueue[current.id] else { return playlistTrack }
        return phase == .ready && cachedMusic.permits(song, in: model) ? song.track : nil
    }

    private var history: MediaHistoryStore?
    private var localVersion: LocalTransferVersion?

    let player = AVPlayer()
    /// Lyrics for the current audio track; cancelled whenever the track changes.
    let lyrics: LyricsCoordinator
    let readings = TrackReadings()
    // Revoked before any failure can suspend, even if phase is still .ready.
    private var readingItemID: UUID?
    let liveLyrics = LyricActivity()
    private var originalLyrics: TrackLyrics?
    private var cueBoundary: (time: Double, token: Any)?
    private var filteredCue: (boundary: Double?, words: LyricActivityFrame.Words)?
    private(set) var lyricSeekEpoch: UInt64 = 0
    // Start/end must still redraw even if a seek lands at exactly the same
    // position. The progress value alone cannot announce that transition.
    @Published private var lyricSeek: (id: UUID, previous: Double)?
    @Published private(set) var lyricsAtEnd = false
    private var lyricProtectionCheck: Task<Void, Never>?
    private var telegramPermissions: AnyCancellable?
    @Published private var mayDisplayOutside = false
    var lyricPosition: Double { lyricSeek?.previous ?? elapsed }
    var posterCanSample: Bool { lyricSeek == nil }
    private(set) var posterListenID = UUID()
    @Published private var posterDeck = LyricMVThemeDeck()
    var posterTheme: Int { posterDeck.theme }

    // Prep off the playhead. Only a bounded still is held and never written to
    // disk. Losing access to the original must also remove its derived image.
    private var posterPreparation: Task<Void, Never>?
    private(set) var posterPalette: LyricMVPalette?

    // Capture provenance before preparing the still. Embedded artwork can replace
    // the live thumbnail without changing the source of an already frozen picture.
    struct PosterPicture {
        enum Source { case artwork, telegramThumbnail(UUID) }
        let cover: PosterCover
        let source: Source

        func eligible(for item: UUID, telegramGeneration: UUID?) -> Self? {
            guard cover.key.item == item else { return nil }
            if case .telegramThumbnail(let generation) = source, generation != telegramGeneration { return nil }
            return self
        }
    }
    private var preparedPoster: PosterPicture?
    private var frozenPosterPicture: PosterPicture?
    private func eligiblePoster(_ picture: PosterPicture?) -> PosterPicture? {
        picture?.eligible(for: itemID, telegramGeneration: telegramImageGeneration)
    }
    var preparedPosterCover: PosterCover? { eligiblePoster(preparedPoster)?.cover }
    var posterPicture: UIImage? { eligiblePoster(frozenPosterPicture)?.cover.picture }

    private func preparePosterCover() {
        posterPreparation?.cancel()
        preparedPoster = nil
        guard let artwork, let cg = artwork.cgImage else {
            frozenPosterPicture = nil
            return
        }
        guard posterPalette == nil else { return }
        let source: PosterPicture.Source
        if usingTelegramThumbnail {
            guard let telegramImageGeneration else { return }
            source = .telegramThumbnail(telegramImageGeneration)
        } else {
            source = .artwork
        }
        let key = PosterCoverKey(item: itemID, artwork: artwork)
        posterPreparation = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let palette = await PosterCover.resolve(cg, orientation: artwork.imageOrientation)
            guard !Task.isCancelled, palette != .fallback,
                  let picture = await artwork.byPreparingThumbnail(ofSize: CGSize(width: 640, height: 640)),
                  !Task.isCancelled, let self, posterPalette == nil,
                  key == PosterCoverKey(item: itemID, artwork: self.artwork) else { return }
            let cover = PosterCover(key: key, palette: palette, picture: picture)
            preparedPoster = eligiblePoster(PosterPicture(cover: cover, source: source))
        }
    }

    func holdPosterPalette(_ entry: LyricMVPalette, for item: UUID, picture: UIImage? = nil) {
        guard item == itemID, posterPalette == nil else { return }
        posterPreparation?.cancel()
        posterPalette = entry
        if let picture, let prepared = eligiblePoster(preparedPoster), prepared.cover.picture === picture,
           prepared.cover.key == PosterCoverKey(item: item, artwork: artwork) {
            frozenPosterPicture = prepared
        }
        preparedPoster = nil
    }

    // Karaoke uses the reader's saved timing, not just the original cues
    // available for export. Pausing does not revoke a presentation.
    private var hasPosterTiming: Bool {
        guard phase == .ready, !hasVideo, !isRoutedVideo, !isPlayingEmail else { return false }
        if isOfflinePlayback { return offlineLyrics?.isSynced == true }
        guard case .loaded(let track) = lyrics.state else { return false }
        return track.isSynced
    }

    func presentPoster(listen: UUID) {
        guard hasPosterTiming else { return }
        posterDeck.draw(.presentation, listen: listen, activeListen: posterListenID)
    }

    func changePosterTheme(listen: UUID) {
        guard hasPosterTiming else { return }
        posterDeck.draw(.change, listen: listen, activeListen: posterListenID)
    }

    private let model: AppModel
    private var capture: PlayedMusicCapture?
    private(set) var session: StreamSession?
    private(set) var cutVerseEnergy: CutVerseEnergy?
    private(set) var itemID = UUID()
    // Preserve explicit Pause through rapid manual skips, even while the
    // previous choice is still loading. The observed rate may already be 0 at
    // a natural boundary; an end-of-item continuation is not a manual skip.
    private var transportIntent = TrackChangeIntent()
    private var playAfterManualChange: Bool {
        let status = player.timeControlStatus
        // Native AVKit Play can resume the shared player after an interruption
        // without calling play(). Only a manual skip may use that live signal.
        if phase == .ready, hasVideo, videoPresentation != nil, status == .playing, player.rate > 0 { return true }
        return transportIntent.continueAfterSkip(ready: phase == .ready, paused: status == .paused)
    }
    private(set) var videoPresentation: VideoPlaybackPresentation?
    private var scenePhase: ScenePhase = .active
    private var continuingThroughBuffering = false
    private var loadTask: Task<Void, Never>?
    private var enrichmentTask: Task<Void, Never>?
    #if DEBUG && targetEnvironment(simulator)
    var musicTestLoopbackPort: UInt16?
    var musicTestEvent: ((String) -> Void)?
    var beforeEmbeddedArtworkRead: (@MainActor () async -> Void)?
    var holdEmbeddedArtworkResult: (@MainActor () async -> Void)?
    var pendingArtworkUpdate: Task<Void, Never>? { enrichmentTask }
    var pendingLyricCheck: Task<Void, Never>? { lyricProtectionCheck }
    var holdLyricCheck: (@MainActor () async -> Void)?
    #endif
    typealias TelegramOpen = @Sendable (EngineSpec, String, TelegramBrowseSession, EngineAudioMetadata?) async throws -> StreamSession
    private let telegramOpen: TelegramOpen
    private let telegramCoverFetch: AppModel.TelegramMusicFetch
    private let telegramNetwork: MediaNetwork
    private var telegramCapture: TelegramPlayCapture?
    private var telegramLogin: TelegramBrowseSession?
    private var telegramImageGeneration: UUID?
    private var usingTelegramThumbnail = false
    private var telegramDisplayTitle: String?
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

    init(model: AppModel, lyrics: LyricsCoordinator = LyricsCoordinator(), telegramNetwork: MediaNetwork = .system,
         telegramCoverFetch: @escaping AppModel.TelegramMusicFetch = AppModel.telegramMusicFetch,
         telegramOpen: @escaping TelegramOpen = { try await StreamSession.open(spec: $0, path: $1, telegramBrowseSession: $2, expectedAudio: $3) }) {
        self.model = model
        self.lyrics = lyrics
        self.telegramNetwork = telegramNetwork
        self.telegramCoverFetch = telegramCoverFetch
        self.telegramOpen = telegramOpen
        lyrics.stateChanged = { [weak self] in self?.lyricsChanged() }
        telegramPermissions = model.telegramCache.permissionsChanged.sink { [weak self] in
            // Up Next can contain Telegram tracks even while a local song is paused.
            if let self, !self.playlistQueue.isEmpty { self.objectWillChange.send() }
            guard let self, self.telegramLogin != nil else { return }
            if self.recovery != nil && !self.mayReconnect { self.close(); return }
            if let music = self.cachedMusic, let file = self.current, let song = self.playlistQueue[file.id],
               !music.permits(song, in: self.model) { self.close(); return }
            self.updateReadings()
            guard self.phase == .ready, self.mayDisplayOutside || self.liveLyrics.showing || self.lyricProtectionCheck != nil,
                  !self.sourceAllowsLiveLyrics else { return }
            self.lyricProtectionCheck?.cancel()
            self.lyricProtectionCheck = nil
            self.mayDisplayOutside = false
            self.liveLyrics.stop()
        }
        player.automaticallyWaitsToMinimizeStalling = true
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.phase == .ready else { return }
                // A callback queued before a track switch must not carry its old time.
                self.samplePlaybackTime()
                self.sampleHistory()
            }
        }
        playerObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                // Read the current status, not a notification from a prior item.
                let status = self.player.timeControlStatus
                if status == .playing, self.phase == .ready, !self.hasVideo { self.capture?.playing() }
                if status != .playing { self.capture?.interruptRefill() }
                if status == .playing, self.phase == .ready, let id = self.offlineEntryID, !self.recordedOfflineStart {
                    self.recordedOfflineStart = true
                    self.model.offlinePlayback.markPlayed(id)
                }
                self.samplePlaybackTime()
                self.sampleHistory(checkpoint: status == .paused)
                let playing = self.phase == .ready && self.recovery == nil && status != .paused
                self.updateVideoBackgroundPolicy()
                if self.isPlaying != playing { self.isPlaying = playing }
                let waiting = playing && status == .waitingToPlayAtSpecifiedRate
                if self.isBuffering != waiting { self.isBuffering = waiting }
                // Waiting still has play intent, but the system clock must stop.
                self.publishNowPlaying()
            }
        }
        let center = NotificationCenter.default
        // Don't wait for RootView's next update: a suspended load, enrichment
        // or queued command could otherwise publish using the old account.
        tokens.append(center.addObserver(forName: .wharfMusicScopeRetired, object: nil, queue: .main) { [weak self] note in
            guard let scope = note.object as? MusicScope else { return }
            MainActor.assumeIsolated { self?.discardMusic(scope: scope) }
        })
        tokens.append(center.addObserver(forName: .wharfTelegramImagesCleared, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let frozen = self.frozenPosterPicture, frozen.eligible(for: self.itemID, telegramGeneration: nil) == nil {
                    self.objectWillChange.send()
                    self.frozenPosterPicture = nil
                }
                guard self.telegramLogin != nil else { return }
                self.telegramImageGeneration = nil
                if self.usingTelegramThumbnail {
                    self.usingTelegramThumbnail = false
                    self.artwork = nil
                    self.publishNowPlaying()
                }
            }
        })
        tokens.append(center.addObserver(forName: .wharfTelegramSessionChanged, object: nil, queue: .main) { [weak self] note in
            guard let connection = note.object as? UUID else { return }
            MainActor.assumeIsolated { self?.discardTelegramMusic(connection: connection) }
        })
        tokens.append(center.addObserver(forName: TelegramAudioRendition.invalidated, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.discardTelegramMusic() }
        })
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
    var isOfflinePlayback: Bool { index == nil && offlineLease != nil }
    var currentName: String? {
        if rejectedPosition != nil { return String(localized: "Unavailable") }
        if let current, let entry = playlistQueue[current.id], !entry.track.isCurrent(in: model) {
            return String(localized: "Unavailable")
        }
        return current?.name ?? offlineLease?.entry.name
    }
    var upNext: [FileRef] { upNextStart.map { Array(queue.dropFirst($0)) } ?? [] }
    var hasNext: Bool { upNextStart.map { $0 < queue.count } ?? false }
    var title: String {
        guard let name = currentName else { return "" }
        if let telegramDisplayTitle { return telegramDisplayTitle }
        return hasVideo || (isOfflinePlayback && isRoutedVideo)
            ? embeddedTitle ?? name
            : MusicTitle.display(metadata: embeddedTitle, filename: name)
    }
    var isActive: Bool { phase != .idle && currentName != nil }

    private func discardMusic(scope: MusicScope) {
        discardFiles { $0.musicScope === scope }
    }

    func discardFiles(at location: LocationRef) -> Bool {
        discardFiles { $0.location == location }
    }

    /// Keep the same occurrence (or the gap left by a rejected track) when
    /// an unrelated source disappears. Return true if playback was closed.
    @discardableResult
    private func discardFiles(where matches: (FileRef) -> Bool) -> Bool {
        guard let position = index ?? rejectedPosition else { return false }
        let removed = Set(queue.filter(matches).map(\.id))
        guard !removed.isEmpty else { return false }
        if let current, removed.contains(current.id) { close(); return true }
        let keptBefore = position - queue.prefix(position).count { removed.contains($0.id) }
        queue.removeAll { removed.contains($0.id) }
        if index != nil { index = keptBefore } else { rejectedPosition = keptBefore }
        updateCommands()
        publishNowPlaying()
        return false
    }

    /// The queue may contain several copies of the same rendition. Remove
    /// invalidated entries even when another provider is currently playing.
    private func discardTelegramMusic(connection: UUID? = nil) {
        if session?.openedAudio?.binding?.isCurrent() == false || recovery?.audio?.binding?.isCurrent() == false {
            close(); return
        }
        discardFiles { file in
            if let connection { return file.location == .connection(connection) }
            return file.audio?.binding?.isCurrent() == false
        }
        if let connection { playlistQueue = playlistQueue.filter { $0.value.track.connection != connection } }
    }

    /// Keep presentation separate from SongMetadata, which is also the input
    /// to optional lyric lookup. A filename is never a tag or a lookup key.
    private func presentTelegramSong(_ file: FileRef, listing: EngineAudioMetadata?, embedded: SongMetadata = SongMetadata(),
                                     extra: AudioTags = AudioTags()) {
        let active = EngineAudioMetadata(title: embedded.title, artist: embedded.artist, duration: nil, artworkKey: nil)
        let song = TelegramTrackPresentation(filename: file.name, listing: listing, active: active, extra: extra)
        telegramDisplayTitle = song.title
        embeddedTitle = song.taggedTitle
        artist = song.artist
    }

    /// Same-rendition details from ordinary playback, never a provider read.
    func musicPresentation(for file: FileRef) -> (title: String?, artist: String?, duration: Double?, artwork: UIImage?)? {
        guard phase == .ready, !hasVideo, !isRoutedVideo, let current, current.matchesMusicItem(file) else { return nil }
        if telegramLogin != nil || model.isTelegram(file.location) || file.audio?.binding != nil {
            guard let audio = session?.openedAudio, audio == file.audio,
                  telegramLogin == model.telegramBrowseSession(file.location), file.telegramSource != nil,
                  audio.matches(session: telegramLogin, directory: file.directory, handle: file.openPath) else { return nil }
        }
        return (embeddedTitle, artist, duration, artwork)
    }

    /// A visible row may finish first. Native playback art still wins.
    func useAvailableMusicCover(for file: FileRef) {
        guard artwork == nil, telegramImageGeneration == model.telegramCache.musicImageGeneration,
              musicPresentation(for: file) != nil, let audio = session?.openedAudio,
              let key = audio.artworkKey, key == audio.binding?.artworkKey,
              let cover = model.cachedTelegramMusicCover(location: file.location, path: file.openPath, artworkKey: key) else { return }
        usingTelegramThumbnail = true
        artwork = cover
        publishNowPlaying()
    }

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
    private var previousPosition: Int? { (index ?? rejectedPosition).flatMap { $0 > 0 ? $0 - 1 : nil } }
    private var canGoPrevious: Bool { mayAdvanceQueue && (canSeek || previousPosition != nil) }
    var canSeek: Bool { seekable && (phase == .ready || recovery?.duration != nil) }
    private var canPause: Bool {
        if recovery != nil || ((phase == .loading || failingItem == itemID) && remoteSong) { return transportIntent.playing }
        return phase == .ready && player.timeControlStatus != .paused
    }
    private var optedInToVideoAudio: Bool { isRoutedVideo && hasVideo && backgroundAudioEnabled }

    private func canStartPlayback(request: VideoBackgroundPlayback.StartRequest) -> Bool {
        if recovery != nil { return !transportIntent.playing }
        return phase == .ready && VideoBackgroundPlayback.mayStart(
            isVideo: isRoutedVideo, scene: scenePhase, pictureInPicture: isContinuingInPiP,
            optedIn: optedInToVideoAudio, request: request
        )
    }

    func ownsVideoPresentation(_ presentation: VideoPlaybackPresentation) -> Bool {
        videoPresentation === presentation && presentation.itemID == itemID && phase == .ready
    }

    func updateScenePhase(_ phase: ScenePhase) {
        if phase != .active, phase != scenePhase {
            telegramCapture?.stop()
            capture?.disableRefill()
            sampleHistory(checkpoint: true)
        }
        if phase == .background && scenePhase != .background {
            continuingThroughBuffering = backgroundAudioEnabled && player.timeControlStatus == .playing
        } else if phase == .active {
            continuingThroughBuffering = false
        }
        scenePhase = phase
        if phase == .active {
            model.refreshMediaHistoryIfLoaded()
            liveLyrics.reconcile()
            samplePlaybackTime()
        }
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

    private func canQueue(_ file: FileRef) -> Bool {
        guard !model.isEmail(file.location), model.acceptsMusicScope(file.musicScope, at: file.location) else { return false }
        if let audio = file.audio, audio.binding != nil || model.isTelegram(file.location) {
            return file.telegramSource != nil && audio.matches(session: model.telegramBrowseSession(file.location),
                                                               directory: file.directory, handle: file.openPath)
        }
        return true
    }

    @discardableResult
    func start(_ files: [FileRef], at start: Int) -> Bool {
        startQueue(files, at: start, replay: [:], resumeAt: 0)
    }

    @discardableResult
    func startHistory(_ entries: [MediaHistoryEntry], at index: Int, startOver: Bool) -> Bool {
        guard entries.indices.contains(index) else { return false }
        let replay = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return startQueue(entries.map(\.file), at: index, replay: replay, resumeAt: startOver ? 0 : entries[index].resumeAt ?? 0)
    }

    func startPlaylist(_ entries: [PlaylistQueueEntry], at index: Int, verified: VerifiedMusicLease? = nil) -> Bool {
        guard entries.indices.contains(index), entries[index].available(in: model),
              entries.allSatisfy({ $0.login == nil || $0.available(in: model) }) else { return false }
        if let verified {
            guard verified.permits(entries[index], in: model),
                  verified.matches(entries[index].track.cachedEntry(in: model)) else { return false }
        }
        let playlist = Dictionary(entries.map { ($0.file.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard playlist.count == entries.count else { return false }
        return startQueue(entries.map(\.file), at: index, replay: [:], resumeAt: 0, playlist: playlist, verified: verified)
    }

    private func startQueue(_ files: [FileRef], at start: Int, replay: [UUID: MediaHistoryEntry], resumeAt: Double,
                            playlist: [UUID: PlaylistQueueEntry] = [:], verified: VerifiedMusicLease? = nil) -> Bool {
        guard !files.isEmpty, files.allSatisfy({ canQueue($0) }) else { return false }
        let position = min(max(0, start), files.count - 1)
        // The editor can defer a validated selection. Don't displace another
        // player, or publish even the filename, if it expired meanwhile.
        if let row = replay[files[position].id], !model.mediaHistory.isPlayable(row) { return false }
        if stagedEmail != nil { close() }
        liveLyrics.stop()
        historyQueue = replay
        playlistQueue = playlist
        queue = files
        load(verified.map(Source.music) ?? .file(files[position]), at: position, resumeAt: resumeAt)
        return true
    }

    func startOffline(_ lease: OfflinePlaybackLease) { startStandalone(.offline(lease)) }
    func startCachedMusic(_ music: VerifiedMusicLease) { startStandalone(.music(music)) }

    private func startStandalone(_ source: Source) {
        liveLyrics.stop()
        if stagedEmail != nil { close() }
        historyQueue = [:]
        playlistQueue = [:]
        queue = []
        load(source, at: nil)
    }

    func startEmail(_ file: FileRef, preview: EmailPreviewFile) {
        close()
        stagedEmail = (file.id, preview)
        queue = [file]
        load(0)
    }

    func playNext(_ file: FileRef) {
        guard !isOfflinePlayback, stagedEmail == nil, canQueue(file) else { return }
        guard let startPosition = upNextStart else { start([file], at: 0); return }
        queue.insert(file, at: startPosition)
        updateCommands()
    }

    func addToQueue(_ file: FileRef) {
        guard !isOfflinePlayback, stagedEmail == nil, canQueue(file) else { return }
        guard upNextStart != nil else { start([file], at: 0); return }
        queue.append(file)
        updateCommands()
    }

    /// A FileRef can appear twice. Address the exact upcoming occurrence.
    func jumpUpNext(at offset: Int) {
        guard mayAdvanceQueue, let start = upNextStart, offset >= 0, offset < queue.count - start else { return }
        load(start + offset)
    }

    func jump(to file: FileRef) {
        guard mayAdvanceQueue, let position = queue.firstIndex(of: file) else { return }
        load(position)
    }

    func removeUpNext(at offsets: IndexSet) {
        guard let start = upNextStart else { return }
        let absolute = IndexSet(offsets.map { $0 + start })
        queue.remove(atOffsets: absolute)
        updateCommands()
    }

    func moveUpNext(from source: IndexSet, to destination: Int) {
        guard let start = upNextStart else { return }
        queue.move(fromOffsets: IndexSet(source.map { $0 + start }), toOffset: destination + start)
        updateCommands()
    }

    func next() {
        guard canGoNext else { return }
        _ = advance(by: 1, startPlaying: playAfterManualChange)
    }

    func previous() {
        guard canGoPrevious else { return }
        switch PreviousTrackAction.resolve(canSeek: canSeek, elapsed: elapsed, index: index ?? rejectedPosition) {
        case .restart: seek(to: 0)
        case .previous: _ = advance(by: -1, startPlaying: playAfterManualChange)
        case .disabled: break
        }
    }

    func retry() {
        guard recovery == nil, phase != .failed(.read(code: "playlist_changed")) else { return }
        if let activeSource, isOfflinePlayback {
            guard cachedMusic?.retired != true else { close(); return }
            load(activeSource, at: nil, resumeAt: elapsed, startPlaying: transportIntent.playing,
                 continuingListen: posterListenID)
        } else if let index {
            // A queued retry must reacquire and hash this exact copy. Clear,
            // eviction or revocation must never silently retry via Telegram.
            if let current, let song = playlistQueue[current.id] {
                if phase == .failed(.cacheMissing), song.track.cachedEntry(in: model) == nil { return }
                // Retry while still disconnected must not discard the current
                // occurrence (and, with it, the entire queue).
                if cachedMusic == nil, canQueue(current), song.availability(in: model) == .offline { return }
            }
            if let music = cachedMusic {
                guard let current, let song = playlistQueue[current.id], music.permits(song, in: model),
                      music.matches(song.track.cachedEntry(in: model)) else { close(); return }
            }
            // Retry is not consent to play a replacement at the same path.
            if let localVersion, let current, HistoryFile.version(current, root: model.localRoot) != localVersion {
                model.mediaHistory.reconcile()
                close()
                return
            }
            // Try Again replaces the stream, not the listen. Keep passive capture
            // without granting another download, even if nothing was saved.
            load(index, resumeAt: elapsed, startPlaying: transportIntent.playing, allowMusicRefill: false,
                 continuingListen: posterListenID)
        }
    }

    // MARK: Remote music recovery

    enum Reconnection: Equatable { case reconnecting, extended, paused, exhausted }
    @Published private(set) var reconnection: Reconnection? {
        didSet {
            guard oldValue != reconnection, let message = reconnection?.spokenWait,
                  scenePhase == .active, UIAccessibility.isVoiceOverRunning else { return }
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }

    // The window belongs to a listen, not an AVPlayerItem. Replacing the
    // stream, finishing a seek or briefly becoming ready cannot renew it.
    private struct Recovery {
        let size: Int64?
        let audio: EngineAudioMetadata?
        let duration: Double?
        var target: Double
        var deadline: ContinuousClock.Instant?
        var attempts = 0
        var waitingForPath = false
    }
    private var recovery: Recovery?
    private var delayedOpen: Task<Void, Never>?
    private var recoveryTimer: Task<Void, Never>?
    private var networkReturn: AnyCancellable?
    private var failingItem: UUID?
    private var failureQueued = false
    // An automatic reopen keeps the queue / reading / command identity. Only
    // the transport token changes. Stale AV callbacks never own the next one.
    private var transportID = UUID()
    #if DEBUG && targetEnvironment(simulator)
    var reconnectDelayOverride: Duration?
    var reconnectExtendedOverride: Duration?
    var reconnectWindowOverride: Duration?
    var reconnectSeekOverride: (@MainActor (CMTime) async -> Bool)?
    #endif

    private var loadingSong: Bool { phase == .loading && remoteSong && transportIntent.playing }
    private func rememberStream() {
        if recovery == nil {
            recovery = Recovery(size: session?.size ?? current?.size, audio: session?.openedAudio ?? current?.audio,
                                duration: duration, target: elapsed)
        }
    }
    var showsPause: Bool { recovery != nil || loadingSong ? transportIntent.playing : isPlaying }
    var canTogglePlayback: Bool { phase == .ready || reconnection != nil || loadingSong }
    private var remoteSong: Bool {
        guard case .file = activeSource, let current, case .connection = current.location,
              !isPlayingEmail, !hasVideo, ViewerRouter.route(for: current.name) == .audio else { return false }
        if telegramLogin != nil {
            // An old name or a message's generic "media" slot can point to a
            // different attachment after an edit. Only reopen a pinned document.
            guard current.telegramSource != nil, let media = try? TelegramRoute.decode(current.openPath)?.media,
                  let document = Int64(media.attachment.dropFirst("document:".count)), document != 0,
                  media.attachment == "document:\(document)" else { return false }
        }
        return true
    }

    private var mayReconnect: Bool {
        guard remoteSong, let current, canQueue(current),
              telegramLogin == model.telegramBrowseSession(current.location),
              recovery?.audio?.binding?.isCurrent() != false,
              playlistQueue[current.id]?.availability(in: model) != .unavailable else { return false }
        return true
    }

    private func cancelRecoveryTimers() {
        delayedOpen?.cancel()
        delayedOpen = nil
        recoveryTimer?.cancel()
        recoveryTimer = nil
        networkReturn = nil
    }

    private func finishRecovery() {
        cancelRecoveryTimers()
        recovery = nil
        if reconnection != nil { reconnection = nil }
    }

    // Drop the transport, not the song. Rotate the callback token *before*
    // cancelling the old open/seek. A late result cannot move the new item,
    // even if the same file occurs twice or the queue has been rearranged.
    private func parkStream() {
        guard let recovery else { return }
        phase = .loading
        isPlaying = false
        isBuffering = false
        elapsed = recovery.target
        clearReadings()
        enrichmentTask?.cancel()
        liveLyrics.stop()
        detachStream()
        updateCommands()
        publishNowPlaying()
    }

    private func pauseRecovery(exhausted: Bool = true) {
        cancelRecoveryTimers()
        recovery?.deadline = nil
        transportIntent.setPlaying(false)
        reconnection = exhausted ? .exhausted : .paused
        parkStream()
    }

    private func startRecoveryWindow(at start: ContinuousClock.Instant) {
        var limit: Duration = .seconds(60)
        var extended: Duration = .seconds(15)
        #if DEBUG && targetEnvironment(simulator)
        limit = reconnectWindowOverride ?? limit
        extended = reconnectExtendedOverride ?? extended
        #endif
        let deadline = start + limit
        recovery?.attempts = 0
        recovery?.deadline = deadline
        reconnection = .reconnecting
        // ContinuousClock includes time spent suspended. Also check immediately
        // before playing: the opener can return before this timer runs on wake.
        recoveryTimer = Task { [weak self] in
            do {
                try await Task.sleep(until: min(start + extended, deadline), clock: .continuous)
                guard self?.recovery?.deadline == deadline else { return }
                if ContinuousClock.now < deadline {
                    self?.reconnection = .extended
                    try await Task.sleep(until: deadline, clock: .continuous)
                }
                guard self?.recovery?.deadline == deadline else { return }
                self?.pauseRecovery()
            } catch { return }
        }
        networkReturn = model.$offline.removeDuplicates().dropFirst().sink { [weak self] offline in
            // Published fires in willSet. Read the latest path on the next turn.
            Task { @MainActor in
                guard let self, self.recovery?.deadline == deadline, self.phase == .loading,
                      self.recovery?.waitingForPath == true || self.delayedOpen != nil else { return }
                if offline && self.model.offline {
                    self.delayedOpen?.cancel()
                    self.delayedOpen = nil
                    self.recovery?.waitingForPath = true
                } else if !self.model.offline && self.recovery?.waitingForPath == true {
                    self.scheduleReopen(immediate: true)
                }
            }
        }
    }

    private var withinWindow: Bool {
        guard let deadline = recovery?.deadline else { return false }
        return transportIntent.playing && ContinuousClock.now < deadline
    }

    private func scheduleReopen(immediate: Bool = false) {
        guard mayReconnect else { close(); return }
        guard withinWindow, let attempt = recovery?.attempts, attempt < 7 else { pauseRecovery(); return }
        delayedOpen?.cancel()
        delayedOpen = nil
        recovery?.waitingForPath = model.offline
        guard !model.offline else { return }
        // A connected Wi-Fi path is not proof the server is reachable. Retry
        // even when there is no path change. One timer, one open at a time.
        var delay = Duration.seconds(min(1 << attempt, 15))
        #if DEBUG && targetEnvironment(simulator)
        delay = reconnectDelayOverride ?? delay
        #endif
        let id = itemID
        delayedOpen = Task { [weak self] in
            if !immediate {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard let self, !Task.isCancelled, self.itemID == id else { return }
            self.delayedOpen = nil
            guard self.mayReconnect, let file = self.current else { self.close(); return }
            guard self.withinWindow else { self.pauseRecovery(); return }
            if self.model.offline { self.recovery?.waitingForPath = true; return }
            self.recovery?.attempts += 1
            self.open(.file(file), id: id, resumeAt: self.elapsed, allowMusicRefill: false,
                      previousVersion: nil, sequential: nil, reconnecting: true)
        }
    }

    private func resumeStream(at position: Double, item: AVPlayerItem) async -> Bool {
        guard seekable, duration.map({ position < $0 }) != false else { return false }
        let target = CMTime(seconds: position, preferredTimescale: 1_000_000)
        let reached: Bool
        #if DEBUG && targetEnvironment(simulator)
        if let reconnectSeekOverride { reached = await reconnectSeekOverride(target) }
        else { reached = await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) }
        #else
        reached = await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        #endif
        let actual = item.currentTime()
        return reached && actual.isNumeric && actual.seconds > 0 && abs(actual.seconds - position) <= 0.05
    }

    // MARK: Transport

    func play() { startPlayback(request: .ordinary) }

    private func startPlayback(request: VideoBackgroundPlayback.StartRequest) {
        guard canStartPlayback(request: request) else { return }
        if recovery != nil {
            transportIntent.setPlaying(true)
            startRecoveryWindow(at: .now)
            updateCommands()
            scheduleReopen(immediate: true)
            return
        }
        if let music = cachedMusic {
            guard !music.retired || (!lyricsAtEnd && !isAtEnd) else { close(); return }
            guard (try? music.lease.validatedURL()) != nil else { close(); return }
            if isAtEnd, let index, let current, let entry = playlistQueue[current.id] {
                // Play after EOF is a fresh listen, not a resume of the pin.
                guard music.permits(entry, in: model), music.matches(entry.track.cachedEntry(in: model)) else {
                    close(); return
                }
                load(index, startPlaying: true)
                return
            }
        }
        if let current, let entry = playlistQueue[current.id] {
            if let music = cachedMusic {
                guard music.permits(entry, in: model) else { close(); return }
            } else {
                guard canQueue(current) else { close(); return }
                switch entry.availability(in: model) {
                case .available: break
                case .offline:
                    // Keep the authorized occurrence while waiting for the network.
                    // No attempt to reopen or read the provider while offline.
                    transportIntent.setPlaying(true)
                    let id = itemID
                    Task { await fail(EngineFailure(code: "offline", message: "", data: nil), id: id) }
                    return
                case .unavailable: close(); return
                }
            }
        }
        transportIntent.setPlaying(true)
        activateSession()
        // A paused video leaves the policy at `.pauses`. An explicit Lock
        // Screen Play can re-arm the opted-in item before asking AVPlayer to
        // advance. A load, restore, or ordinary Play cannot use this path.
        if VideoBackgroundPlayback.allowsRemoteResume(scene: scenePhase, optedIn: optedInToVideoAudio, request: request) {
            continuingThroughBuffering = true
            player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        }
        // Only a natural completion starts a new poster listen.
        if let replay = posterDeck.replayIfCompleted() { posterListenID = replay }
        if isAtEnd { seek(to: 0) }
        player.playImmediately(atRate: rate)
    }

    func pause() {
        telegramCapture?.interrupt()
        // A real remote open can still be waiting for its first bytes. Never
        // turn a pending cache acquisition into consent for a network open.
        if loadingSong, recovery == nil, let current, playlistQueue[current.id] == nil {
            rememberStream()
        }
        if recovery != nil {
            if transportIntent.playing { pauseRecovery(exhausted: false) }
            return
        }
        capture?.disableRefill()
        transportIntent.setPlaying(false)
        player.pause()
        sampleHistory(checkpoint: true)
        updateVideoBackgroundPolicy()
    }

    private var isAtEnd: Bool {
        // A pending seek owns the next position, even if AVPlayer still reports
        // the old EOF. A paused playhead just short of EOF is not a replay.
        guard lyricSeek == nil else { return false }
        if lyricsAtEnd && !isRoutedVideo { return true }
        guard let item = player.currentItem, item.duration.isNumeric, item.duration.seconds > 0 else { return false }
        let position = player.currentTime()
        return position.isNumeric && position >= item.duration
    }

    func togglePlayPause() {
        showsPause ? pause() : play()
    }

    func seek(to seconds: Double, exact: Bool = false) {
        guard canSeek, seconds.isFinite else { return }
        telegramCapture?.interrupt()
        capture?.interruptRefill()
        let target = max(0, min(seconds, duration ?? seconds))
        if recovery != nil {
            // A scrub changes the bookmark, not consent to play. Do not let
            // the old seek finish or renew the window while dragging.
            recovery?.target = target
            parkStream()
            if transportIntent.playing { scheduleReopen() }
            return
        }
        let request = UUID()
        // Hold the actual last sampled word, not an older published tick,
        // while the player resolves a seek. A second pending seek reuses it.
        let previous = posterTime
        lyricSeekEpoch &+= 1
        lyricSeek = (request, previous)
        // A slow seek (including an interruption during a remote seek) must
        // not keep the outgoing lyric on the Lock Screen.
        liveLyrics.clearForTransition()
        elapsed = target
        let time = CMTime(seconds: target, preferredTimescale: exact ? 1_000_000 : 600)
        let completion: @Sendable (Bool) -> Void = { [weak self] _ in
            Task { @MainActor in
                guard let self, self.lyricSeek?.id == request else { return }
                self.lyricSeek = nil
                self.lyricsAtEnd = self.duration.map { self.player.currentTime().seconds >= $0 } ?? false
                self.samplePlaybackTime(force: true)
                self.publishNowPlaying()
            }
        }
        if exact { player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: completion) }
        else { player.seek(to: time, completionHandler: completion) }
    }

    func skip(by seconds: Double) {
        seek(to: elapsed + seconds)
    }

    func setRate(_ value: Float) {
        // Even two speed changes between polls invalidate the listening span.
        if value != rate {
            posterRateEpoch &+= 1
            telegramCapture?.interrupt()
            capture?.interruptRefill()
        }
        rate = value
        player.defaultRate = value
        if transportIntent.playing && phase == .ready && player.timeControlStatus != .paused { player.rate = value }
        samplePlaybackTime(force: true)
        publishNowPlaying()
    }

    func close() {
        posterPalette = nil
        liveLyrics.stop()
        endHistory()
        historyQueue = [:]
        playlistQueue = [:]
        verifiedPlaylistTrack = nil
        localVersion = nil
        itemID = UUID()
        posterListenID = posterDeck.load(itemID: itemID)
        lyrics.cancel()
        teardownItem()
        stagedEmail = nil
        queue = []
        rejectedPosition = nil
        index = nil
        embeddedTitle = nil; artist = nil; duration = nil
        phase = .idle
        isPlaying = false
        isBuffering = false
        updateVideoBackgroundPolicy()
        routeDetector.isRouteDetectionEnabled = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Loading

    private func isAvailable(_ file: FileRef) -> Bool {
        if emailPreview(for: file) != nil { return true }
        guard canQueue(file) else { return false }
        if let row = historyQueue[file.id] { return model.mediaHistory.isPlayable(row) }
        if let entry = playlistQueue[file.id] { return entry.available(in: model) }
        return true
    }

    /// Once Play All has started a row can still disappear. Skip only on
    /// sequential navigation; an explicit tap never opens its neighbor.
    private func advance(by step: Int, startPlaying: Bool, audioOnly: Bool = false) -> Bool {
        guard var cursor = (step > 0 ? upNextStart : previousPosition) else { return false }
        while queue.indices.contains(cursor) {
            let file = queue[cursor]
            if isAvailable(file) {
                if audioOnly, ViewerRouter.route(for: file.name) != .audio { return false }
                load(.file(file), at: cursor, startPlaying: startPlaying, sequential: (step, audioOnly))
                return true
            }
            discardUnavailable(at: cursor)
            if step < 0 { cursor -= 1 }
        }
        return false
    }

    private func discardUnavailable(at position: Int) {
        guard position != index else { close(); return }
        queue.remove(at: position)
        if let active = index, position < active { index = active - 1 }
        if let gap = rejectedPosition, position < gap { rejectedPosition = gap - 1 }
        updateCommands()
        publishNowPlaying()
    }

    private func load(_ position: Int, resumeAt: Double = 0, startPlaying: Bool = true,
                      allowMusicRefill: Bool = true, continuingListen: UUID? = nil) {
        guard queue.indices.contains(position) else { return }
        let file = queue[position]
        guard isAvailable(file) else { discardUnavailable(at: position); return }
        load(.file(file), at: position, resumeAt: resumeAt, startPlaying: startPlaying,
             allowMusicRefill: allowMusicRefill, continuingListen: continuingListen)
    }

    private func load(_ source: Source, at position: Int?, resumeAt: Double = 0, startPlaying: Bool = true,
                      allowMusicRefill: Bool = true, sequential: (step: Int, audioOnly: Bool)? = nil,
                      continuingListen: UUID? = nil) {
        transportIntent.setPlaying(startPlaying)
        // Only a known, eligible outgoing song can pass on the session. Two
        // rapid skips must not bypass an unresolved, possibly untimed song.
        if liveLyrics.showing {
            if canShowLiveLyrics { liveLyrics.clearForTransition() }
            else { liveLyrics.stop() }
        }
        let previousVersion = localVersion
        endHistory()
        localVersion = nil
        let id = UUID()
        if continuingListen == nil || continuingListen != posterListenID { posterPalette = nil }
        itemID = id
        posterListenID = posterDeck.load(itemID: id, continuingListen: continuingListen)
        lyrics.cancel()
        teardownItem()
        activeSource = source
        recordedOfflineStart = false
        rejectedPosition = nil
        index = position
        telegramLogin = current.flatMap { model.telegramBrowseSession($0.location) }
        telegramImageGeneration = telegramLogin == nil ? nil : model.telegramCache.musicImageGeneration
        // Bind the preference and clear generation before opening the stream.
        // A reconnect or retry is not a new request to fill a cleared cache.
        if telegramLogin?.ownerID != nil, allowMusicRefill, scenePhase == .active,
           case .file = source, let current, current.telegramSource != nil {
            telegramCapture = TelegramPlayCapture(model: model, network: telegramNetwork)
        }
        let email = current.flatMap { emailPreview(for: $0) }
        verifiedPlaylistTrack = nil
        if case .file(let file) = source, email == nil, HistoryFile.kind(file) != nil {
            history = model.mediaHistory
            history?.begin(file, id: id)
        }
        phase = .loading
        isPlaying = false
        isBuffering = false
        elapsed = resumeAt
        duration = nil
        embeddedTitle = offlineLease?.entry.musicInfo?.title
        artist = offlineLease?.entry.musicInfo?.artist
        seekable = false
        hasVideo = isRoutedVideo
        if let file = current, let login = telegramLogin, !hasVideo, file.telegramSource != nil,
           let audio = file.audio, audio.matches(session: login, directory: file.directory, handle: file.openPath) {
            presentTelegramSong(file, listing: audio)
        }
        if hasVideo || email != nil { liveLyrics.stop() }
        installCommands(for: id)
        updateVideoBackgroundPolicy()
        publishNowPlaying()
        open(source, id: id, resumeAt: resumeAt, allowMusicRefill: allowMusicRefill,
             previousVersion: previousVersion, sequential: sequential, reconnecting: false)
    }

    private func open(_ source: Source, id: UUID, resumeAt: Double, allowMusicRefill: Bool,
                      previousVersion: LocalTransferVersion?, sequential: (step: Int, audioOnly: Bool)?,
                      reconnecting: Bool) {
        let email = current.flatMap { emailPreview(for: $0) }
        let replay = current.flatMap { historyQueue[$0.id] }
        let playlist = current.flatMap { playlistQueue[$0.id] }
        // Pin the choice, not the whole queue. A removal before the task runs
        // must never turn a cached skip into an implicit provider open.
        let candidate = offlineLease == nil ? playlist?.track.cachedEntry(in: model) : nil
        loadTask = Task {
            do {
                guard id == itemID, !Task.isCancelled else { return }
                if reconnecting {
                    guard mayReconnect else { close(); return }
                    guard withinWindow else { pauseRecovery(); return }
                    if model.offline { recovery?.waitingForPath = true; return }
                }
                if !reconnecting, case .file = source, let playlist, let hit = candidate ?? playlist.track.cachedEntry(in: model) {
                    // Up Next, automatic advance and Previous enter here. The
                    // first playlist tap was already preflighted by the viewer.
                    do {
                        let music = try await VerifiedMusicLease.acquire(hit.id, in: model, matching: hit) { self.itemID == id }
                        guard id == itemID, !Task.isCancelled else { return }
                        guard music.permits(playlist, in: model), music.matches(playlist.track.cachedEntry(in: model)) else {
                            throw OfflinePlaybackStoreError.notCached
                        }
                        activeSource = .music(music)
                    } catch {
                        guard id == itemID, !Task.isCancelled else { return }
                        // An invalid hash is an unavailable occurrence, not
                        // permission to stream or redirect an explicit tap.
                        if let sequential, let rejected = index,
                           advance(by: sequential.step, startPlaying: transportIntent.playing, audioOnly: sequential.audioOnly),
                           let selected = index {
                            // Previous may have removed missing rows before the
                            // gap. Remove this occurrence, not a repeated ID.
                            discardUnavailable(at: sequential.step > 0 ? rejected : selected + 1)
                            return
                        }
                        throw OfflinePlaybackStoreError.notCached
                    }
                }
                let url: URL
                let options: [String: Any]?
                let folderSource: (file: FileRef, spec: EngineSpec)?
                var opened: StreamSession?
                let snapshot = offlineLease
                if let lease = snapshot {
                    // Even file-backed containers must not pull in referenced
                    // assets. No provider spec, session, cover or refill here.
                    url = try lease.validatedURL()
                    options = [AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)]
                    folderSource = nil
                    if cachedMusic != nil { watchMusicRemoval(for: id) }
                } else if case .file(let file) = source, let email {
                    url = email.url
                    options = [AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)]
                    folderSource = (file, EngineSpec(kind: "email"))
                } else if case .file(let file) = source {
                    guard canQueue(file) else { close(); return }
                    if model.offline && remoteSong {
                        throw EngineFailure(code: "offline", message: "", data: nil)
                    }
                    if let playlist {
                        switch playlist.availability(in: model) {
                        case .available: break
                        case .offline: throw EngineFailure(code: "offline", message: "", data: nil)
                        case .unavailable: close(); return
                        }
                    }
                    if playlist?.login != nil, model.offline || file.telegramSource == nil {
                        throw OfflinePlaybackStoreError.notCached
                    }
                    let spec = try model.spec(for: file.location, directory: file.directory)
                    guard spec.kind != "email" else { throw EngineFailure(code: "denied", message: "", data: nil) }
                    folderSource = (file, spec)
                    if spec.kind != "telegram", file.audio?.binding != nil || telegramLogin != nil {
                        throw EngineFailure(code: "auth", message: "", data: nil)
                    }
                    if history != nil {
                        if let expected = replay?.version ?? playlist?.track.localVersion {
                            localVersion = try verifyLocal(file, expected: expected, replay: replay)
                        } else {
                            localVersion = HistoryFile.version(file, root: model.localRoot)
                            // Not being eligible for local history must not block
                            // the existing ordinary (non-history) file opener.
                            if localVersion == nil { endHistory() }
                        }
                    }
                    if localVersion != nil {
                        options = [AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)]
                    } else {
                        options = nil
                    }
                    if spec.kind == "local" {
                        url = URL(fileURLWithPath: spec.root, isDirectory: true).appendingPathComponent(file.name)
                    } else {
                        let stream: StreamSession
                        if spec.kind == "telegram" {
                            guard let login = telegramLogin, login.ownerID != nil,
                                  model.telegramBrowseSession(file.location) == login,
                                  file.audio == nil || (file.telegramSource != nil && file.audio?.matches(session: login, directory: file.directory, handle: file.openPath) == true)
                            else { throw EngineFailure(code: "auth", message: "", data: nil) }
                            do {
                                stream = try await telegramOpen(spec, file.openPath, login, file.audio)
                            } catch let error as EngineFailure where playlist != nil && error.code == "notfound" {
                                // The pinned message lookup failed before any audio was read.
                                // A transient file-reference failure during playback is different.
                                throw EngineFailure(code: "playlist_changed", message: "", data: nil)
                            }
                            if let playlist, !playlist.accepts(stream) {
                                await stream.close()
                                throw EngineFailure(code: "playlist_changed", message: "", data: nil)
                            }
                        } else {
                            if scenePhase == .active, !isRoutedVideo, transportIntent.playing {
                                capture = PlayedMusicCapture(model: model, file: file, spec: spec)
                                if !allowMusicRefill { capture?.disableRefill() }
                                #if DEBUG && targetEnvironment(simulator)
                                capture?.musicTestLoopbackPort = musicTestLoopbackPort
                                capture?.musicTestEvent = musicTestEvent
                                #endif
                            }
                            stream = try await StreamSession.open(spec: spec, path: file.openPath)
                        }
                        opened = stream
                        url = stream.url
                    }
                } else { throw OfflinePlaybackStoreError.notCached }
                guard id == itemID, !Task.isCancelled else { await opened?.close(); return }
                session = opened
                let verifiedAudio = opened?.openedAudio
                if let recovery {
                    guard mayReconnect else { close(); return }
                    guard withinWindow else { pauseRecovery(); return }
                    // The holder must still be authorized for the exact same
                    // rendition. Some file servers only supply a byte length.
                    if let size = recovery.size, opened?.size != size {
                        throw EngineFailure(code: "playlist_changed", message: "", data: nil)
                    }
                    if let audio = recovery.audio, verifiedAudio != audio { close(); return }
                }
                @MainActor func verifiedLogin() -> Bool {
                    if let cachedMusic, let playlist {
                        return telegramLogin == playlist.login && cachedMusic.permits(playlist, in: model)
                            && cachedMusic.matches(playlist.track.cachedEntry(in: model))
                    }
                    guard playlist?.track.isCurrent(in: model) != false else { return false }
                    guard let login = telegramLogin else { return verifiedAudio == nil && current?.musicScope?.isCurrent != false }
                    guard let file = current, login == model.telegramBrowseSession(file.location),
                          file.audio == nil || file.audio == verifiedAudio else { return false }
                    return verifiedAudio?.matches(session: login, directory: file.directory, handle: file.openPath) != false
                }
                guard verifiedLogin() else { close(); return }
                if telegramLogin != nil, verifiedAudio?.allowsPlaylist != true { liveLyrics.stop() }
                if let opened { capture?.attach(opened) }
                seekable = opened?.seekable ?? true
                // An AirPlay receiver can't reach this device's loopback bridge,
                // so remote video plays here and only its audio may be routed.
                player.allowsExternalPlayback = opened == nil && email == nil
                let asset = AVURLAsset(url: url, options: options)
                let protected: Bool
                if snapshot != nil { protected = try await asset.load(.hasProtectedContent) }
                else { protected = false }
                // Ordinary playback isn't contingent on history eligibility.
                // A replay, however, cannot use protected or unverifiable media.
                let unprotected: Bool
                if snapshot != nil { unprotected = !protected }
                else if history != nil || playlist != nil || verifiedAudio?.allowsPlaylist == true {
                    do { unprotected = try await asset.load(.hasProtectedContent) == false }
                    catch {
                        if playlist?.login != nil { throw error }
                        unprotected = false
                    }
                } else { unprotected = false }
                let (playable, time) = try await asset.load(.isPlayable, .duration)
                guard id == itemID, !Task.isCancelled else { return }
                guard playable && !protected else {
                    // AVFoundation can return false instead of throwing when a remote read failed.
                    await fail(NSError(domain: AVFoundationErrorDomain, code: AVError.Code.fileFormatNotRecognized.rawValue), id: id)
                    return
                }
                let visual: [AVAssetTrack]?
                do { visual = try await asset.loadTracks(withMediaCharacteristic: .visual) }
                catch {
                    if playlist?.login != nil || reconnecting { throw error }
                    visual = nil
                }
                let (metadata, picture) = await SongMetadata.prepare(from: asset)
                guard id == itemID, !Task.isCancelled else { return }
                let measureStream = opened != nil && visual?.isEmpty == true && !isRoutedVideo && email == nil
                let streamTrack = measureStream ? await CutVerseEnergy.audioTrack(in: asset) : nil
                guard id == itemID, !Task.isCancelled else { return }
                // AV property loading suspended above. Recheck the same lease
                // before installing the item and letting AVPlayer reopen it.
                _ = try snapshot?.validatedURL()
                if let localVersion, let file = folderSource?.file {
                    _ = try verifyLocal(file, expected: localVersion, replay: replay)
                    if let replay, !unprotected {
                        history?.remove(replay.id)
                        throw EngineFailure(code: "denied", message: "", data: nil)
                    }
                }
                if playlist != nil, !unprotected || visual?.isEmpty != true {
                    throw EngineFailure(code: "denied", message: "", data: nil)
                }
                if reconnecting && visual?.isEmpty != true {
                    throw EngineFailure(code: "playlist_changed", message: "", data: nil)
                }
                hasVideo = visual?.isEmpty == false
                if hasVideo { capture?.stop(); capture = nil; liveLyrics.stop() }
                else { capture?.observe(metadata, awaitingArtwork: picture != nil) }
                let assetDuration = time.isNumeric && time.seconds > 0 ? time.seconds : nil
                guard verifiedLogin() else { close(); return }
                if let original = recovery?.duration {
                    guard let assetDuration else { pauseRecovery(); return }
                    guard abs(original - assetDuration) <= 0.5 else {
                        throw EngineFailure(code: "playlist_changed", message: "", data: nil)
                    }
                }
                duration = assetDuration ?? verifiedAudio?.duration
                if let file = current, let verifiedAudio, !hasVideo, !isRoutedVideo {
                    // Files can open a route before Music lists it. Pin the just-
                    // verified rendition to this queue occurrence only, preserving
                    // its UUID and all original routing and version fields.
                    if file.audio == nil {
                        guard let index, file.id == folderSource?.file.id, file.telegramSource != nil else { close(); return }
                        queue[index] = FileRef(location: file.location, directory: file.directory, name: file.name,
                                               size: file.size, handle: file.handle, modTime: file.modTime,
                                               audio: verifiedAudio, musicScope: file.musicScope, id: file.id)
                    }
                    presentTelegramSong(file, listing: verifiedAudio, embedded: metadata)
                } else {
                    telegramDisplayTitle = nil
                    let saved = snapshot == nil ? nil : playlist?.track
                    embeddedTitle = snapshot?.entry.musicInfo?.title ?? metadata.title ?? saved?.title
                    artist = snapshot?.entry.musicInfo?.artist ?? metadata.artist ?? saved?.artist
                }
                let item = AVPlayerItem(asset: asset)
                cutVerseEnergy = streamTrack.flatMap { CutVerseEnergy(item: item, track: $0) }
                observe(item, id: id)
                player.replaceCurrentItem(with: item)
                if let capture, let opened, visual?.isEmpty == true, assetDuration != nil {
                    let streamID = opened.id
                    capture.bindRefill(asset: asset, player: player) { [weak self, weak item, weak capture] in
                        guard let self, let item, let capture, self.capture === capture, self.itemID == id,
                              self.session?.id == streamID, self.player.currentItem === item,
                              self.phase == .ready, item.status == .readyToPlay,
                              self.player.timeControlStatus == .playing, self.transportIntent.playing,
                              self.scenePhase == .active, !self.hasVideo, !self.isRoutedVideo,
                              self.lyricSeek == nil, self.current?.musicScope?.isCurrent != false,
                              !self.isOfflinePlayback else { return nil }
                        return (self.player.currentTime().seconds, Double(self.player.rate))
                    }
                } else { capture?.disableRefill() }
                if let localVersion, let file = folderSource?.file {
                    // Only a verified history tap or a retry of the very same
                    // local version can carry a timestamp across AVPlayerItems.
                    let sameVersion = (replay?.version ?? previousVersion) == localVersion
                    if resumeAt > 0, seekable, sameVersion, let duration, resumeAt < duration {
                        _ = try verifyLocal(file, expected: localVersion, replay: replay)
                        let time = CMTime(seconds: resumeAt, preferredTimescale: 600)
                        let reached = await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
                        guard id == itemID, !Task.isCancelled, phase == .loading, player.currentItem === item else { return }
                        _ = try verifyLocal(file, expected: localVersion, replay: replay)
                        elapsed = reached ? resumeAt : 0
                    } else { elapsed = 0 }
                    history?.loaded(id: id, version: localVersion, unprotected: unprotected, title: title,
                                    artist: artist, duration: duration, seekable: seekable)
                } else if reconnecting && resumeAt > 0 {
                    let restored = await resumeStream(at: resumeAt, item: item)
                    guard id == itemID, !Task.isCancelled, failingItem != id, player.currentItem === item else { return }
                    guard verifiedLogin(), mayReconnect else { close(); return }
                    if item.status == .failed {
                        await fail(item.error ?? URLError(.unknown), id: id)
                        return
                    }
                    guard restored else { pauseRecovery(); return }
                } else if resumeAt > 0, seekable, folderSource?.file.location != .local {
                    player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600), completionHandler: { _ in })
                }
                if isRoutedVideo {
                    videoPresentation = VideoPlaybackPresentation(playback: self, itemID: id,
                        supportsPiP: hasVideo && AVPictureInPictureController.isPictureInPictureSupported())
                }
                if let file = folderSource?.file, unprotected, visual?.isEmpty == true, !isRoutedVideo, email == nil {
                    if let localVersion {
                        verifiedPlaylistTrack = LocalPlaylistTrack(id: id, local: file, version: localVersion,
                                                                   title: title, artist: artist, duration: duration)
                    } else if let verifiedAudio {
                        verifiedPlaylistTrack = LocalPlaylistTrack(id: id, telegram: file, audio: verifiedAudio, model: model,
                                                                   title: title, artist: artist, duration: duration)
                    }
                }
                if reconnecting {
                    guard verifiedLogin(), mayReconnect else { close(); return }
                    guard withinWindow else { pauseRecovery(); return }
                }
                phase = .ready
                readingItemID = id
                if verifiedAudio != nil, unprotected, visual?.isEmpty == true, !isRoutedVideo {
                    model.musicMetadataPlayer = self
                    if let recording = metadataRecording, !reconnecting, verifiedAudio == recording.file.audio {
                        telegramCapture?.arm(recording, player: player) { [weak self, weak item] in
                            guard let self, let item, self.itemID == id, self.player.currentItem === item,
                                  self.phase == .ready, item.status == .readyToPlay, self.recovery == nil,
                                  self.failingItem == nil, self.scenePhase == .active, !self.isOfflinePlayback,
                                  self.transportIntent.playing, self.player.timeControlStatus == .playing,
                                  self.lyricSeek == nil, self.session?.openedAudio == recording.file.audio,
                                  self.model.musicMetadataPlayer === self else { return nil }
                            return (self.player.currentTime().seconds, Double(self.player.rate))
                        }
                    }
                }
                updateVideoBackgroundPolicy()
                routeDetector.isRouteDetectionEnabled = true
                multipleRoutes = routeDetector.multipleRoutesDetected
                if reconnecting {
                    activateSession()
                    guard withinWindow else { pauseRecovery(); return }
                    player.playImmediately(atRate: rate)
                } else if transportIntent.playing { play() }
                publishNowPlaying()
                guard let (file, spec) = folderSource else {
                    if let lease = snapshot, id == itemID {
                        enrichOffline(asset: asset, picture: picture, lease: lease, id: id, item: item)
                        if let playlist {
                            // Normal queue lyrics use the already-open asset.
                            // Offline + nonlocal forbids sidecars and lookups.
                            lyrics.start(asset: asset, spec: EngineSpec(kind: "telegram"), name: playlist.file.name,
                                         metadata: metadata.lyricsMetadata(duration: assetDuration), offline: true,
                                         cached: { [weak self, weak lease] in
                                guard let self, let lease, self.itemID == id, self.offlineLease === lease,
                                      self.cachedMusic?.retired == false else { return nil }
                                let saved = await self.model.offlinePlayback.companion(for: lease)
                                guard self.itemID == id, self.offlineLease === lease,
                                      self.cachedMusic?.retired == false else { return nil }
                                return TrackLyrics(companion: saved)
                            })
                        }
                    }
                    return
                }
                let isVideo = hasVideo
                if verifiedAudio != nil, let current { useAvailableMusicCover(for: current) }
                // Read the single lazy value only here, after the transport
                // decision. No early fallback pass or second asset open.
                if (!hasVideo || picture != nil) && (!reconnecting || artwork == nil) {
                    let webDAVFLAC = isVideo ? nil : opened.flatMap {
                        MusicArtwork.WebDAVFLAC.forPlayback(spec: spec, file: file, size: $0.size)
                    }
                    // The listing key may describe an older file than the one we opened.
                    let sizeChanged = opened != nil && (file.size == nil || file.size != opened?.size)
                    let cacheKey: String?
                    if isVideo || email != nil || spec.kind == "telegram" || sizeChanged { cacheKey = nil }
                    else if let replay { cacheKey = replay.sleeveKey }
                    else if file.location == .local || file.modTime?.isEmpty != false { cacheKey = nil }
                    else { cacheKey = file.musicCacheKey }
                    let authorized: @MainActor @Sendable () -> Bool = { [weak self] in
                        guard let self, self.acceptsArtwork(id: id, item: item), self.current?.id == file.id,
                              file.musicScope?.isCurrent != false, self.session?.openedAudio == verifiedAudio else { return false }
                        if let login = self.telegramLogin {
                            guard login == self.model.telegramBrowseSession(file.location),
                                  verifiedAudio?.matches(session: login, directory: file.directory, handle: file.openPath) != false
                            else { return false }
                        }
                        if let version = self.localVersion {
                            guard HistoryFile.version(file, root: self.model.localRoot) == version else { return false }
                            if unprotected, self.history?.hasSession(id) != true { return false }
                        }
                        return true
                    }
                    let remoteOnline: @MainActor @Sendable () -> Bool = { [weak model = self.model] in
                        authorized() && model?.offline == false
                    }
                    enrichmentTask = Task { [weak self, weak capture = self.capture] in
                        guard authorized() else { capture?.stop(); return }
                        #if DEBUG && targetEnvironment(simulator)
                        if picture != nil, let hold = self?.beforeEmbeddedArtworkRead {
                            await hold()
                            guard authorized() else { capture?.stop(); return }
                        }
                        #endif
                        let bytes = await picture?.read()
                        #if DEBUG && targetEnvironment(simulator)
                        if bytes != nil { await self?.holdEmbeddedArtworkResult?() }
                        #endif
                        guard authorized() else { capture?.stop(); return }
                        capture?.finishObservedArtwork(bytes)
                        let cover: UIImage?
                        if spec.kind == "telegram", !isVideo, let verifiedAudio, let opened {
                            let header = await TelegramEngineAdapter.shared.takeMusicHeader(stream: opened.id, matching: verifiedAudio)
                            guard authorized() else { return }
                            let details = await MusicArtwork.telegramDetails(asset: asset, filename: file.name, embedded: bytes, header: header)
                            guard let self, authorized(), let login = self.telegramLogin else { return }
                            self.presentTelegramSong(file, listing: verifiedAudio, embedded: metadata, extra: details.tags)
                            self.publishNowPlaying()
                            guard self.telegramImageGeneration == self.model.telegramCache.musicImageGeneration else { return }
                            guard let image = details.image else {
                                await self.loadOpenedTelegramCover(file: file, audio: verifiedAudio, login: login, id: id)
                                return
                            }
                            if let existing = self.artwork?.cgImage, let candidate = image.cgImage,
                               max(existing.width, existing.height) > max(candidate.width, candidate.height) { return }
                            self.usingTelegramThumbnail = false
                            cover = image
                        } else {
                            cover = await MusicArtwork.forPlayback(embedded: bytes, from: url, cacheKey: cacheKey,
                                                                   allowHeaderFallback: !isVideo && email == nil && spec.kind != "telegram" && (replay == nil || file.location == .local),
                                                                   webDAVFLAC: webDAVFLAC,
                                                                   remoteOnline: remoteOnline)
                        }
                        guard let self, authorized(),
                              self.telegramLogin == nil || self.telegramImageGeneration == self.model.telegramCache.musicImageGeneration else { return }
                        self.artwork = cover
                        if let cover, let recording = self.metadataRecording { recording.rememberCover(cover, in: self.model) }
                        self.history?.rememberCover(cover, id: id)
                        self.publishNowPlaying()
                    }
                }
                // A movie container can have only an audio track. Its video
                // viewer has no Lyrics pane and must not trigger a lookup.
                if !isRoutedVideo && !hasVideo && email == nil {
                    if reconnecting, lyrics.state != .idle {
                        // The existing result (including an in-flight lookup)
                        // belongs to this listen. Don't issue another search.
                        lyricsChanged()
                        return
                    }
                    // Inspect only a verified local song, after starting playback.
                    // Playback-only playlist entries cannot grant a new path read.
                    var sync: LyricSyncSource?
                    if let localVersion, let assetDuration, unprotected, visual?.isEmpty == true,
                       session == nil, telegramLogin == nil, fileForActions?.id == file.id {
                        sync = await LyricSyncSource.local(file, root: model.localRoot, spec: spec, version: localVersion,
                                                           asset: asset, duration: assetDuration)
                        guard !Task.isCancelled, id == itemID, phase == .ready, player.currentItem === item else { return }
                    }
                    // The pinned message does not grant permission to look up
                    // another document based on a song name.
                    var offline = replay != nil || playlist != nil || model.offline
                    #if DEBUG
                    if spec.kind == "telegram", url.isFileURL { offline = true }
                    #endif
                    lyrics.start(asset: asset, spec: spec, name: file.name,
                                 metadata: metadata.lyricsMetadata(duration: assetDuration), offline: offline, sync: sync,
                                 cached: { [weak self] in await self?.cachedOriginal(for: id) })
                }
            } catch {
                guard id == itemID, !Task.isCancelled else { return }
                if let replay, HistoryFile.version(replay.file, root: model.localRoot) != replay.version ||
                    history?.entries.contains(where: { $0.id == replay.id }) != true {
                    // The row was valid at tap time but disappeared while AV
                    // properties or a seek were pending. Discard this item too.
                    history?.remove(replay.id)
                    close()
                    return
                }
                await fail(error, id: id)
            }
        }
    }

    /// Files → Play need not have visited Music. One bounded provider cover
    /// for this open song only; this never asks the asset/stream for bytes.
    private func loadOpenedTelegramCover(file: FileRef, audio: EngineAudioMetadata, login: TelegramBrowseSession, id: UUID) async {
        @MainActor func currentSong() -> Bool {
            !Task.isCancelled && id == itemID && phase == .ready && player.currentItem?.status != .failed && artwork == nil
                && telegramImageGeneration == model.telegramCache.musicImageGeneration
                && login == model.telegramBrowseSession(file.location) && session?.openedAudio == audio
                && audio.matches(session: login, directory: file.directory, handle: file.openPath)
        }
        guard currentSong(), audio.artworkKey != nil, let path = file.telegramSource else { return }
        let item = EngineItem(name: file.name, path: path, isDir: false, size: file.size ?? 0,
                              hasSize: file.size != nil, modTime: file.modTime, audio: audio)
        guard let image = await model.telegramMusicCover(location: file.location, directory: file.directory, item: item, session: login,
                                                       network: telegramNetwork, fetch: telegramCoverFetch),
              currentSong() else { return }
        usingTelegramThumbnail = true
        artwork = image
        publishNowPlaying()
    }

    private func verifyLocal(_ file: FileRef, expected: LocalTransferVersion?, replay: MediaHistoryEntry?) throws -> LocalTransferVersion {
        guard let version = HistoryFile.version(file, root: model.localRoot), expected == nil || expected == version,
              replay.map({ row in history?.entries.contains(where: { $0.id == row.id }) == true }) ?? true else {
            if let replay { history?.remove(replay.id) }
            throw EngineFailure(code: "notfound", message: "", data: nil)
        }
        return version
    }

    func checkpointHistory() { sampleHistory(checkpoint: true) }

    private func sampleHistory(checkpoint: Bool = false, ended: Bool = false) {
        guard let history, phase == .ready, lyricSeek == nil, player.currentItem?.status == .readyToPlay else { return }
        // isPlaying includes buffering and cannot be used as proof of a play.
        let issue = history.sample(id: itemID, status: player.timeControlStatus, elapsed: player.currentTime().seconds,
                                   checkpoint: checkpoint, ended: ended)
        if issue == nil, !hasVideo { history.rememberCover(artwork, id: itemID) }
        if issue != nil, let current, historyQueue[current.id] != nil || playlistQueue[current.id] != nil {
            // A replacement at AVPlayer's final reopen must not keep playing
            // under the previous item's metadata. Don't close a newer item.
            let id = itemID
            player.pause()
            Task { [weak self] in if self?.itemID == id { self?.close() } }
        }
    }

    private func endHistory() {
        sampleHistory(checkpoint: true)
        history?.end(itemID)
        history = nil
    }

    private func acceptsArtwork(id: UUID, item: AVPlayerItem) -> Bool {
        !Task.isCancelled && id == itemID && phase == .ready && player.currentItem === item && item.status != .failed
    }

    private func enrichOffline(asset: AVURLAsset, picture: SongMetadata.EmbeddedArtwork?, lease: OfflinePlaybackLease,
                               id: UUID, item: AVPlayerItem) {
        let readLyrics = isOfflinePlayback && !isRoutedVideo && !hasVideo
        enrichmentTask = Task { [weak self] in
            // Keep the pin until in-flight reads of this asset finish, including after cancellation.
            defer { withExtendedLifetime(lease) {} }
            guard self?.acceptsArtwork(id: id, item: item) == true else { return }
            let bytes = await picture?.read()
            guard self?.acceptsArtwork(id: id, item: item) == true else { return }
            let saved = await self?.model.offlinePlayback.companion(for: lease)
            guard self?.acceptsArtwork(id: id, item: item) == true else { return }
            var cover: UIImage?
            for data in [saved?.cover, bytes, lease.entry.musicInfo?.thumbnail].compactMap({ $0 }) {
                cover = await MusicArtwork.forPlayback(embedded: data, from: asset.url, cacheKey: nil, allowHeaderFallback: false)
                if cover != nil || Task.isCancelled { break }
            }
            guard let self, self.acceptsArtwork(id: id, item: item), self.offlineLease === lease else { return }
            do {
                _ = try lease.validatedURL()
            } catch {
                await self.fail(error, id: id)
                return
            }
            // Clear retires metadata immediately even when audio is still pinned.
            guard self.model.offlinePlayback.entries.contains(where: { $0.id == lease.id }) else { return }
            self.artwork = cover
            self.publishNowPlaying()
            guard readLyrics else { return }
            let text = await EmbeddedLyricsReader.read(from: asset)
            guard self.acceptsArtwork(id: id, item: item), self.offlineLease === lease,
                  self.model.offlinePlayback.entries.contains(where: { $0.id == lease.id }),
                  (try? lease.validatedURL()) != nil else { return }
            self.offlineLyrics = text.map { TrackLyrics(contents: $0, source: String(localized: "Song file")) }
                ?? TrackLyrics(companion: saved)
            self.lyricsChanged()
        }
    }

    func retireCachedMetadata(for id: UUID) {
        guard offlineEntryID == id else { return }
        if !isOfflinePlayback { lyrics.cancel() }
        clearEnrichment()
        lyricsChanged()
        liveLyrics.stop()
        publishNowPlaying()
    }

    private var metadataRecording: TelegramMusicSave? {
        guard model.musicMetadataPlayer === self, !isOfflinePlayback, phase == .ready,
              !isRoutedVideo, !hasVideo, sourceAllowsLiveLyrics, let current else { return nil }
        return TelegramMusicSave(file: current, in: model)
    }

    // The only pre-export handoff is this live player. Match the verified
    // occurrence and rendition, not the title or even identical audio bytes.
    func originalForCache(_ file: FileRef) -> SyncedLyricsStore.Original? {
        guard let recording = metadataRecording, recording.file.matchesMusicItem(file),
              case .loaded(let value) = lyrics.state, !value.lines.isEmpty,
              value.original.source != .embedded else { return nil }
        return value.original
    }

    private func rememberAvailableLyrics() {
        guard let recording = metadataRecording, let entry = recording.existingRecording(in: model),
              let original = originalForCache(recording.file) else { return }
        let trackID = itemID
        Task { [weak self] in
            guard let self, self.itemID == trackID,
                  self.originalForCache(recording.file) == original,
                  recording.existingRecording(in: self.model)?.id == entry.id else { return }
            await self.model.offlinePlayback.mergeCompanion(.init(cover: nil, lyrics: original.text, source: original.source), into: entry)
        }
    }

    private func cachedOriginal(for trackID: UUID) async -> TrackLyrics? {
        guard trackID == itemID, let recording = metadataRecording,
              let entry = recording.existingRecording(in: model),
              let lease = try? model.offlinePlayback.acquire(entry.id) else { return nil }
        defer { lease.release() }
        guard let data = await model.offlinePlayback.companion(for: lease),
              trackID == itemID, metadataRecording?.existingRecording(in: model)?.id == entry.id else { return nil }
        return TrackLyrics(companion: data)
    }

    private func fail(_ error: Error, id: UUID) async {
        guard id == itemID, failingItem != id, phase == .loading || phase == .ready else { return }
        // AV status, failed-to-end and an asset/seek completion can all report
        // the same loss. Only the first owns the stats read and the transition.
        failingItem = id
        let started = ContinuousClock.now
        let transport = transportID
        if remoteSong {
            let sample = player.currentTime()
            if recovery == nil, phase == .ready, lyricSeek == nil, sample.isNumeric, sample.seconds > 0 {
                elapsed = sample.seconds
            }
            player.pause()
        }
        capture?.stop()
        capture = nil
        // A failed session can suspend while fetching its error code.
        clearReadings()
        enrichmentTask?.cancel()
        endHistory()
        liveLyrics.stop()
        resetCueObservation()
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
        } else if error as? OfflinePlaybackStoreError == .notCached {
            failure = .cacheMissing
        } else {
            var streamCode: String?
            if !(error is EngineFailure) { streamCode = await session?.stats()?.code }
            guard id == itemID, transport == transportID else { return }
            let cause = PlaybackText.failure(for: error, streamCode: streamCode)
            if remoteSong, PlaybackText.permitsReopen(error),
               cause == .read(code: "offline") || cause == .read(code: "timeout") {
                rememberStream()
                guard mayReconnect else { close(); return }
                guard transportIntent.playing else { pauseRecovery(exhausted: false); return }
                if recovery?.deadline == nil { startRecoveryWindow(at: started) }
                parkStream()
                scheduleReopen()
                return
            }
            if case .read(let code) = cause, ["auth", "protected", "denied", "playlist_changed"].contains(code),
               let file = current, let entry = playlistQueue[file.id], entry.login != nil, let position = index {
                let entireLogin = code == "auth"
                model.localPlaylists.hide(entry, session: entireLogin)
                guard id == itemID else { return }
                // A rejected login invalidates every occurrence, including
                // earlier songs and files appended from the same source.
                itemID = UUID()
                posterListenID = posterDeck.load(itemID: itemID)
                teardownItem()
                verifiedPlaylistTrack = nil
                embeddedTitle = nil; artist = nil; duration = nil; elapsed = 0
                rejectedPosition = position
                index = nil
                discardFiles { candidate in
                    if let queued = playlistQueue[candidate.id], queued.login != nil,
                       !queued.track.isCurrent(in: model) { return true }
                    guard candidate.location == file.location else { return false }
                    return entireLogin || (candidate.directory == file.directory && candidate.openPath == file.openPath)
                }
                installCommands(for: itemID)
                failure = .read(code: code == "playlist_changed" ? code : "playlist_unavailable")
            } else {
                failure = cause
            }
        }
        finishRecovery()
        lyrics.cancel()
        clearEnrichment()
        let closeForPiP = videoPresentation?.shouldCloseOnPlaybackFailure == true
        if backgroundAudioEnabled, case .read = failure { backgroundAudioResetForRetry = true }
        releaseVideoPresentation()
        player.pause()
        phase = .failed(failure)
        updateVideoBackgroundPolicy()
        if closeForPiP || cachedMusic?.retired == true { close() } else { publishNowPlaying() }
    }

    private func observe(_ item: AVPlayerItem, id: UUID) {
        let transport = transportID
        itemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let error = item.error ?? URLError(.unknown)
            Task { @MainActor in
                guard self?.transportID == transport else { return }
                await self?.fail(error, id: id)
            }
        }
        let center = NotificationCenter.default
        itemTokens.append(center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, id == self.itemID, self.transportID == transport, self.failingItem != id,
                      !self.failureQueued, self.player.currentItem?.status != .failed, self.phase == .ready else { return }
                self.sampleHistory(ended: true)
                // The system pauses at EOF. Preserve the user's intent, but
                // don't advance from (or into) a movie or a paused item.
                if !self.isRoutedVideo, !self.hasVideo, self.canGoNext, self.transportIntent.playing,
                   self.advance(by: 1, startPlaying: true, audioOnly: true) {
                    return
                } else {
                    if self.cachedMusic?.retired == true { self.close(); return }
                    self.liveLyrics.stop()
                    self.lyricsAtEnd = true
                    self.posterDeck.didPlayToEnd()
                    self.samplePlaybackTime()
                    self.pause()
                }
            }
        })
        itemTokens.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] note in
            let error = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)
                ?? (note.object as? AVPlayerItem)?.error ?? URLError(.unknown)
            MainActor.assumeIsolated {
                guard let self, self.transportID == transport, !self.failureQueued else { return }
                // Suppress a same-turn EOF before the async stats check starts.
                self.failureQueued = true
                Task { @MainActor [weak self] in
                    guard self?.transportID == transport else { return }
                    await self?.fail(error, id: id)
                }
            }
        })
    }

    private func clearEnrichment() {
        clearReadings()
        if model.musicMetadataPlayer === self { model.musicMetadataPlayer = nil }
        enrichmentTask?.cancel()
        enrichmentTask = nil
        usingTelegramThumbnail = false
        telegramImageGeneration = nil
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
        if telegramLogin != nil {
            telegramDisplayTitle = nil
            embeddedTitle = nil
            artist = nil
        }
        telegramLogin = nil
        finishRecovery()
        removeCommands()
        backgroundAudioResetForRetry = false
        releaseVideoPresentation()
        clearEnrichment()
        activeSource = nil
        detachStream()
    }

    private func detachStream() {
        telegramCapture?.stop()
        telegramCapture = nil
        transportID = UUID()
        failingItem = nil
        failureQueued = false
        capture?.stop()
        capture = nil
        resetCueObservation()
        lyricSeek = nil
        lyricsAtEnd = false
        liveLyrics.issue = nil
        loadTask?.cancel()
        loadTask = nil
        player.pause()
        player.currentItem?.cancelPendingSeeks()
        cutVerseEnergy?.setActive(false)
        cutVerseEnergy = nil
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
        guard rejectedPosition == nil, currentName != nil, current?.musicScope?.isCurrent != false, current?.audio?.binding?.isCurrent() != false,
              session?.openedAudio?.binding?.isCurrent() != false,
              telegramLogin == nil || current.flatMap({ model.telegramBrowseSession($0.location) }) == telegramLogin else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            // The displayed song title only: never a server address or path.
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: recovery == nil && player.timeControlStatus == .playing ? Double(player.rate) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: (hasVideo ? MPNowPlayingInfoMediaType.video : .audio).rawValue,
            MPNowPlayingInfoPropertyPlaybackQueueCount: isOfflinePlayback ? 1 : queue.count,
        ]
        if let position = isOfflinePlayback ? 0 : index { info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = position }
        if let artist { info[MPMediaItemPropertyArtist] = artist }
        if let duration { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let image = artworkForNowPlaying() { info[MPMediaItemPropertyArtwork] = image }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func artworkForNowPlaying() -> MPMediaItemArtwork? {
        guard let artwork else { return nil }
        // Offline playback has no FileRef. Its cover follows the active play,
        // not the cache row. Replacement and teardown retire all callbacks.
        if nowPlayingArtworkScope == nil, telegramLogin != nil || isOfflinePlayback {
            nowPlayingArtworkScope = MusicScope()
        }
        return Self.nowPlayingArtwork(artwork, scope: nowPlayingArtworkScope ?? current?.musicScope,
                                      binding: session?.openedAudio?.binding ?? recovery?.audio?.binding)
    }

    /// MediaPlayer asks for the image off the main thread; a handler made in
    /// this main-actor class would trap there, so it's made outside it.
    nonisolated static func nowPlayingArtwork(_ image: UIImage, scope: MusicScope? = nil,
                                             binding: TelegramMusicBinding? = nil) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in
            scope?.isCurrent == false || binding?.isCurrent() == false ? UIImage() : image
        }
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
        // Queue navigation stays available while waiting. A recovering song
        // has explicit transport intent independent of AVPlayer readiness.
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

// MARK: - The same media clock for the artwork, reader and optional activity

extension PlaybackController {
    /// Cover and Live Lyrics use original cues, never the reader's generated timings.
    var timedLyrics: TrackLyrics? {
        guard phase == .ready || recovery != nil, !hasVideo, !isRoutedVideo, !isPlayingEmail else { return nil }
        let track = isOfflinePlayback ? offlineLyrics : originalLyrics
        return track?.isSynced == true ? track : nil
    }

    // DRM clearance is necessary but not sufficient. Only streamOpen can
    // grant message/chat permission; listing data can never substitute for it.
    private var sourceAllowsLiveLyrics: Bool {
        guard let file = current else { return isOfflinePlayback }
        guard let login = telegramLogin else {
            return !model.isTelegram(file.location) && file.audio?.binding == nil && session?.openedAudio == nil
        }
        guard login.ownerID != nil, login == model.telegramBrowseSession(file.location),
              let audio = session?.openedAudio, audio.allowsPlaylist, file.audio == audio,
              file.audio?.binding?.isCurrent() == true, file.musicScope?.isCurrent != false,
              audio.matches(session: login, directory: file.directory, handle: file.openPath),
              file.telegramSource != nil, let media = try? TelegramRoute.decode(file.openPath)?.media,
              media.attachment.hasPrefix("document:") else { return false }
        return model.telegramCachedChat(file.location, path: file.directory)?.isProtected != true
    }

    var canShowLiveLyrics: Bool {
        guard mayDisplayOutside, !lyricsAtEnd, let track = timedLyrics, sourceAllowsLiveLyrics else { return false }
        return LyricExcerpt(lyrics: track, elapsed: lyricPosition) != nil
    }

    func startLiveLyrics(for id: UUID) {
        guard itemID == id else { liveLyrics.issue = .changed; return }
        guard sourceAllowsLiveLyrics else { liveLyrics.stop(); liveLyrics.issue = .unavailable; return }
        guard !lyricsAtEnd else { liveLyrics.issue = .ended; return }
        guard scenePhase == .active, UIApplication.shared.applicationState == .active,
              lyricSeek == nil else { liveLyrics.issue = .unavailable; return }
        let time = player.currentTime().seconds
        guard canShowLiveLyrics, let track = timedLyrics, let cue = LyricExcerpt(lyrics: track, elapsed: time) else {
            liveLyrics.issue = .untimed
            return
        }
        liveLyrics.start(frame(cue, at: time))
    }

    private func frame(_ cue: LyricExcerpt, at time: Double) -> LyricActivityFrame {
        let status = player.timeControlStatus
        // The next boundary identifies an interval inside this set of lyrics.
        // Do not rescan the same Unicode text on every periodic callback.
        if filteredCue == nil || filteredCue?.boundary != cue.nextBoundary {
            filteredCue = (cue.nextBoundary, .init(cue))
        }
        return .make(cue, at: time, duration: duration, rate: status == .playing ? Double(player.rate) : 0,
                     paused: status == .paused, filtered: filteredCue?.words)
    }

    private func clearReadings() {
        readingItemID = nil
        readings.reset()
    }

    /// Only the current player item may supply text. Standalone cache reads
    /// use offlineLyrics; a cached *queue* item still uses the coordinator.
    /// Neither timedLyrics nor asOriginal carries the full word evidence.
    private func updateReadings() {
        guard readingItemID == itemID, phase == .ready, !hasVideo, !isRoutedVideo, !isPlayingEmail,
              let item = player.currentItem, item.status != .failed, current?.musicScope?.isCurrent != false,
              cachedMusic?.retired != true else {
            readings.reset()
            return
        }
        if isOfflinePlayback {
            readings.update(itemID: itemID, lyrics: offlineLyrics)
        } else if case .loaded(let value) = lyrics.state {
            let allowed: Bool
            if let music = cachedMusic {
                // A verified queue lease replaces the live rendition binding.
                let song = current.flatMap { playlistQueue[$0.id] }
                allowed = song.map { music.permits($0, in: model) } ?? false
            } else {
                allowed = sourceAllowsLiveLyrics
            }
            readings.update(itemID: itemID, lyrics: allowed ? value : nil)
        } else {
            readings.reset()
        }
    }

    private func lyricsChanged() {
        updateReadings()
        resetCueObservation()
        // Rebuild the original cue index once, not at every clock sample.
        if case .loaded(let value) = lyrics.state {
            originalLyrics = value.asOriginal
            rememberAvailableLyrics()
        } else { originalLyrics = nil }
        guard let track = timedLyrics, LyricExcerpt(lyrics: track, elapsed: lyricPosition) != nil,
              let asset = player.currentItem?.asset else {
            switch lyrics.state {
            case .idle: break // load, close and failure clear synchronously at their source
            case .loading: liveLyrics.clearForTransition()
            default: liveLyrics.stop()
            }
            return
        }
        samplePlaybackTime()
        guard sourceAllowsLiveLyrics else { liveLyrics.stop(); return }
        // Query only the currently open AVAsset. Never reopen the source or
        // perform a second lookup. Unknown protection fails closed for export.
        let id = itemID
        let offline = isOfflinePlayback // the lease was already checked before playback
        lyricProtectionCheck = Task { [weak self] in
            let allowed: Bool
            if offline { allowed = true }
            else { allowed = (try? await asset.load(.hasProtectedContent)) == false }
            #if DEBUG && targetEnvironment(simulator)
            await self?.holdLyricCheck?()
            #endif
            guard !Task.isCancelled, let self, self.itemID == id, self.phase == .ready else { return }
            guard allowed, self.player.currentItem?.asset === asset, self.sourceAllowsLiveLyrics else {
                self.liveLyrics.stop()
                return
            }
            self.mayDisplayOutside = true
            self.samplePlaybackTime()
        }
    }

    private func resetCueObservation() {
        filteredCue = nil
        lyricProtectionCheck?.cancel()
        lyricProtectionCheck = nil
        mayDisplayOutside = false
        armBoundary(nil)
    }

    private func samplePlaybackTime(force: Bool = false) {
        guard phase == .ready, failingItem != itemID else { return }
        if let recovery {
            guard withinWindow else { pauseRecovery(); return }
            let position = player.currentTime()
            guard player.timeControlStatus == .playing, position.isNumeric,
                  position.seconds > recovery.target + 0.05 else { return }
            finishRecovery()
            isPlaying = true
            isBuffering = false
            updateCommands()
            publishNowPlaying()
        }
        if liveLyrics.showing, !sourceAllowsLiveLyrics { liveLyrics.stop() }
        guard lyricSeek == nil else { return }
        let time = player.currentTime()
        guard time.isNumeric else { return }
        elapsed = time.seconds
        guard !lyricsAtEnd, let track = timedLyrics, let cue = LyricExcerpt(lyrics: track, elapsed: elapsed) else {
            armBoundary(nil)
            if lyricsAtEnd { liveLyrics.stop() }
            return
        }
        armBoundary(cue.nextBoundary)
        if liveLyrics.showing, mayDisplayOutside {
            liveLyrics.display(frame(cue, at: elapsed), force: force) { [weak self, id = itemID] in
                guard let self, self.itemID == id, self.lyricSeek == nil else { return false }
                return self.canShowLiveLyrics
            }
        }
    }

    private func armBoundary(_ target: Double?) {
        guard target != cueBoundary?.time else { return }
        if let old = cueBoundary { player.removeTimeObserver(old.token); cueBoundary = nil }
        guard let target, target.isFinite, target > elapsed, target < 86_400 * 7 else { return }
        let id = itemID
        let mark = CMTime(seconds: target, preferredTimescale: 1_000_000)
        let token = player.addBoundaryTimeObserver(forTimes: [NSValue(time: mark)], queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.itemID == id, self.cueBoundary?.time == target else { return }
                // An old callback cannot advance a paused or just-seeked song.
                self.samplePlaybackTime()
            }
        }
        cueBoundary = (target, token)
    }
}
