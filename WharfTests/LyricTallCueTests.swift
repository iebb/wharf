import SwiftUI
import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct LyricTallCueTests {
    @Test func keepVisibleWordsStillAndFollowOnlyWhenNecessary() {
        typealias Reader = LoadedLyricsPanel
        let later = CGRect(x: 0, y: 265, width: 48, height: 60)
        #expect(Reader.wordAnchor(height: 130, viewport: 240, word: later, previous: .bottom)
                == Reader.readerAnchor(height: 130, viewport: 240))
        let first = CGRect(x: 0, y: 20, width: 48, height: 60)
        func move(_ word: CGRect?, from previous: UnitPoint) -> UnitPoint {
            Reader.wordAnchor(height: 530, viewport: 240, word: word, previous: previous, obscured: 44)
        }
        let anchor = move(later, from: .top)
        let offset = (530 - 240) * anchor.y
        #expect(later.minY >= offset && later.maxY <= offset + 196)
        #expect(move(later.offsetBy(dx: 60, dy: 0), from: anchor) == anchor)
        #expect(move(later.offsetBy(dx: 0, dy: 70), from: anchor) == anchor)
        #expect(move(nil, from: anchor) == anchor)
        #expect(move(first, from: anchor) == .top)
        #expect(move(first.offsetBy(dx: 0, dy: 130), from: .top) != .top)
    }

    @Test func directJumpAndResizeUseTheExactWrappedOccurrenceAfterRuby() throws {
        let line = LyricWordText("｜青空《あおぞら》で風が運ぶ遠い汽笛風が運ぶ遠い汽笛", showsReadings: true)
        let first = (line.source as NSString).range(of: "遠い")
        let last = (line.source as NSString).range(of: "遠い", options: .backwards)
        let words = [SyncedLyricsStore.Word(location: first.location, length: 2, start: 0, end: 1),
                     SyncedLyricsStore.Word(location: last.location, length: 2, start: 2, end: 3)]
        let layout = LyricRubyText.WordLayout()
        func measure(_ word: NSRange, _ width: CGFloat) -> (rect: CGRect, height: CGFloat)? {
            layout.fragment(word, in: line, words: words, width: width, size: 38, scale: 2)
        }
        let direct = try #require(measure(last, 195))
        let earlier = try #require(measure(first, 195))
        let wide = try #require(measure(last, 390))
        #expect(earlier.rect.maxY < direct.rect.minY)
        #expect(wide.rect.minY < direct.rect.minY && wide.height < direct.height)
        #expect(measure(last, 195)?.rect == direct.rect)
        let base = try #require(line.ruby.first).base
        #expect(measure(NSRange(location: base.location, length: 1), 195) == nil)
        let height = direct.height + 22 // reserved space below a 38pt line with readings
        let anchor = LoadedLyricsPanel.wordAnchor(height: height, viewport: 150, word: direct.rect, previous: .top)
        let offset = (height - 150) * anchor.y
        #expect(offset > 0 && direct.rect.minY >= offset && direct.rect.maxY <= offset + 150)
    }
}
