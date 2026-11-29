import Foundation
import Testing
import WharfTelegram
@testable import Wharf

/// Telegram chat folder tabs (build 5 §2).
struct TelegramFolderTabsTests {
    private let now = Date(timeIntervalSince1970: 1_795_000_000)

    private func chat(_ id: Int64, _ kind: TelegramChat.Kind, hoursAgo: Double, contact: Bool = false, archived: Bool = false,
                      muted: Bool = false, unread: Bool = false) -> TelegramChat {
        let peerKind: TelegramPeer.Kind = kind == .user || kind == .bot || kind == .savedMessages ? .user : .channel
        return TelegramChat(peer: TelegramPeer(kind: peerKind, id: id), kind: kind, title: "Chat \(id)", isArchived: archived,
                            isForum: false, isProtected: false, canSendMedia: true,
                            lastMessageDate: now.addingTimeInterval(-hoursAgo * 3600),
                            isContact: contact, isMuted: muted, isUnread: unread)
    }

    private func row(_ name: String) -> TelegramRow {
        TelegramRow(item: EngineItem(name: name, path: name, isDir: true, size: 0, hasSize: false), kind: .chat)
    }

    // MARK: Membership and order

    @Test func includedChatsInLastMessageOrder() {
        let a = chat(1, .group, hoursAgo: 5), b = chat(2, .channel, hoursAgo: 1), c = chat(3, .user, hoursAgo: 3, contact: true)
        let folder = TelegramDialogFilter(id: 2, title: "Work", included: [a.peer, b.peer])
        #expect(folder.order([a, b, c]).map(\.peer) == [b.peer, a.peer])
    }

    @Test func pinnedChatsFirstInPinnedOrder() {
        let a = chat(1, .group, hoursAgo: 1), b = chat(2, .group, hoursAgo: 2), c = chat(3, .group, hoursAgo: 3), d = chat(4, .group, hoursAgo: 0.5)
        let folder = TelegramDialogFilter(id: 6, title: "Projects", pinned: [c.peer, a.peer], included: [b.peer, d.peer])
        #expect(folder.order([a, b, c, d]).map(\.peer) == [c.peer, a.peer, d.peer, b.peer])
    }

    @Test func savedMessagesOnlyWhenTheFolderIncludesIt() {
        let saved = chat(99, .savedMessages, hoursAgo: 0)
        let group = chat(1, .group, hoursAgo: 1)
        // A kind rule alone never brings Saved Messages in.
        let byKind = TelegramDialogFilter(id: 3, title: "Everyone", categories: [.contacts, .nonContacts, .groups, .broadcasts, .bots])
        #expect(byKind.order([saved, group]).map(\.peer) == [group.peer])
        let named = TelegramDialogFilter(id: 4, title: "Mine", included: [saved.peer])
        #expect(named.order([saved, group]).map(\.peer) == [saved.peer])
    }

    @Test func excludedWinsAndKindRules() {
        let contact = chat(1, .user, hoursAgo: 1, contact: true), stranger = chat(2, .user, hoursAgo: 2)
        let bot = chat(3, .bot, hoursAgo: 3), group = chat(4, .supergroup, hoursAgo: 4), channel = chat(5, .channel, hoursAgo: 5)
        let all = [contact, stranger, bot, group, channel]
        #expect(TelegramDialogFilter(id: 1, title: "", categories: .contacts).order(all).map(\.peer) == [contact.peer])
        #expect(TelegramDialogFilter(id: 1, title: "", categories: .nonContacts).order(all).map(\.peer) == [stranger.peer])
        #expect(TelegramDialogFilter(id: 1, title: "", categories: .bots).order(all).map(\.peer) == [bot.peer])
        #expect(TelegramDialogFilter(id: 1, title: "", categories: .groups).order(all).map(\.peer) == [group.peer])
        #expect(TelegramDialogFilter(id: 1, title: "", categories: .broadcasts).order(all).map(\.peer) == [channel.peer])
        let excluding = TelegramDialogFilter(id: 1, title: "", included: [group.peer], excluded: [group.peer], categories: .groups)
        #expect(excluding.order(all).isEmpty)
    }

    @Test func mutedReadAndArchivedRulesSpareNamedChats() {
        let muted = chat(1, .group, hoursAgo: 1, muted: true, unread: true)
        let read = chat(2, .group, hoursAgo: 2)
        let archived = chat(3, .group, hoursAgo: 3, archived: true, unread: true)
        let fresh = chat(4, .group, hoursAgo: 4, unread: true)
        let folder = TelegramDialogFilter(id: 1, title: "", included: [archived.peer], categories: .groups,
                                          excludeMuted: true, excludeRead: true, excludeArchived: true)
        // Archived chats the folder names show as normal rows.
        #expect(folder.order([muted, read, archived, fresh]).map(\.peer) == [archived.peer, fresh.peer])
    }

