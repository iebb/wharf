import Foundation
import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct KaraokeTests {
    @Test func skippedItemNeverInheritsTheOutgoingLyricsOrAnUnrelatedOfflineDocument() {
        let first = TrackLyrics(contents: "[00:00]One", source: "Song file")
        let second = TrackLyrics(contents: "Two", source: "Song file")
        #expect(KaraokeContent(status: .opening, offline: false, cached: nil, lyrics: .loaded(first)) == .waiting)
        #expect(KaraokeContent(status: .ready, offline: false, cached: first, lyrics: .loading) == .waiting)
        #expect(KaraokeContent(status: .buffering, offline: false, cached: first, lyrics: .loaded(second)) == .ready(second))
        #expect(KaraokeContent(status: .ready, offline: true, cached: second, lyrics: .loaded(first)) == .ready(second))
        #expect(KaraokeContent(status: .ready, offline: true, cached: nil, lyrics: .loaded(first)) == .unavailable)
        #expect(KaraokeContent(status: .inactive, offline: false, cached: nil, lyrics: .loaded(first)) == .unavailable)
    }

    @Test func noEntryForInstrumentalUnavailableOrEmptyLyrics() {
        let empty = TrackLyrics(contents: "[00:02]\n[00:03]", source: "Song file")
        #expect(!empty.hasKaraokeLyrics)
        for state in [LyricsLoadState.instrumental, .failed, .unavailable, .loaded(empty)] {
            #expect(KaraokeContent(status: .ready, offline: false, cached: nil, lyrics: state) == .unavailable)
        }
    }

    @Test func untimedLyricsStayManualEvenWhilePlaybackMoves() {
        let track = TrackLyrics(contents: "First\n｜森《もり》 森\nLast", source: "Song file")
        #expect(track.hasKaraokeLyrics)
        for position in [0.0, 15, 120, 1] {
            let cue = KaraokeCue(track, at: position, ended: false)
            #expect(cue.current == nil && cue.next == nil && cue.anchor == nil && cue.highlight == nil)
        }
    }

    @Test func originalTimingFollowsRepeatedLinesBlankMarkersTiesAndBackwardSeeks() {
        let track = TrackLyrics(contents: """
        [offset:-500]
        [00:01.50][00:07.50]Again
        [00:03.50]Superseded
        [00:03.50]
        [00:04.50]
        [00:08.50]Last
        """, source: "Lyrics file")
        let cases: [(Double, Int?, Int?)] = [
            (0.999, nil, 0), (1, 0, 4), (3, nil, 4), (4.25, nil, 4),
            (7, 4, 5), (8, 5, nil), (42, 5, nil), (2.5, 0, 4)
        ]
        for (time, current, next) in cases {
            let cue = KaraokeCue(track, at: time, ended: false)
            #expect(cue.current?.id == current)
            #expect(cue.next?.id == next)
            #expect(cue.anchor?.id == (current ?? next))
            #expect(cue.highlight == nil)
        }
        let end = KaraokeCue(track, at: 42, ended: true)
        #expect(end.current == nil && end.next == nil && end.highlight == nil)
    }

    @Test func savedRangesUseTheActualOccurrenceAndClearDuringRests() async throws {
        typealias Store = SyncedLyricsStore
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(applicationSupport: root)
        let version = Store.Version.complete(size: 8, sha256: Data(repeating: 3, count: 32))
        let recording = Store.Recording(scope: "fixture", id: "forest", version: version, currentVersion: { version })
        let text = "🌙 ｜森《もり》 森"
        let original = Store.Original(source: .embedded, text: "\(text)\nPlain\nOriginal\nEcho", lines: [
            .init(sequence: 81, text: text, time: 1),
            .init(sequence: 27, text: "Plain", time: nil),
            .init(sequence: 3, text: "Original", time: 7),
            .init(sequence: 72, text: "Echo", time: 9)
        ])
        let ruby = (text as NSString).range(of: "森")
        let bare = (text as NSString).range(of: "森", options: .backwards)
        let first = Store.Word(location: ruby.location, length: ruby.length, start: 2, end: 2.75)
        let second = Store.Word(location: bare.location, length: bare.length, start: 3.25, end: 4)
        let saved = try await store.synchronize(recording, original: original,
            producer: .init(modelVersion: "fixture", algorithmVersion: 1), currentOriginal: { original }) {
            Store.Alignment(duration: 12, lines: [
                .init(start: 2, end: 4, words: [first, second]), nil, nil,
                .init(start: 5, end: 6, words: [.init(location: 0, length: 4, start: 5, end: 6)])
            ])
        }
        let track = TrackLyrics(saved: saved)
        func cue(_ time: Double) -> KaraokeCue { KaraokeCue(track, at: time, ended: false) }
        #expect(cue(1.5).current == nil)
        #expect(cue(2).current?.id == 81 && cue(2).next?.id == 72)
        #expect(cue(2).highlight?.word == first)
        #expect(cue(2.75).highlight == nil && cue(2.75).current?.id == 81)
        #expect(cue(3.25).highlight?.word == second)
        #expect(cue(4).current == nil && cue(4).highlight == nil && cue(4).anchor?.id == 72)
        #expect(cue(6).next?.id == 3 && cue(6).highlight == nil)
        #expect(cue(7).current?.id == 3 && cue(7).highlight == nil)
        #expect(cue(2).highlight?.word == first)
        let rendered = LyricWordText(try #require(cue(2).current?.text), showsReadings: true)
        #expect(rendered.spoken == "🌙 もり 森")
        #expect(rendered.displayRange(ruby) == NSRange(location: 3, length: 1))
        #expect(rendered.displayRange(bare) == NSRange(location: 5, length: 1))
        #expect(KaraokeCue(track, at: 2, ended: true).highlight == nil)

        let originalTiming = try await store.setUseSyncedTiming(false, for: recording, matching: original)
        let restored = KaraokeCue(TrackLyrics(saved: originalTiming), at: 2, ended: false)
        #expect(restored.current?.id == 81 && restored.next?.id == 3 && restored.highlight == nil)
        #expect(restored.current?.text == text)
    }

    @Test @MainActor func returningFromKaraokeReleasesAnOldManualScrollAnchor() {
        let reading = LyricReadingPosition()
        let item = UUID()
        reading.remember(8, for: item)
        #expect(reading.anchor(for: item) == .line(8))
        reading.returnFromKaraoke()
        #expect(reading.anchor(for: item) == nil)
        #expect(reading.karaokeReturns == 1)
        reading.returnFromKaraoke()
        #expect(reading.karaokeReturns == 2)
    }
}
