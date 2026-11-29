import Foundation
import Testing
@testable import Wharf

@MainActor
struct OneDriveSampleTests {
    @Test func launchAdmissionAndStaleRoutesAreIndependent() async throws {
        let expected = ProcessInfo.processInfo.environment["WHARF_4387_EXPECT_ENABLED"] ?? "0"
        #expect(["0", "1"].contains(expected))
        #expect(OneDriveSample.enabled == (expected == "1"))
        #expect(!Service.verified.contains(.oneDriveSample))
        #expect(ServiceSearch.matching(SampleConnectionCatalogue.services, query: "Microsoft") == (OneDriveSample.enabled ? [.oneDriveSample] : []))

        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let seed = AppModel(isolatedRoot: root)
        let valid = OneDriveSample.connection()
        var malformed = OneDriveSample.connection()
        malformed.address = "https://unexpected.invalid"
        let dropbox = DropboxSample.connection(name: "Dropbox")
        let location = LocationRef.connection(valid.id)
        let connectionFile = root.appendingPathComponent("Support/connections.json")
        let records = try JSONEncoder().encode([valid, malformed, dropbox])
        try records.write(to: connectionFile)
        let savedFile = seed.localRoot.appendingPathComponent("Prior download.txt")
        try Data([1, 2, 3]).write(to: savedFile)
        seed.transfers = [TransferJob(id: OneDriveSample.downloadPrefix + "historic", action: "copy", name: "Prior download.txt",
                                      source: location, sourcePath: "fixture/item", sourceLabel: valid.name,
                                      destination: .local, destinationDirectory: "", destinationName: "Prior download.txt",
                                      destinationLabel: "On My iPhone", state: "completed", bytes: 3, total: 3, message: "",
                                      code: "", sourcePresent: nil, destinationExists: nil, newNames: [], replace: false, intent: .download)]
        seed.saveTransfers()

        var oneDrive = OneDriveSample()
        oneDrive.didRead = { _ in Issue.record("Unexpected fixture read") }
        let model = AppModel(isolatedRoot: root, oneDriveSample: oneDrive)
        #expect(model.visibleConnections.contains(valid) == OneDriveSample.enabled)
        #expect(model.visibleConnections.contains(dropbox) == DropboxSample.enabled)
        #expect(model.visibleTransfers.count == (OneDriveSample.enabled ? 1 : 0))
        #expect(!model.allowsFolderRoute(.connection(malformed.id)))
        #expect(model.allowsFolderRoute(location) == OneDriveSample.enabled)
        #expect(!model.isWritableDestination(location))
        #expect(model.shareConnections.isEmpty)
        #expect(throws: EngineFailure.self) { try model.spec(for: location, directory: "") }
        #expect(throws: EngineFailure.self) { try model.upsert(valid, password: nil, keyPEM: nil, passphrase: nil) }
        model.trust(valid.id, hostKey: "stale", fingerprint: "stale")
        await #expect(throws: EngineFailure.self) { try await model.list(location: .connection(malformed.id), path: "") }
        if !OneDriveSample.enabled {
            #expect(throws: EngineFailure.self) { try model.connectOneDriveSample(name: "Disabled") }
            await #expect(throws: EngineFailure.self) { try await model.list(location: location, path: "") }
            #expect(!model.remove(valid))
            model.clearFinished()
            #expect(model.transfers.count == 1)
        }
        #expect(try Data(contentsOf: connectionFile) == records)
        #expect(try Data(contentsOf: savedFile) == Data([1, 2, 3]))
    }

