import Combine
import Foundation
import SwiftUI
import Synchronization
import UIKit
import WharfTelegram

/// What a Telegram folder row or file is. Folder kinds come from the service;
/// file kinds are inferred from the generated name or extension.
enum TelegramRowKind: Hashable {
    case saved, chat, bot, group, forum, channel, archived, topic, file

    var symbol: String {
        switch self {
        case .saved: "bookmark"
        case .chat: "person"
        case .bot: "cpu"
        case .group, .forum: "person.2"
        case .channel: "megaphone"
        case .archived: "archivebox"
        case .topic: "number"
        case .file: "doc"
        }
    }

    var label: String {
        switch self {
        case .saved: String(localized: "Only you")
        case .chat: String(localized: "Chat")
        case .bot: String(localized: "Bot")
        case .group: String(localized: "Group")
        case .forum: String(localized: "Group · Topics")
        case .channel: String(localized: "Channel")
        case .archived: String(localized: "Archived")
        case .topic: String(localized: "Topic")
        case .file: String(localized: "File")
        }
    }
}

struct TelegramRow: Identifiable, Hashable {
    var item: EngineItem
    var kind: TelegramRowKind
    var readOnly = false
    var protected = false
    var id: String { item.path }
}

/// Where the next page comes from. Opaque to views.
enum TelegramCursor: Hashable {
    case directory(TelegramChatListCursor)
    case topics(TelegramPageCursor)
    case media(String)
}

struct TelegramPageResult {
    var rows: [TelegramRow]
    var next: TelegramCursor?
}

/// The folder a Telegram path names. Paths are the adapter's opaque route
/// components; "archived" is the UI-only Archived folder at the root.
enum TelegramScope: Hashable {
    case root, archived, topics(TelegramFolder), chat(TelegramFolder)

    static let archivedPath = "archived"

    init(path: String) throws {
        if path.isEmpty { self = .root; return }
        if path == Self.archivedPath { self = .archived; return }
        guard let route = try TelegramRoute.decode(path), let folder = route.folder, route.media == nil else {
            throw EngineFailure(code: "notfound", message: "", data: nil)
        }
        self = route.topics ? .topics(folder) : .chat(folder)
    }

    var isChat: Bool { if case .chat = self { return true }; return false }
    var isTopic: Bool { if case .chat(let folder) = self { return folder.topicID != nil }; return false }
    var folder: TelegramFolder? {
        switch self {
        case .chat(let folder), .topics(let folder): folder
        default: nil
        }
    }
}

/// Media kinds for symbols, badges and VoiceOver. Generated names start with
/// Camo's kind word, so they are recognised before the extension.
enum TelegramMediaKind: Equatable {
    case photo, video, animation, videoMessage, voice, audio, pdf, archive, document

    static func infer(_ name: String) -> TelegramMediaKind {
        if name.hasPrefix("Video Message ") { return .videoMessage }
        if name.hasPrefix("Voice Message ") { return .voice }
        if name.hasPrefix("Animation ") { return .animation }
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "gif" { return .animation }
        if ext == "pdf" { return .pdf }
        if ["zip", "rar", "7z", "gz", "tar", "tgz", "bz2", "xz"].contains(ext) { return .archive }
        switch ViewerRouter.route(for: name) {
        case .image: return .photo
        case .video: return .video
        case .audio: return .audio
        default: return .document
        }
    }

    var hasThumbnail: Bool { [.photo, .video, .animation, .videoMessage].contains(self) }

    var symbol: String {
        switch self {
        case .photo: "photo"
        case .video, .animation, .videoMessage: "film"
        case .voice: "waveform"
        case .audio: "music.note"
        case .pdf: "doc.richtext"
        case .archive: "doc.zipper"
        case .document: "doc"
        }
    }

    var label: String {
        switch self {
        case .photo: String(localized: "Photo")
        case .video: String(localized: "Video")
        case .animation: String(localized: "Animation")
        case .videoMessage: String(localized: "Video Message")
        case .voice: String(localized: "Voice Message")
        case .audio: String(localized: "Audio")
        case .pdf, .archive, .document: String(localized: "File")
        }
    }
}

/// A mapped, user-safe Telegram failure. Never carries service text.
struct TelegramProblem: Error, Equatable {
    enum Kind: Equatable {
        case signIn, notConfigured, wait(until: Date), offline, timeout, unavailable, protected, readOnly, tooLarge, unconfirmed, partialSend, other
        case accountNotVerified, preparationFailed
    }
    var kind: Kind

    static func from(_ error: Error, now: Date = Date()) -> TelegramProblem {
        if let problem = error as? TelegramProblem { return problem }
        if let telegram = error as? TelegramError {
            switch telegram {
            case .notSignedIn: return .init(kind: .signIn)
            case .notConfigured, .invalidCredentials: return .init(kind: .notConfigured)
            case .floodWait(let seconds): return .init(kind: .wait(until: now.addingTimeInterval(TimeInterval(max(1, seconds)))))
            case .network: return .init(kind: .offline)
            case .timeout: return .init(kind: .timeout)
            case .mediaUnavailable: return .init(kind: .unavailable)
            case .protectedContent: return .init(kind: .protected)
            case .sendMediaForbidden: return .init(kind: .readOnly)
            case .fileTooLarge: return .init(kind: .tooLarge)
            case .sendUnconfirmed: return .init(kind: .unconfirmed)
            default: return .init(kind: .other)
            }
        }
        let failure = error as? EngineFailure
        switch failure?.code ?? "other" {
        case "auth": return .init(kind: .signIn)
        case "telegram-not-configured": return .init(kind: .notConfigured)
        case "flood-wait":
            // The adapter keeps the service's wait in its mapped message.
            let digits = (failure?.message ?? "").split(whereSeparator: { !$0.isNumber }).first.flatMap { Int($0) }
            guard let digits else { return .init(kind: .other) }
            return .init(kind: .wait(until: now.addingTimeInterval(TimeInterval(max(1, digits)))))
        case "offline": return .init(kind: .offline)
        case "timeout": return .init(kind: .timeout)
        case "notfound": return .init(kind: .unavailable)
        case "protected": return .init(kind: .protected)
        case "denied": return .init(kind: .readOnly)
        case "too-large": return .init(kind: .tooLarge)
        case "send-account-unverified": return .init(kind: .accountNotVerified)
        case "send-preparation-failed": return .init(kind: .preparationFailed)
        case "send-unconfirmed": return .init(kind: .unconfirmed)
        case "send-partial": return .init(kind: .partialSend)
        default: return .init(kind: .other)
        }
    }

