import CryptoKit
import Foundation
import Testing
import UIKit
@testable import Wharf

@MainActor
struct CachedMusicCompanionTests {
    @MainActor
    private final class Fixture {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite: String
        let defaults: UserDefaults
        var free: Int64 = 10_000_000
        var now = Date(timeIntervalSince1970: 1_000)

        init() throws {
            let suite = "wharf.companion.\(UUID())"
            self.suite = suite
            defaults = try #require(UserDefaults(suiteName: suite))
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        func store() -> OfflinePlaybackStore {
            OfflinePlaybackStore(root: root, defaults: defaults, clock: { self.now }, capacity: { _ in self.free })
        }

        func save(_ store: OfflinePlaybackStore, _ scope: String, byte: UInt8 = 1,
                  info: CachedMusicInfo? = nil, extra: CachedMusicCompanion? = nil) throws -> OfflinePlaybackEntry {
            now += 1
            let data = Data(repeating: byte, count: 4)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let ticket = try store.begin(name: "Same.mp3", mediaKind: .audio, scope: PlayedMusicPolicy.scopePrefix + scope,
                                         revision: digest, expectedBytes: 4, stageExtension: "mp3")
            try data.write(to: ticket.file)
            return try store.finish(ticket.id, verifiedBytes: 4, contentDigest: digest, musicInfo: info, companion: extra)
        }

        func record(_ entry: OfflinePlaybackEntry) -> URL {
            root.appending(path: "entries/\(entry.id.uuidString)/\(CachedMusicCompanionFile.name)")
        }
    }

    private func cover(_ edge: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: edge, height: edge)
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.blue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    private var text: CachedMusicCompanion {
        CachedMusicCompanion(cover: nil, lyrics: "[00:01.00] One  \r\n[00:04.00]Two\n", source: .sidecar)
    }

    @Test func coldRoundTripDoesNotEnlargeIndexOrChangeLeaseIdentity() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let initial = f.store()
        let info = CachedMusicInfo(title: "Track", artist: nil, duration: 30, thumbnail: Data(repeating: 12, count: 8_000))
        let original = CachedMusicCompanion(cover: cover(512), lyrics: text.lyrics, source: text.source)
        let entry = try f.save(initial, "a", info: info, extra: original)
        let file = f.record(entry)
        let size = Int64(try Data(contentsOf: file).count)
        let index = file.deletingLastPathComponent().appendingPathComponent("entry.json")
        let json = try Data(contentsOf: index)
        #expect(json.count <= 16_384)
        #expect(try JSONDecoder().decode(OfflinePlaybackEntry.self, from: json) == entry)
        #expect(initial.usedBytes == size + entry.byteCount)
        let store = f.store()
        #expect(store.entries == [entry])
        #expect(store.usedBytes == initial.usedBytes)
        let lease = try store.acquire(entry.id)
        defer { lease.release() }
        #expect(await initial.companion(for: lease) == nil)
        #expect(await store.companion(for: lease) == original)
        let replacement = CachedMusicCompanion(cover: cover(768), lyrics: nil, source: nil)
        #expect(await store.mergeCompanion(replacement, into: entry))
        #expect(store.entries == [lease.entry])
        #expect(try lease.validatedURL() == lease.url)
        #expect(try Data(contentsOf: index) == json)
        store.markPlayed(entry.id)
        #expect(await store.companion(for: lease)?.cover == replacement.cover)
        #expect(await store.companion(for: lease)?.lyrics == text.lyrics)
    }

