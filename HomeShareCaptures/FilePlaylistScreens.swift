#if DEBUG && targetEnvironment(simulator)
import UIKit
import XCTest

/// Each method starts with an isolated set of generated files and no playlists.
/// Only the explicitly cold launches within a test share that test's store.
final class FilePlaylistScreens: XCTestCase {
    @MainActor private lazy var app = XCUIApplication()
    private let root = UUID()
    private var playlistName = "Night Ferry"
    private let addTitle = "Add to Local Playlist"
    private let device = "On My iPhone"

    override func setUp() { continueAfterFailure = false }

    @MainActor func testFileMenuFirstPlaylistAndDuplicate() throws {
        playlistName = "Night Ferry Across the Harbour and Back to the Old Lighthouse"
        app.launchEnvironment["WHARF_SAMPLE_RECEIPT"] = "capture"
        try FileSample.launch(app, root: root)
        defer { app.terminate() }

        let add = songMenu(FileSample.flac)
        capture("FileMenu")
        add.tap()
        nameFirstPlaylist(track: flacTitle, details: device)
        capture("FirstTrack")
        tap("playlist-save")
        ready(FileSample.row("Archive", in: app))
        capture("Saved") // Long confirmation above the first folder, before it fades.
        backInFiles(FileSample.flac)

        songMenu(FileSample.flac).tap()
        checkAlreadyAdded()
        capture("AlreadyAdded")
        tap("playlist-cancel")
        backInFiles(FileSample.flac)
        try reopenPlaylists()
        openSavedList([flacTitle])
    }

