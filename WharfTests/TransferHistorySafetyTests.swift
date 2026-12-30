import Foundation
import Testing
@testable import Wharf

/// Synthetic installations only. Freeze the older wire formats independently
/// of today's TransferJob encoder so a new default cannot supply missing proof.
@MainActor
struct TransferHistorySafetyTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let grant = PickedFolder(id: UUID(), name: "Filed", bookmark: Data("synthetic".utf8))
    private var filed: URL { root.appending(path: "Filed", directoryHint: .isDirectory) }
    private var drafts: URL { filed.appending(path: "Drafts", directoryHint: .isDirectory) }
    private var history: URL { root.appending(path: "Support/transfers.json") }

    private func reopen() -> AppModel {
        AppModel(isolatedRoot: root, isolatedPickedFolder: { $0 == grant ? filed : nil })
    }

    private func prepare() throws -> URL {
        let model = reopen()
        model.pickedFolders = [grant]
        model.saveFolders()
        try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: true)
        try Data("other".utf8).write(to: drafts.appending(path: "notes.txt"))
        let source = model.localRoot.appending(path: "notes.txt")
        try Data("first".utf8).write(to: source)
        return source
    }

    private func receipt(_ id: String, state: String, code: String, action: String = "move") -> [String: Any] {
        ["id": id, "action": action, "name": "notes.txt", "source": ["local": [String: String]()],
         "sourcePath": "notes.txt", "sourceLabel": "Device", "destination": ["folder": ["_0": grant.id.uuidString]],
         "destinationDirectory": "Drafts", "destinationName": "notes.txt", "destinationLabel": "Filed",
         "state": state, "bytes": 5, "total": 5, "message": "", "code": code, "sourcePresent": true,
         "destinationExists": true, "newNames": [String](), "resumes": false, "backgroundCompletion": false,
         "replace": false, "started": 700000000, "sampleBytes": 5, "sampleDate": 700000001]
    }

    private func proof(_ version: LocalTransferVersion) -> [String: Any] {
        let identity: [String: Any] = ["device": version.identity.device, "inode": version.identity.inode,
                                       "changedSeconds": version.identity.changedSeconds,
                                       "changedNanoseconds": version.identity.changedNanoseconds]
        return ["identity": identity, "size": version.size, "modifiedSeconds": version.modifiedSeconds,
                "modifiedNanoseconds": version.modifiedNanoseconds]
    }

    private func rows() throws -> [NSDictionary] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: history)) as? [NSDictionary])
    }

    private func checkWarning(_ job: TransferJob, in model: AppModel) throws {
        #expect(job.state == "failed")
        let outcome = try #require(TransferKind.move.outcome(job))
        #expect(outcome.title == "Move Not Confirmed")
        #expect(outcome.detail == "Check both folders to see whether the original was removed.")
        #expect(!model.canRetry(job) && model.retry(job) == nil)
    }

    @Test func build15HistoryCannotLearnFreshConsentOrClaimRemovalFailed() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try prepare()
        var removal = receipt("removal", state: "failed", code: "source-delete")
        removal["message"] = "The original couldn’t be deleted."
        let records = [receipt("saved", state: "completed", code: "", action: "copy"), removal,
                       receipt("interrupted", state: "moving", code: ""), receipt("unconfirmed", state: "canceled", code: "unconfirmed"),
                       receipt("canceled", state: "canceled", code: "canceled")]
        try JSONSerialization.data(withJSONObject: records).write(to: history)
        let model = reopen()
        model.saveTransfers()
        for view in [model, reopen()] {
            try #require(view.visibleTransfers.map(\.id) == ["saved", "removal", "interrupted", "unconfirmed", "canceled"])
            for job in view.visibleTransfers {
                #expect(job.pickedDirectory == nil && job.destinationFolderDigest == nil && job.sourceVersion == nil)
                #expect(!view.canStartRetry(job) && view.retry(job) == nil)
                if job.id == "saved" || job.id == "removal" {
                    #expect(TransferFolderLink.offer(job, in: view) == .unlinked)
                    #expect(TransferFolderLink.resolve(job, in: view) == .unlinked)
                }
                if ["removal", "interrupted", "unconfirmed"].contains(job.id) { try checkWarning(job, in: view) }
            }
        }
    }

    @Test func build24RelinkAndAmbiguousRemovalSurviveSavingAFreshTransfer() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try prepare()
        let version = try #require(DownloadDestination.version(at: original))
        var stale = receipt("relinked", state: "canceled", code: "canceled")
        stale["retryRestriction"] = "staleLocation"
        stale["sourceVersion"] = proof(version)
        var removal = receipt("removal", state: "failed", code: "source-delete")
        removal["message"] = "Timed out"
        removal["sourceVersion"] = proof(version)
        try JSONSerialization.data(withJSONObject: [stale, removal]).write(to: history)
        let previous = try rows()
        let model = reopen()
        try #require(model.visibleTransfers.count == 2)
        let move = TransferPlan(action: "move", name: "notes.txt", source: .local, sourceDirectory: "")
        try #require(move.moveUnavailable(at: .connection(UUID())))
        let copy = try #require(move.explicitCopyPlan())
        try #require(copy.action == "copy" && copy.retryJob == nil)
        let binding = try #require(model.pickedDirectoryBinding(.folder(grant.id), directory: "Drafts"))
        try await model.startTransfer(action: copy.action, name: copy.name, source: copy.source, sourceDirectory: copy.sourceDirectory,
                                      destination: .folder(grant.id), destinationDirectory: "Drafts", replace: false,
                                      destinationName: "fresh.txt", pickedDirectory: binding)
        let deadline = ContinuousClock.now + .seconds(8)
        while model.activeTransferCount > 0 && ContinuousClock.now < deadline {
            await model.refreshTransfers()
            if model.activeTransferCount > 0 { try await Task.sleep(for: .milliseconds(20)) }
        }
        let reopened = reopen()
        try #require(reopened.visibleTransfers.count == 3)
        let fresh = try #require(reopened.visibleTransfers.first)
        #expect(fresh.destinationName == "fresh.txt" && fresh.state == "completed" && fresh.pickedDirectory == binding)
        let saved = try rows()
        #expect(Array(saved.dropFirst()) == previous)
        reopened.transferStart = { _ in Issue.record("Stale Retry reached dispatch"); return EngineResponse(ok: false) }
        for old in reopened.visibleTransfers.dropFirst() {
            #expect(old.sourceVersion == version && old.pickedDirectory == nil && old.destinationFolderDigest == nil)
            #expect(!reopened.canStartRetry(old) && reopened.retry(old) == nil)
            if old.id == "relinked" {
                #expect(old.retryRestriction == .staleLocation)
            } else {
                #expect(old.id == "removal" && old.code == "source-delete")
                try checkWarning(old, in: reopened)
                #expect(TransferFolderLink.resolve(old, in: reopened) == .unlinked)
            }
            await #expect(throws: EngineFailure.self) {
                try await reopened.startTransfer(action: "move", name: old.name, source: old.source, sourceDirectory: "",
                                                 destination: .local, destinationDirectory: "", replace: false,
                                                 destinationName: "replayed.txt", sourcePath: old.sourcePath, retrying: old)
            }
        }
        #expect(try Data(contentsOf: original) == Data("first".utf8))
        #expect(try Data(contentsOf: drafts.appending(path: "notes.txt")) == Data("other".utf8))
        #expect(try Data(contentsOf: drafts.appending(path: "fresh.txt")) == Data("first".utf8))
    }

    @Test(arguments: ["waiting", "copying", "moving"])
    func activeAndRecoveredMovesHaveABuild24RetryBarrier(_ state: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try prepare()
        let model = reopen()
        model.transferStart = { _ in EngineResponse(ok: true, data: EngineData(id: "accepted")) }
        model.transferStatus = { EngineData(id: $0, state: state) }
        try await model.startTransfer(action: "move", name: "notes.txt", source: .local, sourceDirectory: "",
                                      destination: .local, destinationDirectory: "", replace: false, destinationName: "new.txt")
        await model.refreshTransfers()
        #expect(model.transfers.first?.retryRestriction == nil && !model.transfersNeedSaving)
        // Inspect raw fields rather than relying on the new retry policy.
        let active = try #require(try rows().first)
        #expect(active["state"] as? String == state && active["retryRestriction"] as? String == "superseded")
        let reopened = reopen()
        let failed = try #require(reopened.visibleTransfers.first)
        try checkWarning(failed, in: reopened)
        #expect(failed.retryRestriction == .superseded)
        await reopened.refreshTransfers()
        let saved = try #require(try rows().first)
        #expect(saved["code"] as? String == "interrupted" && saved["retryRestriction"] as? String == "superseded")

        // Simulate an upgrade from the pre-fix player, then a rollback before
        // the window starts polling. No beta process or live user data needed.
        var old = receipt("old", state: state, code: "")
        old["sourceVersion"] = proof(try #require(DownloadDestination.version(at: original)))
        try JSONSerialization.data(withJSONObject: [old]).write(to: history)
        let upgraded = reopen()
        try checkWarning(try #require(upgraded.transfers.first), in: upgraded)
        let protected = try #require(try rows().first)
        #expect(protected["retryRestriction"] as? String == "superseded")
        #expect(try Data(contentsOf: original) == Data("first".utf8))
    }

    @Test func unknownAndInvalidReceiptsSurviveUnrelatedSavesWithoutAuthorizingNamesakes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try prepare()
        let version = try #require(DownloadDestination.version(at: original))
        var future = receipt("future", state: "failed", code: "")
        future["retryRestriction"] = "requiresNewConsent"
        future["sourceVersion"] = proof(version)
        var damaged = receipt("damaged", state: "failed", code: "")
        damaged["sourceVersion"] = ["size": 5]
        var known = receipt("known", state: "failed", code: "")
        var extended = proof(version)
        extended["nextVersion"] = ["generation": 3]
        known["sourceVersion"] = extended
        known["futureProof"] = ["values": [1, 2, 3]]
        try JSONSerialization.data(withJSONObject: [future, known, damaged]).write(to: history)
        let input = try rows()
        try Data("other".utf8).write(to: original, options: .atomic)
        let model = reopen()
        try #require(model.visibleTransfers.map(\.id) == ["known"])
        let old = try #require(model.transfers.first)
        #expect(old.sourceVersion == version && model.retry(old) == nil)
        #expect(throws: CocoaError.self) { try model.addFolder(url: filed, replacing: grant.id) }
        #expect(model.pickedFolders == [grant])
        model.transferStart = { _ in EngineResponse(ok: true, data: EngineData(id: "new")) }
        model.transferStatus = { EngineData(id: $0, state: "canceled") }
        try await model.startTransfer(action: "copy", name: "notes.txt", source: .local, sourceDirectory: "",
                                      destination: .local, destinationDirectory: "", replace: false, destinationName: "new.txt")
        await model.refreshTransfers()
        let after = try rows()
        #expect(Array(after.dropFirst()) == input)
        let restored = reopen()
        #expect(restored.visibleTransfers.map(\.id) == ["new", "known"])
        restored.clearFinished()
        #expect(try rows() == [input[0], input[2]])
        #expect(try Data(contentsOf: original) == Data("other".utf8))
    }

    @Test func incompatibleArchivesAreNotReplacedWithEmptyState() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try prepare()
        let folders = root.appending(path: "Support/folders.json")
        let connections = root.appending(path: "Support/connections.json")
        let future = Data(#"{"version":88,"rows":[]}"#.utf8)
        let truncated = Data("[{".utf8)
        try future.write(to: history)
        try truncated.write(to: folders)
        try future.write(to: connections)
        let model = reopen()
        await model.refreshTransfers()
        model.clearFinished()
        #expect(throws: CocoaError.self) { try model.addFolder(url: filed) }
        model.saveFolders()
        model.saveConnections()
        #expect(try Data(contentsOf: history) == future)
        #expect(try Data(contentsOf: folders) == truncated)
        #expect(try Data(contentsOf: connections) == future)
    }
}
