#if DEBUG && targetEnvironment(simulator)
import UIKit
import XCTest

/// Shared by the Files and Copy trails. Only reuse a UUID for a cold launch
/// inside one test. In particular, never fall through to the normal app root.
@MainActor enum FileSample {
    static let flac = "Paper Lanterns - A Long Walk Across the Harbour at Midnight.flac"
    static let wave = "Harbor.wav"
    static let notes = "Notes.txt"

    static func launch(_ app: XCUIApplication, root: UUID = UUID(), mode: String = "files",
                       size: UIContentSizeCategory = .large, appearance: String = "dark") throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        let sample = try XCTUnwrap(["files", "music", "paused", "playing", "cached"].first { $0 == mode })
        XCUIDevice.shared.orientation = .portrait
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_ROOT"] = root.uuidString
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST"] = sample
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-appearance", appearance,
                               "-lyrics.onlineConsent.v1", "disabled", "-UIPreferredContentSizeCategoryName", size.rawValue,
                               // Start in List even if a previous test picked Grid in View Options.
                               "-folderView.choice.local|", "list"]
        app.launch()
    }

    static func row(_ name: String, in app: XCUIApplication) -> XCUIElement {
        // Look only at buttons; a navigation title or back link to the same
        // location is not a row in the picker.
        app.buttons.matching(NSPredicate(
            format: "label == %@ AND identifier != 'BackButton' AND identifier != 'on-my-device'", name
        )).firstMatch
    }
}

final class CopyDestinationScreens: XCTestCase {
    @MainActor private lazy var app = XCUIApplication()
    private let root = UUID()
    private let device = "On My iPhone"
    private let playlist = "Playlist"
    private let addSong = "Add to Local Playlist"

    override func setUp() { continueAfterFailure = false }

    @MainActor func testCopy100() throws {
        try FileSample.launch(app, root: root)
        defer { app.terminate() }
        capturePlaylist(.empty)
        tap(element("copy-here"))
        backInFiles(FileSample.flac)

        // Wait on the real engine, then open the directory from Files. A
        // matching source row, or a disappearing sheet, isn't proof of a copy.
        tap(button("Transfers"))
        text("Completed")
        text("To: \(device), \(playlist), \(FileSample.flac)")
        tap(button("Done"))
        visible(button(FileSample.flac))
        tap(button(playlist))
        XCTAssertTrue(button(FileSample.notes).waitForNonExistence(timeout: 8))
        visible(button(FileSample.flac))
        XCTAssertFalse(button("Open Now Playing").exists)
        capture(.copied)

        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        try FileSample.launch(app, root: root, mode: "music")
        tap(element("playlists"))
        text("No Playlists")
    }

    @MainActor func testCopy135() throws {
        try FileSample.launch(app, root: root, size: .extraExtraExtraLarge)
        defer { app.terminate() }
        capturePlaylist(.emptyLarge)
        tap(button("Cancel"))
        backInFiles(FileSample.flac)
        tap(button(playlist))
        text("This Folder Is Empty")
        checkNoTransfers()
    }

    @MainActor func testBrowse100() throws {
        try FileSample.launch(app, root: root)
        defer { app.terminate() }
        openCopy(FileSample.flac)
        enter(playlist)
        tap(element("copy-up"))
        checkDestination([], children: ["Archive", playlist, "Reference"])
        capture(.populated)

        enter(playlist)
        tap(element("copy-new-folder"))
        let alert = app.alerts["New Folder"].firstMatch
        let field = visible(alert.textFields.firstMatch)
        field.tap()
        field.typeText("Tides")
        tap(alert.buttons["Create"].firstMatch)
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        checkDestination([playlist, "Tides"])
        capture(.created)
        tap(element("copy-up"))
        checkDestination([playlist], children: ["Tides"])
        tap(element("copy-choose-location"))
        visible(button(device))
        XCTAssertFalse(element("copy-up").exists)
        XCTAssertEqual(element("copy-source").label, FileSample.flac)
        capture(.locations)
        tap(button("Cancel"))
        backInFiles(FileSample.flac)
        checkNoTransfers()
    }

