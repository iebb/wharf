import XCTest

/// Only the DEBUG on-device fixtures and Telegram's in-memory media sample.
final class SelectionSafetyTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testUnavailableBatchMoveRequiresExplicitCopyAndUncertainRemovalNeverClaimsSuccess() {
        app = XCUIApplication()
        app.launchEnvironment["WHARF_MOVE_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(button("One.txt").waitForExistence(timeout: 10))
        tap(button("Folder Options"))
        tap(button("Select Files"))
        tap(button("Select All"))
        checkCount(2)
        tap(button("More"))
        tap(button("Move To…"))
        tap(button("Offline Files"))
        let notice = app.descendants(matching: .any)["move-unavailable"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertEqual(notice.label, "Move Unavailable")
        XCTAssertEqual(notice.value as? String, "Wharf can’t verify the copy here. Nothing was moved or copied. Use Copy To… to keep the original in place.")
        let move = button("Move Here")
        XCTAssertTrue(move.exists)
        XCTAssertFalse(move.isEnabled)
        XCTAssertFalse(button("New Folder").exists)
        XCTAssertFalse(button("Copy Here").exists)
        let copy = app.buttons["move-choose-copy"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertEqual(copy.label, "Copy To…")
        tap(copy)
        XCTAssertTrue(app.navigationBars["Copy To"].waitForExistence(timeout: 5))
        let summary = app.descendants(matching: .any)["copy-source"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertEqual(summary.label, "2 files")
        XCTAssertFalse(button("Copy Here").exists, "A fresh destination is required")
        tap(button("Cancel"))
        checkCount(2)
        XCTAssertEqual(button("Transfers").value as? String, "0 active")
        tap(button("Transfers"))
        let status = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Move Not Confirmed'")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertEqual(status.value as? String, "Check both folders to see whether the original was removed.")
        XCTAssertFalse(app.staticTexts["Copied, Not Moved"].exists)
        XCTAssertFalse(app.staticTexts["Completed"].exists)
        XCTAssertFalse(button("Retry One.txt").exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Retry starts the transfer over.")).firstMatch.exists)
        let show = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Show")).firstMatch
        XCTAssertTrue(show.exists)
        XCTAssertGreaterThan(show.frame.minY, status.frame.maxY)
        // The medium sheet leaves both source rows in the window. Only
        // transfer titles belong to history. No second job was created.
        let titles = app.staticTexts.matching(identifier: "transfer-job-name")
        XCTAssertEqual(titles.allElementsBoundByIndex.map(\.label), ["One.txt"])
    }

    @MainActor
    func testMovedFileDoesNotSelectReplacementFolder() {
        launch("WHARF_UI_FIXTURES", value: "1")
        tap(app.descendants(matching: .any)["on-my-device"].firstMatch)
        tap(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Verification files'")).firstMatch)
        let folder = app.navigationBars["Verification files"]
        XCTAssertTrue(folder.waitForExistence(timeout: 10))
        choose("List")
        tap(button("Folder Options"))
        tap(button("Select Files"))
        checkCount(0)
        let copy = button("Copy To…")
        let more = button("More")
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertFalse(copy.isEnabled)
        XCTAssertTrue(more.wait(for: \.isHittable, toEqual: true, timeout: 5))

        // The media fixtures put Sample.txt near the end of the List. A partly
        // exposed row can be hittable while its tap point is under the dock.
        let file = app.buttons.matching(NSPredicate(format: "label == 'Sample.txt'")).element
        let other = button("Other.txt")
        let scrolled = !file.exists || !file.isHittable || file.frame.maxY >= copy.frame.minY - 4
        if scrolled { app.swipeUp() }
        XCTAssertTrue(file.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertLessThan(file.frame.maxY, copy.frame.minY, "Sample.txt must clear the selection dock")
        XCTAssertTrue(file.isEnabled)
        XCTAssertFalse(file.isSelected)
        XCTAssertTrue(other.waitForExistence(timeout: 5))
        XCTAssertLessThan(other.frame.midY, file.frame.midY)
        captureLocal("ready")
        file.tap()
        let selected = file.wait(for: \.isSelected, toEqual: true, timeout: 5)
        captureLocal("picked")
        XCTAssertTrue(copy.wait(for: \.isEnabled, toEqual: true, timeout: 5), "One tap enables file actions")
        XCTAssertTrue(selected, "The tapped file button must expose the selected trait")
        if scrolled { app.swipeDown(velocity: .slow) } // Reveal the count again.
        checkCount(1)

        search("Other")
        XCTAssertTrue(file.waitForNonExistence(timeout: 5))
        XCTAssertTrue(other.waitForExistence(timeout: 5))
        XCTAssertFalse(other.isSelected)
        checkCount(1) // Local search is only a filter on the same listing.
        tap(button("Clear Search"))
        tap(button("View Options"))
        tap(button("Sort By"))
        tap(button("Descending"))
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        XCTAssertLessThan(file.frame.midY, other.frame.midY, "Descending reverses the two file rows")
        XCTAssertTrue(file.isSelected)
        checkCount(1)
        tap(more)
        tap(button("Move To…"))
        XCTAssertTrue(app.navigationBars["Move “Sample.txt” To"].waitForExistence(timeout: 5))
        // Neither Home's place nor the presenting folder's Back button is a destination.
        let local = app.buttons.matching(NSPredicate(
            format: "label == 'On My iPhone' AND identifier != 'BackButton' AND identifier != 'on-my-device'"
        )).firstMatch
        XCTAssertTrue(local.wait(for: \.isHittable, toEqual: true, timeout: 5))
        local.tap()
        let moveHere = button("Move Here")
        XCTAssertTrue(moveHere.wait(for: \.isEnabled, toEqual: true, timeout: 10), "Local destination loaded")
        tap(moveHere)
        XCTAssertTrue(moveHere.waitForNonExistence(timeout: 10))
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        XCTAssertTrue(file.waitForNonExistence(timeout: 15))
        XCTAssertTrue(other.waitForExistence(timeout: 5))
        checkCount(0)
        XCTAssertFalse(copy.isEnabled)

        tap(button("Folder Options"))
        tap(button("New Folder"))
        let alert = app.alerts["New Folder"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.textFields.firstMatch.typeText("Sample.txt")
        tap(alert.buttons["Create"])
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        captureLocal("replacement")
        XCTAssertTrue((file.value as? String)?.hasPrefix("Folder") == true, "Sample.txt is now a folder")
        XCTAssertFalse(file.isSelected, "The replacement directory is a different item")
        checkCount(0)
        XCTAssertFalse(copy.isEnabled)
        XCTAssertTrue(more.exists)
        XCTAssertFalse(more.isEnabled, "No actions may target a namesake without a fresh selection")
        XCTAssertFalse(button("Delete").exists)
    }

    @MainActor
    private func captureLocal(_ state: String) {
        #if DEBUG && targetEnvironment(simulator)
        // Only the synthetic local listing. Never capture Home, the picker,
        // an alert, an editor, or a folder containing unfamiliar rows.
        guard app.launchEnvironment["WHARF_SAMPLE_HOME"] == "1",
              app.launchEnvironment["WHARF_UI_FIXTURES"] == "1",
              app.state == .runningForeground, app.navigationBars["Verification files"].exists,
              button("Sample.txt").isHittable, button("Other.txt").exists, button("More").isHittable,
              !button("Open Now Playing").exists, !app.alerts.firstMatch.exists,
              !app.sheets.firstMatch.exists, !app.keyboards.firstMatch.exists else { return }
        let allowed = ["Select All", "Deselect All", "Sample.txt", "Other.txt", "Evening Tide.m4a",
                       "Harbour Walk.mp4", "Morning Tide.m4a", "Night Swim.mkv", "Pier.png", "Slow Tide.m4a"]
        let unexpected = app.cells.buttons.matching(NSPredicate(format: "NOT (label IN %@)", allowed))
        guard !unexpected.allElementsBoundByIndex.contains(where: \.isHittable) else { return }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "WharfLocal-\(state)"
        attachment.lifetime = .keepAlways
        add(attachment)
        #endif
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
        XCTAssertTrue(app.navigationBars["Copy To"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any)["copy-source"].firstMatch.label, "Blue Dinghy.jpg")
        XCTAssertFalse(app.buttons["copy-playlist-add"].firstMatch.exists)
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
