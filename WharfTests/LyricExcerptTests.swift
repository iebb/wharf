import Foundation
import Testing
@testable import Wharf

struct LyricExcerptTests {
    @Test func followsRealBoundariesIncludingTiesGapsAndBackwardSeeks() throws {
        let lyrics = TrackLyrics(contents: """
        [offset:-500]
        [00:07]Original
        [00:02]First
        [00:04]Never visible
        [00:04]
        [00:05]
        [00:07]Translation
        [00:09]
        """, source: "Fixture")
        let cases: [(TimeInterval, String?, String?, TimeInterval?)] = [
            (1.499, nil, "First", 1.5),
            (1.5, "First", nil, 3.5),
            (3.5, nil, nil, 4.5),
            (6.499, nil, "Translation", 6.5),
            (6.5, "Translation", nil, 8.5),
            (9, nil, nil, nil),
            (2, "First", nil, 3.5)
        ]
        for (elapsed, current, next, boundary) in cases {
            let excerpt = try #require(LyricExcerpt(lyrics: lyrics, elapsed: elapsed))
            #expect(excerpt.current == current)
            #expect(excerpt.next == next)
            #expect(excerpt.nextBoundary == boundary)
        }
    }

    @Test func repeatedTextCanBeTheNextCueAndTheLastCueHasNoInventedEnd() throws {
        let lyrics = TrackLyrics(contents: "[offset:-1000]\n[00:00.5][00:03]Again", source: "Fixture")
        let first = try #require(LyricExcerpt(lyrics: lyrics, elapsed: 0))
        #expect(first.current == "Again")
        #expect(first.next == "Again")
        #expect(first.nextBoundary == 2)
        let last = try #require(LyricExcerpt(lyrics: lyrics, elapsed: 60))
        #expect(last.current == "Again")
        #expect(last.next == nil)
        #expect(last.nextBoundary == nil)
    }

    @Test func requiresUsableTimingAndFinitePlayhead() {
        for text in ["", "Plain lyrics", "[00:02]", "[00:02]Hidden\n[00:02]"] {
            let lyrics = TrackLyrics(contents: text, source: "Fixture")
            #expect(LyricExcerpt(lyrics: lyrics, elapsed: 3) == nil)
        }
        let lyrics = TrackLyrics(contents: "[00:01]First", source: "Fixture")
        for elapsed in [Double.nan, .infinity, -.infinity] {
            #expect(LyricExcerpt(lyrics: lyrics, elapsed: elapsed) == nil)
        }
    }

    @Test func cleansExternalTextWithoutBreakingScriptsOrEmoji() {
        #expect(LyricExcerpt.activityText(nil) == nil)
        #expect(LyricExcerpt.activityText("\t\u{0}\u{202E}\u{2069} ") == nil)
        let text = " \tمی\u{200C}روم\r\n  👩🏽‍🎤\u{2028}\u{2066}世\u{7}界\u{2069} "
        #expect(LyricExcerpt.activityText(text) == "می\u{200C}روم 👩🏽‍🎤 世界")
    }

    @Test func budgetsJSONEscapesAndKeepsGraphemesWhole() throws {
        let exact = String(repeating: "\"", count: 299)
        #expect(LyricExcerpt.activityText(exact) == exact)
        for unit in ["👩🏽‍🎤", "e\u{301}", "\"/\\"] {
            let raw = String(repeating: unit, count: 500)
            let line = try #require(LyricExcerpt.activityText(raw))
            #expect(try JSONEncoder().encode(line).count <= 600)
            #expect(line.hasSuffix("…"))
            #expect(line.count > 1)
            #expect(raw.hasPrefix(String(line.dropLast())))
        }
    }

    @Test func rejectsOversizeInputBeforeCleaningOrTruncation() {
        let limit = String(repeating: "é", count: 16_384)
        #expect(LyricExcerpt.activityText(limit) != nil)
        #expect(LyricExcerpt.activityText(limit + "\t") == nil)
    }

    @Test func rejectsPrivateDataOnlyOnExternalSurfaces() throws {
        for text in ["/Users/Name/song", "~/Music/file", "../Folder/song", #"C:\Music\track"#,
                     #"\\host\share"#, "sftp://host/track", "visit example.org", "user@host",
                     "Voice Memo.m4a", "Document.mp3", "Listen to Song.M4B", "passwd=example", "pwd=example",
                     "192.168.1.2", "[2001:db8::1]:443", "nas:8443", "localhost", "Bearer abc",
                     "server=nas", "access_token=abc", "api-key: abc", "ghp_example", "a12b34c56d78e90f12a34b56",
                     String(repeating: "song ", count: 140) + "hidden.example"] {
            let lyrics = TrackLyrics(contents: "[00:00]\(text)", source: "Fixture")
            let excerpt = try #require(LyricExcerpt(lyrics: lyrics, elapsed: 0))
            #expect(excerpt.current == text)
            #expect(LyricExcerpt.activityText(excerpt.current) == nil)
        }
        for lyric in ["You / Me", "Leave a voice memo at 2.30", "An MP3 and a forgotten password"] {
            #expect(LyricExcerpt.activityText(lyric) == lyric)
        }
    }
}

