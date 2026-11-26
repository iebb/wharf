import Foundation
import Testing
@testable import Wharf

/// Chat folders rev. 1.2.1 §§1–3: directory List/Grid, folder defaults, and
/// the accessibility-size List fallback.
struct ChatDirectoryViewTests {
    private func store() throws -> FolderViewStore {
        FolderViewStore(defaults: try #require(UserDefaults(suiteName: "ChatDirectoryViewTests.\(UUID().uuidString)")))
    }

    @Test func directoriesOfferOnlyListAndGrid() {
        #expect(DirectoryView.choices == [.list, .grid])
        for choice in FolderViewChoice.allCases {
            #expect(DirectoryView.choices.contains(DirectoryView.allowed(choice)))
        }
        #expect(DirectoryView.allowed(.grid) == .grid)
        #expect(DirectoryView.allowed(.photos) == .list)
        #expect(DirectoryView.allowed(.automatic) == .list)
    }

    @Test func eachDirectoryRemembersItsOwnChoiceAndOpensInList() throws {
        let store = try store()
        let telegram = LocationRef.connection(UUID())
        let other = LocationRef.connection(UUID())
        #expect(store.directoryChoice(telegram, path: "") == .list)
        store.setDirectoryChoice(.grid, telegram, path: "")
        #expect(store.directoryChoice(telegram, path: "") == .grid)
        // Archived, a topic directory and another connection keep their own.
        #expect(store.directoryChoice(telegram, path: "archived") == .list)
        #expect(store.directoryChoice(telegram, path: "c42") == .list)
        #expect(store.directoryChoice(other, path: "") == .list)
        store.setDirectoryChoice(.photos, telegram, path: "archived")
        #expect(store.directoryChoice(telegram, path: "archived") == .list)
        store.setDirectoryChoice(.list, telegram, path: "")
        #expect(store.directoryChoice(telegram, path: "") == .list)
    }

    @Test func directoryAndFolderChoicesNeverTouchEachOther() throws {
        let store = try store()
        let telegram = LocationRef.connection(UUID())
        store.setDirectoryChoice(.grid, telegram, path: "c42")
        #expect(store.choice(telegram, path: "c42", initial: .grid) == .grid)
        store.setChoice(.music, telegram, path: "c42", initial: .grid)
        #expect(store.directoryChoice(telegram, path: "c42") == .grid)
        store.setDirectoryChoice(.list, telegram, path: "c42")
        #expect(store.choice(telegram, path: "c42", initial: .grid) == .music)
    }

    @Test func telegramFoldersOpenInGridAndKeepAnAutomaticReset() throws {
        let store = try store()
        let telegram = LocationRef.connection(UUID())
        #expect(store.choice(telegram, path: "c7", initial: .grid) == .grid)
        store.setChoice(.automatic, telegram, path: "c7", initial: .grid)
        #expect(store.choice(telegram, path: "c7", initial: .grid) == .automatic)
        store.setChoice(.photos, telegram, path: "c7", initial: .grid)
        #expect(store.choice(telegram, path: "c7", initial: .grid) == .photos)
        // Other locations still delete the key for Automatic.
        store.setChoice(.automatic, .local, path: "Songs")
        #expect(store.choice(.local, path: "Songs") == .automatic)
    }

    @Test func accessibilitySizesShowListAndKeepTheSavedChoice() {
        #expect(DirectoryView.effective(saved: .grid, accessibilitySize: false) == .grid)
        #expect(DirectoryView.effective(saved: .grid, accessibilitySize: true) == .list)
        #expect(DirectoryView.effective(saved: .list, accessibilitySize: true) == .list)
        #expect(DirectoryView.effective(saved: .list, accessibilitySize: false) == .list)
    }

    @Test func forcedListLineOnlyWhenGridIsSaved() {
        #expect(DirectoryView.forcedListNote(saved: .grid, accessibilitySize: true) == "Using List at this text size.")
        #expect(DirectoryView.forcedListNote(saved: .list, accessibilitySize: true) == nil)
        #expect(DirectoryView.forcedListNote(saved: .grid, accessibilitySize: false) == nil)
        #expect(DirectoryView.forcedListNote(saved: .list, accessibilitySize: false) == nil)
    }

    @Test func switchingKeepsTheFirstChatTheOtherLayoutShowed() {
        let order = ["saved", "a", "b", "c", "archived"]
        let visible = VisibleChats()
        // First appearance: nothing to restore.
        #expect(visible.takeAnchor(entering: false, order: order) == nil)
        visible.report("b", grid: false, visible: true)
        visible.report("c", grid: false, visible: true)
        #expect(visible.takeAnchor(entering: true, order: order) == "b")
        // The outgoing List's rows disappearing during the fade are ignored.
        visible.report("b", grid: false, visible: false)
        visible.report("c", grid: true, visible: true)
        #expect(visible.takeAnchor(entering: false, order: order) == "c")
        // Coming back from a chat doesn't scroll again.
        #expect(visible.takeAnchor(entering: false, order: order) == nil)
    }

    @Test func noScrollAtTheTopOrWhenTheChatsAreGone() {
        let visible = VisibleChats()
        _ = visible.takeAnchor(entering: false, order: [])
        visible.report("saved", grid: false, visible: true)
        visible.report("a", grid: false, visible: true)
        #expect(visible.takeAnchor(entering: true, order: ["saved", "a", "b"]) == nil)
        visible.report("x", grid: true, visible: true)
        visible.report("b", grid: true, visible: true)
        // "x" left the listing; the nearest one still listed is kept.
        #expect(visible.takeAnchor(entering: false, order: ["saved", "a", "b"]) == "b")
    }

    @MainActor @Test func directoriesStartWithTheirSavedChoiceBeforeTheFirstDraw() {
        let location = LocationRef.connection(UUID())
        #expect(FolderMediaState(directory: location, path: "").choice == .list)
        #expect(FolderMediaState(directory: location, path: "").isDirectory)
        FolderViewStore().setDirectoryChoice(.grid, location, path: "")
        defer { UserDefaults.standard.removeObject(forKey: "folderView.directory." + FolderViewStore.folderKey(location, path: "")) }
        let state = FolderMediaState(directory: location, path: "")
        #expect(state.choice == .grid)
        #expect(state.presentation == .grid)
        #expect(!FolderMediaState().isDirectory)
    }
}
