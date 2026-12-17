import Foundation
import Testing
@testable import Wharf

private func file(_ name: String, modTime: String? = nil) -> EngineItem {
    EngineItem(name: name, path: "Media/" + name, isDir: false, size: 10, hasSize: true, modTime: modTime)
}

private func folder(_ name: String) -> EngineItem {
    EngineItem(name: name, path: "Media/" + name, isDir: true, size: 0, hasSize: false)
}

struct MediaClassifierTests {
    @Test func photoFolderNeedsSeventyPercentAndFourFiles() {
        let photos = ["a.jpg", "b.heic", "c.png", "d.JPG"].map { file($0) }
        #expect(MediaClassifier.automaticKind(photos) == .photos)
        #expect(MediaClassifier.automaticKind(Array(photos.prefix(3))) == nil)
        // 7 of 10 files is enough; 6 of 10 isn't.
        let seven = (0..<7).map { file("p\($0).jpg") } + (0..<3).map { file("d\($0).pdf") }
        let six = (0..<6).map { file("p\($0).jpg") } + (0..<4).map { file("d\($0).pdf") }
        #expect(MediaClassifier.automaticKind(seven) == .photos)
        #expect(MediaClassifier.automaticKind(six) == nil)
    }

    @Test func foldersDontCount() {
        let items = (0..<4).map { file("s\($0).mp3") } + (0..<20).map { folder("Album \($0)") }
        #expect(MediaClassifier.automaticKind(items) == .music)
        let videos = ["a.mp4", "b.mov", "c.m4v", "d.mkv", "notes.txt"].map { file($0) }
        #expect(MediaClassifier.automaticKind(videos) == .videos)
    }

    @Test func mixedFolderKeepsLayout() {
        let items = ["a.jpg", "b.jpg", "c.mp3", "d.mp3", "e.mp4"].map { file($0) }
        #expect(MediaClassifier.presentation(choice: .automatic, items: items, fallback: .grid) == .grid)
        #expect(MediaClassifier.presentation(choice: .automatic, items: items, fallback: .list) == .list)
        #expect(MediaClassifier.presentation(choice: .music, items: items, fallback: .list) == .media(.music))
        // A hand-picked List wins over a photo folder.
        let photos = (0..<5).map { file("p\($0).jpg") }
        #expect(MediaClassifier.presentation(choice: .list, items: photos, fallback: .grid) == .list)
    }
}

struct FolderViewStoreTests {
    @Test func choiceIsPerFolderAndAutomaticDeletesIt() throws {
        let defaults = try #require(UserDefaults(suiteName: "MediaViewsTests.\(UUID().uuidString)"))
        let store = FolderViewStore(defaults: defaults)
        let id = UUID()
        store.setChoice(.music, .connection(id), path: "Songs")
        #expect(store.choice(.connection(id), path: "Songs") == .music)
        #expect(store.choice(.connection(id), path: "Other") == .automatic)
        #expect(store.choice(.local, path: "Songs") == .automatic)
        store.setChoice(.automatic, .connection(id), path: "Songs")
        #expect(store.choice(.connection(id), path: "Songs") == .automatic)
        #expect(defaults.dictionaryRepresentation().keys.allSatisfy { !$0.hasPrefix("folderView.choice.") })
    }

    @Test func photoLevelIsClamped() throws {
        let defaults = try #require(UserDefaults(suiteName: "MediaViewsTests.\(UUID().uuidString)"))
        let store = FolderViewStore(defaults: defaults)
        #expect(store.photoLevel(.local, path: "") == PhotoDensity.defaultLevel)
        store.setPhotoLevel(9, .local, path: "")
        #expect(store.photoLevel(.local, path: "") == PhotoDensity.targets.count - 1)
    }
}

struct PhotoDensityTests {
    @Test func iPhoneColumnsRunThreeToSeven() {
        #expect(PhotoDensity.targets.indices.map { PhotoDensity.columns(width: 393, level: $0) } == [3, 4, 5, 7])
        #expect(PhotoDensity.columns(width: 393, level: PhotoDensity.defaultLevel) == 4)
        #expect(PhotoDensity.columns(width: 874, level: 0) > 3)
        #expect(PhotoDensity.columns(width: 1, level: 0) == 1)
    }
}

