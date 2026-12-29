import Foundation
import SwiftUI
import Testing
@testable import Wharf

struct PlayerSectionTests {
    @Test func landscapeColumnsUseTheSafePaneAndFitTheNativeTransport() throws {
        let cases: [(CGSize, CGFloat, CGFloat, CGFloat)] = [
            (CGSize(width: 832, height: 341), 313, 439, 24),
            (CGSize(width: 750, height: 303), 279, 391, 24),
            (CGSize(width: 688, height: 276), 252, 356, 23),
            (CGSize(width: 667, height: 299), 247, 340, 19),
            (CGSize(width: 574, height: 341), 198, 296, 8),
            (CGSize(width: 540, height: 419), 164, 296, 8),
        ]
        for (pane, sleeve, controls, spacing) in cases {
            let layout = try #require(NowPlayingLandscapeLayout(pane: pane))
            #expect(layout.sleeve == sleeve)
            #expect(layout.controlsWidth == controls)
            #expect(layout.buttonSpacing == spacing)
            #expect(layout.panelWidth == sleeve + 24)
            #expect(layout.fitsReader)
            #expect(layout.panelWidth + 32 + controls + 24 == pane.width)
            #expect(264 + 4 * spacing <= controls)
            let large = try #require(NowPlayingLandscapeLayout(pane: pane, accessibility: true))
            #expect(large.sleeve == min(sleeve, 200))
            #expect(large.fitsReader == (pane.width >= 640))
            #expect(large.controlsWidth >= 284)
            #expect(large.panelWidth + 32 + large.controlsWidth + 24 == pane.width)
            #expect(264 + 4 * large.buttonSpacing <= large.controlsWidth)
        }
    }

    @Test func readerAndTransportHaveIndependentMinimumWidths() throws {
        let narrow = try #require(NowPlayingLandscapeLayout(pane: CGSize(width: 540, height: 180)))
        #expect(narrow.panelWidth == 180)
        #expect(narrow.fitsReader)
        let shorter = try #require(NowPlayingLandscapeLayout(pane: CGSize(width: 540, height: 179)))
        #expect(!shorter.fitsReader)

        let cases: [(CGFloat, CGFloat, CGFloat)] = [(832, 447, 329), (750, 400, 294), (688, 348, 284), (640, 300, 284)]
        for (width, reader, controls) in cases {
            let pane = CGSize(width: width, height: 276)
            let ax = try #require(NowPlayingLandscapeLayout(pane: pane, accessibility: true))
            #expect(ax.panelWidth == reader)
            #expect(ax.sleeve == 200)
            #expect(ax.controlsWidth == controls)
            #expect(ax.fitsReader)
            #expect(264 + 4 * ax.buttonSpacing <= controls)
        }
        let sidebar = try #require(NowPlayingLandscapeLayout(pane: CGSize(width: 639, height: 276), accessibility: true))
        #expect(!sidebar.fitsReader)
        #expect(sidebar.fitsControls)
        #expect(sidebar.controlsWidth == 284)
    }

    @Test func regularControlsFillTheSleeveOrGrowWithTheirContent() throws {
        let wide = try #require(NowPlayingLandscapeLayout(pane: CGSize(width: 832, height: 341)))
        let rows = wide.controlRows(heights: [52, 58, 64, 44])
        #expect(rows.tops[0] == 0)
        #expect(abs(rows.tops[3] + 44 - wide.sleeve) < 0.01)
        let narrow = try #require(NowPlayingLandscapeLayout(pane: CGSize(width: 574, height: 341)))
        let tall = narrow.controlRows(heights: [80, 58, 64, 44])
        #expect(tall.tops == [0, 88, 154, 226])
        #expect(tall.height == 270)
        #expect(narrow.controlRows(heights: [80, 58, 64]).height == 218)
    }

