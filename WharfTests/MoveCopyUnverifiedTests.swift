import Foundation
import Testing
@testable import Wharf

@MainActor
struct MoveCopyUnverifiedTests {
    private let explanation = "Wharf couldn’t verify the copy, so it kept the original. Check the destination folder for a copy before trying again."

    private func move(to id: UUID) -> TransferJob {
        TransferJob(id: "upload", action: "move", name: "notes.txt", source: .local, sourcePath: "notes.txt",
                    sourceLabel: "Device", destination: .connection(id), destinationDirectory: "Drafts",
                    destinationName: "notes.txt", destinationLabel: "Fixture", state: "failed", bytes: 2, total: 2,
                    message: "", code: "move-copy-unverified", sourcePresent: true, destinationExists: true,
                    newNames: [], replace: false)
    }

    @Test func uploadedButUnverifiedMoveStopsWithoutRepeatOrCompletedLink() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let id = UUID()
        model.connections = [Connection(id: id, name: "Fixture", service: .sftp, address: "fixture.invalid", port: nil,
                                        user: "", share: "", startFolder: "", guest: false, usesPrivateKey: false,
                                        hostKey: "", fingerprint: "")]
        model.saveConnections()
        var upload = move(to: id)
        let file = model.localRoot.appending(path: upload.name)
        try Data("AB".utf8).write(to: file)
        upload.sourceVersion = try #require(DownloadDestination.version(at: file))
        upload.code = "timeout"
        model.transfers = [upload]
        #expect(model.canStartRetry(upload)) // The source and connection alone would permit a Retry.
        let newPicker = try #require(model.retry(upload))
        #expect(newPicker.moveUnavailable(at: upload.destination))
        #expect(!newPicker.moveUnavailable(at: .local))

