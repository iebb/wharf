import AVFoundation
import Foundation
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
