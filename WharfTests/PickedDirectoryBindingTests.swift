import Foundation
import Testing
@testable import Wharf

@MainActor
struct PickedDirectoryBindingTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    /// Real directory identities and copies, synthetic grant and engine. The
    /// only eligible source and destination are inside this test's temp tree.
    @MainActor private final class Fixture {
        let root: URL
        let grant = PickedFolder(id: UUID(), name: "Filed", bookmark: Data("opaque-test-only-binding".utf8))
        var location: LocationRef { .folder(grant.id) }
        var filed: URL { root.appending(path: "Filed", directoryHint: .isDirectory) }
        var drafts: URL { filed.appending(path: "Drafts", directoryHint: .isDirectory) }
        var archive: URL { filed.appending(path: "Archive", directoryHint: .isDirectory) }
        var history: [ShareDestination] = []
        var requests: [String] = []
        var resolutions = 0

        init(_ root: URL) throws {
            self.root = root
            try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: true)
            try Data("first".utf8).write(to: drafts.appending(path: "notes.txt"))
        }

        func replaceDrafts() throws {
            try FileManager.default.moveItem(at: drafts, to: archive)
            try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: false)
            try Data("other".utf8).write(to: drafts.appending(path: "notes.txt"))
        }

        func resolve(_ folder: PickedFolder) -> URL? {
            resolutions += 1
            return folder == grant ? filed : nil
        }

        func backend() -> EngineShareBackend {
            EngineShareBackend(deviceName: "Device", loadPlaces: { SharedPlaces(folders: [self.grant]) },
                               readRecents: { self.history }, writeRecents: { self.history = $0 }, localRoot: root,
                               resolveFolder: { self.resolve($0) }, call: { try self.call($0) })
        }

        func call(_ request: EngineRequest) throws -> EngineResponse {
            requests.append(request.op)
            switch request.op {
            case "list":
                guard let spec = request.spec, spec.kind == "local", [filed.path, drafts.path].contains(spec.root) else {
                    throw CocoaError(.fileReadNoPermission)
                }
                let entries = try FileManager.default.contentsOfDirectory(atPath: spec.root).map { name in
                    EngineItem(name: name, path: name, isDir: name == "Drafts" || name == "Archive", size: 0, hasSize: false)
                }
                return EngineResponse(ok: true, data: EngineData(items: entries))
            case "transferStart":
                guard request.dst?.kind == "local", request.dst?.root == drafts.path, request.src?.kind == "local",
                      let source = request.src?.root, [root.path, root.appending(path: "Files").path].contains(source),
                      let file = request.srcPath, let name = request.dstPath,
                      NameRules.problem(for: file) == nil, NameRules.problem(for: name) == nil else { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.copyItem(at: URL(fileURLWithPath: source).appending(path: file), to: drafts.appending(path: name))
                return EngineResponse(ok: true, data: EngineData(id: UUID().uuidString))
            case "transferStatus": return EngineResponse(ok: true, data: EngineData(state: "completed"))
            default: throw CocoaError(.fileWriteUnknown)
            }
        }

        func select(in backend: EngineShareBackend) async throws -> ShareDestination {
            let place = try #require(backend.places().locations.last?.destination)
            let entries = try await backend.folders(in: place)
            return try #require(entries.first(where: { $0.destination.folderName == "Drafts" })?.destination)
        }
    }

    private func settle(_ sheet: ShareSheetModel) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while sheet.busy && sheet.conflict == nil && ContinuousClock.now < limit { await Task.yield() }
        try #require(!sheet.busy || sheet.conflict != nil)
    }

    @Test func openSheetAndPersistedRecentRejectReplacedChildUntilFreshChoice() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try Fixture(root)
        let backend = fixture.backend()
        let device = try #require(backend.initialDestination())
        fixture.history = [device]
        let old = try await fixture.select(in: backend)
        backend.remember(old)
        let data = try JSONEncoder().encode(fixture.history)
        let json = String(decoding: data, as: UTF8.self)
        #expect(!json.contains(fixture.grant.bookmark.base64EncodedString()))
        #expect(!json.contains(root.lastPathComponent))
        fixture.history = try JSONDecoder().decode([ShareDestination].self, from: data)
        let source = root.appending(path: "new.txt")
        let item = ShareItem(name: "new.txt", file: source, kind: .other)
        try Data("shared".utf8).write(to: source)
        let sheet = ShareSheetModel(backend: backend, items: [item]) { _ in }
        #expect(sheet.destination == old)
        try fixture.replaceDrafts()
        fixture.requests.removeAll()
        let reopened = fixture.backend()
        #expect(reopened.initialDestination() == nil)
        #expect(reopened.recents() == [device])
        #expect(backend.replacementDirectory(in: old) == nil)
        await #expect(throws: ShareDestinationChanged.self) { try await backend.folders(in: old) }
        await #expect(throws: ShareDestinationChanged.self) {
            try await backend.save(item, as: item.name, replace: false, to: old) { _, _ in }
        }
        sheet.primaryTapped()
        try await settle(sheet)
        #expect(sheet.destination == nil && sheet.session.pending == [item.id])
        sheet.choose(old) // stale row still visible in an open picker
        #expect(!sheet.primaryEnabled && sheet.session.receipts.isEmpty)
        #expect(fixture.requests.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.drafts.appending(path: item.name).path))

        let fresh = try await fixture.select(in: backend)
        #expect(fresh.rootBinding == old.rootBinding && fresh.path == old.path && fresh.pickedDirectory != old.pickedDirectory)
        sheet.choose(fresh)
        sheet.primaryTapped()
        try await settle(sheet)
        #expect(sheet.session.receipts[item.id]?.destination == fresh)
        #expect(reopened.initialDestination() == fresh)
        #expect(try Data(contentsOf: fixture.drafts.appending(path: item.name)) == Data("shared".utf8))
        #expect(!FileManager.default.fileExists(atPath: fixture.archive.appending(path: item.name).path))
    }

    @Test func swapWhileChoosingKeepBothStopsBeforeWrite() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try Fixture(root)
        let backend = fixture.backend()
        let file = root.appending(path: "notes.txt")
        try Data("share".utf8).write(to: file)
        let item = ShareItem(name: "notes.txt", file: file, kind: .other)
        let sheet = ShareSheetModel(backend: backend, items: [item]) { _ in }
        sheet.choose(try await fixture.select(in: backend))
        sheet.primaryTapped()
        try await settle(sheet)
        let conflict = try #require(sheet.conflict)
        try fixture.replaceDrafts()
        sheet.answer(.keepBoth)
        try await settle(sheet)
        #expect(sheet.destination == nil && sheet.session.pending == [item.id])
        #expect(!fixture.requests.contains("transferStart"))
        #expect(!FileManager.default.fileExists(atPath: fixture.drafts.appending(path: conflict.proposedName).path))
        #expect(try Data(contentsOf: fixture.drafts.appending(path: item.name)) == Data("other".utf8))
        #expect(try Data(contentsOf: fixture.archive.appending(path: item.name)) == Data("first".utf8))
    }

    @Test func missingEvidenceDifferentGrantAndSymlinkCannotBorrowIdentity() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try Fixture(root)
        let backend = fixture.backend()
        let old = try await fixture.select(in: backend)
        var legacy = old
        legacy.pickedDirectory = nil
        fixture.history = [legacy]
        #expect(backend.initialDestination() == nil && backend.recents().isEmpty)
        let other = PickedFolder(id: UUID(), name: fixture.grant.name, bookmark: fixture.grant.bookmark)
        let grant = try #require(SharedPlaces().destination(for: other).rootBinding)
        let otherBinding = try #require(PickedDirectoryBinding.capture(root: fixture.filed, directory: "Drafts", grant: grant))
        #expect(otherBinding != old.pickedDirectory)
        try FileManager.default.moveItem(at: fixture.drafts, to: fixture.archive)
        try FileManager.default.createSymbolicLink(at: fixture.drafts, withDestinationURL: fixture.archive)
        #expect(backend.currentChoice(old) == nil)
        let place = try #require(backend.places().locations.last?.destination)
        let rows = try await backend.folders(in: place)
        #expect(rows.map(\.destination.path) == ["Archive"])
        #expect(PickedDirectoryBinding.capture(root: fixture.filed, directory: "Archive/../Archive", grant: grant) == nil)
    }

    @Test func transferBindsAtSelectionAndRechecksOnOpenWithoutPollingOrHighlightingByName() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try Fixture(root)
        let model = AppModel(isolatedRoot: root, isolatedPickedFolder: { fixture.resolve($0) })
        model.pickedFolders = [fixture.grant]
        model.saveFolders()
        model.transferStart = { try fixture.call($0) }
        model.transferStatus = { EngineData(id: $0, state: "completed") }
        try FileManager.default.removeItem(at: fixture.drafts.appending(path: "notes.txt"))
        try Data("first".utf8).write(to: model.localRoot.appending(path: "notes.txt"))
        let original = try #require(model.pickedDirectoryBinding(fixture.location, directory: "Drafts"))
        try await model.startTransfer(action: "copy", name: "notes.txt", source: .local, sourceDirectory: "",
                                      destination: fixture.location, destinationDirectory: "Drafts", replace: false,
                                      pickedDirectory: original)
        fixture.resolutions = 0
        await model.refreshTransfers()
        let opened = AppModel(isolatedRoot: root, isolatedPickedFolder: { fixture.resolve($0) })
        let job = try #require(opened.visibleTransfers.first)
        #expect(job.pickedDirectory == original)
        let json = String(decoding: try JSONEncoder().encode(job), as: UTF8.self)
        #expect(!json.contains(fixture.grant.bookmark.base64EncodedString()) && !json.contains(root.lastPathComponent))
        guard case .available(let route) = TransferFolderLink.offer(job, in: opened) else {
            Issue.record("Expected a route to the proven destination")
            return
        }
        #expect(fixture.resolutions == 0)
        #expect(route.isCurrent(in: opened))
        #expect(route.highlightedName == nil)
        try fixture.replaceDrafts()
        #expect(TransferFolderLink.resolve(job, in: opened) == .unlinked)
        #expect(!route.isCurrent(in: opened))
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: "copy", name: "notes.txt", source: .local, sourceDirectory: "",
                                          destination: fixture.location, destinationDirectory: "Drafts", replace: false,
                                          destinationName: "copy.txt", pickedDirectory: original)
        }
        #expect(fixture.requests == ["transferStart"])
        let fresh = try #require(model.pickedDirectoryBinding(fixture.location, directory: "Drafts"))
        #expect(fresh != original)
        try await model.startTransfer(action: "copy", name: "notes.txt", source: .local, sourceDirectory: "",
                                      destination: fixture.location, destinationDirectory: "Drafts", replace: false,
                                      destinationName: "copy.txt", pickedDirectory: fresh)
        await model.refreshTransfers()
        let copy = try #require(model.visibleTransfers.first)
        guard case .available(let newRoute) = TransferFolderLink.resolve(copy, in: model) else {
            Issue.record("The newly selected Drafts should open")
            return
        }
        #expect(try Data(contentsOf: fixture.drafts.appending(path: "copy.txt")) == Data("first".utf8))
        try Data("other".utf8).write(to: fixture.drafts.appending(path: "copy.txt"), options: .atomic)
        #expect(newRoute.isCurrent(in: model) && newRoute.highlightedName == nil)
        #expect(!route.isCurrent(in: model))
    }
}
