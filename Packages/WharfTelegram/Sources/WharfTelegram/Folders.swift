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
        return matchesCategory(chat)
    }

    private func matchesCategory(_ chat: TelegramChat) -> Bool {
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
        let pins = Set(pinned.map(\.key))
        let names = Set(included.map(\.key))
        var seen = Set(excluded.map(\.key))
        var pinnedByKey: [String: TelegramChat] = [:]
        var rest: [TelegramChat] = []
        for chat in chats {
            let key = chat.peer.key
            guard seen.insert(key).inserted else { continue }
            if pins.contains(key) { pinnedByKey[key] = chat }
            else if names.contains(key) || matchesCategory(chat) { rest.append(chat) }
        }
        // Swift's stable sort preserves server order for identical dates.
        rest.sort { ($0.lastMessageDate ?? .distantPast) > ($1.lastMessageDate ?? .distantPast) }
        return pinned.compactMap { pinnedByKey.removeValue(forKey: $0.key) } + rest
    }

    /// Pins first; do not request excluded peers or repeat a peer with a
    /// different access hash. Membership is by (kind, id), not by hash.
    var namedPeers: [TelegramPeer] {
        var seen = Set(excluded.map(\.key))
        return (pinned + included).filter { seen.insert($0.key).inserted }
    }

    /// Whether only named chats can be members, so no dialog scan is needed.
    var explicitOnly: Bool { isShared || categories.isEmpty }
}

extension TelegramService {
    /// The account's chat folders in Telegram's order, All Chats left out.
    public func chatFolders(expectedAccountID: Int64? = nil) async throws -> [TelegramDialogFilter] {
        try await performRead(accountID: expectedAccountID) { owner in
            let result = try await self.dialogRPC(owner) { try await $0.messages.getDialogFilters() }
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

    static func applyDialogState(_ dialog: TL.Dialog, to chat: inout TelegramChat, now: Date = Date()) {
        chat.isMuted = TimeInterval(dialog.notifySettings.muteUntil ?? 0) > now.timeIntervalSince1970
        chat.isUnread = dialog.unreadCount > 0 || dialog.unreadMark
    }
}
