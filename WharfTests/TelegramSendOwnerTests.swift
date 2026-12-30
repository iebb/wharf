import Foundation
import Testing
@testable import WharfTelegram
@testable import Wharf

enum TelegramSendProbeReply: CaseIterable, Sendable {
    case exact, disambiguated, otherPeer, otherTopic, missingMessage, differentName, differentSize, ownerChanged, interruptedReply
}

/// No service registry, network or real device session. Both fake owners have
/// the same name and write access to the same peer behind the same UUID.
private actor SendProbe: TelegramSendService {
    private var owner: Int64? = 101
    private let lookupPeer: TelegramPeer?
    private let reply: TelegramSendProbeReply
    private(set) var lookups = 0
    private(set) var payloads: [Data] = []

    init(lookupPeer: TelegramPeer? = nil, reply: TelegramSendProbeReply = .exact) {
        self.lookupPeer = lookupPeer
        self.reply = reply
    }

    func change(to id: Int64?) { owner = id }
    func authorizationState() async -> TelegramAuthorizationState {
        guard let owner else { return .signedOut }
        return .signedIn(TelegramAccount(userID: owner, displayName: "Same Name"))
    }
    func chat(_ peer: TelegramPeer, expectedAccountID: Int64) async throws -> TelegramChat {
        guard expectedAccountID == owner else { throw TelegramUploadFailure.accountNotVerified }
        lookups += 1
        return TelegramChat(peer: lookupPeer ?? peer, kind: .group, title: "Shared group", isArchived: false,
                            isForum: peer.kind == .channel, isProtected: false, canSendMedia: true)
    }
    func upload(_ fileURL: URL, fileName: String, mimeType: String, to folder: TelegramFolder,
                expectedAccountID: Int64, progress: @Sendable (TelegramUploadProgress) -> Void) async throws -> TelegramMediaItem {
        let payload = try Data(contentsOf: fileURL)
        payloads.append(payload)
        #expect(expectedAccountID == owner)
        var item = TelegramMediaItem(id: TelegramMediaID(folder: folder, messageID: 99), kind: .document,
                                     fileName: fileName, size: Int64(payload.count), mimeType: mimeType,
                                     date: Date(), hasThumbnail: false, isProtected: false)
        switch reply {
        case .exact: break
        case .disambiguated: item.originalName = fileName; item.fileName = "Report - 99.txt"
        case .otherPeer: item.id.folder.peer.id += 1
        case .otherTopic: item.id.folder.topicID = 88
        case .missingMessage: item.id.messageID = 0
        case .differentName: item.originalName = "other.txt"
        case .differentSize: item.size += 1
        case .ownerChanged: owner = 202
        case .interruptedReply: throw CancellationError()
        }
        return item
    }
}

