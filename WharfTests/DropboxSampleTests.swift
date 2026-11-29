import Foundation
import Testing
@testable import Wharf

@MainActor
struct DropboxSampleTests {
    private static let readme = "Sample Readme.txt"
    private static let binary = "Sample Data.bin"
    private static let binaryBytes = Data([0x57, 0x00, 0x48, 0xff])

    @Test func launchGateFencesPersistedRoutesAndHistoryWithoutDeletingThem() async throws {
        let lane = ProcessInfo.processInfo.environment["WHARF_4212_EXPECT_ENABLED"] ?? "0"
        #expect(["0", "1"].contains(lane))
        let optedIn = lane == "1"
        #expect(DropboxSample.enabled == optedIn)
        #expect(DropboxSample.permits(.dropboxSample) == optedIn)
        #expect(!Service.verified.contains(.dropboxSample))
        #expect(ServiceSearch.matching(DropboxSample.catalogue, query: "dRoPbOx") == (optedIn ? [.dropboxSample] : []))
        #expect(ServiceSearch.matching(DropboxSample.catalogue, query: "browse sample files") == (optedIn ? [.dropboxSample] : []))
        #expect(DropboxSample.catalogue.contains(.email) == EmailEngine.enabled)

        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = DropboxSample.connection(name: "Saved Fixture Drive")
        var malformed = DropboxSample.connection(name: "Invalid Fixture Drive")
        malformed.address = "https://example.invalid"
        let location = LocationRef.connection(saved.id)
        let badLocation = LocationRef.connection(malformed.id)
        let seed = AppModel(isolatedRoot: root)
        let record = try JSONEncoder().encode([saved, malformed])
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let connectionFile = support.appendingPathComponent("connections.json")
        try record.write(to: connectionFile)
        let localCopy = seed.localRoot.appendingPathComponent(Self.binary)
        try Self.binaryBytes.write(to: localCopy)
        seed.transfers = [TransferJob(id: DropboxSample.downloadPrefix + UUID().uuidString, action: "copy", name: Self.binary,
                                     source: location, sourcePath: Self.binary, sourceLabel: saved.name,
                                     destination: .local, destinationDirectory: "", destinationName: Self.binary,
                                     destinationLabel: "On My iPhone", state: "completed", bytes: 4, total: 4, message: "",
                                     code: "", sourcePresent: nil, destinationExists: nil, newNames: [], replace: false, intent: .download)]
        seed.saveTransfers()

        var reads: [DropboxSample.Read] = []
        var fixture = DropboxSample()
        fixture.didRead = { reads.append($0) }
        let model = AppModel(isolatedRoot: root, dropboxSample: fixture)
        #expect(model.connections == [saved, malformed])
        #expect(model.visibleConnections == (optedIn ? [saved] : []))
        #expect(model.visibleTransfers.count == (optedIn ? 1 : 0))
        #expect(model.allowsFolderRoute(location) == optedIn)
        #expect((model.title(for: location) == saved.name) == optedIn)
        #expect((model.dropboxConnection(for: location) == saved) == optedIn)
        #expect(!model.allowsFolderRoute(badLocation))
        #expect(!model.isWritableDestination(location))
        #expect(model.shareConnections.isEmpty)
        #expect(model.canDownload(source: location, sourcePath: Self.binary) == optedIn)
        #expect(throws: EngineFailure.self) { try model.spec(for: location, directory: "") }
        await #expect(throws: EngineFailure.self) { try await model.list(location: badLocation, path: "") }
        #expect(throws: EngineFailure.self) { try model.upsert(saved, password: nil, keyPEM: nil, passphrase: nil) }
        model.trust(saved.id, hostKey: "stale", fingerprint: "stale")
        if !optedIn {
            #expect(throws: EngineFailure.self) { try model.connectDropboxSample(name: "Must not persist") }
            #expect(throws: EngineFailure.self) { try model.dropboxPreview(location: location, path: Self.readme) }
            await #expect(throws: EngineFailure.self) { try await model.list(location: location, path: "") }
            await #expect(throws: EngineFailure.self) { try await download(model, location, as: "Off must not save.bin") }
            #expect(!model.remove(saved))
            model.clearFinished()
            #expect(model.transfers.count == 1)
        }
        #expect(reads.isEmpty)
        #expect(try Data(contentsOf: connectionFile) == record)
        #expect(try Data(contentsOf: localCopy) == Self.binaryBytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path) == [Self.binary])
    }

