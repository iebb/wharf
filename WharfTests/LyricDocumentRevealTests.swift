import Foundation
import Testing
@testable import Wharf

@MainActor struct LyricDocumentRevealTests {
    @Test func waitsForActualContentOrRetryOnlyOnce() {
        let item = UUID()
        let ready = LyricsLoadState.loaded(TrackLyrics(contents: "North", source: "Song file"))
        for state in [ready, .failed] {
            var request = LyricDocumentReveal()
            request.open(item: item, blocked: false)
            let revealed1 = request.take(item: item, state: .idle)
            #expect(!revealed1)
            let revealed2 = request.take(item: item, state: .loading)
            #expect(!revealed2)
            let revealed3 = request.take(item: item, state: state)
            #expect(revealed3)
            let revealed4 = request.take(item: item, state: ready)
            #expect(!revealed4)
        }
    }

    @Test func noSurpriseJumpAfterAUserActionOrSongChange() {
        let item = UUID()
        var request = LyricDocumentReveal()
        request.open(item: item, blocked: true)
        let revealed5 = request.take(item: item, state: .failed)
        #expect(!revealed5)
        request.open(item: item, blocked: false)
        request.cancel()
        let revealed6 = request.take(item: item, state: .failed)
        #expect(!revealed6)
        request.open(item: item, blocked: false)
        let revealed7 = request.take(item: UUID(), state: .failed)
        #expect(!revealed7)
        let revealed8 = request.take(item: item, state: .unavailable)
        #expect(!revealed8)
        let revealed9 = request.take(item: item, state: .failed)
        #expect(!revealed9)
    }

    @Test func rememberCurrentSongOnlyUntilBackToNow() {
        let reading = LyricReadingPosition()
        let item = UUID()
        reading.remember(123, for: item)
        #expect(reading.anchor(for: item) == .line(123))
        #expect(reading.anchor(for: UUID()) == nil)
        reading.returnFromKaraoke()
        #expect(reading.anchor(for: item) == nil)
    }
}
