import Testing
import UIKit
@testable import Wharf

/// Accessibility pass, viewers group: spoken strings and labels.
struct A11yViewersTests {
    @Test func downloadAnnouncementNamesTheFile() {
        #expect(FetchProgressText.announcement(name: "Pier.png") == "Downloading Pier.png")
    }

    @Test(arguments: [
        ("find.searchField", "Find"),
        ("find.replaceField", "Replace"),
    ])
    func findBarFieldsGetTheirNames(identifier: String, label: String) {
        #expect(EditorAccessibility.findFieldLabel(forIdentifier: identifier) == label)
    }

    @Test(arguments: [nil, "", "editor-text", "searchField", "Name"] as [String?])
    func otherFieldsAreLeftAlone(identifier: String?) {
        #expect(EditorAccessibility.findFieldLabel(forIdentifier: identifier) == nil)
    }

    @MainActor @Test func editorLabelReachesTheTextInputView() {
        let container = UIView()
        let wrapper = UIView()
        let input = UITextView()
        let other = UILabel()
        wrapper.addSubview(input)
        container.addSubview(wrapper)
        container.addSubview(other)
        EditorAccessibility.label(container, as: "TransferQueue.swift")
        #expect(container.accessibilityLabel == nil)
        #expect(input.accessibilityLabel == "TransferQueue.swift")
        #expect(other.accessibilityLabel != "TransferQueue.swift")
    }

    @Test func zoomJumpsWithReduceMotion() {
        #expect(ZoomingScrollView.animatesZoom(reduceMotion: false))
        #expect(!ZoomingScrollView.animatesZoom(reduceMotion: true))
    }

    @Test func findCountShowsPositionAndTotal() {
        #expect(EditorFindCount.make(query: "progress", highlightedIndex: 0, resultCount: 1) == .position(1, of: 1))
        #expect(EditorFindCount.make(query: "var", highlightedIndex: 2, resultCount: 5) == .position(3, of: 5))
    }

    @Test func findCountWithoutAHighlightShowsTheTotal() {
        #expect(EditorFindCount.make(query: "var", highlightedIndex: -1, resultCount: 5) == .total(5))
        #expect(EditorFindCount.make(query: "var", highlightedIndex: NSNotFound, resultCount: 5) == .total(5))
        #expect(EditorFindCount.make(query: "zz", highlightedIndex: 0, resultCount: 0) == .total(0))
    }

    @Test(arguments: [nil, ""] as [String?])
    func findCountIsHiddenBeforeASearch(query: String?) {
        #expect(EditorFindCount.make(query: query, highlightedIndex: 0, resultCount: 3) == .hidden)
    }
}
