#if DEBUG && targetEnvironment(simulator)
import UIKit
import XCTest

/// The existing sample uses a temporary library, generated tones and a fake provider.
final class PlaylistChooserReturnTests: XCTestCase {
    @MainActor func testCancelReturnsToTheChooserOnlyWhenItWasTheStartingPoint() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone fixture")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_ROOT"] = UUID().uuidString
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST"] = "paused"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-lyrics.onlineConsent.v1", "disabled"]
        app.launch()
        defer { app.terminate() }

        @MainActor func tap(_ control: XCUIElement) {
            XCTAssertTrue(control.waitForExistence(timeout: 10))
            XCTAssertTrue(control.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertTrue(control.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            control.tap()
        }
        @MainActor func addTrack() {
            tap(app.buttons["player-options"].firstMatch)
            let command = NSPredicate(format: "identifier == 'playlist-add' OR label == 'Add to Local Playlist'")
            tap(app.descendants(matching: .any).matching(command).firstMatch)
        }
        @MainActor func paused(_ label: String) -> Bool {
            let song = NSPredicate(format: "label == %@ AND value == 'Paused'", label)
            return app.descendants(matching: .any).matching(song).firstMatch.waitForExistence(timeout: 75)
        }
        let name = app.textFields["playlist-name"].firstMatch
        let cancel = app.buttons["playlist-cancel"].firstMatch
        XCTAssertTrue(paused("Lantern Row, Quay Lines"))
        addTrack()
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        tap(cancel)
        // No list yet: Cancel should have dismissed the entire request.
        addTrack()
        tap(name)
        name.typeText("Pier")
        tap(app.buttons["playlist-save"].firstMatch)

        tap(app.buttons["Next"].firstMatch)
        XCTAssertTrue(paused("Crosswind, Quay Lines"))
        tap(app.buttons["Next"].firstMatch)
        XCTAssertTrue(paused("Lantern Row, Quay Lines, From On My iPhone"))
        addTrack()
        tap(app.buttons["playlist-create"].firstMatch)
        tap(name)
        name.typeText("Discard this draft")
        tap(cancel)
        let destinations = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'playlist-add-destination-'"))
        XCTAssertTrue(destinations.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(destinations.count, 1)
        XCTAssertEqual(destinations.firstMatch.label, "Pier")
        XCTAssertEqual(destinations.firstMatch.value as? String, "1 track")
        tap(destinations.firstMatch)

        addTrack()
        let added = NSPredicate(format: "identifier BEGINSWITH 'playlist-already-added-'")
        let row = app.descendants(matching: .any).matching(added).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertEqual(row.label, "Pier")
        XCTAssertEqual(row.value as? String, "2 tracks, Already Added")
        XCTAssertFalse(destinations.firstMatch.exists)
        tap(cancel)
    }
}
#endif
