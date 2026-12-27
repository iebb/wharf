#if DEBUG && targetEnvironment(simulator)
import UIKit
import XCTest

/// On-device text samples and the in-memory Regatta Photos chat only.
final class BrowserReadabilityUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor
    private func launch(size: UIContentSizeCategory, chat: Bool = false) throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "Compact iPhone layout")
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["WHARF_SAMPLE_HOME"] = "1"
        if chat { app.launchEnvironment["WHARF_SAMPLE_TELEGRAM"] = "media" }
        else { app.launchEnvironment["WHARF_UI_FIXTURES"] = "1" }
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-appearance", size == .large ? "light" : "dark",
                               "-UIPreferredContentSizeCategoryName", size.rawValue]
        app.launch()
        return app
    }

    @MainActor
    private func tap(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<4 {
            if element.waitForExistence(timeout: 3), element.isHittable { element.tap(); return }
            app.swipeUp()
        }
        XCTFail("Missing sample control")
    }

    @MainActor
    func testFileListDefaultHeightAndAXGrowth() throws {
        for size in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
            let app = try launch(size: size)
            defer { app.terminate() }
            tap(app.descendants(matching: .any)["on-my-device"].firstMatch, in: app)
            let editor = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Editor samples'")).firstMatch
            tap(editor, in: app)
            XCTAssertTrue(app.navigationBars["Editor samples"].waitForExistence(timeout: 8))
            tap(app.buttons["View Options"].firstMatch, in: app)
            tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'List'")).firstMatch, in: app)
            let row = app.buttons["Locked notes.txt"].firstMatch
            XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 8))
            if size == .large {
                XCTAssertEqual(row.frame.height, 64, accuracy: 2)
                let next = app.buttons["README.md"].firstMatch
                XCTAssertTrue(next.exists)
                XCTAssertEqual(abs(next.frame.midY - row.frame.midY), 64, accuracy: 2)
            } else {
                XCTAssertGreaterThan(row.frame.height, 100, "AX rows must grow for a stacked icon, name and metadata")
            }
            let prompt = app.textFields["Search This Folder"].firstMatch
            XCTAssertTrue(prompt.exists)
            try checkHintInk(prompt, light: size == .large)
            XCTAssertTrue(app.buttons["Transfers"].firstMatch.isHittable)
        }
    }

    /// Sample only the center of the untouched, empty field, excluding glass edges and icons.
    @MainActor
    private func checkHintInk(_ field: XCUIElement, light: Bool) throws {
        let image = try XCTUnwrap(field.screenshot().image.cgImage)
        let center = CGRect(x: image.width / 4, y: image.height / 3, width: image.width / 4, height: image.height / 3)
        let hint = try XCTUnwrap(image.cropping(to: center))
        var gray = [UInt8](repeating: 0, count: hint.width * hint.height)
        try gray.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: hint.width, height: hint.height,
                                                 bitsPerComponent: 8, bytesPerRow: hint.width,
                                                 space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(hint, in: CGRect(x: 0, y: 0, width: hint.width, height: hint.height))
        }
        // The old placeholder was ~195 in light and ~92 in dark; allow for antialiasing.
        if light { XCTAssertLessThan(try XCTUnwrap(gray.min()), 130) }
        else { XCTAssertGreaterThan(try XCTUnwrap(gray.max()), 140) }
    }

    @MainActor
    func testAXChatSelectionMovesIntoMoreButDoneStaysVisible() throws {
        let app = try launch(size: .accessibilityExtraExtraExtraLarge, chat: true)
        defer { app.terminate() }
        tap(app.descendants(matching: .any)["connection-Telegram"].firstMatch, in: app)
        tap(app.descendants(matching: .any)["telegram-chat-Regatta Photos"].firstMatch, in: app)
        let bar = app.navigationBars["Regatta Photos"]
        XCTAssertTrue(bar.waitForExistence(timeout: 8))
        XCTAssertFalse(bar.buttons["Select"].exists)
        tap(bar.buttons["Folder Options"].firstMatch, in: app)
        tap(app.buttons["Select Files"].firstMatch, in: app)
        tap(bar.buttons["Done"].firstMatch, in: app)
        XCTAssertTrue(bar.buttons["Done"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(bar.buttons["Select"].exists)
    }
}
#endif
