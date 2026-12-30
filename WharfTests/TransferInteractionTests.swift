import Foundation
import Testing
@testable import Wharf

@MainActor
struct TransferInteractionTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    private func job(_ state: String, id: String = "fixture", destination: LocationRef = .local) -> TransferJob {
        TransferJob(id: id, action: "copy", name: "notes.txt", source: .local, sourcePath: "notes.txt",
                    sourceLabel: "Device", destination: destination, destinationDirectory: "Drafts",
                    destinationName: "notes.txt", destinationLabel: "Filed", state: state, bytes: 1,
                    total: 2, message: "", code: "", sourcePresent: true, destinationExists: nil,
                    newNames: [], replace: false, started: Date(timeIntervalSinceReferenceDate: 123))
    }

    @Test func sameNameInReplacementFolderHasNeitherLinkNorStaleRoute() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root, isolatedPickedFolder: { _ in root })
        let folder = UUID()
        // Opaque fake bindings, deliberately the same UUID, label, subfolder and leaf.
        model.pickedFolders = [PickedFolder(id: folder, name: "Filed", bookmark: Data("A".utf8))]
        var copy = job("completed", destination: .folder(folder))
        copy.destinationFolderDigest = try #require(model.destinationFolderDigest(copy.destination))
        try FileManager.default.createDirectory(at: root.appending(path: "Drafts"), withIntermediateDirectories: true)
        copy.pickedDirectory = try #require(model.pickedDirectoryBinding(copy.destination, directory: copy.destinationDirectory))
        model.transfers = [copy]
        model.saveTransfers()
        guard case .available(let link) = TransferFolderLink.resolve(copy, in: model) else {
            Issue.record("The original folder should be linked")
            return
        }
        #expect(link.isCurrent(in: model))
        #expect(link.name == "notes.txt")
        #expect(TransferText.showInFolder(copy) == "Show notes.txt in Folder")

        model.pickedFolders[0].bookmark = Data("B".utf8)
        #expect(TransferFolderLink.resolve(copy, in: model) == .unlinked)
        #expect(!link.isCurrent(in: model))
        #expect(TransferFolderLink.unlinkedMessage == "The original destination is no longer linked.")
        model.saveFolders()
        let reopened = AppModel(isolatedRoot: root)
        let saved = try #require(reopened.visibleTransfers.first)
        #expect(saved.destinationFolderDigest == copy.destinationFolderDigest)
        #expect(TransferFolderLink.resolve(saved, in: reopened) == .unlinked)
        #expect(!link.isCurrent(in: reopened))
    }

    @Test func legacyMoveCopyAlsoRechecksDurableInvalidationAndRemoval() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root, isolatedPickedFolder: { _ in root })
        let folder = UUID()
        model.pickedFolders = [PickedFolder(id: folder, name: "Filed", bookmark: Data([1]))]
        var move = job("failed", destination: .folder(folder))
        move.action = "move"
        move.code = "source-delete"
        // Neither legacy form can authorize the current child by name.
        #expect(TransferFolderLink.resolve(move, in: model) == .unlinked)
        move.destinationFolderDigest = try #require(model.destinationFolderDigest(move.destination))
        #expect(TransferFolderLink.resolve(move, in: model) == .unlinked)
        try FileManager.default.createDirectory(at: root.appending(path: "Drafts"), withIntermediateDirectories: true)
        move.pickedDirectory = try #require(model.pickedDirectoryBinding(move.destination, directory: move.destinationDirectory))
        model.transfers = [move]
        guard case .available(let link) = TransferFolderLink.resolve(move, in: model) else {
            Issue.record("A confirmed copy with a failed source delete is revealable")
            return
        }
        model.transfers[0].retryRestriction = .staleLocation
        #expect(TransferFolderLink.resolve(model.transfers[0], in: model) == .unlinked)
        #expect(!link.isCurrent(in: model))
        model.pickedFolders = []
        #expect(TransferFolderLink.resolve(move, in: model) == .unlinked)
        #expect(!link.isCurrent(in: model))
    }

    @Test func aStaleSourceDoesNotUnlinkLocalOutputAndClearedHistoryCannotNavigate() {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var copy = job("completed")
        copy.retryRestriction = .staleLocation
        model.transfers = [copy]
        guard case .available(let link) = TransferFolderLink.resolve(copy, in: model) else {
            Issue.record("Source edits do not change the local destination")
            return
        }
        #expect(link.isCurrent(in: model))
        model.clearFinished()
        #expect(!link.isCurrent(in: model))
        copy.intent = .download
        #expect(TransferFolderLink.resolve(copy, in: model) == .hidden)
    }

    @Test func copyStartErrorLeavesOnlyUnstartedPositionsForTheNextFolder() throws {
        var batch = TransferBatch()
        batch.choices = ["first", "second", "third"].enumerated().map { index, path in
            .init(file: .init(name: "notes.txt", path: path, suggestedName: "notes.txt"),
                  destinationName: "notes \(index + 1).txt")
        }
        batch.begin()
        batch.admitted()
        batch.failedToStart("notes.txt")
        #expect(batch.startError == "Wharf couldn’t start “notes.txt”. Check Transfers for the other files.")
        // Loading a different folder clears the action feedback and all old decisions, not the selection.
        batch.resetDecisions()
        #expect(batch.startError == nil)
        #expect(batch.choices.isEmpty)
        let pending = try #require(batch.remaining)
        #expect(pending.compactMap(\.path) == ["second", "third"])
        #expect(pending.map(\.suggestedName) == ["notes 2.txt", "notes 3.txt"])
        batch.choices = pending.map { .init(file: $0, destinationName: $0.suggestedName) }
        batch.begin()
        batch.failedToStart("notes.txt")
        #expect(batch.startError == "Wharf couldn’t start “notes.txt”.")
        #expect(batch.remaining == pending)
    }

    @Test func openCopyPickerRejectsAReplacedServerRootUntilItIsChosenAgain() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var server = Connection(id: UUID(), name: "Fixture", service: .smb, address: "fixture.invalid", port: nil,
                                user: "", share: "test", startFolder: "Before", guest: true,
                                usesPrivateKey: false, hostKey: "", fingerprint: "")
        let location = LocationRef.connection(server.id)
        model.connections = [server]
        let move = TransferPlan(action: "move", name: "fixture.txt", source: .local, sourceDirectory: "")
        #expect(move.moveUnavailable(at: location))
        let copy = try #require(move.explicitCopyPlan())
        let source = model.localRoot.appending(path: copy.name)
        try Data([7]).write(to: source)
        var requests: [EngineRequest] = []
        model.transferStart = { request in
            requests.append(request)
            return EngineResponse(ok: true, data: EngineData(id: UUID().uuidString))
        }
        var batch = TransferBatch()
        batch.choices = copy.files.map { .init(file: $0, destinationName: $0.name) }
        let open = TransferPickerTarget(location, in: model)
        try #require(open.isCurrent(in: model))
        // Reinstall the same ID via upsert without touching a saved icon or credentials.
        model.connections = []
        #expect(!open.isCurrent(in: model))
        server.startFolder = "After"
        try model.upsert(server, password: nil, keyPEM: nil, passphrase: nil)
        #expect(model.isWritableDestination(location))
        #expect(!open.isCurrent(in: model))
        let stale = batch.begin(from: copy.source, to: open, directory: "Drafts", selected: nil, in: model)
        #expect(!stale && batch.choices.isEmpty && batch.remaining == nil && !batch.hasStarted)
        #expect(model.transfers.isEmpty && requests.isEmpty)

        let fresh = TransferPickerTarget(location, in: model)
        batch.choices = copy.files.map { .init(file: $0, destinationName: $0.name) }
        let admitted = batch.begin(from: copy.source, to: fresh, directory: "Drafts", selected: nil, in: model)
        try #require(admitted)
        try await model.startTransfer(action: copy.action, name: copy.name, source: copy.source, sourceDirectory: copy.sourceDirectory,
                                      destination: fresh.location, destinationDirectory: "Drafts", replace: false)
        #expect(requests.count == 1)
        #expect(requests.first?.action == "copy" && requests.first?.dst?.root == "After/Drafts")
        #expect(try Data(contentsOf: source) == Data([7]))
    }

    @Test(arguments: ["copy", "move"])
    func onlyTheInitiatingPickerStaysMountedWhileRetryIsReserved(_ action: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var previous = job("failed")
        previous.action = action
        let source = model.localRoot.appending(path: previous.name)
        try Data([1, 2]).write(to: source)
        previous.sourceVersion = try #require(DownloadDestination.version(at: source))
        let prior = previous
        model.transfers = [prior]
        let plan = try #require(model.retry(prior))
        let revision = model.placeRevisions[prior.source]
        try FileManager.default.createDirectory(at: model.localRoot.appending(path: "Drafts"), withIntermediateDirectories: true)
        let selected = try #require(model.pickedDirectoryBinding(.local, directory: "Drafts"))
        var calls = 0
        model.transferStart = { [weak model] _ in
            let model = try #require(model)
            calls += 1
            try #require(calls == 1)
            await Task.yield()
            // A redraw after reservation cannot enable another request, but
            // the initiating sheet must still receive the failed-start result.
            #expect(!model.canStartRetry(prior) && !plan.hasCurrentSource(in: model))
            #expect(plan.canPresentPicker(in: model, sourceRevision: revision, pendingRetry: prior.attempt))
            #expect(!plan.canPresentPicker(in: model, sourceRevision: revision, pendingRetry: nil))
            #expect(!plan.canPresentPicker(in: model, sourceRevision: UUID(), pendingRetry: prior.attempt))
            await #expect(throws: EngineFailure.self) {
                try await model.startTransfer(action: action, name: prior.name, source: prior.source, sourceDirectory: "",
                                              destination: .local, destinationDirectory: "", replace: false,
                                              destinationName: "duplicate.txt", sourcePath: prior.sourcePath, retrying: prior)
            }
            return EngineResponse(ok: false, code: "exists")
        }
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: action, name: prior.name, source: prior.source, sourceDirectory: "",
                                          destination: .local, destinationDirectory: "Drafts", replace: false,
                                          sourcePath: prior.sourcePath, retrying: prior, pickedDirectory: selected)
        }
        #expect(calls == 1 && model.transfers == [prior])
        #expect(plan.hasCurrentSource(in: model))
        #expect(plan.canPresentPicker(in: model, sourceRevision: revision, pendingRetry: nil))
        #expect(try Data(contentsOf: source) == Data([1, 2]))
    }

    @Test func pendingPresentationNeverRestoresAnUnverifiedDownloadOwner() {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let server = Connection(id: UUID(), name: "Fixture", service: .smb, address: "fixture.invalid", port: nil,
                                user: "", share: "test", startFolder: "", guest: true,
                                usesPrivateKey: false, hostKey: "", fingerprint: "")
        model.connections = [server]
        var prior = job("failed", id: "telegram-fixture")
        prior.source = .connection(server.id)
        prior.intent = .download
        let plan = TransferPlan.retrying(prior)
        #expect(model.allowsFolderRoute(prior.source))
        #expect(!plan.canPresentPicker(in: model, sourceRevision: nil, pendingRetry: prior.attempt))
    }

    @Test func changedSourceWhileRetryIsOpenRequiresReselectionAndNeverDispatches() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var copy = job("failed")
        let file = model.localRoot.appending(path: copy.name)
        try Data("A".utf8).write(to: file)
        copy.sourceVersion = try #require(DownloadDestination.version(at: file))
        model.transfers = [copy]
        let plan = try #require(model.retry(copy))
        #expect(plan.hasCurrentSource(in: model))
        try Data("B".utf8).write(to: file, options: .atomic)
        #expect(!plan.hasCurrentSource(in: model))
        #expect(model.retry(copy) == nil)
        #expect(TransferText.reselectFile == "Choose the file again from its original location.")
        model.transferStart = { _ in
            Issue.record("An unverified source reached the engine")
            return EngineResponse(ok: false)
        }
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: plan.action, name: plan.name, source: plan.source,
                                          sourceDirectory: plan.sourceDirectory, destination: .local,
                                          destinationDirectory: "Drafts", replace: false,
                                          sourcePath: plan.files.first?.path, retrying: plan.retryJob)
        }
        copy.sourceVersion = nil
        model.transfers = [copy]
        #expect(!model.canStartRetry(copy))
        #expect(model.retry(copy) == nil)
        #expect(!TransferPlan.retrying(copy).hasCurrentSource(in: model))
    }

    @Test func cancellationIsSingleFlightUntilTheEngineConfirmsTheResult() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let active = job("waiting")
        model.transfers = [active]
        var requests = 0
        model.transferCancel = { [weak model] id in
            requests += 1
            if requests == 1 {
                #expect(model?.transferCancellations[active.attempt] == .requesting)
                await model?.cancel(active) // A second tap while the first request is suspended.
            }
            return EngineResponse(ok: true, data: EngineData(id: id))
        }
        model.transferStatus = { EngineData(id: $0, state: "copying") }
        await model.cancel(active)
        await model.cancel(active) // Acknowledged, but not yet confirmed by status.
        #expect(requests == 1)
        #expect(model.transferCancellations[active.attempt] == .awaitingStatus)
        #expect(model.transfers.first?.state == "copying")
        #expect(!model.hasFinishedTransfers)
        model.transferStatus = { EngineData(id: $0, state: "canceled") }
        await model.refreshTransfers()
        #expect(model.transferCancellations.isEmpty)
        #expect(model.transfers.first?.state == "canceled")
        #expect(model.hasFinishedTransfers)
    }

    @Test func rejectedOrUnconfirmedCancelRemainsRecoverable() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let active = job("copying")
        model.transfers = [active]
        var requests = 0
        model.transferCancel = { id in
            requests += 1
            if requests == 1 { throw EngineFailure(code: "other", message: "fixture", data: nil) }
            return EngineResponse(ok: true, data: EngineData(id: id))
        }
        model.transferStatus = { EngineData(id: $0, state: "copying") }
        await model.cancel(active)
        #expect(model.transferCancellations[active.attempt] == .failed)
        #expect(model.transfers.first?.state == "copying")
        model.transferStatus = { _ in nil }
        await model.cancel(active)
        #expect(model.transferCancellations[active.attempt] == .failed)
        #expect(model.transfers.first?.state == "copying")
        model.transferStatus = { EngineData(id: $0, state: "canceled") }
        await model.cancel(active)
        #expect(requests == 3)
        #expect(model.transferCancellations.isEmpty)
        #expect(model.transfers.first?.state == "canceled")
    }

    @Test(arguments: ["completed", "moving", "failed"])
    func completionOrMoveCommitWinsARaceWithCancel(_ state: String) async {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var active = job("copying")
        active.action = "move"
        model.transfers = [active]
        var requests = 0
        model.transferStatus = { EngineData(id: $0, state: state) }
        model.transferCancel = { [weak model] _ in
            requests += 1
            await model?.refreshTransfers()
            throw EngineFailure(code: "finishing", message: "fixture", data: nil)
        }
        await model.cancel(active)
        await model.cancel(active)
        #expect(requests == 1)
        #expect(model.transfers.first?.state == state)
        #expect(model.transferCancellations.isEmpty)
        #expect(model.hasFinishedTransfers == (state != "moving"))
    }

    @Test func clearFinishedRequiresAVisibleTerminalRowOrFinishedCacheJob() {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        #expect(!model.hasFinishedTransfers)
        let active = ["waiting", "copying", "moving"].map { job($0, id: $0) }
        model.transfers = active
        #expect(!model.hasFinishedTransfers)
        model.offlineCacheJob = OfflineCacheJob(id: UUID(), file: nil, name: "fixture.m4a", scope: "fixture",
                                                fixture: .init(path: "fixture.m4a", bytes: 2, sha256: "fixture"), state: .checking)
        #expect(!model.hasFinishedTransfers)
        model.transfers += ["completed", "canceled", "failed"].map { job($0, id: $0) }
        #expect(model.hasFinishedTransfers)
        model.clearFinished()
        #expect(model.transfers == active)
        #expect(model.offlineCacheJob?.active == true)
        #expect(!model.hasFinishedTransfers)
        model.transfers = []
        #expect(!model.hasFinishedTransfers)
        model.offlineCacheJob?.state = .completed
        #expect(model.hasFinishedTransfers)
        model.clearFinished()
        #expect(model.offlineCacheJob == nil)
        #expect(!model.hasFinishedTransfers)
    }
}
