import AVFoundation
import Combine
import Foundation
import Synchronization
import Testing
import UIKit
import WharfTelegram
@testable import Wharf

@Suite(.serialized, .timeLimit(.minutes(1)))
struct TelegramMusicCoverTests {
    @Test func telegramRowUsesTitleArtistAndKnownDurationWithoutArtwork() {
        var track = item("01 Demo.v2.MP3")
        track.audio = EngineAudioMetadata(title: " Real title.mp3 ", artist: " Synthetic artist ", duration: 193, artworkKey: nil)
        let active = EngineAudioMetadata(title: "Embedded title", artist: "Embedded artist", duration: 202, artworkKey: nil)
        let tagged = TelegramTrackPresentation(item: track, active: active)
        #expect(tagged.title == "Real title.mp3")
        #expect(tagged.artist == "Synthetic artist")
        #expect(tagged.duration == 193)
        #expect(tagged.subtitle == "Synthetic artist · " + (MediaText.duration(193) ?? ""))
        #expect(track.name == "01 Demo.v2.MP3")

        track.audio = EngineAudioMetadata(title: "  ", artist: "  ", duration: .infinity, artworkKey: nil)
        let fallback = TelegramTrackPresentation(item: track)
        #expect(fallback.title == "01 Demo.v2")
        #expect(fallback.subtitle == nil)
        let matchingPlayback = TelegramTrackPresentation(item: track, active: active)
        #expect(matchingPlayback.title == "Embedded title")
        #expect(matchingPlayback.artist == "Embedded artist")
        #expect(matchingPlayback.duration == 202)

        track.audio?.artist = "Solo"
        #expect(TelegramTrackPresentation(item: track).subtitle == "Solo")
        track.audio?.artist = nil
        track.audio?.duration = 51
        #expect(TelegramTrackPresentation(item: track).subtitle == MediaText.duration(51))
    }

    @Test func telegramMusicSearchCombinesLoadedDisplayTagsWithExistingSearchHits() {
        var title = item("A.mp3", path: "route-a")
        title.audio = EngineAudioMetadata(title: "Café Song", artist: nil, duration: nil, artworkKey: nil)
        var artist = item("B.mp3", path: "route-b")
        artist.audio = EngineAudioMetadata(title: nil, artist: "Café Artist", duration: nil, artworkKey: nil)
        let filename = item("CAFE demo.ogg", path: "route-c")
        let other = item("Cafe.txt", path: "route-d")
        let loaded = [title, artist, filename, other].map { TelegramRow(item: $0, kind: .file) }
        var changed = title
        changed.audio?.title = "Edited title"
        let authoritative = TelegramRow(item: changed, kind: .file)
        let captionHit = TelegramRow(item: item("Server result.mp3", path: "route-e"), kind: .file)
        let server = [captionHit, authoritative]
        #expect(TelegramMusicSearch.merge(server: server, listed: loaded, query: " cafe  ").map(\.item) == [captionHit.item, changed, artist, filename])
        #expect(TelegramMusicSearch.merge(server: [], listed: loaded, query: "artist").map(\.item) == [artist])
        #expect(TelegramMusicSearch.merge(server: server, listed: loaded, query: " ") == server)
    }

    @Test @MainActor func telegramRowCoversAreBoundedAndNeverPublishAcrossBrowseSessions() async throws {
        let model = AppModel()
        let connection = UUID()
        model.connections = [Connection(id: connection, name: "Fixture", service: .telegram, address: "Fixture", port: nil,
                                        user: "42", share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
        let location = LocationRef.connection(connection)
        let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 9))
        let directory = try TelegramRoute.folder(folder).component()
        let session = try #require(model.telegramBrowseSession(location))
        @MainActor func track(_ id: Int32, artworkKey: String?) throws -> EngineItem {
            let path = try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: id, attachment: "document:88")).appending(to: directory)
            var result = item("Same.mp3", path: path)
            result.audio = try metadata(path, session: #require(model.telegramBrowseSession(location)), revision: artworkKey ?? "no-cover")
            if artworkKey == nil { result.audio?.artworkKey = nil }
            return result
        }
        let noCover = try track(1, artworkKey: nil)
        let absent = await model.telegramMusicCover(location: location, directory: directory, item: noCover, session: session, network: .unmetered, isOffline: { false }) { _, _, _, _, _ in
            Issue.record("A row without advertised artwork should not request a cover")
            return nil
        }
        #expect(absent == nil)

