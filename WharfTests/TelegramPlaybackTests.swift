import AVFoundation
import Foundation
import Testing
import WharfTelegram
@testable import Wharf

/// Playing a Telegram file opens it by its message route, never by a search
/// for its display name, and only a file that's really gone reads as missing.
struct TelegramPlaybackTests {
    let folder = TelegramFolder(peer: TelegramPeer(kind: .user, id: 42, accessHash: 7))
    let name = "Division All Stars - CROSS A LINE.flac"

    @Test func telegramFilesOpenByTheirMessageRoute() throws {
        let directory = try TelegramRoute.folder(folder).component()
        let media = TelegramMediaID(folder: folder, messageID: 1234)
        let item = EngineItem(name: name, path: try TelegramRoute.media(media).appending(to: directory), isDir: false, size: 31_000_000, hasSize: true)
        let file = FileRef(item, location: .connection(UUID()), directory: directory)
        #expect(file.name == name)
        #expect(file.openPath != name)
        #expect(file.openPath.hasPrefix("tg1-"))
        #expect(try TelegramRoute.decode(file.openPath)?.media == media)
    }

    @Test func musicPresentationBelongsToOneMessageRevisionNotTheFilename() throws {
        let directory = try TelegramRoute.folder(folder).component()
        let connection = LocationRef.connection(UUID())
        let timestamp = "2026-11-29T05:00:00Z"
        let audio = EngineAudioMetadata(title: "Fixture song", artist: "Fixture artist", duration: 193, artworkKey: "revision-a")
        func file(_ message: Int32 = 1234, location: LocationRef? = nil, modTime: String? = nil,
                  metadata: EngineAudioMetadata? = nil) throws -> FileRef {
            let path = try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: message)).appending(to: directory)
            let listing = EngineItem(name: name, path: path, isDir: false, size: 31_000_000,
                                     hasSize: true, modTime: modTime ?? timestamp, audio: metadata ?? audio)
            return FileRef(listing, location: location ?? connection, directory: directory)
        }
        let original = try file()
        let anotherQueueEntry = try file()
        let anotherMessage = try file(1235)
        let anotherAccount = try file(location: .connection(UUID()))
        let anotherTimestamp = try file(modTime: "2026-11-29T06:00:00Z")
        var changedAudio = audio
        changedAudio.artworkKey = "revision-b"
        let anotherCover = try file(metadata: changedAudio)
        #expect(original.name == name)
        #expect(original.audio?.title == "Fixture song")
        #expect(original.id != anotherQueueEntry.id)
        #expect(original.matchesMusicItem(anotherQueueEntry))
        #expect(!original.matchesMusicItem(anotherMessage))
        #expect(!original.matchesMusicItem(anotherAccount))
        #expect(!original.matchesMusicItem(anotherTimestamp))
        #expect(!original.matchesMusicItem(anotherCover))
    }

    @Test func otherLocationsStillOpenByName() {
        let item = EngineItem(name: name, path: "Music/" + name, isDir: false, size: 1, hasSize: true)
        let file = FileRef(item, location: .local, directory: "Music")
        #expect(file.handle == nil)
        #expect(file.openPath == name)
        #expect(FileRef(location: .local, directory: "", name: name, size: nil).openPath == name)
    }

    /// The queue built from a Telegram folder keeps every file's route.
    @Test func everyQueuedTelegramFileKeepsItsRoute() throws {
        let directory = try TelegramRoute.folder(folder).component()
        let items = try (1...3).map { id in
            EngineItem(name: "Voice Message \(id).ogg", path: try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: Int32(id))).appending(to: directory),
                       isDir: false, size: 10, hasSize: true)
        }
        let files = items.map { FileRef($0, location: .local, directory: directory) }
        #expect(try files.map { try TelegramRoute.decode($0.openPath)?.media?.messageID } == [1, 2, 3])
    }

    @Test(arguments: [
        // FLAC sent as a document or as music, under any MIME type its client wrote.
        ("Division All Stars - CROSS A LINE.flac", "audio/x-flac", "audio/flac"),
        ("Division All Stars - CROSS A LINE.flac", "audio/flac", "audio/flac"),
        ("Division All Stars - CROSS A LINE.flac", "application/octet-stream", "audio/flac"),
        ("song.mp3", "audio/mpeg", "audio/mpeg"),
        ("song.MP3", "application/octet-stream", "audio/mpeg"),
        ("track.m4a", "audio/x-m4a", "audio/mp4"),
        ("Voice Message 2026-11-27 10.00.00Z - 9.ogg", "audio/ogg", "audio/ogg"),
        ("note.opus", "audio/opus", "audio/ogg"),
    ])
    func streamTypeFollowsTheFileName(name: String, sent: String, expected: String) {
        let playable: Set = ["audio/flac", "audio/mpeg", "audio/mp4", "audio/ogg"]
        #expect(TelegramRangeServer.contentType(fileName: name, mimeType: sent, playable: playable) == expected)
        // Without AVFoundation's list it matches the engine's stream for other locations.
        #expect(TelegramRangeServer.contentType(fileName: name, mimeType: sent, playable: []) == expected)
    }

    @Test func streamTypeFallsBackToTheSendersThenOctetStream() {
        #expect(TelegramRangeServer.contentType(fileName: "clip.xyz", mimeType: "audio/x-special", playable: ["audio/x-special"]) == "audio/x-special")
        #expect(TelegramRangeServer.contentType(fileName: "clip.xyz", mimeType: "audio/x-special", playable: []) == "audio/x-special")
        #expect(TelegramRangeServer.contentType(fileName: "clip", mimeType: "", playable: []) == "application/octet-stream")
        #expect(TelegramRangeServer.contentType(fileName: "clip", mimeType: "bad\u{7}type", playable: []) == "application/octet-stream")
        // A sender's type AVFoundation plays beats a name AVFoundation doesn't.
        #expect(TelegramRangeServer.contentType(fileName: "a.webm", mimeType: "audio/mpeg", playable: ["audio/mpeg"]) == "audio/mpeg")
    }

    @Test func onlyAMissingTelegramItemReadsAsNotFound() {
        #expect(TelegramEngineAdapter.failure(TelegramError.mediaUnavailable).code == "notfound")
        #expect(TelegramEngineAdapter.failure(TelegramRangeServer.incompleteRead).code == "other")
        #expect(TelegramEngineAdapter.failure(TelegramError.network).code == "offline")
        #expect(TelegramEngineAdapter.failure(TelegramError.timeout).code == "timeout")
    }

    @Test func movedOrDeletedIsShownOnlyForNotFound() {
        let missing = PlaybackText.readMessage(code: "notfound")
        #expect(missing == "It may have been moved or deleted.")
        for code in ["other", "offline", "timeout", "auth", "denied", "unsupported", "flood-wait", "ambiguous", "protected"] {
            #expect(PlaybackText.readMessage(code: code) != missing, "\(code)")
        }
    }

    @Test func playbackFailuresKeepTheirCause() {
        let format = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.fileFormatNotRecognized.rawValue)
        #expect(PlaybackText.failure(for: format, streamCode: nil) == .unsupported)
        #expect(PlaybackText.failure(for: format, streamCode: "") == .unsupported)
        // A failed remote read explains a format error that follows it.
        #expect(PlaybackText.failure(for: format, streamCode: "offline") == .read(code: "offline"))
        #expect(PlaybackText.failure(for: EngineFailure(code: "notfound", message: "", data: nil), streamCode: nil) == .read(code: "notfound"))
        #expect(PlaybackText.failure(for: URLError(.notConnectedToInternet), streamCode: nil) == .read(code: "offline"))
        #expect(PlaybackText.failure(for: URLError(.networkConnectionLost), streamCode: nil) == .read(code: "offline"))
        #expect(PlaybackText.failure(for: URLError(.timedOut), streamCode: nil) == .read(code: "timeout"))
        let wrapped = NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)])
        #expect(PlaybackText.failure(for: wrapped, streamCode: nil) == .read(code: "offline"))
        #expect(PlaybackText.failure(for: NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError), streamCode: nil) == .read(code: "notfound"))
        // Anything unexplained is a generic read failure, never "moved or deleted".
        #expect(PlaybackText.failure(for: NSError(domain: AVFoundationErrorDomain, code: -11800), streamCode: nil) == .read(code: "other"))
        #expect(PlaybackText.failure(for: URLError(.badServerResponse), streamCode: nil) == .read(code: "other"))
    }
}

