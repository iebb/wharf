#if DEBUG && targetEnvironment(simulator)
import UIKit
import XCTest

/// An iPhone trail through the production player, Music library and playlist
/// store. Only the media and its provider are synthetic.
final class LocalPlaylistScreens: XCTestCase {
    @MainActor private lazy var app = XCUIApplication()
    private let playlistName = "Night Ferry"
    private let local = "On My iPhone"
    private let remote = "Telegram"

    override func setUp() { continueAfterFailure = false }

    @MainActor func testOpeningPlayer() throws {
        try openingPlayer(size: .large, prefix: "Player")
    }

    @MainActor func testOpeningPlayerXXXL() throws {
        try openingPlayer(size: .extraExtraExtraLarge, prefix: "Player-XXXL")
    }

    @MainActor func testPausedMenuAndColdReplay() throws {
        try launch(playing: true, paused: true)
        current(remote, state: "Paused", timeout: 75)
        XCTAssertEqual(try clock().length, 150)
        capture("01-Paused-Telegram")
        tap("player-options")
        capture("01b-Paused-Menu")
        tapMenu("Add to Local Playlist", id: "playlist-add")
        let field = visible(app.textFields["playlist-name"].firstMatch)
        let summary = app.descendants(matching: .any)["playlist-first-track"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 5) && summary.label.contains("Lantern Row"))
        field.tap()
        field.typeText(playlistName)
        capture("02-First-Track")
        tap("playlist-save")
        capture("03-Saved-Paused")
        current(remote, state: "Paused")
        tap("Next")
        current(remote, title: "Crosswind", state: "Paused")
        tap("Next")
        current(local, state: "Paused")
        tap("Play Lantern Row")
        current(local)
        tap("Pause Lantern Row")
        current(local, state: "Paused")
        tap("Lyrics")
        tap("player-options")
        capture("03a-Local-Menu")
        tapMenu("Add to Local Playlist", id: "playlist-add")
        let destination = visible(buttons("playlist-add-destination-").firstMatch)
        XCTAssertEqual(destination.label, playlistName)
        XCTAssertEqual(destination.value as? String, "1 track")
        destination.tap()
        capture("03b-Lyrics")
        current(local, state: "Paused")
        XCTAssertTrue(app.buttons["Lyrics"].firstMatch.isSelected)
        tap("Minimize Player")