    var title: String {
        switch kind {
        case .signIn: String(localized: "Sign In Again")
        case .wait: String(localized: "Please Wait")
        case .offline: String(localized: "You're Offline")
        case .timeout: String(localized: "Connection Timed Out")
        case .unavailable: String(localized: "File Unavailable")
        case .protected: String(localized: "Can't Copy This File")
        case .readOnly: String(localized: "Read Only")
        case .tooLarge: String(localized: "File Is Too Large")
        case .accountNotVerified, .preparationFailed: String(localized: "Not Sent")
        case .unconfirmed: String(localized: "Couldn’t Confirm Send")
        case .partialSend: String(localized: "Couldn’t Start All Sends")
        case .notConfigured, .other: String(localized: "Couldn't Load Files")
        }
    }

    func message(now: Date = Date()) -> String {
        switch kind {
        case .signIn: String(localized: "Your Telegram session is no longer active. Sign in to reconnect.")
        case .wait(let until): String(localized: "Telegram is limiting requests. Try again in \(TelegramText.countdown(until.timeIntervalSince(now))).")
        case .offline: String(localized: "Connect to a network, then try again.")
        case .timeout: String(localized: "Telegram didn't respond. Try again.")
        case .unavailable: String(localized: "This file is no longer available to your account.")
        case .protected: String(localized: "Telegram doesn't allow this file to be copied from this chat.")
        case .readOnly: String(localized: "You don't have permission to send files to this chat.")
        case .tooLarge: String(localized: "This file is larger than Telegram allows for this account.")
        case .accountNotVerified: String(localized: "Wharf couldn’t verify the Telegram account. Check the account and chat, then share the file again.")
        case .preparationFailed: String(localized: "Wharf couldn’t prepare this file to send. Check the file and share it again.")
        case .unconfirmed: String(localized: "The file may already be in the chat. Check the chat before sending it again.")
        case .partialSend: String(localized: "Some files may already be sending. Check Transfers and the chat before sending them again.")
        case .notConfigured: String(localized: "Telegram isn't set up in this build.")
        case .other: String(localized: "Try again. If this keeps happening, reconnect to Telegram.")
        }
    }

    var symbol: String {
        switch kind {
        case .signIn: "person.crop.circle.badge.exclamationmark"
        case .wait: "hourglass"
        case .offline: "wifi.slash"
        case .readOnly: "lock"
        default: "exclamationmark.triangle"
        }
    }

    /// With a retry control, the button alone owns the moving time.
    var retryMessage: String {
        waitUntil == nil ? message() : String(localized: "Telegram is limiting requests.")
    }

    var waitUntil: Date? { if case .wait(let until) = kind { return until }; return nil }
}

