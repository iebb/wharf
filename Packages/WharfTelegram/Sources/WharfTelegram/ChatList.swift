import Foundation
import TelegramAPI

public enum TelegramChatListScope: Sendable, Hashable {
    case main, archived, folder(TelegramDialogFilter)
}

/// Identifies one particular next request, not an index into the visible rows.
/// Another tab may already have consumed it by the time it is presented.
public struct TelegramChatListCursor: Sendable, Hashable {
    fileprivate let snapshot: UUID
    fileprivate let scope: TelegramChatListScope
    fileprivate let request: DialogRequest
}

/// Replace, don't append: a newly discovered pin or archived match can go
/// ahead of any previously displayed chat. Empty items do not imply EOF.
public struct TelegramChatListSnapshot: Sendable {
    public let items: [TelegramChat]
    public let next: TelegramChatListCursor?
    public let total: Int?

    public init(items: [TelegramChat], next: TelegramChatListCursor? = nil, total: Int? = nil) {
        self.items = items
        self.next = next
        self.total = total
    }
}

private enum DialogRequest: Sendable, Hashable {
    case section(Int32, TelegramPageCursor?)
    case named([TelegramPeer])
}

private struct DialogRow {
    var chat: TelegramChat
    let muteUntil: Int32
}

private struct DialogBatch {
    var rows: [DialogRow] = []
    var next: TelegramPageCursor?
    var total: Int?
}

/// Only actual dialogs belong here. The service's general peer cache also
/// contains authors, forwarded-from peers, etc., without any dialog state.
private struct DialogPages {
    struct Section {
        var keys: [String] = []
        var seen: Set<String> = []
        var offsets: Set<String> = []
        var next: TelegramPageCursor?
        var total: Int?

        mutating func append(_ batch: DialogBatch) {
            for row in batch.rows where seen.insert(row.chat.peer.key).inserted { keys.append(row.chat.peer.key) }
            // Later requests exclude pins and may report a smaller count.
            if let count = batch.total { total = max(total ?? 0, count) }
            next = nil
            guard let cursor = batch.next, let key = cursor.offsetPeer?.key,
                  offsets.insert(key).inserted, total.map({ seen.count < $0 }) ?? true else { return }
            next = cursor
        }
    }

    private let id = UUID()
    private var revisions: [Int32: UUID] = [:]
    private var namedRevision = UUID()
    var sections: [Int32: Section] = [:]
    var rows: [String: DialogRow] = [:]
    var order: [String] = []
    var requested: Set<TelegramPeer> = []

    init() {}

    func revision(for request: DialogRequest) -> UUID {
        switch request {
        case let .section(section, _): return revisions[section] ?? id
        case .named: return namedRevision
        }
    }

    /// Commit a refresh only to its source. A peer may have moved to the
    /// other section since this section's old page was loaded.
    mutating func retire(_ request: DialogRequest) {
        let removed: Set<String>
        switch request {
        case let .section(section, _):
            revisions[section] = UUID()
            let old = sections.removeValue(forKey: section)
            removed = Set((old?.keys ?? []).filter { rows[$0]?.chat.isArchived == (section == 1) })
        case let .named(peers):
            namedRevision = UUID()
            removed = Set(peers.map(\.key))
        }
        for key in removed { rows[key] = nil }
        order.removeAll { removed.contains($0) }
        requested = requested.filter { !removed.contains($0.key) }
    }

    mutating func accept(_ batch: DialogBatch, for request: DialogRequest) {
        switch request {
        case let .section(section, _): sections[section, default: Section()].append(batch)
        case let .named(peers): requested.formUnion(peers) // Including absent/deleted dialogs.
        }
        for row in batch.rows {
            let key = row.chat.peer.key
            if rows.updateValue(row, forKey: key) == nil { order.append(key) }
        }
    }

    func initial(_ scope: TelegramChatListScope) -> DialogRequest? {
        switch scope {
        case .main: return sections[0] == nil ? .section(0, nil) : nil
        case .archived: return sections[1] == nil ? .section(1, nil) : nil
        case let .folder(folder):
            // A tab switch is not a request to advance any existing listing.
            if !folder.explicitOnly { return sections.isEmpty && rows.isEmpty ? .section(0, nil) : nil }
            if folder.namedPeers.contains(where: { rows[$0.key] != nil || requested.contains($0) }) { return nil }
            return next(scope)
        }
    }

    func next(_ scope: TelegramChatListScope) -> DialogRequest? {
        func page(_ id: Int32) -> DialogRequest? {
            guard let section = sections[id] else { return .section(id, nil) }
            return section.next.map { .section(id, $0) }
        }
        switch scope {
        case .main: return page(0)
        case .archived: return page(1)
        case let .folder(folder):
            let missing = folder.namedPeers.filter { rows[$0.key] == nil && !requested.contains($0) }
            if !missing.isEmpty { return .named(Array(missing.prefix(100))) }
            if folder.explicitOnly { return nil }
            return page(0) ?? (folder.excludeArchived ? nil : page(1))
        }
    }

