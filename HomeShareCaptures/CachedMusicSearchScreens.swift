#if DEBUG && targetEnvironment(simulator)
import UIKit
import XCTest

final class CachedMusicSearchScreens: XCTestCase {
    @MainActor func testSearch100() throws {
        let search = try CachedSearch(self, size: .large)
        defer { search.app.terminate() }
        search.matchArtistAndClearInline()
        search.matchTitleAndReset()
        search.removeOneAndPlayTheOther()
    }

    @MainActor func testSearch135() throws {
        let search = try CachedSearch(self, size: .extraExtraExtraLarge)
        defer { search.app.terminate() }
        search.matchArtistAndClearInline()
        search.matchTitleAndReset()
        search.removeOnlyMatchAndReopen()
    }
}

@MainActor private struct CachedSearch {
    let app = XCUIApplication()
    private let test: XCTestCase
    private let scale: String
    private var field: XCUIElement { app.textFields["cached-music-search"].firstMatch }
    private var keyboard: XCUIElement { app.keyboards.firstMatch }
    private var clear: XCUIElement { app.buttons["cached-music-search-clear"].firstMatch }
    private var footer: XCUIElement { app.buttons["clear-music-cache"].firstMatch }
    private var crosswind: XCUIElement { app.buttons["Play Crosswind"].firstMatch }
    private var quay: XCUIElement { copy(by: "Quay Lines") }
    private var saltmarsh: XCUIElement { copy(by: "Saltmarsh") }

    init(_ test: XCTestCase, size: UIContentSizeCategory) throws {
        self.test = test
        scale = size == .large ? "100" : "135"
        test.continueAfterFailure = false
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        XCUIDevice.shared.orientation = .portrait
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_ROOT"] = UUID().uuidString
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST"] = "cached"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-appearance", "light",
                               "-lyrics.onlineConsent.v1", "disabled", "-UIPreferredContentSizeCategoryName", size.rawValue]
        app.launch()

