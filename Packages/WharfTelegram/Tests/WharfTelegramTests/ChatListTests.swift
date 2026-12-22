import Foundation
import MTProtoClientKit
import TelegramAPI
import Testing
import TLCoding
@testable import WharfTelegram

// Count the actual serialized TL calls, not invocations of the list API.
// Every other method is an error; there is no fallback to a live transport.
private enum Method: UInt32, CaseIterable, Sendable {
    case getDialogs = 0xa0f4cb4f, getPeerDialogs = 0xe470bcfd, getDialogFilters = 0xefd48c89
    case getUsers = 0x0d91a548, getFile = 0xbe5335be // Account discovery and photo downloads.
    case getHistory = 0x4423e6c5, getReplies = 0x22ddd30c, search = 0x29ee847a
    case getMessages = 0x63c66506, channelMessages = 0xad8c9a23
    case getForumTopics = 0x3ba47bff, getForumTopicsByID = 0xaf0a4a08
    case other = 0
}

private enum Response: Sendable {
    case bytes(Data), wait, timeout, switchOwnerBeforeError, replaceSessionBeforeReply(Data)
}

private actor DialogProbe: TLClientTransport {
    private weak var service: TelegramService?
    private var replies: [Response]
    private(set) var calls: [Method] = []
    private var lastRequest = Data()

    init(_ service: TelegramService, _ replies: [Response]) {
        self.service = service
        self.replies = replies
    }

    func send(_ requestBody: Data) async throws -> Data {
        let word = requestBody.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let method = Method(rawValue: UInt32(littleEndian: word)) ?? .other
        calls.append(method)
        lastRequest = requestBody
        guard [Method.getDialogs, .getPeerDialogs, .getDialogFilters].contains(method), !replies.isEmpty else {
            Issue.record("Unexpected RPC")
            throw TelegramError.network
        }
        let response = replies.removeFirst()
        await Task.yield()
        switch response {
        case let .bytes(data): return data
        case .wait: throw MTProtoRPCError(code: 420, message: "FLOOD_WAIT_11")
        case .timeout: throw MTProtoClientError.timeout
        case .switchOwnerBeforeError:
            await service?.setListOwner(701)
            throw MTProtoRPCError(code: 401, message: "SESSION_REVOKED")
        case let .replaceSessionBeforeReply(data):
            await service?.setListOwner(700, newGeneration: true)
            return data
        }
    }

    func check(_ label: String, _ expected: [Method], last: Data? = nil) {
        let counts = Method.allCases.map { method in "\(method)=\(calls.filter { $0 == method }.count)" }
        print("Chat list \(label): " + counts.joined(separator: " "))
        #expect(calls == expected)
        if let last {
            let requestMatches = lastRequest == last
            #expect(requestMatches)
        }
    }
}

private extension TelegramService {
    func setListOwner(_ id: Int64, newGeneration: Bool = false) {
        if newGeneration { generation &+= 1 }
        state.account = TelegramAccount(userID: id, displayName: "Fixture")
    }

    func installListProbe(_ replies: [Response]) -> DialogProbe {
        let probe = DialogProbe(self, replies)
        connections[state.primaryDC] = Connection(api: TLClient(transport: probe), disconnect: {})
        setListOwner(700)
        return probe
    }

    func setListTime(_ instant: ContinuousClock.Instant) { chatLists.now = { instant } }
}

private func fixture(_ replies: [Response]) async -> (TelegramService, DialogProbe) {
    let service = TelegramService(store: TelegramSessionStore(keychainService: "build.air.wharf.tests", connectionID: UUID().uuidString))
    return (service, await service.installListProbe(replies))
}

private func group(_ id: Int64) -> TelegramPeer { TelegramPeer(kind: .basicGroup, id: id) }

private struct Row {
    var id: Int64
    var date: Int32 = 10
    var user = false
    var pinned = false
    var archived = false
    var muted = false
    var unread = false

    var peer: TL.PeerType {
        user ? .peerUser(TL.PeerUser(userId: id)) : .peerChat(TL.PeerChat(chatId: id))
    }

