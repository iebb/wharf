import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct PosterPairLayoutTests {
    private func text(_ pieces: [String], route: Bool, latin: Bool = false) throws -> PosterPairText {
        let lyric = LyricWordText(pieces.joined(), showsReadings: true)
        var offset = 0
        let beats = pieces.enumerated().map { i, piece in
            let range = NSRange(location: offset, length: piece.utf16.count)
            offset += range.length
            return LyricMVCue.Interval(range: range, start: Double(i) / 5, end: Double(i + 1) / 5)
        }
        return try #require(PosterPairText(lyric, beats: beats, route: route, latin: latin))
    }

    @Test(arguments: [false, true]) func readingAnchorsAndVisualGroups(_ route: Bool) throws {
        let line = try text(["｜港で《みなとで》", "｜待つ《まつ》", "｜見《み》", "て"], route: route)
        let layout = try #require(PosterPairLayout(first: line, next: nil, phase: 0, route: route,
                                                   size: CGSize(width: 746, height: 234),
                                                   viewport: CGSize(width: 874, height: 402),
                                                   panes: nil, bleed: 64, scale: 1))
        let words = layout.rows.flatMap(\.words)
        try #require(words.count == 3)
        let left = try #require(words[0].notes.first)
        #expect(left.minX >= words[0].frame.minX && left.minX < words[0].frame.minX + left.height * 0.25)
        let stem = try #require(words[1].notes.first)
        #expect(stem.midX < words[1].frame.midX)
        #expect(words[2].group.parts.compactMap(\.beat).map(\.start) == [0.4, 0.6])
        for word in words {
            for note in word.notes {
                #expect(note.minX >= word.frame.minX - 0.01 && note.maxX <= word.frame.maxX + 0.01)
            }
        }
        for literal in [["阿弥陀", "籤(あみだ", "くじ)"], ["阿弥陀", "籤（あみだ", "くじ）"],
                        ["読", "んで"], ["待っ", "て"], ["見", "て"]] {
            let word = try text(literal, route: route)
            #expect(word.words.count == 1)
            #expect(word.words.flatMap(\.parts).compactMap(\.beat).count == literal.count)
        }
    }

    @Test(arguments: [false, true]) func sourceOffsetsSurviveGapsAndRepeatedWords(_ route: Bool) throws {
        let line = try text(["e\u{301}cho  ", "Blue ", "Blue　", "｜山《やま》"], route: route, latin: true)
        #expect(line.words.map(\.separator) == ["", "  ", " ", "　"])
        #expect(line.words.map(\.gap) == [0, 0.6, 0.3, 1])
        #expect(line.words.flatMap(\.parts).compactMap(\.beat).map(\.range.location) == [0, 7, 12, 17])
        let contraction = try text(["can", "'t ", "sil", "ver"], route: route, latin: true)
        #expect(contraction.words.map { $0.parts.count } == [2, 2])
        let separate = try text(["見 ", "てのひら"], route: route)
        #expect(separate.words.count == 2)
    }

    @Test(arguments: [false, true]) func twoPointSizesAndBookExclusion(_ route: Bool) throws {
        let a = try text(["Blue ", "Blue ", "playing"], route: route, latin: true)
        let b = try text(["｜阿弥陀籤《あみだくじ》"], route: route)
        let seam = CGRect(x: 393, y: 0, width: 36, height: 436)
        let book = try #require(LyricMVPanes(width: 806, division: seam))
        for scale in [CGFloat(1), CGFloat(1.5)] {
            let pair = try #require(PosterPairLayout(first: a, next: b, phase: 2, route: route,
                                                     size: CGSize(width: 806, height: 436),
                                                     viewport: CGSize(width: 951, height: 669),
                                                     panes: book, bleed: 36, scale: scale))
            let first = try #require(pair.firstTarget), second = try #require(pair.nextTarget)
            #expect(first.maxX <= seam.minX - 10 && second.minX >= seam.maxX + 10)
            let size = try #require(pair.rows.first?.size)
            for row in pair.rows {
                #expect(row.next ? (0.679...0.751).contains(row.size / size) : row.size == size)
                for word in row.words { #expect((row.next ? second : first).contains(word.frame)) }
            }
            #expect(pair.rows.flatMap(\.words).flatMap(\.notes).count == 1)
        }
    }

    @Test(arguments: [14, 23]) func enlargementDropsAnUnprintablePreviewOnly(_ theme: Int) throws {
        let track = TrackLyrics(contents: "[00:01]One\n[00:02]" + String(repeating: "m", count: 100), source: "Fixture")
        let live = KaraokeCue(track, at: 1.1, ended: false)
        let frame = PosterFrame(cue: LyricMVCue(track: track, cue: live, at: 1.1), time: 1.1,
                                direction: LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: theme),
                                picture: nil, inks: LyricMVInks(palette: .fallback, theme: theme))
        let measure = PosterPairMeasure()
        func layout(_ scale: CGFloat) throws -> PosterPairLayout {
            try #require(measure.compose(frame, live: live, track: track, size: CGSize(width: 354, height: 480),
                                         panes: nil, viewport: CGSize(width: 402, height: 874), bleed: 24, scale: scale)).layout
        }
        let a = try layout(1), b = try layout(1.5)
        #expect(a.firstTarget != nil && b.firstTarget != nil && b.nextTarget == nil)
        #expect(a.rows[0].size < b.rows[0].size)
        #expect(a.firstTimed == false && b.firstTimed == false)
    }
}
