import SwiftUI
import Testing
@testable import Wharf

/// Accessibility pass §6.1 / §6.13: Home's chrome in a split view and the
/// Grid tile height.
@MainActor
struct A11yHomeTests {
    @Test func sidebarBesideHomeTakesTheGearAndField() {
        // iPad and opened Duo: the sidebar (280–360 pt) sits beside the detail column.
        #expect(HomeChrome.sidebarBeside(regularWidth: true, detailLeading: 320))
        #expect(HomeChrome.sidebarBeside(regularWidth: true, detailLeading: 280))
    }

    @Test func hiddenOrOverlaidSidebarLeavesHomeItsOwnChrome() {
        // Hidden with the sidebar button, slid over the detail, or not laid
        // out yet: the detail starts at the window's edge.
        #expect(!HomeChrome.sidebarBeside(regularWidth: true, detailLeading: 0))
        // A landscape iPhone's safe area is not a sidebar.
        #expect(!HomeChrome.sidebarBeside(regularWidth: true, detailLeading: 62))
        // Compact width (iPhone, closed Duo) has no split view.
        #expect(!HomeChrome.sidebarBeside(regularWidth: false, detailLeading: 320))
    }

    @Test func gridTilesShareTheTallestHeightWithAMinimum() {
        // One title line and a detail fit in the 148 pt minimum.
        #expect(HomeGridTile.height(textHeight: 40, minimum: 148) == 148)
        // A section with nothing measured yet still gets the minimum.
        #expect(HomeGridTile.height(textHeight: 0, minimum: 148) == 148)
        // Two title lines plus a detail line grow the whole section.
        #expect(HomeGridTile.height(textHeight: 66.4, minimum: 148) == 151)
        // The minimum scales with text size.
        #expect(HomeGridTile.height(textHeight: 40, minimum: 170) == 170)
    }
}
