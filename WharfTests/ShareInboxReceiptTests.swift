import Darwin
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

    private func admit(_ names: [String], in model: AppModel) async throws -> ShareHandoff {
        let record = try queue(names, in: model)
        model.transferStart = { request in
            #expect(request.dst?.root == record.destination.path)
            #expect(request.expectedTelegramAccountID == a.userID)
            return EngineResponse(ok: true, data: EngineData(id: request.srcPath))
        }
        await ShareInbox.process(model) { _, _ in a.userID }
        #expect(model.transfers.map(\.id).sorted() == names.sorted())
        model.transferStatus = { id in EngineData(id: id, state: "completed", destinationExists: true) }
        return record
    }

    @Test(arguments: [true, false])
    func activationDuringLookupDrainsNewHandoffOnce(cancelFirst: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        _ = try queue(["first"], in: model)
        var starts: [String] = []
        model.transferStart = { request in
            starts.append(request.srcPath ?? "")
            return EngineResponse(ok: true, data: EngineData(id: request.srcPath))
        }
        let (entered, signal) = AsyncStream<Void>.makeStream()
        var held: CheckedContinuation<Void, Never>?
        let activation = Task { @MainActor in
            defer { signal.finish() }
            await ShareInbox.process(model) { _, _ in
                await withCheckedContinuation { held = $0; signal.yield(()) }
                return a.userID
            }
        }
        for await _ in entered { break }
        defer { held?.resume() }
        try #require(held != nil)
        _ = try queue(["second"], in: model)
        await ShareInbox.process(model) { _, _ in a.userID }
        #expect(starts.isEmpty)
        if cancelFirst { activation.cancel() }
        held?.resume()
        held = nil
        await activation.value
        #expect(starts.sorted() == ["first", "second"])
        #expect(ShareHandoff.records(in: inbox).flatMap(\.entries).map(\.started) == [true, true])
        #expect(model.transfers.map(\.id).sorted() == ["first", "second"])
    }

    @Test func swappedInboxFileIsRejectedByLinkedStagingEngine() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        let record = try queue(["first"], in: model)
        let source = record.folder(in: inbox).appendingPathComponent("first")
        let saved = root.appendingPathComponent("original")
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        let selected = try #require(DownloadDestination.version(at: source))
        var rejection: EngineFailure?
        model.transferStart = { request in
            try #require(request.expectedCopyFile == selected)
            // The chat lookup yielded. Swap the approved file for an equal-size,
            // equal-mtime neighbor before the adapter's actual Go staging call.
            try fm.moveItem(at: source, to: saved)
            try Data("other".utf8).write(to: source, options: .withoutOverwriting)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
            let current = try #require(DownloadDestination.version(at: source))
            try #require(current.identity.inode != selected.identity.inode && current.size == selected.size)
            try #require(current.modifiedSeconds == selected.modifiedSeconds && current.modifiedNanoseconds == selected.modifiedNanoseconds)
            let local = EngineSpec(kind: "local", root: staging.path)
            let stage = TelegramEngineAdapter.uploadStagingRequest(request, into: local)
            try #require(stage.expectedCopyFile == selected && stage.expectedMoveFile == nil)
            try #require(stage.src?.kind == "local" && stage.srcPath == "first" && stage.dst?.kind == "local")
            do {
                _ = try await EngineClient.callGo(stage)
                Issue.record("Staged a replacement for upload")
            } catch let failure as EngineFailure { rejection = failure }
            return EngineResponse(ok: true, data: EngineData(id: "synthetic"))
        }
        await ShareInbox.process(model) { _, _ in a.userID }
        let refused = try #require(rejection)
        #expect(refused.code == "changed" && refused.data?.id == nil)
        #expect(model.transfers.first?.sourceVersion == selected)
        let stop = TelegramEngineAdapter.sendFailure(refused)
        model.transferStatus = { _ in EngineData(state: "failed", code: stop.code, destinationExists: stop.data?.destinationExists) }
        await model.refreshTransfers()
        model.clearFinished()
        let resumed = reopen()
        await ShareInbox.process(resumed) { _, _ in a.userID }
        #expect(resumed.transfers.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: staging.path).isEmpty)
        #expect(try Data(contentsOf: source) == Data("other".utf8))
        #expect(try Data(contentsOf: saved) == Data("first".utf8))
    }

    @Test(arguments: [true, false])
    func lastSuccessRemovesOnlyItsOwnStagedFile(unlistedSibling: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        let record = try await admit(["sent.txt"], in: model)
        let folder = record.folder(in: inbox)
        let sent = folder.appendingPathComponent("sent.txt")
        let other = folder.appendingPathComponent("not-in-record.txt")
        let payload = Data([0, 7, 255, 3])
        if unlistedSibling { try payload.write(to: other) }
        #expect(try Data(contentsOf: sent) == Data("sent.txt".utf8))
        await model.refreshTransfers()
        let resumed = reopen()
        resumed.clearFinished()
        #expect(resumed.transfers.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: record.recordURL(in: inbox).path))
        #expect(!FileManager.default.fileExists(atPath: sent.path))
        #expect(FileManager.default.fileExists(atPath: folder.path) == unlistedSibling)
        if unlistedSibling { #expect(try Data(contentsOf: other) == payload) }
        #expect(try Data(contentsOf: root.appendingPathComponent("sent.txt")) == Data("sent.txt".utf8))
    }

    @Test func mixedSuccessKeepsUnconfirmedAndMissingReceiptsThroughClear() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        let record = try queue(["sent", "uncertain", "missing"], in: model)
        let folder = record.folder(in: inbox)
        model.transferStart = { request in
            if request.srcPath == "uncertain" { throw EngineFailure(code: "send-unconfirmed", message: "", data: nil) }
            return EngineResponse(ok: true, data: EngineData(id: request.srcPath))
        }
        await ShareInbox.process(model) { _, _ in a.userID }
        let uncertain = try #require(model.transfers.first { $0.code == "send-unconfirmed" })
        #expect(uncertain.destinationExists == nil && !model.canRetry(uncertain))
        model.transfers.removeAll { $0.name == "missing" }
        model.transferStatus = { id in EngineData(id: id, state: "completed", destinationExists: true) }
        await model.refreshTransfers()
        model.clearFinished()
        let resumed = reopen()
        await ShareInbox.process(resumed) { _, _ in nil }
        #expect(resumed.transfers.map(\.name).sorted() == ["missing", "uncertain"])
        #expect(resumed.transfers.allSatisfy { $0.code == "unconfirmed" && $0.destinationExists == nil })
        #expect(ShareHandoff.records(in: inbox).flatMap(\.entries).map(\.file) == ["uncertain", "missing"])
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("sent").path))
        for name in ["uncertain", "missing"] {
            #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == Data(name.utf8))
        }
    }

    @Test func completionDoesNotDeleteReplacementsDirectoriesOrLinks() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        let record = try await admit(["sent", "swap", "directory", "link"], in: model)
        let folder = record.folder(in: inbox)
        let swap = folder.appendingPathComponent("swap")
        let directory = folder.appendingPathComponent("directory")
        let child = directory.appendingPathComponent("child")
        let link = folder.appendingPathComponent("link")
        let target = root.appendingPathComponent("link")
        try Data("next".utf8).write(to: swap, options: .atomic) // same length, new file
        try fm.removeItem(at: directory)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("unrelated".utf8).write(to: child)
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        // The URL was first constructed while `link` was a regular file.
        // Read the directory entry itself rather than cached URL metadata.
        func inspectLink() throws -> stat {
            var entry = stat()
            let status = Darwin.lstat(link.path, &entry)
            try #require(status == 0)
            #expect(entry.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK))
            #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == target.path)
            #expect(try Data(contentsOf: target) == Data("link".utf8))
            return entry
        }
        let initial = try inspectLink()
        await model.refreshTransfers()
        model.clearFinished()
        #expect(!fm.fileExists(atPath: folder.appendingPathComponent("sent").path))
        #expect(try Data(contentsOf: swap) == Data("next".utf8))
        #expect(try Data(contentsOf: child) == Data("unrelated".utf8))
        let kept = try inspectLink()
        #expect(kept.st_dev == initial.st_dev && kept.st_ino == initial.st_ino)
        #expect(kept.st_ctimespec.tv_sec == initial.st_ctimespec.tv_sec)
        #expect(kept.st_ctimespec.tv_nsec == initial.st_ctimespec.tv_nsec)
        #expect(try Data(contentsOf: link) == Data("link".utf8))
        let fresh = URL(fileURLWithPath: link.path, isDirectory: false)
        #expect(try fresh.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    }

    @Test func completionCannotFollowARedirectedHandoffFolder() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        let record = try await admit(["sent"], in: model)
        let folder = record.folder(in: inbox)
        let moved = root.appendingPathComponent("elsewhere", isDirectory: true)
        try fm.moveItem(at: folder, to: moved)
        try fm.createSymbolicLink(atPath: folder.path, withDestinationPath: moved.path)
        await model.refreshTransfers()
        model.clearFinished()
        #expect(try fm.destinationOfSymbolicLink(atPath: folder.path) == moved.path)
        #expect(try Data(contentsOf: moved.appendingPathComponent("sent")) == Data("sent".utf8))
    }

    @Test func stoppedClearedAndUnavailableSourcesCannotStartAfterReopen() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        var record = try queue(["stopped", "cleared", "missing", "link"], in: model)
        let folder = record.folder(in: inbox)
        record.entries[0].stopCode = "send-account-unverified"
        record.entries[1].stopCleared = true
        try record.write(in: inbox)
        let missing = folder.appendingPathComponent("missing")
        let link = folder.appendingPathComponent("link")
        try fm.removeItem(at: missing)
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("link"))
        await ShareInbox.process(model) { _, _ in a.userID }
        #expect(model.transfers.map(\.name).sorted() == ["link", "missing"])
        #expect(model.transfers.allSatisfy { $0.code == "send-preparation-failed" && $0.destinationExists == false })
        model.clearFinished()
        try Data("new".utf8).write(to: missing)
        let resumed = reopen()
        await ShareInbox.process(resumed) { _, _ in a.userID }
        #expect(resumed.transfers.isEmpty)
        #expect(try Data(contentsOf: missing) == Data("new".utf8))
        for name in ["stopped", "cleared"] {
            #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == Data(name.utf8))
        }
    }

    @Test func nonPositiveOwnerIsNotAnAdmissionEvenWhenBothSnapshotsMatch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        var record = try queue(["waiting"], in: model)
        record.destination.chat?.accountID = 0
        try record.write(in: inbox)
        connect(TelegramAccount(userID: 0, displayName: a.displayName), in: model)
        await ShareInbox.process(model) { _, _ in 0 }
        #expect(model.transfers.map(\.code) == ["send-account-unverified"])
        #expect(try Data(contentsOf: record.folder(in: inbox).appendingPathComponent("waiting")) == Data("waiting".utf8))
    }

    @Test func chatChangedDuringSessionLookupCannotBeOverwrittenOrSent() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        var changed = try queue(["waiting"], in: model)
        changed.destination.path = try TelegramRoute.folder(TelegramFolder(peer: .init(kind: .basicGroup, id: 99))).component()
        await ShareInbox.process(model) { _, _ in
            do { try changed.write(in: inbox) } catch { Issue.record(error) }
            return a.userID
        }
        #expect(model.transfers.isEmpty)
        #expect(ShareHandoff.records(in: inbox) == [changed])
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

    @Test(arguments: ["send-account-unverified", "send-preparation-failed", "canceled", "disk-full", "flood-wait", "offline"])
    func clearedFailedSendStaysClearedAfterDisconnect(_ code: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        let record = try queue(["staged"], in: model)
        model.transferStart = { _ in EngineResponse(ok: true, data: EngineData(id: "synthetic")) }
        await ShareInbox.process(model) { _, _ in a.userID }
        let error: (any Error)? = switch code {
        case "canceled": TelegramUploadFailure.cancelledBeforeDispatch
        case "disk-full": CocoaError(.fileWriteOutOfSpace)
        case "flood-wait": TelegramUploadFailure.rejected(.floodWait(seconds: 10))
        case "offline": TelegramUploadFailure.notDispatched(.network)
        default: nil // legacy codes without destination evidence
        }
        let failure = error.map { TelegramEngineAdapter.sendFailure($0) }
        let state = code == "canceled" ? "canceled" : "failed"
        model.transferStatus = { _ in EngineData(state: state, code: failure?.code ?? code, destinationExists: failure?.data?.destinationExists) }
        await model.refreshTransfers()
        let job = try #require(model.transfers.first)
        #expect(job.code == code && job.state == state)
        if error != nil { #expect(job.destinationExists == false) }
        #expect(!model.canRetry(job) && model.retry(job) == nil)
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

    @Test func lostHistoryRecoversOnlyProvenStopsAsNotSent() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        let names = ["cancel", "refusal", "uncertain"]
        let record = try queue(names, in: model)
        model.transferStart = { request in
            if request.srcPath == "cancel" { throw CancellationError() }
            if request.srcPath == "refusal" { throw TelegramUploadFailure.rejected(.fileTooLarge) }
            throw TelegramUploadFailure.unconfirmed
        }
        await ShareInbox.process(model) { _, _ in a.userID }
        model.transfers.removeAll()
        model.saveTransfers()
        let resumed = reopen()
        await ShareInbox.process(resumed) { _, _ in nil }
        #expect(resumed.transfers.count == 3)
        let canceled = try #require(resumed.transfers.first { $0.name == "cancel" })
        #expect(canceled.state == "canceled" && canceled.destinationExists == false)
        let refused = try #require(resumed.transfers.first { $0.name == "refusal" })
        #expect(refused.code == "too-large" && refused.destinationExists == false)
        #expect(resumed.transfers.allSatisfy { !resumed.canRetry($0) && resumed.retry($0) == nil })
        resumed.clearFinished()
        let cleared = reopen()
        await ShareInbox.process(cleared) { _, _ in a.userID }
        #expect(cleared.transfers.map(\.name) == ["uncertain"])
        #expect(cleared.transfers.first?.destinationExists == nil)
        for name in names {
            #expect(try Data(contentsOf: record.folder(in: inbox).appendingPathComponent(name)) == Data(name.utf8))
        }
    }

    @Test(arguments: ["canceled", "offline", "send-unconfirmed"])
    func missingOrContradictoryNonDeliveryProofRemainsUncertain(_ code: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = reopen()
        let inbox = try #require(model.shareInbox)
        let record = try await admit(["pending"], in: model)
        model.transferStatus = { _ in
            EngineData(state: code == "canceled" ? "canceled" : "failed", code: code,
                       destinationExists: code == "send-unconfirmed" ? false : nil)
        }
        await model.refreshTransfers()
        model.clearFinished()
        let resumed = reopen()
        await ShareInbox.process(resumed) { _, _ in a.userID }
        let job = try #require(resumed.transfers.first)
        #expect(job.code == "unconfirmed" && job.destinationExists == nil)
        #expect(!resumed.canRetry(job) && resumed.retry(job) == nil)
        let entry = try #require(ShareHandoff.records(in: inbox).first?.entries.first)
        #expect(entry.started && entry.stopCode == nil && entry.stopCleared != true)
        #expect(try Data(contentsOf: record.folder(in: inbox).appendingPathComponent("pending")) == Data("pending".utf8))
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