    @Test func enabledSetupRetriesWithoutPersistenceOnFailureOrCancellation() async throws {
        guard DropboxSample.enabled else { return } // The gate test independently asserts the launch lane.
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        var failNext = true
        var reads: [DropboxSample.Read] = []
        var fixture = DropboxSample()
        fixture.didRead = {
            reads.append($0)
            if failNext { failNext = false; throw DropboxSample.unavailable() }
        }
        let model = AppModel(isolatedRoot: root, dropboxSample: fixture)
        #expect(throws: EngineFailure.self) { try model.connectDropboxSample(name: " Studio Archive ") }
        #expect(model.connections.isEmpty)
        let sameDisk = AppModel(isolatedRoot: root)
        #expect(sameDisk.connections.isEmpty)
        let canceled = Task { @MainActor in try model.connectDropboxSample(name: "Canceled") }
        canceled.cancel()
        await #expect(throws: CancellationError.self) { try await canceled.value }
        #expect(reads.count == 1)
        try model.connectDropboxSample(name: " Studio Archive ")
        try model.connectDropboxSample(name: "   ")
        try model.connectDropboxSample(name: "Studio Archive")
        #expect(model.connections.map(\.name) == ["Studio Archive", "Dropbox", "Studio Archive"])
        #expect(Set(model.connections.map(\.id)).count == 3)
        #expect(model.savedConnectionID == nil) // returns to Home, does not auto-open
        #expect(model.shareConnections.isEmpty)
        #expect(AppModel(isolatedRoot: root).visibleConnections == model.connections)
    }

