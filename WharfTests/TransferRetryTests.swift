import Foundation
import Testing
import WharfTelegram
@testable import Wharf

@MainActor
@Suite(.serialized)
struct TransferRetryTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let name = "Report.txt"

    private func job(_ state: String = "failed", action: String = "copy") -> TransferJob {
        TransferJob(id: UUID().uuidString, action: action, name: name, source: .local, sourcePath: name,
                    sourceLabel: "Source", destination: .local, destinationDirectory: "Output", destinationName: name,
                    destinationLabel: "Device", state: state, bytes: 0, total: nil, message: "", code: "",
                    sourcePresent: true, destinationExists: false, newNames: [], replace: false)
    }

    private func connection(_ service: Service) -> Connection {
        Connection(id: UUID(), name: "Fixture", service: service, address: "fixture.invalid", port: nil,
                   user: "", share: "", startFolder: "A", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")
    }

    @Test func retryCopyKeepsBothExactTelegramMessagesAfterRelaunch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let telegram = connection(.telegram)
        model.connections = [telegram]
        model.saveConnections()
        let chat = TelegramFolder(peer: TelegramPeer(kind: .user, id: 19))
        let directory = try TelegramRoute.folder(chat).component()
        let paths = try [17, 18].map { try TelegramRoute.media(TelegramMediaID(folder: chat, messageID: $0)).appending(to: directory) }
        for path in paths {
            var copy = job()
            copy.source = .connection(telegram.id)
            copy.sourcePath = path
            model.transfers.append(copy)
        }
        model.saveTransfers()
        let relaunched = AppModel(isolatedRoot: root)
        let plans = relaunched.transfers.filter { relaunched.canRetry($0) }.map(TransferPlan.retrying)
        #expect(plans.map(\.sourceDirectory) == [directory, directory])
        #expect(plans.flatMap(\.files).map(\.name) == [name, name])
        #expect(plans.flatMap(\.files).compactMap(\.path) == paths)
        var requested: [String] = []
        relaunched.transferStart = { request in
            #expect(request.expectedCopyFile == nil)
            requested.append((request.src?.root ?? "") + "/" + (request.srcPath ?? ""))
            return EngineResponse(ok: true, data: EngineData(id: UUID().uuidString))
        }
        for (i, plan) in plans.enumerated() {
            let file = try #require(plan.files.first)
            try await relaunched.startTransfer(action: plan.action, name: file.name, source: plan.source,
                                               sourceDirectory: plan.sourceDirectory, destination: .local,
                                               destinationDirectory: "Output", replace: false, destinationName: "copy-\(i)",
                                               sourcePath: file.path, retrying: plan.retryJob)
        }
        #expect(requested == paths)
        #expect(relaunched.transfers.prefix(2).map(\.sourcePath) == paths.reversed().map { $0 })
    }

    @Test func relinkingFolderDoesNotTurnRetryMoveIntoDeletingADifferentFile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let a = root.appendingPathComponent("A", isDirectory: true), b = root.appendingPathComponent("B", isDirectory: true)
        for directory in [a, b] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(directory.lastPathComponent.utf8).write(to: directory.appendingPathComponent(name))
        }
        let folder = try model.addFolder(url: a)
        var move = job("canceled", action: "move")
        move.source = .folder(folder.id)
        model.transfers = [move]
        model.saveTransfers()
        // Simulate a picker left open by the legacy name-based implementation.
        let openPicker = TransferPlan.retrying(move)
        try model.addFolder(url: b, replacing: folder.id)
        model.transferStart = { _ in Issue.record("A stale picker submitted a Move"); return EngineResponse(ok: false) }
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: openPicker.action, name: name, source: openPicker.source, sourceDirectory: "",
                                          destination: .local, destinationDirectory: "Output", replace: false,
                                          sourcePath: openPicker.files.first?.path, retrying: openPicker.retryJob)
        }
        #expect(!model.canRetry(move))
        let relaunched = AppModel(isolatedRoot: root)
        let saved = try #require(relaunched.transfers.first)
        #expect(saved.retryRestriction == .staleLocation)
        #expect(!relaunched.canRetry(saved))
        #expect(try Data(contentsOf: b.appendingPathComponent(name)) == Data("B".utf8))
    }

    @Test func editingConnectionRootInvalidatesOnlyItsTransfersDurably() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var remote = connection(.sftp)
        model.connections = [remote]
        model.saveConnections()
        var copy = job()
        copy.source = .connection(remote.id)
        model.transfers = [copy, job()]
        model.saveTransfers()
        #expect(model.canRetry(copy))
        remote.startFolder = "B"
        try model.upsert(remote, password: nil, keyPEM: nil, passphrase: nil)
        #expect(!model.canRetry(copy))
        let relaunched = AppModel(isolatedRoot: root)
        #expect(relaunched.transfers.map { relaunched.canRetry($0) } == [false, true])
    }

    @Test func removedTelegramDoesNotTurnLegacyTemporarySendIntoALocalCopy() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let telegram = connection(.telegram)
        model.connections = [telegram]
        let localB = model.localRoot.appendingPathComponent(name)
        try Data("B".utf8).write(to: localB)
        var send = job("canceled")
        send.id = "telegram-transfer-" + UUID().uuidString
        send.sourceLabel = "Files"
        send.destination = .connection(telegram.id)
        send.destinationChat = "Test chat"
        model.transfers = [send]
        model.saveTransfers()
        #expect(!model.canRetry(send))
        model.connections = []
        model.saveConnections()
        let relaunched = AppModel(isolatedRoot: root)
        let legacy = try #require(relaunched.transfers.first)
        #expect(!relaunched.canRetry(legacy))
        #expect(relaunched.isTelegramSend(legacy))
        #expect(try Data(contentsOf: localB) == Data("B".utf8))
    }

    @Test func partialFilesSendPersistsOnlyTheAttemptedFileAndNeverPicksLocalNamesake() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var telegram = connection(.telegram)
        telegram.user = "101"
        model.connections = [telegram]
        let confirmed = try #require(model.telegramBrowseSession(.connection(telegram.id)))
        let external = root.appendingPathComponent(name)
        try Data("A".utf8).write(to: external)
        let local = model.localRoot.appendingPathComponent(name)
        try Data("B".utf8).write(to: local)
        var staging: URL?
        defer { if let staging { try? FileManager.default.removeItem(at: staging) } }
        model.transferStart = { request in
            let path = try #require(request.src?.root)
            #expect(request.expectedTelegramAccountID == confirmed.ownerID)
            let stagedFolder = URL(fileURLWithPath: path, isDirectory: true)
            staging = stagedFolder
            #expect(try Data(contentsOf: stagedFolder.appendingPathComponent(name)) == Data("A".utf8))
            return EngineResponse(ok: true, data: EngineData(id: "fixture-send"))
        }
        do {
            try await model.sendToTelegram([external, root.appendingPathComponent("Missing.txt")],
                                           location: .connection(telegram.id), path: "fixture-chat", confirmed: confirmed)
            Issue.record("Expected the second staging attempt to fail")
        } catch {
            #expect(TelegramProblem.from(error).title == "Couldn’t Start All Sends")
        }
        let relaunched = AppModel(isolatedRoot: root)
        #expect(relaunched.transfers.count == 1)
        let sent = try #require(relaunched.transfers.first)
        #expect(relaunched.isTelegramSend(sent))
        #expect(TransferKind.send.outcome(sent)?.title == "Couldn’t Confirm Send")
        #expect(TransferKind.send.outcome(sent)?.detail == "The file may already be in the chat. Check the chat before sending it again.")
        #expect(relaunched.retry(sent) == nil)
        #expect(try Data(contentsOf: local) == Data("B".utf8))
    }

    @Test func legacyTelegramNameWithoutMediaIdentityIsNotRetryable() {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let telegram = connection(.telegram)
        model.connections = [telegram]
        var copy = job()
        copy.source = .connection(telegram.id)
        model.transfers = [copy]
        #expect(model.retry(copy) == nil)
    }

    @Test func historyDistinguishesUnconfirmedDeleteAndTheActualKeepBothName() {
        var move = job(action: "move")
        move.code = "source-delete"
        #expect(move.sourcePresent == true)
        #expect(TransferKind.move.outcome(move)?.title == "Move Not Confirmed")
        #expect(TransferKind.move.outcome(move)?.detail == "Check both folders to see whether the original was removed.")
        move.sourcePresent = nil
        #expect(TransferKind.move.outcome(move)?.title == "Move Not Confirmed")
        #expect(TransferKind.move.outcome(move)?.detail == "Check both folders to see whether the original was removed.")
        var copy = job()
        copy.destinationName = "Report 2.txt"
        #expect(TransferPlan.retrying(copy).files.first?.suggestedName == "Report 2.txt")
        #expect(TransferText.showInFolder(copy) == "Show Report 2.txt in Folder")
        #expect(TransferKind.copy.outcome(copy) == nil)
    }

    @Test func ordinaryWritesProtectTheDestinationUntilTerminalStatus() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let folder = model.localRoot.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("A".utf8).write(to: folder.appendingPathComponent(name))
        for state in ["waiting", "copying", "moving", "completed", "canceled", "failed"] {
            model.transfers = [job(state, action: "move")]
            #expect(model.canReplaceDownloadFile(named: name, directory: "Output") == ["completed", "canceled", "failed"].contains(state))
        }
    }

    @Test func changedLocalFileCannotInheritEarlierReplaceConsent() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let output = model.localRoot.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let target = output.appendingPathComponent(name)
        let source = model.localRoot.appendingPathComponent(name)
        try Data("A".utf8).write(to: source)
        try Data("X".utf8).write(to: target)
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path)
        let location = TransferTarget(location: .local, directory: "Output", name: name)
        let approval = try #require(model.replacement(for: location))
        // While the user decides the next conflict, replace X with a different document.
        try Data("Y".utf8).write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path)
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: "move", name: name, source: .local, sourceDirectory: "",
                                          destination: .local, destinationDirectory: "Output", replace: true, approval: approval)
        }
        #expect(model.transfers.isEmpty)
        #expect(try Data(contentsOf: target) == Data("Y".utf8))
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func freshApprovalStartsOnceAndReservesDestinationBeforeEngineReplies() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let directory = model.localRoot.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("A".utf8).write(to: directory.appendingPathComponent(name))
        let target = TransferTarget(location: .local, directory: "Output", name: name)
        let approval = try #require(model.replacement(for: target))
        model.transferStart = { [weak model] request in
            #expect(model?.replacement(for: target) == nil)
            #expect(request.replace == true)
            return EngineResponse(ok: true, data: EngineData(id: "ordinary"))
        }
        try await model.startTransfer(action: "copy", name: name, source: .local, sourceDirectory: "",
                                      destination: .local, destinationDirectory: "Output", replace: true, approval: approval)
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: "copy", name: name, source: .local, sourceDirectory: "Other",
                                          destination: .local, destinationDirectory: "Output", replace: true, approval: approval)
        }
        #expect(model.transfers.map(\.id) == ["ordinary"])
        let rules = TransferNameRules(caseSensitive: false)
        #expect(rules.keepBoth("Report.txt", reserved: ["report.txt", "report 2.txt"]) == "Report 3.txt")
    }

    @Test func retryDoesNotReplayACompletedMoveOrReuseReplaceAfterAdmission() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let source = model.localRoot.appendingPathComponent(name)
        try Data("original".utf8).write(to: source)
        var prior = job(action: "move")
        let sourceVersion: LocalTransferVersion = try #require(DownloadDestination.version(at: source))
        prior.sourceVersion = sourceVersion
        prior.replace = true
        var deleteFailure = job(action: "move")
        deleteFailure.code = "source-delete"
        deleteFailure.sourceVersion = sourceVersion
        let completed = job("completed", action: "move")
        model.transfers = [prior, completed, deleteFailure]
        #expect(model.retry(completed) == nil)
        #expect(model.retry(deleteFailure) == nil)
        let plan = try #require(model.retry(prior))
        let file = try #require(plan.files.first)
        var attempts = 0
        model.transferStart = { request in
            attempts += 1
            #expect(request.replace == false)
            #expect(request.action == "move")
            if attempts == 1 { throw EngineFailure(code: "exists", message: "", data: nil) }
            return EngineResponse(ok: true, data: EngineData(id: "new-attempt"))
        }
        func submit() async throws {
            try await model.startTransfer(action: plan.action, name: file.name, source: plan.source,
                                          sourceDirectory: plan.sourceDirectory, destination: .local,
                                          destinationDirectory: "Output", replace: false, sourcePath: file.path, retrying: plan.retryJob)
        }
        await #expect(throws: EngineFailure.self) { try await submit() }
        #expect(model.canRetry(prior))
        try await submit()
        model.transferStatus = { _ in EngineData(state: "completed") }
        await model.refreshTransfers()
        await #expect(throws: EngineFailure.self) { try await submit() }
        #expect(attempts == 2)
        let relaunched = AppModel(isolatedRoot: root)
        #expect(relaunched.transfers.allSatisfy { !relaunched.canRetry($0) })
    }

    @Test(arguments: ["move", "copy"])
    func replacedLocalSourceCannotBeRetriedEvenFromAnOpenPicker(_ action: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let source = model.localRoot.appendingPathComponent(name)
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        try Data("A".utf8).write(to: source)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        model.transferStart = { _ in EngineResponse(ok: true, data: EngineData(id: "original")) }
        model.transferStatus = { _ in EngineData(state: "canceled", sourcePresent: true) }
        try await model.startTransfer(action: action, name: name, source: .local, sourceDirectory: "",
                                      destination: .local, destinationDirectory: "Output", replace: false)
        await model.refreshTransfers()
        let relaunched = AppModel(isolatedRoot: root)
        let prior = try #require(relaunched.transfers.first)
        let plan = try #require(relaunched.retry(prior))
        try Data("B".utf8).write(to: source, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        #expect(!relaunched.canRetry(prior))
        #expect(AppModel(isolatedRoot: root).retry(prior) == nil)
        relaunched.transferStart = { _ in Issue.record("Submitted the new file"); return EngineResponse(ok: false) }
        await #expect(throws: EngineFailure.self) {
            try await relaunched.startTransfer(action: action, name: name, source: .local, sourceDirectory: "",
                                               destination: .local, destinationDirectory: "Output", replace: false,
                                               sourcePath: plan.files.first?.path, retrying: plan.retryJob)
        }
        #expect(try Data(contentsOf: source) == Data("B".utf8))
    }

    @Test(arguments: [true, false])
    func nativeCopyRetryChecksTheApprovedSourceAfterSwiftValidation(swap: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let seed = AppModel(isolatedRoot: root)
        let source = seed.localRoot.appending(path: name)
        let destination = seed.localRoot.appending(path: "Copy.txt")
        let parked = root.appending(path: "Original.txt")
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        try Data("first".utf8).write(to: source)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        let selected = try #require(DownloadDestination.version(at: source))
        var canceled = job("canceled")
        canceled.sourceVersion = selected
        seed.transfers = [canceled]
        seed.saveTransfers()

        let model = AppModel(isolatedRoot: root)
        let prior = try #require(model.transfers.first)
        let plan = try #require(model.retry(prior))
        var dispatches = 0
        model.transferStart = { request in
            try #require(request.action == "copy" && request.src?.kind == "local" && request.dst?.kind == "local")
            #expect(request.expectedCopyFile == selected && request.expectedMoveFile == nil)
            if swap {
                // Replace the selected inode with the same name, size and mtime
                // after AppModel's last check, immediately before the Go bridge.
                try fm.moveItem(at: source, to: parked)
                try Data("other".utf8).write(to: source, options: .withoutOverwriting)
                try fm.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
                let replacement = try #require(DownloadDestination.version(at: source))
                try #require(replacement.identity.inode != selected.identity.inode && replacement.size == selected.size)
                try #require(replacement.modifiedSeconds == selected.modifiedSeconds && replacement.modifiedNanoseconds == selected.modifiedNanoseconds)
            }
            dispatches += 1
            return try await EngineClient.callGo(request)
        }
        do {
            try await model.startTransfer(action: plan.action, name: plan.name, source: plan.source, sourceDirectory: plan.sourceDirectory,
                                          destination: .local, destinationDirectory: "", replace: false, destinationName: "Copy.txt",
                                          sourcePath: plan.files.first?.path, retrying: plan.retryJob)
            #expect(!swap, "A replacement reached native Copy admission")
        } catch let failure as EngineFailure {
            #expect(swap && failure.code == "changed" && failure.data?.id == nil)
        }
        #expect(dispatches == 1)
        let deadline = ContinuousClock.now + .seconds(8)
        while model.activeTransferCount > 0 && ContinuousClock.now < deadline {
            await model.refreshTransfers()
            if model.activeTransferCount > 0 { try await Task.sleep(for: .milliseconds(20)) }
        }
        let restored = AppModel(isolatedRoot: root)
        if swap {
            #expect(model.transfers == [prior] && restored.transfers == [prior])
            #expect(restored.retry(prior) == nil && !fm.fileExists(atPath: destination.path))
            #expect(try Data(contentsOf: parked) == Data("first".utf8))
            #expect(try Data(contentsOf: source) == Data("other".utf8))
        } else {
            let receipt = try #require(restored.transfers.first)
            #expect(receipt.state == "completed" && receipt.sourceVersion == selected)
            #expect(restored.transfers.last?.retryRestriction == .superseded)
            #expect(try Data(contentsOf: source) == Data("first".utf8))
            #expect(try Data(contentsOf: destination) == Data("first".utf8))
        }
    }

    @Test func verifiedLocalMoveCanRetryAfterRelaunchButNotAfterAnInPlaceEdit() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let dir = model.localRoot.appendingPathComponent("Originals", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let source = dir.appendingPathComponent(name)
        try Data("A".utf8).write(to: source)
        model.transferStart = { _ in EngineResponse(ok: true, data: EngineData(id: "first")) }
        model.transferStatus = { _ in EngineData(state: "canceled", sourcePresent: true) }
        try await model.startTransfer(action: "move", name: name, source: .local, sourceDirectory: "Originals",
                                      destination: .local, destinationDirectory: "Output", replace: false)
        await model.refreshTransfers()
        let relaunched = AppModel(isolatedRoot: root)
        let prior = try #require(relaunched.transfers.first)
        let plan = try #require(relaunched.retry(prior))
        relaunched.transferStart = { request in
            #expect(request.action == "move")
            return EngineResponse(ok: true, data: EngineData(id: "second"))
        }
        relaunched.transferStatus = { _ in EngineData(state: "failed", sourcePresent: true) }
        try await relaunched.startTransfer(action: plan.action, name: plan.name, source: plan.source, sourceDirectory: plan.sourceDirectory,
                                           destination: .local, destinationDirectory: "Output", replace: false,
                                           sourcePath: plan.files.first?.path, retrying: plan.retryJob)
        await relaunched.refreshTransfers()
        let second = try #require(relaunched.transfers.first)
        #expect(second.sourceVersion == prior.sourceVersion)
        #expect(relaunched.canRetry(second))
        let handle = try FileHandle(forWritingTo: source)
        try handle.write(contentsOf: Data("B".utf8))
        try handle.close()
        #expect(!relaunched.canRetry(second))
    }

    @Test func rejectedMoveAcceptanceRestoresOnlyTheOriginalRetry() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let file = model.localRoot.appending(path: name)
        try Data("first".utf8).write(to: file)
        var move = job("canceled", action: "move")
        move.sourceVersion = try #require(DownloadDestination.version(at: file))
        model.transfers = [move]
        model.saveTransfers()
        let rejected = [EngineResponse(ok: false, code: "denied", data: EngineData(id: "spurious")),
                        EngineResponse(ok: true, error: "refused", data: EngineData(id: "error")),
                        EngineResponse(ok: true, code: "changed", data: EngineData(id: "changed")),
                        EngineResponse(ok: true, data: EngineData(id: "failure", state: "failed")),
                        EngineResponse(ok: true), EngineResponse(ok: true, data: EngineData(id: "")),
                        EngineResponse(ok: true, data: EngineData(id: "  "))]
        var starts = 0
        for reply in rejected {
            model.transferStart = { request in
                starts += 1
                #expect(request.expectedMoveFile == move.sourceVersion)
                // Simulate reopening while acceptance is still queued.
                let pending = AppModel(isolatedRoot: root)
                let saved = try #require(pending.transfers.first)
                #expect(saved.retryRestriction == .superseded && pending.retry(saved) == nil)
                return reply
            }
            await #expect(throws: EngineFailure.self) {
                try await model.startTransfer(action: move.action, name: move.name, source: .local, sourceDirectory: "",
                                              destination: .local, destinationDirectory: "Output", replace: false,
                                              sourcePath: move.sourcePath, retrying: move)
            }
            #expect(model.transfers == [move] && model.canStartRetry(move))
            let restored = AppModel(isolatedRoot: root)
            let saved = try #require(restored.transfers.first)
            #expect(restored.transfers.count == 1 && saved.id == move.id && restored.canStartRetry(saved))
        }
        #expect(starts == rejected.count)
        #expect(try Data(contentsOf: file) == Data("first".utf8))
    }

    @Test(arguments: ["move", "copy"])
    func retryRejectsCanonicallyEqualButDifferentSourceBytes(_ action: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let selected = "caf\u{e9}.txt", other = "cafe\u{301}.txt"
        try #require(selected == other && !selected.utf8.elementsEqual(other.utf8))
        let file = model.localRoot.appending(path: selected)
        try Data("first".utf8).write(to: file)
        var prior = job(action: action)
        prior.sourcePath = selected
        prior.name = selected
        prior.sourceVersion = try #require(DownloadDestination.version(at: file))
        model.transfers = [prior]
        try #require(model.canStartRetry(prior))
        model.transferStart = { _ in Issue.record("Dispatched a different source"); return EngineResponse(ok: false) }
        for (name, path) in [(selected, other), (other, selected)] {
            await #expect(throws: EngineFailure.self) {
                try await model.startTransfer(action: action, name: name, source: .local, sourceDirectory: "",
                                              destination: .local, destinationDirectory: "Output", replace: false,
                                              sourcePath: path, retrying: prior)
            }
        }
        #expect(model.transfers == [prior] && model.canStartRetry(prior))
        #expect(try Data(contentsOf: file) == Data("first".utf8))
    }

    @Test func uncertainResultsCannotOverrideTheMoveWarningOrAuthorizeRetry() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let file = model.localRoot.appending(path: name)
        try Data("first".utf8).write(to: file)
        let version = try #require(DownloadDestination.version(at: file))
        for code in ["source-delete", "unconfirmed", "interrupted"] {
            var active = job("moving", action: "move")
            active.sourceVersion = version
            model.transfers = [active]
            model.transferStatus = { EngineData(id: $0, state: "completed", code: code, sourcePresent: true) }
            await model.refreshTransfers()
            for history in [model, AppModel(isolatedRoot: root)] {
                let failed = try #require(history.transfers.first)
                #expect(failed.state == "failed" && failed.sourcePresent == nil && !history.canStartRetry(failed))
                #expect(TransferKind.move.outcome(failed)?.detail == "Check both folders to see whether the original was removed.")
            }
        }
        for code in ["interrupted", "changed", "unconfirmed", "download-unconfirmed"] {
            var copy = job()
            copy.sourceVersion = version
            copy.code = code
            model.transfers = [copy]
            #expect(model.retry(copy) == nil)
        }
    }

    @Test func unverifiedMoveHistoryAndRemoteReplacementAreNotOffered() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let remote = connection(.sftp)
        model.connections = [remote]
        #expect(!LocationRef.local.canVerifyMove(to: .shareInbox))
        #expect(!LocationRef.shareInbox.canVerifyMove(to: .local))
        let legacy = job("canceled", action: "move")
        var serverMove = job(action: "move")
        serverMove.source = .connection(remote.id)
        try Data("B".utf8).write(to: model.localRoot.appendingPathComponent(name))
        model.transfers = [legacy, serverMove]
        #expect(model.retry(legacy) == nil)
        #expect(model.retry(serverMove) == nil)
        let target = TransferTarget(location: .connection(remote.id), directory: "", name: name)
        #expect(model.replacement(for: target) == nil)
        let version = try #require(DownloadDestination.version(at: model.localRoot.appendingPathComponent(name)))
        model.transferStart = { _ in Issue.record("Submitted an unverified remote replacement"); return EngineResponse(ok: false) }
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: "copy", name: name, source: .local, sourceDirectory: "",
                                          destination: target.location, destinationDirectory: "", replace: true,
                                          approval: TransferReplacement(target: target, localFile: version))
        }
    }

    @Test func stagedTelegramDownloadCannotReuseLocalReplaceConsent() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let telegram = connection(.telegram)
        model.connections = [telegram]
        let chat = TelegramFolder(peer: TelegramPeer(kind: .user, id: 19))
        let directory = try TelegramRoute.folder(chat).component()
        let path = try TelegramRoute.media(TelegramMediaID(folder: chat, messageID: 17)).appending(to: directory)
        let target = TransferTarget(location: .local, directory: "", name: name)
        let existing = model.localRoot.appendingPathComponent(name)
        try Data("existing".utf8).write(to: existing)
        #expect(model.replacement(for: target, from: .connection(telegram.id)) == nil)
        let email = connection(.email)
        model.connections.append(email)
        #expect(model.replacement(for: target, from: .connection(email.id)) == nil)
        let approval = try #require(model.replacement(for: target))
        model.transferStart = { _ in Issue.record("A staged download received Replace"); return EngineResponse(ok: true, data: EngineData(id: "wrong")) }
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: "copy", name: name, source: .connection(telegram.id), sourceDirectory: directory,
                                          destination: .local, destinationDirectory: "", replace: true,
                                          sourcePath: path, intent: .download, approval: approval)
        }
        #expect(model.transfers.isEmpty)
        #expect(try Data(contentsOf: existing) == Data("existing".utf8))
    }

    @Test func canceledBeforeAdmissionDoesNotStartMove() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        model.transferStart = { _ in Issue.record("Canceled task started a transfer"); return EngineResponse(ok: false) }
        let task = Task { @MainActor in
            try await model.startTransfer(action: "move", name: name, source: .local, sourceDirectory: "",
                                          destination: .local, destinationDirectory: "Output", replace: false)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(model.transfers.isEmpty)
    }

    @Test func staleStatusCannotReviveACanceledOrdinaryTransfer() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        model.transfers = [job("copying")]
        model.transferStatus = { [weak model] _ in
            model?.transfers[0].state = "canceled"
            return EngineData(state: "copying")
        }
        await model.refreshTransfers()
        #expect(model.transfers.first?.state == "canceled")
    }

    @Test(arguments: [true, false])
    func clearFinishedSettlesConfirmedInboxEntriesEvenInMixedHandoffs(provenNotSent: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let inbox = root.appendingPathComponent("ShareInbox", isDirectory: true)
        var destination = ShareDestination.top(.connection(UUID()), placeName: "Fixture", kind: .telegram)
        destination.path = "test-chat"
        destination.chat = .init(kind: .group, canSend: true)
        for names in [["Sent.txt"], ["Sent.txt", "Failed.txt"]] {
            let record = ShareHandoff(id: UUID(), created: Date(), destination: destination,
                                      entries: names.map { .init(file: $0, started: true) })
            try FileManager.default.createDirectory(at: record.folder(in: inbox), withIntermediateDirectories: true)
            try record.write(in: inbox)
            for file in names {
                try Data(file.utf8).write(to: record.folder(in: inbox).appendingPathComponent(file))
                var row = job(file == "Sent.txt" ? "completed" : "failed")
                // A failed row is only a known stop with proof that it was not sent.
                // Older ambiguous outcomes still need exactly one warning after Clear.
                row.destinationExists = file == "Sent.txt" ? true : (provenNotSent ? false : nil)
                row.name = file
                row.source = .shareInbox
                row.sourcePath = record.id.uuidString + "/" + file
                row.destination = destination.location
                row.destinationDirectory = destination.path
                row.destinationName = file
                model.transfers.append(row)
            }
        }
        model.saveTransfers()
        model.clearFinished()
        let relaunched = AppModel(isolatedRoot: root)
        relaunched.transferStart = { _ in Issue.record("Clear restarted a send"); return EngineResponse(ok: false) }
        await ShareInbox.process(relaunched, inbox: inbox)
        await ShareInbox.process(relaunched, inbox: inbox)
        let records = ShareHandoff.records(in: inbox)
        #expect(records.flatMap(\.entries).map(\.file) == ["Failed.txt"])
        let failed = try #require(records.first?.entries.first)
        if provenNotSent {
            #expect(relaunched.transfers.isEmpty)
            #expect(failed.stopCode == "send-preparation-failed" && failed.stopCleared == true)
        } else {
            #expect(relaunched.transfers.map(\.name) == ["Failed.txt"])
            let warning = try #require(relaunched.transfers.first)
            #expect(warning.code == "unconfirmed" && warning.destinationExists == nil)
            #expect(!relaunched.canRetry(warning) && relaunched.retry(warning) == nil)
            #expect(failed.stopCode == nil && failed.stopCleared != true)
        }
        let remaining = try #require(records.first { $0.entries.contains { $0.file == "Failed.txt" } })
        #expect(try Data(contentsOf: remaining.folder(in: inbox).appendingPathComponent("Failed.txt")) == Data("Failed.txt".utf8))
    }
}

