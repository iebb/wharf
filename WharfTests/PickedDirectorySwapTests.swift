import Foundation
import Testing
@testable import Wharf

/// Standalone regression probe using the pre-fix backend and sheet APIs.
@MainActor
struct PickedDirectoryBeforeProbeTests {
    @Test func replacingDraftsBetweenItemsCannotRedirectTheSecondSave() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let filed = root.appendingPathComponent("Filed", isDirectory: true)
        let drafts = filed.appendingPathComponent("Drafts", isDirectory: true)
        let archive = filed.appendingPathComponent("Archive", isDirectory: true)
        try fm.createDirectory(at: drafts, withIntermediateDirectories: true)
        try Data("first".utf8).write(to: drafts.appendingPathComponent("notes.txt"))
        let items = try ["one.txt", "two.txt"].map { name in
            let url = root.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            return ShareItem(name: name, file: url, kind: .other)
        }
        let grant = PickedFolder(id: UUID(), name: "Filed", bookmark: Data("test-grant".utf8))
        var history: [ShareDestination] = []
        var writes: [String] = []
        let backend = EngineShareBackend(deviceName: "Device", loadPlaces: { SharedPlaces(folders: [grant]) },
            readRecents: { history }, writeRecents: { history = $0 }, localRoot: root, resolveFolder: { $0 == grant ? filed : nil },
            call: { request in
                switch request.op {
                case "list":
                    let row = EngineItem(name: "Drafts", path: "Drafts", isDir: true, size: 0, hasSize: false)
                    return EngineResponse(ok: true, data: EngineData(items: request.spec?.root == filed.path ? [row] : []))
                case "transferStart":
                    guard request.dst?.root == drafts.path, let name = request.dstPath, ["one.txt", "two.txt"].contains(name) else {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    writes.append(name)
                    try fm.copyItem(at: root.appendingPathComponent(name), to: drafts.appendingPathComponent(name))
                    if name == "one.txt" {
                        try fm.moveItem(at: drafts, to: archive)
                        try fm.createDirectory(at: drafts, withIntermediateDirectories: false)
                        try Data("other".utf8).write(to: drafts.appendingPathComponent("notes.txt"))
                    }
                    return EngineResponse(ok: true, data: EngineData(id: name))
                case "transferStatus": return EngineResponse(ok: true, data: EngineData(state: "completed"))
                default: throw CocoaError(.fileWriteUnknown)
                }
            })
        let place = try #require(backend.places().locations.last?.destination)
        let rows = try await backend.folders(in: place)
        let choice = try #require(rows.first?.destination)
        backend.remember(choice)
        let sheet = ShareSheetModel(backend: backend, items: items) { _ in }
        try #require(sheet.destination == choice)
        sheet.primaryTapped()
        let deadline = ContinuousClock.now + .seconds(3)
        while sheet.busy && ContinuousClock.now < deadline { await Task.yield() }
        try #require(!sheet.busy)
        #expect(try Data(contentsOf: archive.appendingPathComponent("one.txt")) == Data("one.txt".utf8))
        #expect(writes == ["one.txt"])
        #expect(!fm.fileExists(atPath: drafts.appendingPathComponent("two.txt").path))
        #expect(sheet.destination == nil && sheet.session.pending == [items[1].id])
        #expect(backend.initialDestination() == nil && backend.recents().isEmpty)
    }
}
