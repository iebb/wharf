#if DEBUG && targetEnvironment(simulator) && WHARF_LYRICS_DOWNLOAD_QA
import UIKit
import XCTest

/// One cold installation, two explicit confirmations, then two cold launches.
/// No attachments. The UI runner never handles a URL, weight or audio byte.
final class DownloadLyricsChecks: XCTestCase {
    @MainActor private lazy var app = XCUIApplication()
    private let root = UUID()
    private let lines = ["Blue boats cross the bay.", "Wait for the green light.",
                         "Blue boats cross the bay.", "Then take the last train home."]

    override func setUp() { continueAfterFailure = false }

    @MainActor func testCancelRetrySyncRemoveAndReopen() throws {
        defer { app.terminate() }
        try launch(.exercise)
        checkUntimed()
        confirmDownload()
        // Wait for a non-zero numerator, not simply a progress spinner or
        // the known non-zero total. Fail if we lost the race to installation.
        let receiving = elements.matching(NSPredicate(format: "label MATCHES %@",
            "(?s).*Downloading model[^0-9]*[1-9][0-9.,]*[^0-9]* of .*")).firstMatch
        XCTAssertTrue(receiving.waitForExistence(timeout: 90))
        app.buttons["Cancel Model Download"].firstMatch.tap()
        checkUntimed()
        confirmDownload()
        let saved = elements.matching(NSPredicate(format: "identifier == 'lyric-timing' AND value == 'Synced Timing'"))
        XCTAssertTrue(saved.firstMatch.waitForExistence(timeout: 900))
        let positions = try readTiming()

        try launch(.manage)
        // Settings refreshes the installation on cold launch: the production
        // verifier reads the actual file lengths, file hashes and package hash.
        let status = elements.matching(identifier: "lyric-model-status")
        let installed = status.matching(NSPredicate(format: "label CONTAINS 'HyperSync' AND label CONTAINS 'Installed' AND NOT (label CONTAINS 'Not Installed')"))
        XCTAssertTrue(installed.firstMatch.waitForExistence(timeout: 180))
        let action = app.buttons.matching(identifier: "lyric-model-action")
        ready(action.matching(NSPredicate(format: "label == 'Remove Model'")).firstMatch).tap()
        XCTAssertTrue(label("Remove HyperSync?").waitForExistence(timeout: 10))
        let remove = app.buttons.matching(NSPredicate(format: "label == 'Remove Model' AND identifier != 'lyric-model-action'"))
        ready(remove.firstMatch).tap()
        XCTAssertTrue(status.matching(NSPredicate(format: "label CONTAINS 'Not Installed'")).firstMatch.waitForExistence(timeout: 30))
        ready(action.matching(NSPredicate(format: "label == 'Download Model'")).firstMatch)

        try launch(.reopen)
        let reopened = try readTiming()
        XCTAssertEqual(positions, reopened)
        XCTAssertFalse(elements.matching(identifier: "lyric-model-confirm").firstMatch.exists)
        XCTAssertFalse(app.buttons["Cancel Model Download"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Cancel Lyric Sync"].firstMatch.exists)
    }
}

@MainActor private extension DownloadLyricsChecks {
    enum Phase: String { case exercise, manage, reopen }
    var elements: XCUIElementQuery { app.descendants(matching: .any) }
    var clock: XCUIElement { label("Playback Position") }
    var paused: XCUIElement {
        elements.matching(NSPredicate(format: "label == 'Harbor, From On My iPhone' AND value == 'Paused'")).firstMatch
    }
    var sync: XCUIElement { app.buttons.matching(identifier: "lyric-sync").firstMatch }
    var rows: XCUIElementQuery { app.buttons.matching(NSPredicate(format: "label IN %@", lines)) }

    func label(_ text: String) -> XCUIElement {
        elements.matching(NSPredicate(format: "label == %@", text)).firstMatch
    }

    @discardableResult func ready(_ item: XCUIElement) -> XCUIElement {
        XCTAssertTrue(item.waitForExistence(timeout: 20))
        XCTAssertTrue(item.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(item.isEnabled)
        return item
    }

    func launch(_ phase: Phase) throws {
        XCTAssertEqual(UIDevice.current.userInterfaceIdiom, .phone)
        if phase != .exercise {
            app.terminate()
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        }
        XCUIDevice.shared.orientation = .portrait
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST"] = "lyrics-download"
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_ROOT"] = root.uuidString
        app.launchEnvironment["WHARF_SAMPLE_SYNC_ROOT"] = root.uuidString
        app.launchEnvironment["WHARF_SAMPLE_SYNC_PHASE"] = phase.rawValue
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-lyrics.onlineConsent.v1", "disabled",
                               "-appearance", "light", "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.large.rawValue]
        app.launch()
        guard phase != .manage else { return }
        let playing = elements.matching(NSPredicate(format: "label == 'Harbor, From On My iPhone' AND value == 'Playing'"))
        XCTAssertTrue(playing.firstMatch.waitForExistence(timeout: 60))
        XCTAssertTrue(clock.waitForExistence(timeout: 10))
        let start = try XCTUnwrap(clock.value as? String)
        XCTAssertTrue(elements.matching(NSPredicate(format: "label == 'Playback Position' AND value != %@", start))
            .firstMatch.waitForExistence(timeout: 8))
        ready(app.buttons["Pause Harbor"].firstMatch).tap()
        XCTAssertTrue(paused.waitForExistence(timeout: 10))
        let lyrics = ready(app.buttons["Lyrics"].firstMatch)
        if !lyrics.isSelected { lyrics.tap() }
        XCTAssertTrue(lyrics.wait(for: \.isSelected, toEqual: true, timeout: 5))
    }

    func checkUntimed() {
        XCTAssertEqual(ready(sync).label, "Sync Lyrics")
        XCTAssertTrue(paused.exists)
        XCTAssertFalse(elements.matching(identifier: "lyric-timing").firstMatch.exists)
        XCTAssertFalse(rows.firstMatch.exists)
        for line in Set(lines) { XCTAssertTrue(label(line).exists) }
    }

    func confirmDownload() {
        ready(sync).tap()
        XCTAssertTrue(label("Download HyperSync?").waitForExistence(timeout: 10))
        for text in ["Download from GitHub", "Free space needed to install"] {
            let amount = elements.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS 'MB'", text))
            XCTAssertTrue(amount.firstMatch.waitForExistence(timeout: 5))
        }
        let confirm = ready(app.buttons.matching(identifier: "lyric-model-confirm").firstMatch)
        XCTAssertEqual(confirm.label, "Download and Sync")
        confirm.tap()
    }

    func readTiming() throws -> [Int] {
        let row = elements.matching(NSPredicate(format: "identifier == 'lyric-timing' AND value == 'Synced Timing'"))
        ready(row.firstMatch)
        XCTAssertFalse(sync.exists)
        XCTAssertEqual(rows.allElementsBoundByIndex.map(\.label), lines)
        var positions = [Int]()
        for index in lines.indices {
            let target = ready(rows.element(boundBy: index))
            XCTAssertEqual(target.label, lines[index])
            target.tap()
            // AX rounds to whole seconds. Exact measured onsets are checked in the app-side observer.
            let range = [(0...1), (2...6), (5...11), (7...16)][index]
            let choices = range.filter { $0 > (positions.last ?? -1) }.map(String.init).joined(separator: "|")
            let moved = elements.matching(NSPredicate(format: "label == 'Playback Position' AND value MATCHES %@",
                "(\(choices)) seconds? of [1-9][0-9]? seconds"))
            XCTAssertTrue(moved.firstMatch.waitForExistence(timeout: 10))
            // The slider alone is optimistic. The tapped occurrence gets the
            // selected trait only when the real player reports the new position.
            XCTAssertTrue(target.wait(for: \.isSelected, toEqual: true, timeout: 8))
            let value = try XCTUnwrap(clock.value as? String)
            let second = try XCTUnwrap(Int(value.prefix(while: { $0.isNumber })))
            positions.append(second)
            XCTAssertTrue(paused.exists)
        }
        XCTAssertLessThanOrEqual(positions[0], 1)
        XCTAssertGreaterThanOrEqual(positions[2] - positions[1], 3)
        return positions
    }
}
#endif
