import Testing
@testable import Wharf

struct PlayerSectionTests {
    @Test func onlyOfferUsableDestinations() {
        #expect(PlayerSection.available(lyrics: true, queue: true) == [.cover, .lyrics, .queue])
        #expect(PlayerSection.available(lyrics: false, queue: true) == [.cover, .queue])
        #expect(PlayerSection.available(lyrics: true, queue: false) == [.cover, .lyrics])
        #expect(PlayerSection.available(lyrics: false, queue: false) == [.cover])
    }

    @Test func openingOffersTheSameEligibleSectionsAsReady() {
        let opening = NowPlayingStatus(phase: .loading, buffering: false)
        let ready = NowPlayingStatus(phase: .ready, buffering: false)
        for status in [opening, ready] {
            #expect(status.sections(video: false, email: false, offline: false, hasOfflineLyrics: false) == [.cover, .lyrics, .queue])
            #expect(status.sections(video: true, email: false, offline: false, hasOfflineLyrics: false) == [.cover, .queue])
            #expect(status.sections(video: false, email: true, offline: false, hasOfflineLyrics: false) == [.cover])
            #expect(status.sections(video: false, email: false, offline: true, hasOfflineLyrics: false) == [.cover])
        }
        #expect(ready.sections(video: false, email: false, offline: true, hasOfflineLyrics: true) == [.cover, .lyrics])
    }

    @Test func onlyShowPendingLyricsWhenAudioIsReadyAndNotBuffering() {
        let words = LyricsLoadState.loaded(TrackLyrics(contents: "First line", source: "Song file"))
        let opening = NowPlayingStatus(phase: .loading, buffering: true)
        #expect(opening.wait == "Loading track…")
        #expect(opening.visibleLyrics(.idle) == .idle)
        #expect(opening.visibleLyrics(.loading) == .idle)
        #expect(opening.visibleLyrics(words) == .idle)

        let buffering = NowPlayingStatus(phase: .ready, buffering: true)
        #expect(buffering.wait == "Buffering…")
        #expect(buffering.visibleLyrics(.loading) == .idle)

        let ready = NowPlayingStatus(phase: .ready, buffering: false)
        #expect(ready.wait == nil)
        #expect(ready.visibleLyrics(.idle) == .idle)
        #expect(ready.visibleLyrics(.loading) == .loading)
        for result in [words, .instrumental, .unavailable, .failed] {
            #expect(ready.visibleLyrics(result) == result)
            #expect(buffering.visibleLyrics(result) == result)
        }
    }

    @Test func inactiveOrFailedAudioNeverShowsProgress() {
        for phase in [PlaybackController.Phase.idle, .failed(.unsupported)] {
            let status = NowPlayingStatus(phase: phase, buffering: true)
            #expect(status.wait == nil)
            #expect(status.visibleLyrics(.loading) == .idle)
        }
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
