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

        let videos = visible(app.buttons["media-videos"].firstMatch, "Videos on Home or in the sidebar")
        capture("home")
        videos.tap()
        captureEmptyLibrary("Videos", in: app)

        // The regular-width sidebar can switch libraries directly. On the
        // compact stack, return to Home before choosing Music.
        let music = app.buttons["media-music"].firstMatch
        if !music.exists || !music.isHittable {
            visible(app.navigationBars["Videos"].buttons.firstMatch, "Back from Videos").tap()
        }
        visible(music, "Music on Home or in the sidebar").tap()
        captureEmptyLibrary("Music", in: app)
        let device = pad ? "On My iPad" : "On My iPhone"
        openMusicFolder("Harbour Music", in: app, device: device)

        // Default filename order starts with 01 Lantern Row and 01 Mudflats.
        // Wait for the tags from both generated albums, not just file names.
        for track in ["Lantern Row, The Moorings", "Mudflats, Saltmarsh"] {
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", track)).firstMatch
            visible(row, "Tagged folder row: \(track)")
        }
        let playAll = visible(app.buttons["Play All"].firstMatch, "Music folder Play All")
        capture("music-folder")
        playAll.tap()

        // A separate live query for every attribute can outlast this recording.
        // Keep the clock, spoken identity, selection and target in one AX tree.
        typealias Reading = (seconds: Int, bounds: CGRect, cover: CGRect, pause: CGRect, tab: CGRect)
        let track = "Lantern Row, The Moorings, From \(device)"
        var observed = "none"
        @MainActor func player(_ root: any XCUIElementSnapshot, queue: Bool) -> Reading? {
            let bounds = root.frame
            var nodes: [any XCUIElementSnapshot] = []
            @MainActor func collect(_ node: any XCUIElementSnapshot) {
                let frame = node.frame
                if !frame.isEmpty, bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                    nodes.append(node)
                }
                for child in node.children { collect(child) }
            }
            collect(root)
            let buttons = nodes.filter { $0.elementType == .button && $0.isEnabled }
            let current = nodes.contains(where: { $0.label == track && $0.value as? String == "Playing" })
            // Fixed labels only: never log a hierarchy, track, filename or value.
            let flags = ["Pause Lantern Row", "Cover", "Up Next", "Edit Up Next"].map { title in
                guard let node = buttons.first(where: { $0.label == title }) else { return "-" }
                return node.isSelected ? "s" : "+"
            }.joined()
            observed = "playing=\(current) clock=\(nodes.contains { $0.label == "Playback Position" }) buttons=\(flags)"
            guard current,
                  let text = nodes.first(where: { $0.label == "Playback Position" })?.value as? String,
                  let pause = buttons.first(where: { $0.label == "Pause Lantern Row" }),
                  let cover = buttons.first(where: { $0.label == "Cover" && $0.isSelected == !queue }),
                  let tab = buttons.first(where: {
                      $0.label == "Up Next" && $0.isSelected == queue &&
                      abs(cover.frame.midY - $0.frame.midY) < 2 && cover.frame.maxX < $0.frame.midX &&
                      $0.frame.minY > pause.frame.midY
                  }) else { return nil }
            if queue {
                guard buttons.contains(where: { $0.label == "Edit Up Next" }),
                      buttons.contains(where: {
                          $0.label.contains("Mudflats") && ($0.value as? String)?.hasPrefix("1 of ") == true
                      }) else { return nil }
            } else if pad {
                guard buttons.contains(where: { $0.identifier == "media-music" && $0.isSelected }),
                      buttons.contains(where: { $0.label == "Done" }) else { return nil }
            }
            let pieces = text.components(separatedBy: " of ")
            guard pieces.count == 2 else { return nil }
            let units = pieces[0].split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            guard let first = units.first else { return nil }
            let seconds = pieces[0].contains("minute") ? 60 * first + (units.dropFirst().first ?? 0) : first
            return (seconds, bounds, cover.frame, pause.frame, tab.frame)
        }

        @MainActor func reading(queue: Bool, after previous: Int? = nil) throws -> Reading {
            let deadline = Date().addingTimeInterval(previous != nil ? 8 : (queue ? 6 : 10))
            var sample: Reading?
            repeat {
                do { sample = player(try app.snapshot(), queue: queue) }
                catch { capture("player-snapshot"); throw error }
                if let sample, sample.seconds != previous { break }
                RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.25)))
            } while Date() < deadline
            if sample == nil {
                print("WHARF_QUEUE_STATE queue=\(queue) \(observed)")
                capture(queue ? "unselected-queue" : "wrong-queue-target")
            }
            let current = try XCTUnwrap(sample, queue
                ? "One tap must select Up Next with Mudflats first and Lantern Row still playing"
                : "Expected Lantern Row playing on Cover with Up Next below the transport")
            if let previous {
                if current.seconds <= previous { capture("clock-stopped") }
                XCTAssertGreaterThan(current.seconds, previous, "The clock must advance on the same recording")
            }
            return current
        }

        let start = try reading(queue: false)
        capture("cover")
        let before = try reading(queue: false, after: start.seconds)
        let bounds = before.bounds, tab = before.tab
        print("WHARF_QUEUE_TARGET cover=\(before.cover) pause=\(before.pause) tab=\(tab) app=\(bounds)")
        // One touch from the advancing sample, in app space even on a rotated iPad.
        app.coordinate(withNormalizedOffset: CGVector(
            dx: (tab.midX - bounds.minX) / bounds.width, dy: (tab.midY - bounds.minY) / bounds.height
        )).tap()
        let onQueue = try reading(queue: true)
        capture("up-next")
        XCTAssertGreaterThanOrEqual(onQueue.seconds, before.seconds, "The tab must not restart the recording")
        let after = try reading(queue: true, after: onQueue.seconds)
        print("WHARF_QUEUE_ONE_TAP \(before.seconds) \(onQueue.seconds) \(after.seconds)")

        let cover = app.buttons["Cover"].firstMatch
        let pause = app.buttons["Pause Lantern Row"].firstMatch
        guard pause.isHittable else {
            capture("queue-pause")
            return XCTFail("Pause Lantern Row must be hittable in Up Next")
        }
        pause.tap()
        visible(app.buttons["Play Lantern Row"].firstMatch, "Paused Lantern Row")
        visible(app.buttons["Next"].firstMatch, "Next track").tap()
        // During loading the Play button is disabled. Wait until the new
        // recording is ready, then check the state again back on Cover.
        let resume = visible(app.buttons["Play Mudflats"].firstMatch, "Play Mudflats after paused Next")
        XCTAssertTrue(resume.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        visible(cover, "Return to Cover").tap()
        let paused = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ AND value == 'Paused'", "Mudflats, Saltmarsh, From \(device)")
        ).firstMatch
        XCTAssertTrue(paused.waitForExistence(timeout: 12), "Mudflats must remain paused")
        XCTAssertTrue(cover.isSelected)
        capture("next-paused")

        // iPad's detail column uses Done; a sheet uses Minimize Player.
        let minimize = app.buttons["Minimize Player"].firstMatch
        visible(pad && !minimize.exists ? app.buttons["Done"].firstMatch : minimize, "Minimize player").tap()
        let mini = visible(app.buttons["Open Now Playing"].firstMatch, "Mini player")
        XCTAssertEqual(mini.value as? String, "Mudflats, Saltmarsh, Paused")
        visible(app.buttons["Play Mudflats"].firstMatch, "Mini player stays paused after Next")
        capture("mini")
        if pad {
            visible(app.navigationBars["Harbour Music"].firstMatch, "Done returns to the same music folder")
            XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Open Now Playing'")).count, 1)
            let search = visible(app.textFields["Search This Folder"].firstMatch, "Folder search below the player")
            XCTAssertLessThanOrEqual(mini.frame.maxY, search.frame.minY)
            XCTAssertTrue(visible(music, "Music after Done").isSelected)
        }
        mini.tap()
        XCTAssertTrue(paused.waitForExistence(timeout: 12), "Reopening Now Playing must preserve the paused song")

        app.terminate()
        app.launch()
        visible(app.buttons["media-music"].firstMatch, "Music after relaunch").tap()
        let lastPlayed = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'history-music-play-'")
        ).firstMatch
        visible(lastPlayed, "Last Played button after relaunch")
        XCTAssertEqual(lastPlayed.label, "Play Lantern Row")
        let detail = try XCTUnwrap(lastPlayed.value as? String)
        XCTAssertTrue(detail.hasPrefix("Last Played, The Moorings"), "Expected title and artist of the played recording")
        capture("last-played")

        // Only start a second play after confirming that the paused skip
        // did not change history. Switch sections while audio is active.
        if pad {
            lastPlayed.tap()
            visible(pause, "Playing from Last Played")
            visible(videos, "Switch from Now Playing to Videos").tap()
            XCTAssertTrue(videos.wait(for: \.isSelected, toEqual: true, timeout: 8))
            visible(mini, "Now Playing on Videos")
            XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Open Now Playing'")).count, 1)
            visible(pause, "Pause remains available from Videos").tap()
            visible(app.buttons["Play Lantern Row"].firstMatch, "Paused from Videos")
            XCTAssertEqual(mini.value as? String, "Lantern Row, The Moorings, Paused")
            capture("sidebar-pause")
        }
    }

    // Exercise the lyrics path even if a history assertion failed. This suite
    // runs serially in default name order, after the fresh-install scenario.
    @MainActor
    func testCutVerseStyleShuffle() throws {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchEnvironment["WHARF_UI_FIXTURES"] = "1"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-lyrics.onlineConsent.v1", "disabled"]
        app.launch()
        visible(app.buttons["media-music"].firstMatch, "Music").tap()
        openMusicFolder("Player Lyrics Check", in: app, device: pad ? "On My iPad" : "On My iPhone")
        visible(app.buttons["Play All"].firstMatch, "Play the timed fixture").tap()
        visible(app.buttons["Pause Lantern Row"].firstMatch, "Pause the fixture").tap()
        visible(app.buttons["Lyrics"].firstMatch, "Lyrics").tap()
        let position = app.descendants(matching: .any)["Playback Position"].firstMatch
        let paused = try XCTUnwrap(position.value as? String)
        visible(app.buttons["nowPlaying.lyrics.karaoke"].firstMatch, "Karaoke").tap()
        visible(app.descendants(matching: .any)["nowPlaying.karaoke.options"].firstMatch, "Lyrics Options").tap()
        visible(app.descendants(matching: .any)["CutVerse XL"].firstMatch, "CutVerse XL").tap()
        let shuffle = app.buttons["nowPlaying.cutVerse.shuffle"].firstMatch
        visible(shuffle, "Shuffle styles")
        XCTAssertTrue(shuffle.wait(for: \.isEnabled, toEqual: true, timeout: 12))
        // The full deck and catalog are checked by CutVerseTests.
        var drawn = Set<String>()
        let legacyLooks: Set<String> = ["Poster", "Atlas", "Nebula", "Prism", "Ink", "Signal"]
        for _ in 0..<14 {
            shuffle.tap()
            let name = try XCTUnwrap(shuffle.value as? String)
            XCTAssertFalse(["", "Auto", "Mix", "Celestial"].contains(name))
            XCTAssertTrue(drawn.insert(name).inserted)
            XCTAssertEqual(position.value as? String, paused)
            if drawn.count >= 8 && !legacyLooks.contains(name) { break }
        }
        // The full-screen accessibility element speaks the title plus the error detail.
        let unavailable = NSPredicate(format: "label BEGINSWITH %@", "Visualizer unavailable")
        XCTAssertFalse(app.descendants(matching: .any).matching(unavailable).firstMatch.exists)
        capture("cutverse")
        visible(app.buttons["nowPlaying.cutVerse.settings"].firstMatch, "Animation controls").tap()
        let background = app.descendants(matching: .any)["nowPlaying.cutVerse.background"].firstMatch
        visible(background, "Named backgrounds").tap()
        let choice = app.buttons["Song default"].firstMatch
        visible(choice, "Use automatic background").tap()
        let prop = app.descendants(matching: .any)["nowPlaying.cutVerse.object"].firstMatch
        visible(prop, "Object variations").tap()
        visible(choice, "Use automatic object").tap()
        let typeOnly = app.switches["nowPlaying.cutVerse.typographyOnly"].firstMatch
        visible(typeOnly, "Typography only").coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        let treatment = app.descendants(matching: .any)["nowPlaying.cutVerse.treatment"].firstMatch
        visible(treatment, "Text treatment").tap()
        visible(app.buttons["Pixel"].firstMatch, "Pixel type").tap()
        XCTAssertFalse(background.exists)
        XCTAssertFalse(prop.exists)
        visible(app.buttons["Done"].firstMatch, "Return to animation").tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(visible(shuffle, "Shuffle after changing orientation").isEnabled)
        XCTAssertEqual(shuffle.value as? String, "Pixel")
        shuffle.tap()
        XCTAssertNotEqual(shuffle.value as? String, "Pixel")
        XCTAssertEqual(position.value as? String, paused)
        capture("cutverse-rotated")
        visible(app.buttons["nowPlaying.cutVerse.close"].firstMatch, "Close CutVerse").tap()
        visible(app.buttons["nowPlaying.karaoke.close"].firstMatch, "Back in Karaoke")
        XCTAssertEqual(position.value as? String, paused)
    }

    @MainActor
    func testTimedLyricsAndPausedQueue() throws {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchEnvironment["WHARF_UI_FIXTURES"] = "1"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-appearance", "light", "-lyrics.onlineConsent.v1", "disabled"]
        app.launch()
        let device = pad ? "On My iPad" : "On My iPhone"
        visible(app.buttons["media-music"].firstMatch, "Music for timed lyrics").tap()
        openMusicFolder("Player Lyrics Check", in: app, device: device)
        let track = "Lantern Row, Wharf Test Tones"
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", track)).firstMatch
        visible(row, "Timed Lantern Row in Player Lyrics Check")
        visible(app.buttons["Play All"].firstMatch, "Queue both lyrics fixtures").tap()

        let summary = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "\(track), From \(device)")
        ).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 12), "Now Playing the timed recording")
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'Playing'"), object: summary)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 8), .completed, "Timed Lantern Row did not start")
        visible(app.buttons["Pause Lantern Row"].firstMatch, "Pause timed Lantern Row").tap()
        let play = app.buttons["Play Lantern Row"].firstMatch
        visible(play, "Paused timed Lantern Row")

        // Bring the 0:35 cue into the viewport on both devices, independent of
        // how long startup took. The lyric button itself performs an exact seek.
        let position = app.descendants(matching: .any)["Playback Position"].firstMatch
        func waitForElapsed(_ seconds: Int) {
            let elapsed = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value BEGINSWITH %@", "\(seconds) seconds of "), object: position
            )
            XCTAssertEqual(XCTWaiter.wait(for: [elapsed], timeout: 8), .completed, "Expected \(seconds)s on the player clock")
        }
        for (action, seconds) in [("Restart Track", 0), ("Forward 15 Seconds", 15), ("Forward 15 Seconds", 30)] {
            visible(app.buttons[action].firstMatch, action).tap()
            waitForElapsed(seconds)
        }
        let lyrics = app.buttons["Lyrics"].firstMatch
        visible(lyrics, "Lyrics segment").tap()
        let cue = app.buttons["Blue lantern at thirty-five"].firstMatch
        visible(cue, "Timed lyric at 0:35").tap()
        XCTAssertTrue(cue.wait(for: \.isSelected, toEqual: true, timeout: 8), "Lyric seek did not finish")
        waitForElapsed(35)
        let pausedPosition = try XCTUnwrap(position.value as? String)

        func assertPaused(on segment: XCUIElement) {
            XCTAssertTrue(segment.isSelected, "Expected \(segment.label) to be selected")
            XCTAssertTrue(summary.waitForExistence(timeout: 12), track)
            XCTAssertEqual(summary.value as? String, "Paused", segment.label)
            XCTAssertTrue(visible(play, "Resume Lantern Row").isEnabled, segment.label)
            XCTAssertEqual(position.value as? String, pausedPosition, "Playback moved on \(segment.label)")
        }
        assertPaused(on: lyrics)
        capture("lyrics")

        // Exercise the real root's sheet/column handoff, not the sample player host.
        let close = app.buttons["nowPlaying.karaoke.close"].firstMatch
        let options = app.descendants(matching: .any)["nowPlaying.karaoke.options"].firstMatch
        func rotateKaraoke(landscape: Bool) {
            XCUIDevice.shared.orientation = landscape ? .landscapeLeft : .portrait
            visible(close, "Karaoke after rotation")
            XCTAssertEqual(app.frame.width > app.frame.height, landscape)
            XCTAssertTrue(visible(app.buttons["Play"].firstMatch, "Paused Karaoke").isEnabled)
            XCTAssertTrue(visible(app.buttons["Now: Blue lantern at thirty-five"].firstMatch, "Same lyric").isSelected)
            XCTAssertEqual(position.value as? String, pausedPosition)
        }
        visible(app.buttons["nowPlaying.lyrics.karaoke"].firstMatch, "Karaoke").tap()
        visible(close, "Classic Karaoke")
        rotateKaraoke(landscape: !pad)
        rotateKaraoke(landscape: pad)
        visible(options, "Lyrics Options").tap()
        visible(app.descendants(matching: .any)["Poster Pop"].firstMatch, "Poster Pop").tap()
        let changeStyle = app.buttons["nowPlaying.karaoke.changeStyle"].firstMatch
        visible(changeStyle, "Change Poster Pop style").tap()
        rotateKaraoke(landscape: !pad)
        visible(changeStyle, "Change style after rotation").tap()
        rotateKaraoke(landscape: pad)
        XCTAssertTrue(visible(changeStyle, "Poster Pop remains selected").isEnabled)
        visible(close, "Close Karaoke").tap()
        visible(lyrics, "Return to Lyrics after closing Karaoke")
        assertPaused(on: lyrics)

        let upNext = visible(app.buttons["Up Next"].firstMatch, "Up Next segment")
        upNext.tap()
        let queued = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Untitled Test Tone' AND value == '1 of 1'")
        ).firstMatch
        visible(queued, "Untitled Test Tone next after timed Lantern Row")
        assertPaused(on: upNext)
        capture("queue")

        visible(lyrics, "Return to Lyrics").tap()
        XCTAssertTrue(visible(cue, "Original timed lyric").isSelected, "The same lyric should still be current")
        assertPaused(on: lyrics)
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
    private func openMusicFolder(_ folder: String, in app: XCUIApplication, device: String) {
        visible(app.buttons["Browse Folders"].firstMatch, "Browse Folders in Music").tap()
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
        // A partly exposed last row can report hittable even when tapping
        // its center would open the parent via the fixed bottom button.
        let target = app.buttons[folder].firstMatch
        let open = app.buttons["Open in Music"].firstMatch
        if folder == "Player Lyrics Check" {
            let footer = visible(open, "Open in Music on the root directory")
            if !target.exists || !target.isHittable || target.frame.maxY >= footer.frame.minY - 4 {
                visible(app.buttons["Harbour Music"].firstMatch, "Local directory list").swipeUp()
            }
            visible(target, "Timed lyrics directory")
            capture("lyrics-picker")
            XCTAssertLessThan(target.frame.midY, footer.frame.minY, "Lyrics folder is behind Open in Music")
        }
        visible(target, "\(folder) folder").tap()
        guard app.navigationBars[folder].waitForExistence(timeout: 10) else {
            capture(folder == "Player Lyrics Check" ? "lyrics-selection" : "music-selection")
            return XCTFail("Selected \(folder)")
        }
        visible(open, "Open in Music").tap()
    }

    @MainActor @discardableResult
    private func visible(_ element: XCUIElement, _ description: String,
                         file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let ready = element.waitForExistence(timeout: 12) && element.wait(for: \.isHittable, toEqual: true, timeout: 4)
        if !ready { capture(name.contains("testTimedLyrics") ? "unexpected-lyrics" : "unexpected-navigation") }
        XCTAssertTrue(ready, "Expected visible \(description)", file: file, line: line)
        return element
    }

    @MainActor
    private func capture(_ state: String) {
        // No Share probe or picker failure may produce a toolbar attachment.
        if name.contains("testTabletToolbar") {
            guard name.contains("testTabletToolbarMore"),
                  ["tablet-header", "more-top", "more-bottom", "more-center", "tablet-dismissed"].contains(state)
            else { return }
        }
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "WharfMedia-\(state)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

extension MediaNavigationTests {
    private var musicCacheNote: String {
        "Wharf can cache music you stream from WebDAV servers. If the copy is incomplete, Wharf may fetch the current track once more over Wi-Fi. It skips this extra transfer on cellular and in Low Data Mode."
    }

    /// No cache or preference override. The second launch must read the same installation.
    @MainActor
    private func openCacheSettings(size: UIContentSizeCategory) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["WHARF_SAMPLE_HOME"] = "empty"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-appearance", "light",
                               "-UIPreferredContentSizeCategoryName", size.rawValue]
        launchAndOpenSettings(app)
        return app
    }

    @MainActor
    private func launchAndOpenSettings(_ app: XCUIApplication) {
        app.launch()
        let gear = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'settings' OR label == 'Settings'")
        ).firstMatch
        XCTAssertTrue(gear.waitForExistence(timeout: 12), "Settings control on Home")
        gear.tap()
    }

    @MainActor
    func testCachePlayedMusicStorage() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        let app = openCacheSettings(size: .large)
        defer { app.terminate() }
        let elements = app.descendants(matching: .any)
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10))

        let screen = app.frame
        let top = done.frame.maxY + 18
        let bottom = screen.maxY - 44
        let height = bottom - top
        let viewport = CGRect(x: screen.minX, y: top, width: screen.width, height: height)
        let picker = elements["cache-played-music"].firstMatch
        let note = app.staticTexts[musicCacheNote].firstMatch
        let usage = elements["music-cache-usage"].firstMatch
        let manage = elements["manage-cached-music"].firstMatch
        let header = app.staticTexts["Music Cache"].firstMatch

        // Measure the new position after each drag. A fast swipe can go past
        // the target, so correct in either direction before taking a picture.
        @MainActor func scroll(_ amount: CGFloat) {
            let distance = max(-height * 0.65, min(amount, height * 0.65))
            let point = CGVector(dx: screen.midX, dy: amount > 0 ? bottom - 20 : top + 20)
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(point)
            let end = start.withOffset(CGVector(dx: 0, dy: -distance))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
        }
        for _ in 0..<10 {
            guard picker.exists, !picker.frame.isEmpty else { scroll(height / 2); continue }
            let offset = picker.frame.minY - top
            if offset >= 0 && offset <= 230 { break }
            let heading = header.exists ? header.frame.height : 52
            scroll(offset - min(96, max(56, heading + 20)))
        }
        // These controls are the subject. The Storage heading precedes the
        // entire thumbnails section and need not fit on the same screen.
        guard done.isHittable, picker.exists, viewport.intersects(picker.frame) else {
            return XCTFail("Music Cache picker not in view")
        }
        capture("storage-normal")
        continueAfterFailure = true
        XCTAssertTrue(picker.isEnabled && picker.isHittable)
        XCTAssertEqual(picker.label, "Cache Played Music")
        XCTAssertFalse((picker.value as? String ?? "").isEmpty, "The cache limit must be announced")
        XCTAssertGreaterThanOrEqual(picker.frame.minY, top)
        XCTAssertLessThanOrEqual(picker.frame.maxY, bottom)
        XCTAssertTrue(note.exists, "The complete note must be a separate accessibility element")
        if note.exists {
            XCTAssertGreaterThanOrEqual(note.frame.minY, picker.frame.maxY)
            XCTAssertLessThan(note.frame.minY, bottom)
        }
        XCTAssertTrue(usage.exists && usage.label.hasSuffix(" used"))
        if note.exists { XCTAssertGreaterThanOrEqual(usage.frame.minY, note.frame.maxY) }
        XCTAssertGreaterThanOrEqual(usage.frame.minY, top)
        XCTAssertLessThanOrEqual(usage.frame.maxY, bottom)
        XCTAssertTrue(manage.isEnabled && manage.isHittable)
        XCTAssertEqual(manage.label, "Cached Music")
        XCTAssertGreaterThanOrEqual(manage.frame.minY, usage.frame.maxY)
        XCTAssertLessThanOrEqual(manage.frame.maxY, bottom)
    }

    @MainActor
    func testMusicCacheLargestText() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        let app = openCacheSettings(size: .accessibilityExtraExtraExtraLarge)
        defer { app.terminate() }
        let elements = app.descendants(matching: .any)
        let sheet = elements.matching(NSPredicate(format:
            "identifier == 'settings-sheet' OR identifier == 'appearance-light' OR label IN %@",
            ["Appearance", "Look Up Lyrics Online", "Done"] as NSArray
        )).firstMatch
        guard sheet.waitForExistence(timeout: 10) else {
            return XCTFail("AX5 Settings sheet did not open")
        }

        let screen = app.frame
        let bar = app.navigationBars["Settings"].firstMatch
        let done = app.buttons["Done"].firstMatch
        let toolbarBottom = bar.exists ? bar.frame.maxY : (done.exists ? done.frame.maxY : screen.minY + 112)
        let top = toolbarBottom + 12, bottom = screen.maxY - 44
        let viewport = CGRect(x: screen.minX, y: top, width: screen.width, height: bottom - top)
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: screen.width / 2, dy: bottom - screen.minY - 20)
        )

        // SwiftUI can expose the Menu as a labelled button without forwarding its identifier.
        // Query live controls only for hit testing; their availability never gates a picture.
        @MainActor func control(_ label: String, id: String) -> XCUIElement {
            let button = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
            if button.exists { return button }
            return elements.matching(NSPredicate(format: "identifier == %@ OR label == %@", id, label)).firstMatch
        }

        enum Anchor: Hashable { case heading, picker, note, usage, link }
        let copy = musicCacheNote
        var previous: [Anchor: CGRect] = [:]
        var captures = 0
        var reachedThumbnails = false, reachedAbout = false
        var pickerInView = false, pickerHit = false, pickerValue = false
        var opened = false, dismissed = false, unchanged = false
        @MainActor func fourGB(_ picker: XCUIElement) -> Bool {
            guard let value = picker.value as? String else { return false }
            let normalized = value.lowercased().filter { !$0.isWhitespace }
            return normalized == "4gb" || normalized == "4gigabytes"
        }
        let one = elements.matching(NSPredicate(format: "label MATCHES %@", #"1\s*GB"#)).firstMatch
        let eight = elements.matching(NSPredicate(format: "label MATCHES %@", #"8\s*GB"#)).firstMatch
        let off = elements.matching(NSPredicate(format: "label == 'Off'")).firstMatch
        var noteHeight: CGFloat = 0, covered: CGFloat = 0
        var usageInView = false, linkInView = false, linkHit = false, empty = false

        for step in 0...16 {
            // Read positions together, including partial rows. Offscreen elements can exist
            // throughout the scroll, so only intersecting frames qualify for an attachment.
            guard let root = try? app.snapshot() else {
                return XCTFail("AX5 Settings snapshot unavailable")
            }
            var visible: [Anchor: CGRect] = [:]
            var exactNote = false, usageAnnounced = false
            @MainActor func visit(_ node: any XCUIElementSnapshot) {
                let frame = node.frame
                if !frame.isEmpty, viewport.intersects(frame) {
                    let label = node.label, id = node.identifier
                    if id == "clear-thumbnails" || label == "Clear Thumbnails" { reachedThumbnails = true }
                    if id == "open-source-licences" || label == "About" { reachedAbout = true }
                    if label == "Music Cache" { visible[.heading] = frame }
                    if id == "cache-played-music" || label.hasPrefix("Cache Played Music") {
                        if visible[.picker] == nil || node.elementType == .button { visible[.picker] = frame }
                    }
                    if label.hasPrefix("Wharf can cache music") {
                        visible[.note] = frame
                        exactNote = label == copy && node.elementType == .staticText
                    }
                    if id == "music-cache-usage" || (label.contains(" of ") && label.hasSuffix(" used")) {
                        visible[.usage] = frame
                        usageAnnounced = label.hasSuffix(" used")
                        let amount = label.lowercased().filter { !$0.isWhitespace }
                        empty = amount == "0bytesof4gigabytesused" || amount == "0bytesof4gbused"
                    }
                    if id == "manage-cached-music" || label == "Cached Music" { visible[.link] = frame }
                }
                for child in node.children { visit(child) }
            }
            visit(root)

            if !visible.isEmpty, visible != previous {
                captures += 1
                capture("storage-ax5-\(captures)")
                previous = visible

                if !pickerHit, let frame = visible[.picker], viewport.contains(frame) {
                    pickerInView = true
                    let picker = control("Cache Played Music", id: "cache-played-music")
                    if picker.exists, picker.elementType != .staticText, picker.label == "Cache Played Music",
                       picker.isEnabled, picker.isHittable {
                        pickerHit = true
                        pickerValue = fourGB(picker)
                        // Use a real tap, not a programmatic selection. Require both
                        // alternative amounts to distinguish the menu from its label.
                        picker.tap()
                        opened = one.waitForExistence(timeout: 6) && eight.exists && off.exists
                        let outside = elements["Dismiss context menu"].firstMatch
                        if opened || outside.exists { capture("storage-ax5-picker") }
                        if outside.exists && outside.isHittable {
                            outside.tap()
                        } else if opened {
                            app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.15)).tap()
                        }
                        dismissed = opened && one.waitForNonExistence(timeout: 6) && !eight.exists
                        if dismissed, picker.waitForExistence(timeout: 5) {
                            unchanged = picker.label == "Cache Played Music" && fourGB(picker)
                        }
                    }
                }
                if let frame = visible[.note], exactNote {
                    // Track the continuous range covered from the first line of the exact note.
                    // The AX5 paragraph itself may be taller than the available viewport.
                    noteHeight = max(noteHeight, frame.height)
                    let slice = viewport.intersection(frame)
                    if slice.minY - frame.minY <= covered + 1 {
                        covered = max(covered, slice.maxY - frame.minY)
                    }
                }
                if let frame = visible[.usage], viewport.contains(frame), usageAnnounced { usageInView = true }
                if let frame = visible[.link], viewport.contains(frame) {
                    linkInView = true
                    let link = control("Cached Music", id: "manage-cached-music")
                    linkHit = link.exists && (link.elementType == .button || link.elementType == .link) &&
                        link.label == "Cached Music" && link.isEnabled && link.isHittable
                    break
                }
            }
            if captures == 6 || step == 16 || (reachedAbout && visible.isEmpty) { break }

            // The first pass put the bottom of the picker below the safe area.
            // Re-measure after a short drag starting above the picker, before a
            // full gesture can carry it past the navigation bar.
            if !pickerInView, let frame = visible[.picker], frame.maxY > bottom {
                let lift = max(106, min(150, frame.maxY - bottom + 96))
                let origin = app.coordinate(withNormalizedOffset: .zero).withOffset(
                    CGVector(dx: screen.width / 2, dy: max(top + 180, frame.minY - 30) - screen.minY)
                )
                origin.press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: 0, dy: -lift)),
                             withVelocity: .slow, thenHoldForDuration: 0.45)
                continue
            }
            // Preserve overlap through the full note, usage and disclosure row.
            var distance = viewport.height * (visible.isEmpty ? 0.62 : 0.48)
            if let first = visible[.heading] ?? visible[.picker], first.minY > top + viewport.height * 0.35 {
                distance = min(distance, first.minY - top - 16)
            } else if let link = visible[.link], link.maxY > bottom {
                distance = min(distance, link.maxY - bottom + 50)
            }
            let end = start.withOffset(CGVector(dx: 0, dy: -distance))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.4)
        }

        guard captures > 0 else {
            if reachedAbout { return XCTFail("Reached About without a visible Music Cache subject") }
            if reachedThumbnails { return XCTFail("Reached thumbnails but not Music Cache") }
            return XCTFail("Did not reach thumbnails or Music Cache in AX5 Settings")
        }
        continueAfterFailure = true
        XCTAssertTrue(pickerInView, "Cache Played Music row fully visible")
        XCTAssertTrue(pickerHit, "Cache Played Music control enabled and hittable")
        XCTAssertTrue(pickerValue, "Cache Played Music exposes 4 GB")
        XCTAssertTrue(opened, "One tap opened the limit menu")
        XCTAssertTrue(dismissed, "Dismissed the menu without selecting another limit")
        XCTAssertTrue(unchanged, "The same picker still exposes 4 GB")
        XCTAssertTrue(noteHeight > 0, "Exact note is a separate text element")
        XCTAssertTrue(noteHeight > 160, "Expected accessibility-sized wrapping")
        XCTAssertTrue(covered >= noteHeight - 1, "Overlapping captures must cover the whole note")
        XCTAssertTrue(usageInView, "Complete cache usage line announcing space used")
        XCTAssertTrue(linkInView, "Cached Music link fully visible")
        XCTAssertTrue(linkHit, "Cached Music link enabled and hittable")

        // Do not select Off on a populated or unmeasurable cache. Never accept a clear prompt.
        let clear = elements.matching(NSPredicate(format:
            "identifier == 'clear-music-cache' OR label IN %@",
            ["Clear Music Cache", "Clearing cached music…", "Couldn’t Load Cached Music"] as NSArray
        )).firstMatch
        guard empty, usageInView, linkHit, !clear.exists else { return XCTFail("Expected 0 bytes of 4 GB") }
        guard dismissed, unchanged else { return XCTFail("Expected original limit after dismissal") }
        let picker = control("Cache Played Music", id: "cache-played-music")
        guard position(picker, in: app, viewport: viewport, above: true), fourGB(picker) else {
            return XCTFail("Return to the 4 GB limit")
        }
        picker.tap()
        guard one.waitForExistence(timeout: 6), eight.exists, off.exists, off.isHittable else {
            return XCTFail("Off action in the open menu")
        }
        off.tap()
        guard one.waitForNonExistence(timeout: 6), !eight.exists, !app.alerts.firstMatch.exists else {
            return XCTFail("No confirmation expected for an empty cache")
        }
        verifyOff(in: app, viewport: viewport, name: "storage-ax5-off")
        app.terminate()
        guard app.wait(for: .notRunning, timeout: 8) else { return XCTFail("Wharf did not terminate") }
        launchAndOpenSettings(app)
        verifyOff(in: app, viewport: viewport, name: "storage-ax5-reopened")
    }

    /// Move both ways. A button may exist offscreen, so measure it again after each drag.
    @MainActor
    private func position(_ row: XCUIElement, in app: XCUIApplication, viewport: CGRect,
                          above: Bool = false, readOnly: Bool = false) -> Bool {
        let root = app.coordinate(withNormalizedOffset: .zero)
        for _ in 0..<16 {
            let frame = row.exists ? row.frame : .zero
            if !frame.isEmpty, viewport.contains(frame), readOnly || row.isHittable { return true }
            let limit = viewport.height * 0.55
            let offset = frame.isEmpty ? (above ? -limit : limit) : frame.midY - viewport.midY
            let distance = min(limit, max(-limit, offset))
            let y = distance > 0 ? viewport.maxY - 24 : viewport.minY + 48
            let from = root.withOffset(CGVector(dx: viewport.midX, dy: y))
            let to = from.withOffset(CGVector(dx: 0, dy: -distance))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.4)
        }
        return false
    }

    @MainActor
    private func verifyOff(in app: XCUIApplication, viewport: CGRect, name: String) {
        let elements = app.descendants(matching: .any)
        let sheet = elements.matching(NSPredicate(format: "identifier == 'settings-sheet' OR label IN %@",
                                                 ["Appearance", "Look Up Lyrics Online", "Done"] as NSArray)).firstMatch
        guard sheet.waitForExistence(timeout: 10) else { return XCTFail("Settings did not open") }
        let picker = elements.matching(NSPredicate(format:
            "identifier == 'cache-played-music' OR label == 'Cache Played Music'"
        )).firstMatch
        guard position(picker, in: app, viewport: viewport) else { return XCTFail("Off picker not in view") }
        capture(name)
        XCTAssertEqual(picker.label, "Cache Played Music")
        XCTAssertTrue(picker.isEnabled && picker.isHittable)
        XCTAssertEqual(picker.value as? String, "Off")
        let used = elements.matching(NSPredicate(format:
            "identifier == 'music-cache-usage' OR label MATCHES %@", #"0\s*bytes used"#
        )).firstMatch
        guard position(used, in: app, viewport: viewport, readOnly: true) else { return XCTFail("Off usage not in view") }
        XCTAssertEqual(used.label.filter { !$0.isWhitespace }, "0bytesused")
        XCTAssertFalse(elements.matching(NSPredicate(format:
            "identifier == 'manage-cached-music' OR label == 'Cached Music'"
        )).firstMatch.exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        capture(name + "-usage")
    }
}

