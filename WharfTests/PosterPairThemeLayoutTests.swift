import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct PosterPairThemeLayoutTests {
    private func layout(_ theme: Int, first: String? = "A B", next: String? = "C", phase: Int = 0,
                        size: CGSize = CGSize(width: 354, height: 480),
                        viewport: CGSize = CGSize(width: 402, height: 874),
                        panes: LyricMVPanes? = nil, scale: CGFloat = 1) throws -> PosterPairLayout {
        func line(_ value: String) throws -> PosterPairText {
            let text = LyricWordText(value, showsReadings: true)
            return try #require(PosterPairText(text, beats: [], theme: theme, latin: true))
        }
        let a = try first.map { try line($0) }
        let b = try next.map { try line($0) }
        return try #require(PosterPairLayout(first: a, next: b, phase: phase, theme: theme, size: size,
                                             viewport: viewport, panes: panes, bleed: 24, scale: scale))
    }

    @Test(arguments: Array(1...24)) func horizontalPrint(_ theme: Int) throws {
        let page = try layout(theme)
        #expect(page.style.theme == theme)
        #expect(page.vertical == nil)
        let first = try #require(page.rows.first)
        let preview = page.rows.first(where: \.next)
        let next = try #require(preview)
        #expect(!first.next && (0.679...0.751).contains(next.size / first.size))
        #expect(page.rows.filter { !$0.next }.count <= 3 && page.rows.filter(\.next).count <= 3)
        for row in page.rows {
            #expect(row.size == (row.next ? next.size : first.size))
            let target = try #require(row.next ? page.nextTarget : page.firstTarget)
            for word in row.words {
                #expect(row.box.insetBy(dx: -0.01, dy: -0.01).contains(word.frame))
                #expect(target.insetBy(dx: -0.01, dy: -0.01).contains(word.frame))
                #expect(page.pictureRect?.intersects(word.frame) != true)
            }
            let expected = (row.box.width - row.last + row.first) * page.style.alignment(row.index, of: page.rows.count)
            #expect(abs(row.first - row.box.minX - expected) < 0.01)
        }
        for (p, q) in zip(page.rows, page.rows.dropFirst()) {
            if p.next == q.next { #expect(abs(q.top - p.bottom - p.size * page.style.lead) < 0.01) }
            else { #expect(q.top - p.bottom >= p.size * page.style.mid - 0.01) }
        }
    }

    @Test(arguments: [1, 7, 8, 9, 15]) func enlargementCapsAndBend(_ theme: Int) throws {
        let page = try layout(theme, first: "I", next: nil, scale: 2)
        let row = try #require(page.rows.first)
        let cap: CGFloat = [8, 9, 15].contains(theme) ? 0.30 : 0.27
        #expect(abs(row.size - 402 * cap * (theme == 7 ? 1 : 1.5)) < 0.01)
        if theme == 7 {
            let radius = try #require(row.hillRadius)
            let flat = row.box
            #expect(flat.minX == 14)
            #expect(flat.maxX == 340)
            #expect(flat.width == 326)
            #expect(abs(radius - (354 * 1.6 + 480 * 0.6)) < 0.01)
            #expect(row.box.height < 480)
        }
    }

    @Test func reservedCoverAreas() throws {
        let front = try layout(13)
        let picture = try #require(front.pictureRect)
        #expect(abs(picture.minY - 402 * 0.035) < 0.01)
        #expect(abs(picture.height - 480 * 0.24) < 0.01)
        let area = CGSize(width: 746, height: 234), screen = CGSize(width: 874, height: 402)
        for i in 0...1 {
            let sleeve = try layout(19, phase: i, size: area, viewport: screen)
            let image = try #require(sleeve.pictureRect)
            let words = try #require(sleeve.rows.first?.box)
            #expect(abs(image.width - (746 * 0.33 + 24)) < 0.01)
            let gap = i == 0 ? words.minX - image.maxX : image.minX - words.maxX
            #expect(abs(gap - 402 * 0.07) < 0.01)
        }
        let size = CGSize(width: 806, height: 436), view = CGSize(width: 951, height: 669)
        let division = CGRect(x: 419, y: 0, width: 41, height: 436)
        let panes = try #require(LyricMVPanes(width: 806, division: division))
        let folded = try layout(19, size: size, viewport: view, panes: panes)
        #expect(!folded.book)
        #expect(folded.pictureRect?.maxX == division.midX)
        #expect(folded.rows.allSatisfy { $0.box.minX > division.maxX })
        let page = try layout(13, size: size, viewport: view, panes: panes)
        #expect(page.book && page.pictureRect?.width == panes.left)
        #expect(page.rows.first?.box.minY != page.rows.last?.box.minY)
    }

    @Test(arguments: Array(1...24)) func introHasOnlyAnUnlitPreview(_ theme: Int) throws {
        let intro = try layout(theme, first: nil)
        #expect(intro.firstTarget == nil && intro.nextTarget != nil)
        #expect(!intro.firstTimed && intro.nextCount == 1)
        #expect(!intro.rows.isEmpty && intro.rows.allSatisfy(\.next))
    }

    @Test func orientationAndCacheFollowTheWholeSongAndStyle() throws {
        let measure = PosterPairMeasure()
        func page(_ track: TrackLyrics, theme: Int) throws -> PosterPairLayout {
            let live = KaraokeCue(track, at: 1.1, ended: false)
            let cue = LyricMVCue(track: track, cue: live, at: 1.1)
            let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: theme)
            let frame = PosterFrame(cue: cue, time: 1.1, direction: direction, picture: nil,
                                    inks: LyricMVInks(palette: .fallback, theme: theme))
            return try #require(measure.compose(frame, live: live, track: track, size: CGSize(width: 354, height: 480),
                                                panes: nil, viewport: CGSize(width: 402, height: 874), bleed: 24, scale: 1)).layout
        }
        let first = "[00:01]あき\n[00:02]ふゆ\n"
        let mixed = TrackLyrics(contents: first + "[00:03]X", source: "Fixture")
        let japanese = TrackLyrics(contents: first + "[00:03]はる", source: "Fixture")
        for theme in [5, 11, 13] {
            let horizontal = try page(mixed, theme: theme)
            #expect(horizontal.style.theme == theme && horizontal.vertical == nil)
            let upright = try page(japanese, theme: theme)
            #expect(upright.vertical != nil && upright.rows.isEmpty)
            #expect(upright.firstTarget != nil && upright.nextTarget != nil)
            let changed = try page(japanese, theme: 6)
            #expect(changed.style.theme == 6 && !changed.rows.isEmpty)
        }
    }
}