    @Test func lateCoverFillsLiveAndColdRowsWithoutChangingPlaybackOrRecency() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        let info = CachedMusicInfo(title: "Morning", artist: "June", duration: 30, thumbnail: nil,
                                   sourceVersion: String(repeating: "b", count: 64))
        let entry = try f.save(store, "late", info: info)
        let lease = try store.acquire(entry.id)
        defer { lease.release() }
        let index = f.record(entry).deletingLastPathComponent().appendingPathComponent("entry.json")
        let originalIndex = try #require(DownloadDestination.version(at: index))
        #expect(await store.mergeCompanion(text, into: entry))
        #expect(DownloadDestination.version(at: index) == originalIndex)
        f.now += 15
        store.markPlayed(entry.id)
        let art = CachedMusicCompanion(cover: cover(512), lyrics: nil, source: nil)
        #expect(await store.mergeCompanion(art, into: entry))
        let row = try #require(store.entries.first)
        let updated = try #require(row.musicInfo)
        let thumbnail = try #require(updated.thumbnail)
        #expect(thumbnail.count <= 8_000 && thumbnail != art.cover)
        #expect(CachedMusicTrack.rows(from: store.entries).first?.image != nil)
        #expect(updated.title == info.title && updated.artist == info.artist && updated.duration == info.duration)
        #expect(updated.sourceVersion == info.sourceVersion && row.lastPlayedAt == f.now)
        #expect(row.hasSamePayload(as: lease.entry))
        #expect(try lease.validatedURL() == lease.url)
        #expect(await store.companion(for: lease)?.lyrics == text.lyrics)
        #expect(await store.companion(for: lease)?.cover == art.cover)
        let json = try Data(contentsOf: index)
        #expect(json.count <= 16_384)
        #expect(try JSONDecoder().decode(OfflinePlaybackEntry.self, from: json) == row)
        let currentIndex = try #require(DownloadDestination.version(at: index))
        #expect(await store.mergeCompanion(art, into: entry) == false)
        #expect(DownloadDestination.version(at: index) == currentIndex)
        let cold = f.store()
        #expect(cold.entries == [row])
        #expect(CachedMusicTrack.rows(from: cold.entries).first?.thumbnail == thumbnail)
        #expect(cold.usedBytes == store.usedBytes)
    }

    @Test func duplicateCoverCanRepairMissingThumbnailWithoutRewritingCompanion() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        let art = CachedMusicCompanion(cover: cover(320), lyrics: nil, source: nil)
        let entry = try f.save(store, "repair", extra: art)
        let file = f.record(entry)
        let original = try #require(DownloadDestination.version(at: file))
        let used = store.usedBytes
        f.free = 0
        #expect(await store.mergeCompanion(art, into: entry) == false)
        #expect(store.entries == [entry] && !store.loadFailed)
        f.free = 1_000_000
        #expect(await store.mergeCompanion(art, into: entry))
        #expect(DownloadDestination.version(at: file) == original)
        #expect(store.usedBytes == used)
        #expect(f.store().entries.first?.musicInfo?.thumbnail != nil)
    }

    @Test func fullIndexSkipsPreviewWithoutDamagingEitherPayload() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        let entry = try f.save(store, "full")
        let index = f.record(entry).deletingLastPathComponent().appendingPathComponent("entry.json")
        let base = try Data(contentsOf: index)
        let object = try JSONSerialization.jsonObject(with: base)
        var fields = try #require(object as? [String: Any])
        // A committed replacement can carry retirement markers. Leave room
        // for the original index but not even a tiny JPEG in base64.
        fields["supersededIDs"] = Array(repeating: UUID().uuidString, count: (16_320 - base.count) / 39)
        let full = try JSONSerialization.data(withJSONObject: fields)
        try #require(full.count <= 16_384)
        try full.write(to: index)
        let lease = try store.acquire(entry.id)
        defer { lease.release() }
        let art = CachedMusicCompanion(cover: cover(320), lyrics: nil, source: nil)
        #expect(await store.mergeCompanion(art, into: lease.entry))
        #expect(try Data(contentsOf: index) == full)
        #expect(store.entries == [lease.entry] && !store.loadFailed)
        #expect(try lease.validatedURL() == lease.url)
        #expect(await store.companion(for: lease) == art)
    }

    @Test func concurrentPartialMergesOnLegacyRowKeepBothAndDoNotDowngrade() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        let entry = try f.save(store, "legacy")
        let lease = try store.acquire(entry.id)
        defer { lease.release() }
        #expect(await store.companion(for: lease) == nil)
        let art = CachedMusicCompanion(cover: cover(512), lyrics: nil, source: nil)
        let lyrics = text
        async let a = store.mergeCompanion(art, into: entry)
        async let b = store.mergeCompanion(lyrics, into: entry)
        let results = await (a, b)
        #expect(results.0 && results.1)
        #expect(store.entries.first?.musicInfo?.thumbnail != nil)
        let combined = CachedMusicCompanion(cover: art.cover, lyrics: lyrics.lyrics, source: lyrics.source)
        #expect(await store.companion(for: lease) == combined)
        let preview = CachedMusicCompanion(cover: cover(32), lyrics: "A plain fallback", source: .lrclib)
        await store.mergeCompanion(preview, into: entry)
        #expect(await store.companion(for: lease) == combined)
        let retained = 4 + Int64(try Data(contentsOf: f.record(entry)).count)
        #expect(store.usedBytes == retained)
    }

    @Test func mismatchedRecordingCorruptOrMissingSidecarNeverCostsTheAudio() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        let first = try f.save(store, "a", extra: text)
        let other = try f.save(store, "b", extra: text)
        let file = f.record(first)
        let legitimate = try Data(contentsOf: file)
        var changed = legitimate
        changed[changed.endIndex - 1] ^= 1
        for invalid in [try Data(contentsOf: f.record(other)), changed, Data(legitimate.dropLast()),
                        Data(repeating: 0, count: 800_000)] {
            try invalid.write(to: file)
            let lease = try store.acquire(first.id)
            #expect(await store.companion(for: lease) == nil)
            #expect(try Data(contentsOf: lease.validatedURL()) == Data(repeating: 1, count: 4))
            lease.release()
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let lease = try store.acquire(first.id)
        defer { lease.release() }
        #expect(await store.companion(for: lease) == nil)
        #expect(store.entries.count == 2 && !store.loadFailed)
        for (scope, revision) in [(other.scope, first.revision), (first.scope, String(repeating: "a", count: 64))] {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(first))
            var fields = try #require(object as? [String: Any])
            fields["scope"] = scope
            fields["revision"] = revision
            let wrong = try JSONDecoder().decode(OfflinePlaybackEntry.self, from: JSONSerialization.data(withJSONObject: fields))
            #expect(!wrong.hasSamePayload(as: first))
            #expect(await store.mergeCompanion(text, into: wrong) == false)
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func inflatedExtraOnRelaunchDoesNotEvictAudio() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        let old = try f.save(store, "old")
        let latest = try f.save(store, "new", extra: text)
        store.setLimit(try #require(store.usedBytes))
        let file = f.record(latest)
        let original = try Data(contentsOf: file)
        try (original + Data([42])).write(to: file)
        let cold = f.store()
        #expect(cold.entries == [latest, old])
        #expect(cold.usedBytes == 8)
    }

    @Test func linksAreNotFollowedOrOverwritten() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        let entry = try f.save(store, "a", extra: text)
        let files = FileManager.default
        let record = f.record(entry)
        let target = f.root.appendingPathComponent("outside")
        try files.moveItem(at: record, to: target)
        let original = try Data(contentsOf: target)
        for symlink in [true, false] {
            let lease = try store.acquire(entry.id)
            if symlink { try files.createSymbolicLink(at: record, withDestinationURL: target) }
            else { try files.linkItem(at: target, to: record) }
            #expect(await store.companion(for: lease) == nil)
            #expect(await store.mergeCompanion(text, into: entry) == false)
            store.reconcile()
            #expect(try Data(contentsOf: target) == original)
            #expect(store.usedBytes == entry.byteCount)
            #expect(try lease.validatedURL() == lease.url)
            lease.release()
        }
        let url = record.deletingLastPathComponent().appendingPathComponent("media.mp3")
        try files.linkItem(at: url, to: record)
        let fresh = try store.acquire(entry.id)
        defer { fresh.release() }
        #expect(await store.companion(for: fresh) == nil)
        #expect(try Data(contentsOf: fresh.validatedURL()).count == 4)
    }

    @Test func clearRemovalAndReplacementRetainOnlyThePinnedCompanion() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        let entry = try f.save(store, "same", extra: text)
        let originalSize = try #require(store.usedBytes)
        let lease = try store.acquire(entry.id)
        let update = CachedMusicCompanion(cover: cover(100), lyrics: nil, source: nil)
        store.setLimit(originalSize + 4)
        let new = try f.save(store, "same", byte: 2, extra: update)
        #expect(store.entries == [new])
        #expect(store.usedBytes == originalSize + 4)
        #expect(await store.companion(for: lease) == text)
        #expect(await store.mergeCompanion(update, into: entry) == false)
        let fresh = try store.acquire(new.id)
        #expect(await store.companion(for: fresh) == nil)
        lease.release()
        #expect(await store.companion(for: lease) == nil)
        #expect(store.usedBytes == 4)
        #expect(await store.mergeCompanion(text, into: new))
        store.clear()
        #expect(store.entries.isEmpty && store.usedBytes == originalSize)
        #expect(await store.companion(for: fresh) == text)
        #expect(await store.mergeCompanion(update, into: new) == false)
        fresh.release()
        #expect(store.usedBytes == 0)
        #expect(!FileManager.default.fileExists(atPath: f.record(new).path))
        let last = try f.save(store, "last")
        store.remove(last.id)
        #expect(await store.mergeCompanion(update, into: last) == false)
        #expect(f.store().entries.isEmpty)
    }

    @Test func upgradesNeverFundThemselvesByEvictionAndLRUCountsActualSize() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(8)
        let a = try f.save(store, "a")
        let b = try f.save(store, "b", extra: text)
        #expect(store.entries == [b, a] && store.usedBytes == 8)
        #expect(await store.mergeCompanion(text, into: a) == false)
        store.setLimit(1_000_000)
        f.free = 1
        #expect(await store.mergeCompanion(text, into: a) == false)
        f.free = 1_000_000
        #expect(await store.mergeCompanion(text, into: a))
        let used = try #require(store.usedBytes)
        #expect(CachedMusicConfirmation.changingLimit(to: used - 1, in: store) == .reduce(used - 1))
        #expect(CachedMusicConfirmation.changingLimit(to: used, in: store) == nil)
        store.setLimit(used)
        let upgrade = CachedMusicCompanion(cover: cover(128), lyrics: nil, source: nil)
        #expect(await store.mergeCompanion(upgrade, into: a) == false)
        #expect(store.entries == [b, a])
        let lease = try store.acquire(a.id)
        #expect(await store.companion(for: lease) == text)
        lease.release()
        let c = try f.save(store, "c")
        #expect(store.entries == [c, b] && store.usedBytes == 8)
        #expect(!FileManager.default.fileExists(atPath: f.record(a).path))
    }

    @Test func activeWriterKeepsItsReservedHeadroom() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.store()
        store.setLimit(1_000)
        let entry = try f.save(store, "earlier")
        let ticket = try store.begin(name: "Next.mp3", mediaKind: .audio, scope: "next", revision: entry.revision,
                                     expectedBytes: nil)
        #expect(ticket.allowance == 996)
        #expect(await store.mergeCompanion(text, into: entry) == false)
        #expect(store.isAdmitted(ticket.id) && store.usedBytes == 4)
        store.abort(ticket.id)
        #expect(await store.mergeCompanion(text, into: entry))
    }

    @Test func invalidPartsAreIndependentlyOmitted() {
        let invalidArt = Data(repeating: 0, count: 512 * 1024 + 1)
        #expect(CachedMusicCompanion(cover: invalidArt, lyrics: text.lyrics, source: text.source) == text)
        let art = cover(128)
        let valid = CachedMusicCompanion(cover: art, lyrics: nil, source: nil)
        #expect(valid.cover == art)
        for invalid in ["\u{0}", " \n", "[ti:tag only]", String(repeating: "ø", count: 131_073)] {
            #expect(CachedMusicCompanion(cover: art, lyrics: invalid, source: .lrclib) == valid)
        }
        #expect(CachedMusicCompanion(cover: art, lyrics: text.lyrics, source: nil) == valid)
        #expect(CachedMusicCompanion(cover: Data([0, 1, 2]), lyrics: nil, source: .sidecar).isEmpty)
    }
}