enum TelegramText {
    /// "2:30", or "1:02:30" past an hour; from the service's value only.
    static func countdown(_ seconds: TimeInterval) -> String {
        let value = max(0, seconds.rounded(.up))
        return Duration.seconds(value).formatted(.time(pattern: value >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    /// "26 Nov" this year, "26 Nov 2025" otherwise.
    static func shortDate(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return date.formatted(.dateTime.day().month(.abbreviated))
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }

    static func date(_ item: EngineItem) -> Date? {
        item.modTime.flatMap { ISO8601DateFormatter().date(from: $0) }
    }

    /// "+81 •• •••• ••12": keeps the country code and last two digits.
    static func maskedPhone(_ phone: String?) -> String? {
        guard let phone else { return nil }
        let digits = phone.filter(\.isNumber)
        guard digits.count > 4 else { return nil }
        let code = CountryCodes.match(digits)?.dialCode ?? String(digits.prefix(1))
        let rest = digits.dropFirst(code.count)
        let hidden = String(repeating: "•", count: max(0, rest.count - 2))
        var grouped = ""
        for (index, character) in (hidden + rest.suffix(2)).enumerated() {
            if index > 0 && index % 4 == 2 { grouped.append(" ") }
            grouped.append(character)
        }
        return "+\(code) \(grouped)"
    }
}

/// Root ordering: Saved Messages first and Archived last whatever the sort.
enum TelegramOrdering {
    static func root(_ rows: [TelegramRow], byName: Bool) -> [TelegramRow] {
        let saved = rows.filter { $0.kind == .saved }
        let archived = rows.filter { $0.kind == .archived }
        var middle = rows.filter { $0.kind != .saved && $0.kind != .archived }
        if byName { middle.sort { $0.item.name.localizedStandardCompare($1.item.name) == .orderedAscending } }
        return saved + middle + archived
    }
}

extension TelegramMusicBinding {
    var artworkKey: String { "\(session.generation):\(token.uuidString)" }
}

struct TelegramMusicCoverID: Hashable {
    let session: TelegramBrowseSession
    let handle: String
    let artworkKey: String
}

/// In-memory Telegram state the UI derives. Everything is per connection and
/// is dropped on sign-out; nothing here is persisted.
@MainActor
final class TelegramCache {
    // A paused player has no media clock ticks. Recheck external display
    // permissions synchronously after the new cache values are visible.
    let permissionsChanged = PassthroughSubject<Void, Never>()
    /// Connections being signed out: no new operation may start.
    var closing: Set<UUID> = [] {
        didSet {
            for id in closing.subtracting(oldValue) { musicAuthorizationEnded?(id) }
            permissionsChanged.send()
        }
    }
    var revoked: Set<UUID> = [] {
        didSet {
            for id in revoked.subtracting(oldValue) where !closing.contains(id) { musicAuthorizationEnded?(id) }
            permissionsChanged.send()
        }
    }
    // Drop the persistent generation and active lease synchronously, even
    // before the first suspension in sign-out or a same-account reconnect.
    var musicAuthorizationEnded: ((UUID) -> Void)?
    var revocationObserver: AnyCancellable?
    var restrictionObserver: AnyCancellable?
    var titles: [String: String] = [:]
    var chats: [String: TelegramChat] = [:] { didSet { permissionsChanged.send() } }
    var thumbnails: [UUID: [String: UIImage]] = [:]
    var musicCovers: [TelegramMusicCoverID: (binding: TelegramMusicBinding, path: String, image: UIImage)] = [:]
    var loadingMusicCovers: [TelegramMusicCoverID: (gate: AsyncLimiter, waiting: Int)] = [:]
    private var musicObserver: AnyCancellable?

    init() {
        musicObserver = NotificationCenter.default.publisher(for: TelegramAudioRendition.invalidated)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.musicCovers = self.musicCovers.filter { $0.value.binding.isCurrent() }
                    self.failedMusicCovers = self.failedMusicCovers.filter { $0.value.isCurrent() }
                }
            }
    }
    /// Failures have no image data. Keep them for this browse session/revision
    /// so an expired or corrupt cover does not hammer the transport on scroll.
    var failedMusicCovers: [TelegramMusicCoverID: TelegramMusicBinding] = [:]
    var musicImageGeneration = UUID()
    static let musicCoverSlots = AsyncLimiter(2)
    var imageGeneration = UUID()
    /// What listings showed of each chat's files, keyed like `chats`.
    var observations: [String: TelegramFileObservation] = [:]
    /// Whether topics accept files, as their listings reported.
    var topicWritable: [String: Bool] = [:]
    /// The archive's chat count, when Telegram reported it.
    var archivedTotals: [UUID: Int] = [:]
    /// Each account's chat folders as last loaded (build 5 §2). The disk
    /// copy (TelegramFolderStore) fills this on the next launch.
    private var folders: [UUID: TelegramFolderStore.Snapshot] = [:]
    // Stamp transport notifications before the hop to the main actor. A
    // same-account relink may already have completed when the task runs.
    private nonisolated let browseGenerations = Mutex([UUID: UInt64]())
    private var directories: [UUID: (session: TelegramBrowseSession, requests: TelegramDirectoryRequests)] = [:]

    func directory(_ session: TelegramBrowseSession) -> TelegramDirectoryRequests {
        let id = session.connection
        if let current = directories[id], current.session == session { return current.requests }
        let requests = TelegramDirectoryRequests()
        guard browseSession(id, account: session.account) == session else { requests.invalidate(); return requests }
        directories[id]?.requests.invalidate()
        directories[id] = (session, requests)
        return requests
    }

    func browseSession(_ id: UUID, account: String) -> TelegramBrowseSession? {
        guard !closing.contains(id), !revoked.contains(id) else { return nil }
        return sessionStamp(id, account: account)
    }

    nonisolated func sessionStamp(_ id: UUID, account: String) -> TelegramBrowseSession {
        let generation = browseGenerations.withLock { $0[id] ?? 0 }
        return TelegramBrowseSession(connection: id, account: account, generation: generation)
    }

    func hasFolderDefinitions(_ session: TelegramBrowseSession) -> Bool {
        _ = cachedFolders(session)
        return folders[session.connection]?.account == session.account
    }

    func cachedFolders(_ session: TelegramBrowseSession) -> [TelegramDialogFilter] {
        let id = session.connection
        guard browseSession(id, account: session.account) == session else { return [] }
        if let cached = folders[id], cached.account == session.account { return cached.folders }
        guard let stored = TelegramFolderStore.load(id, account: session.account) else { return [] }
        folders[id] = .init(account: session.account, folders: stored)
        return stored
    }

    /// `nil` means the refresh failed: do not serve its previous snapshot on
    /// the next visit or process launch. Keep the preference for a later retry.
    func updateFolders(_ fresh: [TelegramDialogFilter]?, session: TelegramBrowseSession) {
        let id = session.connection
        guard browseSession(id, account: session.account) == session else { return }
        guard let fresh else {
            folders[id] = nil
            TelegramFolderStore.remove(id)
            return
        }
        let snapshot = TelegramFolderStore.Snapshot(account: session.account, folders: fresh)
        if folders[id] != snapshot {
            folders[id] = snapshot
            TelegramFolderStore.save(fresh, connection: id, account: session.account)
        }
    }

    func invalidateBrowseSession(_ id: UUID) {
        directories.removeValue(forKey: id)?.requests.invalidate()
        browseGenerations.withLock { $0[id, default: 0] &+= 1 }
        if !closing.contains(id) { musicAuthorizationEnded?(id) }
        NotificationCenter.default.post(name: .wharfTelegramSessionChanged, object: id)
    }

    func invalidateFolderSession(_ id: UUID) {
        folders[id] = nil
        musicCovers = musicCovers.filter { $0.key.session.connection != id }
        failedMusicCovers = failedMusicCovers.filter { $0.key.session.connection != id }
        invalidateBrowseSession(id)
        TelegramFolderStore.remove(id)
    }
    /// Chats and topics listed this session, in list order, for Save to
    /// Wharf: title, kind and posting right only. Saved to the App Group.
    var shareDestinations: [UUID: [TelegramDestination]] = [:]

    func noteShareDestinations(_ id: UUID, _ destinations: [TelegramDestination]) {
        var list = shareDestinations[id] ?? []
        for destination in destinations {
            if let index = list.firstIndex(where: { $0.path == destination.path }) { list[index] = destination }
            else { list.append(destination) }
        }
        shareDestinations[id] = list
    }

    static func key(_ id: UUID, _ value: String) -> String { id.uuidString + "|" + value }
    static func peerKey(_ peer: TelegramPeer) -> String { "\(peer.kind.rawValue):\(peer.id)" }

    func forget(_ id: UUID) {
        ChatIconCache.remove(connection: id)
        imageGeneration = UUID()
        let prefix = id.uuidString + "|"
        titles = titles.filter { !$0.key.hasPrefix(prefix) }
        chats = chats.filter { !$0.key.hasPrefix(prefix) }
        observations = observations.filter { !$0.key.hasPrefix(prefix) }
        topicWritable = topicWritable.filter { !$0.key.hasPrefix(prefix) }
        thumbnails[id] = nil
        archivedTotals[id] = nil
        shareDestinations[id] = nil
        invalidateFolderSession(id)
        UserDefaults.standard.removeObject(forKey: TelegramFolderTabs.key(id))
    }

    /// Settings → Clear Thumbnails also clears Telegram artwork.
    func clearImages() {
        imageGeneration = UUID()
        thumbnails = [:]
        musicCovers = [:]
        failedMusicCovers = [:]
        musicImageGeneration = UUID()
        NotificationCenter.default.post(name: .wharfTelegramImagesCleared, object: nil)
    }
}

extension AppModel {
    func isTelegram(_ location: LocationRef) -> Bool { telegramConnectionID(location) != nil }

    func telegramConnectionID(_ location: LocationRef) -> UUID? {
        guard case .connection(let id) = location, connections.first(where: { $0.id == id })?.service == .telegram else { return nil }
        return id
    }

    func telegramService(_ id: UUID) async throws -> TelegramService {
        guard !telegramCache.closing.contains(id) else { throw TelegramError.notSignedIn }
        #if DEBUG
        // The sample account has no session; its invented chats never reach Telegram.
        if TelegramSamples.isSample(id) { throw TelegramError.notSignedIn }
        #endif
        return try await TelegramProviderRegistry.shared.service(for: id)
    }

    /// One page of a Telegram folder. Chat media goes through the engine
    /// adapter so viewers can resolve the same names; chat lists come from the
    /// service because rows need kind and posting rights.
    func telegramPage(location: LocationRef, path: String, query: String, cursor: TelegramCursor?,
                      folder: TelegramDialogFilter? = nil, refresh: Bool = false, retry: Bool = false,
                      isCurrent: @escaping @MainActor () -> Bool = { true }) async throws -> TelegramPageResult {
        guard let session = telegramBrowseSession(location) else { throw TelegramError.notSignedIn }
        do {
            return try await telegramPage(session: session, location: location, path: path, query: query, cursor: cursor,
                                          folder: folder, refresh: refresh, retry: retry, isCurrent: isCurrent)
        } catch {
            retireTelegramDirectoryOnAuthFailure(error, session: session)
            throw error
        }
    }

