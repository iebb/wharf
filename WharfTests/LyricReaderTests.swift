import SwiftUI
import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct LyricReaderTests {
    @Test func marksFollowActualOccurrencesThroughGapsAndBackwardSeeks() {
        let source = "🌕 e\u{301}　e\u{301}"
        let first = (source as NSString).range(of: "e\u{301}")
        let second = (source as NSString).range(of: "e\u{301}", options: .backwards)
        let timing = SyncedLyricsStore.LineTiming(start: 1, end: 5, words: [
            .init(location: first.location, length: first.length, start: 1.1, end: 2),
            .init(location: second.location, length: second.length, start: 3, end: 4)
        ])
        typealias Marks = LoadedLyricsPanel.WordMarks
        func marks(_ time: Double) -> Marks { Marks(timing, at: time) }
        #expect(Marks(nil, at: 1.1) == Marks())
        #expect(marks(1) == Marks())
        #expect(marks(1.1).singing == first)
        #expect(marks(2).singing == nil && marks(2).sung == [first])
        #expect(marks(3).singing == second && marks(3).sung == [first])
        #expect(marks(4).singing == nil && marks(4).sung == [first, second])
        #expect(marks(5) == Marks())
        #expect(marks(1.5).singing == first && marks(1.5).sung.isEmpty)
    }

    @Test func wholeRubyOnlyAndStableWrappingAsWordsChange() throws {
        let line = LyricWordText("red  ｜星図《せいず》　Blue Bay", showsReadings: true)
        let ruby = try #require(line.ruby.first).base
        let blue = (line.source as NSString).range(of: "Blue")
        let partial = NSRange(location: ruby.location, length: 1)
        let preview = LyricRubyText(line: line, range: blue, ink: .white, weight: .medium, selectable: false,
                                    karaoke: true, posterPreview: true, sung: [ruby])
        #expect(preview.rules.isEmpty)
        for karaoke in [false, true] {
            func row(_ active: NSRange?, _ sung: [NSRange]) -> LyricRubyText {
                LyricRubyText(line: line, range: active, ink: .primary, weight: karaoke ? .medium : .regular,
                              selectable: true, scaledFontSize: karaoke ? 31 : 20, karaoke: karaoke, sung: sung)
            }
            let invalid = row(partial, [partial, NSRange(location: NSNotFound, length: 1)])
            #expect(invalid.rules.isEmpty)
            let active = row(blue, [ruby])
            #expect(active.rules.map(\.source) == [ruby, blue])
            #expect(active.rules.map(\.active) == [false, true])
            #expect(active.rules.first?.display.length == 1)
            let heights = [row(nil, []), row(ruby, []), row(blue, [ruby]), row(nil, [ruby, blue])].map { view in
                let host = UIHostingController(rootView: view.fixedSize(horizontal: false, vertical: true))
                return host.sizeThatFits(in: CGSize(width: 160, height: 1000)).height
            }
            #expect(heights[0] > 0 && Set(heights).count == 1)
        }
    }
}
