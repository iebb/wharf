#if DEBUG && targetEnvironment(simulator)
import UIKit
import XCTest

/// Exercise the real local player. The synthetic timing fixture is created
/// once per test, never on a cold replay. These are not alignment results.
final class OfflineLyricsScreens: XCTestCase {
    @MainActor private lazy var app = XCUIApplication()
    private let root = UUID()
    private let marked = "そら 宇宙"
    private let literal = "夜（ああ）"

    override func setUp() { continueAfterFailure = false }

    @MainActor func testSavedTimingAcrossRelaunch() throws {
        defer { app.terminate() }
        try launch(.seed)
        checkReader("Synced Timing")
        seek(marked, to: 8)
        capture(.first)
        let first = try blueInk()
        button("Forward 15 Seconds").tap()
        checkPosition(23, selected: marked)
        capture(.second)
        try checkMovement(first, blueInk())
        button("Back 15 Seconds").tap()
        checkPosition(8, selected: marked)

        changeTiming("Use Original Timing", to: "Original Timing")
        checkPosition(8, selected: marked) // Switching should not seek.
        seek(marked, to: 4)
        capture(.original)
        try launch(.reopen)
        checkReader("Original Timing")
        seek(marked, to: 4)
        changeTiming("Use Synced Timing", to: "Synced Timing")
        checkPosition(4, selected: nil) // Before the restored first cue.
        seek(marked, to: 8)
        seek(literal, to: 36)
        capture(.literal)

        try launch(.reopen)
        checkReader("Synced Timing")
        seek(marked, to: 8)
        let reopened = try blueInk()
        button("Forward 15 Seconds").tap()
        checkPosition(23, selected: marked)
        try checkMovement(reopened, blueInk())
        capture(.reopened)
    }

    @MainActor func testSameNameReplacement() throws {
        defer { app.terminate() }
        try launch(.seed)
        checkReader("Synced Timing")
        seek(marked, to: 8)
        try launch(.reclaim)
        let reclaim = app.buttons.matching(identifier: "lyric-model-reclaim").firstMatch
        let action = app.buttons.matching(identifier: "lyric-model-action")
        ready(action.matching(NSPredicate(format: "label == 'Download Again'")).firstMatch)
        XCTAssertEqual(ready(reclaim).label, "Remove Model")
        reclaim.tap()
        XCTAssertTrue(label("Remove HyperSync?").waitForExistence(timeout: 10))
        let removal = app.buttons.matching(NSPredicate(format: "label == 'Remove Model' AND identifier != 'lyric-model-reclaim'"))
        ready(removal.firstMatch).tap()
        ready(action.matching(NSPredicate(format: "label == 'Download Model'")).firstMatch)
        XCTAssertFalse(reclaim.exists)
        try launch(.replace)
        XCTAssertTrue(label("No lyrics found").waitForExistence(timeout: 20))
        XCTAssertFalse(timing.exists)
        XCTAssertFalse(elements.matching(NSPredicate(format: "label CONTAINS '宇宙' OR label CONTAINS 'そら' OR label CONTAINS '夜'")).firstMatch.exists)
        capture(.replacement)
    }
}

@MainActor private extension OfflineLyricsScreens {
    enum Phase: String { case seed, reopen, replace, reclaim }
    enum Frame: String {
        case first = "01-First", second = "02-Second", original = "03-Original"
        case literal = "04-Literal", reopened = "05-Reopened", replacement = "06-Replacement"
    }

    var elements: XCUIElementQuery { app.descendants(matching: .any) }
    var timing: XCUIElement { elements["lyric-timing"].firstMatch }
    var paused: XCUIElement {
        elements.matching(NSPredicate(format: "label == 'Harbor, From On My iPhone' AND value == 'Paused'")).firstMatch
    }

