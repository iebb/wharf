import Combine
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
        let readerUnavailable = PassthroughSubject<Void, Never>()
        var installed = true
        var requests = [Bool]()
        var holdsNextRequest = false
        var pending: CheckedContinuation<Void, Never>?
        var failure: JapaneseReaderModel.Failure?
        var completions = 0
        var uses = 0
        var releases = 0
        var cancellations = 0

        func requireModel(allowDownload: Bool) async throws -> URL {
            requests.append(allowDownload)
            defer { completions += 1 }
            if holdsNextRequest {
                holdsNextRequest = false
                // Deliberately allow late success after cancellation, including
                // the case in which a package was already atomically published.
                await withCheckedContinuation { pending = $0 }
            }
            if let failure { throw failure }
            if allowDownload { installed = true }
            guard installed else {
                readerUnavailable.send()
                throw JapaneseReaderModel.Failure.notInstalled
            }
            return .temporaryDirectory
        }

        func resume() { pending?.resume(); pending = nil }
        func beginUse() -> Bool {
            XCTAssertTrue(installed)
            XCTAssertEqual(uses, releases)
            uses += 1
            return true
        }
        func endUse() { releases += 1 }
        func cancel() { cancellations += 1 }
    }

    private let suite = "TrackReadingsTests.\(UUID().uuidString)"

    override func tearDown() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    @MainActor private func settings(_ model: Model) throws -> JapaneseReadingPreference {
        JapaneseReadingPreference(model: model, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
    }

    @MainActor private func wait(until ready: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while !ready(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready())
    }

    @MainActor func testOptInFollowsSongsAndAuthorizedOfflineLyricsAcrossRelaunch() async throws {
        let a = TrackLyrics(contents: "[00:01]これは電車（デンシャ）です。", source: "Song file")
        let b = TrackLyrics(contents: "[00:04]これが電車(でんしゃ)です。", source: "Lyrics file")
        let plain = TrackLyrics(contents: "an ordinary line", source: "Song file")
        let raw = "[00:07]これは電車（でんしゃ）です。"
        let companion = CachedMusicCompanion(cover: nil, lyrics: raw, source: .embedded)
        let offline = try XCTUnwrap(TrackLyrics(companion: companion))
        let first = UUID(), next = UUID(), cached = UUID()
        do {
            let model = Model()
            let preference = try settings(model)
            let readings = TrackReadings(preference: preference) { _ in Self.train }
            readings.update(itemID: first, lyrics: a)
            XCTAssertFalse(preference.enabled)
            XCTAssertEqual(readings.phase, .idle)
            XCTAssertTrue(model.requests.isEmpty)
            XCTAssertTrue(preference.enableIfInstalled())
            XCTAssertTrue(preference.enableIfInstalled()) // same switch on a second surface
            try await wait { readings.phase == .shown }
            XCTAssertEqual(readings.suggestions(itemID: first, lyrics: a)[0]?.first?.reading, "デンシャ")
            readings.update(itemID: next, lyrics: b)
            XCTAssertNil(readings.visibleSelection)
            XCTAssertTrue(readings.suggestions(itemID: first, lyrics: a).isEmpty)
            XCTAssertTrue(readings.suggestions(itemID: next, lyrics: b).isEmpty)
            try await wait { readings.phase == .shown }
            XCTAssertEqual(readings.suggestions(itemID: next, lyrics: b)[0]?.first?.reading, "でんしゃ")
            readings.update(itemID: UUID(), lyrics: plain)
            XCTAssertTrue(preference.enabled)
            XCTAssertNil(readings.selection)
            XCTAssertEqual(readings.phase, .idle)
            XCTAssertTrue(readings.suggestions(itemID: next, lyrics: b).isEmpty)
            readings.update(itemID: cached, lyrics: offline)
            try await wait { readings.phase == .shown }
            XCTAssertEqual(readings.suggestions(itemID: cached, lyrics: offline)[0]?.first?.reading, "でんしゃ")
            XCTAssertEqual(offline.lines.first?.time, 7)
            XCTAssertEqual(Data(offline.original.text.utf8), Data(raw.utf8))
            XCTAssertEqual(model.requests, [false, false, false])
            XCTAssertEqual(model.releases, 3)
            readings.reset()
            XCTAssertTrue(preference.enabled)
        }
        let persisted = try XCTUnwrap(UserDefaults(suiteName: suite)?.persistentDomain(forName: suite))
        XCTAssertEqual(persisted.count, 1)
        XCTAssertEqual(persisted.values.first as? Bool, true)
        let reopened = Model()
        let preference = try settings(reopened)
        let readings = TrackReadings(preference: preference) { _ in Self.train }
        XCTAssertTrue(preference.enabled)
        XCTAssertTrue(readings.suggestions(itemID: cached, lyrics: offline).isEmpty)
        readings.update(itemID: first, lyrics: a)
        try await wait { readings.phase == .shown }
        XCTAssertEqual(readings.suggestions(itemID: first, lyrics: a)[0]?.first?.reading, "デンシャ")
        XCTAssertEqual(reopened.requests, [false])
    }

    @MainActor func testSwitchOffImmediatelyRestoresParenthesesAndRetainsMarkedRuby() async throws {
        let model = Model()
        let preference = try settings(model)
        let readings = TrackReadings(preference: preference) { _ in Self.train }
        let raw = "[00:01]これが電車（デンシャ）です。\n[00:03]これは電車です。\n[00:06]｜車《くるま》と駅（ルビ：えき）"
        let lyrics = TrackLyrics(contents: raw, source: "Song file")
        let item = UUID()
        readings.update(itemID: item, lyrics: lyrics)
        let id = try XCTUnwrap(readings.selection)
        XCTAssertTrue(preference.enableIfInstalled())
        try await wait { readings.phase == .shown }
        let rows = readings.suggestions(itemID: item, lyrics: lyrics)
        XCTAssertEqual(rows[0]?.first?.reading, "デンシャ")
        XCTAssertEqual(rows[1]?.first?.reading, "でんしゃ")
        XCTAssertEqual(readings.visibleSelection, id)
        preference.turnOff()
        XCTAssertNil(readings.visibleSelection)
        let hidden = readings.suggestions(itemID: item, lyrics: lyrics)
        XCTAssertTrue(hidden.isEmpty)
        let displayed = lyrics.lines.map { LyricWordText($0.text, showsReadings: true, suggestions: hidden[$0.id] ?? []) }
        XCTAssertEqual(displayed[0].spoken, "これが電車（デンシャ）です。")
        XCTAssertEqual(displayed[1].spoken, "これは電車です。")
        XCTAssertEqual(displayed[2].ruby.map(\.reading), ["くるま", "えき"])
        XCTAssertEqual(Data(lyrics.original.text.utf8), Data(raw.utf8))
        XCTAssertEqual(lyrics.lines.compactMap(\.time), [1, 3, 6])
        readings.update(itemID: item, lyrics: lyrics)
        XCTAssertEqual(readings.phase, .idle)
        XCTAssertFalse(try settings(Model()).enabled)
        XCTAssertTrue(preference.enableIfInstalled())
        try await wait { readings.phase == .shown }
        XCTAssertEqual(readings.suggestions(itemID: item, lyrics: lyrics), rows)
        XCTAssertTrue(readings.suggestions(itemID: UUID(), lyrics: lyrics).isEmpty)
        let otherTime = TrackLyrics(contents: raw.replacingOccurrences(of: "00:01", with: "00:02"), source: "Song file")
        XCTAssertTrue(readings.suggestions(itemID: item, lyrics: otherTime).isEmpty)
        let otherBytes = TrackLyrics(contents: raw.replacingOccurrences(of: "が", with: "か\u{3099}"), source: "Song file")
        XCTAssertEqual(lyrics.original.text, otherBytes.original.text) // Canonically equal, unsafe offsets.
        XCTAssertTrue(readings.suggestions(itemID: item, lyrics: otherBytes).isEmpty)
        readings.update(itemID: item, lyrics: otherBytes)
        XCTAssertNil(readings.visibleSelection)
        XCTAssertNotEqual(id, readings.selection)
        readings.reset()
        XCTAssertNil(readings.selection)
        XCTAssertEqual(model.requests, [false, false])
        XCTAssertEqual(model.releases, 2)
    }

    @MainActor func testTrackSwitchDropsWaiterAndNeverPublishesPreviousRowsOnEmptyResult() async throws {
        let model = Model()
        defer { model.resume() }
        let preference = try settings(model)
        let readings = TrackReadings(preference: preference) { _ in Self.train }
        let a = TrackLyrics(contents: "これは電車です。", source: "Song file")
        let empty = TrackLyrics(contents: "これは駅（えき）です。", source: "Song file")
        let item = UUID()
        model.holdsNextRequest = true
        XCTAssertTrue(preference.enableIfInstalled())
        readings.update(itemID: UUID(), lyrics: a)
        try await wait { model.pending != nil }
        readings.update(itemID: item, lyrics: empty)
        XCTAssertEqual(model.cancellations, 0)
        model.resume()
        try await wait { readings.phase == .empty }
        XCTAssertTrue(readings.suggestions(itemID: item, lyrics: empty).isEmpty)
        XCTAssertTrue(preference.enabled)
        XCTAssertEqual(model.requests, [false, false])
        XCTAssertEqual(model.uses, 1)
        XCTAssertEqual(model.releases, 1)
        readings.update(itemID: UUID(), lyrics: a)
        try await wait { readings.phase == .shown }
        readings.update(itemID: item, lyrics: nil) // authorization withdrawn
        XCTAssertNil(readings.visibleSelection)
        XCTAssertTrue(preference.enabled)
    }

    @MainActor func testLateNativeCallbackCannotUndoSwitchOff() async throws {
        let model = Model()
        let preference = try settings(model)
        let trace = Trace()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let readings = TrackReadings(preference: preference) { _ in
            { control in
                trace.inputs.withLock { $0.append(Data(control.utf8)) }
                _ = gate.wait(timeout: .now() + 5)
                return Self.train(control)
            }
        }
        let lyrics = TrackLyrics(contents: "これは電車（でんしゃ）です。", source: "Song file")
        let item = UUID()
        XCTAssertTrue(preference.enableIfInstalled())
        readings.update(itemID: item, lyrics: lyrics)
        try await wait { !trace.inputs.withLock { $0.isEmpty } }
        XCTAssertEqual(readings.phase, .suggesting)
        preference.turnOff()
        XCTAssertEqual(readings.phase, .idle)
        gate.signal()
        try await wait { model.releases == 1 }
        XCTAssertTrue(readings.suggestions(itemID: item, lyrics: lyrics).isEmpty)
        readings.update(itemID: UUID(), lyrics: lyrics)
        XCTAssertEqual(readings.phase, .idle)
        XCTAssertEqual(model.requests, [false])
        XCTAssertEqual(model.cancellations, 0)
    }

    @MainActor func testConsentCancellationFailureAndLateInstallationAllLeaveSwitchOff() async throws {
        let model = Model()
        defer { model.resume() }
        model.installed = false
        let preference = try settings(model)
        let readings = TrackReadings(preference: preference) { _ in Self.train }
        let lyrics = TrackLyrics(contents: "これは電車です。", source: "Song file")
        readings.update(itemID: UUID(), lyrics: lyrics)
        XCTAssertFalse(preference.enableIfInstalled()) // Dismiss the sheet without confirming.
        XCTAssertFalse(preference.enabled)
        XCTAssertFalse(preference.enabling)
        XCTAssertTrue(model.requests.isEmpty)
        model.failure = .offline
        preference.confirmDownload(.turnOn)
        try await wait { !preference.enabling }
        XCTAssertEqual(preference.setupIssue, .offline)
        XCTAssertFalse(preference.enabled)
        readings.update(itemID: UUID(), lyrics: lyrics)
        XCTAssertEqual(model.requests, [true])
        model.failure = nil
        model.holdsNextRequest = true
        preference.confirmDownload(.turnOn)
        try await wait { model.pending != nil }
        preference.turnOff()
        XCTAssertFalse(preference.enabling)
        XCTAssertEqual(model.cancellations, 1)
        model.resume()
        try await wait { model.completions == 2 }
        XCTAssertTrue(model.installed)
        XCTAssertFalse(preference.enabled)
        XCTAssertFalse(try settings(Model()).enabled)
        XCTAssertEqual(readings.phase, .idle)
        XCTAssertEqual(model.requests, [true, true])
        XCTAssertEqual(model.uses, 0)
    }

    @MainActor func testMissingReaderOnReopenNeverRequestsAnAutomaticDownload() async throws {
        let original = try settings(Model())
        XCTAssertTrue(original.enableIfInstalled())
        let model = Model()
        model.installed = false
        let preference = try settings(model)
        let readings = TrackReadings(preference: preference) { _ in Self.train }
        let lyrics = TrackLyrics(contents: "これは電車です。", source: "Song file")
        XCTAssertTrue(preference.enabled)
        readings.update(itemID: UUID(), lyrics: lyrics)
        try await wait { !preference.enabled }
        XCTAssertNil(preference.setupIssue)
        XCTAssertNil(preference.pendingDownload)
        XCTAssertEqual(readings.phase, .idle)
        readings.update(itemID: UUID(), lyrics: lyrics)
        XCTAssertEqual(model.requests, [false])
        XCTAssertEqual(model.uses, 0)
        XCTAssertFalse(try settings(Model()).enabled)
    }

    @MainActor func testInstallOnlyAfterFailedOptInDoesNotEnableSuggestions() async throws {
        let model = Model()
        model.installed = false
        model.failure = .download
        let preference = try settings(model)
        let readings = TrackReadings(preference: preference) { _ in Self.train }
        preference.confirmDownload(.turnOn)
        try await wait { preference.setupIssue == .download }
        model.failure = nil
        preference.confirmDownload(.modelOnly)
        try await wait { preference.pendingDownload == nil }
        XCTAssertTrue(model.installed)
        XCTAssertFalse(preference.enabled)
        XCTAssertNil(preference.setupIssue)
        let lyrics = TrackLyrics(contents: "これは電車です。", source: "Song file")
        readings.update(itemID: UUID(), lyrics: lyrics)
        XCTAssertEqual(readings.phase, .idle)
        XCTAssertEqual(model.requests, [true, true])
        XCTAssertFalse(try settings(Model()).enabled)
    }

    @MainActor func testConfirmedSetupOutlivesSongAndAppliesOnlyToCurrentLyrics() async throws {
        let model = Model()
        defer { model.resume() }
        model.installed = false
        model.holdsNextRequest = true
        let preference = try settings(model)
        let readings = TrackReadings(preference: preference) { _ in Self.train }
        let first = UUID(), next = UUID()
        let lyrics = TrackLyrics(contents: "これは電車（でんしゃ）です。", source: "Song file")
        readings.update(itemID: first, lyrics: lyrics)
        XCTAssertFalse(preference.enableIfInstalled())
        preference.confirmDownload(.turnOn)
        try await wait { model.pending != nil }
        XCTAssertFalse(preference.enabled)
        readings.reset()
        readings.update(itemID: next, lyrics: lyrics)
        XCTAssertEqual(model.cancellations, 0)
        XCTAssertEqual(model.requests, [true])
        model.resume()
        try await wait { readings.phase == .shown }
        XCTAssertTrue(preference.enabled)
        XCTAssertTrue(readings.suggestions(itemID: first, lyrics: lyrics).isEmpty)
        XCTAssertEqual(readings.suggestions(itemID: next, lyrics: lyrics)[0]?.first?.reading, "でんしゃ")
        XCTAssertEqual(model.requests, [true, false])
        XCTAssertEqual(model.uses, 1)
        XCTAssertEqual(model.releases, 1)
        model.installed = false
        model.readerUnavailable.send()
        XCTAssertFalse(preference.enabled)
        XCTAssertEqual(readings.phase, .idle)
        XCTAssertTrue(readings.suggestions(itemID: next, lyrics: lyrics).isEmpty)
        XCTAssertFalse(try settings(Model()).enabled)
    }

    @MainActor func testNativeFailureIsNotAnEmptySuccessAndReleasesTheModel() async throws {
        let model = Model()
        let preference = try settings(model)
        let readings = TrackReadings(preference: preference) { _ in
            { _ in throw JapaneseContextReader.Failure.invalidData }
        }
        let item = UUID()
        let lyrics = TrackLyrics(contents: "これは電車です。", source: "Song file")
        readings.update(itemID: item, lyrics: lyrics)
        XCTAssertTrue(preference.enableIfInstalled())
        try await wait { readings.phase == .failed(nil) }
        XCTAssertTrue(preference.enabled)
        XCTAssertTrue(readings.suggestions(itemID: item, lyrics: lyrics).isEmpty)
        XCTAssertEqual(model.releases, 1)
    }
}
