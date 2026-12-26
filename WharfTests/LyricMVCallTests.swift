import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct LyricMVCallTests {
    @Test func oneAnswerOwnsTheDiscOnlyWhileItsOccurrenceIsActive() throws {
        let text = "🌘 わーい （わーい）"
        let raw = text as NSString
        let main = raw.range(of: "わーい")
        let answer = raw.range(of: "わーい", options: .backwards)
        let line = LyricWordText(text, showsReadings: true)
        let pair = try #require(LyricMVCall.Pair(lyric: line, groups: [main, answer]))
        #expect(pair.main.lyric.source + pair.answer.lyric.source == text)
        #expect(pair.answer.lyric.source == "（わーい）")
        #expect(pair.main.localRange(main) == main && pair.main.localRange(answer) == nil)
        #expect(!pair.singing(main) && pair.singing(answer) && !pair.singing(nil))
        let untimed = try #require(LyricMVCall.Pair(lyric: line, groups: []))
        #expect(!untimed.singing(nil) && !untimed.singing(answer))
    }

    @Test func rubyTravelsWithItsBaseAndCannotBecomeAnAnswer() throws {
        let text = "｜星《ほし》の声（｜月《つき》）"
        let line = LyricWordText(text, showsReadings: true)
        let groups = line.ruby.map(\.base)
        let pair = try #require(LyricMVCall.Pair(lyric: line, groups: groups))
        #expect(pair.main.lyric.spoken == "ほしの声" && pair.answer.lyric.spoken == "（つき）")
        #expect(pair.answer.lyric.ruby.first?.base == pair.answer.localRange(groups[1]))
        #expect(pair.singing(groups[1]))
        let note = LyricWordText("星（ルビ：ほし）", showsReadings: true)
        #expect(LyricMVCall.Pair(lyric: note, groups: []) == nil)
    }

    @Test func ambiguousOrPartialHitsUseNormalTypesetting() {
        for source in ["(hello)", "Stay ()", "Stay (yes）", "Stay ((yes))", "Stay (yes) here"] {
            #expect(LyricMVCall.Pair(lyric: LyricWordText(source, showsReadings: true), groups: []) == nil)
        }
        let text = "e\u{301}cho (back now)"
        let raw = text as NSString
        let line = LyricWordText(text, showsReadings: true)
        for groups in [[NSRange(location: 0, length: 1)], [raw.range(of: "o (back")],
                       [raw.range(of: "back")], [raw.range(of: "back"), raw.range(of: "now")]] {
            #expect(LyricMVCall.Pair(lyric: line, groups: groups) == nil)
        }
    }

    @Test func tiltedInkFitsTheDiscAndTheDiscFitsTheStage() throws {
        for stage in [CGSize(width: 620, height: 330), CGSize(width: 354, height: 420)] {
            let fit = try #require(LyricMVCall.Placement(stage: stage))
            if fit.stacked {
                #expect(fit.diameter + fit.gap + fit.main.height <= stage.height + 0.01)
            } else {
                #expect(fit.diameter + fit.main.width <= stage.width + 0.01)
                #expect(fit.diameter + fit.gap <= stage.height)
            }
            for text in ["（わーい）", "(yes)", "（｜月《つき》）"] {
                let answer = LyricWordText(text, showsReadings: true)
                let stamp = try #require(LyricMVCall.Stamp(answer: answer, diameter: fit.diameter, fontSize: 39))
                #expect(hypot(stamp.bounds.width, stamp.bounds.height) <= fit.diameter * 0.86)
            }
        }
        let sentence = LyricWordText("(too many syllables for one small disc)", showsReadings: true)
        #expect(LyricMVCall.Stamp(answer: sentence, diameter: 180, fontSize: 39) == nil)
        #expect(LyricMVCall.Placement(stage: .zero) == nil)
    }
}
