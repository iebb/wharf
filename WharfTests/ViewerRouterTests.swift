import AVFoundation
import Foundation
import SwiftUI
import Testing
@testable import Wharf

struct ViewerRouterTests {
    @Test(arguments: [
        ("Holiday.MP4", ViewerRoute.video), ("clip.mov", .video), ("show.m4v", .video), ("film.mkv", .video), ("x.webm", .video),
        ("song.mp3", .audio), ("track.M4A", .audio), ("lossless.flac", .audio), ("voice.opus", .audio), ("tone.wav", .audio),
        ("photo.JPG", .image), ("scan.heic", .image), ("pic.png", .image),
        ("report.pdf", .quickLook), ("deck.pptx", .quickLook), ("sheet.xlsx", .quickLook), ("letter.docx", .quickLook),
        ("README.md", .editor), ("main.swift", .editor), ("config.yaml", .editor), ("notes.txt", .editor), ("index.html", .editor),
        ("tool.py", .editor), ("settings.json", .editor), ("Makefile", .editor), ("table.csv", .quickLook),
        ("archive.zip", .unsupported), ("blob.bin", .unsupported), ("notes", .unsupported), ("", .unsupported),
    ])
    func routesByType(name: String, route: ViewerRoute) {
        #expect(ViewerRouter.route(for: name) == route)
    }

    /// Edit is offered exactly for the files Open sends to the editor.
    @Test(arguments: ["main.swift", "README.md", "Makefile", "table.csv", "film.mkv", "report.pdf", "blob.bin"])
    func editActionFollowsTheRouter(name: String) {
        let item = EngineItem(name: name, path: name, isDir: false, size: 1, hasSize: true)
        let file = EditorRoute.file(for: item, location: .local, directory: "Docs")
        #expect((file != nil) == (ViewerRouter.route(for: name) == .editor))
        if let file { #expect(file.id.path == "Docs/\(name)") }
    }

    @Test func playableMatchesPlayerRoutes() {
        #expect(ViewerRouter.isPlayable("a.mp4"))
        #expect(ViewerRouter.isPlayable("a.mp3"))
        #expect(!ViewerRouter.isPlayable("a.png"))
        #expect(!ViewerRouter.isPlayable("a.txt"))
    }

    @Test func unsupportedFormatIsOnlyClaimedForFormatErrors() {
        let format = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.fileFormatNotRecognized.rawValue)
        #expect(PlaybackText.isFormatError(format))
        let wrapped = NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [NSUnderlyingErrorKey: format])
        #expect(PlaybackText.isFormatError(wrapped))
        #expect(!PlaybackText.isFormatError(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
        #expect(!PlaybackText.isFormatError(NSError(domain: AVFoundationErrorDomain, code: -11800)))
    }

    @Test func readFailuresUseMappedCauses() {
        #expect(PlaybackText.readMessage(code: "timeout").contains("didn't respond"))
        #expect(!PlaybackText.readMessage(code: "other").localizedCaseInsensitiveContains("corrupt"))
    }

    @Test(arguments: [false, true]) @MainActor
    func playlistEditorRetainsItsPlayerHostUntilDismissal(inColumn: Bool) {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let viewer = ViewerCenter(model: model, playback: PlaybackController(model: model))
        viewer.regularWidth = inColumn
        viewer.present(.nowPlaying)
        let host = viewer.frontHost
        let request = UUID()
        viewer.beginPlayerPlaylist(request)
        viewer.regularWidth = !inColumn
        viewer.endPlayerPlaylist(UUID())
        #expect(viewer.columnMode == inColumn && viewer.frontHost == host)
        viewer.endPlayerPlaylist(request)
        #expect(viewer.columnMode != inColumn && viewer.surface == .nowPlaying)

        viewer.beginPlayerPlaylist(UUID())
        viewer.regularWidth = inColumn
        viewer.closeSurface()
        #expect(viewer.columnMode == inColumn)
    }

    @Test @MainActor func folderPushesAndSidebarChoiceKeepTheSameBackHistory() {
        let root = FolderRoute(location: .local, path: "")
        let parent = FolderRoute(location: .local, path: "Local Shelf")
        let child = FolderRoute(location: .local, path: "Local Shelf/Quiet Pier")
        var browser = BrowserNavigation(.location(.local))
        browser.path.append(parent)
        browser.path.append(child)
        let sidebar = BrowserNavigation(.location(.local), children: [parent, child])
        #expect(browser.path == sidebar.path)
        browser.path.removeLast()
        #expect(browser.selected == .location(.local))
        #expect(browser.path == NavigationPath([root, parent]))
        browser.path.removeLast(2)
        #expect(browser.selected == nil && browser.location == nil)
    }

    @Test @MainActor func rebindingDropsOldChildrenButKeepsTheCorrectRoot() {
        let place = LocationRef.connection(UUID())
        let folder = FolderRoute(location: place, path: "opaque-id")
        var browser = BrowserNavigation(.location(place), children: [folder])
        browser.invalidate(place, removed: false)
        #expect(browser.path == NavigationPath([FolderRoute(location: place, path: "")]))
        browser.invalidate(place, removed: true)
        #expect(browser.path.isEmpty && browser.selected == nil)

        browser = BrowserNavigation(.media(.music))
        browser.browse(folder, in: .music)
        browser.invalidate(place, removed: true)
        #expect(browser.path == NavigationPath([MediaLibrary.music]))
        #expect(browser.location == nil && browser.selected == .media(.music))
    }

    @Test func backgroundAudioIsDeclared() throws {
        let modes = try #require(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])
        #expect(modes == ["audio"])
    }
}

