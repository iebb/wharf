import XCTest

/// In a folder's Grid each line of tiles is one List row. Tapping one folder
/// tile must open only that folder: with NavigationLink tiles the row opened
/// every folder in the line, so Back landed in another folder instead of the
/// grid. Uses the DEBUG sample places (WHARF_SAMPLE_HOME) and the On My
/// iPhone fixtures (WHARF_UI_FIXTURES). "Editor samples" and "Verification
/// files" are written at launch, before the slower media folders, so the
/// tapped tile always shares its line with at least one other folder.
final class FolderGridNavigationTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testGridFolderTapOpensOnlyThatFolder() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["WHARF_SAMPLE_HOME"] = "1"
        app.launchEnvironment["WHARF_UI_FIXTURES"] = "1"
        app.launchArguments = ["-appearance", "light"]
        app.launch()

        let device = app.descendants(matching: .any)["on-my-device"].firstMatch
        XCTAssertTrue(device.waitForExistence(timeout: 15), "On My iPhone place")
        let rootTitle = device.label.isEmpty ? "On My iPhone" : device.label
        device.tap()
        let root = app.navigationBars[rootTitle]
        XCTAssertTrue(root.waitForExistence(timeout: 10), "On My iPhone opened")

        func tile(_ name: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", name)).firstMatch
        }
        let editor = tile("Editor samples")
        XCTAssertTrue(editor.waitForExistence(timeout: 20), "Editor samples fixture")
        XCTAssertTrue(tile("Verification files").waitForExistence(timeout: 5), "Verification files fixture")

        let options = app.buttons["View Options"].firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 5), "View Options")
        options.tap()
        let grid = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Grid")).firstMatch
        XCTAssertTrue(grid.waitForExistence(timeout: 5), "Grid choice")
        grid.tap()
        let editorTile = app.buttons.matching(NSPredicate(format: "label == %@", "Editor samples")).firstMatch
        XCTAssertTrue(editorTile.waitForExistence(timeout: 5), "Editor samples tile in Grid")

        editorTile.tap()
        let opened = app.navigationBars["Editor samples"]
        XCTAssertTrue(opened.waitForExistence(timeout: 10), "Editor samples is the screen on top")

        // One Back returns to the grid: nothing else was pushed under it.
        opened.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(root.waitForExistence(timeout: 5), "one Back returns to On My iPhone")
        XCTAssertTrue(editorTile.waitForExistence(timeout: 5), "Editor samples tile after Back")
        XCTAssertFalse(app.navigationBars["Editor samples"].exists)
    }
}
