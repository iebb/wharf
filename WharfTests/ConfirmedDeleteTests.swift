import Foundation
import Testing
@testable import Wharf

@MainActor
struct ConfirmedDeleteTests {
    @Test func onlyTheConfirmedLocalItemCanBeDeleted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let model = AppModel(isolatedRoot: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try #require(model.shareInbox)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("x")
        let item = EngineItem(name: "x", path: "x", isDir: false, size: 5, hasSize: true)
        try Data("older".utf8).write(to: file)
        var selection = FolderSelection()
        selection.toggle([item], directory: directory)
        let snapshot = selection
        try #require(snapshot.validates([item], in: [item], directory: directory))
        let proof = try #require(snapshot.localIdentity(of: item))

        try Data("first".utf8).write(to: file, options: .atomic)
        #expect(snapshot.localIdentity(of: item) == proof)
        do {
            try await model.mutate(op: "delete", location: .shareInbox, path: item.name,
                                   expectedLocalDelete: snapshot.localIdentity(of: item))
            Issue.record("The replacement inherited the previous confirmation")
        } catch let failure as EngineFailure {
            #expect(failure.code == "changed")
        }
        #expect(try Data(contentsOf: file) == Data("first".utf8))
        selection = FolderSelection()
        selection.toggle([item], directory: directory)
        try await model.mutate(op: "delete", location: .shareInbox, path: item.name,
                               expectedLocalDelete: selection.localIdentity(of: item))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func staleMenuAndBatchCannotAdoptAReplacementBeforeConfirmation() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let directory = model.localRoot
        let source = FolderView.Source(route: FolderRoute(location: .local, path: ""))
        let first = directory.appending(path: "first.txt")
        let second = directory.appending(path: "second.txt")
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)
        let items = try await model.list(location: .local, path: "")
        let a = try #require(items.first { $0.name == first.lastPathComponent })
        let b = try #require(items.first { $0.name == second.lastPathComponent })
        let rows = FolderView.Listing(request: UUID(), source: source, items: items, lyricsLinks: MusicLyricsLinks())
        var selected = FolderSelection()
        selected.toggle([a, b], directory: directory)
        let single = try #require(FolderView.Deletion([b], in: rows, directory: directory))
        let multiple = try #require(FolderView.Deletion([a, b], in: rows, directory: directory, selection: selected))
        #expect(FolderView.Deletion([b], in: rows, directory: nil) == nil)
        for menu in [single, multiple] {
            #expect(menu.matches(rows, request: menu.originalRequest, directory: directory, selection: selected))
            #expect(!menu.matches(rows, request: UUID(), directory: directory, selection: selected))
        }

        // No listing change or notification. Even with identical row metadata,
        // the item under the menu is not the one that was originally offered.
        try Data([3]).write(to: second, options: .atomic)
        let fresh = try await model.list(location: .local, path: "")
        let check = UUID()
        let refreshed = FolderView.Listing(request: check, source: source, items: fresh, lyricsLinks: MusicLyricsLinks())
        for menu in [single, multiple] {
            #expect(!menu.matches(rows, request: menu.originalRequest, directory: directory, selection: selected))
            #expect(!menu.matches(refreshed, request: check, directory: directory, selection: selected))
        }
        #expect(try Data(contentsOf: first) == Data([1]))
        #expect(try Data(contentsOf: second) == Data([3]))