@MainActor
struct ViewerIdentityTests {
    private let folder = TelegramFolder(peer: TelegramPeer(kind: .user, id: 42, accessHash: 7))

    @Test(arguments: ["jpg", "mp3", "mov"])
    func openSecondEvenIfNamesCollideOrItHasLeftTheListing(ext: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel(isolatedRoot: root)
        let playback = PlaybackController(model: model)
        let viewer = ViewerCenter(model: model, playback: playback)
        defer { playback.close(); try? FileManager.default.removeItem(at: root) }
        let directory = try TelegramRoute.folder(folder).component()
        let items = try [Int32(2), 1].map { id in
            let route = TelegramRoute.media(TelegramMediaID(folder: folder, messageID: id))
            return EngineItem(name: "x - 2.\(ext)", path: try route.appending(to: directory), isDir: false, size: 8, hasSize: true)
        }
        for siblings in [items, [items[0]], []] {
            viewer.open(items[1], location: .local, directory: directory, siblings: siblings)
            let selected: FileRef
            if ext == "jpg" {
                let gallery = try #require(viewer.gallery)
                try #require(gallery.files.indices.contains(gallery.index))
                selected = gallery.files[gallery.index]
                #expect(gallery.files.count == (siblings.count == 2 ? 2 : 1))
            } else {
                selected = try #require(playback.current)
                #expect(playback.queue.count == (siblings.count == 2 ? 2 : 1))
            }
            #expect(try TelegramRoute.decode(selected.openPath)?.media?.messageID == 1)
        }
    }