    func launch(_ phase: Phase) throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        if phase != .seed {
            app.terminate()
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        }
        XCUIDevice.shared.orientation = .portrait
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST"] = "lyrics-offline"
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_ROOT"] = root.uuidString
        app.launchEnvironment["WHARF_SAMPLE_SYNC_ROOT"] = root.uuidString
        app.launchEnvironment["WHARF_SAMPLE_SYNC_PHASE"] = phase.rawValue
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-lyrics.onlineConsent.v1", "disabled",
                               "-appearance", "light", "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.large.rawValue]
        app.launch()
        if phase == .reclaim { return }
        // Require the correct *playing* recording, then a real clock change.
        // Pause for deterministic comparisons; never inject a clock into Wharf.
        let playing = elements.matching(NSPredicate(format: "label == 'Harbor, From On My iPhone' AND value == 'Playing'"))
        XCTAssertTrue(playing.firstMatch.waitForExistence(timeout: 60))
        let clock = elements.matching(NSPredicate(format: "label == 'Playback Position' AND value ENDSWITH %@",
                                                  phase == .replace ? " of 15 seconds" : " of 45 seconds"))
        XCTAssertTrue(clock.firstMatch.waitForExistence(timeout: 10))
        let start = try XCTUnwrap(clock.firstMatch.value as? String)
        XCTAssertTrue(clock.matching(NSPredicate(format: "value != %@", start)).firstMatch.waitForExistence(timeout: 10))
        button("Pause Harbor").tap()
        XCTAssertTrue(paused.waitForExistence(timeout: 10))
        button("Lyrics").tap()
        XCTAssertTrue(app.buttons["Lyrics"].firstMatch.wait(for: \.isSelected, toEqual: true, timeout: 5))
    }

    func label(_ text: String) -> XCUIElement {
        elements.matching(NSPredicate(format: "label == %@", text)).firstMatch
    }

    @discardableResult func ready(_ item: XCUIElement) -> XCUIElement {
        XCTAssertTrue(item.waitForExistence(timeout: 15))
        XCTAssertTrue(item.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(item.isEnabled)
        return item
    }

    @discardableResult func button(_ text: String) -> XCUIElement {
        ready(app.buttons.matching(NSPredicate(format: "label == %@", text)).firstMatch)
    }

    func checkReader(_ status: String) {
        let row = elements.matching(NSPredicate(format: "identifier == 'lyric-timing' AND (label == %@ OR value == %@)",
                                               status, status)).firstMatch
        XCTAssertGreaterThanOrEqual(ready(row).frame.height, 44)
        XCTAssertEqual(elements.matching(identifier: "lyric-timing").count, 1)
        // One seek target per *line*. No extra buttons for a reading or a word.
        let words = app.buttons.matching(NSPredicate(format: "label CONTAINS '宇宙' OR label CONTAINS 'そら' OR label CONTAINS '夜' OR label CONTAINS 'ああ'"))
        XCTAssertEqual(words.allElementsBoundByIndex.map(\.label), [marked, literal])
        button(marked)
        button(literal)
        checkNoDownload()
    }

    func changeTiming(_ action: String, to status: String) {
        ready(timing).tap()
        // A native menu item need not have the button role.
        let command = ready(label(action))
        checkNoDownload()
        command.tap()
        checkReader(status)
    }

    func checkNoDownload() {
        let forbidden = ["Download and Sync", "Download Model", "Downloading model…", "Syncing lyrics…", "Saved in Wharf"]
        XCTAssertFalse(elements.matching(NSPredicate(format: "label IN %@", forbidden)).firstMatch.exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func seek(_ line: String, to seconds: Int) {
        button(line).tap()
        checkPosition(seconds, selected: line)
    }

    func checkPosition(_ seconds: Int, selected: String?) {
        let clock = elements.matching(NSPredicate(format: "label == 'Playback Position' AND value == %@",
                                                  "\(seconds) seconds of 45 seconds"))
        XCTAssertTrue(clock.firstMatch.waitForExistence(timeout: 10))
        for text in [marked, literal] {
            XCTAssertTrue(button(text).wait(for: \.isSelected, toEqual: text == selected, timeout: 5))
        }
        XCTAssertTrue(paused.exists)
        checkNoDownload()
    }

    // The seek target stays selected for *both* occurrences. Compare only
    // blue ink in that stationary line, not different elapsed-time labels or
    // arbitrary whole-screen hashes. No AX dump, pixel data or crop is logged.
    func blueInk() throws -> [Int] {
        let image = try XCTUnwrap(button(marked).screenshot().image.cgImage)
        let w = image.width, h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        try rgba.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: 4 * w, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var columns = [Int](repeating: 0, count: w)
        for i in 0..<(w * h) {
            columns[i % w] += max(0, Int(rgba[4 * i + 2]) - Int(rgba[4 * i]) - 32)
        }
        return columns
    }

    func checkMovement(_ first: [Int], _ second: [Int]) {
        XCTAssertEqual(first.count, second.count)
        func center(_ a: [Int], _ b: [Int]) -> Int {
            var sum = 0, weighted = 0
            for (i, pair) in zip(a, b).enumerated() {
                let extra = max(0, pair.0 - pair.1)
                sum += extra
                weighted += i * extra
            }
            XCTAssertGreaterThan(sum, 1_000, "Missing word emphasis")
            return weighted / max(1, sum)
        }
        XCTAssertLessThan(center(first, second) + first.count / 20, center(second, first),
                          "The emphasis should move to the right-hand occurrence")
    }

    func capture(_ frame: Frame) {
        let replacement = frame == .replacement
        let clock = elements.matching(NSPredicate(format: "label == 'Playback Position' AND value ENDSWITH %@",
                                                  replacement ? " of 15 seconds" : " of 45 seconds"))
        guard app.launchEnvironment["WHARF_SAMPLE_PLAYLIST"] == "lyrics-offline",
              app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_ROOT"] == root.uuidString,
              app.launchEnvironment["WHARF_SAMPLE_SYNC_ROOT"] == root.uuidString,
              app.state == .runningForeground, app.frame.height > app.frame.width,
              paused.exists, clock.firstMatch.exists, app.buttons["Lyrics"].firstMatch.isSelected,
              !app.alerts.firstMatch.exists, !app.keyboards.firstMatch.exists,
              !app.descendants(matching: .activityIndicator).firstMatch.exists,
              !app.descendants(matching: .progressIndicator).firstMatch.exists,
              replacement ? (!timing.exists && label("No lyrics found").exists)
                          : (timing.isHittable && label(marked).exists && label(literal).exists)
        else { return XCTFail("Expected the unobscured local sample") }
        checkNoDownload()
        let attachment = XCTAttachment(data: app.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        attachment.name = "WharfExample-Lyrics-\(frame.rawValue)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