    /// A stream, document or transfer can lose authorization without a folder
    /// view or playlist entry open. Match the exact service and generation.
    func observeTelegramRevocations() {
        let cache = telegramCache
        cache.restrictionObserver = NotificationCenter.default.publisher(for: TelegramService.ContentRestriction.notification)
            .sink { @Sendable [weak self, weak cache] event in
                guard let loss = event.object as? TelegramService.ContentRestriction,
                      let session = cache?.sessionStamp(loss.connection, account: String(loss.owner)) else { return }
                Task { @MainActor [weak self] in
                    let peer = TelegramPeer(kind: loss.peerKind, id: loss.peerID)
                    await self?.confirmTelegramRestriction(session, peer: peer, messageID: loss.messageID) {
                        let registry = TelegramProviderRegistry.shared
                        let key = loss.connection.uuidString
                        guard await !registry.isClosing(key) else { return false }
                        return await registry.service(connectionID: key).isCurrent(loss)
                    }
                }
            }
        cache.revocationObserver = NotificationCenter.default.publisher(for: TelegramService.Revocation.notification)
            .sink { @Sendable [weak self] event in
                guard let loss = event.object as? TelegramService.Revocation else { return }
                Task { @MainActor [weak self] in
                    await self?.confirmTelegramRevocation(connection: loss.connection, owner: loss.owner) {
                        await TelegramProviderRegistry.shared.stillRevoked(loss)
                    }
                }
            }
    }

    func confirmTelegramRestriction(_ session: TelegramBrowseSession, peer: TelegramPeer, messageID: Int32?,
                                    currentLogin: @MainActor () async -> Bool) async {
        let id = session.connection
        guard session.ownerID != nil, telegramBrowseSession(.connection(id)) == session,
              await currentLogin(), telegramBrowseSession(.connection(id)) == session else { return }
        if let messageID {
            revokeTelegramMessage(id, media: TelegramMediaID(folder: TelegramFolder(peer: peer), messageID: messageID))
        } else {
            revokeTelegramMusic(id, peer: peer)
        }
    }

    func confirmTelegramRevocation(connection id: UUID, owner: Int64, stillRevoked: @MainActor () async -> Bool) async {
        let original = telegramBrowseSession(.connection(id))
        guard await stillRevoked(), !telegramCache.closing.contains(id),
              connections.contains(where: { $0.id == id && $0.service == .telegram && $0.user == String(owner) }) else { return }
        // The directory error might have masked this login while the callback
        // was in flight. Do not lose the purge, or retire a new generation.
        if let current = telegramBrowseSession(.connection(id)) {
            guard current == original else { return }
            retireTelegramDirectoryOnAuthFailure(TelegramError.notSignedIn, session: current)
        }
        guard telegramCache.revoked.contains(id) else { return }
        localPlaylists.retireTelegram(id)
    }

    /// A missing local session alone can reflect unavailable device storage.
    /// Mask the failed generation; only a confirmed revocation purges entries.
    func retireTelegramDirectoryOnAuthFailure(_ error: Error, session: TelegramBrowseSession) {
        let id = session.connection
        guard TelegramProblem.from(error).kind == .signIn, telegramBrowseSession(.connection(id)) == session else { return }
        telegramCache.revoked.insert(id)
        telegramCache.forget(id)
        publishSharedPlaces()
        NotificationCenter.default.post(name: .wharfTelegramSignedOut, object: id)
    }

    private func telegramPage(session: TelegramBrowseSession, location: LocationRef, path: String, query: String, cursor: TelegramCursor?,
                              folder: TelegramDialogFilter?, refresh: Bool, retry: Bool,
                              isCurrent: @escaping @MainActor () -> Bool) async throws -> TelegramPageResult {
        let id = session.connection
        let scope = try TelegramScope(path: path)
        #if DEBUG
        if TelegramSamples.isSample(id) {
            if scope == .root, let folder {
                return TelegramPageResult(rows: try folder.order(TelegramSamples.chats).map { try chatRow($0, connection: id) }, next: nil)
            }
            let sample = try samplePage(id, scope: scope, query: query)
            return scope == .root ? try TelegramSamples.directoryPage(sample, after: cursor) : sample
        }
        #endif
        if offline, scope != .root && scope != .archived { throw TelegramError.network }
        let service = try await telegramFolderService(session)
        switch scope {
        case .root, .archived:
            guard let owner = session.ownerID else { throw TelegramError.notSignedIn }
            let section: TelegramChatListScope = scope == .archived ? .archived : folder.map(TelegramChatListScope.folder) ?? .main
            var after: TelegramChatListCursor?
            if case .directory(let value) = cursor { after = value }
            let request = TelegramDirectoryRequests.Page(scope: section, after: after, refresh: refresh)
            let requests = telegramCache.directory(session)
            if after == nil, !refresh, !retry, requests.wait != nil || offline,
               let known = await service.cachedChatList(section, expectedAccountID: owner) {
                try await checkTelegramFolderAccount(service, session: session)
                guard isCurrent() else { throw CancellationError() }
                return try directoryRows(known, section: section, connection: id, restoring: true)
            }
            let page = try await requests.page(request, retry: retry, isCurrent: isCurrent) { [self] in
                try checkTelegramBrowseSession(session)
                if offline { throw TelegramError.network }
                let fresh = try await service.chatList(section, after: request.after, refresh: refresh, expectedAccountID: owner)
                try await checkTelegramFolderAccount(service, session: session)
                return fresh
            }
            try await checkTelegramFolderAccount(service, session: session)
            let result = try directoryRows(page, section: section, connection: id)
            noteShareDestinations(id, rows: result.rows)
            return result
        case .topics(let folder):
            let chat = try await telegramChat(id, folder: folder)
            var after: TelegramPageCursor?
            if case .topics(let value) = cursor { after = value }
            let page = try await service.topics(in: folder.peer, after: after)
            try checkTelegramBrowseSession(session)
            let rows = try page.items.map { topic in
                let path = try TelegramRoute.folder(topic.folder).appending(to: "")
                telegramCache.titles[TelegramCache.key(id, path)] = topic.title
                telegramCache.topicWritable[TelegramCache.key(id, path)] = chat.canSendMedia && !topic.isClosed
                return TelegramRow(item: EngineItem(name: topic.title, path: path, isDir: true, size: 0, hasSize: false),
                                   kind: .topic, readOnly: !chat.canSendMedia || topic.isClosed, protected: chat.isProtected)
            }
            noteShareDestinations(id, rows: rows, parent: path)
            return TelegramPageResult(rows: rows, next: page.next.map(TelegramCursor.topics))
        case .chat(let folder):
            let chat = try await telegramChat(id, folder: folder)
            try checkTelegramBrowseSession(session)
            var request = EngineRequest(op: "list", spec: try spec(for: location, directory: path), path: "", telegramBrowseSession: session)
            if case .media(let value) = cursor { request.cursor = value }
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            request.search = trimmed.isEmpty ? nil : trimmed
            request.limit = 100
            let data = try await EngineClient.call(request).data
            try await checkTelegramFolderAccount(service, session: session)
            let rows = (data?.items ?? []).filter { !$0.isDir }.map {
                TelegramRow(item: $0, kind: .file, readOnly: true, protected: chat.isProtected)
            }
            return TelegramPageResult(rows: rows, next: data?.nextCursor.map(TelegramCursor.media))
        }
    }

