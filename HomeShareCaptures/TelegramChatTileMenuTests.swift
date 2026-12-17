import XCTest

/// In a Telegram chat's Grid and Photos, files sit side by side in lines. A
/// tile's long-press menu must act on that tile: while the tiles were in one
/// List row, every tile got the first tile's menu, so Get Info, Copy To and
/// Share named another file. These tests long-press a tile that is not first
/// in its line, open each of those actions and check it names the pressed
/// tile, then cancel, so nothing is copied or sent. Uses the DEBUG sample
/// Telegram account (WHARF_SAMPLE_HOME, WHARF_SAMPLE_TELEGRAM=media): invented
/// files in memory, nothing reaches Telegram.
final class TelegramChatTileMenuTests: XCTestCase {
    private var app: XCUIApplication!
    private let chat = "Regatta Photos"
    private let names = ["Harbour Lights.jpg", "Blue Dinghy.jpg", "Regatta Notes.txt", "Lighthouse at Dusk.jpg", "Pier Morning.jpg"]

    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testGridTileMenuActsOnPressedTile() {
        openSampleChat()
        choose("Grid")
        let tiles = names.map { name in (button(name), name) }
        XCTAssertTrue(tiles[1].0.waitForExistence(timeout: 10), "Blue Dinghy.jpg tile in Grid")
        let (tile, name) = laterTileInLine(tiles)
        checkMenu(on: tile, name: name)
    }

    @MainActor
    func testPhotosTileMenuActsOnPressedPhoto() {
        openSampleChat()
        choose("Photos")
        let photos = app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", ", photo"))
        XCTAssertTrue(photos.element(boundBy: 2).waitForExistence(timeout: 10), "three photos")
        let shown = photos.allElementsBoundByIndex.filter { $0.isHittable }
            .map { element in (element, String(element.label.dropLast(", photo".count))) }
        let (_, name) = laterTileInLine(shown)
        checkMenu(on: button("\(name), photo"), name: name)
    }

    // MARK: Steps

    @MainActor
    private func openSampleChat() {
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchEnvironment["WHARF_SAMPLE_HOME"] = "1"
        app.launchEnvironment["WHARF_SAMPLE_TELEGRAM"] = "media"
        app.launchArguments = ["-appearance", "light"]
        app.launch()
        let place = app.descendants(matching: .any)["connection-Telegram"].firstMatch
        XCTAssertTrue(place.waitForExistence(timeout: 15), "Telegram place")
        place.tap()
        let row = app.descendants(matching: .any)["telegram-chat-" + chat].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(chat) in the chat list")
        row.tap()
        XCTAssertTrue(app.navigationBars[chat].waitForExistence(timeout: 10), "\(chat) opened")
    }

    /// Picks a view in View Options.
    @MainActor
    private func choose(_ view: String) {
        let options = app.buttons["View Options"].firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 5), "View Options")
        options.tap()
        let choice = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", view)).firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 5), "\(view) choice")
        choice.tap()
    }

    @MainActor
    private func button(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    /// The first tile with another tile before it in the same line.
    @MainActor
    private func laterTileInLine(_ tiles: [(XCUIElement, String)]) -> (XCUIElement, String) {
        let framed = tiles.filter { $0.0.exists }.map { ($0.0, $0.1, $0.0.frame) }
        let later = framed.filter { tile in
            framed.contains { other in abs(other.2.minY - tile.2.minY) < 2 && other.2.minX < tile.2.minX - 10 }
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
            let dismiss = app.descendants(matching: .any)["Dismiss context menu"].firstMatch
            if dismiss.exists { dismiss.tap() }
        }
        item.tap()
    }

    @MainActor
    private func checkMenu(on tile: XCUIElement, name: String) {
        // Get Info names the pressed tile.
        openMenu(tile, choose: "Get Info")
        XCTAssertTrue(app.navigationBars["Get Info"].waitForExistence(timeout: 5), "Get Info sheet")
        let info = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Name, \(name)")).firstMatch
        XCTAssertTrue(info.waitForExistence(timeout: 5), "Get Info names \(name)")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Get Info"].waitForNonExistence(timeout: 5))

        // Copy To… copies the pressed tile.
        openMenu(tile, choose: "Copy To…")
        let copy = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Copy “\(name)” To")).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5), "Copy sheet names \(name)")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(copy.waitForNonExistence(timeout: 5))

        // Share shares the pressed tile's file: the sheet's header names it.
        openMenu(tile, choose: "Share")
        let title = (name as NSString).deletingPathExtension
        let share = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 30), "share sheet names \(title)")
        // The sheet closes by tapping outside it, or by Close where it fills the screen.
        let outside = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ OR label == %@ OR (elementType == %d AND label == %@)",
            "dismiss popup", "dismiss popup", XCUIElement.ElementType.button.rawValue, "Close")).firstMatch
        XCTAssertTrue(outside.waitForExistence(timeout: 5), "a way to close the share sheet")
        outside.tap()
        XCTAssertTrue(share.waitForNonExistence(timeout: 20), "share sheet closed")
        XCTAssertTrue(tile.waitForExistence(timeout: 5), "\(name) is still listed")
    }
}