    @Test func accessibilityControlsScrollAboveTheFixedTransportAsWholeTargets() throws {
        let layout = try #require(NowPlayingLandscapeLayout(pane: CGSize(width: 750, height: 303), accessibility: true))
        #expect(layout.transportHeight == 76)
        #expect(layout.scrollHeight == 227)
        let fitting = layout.controlRows(heights: [52, 72, 44, 180])
        #expect(fitting.tops[2] + 44 + 32 <= layout.scrollHeight)
        #expect(fitting.height == fitting.tops[3] + 180 + 32)
        for titleHeight: CGFloat in [92, 380] {
            let scrolling = layout.controlRows(heights: [titleHeight, 80, 52])
            #expect(scrolling.tops[2] >= layout.scrollHeight)
            #expect(scrolling.tops[2] >= scrolling.tops[1] + 80 + 8)
            // Even when there is no selector, the entire row can scroll clear.
            let maxScroll = scrolling.height - layout.scrollHeight
            #expect(scrolling.tops[2] - maxScroll >= 0)
            #expect(scrolling.tops[2] + 52 - maxScroll == layout.scrollHeight - 32)
        }
        // A long title changes the scroll distance, not the last tab's
        // clearance. The whole last row ends above the 28-point fade.
        let long = layout.controlRows(heights: [380, 96, 52, 218])
        let bottom = long.tops[3] + 218 - (long.height - layout.scrollHeight)
        #expect(bottom == layout.scrollHeight - 32)
        #expect(bottom - 70 >= 0)
        let veryShort = try #require(NowPlayingLandscapeLayout(pane: CGSize(width: 750, height: 140), accessibility: true))
        #expect(!veryShort.fitsControls)
        #expect(!veryShort.fitsReader)
    }

    @Test func singleColumnAccessibilityReservesTheReaderAndFixedTransportBeforeDetails() throws {
        for pane in [CGSize(width: 320, height: 520), CGSize(width: 375, height: 620),
                     CGSize(width: 402, height: 702), CGSize(width: 440, height: 734),
                     CGSize(width: 574, height: 276), CGSize(width: 639, height: 341)] {
            let columns = NowPlayingLandscapeLayout(pane: pane, accessibility: true)
            let pinned = try #require(PinnedPlayerLayout(pane: pane, accessibility: true, columns: columns))
            #expect(pinned.width <= pane.width)
            #expect(264 + 4 * pinned.buttonSpacing <= pinned.width)
            #expect(pinned.transportHeight == 76)
            #expect(pinned.panelHeight >= 120)
            #expect(pinned.detailsHeight >= 80)
            #expect(pinned.panelHeight + pinned.transportHeight + pinned.detailsHeight == pane.height)
            #expect(PinnedPlayerLayout(pane: pane, accessibility: false, columns: columns) == nil)
        }
        let wide = CGSize(width: 688, height: 276)
        let columns = try #require(NowPlayingLandscapeLayout(pane: wide, accessibility: true))
        #expect(PinnedPlayerLayout(pane: wide, accessibility: true, columns: columns) == nil)
        #expect(PinnedPlayerLayout(pane: CGSize(width: 744, height: 600), accessibility: true, columns: nil) == nil)
    }

    @Test func tallOrNarrowPlayerKeepsItsStackedLayout() {
        for pane in [CGSize(width: 440, height: 832), CGSize(width: 1024, height: 680),
                     CGSize(width: 744, height: 600), CGSize(width: 539, height: 320),
                     CGSize(width: 832, height: 420)] {
            #expect(NowPlayingLandscapeLayout(pane: pane) == nil)
        }
    }

    @Test func automaticSectionFollowsThePaneAndCurrentLyricResultOnly() {
        let available = PlayerSection.available(lyrics: true, queue: true)
        let words = LyricsLoadState.loaded(TrackLyrics(contents: "First line", source: "Song file"))
        for state in [LyricsLoadState.idle, .loading, words, .failed] {
            #expect(PlayerSection.resolve(choice: nil, available: available, sideways: true, lyrics: state) == .lyrics)
            #expect(PlayerSection.resolve(choice: nil, available: available, sideways: false, lyrics: state) == .cover)
        }
        for state in [LyricsLoadState.instrumental, .unavailable] {
            #expect(PlayerSection.resolve(choice: nil, available: available, sideways: true, lyrics: state) == .cover)
        }
        #expect(PlayerSection.resolve(choice: nil, available: [.cover], sideways: true, lyrics: words) == .cover)
        #expect(PlayerSection.resolve(choice: nil, available: [.cover, .lyrics], sideways: true, lyrics: words) == .lyrics)
        #expect(PlayerSection.resolve(choice: .lyrics, available: [.cover, .queue], sideways: true, lyrics: words) == .cover)
    }

    @Test func manualChoiceOutlastsRotationAndDelayedResultsAcrossTracks() {
        let available = PlayerSection.available(lyrics: true, queue: true)
        let words = LyricsLoadState.loaded(TrackLyrics(contents: "First line", source: "Song file"))
        for choice in available {
            for sideways in [false, true, false, true] {
                for state in [LyricsLoadState.loading, .unavailable, .idle, .loading, words, .failed] {
                    #expect(PlayerSection.resolve(choice: choice, available: available, sideways: sideways, lyrics: state) == choice)
                }
            }
        }
    }

