import AVFoundation
import Foundation
import MediaPlayer
import Testing
import UIKit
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
