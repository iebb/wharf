import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct PosterVerticalTests {
    private func text(_ words: [String], theme: Int, timed: Bool = true) throws -> PosterPairText {
        var offset = 0
        let beats = words.enumerated().map { i, word in
            let range = NSRange(location: offset, length: word.utf16.count)
            offset += range.length
            return LyricMVCue.Interval(range: range, start: Double(i) / 4, end: Double(i + 1) / 4)
        }
        return try #require(PosterPairText(LyricWordText(words.joined(), showsReadings: true),
                                           beats: timed ? beats : [], theme: theme, latin: false))
    }

    @Test(arguments: [5, 11, 13]) func readingsAndTwoBeatWord(_ theme: Int) throws {
        let line = try text(["｜港で《みなとで》", "｜待つ《まつ》", "｜見《み》", "て"], theme: theme)
        let box = CGRect(x: 0, y: 0, width: 354, height: 480)
        let print = try #require(PosterVertical(first: line, next: nil, theme: theme, firstBox: box,
                                                nextBox: nil, viewport: CGSize(width: 402, height: 874),
                                                scale: 1.5, sideways: false))
        let words = print.columns.flatMap(\.words)
        try #require(words.count == 3)
        #expect(print.firstTimed && print.nextCount == 0)
        let port = words[0].parts.flatMap(\.notes)
        #expect(port.map(\.plain.text).joined() == "みなと")
        let first = try #require(port.first)
        let base = try #require(words[0].parts.first?.letters.first)
        for kana in port {
            #expect(kana.plain.face == base.plain.face)
            #expect(kana.bold.face == base.bold.face)
        }
        #expect(abs(first.frame.minY - words[0].frame.minY) < 0.01)
        let stem = try #require(words[1].parts.flatMap(\.notes).first)
        #expect(stem.plain.text == "ま" && stem.frame.midY < words[1].frame.midY)
        let two = words[2]
        #expect(two.live(at: 0.49) == nil)
        #expect(two.live(at: 0.5)?.start == 0.5)
        #expect(two.live(at: 0.75)?.start == 0.75)
        #expect(two.live(at: 1) == nil)
        for word in words {
            for note in word.parts.flatMap(\.notes) {
                #expect(note.frame.width >= 16.49)
                #expect(word.occupied.insetBy(dx: -0.01, dy: -0.01).contains(note.frame))
                let gap = (note.frame.minX - word.frame.maxX) / word.frame.width
                #expect(abs(gap - (theme == 11 ? 0.06 : 0.13)) < 0.001)
            }
        }
    }

    @Test(arguments: [5, 11, 13]) func rightToLeftAcrossTheFold(_ theme: Int) throws {
        let a = try text(["｜阿弥陀籤《あみだくじ》", "ふわり"], theme: theme)
        let b = try text(["波音", "｜舞う《まう》"], theme: theme)
        let left = CGRect(x: 0, y: 0, width: 381, height: 436)
        let right = CGRect(x: 441, y: theme == 13 ? 180 : 0, width: 365, height: theme == 13 ? 256 : 436)
        let print = try #require(PosterVertical(first: a, next: b, theme: theme, firstBox: right, nextBox: left,
                                                viewport: CGSize(width: 951, height: 669), scale: 1.5, sideways: false))
        #expect(print.firstTarget == right && print.nextTarget == left)
        #expect(print.nextCount == b.words.count)
        let part = try #require(print.columns.first?.words.first?.parts.first)
        #expect(part.letters.count == 4 && part.notes.count == 5)
        let s = try #require(print.columns.first?.size)
        for column in print.columns {
            let target = column.next ? left : right
            let ratio = column.size / s
            if column.next && theme != 5 { #expect((0.679...0.751).contains(ratio)) }
            else { #expect(abs(ratio - 1) < 0.001) }
            for word in column.words { #expect(target.insetBy(dx: -0.01, dy: -0.01).contains(word.occupied)) }
        }
    }

    @Test(arguments: [false, true]) func norenRailsAndMargins(_ wide: Bool) throws {
        let a = try text(["風を", "｜見て《みて》", "遠い", "｜汽笛《きてき》"], theme: 11)
        let b = try text(["ふわり", "ふわり", "｜舞う《まう》"], theme: 11)
        let view = wide ? CGSize(width: 874, height: 402) : CGSize(width: 402, height: 874)
        let box = CGRect(x: 0, y: 0, width: wide ? 746 : 354, height: wide ? 350 : 480)
        for scale in [CGFloat(1), CGFloat(1.5)] {
            let print = try #require(PosterVertical(first: a, next: b, theme: 11, firstBox: box,
                                                    nextBox: nil, viewport: view, scale: scale, sideways: wide))
            let current = try #require(print.firstTarget), next = try #require(print.nextTarget)
            if wide { #expect(abs(current.minX - next.maxX) < 0.01) }
            else { #expect(abs(current.maxY - next.minY) < 0.01) }
            for preview in [false, true] {
                let rail = print.columns.filter { $0.next == preview }
                let width = try #require(rail.first?.cloth?.width)
                for column in rail {
                    let cloth = try #require(column.cloth)
                    let area = try #require(column.words.first?.occupied)
                    #expect(abs(cloth.width - width) < 0.01)
                    #expect(cloth.width / 0.92 >= 1.62 * column.size - 0.01)
                    #expect(cloth.insetBy(dx: 0.16 * column.size - 0.01, dy: 0).contains(area))
                    #expect((preview ? next : current).contains(cloth))
                }
            }
        }
    }

    @Test(arguments: [5, 11, 13]) func noVerticalLatinOrPrematureHighlight(_ theme: Int) throws {
        let first = try text(["さざなみ"], theme: theme)
        let next = try text(["そよ風", "blue"], theme: theme)
        let box = CGRect(x: 0, y: 0, width: 354, height: 480)
        let viewport = CGSize(width: 402, height: 874)
        let mixed = PosterVertical(first: first, next: next, theme: theme, firstBox: box, nextBox: nil,
                                   viewport: viewport, scale: 1, sideways: false)
        #expect(mixed == nil)
        let intro = try #require(PosterVertical(first: nil, next: first, theme: theme, firstBox: box, nextBox: nil,
                                                viewport: viewport, scale: 1, sideways: false))
        #expect(!intro.firstTimed && intro.firstTarget == nil && intro.nextTarget == box)
        let allFollowing = intro.columns.allSatisfy(\.next)
        #expect(allFollowing)
    }

    @Test func manuscriptUsesOneRulingAndSkipsAColumnWhenPossible() throws {
        let line = try text(["かな"], theme: 5, timed: false)
        let print = try #require(PosterVertical(first: line, next: line, theme: 5,
                                                firstBox: CGRect(x: 0, y: 0, width: 746, height: 350),
                                                nextBox: nil, viewport: CGSize(width: 874, height: 402),
                                                scale: 1, sideways: true))
        #expect(!print.firstTimed)
        try #require(print.columns.count == 2)
        let a = print.columns[0], b = print.columns[1]
        #expect(a.size == b.size && a.frame.minY == b.frame.minY)
        #expect(abs(a.frame.minX - b.frame.minX - 2 * 1.56 * a.size) < 0.01)
    }
}
