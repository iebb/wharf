import Foundation
import Testing
@testable import Wharf

@MainActor
struct MoveDispatchIdentityTests {
    @Test func linkedEngineRejectsSourceSwappedAfterMoveSelection() async throws {
        try await moveReplacing(swap: .source)
    }

    @Test func linkedEngineRejectsTargetSwappedAfterReplaceApproval() async throws {
        try await moveReplacing(swap: .target)
    }

    @Test func linkedEngineCompletesStableApprovedMoveAndReplace() async throws {
        try await moveReplacing(swap: .neither)
    }

    private enum Swap { case source, target, neither }

    /// Only the Files grant is synthetic. Both endpoints are real local files
    /// and the original Swift request goes through the linked Go bridge.
    private func moveReplacing(swap: Swap) async throws {
        let fm = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        let filed = root.appending(path: "Filed", directoryHint: .isDirectory)
        let output = filed.appending(path: "Output", directoryHint: .isDirectory)
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        let grant = PickedFolder(id: UUID(), name: "Filed", bookmark: Data("test-only".utf8))
        let model = AppModel(isolatedRoot: root, isolatedPickedFolder: { $0 == grant ? filed : nil })
        model.pickedFolders = [grant]
        let sourceRoot = model.localRoot
        let target = TransferTarget(location: .folder(grant.id), directory: "Output", name: "Receipt.txt")
        let source = sourceRoot.appending(path: target.name)
        let destination = output.appending(path: target.name)
        let parked = root.appending(path: "original.txt")
        let selectedBytes = Data("start".utf8), approvedBytes = Data("prior".utf8), otherBytes = Data("other".utf8)
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        try selectedBytes.write(to: source)
        try approvedBytes.write(to: destination)
        for url in [source, destination] {
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }

        let item = EngineItem(name: target.name, path: target.name, isDir: false, size: 5, hasSize: true)
        var selection = FolderSelection()
        selection.toggle([item], directory: sourceRoot)
        let identity = try #require(selection.localIdentity(of: item))
        let selected = try #require(DownloadDestination.version(at: source))
        try #require(selected.identity == identity)
        let directory = try #require(model.pickedDirectoryBinding(target.location, directory: target.directory))
        let approval = try #require(model.replacement(for: target))
        var sourceAtDispatch = selected, targetAtDispatch = approval.localFile
        var dispatches = 0
        var rejection: EngineFailure?
        model.transferStart = { request in
            try #require(request.op == "transferStart" && request.action == "move" && request.replace == true)
            try #require(request.src?.kind == "local" && request.src?.root == sourceRoot.path && request.srcPath == item.name)
            try #require(request.dst?.kind == "local" && request.dst?.root == output.path && request.dstPath == target.name)
            #expect(request.expectedMoveFile == selected)
            #expect(request.expectedReplacementFile == approval.localFile)
            if swap != .neither {
                // After Swift's last check, park the approved inode and give its
                // path to a different file with the very same size and mtime.
                let path = swap == .source ? source : destination
                let original = swap == .source ? selected : approval.localFile
                try fm.moveItem(at: path, to: parked)
                try otherBytes.write(to: path, options: .withoutOverwriting)
                try fm.setAttributes([.modificationDate: date], ofItemAtPath: path.path)
                let replacement = try #require(DownloadDestination.version(at: path))
                try #require(replacement.identity.inode != original.identity.inode && replacement.size == original.size)
                try #require(replacement.modifiedSeconds == original.modifiedSeconds && replacement.modifiedNanoseconds == original.modifiedNanoseconds)
                if swap == .source { sourceAtDispatch = replacement } else { targetAtDispatch = replacement }
            }
            dispatches += 1
            do { return try await EngineClient.callGo(request) }
            catch let failure as EngineFailure { rejection = failure; throw failure }
        }

        do {
            try await model.startTransfer(action: "move", name: item.name, source: .local, sourceDirectory: "",
                                          destination: target.location, destinationDirectory: target.directory,
                                          replace: true, approval: approval, expectedMoveSource: identity, pickedDirectory: directory)
            #expect(swap == .neither, "Go admitted a move using stale evidence")
        } catch let failure as EngineFailure {
            #expect(swap != .neither)
            #expect(failure.code == "changed")
            #expect(failure.data?.id == nil)
        }
        #expect(dispatches == 1)
        if swap != .neither {
            // Check the bridge error itself, not just the Swift presentation.
            let refused = try #require(rejection)
            #expect(refused.code == "changed" && refused.data?.id == nil)
            #expect(model.transfers.isEmpty && model.activeTransferCount == 0)
            #expect(AppModel(isolatedRoot: root).transfers.isEmpty)
            #expect(DownloadDestination.version(at: source) == sourceAtDispatch)
            #expect(DownloadDestination.version(at: destination) == targetAtDispatch)
            #expect(try Data(contentsOf: source) == (swap == .source ? otherBytes : selectedBytes))
            #expect(try Data(contentsOf: destination) == (swap == .target ? otherBytes : approvedBytes))
            #expect(try Data(contentsOf: parked) == (swap == .source ? selectedBytes : approvedBytes))
            #expect(try fm.contentsOfDirectory(atPath: sourceRoot.path) == [item.name])
            #expect(try fm.contentsOfDirectory(atPath: output.path) == [target.name])
            return
        }

        try #require(model.transfers.count == 1)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while model.activeTransferCount > 0 && ContinuousClock.now < deadline {
            await model.refreshTransfers()
            if model.activeTransferCount > 0 { try await Task.sleep(for: .milliseconds(20)) }
        }
        let job = try #require(model.transfers.first)
        #expect(job.state == "completed" && job.action == "move" && job.replace)
        #expect(!fm.fileExists(atPath: source.path))
        #expect(try Data(contentsOf: destination) == selectedBytes)
    }
}
