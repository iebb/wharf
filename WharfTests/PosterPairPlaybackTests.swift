import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct PosterPairPlaybackTests {
    // A blank timestamp releases the current line, not a lyric of its own.
    private let track = TrackLyrics(contents: """
    [00:03.30]<00:03.30>Blue<00:03.44> <00:03.49>Blue<00:03.65> <00:03.70>playing<00:04.30>
    [00:05.45]<00:05.45>｜阿弥陀籤《あみだくじ》<00:06.35>
    [00:06.35]
    [00:06.64]<00:06.64>Wait<00:07.03> <00:07.12>for<00:07.31> <00:07.33>light<00:07.90>
    """, source: "Fixture")
    private let measure = PosterPairMeasure()

    private func compose(at time: Double, theme: Int, reduced: Bool = false) throws -> (PosterFrame, PosterPairPage) {
        let projection = PosterIntervals(track).projection(at: time, theme: theme, reduced: reduced)
        let live = KaraokeCue(track, at: time, ended: false)
        let score = LyricMVScore(track: track)
        func direction(_ t: Double) -> LyricMVDirection {
            score.direction(at: t).themed(theme, beat: score.beat(at: t))
        }
        func inks(_ d: LyricMVDirection) -> LyricMVInks {
            LyricMVInks(palette: .fallback, scene: d.scene, beat: d.beat, theme: theme)
        }
        let current = direction(projection.quiet?.current.time ?? time)
        let exit = reduced ? nil : projection.change.map { change in
            let old = direction(change.previous.current.time ?? change.previousTime)
            return PosterExit(change: change, direction: old, inks: inks(old))
        }
        let frame = PosterFrame.projected(track: track, live: live, at: time, direction: current, picture: nil,
                                          inks: inks(current), exit: exit, quiet: projection.quiet, suggestions: [:], itemID: nil)
        let page = try #require(measure.compose(frame, live: live, track: track, size: CGSize(width: 354, height: 480),
                                                panes: nil, viewport: CGSize(width: 402, height: 874), bleed: 24, scale: 1))
        return (frame, page)
    }

    @Test(arguments: [14, 23]) func changeKeepsOneUnlitGroupAndItsReading(_ theme: Int) throws {
        let (_, before) = try compose(at: 5.24, theme: theme)
        #expect(before.next?.time == 5.45)
        let (_, onset) = try compose(at: 5.45, theme: theme)
        let position = onset.layout.rows.filter { !$0.next }.flatMap(\.words).map(\.frame)
        try #require(position.count == 1)
        for t in [5.25, 5.32, 5.35, 5.38, 5.44, 5.35] {
            let (frame, page) = try compose(at: t, theme: theme)
            let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
            let change = try #require(drawing.exit?.change)
            #expect(change.start == 5.25 && abs(change.duration - 0.20) < 1e-10)
            #expect(abs(Double(change.fraction(at: t)) - (t - 5.25) / 0.20) < 1e-10)
            #expect(drawing.until == 5.45 && page.previous?.phase == before.layout.phase)
            #expect(page.current?.time == 5.45 && page.next?.time == 6.64)
            let rows = page.layout.rows.filter { !$0.next }
            #expect(rows.flatMap(\.words).map(\.frame) == position)
            #expect(rows.flatMap(\.words).flatMap(\.notes).count == 1)
            for row in page.layout.rows {
                for word in row.words {
                    #expect(!drawing.lit(word, row: row, time: t))
                    #expect(drawing.opacity(word, row: row, time: t) == (row.next ? 0 : 1))
                }
            }
        }
        let (still, page) = try compose(at: 5.35, theme: theme, reduced: true)
        let drawing = PosterPairDrawing(frame: still, page: page, reduced: true, reveal: page.arrival)
        #expect(drawing.exit == nil && drawing.reveal == nil && drawing.until == nil)
    }

    @Test(arguments: [14, 23]) func entranceRequiresAContinuousCrossingAndSurvivesPause(_ theme: Int) throws {
        let (frame, page) = try compose(at: 5.45, theme: theme)
        func sample(_ time: Double, seek: UInt64 = 0, paused: Bool = false) -> PreviewPassage {
            PreviewPassage(track: track, seek: seek, running: !paused, theme: theme, time: time, holding: paused)
        }
        let onset = sample(5.45)
        let entry = try #require(page.reveal(for: onset, after: sample(5.44), continuing: nil))
        #expect(entry.start == 5.45 && abs(entry.end - 5.85) < 1e-10 && entry.count == 3)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: entry)
        let first = try #require(page.layout.rows.first)
        let word = try #require(first.words.first)
        #expect(drawing.exit == nil && drawing.lit(word, row: first, time: onset.time))
        func alphas(_ t: Double) -> [CGFloat] {
            page.layout.rows.filter(\.next).flatMap { row in
                row.words.map { drawing.opacity($0, row: row, time: t) }
            }
        }
        #expect(alphas(5.45) == [0, 0, 0])
        let middle = alphas(5.62)
        try #require(middle.count == 3)
        #expect(middle[0] == 1 && middle[1] > 0 && middle[1] < 1 && middle[2] == 0)
        #expect(alphas(5.82).last != 1)
        #expect(alphas(5.85) == [1, 1, 1])

        let paused = sample(5.62, paused: true)
        #expect(page.reveal(for: paused, after: sample(5.44), continuing: nil) == nil)
        let hold = try #require(page.reveal(for: paused, after: onset, continuing: entry.start))
        #expect(hold.opacity(1, at: paused.time) == middle[1])
        #expect(page.reveal(for: paused, after: paused, continuing: hold.start) != nil)
        #expect(page.reveal(for: sample(5.63), after: paused, continuing: hold.start) != nil)
        #expect(page.reveal(for: sample(5.85), after: paused, continuing: hold.start) == nil)

        // Same time, different route in: first mount, scrub, style change or
        // backward navigation must not hide an already readable occurrence.
        for t in [5.45, 5.62] {
            let fresh = sample(t)
            #expect(page.reveal(for: fresh, after: nil, continuing: nil) == nil)
            #expect(page.reveal(for: fresh, after: fresh, continuing: nil) == nil)
            #expect(page.reveal(for: fresh, after: sample(5.9), continuing: entry.start) == nil)
            #expect(page.reveal(for: sample(t, seek: 1), after: onset, continuing: entry.start) == nil)
            let other = PreviewPassage(track: track, seek: 0, running: true, theme: theme + 1, time: t)
            #expect(page.reveal(for: other, after: fresh, continuing: entry.start) == nil)
            let landing = sample(t, seek: 1, paused: true)
            let reveal = page.reveal(for: landing, after: sample(5.9), continuing: nil)
            let sought = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: reveal)
            for row in page.layout.rows where row.next {
                for word in row.words {
                    #expect(sought.opacity(word, row: row, time: t) == 1)
                    #expect(!sought.lit(word, row: row, time: t))
                }
            }
            #expect(page.reveal(for: sample(t, seek: 1), after: landing, continuing: nil) == nil)
        }
    }
}