        // The Music shortcut counts only finished, authorized copies. Wait for
        // all three synthetic tones before opening the real Cached Music sheet.
        let ready = NSPredicate(format: "identifier == 'cached-music' AND value == '3 tracks'")
        let shortcut = app.buttons.matching(ready).firstMatch
        XCTAssertTrue(shortcut.waitForExistence(timeout: 15))
        shortcut.tap()
        XCTAssertEqual(visible(field).label, "Search by title or artist")
        fullList()
        capture("01-entry")
        field.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    }

    func matchArtistAndClearInline() {
        field.typeText("quay")
        XCTAssertTrue(saltmarsh.waitForNonExistence(timeout: 3))
        XCTAssertTrue(crosswind.waitForNonExistence(timeout: 3))
        XCTAssertTrue(footer.waitForNonExistence(timeout: 3))
        XCTAssertEqual(field.value as? String, "quay")
        visible(quay)
        if scale == "100" { capture("02-artist", aboveKeyboard: quay) }
        visible(clear).tap()
        visible(crosswind)
        XCTAssertFalse(clear.exists)
        XCTAssertTrue(keyboard.exists)
    }

    func matchTitleAndReset() {
        field.typeText("lantern")
        titleMatches()
        capture("03-title", aboveKeyboard: saltmarsh, quay)

        field.typeText("z")
        let title = app.descendants(matching: .any)["No Results"].firstMatch
        let reset = visible(app.buttons["cached-music-reset"].firstMatch)
        XCTAssertEqual(reset.label, "Clear Search")
        XCTAssertFalse(crosswind.exists || saltmarsh.exists || quay.exists)
        capture("04-empty", aboveKeyboard: title, reset)
        reset.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 3))
        fullList()
        XCTAssertFalse(title.exists)
    }

    func removeOnlyMatchAndReopen() {
        field.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 4))
        field.typeText("salt lan\n")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 3))
        visible(saltmarsh)
        XCTAssertFalse(quay.exists || crosswind.exists)
        requestRemoval()
        let confirm = app.buttons["Remove from Cache"].firstMatch
        if confirm.waitForExistence(timeout: 3) && !confirm.isHittable {
            app.swipeUp()
        }
        visible(confirm).tap()
        visible(app.buttons["cached-music-reset"].firstMatch)
        XCTAssertEqual(field.value as? String, "salt lan")
        XCTAssertFalse(footer.exists || keyboard.exists)
        visible(app.buttons["Done"].firstMatch).tap()
        visible(app.buttons["cached-music"].firstMatch).tap()
        visible(field)
        visible(crosswind)
        visible(quay)
        XCTAssertFalse(saltmarsh.exists || clear.exists || keyboard.exists)
    }

    func removeOneAndPlayTheOther() {
        capture("05-cleared")
        field.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 4))
        field.typeText("lantern\n")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 3))
        titleMatches()
        requestRemoval()
        visible(app.buttons["Cancel"].firstMatch).tap()
        titleMatches()
        requestRemoval()
        let remove = visible(app.buttons["Remove from Cache"].firstMatch)
        capture("06-confirm")
        remove.tap()
        visible(quay)
        XCTAssertTrue(saltmarsh.waitForNonExistence(timeout: 3))
        XCTAssertFalse(crosswind.exists)
        XCTAssertEqual(field.value as? String, "lantern")
        capture("07-removed")

        // Clearing a submitted query must not summon the keyboard. Crosswind
        // is still first overall, but not first for this artist + title query.
        visible(clear).tap()
        visible(crosswind)
        XCTAssertFalse(keyboard.exists || saltmarsh.exists)
        XCTAssertLessThan(crosswind.frame.minY, quay.frame.minY)
        field.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 4))
        field.typeText("quay lan")
        XCTAssertTrue(crosswind.waitForNonExistence(timeout: 3))
        XCTAssertEqual(field.value as? String, "quay lan")
        XCTAssertFalse(footer.exists)
        visible(quay).tap()
        let player = app.descendants(matching: .any)
        let selected = NSPredicate(format: "label == 'Lantern Row, Quay Lines, From Offline Playback' AND value == 'Playing'")
        XCTAssertTrue(player.matching(selected).firstMatch.waitForExistence(timeout: 8))
        // The actual local media clock must advance on the 42-second copy.
        let progress = NSPredicate(format: "label == 'Playback Position' AND value CONTAINS ' of 42' AND NOT (value BEGINSWITH '0')")
        XCTAssertTrue(player.matching(progress).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(keyboard.exists)
        capture("08-playing")
    }

    private func copy(by artist: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == 'Play Lantern Row' AND value BEGINSWITH %@", artist)).firstMatch
    }

    private func fullList() {
        visible(crosswind)
        visible(footer)
        XCTAssertTrue(saltmarsh.exists && quay.exists)
        XCTAssertFalse(keyboard.exists || clear.exists)
    }

    private func titleMatches() {
        visible(saltmarsh)
        visible(quay)
        XCTAssertTrue(crosswind.waitForNonExistence(timeout: 3))
        XCTAssertEqual(field.value as? String, "lantern")
        XCTAssertFalse(footer.exists)
    }

    private func requestRemoval() {
        let options = NSPredicate(format: "label == 'Music Options' AND value BEGINSWITH 'Lantern Row, Saltmarsh'")
        visible(app.buttons.matching(options).firstMatch).tap()
        let elements = app.descendants(matching: .any)
        visible(elements["Remove from Cache"].firstMatch).tap()
        let heading = elements["Remove “Lantern Row” from Cache?"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 4))
        XCTAssertTrue((heading.value as? String)?.hasPrefix("Saltmarsh") == true)
    }

    @discardableResult private func visible(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        if element.exists && element.isHittable { return element }
        XCTAssertTrue(element.waitForExistence(timeout: 4) && element.wait(for: \.isHittable, toEqual: true, timeout: 3),
                      file: file, line: line)
        return element
    }

    private func capture(_ name: String, aboveKeyboard controls: XCUIElement...) {
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        if !controls.isEmpty {
            XCTAssertTrue(keyboard.exists)
            let keys = keyboard.frame
            XCTAssertGreaterThan(keys.height, 150, "Expected the software keyboard")
            XCTAssertFalse(footer.exists)
            for control in controls { XCTAssertLessThanOrEqual(visible(control).frame.maxY, keys.minY) }
        }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "WharfExample-CachedSearch-\(scale)-\(name)"
        attachment.lifetime = .keepAlways
        test.add(attachment)
    }
}
#endif