    @MainActor func testConflict100() throws {
        try FileSample.launch(app, root: root)
        defer { app.terminate() }
        openCopy(FileSample.wave)
        enter("Archive") // Contains another recording with the very same name.
        tap(element("copy-here"))
        text("“\(FileSample.wave)” Already Exists")
        visible(button("Keep Both"))
        visible(button("Replace"))
        visible(button("Skip"))
        capture(.conflict)
        tap(button("Cancel Transfer"))
        backInFiles(FileSample.wave)

        // The same-parent case must not allow replacing the source itself.
        openCopy(FileSample.wave)
        tap(element("copy-here"))
        visible(button("Keep Both"))
        XCTAssertFalse(button("Replace").exists)
        tap(button("Cancel Transfer"))
        backInFiles(FileSample.wave)
        checkNoTransfers()
    }

    @MainActor func testReadOnly100() throws {
        try FileSample.launch(app, root: root)
        defer { app.terminate() }
        openCopy(FileSample.wave)
        enter("Reference", writable: false)
        capture(.readOnly)
        checkRefusalMessage(element("copy-here"))
        tap(element("copy-up"))
        checkDestination([], children: [playlist])
        tap(button("Cancel"))
        backInFiles(FileSample.wave)
        checkNoTransfers()
    }

    @MainActor func testDocument100() throws {
        try FileSample.launch(app, root: root, appearance: "light")
        defer { app.terminate() }
        openCopy(FileSample.notes)
        enter(playlist)
        checkSource(FileSample.notes)
        capture(.document)
        tap(button("Cancel"))
        backInFiles(FileSample.notes)
        checkNoTransfers()
    }
}

@MainActor private extension CopyDestinationScreens {
    func button(_ name: String) -> XCUIElement { FileSample.row(name, in: app) }
    func element(_ key: String) -> XCUIElement { app.descendants(matching: .any)[key].firstMatch }

    // Save the main comparison as soon as the real folder is loaded, even if
    // later assertions about the summary, breadcrumbs or actions fail.
    func capturePlaylist(_ frame: Frame) {
        openChooser(FileSample.flac)
        tap(button(device))
        tap(button(playlist))
        XCTAssertTrue(element("copy-empty").waitForExistence(timeout: 8))
        capture(frame)
        checkDestination([playlist])
        checkSource(FileSample.flac)
    }

    func openCopy(_ source: String) {
        openChooser(source)
        checkSource(source)
        tap(button(device))
        checkDestination([], children: [playlist])
    }

    func openChooser(_ source: String) {
        // Verify the ordinary Files listing, including the non-song. The
        // launcher sets the local root preference to List, not Automatic.
        visible(button(FileSample.notes))
        XCTAssertEqual(button("View Options").value as? String, "List")
        visible(button(source)).press(forDuration: 1.2)
        let menu = app.descendants(matching: .any).matching(
            NSPredicate(format: "label IN %@", ["Copy To…", "Copy To...", "Copy To"])
        ).firstMatch
        if source == FileSample.notes {
            visible(menu)
            XCTAssertFalse(playlistCommand.exists)
        }
        tap(menu)
        visible(button(device))
    }

