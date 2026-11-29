import Foundation
import Testing
@testable import Wharf

@Suite struct OfflinePlaybackHTTPSFixtureTests {
    @Test func genericBridgeCannotStartAuthenticatedFill() async {
        do {
            _ = try await EngineClient.callGo(EngineRequest(op: "cacheHTTPSFixtureStart"))
            Issue.record("The ordinary engine request must not dispatch authenticated fills.")
        } catch let failure as EngineFailure {
            #expect(failure.code == "denied")
        } catch {
            Issue.record("Expected a redacted admission denial.")
        }
    }

    #if DEBUG && targetEnvironment(simulator) && WHARF_OFFLINE_HTTPS_QA
    @Test func HTTPSCatalogRequiresExactOriginAndTwoDistinctMediaPins() throws {
        typealias Catalog = OfflinePlaybackHTTPSFixture.Catalog
        func payload(origin: String = "https://127.0.0.1:20443", audio: String = "QA Playback/Tone Clock.m4a",
                     video: String = "QA Playback/Frame Clock.mp4", videoHash: String = String(repeating: "b", count: 64),
                     videoBytes: Int = 42) throws -> String {
            let object: [String: Any] = ["origin": origin, "files": [
                ["path": audio, "bytes": 24, "sha256": String(repeating: "a", count: 64)],
                ["path": video, "bytes": videoBytes, "sha256": videoHash]
            ]]
            return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }
        #expect(Catalog.parse(try payload())?.files.count == 2)
        #expect(Catalog.parse(try payload(origin: "http://127.0.0.1:20443")) == nil)
        #expect(Catalog.parse(try payload(origin: "https://localhost:20443")) == nil)
        #expect(Catalog.parse(try payload(origin: "https://127.0.0.1:020443")) == nil)
        #expect(Catalog.parse(try payload(origin: "https://127.0.0.1:20443/")) == nil)
        #expect(Catalog.parse(try payload(origin: "https://127.0.0.1:20443?")) == nil)
        #expect(Catalog.parse(try payload(video: "QA Playback/../Frame Clock.mp4")) == nil)
        #expect(Catalog.parse(try payload(video: "QA Playback/%46rame Clock.mp4")) == nil)
        #expect(Catalog.parse(try payload(video: "QA Playback/Frame Clock.m4a")) == nil)
        #expect(Catalog.parse(try payload(videoHash: String(repeating: "a", count: 64))) == nil)
        #expect(Catalog.parse(try payload(videoBytes: 0)) == nil)
    }
    #endif
}
