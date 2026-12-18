import CryptoKit
import Foundation
import XCTest

final class StoreUpgradeTests: XCTestCase {
    @MainActor
    func testOpenRetainedDocument() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        defer { app.terminate() }
        let elements = app.descendants(matching: .any)

        func visible(_ matches: XCUIElementQuery, _ name: String) throws -> XCUIElement {
            XCTAssertTrue(matches.firstMatch.waitForExistence(timeout: 15), "Missing \(name)")
            // A grid can expose more than one match. Only use a visible hit target.
            let bounds = app.frame
            return try XCTUnwrap(matches.allElementsBoundByIndex.first {
                $0.exists && $0.frame.intersects(bounds) && $0.isHittable
            }, "Expected visible \(name)")
        }

        let guests = elements.matching(identifier: "connection-Harbour Guest")
        XCTAssertTrue(guests.firstMatch.waitForExistence(timeout: 15))
        if !guests.firstMatch.isHittable {
            // Home has three Grid sections. The last one can extend below Search.
            app.swipeUp()
        }
        let guest = try visible(guests, "saved connection")
        XCTAssertEqual(guest.label, "Harbour Guest")
        let locals = elements.matching(identifier: "on-my-device")
        if !locals.firstMatch.isHittable { app.swipeDown() }
        let local = try visible(locals, "local storage")
        XCTAssertEqual(local.label, "On My iPhone")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        local.tap()

        let file = "Carryover.txt"
        for (folder, child) in [("On My iPhone", "Archive"), ("Archive", file)] {
            XCTAssertTrue(app.navigationBars[folder].firstMatch.waitForExistence(timeout: 10), "Open \(folder)")
            let rows = elements.matching(NSPredicate(format: "label == %@", child))
            try visible(rows, child).tap()
        }

        // Runestone names the inner text input after the file and installs its value asynchronously.
        let done = app.navigationBars.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10) && done.isHittable)
        let input = elements.matching(NSPredicate(
            format: "(identifier == 'editor-text' OR label == %@) AND value BEGINSWITH 'Wharf-'", file
        ))
        let editor = try visible(input, "loaded editor text")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        guard let text = editor.value as? String, text.wholeMatch(of: /Wharf-[0-9a-f]{32}/) != nil else {
            return XCTFail("Unexpected retained document content")
        }
        let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        print("WHARF_STORE_OPEN \(digest)")
    }
}