        let current = try #require(fresh.first { $0.name == second.lastPathComponent })
        let newMenu = try #require(FolderView.Deletion([current], in: refreshed, directory: directory))
        try #require(newMenu.matches(refreshed, request: check, directory: directory, selection: FolderSelection()))
        let proof = try #require(newMenu.snapshot.localIdentity(of: current))
        try await model.mutate(op: "delete", location: .local, path: current.name, expectedLocalDelete: proof)
        #expect(!FileManager.default.fileExists(atPath: second.path))
        #expect(try Data(contentsOf: first) == Data([1]))
    }

    @Test func oldArchiveConfirmationCannotPurgeANestedMove() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let directory = model.localRoot
        let output = directory.appending(path: "Archive/Output", directoryHint: .isDirectory)
        let other = directory.appending(path: "Archive 2", directoryHint: .isDirectory)
        for folder in [output, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let name = "Receipt.txt"
        let source = directory.appending(path: name)
        let destination = output.appending(path: name)
        try Data("moved".utf8).write(to: source)
        let listing = try await model.list(location: .local, path: "")
        let archive = try #require(listing.first { $0.name == "Archive" && $0.isDir })
        let sibling = try #require(listing.first { $0.name == "Archive 2" && $0.isDir })
        var selection = FolderSelection()
        model.transferStart = { request in
            // A parent Delete opened while the Move is already starting must
            // not adopt the new descendant, even if its own row is unchanged.
            try #require(request.action == "move" && request.dst?.root == output.path)
            selection.toggle([archive, sibling], directory: directory)
            try #require(selection.validates([archive, sibling], in: listing, directory: directory))
            return try await EngineClient.callGo(request)
        }
        try await model.startTransfer(action: "move", name: name, source: .local, sourceDirectory: "",
                                      destination: .local, destinationDirectory: "Archive/Output", replace: false)
        let pending = selection
        let original = try #require(pending.localIdentity(of: archive))
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while model.transfers.first?.isActive == true && ContinuousClock.now < deadline {
            await model.refreshTransfers()
            if model.transfers.first?.isActive == true { try await Task.sleep(for: .milliseconds(20)) }
        }
        let job = try #require(model.transfers.first)
        try #require(job.state == "completed")
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(try Data(contentsOf: destination) == Data("moved".utf8))
        let current = try await model.list(location: .local, path: "")
        // No change to Archive's own listing row; even a missed completion
        // notification must not let a pending dialog adopt fresh consent.
        try #require(current.contains(archive))
        #expect(!pending.validates([archive], in: current, directory: directory))
        #expect(pending.validates([sibling], in: current, directory: directory))
        selection.completed(job, in: FolderRoute(location: .local, path: ""))
        #expect(!selection.contains(archive) && selection.contains(sibling))
        do {
            try await model.mutate(op: "delete", location: .local, path: archive.name, isDir: true, expectedLocalDelete: original)
            Issue.record("The previous confirmation removed a nested Move result")
        } catch let failure as EngineFailure {
            #expect(failure.code == "changed")
        }
        #expect(try Data(contentsOf: destination) == Data("moved".utf8))
        try await model.mutate(op: "delete", location: .local, path: sibling.name, isDir: true,
                               expectedLocalDelete: pending.localIdentity(of: sibling))
        #expect(!FileManager.default.fileExists(atPath: other.path))
        var fresh = FolderSelection()
        fresh.toggle([archive], directory: directory)
        try #require(fresh.validates([archive], in: current, directory: directory))
        try await model.mutate(op: "delete", location: .local, path: archive.name, isDir: true,
                               expectedLocalDelete: fresh.localIdentity(of: archive))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: archive.name).path))
    }

    /// Keep the selection that opened a confirmation, not the name currently
    /// in that row. Exercise the actual Move and the Swift-to-Go bridge.
    @Test func confirmationLeftOpenUntilAfterAReplacingMoveCannotRemoveItsResult() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let directory = model.localRoot.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "Receipt.txt"
        let old = directory.appendingPathComponent(name)
        let source = model.localRoot.appendingPathComponent(name)
        try Data("older".utf8).write(to: old)
        try Data("moved".utf8).write(to: source)
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        for url in [source, old] {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        let item = EngineItem(name: name, path: name, isDir: false, size: 5, hasSize: true)
        var selection = FolderSelection()
        selection.toggle([item], directory: directory)
        let pending = selection
        let original = try #require(pending.localIdentity(of: item))
        try #require(pending.validates([item], in: [item], directory: directory))
        let target = TransferTarget(location: .local, directory: "Output", name: name)
        let approval = try #require(model.replacement(for: target))
        try await model.startTransfer(action: "move", name: name, source: .local, sourceDirectory: "",
                                      destination: .local, destinationDirectory: "Output", replace: true, approval: approval)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while model.transfers.first?.isActive == true && ContinuousClock.now < deadline {
            await model.refreshTransfers()
            if model.transfers.first?.isActive == true { try await Task.sleep(for: .milliseconds(20)) }
        }
        try #require(model.transfers.first?.state == "completed")
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(try Data(contentsOf: old) == Data("moved".utf8))
        #expect(!pending.validates([item], in: [item], directory: directory))
        // A delayed request past the UI check must also be refused at deletion.
        do {
            try await model.mutate(op: "delete", location: .local, path: "Output/" + name, expectedLocalDelete: original)
            Issue.record("An old confirmation removed the result of a completed Move")
        } catch let failure as EngineFailure {
            #expect(failure.code == "changed")
        }
        #expect(try Data(contentsOf: old) == Data("moved".utf8))
    }
}
