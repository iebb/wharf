import Foundation
import Testing
@testable import Wharf

/// Save to Wharf's state machine and copy (design rev. 2 §7, copy check).
struct ShareSessionTests {
    private let a = UUID(), b = UUID(), c = UUID()

    private func session() -> ShareSession { ShareSession(itemIDs: [a, b, c]) }

    private func telegram(_ kind: TelegramDestination.Kind = .group, canSend: Bool? = true) -> ShareDestination {
        var destination = ShareDestination.top(.connection(UUID()), placeName: "Telegram", kind: .telegram)
        destination.path = "chat/1"
        destination.chat = ShareDestination.Chat(kind: kind, canSend: canSend)
        destination.chatTitle = "Harbour Crew"
        return destination
    }

    private func folder(_ folders: [String] = ["Family", "Photos"]) -> ShareDestination {
        var destination = ShareDestination.top(.connection(UUID()), placeName: "Home NAS", kind: .smb)
        destination.path = folders.joined(separator: "/")
        destination.folders = folders
        return destination
    }

    // MARK: No double send (copy check 5)

    @Test func tryAgainSkipsUnconfirmedSends() {
        var session = session()
        _ = session.begin()
        session.finished(a)
        session.couldNotConfirm(b)
        session.failed(c, reason: "Connection Timed Out")
        session.complete()
        #expect(session.phase == .partlyFailed)
        #expect(session.showsTryAgain)
        // Try Again sends only the failed item, never the unconfirmed one.
        #expect(session.pending == [c])
        let retried = session.begin()
        #expect(retried == [c])
        #expect(session.status(b) == .unconfirmed)
    }

    @Test func tryAgainIsHiddenWhenOnlyUnconfirmedSendsRemain() {
        var session = session()
        _ = session.begin()
        session.finished(a)
        session.couldNotConfirm(b)
        session.finished(c)
        session.complete()
        #expect(session.phase == .partlyFailed)
        #expect(!session.showsTryAgain)
        #expect(session.pending.isEmpty)
        // Even asked directly, nothing is sent again.
        #expect(session.begin().isEmpty)
        #expect(session.begin([b]).isEmpty)
        #expect(session.phase == .partlyFailed)
    }

    @Test func savedItemsAreNeverSentAgain() {
        var session = session()
        _ = session.begin()
        session.finished(a)
        session.failed(b, reason: "Access Denied")
        session.failed(c, reason: "Access Denied")
        session.complete()
        #expect(session.begin([a, b]) == [b])
    }

    @Test func handedOffItemsAreNotPending() {
        var session = session()
        session.handOff([a, b, c])
        #expect(session.phase == .continuing)
        #expect(session.pending.isEmpty)
    }

    @Test func unconfirmedRowDetailAndNote() {
        let note = ShareText.failureNote(failed: 1, saved: 2, destination: telegram(), unconfirmedName: "IMG_2419.JPG")
        #expect(note == "Wharf couldn't confirm whether “IMG_2419.JPG” was sent. Check the chat before trying again.")
    }

    // MARK: Stop and progress

    @Test func stopKeepsFinishedItemsAndQueuesThePartialOne() {
        var session = session()
        _ = session.begin()
        session.started(a)
        session.finished(a)
        session.started(b)
        session.progressed(b, done: 50, total: 100)
        #expect(session.progress?.index == 2)
        #expect(session.progress?.count == 3)
        session.stop()
        #expect(session.phase == .ready)
        #expect(session.status(a) == .saved)
        #expect(session.status(b) == .queued)
        #expect(session.pending == [b, c])
    }

    @Test func allSavedCompletesAsSaved() {
        var session = session()
        for id in session.begin() { session.started(id); session.finished(id) }
        session.complete()
        #expect(session.phase == .saved)
        #expect(session.savedCount == 3)
    }

    // MARK: Copy

    @Test func savedDetailNamesTheLocationBelowTheTopLevel() {
        #expect(ShareText.savedDetail(count: 3, destination: folder()) == "3 items in Home NAS")
        #expect(ShareText.savedDetail(count: 1, destination: folder()) == "1 item in Home NAS")
        #expect(ShareText.savedDetail(count: 3, destination: folder([])) == "3 items")
        #expect(ShareText.savedDetail(count: 1, destination: telegram()) == "1 item")
    }