    @Test func sharedFoldersHoldOnlyTheirChats() {
        let a = chat(1, .group, hoursAgo: 1), b = chat(2, .channel, hoursAgo: 2)
        let shared = TelegramDialogFilter(id: 9, title: "Shared", isShared: true, included: [b.peer], categories: .groups)
        #expect(shared.order([a, b]).map(\.peer) == [b.peer])
    }

    // MARK: Tab memory

    @Test func tabStorageAndKey() {
        #expect(TelegramTab.all.storage == "all")
        #expect(TelegramTab.folder(7).storage == "7")
        #expect(TelegramTab(storage: "7") == .folder(7))
        #expect(TelegramTab(storage: "all") == .all)
        #expect(TelegramTab(storage: nil) == .all)
        #expect(TelegramTab(storage: "garbage") == .all)
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        #expect(TelegramFolderTabs.key(id) == "telegram.folderTab.00000000-0000-0000-0000-000000000001")
    }

    @Test func rememberedTabFallsBackToAllChats() {
        let folders = [TelegramDialogFilter(id: 2, title: "Work"), TelegramDialogFilter(id: 3, title: "Music 🎵")]
        #expect(TelegramFolderTabs.resolve(stored: "3", folders: folders) == .folder(3))
        #expect(TelegramFolderTabs.resolve(stored: "all", folders: folders) == .all)
        // Deleted in Telegram, never stored, or no folders at all.
        #expect(TelegramFolderTabs.resolve(stored: "8", folders: folders) == .all)
        #expect(TelegramFolderTabs.resolve(stored: nil, folders: folders) == .all)
        #expect(TelegramFolderTabs.resolve(stored: "3", folders: []) == .all)
    }

    @Test func folderListPersistsPerAccount() {
        let id = UUID()
        defer { TelegramFolderStore.remove(id) }
        #expect(TelegramFolderStore.load(id, account: "123") == nil)
        let folders = [TelegramDialogFilter(id: 2, title: "Work", pinned: [TelegramPeer(kind: .channel, id: 5, accessHash: 6)], categories: .groups, excludeMuted: true),
                       TelegramDialogFilter(id: 8, title: "Archive 2025")]
        TelegramFolderStore.save(folders, connection: id, account: "123")
        #expect(TelegramFolderStore.load(id, account: "123") == folders)
        #expect(TelegramFolderStore.load(UUID(), account: "123") == nil)
        TelegramFolderStore.remove(id)
        #expect(TelegramFolderStore.load(id, account: "123") == nil)
    }

    @Test @MainActor func folderCacheDoesNotCrossAccountsOrLoginGenerations() throws {
        let id = UUID()
        let key = TelegramFolderTabs.key(id)
        let cache = TelegramCache()
        defer { cache.forget(id) }
        let first = try #require(cache.browseSession(id, account: "123"))
        let old = [TelegramDialogFilter(id: 2, title: "Private")]
        cache.updateFolders(old, session: first)
        UserDefaults.standard.set("2", forKey: key)

        cache.forget(id)
        let second = try #require(cache.browseSession(id, account: "456"))
        let fresh = [TelegramDialogFilter(id: 2, title: "New account")]
        #expect(cache.cachedFolders(second).isEmpty)
        #expect(UserDefaults.standard.string(forKey: key) == nil)
        cache.updateFolders(fresh, session: second)
        cache.updateFolders(old, session: first)
        cache.updateFolders(nil, session: first)
        #expect(cache.cachedFolders(second) == fresh)
        #expect(TelegramFolderStore.load(id, account: "456") == fresh)

        cache.invalidateFolderSession(id)
        let reconnected = try #require(cache.browseSession(id, account: "456"))
        cache.updateFolders(fresh, session: second)
        #expect(cache.cachedFolders(reconnected).isEmpty)
    }