    /// Archive is a destination, not another page of All Chats.
    private func directoryRows(_ page: TelegramChatListSnapshot, section: TelegramChatListScope, connection id: UUID,
                               restoring: Bool = false) throws -> TelegramPageResult {
        var rows = try page.items.map { chat in
            let known = restoring ? telegramCache.chats[TelegramCache.key(id, TelegramCache.peerKey(chat.peer))] : nil
            return try chatRow(known ?? chat, connection: id)
        }
        if section == .main {
            rows.append(TelegramRow(item: EngineItem(name: String(localized: "Archived"), path: TelegramScope.archivedPath,
                                                     isDir: true, size: 0, hasSize: false), kind: .archived))
        } else if section == .archived, let total = page.total { telegramCache.archivedTotals[id] = total }
        return TelegramPageResult(rows: rows, next: page.next.map(TelegramCursor.directory))
    }

    func telegramDirectoryWait(_ location: LocationRef) -> TelegramProblem? {
        guard let session = telegramBrowseSession(location) else { return nil }
        return telegramCache.directory(session).wait
    }

    /// Existing rows stay usable, including while the server has asked us to wait.
    func telegramKnownPage(_ location: LocationRef, section: TelegramChatListScope) -> TelegramPageResult? {
        guard let session = telegramBrowseSession(location),
              let page = telegramCache.directory(session).snapshots[section] else { return nil }
        return try? directoryRows(page, section: section, connection: session.connection, restoring: true)
    }

    #if DEBUG
    /// A sample chat file's bytes (WHARF_SAMPLE_TELEGRAM=media), so opening
    /// or sharing it never asks Telegram; nil for every other file.
    func telegramSampleData(_ file: FileRef) -> Data? {
        guard let id = telegramConnectionID(file.location) else { return nil }
        return TelegramSamples.data(connection: id, path: file.openPath)
    }

    private func samplePage(_ id: UUID, scope: TelegramScope, query: String) throws -> TelegramPageResult {
        switch scope {
        case .root:
            let page = TelegramChatListSnapshot(items: TelegramSamples.chats.filter { !$0.isArchived }, next: nil, total: nil)
            let result = try directoryRows(page, section: .main, connection: id)
            telegramCache.archivedTotals[id] = TelegramSamples.archived.count
            for (peer, observation) in TelegramSamples.observations() {
                telegramCache.observations[TelegramCache.key(id, TelegramCache.peerKey(peer))] = observation
            }
            return result
        case .archived:
            telegramCache.archivedTotals[id] = TelegramSamples.archived.count
            return TelegramPageResult(rows: try TelegramSamples.archived.map { try chatRow($0, connection: id) }, next: nil)
        case .chat(let folder):
            return TelegramPageResult(rows: try TelegramSamples.mediaRows(in: folder, query: query) ?? [], next: nil)
        default:
            return TelegramPageResult(rows: [], next: nil)
        }
    }
    #endif

    // MARK: Chat folders (build 5 §2). Read-only: Wharf never edits them.

    func telegramBrowseSession(_ location: LocationRef) -> TelegramBrowseSession? {
        guard let id = telegramConnectionID(location),
              let account = connections.first(where: { $0.id == id })?.user else { return nil }
        return telegramCache.browseSession(id, account: account)
    }

    func telegramHasFolderDefinitions(_ session: TelegramBrowseSession) -> Bool {
        telegramCache.hasFolderDefinitions(session)
    }

    /// The account's last successful snapshot, never an unowned legacy cache.
    func telegramCachedFolders(_ location: LocationRef) -> [TelegramDialogFilter] {
        guard let session = telegramBrowseSession(location) else { return [] }
        #if DEBUG
        if TelegramSamples.isSample(session.connection) { return TelegramSamples.folders }
        #endif
        return telegramCache.cachedFolders(session)
    }

    /// Rules are a separate RPC. A transient failure must not hide known tabs
    /// or invalidate a successful list, and a wait applies to both requests.
    func refreshTelegramFolders(_ location: LocationRef, refresh: Bool, retry: Bool) async throws -> [TelegramDialogFilter] {
        guard let session = telegramBrowseSession(location) else { throw TelegramError.notSignedIn }
        #if DEBUG
        if TelegramSamples.isSample(session.connection) { return TelegramSamples.folders }
        #endif
        guard let owner = session.ownerID else { throw TelegramError.notSignedIn }
        let requests = telegramCache.directory(session)
        let fresh: [TelegramDialogFilter]
        do {
            fresh = try await requests.folders(refresh: refresh, retry: retry) { [self] in
                try checkTelegramBrowseSession(session)
                if offline { throw TelegramError.network }
                let service = try await telegramFolderService(session)
                let rules = try await service.chatFolders(expectedAccountID: owner)
                try await checkTelegramFolderAccount(service, session: session)
                return rules
            }
        } catch {
            retireTelegramDirectoryOnAuthFailure(error, session: session)
            throw error
        }
        try checkTelegramBrowseSession(session)
        telegramCache.updateFolders(fresh, session: session)
        return fresh
    }

    private func checkTelegramBrowseSession(_ session: TelegramBrowseSession) throws {
        try Task.checkCancellation()
        guard telegramBrowseSession(.connection(session.connection)) == session else { throw CancellationError() }
    }

    private func telegramFolderService(_ session: TelegramBrowseSession) async throws -> TelegramService {
        let service = try await telegramService(session.connection)
        try await checkTelegramFolderAccount(service, session: session)
        return service
    }

    /// Sign-in can change the Keychain session before the connection record is
    /// saved. Do not fetch or publish folders for that mismatched identity.
    private func checkTelegramFolderAccount(_ service: TelegramService, session: TelegramBrowseSession) async throws {
        let state = await service.authorizationState()
        try checkTelegramBrowseSession(session)
        guard case .signedIn(let account) = state, String(account.userID) == session.account else {
            throw TelegramError.notSignedIn
        }
    }

    /// Records listed chats or topics for Save to Wharf and refreshes its snapshot.
    func noteShareDestinations(_ id: UUID, rows: [TelegramRow], parent: String? = nil) {
        let destinations: [TelegramDestination] = rows.compactMap { row in
            let kind: TelegramDestination.Kind
            switch row.kind {
            case .saved: kind = .saved
            case .chat: kind = .chat
            case .bot: kind = .bot
            case .group: kind = .group
            case .forum: kind = .forum
            case .channel: kind = .channel
            case .topic: kind = .topic
            case .archived, .file: return nil
            }
            // A forum receives files in its topics; its own row only opens them.
            return TelegramDestination(path: row.item.path, title: row.item.name, kind: kind, canSend: kind == .forum ? nil : !row.readOnly, parent: parent)
        }
        guard !destinations.isEmpty else { return }
        telegramCache.noteShareDestinations(id, destinations)
        publishSharedPlaces()
    }

