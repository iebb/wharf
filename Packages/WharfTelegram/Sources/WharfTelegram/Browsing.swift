import Foundation
import TelegramAPI

extension TelegramService {
    func peer(_ raw: TL.PeerType) -> TelegramPeer? {
        switch raw {
        case let .peerUser(p): return chatCache["user:\(p.userId)"]?.peer
        case let .peerChat(p): return chatCache["basicGroup:\(p.chatId)"]?.peer
        case let .peerChannel(p): return chatCache["channel:\(p.channelId)"]?.peer
        }
    }
    var savedPeer: TelegramPeer? { state.account.map { TelegramPeer(kind: .user, id: $0.userID) } }
    func input(_ peer: TelegramPeer) -> TL.InputPeerType {
        if peer.kind == .user && peer.id == state.account?.userID { return .inputPeerSelf(TL.InputPeerSelf()) }
        return peer.input
    }

    static func documentsBanned(_ rights: TL.ChatBannedRights?) -> Bool {
        guard let r = rights, r.untilDate == 0 || r.untilDate > Int32(Date().timeIntervalSince1970) else { return false }
        return r.viewMessages || r.sendMessages || r.sendMedia || r.sendDocs
    }

    static func photo(_ raw: TL.UserProfilePhotoType?) -> TelegramChatPhoto? {
        guard case let .userProfilePhoto(p)? = raw else { return nil }
        return TelegramChatPhoto(id: p.photoId, dc: p.dcId)
    }

    static func photo(_ raw: TL.ChatPhotoType) -> TelegramChatPhoto? {
        guard case let .chatPhoto(p) = raw else { return nil }
        return TelegramChatPhoto(id: p.photoId, dc: p.dcId)
    }

