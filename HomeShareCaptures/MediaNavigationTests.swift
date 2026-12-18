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

        let pause = visible(app.buttons["Pause Lantern Row"].firstMatch, "Playing Lantern Row")
        if pad {
            XCTAssertTrue(visible(music, "Music beside Now Playing").isSelected)
            visible(app.buttons["Done"].firstMatch, "Minimize from the iPad detail pane")
        }
        let cover = app.buttons["Cover"].firstMatch
        XCTAssertTrue(visible(cover, "Cover segment").isSelected)
        // Pause can also appear while buffering. Require the actual media clock
        // to advance, without depending on the system's duration formatting.
        let position = app.descendants(matching: .any)["Playback Position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Player position")
        func secondsPlayed() throws -> Int {
            let text = try XCTUnwrap(position.value as? String)
            let pieces = text.components(separatedBy: " of ")
            XCTAssertEqual(pieces.count, 2)
            let units = pieces[0].split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            let first = try XCTUnwrap(units.first)
            return pieces[0].contains("minute") ? 60 * first + (units.dropFirst().first ?? 0) : first
        }
        // Compare real clock readings. An XCTest predicate can remain queued
        // on a busy runner even after a value has changed. Keep the 8s bound.
        func subsequentReading(after previous: Int) throws -> Int {
            let deadline = Date().addingTimeInterval(8)
            var current = try secondsPlayed()
            while current == previous && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
                current = try secondsPlayed()
            }
            if current <= previous { capture("clock-stopped") }
            XCTAssertGreaterThan(current, previous, "The player clock must advance on the same recording")
            return current
        }
        let start = try secondsPlayed()
        capture("cover")
        // Read all bounds in the same app coordinate space. screenPoint may
        // instead be in the physical display's portrait space on a rotated pad.
        let upNext = visible(app.buttons["Up Next"].firstMatch, "Up Next segment")
        // The current-track summary is spoken text, not a button. Match both
        // the exact identity and state. Only actions need a touch point.
        let playing = app.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ AND value == 'Playing'", "Lantern Row, The Moorings, From \(device)"
        )).firstMatch
        XCTAssertTrue(playing.waitForExistence(timeout: 12), "Playing Lantern Row before the tab tap")
        let before = try subsequentReading(after: start)
        let coverFrame = cover.frame
        let pauseFrame = pause.frame
        let bounds = app.frame
        let tab = upNext.frame
        let center = CGPoint(x: tab.midX, y: tab.midY)
        print("WHARF_QUEUE_TARGET cover=\(coverFrame) pause=\(pauseFrame) tab=\(tab) app=\(bounds)")
        guard cover.isSelected, !tab.isEmpty, bounds.contains(center),
              abs(coverFrame.midY - center.y) < 2, coverFrame.maxX < center.x,
              tab.minY > pauseFrame.midY, upNext.isHittable else {
            capture("wrong-queue-target")
            return XCTFail("Up Next must be the visible segment below the playing controls")
        }
        // Exactly one native touch, anchored at the current segment's center.
        upNext.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        guard upNext.wait(for: \.isSelected, toEqual: true, timeout: 6) else {
            capture("unselected-queue")
            return XCTFail("One tap on Up Next while playing must select the queue")
        }
        visible(app.buttons["Edit Up Next"].firstMatch, "Nonempty queue")
        let firstQueued = app.buttons.matching(
            NSPredicate(format: "label CONTAINS 'Mudflats' AND value BEGINSWITH '1 of '")
        ).firstMatch
        visible(firstQueued, "Mudflats first in Up Next")
        XCTAssertTrue(upNext.isSelected)
        capture("up-next")
        XCTAssertTrue(playing.waitForExistence(timeout: 12), "The same recording is playing in Up Next")
        let onQueue = try secondsPlayed()
        XCTAssertGreaterThanOrEqual(onQueue, before, "The tab must not restart the recording")
        let after = try subsequentReading(after: onQueue)
        XCTAssertTrue(playing.exists)
        print("WHARF_QUEUE_ONE_TAP \(before) \(onQueue) \(after)")

        visible(pause, "Pause Lantern Row in Up Next").tap()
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
    func testTimedLyricsAndPausedQueue() throws {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        defer { if pad { XCUIDevice.shared.orientation = .portrait } }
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
        // The toolbar probes reuse picker helpers, but never capture their failure screens.
        if name.contains("testTabletToolbar"), state != "tablet-header" { return }
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "WharfMedia-\(state)"
        attachment.lifetime = .keepAlways
        add(attachment)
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
    private enum ToolbarEdge { case top, bottom }

    @MainActor
    func testTabletToolbarShareTop() throws {
        try checkTabletToolbar(.share, edge: .top, captureHeader: true)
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

    /// Each probe launches independently. Never dismiss or select anything on the resulting surface.
    @MainActor
    private func checkTabletToolbar(_ action: ToolbarAction, edge: ToolbarEdge, captureHeader: Bool = false) throws {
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
        let track = "Lantern Row, The Moorings"
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", track)).firstMatch
        visible(row, "Tagged Lantern Row in Harbour Music")
        visible(app.buttons["Play All"].firstMatch, "Play All in Harbour Music").tap()
        visible(app.buttons["Pause Lantern Row"].firstMatch, "Pause before toolbar check").tap()
        visible(app.buttons["Play Lantern Row"].firstMatch, "Paused on Lantern Row")
        let paused = app.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ AND value == 'Paused'", "\(track), From On My iPad"
        )).firstMatch
        XCTAssertTrue(paused.waitForExistence(timeout: 12), "Paused local fixture")

        let bar = app.navigationBars["Now Playing"].firstMatch
        let done = visible(bar.buttons["Done"].firstMatch, "Done in the native toolbar")
        let share = visible(bar.buttons["Share"].firstMatch, "Share in the native toolbar")
        let more = visible(bar.descendants(matching: .any)["Player Options"].firstMatch, "Player Options in the native toolbar")
        let info = app.buttons["Get Info"].firstMatch
        let shared = app.descendants(matching: .any).matching(NSPredicate(
            format: "label IN %@", ["01 Lantern Row", "01 Lantern Row.m4a"]
        )).firstMatch
        // Require new system activity UI as well as the exact filename, not the player's Share button.
        let activity = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'ActivityListView' OR identifier BEGINSWITH 'com.apple.UIKit.activity.' OR label == 'Save to Files'"
        )).firstMatch
        guard !info.exists, !shared.exists, !activity.exists else {
            return XCTFail("Expected only the paused player before tapping")
        }
        if captureHeader { capture("tablet-header") }

        let left = done.frame, first = share.frame, second = more.frame
        XCTAssertLessThanOrEqual(abs(first.midY - left.midY), 2)
        XCTAssertLessThanOrEqual(abs(second.midY - left.midY), 2)
        XCTAssertGreaterThanOrEqual(second.midX - first.midX, 44)

        // Native AX frames can be only 36 pt tall. Touch 1 pt inside a 44 pt target in app coordinates.
        let bounds = app.frame
        let target = action == .share ? first : second
        let point = CGPoint(x: target.midX, y: target.midY + (edge == .top ? -21 : 21))
        print("WHARF_TABLET_BAR action=\(action) edge=\(edge) done=\(left) share=\(first) options=\(second) point=\(point)")
        guard bounds.width > bounds.height, !target.isEmpty, bounds.contains(point) else {
            return XCTFail("Expected an on-screen landscape toolbar target")
        }
        app.coordinate(withNormalizedOffset: CGVector(
            dx: (point.x - bounds.minX) / bounds.width, dy: (point.y - bounds.minY) / bounds.height
        )).tap()

        // No capture helpers, target taps or fallback taps after the probe. Close before reporting a miss.
        let opened: Bool
        switch action {
        case .more:
            opened = info.waitForExistence(timeout: 8) && info.isHittable && !activity.exists && !shared.exists
        case .share:
            let sheetOpened = activity.waitForExistence(timeout: 12)
            let filenameVisible = shared.waitForExistence(timeout: 4)
            print("WHARF_TABLET_SHARE edge=\(edge) sheet=\(sheetOpened) filename=\(filenameVisible)")
            opened = sheetOpened && filenameVisible && !info.exists
        }
        app.terminate()
        guard opened else { return XCTFail("One \(edge) edge tap must open the \(action) surface") }
        print("WHARF_TABLET_BAR_HIT action=\(action) edge=\(edge)")
    }
}
