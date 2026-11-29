import Foundation
import TelegramAPI

/// One of the account's chat folders: an ordinary folder (`dialogFilter`) or
/// a shared one (`dialogFilterChatlist`). Read-only; Wharf never edits them.
/// `dialogFilterDefault` is All Chats and never becomes a value of this type.
public struct TelegramDialogFilter: Sendable, Hashable, Codable, Identifiable {
    public struct Categories: OptionSet, Sendable, Hashable, Codable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let contacts = Categories(rawValue: 1 << 0)
        public static let nonContacts = Categories(rawValue: 1 << 1)
        public static let groups = Categories(rawValue: 1 << 2)
        public static let broadcasts = Categories(rawValue: 1 << 3)
        public static let bots = Categories(rawValue: 1 << 4)
    }

    public var id: Int32
    /// Plain text. A custom emoji entity's text is already its fallback emoji.
    public var title: String
    public var isShared: Bool
    public var pinned: [TelegramPeer]
    public var included: [TelegramPeer]
    public var excluded: [TelegramPeer]
    public var categories: Categories
    public var excludeMuted: Bool
    public var excludeRead: Bool
    public var excludeArchived: Bool

    public init(id: Int32, title: String, isShared: Bool = false, pinned: [TelegramPeer] = [], included: [TelegramPeer] = [],
                excluded: [TelegramPeer] = [], categories: Categories = [], excludeMuted: Bool = false,
                excludeRead: Bool = false, excludeArchived: Bool = false) {
        self.id = id
        self.title = title
        self.isShared = isShared
        self.pinned = pinned
        self.included = included
        self.excluded = excluded
        self.categories = categories
        self.excludeMuted = excludeMuted
        self.excludeRead = excludeRead
        self.excludeArchived = excludeArchived
    }

    /// Telegram's rule: excluded chats never, pinned and included chats
    /// always, then the kind categories less muted, read or archived chats.
    /// Saved Messages only when the folder names it.
    public func contains(_ chat: TelegramChat) -> Bool {
        let key = chat.peer.key
        if excluded.contains(where: { $0.key == key }) { return false }
        if pinned.contains(where: { $0.key == key }) || included.contains(where: { $0.key == key }) { return true }
        if isShared || chat.kind == .savedMessages { return false }
        if excludeArchived && chat.isArchived { return false }
        if excludeMuted && chat.isMuted { return false }
        if excludeRead && !chat.isUnread { return false }
        switch chat.kind {
        case .user: return categories.contains(chat.isContact ? .contacts : .nonContacts)
        case .bot: return categories.contains(.bots)
        case .group, .supergroup: return categories.contains(.groups)
        case .channel: return categories.contains(.broadcasts)
        case .savedMessages: return false
        }
    }

    /// The folder's chats in Telegram's order: pinned chats in their pinned
    /// order, then the rest by last message, newest first.
    public func order(_ chats: [TelegramChat]) -> [TelegramChat] {
        var seen: Set<String> = []
        let members = chats.filter { contains($0) && seen.insert($0.peer.key).inserted }
        let byKey = Dictionary(members.map { ($0.peer.key, $0) }, uniquingKeysWith: { first, _ in first })
        let pinnedChats = pinned.compactMap { byKey[$0.key] }
        let pinnedKeys = Set(pinnedChats.map(\.peer.key))
        let rest = members.enumerated().filter { !pinnedKeys.contains($0.element.peer.key) }.sorted {
            let left = $0.element.lastMessageDate ?? .distantPast, right = $1.element.lastMessageDate ?? .distantPast
            return left == right ? $0.offset < $1.offset : left > right
        }.map(\.element)
        return pinnedChats + rest
    }

    /// Whether only named chats can be members, so no dialog scan is needed.
    var explicitOnly: Bool { isShared || categories.isEmpty }
}

extension TelegramService {
    /// The account's chat folders in Telegram's order, All Chats left out.
    public func chatFolders() async throws -> [TelegramDialogFilter] {
        try await perform {
            let epoch = self.generation
            let api = try await self.primary()
            let result = try await api.messages.getDialogFilters()
            try self.check(epoch)
            return result.filters.compactMap { self.folder($0) }
        }
    }

    func folder(_ raw: TL.DialogFilterType) -> TelegramDialogFilter? {
        Self.folder(raw, selfID: state.account?.userID)
    }

