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
        let first = try await frame()
        capture("zero", first.shot)
        XCTAssertLessThan(first.seconds, 4, "First play must open at the beginning")
        visible(done)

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

        // Start reading frames immediately. Asking the accessibility server
        // about Done first took six seconds on a loaded simulator, while the
        // movie was already running. Never wait for a target on this sample.
        resume.tap()
        let resumed = try await frame()
        capture("resume-first", resumed.shot)
        print("WHARF_VIDEO_BOOKMARK \(bookmark) \(resumed.seconds)")
        XCTAssertEqual(resumed.seconds, bookmark, accuracy: 4, "Resume must seek to the saved position")
        let advancing = try await frame(atLeast: resumed.seconds + 2)
        XCTAssertGreaterThan(advancing.seconds, resumed.seconds)
        capture("resume", advancing.shot)
        visible(done).tap()

        visible(restart).tap()
        let restarted = try await frame()
        capture("restart-first", restarted.shot)
        print("WHARF_VIDEO_RESTART \(restarted.seconds)")
        XCTAssertLessThan(restarted.seconds, 4, "Start Over must discard the bookmark")
        let replay = try await frame(atLeast: restarted.seconds + 2)
        XCTAssertLessThan(replay.seconds, 9, "Playback should advance near the beginning")
        capture("start-over", replay.shot)
        visible(done).tap()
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