    func cachePeers(chats: [TL.ChatType], users: [TL.UserType]) {
        for raw in users {
            guard case let .user(u) = raw, !u.min || chatCache["user:\(u.id)"] == nil else { continue }
            let p = TelegramPeer(kind: .user, id: u.id, accessHash: u.accessHash ?? 0)
            let name = [u.firstName, u.lastName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            let isSelf = u.id == state.account?.userID
            store(TelegramChat(peer: p, kind: isSelf ? .savedMessages : (u.bot ? .bot : .user),
                title: isSelf ? "Saved Messages" : (name.isEmpty ? (u.username ?? "Chat") : name),
                isArchived: chatCache[p.key]?.isArchived ?? false, isForum: u.botForumView,
                isProtected: false, canSendMedia: !u.deleted, lastMessageDate: chatCache[p.key]?.lastMessageDate,
                photo: isSelf ? nil : Self.photo(u.photo), isContact: u.contact))
        }
        for raw in chats {
            switch raw {
            case let .chat(c):
                let p = TelegramPeer(kind: .basicGroup, id: c.id)
                store(TelegramChat(peer: p, kind: .group, title: c.title.isEmpty ? "Group" : c.title,
                    isArchived: chatCache[p.key]?.isArchived ?? false, isForum: false, isProtected: c.noforwards,
                    canSendMedia: !c.left && !c.deactivated && c.migratedTo == nil && (c.creator || c.adminRights != nil || !Self.documentsBanned(c.defaultBannedRights)),
                    lastMessageDate: chatCache[p.key]?.lastMessageDate, photo: Self.photo(c.photo)))
            case let .channel(c):
                let p = TelegramPeer(kind: .channel, id: c.id, accessHash: c.accessHash ?? 0)
                if c.min && chatCache[p.key] != nil { continue }
                let admin = c.creator || (c.broadcast ? c.adminRights?.postMessages == true : c.adminRights != nil)
                let allowed = c.broadcast ? admin : (admin || (!Self.documentsBanned(c.bannedRights) && !Self.documentsBanned(c.defaultBannedRights)))
                store(TelegramChat(peer: p, kind: c.broadcast ? .channel : .supergroup, title: c.title.isEmpty ? (c.broadcast ? "Channel" : "Group") : c.title,
                    isArchived: chatCache[p.key]?.isArchived ?? false, isForum: c.forum, isProtected: c.noforwards,
                    canSendMedia: !c.left && allowed, lastMessageDate: chatCache[p.key]?.lastMessageDate, photo: Self.photo(c.photo)))
            case let .chatForbidden(c):
                let p = TelegramPeer(kind: .basicGroup, id: c.id)
                chatCache[p.key] = TelegramChat(peer: p, kind: .group, title: c.title, isArchived: false, isForum: false, isProtected: true, canSendMedia: false, lastMessageDate: nil)
            case let .channelForbidden(c):
                let p = TelegramPeer(kind: .channel, id: c.id, accessHash: c.accessHash)
                chatCache[p.key] = TelegramChat(peer: p, kind: c.broadcast ? .channel : .supergroup, title: c.title, isArchived: false, isForum: false, isProtected: true, canSendMedia: false, lastMessageDate: nil)
            default: break
            }
        }
    }

    /// Keeps the dialog state a peer refresh doesn't carry.
    func store(_ value: TelegramChat) {
        var chat = value
        if let previous = chatCache[chat.peer.key] {
            chat.isMuted = previous.isMuted
            chat.isUnread = previous.isUnread
        }
        chatCache[chat.peer.key] = chat
    }

    /// Saved Messages appears once, first. Section 0 is the main dialog list;
    /// section 1 follows it with `isArchived` entries for the adapter's Archived
    /// folder. The adapter can alternatively page archivedChats independently.
    public func chats(after: TelegramPageCursor? = nil) async throws -> TelegramPage<TelegramChat> {
        try await perform {
            let section = after?.section ?? 0
            var page = try await self.dialogPage(section: section, after: after)
            if after == nil, let saved = self.savedPeer {
                let entry = self.chatCache[saved.key] ?? TelegramChat(peer: saved, kind: .savedMessages, title: "Saved Messages", isArchived: false, isForum: false, isProtected: false, canSendMedia: true, lastMessageDate: nil)
                page.items.insert(entry, at: 0)
            }
            return page
        }
    }

    public func archivedChats(after: TelegramPageCursor? = nil) async throws -> TelegramPage<TelegramChat> {
        try await perform { try await self.dialogPage(section: 1, after: after) }
    }

    func dialogPage(section: Int32, after: TelegramPageCursor?) async throws -> TelegramPage<TelegramChat> {
        let epoch = generation
        let api = try await primary()
        let raw = try await api.messages.getDialogs(excludePinned: after != nil && after?.offsetID != 0,
            folderId: section, offsetDate: after?.offsetDate ?? 0, offsetId: after?.offsetID ?? 0,
            offsetPeer: after?.offsetPeer.map(input) ?? .inputPeerEmpty(TL.InputPeerEmpty()), limit: 100, hash: 0)
        try check(epoch)
        let dialogs: [TL.DialogType], messages: [TL.MessageType], complete: Bool, total: Int?
        switch raw {
        case let .dialogs(v):
            dialogs = v.dialogs; messages = v.messages; complete = true; cachePeers(chats: v.chats, users: v.users)
            // The whole list in one answer only when this was its first page.
            total = after == nil || after?.offsetID == 0 ? v.dialogs.count : nil
        case let .dialogsSlice(v):
            dialogs = v.dialogs; messages = v.messages; complete = v.dialogs.isEmpty; cachePeers(chats: v.chats, users: v.users)
            total = Int(v.count)
        case .dialogsNotModified: throw TelegramError.telegram("Unexpected unchanged dialogs")
        }
        var items: [TelegramChat] = []
        var cursor: TelegramPageCursor?
        for dialog in dialogs {
            guard case let .dialog(d) = dialog, let peer = peer(d.peer) else { continue }
            let date = messages.first(where: { Self.matches($0, peer: peer, id: d.topMessage) }).map(Self.messageDate) ?? 0
            // Cursor follows the raw dialog even if Saved Messages is filtered.
            cursor = TelegramPageCursor(offsetID: d.topMessage, offsetDate: date, offsetPeer: peer, section: section)
            guard peer.id != state.account?.userID || peer.kind != .user else { continue }
            guard var chat = chatCache[peer.key] else { continue }
            chat.isArchived = section == 1
            Self.applyDialogState(d, to: &chat)
            chat.lastMessageDate = date == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(date))
            chatCache[peer.key] = chat
            items.append(chat)
        }
        var next = complete ? nil : cursor
        if next == after { next = nil } // No loops on a malformed or stationary server cursor.
        if next == nil && section == 0 { next = TelegramPageCursor(offsetID: 0, offsetDate: 0, offsetPeer: nil, section: 1) }
        items.sort { ($0.lastMessageDate ?? .distantPast) > ($1.lastMessageDate ?? .distantPast) }
        return TelegramPage(items: items, next: next, total: total)
    }