        // The local history row must resolve to the same recording we just
        // added in Now Playing. The Telegram namesake must not collide.
        visible(buttons("history-music-options-").firstMatch).tap()
        capture("03c-Music-Menu")
        tapMenu("Add to Local Playlist", id: "playlist-add")
        let already = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'playlist-already-added-'")
        ).firstMatch
        XCTAssertTrue(already.waitForExistence(timeout: 10))
        XCTAssertEqual(already.label, playlistName)
        XCTAssertEqual(already.value as? String, "2 tracks, Already Added")
        XCTAssertFalse(buttons("playlist-add-destination-").firstMatch.exists)
        capture("04-Already-Added")
        tap("playlist-cancel")
        openList()
        capture("04a-Order")
        let original = order()
        reorder()
        let reordered = order()
        XCTAssertTrue(original.reversed().elementsEqual(reordered), "The local recording should now be first")
        capture("05-Reordered")

        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST"] = "music"
        app.launch()
        visible(app.buttons["playlists"].firstMatch)
        XCTAssertFalse(app.buttons["Open Now Playing"].firstMatch.exists)
        capture("06-Music-Relaunch")
        openList()
        XCTAssertTrue(order() == reordered, "Relaunch must preserve both occurrences in saved order")
        capture("07-Saved-Order")
        tap("playlist-play-all")
        current(local)
        XCTAssertEqual(try clock().length, 112)
        capture("08-Local-First")
        tap("Next")
        current(remote)
        let beforeEdit = try clock()
        XCTAssertEqual(beforeEdit.length, 150)
        capture("09-Telegram-Next")

        // Start again from the row, then remove the upcoming track and the
        // entire list. Neither operation may rewrite the paused player queue.
        tap("Minimize Player")
        visible(app.buttons["playlists"].firstMatch)
        capture("09a1-Music-Playing")
        tap("playlists")
        let entry = visible(buttons("playlist-row-").firstMatch)
        XCTAssertEqual(entry.label, playlistName)
        XCTAssertEqual(entry.value as? String, "2 tracks")
        capture("09a2-Before-Row-Tap")
        entry.tap()
        capture("09a3-After-Row-Tap")
        checkPlaylistTitle()
        visible(app.buttons["playlist-edit"].firstMatch)
        capture("09a4-Detail-Playing")
        tap("playlist-edit")
        visible(app.buttons["playlist-done-editing"].firstMatch)
        XCTAssertEqual(buttons("playlist-remove-").count, 2)
        try verifyPlayingInEditor()
        capture("09b-Edit-During-Second")
        tap("playlist-done-editing")
        tap("playlist-back")
        XCTAssertEqual(visible(buttons("playlist-row-").firstMatch).label, playlistName)
        capture("09c-Back-To-Playlists")
        tap("playlist-index-done")
        tap("Open Now Playing")
        current(remote)
        let advanced = try clock()
        XCTAssertEqual(advanced.length, 150)
        XCTAssertGreaterThan(advanced.position, beforeEdit.position)
        capture("09d-Second-Still-Playing")
        tap("Minimize Player")
        openList()
        try checkDeletion()
    }

    // The earlier trail separately proved persistence, Edit and Back. Build
    // just its two-item list in the real UI and start at the local recording.
    @MainActor func testDeletePausedPlaylist() throws {
        try launch(playing: true, paused: true)
        defer { app.terminate() }
        current(remote, state: "Paused", timeout: 75)
        tap("player-options")
        tapMenu("Add to Local Playlist", id: "playlist-add")
        let field = visible(app.textFields["playlist-name"].firstMatch)
        field.tap()
        field.typeText(playlistName)
        tap("playlist-save")
        current(remote, state: "Paused")
        tap("Next")
        current(remote, title: "Crosswind", state: "Paused")
        tap("Next")
        current(local, state: "Paused")
        tap("Play Lantern Row")
        current(local)
        tap("Pause Lantern Row")
        current(local, state: "Paused")
        tap("player-options")
        tapMenu("Add to Local Playlist", id: "playlist-add")
        let row = visible(buttons("playlist-add-destination-").firstMatch)
        XCTAssertEqual(row.label, playlistName)
        XCTAssertEqual(row.value as? String, "1 track")
        row.tap()
        current(local, state: "Paused")
        tap("Minimize Player")
        openList()
        let original = order()
        reorder()
        XCTAssertTrue(original.reversed().elementsEqual(order()))
        try checkDeletion()
    }

    @MainActor private func checkDeletion() throws {
        let start = visible(buttons("playlist-track-").firstMatch)
        XCTAssertTrue(start.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        start.tap()
        current(local)
        tap("Pause Lantern Row")
        tap("Minimize Player")
        openList()
        tap("playlist-edit")
        visible(buttons("playlist-remove-").element(boundBy: 1)).tap()
        visible(app.staticTexts["1 track"].firstMatch)
        tap("playlist-done-editing")
        XCTAssertEqual(buttons("playlist-track-").count, 1)
        tap("playlist-options")
        tapMenu("Delete Playlist")
        // The anchored iPhone confirmation has no separate Cancel row. Its
        // title, unlike the original menu command, names the selected list.
        let prompt = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Delete “\(playlistName)”?")
        ).firstMatch
        guard prompt.waitForExistence(timeout: 10) else {
            capture("Missing-Delete-Title")
            return XCTFail("Missing named deletion confirmation")
        }
        let confirm = visible(menuItem("Delete Playlist"))
        XCTAssertEqual(confirm.label, "Delete Playlist")
        XCTAssertTrue(confirm.isEnabled)
        capture("10-Delete-Only-Playlist")
        confirm.tap()
        text("No Playlists")
        tap("playlist-index-done")
        tap("Open Now Playing")
        current(local, state: "Paused")
        XCTAssertEqual(try clock().length, 112)
        tap("Up Next")
        XCTAssertTrue(app.buttons["Up Next"].firstMatch.isSelected)
        visible(app.buttons["Edit Up Next"].firstMatch)
        let remaining = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Lantern Row' AND value == '1 of 1'"))
        visible(remaining.firstMatch)
        XCTAssertEqual(remaining.count, 1)
        capture("11-Queue-After-Deletion")
        tap("Cover")
        tap("Next")
        current(remote, state: "Paused")
        XCTAssertEqual(try clock().length, 150)
        XCTAssertFalse(app.buttons["Next"].firstMatch.isEnabled)
        capture("12-Second-Paused-After-Deletion")
        tap("Play Lantern Row")
        current(remote)
        let resumed = try clock()
        XCTAssertEqual(resumed.length, 150)
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        var advanced = false
        repeat {
            let latest = try clock()
            XCTAssertEqual(latest.length, resumed.length)
            if latest.position > resumed.position { advanced = true; break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        } while ProcessInfo.processInfo.systemUptime < deadline
        XCTAssertTrue(advanced)
        current(remote)
        capture("13-Second-Replayed")
    }

    @MainActor func testPlayingDraftAcrossNaturalEnd() async throws {
        try launch(playing: true)
        current(remote, timeout: 75)
        // On a busy simulator repeated live queries can outlast the track.
        // Read the clock, active song and menu button in one accessibility tree.
        let player = try app.snapshot()
        var nodes: [any XCUIElementSnapshot] = []
        @MainActor func visit(_ node: any XCUIElementSnapshot) {
            nodes.append(node)
            for child in node.children { visit(child) }
        }
        visit(player)
        XCTAssertTrue(nodes.contains { $0.label == "Lantern Row, Quay Lines" && $0.value as? String == "Playing" })
        let option = try XCTUnwrap(nodes.first { $0.identifier == "player-options" && $0.isEnabled })
        let first = try clock(from: nodes.first { $0.label == "Playback Position" }?.value as? String)
        XCTAssertEqual(first.length, 150)
        let afterEnd = Date().addingTimeInterval(first.length - first.position + 12)
        let bounds = player.frame
        app.coordinate(withNormalizedOffset: CGVector(dx: (option.frame.midX - bounds.minX) / bounds.width,
                                                       dy: (option.frame.midY - bounds.minY) / bounds.height)).tap()
        tapMenu("Add to Local Playlist", id: "playlist-add")
        let field = visible(app.textFields["playlist-name"].firstMatch)
        let opened = Date()
        field.tap()
        field.typeText(playlistName)
        let summary = app.descendants(matching: .any)["playlist-first-track"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 5) && summary.label.contains("Lantern Row"))
        capture("13-Playing-Draft")
        // No seek, manual skip, fake clock, or injected save while naming.
        try await Task.sleep(for: .seconds(max(0, afterEnd.timeIntervalSinceNow)))
        XCTAssertTrue(summary.label.contains("Lantern Row"))
        XCTAssertEqual(field.value as? String, playlistName)
        let save = visible(app.buttons["playlist-save"].firstMatch)
        let beforeSave = Date()
        save.tap()
        capture("14-Advanced")
        current(remote, title: "Crosswind")
        let advanced = try clock()
        XCTAssertEqual(advanced.length, 135)
        XCTAssertGreaterThan(advanced.position, Date().timeIntervalSince(beforeSave) + 1)
        XCTAssertLessThan(advanced.position, Date().timeIntervalSince(opened) - 1)
        tap("Pause Crosswind")
        current(remote, title: "Crosswind", state: "Paused")
        tap("player-options")
        visible(menuItem("Get Info"))
        XCTAssertFalse(menuItem("Create a Local Playlist", id: "playlist-create").exists)
        XCTAssertFalse(menuItem("Add to Local Playlist", id: "playlist-add").exists)
        // This protected recording has timed text. Check only the visible
        // menu here; session transitions are exercised in the player tests.
        XCTAssertFalse(menuItem("Show Lyrics Outside Wharf").exists)
        XCTAssertFalse(menuItem("Hide Lyrics Outside Wharf").exists)
        capture("14b-Protected-Menu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.8)).tap()
        tap("Minimize Player")
        openList(count: 1)
        let firstRow = visible(buttons("playlist-track-").firstMatch)
        XCTAssertEqual(firstRow.label, "Play Lantern Row")
        XCTAssertEqual(buttons("playlist-track-").count, 1)
        capture("15-Original-Only")
    }

    @MainActor func testEmptyMusicAndCancel() throws {
        try launch(playing: false)
        text("No Recent Music")
        visible(app.buttons["Browse Folders"].firstMatch)
        capture("11-Empty-Music")
        tap("playlists")
        text("No Playlists")
        tap("playlist-create")
        let field = visible(app.textFields["playlist-name"].firstMatch)
        field.tap()
        field.typeText(" ")
        XCTAssertFalse(app.buttons["playlist-save"].firstMatch.isEnabled)
        field.typeText("Draft")
        tap("playlist-cancel")
        text("No Playlists")
        tap("playlist-create")
        visible(field).tap()
        field.typeText(" \(playlistName) ")
        tap("playlist-save")
        text("No Tracks")
        XCTAssertEqual(app.staticTexts["playlist-title"].firstMatch.label, playlistName)
        XCTAssertFalse(app.buttons["playlist-play-all"].firstMatch.exists)
        capture("12-Empty-Playlist")
        let go = visible(app.buttons["playlist-go-to-music"].firstMatch)
        XCTAssertEqual(go.label, "Go to Music")
        XCTAssertGreaterThanOrEqual(go.frame.height, 44)
        XCTAssertGreaterThan(go.frame.width, app.frame.width * 0.70)
        go.tap()
        visible(app.buttons["Browse Folders"].firstMatch)
        tap("playlists")
        XCTAssertEqual(visible(buttons("playlist-row-").firstMatch).value as? String, "0 tracks")
        tap("playlist-create")
        visible(field).tap()
        field.typeText(playlistName.lowercased())
        tap("playlist-save")
        text("A playlist with this name already exists")
        tap("playlist-cancel")
        visible(buttons("playlist-row-").firstMatch)
        XCTAssertEqual(buttons("playlist-row-").count, 1)
    }
}

