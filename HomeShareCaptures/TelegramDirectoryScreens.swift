#if DEBUG && targetEnvironment(simulator)
import UIKit
import XCTest

/// Run on a fresh iPhone simulator with the in-memory Telegram samples.
final class TelegramDirectoryScreens: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testWaitAndLoadMore() throws {
        let app = try openDirectory("wait")
        let message = "Telegram is limiting requests."
        let notices = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", message))
        let retries = app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'Try Again'"))
        let retry = retries.firstMatch
        XCTAssertTrue(retry.waitForExistence(timeout: 8))
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices.firstMatch.label.hasSuffix(message))
        XCTAssertEqual(retries.count, 1)
        XCTAssertFalse(retry.isEnabled)
        let initial = retry.label
        XCTAssertTrue(initial.lowercased().hasPrefix("try again in "))
        capture("wait", in: app)

        // VoiceOver spells out the remaining time instead of reading the clock.
        let tick = app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'Try again in ' AND label != %@", initial))
        XCTAssertTrue(tick.firstMatch.waitForExistence(timeout: 4))
        XCTAssertFalse(retry.isEnabled)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertTrue(retry.wait(for: \.label, toEqual: "Try Again", timeout: 18))
        XCTAssertTrue(retry.isEnabled)
        XCTAssertEqual(retries.count, 1)
        XCTAssertTrue(notices.firstMatch.label.hasSuffix(message))
        capture("retry", in: app)

        retry.tap()
        let more = app.buttons["Load More"].firstMatch
        let first = app.descendants(matching: .any)["telegram-chat-Harbour Crew"].firstMatch
        let next = app.descendants(matching: .any)["telegram-chat-Studio Band"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        XCTAssertTrue(first.isHittable)
        XCTAssertFalse(next.exists)
        XCTAssertFalse(retry.exists)
        capture("partial", in: app)
        more.tap()
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        XCTAssertTrue(first.exists)
        XCTAssertFalse(more.exists)
    }

    @MainActor
    func testBrowseAndSearch() throws {
        let app = try openDirectory("folders")
        let elements = app.descendants(matching: .any)
        let port = elements["telegram-chat-Port News"].firstMatch
        let design = elements["telegram-chat-Design Review"].firstMatch
        XCTAssertTrue(port.waitForExistence(timeout: 8))
        XCTAssertTrue(elements["telegram-tab-all"].firstMatch.isSelected)
        XCTAssertTrue(design.isHittable)
        capture("directory", in: app)

        let work = elements["telegram-tab-2"].firstMatch
        work.tap()
        XCTAssertTrue(work.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertTrue(port.waitForNonExistence(timeout: 5))
        let atlas = elements["telegram-chat-Project Atlas"].firstMatch
        XCTAssertTrue(atlas.waitForExistence(timeout: 5))
        XCTAssertTrue(design.isHittable)
        capture("work", in: app)

        let search = app.textFields["Search Chats"].firstMatch
        search.tap()
        search.typeText("Design\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(atlas.waitForNonExistence(timeout: 5))
        XCTAssertTrue(design.isHittable)
        XCTAssertTrue(work.isSelected)
        capture("search", in: app)
        app.buttons["Clear Search"].firstMatch.tap()
        XCTAssertTrue(atlas.waitForExistence(timeout: 5))
        elements["telegram-tab-all"].firstMatch.tap()
        XCTAssertTrue(port.waitForExistence(timeout: 5))
    }

    @MainActor
    private func openDirectory(_ mode: String) throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment = ["WHARF_SAMPLE_HOME": "1", "WHARF_SAMPLE_TELEGRAM": mode]
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-appearance", "dark",
                               "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.large.rawValue]
        app.launch()
        let place = app.descendants(matching: .any)["connection-Telegram"].firstMatch
        XCTAssertTrue(place.waitForExistence(timeout: 15))
        place.tap()
        XCTAssertTrue(app.navigationBars["Telegram"].waitForExistence(timeout: 8))
        return app
    }

    @MainActor
    private func capture(_ scene: String, in app: XCUIApplication) {
        guard app.launchEnvironment["WHARF_SAMPLE_HOME"] == "1",
              app.launchEnvironment["WHARF_SAMPLE_TELEGRAM"] != nil,
              app.state == .runningForeground, app.navigationBars["Telegram"].exists,
              !app.alerts.firstMatch.exists, !app.sheets.firstMatch.exists,
              !app.keyboards.firstMatch.exists, !app.buttons["Open Now Playing"].exists
        else { return XCTFail("Expected the unobstructed sample directory") }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "WharfExample-telegram-\(scene)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