        let data = cover(.orange)
        let gate = TelegramCoverGate()
        let items = try (2...5).map { try track(Int32($0), artworkKey: "cover-\($0)") }
        let fetch: AppModel.TelegramMusicFetch = { _, path, _, account, _ in
            #expect(account == 42)
            await gate.hold(path)
            return data
        }
        let tasks = items.map { item in
            Task { await model.telegramMusicCover(location: location, directory: directory, item: item, session: session, network: .unmetered, fetch: fetch) }
        }
        for _ in 0..<200 {
            if await gate.calls.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.calls.count == 2)
        // All four use one shared limit. Cancel a queued cell and replace the
        // session before releasing the two already dispatched.
        let started = await gate.calls
        if let waiting = items.firstIndex(where: { !started.contains($0.path) }) { tasks[waiting].cancel() }
        model.telegramCache.invalidateFolderSession(connection)
        await gate.open()
        for task in tasks { #expect(await task.value == nil) }
        #expect(await gate.calls.count == 2)
        #expect(model.telegramCache.musicCovers.isEmpty)
        let next = try #require(model.telegramBrowseSession(location))
        #expect(next != session)
        let invalid = try track(6, artworkKey: "invalid-cover")
        let miss = await model.telegramMusicCover(location: location, directory: directory, item: invalid, session: next, network: .metered, isOffline: { false }) { _, _, _, _, allowsRemote in
            #expect(!allowsRemote)
            return nil
        }
        #expect(miss == nil)
        #expect(model.telegramCache.failedMusicCovers.isEmpty)
        let cancelled = await model.telegramMusicCover(location: location, directory: directory, item: invalid, session: next, network: .unmetered, isOffline: { false }) { _, _, _, _, _ in
            throw CancellationError()
        }
        #expect(cancelled == nil)
        #expect(model.telegramCache.failedMusicCovers.isEmpty)
        let corrupt = await model.telegramMusicCover(location: location, directory: directory, item: invalid, session: next, network: .metered, isOffline: { false }) { _, _, _, _, _ in
            Data([0, 1, 2])
        }
        #expect(corrupt == nil)
        #expect(model.telegramCache.failedMusicCovers.count == 1)
        let repeated = await model.telegramMusicCover(location: location, directory: directory, item: invalid, session: next, network: .unmetered, isOffline: { false }) { _, _, _, _, _ in
            Issue.record("Corrupt art should not retry on scroll")
            return data
        }
        #expect(repeated == nil)

        let edited = try track(2, artworkKey: "edited-cover")
        let image = await model.telegramMusicCover(location: location, directory: directory, item: edited, session: next, network: .metered, isOffline: { false }) { _, path, key, _, allowsRemote in
            // Metered networks may use inline/cached data, but must disallow RPC.
            #expect(!allowsRemote)
            #expect(path == edited.path && key == edited.audio?.binding?.token)
            return data
        }
        #expect(image != nil)
        let handle = try #require(edited.path.split(separator: "/").last.map(String.init))
        #expect(model.cachedTelegramMusicCover(location: location, path: handle, artworkKey: edited.audio?.artworkKey) === image)
        #expect(model.cachedTelegramMusicCover(location: location, path: handle, artworkKey: items[0].audio?.artworkKey) == nil)
        #expect(model.cachedTelegramMusicCover(location: location, path: items[1].path, artworkKey: edited.audio?.artworkKey) == nil)
        model.telegramCache.clearImages()
        #expect(model.telegramCache.failedMusicCovers.isEmpty)
        #expect(model.cachedTelegramMusicCover(location: location, path: handle, artworkKey: edited.audio?.artworkKey) == nil)
    }

    @Test @MainActor func coldTelegramCoverWaitsForInitialUnmeteredPathAndFetchesOnce() async throws {
        let (model, location, directory, session, track) = try telegramCoverFixture()
        let probe = TelegramCoverPolicyProbe()
        let network = MediaNetwork {
            probe.samples.withLock {
                $0 += 1
                return $0 == 1 ? nil : true
            }
        }
        let unknown = MediaNetwork { nil }
        #expect(!unknown.allowsWholePhotos())
        let data = cover(.orange)
        let image = await model.telegramMusicCover(location: location, directory: directory, item: track, session: session,
                                                   network: network, isOffline: { false }) { _, _, _, _, allowsRemote in
            probe.requests.withLock { $0.append(allowsRemote) }
            return allowsRemote ? data : nil
        }
        #expect(probe.samples.withLock { $0 } >= 2)
        #expect(probe.requests.withLock { $0 } == [true])
        #expect(image != nil)
    }

