#if DEBUG && targetEnvironment(simulator)
import UIKit
import XCTest

/// Only the generated recordings on a fresh iPhone simulator. Never capture a
/// browser, a failed launch, or a player with an unfamiliar source or artist.
final class TelegramSongScreens: XCTestCase {
    private enum Sample: String { case tagged, filename, untagged }
    private enum Page: String { case cover = "Cover", lyrics = "Lyrics" }

    @MainActor
    func testTaggedSong() throws {
        try capture(.tagged, title: "星雲の便り", artist: "藍色カルテット")
    }

    @MainActor
    func testFilenameSong() throws {
        try capture(.filename, title: "Night-Train", artist: "East,西")
    }

    @MainActor
    func testUntaggedSong() throws {
        try capture(.untagged, title: "星雲_便り_試聴版", size: .extraExtraExtraLarge)
    }

    @MainActor
    private func capture(_ sample: Sample, title: String, artist: String? = nil,
                         size: UIContentSizeCategory = .large) throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["WHARF_SAMPLE_SONG"] = sample.rawValue
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-appearance", "dark", "-lyrics.onlineConsent.v1", "disabled",
                               "-UIPreferredContentSizeCategoryName", size.rawValue]
        app.launch()
        defer { app.terminate() }

        // Telegram presents only the title and optional artist in one
        // label. Match it whole: splitting on commas would lose part of East,西.
        let track = [title, artist].compactMap { $0 }.joined(separator: ", ")
        let allowed = [track]
        let lyrics = app.buttons[Page.lyrics.rawValue].firstMatch
        guard lyrics.waitForExistence(timeout: 45),
              lyrics.wait(for: \.isHittable, toEqual: true, timeout: 8),
              let identity = record(.cover, in: app, sample: sample, allowed: allowed) else {
            return XCTFail("Expected the sample on Cover with Lyrics available")
        }

        lyrics.tap()
        guard lyrics.wait(for: \.isSelected, toEqual: true, timeout: 8),
              record(.lyrics, in: app, sample: sample, allowed: [identity]) != nil else {
            return XCTFail("Expected timed lyrics below the same sample identity")
        }
    }

    @MainActor
    private func record(_ page: Page, in app: XCUIApplication, sample: Sample, allowed: [String]) -> String? {
        let deadline = Date().addingTimeInterval(12)
        repeat {
            if let root = try? app.snapshot(), let identity = visibleIdentity(in: root, on: page, allowed: allowed),
               app.state == .runningForeground {
                let attachment = XCTAttachment(screenshot: app.screenshot())
                attachment.name = "WharfExample-\(sample.rawValue)-\(page.rawValue.lowercased())"
                attachment.lifetime = .keepAlways
                add(attachment)
                return identity
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline
        return nil
    }

    // Read selection, spoken identity and the moving lyric together. Never
    // log the hierarchy or retain a failure screenshot under a public name.
    @MainActor
    private func visibleIdentity(in root: any XCUIElementSnapshot, on page: Page, allowed: [String]) -> String? {
        var visible: [any XCUIElementSnapshot] = []
        @MainActor func visit(_ node: any XCUIElementSnapshot) {
            if !node.frame.isEmpty, root.frame.contains(node.frame) { visible.append(node) }
            for child in node.children { visit(child) }
        }
        visit(root)
        guard !visible.contains(where: { $0.elementType == .alert || $0.elementType == .keyboard }),
              let summary = visible.first(where: {
                  allowed.contains($0.label) && ["Playing", "Paused"].contains($0.value as? String ?? "")
              }), let tab = visible.first(where: {
                  $0.elementType == .button && $0.label == page.rawValue && $0.isEnabled && $0.isSelected
              }), summary.frame.maxY < tab.frame.minY else { return nil }

        // A selected line below the picker distinguishes the timed reader
        // from a panel that has switched tabs but is still loading lyrics.
        if page == .lyrics {
            guard visible.contains(where: {
                $0.elementType == .button && $0.isSelected && $0.frame.minY >= tab.frame.maxY
            }) else { return nil }
        }
        return summary.label
    }
}
#endif
