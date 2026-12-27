import XCTest
@testable import Wharf

final class JapaneseReadingSuggestionTests: XCTestCase {
    private typealias Reader = JapaneseReadingSuggestions

    private func fixedReader(_ word: String, _ reading: String) -> Reader.Predictor {
        { text in
            text.ranges(of: word).map { range in
                Reader.Prediction(base: NSRange(range, in: text), reading: reading, confidence: 0.99)
            }
        }
    }

    private actor Controls {
        var inputs = [String]()
        func record(_ input: String) { inputs.append(input) }
    }

    @MainActor func testStandaloneGlossControlsNeedNoSurroundingKanaOrPunctuation() async {
        let calls = Controls()
        let result = await Reader.suggestions(["電車(でんしゃ)", "工場（こうば）", "犬（おお）"]) { control in
            await calls.record(control)
            let span = NSRange(location: 0, length: control.utf16.count)
            switch control {
            case "電車": return [.init(base: span, reading: "でんしゃ", confidence: 0.97)]
            case "工場": return [.init(base: span, reading: "こうじょう", confidence: 0.65),
                               .init(base: span, reading: "こうば", confidence: 0.35)]
            default: return [.init(base: span, reading: "いぬ", confidence: 0.99)]
            }
        }
        let inputs = await calls.inputs
        XCTAssertEqual(inputs, ["電車", "工場", "犬"])
        XCTAssertEqual(result.map { $0.map(\.reading) }, [["でんしゃ"], ["こうば"], []])
    }

    @MainActor func testMixedLabelsAndGlossLeaveAnIndependentUnmarkedOccurrence() async {
        let source = "🌐 これか\u{3099}｜犬《いぬ》と駅（ルビ:えき）と工場（こうば）と工場です。"
        let calls = Controls()
        let result = await Reader.suggestions([source]) { control in
            await calls.record(control)
            let text = control as NSString
            let first = text.range(of: "工場")
            return [.init(base: text.range(of: "犬"), reading: "わん", confidence: 1),
                    .init(base: text.range(of: "駅"), reading: "えき", confidence: 1),
                    .init(base: first, reading: "こうじょう", confidence: 0.65),
                    .init(base: first, reading: "こうば", confidence: 0.35),
                    .init(base: text.range(of: "工場", options: .backwards), reading: "こうじょう", confidence: 0.99)]
        }
        let inputs = await calls.inputs
        XCTAssertEqual(inputs, ["🌐 これか\u{3099}犬と駅と工場と工場です。"])
        let raw = source as NSString
        XCTAssertEqual(result[0].map(\.source), [raw.range(of: "工場（こうば）"), raw.range(of: "工場", options: .backwards)])
        XCTAssertEqual(result[0].map(\.reading), ["こうば", "こうじょう"])
        let line = LyricWordText(source, showsReadings: true, suggestions: result[0])
        XCTAssertEqual(line.spoken, "🌐 これか\u{3099}いぬとえきとこうばとこうじょうです。")
    }

    @MainActor func testNoUnmarkedReadingWithoutSeparateSupportOrWithUnresolvedAside() async {
        let sources = ["電車(でんしゃ)と電車です。", "電車(でんしゃ)と猫(らら)と駅です。"]
        let result = await Reader.suggestions(sources) { control in
            let text = control as NSString
            var rows = [Reader.Prediction(base: text.range(of: "電車"), reading: "でんしゃ", confidence: 1)]
            if control.contains("駅") { rows.append(.init(base: text.range(of: "駅"), reading: "えき", confidence: 1)) }
            return rows
        }
        for (source, suggestions) in zip(sources, result) {
            XCTAssertEqual(suggestions.map(\.source), [(source as NSString).range(of: "電車(でんしゃ)")])
        }
    }