    func project(_ scope: TelegramChatListScope, saved: TelegramPeer) -> TelegramChatListSnapshot {
        let now = Date().timeIntervalSince1970
        func chat(_ key: String) -> TelegramChat? {
            guard var row = rows[key] else { return nil }
            row.chat.isMuted = TimeInterval(row.muteUntil) > now
            return row.chat
        }
        let items: [TelegramChat], total: Int?
        switch scope {
        case .main, .archived:
            let section = sections[scope == .main ? 0 : 1]
            var loaded = (section?.keys ?? []).compactMap(chat).filter {
                $0.kind != .savedMessages && $0.isArchived == (scope == .archived)
            }
            if scope == .main {
                var entry = chat(saved.key) ?? TelegramService.savedChat(saved)
                entry.isArchived = false
                loaded.insert(entry, at: 0)
            }
            items = loaded
            total = section?.total
        case let .folder(folder):
            items = folder.order(order.compactMap(chat))
            total = nil
        }
        let token = next(scope).map { TelegramChatListCursor(snapshot: revision(for: $0), scope: scope, request: $0) }
        return TelegramChatListSnapshot(items: items, next: token, total: total)
    }
}

/// Owned by one service login. Replacing pages is transactional; a failed
/// refresh neither erases usable rows nor advances a continuation.
struct ChatListCache {
    let session = UUID()
    fileprivate var pages = DialogPages()
    // A superseding refresh retires in-flight work immediately, while the
    // previous page revisions remain valid until we commit the replacement.
    fileprivate var revision = UUID()
    fileprivate var loading: [DialogRequest: Task<Void, Error>] = [:]
    fileprivate var refreshing: DialogRequest?
    fileprivate var deadline: ContinuousClock.Instant?
    var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock().now }

    init() {}

    mutating func cancelRequests() {
        revision = UUID()
        for task in loading.values { task.cancel() }
        loading.removeAll()
        refreshing = nil
    }

    fileprivate func checkWait() throws {
        guard let deadline else { return }
        let remaining = now().duration(to: deadline)
        guard remaining > .zero else { return }
        let parts = remaining.components
        throw TelegramError.floodWait(seconds: Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0))
    }
}

extension TelegramService {
    /// Project a new tab even while requests are gated. Never connects,
    /// consults storage, advances a cursor or synthesizes a cold listing.
    public func cachedChatList(_ scope: TelegramChatListScope, expectedAccountID: Int64) -> TelegramChatListSnapshot? {
        guard expectedAccountID > 0, let saved = savedPeer, saved.id == expectedAccountID,
              !chatLists.pages.sections.isEmpty || !chatLists.pages.requested.isEmpty,
              chatLists.pages.initial(scope) == nil else { return nil }
        return chatLists.pages.project(scope, saved: saved)
    }

    /// One explicit action makes at most one dialog RPC. A nil cursor projects
    /// all known results, fetching a first page only for a cold listing.
    public func chatList(_ scope: TelegramChatListScope, after: TelegramChatListCursor? = nil,
                         refresh: Bool = false, expectedAccountID: Int64) async throws -> TelegramChatListSnapshot {
        try await performRead(accountID: expectedAccountID) { owner in
            guard let owner, let saved = self.savedPeer else { throw TelegramError.notSignedIn }
            let request: DialogRequest?
            if let after {
                guard !refresh, after.scope == scope,
                      after.snapshot == self.chatLists.pages.revision(for: after.request) else { throw CancellationError() }
                // A replay (or another tab advancing the shared page) is local.
                request = self.chatLists.pages.next(scope) == after.request ? after.request : nil
            } else {
                request = refresh ? DialogPages().initial(scope) : self.chatLists.pages.initial(scope)
            }
            if let request { try await self.loadDialogs(request, owner: owner, refresh: refresh) }
            try self.checkUpload(owner)
            return self.chatLists.pages.project(scope, saved: saved)
        }
    }

    private func loadDialogs(_ request: DialogRequest, owner: UploadOwner, refresh: Bool) async throws {
        try chatLists.checkWait()
        if refresh && chatLists.refreshing != request {
            chatLists.cancelRequests()
            chatLists.refreshing = request
        }
        let revision = chatLists.revision
        // The cache owns a shared request across tab changes. Only invalidation
        // or a superseding refresh cancels it; callers check their own lifetime.
        if chatLists.loading[request] == nil {
            guard chatLists.refreshing == nil || refresh else { throw CancellationError() }
            chatLists.loading[request] = Task {
                defer {
                    if self.chatLists.revision == revision {
                        self.chatLists.loading[request] = nil
                        if refresh { self.chatLists.refreshing = nil }
                    }
                }
                let batch = try await self.fetchDialogs(request, owner: owner)
                try self.checkUpload(owner)
                guard self.chatLists.revision == revision else { throw CancellationError() }
                if refresh { self.chatLists.pages.retire(request) }
                self.chatLists.pages.accept(batch, for: request)
            }
        }
        guard let task = chatLists.loading[request] else { throw CancellationError() }
        try await task.value
        guard chatLists.revision == revision else { throw CancellationError() }
    }

