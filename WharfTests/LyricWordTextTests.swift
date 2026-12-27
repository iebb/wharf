import XCTest
@testable import Wharf

final class LyricWordTextTests: XCTestCase {
    @MainActor func testLabelledAndDelimitedRubyWithoutSavedTiming() throws {
        let source = "🌕の茶室(ルビ：ちゃしつ)、青空（ルビ: あおぞら ）｜宇宙《そら》！"
        for prefix in ["", "[00:01.00]"] {
            let track = TrackLyrics(contents: prefix + source, source: "Fixture")
            XCTAssertNil(track.savedSync)
            XCTAssertEqual(track.isSynced, !prefix.isEmpty)
            XCTAssertTrue(track.original.text.utf8.elementsEqual((prefix + source).utf8))
            let text = try XCTUnwrap(track.lines.first?.text)
            let line = LyricWordText(text, showsReadings: true)
            XCTAssertEqual(line.spoken, "🌕のちゃしつ、あおぞらそら！")
            XCTAssertEqual(line.ruby.map(\.reading), ["ちゃしつ", "あおぞら", "そら"])
            let first = try XCTUnwrap(line.ruby.first)
            XCTAssertEqual(first.base, NSRange(location: 3, length: 2))
            XCTAssertEqual(first.source, (source as NSString).range(of: "茶室(ルビ：ちゃしつ)"))
            XCTAssertEqual(line.displayRange(first.base), NSRange(location: 3, length: 1))
            XCTAssertNil(line.validatedRange((source as NSString).range(of: "室")))
            XCTAssertNil(line.validatedRange((source as NSString).range(of: "ルビ")))
            XCTAssertNil(line.validatedRange((source as NSString).range(of: "ちゃしつ")))
            XCTAssertEqual(line.displayRange((source as NSString).range(of: "！")), NSRange(location: 7, length: 1))
            XCTAssertEqual(line.originalSelection(NSRange(location: 5, length: 1)), "青空（ルビ: あおぞら ）")
            let copied = try XCTUnwrap(line.originalSelection(NSRange(location: 0, length: 8)))
            XCTAssertTrue(copied.utf8.elementsEqual(source.utf8))
            XCTAssertNil(line.originalSelection(NSRange(location: 0, length: 9)))
            XCTAssertEqual(LyricWordText(text, showsReadings: false).spoken, source)
        }
    }

    @MainActor func testWholeWordRubyKeepsOneCueAndSpeaksTheFullReading() throws {
        let source = "🌙 e\u{301}  ｜待つ《まつ》　Blue Bay ｜食べる《タベル》よ ｜烏鵲《うじゃく》"
        let raw = source as NSString
        let line = LyricWordText(source, showsReadings: true)
        XCTAssertTrue(line.source.utf8.elementsEqual(source.utf8))
        XCTAssertEqual(line.spoken, "🌙 e\u{301}  まつ　Blue Bay タベルよ うじゃく")
        XCTAssertEqual(line.ruby.map(\.base), ["待つ", "食べる", "烏鵲"].map { raw.range(of: $0) })
        XCTAssertEqual(line.ruby.map(\.placement.base), ["待", "食", "烏鵲"].map { raw.range(of: $0) })
        XCTAssertEqual(line.ruby.map(\.placement.reading), ["ま", "タ", "うじゃく"])
        let word = raw.range(of: "待つ")
        XCTAssertEqual(line.validatedRange(word), word)
        XCTAssertNil(line.validatedRange(raw.range(of: "待")))
        XCTAssertNil(line.validatedRange(raw.range(of: "まつ")))
        let shown = try XCTUnwrap(line.displayRange(word))
        XCTAssertEqual(line.originalSelection(shown), "｜待つ《まつ》")
        let display = "🌙 e\u{301}  \u{fffc}　Blue Bay \u{fffc}よ \u{fffc}"
        XCTAssertEqual(line.displayRange(raw.range(of: "Blue Bay")), (display as NSString).range(of: "Blue Bay"))
        let copied = try XCTUnwrap(line.originalSelection(NSRange(location: 0, length: display.utf16.count)))
        XCTAssertTrue(copied.utf8.elementsEqual(source.utf8))
    }

    @MainActor func testUnmarkedSuggestionTargetsOnlyKanjiAtTheChosenOccurrence() throws {
        let source = "待つ　Blue Bay  待つよ"
        let raw = source as NSString
        let word = raw.range(of: "待つ", options: .backwards)
        let stem = raw.range(of: "待", options: .backwards)
        let line = LyricWordText(source, showsReadings: true, suggestions: [
            .init(source: word, base: word, reading: "まつ")
        ])
        XCTAssertEqual(line.ruby, [.init(source: stem, base: stem, reading: "ま")])
        XCTAssertEqual(line.spoken, "待つ　Blue Bay  まつよ")
        XCTAssertEqual(line.validatedRange(word), word)
        let shown = try XCTUnwrap(line.displayRange(word))
        XCTAssertEqual(shown.length, 2)
        XCTAssertEqual(line.originalSelection(shown), "待つ")
    }