    @MainActor func testMixedTimingIsCheckedInOriginalUTF16Coordinates() async {
        let source = "🌐 ここは｜駅《えき》と学校です。"
        let target = (source as NSString).range(of: "学校")
        let partial = NSRange(location: target.location, length: 1)
        let splitEmoji = NSRange(location: 1, length: 1)
        let result = await Reader.suggestions([source, source, source], timedWords: [[target], [partial], [splitEmoji]],
                                              predict: fixedReader("学校", "がっこう"))
        XCTAssertEqual(result[0].map(\.source), [target])
        XCTAssertTrue(result[1].isEmpty)
        XCTAssertTrue(result[2].isEmpty)
    }

    @MainActor func testPresentationUsesOnlyTheSuppliedKanaAtThisOccurrence() async throws {
        let source = "🌐 これは電車（デンシャ）と電車です。犬(おお)もいます。"
        let results = await Reader.annotations([source], predict: fixedReader("電車", "でんしゃ"))
        let suggestions = try XCTUnwrap(results.first)
        XCTAssertEqual(suggestions.count, 1)
        let span = try XCTUnwrap(suggestions.first)
        XCTAssertEqual(span.base, (source as NSString).range(of: "電車"))
        XCTAssertEqual(span.source, (source as NSString).range(of: "電車（デンシャ）"))
        XCTAssertEqual(span.reading, "デンシャ")

        let visible = LyricWordText(source, showsReadings: true, suggestions: suggestions)
        XCTAssertEqual(visible.spoken, "🌐 これはデンシャと電車です。犬(おお)もいます。")
        let displayed = try XCTUnwrap(visible.displayRange(span.base))
        XCTAssertEqual(displayed.length, 1)
        XCTAssertEqual(visible.originalSelection(displayed), "電車（デンシャ）")
        XCTAssertEqual(LyricWordText(source, showsReadings: true).spoken, source)
    }

    @MainActor func testLabeledSpansAndOrdinaryAsidesAreNeverProposed() async {
        let source = "｜猫《ねこ》と鳥(ルビ：とり)と犬（ルビ:いぬ）と駅(えき)です。"
        let results = await Reader.annotations([source], predict: fixedReader("駅", "えき"))
        XCTAssertEqual(results.first?.map(\.source), [(source as NSString).range(of: "駅(えき)")])
        XCTAssertEqual(LyricWordText(source, showsReadings: true).ruby.count, 3)

        let literal = ["（やったー）", "犬(はい)です。", "駅（ええ）だ。", "学校（ひみつ）です。", "駅 (えき)です。",
                       "電車（でんしゃ)です。", "犬(いぬです。", "猫（(ねこ)）です。", "駅（えき!）です。",
                       "猫(ねこ)ねこです。", "｜駅(えき)です。", "[01:23.45]駅(えき)です。", "これは駅です。"]
        let empty = await Reader.annotations(literal, predict: fixedReader("駅", "えき"))
        XCTAssertEqual(empty.count, literal.count)
        XCTAssertTrue(empty.allSatisfy(\.isEmpty))
    }

    @MainActor func testIndependentTimingVetoIsOccurrenceSpecific() async {
        let source = "これは学校(がっこう)と学校(がっこう)です。"
        let first = (source as NSString).range(of: "学校")
        let sung = (source as NSString).range(of: "がっこう")
        let second = (source as NSString).range(of: "学校", options: .backwards)
        let reader = fixedReader("学校", "がっこう")
        let result = await Reader.annotations([source], timedWords: [[first, sung, second]], predict: reader)
        XCTAssertEqual(result.first?.map(\.base), [second])

        let invalid = await Reader.annotations([source], timedWords: [[NSRange(location: NSNotFound, length: Int.max)]],
                                               predict: reader)
        XCTAssertTrue(invalid[0].isEmpty)
    }