@Suite
struct MixedExcerptTests {
    private func check(_ lyrics: TrackLyrics, _ cases: [(Double, String?, String?, Double?)]) throws {
        for (time, current, next, boundary) in cases {
            let excerpt = try #require(LyricExcerpt(lyrics: lyrics, elapsed: time))
            #expect(excerpt.current == current)
            #expect(excerpt.next == next)
            #expect(excerpt.nextBoundary == boundary)
        }
    }

    @Test func localAndCachedExcerptsSkipPlainRowsEvenAfterSeekingBack() throws {
        let raw = """
        [ti:Sample]
        Before the gate
        [00:01]Red box
        Plain note
          [00:03]Blue box
        [00:04]
        [00:06]Glass case
        """
        for source in ["Song file", "Lyrics file"] {
            let local = TrackLyrics(contents: raw, source: source)
            let companion = CachedMusicCompanion(cover: nil, lyrics: raw, source: local.original.source)
            let cached = try #require(TrackLyrics(companion: companion))
            for display in [local.forReader, cached.forReader] {
                #expect(display.lines.map(\.text) == ["Before the gate", "Red box", "Plain note", "Blue box", "", "Glass case"])
                #expect(display.lines.map(\.time) == [nil, 1, nil, 3, 4, 6])
            }
            for track in [local, cached, local.forReader, cached.forReader] {
                try check(track, [
                    (0, nil, "Red box", 1), (1.2, "Red box", "Blue box", 3),
                    (3, "Blue box", nil, 4), (4, nil, "Glass case", 6),
                    (6, "Glass case", nil, nil), (2, "Red box", "Blue box", 3)
                ])
            }
        }
    }

    @Test func wordEndsClearUntilTheNextTimedStartAndAfterTheLastLine() throws {
        let lyrics = TrackLyrics(contents: """
        [00:01]Red<00:02>
        Note
        [00:03]Blue<00:04>
        [00:04]Green<00:05>
        """, source: "Lyrics file")
        try check(lyrics.forReader, [
            (1.9, "Red", nil, 2), (2, nil, "Blue", 3), (3, "Blue", "Green", 4),
            (4, "Green", nil, 5), (5, nil, nil, nil), (2.5, nil, "Blue", 3)
        ])
    }

    @Test func plainRowsCannotMakeSupersededCuesEligible() {
        let lyrics = TrackLyrics(contents: "[00:01]Hidden\nPlain note\n[00:01]", source: "Song file").forReader
        #expect(LyricExcerpt(lyrics: lyrics, elapsed: 0) == nil)
        #expect(LyricExcerpt(lyrics: lyrics, elapsed: 2) == nil)
    }

    @Test func savedClockCanMoveAnOccurrenceAcrossRowsWithSparseIDs() throws {
        typealias Store = SyncedLyricsStore
        // Decode in memory: older saves require unique IDs, not row offsets.
        struct Snapshot: Encodable {
            let format = 1
            let key = "fixture"
            let version = Store.Version.complete(size: 1, sha256: Data(repeating: 0, count: 32))
            let producer = Store.Producer(modelVersion: "fixture", algorithmVersion: 1)
            let original: Store.Original
            let alignment: Store.Alignment
            let useSyncedTiming = true
        }
        let original = Store.Original(source: .sidecar, text: "[00:01]Red\nNote\n[00:03]Blue", lines: [
            .init(sequence: 17, text: "Red", time: 1), .init(sequence: 8, text: "Note", time: nil),
            .init(sequence: Int.max, text: "Blue", time: 3)
        ])
        let red = Store.LineTiming(start: 5, end: 6, words: [.init(location: 0, length: 3, start: 5, end: 6)])
        let snapshot = Snapshot(original: original, alignment: .init(duration: 8, lines: [red, nil, nil]))
        let data = try JSONEncoder().encode(snapshot)
        let selected = TrackLyrics(saved: try JSONDecoder().decode(Store.Saved.self, from: data))
        try check(selected, [(1, nil, "Blue", 3), (3, "Blue", "Red", 5), (5, "Red", nil, 6), (6, nil, nil, nil)])
        try check(selected.asOriginal, [(1, "Red", "Blue", 3), (3, "Blue", nil, nil)])
    }
}
