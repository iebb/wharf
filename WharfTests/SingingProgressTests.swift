import Foundation
import UIKit
import Testing
@testable import Wharf

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SingingProgressTests {
    private var sample: TrackLyrics {
        TrackLyrics(contents: """
        [00:01]Intro
        [00:02]<00:02>North<00:02.16>  <00:02.30>Gate<00:02.70>  <00:02.85>Open<00:03.10>
        [00:04]Next
        """, source: "Fixture")
    }
    private func display(_ track: TrackLyrics, _ time: Double) -> LyricMVCue {
        LyricMVCue(track: track, cue: KaraokeCue(track, at: time, ended: false), at: time)
    }
    private func arrival(_ track: TrackLyrics, _ time: Double) -> WordArrival? {
        let live = KaraokeCue(track, at: time, ended: false)
        guard let text = display(track, time).next else { return nil }
        let row = SingableLine(lyric: text, font: .systemFont(ofSize: 40), maximumSize: 40, minimumSize: 15,
                               area: CGRect(x: 0, y: 0, width: 620, height: 144))
        return WordArrival(track: track, current: live.current, next: live.next, text: text, layout: row)
    }
    @Test func unlitArrivalIsSeparateFromHalfOpenHighlight() throws {
        let track = sample
        let preview = try #require(arrival(track, 1))
        #expect(preview.ranges == [NSRange(location: 0, length: 5), NSRange(location: 7, length: 4), NSRange(location: 13, length: 4)])
        #expect(preview.start == 1 && preview.end <= 1.4)
        #expect(preview.fraction(0, at: 1.1) > preview.fraction(1, at: 1.1))
        #expect(preview.fraction(1, at: 1.2) > preview.fraction(2, at: 1.2))
        #expect(preview.fraction(2, at: 1.4) == 1)
        let points: [(Double, Int?, [Int])] = [(1.99, nil, []), (2.0, 0, []), (2.16, nil, [0]),
            (2.20, nil, [0]), (2.35, 7, [0]), (2.70, nil, [0,7]), (2.90, 13, [0,7]),
            (3.1, nil, []), (1.99, nil, [])]
        for rate in [0.5, 2] {
            for (seconds, index, played) in points {
                let wall = seconds / rate
                let now = wall * rate
                for _ in 0...1 {
                    let page = display(track, now)
                    let active = SingingProgress(page, at: now, next: false)
                    #expect(active.active?.location == index)
                    #expect(active.played.map(\.location) == played)
                    let preview = SingingProgress(page, at: now, next: true)
                    #expect(preview.active == nil && preview.played.isEmpty)
                }
            }
        }
    }
    @Test func arrivalOnlyAtRealContinuousBoundary() {
        let track = sample
        func point(_ time: Double, seek: UInt64 = 0, running: Bool = true, theme: Int = 3) -> PreviewPassage {
            PreviewPassage(track: track, seek: seek, running: running, theme: theme, time: time)
        }
        let start = point(1.02)
        #expect(start.admits(1, after: point(0.99), continuing: nil))
        #expect(point(1.1).admits(1, after: start, continuing: 1))
        #expect(!start.admits(1, after: nil, continuing: nil))
        #expect(!start.admits(1, after: point(0.99, seek: 7), continuing: nil))
        #expect(!start.admits(1, after: point(1.1), continuing: 1))
        #expect(!point(1.1, running: false).admits(1, after: start, continuing: 1))
        #expect(!point(1.1, theme: 4).admits(1, after: start, continuing: 1))
        #expect(!point(1.1).admits(1, after: point(1.09, running: false), continuing: nil))
    }
    @Test func doNotInventEntrancesForRushedUntimedOrSingleGroups() throws {
        func lyric(_ text: String) -> TrackLyrics { TrackLyrics(contents: text, source: "Fixture") }
        #expect(arrival(lyric("[00:01.88]Intro\n[00:02]<00:02>Red <00:02.8>Red<00:03>"), 1.9) == nil)
        #expect(arrival(lyric("[00:01]Intro\n[00:02]No timing"), 1.2) == nil)
        #expect(arrival(lyric("[00:01]Intro\n[00:02]<00:02>待っ<00:02.5>て<00:03>"), 1.2) == nil)
        let repeated = lyric("[offset:250]\n[00:01]Intro\n[00:02]<00:02>Red<00:02.3>  <00:02.5>Red<00:03>")
        let second = SingingProgress(display(repeated, 2.75), at: 2.75, next: false)
        #expect(second.active == NSRange(location: 5, length: 3))
        #expect(second.played == [NSRange(location: 0, length: 3)])
        #expect(try #require(arrival(repeated, 1.5)).ranges.count == 2)
        let plain = lyric("[00:01]No times\n[00:03]Next")
        let fixed = SingingProgress(display(plain, 2), at: 2, next: false)
        #expect(fixed.played.isEmpty && fixed.active == nil)
    }
}
