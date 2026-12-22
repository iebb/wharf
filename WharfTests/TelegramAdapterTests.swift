import Foundation
import Testing
import WharfTelegram
@testable import Wharf

struct TelegramAdapterTests {
    @Test func byteRangesAreInclusiveAndClamped() throws {
        #expect(try TelegramHTTPRange.parse(nil, size: 100) == nil)
        #expect(try TelegramHTTPRange.parse("bytes=0-0", size: 100) == TelegramHTTPRange(start: 0, end: 0))
        #expect(try TelegramHTTPRange.parse("bytes=90-999", size: 100) == TelegramHTTPRange(start: 90, end: 99))
        #expect(try TelegramHTTPRange.parse("bytes=90-", size: 100) == TelegramHTTPRange(start: 90, end: 99))
        #expect(try TelegramHTTPRange.parse("bytes=-10", size: 100) == TelegramHTTPRange(start: 90, end: 99))
        #expect(try TelegramHTTPRange.parse("bytes=-200", size: 100) == TelegramHTTPRange(start: 0, end: 99))
        #expect(try TelegramHTTPRange.parse("bytes=0-9223372036854775807", size: Int64.max)?.length == Int64.max)
    }

    @Test(arguments: ["bytes=", "bytes=-0", "bytes=10-9", "bytes=100-", "bytes=0-1,3-4", "bytes=+1-2", "bytes=0--1", "items=0-1", "bytes=9223372036854775808-", "bytes=0-9223372036854775808"])
    func rejectsMalformedAndUnsatisfiableRanges(_ range: String) {
        #expect(throws: TelegramHTTPRange.InvalidRange.self) { try TelegramHTTPRange.parse(range, size: 100) }
    }

    @Test func zeroAndUnknownSizeCannotHaveRanges() {
        #expect(throws: TelegramHTTPRange.InvalidRange.self) { try TelegramHTTPRange.parse("bytes=0-", size: 0) }
        #expect(throws: TelegramHTTPRange.InvalidRange.self) { try TelegramHTTPRange.parse("bytes=0-", size: -1) }
    }

    @Test func readsCannotEscapeFileOrAllocateUnboundedBuffers() {
        #expect(TelegramRangeServer.validRead(offset: 99, length: 1, size: 100))
        #expect(!TelegramRangeServer.validRead(offset: 99, length: 2, size: 100))
        #expect(!TelegramRangeServer.validRead(offset: -1, length: 1, size: 100))
        #expect(!TelegramRangeServer.validRead(offset: 0, length: 0, size: 100))
        #expect(!TelegramRangeServer.validRead(offset: Int64.max, length: 1, size: Int64.max))
        #expect(!TelegramRangeServer.validRead(offset: 0, length: Int.max, size: Int64.max))
        #expect(!TelegramRangeServer.validRead(offset: 0, length: 1, size: -1))
    }

    @Test func loopbackLiteralAndExactTokenAreRequired() {
        let token = "random_session_token"
        #expect(TelegramRangeServer.authorized(host: "127.0.0.1:1234", target: "/\(token)/clip.mp4", port: 1234, token: token))
        #expect(!TelegramRangeServer.authorized(host: "localhost:1234", target: "/\(token)/clip.mp4", port: 1234, token: token))
        #expect(!TelegramRangeServer.authorized(host: "attacker.invalid:1234", target: "/\(token)/clip.mp4", port: 1234, token: token))
        #expect(!TelegramRangeServer.authorized(host: "127.0.0.1:4321", target: "/\(token)/clip.mp4", port: 1234, token: token))
        #expect(!TelegramRangeServer.authorized(host: "127.0.0.1:1234", target: "/wrong_session_token/clip.mp4", port: 1234, token: token))
        #expect(!TelegramRangeServer.authorized(host: "127.0.0.1:1234", target: "http://127.0.0.1:1234/\(token)/clip.mp4", port: 1234, token: token))
        #expect(!TelegramRangeServer.authorized(host: "127.0.0.1:1234", target: "/\(token)/extra/clip.mp4", port: 1234, token: token))
    }