    @Test func hostNamesBreakOnlyAtTheirDots() {
        let shown = ShareText.breakingAtDots("SFTP · photos.example.net")
        #expect(shown == "SFTP · photos.\u{200B}example.\u{200B}net")
        // Only the break opportunities are added: the visible text is unchanged.
        #expect(shown.replacingOccurrences(of: "\u{200B}", with: "") == "SFTP · photos.example.net")
        #expect(ShareText.breakingAtDots("Home NAS › Family › Photos") == "Home NAS › Family › Photos")
    }

    @Test func failureNotes() {
        #expect(ShareText.failureNote(failed: 1, saved: 2, destination: folder()) == "1 item couldn't be saved. The others are in “Photos”.")
        #expect(ShareText.failureNote(failed: 2, saved: 1, destination: folder()) == "2 items couldn't be saved. The others are in “Photos”.")
        #expect(ShareText.failureNote(failed: 3, saved: 0, destination: folder()) == "Couldn't save these items.")
        #expect(ShareText.failureNote(failed: 1, saved: 2, destination: telegram()) == "1 item couldn't be sent. The others were sent to “Harbour Crew”.")
        #expect(ShareText.failureNote(failed: 2, saved: 1, destination: telegram()) == "2 items couldn't be sent. The others were sent to “Harbour Crew”.")
        #expect(ShareText.failureNote(failed: 3, saved: 0, destination: telegram()) == "Couldn't send these items.")
    }

    @Test func destinationNotes() {
        #expect(ShareText.destinationNote(folder()) == nil)
        #expect(ShareText.destinationNote(telegram()) == "People who can read this chat can access these files. You'll confirm before sending.")
        #expect(ShareText.destinationNote(telegram(.saved)) == "You'll confirm before sending.")
        #expect(ShareText.destinationNote(telegram(.channel, canSend: false)) == "You can't send files to this chat.")
        // Unknown permission keeps Send enabled.
        #expect(!telegram(canSend: nil).isKnownReadOnly)
        #expect(telegram(canSend: false).isKnownReadOnly)
    }

    @Test func breadcrumbs() {
        #expect(ShareText.breadcrumb(folder()) == "Home NAS › Family › Photos")
        #expect(ShareText.breadcrumb(telegram()) == "Telegram · Group")
        #expect(ShareText.breadcrumb(telegram(.channel, canSend: false)) == "Telegram · Channel · Read Only")
    }

    @Test func recentsKeepTheLastThreeWithoutDuplicates() {
        let one = folder(["One"]), two = folder(["Two"]), three = folder(["Three"]), four = folder(["Four"])
        var recents: [ShareDestination] = []
        for destination in [one, two, three, four, two] { recents = ShareRecents.adding(destination, to: recents) }
        #expect(recents.map(\.folderName) == ["Two", "Four", "Three"])
    }

    // MARK: Home detail lines

    @Test func connectionDetailShowsHostOnly() {
        #expect(PlaceText.host(from: "https://me@dav.example.com:8443/dav") == "dav.example.com")
        #expect(PlaceText.host(from: "nas.local:445") == "nas.local")
        #expect(PlaceText.host(from: "[fe80::1]:22") == "fe80::1")
        #expect(PlaceText.host(from: "smb://192.168.1.4/share") == "192.168.1.4")
    }

    @Test func homeViewFallsBackToListAtAccessibilitySizes() {
        #expect(HomeView.effective(saved: .grid, accessibilitySize: true) == .list)
        #expect(HomeView.effective(saved: .grid, accessibilitySize: false) == .grid)
        #expect(HomeView.forcedListNote(saved: .grid, accessibilitySize: true) == "Using List at this text size.")
        #expect(HomeView.forcedListNote(saved: .list, accessibilitySize: true) == nil)
    }

    // MARK: On My iPhone move into the App Group

    @Test func migrationMovesLegacyFilesWithoutLosingAny() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let legacy = root.appendingPathComponent("Documents/Wharf")
        let target = root.appendingPathComponent("Group/Wharf")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: legacy.appendingPathComponent("a.txt"))
        #expect(SharedContainer.migrate(legacy: legacy, to: target) == target)
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("a.txt").path))

        // Interrupted earlier: a clash keeps the old folder in use.
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("b".utf8).write(to: legacy.appendingPathComponent("a.txt"))
        try Data("c".utf8).write(to: legacy.appendingPathComponent("c.txt"))
        #expect(SharedContainer.migrate(legacy: legacy, to: target) == legacy)
        #expect(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("c.txt").path))
        try? FileManager.default.removeItem(at: root)
    }
}