    @MainActor func testReaderSeesNoGlossAndCanSupportARunnerUp() async {
        let source = "🌐 電車(でんしゃ)と工場（コウバ）があります。"
        let result = await Reader.annotations([source]) { control in
            XCTAssertEqual(control, "🌐 電車と工場があります。")
            let range = (control as NSString).range(of: "工場")
            return [.init(base: (control as NSString).range(of: "電車"), reading: "でんしゃ", confidence: 0.99),
                    .init(base: range, reading: "こうば", confidence: 0.345),
                    .init(base: range, reading: "こうじょう", confidence: 0.651),
                    .init(base: range, reading: "?", confidence: 0.004)]
        }
        XCTAssertEqual(result[0].map(\.reading), ["でんしゃ", "コウバ"])
        XCTAssertEqual(result[0].last?.base, (source as NSString).range(of: "工場"))
        XCTAssertEqual(result[0].last?.source, (source as NSString).range(of: "工場（コウバ）"))
    }

    @MainActor func testNoAutomaticCorrectionOrSpreadOfCreativeGloss() async {
        let source = "時計(あした)と時計です。"
        let results = await Reader.annotations([source]) { control in
            XCTAssertEqual(control, "時計と時計です。")
            let range = (control as NSString).range(of: "時計")
            return [.init(base: range, reading: "とけい", confidence: 0.99999),
                    .init(base: range, reading: "あした", confidence: 0.00001)]
        }
        XCTAssertTrue(results[0].isEmpty)
    }

    @MainActor func testMissingReaderOrNoSupportAlwaysPreservesOriginal() async {
        let lines = ["これは電車（でんしゃ）です。", "これは電車です。", "｜電車《でんしゃ》です。"]
        let supplied = await Reader.annotations(lines)
        let unmarked = await Reader.analyze(lines)
        let unsupported = await Reader.annotations(lines) { _ in [] }
        for rows in [supplied, unmarked, unsupported] {
            XCTAssertEqual(rows.count, lines.count)
            XCTAssertTrue(rows.allSatisfy(\.isEmpty))
        }
        XCTAssertEqual(LyricWordText(lines[2], showsReadings: true, suggestions: supplied[2]).spoken, "でんしゃです。")
    }

    @MainActor func testSuppliedAlternativeThresholdDoesNotSpreadToUnmarkedWord() async {
        let text = "これは工場(こうば)です。"
        let predict: Reader.Predictor = { control in
            let base = (control as NSString).range(of: "工場")
            return [.init(base: base, reading: "こうじょう", confidence: 0.75),
                    .init(base: base, reading: "こうば", confidence: 0.25)]
        }
        let supplied = await Reader.annotations([text], predict: predict)
        let unmarked = await Reader.analyze(["これは工場です。"], predict: predict)
        XCTAssertEqual(supplied[0].map(\.reading), ["こうば"])
        XCTAssertEqual(unmarked[0].map(\.reading), ["こうじょう"])
    }

    @MainActor func testSuggestionsRequireJapaneseAndMatchingWholeTokens() async {
        let lines = ["🌐 これは駅です。", "", "世界和平", "The station", "駅（えき）です。", "｜駅《えき》です。",
                     "駅（ルビ：えき）です。", "<00:10.32>駅です。", "これは生物です。", String(repeating: "ここは駅です。", count: 100)]
        let results = await Reader.analyze(lines, predict: fixedReader("駅", "えき"))
        XCTAssertEqual(results.count, lines.count)
        let target = (lines[0] as NSString).range(of: "駅")
        XCTAssertEqual(results[0].first?.reading, "えき")
        XCTAssertEqual(results[0].first?.source, target)
        XCTAssertEqual(results[0].first?.base, target)
        XCTAssertTrue(results.dropFirst().allSatisfy(\.isEmpty))
    }

    @MainActor func testInjectedReaderUsesEachLineAndLeavesOkuriganaInPlace() async {
        let lines = ["これは生物の授業です。", "これは生物なので冷蔵します。", "これは生物です。", "この道は長いです。"]
        let results = await Reader.analyze(lines) { text in
            if text.contains("長い") {
                let token = (text as NSString).range(of: "長い")
                return [.init(base: token, reading: "ながい", confidence: 0.777),
                        .init(base: token, reading: "ちょうい", confidence: 0.222),
                        .init(base: token, reading: "?", confidence: 0.001)]
            }
            let base = (text as NSString).range(of: "生物")
            let score = text.contains("授業") ? 0.97 : (text.contains("冷蔵") ? 0.03 : 0.5)
            return [.init(base: base, reading: "せいぶつ", confidence: score),
                    .init(base: base, reading: "なまもの", confidence: 1 - score)]
        }
        XCTAssertEqual(results.map { $0.map(\.reading) }, [["せいぶつ"], ["なまもの"], [], ["なが"]])
        XCTAssertEqual(LyricWordText(lines[3], showsReadings: true, suggestions: results[3]).spoken, "この道はながいです。")
    }

