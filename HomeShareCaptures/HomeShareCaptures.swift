import UIKit
import XCTest

/// Native captures for Home and Save to Wharf (design rev. 2 §9). Drives the
/// DEBUG app with invented places (WHARF_SAMPLE_HOME) and the Save to Wharf
/// sheet's own views and model over the app (WHARF_SAMPLE_SHARE). Nothing is
/// written to a server or sent. Attachment names: <scene>_<appearance>_<text>.
final class HomeShareCaptures: XCTestCase {
    private var app: XCUIApplication!
    private var tag = ""

    override func setUp() { continueAfterFailure = true }

    private func launch(dark: Bool = false, large: Bool = false, home: String = "1", share: String? = nil, width320: Bool = false, iconPhoto: String? = nil,
                        telegram: String? = nil) {
        app?.terminate()
        app = XCUIApplication()
        app.launchEnvironment["WHARF_SAMPLE_HOME"] = home
        if let share { app.launchEnvironment["WHARF_SAMPLE_SHARE"] = share }
        if width320 { app.launchEnvironment["WHARF_SAMPLE_WIDTH"] = "320" }
        if let iconPhoto { app.launchEnvironment["WHARF_SAMPLE_ICON_PHOTO"] = iconPhoto }
        if let telegram { app.launchEnvironment["WHARF_SAMPLE_TELEGRAM"] = telegram }
        app.launchArguments = ["-appearance", dark ? "dark" : "light"]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        tag = (dark ? "dark" : "light") + (large ? "_ax5" : "_default") + (width320 ? "_320" : "")
        pause(1.5)
    }

    @discardableResult
    private func waitFor(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 10) -> Bool {
        let found = element.waitForExistence(timeout: timeout)
        if !found { shot("MISSING-\(what.replacingOccurrences(of: " ", with: "-"))") }
        return found
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "\(name)_\(tag)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval = 0.8) { Thread.sleep(forTimeInterval: seconds) }

    private func id(_ identifier: String) -> XCUIElement { app.descendants(matching: .any)[identifier].firstMatch }

    private func button(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
    }

    private func openViewOptions() {
        let options = app.buttons["View Options"].firstMatch
        if waitFor(options, "View Options") { options.tap() }
        pause()
    }

    private func dismissMenu() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()
        pause(0.6)
    }

    private func choose(_ label: String) {
        openViewOptions()
        let choice = button(label)
        if waitFor(choice, "choice-\(label)", timeout: 5) { choice.tap() } else { dismissMenu() }
        pause()
    }

    private func openSettings() {
        let gear = id("settings")
        if waitFor(gear, "settings gear") { gear.tap(); pause(1.2) }
    }

    private func search(_ text: String) {
        let field = app.textFields["Find a Location"].firstMatch
        if waitFor(field, "search field") { field.tap(); field.typeText(text); pause(1) }
    }

    // MARK: 1–2 Home List and Grid, View Options, relaunch

    func test1HomeListGrid() {
        for dark in [false, true] {
            launch(dark: dark)
            choose("List")
            shot("01-home-list")
            openViewOptions(); shot("02-view-options-list"); dismissMenu()
            choose("Grid")
            shot("03-home-grid")
            openViewOptions(); shot("04-view-options-grid"); dismissMenu()
        }
        // Grid is saved per device and survives a relaunch.
        launch(dark: false)
        shot("05-grid-after-relaunch")
        choose("List")
    }

    // MARK: 3 Empty Connections and a search with no connection match

    func test2EmptyAndSearch() {
        launch(home: "empty")
        choose("List"); shot("06-empty-connections-list")
        choose("Grid"); shot("07-empty-connections-grid")
        launch()
        choose("List")
        search("Work"); shot("08-search-no-connection-list")
        choose("Grid"); shot("09-search-no-connection-grid")
        let field = app.textFields["Find a Location"].firstMatch
        field.typeText("zzz"); pause(); shot("10-search-no-results")
        launch()
        choose("List")
    }

    // MARK: 4 Accessibility size with Grid saved; 320 pt Grid

    func test3LargeTextAndNarrow() {
        launch()
        choose("Grid")
        launch(large: true)
        shot("11-ax5-grid-saved-shows-list")
        openViewOptions(); shot("12-ax5-view-options-line"); dismissMenu()
        launch(width320: true)
        shot("13-grid-320")
        launch()
        choose("List")
    }