    public func chat(_ peer: TelegramPeer) async throws -> TelegramChat {
        try await perform { try await self.refreshChat(peer) }
    }

    /// Send preflight must not even look up the chosen peer through a new login.
    public func chat(_ peer: TelegramPeer, expectedAccountID: Int64) async throws -> TelegramChat {
        let owner = UploadOwner(accountID: expectedAccountID, generation: generation)
        return try await perform(uploadOwner: owner) {
            try self.checkUpload(owner)
            let result = try await self.refreshChat(peer, uploadOwner: owner)
            try self.checkUpload(owner)
            return result
        }
    }

    func refreshChat(_ peer: TelegramPeer, uploadOwner: UploadOwner? = nil) async throws -> TelegramChat {
        let epoch = generation
        let api = try await primary(uploadOwner: uploadOwner)
        if let uploadOwner { try checkUpload(uploadOwner) }
        let result = try await api.messages.getPeerDialogs(peers: [.inputDialogPeer(TL.InputDialogPeer(peer: input(peer)))])
        if let uploadOwner { try checkUpload(uploadOwner) }
        try check(epoch)
        cachePeers(chats: result.chats, users: result.users)
        guard let chat = chatCache[peer.key] else { throw TelegramError.mediaUnavailable }
        return chat
    }

    public func topics(in peer: TelegramPeer, after: TelegramPageCursor? = nil) async throws -> TelegramPage<TelegramTopic> {
        try await perform {
            let epoch = self.generation
            let api = try await self.primary()
            let result = try await api.messages.getForumTopics(peer: self.input(peer), offsetDate: after?.offsetDate ?? 0,
                offsetId: after?.offsetID ?? 0, offsetTopic: after?.topicID ?? 0, limit: 100)
            try self.check(epoch)
            self.cachePeers(chats: result.chats, users: result.users)
            var values: [TelegramTopic] = []
            var next: TelegramPageCursor?
            for raw in result.topics {
                guard case let .forumTopic(t) = raw else { continue }
                let date = result.orderByCreateDate ? t.date : (result.messages.first(where: { Self.matches($0, peer: peer, id: t.topMessage) }).map(Self.messageDate) ?? t.date)
                next = TelegramPageCursor(offsetID: t.topMessage, offsetDate: date, offsetPeer: peer, section: 0, topicID: t.id)
                if !t.hidden { values.append(TelegramTopic(id: t.id, folder: TelegramFolder(peer: peer, topicID: t.id), title: t.title.isEmpty ? "Topic" : t.title, isClosed: t.closed, lastMessageDate: Date(timeIntervalSince1970: TimeInterval(date)))) }
            }
            if result.topics.count < 100 || next == after { next = nil }
            return TelegramPage(items: values, next: next)
        }
    }

    public func media(in folder: TelegramFolder, filter: TelegramMediaFilter = .all, after: TelegramPageCursor? = nil, limit: Int = 100,
                      expectedAccountID: Int64? = nil) async throws -> TelegramPage<TelegramMediaItem> {
        try await search("", in: folder, filter: filter, after: after, limit: limit, expectedAccountID: expectedAccountID)
    }

