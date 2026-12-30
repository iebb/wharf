import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Wharf

@MainActor
struct ShareImportTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var inbox: URL { root.appendingPathComponent("inbox") }

    private func makeFiles(_ names: [String]) throws -> [ShareItem] {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try names.map { name in
            let file = root.appendingPathComponent(name)
            try Data(name.utf8).write(to: file)
            return ShareItem(name: name, size: nil, file: file, kind: .other)
        }
    }

    private func chat(writable: Bool = true) -> ShareDestination {
        var target = ShareDestination.top(.connection(UUID()), placeName: "Fake", kind: .telegram)
        target.path = "fake"
        target.chat = .init(kind: .group, canSend: writable, accountID: 101)
        target.chatTitle = "Test Group"
        return target
    }

    /// Cancel after publication but before the first poll. A directory diff isn't proof of ownership.
    @Test(arguments: ["completed", "canceled", "failed"])
    func stopNeverDeletesAFinalName(_ state: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try #require(makeFiles(["source"]).first?.file)
        let output = root.appendingPathComponent("report.txt")
        let bytes = Data((state == "completed" ? "source" : "another writer").utf8)
        var commands: [String] = []
        let save = Task { @MainActor in
            try await EngineShareBackend.transfer(file, as: output.lastPathComponent, replacing: nil,
                                                 to: EngineSpec(kind: "local", root: root.path), progress: { _, _ in }) { request in
                commands.append(request.op)
                var data = EngineData(id: "temporary")
                switch request.op {
                case "transferStart":
                    try bytes.write(to: output)
                    withUnsafeCurrentTask { $0?.cancel() }
                case "transferStatus":
                    data.state = state
                    data.destinationExists = true
                    data.newNames = [output.lastPathComponent]
                case "delete": try FileManager.default.removeItem(at: output)
                default: break
                }
                return EngineResponse(ok: true, data: data)
            }
        }
        do {
            try await save.value
            #expect(state == "completed")
        } catch is CancellationError {
            #expect(state != "completed")
        }
        #expect(commands == ["transferStart", "transferCancel", "transferStatus"])
        #expect(try Data(contentsOf: output) == bytes)
    }

    @Test func lostTerminalStatusIsNotAConfirmedSaveOrARetry() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try makeFiles(["A"])
        let file = try #require(items.first?.file)
        do {
            try await EngineShareBackend.transfer(file, as: "A", replacing: nil,
                                                  to: EngineSpec(kind: "local", root: root.path), progress: { _, _ in }) { request in
                if request.op == "transferStatus" { throw CocoaError(.fileReadUnknown) }
                return EngineResponse(ok: true, data: EngineData(id: "test"))
            }
            Issue.record("The terminal poll failed; the save was not confirmed.")
        } catch let failure as EngineFailure {
            #expect(failure.code == "save-unconfirmed")
            let fake = FakeShareBackend()
            fake.onSave = { throw failure }
            let model = ShareSheetModel(backend: fake, items: items) { _ in }
            model.primaryTapped()
            try await settle(model)
            #expect(model.session.phase == .partlyFailed)
            #expect(model.session.pending.isEmpty)
            #expect(!model.session.showsTryAgain)
            #expect(model.session.savedCount == 0)
            #expect(model.failureNote == "Check the folder before saving this file again.")
        }
    }

    @Test func completionBeatsStopOnTheLastFile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        let items = try makeFiles(["A"])
        let model = ShareSheetModel(backend: fake, items: items) { _ in }
        fake.onSave = { [weak model] in model?.stop() }
        model.primaryTapped()
        try await settle(model)
        #expect(model.session.phase == .saved)
        #expect(model.savedDestination == model.destination)
        #expect(model.session.pending.isEmpty)
        #expect(model.primaryTitle == "Done")
        #expect(model.primaryEnabled)
    }

    @Test func canceledTransferIsNotFalseSuccess() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        let items = try makeFiles(["A", "B"])
        let model = ShareSheetModel(backend: fake, items: items) { _ in }
        fake.onSave = { throw CancellationError() }
        model.primaryTapped()
        try await settle(model)
        #expect(model.session.phase == .ready)
        #expect(model.session.pending == items.map(\.id))
    }

    private func partialBatch(_ fake: FakeShareBackend) async throws -> ShareSheetModel {
        fake.existing = ["B"]
        fake.failOnce = ["C"]
        let items = try makeFiles(["A", "B", "C"])
        let model = ShareSheetModel(backend: fake, items: items) { _ in }
        model.primaryTapped()
        try await settle(model)
        #expect(model.session.phase == .partlyFailed)
        #expect(model.session.pending == [items[2].id])
        #expect(model.failureNote == "1 saved, 1 skipped, 1 failed.")
        #expect(fake.saves == ["North/A", "North/C"])
        return model
    }

    @Test func retryInAnotherFolderLeavesSkippedItemsOut() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        let model = try await partialBatch(fake)
        fake.existing = []
        model.choose(.top(.folder(UUID()), placeName: "South", kind: .files))
        model.primaryTapped()
        try await settle(model)
        #expect(fake.saves == ["North/A", "North/C", "South/C"])
        #expect(model.session.savedCount == 2)
        #expect(model.session.phase == .saved)
        #expect(model.mixedSummary == "2 saved, 1 skipped.")
        #expect(model.outcomeAnnouncement == "2 saved, 1 skipped.")
        #expect(model.session.status(model.items[1].id) == .skipped)
        let receipts = model.items.compactMap { item in
            model.session.receipts[item.id].map { ShareText.savedRow($0, original: item.name) }
        }
        #expect(receipts == ["Saved to “North”", "Saved to “South”"])
    }

    @Test func skippingEveryConflictDoesNotClaimASave() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        fake.existing = ["A", "B"]
        var completion: Bool?
        let model = ShareSheetModel(backend: fake, items: try makeFiles(["A", "B"])) { completion = $0 }
        model.primaryTapped()
        try await settle(model)
        #expect(fake.saves.isEmpty)
        #expect(model.session.savedCount == 0)
        #expect(model.session.pending.isEmpty)
        #expect(model.outcomeAnnouncement == "All items skipped.")
        #expect(model.primaryTitle == "Done")
        model.primaryTapped()
        #expect(completion == false)
    }

    private func nextConflict(_ model: ShareSheetModel) async throws -> ShareConflict {
        let deadline = ContinuousClock.now + .seconds(3)
        while model.busy && model.conflict == nil && ContinuousClock.now < deadline { await Task.yield() }
        return try #require(model.conflict)
    }

    @Test func replacementChangesWhileAnsweringTheNextConflict() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        let items = try makeFiles(["A", "B"])
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let target = inbox.appendingPathComponent("A")
        try Data("first".utf8).write(to: target)
        try Data("other".utf8).write(to: inbox.appendingPathComponent("B"))
        fake.localDirectory = inbox
        fake.existing = ["A", "B"]
        let model = ShareSheetModel(backend: fake, items: items) { _ in }
        model.primaryTapped()
        let first = try await nextConflict(model)
        #expect(first.name == "A")
        #expect(first.canReplace)
        model.answer(.replace)
        let second = try await nextConflict(model)
        #expect(second.name == "B")
        try Data("newer".utf8).write(to: target, options: .atomic)
        model.answer(.skip)
        try await settle(model)
        #expect(try Data(contentsOf: target) == Data("newer".utf8))
        #expect(fake.saves.isEmpty)
        #expect(model.session.pending == [items[0].id])
        #expect(model.session.status(items[1].id) == .skipped)

        // A retry needs a new choice for the newly observed version.
        model.primaryTapped()
        let retry = try await nextConflict(model)
        #expect(retry.canReplace)
        #expect(fake.saves.isEmpty)
        model.answer(.replace)
        try await settle(model)
        #expect(try Data(contentsOf: target) == Data("A".utf8))
        #expect(fake.saves == ["North/A"])
    }

    @Test func inPlaceEditRejectsTheApprovedVersionBeforeDispatch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try makeFiles(["Source", "Target"])
        let source = try #require(files[0].file)
        let target = try #require(files[1].file)
        let approval = try #require(ShareReplacement.inspect("Target", in: root).approval)
        let handle = try FileHandle(forWritingTo: target)
        try handle.write(contentsOf: Data("Edited".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: target.path)
        var dispatched = false
        do {
            try await EngineShareBackend.transfer(source, as: "Target", replacing: approval,
                                                  to: EngineSpec(kind: "local", root: root.path), progress: { _, _ in }) { _ in
                dispatched = true
                throw CocoaError(.fileWriteUnknown)
            }
            Issue.record("A stale approval unexpectedly succeeded.")
        } catch is ShareReplacement.Changed {}
        #expect(!dispatched)
        #expect(try Data(contentsOf: target) == Data("Edited".utf8))
    }

    @Test func reservedOutputDoesNotOfferAnotherReplaceForTheSameName() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        var items = try makeFiles(["A", "B"])
        items[1].name = "A"
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: inbox.appendingPathComponent("A"))
        fake.localDirectory = inbox
        fake.existing = ["A"]
        let model = ShareSheetModel(backend: fake, items: items) { _ in }
        model.primaryTapped()
        let first = try await nextConflict(model)
        #expect(first.canReplace)
        model.answer(.replace)
        let second = try await nextConflict(model)
        #expect(!second.canReplace)
        #expect(second.collision.detail == "Another file in this selection has the same name.")
        model.answer(.cancel)
        try await settle(model)
        #expect(fake.saves.isEmpty)
        #expect(model.session.pending == items.map(\.id))
    }

    @Test func unverifiedTargetsNeverOfferOrAcceptReplace() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        let items = try makeFiles(["A"])
        fake.existing = ["A"]
        let model = ShareSheetModel(backend: fake, items: items) { _ in }
        model.choose(.top(.connection(UUID()), placeName: "Fake", kind: .smb))
        model.primaryTapped()
        let prompt = try await nextConflict(model)
        #expect(!prompt.canReplace)
        model.answer(.replace)
        try await settle(model)
        #expect(fake.saves.isEmpty)
    }

    @Test func directoryCollisionNeverOffersReplace() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        let items = try makeFiles(["A"])
        try FileManager.default.createDirectory(at: inbox.appendingPathComponent("A"), withIntermediateDirectories: true)
        fake.localDirectory = inbox
        fake.existing = ["A"]
        let model = ShareSheetModel(backend: fake, items: items) { _ in }
        model.primaryTapped()
        let prompt = try await nextConflict(model)
        #expect(!prompt.canReplace)
        model.answer(.keepBoth)
        try await settle(model)
        #expect(fake.saves == ["North/A 2"])
    }

    @Test func keepBothNamesTheActualFileInTheReceipt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        fake.existing = ["Report.pdf"]
        let items = try makeFiles(["Report.pdf"])
        let model = ShareSheetModel(backend: fake, items: items) { _ in }
        model.primaryTapped()
        try await settle(model, conflict: .keepBoth)
        let receipt = try #require(model.session.receipts[items[0].id])
        #expect(ShareText.savedRow(receipt, original: items[0].name) == "Saved as “Report 2.pdf” in “North”")
        #expect(fake.saves == ["North/Report 2.pdf"])
    }

    @Test func unreadableRecentRequiresFreshChoiceWithoutOverwritingHistory() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try makeFiles(["new.txt"])
        let device = root.appending(path: "Device", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: device, withIntermediateDirectories: false)
        let history = root.appending(path: ShareRecents.fileName)
        let backend = EngineShareBackend(deviceName: "Device", loadPlaces: { SharedPlaces() },
            readRecents: { ShareRecents.load(from: history) }, writeRecents: { _ in Issue.record("Overwrote unreadable history") },
            localRoot: device)
        let firstUse = try #require(backend.initialDestination())
        #expect(firstUse.location == .local)
        let unreadable = Data("[{\"unknownDestination\":true}]".utf8)
        try unreadable.write(to: history)
        let sheet = ShareSheetModel(backend: backend, items: items) { _ in }
        #expect(sheet.destination == nil && !sheet.primaryEnabled && backend.recents().isEmpty)
        sheet.primaryTapped()
        try await settle(sheet)
        #expect(try FileManager.default.contentsOfDirectory(atPath: device.path).isEmpty)
        sheet.choose(try #require(backend.places().locations.first?.destination))
        sheet.primaryTapped()
        try await settle(sheet)
        #expect(sheet.session.receipts[items[0].id]?.destination == firstUse)
        #expect(try Data(contentsOf: device.appending(path: "new.txt")) == Data("new.txt".utf8))
        #expect(try Data(contentsOf: history) == unreadable)
    }

    @Test func changedChatOrOwnerDuringConfirmationCannotStage() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try makeFiles(["A"])
        let original = chat()
        var owner = original, other = original, renamed = original, readOnly = original
        owner.chat?.accountID = 202
        other.path = "other"
        renamed.chatTitle = "New title"
        readOnly.chat?.canSend = false
        for changed in [owner, other, renamed, readOnly] {
            let fake = FakeShareBackend()
            fake.inbox = inbox
            let sheet = ShareSheetModel(backend: fake, items: items) { _ in }
            sheet.choose(original)
            sheet.primaryTapped()
            try #require(sheet.confirmSend)
            fake.updatedChoice = changed
            sheet.confirmTelegramSend()
            #expect(!sheet.confirmSend && sheet.destination == nil && !sheet.primaryEnabled)
            #expect(fake.handOffs.isEmpty && sheet.session.pending == [items[0].id])
            #expect(!FileManager.default.fileExists(atPath: inbox.path))
        }
    }

    @Test func stagingRequiresAPositiveOwnerAndATelegramConnection() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try makeFiles(["A"])
        let valid = chat()
        var missing = valid, zero = valid, negative = valid, local = valid, wrongKind = valid
        missing.chat?.accountID = nil
        zero.chat?.accountID = 0
        negative.chat?.accountID = -1
        local.location = .local
        wrongKind.kind = .smb
        for invalid in [missing, zero, negative, local, wrongKind] {
            #expect(throws: EngineFailure.self) { try EngineShareBackend.stage(items, to: invalid, in: inbox) }
            #expect(!FileManager.default.fileExists(atPath: inbox.path))
        }
        try EngineShareBackend.stage(items, to: valid, in: inbox)
        #expect(ShareHandoff.records(in: inbox).map(\.destination) == [valid])
    }

    @Test func canceledAndStaleConfirmationsCannotHandOff() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        let model = ShareSheetModel(backend: fake, items: try makeFiles(["A"])) { _ in }
        model.choose(chat())
        model.primaryTapped()
        model.cancelTelegramSend()
        model.confirmTelegramSend()
        model.primaryTapped()
        model.choose(chat())
        model.confirmTelegramSend()
        var forum = chat()
        forum.chat?.kind = .forum
        model.choose(forum)
        #expect(!model.primaryEnabled)
        #expect(model.destinationNote == "Choose a topic to send files.")
        model.primaryTapped()
        #expect(!model.confirmSend)
        #expect(fake.handOffs.isEmpty)
    }

    @Test func readOnlyRetryIsBlockedEvenIfTappedDirectly() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        let model = try await partialBatch(fake)
        model.choose(chat(writable: false))
        #expect(model.primaryTitle == "Send")
        #expect(!model.primaryEnabled)
        model.primaryTapped()
        try await settle(model)
        #expect(!model.confirmSend)
        model.confirmTelegramSend()
        #expect(fake.saves == ["North/A", "North/C"])
        #expect(fake.handOffs.isEmpty)
        #expect(model.session.phase == .partlyFailed)
    }

    @Test func stopBeforeLastFileRetainsCompletedAndSkippedRows() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        fake.existing = ["B"]
        let items = try makeFiles(["A", "B", "C"])
        let model = ShareSheetModel(backend: fake, items: items) { _ in }
        fake.onSave = { [weak model] in model?.stop() }
        model.primaryTapped()
        try await settle(model)
        #expect(model.session.phase == .ready)
        #expect(model.session.pending == [items[2].id])
        model.choose(chat())
        model.primaryTapped()
        #expect(model.confirmSend)
        #expect(model.sendNames == ["C"])
        #expect(fake.saves == ["North/A"])
        #expect(fake.handOffs.isEmpty)
    }

    @Test func retryToChatNeedsConfirmationForOnlyTheFailedFile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        let model = try await partialBatch(fake)
        model.choose(chat())
        #expect(model.primaryTitle == "Send")
        model.primaryTapped()
        try await settle(model)
        #expect(model.confirmSend)
        #expect(model.sendNames == ["C"])
        #expect(fake.saves == ["North/A", "North/C"])
        #expect(fake.handOffs.isEmpty)
        model.confirmTelegramSend()
        model.confirmTelegramSend()
        #expect(fake.handOffs == [["C"]])
        #expect(model.session.phase == .continuing)
        #expect(model.session.status(model.items[1].id) == .skipped)
        #expect(model.session.status(model.items[2].id) == .handedOff)
    }

    @Test func failedHandoffNeedsANewConfirmation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        fake.failHandoff = true
        let model = ShareSheetModel(backend: fake, items: try makeFiles(["A"])) { _ in }
        model.choose(chat())
        model.primaryTapped()
        model.confirmTelegramSend()
        #expect(model.session.phase == .partlyFailed)
        #expect(fake.handOffs == [["A"]])
        fake.failHandoff = false
        model.primaryTapped()
        try await settle(model)
        #expect(model.confirmSend)
        #expect(fake.saves.isEmpty)
        #expect(fake.handOffs == [["A"]])
        model.confirmTelegramSend()
        #expect(model.session.phase == .continuing)
        #expect(fake.handOffs == [["A"], ["A"]])
    }

    @Test func handoffRejectsTheEntireBatchIfAnItemIsMissing() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var items = try makeFiles(["A", "B"])
        items[1].file = nil
        #expect(throws: (any Error).self) { try EngineShareBackend.stage(items, to: chat(), in: inbox) }
        #expect(ShareHandoff.records(in: inbox).isEmpty)
        #expect(try Data(contentsOf: root.appendingPathComponent("A")) == Data("A".utf8))
    }

    // Build and consume providers in one isolation domain. Only URLs and
    // immutable staging results cross the test's main-actor boundary.
    private nonisolated static func load(_ inputs: [(String, URL?)]) async -> [ShareItem] {
        let providers = inputs.map { provider($0.0, file: $0.1) }
        return await ShareItemLoader.load(providers)
    }

    private nonisolated static func provider(_ name: String, file: URL?) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = name
        let type = name.hasSuffix(".pdf") ? UTType.pdf : .plainText
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { callback in
            callback(file, false, file == nil ? CocoaError(.fileReadUnknown) : nil)
            return nil
        }
        return provider
    }

    @Test func providerFailuresStayVisibleAlongsideBothDistinctCopies() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = try makeFiles(["one.txt", "two.txt"])
        let items = await Self.load([("note.txt", sources[0].file), ("bad.pdf", nil), ("note.txt", sources[1].file)])
        defer { removeCopies(items) }
        #expect(items.map(\.name) == ["note.txt", "bad.pdf", "note 2.txt"])
        #expect(try items.compactMap(\.file).map { try Data(contentsOf: $0) } == [Data("one.txt".utf8), Data("two.txt".utf8)])
        let fake = FakeShareBackend()
        let model = ShareSheetModel(backend: fake, items: items) { _ in }
        #expect(model.intakeNotice == "Wharf couldn’t read 1 of 3 items. Only the other 2 are included.")
        #expect(model.session.unreadableCount == 1)
        #expect(model.session.retryable.isEmpty)
        #expect(model.session.pending.count == 2)
        fake.failOnce = ["note 2.txt"]
        model.primaryTapped()
        try await settle(model)
        #expect(model.failureNote == "1 saved, 1 failed, 1 couldn’t be read.")
        model.primaryTapped()
        try await settle(model)
        #expect(model.mixedSummary == "2 saved, 1 couldn’t be read.")
        #expect(fake.saves == ["North/note.txt", "North/note 2.txt", "North/note 2.txt"])

        let handoff = ShareSheetModel(backend: fake, items: items) { _ in }
        handoff.choose(chat())
        handoff.primaryTapped()
        #expect(handoff.sendNames == ["note.txt", "note 2.txt"])
        fake.inbox = inbox
        handoff.confirmTelegramSend()
        #expect(handoff.mixedSummary == "1 couldn’t be read.")
        #expect(handoff.session.phase == .continuing)
        let record = try #require(ShareHandoff.records(in: inbox).first)
        #expect(record.entries.map(\.file) == ["note.txt", "note 2.txt"])
        let copies = try record.entries.map { try Data(contentsOf: record.folder(in: inbox).appendingPathComponent($0.file)) }
        #expect(copies == [Data("one.txt".utf8), Data("two.txt".utf8)])
    }

    @Test func onlyOneReadableFileIsEligibleForHandoff() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try makeFiles(["only.pdf"]).first?.file
        let items = await Self.load([("", nil), ("only.pdf", file), ("bad.pdf", nil)])
        defer { removeCopies(items) }
        let fake = FakeShareBackend()
        let model = ShareSheetModel(backend: fake, items: items) { _ in }
        #expect(model.intakeNotice == "Wharf couldn’t read 2 of 3 items. Only the other item is included.")
        model.choose(chat())
        model.primaryTapped()
        #expect(model.sendNames == ["only.pdf"])
        model.confirmTelegramSend()
        #expect(fake.handOffs == [["only.pdf"]])
    }

    @Test func allFailedProvidersDoNotLookLikeAnEmptyShare() async {
        let items = await Self.load([("A.pdf", nil), ("B.pdf", nil)])
        var completed: Bool?
        let model = ShareSheetModel(backend: FakeShareBackend(), items: items) { completed = $0 }
        #expect(model.items.map(\.name) == ["A.pdf", "B.pdf"])
        #expect(model.noneReadable)
        #expect(model.readErrorTitle == "Couldn’t Read These Items")
        #expect(model.readErrorDetail == "Try sharing them again from the original app.")
        #expect(model.session.pending.isEmpty)
        #expect(model.session.unreadableCount == 2)
        #expect(model.primaryTitle == "Close")
        model.primaryTapped()
        #expect(completed == false)
    }

    @Test func singleUnreadableCanBeSharedAgainFromTheOriginalApp() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeShareBackend()
        let unreadable = await Self.load([("B.pdf", nil)])
        let failed = ShareSheetModel(backend: fake, items: unreadable) { _ in }
        #expect(failed.noneReadable)
        #expect(failed.readErrorTitle == "Couldn’t Read This Item")
        #expect(failed.readErrorDetail == "Try sharing it again from the original app.")
        #expect(failed.primaryTitle == "Close")
        #expect(failed.session.pending.isEmpty)
        let file = try makeFiles(["B.pdf"]).first?.file
        let readable = await Self.load([("B.pdf", file)])
        defer { removeCopies(readable) }
        let recovered = ShareSheetModel(backend: fake, items: readable) { _ in }
        #expect(!recovered.noneReadable)
        #expect(recovered.intakeNotice == nil)
        recovered.primaryTapped()
        try await settle(recovered)
        #expect(fake.saves == ["North/B.pdf"])
        #expect(recovered.session.savedCount == 1)
    }

    @Test func topLevelIsAnnouncedOnceAndSubfoldersKeepThePath() {
        for title in ["On My iPhone", "On My iPad"] {
            var target = ShareDestination.top(.local, placeName: title, kind: .device)
            #expect(ShareText.destinationDetail(target) == nil)
            #expect(ShareText.destinationLabel(target) == "Save To, " + title)
            target.folders = ["Reports", "May"]
            #expect(ShareText.destinationDetail(target) == title + " › Reports › May")
            #expect(ShareText.destinationLabel(target) == "Save To, May, " + title + " › Reports › May")
        }
    }

    @Test func providerPathIsNotAPathInsideTheStagingFolder() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try makeFiles(["calendar.pdf"]).first?.file
        let items = await Self.load([("May/June.pdf", file)])
        defer { removeCopies(items) }
        let item = try #require(items.first)
        let staged = try #require(item.file)
        #expect(NameRules.problem(for: item.name) == nil)
        #expect(item.name.hasSuffix(".pdf"))
        #expect(try Data(contentsOf: staged) == Data("calendar.pdf".utf8))
    }

    private func removeCopies(_ items: [ShareItem]) {
        for file in items.compactMap(\.file) {
            let parent = file.deletingLastPathComponent().deletingLastPathComponent()
            if parent.lastPathComponent.hasPrefix("SaveToWharf-") { try? FileManager.default.removeItem(at: parent) }
        }
    }

    private func settle(_ model: ShareSheetModel, conflict: ShareSheetModel.ConflictAnswer = .skip) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while model.busy && ContinuousClock.now < deadline {
            if model.conflict != nil { model.answer(conflict) }
            await Task.yield()
        }
        try #require(!model.busy)
    }
}

