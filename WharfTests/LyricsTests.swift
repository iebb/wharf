import AVFoundation
import Combine
import Foundation
import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct LyricsTests {
    @Test func repeatedTimestampsOffsetsAndWordTimingStayInSync() {
        let parsed = LRCParser.lines(from: """
        [ar:Artist]
        [offset:-500]
        [00:10.50][00:20.500]<00:10.500>Repeated <00:11.0>line
        [00:02.25]Earlier
        [00:25.00]
        [00:30]Last line
        """)
        #expect(parsed.isSynced)
        #expect(parsed.lines.map(\.time) == [1.75, 10, 20, 24.5, 29.5])
        #expect(parsed.lines.map(\.text) == ["Earlier", "Repeated line", "Repeated line", "", "Last line"])
        #expect(Set(parsed.lines.map(\.id)).count == parsed.lines.count)
    }

    @Test func activeLinesFollowThePlayheadForwardAndBackward() {
        let timed = TrackLyrics(contents: """
        [00:02.25]First
        [00:03.00]Second
        [00:03.00]Translation
        [00:04.00]
        [00:05.00]Final
        """, source: "Fixture")
        #expect(timed.activeLine(at: 2.249) == nil)
        #expect(timed.activeLine(at: 2.25)?.text == "First")
        #expect(timed.activeLine(at: 3)?.text == "Translation")
        #expect(timed.activeLine(at: 4.1)?.text == "")
        #expect(timed.activeLine(at: 5.8)?.text == "Final")
        #expect(timed.activeLine(at: 2.8)?.text == "First")
        #expect(timed.activeLine(at: .nan) == nil)
        #expect(TrackLyrics(contents: "Untimed", source: "Fixture").activeLine(at: 30) == nil)
    }

    @Test func plainLyricsNeverAcquireInventedTiming() {
        let parsed = LRCParser.lines(from: "[ti:Title]\r\nFirst line\r\n\r\nSecond line")
        #expect(!parsed.isSynced)
        #expect(parsed.lines.map(\.text) == ["First line", "Second line"])
        #expect(parsed.lines.allSatisfy { $0.time == nil })
        #expect(LRCParser.lines(from: "[ar:Artist]\n[offset:120]").lines.isEmpty)
    }

    @Test func BOMAndEmptyTimedFiles() {
        let parsed = LRCParser.lines(from: "\u{FEFF}[00:02]First line")
        #expect(parsed.isSynced)
        #expect(parsed.lines.first?.time == 2)
        #expect(parsed.lines.first?.text == "First line")
        #expect(LRCParser.lines(from: "[00:01]\n[00:20]").lines.isEmpty)
    }

    @Test func hourTimestampsAndNegativeOffsetClampAtZero() {
        let parsed = LRCParser.lines(from: "[offset:-1500]\n[00:01]Start\n[01:02:03.125]Long recording")
        #expect(parsed.lines.map(\.time) == [0, 3721.625])
    }

    @Test func metadataRequestHasOnlyFourAllowedValues() throws {
        let metadata = LyricsMetadata(title: "Song & artist_name=private", artist: "Artist / Guest", album: "Album + bonus", duration: 233.4)
        let request = try LRCLIBProvider.request(metadata: metadata, serverURL: URL(string: "https://lyrics.example/api/?ignored=secret#fragment")!)
        let url = try #require(request.url)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let values = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(url.path == "/api/get")
        #expect(values == ["track_name": metadata.title, "artist_name": metadata.artist, "album_name": metadata.album, "duration": "233"])
        #expect(components.user == nil && components.password == nil && components.fragment == nil)
        #expect(request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
    }

    @Test func searchFallbackCannotAddFilenameOrAccountFields() throws {
        let metadata = LyricsMetadata(title: "Song", artist: "Artist", album: "Album", duration: 200)
        let request = try LRCLIBProvider.request(metadata: metadata, serverURL: LyricsServerConfiguration.defaultURL, search: true)
        let url = try #require(request.url)
        let fields = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(url.path == "/api/search")
        #expect(Set(fields.map(\.name)) == Set(["track_name", "artist_name"]))
    }

    @Test func credentialsAndNonHTTPSLyricsServersAreRejected() throws {
        #expect(LyricsServerConfiguration.normalizedURL(from: "http://lyrics.example") == nil)
        #expect(LyricsServerConfiguration.normalizedURL(from: "https://account:password@lyrics.example") == nil)
        #expect(LyricsServerConfiguration.normalizedURL(from: "lyrics.example/api/")?.absoluteString == "https://lyrics.example/api")
        #expect(throws: (any Error).self) {
            try LRCLIBProvider.request(metadata: LyricsMetadata(title: "Song", artist: "", album: "", duration: 1), serverURL: URL(string: "https://account:password@lyrics.example")!)
        }
    }

    @Test func missingTitleNeverFallsBackToAPathOrURL() {
        for title in ["", "  ", "/Music/private/song.mp3", "sftp://user:password@host/song.mp3", "C:\\Music\\song.mp3"] {
            #expect(throws: (any Error).self) {
                try LRCLIBProvider.request(metadata: LyricsMetadata(title: title, artist: "Artist", album: "Album", duration: 200), serverURL: LyricsServerConfiguration.defaultURL)
            }
        }
    }

    @Test func metadataURLsAreNotForwardedInOtherTags() throws {
        let metadata = LyricsMetadata(title: "Song", artist: "https://user:password@host/private", album: "/Private/Account", duration: .infinity)
        let request = try LRCLIBProvider.request(metadata: metadata, serverURL: LyricsServerConfiguration.defaultURL)
        let url = try #require(request.url)
        let fields = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(!fields.contains { $0.name == "duration" })
        #expect(fields.first { $0.name == "artist_name" }?.value == "")
        #expect(fields.first { $0.name == "album_name" }?.value == "")
    }

    @Test @MainActor func freshAndLegacyInstallsRequireConfirmation() async throws {
        try await withDefaults { defaults in
            let stub = StubTransport()
            let provider = stub.provider
            let legacy = ["lyrics.lookUpOnline", "lyrics.lookupOnline"]
            for keys in [[], [legacy[0]], [legacy[1]], legacy] {
                for key in legacy { defaults.removeObject(forKey: key) }
                for key in keys { defaults.set(true, forKey: key) }
                let preferences = LyricsPreferences(defaults: defaults)
                #expect(!preferences.lookUpOnline)
                let presented = preferences.snapshot
                // Presenting then cancelling/dismissing is not consent.
                await #expect(throws: CancellationError.self) {
                    try await provider.lyrics(for: Self.metadata, preferences: preferences, snapshot: presented)
                }
                #expect(stub.requests.isEmpty)
                #expect(!LyricsPreferences(defaults: defaults).lookUpOnline)
            }
        }
    }

    @Test @MainActor func confirmedConsentSurvivesRelaunchButDisableDoesNotRestoreLegacyOn() async throws {
        try await withDefaults { defaults in
            defaults.set(true, forKey: "lyrics.lookupOnline")
            let preferences = LyricsPreferences(defaults: defaults)
            let presented = preferences.snapshot
            preferences.confirmEnable(presented)
            #expect(preferences.lookUpOnline)
            #expect(LyricsPreferences(defaults: defaults).lookUpOnline)
            preferences.disable()
            #expect(!preferences.lookUpOnline)
            #expect(!LyricsPreferences(defaults: defaults).lookUpOnline)
            preferences.confirmEnable(presented)
            #expect(!preferences.lookUpOnline) // Requires a new affirmative action.
        }
    }

    @Test @MainActor func changedServerPreservesFeatureChoiceButNotAnOldConfirmation() async throws {
        try await withDefaults { defaults in
            let preferences = LyricsPreferences(defaults: defaults)
            let presented = preferences.snapshot
            preferences.setServer(URL(string: "https://LRCLIB.net:443/api/")!)
            #expect(preferences.snapshot == presented) // Same effective API endpoint.
            preferences.setServer(URL(string: "https://CUSTOM.invalid:8443/v1/")!)
            #expect(!preferences.lookUpOnline)
            #expect(LyricsServerConfiguration.displayHost(at: preferences.serverURL) == "custom.invalid:8443")
            preferences.confirmEnable(presented)
            #expect(!preferences.lookUpOnline)
            let custom = preferences.snapshot
            preferences.setServer(URL(string: "https://custom.invalid:8443/v1")!)
            #expect(preferences.snapshot == custom)
            preferences.confirmEnable(custom)
            #expect(preferences.lookUpOnline)
            let authorized = preferences.snapshot
            preferences.setServer(URL(string: "https://custom.invalid:9443/v1")!)
            #expect(preferences.lookUpOnline)
            #expect(!preferences.allowsLookup(authorized))
            let relaunched = LyricsPreferences(defaults: defaults)
            #expect(relaunched.lookUpOnline)
            #expect(relaunched.serverURL == preferences.serverURL)
        }
    }

    @Test @MainActor func serverChangeCancelsOldRequestButNewDestinationNeedsNoReconfirmation() async throws {
        try await withDefaults { defaults in
            let preferences = LyricsPreferences(defaults: defaults)
            preferences.setServer(URL(string: "https://old-endpoint.invalid:8443/custom")!)
            preferences.confirmEnable(preferences.snapshot)
            let old = preferences.snapshot
            let stub = StubTransport()
            let provider = stub.provider
            var launches = stub.launches.stream.makeAsyncIterator()
            let stale = Task { try await provider.lyrics(for: Self.metadata, preferences: preferences, snapshot: old) }
            let first = try #require(await launches.next())
            #expect(first.url?.host == "old-endpoint.invalid")
            preferences.setServer(URL(string: "https://new-endpoint.invalid:9443/custom")!)
            #expect(preferences.lookUpOnline)
            #expect(stub.cancelled == [0])
            stub.respond(0, Self.success)
            await #expect(throws: CancellationError.self) { try await stale.value }
            let current = preferences.snapshot
            let fresh = Task { try await provider.lyrics(for: Self.metadata, preferences: preferences, snapshot: current) }
            let second = try #require(await launches.next())
            #expect(second.url?.host == "new-endpoint.invalid")
            #expect(second.url?.port == 9443)
            #expect(second.url?.path == "/custom/api/get")
            stub.respond(1, Self.success)
            #expect(try await fresh.value == .lyrics(TrackLyrics(contents: "Synthetic line", source: "Lyrics server")))
        }
    }

    @Test @MainActor func disablingInFlightCancelsItAndIgnoresLateResponseEvenAfterReenable() async throws {
        try await withDefaults { defaults in
            let preferences = LyricsPreferences(defaults: defaults)
            preferences.confirmEnable(preferences.snapshot)
            let stub = StubTransport()
            let provider = stub.provider
            var launches = stub.launches.stream.makeAsyncIterator()
            for index in 0..<2 {
                let allowed = preferences.snapshot
                let task = Task { try await provider.lyrics(for: Self.metadata, preferences: preferences, snapshot: allowed) }
                _ = try #require(await launches.next())
                preferences.disable()
                #expect(stub.cancelled == Array(0...index))
                // The stub intentionally delivers a response even after cancellation.
                preferences.confirmEnable(preferences.snapshot)
                stub.respond(index, Self.success)
                await #expect(throws: CancellationError.self) { try await task.value }
                #expect(stub.requests.count == index + 1)
            }
        }
    }

    @Test @MainActor func disablingDuringFallbackDelayBlocksItsRequestAfterReenable() async throws {
        try await withDefaults { defaults in
            let entered = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let preferences = LyricsPreferences(defaults: defaults)
            preferences.confirmEnable(preferences.snapshot)
            let allowed = preferences.snapshot
            let stub = StubTransport()
            let provider = LRCLIBProvider(startRequest: stub.start) {
                entered.continuation.yield(())
                var permit = release.stream.makeAsyncIterator()
                _ = await permit.next()
            }
            var launches = stub.launches.stream.makeAsyncIterator()
            var pause = entered.stream.makeAsyncIterator()
            let task = Task { try await provider.lyrics(for: Self.metadata, preferences: preferences, snapshot: allowed) }
            _ = try #require(await launches.next())
            stub.respond(0, LyricsHTTPResponse(statusCode: 404))
            _ = await pause.next()
            preferences.disable()
            preferences.confirmEnable(preferences.snapshot)
            release.continuation.yield(())
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(stub.requests.compactMap { $0.url?.path } == ["/api/get"])
        }
    }

    @Test @MainActor func authorizedFallbackStaysAtConfiguredOriginAndUsesOnlyTitleAndArtist() async throws {
        try await withDefaults { defaults in
            let preferences = LyricsPreferences(defaults: defaults)
            preferences.setServer(URL(string: "https://fallback.invalid:8433/custom")!)
            preferences.confirmEnable(preferences.snapshot)
            let snapshot = preferences.snapshot
            let stub = StubTransport()
            let provider = stub.provider
            var launches = stub.launches.stream.makeAsyncIterator()
            let task = Task { try await provider.lyrics(for: Self.metadata, preferences: preferences, snapshot: snapshot) }
            _ = try #require(await launches.next())
            stub.respond(0, LyricsHTTPResponse(statusCode: 404))
            let search = try #require(await launches.next())
            let url = try #require(search.url)
            #expect(url.scheme == "https" && url.host == "fallback.invalid" && url.port == 8433)
            #expect(url.path == "/custom/api/search")
            #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) == ["track_name", "artist_name"])
            stub.respond(1, LyricsHTTPResponse(statusCode: 200, data: Data("[]".utf8)))
            #expect(try await task.value == .unavailable)
        }
    }

    @Test(arguments: [302, 429, 503]) @MainActor func nonSuccessDoesNotFallback(status: Int) async throws {
        try await withDefaults { defaults in
            let preferences = LyricsPreferences(defaults: defaults)
            preferences.setServer(URL(string: "https://status-\(status).invalid")!)
            preferences.confirmEnable(preferences.snapshot)
            let snapshot = preferences.snapshot
            let stub = StubTransport()
            let provider = stub.provider
            var launches = stub.launches.stream.makeAsyncIterator()
            let task = Task { try await provider.lyrics(for: Self.metadata, preferences: preferences, snapshot: snapshot) }
            _ = try #require(await launches.next())
            stub.respond(0, LyricsHTTPResponse(statusCode: status, retryAfter: "60"))
            await #expect(throws: URLError(.badServerResponse)) { try await task.value }
            #expect(stub.requests.count == 1)
            if status != 302 {
                await #expect(throws: URLError(.resourceUnavailable)) {
                    try await provider.lyrics(for: Self.metadata, preferences: preferences, snapshot: snapshot)
                }
                #expect(stub.requests.count == 1)
            }
        }
    }

    @Test @MainActor func backoffIsScopedByPortAndAPIPathAndNeverRecordedFromAStaleResponse() async throws {
        try await withDefaults { defaults in
            let preferences = LyricsPreferences(defaults: defaults)
            let original = URL(string: "https://scoped-backoff.invalid:8443/one")!
            preferences.setServer(original)
            preferences.confirmEnable(preferences.snapshot)
            let stub = StubTransport()
            let provider = stub.provider
            var launches = stub.launches.stream.makeAsyncIterator()

            let staleSnapshot = preferences.snapshot
            let stale = Task { try await provider.lyrics(for: Self.metadata, preferences: preferences, snapshot: staleSnapshot) }
            _ = try #require(await launches.next())
            preferences.disable()
            preferences.confirmEnable(preferences.snapshot)
            stub.respond(0, LyricsHTTPResponse(statusCode: 429, retryAfter: "60"))
            await #expect(throws: CancellationError.self) { try await stale.value }

            // The stale 429 must not block a newly authorised request.
            let current = preferences.snapshot
            let limited = Task { try await provider.lyrics(for: Self.metadata, preferences: preferences, snapshot: current) }
            _ = try #require(await launches.next())
            stub.respond(1, LyricsHTTPResponse(statusCode: 429, retryAfter: "60"))
            await #expect(throws: URLError(.badServerResponse)) { try await limited.value }

            for (index, alternate) in [
                URL(string: "https://scoped-backoff.invalid:9443/one")!,
                URL(string: "https://scoped-backoff.invalid:8443/two")!
            ].enumerated() {
                preferences.setServer(alternate)
                let snapshot = preferences.snapshot
                let task = Task { try await provider.lyrics(for: Self.metadata, preferences: preferences, snapshot: snapshot) }
                let request = try #require(await launches.next())
                #expect(request.url?.port == alternate.port)
                #expect(request.url?.path == "\(alternate.path)/api/get")
                stub.respond(index + 2, Self.success)
                _ = try await task.value
            }

            preferences.setServer(original)
            await #expect(throws: URLError(.resourceUnavailable)) {
                try await provider.lyrics(for: Self.metadata, preferences: preferences, snapshot: preferences.snapshot)
            }
            #expect(stub.requests.count == 4)
        }
    }

    @Test @MainActor func sameFolderLyricsWinAndOfflineCannotLaunchOnlineLookup() async throws {
        try await withDefaults { defaults in
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let sidecar = directory.appending(path: "Synthetic.lrc")
            try Data("[00:01]Local line".utf8).write(to: sidecar)
            let asset = AVURLAsset(url: directory.appending(path: "Synthetic.mp3"))
            let local = EngineSpec(kind: "local", root: directory.path)
            let preferences = LyricsPreferences(defaults: defaults)
            let stub = StubTransport()
            let coordinator = LyricsCoordinator(preferences: preferences, provider: stub.provider)
            let states = AsyncStream<LyricsLoadState>.makeStream()
            let subscription = coordinator.$state.sink { state in
                if state != .idle && state != .loading { states.continuation.yield(state) }
            }
            defer { subscription.cancel() }
            var results = states.stream.makeAsyncIterator()
            coordinator.start(asset: asset, spec: local, name: "Synthetic.mp3", metadata: Self.metadata)
            #expect(await results.next() == .loaded(TrackLyrics(contents: "[00:01]Local line", source: "Lyrics file")))
            preferences.confirmEnable(preferences.snapshot)
            #expect(await results.next() == .loaded(TrackLyrics(contents: "[00:01]Local line", source: "Lyrics file")))
            #expect(stub.requests.isEmpty)
            preferences.disable()
            #expect(await results.next() == .loaded(TrackLyrics(contents: "[00:01]Local line", source: "Lyrics file")))
            try Data("Invented plain line".utf8).write(to: sidecar)
            coordinator.start(asset: asset, spec: local, name: "Synthetic.mp3", metadata: Self.metadata)
            #expect(await results.next() == .loaded(TrackLyrics(contents: "Invented plain line", source: "Lyrics file")))
            try FileManager.default.removeItem(at: sidecar)
            coordinator.start(asset: asset, spec: local, name: "Synthetic.mp3", metadata: Self.metadata)
            #expect(await results.next() == .unavailable)
            #expect(stub.requests.isEmpty)
            preferences.confirmEnable(preferences.snapshot)
            coordinator.start(asset: asset, spec: local, name: "Synthetic.mp3", metadata: Self.metadata, offline: true)
            #expect(await results.next() == .unavailable)
            #expect(stub.requests.isEmpty)
        }
    }

    private static let metadata = LyricsMetadata(title: "Synthetic Song", artist: "Synth Artist", album: "Test Album", duration: 42)
    private static let success = LyricsHTTPResponse(statusCode: 200, data: Data("""
        {"trackName":"Synthetic Song","artistName":"Synth Artist","duration":42,"instrumental":false,"plainLyrics":"Synthetic line"}
        """.utf8))

    @MainActor
    private func withDefaults(_ test: @MainActor (UserDefaults) async throws -> Void) async throws {
        let name = "lyrics-opt-in-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await test(defaults)
    }

    @MainActor
    private final class StubTransport {
        let launches = AsyncStream<URLRequest>.makeStream()
        private(set) var requests: [URLRequest] = []
        private(set) var cancelled: [Int] = []
        private var completions: [Int: @Sendable (Result<LyricsHTTPResponse, any Error>) -> Void] = [:]

        var provider: LRCLIBProvider { LRCLIBProvider(startRequest: start, waitBeforeFallback: {}) }

        func start(_ request: URLRequest, completion: @escaping @Sendable (Result<LyricsHTTPResponse, any Error>) -> Void) -> @MainActor () -> Void {
            let index = requests.count
            requests.append(request)
            completions[index] = completion
            launches.continuation.yield(request)
            return { self.cancelled.append(index) }
        }

        func respond(_ index: Int, _ response: LyricsHTTPResponse) {
            completions.removeValue(forKey: index)?(.success(response))
        }
    }

}
