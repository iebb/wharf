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
        #expect(text(TelegramRowDetail(total: nil)) == "Open to browse files")
        #expect(text(TelegramRowDetail(total: 28, lastFile: yesterday)) == "28 files · Last file Yesterday")
        #expect(text(TelegramRowDetail(total: nil, lastFile: now)) == "Last file Today")
        let older = calendar.date(byAdding: .day, value: -7, to: now)!
        #expect(text(TelegramRowDetail(lastFile: older)) == "Last file " + TelegramText.shortDate(older, now: now, calendar: calendar))
        // A verified zero stands alone, even with a stale date.
        #expect(text(TelegramRowDetail(total: 0, lastFile: yesterday)) == "No files")
    }

    @Test func topicsPrefixAndReadOnlySuffix() {
        #expect(TelegramRowDetail(topics: true).text(now: now, calendar: calendar) == "Topics · Open to browse files")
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
        #expect(TelegramRowDetail().spoken(now: now, calendar: calendar) == "Open to browse files.")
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

    // MARK: Filters and empty states

    @Test func filterClassification() {
        let rows = [row(.saved), row(.chat), row(.bot), row(.group), row(.forum), row(.channel), row(.archived)]
        #expect(TelegramFilter.all.apply(rows).map(\.kind) == rows.map(\.kind))
        #expect(TelegramFilter.saved.apply(rows).map(\.kind) == [.saved])
        #expect(TelegramFilter.groups.apply(rows).map(\.kind) == [.group, .forum])
        #expect(TelegramFilter.channels.apply(rows).map(\.kind) == [.channel])
        #expect(TelegramFilter.bots.apply(rows).map(\.kind) == [.bot])
        #expect(TelegramFilter.allCases.map(\.label) == ["All", "Saved", "Groups", "Channels", "Bots"])
        #expect(TelegramFilter.key(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!) == "telegram.filter.00000000-0000-0000-0000-000000000001")
    }

    @Test func emptyFilterOnlyAfterASuccessfulFinishedListing() {
        let loaded = [row(.saved), row(.chat), row(.archived)]
        #expect(TelegramEmptyRoot.select(filter: .groups, loaded: loaded, finished: true, failed: false) == .filter(.groups))
        #expect(TelegramEmptyRoot.select(filter: .channels, loaded: loaded, finished: true, failed: false) == .filter(.channels))
        #expect(TelegramEmptyRoot.select(filter: .bots, loaded: loaded, finished: true, failed: false) == .filter(.bots))
        // More pages may match, or the listing failed: no empty state.
        #expect(TelegramEmptyRoot.select(filter: .groups, loaded: loaded, finished: false, failed: false) == nil)
        #expect(TelegramEmptyRoot.select(filter: .groups, loaded: loaded, finished: true, failed: true) == nil)
        // A match, All, and Saved never show the filter state.
        #expect(TelegramEmptyRoot.select(filter: .groups, loaded: loaded + [row(.forum)], finished: true, failed: false) == nil)
        #expect(TelegramEmptyRoot.select(filter: .all, loaded: loaded, finished: true, failed: false) == nil)
        #expect(TelegramEmptyRoot.select(filter: .saved, loaded: [row(.chat)], finished: true, failed: false) == nil)
        // No chats at all (an Archived container alone isn't one).
        #expect(TelegramEmptyRoot.select(filter: .bots, loaded: [row(.archived)], finished: true, failed: false) == .noChats)
        #expect(TelegramEmptyRoot.select(filter: .all, loaded: [], finished: true, failed: false) == .noChats)
    }

    @Test func emptyStateCopy() {
        #expect(TelegramEmptyRoot.filter(.groups).title == "No Groups to Show")
        #expect(TelegramEmptyRoot.filter(.channels).title == "No Channels to Show")
        #expect(TelegramEmptyRoot.filter(.bots).title == "No Bots to Show")
        #expect(TelegramEmptyRoot.filter(.bots).message == "Switch to All to see your other chats.")
        #expect([TelegramEmptyRoot.filter(.groups), .filter(.channels), .filter(.bots)].map(\.symbol) == ["person.2", "megaphone", "cpu"])
        #expect(TelegramEmptyRoot.noChats.title == "No Chats")
        #expect(TelegramEmptyRoot.noChats.message == "Your chats will appear here when Telegram returns them.")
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