    @Test @MainActor func minimizingAndAdvancingKeepTheChoiceButOpeningAnotherQueueResetsIt() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let playback = PlaybackController(model: model)
        let viewer = ViewerCenter(model: model, playback: playback)
        defer { playback.close() }
        // Synchronous local routing only; tear down before the asset load runs.
        let files = ["one.mp3", "two.mp3"].map {
            EngineItem(name: $0, path: $0, isDir: false, size: 1, hasSize: true)
        }
        viewer.open(files[0], location: .local, directory: "", siblings: files)
        #expect(viewer.surface == .nowPlaying)
        #expect(viewer.playerSection == nil)
        viewer.playerSection = .cover
        viewer.surface = nil
        viewer.regularWidth = true
        viewer.present(.nowPlaying)
        #expect(viewer.playerSection == .cover)
        viewer.playerSection = .queue
        playback.next()
        #expect(playback.index == 1)
        #expect(viewer.playerSection == .queue)
        viewer.surface = nil
        viewer.playFolder(files, location: .local, directory: "")
        #expect(viewer.playerSection == nil)
    }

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

    @Test func interruptedSongKeepsItsSectionsAndWordsUntilTheClockResumes() {
        let track = TrackLyrics(contents: "[00:01.00]First line", source: "Song file")
        let states: [PlaybackController.Reconnection] = [.reconnecting, .extended, .paused, .exhausted]
        for state in states {
            for phase in [PlaybackController.Phase.loading, .ready] {
                for buffering in [false, true] {
                    let status = NowPlayingStatus(phase: phase, buffering: buffering, reconnection: state)
                    #expect(status == .interrupted(state))
                    #expect(status.wait == state.wait)
                    #expect(status.sections(video: false, email: false, offline: false, hasOfflineLyrics: false) == [.cover, .lyrics, .queue])
                    #expect(status.visibleLyrics(.loading) == .idle)
                    #expect(status.visibleLyrics(.loaded(track)) == .loaded(track))
                    let content = KaraokeContent(status: status, offline: false, cached: nil, lyrics: .loaded(track))
                    #expect(content == .ready(track))
                    #expect(content.visualizerTrack(video: false, email: false) == track)
                }
            }
            for phase in [PlaybackController.Phase.idle, .failed(.unsupported)] {
                #expect(NowPlayingStatus(phase: phase, buffering: true, reconnection: state) == .inactive)
            }
        }
    }

    @Test func reconnectionOnlySpinsWhileRetryingAndSpeaksTheFullState() {
        typealias Recovery = PlaybackController.Reconnection
        #expect(Recovery.reconnecting.showsSpinner && Recovery.reconnecting.wait == "Reconnecting…")
        #expect(Recovery.extended.showsSpinner && Recovery.extended.wait == "Still trying to reconnect…")
        #expect(Recovery.extended.shorterWait == Recovery.reconnecting.wait)
        #expect(Recovery.extended.spokenWait == Recovery.extended.wait)
        #expect(!Recovery.paused.showsSpinner && Recovery.paused.wait == nil && Recovery.paused.spokenWait == nil)
        #expect(!Recovery.exhausted.showsSpinner && Recovery.exhausted.wait == "Couldn’t reconnect")
        #expect(Recovery.exhausted.spokenWait == "Couldn’t reconnect. Press Play to try again.")
    }

    @Test @MainActor func narrowInterruptionStatusHasRoomBelowMultiHourClocks() {
        for karaoke in [false, true] {
            func measure(_ state: PlaybackController.Reconnection, width: CGFloat) -> CGSize {
                let row = PlaybackTimeRow(elapsed: 45_000, total: 90_000, wait: state.wait, karaoke: karaoke,
                                          reconnection: state)
                    .dynamicTypeSize(.accessibility1)
                    .fixedSize(horizontal: false, vertical: true)
                return UIHostingController(rootView: row).sizeThatFits(in: CGSize(width: width, height: 800))
            }
            let single = measure(.paused, width: 720)
            for state in [PlaybackController.Reconnection.reconnecting, .extended, .exhausted] {
                #expect(measure(state, width: 720).height == single.height)
                let narrow = measure(state, width: 222)
                #expect(narrow.width <= 222 && narrow.height > single.height)
            }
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
