import Foundation
import MTProtoClientKit
import TelegramAPI
import Testing
import TLCoding
@testable import WharfTelegram

private actor ExportProbe: TLClientTransport {
    enum Change: CaseIterable, Sendable { case none, omittedPeer, protectedPeer, protectedMessage, edit, expiredThenProtected }
    let change: Change
    let original: TL.Message
    private(set) var peers = 0
    private(set) var files = 0

    init(_ change: Change, message: TL.Message) { self.change = change; original = message }

    func send(_ requestBody: Data) async throws -> Data {
        let method = requestBody.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        switch UInt32(littleEndian: method) {
        case 0xe470bcfd: // messages.getPeerDialogs
            peers += 1
            let blocked = change == .protectedPeer || (change == .expiredThenProtected && files == 1)
            let group = TL.Chat(noforwards: blocked, id: 7, title: "Fixture", photo: .chatPhotoEmpty(TL.ChatPhotoEmpty()),
                                participantsCount: 2, date: 1, version: 1)
            let state = TL.Updates.State(pts: 0, qts: 0, date: 0, seq: 0, unreadCount: 0)
            return try TL.Messages.PeerDialogs(dialogs: [], messages: [], chats: change == .omittedPeer ? [] : [.chat(group)],
                                               users: [], state: state).tlSerialized()
        case 0x63c66506: // messages.getMessages
            var message = original
            if change == .protectedMessage { message.noforwards = true }
            if change == .edit { message.editDate = 200 }
            return try TL.Messages.Messages(messages: [.message(message)], topics: [], chats: [], users: []).tlSerialized()
        case 0xbe5335be: // upload.getFile
            files += 1
            if change == .expiredThenProtected { throw MTProtoRPCError(code: 400, message: "FILE_REFERENCE_EXPIRED") }
            return try TL.Upload.File(type: .fileUnknown(TL.Storage.FileUnknown()), mtime: 0, bytes: Data(repeating: 8, count: 1234)).tlSerialized()
        default:
            Issue.record("Unexpected Telegram method")
            throw TelegramError.network
        }
    }
}

private extension TelegramService {
    func installExportProbe(_ probe: ExportProbe, peer: TelegramPeer) {
        let fixture = Connection(api: TLClient(transport: probe), disconnect: {})
        connections[state.primaryDC] = fixture
        connections[2] = fixture
        authorized.insert(2)
        // A formerly allowed chat must not grant permission on a partial reply.
        store(TelegramChat(peer: peer, kind: .group, title: "Fixture", isArchived: false, isForum: false, isProtected: false, canSendMedia: true))
    }
}

@Suite private struct MusicExportTests {
    @Test(arguments: ExportProbe.Change.allCases)
    func checksPermissionsEvenWhenAFileReferenceExpires(_ change: ExportProbe.Change) async throws {
        let service = SessionBoundaryTests().service()
        await service.testMusicOwner(42)
        let folder = TelegramFolder(peer: CoreTests().peer)
        let message = CoreTests().document([.documentAttributeAudio(TL.DocumentAttributeAudio(duration: 6))])
        let reference = try #require(TelegramService.mapMedia(message, folder: folder, protected: false))
        let track = await service.remember(reference)
        let token = try #require(track.audio?.rendition)
        let probe = ExportProbe(change, message: message)
        await service.installExportProbe(probe, peer: folder.peer)
        let body = try? await service.read(track.id, offset: 0, length: 1234, purpose: .export, expectedAccountID: 42,
                                           expectedAudioRevision: token.revision, rendition: token)
        if change == .none {
            #expect(body == Data(repeating: 8, count: 1234))
            let final = try await service.musicExportItem(track.id, expectedAccountID: 42, expectedAudioRevision: token.revision, renditionID: token.id)
            #expect(final.audio?.rendition === token)
            var commits = 0
            try token.commitExportIfCurrent { commits += 1 }
            await service.testMusicOwner(42, advance: true)
            #expect(throws: CancellationError.self) { try token.commitExportIfCurrent { commits += 1 } }
            #expect(commits == 1)
            let stale = try? await service.musicExportItem(track.id, expectedAccountID: 42, expectedAudioRevision: token.revision, renditionID: token.id)
            #expect(stale == nil)
        } else { #expect(body == nil) }
        let files = await probe.files
        let peers = await probe.peers
        #expect(files == (change == .none || change == .expiredThenProtected ? 1 : 0))
        #expect(peers == (change == .none || change == .expiredThenProtected ? 2 : 1))
    }

    @Test func unknownPermissionIsNotEvidenceOfProtection() throws {
        let peer = CoreTests().peer
        #expect(throws: TelegramError.mediaUnavailable) {
            try TelegramService.checkMusicExportPeer(peer, chats: [], users: [])
        }
        let group = TL.Chat(noforwards: true, id: peer.id, title: "Fixture", photo: .chatPhotoEmpty(TL.ChatPhotoEmpty()),
                            participantsCount: 2, date: 1, version: 1)
        #expect(throws: TelegramError.protectedContent) {
            try TelegramService.checkMusicExportPeer(peer, chats: [.chat(group)], users: [])
        }
    }

    @Test func projectionIntoTheRequestedTopicIsNotProofOfMembership() async throws {
        let service = SessionBoundaryTests().service()
        let folder = TelegramFolder(peer: CoreTests().peer, topicID: 12)
        let id = TelegramMediaID(folder: folder, messageID: 42, attachment: "document:3")
        var message = CoreTests().document([.documentAttributeAudio(TL.DocumentAttributeAudio(duration: 8))])
        let missing = try? await service.refreshedReference(id, from: [.message(message)], musicExport: true)
        #expect(missing == nil)
        message.replyTo = .messageReplyHeader(TL.MessageReplyHeader(forumTopic: true, replyToMsgId: 12, replyToTopId: 13))
        let wrong = try? await service.refreshedReference(id, from: [.message(message)], musicExport: true)
        #expect(wrong == nil)
        message.replyTo = .messageReplyHeader(TL.MessageReplyHeader(forumTopic: true, replyToMsgId: 31, replyToTopId: 12))
        let matching = try await service.refreshedReference(id, from: [.message(message)], musicExport: true)
        #expect(matching.item.id == id)
    }
}