    @Test func duplicateNamesStillHaveDifferentStableRoutes() throws {
        let folder = TelegramFolder(peer: TelegramPeer(kind: .channel, id: 7, accessHash: 8), topicID: 9)
        let first = TelegramMediaID(folder: folder, messageID: 10)
        let second = TelegramMediaID(folder: folder, messageID: 11)
        let root = try TelegramRoute.folder(folder).component()
        let path = try TelegramRoute.media(first).appending(to: root)
        #expect(try TelegramRoute.decode(path)?.media == first)
        #expect(try TelegramRoute.media(first).component() != TelegramRoute.media(second).component())
        #expect(try TelegramRoute.media(first).component() == TelegramRoute.media(first).component())
        #expect(try TelegramRoute.decode("") == nil)
        #expect(throws: (any Error).self) { try TelegramRoute.decode("display name.mp4") }
    }

    @Test func sameMessageEditsKeepDistinctViewerAndTransferHandles() throws {
        let folder = TelegramFolder(peer: TelegramPeer(kind: .user, id: 7))
        let directory = try TelegramRoute.folder(folder).component()
        let location = LocationRef.connection(UUID())
        let files = try ["photo:1", "photo:2", "document:1"].map { attachment in
            let media = TelegramMediaID(folder: folder, messageID: 10, attachment: attachment)
            let item = EngineItem(name: "same.jpg", path: try TelegramRoute.media(media).appending(to: directory),
                                  isDir: false, size: 100, hasSize: true)
            let file = FileRef(item, location: location, directory: directory)
            #expect(try TelegramRoute.decode(file.openPath)?.media == media)
            #expect(file.telegramSource == item.path)
            return file
        }
        #expect(Set(files.map(\.openPath)).count == files.count)
    }

    @Test(arguments: ["tg1-clip (2).mp4", "Archive/tg1-clip.mp4", "tg1-clip%20raw.mp4", ""])
    func copyKeepsExplicitDestinationPath(_ path: String) {
        #expect(TelegramEngineAdapter.copyDestinationPath(path, originalName: "clip.mp4") == path)
    }

    @Test func copyFallsBackToOriginalNameOnlyWithoutDestinationPath() {
        #expect(TelegramEngineAdapter.copyDestinationPath(nil, originalName: "clip.mp4") == "clip.mp4")
    }

