import Foundation
import MTProtoClientKit
import TelegramAPI

extension TelegramService {
    private static func identity(_ raw: TL.PeerType) -> TelegramPeer {
        switch raw {
        case let .peerUser(p): TelegramPeer(kind: .user, id: p.userId)
        case let .peerChat(p): TelegramPeer(kind: .basicGroup, id: p.chatId)
        case let .peerChannel(p): TelegramPeer(kind: .channel, id: p.channelId)
        }
    }
    func peer(_ raw: TL.PeerType) -> TelegramPeer? { chatCache[Self.identity(raw).key]?.peer }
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

    func cachePeers(chats: [TL.ChatType], users: [TL.UserType], messages: [TL.MessageType] = [],
                    onPeer: (TelegramPeer) -> Void = { _ in }) {
        for raw in users {
            guard case let .user(u) = raw else { continue }
            let p = TelegramPeer(kind: .user, id: u.id, accessHash: u.accessHash ?? 0)
            onPeer(p)
            if u.min && chatCache[p.key] != nil { continue }
            let name = [u.firstName, u.lastName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            let isSelf = u.id == state.account?.userID
            store(TelegramChat(peer: p, kind: isSelf ? .savedMessages : (u.bot ? .bot : .user),
                title: isSelf ? "Saved Messages" : (name.isEmpty ? (u.username ?? "Chat") : name),
                isArchived: chatCache[p.key]?.isArchived ?? false, isForum: u.botForumView,
                isProtected: false, canSendMedia: !u.deleted, lastMessageDate: chatCache[p.key]?.lastMessageDate,
                photo: isSelf ? nil : Self.photo(u.photo), isContact: u.contact))
            chatCache[p.key]?.protectionKnown = !u.min
        }
        for raw in chats {
            switch raw {
            case let .chat(c):
                let p = TelegramPeer(kind: .basicGroup, id: c.id)
                onPeer(p)
                if c.noforwards { restrictExports(p) }
                store(TelegramChat(peer: p, kind: .group, title: c.title.isEmpty ? "Group" : c.title,
                    isArchived: chatCache[p.key]?.isArchived ?? false, isForum: false, isProtected: c.noforwards,
                    canSendMedia: !c.left && !c.deactivated && c.migratedTo == nil && (c.creator || c.adminRights != nil || !Self.documentsBanned(c.defaultBannedRights)),
                    lastMessageDate: chatCache[p.key]?.lastMessageDate, photo: Self.photo(c.photo)))
            case let .channel(c):
                let p = TelegramPeer(kind: .channel, id: c.id, accessHash: c.accessHash ?? 0)
                onPeer(p)
                if c.min && chatCache[p.key] != nil { continue }
                if !c.min && c.noforwards { restrictExports(p) }
                let admin = c.creator || (c.broadcast ? c.adminRights?.postMessages == true : c.adminRights != nil)
                let allowed = c.broadcast ? admin : (admin || (!Self.documentsBanned(c.bannedRights) && !Self.documentsBanned(c.defaultBannedRights)))
                store(TelegramChat(peer: p, kind: c.broadcast ? .channel : .supergroup, title: c.title.isEmpty ? (c.broadcast ? "Channel" : "Group") : c.title,
                    isArchived: chatCache[p.key]?.isArchived ?? false, isForum: c.forum, isProtected: c.noforwards,
                    canSendMedia: !c.left && allowed, lastMessageDate: chatCache[p.key]?.lastMessageDate, photo: Self.photo(c.photo)))
                chatCache[p.key]?.protectionKnown = !c.min
            case let .chatForbidden(c):
                let p = TelegramPeer(kind: .basicGroup, id: c.id)
                onPeer(p)
                chatCache[p.key] = TelegramChat(peer: p, kind: .group, title: c.title, isArchived: false, isForum: false, isProtected: true, canSendMedia: false, lastMessageDate: nil)
                chatCache[p.key]?.protectionKnown = false
            case let .channelForbidden(c):
                let p = TelegramPeer(kind: .channel, id: c.id, accessHash: c.accessHash)
                onPeer(p)
                chatCache[p.key] = TelegramChat(peer: p, kind: c.broadcast ? .channel : .supergroup, title: c.title, isArchived: false, isForum: false, isProtected: true, canSendMedia: false, lastMessageDate: nil)
                chatCache[p.key]?.protectionKnown = false
            default: break
            }
        }
        for case let .message(message) in messages { noteProtectedMessage(message) }
    }

    func noteProtectedMessage(_ message: TL.Message) {
        guard message.noforwards else { return }
        let peer = Self.identity(message.peerId)
        // Avoid a second purge per row when the entire peer is protected.
        if let chat = chatCache[peer.key], chat.protectionKnown && chat.isProtected { return }
        restrictExports(peer, messageID: message.id)
    }

    /// A cancelled reply must not populate the ordinary caches, but a restriction
    /// already received for this login still fences exports. Live replies take
    /// the normal cachePeers/refreshedReference path instead, never both.
    private func checkReply(_ owner: UploadOwner?, session: UUID, peer: TelegramPeer, messageID: Int32? = nil,
                            chats: [TL.ChatType], messages: [TL.MessageType], users: [TL.UserType] = [],
                            musicExport: Bool = false) throws {
        if let owner, !isCurrent(owner) { throw TelegramUploadFailure.accountNotVerified }
        guard session == chatLists.session else { throw CancellationError() }
        if musicExport {
            // Validate before cachePeers: a contradictory reply must neither
            // authorize this save nor revoke a still-playing preview.
            let peerKnown: Bool
            do {
                try Self.checkMusicExportPeer(peer, chats: chats, users: users, required: messageID == nil)
                peerKnown = true
            } catch TelegramError.protectedContent {
                restrictExports(peer)
                throw TelegramError.protectedContent
            } catch { peerKnown = false }
            if let messageID {
                guard messages.count == 1, case let .message(m) = messages[0],
                      m.id == messageID, peer.matches(m.peerId) else { throw TelegramError.mediaUnavailable }
                // A minimal peer does not negate an explicit restriction on
                // the exact message, even if this transfer was just cancelled.
                try checkMusicProtection(m, peer: peer)
            }
            guard peerKnown else { throw TelegramError.mediaUnavailable }
        }
        guard Task.isCancelled else { return }
        let protected = chats.contains { raw in
            switch raw {
            case let .chat(c): peer.kind == .basicGroup && c.id == peer.id && c.noforwards
            case let .channel(c): peer.kind == .channel && c.id == peer.id && !c.min && c.noforwards
            default: false
            }
        }
        if protected {
            restrictExports(peer)
        } else {
            var seen = Set<Int32>()
            for case let .message(m) in messages where peer.matches(m.peerId) &&
                (m.noforwards || (musicExport && Self.restrictedHere(m.restrictionReason))) {
                guard messageID == nil || messageID == m.id, seen.insert(m.id).inserted else { continue }
                restrictExports(peer, messageID: m.id)
            }
        }
        throw CancellationError()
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
        try await performRead(accountID: nil) { owner in
            let section = after?.section ?? 0
            var page = try await self.dialogPage(section: section, after: after, owner: owner)
            if after == nil, let saved = self.savedPeer {
                page.items.insert(self.chatCache[saved.key] ?? Self.savedChat(saved), at: 0)
            }
            // Only the legacy engine listing walks into the archive. The
            // interactive list has independent main and archive cursors.
            if page.next == nil && section == 0 {
                page.next = TelegramPageCursor(offsetID: 0, offsetDate: 0, offsetPeer: nil, section: 1)
            }
            return page
        }
    }

    public func archivedChats(after: TelegramPageCursor? = nil) async throws -> TelegramPage<TelegramChat> {
        try await performRead(accountID: nil) { owner in
            try await self.dialogPage(section: 1, after: after, owner: owner)
        }
    }

    public func chat(_ peer: TelegramPeer) async throws -> TelegramChat {
        try await performRead(accountID: nil) { owner in try await self.refreshChat(peer, uploadOwner: owner) }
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

    func refreshChat(_ peer: TelegramPeer, uploadOwner: UploadOwner? = nil, musicExport: Bool = false) async throws -> TelegramChat {
        let session = chatLists.session
        let api = try await primary(uploadOwner: uploadOwner)
        if let uploadOwner { try checkUpload(uploadOwner) }
        let result: TL.Messages.PeerDialogs
        do { result = try await api.messages.getPeerDialogs(peers: [.inputDialogPeer(TL.InputDialogPeer(peer: input(peer)))]) }
        catch let error where (TelegramError.map(error) as? TelegramError) == .protectedContent {
            if let uploadOwner, isCurrent(uploadOwner), session == chatLists.session { restrictExports(peer) }
            throw TelegramError.protectedContent
        }
        catch {
            noteChannelLoss(error, peer: peer, owner: uploadOwner, session: session)
            throw error
        }
        // An explicit save may first call chat(expectedAccountID:), before
        // entering the music-specific file checks. A forbidden target on that
        // lookup is also a loss; unrelated peers do not belong to this scope.
        let forbidden = result.chats.contains { raw in
            switch raw {
            case let .chatForbidden(c): peer.kind == .basicGroup && c.id == peer.id
            case let .channelForbidden(c): peer.kind == .channel && c.id == peer.id
            default: false
            }
        }
        try checkReply(uploadOwner, session: session, peer: peer, chats: result.chats, messages: result.messages,
                       users: result.users, musicExport: musicExport || TelegramMusicWiFi.isActive || forbidden)
        cachePeers(chats: result.chats, users: result.users, messages: result.messages)
        guard let chat = chatCache[peer.key], !chat.isProtected || chat.protectionKnown else { throw TelegramError.mediaUnavailable }
        return chat
    }

    // Only a single-channel lookup identifies the affected peer. Do not
    // generalize a private-channel error to other peers or to sign-out.
    private func noteChannelLoss(_ error: Error, peer: TelegramPeer, owner: UploadOwner?, session: UUID) {
        guard peer.kind == .channel, let rpc = error as? MTProtoRPCError, rpc.message == "CHANNEL_PRIVATE",
              rpc.code == 400 || rpc.code == 403,
              let owner, isCurrent(owner), session == chatLists.session else { return }
        restrictExports(peer)
    }

    private static func restrictedHere(_ reasons: [TL.RestrictionReason]?) -> Bool {
        reasons?.contains { $0.platform == "all" || $0.platform == "ios" } == true
    }

    private func checkMusicProtection(_ message: TL.Message, peer: TelegramPeer) throws {
        if message.noforwards || Self.restrictedHere(message.restrictionReason) {
            restrictExports(peer, messageID: message.id)
            throw TelegramError.protectedContent
        }
    }

    /// getPeerDialogs must prove permission; getMessages need not repeat the
    /// peer, but cannot contradict it. An empty/minimal or ambiguous record
    /// blocks the save without proving a loss of access on this device.
    static func checkMusicExportPeer(_ peer: TelegramPeer, chats: [TL.ChatType], users: [TL.UserType],
                                     required: Bool = true) throws {
        if peer.kind == .user {
            let matches = users.filter {
                switch $0 {
                case let .user(u): u.id == peer.id
                case let .userEmpty(u): u.id == peer.id
                }
            }
            if matches.isEmpty && !required { return }
            guard matches.count == 1, case let .user(u) = matches[0], !u.min else { throw TelegramError.mediaUnavailable }
            guard !restrictedHere(u.restrictionReason) else { throw TelegramError.protectedContent }
            guard !u.deleted, !u.restricted, u.restrictionReason == nil else { throw TelegramError.mediaUnavailable }
            return
        }
        let matches = chats.filter {
            switch $0 {
            case let .chat(c): peer.kind == .basicGroup && c.id == peer.id
            case let .chatEmpty(c): peer.kind == .basicGroup && c.id == peer.id
            case let .chatForbidden(c): peer.kind == .basicGroup && c.id == peer.id
            case let .channel(c): peer.kind == .channel && c.id == peer.id
            case let .channelForbidden(c): peer.kind == .channel && c.id == peer.id
            }
        }
        if matches.isEmpty && !required { return }
        guard matches.count == 1 else { throw TelegramError.mediaUnavailable }
        switch matches[0] {
        case .chatEmpty: throw TelegramError.mediaUnavailable
        case .chatForbidden, .channelForbidden: throw TelegramError.protectedContent
        case let .chat(c):
            guard !c.noforwards else { throw TelegramError.protectedContent }
            guard !c.left, !c.deactivated, c.migratedTo == nil else { throw TelegramError.mediaUnavailable }
        case let .channel(c):
            guard !c.min else { throw TelegramError.mediaUnavailable }
            guard !c.noforwards, !restrictedHere(c.restrictionReason) else { throw TelegramError.protectedContent }
            if let ban = c.bannedRights, ban.viewMessages,
               ban.untilDate == 0 || Double(ban.untilDate) > Date().timeIntervalSince1970 { throw TelegramError.protectedContent }
            guard !c.left, !c.restricted, c.restrictionReason == nil else { throw TelegramError.mediaUnavailable }
        }
    }

    public func topics(in peer: TelegramPeer, after: TelegramPageCursor? = nil) async throws -> TelegramPage<TelegramTopic> {
        try await performRead(accountID: nil) { owner in
            let session = self.chatLists.session
            let api = try await self.primary(uploadOwner: owner)
            let result = try await api.messages.getForumTopics(peer: self.input(peer), offsetDate: after?.offsetDate ?? 0,
                offsetId: after?.offsetID ?? 0, offsetTopic: after?.topicID ?? 0, limit: 100)
            try self.checkReply(owner, session: session, peer: peer, chats: result.chats, messages: result.messages)
            self.cachePeers(chats: result.chats, users: result.users, messages: result.messages)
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
            let session = self.chatLists.session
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
            let result = Self.messages(raw)
            try self.checkReply(owner, session: session, peer: folder.peer, chats: result.chats, messages: result.messages)
            self.cachePeers(chats: result.chats, users: result.users, messages: result.messages)
            let protected = chat.isProtected || self.chatCache[folder.peer.key]?.isProtected == true
            var items: [TelegramMediaItem] = []
            for raw in result.messages {
                guard Self.matches(raw, peer: folder.peer, id: Self.messageID(raw)) else { continue }
                guard case let .message(message) = raw else {
                    self.forgetMusic(TelegramMediaID(folder: folder, messageID: Self.messageID(raw)))
                    continue
                }
                guard let reference = Self.mapMedia(message, folder: folder, protected: protected) else {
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
        try await performRead(accountID: expectedAccountID, media: id) { owner in
            try await self.refreshReference(id, owner: owner).item
        }
    }

    func refreshReference(_ id: TelegramMediaID, owner: UploadOwner? = nil, musicExport: Bool = false) async throws -> MediaReference {
        let session = chatLists.session
        let lease = musicExport ? musicRenditions[musicKey(id)]?.value : nil
        let api = try await primary(uploadOwner: owner)
        if let owner { try checkUpload(owner) }
        let ids: [TL.InputMessageType] = [.inputMessageID(TL.InputMessageID(id: id.messageID))]
        let response: TL.Messages.MessagesType
        if id.folder.peer.kind == .channel {
            do { response = try await api.channels.getMessages(channel: id.folder.peer.channel, id: ids) }
            catch {
                noteChannelLoss(error, peer: id.folder.peer, owner: owner, session: session)
                throw error
            }
        } else { response = try await api.messages.getMessages(id: ids) }
        let result = Self.messages(response)
        try checkReply(owner, session: session, peer: id.folder.peer, messageID: id.messageID,
                       chats: result.chats, messages: result.messages, users: result.users, musicExport: musicExport)
        if musicExport {
            guard let lease, lease.isCurrent, musicRenditions[musicKey(id)]?.value === lease else { throw CancellationError() }
            guard chatCache[id.folder.peer.key]?.protectionKnown == true else { throw TelegramError.mediaUnavailable }
        }
        cachePeers(chats: result.chats, users: result.users)
        return try refreshedReference(id, from: result.messages, musicExport: musicExport)
    }

    // The normal mapper also supports many preview-only files. A song must
    // not be a voice/video wrapper or contain conflicting document attributes.
    private static func checkMusicDocument(_ message: TL.Message) throws {
        guard message.restrictionReason == nil, !message.videoProcessingPending,
              case let .messageMediaDocument(media)? = message.media, !media.voice, !media.round, !media.video,
              !media.spoiler, !media.nopremium, media.videoCover == nil, media.videoTimestamp == nil, media.altDocuments == nil,
              case let .document(doc)? = media.document, doc.id != 0, doc.accessHash != 0, doc.dcId > 0, doc.size > 0,
              doc.videoThumbs == nil, !doc.fileReference.isEmpty else { throw TelegramError.mediaUnavailable }
        var audio = false, filename = false
        for attr in doc.attributes {
            switch attr {
            case let .documentAttributeAudio(a) where !a.voice && !audio: audio = true
            case .documentAttributeFilename where !filename: filename = true
            default: throw TelegramError.mediaUnavailable
            }
        }
    }

    func refreshedReference(_ id: TelegramMediaID, from messages: [TL.MessageType], musicExport: Bool = false) throws -> MediaReference {
        guard !musicExport || messages.count == 1,
              let raw = messages.first(where: { Self.matches($0, peer: id.folder.peer, id: id.messageID) }),
              case let .message(message) = raw else {
            if !musicExport { forgetMusic(id) }
            throw TelegramError.mediaUnavailable
        }
        let chat = chatCache[id.folder.peer.key]
        if musicExport {
            try checkMusicProtection(message, peer: id.folder.peer)
            if chat?.protectionKnown == false { throw TelegramError.mediaUnavailable }
            try Self.checkMusicDocument(message)
        } else { noteProtectedMessage(message) }
        guard let reference = Self.mapMedia(message, folder: id.folder, protected: chat?.isProtected ?? true),
              !musicExport || reference.item.audio != nil else {
            if !musicExport { forgetMusic(id) }
            throw TelegramError.mediaUnavailable
        }
        // getMessages takes no topic parameter. mapMedia projects the passed
        // folder, so that projected ID by itself cannot prove membership.
        if musicExport, let topic = id.folder.topicID {
            guard topic > 0, case let .messageReplyHeader(reply)? = message.replyTo, reply.forumTopic,
                  reply.replyToPeerId.map({ id.folder.peer.matches($0) }) ?? true,
                  (reply.replyToTopId ?? reply.replyToMsgId) == topic else { throw TelegramError.mediaUnavailable }
        }
        // Edits can replace media without changing the message. Only legacy
        // message-only routes lack an attachment ID; pin them on first lookup.
        guard id.attachment == "media" || reference.item.id == id else {
            if !musicExport, musicRenditions[musicKey(id)]?.value?.revision != reference.item.audio?.revisionKey { forgetMusic(id) }
            throw TelegramError.mediaUnavailable
        }
        // Missing tags or artwork can still map to audio. A pre-existing
        // editDate isn't enough to make that partial reply authoritative.
        // Only a demonstrably new edit may replace a playing revision here.
        if musicExport, let current = musicRenditions[musicKey(id)]?.value, current.revision != reference.item.audio?.revisionKey {
            guard message.editDate != nil else { throw TelegramError.mediaUnavailable }
            var original = message
            original.editDate = nil
            guard Self.mapMedia(original, folder: id.folder, protected: false)?.item.audio?.revisionKey == current.revision else {
                throw TelegramError.mediaUnavailable
            }
        }
        _ = remember(reference)
        return mediaCache[reference.item.id] ?? reference
    }
}
