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