/// Choosing a sidebar location while a viewer is open.
struct SidebarChoiceTests {
    let other = LocationRef.connection(UUID())

    @Test func withNothingOpenAChoiceShowsTheTopLevel() {
        #expect(ViewerCenter.folderStack(choosing: .local, openFolder: nil).isEmpty)
    }

    @Test func anotherLocationShowsItsTopLevel() {
        let open = FolderRoute(location: .local, path: "Verification files")
        #expect(ViewerCenter.folderStack(choosing: other, openFolder: open).isEmpty)
    }

    @Test func theOpenFilesLocationShowsItsFolder() {
        let open = FolderRoute(location: other, path: "Media/Audio/Live")
        #expect(ViewerCenter.folderStack(choosing: other, openFolder: open) == [
            FolderRoute(location: other, path: "Media"),
            FolderRoute(location: other, path: "Media/Audio"),
            FolderRoute(location: other, path: "Media/Audio/Live"),
        ])
    }

    @Test func aFileAtTheTopLevelShowsTheTopLevel() {
        #expect(ViewerCenter.folderStack(choosing: .local, openFolder: FolderRoute(location: .local, path: "")).isEmpty)
    }
}

@MainActor
struct LocationRebindingTests {
    @Test func reselectingAnotherFolderOrChangingTheRootRetiresItsListingButRenamingDoesNot() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let id = UUID(), linked = UUID()
        model.connections = [Connection(id: id, name: "Fixture", service: .webdav, address: "", port: nil, user: "", share: "", startFolder: "A", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
        model.pickedFolders = [PickedFolder(id: linked, name: "Report", bookmark: Data([1]))]
        let previous = BrowserBinding.all(in: model)
        model.connections[0].name = "New title"
        #expect(BrowserBinding.all(in: model) == previous)
        model.connections[0].startFolder = "B"
        model.pickedFolders[0].bookmark = Data([2])
        let next = BrowserBinding.all(in: model)
        #expect(next[.folder(linked)] != previous[.folder(linked)])
        #expect(next[.connection(id)] != previous[.connection(id)])
    }

    @Test func changingOnlyStorageCredentialsRetiresTheCleanEditorButRenamingDoesNot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        var place = Connection(id: UUID(), name: "Fixture", service: .s3Compatible, address: "https://storage.invalid",
                               port: nil, user: "", share: "", startFolder: "Docs", guest: false, usesPrivateKey: false,
                               hostKey: "", fingerprint: "", bucket: "bucket", region: "test")
        defer { model.remove(place) }
        try model.upsert(place, password: "fixture-secret-a", keyPEM: nil, passphrase: nil, accessKey: "fixture-a")
        let location = LocationRef.connection(place.id)
        let file = FileRef(location: location, directory: "", name: "report.txt", size: nil)
        let viewer = ViewerCenter(model: model, playback: PlaybackController(model: model)) { request in
            #expect(request.op == "readText")
            let text = request.spec?.accessKey == "fixture-a" ? "first" : "second"
            return EngineResponse(ok: true, data: EngineData(data: Data(text.utf8).base64EncodedString(), sha256: text, writable: true))
        }
        viewer.regularWidth = true
        viewer.openEditor(file)
        let first = try #require(viewer.editorSession)
        for _ in 0..<100 where first.phase == .loading { await Task.yield() }
        try #require(first.loaded?.text == "first")
        #expect(!first.isDirty)
        let original = BrowserBinding.all(in: model)[location]
        place.name = "New title"
        try model.upsert(place, password: nil, keyPEM: nil, passphrase: nil)
        #expect(BrowserBinding.all(in: model)[location] == original)
        try model.upsert(place, password: nil, keyPEM: nil, passphrase: nil, accessKey: "fixture-b")
        let changed = BrowserBinding.all(in: model)[location]
        #expect(changed != original)
        // RootView invalidates a viewer when this binding changes.
        if changed != original { viewer.forget(location) }
        #expect(viewer.editorSession == nil)
        viewer.openEditor(file)
        let second = try #require(viewer.editorSession)
        for _ in 0..<100 where second.phase == .loading { await Task.yield() }
        #expect(second.loaded?.text == "second")
        try model.upsert(place, password: "fixture-secret-b", keyPEM: nil, passphrase: nil)
        #expect(BrowserBinding.all(in: model)[location] != changed)
    }

