import Synchronization
import XCTest
@testable import Wharf

/// Exercise the real occurrence pass with a tiny, deterministic reader. No
/// model, network, playback session or private lyric fixtures are required.
final class TrackReadingsTests: XCTestCase {
    nonisolated private static func train(_ control: String) -> [JapaneseReadingSuggestions.Prediction] {
        control.ranges(of: "電車").map {
            .init(base: NSRange($0, in: control), reading: "でんしゃ", confidence: 0.99)
        }
    }

    private final class Trace: Sendable {
        let opened = Mutex(0)
        let inputs = Mutex([Data]())
    }

    @MainActor func testSingleSessionMemoizesControlsNotRenderedSpans() async throws {
        let trace = Trace()
        let pass = TrackReadingPass(directory: .temporaryDirectory) { _ in
            XCTAssertFalse(Thread.isMainThread)
            trace.opened.withLock { $0 += 1 }
            return { control in
                XCTAssertFalse(Thread.isMainThread)
                trace.inputs.withLock { $0.append(Data(control.utf8)) }
                return Self.train(control)
            }
        }
        let source = ["これが電車（デンシャ）です。", "これが電車(でんしゃ)です。", "これか\u{3099}電車(でんしゃ)です。"]
        let lyrics = TrackLyrics(contents: source.joined(separator: "\n"), source: "Song file")
        let rows = try await pass.run(lyrics.original, alignment: nil)
        XCTAssertEqual(trace.opened.withLock { $0 }, 1)
        XCTAssertEqual(trace.inputs.withLock { $0 }, [Data("これが電車です。".utf8), Data("これか\u{3099}電車です。".utf8)])
        XCTAssertEqual(rows[0]?.first?.reading, "デンシャ")
        XCTAssertEqual(rows[1]?.first?.reading, "でんしゃ")
        XCTAssertEqual(rows[2]?.first?.base, (source[2] as NSString).range(of: "電車"))
        XCTAssertNotEqual(rows[0]?.first?.base, rows[2]?.first?.base)
    }

    @MainActor func testTimingIsAppliedByOccurrenceNotLineTextOrSequenceAsOffset() async throws {
        let text = "これは電車（でんしゃ）です。"
        let document = SyncedLyricsStore.Original(source: .embedded, text: "\(text)\n\(text)", lines: [
            .init(sequence: 74, text: text, time: 1), .init(sequence: 12, text: text, time: 3)
        ])
        let sung = (text as NSString).range(of: "でんしゃ")
        let alignment = SyncedLyricsStore.Alignment(duration: 6, lines: [
            nil, .init(start: 3, end: 5, words: [.init(location: sung.location, length: sung.length, start: 4, end: 5)])
        ])
        let pass = TrackReadingPass(directory: .temporaryDirectory) { _ in Self.train }
        let rows = try await pass.run(document, alignment: alignment)
        XCTAssertEqual(rows[74]?.first?.reading, "でんしゃ")
        XCTAssertNil(rows[12])
    }

    @MainActor func testEnhancedLRCWordBoundarySurvivesParserStrippingTheTimestamp() async throws {
        let source = "[00:01]<00:01>これは電車<00:02>（でんしゃ）です。\n[00:03]これは電車（でんしゃ）です。"
        let lyrics = TrackLyrics(contents: source, source: "Lyrics file")
        XCTAssertEqual(lyrics.lines[0].text, lyrics.lines[1].text)
        let pass = TrackReadingPass(directory: .temporaryDirectory) { _ in Self.train }
        let rows = try await pass.run(lyrics.original, alignment: nil)
        XCTAssertNil(rows[0])
        XCTAssertEqual(rows[1]?.first?.reading, "でんしゃ")
    }

    @MainActor private final class Model: TrackReadingModel {
        var requests = [Bool]()
        var holdsNextRequest = false
        var pending: CheckedContinuation<Void, Never>?
        var uses = 0
        var releases = 0
        var cancellations = 0

        func requireModel(allowDownload: Bool) async throws -> URL {
            requests.append(allowDownload)
            if holdsNextRequest {
                holdsNextRequest = false
                await withCheckedContinuation { pending = $0 }
            }
            return .temporaryDirectory
        }

        func resume() { pending?.resume(); pending = nil }
        func beginUse() -> Bool {
            XCTAssertEqual(uses, releases)
            uses += 1
            return true
        }
        func endUse() { releases += 1 }
        func cancel() { cancellations += 1 }
    }