    @Test func copyAndShareKeepTheMessageRouteAndIgnoreCancelledCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel(isolatedRoot: root)
        let id = UUID()
        model.connections = [Connection(id: id, name: "Fixture", service: .telegram, address: "", port: 0, user: "", share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
        let fixture = HeldPreview()
        let viewer = ViewerCenter(model: model, playback: PlaybackController(model: model), fetchRequest: fixture.call)
        defer { viewer.cancelFetch(); try? FileManager.default.removeItem(at: root) }
        let directory = try TelegramRoute.folder(folder).component()
        let route = TelegramRoute.media(TelegramMediaID(folder: folder, messageID: 7))
        let item = EngineItem(name: "same.pdf", path: try route.appending(to: directory), isDir: false, size: 4, hasSize: true)
        let file = FileRef(item, location: .connection(id), directory: directory)
        #expect(viewer.copyPlan(for: file)?.files.first?.path == item.path)
        viewer.share(file)
        await wait { fixture.waiting != nil }
        defer { fixture.resume() }
        try #require(fixture.waiting != nil)
        #expect(fixture.start?.srcPath == file.openPath)
        viewer.cancelFetch()
        #expect(viewer.fetching == nil)
        fixture.resume()
        await wait { fixture.finished && viewer.fetching == nil }
        #expect(fixture.finished)
        #expect(viewer.shareFile == nil)
        #expect(viewer.fetchError == nil)
    }

    @Test func sameNameTextReadsAndReopensTheTappedMessage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel(isolatedRoot: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        model.connections = [Connection(id: id, name: "Fixture", service: .telegram, address: "", port: 0, user: "", share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
        let directory = try TelegramRoute.folder(folder).component()
        var paths: [String] = []
        let viewer = ViewerCenter(model: model, playback: PlaybackController(model: model)) { request in
            #expect(request.op == "readText")
            let path = request.path ?? ""
            paths.append(path)
            let message = (try? TelegramRoute.decode(path)?.media?.messageID) ?? 0
            return EngineResponse(ok: true, data: EngineData(data: Data(String(message).utf8).base64EncodedString(), sha256: "fixture", writable: false))
        }
        for n in [Int32(2), 1] {
            let source = TelegramRoute.media(TelegramMediaID(folder: folder, messageID: n))
            let item = EngineItem(name: "note.txt", path: try source.appending(to: directory), isDir: false, size: 1, hasSize: true)
            viewer.open(item, location: .connection(id), directory: directory, siblings: [item])
            await wait { viewer.editorSession?.phase == .ready }
            #expect(try paths.last == source.component())
            #expect(viewer.editorSession?.loaded?.text == String(n))
            #expect(viewer.editorSession?.id.name == "note.txt")
            #expect(viewer.editorSession?.readOnly == true)
            let file = try #require(viewer.editorSession?.id.file)
            #expect(try file.openPath == source.component())
            #expect(viewer.copyPlan(for: file)?.files.first?.path == item.path)
            #expect(EditorRoute.file(for: item, location: file.location, directory: directory)?.id == viewer.editorSession?.id)
        }
        #expect(paths.count == 2)
    }

    @Test(arguments: ["failure", "success", "lateStart", "switch"])
    func onlyTheCurrentRequestCanPublish(order: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel(isolatedRoot: root)
        let id = UUID()
        model.connections = [Connection(id: id, name: "Fixture", service: .telegram, address: "", port: 0, user: "", share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
        let directory = try TelegramRoute.folder(folder).component()
        func file(_ n: Int32, _ name: String) throws -> FileRef {
            FileRef(location: .connection(id), directory: directory, name: name, size: 5,
                    handle: try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: n)).component())
        }
        let older = HeldPreview(), latest = HeldPreview()
        older.holdStart = order == "lateStart"
        older.fail = order == "failure"
        let viewer = ViewerCenter(model: model, playback: PlaybackController(model: model)) { request in
            try await (request.dstPath == "A.pdf" || request.id == "A.pdf" ? older : latest).call(request)
        }
        defer { viewer.cancelFetch(); older.resume(); latest.resume(); try? FileManager.default.removeItem(at: root) }
        viewer.openDocument(try file(7, "A.pdf"))
        await wait { older.waiting != nil }
        try #require(older.waiting != nil)
        if order == "switch" {
            viewer.chooseLocation(.local) { _ in }
            older.resume()
            await wait { older.finished && older.cancelled }
            #expect(viewer.fetching == nil)
        } else {
            viewer.share(try file(8, "B.pdf"))
            await wait { latest.waiting != nil }
            try #require(latest.waiting != nil)
            if order == "success" {
                latest.resume()
                await wait { viewer.shareFile != nil }
                older.resume()
                await wait { older.finished && older.cancelled }
            } else {
                older.resume()
                await wait { older.cancelled && (older.holdStart || older.finished) }
                #expect(viewer.fetching?.name == "B.pdf")
                latest.resume()
                await wait { viewer.shareFile != nil }
            }
            #expect(viewer.shareFile?.url.lastPathComponent == "B.pdf")
            #expect(!latest.cancelled)
        }
        #expect(older.cancelled)
        #expect(viewer.quickLookURL == nil)
        #expect(viewer.problem == nil)
        #expect(viewer.fetchError == nil)
        #expect(viewer.fetching == nil)
    }

    private func wait(_ check: () -> Bool) async {
        for _ in 0..<200 where !check() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @MainActor private final class HeldPreview {
        var start: EngineRequest?
        var waiting: CheckedContinuation<Void, Never>?
        var finished = false
        var fail = false
        var holdStart = false
        var cancelled = false
        func resume() { waiting?.resume(); waiting = nil }
        func call(_ request: EngineRequest) async throws -> EngineResponse {
            if request.op == "transferStart" {
                start = request
                if holdStart { await withCheckedContinuation { waiting = $0 } }
                return EngineResponse(ok: true, data: EngineData(id: request.dstPath))
            }
            if request.op == "transferStatus" {
                await withCheckedContinuation { waiting = $0 }
                finished = true
                if fail { throw EngineFailure(code: "offline", message: "", data: nil) }
                return EngineResponse(ok: true, data: EngineData(state: "completed"))
            }
            if request.op == "transferCancel" { cancelled = true }
            return EngineResponse(ok: true)
        }
    }
}
