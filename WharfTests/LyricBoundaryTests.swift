import Foundation
import Testing
import UIKit
@testable import Wharf

@MainActor struct LyricBoundaryTests {
    /// The upcoming line exposed by the two-row view supplies both its label
    /// and the original seek time. Jump backwards too; no frame history needed.
    @Test func imminentLineNeverBorrowsTheFollowingSeekTime() throws {
        let track = TrackLyrics(contents: """
        [00:01]<00:01>Dock<00:05.80>
        [00:06.10]<00:06.10>Gate<00:08.20>
        [00:09.10]<00:09.10>Bridge<00:10>
        """, source: "Lyrics file")
        let measure = SingingMeasure()
        for seconds in [5.80, 5.88, 6, 6.099, 6.10, 9.10, 6.099, 5.88] {
            let live = KaraokeCue(track, at: seconds, ended: false)
            let page = LyricMVCue(track: track, cue: live, at: seconds)
            let marker = SingingProgress(page, at: seconds, next: false)
            if seconds < 6.10 {
                #expect(live.next?.text == "Gate" && live.next?.time == 6.10)
                #expect(page.next?.source == live.next?.text)
                #expect(live.current == nil && marker.active == nil && marker.played.isEmpty)
                #expect(SingingProgress(page, at: seconds, next: true).active == nil)
                for theme in 0...24 {
                    let pair = try #require(measure.compose(page, theme: theme, size: CGSize(width: 700, height: 205),
                                                          panes: nil, minimum: 16))
                    #expect(pair.current == nil && pair.next != nil)
                }
            } else {
                #expect(live.current?.text == (seconds < 9.10 ? "Gate" : "Bridge"))
                #expect(page.current?.source == live.current?.text)
                #expect(marker.active?.location == 0)
            }
        }
    }

    @Test func identicalCyrillicGlyphsKeepIndependentCurrentAndPlayedMarks() throws {
        let track = TrackLyrics(contents: """
        [00:01]<00:01>тест <00:02>тест<00:03>
        [00:04]тест тест
        """, source: "Lyrics file")
        let cue = LyricMVCue(track: track, cue: KaraokeCue(track, at: 2, ended: false), at: 2)
        let marks = SingingProgress(cue, at: 2, next: false)
        let layout = try #require(SingingMeasure().compose(cue, theme: 15, size: CGSize(width: 700, height: 205),
                                                        panes: nil, minimum: 16))
        let row = try #require(layout.current)
        let played = try #require(marks.played.first), active = try #require(marks.active)
        #expect(played == NSRange(location: 0, length: 4) && active == NSRange(location: 5, length: 4))
        let past = try #require(row.marks(for: played).first), live = try #require(row.marks(for: active).first)
        #expect(!past.playedRule.isEmpty && !live.background.isEmpty && !live.rule.isEmpty)
        #expect(past.playedRule.height < live.rule.height && past.clip.maxX < live.background.minX)
        let waiting = SingingProgress(cue, at: 2, next: true)
        #expect(waiting.active == nil && waiting.played.isEmpty && layout.next != nil)
    }
}