    @Test @MainActor func failedRefreshDropsPreviouslySuccessfulFolderSnapshot() throws {
        let id = UUID()
        let cache = TelegramCache()
        defer { cache.forget(id) }
        let session = try #require(cache.browseSession(id, account: "123"))
        let folders = [TelegramDialogFilter(id: 6, title: "Private")]
        cache.updateFolders(folders, session: session)
        #expect(TelegramFolderTabs.showsRow(cache.cachedFolders(session)))
        cache.updateFolders(nil, session: session)
        #expect(!TelegramFolderTabs.showsRow(cache.cachedFolders(session)))
        #expect(TelegramFolderStore.load(id, account: "123") == nil)
    }

    @Test func diskSnapshotMustMatchTheAccount() {
        let id = UUID()
        defer { TelegramFolderStore.remove(id) }
        TelegramFolderStore.save([.init(id: 2, title: "Private")], connection: id, account: "123")
        #expect(TelegramFolderStore.load(id, account: "456") == nil)
        #expect(TelegramFolderStore.load(id, account: "123") == nil)
    }

    @Test func pollingReevaluatesSelectedRuleFolderEvenWithIdenticalDefinitions() {
        let rules = TelegramDialogFilter(id: 4, title: "Unread groups", categories: .groups, excludeRead: true)
        let explicit = TelegramDialogFilter(id: 7, title: "Named chats")
        let refresh = TelegramFolderRefresh.loaded([rules, explicit])
        #expect(refresh.shouldReload(rules, previous: rules, periodic: true))
        #expect(!refresh.shouldReload(rules, previous: rules, periodic: false))
        #expect(!refresh.shouldReload(explicit, previous: explicit, periodic: true))
        #expect(refresh.shouldReload(explicit, previous: nil, periodic: false))
        #expect(TelegramFolderRefresh.unavailable.folders.isEmpty)
    }

    @Test func inFlightLocalListingSurvivesQueryChangeButNotTabChange() {
        let id = UUID()
        for (scope, tab) in [(TelegramScope.root, TelegramTab.all), (.archived, .all), (.root, .folder(7))] {
            let started = TelegramListingRequest(id: id, tab: tab, scope: scope, query: "old")
            let typed = TelegramListingRequest(id: id, tab: tab, scope: scope, query: "atlas")
            #expect(started == typed)
            #expect(started.serverQuery == nil)
            #expect(TelegramFolderTabs.search([row("Project Atlas")], query: "atlas").map(\.item.name) == ["Project Atlas"])
        }
        let oldTab = TelegramListingRequest(id: id, tab: .all, scope: .root, query: "atlas")
        #expect(oldTab != TelegramListingRequest(id: id, tab: .folder(7), scope: .root, query: "atlas"))
        #expect(oldTab != TelegramListingRequest(id: UUID(), tab: .all, scope: .root, query: "atlas"))
    }

    @Test func inFlightServerSearchStillRejectsOldQuery() {
        let id = UUID()
        let scope = TelegramScope.chat(TelegramFolder(peer: TelegramPeer(kind: .user, id: 1)))
        let old = TelegramListingRequest(id: id, tab: .all, scope: scope, query: "old")
        #expect(old.serverQuery == "old")
        #expect(old != TelegramListingRequest(id: id, tab: .all, scope: scope, query: "new"))
    }

    @Test func rootNameSortDoesNotReorderCustomFolderMatches() {
        let rows = [row("Zulu chat"), row("Hidden row"), row("Alpha chat")]
        let matches = TelegramFolderTabs.search(rows, query: "chat")
        #expect(TelegramFolderTabs.order(matches, tab: .all, byName: true).map(\.item.name) == ["Alpha chat", "Zulu chat"])
        #expect(TelegramFolderTabs.order(matches, tab: .folder(7), byName: true) == matches)
    }

    // MARK: Tab row and search

    @Test func noTabRowWithoutFolders() {
        #expect(!TelegramFolderTabs.showsRow([]))
        #expect(TelegramFolderTabs.showsRow([TelegramDialogFilter(id: 2, title: "Work")]))
    }

    @Test func searchMatchesNamesWithinTheGivenRows() {
        let rows = [row("Harbour Crew"), row("Project Atlas"), row("Port News")]
        #expect(TelegramFolderTabs.search(rows, query: "").map(\.item.name) == rows.map(\.item.name))
        #expect(TelegramFolderTabs.search(rows, query: "  ").map(\.item.name) == rows.map(\.item.name))
        #expect(TelegramFolderTabs.search(rows, query: "port").map(\.item.name) == ["Port News"])
        #expect(TelegramFolderTabs.search(rows, query: "r").map(\.item.name) == ["Harbour Crew", "Project Atlas", "Port News"])
        #expect(TelegramFolderTabs.search(rows, query: "Ferry").isEmpty)
    }
}