@MainActor
@Suite(.serialized)
struct TelegramSendOwnerTests {
    enum Switch: Sendable { case beforeLookup, duringStaging, signedOut, unchanged }
    private let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 42))
    private let a = TelegramAccount(userID: 101, displayName: "Same Name")
    private let b = TelegramAccount(userID: 202, displayName: "Same Name")
    private let id = UUID()
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    private func makeRequest(to target: TelegramFolder) throws -> EngineRequest {
        let path = try TelegramRoute.folder(target).component()
        return EngineRequest(op: "transferStart", action: "copy", src: EngineSpec(kind: "local", root: root.path),
                             dst: EngineSpec(kind: "telegram", root: path, user: id.uuidString),
                             srcPath: "Report.txt", dstPath: "Report.txt", replace: false, expectedTelegramAccountID: a.userID)
    }

    @Test func missingOrNonpositiveOwnerAndRedirectedRouteNeverResolveService() async throws {
        let owners: [Int64?] = [nil, 0, -1, a.userID]
        for owner in owners {
            var request = try makeRequest(to: folder)
            request.expectedTelegramAccountID = owner
            let resolved = owner == a.userID ? TelegramFolder(peer: .init(kind: .basicGroup, id: 77)) : folder
            await #expect(throws: TelegramUploadFailure.accountNotVerified) {
                _ = try await TelegramSendTarget(request: request, folder: resolved) {
                    Issue.record("Resolved a service without an approved owner and destination")
                    return SendProbe()
                }
            }
        }
    }

    @Test func writableChatReplyMustMatchBothPeerKindAndIDBeforeStaging() async throws {
        let request = try makeRequest(to: folder)
        for peer in [TelegramPeer(kind: .basicGroup, id: 88), TelegramPeer(kind: .channel, id: folder.peer.id)] {
            let probe = SendProbe(lookupPeer: peer)
            await #expect(throws: TelegramUploadFailure.accountNotVerified) {
                _ = try await TelegramSendTarget(request: request, folder: folder) { probe }
            }
            #expect(await probe.lookups == 1)
            #expect(await probe.payloads.isEmpty)
        }
    }

    @Test(arguments: TelegramSendProbeReply.allCases)
    func uploadReceiptMustMatchApprovedOwnerChatTopicAndFile(_ reply: TelegramSendProbeReply) async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Report.txt")
        let bytes = Data("disposable report".utf8)
        try bytes.write(to: source)
        let topic = TelegramFolder(peer: .init(kind: .channel, id: 41), topicID: 77)
        let probe = SendProbe(reply: reply)
        let target = try await TelegramSendTarget(request: makeRequest(to: topic), folder: topic) { probe }
        let matches = reply == .exact || reply == .disambiguated
        do {
            let receipt = try await target.send(source, name: "Report.txt", mimeType: "text/plain") { _ in }
            #expect(matches)
            #expect(receipt.id.folder == topic)
        } catch let failure as TelegramUploadFailure {
            #expect(!matches)
            #expect(failure == .unconfirmed)
            let unknown = TelegramEngineAdapter.sendFailure(failure)
            #expect(unknown.code == "send-unconfirmed" && unknown.data?.destinationExists == nil)
        }
        #expect(await probe.payloads == [bytes])
        #expect(try Data(contentsOf: source) == bytes)
    }

    private typealias UploadReply = TelegramService.UploadReply

    // Build real update constructors, without a transport or account session.
    private func rawUpload(id: Int32 = 42, channel: Int64 = 41, replyPeer: Int64 = 41,
                           top: Int32? = 77, forum: Bool = true, outgoing: Bool = true,
                           name: String = "Report.txt", size: Int64 = 5) -> UploadReply.Update {
        .updateNewChannelMessage(.init(message: .message(.init(
            out: outgoing, id: id, peerId: .peerChannel(.init(channelId: channel)),
            replyTo: .messageReplyHeader(.init(forumTopic: forum, replyToMsgId: 77,
                replyToPeerId: .peerChannel(.init(channelId: replyPeer)), replyToTopId: top)),
            date: 10, message: "", media: .messageMediaDocument(.init(document: .document(.init(
                id: 9, accessHash: 0, fileReference: Data([1]), date: 10, mimeType: "text/plain", size: size,
                dcId: 2, attributes: [.documentAttributeFilename(.init(fileName: name))]))))
        )), pts: 1, ptsCount: 1))
    }

    private func checked(_ updates: [UploadReply.Update]) throws -> Int32 {
        let topic = TelegramFolder(peer: .init(kind: .channel, id: 41), topicID: 77)
        let reply = try UploadReply.check(.updates(.init(updates: updates, users: [], chats: [], date: 10, seq: 1)),
                                          randomID: 123, folder: topic, name: "Report.txt", size: 5, protected: false)
        switch reply {
        case let .assigned(id, _): return id
        case let .message(_, reference): return reference.item.id.messageID
        }
    }

    @Test func rawReplyCannotContradictOrBorrowAnAssignment() throws {
        let assignment = UploadReply.Update.updateMessageID(.init(id: 42, randomId: 123))
        let unrelated = UploadReply.Update.updateMessageID(.init(id: 42, randomId: 124))
        let conflict = UploadReply.Update.updateMessageID(.init(id: 43, randomId: 123))
        for invalid in [rawUpload(channel: 9), rawUpload(replyPeer: 9), rawUpload(top: 9), rawUpload(forum: false),
                        rawUpload(id: 0), rawUpload(name: "Other.txt"), rawUpload(size: 6)] {
            #expect(throws: TelegramError.sendUnconfirmed) { try checked([invalid]) }
            #expect(throws: TelegramError.sendUnconfirmed) { try checked([assignment, invalid]) }
        }
        let ambiguous: [[UploadReply.Update]] = [
            [rawUpload(), rawUpload(id: 43)], [assignment, rawUpload(), rawUpload(id: 43)],
            [rawUpload(), conflict], [conflict, rawUpload()], [assignment, conflict], [assignment, unrelated],
            [unrelated, rawUpload()], [unrelated], [rawUpload(outgoing: false)],
            [.updateMessageID(.init(id: 0, randomId: 123))]
        ]
        for rows in ambiguous {
            #expect(throws: TelegramError.sendUnconfirmed) { try checked(rows) }
        }
        #expect(try checked([assignment]) == 42)
        #expect(try checked([rawUpload()]) == 42)
        #expect(try checked([rawUpload(top: nil), assignment]) == 42)
    }

    @Test func directShortSendConfirmationRequiresPositiveMessageID() throws {
        func check(_ id: Int32) throws -> UploadReply {
            try UploadReply.check(.updateShortSentMessage(.init(id: id, pts: 1, ptsCount: 1, date: 10)),
                                  randomID: 123, folder: folder, name: "Report.txt", size: 5, protected: false)
        }
        #expect(throws: TelegramError.sendUnconfirmed) { try check(0) }
        #expect(throws: TelegramError.sendUnconfirmed) { try check(-1) }
        guard case .assigned(42, _) = try check(42) else { Issue.record("Lost the direct send confirmation"); return }
    }

    @Test(arguments: [Switch.beforeLookup, .duringStaging, .signedOut, .unchanged])
    func delayedSendAfterInboxAdmission(_ change: Switch) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        try model.saveTelegramConnection(id: id, account: a)
        let path = try TelegramRoute.folder(folder).component()
        var destination = ShareDestination.top(.connection(id), placeName: "Old label", kind: .telegram)
        destination.path = path
        destination.chat = ShareDestination.Chat(kind: .group, canSend: true)
        destination.chat?.accountID = a.userID
        let inbox = try #require(model.shareInbox)
        let file = root.appendingPathComponent("Report.txt")
        let original = Data("generated payload".utf8)
        try original.write(to: file)
        try EngineShareBackend.stage([ShareItem(name: "Report.txt", file: file, kind: .other)], to: destination, in: inbox)
        var admitted: [EngineRequest] = []
        model.transferStart = { request in
            admitted.append(request)
            return EngineResponse(ok: true, data: EngineData(id: "telegram-held"))
        }
        await ShareInbox.process(model) { _, _ in self.a.userID }
        let request = try #require(admitted.first)
        #expect(admitted.count == 1)
        #expect(request.expectedTelegramAccountID == a.userID)
        #expect(request.dst?.root == path)
        let encoded = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(EngineRequest.self, from: encoded)
        #expect(decoded.expectedTelegramAccountID == nil)
        #expect(decoded.dst?.user == id.uuidString)
        #expect(decoded.srcPath == "Report.txt")
        let sourceFolder = try #require(request.src?.root)
        let source = URL(fileURLWithPath: sourceFolder).appendingPathComponent("Report.txt")
        let version = try #require(DownloadDestination.version(at: source))
        #expect(decoded.expectedCopyFile == version && model.transfers.first?.sourceVersion == version)
        let probe = SendProbe()
        // The adapter normally runs in a separate task. Release the captured
        // request only after changing the account, or hold its staged bytes.
        if change == .beforeLookup { await probe.change(to: b.userID) }
        do {
            let target = try await TelegramSendTarget(request: request, folder: folder) { probe }
            let staged = root.appendingPathComponent("payload")
            try FileManager.default.copyItem(at: source, to: staged)
            if change == .duringStaging { await probe.change(to: b.userID) }
            if change == .signedOut { await probe.change(to: nil) }
            _ = try await target.send(staged, name: "Report.txt", mimeType: "text/plain") { _ in }
            #expect(change == .unchanged)
        } catch {
            let failure = TelegramEngineAdapter.failure(error)
            #expect(change != .unchanged)
            #expect(failure.code == "send-account-unverified")
            model.transferStatus = { _ in EngineData(state: "failed", code: failure.code) }
            await model.refreshTransfers()
            let reopened = AppModel(isolatedRoot: root)
            let job = try #require(reopened.transfers.first)
            #expect(TransferKind.send.outcome(job)?.title == "Not Sent")
            #expect(job.destinationChat == nil)
            #expect(reopened.telegramSendLabel(job) == "Telegram")
            #expect(!reopened.canRetry(job))
        }
        let calls = await probe.payloads
        let lookups = await probe.lookups
        #expect(calls == (change == .unchanged ? [original] : []))
        #expect(lookups == (change == .beforeLookup ? 0 : 1))
        #expect(try Data(contentsOf: source) == original)
    }

    @Test func filesAndCopyToNeverAdoptANewLogin() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        try model.saveTelegramConnection(id: id, account: a)
        let location = LocationRef.connection(id)
        let confirmed = try #require(model.telegramBrowseSession(location))
        let file = model.localRoot.appendingPathComponent("Report.txt")
        try Data("A".utf8).write(to: file)
        let path = try TelegramRoute.folder(folder).component()
        var requests: [EngineRequest] = []
        model.transferStart = { request in
            requests.append(request)
            return EngineResponse(ok: true, data: EngineData(id: UUID().uuidString))
        }
        func copy() async throws {
            try await model.startTransfer(action: "copy", name: "Report.txt", source: .local, sourceDirectory: "",
                                          destination: location, destinationDirectory: path, replace: false,
                                          destinationChat: "Original group", expectedTelegramAccountID: confirmed.ownerID)
        }
        try await copy()
        let job = try #require(model.transfers.first)
        #expect(model.telegramSendLabel(job) == "Original group")
        #expect(model.currentSendDestination(job))
        try model.saveTelegramConnection(id: id, account: b)
        #expect(!model.currentSendDestination(job))
        for spoken in [false, true] {
            let line = TransferText.destination(label: "Old label", directory: path, name: job.name,
                                                chat: model.telegramSendLabel(job), spoken: spoken)
            #expect(line == "To Telegram")
        }
        await #expect(throws: EngineFailure.self) { try await copy() }
        await #expect(throws: EngineFailure.self) {
            try await model.sendToTelegram([file], location: location, path: path, confirmed: confirmed)
        }
        #expect(requests.count == 1)
        #expect(requests.first?.expectedTelegramAccountID == a.userID)
    }

    @Test func preparationAndUnknownOutcomesStayDistinct() {
        let prep = TelegramEngineAdapter.stagingPollFailure(isStaging: true)
        #expect(prep.code == "send-preparation-failed")
        #expect(TelegramProblem.from(prep).title == "Not Sent")
        #expect(TelegramProblem.from(prep).message() == "Wharf couldn’t prepare this file to send. Check the file and share it again.")
        #expect(TelegramEngineAdapter.stagingPollFailure(isStaging: false).code == "interrupted")
        let canceled = TelegramEngineAdapter.sendFailure(CancellationError())
        #expect(canceled.code == "canceled" && canceled.data?.destinationExists == false)
        let unknown = TelegramEngineAdapter.sendFailure(TelegramUploadFailure.unconfirmed)
        #expect(unknown.data?.destinationExists == nil)
        #expect(TelegramProblem.from(unknown).title == "Couldn’t Confirm Send")
        #expect(TelegramProblem.from(unknown).message() == "The file may already be in the chat. Check the chat before sending it again.")
    }
}
