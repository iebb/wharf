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
