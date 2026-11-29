import Foundation
import Testing
import WharfTelegram
@testable import Wharf

struct TelegramChatListTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }
    private let now = Date(timeIntervalSince1970: 1_795_000_000)
    private var yesterday: Date { calendar.date(byAdding: .day, value: -1, to: now)! }

    private func row(_ kind: TelegramRowKind, _ name: String = "Chat") -> TelegramRow {
        TelegramRow(item: EngineItem(name: name, path: name + "-\(kind)", isDir: true, size: 0, hasSize: false), kind: kind)
    }

    // MARK: Second line (Camo msg3154)

    @Test func countAndDateCopy() {
        func text(_ detail: TelegramRowDetail) -> String { detail.text(now: now, calendar: calendar) }
        #expect(text(TelegramRowDetail(total: 1)) == "1 file")
        #expect(text(TelegramRowDetail(total: 28)) == "28 files")
        #expect(text(TelegramRowDetail(total: 0)) == "No files")
        // No fact: no second line at all (build 5 §3).
        #expect(text(TelegramRowDetail(total: nil)) == "")
        #expect(TelegramRowDetail().line(now: now, calendar: calendar) == nil)
        #expect(TelegramRowDetail(total: 28).line(now: now, calendar: calendar) == "28 files")
        #expect(text(TelegramRowDetail(total: 28, lastFile: yesterday)) == "28 files · Last file Yesterday")
        #expect(text(TelegramRowDetail(total: nil, lastFile: now)) == "Last file Today")
        let older = calendar.date(byAdding: .day, value: -7, to: now)!
        #expect(text(TelegramRowDetail(lastFile: older)) == "Last file " + TelegramText.shortDate(older, now: now, calendar: calendar))
        // A verified zero stands alone, even with a stale date.
        #expect(text(TelegramRowDetail(total: 0, lastFile: yesterday)) == "No files")
    }

    @Test func topicsPrefixAndReadOnlySuffix() {
        #expect(TelegramRowDetail(topics: true).text(now: now, calendar: calendar) == "Topics")
        #expect(TelegramRowDetail(readOnly: true).line(now: now, calendar: calendar) == "Read Only")
        #expect(TelegramRowDetail(total: 3, readOnly: true).text(now: now, calendar: calendar) == "3 files · Read Only")
        #expect(TelegramRowDetail(total: 3, lastFile: yesterday, topics: true, readOnly: true).text(now: now, calendar: calendar)
            == "Topics · 3 files · Last file Yesterday · Read Only")
    }

    @Test func accessibilitySizesStackDateThenReadOnly() {
        let detail = TelegramRowDetail(total: 28, lastFile: yesterday, readOnly: true)
        #expect(detail.text(stacked: true, now: now, calendar: calendar) == "28 files\nLast file Yesterday\nRead Only")
        #expect(TelegramRowDetail(lastFile: yesterday).text(stacked: true, now: now, calendar: calendar) == "Last file Yesterday")
    }

    @Test func spokenValueUsesSentences() {
        #expect(TelegramRowDetail(total: 28, lastFile: yesterday).spoken(now: now, calendar: calendar) == "28 files. Last file Yesterday.")
        #expect(TelegramRowDetail().spoken(now: now, calendar: calendar) == "")
        #expect(TelegramRowDetail(topics: true).spoken(now: now, calendar: calendar) == "Topics.")
    }

    @Test func loadedPagesAreNotATotal() {
        let files = [EngineItem(name: "a.jpg", path: "a", isDir: false, size: 1, hasSize: true, modTime: "2026-11-20T10:00:00Z"),
                     EngineItem(name: "b.jpg", path: "b", isDir: false, size: 1, hasSize: true, modTime: "2026-11-21T10:00:00Z")]
        let partial = TelegramFileObservation.from(files, complete: false, stamp: nil)
        #expect(partial?.total == nil)
        #expect(partial?.newest == ISO8601DateFormatter().date(from: "2026-11-21T10:00:00Z"))
        #expect(TelegramFileObservation.from(files, complete: true, stamp: nil)?.total == 2)
        #expect(TelegramFileObservation.from([], complete: true, stamp: nil)?.total == 0)
        // Nothing loaded and more pages: nothing is known.
        #expect(TelegramFileObservation.from([], complete: false, stamp: nil) == nil)
    }

    // MARK: Initials and colour

    @Test func initials() {
        #expect(TelegramAvatar.initials("Harbour Crew") == "HC")
        #expect(TelegramAvatar.initials("ada lovelace byron") == "AL")
        #expect(TelegramAvatar.initials("Pluto") == "P")
        #expect(TelegramAvatar.initials("  (Night) Owls ") == "NO")
        #expect(TelegramAvatar.initials("東京 写真") == "東")
        #expect(TelegramAvatar.initials("😀") == "😀")
        #expect(TelegramAvatar.initials("") == "")
    }

    @Test func colourHashIsStableAndInRange() {
        #expect(TelegramAvatar.palette == [0xC62828, 0xB45309, 0x2E7D32, 0x00796B, 0x005AC1, 0x4F46E5, 0xAD1457])
        #expect(TelegramAvatar.colorIndex(0) == 0)
        #expect(TelegramAvatar.colorIndex(8) == 1)
        #expect(TelegramAvatar.colorIndex(-1) == 1)
        #expect(TelegramAvatar.colorIndex(Int64.min) == 1)
        #expect(TelegramAvatar.colorIndex(Int64.max) == 0)
        #expect(TelegramAvatar.colorIndex(1_234_567_890) == 1_234_567_890 % 7)
        for id in [Int64(-1), Int64.min, Int64.max, -1_001_234_567_890] {
            let index = TelegramAvatar.colorIndex(id)
            #expect((0..<7).contains(index))
            #expect(index == TelegramAvatar.colorIndex(id))
        }
    }

    // MARK: Empty states (build 5 §2)

    @Test func emptyRootOnlyAfterASuccessfulFinishedListing() {
        // No chats at all (an Archived container alone isn't one).
        #expect(TelegramEmptyRoot.select(folder: nil, loaded: [], finished: true, failed: false) == .noChats)
        #expect(TelegramEmptyRoot.select(folder: nil, loaded: [row(.archived)], finished: true, failed: false) == .noChats)
        #expect(TelegramEmptyRoot.select(folder: "Archive 2025", loaded: [], finished: true, failed: false) == .folder("Archive 2025"))
        // More pages may come, the listing failed, or a chat loaded: no empty state.
        #expect(TelegramEmptyRoot.select(folder: "Work", loaded: [], finished: false, failed: false) == nil)
        #expect(TelegramEmptyRoot.select(folder: "Work", loaded: [], finished: true, failed: true) == nil)
        #expect(TelegramEmptyRoot.select(folder: nil, loaded: [row(.saved), row(.archived)], finished: true, failed: false) == nil)
    }

    @Test func emptyStateCopy() {
        #expect(TelegramEmptyRoot.noChats.title == "No Chats")
        #expect(TelegramEmptyRoot.noChats.message == "Your chats will appear here when Telegram returns them.")
        #expect(TelegramEmptyRoot.folder("Music 🎵").title == "No Chats in This Folder")
        #expect(TelegramEmptyRoot.folder("Music 🎵").message == "When “Music 🎵” has chats in Telegram, they appear here.")
        #expect(TelegramEmptyRoot.folder("Work").symbol == "folder")
    }

    // MARK: Delete failures and the destination picker (Camo msg3156)

    @Test func deleteTitleCountsOnlyFailures() {
        #expect(FileText.Change.deleteFailure([])?.failureTitle == nil)
        #expect(FileText.Change.deleteFailure(["Notes.txt"])?.failureTitle == "Couldn't Delete “Notes.txt”")
        #expect(FileText.Change.deleteFailure(["a", "b", "c"])?.failureTitle == "Couldn't Delete 3 Items")
    }

    @Test func pickerDisablesOnlyKnownUnwritableFolders() {
        let unwritable = DestinationPrimaryState.resolve(valid: true, writability: .unwritable)
        #expect(!unwritable.enabled && unwritable.showsReadOnlyLine)
        let unknown = DestinationPrimaryState.resolve(valid: true, writability: .unknown)
        #expect(unknown.enabled && !unknown.showsReadOnlyLine)
        let writable = DestinationPrimaryState.resolve(valid: true, writability: .writable)
        #expect(writable.enabled && !writable.showsReadOnlyLine)
        // Invalid (loading, Telegram root, a move to the same folder) disables without the line.
        let invalid = DestinationPrimaryState.resolve(valid: false, writability: .unknown)
        #expect(!invalid.enabled && !invalid.showsReadOnlyLine)
        #expect(DestinationPrimaryState.readOnlyLine == "You can't add files to this folder.")
    }

    @MainActor @Test func refusedWriteMakesAFolderKnownUnwritableUntilOneSucceeds() {
        let model = AppModel()
        let folder = LocationRef.connection(UUID())
        #expect(!model.isKnownUnwritable(folder, path: "Share"))
        model.noteWrite(folder, path: "Share", refused: true)
        #expect(model.isKnownUnwritable(folder, path: "Share"))
        #expect(!model.isKnownUnwritable(folder, path: "Share/Sub"))
        model.noteWrite(folder, path: "Share", refused: false)
        #expect(!model.isKnownUnwritable(folder, path: "Share"))
    }

    @Test func transferLinesNameTheChatNotItsRoute() {
        #expect(TransferText.destination(label: "Telegram", directory: "tg1-eyJmb2xkZXIiOnt9fQ", name: "a.pdf", chat: "Saved Messages") == "To Saved Messages")
        #expect(TransferText.destination(label: "NAS", directory: "", name: "a.pdf", chat: nil) == "To: NAS / Root / a.pdf")
        #expect(TransferText.source(label: "NAS", directory: "Photos", chat: nil) == "From: NAS / Photos")
        #expect(TransferText.source(label: "Telegram", directory: "tg1-x", chat: "Harbour Crew") == "From Harbour Crew")
    }
}
