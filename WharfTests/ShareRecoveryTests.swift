import Foundation
import Testing
@testable import Wharf

struct ShareRecoveryTests {
    @Test func migrationCollisionKeepsEveryLegacyFileVisible() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("legacy"), target = root.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("original A".utf8).write(to: legacy.appendingPathComponent("A"))
        try Data("original B".utf8).write(to: legacy.appendingPathComponent("B"))
        try Data("different A".utf8).write(to: target.appendingPathComponent("A"))
        for _ in 0..<2 {
            let visible = SharedContainer.migrate(legacy: legacy, to: target)
            #expect(try Data(contentsOf: visible.appendingPathComponent("A")) == Data("original A".utf8))
            #expect(try Data(contentsOf: visible.appendingPathComponent("B")) == Data("original B".utf8))
            #expect(try Data(contentsOf: target.appendingPathComponent("A")) == Data("different A".utf8))
        }
    }

    @MainActor @Test func failedHandoffStartKeepsSourcesAndDoesNotRetryAutomatically() async throws {
        try await assertHandoffRecovery(alreadyAttempted: false)
    }

    @MainActor @Test func crashAfterAttemptMarkerKeepsSourcesAndShowsUncertainJob() async throws {
        try await assertHandoffRecovery(alreadyAttempted: true)
    }

    @MainActor private func assertHandoffRecovery(alreadyAttempted: Bool) async throws {
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: inbox) }
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        var destination = ShareDestination.top(.connection(UUID()), placeName: "Removed Telegram", kind: .telegram)
        destination.path = "missing-chat"
        destination.chat = ShareDestination.Chat(kind: .group, canSend: true)
        let record = ShareHandoff(id: UUID(), created: Date(), destination: destination,
                                  entries: [.init(file: "original.txt", started: alreadyAttempted)])
        try FileManager.default.createDirectory(at: record.folder(in: inbox), withIntermediateDirectories: true)
        let original = record.folder(in: inbox).appendingPathComponent("original.txt")
        try Data("irreplaceable original".utf8).write(to: original)
        try record.write(in: inbox)
        let model = AppModel()
        model.connections = []
        model.transfers = []
        await ShareInbox.process(model, inbox: inbox)
        #expect(try Data(contentsOf: original) == Data("irreplaceable original".utf8))
        #expect(FileManager.default.fileExists(atPath: record.recordURL(in: inbox).path))
        #expect(ShareHandoff.records(in: inbox).first?.entries.first?.started == true)
        #expect(model.transfers.count == 1)
        #expect(model.transfers.first?.state == "failed")
        if alreadyAttempted { #expect(model.transfers.first?.code == "unconfirmed") }
        await ShareInbox.process(model, inbox: inbox)
        #expect(model.transfers.count == 1)
        #expect(FileManager.default.fileExists(atPath: original.path))
        // Even a cancelled job is not successful completion.
        model.transfers[0].state = "canceled"
        ShareInbox.removeFinished(model, inbox: inbox)
        #expect(FileManager.default.fileExists(atPath: original.path))
        model.transfers[0].state = "completed"
        ShareInbox.removeFinished(model, inbox: inbox)
        #expect(!FileManager.default.fileExists(atPath: record.recordURL(in: inbox).path))
    }
}