    @Test func listingAudioProjectionDoesNotRenameOrReaddressTheFile() throws {
        let folder = TelegramFolder(peer: TelegramPeer(kind: .channel, id: 7, accessHash: 8), topicID: 9)
        let id = TelegramMediaID(folder: folder, messageID: 10, attachment: "document:10")
        let root = try TelegramRoute.folder(folder).component()
        let media = TelegramMediaItem(id: id, kind: .audio, fileName: "Take 03.flac", originalName: "Take 03.flac",
                                     size: 6_255_418, mimeType: "audio/flac", date: Date(timeIntervalSince1970: 0),
                                     duration: 132, hasThumbnail: true, isProtected: true,
                                     audio: TelegramAudioMetadata(title: "Invented Title", artist: "Invented Artist", artworkKey: "fixture-cover"))
        let projected = try TelegramEngineAdapter.engineItem(media, root: root)
        #expect(projected.name == media.fileName)
        #expect(projected.id == projected.path)
        #expect(projected.size == media.size && projected.hasSize)
        #expect(projected.modTime == "1970-01-01T00:00:00Z")
        #expect(try TelegramRoute.decode(projected.path)?.media == id)
        #expect(projected.audio == nil) // An unowned tag is not a current rendition.
        let login = TelegramBrowseSession(connection: UUID(), account: "42", generation: 3)
        #expect(throws: CancellationError.self) { try TelegramEngineAdapter.engineItem(media, root: root, session: login) }
        var tagged = projected
        tagged.audio = EngineAudioMetadata(title: "Invented Title", artist: "Invented Artist", duration: 132,
                                            artworkKey: "fixture-cover", revisionKey: "fixture-revision")
        let bytes = try JSONEncoder().encode(EngineData(items: [tagged], openedAudio: tagged.audio))
        let decoded = try JSONDecoder().decode(EngineData.self, from: bytes)
        #expect(decoded.items == [projected])
        #expect(decoded.openedAudio == nil)
        let request = EngineRequest(op: "streamOpen", telegramBrowseSession: login, expectedAudio: tagged.audio)
        let encoded = try JSONEncoder().encode(request)
        #expect(String(decoding: encoded, as: UTF8.self) == #"{"op":"streamOpen"}"#)
        var document = media
        document.kind = .document
        document.audio = TelegramAudioMetadata(artworkKey: "inline", revisionKey: "sample")
        // A supported file must have the same verifiable token as attributed audio.
        #expect(throws: CancellationError.self) { try TelegramEngineAdapter.engineItem(document, root: root, session: login) }
        document.fileName = "Notes.txt"
        #expect(try TelegramEngineAdapter.engineItem(document, root: root, session: login).audio == nil)
        var voice = media
        voice.kind = .voice
        #expect(try TelegramEngineAdapter.engineItem(voice, root: root).audio == nil)
        let oldListing = Data(#"{"name":"Old.flac","path":"Old.flac","isDir":false,"size":42,"hasSize":true}"#.utf8)
        let old = try JSONDecoder().decode(EngineItem.self, from: oldListing)
        #expect(old.audio == nil)
        #expect(try JSONDecoder().decode(EngineItem.self, from: JSONEncoder().encode(old)) == old)
    }

    @Test func onlyNativeRequestsAreIntercepted() {
        #expect(TelegramEngineAdapter.handles(EngineRequest(op: "list", spec: EngineSpec(kind: "telegram"))))
        #expect(TelegramEngineAdapter.handles(EngineRequest(op: "transferStart", dst: EngineSpec(kind: "telegram"))))
        #expect(TelegramEngineAdapter.handles(EngineRequest(op: "streamClose", id: "telegram-stream-test")))
        #expect(!TelegramEngineAdapter.handles(EngineRequest(op: "list", spec: EngineSpec(kind: "local"))))
        #expect(!TelegramEngineAdapter.handles(EngineRequest(op: "transferStatus", id: "ff0055")))
    }

    @Test func errorsNeverForwardRawProtocolOrNetworkText() {
        let marker = "private-wire-detail"
        let protocolFailure = TelegramEngineAdapter.failure(TelegramError.telegram(marker))
        let networkFailure = TelegramEngineAdapter.failure(NSError(domain: marker, code: 42, userInfo: [NSLocalizedDescriptionKey: marker]))
        #expect(!protocolFailure.message.contains(marker))
        #expect(!networkFailure.message.contains(marker))
        #expect(TelegramEngineAdapter.failure(TelegramError.protectedContent).code == "protected")
        #expect(TelegramEngineAdapter.failure(TelegramError.sendUnconfirmed).code == "send-unconfirmed")
    }

    @Test func uploadFailuresReportUnconfirmedOnlyAfterDispatch() {
        #expect(TelegramEngineAdapter.failure(TelegramUploadFailure.notDispatched(.network)).code == "offline")
        #expect(TelegramEngineAdapter.failure(TelegramUploadFailure.notDispatched(.fileTooLarge)).code == "too-large")
        #expect(TelegramEngineAdapter.failure(TelegramUploadFailure.cancelledBeforeDispatch).code == "canceled")
        #expect(TelegramEngineAdapter.failure(TelegramUploadFailure.rejected(.sendMediaForbidden)).code == "denied")
        #expect(TelegramEngineAdapter.failure(TelegramUploadFailure.rejected(.floodWait(seconds: 30))).code == "flood-wait")
        let unconfirmed = TelegramEngineAdapter.failure(TelegramUploadFailure.unconfirmed)
        #expect(unconfirmed.code == "send-unconfirmed")
        #expect(unconfirmed.message == TelegramError.sendUnconfirmed.localizedDescription)
    }

    @Test func registryRefusesServicesWhileSigningOut() async {
        let id = UUID()
        let registry = TelegramProviderRegistry.shared
        await registry.beginClosing(id)
        await #expect(throws: TelegramError.notSignedIn) { _ = try await registry.service(for: id) }
        await registry.endClosing(id)
        #expect(await !registry.isClosing(id.uuidString))
        await registry.remove(for: id)
    }
    @Test func noResendNotePointsToTheAppOnlyForAppCodes() {
        #expect(TelegramSignInText.noResendNote(delivery: .app)
            == ["Telegram can't send this code another way.", "Open Telegram on a device where you're signed in to find it."])
        #expect(TelegramSignInText.noResendNote(delivery: .sms) == ["Telegram can't send this code another way."])
    }
}
