import XCTest

/// Ato 5506: on "Couldn't Load Files" Try Again and Edit Connection are two
/// controls. Tapping Try Again must not also open Edit Connection. Uses the
/// DEBUG sample places (WHARF_SAMPLE_HOME), where Home NAS can't connect.
final class FolderErrorActionsTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testTryAgainDoesNotOpenEditConnection() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["WHARF_SAMPLE_HOME"] = "1"
        app.launch()

        let nas = app.descendants(matching: .any)["connection-Home NAS"].firstMatch
        XCTAssertTrue(nas.waitForExistence(timeout: 15), "Home NAS sample place")
        nas.tap()

        // The listing fails (nas.local can't be reached); the title depends on how
        // it fails, so wait for the two actions rather than the title.
        let tryAgain = app.buttons["Try Again"].firstMatch
        let edit = app.buttons["Edit Connection"].firstMatch
        XCTAssertTrue(tryAgain.waitForExistence(timeout: 60), "Try Again")
        XCTAssertTrue(edit.exists, "Edit Connection")

        // The Edit Connection sheet has the title Edit Connection and Save (save-connection).
        let sheetTitle = app.navigationBars["Edit Connection"].firstMatch
        let save = app.buttons["save-connection"].firstMatch
        tryAgain.tap()
        XCTAssertFalse(save.waitForExistence(timeout: 2), "Try Again opened Edit Connection")
        XCTAssertFalse(sheetTitle.exists, "Try Again opened Edit Connection")
        XCTAssertTrue(edit.waitForExistence(timeout: 60), "error after Try Again")

        edit.tap()
        XCTAssertTrue(save.waitForExistence(timeout: 5), "Edit Connection sheet")
        XCTAssertTrue(sheetTitle.exists)
    }
}