    /// Only a positive protection change revokes a peer's exported snapshots.
    /// Offline, missing chat metadata and read-only posting rights do not.
    func rememberTelegramChat(_ chat: TelegramChat, connection id: UUID) {
        let key = TelegramCache.key(id, TelegramCache.peerKey(chat.peer))
        let previous = telegramCache.chats[key]
        telegramCache.chats[key] = chat
        if chat.protectionKnown, chat.isProtected, previous?.protectionKnown != true || previous?.isProtected != true {
            revokeTelegramMusic(id, peer: chat.peer)
        }
    }

    private func chatRow(_ chat: TelegramChat, connection id: UUID) throws -> TelegramRow {
        let kind: TelegramRowKind = switch chat.kind {
        case .savedMessages: .saved
        case .user: .chat
        case .bot: .bot
        case .group, .supergroup: chat.isForum ? .forum : .group
        case .channel: .channel
        }
        let path = try TelegramRoute.folder(TelegramFolder(peer: chat.peer), topics: chat.isForum).appending(to: "")
        let title: String = if !chat.title.isEmpty { chat.title } else {
            switch kind {
            case .channel: String(localized: "Channel")
            case .group, .forum: String(localized: "Group")
            default: String(localized: "Chat")
            }
        }
        telegramCache.titles[TelegramCache.key(id, path)] = title
        let key = TelegramCache.key(id, TelegramCache.peerKey(chat.peer))
        let previous = telegramCache.chats[key]
        rememberTelegramChat(chat, connection: id)
        if previous?.canSendMedia != chat.canSendMedia || previous?.isProtected != chat.isProtected {
            telegramCache.observations[key] = nil
        }
        // New messages since the observation may hold newer or more files.
        if let seen = telegramCache.observations[key], seen.stamp != chat.lastMessageDate {
            telegramCache.observations[key] = nil
        }
        return TelegramRow(
            item: EngineItem(name: title, path: path, isDir: true, size: 0, hasSize: false,
                             modTime: chat.lastMessageDate.map { ISO8601DateFormatter().string(from: $0) }),
            kind: kind, readOnly: !chat.canSendMedia, protected: chat.isProtected)
    }

    /// The chat's current rights and protection. Refreshed once per folder
    /// open; protection is never assumed absent when the chat is unknown.
    func telegramChat(_ id: UUID, folder: TelegramFolder, refresh: Bool = true) async throws -> TelegramChat {
        guard let session = telegramBrowseSession(.connection(id)) else { throw TelegramError.notSignedIn }
        let key = TelegramCache.key(id, TelegramCache.peerKey(folder.peer))
        if !refresh, let cached = telegramCache.chats[key] { return cached }
        do {
            guard let owner = session.ownerID else { throw TelegramError.notSignedIn }
            let service = try await telegramFolderService(session)
            let chat = try await service.chat(folder.peer, expectedAccountID: owner)
            try await checkTelegramFolderAccount(service, session: session)
            let previous = telegramCache.chats[key]
            if previous?.canSendMedia != chat.canSendMedia || previous?.isProtected != chat.isProtected || previous?.lastMessageDate != chat.lastMessageDate {
                telegramCache.observations[key] = nil
            }
            rememberTelegramChat(chat, connection: id)
            return chat
        } catch {
            try checkTelegramBrowseSession(session)
            retireTelegramDirectoryOnAuthFailure(error, session: session)
            objectWillChange.send()
            telegramCache.observations[key] = nil
            throw error
        }
    }

    func telegramCachedChat(_ location: LocationRef, path: String) -> TelegramChat? {
        guard let id = telegramConnectionID(location), let folder = (try? TelegramScope(path: path))?.folder else { return nil }
        return telegramCache.chats[TelegramCache.key(id, TelegramCache.peerKey(folder.peer))]
    }

    /// Current posting permission when a chat or topic listing reported it.
    /// A topic's Closed flag can forbid sending even when its group allows it.
    func telegramCanSendMedia(_ location: LocationRef, path: String) -> Bool? {
        guard let id = telegramConnectionID(location), let folder = (try? TelegramScope(path: path))?.folder else { return nil }
        if folder.topicID != nil { return telegramCache.topicWritable[TelegramCache.key(id, path)] }
        return telegramCachedChat(location, path: path)?.canSendMedia
    }

    func telegramTitle(location: LocationRef, path: String) -> String {
        if path.isEmpty { return title(for: location) }
        if path == TelegramScope.archivedPath { return String(localized: "Archived") }
        guard let id = telegramConnectionID(location) else { return String(localized: "Chat") }
        if let title = telegramCache.titles[TelegramCache.key(id, path)] { return title }
        if let chat = telegramCachedChat(location, path: path), !chat.title.isEmpty { return chat.title }
        return (try? TelegramScope(path: path)).map { $0.isTopic ? String(localized: "Topic") : String(localized: "Chat") } ?? String(localized: "Chat")
    }

    /// "Group › Topic" for topics, so repeated topic titles stay distinct.
    func telegramDestinationSummary(location: LocationRef, path: String) -> String {
        let title = telegramTitle(location: location, path: path)
        guard let folder = (try? TelegramScope(path: path))?.folder, folder.topicID != nil,
              let chat = telegramCachedChat(location, path: path), !chat.title.isEmpty else { return title }
        return "\(chat.title) › \(title)"
    }

    /// A chat row's verified file count and newest-file date. Topics and the
    /// whole forum aren't observed; only a plain chat's own listing is.
    func telegramObservation(_ location: LocationRef, path: String) -> TelegramFileObservation? {
        guard let id = telegramConnectionID(location), let scope = try? TelegramScope(path: path),
              case .chat(let folder) = scope, folder.topicID == nil else { return nil }
        return telegramCache.observations[TelegramCache.key(id, TelegramCache.peerKey(folder.peer))]
    }

    /// Records what an unsearched chat listing has shown, newest first.
    func recordTelegramFiles(_ location: LocationRef, path: String, files: [EngineItem], complete: Bool) {
        guard let id = telegramConnectionID(location), let scope = try? TelegramScope(path: path),
              case .chat(let folder) = scope, folder.topicID == nil else { return }
        let key = TelegramCache.key(id, TelegramCache.peerKey(folder.peer))
        let stamp = telegramCache.chats[key]?.lastMessageDate
        let observation = TelegramFileObservation.from(files, complete: complete, stamp: stamp)
        if telegramCache.observations[key] != observation {
            objectWillChange.send()
            telegramCache.observations[key] = observation
        }
    }

