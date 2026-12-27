import Foundation
import Testing
import WharfTelegram
@testable import Wharf

/// Disposable inbox and history only. No provider, device session, Keychain or App Group.
@MainActor
@Suite(.serialized)
struct ShareInboxReceiptTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let id = UUID()
    private let group = TelegramPeer(kind: .basicGroup, id: 42)
    private let a = TelegramAccount(userID: 101, displayName: "Same Name")

    private func reopen() -> AppModel {
        let model = AppModel(isolatedRoot: root)
        model.transferStart = { _ in Issue.record("Unexpected dispatch"); return EngineResponse(ok: false) }
        model.transferStatus = { _ in Issue.record("Unexpected status lookup"); return nil }
        return model
    }

    private func connect(_ account: TelegramAccount?, in model: AppModel) {
        // Only update the isolated connection snapshot, not device credentials or icons.
        model.connections = account.map {
            [Connection(id: id, name: "Fixture", service: .telegram, address: $0.displayName, port: nil,
                        user: String($0.userID), share: "", startFolder: "", guest: false,
                        usesPrivateKey: false, hostKey: "", fingerprint: "")]
        } ?? []
        model.saveConnections()
    }

    private func queue(_ names: [String], in model: AppModel) throws -> ShareHandoff {
        connect(a, in: model)
        var destination = ShareDestination.top(.connection(id), placeName: "Fixture", kind: .telegram)
        destination.path = try TelegramRoute.folder(TelegramFolder(peer: group)).component()
        destination.chat = .init(kind: .group, canSend: true, accountID: a.userID)
        destination.chatTitle = "Shared group"
        let items = try names.map { name in
            let file = root.appendingPathComponent(name)
            try Data(name.utf8).write(to: file)
            return ShareItem(name: name, file: file, kind: .other)
        }
        let inbox = try #require(model.shareInbox)
        try EngineShareBackend.stage(items, to: destination, in: inbox)
        return try #require(ShareHandoff.records(in: inbox).first)
    }

    @Test func mixedHandoffKeepsClearedStopAndPendingUntilExactConfirmation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        var record = try queue(["stopped", "pending"], in: model)
        record.entries[0].started = true
        record.entries[0].stopCode = "send-account-unverified"
        record.entries[0].stopCleared = true
        try record.write(in: inbox)
        let folder = record.folder(in: inbox)
        let pending = folder.appendingPathComponent("pending")
        // A completed transfer of each staged file to a different chat is not a receipt.
        model.transfers = record.entries.map { entry in
            TransferJob(id: UUID().uuidString, action: "copy", name: entry.file, source: .shareInbox,
                        sourcePath: record.id.uuidString + "/" + entry.file, sourceLabel: "Fixture",
                        destination: record.destination.location, destinationDirectory: "elsewhere",
                        destinationName: entry.file, destinationLabel: "Other", state: "completed", bytes: 1,
                        message: "", code: "", newNames: [], replace: false)
        }
        model.saveTransfers()
        ShareInbox.removeFinished(model, inbox: inbox)
        #expect(ShareHandoff.records(in: inbox).first?.entries == record.entries)
        let resumed = reopen()
        var requests: [String] = []
        resumed.transferStart = { request in
            requests.append(request.srcPath ?? "")
            #expect(request.expectedTelegramAccountID == a.userID)
            #expect(request.dst?.root == record.destination.path)
            return EngineResponse(ok: true, data: EngineData(id: "synthetic"))
        }
        await ShareInbox.process(resumed) { _, _ in a.userID }
        #expect(requests == ["pending"])
        let rewritten = try #require(ShareHandoff.records(in: inbox).first)
        #expect(rewritten.destination.chat?.accountID == a.userID)
        #expect(rewritten.entries.first == record.entries.first)
        #expect(rewritten.entries.last?.started == true)
        #expect(try Data(contentsOf: pending) == Data("pending".utf8))
        resumed.transferStatus = { _ in EngineData(state: "completed") }
        await resumed.refreshTransfers()
        resumed.clearFinished()
        let returned = reopen()
        await ShareInbox.process(returned) { _, _ in a.userID }
        #expect(returned.transfers.isEmpty)
        #expect(ShareHandoff.records(in: inbox).flatMap(\.entries) == [record.entries[0]])
        #expect(!FileManager.default.fileExists(atPath: pending.path))
        #expect(try Data(contentsOf: folder.appendingPathComponent("stopped")) == Data("stopped".utf8))
    }

    @Test(arguments: ["send-account-unverified", "send-preparation-failed"])
    func clearedFailedSendStaysClearedAfterDisconnect(_ code: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        let record = try queue(["staged"], in: model)
        model.transferStart = { _ in EngineResponse(ok: true, data: EngineData(id: "synthetic")) }
        await ShareInbox.process(model) { _, _ in a.userID }
        model.transferStatus = { _ in EngineData(state: "failed", code: code) }
        await model.refreshTransfers()
        #expect(model.transfers.map(\.code) == [code])
        model.clearFinished()
        connect(nil, in: model)
        let returned = reopen()
        #expect(returned.connections.isEmpty)
        await ShareInbox.process(returned) { _, _ in nil }
        #expect(returned.transfers.isEmpty)
        let entry = try #require(ShareHandoff.records(in: inbox).first?.entries.first)
        #expect(entry.started && entry.stopCode == code && entry.stopCleared == true)
        #expect(try Data(contentsOf: record.folder(in: inbox).appendingPathComponent("staged")) == Data("staged".utf8))
    }

    @Test(arguments: [true, false])
    func successElsewhereDoesNotSuppressAnUnreportedStop(_ differentChat: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        var record = try queue(["waiting"], in: model)
        record.entries[0].started = true
        record.entries[0].stopCode = "send-account-unverified"
        try record.write(in: inbox)
        let path = record.id.uuidString + "/waiting"
        let file = record.folder(in: inbox).appendingPathComponent("waiting")
        model.transfers = [TransferJob(id: UUID().uuidString, action: "copy", name: "waiting", source: .shareInbox,
            sourcePath: path, sourceLabel: "Fixture",
            destination: differentChat ? record.destination.location : .connection(UUID()),
            destinationDirectory: differentChat ? "elsewhere" : record.destination.path,
            destinationName: "waiting", destinationLabel: "Other", state: "completed", bytes: 7,
            message: "", code: "", newNames: [], replace: false)]
        model.saveTransfers()
        let resumed = reopen()
        await ShareInbox.process(resumed) { _, _ in a.userID }
        await ShareInbox.process(resumed) { _, _ in a.userID }
        let failures = resumed.transfers.filter { $0.state == "failed" }
        #expect(failures.count == 1)
        let failure = try #require(failures.first)
        #expect(failure.code == "send-account-unverified")
        #expect(failure.sourcePath == path)
        #expect(failure.destination == record.destination.location)
        #expect(failure.destinationDirectory == record.destination.path)
        #expect(!resumed.canRetry(failure))
        #expect(try Data(contentsOf: file) == Data("waiting".utf8))
        resumed.clearFinished()
        let returned = reopen()
        await ShareInbox.process(returned) { _, _ in a.userID }
        #expect(returned.transfers.isEmpty)
        #expect(try Data(contentsOf: file) == Data("waiting".utf8))
    }
}
