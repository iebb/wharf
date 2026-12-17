import Foundation
import Testing
import WharfTelegram
@testable import Wharf

/// Accessibility pass (connections): the spoken forms of Test Connection
/// results and Telegram sign-in waits.
struct A11yConnectionsTests {
    private let english = Locale(identifier: "en_US")

    @Test func testConnectionAnnouncesResultsOnly() {
        #expect(ConnectionTestAnnouncement.shouldAnnounce("Connection Successful"))
        #expect(ConnectionTestAnnouncement.shouldAnnounce("Couldn't Load Files"))
        #expect(!ConnectionTestAnnouncement.shouldAnnounce(""))
        #expect(!ConnectionTestAnnouncement.shouldAnnounce("Testing…"))
    }

    @Test func waitIsSpokenInWordsWhileTheButtonShowsClockDigits() {
        #expect(TelegramText.countdown(42) == "0:42")
        #expect(TelegramSignInText.spokenDuration(42, locale: english) == "42 seconds")
        #expect(TelegramSignInText.spokenDuration(41.2, locale: english) == "42 seconds")
        #expect(TelegramSignInText.spokenDuration(1, locale: english) == "1 second")
        let longer = TelegramSignInText.spokenDuration(102, locale: english)
        #expect(longer.contains("1 minute") && longer.contains("42 seconds"))
        #expect(!longer.contains(":"))
        #expect(TelegramSignInText.spokenRetry(42, locale: english) == "Try again in 42 seconds")
    }

    @Test func floodWaitErrorGetsSpokenTextOtherErrorsDoNot() {
        let now = Date()
        let shown = "Telegram is limiting requests. Try again in 0:42."
        let spoken = TelegramSignInText.spoken(TelegramError.floodWait(seconds: 42), shown: shown, now: now)
        #expect(spoken?.text(for: shown)?.contains("42 second") == true)
        #expect(spoken?.text(for: shown)?.contains("0:42") == false)
        // Once a different error is shown, the words no longer apply.
        #expect(spoken?.text(for: "That code isn't correct. Try again.") == nil)
        #expect(TelegramSignInText.spoken(TelegramError.invalidCode, shown: "That code isn't correct. Try again.", now: now) == nil)
    }
}
