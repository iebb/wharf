import Foundation
import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1))) @MainActor
struct LyricsResponseMatchTests {
    private let metadata = LyricsMetadata(title: "Harbour Lights", artist: "Cloud Ink", album: "", duration: 182)

    @Test(arguments: [false, true])
    func unrelatedSuccessIsNeitherLyricsNorInstrumental(instrumental: Bool) async throws {
        let result = try await lookup(metadata, response: """
            {"trackName":"Other Song","artistName":"Another Band","duration":294,"instrumental":\(instrumental),
             "syncedLyrics":"[00:03]Wrong timed line","plainLyrics":"Wrong plain line"}
            """)
        #expect(result == .unavailable)
    }

    @Test func matchingOneFieldDoesNotExcuseTwoConflicts() async throws {
        let sameDuration = try await lookup(metadata, response: """
            {"trackName":"Other Song","artistName":"Another Band","duration":182,"instrumental":false,"plainLyrics":"Other"}
            """)
        let sameTitle = try await lookup(metadata, response: """
            {"trackName":"Harbour Lights","artistName":"Another Band","duration":294,"instrumental":true}
            """)
        let sameArtist = try await lookup(metadata, response: """
            {"trackName":"Other Song","artistName":"Cloud Ink","duration":294,"instrumental":false,"plainLyrics":"Other"}
            """)
        #expect(sameDuration == .unavailable)
        #expect(sameTitle == .unavailable)
        #expect(sameArtist == .unavailable)
    }

    @Test func ordinarySpellingAndCreditVariantsStillMatch() async throws {
        var credited = metadata
        credited.title += " (ft. Guest)"
        let result = try await lookup(credited, response: """
            {"trackName":"ＨÁRBOUR-LIGHTS!","artistName":"Cloud Ink feat. Guest","duration":190,"instrumental":false,
             "syncedLyrics":"[00:03]Timed line","plainLyrics":"Plain line"}
            """)
        #expect(result == .lyrics(TrackLyrics(contents: "[00:03]Timed line", source: "LRCLIB")))
    }

    @Test func missingTagsDoNotCountAgainstAVersionLabel() async throws {
        let partial = LyricsMetadata(title: metadata.title, artist: "", album: "", duration: 0)
        let result = try await lookup(partial, response: """
            {"trackName":"Harbour Lights (Remastered)","artistName":"Cloud Ink","duration":183,"instrumental":true}
            """)
        #expect(result == .instrumental)
    }

    // Exercise the real consent gate without reading or persisting any preferences.
    private final class StubDefaults: UserDefaults {
        override func string(forKey defaultName: String) -> String? { nil }
        override func set(_ value: Any?, forKey defaultName: String) {}
    }

    private func lookup(_ metadata: LyricsMetadata, response: String) async throws -> LRCLIBProvider.Result {
        let preferences = LyricsPreferences(defaults: StubDefaults())
        preferences.confirmEnable(preferences.snapshot)
        return try await confirmation("Exactly one /get request") { launched in
            let provider = LRCLIBProvider(startRequest: { request, finish in
                launched()
                #expect(request.url?.path == "/api/get")
                finish(.success(LyricsHTTPResponse(statusCode: 200, data: Data(response.utf8))))
                return {}
            }, waitBeforeFallback: { Issue.record("A 200 response must not trigger search") })
            return try await provider.lyrics(for: metadata, preferences: preferences, snapshot: preferences.snapshot)
        }
    }
}
