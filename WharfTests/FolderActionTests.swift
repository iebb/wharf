import Foundation
import Testing
@testable import Wharf

struct FolderActionTests {
    private func item(_ name: String, directory: Bool = false) -> EngineItem {
        EngineItem(name: name, path: name, isDir: directory, size: 1, hasSize: !directory)
    }

    @MainActor @Test(arguments: [BrowserLayout.list, .grid])
    func filteredDeselectAllClearsEveryBatchTarget(_ layout: BrowserLayout) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let items = [item("apple.txt"), item("pear.txt"), item("plum.txt")]
        var selection = FolderSelection()
        for file in items {
            try Data([1]).write(to: root.appendingPathComponent(file.name))
            selection.toggle([file], directory: root)
        }
        let cache = FolderVisibleCache()
        let route = FolderRoute(location: .local, path: "")
        let results = cache.rows(route: route, items: items, lyricsLinks: nil, query: "apple", key: .name, direction: .ascending)
        let visible = layout == .grid ? FolderGrid.rows(results, columns: 2).flatMap(\.items) : results
        #expect(visible == [items[0]])
        // Inspect a confirmation snapshot without ever submitting Delete.
        let targets = items.filter(selection.contains)
        #expect(targets == items)
        #expect(selection.validates(targets, in: items, directory: root))
        let action = selection.allAction(for: visible, searching: true)
        #expect(action == .deselectAll)
        selection.apply(action, to: visible, directory: root)
        #expect(selection.isEmpty)
        #expect(items.filter(selection.contains).isEmpty)
        #expect(!selection.validates(targets, in: items, directory: root))

        let cleared = cache.rows(route: route, items: items, lyricsLinks: nil, query: "", key: .name, direction: .ascending)
        selection.reconcile(with: cleared, complete: true, directory: root)
        #expect(cleared == items)
        #expect(selection.count == 0)
        #expect(selection.allAction(for: cleared, searching: false) == .selectAll)
        for file in items { #expect(try Data(contentsOf: root.appendingPathComponent(file.name)) == Data([1])) }
    }

    @Test func selectingResultsAddsOnlyMatchesAndRowTogglesStayIndividual() {
        let apple = item("apple.txt"), pear = item("pear.txt"), plum = item("plum.txt")
        var selection = FolderSelection()
        selection.toggle([pear], directory: nil)
        let action = selection.allAction(for: [apple], searching: true)
        #expect(action == .selectAllResults)
        selection.apply(action, to: [apple], directory: nil)
        #expect(selection.contains(apple) && selection.contains(pear) && !selection.contains(plum))
        selection.toggle([apple], directory: nil)
        #expect(selection.count == 1 && selection.contains(pear))
        let clear = selection.allAction(for: [], searching: true)
        #expect(clear == .deselectAll)
        selection.apply(clear, to: [], directory: nil)
        #expect(selection.isEmpty)
    }

    @Test func gridFallbackAffectsOnlyTheDisplayedLayout() {
        for choice in [FolderViewChoice.grid, .automatic] {
            let requested = MediaClassifier.presentation(choice: choice, items: [], fallback: .grid)
            let shown = requested.effective(accessibilitySize: true)
            #expect(shown.choice == .list)
            #expect(shown.choice.symbol == FolderViewChoice.list.symbol)
            #expect(requested.forcedListNote(accessibilitySize: true) == "Using List at this text size.")
            #expect(requested.effective(accessibilitySize: false) == .grid)
            #expect(requested.forcedListNote(accessibilitySize: false) == nil)
        }
        for requested in [FolderPresentation.list, .media(.photos), .media(.videos), .media(.music)] {
            #expect(requested.effective(accessibilitySize: true) == requested)
            #expect(requested.forcedListNote(accessibilitySize: true) == nil)
        }
    }

    @Test func editRespectsKnownSizeWithoutChangingOpenOrGuessingUnknownSizes() {
        let edit = EditorLimits.editableBytes, read = EditorLimits.readableBytes
        for (size, offersEdit) in [(edit - 1, true), (edit, true), (edit + 1, false),
                                   (read - 1, false), (read, false), (read + 1, false)] {
            var file = item("Notes.TXT")
            file.size = size
            #expect(ViewerRouter.route(for: file.name) == .editor)
            let offered = EditorRoute.file(for: file, location: .local, directory: "")
            #expect((offered != nil) == offersEdit)
            file.hasSize = false
            #expect(EditorRoute.file(for: file, location: .local, directory: "") != nil)
        }
        #expect(EditorRoute.file(for: item("Notes.txt", directory: true), location: .local, directory: "") == nil)
        #expect(EditorRoute.file(for: item("Notes.pdf"), location: .local, directory: "") == nil)
    }

    @Test func getInfoUsesTheGenericKindForExtensionlessFiles() {
        #expect(FileSort.kind(item("Notes.pdf", directory: true)) == "Folder")
        #expect(FileSort.kind(item("Makefile")) == "File")
        #expect(FileSort.kind(item("Notes.pdf")) == "PDF")
    }
}
