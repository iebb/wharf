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

    enum Recovery: Sendable { case reconnect, next, revoked }

    @Test(arguments: [Recovery.reconnect, .next, .revoked])
    func offlinePlayRetainsAnAuthorizedPlaylistButNotRevokedAccess(_ recovery: Recovery) async throws {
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
        try await DebugMediaFixtures.writeAudio(to: url, seconds: 10, frequency: 220, tags: [])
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
            counts.opens.withLock { $0 += 1 }
            return StreamSession(id: "telegram-stream-" + UUID().uuidString, url: url, size: version.size,
                                 seekable: true, openedAudio: audio)
        }
        defer { if player.phase != .idle { player.close() } }
        try #require(player.startPlaylist([first, second], at: 0))
        try await until { player.phase == .ready && player.player.currentItem?.status == .readyToPlay }
        player.pause()
        let queue = player.queue
        model.setIsolatedOffline(true)
        try #require(first.availability(in: model) == .offline)
        if recovery == .revoked {
            model.localPlaylists.hide(first, session: true)
            #expect(first.availability(in: model) == .unavailable)
            player.play()
            #expect(player.phase == .idle && player.queue.isEmpty)
            #expect(counts.opens.withLock { $0 } == 1)
            return
        }
        player.play()
        try await until { player.phase != .ready }
        try #require(player.phase == .failed(.read(code: "offline")))
        player.retry()
        #expect(player.queue == queue && player.upNext == [second.file])
        #expect(counts.opens.withLock { $0 } == 1)
        if recovery == .next {
            player.next()
        } else {
            model.setIsolatedOffline(false)
            player.retry()
        }
        try await until { player.phase != .loading }
        #expect(player.phase == .ready && player.queue == queue)
        #expect(player.index == (recovery == .next ? 1 : 0))
        #expect(counts.opens.withLock { $0 } == (recovery == .next ? 1 : 2))
        #expect(counts.lookups.withLock { $0 } == 0)
        player.close()
        await model.mediaHistory.waitForPersistence()
    }
}
#endif
