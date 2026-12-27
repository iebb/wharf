import SwiftUI
import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct LyricTimedWrapTests {
    @Test func fiveGlyphColumnBreaksBeforeTheThirdWordEvenBeforeItSings() throws {
        for (phrase, word) in [("風が<00:01>運ぶ<00:02>遠い<00:03>汽笛", "遠い"),
                               ("遠く<00:01>から<00:02>見て<00:03>いて", "見て")] {
            let track = TrackLyrics(contents: "[00:00]\(phrase)<00:04>", source: "Fixture")
            let timing = try #require(track.timing(at: 0))
            let line = LyricWordText(track.lines[0].text, showsReadings: true)
            let token = NSRange(location: 4, length: 2)
            #expect(line.ruby.isEmpty && line.originalSelection(token) == word)
            let font = UIFont.systemFont(ofSize: 38, weight: .regular)
            let prefix = String(line.source.prefix(5)) as NSString
            let width = ceil(prefix.size(withAttributes: [.font: font]).width) + 4
            let view = LyricRubyText.Reader(frame: CGRect(x: 0, y: 0, width: width, height: 300), textContainer: nil)
            let layout = view.layoutManager
            view.textContainerInset = .zero
            view.textContainer.lineFragmentPadding = 0
            for time in [-1.0, 2.5, 3.5, 4.0] {
                let marks = LoadedLyricsPanel.WordMarks(timing, at: time)
                let row = LyricRubyText(line: line, range: marks.singing, ink: .primary, weight: .regular,
                                        selectable: true, sung: marks.sung, wrapWords: timing.words)
                if time == 2.5 { #expect(row.rules.last?.source == token && row.rules.last?.active == true) }
                view.wrap.prepare(line, words: row.wrapWords)
                #expect(Array(view.wrap.joined) == [1, 3, 5, 7])
                layout.delegate = view.wrap
                let text = NSMutableAttributedString(string: line.source, attributes: [.font: font])
                for rule in row.rules {
                    text.addAttribute(.foregroundColor, value: rule.active ? UIColor.blue : UIColor.gray, range: rule.display)
                    if rule.active { text.addAttribute(.strokeWidth, value: -1.5, range: rule.display) }
                }
                view.attributedText = text
                view.layoutIfNeeded()
                layout.ensureLayout(for: view.textContainer)
                func top(_ index: Int) -> CGFloat {
                    layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: index), effectiveRange: nil).minY
                }
                #expect(top(0) == top(3) && top(4) > top(3) && top(4) == top(7))
                #expect(view.text == line.source)
            }
        }
    }

    @Test func neverGluePhrasesOrLoseTheOffsetAfterRuby() {
        let wrap = LyricRubyText.ReaderWrap()
        for source in ["風が運ぶ遠い汽笛", "海　風", "海、風"] {
            wrap.prepare(LyricWordText(source, showsReadings: true), words: [
                .init(location: 0, length: source.utf16.count, start: 0, end: 1)
            ])
            #expect(wrap.joined.isEmpty)
        }
        let line = LyricWordText("｜海《うみ》 遠い", showsReadings: true)
        wrap.prepare(line, words: [.init(location: line.source.utf16.count - 2, length: 2, start: 0, end: 1)])
        #expect(Array(wrap.joined) == [3])
    }
}