    var dialog: TL.DialogType {
        .dialog(TL.Dialog(pinned: pinned, unreadMark: unread, peer: peer, topMessage: 42,
                          readInboxMaxId: 0, readOutboxMaxId: 0, unreadCount: 0, unreadMentionsCount: 0,
                          unreadReactionsCount: 0, unreadPollVotesCount: 0,
                          notifySettings: TL.PeerNotifySettings(muteUntil: muted ? Int32.max : nil), folderId: archived ? 1 : nil))
    }
}

private func page(_ rows: [Row], total: Int32? = nil, named: Bool = false, extraUsers: [Int64] = []) throws -> Response {
    let dialogs = rows.map(\.dialog)
    // Deliberately repeated message IDs: dates and offsets must match the peer too.
    let messages = rows.map { TL.MessageType.message(TL.Message(id: 42, peerId: $0.peer, date: $0.date, message: "")) }
    let chats = rows.filter { !$0.user }.map {
        TL.ChatType.chat(TL.Chat(id: $0.id, title: "Moon Kite \($0.id)", photo: .chatPhoto(TL.ChatPhoto(photoId: 3, dcId: 2)),
                                 participantsCount: 2, date: 1, version: 1))
    }
    let users = (rows.filter(\.user).map(\.id) + extraUsers).map {
        TL.UserType.user(TL.User(contact: true, id: $0, accessHash: 7, firstName: "Star Wave \($0)"))
    }
    if named {
        let state = TL.Updates.State(pts: 0, qts: 0, date: 0, seq: 0, unreadCount: 0)
        return .bytes(try TL.Messages.PeerDialogs(dialogs: dialogs, messages: messages, chats: chats, users: users, state: state).tlSerialized())
    }
    if let total {
        return .bytes(try TL.Messages.DialogsSlice(count: total, dialogs: dialogs, messages: messages, chats: chats, users: users).tlSerialized())
    }
    return .bytes(try TL.Messages.Dialogs(dialogs: dialogs, messages: messages, chats: chats, users: users).tlSerialized())
}

private func namedRequest(_ peers: [TelegramPeer]) throws -> Data {
    try TL.Messages.GetPeerDialogs(peers: peers.map { .inputDialogPeer(TL.InputDialogPeer(peer: $0.input)) }).tlSerialized()
}

@Suite private struct ChatListTests {
    @Test func coldOpenSharedAcrossConcurrentTabsAndWarmReturns() async throws {
        let filter = TL.DialogFilter(groups: true, excludeArchived: true, id: 2,
            title: TL.TextWithEntities(text: "Kites", entities: []), pinnedPeers: [], includePeers: [], excludePeers: [])
        let definitions = try TL.Messages.DialogFilters(filters: [.dialogFilterDefault(TL.DialogFilterDefault()), .dialogFilter(filter)]).tlSerialized()
        let (service, probe) = await fixture([
            try page([Row(id: 1, pinned: true), Row(id: 2, date: 20), Row(id: 700, date: 30, user: true)], total: 4),
            .bytes(definitions), try page([Row(id: 3)])
        ])
        let folder = TelegramDialogFilter(id: 2, title: "Kites", categories: .groups, excludeArchived: true)
        async let root = service.chatList(.main, expectedAccountID: 700)
        async let tab = service.chatList(.folder(folder), expectedAccountID: 700)
        let (first, groups) = try await (root, tab)
        #expect(first.items.map(\.peer.id) == [700, 1, 2])
        #expect(first.items.first?.kind == .savedMessages)
        #expect(first.items.last?.photo != nil)
        #expect(groups.items.map(\.peer.id) == [2, 1])
        await probe.check("cold + concurrent", [.getDialogs])

        let filters = try await service.chatFolders(expectedAccountID: 700)
        #expect(filters == [folder])
        await probe.check("separate discovery", [.getDialogs, .getDialogFilters])
        // Reprojection doesn't advance either scope, even after local changes.
        for scope in [TelegramChatListScope.main, .folder(folder), .main] {
            let warm = try await service.chatList(scope, expectedAccountID: 700)
            #expect(warm.items == (scope == .main ? first.items : groups.items))
        }
        await probe.check("warm + tab return", [.getDialogs, .getDialogFilters])
        let cursor = try #require(first.next)
        let advanced = try await service.chatList(.main, after: cursor, expectedAccountID: 700)
        #expect(advanced.items.map(\.peer.id) == [700, 1, 2, 3])
        #expect(advanced.next == nil)
        let reused = try await service.chatList(.folder(folder), after: groups.next, expectedAccountID: 700)
        #expect(reused.items.map(\.peer.id) == [2, 1, 3])
        _ = try await service.chatList(.main, after: cursor, expectedAccountID: 700)
        let expected = try TL.Messages.GetDialogs(excludePinned: true, folderId: 0, offsetDate: 30, offsetId: 42,
            offsetPeer: .inputPeerSelf(TL.InputPeerSelf()), limit: 100, hash: 0).tlSerialized()
        await probe.check("one next + replay", [.getDialogs, .getDialogFilters, .getDialogs], last: expected)
    }