struct MediaOrderingTests {
    @Test func photosNewestFirstByMonthWithNoDateLast() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let items = [
            file("old.jpg", modTime: "2025-03-10T10:00:00Z"),
            file("nodate.jpg"),
            file("new.jpg", modTime: "2026-01-01T10:00:00Z"),
            file("taken.jpg", modTime: "2026-11-20T10:00:00Z"),
        ]
        // The date read from the photo wins over its modification date.
        let known = ["Media/taken.jpg": MediaDetails(date: try! Date("2024-06-01T10:00:00Z", strategy: .iso8601))]
        let sections = MediaOrdering.photos(items, sort: MediaSortState(), known: known, calendar: calendar)
        #expect(sections.map { $0.items.map(\.name) } == [["new.jpg"], ["old.jpg"], ["taken.jpg"], ["nodate.jpg"]])
        #expect(sections.last?.id == "none")
    }

    /// Harbour Photos after Clear Thumbnails: until capture dates are read,
    /// every photo has the same modification date, so they sit in one month in
    /// name order; then they move to their own months, newest first. Lines
    /// keyed by their first photo alone kept their identity across that move
    /// ("IMG_4104" and "IMG_4108" start a line in both), and the lazy stack
    /// reused the old lines: 18 tiles for 14 photos. A line that changes must
    /// be a new line.
    @Test func photoLinesChangeIdentityWhenTheirPhotosChange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let names = (4100...4113).map { "IMG_\($0).jpg" }
        let items = names.map { file($0, modTime: "2026-12-08T20:00:00Z") }
        var known: [String: MediaDetails] = [:]
        for (index, name) in names.enumerated() {
            let month = index < 4 ? 9 : (index < 9 ? 10 : 11)
            let stamp = String(format: "2026-%02d-%02dT10:00:00Z", month, index + 1)
            known["Media/" + name] = MediaDetails(date: try Date(stamp, strategy: .iso8601))
        }
        func lines(_ sections: [MediaOrdering.PhotoSection]) -> [FolderGrid.Line<EngineItem>] {
            sections.flatMap { MediaOrdering.lines($0, columns: 4) }
        }
        let loading = lines(MediaOrdering.photos(items, sort: MediaSortState(), known: [:], calendar: calendar))
        let read = MediaOrdering.photos(items, sort: MediaSortState(), known: known, calendar: calendar)
        let settled = lines(read)

        #expect(loading.map { $0.items.map(\.name) }.first == ["IMG_4100.jpg", "IMG_4101.jpg", "IMG_4102.jpg", "IMG_4103.jpg"])
        #expect(read.map(\.items.count) == [5, 5, 4])
        #expect(settled.map { $0.items.map(\.name) } == [
            ["IMG_4113.jpg", "IMG_4112.jpg", "IMG_4111.jpg", "IMG_4110.jpg"], ["IMG_4109.jpg"],
            ["IMG_4108.jpg", "IMG_4107.jpg", "IMG_4106.jpg", "IMG_4105.jpg"], ["IMG_4104.jpg"],
            ["IMG_4103.jpg", "IMG_4102.jpg", "IMG_4101.jpg", "IMG_4100.jpg"],
        ])
        // The case that went wrong: lines starting with the same photo before and after.
        let sharedFirst = Set(loading.compactMap(\.items.first?.path)).intersection(settled.compactMap(\.items.first?.path))
        #expect(sharedFirst == ["Media/IMG_4104.jpg", "Media/IMG_4108.jpg"])
        // Every line is unique, and an identity seen in both layouts has the same photos.
        #expect(Set(settled.map(\.id)).count == settled.count)
        let before = Dictionary(uniqueKeysWithValues: loading.map { ($0.id, $0.items.map(\.path)) })
        for line in settled {
            if let photos = before[line.id] { #expect(photos == line.items.map(\.path)) }
        }
        #expect(Set(loading.map(\.id)).isDisjoint(with: settled.map(\.id)))
        // Unchanged photos keep their line's identity, so nothing redraws needlessly.
        #expect(lines(read).map(\.id) == settled.map(\.id))
    }

    @Test func tracksByTitleFallBackToFileNameAndUnknownArtistsSortLast() {
        let items = ["03.mp3", "01.mp3", "02.mp3"].map { file($0) }
        let known: [String: MediaDetails] = [
            "Media/03.mp3": MediaDetails(title: "Alpha", artist: "Zed"),
            "Media/01.mp3": MediaDetails(title: "Charlie"),
        ]
        var sort = MediaSortState()
        sort.musicKey = .title
        #expect(MediaOrdering.tracks(items, sort: sort, known: known).map(\.name) == ["02.mp3", "03.mp3", "01.mp3"])
        sort.musicKey = .artist
        #expect(MediaOrdering.tracks(items, sort: sort, known: known).first?.name == "03.mp3")
        sort.musicDirection = .descending
        #expect(MediaOrdering.tracks(items, sort: sort, known: known).first?.name == "03.mp3")
    }

    @Test func albumsGroupInDiscAndTrackOrder() {
        let items = ["b.mp3", "a.mp3", "c.mp3", "x.mp3"].map { file($0) }
        let known: [String: MediaDetails] = [
            "Media/a.mp3": MediaDetails(artist: "Band", album: "Live", track: 2, disc: 1, year: 2020),
            "Media/b.mp3": MediaDetails(artist: "Band", album: "Live", track: 1, disc: 2),
            "Media/c.mp3": MediaDetails(artist: "Band", album: "Live", track: 1, disc: 1),
        ]
        let groups = MediaOrdering.albums(items, sort: MediaSortState(groupByAlbum: true), known: known)
        #expect(groups.map(\.album) == ["Live", nil])
        #expect(groups[0].tracks.map(\.name) == ["c.mp3", "a.mp3", "b.mp3"])
        #expect(groups[0].artist == "Band")
        #expect(groups[0].year == 2020)
    }

    @Test func tagSortsNeedEveryTrack() {
        var sort = MediaSortState()
        #expect(!sort.needsAllTags)
        sort.musicKey = .album
        #expect(sort.needsAllTags)
        sort = MediaSortState(groupByAlbum: true)
        #expect(sort.needsAllTags)
    }
}