    /// Forgets a chat's observation, as after sending files to it.
    func forgetTelegramFiles(_ location: LocationRef, path: String) {
        guard let id = telegramConnectionID(location) else { return }
        objectWillChange.send()
        if path.isEmpty {
            let prefix = id.uuidString + "|"
            telegramCache.observations = telegramCache.observations.filter { !$0.key.hasPrefix(prefix) }
        } else if let folder = (try? TelegramScope(path: path))?.folder {
            telegramCache.observations[TelegramCache.key(id, TelegramCache.peerKey(folder.peer))] = nil
        }
    }

    func telegramArchivedTotal(_ location: LocationRef) -> Int? {
        telegramConnectionID(location).flatMap { telegramCache.archivedTotals[$0] }
    }

    /// Telegram's own thumbnail through the adapter; never the full file.
    func telegramThumbnail(location: LocationRef, directory: String, item: EngineItem) async -> UIImage? {
        guard item.audio == nil, let id = telegramConnectionID(location), !telegramCache.closing.contains(id) else { return nil }
        #if DEBUG
        if TelegramSamples.isSample(id) {
            guard let data = TelegramSamples.data(connection: id, path: item.path) else { return nil }
            return await Task.detached(operation: { ImageDecoding.downsample(data, maxPixel: 320) }).value
        }
        #endif
        let epoch = telegramCache.imageGeneration
        if let cached = telegramCache.thumbnails[id]?[item.path] { return cached }
        guard let spec = try? spec(for: location, directory: directory),
              let response = try? await EngineClient.call(EngineRequest(op: "telegramThumbnail", spec: spec, path: item.path)),
              let encoded = response.data?.data, let data = Data(base64Encoded: encoded) else { return nil }
        let image = await Task.detached(operation: { ImageDecoding.downsample(data, maxPixel: 320) }).value
        // A sign-out during the fetch must not repopulate the cache.
        guard let image, telegramCache.imageGeneration == epoch, !telegramCache.closing.contains(id), connections.contains(where: { $0.id == id }) else { return nil }
        var cache = telegramCache.thumbnails[id] ?? [:]
        if cache.count >= 400, let evicted = cache.keys.first { cache[evicted] = nil }
        cache[item.path] = image
        telegramCache.thumbnails[id] = cache
        return image
    }

    private func telegramMusicCoverID(location: LocationRef, path: String, artworkKey: String?) -> TelegramMusicCoverID? {
        guard let artworkKey, !artworkKey.isEmpty, let session = telegramBrowseSession(location), session.ownerID != nil,
              let handle = path.split(separator: "/").last, handle.hasPrefix("tg1-") else { return nil }
        return TelegramMusicCoverID(session: session, handle: String(handle), artworkKey: artworkKey)
    }

    /// Never resolve the provider, reconstruct a file reference, or read the
    /// general artwork cache for a queue/Now Playing lookup.
    func cachedTelegramMusicCover(location: LocationRef, path: String, artworkKey: String?) -> UIImage? {
        guard let key = telegramMusicCoverID(location: location, path: path, artworkKey: artworkKey),
              let cached = telegramCache.musicCovers[key], cached.binding.isCurrent(),
              path == key.handle || path == cached.path else { return nil }
        return cached.image
    }

    typealias TelegramMusicFetch = @Sendable (EngineSpec, String, UUID, Int64, Bool) async throws -> Data?

    static let telegramMusicFetch: TelegramMusicFetch = {
        try await TelegramEngineAdapter.shared.musicArtwork(spec: $0, path: $1, token: $2, account: $3, allowsRemote: $4)
    }

    /// Called only by a visible row or the current opened track. Serialize a
    /// row/player race for the same rendition, then bound all covers to two.
    func telegramMusicCover(location: LocationRef, directory: String, item: EngineItem, session: TelegramBrowseSession,
                            network: MediaNetwork = .system, isOffline: (@MainActor () -> Bool)? = nil,
                            fetch: TelegramMusicFetch = AppModel.telegramMusicFetch) async -> UIImage? {
        guard !Task.isCancelled, !item.isDir, let audio = item.audio, let binding = audio.binding,
              let key = telegramMusicCoverID(location: location, path: item.path, artworkKey: audio.artworkKey),
              key.session == session, audio.matches(session: session, directory: directory, handle: key.handle), binding.artworkKey == key.artworkKey,
              let parent = try? TelegramRoute.decode(directory), !parent.topics, parent.media == nil,
              let id = try? TelegramRoute.decode(item.path)?.media, id.folder == parent.folder,
              id.attachment.hasPrefix("document:"), (try? TelegramRoute.media(id).appending(to: directory)) == item.path else { return nil }
        if let cached = telegramCache.musicCovers[key], cached.binding == binding, cached.binding.isCurrent() { return cached.image }
        guard telegramCache.failedMusicCovers[key] == nil else { return nil }
        let epoch = telegramCache.musicImageGeneration
        let gate = telegramCache.loadingMusicCovers[key]?.gate ?? AsyncLimiter(1)
        telegramCache.loadingMusicCovers[key, default: (gate, 0)].waiting += 1
        defer {
            telegramCache.loadingMusicCovers[key]?.waiting -= 1
            if telegramCache.loadingMusicCovers[key]?.waiting == 0 { telegramCache.loadingMusicCovers[key] = nil }
        }
        guard await gate.acquire() else { return nil }
        let limiter = TelegramCache.musicCoverSlots
        if await limiter.acquire() {
            await loadTelegramMusicCover(key, binding: binding, path: item.path, location: location, directory: directory,
                                         epoch: epoch, network: network, isOffline: isOffline ?? { self.offline }, fetch: fetch)
            await limiter.release()
        }
        await gate.release()
        guard !Task.isCancelled, telegramBrowseSession(location) == session, telegramCache.musicImageGeneration == epoch,
              binding.isCurrent(), let cached = telegramCache.musicCovers[key], cached.binding == binding else { return nil }
        if item.hasSize, !offlinePlayback.entries.isEmpty {
            let file = FileRef(location: location, directory: directory, name: item.name, size: item.size,
                               handle: key.handle, modTime: item.modTime, audio: audio)
            TelegramMusicSave(file: file, in: self)?.rememberCover(cached.image, in: self)
        }
        return cached.image
    }

