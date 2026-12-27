import Foundation
import Testing
@testable import Wharf

@MainActor
struct ShareDispatchIdentityTests {
    @Test func swappedEqualSizeReplacementIsRefusedByNativeAdmission() async throws {
        try await save(swap: .file)
    }

    @Test func replacedNestedFolderCannotReceiveAnUnusedName() async throws {
        try await save(swap: .folder)
    }

    @Test func stableApprovedReplacementCompletes() async throws {
        try await save(swap: .none)
    }

    @Test func appRejectsReplacedAncestorEvenWhenLeafDirectoryIsUnchanged() async throws {
        let fm = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        let filed = root.appending(path: "Filed", directoryHint: .isDirectory)
        let parent = filed.appending(path: "Current", directoryHint: .isDirectory)
        let drafts = parent.appending(path: "Drafts", directoryHint: .isDirectory)
        let archive = filed.appending(path: "Archive", directoryHint: .isDirectory)
        try fm.createDirectory(at: drafts, withIntermediateDirectories: true)
        let grant = PickedFolder(id: UUID(), name: "Filed", bookmark: Data("mock".utf8))
        let model = AppModel(isolatedRoot: root, isolatedPickedFolder: { $0 == grant ? filed : nil })
        model.pickedFolders = [grant]
        let location = LocationRef.folder(grant.id)
        let name = "note.txt", directory = "Current/Drafts"
        try Data("local".utf8).write(to: model.localRoot.appending(path: name))
        let selection = try #require(model.pickedDirectoryBinding(location, directory: directory))
        var dispatched = false
        model.transferStart = { request in
            try fm.moveItem(at: parent, to: archive)
            try fm.createDirectory(at: parent, withIntermediateDirectories: false)
            try fm.moveItem(at: archive.appending(path: "Drafts", directoryHint: .isDirectory), to: drafts)
            dispatched = true
            return try await EngineClient.callGo(request)
        }
        do {
            try await model.startTransfer(action: "copy", name: name, source: .local, sourceDirectory: "",
                                          destination: location, destinationDirectory: directory, replace: false,
                                          pickedDirectory: selection)
            Issue.record("A different ancestor was admitted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "exists" && failure.data?.id == nil)
        }
        #expect(dispatched && model.transfers.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: drafts.path).isEmpty)
    }

    private enum Swap { case file, folder, none }
    private struct WireApproval: Decodable { var expectedReplacementFile: LocalTransferVersion? }

    private func settle(_ sheet: ShareSheetModel) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while sheet.busy && sheet.conflict == nil && ContinuousClock.now < deadline { await Task.yield() }
        try #require(!sheet.busy || sheet.conflict != nil)
    }

