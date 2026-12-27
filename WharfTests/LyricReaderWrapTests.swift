import SwiftUI
import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct LyricReaderWrapTests {
    @Test func wordBreaksDoNotJoinTimingsOrChangeCopy() throws {
        let line = LyricWordText("🌕 ｜海《うみ》で｜待《ま》って　｜架《か》けて", showsReadings: true)
        let wrap = LyricRubyText.ReaderWrap()
        wrap.prepare(line)
        // Display: 🌕 [海]で[待]って　[架]けて. Each [] is one attachment.
        #expect(Array(wrap.joined) == [4, 6, 7, 10, 11])
        let stem = try #require(line.ruby.first { $0.reading == "ま" })
        let ending = (line.source as NSString).range(of: "って")
        let row = LyricRubyText(line: line, range: ending, ink: .primary, weight: .medium,
                                selectable: true, sung: [stem.base])
        #expect(row.rules.map(\.display) == [NSRange(location: 5, length: 1), NSRange(location: 6, length: 2)])
        #expect(row.rules.map(\.active) == [false, true])
        #expect(line.originalSelection(NSRange(location: 5, length: 3)) == "｜待《ま》って")
        #expect(line.spoken == "🌕 うみでまって　かけて")
        wrap.prepare(LyricWordText("｜海《うみ》　で｜待《ま》 って", showsReadings: true))
        #expect(wrap.joined.isEmpty)
    }

    @Test func textKitMovesTheStemWithItsEnding() {
        for (stem, reading, suffix) in [("待", "ま", "って"), ("架", "か", "けて"), ("海", "うみ", "で")] {
            let prefix = "Blue "
            let start = prefix.utf16.count
            let base = NSRange(location: start, length: 1)
            let line = LyricWordText(prefix + stem + suffix, showsReadings: true,
                                     suggestions: [.init(source: base, base: base, reading: reading)])
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 20)]
            let text = NSMutableAttributedString(string: prefix, attributes: attrs)
            let attachment = NSTextAttachment()
            attachment.bounds = CGRect(x: 0, y: -5, width: 20, height: 36)
            text.append(NSAttributedString(attachment: attachment))
            text.append(NSAttributedString(string: suffix, attributes: attrs))
            // Enough room on the first row for the base, but not the full word.
            let width = ceil((prefix as NSString).size(withAttributes: attrs).width) + 28
            let view = LyricRubyText.Reader(frame: CGRect(x: 0, y: 0, width: width, height: 180), textContainer: nil)
            let layout = view.layoutManager
            view.wrap.prepare(line)
            layout.delegate = view.wrap
            view.textContainerInset = .zero
            view.textContainer.lineFragmentPadding = 0
            view.attributedText = text
            view.layoutIfNeeded()
            layout.ensureLayout(for: view.textContainer)
            func top(_ index: Int) -> CGFloat {
                layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: index), effectiveRange: nil).minY
            }
            #expect(top(start) > top(0))
            #expect(top(start) == top(text.length - 1))
        }
    }

    @Test func wrappedRowsReserveSpaceAndFollowFromTheTopThird() {
        for pointSize in [CGFloat(20), 30, 44] {
            func height(_ words: String) -> CGFloat {
                let line = LyricWordText(words, showsReadings: true)
                let row = LyricRubyText(line: line, range: nil, ink: .primary, weight: .medium,
                                        selectable: false, scaledFontSize: pointSize)
                let host = UIHostingController(rootView: row.fixedSize(horizontal: false, vertical: true))
                return host.sizeThatFits(in: CGSize(width: pointSize * 3, height: 1000)).height
            }
            #expect(height("Blue Blue") - height("Blue") >= pointSize * 1.85 - 1)
        }
        for viewport in [CGFloat(125), 190, 270, 320] {
            for height in [CGFloat(60), 98, 140, 390] {
                let anchor = LoadedLyricsPanel.readerAnchor(height: height, viewport: viewport)
                let top = (viewport - height) * anchor.y
                #expect(top >= 0 && top < viewport / 3)
                #expect(top == 0 || abs(top + height / 2 - viewport / 3) < 0.01)
            }
        }
    }
}