    @Test(arguments: [false, true])
    @MainActor func telegramCoverDisallowsRemoteWhenUnknownPastDeadlineOrOffline(offline: Bool) async throws {
        let (model, location, directory, session, track) = try telegramCoverFixture()
        let probe = TelegramCoverPolicyProbe()
        let network = MediaNetwork {
            probe.samples.withLock { $0 += 1 }
            return offline ? true : nil
        }
        let image = await model.telegramMusicCover(location: location, directory: directory, item: track, session: session,
                                                   network: network, isOffline: { offline }) { _, _, _, _, allowsRemote in
            probe.requests.withLock { $0.append(allowsRemote) }
            return nil
        }
        let samples = probe.samples.withLock { $0 }
        #expect(offline ? samples == 0 : samples > 0)
        #expect(probe.requests.withLock { $0 } == [false])
        #expect(image == nil)
        #expect(model.telegramCache.failedMusicCovers.isEmpty)
    }

    @Test @MainActor func cancellingTelegramCoverWhilePathIsUnknownSkipsFetch() async throws {
        let (model, location, directory, session, track) = try telegramCoverFixture()
        let probe = TelegramCoverPolicyProbe()
        let network = MediaNetwork {
            probe.samples.withLock { $0 += 1 }
            return nil
        }
        let task = Task {
            await model.telegramMusicCover(location: location, directory: directory, item: track, session: session,
                                           network: network, isOffline: { false }) { _, _, _, _, allowsRemote in
                probe.requests.withLock { $0.append(allowsRemote) }
                return nil
            }
        }
        for _ in 0..<200 {
            if probe.samples.withLock({ $0 }) > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(probe.samples.withLock { $0 } > 0)
        task.cancel()
        #expect(await task.value == nil)
        #expect(probe.requests.withLock { $0 }.isEmpty)
        #expect(model.telegramCache.musicCovers.isEmpty)
        #expect(model.telegramCache.failedMusicCovers.isEmpty)
    }

    @Test @MainActor func unboundOrWrongRouteCannotReadEvenACachedPicture() async throws {
        let (model, location, directory, session, track) = try telegramCoverFixture()
        let data = cover(.orange)
        let image = await model.telegramMusicCover(location: location, directory: directory, item: track, session: session,
                                                   network: .metered, isOffline: { false }) { _, _, _, _, _ in data }
        #expect(image != nil)
        var unbound = track
        unbound.audio?.binding = nil
        let missing = await model.telegramMusicCover(location: location, directory: directory, item: unbound, session: session,
                                                      fetch: { _, _, _, _, _ in
            Issue.record("Do not read unbound artwork")
            return data
        })
        #expect(missing == nil)
        var revised = track
        revised.audio?.revisionKey = "B"
        let stale = await model.telegramMusicCover(location: location, directory: directory, item: revised, session: session,
                                                    fetch: { _, _, _, _, _ in
            Issue.record("A different revision cannot reuse a live token")
            return data
        })
        #expect(stale == nil)
        let wrongPath = "Other/" + track.path
        #expect(model.cachedTelegramMusicCover(location: location, path: wrongPath, artworkKey: track.audio?.artworkKey) == nil)
        model.connections[0].user = "43"
        #expect(model.cachedTelegramMusicCover(location: location, path: track.path, artworkKey: track.audio?.artworkKey) == nil)
    }

    @Test(arguments: [false, true])
    @MainActor func clearOrEditCannotRestoreAnInFlightCover(edit: Bool) async throws {
        let (model, location, directory, session, listed) = try telegramCoverFixture()
        let validity = TelegramCoverPolicyProbe()
        var track = listed
        track.audio = try metadata(track.path, session: session, revision: "A", current: { validity.samples.withLock { $0 == 0 } })
        let gate = TelegramCoverGate()
        let data = cover(.purple)
        let task = Task {
            await model.telegramMusicCover(location: location, directory: directory, item: track, session: session,
                                           network: .unmetered, isOffline: { false }) { _, path, _, _, _ in
                await gate.hold(path)
                return data
            }
        }
        for _ in 0..<200 {
            if await gate.calls.count > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.calls.count == 1)
        if edit { validity.samples.withLock { $0 += 1 } } else { model.telegramCache.clearImages() }
        await gate.open()
        #expect(await task.value == nil)
        #expect(model.telegramCache.musicCovers.isEmpty)
        #expect(model.telegramCache.failedMusicCovers.isEmpty)
        #expect(model.telegramCache.loadingMusicCovers.isEmpty)
    }

    #if DEBUG
    @Test @MainActor func filesStartsThumbnailOnlySongAndRejectsDelayedSameRouteReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, location, directory, session, listed) = try telegramCoverFixture(isolatedRoot: root)
        let plain = root.appending(path: "Plain.m4a")
        let embedded = root.appending(path: "Embedded.m4a")
        let art = AVMutableMetadataItem()
        art.identifier = .iTunesMetadataCoverArt
        art.dataType = kCMMetadataBaseDataType_PNG as String
        art.value = cover(.blue, side: 512) as NSData
        try await DebugMediaFixtures.writeAudio(to: plain, seconds: 6, frequency: 440, tags: [])
        try await DebugMediaFixtures.writeAudio(to: embedded, seconds: 6, frequency: 440, tags: [art])
        // This synthetic display name is deliberately not a sidecar candidate.
        // Both fixtures have no embedded title: no remote lyric lookup either.
        var first = listed
        first.name = "Fixture/Track.m4a"
        first.size = 1234
        try #require(LyricsSidecar.candidates(for: first.name).isEmpty)
        var queued = first
        let folder = try #require(TelegramRoute.decode(directory)?.folder)
        queued.path = try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: 2, attachment: "document:88")).appending(to: directory)
        queued.audio = try metadata(queued.path, session: session, revision: "Queue only")
        var delayed = first
        delayed.audio = try metadata(first.path, session: session, revision: "B")
        var replacement = first
        replacement.audio = try metadata(first.path, session: session, revision: "C")
        let delayedID = try #require(delayed.audio?.binding?.token)
        let data = cover(.orange)
        let gate = TelegramCoverGate()
        defer { Task { await gate.open() } }
        let calls = TelegramCoverPolicyProbe()
        let playback = PlaybackController(model: model, telegramNetwork: .unmetered, telegramCoverFetch: { _, path, token, owner, remote in
            #expect(path == listed.path && owner == 42 && remote)
            calls.requests.withLock { $0.append(remote) }
            if token == delayedID {
                await gate.hold(path) // Simulate an RPC that delivers despite cancellation.
                await gate.finished(cancelled: Task.isCancelled)
            }
            return data
        }, telegramOpen: { spec, handle, login, expected in
            #expect(login == session && spec.root == directory && handle == expected?.binding?.handle)
            let url = expected?.revisionKey == "C" ? embedded : plain
            return StreamSession(id: "telegram-stream-" + UUID().uuidString, url: url, size: 1234, seekable: true, openedAudio: expected)
        })
        defer { playback.close() }
        let viewer = ViewerCenter(model: model, playback: playback)
        #expect(model.telegramCache.musicCovers.isEmpty)
        viewer.open(first, location: location, directory: directory, siblings: [first, queued])
        #expect(await wait { playback.phase == .ready && playback.artwork != nil })
        playback.pause()
        #expect(playback.title == "Track A" && playback.artist == "Invented Artist")
        #expect(playback.artwork?.cgImage?.width == 32)
        #expect(playback.queue.count == 2)
        let now = try #require(playback.current)
        #expect(playback.musicPresentation(for: now)?.artwork === playback.artwork)
        #expect(model.cachedTelegramMusicCover(location: location, path: now.openPath, artworkKey: now.audio?.artworkKey) === playback.artwork)
        let other = FileRef(queued, location: location, directory: directory)
        playback.useAvailableMusicCover(for: other)
        #expect(playback.musicPresentation(for: other) == nil)
        #expect(model.cachedTelegramMusicCover(location: location, path: other.openPath, artworkKey: other.audio?.artworkKey) == nil)
        #expect(calls.requests.withLock { $0 } == [true])
        model.telegramCache.clearImages()
        #expect(playback.artwork == nil)
        viewer.open(delayed, location: location, directory: directory, siblings: [delayed])
        for _ in 0..<400 {
            if await gate.calls.count > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.calls.count == 1)
        // Mimic a visible row arriving before the native cover finishes.
        let cached = await model.telegramMusicCover(location: location, directory: directory, item: replacement, session: session,
                                                    network: .metered, isOffline: { false }) { _, _, _, _, _ in data }
        #expect(cached != nil)
        var widths: [Int] = []
        let observation = playback.$artwork.sink { image in
            if let width = image?.cgImage?.width { widths.append(width) }
        }
        defer { observation.cancel() }
        let previous = playback.itemID
        viewer.open(replacement, location: location, directory: directory, siblings: [delayed]) // stale page, same path
        #expect(playback.itemID != previous)
        #expect(await wait { playback.phase == .ready && playback.artwork?.cgImage?.width == 512 })
        #expect(widths == [32, 512])
        playback.pause()
        let upgraded = playback.artwork
        #expect(upgraded?.cgImage?.width == 512)
        #expect(playback.title == "Track C")
        await gate.open()
        #expect(await wait { model.telegramCache.loadingMusicCovers.isEmpty })
        #expect(await gate.wasCancelled)
        #expect(model.cachedTelegramMusicCover(location: location, path: delayed.path, artworkKey: delayed.audio?.artworkKey) == nil)
        #expect(calls.requests.withLock { $0 } == [true, true])
        // A late visible Music row must not downgrade the native cover.
        playback.useAvailableMusicCover(for: FileRef(replacement, location: location, directory: directory))
        #expect(playback.artwork === upgraded)
        #expect(playback.musicPresentation(for: FileRef(delayed, location: location, directory: directory)) == nil)
        model.telegramCache.clearImages()
        #expect(playback.artwork === upgraded)
        model.telegramCache.invalidateFolderSession(session.connection)
        #expect(playback.artwork == nil && playback.queue.isEmpty)
    }

    @MainActor private func wait(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }
    #endif

    @MainActor
    private func telegramCoverFixture(isolatedRoot: URL? = nil) throws -> (AppModel, LocationRef, String, TelegramBrowseSession, EngineItem) {
        let model = AppModel(isolatedRoot: isolatedRoot)
        let connection = UUID()
        model.connections = [Connection(id: connection, name: "Fixture", service: .telegram, address: "Fixture", port: nil,
                                        user: "42", share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
        let location = LocationRef.connection(connection)
        let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 9))
        let directory = try TelegramRoute.folder(folder).component()
        let session = try #require(model.telegramBrowseSession(location))
        let path = try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: 1, attachment: "document:88")).appending(to: directory)
        var track = item("Fixture.mp3", path: path)
        track.audio = try metadata(path, session: session, revision: "A")
        return (model, location, directory, session, track)
    }

    private func metadata(_ path: String, session: TelegramBrowseSession, revision: String,
                          current: @escaping @Sendable () -> Bool = { true }) throws -> EngineAudioMetadata {
        let handle = try #require(path.split(separator: "/").last.map(String.init))
        let directory = String(path.dropLast(handle.count + 1))
        let binding = TelegramMusicBinding(session: session, directory: directory, handle: handle, revision: revision,
                                           token: UUID(), isCurrent: current)
        return EngineAudioMetadata(title: "Track " + revision, artist: "Invented Artist", duration: 6,
                                   artworkKey: binding.artworkKey, revisionKey: revision, binding: binding)
    }

    private func item(_ name: String, path: String? = nil, isDir: Bool = false) -> EngineItem {
        EngineItem(name: name, path: path ?? name, isDir: isDir, size: 0, hasSize: true)
    }
    @MainActor
    private func cover(_ color: UIColor, side: CGFloat = 32) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }
}

private final class TelegramCoverPolicyProbe: Sendable {
    let samples = Mutex(0)
    let requests = Mutex<[Bool]>([])
}

private actor TelegramCoverGate {
    private(set) var calls: [String] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private(set) var wasCancelled = false

    func finished(cancelled: Bool) { wasCancelled = cancelled }

    func hold(_ path: String) async {
        calls.append(path)
        if !released { await withCheckedContinuation { waiters.append($0) } }
    }

    func open() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}
