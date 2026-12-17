import CryptoKit
import Foundation
import Testing
import UIKit
@testable import Wharf

@MainActor
struct CachedRecordingIdentityTests {
    @Test func sameFilenameDifferentTitlesAndArtworkStayWithTheirCopy() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let key = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: key))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { preferences.removePersistentDomain(forName: key); try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Music", directoryHint: .isDirectory)
        let store = OfflinePlaybackStore(root: folder, defaults: preferences, capacity: { _ in 1_000_000 })
        func add(_ title: String, _ color: UIColor, _ side: String) throws -> OfflinePlaybackEntry {
            let name = "Track.flac"
            let data = Data(side.utf8)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let stage = try store.begin(name: name, mediaKind: .audio, scope: PlayedMusicPolicy.scopePrefix + side,
                                        revision: digest, expectedBytes: Int64(data.count), stageExtension: "flac")
            let png = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200)).pngData { context in
                color.setFill(); context.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
            }
            let info = CachedMusicInfo.make(tags: AudioTags(title: title, artist: "Sessions", artwork: png),
                                            observed: nil, duration: side == "East" ? 40 : 24)
            let picture = try #require(info.thumbnail)
            #expect(picture.count <= 8_000)
            #expect((UIImage(data: picture)?.cgImage?.width ?? 0) == 160)
            // Isolate the store boundary; these four bytes are not playable audio.
            try data.write(to: stage.file)
            return try store.finish(stage.id, verifiedBytes: Int64(data.count), contentDigest: digest, musicInfo: info)
        }
        let ferry = try add("Morning Ferry", .systemRed, "East")
        let tower = try add("Signal Hill", .systemBlue, "West")
        #expect(ferry.name == tower.name)
        #expect(ferry.musicInfo?.thumbnail != tower.musicInfo?.thumbnail)
        let restored = OfflinePlaybackStore(root: folder, defaults: preferences, capacity: { _ in 1_000_000 })
        #expect(restored.entries.first { $0.id == ferry.id }?.musicInfo?.title == "Morning Ferry")
        #expect(restored.entries.first { $0.id == tower.id }?.musicInfo == tower.musicInfo)
        #expect(restored.entries.allSatisfy { $0.lastPlayedAt == nil })
        restored.remove(ferry.id)
        #expect(restored.entries == [tower])
        restored.clear()
        #expect(OfflinePlaybackStore(root: folder, defaults: preferences).entries.isEmpty)
    }

    @Test func untrustedValuesDoNotBecomePrivateLocationLabels() {
        let info = CachedMusicInfo.make(tags: AudioTags(title: "/private/path", artist: "https://example.invalid"),
                                        observed: SongMetadata(title: "Good Tag", artist: "line\nbreak"), duration: .infinity)
        #expect(info.isValid && info.title == "Good Tag")
        #expect(info.artist == nil && info.duration == nil && info.thumbnail == nil)
    }
}