    @Test func enabledMetadataReadsAndPreviewAreSeparateFromDurableDownload() async throws {
        guard DropboxSample.enabled else { return }
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        var reads: [DropboxSample.Read] = []
        var fixture = DropboxSample()
        fixture.didRead = { reads.append($0) }
        let model = AppModel(isolatedRoot: root, dropboxSample: fixture)
        try model.connectDropboxSample(name: "Dropbox")
        let saved = try #require(model.visibleConnections.first)
        let source = LocationRef.connection(saved.id)
        reads.removeAll()

        let files = try await model.list(location: source, path: "")
        #expect(files.map(\.name) == ["Studio Papers", "Audio Notes", Self.readme, Self.binary])
        #expect(reads.count == 2)
        #expect(reads.first == .metadata("", nil))
        if let last = reads.last, case .metadata("", let cursor?) = last { #expect(!cursor.isEmpty) }
        else { Issue.record("Root must consume an opaque second metadata page") }
        let nested = try await model.list(location: source, path: "Studio Papers")
        #expect(nested.map(\.name) == ["Project Notes.txt", "Empty Folder"])
        let empty = try await model.list(location: source, path: "Studio Papers/Empty Folder")
        #expect(empty.isEmpty)
        await #expect(throws: EngineFailure.self) { try await model.list(location: source, path: "Studio Papers/../Audio Notes") }
        #expect(reads.allSatisfy { if case .metadata = $0 { true } else { false } })
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path).isEmpty)
        #expect(!DropboxSample.canPreview(path: Self.binary))
        #expect(throws: EngineFailure.self) { try model.dropboxPreview(location: source, path: Self.binary) }
        reads.removeAll()
        let preview = try model.dropboxPreview(location: source, path: Self.readme)
        #expect(preview == "These are synthetic Dropbox samples.\n")
        #expect(files.first { $0.path == Self.readme }?.size == Int64(preview.utf8.count))
        #expect(reads == [.content(Self.readme)])
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path).isEmpty)

        let file = try #require(files.first { $0.path == Self.binary })
        let ref = FileRef(file, location: source, directory: "")
        #expect(!model.canCacheForOffline(ref))
        model.cacheForOffline(ref)
        #expect(model.offlineCacheJob == nil)
        let folder = model.localRoot.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let original = folder.appendingPathComponent(Self.binary)
        let priorBytes = Data("preserve until explicit confirmation".utf8)
        try priorBytes.write(to: original)
        reads.removeAll()
        await #expect(throws: EngineFailure.self) { try await download(model, source, in: "Downloads") }
        await #expect(throws: EngineFailure.self) { try await download(model, source, in: "Downloads", replace: true) }
        #expect(try Data(contentsOf: original) == priorBytes)
        await #expect(throws: EngineFailure.self) { try await download(model, source, in: "Downloads", as: "Absent.bin", replace: true) }
        await #expect(throws: EngineFailure.self) { try await download(model, source, in: "../Downloads") }
        await #expect(throws: EngineFailure.self) { try await download(model, source, sourcePath: "Audio Notes/Session Notes.txt") }
        await #expect(throws: EngineFailure.self) { try await model.mutate(op: "delete", location: source, path: Self.binary) }
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: "copy", name: Self.binary, source: source, sourceDirectory: "", destination: .local,
                                          destinationDirectory: "", replace: false)
        }
        await #expect(throws: EngineFailure.self) {
            try await model.startTransfer(action: "copy", name: Self.binary, source: .local, sourceDirectory: "", destination: source,
                                          destinationDirectory: "", replace: false)
        }
        #expect(reads.isEmpty)
        #expect(model.transfers.isEmpty)
        let canceled = Task { @MainActor in try await download(model, source, in: "Downloads", as: "Canceled.bin") }
        canceled.cancel()
        await #expect(throws: CancellationError.self) { try await canceled.value }
        #expect(reads.isEmpty)

        try await download(model, source, in: "Downloads", as: "Sample Data 2.bin")
        try await download(model, source, in: "Downloads", as: "Sample Data 3.bin")
        #expect(reads == [.content(Self.binary), .content(Self.binary)])
        #expect(file.size == Int64(Self.binaryBytes.count))
        #expect(model.visibleTransfers.map(\.state) == ["completed", "completed"])
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == Set([Self.binary, "Sample Data 2.bin", "Sample Data 3.bin"]))
        #expect(try Data(contentsOf: original) == priorBytes)
        let disk = AppModel(isolatedRoot: root)
        #expect(disk.visibleConnections == [saved])
        #expect(disk.remove(saved))
        let reopened = AppModel(isolatedRoot: root)
        #expect(reopened.visibleConnections.isEmpty)
        #expect(!reopened.allowsFolderRoute(source))
        #expect(throws: EngineFailure.self) { try reopened.dropboxPreview(location: source, path: Self.readme) }
        await #expect(throws: EngineFailure.self) { try await download(reopened, source, in: "Downloads", as: "Stale.bin") }
        #expect(reopened.visibleTransfers.count == 2)
        for job in reopened.visibleTransfers {
            let url = try #require(DownloadDestination.completedFile(job, root: reopened.localRoot))
            #expect(try Data(contentsOf: url) == Self.binaryBytes)
        }
    }

    @Test func samplePublishNeverOverwritesALateCollisionOrConfirmsAnUnrelatedSameSizeFile() async throws {
        guard DropboxSample.enabled else { return }
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Files", isDirectory: true)
        let target = folder.appendingPathComponent(Self.binary)
        let concurrentBytes = Data([1, 2, 3, 4])
        var fixture = DropboxSample()
        fixture.didRead = { read in
            if read == .content(Self.binary) {
                try concurrentBytes.write(to: target, options: .withoutOverwriting)
            }
        }
        let model = AppModel(isolatedRoot: root, dropboxSample: fixture)
        try model.connectDropboxSample(name: "Dropbox")
        let source = LocationRef.connection(try #require(model.visibleConnections.first).id)
        await #expect(throws: EngineFailure.self) { try await download(model, source) }
        #expect(try Data(contentsOf: target) == concurrentBytes)
        #expect(model.transfers.isEmpty)

        let distinctName = "Installed.bin"
        let publishedIdentity = try DownloadDestination.installDropboxSample(Self.binaryBytes, in: folder, name: distinctName)
        let stagedIdentity = try #require(publishedIdentity)
        #expect(DownloadDestination.installedSampleIdentity(at: target, stagedDevice: stagedIdentity.device,
                                                            stagedInode: stagedIdentity.inode, size: Int64(Self.binaryBytes.count)) == nil)
        let installed = folder.appendingPathComponent(distinctName)
        #expect(DownloadDestination.installedSampleIdentity(at: installed, stagedDevice: stagedIdentity.device,
                                                            stagedInode: stagedIdentity.inode, size: Int64(Self.binaryBytes.count)) == stagedIdentity)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == Set([Self.binary, distinctName]))
    }

    @Test func historyWriteFailureLeavesExactlyOneCommittedCopyWithoutNormalSuccess() async throws {
        guard DropboxSample.enabled else { return }
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        try model.connectDropboxSample(name: "Dropbox")
        let source = LocationRef.connection(try #require(model.visibleConnections.first).id)
        let folder = model.localRoot.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let obstruction = root.appendingPathComponent("Support", isDirectory: true)
            .appendingPathComponent("transfers.json", isDirectory: true)
        try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: false)
        try Data([1]).write(to: obstruction.appendingPathComponent("block-replacement"))
        let name = "Exact Local Copy.bin"
        let path = "\(model.deviceName) / Downloads / \(name)"
        do {
            try await download(model, source, in: "Downloads", as: name)
            Issue.record("A committed file without history must not report a normal success")
        } catch let issue as DropboxSampleDownloadIssue {
            #expect(issue == .historyUnavailable(path))
            #expect(issue.message.contains(path))
        }
        #expect(model.transfers.isEmpty)
        let reopened = AppModel(isolatedRoot: root)
        #expect(reopened.transfers.isEmpty)
        #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == Self.binaryBytes)
        await #expect(throws: EngineFailure.self) { try await download(reopened, source, in: "Downloads", as: name) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [name])
        #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == Self.binaryBytes)
    }

    @Test func shareInboxRejectsExplicitSampleKindBeforeAttemptEvenIfItsUUIDIsGone() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let inbox = root.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: false)
        let destination = ShareDestination.top(.connection(UUID()), placeName: "Stale Sample", kind: .dropboxSample)
        let record = ShareHandoff(id: UUID(), created: Date(), destination: destination,
                                  entries: [.init(file: "Not Attempted.bin"), .init(file: "Previous Marker.bin", started: true)])
        try FileManager.default.createDirectory(at: record.folder(in: inbox), withIntermediateDirectories: false)
        let staged = record.folder(in: inbox).appendingPathComponent("Not Attempted.bin")
        try Self.binaryBytes.write(to: staged)
        try record.write(in: inbox)
        let before = try Data(contentsOf: record.recordURL(in: inbox))
        await ShareInbox.process(model, inbox: inbox)
        #expect(model.transfers.isEmpty)
        #expect(try Data(contentsOf: record.recordURL(in: inbox)) == before)
        #expect(try Data(contentsOf: staged) == Self.binaryBytes)
    }

    @Test func sharedAndGenericEngineRejectEvenAnInjectedSampleDestination() async throws {
        let saved = DropboxSample.connection(name: "Dropbox")
        let spec = EngineSpec(kind: "dropboxSample", host: "example.invalid")
        #expect(!saved.service.isWritableDestination)
        #expect(ConnectionSpec.make(saved, relative: "") == nil)
        let stale = ShareDestination.top(.connection(saved.id), placeName: saved.name, kind: .dropboxSample)
        let backend = EngineShareBackend(deviceName: "On My iPhone", snapshot: SharedPlaces(connections: [.init(connection: saved, needsApp: false)]))
        #expect(backend.places().connections.isEmpty)
        await #expect(throws: EngineFailure.self) { try await backend.folders(in: stale) }
        await #expect(throws: EngineFailure.self) { try await backend.existingNames(in: stale) }
        #expect(throws: EngineFailure.self) { try backend.handOff([], to: stale) }
        for request in [EngineRequest(op: "list", spec: spec), EngineRequest(op: "transferStart", src: spec),
                        EngineRequest(op: "transferStart", dst: spec), EngineRequest(op: "transferStatus", id: DropboxSample.downloadPrefix + "stale")] {
            #expect(EngineClient.rejectsDropboxSample(request))
            await #expect(throws: EngineFailure.self) { try await EngineClient.call(request) }
            await #expect(throws: EngineFailure.self) { try await EngineClient.callGo(request) }
        }
    }

    private func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func download(_ model: AppModel, _ source: LocationRef, in folder: String = "", as name: String? = nil,
                          replace: Bool = false, sourcePath: String? = nil) async throws {
        try await model.startTransfer(action: "copy", name: Self.binary, source: source, sourceDirectory: "", destination: .local,
                                      destinationDirectory: folder, replace: replace, destinationName: name, sourcePath: sourcePath ?? Self.binary,
                                      intent: .download)
    }
}
