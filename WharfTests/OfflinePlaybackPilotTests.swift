import Foundation
import Testing
@testable import Wharf

@Suite struct OfflinePlaybackPilotTests {
    @Test func trustedManifestRequiresOneExactLoopbackOriginAndUniqueMedia() throws {
        func payload(origin: String = "http://127.0.0.1:8001", paths: [String] = ["QA Playback/Tone Clock.m4a"],
                     digest: String = String(repeating: "a", count: 64), bytes: Int64 = 512) throws -> String {
            let object: [String: Any] = ["origin": origin, "files": paths.map { ["path": $0, "bytes": bytes, "sha256": digest] }]
            return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }
        let valid = try payload()
        #expect(OfflinePlaybackPilot.Manifest.parse(valid)?.files.first?.bytes == 512)
        #expect(OfflinePlaybackPilot.Manifest.parse(try payload(origin: "http://localhost:8001")) == nil)
        #expect(OfflinePlaybackPilot.Manifest.parse(try payload(origin: "http://127.0.0.1:8001/subfolder")) == nil)
        #expect(OfflinePlaybackPilot.Manifest.parse(try payload(origin: "http://127.0.0.1:8001?other")) == nil)
        #expect(OfflinePlaybackPilot.Manifest.parse(try payload(origin: "http://127.0.0.1:8001/")) == nil)
        #expect(OfflinePlaybackPilot.Manifest.parse(try payload(paths: ["a.mp4", "a.mp4"])) == nil)
        #expect(OfflinePlaybackPilot.Manifest.parse(try payload(paths: ["qa/../a.mp4"])) == nil)
        #expect(OfflinePlaybackPilot.Manifest.parse(try payload(paths: ["qa/%2Ea.mp4"])) == nil)
        #expect(OfflinePlaybackPilot.Manifest.parse(try payload(paths: ["qa/a.m3u8"])) == nil)
        #expect(OfflinePlaybackPilot.Manifest.parse(try payload(digest: "unknown")) == nil)
        #expect(OfflinePlaybackPilot.Manifest.parse(try payload(bytes: 0)) == nil)
    }
}
