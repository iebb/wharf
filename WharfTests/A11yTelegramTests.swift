import Foundation
import Testing
@testable import Wharf

/// Accessibility pass §4.12 / copy §5: the flood-wait Try Again shows a
/// clock countdown and speaks the wait in words.
struct A11yTelegramTests {
    private let locale = Locale(identifier: "en_US")

    @Test func floodWaitVisibleTitleCountsDown() {
        #expect(TelegramRetryButton.title(remaining: 42) == "Try Again in 0:42")
        // Partial seconds round up, like the sign-in countdown.
        #expect(TelegramRetryButton.title(remaining: 41.2) == "Try Again in 0:42")
        #expect(TelegramRetryButton.title(remaining: 0) == "Try Again")
        #expect(TelegramRetryButton.title(remaining: -3) == "Try Again")
    }

    @Test func floodWaitSpokenTitleUsesWords() {
        #expect(TelegramRetryButton.spokenTitle(remaining: 42, locale: locale) == "Try again in 42 seconds")
        #expect(TelegramRetryButton.spokenTitle(remaining: 41.2, locale: locale) == "Try again in 42 seconds")
        #expect(TelegramRetryButton.spokenTitle(remaining: 1, locale: locale) == "Try again in 1 second")
        #expect(TelegramRetryButton.spokenTitle(remaining: 120, locale: locale) == "Try again in 2 minutes")
        let mixed = TelegramRetryButton.spokenTitle(remaining: 65, locale: locale)
        #expect(mixed.hasPrefix("Try again in 1 minute"))
        #expect(mixed.hasSuffix("5 seconds"))
        #expect(!mixed.contains(":"))
    }

    @Test func floodWaitSpokenTitleAfterTheWait() {
        #expect(TelegramRetryButton.spokenTitle(remaining: 0, locale: locale) == "Try Again")
    }
}
