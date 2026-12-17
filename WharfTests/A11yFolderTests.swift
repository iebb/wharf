import Testing
@testable import Wharf

/// Accessibility pass §6.3: which state covers the folder list. The states
/// moved from List rows to an overlay; when each one shows must not change.
struct A11yFolderTests {
    private func state(loading: Bool = false, failed: Bool = false, hasItems: Bool = false, visibleEmpty: Bool = true,
                       pageFailed: Bool = false, searching: Bool = false) -> FolderListState? {
        FolderListState.resolve(loading: loading, failed: failed, hasItems: hasItems, visibleEmpty: visibleEmpty,
                                pageFailed: pageFailed, searching: searching)
    }

    @Test func loadingWithoutRowsShowsLoading() {
        #expect(state(loading: true) == .loading)
        // A retry after a failure shows the loading state until it fails again.
        #expect(state(loading: true, failed: true) == .loading)
    }

    @Test func failureWithoutRowsShowsTheErrorState() {
        #expect(state(failed: true) == .failure)
    }

    @Test func staleRowsKeepTheListInsteadOfAnOverlay() {
        // The error is an inline row above the previously loaded files.
        #expect(state(failed: true, hasItems: true, visibleEmpty: false) == nil)
        #expect(state(loading: true, hasItems: true, visibleEmpty: false) == nil)
    }

    @Test func emptyFolderAndNoResults() {
        #expect(state() == .empty)
        #expect(state(searching: true) == .noResults)
        #expect(state(hasItems: true, searching: true) == .noResults)
        #expect(state(hasItems: true, visibleEmpty: false) == nil)
    }

    @Test func aFailedSamplePageIsNotAnEmptyFolder() {
        #expect(state(pageFailed: true) == nil)
        #expect(state(hasItems: true, pageFailed: true, searching: true) == nil)
    }
}
