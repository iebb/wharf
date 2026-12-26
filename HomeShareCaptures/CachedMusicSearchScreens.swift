#if DEBUG && targetEnvironment(simulator)
import UIKit
import XCTest

final class CachedMusicSearchScreens: XCTestCase {
    @MainActor func testSearch100() throws {
        let search = try CachedSearch(self, size: .large, captureEntry: true)
        defer { search.app.terminate() }
        search.matchTitleAndReset()
    }

    @MainActor func testSearch135() throws {
        let search = try CachedSearch(self, size: .extraExtraExtraLarge, captureEntry: true)
        defer { search.app.terminate() }
        search.matchTitleAndReset()
    }

    @MainActor func testClear100() throws {
        let search = try CachedSearch(self, size: .large)
        defer { search.app.terminate() }
        search.matchArtistAndClearInline()
    }

    @MainActor func testClear135() throws {
        let search = try CachedSearch(self, size: .extraExtraExtraLarge)
        defer { search.app.terminate() }
        search.matchArtistAndClearInline()
    }

    @MainActor func testRemove100() throws {
        let search = try CachedSearch(self, size: .large)
        defer { search.app.terminate() }
        search.removeOneAndKeepTheOther()
    }

    @MainActor func testRemove135() throws {
        let search = try CachedSearch(self, size: .extraExtraExtraLarge)
        defer { search.app.terminate() }
        search.removeOnlyMatchAndReopen()
    }

    @MainActor func testPlayback100() throws {
        let search = try CachedSearch(self, size: .large)
        defer { search.app.terminate() }
        search.playFilteredCopy()
    }
}

@MainActor private struct CachedSearch {
    let app = XCUIApplication()
    private let test: XCTestCase
    private let scale: String
    private var field: XCUIElement { app.textFields["cached-music-search"].firstMatch }
    private var keyboard: XCUIElement { app.keyboards.firstMatch }
    private var clear: XCUIElement { app.buttons.matching(NSPredicate(format: "label == 'Clear Search'")).firstMatch }
    private var footer: XCUIElement { app.buttons["clear-music-cache"].firstMatch }
    private var crosswind: XCUIElement { app.buttons["Play Crosswind"].firstMatch }
    private var quay: XCUIElement { copy(by: "Quay Lines") }
    private var saltmarsh: XCUIElement { copy(by: "Saltmarsh") }

