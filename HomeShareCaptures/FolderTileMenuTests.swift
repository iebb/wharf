import XCTest

/// In a folder's Grid and in the Photos view, tiles sit side by side in
/// lines. A tile's long-press menu must act on that tile: while each line was
/// one List row, every tile in it got the first tile's menu, so Get Info,
/// Rename, Move, Share and Delete named another item. These tests long-press
/// a tile that is not first in its line, open each of those actions and check
/// it names the pressed tile, then cancel, so no file changes. Uses the DEBUG
/// sample places (WHARF_SAMPLE_HOME) and the On My iPhone fixtures
/// (WHARF_UI_FIXTURES).
final class FolderTileMenuTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testGridTileMenuActsOnPressedTile() {
        // Sample.txt and Other.txt are written at launch; the folder's media
        // files follow while the test runs.
        openFixtureFolder("Verification files")
        let options = app.buttons["View Options"].firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 5), "View Options")
        options.tap()
        let grid = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Grid")).firstMatch
        XCTAssertTrue(grid.waitForExistence(timeout: 5), "Grid choice")
        grid.tap()

        let names = ["Evening Tide.m4a", "Harbour Walk.mp4", "Morning Tide.m4a", "Night Swim.mkv",
                     "Other.txt", "Pier.png", "Sample.txt", "Slow Tide.m4a"]
        let tiles = names.map { name in (button(name), name) }
        XCTAssertTrue(tiles[6].0.waitForExistence(timeout: 10), "Sample.txt tile in Grid")
        waitForSettledTiles(app.buttons.matching(NSPredicate(format: "label IN %@", names)))
        let (tile, name) = laterTileInLine(tiles, choosingFrom: ["Other.txt", "Sample.txt"])
        checkMenu(on: tile, name: name, shareTitle: (name as NSString).deletingPathExtension)
    }

    @MainActor
    func testPhotosTileMenuActsOnPressedPhoto() {
        openFixtureFolder("Harbour Photos")
        let photos = app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", ", photo"))
        XCTAssertTrue(photos.firstMatch.waitForExistence(timeout: 15), "Photos view")
        XCTAssertTrue(photos.element(boundBy: 2).waitForExistence(timeout: 15), "three photos")
        waitForSettledTiles(photos)
        let shown = photos.allElementsBoundByIndex.filter { $0.isHittable }
            .map { element in (element, String(element.label.dropLast(", photo".count))) }
        let (_, name) = laterTileInLine(shown)
        let tile = button("\(name), photo")
        checkMenu(on: tile, name: name, shareTitle: (name as NSString).deletingPathExtension)
    }

    /// After Settings › Clear Thumbnails and a relaunch, Photos shows every
    /// photo in one month, in name order, until their capture dates are read
    /// again; then they move to their own months. Lines that kept their
    /// identity across that move were reused with their old photos: 18 tiles
    /// for 14, some twice and in the wrong month. Each photo must show once,
    /// under its month, and a tile's menu must act on the pressed photo.
    @MainActor
    func testPhotosAfterClearingThumbnailsShowEachPhotoOnceInItsMonth() {
        clearThumbnails()
        openFixtureFolder("Harbour Photos")
        let photos = app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", ", photo"))
        XCTAssertTrue(photos.firstMatch.waitForExistence(timeout: 15), "Photos view")
        // The fixtures were taken in September (4), October (5) and November
        // (5) 2026; Photos shows the newest first.
        let expected = (4100...4113).reversed().map { number in
            ("IMG_\(number).jpg", number >= 4109 ? "November 2026" : number >= 4104 ? "October 2026" : "September 2026")
        }
        var shown = photoLayout(photos)
        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline, shown.map(\.name) != expected.map(\.0) {
            Thread.sleep(forTimeInterval: 1)
            shown = photoLayout(photos)
        }
        waitForSettledTiles(photos)
        shown = photoLayout(photos)
        XCTAssertEqual(shown.map(\.name), expected.map(\.0), "each photo once, newest first")
        XCTAssertEqual(shown.map { $0.month ?? "none" }, expected.map(\.1), "each photo under its month")

        // Get Info and Delete name the pressed photo; cancel leaves it in place.
        let (_, name) = laterTileInLine(shown.map { (button("\($0.name), photo"), $0.name) })
        let tile = button("\(name), photo")
        openMenu(tile, choose: "Get Info")
        let info = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Name, \(name)")).firstMatch
        XCTAssertTrue(info.waitForExistence(timeout: 5), "Get Info names \(name)")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(info.waitForNonExistence(timeout: 5))
        openMenu(tile, choose: "Delete")
        let delete = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Delete “\(name)”?")).firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "Delete asks about \(name)")
        dismissPopup()
        XCTAssertTrue(delete.waitForNonExistence(timeout: 5))
        XCTAssertTrue(tile.waitForExistence(timeout: 5), "\(name) is still listed")
        XCTAssertEqual(photos.count, expected.count, "no photo deleted")
    }

    // MARK: Steps

    @MainActor
    private func launch() {
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchEnvironment["WHARF_SAMPLE_HOME"] = "1"
        app.launchEnvironment["WHARF_UI_FIXTURES"] = "1"
        app.launchArguments = ["-appearance", "light"]
        app.launch()
    }

    /// The media fixtures are written after launch, so On My iPhone may list
    /// them only when it is opened again.
    @MainActor
    private func openFixtureFolder(_ folder: String) {
        launch()
        let device = app.descendants(matching: .any)["on-my-device"].firstMatch
        XCTAssertTrue(device.waitForExistence(timeout: 15), "On My iPhone place")
        let rootTitle = device.label.isEmpty ? "On My iPhone" : device.label
        let entry = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", folder)).firstMatch
        for attempt in 0..<20 {
            device.tap()
            XCTAssertTrue(app.navigationBars[rootTitle].waitForExistence(timeout: 10), "On My iPhone opened")
            if entry.waitForExistence(timeout: 8) { break }
            XCTAssertLessThan(attempt, 19, "\(folder) fixture listed")
            app.navigationBars[rootTitle].buttons.element(boundBy: 0).tap()
            XCTAssertTrue(device.waitForExistence(timeout: 5), "back on Home")
        }
        entry.tap()
        XCTAssertTrue(app.navigationBars[folder].waitForExistence(timeout: 10), "\(folder) opened")
    }

    /// Settings › Clear Thumbnails, then quit, so the next launch reads every
    /// photo's details again.
    @MainActor
    private func clearThumbnails() {
        launch()
        let gear = app.descendants(matching: .any)["settings"].firstMatch
        XCTAssertTrue(gear.waitForExistence(timeout: 15), "Settings")
        gear.tap()
        let clear = app.descendants(matching: .any)["clear-thumbnails"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 10), "Clear Thumbnails")
        for _ in 0..<6 where !clear.isHittable { app.scrollViews.firstMatch.swipeUp() }
        clear.tap()
        let size = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Thumbnails and Track Details")).firstMatch
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "Zero"), object: size)
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 10), .completed, "thumbnails cleared")
        app.terminate()
    }

    /// Photo tiles in reading order, each with the month header above it.
    @MainActor
    private func photoLayout(_ photos: XCUIElementQuery) -> [(name: String, month: String?)] {
        let headers = ["November 2026", "October 2026", "September 2026"].compactMap { title -> (String, CGFloat)? in
            let header = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch
            return header.exists ? (title, header.frame.minY) : nil
        }
        let tiles = photos.allElementsBoundByIndex.filter(\.exists)
            .map { (String($0.label.dropLast(", photo".count)), $0.frame) }
            .sorted { ($0.1.minY.rounded(), $0.1.minX) < ($1.1.minY.rounded(), $1.1.minX) }
        return tiles.map { tile in
            (tile.0, headers.filter { $0.1 <= tile.1.minY }.max { $0.1 < $1.1 }?.0)
        }
    }

    @MainActor
    private func button(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    /// The fixtures are still being written when a folder opens; tiles
    /// arriving reflow the lines and interrupt a long-press, so wait until
    /// the count holds for two seconds.
    @MainActor
    private func waitForSettledTiles(_ tiles: XCUIElementQuery) {
        var count = tiles.count
        var steady = Date()
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, Date().timeIntervalSince(steady) < 2 {
            Thread.sleep(forTimeInterval: 0.5)
            let now = tiles.count
            if now != count { count = now; steady = Date() }
        }
    }

    /// The first tile with another tile before it in the same line (tiles
    /// are top-aligned in a line; their heights differ).
    @MainActor
    private func laterTileInLine(_ tiles: [(XCUIElement, String)], choosingFrom names: Set<String>? = nil) -> (XCUIElement, String) {
        let framed = tiles.filter { $0.0.exists }.map { ($0.0, $0.1, $0.0.frame) }
        let later = framed.filter { tile in
            (names?.contains(tile.1) ?? true) && framed.contains { other in abs(other.2.minY - tile.2.minY) < 2 && other.2.minX < tile.2.minX - 10 }
        }
        guard let pick = later.first(where: { $0.0.isHittable }) else {
            XCTFail("no tile shares a line with an earlier one: \(framed.map { "\($0.1) \($0.2)" })")
            return tiles[0]
        }
        return (pick.0, pick.1)
    }

    @MainActor
    private func openMenu(_ tile: XCUIElement, choose action: String) {
        let item = app.buttons.matching(NSPredicate(format: "label == %@", action)).firstMatch
        for attempt in 0..<3 {
            XCTAssertTrue(tile.waitForExistence(timeout: 5), "tile before the long-press")
            tile.press(forDuration: 1.2)
            if item.waitForExistence(timeout: 5) { break }
            XCTAssertLessThan(attempt, 2, "\(action) in the menu")
            // A reload can cancel the long-press; close any menu and press again.
            let dismiss = app.descendants(matching: .any)["Dismiss context menu"].firstMatch
            if dismiss.exists { dismiss.tap() }
        }
        item.tap()
    }

    /// Taps outside the share sheet or the Delete dialog.
    @MainActor
    private func dismissPopup() {
        let outside = app.descendants(matching: .any)["dismiss popup"].firstMatch
        XCTAssertTrue(outside.waitForExistence(timeout: 5), "area outside the popup")
        outside.tap()
    }

    @MainActor
    private func checkMenu(on tile: XCUIElement, name: String, shareTitle: String) {
        // Get Info names the pressed tile.
        openMenu(tile, choose: "Get Info")
        let info = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Name, \(name)")).firstMatch
        XCTAssertTrue(info.waitForExistence(timeout: 5), "Get Info names \(name)")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(info.waitForNonExistence(timeout: 5))

        // Rename starts from the pressed tile's name.
        openMenu(tile, choose: "Rename")
        let rename = app.alerts["Rename"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: 5), "Rename alert")
        XCTAssertEqual(rename.textFields.firstMatch.value as? String, name, "Rename field holds the pressed tile's name")
        rename.buttons["Cancel"].tap()
        XCTAssertTrue(rename.waitForNonExistence(timeout: 5))

        // Move To… moves the pressed tile.
        openMenu(tile, choose: "Move To…")
        let move = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Move “\(name)” To")).firstMatch
        XCTAssertTrue(move.waitForExistence(timeout: 5), "Move sheet names \(name)")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(move.waitForNonExistence(timeout: 5))

        // Share… shares the pressed tile's file: the sheet's header names it.
        openMenu(tile, choose: "Share…")
        let share = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", shareTitle)).firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 30), "share sheet names \(shareTitle)")
        dismissPopup()
        XCTAssertTrue(share.waitForNonExistence(timeout: 20), "share sheet closed")

        // Delete asks about the pressed tile; cancel leaves it in place.
        openMenu(tile, choose: "Delete")
        let delete = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Delete “\(name)”?")).firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "Delete asks about \(name)")
        // The dialog has no Cancel button on iPhone; tapping outside cancels.
        dismissPopup()
        XCTAssertTrue(delete.waitForNonExistence(timeout: 5))
        XCTAssertTrue(tile.waitForExistence(timeout: 5), "\(name) is still listed")
    }
}
