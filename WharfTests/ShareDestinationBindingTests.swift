import Foundation
import Synchronization
import Testing
@testable import Wharf

@MainActor
struct ShareDestinationBindingTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    /// Guest SMB never asks for a credential. The fake engine only records requests.
    @MainActor
    private final class Fixture {
        private let published = Mutex(SharedPlaces(connections: [.init(connection: Connection(
            id: UUID(), name: "Archive A", service: .smb, address: "fake.invalid", user: "unused",
            share: "fixture-share", startFolder: "Root A", guest: true, usesPrivateKey: false,
            hostKey: "", fingerprint: ""), needsApp: false)]))
        nonisolated var places: SharedPlaces {
            get { published.withLock { $0 } }
            set { published.withLock { $0 = newValue } }
        }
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
        try await settle(sheet)
        try #require(!sheet.busy)
    }

    private func settle(_ sheet: ShareSheetModel) async throws {
        let limit = ContinuousClock.now + .seconds(8)
        while sheet.busy && sheet.conflict == nil && ContinuousClock.now < limit { await Task.yield() }
        try #require(!sheet.busy || sheet.conflict != nil)
    }

    @Test func deviceRecentCannotRedirectAnOpenSaveToANamesake() async throws {
        try await deviceSwap(.open)
    }

    @Test func deviceSwapDuringKeepBothRequiresAFreshChoice() async throws {
        try await deviceSwap(.keepBoth)
    }

    @Test func deviceSwapAtDispatchCannotRedirectAnUnusedName() async throws {
        try await deviceSwap(.dispatch)
    }

    private enum Swap { case open, keepBoth, dispatch }

    /// All listings and writes use the native local engine. Save once to create
    /// a genuine recent, then replace Drafts at a controlled point in save two.
    private func deviceSwap(_ timing: Swap) async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let device = root.appending(path: "Device", directoryHint: .isDirectory)
        let drafts = device.appending(path: "Drafts", directoryHint: .isDirectory)
        let archive = device.appending(path: "Archive", directoryHint: .isDirectory)
        try fm.createDirectory(at: drafts, withIntermediateDirectories: true)
        func swap() throws {
            try fm.moveItem(at: drafts, to: archive)
            try fm.createDirectory(at: drafts, withIntermediateDirectories: false)
        }
        var history: [ShareDestination] = []
        var starts = 0
        let backend = EngineShareBackend(deviceName: "On My iPhone", loadPlaces: { SharedPlaces() },
            readRecents: { history }, writeRecents: { history = $0 }, localRoot: device, call: { request in
                try #require([request.spec, request.src, request.dst].compactMap { $0 }.allSatisfy { $0.kind == "local" })
                if request.op == "transferStart" {
                    try #require(request.dst?.root == drafts.path)
                    starts += 1
                    if timing == .dispatch && starts == 2 { try swap() }
                }
                return try await EngineClient.callGo(request)
            })
        let place = try #require(backend.places().locations.first?.destination)
        func pickDrafts() async throws -> ShareDestination {
            let rows = try await backend.folders(in: place)
            return try #require(rows.first { $0.destination.path == "Drafts" }?.destination)
        }
        let first = try file("original.txt")
        let initial = ShareSheetModel(backend: backend, items: [first]) { _ in }
        initial.choose(try await pickDrafts())
        try await save(initial)
        let original = try Data(contentsOf: drafts.appending(path: first.name))
        try #require(original == Data(first.name.utf8))
        history = try JSONDecoder().decode([ShareDestination].self, from: JSONEncoder().encode(history))
        let recent = try #require(backend.recents().first)
        var item = try file("new.txt")
        if timing == .keepBoth { item.name = first.name }
        let source = try #require(item.file)
        let incoming = try Data(contentsOf: source)
        let sheet = ShareSheetModel(backend: backend, items: [item]) { _ in }
        try #require(sheet.destination == recent && sheet.primaryEnabled)
        switch timing {
        case .open:
            try swap()
            try await save(sheet)
        case .keepBoth:
            sheet.primaryTapped()
            try await settle(sheet)
            defer { if sheet.conflict != nil { sheet.answer(.cancel) } }
            try #require(sheet.conflict?.canReplace == true)
            try swap()
            sheet.answer(.keepBoth)
            try await settle(sheet)
        case .dispatch:
            try await save(sheet)
        }
        let unexpected = try fm.contentsOfDirectory(atPath: drafts.path)
        #expect(unexpected == [], "Replacement Drafts must remain empty")
        #expect(try fm.contentsOfDirectory(atPath: archive.path) == [first.name])
        #expect(try Data(contentsOf: archive.appending(path: first.name)) == original)
        #expect(try Data(contentsOf: source) == incoming)
        #expect(starts == (timing == .dispatch ? 2 : 1))
        #expect(sheet.destination == nil && sheet.session.pending == [item.id] && sheet.session.receipts.isEmpty)
        #expect(backend.initialDestination() == nil && backend.recents().isEmpty)
        #expect(backend.replacementDirectory(in: recent) == nil)
        sheet.choose(recent) // Old Recent row still on screen after the rename.
        #expect(sheet.destination == nil && !sheet.primaryEnabled)
        try await save(sheet)
        #expect(try fm.contentsOfDirectory(atPath: drafts.path).isEmpty)
        let fresh = try await pickDrafts()
        var legacy = fresh
        legacy.pickedDirectory = nil
        #expect(backend.currentChoice(legacy) == nil)
        try #require(fresh != recent)
        sheet.choose(fresh)
        try await save(sheet)
        #expect(sheet.session.receipts[item.id]?.destination == fresh && backend.initialDestination() == fresh)
        #expect(try fm.contentsOfDirectory(atPath: drafts.path) == [item.name])
        #expect(sheet.session.receipts.count == 1)
        #expect(try Data(contentsOf: drafts.appending(path: item.name)) == incoming)
        #expect(try fm.contentsOfDirectory(atPath: archive.path) == [first.name])
        #expect(try Data(contentsOf: archive.appending(path: first.name)) == original)
    }

    @Test func queuedFilesRelinkCannotWriteThroughAnAccessibleOldGrant() async throws {
        try await relinkFiles(betweenItems: false)
    }

    @Test func filesRelinkBetweenItemsKeepsOnlyTheFirstReceipt() async throws {
        try await relinkFiles(betweenItems: true)
    }

    /// Keep both physical folders accessible. A reauthorization can change
    /// just the published revision, leaving even the bookmark bytes unchanged.
    private func relinkFiles(betweenItems: Bool) async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let old = root.appending(path: "Old", directoryHint: .isDirectory)
        let new = root.appending(path: "New", directoryHint: .isDirectory)
        for url in [old, new] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        let grant = PickedFolder(id: UUID(), name: "Files", bookmark: Data("synthetic".utf8))
        let location = LocationRef.folder(grant.id)
        let publication = root.appending(path: SharedPlaces.fileName)
        var resolved = old
        func publish(_ url: URL) throws {
            let snapshot = SharedPlaces(folders: [grant], revisions: [location: UUID()])
            try JSONEncoder().encode(snapshot).write(to: publication, options: .atomic)
            resolved = url
        }
        try publish(old)
        var history: [ShareDestination] = []
        var starts: [String] = []
        let backend = EngineShareBackend(deviceName: "Device", loadPlaces: {
            (try? JSONDecoder().decode(SharedPlaces.self, from: Data(contentsOf: publication))) ?? SharedPlaces()
        }, readRecents: { history }, writeRecents: { history = $0 }, localRoot: root,
        resolveFolder: { $0 == grant ? resolved : nil }, call: { request in
            try #require([request.spec, request.src, request.dst].compactMap { $0 }.allSatisfy { $0.kind == "local" })
            if request.op == "transferStart" {
                let path = try #require(request.dst?.root)
                try #require([old.path, new.path].contains(path))
                starts.append(path)
                if !betweenItems && resolved == old { try publish(new) }
            }
            let result = try await EngineClient.callGo(request)
            if betweenItems && resolved == old && result.data?.state == "completed" { try publish(new) }
            return result
        })
        let original = try #require(backend.places().locations.last?.destination)
        let pending = try file("pending.txt")
        let items = betweenItems ? [try file("first.txt"), pending] : [pending]
        let sheet = ShareSheetModel(backend: backend, items: items) { _ in }
        sheet.choose(original)
        try #require(sheet.primaryEnabled)
        try await save(sheet)
        try #require(resolved == new)
        #expect(starts == [old.path])
        #expect(try fm.contentsOfDirectory(atPath: new.path).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: old.path) == (betweenItems ? ["first.txt"] : []))
        #expect(sheet.session.receipts.count == (betweenItems ? 1 : 0))
        if betweenItems {
            #expect(sheet.session.receipts[items[0].id]?.destination == original)
            #expect(try Data(contentsOf: old.appending(path: "first.txt")) == Data("first.txt".utf8))
        }
        #expect(sheet.destination == nil && sheet.session.pending == [pending.id] && history.isEmpty)
        #expect(backend.currentChoice(original) == nil)
        let fresh = try #require(backend.places().locations.last?.destination)
        try #require(fresh != original)
        sheet.choose(fresh)
        try await save(sheet)
        #expect(starts == [old.path, new.path])
        #expect(sheet.session.receipts[pending.id]?.destination == fresh)
        #expect(try fm.contentsOfDirectory(atPath: new.path) == [pending.name])
        #expect(try Data(contentsOf: new.appending(path: pending.name)) == Data(pending.name.utf8))
        #expect(!fm.fileExists(atPath: old.appending(path: pending.name).path))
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