        upload.state = "copying"
        upload.code = ""
        model.transfers = [upload]
        var polls = 0
        model.transferStatus = { jobID in
            polls += 1
            return EngineData(id: jobID, state: "failed", bytes: 2, total: 2, hasTotal: true,
                              error: "internal fixture detail", code: "move-copy-unverified",
                              sourcePresent: true, destinationExists: true)
        }
        model.transferStart = { _ in
            Issue.record("A stopped move must not be resubmitted")
            return EngineResponse(ok: false)
        }
        await model.refreshTransfers()
        await model.refreshTransfers()
        #expect(polls == 1)
        #expect(model.activeTransferCount == 0)
        let restored = AppModel(isolatedRoot: root)
        for history in [model, restored] {
            let stopped = try #require(history.visibleTransfers.first)
            #expect(stopped.state == "failed")
            #expect(TransferKind.move.statusSymbol(stopped.state).tone == .failure)
            let outcome = try #require(TransferKind.move.outcome(stopped))
            #expect(outcome.title == "Move Stopped")
            #expect(outcome.detail == explanation)
            #expect(!history.canRetry(stopped))
            #expect(history.retry(stopped) == nil)
            #expect(TransferFolderLink.resolve(stopped, in: history) == .hidden)
        }
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: "move", name: upload.name, source: .local, sourceDirectory: "",
                                          destination: .local, destinationDirectory: "Other", replace: false,
                                          sourcePath: upload.sourcePath, retrying: model.transfers[0])
        }
    }

    /// Exercise the linked Go library, not the Swift route guard. Even an old
    /// binary cannot contact a provider: the synthetic kind has no backend.
    @Test func linkedEngineRejectsUnverifiableMovesWithoutIssuingAJob() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("AB".utf8).write(to: root.appending(path: "a"))
        let local = EngineSpec(kind: "local", root: root.path)
        let other = EngineSpec(kind: "unregistered-fixture", root: "test")
        for (src, dst) in [(other, other), (other, local), (local, other)] {
            do {
                _ = try await EngineClient.callGo(EngineRequest(op: "transferStart", action: "move", src: src, dst: dst,
                                                                 srcPath: "a", dstPath: "b", replace: false))
                Issue.record("A nonlocal Move was admitted")
            } catch let failure as EngineFailure {
                #expect(failure.code == "move-unavailable")
                #expect(failure.data?.id == nil)
            }
        }
        #expect(try Data(contentsOf: root.appending(path: "a")) == Data("AB".utf8))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "b").path))
    }

    private func fixture(_ service: Service) -> Connection {
        Connection(id: UUID(), name: "Fixture", service: service, address: "", port: nil, user: "", share: "",
                   startFolder: "", guest: service == .smb, usesPrivateKey: false, hostKey: "", fingerprint: "")
    }

    @Test func pickerAndAdmissionRefuseEitherNonlocalEndBeforeAnyWrite() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let sftp = fixture(.sftp), smb = fixture(.smb)
        model.connections = [sftp, smb]
        let server = LocationRef.connection(sftp.id), share = LocationRef.connection(smb.id)
        let linked = LocationRef.folder(UUID())
        #expect(LocationRef.local.canVerifyMove(to: linked))
        #expect(linked.canVerifyMove(to: .local))
        #expect(linked.canVerifyMove(to: .folder(UUID())))
        #expect(try model.spec(for: .shareInbox, directory: "").kind == "local")
        #expect(LocationRef.shareInbox.usesLocalTransferEngine)
        let payload = Data("AB".utf8)
        let file = model.localRoot.appending(path: "a")
        try payload.write(to: file)
        model.transferStart = { _ in
            Issue.record("An unavailable Move reached dispatch")
            return EngineResponse(ok: false)
        }
        let routes: [(LocationRef, LocationRef)] = [
            (server, share), (server, .local), (.local, share), (server, server), (linked, share), (share, linked)
        ]
        for (src, dst) in routes {
            let plan = TransferPlan(action: "move", name: "a", source: src, sourceDirectory: "", additionalNames: ["b"])
            #expect(plan.moveUnavailable(at: nil) == !src.usesLocalTransferEngine)
            #expect(plan.moveUnavailable(at: dst))
            let alternative = try #require(plan.explicitCopyPlan())
            #expect(alternative.action == "copy" && plan.action == "move")
            #expect(alternative.source == src && alternative.files == plan.files)
            #expect(alternative.id != plan.id && !alternative.moveUnavailable(at: dst))
            #expect(alternative.usesCopyDestination(sending: false))
            do {
                try await model.startTransfer(action: plan.action, name: plan.name, source: src, sourceDirectory: "",
                                              destination: dst, destinationDirectory: "Output", replace: false)
                Issue.record("A Move bypassed preflight")
            } catch let failure as EngineFailure {
                #expect(failure.code == "move-unavailable")
                #expect(failure.message == "Wharf can’t verify the copy here. Nothing was moved or copied. Use Copy To… to keep the original in place.")
            }
        }
        #expect(model.transfers.isEmpty && model.activeTransferCount == 0)
        #expect(AppModel(isolatedRoot: root).transfers.isEmpty)
        #expect(try Data(contentsOf: file) == payload)
    }

    @Test func mixedSelectionNeedsEveryIdentityBeforeStartingAnyMove() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let items = ["a", "b"].map { EngineItem(name: $0, path: $0, isDir: false, size: 0, hasSize: false) }
        for item in items { try Data("AB".utf8).write(to: model.localRoot.appending(path: item.name)) }
        var selected = FolderSelection()
        selected.toggle(items, directory: model.localRoot)
        var plan = TransferPlan(action: "move", name: "a", source: .local, sourceDirectory: "", additionalNames: ["b"])
        plan.moveSelection = selected.moveIdentities(for: items)
        #expect(!plan.moveUnavailable(at: .local))
        #expect(plan.moveSelectionIsCurrent(plan.files, in: model))
        let second = try #require(plan.moveSelection?["b"])
        try Data("CD".utf8).write(to: model.localRoot.appending(path: "b"), options: .atomic)
        #expect(!plan.moveSelectionIsCurrent(plan.files, in: model))
        model.transferStart = { _ in Issue.record("Submitted a namesake"); return EngineResponse(ok: false) }
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: "move", name: "b", source: .local, sourceDirectory: "",
                                          destination: .local, destinationDirectory: "Output", replace: false, expectedMoveSource: second)
        }
        plan.moveSelection?["b"] = nil
        #expect(plan.moveUnavailable(at: .local))
        #expect(plan.explicitCopyPlan() == nil)
        #expect(model.transfers.isEmpty)
        #expect(try Data(contentsOf: model.localRoot.appending(path: "a")) == Data("AB".utf8))
        #expect(try Data(contentsOf: model.localRoot.appending(path: "b")) == Data("CD".utf8))
    }

    @Test func verifiedLocalSelectionStillMovesAndPartialBatchesNeverPromiseNoWrites() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let file = model.localRoot.appending(path: "a")
        let output = model.localRoot.appending(path: "Output", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try Data("AB".utf8).write(to: file)
        let item = EngineItem(name: "a", path: "a", isDir: false, size: 2, hasSize: true)
        var selection = FolderSelection()
        selection.toggle([item], directory: model.localRoot)
        let identity = try #require(selection.localIdentity(of: item))
        var batch = TransferBatch()
        batch.choices = ["a", "b"].map { .init(file: .init(name: $0, path: nil, suggestedName: $0), destinationName: $0) }
        batch.begin()
        #expect(batch.moveRefusal.title == "Move Unavailable")
        try await model.startTransfer(action: "move", name: item.name, source: .local, sourceDirectory: "",
                                      destination: .local, destinationDirectory: "Output", replace: false, expectedMoveSource: identity)
        batch.admitted()
        batch.resetDecisions()
        #expect(batch.moveRefusal.title == "Move Stopped")
        #expect(!batch.moveRefusal.detail.contains("Nothing was moved or copied"))
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while model.activeTransferCount > 0 && ContinuousClock.now < deadline {
            await model.refreshTransfers()
            if model.activeTransferCount > 0 { try await Task.sleep(for: .milliseconds(20)) }
        }
        let completed = try #require(model.visibleTransfers.first)
        #expect(completed.state == "completed" && model.retry(completed) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try Data(contentsOf: output.appending(path: "a")) == Data("AB".utf8))
    }

    @Test func ordinaryRetryCannotChooseAnUnverifiedRouteOrConsumeItsApproval() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let remote = fixture(.smb)
        model.connections = [remote]
        var prior = move(to: remote.id)
        let file = model.localRoot.appending(path: prior.name)
        try Data("AB".utf8).write(to: file)
        prior.sourceVersion = try #require(DownloadDestination.version(at: file))
        prior.destination = .local
        prior.code = "timeout"
        model.transfers = [prior]
        let retry = try #require(model.retry(prior))
        #expect(!retry.moveUnavailable(at: .local))
        #expect(retry.moveUnavailable(at: .connection(remote.id)))
        #expect(retry.explicitCopyPlan() == nil)
        model.transferStart = { _ in Issue.record("A retry reached a server"); return EngineResponse(ok: false) }
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: "move", name: prior.name, source: .local, sourceDirectory: "",
                                          destination: .connection(remote.id), destinationDirectory: "", replace: true,
                                          sourcePath: prior.sourcePath, retrying: retry.retryJob)
        }
        #expect(model.transfers == [prior] && model.canStartRetry(prior))
        model.transferStart = { _ in EngineResponse(ok: false, code: "move-unavailable", data: EngineData(id: "bad-id")) }
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: "move", name: prior.name, source: .local, sourceDirectory: "",
                                          destination: .local, destinationDirectory: "Output", replace: false,
                                          sourcePath: prior.sourcePath, retrying: retry.retryJob)
        }
        #expect(model.transfers == [prior] && model.canStartRetry(prior))
        prior.code = "move-unavailable"
        prior.bytes = 0
        model.transfers = [prior]
        #expect(!model.canStartRetry(prior) && model.retry(prior) == nil)
        #expect(TransferFolderLink.resolve(prior, in: model) == .hidden)
        let outcome = try #require(TransferKind.move.outcome(prior))
        #expect(outcome.title == "Move Unavailable" && outcome.detail == TransferText.moveUnavailable.detail)
    }

    @Test func deliberateCopyAndDownloadStillDispatchUsingTheSelectedProvider() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        // Guest SMB resolves without secrets. Only this fake sees the requests.
        let first = fixture(.smb), second = fixture(.smb)
        model.connections = [first, second]
        let move = TransferPlan(action: "move", name: "a", source: .connection(first.id), sourceDirectory: "Archive")
        let copy = try #require(move.explicitCopyPlan())
        var calls: [EngineRequest] = []
        model.transferStart = { request in
            calls.append(request)
            return EngineResponse(ok: true, data: EngineData(id: UUID().uuidString))
        }
        try await model.startTransfer(action: copy.action, name: copy.name, source: copy.source, sourceDirectory: copy.sourceDirectory,
                                      destination: .connection(second.id), destinationDirectory: "Copies", replace: false)
        try await model.startTransfer(action: "copy", name: "a", source: move.source, sourceDirectory: move.sourceDirectory,
                                      destination: .local, destinationDirectory: "", replace: false, intent: .download)
        #expect(calls.map { $0.dst?.kind } == ["smb", "local"])
        #expect(calls.allSatisfy { $0.action == "copy" && $0.src?.kind == "smb" && $0.src?.root == "Archive" && $0.replace == false })
        #expect(model.transfers.first?.intent == .download)
    }

    @Test func failedRemovalWithANamesakeCannotConfirmMoveOrRetryAcrossRelaunch() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var attempt = move(to: UUID())
        attempt.destination = .local
        attempt.state = "moving"
        attempt.code = ""
        let file = model.localRoot.appending(path: attempt.name)
        try Data("AB".utf8).write(to: file)
        attempt.sourceVersion = try #require(DownloadDestination.version(at: file))
        let item = EngineItem(name: attempt.name, path: attempt.name, isDir: false, size: 2, hasSize: true)
        var selected = FolderSelection()
        selected.toggle([item], directory: model.localRoot)
        model.transfers = [attempt]
        model.saveTransfers()
        let interrupted = AppModel(isolatedRoot: root)
        let saved = try #require(interrupted.visibleTransfers.first)
        #expect(TransferKind.move.outcome(saved)?.title == "Move Not Confirmed")
        #expect(interrupted.retry(saved) == nil)

        // A replacement can even match the previous size. Model the old
        // engine returning positive existence despite a deletion error.
        try Data("CD".utf8).write(to: file, options: .atomic)
        var polls = 0
        model.transferStatus = { id in
            polls += 1
            return EngineData(id: id, state: "failed", bytes: 2, total: 2, hasTotal: true,
                              error: "private fixture detail", code: "source-delete", sourcePresent: true, destinationExists: true)
        }
        model.transferStart = { _ in Issue.record("Retried an uncertain removal"); return EngineResponse(ok: false) }
        await model.refreshTransfers()
        await model.refreshTransfers()
        #expect(polls == 1)
        for history in [model, AppModel(isolatedRoot: root)] {
            let failed = try #require(history.visibleTransfers.first)
            #expect(failed.state == "failed" && history.activeTransferCount == 0)
            let outcome = try #require(TransferKind.move.outcome(failed))
            #expect(outcome.title == "Move Not Confirmed")
            #expect(outcome.detail == "Check both folders to see whether the original was removed.")
            #expect(!history.canStartRetry(failed) && history.retry(failed) == nil)
            #expect(TransferKind.move.statusSymbol(failed.state).tone == .failure)
            selected.completed(failed, in: FolderRoute(location: .local, path: ""))
            #expect(selected.isEmpty)
        }
        #expect(try Data(contentsOf: file) == Data("CD".utf8))
    }

    @Test func neverInferUploadOrNoDeletionFromMetadataOrGenericVerificationFailure() {
        var job = move(to: UUID())
        job.code = "verification-failed"
        #expect(TransferKind.move.outcome(job)?.detail == "Wharf couldn’t verify the copy, so it didn’t delete the original. Check both folders before trying again.")
        job.code = "source-delete"
        #expect(job.sourcePresent == true && job.destinationExists == true)
        #expect(TransferKind.move.outcome(job)?.title == "Move Not Confirmed")
        #expect(TransferKind.move.outcome(job)?.detail == "Check both folders to see whether the original was removed.")
        job.sourcePresent = false
        #expect(TransferKind.move.outcome(job)?.title == "Move Not Confirmed")
        job.sourcePresent = nil
        #expect(TransferKind.move.outcome(job)?.title == "Move Not Confirmed")
        job.code = "move-copy-unverified"
        job.action = "copy"
        #expect(TransferKind.copy.outcome(job) == nil)
        #expect(TransferKind.move.outcome(job) == nil)
        job.action = "move"
        job.state = "canceled"
        #expect(TransferKind.move.outcome(job) == nil)
    }
}
