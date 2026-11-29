import AVFoundation
import Foundation
import MediaPlayer
import Synchronization
import Testing
import UIKit
import WharfTelegram
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct MusicPresentationTests {
    @Test func titleIsPresentationOnly() {
        let file = FileRef(location: .local, directory: "Synthetic", name: "A quiet take.v2.MP3", size: nil)
        #expect(MusicTitle.display(metadata: nil, filename: file.name) == "A quiet take.v2")
        #expect(MusicTitle.display(metadata: "The real title.mp3", filename: file.name) == "The real title.mp3")
        #expect(MusicTitle.display(metadata: "  ", filename: "Two.mp3.flac") == "Two.mp3")
        #expect(MusicTitle.display(metadata: nil, filename: "A quiet take.txt") == "A quiet take.txt")
        #expect(MusicTitle.display(metadata: nil, filename: ".mp3") == ".mp3")
        #expect(file.path == "Synthetic/A quiet take.v2.MP3")
        #expect(file.openPath == "A quiet take.v2.MP3")
    }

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
        func track(_ id: Int32, artworkKey: String?) throws -> EngineItem {
            let path = try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: id)).appending(to: directory)
            var result = item("Same.mp3", path: path)
            result.audio = EngineAudioMetadata(title: "Fixture", artist: nil, duration: nil, artworkKey: artworkKey)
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
        let fetch: @Sendable (EngineSpec, String, String, String, Bool) async throws -> Data? = { _, path, _, account, _ in
            #expect(account == "42")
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
            #expect(path == edited.path && key == "edited-cover")
            return data
        }
        #expect(image != nil)
        let handle = try #require(edited.path.split(separator: "/").last.map(String.init))
        #expect(model.cachedTelegramMusicCover(location: location, path: handle, artworkKey: "edited-cover") === image)
        #expect(model.cachedTelegramMusicCover(location: location, path: handle, artworkKey: "cover-2") == nil)
        #expect(model.cachedTelegramMusicCover(location: location, path: items[1].path, artworkKey: "edited-cover") == nil)
        model.telegramCache.clearImages()
        #expect(model.telegramCache.failedMusicCovers.isEmpty)
        #expect(model.cachedTelegramMusicCover(location: location, path: handle, artworkKey: "edited-cover") == nil)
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

    @MainActor
    private func telegramCoverFixture() throws -> (AppModel, LocationRef, String, TelegramBrowseSession, EngineItem) {
        let model = AppModel()
        let connection = UUID()
        model.connections = [Connection(id: connection, name: "Fixture", service: .telegram, address: "Fixture", port: nil,
                                        user: "42", share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
        let location = LocationRef.connection(connection)
        let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 9))
        let directory = try TelegramRoute.folder(folder).component()
        let session = try #require(model.telegramBrowseSession(location))
        let path = try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: 1)).appending(to: directory)
        var track = item("Fixture.mp3", path: path)
        track.audio = EngineAudioMetadata(title: "Fixture", artist: nil, duration: nil, artworkKey: "cover")
        return (model, location, directory, session, track)
    }

    @Test func linkedLyricsUseOriginalFilenamesBeforeSearchAndSorting() {
        let track = item("01 Lantern Row.m4a")
        let sidecar = item("01 Lantern Row.LRC")
        let loose = item("Lantern Row.lrc") // The metadata/display title is not the lookup name.
        let unpaired = item("Other.m4a")
        let listing = [unpaired, loose, sidecar, track]
        let links = MusicLyricsLinks(listing: listing)
        #expect(LyricsSidecar.candidates(for: track.name) == ["01 Lantern Row.lrc", sidecar.name])
        #expect(links.hasSidecar(for: track))
        #expect(links.hidesFile(named: sidecar.name)) // Explicit reveal can detect a hidden target.
        #expect(!links.hidesFile(named: loose.name))
        #expect(!links.hasSidecar(for: unpaired))
        #expect(listing.filter(links.hides).map(\.id) == [sidecar.id])
        let music = links.visibleItems(in: listing)
        #expect(music.map(\.name) == [unpaired.name, loose.name, track.name])
        #expect(music.filter { $0.name == sidecar.name }.isEmpty) // Search for only the hidden file.
        let selectedInFiles: Set<String> = [sidecar.name, track.name]
        #expect(music.filter { selectedInFiles.contains($0.name) }.map(\.id) == [track.id])
        #expect(listing.filter { selectedInFiles.contains($0.name) }.map(\.id) == [sidecar.id, track.id])
        #expect(listing.map(\.name) == ["Other.m4a", "Lantern Row.lrc", "01 Lantern Row.LRC", "01 Lantern Row.m4a"])
    }

    @Test func ambiguousOrNonExactLyricsStayVisible() {
        let track = item("Same.mp3")
        let sidecar = item("Same.lrc")
        let listings = [
            [track, item("Same.flac"), sidecar],
            [track, sidecar, item("Same.LRC")],
            [track, sidecar, sidecar],
            [track, item("same.lrc"), item("Same.LrC")],
            [track, item("Same.lrc", isDir: true)],
            [track, item("Same.lrc", path: "Other/Same.lrc")],
            [item("Café.m4a"), item("Cafe\u{301}.lrc")]
        ]
        for listing in listings {
            let links = MusicLyricsLinks(listing: listing)
            #expect(!links.hasSidecar(for: listing[0]))
            #expect(!listing.contains(where: links.hides))
        }
    }

    @Test func differentlyCasedTracksCanShareOneSidecarOnAFoldingSource() {
        // Both audio files can coexist because their extensions differ. Model
        // case-insensitive lookup: both resolver candidate sets can open one LRC.
        let tracks = [item("Lantern.m4a"), item("lantern.flac")]
        let sidecar = item("Lantern.lrc")
        let listing = tracks + [sidecar]
        for track in tracks {
            let probes = LyricsSidecar.candidates(for: track.name)
            #expect(probes.contains { $0.caseInsensitiveCompare(sidecar.name) == .orderedSame })
            #expect(probes.contains(sidecar.name) == (track.id == tracks[0].id))
        }

        for source in [MusicLyricsLinks.Source.local, .connection] {
            let links = MusicLyricsLinks(listing: listing, source: source)
            #expect(!tracks.contains(where: links.hasSidecar))
            #expect(links.visibleItems(in: listing).map(\.id) == listing.map(\.id))
            #expect(!links.hidesFile(named: sidecar.name))
        }
    }

    @Test func uncertainConnectionsKeepEvenApparentlyUniqueSidecarsVisible() {
        let track = item("Lantern.m4a")
        let sidecar = item("Lantern.lrc")
        let listing = [track, sidecar]
        let links = MusicLyricsLinks(listing: listing, source: .connection)
        #expect(!links.hasSidecar(for: track))
        #expect(links.visibleItems(in: listing).map(\.id) == listing.map(\.id))
        #expect(!links.hidesFile(named: sidecar.name))
    }

    @Test func foldingOnlyVetoesLinksAndNeverCreatesThem() {
        let track = item("Lantern.m4a")
        let exact = item("Lantern.LRC")
        let alias = item("lantern.LrC")
        let unique = MusicLyricsLinks(listing: [track, exact])
        #expect(unique.hasSidecar(for: track))
        #expect(unique.hides(exact))

        for listing in [[track, alias], [track, exact, alias]] {
            let links = MusicLyricsLinks(listing: listing)
            #expect(!links.hasSidecar(for: track))
            #expect(links.visibleItems(in: listing).map(\.id) == listing.map(\.id))
        }
    }

    @Test func replacingListingDoesNotReuseLinksForSameNamedTracks() {
        let track = item("Same.mp3") // Same identity within each directory-rooted listing.
        let sidecar = item("Same.lrc")
        let renamed = item("Renamed.lrc")
        #expect(MusicLyricsLinks(listing: [track, sidecar]).hasSidecar(for: track))
        #expect(!MusicLyricsLinks(listing: [track]).hasSidecar(for: track)) // Same name in another folder/server.
        let refreshed = MusicLyricsLinks(listing: [track, renamed])
        #expect(!refreshed.hasSidecar(for: track))
        #expect(!refreshed.hides(renamed))
    }

    private func item(_ name: String, path: String? = nil, isDir: Bool = false) -> EngineItem {
        EngineItem(name: name, path: path ?? name, isDir: isDir, size: 0, hasSize: true)
    }

    @Test @MainActor func identicalListingNamesAndSizesDoNotShareCoverOrTags() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MediaDetailsCache(directory: root, capacity: 2 << 20)
        let first = cover(.red)
        let second = cover(.blue)
        let name = "Same.mp3"
        let item = EngineItem(name: name, path: name, isDir: false, size: 4096, hasSize: true, modTime: "2026-11-01T00:00:00Z")
        let a = FileRef(item, location: .local, directory: "Alpha")
        let b = FileRef(item, location: .local, directory: "Beta")
        let other = FileRef(item, location: .connection(UUID()), directory: "Alpha")
        let updated = FileRef(location: .local, directory: a.directory, name: name, size: a.size, modTime: "2026-11-02T00:00:00Z")
        let noArt = FileRef(item, location: .local, directory: "No Art")
        func oldKey(for file: FileRef) -> String {
            // Engine's directory-rooted listing supplies "Same.mp3" for both.
            MediaDetailsCache.key(location: file.location, path: name, size: file.size, modTime: file.modTime)
        }
        #expect(oldKey(for: a) == oldKey(for: b))
        #expect(Set([a, b, other, updated, noArt].map(\.musicCacheKey)).count == 5)
        let firstThumb = try #require(MusicArtwork.thumbnail(first, pixels: 192))
        let secondThumb = try #require(MusicArtwork.thumbnail(second, pixels: 192))
        cache.store(MediaRecord(details: MediaDetails(title: "First"), thumbnail: firstThumb), for: a.musicCacheKey)
        cache.store(MediaRecord(details: MediaDetails(title: "Second"), thumbnail: secondThumb), for: b.musicCacheKey)
        #expect(cache.record(for: a.musicCacheKey)?.thumbnail == firstThumb)
        #expect(cache.record(for: b.musicCacheKey)?.thumbnail == secondThumb)
        #expect(cache.record(for: a.musicCacheKey)?.details.title == "First")
        #expect(cache.record(for: b.musicCacheKey)?.details.title == "Second")
        #expect(cache.record(for: other.musicCacheKey) == nil)
        #expect(cache.record(for: updated.musicCacheKey) == nil)
        // Playback on a non-local URL can use existing data but does not open
        // the URL for fallback. The no-art track must never borrow either image.
        let unopenedURL = URL(string: "http://127.0.0.1:1/not-opened")!
        #expect(await MusicArtwork.forPlayback(embedded: nil, from: unopenedURL, cacheKey: a.musicCacheKey, cache: cache) != nil)
        #expect(await MusicArtwork.forPlayback(embedded: Data([0xff, 0xd8]), from: unopenedURL, cacheKey: b.musicCacheKey, cache: cache) != nil)
        #expect(await MusicArtwork.forPlayback(embedded: nil, from: unopenedURL, cacheKey: noArt.musicCacheKey, cache: cache) == nil)
    }

    @Test func remoteCoverFallbackUsesOnlyThePlayingWebDAVFLAC() throws {
        let track = FileRef(location: .connection(UUID()), directory: "Music", name: "Song.FLAC", size: 120_000, handle: "Original.FLAC")
        let dav = EngineSpec(kind: "webdav", root: "Start/Music")
        let fallback = try #require(MusicArtwork.WebDAVFLAC.forPlayback(spec: dav, file: track, size: 200_000))
        let source = try #require(fallback.source as? EngineRangeSource)
        #expect(source.spec.root == dav.root)
        #expect(source.name == track.openPath)
        #expect(fallback.size == 200_000) // Use the open stream's size, not the listing's.
        #expect(source.expectedSize == fallback.size)
        for kind in ["local", "telegram", "smb", "sftp", "ftp", "s3"] {
            #expect(MusicArtwork.WebDAVFLAC.forPlayback(spec: EngineSpec(kind: kind), file: track, size: 200_000) == nil)
        }
        for name in ["Song.mp3", "Song.m4a", "Song.mp4"] {
            let other = FileRef(location: track.location, directory: track.directory, name: name, size: nil)
            #expect(MusicArtwork.WebDAVFLAC.forPlayback(spec: dav, file: other, size: 200_000) == nil)
        }
        let unavailableSizes: [Int64?] = [nil, 0, 1]
        for size in unavailableSizes {
            #expect(MusicArtwork.WebDAVFLAC.forPlayback(spec: dav, file: track, size: size) == nil)
        }
    }

    @Test @MainActor func remoteCoverRunsOnlyAfterUsableNativeAndMatchingCacheMiss() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MediaDetailsCache(directory: root, capacity: 2 << 20)
        let source = ArtworkPrefixSource(bytes: flacHeader(cover(.green, side: 16)), size: 400_000)
        let fallback = MusicArtwork.WebDAVFLAC(source: source, size: 400_000)
        let url = URL(string: "http://127.0.0.1:1/not-opened.flac")!
        let cached = try #require(MusicArtwork.thumbnail(cover(.blue, side: 24), pixels: 192))
        cache.store(MediaRecord(details: MediaDetails(title: "Warm"), thumbnail: cached), for: "warm")
        cache.store(MediaRecord(details: MediaDetails(title: "No thumbnail"), thumbnail: nil), for: "negative")
        let badImage = Data([0xff, 0xd8])
        cache.store(MediaRecord(details: MediaDetails(title: "Bad thumbnail"), thumbnail: badImage), for: "corrupt")

        let native = await MusicArtwork.forPlayback(embedded: cover(.red), from: url, cacheKey: "warm", webDAVFLAC: fallback,
                                                    remoteOnline: { false }, cache: cache)
        #expect(native?.cgImage?.width == 32)
        let warm = await MusicArtwork.forPlayback(embedded: badImage, from: url, cacheKey: "warm", webDAVFLAC: fallback,
                                                  remoteOnline: { false }, cache: cache)
        #expect(warm?.cgImage?.width == 24)
        let warmOnline = await MusicArtwork.forPlayback(embedded: nil, from: url, cacheKey: "warm", webDAVFLAC: fallback, cache: cache)
        #expect(warmOnline?.cgImage?.width == 24)
        #expect(await MusicArtwork.forPlayback(embedded: nil, from: url, cacheKey: nil, webDAVFLAC: fallback, remoteOnline: { false }, cache: cache) == nil)
        #expect(await MusicArtwork.forPlayback(embedded: nil, from: url, cacheKey: nil, allowHeaderFallback: false, webDAVFLAC: fallback, cache: cache) == nil)
        #expect(await source.requestedLengths.isEmpty)

        for key in ["cold", "negative", "corrupt"] {
            let art = await MusicArtwork.forPlayback(embedded: nil, from: url, cacheKey: key, webDAVFLAC: fallback, cache: cache)
            #expect(art?.cgImage?.width == 16)
        }
        #expect(await source.requestedLengths == Array(repeating: MediaLimits.audioWindow, count: 3))
        #expect(cache.record(for: "cold") == nil)
        #expect(cache.record(for: "negative")?.details.title == "No thumbnail")
        #expect(cache.record(for: "negative")?.thumbnail == nil)
        #expect(cache.record(for: "corrupt")?.thumbnail == badImage)
    }

    @Test @MainActor func remoteCoverUsesOnlyOneBoundedPrefixEvenIfRangeIsIgnored() async {
        let window = MediaLimits.audioWindow
        let art = cover(.green, side: 16)
        let tagged = flacHeader(art)
        // An ignored Range may start at zero and return more; simulate a
        // picture block crossing the bound and ensure we do not consume it.
        let beyondWindow = flacHeader(art, padding: window)
        let url = URL(string: "http://127.0.0.1:1/not-opened.flac")!
        let cases: [(bytes: [UInt8], reportedSize: Int64?, streamSize: Int64, length: Int, hasArt: Bool)] = [
            (tagged, 400_000, 400_000, window, true),
            (beyondWindow, 400_000, 400_000, window, false),
            (flacHeader(nil), 400_000, 400_000, window, false),
            (tagged, 10_000, 10_000, 9_999, true),
            (tagged, 11_000, 10_000, 9_999, false),
            (tagged, nil, 10_000, 9_999, false),
        ]
        for sample in cases {
            let source = ArtworkPrefixSource(bytes: sample.bytes, size: sample.reportedSize)
            let fallback = MusicArtwork.WebDAVFLAC(source: source, size: sample.streamSize)
            let result = await MusicArtwork.forPlayback(embedded: nil, from: url, cacheKey: nil, webDAVFLAC: fallback)
            #expect((result != nil) == sample.hasArt)
            #expect(await source.requestedLengths == [sample.length])
        }
    }

    @Test @MainActor func cancelledRemoteCoverDoesNotReturnArtwork() async {
        let source = ArtworkPrefixSource(bytes: flacHeader(cover(.green)), size: 400_000, cancelDuringRead: true)
        let fallback = MusicArtwork.WebDAVFLAC(source: source, size: 400_000)
        let url = URL(string: "http://127.0.0.1:1/not-opened.flac")!
        let task = Task {
            await MusicArtwork.forPlayback(embedded: nil, from: url, cacheKey: nil, webDAVFLAC: fallback)
        }
        #expect(await task.value == nil)
        #expect(await source.requestedLengths == [MediaLimits.audioWindow])
    }

    /// A minimal native FLAC metadata prefix; the parser needn't see audio frames.
    private func flacHeader(_ artwork: Data?, padding: Int = 0) -> [UInt8] {
        var bytes = Array("fLaC".utf8)
        func appendBlock(_ type: UInt8, _ body: [UInt8]) {
            bytes += [type, UInt8(truncatingIfNeeded: body.count >> 16), UInt8(truncatingIfNeeded: body.count >> 8), UInt8(truncatingIfNeeded: body.count)]
            bytes += body
        }
        func be32(_ n: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: n >> $0) } }
        appendBlock(artwork == nil ? 0x80 : 0, Array(repeating: 0, count: 34))
        if let artwork {
            if padding > 0 { appendBlock(1, Array(repeating: 0, count: padding)) }
            let mime = Array("image/png".utf8)
            var picture = be32(3) + be32(mime.count) + mime + be32(0)
            picture += be32(16) + be32(16) + be32(24) + be32(0)
            picture += be32(artwork.count) + Array(artwork)
            appendBlock(0x86, picture)
        }
        return bytes
    }

    private actor ArtworkPrefixSource: ByteRangeSource {
        let bytes: [UInt8]
        let size: Int64?
        let cancelDuringRead: Bool
        private(set) var requestedLengths: [Int] = []

        init(bytes: [UInt8], size: Int64?, cancelDuringRead: Bool = false) {
            self.bytes = bytes
            self.size = size
            self.cancelDuringRead = cancelDuringRead
        }

        func read(offset: Int64, length: Int) async throws -> RangeChunk {
            #expect(offset == 0)
            requestedLengths.append(length)
            // Model the bridge returning successfully despite Swift cancellation.
            if cancelDuringRead { withUnsafeCurrentTask { $0?.cancel() } }
            return RangeChunk(bytes: bytes, fileSize: size)
        }
    }

    @Test @MainActor func embeddedArtIsDownsampledAndMediaPlayerCanAskOffMain() async throws {
        let data = cover(.red, side: 1024)
        let url = URL(fileURLWithPath: "/nonexistent-fixture.mp3")
        let image = try #require(await MusicArtwork.forPlayback(embedded: data, from: url, cacheKey: nil))
        #expect(image.cgImage?.width == MusicArtwork.playerPixels)
        #expect(image.cgImage?.height == MusicArtwork.playerPixels)
        #expect(MusicArtwork.thumbnail(Data([0xff, 0xd8]), pixels: 192) == nil)
        #expect(MusicArtwork.thumbnail(Data(count: MusicArtwork.inputLimit + 1), pixels: 192) == nil)
        let returnedCover = await Task.detached {
            PlaybackController.nowPlayingArtwork(image).image(at: CGSize(width: 96, height: 96))?.cgImage?.width
        }.value
        #expect(returnedCover == MusicArtwork.playerPixels)
    }

    #if DEBUG
    @Test @MainActor func nativeArtworkCatalogAndPlaybackFromInventedTracks() async throws {
        let model = AppModel()
        let directory = "MusicPresentationTests-" + UUID().uuidString
        let root = model.localRoot.appending(path: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MediaDetailsCache(directory: root.appending(path: "Cache"), capacity: 2 << 20)
        var files: [FileRef] = []
        let fixtures: [(String, Data?)] = [("Cover.m4a", cover(.orange)), ("No Cover.m4a", nil)]
        for (name, data) in fixtures {
            let url = root.appending(path: name)
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = "Invented title.m4a" as NSString
            var metadata: [AVMetadataItem] = [title]
            if let data {
                let art = AVMutableMetadataItem()
                art.identifier = .iTunesMetadataCoverArt
                art.dataType = kCMMetadataBaseDataType_PNG as String
                art.value = data as NSData
                metadata.append(art)
            }
            try await DebugMediaFixtures.writeAudio(to: url, seconds: 6, frequency: 440, tags: metadata)
            try Data("[00:01]Invented line".utf8).write(to: url.deletingPathExtension().appendingPathExtension("lrc"))
            let item = FileRef(location: .local, directory: directory, name: name, size: nil)
            files.append(item)
            let asset = AVURLAsset(url: url)
            let tags = await SongMetadata.load(from: asset)
            #expect(tags.title == "Invented title.m4a")
            let image = await MusicArtwork.forPlayback(embedded: tags.artwork, from: url, cacheKey: nil)
            #expect((image != nil) == (data != nil))
            let catalog = await MediaLoader.load(kind: .music, source: .local(url), key: item.musicCacheKey, cache: cache)
            #expect((catalog?.record.thumbnail != nil) == (data != nil))
            #expect(catalog?.record.details.title == "Invented title.m4a")
        }
        let playback = PlaybackController(model: model)
        defer { playback.close() }
        playback.start(files, at: 0)
        #expect(await wait { playback.phase == .ready && playback.artwork != nil })
        playback.pause()
        #expect(playback.title == "Invented title.m4a")
        playback.next()
        #expect(playback.artwork == nil)
        #expect(await wait { playback.phase == .ready })
        #expect(playback.artwork == nil)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil)
        playback.close()
        #expect(playback.artwork == nil)
    }

    @MainActor
    private func wait(until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }
    #endif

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
