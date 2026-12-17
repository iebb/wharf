import Foundation
import Testing
@testable import Wharf

/// Spoken values for the Now Playing scrubber and speed control
/// (accessibility pass §4.8, §4.9; copy camo-copy-5514 §5).
@Suite(.timeLimit(.minutes(1)))
struct A11yPlayerTests {
    private let english = Locale(identifier: "en_US")

    @Test func durationIsSpokenInFullUnits() {
        #expect(PlaybackSpeech.duration(31, locale: english) == "31 seconds")
        #expect(PlaybackSpeech.duration(72, locale: english) == "1 minute, 12 seconds")
        #expect(PlaybackSpeech.duration(60, locale: english) == "1 minute")
        #expect(PlaybackSpeech.duration(1, locale: english) == "1 second")
        #expect(PlaybackSpeech.duration(3_725, locale: english) == "1 hour, 2 minutes, 5 seconds")
    }

    @Test func durationRoundsToWholeSecondsAndClampsBadInput() {
        #expect(PlaybackSpeech.duration(30.6, locale: english) == "31 seconds")
        #expect(PlaybackSpeech.duration(0, locale: english) == "0 seconds")
        #expect(PlaybackSpeech.duration(-4, locale: english) == "0 seconds")
        #expect(PlaybackSpeech.duration(.nan, locale: english) == "0 seconds")
        #expect(PlaybackSpeech.duration(.infinity, locale: english) == "0 seconds")
    }

    @Test func positionNamesElapsedOfTotal() {
        #expect(PlaybackSpeech.position(elapsed: 31, duration: 72, locale: english)
                == "31 seconds of 1 minute, 12 seconds")
        #expect(PlaybackSpeech.position(elapsed: 0, duration: 72, locale: english)
                == "0 seconds of 1 minute, 12 seconds")
    }

    @Test func positionNeverPassesTheEndAndOmitsUnknownLength() {
        #expect(PlaybackSpeech.position(elapsed: 90, duration: 72, locale: english)
                == "1 minute, 12 seconds of 1 minute, 12 seconds")
        #expect(PlaybackSpeech.position(elapsed: 31, duration: nil, locale: english) == "31 seconds")
        #expect(PlaybackSpeech.position(elapsed: 31, duration: 0, locale: english) == "31 seconds")
        #expect(PlaybackSpeech.position(elapsed: 31, duration: .nan, locale: english) == "31 seconds")
    }

    @Test func speedIsShownWithTimesSignAndSpokenAsTimes() {
        let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]
        #expect(rates.map { PlaybackSpeech.rateLabel($0, locale: english) }
                == ["0.5×", "0.75×", "1×", "1.25×", "1.5×", "2×"])
        #expect(rates.map { PlaybackSpeech.rateValue($0, locale: english) }
                == ["0.5 times", "0.75 times", "1 times", "1.25 times", "1.5 times", "2 times"])
    }

    @Test func spokenSpeedNeverContainsTheTimesSign() {
        for rate: Float in [0.5, 0.75, 1, 1.25, 1.5, 2] {
            #expect(!PlaybackSpeech.rateValue(rate, locale: english).contains("×"))
        }
    }
}
