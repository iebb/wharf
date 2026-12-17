import Foundation
import Testing
import WharfTelegram
@testable import Wharf

/// No service registry, network or real device session. Both fake owners have
/// the same name and write access to the same peer behind the same UUID.
private actor SendProbe: TelegramSendService {
    private var owner: Int64? = 101
    private(set) var lookups = 0
    private(set) var payloads: [Data] = []
    func change(to id: Int64?) { owner = id }
    func authorizationState() async -> TelegramAuthorizationState {
        guard let owner else { return .signedOut }
        return .signedIn(TelegramAccount(userID: owner, displayName: "Same Name"))
    }
    func chat(_ peer: TelegramPeer, expectedAccountID: Int64) async throws -> TelegramChat {
        guard expectedAccountID == owner else { throw TelegramUploadFailure.accountNotVerified }
        lookups += 1
        return TelegramChat(peer: peer, kind: .group, title: "Shared group", isArchived: false,
                            isForum: false, isProtected: false, canSendMedia: true)
    }
    func upload(_ fileURL: URL, fileName: String, mimeType: String, to folder: TelegramFolder,
                expectedAccountID: Int64, progress: @Sendable (TelegramUploadProgress) -> Void) async throws -> TelegramMediaItem {
        let payload = try Data(contentsOf: fileURL)
        payloads.append(payload)
        #expect(expectedAccountID == owner)
        return TelegramMediaItem(id: TelegramMediaID(folder: folder, messageID: 99), kind: .document,
                                 fileName: fileName, size: Int64(payload.count), mimeType: mimeType,
                                 date: Date(), hasThumbnail: false, isProtected: false)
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
        let unknown = TelegramEngineAdapter.failure(TelegramUploadFailure.unconfirmed)
        #expect(TelegramProblem.from(unknown).title == "Couldn’t Confirm Send")
        #expect(TelegramProblem.from(unknown).message() == "The file may already be in the chat. Check the chat before sending it again.")
    }
}