    // MARK: 5 Save to Wharf

    private func primary() -> XCUIElement { id("share-primary") }

    func test4ShareStates() {
        launch(share: "ready")
        waitFor(primary(), "share sheet")
        pause(1.5)
        shot("20-share-ready")

        launch(share: "saving")
        if waitFor(primary(), "share sheet") { primary().tap() }
        pause(2.5)
        shot("21-share-saving")
        let stop = id("share-cancel")
        if waitFor(stop, "Stop") { stop.tap() }
        pause(1)
        shot("22-share-after-stop")

        launch(share: "saved")
        if waitFor(primary(), "share sheet") { primary().tap() }
        pause(3)
        shot("23-share-saved")

        launch(share: "failure")
        if waitFor(primary(), "share sheet") { primary().tap() }
        pause(3)
        shot("24-share-one-failure")
    }

    func test5ShareTelegramAndPicker() {
        launch(share: "telegram")
        waitFor(primary(), "share sheet")
        pause(1.5)
        shot("25-share-telegram-writable")
        primary().tap()
        pause(1.2)
        shot("26-share-telegram-confirmation")
        let send = button("Send 3 Files")
        if waitFor(send, "confirm send", timeout: 5) { send.tap() }
        pause(1.2)
        shot("27-share-telegram-continuing")

        launch(share: "saved-messages")
        waitFor(primary(), "share sheet")
        pause(1.5)
        shot("28-share-saved-messages")

        launch(share: "readonly")
        waitFor(primary(), "share sheet")
        pause(1.5)
        shot("29-share-telegram-readonly")

        launch(share: "ready")
        let destination = id("share-destination")
        if waitFor(destination, "destination") { destination.tap() }
        pause(1.2)
        shot("30-share-save-to-picker")
        let nas = id("place-Home NAS")
        if waitFor(nas, "Home NAS") { nas.tap() }
        pause(1.2)
        shot("31-share-browse-home-nas")
        // Back again from a fresh sheet; the picker's back button isn't
        // reliably the first bar button on iPhone.
        launch(share: "ready")
        if waitFor(destination, "destination") { destination.tap() }
        pause(1.2)
        let telegram = id("place-Telegram")
        if waitFor(telegram, "Telegram") { telegram.tap() }
        pause(1.2)
        shot("32-share-browse-telegram")
    }

    // MARK: 6 iPad

