import Foundation
import PDFKit
import Testing
@testable import Wharf

@MainActor
struct GoogleDriveSampleTests {
    @Test func independentGateRetainsSavedRowAndBlocksStaleRoutes() async throws {
        let expected = ProcessInfo.processInfo.environment["WHARF_4440_EXPECT_ENABLED"] == "1"
        #expect(GoogleDriveSample.enabled == expected)
        #expect(!Service.verified.contains(.googleDriveSample))
        #expect(ServiceSearch.matching(SampleConnectionCatalogue.services, query: "Google Drive Sample") == (expected ? [.googleDriveSample] : []))
        #expect(SampleConnectionCatalogue.services.contains(.oneDriveSample) == OneDriveSample.enabled)
        #expect(SampleConnectionCatalogue.services.contains(.dropboxSample) == DropboxSample.enabled)
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = AppModel(isolatedRoot: root)
        let saved = GoogleDriveSample.connection()
        var malformed = GoogleDriveSample.connection()
        malformed.address = "unexpected.invalid"
        let connectionFile = root.appendingPathComponent("Support/connections.json")
        let persisted = try JSONEncoder().encode([saved, malformed])
        try persisted.write(to: connectionFile)
        var fixture = GoogleDriveSample()
        fixture.didRead = { _ in Issue.record("Unexpected fixture read") }
        let model = AppModel(isolatedRoot: root, googleDriveSample: fixture)
        let source = LocationRef.connection(saved.id)
        #expect(model.connections.contains(saved))
        #expect(model.visibleConnections == (expected ? [saved] : []))
        #expect(model.allowsFolderRoute(source) == expected)
        #expect(!model.allowsFolderRoute(.connection(malformed.id)))
        #expect(!model.isWritableDestination(source))
        #expect(model.shareConnections.isEmpty)
        #expect(throws: EngineFailure.self) { try model.spec(for: source, directory: "") }
        await #expect(throws: EngineFailure.self) { try await model.list(location: .connection(malformed.id), path: "") }
        if !expected {
            #expect(throws: EngineFailure.self) { try model.connectGoogleDriveSample(name: "Disabled") }
            await #expect(throws: EngineFailure.self) { try await model.list(location: source, path: "") }
        }
        #expect(try Data(contentsOf: connectionFile) == persisted)
    }