    @MainActor func testOnlyUnambiguousKanaEdgesCanNarrowAnAuthoredReading() {
        let source = "｜お帰り《おかえり》 ｜待つ《ラブ》 ｜待つ《matsu》 ｜かな《カナ》 ｜Aつ《えつ》 ｜取り戻す《とりもどす》"
        let line = LyricWordText(source, showsReadings: true)
        XCTAssertEqual(line.spoken, "おかえり ラブ matsu カナ えつ とりもどす")
        XCTAssertEqual(line.ruby.first?.placement.base, (source as NSString).range(of: "帰"))
        XCTAssertEqual(line.ruby.map(\.placement.reading), ["かえ", "ラブ", "matsu", "カナ", "えつ", "とりもどす"])
        for span in line.ruby.dropFirst() { XCTAssertEqual(span.placement.base, span.base) }
        for text in ["かな", "Blue", "待つ", "取り戻す"] {
            let range = NSRange(location: 0, length: text.utf16.count)
            let suggestion = LyricWordText.Ruby(source: range, base: range, reading: "かな")
            let plain = LyricWordText(text, showsReadings: true, suggestions: [suggestion])
            XCTAssertTrue(plain.ruby.isEmpty)
            XCTAssertEqual(plain.spoken, text)
        }
    }

    @MainActor func testUnlabelledOrMalformedParenthesesAreLiteral() {
        for source in ["（ええと）", "夜（ああ）", "夜(ああ)", "青空（あおぞら）", "山(ルビ：)", "山(ルビ：やま）",
                       "山（ルビ: やま", "山(ルビやま)", "山 (ルビ：やま)", "山（読み：やま）", "やま(ルビ：やま)",
                       "（ルビ：やま）", "山(ルビ：やま！)", "山(ルビ：\nやま)"] {
            let line = LyricWordText(source, showsReadings: true)
            XCTAssertTrue(line.ruby.isEmpty, source)
            XCTAssertEqual(line.spoken, source)
        }
    }

    @MainActor func testOnlySuppliedSuggestionsCollapsePlainText() {
        let source = "｜宇宙《そら》青空（あおぞら）白雲"
        let raw = source as NSString
        let sky = LyricWordText.Ruby(source: raw.range(of: "青空（あおぞら）"), base: raw.range(of: "青空"), reading: "あおぞら")
        let cloud = LyricWordText.Ruby(source: raw.range(of: "白雲"), base: raw.range(of: "白雲"), reading: "しらくも")
        let conflict = LyricWordText.Ruby(source: raw.range(of: "宇宙"), base: raw.range(of: "宇宙"), reading: "うちゅう")
        let invalid = LyricWordText.Ruby(source: NSRange(location: NSNotFound, length: Int.max), base: sky.base, reading: "あおぞら")
        let unrelated = LyricWordText.Ruby(source: sky.source, base: sky.base, reading: "べつ")
        let guesses = [cloud, conflict, unrelated, sky, invalid, sky]
        let line = LyricWordText(source, showsReadings: true, suggestions: guesses)
        XCTAssertEqual(line.spoken, "そらあおぞらしらくも")
        XCTAssertEqual(line.ruby.map(\.reading), ["そら", "あおぞら", "しらくも"])
        XCTAssertEqual(line.displayRange(sky.base), NSRange(location: 1, length: 1))
        XCTAssertEqual(line.displayRange(cloud.base), NSRange(location: 2, length: 1))
        XCTAssertNil(line.validatedRange(raw.range(of: "青")))
        XCTAssertNil(line.validatedRange(raw.range(of: "あおぞら")))
        XCTAssertEqual(line.originalSelection(NSRange(location: 1, length: 1)), "青空（あおぞら）")
        XCTAssertEqual(line.originalSelection(NSRange(location: 0, length: 3)), source)
        XCTAssertEqual(LyricWordText(source, showsReadings: false, suggestions: guesses).spoken, source)
        XCTAssertEqual(LyricWordText(source, showsReadings: true).spoken, "そら青空（あおぞら）白雲")
        XCTAssertFalse(HyperSyncTokens.accepts(lines: [source]))
    }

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
        XCTAssertNil(line.validatedRange(NSRange(location: 0, length: 1)))
        XCTAssertNil(line.originalSelection(NSRange(location: 1, length: 1)))
        XCTAssertNil(line.validatedRange(NSRange(location: 3, length: 1)))
        XCTAssertNil(line.validatedRange(NSRange(location: 4, length: 1)))
        let emoji = NSRange(location: 0, length: 2)
        let accented = NSRange(location: 3, length: 2)
        XCTAssertEqual(line.validatedRange(emoji), emoji)
        XCTAssertEqual(line.validatedRange(accented), accented)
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
