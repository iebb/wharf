import Foundation
import Testing
@testable import Wharf

@MainActor
struct PhotoViewerReturnTests {
    private let folder = FolderRoute(location: .local, path: "Caf\u{00E9}")
    private let first = EngineItem(name: "A.jpg", path: "A.jpg", isDir: false, size: 5, hasSize: true,
                                   modTime: "2026-04-15T12:00:00Z")
    private let last = EngineItem(name: "B.jpg", path: "B.jpg", isDir: false, size: 6, hasSize: true,
                                  modTime: "2026-01-15T12:00:00Z")

    private func withViewer(_ body: (ViewerCenter) throws -> Void) rethrows {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let viewer = ViewerCenter(model: model, playback: PlaybackController(model: model)) { _ in
            Issue.record("Restoring focus must not fetch anything")
            throw CancellationError()
        }
        try body(viewer)
    }

    @Test(arguments: [true, false])
    func doneRestoresTheLastPageOnlyOnceInTheRightFolder(wide: Bool) throws {
        try withViewer { viewer in
            viewer.regularWidth = wide
            viewer.open(first, location: folder.location, directory: folder.path, siblings: [first, last])
            viewer.gallery?.index = 1
            let selected = try #require(viewer.gallery?.files.last)
            viewer.closeSurface()
            #expect(viewer.gallery == nil)
            #expect(viewer.takePhotoReturn(in: FolderRoute(location: .shareInbox, path: folder.path)) == nil)
            #expect(viewer.takePhotoReturn(in: FolderRoute(location: .local, path: "")) == nil)
            #expect(viewer.takePhotoReturn(in: FolderRoute(location: .local, path: "Cafe\u{0301}")) == nil)
            let photo = try #require(viewer.takePhotoReturn(in: folder))
            #expect(photo.id == selected.id)
            #expect(photo.name == last.name)
            #expect(viewer.takePhotoReturn(in: folder) == nil)

            // The remounted grid uses the current capture dates and width.
            let known = [last.path: MediaDetails(date: try Date("2025-06-15T12:00:00Z", strategy: .iso8601))]
            let sort = MediaSortState()
            let visible = [first, last]
            let sections = MediaOrdering.photos(visible, sort: sort, known: known)
            try #require(sections.count == 2)
            let expected = try #require(MediaOrdering.lines(sections[1], columns: 4).first)
            #expect(MediaOrdering.photoReturnRow(photo, visible: visible, sort: sort, known: known, width: 393) == expected.id)
            #expect(MediaOrdering.photoReturnRow(photo, visible: [first], sort: sort, known: known, width: 393) == nil)
        }
    }

    @Test func removalOrChangingDestinationsDiscardsPendingFocus() {
        withViewer { viewer in
            viewer.regularWidth = true
            viewer.open(first, location: folder.location, directory: folder.path, siblings: [first])
            viewer.closeSurface()
            viewer.forget(folder.location)
            #expect(viewer.takePhotoReturn(in: folder) == nil)
            viewer.open(first, location: folder.location, directory: folder.path, siblings: [first])
            viewer.chooseLocation(.shareInbox) { _ in }
            #expect(viewer.takePhotoReturn(in: folder) == nil)
            viewer.open(first, location: folder.location, directory: folder.path, siblings: [first])
            viewer.forget(folder.location)
            #expect(viewer.gallery == nil)
            #expect(viewer.takePhotoReturn(in: folder) == nil)
        }
    }

    @Test func noReturnToAReplacementOrRetiredListing() {
        var item = last
        let scope = MusicScope()
        item.musicScope = scope
        let photo = FileRef(item, location: folder.location, directory: folder.path)
        func row(_ candidate: EngineItem) -> String? {
            MediaOrdering.photoReturnRow(photo, visible: [candidate], sort: MediaSortState(), known: [:], width: 720)
        }
        #expect(row(item) != nil)
        var changed = item
        changed.size += 1
        #expect(row(changed) == nil)
        changed = item
        changed.path = "another-handle"
        #expect(row(changed) == nil)
        changed = item
        changed.musicScope = MusicScope()
        #expect(row(changed) == nil)
        scope.retire()
        #expect(row(item) == nil)
    }
}
