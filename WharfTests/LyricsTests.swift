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

    @Test func enhancedRangesKeepAuthoredSeparatorsAndRubyBases() throws {
        let raw = "[00:01]  <00:01>🦊 <00:01.25>e\u{301}  <00:01.5>e\u{301}　<00:01.75>red 「<00:02>｜山《やま》」<00:02.25>  "
        let track = TrackLyrics(contents: raw, source: "Lyrics file")
        #expect(track.original.text.utf8.elementsEqual(raw.utf8))
        #expect(track.lines == LRCParser.lines(from: raw).lines)
        #expect(track.lines.first?.text == "🦊 e\u{301}  e\u{301}　red 「｜山《やま》」")
        let timing = try #require(track.timing(at: 0))
        #expect(timing.words.map(\.location) == [0, 3, 7, 10, 16])
        #expect(timing.words.map(\.length) == [2, 2, 2, 3, 1])
        #expect(timing.words.map(\.start) == [1, 1.25, 1.5, 1.75, 2])
        #expect(timing.end == 2.25)
        let joined = TrackLyrics(contents: "[00:01]red<00:02>box <00:03>待つ　<00:04>can't<00:05>", source: "Fixture")
        #expect(joined.lines.first?.text == "redbox 待つ　can't")
        #expect(joined.timing(at: 0)?.words.map(\.location) == [0, 3, 7, 10])
        #expect(joined.timing(at: 0)?.words.map(\.length) == [3, 3, 2, 5])
    }

    @Test func enhancedGapsAndEndAreHalfOpenAfterOffsetAndSeeking() throws {
        let track = TrackLyrics(contents: """
        [offset:+250]
        [00:01]<00:01.25>red<00:01.5> <00:02>red<00:02.5>
        [00:04]blue
        """, source: "Fixture")
        let timing = try #require(track.timing(at: 0))
        #expect(track.hasWordTiming && timing.start == 1.25 && timing.end == 2.75)
        #expect(timing.words == [
            .init(location: 0, length: 3, start: 1.5, end: 1.75),
            .init(location: 4, length: 3, start: 2.25, end: 2.75)
        ])
        #expect(track.activeLine(at: 1.249) == nil)
        #expect(track.activeLine(at: 1.25)?.id == 0)
        #expect(track.activeLine(at: 2.75) == nil)
        #expect(track.activeLine(at: 4.25)?.id == 1)
        #expect(track.activeLine(at: 1.75)?.id == 0)
        #expect(track.timing(at: -1) == nil && track.timing(at: 1) == nil && track.timing(at: 2) == nil)
    }

    @Test func enhancedRepeatsRebaseBeforeClampingAndUseEachNextBoundary() throws {
        let track = TrackLyrics(contents: """
        [offset:-1500]
        [00:01][00:06]<00:01>ab <00:01.75>ab
        [00:08]
        [00:03]Q
        """, source: "Fixture")
        let first = try #require(track.timing(at: 0))
        let repeatCue = try #require(track.timing(at: 2))
        #expect(first.words.map(\.start) == [0, 0.25])
        #expect(first.words.map(\.end) == [0.25, 1.5])
        #expect(repeatCue.words.map(\.start) == [4.5, 5.25])
        #expect(repeatCue.words.map(\.end) == [5.25, 6.5])
        #expect(track.activeLine(at: 6.5)?.text == "")
        let tie = TrackLyrics(contents: "[00:01]<00:01>A<00:02>\n[00:01]<00:01>B<00:03>", source: "Fixture")
        #expect(tie.timing(at: 0) == nil && tie.timing(at: 1)?.end == 3)
        #expect(tie.activeLine(at: 2.5)?.text == "B")
        let decimal = TrackLyrics(contents: "[00:01.2][00:09.3]<00:01.2>X<00:02.3>\n[00:10.4]", source: "Fixture")
        #expect(decimal.timing(at: 1)?.end == 10.4)
        let shifted = TrackLyrics(contents: "[offset:200]\n[00:01]<00:01>a<00:02.1>", source: "Fixture")
        #expect(shifted.timing(at: 0)?.end == 2.3 && shifted.activeLine(at: 2.3) == nil)
    }

    @Test func unsafeOrUnboundedEnhancedTimingLeavesWholeLinesIntact() {
        for (body, expected) in [
            ("<00:01>x<00:02>y", "xy"), ("<00:01>x<00:99>y<00:03>", "xy"),
            ("<00:02>x<00:01.5>y<00:03>", "xy"), ("<00:00.5>x<00:02>", "x"),
            ("<00:01>x<00:01>y<00:02>", "xy"), ("<00:01>x<00:03>\n[00:02]z", "x"),
            ("<00:01>e<00:02>\u{301}x<00:03>", "e\u{301}x"),
            ("<00:01>｜山《や<00:02>ま》<00:03>", "｜山《やま》"),
            ("<00:01>x<bad><00:03>", "x<bad>"), ("plain", "plain")
        ] {
            let track = TrackLyrics(contents: "[00:01]" + body, source: "Fixture")
            #expect(track.isSynced && !track.hasWordTiming && track.timing(at: 0) == nil)
            #expect(track.activeLine(at: 1.5)?.text == expected)
        }
        let untimed = TrackLyrics(contents: "<00:01>x<00:02>y<00:03>", source: "Fixture")
        #expect(!untimed.isSynced && !untimed.hasWordTiming && untimed.lines.first?.text == "xy")
    }

    @Test func enhancedOriginalReopensWithoutMixingInSavedTiming() throws {
        typealias Store = SyncedLyricsStore
        // Decode a synthetic snapshot in memory. No shelf, file or provider access.
        struct Snapshot: Encodable {
            let format = 1
            let key = "fixture"
            let version = Store.Version.complete(size: 1, sha256: Data(repeating: 0, count: 32))
            let producer = Store.Producer(modelVersion: "fixture", algorithmVersion: 1)
            let original: Store.Original
            let alignment: Store.Alignment
            let useSyncedTiming: Bool
        }
        let raw = "[00:01]<00:01>go<00:02>\r\n[00:04]<00:04>go<00:05>"
        let track = TrackLyrics(contents: raw, source: "Lyrics file")
        let companion = CachedMusicCompanion(cover: nil, lyrics: raw, source: .sidecar)
        #expect(TrackLyrics(companion: companion) == track)
        let saved = Store.LineTiming(start: 2, end: 3, words: [.init(location: 0, length: 2, start: 2.25, end: 3)])
        func reopen(_ original: Store.Original, enabled: Bool) throws -> TrackLyrics {
            let snapshot = Snapshot(original: original, alignment: .init(duration: 8, lines: [saved, nil]),
                                    useSyncedTiming: enabled)
            let data = try JSONEncoder().encode(snapshot)
            return TrackLyrics(saved: try JSONDecoder().decode(Store.Saved.self, from: data))
        }
        let synced = try reopen(track.original, enabled: true)
        #expect(synced.hasWordTiming && synced.timing(at: 0) == saved && synced.timing(at: 1) == nil)
        #expect(synced.activeLine(at: 3) == nil && synced.activeLine(at: 5)?.id == 1)
        #expect(synced.asOriginal == track)
        let restored = try reopen(track.original, enabled: false)
        #expect(restored.timing(at: 0) == track.timing(at: 0) && restored.timing(at: 1) == track.timing(at: 1))
        #expect(restored.activeLine(at: 2) == nil && restored.activeLine(at: 5) == nil)
        let different = Store.Original(source: .sidecar, text: raw.replacingOccurrences(of: "go", with: "Go"), lines: track.lines)
        let stale = try reopen(different, enabled: false)
        #expect(!stale.hasWordTiming && stale.lines == track.lines)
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

@Suite struct MixedLyricsTests {
    @Test @MainActor func mixedReaderKeepsPlainRowsOnceAndOnlyExplicitCuesReachPlayback() throws {
        let raw = ["\u{FEFF}[ar:Fixture]", "[offset:+250]", "  Preface  ",
                   "[00:02][00:08]<00:02>｜風《かぜ》<00:02.5>", "  Middle　row  ", "Middle　row",
                   "   ", "[00:90]invalid", "[00:04", "[lang:ja]", "[by:me]", "<00:02.8>",
                   "  [00:03]<00:03>Blue <00:03.5>box<00:04>", "<00:04>Plain<00:05>",
                   "[00:05]", "At rest", "[00:06]End"].joined(separator: "\r\n")
        let track = TrackLyrics(contents: raw, source: "Lyrics file")
        let reader = track.forReader
        #expect(track.original.text.utf8.elementsEqual(raw.utf8))
        #expect(track.original.lines.map(\.text) == ["｜風《かぜ》", "", "End", "｜風《かぜ》"])
        #expect(reader.original == track.original)
        #expect(reader.lines.map(\.text) == ["Preface", "｜風《かぜ》", "Middle　row", "Middle　row",
                                             "Blue box", "Plain", "", "At rest", "End", "｜風《かぜ》"])
        #expect(Set(reader.lines.map(\.id)).count == reader.lines.count)
        #expect(reader.lines.indices.map { reader.originalIndex(at: $0) } == [nil, 0, nil, nil, nil, nil, 1, nil, 2, 3])
        #expect(reader.originalIndex(at: -1) == nil && reader.originalIndex(at: reader.lines.count) == nil)
        #expect(reader.lines.filter { $0.time != nil } == track.lines)
        #expect(track.lines.map(\.time) == [2.25, 3.25, 5.25, 6.25, 8.25])
        for (index, line) in reader.lines.enumerated() where line.time == nil {
            #expect(reader.timing(at: index) == nil)
        }
        #expect(reader.timing(at: 1)?.words.first?.location == 1)
        #expect(reader.timing(at: 4)?.words.map(\.start) == [3.25, 3.75])
        #expect(reader.timing(at: 9)?.end == 8.75)
        for time in [0.0, 2.75, 3.24, 4.25, 4.99, 8.75, 2.75] {
            #expect(reader.activeLine(at: time) == nil && track.activeLine(at: time) == nil)
        }
        #expect(reader.activeLine(at: 5.25)?.text == "")
        #expect(LyricExcerpt(lyrics: track, elapsed: 3.25)?.current == "Blue box")
        #expect(KaraokeCue(track, at: 2.9, ended: false).next?.text == "Blue box")
        let document = CutVerseDocument(track: track, duration: 10, style: "Auto")
        let rows = try #require(document.payload()?["rows"] as? [[String: Any]])
        #expect(rows.compactMap { $0["text"] as? String } == track.lines.map(\.text))
        #expect(rows.compactMap { $0["t"] as? Double } == [2.25, 3.25, 5.25, 6.25, 8.25])
    }

    @Test func indentationAloneCanSupplyRealCuesWithoutPromotingPlainWords() {
        let raw = "[offset:-500]\n  [00:01][00:04]A\nTranslation\n\t[00:02]\n  [00:03]B"
        let track = TrackLyrics(contents: raw, source: "Song file")
        #expect(track.isSynced && track.lines.map(\.text) == ["A", "", "B", "A"])
        #expect(track.lines.map(\.time) == [0.5, 1.5, 2.5, 3.5])
        #expect(track.forReader.lines.map(\.text) == ["A", "Translation", "", "B", "A"])
        #expect(track.forReader.lines[1].time == nil && track.forReader.timing(at: 1) == nil)
        #expect(track.forReader.activeLine(at: 1.5)?.text == "")
    }

    @Test func mixedReaderPreservesSourceNeighboursAcrossSortingTiesAndRepeatedTags() {
        let raw = "[00:05]Later\nA\n[00:01][00:09]Again\nB\n[00:01]Winner\nC\n[00:03]\nD"
        let reader = TrackLyrics(contents: raw, source: "Song file").forReader
        #expect(reader.lines.map(\.text) == ["Again", "B", "Winner", "C", "", "D", "Later", "A", "Again"])
        #expect(reader.lines.compactMap(\.time) == [1, 1, 3, 5, 9])
        #expect(reader.lines.indices.compactMap { reader.originalIndex(at: $0) } == [0, 1, 2, 3, 4])
        #expect(reader.activeLine(at: 1)?.id == 1)
        #expect(reader.activeLine(at: 3.5)?.text == "")
        #expect(reader.activeLine(at: 9)?.id == 4)
        #expect(reader.activeLine(at: 5)?.id == 3)
    }

    @Test @MainActor func mixedLegacySaveMatchesSidecarAndReopensWithoutItOnEitherClock() async throws {
        typealias Store = SyncedLyricsStore
        let raw = "[offset:-500]\r\n[00:01]<00:01>go<00:01.25>\r\nEcho\r\n  [00:03]Blue box\r\n[00:04]\r\nEcho\r\n[00:05]<00:05>go<00:06>\r\nTail"
        // Hand-built pre-change occurrences, not a snapshot made by the new parser.
        let legacy = Store.Original(source: .sidecar, text: raw, lines: [
            .init(sequence: 0, text: "go", time: 0.5), .init(sequence: 1, text: "", time: 3.5),
            .init(sequence: 2, text: "go", time: 4.5)
        ])
        let first = Store.LineTiming(start: 1, end: 1.75, words: [.init(location: 0, length: 2, start: 1, end: 1.75)])
        let last = Store.LineTiming(start: 6, end: 6.5, words: [.init(location: 0, length: 2, start: 6, end: 6.5)])
        let alignment = Store.Alignment(duration: 8, lines: [first, nil, last])
        let version = Store.Version.complete(size: 1, sha256: Data(repeating: 7, count: 32))
        let recording = Store.Recording(scope: "fixture", id: "mixed", version: version, currentVersion: { version })
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = Store(applicationSupport: root)
        let saved = try await writer.synchronize(recording, original: legacy,
            producer: .init(modelVersion: "fixture", algorithmVersion: 1), currentOriginal: { legacy }, align: { alignment })
        let fresh = TrackLyrics(contents: raw, source: "Lyrics file")
        #expect(fresh.original == legacy)
        #expect(TrackLyrics(companion: .init(cover: nil, lyrics: raw, source: .sidecar)) == fresh)
        let store = Store(applicationSupport: root)
        let matched = try await store.load(recording, matching: fresh.original)
        #expect(matched == saved)
        let revised = TrackLyrics(contents: raw.replacingOccurrences(of: "Echo", with: "ECHO"), source: "Lyrics file")
        #expect(try await store.load(recording, matching: revised.original) == nil)
        let offline = try #require(try await store.load(recording))
        let synced = TrackLyrics(saved: offline)
        let restored = try await store.setUseSyncedTiming(false, for: recording, matching: fresh.original)
        let original = TrackLyrics(saved: restored)
        #expect(synced.asOriginal == fresh && original.asOriginal == fresh)
        for track in [fresh, synced, original, synced.asOriginal] {
            let reader = track.forReader
            #expect(reader.original == legacy && reader.lines.map(\.id) == fresh.forReader.lines.map(\.id))
            #expect(reader.lines.map(\.text) == ["go", "Echo", "Blue box", "", "Echo", "go", "Tail"])
            #expect(reader.lines.indices.map { reader.originalIndex(at: $0) } == [0, nil, nil, 1, nil, 2, nil])
            #expect(reader.activeLine(at: 2) == nil)
            #expect(reader.activeLine(at: 2.5)?.text == "Blue box" && track.activeLine(at: 2.5)?.text == "Blue box")
            #expect(reader.activeLine(at: 4)?.text == "")
            #expect(reader.timing(at: 1) == nil && reader.timing(at: 4) == nil && reader.timing(at: 6) == nil)
        }
        #expect(synced.savedSync?.alignment == alignment)
        #expect(synced.forReader.timing(at: 0) == first && synced.forReader.timing(at: 5) == last)
        #expect(synced.forReader.activeLine(at: 6)?.id == 2 && synced.forReader.activeLine(at: 6.5) == nil)
        #expect(original.forReader.timing(at: 5)?.start == 4.5 && original.forReader.activeLine(at: 5.5) == nil)
        let document = CutVerseDocument(track: synced, duration: 8, style: "Auto")
        let rows = try #require(document.payload()?["rows"] as? [[String: Any]])
        #expect(rows.compactMap { $0["t"] as? Double } == [1, 2.5, 3.5, 6])
    }
}
