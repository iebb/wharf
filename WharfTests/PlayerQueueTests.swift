import Foundation
import Testing
import UIKit
import WharfTelegram
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct PlayerQueueTests {
    private func track(_ directory: String, version: String? = "v1", handle: String? = nil) -> FileRef {
        FileRef(location: .local, directory: directory, name: "Same.mp3", size: 1024, handle: handle, modTime: version)
    }

    @Test func repeatedEntriesHaveIndependentStableIDsButOnlyFutureOffsets() {
        let a = track("A"), b = track("B"), secondA = track("A")
        let files = [a, a, b, secondA, a]
        let order = PlayerQueueOrder()
        let rows = order.rows(for: PlayerQueueSnapshot(files: files, current: 0, item: UUID()))
        #expect(rows.map(\.file) == [a, b, secondA, a])
        #expect(rows.map(\.offset) == [0, 1, 2, 3])
        #expect(Set(rows.map(\.id)).count == 4)
        let next = order.rows(for: PlayerQueueSnapshot(files: files, current: 1, item: UUID()))
        #expect(next.map(\.id) == rows.dropFirst().map(\.id))
        let moved = order.rows(for: PlayerQueueSnapshot(files: [a, a, secondA, b, a], current: 1, item: UUID()))
        #expect(moved.map(\.id) == [next[1].id, next[0].id, next[2].id])
        #expect(order.rows(for: PlayerQueueSnapshot(files: files, current: 4, item: UUID())).isEmpty)
    }

    @Test func offsetsAreRejectedAfterAdvanceRetryOrAnotherEdit() {
        let a = track("A"), b = track("B"), c = track("C")
        let queue = PlayerQueueSnapshot(files: [a, b, c], current: 0, item: UUID())
        let first = IndexSet(integer: 0)
        #expect(queue.accepts(first, destination: 2, live: queue))
        #expect(!queue.accepts(first, destination: 3, live: queue))
        #expect(!queue.accepts(IndexSet([0, 2]), live: queue))
        #expect(!queue.accepts(IndexSet(), live: queue))
        for changed in [
            PlayerQueueSnapshot(files: queue.files, current: 1, item: UUID()),
            PlayerQueueSnapshot(files: queue.files, current: 0, item: UUID()),
            PlayerQueueSnapshot(files: [a, c, b], current: 0, item: queue.item),
            PlayerQueueSnapshot(files: [a, c], current: 0, item: queue.item)
        ] {
            // Offset zero is still in bounds, but no longer safe to use.
            #expect(!queue.accepts(first, live: changed))
            #expect(!queue.accepts(first, destination: 1, live: changed))
        }
    }

    @Test func diskPeekUsesExactMusicRecordWithoutTouchingIt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let cache = MediaDetailsCache(directory: root.appending(path: "Cache"), capacity: 2 << 20)
        let file = track("A")
        let square = CGRect(x: 0, y: 0, width: 192, height: 192)
        let cover = UIGraphicsImageRenderer(bounds: square).jpegData(withCompressionQuality: 0.9) { context in
            UIColor.blue.setFill()
            context.fill(square)
        }
        cache.store(MediaRecord(details: MediaDetails(title: "Lantern Row", artist: "Quay Lines"), thumbnail: cover),
                    for: file.musicCacheKey)
        let details = cache.directory.appending(path: file.musicCacheKey + ".json")
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: details.path)
        let request = try #require(PlayerQueueLookup(file: track("A"), model: model))
        let result = await request.diskPeek(in: model, cache: cache)
        #expect(result?.title == "Lantern Row")
        #expect(result?.artist == "Quay Lines")
        let image = try #require(result?.image?.cgImage)
        #expect((1...120).contains(image.width))
        #expect(try details.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == old)
        for other in [track("B"), track("A", version: "v2"), track("A", handle: "other.mp3")] {
            let different = try #require(PlayerQueueLookup(file: other, model: model))
            #expect(await different.diskPeek(in: model, cache: cache) == nil)
        }
        #expect(PlayerQueueLookup(file: track("A", version: nil), model: model) == nil)
        // Clear Thumbnails retires the lookup before the disk removal finishes.
        model.telegramCache.clearImages()
        #expect(await request.diskPeek(in: model, cache: cache) == nil)
    }

    @Test func telegramNeverUsesGenericCacheOrCrossesSessionsAndEmailIsExcluded() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let id = UUID()
        model.connections = [Connection(id: id, name: "Fixture", service: .telegram, address: "", port: 0, user: "42",
                                        share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
        let folder = TelegramFolder(peer: TelegramPeer(kind: .user, id: 17, accessHash: 3))
        let directory = try TelegramRoute.folder(folder).component()
        let path = try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: 9)).appending(to: directory)
        var item = EngineItem(name: "Same.mp3", path: path, isDir: false, size: 1024, hasSize: true, modTime: "v1")
        item.audio = .init(title: "Listing", artist: "Performer", duration: 31, artworkKey: "cover", revisionKey: "v1")
        let session = try #require(model.telegramBrowseSession(.connection(id)))
        let handle = try #require(path.split(separator: "/").last)
        item.audio?.binding = TelegramMusicBinding(session: session, directory: directory, handle: String(handle),
                                                   revision: "v1", token: UUID(), isCurrent: { true })
        let file = FileRef(item, location: .connection(id), directory: directory)
        let cache = MediaDetailsCache(directory: root.appending(path: "Cache"), capacity: 2 << 20)
        cache.store(MediaRecord(details: MediaDetails(title: "Wrong source"), thumbnail: nil), for: file.musicCacheKey)
        let request = try #require(PlayerQueueLookup(file: file, model: model))
        #expect(await request.diskPeek(in: model, cache: cache) == nil)
        let result = request.telegramPeek(in: model, includeImage: true)
        #expect(result?.title == "Listing")
        #expect(result?.artist == "Performer")
        #expect(result?.image == nil)
        model.telegramCache.invalidateFolderSession(id)
        #expect(request.telegramPeek(in: model, includeImage: true) == nil)
        let renewed = try #require(PlayerQueueLookup(file: file, model: model))
        #expect(renewed.source != request.source)
        #expect(renewed.telegramPeek(in: model, includeImage: true) == nil)
        model.connections[0].user = "43"
        #expect(renewed.telegramPeek(in: model, includeImage: true) == nil)
        model.connections[0].service = .email
        let email = FileRef(location: .connection(id), directory: "", name: item.name, size: item.size, modTime: item.modTime)
        #expect(PlayerQueueLookup(file: email, model: model) == nil)
        model.connections.removeAll()
        #expect(PlayerQueueLookup(file: file, model: model) == nil)
    }
}
