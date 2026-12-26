#if DEBUG && targetEnvironment(simulator)
import UIKit
import XCTest

final class TelegramSongMenuScreens: XCTestCase {
    @MainActor func testUnplayedTelegramSongMenu() throws {
        continueAfterFailure = false
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        let root = UUID().uuidString
        // The isolated playlist root wins at launch. Home enables the sample
        // Telegram page provider, not the normal app's Home screen.
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_ROOT"] = root
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST"] = "chat"
        app.launchEnvironment["WHARF_SAMPLE_HOME"] = "1"
        app.launchEnvironment["WHARF_SAMPLE_TELEGRAM"] = "songs"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-appearance", "dark",
                               "-lyrics.onlineConsent.v1", "disabled", "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.large.rawValue]
        app.launch()
        defer { app.terminate() }

        let elements = app.descendants(matching: .any)
        let eligible = app.buttons["Lantern Row.m4a"].firstMatch
        let protected = app.buttons["Crosswind.m4a"].firstMatch
        let transfers = app.buttons["Transfers"].firstMatch
        let addTitle = "Add to Local Playlist"
        let addActions = elements.matching(NSPredicate(
            format: "(elementType == %d OR elementType == %d) AND (identifier == 'playlist-add' OR label == %@)",
            XCUIElement.ElementType.button.rawValue, XCUIElement.ElementType.menuItem.rawValue, addTitle
        ))
        let download = elements.matching(NSPredicate(format: "identifier == 'telegram-music-download' OR label BEGINSWITH 'Download'")).firstMatch

        @MainActor @discardableResult func ready(_ element: XCUIElement, line: UInt = #line) -> XCUIElement {
            XCTAssertTrue(element.waitForExistence(timeout: 12), line: line)
            XCTAssertTrue(element.wait(for: \.isEnabled, toEqual: true, timeout: 5), line: line)
            XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 5), line: line)
            return element
        }

        @MainActor func checkChat() {
            XCTAssertTrue(app.navigationBars["Harbour Songs"].firstMatch.waitForExistence(timeout: 12))
            ready(eligible)
            ready(protected)
            ready(transfers)
            XCTAssertFalse(elements.matching(NSPredicate(
                format: "identifier IN %@ OR label IN %@", ["player-options", "copy-destination", "playlist-cancel"],
                ["Open Now Playing", "Playback Position", "Checking Download…"]
            )).firstMatch.exists)
        }

        @MainActor func capture(_ state: String) {
            guard app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_ROOT"] == root,
                  app.launchEnvironment["WHARF_SAMPLE_PLAYLIST"] == "chat",
                  app.launchEnvironment["WHARF_SAMPLE_HOME"] == "1",
                  app.launchEnvironment["WHARF_SAMPLE_TELEGRAM"] == "songs",
                  app.state == .runningForeground, app.frame.height > app.frame.width, !app.alerts.firstMatch.exists else {
                return XCTFail("Expected the isolated chat without an alert")
            }
            let attachment = XCTAttachment(data: app.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
            attachment.name = "WharfExample-Playlist-TelegramChat\(state)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        // Wait for both generated recordings, not just the sample root.
        XCTAssertTrue(eligible.waitForExistence(timeout: 75))
        checkChat()
        eligible.press(forDuration: 1.2)
        let addTrack = ready(addActions.firstMatch)
        XCTAssertEqual(addActions.count, 1)
        XCTAssertEqual(addTrack.label, addTitle)
        XCTAssertTrue(download.exists)
        capture("Menu")
        addTrack.tap()
        ready(app.textFields["playlist-name"].firstMatch)
        let summary = elements["playlist-first-track"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertEqual(summary.label, "First Track, Lantern Row")
        XCTAssertEqual(summary.value as? String, "Quay Lines, From Telegram")
        capture("Draft")
        ready(app.buttons["playlist-cancel"].firstMatch).tap()
        XCTAssertTrue(summary.waitForNonExistence(timeout: 8))
        checkChat()

        // A missing menu isn't a pass. Get Info also verifies the native menu
        // acted on the protected tile rather than its eligible neighbour.
        protected.press(forDuration: 1.2)
        let info = ready(elements["Get Info"].firstMatch)
        XCTAssertFalse(addActions.firstMatch.exists)
        XCTAssertFalse(elements.matching(NSPredicate(
            format: "identifier BEGINSWITH 'playlist-' OR label IN %@", [addTitle, "Create a Local Playlist", "Add to Playlist"]
        )).firstMatch.exists)
        XCTAssertFalse(download.exists)
        capture("Protected")
        info.tap()
        XCTAssertTrue(app.navigationBars["Get Info"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(elements["Name, Crosswind.m4a"].firstMatch.waitForExistence(timeout: 5))
        let restriction = elements.matching(NSPredicate(format: "label CONTAINS 'allow this file to be copied from this chat'")).firstMatch
        XCTAssertTrue(restriction.waitForExistence(timeout: 5))
        ready(app.buttons["Done"].firstMatch).tap()
        checkChat()

        // Check live history before termination could hide a running job.
        transfers.tap()
        let empty = elements.matching(NSPredicate(format: "label CONTAINS 'No Transfers'")).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 10))
        let clear = app.buttons["Clear Finished"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        XCTAssertFalse(clear.isEnabled)
    }
}
#endif