    @MainActor func testGridExistingPlaylistAndColdReplay() throws {
        try FileSample.launch(app, root: root)
        defer { app.terminate() }

        // Both rows are named Harbor.wav. Only their directory, version and
        // actual audio differ. Never seed the list by playing either one.
        songMenu(FileSample.wave).tap()
        nameFirstPlaylist(track: "Harbor", details: device)
        tap("playlist-save")
        backInFiles(FileSample.wave)
        ready(FileSample.row("Archive", in: app)).tap()
        present(app.navigationBars["Archive"].firstMatch)
        ready(FileSample.row(FileSample.wave, in: app))
        tap("View Options")
        ready(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Grid'")).firstMatch).tap()
        present(app.buttons.matching(NSPredicate(format: "label == 'View Options' AND value == 'Grid'")).firstMatch)
        let add = songMenu(FileSample.wave)
        capture("GridMenu")
        add.tap()
        let destination = ready(buttons("playlist-add-destination-").firstMatch)
        XCTAssertEqual(destination.label, playlistName)
        XCTAssertEqual(destination.value as? String, "1 track")
        ready(app.buttons["playlist-create"].firstMatch)
        capture("Existing")
        destination.tap()
        backInFiles(FileSample.wave)

        try reopenPlaylists()
        openSavedList(["Harbor", "Harbor"])
        capture("Relaunch")
        ready(buttons("playlist-track-").firstMatch).tap()
        try verifyHarbor(seconds: 45)
        capture("Root45s")
        tap("Next")
        try verifyHarbor(seconds: 15)
        capture("Archive15s")
    }

    @MainActor func testCopyPlaylistCancel() throws {
        try FileSample.launch(app, root: root)
        defer { app.terminate() }

        openCopyInPlaylistFolder()
        tap("copy-playlist-add")
        nameFirstPlaylist(track: flacTitle, details: device)
        capture("CopyDraft")
        tap("playlist-cancel")
        checkCopyDestination()
        capture("CopyRestored")
        tap("Cancel")
        backInFiles(FileSample.flac)
        try reopenPlaylists()
        text("No Playlists")
        XCTAssertFalse(buttons("playlist-row-").firstMatch.exists)
    }

    @MainActor func testCopyPlaylistSave() throws {
        playlistName = "Night Ferry Across the Harbour and Back to the Old Lighthouse"
        app.launchEnvironment["WHARF_SAMPLE_RECEIPT"] = "capture"
        try FileSample.launch(app, root: root, size: .extraExtraExtraLarge)
        defer { app.terminate() }

        openCopyInPlaylistFolder()
        tap("copy-playlist-add")
        nameFirstPlaylist(track: flacTitle, details: device)
        tap("playlist-save")
        // No Cancel or Copy Here tap: success itself must dismiss both sheets.
        ready(FileSample.row("Archive", in: app))
        capture("CopySaved")
        backInFiles("Archive")
        ready(FileSample.row("Playlist", in: app)).tap()
        present(app.navigationBars["Playlist"].firstMatch)
        text("This Folder Is Empty")
        XCTAssertFalse(FileSample.row(FileSample.flac, in: app).exists)
        capture("EmptyFolder")
        try reopenPlaylists()
        openSavedList([flacTitle])
        capture("CopyRelaunch")
    }

    @MainActor func testNonMusicFile() throws {
        try FileSample.launch(app, root: root)
        defer { app.terminate() }

        ready(FileSample.row(FileSample.notes, in: app)).press(forDuration: 1.2)
        let copy = ready(copyMenuItem)
        checkNoPlaylistAction()
        capture("TextMenu")
        copy.tap()
        ready(localDestination)
        checkNoPlaylistAction()
        XCTAssertFalse(app.buttons["copy-playlist-add"].firstMatch.exists)
        tap("Cancel")
        backInFiles(FileSample.notes)
    }

    /// The fictional Telegram chat browser has photos and text only. The
    /// paused provider has an eligible song, a protected song and a local
    /// namesake; exercise the actual Now Playing menu, not an account login.
    @MainActor func testTelegramPlayerSongMenu() throws {
        try FileSample.launch(app, root: root, mode: "paused")
        defer { app.terminate() }

        let paused = player("Lantern Row, Quay Lines", state: "Paused")
        XCTAssertTrue(paused.waitForExistence(timeout: 75))
        tap("player-options")
        let add = ready(playlistActions.firstMatch)
        XCTAssertEqual(add.label, addTitle)
        XCTAssertEqual(playlistActions.count, 1)
        capture("TelegramMenu")
        add.tap()
        nameFirstPlaylist(track: "Lantern Row", details: "Quay Lines, From Telegram")
        capture("TelegramDraft")
        tap("playlist-save")
        present(paused)
        tap("player-options")
        ready(playlistActions.firstMatch).tap()
        checkAlreadyAdded()
        tap("playlist-cancel")
        tap("Up Next")
        for (title, position) in [("Crosswind", "1 of 2"), ("Lantern Row", "2 of 2")] {
            present(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND value == %@", title, position)).firstMatch)
        }
        XCTAssertTrue(paused.exists)
        capture("TelegramQueue")
        tap("Next")
        present(player("Crosswind, Quay Lines", state: "Paused"))
        tap("player-options")
        ready(app.descendants(matching: .any)["Get Info"].firstMatch)
        checkNoPlaylistAction()
        capture("ProtectedMenu")
    }
}

@MainActor private extension FilePlaylistScreens {
    var flacTitle: String { (FileSample.flac as NSString).deletingPathExtension }

    // Native context menus may omit a SwiftUI identifier or surface a menu
    // item instead of a button. Don't count its nested text as another action.
    var playlistActions: XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "(elementType == %d OR elementType == %d) AND (identifier == 'playlist-add' OR label == %@)",
            XCUIElement.ElementType.button.rawValue, XCUIElement.ElementType.menuItem.rawValue, addTitle
        ))
    }

    var copyMenuItem: XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "label IN %@", ["Copy To…", "Copy To...", "Copy To"])
        ).firstMatch
    }

    func songMenu(_ file: String) -> XCUIElement {
        ready(FileSample.row(file, in: app)).press(forDuration: 1.2)
        let add = ready(playlistActions.firstMatch)
        XCTAssertEqual(add.label, addTitle)
        XCTAssertEqual(playlistActions.count, 1)
        XCTAssertLessThan(add.frame.midY, ready(copyMenuItem).frame.midY)
        return add
    }

    func checkNoPlaylistAction() {
        XCTAssertFalse(playlistActions.firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'playlist-create' OR label IN %@", ["Create a Local Playlist", "Add to Playlist", addTitle]
        )).firstMatch.exists)
    }

    func nameFirstPlaylist(track: String, details: String) {
        let field = ready(app.textFields["playlist-name"].firstMatch)
        let summary = present(app.descendants(matching: .any)["playlist-first-track"].firstMatch)
        XCTAssertEqual(summary.label, "First Track, \(track)")
        XCTAssertEqual(summary.value as? String, details)
        XCTAssertFalse(app.buttons["playlist-save"].firstMatch.isEnabled)
        field.tap()
        field.typeText(playlistName)
        XCTAssertEqual(field.value as? String, playlistName)
        ready(app.buttons["playlist-save"].firstMatch)
    }

    func checkAlreadyAdded() {
        let already = present(app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'playlist-already-added-'")
        ).firstMatch)
        XCTAssertEqual(already.label, playlistName)
        XCTAssertEqual(already.value as? String, "1 track, Already Added")
        XCTAssertFalse(buttons("playlist-add-destination-").firstMatch.exists)
        ready(app.buttons["playlist-create"].firstMatch)
    }

    var localDestination: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != 'BackButton' AND identifier != 'on-my-device'", device)).firstMatch
    }

    func openCopyInPlaylistFolder() {
        ready(FileSample.row(FileSample.flac, in: app)).press(forDuration: 1.2)
        ready(copyMenuItem).tap()
        ready(localDestination).tap()
        present(app.descendants(matching: .any)["copy-destination"].firstMatch)
        ready(FileSample.row("Playlist", in: app)).tap()
        checkCopyDestination()
    }

    func checkCopyDestination() {
        let shortcut = ready(app.buttons["copy-playlist-add"].firstMatch)
        XCTAssertEqual(shortcut.label, addTitle)
        let elements = app.descendants(matching: .any)
        XCTAssertEqual(present(elements["copy-source"].firstMatch).label, FileSample.flac)
        XCTAssertEqual(present(elements["copy-empty"].firstMatch).label, "No subfolders here.")
        XCTAssertEqual(present(elements["copy-destination"].firstMatch).label, "Destination folder, Playlist")
        let here = ready(app.buttons["copy-here"].firstMatch)
        XCTAssertEqual(here.label, "Copy Here")
        XCTAssertEqual(here.value as? String, "\(device), Playlist")
    }

    func backInFiles(_ file: String) {
        ready(FileSample.row(file, in: app))
        XCTAssertFalse(app.buttons["playlist-cancel"].firstMatch.exists)
        XCTAssertFalse(app.buttons["copy-playlist-add"].firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["copy-source"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Open Now Playing"].firstMatch.exists)
    }

    func reopenPlaylists() throws {
        // Inspect the live transfer list before termination can clear it.
        tap("Transfers")
        text("No Transfers")
        XCTAssertFalse(app.buttons["Clear Finished"].firstMatch.isEnabled)
        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        try FileSample.launch(app, root: root, mode: "music")
        text("No Recent Music")
        XCTAssertFalse(app.buttons["Open Now Playing"].firstMatch.exists)
        tap("playlists")
    }

    func openSavedList(_ titles: [String]) {
        let row = ready(buttons("playlist-row-").firstMatch)
        XCTAssertEqual(buttons("playlist-row-").count, 1)
        XCTAssertEqual(row.label, playlistName)
        XCTAssertEqual(row.value as? String, titles.count == 1 ? "1 track" : "\(titles.count) tracks")
        row.tap()
        XCTAssertEqual(present(app.staticTexts["playlist-title"].firstMatch).label, playlistName)
        let tracks = buttons("playlist-track-")
        ready(tracks.firstMatch)
        XCTAssertEqual(tracks.allElementsBoundByIndex.map(\.label), titles.map { "Play \($0)" })
    }

    func player(_ label: String, state: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value == %@", label, state)).firstMatch
    }

    func verifyHarbor(seconds: Int) throws {
        // The spoken source and title alone cannot distinguish these files.
        // Require the expected duration AND progress on that recording.
        let clock = app.descendants(matching: .any).matching(NSPredicate(
            format: "label == 'Playback Position' AND value ENDSWITH %@", " of \(seconds) seconds"
        ))
        let start = try XCTUnwrap(present(clock.firstMatch).value as? String)
        present(clock.matching(NSPredicate(format: "value != %@", start)).firstMatch)
        present(player("Harbor, From \(device)", state: "Playing"))
    }

    func buttons(_ prefix: String) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
    }

    func text(_ fragment: String) {
        present(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch)
    }

    @discardableResult func present(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(element.waitForExistence(timeout: 15), file: file, line: line)
        return element
    }

    @discardableResult func ready(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        present(element, file: file, line: line)
        XCTAssertTrue(element.wait(for: \.isEnabled, toEqual: true, timeout: 5), file: file, line: line)
        XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 5), file: file, line: line)
        return element
    }

    func tap(_ key: String) { ready(app.buttons[key].firstMatch).tap() }

    func capture(_ state: String) {
        guard app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_ROOT"] == root.uuidString,
              app.state == .runningForeground, !app.alerts.firstMatch.exists else {
            return XCTFail("Expected a foreground sample without an alert")
        }
        let attachment = XCTAttachment(data: app.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        attachment.name = "WharfExample-Playlist-\(state)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