    @Test func metadataPagesRetryOnlyTheFailedContinuationAndDeduplicateByID() async throws {
        guard OneDriveSample.enabled else { return }
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        var fixture = OneDriveSample()
        var reads: [OneDriveSample.Read] = []
        var failInitial = true
        var failLater = true
        fixture.didRead = { stage in
            reads.append(stage)
            if case .children(_, let continuation) = stage {
                if !continuation, failInitial { failInitial = false; throw OneDriveSample.unavailable() }
                if continuation, failLater { failLater = false; throw OneDriveSample.unavailable() }
            }
        }
        let model = AppModel(isolatedRoot: root, oneDriveSample: fixture)
        #expect(throws: EngineFailure.self) { try model.connectOneDriveSample(name: " ") }
        #expect(model.connections.isEmpty)
        try model.connectOneDriveSample(name: " ")
        let saved = try #require(model.connections.first)
        #expect(saved.name == "OneDrive")
        #expect(PlaceText.connectionDetail(saved) == "OneDrive Sample")
        let location = LocationRef.connection(saved.id)
        reads.removeAll()

        let first = try model.oneDriveChildren(location: location, path: "", nextLink: nil)
        let rows = first.merging(into: [])
        let next = try #require(first.nextLink)
        #expect(rows.map(\.name) == ["Field Notes", "Archive"])
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as? [String: Any])
        #expect(json["@odata.nextLink"] as? String == next.absoluteString)
        #expect(json["value"] as? [[String: Any]] != nil)
        #expect(throws: EngineFailure.self) { try model.oneDriveChildren(location: location, path: "", nextLink: next) }
        // Both completion observers use this policy. Neither can restart page one.
        let readsAfterFailure = reads
        for _ in 0..<2 {
            await FolderView.reloadAfterMutation(service: model.sampleService(for: location)) {
                _ = try? model.oneDriveChildren(location: location, path: "", nextLink: nil)
            }
        }
        #expect(reads == readsAfterFailure)
        let second = try model.oneDriveChildren(location: location, path: "", nextLink: next)
        let merged = second.merging(into: rows)
        #expect(second.nextLink == nil)
        #expect(merged.map(\.name) == ["Field Notes", "Archive", "Start Here.txt"])
        #expect(second.merging(into: merged) == merged)
        let rootItem = try #require(first.value.first?.parentReference)
        let path = "\(rootItem.driveId)/\(rootItem.id)"
        #expect(reads == [.children(path, continuation: false), .children(path, continuation: true), .children(path, continuation: true)])
        var foreign = try #require(URLComponents(url: next, resolvingAgainstBaseURL: false))
        foreign.host = "foreign.invalid"
        let foreignLink = try #require(foreign.url)
        #expect(throws: EngineFailure.self) { try model.oneDriveChildren(location: location, path: "", nextLink: foreignLink) }
        let folder = try #require(rows.first)
        #expect(throws: EngineFailure.self) { try model.oneDriveChildren(location: location, path: folder.path, nextLink: next) }
        #expect(throws: EngineFailure.self) { try model.oneDriveChildren(location: location, path: folder.name, nextLink: nil) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path).isEmpty)
    }

    @Test func automaticMutationReloadStillRunsForDropboxAndOrdinaryFolders() async {
        var refreshed = 0
        await FolderView.reloadAfterMutation(service: .dropboxSample) { refreshed += 1 }
        await FolderView.reloadAfterMutation(service: nil) { refreshed += 1 }
        #expect(refreshed == 2)
    }

    @Test func expiredAndFailedContentRequireExplicitNewAttemptsAndDownloadStaysLocal() async throws {
        guard OneDriveSample.enabled else { return }
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        var fixture = OneDriveSample()
        var reads: [OneDriveSample.Read] = []
        var clock = Date(timeIntervalSince1970: 1_000)
        var expireFirst = true
        var failNextContent = false
        var cancelNextContent = false
        var lateCollision: URL?
        fixture.now = { clock }
        fixture.didRead = { stage in
            reads.append(stage)
            if case .contentBytes = stage {
                if expireFirst { expireFirst = false; clock = clock.addingTimeInterval(31) }
                if failNextContent { failNextContent = false; throw OneDriveSample.unavailable() }
                if cancelNextContent { cancelNextContent = false; throw CancellationError() }
                if let lateCollision { try Data("Late arrival".utf8).write(to: lateCollision) }
            }
        }
        let model = AppModel(isolatedRoot: root, oneDriveSample: fixture)
        let other = DropboxSample.connection(name: "Unaffected Dropbox")
        try JSONEncoder().encode([other]).write(to: root.appendingPathComponent("Support/connections.json"))
        model.load()
        try model.connectOneDriveSample(name: "  Field Library  ")
        let saved = try #require(model.connections.first { $0.service == .oneDriveSample })
        #expect(saved.name == "Field Library")
        let source = LocationRef.connection(saved.id)
        let folders = try await model.list(location: source, path: "").filter(\.isDir)
        let field = try #require(folders.first { $0.name == "Field Notes" })
        let archive = try #require(folders.first { $0.name == "Archive" })
        let fieldItems = try await model.list(location: source, path: field.path)
        let archiveItems = try await model.list(location: source, path: archive.path)
        let fieldNote = try #require(fieldItems.first)
        let archiveNote = try #require(archiveItems.first)
        #expect(fieldNote.name == "Route Notes.txt")
        #expect(fieldNote.name == archiveNote.name)
        #expect(fieldNote.path != archiveNote.path)
        #expect(reads.allSatisfy { if case .children = $0 { true } else { false } })
        reads.removeAll()

        #expect(throws: EngineFailure.self) { try model.oneDrivePreview(location: source, path: fieldNote.path) }
        #expect(reads == [.contentRedirect(fieldNote.path), .contentBytes(fieldNote.path)])
        let text = try model.oneDrivePreview(location: source, path: fieldNote.path)
        #expect(text == "Field: mark the trail.\n")
        #expect(Int64(text.utf8.count) == fieldNote.size)
        #expect(reads == [.contentRedirect(fieldNote.path), .contentBytes(fieldNote.path),
                          .contentRedirect(fieldNote.path), .contentBytes(fieldNote.path)])
        let archived = try model.oneDrivePreview(location: source, path: archiveNote.path)
        #expect(archived == "Archive: keep this map.\n")
        #expect(Int64(archived.utf8.count) == archiveNote.size)
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path).isEmpty)
        #expect(!model.canCacheForOffline(FileRef(fieldNote, location: source, directory: field.path)))

        let existing = model.localRoot.appendingPathComponent(fieldNote.name)
        let prior = Data("Do not overwrite".utf8)
        try prior.write(to: existing)
        reads.removeAll()
        await #expect(throws: EngineFailure.self) { try await download(model, source, field, fieldNote, as: fieldNote.name) }
        await #expect(throws: EngineFailure.self) { try await download(model, source, field, fieldNote, as: "Unused.txt", replace: true) }
        await #expect(throws: EngineFailure.self) { try await download(model, source, archive, fieldNote, as: "Wrong Parent.txt") }
        await #expect(throws: EngineFailure.self) { try await model.mutate(op: "delete", location: source, path: fieldNote.path) }
        let cancelled = Task { @MainActor in try await download(model, source, field, fieldNote, as: "Cancelled.txt") }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(reads.isEmpty)

        cancelNextContent = true
        #expect(throws: CancellationError.self) { try model.oneDrivePreview(location: source, path: fieldNote.path) }
        cancelNextContent = true
        await #expect(throws: CancellationError.self) { try await download(model, source, field, fieldNote, as: "Cancelled in content.txt") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path) == [fieldNote.name])
        #expect(model.transfers.isEmpty)
        reads.removeAll()

        failNextContent = true
        await #expect(throws: EngineFailure.self) { try await download(model, source, field, fieldNote, as: "Saved.txt") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path) == [fieldNote.name])
        #expect(model.transfers.isEmpty)
        try await download(model, source, field, fieldNote, as: "Saved.txt")
        #expect(reads == [.contentRedirect(fieldNote.path), .contentBytes(fieldNote.path),
                          .contentRedirect(fieldNote.path), .contentBytes(fieldNote.path)])
        #expect(try Data(contentsOf: existing) == prior)
        let race = model.localRoot.appendingPathComponent("Race.txt")
        lateCollision = race
        await #expect(throws: EngineFailure.self) { try await download(model, source, field, fieldNote, as: "Race.txt") }
        lateCollision = nil
        #expect(try Data(contentsOf: race) == Data("Late arrival".utf8))
        #expect(model.transfers.count == 1)
        let history = try String(contentsOf: root.appendingPathComponent("Support/transfers.json"), encoding: .utf8)
        #expect(!history.contains("fixture.invalid"))
        #expect(!history.contains("skiptoken"))
        #expect(model.remove(saved))
        let reopened = AppModel(isolatedRoot: root)
        #expect(reopened.connections == [other])
        #expect(!reopened.allowsFolderRoute(source))
        #expect(throws: EngineFailure.self) { try reopened.oneDrivePreview(location: source, path: fieldNote.path) }
        await #expect(throws: EngineFailure.self) { try await download(reopened, source, field, fieldNote, as: "Stale.txt") }
        let job = try #require(reopened.visibleTransfers.first)
        #expect(job.sourcePath == fieldNote.path)
        let local = try #require(DownloadDestination.completedFile(job, root: reopened.localRoot))
        #expect(try Data(contentsOf: local) == Data(text.utf8))
    }

    @Test func sharedEngineAndShareRejectSyntheticDestinationsEvenWhenInjected() async throws {
        let saved = OneDriveSample.connection()
        #expect(ConnectionSpec.make(saved, relative: "") == nil)
        let spec = EngineSpec(kind: "oneDriveSample", host: "synthetic.invalid")
        let stale = ShareDestination.top(.connection(saved.id), placeName: saved.name, kind: .oneDriveSample)
        let backend = EngineShareBackend(deviceName: "On My iPhone", snapshot: SharedPlaces(connections: [.init(connection: saved, needsApp: false)]))
        #expect(backend.places().connections.isEmpty)
        await #expect(throws: EngineFailure.self) { try await backend.folders(in: stale) }
        #expect(throws: EngineFailure.self) { try backend.handOff([], to: stale) }
        for request in [EngineRequest(op: "list", spec: spec), EngineRequest(op: "transferStart", src: spec),
                        EngineRequest(op: "transferStart", dst: spec), EngineRequest(op: "transferStatus", id: OneDriveSample.downloadPrefix + "stale")] {
            #expect(EngineClient.rejectsSampleFixture(request))
            await #expect(throws: EngineFailure.self) { try await EngineClient.call(request) }
            await #expect(throws: EngineFailure.self) { try await EngineClient.callGo(request) }
        }
    }

    private func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func download(_ model: AppModel, _ source: LocationRef, _ directory: EngineItem, _ file: EngineItem,
                          as name: String, replace: Bool = false) async throws {
        try await model.startTransfer(action: "copy", name: file.name, source: source, sourceDirectory: directory.path,
                                      destination: .local, destinationDirectory: "", replace: replace,
                                      destinationName: name, sourcePath: file.path, intent: .download)
    }
}
