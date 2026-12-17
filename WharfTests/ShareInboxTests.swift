import Foundation
import Testing
import WharfTelegram
@testable import Wharf

@MainActor
@Suite(.serialized)
struct ShareInboxTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let id = UUID()
    private let group = TelegramPeer(kind: .basicGroup, id: 42)
    private let a = TelegramAccount(userID: 101, displayName: "Same Name")
    private let b = TelegramAccount(userID: 202, displayName: "Same Name")

    private func queue(_ names: [String], in model: AppModel) async throws -> ShareHandoff {
        try model.saveTelegramConnection(id: id, account: a)
        let connection = try #require(model.connections.first)
        let path = try TelegramRoute.folder(TelegramFolder(peer: group)).component()
        let chat = TelegramDestination(path: path, title: "Shared group", kind: .group, canSend: true)
        let snapshot = SharedPlaces(connections: [.init(connection: connection, needsApp: false)], telegram: [id: [chat]])
        let backend = EngineShareBackend(deviceName: "Device", snapshot: snapshot)
        let place = try #require(backend.places().connections.first)
        let chats = try await backend.folders(in: place.destination)
        let target = try #require(chats.first?.destination)
        let items = try names.map { name in
            let file = root.appendingPathComponent(name)
            try Data(name.utf8).write(to: file)
            return ShareItem(name: name, file: file, kind: .other)
        }
        let inbox = try #require(model.shareInbox)
        try EngineShareBackend.stage(items, to: target, in: inbox)
        let record = try #require(ShareHandoff.records(in: inbox).first)
        #expect(record.destination.chat?.accountID == a.userID)
        return record
    }

    @Test func reconnectWithSameConnectionAndWritableGroupCannotRedirectQueuedFiles() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let record = try await queue(["A.txt"], in: model)
        try model.saveTelegramConnection(id: id, account: b, name: "Private account")
        let chat = TelegramChat(peer: group, kind: .group, title: "Shared group", isArchived: false,
                                isForum: false, isProtected: false, canSendMedia: true)
        model.telegramCache.chats[TelegramCache.key(id, TelegramCache.peerKey(group))] = chat
        #expect(model.telegramCanSendMedia(.connection(id), path: record.destination.path) == true)
        var requests: [String] = []
        model.transferStart = { request in
            requests.append(request.srcPath ?? "")
            return EngineResponse(ok: true, data: EngineData(id: "synthetic"))
        }
        await ShareInbox.process(model) { _, _ in b.userID }
        #expect(requests.isEmpty)
        let failure = try #require(model.transfers.first)
        #expect(failure.code == "send-account-unverified")
        #expect(failure.message == TelegramProblem(kind: .accountNotVerified).message())
        #expect(failure.destinationChat == nil)
        #expect(failure.destinationLabel == "Telegram")
        #expect(failure.destinationExists == false)
        #expect(!model.canRetry(failure))
        let inbox = try #require(model.shareInbox)
        #expect(ShareHandoff.records(in: inbox).first?.entries.first?.stopCode == "send-account-unverified")
        let file = record.folder(in: inbox).appendingPathComponent("A.txt")
        #expect(try Data(contentsOf: file) == Data("A.txt".utf8))
        try model.saveTelegramConnection(id: id, account: a)
        let relaunched = AppModel(isolatedRoot: root)
        relaunched.transferStart = model.transferStart
        await ShareInbox.process(relaunched) { _, _ in a.userID }
        #expect(requests.isEmpty)
        #expect(relaunched.transfers.map(\.id) == [failure.id])
        relaunched.clearFinished()
        let cleared = AppModel(isolatedRoot: root)
        cleared.transferStart = model.transferStart
        await ShareInbox.process(cleared) { _, _ in a.userID }
        #expect(cleared.transfers.isEmpty)
        #expect(requests.isEmpty)
        #expect(try Data(contentsOf: file) == Data("A.txt".utf8))
    }

    @Test func legacyRecordWithoutOwnerIsNotAssignedToTheCurrentAccount() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var legacy = try await queue(["legacy.txt", "attempted.txt"], in: model)
        legacy.destination.chat?.accountID = nil
        legacy.entries[1].started = true
        let inbox = try #require(model.shareInbox)
        try legacy.write(in: inbox)
        model.transferStart = { _ in Issue.record("Replayed an unowned handoff"); return EngineResponse(ok: false) }
        await ShareInbox.process(model) { _, _ in a.userID }
        await ShareInbox.process(model) { _, _ in a.userID }
        #expect(model.transfers.count == 2)
        #expect(model.transfers.first { $0.name == "legacy.txt" }?.code == "send-account-unverified")
        let attempted = try #require(model.transfers.first { $0.name == "attempted.txt" })
        #expect(attempted.code == "unconfirmed")
        #expect(attempted.destinationExists == nil)
        model.clearFinished()
        let relaunched = AppModel(isolatedRoot: root)
        relaunched.transferStart = model.transferStart
        await ShareInbox.process(relaunched) { _, _ in a.userID }
        #expect(relaunched.transfers.map(\.code) == ["unconfirmed"])
        #expect(relaunched.transfers.map(\.name) == ["attempted.txt"])
        let file = legacy.folder(in: inbox).appendingPathComponent("legacy.txt")
        #expect(try Data(contentsOf: file) == Data("legacy.txt".utf8))
    }

    @Test func checksActualSessionForEachFileEvenBeforeConnectionRecordChanges() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        _ = try await queue(["first", "second", "third"], in: model)
        var requests: [String] = []
        model.transferStart = { request in
            #expect(request.expectedTelegramAccountID == a.userID)
            requests.append(request.srcPath ?? "")
            return EngineResponse(ok: true, data: EngineData(id: UUID().uuidString))
        }
        // The saved connection still says A. The device session changes to
        // B, then signs out, while processing this same handoff.
        var sessions = [a.userID, b.userID].makeIterator()
        await ShareInbox.process(model) { _, connection in
            #expect(connection.id == id)
            return sessions.next()
        }
        #expect(requests == ["first"])
        #expect(model.transfers.filter { $0.code == "send-account-unverified" }.map(\.name) == ["third", "second"])
    }

    @Test func loginChangeDuringLookupInvalidatesEvenAnOldMatchingResult() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        _ = try await queue(["A.txt"], in: model)
        model.transferStart = { _ in Issue.record("Used a stale session"); return EngineResponse(ok: false) }
        await ShareInbox.process(model) { model, connection in
            model.telegramCache.invalidateFolderSession(connection.id)
            return a.userID
        }
        #expect(model.transfers.map(\.code) == ["send-account-unverified"])
    }

    @Test func crashBetweenStopAndTransfersRestoresOnlyTheDefiniteFailure() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var record = try await queue(["stopped", "next"], in: model)
        let inbox = try #require(model.shareInbox)
        record.entries[0].started = true
        record.entries[0].stopCode = "send-account-unverified"
        try record.write(in: inbox)
        let relaunched = AppModel(isolatedRoot: root)
        var requests: [String] = []
        relaunched.transferStart = { request in
            #expect(request.expectedTelegramAccountID == a.userID)
            requests.append(request.srcPath ?? "")
            return EngineResponse(ok: true, data: EngineData(id: "synthetic"))
        }
        await ShareInbox.process(relaunched) { _, _ in a.userID }
        #expect(requests == ["next"])
        let stopped = try #require(relaunched.transfers.first { $0.name == "stopped" })
        #expect(stopped.code == "send-account-unverified")
        #expect(stopped.destinationChat == nil)
        #expect(!relaunched.canRetry(stopped))
    }

    @Test(arguments: ["send-account-unverified", "send-preparation-failed"])
    func clearDefiniteStopReportedAfterAdmissionDoesNotReviveIt(_ code: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let record = try await queue(["A.txt"], in: model)
        model.transferStart = { request in
            #expect(request.expectedTelegramAccountID == a.userID)
            return EngineResponse(ok: true, data: EngineData(id: "synthetic"))
        }
        await ShareInbox.process(model) { _, _ in a.userID }
        model.transferStatus = { _ in EngineData(state: "failed", code: code) }
        await model.refreshTransfers()
        #expect(model.transfers.map(\.code) == [code])
        model.clearFinished()
        let relaunched = AppModel(isolatedRoot: root)
        relaunched.transferStart = { _ in Issue.record("Replayed a stopped transfer"); return EngineResponse(ok: false) }
        await ShareInbox.process(relaunched) { _, _ in a.userID }
        #expect(relaunched.transfers.isEmpty)
        let inbox = try #require(model.shareInbox)
        #expect(ShareHandoff.records(in: inbox).first?.entries.first?.stopCode == code)
        let file = record.folder(in: inbox).appendingPathComponent("A.txt")
        #expect(try Data(contentsOf: file) == Data("A.txt".utf8))
    }

    @Test(arguments: [true, false])
    func matchingOwnerWithoutSendableChatIsDeniedNotUnverified(_ forum: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var record = try await queue(["A.txt"], in: model)
        record.destination.chat?.kind = forum ? .forum : .group
        record.destination.chat?.canSend = forum
        let inbox = try #require(model.shareInbox)
        try record.write(in: inbox)
        model.transferStart = { _ in Issue.record("Admitted a denied chat"); return EngineResponse(ok: false) }
        await ShareInbox.process(model) { _, _ in a.userID }
        #expect(model.transfers.map(\.code) == ["denied"])
        model.clearFinished()
        let relaunched = AppModel(isolatedRoot: root)
        relaunched.transferStart = model.transferStart
        await ShareInbox.process(relaunched) { _, _ in a.userID }
        #expect(relaunched.transfers.isEmpty)
    }

    @Test func cancelDuringFirstAdmissionLeavesRemainingFilesQueued() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        _ = try await queue(["1.txt", "2.txt", "3.txt"], in: model)
        let inbox = try #require(model.shareInbox)
        let (started, signal) = AsyncStream<Void>.makeStream()
        var held: CheckedContinuation<Void, Never>?
        var requests: [String] = []
        model.transferStart = { request in
            #expect(request.expectedTelegramAccountID == a.userID)
            requests.append(request.srcPath ?? "")
            if requests.count == 1 {
                await withCheckedContinuation { held = $0; signal.yield(()) }
            }
            return EngineResponse(ok: true, data: EngineData(id: UUID().uuidString))
        }
        let task = Task { @MainActor in
            defer { signal.finish() }
            await ShareInbox.process(model) { _, _ in a.userID }
        }
        for await _ in started { break }
        task.cancel()
        held?.resume()
        await task.value
        #expect(requests == ["1.txt"])
        #expect(ShareHandoff.records(in: inbox).flatMap(\.entries).map(\.started) == [true, false, false])
        #expect(model.transfers.map(\.name) == ["1.txt"])
        await ShareInbox.process(model) { _, _ in a.userID }
        await ShareInbox.process(model) { _, _ in a.userID }
        #expect(requests == ["1.txt", "2.txt", "3.txt"])
    }
}