    init(_ test: XCTestCase, size: UIContentSizeCategory, captureEntry: Bool = false) throws {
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
        if captureEntry { capture("01-entry") }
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
        capture("02-artist", aboveKeyboard: quay)
        tapClear()
        visible(crosswind)
        XCTAssertFalse(clear.exists)
        XCTAssertTrue(keyboard.exists)
        field.typeText("quay\n")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 4))
        XCTAssertFalse(footer.exists || crosswind.exists || saltmarsh.exists)
        visible(quay)
        tapClear()
        fullList()
    }

    // Check VoiceOver's actual button label, then tap the center of the
    // measured target, not a guessed position or a cached automation ID.
    private func tapClear() {
        guard let root = try? app.snapshot() else { return XCTFail("No live tree") }
        var nodes: [any XCUIElementSnapshot] = []
        @MainActor func visit(_ node: any XCUIElementSnapshot) {
            if root.frame.intersects(node.frame), !node.frame.isEmpty { nodes.append(node) }
            for child in node.children { visit(child) }
        }
        visit(root)
        guard let input = nodes.first(where: { $0.identifier == "cached-music-search" && $0.elementType == .textField }) else {
            return XCTFail("No active field")
        }
        let matches = nodes.filter { $0.label == "Clear Search" && $0.elementType == .button && $0.isEnabled }
        let bounds = root.frame
        XCTAssertTrue(nodes.contains { $0.identifier == "cached-music-search-clear" })
        XCTAssertTrue(nodes.contains { $0.label == "Clear Search" })
        XCTAssertEqual(matches.count, 1)
        guard let button = matches.first else { return XCTFail("Missing enabled clear button") }
        let rect = button.frame
        XCTAssertGreaterThanOrEqual(rect.width, 43.5)
        XCTAssertGreaterThanOrEqual(rect.height, 43.5)
        XCTAssertEqual(rect.midY, input.frame.midY, accuracy: 3)
        app.coordinate(withNormalizedOffset: CGVector(dx: (rect.midX - bounds.minX) / bounds.width,
                                                       dy: (rect.midY - bounds.minY) / bounds.height)).tap()
    }

    func matchTitleAndReset() {
        field.typeText("lantern")
        titleMatches()
        capture("03-title", aboveKeyboard: saltmarsh, quay)

        field.typeText("z")
        let title = app.descendants(matching: .any)["No Results"].firstMatch
        let reset = visible(app.descendants(matching: .any)["cached-music-reset"].firstMatch)
        XCTAssertEqual(reset.label, "Clear Search")
        XCTAssertFalse(crosswind.exists || saltmarsh.exists || quay.exists)
        capture("04-empty", aboveKeyboard: title, reset)
        reset.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 3))
        fullList()
        XCTAssertFalse(title.exists)
        if scale == "100" { capture("05-cleared") }
    }

    func removeOnlyMatchAndReopen() {
        field.typeText("salt lan\n")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 3))
        visible(saltmarsh)
        XCTAssertFalse(quay.exists || crosswind.exists)
        capture("05-submitted")
        requestRemoval()
        let confirm = app.buttons["Remove from Cache"].firstMatch
        if confirm.waitForExistence(timeout: 3) && !confirm.isHittable {
            app.swipeUp()
        }
        visible(confirm).tap()
        visible(app.descendants(matching: .any)["cached-music-reset"].firstMatch)
        XCTAssertEqual(field.value as? String, "salt lan")
        XCTAssertFalse(footer.exists || keyboard.exists)
        capture("07-last")
        visible(app.buttons["Done"].firstMatch).tap()
        visible(app.buttons["cached-music"].firstMatch).tap()
        visible(field)
        visible(crosswind)
        visible(quay)
        XCTAssertFalse(saltmarsh.exists || clear.exists || keyboard.exists)
    }

    func removeOneAndKeepTheOther() {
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

        visible(app.buttons["Done"].firstMatch).tap()
        visible(app.buttons["cached-music"].firstMatch).tap()
        visible(crosswind)
        visible(quay)
        XCTAssertFalse(keyboard.exists || saltmarsh.exists || clear.exists)
        XCTAssertLessThan(crosswind.frame.minY, quay.frame.minY)
    }

    func playFilteredCopy() {
        // Both recordings are present. Select the one that isn't first in
        // either the unfiltered order or the results for title only.
        field.typeText("quay lan")
        XCTAssertTrue(crosswind.waitForNonExistence(timeout: 3))
        XCTAssertEqual(field.value as? String, "quay lan")
        XCTAssertFalse(saltmarsh.exists)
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
        visible(app.descendants(matching: .any).matching(options).firstMatch).tap()
        let elements = app.descendants(matching: .any)
        visible(elements["Remove from Cache"].firstMatch).tap()
        let heading = elements["Remove “Lantern Row” from Cache?"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 4))
        XCTAssertTrue((heading.value as? String)?.hasPrefix("Saltmarsh") == true)
    }

    @discardableResult private func visible(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        if element.exists && element.isHittable { return element }
        XCTAssertTrue(element.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 4), file: file, line: line)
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
            for control in controls {
                XCTAssertTrue(control.waitForExistence(timeout: 4))
                XCTAssertGreaterThan(control.frame.height, 0)
                XCTAssertLessThanOrEqual(control.frame.maxY, keys.minY)
            }
        }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "WharfExample-CachedSearch-\(scale)-\(name)"
        attachment.lifetime = .keepAlways
        test.add(attachment)
    }
}
#endif
