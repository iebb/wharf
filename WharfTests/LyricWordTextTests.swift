import XCTest
@testable import Wharf

final class LyricWordTextTests: XCTestCase {
    @MainActor func testOnlyExplicitReadingsInSavedVersions() throws {
        let source = "  ｜宇宙《そら》、宇宙 夜（ああ） 夜(ああ) ｜欠《  "
        let literal = LyricWordText(source, showsReadings: false)
        XCTAssertTrue(literal.ruby.isEmpty)
        XCTAssertEqual(literal.spoken, source)

        let line = LyricWordText(source, showsReadings: true)
        XCTAssertEqual(line.spoken, "  そら、宇宙 夜（ああ） 夜(ああ) ｜欠《  ")
        XCTAssertEqual(line.ruby.count, 1)
        let ruby = try XCTUnwrap(line.ruby.first)
        XCTAssertEqual(ruby.base, (source as NSString).range(of: "宇宙"))
        XCTAssertEqual(line.validatedRange(ruby.source), ruby.source)
        XCTAssertEqual(line.validatedRange(ruby.base), ruby.base)
        XCTAssertNil(line.validatedRange((source as NSString).range(of: "そら")))
        XCTAssertNil(line.validatedRange((source as NSString).range(of: "宇")))
    }

    @MainActor func testUTF16AfterEmojiAndRepeatedWords() {
        let source = "🌕 e\u{301} ｜宇宙《そら》 宇宙、宇宙"
        let line = LyricWordText(source, showsReadings: true)
        let last = (source as NSString).range(of: "宇宙", options: .backwards)
        XCTAssertEqual(line.validatedRange(last), last)
        XCTAssertNil(line.validatedRange(nil))
        XCTAssertNil(line.validatedRange(NSRange(location: 1, length: 1)))
        XCTAssertNil(line.validatedRange(NSRange(location: 0, length: 0)))
        XCTAssertNil(line.validatedRange(NSRange(location: NSNotFound, length: 1)))
        XCTAssertNil(line.validatedRange(NSRange(location: 3, length: Int.max)))
    }

    @MainActor func testSelectionsCopySourceNotationAndUnicodeExactly() throws {
        let source = "🌕 ｜宇宙《そら》｜宇宙《うちゅう》 e\u{301}"
        let line = LyricWordText(source, showsReadings: true)
        XCTAssertEqual(line.spoken, "🌕 そらうちゅう e\u{301}")
        let displayed = "🌕 \u{fffc}\u{fffc} e\u{301}"
        let full = try XCTUnwrap(line.originalSelection(NSRange(location: 0, length: displayed.utf16.count)))
        XCTAssertTrue(full.utf8.elementsEqual(source.utf8))
        XCTAssertEqual(line.originalSelection(NSRange(location: 3, length: 1)), "｜宇宙《そら》")
        XCTAssertEqual(line.originalSelection(NSRange(location: 4, length: 1)), "｜宇宙《うちゅう》")
        XCTAssertEqual(line.originalSelection(NSRange(location: 5, length: 3)), " e\u{301}")
    }

    @MainActor func testHighlightAcrossRepeatedRubyAndPlainBases() throws {
        let source = "｜宇宙《そら》 宇宙 ｜宇宙《うちゅう》"
        let line = LyricWordText(source, showsReadings: true)
        let first = try XCTUnwrap(line.ruby.first)
        let last = try XCTUnwrap(line.ruby.last)
        XCTAssertEqual(line.displayRange(first.base), NSRange(location: 0, length: 1))
        XCTAssertEqual(line.displayRange(first.source), NSRange(location: 0, length: 1))
        XCTAssertEqual(line.displayRange(NSRange(location: NSMaxRange(first.source) + 1, length: 2)),
                       NSRange(location: 2, length: 2))
        XCTAssertEqual(line.displayRange(last.base), NSRange(location: 5, length: 1))
        XCTAssertEqual(line.displayRange(NSRange(location: 0, length: source.utf16.count)),
                       NSRange(location: 0, length: 6))
    }
}