extension MediaNavigationTests {
    @MainActor
    func testTabletFolderAndSidebar() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "iPad only")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }

        let app = XCUIApplication()
        app.launchEnvironment["WHARF_UI_FIXTURES"] = "1"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-appearance", "light", "-lyrics.onlineConsent.v1", "disabled"]
        app.launch()
        visible(app.buttons["sidebar-home"].firstMatch, "iPad sidebar")
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(window.width, window.height, "Expected landscape iPad")

        let music = app.buttons["media-music"].firstMatch
        visible(music, "Music in the sidebar").tap()
        // Browse Folders works from both the empty library and the history toolbar.
        openMusicFolder("Harbour Music", in: app, device: "On My iPad")
        let folder = app.navigationBars["Harbour Music"].firstMatch
        let options = folder.descendants(matching: .any)["Folder Options"].firstMatch
        visible(options, "Harbour Music folder")
        let track = "Lantern Row, The Moorings"
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", track)).firstMatch
        visible(row, "Tagged Lantern Row in Harbour Music")
        visible(app.buttons["Play All"].firstMatch, "Play All in Harbour Music").tap()

        func assertPlaying() throws {
            let playing = app.descendants(matching: .any).matching(NSPredicate(
                format: "label == %@ AND value == 'Playing'", "\(track), From On My iPad"
            )).firstMatch
            XCTAssertTrue(playing.waitForExistence(timeout: 12), "Playing Lantern Row from Harbour Music")
            let position = app.descendants(matching: .any)["Playback Position"].firstMatch
            XCTAssertTrue(position.waitForExistence(timeout: 8))
            let start = try XCTUnwrap(position.value as? String)
            let limit = Date().addingTimeInterval(8)
            var current = start
            while current == start && Date() < limit {
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
                current = try XCTUnwrap(position.value as? String)
            }
            XCTAssertNotEqual(current, start, "Lantern Row did not advance")
            XCTAssertTrue(playing.exists)
        }

        let minis = app.buttons.matching(NSPredicate(format: "label == 'Open Now Playing'"))
        func playingMini() -> XCUIElement {
            let mini = visible(minis.firstMatch, "Mini player title button")
            XCTAssertEqual(minis.count, 1)
            XCTAssertEqual(mini.value as? String, "\(track), Playing")
            return mini
        }

        try assertPlaying()
        visible(app.buttons["Done"].firstMatch, "Done in the player detail pane").tap()
        visible(options, "Done returns to Harbour Music")
        XCTAssertTrue(visible(music, "Music after Done").isSelected)
        let folderMini = playingMini()
        let search = visible(app.textFields["Search This Folder"].firstMatch, "Folder search")
        XCTAssertLessThanOrEqual(folderMini.frame.maxY, search.frame.minY)
        capture("tablet-mini")

        folderMini.tap()
        try assertPlaying()
        let videos = visible(app.buttons["media-videos"].firstMatch, "Videos beside Now Playing")
        videos.tap()
        XCTAssertTrue(videos.wait(for: \.isSelected, toEqual: true, timeout: 8))
        XCTAssertTrue(app.navigationBars["Videos"].firstMatch.waitForExistence(timeout: 8))
        let videosMini = playingMini()
        visible(app.buttons["Pause Lantern Row"].firstMatch, "Pause from Videos").tap()
        visible(app.buttons["Play Lantern Row"].firstMatch, "Resume from Videos")
        XCTAssertEqual(videosMini.value as? String, "\(track), Paused")
        capture("tablet-paused")
    }
}