extension TransferRetryTests {
    @Test func keepBothLeavesRoomForTheCounterInBothPickers() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for base in [String(repeating: "x", count: 250), String(repeating: "魚", count: 83) + "AB", String(repeating: "🧑‍🎤", count: 22) + "12345678"] {
            let source = base + ".txt"
            let first = NameRules.keepBothName(original: source, existing: [])
            let rules = TransferNameRules(caseSensitive: false)
            let second = rules.keepBoth(source, reserved: [rules.key(first)])
            #expect(first.hasSuffix(" 2.txt"))
            #expect(second.hasSuffix(" 3.txt"))
            #expect(first.utf8.count <= 255 && second.utf8.count <= 255)
            #expect(NameRules.keepBothName(original: source, existing: [first]) == second)
            #expect(rules.keepBoth(source, reserved: []) == first)
            for (i, filename) in [source, first, second].enumerated() {
                let url = root.appendingPathComponent(filename)
                try Data([UInt8(i)]).write(to: url, options: .withoutOverwriting)
                #expect(try Data(contentsOf: url) == Data([UInt8(i)]))
            }
        }
    }

    @Test func retryRechecksOldOverlongProposalAndNeverRepeatsThePrivatePath() throws {
        let stem = String(repeating: "z", count: 250)
        var copy = job()
        copy.name = stem + ".txt"
        copy.sourcePath = copy.name
        copy.destinationName = stem + " 2.txt"
        let file = try #require(TransferPlan.retrying(copy).files.first)
        #expect(file.name == copy.name && file.path == copy.sourcePath)
        #expect(file.suggestedName == String(stem.dropLast()) + " 2.txt")
        let raw = "failed to open /private/test/Container/" + stem
        #expect(FileText.transferFailure(code: "other", message: raw, toTelegram: false) == "Check the file and destination folder before trying again.")
        #expect(FileText.downloadFailure(code: "other", message: raw) == "Check the file and destination folder before trying again.")
        #expect(FileText.transferFailure(code: "name-too-long", message: raw, toTelegram: false) == "The file name is too long for this folder. Use a shorter name.")
    }

    @Test func pausedMoveExplainsWhichEndChangedAndDoesNotRepeatIt() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let source = model.localRoot.appending(path: name)
        try Data("first".utf8).write(to: source)
        let version = try #require(DownloadDestination.version(at: source))
        for (code, prefix) in [("source-changed", "The original changed"), ("destination-changed", "The file in the destination folder changed"), ("verification-failed", "Wharf couldn’t verify")] {
            var move = job(action: "move")
            move.code = code
            move.sourceVersion = version
            model.transfers = [move]
            #expect(model.retry(move) == nil)
            let outcome = try #require(TransferKind.move.outcome(move))
            #expect(outcome.title == "Move Stopped")
            #expect(outcome.detail.hasPrefix(prefix))
            #expect(outcome.detail.contains("didn’t delete"))
            #expect(TransferKind.copy.outcome(move) == nil)
        }
    }
}

