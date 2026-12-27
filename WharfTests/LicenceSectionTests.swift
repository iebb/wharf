import Testing
@testable import Wharf

@MainActor
struct LicenceSectionTests {
    @Test func prefersParagraphsThenWhitespaceWithoutDroppingSeparators() {
        let paragraph = "Head\r\n\r\nOne two three"
        let sections = LicencesView.sections(of: paragraph, limit: 12)
        #expect(sections.first == "Head\r\n\r\n")
        #expect(sections.joined().utf8.elementsEqual(paragraph.utf8))
        #expect(LicencesView.sections(of: "alpha beta\tgamma", limit: 8) == ["alpha ", "beta\t", "gamma"])
        #expect(LicencesView.sections(of: "").isEmpty)
        #expect(LicencesView.sections(of: "end   ", limit: 6) == ["end   "])
    }

    @Test func unbrokenTextIsBoundedAtGraphemesAndReassemblesByteForByte() {
        let text = String(repeating: "👩🏽‍🚀e\u{301}", count: 5000)
        let sections = LicencesView.sections(of: text)
        #expect(sections.map(\.count) == [4096, 4096, 1808])
        #expect(sections.joined().utf8.elementsEqual(text.utf8))
    }

    @Test func bundledNoticesAreVerbatimAndBounded() {
        let sections = LicencesView.noticeSections
        #expect(!sections.isEmpty)
        #expect(sections.allSatisfy { !$0.isEmpty && $0.count <= 4096 })
        #expect(sections.joined().utf8.elementsEqual(LicencesView.notice.utf8))
        if sections.count > 1 {
            #expect(sections.first?.last?.isWhitespace == true)
        }
    }
}