    static func folder(_ raw: TL.DialogFilterType, selfID: Int64?) -> TelegramDialogFilter? {
        func peers(_ values: [TL.InputPeerType]) -> [TelegramPeer] { values.compactMap { peer($0, selfID: selfID) } }
        switch raw {
        case .dialogFilterDefault: return nil
        case let .dialogFilter(f):
            var categories: TelegramDialogFilter.Categories = []
            if f.contacts { categories.insert(.contacts) }
            if f.nonContacts { categories.insert(.nonContacts) }
            if f.groups { categories.insert(.groups) }
            if f.broadcasts { categories.insert(.broadcasts) }
            if f.bots { categories.insert(.bots) }
            return TelegramDialogFilter(id: f.id, title: f.title.text, pinned: peers(f.pinnedPeers), included: peers(f.includePeers),
                                        excluded: peers(f.excludePeers), categories: categories, excludeMuted: f.excludeMuted,
                                        excludeRead: f.excludeRead, excludeArchived: f.excludeArchived)
        case let .dialogFilterChatlist(f):
            return TelegramDialogFilter(id: f.id, title: f.title.text, isShared: true, pinned: peers(f.pinnedPeers), included: peers(f.includePeers))
        }
    }

    static func peer(_ raw: TL.InputPeerType, selfID: Int64?) -> TelegramPeer? {
        switch raw {
        case .inputPeerEmpty: return nil
        case .inputPeerSelf: return selfID.map { TelegramPeer(kind: .user, id: $0) }
        case let .inputPeerUser(p): return TelegramPeer(kind: .user, id: p.userId, accessHash: p.accessHash)
        case let .inputPeerChat(p): return TelegramPeer(kind: .basicGroup, id: p.chatId)
        case let .inputPeerChannel(p): return TelegramPeer(kind: .channel, id: p.channelId, accessHash: p.accessHash)
        case let .inputPeerUserFromMessage(p): return TelegramPeer(kind: .user, id: p.userId)
        case let .inputPeerChannelFromMessage(p): return TelegramPeer(kind: .channel, id: p.channelId)
        }
    }

    /// Every chat of one folder, in the folder's order. Folders that name
    /// their chats are read with getPeerDialogs; folders by kind need the
    /// whole dialog list (main list, then the archive), read to a bound.
    public func chats(in folder: TelegramDialogFilter) async throws -> [TelegramChat] {
        try await perform {
            var found: [String: TelegramChat] = [:]
            if !folder.explicitOnly {
                var cursor: TelegramPageCursor?
                var pages = 0
                repeat {
                    let page = try await self.dialogPage(section: cursor?.section ?? 0, after: cursor)
                    for chat in page.items { found[chat.peer.key] = chat }
                    let previous = cursor
                    cursor = page.next
                    pages += 1
                    if cursor == previous { break }
                } while cursor != nil && pages < 40
            }
            // Named chats the scan didn't reach, Saved Messages among them.
            let named = (folder.pinned + folder.included).filter { found[$0.key] == nil }
            var seen: Set<String> = []
            let unique = named.filter { seen.insert($0.key).inserted }
            for start in stride(from: 0, to: unique.count, by: 100) {
                let batch = Array(unique[start..<min(start + 100, unique.count)])
                for chat in try await self.peerDialogs(batch) { found[chat.peer.key] = chat }
            }
            return folder.order(Array(found.values))
        }
    }

    /// Current dialog state for named peers: date, mute, unread and archive.
    func peerDialogs(_ peers: [TelegramPeer]) async throws -> [TelegramChat] {
        guard !peers.isEmpty else { return [] }
        let epoch = generation
        let api = try await primary()
        let result = try await api.messages.getPeerDialogs(peers: peers.map { .inputDialogPeer(TL.InputDialogPeer(peer: input($0))) })
        try check(epoch)
        cachePeers(chats: result.chats, users: result.users)
        var chats: [TelegramChat] = []
        for raw in result.dialogs {
            guard case let .dialog(d) = raw, let peer = peer(d.peer), var chat = chatCache[peer.key] else { continue }
            let date = result.messages.first(where: { Self.matches($0, peer: peer, id: d.topMessage) }).map(Self.messageDate) ?? 0
            chat.lastMessageDate = date == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(date))
            chat.isArchived = d.folderId == 1
            Self.applyDialogState(d, to: &chat)
            chatCache[peer.key] = chat
            chats.append(chat)
        }
        return chats
    }

    static func applyDialogState(_ dialog: TL.Dialog, to chat: inout TelegramChat, now: Date = Date()) {
        chat.isMuted = (dialog.notifySettings.muteUntil ?? 0) > Int32(now.timeIntervalSince1970)
        chat.isUnread = dialog.unreadCount > 0 || dialog.unreadMark
    }
}
