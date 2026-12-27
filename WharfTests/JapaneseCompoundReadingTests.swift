import XCTest
@testable import Wharf

final class JapaneseCompoundReadingTests: XCTestCase {
    private typealias Reader = JapaneseReadingSuggestions

    @MainActor func testOneGlossOverTwoLatticePredictions() async throws {
        let source = "阿弥陀籤(あみだくじ)"
        // A tiny split dictionary: no whole-compound entry or downloaded model.
        let lexicon = try JapaneseLatticeLexicon(rows: Data("籤\tクジ|3|3000\n阿弥陀\tアミダ|3|3000\n".utf8))
        var lattice = try XCTUnwrap(JapaneseLattice("阿弥陀籤", lexicon: lexicon))
        let first = try XCTUnwrap(lattice.nodes.firstIndex { $0.span == 0..<3 })
        lattice.nodes[first].score = 10
        let rows = try lattice.predictions(transitions: .init(repeating: .init(repeating: 0, count: 8), count: 10))
        let leaders = rows.filter { $0.reading != "?" }
        XCTAssertEqual(leaders.map(\.base), [NSRange(location: 0, length: 3), NSRange(location: 3, length: 1)])
        XCTAssertEqual(leaders.map(\.reading), ["あみだ", "くじ"])

        let result = await Reader.suggestions([source]) { control in
            XCTAssertEqual(control, "阿弥陀籤")
            return rows
        }
        let base = NSRange(location: 0, length: 4)
        XCTAssertEqual(result[0], [.init(source: NSRange(location: 0, length: 11), base: base, reading: "あみだくじ")])
        let line = LyricWordText(source, showsReadings: true, suggestions: result[0])
        XCTAssertEqual(line.spoken, "あみだくじ")
        let selection = try XCTUnwrap(line.displayRange(base))
        XCTAssertEqual(selection.length, 1)
        XCTAssertEqual(line.originalSelection(selection), source)
        XCTAssertEqual(LyricWordText(source, showsReadings: true).spoken, source)
    }

    @MainActor func testDifferentTokenizationKeepsSuppliedSpellingAndOccurrenceTiming() async {
        let source = "🌐 電車(でんしゃ)、電車（デンシャ）！"
        let raw = source as NSString
        let second = raw.range(of: "電車", options: .backwards)
        let split = NSRange(location: second.location, length: 1)
        let timing = [[raw.range(of: "でんしゃ"), second], [split]]
        let result = await Reader.suggestions([source, source], timedWords: timing) { control in
            XCTAssertEqual(control, "🌐 電車、電車！")
            return control.ranges(of: "電車").flatMap { range -> [Reader.Prediction] in
                let start = NSRange(range, in: control).location
                return [.init(base: NSRange(location: start, length: 1), reading: "でん", confidence: 0.99),
                        .init(base: NSRange(location: start + 1, length: 1), reading: "しゃ", confidence: 0.99)]
            }
        }
        XCTAssertEqual(result[0], [.init(source: raw.range(of: "電車（デンシャ）"), base: second, reading: "デンシャ")])
        XCTAssertEqual(result[1].map(\.source), [raw.range(of: "電車(でんしゃ)")])
        let line = LyricWordText(source, showsReadings: true, suggestions: result[0])
        XCTAssertEqual(line.spoken, "🌐 電車(でんしゃ)、デンシャ！")
        XCTAssertEqual(line.validatedRange(second), second)
    }

    @MainActor func testPartialWeakOrMismatchedEvidenceDoesNotHideParentheses() async {
        let first = Reader.Prediction(base: NSRange(location: 0, length: 3), reading: "あみだ", confidence: 1)
        let last = Reader.Prediction(base: NSRange(location: 3, length: 1), reading: "くじ", confidence: 1)
        let source = "阿弥陀籤(あみだくじ)"
        let unsupported: [[Reader.Prediction]] = [
            [first],
            [first, .init(base: last.base, reading: "くじ", confidence: 0.74)],
            [first, .init(base: last.base, reading: "?", confidence: 0.6),
             .init(base: last.base, reading: "くじ", confidence: 0.4)],
            [.init(base: NSRange(location: 0, length: 2), reading: "あみだ", confidence: 1), last],
            [first, .init(base: NSRange(location: 2, length: 2), reading: "くじ", confidence: 1)]
        ]
        for parts in unsupported {
            let result = await Reader.suggestions([source]) { _ in parts }
            XCTAssertTrue(result[0].isEmpty)
        }
        let literal = ["阿弥陀籤(あみだよ)", "阿弥陀籤 (あみだくじ)", "阿弥陀籤(あみだ、くじ)",
                       "阿弥陀籤(あみだ くじ)", "阿弥陀籤(あみだくじ)あみだくじ"]
        let result = await Reader.suggestions(literal) { _ in [first, last] }
        XCTAssertTrue(result.allSatisfy(\.isEmpty))
    }
}
