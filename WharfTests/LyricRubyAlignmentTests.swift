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

    // MARK: - Measured neighbours and retained original cues

    private var originalCues: Store.Original {
        TrackLyrics(contents: "[00:01.00]甲\r\n[00:02.00]乙\r\n[00:03.00]丙\r\n", source: "Fixture").original
    }

    /// Inclusive 10 ms frames, with optional subframe corrections in milliseconds.
    private func unit(_ frames: ClosedRange<Int>, onMS: Int = 0, offMS: Int = 0,
                      confidence: Float = 12) -> HyperSyncDecoder.Unit {
        .init(onFrame: frames.lowerBound, offFrame: frames.upperBound,
              startSec: Double(frames.lowerBound * 10 - 5 + onMS) / 1000,
              endSec: Double(frames.upperBound * 10 + 5 + offMS) / 1000, confidence: confidence)
    }

    private var lateUnits: [HyperSyncDecoder.Unit] {
        [unit(121...209), unit(221...309), unit(321...409)]
    }

    private func singleWord(_ start: Double, _ end: Double) -> Store.LineTiming {
        .init(start: start, end: end, words: [.init(location: 0, length: 1, start: start, end: end)])
    }

    private func reconstruct(_ original: Store.Original, _ units: [HyperSyncDecoder.Unit],
                             duration: Double = 5, voicedThrough: Int = .max, restored: [Double] = []) throws -> Store.Alignment {
        let input = try tokenizer().encode(lines: original.lines.map(\.text))
        XCTAssertEqual(input.spans.count, units.count)
        let lines = input.lineUnitSpans.map { span in
            let row = units.dropFirst(span.lowerBound).prefix(span.count)
            return HyperSyncDecoder.Line(unitSpan: span, startSec: row.first?.startSec, endSec: row.last?.endSec)
        }
        let centers = units.map { ($0.onFrame + $0.offFrame) / 16 }
        let path = HyperSyncDecoder.Alignment(centers80: centers, units: units, lines: lines)
        var vocal = [Float](repeating: -1, count: Int(duration * 100) + 1)
        for unit in units {
            for frame in unit.onFrame...unit.offFrame where frame <= voicedThrough { vocal[frame] = 1 }
        }
        let scores = HyperSyncDecoder.Scores(mOn: [], mSus: [], mOff: [], bndOnLogit: [], bndOffLogit: [],
                                             vocalLogit: vocal, vgScore: [], deltaOn: [], deltaOff: [],
                                             m80ms: [], vocal80Logit: [])
        // Even rejection cases must get past whole-path consensus to test the row gates.
        XCTAssertTrue(HyperSyncRuntime.supported(path, scores: scores))
        return try HyperSyncAlignment.reconstruct(original: original, tokens: input, path: path,
                                                  scores: scores, duration: duration, restoredCues: restored)
    }

    private func assertNoReliableMatch(_ result: @autoclosure () throws -> Store.Alignment,
                                       file: StaticString = #filePath, line: UInt = #line) {
        do {
            let alignment = try result()
            XCTFail("Unexpected timing: \(alignment.lines)", file: file, line: line)
        } catch HyperSyncRuntime.Failure.noReliableMatch { }
        catch { XCTFail("Unexpected failure: \(error)", file: file, line: line) }
    }

    @MainActor func testLateMeasuredTailsAndRestsSurviveReloadAndOriginalTimingSwitch() async throws {
        let original = originalCues
        let alignment = try reconstruct(original, lateUnits)
        XCTAssertEqual(alignment.lines, [singleWord(1.205, 2.095), singleWord(2.205, 3.095), singleWord(3.205, 4.095)])

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Store(applicationSupport: directory)
        let saved = try await store.synchronize(recording, original: original, producer: producer,
                                                currentOriginal: { original }, align: { alignment })
        let offline = Store(applicationSupport: directory)
        let loaded = try await offline.load(recording)
        let restored = try XCTUnwrap(loaded)
        XCTAssertEqual(restored, saved)
        XCTAssertEqual(restored.original, original)
        let track = TrackLyrics(saved: restored)
        for (index, tail) in [2.05, 3.05, 4.05].enumerated() {
            let cue = KaraokeCue(track, at: tail, ended: false)
            XCTAssertEqual(cue.current?.id, original.lines[index].sequence)
            XCTAssertEqual(cue.highlight?.sequence, original.lines[index].sequence)
            XCTAssertEqual(cue.highlight, restored.highlight(at: tail))
        }
        for time in [2.095, 2.15] {
            let gap = KaraokeCue(track, at: time, ended: false)
            XCTAssertNil(gap.current)
            XCTAssertNil(gap.highlight)
            XCTAssertNil(restored.highlight(at: time))
            XCTAssertEqual(gap.next?.text, "乙")
        }
        let disabled = try await offline.setUseSyncedTiming(false, for: recording, matching: original)
        let literal = TrackLyrics(saved: disabled)
        XCTAssertEqual(literal.lines, original.lines)
        let cue = KaraokeCue(literal, at: 2.05, ended: false)
        XCTAssertEqual(cue.current?.text, "乙")
        XCTAssertNil(cue.highlight)
        let enabled = try await offline.setUseSyncedTiming(true, for: recording, matching: original)
        XCTAssertEqual(enabled, saved)
    }

    func testEarlyMeasurementsKeepRepeatedOccurrencesDistinctAndExactCuesStayExact() throws {
        let repeated = TrackLyrics(contents: "[00:02][00:03][00:04]甲", source: "Fixture").original
        let early = try reconstruct(repeated, [unit(91...179), unit(191...279), unit(291...379)])
        XCTAssertEqual(early.lines, [singleWord(0.905, 1.795), singleWord(1.905, 2.795), singleWord(2.905, 3.795)])
        // Restoring the first cue at 2 s now blocks the second, then the third.
        let weakFirst = [unit(91...179, confidence: 9), unit(191...279), unit(291...379)]
        assertNoReliableMatch(try reconstruct(repeated, weakFirst))

        let exact = try reconstruct(originalCues, [unit(100...189, onMS: 5), unit(200...289, onMS: 5),
                                                   unit(300...389, onMS: 5)])
        XCTAssertEqual(exact.lines, [singleWord(1, 1.895), singleWord(2, 2.895), singleWord(3, 3.895)])
    }

    func testRecoveredIndentStillFencesAlignmentWithoutTakingASlot() throws {
        let track = TrackLyrics(contents: "[00:01]甲\n  [00:01.99]\n[00:02]乙\n[00:03]丙", source: "Lyrics file")
        XCTAssertEqual(track.restoredCues, [1.99])
        let result = try reconstruct(track.original, lateUnits, restored: track.restoredCues)
        XCTAssertEqual(result.lines, [nil, singleWord(2.205, 3.095), singleWord(3.205, 4.095)])
        let tie = try reconstruct(track.original, lateUnits, restored: [2])
        XCTAssertEqual(tie.lines, [nil, nil, singleWord(3.205, 4.095)])
    }

    func testTimedBlankStillFencesThePrecedingTail() throws {
        let raw = "[00:01]甲\n[00:02]\n[00:02.20]乙\n[00:03]丙"
        let original = TrackLyrics(contents: raw, source: "Fixture").original
        let result = try reconstruct(original, lateUnits)
        XCTAssertEqual(result.lines, [nil, nil, singleWord(2.205, 3.095), singleWord(3.205, 4.095)])
    }

    func testDuplicateAndReversedOriginalCuesCannotReleaseEachOther() throws {
        // Supply display order directly: the LRC parser would sort the inversion away.
        for second in [2.0, 2.05] {
            let original = Store.Original(source: .embedded, text: "甲\n乙\n丙\n丁", lines: [
                .init(sequence: 81, text: "甲", time: 1), .init(sequence: 17, text: "乙", time: second),
                .init(sequence: 42, text: "丙", time: 2), .init(sequence: 3, text: "丁", time: 3)
            ])
            let result = try reconstruct(original, [unit(121...209), unit(221...259), unit(271...299), unit(321...409)])
            XCTAssertEqual(result.lines, [nil, nil, nil, singleWord(3.205, 4.095)], "Second cue: \(second)")
        }
    }

    func testWithheldLastCueRestoresFencesBackThroughBothNeighbours() throws {
        // 9 clears the unit floor but not the line's strong-unit threshold. In
        // the next case only 44 of the final 89 inclusive frames are voiced.
        let weak = [unit(121...209), unit(221...309), unit(321...409, confidence: 9)]
        assertNoReliableMatch(try reconstruct(originalCues, weak))
        assertNoReliableMatch(try reconstruct(originalCues, lateUnits, voicedThrough: 364))

        // One strong word out of two passes the line threshold, but the last
        // unit is below 7. Four units keep that outlier below the global quartile.
        let low = TrackLyrics(contents: "[00:01]甲\n[00:02]乙\n[00:03]丙丁", source: "Fixture").original
        let lowUnit = [unit(121...209), unit(221...309), unit(321...359), unit(361...409, confidence: 6)]
        assertNoReliableMatch(try reconstruct(low, lowUnit))

        // The ambiguous last line has no model row. Keep three real units so
        // rejection can't be attributed to the runtime's minimum path size.
        let unsafe = TrackLyrics(contents: "[00:01]甲乙\n[00:02]丙\n[00:03]夜（ああ）", source: "Fixture").original
        assertNoReliableMatch(try reconstruct(unsafe, [unit(121...159), unit(161...209), unit(221...309)]))

        let independent = try reconstruct(originalCues, [unit(121...199), weak[1], weak[2]])
        XCTAssertEqual(independent.lines, [singleWord(1.205, 1.995), nil, nil])
    }

    func testOnlyTinySharedFrameCrossingShortensAnEnd() throws {
        let second = unit(210...309, onMS: -1)
        let tiny = try reconstruct(originalCues, [unit(121...209, offMS: 1), second, unit(321...409)])
        XCTAssertEqual(tiny.lines, [singleWord(1.205, 2.094), singleWord(2.094, 3.095), singleWord(3.205, 4.095)])
        let overlap = try reconstruct(originalCues, [unit(121...209, offMS: 2), second, unit(321...409)])
        XCTAssertEqual(overlap.lines, [nil, nil, singleWord(3.205, 4.095)])
    }

    func testOwnOnsetRadiusAndRecordingEndRemainHardLimits() throws {
        // 1.205 s in either direction is outside the decoder's 1.2 s search radius.
        let late = TrackLyrics(contents: "[00:00]甲\n[00:01]乙\n[00:02]丙", source: "Fixture").original
        let early = TrackLyrics(contents: "[00:02.41]甲\n[00:03.41]乙\n[00:04.41]丙", source: "Fixture").original
        assertNoReliableMatch(try reconstruct(late, lateUnits))
        assertNoReliableMatch(try reconstruct(early, lateUnits))
        // Frame 409 exists even if its refined end falls beyond the recording.
        assertNoReliableMatch(try reconstruct(originalCues, lateUnits, duration: 4.09))
        let exactEnd = try reconstruct(originalCues, lateUnits, duration: 4.095)
        XCTAssertEqual(exactEnd.lines.last ?? nil, singleWord(3.205, 4.095))

        let atEnd = TrackLyrics(contents: "[00:01]甲\n[00:02]乙\n[00:04.10]丙", source: "Fixture").original
        let result = try reconstruct(atEnd, lateUnits, duration: 4.10)
        XCTAssertEqual(result.lines, [singleWord(1.205, 2.095), singleWord(2.205, 3.095), nil])
    }
}