    private func loadTelegramMusicCover(_ key: TelegramMusicCoverID, binding: TelegramMusicBinding, path: String,
                                        location: LocationRef, directory: String, epoch: UUID, network: MediaNetwork,
                                        isOffline: @MainActor () -> Bool, fetch: TelegramMusicFetch) async {
        @MainActor func current() -> Bool {
            !Task.isCancelled && telegramBrowseSession(location) == key.session && binding.isCurrent()
                && telegramCache.musicImageGeneration == epoch && telegramCache.musicCovers[key] == nil
                && telegramCache.failedMusicCovers[key] == nil
        }
        guard current(), let owner = key.session.ownerID else { return }
        let pathAllowsRemote = await network.allowsRemoteTelegramCover(isOffline: isOffline)
        guard current(), let spec = try? spec(for: location, directory: directory), spec.kind == "telegram" else { return }
        let allowsRemote = pathAllowsRemote && !isOffline() && network.allowsWholePhotos()
        let data: Data?
        do { data = try await fetch(spec, path, binding.token, owner, allowsRemote) }
        catch is CancellationError { return }
        catch { data = nil }
        guard current() else { return }
        let image = await MediaLoader.decodeTelegramMusicCover(data)
        guard current() else { return }
        if let image {
            if telegramCache.musicCovers.count >= 200, let evicted = telegramCache.musicCovers.keys.first { telegramCache.musicCovers[evicted] = nil }
            telegramCache.musicCovers[key] = (binding, path, image)
        } else if allowsRemote || data != nil {
            // A policy-only miss is not a failure: allow a later unmetered read.
            if telegramCache.failedMusicCovers.count >= 200, let evicted = telegramCache.failedMusicCovers.keys.first {
                telegramCache.failedMusicCovers[evicted] = nil
            }
            telegramCache.failedMusicCovers[key] = binding
        }
    }

    /// Persists only the account ID and public names; the session stays in
    /// the package's Keychain items for this connection UUID.
    func saveTelegramConnection(id: UUID, account: TelegramAccount, name: String = "Telegram") throws {
        guard !telegramCache.closing.contains(id) else { throw TelegramError.notSignedIn }
        let user = String(account.userID)
        if let previous = connections.first(where: { $0.id == id }), previous.user != user {
            telegramCache.forget(id)
            NotificationCenter.default.post(name: .wharfTelegramSignedOut, object: id)
        } else {
            // Same account reconnect: retain its tab preference, but require
            // fresh definitions and reject work started before this login.
            telegramCache.invalidateFolderSession(id)
        }
        let connection = Connection(id: id, name: name, service: .telegram, address: account.displayName,
            port: nil, user: user, share: account.username ?? "", startFolder: "", guest: false,
            usesPrivateKey: false, hostKey: "", fingerprint: "")
        try upsert(connection, password: nil, keyPEM: nil, passphrase: nil)
        telegramCache.revoked.remove(id)
        localPlaylists.didSignIn(id)
    }

    /// The signed-in account for settings, from the device session only.
    func telegramAccount(_ connection: Connection) async -> TelegramAccount? {
        let location = LocationRef.connection(connection.id)
        let login = telegramBrowseSession(location)
        guard let service = try? await telegramService(connection.id) else { return nil }
        let state = await service.authorizationState()
        let current = login != nil && login == telegramBrowseSession(location)
        switch state {
        case .notConfigured: return nil
        case .signedOut:
            if current, UIApplication.shared.isProtectedDataAvailable { try? invalidateCachedMusic(connection.id) }
            return nil
        case .signedIn(let account):
            if current, account.userID != login?.ownerID { try? invalidateCachedMusic(connection.id) }
            return account
        }
    }

    /// Stops new work, closes the adapter's streams, transfers and name
    /// caches, then removes the session. Throws, keeping the connection, when
    /// the Keychain session couldn't be deleted; callers show no success then.
    func signOutTelegram(_ connection: Connection, removing: Bool) async throws {
        let id = connection.id
        telegramCache.closing.insert(id)
        telegramCache.forget(id)
        publishSharedPlaces()
        NotificationCenter.default.post(name: .wharfTelegramSignedOut, object: id)
        let registry = TelegramProviderRegistry.shared
        // The registry refuses new services for this connection, including
        // the adapter's, until sign-out ends either way.
        await registry.beginClosing(id)
        await localPlaylists.waitForPersistence()
        let service = await registry.serviceForSignOut(id)
        await registry.remove(connectionID: id.uuidString)
        do {
            // Remote logout is best effort inside; only local deletion throws.
            try await service.logOut()
        } catch {
            await registry.endClosing(id)
            telegramCache.closing.remove(id)
            throw error
        }
        // Only a successful local sign-out retires the references. If logout
        // failed above, the saved list still belongs to the original owner.
        telegramCache.revoked.insert(id)
        localPlaylists.retireTelegram(id)
        await localPlaylists.waitForPersistence()
        // Drop any instance a racing adapter request created from the old
        // Keychain snapshot while the logout was in flight.
        await registry.remove(connectionID: id.uuidString)
        failedConnections.remove(id)
        await registry.endClosing(id)
        if removing {
            remove(connection)
        } else {
            telegramCache.closing.remove(id)
        }
    }

    /// Stages files picked from Files and sends each to a Telegram chat as a
    /// document. Call only after the user confirmed the send.
    func sendToTelegram(_ urls: [URL], location: LocationRef, path: String, confirmed: TelegramBrowseSession) async throws {
        guard confirmed == telegramBrowseSession(location), let owner = confirmed.ownerID else {
            throw TelegramEngineAdapter.failure(TelegramUploadFailure.accountNotVerified)
        }
        if telegramCanSendMedia(location, path: path) == false { throw TelegramError.sendMediaForbidden }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("WharfTelegramSend", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do { try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true) }
        catch { throw EngineFailure(code: "send-preparation-failed", message: "", data: nil) }
        let chat = telegramDestinationSummary(location: location, path: path)
        var used: Set<String> = []
        func send(_ url: URL) async throws {
            try Task.checkCancellation()
            guard confirmed == telegramBrowseSession(location) else {
                throw TelegramEngineAdapter.failure(TelegramUploadFailure.accountNotVerified)
            }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let name = used.contains(url.lastPathComponent) ? NameRules.keepBothName(original: url.lastPathComponent, existing: used) : url.lastPathComponent
            used.insert(name)
            do { try FileManager.default.copyItem(at: url, to: staging.appendingPathComponent(name)) }
            catch { throw EngineFailure(code: "send-preparation-failed", message: "", data: nil) }
            try Task.checkCancellation()
            let response = try await transferStart(EngineRequest(
                op: "transferStart", action: "copy",
                src: EngineSpec(kind: "local", root: staging.path), dst: try spec(for: location, directory: path),
                srcPath: name, dstPath: name, replace: false, expectedTelegramAccountID: owner))
            guard let jobID = response.data?.id else { throw TelegramError.sendUnconfirmed }
            sendSessions[jobID] = confirmed
            transfers.insert(TransferJob(
                id: jobID, action: "copy", name: name, source: .local, sourcePath: name,
                sourceLabel: String(localized: "Files"), destination: location, destinationDirectory: path,
                destinationName: name, destinationLabel: title(for: location), state: "waiting", bytes: 0, total: nil,
                message: "", code: "", sourcePresent: nil, destinationExists: nil, newNames: [], replace: false,
                destinationChat: chat, retryRestriction: .send), at: 0)
            // A later staging failure must not hide an already admitted send.
            saveTransfers()
        }
        for (index, url) in urls.enumerated() {
            do { try await send(url) }
            catch where index > 0 { throw EngineFailure(code: "send-partial", message: "", data: nil) }
        }
    }
}