    @MainActor func testStemAndInflectedPredictionsKeepTheSameWholeWordTiming() async throws {
        let source = "🌙 これは｜駅《えき》で待つ。お帰り。"
        let raw = source as NSString
        let timing = [raw.range(of: "待つ"), raw.range(of: "お帰り")]
        for full in [false, true] {
            let result = await Reader.suggestions([source], timedWords: [timing]) { control in
                let clean = control as NSString
                return [.init(base: clean.range(of: full ? "待つ" : "待"), reading: full ? "マツ" : "ま", confidence: 1),
                        .init(base: clean.range(of: full ? "お帰り" : "帰"), reading: full ? "おかえり" : "かえ", confidence: 1)]
            }
            XCTAssertEqual(result[0].map(\.base), [raw.range(of: "待"), raw.range(of: "帰")])
            XCTAssertEqual(result[0].map(\.reading), ["ま", "かえ"])
            let line = LyricWordText(source, showsReadings: true, suggestions: result[0])
            XCTAssertEqual(line.spoken, "🌙 これはえきでまつ。おかえり。")
            for word in timing {
                let shown = try XCTUnwrap(line.displayRange(word))
                XCTAssertEqual(line.originalSelection(shown), raw.substring(with: word))
            }
        }
    }

    @MainActor func testWeakLeaderNarrowMarginAndMismatchedEndingAbstain() async {
        let source = "この道は長いです。"
        let token = (source as NSString).range(of: "長い")
        let weak = await Reader.analyze([source]) { _ in
            [.init(base: token, reading: "ながい", confidence: 0.749)]
        }
        let close = await Reader.analyze([source]) { _ in
            [.init(base: token, reading: "ながい", confidence: 0.75),
             .init(base: token, reading: "?", confidence: 0.26)]
        }
        let mismatch = await Reader.analyze([source], predict: fixedReader("長い", "ながく"))
        XCTAssertTrue(weak[0].isEmpty)
        XCTAssertTrue(close[0].isEmpty)
        XCTAssertTrue(mismatch[0].isEmpty)
    }

    @MainActor func testInvalidPredictionRangesScriptsAndScoresFailClosed() async {
        let line = "これは駅です。"
        let target = (line as NSString).range(of: "駅")
        let invalid: [Reader.Prediction] = [
            .init(base: NSRange(location: NSNotFound, length: Int.max), reading: "えき", confidence: 1),
            .init(base: NSRange(location: -1, length: 1), reading: "えき", confidence: 1),
            .init(base: target, reading: "eki", confidence: 1),
            .init(base: target, reading: "えき", confidence: .nan),
            .init(base: target, reading: "えき", confidence: 1.1)
        ]
        for value in invalid {
            let results = await Reader.analyze([line]) { _ in [value] }
            XCTAssertTrue(results[0].isEmpty)
        }
    }

    @MainActor func testBudgetAndCancellationPreserveRowAlignment() async {
        let lines = [String](repeating: "電車(でんしゃ)です。", count: 2_049)
        let reader = fixedReader("電車", "でんしゃ")
        let oversized = await Reader.annotations(lines, predict: reader)
        XCTAssertEqual(oversized.count, lines.count)
        XCTAssertTrue(oversized.allSatisfy(\.isEmpty))
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await Reader.annotations(Array(lines.prefix(2)), predict: reader)
        }.value
        XCTAssertEqual(cancelled.count, 2)
        XCTAssertTrue(cancelled.allSatisfy(\.isEmpty))
    }
}