extension TransferRetryTests {
    @Test func suffixAndWholeCharactersSurviveTheTenthCollision() {
        let stem = String(repeating: "e\u{301}", count: 80) + "🧑‍🎤_003"
        let original = stem + ".txt"
        var existing = Set<String>()
        for i in 2...11 {
            let next = NameRules.keepBothName(original: original, existing: existing)
            #expect(next.hasSuffix("🧑‍🎤_003 \(i).txt"))
            #expect(next.utf8.count <= 255)
            #expect(!existing.contains(next))
            existing.insert(next)
        }
    }
}

extension TransferRetryTests {
    @Test func timeoutAndRelaunchKeepDistinctLongUnicodeNamesForCopyAndDownload() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let left = String(repeating: "旅", count: 76)
        let right = String(repeating: "旅", count: 18) + ".jpg"
        let names = [left + "A" + right, left + "B" + right]
        for download in [false, true] {
            for original in names {
                var failed = job()
                failed.name = original
                failed.destinationName = original
                failed.sourcePath = "Inbox/" + original
                failed.code = "timeout"
                if download { failed.intent = .download }
                model.transfers.append(failed)
            }
        }
        var generated = job()
        generated.name = String(repeating: "x", count: 250) + ".txt"
        generated.sourcePath = generated.name
        generated.destinationName = String(repeating: "x", count: 250) + " 2.txt"
        generated.code = "other"
        model.transfers.append(generated)
        model.saveTransfers()
        let history = AppModel(isolatedRoot: root).transfers
        try #require(history.count == 5)
        for failed in history {
            let file = try #require(TransferPlan.retrying(failed).files.first)
            #expect(file.name.utf8.elementsEqual(failed.name.utf8))
            let path = try #require(file.path)
            #expect(path.utf8.elementsEqual(failed.sourcePath.utf8))
            if failed.id == generated.id {
                #expect(file.suggestedName == String(repeating: "x", count: 249) + " 2.txt")
            } else {
                #expect(file.suggestedName.utf8.elementsEqual(failed.name.utf8))
            }
        }
    }
}