    var playlistCommand: XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR identifier == 'copy-playlist-add'", addSong)
        ).firstMatch
    }

    func checkSource(_ source: String) {
        XCTAssertEqual(element("copy-source").label, source)
        if source == FileSample.notes {
            XCTAssertFalse(playlistCommand.exists)
        } else {
            XCTAssertEqual(visible(element("copy-playlist-add")).label, addSong)
        }
    }

    func enter(_ name: String, writable: Bool = true) {
        tap(button(name))
        checkDestination([name], writable: writable)
    }

    func checkDestination(_ path: [String], children: [String] = [], writable: Bool = true) {
        let names = [device] + path
        let heading = element("copy-destination")
        XCTAssertTrue(heading.waitForExistence(timeout: 8))
        XCTAssertTrue(heading.wait(for: \.label, toEqual: "Destination folder, \(path.last ?? device)", timeout: 5))
        if writable && children.isEmpty {
            let empty = element("copy-empty")
            XCTAssertTrue(empty.waitForExistence(timeout: 8))
            XCTAssertEqual(empty.label, "No subfolders here.")
        } else {
            for child in children { visible(button(child)) }
            XCTAssertFalse(element("copy-empty").exists)
        }
        let primary = element("copy-here")
        XCTAssertTrue(primary.waitForExistence(timeout: 5))
        XCTAssertTrue(primary.wait(for: \.isEnabled, toEqual: writable, timeout: 5))
        XCTAssertEqual(primary.label, "Copy Here")
        XCTAssertEqual(primary.value as? String, names.joined(separator: ", "))
        XCTAssertEqual(visible(element("copy-choose-location")).label, "Locations")
        if let parent = names.dropLast().last {
            XCTAssertEqual(visible(element("copy-up")).label, "Back to \(parent)")
        }
        if writable {
            visible(primary)
            XCTAssertEqual(visible(element("copy-new-folder")).label, "New Folder")
        } else {
            // Wait for an actionable parent link: a disabled primary during
            // loading or a listing failure is not evidence of a refusal.
            XCTAssertTrue(element("copy-up").wait(for: \.isEnabled, toEqual: true, timeout: 5))
            XCTAssertFalse(primary.isEnabled)
            XCTAssertFalse(element("copy-new-folder").exists || element("copy-empty").exists)
            XCTAssertFalse(button("Reload Folder").exists || element("Loading Files…").exists)
        }
    }

    func checkRefusalMessage(_ primary: XCUIElement) {
        let reason = "You can't add files to this folder."
        if element(reason).exists { return }
        // The visual explanation may be hidden from AX to avoid speaking
        // twice. Some XCTest versions don't expose hints in the snapshot;
        // those still have the disabled/no-create checks and the PNG.
        let attributes = try? primary.snapshot().dictionaryRepresentation
        let hint = attributes?.first { String(describing: $0.key).lowercased().contains("hint") }?.value as? String
        if let hint = hint ?? primary.accessibilityHint {
            XCTAssertTrue(hint.contains(reason))
        }
    }

    func backInFiles(_ source: String) {
        XCTAssertTrue(element("copy-source").waitForNonExistence(timeout: 10))
        visible(button(source))
        visible(button(playlist))
    }

    func checkNoTransfers() {
        tap(button("Transfers"))
        text("No Transfers")
    }

    func text(_ fragment: String, file: StaticString = #filePath, line: UInt = #line) {
        let node = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
        XCTAssertTrue(node.waitForExistence(timeout: 12), file: file, line: line)
    }

    @discardableResult func visible(_ control: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        if control.exists && control.isHittable { return control }
        XCTAssertTrue(control.waitForExistence(timeout: 10), file: file, line: line)
        XCTAssertTrue(control.wait(for: \.isHittable, toEqual: true, timeout: 5), file: file, line: line)
        return control
    }

    func tap(_ control: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        visible(control, file: file, line: line)
        XCTAssertTrue(control.wait(for: \.isEnabled, toEqual: true, timeout: 5), file: file, line: line)
        control.tap()
    }

    enum Frame: String {
        case empty = "100-01-empty", emptyLarge = "135-01-empty", copied = "100-02-copied"
        case populated = "100-03-populated", created = "100-04-created", locations = "100-05-locations"
        case conflict = "100-06-conflict", readOnly = "100-07-read-only", document = "100-08-document"
    }

    func capture(_ frame: Frame) {
        guard app.launchEnvironment["WHARF_SAMPLE_PLAYLIST"] == "files",
              app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_ROOT"] == root.uuidString,
              app.state == .runningForeground, app.frame.height > app.frame.width,
              !app.alerts.firstMatch.exists, !app.keyboards.firstMatch.exists,
              !app.descendants(matching: .activityIndicator).firstMatch.exists,
              !app.descendants(matching: .progressIndicator).firstMatch.exists,
              !element("Loading Files…").exists else { return XCTFail("Expected an unobscured, loaded sample") }
        let attachment = XCTAttachment(data: app.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        attachment.name = "WharfExample-Copy-\(frame.rawValue)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
