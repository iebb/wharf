import Foundation
import WharfTelegram
import XCTest
@testable import Wharf

final class CopyDestinationTests: XCTestCase {
    func testDestinationHeadingIsNotRepeatedInParentLinks() {
        let device = "On My iPhone"
        let top = CopyDestinationPath(location: device, directory: "")
        XCTAssertEqual(top.current.name, device)
        XCTAssertTrue(top.parents.isEmpty)

        let folder = CopyDestinationPath(location: device, directory: "Playlist")
        XCTAssertEqual(folder.current.name, "Playlist")
        XCTAssertEqual(folder.parents, [top.current])

        // Display names need not be unique, and the place label is not a path component.
        let nested = CopyDestinationPath(location: "Studio / NAS", directory: "Mixes/Live Sets/Mixes")
        XCTAssertEqual(nested.parents.map(\.name), ["Studio / NAS", "Mixes", "Live Sets"])
        XCTAssertEqual(nested.parents.map(\.directory), ["", "Mixes", "Mixes/Live Sets"])
        XCTAssertEqual(nested.current.name, "Mixes")
    }

    func testCopyPresentationDoesNotReplaceOtherTransferKinds() {
        let name = "Lanterns on the water — extended evening mix.flac"
        var copy = TransferPlan(action: "copy", name: name, source: .local, sourceDirectory: "Music")
        XCTAssertTrue(copy.usesCopyDestination(sending: false))
        XCTAssertFalse(copy.usesCopyDestination(sending: true))
        copy.additionalNames = ["Notes.txt"]
        XCTAssertTrue(copy.usesCopyDestination(sending: false))
        XCTAssertEqual(copy.files.map(\.name), [name, "Notes.txt"])
        copy.intent = .download
        XCTAssertFalse(copy.usesCopyDestination(sending: false))
        let pdf = TransferPlan(action: "copy", name: "Report", source: .connection(UUID()), sourceDirectory: "", googleDrivePDF: true)
        XCTAssertFalse(pdf.usesCopyDestination(sending: false))
        let move = TransferPlan(action: "move", name: name, source: .local, sourceDirectory: "Music")
        XCTAssertFalse(move.usesCopyDestination(sending: false))
    }

    @MainActor
    func testOnlyFreshSingleCopyOfTheVerifiedLocalFileOffersPlaylist() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let file = FileRef(location: .local, directory: "", name: "Tide.flac", size: 32)
        let url = model.localRoot.appending(path: file.name)
        try Data(repeating: 1, count: 32).write(to: url)
        let version = try XCTUnwrap(HistoryFile.version(file, root: model.localRoot))
        let track = try XCTUnwrap(LocalPlaylistTrack(id: file.id, local: file, version: version, title: nil, artist: nil))
        var copy = TransferPlan(action: "copy", name: file.name, source: .local, sourceDirectory: "")
        XCTAssertNil(copy.copyPlaylistTrack(in: model, sending: false))
        copy.playlistTrack = track
        XCTAssertEqual(copy.copyPlaylistTrack(in: model, sending: false)?.id, track.id)
        XCTAssertNil(copy.copyPlaylistTrack(in: model, sending: true))
        let other = TransferPlan(action: "copy", name: file.name, source: .local, sourceDirectory: "Other", playlistTrack: track)
        XCTAssertNil(other.copyPlaylistTrack(in: model, sending: false))
        var redirected = copy
        redirected.sourcePaths[file.name] = "Other/\(file.name)"
        XCTAssertNil(redirected.copyPlaylistTrack(in: model, sending: false))
        let document = TransferPlan(action: "copy", name: "Notes.pdf", source: .local, sourceDirectory: "", playlistTrack: track)
        XCTAssertNil(document.copyPlaylistTrack(in: model, sending: false))
        var batch = copy
        batch.additionalNames = ["Another.flac"]
        XCTAssertNil(batch.copyPlaylistTrack(in: model, sending: false))
        var retry = copy
        retry.retryName = "Tide 2.flac"
        XCTAssertEqual(retry.files.first?.suggestedName, "Tide 2.flac")
        XCTAssertNil(retry.copyPlaylistTrack(in: model, sending: false))
        try Data(repeating: 2, count: 32).write(to: url, options: .atomic)
        XCTAssertNil(copy.copyPlaylistTrack(in: model, sending: false))
        XCTAssertTrue(model.transfers.isEmpty)
    }

    @MainActor
    func testTelegramShortcutRequiresTheSameAttachmentAndUnprotectedChat() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let id = UUID()
        model.connections = [Connection(id: id, name: "Fixture", service: .telegram, address: "", port: nil,
                                        user: "71050007", share: "", startFolder: "", guest: false,
                                        usesPrivateKey: false, hostKey: "", fingerprint: "")]
        let location = LocationRef.connection(id)
        let login = try XCTUnwrap(model.telegramBrowseSession(location))
        let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 17))
        let key = TelegramCache.key(id, TelegramCache.peerKey(folder.peer))
        model.telegramCache.chats[key] = TelegramChat(peer: folder.peer, kind: .group, title: "Studio", isArchived: false,
                                                      isForum: false, isProtected: false, canSendMedia: false)
        let directory = try TelegramRoute.folder(folder).component()
        let handle = try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: 14, attachment: "document:304")).component()
        let binding = TelegramMusicBinding(session: login, directory: directory, handle: handle,
                                           revision: "original", token: UUID(), isCurrent: { true })
        let audio = EngineAudioMetadata(title: nil, artist: nil, duration: nil, artworkKey: nil,
                                        revisionKey: binding.revision, binding: binding, allowsPlaylist: true)
        let file = FileRef(location: location, directory: directory, name: "Tide.flac", size: 32, handle: handle, audio: audio)
        let track = try XCTUnwrap(model.localPlaylists.track(for: file))
        let copy = TransferPlan(action: "copy", name: file.name, source: location, sourceDirectory: directory,
                                sourcePaths: [file.name: try XCTUnwrap(file.telegramSource)], playlistTrack: track)
        XCTAssertEqual(copy.copyPlaylistTrack(in: model, sending: false)?.id, track.id)
        var other = copy
        other.sourcePaths[file.name] = try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: 15,
                                                                               attachment: "document:305")).appending(to: directory)
        XCTAssertNil(other.copyPlaylistTrack(in: model, sending: false))
        model.telegramCache.chats[key]?.isProtected = true
        XCTAssertNil(copy.copyPlaylistTrack(in: model, sending: false))
        XCTAssertTrue(model.transfers.isEmpty)
    }
}
