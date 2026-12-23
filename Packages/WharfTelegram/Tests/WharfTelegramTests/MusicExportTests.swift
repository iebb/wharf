import Foundation
import MTProtoClientKit
import Synchronization
import TelegramAPI
import Testing
import TLCoding
@testable import WharfTelegram

private final class Restrictions: Sendable {
    private let recorded = Mutex([TelegramService.ContentRestriction]())
    var events: [TelegramService.ContentRestriction] { recorded.withLock { $0 } }

    func observe(_ connection: String) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: TelegramService.ContentRestriction.notification,
                                               object: nil, queue: nil) { [self] note in
            guard let event = note.object as? TelegramService.ContentRestriction, event.connection.uuidString == connection else { return }
            recorded.withLock { $0.append(event) }
        }
    }
}

private actor ExportProbe: TLClientTransport {
    enum Change: CaseIterable, Sendable { case none, omittedPeer, protectedPeer, protectedMessage, edit, expiredThenProtected, fileRefused }
    let change: Change
    let original: TL.Message
    private(set) var peers = 0
    private(set) var files = 0

    let beforeReply: (@Sendable () async -> Void)?

    init(_ change: Change, message: TL.Message, beforeReply: (@Sendable () async -> Void)? = nil) {
        self.change = change; original = message; self.beforeReply = beforeReply
    }

    func send(_ requestBody: Data) async throws -> Data {
        await beforeReply?()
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
            if change == .fileRefused { throw MTProtoRPCError(code: 400, message: "CHAT_FORWARDS_RESTRICTED") }
            if change == .expiredThenProtected { throw MTProtoRPCError(code: 400, message: "FILE_REFERENCE_EXPIRED") }
            return try TL.Upload.File(type: .fileUnknown(TL.Storage.FileUnknown()), mtime: 0, bytes: Data(repeating: 8, count: 1234)).tlSerialized()
        default:
            Issue.record("Unexpected Telegram method")
            throw TelegramError.network
        }
    }
}

private extension TelegramService {
    var fixtureConnectionID: String { keychain.config.connectionID }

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
        var neighbor = reference
        neighbor.item.id.messageID += 1
        let sibling = await service.remember(neighbor)
        let log = Restrictions()
        let observer = log.observe(await service.fixtureConnectionID)
        defer { NotificationCenter.default.removeObserver(observer) }
        let probe = ExportProbe(change, message: message)
        await service.installExportProbe(probe, peer: folder.peer)
        let body = try? await service.read(track.id, offset: 0, length: 1234, purpose: .export, expectedAccountID: 42,
                                           expectedAudioRevision: token.revision, rendition: token)
        let peerLoss = change == .protectedPeer || change == .expiredThenProtected
        #expect(sibling.audio?.rendition?.isCurrent == !peerLoss)
        #expect(token.isCurrent == (change == .none || change == .omittedPeer))
        if peerLoss || change == .protectedMessage || change == .fileRefused {
            #expect(log.events.count == 1)
            let event = try #require(log.events.first)
            #expect(event.peerKind == folder.peer.kind && event.peerID == folder.peer.id && event.owner == 42)
            #expect(event.messageID == (peerLoss ? nil : track.id.messageID))
            #expect(await service.isCurrent(event))
            await service.testMusicOwner(42, advance: true)
            #expect(await service.isCurrent(event) == false)
        } else { #expect(log.events.isEmpty) }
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
        #expect(files == (change == .none || change == .expiredThenProtected || change == .fileRefused ? 1 : 0))
        #expect(peers == (change == .none || change == .expiredThenProtected ? 2 : 1))
    }

    enum Login: CaseIterable, Sendable { case current, switched, relinked }