    @Test func sparseFolderRequiresExplicitMoreAndSharesArchive() async throws {
        let (service, probe) = await fixture([
            try page([Row(id: 1, muted: true, unread: true), Row(id: 2), Row(id: 3, user: true, unread: true)], total: 4),
            try page([Row(id: 4, unread: true)]), try page([Row(id: 5, date: 30, archived: true, unread: true)])
        ])
        var folder = TelegramDialogFilter(id: 3, title: "Comets", categories: .groups,
                                          excludeMuted: true, excludeRead: true, excludeArchived: true)
        let empty = try await service.chatList(.folder(folder), expectedAccountID: 700)
        #expect(empty.items.isEmpty)
        let cursor = try #require(empty.next)
        _ = try await service.chatList(.folder(folder), expectedAccountID: 700)
        await probe.check("empty first + return", [.getDialogs])
        let match = try await service.chatList(.folder(folder), after: cursor, expectedAccountID: 700)
        #expect(match.items.map(\.peer.id) == [4])
        #expect(match.next == nil)
        folder.excludeArchived = false
        let switched = try await service.chatList(.folder(folder), expectedAccountID: 700)
        await probe.check("later match + tab switch", [.getDialogs, .getDialogs])
        let archiveCursor = try #require(switched.next)
        let merged = try await service.chatList(.folder(folder), after: archiveCursor, expectedAccountID: 700)
        #expect(merged.items.map(\.peer.id) == [5, 4])
        #expect(merged.next == nil)
        let archive = try await service.chatList(.archived, expectedAccountID: 700)
        #expect(archive.items.map(\.peer.id) == [5])
        #expect(archive.total == 1)
        let expected = try TL.Messages.GetDialogs(folderId: 1, offsetDate: 0, offsetId: 0,
            offsetPeer: .inputPeerEmpty(TL.InputPeerEmpty()), limit: 100, hash: 0).tlSerialized()
        await probe.check("intentional archive + reuse", [.getDialogs, .getDialogs, .getDialogs], last: expected)
    }

    @Test func explicitFolderBatchesPinsAndDoesNotRepeatMissingPeers() async throws {
        let peers = (1...101).map { group(Int64($0)) }
        let folder = TelegramDialogFilter(id: 4, title: "Orbit", isShared: true,
            pinned: [group(5), group(2), group(5)], included: peers + [group(102)], excluded: [group(102)])
        let (service, probe) = await fixture([
            try page([Row(id: 2), Row(id: 5, archived: true), Row(id: 3)], named: true),
            try page([Row(id: 101, date: 60)], named: true)
        ])
        let first = try await service.chatList(.folder(folder), expectedAccountID: 700)
        #expect(first.items.map(\.peer.id) == [5, 2, 3])
        let cursor = try #require(first.next)
        _ = try await service.chatList(.folder(folder), expectedAccountID: 700)
        let ordered = [group(5), group(2)] + peers.filter { $0.id != 5 && $0.id != 2 }
        await probe.check("100 named + return", [.getPeerDialogs], last: try namedRequest(Array(ordered.prefix(100))))
        let rest = try await service.chatList(.folder(folder), after: cursor, expectedAccountID: 700)
        #expect(rest.items.map(\.peer.id) == [5, 2, 101, 3])
        #expect(rest.next == nil)
        await probe.check("remaining named", [.getPeerDialogs, .getPeerDialogs], last: try namedRequest([group(101)]))
    }