    @Test func privateKeyAndPassphraseChangesRetireTheListing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let place = Connection(id: UUID(), name: "Fixture", service: .sftp, address: "storage.invalid", port: 22,
                               user: "fixture", share: "", startFolder: "", guest: false, usesPrivateKey: true,
                               hostKey: "", fingerprint: "")
        defer { model.remove(place) }
        try model.upsert(place, password: nil, keyPEM: "fixture-a", passphrase: "fixture")
        let first = BrowserBinding.all(in: model)
        try model.upsert(place, password: nil, keyPEM: "fixture-b", passphrase: nil)
        let second = BrowserBinding.all(in: model)
        #expect(second != first)
        try model.upsert(place, password: nil, keyPEM: nil, passphrase: "")
        #expect(BrowserBinding.all(in: model) != second)
    }

    @Test func aPendingChangeCannotRedirectOrDiscardAnUnsavedEditor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let viewer = ViewerCenter(model: model, playback: PlaybackController(model: model)) { _ in
            EngineResponse(ok: true, data: EngineData(data: Data("first".utf8).base64EncodedString(), sha256: "fixture", writable: true))
        }
        viewer.openEditor(FileRef(location: .local, directory: "", name: "report.txt", size: nil))
        let session = try #require(viewer.editorSession)
        for _ in 0..<100 where session.phase == .loading { await Task.yield() }
        try #require(session.phase == .ready)
        session.markEdited()
        session.keepDraft("newer")
        var changes = 0
        viewer.beforeChanging(.local) { changes += 1 }
        #expect(viewer.editorCloseRequest == 1)
        #expect(changes == 0)
        viewer.keepEditorOpen()
        #expect(session.loaded?.text == "newer")
        #expect(session.isDirty)
        viewer.closeSurface()
        #expect(changes == 0)
        viewer.beforeChanging(.local) { changes += 1 }
        #expect(changes == 1)
    }
}

@MainActor
@Suite(.serialized)
struct PlayerShareExitTests {
    @Test(arguments: [true, false], ["transferStart", "transferStatus"])
    func doneCancelsDelayedShare(video: Bool, delay: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let place = Connection(id: UUID(), name: "Fixture", service: .webdav, address: "https://storage.invalid",
                               port: nil, user: "", share: "", startFolder: "", guest: false, usesPrivateKey: false,
                               hostKey: "", fingerprint: "")
        model.connections = [place]
        var held: CheckedContinuation<Void, Never>?
        var returned = false
        var cancellations: [String] = []
        let playback = PlaybackController(model: model)
        let viewer = ViewerCenter(model: model, playback: playback) { request in
            if request.op == delay {
                await withCheckedContinuation { held = $0 }
                returned = true
            }
            switch request.op {
            case "transferStart": return EngineResponse(ok: true, data: EngineData(id: "fixture"))
            case "transferStatus": return EngineResponse(ok: true, data: EngineData(state: "completed"))
            case "transferCancel": cancellations.append(request.id ?? "")
            default: Issue.record("Unexpected request: \(request.op)")
            }
            return EngineResponse(ok: true)
        }
        viewer.surface = video ? .video : .nowPlaying
        viewer.share(FileRef(location: .connection(place.id), directory: "", name: video ? "clip.mp4" : "track.mp3", size: 123))
        for _ in 0..<1000 where held == nil { await Task.yield() }
        let pending = try #require(held)
        #expect(viewer.fetching != nil)
        if video {
            viewer.closeVideo(for: UUID()) // a stale item cannot cancel the current share
            #expect(viewer.fetching != nil)
            viewer.closeVideo(for: playback.itemID)
        } else {
            viewer.surface = nil // minimize Now Playing
        }
        #expect(viewer.surface == nil)
        #expect(viewer.fetching == nil)
        pending.resume()
        for _ in 0..<1000 where !returned || (cancellations.isEmpty && viewer.shareFile == nil) { await Task.yield() }
        #expect(returned)
        #expect(cancellations == ["fixture"])
        #expect(viewer.shareFile == nil)
        #expect(viewer.fetchError == nil)
    }
}