final class TabletVideoTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }
    private var appearance = "light"

    @MainActor
    func testDarkTideTurningAndStatusArea() async throws {
        appearance = "dark"
        try await verifyVideo()
    }

    @MainActor
    func testDarkRotationThenSecondVideo() async throws {
        appearance = "dark"
        try await verifyVideo(rotateForSecondVideo: true)
    }

    @MainActor
    func testTideTurningPlaysAndReturnsToHarbourVideos() async throws {
        try await verifyVideo()
    }

    @MainActor
    private func verifyVideo(rotateForSecondVideo: Bool = false) async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "iPad only")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }

        let app = XCUIApplication()
        app.launchEnvironment["WHARF_UI_FIXTURES"] = "1"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-appearance", appearance, "-lyrics.onlineConsent.v1", "disabled"]
        app.launch()

        visible(app.buttons["sidebar-home"].firstMatch)
        let window = app.windows.firstMatch.frame
        check(window.width > window.height, "Expected landscape iPad")
        let videos = app.buttons["media-videos"].firstMatch
        visible(videos).tap()
        openHarbourVideos(in: app)

        let folder = app.navigationBars["Harbour Videos"].firstMatch
        let options = folder.descendants(matching: .any)["Folder Options"].firstMatch
        let title = "Tide Turning.mp4"
        let tile = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(title), video")).firstMatch
        func assertFolder() {
            // Unlike the picker and history, FolderView has its own options menu.
            visible(options)
            visible(tile)
            check(visible(videos).isSelected, "Expected Videos selected beside Harbour Videos")
        }
        assertFolder()
        tile.tap()
        // Sample the first moving frames before any live toolbar queries.
        // A slow accessibility request can consume the entire 65 s clip.
        try await captureAdvancingMovie()
        let viewer = app.navigationBars[title].firstMatch
        let done = visible(viewer.buttons["Done"].firstMatch)
        visible(viewer.buttons["Share"].firstMatch)
        visible(viewer.descendants(matching: .any)["More"].firstMatch)
        check(visible(videos).isSelected, "Expected Videos selected beside the movie")

        done.tap()
        check(viewer.waitForNonExistence(timeout: 10), "Done should close the movie")
        assertFolder()
        capture("tablet-after-done", XCUIScreen.main.screenshot())

        guard rotateForSecondVideo else { return }
        check(app.state == .runningForeground, "Expected Wharf in front after closing Tide Turning")
        XCUIDevice.shared.orientation = .portrait

        let secondTitle = "Gulls at Dusk.mp4"
        let secondTile = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(secondTitle), video")).firstMatch
        func assertPortraitForeground() {
            check(app.state == .runningForeground, "Wharf should stay in the foreground")
            let frame = app.windows.firstMatch.frame
            check(frame.width > 0 && frame.height > frame.width, "Expected Wharf in portrait")
        }
        func assertPortraitFolder() {
            assertPortraitForeground()
            // The sidebar can collapse in portrait. Identify the detail pane itself.
            visible(options)
            visible(secondTile)
        }
        assertPortraitFolder()
        capture("tablet-portrait-folder", XCUIScreen.main.screenshot())
        secondTile.tap()
        // Gulls runs for only 17 seconds. Don't query even the window before sampling.
        try await captureAdvancingMovie(portrait: true)
        let secondViewer = app.navigationBars[secondTitle].firstMatch
        let secondDone = visible(secondViewer.buttons["Done"].firstMatch)
        assertPortraitForeground()
        secondDone.tap()
        check(secondViewer.waitForNonExistence(timeout: 10), "Done should close Gulls at Dusk")
        assertPortraitFolder()
        try await Task.sleep(for: .seconds(1))
        assertPortraitForeground()
        capture("tablet-portrait-done", XCUIScreen.main.screenshot())
    }

    @MainActor
    private func openHarbourVideos(in app: XCUIApplication) {
        // Browse Folders is in the toolbar if there's history, otherwise in the empty state.
        visible(app.buttons["Browse Folders"].firstMatch).tap()
        let local = app.buttons.matching(
            NSPredicate(format: "label == 'On My iPad' AND identifier != 'on-my-device'")
        ).firstMatch
        let root = app.navigationBars["On My iPad"].firstMatch
        let deadline = Date().addingTimeInterval(90)
        while true {
            check(app.navigationBars["Browse Folders"].waitForExistence(timeout: 10), "Browse Folders picker")
            visible(local).tap()
            check(root.waitForExistence(timeout: 10), "Local folder picker")
            // Refresh the listing until the fixture writer has finished the movie.
            if app.descendants(matching: .any)["Documents Only"].firstMatch.waitForExistence(timeout: 3) { break }
            guard Date() < deadline else { return check(false, "Local media fixture generation did not finish") }
            visible(root.buttons.firstMatch).tap()
        }
        visible(app.buttons["Harbour Videos"].firstMatch).tap()
        check(app.navigationBars["Harbour Videos"].waitForExistence(timeout: 10), "Selected Harbour Videos in the picker")
        visible(app.buttons["Open in Videos"].firstMatch).tap()
    }

    @MainActor
    private func captureAdvancingMovie(portrait: Bool = false) async throws {
        let deadline = Date().addingTimeInterval(12)
        var centers: [Int] = []
        repeat {
            let shot = XCUIScreen.main.screenshot()
            if let center = discCenter(in: shot, portrait: portrait) {
                // Landscape's long pixel axis may run either way under EXIF rotation.
                // In portrait require two separate forward steps, not a single transition.
                if let last = centers.last {
                    let delta = center - last
                    if (portrait ? delta : abs(delta)) >= 10 { centers.append(center) }
                } else {
                    centers.append(center)
                }
                if centers.count == (portrait ? 3 : 2) {
                    capture(portrait ? "tablet-portrait-movie" : "tablet-movie", shot)
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(500))
        } while Date() < deadline
        let movie = portrait ? "Gulls at Dusk" : "Tide Turning"
        check(false, centers.isEmpty ? "Could not locate the disc in \(movie)" : "\(movie) did not advance")
    }

    /// Like the phone test, track the white disc in DebugMediaFixtures.writeClip.
    @MainActor
    private func discCenter(in shot: XCUIScreenshot, portrait: Bool) -> Int? {
        guard let image = shot.image.cgImage, !portrait || image.height > image.width else { return nil }
        let side = 480
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        pixels.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                    bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
            // Only a landscape screenshot stored sideways needs its axes exchanged.
            if !portrait && image.height > image.width {
                context?.concatenate(CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0))
            }
            context?.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        var centers: [Int] = []
        let chords = portrait ? 32...44 : 22...42
        for y in (side / 4)..<(3 * side / 4) {
            func background(_ x: Int) -> Bool {
                guard (0..<side).contains(x) else { return false }
                let i = (y * side + x) * 4
                if portrait {
                    // Gulls at Dusk has a purple (hue 0.75) background, not Tide's green.
                    let red = Int(pixels[i])
                    return Int(pixels[i + 2]) > red + 15 && red > Int(pixels[i + 1]) + 15
                }
                return Int(pixels[i + 1]) > Int(max(pixels[i], pixels[i + 2])) + 15
            }
            // Reject thumbnails and chrome. In portrait, measure within the purple
            // image so a sliding or resizing detail column can't move a still disc.
            let row = 0..<side
            guard row.count(where: { background($0) }) > side / 2 else { continue }
            var crop = row
            if portrait {
                guard let left = row.first(where: { background($0) }),
                      let right = row.last(where: { background($0) }) else { continue }
                crop = left..<(right + 1)
            }
            var run = 0
            for x in crop {
                let i = (y * side + x) * 4
                if min(pixels[i], pixels[i + 1], pixels[i + 2]) > 120 {
                    run += 1
                } else {
                    // The source disc is 40px wide in a 480px image.
                    let chord = run * side / crop.count
                    if chords.contains(chord), background(x - run - 4), background(x + 4) {
                        centers.append((x - run / 2 - crop.lowerBound) * side / crop.count)
                    }
                    run = 0
                }
            }
        }
        guard centers.count >= 6 else { return nil }
        return centers.sorted()[centers.count / 2]
    }

    @MainActor @discardableResult
    private func visible(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let ready = element.waitForExistence(timeout: 15) && element.wait(for: \.isHittable, toEqual: true, timeout: 5)
        check(ready, "Expected visible \(element)", file: file, line: line)
        return element
    }

    @MainActor
    private func check(_ condition: Bool, _ message: @autoclosure () -> String,
                       file: StaticString = #filePath, line: UInt = #line) {
        if !condition { capture("unexpected-tablet-video", XCUIScreen.main.screenshot()) }
        XCTAssertTrue(condition, message(), file: file, line: line)
    }

    @MainActor
    private func capture(_ state: String, _ shot: XCUIScreenshot) {
        let attachment = XCTAttachment(screenshot: shot)
        let prefix = appearance == "dark" ? "dark-" : ""
        attachment.name = "WharfMedia-\(prefix)\(state)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
