import XCTest
@testable import Wharf

final class LyricRubyAlignmentTests: XCTestCase {
    /// Enough of the byte alphabet for the real segmentation and encoding path.
    /// No download, learned vocabulary, audio or inference is needed.
    private func tokenizer() throws -> HyperSyncTokens {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let tokenizer = directory.appendingPathComponent("tokenizer")
        try FileManager.default.createDirectory(at: tokenizer, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var vocabulary = [String: Int]()
        var next = 256
        for byte in 0..<256 {
            let scalar: Int
            switch byte {
            case 33...126, 161...172, 174...255: scalar = byte
            default: scalar = next; next += 1
            }
            vocabulary[String(try XCTUnwrap(Unicode.Scalar(scalar)))] = byte
        }
        vocabulary["ab"] = 256
        try JSONEncoder().encode(["keep_old_ids": Array(0...256)]).write(to: directory.appendingPathComponent("vocab_map.json"))
        try JSONEncoder().encode(vocabulary).write(to: tokenizer.appendingPathComponent("vocab.json"))
        try Data("a b\n".utf8).write(to: tokenizer.appendingPathComponent("merges.txt"))
        return try HyperSyncTokens(model: directory)
    }

    func testLabelledReadingsContributeOnlyTheirSpokenUnits() throws {
        XCTAssertTrue(HyperSyncTokens.accepts(lines: ["茶室(ルビ：ちゃしつ)"]))
        XCTAssertFalse(HyperSyncTokens.accepts(lines: ["青空（ルビ: そら）"])) // only two units
        let source = "🌕の茶室(ルビ：ちゃしつ)、空（ルビ: そら ）と｜宇宙《そら》"
        let tokens = try tokenizer()
        let input = try tokens.encode(lines: [source])
        XCTAssertEqual(input.sourceLines, [source])
        XCTAssertTrue(input.unsafeSpans.isEmpty)
        XCTAssertEqual(input.lineMetaPrior, [0.02]) // a label colon isn't metadata
        XCTAssertEqual(input.unitTexts, ["の", "ちゃ", "し", "つ", "そ", "ら", "と", "そ", "ら"])
        XCTAssertEqual(input.words.map(\.units), [0..<1, 1..<4, 4..<6, 6..<7, 7..<9])
        let authored = input.words.filter { $0.markupUTF16 != nil }
        XCTAssertEqual(authored.map(\.utf16), LyricAnnotation.parse(source).map { $0.base.location..<NSMaxRange($0.base) })
        let first = try XCTUnwrap(authored.first)
        XCTAssertEqual(first.utf16, 3..<5)
        XCTAssertEqual(first.readingUTF16, 9..<13)
        XCTAssertEqual(first.markupUTF16, 3..<14)
        let credit = try tokens.encode(lines: ["作曲：空（ルビ: そら）"])
        XCTAssertEqual(credit.lineMetaPrior, [0.97])
    }

    func testDecodedReadingProducesOneBaseCue() throws {
        let source = "🌕茶室(ルビ：ちゃしつ)！"
        let original = TrackLyrics(contents: source, source: "Fixture").original
        let input = try tokenizer().encode(lines: [source])
        // Supply only the decoded path and vocal head needed by reconstruction.
        let units: [HyperSyncDecoder.Unit] = [
            .init(onFrame: 0, offFrame: 8, startSec: 0, endSec: 0.08, confidence: 12),
            .init(onFrame: 10, offFrame: 18, startSec: 0.1, endSec: 0.18, confidence: 12),
            .init(onFrame: 20, offFrame: 28, startSec: 0.2, endSec: 0.28, confidence: 12)
        ]
        let path = HyperSyncDecoder.Alignment(centers80: [0, 1, 2], units: units,
                                              lines: [.init(unitSpan: 0..<3, startSec: 0, endSec: 0.28)])
        let scores = HyperSyncDecoder.Scores(mOn: [], mSus: [], mOff: [], bndOnLogit: [], bndOffLogit: [],
                                             vocalLogit: Array(repeating: 1, count: 30), vgScore: [],
                                             deltaOn: [], deltaOff: [], m80ms: [], vocal80Logit: [])
        let result = try HyperSyncAlignment.reconstruct(original: original, tokens: input, path: path,
                                                        scores: scores, duration: 1)
        let timing = try XCTUnwrap(result.lines.first ?? nil)
        XCTAssertEqual(timing.words, [.init(location: 2, length: 2, start: 0, end: 0.28)])
    }

    func testAmbiguousParenthesesWithholdTheWholeLine() throws {
        let lines = ["夜（ああ）", "青空（あおぞら）", "（ええと）", "山(ルビ：やま）", "茶室(ルビ：ちゃしつ)（ええと）"]
        XCTAssertFalse(HyperSyncTokens.accepts(lines: lines))
        let input = try tokenizer().encode(lines: lines)
        XCTAssertEqual(input.sourceLines, lines)
        XCTAssertTrue(input.unitTexts.isEmpty)
        XCTAssertTrue(input.words.allSatisfy { !$0.safeToTime })
        XCTAssertEqual(input.unsafeSpans.map(\.lineIndex), Array(lines.indices))
        XCTAssertTrue(input.unsafeSpans.allSatisfy { $0.reason == .ambiguousParentheses })
    }
}
