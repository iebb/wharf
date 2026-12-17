import XCTest

/// Only the DEBUG on-device fixtures and Telegram's in-memory media sample.
final class SelectionSafetyTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testMovedFileDoesNotSelectReplacementFolder() {
        launch("WHARF_UI_FIXTURES", value: "1")
        tap(app.descendants(matching: .any)["on-my-device"].firstMatch)
        tap(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Verification files'")).firstMatch)
        choose("List")
        tap(button("Folder Options"))
        tap(button("Select Files"))
        let file = button("Sample.txt")
        tap(file)
        XCTAssertTrue(file.isSelected)
        search("Other")
        XCTAssertTrue(button("Other.txt").waitForExistence(timeout: 5))
        XCTAssertFalse(button("Other.txt").isSelected)
        checkCount(1) // Local search is only a filter on the same listing.
        tap(button("Clear Search"))
        tap(button("View Options"))
        tap(button("Sort By"))
        tap(button("Descending"))
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        XCTAssertTrue(file.isSelected)
        tap(button("More"))
        tap(button("Move To…"))
        XCTAssertTrue(app.navigationBars["Move “Sample.txt” To"].waitForExistence(timeout: 5))
        // The presenting screen also has an offscreen back button with this title.
        tap(app.buttons.matching(NSPredicate(format: "label == 'On My iPhone' AND identifier != 'BackButton'")).firstMatch)
        tap(button("Move Here"))
        XCTAssertTrue(button("Move Here").waitForNonExistence(timeout: 10))
        XCTAssertTrue(file.waitForNonExistence(timeout: 15))
        XCTAssertTrue(button("Other.txt").waitForExistence(timeout: 5))
        checkCount(0)

        tap(button("Folder Options"))
        tap(button("New Folder"))
        let alert = app.alerts["New Folder"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.textFields.firstMatch.typeText("Sample.txt")
        tap(alert.buttons["Create"])
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        XCTAssertFalse(file.isSelected, "The replacement directory is a different item")
        checkCount(0)
        tap(button("More"))
        XCTAssertTrue(button("Delete").waitForExistence(timeout: 5))
        XCTAssertFalse(button("Delete").isEnabled)
    }

    @MainActor
    func testTelegramSearchReplacesSelectionByMessageID() {
        launch("WHARF_SAMPLE_TELEGRAM", value: "media")
        tap(app.descendants(matching: .any)["connection-Telegram"].firstMatch)
        tap(app.descendants(matching: .any)["telegram-chat-Regatta Photos"].firstMatch)
        choose("Grid")
        tap(button("Select"))
        let first = button("Harbour Lights.jpg")
        let second = button("Blue Dinghy.jpg")
        tap(first)
        checkCount(1)
        search("Dinghy")
        XCTAssertTrue(first.waitForNonExistence(timeout: 10))
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        XCTAssertFalse(second.isSelected)
        checkCount(0)
        XCTAssertFalse(button("Copy To…").isEnabled)
        XCTAssertFalse(button("Download…").isEnabled)
        tap(button("Select All"))
        XCTAssertTrue(second.isSelected)
        checkCount(1)
        XCTAssertTrue(button("Deselect All").exists)
        tap(button("Clear Search"))
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertFalse(first.isSelected)
        XCTAssertTrue(second.isSelected, "The same, now non-first attachment stays selected")
        checkCount(1)
        XCTAssertTrue(button("Select All").exists)
        tap(button("Copy To…"))
        XCTAssertTrue(app.navigationBars["Copy “Blue Dinghy.jpg” To"].waitForExistence(timeout: 5))
        tap(button("Cancel"))
    }

    @MainActor
    private func launch(_ fixture: String, value: String) {
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchEnvironment["WHARF_SAMPLE_HOME"] = "1"
        app.launchEnvironment[fixture] = value
        app.launch()
    }

    @MainActor
    private func button(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    @MainActor
    private func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 15), file: file, line: line)
        element.tap()
    }

    @MainActor
    private func choose(_ layout: String) {
        tap(button("View Options"))
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", layout)).firstMatch)
    }

    @MainActor
    private func search(_ query: String) {
        let field = app.textFields.firstMatch
        tap(field)
        field.typeText(query + "\n")
    }

    @MainActor
    private func checkCount(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.staticTexts["\(count) Selected"].firstMatch.waitForExistence(timeout: 5),
                      "Expected \(count) Selected", file: file, line: line)
    }
}
