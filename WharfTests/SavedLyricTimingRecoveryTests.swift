import AVFoundation
import Combine
import CryptoKit
import Foundation
import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct SavedLyricTimingRecoveryTests {
    private typealias Store = SyncedLyricsStore

    @Test func absentSaveAndChangedOriginalAreNotReadFailures() async throws {
        try await withFixture(online: false) { fixture in
            var states = fixture.states.makeAsyncIterator()
            fixture.start()
            #expect(await states.next() == .unavailable)
            #expect(fixture.lyrics.syncIssue == nil)

            let (saved, _) = try await fixture.save()
            fixture.start()
            #expect(await states.next() == .loaded(TrackLyrics(saved: saved)))
            let changed = TrackLyrics(contents: "[00:03]Changed", source: "Lyrics file")
            try Data(changed.original.text.utf8).write(to: fixture.sidecar)
            fixture.start()
            #expect(await states.next() == .loaded(changed))
            #expect(fixture.lyrics.syncIssue == nil)
            #expect(try await fixture.store.load(fixture.recording) == saved)
        }
    }

    @Test func unreadableSaveKeepsOriginalVisibleAndRetriesOnlyTheSave() async throws {
        try await withFixture { fixture in
            let (saved, url) = try await fixture.save()
            let intact = try Data(contentsOf: url)
            let broken = Data(intact.dropLast())
            try broken.write(to: url)
            try Data(fixture.track.original.text.utf8).write(to: fixture.sidecar)
            var states = fixture.states.makeAsyncIterator()
            fixture.start()
            #expect(await states.next() == .loaded(fixture.track))
            #expect(fixture.lyrics.syncIssue == .read)
            #expect(!fixture.lyrics.canSync)
            fixture.lyrics.removeSavedLyrics()
            #expect(try Data(contentsOf: url) == broken)

            try intact.write(to: url)
            fixture.lyrics.retry()
            #expect(fixture.lyrics.state == .loaded(fixture.track))
            #expect(await states.next() == .loaded(TrackLyrics(saved: saved)))
            #expect(fixture.lyrics.syncIssue == nil)
            #expect(try Data(contentsOf: url) == intact)
        }
    }

    @Test func unreadableWithoutOriginalFailsInsteadOfSearchingEvenWhenOptedIn() async throws {
        try await withFixture { fixture in
            let (_, url) = try await fixture.save()
            let broken = Data([1, 2, 3])
            try broken.write(to: url)
            var states = fixture.states.makeAsyncIterator()
            fixture.start()
            #expect(await states.next() == .failed)
            #expect(fixture.lyrics.syncIssue == .read)
            fixture.lyrics.retry()
            #expect(await states.next() == .failed)
            #expect(try Data(contentsOf: url) == broken)

            // Only a fresh start, not retry, should probe for new sidecars.
            try FileManager.default.removeItem(at: url)
            try Data(fixture.track.original.text.utf8).write(to: fixture.sidecar)
            fixture.lyrics.retry()
            #expect(await states.next() == .unavailable)
            #expect(fixture.lyrics.syncIssue == nil)
            fixture.start()
            #expect(await states.next() == .loaded(fixture.track))
        }
    }

    @Test func unsupportedRecordRemainsIntactAndIsNotAMiss() async throws {
        try await withFixture { fixture in
            let (saved, url) = try await fixture.save()
            let encoded = try JSONEncoder().encode(saved)
            var record = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            record["format"] = saved.format + 1
            let payload = try JSONSerialization.data(withJSONObject: record)
            let bytes = Data(SHA256.hash(data: payload)) + payload
            try bytes.write(to: url)
            var states = fixture.states.makeAsyncIterator()
            fixture.start()
            #expect(await states.next() == .failed)
            #expect(fixture.lyrics.syncIssue == .read)
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    private let revision = Store.Producer(modelVersion: "fixture", algorithmVersion: 2)

    private func cue(_ start: Double, offset: Int = 0, length: Int = 2, delay: Double = 0) -> Store.LineTiming {
        .init(start: start, end: start + 1, words: [
            .init(location: offset, length: length, start: start + delay, end: start + 1)
        ])
    }

    // Repeated words, non-positional sequence IDs and a withheld middle cue.
    private func partial(_ fixture: Fixture, middle: String = "", time: Int? = 4) async throws -> Store.Saved {
        let tag = time.map { "[00:0\($0)]" } ?? ""
        let original = Store.Original(source: .sidecar, text: "[00:01]!Go\n[00:03]Go\n\(tag)\(middle)\n[00:05]Go\n[00:07]Go", lines: [
            .init(sequence: 30, text: "!Go", time: 1), .init(sequence: 12, text: "Go", time: 3),
            .init(sequence: 42, text: middle, time: time.map { Double($0) }),
            .init(sequence: 23, text: "Go", time: 5), .init(sequence: 14, text: "Go", time: 7)
        ])
        let partial = Store.Alignment(duration: 10, lines: [cue(1, offset: 1), nil, nil, nil, cue(7)])
        return try await fixture.store.synchronize(fixture.recording, original: original,
            producer: .init(modelVersion: "fixture", algorithmVersion: 1), currentOriginal: { original }) { partial }
    }

    private var candidate: Store.Alignment {
        .init(duration: 10, lines: [cue(1, offset: 1), cue(3), nil, cue(5), cue(7)])
    }

    @Test func improvementReplacesOnlyAnEnabledV1SaveAndSurvivesClockChanges() async throws {
        try await withFixture(online: false) { f in
            let old = try await partial(f), result = candidate, producer = revision
            let store = f.store, recording = f.recording
            let off = try await store.setUseSyncedTiming(false, for: recording, matching: old.original)
            await #expect(throws: Store.Failure.stale) {
                _ = try await store.improve(recording, expected: off, producer: producer, result: result) { old.original }
            }
            #expect(try await store.setUseSyncedTiming(true, for: recording, matching: old.original) == old)
            let improved = try await store.improve(recording, expected: old, producer: producer, result: result) { old.original }
            let saved = try #require(improved)
            #expect(saved.format == old.format && saved.producer == producer && saved.useSyncedTiming)
            #expect(saved.original == old.original && saved.alignment == result)
            let reopened = Store(applicationSupport: f.root)
            #expect(try await reopened.load(recording) == saved)
            let original = try await reopened.setUseSyncedTiming(false, for: recording, matching: old.original)
            #expect(original.highlight(at: 3) == nil && original.alignment == result)
            #expect(try await reopened.setUseSyncedTiming(true, for: recording, matching: old.original) == saved)
            await #expect(throws: Store.Failure.stale) {
                _ = try await reopened.improve(recording, expected: saved, producer: producer, result: result) { old.original }
            }
        }
    }

    @Test func improvementNeverSplicesMovesOrCrossesWithheldCues() async throws {
        try await withFixture(online: false) { f in
            for middle in ["", "Go"] {
                let old = try await partial(f, middle: middle)
                let changes: [(Int, Store.LineTiming?)] = [
                    (0, nil), (0, cue(1.01, offset: 1)), (0, cue(1, length: 3)),
                    (0, cue(1, offset: 1, delay: 0.01)), (1, cue(3.01)), (3, cue(4))
                ]
                var proposals = [old.alignment]
                for (slot, value) in changes {
                    var lines = candidate.lines
                    lines[slot] = value
                    proposals.append(.init(duration: 10, lines: lines))
                }
                for result in proposals {
                    let saved = try await f.store.improve(f.recording, expected: old, producer: revision, result: result) { old.original }
                    #expect(saved == nil)
                }
                #expect(try await f.store.load(f.recording) == old)
            }
        }
    }

    @Test func improvementRejectsUntimedDuplicateAndNonLyricSlotsEvenAlongsideNewMatches() async throws {
        try await withFixture(online: false) { f in
            let rows: [(String, Int?)] = [("Go", nil), ("Go", 3), ("♪", 4), ("[Chorus]", 4), ("Verse 2", 4), ("Lyrics by A", 4)]
            for (text, time) in rows {
                let old = try await partial(f, middle: text, time: time)
                var lines = candidate.lines
                lines[2] = cue(4, length: text.utf16.count)
                let saved = try await f.store.improve(f.recording, expected: old, producer: revision,
                    result: .init(duration: 10, lines: lines)) { old.original }
                #expect(saved == nil)
                #expect(try await f.store.load(f.recording) == old)
            }
        }
    }

    @Test func tiedCuesStayPartialButOnlyIndependentRowsCanBeRepaired() async throws {
        try await withFixture(online: false) { f in
            let old = try await partial(f, middle: "Go", time: 3)
            #expect(old.repairableSlots() == [3])
            #expect(old.repairableSlots(restoredCues: [5]).isEmpty)
            #expect(old.partialTiming == .lineStarts)
            var lines = old.alignment.lines
            lines[3] = cue(5)
            let independent = Store.Alignment(duration: 10, lines: lines)
            // A proposal that only changes the first of the two tied rows is
            // unsafe even alongside an otherwise valid new line.
            lines[1] = cue(3)
            let conflict = try await f.store.improve(f.recording, expected: old, producer: revision,
                result: .init(duration: 10, lines: lines)) { old.original }
            #expect(conflict == nil)
            let result = try await f.store.improve(f.recording, expected: old, producer: revision,
                result: independent) { old.original }
            let repaired = try #require(result)
            #expect(repaired.alignment == independent && repaired.original == old.original)
            #expect(repaired.partialTiming == .lineStarts && repaired.repairableSlots().isEmpty)
            // Isolate eligibility from the algorithm-version and model gates.
            let tiedOnly = try await f.store.synchronize(f.recording, original: old.original,
                producer: old.producer, currentOriginal: { old.original }) { independent }
            #expect(tiedOnly.partialTiming == .lineStarts && tiedOnly.repairableSlots().isEmpty)
            #expect(tiedOnly.alignment.lines[1] == nil && tiedOnly.alignment.lines[2] == nil)
            #expect(try await f.store.load(f.recording) == tiedOnly)
        }
    }

    @Test func failedCancelledAndStaleImprovementsLeaveV1BytesIntact() async throws {
        try await withFixture(online: false) { f in
            let old = try await partial(f), result = candidate, producer = revision
            let store = f.store, recording = f.recording
            let files = try FileManager.default.contentsOfDirectory(at: f.root.appending(path: "WharfSyncedLyrics"),
                                                                    includingPropertiesForKeys: nil)
            let file = try #require(files.first), bytes = try Data(contentsOf: file)
            let full = Store(applicationSupport: f.root, byteLimit: bytes.count)
            await #expect(throws: Store.Failure.capacity) {
                _ = try await full.improve(recording, expected: old, producer: producer, result: result) { old.original }
            }
            await #expect(throws: Store.Failure.invalidAlignment) {
                _ = try await store.improve(recording, expected: old, producer: producer,
                    result: .init(duration: 11, lines: result.lines)) { old.original }
            }
            await #expect(throws: Store.Failure.stale) {
                _ = try await store.improve(recording, expected: old, producer: .init(modelVersion: "other", algorithmVersion: 2),
                                        result: result) { old.original }
            }
            let changed = Store.Version.complete(size: 9, sha256: Data(repeating: 4, count: 32))
            for (id, version) in [("other", recording.version), (recording.id, changed)] {
                let other = Store.Recording(scope: recording.scope, id: id, version: version, currentVersion: { version })
                await #expect(throws: Store.Failure.stale) {
                    _ = try await store.improve(other, expected: old, producer: producer, result: result) { old.original }
                }
            }
            await #expect(throws: Store.Failure.stale) {
                _ = try await store.improve(recording, expected: old, producer: producer, result: result) {
                    .init(source: .sidecar, text: old.original.text + " ", lines: old.original.lines)
                }
            }
            let cancelled = Task {
                _ = try await store.improve(recording, expected: old, producer: producer, result: result) {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return old.original
                }
            }
            await #expect(throws: CancellationError.self) { try await cancelled.value }
            #expect(try Data(contentsOf: file) == bytes)
            #expect(try await store.load(recording) == old)
        }
    }

    @Test func improvementRechecksTheFullSaveAfterSuspendingAndNeverUndoesRemoval() async throws {
        try await withFixture(online: false) { f in
            let old = try await partial(f), result = candidate, producer = revision
            let store = f.store, recording = f.recording
            // A second handle changes the same version without touching the first actor's ticket.
            let other = Store(applicationSupport: f.root)
            await #expect(throws: Store.Failure.stale) {
                _ = try await store.improve(recording, expected: old, producer: producer, result: result) {
                    _ = try? await other.setUseSyncedTiming(false, for: recording, matching: old.original)
                    return old.original
                }
            }
            #expect(try await store.load(recording)?.useSyncedTiming == false)
            try await store.setUseSyncedTiming(true, for: recording, matching: old.original)
            await #expect(throws: Store.Failure.stale) {
                _ = try await store.improve(recording, expected: old, producer: producer, result: result) {
                    try? await store.remove(recording)
                    return old.original
                }
            }
            #expect(try await store.load(recording) == nil)
        }
    }

    @MainActor private struct Fixture {
        let root: URL
        let store: Store
        let recording: Store.Recording
        let lyrics: LyricsCoordinator
        let states: AsyncStream<LyricsLoadState>
        let track = TrackLyrics(contents: "[00:01]Sample", source: "Lyrics file")
        var sidecar: URL { root.appending(path: "Sample.lrc") }

        func start() {
            let audio = root.appending(path: "Sample.mp3")
            lyrics.start(asset: AVURLAsset(url: audio), spec: EngineSpec(kind: "local", root: root.path),
                         name: audio.lastPathComponent, metadata: .init(title: "Sample", artist: "", album: "", duration: 10),
                         sync: .init(recording: recording, audio: audio, duration: 10))
        }

        func save() async throws -> (Store.Saved, URL) {
            let words = track.original
            let saved = try await store.synchronize(recording, original: words,
                producer: .init(modelVersion: "fixture", algorithmVersion: 1), currentOriginal: { words }) {
                .init(duration: 10, lines: [.init(start: 2, end: 3, words: [.init(location: 0, length: 6, start: 2, end: 3)])])
            }
            let files = try FileManager.default.contentsOfDirectory(at: root.appending(path: "WharfSyncedLyrics"),
                                                                    includingPropertiesForKeys: nil)
            return (saved, try #require(files.first))
        }
    }

    private func withFixture(online: Bool = true, _ check: @MainActor (Fixture) async throws -> Void) async throws {
        let key = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: key))
        let root = URL.temporaryDirectory.appending(path: key, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { defaults.removePersistentDomain(forName: key); try? FileManager.default.removeItem(at: root) }
        let preferences = LyricsPreferences(defaults: defaults)
        if online { preferences.confirmEnable(preferences.snapshot) }
        let provider = LRCLIBProvider(startRequest: { _, completion in
            Issue.record("Saved timing recovery must not launch a provider request")
            completion(.failure(URLError(.notConnectedToInternet)))
            return {}
        })
        let store = Store(applicationSupport: root)
        let version = Store.Version.complete(size: 8, sha256: Data(repeating: 3, count: 32))
        let recording = Store.Recording(scope: "fixture", id: "sample", version: version, currentVersion: { version })
        let lyrics = LyricsCoordinator(preferences: preferences, provider: provider, store: store)
        let states = AsyncStream<LyricsLoadState>.makeStream()
        let subscription = lyrics.$state.sink { state in
            if state != .idle && state != .loading { states.continuation.yield(state) }
        }
        defer { subscription.cancel(); lyrics.cancel() }
        try await check(Fixture(root: root, store: store, recording: recording, lyrics: lyrics, states: states.stream))
    }
}
