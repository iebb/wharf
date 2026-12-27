import Foundation
import Testing
@testable import Wharf

@MainActor
struct ShareDestinationBindingTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    /// Guest SMB never asks for a credential. The fake engine only records requests.
    @MainActor
    private final class Fixture {
        var places = SharedPlaces(connections: [.init(connection: Connection(
            id: UUID(), name: "Archive A", service: .smb, address: "fake.invalid", user: "unused",
            share: "fixture-share", startFolder: "Root A", guest: true, usesPrivateKey: false,
            hostKey: "", fingerprint: ""), needsApp: false)])
        var history: [ShareDestination] = []
        var requests: [EngineRequest] = []
        var onCompletion: (() -> Void)?
        var writes: [EngineSpec] { requests.compactMap(\.dst) }

        func backend(root: URL) -> EngineShareBackend {
            EngineShareBackend(deviceName: "Device", loadPlaces: { self.places }, readRecents: { self.history },
                               writeRecents: { self.history = $0 }, localRoot: root, resolveFolder: { folder in
                root.appendingPathComponent(String(decoding: folder.bookmark, as: UTF8.self), isDirectory: true)
            }, call: { request in
                self.requests.append(request)
                switch request.op {
                case "list":
                    let sub = EngineItem(name: "Sub", path: "Sub", isDir: true, size: 0, hasSize: false)
                    return EngineResponse(ok: true, data: EngineData(items: [sub]))
                case "transferStart": return EngineResponse(ok: true, data: EngineData(id: "fake"))
                case "transferStatus":
                    self.onCompletion?()
                    return EngineResponse(ok: true, data: EngineData(state: "completed"))
                default: throw CocoaError(.fileWriteUnknown)
                }
            })
        }
    }

    private func file(_ name: String = "dummy.txt") throws -> ShareItem {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return ShareItem(name: name, file: url, kind: .other)
    }

    private func save(_ sheet: ShareSheetModel) async throws {
        sheet.primaryTapped()
        let limit = ContinuousClock.now + .seconds(3)
        while sheet.busy && ContinuousClock.now < limit { await Task.yield() }
        try #require(!sheet.busy)
    }

    @Test func editRequiresFreshChoiceInsteadOfAnotherRecentAndReceiptMatchesActualRoot() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = Fixture()
        let first = fixture.backend(root: root)
        let device = try #require(first.initialDestination())
        #expect(device.location == .local)
        fixture.history = [device]
        let original = try #require(first.places().connections.first?.destination)
        let sheet = ShareSheetModel(backend: first, items: [try file()]) { _ in }
        sheet.choose(original)
        try await save(sheet)
        #expect(fixture.writes.map(\.root) == ["Root A"])
        let encoded = try JSONEncoder().encode(fixture.history)
        let json = String(decoding: encoded, as: UTF8.self)
        #expect(!json.contains("fake.invalid"))
        #expect(!json.contains("fixture-share"))
        #expect(!json.contains("Root A"))
        fixture.history = try JSONDecoder().decode([ShareDestination].self, from: encoded)
        #expect(first.initialDestination() == original)

        fixture.places.connections[0].connection.name = "Archive B"
        fixture.places.connections[0].connection.startFolder = "Root B"
        let second = fixture.backend(root: root)
        let item = try file("next.txt")
        let next = ShareSheetModel(backend: second, items: [item]) { _ in }
        #expect(second.recents() == [device])
        #expect(next.destination == nil)
        next.choose(original) // a stale row left open in the picker
        #expect(next.destination == nil)
        #expect(!next.primaryEnabled)
        #expect(next.destinationNote != nil)
        try await save(next)
        #expect(fixture.writes.count == 1)
        #expect(next.session.receipts.isEmpty)

        let fresh = try #require(second.places().connections.first?.destination)
        let children = try await second.folders(in: fresh)
        let sub = try #require(children.first?.destination)
        next.choose(sub)
        #expect(next.primaryEnabled)
        try await save(next)
        #expect(fixture.writes.map(\.root) == ["Root A", "Root B/Sub"])
        let receipt = try #require(next.session.receipts[item.id])
        #expect(receipt.destination == sub)
        #expect(ShareText.savedRow(receipt, original: item.name).contains("Archive B › Root B › Sub"))
        #expect(next.savedDestination == sub)
        #expect(next.outcomeAnnouncement?.contains("Archive B › Root B › Sub") == true)
        #expect(second.initialDestination() == sub)
        #expect(second.recents() == [sub, device])
    }

    @Test func legacyAndSameLabelChangesAreNotRebound() throws {
        let fixture = Fixture()
        let backend = fixture.backend(root: root)
        let original = try #require(backend.places().connections.first?.destination)
        fixture.history = [.top(original.location, placeName: original.placeName, kind: original.kind)]
        #expect(backend.initialDestination() == nil)
        fixture.history = [original]
        let snapshot = fixture.places
        let edits: [(inout Connection) -> Void] = [
            { $0.startFolder = "Other" }, { $0.name = "Other" }, { $0.address = "other.invalid" },
            { $0.port = 1445 }, { $0.share = "Other" }, { $0.user = "Other" }, { $0.service = .ftp }
        ]
        for edit in edits {
            fixture.places = snapshot
            edit(&fixture.places.connections[0].connection)
            #expect(backend.initialDestination() == nil)
            #expect(backend.recents().isEmpty)
        }
        fixture.places = snapshot
        fixture.places.revisions = [original.location: UUID()]
        #expect(backend.initialDestination() == nil)
        fixture.places = snapshot
        fixture.history[0].path = "undisclosed"
        #expect(backend.initialDestination() == nil)
        #expect(fixture.requests.isEmpty)
    }

    @Test func chooseFolderAgainRejectsOldBookmarkAndCachedGrantEvenWithSameName() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = Fixture()
        let backend = fixture.backend(root: root)
        let item = try file()
        let folder = PickedFolder(id: UUID(), name: "Folder", bookmark: Data("old".utf8))
        fixture.places.folders = [folder]
        for name in ["old", "new"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let old = try #require(backend.places().locations.last?.destination)
        backend.remember(old)
        #expect(backend.initialDestination() == old)
        let sheet = ShareSheetModel(backend: backend, items: [item]) { _ in }
        fixture.places.folders[0].bookmark = Data("new".utf8)
        #expect(backend.recents().isEmpty)
        #expect(backend.initialDestination() == nil)
        #expect(backend.replacementDirectory(in: old) == nil)
        await #expect(throws: ShareDestinationChanged.self) { try await backend.folders(in: old) }
        await #expect(throws: ShareDestinationChanged.self) {
            try await backend.save(item, as: item.name, replace: false, to: old) { _, _ in }
        }
        try await save(sheet)
        #expect(sheet.destination == nil)
        #expect(sheet.session.pending == [item.id])
        #expect(fixture.requests.isEmpty)
        let fresh = try #require(backend.places().locations.last?.destination)
        #expect(fresh != old)
        sheet.choose(fresh)
        try await save(sheet)
        #expect(fixture.writes.map(\.root) == [root.appendingPathComponent("new").path])
        #expect(sheet.session.receipts[item.id]?.destination == fresh)
    }

    @Test func editBetweenItemsKeepsFirstReceiptAndStopsBeforeSecondWrite() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = Fixture()
        let backend = fixture.backend(root: root)
        let old = try #require(backend.places().connections.first?.destination)
        let items = try [file("one"), file("two")]
        let sheet = ShareSheetModel(backend: backend, items: items) { _ in }
        sheet.choose(old)
        fixture.onCompletion = { [weak fixture] in fixture?.places.connections[0].connection.startFolder = "Root B" }
        try await save(sheet)
        #expect(fixture.writes.map(\.root) == ["Root A"])
        #expect(fixture.history.isEmpty)
        #expect(sheet.session.receipts[items[0].id]?.destination == old)
        #expect(sheet.session.pending == [items[1].id])
        #expect(sheet.destination == nil)
        #expect(!sheet.primaryEnabled)
        fixture.onCompletion = nil
        let fresh = try #require(backend.places().connections.first?.destination)
        sheet.choose(fresh)
        try await save(sheet)
        #expect(fixture.writes.map(\.root) == ["Root A", "Root B"])
        #expect(sheet.session.receipts[items[1].id]?.destination == fresh)
        #expect(sheet.mixedSummary != nil)
    }
}