@MainActor
private final class FakeShareBackend: ShareBackend {
    let deviceName = "North"
    var existing: Set<String> = []
    var failOnce: Set<String> = []
    var onSave: (() throws -> Void)?
    var saves: [String] = []
    var handOffs: [[String]] = []
    var failHandoff = false
    var updatedChoice: ShareDestination?
    var inbox: URL?
    func currentChoice(_ destination: ShareDestination) -> ShareDestination? { updatedChoice ?? destination }
    var localDirectory: URL?
    func replacementDirectory(in destination: ShareDestination) -> URL? { localDirectory }
    func places() -> SharePlaceList { SharePlaceList() }
    func recents() -> [ShareDestination] { [] }
    func remember(_ destination: ShareDestination) {}
    func folders(in destination: ShareDestination) async throws -> [ShareFolderEntry] { [] }
    func existingNames(in destination: ShareDestination) async throws -> Set<String> { existing }
    func icon(for destination: ShareDestination) -> PlaceIcon { .kind }
    func save(_ item: ShareItem, as name: String, replace: Bool, to destination: ShareDestination,
              progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws {
        saves.append(destination.folderName + "/" + name)
        if failOnce.remove(name) != nil { throw CocoaError(.fileWriteUnknown) }
        if replace, let file = item.file, let localDirectory {
            try Data(contentsOf: file).write(to: localDirectory.appendingPathComponent(name))
        }
        try onSave?()
    }
    func handOff(_ items: [ShareItem], to destination: ShareDestination) throws {
        handOffs.append(items.map(\.name))
        if failHandoff { throw CocoaError(.fileWriteUnknown) }
        if let inbox { try EngineShareBackend.stage(items, to: destination, in: inbox) }
    }
}
