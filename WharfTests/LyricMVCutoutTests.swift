import Foundation
import Testing
@testable import Wharf

@Suite @MainActor struct LyricMVCutoutTests {
    @Test func sameOccurrencesAcrossAChangeOfReadingFlow() throws {
        let line = LyricWordText("｜波《なみ》の音｜波《なみ》の音", showsReadings: true)
        let groups = line.ruby.map(\.base)
        for wide in [false, true] {
            let cut = try #require(LyricMVCutout.Pair(lyric: line, groups: groups, wide: wide))
            #expect(cut.first.role == (wide ? .horizontal : .column))
            #expect(cut.first.lyric.source + cut.second.lyric.source == line.source)
            #expect(cut.first.lyric.spoken == "なみの音" && cut.second.lyric.spoken == "なみの音")
            #expect(cut.first.localRange(groups[1]) == nil)
            #expect(cut.second.localRange(groups[1]) == cut.second.lyric.ruby.first?.base)
        }
    }

    @Test func cutOnlyBetweenWholeWordsAndNeverInsideABase() throws {
        let line = LyricWordText("Sliver of amber glass", showsReadings: true)
        let cut = try #require(LyricMVCutout.Pair(lyric: line, groups: [], wide: false))
        #expect(cut.first.lyric.source == "Sliver of " && cut.second.lyric.source == "amber glass")
        #expect(cut.first.groups.isEmpty && cut.second.groups.isEmpty)
        let syllables = [NSRange(location: 0, length: 3), NSRange(location: 3, length: 3)]
        let word = LyricWordText("Silver", showsReadings: true)
        #expect(LyricMVCutout.Pair(lyric: word, groups: syllables, wide: true) == nil)
        let base = LyricWordText("｜星図《せいず》", showsReadings: true)
        #expect(LyricMVCutout.Pair(lyric: base, groups: [], wide: false) == nil)
    }
}
