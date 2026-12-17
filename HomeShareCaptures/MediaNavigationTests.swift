import UIKit
import XCTest

/// Run on a fresh simulator. Only playback through the local folder creates history.
final class MediaNavigationTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testLocalMusicPlaybackAndQueue() throws {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        defer { if pad { XCUIDevice.shared.orientation = .portrait } }

        let app = XCUIApplication()
        app.launchEnvironment["WHARF_UI_FIXTURES"] = "1"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-appearance", "light", "-lyrics.onlineConsent.v1", "disabled"]
        app.launch()

        visible(app.buttons["media-videos"].firstMatch, "Videos on Home or in the sidebar").tap()
        captureEmptyLibrary("Videos", in: app)

        // The regular-width sidebar can switch libraries directly. On the
        // compact stack, return to Home before choosing Music.
        let music = app.buttons["media-music"].firstMatch
        if !music.exists || !music.isHittable {
            visible(app.navigationBars["Videos"].buttons.firstMatch, "Back from Videos").tap()
        }
        visible(music, "Music on Home or in the sidebar").tap()
        captureEmptyLibrary("Music", in: app)
        openMusicFolder(in: app, device: pad ? "On My iPad" : "On My iPhone")

        // Default filename order starts with 01 Lantern Row and 01 Mudflats.
        // Wait for the tags from both generated albums, not just file names.
        for track in ["Lantern Row, The Moorings", "Mudflats, Saltmarsh"] {
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", track)).firstMatch
            visible(row, "Tagged folder row: \(track)")
        }
        let playAll = visible(app.buttons["Play All"].firstMatch, "Music folder Play All")
        capture("music-folder")
        playAll.tap()

        let pause = visible(app.buttons["Pause Lantern Row"].firstMatch, "Playing Lantern Row")
        let cover = app.buttons["Cover"].firstMatch
        XCTAssertTrue(visible(cover, "Cover segment").isSelected)
        // Pause can also appear while buffering. Require the actual media clock
        // to advance, without depending on the system's duration formatting.
        let position = app.descendants(matching: .any)["Playback Position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Player position")
        let start = try XCTUnwrap(position.value as? String)
        let advanced = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value != nil AND value != %@", start), object: position
        )
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 8), .completed, "Lantern Row did not advance")
        capture("cover")

        let upNext = visible(app.buttons["Up Next"].firstMatch, "Up Next segment")
        upNext.tap()
        visible(app.buttons["Edit Up Next"].firstMatch, "Nonempty queue")
        let firstQueued = app.buttons.matching(
            NSPredicate(format: "label CONTAINS 'Mudflats' AND value BEGINSWITH '1 of '")
        ).firstMatch
        visible(firstQueued, "Mudflats first in Up Next")
        XCTAssertTrue(upNext.isSelected)
        capture("up-next")

        visible(pause, "Pause Lantern Row in Up Next").tap()
        visible(app.buttons["Play Lantern Row"].firstMatch, "Paused Lantern Row")
        visible(app.buttons["Next"].firstMatch, "Next track").tap()
        // During loading the Play button is disabled. Wait until the new
        // recording is ready, then check the state again back on Cover.
        let resume = visible(app.buttons["Play Mudflats"].firstMatch, "Play Mudflats after paused Next")
        XCTAssertTrue(resume.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        visible(cover, "Return to Cover").tap()
        let paused = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH 'Mudflats, Saltmarsh' AND value == 'Paused'")
        ).firstMatch
        visible(paused, "Mudflats must remain paused")
        XCTAssertTrue(cover.isSelected)
        capture("next-paused")

        app.terminate()
        app.launch()
        visible(app.buttons["media-music"].firstMatch, "Music after relaunch").tap()
        let lastPlayed = app.buttons.matching(
            NSPredicate(format: "label == 'Play Lantern Row' AND value BEGINSWITH 'Last Played'")
        ).firstMatch
        visible(lastPlayed, "Only the track that actually played should be Last Played")
        capture("last-played")
    }

    @MainActor
    private func captureEmptyLibrary(_ title: String, in app: XCUIApplication) {
        let empty = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "No Recent \(title)")
        ).firstMatch
        visible(empty, "No Recent \(title) on a fresh install")
        visible(app.buttons["Browse Folders"].firstMatch, "Browse Folders in \(title)")
        capture(title.lowercased())
    }

    @MainActor
    private func openMusicFolder(in app: XCUIApplication, device: String) {
        app.buttons["Browse Folders"].firstMatch.tap()
        // Exclude the iPad sidebar beneath the picker. Directory listings are
        // snapshots: reopen the root if the background writer is still busy.
        let local = app.buttons.matching(
            NSPredicate(format: "label == %@ AND identifier != 'on-my-device'", device)
        ).firstMatch
        let root = app.navigationBars[device].firstMatch
        let deadline = Date().addingTimeInterval(90)
        while true {
            XCTAssertTrue(app.navigationBars["Browse Folders"].waitForExistence(timeout: 10), "Browse Folders picker")
            visible(local, "\(device) in Browse Folders").tap()
            XCTAssertTrue(root.waitForExistence(timeout: 10), "Local folder picker")
            // DebugMediaFixtures creates this folder after all audio exports.
            if app.descendants(matching: .any)["Documents Only"].firstMatch.waitForExistence(timeout: 3) { break }
            guard Date() < deadline else { return XCTFail("WHARF_UI_FIXTURES did not finish generating media") }
            visible(root.buttons.firstMatch, "Back to Browse Folders").tap()
        }
        visible(app.buttons["Harbour Music"].firstMatch, "Harbour Music folder").tap()
        XCTAssertTrue(app.navigationBars["Harbour Music"].waitForExistence(timeout: 10), "Selected Harbour Music")
        visible(app.buttons["Open in Music"].firstMatch, "Open in Music").tap()
    }

    @MainActor @discardableResult
    private func visible(_ element: XCUIElement, _ description: String,
                         file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(element.waitForExistence(timeout: 12) && element.wait(for: \.isHittable, toEqual: true, timeout: 4),
                      "Expected visible \(description)", file: file, line: line)
        return element
    }

    @MainActor
    private func capture(_ state: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "WharfMedia-\(state)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