extension MediaNavigationTests {
    private enum ToolbarAction { case share, more }
    private enum ToolbarEdge { case top, bottom, center }

    @MainActor
    func testTabletToolbarMoreCenter() throws {
        try checkTabletToolbar(.more, edge: .center)
    }

    @MainActor
    func testTabletToolbarShareCenter() throws {
        try checkTabletToolbar(.share, edge: .center)
    }

    @MainActor
    func testTabletToolbarShareTop() throws {
        try checkTabletToolbar(.share, edge: .top)
    }

    @MainActor
    func testTabletToolbarShareBottom() throws {
        try checkTabletToolbar(.share, edge: .bottom)
    }

    @MainActor
    func testTabletToolbarMoreTop() throws {
        try checkTabletToolbar(.more, edge: .top)
    }

    @MainActor
    func testTabletToolbarMoreBottom() throws {
        try checkTabletToolbar(.more, edge: .bottom)
    }

    /// Read the player, its native bar and all three button frames in one AX pass.
    /// The sidebar has its own navigation bar. Never use its controls as player targets.
    @MainActor
    private struct ToolbarPlayer {
        let bounds, bar, done, share, options, queueTab: CGRect
        let position: String

        init?(_ root: any XCUIElementSnapshot) {
            let screen = root.frame
            var bars: [CGRect] = []
            var buttons: [String: [CGRect]] = [:]
            var paused = false, cover = false
            var clock: String?, queue: CGRect?
            @MainActor func visit(_ node: any XCUIElementSnapshot, inBar: Bool) {
                let frame = node.frame
                let visible = !frame.isEmpty && screen.contains(CGPoint(x: frame.midX, y: frame.midY))
                let playerBar = visible && node.elementType == .navigationBar &&
                    (node.identifier == "Now Playing" || node.label == "Now Playing")
                if playerBar { bars.append(frame) }
                if visible {
                    if node.label == "Lantern Row, The Moorings, From On My iPad", node.value as? String == "Paused" {
                        paused = true
                    }
                    if node.label == "Playback Position" { clock = node.value as? String }
                    if node.elementType == .button, node.isEnabled {
                        if inBar { buttons[node.label, default: []].append(frame) }
                        if node.label == "Cover", node.isSelected { cover = true }
                        if node.label == "Up Next", !node.isSelected { queue = frame }
                    }
                }
                for child in node.children { visit(child, inBar: inBar || playerBar) }
            }
            visit(root, inBar: false)
            guard paused, cover, let clock, !clock.isEmpty, let queue,
                  bars.count == 1, let bar = bars.first,
                  let done = buttons["Done"], done.count == 1,
                  let share = buttons["Share"], share.count == 1,
                  let options = buttons["Player Options"], options.count == 1 else { return nil }
            bounds = screen
            self.bar = bar
            self.done = done[0]
            self.share = share[0]
            self.options = options[0]
            queueTab = queue
            position = clock
        }
    }