    /// Only the grant and history are synthetic. The hook runs after Swift's
    /// per-item validation, then forwards the unmodified request to the bridge.
    private func save(swap: Swap) async throws {
        let fm = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        let filed = root.appending(path: "Filed", directoryHint: .isDirectory)
        let drafts = filed.appending(path: "Drafts", directoryHint: .isDirectory)
        let archive = filed.appending(path: "Archive", directoryHint: .isDirectory)
        try fm.createDirectory(at: drafts, withIntermediateDirectories: true)
        let name = "notes.txt"
        let source = root.appending(path: name), target = drafts.appending(path: name)
        let parked = root.appending(path: "original.txt")
        let incoming = Data("share".utf8), prior = Data("prior".utf8), other = Data("other".utf8)
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        try incoming.write(to: source)
        if swap != .folder {
            try prior.write(to: target)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: target.path)
        }
        let approved = DownloadDestination.version(at: target)
        let grant = PickedFolder(id: UUID(), name: "Filed", bookmark: Data("test-only".utf8))
        var history: [ShareDestination] = []
        var starts = 0, admitted = 0
        var rejectedFile = false, rejectedDirectory = false
        let backend = EngineShareBackend(deviceName: "Device", loadPlaces: { SharedPlaces(folders: [grant]) },
            readRecents: { history }, writeRecents: { history = $0 }, localRoot: root,
            resolveFolder: { $0 == grant ? filed : nil }, call: { request in
                try #require([request.spec, request.src, request.dst].compactMap { $0 }.allSatisfy { $0.kind == "local" })
                if request.op == "transferStart" {
                    starts += 1
                    try #require(request.dst?.root == drafts.path && request.dstPath == name)
                    let json = try JSONEncoder().encode(request)
                    let wire = try JSONDecoder().decode(WireApproval.self, from: json)
                    #expect(wire.expectedReplacementFile == approved)
                    #expect(!String(decoding: json, as: UTF8.self).contains("pickedDestination"))
                    if starts == 1 {
                        switch swap {
                        case .file:
                            try fm.moveItem(at: target, to: parked)
                            try other.write(to: target, options: .withoutOverwriting)
                            try fm.setAttributes([.modificationDate: date], ofItemAtPath: target.path)
                            let replacement = try #require(DownloadDestination.version(at: target))
                            let original = try #require(approved)
                            try #require(replacement.size == original.size && replacement.identity.inode != original.identity.inode)
                            try #require(replacement.modifiedSeconds == original.modifiedSeconds && replacement.modifiedNanoseconds == original.modifiedNanoseconds)
                        case .folder:
                            try fm.moveItem(at: drafts, to: archive)
                            try fm.createDirectory(at: drafts, withIntermediateDirectories: false)
                        case .none: break
                        }
                    }
                }
                do {
                    let reply = try await EngineClient.callGo(request)
                    if request.op == "transferStart" { admitted += 1 }
                    return reply
                } catch let error as EngineFailure {
                    rejectedFile = error.code == "changed" && error.data?.id == nil
                    throw error
                } catch let error as ShareDestinationChanged {
                    rejectedDirectory = true
                    throw error
                }
            })
        let place = try #require(backend.places().locations.last?.destination)
        let rows = try await backend.folders(in: place)
        let choice = try #require(rows.first(where: { $0.destination.path == "Drafts" })?.destination)
        backend.remember(choice)
        let item = ShareItem(name: name, file: source, kind: .other)
        let sheet = ShareSheetModel(backend: backend, items: [item]) { _ in }
        try #require(sheet.destination == choice)
        sheet.primaryTapped()
        try await settle(sheet)
        if swap != .folder {
            try #require(sheet.conflict?.canReplace == true)
            sheet.answer(.replace)
            try await settle(sheet)
        }
        try #require(!sheet.busy && starts == 1)
        #expect(try Data(contentsOf: source) == incoming)
        if swap != .none {
            #expect(admitted == 0)
            #expect(sheet.session.pending == [item.id] && sheet.session.receipts.isEmpty)
        }
        switch swap {
        case .file:
            #expect(rejectedFile && sheet.destination == choice)
            #expect(sheet.session.retryable == [item.id])
            #expect(try Data(contentsOf: parked) == prior)
            #expect(try Data(contentsOf: target) == other)
            return
        case .folder:
            #expect(rejectedDirectory && sheet.destination == nil)
            #expect(backend.currentChoice(choice) == nil && backend.initialDestination() == nil && backend.recents().isEmpty)
            #expect(try fm.contentsOfDirectory(atPath: drafts.path).isEmpty)
            #expect(try fm.contentsOfDirectory(atPath: archive.path).isEmpty)
            let refreshed = try await backend.folders(in: place)
            let fresh = try #require(refreshed.first(where: { $0.destination.path == "Drafts" })?.destination)
            try #require(fresh.pickedDirectory != choice.pickedDirectory)
            sheet.choose(fresh)
            sheet.primaryTapped()
            try await settle(sheet)
            #expect(starts == 2 && sheet.session.receipts[item.id]?.destination == fresh)
            #expect(backend.initialDestination() == fresh)
            #expect(sheet.session.receipts.count == 1)
            #expect(try fm.contentsOfDirectory(atPath: drafts.path) == [name])
            #expect(try fm.contentsOfDirectory(atPath: archive.path).isEmpty)
        case .none:
            #expect(sheet.session.receipts[item.id]?.destination == choice)
        }
        #expect(admitted == 1 && sheet.session.pending.isEmpty)
        #expect(try Data(contentsOf: target) == incoming)
    }
}