    @Test(arguments: [ExportProbe.Change.protectedPeer, .protectedMessage, .none], Login.allCases)
    func cancelledReplyRetiresOnlyCurrentLoginExports(_ change: ExportProbe.Change, _ login: Login) async throws {
        let service = SessionBoundaryTests().service()
        await service.testMusicOwner(42)
        let peer = CoreTests().peer
        let message = CoreTests().document([.documentAttributeAudio(TL.DocumentAttributeAudio(duration: 6))])
        let reference = try #require(TelegramService.mapMedia(message, folder: TelegramFolder(peer: peer), protected: false))
        let song = await service.remember(reference)
        let log = Restrictions()
        let observer = log.observe(await service.fixtureConnectionID)
        defer { NotificationCenter.default.removeObserver(observer) }
        let probe = ExportProbe(change, message: message) { [weak service] in
            if login != .current {
                await service?.testMusicOwner(login == .switched ? 43 : 42, advance: login == .relinked)
                _ = await service?.remember(reference)
            }
            withUnsafeCurrentTask { $0?.cancel() }
        }
        await service.installExportProbe(probe, peer: peer)
        let task = Task {
            if change == .protectedPeer { _ = try await service.chat(peer) }
            else { _ = try await service.item(song.id, expectedAccountID: 42) }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        let cached = await service.mediaCache[song.id]?.item
        let chat = await service.chatCache[peer.key]
        #expect(cached?.isProtected == false && chat?.isProtected != true)
        if login == .current && change != .none {
            #expect(log.events.count == 1 && song.audio?.rendition?.isCurrent == false)
            let event = try #require(log.events.first)
            #expect(event.owner == 42 && event.messageID == (change == .protectedPeer ? nil : song.id.messageID))
        } else {
            #expect(log.events.isEmpty && cached?.audio?.rendition?.isCurrent == true)
            if login == .current { #expect(cached?.audio?.rendition === song.audio?.rendition) }
        }
    }

    @Test func ordinaryOpenWithdrawsOldCopiesButKeepsProtectedPreviewAndAllowsANewListing() async throws {
        let service = SessionBoundaryTests().service()
        await service.testMusicOwner(42)
        let folder = TelegramFolder(peer: CoreTests().peer)
        let message = CoreTests().document([.documentAttributeAudio(TL.DocumentAttributeAudio(duration: 6))])
        let reference = try #require(TelegramService.mapMedia(message, folder: folder, protected: false))
        let original = await service.remember(reference)
        let log = Restrictions()
        let observer = log.observe(await service.fixtureConnectionID)
        defer { NotificationCenter.default.removeObserver(observer) }
        let probe = ExportProbe(.protectedMessage, message: message)
        await service.installExportProbe(probe, peer: folder.peer)
        let opened = try await service.item(original.id, expectedAccountID: 42)
        #expect(opened.isProtected && original.audio?.rendition?.isCurrent == false)
        #expect(log.events.count == 1 && log.events.first?.messageID == original.id.messageID)
        let preview = try #require(opened.audio?.rendition)
        let rotated = try await service.item(original.id, expectedAccountID: 42)
        #expect(rotated.audio?.rendition === preview && preview.isCurrent)
        #expect(throws: CancellationError.self) { try preview.commitExportIfCurrent {} }
        let bytes = try await service.read(opened.id, offset: 0, length: 8, purpose: .preview,
                                           expectedAccountID: 42, expectedAudioRevision: preview.revision, rendition: preview)
        #expect(bytes == Data(repeating: 8, count: 8))
        #expect(await probe.peers == 0)
        await service.installExportProbe(ExportProbe(.none, message: message), peer: folder.peer)
        let allowed = try await service.item(original.id, expectedAccountID: 42)
        let token = try #require(allowed.audio?.rendition)
        #expect(!allowed.isProtected && !preview.isCurrent && token.isCurrent)
        // A later peer-wide change on the final check must fence that exact lease.
        await service.installExportProbe(ExportProbe(.protectedPeer, message: message), peer: folder.peer)
        await #expect(throws: TelegramError.protectedContent) {
            _ = try await service.musicExportItem(allowed.id, expectedAccountID: 42, expectedAudioRevision: token.revision,
                                                  renditionID: token.id)
        }
        #expect(log.events.count == 3 && log.events.last?.messageID == nil)
        #expect(throws: CancellationError.self) { try token.commitExportIfCurrent {} }
    }

    @Test func onlyFullChannelProtectionFencesItsOwnLeases() async throws {
        let service = SessionBoundaryTests().service()
        await service.testMusicOwner(42)
        let peer = TelegramPeer(kind: .channel, id: 7)
        let message = CoreTests().document([.documentAttributeAudio(TL.DocumentAttributeAudio(duration: 6))])
        var reference = try #require(TelegramService.mapMedia(message, folder: TelegramFolder(peer: peer), protected: false))
        let song = await service.remember(reference)
        reference.item.id.folder.peer = CoreTests().peer
        let other = await service.remember(reference)
        let log = Restrictions()
        let observer = log.observe(await service.fixtureConnectionID)
        defer { NotificationCenter.default.removeObserver(observer) }
        var channel = TL.Channel(min: true, noforwards: true, id: peer.id, accessHash: 987, title: "Fixture",
                                 photo: .chatPhotoEmpty(TL.ChatPhotoEmpty()), date: 1)
        await service.cachePeers(chats: [.channel(channel)], users: [])
        #expect(log.events.isEmpty && song.audio?.rendition?.isCurrent == true)
        channel.min = false
        await service.cachePeers(chats: [.channel(channel)], users: [])
        #expect(song.audio?.rendition?.isCurrent == false && other.audio?.rendition?.isCurrent == true)
        let event = try #require(log.events.first)
        #expect(event.peerKind == .channel && event.peerID == peer.id && event.messageID == nil)
        let replacement = SessionBoundaryTests().service()
        await replacement.testMusicOwner(42)
        #expect(await replacement.isCurrent(event) == false)
        await service.testMusicOwner(43)
        #expect(await service.isCurrent(event) == false)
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
