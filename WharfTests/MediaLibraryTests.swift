import Foundation
import Testing
@testable import Wharf

@MainActor
struct MediaLibraryTests {
    @Test func homeSearchUsesDestinationNamesOnly() {
        #expect(MediaLibrary.matching("", hidden: false) == [.music, .videos])
        #expect(MediaLibrary.matching(MediaLibrary.music.title.lowercased(), hidden: false) == [.music])
        #expect(MediaLibrary.matching(MediaLibrary.videos.title.uppercased(), hidden: false) == [.videos])
        #expect(MediaLibrary.matching("track.flac", hidden: false).isEmpty)
        #expect(MediaLibrary.matching("", hidden: true).isEmpty)
        #expect(MediaLibrary.matching(MediaLibrary.music.title, hidden: true).isEmpty)
        #expect(HomeDestination.location(.local).library == nil)
        #expect(HomeDestination.media(.music).library?.kind == .music)
        #expect(HomeDestination.media(.videos).library?.kind == .videos)
    }

    @Test func folderPickerDoesNotRouteMailChatsOrSamplesAsOrdinaryFolders() {
        for service in Service.allCases {
            switch service {
            case .email, .telegram, .dropboxSample, .oneDriveSample, .googleDriveSample:
                #expect(!MediaLibraryFolderBrowser.supports(service))
            case .webdav, .smb, .sftp, .ftp, .s3, .s3Compatible:
                #expect(MediaLibraryFolderBrowser.supports(service))
            }
        }
    }

    @Test func mediaVisitsNeverReplaceSavedFolderViews() throws {
        let name = "MediaLibraryTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = FolderViewStore(defaults: defaults)
        let location = LocationRef.connection(UUID())
        store.setChoice(.grid, location, path: "Sessions")
        for library in MediaLibrary.allCases {
            let choice = store.browsingChoice(location, path: "Sessions", initial: .automatic, libraryKind: library.kind)
            #expect(FolderPresentation(choice, fallback: .list).mediaKind == library.kind)
            #expect(store.browsingChoice(location, path: "Sessions", initial: .automatic, libraryKind: nil) == .grid)
            let child = store.browsingChoice(location, path: "Sessions/East", initial: .automatic, libraryKind: library.kind)
            #expect(child == choice)
            #expect(store.choice(location, path: "Sessions/East") == .automatic)
        }
    }

    @Test func thumbnailLookupRejectsUnscopedAndNonlocalEntries() throws {
        func file(_ directory: String, _ name: String, location: LocationRef = .local) -> FileRef {
            FileRef(location: location, directory: directory, name: name, size: 100, modTime: "2026-01-01T00:00:00Z")
        }
        for library in MediaLibrary.allCases {
            let name = library == .music ? "Track.flac" : "Clip.mov"
            let east = try #require(MediaLibraryArtwork.key(file: file("East", name), library: library))
            let west = try #require(MediaLibraryArtwork.key(file: file("West", name), library: library))
            #expect(east != west)
            let remote = file("East", name, location: .connection(UUID()))
            #expect(MediaLibraryArtwork.key(file: remote, library: library) == nil)
            let staged = file("East", name, location: .shareInbox)
            #expect(MediaLibraryArtwork.key(file: staged, library: library) == nil)
        }
        #expect(MediaLibraryArtwork.key(file: file("", "Clip.mov"), library: .videos) == nil)
    }

    @Test func progressRequiresARealResumeTargetAndLength() throws {
        #expect(MediaLibraryProgress(resumeAt: nil, duration: 1320) == nil)
        #expect(MediaLibraryProgress(resumeAt: 754, duration: nil) == nil)
        #expect(MediaLibraryProgress(resumeAt: 0, duration: 1320) == nil)
        #expect(MediaLibraryProgress(resumeAt: .nan, duration: 1320) == nil)
        #expect(MediaLibraryProgress(resumeAt: 754, duration: .infinity) == nil)
        #expect(MediaLibraryProgress(resumeAt: 1320, duration: 1320) == nil)
        let progress = try #require(MediaLibraryProgress(resumeAt: 754, duration: 1320))
        #expect(progress.played == 754)
        #expect(progress.remaining == 566)
        #expect(progress.fraction == 754.0 / 1320.0)
        #expect(!progress.spoken.contains(":"))
    }
}
