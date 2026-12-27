import Foundation
import Testing
@testable import Wharf

@MainActor
struct FolderRenameTests {
    private func listing(_ source: FolderView.Source, _ items: [EngineItem], request: UUID) -> FolderView.Listing {
        FolderView.Listing(request: request, source: source, items: items, lyricsLinks: MusicLyricsLinks())
    }

    @Test func retainedRowsCannotAuthorizeRenameDuringLoadingOrAfterFailedOrSupersededRefresh() throws {
        let source = FolderView.Source(route: FolderRoute(location: .connection(UUID()), path: "Here"))
        let item = EngineItem(name: "Notes.txt", path: "opaque", isDir: false, size: 1, hasSize: true)
        let original = UUID(), check = UUID()
        let rows = listing(source, [item], request: original)
        let rename = try #require(FolderView.Rename(item, in: rows, directory: nil))
        #expect(rows.isCurrent(request: original, loading: false, failed: false))
        #expect(!rows.isCurrent(request: original, loading: true, failed: false))
        #expect(!rows.isCurrent(request: original, loading: false, failed: true))
        #expect(!rows.isCurrent(request: check, loading: false, failed: false))
        #expect(rename.approval(after: original, in: rows, directory: nil) == nil)
        #expect(rename.approval(after: check, in: rows, directory: nil) == nil)
        #expect(rename.approval(after: check, in: nil, directory: nil) == nil)
        #expect(rename.approval(after: check, in: listing(source, [item], request: UUID()), directory: nil) == nil)
    }

    @Test func providerMustStillListTheSameUniqueItemInTheSameFolderAndSession() throws {
        // Synthetic rows only. No provider, saved connection or credential is involved.
        let location = LocationRef.connection(UUID())
        let source = FolderView.Source(route: FolderRoute(location: location, path: "Here"), revision: UUID())
        let scope = MusicScope()
        let item = EngineItem(name: "Notes.txt", path: "opaque", isDir: false, size: 1, hasSize: true, musicScope: scope)
        let rename = try #require(FolderView.Rename(item, in: listing(source, [item], request: UUID()), directory: nil))
        let check = UUID()
        let refreshed = listing(source, [item], request: check)
        #expect(rename.approval(after: check, in: refreshed, directory: nil) != nil)
        var replaced = item, edited = item, folder = item
        replaced.path = "another-id"
        edited.modTime = "2026-01-01T00:00:00Z"
        folder.isDir = true
        let stale: [[EngineItem]] = [[], [replaced], [edited], [folder], [item, replaced]]
        for items in stale {
            #expect(rename.approval(after: check, in: listing(source, items, request: check), directory: nil) == nil)
        }
        var rebound = source
        rebound.revision = UUID()
        let elsewhere = FolderView.Source(route: FolderRoute(location: location, path: "There"), revision: source.revision)
        for other in [rebound, elsewhere] {
            #expect(rename.approval(after: check, in: listing(other, [item], request: check), directory: nil) == nil)
        }
        scope.retire()
        #expect(rename.approval(after: check, in: refreshed, directory: nil) == nil)
    }

    @Test func sameSizeReplacementIsRejectedAtConfirmationAndBeforeDispatch() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let directory = model.localRoot
        let source = FolderView.Source(route: FolderRoute(location: .local, path: ""))
        let item = EngineItem(name: ".fixture.txt", path: ".fixture.txt", isDir: false, size: 1, hasSize: true)
        let file = directory.appending(path: item.name)
        try Data([1]).write(to: file)
        let before = listing(source, [item], request: UUID())
        #expect(FolderView.Rename(item, in: before, directory: nil) == nil)
        let rename = try #require(FolderView.Rename(item, in: before, directory: directory))
        let check = UUID()
        let after = listing(source, [item], request: check)
        let approval = try #require(rename.approval(after: check, in: after, directory: directory))
        try Data([2]).write(to: file, options: .atomic)
        #expect(rename.approval(after: check, in: after, directory: directory) == nil)
        await #expect(throws: EngineFailure.self) {
            try await model.mutate(op: "rename", location: .local, path: item.name, newPath: "New.txt", renaming: approval)
        }
        await #expect(throws: EngineFailure.self) {
            try await model.mutate(op: "rename", location: .local, path: item.name, newPath: "New.txt")
        }
        #expect(try Data(contentsOf: file) == Data([2]))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "New.txt").path))
    }

    @Test func unchangedNestedLocalItemRenamesAfterFreshListing() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let folder = ".rename-fixture"
        let directory = model.localRoot.appending(path: folder, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "Original.txt")
        try Data([3]).write(to: file)
        let source = FolderView.Source(route: FolderRoute(location: .local, path: folder))
        let initial = try await model.list(location: .local, path: folder)
        let item = try #require(initial.first { $0.name == "Original.txt" })
        let rename = try #require(FolderView.Rename(item, in: listing(source, initial, request: UUID()), directory: directory))
        let check = UUID()
        let fresh = try await model.list(location: .local, path: folder)
        let approval = try #require(rename.approval(after: check, in: listing(source, fresh, request: check), directory: directory))
        try await model.mutate(op: "rename", location: .local, path: folder + "/" + item.name, newPath: "New.txt", renaming: approval)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try Data(contentsOf: directory.appending(path: "New.txt")) == Data([3]))
    }
}
