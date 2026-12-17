import Foundation
import Testing
import UIKit
@testable import Wharf

@MainActor
struct CachedMusicPresentationTests {
    private func track(title: String? = nil, artist: String? = nil, duration: Double? = nil,
                       cachedAt: TimeInterval = 1_700_000_000, cover: Data? = nil) -> CachedMusicTrack {
        CachedMusicTrack(id: UUID(), filename: "Track.flac", insertedAt: Date(timeIntervalSince1970: cachedAt),
                         title: title, artist: artist, duration: duration, thumbnail: cover)
    }

    private func jpeg(_ color: UIColor, side: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: side, height: side)
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    @Test func sameFilenameHasSeparateSleevesTitlesAndSpokenValuesBeforePlay() throws {
        let east = track(title: "Morning Ferry", artist: "June", duration: 40, cover: jpeg(.red, side: 20))
        let west = track(title: "Signal Hill", artist: "June", duration: 24, cover: jpeg(.blue, side: 30))
        let rows = CachedMusicTrack.identified([west, east])
        #expect(rows.map(\.id) == [west.id, east.id])
        #expect(rows.map(\.title) == ["Signal Hill", "Morning Ferry"])
        #expect(rows[0].image?.size.width == 30)
        #expect(rows[1].image?.size.width == 20)
        #expect(rows[1].duration == MediaText.duration(40))
        let seconds = try #require(MediaText.spokenDuration(40))
        #expect(rows[1].spokenIdentity == "Morning Ferry, June, \(seconds)")
        #expect(rows.allSatisfy { $0.distinction == nil })

        let request = CachedMusicRequest(track: east.id)
        let confirmation = try #require(request.resolve(in: rows, current: request))
        #expect(confirmation.spokenIdentity == rows[1].spokenIdentity)
        #expect(confirmation.thumbnail == east.thumbnail)
        let remaining = CachedMusicTrack.identified([west, track(title: "After the Rain")])
        #expect(request.resolve(in: remaining, current: request) == nil)
        #expect(remaining[0].thumbnail == west.thumbnail)
        #expect(remaining[1].image == nil)
    }

    @Test func blankTagsAndUnreadablePictureDoNotProduceFalseMetadata() {
        let row = track(title: " \n", artist: " ", duration: .nan, cover: Data([0, 1, 2]))
        #expect(row.title == "Track")
        #expect(row.artist == nil)
        #expect(row.duration == nil)
        #expect(row.image == nil)
        #expect(row.spokenIdentity == "Track")
        #expect(track(duration: .infinity).spokenDetail.isEmpty)
        #expect(track(duration: 0).spokenDetail.isEmpty)
    }

    @Test func collidingTagsUseSpokenDurationThenCachedTimeAndStableTieBreaks() throws {
        let first = track(title: "Harbor", artist: "June", duration: 90.1)
        let second = track(title: "Harbor", artist: "June", duration: 90.2)
        let later = track(title: "Harbor", artist: "June", duration: 90, cachedAt: 1_700_001_000)
        let longer = track(title: "Harbor", artist: "June", duration: 120)
        let rows = CachedMusicTrack.identified([first, second, later, longer])
        #expect(Set(rows.map(\.spokenIdentity)).count == 4)
        #expect(Set(rows.compactMap(\.distinction)).count == 3)
        #expect(rows[3].distinction == nil)
        let reordered = CachedMusicTrack.identified([longer, later, second, first])
        #expect(reordered.map(\.spokenIdentity) == Array(rows.reversed()).map(\.spokenIdentity))
        let request = CachedMusicRequest(track: first.id)
        let confirmation = try #require(request.resolve(in: reordered, current: request))
        #expect(confirmation.distinction == rows[0].distinction)
        #expect(confirmation.spokenIdentity == rows[0].spokenIdentity)
        #expect(!confirmation.spokenIdentity.contains(first.id.uuidString))
    }

    @Test func removalRequiresTheCurrentRequestAndTheExactLiveCopy() {
        let original = track()
        let other = track()
        let duplicates = CachedMusicTrack.identified([original, other])
        #expect(duplicates[0].distinction != duplicates[1].distinction)
        let request = CachedMusicRequest(track: original.id)
        let retry = CachedMusicRequest(track: original.id)
        #expect(request.resolve(in: duplicates, current: nil) == nil)
        #expect(request.resolve(in: duplicates, current: retry) == nil)
        #expect(request.resolve(in: [other], current: request) == nil)
        #expect(request.resolve(in: [], current: request) == nil)
        let remaining = CachedMusicTrack.identified([duplicates[1]])
        #expect(remaining[0].id == other.id)
        #expect(remaining[0].spokenIdentity == "Track")
    }
}
