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

    private typealias Store = SyncedLyricsStore
    private let producer = Store.Producer(modelVersion: "fixture", algorithmVersion: 1)
    private var recording: Store.Recording {
        let version = Store.Version.complete(size: 1, sha256: Data(repeating: 1, count: 32))
        return .init(scope: "fixture", id: "ruby", version: version, currentVersion: { version })
    }

    @MainActor func testBaseCuesSurviveOfflineReloadAndOriginalTimingSwitch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let forms = ["茶室(ルビ：ちゃしつ)", "茶室（ルビ: ちゃしつ ）", "｜茶室《ちゃしつ》"]
        let source = "🌕" + forms.joined(separator: "、") + "、庭！"
        let raw = "[00:00.50]\(source)\r\n[00:05.00]庭（ええと）\r\n"
        let original = TrackLyrics(contents: raw, source: "Fixture").original
        let input = try tokenizer().encode(lines: original.lines.map(\.text))
        XCTAssertEqual(input.sourceLineIndices, [0])
        let words = input.words.filter(\.safeToTime).enumerated().map { index, word in
            Store.Word(location: word.utf16.lowerBound, length: word.utf16.count,
                       start: Double(index) + 1, end: Double(index) + 1.5)
        }
        let timing = Store.LineTiming(start: 1, end: 4.5, words: words)
        let alignment = Store.Alignment(duration: 6, lines: [timing, nil])
        let store = Store(applicationSupport: directory)
        let saved = try await store.synchronize(recording, original: original, producer: producer,
                                                currentOriginal: { original }, align: { alignment })
        let offline = Store(applicationSupport: directory)
        let loaded = try await offline.load(recording)
        let restored = try XCTUnwrap(loaded)
        XCTAssertEqual(restored, saved)
        XCTAssertTrue(restored.original.text.utf8.elementsEqual(raw.utf8))
        XCTAssertEqual(TrackLyrics(saved: restored).lines.map(\.time), [1, 5])
        let text = try XCTUnwrap(restored.original.lines.first?.text)
        let line = LyricWordText(text, showsReadings: true)
        for (index, form) in forms.enumerated() {
            let highlight = try XCTUnwrap(restored.highlight(at: Double(index) + 1.1))
            let range = NSRange(location: highlight.word.location, length: highlight.word.length)
            XCTAssertEqual((text as NSString).substring(with: range), "茶室")
            let selection = try XCTUnwrap(line.displayRange(range))
            XCTAssertEqual(line.originalSelection(selection), form)
        }
        let plain = try XCTUnwrap(restored.highlight(at: 4.1)?.word)
        XCTAssertEqual(NSRange(location: plain.location, length: plain.length), (text as NSString).range(of: "庭"))
        XCTAssertNil(restored.highlight(at: 1.5))
        XCTAssertNil(restored.highlight(at: 5))
        let literal = try await offline.setUseSyncedTiming(false, for: recording, matching: original)
        XCTAssertNil(literal.highlight(at: 1.1))
        XCTAssertEqual(TrackLyrics(saved: literal).lines, original.lines)
        let reloaded = try await offline.load(recording)
        XCTAssertEqual(reloaded, literal)
        let enabled = try await offline.setUseSyncedTiming(true, for: recording, matching: original)
        XCTAssertEqual(enabled, saved)
    }

    @MainActor func testStoreRejectsSplitBaseDuplicateReadingAndAmbiguousCues() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Store(applicationSupport: directory)
        var cases = [(String, [String])]()
        for form in ["茶室(ルビ：ちゃしつ)", "茶室（ルビ: ちゃしつ ）", "｜茶室《ちゃしつ》"] {
            cases.append((form, [form]))
            cases.append((form, ["ちゃしつ"]))
            cases.append((form, ["茶", "室"]))
            cases.append((form, ["茶室", "ちゃしつ"]))
        }
        for text in ["茶室（ちゃしつ）", "茶室(ちゃしつ)", "茶室(ルビ：ちゃしつ）", "茶室（ルビ:）", "｜茶室《tea》", "｜茶室《ちゃしつ"] {
            cases.append((text, [text]))
        }
        for (text, parts) in cases {
            let original = TrackLyrics(contents: text, source: "Fixture").original
            let words = parts.enumerated().map { index, part in
                let range = (text as NSString).range(of: part)
                return Store.Word(location: range.location, length: range.length, start: Double(index), end: Double(index + 1))
            }
            let timing = Store.LineTiming(start: 0, end: Double(words.count), words: words)
            let alignment = Store.Alignment(duration: 3, lines: [timing])
            do {
                try await store.synchronize(recording, original: original, producer: producer,
                                            currentOriginal: { original }, align: { alignment })
                XCTFail("Unexpected timing for \(text): \(parts)")
            } catch Store.Failure.invalidAlignment { }
        }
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
