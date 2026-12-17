import Foundation
import Testing
@testable import Wharf

/// Accessibility pass §4.10: how the iPad Music column headings show and
/// speak the sort they stand for.
@Suite(.timeLimit(.minutes(1)))
struct A11yMediaTests {
    @Test func onlyTheActiveHeadingShowsADirectionChevron() {
        #expect(MusicColumnHeading.chevron(active: true, direction: .ascending) == "chevron.up")
        #expect(MusicColumnHeading.chevron(active: true, direction: .descending) == "chevron.down")
        #expect(MusicColumnHeading.chevron(active: false, direction: .ascending) == nil)
        #expect(MusicColumnHeading.chevron(active: false, direction: .descending) == nil)
    }

    @Test func onlyTheActiveHeadingSpeaksTheDirection() {
        let ascending = MusicColumnHeading.value(active: true, direction: .ascending)
        let descending = MusicColumnHeading.value(active: true, direction: .descending)
        #expect(ascending.map { String(localized: $0) } == "Ascending")
        #expect(descending.map { String(localized: $0) } == "Descending")
        #expect(MusicColumnHeading.value(active: false, direction: .ascending) == nil)
        #expect(MusicColumnHeading.value(active: false, direction: .descending) == nil)
    }
}
