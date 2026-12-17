import Foundation
import Testing
@testable import Wharf

/// Accessibility pass round 2 (chrome): Save to Wharf file names at
/// accessibility sizes.
struct A11yChromeTests {
    @Test func shareNamesMayBreakBeforeTheirExtension() {
        #expect(ShareText.breakableName("IMG_2418.JPG") == "IMG_2418\u{200B}.JPG")
        #expect(ShareText.breakableName("Ferry Timetable.pdf") == "Ferry Timetable\u{200B}.pdf")
        // Only the last dot: the extension stays whole.
        #expect(ShareText.breakableName("archive.tar.gz") == "archive.tar\u{200B}.gz")
    }

    @Test func shareNamesWithoutAnExtensionAreUnchanged() {
        #expect(ShareText.breakableName("README") == "README")
        #expect(ShareText.breakableName(".gitignore") == ".gitignore")
        #expect(ShareText.breakableName("") == "")
    }
}