    func test6Pad() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        launch()
        guard app.windows.firstMatch.frame.width >= 1000 else {
            XCUIDevice.shared.orientation = .portrait
            throw XCTSkip("iPad only")
        }
        choose("Grid")
        shot("40-ipad-sidebar-home-grid-pane")
        launch(dark: true)
        shot("41-ipad-sidebar-home-grid-pane")
        launch()
        choose("List")
        shot("42-ipad-sidebar-home-list-pane")
        // Choosing a place in the pane opens it beside the sidebar.
        let nas = id("connection-Home NAS")
        if nas.exists { nas.tap(); pause(1.5); shot("43-ipad-sidebar-selected") }
        let home = id("sidebar-home")
        if waitFor(home, "sidebar home", timeout: 5) { home.tap(); pause(1.2); shot("44-ipad-sidebar-back-home") }
        choose("Grid")
        openSettings()
        shot("settings-grid")
        if waitFor(button("Done"), "settings done", timeout: 4) { button("Done").tap(); pause(0.6) }
        choose("List")
        openSettings()
        shot("settings-list")
        XCUIDevice.shared.orientation = .portrait
    }

    // MARK: Review 1 fixes (iPhone light)

    func test8Review1Fixes() {
        launch(share: "telegram")
        if waitFor(primary(), "share sheet") { primary().tap() }
        pause(1.2)
        shot("review1-fix-1-telegram-confirmation")

        launch()
        choose("Grid")
        launch(width320: true)
        shot("review1-fix-2-grid-320")

        launch(share: "ready")
        waitFor(primary(), "share sheet")
        pause(2)
        shot("review1-fix-3-ready-pdf")
        let destination = id("share-destination")
        if waitFor(destination, "destination") { destination.tap() }
        pause(1.2)
        shot("review1-fix-4-signin-row")

        launch(share: "saving")
        if waitFor(primary(), "share sheet") { primary().tap() }
        pause(2.5)
        shot("review1-fix-5-saving")
        launch()
        choose("List")
    }

    // MARK: Build 5: Telegram folder tabs and density (spec §6)

    private var isPad: Bool { app.windows.firstMatch.frame.width >= 700 }

    /// Opens the sample Telegram account's root (invented chats, no network).
    private func openTelegramRoot(expectChat: String = "Harbour Crew") {
        let place = id("connection-Telegram")
        if waitFor(place, "Telegram place") { place.tap() }
        XCTAssertTrue(waitFor(id("telegram-chat-" + expectChat), "Telegram root"))
        pause(1)
    }

    /// XCUI's activation point may be invalid for a partly clipped pill.
    /// Use a comfortable point inside the visible portion of the strip.
    private func visibleTelegramTab(_ storage: String, inside strip: CGRect) -> CGRect? {
        let capsule = id("telegram-tab-" + storage)
        guard capsule.exists else { return nil }
        let visible = capsule.frame.intersection(strip)
        return visible.width >= 28 && visible.height >= 28 ? visible : nil
    }

    private func tab(_ storage: String) {
        let row = id("telegram-tabs")
        XCTAssertTrue(waitFor(row, "Telegram Folders"))
        let bounds = row.frame.intersection(app.frame).insetBy(dx: 8, dy: 0)
        // SwiftUI can expose the scroller's AX frame all the way to y=0.
        // Use actual pill geometry for the swipe band, not that frame's y.
        guard let pill = ["all", "2", "3", "4", "5", "6", "7", "8", "9"]
            .lazy.compactMap({ self.visibleTelegramTab($0, inside: bounds) }).first else {
            XCTFail("No visible folder tab to establish the swipe band")
            return
        }
        let strip = CGRect(x: bounds.minX, y: pill.minY, width: bounds.width, height: pill.height)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: x - app.frame.minX, dy: y - app.frame.minY))
        }
        for towardEnd in [true, true, true, false, false, false] where visibleTelegramTab(storage, inside: strip) == nil {
            let start = point(towardEnd ? strip.maxX - 12 : strip.minX + 12, strip.midY)
            let end = point(towardEnd ? strip.minX + 12 : strip.maxX - 12, strip.midY)
            start.press(forDuration: 0.05, thenDragTo: end)
            pause(0.5)
        }
        guard let visible = visibleTelegramTab(storage, inside: strip) else {
            XCTFail("Folder tab \(storage) should be visible and tappable")
            return
        }
        point(visible.midX, visible.midY).tap()
        pause(1)
    }

    private func assertTelegramTop(list: Bool) {
        let all = id("telegram-tab-all")
        let saved = id("telegram-chat-Saved Messages")
        let harbour = id("telegram-chat-Harbour Crew")
        let strip = id("telegram-tabs").frame.intersection(app.frame)
        XCTAssertNotNil(visibleTelegramTab("all", inside: strip))
        XCTAssertTrue(saved.isHittable)
        XCTAssertGreaterThanOrEqual(saved.frame.minY, all.frame.maxY + 8)
        if list {
            // Accessibility rows share the same origins as their labels;
            // compare consecutive origins to catch platform row padding.
            let atlas = id("telegram-chat-Project Atlas")
            for pitch in [harbour.frame.minY - saved.frame.minY, atlas.frame.minY - harbour.frame.minY] {
                XCTAssertEqual(pitch, 56, accuracy: 1)
            }
        } else {
            XCTAssertEqual(harbour.frame.minY, saved.frame.minY, accuracy: 1, "Grid shows its first row")
        }
    }

    private func searchChats(_ text: String) {
        let field = app.textFields["Search Chats"].firstMatch
        if waitFor(field, "Search Chats") { field.tap(); field.typeText(text); pause(1) }
    }

    /// §6 1, 2, 3, 5: List and Grid with tabs, folders with and without
    /// Saved Messages, the empty folder, and search inside a tab.
    func test11TelegramTabs() throws {
        for dark in [false, true] {
            launch(dark: dark, telegram: "folders")
            if isPad { throw XCTSkip("iPhone only; see test14TelegramPad") }
            openTelegramRoot()
            tab("all")
            choose("List")
            assertTelegramTop(list: true)
            shot("b5-01-list-all-chats")
            tab("2"); shot("b5-02-list-work-with-saved")
            tab("3"); shot("b5-03-list-music-no-saved")
            tab("8"); shot("b5-05-empty-folder")
            tab("all")
            choose("Grid")
            assertTelegramTop(list: false)
            shot("b5-04-grid-all-chats")
            tab("2"); shot("b5-04b-grid-work")
            searchChats("Design"); shot("b5-04c-search-in-work")
            launch(dark: dark, telegram: "folders")
            openTelegramRoot()
            tab("all")
            choose("List")
        }
    }

    /// Narrow regression: returning from a short tab must not make the
    /// layout switch scroll past the first All Chats row.
    func test15TelegramDarkLayoutSwitch() throws {
        launch(dark: true, telegram: "folders")
        if isPad { throw XCTSkip("iPhone only") }
        openTelegramRoot()
        tab("all")
        choose("List")
        tab("8")
        tab("all")
        assertTelegramTop(list: true)
        shot("b5-dark-list-after-empty")
        choose("Grid")
        shot("b5-dark-grid-after-empty")
        assertTelegramTop(list: false)
    }

    /// §6 4 and 6: no folders, no band; a long name and a restored tab.
    func test12TelegramNoFoldersAndLongName() throws {
        for dark in [false, true] {
            launch(dark: dark, telegram: "nofolders")
            if isPad { throw XCTSkip("iPhone only; see test14TelegramPad") }
            openTelegramRoot()
            choose("List")
            XCTAssertFalse(id("telegram-tabs").exists)
            shot("b5-06-no-folders-list")
            choose("Grid")
            XCTAssertFalse(id("telegram-tabs").exists)
            shot("b5-07-no-folders-grid")
            choose("List")
        }
        launch(telegram: "folders-long")
        openTelegramRoot()
        tab("all")
        shot("b5-08-long-folder-name")
        tab("7")
        shot("b5-09-travel-selected")
        // Remembered per account and scrolled back into view on launch.
        launch(telegram: "folders-long")
        openTelegramRoot(expectChat: "Weekend Trips")
        let strip = id("telegram-tabs").frame.intersection(app.frame)
        XCTAssertNotNil(visibleTelegramTab("7", inside: strip), "Restored selection should scroll into view")
        shot("b5-10-travel-restored-after-relaunch")
        tab("all")
    }

    /// §6 7: the largest accessibility size, tab row and rows.
    func test13TelegramLargeText() throws {
        for dark in [false, true] {
            launch(dark: dark, large: true, telegram: "folders")
            if isPad { throw XCTSkip("iPhone only; see test14TelegramPad") }
            openTelegramRoot()
            tab("all")
            shot("b5-11-ax5-all-chats")
            tab("2"); shot("b5-12-ax5-work")
            tab("all")
        }
    }

    /// §6 8: iPad content pane with tabs, List and Grid.
    func test14TelegramPad() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        for dark in [false, true] {
            launch(dark: dark, telegram: "folders")
            guard isPad else { throw XCTSkip("iPad only") }
            openTelegramRoot()
            tab("all")
            choose("List"); shot("b5-13-ipad-list-all-chats")
            tab("2"); shot("b5-14-ipad-list-work")
            choose("Grid"); shot("b5-15-ipad-grid-work")
            tab("all"); shot("b5-16-ipad-grid-all-chats")
            choose("List")
        }
    }

    // MARK: Icons and Add Connection

    func test9IconsAndAddConnection() {
        for dark in [false, true] {
            launch(dark: dark, iconPhoto: "good")
            choose("List")
            shot("icons-home-list")
            choose("Grid")
            shot("icons-home-grid")
            choose("List")
            openIconEditor("connection-Home NAS")
            if waitFor(id("icon-default"), "Default") { id("icon-default").tap() }
            shot("change-icon-default")
            if waitFor(id("icon-photo"), "Photo") { id("icon-photo").tap() }
            shot("change-icon-photo")
            if waitFor(button("House"), "House symbol") { button("House").tap() }
            shot("change-icon-symbol")
        }
        launch()
        choose("List")
        let nas = id("connection-Home NAS")
        if waitFor(nas, "Home NAS") { nas.press(forDuration: 1.1) }
        shot("change-icon-menu-connection")
        launch()
        choose("List")
        let device = id("on-my-device")
        if waitFor(device, "On My iPhone") { device.press(forDuration: 1.1) }
        shot("change-icon-menu-device")

        launch(iconPhoto: "bad")
        choose("List")
        openIconEditor("connection-Home NAS")
        if waitFor(id("icon-photo"), "Choose Photo") { id("icon-photo").tap() }
        shot("change-icon-photo-error")

        launch(home: "fallback")
        choose("List")
        shot("icons-fallback-webdav-telegram")
        openIconEditor("connection-Cloud Docs")
        shot("change-icon-webdav-no-icon")
        launch(home: "fallback")
        choose("List")
        openIconEditor("connection-Telegram")
        shot("change-icon-telegram-no-photo")

        launch(share: "ready")
        if waitFor(id("share-destination"), "destination") { id("share-destination").tap() }
        shot("icons-save-to-picker")
        if waitFor(id("place-Cloud Docs"), "Cloud Docs") { id("place-Cloud Docs").press(forDuration: 1.1) }
        shot("icons-save-to-no-context-menu")

        for dark in [false, true] {
            launch(dark: dark)
            let add = id("add-connection")
            if waitFor(add, "Add Connection") { add.tap() }
            pause(1.2)
            shot("add-connection-grid")
        }
        launch()
        choose("List")
    }

    private func openIconEditor(_ identifier: String) {
        let place = id(identifier)
        if waitFor(place, identifier) { place.press(forDuration: 1.1) }
        let change = button("Change Icon")
        if waitFor(change, "Change Icon", timeout: 5) { change.tap() }
        pause(1)
    }

    // MARK: Settings

    func test10Settings() {
        for dark in [false, true] {
            launch(dark: dark)
            openSettings()
            shot("settings")
        }
        launch(large: true)
        openSettings()
        shot("settings")
        launch()
        choose("List")
    }

    // MARK: Build 5 visual review (short, fixture-only capture cases)

    func testBuild5SaveToUnavailableLight() { captureUnavailable() }
    func testBuild5SaveToUnavailableDark() { captureUnavailable(dark: true) }

    private func captureUnavailable(dark: Bool = false) {
        launch(dark: dark, share: "ready")
        let destination = id("share-destination")
        guard waitFor(destination, "destination") else { return }
        destination.tap()
        let unavailable = id("place-Studio FTP")
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["place-Studio FTP"].exists)
        pause()
        shot("b5-save-to-unavailable")
    }

    func testBuild5IconSelectionsLight() { captureIconSelections() }
    func testBuild5IconSelectionsDark() { captureIconSelections(dark: true) }

    private func captureIconSelections(dark: Bool = false) {
        launch(dark: dark, iconPhoto: "good")
        choose("List")
        openIconEditor("connection-Home NAS")
        let defaultRow = id("icon-default")
        guard waitFor(defaultRow, "Default icon row") else { return }
        shot("b5-change-icon-default")

        let photo = id("icon-photo")
        photo.tap()
        waitForSelection(photo)
        XCTAssertEqual(photo.label, "Photo")
        XCTAssertFalse(defaultRow.isSelected)
        shot("b5-change-icon-photo")

        let house = button("House")
        let grey = button("Grey")
        // XCUI window-coordinate conversion can report 43.99999999999994 for 44 pt.
        XCTAssertEqual(grey.frame.width, 44, accuracy: 0.01)
        XCTAssertEqual(grey.frame.height, 44, accuracy: 0.01)
        XCTAssertTrue(grey.isHittable)
        house.tap()
        grey.tap()
        waitForSelection(house)
        XCTAssertTrue(grey.isSelected)
        XCTAssertFalse(photo.isSelected)
        shot("b5-change-icon-grey-house")
    }

    private func waitForSelection(_ element: XCUIElement) {
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
        pause(1)
    }

    private func openAddConnection() -> XCUIElement {
        let add = id("add-connection")
        if waitFor(add, "Add Connection") { add.tap() }
        let telegram = id("service-telegram")
        _ = waitFor(id("service-s3"), "catalogue")
        pause()
        return telegram
    }

    func testBuild5AddConnectionLargestText() {
        launch(large: true)
        let telegram = openAddConnection()
        let s3 = id("service-s3")
        let ftp = id("service-ftp")
        XCTAssertEqual(s3.frame.minX, ftp.frame.minX, accuracy: 1)
        XCTAssertGreaterThanOrEqual(ftp.frame.minY, s3.frame.maxY)
        shot("b5-add-connection-one-column")
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<5 {
            scroll.swipeUp()
            pause(0.3)
        }
        assertTelegramClearsSearch(telegram)
    }

    func testBuild5AddConnectionClearanceAndSearch() {
        launch()
        let telegram = openAddConnection()
        app.scrollViews.firstMatch.swipeUp()
        pause()
        assertTelegramClearsSearch(telegram)
        assertAddConnectionSearch()
    }

    func testBuild5AddConnectionSearchDark() {
        launch(dark: true)
        _ = openAddConnection()
        assertAddConnectionSearch()
    }

    func testBuild5AddConnectionSearchLargestText() {
        launch(large: true)
        _ = openAddConnection()
        assertAddConnectionSearch()
    }

    private func assertAddConnectionSearch() {
        let field = app.searchFields.firstMatch
        guard waitFor(field, "Search Services", timeout: 5) else {
            XCTFail("Search Services did not appear")
            return
        }
        let keyboard = app.keyboards.firstMatch
        let emptyTitle = app.staticTexts["No Matching Services"]
        let webDAV = id("service-webdav")
        field.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        field.typeText("WebDAV")
        XCTAssertTrue(webDAV.waitForExistence(timeout: 5))
        XCTAssertFalse(id("service-s3").exists)
        pause()
        shot("b5-add-connection-one-result")
        field.typeText("zzzz")
        XCTAssertTrue(emptyTitle.waitForExistence(timeout: 5))
        pause(1.5) // Let the native search transition settle before sampling the viewport.
        shot("b5-add-connection-no-results")

        // Accessibility existence alone passed when the overlay was visually blank.
        XCTAssertTrue(keyboard.exists)
        XCTAssertTrue(field.isHittable)
        XCTAssertEqual(field.value as? String, "WebDAVzzzz")
        XCTAssertTrue(emptyTitle.isHittable)
        XCTAssertFalse(webDAV.exists)
        let content = app.scrollViews.containing(.staticText, identifier: "No Matching Services").firstMatch
        XCTAssertTrue(content.exists, "The empty state belongs in the scroll content")
        let viewport = content.exists ? content.frame : CGRect.zero
        let titleFrame = emptyTitle.frame
        XCTAssertFalse(titleFrame.isEmpty)
        XCTAssertTrue(viewport.contains(titleFrame), "\(titleFrame) must fit in \(viewport)")
        XCTAssertLessThanOrEqual(titleFrame.maxY, field.frame.minY)
        XCTAssertLessThanOrEqual(titleFrame.maxY, keyboard.frame.minY)

        let accessibility = XCTAttachment(string: app.debugDescription)
        accessibility.name = "b5-add-connection-no-results-ax_\(tag)"
        accessibility.lifetime = .keepAlways
        add(accessibility)

        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))
        XCTAssertTrue(webDAV.waitForExistence(timeout: 5))
        XCTAssertTrue(webDAV.isHittable)
        XCTAssertFalse(emptyTitle.exists)
        XCTAssertTrue(keyboard.exists)
    }

    private func assertTelegramClearsSearch(_ telegram: XCUIElement) {
        shot("b5-add-connection-scrolled-end")
        let search = app.searchFields.firstMatch
        XCTAssertTrue(telegram.isHittable)
        XCTAssertTrue(search.isHittable)
        XCTAssertLessThanOrEqual(telegram.frame.maxY, search.frame.minY)
    }

    func testBuild5PhoneSettingsLight() { capturePhoneSettings() }
    func testBuild5PhoneSettingsDark() { capturePhoneSettings(dark: true) }
    func testBuild5PhoneSettingsLargestText() { capturePhoneSettings(large: true) }

    private func capturePhoneSettings(dark: Bool = false, large: Bool = false) {
        launch(dark: dark, large: large)
        openSettings()
        XCTAssertTrue(id("appearance-system").waitForExistence(timeout: 5))
        shot("b5-phone-settings")
        guard large else { return }
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<2 {
            scroll.swipeUp()
            pause()
        }
        shot("b5-phone-settings-storage")
        let version = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Version,")).firstMatch
        // Hittability alone permits a partially visible row (label visible,
        // value still below the viewport). Keep the whole element in frame.
        let safeFrame = scroll.frame.insetBy(dx: 1, dy: 18)
        for _ in 0..<4 {
            if version.exists, safeFrame.contains(version.frame), version.isHittable { break }
            scroll.swipeUp()
            pause()
        }
        XCTAssertTrue(version.exists && safeFrame.contains(version.frame) && version.isHittable)
        shot("b5-phone-settings-version")
    }

    func testBuild5PadSettingsCredit() {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        launch()
        openSettings()
        let credit = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Made with AirBuild")).firstMatch
        for _ in 0..<3 where !credit.isHittable {
            app.scrollViews.firstMatch.swipeUp()
            pause()
        }
        XCTAssertTrue(credit.isHittable)
        shot("b5-pad-settings-credit")
    }

    // MARK: Online lyrics opt-in

    private enum LyricsConsentCopy {
        static let title = "Turn On Online Lyrics?"
        static let cancel = "Cancel"
        static let confirm = "Turn On"
        static let footer = "Wharf uses lyrics from your files first. Online lookup is optional."
    }

    @MainActor
    func testLyricsOptInCancelOnPhone() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        XCUIDevice.shared.orientation = .portrait
        let lookup = startLyricsSettingsOff()
        shot("lyrics-off-iphone")

        let alert = openLyricsConsent(using: lookup)
        shot("lyrics-confirmation-iphone")
        alert.buttons[LyricsConsentCopy.cancel].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        assertLyricsLookup(lookup, value: "0")
    }

    @MainActor
    func testLyricsOptInPersistenceOnPhone() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        XCUIDevice.shared.orientation = .portrait
        var lookup = startLyricsSettingsOff()
        let alert = openLyricsConsent(using: lookup)
        alert.buttons[LyricsConsentCopy.confirm].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        assertLyricsLookup(lookup, value: "1")
        shot("lyrics-on-iphone")

        lookup = launchLyricsSettings() // terminates and relaunches; does not reset consent
        assertLyricsLookup(lookup, value: "1")
        turnLyricsLookupOff(lookup)

        lookup = launchLyricsSettings()
        assertLyricsLookup(lookup, value: "0")
    }

    @MainActor
    func testLyricsOptInConfirmationFitsOnPad() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "iPad only")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let lookup = startLyricsSettingsOff()
        let alert = openLyricsConsent(using: lookup)
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(window.width, window.height, "Expected landscape iPad")
        XCTAssertTrue(window.contains(alert.frame), "Alert outside the window")
        for element in [alert.staticTexts[LyricsConsentCopy.title], lyricsDisclosure(in: alert),
                        alert.buttons[LyricsConsentCopy.cancel], alert.buttons[LyricsConsentCopy.confirm]] {
            XCTAssertFalse(element.frame.isEmpty)
            XCTAssertTrue(alert.frame.contains(element.frame), "Content outside the alert: \(element.label)")
        }
        shot("lyrics-confirmation-ipad")
        alert.buttons[LyricsConsentCopy.cancel].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        assertLyricsLookup(lookup, value: "0")
    }

    private func launchLyricsSettings() -> XCUIElement {
        // The empty synthetic Home has no track to play; these tests only visit Settings.
        launch(home: "empty")
        let gear = id("settings")
        XCTAssertTrue(waitFor(gear, "settings gear"))
        gear.tap()
        let identified = id("lyrics-lookup")
        XCTAssertTrue(waitFor(identified, "lyrics lookup switch"))
        let native = app.switches["lyrics-lookup"].firstMatch
        let lookup = native.exists ? native : identified.switches.firstMatch
        XCTAssertTrue(lookup.exists, "Expected a native switch for lyrics-lookup")
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<3 where !lookup.isHittable { scroll.swipeUp() }
        XCTAssertTrue(lookup.isHittable)
        XCTAssertEqual(lookup.label, "Look Up Lyrics Online")
        XCTAssertTrue(app.staticTexts[LyricsConsentCopy.footer].exists)
        return lookup
    }

    private func startLyricsSettingsOff() -> XCUIElement {
        continueAfterFailure = false
        var lookup = launchLyricsSettings()
        // Disposable test destination only: revoke any leftover affirmative
        // consent through Settings, without clearing data or overriding defaults.
        if (lookup.value as? String) == "1" {
            turnLyricsLookupOff(lookup)
            lookup = launchLyricsSettings()
        }
        assertLyricsLookup(lookup, value: "0")
        return lookup
    }

    private func assertLyricsLookup(_ lookup: XCUIElement, value: String) {
        let state = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: lookup)
        XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 5), .completed, "Expected lyrics switch value \(value)")
    }

    private func tapLyricsLookup(_ lookup: XCUIElement) {
        // Some OS versions expose the native switch thumb as a nested switch.
        let control = lookup.switches.firstMatch
        (control.exists && control.isHittable ? control : lookup).tap()
    }

    private func turnLyricsLookupOff(_ lookup: XCUIElement) {
        tapLyricsLookup(lookup)
        let prompt = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: app.alerts.firstMatch)
        prompt.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [prompt], timeout: 1), .completed, "Turning lookup off must not prompt")
        assertLyricsLookup(lookup, value: "0")
    }

    private func lyricsDisclosure(in alert: XCUIElement) -> XCUIElement {
        alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "LRCLIB")).firstMatch
    }

    private func openLyricsConsent(using lookup: XCUIElement) -> XCUIElement {
        tapLyricsLookup(lookup)
        let alert = app.alerts.firstMatch
        XCTAssertTrue(waitFor(alert, "lyrics consent alert"))
        XCTAssertTrue(alert.staticTexts[LyricsConsentCopy.title].exists)
        let disclosure = lyricsDisclosure(in: alert)
        XCTAssertTrue(disclosure.exists)
        for detail in ["title", "artist", "album", "duration", "IP address", "audio or account details"] {
            XCTAssertTrue(disclosure.label.localizedCaseInsensitiveContains(detail), "Missing disclosure: \(detail)")
        }
        XCTAssertTrue(alert.buttons[LyricsConsentCopy.cancel].isHittable)
        XCTAssertTrue(alert.buttons[LyricsConsentCopy.confirm].isHittable)
        return alert
    }

    // MARK: Real share sheet (best effort)

    /// Photos → Share → Wharf in the system share sheet, then the extension.
    func test7PhotosShareSheet() {
        tag = "light_default"
        XCUIDevice.shared.orientation = .portrait
        let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        photos.launch()
        pause(3)
        // First launch shows What's New.
        let welcome = photos.buttons["Continue"].firstMatch
        if welcome.waitForExistence(timeout: 3) { welcome.tap(); pause(2) }
        shot("50-photos")
        // Photos asks for notifications on first launch.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let dontAllow = springboard.buttons["Don’t Allow"].firstMatch
        if dontAllow.waitForExistence(timeout: 4) { dontAllow.tap(); pause(1) }
        // First tile of the Library grid.
        photos.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: 0.22)).tap()
        pause(2)
        // What's New can appear only after the first tap.
        if welcome.waitForExistence(timeout: 2) {
            welcome.tap(); pause(2)
            photos.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: 0.22)).tap()
            pause(2)
        }
        shot("50b-photo-open")
        let share = photos.buttons["Share"].firstMatch
        if share.waitForExistence(timeout: 8) { share.tap() } else { shot("MISSING-photos-share") }
        pause(2.5)
        shot("51-system-share-sheet")
        var wharf = photos.descendants(matching: .any).matching(NSPredicate(format: "label == 'Wharf'")).firstMatch
        // A new share extension is listed under More until it's moved up.
        if !wharf.waitForExistence(timeout: 4) {
            let more = photos.descendants(matching: .any).matching(NSPredicate(format: "label == 'More'")).firstMatch
            if more.exists { more.tap(); pause(2); shot("51b-share-sheet-more") }
            wharf = photos.descendants(matching: .any).matching(NSPredicate(format: "label == 'Wharf'")).firstMatch
        }
        if wharf.waitForExistence(timeout: 5) {
            wharf.tap()
            pause(4)
            shot("52-save-to-wharf-extension")
            let cancel = photos.buttons["Cancel"].firstMatch
            if cancel.exists { cancel.tap() }
        } else {
            shot("MISSING-wharf-in-share-sheet")
        }
    }
}
