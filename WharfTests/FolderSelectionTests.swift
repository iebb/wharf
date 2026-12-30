import Foundation
import Testing
@testable import Wharf

/// Preflight only: none of these tests submit a Delete operation.
struct FolderSelectionTests {
    private let a = EngineItem(name: "Sample.txt", path: "a", isDir: false, size: 10, hasSize: true)
    private let b = EngineItem(name: "Other.txt", path: "b", isDir: false, size: 20, hasSize: true)

    @Test func completeListingReconcilesAllRowsNotOnlyVisibleRows() {
        var selection = FolderSelection()
        selection.toggle([a, b], directory: nil)
        selection.reconcile(with: [a], complete: false, directory: nil)
        #expect(selection.count == 2)
        selection.reconcile(with: [b, a], complete: true, directory: nil)
        #expect(selection.count == 2)
        // Deselect just the visible item in a filtered list.
        selection.toggle([a], directory: nil)
        #expect(!selection.contains(a) && selection.contains(b))
        selection.reconcile(with: [a], complete: true, directory: nil)
        #expect(selection.isEmpty)
        selection.reconcile(with: [a, b], complete: true, directory: nil)
        #expect(selection.isEmpty)
    }

    @Test func successfulItemsLeaveButAGenuineFailureRemainsSelected() {
        var selection = FolderSelection()
        selection.toggle([a, b], directory: nil)
        selection.remove(a) // The mutation of A succeeded, the mutation of B failed.
        selection.reconcile(with: [], complete: false, directory: nil)
        #expect(selection.count == 1 && selection.contains(b))
        selection.reconcile(with: [a, b], complete: true, directory: nil)
        #expect(!selection.contains(a) && selection.contains(b))
        selection.reconcile(with: [], complete: true, directory: nil)
        #expect(selection.isEmpty)
    }

    @Test func preflightRejectsMissingAmbiguousOrReplacedTargets() {
        var selected = FolderSelection()
        selected.toggle([a, b], directory: nil)
        #expect(selected.validates([a, b], in: [b, a], directory: nil))
        #expect(!selected.validates([a, b], in: [b], directory: nil))
        #expect(!selected.validates([a], in: [a, a], directory: nil))
        var directory = a, renamed = a, otherID = a, changed = a, edited = a
        directory.isDir = true
        renamed.name = "Renamed.txt"
        otherID.path = "another-opaque-id"
        changed.size += 1
        edited.modTime = "2026-05-01T12:34:56Z"
        for replacement in [directory, renamed, otherID, changed, edited] {
            let newListing = [replacement, b]
            #expect(!selected.validates([a], in: newListing, directory: nil))
            #expect(!selected.validates([a, b], in: newListing, directory: nil))
            var current = selected
            current.reconcile(with: newListing, complete: true, directory: nil)
            #expect(current.count == 1 && current.contains(b))
            #expect(!current.contains(replacement))
        }
    }

    @MainActor @Test func remoteDeleteMenuRequiresTheOriginalListingAndBinding() throws {
        let source = FolderView.Source(route: FolderRoute(location: .connection(UUID()), path: "Here"), revision: UUID())
        let request = UUID()
        let original = FolderView.Listing(request: request, source: source, items: [a, b], lyricsLinks: MusicLyricsLinks())
        let menu = try #require(FolderView.Deletion([a], in: original, directory: nil))
        let selection = FolderSelection()
        #expect(menu.matches(original, request: request, directory: nil, selection: selection))
        var relinked = source
        relinked.revision = UUID()
        var namesake = a
        namesake.path = "different-id"
        for stale in [
            FolderView.Listing(request: UUID(), source: source, items: [a, b], lyricsLinks: MusicLyricsLinks()),
            FolderView.Listing(request: request, source: relinked, items: [a, b], lyricsLinks: MusicLyricsLinks()),
            FolderView.Listing(request: request, source: source, items: [namesake, b], lyricsLinks: MusicLyricsLinks())
        ] {
            #expect(!menu.matches(stale, request: request, directory: nil, selection: selection))
        }
    }

    @Test func aSameSizeLocalReplacementCannotInheritASelectionOrConfirmation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(a.name)
        try Data(repeating: 1, count: 10).write(to: url)
        var selected = FolderSelection()
        selected.toggle([a], directory: directory)
        #expect(selected.validates([a], in: [a], directory: directory))
        try Data(repeating: 2, count: 10).write(to: url, options: .atomic)
        #expect(!selected.validates([a], in: [a], directory: directory))
        selected.reconcile(with: [a], complete: true, directory: directory)
        #expect(selected.isEmpty)
    }

    @Test func onlyConfirmedMovesInThisFolderRetireTheirSources() {
        var selection = FolderSelection()
        selection.toggle([a, b], directory: nil)
        let route = FolderRoute(location: .local, path: "Here")
        var job = TransferJob(id: "test", action: "move", name: a.name, source: .local, sourcePath: "Here/\(a.name)",
                              sourceLabel: "", destination: .local, destinationDirectory: "", destinationName: a.name,
                              destinationLabel: "", state: "failed", bytes: 0, total: 10, message: "", code: "",
                              sourcePresent: true, destinationExists: false, newNames: [], replace: false)
        selection.completed(job, in: route)
        #expect(selection.count == 2)
        job.state = "completed"
        job.sourcePresent = false
        selection.completed(job, in: FolderRoute(location: .local, path: "Elsewhere"))
        #expect(selection.count == 2)
        selection.completed(job, in: route)
        selection.reconcile(with: [a, b], complete: true, directory: nil)
        #expect(!selection.contains(a) && selection.contains(b))
    }
}
