import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct WordFocusClearanceTests {
    private func layout(_ text: String, em: CGFloat = 40,
                        area: CGRect = CGRect(x: 10, y: 20, width: 800, height: 200)) -> SingableLine? {
        SingableLine(lyric: LyricWordText(text, showsReadings: true), font: .systemFont(ofSize: 100),
                     maximumSize: em, minimumSize: em, area: area)
    }

    @Test func secondBlueGetsAirButOnlyItsExactInkIsLit() throws {
        let track = TrackLyrics(contents: """
        [00:01]<00:01>Blue <00:02>Blue <00:03>Bay<00:04>
        [00:05]Across the harbor
        """, source: "Fixture")
        let cue = LyricMVCue(track: track, cue: KaraokeCue(track, at: 2, ended: false), at: 2)
        let progress = SingingProgress(cue, at: 2, next: false)
        let range = try #require(progress.active)
        #expect(range == NSRange(location: 5, length: 4))
        #expect(progress.played == [NSRange(location: 0, length: 4)])
        #expect(SingingProgress(cue, at: 2, next: true).active == nil)
        let pair = try #require(SingingMeasure().compose(cue, theme: 7, size: CGSize(width: 874, height: 254),
                                                        panes: nil, minimum: 18))
        let line = try #require(pair.current)
        let first = try #require(line.marks(for: NSRange(location: 0, length: 4)).first)
        let live = try #require(line.marks(for: range).first)
        let bay = try #require(line.marks(for: NSRange(location: 10, length: 3)).first)
        #expect(line.rows.count == 1 && line.rects(for: range) == [live.clip])
        let box = live.background, clip = live.clip
        for inset in [clip.minX - box.minX, box.maxX - clip.maxX] {
            #expect((0.07...0.10).contains(inset / line.pointSize))
        }
        for inset in [clip.minY - box.minY, box.maxY - clip.maxY] {
            #expect((0.05...0.08).contains(inset / line.pointSize))
        }
        #expect(first.clip.maxX < box.minX && box.maxX < bay.clip.minX)
        #expect(first.playedRule.minY == live.rule.minY && live.rule.minY == bay.rule.minY)
        #expect(CGRect(origin: .zero, size: pair.row).contains(live.rule))
    }

    @Test(arguments: [17, 40, 91])
    func playingClearsBothRulesAtSmallAndLargeSizes(_ size: Int) throws {
        let em = CGFloat(size)
        let line = try #require(layout("playing Blue", em: em))
        let playing = try #require(line.marks(for: NSRange(location: 0, length: 7)).first)
        let blue = try #require(line.marks(for: NSRange(location: 8, length: 4)).first)
        let ink = try #require(line.rows.first)
        #expect(playing.clip.maxY > blue.clip.maxY)
        #expect(playing.rule.minY >= ink.maxY + em * 0.10)
        #expect(playing.rule.minY >= playing.background.maxY + em * 0.05)
        #expect(playing.playedRule.minY == playing.rule.minY && blue.rule.minY == playing.rule.minY)
        #expect(playing.playedRule.height < playing.rule.height)
        #expect(playing.rule.height == min(6, max(2, em * 0.073)))
        let short = CGRect(x: 0, y: 0, width: 800, height: ink.height + 6)
        #expect(layout("playing Blue", em: em, area: short) == nil)
    }

    @Test(arguments: ["(Blue!)", "ABlueZ", "｜山《やま》Blue｜空《そら》", "A\u{200A}Blue\u{200A}Z"])
    func partialWordsPunctuationAndReadingsLimitEachSide(_ text: String) throws {
        let line = try #require(layout(text))
        let range = (text as NSString).range(of: "Blue")
        let end = NSMaxRange(range)
        let before = try #require(line.marks(for: NSRange(location: 0, length: range.location)).first)
        let blue = try #require(line.marks(for: range).first)
        let after = try #require(line.marks(for: NSRange(location: end, length: text.utf16.count - end)).first)
        #expect(before.background.maxX <= blue.background.minX + 0.01)
        #expect(blue.background.maxX <= after.background.minX + 0.01)
        if text.contains("｜") {
            #expect(before.clip.minY < blue.clip.minY && after.clip.minY < blue.clip.minY)
            #expect(line.marks(for: (text as NSString).range(of: "やま")).isEmpty)
        }
    }

    @Test func wrappedRuleLeavesSpaceForTheFollowingReadingAndFitsTheLastRow() throws {
        let text = "playing ｜空《そら》 playing"
        let single = try #require(layout("playing")?.rows.first)
        var area = CGRect(x: 10, y: 20, width: single.width + 14, height: 300)
        let full = NSRange(location: 0, length: text.utf16.count)
        let line = try #require(layout(text, area: area))
        let marks = line.marks(for: full)
        try #require(marks.count == 3)
        for (previous, next) in zip(marks, marks.dropFirst()) {
            #expect(previous.rule.maxY + 0.05 * line.pointSize <= next.background.minY)
        }
        let height = marks[2].rule.maxY - marks[0].background.minY
        area.size.height = height + 5
        let tight = try #require(layout(text, area: area))
        let fitted = tight.marks(for: full)
        #expect(fitted.count == 3 && fitted.allSatisfy { area.contains($0.background) && area.contains($0.rule) })
        area.size.height = height - 1
        #expect(layout(text, area: area) == nil)
    }

    @Test func focusStopsAtFoldAndAlignsRulesAcrossUnequalDescenders() throws {
        let area = CGRect(x: 0, y: 0, width: 520, height: 180)
        let fold = try #require(LyricMVPanes(width: area.width, division: CGRect(x: 244, y: 0, width: 32, height: 180)))
        let text = "playing Blue"
        let line = try #require(SingableLine(lyric: LyricWordText(text, showsReadings: true), font: .systemFont(ofSize: 100),
                                             maximumSize: 91, minimumSize: 17, area: area, panes: fold))
        let marks = line.marks(for: NSRange(location: 0, length: text.utf16.count))
        try #require(marks.count == 2)
        #expect(marks[0].background.maxX < fold.left)
        #expect(marks[1].background.minX > fold.left + fold.gutter)
        #expect(abs(marks[0].rule.minY - marks[1].playedRule.minY) < 0.01)
    }
}