    /// Server-side search, including topic scope. A folder is required: Wharf's
    /// search UI searches the open chat/topic, not the loaded page in memory.
    public func search(_ query: String, in folder: TelegramFolder, filter: TelegramMediaFilter = .all, after: TelegramPageCursor? = nil, limit: Int = 100,
                      expectedAccountID: Int64? = nil) async throws -> TelegramPage<TelegramMediaItem> {
        try await performRead(accountID: expectedAccountID) { owner in
            let epoch = self.generation
            let api = try await self.primary(uploadOwner: owner)
            let size = max(1, min(limit, 100))
            let chat = try await self.refreshChat(folder.peer, uploadOwner: owner)
            if let owner { try self.checkUpload(owner) }
            let raw: TL.Messages.MessagesType
            if query.isEmpty && filter == .all {
                // An empty unfiltered search can be rejected with
                // SEARCH_QUERY_EMPTY. Use history/replies for browsing.
                if let topic = folder.topicID {
                    raw = try await api.messages.getReplies(peer: self.input(folder.peer), msgId: topic,
                        offsetId: after?.offsetID ?? 0, offsetDate: 0, addOffset: 0,
                        limit: Int32(size), maxId: 0, minId: 0, hash: 0)
                } else {
                    raw = try await api.messages.getHistory(peer: self.input(folder.peer),
                        offsetId: after?.offsetID ?? 0, offsetDate: 0, addOffset: 0,
                        limit: Int32(size), maxId: 0, minId: 0, hash: 0)
                }
            } else {
                raw = try await api.messages.search(peer: self.input(folder.peer), q: query, topMsgId: folder.topicID,
                    filter: filter.input, minDate: 0, maxDate: 0, offsetId: after?.offsetID ?? 0,
                    addOffset: 0, limit: Int32(size), maxId: 0, minId: 0, hash: 0)
            }
            if let owner { try self.checkUpload(owner) }
            let result = Self.messages(raw)
            try self.check(epoch)
            self.cachePeers(chats: result.chats, users: result.users)
            var items: [TelegramMediaItem] = []
            for raw in result.messages {
                guard Self.matches(raw, peer: folder.peer, id: Self.messageID(raw)) else { continue }
                guard case let .message(message) = raw else {
                    self.forgetMusic(TelegramMediaID(folder: folder, messageID: Self.messageID(raw)))
                    continue
                }
                guard let reference = Self.mapMedia(message, folder: folder, protected: chat.isProtected) else {
                    self.forgetMusic(TelegramMediaID(folder: folder, messageID: message.id))
                    continue
                }
                guard filter.accepts(reference.item.kind) else {
                    if self.musicRenditions[self.musicKey(reference.item.id)]?.value?.revision != reference.item.audio?.revisionKey {
                        self.forgetMusic(reference.item.id)
                    }
                    continue
                }
                items.append(self.remember(reference))
            }
            let last = result.messages.last
            var next = last.map { TelegramPageCursor(offsetID: Self.messageID($0), offsetDate: Self.messageDate($0), offsetPeer: folder.peer, section: 0) }
            if result.messages.count < size || next == after { next = nil }
            return TelegramPage(items: items, next: next)
        }
    }

    public func item(_ id: TelegramMediaID, expectedAccountID: Int64? = nil) async throws -> TelegramMediaItem {
        try await performRead(accountID: expectedAccountID) { owner in
            try await self.refreshReference(id, owner: owner).item
        }
    }

    func refreshReference(_ id: TelegramMediaID, owner: UploadOwner? = nil) async throws -> MediaReference {
        let epoch = generation
        let api = try await primary(uploadOwner: owner)
        if let owner { try checkUpload(owner) }
        let ids: [TL.InputMessageType] = [.inputMessageID(TL.InputMessageID(id: id.messageID))]
        let response: TL.Messages.MessagesType
        if id.folder.peer.kind == .channel { response = try await api.channels.getMessages(channel: id.folder.peer.channel, id: ids) }
        else { response = try await api.messages.getMessages(id: ids) }
        if let owner { try checkUpload(owner) }
        try check(epoch)
        let result = Self.messages(response)
        try check(epoch)
        cachePeers(chats: result.chats, users: result.users)
        return try refreshedReference(id, from: result.messages)
    }

    func refreshedReference(_ id: TelegramMediaID, from messages: [TL.MessageType]) throws -> MediaReference {
        guard let raw = messages.first(where: { Self.matches($0, peer: id.folder.peer, id: id.messageID) }),
              case let .message(message) = raw,
              let reference = Self.mapMedia(message, folder: id.folder, protected: chatCache[id.folder.peer.key]?.isProtected ?? true) else {
            forgetMusic(id)
            throw TelegramError.mediaUnavailable
        }
        // Edits can replace media without changing the message. Only legacy
        // message-only routes lack an attachment ID; pin them on first lookup.
        guard id.attachment == "media" || reference.item.id == id else {
            if musicRenditions[musicKey(id)]?.value?.revision != reference.item.audio?.revisionKey { forgetMusic(id) }
            throw TelegramError.mediaUnavailable
        }
        _ = remember(reference)
        return mediaCache[reference.item.id] ?? reference
    }
}