@MainActor private extension LocalPlaylistScreens {
    func launch(playing: Bool, paused: Bool = false, delayedAt size: UIContentSizeCategory? = nil) throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        XCUIDevice.shared.orientation = .portrait
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_ROOT"] = UUID().uuidString
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST"] = playing ? (paused ? "paused" : "playing") : "music"
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_DELAYS"] = size == nil ? nil : "1"
        let category = size ?? (playing ? .large : .extraExtraExtraLarge)
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-lyrics.onlineConsent.v1", "disabled",
                               "-appearance", playing && size == nil ? "light" : "dark",
                               "-UIPreferredContentSizeCategoryName", category.rawValue]
        app.launch()
    }

    func openingPlayer(size: UIContentSizeCategory, prefix: String) throws {
        app.launchEnvironment["WHARF_SAMPLE_PLAYER_STALL"] = "1"
        try launch(playing: true, delayedAt: size)
        defer { app.terminate() }
        // Look at all three sections while the first asset is still opening.
        current(remote, state: "Loading track…", timeout: 75)
        try playerFrame("\(prefix)-01-Opening-Lyrics", .first, "Lyrics", .opening)
        tap("Up Next")
        try playerFrame("\(prefix)-02-Opening-Queue", .first, "Up Next", .opening)
        tap("Cover")
        let cover = try playerFrame("\(prefix)-03-Opening-Cover", .first, "Cover", .opening)
        try playerFrame("\(prefix)-04-Playing-Cover", .first, "Cover", .listening, alignedWith: cover)
        if size == .extraExtraExtraLarge {
            // A compact Cover omits the excerpt. Observe real words in the
            // reader first, then compare Cover after their arrival.
            tap("Lyrics")
            try playerFrame("\(prefix)-05-Words-Lyrics", .first, "Lyrics", .words)
            tap("Cover")
            try playerFrame("\(prefix)-06-Words-Cover", .first, "Cover", .words, alignedWith: cover, requireExcerpt: false)
            tap("Lyrics")
            XCTAssertTrue(app.buttons["Lyrics"].firstMatch.isSelected)
        } else {
            try playerFrame("\(prefix)-05-Words-Cover", .first, "Cover", .words, alignedWith: cover)
            tap("Lyrics")
            try playerFrame("\(prefix)-06-Words-Lyrics", .first, "Lyrics", .words)
        }
        tap("Next")
        // No tab reselection or seek. Check the new recording while the
        // provider is still blocked, then while only the tag read is blocked.
        let lyrics = try playerFrame("\(prefix)-07-Next-Opening", .second, "Lyrics", .opening)
        try playerFrame("\(prefix)-08-Next-Playing", .second, "Lyrics", .listening, alignedWith: lyrics)
        try playerFrame("\(prefix)-09-Next-Words", .second, "Lyrics", .words, alignedWith: lyrics)
        // A sample provider simulates a wait with the actual media clock held.
        // Never accept a disappearing or masked verse, or a mere state change
        // without advancement after the wait clears.
        try playerFrame("\(prefix)-10-Buffered-Words", .second, "Lyrics", .buffering, alignedWith: lyrics)
        let stopped = try clock()
        XCTAssertEqual(stopped.length, 135)
        XCTAssertGreaterThanOrEqual(stopped.position, 63)
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        current(remote, title: "Crosswind", state: "Buffering…")
        XCTAssertTrue(app.buttons["Turn into the breeze"].firstMatch.isSelected)
        XCTAssertEqual(try clock().position, stopped.position)
        try playerFrame("\(prefix)-11-Resumed-Words", .second, "Lyrics", .words, alignedWith: lyrics,
                        after: stopped.position)
        tap("Pause Crosswind")
        current(remote, title: "Crosswind", state: "Paused")
        tap("Play Crosswind")
        current(remote, title: "Crosswind")
    }

    enum Recording: String {
        case first = "Lantern Row", second = "Crosswind"
        var lines: [String] {
            switch self {
            case .first: ["Lights along the water", "The last ferry home", "Quiet on the river", "Morning at the quay"]
            case .second: ["Wind across the bay", "Silver in the sails", "Turn into the breeze", "Follow the tide"]
            }
        }
    }

    enum Stage { case opening, listening, words, buffering }

    // Match everything in one AX tree: a later query may refer to another
    // second, lyric or item. Don't attach a browser, alert or unknown song.
    @discardableResult
    func playerFrame(_ name: String, _ song: Recording, _ pane: String, _ stage: Stage,
                     alignedWith baseline: [CGRect]? = nil, requireExcerpt: Bool = true,
                     after stoppedTime: Double? = nil) throws -> [CGRect] {
        let opening = stage == .opening
        let hasWords = stage == .words || stage == .buffering
        let identity = "\(song.rawValue), Quay Lines"
        let wait: String? = opening ? "Loading track…" : (stage == .buffering ? "Buffering…" : nil)
        let state = wait ?? "Playing"
        let finding = stage == .listening && pane == "Lyrics"
        let deadline = Date().addingTimeInterval(115)
        var matched: (CGRect, [any XCUIElementSnapshot])?
        repeat {
            let root = try app.snapshot()
            var nodes: [any XCUIElementSnapshot] = []
            @MainActor func visit(_ node: any XCUIElementSnapshot) {
                if !node.frame.isEmpty, root.frame.intersects(node.frame) { nodes.append(node) }
                for child in node.children { visit(child) }
            }
            visit(root)
            if nodes.contains(where: { $0.label == identity && $0.value as? String == state }),
               nodes.contains(where: { $0.elementType == .button && $0.label == pane && $0.isSelected }),
               let time = nodes.first(where: { $0.label == "Playback Position" })?.value as? String {
                let words = nodes.contains { node in
                    if pane == "Cover", node.identifier == "nowPlaying.lyrics.excerpt", let value = node.value as? String {
                        return song.lines.contains { value.contains($0) }
                    }
                    return pane == "Lyrics" && node.elementType == .button && node.isSelected && song.lines.contains(node.label)
                }
                var elapsed: Double = 0
                if time.contains(" of ") { elapsed = try clock(from: time).position }
                let queueReady = pane != "Up Next" || (
                    nodes.contains { $0.elementType == .button && $0.label == "Edit Up Next" && $0.isEnabled } &&
                    nodes.contains { $0.elementType == .button && $0.label.hasPrefix("Crosswind") && $0.value as? String == "1 of 2" }
                )
                if queueReady, (opening || elapsed >= 2), !hasWords || words || (pane == "Cover" && !requireExcerpt),
                   elapsed >= (stoppedTime.map { $0 + 2 } ?? 0),
                   !finding || nodes.contains(where: { $0.label == "Finding lyrics…" }) {
                    matched = (root.frame, nodes)
                    break
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline

        let (bounds, nodes) = try XCTUnwrap(matched, "Expected the player at \(name)")
        XCTAssertFalse(nodes.contains { $0.elementType == .alert || $0.elementType == .keyboard })
        // Capture only a recognized, unobscured sample. A failed status must
        // stay a failure, but shouldn't erase the evidence for later panes.
        let shot = app.screenshot()
        capture(name, shot: shot)
        continueAfterFailure = true
        defer { continueAfterFailure = false }
        let speech = nodes.flatMap { [$0.label, $0.value as? String ?? ""] }
        checkWaits(nodes, identity: identity, wait: wait, finding: finding, name: name)
        XCTAssertFalse(nodes.contains { $0.elementType == .activityIndicator || $0.elementType == .progressIndicator })
        for recording in [Recording.first, .second] where recording != song || !hasWords {
            XCTAssertFalse(speech.contains { text in recording.lines.contains { text.contains($0) } }, "Stale or early words at \(name)")
        }

        let summary = try XCTUnwrap(nodes.first { $0.label == identity && $0.value as? String == state })
        let position = try XCTUnwrap(nodes.first { $0.label == "Playback Position" })
        if opening {
            XCTAssertEqual(position.value as? String, "0:00")
        } else {
            let time = try clock(from: position.value as? String)
            XCTAssertEqual(time.length, song == .first ? 150 : 135)
            XCTAssertGreaterThan(time.position, 0)
        }
        let buttons = nodes.filter { $0.elementType == .button }
        @MainActor func button(_ label: String, enabled: Bool = true) throws -> CGRect {
            let item = try XCTUnwrap(buttons.first { $0.label == label }, "Missing \(label) at \(name)")
            XCTAssertEqual(item.isEnabled, enabled, label)
            return item.frame
        }
        let action = try button((opening ? "Play " : "Pause ") + song.rawValue, enabled: !opening)
        let back = try button("Back 15 Seconds", enabled: !opening)
        let forward = try button("Forward 15 Seconds", enabled: !opening)
        let next = try button("Next")
        let tabs = try ["Cover", "Lyrics", "Up Next"].map { try button($0) }
        let controls = [summary.frame, position.frame, action, next, back, forward] + tabs
        XCTAssertTrue(controls.allSatisfy { bounds.contains($0) }, "Clipped controls at \(name)")
        XCTAssertLessThan(summary.frame.maxY, position.frame.midY)
        XCTAssertLessThan(position.frame.midY, action.minY)
        XCTAssertLessThan(action.maxY, tabs[0].minY)
        for target in [action, next] {
            XCTAssertGreaterThanOrEqual(target.width, 44)
            XCTAssertGreaterThanOrEqual(target.height, 44)
        }
        if let baseline {
            for (before, after) in zip(baseline, controls) {
                XCTAssertEqual(before.midX, after.midX, accuracy: 2, name)
                XCTAssertEqual(before.midY, after.midY, accuracy: 2, name)
            }
        }
        if pane == "Up Next" {
            _ = try button("Edit Up Next")
            XCTAssertTrue(buttons.contains { $0.isEnabled && $0.label.hasPrefix("Crosswind") && $0.value as? String == "1 of 2" })
        }
        if finding {
            let wait = try XCTUnwrap(nodes.first { $0.label == "Finding lyrics…" })
            XCTAssertTrue(bounds.contains(wait.frame) && wait.frame.minY > tabs[1].maxY)
        }
        XCTAssertEqual(nodes.filter { $0.label == "Playback Position" }.count, 1)
        if song == .second && hasWords {
            let cue = try XCTUnwrap(nodes.first { $0.elementType == .button && $0.isSelected && $0.label == "Turn into the breeze" })
            XCTAssertTrue(bounds.contains(cue.frame) && cue.frame.minY > tabs[1].maxY)
        }
        try checkTimeRow(shot, bounds: bounds, slider: position.frame, action: action, opening: opening, waiting: wait != nil)
        return controls
    }

    // Inspect the same snapshot as the visible control check. In particular,
    // never assume VoiceOver lost the compact bar just because a sheet opened.
    // Count independent nodes, not an identical static text label/value twice.
    func checkWaits(_ nodes: [any XCUIElementSnapshot], identity: String, wait: String?, finding: Bool, name: String) {
        let expected = wait.map { [$0] } ?? (finding ? ["Finding lyrics…"] : [])
        let waitLabels = ["Loading track…", "Loading…", "Finding lyrics…", "Buffering…"]
        let largeType = name.hasPrefix("Player-XXXL-")
        let frame = name.split(separator: "-")[largeType ? 2 : 1]
        let slider = nodes.first(where: { $0.label == "Playback Position" })?.frame
        let controls = nodes.first(where: { $0.label == "Forward 15 Seconds" })?.frame
        let tabs = nodes.first(where: { $0.label == "Lyrics" && $0.elementType == .button })?.frame
        var records: [String: Int] = ["mini": 0, "all": 0, "spinner": 0, "title": 0, "words": 0, "clock": 0]
        var fields: [String] = []
        for node in nodes {
            let label = node.label, value = node.value as? String ?? ""
            if label == "Open Now Playing" { records["mini", default: 0] += 1 }
            if node.elementType == .activityIndicator || node.elementType == .progressIndicator {
                records["spinner", default: 0] += 1
            }
            let parts = [label, value].filter { part in waitLabels.contains { part.contains($0) } }
            if parts.isEmpty { continue }
            let mirror = node.elementType == .staticText && parts.count == 2 && label == value
            if mirror { records["mirror", default: 0] += 1 }
            if mirror { fields.append(label) } else { fields += parts }
            records["all", default: 0] += 1
            if label == identity { records["title", default: 0] += 1 }
            else if label == "Open Now Playing" { records["earlier", default: 0] += 1 }
            else if label == "Finding lyrics…" { records["words", default: 0] += 1 }
            else if !node.children.isEmpty { records["container", default: 0] += 1 }
            else if node.elementType == .staticText { records["caption", default: 0] += 1 }
            else { records["other", default: 0] += 1 }
            if let slider, let controls, node.frame.midY > slider.midY, node.frame.midY < controls.midY {
                records["clock", default: 0] += 1
            }
            if let tabs, node.frame.minY > tabs.maxY { records["later", default: 0] += 1 }
            if parts.contains(where: { !waitLabels.contains($0) }) { records["mixed", default: 0] += 1 }
        }
        // Keep counts only. No text, hierarchy or arbitrary labels go to CI.
        for (kind, count) in records {
            let note = XCTAttachment(string: "Player status")
            note.name = "CueCheck-\(largeType ? "XXXL" : "L")-\(frame)-\(kind)-\(count)"
            note.lifetime = .keepAlways
            add(note)
        }
        XCTAssertEqual(records["mini"], 0, "Compact player exposed beneath the sheet")
        XCTAssertEqual(records["title", default: 0], wait == nil ? 0 : 1, "Unexpected title state")
        XCTAssertEqual(records["words", default: 0], finding ? 1 : 0, "Unexpected lyric wait")
        XCTAssertEqual(fields, expected, "Unexpected or duplicate wait")
    }

    // The clock endpoints and spinner are intentionally hidden from VoiceOver.
    // Check the actual dark time strip between the 44-point slider and transport,
    // not a duplicate text node. The middle may be only an indicator at XXXL.
    func checkTimeRow(_ shot: XCUIScreenshot, bounds: CGRect, slider: CGRect, action: CGRect, opening: Bool, waiting: Bool) throws {
        let image = try XCTUnwrap(shot.image.cgImage)
        let scale = CGFloat(image.height) / bounds.height
        let top = slider.midY + 22
        let strip = CGRect(x: 0, y: (top - bounds.minY) * scale, width: CGFloat(image.width), height: (action.minY - top - 4) * scale)
        let row = try XCTUnwrap(image.cropping(to: strip))
        let width = row.width, height = row.height
        var gray = [UInt8](repeating: 0, count: width * height)
        try gray.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(row, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        func hasInk(_ columns: Range<Int>) -> Bool {
            gray.indices.contains { columns.contains($0 % width) && gray[$0] > 100 }
        }
        XCTAssertGreaterThan(gray.filter { $0 < 80 }.count, gray.count / 2, "Expected dark appearance")
        XCTAssertTrue(hasInk(0..<(width / 4)), "Elapsed time missing")
        XCTAssertEqual(hasInk((width / 3)..<(width * 2 / 3)), waiting, "Unexpected playback wait placement")
        XCTAssertEqual(hasInk((width * 3 / 4)..<width), !opening, "Remaining time requires a known duration")
    }

    func current(_ source: String, title: String = "Lantern Row", state: String = "Playing", timeout: TimeInterval = 15) {
        // Telegram's player omits the account entirely. The local source
        // remains explicit; the cold replay also checks both lengths.
        let label = "\(title), Quay Lines" + (source == remote ? "" : ", From \(source)")
        let match = NSPredicate(format: "label == %@ AND value == %@", label, state)
        XCTAssertTrue(app.descendants(matching: .any).matching(match).firstMatch.waitForExistence(timeout: timeout),
                      "Expected the selected recording and playback state")
    }

    func clock() throws -> (position: Double, length: Double) {
        try clock(from: app.descendants(matching: .any)["Playback Position"].firstMatch.value as? String)
    }

    func clock(from value: String?) throws -> (position: Double, length: Double) {
        let spoken = try XCTUnwrap(value)
        let parts = spoken.components(separatedBy: " of ")
        XCTAssertEqual(parts.count, 2)
        func seconds(_ part: String?) throws -> Double {
            let text = try XCTUnwrap(part)
            let units = text.split(whereSeparator: { !$0.isNumber }).compactMap { Double($0) }
            let first = try XCTUnwrap(units.first)
            return text.contains("minute") ? 60 * first + (units.dropFirst().first ?? 0) : first
        }
        return try (seconds(parts.first), seconds(parts.last))
    }

    func openList(count: Int = 2) {
        tap("playlists")
        let row = visible(buttons("playlist-row-").firstMatch)
        XCTAssertEqual(row.label, playlistName)
        XCTAssertEqual(row.value as? String, count == 1 ? "1 track" : "\(count) tracks")
        row.tap()
        checkPlaylistTitle()
    }

    func verifyPlayingInEditor() throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        var first: (item: Int, second: Int)?
        repeat {
            let tree = try app.snapshot()
            @MainActor func containsDone(_ node: any XCUIElementSnapshot) -> Bool {
                if node.identifier == "playlist-done-editing", node.isEnabled, !node.frame.isEmpty { return true }
                for child in node.children where containsDone(child) { return true }
                return false
            }
            guard containsDone(tree) else { return XCTFail("Editor closed before progress was confirmed") }
            if let stamp = tree.children.first(where: { $0.identifier.hasPrefix("playlistClock:") })?.identifier {
                let fields = stamp.split(separator: ":")
                if fields.count == 3, let item = Int(fields[1]), let second = Int(fields[2]) {
                    if let first {
                        XCTAssertEqual(item, first.item)
                        if second >= first.second + 2 { return }
                    } else { first = (item, second) }
                } else if first != nil { return XCTFail("Playback stopped during Edit") }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        } while ProcessInfo.processInfo.systemUptime < deadline
        XCTFail("No advancing playback during Edit")
    }

    func checkPlaylistTitle() {
        let title = app.staticTexts["playlist-title"].firstMatch
        guard title.waitForExistence(timeout: 10) else {
            capture("Missing-Playlist-Title")
            return XCTFail("Missing playlist title after a single tap")
        }
        XCTAssertEqual(title.label, playlistName)
    }

    func order() -> [String] {
        let rows = buttons("playlist-track-").allElementsBoundByIndex
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.label == "Play Lantern Row" })
        return rows.map(\.identifier)
    }

    func reorder() {
        tap("playlist-edit")
        // Locate the two row centers from their minus buttons. Some iOS
        // versions don't expose the native trailing grip as an AX element.
        let remove = buttons("playlist-remove-")
        let top = visible(remove.element(boundBy: 0)).frame.midY
        let bottom = visible(remove.element(boundBy: 1)).frame.midY
        capture("04b-Edit")
        let grips = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reorder'")).allElementsBoundByIndex
        let bounds = app.frame
        let x = grips.first(where: { abs($0.frame.midY - bottom) < 16 })?.frame.midX ?? bounds.maxX - 30
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x - bounds.minX, dy: bottom - bounds.minY))
        start.press(forDuration: 0.4, thenDragTo: start.withOffset(CGVector(dx: 0, dy: top - bottom - 12)),
                    withVelocity: .slow, thenHoldForDuration: 0.4)
        tap("playlist-done-editing")
        visible(app.buttons["playlist-edit"].firstMatch)
    }

    // Native menus may expose a menu item rather than a button. An explicit
    // identifier must not replace the visible text we check here.
    func menuItem(_ label: String, id: String? = nil) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR identifier == %@", label, id ?? label)
        ).firstMatch
    }

    func tapMenu(_ title: String, id: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let action = visible(menuItem(title, id: id), file: file, line: line)
        XCTAssertEqual(action.label, title, file: file, line: line)
        XCTAssertTrue(action.isEnabled, file: file, line: line)
        action.tap()
    }

    func buttons(_ prefix: String) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
    }

    func text(_ fragment: String) {
        let match = NSPredicate(format: "label CONTAINS %@", fragment)
        XCTAssertTrue(app.descendants(matching: .any).matching(match).firstMatch.waitForExistence(timeout: 10))
    }

    @discardableResult func visible(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        if !element.waitForExistence(timeout: 10) {
            capture("Missing-Control-\(line)")
            XCTFail("Expected a visible target", file: file, line: line)
        } else if !element.wait(for: \.isHittable, toEqual: true, timeout: 5) {
            capture("Blocked-Control-\(line)")
            XCTFail("Expected a hittable target", file: file, line: line)
        }
        return element
    }

    func tap(_ key: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = visible(app.buttons[key].firstMatch, file: file, line: line)
        XCTAssertTrue(button.wait(for: \.isEnabled, toEqual: true, timeout: 5), file: file, line: line)
        button.tap()
    }

    func capture(_ state: String, shot: XCUIScreenshot? = nil) {
        guard app.state == .runningForeground, !app.alerts.firstMatch.exists else { return }
        let attachment = XCTAttachment(screenshot: shot ?? app.screenshot())
        attachment.name = "WharfExample-\(state)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