    /// One launch and one toolbar touch. Only More center follows an action into Get Info.
    @MainActor
    private func checkTabletToolbar(_ action: ToolbarAction, edge: ToolbarEdge) throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "iPad only")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchEnvironment["WHARF_UI_FIXTURES"] = "1"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-appearance", "light", "-lyrics.onlineConsent.v1", "disabled"]
        app.launch()
        visible(app.buttons["media-music"].firstMatch, "Music on iPad").tap()
        openMusicFolder("Harbour Music", in: app, device: "On My iPad")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Lantern Row, The Moorings'")).firstMatch
        let play = visible(app.buttons["Play All"].firstMatch, "Play All in Harbour Music")
        XCTAssertTrue(row.waitForExistence(timeout: 12), "Tagged Lantern Row in Harbour Music")
        let pause = app.buttons["Pause Lantern Row"].firstMatch
        let resume = app.buttons["Play Lantern Row"].firstMatch
        play.tap()
        // While the recording is advancing, make only one readiness check before pausing.
        XCTAssertTrue(pause.wait(for: \.isHittable, toEqual: true, timeout: 12), "Pause Lantern Row")
        pause.tap()
        XCTAssertTrue(resume.wait(for: \.isHittable, toEqual: true, timeout: 12), "Paused on Lantern Row")

        let all = app.descendants(matching: .any)
        let activity = NSPredicate(format:
            "identifier == 'ActivityListView' OR identifier BEGINSWITH 'com.apple.UIKit.activity.' OR label == 'Save to Files'"
        )
        let filename = NSPredicate(format: "label IN %@", ["01 Lantern Row", "01 Lantern Row.m4a"])
        let sharing = NSCompoundPredicate(orPredicateWithSubpredicates: [activity, filename])
        let copyLabels = ["Copy To…", "Copy To...", "Copy To"]
        let menu = NSPredicate(format: "label IN %@", ["Get Info", "Close Player"] + copyLabels)
        let eitherSurface = all.matching(NSCompoundPredicate(orPredicateWithSubpredicates: [menu, sharing])).firstMatch
        let bar = app.navigationBars["Now Playing"].firstMatch
        // Hittability isn't part of XCUIElementSnapshot. Check it once per control while paused.
        XCTAssertTrue(bar.buttons["Done"].firstMatch.isHittable, "Done in the native toolbar")
        XCTAssertTrue(bar.buttons["Share"].firstMatch.isHittable, "Share in the native toolbar")
        XCTAssertTrue(bar.buttons["Player Options"].firstMatch.isHittable, "Player Options in the native toolbar")
        guard !eitherSurface.exists else { return XCTFail("Expected only the paused player before tapping") }
        let initial = try app.snapshot()
        let player = try XCTUnwrap(ToolbarPlayer(initial),
            "Expected paused Lantern Row on Cover and one Now Playing bar with independent Done, Share and Player Options")
        let bounds = player.bounds, left = player.done, first = player.share, second = player.options
        XCTAssertLessThanOrEqual(abs(first.midY - left.midY), 2)
        XCTAssertLessThanOrEqual(abs(second.midY - left.midY), 2)
        XCTAssertGreaterThanOrEqual(second.midX - first.midX, 44)

        // Native AX frames can be only 36 pt tall. Never clamp the ±21 pt probes to that frame.
        let target = action == .share ? first : second
        let offset: CGFloat = edge == .center ? 0 : (edge == .top ? -21 : 21)
        let point = CGPoint(x: target.midX, y: target.midY + offset)
        print("WHARF_TABLET_BAR action=\(action) edge=\(edge) done=\(left) share=\(first) options=\(second) point=\(point) bar=\(player.bar) app=\(bounds)")
        guard bounds.width > bounds.height, !target.isEmpty, bounds.contains(point) else {
            return XCTFail("Expected an on-screen landscape toolbar target")
        }
        let moreCenter = action == .more && edge == .center
        if moreCenter { capture("tablet-header") }
        app.coordinate(withNormalizedOffset: CGVector(
            dx: (point.x - bounds.minX) / bounds.width, dy: (point.y - bounds.minY) / bounds.height
        )).tap()

        // Don't dump an AX hierarchy or attach an image on an unexpected surface.
        let info = all.matching(NSPredicate(format: "label == 'Get Info'")).firstMatch
        let opened: Bool
        switch action {
        case .more:
            let showedInfo = info.wait(for: \.isHittable, toEqual: true, timeout: 8)
            let close = all["Close Player"].firstMatch.isHittable
            let copy = all.matching(NSPredicate(format: "label IN %@", copyLabels)).firstMatch.isHittable
            // The permanent Up Next segment below the transport is not a menu action.
            let next = all.matching(NSPredicate(format: "label == 'Up Next'")).allElementsBoundByIndex.contains {
                !$0.frame.intersects(player.queueTab) && $0.isHittable
            }
            print("WHARF_TABLET_MENU edge=\(edge) info=\(showedInfo) close=\(close) copy=\(copy) next=\(next)")
            opened = showedInfo && close && copy && next && !all.matching(sharing).firstMatch.exists
        case .share:
            let sheetOpened = all.matching(activity).firstMatch.waitForExistence(timeout: 12)
            let filenameVisible = all.matching(filename).firstMatch.waitForExistence(timeout: 4)
            print("WHARF_TABLET_SHARE edge=\(edge) sheet=\(sheetOpened) filename=\(filenameVisible)")
            opened = sheetOpened && filenameVisible && !all.matching(menu).firstMatch.exists
        }
        guard opened else {
            app.terminate()
            return XCTFail("One \(edge) tap must open only the \(action) surface")
        }
        if action == .more { capture("more-\(edge)") }

        if moreCenter {
            info.tap()
            let infoBar = app.navigationBars["Get Info"].firstMatch
            let done = infoBar.buttons["Done"].firstMatch
            guard done.wait(for: \.isHittable, toEqual: true, timeout: 8) else {
                app.terminate()
                return XCTFail("Get Info must open the file details sheet")
            }
            // LabeledContent can expose a combined label or a label/value pair.
            for (key, value) in [("Name", "01 Lantern Row.m4a"), ("Location", "On My iPad")] {
                let field = NSPredicate(format: "label == %@ OR (label == %@ AND value == %@)", "\(key), \(value)", key, value)
                guard all.matching(field).firstMatch.exists else {
                    app.terminate()
                    return XCTFail("Get Info must show the local recording's exact \(key)")
                }
            }
            done.tap()
            guard infoBar.waitForNonExistence(timeout: 8) else {
                app.terminate()
                return XCTFail("Done must dismiss Get Info")
            }
        } else {
            // Blank lower sidebar, outside both the trailing popover and the centered system sheet.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.8)).tap()
        }
        guard eitherSurface.waitForNonExistence(timeout: 8), resume.isHittable else {
            app.terminate()
            return XCTFail("Dismissing \(action) must return to paused Lantern Row")
        }
        let final = try app.snapshot()
        let restored = try XCTUnwrap(ToolbarPlayer(final), "Lantern Row must still be paused on Cover")
        XCTAssertTrue(restored.position == player.position, "Dismissing \(action) must not move the playback clock")
        if moreCenter { capture("tablet-dismissed") }
        app.terminate()
        print("WHARF_TABLET_BAR_HIT action=\(action) edge=\(edge)")
    }
}