    @Test func mixedFolderProjectsKnownDialogsButNotIncidentalPeers() async throws {
        let user = TelegramPeer(kind: .user, id: 3, accessHash: 7)
        let folder = TelegramDialogFilter(id: 5, title: "Aurora", pinned: [user, group(1)],
            included: [group(2), group(1)], excluded: [group(2)], categories: .groups,
            excludeMuted: true, excludeRead: true, excludeArchived: true)
        let (service, probe) = await fixture([
            try page([Row(id: 1, muted: true)], extraUsers: [3]),
            try page([Row(id: 3, user: true, archived: true, muted: true)], named: true)
        ])
        let first = try await service.chatList(.folder(folder), expectedAccountID: 700)
        #expect(first.items.map(\.peer.id) == [1])
        let cursor = try #require(first.next)
        let shared = TelegramDialogFilter(id: 6, title: "Glow", included: [group(1), user])
        let partial = try await service.chatList(.folder(shared), expectedAccountID: 700)
        #expect(partial.items == first.items)
        await probe.check("mixed + shared partial", [.getDialogs])
        let full = try await service.chatList(.folder(folder), after: cursor, expectedAccountID: 700)
        #expect(full.items.map(\.peer.id) == [3, 1])
        #expect(full.next == nil)
        let reused = try await service.chatList(.folder(shared), expectedAccountID: 700)
        #expect(reused.items.count == 2)
        #expect(reused.next == nil)
        await probe.check("only missing named", [.getDialogs, .getPeerDialogs], last: try namedRequest([user]))
    }

