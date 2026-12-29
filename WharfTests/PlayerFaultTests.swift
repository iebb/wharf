#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import Foundation
import SwiftUI
import Synchronization
import Testing
import WharfTelegram
@testable import Wharf

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct PlayerFaultTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let suite = UUID().uuidString
    private final class Counts: Sendable {
        let lookups = Mutex(0)
        let opens = Mutex(0)
    }
    private let counts = Counts()

    private func makePlayer(_ model: AppModel, open: @escaping PlaybackController.TelegramOpen = { _, _, _, _ in
        Issue.record("Unexpected stream open")
        throw CancellationError()
    }) throws -> PlaybackController {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let preferences = LyricsPreferences(defaults: defaults)
        preferences.confirmEnable(preferences.snapshot)
        try #require(preferences.lookUpOnline && !model.offline)
        let provider = LRCLIBProvider(startRequest: { [counts] _, finish in
            counts.lookups.withLock { $0 += 1 }
            finish(.failure(CancellationError()))
            return {}
        })
        let lyrics = LyricsCoordinator(preferences: preferences, provider: provider)
        let player = PlaybackController(model: model, lyrics: lyrics, telegramNetwork: .metered,
                                        telegramCoverFetch: { _, _, _, _, _ in nil }, telegramOpen: open)
        player.player.isMuted = true
        return player
    }

    private func clean() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition())
    }

    private func file(_ name: String) -> FileRef {
        FileRef(location: .local, directory: "", name: name, size: nil)
    }

    @Test func corruptItemHidesQueueShortcutAndExplainsCloseUntilSkipRecovers() async throws {
        defer { clean() }
        let model = AppModel(isolatedRoot: root)
        let player = try makePlayer(model)
        defer { if player.phase != .idle { player.close() } }
        let broken = file("Broken.m4a"), good = file("Good.m4a"), last = file("Good.m4a")
        try Data(repeating: 0, count: 64).write(to: model.localRoot.appending(path: broken.name))
        try await DebugMediaFixtures.writeAudio(to: model.localRoot.appending(path: good.name), seconds: 10, frequency: 220, tags: [])
        try #require(player.start([broken, good, last], at: 0))
        #expect(player.playerSections.contains(.queue))
        try await until { player.phase != .loading }
        guard case .failed = player.phase else { Issue.record("Expected corrupt fixture to fail"); return }
        #expect(player.playerSections == [.cover])
        #expect(player.playerStateLabel == "Can’t Play")
        #expect(player.failureCloseNotice == Text("Closing the player clears Up Next."))
        #expect(player.upNext == [good, last])
        player.next()
        try await until { player.phase != .loading }
        #expect(player.phase == .ready && player.current == good && player.upNext == [last])
        #expect(player.playerSections.contains(.queue) && player.playerStateLabel != "Can’t Play")
        player.close()
        #expect(player.queue.isEmpty && player.failureCloseNotice == nil)
        #expect(player.playerStateLabel == nil)
        await model.mediaHistory.waitForPersistence()
    }

    @Test func narrowMultiHourWaitGetsItsOwnLineAtAccessibilitySize() {
        let stalled = NowPlayingStatus(phase: .ready, buffering: true)
        #expect(stalled.wait == "Buffering…")
        func height(width: CGFloat, wait: String?) -> CGFloat {
            let row = PlaybackTimeRow(elapsed: 45_000, total: 90_000, wait: wait, karaoke: false)
                .dynamicTypeSize(.accessibility5)
                .fixedSize(horizontal: false, vertical: true)
            let host = UIHostingController(rootView: row)
            return host.sizeThatFits(in: CGSize(width: width, height: 800)).height
        }
        let single = height(width: 720, wait: nil)
        #expect(single > 0 && height(width: 720, wait: stalled.wait) == single)
        let narrow = height(width: 222, wait: nil)
        #expect(narrow > single)
        #expect(height(width: 222, wait: stalled.wait) >= narrow + single - 1)
    }

    @Test func nearEndResumeRespectsAnOutstandingSeekAndTrueReplay() async throws {
        defer { clean() }
        let model = AppModel(isolatedRoot: root)
        let player = try makePlayer(model)
        defer { if player.phase != .idle { player.close() } }
        let item = file("Ten.m4a")
        try await DebugMediaFixtures.writeAudio(to: model.localRoot.appending(path: item.name), seconds: 10, frequency: 220, tags: [])
        try #require(player.start([item], at: 0))
        player.pause()
        try await until { player.phase == .ready && player.player.currentItem?.status == .readyToPlay }
        let duration = try #require(player.duration)
        try #require(abs(duration - 10) < 0.1)
        player.seek(to: 9.85, exact: true)
        try await until { player.posterCanSample }
        try #require(!player.lyricsAtEnd && abs(player.elapsed - 9.85) < 0.01)
        let listen = player.posterListenID
        player.play()
        // Inspect synchronously: an unwanted second seek resets elapsed immediately.
        #expect(player.posterCanSample && player.elapsed > 9.8 && player.posterListenID == listen)
        let avItem = try #require(player.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: avItem)
        try #require(player.lyricsAtEnd)
        player.seek(to: 4, exact: true)
        player.play()
        #expect(!player.posterCanSample && player.elapsed == 4)
        try await until { player.posterCanSample && !player.lyricsAtEnd }
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: avItem)
        try #require(player.lyricsAtEnd)
        player.play()
        #expect(player.elapsed == 0 && !player.posterCanSample)
        try await until { player.posterCanSample && !player.lyricsAtEnd }
        let next = file(item.name)
        player.addToQueue(next)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: avItem)
        #expect(player.current == next && player.upNext.isEmpty)
        player.close()
        await model.mediaHistory.waitForPersistence()
    }

    @Test func videoRouteWithTaggedAudioButNoVisualTrackDoesNotStartLyrics() async throws {
        defer { clean() }
        let model = AppModel(isolatedRoot: root)
        let player = try makePlayer(model)
        defer { if player.phase != .idle { player.close() } }
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = "Fixture" as NSString
        let source = root.appending(path: "Fixture.m4a")
        try await DebugMediaFixtures.writeAudio(to: source, seconds: 10, frequency: 220, tags: [title])
        let movie = file("Fixture.mp4")
        try FileManager.default.moveItem(at: source, to: model.localRoot.appending(path: movie.name))
        try #require(player.start([movie], at: 0))
        player.pause()
        try await until { player.phase != .loading && player.lyrics.state != .loading }
        try #require(player.phase == .ready && player.isRoutedVideo && !player.hasVideo)
        #expect(player.embeddedTitle == "Fixture" && player.lyrics.state == .idle)
        #expect(counts.lookups.withLock { $0 } == 0)
        player.close()
        await model.mediaHistory.waitForPersistence()
    }

    @Test(arguments: [false, true])
    func emptyMarkerDoesNotHideLocalWordsOrStartLookup(embedded: Bool) async throws {
        defer { clean() }
        let model = AppModel(isolatedRoot: root)
        let player = try makePlayer(model)
        defer { player.lyrics.cancel() }
        let source = model.localRoot.appending(path: "Fixture.m4a")
        let text = "[00:01.00]\nPlain words"
        let words = AVMutableMetadataItem()
        words.identifier = .iTunesMetadataLyrics
        words.value = text as NSString
        try await DebugMediaFixtures.writeAudio(to: source, seconds: 2, frequency: 220, tags: embedded ? [words] : [])
        if !embedded { try Data(text.utf8).write(to: model.localRoot.appending(path: "Fixture.lrc")) }
        player.lyrics.start(asset: AVURLAsset(url: source), spec: EngineSpec(kind: "local", root: model.localRoot.path),
                            name: source.lastPathComponent,
                            metadata: LyricsMetadata(title: "Fixture", artist: "Sample", album: "", duration: 2))
        try await until { player.lyrics.state != .loading }
        #expect(counts.lookups.withLock { $0 } == 0)
        guard case .loaded(let document) = player.lyrics.state else { Issue.record("Expected local words"); return }
        #expect(document.original.text == text && document.lines.map(\.text) == ["Plain words"])
        #expect(!document.isSynced && document.lines.first?.time == nil)
    }

    private var opens: Int { counts.opens.withLock { $0 } }
    private let retryDelay = Duration.milliseconds(50)

    // The remote and local entries both play the same muted, generated file.
    private func withPlaylist(
        nonseekableOn: Int? = nil,
        withWords: Bool = false,
        onOpen: @escaping @MainActor @Sendable (Int) async throws -> Void = { _ in },
        _ check: @MainActor (PlaybackController, AppModel, PlaylistQueueEntry) async throws -> Void
    ) async throws {
        defer { clean() }
        let model = AppModel(isolatedRoot: root)
        let connection = UUID()
        model.connections = [Connection(id: connection, name: "Fixture", service: .telegram, address: "", port: nil,
                                        user: "101", share: "", startFolder: "", guest: false, usesPrivateKey: false,
                                        hostKey: "", fingerprint: "")]
        await model.localPlaylists.waitForPersistence()
        let location = LocationRef.connection(connection)
        let login = try #require(model.telegramBrowseSession(location))
        let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 17))
        let directory = try TelegramRoute.folder(folder).component()
        let message = TelegramMediaID(folder: folder, messageID: 14, attachment: "document:60")
        let handle = try TelegramRoute.media(message).component()
        let binding = TelegramMusicBinding(session: login, directory: directory, handle: handle,
                                           revision: "one", token: UUID(), isCurrent: { true })
        let audio = EngineAudioMetadata(title: "Test", artist: "Fixture", duration: 10, artworkKey: nil,
                                        revisionKey: "one", binding: binding, allowsPlaylist: true)
        let url = model.localRoot.appending(path: "Tone.m4a")
        let words = AVMutableMetadataItem()
        words.identifier = .iTunesMetadataLyrics
        words.value = "[00:01.00]First\n[00:03.00]Held\n[00:08.00]Last" as NSString
        try await DebugMediaFixtures.writeAudio(to: url, seconds: 10, frequency: 220, tags: withWords ? [words] : [])
        let version = try #require(DownloadDestination.version(at: url))
        let source = FileRef(location: location, directory: directory, name: "Remote.m4a", size: version.size,
                             handle: handle, audio: audio)
        let draft = try #require(LocalPlaylistTrack(id: UUID(), telegram: source, audio: audio, model: model))
        let remote = try draft.saved(in: model)
        let local = try #require(LocalPlaylistTrack(id: UUID(), local: file(url.lastPathComponent), version: version,
                                                   title: "Local", artist: nil))
        let first = try #require(remote.resolve(in: model))
        let second = try #require(local.resolve(in: model))
        let player = try makePlayer(model) { [counts] _, path, session, _ in
            #expect(path == handle && session == login)
            let attempt = counts.opens.withLock { $0 += 1; return $0 }
            try await onOpen(attempt)
            return StreamSession(id: "telegram-stream-" + UUID().uuidString, url: url, size: version.size,
                                 seekable: attempt != nonseekableOn, openedAudio: audio)
        }
        defer { if player.phase != .idle { player.close() } }
        player.reconnectDelayOverride = retryDelay
        try #require(player.startPlaylist([first, second], at: 0))
        try await check(player, model, first)
        #expect(counts.lookups.withLock { $0 } == 0)
        if player.phase != .idle { player.close() }
        await model.mediaHistory.waitForPersistence()
        await model.localPlaylists.waitForPersistence()
    }

    private func playing(_ player: PlaybackController) -> Bool {
        player.phase == .ready && player.reconnection == nil && player.player.currentItem?.status == .readyToPlay &&
            player.player.timeControlStatus == .playing && player.player.rate > 0
    }

    private func midSong(_ player: PlaybackController) async throws -> AVPlayerItem {
        try await until { playing(player) }
        player.seek(to: 4, exact: true)
        try await until { playing(player) && player.posterCanSample && player.player.currentTime().seconds >= 4 }
        return try #require(player.player.currentItem)
    }

    private func loseConnection(_ item: AVPlayerItem) {
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: URLError(.networkConnectionLost)])
    }

    private func expectResume(_ player: PlaybackController, replacing item: AVPlayerItem, at target: Double) async throws {
        // Check the landing at first playback, before the progress tick ends recovery.
        try await until {
            player.player.currentItem !== item && player.player.currentItem?.status == .readyToPlay &&
                player.player.timeControlStatus == .playing
        }
        let landed = player.player.currentTime().seconds
        #expect(abs(landed - target) < 0.6)
        try await until { playing(player) && player.player.currentTime().seconds > landed }
        #expect(player.index == 0)
    }

    enum Recovery: Sendable { case reconnect, next, revoked, revokedWhileWaiting }

    @Test(arguments: [Recovery.reconnect, .next, .revoked, .revokedWhileWaiting])
    func offlinePlayRetainsAnAuthorizedPlaylistButNotRevokedAccess(_ recovery: Recovery) async throws {
        try await withPlaylist { player, model, first in
            try await until { playing(player) }
            player.pause()
            let queue = player.queue
            model.setIsolatedOffline(true)
            try #require(first.availability(in: model) == .offline)
            if recovery == .revoked {
                model.localPlaylists.hide(first, session: true)
                #expect(first.availability(in: model) == .unavailable)
                player.play()
                #expect(player.phase == .idle && player.queue.isEmpty && opens == 1)
                return
            }
            player.play()
            try await until { player.phase != .ready }
            try #require(player.phase == .loading && player.reconnection == .reconnecting)
            try await Task.sleep(for: retryDelay * 2)
            #expect(player.queue == queue && player.upNext == Array(queue.dropFirst()) && opens == 1)
            if recovery == .revokedWhileWaiting {
                model.localPlaylists.hide(first, session: false)
                try #require(first.availability(in: model) == .unavailable)
                model.setIsolatedOffline(false)
                try await until { player.phase == .idle }
                #expect(player.reconnection == nil && player.queue.isEmpty && opens == 1)
                return
            }
            if recovery == .next { player.next() }
            else { model.setIsolatedOffline(false) }
            try await until { playing(player) }
            #expect(player.reconnection == nil && player.queue == queue)
            #expect(player.index == (recovery == .next ? 1 : 0))
            #expect(opens == (recovery == .next ? 1 : 2))
        }
    }

    @Test func initialOpenRetriesTwoTransientFailuresEvenWhileOnline() async throws {
        try await withPlaylist(onOpen: { attempt in
            if attempt <= 2 { throw EngineFailure(code: attempt == 1 ? "timeout" : "offline", message: "", data: nil) }
        }) { player, model, _ in
            let listen = player.posterListenID
            try await until { playing(player) }
            #expect(!model.offline && opens == 3 && player.reconnection == nil)
            #expect(player.index == 0 && player.posterListenID == listen)
        }
    }

    @Test func pauseBeforeFirstNoteDisarmsEvenAnImmediatePathReturn() async throws {
        try await withPlaylist(onOpen: { attempt in
            if attempt == 1 { throw URLError(.networkConnectionLost) }
        }) { player, model, _ in
            try await until { player.reconnection == .reconnecting }
            try #require(player.canTogglePlayback && player.showsPause)
            player.togglePlayPause()
            model.setIsolatedOffline(true)
            model.setIsolatedOffline(false)
            try await Task.sleep(for: retryDelay * 3)
            #expect(player.reconnection == .paused && opens == 1 && player.elapsed == 0)
            #expect(player.canTogglePlayback && !player.showsPause && player.player.rate == 0)
            try #require(player.remoteCommandIsEnabled(.play, for: player.itemID))
            try #require(player.performRemoteCommand(.play, for: player.itemID))
            try await until { playing(player) }
            #expect(opens == 2)
        }
    }

    @Test func lostWhileAlreadyPausedWaitsForPlayAndUsesTheUpdatedPosition() async throws {
        try await withPlaylist { player, _, _ in
            let item = try await midSong(player)
            player.pause()
            loseConnection(item)
            try await until { player.reconnection == .paused }
            player.seek(to: 6, exact: true)
            try await Task.sleep(for: retryDelay * 3)
            #expect(player.reconnection == .paused && opens == 1 && player.elapsed == 6)
            #expect(player.canTogglePlayback && !player.showsPause && player.player.rate == 0)
            player.togglePlayPause()
            try await expectResume(player, replacing: item, at: 6)
            #expect(opens == 2)
        }
    }

    @Test func timedWordsStayWithTheSongWhileTheReplacementIsPending() async throws {
        let gate = HeldReopen()
        defer { gate.release() }
        try await withPlaylist(withWords: true, onOpen: { await gate.open($0) }) { player, _, _ in
            let item = try await midSong(player)
            try await until { player.timedLyrics != nil }
            let track = try #require(player.timedLyrics)
            let state = player.lyrics.state
            loseConnection(item)
            try await until { gate.waiting }
            let time = player.posterTime
            #expect(player.timedLyrics == track && player.nowPlayingStatus.visibleLyrics(player.lyrics.state) == state)
            #expect(KaraokeCue(track, at: time, ended: false).current?.text == "Held")
            try await Task.sleep(for: retryDelay * 3)
            #expect(!player.posterRunning && player.posterTime == time)
            gate.release()
            try await expectResume(player, replacing: item, at: time)
            #expect(player.timedLyrics == track && player.lyrics.state == state)
        }
    }

    @Test func automaticResumeRetainsDoubleSpeed() async throws {
        try await withPlaylist { player, _, _ in
            let item = try await midSong(player)
            player.setRate(2)
            try await until { playing(player) && player.player.rate == 2 }
            let time = player.player.currentTime().seconds
            loseConnection(item)
            try await expectResume(player, replacing: item, at: time)
            #expect(player.rate == 2 && player.player.rate == 2 && opens == 2)
        }
    }

    // The test, not cancellation, decides when the open or seek completes.
    @MainActor private final class HeldReopen {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var returned = false
        var waiting: Bool { continuation != nil }

        func open(_ attempt: Int) async {
            if attempt == 2 { await hold() }
        }

        func hold() async {
            guard !released else { return }
            await withCheckedContinuation { continuation = $0 }
            returned = true
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    @Test func duplicateAndStaleFailuresResumeOneListenAndKeepUpNextEdits() async throws {
        let gate = HeldReopen()
        defer { gate.release() }
        try await withPlaylist(onOpen: { await gate.open($0) }) { player, _, _ in
            let item = try await midSong(player)
            let listen = player.posterListenID, queue = player.queue
            let time = player.player.currentTime().seconds
            loseConnection(item)
            loseConnection(item)
            NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            try await until { gate.waiting }
            #expect(player.phase == .loading && player.reconnection == .reconnecting)
            #expect(player.queue == queue && player.index == 0 && player.posterListenID == listen)
            #expect(abs(player.elapsed - time) < 0.6)
            let repeatSong = try #require(player.current)
            player.playNext(repeatSong)
            try #require(player.upNext == queue)
            gate.release()
            try await expectResume(player, replacing: item, at: time)
            let resumed = player.player.currentTime().seconds
            loseConnection(item)
            NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            try await until { player.player.currentTime().seconds > resumed + 0.15 }
            #expect(playing(player) && opens == 2 && player.posterListenID == listen)
            #expect(player.current == repeatSong && player.upNext == queue && player.index == 0)
        }
    }

    private func expectStopped(_ player: PlaybackController, _ reason: PlaybackController.Reconnection, at target: Double) async throws {
        try await until { player.reconnection == reason }
        try await Task.sleep(for: retryDelay * 3)
        #expect(player.phase == .loading && player.reconnection == reason)
        #expect(!player.showsPause && player.canTogglePlayback)
        #expect(!player.isPlaying && player.player.rate == 0 && opens == 2)
        #expect(abs(player.elapsed - target) < 0.6)
    }

    enum Stop: Sendable { case remotePause, unplug, call, expiry }

    @Test(arguments: [Stop.remotePause, .unplug, .call, .expiry])
    func suspendedReopenNeedsExplicitPlayAfterPauseOrExpiry(_ stop: Stop) async throws {
        let gate = HeldReopen()
        defer { gate.release() }
        try await withPlaylist(onOpen: { await gate.open($0) }) { player, model, _ in
            let item = try await midSong(player)
            let time = player.player.currentTime().seconds
            if stop == .expiry { player.reconnectWindowOverride = .milliseconds(500) }
            loseConnection(item)
            try await until { gate.waiting }
            #expect(player.showsPause && player.canTogglePlayback)
            switch stop {
            case .remotePause:
                #expect(player.remoteCommandIsEnabled(.pause, for: player.itemID))
                try #require(player.performRemoteCommand(.pause, for: player.itemID))
            case .unplug:
                NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
                    userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            case .call:
                for type in [AVAudioSession.InterruptionType.began, .ended] {
                    NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
                        userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
                }
            case .expiry: break
            }
            let reason: PlaybackController.Reconnection = stop == .expiry ? .exhausted : .paused
            try await until { player.reconnection == reason }
            gate.release()
            try await until { gate.returned }
            model.setIsolatedOffline(true)
            model.setIsolatedOffline(false)
            try await expectStopped(player, reason, at: time)
            player.reconnectWindowOverride = nil
            player.play()
            try await expectResume(player, replacing: item, at: time)
            #expect(opens == 3)
        }
    }

    enum Departure: Sendable { case close, next, nextDuringSeek }

    @Test(arguments: [Departure.close, .next, .nextDuringSeek])
    func lateRecoveryCannotReplaceNextOccurrenceOrReopenAfterClose(_ departure: Departure) async throws {
        let gate = HeldReopen()
        defer { gate.release() }
        try await withPlaylist(onOpen: { attempt in
            if departure != .nextDuringSeek { await gate.open(attempt) }
        }) { player, _, _ in
            let item = try await midSong(player)
            let song = try #require(player.current)
            player.playNext(song)
            if departure == .nextDuringSeek {
                let av = player.player
                player.reconnectSeekOverride = { target in
                    let landed = await av.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                    #expect(landed)
                    await gate.hold()
                    return landed
                }
            }
            loseConnection(item)
            try await until { gate.waiting }
            if departure == .close { player.close() }
            else {
                player.next()
                try await until { playing(player) && player.index == 1 }
                #expect(player.current == song && player.player.currentTime().seconds < 2)
            }
            let current = player.player.currentItem, listen = player.posterListenID
            gate.release()
            try await until { gate.returned }
            try await Task.sleep(for: retryDelay * 3)
            #expect(player.reconnection == nil && player.player.currentItem === current && player.posterListenID == listen)
            if departure == .close {
                #expect(player.phase == .idle && player.queue.isEmpty && current == nil && player.player.rate == 0 && opens == 2)
            } else {
                #expect(playing(player) && player.index == 1 && opens == 3)
            }
        }
    }

    enum Jump: Sendable { case failed, falseSuccess, notSeekable }

    @Test(arguments: [Jump.failed, .falseSuccess, .notSeekable])
    func failedResumeJumpNeverPlaysFromZeroAndRetainsTheTarget(_ jump: Jump) async throws {
        try await withPlaylist(nonseekableOn: jump == .notSeekable ? 2 : nil) { player, _, _ in
            let item = try await midSong(player)
            let time = player.player.currentTime().seconds
            var requested: Double?
            if jump != .notSeekable {
                player.reconnectSeekOverride = { target in
                    requested = target.seconds
                    return jump == .falseSuccess // Report success without moving the AVPlayer off zero.
                }
            }
            do {
                let watch = player.player.observe(\.timeControlStatus, options: [.old, .new]) { @Sendable _, change in
                    if change.oldValue != .playing, change.newValue == .playing { Issue.record("Unverified resume started playback") }
                }
                defer { watch.invalidate() }
                loseConnection(item)
                try await expectStopped(player, .exhausted, at: time)
            }
            if jump != .notSeekable { #expect(abs((requested ?? 0) - time) < 0.6) }
            player.reconnectSeekOverride = nil
            player.play()
            try await expectResume(player, replacing: item, at: time)
        }
    }

    @Test(arguments: [NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff])
    func dataPolicyIsNotARecoverableDisconnect(_ code: Int) async throws {
        let denied = NSError(domain: NSURLErrorDomain, code: code)
        let wrapped = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.unknown.rawValue,
                              userInfo: [NSUnderlyingErrorKey: denied])
        #expect(!PlaybackText.permitsReopen(denied))
        #expect(!PlaybackText.permitsReopen(wrapped))
        try await withPlaylist(onOpen: { _ in throw wrapped }) { player, _, _ in
            try await until { player.phase != .loading || player.reconnection != nil }
            try await Task.sleep(for: retryDelay * 3)
            #expect(player.phase == .failed(.read(code: "offline")))
            #expect(player.reconnection == nil && opens == 1)
        }
    }

    @Test func persistentlyUnreachableHostStopsAfterSevenReopens() async throws {
        try await withPlaylist(onOpen: { _ in throw URLError(.timedOut) }) { player, _, _ in
            try await until { player.reconnection == .exhausted }
            #expect(opens == 8 && player.player.rate == 0 && player.index == 0 && player.hasNext)
            #expect(player.canTogglePlayback && !player.showsPause)
        }
    }

    @Test(arguments: [false, true])
    func permanentOpenFailuresDoNotRetry(missing: Bool) async throws {
        try await withPlaylist(onOpen: { _ in
            if missing { throw EngineFailure(code: "notfound", message: "", data: nil) }
            throw NSError(domain: AVFoundationErrorDomain, code: AVError.Code.fileFormatNotRecognized.rawValue)
        }) { player, _, _ in
            try await until { player.phase != .loading || player.reconnection != nil }
            try await Task.sleep(for: retryDelay * 3)
            let expected: PlaybackFailure = missing ? .read(code: "playlist_changed") : .unsupported
            #expect(player.phase == .failed(expected) && player.reconnection == nil && opens == 1)
        }
    }
}
#endif