struct MediaTextTests {
    @Test func unknownDurationShowsNothing() {
        #expect(MediaText.duration(nil) == nil)
        #expect(MediaText.duration(0) == nil)
        #expect(MediaText.duration(.nan) == nil)
        #expect(MediaText.duration(192) != nil)
    }
}

struct MediaHeaderParserTests {
    private func syncsafe(_ value: Int) -> [UInt8] {
        [UInt8((value >> 21) & 0x7F), UInt8((value >> 14) & 0x7F), UInt8((value >> 7) & 0x7F), UInt8(value & 0x7F)]
    }

    private func frame(_ id: String, _ text: String) -> [UInt8] {
        let body: [UInt8] = [3] + Array(text.utf8)
        return Array(id.utf8) + [0, 0, 0, UInt8(body.count)] + [0, 0] + body
    }

    @Test func id3v23TextFrames() {
        let frames = frame("TIT2", "Song") + frame("TPE1", "Artist") + frame("TALB", "Album") + frame("TRCK", "3/12") + frame("TYER", "1999")
        let tag: [UInt8] = Array("ID3".utf8) + [3, 0, 0] + syncsafe(frames.count) + frames
        #expect(ID3Reader.tagSize(tag) == tag.count)
        let tags = ID3Reader.parse(tag)
        #expect(tags.title == "Song")
        #expect(tags.artist == "Artist")
        #expect(tags.album == "Album")
        #expect(tags.track == 3)
        #expect(tags.year == 1999)
        #expect(tags.artwork == nil)
    }

    @Test func truncatedTagKeepsEarlierFrames() {
        let frames = frame("TIT2", "Song") + frame("TPE1", "Artist")
        let tag: [UInt8] = Array("ID3".utf8) + [3, 0, 0] + syncsafe(frames.count + 4000) + frames
        #expect(ID3Reader.parse(tag).title == "Song")
        #expect(ID3Reader.parse(Array("NOPE".utf8)) == AudioTags())
    }

    @Test func exifDateUsesItsOffset() throws {
        let date = try #require(ExifReader.parseDate("2026:11:26 14:03:00", offset: "+02:00"))
        #expect(date == (try Date("2026-11-26T12:03:00Z", strategy: .iso8601)))
        #expect(ExifReader.parseDate("0000:00:00 00:00:00") == nil)
        #expect(ExifReader.parseDate("2026") == nil)
    }
}

struct MediaDetailsCacheTests {
    private func makeCache(capacity: Int64) -> MediaDetailsCache {
        MediaDetailsCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent("MediaCacheTests-\(UUID().uuidString)"), capacity: capacity)
    }

    @Test func keyChangesWhenTheFileChanges() {
        let a = MediaDetailsCache.key(location: .local, path: "a.jpg", size: 10, modTime: "2026-01-01T00:00:00Z")
        #expect(a == MediaDetailsCache.key(location: .local, path: "a.jpg", size: 10, modTime: "2026-01-01T00:00:00Z"))
        #expect(a != MediaDetailsCache.key(location: .local, path: "a.jpg", size: 11, modTime: "2026-01-01T00:00:00Z"))
        #expect(a != MediaDetailsCache.key(location: .connection(UUID()), path: "a.jpg", size: 10, modTime: "2026-01-01T00:00:00Z"))
    }

    @Test func storesReadsAndClears() {
        let cache = makeCache(capacity: 1 << 20)
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let record = MediaRecord(details: MediaDetails(duration: 12, title: "T"), thumbnail: Data(repeating: 7, count: 100))
        cache.store(record, for: "k")
        let read = cache.record(for: "k")
        #expect(read?.details.title == "T")
        #expect(read?.details.hasThumbnail == true)
        #expect(read?.thumbnail == record.thumbnail)
        #expect(cache.totalBytes > 100)
        cache.clear()
        #expect(cache.record(for: "k") == nil)
        #expect(cache.totalBytes == 0)
    }

    @Test func evictsLeastRecentlyUsedPastTheCap() {
        let cache = makeCache(capacity: 3000)
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        for index in 0..<5 {
            cache.store(MediaRecord(details: MediaDetails(), thumbnail: Data(repeating: 1, count: 900)), for: "k\(index)")
        }
        #expect(cache.totalBytes <= 3000)
        #expect(cache.record(for: "k4") != nil)
        #expect(cache.record(for: "k0") == nil)
    }
}

struct AsyncLimiterTests {
    @Test func cancelledWaiterGivesUpItsPlace() async {
        let limiter = AsyncLimiter(1)
        #expect(await limiter.acquire())
        let waiter = Task { await limiter.acquire() }
        try? await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        #expect(await waiter.value == false)
        await limiter.release()
        #expect(await limiter.active == 0)
    }
}
