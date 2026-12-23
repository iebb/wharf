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

    @MainActor func testPausedMenuAndColdReplay() throws {
        try launch(playing: true, paused: true)
        current(remote, state: "Paused", timeout: 75)
        XCTAssertEqual(try clock().length, 150)
        capture("01-Paused-Telegram")
        tap("player-options")
        capture("01b-Paused-Menu")
        tapMenu("Create a Local Playlist", id: "playlist-create")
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
        tapMenu("Add to Playlist", id: "playlist-add")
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
        tapMenu("Add to Playlist", id: "playlist-add")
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
        XCTAssertEqual(try clock().length, 150)
        capture("09-Telegram-Next")

        // Start again from the row, then remove the upcoming track and the
        // entire list. Neither operation may rewrite the paused player queue.
        tap("Minimize Player")
        openList()
        tap("playlist-edit")
        XCTAssertEqual(buttons("playlist-remove-").count, 2)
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
        XCTAssertGreaterThan(advanced.position, 0)
        capture("09d-Second-Still-Playing")
        tap("Minimize Player")
        openList()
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
        visible(app.buttons["Cancel"].firstMatch)
        capture("10-Delete-Only-Playlist")
        tap("Delete Playlist")
        text("No Playlists")
        tap("playlist-index-done")
        tap("Open Now Playing")
        current(local, state: "Paused")
        tap("Up Next")
        capture("11-Queue-After-Deletion")
        tap("Cover")
        tap("Next")
        current(remote, state: "Paused")
        capture("12-Second-Paused-After-Deletion")
        tap("Play Lantern Row")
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
        tapMenu("Create a Local Playlist", id: "playlist-create")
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
        XCTAssertFalse(menuItem("Add to Playlist", id: "playlist-add").exists)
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
    func launch(playing: Bool, paused: Bool = false) throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        XCUIDevice.shared.orientation = .portrait
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST_ROOT"] = UUID().uuidString
        app.launchEnvironment["WHARF_SAMPLE_PLAYLIST"] = playing ? (paused ? "paused" : "playing") : "music"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-lyrics.onlineConsent.v1", "disabled",
                               "-appearance", playing ? "light" : "dark", "-UIPreferredContentSizeCategoryName",
                               playing ? "UICTContentSizeCategoryL" : "UICTContentSizeCategoryXXXL"]
        app.launch()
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
        visible(app.buttons["playlist-play-all"].firstMatch)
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
        visible(app.buttons["playlist-play-all"].firstMatch)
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
        XCTAssertTrue(element.waitForExistence(timeout: 10) && element.wait(for: \.isHittable, toEqual: true, timeout: 5),
                      "Expected a visible target", file: file, line: line)
        return element
    }

    func tap(_ key: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = visible(app.buttons[key].firstMatch, file: file, line: line)
        XCTAssertTrue(button.wait(for: \.isEnabled, toEqual: true, timeout: 5), file: file, line: line)
        button.tap()
    }

    func capture(_ state: String) {
        guard app.state == .runningForeground, !app.alerts.firstMatch.exists else { return }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "WharfExample-\(state)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
