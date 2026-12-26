import XCTest
@testable import Wharf

/// Tiny invented rows and known path weights. No model download or personal
/// content required to exercise the actual lattice and posterior decoder.
final class JapaneseContextReaderTests: XCTestCase {
    private let neutral = [[Double]](repeating: [Double](repeating: 0, count: 8), count: 10)

    private func lexicon(_ entries: [String: String]) throws -> JapaneseLatticeLexicon {
        let rows = entries.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
            .map { "\($0.key)\t\($0.value)\n" }.joined()
        return try JapaneseLatticeLexicon(rows: Data(rows.utf8))
    }

    func testLookupIncludesFirstLastAndNonwordPrefixes() throws {
        let words = try lexicon(["杉": "スギ|1|5000", "杉林": "スギバヤシ|2|4000", "蓮根": "レンコン|3|6000"])
        let first = try words.lookup(Array("杉".utf8))
        XCTAssertTrue(first.canExtend)
        XCTAssertEqual(first.entries.first?.reading, "スギ")
        let middle = try words.lookup(Array("杉林".utf8))
        XCTAssertFalse(middle.canExtend)
        XCTAssertEqual(middle.entries.first?.flags, 2)
        let prefix = try words.lookup(Array("蓮".utf8))
        XCTAssertTrue(prefix.canExtend)
        XCTAssertTrue(prefix.entries.isEmpty)
        let last = try words.lookup(Array("蓮根".utf8))
        XCTAssertFalse(last.canExtend)
        XCTAssertEqual(last.entries.first?.cost, 6_000)
        for absent in ["あ", "林", "雲"] {
            let result = try words.lookup(Array(absent.utf8))
            XCTAssertTrue(result.entries.isEmpty)
            XCTAssertFalse(result.canExtend)
        }
    }

    func testFeatureFrequencyPrecedesPruningAndForcedEdgesAreNotScored() throws {
        let words = try lexicon([
            "雨": "アメ|3|3000,ウ|2|5100,アマ|3|3990,エ|1|10000,ア|0|15000",
            "雨雲": "アマグモ|3|5000", "雲": "クモ|3|3000"
        ])
        let lattice = try XCTUnwrap(JapaneseLattice("雨雲を。", lexicon: words))
        let single = lattice.nodes.filter { $0.span == 0..<1 }
        XCTAssertEqual(single.map(\.reading), ["アマ", "アメ"])
        let first = try XCTUnwrap(single.first)
        XCTAssertEqual(first.kind, 4)
        XCTAssertEqual(first.features, [0, 1, 1, 1, 0.2, Float(1) / 6, 1, 1])
        XCTAssertEqual(lattice.nodes.filter { $0.span == 2..<3 }.map(\.reading), ["オ", "ヲ"])
        XCTAssertEqual(lattice.nodes.last?.kind, 0)
        XCTAssertEqual(lattice.scored, Array(0..<6))
    }

    func testCompoundMarginalIncludesSplitPathAndBoundaryTransitions() throws {
        let words = try lexicon([
            "白": "シラ|3|4000", "白雪": "シラユキ|3|5000,ハクセツ|3|8000", "雪": "ユキ|3|3000"
        ])
        var lattice = try XCTUnwrap(JapaneseLattice("白雪", lexicon: words))
        for i in lattice.nodes.indices where lattice.nodes[i].span.count == 2 {
            let weight: Double = lattice.nodes[i].reading == "シラユキ" ? 3 : 2
            lattice.nodes[i].score = log(weight)
        }
        var transitions = neutral
        transitions[8][2] = log(2.0)
        transitions[9][2] = log(2.0)
        transitions[4][4] = log(2.0)
        // Two direct paths weighing 12 and 8; split path weighs 2 and
        // contributes to the first pronunciation, not a separate result.
        let values = try lattice.predictions(transitions: transitions)
        XCTAssertEqual(values.map(\.reading), ["しらゆき", "はくせつ"])
        XCTAssertTrue(values.allSatisfy { $0.base == NSRange(location: 0, length: 2) })
        XCTAssertEqual(try XCTUnwrap(values.first).confidence, 14.0 / 22, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(values.last).confidence, 8.0 / 22, accuracy: 1e-10)
    }

    func testCrossingCompoundStillReducesBothSplitConfidences() throws {
        let words = try lexicon(["白": "シラ|3|4000", "白雪": "ハクセツ|3|8000", "雪": "ユキ|3|3000"])
        var lattice = try XCTUnwrap(JapaneseLattice("白雪", lexicon: words))
        lattice.nodes[0].score = log(3.0)
        let values = try lattice.predictions(transitions: neutral)
        XCTAssertEqual(values.map(\.reading), ["しら", "?", "ゆき", "?"])
        XCTAssertEqual(values.map(\.base.location), [0, 0, 1, 1])
        for row in values { XCTAssertEqual(row.confidence, row.reading == "?" ? 0.25 : 0.75, accuracy: 1e-10) }
    }

    func testUsesOccurrenceSpecificUTF16BasesAndLeavesOkuriganaAlone() throws {
        let words = try lexicon(["開く": "ヒラク|3|7000,アク|3|7200"])
        let text = "🚢 e\u{301}開く、開く"
        var lattice = try XCTUnwrap(JapaneseLattice(text, lexicon: words))
        for i in lattice.nodes.indices where lattice.nodes[i].span.count == 2 {
            let node = lattice.nodes[i]
            let preferred = node.span.lowerBound == 4 ? "アク" : "ヒラク"
            let weight: Double = node.reading == preferred ? 8 : 2
            lattice.nodes[i].score = log(weight)
        }
        let values = try lattice.predictions(transitions: neutral)
        let first = values.filter { $0.base == NSRange(location: 5, length: 1) }
        let second = values.filter { $0.base == NSRange(location: 8, length: 1) }
        XCTAssertEqual(first.map(\.reading), ["あ", "ひら", "?"])
        XCTAssertEqual(second.map(\.reading), ["ひら", "あ", "?"])
        XCTAssertEqual(try XCTUnwrap(first.first).confidence, 8.0 / 11, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(second.first).confidence, 8.0 / 11, accuracy: 1e-10)
    }

    func testAdjacentKanaDoNotForceOrInventAReading() throws {
        let words = try lexicon(["森": "モリ|3|4000,シン|2|5000"])
        let lattice = try XCTUnwrap(JapaneseLattice("森（らら）", lexicon: words))
        let values = try lattice.predictions(transitions: neutral)
        XCTAssertEqual(values.map(\.reading), ["しん", "もり"])
        for row in values { XCTAssertEqual(row.confidence, 0.5, accuracy: 1e-10) }
        let variant = try XCTUnwrap(JapaneseLattice("森\u{fe0f}", lexicon: words))
        XCTAssertTrue(try variant.predictions(transitions: neutral).isEmpty)
    }

    func testRejectsInvalidRowsAndOverBudgetLines() throws {
        XCTAssertThrowsError(try JapaneseLatticeLexicon(rows: Data("x".utf8)))
        let words = try lexicon(["草": "クサ|2|oops"])
        XCTAssertThrowsError(try JapaneseLattice("草", lexicon: words))
        XCTAssertNil(try JapaneseLattice(String(repeating: "草", count: 97), lexicon: words))
        XCTAssertNil(try JapaneseLattice("かな", lexicon: words))
    }
}