    /// Gate the RPC, not local projections. No retries, timers or sleeps, and
    /// the original monotonic deadline survives tab changes and app suspension.
    func dialogRPC<T: Sendable>(_ owner: UploadOwner?, _ operation: (TLClient) async throws -> T) async throws -> T {
        guard let owner else { throw TelegramError.notSignedIn }
        let session = chatLists.session
        try chatLists.checkWait()
        let api = try await primary(uploadOwner: owner)
        try checkUpload(owner)
        guard chatLists.session == session else { throw CancellationError() }
        try chatLists.checkWait()
        do {
            let result = try await operation(api)
            try checkUpload(owner)
            guard chatLists.session == session else { throw CancellationError() }
            return result
        } catch {
            guard chatLists.session == session else { throw CancellationError() }
            if case let .floodWait(seconds)? = TelegramError.map(error) as? TelegramError, seconds > 0 {
                let until = chatLists.now().advanced(by: .seconds(seconds))
                chatLists.deadline = max(until, chatLists.deadline ?? until)
            }
            throw error
        }
    }

    static func savedChat(_ peer: TelegramPeer) -> TelegramChat {
        TelegramChat(peer: peer, kind: .savedMessages, title: "Saved Messages", isArchived: false,
                     isForum: false, isProtected: false, canSendMedia: true)
    }

    /// Same decoder, but the engine's existing API returns independent pages
    /// (and a serializable server cursor), not cumulative UI snapshots.
    func dialogPage(section: Int32, after: TelegramPageCursor?, owner: UploadOwner?) async throws -> TelegramPage<TelegramChat> {
        let batch = try await fetchDialogs(.section(section, after), owner: owner)
        let items = batch.rows.map(\.chat).filter { $0.kind != .savedMessages }.sorted {
            ($0.lastMessageDate ?? .distantPast) > ($1.lastMessageDate ?? .distantPast)
        }
        return TelegramPage(items: items, next: batch.next, total: batch.total)
    }

    private func fetchDialogs(_ request: DialogRequest, owner: UploadOwner?) async throws -> DialogBatch {
        let dialogs: [TL.DialogType], messages: [TL.MessageType], chats: [TL.ChatType], users: [TL.UserType]
        var batch = DialogBatch()
        var section: Int32?
        var previous: TelegramPageCursor?
        var hasMore = false
        switch request {
        case let .section(id, after):
            let result = try await dialogRPC(owner) { api in
                try await api.messages.getDialogs(excludePinned: (after?.offsetID ?? 0) != 0, folderId: id,
                    offsetDate: after?.offsetDate ?? 0, offsetId: after?.offsetID ?? 0,
                    offsetPeer: after?.offsetPeer.map(self.input) ?? .inputPeerEmpty(TL.InputPeerEmpty()), limit: 100, hash: 0)
            }
            section = id
            previous = after
            switch result {
            case let .dialogs(v):
                (dialogs, messages, chats, users) = (v.dialogs, v.messages, v.chats, v.users)
                if (after?.offsetID ?? 0) == 0 { batch.total = v.dialogs.count }
            case let .dialogsSlice(v):
                (dialogs, messages, chats, users) = (v.dialogs, v.messages, v.chats, v.users)
                batch.total = Int(v.count)
                hasMore = true
            case .dialogsNotModified: throw TelegramError.telegram("Unexpected unchanged dialogs")
            }
        case let .named(peers):
            let result = try await dialogRPC(owner) { api in
                try await api.messages.getPeerDialogs(peers: peers.map { .inputDialogPeer(TL.InputDialogPeer(peer: self.input($0))) })
            }
            (dialogs, messages, chats, users) = (result.dialogs, result.messages, result.chats, result.users)
        }
        if let owner { try checkUpload(owner) }
        var supplied: Set<String> = []
        cachePeers(chats: chats, users: users, messages: messages) { _ = supplied.insert($0.key) }
        let byID = Dictionary(grouping: messages, by: Self.messageID)
        for raw in dialogs {
            guard case let .dialog(d) = raw, let peer = peer(d.peer), supplied.contains(peer.key),
                  var chat = chatCache[peer.key] else { continue }
            let top = byID[d.topMessage]?.first { Self.matches($0, peer: peer, id: d.topMessage) }
            let date = top.map(Self.messageDate) ?? 0
            // Pagination follows the raw dialog, including Saved Messages,
            // before filtering, deduplication or any folder-specific sorting.
            if hasMore, let section, d.topMessage > 0 {
                batch.next = TelegramPageCursor(offsetID: d.topMessage, offsetDate: date, offsetPeer: peer, section: section)
            }
            chat.lastMessageDate = date == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(date))
            chat.isArchived = (section ?? d.folderId) == 1
            Self.applyDialogState(d, to: &chat)
            chatCache[peer.key] = chat
            batch.rows.append(DialogRow(chat: chat, muteUntil: d.notifySettings.muteUntil ?? 0))
        }
        if batch.next?.offsetPeer?.key == previous?.offsetPeer?.key { batch.next = nil }
        return batch
    }
}
