import Foundation
import Testing
import WharfTelegram
@testable import Wharf

struct TelegramUploadProgressTests {
    private func bytes(_ adapter: TelegramEngineAdapter, _ id: String) async throws -> Int64? {
        try await adapter.call(EngineRequest(op: "transferStatus", id: id)).data?.bytes
    }

    // The first callback reports 0 bytes; the old optional-chained update
    // aborted the app here with "Fatal access conflict detected."
    @Test func progressOnlyMovesForwardWhileCopying() async throws {
        let adapter = TelegramEngineAdapter()
        let id = "telegram-progress"
        await adapter.addJob(EngineData(id: id, state: "copying", bytes: 0), id: id)
        for sent: Int64 in [0, 10, 5, 20] {
            await adapter.uploadProgress(TelegramUploadProgress(sentBytes: sent, totalBytes: 20), id: id)
        }
        #expect(try await bytes(adapter, id) == 20)
    }

    @Test func progressIsIgnoredOnceTheTransferStops() async throws {
        let adapter = TelegramEngineAdapter()
        let id = "telegram-finished"
        await adapter.addJob(EngineData(id: id, state: "completed", bytes: 20), id: id)
        await adapter.uploadProgress(TelegramUploadProgress(sentBytes: 5, totalBytes: 20), id: id)
        await adapter.uploadProgress(TelegramUploadProgress(sentBytes: 5, totalBytes: 20), id: "telegram-missing")
        #expect(try await bytes(adapter, id) == 20)
    }
}
