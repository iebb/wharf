import Testing
@testable import Wharf

struct PlayerSectionTests {
    @Test func onlyOfferUsableDestinations() {
        #expect(PlayerSection.available(lyrics: true, queue: true) == [.cover, .lyrics, .queue])
        #expect(PlayerSection.available(lyrics: false, queue: true) == [.cover, .queue])
        #expect(PlayerSection.available(lyrics: true, queue: false) == [.cover, .lyrics])
        #expect(PlayerSection.available(lyrics: false, queue: false) == [.cover])
    }

    @Test func thePreviousLabelAndPlaybackUseTheSameBoundary() {
        #expect(PreviousTrackAction.resolve(canSeek: true, elapsed: 3, index: 2) == .previous)
        #expect(PreviousTrackAction.resolve(canSeek: true, elapsed: 3.01, index: 2) == .restart)
        #expect(PreviousTrackAction.resolve(canSeek: true, elapsed: 0, index: 0) == .restart)
        #expect(PreviousTrackAction.resolve(canSeek: true, elapsed: 0, index: nil) == .restart)
        #expect(PreviousTrackAction.resolve(canSeek: false, elapsed: 15, index: 1) == .previous)
        #expect(PreviousTrackAction.resolve(canSeek: false, elapsed: 15, index: nil) == .disabled)
    }

    @Test func pauseSurvivesRepeatedSkipsIncludingBeforeReady() {
        var intent = TrackChangeIntent()
        intent.setPlaying(true)
        #expect(intent.continueAfterSkip(ready: true, paused: false))
        #expect(intent.continueAfterSkip(ready: false, paused: true))
        #expect(!intent.continueAfterSkip(ready: true, paused: true))
        intent.setPlaying(false)
        #expect(!intent.continueAfterSkip(ready: false, paused: true))
        #expect(!intent.continueAfterSkip(ready: true, paused: false))
        intent.setPlaying(true)
        #expect(intent.continueAfterSkip(ready: true, paused: false))
    }
}