    @Test func floodWaitBlocksRPCsNotCachedRowsUntilManualRetry() async throws {
        let start = ContinuousClock().now
        let (service, probe) = await fixture([try page([Row(id: 1)], total: 2), .wait, try page([Row(id: 2)])])
        await service.setListTime(start)
        let first = try await service.chatList(.main, expectedAccountID: 700)
        let cursor = try #require(first.next)
        await #expect(throws: TelegramError.floodWait(seconds: 11)) {
            _ = try await service.chatList(.main, after: cursor, expectedAccountID: 700)
        }
        await service.setListTime(start.advanced(by: .milliseconds(8500)))
        let cached = try await service.chatList(.main, expectedAccountID: 700)
        #expect(cached.items == first.items)
        #expect(cached.next == cursor)
        await #expect(throws: TelegramError.floodWait(seconds: 3)) {
            _ = try await service.chatList(.archived, expectedAccountID: 700)
        }
        await #expect(throws: TelegramError.floodWait(seconds: 3)) {
            _ = try await service.chatFolders(expectedAccountID: 700)
        }
        await service.setListTime(start.advanced(by: .seconds(11)))
        await probe.check("wait + time advance", [.getDialogs, .getDialogs])
        async let retry = service.chatList(.main, after: cursor, expectedAccountID: 700)
        async let repeated = service.chatList(.main, after: cursor, expectedAccountID: 700)
        let (a, b) = try await (retry, repeated)
        #expect(a.items == b.items)
        #expect(a.items.map(\.peer.id) == [700, 1, 2])
        await probe.check("manual double retry", [.getDialogs, .getDialogs, .getDialogs])
    }

    @Test func failedRefreshKeepsRowsAndCursorSuccessfulRefreshReplacesBoth() async throws {
        let (service, probe) = await fixture([try page([Row(id: 1, unread: true)], total: 3), .timeout, try page([Row(id: 1, muted: true)])])
        let first = try await service.chatList(.main, expectedAccountID: 700)
        let cursor = try #require(first.next)
        await #expect(throws: TelegramError.timeout) {
            _ = try await service.chatList(.main, refresh: true, expectedAccountID: 700)
        }
        let cached = try await service.chatList(.main, expectedAccountID: 700)
        #expect(cached.items == first.items)
        #expect(cached.next == cursor)
        let fresh = try await service.chatList(.main, refresh: true, expectedAccountID: 700)
        #expect(fresh.items.last?.isMuted == true)
        #expect(fresh.items.last?.isUnread == false)
        await #expect(throws: CancellationError.self) {
            _ = try await service.chatList(.main, after: cursor, expectedAccountID: 700)
        }
        await probe.check("failed + successful refresh", [.getDialogs, .getDialogs, .getDialogs])
    }

    @Test func oldResponsesAndCursorsCannotCrossAccountOrGeneration() async throws {
        guard case let .bytes(stale) = try page([Row(id: 3)]) else { return }
        let (service, probe) = await fixture([
            try page([Row(id: 1)], total: 2), .replaceSessionBeforeReply(stale),
            try page([Row(id: 2)]), .switchOwnerBeforeError, try page([Row(id: 4)])
        ])
        let first = try await service.chatList(.main, expectedAccountID: 700)
        let cursor = try #require(first.next)
        for _ in 0..<2 {
            await #expect(throws: CancellationError.self) {
                _ = try await service.chatList(.main, after: cursor, expectedAccountID: 700)
            }
        }
        let second = try await service.chatList(.main, expectedAccountID: 700)
        #expect(second.items.map(\.peer.id) == [700, 2])
        await #expect(throws: CancellationError.self) {
            _ = try await service.chatList(.main, refresh: true, expectedAccountID: 700)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await service.chatList(.main, expectedAccountID: 700)
        }
        let replacement = try await service.chatList(.main, expectedAccountID: 701)
        #expect(replacement.items.map(\.peer.id) == [701, 4])
        await probe.check("account + session changes", Array(repeating: .getDialogs, count: 5))
    }

    @Test func independentRefreshKeepsBackAndCachedTabsLocalDuringWait() async throws {
        let (service, probe) = await fixture([
            try page([Row(id: 1)], total: 2), try page([Row(id: 2, archived: true)], total: 2),
            try page([Row(id: 3, date: 30, archived: true)], total: 2), try page([Row(id: 4)], total: 2), .wait
        ])
        let cold = await service.cachedChatList(.main, expectedAccountID: 700)
        #expect(cold == nil)
        let main = try await service.chatList(.main, expectedAccountID: 700)
        _ = try await service.chatList(.archived, expectedAccountID: 700)
        let archive = try await service.chatList(.archived, refresh: true, expectedAccountID: 700)
        let back = try await service.chatList(.main, expectedAccountID: 700)
        #expect(back.items == main.items)
        #expect(back.next == main.next)
        _ = try await service.chatList(.main, refresh: true, expectedAccountID: 700)
        let returnToArchive = try await service.chatList(.archived, expectedAccountID: 700)
        #expect(returnToArchive.items == archive.items)
        #expect(returnToArchive.next == archive.next)
        let cursor = try #require(archive.next)
        await #expect(throws: TelegramError.floodWait(seconds: 11)) {
            _ = try await service.chatList(.archived, after: cursor, expectedAccountID: 700)
        }
        let groups = TelegramDialogFilter(id: 2, title: "Clouds", categories: .groups)
        let local = await service.cachedChatList(.folder(groups), expectedAccountID: 700)
        #expect(local?.items.map(\.peer.id) == [3, 4])
        #expect(local?.next != nil)
        let other = await service.cachedChatList(.main, expectedAccountID: 701)
        #expect(other == nil)
        await service.setListOwner(700, newGeneration: true)
        let invalidated = await service.cachedChatList(.main, expectedAccountID: 700)
        #expect(invalidated == nil)
        let calls = await probe.calls
        #expect(calls == Array(repeating: Method.getDialogs, count: 5))
    }

    @Test func repeatedServerCursorStopsWithoutDuplicatingRows() async throws {
        let repeated = try page([Row(id: 1)], total: 20)
        let (service, probe) = await fixture([repeated, repeated])
        let first = try await service.chatList(.main, expectedAccountID: 700)
        let second = try await service.chatList(.main, after: first.next, expectedAccountID: 700)
        #expect(second.items == first.items)
        #expect(second.next == nil)
        await probe.check("stationary cursor", [.getDialogs, .getDialogs])
    }

    @Test func engineStillPagesIndependentlyIntoArchive() async throws {
        let (service, probe) = await fixture([try page([Row(id: 1)]), try page([Row(id: 2, archived: true)])])
        let primary = try await service.chats()
        #expect(primary.items.map(\.peer.id) == [700, 1])
        let next = try #require(primary.next)
        let archive = try await service.chats(after: next)
        #expect(archive.items.map(\.peer.id) == [2])
        #expect(archive.next == nil)
        await probe.check("engine", [.getDialogs, .getDialogs])
    }
}
