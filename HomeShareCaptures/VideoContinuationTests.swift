import UIKit
import XCTest

/// Run alone on a fresh iPhone. The two launches must share the same install.
final class VideoContinuationTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testTideTurningContinuesAfterRelaunchAndStartsOver() async throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["WHARF_UI_FIXTURES"] = "1"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-appearance", "light", "-lyrics.onlineConsent.v1", "disabled"]
        app.launch()

        let title = "Tide Turning.mp4"
        let videos = app.buttons["media-videos"].firstMatch
        visible(videos).tap()
        let empty = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS 'No Recent Videos'")
        ).firstMatch
        visible(empty)
        openVideoFolder(in: app)
        let tile = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(title), video")).firstMatch
        let done = app.navigationBars[title].buttons["Done"].firstMatch
        visible(tile)
        capture("video-folder", XCUIScreen.main.screenshot())
        tile.tap()
        visible(done)
        let first = try await frame()
        XCTAssertLessThan(first.seconds, 4, "First play must open at the beginning")
        capture("zero", first.shot)

        // No seeking or transport gestures. Cross both the ten-second resume
        // threshold and the first periodic checkpoint. Stop midway between
        // automatic saves: a stale 15s bookmark must fail the ±4s check.
        let played = try await frame(atLeast: 22)
        XCTAssertGreaterThan(played.seconds - first.seconds, 10)
        capture("before-quit", played.shot)
        done.tap()
        visible(tile)
        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        app.launch()

        visible(videos).tap()
        visible(app.staticTexts["Continue Watching"].firstMatch)
        let resume = visible(app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'history-videos-play-'")
        ).firstMatch)
        XCTAssertEqual(resume.label, title)
        let restart = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'history-videos-start-over-'")
        ).firstMatch
        visible(restart)
        XCTAssertEqual(restart.label, "Start Over, \(title)")
        let detail = try XCTUnwrap(resume.value as? String)
        XCTAssertTrue(detail.contains("seconds played") && detail.contains("left"), detail)
        let bookmark = try XCTUnwrap(detail.split(whereSeparator: { !$0.isNumber }).first.flatMap { Double($0) }, detail)
        XCTAssertGreaterThan(bookmark, 10)
        XCTAssertEqual(bookmark, played.seconds, accuracy: 4, "Restored progress should match the last visible frame")
        capture("continue", XCUIScreen.main.screenshot())

        resume.tap()
        visible(done)
        // Check the FIRST frame, not a wait for a target that a restart could reach.
        let resumed = try await frame()
        XCTAssertEqual(resumed.seconds, bookmark, accuracy: 4, "Resume must seek to the saved position")
        let advancing = try await frame(atLeast: resumed.seconds + 2)
        XCTAssertGreaterThan(advancing.seconds, resumed.seconds)
        capture("resume", advancing.shot)
        done.tap()

        visible(restart).tap()
        visible(done)
        let restarted = try await frame()
        XCTAssertLessThan(restarted.seconds, 4, "Start Over must discard the bookmark")
        let replay = try await frame(atLeast: restarted.seconds + 2)
        XCTAssertLessThan(replay.seconds, 9, "Playback should advance near the beginning")
        capture("start-over", replay.shot)
        done.tap()
        visible(app.staticTexts["Recently Played"].firstMatch)
        XCTAssertEqual(visible(resume).label, "\(title), video")
        XCTAssertFalse(restart.exists)
    }

    @MainActor
    private func openVideoFolder(in app: XCUIApplication) {
        visible(app.buttons["Browse Folders"].firstMatch).tap()
        let root = app.navigationBars["On My iPhone"].firstMatch
        let deadline = Date().addingTimeInterval(90)
        while true {
            XCTAssertTrue(app.navigationBars["Browse Folders"].waitForExistence(timeout: 10))
            visible(app.buttons["On My iPhone"].firstMatch).tap()
            XCTAssertTrue(root.waitForExistence(timeout: 10))
            // The picker lists a snapshot. Refresh it until the writer has
            // finished, rather than opening a still-incomplete movie file.
            if app.descendants(matching: .any)["Documents Only"].firstMatch.waitForExistence(timeout: 3) { break }
            guard Date() < deadline else { return XCTFail("Local media fixture generation did not finish") }
            visible(root.buttons.firstMatch).tap()
        }
        visible(app.buttons["Harbour Videos"].firstMatch).tap()
        XCTAssertTrue(app.navigationBars["Harbour Videos"].waitForExistence(timeout: 10))
        visible(app.buttons["Open in Videos"].firstMatch).tap()
    }

    @MainActor
    private func frame(atLeast target: Double = 0) async throws -> (seconds: Double, shot: XCUIScreenshot) {
        let deadline = Date().addingTimeInterval(target == 0 ? 8 : 35)
        var last: (seconds: Double, shot: XCUIScreenshot)?
        repeat {
            let shot = XCUIScreen.main.screenshot()
            if let seconds = movieTime(in: shot) {
                last = (seconds, shot)
                if seconds >= target { break }
            }
            let remaining = target - (last?.seconds ?? target)
            try await Task.sleep(for: .seconds(min(3, max(0.3, remaining))))
        } while Date() < deadline
        if last == nil { capture("unrecognized-frame", XCUIScreen.main.screenshot()) }
        let observed = try XCTUnwrap(last, "Could not locate the moving disc in Tide Turning")
        XCTAssertGreaterThanOrEqual(observed.seconds, target, "Video did not advance")
        return observed
    }

    /// AVKit hides its scrubber during playback. Instead read the actual decoded
    /// frames: DebugMediaFixtures.writeClip moves a 40px white disc across the
    /// green 480px-wide image, from x=40 to x=440 in 650 frames at 10 fps.
    @MainActor
    private func movieTime(in shot: XCUIScreenshot) -> Double? {
        guard let image = shot.image.cgImage else { return nil }
        let width = 480, height = image.height * width / image.width
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        // Portrait aspect-fit fills the width. Reject chrome and thumbnails by
        // requiring a green background at both edges and several wide chords.
        var centers: [Int] = []
        for y in (height / 4)..<(3 * height / 4) {
            func green(_ x: Int) -> Bool {
                guard (0..<width).contains(x) else { return false }
                let i = (y * width + x) * 4
                return Int(pixels[i + 1]) > Int(max(pixels[i], pixels[i + 2])) + 15
            }
            guard green(8), green(width - 9) else { continue }
            var run = 0
            for x in 0..<width {
                let i = (y * width + x) * 4
                if min(pixels[i], pixels[i + 1], pixels[i + 2]) > 120 {
                    run += 1
                } else {
                    if (34...42).contains(run), green(x - run - 4), green(x + 4) {
                        centers.append(x - run / 2)
                    }
                    run = 0
                }
            }
        }
        guard centers.count >= 6 else { return nil }
        let center = centers.sorted()[centers.count / 2]
        return max(0, Double(center - 40) * 64.9 / 400)
    }

    @MainActor @discardableResult
    private func visible(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let ready = element.waitForExistence(timeout: 15) && element.wait(for: \.isHittable, toEqual: true, timeout: 5)
        if !ready { capture("unexpected-video", XCUIScreen.main.screenshot()) }
        XCTAssertTrue(ready, "Expected visible \(element)", file: file, line: line)
        return element
    }

    @MainActor
    private func capture(_ state: String, _ shot: XCUIScreenshot) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "WharfMedia-\(state)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