    @MainActor private func wait(until ready: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while !ready(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready())
    }

    @MainActor func testVisibilityAndConsentAreScopedToExactSourceAndRecording() async throws {
        let model = Model()
        let readings = TrackReadings(model: model) { _ in Self.train }
        let raw = "[00:01]これが電車（デンシャ）です。"
        let lyrics = TrackLyrics(contents: raw, source: "Song file")
        let item = UUID()
        readings.update(itemID: item, lyrics: lyrics)
        let id = try XCTUnwrap(readings.selection)
        XCTAssertTrue(model.requests.isEmpty)
        readings.suggest(for: id)
        readings.suggest(for: id)
        try await wait { readings.phase == .shown }
        let rows = readings.suggestions(itemID: item, lyrics: lyrics)
        XCTAssertEqual(rows[0]?.first?.reading, "デンシャ")
        readings.setVisible(false, for: id)
        readings.update(itemID: item, lyrics: lyrics)
        XCTAssertEqual(readings.phase, .hidden)
        XCTAssertTrue(readings.suggestions(itemID: item, lyrics: lyrics).isEmpty)
        readings.setVisible(true, for: id)
        XCTAssertEqual(readings.suggestions(itemID: item, lyrics: lyrics), rows)
        XCTAssertTrue(readings.suggestions(itemID: UUID(), lyrics: lyrics).isEmpty)
        let otherTime = TrackLyrics(contents: raw.replacingOccurrences(of: "00:01", with: "00:02"), source: "Song file")
        XCTAssertTrue(readings.suggestions(itemID: item, lyrics: otherTime).isEmpty)
        let otherBytes = TrackLyrics(contents: raw.replacingOccurrences(of: "が", with: "か\u{3099}"), source: "Song file")
        XCTAssertEqual(lyrics.original.text, otherBytes.original.text) // Canonically equal, unsafe offsets.
        XCTAssertTrue(readings.suggestions(itemID: item, lyrics: otherBytes).isEmpty)
        readings.update(itemID: item, lyrics: otherBytes)
        readings.suggest(for: id, allowDownload: true) // Confirmation from the previous document.
        XCTAssertEqual(readings.phase, .idle)
        XCTAssertNotEqual(id, readings.selection)
        XCTAssertEqual(model.requests, [false])
        XCTAssertEqual(model.releases, 1)
        readings.reset()
        XCTAssertNil(readings.selection)
    }

    @MainActor func testTrackSwitchDropsWaiterButExplicitCancelStopsTheTransfer() async throws {
        let model = Model()
        defer { model.resume() }
        let readings = TrackReadings(model: model) { _ in Self.train }
        let lyrics = TrackLyrics(contents: "これは電車です。", source: "Song file")
        readings.update(itemID: UUID(), lyrics: lyrics)
        model.holdsNextRequest = true
        readings.suggest(for: try XCTUnwrap(readings.selection), allowDownload: true)
        try await wait { model.pending != nil }
        readings.update(itemID: UUID(), lyrics: lyrics)
        XCTAssertEqual(model.cancellations, 0)
        let id = try XCTUnwrap(readings.selection)
        model.resume()
        model.holdsNextRequest = true
        readings.suggest(for: id)
        try await wait { model.pending != nil }
        readings.cancel()
        XCTAssertEqual(readings.phase, .idle)
        XCTAssertEqual(model.cancellations, 1)
        model.resume()
        readings.suggest(for: id)
        try await wait { readings.phase == .shown }
        XCTAssertEqual(model.requests, [true, false, false])
        XCTAssertEqual(model.uses, 1)
        XCTAssertEqual(model.releases, 1)
    }

    @MainActor func testNativeFailureIsNotAnEmptySuccessAndReleasesTheModel() async throws {
        let model = Model()
        let readings = TrackReadings(model: model) { _ in
            { _ in throw JapaneseContextReader.Failure.invalidData }
        }
        let item = UUID()
        let lyrics = TrackLyrics(contents: "これは電車です。", source: "Song file")
        readings.update(itemID: item, lyrics: lyrics)
        readings.suggest(for: try XCTUnwrap(readings.selection))
        try await wait { readings.phase == .failed(nil) }
        XCTAssertTrue(readings.suggestions(itemID: item, lyrics: lyrics).isEmpty)
        XCTAssertEqual(model.releases, 1)
    }
}