    @Test func pagerFollowsEmptyPagesRetriesExactTokenAndRestartsOnceWithoutDuplicateRows() throws {
        let connection = UUID()
        let first = row("first"), last = row("last")
        let one = token("one", connection), two = token("two", connection)
        var pager = GoogleDriveSample.Pager()
        try pager.advance { cursor in
            #expect(cursor == nil)
            return .init(items: [], nextPageToken: one)
        }
        #expect(!pager.finished)
        try pager.advance { cursor in
            #expect(cursor == one)
            return .init(items: [first], nextPageToken: two)
        }
        #expect(throws: EngineFailure.self) {
            try pager.advance { cursor in
                #expect(cursor == two)
                throw GoogleDriveSample.unavailable()
            }
        }
        #expect(pager.items == [first])
        #expect(pager.next == two)
        var requests: [GoogleDriveSample.Token?] = []
        try pager.advance { cursor in
            requests.append(cursor)
            if cursor == two { throw GoogleDriveSample.PagingError.rejectedToken }
            return .init(items: [first], nextPageToken: one)
        }
        #expect(requests == [two, nil])
        #expect(pager.items == [first])
        try pager.advance { cursor in
            #expect(cursor == one)
            return .init(items: [first, last], nextPageToken: nil)
        }
        #expect(pager.finished)
        #expect(pager.items == [first, last])
    }

    @Test func pagerRejectsLoopsRepeatedRejectionAndUnboundedWork() throws {
        let connection = UUID()
        let one = token("one", connection)
        var loop = GoogleDriveSample.Pager()
        try loop.advance { _ in .init(items: [row("first")], nextPageToken: one) }
        #expect(throws: GoogleDriveSample.PagingError.invalidSequence) {
            try loop.advance { _ in .init(items: [row("must-not-merge")], nextPageToken: one) }
        }
        #expect(loop.items == [row("first")])
        #expect(loop.stopped)
        var rejection = GoogleDriveSample.Pager()
        try rejection.advance { _ in .init(items: [], nextPageToken: one) }
        try rejection.advance { cursor in
            if cursor != nil { throw GoogleDriveSample.PagingError.rejectedToken }
            return .init(items: [], nextPageToken: one)
        }
        #expect(throws: GoogleDriveSample.PagingError.invalidSequence) {
            try rejection.advance { _ in throw GoogleDriveSample.PagingError.rejectedToken }
        }
        var traversal = GoogleDriveSample.Pager()
        for n in 0..<GoogleDriveSample.Pager.maxPages {
            try traversal.advance { _ in .init(items: [], nextPageToken: token(String(n), connection)) }
        }
        #expect(throws: GoogleDriveSample.PagingError.invalidSequence) {
            try traversal.advance { _ in Issue.record("Read after page cap"); return .init(items: [], nextPageToken: nil) }
        }
        var attempts = GoogleDriveSample.Pager()
        for _ in 0..<GoogleDriveSample.Pager.maxAttempts {
            #expect(throws: EngineFailure.self) { try attempts.advance { _ in throw GoogleDriveSample.unavailable() } }
        }
        #expect(throws: GoogleDriveSample.PagingError.invalidSequence) {
            try attempts.advance { _ in Issue.record("Read after retry cap"); return .init(items: [], nextPageToken: nil) }
        }
    }

    #if DEBUG
    @Test func scopedMediaAndPDFPathsAndDurableNoClobberCopies() async throws {
        guard GoogleDriveSample.enabled else { return }
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        var reads: [GoogleDriveSample.Read] = []
        var failSetup = true
        var failExport = false
        var lateCollision: URL?
        var fixture = GoogleDriveSample()
        fixture.didRead = { read in
            reads.append(read)
            if failSetup { failSetup = false; throw GoogleDriveSample.unavailable() }
            if case .export = read, failExport { failExport = false; throw GoogleDriveSample.unavailable() }
            if case .export = read, let lateCollision { try Data([3]).write(to: lateCollision) }
        }
        let model = AppModel(isolatedRoot: root, googleDriveSample: fixture)
        #expect(throws: EngineFailure.self) { try model.connectGoogleDriveSample(name: " ") }
        #expect(model.connections.isEmpty)
        try model.connectGoogleDriveSample(name: " ")
        try model.connectGoogleDriveSample(name: "Other Samples")
        let saved = model.connections[0], other = model.connections[1]
        #expect(saved.name == "Google Drive Sample")
        let source = LocationRef.connection(saved.id), foreign = LocationRef.connection(other.id)
        reads.removeAll()
        let page1 = try model.googleDrivePage(location: source, directory: "", token: nil)
        let cursor = try #require(page1.nextPageToken)
        let folder = try #require(page1.items.first(where: \.isDir))
        #expect(throws: GoogleDriveSample.PagingError.rejectedToken) { try model.googleDrivePage(location: foreign, directory: "", token: cursor) }
        #expect(throws: GoogleDriveSample.PagingError.rejectedToken) { try model.googleDrivePage(location: source, directory: folder.path, token: cursor) }
        let page2 = try model.googleDrivePage(location: source, directory: "", token: cursor)
        #expect(page2.nextPageToken == nil)
        #expect((page1.items + page2.items).map(\.name) == ["Archive", "Route Notes.txt", "Trail Plan"])
        let first = try #require(page1.items.first { !$0.isDir })
        let archive = try await model.list(location: source, path: folder.path)
        let second = try #require(archive.first { $0.name == "Route Notes.txt" })
        let doc = try #require(page2.items.first)
        #expect(first.name == second.name)
        #expect(first.path != second.path)
        #expect(!doc.hasSize)
        #expect(reads == [.list(saved.id, "", continuation: false), .list(saved.id, "", continuation: true), .list(saved.id, folder.path, continuation: false)])
        reads.removeAll()
        #expect(throws: EngineFailure.self) { try model.readGoogleDriveFile(location: source, directory: folder.path, path: first.path, pdf: false) }
        #expect(throws: EngineFailure.self) { try model.readGoogleDriveFile(location: source, directory: "", path: first.name, pdf: false) }
        #expect(throws: EngineFailure.self) { try model.readGoogleDriveFile(location: foreign, directory: "", path: first.path, pdf: false) }
        #expect(throws: EngineFailure.self) { try model.readGoogleDriveFile(location: source, directory: "", path: doc.path, pdf: false) }
        #expect(throws: EngineFailure.self) { try model.readGoogleDriveFile(location: source, directory: "", path: first.path, pdf: true) }
        #expect(throws: EngineFailure.self) { try fixture.export(in: saved, directory: "", path: doc.path, mimeType: "application/msword") }
        await #expect(throws: EngineFailure.self) { try await save(model, source, "", doc, pdf: false) }
        await #expect(throws: EngineFailure.self) { try await save(model, source, "", doc, pdf: true, as: "Trail Plan.pdf.pdf") }
        #expect(reads.isEmpty)
        let a = try model.readGoogleDriveFile(location: source, directory: "", path: first.path, pdf: false)
        let b = try model.readGoogleDriveFile(location: source, directory: folder.path, path: second.path, pdf: false)
        let pdf = try model.readGoogleDriveFile(location: source, directory: "", path: doc.path, pdf: true)
        #expect(a == Data("North trail: blue flag.\n".utf8))
        #expect(b == Data("South trail: green map.\n".utf8))
        #expect(first.size == Int64(a.count) && second.size == Int64(b.count))
        #expect(pdf == GoogleDriveSample.fixturePDF())
        #expect(PDFDocument(data: pdf)?.page(at: 0)?.string?.contains("Meet at the north trail marker.") == true)
        #expect(reads == [.media(saved.id, "gds-ef20"), .media(saved.id, "gds-b043"), .export(saved.id, "gds-338c", mimeType: "application/pdf")])
        let plan = TransferPlan.googleDriveFile(doc, source: source, directory: "", pdf: true)
        #expect(plan.files.first?.suggestedName == "Trail Plan.pdf")
        #expect(GoogleDriveSample.pdfName("Trail Plan.PDF.pdf") == "Trail Plan.pdf")
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path).isEmpty)

        let originalPDF = model.localRoot.appendingPathComponent("Trail Plan.pdf")
        let previous = Data([9, 8, 7])
        try previous.write(to: originalPDF)
        reads.removeAll()
        await #expect(throws: EngineFailure.self) { try await save(model, source, "", doc, pdf: true) }
        await #expect(throws: EngineFailure.self) { try await save(model, source, "", doc, pdf: true, as: "Replacement.pdf", replace: true) }
        #expect(reads.isEmpty)
        let cancelled = Task { @MainActor in try await save(model, source, "", doc, pdf: true, as: "Cancelled.pdf") }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(reads.isEmpty)
        failExport = true
        await #expect(throws: EngineFailure.self) { try await save(model, source, "", doc, pdf: true, as: "Trail Plan 2.pdf") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path) == ["Trail Plan.pdf"])
        let race = model.localRoot.appendingPathComponent("Race.pdf")
        lateCollision = race
        await #expect(throws: EngineFailure.self) { try await save(model, source, "", doc, pdf: true, as: "Race.pdf") }
        lateCollision = nil
        #expect(try Data(contentsOf: race) == Data([3]))
        try await save(model, source, "", doc, pdf: true, as: "Trail Plan 2.pdf")
        try await save(model, source, folder.path, second, pdf: false)
        #expect(model.remove(saved))
        let reopened = AppModel(isolatedRoot: root)
        #expect(reopened.connections == [other])
        #expect(!reopened.allowsFolderRoute(source))
        await #expect(throws: EngineFailure.self) { try await save(reopened, source, "", doc, pdf: true, as: "Stale.pdf") }
        let outputs = Dictionary(uniqueKeysWithValues: try reopened.visibleTransfers.map { job in
            let url = try #require(DownloadDestination.completedFile(job, root: reopened.localRoot))
            return (job.destinationName, try Data(contentsOf: url))
        })
        #expect(outputs == ["Trail Plan 2.pdf": pdf, "Route Notes.txt": b])
        #expect(try Data(contentsOf: originalPDF) == previous)
        #expect(!(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path)).contains { $0.hasPrefix(".wharf-sample-") })
    }

    @Test func storedPDFUsesOnlyMediaAndDownloadsUnchanged() async throws {
        guard GoogleDriveSample.enabled else { return }
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        var reads: [GoogleDriveSample.Read] = []
        var fixture = GoogleDriveSample()
        fixture.didRead = { reads.append($0) }
        fixture.exportSize = { _ in
            Issue.record("Stored PDF must not use the export limit")
            return GoogleDriveSample.exportLimit + 1
        }
        let model = AppModel(isolatedRoot: root, googleDriveSample: fixture)
        try model.connectGoogleDriveSample(name: "Drive")
        let connection = try #require(model.connections.first)
        let source = LocationRef.connection(connection.id)
        let rootItems = try await model.list(location: source, path: "")
        let folder = try #require(rootItems.first(where: \.isDir))
        let archive = try await model.list(location: source, path: folder.path)
        let item = try #require(archive.first { $0.name == "Trail Map.pdf" })
        let metadata = try #require(model.googleDriveFile(location: source, directory: folder.path, path: item.path))
        #expect(metadata.kind == .media)
        #expect(metadata.mimeType == GoogleDriveSample.pdfMIMEType)
        #expect(reads.allSatisfy { if case .list = $0 { true } else { false } })
        reads.removeAll()

        let plan = TransferPlan.googleDriveFile(item, source: source, directory: folder.path, pdf: metadata.kind == .document)
        #expect(!plan.googleDrivePDF)
        #expect(plan.files.first?.suggestedName == "Trail Map.pdf")
        #expect(throws: EngineFailure.self) {
            try model.readGoogleDriveFile(location: source, directory: folder.path, path: item.path, pdf: true)
        }
        await #expect(throws: EngineFailure.self) { try await save(model, source, folder.path, item, pdf: true) }
        #expect(reads.isEmpty)
        let preview = try model.readGoogleDriveFile(location: source, directory: folder.path, path: item.path, pdf: plan.googleDrivePDF)
        #expect(preview == GoogleDriveSample.fixtureStoredPDF())
        #expect(preview != GoogleDriveSample.fixturePDF())
        #expect(item.size == Int64(preview.count))
        #expect(PDFDocument(data: preview)?.page(at: 0)?.string?.contains("This file is stored as a PDF.") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path).isEmpty)
        try await save(model, source, folder.path, item, pdf: plan.googleDrivePDF)
        #expect(reads == Array(repeating: .media(connection.id, metadata.id), count: 2))
        let job = try #require(model.visibleTransfers.first)
        #expect(!job.id.hasPrefix(GoogleDriveSample.exportPrefix))
        #expect(job.destinationName == "Trail Map.pdf")
        let saved = try #require(DownloadDestination.completedFile(job, root: model.localRoot))
        #expect(try Data(contentsOf: saved) == preview)
    }

    @Test func permissionAndSizeStopsNeverFallBackOrCreatePartialOutput() async throws {
        guard GoogleDriveSample.enabled else { return }
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        var allowed = false
        var reads: [GoogleDriveSample.Read] = []
        var size = GoogleDriveSample.exportLimit + 1
        var fixture = GoogleDriveSample()
        fixture.allowsContent = { _ in allowed }
        fixture.exportSize = { _ in size }
        fixture.didRead = { reads.append($0) }
        let model = AppModel(isolatedRoot: root, googleDriveSample: fixture)
        try model.connectGoogleDriveSample(name: "Drive")
        let saved = try #require(model.connections.first)
        let source = LocationRef.connection(saved.id)
        let items = try await model.list(location: source, path: "")
        let doc = try #require(items.first { $0.name == "Trail Plan" })
        let media = try #require(items.first { $0.name == "Route Notes.txt" })
        reads.removeAll()
        #expect(throws: GoogleDriveSample.PDFProblem.denied) { try model.readGoogleDriveFile(location: source, directory: "", path: doc.path, pdf: true) }
        await #expect(throws: GoogleDriveSample.PDFProblem.denied) { try await save(model, source, "", doc, pdf: true) }
        await #expect(throws: EngineFailure.self) { try await save(model, source, "", media, pdf: false) }
        #expect(reads.isEmpty)
        allowed = true
        #expect(throws: GoogleDriveSample.PDFProblem.oversized) { try model.readGoogleDriveFile(location: source, directory: "", path: doc.path, pdf: true) }
        await #expect(throws: GoogleDriveSample.PDFProblem.oversized) { try await save(model, source, "", doc, pdf: true) }
        #expect(reads == Array(repeating: .export(saved.id, "gds-338c", mimeType: "application/pdf"), count: 2))
        #expect(model.transfers.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: model.localRoot.path).isEmpty)
        size = GoogleDriveSample.exportLimit
        #expect(try model.readGoogleDriveFile(location: source, directory: "", path: doc.path, pdf: true) == GoogleDriveSample.fixturePDF())
    }
    #endif

    @Test func noSharedEngineOrShareDestination() async throws {
        let saved = GoogleDriveSample.connection()
        #expect(ConnectionSpec.make(saved, relative: "") == nil)
        let spec = EngineSpec(kind: "googleDriveSample")
        let stale = ShareDestination.top(.connection(saved.id), placeName: saved.name, kind: .googleDriveSample)
        let backend = EngineShareBackend(deviceName: "On My iPhone", snapshot: SharedPlaces(connections: [.init(connection: saved, needsApp: false)]))
        #expect(backend.places().connections.isEmpty)
        await #expect(throws: EngineFailure.self) { try await backend.folders(in: stale) }
        #expect(throws: EngineFailure.self) { try backend.handOff([], to: stale) }
        for request in [EngineRequest(op: "list", spec: spec), EngineRequest(op: "transferStart", src: spec),
                        EngineRequest(op: "transferStart", dst: spec), EngineRequest(op: "transferStatus", id: GoogleDriveSample.exportPrefix + "stale")] {
            #expect(EngineClient.rejectsSampleFixture(request))
            await #expect(throws: EngineFailure.self) { try await EngineClient.call(request) }
            await #expect(throws: EngineFailure.self) { try await EngineClient.callGo(request) }
        }
    }

    private func row(_ id: String) -> EngineItem {
        EngineItem(name: "Same Name.txt", path: id, isDir: false, size: 0, hasSize: true, modTime: nil)
    }
    private func token(_ value: String, _ connection: UUID) -> GoogleDriveSample.Token {
        .init(connection: connection, directory: "", opaque: value)
    }
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }
    private func save(_ model: AppModel, _ source: LocationRef, _ directory: String, _ file: EngineItem,
                      pdf: Bool, as name: String? = nil, replace: Bool = false) async throws {
        try await model.startTransfer(action: "copy", name: file.name, source: source, sourceDirectory: directory,
                                      destination: .local, destinationDirectory: "", replace: replace,
                                      destinationName: name, sourcePath: file.path, intent: .download, googleDrivePDF: pdf)
    }
}
